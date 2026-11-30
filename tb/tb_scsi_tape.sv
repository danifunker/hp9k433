//============================================================================
//  tb_scsi_tape — rtl/scsi/scsi_tape.sv on its own bus with a behavioural
//  initiator (ID 7, selection with ATN + IDENTIFY, then whatever phases the
//  target asks for) and tb_blkdev (tb/tb_scsi.sv) as the block device.
//
//  The tape image, 23 blocks of 512 bytes:
//    0..15  file 0 (block 0 starts with a SYSBOOT header at +0x10)
//    16     filemark
//    17..19 file 1
//    20     filemark
//    21..22 file 2, then the end of data
//  Data block b, byte i = (b * 7 + i) & 0xFF.
//
//  Build:  verilator --binary --timing -Wno-fatal -Wno-WIDTH --top-module tb_scsi_tape
//          tb/tb_scsi_tape.sv tb/tb_scsi.sv rtl/scsi/scsi_tape.sv rtl/scsi/mb87030.sv rtl/scsi/scsi_target.sv
//============================================================================
`timescale 1ns/1ps
module tb_scsi_tape;

localparam NBLK = 23;
localparam [2:0] TID = 3'd3;

reg clk = 0;
always #15 clk = ~clk;
reg reset = 1;

// ---- bus: initiator drives sel, atn, ack, data ----
reg        i_sel = 0, i_atn = 0, i_ack = 0, i_rst = 0;
reg  [7:0] i_data = 0;
wire [7:0] t_data;
wire       t_bsy, t_req, t_msg, t_cd, t_io, t_sel, t_atn, t_ack, t_rst;
wire [7:0] bd  = i_data | t_data;
wire       bsy = t_bsy, req = t_req;

reg         img_mounted = 0;
reg  [63:0] img_size = 0;
wire [31:0] sd_lba;
wire  [5:0] sd_cnt;
wire        sd_rd, sd_wr, sd_ack, sd_bwr;
wire [12:0] sd_baddr;
wire [15:0] sd_bdout, sd_bdin;

scsi_tape #(.ID(TID)) dut (
	.clk(clk), .reset(reset),
	.scsi_data_o(t_data),
	.scsi_bsy_o(t_bsy), .scsi_sel_o(t_sel), .scsi_atn_o(t_atn), .scsi_ack_o(t_ack), .scsi_rst_o(t_rst),
	.scsi_req_o(t_req), .scsi_msg_o(t_msg), .scsi_cd_o(t_cd), .scsi_io_o(t_io),
	.scsi_data_i(bd),
	.scsi_bsy_i(t_bsy), .scsi_sel_i(i_sel), .scsi_atn_i(i_atn), .scsi_ack_i(i_ack), .scsi_rst_i(i_rst),
	.scsi_req_i(t_req), .scsi_msg_i(t_msg), .scsi_cd_i(t_cd), .scsi_io_i(t_io),
	.img_mounted(img_mounted), .img_size(img_size), .img_readonly(1'b1),
	.sd_lba(sd_lba), .sd_blk_cnt(sd_cnt), .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_ack(sd_ack),
	.sd_buff_addr(sd_baddr), .sd_buff_dout(sd_bdout), .sd_buff_wr(sd_bwr), .sd_buff_din(sd_bdin)
);

tb_blkdev #(.NBLK(NBLK)) dev (
	.clk(clk), .reset(reset),
	.sd_lba(sd_lba), .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_blk_cnt(sd_cnt), .sd_ack(sd_ack),
	.sd_buff_addr(sd_baddr), .sd_buff_dout(sd_bdout), .sd_buff_wr(sd_bwr), .sd_buff_din(sd_bdin)
);

integer errors = 0;
task automatic chk(input bit ok, input string what);
	if (ok) $display("PASS %s", what);
	else begin errors++; $display("FAIL %s", what); end
endtask

// ---- the initiator ----
reg  [7:0] cdb [0:5];
reg  [7:0] din [0:16383];
integer    nin, nout;
reg  [7:0] stat, msg;

task automatic xfer_in(output [7:0] b);
	wait (req); #1 b = bd;
	@(negedge clk); i_ack = 1;
	wait (!req);
	@(negedge clk); i_ack = 0;
endtask
task automatic xfer_out(input [7:0] b);
	wait (req);
	@(negedge clk); i_data = b; @(negedge clk); i_ack = 1;
	wait (!req);
	@(negedge clk); i_ack = 0; i_data = 0;
endtask

task automatic run(input [7:0] c0, c1, c2, c3, c4, c5, output [7:0] st);
	int ci; reg [7:0] b; bit done;
	cdb[0] = c0; cdb[1] = c1; cdb[2] = c2; cdb[3] = c3; cdb[4] = c4; cdb[5] = c5;
	ci = 0; nin = 0; nout = 0; done = 0; stat = 8'hFF;
	@(negedge clk);
	wait (!bsy);
	i_atn = 1; i_data = 8'h80 | (8'd1 << TID); i_sel = 1;
	wait (bsy);
	@(negedge clk); i_sel = 0; i_data = 0;
	while (!done) begin
		wait (req);
		#1;
		case ({t_msg, t_cd, t_io})
		3'b110: begin i_atn = 0; xfer_out(8'h80); end            // IDENTIFY, LUN 0
		3'b010: begin xfer_out(cdb[ci]); ci++; end
		3'b001: begin xfer_in(b); din[nin] = b; nin++; end
		3'b000: begin xfer_out(8'h00); nout++; end
		3'b011: xfer_in(stat);
		3'b111: begin xfer_in(msg); done = 1; end
		default: begin $display("FAIL bad phase"); errors++; done = 1; end
		endcase
	end
	wait (!bsy);
	st = stat;
endtask

task automatic sense(output [7:0] key, output [7:0] flags, output [31:0] info);
	reg [7:0] s;
	run(8'h03, 0, 0, 0, 8'd18, 0, s);
	key   = din[2] & 8'h0F;
	flags = din[2] & 8'hE0;
	info  = {din[3], din[4], din[5], din[6]};
endtask

function automatic [7:0] pat(input int b, input int i);
	pat = (b * 7 + i) & 8'hFF;
endfunction

task automatic data_ok(input int first, input int n, input string what);
	bit ok; ok = (nin == n * 512);
	for (int k = 0; k < n * 512 && ok; k++)
		if (!(first == 0 && k >= 16 && k < 40) && din[k] !== pat(first + k / 512, k % 512)) ok = 0;
	chk(ok, $sformatf("%s (%0d bytes)", what, nin));
endtask

initial begin
	reg [7:0] s, key, fl; reg [31:0] info;
	// the image
	for (int b = 0; b < NBLK; b++)
		for (int i = 0; i < 512; i++)
			dev.img[b * 512 + i] = (b == 16 || b == 20) ? ((i % 4 == 0) ? 8'hDE : (i % 4 == 1) ? 8'hAF : (i % 4 == 2) ? 8'hFA : 8'hED)
			                                            : pat(b, i);
	begin
		reg [191:0] hdr; hdr = "SYSBOOT REV      M68K   ";
		for (int i = 0; i < 24; i++) dev.img[16 + i] = hdr[(23 - i) * 8 +: 8];
	end

	repeat (5) @(posedge clk); reset = 0;
	repeat (5) @(posedge clk);

	run(8'h12, 0, 0, 0, 8'd36, 0, s);
	chk(s == 0 && nin == 36 && din[0] == 8'h01 && din[1] == 8'h80, "INQUIRY: sequential, removable");

	run(8'h00, 0, 0, 0, 0, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 2, "no image: TUR CHECK, NOT READY");

	@(negedge clk); img_size = NBLK * 512; img_mounted = 1; @(negedge clk); img_mounted = 0;
	run(8'h00, 0, 0, 0, 0, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 6, "after the mount: UNIT ATTENTION");
	run(8'h00, 0, 0, 0, 0, 0, s);
	chk(s == 0, "TEST UNIT READY GOOD");

	run(8'h05, 0, 0, 0, 0, 0, s);
	chk(s == 0 && nin == 6 && {din[1], din[2], din[3]} == 24'd512 && {din[4], din[5]} == 16'd512, "READ BLOCK LIMITS 512/512");

	run(8'h1A, 0, 0, 0, 8'd12, 0, s);
	chk(s == 0 && din[2][7] && din[3] == 8 && {din[9], din[10], din[11]} == 24'd512, "MODE SENSE: write-protected, 512");

	// the QIC block address: SEEK BLOCK 5, REQUEST BLOCK ADDRESS, back to 0
	run(8'h0C, 0, 0, 0, 8'd5, 0, s);
	chk(s == 0, "SEEK BLOCK 5");
	run(8'h02, 0, 0, 0, 8'd3, 0, s);
	chk(s == 0 && nin == 3 && {din[0], din[1], din[2]} == 24'd5, "REQUEST BLOCK ADDRESS 5");
	run(8'h0C, 0, 0, 0, 0, 0, s);
	run(8'h02, 0, 0, 0, 8'd3, 0, s);
	chk(s == 0 && nin == 3 && {din[0], din[1], din[2]} == 24'd0, "REQUEST BLOCK ADDRESS 0");

	run(8'h1B, 0, 0, 0, 8'h01, 0, s);
	chk(s == 0, "LOAD");

	// MD: fixed reads of 8 blocks until the filemark
	run(8'h08, 8'h01, 0, 0, 8'd8, 0, s);
	chk(s == 0, "READ fixed 8: GOOD");
	data_ok(0, 8, "READ fixed 8: blocks 0-7 (SYSBOOT header)");
	chk(din[16] == "S" && din[17] == "Y" && din[33] == "M", "SYSBOOT / M68K at +0x10 / +0x21");
	run(8'h08, 8'h01, 0, 0, 8'd16, 0, s);
	data_ok(8, 8, "READ fixed 16 at 8: 8 blocks before the filemark");
	sense(key, fl, info);
	chk(s == 2 && key == 0 && fl == 8'h80 && info == 8, "... then CHECK, NO SENSE + FM, residue 8");
	run(8'h08, 8'h01, 0, 0, 8'd1, 0, s);
	chk(s == 0, "READ 1 after the filemark");
	data_ok(17, 1, "... is block 17");

	run(8'h11, 8'h01, 0, 0, 8'd1, 0, s);
	chk(s == 0, "SPACE 1 filemark");
	run(8'h08, 8'h01, 0, 0, 8'd1, 0, s);
	data_ok(21, 1, "READ 1 is block 21");
	run(8'h08, 8'h01, 0, 0, 8'd5, 0, s);
	data_ok(22, 1, "READ 5 at 22: one block");
	sense(key, fl, info);
	chk(s == 2 && key == 0 && fl == 8'h80 && info == 4, "... then the closing filemark at the end of the image, residue 4");
	run(8'h08, 8'h01, 0, 0, 8'd5, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 8 && fl == 8'h40 && info == 5, "... then BLANK CHECK + EOM, residue 5");

	run(8'h01, 0, 0, 0, 0, 0, s);
	chk(s == 0, "REWIND");
	run(8'h11, 8'h00, 0, 0, 8'd20, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 0 && fl == 8'h80 && info == 4, "SPACE 20 blocks: stops at the filemark, residue 4");
	run(8'h08, 8'h01, 0, 0, 8'd1, 0, s);
	data_ok(17, 1, "... positioned after it (block 17)");

	run(8'h11, 8'h01, 8'hFF, 8'hFF, 8'hFF, 0, s);          // SPACE -1 filemark
	chk(s == 0, "SPACE -1 filemark");
	run(8'h08, 8'h01, 0, 0, 8'd1, 0, s);
	begin int got; got = nin;
	sense(key, fl, info);
	chk(s == 2 && fl == 8'h80 && got == 0, "... in front of filemark 16: READ hits it"); end

	run(8'h11, 8'h03, 0, 0, 0, 0, s);
	run(8'h08, 8'h01, 0, 0, 8'd1, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 8, "SPACE to end of data, READ: BLANK CHECK");

	run(8'h01, 0, 0, 0, 0, 0, s);
	run(8'h08, 8'h00, 0, 8'h02, 8'h00, 0, s);               // variable, 512 bytes
	chk(s == 0, "variable READ 512: GOOD");
	data_ok(0, 1, "... block 0");

	run(8'h0A, 8'h01, 0, 0, 8'd1, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 7, "WRITE: DATA PROTECT");
	run(8'h10, 0, 0, 0, 0, 0, s);
	chk(s == 0, "WRITE FILEMARKS 0: GOOD");
	run(8'h28, 0, 0, 0, 0, 0, s);
	sense(key, fl, info);
	chk(s == 2 && key == 5, "unknown opcode: ILLEGAL REQUEST");

	if (errors == 0 && dev.errors == 0) $display("ALL TESTS PASSED");
	else $display("TEST FAILED (%0d, blkdev %0d)", errors, dev.errors);
	$finish;
end

initial begin #200_000_000; $display("TEST FAILED (timeout)"); $finish; end

endmodule
