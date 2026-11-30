//============================================================================
//  hp98265a — HP 98265A SCSI interface (select code 14, $6E0000) with its
//  MB87030 SPC, two SCSI disks (IDs 0 and 1), a CD-ROM (ID 2) and a tape
//  (ID 3, rtl/scsi/scsi_tape.sv, read-only .ct images) on the
//  card's bus, the three served by one shared target engine.
//  Card registers from MAME bus/hp_dio/hp98265a.cpp; the SPC and the disks
//  are rtl/scsi/ (mb87030.sv, scsi_target.sv; docs/reference/scsi.md).
//
//  Registers (16-bit words at the card base; byte offset in reg_off):
//    +0  read $0007 (ID) / write: card reset (SPC reset pulse)
//    +2  control: write bit 7 IE, bits 1:0 DMA channel enables (DE0/DE1);
//        read control | IRQ<<6 | (level-3)<<4
//    +4  read the SCSI data bus / write the SCSI control lines directly
//    +6  read $88 (flush / configuration)
//    +$20..+$3F  SPC register n on the odd byte of word $10+n
//  Interrupt level 4 (switch SW1 = 1, MAME's default).  The SPC's DREQ goes
//  to DMA channel 0 and/or 1 as DE0/DE1 allow; an acknowledge on a channel
//  that is not enabled is ignored (reads $FF).
//
//  Targets: MiSTer hps_io block interface (WIDE, 512-byte blocks), one slot
//  per ID, packed {tape (ID 3), CD (ID 2), disk 1, disk 0}.  The CD reads flat 2048-byte
//  sectors (Main presents CUE/CHD that way) at 512 or 2048-byte logical
//  blocks.
//============================================================================

module hp98265a
(
	input             clk,
	input             reset,

	input             reg_cs,
	input             reg_we,
	input      [10:1] reg_off,            // word address within the card window
	input       [1:0] reg_be,
	input      [15:0] reg_din,
	output reg [15:0] reg_dout,

	output            irq,                // level 4
	output      [1:0] dmar,
	input             dack_rd,
	input             dack_wr,
	input             dack_ch,
	input       [7:0] dack_wdata,
	output      [7:0] dack_rdata,

	input       [3:0] img_mounted,
	input      [63:0] img_size,           // shared (sampled on each one's mount pulse)
	input             img_readonly,
	output    [127:0] sd_lba,             // {tape, CD, disk 1, disk 0}
	output     [23:0] sd_blk_cnt,         // {tape, CD, disk 1, disk 0}: blocks - 1
	output      [3:0] sd_rd,
	output      [3:0] sd_wr,
	input       [3:0] sd_ack,
	input      [12:0] sd_buff_addr,
	input      [15:0] sd_buff_dout,
	input             sd_buff_wr,
	output     [63:0] sd_buff_din,        // {tape, CD, disk 1, disk 0}

	output            tape_dbg_ev_stb,    // debug: see rtl/scsi/scsi_tape.sv
	output     [63:0] tape_dbg_ev,
	output     [63:0] tape_dbg_live,
	output     [63:0] spc_dbg,            // debug: rtl/scsi/mb87030.sv dbg
	output      [2:0] ack_src,            // debug: who drives ACK {tape, targets, SPC}
	output            spc_ev_stb,         // debug: SPC events (rtl/scsi/mb87030.sv)
	output     [63:0] spc_ev
);

reg  [7:0] control;
reg        card_reset;

wire       is_spc = reg_off[10:6] == 5'd0 && reg_off[5];   // byte offsets $20-$3F
wire [3:0] spc_rs = reg_off[4:1];
wire [7:0] spc_dout;
wire       spc_irq, spc_dreq;
wire [7:0] spc_dack_dout;

// ---- the SCSI bus: the SPC and the targets, wired-OR ----
wire [7:0] d_spc, d_tgt, d_tape;
wire [8:0] c_spc, c_tgt, c_tape;           // {rst, atn, sel, bsy, ack, req, msg, cd, io}
wire [7:0] bus_d = d_spc | d_tgt | d_tape;
wire [8:0] bus_c = c_spc | c_tgt | c_tape;

wire       de_ok = dack_ch ? control[1] : control[0];

// 32-bit DMA byte packing (the 425's "SCSI S 32"): on the real card a DMA
// read that ends off a longword boundary leaves 1-3 bytes in its packing
// register, read back by the Domain SCSI driver (SR10.4 calendar,
// 0xFFC8D3FC) from +9 (bits 2:0: 1, 2 or 4 for 1, 2 or 3 bytes) and +B, +D,
// +F, which it stores at the end of the buffer itself.  The DMA here (as in
// MAME) moves every byte to memory and counts only whole units, so the card
// reports the bytes it delivered since the last longword boundary (counted
// from the last SCMD write) and the last three of them; the driver rewrites
// the same bytes.  (MAME's 98265A has registers 0-3 only.)
reg  [1:0] pack_n;                      // DMA bytes delivered, mod 4
reg  [7:0] pack_h0, pack_h1, pack_h2;   // the last three (h0 the newest)
wire [2:0] pack_cnt = (pack_n == 2'd1) ? 3'd1 : (pack_n == 2'd2) ? 3'd2 : (pack_n == 2'd3) ? 3'd4 : 3'd0;
// +B, +D, +F: the bytes in arrival order
wire [7:0] pack_b = (pack_n == 2'd1) ? pack_h0 : (pack_n == 2'd2) ? pack_h1 : pack_h2;
wire [7:0] pack_d = (pack_n == 2'd2) ? pack_h0 : pack_h1;
wire [7:0] pack_f = pack_h0;

mb87030 spc (
	.clk(clk),
	.reset(reset || card_reset),
	.cs(reg_cs && is_spc && reg_be[0]),
	.we(reg_we),
	.rs(spc_rs),
	.din(reg_din[7:0]),
	.dout(spc_dout),
	.irq(spc_irq),
	.dreq(spc_dreq),
	.dack_rd(dack_rd && de_ok),
	.dack_dout(spc_dack_dout),
	.dack_wr(dack_wr && de_ok),
	.dack_din(dack_wdata),
	// register 2 write: REQ, ACK, BSY, MSG, C/D, I/O in MAME's S_* order
	.ext_ctrl_wr(reg_cs && reg_we && !is_spc && reg_off[10:1] == 10'd2),
	.ext_ctrl({1'b0, 1'b0, reg_din[6], reg_din[7], 1'b0, reg_din[3], reg_din[2], reg_din[1], reg_din[0]}),
	.scsi_data_o(d_spc),
	.scsi_rst_o(c_spc[8]), .scsi_atn_o(c_spc[7]), .scsi_sel_o(c_spc[6]), .scsi_bsy_o(c_spc[5]),
	.scsi_ack_o(c_spc[4]), .scsi_req_o(c_spc[3]), .scsi_msg_o(c_spc[2]), .scsi_cd_o(c_spc[1]), .scsi_io_o(c_spc[0]),
	.scsi_data_i(bus_d),
	.scsi_rst_i(bus_c[8]), .scsi_atn_i(bus_c[7]), .scsi_sel_i(bus_c[6]), .scsi_bsy_i(bus_c[5]),
	.scsi_ack_i(bus_c[4]), .scsi_req_i(bus_c[3]), .scsi_msg_i(bus_c[2]), .scsi_cd_i(bus_c[1]), .scsi_io_i(bus_c[0]),
	.dbg(spc_dbg),
	.dbg_ev_stb(spc_ev_stb),
	.dbg_ev(spc_ev)
);
assign ack_src = {c_tape[4], c_tgt[4], c_spc[4]};

// IDs 0-2 behind one shared target engine; ID 2 is the CD-ROM
// debug events: the tape's and the disk targets' share one port (one command
// is on the bus at a time)
wire        tgt_ev_stb, tape_ev_stb;
wire [63:0] tgt_ev, tape_ev;
assign tape_dbg_ev_stb = tape_ev_stb || tgt_ev_stb;
assign tape_dbg_ev     = tape_ev_stb ? tape_ev : tgt_ev;

scsi_target #(.UNITS(3), .CDROM(3'b100)) targets (
	.clk(clk),
	.reset(reset),
	.scsi_data_o(d_tgt),
	.scsi_rst_o(c_tgt[8]), .scsi_atn_o(c_tgt[7]), .scsi_sel_o(c_tgt[6]), .scsi_bsy_o(c_tgt[5]),
	.scsi_ack_o(c_tgt[4]), .scsi_req_o(c_tgt[3]), .scsi_msg_o(c_tgt[2]), .scsi_cd_o(c_tgt[1]), .scsi_io_o(c_tgt[0]),
	.scsi_data_i(bus_d),
	.scsi_rst_i(bus_c[8]), .scsi_atn_i(bus_c[7]), .scsi_sel_i(bus_c[6]), .scsi_bsy_i(bus_c[5]),
	.scsi_ack_i(bus_c[4]), .scsi_req_i(bus_c[3]), .scsi_msg_i(bus_c[2]), .scsi_cd_i(bus_c[1]), .scsi_io_i(bus_c[0]),
	.img_mounted(img_mounted[2:0]),
	.img_size(img_size),
	.img_readonly(img_readonly),
	.sd_lba(sd_lba[95:0]),
	.sd_blk_cnt(sd_blk_cnt[17:0]),
	.sd_rd(sd_rd[2:0]),
	.sd_wr(sd_wr[2:0]),
	.sd_ack(sd_ack[2:0]),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_buff_wr),                // qualified inside by the connected unit's sd_ack
	.sd_buff_din(sd_buff_din[47:0]),
	.dbg_ev_stb(tgt_ev_stb),
	.dbg_ev(tgt_ev)
);

// ID 3: the tape (slot 3)
scsi_tape #(.ID(3'd3)) tape (
	.clk(clk),
	.reset(reset),
	.scsi_data_o(d_tape),
	.scsi_rst_o(c_tape[8]), .scsi_atn_o(c_tape[7]), .scsi_sel_o(c_tape[6]), .scsi_bsy_o(c_tape[5]),
	.scsi_ack_o(c_tape[4]), .scsi_req_o(c_tape[3]), .scsi_msg_o(c_tape[2]), .scsi_cd_o(c_tape[1]), .scsi_io_o(c_tape[0]),
	.scsi_data_i(bus_d),
	.scsi_rst_i(bus_c[8]), .scsi_atn_i(bus_c[7]), .scsi_sel_i(bus_c[6]), .scsi_bsy_i(bus_c[5]),
	.scsi_ack_i(bus_c[4]), .scsi_req_i(bus_c[3]), .scsi_msg_i(bus_c[2]), .scsi_cd_i(bus_c[1]), .scsi_io_i(bus_c[0]),
	.img_mounted(img_mounted[3]),
	.img_size(img_size),
	.img_readonly(img_readonly),
	.sd_lba(sd_lba[127:96]),
	.sd_blk_cnt(sd_blk_cnt[23:18]),
	.sd_rd(sd_rd[3]),
	.sd_wr(sd_wr[3]),
	.sd_ack(sd_ack[3]),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_buff_wr),
	.sd_buff_din(sd_buff_din[63:48]),
	.dbg_ev_stb(tape_ev_stb),
	.dbg_ev(tape_ev),
	.dbg_live(tape_dbg_live)
);

assign irq        = control[7] && spc_irq;
assign dmar       = {control[1] && spc_dreq, control[0] && spc_dreq};
assign dack_rdata = de_ok ? spc_dack_dout : 8'hFF;

always @(*) begin
	reg_dout = 16'hFFFF;
	if (is_spc) reg_dout = {8'hFF, spc_dout};
	else case (reg_off[10:1])
	10'd0: reg_dout = 16'h0007;
	10'd1: reg_dout = {8'h00, control[7], spc_irq, 2'd1, control[3:0]};
	10'd2: reg_dout = {8'h00, bus_d};
	10'd3: reg_dout = 16'h0088;
	10'd4: reg_dout = {8'h00, 5'd0, pack_cnt};
	10'd5: reg_dout = {8'h00, pack_b};
	10'd6: reg_dout = {8'h00, pack_d};
	10'd7: reg_dout = {8'h00, pack_f};
	default: reg_dout = 16'hFFFF;
	endcase
end

always @(posedge clk) begin
	if (reset || (reg_cs && reg_we && is_spc && spc_rs == 4'd2)) pack_n <= 2'd0;   // a new SCMD
	else if (dack_rd && de_ok) begin
		pack_n  <= pack_n + 2'd1;
		pack_h2 <= pack_h1; pack_h1 <= pack_h0; pack_h0 <= spc_dack_dout;
	end
end

always @(posedge clk) begin
	card_reset <= 1'b0;
	if (reset) control <= 8'h00;
	else if (reg_cs && reg_we && !is_spc) begin
		if (reg_off[10:1] == 10'd0) begin control <= 8'h00; card_reset <= 1'b1; end
		if (reg_off[10:1] == 10'd1 && reg_be[0]) control <= reg_din[7:0] & 8'h8F;
	end
end

endmodule
