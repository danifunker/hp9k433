// tb_frodo: the utility chip's timers as the Domain/OS kernel uses them.
`timescale 1ns/1ps
module tb_frodo;
reg clk = 0, reset = 1;
always #5 clk = ~clk;

reg         cs = 0, we = 0;
reg   [7:1] off = 0;
reg  [15:0] din = 0;
wire [15:0] dout;
wire        irq;
frodo #(.CLK_HZ(33_000_000)) dut (
	.clk(clk), .reset(reset), .sys_reset(reset),
	.reg_cs(cs), .reg_we(we), .reg_off(off), .reg_be(2'b10), .reg_din(din), .reg_dout(dout), .irq(irq),
	.service_sw(1'b0), .txd(), .rxd(4'hF), .tx_stb(), .tx_byte());

integer fails = 0;
reg [7:0] v;
task wr(input [7:0] a, input [7:0] d); begin
	@(negedge clk); off = a[7:1]; din = {d, 8'h00}; we = 1; cs = 1;
	@(negedge clk); cs = 0; we = 0;
end endtask
task rd(input [7:0] a); begin
	@(negedge clk); off = a[7:1]; we = 0; cs = 1;
	#2 v = dout[15:8];
	@(negedge clk); cs = 0;
end endtask
task expect8(input [255:0] what, input [7:0] want); begin
	if (v !== want) begin $display("FAIL %0s: got %02x, want %02x", what, v, want); fails = fails + 1; end
end endtask
task ticks(input integer n); begin repeat (n * 132) @(posedge clk); end endtask   // 4 us units

initial begin
	repeat (8) @(posedge clk); reset = 0;
	wr(8'hE0, 8'h0E);                 // enable lines 9-11
	wr(8'hB0, 8'h0F);                 // prescaler: 4 us
	// counter 0, mode 2, 100 ticks: fires every 100, counts in +B8
	wr(8'hAC, 8'h34); wr(8'hA0, 8'd100); wr(8'hA0, 8'd0); wr(8'hB8, 8'd0);
	ticks(90);  rd(8'hE8); expect8("t0 early", 8'h00);
	ticks(20);  rd(8'hE8); expect8("t0 fired", 8'h02);
	ticks(200); rd(8'hB8); expect8("t0 overflow count", 8'd3);
	wr(8'hAC, 8'h34);                 // stop it
	wr(8'hE8, 8'h02); rd(8'hE8); expect8("t0 cleared", 8'h00);

	// counter 1, mode 0, 50 ticks: fires once, OUT stays high over the wrap
	wr(8'hAC, 8'h70); wr(8'hA4, 8'd50); wr(8'hA4, 8'd0);
	wr(8'hAC, 8'hE4); rd(8'hA4); expect8("t1 OUT low", 8'h30);
	ticks(40);  rd(8'hE8); expect8("t1 early", 8'h00);
	ticks(20);  rd(8'hE8); expect8("t1 fired", 8'h04);
	wr(8'hAC, 8'hE4); rd(8'hA4); expect8("t1 OUT high", 8'hB0);
	wr(8'hE8, 8'h04);
	ticks(66000); rd(8'hE8); expect8("t1 once only", 8'h00);
	// a new count is another one-shot (TIMER1_INT writes FF FF)
	wr(8'hA4, 8'd30); wr(8'hA4, 8'd0);
	ticks(40);  rd(8'hE8); expect8("t1 again", 8'h04);
	wr(8'hE8, 8'h04);

	// counter 2 counts every 32nd tick: 3 -> about 96 ticks
	wr(8'hAC, 8'hB0); wr(8'hA8, 8'd3); wr(8'hA8, 8'd0);
	ticks(50);  rd(8'hE8); expect8("t2 early", 8'h00);
	ticks(60);  rd(8'hE8); expect8("t2 fired", 8'h08);
	wr(8'hE8, 8'h08);

	// interrupt at once: mode 0, mode 1, mode 0 (TIME_$WRT_TIMER with 0)
	wr(8'hAC, 8'hB0); rd(8'hE8); expect8("t2 mode 0 quiet", 8'h00);
	wr(8'hAC, 8'hB2); wr(8'hAC, 8'hB0);
	rd(8'hE8); expect8("t2 forced", 8'h08);
	if (!irq) begin $display("FAIL irq"); fails = fails + 1; end
	wr(8'hE8, 8'h08);
	ticks(300); rd(8'hE8); expect8("t2 stopped", 8'h00);

	if (fails == 0) $display("ALL TESTS PASSED"); else $display("TEST FAILED (%0d)", fails);
	$finish;
end
endmodule
