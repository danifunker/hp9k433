//============================================================================
//  hp425_top — HP 9000 Model 385 system, independent of the MiSTer shell.
//
//  Phase 0 scope: AP68040 (wombat_cpu) + wombat_bus32 + the HP 300 address
//  decoder.  Boot ROM, card ROM and main RAM are served through the generic
//  memory port below (a behavioural model in Verilator, SDRAM on the board).
//  Everything not decoded bus-errors: the boot ROM probes RAM size, select
//  codes and DIO-II space by catching bus errors.
//
//  Memory map (docs/PLAN_385.md §1):
//    $00000000-$0001FFFF  boot ROM (mem port, sel 0); write $1FFFC = LEDs
//    $00420000-$0042FFFF  8042 HIL controller (hil_card.sv), IRQ 1 / NMI 7
//    $00470000-$0047FFFF  built-in HP-IB + status (hpib.sv), IRQ 3
//    $00200000-$003FFFFF  98550A VRAM through the Catseye (vr_* port)
//    $00560000-$0056FFFF  98550A: card ROM on odd bytes (mem port, sel 2),
//                         reset/ID $560001, interrupt reg $560003,
//                         Catseye regs $564000 (catseye.sv), Nereid $566000
//    $00500000-$0050020F  98620C DMA (hp98620.sv), interrupt level programmable
//    $00690000-$0069003F  98644 serial, select code 9 (hp98644.sv), IRQ 5
//    $006E0000-$006E07FF  98265A SCSI, select code 14 (hp98265a.sv), IRQ 4
//    $00750000-$0075FFFF  98643A LAN, select code 21 (hp98643.sv), IRQ 5;
//                         absent (bus error) when lan_present is 0
//    $005F4000-$005F400F  system-control registers (16 bytes of RAM, as MAME)
//    $005F8000-$005F800F  MC6840 PTM (ptm6840.sv), IRQ 6
//    top N MB below $FFFFFFFF  main RAM (mem port, sel 1), N from ram_mask
//
//  Memory port contract (same shape as wombat_bus32's beat side):
//    mem_req is level-held until mem_ack (a one-cycle pulse; mem_rdata valid
//    with it).  mem_addr is a longword address; mem_be[3] = byte at +0.
//    sel 0 = boot ROM, 1 = RAM, 2 = 98550A card ROM.  For sel 2, mem_addr
//    is the longword index into the 32 KB card-ROM byte stream (read only).
//
//  The trace port pulses ev_stb for every bus error, stub-device access,
//  system-register access and LED write, so the sim can log the probe order.
//  8-bit devices sit on the odd bytes (D7:0 of each 16-bit word, so lanes 2
//  and 0 of a longword beat).  A beat is served one odd lane at a time
//  through the io8_* strobe, so a longword or MOVEP access to them behaves
//  like the 030's dynamic bus sizing would have; even lanes read 0xFF.
//
//  16-bit devices (Catseye, Nereid) are served one word half at a time the
//  same way through io16_*.
//
//  ce must be 1 for now (the decoder is not ce-gated).
//============================================================================

module hp425_top
#(
	// debug: 1 = log F1 events when the CPU reaches the Domain/OS SR10.4
	// kernel addresses listed at kw_addr (the mouse / scheduler chain)
	parameter DEBUG_KWATCH = 0
)
(
	input             clk,
	input             reset,
	input             ce,

	input      [11:0] ram_mask,       // see rtl/cpu/hp_ap040.v: 12'hFF8 = 8 MB
	input       [7:0] model_id,       // $5F400E: 4 = 433t, 5 = 425t
	input             service_sw,     // FRODO service switch (1 = on)

	// config EEPROM image load / dump (2 KB)
	input             ee_ld_we,
	input      [10:0] ee_ld_addr,
	input       [7:0] ee_ld_data,
	output      [7:0] ee_ld_q,
	output            ee_dirty,

	// FRODO UARTs (0 = Domain keyboard, 1 = Domain console)
	output      [3:0] apci_txd,
	input       [3:0] apci_rxd,
	output      [3:0] apci_tx_stb,
	output     [31:0] apci_tx_byte,

	// ROM/RAM port
	output reg        mem_req,
	output reg  [1:0] mem_sel,        // 0 boot ROM, 1 RAM, 2 card ROM
	output reg        mem_we,
	output reg [31:2] mem_addr,
	output reg  [3:0] mem_be,
	output reg [31:0] mem_wdata,
	input             mem_ack,
	input      [31:0] mem_rdata,

	output reg  [7:0] leds,

	// real-time clock seed (hps_io RTC, MSM6242B layout; bit 64 toggles)
	input      [64:0] rtc_set,
	input             rtc_dom_fix,       // in Domain mode the clock's year reads as rtc_dom_year
	input       [7:0] rtc_dom_year,      // (BCD, two digits)

	// HIL keyboard: one HIL keycode per strobe (bit 0 = release)
	input             hil_key_stb,
	input       [7:0] hil_key_code,
	// HIL mouse: one relative-motion report per strobe
	input             hil_mouse_stb,
	input signed [8:0] hil_mouse_dx,     // right positive
	input signed [8:0] hil_mouse_dy,     // up positive
	input       [2:0] hil_mouse_btn,     // {middle, right, left}
	// Domain keyboard on APCI0 (rtl/apollo_kbd.sv): PS/2 events; its mouse
	// (Domain mice plug into the keyboard) has its own strobe and buttons
	// and shares the HIL mouse's dx / dy.  A report must go to one of the
	// two only: Domain/OS has no HIL driver, and a HIL mouse report it
	// cannot take leaves the 8042's level 1 interrupt up for good.
	input             dkbd_en,
	input             dkbd_mouse_stb,
	input       [2:0] dkbd_mouse_btn,    // {middle, right, left}
	input             dkbd_key_stb,
	input             dkbd_key_pressed,
	input       [8:0] dkbd_key_code,     // {E0, set-2 code}
	output            boot_hp_mode,      // the EEPROM's boot mode is HP (not Domain)

	// SCSI targets: disks on IDs 0 and 1, CD-ROM on ID 2 (MiSTer hps_io
	// block interface, WIDE), packed {CD, disk 1, disk 0}
	input       [3:0] img_mounted,
	input      [63:0] img_size,
	input             img_readonly,
	output    [127:0] sd_lba,
	output     [23:0] sd_blk_cnt,
	output      [3:0] sd_rd,
	output      [3:0] sd_wr,
	input       [3:0] sd_ack,
	input      [12:0] sd_buff_addr,
	input      [15:0] sd_buff_dout,
	input             sd_buff_wr,
	output     [63:0] sd_buff_din,

	// 98644 serial port
	output            uart_txd,
	input             uart_rxd,
	output            uart_rts_n,
	output            uart_dtr_n,
	input             uart_cts_n,
	input             uart_dsr_n,
	input             uart_dcd_n,
	output            uart_tx_stb,        // debug: byte written for transmission
	output      [7:0] uart_tx_byte,

	// 8042 firmware load (2 KB, 1820-4784)
	input             hil_rom_wr,
	input      [10:0] hil_rom_addr,
	input       [7:0] hil_rom_data,

	// 98550A VRAM: 2 banks x 2 MB, longword address {bank, y[9:0], x[10:2]}
	output            vram_req,
	output            vram_we,
	output     [21:2] vram_addr,
	output      [3:0] vram_be,
	output     [31:0] vram_wdata,
	input             vram_ack,
	input      [31:0] vram_rdata,
	output signed [15:0] audio,           // HIL card and Domain keyboard beepers
	output      [7:0] display_enable,
	output            gfx_unsupported,
	input             gfx_packed_bit,     // card ROM header bus 0x1D bit 0 (A1416A): packed bit mode
	// colour of a video pixel value through the Nereid (display enable and
	// plane mask applied; overlay not composited), one clock of latency
	input       [7:0] pix_video,          // scanout: video and overlay bytes of a pixel
	input       [7:0] pix_overlay,
	output     [23:0] pix_rgb,

	// 98643A LAN: the wire (rtl/lan_wire.sv, in the shell)
	input             lan_present,
	input             lan_tx_ready,
	output            lan_tx_we,
	output     [10:0] lan_tx_addr,
	output      [7:0] lan_tx_wdata,
	output            lan_tx_send,
	output     [10:0] lan_tx_len,
	input             lan_rx_avail,
	input      [10:0] lan_rx_len,
	output     [10:0] lan_rx_addr,
	input       [7:0] lan_rx_q,
	output            lan_rx_done,
	output     [47:0] lan_padr,
	output            lan_padr_stb,

	// trace port
	output reg        ev_stb,
	output reg  [2:0] ev_kind,
	output reg [31:0] ev_addr,        // longword address of the beat
	output reg  [3:0] ev_be,
	output reg        ev_write,
	output reg [31:0] ev_data,        // write data, or the read data returned
	output reg  [2:0] ev_fc,
	output reg        ev_walker,

	output            cpu_halted,
	output            cpu_reset_out,  // RESET instruction (active high)

	// debug, for the DDR3 mailbox (rtl/lan_wire.sv)
	output            dbg_ev_stb,     // a tape command finished
	output     [63:0] dbg_ev,
	output     [63:0] dbg_live,       // the tape's state
	output     [63:0] dbg_live2,      // {led, 0, ACK from {tape, targets, SPC}, kind, 0, last device address}
	output     [63:0] dbg_live3,      // the SPC (rtl/scsi/mb87030.sv dbg)
	output     [63:0] dbg_live4       // the CPU: {IR, SR, PC} (ap040_core debug_status[63:0])
);

localparam EV_BERR = 3'd0;
localparam EV_STUB = 3'd1;
localparam EV_SYS  = 3'd2;
localparam EV_LED  = 3'd3;
localparam EV_ROMW = 3'd4;   // write to boot ROM space other than the LEDs
localparam EV_IO8  = 3'd5;   // modelled 8-bit device access (data = result)
localparam EV_IO16 = 3'd6;   // modelled 16-bit device access (data = result)

wire nreset = !reset;

//----------------------------------------------------------------------------
// CPU
//----------------------------------------------------------------------------

wire        walker_req, walker_we;
wire [31:0] walker_addr, walker_wdat;
reg         walker_ack;
reg  [31:0] walker_data;
reg         walker_berr;

reg         cpu_berr;
wire        nresetout;
reg   [2:0] ipl_n;                // active low, from the priority encoder
reg         dma_snoop;
reg  [31:0] dma_snoop_addr;


assign cpu_reset_out = !nresetout;

// The RESET instruction resets the DIO bus (the cards' registers and
// interrupt enables).  An OS reboots by jumping back into the boot ROM
// ($1A4) with its cards still set up, e.g. the 98644's interrupt enabled with
// one pending; the ROM's RESET clears them, or that interrupt storms the ROM
// (seen after an HP-UX reboot: stuck after "HP98626 (RS-232) at 9").
// MAME wires reset_cb only on its DIO16 machines.
//  - the 8042 gets a pin reset that keeps its RAM and host buffer (hil_card
//    rsto).  The boot ROM sends it $31 and executes RESET on every boot, then
//    waits for its power-up report ($8E), which an already configured 8042
//    only sends after a reset (its warm start).
//  - the 98550A's Catseye and Nereid keep their state (the ROM has already
//    set up its console); its interrupt register is reset.
wire dio_reset = reset || !nresetout;

wire        b_req, b_write;
wire [31:2] b_addr;
wire  [3:0] b_be;
wire [31:0] b_wdata;
reg         b_ack;
reg  [31:0] b_rdata;

wire        b_instr;
wire  [2:0] b_fc;

// AP68040 (NeXT_MiSTer tree) with the HP 4xx cacheability/posting windows
// (rtl/cpu/hp_ap040.v, generated by tools/cpu/mk_hp_ap040.py).  The
// post-cache transactions leave as aligned longword beats (b_*), the
// contract the decoder below was written for (wombat_bus32 before).
wire [255:0] cpu_dbg;                   // debug: PC, SR, IR, ... (board readout)
assign dbg_live4 = cpu_dbg[63:0];

hp_ap040 #(
	.AP040_HAS_MMU(1),
	.AP040_HAS_FPU(1),
	.AP040_FPU_REVISION(8'h40),
	.AP040_ENABLE_CACHE(1),
	.AP040_POST_STORES(1),
	.AP040_BUS32(1)
) cpu (
	.clk(clk),
	.nreset(nreset),
	.clkena_in(ce),
	.tick_in(1'b1),

	.cache_allow_all(1'b0),
	.ram_mask(ram_mask),
	.cache_snoop_stb(dma_snoop),
	.cache_snoop_addr(dma_snoop_addr),
	.cache_z2_ena(1'b0),
	.cache_z3_base0(5'd0),
	.cache_z3_ena0(1'b0),
	.cache_z3_base1(4'd0),
	.cache_z3_ena1(1'b0),

	.data_in(16'd0),
	.ipl(ipl_n),
	.ipl_autovector(1'b1),
	.berr(cpu_berr),

	.addr_out(), .data_write(), .nwr(), .nuds(), .nlds(), .busstate(), .longword(),
	.nresetout(nresetout),
	.fc(),
	.nmi_ack_toggle(),
	.cache_maint_req(), .cache_maint_ic(), .cache_maint_dc(),
	.mmu_addr_log(), .mmu_addr_phys(), .mmu_cache_inhibit(),

	.walker_req(walker_req),
	.walker_we(walker_we),
	.walker_addr(walker_addr),
	.walker_wdat(walker_wdat),
	.walker_ack(walker_ack),
	.walker_data(walker_data),
	.walker_berr(walker_berr),

	.cache_req(), .cache_addr(), .cache_data(16'd0), .cache_ack(1'b0),
	.cache_burst(), .cache_burst_len(), .cache_ramaddr(),

	.cacr_out(),
	.vbr_out(),
	.debug_busy(),
	.debug_fault(),
	.debug_halted(cpu_halted),
	.debug_status(cpu_dbg),
	.debug_status2(),
	.debug_exception_valid(),
	.debug_exception(),

	.b32_req(b_req),
	.b32_write(b_write),
	.b32_instr(b_instr),
	.b32_addr(b_addr),
	.b32_be(b_be),
	.b32_wdata(b_wdata),
	.b32_fc(b_fc),
	.b32_ack(b_ack),
	.b32_rdata(b_rdata),
	.b32_busy(),
	.cache_line_valid(1'b0),
	.cache_line_tag(28'd0),
	.cache_line_data(128'd0)
);

// Bus service state; walker requests take precedence over the CPU beat
localparam S_IDLE = 2'd0;
localparam S_MEM  = 2'd1;
localparam S_IO8  = 2'd2;
localparam S_IO16 = 2'd3;

reg  [1:0]  svc;
reg   [1:0] svc_src;              // who the access in service belongs to
reg  [31:2] svc_addr;
reg  [3:0]  svc_be;
reg         svc_write;
reg  [31:0] svc_wdata;
reg  [2:0]  svc_fc;
reg         svc_card_odd;         // card ROM: odd beat takes the low half
reg   [3:0] svc_dev;              // 8-bit device being served
reg   [1:0] io_pend;              // odd lanes still to do: [1] = +1, [0] = +3
reg  [31:0] io_rdata;
reg         walker_armed;
wire        walker_pend = walker_req && walker_armed;
// DMA requests are level-held like the walker's: armed again once dropped
reg         dma_armed;
wire        dma_mreq, dma_mwe;
wire [31:0] dma_maddr;
wire  [7:0] dma_mwdata;
reg         dma_mack, dma_merr;
reg  [31:0] dma_mrdata;
wire        dma_pend = dma_mreq && dma_armed && !walker_pend;

localparam SRC_CPU = 2'd0, SRC_WALK = 2'd1, SRC_DMA = 2'd2;
wire  [1:0] s_src = walker_pend ? SRC_WALK : dma_pend ? SRC_DMA : SRC_CPU;

// the beat (or walker access) about to be accepted
wire [31:2] s_addr  = walker_pend ? walker_addr[31:2] : dma_pend ? dma_maddr[31:2] : b_addr;
wire [31:0] s_la    = {s_addr, 2'b00};
wire        s_write = walker_pend ? walker_we : dma_pend ? dma_mwe : b_write;
wire  [3:0] s_be    = walker_pend ? 4'b1111 : dma_pend ? (4'b1000 >> dma_maddr[1:0]) : b_be;
wire [31:0] s_wdata = walker_pend ? walker_wdat : dma_pend ? {4{dma_mwdata}} : b_wdata;
wire        s_valid = walker_pend || dma_pend || (b_req && !b_ack && !cpu_berr);

//----------------------------------------------------------------------------
// Address decode (on a longword address)
//----------------------------------------------------------------------------
localparam R_BERR = 3'd0;
localparam R_MEM  = 3'd1;   // mem port: ROM/RAM/card ROM
localparam R_SYS  = 3'd2;   // $5F4000 registers
localparam R_STUB = 3'd3;   // idle device stub
localparam R_ROMW = 3'd4;   // write into boot ROM space (LED latch at $1FFFC)
localparam R_IO8  = 3'd5;   // modelled 8-bit odd-byte device (d_dev)
localparam R_IO16 = 3'd6;   // modelled 16-bit device (d_dev)
localparam R_VRAM = 3'd7;   // 98550A frame buffer through the Catseye

localparam DEV_PTM     = 4'd0;
localparam DEV_CATSEYE = 4'd1;   // io16
localparam DEV_NEREID  = 4'd2;   // io16
localparam DEV_CARD    = 4'd3;   // io8: 98550A reset/ID and interrupt register
localparam DEV_HIL     = 4'd4;   // io8: 8042 data / command-status
localparam DEV_HPIB    = 4'd5;   // io8: built-in HP-IB card + TMS9914
localparam DEV_DMA     = 4'd6;   // io16: 98620C DMA
localparam DEV_SCSI    = 4'd7;   // io16: 98265A SCSI card (SPC on the low bytes)
localparam DEV_SERIAL  = 4'd8;   // io16: 98644 serial card (8250 on the low bytes)
localparam DEV_LAN     = 4'd9;   // io16: 98643A LAN card
localparam DEV_EEPROM  = 4'd10;  // io16: config EEPROM (odd bytes)
localparam DEV_FRODO   = 4'd11;  // io16: utility chip (even bytes)
// the A1416A Color VRX sits at DIO-II select code 133 ($1400000, 4 MB)
localparam [9:0] GFX_SC_BASE = 10'h005;


reg  [2:0]  d_region;
reg  [1:0]  d_sel;
reg  [31:2] d_maddr;
reg  [31:0] d_stub;
reg   [3:0] d_dev;

always @(*) begin
	d_region = R_BERR;
	d_sel    = 2'd0;
	d_maddr  = s_addr;
	d_stub   = 32'h0000_0000;          // idle read value of an unmodelled device
	d_dev    = DEV_PTM;
	if (s_la[31:18] == 14'd0) begin            // boot ROM, 256 KB on 4xx
		if (s_write) d_region = R_ROMW;
		else begin d_region = R_MEM; d_sel = 2'd0; end
	end
	else if (&(s_la[31:20] | ~ram_mask)) begin
		d_region = R_MEM; d_sel = 2'd1;
	end
	else if (s_la[31:22] == GFX_SC_BASE && s_la[21])   // A1416A frame buffer, base + $200000
		d_region = R_VRAM;
	else if (s_la[31:4] == 28'h005F400)
		d_region = R_SYS;
	else if (s_la[31:16] == 16'h0040) begin    // config EEPROM controller and array
		d_region = R_IO16; d_dev = DEV_EEPROM;
	end
	else if (s_la[31:8] == 24'h0041C0) begin   // FRODO utility chip
		d_region = R_IO16; d_dev = DEV_FRODO;
	end
	else if (s_la[31:16] == 16'h005B)          // parity/ECC control: writes taken
		d_region = R_STUB;
	else if (s_la[31:4] == 28'h005F800) begin  // MC6840 PTM
		d_region = R_IO8; d_dev = DEV_PTM;
	end
	else if (s_la[31:12] == 20'h00500 && s_la[11:0] < 12'h210) begin   // 98620C DMA
		d_region = R_IO16; d_dev = DEV_DMA;
	end
	else if (s_la[31:6] == 26'h001A400) begin  // 98644 serial, sc 9 ($690000-$69003F)
		d_region = R_IO16; d_dev = DEV_SERIAL;
	end
	else if (s_la[31:16] == 16'h006E && s_la[15:11] == 5'd0) begin   // 98265A, sc 14
		d_region = R_IO16; d_dev = DEV_SCSI;
	end
	else if (s_la[31:16] == 16'h0075 && lan_present) begin             // 98643A, sc 21
		d_region = R_IO16; d_dev = DEV_LAN;
	end
	else if (s_la[31:16] == 16'h0042) begin    // 8042 (mirrored)
		d_region = R_IO8; d_dev = DEV_HIL;
	end
	else if (s_la[31:16] == 16'h0047) begin    // HP-IB (32-byte block, mirrored)
		d_region = R_IO8; d_dev = DEV_HPIB;
	end
	else if (s_la[31:22] == GFX_SC_BASE && s_la[21:16] == 6'd0) begin   // A1416A ROM + registers
		// card ROM bytes at odd addresses; the first longword holds the
		// reset/ID and interrupt registers; Catseye/Nereid registers in
		// $564000-$5648FF and $566000-$5660FF override the ROM
		if (s_la[15:8] >= 8'h40 && s_la[15:8] <= 8'h48) begin
			d_region = R_IO16; d_dev = DEV_CATSEYE;
		end
		else if (s_la[15:8] == 8'h60) begin
			d_region = R_IO16; d_dev = DEV_NEREID;
		end
		else if (s_la[15:2] == 14'd0) begin
			// $560001 ID (= card ROM byte 0, $39) / reset, $560003
			// interrupt register
			d_region = R_IO8; d_dev = DEV_CARD;
		end
		else if (!s_write) begin
			// longword at $560000+4k carries card-ROM bytes 2k (lane 2)
			// and 2k+1 (lane 0): ask the port for the 16-bit pair at byte
			// index 2k, i.e. card-ROM longword k/2, half k[0]
			d_region = R_MEM; d_sel = 2'd2;
			d_maddr  = {16'd0, 1'b0, s_la[15:3]};
		end
		else
			d_region = R_STUB;
	end
	else if (s_la[31:24] == 8'h30) begin
		// ISA (AT bus) window of the 4xx "t" models' option slot, empty
		// here: no bus error, reads float high. Domain/OS reads its
		// token-ring card's ID at $30064000 unguarded on system IDs 4/5.
		d_region = R_STUB; d_stub = 32'hFFFF_FFFF;
	end
end

//----------------------------------------------------------------------------
// 8-bit odd-byte devices
//----------------------------------------------------------------------------
wire        io8_cs    = (svc == S_IO8) && (|io_pend);
wire        io8_we    = svc_write;
wire [31:0] io8_addr  = {svc_addr, io_pend[1] ? 2'd1 : 2'd3};
wire  [7:0] io8_wdata = io_pend[1] ? svc_wdata[23:16] : svc_wdata[7:0];
wire  [7:0] ptm_dout;
wire        ptm_irq;

ptm6840 ptm (
	.clk(clk),
	.reset(reset),
	.cs(io8_cs && svc_dev == DEV_PTM),
	.we(io8_we),
	.rs(io8_addr[3:1]),
	.din(io8_wdata),
	.dout(ptm_dout),
	.irq(ptm_irq),
	.out()
);

// 98550A card registers: $560001 write = card reset, $560003 = interrupt
// register (bit 7 IE, bit 6 pending (read), bits 5:3 level)
reg   [7:0] card_intreg;
reg         card_reset;
wire        gfx_irq;
wire  [7:0] card_dout = io8_addr[1] ? {card_intreg[7], gfx_irq, card_intreg[5:0]} : 8'h39;
always @(posedge clk) begin
	card_reset <= 1'b0;
	if (dio_reset) card_intreg <= 8'h00;
	else if (io8_cs && svc_dev == DEV_CARD && io8_we) begin
		if (io8_addr[1]) card_intreg <= io8_wdata;
		else             card_reset  <= 1'b1;
	end
end

// human interface: 8042 + HIL link + RTC + beeper
wire  [7:0] hil_dout;
wire        hil_irq1, hil_nmi;
wire signed [15:0] hil_audio;

wire        hpib_card_reset;

hil_card hil (
	.clk(clk),
	.reset(reset || hpib_card_reset),
	.rsto(!nresetout),
	.rom_wr(hil_rom_wr),
	.rom_addr(hil_rom_addr),
	.rom_data(hil_rom_data),
	.host_cs(io8_cs && svc_dev == DEV_HIL),
	.host_we(io8_we),
	.host_a0(io8_addr[1]),
	.host_din(io8_wdata),
	.host_dout(hil_dout),
	.rtc_set(rtc_set),
	.rtc_year_fix(rtc_dom_fix && !boot_hp_mode),
	.rtc_year_bcd(rtc_dom_year),
	.audio(hil_audio),
	.kbd_stb(hil_key_stb),
	.kbd_code(hil_key_code),
	.mouse_stb(hil_mouse_stb),
	.mouse_dx(hil_mouse_dx),
	.mouse_dy(hil_mouse_dy),
	.mouse_btn(hil_mouse_btn),
	.irq1(hil_irq1),
	.nmi(hil_nmi),
	.dbg_pc(),
	.dbg_dispatch()
);

wire  [7:0] hpib_dout;
wire        hpib_irq;

hpib hpib (
	.clk(clk),
	.reset(dio_reset),
	.cs(io8_cs && svc_dev == DEV_HPIB),
	.we(io8_we),
	.addr(io8_addr[4:0]),
	.din(io8_wdata),
	.dout(hpib_dout),
	.kbd_nmi(hil_nmi),
	.irq(hpib_irq),
	.card_reset(hpib_card_reset)
);

wire  [7:0] io8_rdata = (svc_dev == DEV_CARD) ? card_dout :
                        (svc_dev == DEV_HIL)  ? hil_dout  :
                        (svc_dev == DEV_HPIB) ? hpib_dout : ptm_dout;

// 16-bit devices: high word half (lanes 3:2) at the beat address, then the
// low half (lanes 1:0) at +2
// A register write to the 98550 waits while its window mover is busy, so
// software that does not poll (HP-UX's ITE) cannot change a move in flight.
wire        cats_busy;
wire        lan_wait;
wire        ee_wait;
wire        io16_wait  = ((svc_dev == DEV_CATSEYE) && svc_write && cats_busy) ||
                         ((svc_dev == DEV_LAN) && lan_wait) ||
                         ((svc_dev == DEV_EEPROM) && ee_wait);
wire        io16_cs    = (svc == S_IO16) && (|io_pend) && !io16_wait;
wire [31:0] io16_addr  = {svc_addr, io_pend[1] ? 2'd0 : 2'd2};
wire  [1:0] io16_be    = io_pend[1] ? svc_be[3:2] : svc_be[1:0];
wire [15:0] io16_wdata = io_pend[1] ? svc_wdata[31:16] : svc_wdata[15:0];
wire [15:0] cats_dout, ner_dout;
wire [15:0] dma_dout;
wire [15:0] scsi_dout, ser_dout, lan_dout;
wire [15:0] ee_dout, frodo_dout;
wire [15:0] io16_rdata = (svc_dev == DEV_EEPROM) ? ee_dout :
                         (svc_dev == DEV_FRODO)  ? frodo_dout :
                         (svc_dev == DEV_NEREID) ? ner_dout :
                         (svc_dev == DEV_LAN)    ? lan_dout :
                         (svc_dev == DEV_DMA)    ? dma_dout :
                         (svc_dev == DEV_SCSI)   ? scsi_dout :
                         (svc_dev == DEV_SERIAL) ? ser_dout : cats_dout;

// config EEPROM ($400000-$40FFFF); array reads take a clock (ee_wait)
eeprom4xx eeprom (
	.clk(clk),
	.reset(reset),
	.reg_sel((svc == S_IO16) && (|io_pend) && svc_dev == DEV_EEPROM),
	.reg_cs(io16_cs && svc_dev == DEV_EEPROM),
	.reg_we(svc_write),
	.reg_off(io16_addr[15:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(ee_dout),
	.reg_wait(ee_wait),
	.ld_we(ee_ld_we),
	.ld_addr(ee_ld_addr),
	.ld_data(ee_ld_data),
	.ld_q(ee_ld_q),
	.dirty(ee_dirty),
	.hp_mode(boot_hp_mode)
);

// FRODO utility chip ($41C000), IPL 5
wire        frodo_irq;
frodo frodo (
	.clk(clk),
	.reset(dio_reset),
	.sys_reset(reset),
	.reg_cs(io16_cs && svc_dev == DEV_FRODO),
	.reg_we(svc_write),
	.reg_off(io16_addr[7:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(frodo_dout),
	.irq(frodo_irq),
	.service_sw(service_sw),
	.txd(apci_txd),
	.rxd({apci_rxd[3:1], apci_rxd[0] & (dkbd_txd | !dkbd_en)}),
	.tx_stb(apci_tx_stb),
	.tx_byte(apci_tx_byte)
);

// Domain keyboard on APCI0.  A keyboard is not reset by the CPU's RESET
// instruction, so it takes the power-on reset only.
wire dkbd_txd, dkbd_beep;
apollo_kbd #(.CLK_HZ(33_000_000)) dkbd (
	.clk(clk),
	.reset(reset || !dkbd_en),
	.rxd(apci_txd[0]),
	.txd(dkbd_txd),
	.key_stb(dkbd_key_stb),
	.key_pressed(dkbd_key_pressed),
	.key_code(dkbd_key_code),
	.mouse_stb(dkbd_mouse_stb),
	.mouse_dx(hil_mouse_dx),
	.mouse_dy(hil_mouse_dy),
	.mouse_btn(dkbd_mouse_btn),
	.beep(dkbd_beep)
);
assign audio = hil_audio + (dkbd_beep ? 16'sd4096 : 16'sd0);

// 98643A LAN (select code 21).  Card RAM reads take a clock (lan_wait).
wire        lan_irq;
hp98643 lan (
	.clk(clk),
	.reset(dio_reset),
	.reg_sel((svc == S_IO16) && (|io_pend) && svc_dev == DEV_LAN),
	.reg_cs(io16_cs && svc_dev == DEV_LAN),
	.reg_we(svc_write),
	.reg_off(io16_addr[15:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(lan_dout),
	.reg_wait(lan_wait),
	.irq(lan_irq),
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
	.padr(lan_padr),
	.padr_stb(lan_padr_stb)
);

// 98644 serial (select code 9)
wire        ser_irq;
hp98644 serial (
	.clk(clk),
	.reset(dio_reset),
	.reg_cs(io16_cs && svc_dev == DEV_SERIAL),
	.reg_we(svc_write),
	.reg_off(io16_addr[5:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(ser_dout),
	.irq(ser_irq),
	.txd(uart_txd),
	.rxd(uart_rxd),
	.rts_n(uart_rts_n),
	.dtr_n(uart_dtr_n),
	.cts_n(uart_cts_n),
	.dsr_n(uart_dsr_n),
	.dcd_n(uart_dcd_n),
	.ri_n(1'b1),
	.tx_stb(uart_tx_stb),
	.tx_byte(uart_tx_byte)
);

// 98620C DMA: a bus master next to the CPU and the table walker
wire  [7:1] dma_irq;
wire  [1:0] dma_dmar;              // the SCSI card is the only requester
wire        dma_dack_rd, dma_dack_wr, dma_dack_ch;
wire  [7:0] dma_dack_wdata;
wire  [7:0] dma_dack_rdata;
wire        scsi_irq;

// debug: the tape's and the SPC's events as one stream (both in the same
// clock: the tape's), and who drives ACK
wire  [2:0] dbg_ack_src;
wire        tape_ev_stb, spc_ev_stb;
wire [63:0] tape_ev, spc_ev;
// APCI0 (the Domain keyboard's UART) joins them: F3 events,
// {F3, kind, 0, register, value, 0, time / 256 clocks}; kind 1 = a register
// write, 2 = a read of register 0 (RBR), 3 = a read of LSR with data ready
// or an error flag up
reg         apci_ev_stb;
reg  [63:0] apci_ev;
reg  [39:0] apci_t;
wire        apci0_acc = io16_cs && svc_dev == DEV_FRODO && io16_be[1] && io16_addr[7:5] == 3'd0;
wire  [2:0] apci0_rs  = io16_addr[4:2];
always @(posedge clk) begin
	apci_t      <= apci_t + 40'd1;
	apci_ev_stb <= 1'b0;
	if (apci0_acc) begin
		if (svc_write) begin
			apci_ev_stb <= 1'b1;
			apci_ev     <= {8'hF3, 4'd1, 1'b0, apci0_rs, io16_wdata[15:8], 8'h00, apci_t[39:8]};
		end
		else if (apci0_rs == 3'd0) begin
			apci_ev_stb <= 1'b1;
			apci_ev     <= {8'hF3, 4'd2, 1'b0, apci0_rs, frodo_dout[15:8], 8'h00, apci_t[39:8]};
		end
		else if (apci0_rs == 3'd5 && frodo_dout[12:8] != 5'd0) begin
			apci_ev_stb <= 1'b1;
			apci_ev     <= {8'hF3, 4'd3, 1'b0, apci0_rs, frodo_dout[15:8], 8'h00, apci_t[39:8]};
		end
	end
end
wire        cats_ev_stb;
wire [63:0] cats_ev;

// Kernel watch (DEBUG_KWATCH): {F1, index, 0, SR, time / 256 clocks} when the
// CPU's fetch pointer first reaches kw_addr[index].  The pointer runs ahead
// of execution, so an address right after a conditional branch or a call
// also matches when the branch is taken: these follow a return or sit a
// few instructions into straight code.  (This trace found the HIL mouse's
// interrupt storm under Domain/OS, 2026-12-01.)
reg         kw_ev_stb;
reg  [63:0] kw_ev;
generate if (DEBUG_KWATCH) begin : kwatch
	localparam KW_N = 10;
	function automatic [31:0] kw_addr(input [3:0] i);
		case (i)
		4'd0:  kw_addr = 32'h7A42C950;   // KBD_$RCV: a mouse packet goes in the ring
		4'd1:  kw_addr = 32'h7A423812;   // DXM_$ADD_CALLBACK: the entry goes on the list
		4'd2:  kw_addr = 32'h7A423776;   // DXM_$ADD_CALLBACK: a duplicate, dropped
		4'd3:  kw_addr = 32'h7A41FEE2;   // PROC1_$PREEMPT: goes ahead
		4'd4:  kw_addr = 32'h7A4130D8;   // PROC1_$DISPATCH
		4'd5:  kw_addr = 32'h7A4239DE;   // DXM helper: woke
		4'd6:  kw_addr = 32'h7A423944;   // DXM helper: calls a callback
		4'd7:  kw_addr = 32'h7A4CAE22;   // TERM_$ENQUEUE_TPAD
		4'd8:  kw_addr = 32'h7A4BD0C0;   // TPAD_$DATA
		default: kw_addr = 32'h7A42131E; // EC_$WAITN: goes to sleep
		endcase
	endfunction
	reg [KW_N-1:0] kw_hit;
	integer ki;
	always @(posedge clk) begin
		kw_ev_stb <= 1'b0;
		for (ki = 0; ki < KW_N; ki = ki + 1) begin
			kw_hit[ki] <= (cpu_dbg[31:0] == kw_addr(ki[3:0]));
			if (cpu_dbg[31:0] == kw_addr(ki[3:0]) && !kw_hit[ki]) begin
				kw_ev_stb <= 1'b1;
				kw_ev     <= {8'hF1, ki[3:0], 4'd0, cpu_dbg[47:32], apci_t[39:8]};
			end
		end
	end
end
else begin : no_kwatch
	always @(posedge clk) begin kw_ev_stb <= 1'b0; kw_ev <= 64'd0; end
end
endgenerate

assign dbg_ev_stb = tape_ev_stb || spc_ev_stb || apci_ev_stb || cats_ev_stb || kw_ev_stb;
assign dbg_ev     = tape_ev_stb ? tape_ev : spc_ev_stb ? spc_ev : apci_ev_stb ? apci_ev :
                    kw_ev_stb ? kw_ev : cats_ev;

hp98265a scsi (
	.clk(clk),
	.reset(dio_reset),
	.reg_cs(io16_cs && svc_dev == DEV_SCSI),
	.reg_we(svc_write),
	.reg_off(io16_addr[10:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(scsi_dout),
	.irq(scsi_irq),
	.dmar(dma_dmar),
	.dack_rd(dma_dack_rd),
	.dack_wr(dma_dack_wr),
	.dack_ch(dma_dack_ch),
	.dack_wdata(dma_dack_wdata),
	.dack_rdata(dma_dack_rdata),
	.img_mounted(img_mounted),
	.img_size(img_size),
	.img_readonly(img_readonly),
	.sd_lba(sd_lba),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_wr(sd_buff_wr),
	.sd_buff_din(sd_buff_din),
	.tape_dbg_ev_stb(tape_ev_stb),
	.tape_dbg_ev(tape_ev),
	.tape_dbg_live(dbg_live),
	.spc_dbg(dbg_live3),
	.ack_src(dbg_ack_src),
	.spc_ev_stb(spc_ev_stb),
	.spc_ev(spc_ev)
);

// the last LED code and device access, from the trace port
reg  [7:0] dbg_led;
reg  [2:0] dbg_kind;
reg [31:0] dbg_addr;
always @(posedge clk) if (ev_stb) begin
	if (ev_kind == EV_LED) dbg_led <= ev_data[7:0];
	else begin dbg_kind <= ev_kind; dbg_addr <= ev_addr; end
end
assign dbg_live2 = {dbg_led, 2'd0, dbg_ack_src, dbg_kind, 16'd0, dbg_addr};

hp98620 dma (
	.clk(clk),
	.reset(dio_reset),
	.reg_cs(io16_cs && svc_dev == DEV_DMA),
	.reg_we(svc_write),
	.reg_word(io16_addr[9:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(dma_dout),
	.dmar(dma_dmar),
	.dack_rd(dma_dack_rd),
	.dack_wr(dma_dack_wr),
	.dack_ch(dma_dack_ch),
	.dack_wdata(dma_dack_wdata),
	.dack_rdata(dma_dack_rdata),
	.mreq(dma_mreq),
	.mwe(dma_mwe),
	.maddr(dma_maddr),
	.mwdata(dma_mwdata),
	.mack(dma_mack),
	.mrdata(dma_mrdata),
	.merr(dma_merr),
	.irq_lvl(dma_irq)
);

// host VRAM accesses
reg         vr_cpu_req;
wire        vr_cpu_ack;
wire [31:0] vr_cpu_rdata;

catseye #(.DEBUG_RING(0)) catseye (       // 1: Catseye operations in the debug ring
	.clk(clk),
	.reset(reset),
	.card_reset(card_reset),
	.reg_cs(io16_cs && svc_dev == DEV_CATSEYE),
	.reg_we(svc_write),
	.reg_word(io16_addr[11:1]),
	.reg_be(io16_be),
	.reg_din(io16_wdata),
	.reg_dout(cats_dout),
	.cpu_req(vr_cpu_req),
	.cpu_we(svc_write),
	.cpu_addr(svc_addr[20:2]),
	.cpu_be(svc_be),
	.cpu_wdata(svc_wdata),
	.cpu_ack(vr_cpu_ack),
	.cpu_rdata(vr_cpu_rdata),
	.vr_req(vram_req),
	.vr_we(vram_we),
	.vr_addr(vram_addr),
	.vr_be(vram_be),
	.vr_wdata(vram_wdata),
	.vr_ack(vram_ack),
	.vr_rdata(vram_rdata),
	.irq(gfx_irq),
	.in_vblank(),
	.display_enable(display_enable),
	.busy(cats_busy),
	.unsupported(gfx_unsupported),
	.packed_bit(gfx_packed_bit),
	.dbg_ev_stb(cats_ev_stb),
	.dbg_ev(cats_ev)
);

nereid nereid (
	.clk(clk),
	.reset(reset || card_reset),
	.cs(io16_cs && svc_dev == DEV_NEREID && io16_be[0]),
	.we(svc_write),
	.reg_word(io16_addr[7:1]),
	.din(io16_wdata[7:0]),
	.dout(ner_dout),
	.pix_video(pix_video & display_enable),
	.pix_overlay(pix_overlay),
	.pix_rgb(pix_rgb)
);

//----------------------------------------------------------------------------
// Interrupts: all autovectored; IPL is the highest pending level
//----------------------------------------------------------------------------
wire        gfx_int = card_intreg[7] && gfx_irq;
wire  [7:1] irq_lvl = {hil_nmi, ptm_irq, ser_irq | lan_irq | frodo_irq, scsi_irq, hpib_irq, 1'b0, hil_irq1} | dma_irq |
                      ((gfx_int ? 7'b0000001 : 7'b0) << (card_intreg[5:3] - 3'd1));
always @(posedge clk)
	if (reset) ipl_n <= 3'd7;
	else ipl_n <= irq_lvl[7] ? 3'd0 : irq_lvl[6] ? 3'd1 : irq_lvl[5] ? 3'd2 :
	         irq_lvl[4] ? 3'd3 : irq_lvl[3] ? 3'd4 : irq_lvl[2] ? 3'd5 :
	         irq_lvl[1] ? 3'd6 : 3'd7;

//----------------------------------------------------------------------------
// Bus service FSM
//----------------------------------------------------------------------------
reg  [31:0] sysreg [0:3];
wire [31:0] sys_rd = (s_la[3:2] == 2'd3) ? {sysreg[3][31:16], model_id, sysreg[3][7:0]} : sysreg[s_la[3:2]];

function [31:0] merge_be;
	input [31:0] old;
	input [31:0] nw;
	input  [3:0] be;
	merge_be = {be[3] ? nw[31:24] : old[31:24], be[2] ? nw[23:16] : old[23:16],
	            be[1] ? nw[15:8]  : old[15:8],  be[0] ? nw[7:0]   : old[7:0]};
endfunction

task automatic complete;
	input  [1:0] src;
	input [31:0] data;
	begin
		case (src)
		SRC_WALK: begin walker_ack <= 1; walker_data <= data; end
		SRC_DMA:  begin dma_mack   <= 1; dma_mrdata  <= data; end
		default:  begin b_ack      <= 1; b_rdata     <= data; end
		endcase
	end
endtask

task automatic event_log;
	input  [2:0] kind;
	input [31:0] data;
	begin
		ev_stb    <= 1;
		ev_kind   <= kind;
		ev_addr   <= s_la;
		ev_be     <= s_be;
		ev_write  <= s_write;
		ev_data   <= data;
		ev_fc     <= s_src == SRC_CPU ? b_fc : s_src == SRC_WALK ? 3'd5 : 3'd7;
		ev_walker <= s_src != SRC_CPU;
	end
endtask

always @(posedge clk) begin
	b_ack       <= 0;
	walker_ack  <= 0;
	walker_berr <= 0;
	cpu_berr    <= 0;
	dma_mack    <= 0;
	dma_merr    <= 0;
	dma_snoop   <= 0;
	ev_stb      <= 0;
	if (!walker_req) walker_armed <= 1;
	if (!dma_mreq)   dma_armed    <= 1;

	if (reset) begin
		svc          <= S_IDLE;
		mem_req      <= 0;
		vr_cpu_req   <= 0;
		walker_armed <= 1;
		dma_armed    <= 1;
		leds         <= 8'h00;
		sysreg[0] <= 0; sysreg[1] <= 0; sysreg[2] <= 0; sysreg[3] <= 0;
	end
	else case (svc)
	S_IDLE: if (s_valid) begin
		svc_src <= s_src;
		if (walker_pend) walker_armed <= 0;
		if (dma_pend)    dma_armed    <= 0;
		// a DMA write lands behind the CPU's back: drop any cached copy
		if (dma_pend && dma_mwe) begin dma_snoop <= 1; dma_snoop_addr <= dma_maddr; end
		case (d_region)
		R_MEM: begin
			mem_req     <= 1;
			mem_sel     <= d_sel;
			mem_we      <= s_write;
			mem_addr    <= d_maddr;
			mem_be      <= s_be;
			mem_wdata   <= s_wdata;
			svc_card_odd <= s_la[2];
			svc         <= S_MEM;
		end
		R_SYS: begin
			// $5F400E is the read-only MMU/model ID (model_id: 4 = 433t,
			// 5 = 425t); the rest is read/write, as in MAME
			if (s_write) sysreg[s_la[3:2]] <= merge_be(sysreg[s_la[3:2]], s_wdata,
			                                           (s_la[3:2] == 2'd3) ? (s_be & 4'b1101) : s_be);
			complete(s_src, sys_rd);
			event_log(EV_SYS, s_write ? s_wdata : sys_rd);
		end
		R_IO8: begin
			svc_dev   <= d_dev;
			svc_addr  <= s_addr;
			svc_be    <= s_be;
			svc_write <= s_write;
			svc_wdata <= s_wdata;
			svc_fc    <= s_src == SRC_CPU ? b_fc : s_src == SRC_WALK ? 3'd5 : 3'd7;
			io_pend   <= {s_be[2], s_be[0]};
			io_rdata  <= 32'hFFFF_FFFF;
			svc       <= S_IO8;
		end
		R_IO16: begin
			svc_dev   <= d_dev;
			svc_addr  <= s_addr;
			svc_be    <= s_be;
			svc_write <= s_write;
			svc_wdata <= s_wdata;
			svc_fc    <= s_src == SRC_CPU ? b_fc : s_src == SRC_WALK ? 3'd5 : 3'd7;
			io_pend   <= {|s_be[3:2], |s_be[1:0]};
			io_rdata  <= 32'hFFFF_FFFF;
			svc       <= S_IO16;
		end
		R_VRAM: begin
			svc_addr   <= s_addr;
			svc_be     <= s_be;
			svc_write  <= s_write;
			svc_wdata  <= s_wdata;
			vr_cpu_req <= 1;
			svc        <= S_MEM;
			mem_sel    <= 2'd3;      // marks a VRAM access in S_MEM
		end
		R_STUB: begin
			complete(s_src, d_stub);
			event_log(EV_STUB, s_write ? s_wdata : d_stub);
		end
		R_ROMW: begin
			// LEDs take the odd byte of either half of $1FFFC
			if (s_la[16:2] == 15'h7FFF && (s_be[0] || s_be[2])) begin
				leds <= s_be[0] ? s_wdata[7:0] : s_wdata[23:16];
				event_log(EV_LED, s_wdata);
			end
			else
				event_log(EV_ROMW, s_wdata);
			complete(s_src, 32'hFFFF_FFFF);
		end
		default: begin
			case (s_src)
			SRC_WALK: walker_berr <= 1;
			SRC_DMA:  dma_merr    <= 1;
			default:  cpu_berr    <= 1;
			endcase
			event_log(EV_BERR, 32'hFFFF_FFFF);
		end
		endcase
	end
	S_MEM: if (mem_sel == 2'd3) begin
		if (vr_cpu_ack) begin
			vr_cpu_req <= 0;
			svc        <= S_IDLE;
			complete(svc_src, vr_cpu_rdata);
		end
	end
	else if (mem_ack) begin
		mem_req <= 0;
		svc     <= S_IDLE;
		if (mem_sel == 2'd2)
			// card ROM: mem_rdata[31:16] = bytes 2k, 2k+1 for the even
			// longword half; [15:0] for the odd.  Present them on the odd
			// lanes, even lanes float high.
			complete(svc_src, svc_card_odd ? {8'hFF, mem_rdata[15:8], 8'hFF, mem_rdata[7:0]}
			                                 : {8'hFF, mem_rdata[31:24], 8'hFF, mem_rdata[23:16]});
		else
			complete(svc_src, mem_rdata);
	end
	S_IO8: begin
		if (io_pend[1]) begin
			io_rdata[23:16] <= io8_rdata;
			io_pend[1]      <= 1'b0;
		end
		else if (io_pend[0]) begin
			io_rdata[7:0]   <= io8_rdata;
			io_pend[0]      <= 1'b0;
		end
		else begin
			complete(svc_src, io_rdata);
			ev_stb    <= 1;
			ev_kind   <= EV_IO8;
			ev_addr   <= {svc_addr, 2'b00};
			ev_be     <= svc_be;
			ev_write  <= svc_write;
			ev_data   <= svc_write ? svc_wdata : io_rdata;
			ev_fc     <= svc_fc;
			ev_walker <= svc_src != SRC_CPU;
			svc       <= S_IDLE;
		end
	end
	S_IO16: begin
		if (io16_wait) ;                  // 98550 register write: mover busy
		else if (io_pend[1]) begin
			io_rdata[31:16] <= io16_rdata;
			io_pend[1]      <= 1'b0;
		end
		else if (io_pend[0]) begin
			io_rdata[15:0]  <= io16_rdata;
			io_pend[0]      <= 1'b0;
		end
		else begin
			complete(svc_src, io_rdata);
			ev_stb    <= 1;
			ev_kind   <= EV_IO16;
			ev_addr   <= {svc_addr, 2'b00};
			ev_be     <= svc_be;
			ev_write  <= svc_write;
			ev_data   <= svc_write ? svc_wdata : io_rdata;
			ev_fc     <= svc_fc;
			ev_walker <= svc_src != SRC_CPU;
			svc       <= S_IDLE;
		end
	end
	default: svc <= S_IDLE;
	endcase
end

endmodule
