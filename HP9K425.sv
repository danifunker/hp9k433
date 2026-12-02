//============================================================================
//  HP9K425 - HP Apollo 9000 Model 433t / 425t for MiSTer.
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  The machine is rtl/hp425_top.sv; this file is the MiSTer shell around it:
//    clocks     33.000 MHz clk_sys (CPU, devices), 99 MHz clk_ram (SDRAM)
//    SDRAM      main RAM at 0 (8/16/32/64/128 MB); boot ROM (256 KB) and the
//               graphics card ROM in block RAM (rtl/mem/rom_bram.sv)
//    DDR3       A1416A / 98550A VRAM at 0x3000_0000 (video) / 0x3020_0000
//               (overlay), 8 bpp, stride 2048, read by rtl/scanout.sv
//    palette    the Nereid colormap, mirrored into the framebuffer palette
//    ROMs       games/HP9K425/boot0.rom  boot ROM 1818-4990 (HP Rev 2.0 + MD11)
//                                boot1.rom  A1416A ROM (or the 98550A ROM)
//                                boot2.rom  8042 firmware 1820-4784.bin
//                                boot3.rom  config EEPROM image 1818-4739 (2 KB)
//    SCSI       98265A at select code 14: S0 / S1 disk images on IDs 0 / 1,
//               S2 CD-ROM on ID 2 (Main's support/hp9k translates CUE/CHD)
//    serial     MiSTer's UART: the 98644 (select code 9, HP-UX console) and
//               the utility chip's APCI1 (Domain console) share it
//    keyboard   PS/2 -> HP-HIL ITF keycodes -> the HIL loop
//    mouse      PS/2 mouse -> HP 46060B on the HIL loop
//
//  Overlay planes are not composited by the framebuffer (docs/PLAN_385.md
//  §4, option A).
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Default values for ports not used in this core /////////

assign ADC_BUS  = 'Z;
assign USER_OUT = '1;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

assign AUDIO_S   = 1;              // signed: the keyboard beeper (SN76494)
assign AUDIO_MIX = 0;

assign LED_DISK = {1'b0, |sd_ack};
assign LED_POWER = 0;
assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

// the settings the machine runs with (taken at reset, below)
reg [127:0] cfg = 0;
wire        cfg_pending;

wire [1:0] ar = cfg[122:121];

// 1280 x 1024 is 5:4
assign VIDEO_ARX = (!ar) ? 12'd5 : (ar - 1'd1);
assign VIDEO_ARY = (!ar) ? 12'd4 : 12'd0;

`include "build_id.v"
// The OSD follows the computer-core standard (hp9000-715
// docs/osd-standard.md): the media and Load ROM, Memory and Network
// interface on the top page, then Video (P2), Input (P3) and Advanced (P5).
// Every setting but the media and Input waits for the next reset ("Apply and
// reset"; cfg below), and "Changes pending" (menumask bit 0) shows while one
// differs from what is running.
localparam CONF_STR = {
	"HP9K425;;",
	"-;",
	// "SC": Main_MiSTer remembers the image (config/HP9K425.s<n>) and
	// mounts it again at every core start; F0 loads another boot ROM through
	// the boot0.rom path (ioctl index 0) for this session only
	"SC0,IMGHDVRAW,Pri. disk (ID 0);",
	"SC1,IMGHDVRAW,Disk (ID 1);",
	"SC2,ISOCUECHD,CD-ROM (ID 2);",
	// read-only cartridge tape: a cptape .ct image (512-byte blocks,
	// DE AF FA ED blocks are filemarks), e.g. the SR10.4 install tapes
	"SC3,CT RAW,Tape (ID 3);",
	"F0,ROM,Load ROM;",
	"-;",
	// index 0 of each option is its default (status 0 with no saved .CFG);
	// 128MB needs a 128 MB SDRAM module
	"O[4:2],Memory,32MB,64MB,128MB,8MB,16MB;",
	// $5F400E model ID: 433t (33 MHz, ID 4) or 425t (ID 5); the CPU clock is
	// 33 MHz either way
	"O[7],Model,433t,425t;",
	// the 98643A LAN card at select code 21; None removes the card. Main's
	// hp9k_enet bridge reads these bits itself, so the link acts at once
	"O[14:12],Network interface,eth0,None,eth1,macvlan,tap0;",
	"-;",
	"P2,Video;",
	"P3,Input;",
	"P5,Advanced;",
	"-;",
	"h0-,Changes pending;",
	"R[0],Apply and reset;",

	"P2O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",

	"P3O[19],Swap Alt/Win keys,No,Yes;",
	// PS/2 keys go to one keyboard: HP-HIL or the Apollo keyboard on FRODO
	// APCI0 (Domain/OS and the Domain monitor need it). MD also passes Domain
	// keys to the HP boot ROM, so feeding both doubles every key. Auto follows
	// the EEPROM's boot mode (HP -> HIL, Domain -> Domain); both stay attached
	"P3O[21:20],Keyboard,Auto,HP-HIL,Domain;",

	"P5O[5],Fast boot,Yes,No;",
	// FRODO IISR bit 0.  The HP boot ROM's three early reads always see it
	// off (rtl/frodo.sv), so On + reset in Domain mode stops the Domain
	// monitor at its > prompt instead of self-testing and autobooting
	"P5O[9],Service switch,Off,On;",
	// Domain/OS cannot hold a date after 2015 (see rtl/msm58321.sv): in
	// Domain mode the clock's year always reads as the one chosen here, at
	// once; the month, day and time are the real ones.  All are leap years.
	// Real hands it the true year, which its Aegis side shows wrapped
	// (March 1991 for December 2026)
	"P5O[24:22],Domain year,2004,1992,1996,2000,2008,2012,Real;",

	// config version: 1 when RAM became 32 MB and Fast boot Yes by default;
	// 2 when Network interface None took over the LAN card row (status bit
	// 15, now unused). Main drops a .CFG saved under another version
	"v,2;",
	"V,v",`BUILD_DATE
};

wire   [1:0] buttons;
wire [127:0] status;
wire  [10:0] ps2_key;
wire  [64:0] rtc;
wire  [24:0] ps2_mouse;

wire        ioctl_download;
wire  [15:0] ioctl_index;
wire        ioctl_wr;
wire  [26:0] ioctl_addr;
wire  [15:0] ioctl_dout;
reg         ioctl_wait = 0;

// SCSI: S0/S1 disks (IDs 0/1), S2 CD-ROM (ID 2)
wire  [3:0] img_mounted;
wire        img_readonly;
wire [63:0] img_size;
wire [31:0] sd_lba[4];
wire  [5:0] sd_blk_cnt[4];
wire  [3:0] sd_rd, sd_wr, sd_ack;
wire [12:0] sd_buff_addr;
wire [15:0] sd_buff_dout;
wire [15:0] sd_buff_din[4];
wire        sd_buff_wr;
wire [127:0] m_sd_lba;
wire [23:0] m_sd_blk_cnt;
wire [63:0] m_sd_buff_din;
assign sd_lba[0] = m_sd_lba[31:0];
assign sd_lba[1] = m_sd_lba[63:32];
assign sd_lba[2] = m_sd_lba[95:64];
assign sd_lba[3] = m_sd_lba[127:96];
assign sd_blk_cnt[0] = m_sd_blk_cnt[5:0];
assign sd_blk_cnt[1] = m_sd_blk_cnt[11:6];
assign sd_blk_cnt[2] = m_sd_blk_cnt[17:12];
assign sd_blk_cnt[3] = m_sd_blk_cnt[23:18];
assign sd_buff_din[0] = m_sd_buff_din[15:0];
assign sd_buff_din[1] = m_sd_buff_din[31:16];
assign sd_buff_din[2] = m_sd_buff_din[47:32];
assign sd_buff_din[3] = m_sd_buff_din[63:48];

hps_io #(.CONF_STR(CONF_STR), .WIDE(1), .VDNUM(4), .BLKSZ(2)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(),
	.gamma_bus(),

	.buttons(buttons),
	.status(status),
	.status_menumask({15'd0, cfg_pending}),

	.ps2_key(ps2_key),
	.RTC(rtc),
	.ps2_mouse(ps2_mouse),

	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),
	.ioctl_wait(ioctl_wait),

	.img_mounted(img_mounted),
	.img_readonly(img_readonly),
	.img_size(img_size),
	.sd_lba(sd_lba),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr)
);

///////////////////////   CLOCKS   ///////////////////////////////

wire clk_sys, clk_ram, pll_locked;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),       // 33.000 MHz
	.outclk_1(clk_ram),       // 99.000 MHz
	.locked(pll_locked)
);

///////////////////////   ROM LOADING   //////////////////////////

// boot0.rom (index 0) boot ROM, boot1.rom (0x40) card ROM, boot2.rom (0x80)
// 8042.  The boot and card ROMs live in block RAM (rom_bram), so all of the
// SDRAM is main RAM.

wire       dl_boot = ioctl_index[7:6] == 2'd0;
wire       dl_card = ioctl_index[7:6] == 2'd1;
wire       dl_hil  = ioctl_index[7:6] == 2'd2;
wire       dl_ee   = ioctl_index[7:6] == 2'd3;    // boot3.rom: config EEPROM image (2 KB)

reg  [2:0] loaded = 0;
reg        dl_d;
always @(posedge clk_sys) begin
	dl_d <= ioctl_download;
	if (dl_d && !ioctl_download) begin
		if (dl_boot) loaded[0] <= 1'b1;
		if (dl_card) loaded[1] <= 1'b1;
		if (dl_hil)  loaded[2] <= 1'b1;
	end
end

wire reset = RESET | status[0] | buttons[1] | ioctl_download | !loaded[0] | !pll_locked;

// the settings the machine runs with: the OSD's values, taken while the
// machine is in reset (Apply and reset, the board's button, a core start or
// a ROM load), so a change waits for the next reset. Input (Swap Alt/Win
// keys) and the network link (Main reads it itself) act at once; only the
// LAN card's presence (Network interface None or not) waits.
always @(posedge clk_sys) if (reset) cfg <= status;
wire   cfg_lan     = cfg[14:12] != 3'd1;
assign cfg_pending = {status[7], status[5:2], status[14:12] != 3'd1, status[122:121]}
                  != {cfg[7],    cfg[5:2],    cfg_lan,               cfg[122:121]};

// Boot and card ROM downloads.  ioctl words arrive with the file's first
// byte in [7:0]: the MAME boot ROM file is word-swapped, so its words are
// already the CPU's big-endian view; the card ROM is a plain byte stream and
// is swapped into big-endian lanes.  ioctl_addr[1] picks the longword half.
wire        rom_we  = ioctl_download && ioctl_wr && dl_boot;
wire        card_we = ioctl_download && ioctl_wr && dl_card;
wire        sdr_ack;                  // SDRAM beat acknowledge

// 8042 firmware: straight into its block RAM, a byte per clock
reg         hil_wr;
reg  [10:0] hil_addr;
reg   [7:0] hil_data, hil_hi;
reg         hil_second;

always @(posedge clk_sys) begin
	hil_wr <= 1'b0;
	if (hil_second) begin
		hil_wr <= 1'b1; hil_addr <= hil_addr + 11'd1; hil_data <= hil_hi; hil_second <= 1'b0;
	end
	if (ioctl_download && ioctl_wr && dl_hil) begin
		hil_wr <= 1'b1; hil_addr <= {ioctl_addr[10:1], 1'b0}; hil_data <= ioctl_dout[7:0];
		hil_hi <= ioctl_dout[15:8]; hil_second <= 1'b1;
	end
end

// config EEPROM image: a byte per clock into the controller's array (it
// stays in block RAM for the session; writes by the ROM are not saved yet)
reg         ee_wr;
reg  [10:0] ee_addr;
reg   [7:0] ee_data, ee_hi;
reg         ee_second;
always @(posedge clk_sys) begin
	ee_wr <= 1'b0;
	if (ee_second) begin
		ee_wr <= 1'b1; ee_addr <= ee_addr + 11'd1; ee_data <= ee_hi; ee_second <= 1'b0;
	end
	if (ioctl_download && ioctl_wr && dl_ee) begin
		ee_wr <= 1'b1; ee_addr <= {ioctl_addr[10:1], 1'b0}; ee_data <= ioctl_dout[7:0];
		ee_hi <= ioctl_dout[15:8]; ee_second <= 1'b1;
	end
end

// the card ROM's header byte at file 0x0E (bus 0x1D): 1 on the A1416A, whose
// bit mode is packed (rtl/catseye.sv)
reg         gfx_packed = 1'b0;
always @(posedge clk_sys)
	if (ioctl_download && ioctl_wr && dl_card && ioctl_addr[14:1] == 14'h7) gfx_packed <= ioctl_dout[0];

///////////////////////   MACHINE   //////////////////////////////

// RAM at the top of the address space, a power of two from 8 to 128 MB (the
// 128 MB setting needs a 128 MB SDRAM module: SDRAM address bit 26 is the
// second chip select).  OSD index: 0 32 MB (the default), 1 64 MB,
// 2 128 MB, 3 8 MB, 4 16 MB.  From cfg, so a change in the OSD takes effect
// at the next reset, never under a running OS.
wire  [2:0] ram_sel = cfg[4:2];
wire [11:0] ram_mask = ram_sel == 3'd2 ? 12'hF80 :     // 128 MB
                       ram_sel == 3'd1 ? 12'hFC0 :     //  64 MB
                       ram_sel == 3'd4 ? 12'hFF0 :     //  16 MB
                       ram_sel == 3'd3 ? 12'hFF8 :     //   8 MB
                                         12'hFE0;      //  32 MB

wire        mem_req, mem_we;
wire        mem_rom;                  // a boot / card ROM beat (block RAM, not SDRAM)
reg         rom_ack;
reg  [31:0] rom_rdata;
wire  [1:0] mem_sel;
wire [31:2] mem_addr;
wire  [3:0] mem_be;
wire [31:0] mem_wdata;
wire [31:0] sdr_rdata;

wire        vram_req, vram_we, vram_ack;
wire [21:2] vram_addr;
wire  [3:0] vram_be;
wire [31:0] vram_wdata, vram_rdata;
wire  [7:0] display_enable;
wire signed [15:0] beep;
assign AUDIO_L = beep;
assign AUDIO_R = beep;
wire  [7:0] leds;

wire        key_stb;
wire  [7:0] key_code;

// the rear-panel RS-232: the HP-UX console (98644, select code 9) and the
// Domain console (FRODO APCI1) share it, TxD wired together (both idle high)
wire        ser98644_txd;
wire  [3:0] apci_txd;
assign UART_TXD = ser98644_txd & apci_txd[1];

// Input: Swap Alt/Win keys (status[19], at once): left Alt <-> left GUI,
// right Alt <-> right GUI (ps2_key: [8] extended, [7:0] the set-2 code)
function automatic [8:0] alt_win(input [8:0] k);
	case (k)
		9'h011: alt_win = 9'h11F;   // left Alt -> left GUI
		9'h11F: alt_win = 9'h011;
		9'h111: alt_win = 9'h127;   // right Alt -> right GUI
		9'h127: alt_win = 9'h111;
		default: alt_win = k;
	endcase
endfunction
wire [10:0] kbd_key = status[19] ? {ps2_key[10:9], alt_win(ps2_key[8:0])} : ps2_key;

ps2_hil_keymap keymap
(
	.clk(clk_sys),
	.reset(reset),
	.ps2_key(kbd_key),
	.key_stb(key_stb),
	.key_code(key_code)
);

// PS/2 key events for the Domain keyboard: one strobe per ps2_key[10] toggle.
// Keyboard (status[21:20]): Auto (by the EEPROM's boot mode), HP-HIL, Domain.
wire        boot_hp_mode;
wire        kbd_domain = (status[21:20] == 2'd2) || (status[21:20] == 2'd0 && !boot_hp_mode);
reg         dkey_t;
always @(posedge clk_sys) dkey_t <= kbd_key[10];
wire        dkey_stb = (kbd_key[10] != dkey_t) && !reset;

// PS/2 mouse: {toggle, Y, X, flags(yovf,xovf,ysign,xsign,1,m,r,l)}.  Like the
// keys it goes to one side only, the HIL mouse or the Domain keyboard's
// (kbd_domain): with both fed, the HIL report raised an interrupt Domain/OS
// never clears, and the first mouse movement stopped the machine.
reg         mouse_t;
always @(posedge clk_sys) mouse_t <= ps2_mouse[24];
wire        mouse_stb = (mouse_t != ps2_mouse[24]);

// scanout <-> Nereid colormap lookup
wire  [7:0] so_video, so_overlay;
wire [23:0] so_rgb;

// LAN card <-> wire (see LAN (98643A) WIRE below)
wire        lan_tx_ready, lan_tx_we, lan_tx_send, lan_rx_avail, lan_rx_done, lan_padr_stb;
wire [10:0] lan_tx_addr, lan_tx_len, lan_rx_len, lan_rx_addr;
wire  [7:0] lan_tx_wdata, lan_rx_q;
wire [47:0] lan_padr;
wire        nb_req, nb_we, nb_ack;
wire [12:0] nb_addr;
wire [63:0] nb_wdata, nb_rdata;

// debug words for the DDR3 mailbox (rtl/lan_wire.sv; read them with devmem)
wire        dbg_ev_stb;
wire [63:0] dbg_ev, dbg_live, dbg_live2, dbg_live3, dbg_live4;

// OSD Advanced > Domain year
reg [7:0] dom_year;
always @(*) case (status[24:22])
	3'd1:    dom_year = 8'h92;
	3'd2:    dom_year = 8'h96;
	3'd3:    dom_year = 8'h00;
	3'd4:    dom_year = 8'h08;
	3'd5:    dom_year = 8'h12;
	default: dom_year = 8'h04;
endcase

hp425_top #(.DEBUG_KWATCH(0)) machine
(
	.clk(clk_sys),
	.reset(reset),
	.ce(1'b1),
	.ram_mask(ram_mask),
	.model_id(cfg[7] ? 8'd5 : 8'd4),
	.service_sw(status[9]),
	.ee_ld_we(ee_wr),
	.ee_ld_addr(ee_addr),
	.ee_ld_data(ee_data),
	.ee_ld_q(),
	.ee_dirty(),
	.apci_txd(apci_txd),
	.apci_rxd({2'b11, UART_RXD, 1'b1}),   // APCI1 is the Domain console; APCI0 (keyboard) idles
	.apci_tx_stb(),
	.apci_tx_byte(),

	.mem_req(mem_req),
	.mem_sel(mem_sel),
	.mem_we(mem_we),
	.mem_addr(mem_addr),
	.mem_be(mem_be),
	.mem_wdata(mem_wdata),
	.mem_ack(mem_rom ? rom_ack : sdr_ack),
	.mem_rdata(mem_rom ? rom_rdata : sdr_rdata),

	.leds(leds),

	.rtc_set(rtc),
	.rtc_dom_fix(status[24:22] < 3'd6),
	.rtc_dom_year(dom_year),
	.hil_key_stb(key_stb && !kbd_domain),
	.hil_key_code(key_code),
	.hil_mouse_stb(mouse_stb && !kbd_domain),
	.hil_mouse_dx({ps2_mouse[4], ps2_mouse[15:8]}),
	.hil_mouse_dy({ps2_mouse[5], ps2_mouse[23:16]}),
	.hil_mouse_btn(ps2_mouse[2:0]),
	.dkbd_en(1'b1),
	.dkbd_mouse_stb(mouse_stb && kbd_domain),
	.dkbd_mouse_btn(kbd_domain ? ps2_mouse[2:0] : 3'd0),
	.dkbd_key_stb(dkey_stb && kbd_domain),
	.dkbd_key_pressed(kbd_key[9]),
	.dkbd_key_code(kbd_key[8:0]),
	.boot_hp_mode(boot_hp_mode),
	.img_mounted(img_mounted),
	.img_size(img_size),
	.img_readonly(img_readonly),
	.sd_lba(m_sd_lba),
	.sd_blk_cnt(m_sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_buff_wr),
	.sd_buff_din(m_sd_buff_din),

	.uart_txd(ser98644_txd),
	.uart_rxd(UART_RXD),
	.uart_rts_n(UART_RTS),
	.uart_dtr_n(UART_DTR),
	.uart_cts_n(UART_CTS),
	.uart_dsr_n(UART_DSR),
	.uart_dcd_n(1'b0),               // no DCD on the MiSTer port: carrier always present
	.uart_tx_stb(),
	.uart_tx_byte(),

	.hil_rom_wr(hil_wr),
	.hil_rom_addr(hil_addr),
	.hil_rom_data(hil_data),

	.vram_req(vram_req),
	.vram_we(vram_we),
	.vram_addr(vram_addr),
	.vram_be(vram_be),
	.vram_wdata(vram_wdata),
	.vram_ack(vram_ack),
	.vram_rdata(vram_rdata),
	.audio(beep),
	.display_enable(display_enable),
	.gfx_unsupported(),
	.gfx_packed_bit(gfx_packed),
	.pix_video(so_video),
	.pix_overlay(so_overlay),
	.pix_rgb(so_rgb),

	.lan_present(cfg_lan),
	.lan_tx_ready(lan_tx_ready),
	.lan_tx_we(lan_tx_we),
	.lan_tx_addr(lan_tx_addr),
	.lan_tx_wdata(lan_tx_wdata),
	.lan_tx_send(lan_tx_send),
	.lan_tx_len(lan_tx_len),
	.lan_rx_avail(lan_rx_avail),
	.lan_rx_len(lan_rx_len),
	.lan_rx_addr(lan_rx_addr),
	.lan_rx_q(lan_rx_q),
	.lan_rx_done(lan_rx_done),
	.lan_padr(lan_padr),
	.lan_padr_stb(lan_padr_stb),

	.ev_stb(), .ev_kind(), .ev_addr(), .ev_be(), .ev_write(), .ev_data(), .ev_fc(), .ev_walker(),
	.dbg_ev_stb(dbg_ev_stb), .dbg_ev(dbg_ev), .dbg_live(dbg_live), .dbg_live2(dbg_live2), .dbg_live3(dbg_live3), .dbg_live4(dbg_live4),
	.cpu_halted(),
	.cpu_reset_out()
);

///////////////////////   SDRAM   ////////////////////////////////

// machine addresses -> SDRAM: RAM from 0 (mem_sel 1); the boot ROM
// (mem_sel 0, 128 KB) and the 98550A card ROM (mem_sel 2, 32 KB) are block RAM
assign      mem_rom   = (mem_sel != 2'd1);
wire [26:2] m_sd_addr = mem_addr[26:2] & {~ram_mask[6:0], 18'h3FFFF};

wire [31:0] boot_q, card_q;
rom_bram #(.AW(16)) boot_rom          // 256 KB: HP boot ROM + Apollo MD monitor
(
	.clk(clk_sys),
	.we(rom_we), .waddr(ioctl_addr[17:2]), .whalf(ioctl_addr[1]), .wdata(ioctl_dout),
	.raddr(mem_addr[17:2]), .q(boot_q)
);
rom_bram #(.AW(13)) card_rom
(
	.clk(clk_sys),
	.we(card_we), .waddr(ioctl_addr[14:2]), .whalf(ioctl_addr[1]), .wdata({ioctl_dout[7:0], ioctl_dout[15:8]}),
	.raddr(mem_addr[14:2]), .q(card_q)
);

// Fast boot (OSD): the boot ROM as it is read, without the cold-boot RAM
// test (0x46A: 7A02 -> 7A00) and therefore without its checksum step (0x18F6:
// BSR checksum -> MOVEQ #0,D0 / NOP), as docs/disasm/tools/bootrom_simpatch.py
// does for the sim.  Each word is replaced only if it holds the expected
// original, so another ROM revision is left alone.
wire fast_boot = !cfg[5];                  // OSD: Yes is index 0, the default
function [31:0] boot_patch;
	input [31:0] q;
	input [14:0] a;                           // longword address
	input        en;
	begin
		boot_patch = q;
		if (en) begin
			if (a == 15'h011A && q[15:0]  == 16'h7A02) boot_patch[15:0]  = 16'h7A00;
			if (a == 15'h063D && q[15:0]  == 16'h6100) boot_patch[15:0]  = 16'h7000;
			if (a == 15'h063E && q[31:16] == 16'h375A) boot_patch[31:16] = 16'h4E71;
		end
	end
endfunction

// ROM beats: the address is held with mem_req, so q is valid the clock after
// the request is seen; ack one clock after that (one pulse per request)
reg         rom_busy;
always @(posedge clk_sys) begin
	rom_ack <= 1'b0;
	if (reset) rom_busy <= 1'b0;
	else if (rom_busy) begin
		rom_busy  <= 1'b0;
		rom_ack   <= 1'b1;
		rom_rdata <= (mem_sel == 2'd0) ? boot_patch(boot_q, mem_addr[16:2], fast_boot) : card_q;
	end
	else if (mem_req && mem_rom && !rom_ack) rom_busy <= 1'b1;
end

sdram_beat32 sdram
(
	.init(!pll_locked),
	.clk_sys(clk_sys),
	.clk_ram(clk_ram),

	.req(mem_req && !mem_rom),
	.we(mem_we),
	.addr(m_sd_addr),
	.be(mem_be),
	.wdata(mem_wdata),
	.ack(sdr_ack),
	.rdata(sdr_rdata),
	.busy(),
	.line_valid_o(),
	.line_tag_o(),
	.line_data_o(),
	.line_pending_o(),
	.line_pending_tag_o(),

	.wp_valid(1'b0),
	.wp_addr(25'd0),
	.wp_be(4'd0),
	.wp_data(32'd0),
	.wq_room(),

	.SDRAM_DQ(SDRAM_DQ),
	.SDRAM_A(SDRAM_A),
	.SDRAM_DQML(SDRAM_DQML),
	.SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_BA(SDRAM_BA),
	.SDRAM_nCS(SDRAM_nCS),
	.SDRAM_nWE(SDRAM_nWE),
	.SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCAS(SDRAM_nCAS),
	.SDRAM_CKE(SDRAM_CKE),
	.SDRAM_CLK(SDRAM_CLK)
);

///////////////////////   LAN (98643A) WIRE   ///////////////////

// Frames to and from Main_MiSTer's hp9k_enet bridge through a DDR3 mailbox
// at ARM physical 0x1FF00000 (rtl/lan_wire.sv); the LANCE itself is in the
// core (rtl/lance.sv, rtl/hp98643.sv).

lan_wire #(.CLK_HZ(33_000_000)) lan_wire
(
	.clk(clk_sys),
	.dbg_ev_stb(dbg_ev_stb),
	.dbg_ev(dbg_ev),
	.dbg_live(dbg_live),
	.dbg_live2(dbg_live2),
	.dbg_live3(dbg_live3),
	.dbg_live4(dbg_live4),
	.reset(reset),
	.ena(cfg_lan && status[14:12] != 3'd1),   // the card fitted, and a link chosen now
	.mac(lan_padr),
	.mac_stb(lan_padr_stb),
	.tx_ready(lan_tx_ready),
	.tx_we(lan_tx_we),
	.tx_addr(lan_tx_addr),
	.tx_wdata(lan_tx_wdata),
	.tx_send(lan_tx_send),
	.tx_len(lan_tx_len),
	.rx_avail(lan_rx_avail),
	.rx_len(lan_rx_len),
	.rx_addr(lan_rx_addr),
	.rx_q(lan_rx_q),
	.rx_done(lan_rx_done),
	.nb_req(nb_req),
	.nb_we(nb_we),
	.nb_addr(nb_addr),
	.nb_wdata(nb_wdata),
	.nb_ack(nb_ack),
	.nb_rdata(nb_rdata)
);

///////////////////////   VRAM (DDR3) AND VIDEO   ////////////////

assign DDRAM_CLK = clk_sys;

vram_ddr3 #(.BASE(29'h0600_0000)) vram
(
	.clk(clk_sys),
	.reset(!pll_locked),
	.req(vram_req),
	.we(vram_we),
	.addr(vram_addr),
	.be(vram_be),
	.wdata(vram_wdata),
	.ack(vram_ack),
	.rdata(vram_rdata),
	.f_req(f_req),
	.f_addr(f_addr),
	.f_ack(f_ack),
	.f_valid(f_valid),
	.f_data(f_data),
	.nb_req(nb_req),
	.nb_we(nb_we),
	.nb_addr(nb_addr),
	.nb_wdata(nb_wdata),
	.nb_ack(nb_ack),
	.nb_rdata(nb_rdata),
	.DDRAM_BUSY(DDRAM_BUSY),
	.DDRAM_BURSTCNT(DDRAM_BURSTCNT),
	.DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN),
	.DDRAM_BE(DDRAM_BE),
	.DDRAM_WE(DDRAM_WE)
);

// The 98550A display: both VRAM banks scanned out of DDR3 by the core
// (rtl/scanout.sv), overlay over video through the Nereid colormaps; the
// MiSTer framebuffer is off (it can show only one 8-bit buffer, and HP's
// X server draws the pointer in the overlay bank).
wire        f_req, f_ack, f_valid;
wire [28:0] f_addr;
wire [63:0] f_data;
wire        so_hs, so_vs, so_de;
wire [23:0] so_pix;

scanout #(.BASE(29'h0600_0000), .OVL(29'h0604_0000)) scan
(
	.clk(clk_sys),
	.reset(!pll_locked),
	.f_req(f_req),
	.f_addr(f_addr),
	.f_ack(f_ack),
	.f_valid(f_valid),
	.f_data(f_data),
	.pix_video(so_video),
	.pix_overlay(so_overlay),
	.pix_rgb(so_rgb),
	.hs(so_hs),
	.vs(so_vs),
	.de(so_de),
	.rgb(so_pix)
);

// The scaler's framebuffer is not used: scanout drives the video port.  The
// QSF leaves MISTER_FB off to save the scaler's framebuffer palette.
`ifdef MISTER_FB
assign FB_EN          = 1'b0;
assign FB_FORMAT      = 5'b00011;
assign FB_WIDTH       = 12'd1280;
assign FB_HEIGHT      = 12'd1024;
assign FB_BASE        = 32'h3000_0000;
assign FB_STRIDE      = 14'd2048;
assign FB_FORCE_BLANK = 1'b0;
`ifdef MISTER_FB_PALETTE
assign FB_PAL_CLK     = clk_sys;
assign FB_PAL_ADDR    = 8'd0;
assign FB_PAL_DOUT    = 24'd0;
assign FB_PAL_WR      = 1'b0;
`endif
`endif

assign CLK_VIDEO = clk_sys;
assign CE_PIXEL  = 1'b1;
assign VGA_HS    = so_hs;
assign VGA_VS    = so_vs;
assign VGA_DE    = so_de;
assign {VGA_R, VGA_G, VGA_B} = so_pix;

// Activity: the boot ROM's diagnostic LEDs are active low; light the user
// LED while any is lit after the self-test, and during ROM downloads.
assign LED_USER = ioctl_download | (leds != 8'hFF && leds != 8'h00);

endmodule
