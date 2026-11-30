// tb_catseye_netbsd.sv -- NetBSD 9's hp300 topcat console against rtl/catseye.sv
//
// Replays the register accesses of NetBSD's topcat.c / diofb.c (netbsd-9)
// for an 8-plane catseye: topcat_restore, then topcat_windowmove for a full
// clear, a console scroll (copyrows, 1280 x 1008), the erase of the new
// bottom row and a cursor invert.  Each move: tc_waitbusy, wen, wmrr,
// source_y/x, dest_y/x, wheight, wwidth, wmove = 0xff, tc_waitbusy.  Byte
// registers are written on their own byte lane, as the 68040 does.  The
// A1416A: packed_bit = 1, and the boot ROM's alternative init left ACNTL at
// $100 before NetBSD clears it.  VRAM answers after LAT clocks.
// Reports the clocks of each move and fails if busy does not clear.
`timescale 1ns/1ps
module tb_catseye_netbsd;
localparam integer LAT = 20;
reg clk = 0, reset = 1;
always #5 clk = !clk;
reg         reg_cs = 0, reg_we = 0;
reg  [10:0] reg_word = 0;
reg   [1:0] reg_be = 0;
reg  [15:0] reg_din = 0;
wire [15:0] reg_dout;
reg         cpu_req = 0, cpu_we = 0;
reg  [20:2] cpu_addr = 0;
reg   [3:0] cpu_be = 0;
reg  [31:0] cpu_wdata = 0;
wire        cpu_ack;
wire [31:0] cpu_rdata;
wire        vr_req, vr_we;
wire [21:2] vr_addr;
wire  [3:0] vr_be;
wire [31:0] vr_wdata;
reg         vr_ack = 0;
reg  [31:0] vr_rdata = 0;
wire        irq, busy, unsupported, in_vblank;
wire  [7:0] display_enable;
catseye #(.FRAME_CLKS(100000), .VBL_CLKS(5000)) dut (
	.clk(clk), .reset(reset), .card_reset(1'b0),
	.reg_cs(reg_cs), .reg_we(reg_we), .reg_word(reg_word), .reg_be(reg_be), .reg_din(reg_din), .reg_dout(reg_dout),
	.cpu_req(cpu_req), .cpu_we(cpu_we), .cpu_addr(cpu_addr), .cpu_be(cpu_be), .cpu_wdata(cpu_wdata),
	.cpu_ack(cpu_ack), .cpu_rdata(cpu_rdata),
	.vr_req(vr_req), .vr_we(vr_we), .vr_addr(vr_addr), .vr_be(vr_be), .vr_wdata(vr_wdata),
	.vr_ack(vr_ack), .vr_rdata(vr_rdata),
	.irq(irq), .in_vblank(in_vblank), .display_enable(display_enable), .busy(busy), .unsupported(unsupported),
	.packed_bit(1'b1));

// VRAM: 2 banks x 2048 x 1024 bytes
reg [7:0] vram [0:(4<<20)-1];
integer lat = 0, vr_n = 0;
always @(posedge clk) begin
	vr_ack <= 0;
	if (vr_req && !vr_ack) begin
		if (lat == LAT) begin
			lat <= 0; vr_n <= vr_n + 1;
			if (vr_we) begin
				if (vr_be[3]) vram[{vr_addr, 2'd0}] <= vr_wdata[31:24];
				if (vr_be[2]) vram[{vr_addr, 2'd1}] <= vr_wdata[23:16];
				if (vr_be[1]) vram[{vr_addr, 2'd2}] <= vr_wdata[15:8];
				if (vr_be[0]) vram[{vr_addr, 2'd3}] <= vr_wdata[7:0];
			end
			vr_rdata <= {vram[{vr_addr, 2'd0}], vram[{vr_addr, 2'd1}], vram[{vr_addr, 2'd2}], vram[{vr_addr, 2'd3}]};
			vr_ack <= 1;
		end
		else lat <= lat + 1;
	end
end

// register access at byte offset OFF ($4000-$4FFF of the card)
task wr8(input [15:0] off, input [7:0] d);
	begin @(negedge clk); reg_cs = 1; reg_we = 1; reg_word = (off - 16'h4000) >> 1;
	      reg_be = off[0] ? 2'b01 : 2'b10; reg_din = {d, d};
	      @(negedge clk); reg_cs = 0; reg_we = 0; end
endtask
task wr16(input [15:0] off, input [15:0] d);
	begin @(negedge clk); reg_cs = 1; reg_we = 1; reg_word = (off - 16'h4000) >> 1; reg_be = 2'b11; reg_din = d;
	      @(negedge clk); reg_cs = 0; reg_we = 0; end
endtask
task rd8(input [15:0] off, output [7:0] v);
	begin @(negedge clk); reg_cs = 1; reg_we = 0; reg_word = (off - 16'h4000) >> 1; reg_be = off[0] ? 2'b01 : 2'b10;
	      #1 v = off[0] ? reg_dout[7:0] : reg_dout[15:8]; @(negedge clk); reg_cs = 0; end
endtask

integer errors = 0;
integer t0, polls;
reg [7:0] b;
// tc_waitbusy: busy byte at $4044 & planes, DELAY(10) = 330 clocks at 33 MHz
task waitbusy(input [255:0] what);
	begin
		polls = 0;
		rd8(16'h4044, b);
		while (b != 0 && polls < 200000) begin
			repeat (330) @(posedge clk);
			polls = polls + 1;
			rd8(16'h4044, b);
		end
		if (b != 0) begin $display("FAIL %0s: busy still %02x after %0d polls", what, b, polls); errors = errors + 1; end
	end
endtask
task windowmove(input [255:0] what, input [15:0] sx, sy, dx, dy, cx, cy, input [7:0] rop, input [7:0] mask);
	integer v0;
	begin
		waitbusy(what);
		t0 = $time / 10; v0 = vr_n;
		wr8(16'h4088, mask);              // wen
		wr8(16'h40EF, rop);               // wmrr
		if (mask != 8'hFF) begin
			wr8(16'h4088, mask ^ 8'hFF);
			wr8(16'h40EF, rop ^ 8'h0F);
			wr8(16'h4088, 8'hFF);
		end
		wr16(16'h40F6, sy); wr16(16'h40F2, sx);
		wr16(16'h40FE, dy); wr16(16'h40FA, dx);
		wr16(16'h4106, cy); wr16(16'h4102, cx);
		wr8(16'h409C, 8'hFF);             // wmove
		waitbusy(what);
		$display("%0s: %0d clocks, %0d VRAM accesses, %0d busy polls", what, $time / 10 - t0, vr_n - v0, polls);
	end
endtask

integer i;
initial begin
	for (i = 0; i < (4 << 20); i = i + 1) vram[i] = i[7:0] ^ i[18:11];
	repeat (5) @(posedge clk); reset = 0;
	repeat (5) @(posedge clk);
	// the boot ROM's alternative init table left bit mode on
	wr16(16'h4514, 16'h0100);
	// topcat_restore (catseye path)
	rd8(16'h4801, b);
	wr16(16'h4800, 16'h0000);           // catseye_status
	wr16(16'h4510, 16'h0000);           // vb_select
	wr16(16'h4512, 16'h0000);           // tcntrl
	wr16(16'h4514, 16'h0000);           // acntrl
	wr16(16'h4516, 16'h0000);           // pncntrl
	wr16(16'h4206, 16'h0090);           // rug_cmdstat
	wr8(16'h4090, 8'hFF);               // fben
	wr8(16'h4088, 8'hFF);               // wen
	wr8(16'h408C, 8'hFF);               // ren
	wr8(16'h40EA, 8'h03);               // prr = RR_COPY
	wr8(16'h4080, 8'hFF);               // nblank
	// diofb_fbsetup: clear the frame, then the console scroll and erase
	windowmove("clear 1280x1024",   0,  0, 0,    0, 1280, 1024, 8'h00, 8'hFF);
	for (i = 0; i < 1280 * 1024; i = i + 1) vram[(i / 1280) * 2048 + (i % 1280)] = i[7:0];
	windowmove("copyrows 1280x1008", 0, 16, 0,    0, 1280, 1008, 8'h03, 8'hFF);
	for (i = 0; i < 1280; i = i + 7)
		if (vram[100 * 2048 + i] !== ((116 * 1280 + i) & 8'hFF)) begin
			if (errors < 10) $display("FAIL copy pixel (%0d,100) = %02x", i, vram[100 * 2048 + i]);
			errors = errors + 1;
		end
	windowmove("eraserows 1280x16",  0,  0, 0, 1008, 1280,   16, 8'h00, 8'hFF);
	windowmove("cursor invert 8x16", 0,  0, 64, 1008,    8,   16, 8'h0C, 8'hFF);
	if (errors == 0) $display("ALL TESTS PASSED"); else $display("TEST FAILED (%0d)", errors);
	$finish;
end
endmodule
