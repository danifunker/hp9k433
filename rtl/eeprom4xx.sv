//============================================================================
//  eeprom4xx — the HP 9000/4xx configuration EEPROM (X2816, 2 KB) and its
//  controller, as the boot ROM uses them (docs/HARDWARE_425.md).
//
//  Bus view (a 16-bit device on the io16 path; the data is on the odd byte,
//  the even byte reads 0xFF):
//    $400001  ID: reads 0.  Any write ends a write session (locks).
//    $400003  control: write 0x53 arms the unlock; reads bit 4 = writes
//             enabled, bit 3 = the hidden registers exist (the ROM's
//             interface-configuration step at 0x19A5E fails without it).
//    $400005  secondary ID: reads 8; 0xCC after 0x53 enables writes.
//    $400007-$40000F  other registers: writes taken and ignored (HP-UX 9
//             writes $400007), reads 0xFF.
//    $400011-$40003F  the 24 "hidden" registers: the address high byte of
//             each built-in interface (0x6E = select code 14 ...), written by
//             the boot ROM from the EEPROM's Load section (0x19B84) and read
//             back.  Stored only: the decoder keeps the default select codes.
//    $408001 + 2k (k = 0..2047)  EEPROM byte k.  A write lands only while
//             writes are enabled; the part's write cycle and data polling
//             are not modelled (the stored byte reads back at once, which
//             is what the ROM's poll at 0x1DD96 waits for).
//    the rest of $400000-$40FFFF  reads 0xFF, writes ignored.
//
//  The array is block RAM: a read takes a clock (reg_wait), as the 98643's
//  card RAM does.  The host port (ld_*) loads the image at start-up and can
//  read it back (for saving to the SD card); it has priority over the CPU.
//============================================================================
module eeprom4xx
(
	input             clk,
	input             reset,

	input             reg_sel,     // an access to this device is being served
	input             reg_cs,      // one word half, when !reg_wait
	input             reg_we,
	input      [15:1] reg_off,     // byte offset within $400000-$40FFFF
	input       [1:0] reg_be,
	input      [15:0] reg_din,
	output     [15:0] reg_dout,
	output            reg_wait,

	// host load / dump port
	input             ld_we,
	input      [10:0] ld_addr,
	input       [7:0] ld_data,
	output reg  [7:0] ld_q,
	output reg        dirty,       // set by every CPU write that changed the array

	// boot mode: misc-constants byte $35B bit 1 (1818-4739 layout): 1 = HP,
	// 0 = Domain (DOM + Return writes $22 -> $20); for the keyboard routing
	output reg        hp_mode
);

reg  [7:0] mem [0:2047];
reg        armed, wen;

wire       is_data = reg_off[15] && (reg_off[14:12] == 3'd0);   // $408000-$408FFF
wire [10:0] k      = reg_off[11:1];
wire [4:0] creg    = reg_off[5:1];                          // $400000-$40003F words
wire       is_ctl  = !reg_off[15] && reg_off[14:6] == 9'd0;
reg  [7:0] hidden [8:31];

// one-clock read of the array: the address is held while reg_sel waits
reg  [7:0] rd_q;
reg        rd_ok;
always @(posedge clk) begin
	rd_q  <= mem[k];
	ld_q  <= mem[ld_addr];
	if (reg_cs || !reg_sel || !is_data || reg_we) rd_ok <= 0;
	else rd_ok <= 1;
end

assign reg_wait = reg_sel && is_data && !reg_we && !rd_ok;

reg [7:0] ctl_q;
always @(*) begin
	ctl_q = 8'hFF;
	if (is_ctl)
		case (creg)
		5'd0: ctl_q = 8'h00;                 // $400001 ID
		5'd1: ctl_q = {3'b000, wen, 4'b1000}; // $400003 control
		5'd2: ctl_q = 8'h08;                 // $400005 secondary ID
		5'd3, 5'd4, 5'd5, 5'd6, 5'd7: ctl_q = 8'hFF;
		default: ctl_q = hidden[creg];
		endcase
end
assign reg_dout = {8'hFF, is_data ? rd_q : ctl_q};

always @(posedge clk) begin
	if (reset) begin
		for (int h = 8; h < 32; h = h + 1) hidden[h] <= 8'h00;
		armed <= 0;
		wen   <= 0;
		dirty <= 0;
	end
	else begin
		if (reg_cs && reg_we && reg_be[0]) begin
			if (is_data) begin
				if (wen) dirty <= 1;
			end
			else if (is_ctl)
				case (creg)
				5'd0: begin armed <= 0; wen <= 0; end
				5'd1: armed <= (reg_din[7:0] == 8'h53);
				5'd2: begin
					if (armed && reg_din[7:0] == 8'hCC) wen <= 1;
					armed <= 0;
				end
				5'd3, 5'd4, 5'd5, 5'd6, 5'd7: ;
				default: hidden[creg] <= reg_din[7:0];
				endcase
		end
	end
end

always @(posedge clk) begin
	if (ld_we)
		mem[ld_addr] <= ld_data;
	else if (!reset && reg_cs && reg_we && reg_be[0] && is_data && wen)
		mem[k] <= reg_din[7:0];
end

initial hp_mode = 1'b1;
always @(posedge clk) begin
	if (ld_we && ld_addr == 11'h35B)
		hp_mode <= ld_data[1];
	else if (!reset && reg_cs && reg_we && reg_be[0] && is_data && wen && k == 11'h35B)
		hp_mode <= reg_din[1];
end

endmodule
