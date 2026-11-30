//============================================================================
//  scsi_tape — a read-only SCSI sequential-access device (cartridge tape)
//  on one ID, backed by a MiSTer block device holding a cptape `.ct` image.
//
//  The end of the image reads as one more filemark, then blank tape.
//  The image: raw 512-byte tape blocks.  A block filled with the bytes
//  DE AF FA ED (x 128) is a filemark; the end of the image is the end of
//  the recorded data.  (Apollo cptape / MAME sc499 format, the SR10.4
//  Domain/OS install tapes.)
//
//  What reads it: the Apollo MD monitor's tape boot (MD11 sub_2ea9c,
//  sub_2f940) and the Domain/OS SCSI tape driver.  MD: LOAD, TEST UNIT READY,
//  READ BLOCK LIMITS (min = max = 512 means fixed blocks), READ(6) in fixed
//  mode until CHECK CONDITION with a filemark in the sense, REWIND, SPACE.
//  Behaviour reference: MAME src/devices/bus/nscsi/tape.cpp, SCSI-2 10.2.
//
//  Commands:
//    00 TEST UNIT READY         GOOD, or NOT READY with no image
//    01 REWIND                  position 0
//    02 REQUEST BLOCK ADDRESS   the QIC drives' position, 3 bytes (the block
//                               number in the image, filemark blocks included);
//    0C SEEK BLOCK              goes to one.  The Domain/OS kernel asks for
//                               the address when it acquires the tape
//    03 REQUEST SENSE           extended sense (70h): key, FM / EOM / ILI,
//                               information = residue, ASC
//    05 READ BLOCK LIMITS       max = min = 512
//    08 READ(6)                 fixed (count in blocks) or variable (count in
//                               bytes, one tape block): stops at a filemark
//                               (CHECK, NO SENSE + FM, positioned after it) or
//                               at the end of data (CHECK, BLANK CHECK + EOM)
//    0A WRITE(6), 10 WRITE FILEMARKS (count > 0), 19 ERASE:
//                               CHECK, DATA PROTECT (the medium is read-only);
//                               WRITE FILEMARKS with count 0 is GOOD
//    11 SPACE                   blocks (stops at a filemark), filemarks, end
//                               of data; forward and backward
//    12 INQUIRY                 type 01h, removable
//    15 MODE SELECT(6)          data taken and dropped
//    1A MODE SENSE(6)           write-protected, buffered, 512-byte blocks
//    16 RESERVE, 17 RELEASE, 1B LOAD UNLOAD, 1D SEND DIAGNOSTIC,
//    1E PREVENT ALLOW           GOOD
//  Anything else: CHECK, ILLEGAL REQUEST.  A mount raises UNIT ATTENTION for
//  the next command other than INQUIRY / REQUEST SENSE.
//
//  Bus side (the same protocol as scsi_target): answers a selection with
//  its ID bit, takes MESSAGE OUT while ATN is up (IDENTIFY sets the LUN; a
//  LUN other than 0 answers INQUIRY with qualifier 3 and fails the rest),
//  a 6-byte CDB, DATA IN / DATA OUT, STATUS, COMMAND COMPLETE, bus free.
//  Never reselects.  SCSI RST drops the connection (the position stays).
//
//  Block side (hps_io WIDE = 1): one 512-byte block per request at
//  sd_lba = the tape position; reads land through sd_buff_wr while sd_ack
//  is up, and the filemark pattern is checked as they arrive.  Every block
//  passed over, by READ or SPACE, is read once.
//============================================================================

module scsi_tape
#(
	parameter [2:0] ID = 3'd3
)
(
	input             clk,
	input             reset,

	output     [7:0] scsi_data_o,
	output           scsi_bsy_o, scsi_sel_o, scsi_atn_o, scsi_ack_o, scsi_rst_o,
	output           scsi_req_o, scsi_msg_o, scsi_cd_o, scsi_io_o,
	input      [7:0] scsi_data_i,
	input            scsi_bsy_i, scsi_sel_i, scsi_atn_i, scsi_ack_i, scsi_rst_i,
	input            scsi_req_i, scsi_msg_i, scsi_cd_i, scsi_io_i,

	input             img_mounted,
	input      [63:0] img_size,
	input             img_readonly,

	output reg [31:0] sd_lba,
	output      [5:0] sd_blk_cnt,
	output reg        sd_rd,
	output            sd_wr,
	input             sd_ack,
	input      [12:0] sd_buff_addr,
	input      [15:0] sd_buff_dout,
	input             sd_buff_wr,
	output     [15:0] sd_buff_din,

	// debug (rtl/lan_wire.sv puts these in the DDR3 mailbox for devmem)
	output reg        dbg_ev_stb,   // one clock per command, at its status phase
	output reg [63:0] dbg_ev,       // {op, cdb[4], status, key, asc, fm, eom, ili, 0, pos[23:0]}
	output     [63:0] dbg_live      // {st, bus lines, sd_rd, sd_ack, mounted, 0, pos}
);

assign sd_blk_cnt  = 6'd0;
assign sd_wr       = 1'b0;
assign sd_buff_din = 16'h0000;

// ---- sense ----
localparam [3:0] SK_NONE = 4'h0, SK_NOT_READY = 4'h2, SK_ILLEGAL = 4'h5,
                 SK_UNIT_ATT = 4'h6, SK_PROTECT = 4'h7, SK_BLANK = 4'h8;
localparam [7:0] ASC_NONE = 8'h00, ASC_FM = 8'h00, ASC_BAD_OP = 8'h20, ASC_BAD_CDB = 8'h24,
                 ASC_LUN = 8'h25, ASC_WPROT = 8'h27, ASC_CHANGED = 8'h28, ASC_NO_MEDIUM = 8'h3A,
                 ASC_EOD = 8'h00;

localparam [223:0] INQ = "HP9K425 SCSI TAPE       1.0 ";

// synthesized data-in
localparam [2:0] K_INQ = 3'd0, K_SENSE = 3'd1, K_RBL = 3'd2, K_MSENSE = 3'd3, K_RBA = 3'd4;

localparam [4:0] S_IDLE = 5'd0,  S_SETTLE = 5'd1,  S_WSEL0 = 5'd2,  S_MSGO  = 5'd3,
                 S_CMD  = 5'd4,  S_EXEC   = 5'd5,  S_DIN   = 5'd6,  S_DOUT  = 5'd7,
                 S_BLK  = 5'd8,  S_BLKW   = 5'd9,  S_BLKD  = 5'd10, S_SEND0 = 5'd11,
                 S_SEND1= 5'd12, S_SEND2  = 5'd13, S_NEXT  = 5'd14, S_STAT  = 5'd15,
                 S_MSGI = 5'd16, S_FREE   = 5'd17, S_TXB   = 5'd18, S_TXW   = 5'd19,
                 S_RXB  = 5'd20, S_RXW    = 5'd21, S_SPC   = 5'd22;

// ---- image ----
reg        mounted = 1'b0;
reg [31:0] blocks  = 32'd0;
reg        ua      = 1'b0;                 // unit attention pending
always @(posedge clk)
	if (img_mounted) begin
		mounted <= (img_size != 64'd0);
		blocks  <= img_size[40:9];
	end

// ---- the block buffer: 256 words, little-endian ([7:0] = even byte) ----
reg [15:0] buf_ram [0:255];
reg  [7:0] b_raddr;
reg [15:0] b_q;
reg        b_fm;                            // every word so far matched the filemark
always @(posedge clk) begin
	if (sd_ack && sd_buff_wr) buf_ram[sd_buff_addr[7:0]] <= sd_buff_dout;
	b_q <= buf_ram[b_raddr];
end

// ---- bus outputs ----
reg        bsy_o, req_o, msg_o, cd_o, io_o;
reg  [7:0] data_o;
assign scsi_data_o = data_o;
assign {scsi_bsy_o, scsi_req_o, scsi_msg_o, scsi_cd_o, scsi_io_o} = {bsy_o, req_o, msg_o, cd_o, io_o};
assign {scsi_sel_o, scsi_atn_o, scsi_ack_o, scsi_rst_o} = 4'b0000;
wire unused_bus = &{1'b0, scsi_req_i, scsi_msg_i, scsi_cd_i, scsi_io_i, img_readonly};

// ---- state ----
reg  [4:0] st, ret;
reg  [3:0] cnt;
reg  [7:0] rxd;
reg  [7:0] cdb [0:5];
reg  [2:0] cpos;
reg        ident;
reg  [2:0] lun;
reg  [7:0] status;
reg [31:0] tpos;                            // tape position (block index)

reg  [3:0] s_key;  reg [7:0] s_asc;
reg        s_fm, s_eom, s_ili, s_valid;
reg [31:0] s_info;
reg  [3:0] so_key; reg [7:0] so_asc;        // the sense being reported
reg        so_fm, so_eom, so_ili, so_valid;
reg [31:0] so_info;

reg  [2:0] kind;
reg  [7:0] xlen, xpos;                      // synthesized data in
reg  [9:0] bpos;                            // byte within the block buffer
reg  [9:0] blen;                            // bytes of this block to send

// a READ / SPACE in progress
reg        op_read;                         // READ (else SPACE)
reg        fixed;
reg [23:0] left;                            // blocks still to read / units to space
reg [23:0] want;                            // the request, for the residue
reg        back;                            // spacing backward
reg  [1:0] spc_code;
reg [23:0] vlen;                            // variable read: bytes asked for

wire [7:0] op = cdb[0];
assign dbg_live = {st, scsi_rst_i, scsi_atn_i, scsi_sel_i, scsi_bsy_i, scsi_ack_i, scsi_req_i,
                   scsi_msg_i, scsi_cd_i, scsi_io_i, sd_rd, sd_ack, mounted, 15'd0, tpos};
wire       bad_lun = ident && lun != 3'd0;

function automatic [7:0] synth(input [2:0] k, input [7:0] i);
	begin
		synth = 8'h00;
		case (k)
		K_INQ:
			if (bad_lun) synth = (i == 8'd0) ? 8'h7F : 8'h00;
			else case (i)
			8'd0: synth = 8'h01;                 // sequential access
			8'd1: synth = 8'h80;                 // removable
			8'd2: synth = 8'h02;                 // SCSI-2
			8'd3: synth = 8'h02;                 // response format 2
			8'd4: synth = 8'd31;                 // additional length
			default: if (i >= 8'd8 && i < 8'd36) synth = INQ[(8'd35 - i) * 8 +: 8];
			endcase
		K_SENSE:
			case (i)
			8'd0:  synth = {so_valid, 7'h70};
			8'd2:  synth = {so_fm, so_eom, so_ili, 1'b0, so_key};
			8'd3:  synth = so_info[31:24];
			8'd4:  synth = so_info[23:16];
			8'd5:  synth = so_info[15:8];
			8'd6:  synth = so_info[7:0];
			8'd7:  synth = 8'd10;                // additional sense length
			8'd12: synth = so_asc;
			8'd13: synth = (so_fm && so_key == SK_NONE) ? 8'h01 :        // filemark detected
			               (so_eom && so_key == SK_BLANK) ? 8'h05 : 8'h00; // end of data
			default: ;
			endcase
		K_RBA:                                   // the block address, 3 bytes
			case (i)
			8'd0: synth = tpos[23:16];
			8'd1: synth = tpos[15:8];
			8'd2: synth = tpos[7:0];
			default: ;
			endcase
		K_RBL:
			case (i)
			8'd2: synth = 8'h02;                 // max 512
			8'd4: synth = 8'h02;                 // min 512
			default: ;
			endcase
		K_MSENSE:
			case (i)
			8'd0:  synth = 8'd11;                // mode data length
			8'd2:  synth = 8'h90;                // write-protected, buffered mode 1
			8'd3:  synth = 8'd8;                 // block descriptor length
			8'd4:  synth = 8'h05;                // density: QIC-24
			8'd10: synth = 8'h02;                // block length 512
			default: ;
			endcase
		endcase
	end
endfunction

task automatic set_phase(input [2:0] p);    // {MSG, C/D, I/O}
	{msg_o, cd_o, io_o} <= p;
endtask

task automatic check(input [3:0] key, input [7:0] asc, input fm, input eom, input ili, input [31:0] info, input valid);
	status  <= 8'h02;
	s_key   <= key;  s_asc <= asc;
	s_fm    <= fm;   s_eom <= eom; s_ili <= ili;
	s_info  <= info; s_valid <= valid;
endtask

always @(posedge clk) begin
	dbg_ev_stb <= 1'b0;
	if (img_mounted) ua <= (img_size != 64'd0);

	if (reset || scsi_rst_i) begin
		bsy_o <= 1'b0; req_o <= 1'b0; data_o <= 8'h00;
		{msg_o, cd_o, io_o} <= 3'b000;
		st <= S_IDLE; ret <= S_IDLE;
		ident <= 1'b0;
		if (reset) begin
			sd_rd <= 1'b0; sd_lba <= 32'd0; tpos <= 32'd0;
			s_key <= SK_NONE; s_asc <= ASC_NONE; {s_fm, s_eom, s_ili, s_valid} <= 4'd0; s_info <= 32'd0;
		end
	end
	else begin
		if (sd_ack) sd_rd <= 1'b0;

		case (st)
		S_IDLE:
			if (scsi_sel_i && !scsi_bsy_i && scsi_data_i[ID]) begin
				cnt <= 4'd0;
				st  <= S_SETTLE;
			end

		S_SETTLE: begin
			cnt <= cnt + 4'd1;
			if (cnt == 4'd15) begin
				if (scsi_sel_i && !scsi_bsy_i && scsi_data_i[ID]) begin
					bsy_o <= 1'b1;
					st    <= S_WSEL0;
				end
				else st <= S_IDLE;
			end
		end

		S_WSEL0:
			if (!scsi_sel_i) begin
				ident <= 1'b0;
				cpos  <= 3'd0;
				if (scsi_atn_i) begin set_phase(3'b110); ret <= S_MSGO; end
				else            begin set_phase(3'b010); ret <= S_CMD;  end
				st <= S_RXB;
			end

		S_MSGO: begin
			if (rxd[7]) begin ident <= 1'b1; lun <= rxd[2:0]; end
			if (scsi_atn_i) begin ret <= S_MSGO; st <= S_RXB; end
			else begin set_phase(3'b010); ret <= S_CMD; st <= S_RXB; end
		end

		S_CMD: begin
			cdb[cpos] <= rxd;
			cpos <= cpos + 3'd1;
			// group 0 only: 6 bytes (a longer CDB is taken as its first 6 and fails)
			if (cpos == 3'd5) st <= S_EXEC;
			else begin ret <= S_CMD; st <= S_RXB; end
		end

		S_EXEC: begin
`ifdef VERILATOR
			$display("[TAPE] cdb %02x %02x %02x %02x %02x %02x  pos %0d", cdb[0], cdb[1], cdb[2], cdb[3], cdb[4], cdb[5], tpos);
`endif
			status <= 8'h00;
			xpos   <= 8'd0;
			st     <= S_STAT;
			if (op != 8'h03) begin s_key <= SK_NONE; s_asc <= ASC_NONE; {s_fm, s_eom, s_ili, s_valid} <= 4'd0; s_info <= 32'd0; end

			if (op == 8'h12) begin                          // INQUIRY
				kind <= K_INQ;
				xlen <= (cdb[4] < 8'd36) ? cdb[4] : 8'd36;
				set_phase(3'b001);
				st   <= S_DIN;
			end
			else if (op == 8'h03) begin                     // REQUEST SENSE
				kind <= K_SENSE;
				xlen <= (cdb[4] == 8'd0) ? 8'd4 : (cdb[4] < 8'd18) ? cdb[4] : 8'd18;
				if (bad_lun) begin
					so_key <= SK_ILLEGAL; so_asc <= ASC_LUN; {so_fm, so_eom, so_ili, so_valid} <= 4'd0; so_info <= 32'd0;
				end
				else if (s_key == SK_NONE && !s_fm && !s_eom && !s_ili && !mounted) begin
					so_key <= SK_NOT_READY; so_asc <= ASC_NO_MEDIUM; {so_fm, so_eom, so_ili, so_valid} <= 4'd0; so_info <= 32'd0;
				end
				else if (s_key == SK_NONE && !s_fm && !s_eom && !s_ili && ua) begin
					so_key <= SK_UNIT_ATT; so_asc <= ASC_CHANGED; {so_fm, so_eom, so_ili, so_valid} <= 4'd0; so_info <= 32'd0;
					ua <= 1'b0;
				end
				else begin
					so_key <= s_key; so_asc <= s_asc; so_fm <= s_fm; so_eom <= s_eom; so_ili <= s_ili;
					so_valid <= s_valid; so_info <= s_info;
				end
				s_key <= SK_NONE; s_asc <= ASC_NONE; {s_fm, s_eom, s_ili, s_valid} <= 4'd0; s_info <= 32'd0;
				set_phase(3'b001);
				st <= S_DIN;
			end
			else if (bad_lun)
				check(SK_ILLEGAL, ASC_LUN, 0, 0, 0, 0, 0);
			else if (!mounted)
				check(SK_NOT_READY, ASC_NO_MEDIUM, 0, 0, 0, 0, 0);
			else if (ua) begin
				check(SK_UNIT_ATT, ASC_CHANGED, 0, 0, 0, 0, 0);
				ua <= 1'b0;
			end
			else case (op)
			8'h00, 8'h16, 8'h17, 8'h1D, 8'h1E: ;            // TUR, RESERVE, RELEASE, SEND DIAG, PREVENT
			8'h01: tpos <= 32'd0;                           // REWIND
			8'h1B: if (cdb[4][0] || !cdb[4][1]) tpos <= 32'd0;  // LOAD (or UNLOAD: back to the start)
			8'h02: begin                                    // REQUEST BLOCK ADDRESS (QIC)
				kind <= K_RBA; xlen <= (cdb[4] == 8'd0 || cdb[4] > 8'd3) ? 8'd3 : cdb[4]; set_phase(3'b001); st <= S_DIN;
			end
			8'h0C:                                          // SEEK BLOCK (QIC): past the end goes to the end
				tpos <= ({8'd0, cdb[2], cdb[3], cdb[4]} > blocks) ? blocks : {8'd0, cdb[2], cdb[3], cdb[4]};
			8'h05: begin                                    // READ BLOCK LIMITS
				kind <= K_RBL; xlen <= 8'd6; set_phase(3'b001); st <= S_DIN;
			end
			8'h1A: begin                                    // MODE SENSE(6)
				kind <= K_MSENSE; xlen <= (cdb[4] < 8'd12) ? cdb[4] : 8'd12; set_phase(3'b001); st <= S_DIN;
			end
			8'h15: begin                                    // MODE SELECT(6): take and drop
				xlen <= cdb[4];
				if (cdb[4] != 8'd0) begin set_phase(3'b000); st <= S_DOUT; end
			end
			8'h10:                                          // WRITE FILEMARKS
				if ({cdb[2], cdb[3], cdb[4]} != 24'd0) check(SK_PROTECT, ASC_WPROT, 0, 0, 0, 0, 0);
			8'h0A, 8'h19:                                   // WRITE, ERASE
				check(SK_PROTECT, ASC_WPROT, 0, 0, 0, 0, 0);
			8'h08: begin                                    // READ(6)
				op_read <= 1'b1;
				fixed   <= cdb[1][0];
				back    <= 1'b0;
				if (cdb[1][0]) begin left <= {cdb[2], cdb[3], cdb[4]}; want <= {cdb[2], cdb[3], cdb[4]}; end
				else           begin left <= 24'd1; want <= 24'd1; end
				vlen    <= {cdb[2], cdb[3], cdb[4]};
				// DATA IN only once a data block is in hand (S_BLKD): a filemark or
				// the end of data goes from COMMAND straight to STATUS, as a drive
				// that has read ahead does.  The HPS fetch can take milliseconds on
				// the board; DATA IN shown meanwhile had the boot ROM start a DMA
				// that the filemark then left unfinished, and abort the command
				if ({cdb[2], cdb[3], cdb[4]} != 24'd0) st <= S_BLK;
			end
			8'h11: begin                                    // SPACE
				op_read  <= 1'b0;
				spc_code <= cdb[1][1:0];
				back     <= cdb[2][7];
				left     <= cdb[2][7] ? -{cdb[2], cdb[3], cdb[4]} : {cdb[2], cdb[3], cdb[4]};
				want     <= cdb[2][7] ? -{cdb[2], cdb[3], cdb[4]} : {cdb[2], cdb[3], cdb[4]};
				if (cdb[1][2:0] == 3'd3) tpos <= blocks + 32'd1;   // end of data, past the closing filemark
				else if (cdb[1][2:0] > 3'd1) check(SK_ILLEGAL, ASC_BAD_CDB, 0, 0, 0, 0, 0);
				else if ({cdb[2], cdb[3], cdb[4]} != 24'd0) st <= S_SPC;
			end
			default: check(SK_ILLEGAL, ASC_BAD_OP, 0, 0, 0, 0, 0);
			endcase
		end

		// ---- synthesized DATA IN ----
		S_DIN:
			if (xpos == xlen) st <= S_STAT;
			else begin
				data_o <= synth(kind, xpos);
				xpos   <= xpos + 8'd1;
				ret    <= S_DIN;
				st     <= S_TXB;
			end

		// ---- MODE SELECT data out, dropped ----
		S_DOUT:
			if (xpos == xlen) st <= S_STAT;
			else begin
				xpos <= xpos + 8'd1;
				ret  <= S_DOUT;
				st   <= S_RXB;
			end

		// ---- one step of a READ or SPACE ----
		S_SPC: begin
			if (left == 24'd0) st <= S_STAT;
			else if (back) begin
				if (tpos == 32'd0)
					// beginning of medium
					check(SK_NONE, ASC_NONE, 0, 1, 0, {8'd0, left}, 1);
				else begin
					tpos <= tpos - 32'd1;
					st   <= S_BLK;
				end
			end
			else st <= S_BLK;
		end

		S_BLK:
			if (tpos == blocks) begin
				// the end of the image reads as one more filemark, as a written
				// tape ends in tape marks (images end at their last label block)
				b_fm <= 1'b1;
				st   <= S_BLKD;
			end
			else if (!back && tpos > blocks) begin
				// past that: end of data
				check(SK_BLANK, ASC_EOD, 0, 1, 0, {8'd0, left}, 1);
				st <= S_STAT;
			end
			else begin
				sd_lba <= tpos;
				sd_rd  <= 1'b1;
				b_fm   <= 1'b1;
				st     <= S_BLKW;
			end

		S_BLKW:                                 // wait for sd_ack to rise ...
			if (sd_ack) st <= S_BLKD;

		S_BLKD: begin                           // ... and fall; check the words as they land
			if (sd_ack && sd_buff_wr && sd_buff_dout != (sd_buff_addr[0] ? 16'hEDFA : 16'hAFDE)) b_fm <= 1'b0;
			if (!sd_ack) begin
				if (b_fm) begin
					// a filemark
					if (op_read) begin
						tpos <= tpos + 32'd1;
						check(SK_NONE, ASC_FM, 1, 0, 0, fixed ? {8'd0, left} : {8'd0, vlen}, 1);
						st <= S_STAT;
					end
					else if (spc_code == 2'd1) begin
						// spacing over filemarks: one more passed
						if (!back) tpos <= tpos + 32'd1;
						left <= left - 24'd1;
						st   <= S_SPC;
					end
					else begin
						// spacing over blocks stops at a filemark
						if (!back) tpos <= tpos + 32'd1;
						check(SK_NONE, ASC_FM, 1, 0, 0, {8'd0, left}, 1);
						st <= S_STAT;
					end
				end
				else if (op_read) begin
					bpos <= 10'd0;
					blen <= (fixed || vlen >= 24'd512) ? 10'd512 : vlen[9:0];
					set_phase(3'b001);
					st   <= S_SEND0;
				end
				else begin
					if (!back) tpos <= tpos + 32'd1;
					if (spc_code == 2'd0) left <= left - 24'd1;
					st <= S_SPC;
				end
			end
		end

		// ---- one data block to the initiator ----
		S_SEND0: begin
			if (bpos == blen) begin
				tpos <= tpos + 32'd1;
				st   <= S_NEXT;
			end
			else begin
				b_raddr <= bpos[8:1];
				st      <= S_SEND1;
			end
		end
		S_SEND1: st <= S_SEND2;                 // b_q follows b_raddr
		S_SEND2: begin
			data_o <= bpos[0] ? b_q[15:8] : b_q[7:0];
			bpos   <= bpos + 10'd1;
			ret    <= S_SEND0;
			st     <= S_TXB;
		end
		S_NEXT: begin
			if (fixed) begin
				left <= left - 24'd1;
				st   <= (left == 24'd1) ? S_STAT : S_BLK;
			end
			else begin
				// variable: one block; a length other than 512 is an incorrect length
				if (vlen != 24'd512 && !cdb[1][1])
					check(SK_NONE, ASC_NONE, 0, 0, 1, (vlen > 24'd512) ? {8'd0, vlen} - 32'd512 : 32'd512 - {8'd0, vlen}, 1);
				st <= S_STAT;
			end
		end

		// ---- STATUS, MESSAGE IN, BUS FREE ----
		S_STAT: begin
			dbg_ev_stb <= 1'b1;
			dbg_ev     <= {op, cdb[4], status, s_key, s_asc, s_fm, s_eom, s_ili, 1'b0, tpos[23:0]};
`ifdef VERILATOR
			$display("[TAPE]   status %02x key %x asc %02x fm %b eom %b ili %b info %0d  pos %0d", status, s_key, s_asc, s_fm, s_eom, s_ili, s_info, tpos);
`endif
			set_phase(3'b011);
			data_o <= status;
			ret    <= S_MSGI;
			st     <= S_TXB;
		end
		S_MSGI: begin
			set_phase(3'b111);
			data_o <= 8'h00;                    // COMMAND COMPLETE
			ret    <= S_FREE;
			st     <= S_TXB;
		end
		S_FREE: begin
			bsy_o  <= 1'b0;
			set_phase(3'b000);
			data_o <= 8'h00;
			st     <= S_IDLE;
		end

		// ---- one byte to / from the initiator ----
		S_TXB: begin
			req_o <= 1'b1;
			if (scsi_ack_i) begin req_o <= 1'b0; data_o <= 8'h00; st <= S_TXW; end
		end
		S_TXW: if (!scsi_ack_i) st <= ret;
		S_RXB: begin
			req_o <= 1'b1;
			if (scsi_ack_i) begin rxd <= scsi_data_i; req_o <= 1'b0; st <= S_RXW; end
		end
		S_RXW: if (!scsi_ack_i) st <= ret;

		default: st <= S_IDLE;
		endcase
	end
end

endmodule
