//============================================================================
// apollo_kbd.sv -- Apollo Domain keyboard (with mouse) on a 1200 baud line
//
// The 4xx's Domain keyboard plugs into FRODO's APCI0: 1200 baud, 8 data bits,
// even parity, one stop bit, in both directions.  This model follows MAME's
// apollo_kbd.cpp (Hans Ostermeyer, BSD-3-Clause), which Domain/OS and the MD
// monitor run with:
//
//  host -> keyboard ("kgetchar")
//    FF            echo FF, loopback on (every other byte is echoed)
//    00            with loopback on: send FF 00 (mode 0), loopback off
//    FF 01         echo 01, mode 1 (key state)
//    FF 11 16      send 00 FF 00, loopback off       FF 11 17  (nothing)
//    FF 12 21      echo 21, the ID "3-@\r2-0\rSD-03863-MS\r", then FF + mode
//    FF 21 81/82   echo, beeper on / off
//  keyboard -> host
//    mode 0 (compatibility): ASCII on key down (control > shift > caps), with
//      auto repeat (500 ms, then 33 ms) on the keys marked for it
//    mode 1 (key state): down / up codes; 7F repeats the last key every 33 ms
//    mode 2 (relative cursor): mouse F0^buttons, dx, dy (at most every 50 ms);
//      the keyboard leaves mode 1 for it with FF 02 and returns with FF 01
//  Any byte sent while in mode 2 is prefixed by FF 01 (back to mode 1).
//  Unlike MAME, bytes go out 5 ms apart (see GAP_CLKS).
//
// MD's power-up test (MD11 sub_34e1a) sends FF 11 17 00 and wants FF, then
// FF 00: a missing keyboard reads "Keyboard Tests - ABSENT".
//
// Keys arrive as MiSTer PS/2 events (set-2 code, E0 flag); the tables in
// apollo_kbd_tab.svh come from MAME's tables by
// tools/apollo_kbd/mk_apollo_kbd_tab.py.  PC F1-F8 are the Apollo left-pad
// keys (SHELL, CUT, ..., AGAIN) and Num Lock switches them to F0-F9, as in
// MAME.  Caps Lock is a locking key here (MAME reads it as held).
//============================================================================

module apollo_kbd #(
	parameter CLK_HZ = 33_000_000
) (
	input             clk,
	input             reset,

	input             rxd,          // from the host (APCI0 TxD)
	output reg        txd,          // to the host (APCI0 RxD)

	input             key_stb,      // a PS/2 event
	input             key_pressed,
	input       [8:0] key_code,     // {E0, set-2 code}

	input             mouse_stb,
	input signed [8:0] mouse_dx,    // right positive
	input signed [8:0] mouse_dy,    // up positive
	input       [2:0] mouse_btn,    // {middle, right, left}

	output reg        beep          // 1 kHz square while the beeper is on
);

`include "apollo_kbd_tab.svh"

localparam integer BIT_CLKS = CLK_HZ / 1200;
localparam integer MS_CLKS  = CLK_HZ / 1000;
// Idle time between the bytes the keyboard sends.  MD reads APCI0 with its
// FIFO off and polls about every 9.3 ms, so two bytes back to back (9.2 ms
// apart, e.g. the FF 00 answer to 00) let the second overwrite the first and
// the keyboard reads ABSENT.  A real keyboard's controller leaves gaps.
localparam integer GAP_CLKS = CLK_HZ / 1000 * 5;

// ---- 1 ms tick ----
reg [$clog2(MS_CLKS)-1:0] ms_cnt;
wire ms = (ms_cnt == MS_CLKS - 1);
always @(posedge clk) ms_cnt <= (reset || ms) ? '0 : ms_cnt + 1'd1;

//----------------------------------------------------------------------------
// Receiver, 8E1 (parity and framing are not checked, as in MAME)
//----------------------------------------------------------------------------
reg  [1:0] rx_sync;
always @(posedge clk) rx_sync <= {rx_sync[0], rxd};
wire rx = rx_sync[1];

reg [$clog2(BIT_CLKS)-1:0] rx_cnt;
reg  [3:0] rx_bit;          // 0 = idle, 1 = start, 2..9 data, 10 parity, 11 stop
reg  [7:0] rx_sh;
reg        rx_stb;
reg  [7:0] rx_byte;

always @(posedge clk) begin
	rx_stb <= 1'b0;
	if (reset) begin
		rx_bit <= 0; rx_cnt <= 0;
	end
	else if (rx_bit == 0) begin
		if (!rx) begin rx_bit <= 1; rx_cnt <= BIT_CLKS / 2; end
	end
	else if (rx_cnt != 0)
		rx_cnt <= rx_cnt - 1'd1;
	else begin
		rx_cnt <= BIT_CLKS - 1;
		rx_bit <= rx_bit + 1'd1;
		case (rx_bit)
		4'd1:  if (rx) rx_bit <= 0;                          // a glitch, not a start bit
		4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8, 4'd9:
		       rx_sh <= {rx, rx_sh[7:1]};
		4'd10: ;                                             // parity
		default: begin rx_bit <= 0; rx_stb <= 1'b1; rx_byte <= rx_sh; end
		endcase
	end
end

//----------------------------------------------------------------------------
// Transmit FIFO and transmitter, 8E1
//----------------------------------------------------------------------------
reg  [7:0] fifo [0:31];
reg  [4:0] f_rd, f_wr;
wire [4:0] f_used = f_wr - f_rd;
wire       f_empty = (f_wr == f_rd);
reg        push;
reg  [7:0] push_byte;

always @(posedge clk) begin
	if (push) fifo[f_wr] <= push_byte;   // the sequencer keeps 4 entries free
	f_wr <= reset ? 5'd0 : f_wr + push;
end

reg [$clog2(BIT_CLKS)-1:0] tx_cnt;
reg  [3:0] tx_bit;          // 0 idle; 1 start, 2..9 data, 10 parity, 11 stop
reg  [7:0] tx_sh;
reg        tx_par;
reg [$clog2(GAP_CLKS+1)-1:0] tx_gap;

always @(posedge clk) begin
	if (reset) begin
		f_rd <= 0; tx_bit <= 0; txd <= 1'b1; tx_gap <= 0;
	end
	else if (tx_bit == 0) begin
		txd <= 1'b1;
		if (tx_gap != 0)
			tx_gap <= tx_gap - 1'd1;
		else if (!f_empty) begin
			tx_sh <= fifo[f_rd]; tx_par <= ^fifo[f_rd]; f_rd <= f_rd + 1'd1;
			tx_bit <= 1; tx_cnt <= BIT_CLKS - 1; txd <= 1'b0;
		end
	end
	else if (tx_cnt != 0)
		tx_cnt <= tx_cnt - 1'd1;
	else begin
		tx_cnt <= BIT_CLKS - 1;
		tx_bit <= (tx_bit == 4'd11) ? 4'd0 : tx_bit + 1'd1;
		if (tx_bit == 4'd11) tx_gap <= GAP_CLKS;
		case (tx_bit)
		4'd1, 4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8:
		       begin txd <= tx_sh[0]; tx_sh <= {1'b0, tx_sh[7:1]}; end
		4'd9:  txd <= tx_par;                                // even parity
		default: txd <= 1'b1;                                // stop, then idle
		endcase
	end
end

//----------------------------------------------------------------------------
// Keyboard state and the byte sequencer
//----------------------------------------------------------------------------
// The ID message (US layout).
function automatic [7:0] id_char(input [4:0] i);
	case (i)
	5'd0: id_char = "3";  5'd1: id_char = "-";  5'd2: id_char = "@";  5'd3: id_char = 8'h0D;
	5'd4: id_char = "2";  5'd5: id_char = "-";  5'd6: id_char = "0";  5'd7: id_char = 8'h0D;
	5'd8: id_char = "S";  5'd9: id_char = "D";  5'd10: id_char = "-"; 5'd11: id_char = "0";
	5'd12: id_char = "3"; 5'd13: id_char = "8"; 5'd14: id_char = "6"; 5'd15: id_char = "3";
	5'd16: id_char = "-"; 5'd17: id_char = "M"; 5'd18: id_char = "S"; default: id_char = 8'h0D;
	endcase
endfunction
localparam [4:0] ID_LEN = 5'd20;

reg  [1:0] mode;            // 0 compatibility, 1 key state, 2 relative cursor
reg        loopback;
reg [31:0] rx_msg;

reg        caps, shift_l, shift_r, ctrl, numlock;
wire       shift = shift_l | shift_r;

// Pending inputs (each handled when the sequencer is idle).
reg        rx_pend;
reg  [7:0] rx_d;
reg        key_pend, key_dn;
reg  [8:0] key_c;

// Auto repeat of the last key pressed.
reg        rep_on;
reg  [6:0] rep_idx;
reg  [9:0] rep_ms;

// Mouse.
reg signed [10:0] m_dx, m_dy;
reg  [2:0] m_btn, m_last_btn;
reg  [5:0] m_hold;          // ms left before the next mouse report

// Beeper.
reg  [8:0] beep_ms;
reg [$clog2(CLK_HZ/2000)-1:0] tone_cnt;

// The output of one action: head bytes, then (optionally) the ID message,
// then tail bytes.
reg  [7:0] ob [0:5];
reg  [2:0] o_n, o_i;        // bytes in ob, next one
reg        o_id;            // the ID message follows ob[0..o_split-1]
reg  [2:0] o_split;
reg  [4:0] id_i;
reg        busy;

function automatic signed [7:0] sat8(input signed [10:0] v);
	sat8 = (v > 11'sd127) ? 8'sd127 : (v < -11'sd127) ? -8'sd127 : v[7:0];
endfunction

// Remap F1..F10 to the Apollo F0..F9 row while Num Lock is on (MAME).
function automatic [6:0] nl_remap(input [6:0] i, input nl);
	if (!nl) nl_remap = i;
	else case (i)
	7'h52: nl_remap = 7'h75; 7'h53: nl_remap = 7'h76; 7'h54: nl_remap = 7'h77;
	7'h55: nl_remap = 7'h78; 7'h56: nl_remap = 7'h79; 7'h57: nl_remap = 7'h7A;
	7'h58: nl_remap = 7'h7B; 7'h59: nl_remap = 7'h7C; 7'h5A: nl_remap = 7'h7D;
	7'h5B: nl_remap = 7'h74; default: nl_remap = i;
	endcase
endfunction

// The ASCII code of a key in mode 0, as {present, fe, code}.
function automatic [9:0] ascii(input [53:0] e, input c, input s, input k);
	if (c)      ascii = {e[49], e[52], e[15:8]};
	else if (s) ascii = {e[50], e[52], e[23:16]};
	else if (k) ascii = {e[48], e[52], e[7:0]};
	else        ascii = {e[51], e[52], e[31:24]};
endfunction

reg  [7:0] kv;

// The key tables are ROMs (M10K): a key event waits two clocks (kst) for
// ps2_q, then for ent_q of its remapped index; otherwise ent_q follows the
// auto-repeat key.
reg  [1:0] kst;
(* romstyle = "M10K" *) reg  [7:0] ps2_q;
(* romstyle = "M10K" *) reg [53:0] ent_q;
wire [6:0] ent_a = (kst != 2'd0) ? nl_remap(ps2_q[6:0], numlock) : rep_idx;
always @(posedge clk) begin
	ps2_q <= akbd_ps2_idx(key_c);
	ent_q <= akbd_entry(ent_a);
end
reg  [6:0] ki;
reg [53:0] ke;
reg  [9:0] ka;
reg [31:0] nm;
reg  [2:0] n;

always @(posedge clk) begin
	push <= 1'b0;

	if (key_stb) begin key_pend <= 1'b1; key_dn <= key_pressed; key_c <= key_code; end
	if (rx_stb)  begin rx_pend <= 1'b1; rx_d <= rx_byte; end
	if (mouse_stb) begin
		m_dx <= m_dx + mouse_dx;
		m_dy <= m_dy + mouse_dy;
	end
	m_btn <= mouse_btn;

	if (ms) begin
		if (beep_ms != 0) beep_ms <= beep_ms - 1'd1;
		if (m_hold != 0)  m_hold <= m_hold - 1'd1;
		if (rep_on && rep_ms != 0) rep_ms <= rep_ms - 1'd1;
	end

	tone_cnt <= tone_cnt + 1'd1;
	if (tone_cnt == CLK_HZ / 2000 - 1) begin tone_cnt <= 0; beep <= (beep_ms != 0) & !beep; end
	if (beep_ms == 0) beep <= 1'b0;

	if (reset) begin
		mode <= 0; loopback <= 1'b1; rx_msg <= 0;
		caps <= 0; shift_l <= 0; shift_r <= 0; ctrl <= 0; numlock <= 0;
		rx_pend <= 0; key_pend <= 0; rep_on <= 0; kst <= 0;
		m_dx <= 0; m_dy <= 0; m_last_btn <= 0; m_hold <= 0;
		beep_ms <= 0; beep <= 0; tone_cnt <= 0;
		busy <= 0; o_n <= 0; o_i <= 0; o_id <= 0; id_i <= 0;
	end
	else if (busy) begin
		// Emit: ob[0..o_split-1], the ID message if o_id, then the rest of ob.
		if (!push && f_used < 5'd28) begin
			if (o_id && o_i == o_split && id_i != ID_LEN) begin
				push <= 1'b1; push_byte <= id_char(id_i); id_i <= id_i + 1'd1;
			end
			else if (o_i != o_n) begin
				push <= 1'b1; push_byte <= ob[o_i]; o_i <= o_i + 1'd1;
			end
			else busy <= 1'b0;
		end
	end
	else if (rx_pend) begin
		// ---- a byte from the host (MAME kgetchar) ----
		rx_pend <= 1'b0;
		n = 0; o_id <= 1'b0; o_split <= 0;
		// putdata(): leave mode 2 first
		if (mode > 2'd1 && rx_d != 8'h00) begin
			ob[0] <= 8'hFF; ob[1] <= 8'h01; n = 2; mode <= 2'd1;
		end
		if (rx_d == 8'hFF) begin
			rx_msg <= 32'hFF; loopback <= 1'b1;
			ob[n] <= 8'hFF; n = n + 1'd1;
		end
		else if (rx_d == 8'h00) begin
			if (loopback) begin
				ob[0] <= 8'hFF; ob[1] <= 8'h00; n = 2; mode <= 2'd0; loopback <= 1'b0;
			end
		end
		else begin
			nm = {rx_msg[23:0], rx_d};
			rx_msg <= nm;
			case (nm)
			32'h0000FF01: begin ob[n] <= 8'h01; n = n + 1'd1; mode <= 2'd1; rx_msg <= 0; end
			32'h0000FF11, 32'h0000FF12: begin ob[n] <= rx_d; n = n + 1'd1; end
			32'h00FF1116: begin
				ob[n] <= 8'h00; ob[n+1] <= 8'hFF; ob[n+2] <= 8'h00; n = n + 3'd3;
				loopback <= 1'b0; rx_msg <= 0;
			end
			32'h00FF1117: rx_msg <= 0;
			32'h00FF1221: begin
				// echo, ID, then FF + the mode (2 has become 1 by now)
				ob[n] <= 8'h21; o_split <= n + 1'd1; o_id <= 1'b1;
				ob[n+1] <= 8'hFF; ob[n+2] <= (mode == 2'd0) ? 8'h00 : 8'h01;
				n = n + 3'd3; loopback <= 1'b0; rx_msg <= 0;
			end
			32'h00FF2181: begin ob[n] <= 8'h81; n = n + 1'd1; rx_msg <= 0; beep_ms <= 9'd300; end
			32'h00FF2182: begin ob[n] <= 8'h82; n = n + 1'd1; rx_msg <= 0; beep_ms <= 0; end
			default: if (loopback) begin ob[n] <= rx_d; n = n + 1'd1; end
			endcase
		end
		o_n <= n; o_i <= 0; id_i <= 0; busy <= (n != 0);
	end
	else if (key_pend && kst != 2'd2)
		kst <= kst + 1'd1;                 // the table lookups
	else if (key_pend) begin
		// ---- a PS/2 key event (MAME push_scancode) ----
		key_pend <= 1'b0; kst <= 2'd0;
		kv = ps2_q;
		if (kv[7]) begin
			// modifier state first: MAME reads the modifier ports at the same scan
			case (kv[6:0])
			7'h60: if (key_dn) caps <= !caps;
			7'h61: shift_l <= key_dn;
			7'h62: ctrl <= key_dn;
			7'h65: shift_r <= key_dn;
			7'h66: if (key_dn) numlock <= !numlock;
			default: ;
			endcase
			ki = nl_remap(kv[6:0], numlock);
			ke = ent_q;                        // akbd_entry(ki)
			n = 0; o_id <= 1'b0; o_split <= 0;
			if (mode == 2'd0) begin
				ka = ascii(ke, ctrl, shift, caps);   // modifier keys have no ASCII
				if (key_dn && ka[9]) begin
					if (ka[8]) begin ob[0] <= 8'hFE; ob[1] <= ka[7:0]; n = 2; end
					else       begin ob[0] <= ka[7:0]; n = 1; end
				end
			end
			else if (key_dn ? (ke[47:40] != 0) : (ke[39:32] != 0)) begin
				if (mode > 2'd1) begin ob[0] <= 8'hFF; ob[1] <= 8'h01; n = 2; mode <= 2'd1; end
				ob[n] <= key_dn ? ke[47:40] : ke[39:32]; n = n + 1'd1;
			end
			// auto repeat: the last key pressed that sent something
			if (!key_dn)
				rep_on <= 1'b0;
			else if (n != 0) begin
				rep_on <= 1'b1; rep_idx <= ki;
				rep_ms <= (mode == 2'd0) ? 10'd500 : 10'd33;
			end
			o_n <= n; o_i <= 0; id_i <= 0; busy <= (n != 0);
		end
	end
	else if (rep_on && rep_ms == 0) begin
		// ---- auto repeat ----
		rep_ms <= 10'd33;
		ke = ent_q;                            // akbd_entry(rep_idx)
		n = 0; o_id <= 1'b0; o_split <= 0;
		if (mode == 2'd0) begin
			ka = ascii(ke, ctrl, shift, caps);
			if (ke[53] && ka[9]) begin
				if (ka[8]) begin ob[0] <= 8'hFE; ob[1] <= ka[7:0]; n = 2; end
				else       begin ob[0] <= ka[7:0]; n = 1; end
			end
		end
		else begin
			if (mode > 2'd1) begin ob[0] <= 8'hFF; ob[1] <= 8'h01; n = 2; mode <= 2'd1; end
			ob[n] <= 8'h7F; n = n + 1'd1;
		end
		o_n <= n; o_i <= 0; id_i <= 0; busy <= (n != 0);
	end
	else if (mode == 2'd0) begin
		// MAME reads the mouse only outside mode 0
		m_dx <= 0; m_dy <= 0; m_last_btn <= m_btn;
	end
	else if (m_hold == 0 && (m_btn != m_last_btn || m_dx != 0 || m_dy != 0) && !mouse_stb) begin
		// ---- a mouse report ----
		n = 0; o_id <= 1'b0; o_split <= 0;
		if (mode != 2'd2) begin ob[0] <= 8'hFF; ob[1] <= 8'h02; n = 2; mode <= 2'd2; end
		ob[n]   <= 8'hF0 ^ {1'b0, m_btn[2], m_btn[1], m_btn[0], 4'b0000};
		ob[n+1] <= sat8(m_dx);
		ob[n+2] <= sat8(m_dy);
		n = n + 3'd3;
		m_dx <= 0; m_dy <= 0; m_last_btn <= m_btn; m_hold <= 6'd50;
		o_n <= n; o_i <= 0; id_i <= 0; busy <= 1'b1;
	end
end


endmodule
