//============================================================================
//  catseye — HP 98550A "Catseye" frame-buffer controller (all 8 planes).
//
//  The card carries eight identical Catseye ASICs, one per bit plane.
//  Every one sees every write, and reads are ORed.  Plane n acts on
//  register writes whose enable bit 8+n is set.  This module is all eight
//  collapsed into one byte-wide engine:
//    - per-plane enables (FBEN, TCWEN, IE, ...) become 8-bit masks;
//    - the replacement rules (PRR, WRR) are kept per plane, because software
//      programs a colour by giving each plane its own rule;
//    - the other per-plane registers (TRR, VB, ACNTL, ...) are kept once,
//      written when any write-enabled plane takes them.
//  Reference: MAME video/catseye.cpp (Sven Schnelle), minus its known gaps:
//  the interrupt is not lost for plane 0, and VBLANK_INTRQ clears on write.
//
//  VRAM: 2048 x 1024 bytes per bank, 1 byte = 1 pixel, bit n = plane n.
//  Bank 0 = video, bank 1 = overlay.  It lives outside this module, behind
//  the vr_* port (longword address {bank, y[9:0], x[10:2]}).
//
//  Implemented: host pixel writes through PRR in byte mode and bit mode
//  (ACNTL $100), window move with WRR, clipping, source plane select, the
//  TRR=$F0 pattern fill, STATUS, VBLANK and window-move interrupts.
//  The drawing engine (RUG_SC), as Domain/OS's driver (/sys/mgrs/dtm_kat) uses
//  it.  Every operation takes the colour from COLOR through the PRR rules, on
//  the planes FBEN enables, inside the clip rectangle:
//    $90  the window move;
//    $D0  a filled triangle, corners (W, H), (SX, SY), (DX, DY).  The driver
//         draws a rectangle x..x+w-1, y..y+h-1 as two triangles with corners
//         at x-1, y-1, x+w-1, y+h-1, so the fill takes a pixel on a right or
//         bottom edge and leaves one on a left or top edge;
//    $10  a line from (SX, SY) to (DX, DY), both ends drawn (Bresenham, the
//         pixels of MAME's draw_line);  $50 the same with a line type;
//    $30  a circle, centre (X, SY), radius H, started by a write to X at
//         +$4300 (the pixels of the driver's own software circle);  $70 the
//         same with a line type;  $F0 the circle filled.
//  Line type: LINEPATH is the 16-bit pattern, bit 15 first, a 1 draws;
//  LINETYPE is {repeat reload, repeat count, pattern bit}: the count runs up
//  to 15, then reloads and the pattern moves on a bit (the driver writes
//  16 - repeat into both).  Inferred from the driver, like the rest: on a
//  circle the pattern here advances per step of the octant walk, and the
//  filled circle is the outline's interior.
//  Not yet: blink.
//
//  Packed bit mode (the A1416A "Kathmandu"; STATUS bit 9 once software has
//  set it, the card ROM's flag packed_bit until then): the host window
//  is one bit per pixel, 256 bytes per row (2048 pixels): byte offset A holds
//  pixels 8*(A & 0xFF) .. +7 of row A >> 8, bit 7 leftmost, so every byte lane
//  covers 8 pixels and a longword 32.  The A1416A card ROM draws its console
//  this way (its alternative init table leaves ACNTL $100 set; the console
//  writes rows $100 apart).  Each longword is a read-modify-write of eight
//  VRAM longwords.
//
//  Bit mode (MAME vram_r_bit / vram_w_bit): a 16-bit host access addresses
//  the aligned group of 16 pixels around its byte address (address bits 3:0
//  ignored), data bit 15 = the leftmost pixel.  A write gives every enabled
//  plane its data bit through that plane's PRR rule; a byte write touches its
//  8 pixels only, and a longword write applies the high word, then the low
//  one, to the same group.  A read returns, per pixel, "any plane set", or
//  the plane PLANEMODE selects.  Here it is a read-modify-write of the group's
//  four VRAM longwords.
//
//  Ports:
//    reg_*  16-bit register access, word index (byte offset >> 1) within
//           $564000-$5648FF; one access per reg_cs; dout combinational.
//    cpu_*  host VRAM longword access ($200000-$3FFFFF): held req, ack pulse.
//============================================================================

module catseye
#(
	parameter FRAME_CLKS = 549_634,     // 33 MHz / 60.04 Hz
	parameter VBL_CLKS   = 21_654,      // 42 of 1066 lines
	parameter DEBUG_RING = 0            // 1: F4-F7 events on dbg_ev (about 600 ALMs)
)
(
	input             clk,
	input             reset,
	input             card_reset,       // write to $560001: registers to defaults

	input             reg_cs,
	input             reg_we,
	input      [10:0] reg_word,
	input       [1:0] reg_be,           // [1] = D15:8, [0] = D7:0
	input      [15:0] reg_din,
	output reg [15:0] reg_dout,

	input             cpu_req,
	input             cpu_we,
	input      [20:2] cpu_addr,
	input       [3:0] cpu_be,
	input      [31:0] cpu_wdata,
	output reg        cpu_ack,
	output reg [31:0] cpu_rdata,

	output reg        vr_req,
	output reg        vr_we,
	output reg [21:2] vr_addr,
	output reg  [3:0] vr_be,
	output reg [31:0] vr_wdata,
	input             vr_ack,
	input      [31:0] vr_rdata,

	output            irq,
	output reg        in_vblank,
	output reg  [7:0] display_enable,
	output            busy,
	output reg        unsupported,
	input             packed_bit,    // A1416A: bit mode is packed 1 bpp (see above)

	// debug ring (board readout, only with DEBUG_RING = 1): each distinct kind of operation once
	//   F4 mover start {rugsc, trr, trrctl, vb (high bytes), fben, wrr plane 0,
	//      wrr plane 7, planemode[15:12], topcat, bank, clip on, bit mode}
	//   F5 follows it  {color, planemode[11:8], 0, w, h, dx, dy[11:4]}
//   a triangle, line or circle is not filtered and has F8 {W, H, SX, SY} and
//   F9 {colour, X, DX, DY, LINETYPE[8:0]} after its F4
	//   F6 host write  {acntl hi, fben 0, fben 1, prr plane 0, prr plane 7, be, addr[20:2]}
	//   F7 write to a register the model does not have {word, be, data}
	output reg        dbg_ev_stb,
	output reg [63:0] dbg_ev
);

//----------------------------------------------------------------------------
// Registers
//----------------------------------------------------------------------------
reg  [7:0] blink_en, sync_en, wm_ie, vbl_ie, wm_pend, vbl_pend;
reg  [7:0] fben   [0:1];
reg  [7:0] tcwen  [0:1];
reg  [7:0] tcren  [0:1];
reg [15:0] prr    [0:1][0:7];
reg [15:0] wrr    [0:1][0:7];
reg [15:0] trr    [0:1];
reg [15:0] trrctl [0:1];
reg [15:0] color  [0:1];
reg [15:0] vb     [0:1];
reg [15:0] planemode [0:1];
reg [15:0] acntl;
reg [15:0] misc, rugsc, wmx, linepath, linetype;
reg [15:0] wm_w, wm_h, wm_sx, wm_sy, wm_dx, wm_dy;
reg [15:0] clip_l, clip_r, clip_t, clip_b;
reg [15:0] status;
// Pattern RAM: per plane p, 32 words {bank, row}; host word $200/$300 + 16p + row.
// Eight small RAMs read asynchronously (MLABs), see the generate block below.
wire [15:0] pat_host_q;                       // host read data
wire        pat_host = (reg_word[10:7] == 4'b0100) || (reg_word[10:7] == 4'b0110);

function [15:0] combine;
	input [15:0] old, nw;
	input  [1:0] be;
	combine = {be[1] ? nw[15:8] : old[15:8], be[0] ? nw[7:0] : old[7:0]};
endfunction

// OR, over the planes whose read enable is clear, of a per-plane register
function [15:0] or_planes;
	input [127:0] v;      // 8 x 16
	input   [7:0] ren;
	integer n;
	begin
		or_planes = 16'd0;
		for (n = 0; n < 8; n = n + 1)
			if (!ren[n]) or_planes = or_planes | v[n*16 +: 16];
	end
endfunction

wire [127:0] prr0_v = {prr[0][7], prr[0][6], prr[0][5], prr[0][4], prr[0][3], prr[0][2], prr[0][1], prr[0][0]};
wire [127:0] prr1_v = {prr[1][7], prr[1][6], prr[1][5], prr[1][4], prr[1][3], prr[1][2], prr[1][1], prr[1][0]};
wire [127:0] wrr0_v = {wrr[0][7], wrr[0][6], wrr[0][5], wrr[0][4], wrr[0][3], wrr[0][2], wrr[0][1], wrr[0][0]};
wire [127:0] wrr1_v = {wrr[1][7], wrr[1][6], wrr[1][5], wrr[1][4], wrr[1][3], wrr[1][2], wrr[1][1], wrr[1][0]};

wire wm_busy;
assign busy = wm_busy;

always @(*) begin
	reg_dout = 16'h0000;
	if (pat_host) reg_dout = pat_host_q;
	else case (reg_word)
	11'h020: reg_dout = in_vblank ? 16'hFF00 : 16'h0000;
	11'h022: reg_dout = wm_busy ? {fben[0], 8'h00} : 16'h0000;
	// START_WMOVE reads back the planes still moving: BASIC/WS polls this,
	// not WMOVE_ACTIVE, before it programs the next move (MAME's moves are
	// instant, so it returns 0 there)
	11'h04E: reg_dout = wm_busy ? {fben[0], 8'h00} : 16'h0000;
	11'h024: reg_dout = {vbl_pend, 8'h00};
	11'h026: reg_dout = {wm_pend, 8'h00};
	11'h040: reg_dout = {display_enable, 8'h00};
	11'h042: reg_dout = {sync_en, 8'h00};
	11'h044, 11'h284: reg_dout = {tcwen[0], 8'h00};
	11'h046, 11'h282: reg_dout = {8'h00, tcren[0]};
	11'h048, 11'h280: reg_dout = {fben[0], 8'h00};
	11'h04A: reg_dout = {wm_ie, 8'h00};
	11'h04C: reg_dout = {vbl_ie, 8'h00};
	11'h050: reg_dout = {blink_en, 8'h00};
	11'h075, 11'h281: reg_dout = or_planes(prr0_v, tcren[0]);
	11'h077, 11'h283: reg_dout = or_planes(wrr0_v, tcren[0]);
	11'h079, 11'h108, 11'h188: reg_dout = wm_sx;
	11'h07B, 11'h109, 11'h189: reg_dout = wm_sy;
	11'h07D, 11'h10A, 11'h18A: reg_dout = wm_dx;
	11'h07F, 11'h10B, 11'h18B: reg_dout = wm_dy;
	11'h081, 11'h104, 11'h184: reg_dout = wm_w;
	11'h083, 11'h105, 11'h185: reg_dout = wm_h;
	11'h102: reg_dout = misc;
	11'h103: reg_dout = rugsc;
	11'h106: reg_dout = linepath;
	11'h107: reg_dout = linetype;
	11'h10C: reg_dout = clip_l;
	11'h10D: reg_dout = clip_r;
	11'h10E: reg_dout = clip_t;
	11'h10F: reg_dout = clip_b;
	11'h285, 11'h385: reg_dout = 16'h0100;      // BARC rev
	11'h286: reg_dout = tcren[0] == 8'hFF ? 16'h0 : trr[0];
	11'h287: reg_dout = tcren[0] == 8'hFF ? 16'h0 : color[0];
	11'h288: reg_dout = tcren[0] == 8'hFF ? 16'h0 : vb[0];
	11'h289: reg_dout = tcren[0] == 8'hFF ? 16'h0 : trrctl[0];
	11'h28A: reg_dout = tcren[0] == 8'hFF ? 16'h0 : acntl;
	11'h28B: reg_dout = tcren[0] == 8'hFF ? 16'h0 : planemode[0];
	11'h380: reg_dout = {fben[1], 8'h00};
	11'h381: reg_dout = or_planes(prr1_v, tcren[1]);
	11'h382: reg_dout = {tcren[1], 8'h00};
	11'h383: reg_dout = or_planes(wrr1_v, tcren[1]);
	11'h384: reg_dout = {tcwen[1], 8'h00};
	11'h386: reg_dout = tcren[1] == 8'hFF ? 16'h0 : trr[1];
	11'h387: reg_dout = tcren[1] == 8'hFF ? 16'h0 : color[1];
	11'h388: reg_dout = tcren[1] == 8'hFF ? 16'h0 : vb[1];
	11'h389: reg_dout = tcren[1] == 8'hFF ? 16'h0 : trrctl[1];
	11'h38A: reg_dout = tcren[1] == 8'hFF ? 16'h0 : acntl;
	11'h38B: reg_dout = tcren[1] == 8'hFF ? 16'h0 : planemode[1];
	// STATUS: ready, no daughterboard, sticky bits, live vblank
	// bit 0: window mover busy (HP-UX 9's ITE spins on it, byte at $564801,
	// before every glyph); bit 4: vertical blank
	11'h400: reg_dout = 16'h000A | (status & ~16'h0011) | (in_vblank ? 16'h0010 : 16'h0) | {15'd0, wm_busy};
	default: reg_dout = 16'h0000;
	endcase
end

//----------------------------------------------------------------------------
// Video timing stand-in: VBLANK at the 98550A's 60.04 Hz until real scanout
//----------------------------------------------------------------------------
reg [$clog2(FRAME_CLKS)-1:0] frame_cnt;
always @(posedge clk) begin
	if (reset) begin frame_cnt <= 0; in_vblank <= 0; end
	else begin
		frame_cnt <= (frame_cnt == FRAME_CLKS - 1) ? 0 : frame_cnt + 1'd1;
		in_vblank <= frame_cnt >= FRAME_CLKS - VBL_CLKS;
	end
end
wire vbl_rise = (frame_cnt == FRAME_CLKS - VBL_CLKS);

assign irq = |(wm_ie & wm_pend) || |(vbl_ie & vbl_pend);

//----------------------------------------------------------------------------
// Replacement rules: rule bit 3-{s,d} (0 clear, 3 source, 6 xor, 15 set...)
//----------------------------------------------------------------------------
function [7:0] apply_rules;
	input  [7:0] s, d, en;
	input [31:0] rules;       // 8 x 4
	integer n;
	reg [3:0] r;
	begin
		for (n = 0; n < 8; n = n + 1) begin
			r = rules[n*4 +: 4];
			apply_rules[n] = en[n] ? r[3 - {s[n], d[n]}] : d[n];
		end
	end
endfunction

function [31:0] host_rules;      // PRR bits 11:8 of each plane
	input bank;
	integer n;
	for (n = 0; n < 8; n = n + 1) host_rules[n*4 +: 4] = prr[bank][n][11:8];
endfunction

function [31:0] wm_rules;        // WRR bits 3:0 of each plane
	input bank;
	integer n;
	for (n = 0; n < 8; n = n + 1) wm_rules[n*4 +: 4] = wrr[bank][n][3:0];
endfunction

// does any enabled plane's rule read the source / the destination?
function uses_src;
	input [31:0] rules;
	input  [7:0] en;
	integer n;
	reg [3:0] r;
	begin
		uses_src = 0;
		for (n = 0; n < 8; n = n + 1) begin
			r = rules[n*4 +: 4];
			if (en[n] && r != 4'd0 && r != 4'd5 && r != 4'd10 && r != 4'd15) uses_src = 1;
		end
	end
endfunction

function uses_dst;
	input [31:0] rules;
	input  [7:0] en;
	integer n;
	reg [3:0] r;
	begin
		uses_dst = (en != 8'hFF);   // planes left alone must be preserved
		for (n = 0; n < 8; n = n + 1) begin
			r = rules[n*4 +: 4];
			if (en[n] && r != 4'd0 && r != 4'd3 && r != 4'd12 && r != 4'd15) uses_dst = 1;
		end
	end
endfunction

//----------------------------------------------------------------------------
// Register writes and the window-move trigger
//----------------------------------------------------------------------------
wire [15:0] d = reg_din;
wire        hi = reg_be[1];
reg         trig;            // T-register write: start a move on each FB-enabled bank
reg         trig_topcat;     // START_WMOVE: video bank only
reg         unk_w;           // debug: a write no register took
// Packed or unpacked bit mode: STATUS bit 9 chooses (Domain/OS's driver sets
// it for its glyph cache, 256 bytes a row, and clears it for 2048 bytes a
// row); until software has ever set it, the card ROM's flag does (the boot
// ROM's console on the A1416A).
reg         st9_used;
wire        pk_now = st9_used ? status[9] : packed_bit;
integer     n;

always @(posedge clk) begin
	trig        <= 0;
	trig_topcat <= 0;
	unk_w       <= 0;
	if (reset || card_reset) begin
		blink_en <= 0; sync_en <= 0; wm_ie <= 0; vbl_ie <= 0;
		display_enable <= 8'hFF;
		fben[0] <= 0; fben[1] <= 0; tcwen[0] <= 0; tcwen[1] <= 0; tcren[0] <= 0; tcren[1] <= 0;
		for (n = 0; n < 8; n = n + 1) begin
			prr[0][n] <= 0; prr[1][n] <= 0; wrr[0][n] <= 0; wrr[1][n] <= 0;
		end
		trr[0] <= 0; trr[1] <= 0; trrctl[0] <= 0; trrctl[1] <= 0; color[0] <= 0; color[1] <= 0;
		vb[0] <= 0; vb[1] <= 0; planemode[0] <= 0; planemode[1] <= 0; acntl <= 0;
		misc <= 0; rugsc <= 0; wmx <= 0; linepath <= 0; linetype <= 0;
		wm_w <= 0; wm_h <= 0; wm_sx <= 0; wm_sy <= 0; wm_dx <= 0; wm_dy <= 0;
		clip_l <= 0; clip_r <= 0; clip_t <= 0; clip_b <= 0;
		if (reset) begin status <= 0; wm_pend <= 0; vbl_pend <= 0; st9_used <= 0; end
	end
	else begin
		if (vbl_rise) vbl_pend <= vbl_pend | vbl_ie;
		if (wm_done) begin
			if (wm_done_topcat) wm_pend <= wm_pend | wm_ie;
			status <= status | 16'h0004;
		end
		if (cpu_wrote) status <= status | 16'h0004;

		if (reg_cs && reg_we) begin
			if (pat_host) ;                     // pattern RAM: written below
			else case (reg_word)
			11'h024: vbl_pend <= 0;
			11'h026: wm_pend <= 0;
			11'h040: if (hi) display_enable <= d[15:8];
			11'h042: if (hi) sync_en <= d[15:8];
			11'h044, 11'h284: if (hi) tcwen[0] <= d[15:8];
			11'h046, 11'h282: if (hi) tcren[0] <= d[7:0];
			11'h048, 11'h280: if (hi) fben[0] <= d[15:8];
			11'h04A: if (hi) wm_ie <= d[15:8];
			11'h04C: if (hi) vbl_ie <= d[15:8];
			11'h04E: if (|tcwen[0]) trig_topcat <= 1;
			11'h050: if (hi) blink_en <= d[15:8];
			11'h075, 11'h281: for (n = 0; n < 8; n = n + 1) if (tcwen[0][n]) prr[0][n] <= combine(prr[0][n], d, reg_be);
			11'h077, 11'h283: for (n = 0; n < 8; n = n + 1) if (tcwen[0][n]) wrr[0][n] <= combine(wrr[0][n], d, reg_be);
			11'h079, 11'h108: wm_sx <= combine(wm_sx, d, reg_be);
			11'h07B, 11'h109: wm_sy <= combine(wm_sy, d, reg_be);
			11'h07D, 11'h10A: wm_dx <= combine(wm_dx, d, reg_be);
			11'h07F, 11'h10B: wm_dy <= combine(wm_dy, d, reg_be);
			11'h081, 11'h104: wm_w  <= combine(wm_w,  d, reg_be);
			11'h083, 11'h105: wm_h  <= combine(wm_h,  d, reg_be);
			11'h100: begin
				wmx   <= combine(wmx,   d, reg_be);
				wm_sx <= combine(wm_sx, d, reg_be);
				wm_dx <= combine(wm_dx, d, reg_be);
			end
			11'h180: begin
				wmx   <= combine(wmx,   d, reg_be);
				wm_sx <= combine(wm_sx, d, reg_be);
				wm_dx <= combine(wm_dx, d, reg_be);
				trig  <= 1;
			end
			11'h102: misc     <= combine(misc, d, reg_be);
			11'h103: rugsc    <= combine(rugsc, d, reg_be);
			11'h106: linepath <= combine(linepath, d, reg_be);
			11'h107: linetype <= combine(linetype, d, reg_be);
			11'h10C: clip_l   <= combine(clip_l, d, reg_be);
			11'h10D: clip_r   <= combine(clip_r, d, reg_be);
			11'h10E: clip_t   <= combine(clip_t, d, reg_be);
			11'h10F: clip_b   <= combine(clip_b, d, reg_be);
			11'h184: begin wm_w  <= combine(wm_w,  d, reg_be); trig <= 1; end
			11'h185: begin wm_h  <= combine(wm_h,  d, reg_be); trig <= 1; end
			11'h188: begin wm_sx <= combine(wm_sx, d, reg_be); trig <= 1; end
			11'h189: begin wm_sy <= combine(wm_sy, d, reg_be); trig <= 1; end
			11'h18A: begin wm_dx <= combine(wm_dx, d, reg_be); trig <= 1; end
			11'h18B: begin wm_dy <= combine(wm_dy, d, reg_be); trig <= 1; end
			11'h286: if (|tcwen[0]) trr[0]    <= combine(trr[0], d, reg_be);
			11'h287:                color[0]  <= combine(color[0], d, reg_be);
			11'h288: if (|tcwen[0]) vb[0]     <= combine(vb[0], d, reg_be);
			11'h289: if (|tcwen[0]) trrctl[0] <= combine(trrctl[0], d, reg_be);
			11'h28A: if (|tcwen[0]) acntl     <= combine(acntl, d, reg_be);
			11'h28B:                planemode[0] <= combine(planemode[0], d, reg_be);
			11'h380: if (hi) fben[1]  <= d[15:8];
			11'h381: for (n = 0; n < 8; n = n + 1) if (tcwen[1][n]) prr[1][n] <= combine(prr[1][n], d, reg_be);
			11'h382: if (hi) tcren[1] <= d[15:8];
			11'h383: for (n = 0; n < 8; n = n + 1) if (tcwen[1][n]) wrr[1][n] <= combine(wrr[1][n], d, reg_be);
			11'h384: if (hi) tcwen[1] <= d[15:8];
			11'h386: if (|tcwen[1]) trr[1]    <= combine(trr[1], d, reg_be);
			11'h387:                color[1]  <= combine(color[1], d, reg_be);
			11'h388: if (|tcwen[1]) vb[1]     <= combine(vb[1], d, reg_be);
			11'h389: if (|tcwen[1]) trrctl[1] <= combine(trrctl[1], d, reg_be);
			11'h38A: if (|tcwen[1]) acntl     <= combine(acntl, d, reg_be);
			11'h38B: if (|tcwen[1]) planemode[1] <= combine(planemode[1], d, reg_be);
			11'h400: begin
				status <= combine(status, d, reg_be);
				if (reg_be[1] && d[9]) st9_used <= 1;
			end
			default: unk_w <= 1;
			endcase
		end
	end
end

//----------------------------------------------------------------------------
// VRAM engine: host accesses and the window mover share the vr_* port
//
// The mover walks the rectangle in the overlap-safe order (bottom-up when
// the destination is below the source, right-to-left when it is right of
// it).  Each step handles a group: four pixels when they fill one aligned
// destination longword, sit at the same alignment in the source, and are
// all in_clip the clip rectangle; otherwise one pixel.  The destination
// longword is held in a write-back line (dc_*) and the source longword in a
// read line (sc_*), so a step whose data is present takes one clock and a
// full-screen clear costs one VRAM write per four pixels.
//----------------------------------------------------------------------------
localparam E_IDLE   = 4'd0;
localparam E_HREAD  = 4'd1;   // host: read the longword
localparam E_HWRITE = 4'd2;   // host: write it back (per bank)
localparam E_PIX    = 4'd3;   // mover: next group
localparam E_SRC    = 4'd4;   // mover: source longword read in flight
localparam E_FLUSH  = 4'd5;   // mover: destination line write-back in flight
localparam E_DST    = 4'd6;   // mover: destination longword read in flight
localparam E_END    = 4'd7;   // mover: final write-back, next bank
localparam E_RSET   = 4'd8;   // triangle / line / circle: set-up steps (r_step)
localparam E_CIRC   = 4'd9;   // circle: the next point or span

reg   [3:0] es;
reg         h_bank;           // host write: bank being written
reg  [31:0] h_old;
reg         h_bit;            // host access in bit mode
reg   [2:0] h_k;              // bit mode: longword of the 16- (32-) pixel group
reg         h_pk;             // packed bit mode for this access
reg  [31:0] h_bits;           // bit mode: read result being gathered
reg         cpu_wrote;

// mover state
reg         m_bank;
reg  [11:0] m_col, m_line;     // current offsets into the rectangle
reg         m_left, m_up;      // iterate right-to-left / bottom-to-top
reg         m_need_src, m_need_dst, m_pat;
reg  [31:0] m_rules;
reg   [7:0] m_en;
reg         m_srcsel;          // planemode: take one plane from a bank
reg   [3:0] m_srcplane;
// one-line caches
reg  [21:2] sc_tag;  reg sc_v;  reg [31:0] sc_data;
reg  [21:2] dc_tag;  reg dc_v;  reg [31:0] dc_data; reg [3:0] dc_valid, dc_dirty;
reg         wm_done, wm_done_topcat;
reg         pend_bank1;        // a T-trigger with both banks enabled

assign wm_busy = (es >= E_PIX);

// ---- triangle, line and circle state ----
// Triangle: the bounding box (clamped to the frame buffer) is walked left to
// right, top to bottom.  Each edge i has a function E = A*x + B*y + C whose
// sign says which side a pixel is on (t_ng: the inside is the negative side;
// the left / top tie rule is folded into C): t_e is its value at the current
// pixel, t_r at the row's start, and t_e + 3A that three pixels to the right.
// A span (m_span, the filled circle's rows) is the same walk with no edges.
reg                m_draw, m_tri, m_span, m_pt, m_dash;
reg          [7:0] m_color;
reg          [2:0] r_step;
reg                r_bank, r_circ;
reg         [11:0] d_x, d_y, t_xmin, t_xmax, t_ymax;
reg  signed [13:0] t_a [0:2], t_b [0:2];
reg  signed [15:0] t_a3 [0:2];                      // 3A
reg  signed [26:0] t_e [0:2], t_r [0:2];
reg  signed [27:0] t_ar;                            // twice the area, signed by the winding
reg                t_empty, t_ng;
wire signed [26:0] t_f [0:2];
assign t_f[0] = t_e[0] + t_a3[0];
assign t_f[1] = t_e[1] + t_a3[1];
assign t_f[2] = t_e[2] + t_a3[2];
wire         [2:0] t_o_cur = {t_e[2][26], t_e[1][26], t_e[0][26]} ^ {3{~t_ng}};   // outside edge i
wire         [2:0] t_o_3   = {t_f[2][26], t_f[1][26], t_f[0][26]} ^ {3{~t_ng}};
// Line (Bresenham): l_x walks the major axis from the start point.  Walking
// in the negative direction takes the tie the other way, which gives the
// pixels of the same line walked from its other end (MAME's draw_line
// always goes left to right).  A circle's points go through l_x / l_y too.
reg  signed [12:0] l_x, l_y, l_x2;
reg  signed [14:0] l_e, l_horiz, l_diago;
reg                l_swap, l_down, l_rev;
wire signed [12:0] l_px = l_swap ? l_y : l_x;
wire signed [12:0] l_py = l_swap ? l_x : l_y;
wire               l_oob = l_px[12] || l_px[11] || l_py[12] || l_py[11:10] != 2'd0;
// Line type
reg          [3:0] p_cnt, p_idx;
wire               p_bit = linepath[4'd15 - p_idx];
// Circle: the driver's software circle.  Step c_i runs from 0 up while the
// radius c_rr comes down; each step draws the eight points (+-rr, +-i),
// (+-i, +-rr) (c_ph), or for the filled circle the rows +-i (and, when the
// radius is about to drop, the rows +-rr).
reg  signed [12:0] c_i, c_rr;
reg  signed [13:0] c_d, c_a, c_b;
reg          [2:0] c_ph;
reg                c_fill, c_done;
wire signed [12:0] c_cx  = wmx[12:0], c_cy = wm_sy[12:0];
wire signed [13:0] c_d1  = c_d + c_a + 14'sd2;
wire signed [13:0] c_d2  = c_d1 + c_b + 14'sd2;
wire               c_dn  = !c_d1[13];                              // the radius drops after this step
wire               c_decp = (c_i == 0) ? (c_rr == 13'sd1) : (c_i < c_rr && c_dn);
wire               c_last = (c_i == c_rr) || (c_i == 0 && c_rr <= 13'sd1);
// outline point c_ph: bit 2 swaps the axes, bit 1 the sign of rr, bit 0 of i
wire signed [12:0] c_si  = c_ph[0] ? -c_i  : c_i;
wire signed [12:0] c_sr  = c_ph[1] ? -c_rr : c_rr;
wire               c_pskip = (c_i == 0 && c_ph[0]) || (c_rr == 0 && c_ph[1]) || (c_i == c_rr && !c_ph[2]);
// span c_ph: 0, 1 the rows -i, +i (half width rr); 2, 3 the rows -rr, +rr (half width i)
wire signed [12:0] c_ro  = c_ph[1] ? (c_ph[0] ? c_rr : -c_rr) : (c_ph[0] ? c_i : -c_i);
wire signed [12:0] c_hw  = c_ph[1] ? c_i : c_rr;
wire signed [13:0] c_row = c_cy + c_ro;
wire signed [13:0] c_xl  = c_cx - c_hw, c_xr = c_cx + c_hw;
wire               c_sskip = (c_ph[0] && c_ro == 0) || (c_ph[1] && (!c_decp || c_i == c_rr)) ||
                             c_row < 0 || c_row > 14'sd1023 || c_xr < 0 || c_xl > 14'sd2047;

wire [11:0] sx = wm_sx[11:0] + m_col;
wire [11:0] sy = wm_sy[11:0] + m_line;
wire [11:0] dx = !m_draw ? wm_dx[11:0] + m_col  : m_tri ? d_x : l_px[11:0];
wire [11:0] dy = !m_draw ? wm_dy[11:0] + m_line : m_tri ? d_y : l_py[11:0];
wire        t_in_cur = m_span || t_o_cur == 3'd0;
wire        t_in_3   = m_span || t_o_3 == 3'd0;
wire        t_out_4  = !m_span && |(t_o_cur & t_o_3);
wire        t_room4  = dx[1:0] == 2'd0 && {1'b0, d_x} + 13'd3 <= {1'b0, t_xmax};

function in_clip;
	input [11:0] x, y;
	in_clip = !misc[7] ||
	         !($signed({4'b0, y}) < $signed(clip_t) || $signed({4'b0, y}) > $signed(clip_b) ||
	           $signed({4'b0, x}) < $signed(clip_l) || $signed({4'b0, x}) > $signed(clip_r));
endfunction

// group of four: the aligned destination longword around dx
wire [11:0] gx0   = {dx[11:2], 2'b00};               // leftmost pixel of the longword
wire        g4    = (m_draw ? (m_tri && t_room4 && t_in_cur && t_in_3) :
                     (m_left ? (dx[1:0] == 2'd3 && m_col >= 12'd3)
                             : (dx[1:0] == 2'd0 && m_col + 12'd3 < wm_w[11:0])) &&
                     (!m_need_src || m_pat || sx[1:0] == dx[1:0])) &&
                    in_clip(gx0, dy) && in_clip(gx0 + 12'd3, dy);
wire        draw_out = m_tri ? !t_in_cur : (l_oob || (m_dash && !m_pt && !p_bit));   // this pixel is not drawn
wire        t_skip4  = m_draw && m_tri && t_room4 && t_out_4;   // nor are the next three
wire        clipped = !g4 && (!in_clip(dx, dy) || (m_draw && draw_out));
wire  [2:0] d_n      = (g4 || t_skip4) ? 3'd4 : 3'd1;
wire        d_rowend = {1'b0, d_x} + {10'd0, d_n} > {1'b0, t_xmax};
wire  [3:0] g_lanes = g4 ? 4'hF : (4'b0001 << (2'd3 - dx[1:0]));   // lane 3 = byte 0
wire        src_bank = m_srcsel ? m_srcplane[3] : m_bank;
wire [21:2] s_la = {src_bank, sy[9:0], sx[10:2]};
wire [21:2] d_la = {m_bank, dy[9:0], dx[10:2]};
// pixel at x = gx0 + i sits in lane 3-i; for one pixel the source byte
// moves from lane 3-sx[1:0] to lane 3-dx[1:0]
wire [31:0] s_word = g4 ? sc_data : ({24'd0, sc_data[(2'd3 - sx[1:0])*8 +: 8]} << ((2'd3 - dx[1:0]) * 8));

// source as the rules see it: whole bytes, or one plane replicated
function [7:0] src_view;
	input [7:0] b;
	src_view = m_srcsel ? {8{b[m_srcplane[2:0]]}} : b;
endfunction

// pattern bytes for the four pixels of the destination longword
// One RAM per plane.  The mover reads row dy of all eight at once; the host
// uses the read port when the mover is idle (a host read of a pattern
// register during a window move returns the mover's row).
wire [15:0] pat_q [0:7];
wire        pat_we   = reg_cs && reg_we && pat_host && |tcwen[reg_word[8]];
wire  [4:0] pat_ha   = {reg_word[8], reg_word[3:0]};
genvar gl, gp;
generate for (gp = 0; gp < 8; gp = gp + 1) begin : g_patram
	// high and low bytes apart, so a byte write needs no read-modify-write.
	// Separate modules: Quartus 17 won't infer a RAM declared in a generate.
	wire [4:0] ra = wm_busy ? {m_bank, dy[3:0]} : pat_ha;
	wire       pw = pat_we && reg_word[6:4] == gp;
	catseye_patram u_hi(.clk(clk), .we(pw && reg_be[1]), .wa(pat_ha), .d(reg_din[15:8]), .ra(ra), .q(pat_q[gp][15:8]));
	catseye_patram u_lo(.clk(clk), .we(pw && reg_be[0]), .wa(pat_ha), .d(reg_din[7:0]),  .ra(ra), .q(pat_q[gp][7:0]));
end endgenerate
assign pat_host_q = pat_q[reg_word[6:4]];

wire [31:0] pat_word;
generate for (gl = 0; gl < 4; gl = gl + 1) begin : g_lane
	for (gp = 0; gp < 8; gp = gp + 1) begin : g_plane
		assign pat_word[gl*8 + gp] = pat_q[gp][{dx[3:2], 2'd3 - gl[1:0]}];
	end
end endgenerate

wire [31:0] op_word;
generate for (gl = 0; gl < 4; gl = gl + 1) begin : g_op
	assign op_word[gl*8 +: 8] = apply_rules(m_pat ? pat_word[gl*8 +: 8] : m_draw ? m_color : src_view(s_word[gl*8 +: 8]),
	                                        dc_data[gl*8 +: 8], m_en,
	                                        m_pat ? {8{4'd3}} : m_rules);
end endgenerate

// what this step still lacks
wire        src_line_dirty = dc_v && dc_tag == s_la && |dc_dirty;   // flush before reading it
wire        src_ok = !m_need_src || m_pat || (sc_v && sc_tag == s_la && !src_line_dirty);
wire        dst_hit = dc_v && dc_tag == d_la;
wire        dst_ok  = dst_hit && (!m_need_dst || (dc_valid & g_lanes) == g_lanes);
wire        row_end = m_left ? (m_col < (g4 ? 12'd4 : 12'd1)) : (m_col + (g4 ? 12'd4 : 12'd1) >= wm_w[11:0]);

// start conditions
wire        bank1_only = (fben[0] == 0);
wire        start_t    = trig && (|fben[0] || |fben[1]);
wire        start_tc   = trig_topcat && |fben[0];

task automatic setup_move;
	input bank;
	begin
		m_bank     <= bank;
		m_draw     <= 0;
		m_up       <= wm_dy[11:0] > wm_sy[11:0];
		m_left     <= wm_dx[11:0] > wm_sx[11:0];
		m_line     <= (wm_dy[11:0] > wm_sy[11:0]) ? wm_h[11:0] - 12'd1 : 12'd0;
		m_col      <= (wm_dx[11:0] > wm_sx[11:0]) ? wm_w[11:0] - 12'd1 : 12'd0;
		m_pat      <= trrctl[bank][8];
		m_rules    <= wm_rules(bank);
		m_en       <= fben[bank];
		m_need_src <= !trrctl[bank][8] && uses_src(wm_rules(bank), fben[bank]);
		m_need_dst <= trrctl[bank][8] ? (fben[bank] != 8'hFF) : uses_dst(wm_rules(bank), fben[bank]);
		m_srcsel   <= planemode[bank][12];
		m_srcplane <= planemode[bank][11:8];
		sc_v <= 0; dc_v <= 0; dc_valid <= 0; dc_dirty <= 0;
	end
endtask

// corners / end points as signed numbers
wire signed [12:0] c_x0 = wm_w[12:0],  c_y0 = wm_h[12:0];
wire signed [12:0] c_x1 = wm_sx[12:0], c_y1 = wm_sy[12:0];
wire signed [12:0] c_x2 = wm_dx[12:0], c_y2 = wm_dy[12:0];
function signed [12:0] min3; input signed [12:0] a, b, c;
	min3 = (a <= b && a <= c) ? a : (b <= c) ? b : c;
endfunction
function signed [12:0] max3; input signed [12:0] a, b, c;
	max3 = (a >= b && a >= c) ? a : (b >= c) ? b : c;
endfunction
wire signed [12:0] c_xlo = min3(c_x0, c_x1, c_x2), c_xhi = max3(c_x0, c_x1, c_x2);
wire signed [12:0] c_ylo = min3(c_y0, c_y1, c_y2), c_yhi = max3(c_y0, c_y1, c_y2);
wire signed [13:0] c_adx = (c_x2 > c_x1) ? c_x2 - c_x1 : c_x1 - c_x2;
wire signed [13:0] c_ady = (c_y2 > c_y1) ? c_y2 - c_y1 : c_y1 - c_y2;
wire signed [12:0] t_cx [0:2];
wire signed [12:0] t_cy [0:2];
assign t_cx[0] = c_x0; assign t_cy[0] = c_y0;
assign t_cx[1] = c_x1; assign t_cy[1] = c_y1;
assign t_cx[2] = c_x2; assign t_cy[2] = c_y2;
integer            ti;
// the line's start and end along its major and minor axes
wire               c_steep = c_ady > c_adx;
wire signed [12:0] c_ma1 = c_steep ? c_y1 : c_x1, c_ma2 = c_steep ? c_y2 : c_x2;
wire signed [12:0] c_mi1 = c_steep ? c_x1 : c_y1, c_mi2 = c_steep ? c_x2 : c_y2;
wire signed [13:0] c_dma = c_steep ? c_ady : c_adx, c_dmi = c_steep ? c_adx : c_ady;

task automatic pat_step;         // the line type moves on a pixel
	begin
		if (p_cnt == 4'd15) begin p_cnt <= linetype[11:8]; p_idx <= p_idx + 4'd1; end
		else p_cnt <= p_cnt + 4'd1;
	end
endtask

task automatic circ_advance;     // the circle's next step
	begin
		c_ph <= 3'd0;
		if (m_dash) pat_step;
		if (c_last) c_done <= 1;
		else if (c_i == 0) c_i <= 13'sd1;
		else begin
			c_a <= c_a + 14'sd2;
			c_i <= c_i + 13'sd1;
			if (c_dn) begin
				c_b <= c_b + 14'sd2;  c_d <= c_d2;  c_rr <= c_rr - 13'sd1;
				if (c_i + 13'sd1 > c_rr - 13'sd1) c_done <= 1;
			end
			else c_d <= c_d1;
		end
	end
endtask

task automatic setup_draw;       // the planes, rules and colour of a triangle / line
	input bank;
	begin
		m_bank     <= bank;
		m_draw     <= 1;
		m_up       <= 0;
		m_left     <= 0;
		m_pat      <= 0;
		m_rules    <= host_rules(bank);
		m_en       <= fben[bank];
		m_color    <= color[bank][15:8];
		m_need_src <= 0;
		m_need_dst <= uses_dst(host_rules(bank), fben[bank]);
		m_srcsel   <= 0;
		m_span     <= 0;
		m_pt       <= 0;
		m_dash     <= 0;
		sc_v <= 0; dc_v <= 0; dc_valid <= 0; dc_dirty <= 0;
	end
endtask

task automatic flush_dst;
	begin
		vr_req <= 1; vr_we <= 1; vr_be <= dc_dirty; vr_addr <= dc_tag; vr_wdata <= dc_data;
	end
endtask

// ---- bit mode ----
// the 16-bit data words of the access and their per-pixel masks
// (lanes: [31:16] is the even word, byte lane 3 = its high byte)
wire [15:0] bw_hi   = cpu_wdata[31:16];
wire [15:0] bw_lo   = cpu_wdata[15:0];
wire [15:0] bm_hi   = {{8{cpu_be[3]}}, {8{cpu_be[2]}}};
wire [15:0] bm_lo   = {{8{cpu_be[1]}}, {8{cpu_be[0]}}};
function [21:2] grp_la;
	input       bank;
	input       pk;
	input [2:0] k;
	grp_la = pk ? {bank, cpu_addr[17:8], cpu_addr[7:2], k} : {bank, cpu_addr[20:4], k[1:0]};
endfunction
wire [21:2] h_la    = h_bit ? grp_la(h_bank, h_pk, h_k) : {h_bank, cpu_addr};

// pixel byte after a bit-mode write: hi/lo = this pixel's data bit in the
// high and low word, mhi/mlo = whether that word's byte enable covers it
function [7:0] bit_pixel;
	input  [7:0] old;
	input        hi, mhi, lo, mlo;
	input  [7:0] en;
	input [31:0] rules;
	reg    [7:0] t;
	begin
		t = old;
		if (mhi) t = apply_rules({8{hi}}, t, en, rules);
		if (mlo) t = apply_rules({8{lo}}, t, en, rules);
		bit_pixel = t;
	end
endfunction

// pixel as a bit-mode read sees it
function bit_read;
	input  [7:0] px;
	input [15:0] pm;          // PLANEMODE of the bank read
	bit_read = (pm == 16'd0) ? |px : px[pm[10:8]];
endfunction

// the four pixels of longword k of the group
wire  [3:0] bn0 = 4'd15 - {h_k[1:0], 2'd0};
wire  [3:0] bn1 = bn0 - 4'd1, bn2 = bn0 - 4'd2, bn3 = bn0 - 4'd3;
wire  [7:0] h_en    = fben[h_bank];
wire [31:0] h_rules = host_rules(h_bank);
wire [15:0] h_pm    = planemode[h_bank];
wire [31:0] bit_wdata = {bit_pixel(h_old[31:24], bw_hi[bn0], bm_hi[bn0], bw_lo[bn0], bm_lo[bn0], h_en, h_rules),
                         bit_pixel(h_old[23:16], bw_hi[bn1], bm_hi[bn1], bw_lo[bn1], bm_lo[bn1], h_en, h_rules),
                         bit_pixel(h_old[15:8],  bw_hi[bn2], bm_hi[bn2], bw_lo[bn2], bm_lo[bn2], h_en, h_rules),
                         bit_pixel(h_old[7:0],   bw_hi[bn3], bm_hi[bn3], bw_lo[bn3], bm_lo[bn3], h_en, h_rules)};
function [7:0] pk_pixel;
	input  [7:0] old;
	input  [4:0] i;           // pixel within the longword, 0 = leftmost
	input  [7:0] en;
	input [31:0] rules;
	pk_pixel = bit_pixel(old, cpu_wdata[5'd31 - i], cpu_be[2'd3 - i[4:3]], 1'b0, 1'b0, en, rules);
endfunction
wire  [4:0] pi0 = {h_k, 2'd0};
wire [31:0] bit_wdata_p = {pk_pixel(h_old[31:24], pi0,        h_en, h_rules),
                           pk_pixel(h_old[23:16], pi0 + 5'd1, h_en, h_rules),
                           pk_pixel(h_old[15:8],  pi0 + 5'd2, h_en, h_rules),
                           pk_pixel(h_old[7:0],   pi0 + 5'd3, h_en, h_rules)};
wire  [3:0] bit_rd = {bit_read(vr_rdata[31:24], h_pm), bit_read(vr_rdata[23:16], h_pm),
                      bit_read(vr_rdata[15:8],  h_pm), bit_read(vr_rdata[7:0],   h_pm)};

always @(posedge clk) begin
	cpu_ack   <= 0;
	cpu_wrote <= 0;
	wm_done   <= 0;
	if (reset) begin
		es <= E_IDLE; vr_req <= 0; unsupported <= 0; pend_bank1 <= 0;
		sc_v <= 0; dc_v <= 0;
	end
	else case (es)
	E_IDLE: begin
		if (start_t || start_tc) begin
			wm_done_topcat <= start_tc;
			if (!start_tc && (rugsc == 16'h00D0 || rugsc == 16'h0010 || rugsc == 16'h0050 ||
			                  rugsc == 16'h0030 || rugsc == 16'h0070 || rugsc == 16'h00F0)) begin
				pend_bank1 <= |fben[0] && |fben[1];
				m_tri      <= (rugsc == 16'h00D0);
				r_circ     <= rugsc[5];
				r_bank     <= bank1_only;
				r_step     <= 3'd0;
				es         <= E_RSET;
			end
			else if (rugsc != 16'h0090 && !start_tc) begin
				// not a command the model knows
				unsupported <= 1;
				wm_done     <= 1;
			end
			else if (wm_w != 0 && wm_h != 0) begin
				pend_bank1 <= start_t && |fben[0] && |fben[1];
				setup_move(start_tc ? 1'b0 : bank1_only);
				es <= E_PIX;
			end
			else
				wm_done <= 1;
		end
		else if (cpu_req && !cpu_ack) begin
			h_bit <= acntl[8];
			h_pk  <= acntl[8] && pk_now;
			h_k   <= 3'd0;
			if (!cpu_we) begin
				h_bank  <= acntl[9];
				vr_req  <= 1; vr_we <= 0; vr_be <= 4'hF;
				vr_addr <= acntl[8] ? grp_la(acntl[9], pk_now, 3'd0) : {acntl[9], cpu_addr};
				es      <= E_HREAD;
			end
			else if (fben[0] == 0 && fben[1] == 0) begin
				cpu_ack <= 1;             // no plane takes the write
			end
			else begin
				h_bank  <= (fben[0] == 0);
				vr_req  <= 1; vr_we <= 0; vr_be <= 4'hF;
				vr_addr <= acntl[8] ? grp_la(fben[0] == 0, pk_now, 3'd0) : {fben[0] == 0, cpu_addr};
				es      <= E_HREAD;
			end
		end
	end
	E_HREAD: if (vr_ack) begin
		vr_req <= 0;
		if (!cpu_we && h_bit) begin
			// gather 4 pixels; lane 3 = the leftmost = bit 15 - 4k (31 - 4k packed)
			if (h_pk) h_bits[5'd31 - {h_k, 2'd0} -: 4] <= bit_rd;
			else h_bits[4'd15 - {h_k[1:0], 2'd0} -: 4] <= bit_rd;
			if (h_k == (h_pk ? 3'd7 : 3'd3)) begin
				cpu_rdata <= h_pk ? {h_bits[31:4], bit_rd} : {h_bits[15:4], bit_rd, h_bits[15:4], bit_rd};
				cpu_ack   <= 1;
				es        <= E_IDLE;
			end
			else begin
				h_k     <= h_k + 3'd1;
				vr_req  <= 1; vr_we <= 0; vr_be <= 4'hF;
				vr_addr <= grp_la(h_bank, h_pk, h_k + 3'd1);
			end
		end
		else if (!cpu_we) begin
			cpu_rdata <= vr_rdata;
			cpu_ack   <= 1;
			es        <= E_IDLE;
		end
		else begin
			h_old <= vr_rdata;
			es    <= E_HWRITE;
		end
	end
	E_HWRITE: begin
		if (!vr_req) begin
			vr_req   <= 1; vr_we <= 1;
			vr_addr  <= h_la;
			if (h_bit) begin
				vr_be    <= 4'hF;
				vr_wdata <= h_pk ? bit_wdata_p : bit_wdata;
			end
			else begin
				vr_be    <= cpu_be;
				vr_wdata <= {apply_rules(cpu_wdata[31:24], h_old[31:24], fben[h_bank], host_rules(h_bank)),
				             apply_rules(cpu_wdata[23:16], h_old[23:16], fben[h_bank], host_rules(h_bank)),
				             apply_rules(cpu_wdata[15:8],  h_old[15:8],  fben[h_bank], host_rules(h_bank)),
				             apply_rules(cpu_wdata[7:0],   h_old[7:0],   fben[h_bank], host_rules(h_bank))};
			end
		end
		else if (vr_ack) begin
			vr_req    <= 0;
			cpu_wrote <= 1;
			if (h_bit && h_k != (h_pk ? 3'd7 : 3'd3)) begin
				// bit mode: the next longword of the group
				h_k     <= h_k + 3'd1;
				vr_req  <= 1; vr_we <= 0; vr_be <= 4'hF;
				vr_addr <= grp_la(h_bank, h_pk, h_k + 3'd1);
				es      <= E_HREAD;
			end
			else if (!h_bank && fben[1] != 0) begin
				// the overlay bank takes the write too
				h_bank  <= 1;
				h_k     <= 3'd0;
				vr_req  <= 1; vr_we <= 0; vr_be <= 4'hF;
				vr_addr <= h_bit ? grp_la(1'b1, h_pk, 3'd0) : {1'b1, cpu_addr};
				es      <= E_HREAD;
			end
			else begin
				cpu_ack <= 1;
				es      <= E_IDLE;
			end
		end
	end

	// ---- window mover ----
	E_PIX: begin
		if (!clipped && m_need_src && src_line_dirty) begin
			flush_dst;
			es <= E_FLUSH;
		end
		else if (!clipped && !src_ok) begin
			vr_req <= 1; vr_we <= 0; vr_be <= 4'hF; vr_addr <= s_la;
			es <= E_SRC;
		end
		else if (!clipped && !dst_hit) begin
			if (dc_v && |dc_dirty) begin
				flush_dst;
				es <= E_FLUSH;
			end
			else begin
				dc_v <= 1; dc_tag <= d_la; dc_valid <= 0; dc_dirty <= 0;
				if (m_need_dst) begin
					vr_req <= 1; vr_we <= 0; vr_be <= 4'hF; vr_addr <= d_la;
					es <= E_DST;
				end
			end
		end
		else if (!clipped && !dst_ok) begin
			vr_req <= 1; vr_we <= 0; vr_be <= 4'hF; vr_addr <= d_la;
			es <= E_DST;
		end
		else begin
			// combine this group and step
			if (!clipped) begin
				dc_data  <= (dc_data & ~{{8{g_lanes[3]}}, {8{g_lanes[2]}}, {8{g_lanes[1]}}, {8{g_lanes[0]}}}) |
				            (op_word &  {{8{g_lanes[3]}}, {8{g_lanes[2]}}, {8{g_lanes[1]}}, {8{g_lanes[0]}}});
				dc_valid <= dc_valid | g_lanes;
				dc_dirty <= dc_dirty | g_lanes;
			end
			if (m_draw && m_tri) begin
				if (d_rowend) begin
					d_x <= t_xmin;
					d_y <= d_y + 12'd1;
					for (ti = 0; ti < 3; ti = ti + 1) begin
						t_r[ti] <= t_r[ti] + t_b[ti];
						t_e[ti] <= t_r[ti] + t_b[ti];
					end
					if (m_span) es <= E_CIRC;
					else if (d_y == t_ymax) es <= E_END;
				end
				else begin
					d_x <= d_x + {9'd0, d_n};
					for (ti = 0; ti < 3; ti = ti + 1) begin
						t_e[ti] <= t_e[ti] + (d_n[2] ? $signed({t_a[ti], 2'b00}) : $signed({{2{t_a[ti][13]}}, t_a[ti]}));
					end
				end
			end
			else if (m_draw && m_pt) es <= E_CIRC;
			else if (m_draw) begin
				pat_step;
				if (l_x == l_x2) es <= E_END;
				else begin
					l_x <= l_rev ? l_x - 13'sd1 : l_x + 13'sd1;
					if (l_rev ? !l_e[14] : (l_e > 0)) begin
						l_y <= l_down ? l_y + 13'sd1 : l_y - 13'sd1;
						l_e <= l_e + l_diago;
					end
					else l_e <= l_e + l_horiz;
				end
			end
			else if (row_end) begin
				m_col <= m_left ? wm_w[11:0] - 12'd1 : 12'd0;
				if (m_up ? (m_line == 0) : (m_line == wm_h[11:0] - 12'd1))
					es <= E_END;
				else
					m_line <= m_up ? m_line - 12'd1 : m_line + 12'd1;
			end
			else
				m_col <= m_left ? m_col - (g4 ? 12'd4 : 12'd1) : m_col + (g4 ? 12'd4 : 12'd1);
		end
	end
	E_SRC: if (vr_ack) begin
		vr_req <= 0; sc_v <= 1; sc_tag <= s_la; sc_data <= vr_rdata;
		es <= E_PIX;
	end
	E_FLUSH: if (vr_ack) begin
		vr_req <= 0;
		if (sc_v && sc_tag == dc_tag) sc_v <= 0;   // keep the read line coherent
		dc_dirty <= 0;
		es <= E_PIX;
	end
	E_DST: if (vr_ack) begin
		vr_req <= 0;
		// bytes already combined into this line stay
		dc_data  <= {dc_dirty[3] ? dc_data[31:24] : vr_rdata[31:24],
		             dc_dirty[2] ? dc_data[23:16] : vr_rdata[23:16],
		             dc_dirty[1] ? dc_data[15:8]  : vr_rdata[15:8],
		             dc_dirty[0] ? dc_data[7:0]   : vr_rdata[7:0]};
		dc_valid <= 4'hF;
		es <= E_PIX;
	end
	E_END: begin
		if (vr_req) begin
			if (vr_ack) begin vr_req <= 0; dc_dirty <= 0; end
		end
		else if (dc_v && |dc_dirty)
			flush_dst;
		else if (pend_bank1 && m_draw) begin
			pend_bank1 <= 0;
			r_bank <= 1; r_step <= 3'd0;
			es <= E_RSET;
		end
		else if (pend_bank1) begin
			pend_bank1 <= 0;
			setup_move(1'b1);
			es <= E_PIX;
		end
		else begin
			dc_v <= 0; sc_v <= 0;
			wm_done <= 1;
			es <= E_IDLE;
		end
	end
	// ---- triangle / line / circle set-up ----
	E_RSET: begin
		r_step <= r_step + 3'd1;
		if (r_circ) begin
			setup_draw(r_bank);
			c_fill <= rugsc[7];
			m_tri  <= rugsc[7];                    // the rows go through the triangle walk
			m_dash <= rugsc[6] && !rugsc[7];
			p_cnt  <= linetype[7:4];  p_idx <= linetype[3:0];
			c_i    <= 13'sd0;
			c_rr   <= {1'b0, wm_h[11:0]};
			c_d    <= 14'sd1 - $signed({2'b00, wm_h[11:0]});
			c_a    <= 14'sd1;
			c_b    <= -$signed({1'b0, wm_h[11:0], 1'b0});
			c_ph   <= 3'd0;
			c_done <= 0;
			es     <= E_CIRC;
		end
		else if (m_tri) case (r_step)
		3'd0: begin
			setup_draw(r_bank);
			// edge i runs from corner i to corner i+1
			t_a[0] <= c_y1 - c_y0;  t_b[0] <= c_x0 - c_x1;
			t_a[1] <= c_y2 - c_y1;  t_b[1] <= c_x1 - c_x2;
			t_a[2] <= c_y0 - c_y2;  t_b[2] <= c_x2 - c_x0;
			t_xmin  <= c_xlo[12] ? 12'd0 : c_xlo[11:0];
			t_xmax  <= c_xhi[11] ? 12'd2047 : c_xhi[11:0];
			d_y     <= c_ylo[12] ? 12'd0 : c_ylo[11:0];
			t_ymax  <= (c_yhi[11:10] != 2'd0) ? 12'd1023 : c_yhi[11:0];
			t_empty <= c_xhi[12] || c_yhi[12] || (!c_xlo[12] && c_xlo[11]) || (!c_ylo[12] && c_ylo[11:10] != 2'd0);
		end
		3'd1: begin
			d_x <= t_xmin;
			for (ti = 0; ti < 3; ti = ti + 1)
				t_r[ti] <= ($signed({1'b0, t_xmin}) - t_cx[ti]) * t_a[ti] + ($signed({1'b0, d_y}) - t_cy[ti]) * t_b[ti];
			t_ar <= (c_x2 - c_x0) * t_a[0] + (c_y2 - c_y0) * t_b[0];     // edge 0 at corner 2
		end
		3'd2: begin
			// The inside is the positive side when the area is positive.  A
			// pixel on a left or top edge is outside: with the inside positive
			// that is an edge with A > 0, or A = 0 and B > 0, and E >= 1 is
			// inside; otherwise E >= 0.  With the inside negative the same
			// edges have A < 0, or A = 0 and B < 0: E <= -1, otherwise E <= 0.
			t_ng <= !t_ar[27];
			for (ti = 0; ti < 3; ti = ti + 1) begin
				if (t_ar[27] ? !(t_a[ti] < 0 || (t_a[ti] == 0 && t_b[ti] < 0))
				             :  (t_a[ti] > 0 || (t_a[ti] == 0 && t_b[ti] > 0)))
					t_r[ti] <= t_r[ti] - 27'sd1;
				t_a3[ti] <= $signed({t_a[ti], 1'b0}) + t_a[ti];
			end
			if (t_ar == 0 || t_empty) es <= E_END;
		end
		default: begin
			for (ti = 0; ti < 3; ti = ti + 1) t_e[ti] <= t_r[ti];
			es <= E_PIX;
		end
		endcase
		else begin
			setup_draw(r_bank);
			m_dash  <= rugsc[6];
			p_cnt   <= linetype[7:4];  p_idx <= linetype[3:0];
			// the major axis becomes x
			l_swap  <= c_steep;
			l_x     <= c_ma1;  l_x2 <= c_ma2;  l_y <= c_mi1;
			l_rev   <= c_ma1 > c_ma2;
			l_down  <= c_mi2 >= c_mi1;
			l_horiz <= {c_dmi, 1'b0};
			l_diago <= {c_dmi - c_dma, 1'b0};
			l_e     <= {c_dmi, 1'b0} - c_dma;
			es      <= E_PIX;
		end
	end

	// ---- circle: one point or one row at a time ----
	E_CIRC: begin
		if (c_done) es <= E_END;
		else if (!c_fill) begin
			if (!c_pskip && !(m_dash && !p_bit)) begin
				l_swap <= 0;  m_pt <= 1;
				l_x <= c_cx + (c_ph[2] ? c_si : c_sr);
				l_y <= c_cy + (c_ph[2] ? c_sr : c_si);
				es  <= E_PIX;
			end
			if (c_ph == 3'd7) circ_advance; else c_ph <= c_ph + 3'd1;
		end
		else begin
			if (!c_sskip) begin
				m_span <= 1;
				t_xmin <= c_xl[13] ? 12'd0 : c_xl[11:0];
				d_x    <= c_xl[13] ? 12'd0 : c_xl[11:0];
				t_xmax <= (c_xr > 14'sd2047) ? 12'd2047 : c_xr[11:0];
				d_y    <= c_row[11:0];
				es     <= E_PIX;
			end
			if (c_ph == 3'd3) circ_advance; else c_ph <= c_ph + 3'd1;
		end
	end
	default: es <= E_IDLE;
	endcase
end

//----------------------------------------------------------------------------
// Debug ring events: one per distinct signature (a 64-bit "seen" filter)
//----------------------------------------------------------------------------
reg  [10:0] reg_word_q; reg [1:0] reg_be_q; reg [15:0] reg_din_q;
reg  [63:0] dbg_seen;
reg  [63:0] dbg_f5, dbg_f8;
reg         dbg_f5_pend, dbg_f8_pend;
wire        dbg_b   = start_tc ? 1'b0 : bank1_only;
wire [55:0] dbg_s4  = {rugsc[7:0], trr[dbg_b][15:8], trrctl[dbg_b][15:8], vb[dbg_b][15:8], fben[dbg_b],
                       wrr[dbg_b][0][3:0], wrr[dbg_b][7][3:0], planemode[dbg_b][15:12],
                       start_tc, dbg_b, misc[7], acntl[8]};
wire [55:0] dbg_s6  = {status[9], 5'd0, acntl[9:8], fben[0], fben[1], prr[0][0][11:8], prr[0][7][11:8], cpu_be, cpu_addr[20:2], 1'b0};
wire [55:0] dbg_s7  = {27'd0, reg_word_q, reg_be_q, reg_din_q};
function [5:0] dbg_hash;
	input [7:0] k;
	input [55:0] v;
	dbg_hash = k[5:0] ^ v[5:0] ^ v[11:6] ^ v[17:12] ^ v[23:18] ^ v[29:24] ^ v[35:30] ^ v[41:36] ^ v[47:42] ^ v[53:48] ^ {4'd0, v[55:54]};
endfunction
wire  [5:0] dbg_h4 = dbg_hash(8'h15, dbg_s4);
wire  [5:0] dbg_h6 = dbg_hash(8'h2A, {dbg_s6[55:24], 24'd0});
wire  [5:0] dbg_h7 = dbg_hash(8'h33, {45'd0, reg_word_q});
wire        dbg_host_w = (es == E_IDLE) && !(start_t || start_tc) && cpu_req && !cpu_ack && cpu_we;
always @(posedge clk) if (DEBUG_RING == 0) begin
	dbg_ev_stb <= 1'b0;
	dbg_ev     <= 64'd0;
end
else begin
	// every operation and every host write, unfiltered: an operation is F4,
	// F8 {W, H, SX, SY}, F9 {colour, X, DX, DY, LINETYPE}; a host write is F6,
	// FA {data, PRR rules of planes 0-3 of bank 0 and 0-1 of bank 1}
	dbg_ev_stb  <= 1'b0;
	reg_word_q <= reg_word; reg_be_q <= reg_be; reg_din_q <= reg_din;
	if (reset) begin dbg_seen <= 64'd0; dbg_f5_pend <= 1'b0; dbg_f8_pend <= 1'b0; end
	else if (dbg_f5_pend) begin
		dbg_ev_stb  <= 1'b1; dbg_ev <= dbg_f5;
		dbg_f5_pend <= dbg_f8_pend; dbg_f8_pend <= 1'b0;
		dbg_f5      <= dbg_f8;
	end
	else if (es == E_IDLE && (start_t || start_tc)) begin
		dbg_ev_stb  <= 1'b1; dbg_ev <= {8'hF4, dbg_s4};
		dbg_f5_pend <= 1'b1; dbg_f8_pend <= 1'b1;
		dbg_f5      <= {8'hF8, 4'd0, wm_w[12:0], wm_h[12:0], wm_sx[12:0], wm_sy[12:0]};
		dbg_f8      <= {8'hF9, color[dbg_b][15:8], wmx[12:0], wm_dx[12:0], wm_dy[12:0], linetype[8:0]};
	end
	else if (dbg_host_w) begin
		dbg_ev_stb  <= 1'b1; dbg_ev <= {8'hF6, dbg_s6};
		dbg_f5_pend <= 1'b1;
		dbg_f5      <= {8'hFA, cpu_wdata, prr[0][0][11:8], prr[0][1][11:8], prr[0][2][11:8], prr[0][3][11:8],
		                prr[1][0][11:8], prr[1][1][11:8]};
	end
	else if (unk_w) begin
		if (!dbg_seen[dbg_h7]) begin
			dbg_seen[dbg_h7] <= 1'b1;
			dbg_ev_stb <= 1'b1; dbg_ev <= {8'hF7, dbg_s7};
		end
	end
end

endmodule

// 32 x 8 MLAB, synchronous write, asynchronous read
module catseye_patram
(
	input        clk,
	input        we,
	input  [4:0] wa,
	input  [7:0] d,
	input  [4:0] ra,
	output [7:0] q
);
(* ramstyle = "MLAB, no_rw_check" *) reg [7:0] m [0:31];
assign q = m[ra];
always @(posedge clk) if (we) m[wa] <= d;
endmodule
