//============================================================================
//  frodo — the HP 9000/4xx "Apollo Utility Chip" at $41C000 (IPL 5).
//
//  Byte registers on a 4-byte stride, data on the even byte (D15:8 of each
//  16-bit word; A1 is ignored, so the word at +2 mirrors +0, and the odd
//  byte reads 0xFF).  Map (NetBSD dev/frodoreg.h; behaviour from the MD11
//  monitor's utility-chip test at 0x315DC-0x31EF0 in the 425 boot ROM):
//    +00-1F  APCI0 UART (Domain keyboard)        interrupt line 12
//    +20-3F  APCI1 UART (Domain serial console)  line 13
//    +40-5F  APCI2 UART                          line 14
//    +60-7F  APCI3 UART                          line 15
//            8250/16450 registers, register n at +4n, 8.0064 MHz clock
//    +80/84  calendar (425e only): reads 0xFF here
//    +A0-A8  timers 0-2 (8254-like), +AC control word, +B0 prescaler,
//            +B4 precounter, +B8 overflow counter (counts timer 0 expiries)
//            timer lines 9-11
//    +C0     IISR: bit 0 = 0 when the service switch is on, bit 7 IOCHK_n
//    +C4     PIO_IPR polarity, +C8 PIO_IELR edge/level, +CC PIO control
//            (bit 7: the inputs come from +D0 DIAGCTL), PIO lines 0-7
//    +E0/E4  PIC_MU / PIC_ML: interrupt mask, lines 15-8 / 7-0 (1 = enabled)
//    +E8/EC  PIC_PU / PIC_PL: pending AND mask; a write clears the latched
//            (edge) lines written as 1
//    +F8     PIC_IVR: bits 7:4 written and read back, bits 3:0 the highest
//            pending enabled line; a read arms the acknowledge, a write
//            disarms it
//    +FC     PIC_ACK: read returns that line and clears its latched pending;
//            after an IVR read it also clears the line's mask bit
//  The APCI lines follow the UARTs' INTR (level); the timer lines latch.
//  irq = any pending line that is enabled.
//============================================================================
module frodo
#(
	parameter CLK_HZ = 33_000_000
)
(
	input             clk,
	input             reset,
	input             sys_reset,   // power-on/OSD reset only (not the RESET instruction)

	input             reg_cs,      // one word half
	input             reg_we,
	input       [7:1] reg_off,     // byte offset within $41C000-$41C0FF
	input       [1:0] reg_be,
	input      [15:0] reg_din,
	output     [15:0] reg_dout,
	output            irq,

	input             service_sw,  // 1 = service switch on (IISR bit 0 = 0)

	// the four UARTs' lines (index 0..3 = APCI0..3)
	output      [3:0] txd,
	input       [3:0] rxd,
	output      [3:0] tx_stb,      // debug: a byte was written to that UART's THR
	output     [31:0] tx_byte
);

wire  [5:0] r   = reg_off[7:2];          // register number (offset / 4)
wire        wr  = reg_cs && reg_we && reg_be[1];
wire        rd  = reg_cs && !reg_we && reg_be[1];
wire  [7:0] din = reg_din[15:8];

// ---- UARTs ----
wire  [7:0] u_dout [0:3];
wire  [3:0] u_int;
genvar g;
generate for (g = 0; g < 4; g = g + 1) begin : g_apci
	uart8250 #(.CLK_HZ(CLK_HZ), .XTAL_HZ(8_006_400), .FIFO(1)) apci (
		.clk(clk),
		.reset(reset),
		.cs(reg_cs && reg_be[1] && r[5:3] == g),
		.we(reg_we),
		.rs(r[2:0]),
		.din(din),
		.dout(u_dout[g]),
		.intr(u_int[g]),
		.txd(txd[g]),
		.rxd(rxd[g]),
		.cts_n(1'b0), .dsr_n(1'b0), .ri_n(1'b1), .dcd_n(1'b0),
		.rts_n(), .dtr_n(),
		.tx_stb(tx_stb[g]),
		.tx_byte(tx_byte[8*g +: 8])
	);
end endgenerate

// ---- PIO inputs (lines 0-7) ----
// s = polarity ? in : ~in.  Level mode (IELR bit 0): pending follows s.
// Edge mode (IELR bit 1): pending latches when s falls (an active-high input
// falling, an active-low one rising) and clears on a PL write or an ACK.
// Nothing drives the inputs on a 425t/433t: they idle high.
reg   [7:0] ipr, ielr, diag, pioc;
reg   [7:0] pio_latch, s_q;
wire  [7:0] pio_in = pioc[7] ? diag : 8'hFF;
wire  [7:0] pio_s  = (pio_in & ipr) | (~pio_in & ~ipr);

// ---- timers: three 8254-like counters behind a prescaler ----
// The base tick is 4 MHz, divided by (prescaler + 1); counter 2 counts every
// 32nd of those.  [I, from the Domain/OS kernel (TIMER_$INIT, TIME_$CLOCK,
// 7A4230F4): with the prescaler at 0x0F, counters 0 and 1 count 4 us units
// (250 kHz; 0x1047 = one 60 Hz tick) and counter 2, its event timer, is loaded
// with the delay in 4 us units shifted right by 5.]
// Modes 0, 2 and 3, binary, LSB/MSB access as the control word sets it;
// counter latch and read-back commands.  t_out is the counter's OUT pin and
// a rising edge latches the counter's line:
//   modes 2/3: every terminal count (counter 0 also bumps the overflow
//              counter), the counter reloads;
//   mode 0:    OUT falls with the control word and with a new count, rises
//              once at terminal count; the counter then runs on without
//              another edge;
//   a control word for any other mode raises OUT at once.  Domain/OS uses
//   that to interrupt at once: it writes mode 0, mode 1, mode 0.
localparam integer TBASE = 4_000_000;
reg  [15:0] t_cnt [0:2];
reg  [15:0] t_rel [0:2];
reg  [15:0] t_lat [0:2];
reg   [5:0] t_ctl [0:2];
reg   [7:0] t_stat [0:2];
reg   [2:0] t_wlsb, t_rlsb, t_latched, t_slat, t_null, t_out;
reg   [7:0] t_ps, t_pc, t_ov, t_pre;
reg  [31:0] t_acc;
reg   [4:0] t_div2;
reg   [2:0] t_fire, t_step;

// ---- interrupt controller ----
reg  [15:0] mask;
reg   [2:0] t_pend;
reg   [3:0] ivr_hi;
reg         ack_armed;
reg   [3:0] ack_line;
wire [15:0] raw = {u_int, t_pend, 1'b0, (ielr & pio_latch) | (~ielr & pio_s)};
wire [15:0] act = raw & mask;
reg   [3:0] top_line;
integer i;
always @(*) begin
	top_line = 4'd0;
	for (i = 0; i < 16; i = i + 1)
		if (act[i]) top_line = i[3:0];
end
assign irq = |act;

wire  [1:0] tsel   = r[1:0];                 // timer index for +A0/+A4/+A8
wire        is_tmr = (r == 6'h28) || (r == 6'h29) || (r == 6'h2A);

// Service switch.  The HP boot ROM reads IISR three times in its first
// 100 ms (0x4A2, 0x5DC, 0x6D6) and, seeing the switch on, stops at LED FD;
// the Domain monitor reads it once more at entry (0x32546, ~1.8 s later)
// to pick service mode (the > prompt) over the self-test and autoboot.
// The two are too close to flip the switch between them by hand, so the
// first three reads after a reset always see it off.
localparam [1:0] SVC_SKIP = 2'd3;
reg   [1:0] svc_reads;
reg         iisr_rd_q;                 // reg_cs lasts the whole access: count edges
wire        iisr_rd = rd && r == 6'h30;
wire        svc_on = service_sw && svc_reads == SVC_SKIP;
// the boot ROM executes RESET (0x1504) after its three reads, so this
// count survives the CPU's RESET instruction and clears on sys_reset only
always @(posedge clk) begin
	if (sys_reset) begin
		svc_reads <= 2'd0;
		iisr_rd_q <= 1'b0;
	end
	else begin
		iisr_rd_q <= iisr_rd;
		if (iisr_rd && !iisr_rd_q && svc_reads != SVC_SKIP) svc_reads <= svc_reads + 2'd1;
	end
end

always @(posedge clk) begin
	if (reset) begin
		mask <= 16'h0000;
		t_pend <= 3'b000;
		ipr <= 8'h00; ielr <= 8'h00; diag <= 8'h00; pioc <= 8'h00;
		pio_latch <= 8'h00; s_q <= 8'h00;
		ivr_hi <= 4'h0; ack_armed <= 0; ack_line <= 4'd0;
		for (i = 0; i < 3; i = i + 1) begin
			t_cnt[i] <= 16'hFFFF; t_rel[i] <= 16'h0000; t_lat[i] <= 16'h0000;
			t_ctl[i] <= 6'h36; t_stat[i] <= 8'h00;
		end
		t_wlsb <= 3'b111; t_rlsb <= 3'b111; t_latched <= 3'b000; t_slat <= 3'b000;
		t_null <= 3'b111; t_out <= 3'b111;
		t_ps <= 8'h00; t_pc <= 8'h00; t_ov <= 8'h00; t_pre <= 8'h00; t_acc <= 32'd0; t_div2 <= 5'd0;
	end
	else begin
		// PIO edge latch
		s_q <= pio_s;
		pio_latch <= pio_latch | (s_q & ~pio_s);

		// timer tick
		t_fire = 3'b000;
		if (t_acc + TBASE >= CLK_HZ) begin
			t_acc <= t_acc + TBASE - CLK_HZ;
			if (t_pre >= t_ps) begin
				t_pre  <= 8'd0;
				t_div2 <= t_div2 + 5'd1;
				t_step = {t_div2 == 5'd31, 2'b11};
				for (i = 0; i < 3; i = i + 1)
					if (!t_null[i] && t_step[i]) begin
						if (t_ctl[i][3:1] == 3'd0) begin
							// mode 0: one rising edge, then the counter wraps
							if (t_cnt[i] == 16'd1 && !t_out[i]) begin
								t_fire[i] = 1'b1;
								t_out[i] <= 1'b1;
							end
							t_cnt[i] <= t_cnt[i] - 16'd1;
						end
						else if (t_cnt[i] == 16'd1) begin
							t_fire[i] = 1'b1;
							t_cnt[i] <= t_rel[i];
						end
						else t_cnt[i] <= t_cnt[i] - 16'd1;
					end
			end
			else t_pre <= t_pre + 8'd1;
		end
		else t_acc <= t_acc + TBASE;
		t_pend <= t_pend | t_fire;
		if (t_fire[0]) t_ov <= t_ov + 8'd1;

		// IVR / ACK
		if (rd && r == 6'h3E) begin ack_armed <= 1'b1; ack_line <= top_line; end
		if (rd && r == 6'h3F) begin
			if (top_line <= 4'd7) pio_latch[top_line[2:0]] <= 1'b0;
			else if (top_line >= 4'd9 && top_line <= 4'd11) t_pend[top_line - 4'd9] <= 1'b0;
			if (ack_armed) mask[ack_line] <= 1'b0;
			ack_armed <= 1'b0;
		end

		// timer reads: a status or count latch is consumed by its read
		if (rd && is_tmr) begin
			if (t_slat[tsel]) t_slat[tsel] <= 1'b0;
			else if (t_ctl[tsel][5:4] == 2'b11) begin
				t_rlsb[tsel] <= ~t_rlsb[tsel];
				if (!t_rlsb[tsel]) t_latched[tsel] <= 1'b0;
			end
			else t_latched[tsel] <= 1'b0;
		end

		if (wr) begin
			if (is_tmr) begin
				case (t_ctl[tsel][5:4])
				2'b01: begin t_rel[tsel] <= {8'h00, din}; t_cnt[tsel] <= {8'h00, din}; t_null[tsel] <= 1'b0; end
				2'b10: begin t_rel[tsel] <= {din, 8'h00}; t_cnt[tsel] <= {din, 8'h00}; t_null[tsel] <= 1'b0; end
				default: begin
					if (t_wlsb[tsel]) begin t_rel[tsel][7:0] <= din; t_null[tsel] <= 1'b1; end
					else begin
						t_rel[tsel][15:8] <= din;
						t_cnt[tsel] <= {din, t_rel[tsel][7:0]};
						t_null[tsel] <= 1'b0;
					end
					t_wlsb[tsel] <= ~t_wlsb[tsel];
				end
				endcase
				// mode 0: a complete new count starts another one-shot
				if (t_ctl[tsel][3:1] == 3'd0 && (t_ctl[tsel][5:4] != 2'b11 || !t_wlsb[tsel]))
					t_out[tsel] <= 1'b0;
			end
			else case (r)
			6'h2B: begin                                // +AC control word
				if (din[7:6] == 2'b11) begin                // read-back
					for (i = 0; i < 3; i = i + 1)
						if (din[i + 1]) begin
							if (!din[5]) begin t_lat[i] <= t_cnt[i]; t_latched[i] <= 1'b1; t_rlsb[i] <= 1'b1; end
							if (!din[4]) begin t_stat[i] <= {t_out[i], t_null[i], t_ctl[i]}; t_slat[i] <= 1'b1; end
						end
				end
				else if (din[5:4] == 2'b00) begin           // counter latch
					t_lat[din[7:6]] <= t_cnt[din[7:6]];
					t_latched[din[7:6]] <= 1'b1;
					t_rlsb[din[7:6]] <= 1'b1;
				end
				else begin
					t_ctl[din[7:6]]  <= din[5:0];
					t_wlsb[din[7:6]] <= 1'b1;
					t_rlsb[din[7:6]] <= 1'b1;
					t_null[din[7:6]] <= 1'b1;
					// OUT: low in mode 0, high in the others; its rising
					// edge latches the line
					t_out[din[7:6]]  <= (din[3:1] != 3'd0);
					if (din[3:1] != 3'd0 && !t_out[din[7:6]]) t_pend[din[7:6]] <= 1'b1;
				end
			end
			6'h2C: t_ps <= din;                         // +B0 prescaler
			6'h2D: t_pc <= din;                         // +B4 precounter
			6'h2E: t_ov <= din;                         // +B8 overflow counter
			6'h31: ipr  <= din;                         // +C4
			6'h32: ielr <= din;                         // +C8
			6'h33: pioc <= din;                         // +CC
			6'h34: diag <= din;                         // +D0
			6'h38: mask[15:8] <= din;                   // +E0
			6'h39: mask[7:0]  <= din;                   // +E4
			6'h3A: t_pend     <= t_pend & ~din[3:1];    // +E8: lines 9-11 latch
			6'h3B: pio_latch  <= pio_latch & ~din;      // +EC
			6'h3E: begin                                // +F8: a write also
				ivr_hi    <= din[7:4];                   // disarms the acknowledge
				ack_armed <= 1'b0;
			end
			default: ;
			endcase
		end
	end
end

reg [7:0] q;
reg [15:0] tq;
always @(*) begin
	q  = 8'hFF;
	tq = t_latched[tsel] ? t_lat[tsel] : t_cnt[tsel];
	if (r < 6'h20) q = u_dout[r[4:3]];
	else if (is_tmr)
		q = t_slat[tsel] ? t_stat[tsel] :
		    (t_ctl[tsel][5:4] == 2'b10) ? tq[15:8] :
		    (t_ctl[tsel][5:4] == 2'b01) ? tq[7:0] :
		    (t_rlsb[tsel] ? tq[7:0] : tq[15:8]);
	else case (r)
	6'h2C: q = t_ps;
	6'h2D: q = t_pc;
	6'h2E: q = t_ov;
	6'h30: q = {1'b1, 6'b000000, !svc_on};       // +C0 IISR
	6'h31: q = ipr;
	6'h32: q = ielr;
	6'h33: q = pioc;
	6'h34: q = diag;
	6'h38: q = mask[15:8];
	6'h39: q = mask[7:0];
	6'h3A: q = act[15:8];
	6'h3B: q = act[7:0];
	6'h3E: q = {ivr_hi, top_line};               // +F8 IVR
	6'h3F: q = {4'h0, top_line};                 // +FC ACK
	default: ;
	endcase
end
assign reg_dout = {q, 8'hFF};

endmodule
