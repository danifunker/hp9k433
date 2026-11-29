// tb_apollo_kbd.sv -- unit bench for rtl/apollo_kbd.sv
//
// Runs the model at CLK_HZ = 1.2 MHz (1000 clocks a bit, 1200 a ms) and checks
// the byte streams of MAME's protocol: MD's presence test, the ID request,
// mode 1 key codes, mode 0 ASCII (shift, the FE numpad codes, auto repeat),
// the mouse in mode 2 and the return to mode 1.
`timescale 1ns/1ns
module tb_apollo_kbd;

localparam integer CLK_HZ = 1_200_000;
localparam integer BIT = CLK_HZ / 1200;
localparam integer MS  = CLK_HZ / 1000;

reg clk = 0, reset = 1;
always #5 clk = !clk;

reg  host_txd = 1;          // host -> keyboard
wire kbd_txd;               // keyboard -> host
reg  key_stb = 0, key_pressed = 0;
reg  [8:0] key_code = 0;
reg  mouse_stb = 0;
reg  signed [8:0] mdx = 0, mdy = 0;
reg  [2:0] mbtn = 0;
wire beep;

apollo_kbd #(.CLK_HZ(CLK_HZ)) dut (
	.clk(clk), .reset(reset),
	.rxd(host_txd), .txd(kbd_txd),
	.key_stb(key_stb), .key_pressed(key_pressed), .key_code(key_code),
	.mouse_stb(mouse_stb), .mouse_dx(mdx), .mouse_dy(mdy), .mouse_btn(mbtn),
	.beep(beep)
);

// ---- host receiver: collects the keyboard's bytes, checks parity ----
reg [7:0] got [0:255];
integer ngot = 0, perr = 0;
initial begin : rxloop
	integer i; reg [7:0] b; reg p;
	forever begin
		@(negedge kbd_txd);
		repeat (BIT / 2) @(posedge clk);
		if (kbd_txd == 0) begin
			for (i = 0; i < 8; i = i + 1) begin repeat (BIT) @(posedge clk); b[i] = kbd_txd; end
			repeat (BIT) @(posedge clk); p = kbd_txd;
			if (p != ^b) perr = perr + 1;
			repeat (BIT) @(posedge clk);
			got[ngot] = b; ngot = ngot + 1;
		end
	end
end

task send(input [7:0] b);
	integer i;
	begin
		host_txd = 0; repeat (BIT) @(posedge clk);
		for (i = 0; i < 8; i = i + 1) begin host_txd = b[i]; repeat (BIT) @(posedge clk); end
		host_txd = ^b; repeat (BIT) @(posedge clk);
		host_txd = 1; repeat (BIT) @(posedge clk);
	end
endtask

task key(input [8:0] c, input dn);
	begin
		@(posedge clk); key_code = c; key_pressed = dn; key_stb = 1;
		@(posedge clk); key_stb = 0;
		repeat (16) @(posedge clk);   // hps_io events are SPI messages apart
	end
endtask

task wait_ms(input integer n); repeat (n * MS) @(posedge clk); endtask

integer fails = 0, base = 0;
task check(input [8*48-1:0] what, input integer n, input [8*32-1:0] bytes);
	integer i; reg ok;
	begin
		ok = (ngot - base == n);
		for (i = 0; i < n && ok; i = i + 1)
			if (got[base + i] !== bytes[8*(n-1-i) +: 8]) ok = 0;
		if (ok) $display("PASS %0s", what);
		else begin
			fails = fails + 1;
			$write("FAIL %0s: got", what);
			for (i = base; i < ngot; i = i + 1) $write(" %02x", got[i]);
			$display("");
		end
		base = ngot;
	end
endtask

initial begin
	repeat (20) @(posedge clk); reset = 0;
	wait_ms(5);

	// MD11's presence test: FF 11 17 00 -> FF, 11, (nothing), FF 00
	send(8'hFF); send(8'h11); send(8'h17); send(8'h00); wait_ms(60);
	check("MD presence test (FF 11 17 00)", 4, 32'hFF11FF00);

	// ID: FF 12 21 -> FF 12 21 "3-@\r2-0\rSD-03863-MS\r" FF 00
	send(8'hFF); send(8'h12); send(8'h21); wait_ms(450);
	if (ngot - base == 25 && got[base+3] == "3" && got[base+21] == "S" && got[base+22] == 8'h0D &&
	    got[base+23] == 8'hFF && got[base+24] == 8'h00)
	     begin $display("PASS ID message (25 bytes)"); base = ngot; end
	else check("ID message", 0, 0);

	// mode 1: A down/up = 46 / C6
	send(8'hFF); send(8'h01); wait_ms(45);
	check("FF 01 -> echo, mode 1", 2, 16'hFF01);
	key(9'h01C, 1); wait_ms(5); key(9'h01C, 0); wait_ms(45);
	check("mode 1: A down 46, up C6", 2, 16'h46C6);

	// held key in mode 1: 7F every 33 ms after 33 ms
	key(9'h01C, 1); wait_ms(80); key(9'h01C, 0); wait_ms(45);
	check("mode 1: held A -> 46 7F 7F C6", 4, 32'h467F7FC6);

	// mouse: FF 02, F0^left, dx, dy
	@(posedge clk); mdx = 5; mdy = -3; mbtn = 3'b001; mouse_stb = 1; @(posedge clk); mouse_stb = 0;
	wait_ms(100);
	check("mouse: FF 02 E0 05 FD", 5, 40'hFF02E005FD);
	key(9'h01C, 1); wait_ms(60);
	check("key after mouse: FF 01 46 (7F at 33 ms)", 4, 32'hFF01467F);
	key(9'h01C, 0); wait_ms(35); base = ngot;
	@(posedge clk); mdx = 0; mdy = 0; mbtn = 0; mouse_stb = 1; @(posedge clk); mouse_stb = 0;
	wait_ms(100); base = ngot;   // button release report

	// back to mode 0: FF 00 -> FF, then FF 00
	send(8'hFF); send(8'h00); wait_ms(60);
	check("FF 00 -> FF, FF 00 (mode 0)", 3 + 2, 40'hFF01FFFF00);

	// mode 0 ASCII
	key(9'h01C, 1); key(9'h01C, 0); wait_ms(35);
	check("mode 0: a = 61", 1, 8'h61);
	key(9'h012, 1); key(9'h01C, 1); key(9'h01C, 0); key(9'h012, 0); wait_ms(35);
	check("mode 0: shift-A = 41", 1, 8'h41);
	key(9'h014, 1); key(9'h021, 1); key(9'h021, 0); key(9'h014, 0); wait_ms(35);
	check("mode 0: ctrl-C = 03", 1, 8'h03);
	key(9'h05A, 1); key(9'h05A, 0); wait_ms(35);
	check("mode 0: Return = CB", 1, 8'hCB);
	key(9'h07B, 1); key(9'h07B, 0); wait_ms(45);
	check("mode 0: numpad - = FE 2D", 2, 16'hFE2D);
	key(9'h058, 1); key(9'h058, 0); key(9'h01C, 1); key(9'h01C, 0);
	key(9'h058, 1); key(9'h058, 0); wait_ms(35);
	check("mode 0: Caps Lock a = 41", 1, 8'h41);

	// auto repeat in mode 0: space (repeats), A (does not)
	key(9'h029, 1); wait_ms(580); key(9'h029, 0); wait_ms(35);
	if (ngot - base >= 3 && ngot - base <= 4 && got[base] == 8'h20 && got[ngot-1] == 8'h20)
	     begin $display("PASS mode 0: held space repeats after 500 ms (%0d bytes)", ngot - base); base = ngot; end
	else check("mode 0: held space", 3, 24'h202020);
	key(9'h01C, 1); wait_ms(600); key(9'h01C, 0); wait_ms(35);
	check("mode 0: held a does not repeat", 1, 8'h61);

	// beeper
	send(8'hFF); send(8'h21); send(8'h81); wait_ms(45);
	check("FF 21 81 -> FF 21 81 (echo)", 3, 24'hFF2181);
	if (dut.beep_ms != 0) $display("PASS beeper on"); else begin fails = fails + 1; $display("FAIL beeper on"); end
	send(8'hFF); send(8'h21); send(8'h82); wait_ms(45); base = ngot;
	if (dut.beep_ms == 0) $display("PASS beeper off"); else begin fails = fails + 1; $display("FAIL beeper off"); end

	if (perr != 0) begin fails = fails + 1; $display("FAIL %0d parity errors", perr); end
	if (fails == 0) $display("ALL TESTS PASSED"); else $display("TEST FAILED (%0d)", fails);
	$finish;
end

endmodule
