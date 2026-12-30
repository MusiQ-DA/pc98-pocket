//
// PC-98 Chipset (grown out of the MiSTer PCXT base)
// Ported by @spark2k06
//
// Based on chipset written by @kitune-san
//
module CHIPSET #(
        parameter clk_rate = 28'd50000000,
        // The CPU core is z86 with its 80286 protected mode (PM286): port
        // 0x42 bit 1 then reports a 286-class CPU (PERIPHERALS).
        parameter bit CPU_286 = 0)
        (
        input   logic           clock,
        input   logic           cpu_ce_posedge,
        input   logic           cpu_ce_negedge,
        input   logic   [1:0]   clk_select,
        input   logic           reset,
        input   logic           sdram_reset,
        // CPU
        input   logic   [19:0]  cpu_address,
        input   logic   [7:0]   cpu_data_bus,
        // The 16-bit memory path: pc98_cpu_bus_bridge asks for a
        // word, RAM.sv turns it into one two-word SDRAM burst instead of two
        // bus cycles, and the odd lane travels on its own pair of wires rather
        // than widening the chipset's eight-bit bus. Only the addresses
        // pc98_sdram_map.svh selects can take one -- see that file.
        input   logic           cpu_word_access,
        // Prefetch burst (Pocket): while the CPU bridge runs a prefetch fill
        // this is the burst's word count, held like cpu_word_access. The
        // beat stream returns on pf_beat_* -- one pulse per SDRAM word the
        // burst brings back.
        input   logic   [4:0]   cpu_pf_len,
        output  logic           pf_beat_v,
        output  logic   [7:0]   pf_beat_dat,
        input   logic   [7:0]   cpu_data_bus_hi,
        output  logic   [7:0]   data_bus_hi,
        // The softcore's byte-wide guest-VRAM service channel, into the
        // GVRAM sequencer: the firmware GDC engine's vr_read8/vr_write8.
        // One level req/ack pair; accel_status tells the firmware whether
        // a charger (GRCG/EGC) is armed so it knows its writes go through
        // the charger on this side.
        input   logic           st_req,
        input   logic           st_we,
        input   logic           st_raw,
        input   logic   [19:0]  st_addr,
        input   logic   [7:0]   st_wdata,
        output  logic           st_done,
        output  logic   [7:0]   st_rdata,
        output  logic   [7:0]   accel_status,
        // Sixteen-colour mode, out to core_top for pc98_cpu_bus_bridge: it and
        // RAM.sv must agree on whether E0000-E7FFF is memory.
        output  logic           pc98_analog,
        input   logic   [2:0]   processor_status,
        input   logic           processor_lock_n,
        // A DMA or loader hold request is waiting: pc98_cpu_bus_bridge lets its
        // posted queue run dry so processor_lock_n can rise.
        output  logic           bus_hold_req,
        output  logic           processor_transmit_or_receive_n,
        output  logic           processor_ready,
        output  logic           interrupt_to_cpu,
        // PC-98 video
        input   logic           clk_pc98_dot,
        output  logic   [1:0]   gdc_draw_req,
        output  logic   [1:0]   gdc_draw_busy,
        output  logic  [15:0]   gdc_draw_ops,
        output  logic [511:0]  gdc_draw_snaps,
        input   logic   [1:0]   gdc_srv_done_levels,
        // Probe plumbing for the drawing server: {slave, master} watchdog
        // pulses, and the sticky 0000:054D-bit6 (EGC flag) write witness.
        output  logic   [1:0]   gdc_draw_to,
        output  logic           dbg_egc_flag,
        output  logic   [7:0]   dbg_sysport,
        // JTAG screen probe + TVRAM dump: cell index in; dbg_word is the
        // memsw-aware {attr,char_hi,char_lo}, dbg_q the echo+raw {cell,
        // attr,char_hi,char_lo} through the guest read pipeline.
        input   logic   [11:0]  tvram_dbg_cell,
        output  logic   [23:0]  tvram_dbg_word,
        output  logic   [31:0]  tvram_dbg_q,
        output  logic           de_o,
        output  logic   [5:0]   VID_R,
        output  logic   [5:0]   VID_G,
        output  logic   [5:0]   VID_B,
        output  logic           VID_HSYNC,
        output  logic           VID_VSYNC,
        output  logic           VID_HBlank,
        output  logic           VID_VBlank,
        // mode1 bit 4: the graphics layer's mabiki flag -- odd rasterlines
        // are never drawn while it is set (np21w makegrph.c).
        output  logic           mabiki,
        // In lockstep with VID_R/G/B: the dot belongs to the text plane, which
        // the "Skip" presentation must leave alone.
        output  logic           VID_TXT,
        // I/O Ports
        output  logic   [19:0]  address,
        input   logic   [19:0]  address_ext,
        output  logic           address_direction,
        output  logic   [7:0]   data_bus,
        input   logic   [7:0]   data_bus_ext,
        output  logic           data_bus_direction,
        output  logic           address_latch_enable,
        input   logic           io_channel_ready,
        input   logic   [7:0]   interrupt_request,
        output  logic           io_read_n,
        input   logic           io_read_n_ext,
        output  logic           io_read_n_direction,
        output  logic           io_write_n,
        input   logic           io_write_n_ext,
        output  logic           io_write_n_direction,
        output  logic           memory_read_n,
        input   logic           memory_read_n_ext,
        output  logic           memory_read_n_direction,
        output  logic           memory_write_n,
        input   logic           memory_write_n_ext,
        output  logic           memory_write_n_direction,
        input   logic           ext_access_request,
        input   logic   [3:0]   dma_request,
        output  logic   [3:0]   dma_acknowledge_n,
        output  logic           address_enable_n,
        output  logic           terminal_count_n,
        // JTAG probe (PC98_JTAG): arbiter hold/DRQ view and RAM.sv's FSM
        // state, out to core_top's probe. Unconsumed they synthesise away.
        output  logic   [15:0]  dbg_chipset,
        output  logic   [7:0]   dbg_chipset2,
        // RAM.sv's DMA-fill loss witness -- drop count + first collision.
        output  logic   [31:0]  dbg_chipset3,
        output  logic   [31:0]  dbg_chipset4,
        // Bus_Arbiter's channel-2 burst witness -- the first four writes of
        // the latest burst as {addr[19:0], data[7:0]}.
        output  logic   [127:0] dbg_chipset5,
        // Write watchpoint armed from the probe (slot 0x8a): the last
        // three memory writes to that guest address.
        // (RETIRED: the ring itself is gone from Bus_Arbiter -- the port
        // went with it.)
        // RAM.sv's universal uncovered-write witness: a strobe that fell
        // while neither accepted, parked nor twin-matched is a true loss
        // the slot-full counters cannot see.
        output  logic   [31:0]  dbg_chipset8,
        output  logic   [31:0]  dbg_chipset9,
        // RAM.sv's accept-side record: the last three writes the FSM
        // committed to serve ({parked?, word, addr[19:0], data}).
        output  logic   [103:0] dbg_chipset11,
        // Watch-address seen/accept counts plus the last accepted record --
        // {8'h00, wseen[7:0], wacc[7:0], rec[31:0]}, see RAM.sv.
        output  logic   [55:0]  dbg_chipset12,
        // The GVRAM sequencer's own view: where the plane walk (or the
        // service channel) is parked -- see pc98_gvram_seq's dbg port.
        output  logic   [7:0]   dbg_gvram,
        output  logic   [33:0]  dbg_scsi,
        // Peripherals
        output  logic   [2:0]   timer_counter_out,
        output  logic           speaker_out,
        input   logic   [7:0]   kb_byte,
        input   logic           kb_valid,
        output  logic           kb_ready,
        // PC-9801-86 OPNA, stereo, straight from Peripherals to the mixer.
        output  logic signed [15:0] opna_snd_l,
        output  logic signed [15:0] opna_snd_r,
        // FONT.ROM load: while font_bank_flag is set, RAM.sv redirects guest
        // addresses above the machine's megabyte, so the loader can write the
        // font where the guest cannot reach it.
        input   logic           font_bank_flag,
        // ITF shadow: while set, RAM.sv banks F8000-FFFFF to the copy at
        // 1F8000. core_top drives it -- the loader for the ITF write, the
        // guest's port 0x043D afterwards.
        input   logic           bios_shadow_flag,
        input   logic           font_wr_clk,
        input   logic           font_wr_en,
        input   logic   [11:0]  font_wr_addr,
        input   logic   [15:0]  font_wr_data,
        // SDRAM
        input   logic           enable_sdram,
        output  logic           initilized_sdram,
        input   logic           sdram_clock,    // 50MHz
        output  logic   [12:0]  sdram_address,
        output  logic           sdram_cke,
        output  logic           sdram_cs,
        output  logic           sdram_ras,
        output  logic           sdram_cas,
        output  logic           sdram_we,
        output  logic   [1:0]   sdram_ba,
        input   logic   [15:0]  sdram_dq_in,
        output  logic   [15:0]  sdram_dq_out,
        output  logic           sdram_dq_io,
        output  logic           sdram_ldqm,
        output  logic           sdram_udqm,
        // EMS bank registers (pc98_ems98, np21w io/emsio.c): emsio.maxmem,
        // the extended-memory size in MB -- core_top's EXT_MB with the OSD's
        // Ext Memory on, 0 with it None.
        input   logic   [3:0]   ems_maxmem,
        // BIOS
        input  logic    [1:0]   bios_protect_flag,
        // FDD
        input   logic   [15:0]  mgmt_address,
        input   logic           mgmt_read,
        output  logic   [15:0]  mgmt_readdata,
        input   logic           mgmt_write,
        input   logic   [15:0]  mgmt_writedata,
        input   logic   [1:0]   floppy_wp,
        // OSD FDD Turbo: floppy.v relaxes its authentic seek and per-sector
        // pacing while set. The settings file and this module share a clock
        // domain, so the bit arrives on a plain wire.
        input   logic           fdd_turbo,
        // Machine configuration bytes, composed in the softcore: DIP switch 2
        // for port 0x31 and the Settings-owned memory-switch cells.
        input   logic   [7:0]   cfg_dipsw2,
        input   logic   [7:0]   cfg_a3fea,
        input   logic   [7:0]   cfg_a3fee,
        input   logic   [7:0]   cfg_a3ff2,
        input   logic   [47:0]  rtc_time,
        output  logic   [1:0]   fdd_present,
        output  logic   [1:0]   fdd_request,
        // fdd_request masked by the requesting drive's media -- the access
        // lamp's view; the softcore still gets the raw bits.
        output  logic           fdd_media_req,
        output  logic           scsi_request,
        // JTAG probe: the floppy engine's transfer state and live command.
        output  wire    [63:0]  dbg_fdc,
        output  wire    [63:0]  dbg_fdc_cmd,
        // JTAG probe: the floppy engine's execution-phase view (floppy.v's
        // dbg2 + the TC latch) -- frozen with the wedge tap at core_top
        // (probe slot 0xA9).
        output  wire    [31:0]  dbg_fdc2,
        // JTAG probe: the slave GDC's display registers.
        output  wire    [63:0]  dbg_gdc_s,
        // JTAG probe: slave GDC partitions one to three.
        output  wire    [63:0]  dbg_gdc_s2,
        output  wire    [63:0]  dbg_gdc_s3,
        // JTAG probe: the graphics display fetch's underrun telemetry.
        output  wire    [63:0]  dbg_gvdisp,
        // JTAG probe: the graphics display's black-band / PRAM-timing witness.
        output  wire    [95:0]  dbg_gvband,
        // JTAG probe: the CRT interrupt (IRQ2) path -- PIC regs, arm, counters.
        output  wire    [63:0]  dbg_crt,
        // JTAG probe (PC98_JTAG): the WEDGE TAP -- a frozen snapshot of
        // every state the memory path can park in, latched at core_top the
        // moment the machine stops retiring instructions. These are the
        // plain live views; core_top registers and freezes them.
        //   dbg_w_arb [15:0]  -- Bus_Arbiter: dce phase, hold chain, DMA state
        //   dbg_w_rdy  [7:0]  -- READY: the ready chain's registers
        //   dbg_w_seq [15:0]  -- pc98_gvram_seq: walk flags + nonidle age
        //   dbg_w_ram [23:0]  -- RAM.sv: park FIFO, FSM state, wait counts,
        //                        nonidle age
        //   dbg_w_sdram[39:0] -- sdram_shim/mp: port-A ages, per-port reqs,
        //                        controller state, grant
        output  wire    [15:0]  dbg_w_arb,
        output  wire    [7:0]   dbg_w_rdy,
        output  wire    [15:0]  dbg_w_seq,
        output  wire    [23:0]  dbg_w_ram,
        output  wire    [39:0]  dbg_w_sdram,
        // JTAG probe (PC98_JTAG): the uPD71071's request-side registers
        // (mask/request/pins/lock + FDC ch2/3 mode/autoinit) -- see
        // upd71071's dbg_mask. Frozen with the wedge tap (slot 0xA8);
        // decides between "the mask ate the DRQ" and "the request never
        // latched" in the run#976 freeze shape.
        output  wire    [31:0]  dbg_w_dma,
        // JTAG probe (PC98_JTAG): the wedge escape hatch -- one clk pulse
        // drops RAM.sv's parked-write queue and forces its FSM to IDLE (see
        // RAM.sv's unstick port). The greset probe slot cannot do this:
        // RAM.sv lives in the sdram_reset domain.
        input   logic           ram_unstick,
        // RAM wait mode
        input   logic           wait_count_clk_en,
        input   logic   [1:0]   ram_read_wait_cycle,
        input   logic   [1:0]   ram_write_wait_cycle,
        // The faithful CPU speeds also carry np21w's MEMWAIT_VRAM: the GDC's
        // display refresh shares the VRAM bus, so a guest access to a
        // graphics plane costs extra CPU cycles while the beam is out.
        input   logic           vram_wait_en,
        // Others
        output  logic           pause_core,
        // PC-98 keyboard injection, passed to PERIPHERALS' 8251 model.
        input   logic           pc98_key_stb,
        input   logic   [7:0]   pc98_key_byte,
        // Bus mouse: the shared pc98_mouse_src stream out of core_top.
        input   logic signed [15:0] mouse_dx,
        input   logic signed [15:0] mouse_dy,
        input   logic               mouse_ev,
        input   logic   [1:0]       mouse_btn,
        // -86 board joystick port byte, active low (np21w joymng.h order).
        input   logic   [7:0]       opna_joy,
        // ROM-load (Pocket): expose the RAM access-complete pulse so core_top's
        // BIOS loader can pace on the real SDRAM write instead of a fixed delay.
        output  logic           ram_rw_complete,
        // Posted-write drain witness (Pocket): the guest's own write
        // strobe is durably held in u_RAM (captured, or impossible to
        // command). pc98_cpu_bus_bridge's drain waits on this rather than on
        // any ready level -- the ready chain can dip and rise for
        // accesses that are not the drain's, which is exactly the
        // ambiguity that used to release a queued write before capture.
        output  logic           sdram_wr_taken,
        // Read-side completion witness, the mirror of sdram_wr_taken:
        // the sequencer's cpu_ready -- a level that can only rise for
        // the guest's OWN access (a plain read completes strobe-matched
        // inside u_RAM; an expanded walk answers at S_DONE; svc legs
        // are masked off it). pc98_cpu_bus_bridge latches it inside each
        // read byte's command phase so the processor_ready pipeline --
        // which still carries residue from legs and DMA drains -- can
        // pace the accept but never invent one.
        output  logic           sdram_rd_ready,
        // The graphics sequencer would take a GVRAM word write whole now
        // (pc98_gvram_seq gv_word_ok) -- pc98_cpu_bus_bridge drains a queued
        // GVRAM word as one pair while it is high.
        output  logic           gv_word_ok,
        // pc98_fdd_ramimg's SDRAM carve-out port, straight through to u_RAM's port E.
        input   logic           ramimg_req,
        input   logic           ramimg_we,
        input   logic   [23:0]  ramimg_addr,
        input   logic   [3:0]   ramimg_len,
        input   logic   [15:0]  ramimg_wdata,
        output  logic           ramimg_ack,
        output  logic           ramimg_rvalid,
        output  logic   [15:0]  ramimg_rdata,
        output  logic           ramimg_done,
        // CPU cache port (sdram port F) and the port-A write-commit snoop.
        input   logic           cachef_req,
        input   logic           cachef_we,
        input   logic   [23:0]  cachef_addr,
        input   logic   [3:0]   cachef_len,
        input   logic   [15:0]  cachef_wdata0,
        input   logic   [15:0]  cachef_wdata1,
        output  logic           cachef_ack,
        output  logic           cachef_rvalid,
        output  logic   [15:0]  cachef_rdata,
        output  logic           cachef_done,
        // np21w's graphics-VRAM wait for an access starting now, for the
        // CPU to price (z86_cache, paced settings): {analog, wait}.
        output  logic    [4:0]  vram_wait_now,
        // Hardware bisect (core_top JTAG slot 0x09 [27], [28]; 0 in
        // release): the GRCG RMW line buffer off; RAM.sv's per-leg VRAM
        // waits back as integ-1034 charged them (with the CPU-side pricing
        // off too, slot bit 24, that is the old VRAM timing).
        input   logic           dx_rmwbuf_off,
        input   logic           dx_vramwait,
        // slot 0x09 [30:29]: gvram_seq run-time A/B (no prefetch / write-back now)
        input   logic    [1:0]  dx_seq,
        output  logic    [4:0]  cachef_wcnt,
        output  logic           ram_wr_snoop_v,
        output  logic   [23:0]  ram_wr_snoop_addr,
        output  logic   [3:0]   ram_wr_snoop_len,
        // RAM.sv's gv_a_quiet, for z86_cache: an EMS window store has
        // committed once port A is quiet again.
        output  logic           ram_a_quiet

    );

	 logic   [19:0]  latch_address;
	 
    logic           dma_ready;
    logic           dma_wait_n;
    logic           interrupt_acknowledge_n;
    logic           dma_chip_select_n;
    logic           dma_page_chip_select_n;
    logic           memory_access_ready;
    logic           ram_address_select_n;
    logic   [7:0]   internal_data_bus;
    logic   [7:0]   internal_data_bus_ext;
    logic   [7:0]   internal_data_bus_chipset;
    logic   [7:0]   internal_data_bus_ram;
    wire    [7:0]   scsi_rom_hi;
    wire    [7:0]   tvram_q_hi;
    logic           data_bus_out_from_chipset;
    logic           internal_data_bus_direction;
    logic           no_command_state;

    // DMA channel 0 has no requester on this machine: on a PC-98 it is the
    // SASI/SCSI board's channel (np21w io/dmac.c: DREQ only from an attached
    // DMADEV), and our SCSI board is PIO. The PC/XT core this grew from
    // pulsed it off PIT counter 1 for DRAM refresh -- here counter 1 is the
    // beeper, so every speaker edge ran a stray ch0 cycle at whatever
    // address the BIOS left in the channel, landing on guest memory.
    wire            DRQ0 = 1'b0;

    // EMS (pc98_ems98): ports 08E1h-08E9h bank four 16 KB windows at
    // C0000-CFFFF onto the 286's own extended memory (SDRAM 0x800000 up,
    // the same words z86_cache maps linear 100000h onto).
    logic   [39:0]  ems_map;
    logic   [7:0]   ems_status;
    logic           fdd_dma_req;
    logic           fdd_dma_2hd;
    wire            cg_ready;


    // tandy_snd_rdy was ANDed in here and, on a PC-98 build, was 1'b1 by
    // io_channel_ready used to AND in a third term whose producer is gone;
    // an undriven net synthesised to GND, processor_ready never asserted, and
    // the CPU hung on its first cycle (LIVE pinned at FFFF0, no fetches). The
    // expression keeps the two terms that remain.
    READY u_READY 
    (
        .clock                              (clock),
        .cpu_ce_posedge                     (cpu_ce_posedge),
        .cpu_ce_negedge                     (cpu_ce_negedge),
        .reset                              (reset),
        .processor_ready                    (processor_ready),
        .dma_ready                          (dma_ready),
        .dma_wait_n                         (dma_wait_n),
        .io_channel_ready                   (io_channel_ready & memory_access_ready & cg_ready),
        .io_read_n                          (io_read_n),
        .io_write_n                         (io_write_n),
        .memory_read_n                      (memory_read_n),
        .dma0_acknowledge_n                 (dma_acknowledge_n[0]),
        .address_enable_n                   (address_enable_n),
        .dbg                                (dbg_w_rdy)
    );

    BUS_ARBITER u_BUS_ARBITER 
    (
        .clock                              (clock),
        .cpu_ce_posedge                     (cpu_ce_posedge),
        .cpu_ce_negedge                     (cpu_ce_negedge),
        .reset                              (reset),
        .cpu_address                        (cpu_address),
        .cpu_data_bus                       (cpu_data_bus),
        .processor_status                   (processor_status),
        .processor_lock_n                   (processor_lock_n),
        .bus_hold_req                       (bus_hold_req),
        .processor_transmit_or_receive_n    (processor_transmit_or_receive_n),
        .dma_ready                          (dma_ready),
        .dma_wait_n                         (dma_wait_n),
        .interrupt_acknowledge_n            (interrupt_acknowledge_n),
        .dma_chip_select_n                  (dma_chip_select_n),
        .dma_page_chip_select_n             (dma_page_chip_select_n),
        .address                            (address),
        .address_ext                        (address_ext),
        .address_direction                  (address_direction),
        .data_bus_ext                       (internal_data_bus_ext),
        .internal_data_bus                  (internal_data_bus),
        .data_bus_direction                 (internal_data_bus_direction),
        .address_latch_enable               (address_latch_enable),
        .io_read_n                          (io_read_n),
        .io_read_n_ext                      (io_read_n_ext),
        .io_read_n_direction                (io_read_n_direction),
        .io_write_n                         (io_write_n),
        .io_write_n_ext                     (io_write_n_ext),
        .io_write_n_direction               (io_write_n_direction),
        .memory_read_n                      (memory_read_n),
        .memory_read_n_ext                  (memory_read_n_ext),
        .memory_read_n_direction            (memory_read_n_direction),
        .memory_write_n                     (memory_write_n),
        .memory_write_n_ext                 (memory_write_n_ext),
        .memory_write_n_direction           (memory_write_n_direction),
        .no_command_state                   (no_command_state),
        .ext_access_request                 (ext_access_request),
        .dbg                                (arb_dbg),
        .dbg_dma                            (dbg_chipset5),
        .watch_addr                         (20'hFFFFF),
        .dbg_dma3                           (),
        // DRQ is active-low on the PC-98 bus (the data book names the pins
        // DRQ3O..DRQ0O) and the BIOS programs the 71071's DREQ sense bit
        // (0x11 bit6) to match. The sources here are active-high "request
        // present" logic, so they are inverted onto the pin: a pin at zero
        // is a request, and a tied-off dma_request[] input idles high.
        // The floppy asks only on its own interface's channel (np21w io/fdc.c).
        .dma_request                        (~{(fdd_dma_req & ~fdd_dma_2hd) | dma_request[3], fdd_dma_req & fdd_dma_2hd, dma_request[1], DRQ0}),
        .dma_acknowledge_n                  (dma_acknowledge_n),
        .address_enable_n                   (address_enable_n),
        .terminal_count_n                   (terminal_count_n),
        .dbg_w                              (dbg_w_arb),
        .dbg_w2                             (dbg_w_dma)
    );


    // Video-side glyph reads, RAM.sv's port B out to PERIPHERALS.
    wire        font_rd_req, font_rd_ack, font_rd_valid, font_rd_done;
    wire [23:0] font_rd_addr;
    wire  [3:0] font_rd_len;
    wire [15:0] font_rd_data;
    wire        cg_rd_req, cg_rd_ack, cg_rd_valid, cg_rd_done;
    wire [23:0] cg_rd_addr;
    wire  [3:0] cg_rd_len;
    wire [15:0] cg_rd_data;
    wire        gv_rd_req, gv_rd_ack, gv_rd_valid, gv_rd_done;
    wire [23:0] gv_rd_addr;
    wire  [3:0] gv_rd_len;
    wire [15:0] gv_rd_data;

    PERIPHERALS #(.clk_rate(clk_rate), .CPU_286(CPU_286)) u_PERIPHERALS 
    (
        .font_rd_req                        (font_rd_req),
        .font_rd_addr                       (font_rd_addr),
        .font_rd_len                        (font_rd_len),
        .font_rd_ack                        (font_rd_ack),
        .font_rd_valid                      (font_rd_valid),
        .font_rd_data                       (font_rd_data),
        .font_rd_done                       (font_rd_done),
        .cg_rd_req                          (cg_rd_req),
        .cg_rd_addr                         (cg_rd_addr),
        .cg_rd_len                          (cg_rd_len),
        .cg_rd_ack                          (cg_rd_ack),
        .cg_rd_valid                        (cg_rd_valid),
        .cg_rd_data                         (cg_rd_data),
        .cg_rd_done                         (cg_rd_done),
        .gv_rd_req                          (gv_rd_req),
        .gv_rd_addr                         (gv_rd_addr),
        .gv_rd_len                          (gv_rd_len),
        .gv_rd_ack                          (gv_rd_ack),
        .gv_rd_valid                        (gv_rd_valid),
        .gv_rd_data                         (gv_rd_data),
        .gv_rd_done                         (gv_rd_done),
        .font_wr_clk                        (font_wr_clk),
        .font_wr_en                         (font_wr_en),
        .font_wr_addr                       (font_wr_addr),
        .font_wr_data                       (font_wr_data),
        .clock                              (clock),
        .pc98_analog                        (pc98_analog),
        .grcg_active                        (grcg_active),
        .grcg_rmw                           (grcg_rmw),
        .grcg_mask                          (grcg_mask),
        .grcg_tile                          (grcg_tile),
        .gvram_disp_page                    (gvram_disp_page_w),
        .gvram_access_page                  (gvram_access_page_w),
        .egc_active                         (egc_active_w),
        .egc_wr                             (egc_wr_w),
        .egc_rg                             (egc_rg_w),
        .egc_d                              (egc_d_w),
        .cpu_ce_negedge                     (cpu_ce_negedge),
        .clk_select                         (clk_select),
        .reset                              (reset),
        .interrupt_to_cpu                   (interrupt_to_cpu),
        .interrupt_acknowledge_n            (interrupt_acknowledge_n),
        .dma_chip_select_n                  (dma_chip_select_n),
        .dma_page_chip_select_n             (dma_page_chip_select_n),
        .clk_pc98_dot                       (clk_pc98_dot),
        .de_o                               (de_o),
        .gdc_draw_req                       (gdc_draw_req),
        .gdc_draw_busy                      (gdc_draw_busy),
        .gdc_draw_ops                       (gdc_draw_ops),
        .gdc_draw_to                        (gdc_draw_to),
        .dbg_egc_flag                       (dbg_egc_flag),
        .dbg_sysport                        (dbg_sysport),
        .tvram_dbg_cell                     (tvram_dbg_cell),
        .tvram_dbg_word                     (tvram_dbg_word),
        .tvram_dbg_q                        (tvram_dbg_q),
        .gdc_draw_snaps                     (gdc_draw_snaps),
        .gdc_srv_done_levels                (gdc_srv_done_levels),
        .VID_R                              (VID_R),
        .VID_G                              (VID_G),
        .VID_B                              (VID_B),
        .VID_HSYNC                          (VID_HSYNC),
        .VID_VSYNC                          (VID_VSYNC),
        .VID_HBlank                         (VID_HBlank),
        .VID_VBlank                         (VID_VBlank),
        .mabiki                             (mabiki),
        .VID_TXT                            (VID_TXT),
        .address                            (address),
	    .latch_address                      (latch_address),
        .internal_data_bus                  (internal_data_bus),
        .data_bus_out                       (internal_data_bus_chipset),
        .data_bus_out_from_chipset          (data_bus_out_from_chipset),
        .scsi_rom_hi                        (scsi_rom_hi),
        .tvram_q_hi                         (tvram_q_hi),
        .cpu_data_bus_hi                    (cpu_data_bus_hi),
        .cpu_word                           (cpu_word_access & ~address_enable_n),
        .interrupt_request                  (interrupt_request),
        .io_read_n                          (io_read_n),
        .io_write_n                         (io_write_n),
        .memory_read_n                      (memory_read_n),
        .memory_write_n                     (memory_write_n),
        .address_enable_n                   (address_enable_n),
        .timer_counter_out                  (timer_counter_out),
        .speaker_out                        (speaker_out),
        .kb_byte                            (kb_byte),
        .kb_valid                           (kb_valid),
        .kb_ready                           (kb_ready),
        .opna_snd_l                         (opna_snd_l),
        .opna_snd_r                         (opna_snd_r),
        .mgmt_address                       (mgmt_address),
        .mgmt_read                          (mgmt_read),
        .mgmt_readdata                      (mgmt_readdata),
        .mgmt_write                         (mgmt_write),
        .mgmt_writedata                     (mgmt_writedata),
        .floppy_wp                          (floppy_wp),
        .fdd_turbo                          (fdd_turbo),
        .cfg_dipsw2                         (cfg_dipsw2),
        .cfg_a3fea                          (cfg_a3fea),
        .cfg_a3fee                          (cfg_a3fee),
        .cfg_a3ff2                          (cfg_a3ff2),
        .rtc_time                           (rtc_time),
        .fdd_present                        (fdd_present),
        .fdd_request                        (fdd_request),
        .fdd_media_req                      (fdd_media_req),
        .scsi_request                       (scsi_request),
        .dbg_scsi                           (dbg_scsi),
        .fdd_dma_req                        (fdd_dma_req),
        .fdd_dma_2hd                        (fdd_dma_2hd),
        .cg_ready                           (cg_ready),
        .dbg_fdc                            (dbg_fdc),
        .dbg_fdc_cmd                        (dbg_fdc_cmd),
        .dbg_fdc2                           (dbg_fdc2),
        .dbg_gdc_s                          (dbg_gdc_s),
        .dbg_gdc_s2                         (dbg_gdc_s2),
        .dbg_gdc_s3                         (dbg_gdc_s3),
        .dbg_gvdisp                         (dbg_gvdisp),
        .dbg_gvband                         (dbg_gvband),
        .dbg_crt                            (dbg_crt),
        // The BIOS runs 2HD (0x90 window) transfers on channel 2 and 2DD
        // (0xC8 window) on channel 3 -- the arbiter pairs ack[2] with page
        // register 1 (port 0x23) and ack[3] with page register 2 (0x25),
        // which is exactly what the two setup paths program.
        .fdd_dma_ack                        (~dma_acknowledge_n[2] | ~dma_acknowledge_n[3]),
        .terminal_count                     (terminal_count_n),
        .pause_core                         (pause_core)
        ,.pc98_key_stb                      (pc98_key_stb)
        ,.pc98_key_byte                     (pc98_key_byte)
        ,.mouse_dx                          (mouse_dx)
        ,.mouse_dy                          (mouse_dy)
        ,.mouse_ev                          (mouse_ev)
        ,.mouse_btn                         (mouse_btn)
        ,.opna_joy                          (opna_joy)
    );

    // ---- the GRCG's plane expansion, ahead of RAM.sv -------------------
    //
    // pc98_gvram_seq turns one guest access to a graphics window into one per
    // unmasked plane -- two per plane in RMW mode -- and holds the guest off
    // until the last one lands. RAM.sv is not changed: the sequencer drives
    // its one-byte interface repeatedly, which is what the module was shaped
    // to do rather than surgery on the path that boots the machine.
    //
    // TRANSPARENT WITH THE GRCG OFF, which is how it comes out of reset: the
    // request goes straight through and cpu_ready is RAM.sv's own
    // memory_access_ready, unchanged. That is the property that makes this
    // safe to insert before anything uses it.
    wire        grcg_active, grcg_rmw;
    wire [3:0]  grcg_mask;
    wire [7:0]  grcg_tile [0:3];

    // The graphics pages and the EGC, PERIPHERALS to the sequencer.
    wire        gvram_disp_page_w, gvram_access_page_w;
    wire        egc_active_w, egc_wr_w;
    wire [3:0]  egc_rg_w;
    wire [7:0]  egc_d_w;
    wire        gvram_mem_page1;

    wire [19:0] ram_addr_w;
    wire [7:0]  ram_wdata_w;
    wire        ram_word_w;
    wire [4:0]  ram_pf_len_w;
    wire        ram_rd_w, ram_wr_w;
    wire [7:0]  ram_dout_w;
    wire [7:0]  ram_dout_hi_w;
    wire [7:0]  seq_rdata_hi_w;
    wire        ram_complete_w, ram_ready_w;
    // COMPLETE_RAM_RW belonging to the seq's held strobe specifically --
    // parked-write drains pulse access_complete too, and a leg that waits
    // on the bare pulse can eat one of those and read pre-write data.
    wire        ram_own_w;
    // u_RAM's write_taken: the write on the memory pins is durably held.
    // The sequencer's cpu_wr_taken qualifies it as the guest's own
    // strobe before it reaches the bridge's drain engine.
    wire        ram_wt_w;
    wire        gvram_sel = ~ram_address_select_n;

    // EGC=0: the raster engine is dropped -- this machine is a GRCG-only
    // PC-9801 (the uPD7220 class). The freed LABs pay for OPNA's ADPCM-A
    // block coming back (USE_ADPCM=1 in Peripherals); the 1848-ALM device
    // cannot carry both. EGC-targeted software finds no engine: the mode2
    // bits latch but decode nowhere, every graphics access is GRCG/plain.
    // GRCG uses the sequencer's plane pipeline below.
    //
    // The guest's WORD cycles go through the sequencer too: an expanded
    // access runs the plane walk twice, once per byte lane, and RAM sees
    // mem_word rises for the GRCG word batch (one word-wide walk per
    // plane); hi bytes ride mem_wdata_hi, plain pass-through mirrors
    // cpu_wdata_hi, so the RAM port's hi lane can be driven by the
    // sequencer alone.
    wire [7:0] ram_wdata_hi_w;
    // directly -- the burst's odd byte only matters when the sequencer
    // passes the word flag through, which is exactly when mem_word is set.
    // RAM.sv's burst beats; the sequencer's own line-buffer bursts are
    // kept off the bridge's prefetch window (pf_beat_seq).
    logic ram_pf_beat_v, seq_pf_beat;
    // the sequencer's write-back port (RAM.sv port G)
    logic gvwb_req, gvwb_ack, gvwb_done, gvwb_we, gvwb_rvalid, gv_a_quiet;
    logic [15:0] gvwb_rdata;
    logic [23:0] gvwb_addr;
    logic [15:0] gvwb_wdata;
    // Port G's write lanes (the interleave's byte-lane writes).
    logic [1:0]  gvwb_wmask;
    logic [3:0]  gvwb_len;
    assign pf_beat_v = ram_pf_beat_v & ~seq_pf_beat;
    pc98_gvram_seq #(.EGC(1'b0), .RMWBUF(1'b1), .PWPOST(1'b1), .WBACK(1'b1), .RB_PF(1'b1)) u_gvram_seq (
        // GV_IL stage 2 (pc98_sdram_map.svh): the RMW line
        // buffer is back, filling and writing back through port G with
        // the interleaved layout (two 16-word bursts per line, byte-lane
        // DQM on write-back). The stage-1 force-off is lifted; slot 0x09
        // [27] once again disables the buffer on request.
        .rmwbuf_off(dx_rmwbuf_off),
        .dx_seq(dx_seq),
        .disp_page(gvram_disp_page_w),
        .clk(sdram_clock), .reset(sdram_reset),
        .cpu_gvram(gvram_sel),
        .cpu_rd(~memory_read_n), .cpu_wr(~memory_write_n),
        // cpu_word_access belongs to the CPU's own bus cycle and stays
        // stale through a DMA grant (the bridge is frozen mid-cycle when
        // hold_acknowledge lands).  address_enable_n is high for the whole
        // DMA-owned window, so qualify the flag: a DMA byte write must
        // never become a 2-word burst -- at column 511 sdram_mp's cur_col
        // wraps to column 0 of the same bank and beat 2 clobbers the
        // block's first word (the fill buffer's byte0).
        .cpu_word(cpu_word_access & ~address_enable_n),
        // Same stale-flag qualification as cpu_word: the bridge holds the
        // fill's count through a DMA grant, and a DMA byte must never
        // inherit it.
        .cpu_pf_len(cpu_pf_len & {5{~address_enable_n}}),
        .cpu_addr(latch_address), .cpu_wdata(internal_data_bus),
        .cpu_wdata_hi(cpu_data_bus_hi),
        .mem_wdata_hi(ram_wdata_hi_w),
        .cpu_rdata(internal_data_bus_ram), .cpu_rdata_hi(seq_rdata_hi_w),
        .cpu_ready(memory_access_ready),
        .grcg_active(grcg_active), .grcg_rmw(grcg_rmw),
        .grcg_mask(grcg_mask), .grcg_tile(grcg_tile),
        .analog_mode(pc98_analog),
        .access_page(gvram_access_page_w), .mem_page1(gvram_mem_page1),
        .egc_active(egc_active_w), .egc_wr(egc_wr_w),
        .egc_rg(egc_rg_w), .egc_d(egc_d_w),
        .svc_req(st_req), .svc_we(st_we), .svc_raw(st_raw),
        .svc_addr(st_addr),
        .svc_wdata(st_wdata), .svc_done(st_done), .svc_rdata(st_rdata),
        .dbg(dbg_gvram),
        .dbg2(dbg_w_seq),
        .mem_addr(ram_addr_w), .mem_wdata(ram_wdata_w),
        .mem_word(ram_word_w), .mem_pf_len(ram_pf_len_w),
        .mem_rd(ram_rd_w), .mem_wr(ram_wr_w),
        .mem_rdata(ram_dout_w), .mem_rdata_hi(ram_dout_hi_w),
        .mem_done(ram_complete_w),
        .mem_own(ram_own_w),
        .mem_ready(ram_ready_w),
        .mem_wr_taken(ram_wt_w),
        .pf_beat_v(ram_pf_beat_v), .pf_beat_dat(pf_beat_dat),
        .pf_beat_seq(seq_pf_beat),
        .gvwb_req(gvwb_req), .gvwb_addr(gvwb_addr), .gvwb_wdata(gvwb_wdata),
        .gvwb_wmask(gvwb_wmask), .gvwb_len(gvwb_len),
        .gv_word_ok(gv_word_ok),
        .gvwb_ack(gvwb_ack), .gvwb_done(gvwb_done), .gvwb_wcnt(cachef_wcnt),
        .gvwb_we(gvwb_we), .gvwb_rvalid(gvwb_rvalid), .gvwb_rdata(gvwb_rdata),
        .gv_a_quiet(gv_a_quiet),
        .cpu_wr_taken(sdram_wr_taken),
        .cpu_rd_own(sdram_rd_ready)
    );

    // What the firmware asks about the charger state before its writes:
    // bit0 GRCG armed, bit1 RMW mode, bit2 EGC armed, bit3 access page.
    // The EGC is not fitted (pc98_gvram_seq .EGC(1'b0)): mode2's EGC bits
    // still latch for read-back, but nothing downstream may act on them --
    // the firmware's pset path, the VRAM pricing and the RMW split all see
    // a GRCG-only machine, which is what the sequencer actually runs.
    wire egc_live = 1'b0;
    wire _unused_egc = &{1'b0, egc_active_w};
    assign accel_status = {4'b0000, gvram_access_page_w, egc_live,
                           grcg_rmw, grcg_active};

    // The ROM loader's per-access done pulse still comes from RAM.sv itself:
    // it writes E8000-FFFFF, which is never a graphics window, so it takes the
    // sequencer's pass-through and sees the memory's own completion.
    //
    // Use memory_access_ready, not access_complete: for a write it fires once
    // the operands are durably captured (posted-write early release) -- the
    // drain is then guaranteed, so a sequential-only writer may retire the
    // strobe at capture. Bare access_complete waits for the full drain AND
    // pulses for parked drains, so it is both slower and wrong: eaten foreign
    // pulses truncated strobes (per-bit BIOS+0x55 merges at F8000-FFFFF on
    // run#823's SDRAM), while the own-qualified drain wait made the loader
    // fall behind the APF stream and drop tail words outright.
    assign ram_rw_complete = ram_ready_w;

    // np21w MEMWAIT_VRAM/GRCG (pccore.c's wait[] defaults {1,1,6,1,8,1}):
    // while the beam is out a graphics-plane access costs six extra CPU
    // cycles, and eight when the GRCG/EGC path owns the window; in vertical
    // blank the contention goes away and every region costs one. Only the
    // faithful clocks ask for it -- vram_wait_en -- and the decode runs on
    // the guest's address, before the sequencer's plane remap. An RMW-class
    // guest write runs through the sequencer as a read+write pair, so it
    // takes half the charge on each leg and still pays eight in total.
    wire accel_hit = grcg_active | egc_live;
    // The wait is now charged by the CPU, once per guest access and
    // overlapped with the access itself (z86_cache's pdebt, which also
    // decodes the window): counting it in RAM.sv's COMPLETE state ADDED it
    // to a bus pair that already took ~7 clocks, and charged it once per
    // sequencer leg -- plain VRAM came out ~1.45x np21w and a GRCG TDW word
    // ~1.85x. An RMW-class write is one guest access and pays one wait, as
    // np21w's memvram.c charges it. RAM.sv's VRAM wait inputs now see zero.
    // A GRCG/EGC access gets no CPU-side debt: the sequencer's plane walk
    // already runs longer than np21w's MEMWAIT_GRCG price (TDW word 1.12x,
    // RMW 1.75x the reference in scripts/sim_cycle_table.sh), and a debt
    // on top only stacks: with 8 charged the TDW word measured 1.32x. Plain
    // graphics-VRAM accesses are faster than the walk and take np21w's 6
    // (1 in vblank).
    // GRCG RMW is the exception now: the walk is posted and its line
    // buffer writes back in bursts (pc98_gvram_seq PWPOST/WBACK), so at
    // 8 MHz it came in under np21w's price (0.87x). It takes 3 (1 in
    // vblank), not np21w's MEMWAIT_GRCG 8: the CPU-side debt partly stacks
    // on the bridge turnaround. With z86's per-iteration REP STOS charge
    // (execute rep_x) the cycle table measured (rep stosw 256 RMW, ratio
    // at 8/10 MHz) 0..2 -> 0.91/1.06, 3 -> 0.95/1.06, 4 -> 1.02/1.13;
    // 3 is the largest that leaves 10 and 12 MHz untouched. With the
    // line buffer's next-line prefetch (RB_PF) the walk got ~15% faster
    // and the wait is 5: 8/10/12 MHz 0.89/0.99/1.12 (3 -> 0.80/0.90/1.18,
    // 7 -> 1.01/1.09/1.21; 12 MHz is port-G bound, ~40 clocks a word at
    // every speed, and a little CPU-side debt eases the contention). TDW
    // writes are posted too and take 4. After the RMW-line-buffer bug
    // fixes the posted-write queue and the bridge's backpressure stalls
    // absorb the CPU-side debt almost entirely: sweeping the waits left
    // the rep-loop cpu counts bit-identical at 10/12 MHz (RMW 5->0,
    // plain VRAM 6->0) and unchanged at 8 MHz in the cycle-table script
    // path (the sweeps that showed 8 MHz TDW moving were run from another
    // cwd and are a sim artifact), so those ratios are engine-bound --
    // RMW 1.25/1.41, TDW 1.26/1.41, plain VRAM 1.33/1.43 of the np21w
    // reference -- and no CPU-side wait can pull them into the 0.95-1.05
    // band. The nominal np21w-derived values stay. The EGC is not posted
    // and stays at 0.
    // gvram-il-speed: GVRAM writes now post in pc98_cpu_bus_bridge, a plain or
    // TDW word drains as ONE pair (RAM.sv's three-beat interleaved word,
    // the sequencer's port-G tile burst), so plain VRAM and TDW are CPU-
    // priced again and the wait is what sets them: plain 6 -> 1.00 at
    // 8/10/12 MHz; TDW takes 7, np21w's MEMWAIT_GRCG 8/1 averaged over the
    // frame as the cycle table's reference does (4 measured 0.71, 7 1.00,
    // 8 1.10 at 8/10 MHz). RMW still drains as byte pairs (the sequencer's
    // word batch is not trusted on the line buffer) and stays at 5:
    // 0.99/1.05/1.17 -- 12 MHz is the bridge's byte-pair rate, and a
    // larger wait only moves 8/10 MHz (8 -> 1.10/1.10/1.17).
    wire grcg_rmw_only = grcg_active & grcg_rmw & ~egc_live;
    wire grcg_tdw_only = grcg_active & ~grcg_rmw & ~egc_live;
    assign vram_wait_now = {pc98_analog,
                            grcg_rmw_only ? (VID_VBlank ? 4'd1 : 4'd5)
                          : grcg_tdw_only ? (VID_VBlank ? 4'd1 : 4'd7)
                          : accel_hit     ? 4'd0
                          : VID_VBlank    ? 4'd1 : 4'd6};
    wire vram_hit = (address[19:16] == 4'hA && address[15])   // A8000-AFFFF
                  | (address[19:16] == 4'hB)                  // B0000-BFFFF
                  | (pc98_analog & (address[19:15] == 5'b11100)); // E0000-E7FFF
    wire rmw_guest_wr = accel_hit & ~memory_write_n & (grcg_rmw | egc_live);
    wire [3:0] vram_old_wait = !dx_vramwait || !vram_wait_en || !vram_hit ? 4'd0
                             : VID_VBlank                   ? 4'd1
                             : rmw_guest_wr                 ? 4'd4
                             : accel_hit                    ? 4'd8
                             :                                4'd6;

    // The strobes and address reach RAM.sv through a register in the graphics
    // sequencer; the bank selects have to arrive with them. A clock early, the
    // tail of a loader write showed up as a second write in the other bank.
    logic bios_shadow_q, font_bank_q;
    always_ff @(posedge sdram_clock) begin
        bios_shadow_q <= bios_shadow_flag;
        font_bank_q   <= font_bank_flag;
    end

    RAM u_RAM 
    (
        .gvram_page1_flag                   (gvram_mem_page1),
        .bios_shadow_flag                   (bios_shadow_q),
        .font_bank_flag                     (font_bank_q),
        .font_rd_req                        (font_rd_req),
        .font_rd_addr                       (font_rd_addr),
        .font_rd_len                        (font_rd_len),
        .font_rd_ack                        (font_rd_ack),
        .font_rd_valid                      (font_rd_valid),
        .font_rd_data                       (font_rd_data),
        .font_rd_done                       (font_rd_done),
        .cg_rd_req                          (cg_rd_req),
        .cg_rd_addr                         (cg_rd_addr),
        .cg_rd_len                          (cg_rd_len),
        .cg_rd_ack                          (cg_rd_ack),
        .cg_rd_valid                        (cg_rd_valid),
        .cg_rd_data                         (cg_rd_data),
        .cg_rd_done                         (cg_rd_done),
        .gv_rd_req                          (gv_rd_req),
        .gv_rd_addr                         (gv_rd_addr),
        .gv_rd_len                          (gv_rd_len),
        .gv_rd_ack                          (gv_rd_ack),
        .gv_rd_valid                        (gv_rd_valid),
        .gv_rd_data                         (gv_rd_data),
        .gv_rd_done                         (gv_rd_done),
        .ramimg_req                         (ramimg_req),
        .ramimg_we                          (ramimg_we),
        .ramimg_addr                        (ramimg_addr),
        .ramimg_len                         (ramimg_len),
        .ramimg_wdata                       (ramimg_wdata),
        .ramimg_ack                         (ramimg_ack),
        .ramimg_rvalid                      (ramimg_rvalid),
        .ramimg_rdata                       (ramimg_rdata),
        .ramimg_done                        (ramimg_done),
        .cachef_req                         (cachef_req),
        .cachef_we                          (cachef_we),
        .cachef_addr                        (cachef_addr),
        .cachef_len                         (cachef_len),
        .cachef_wdata0                      (cachef_wdata0),
        .cachef_wdata1                      (cachef_wdata1),
        .cachef_ack                         (cachef_ack),
        .cachef_rvalid                      (cachef_rvalid),
        .cachef_rdata                       (cachef_rdata),
        .cachef_done                        (cachef_done),
        .cachef_wcnt                        (cachef_wcnt),
        .gvwb_req                           (gvwb_req),
        .gvwb_addr                          (gvwb_addr),
        .gvwb_wdata                         (gvwb_wdata),
        .gvwb_wmask                         (gvwb_wmask),
        .gvwb_len                           (gvwb_len),
        .gvwb_ack                           (gvwb_ack),
        .gvwb_done                          (gvwb_done),
        .gvwb_we                            (gvwb_we),
        .gvwb_rvalid                        (gvwb_rvalid),
        .gvwb_rdata                         (gvwb_rdata),
        .gv_a_quiet                         (gv_a_quiet),
        .ram_wr_snoop_v                     (ram_wr_snoop_v),
        .ram_wr_snoop_addr                  (ram_wr_snoop_addr),
        .ram_wr_snoop_len                   (ram_wr_snoop_len),
        .clock                              (sdram_clock),
        .reset                              (sdram_reset),
        .enable_sdram                       (enable_sdram),
        .initilized_sdram                   (initilized_sdram),
        .address                            (ram_addr_w),
        .internal_data_bus                  (ram_wdata_w),
        .data_bus_out                       (ram_dout_w),
        .analog_mode                        (pc98_analog),
        .word_access                        (ram_word_w),
        .internal_data_bus_hi               (ram_wdata_hi_w),
        .data_bus_out_hi                    (ram_dout_hi_w),
        .memory_read_n                      (~ram_rd_w),
        .memory_write_n                     (~ram_wr_w),
        .prefetch_len                       (ram_pf_len_w),
        .pf_beat_v                          (ram_pf_beat_v),
        .pf_beat_dat                        (pf_beat_dat),
        .no_command_state                   (no_command_state),
        .memory_access_ready                (ram_ready_w),
        .access_complete                    (ram_complete_w),
        .access_own                         (ram_own_w),
        .ram_address_select_n               (ram_address_select_n),
        .write_taken                        (ram_wt_w),
        .sdram_address                      (sdram_address),
        .sdram_cke                          (sdram_cke),
        .sdram_cs                           (sdram_cs),
        .sdram_ras                          (sdram_ras),
        .sdram_cas                          (sdram_cas),
        .sdram_we                           (sdram_we),
        .sdram_ba                           (sdram_ba),
        .sdram_dq_in                        (sdram_dq_in),
        .sdram_dq_out                       (sdram_dq_out),
        .sdram_dq_io                        (sdram_dq_io),
        .sdram_ldqm                         (sdram_ldqm),
        .sdram_udqm                         (sdram_udqm),
        .ems_map                            (ems_map),
        .bios_protect_flag                  (bios_protect_flag),
        .wait_count_clk_en                  (wait_count_clk_en),
        .ram_read_wait_cycle                (ram_read_wait_cycle),
        .ram_write_wait_cycle               (ram_write_wait_cycle),
        .vram_rd_wait_cycle                 (vram_old_wait),
        .vram_wr_wait_cycle                 (vram_old_wait),
        .unstick                            (ram_unstick),
        // AEN straight from Bus_Arbiter: high while the uPD71071 owns the
        // bus. RAM.sv's layer-1 ready dip must never fire under a DMA-held
        // strobe (the dma_ready pulse is one-shot) -- see RAM.sv's dma_hold
        // port comment.
        .dma_hold                           (address_enable_n),
        .dbg_w_ram                          (dbg_w_ram),
        .dbg_w_sdram                        (dbg_w_sdram),
        .dbg                                (ram_dbg),
        .dbg2                               (dbg_chipset3),
        .dbg3                               (dbg_chipset4),
        .dbg4                               (dbg_chipset8),
        .dbg5                               (dbg_chipset9),
        .dbg6                               (dbg_chipset11),
        .dbg7                               (dbg_chipset12)
    );

    // JTAG probe bundle: {arbiter hold/DRQ, RAM FSM state} plus the wait
    // chain -- proc_ready is the term the CPU actually waits on.
    wire [7:0] arb_dbg, ram_dbg;
    assign  dbg_chipset  = {arb_dbg, ram_dbg};
    assign  dbg_chipset2 = {processor_ready, memory_access_ready, dma_ready,
                            dma_acknowledge_n[3:0], no_command_state};

    // The EMS register half. Its port decode sits on the live bus (the
    // PERIPHERALS convention); the window state is consumed inside RAM.sv's
    // address latch, same clock.
    pc98_ems98 u_ems (
        .clock                              (clock),
        .reset                              (reset),
        .address                            (address[15:0]),
        .internal_data_bus                  (internal_data_bus),
        .io_write_n                         (io_write_n),
        .address_enable_n                   (address_enable_n),
        .maxmem                             (ems_maxmem),
        .map                                (ems_map),
        .status                             (ems_status)
    );

    assign  data_bus = internal_data_bus;
    assign  ram_a_quiet = gv_a_quiet;



    // The odd lane inside the option ROM. Reads here must answer on
    // both lanes the way SDRAM does: the high lane always carries the
    // byte at addr|1, which covers word fetches (aligned pair) and byte
    // reads at odd addresses (BHE selects this lane) such as the
    // signature's 55h at offset 9. Undecoded space reports 0 here, so
    // without the injection the ROM's odd bytes never reach the CPU.
    wire xrom_read = (~memory_read_n) && (address[19:8] == 12'hD00);
    // The SCSI option ROM at D2000 has the same problem -- its AA55 signature
    // halves sit one byte apart on different lanes -- so Peripherals brings
    // the odd byte up on its own read port, and this mux puts it on the high
    // lane whenever the window is being read. Without it the scan's signature
    // word never reaches the CPU.
    wire scsi_rom_hi_read = (~memory_read_n) && (address[19:12] == 8'hD2);
    // The text-VRAM window (A0000-A3FFF) owns its odd lane the same way:
    // word reads take their high half from the cell's char_hi byte and odd
    // byte reads (BHE) take that same byte -- Peripherals' tvram_q_hi is
    // the registered answer for both. Without this entry the high lane
    // fell through to the GVRAM sequencer, so the BIOS's VRAM verify read
    // back a stale byte and halted on "TEXT VIDEO RAM ERROR".
    wire tvram_hi_read = (~memory_read_n) && ~address_enable_n
                       && (address[19:14] == 6'b101000);
    assign data_bus_hi = xrom_read         ? xrom_q_hi
                       : scsi_rom_hi_read  ? scsi_rom_hi
                       : tvram_hi_read     ? tvram_q_hi
                       :                     seq_rdata_hi_w;

    // fpga/xrom.asm (nasm -f bin). The NEC option-ROM format: AA55h at
    // offset 9, POST entries at 0x0C/0x0F/0x12/0x15, and the disk-BIOS
    // extension entry at 0x18 which the BIOS tail-jumps to through the
    // 0x4B0 devtype table.
    localparam logic [7:0] XROM_BYTES [0:227] = '{
            8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h55, 8'hAA, 8'h90,
            8'hE9, 8'h85, 8'h00, 8'hE9, 8'h82, 8'h00, 8'hE9, 8'h7F, 8'h00, 8'hEB, 8'h7D, 8'h90,
            8'h56, 8'h57, 8'h8B, 8'h76, 8'h00, 8'h8A, 8'h46, 8'h01, 8'h24, 8'h0F, 8'h3C, 8'h04,
            8'h74, 8'h38, 8'hFF, 8'h36, 8'hFA, 8'h05, 8'hFF, 8'h36, 8'hF8, 8'h05, 8'hC7, 8'h06,
            8'hF8, 8'h05, 8'hBC, 8'h00, 8'h8C, 8'hC8, 8'hA3, 8'hFA, 8'h05, 8'h89, 8'hF0, 8'h24,
            8'h0F, 8'h0C, 8'h90, 8'h8B, 8'h5E, 8'h02, 8'h8B, 8'h4E, 8'h04, 8'h8B, 8'h56, 8'h06,
            8'h8E, 8'h46, 8'h0A, 8'h8B, 8'h7E, 8'h08, 8'h87, 8'hFD, 8'hCD, 8'h1B, 8'h87, 8'hFD,
            8'h8F, 8'h06, 8'hF8, 8'h05, 8'h8F, 8'h06, 8'hFA, 8'h05, 8'hEB, 8'h1A, 8'h89, 8'hF0,
            8'h30, 8'hE4, 8'hA8, 8'h80, 8'h74, 8'h03, 8'h80, 8'hCC, 8'h01, 8'h89, 8'hF1, 8'h81,
            8'hE1, 8'h40, 8'h8F, 8'h81, 8'hF9, 8'h00, 8'h84, 8'h75, 8'h03, 8'h80, 8'hCC, 8'h0C,
            8'h88, 8'h66, 8'h01, 8'h80, 8'h66, 8'h16, 8'hFE, 8'h80, 8'hFC, 8'h20, 8'h72, 8'h04,
            8'h80, 8'h4E, 8'h16, 8'h01, 8'h5F, 8'h5E, 8'h58, 8'h5B, 8'h59, 8'h5A, 8'h5D, 8'h07,
            8'h5F, 8'h5E, 8'h1F, 8'hCF, 8'h50, 8'h1E, 8'h31, 8'hC0, 8'h8E, 8'hD8, 8'hC6, 8'h06,
            8'hD0, 8'h04, 8'hFF, 8'h80, 8'h0E, 8'hAE, 8'h05, 8'h03, 8'h8C, 8'hC8, 8'h88, 8'hE0,
            8'hA2, 8'hB3, 8'h04, 8'hA2, 8'hBB, 8'h04, 8'hC7, 8'h06, 8'hF8, 8'h05, 8'hBC, 8'h00,
            8'h8C, 8'hC8, 8'hA3, 8'hFA, 8'h05, 8'h1F, 8'h58, 8'hCB, 8'hC4, 8'h00, 8'hC4, 8'h00,
            8'hC4, 8'h00, 8'hC4, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h1A, 8'h07, 8'h1A, 8'h1B,
            8'h1A, 8'h0E, 8'h1A, 8'h36, 8'h0F, 8'h0E, 8'h0F, 8'h2A, 8'h12, 8'h1B, 8'h12, 8'h54,
            8'h08, 8'h1B, 8'h08, 8'h3A, 8'h08, 8'h35, 8'h08, 8'h74, 8'h00, 8'h00, 8'h00, 8'h00 };

    // The two-lane read as a combinational 228-entry lookup was a several-
    // hundred-ALM cone at ~99% fit -- the same pattern pc98_scsi_rom uses
    // (registered M10K, dual read) recovers it. The window's data path is
    // already registered before the guest sees it, so the clock of read
    // latency is invisible at the bus.
    (* ramstyle = "M10K" *) logic [7:0] xrom_rom [0:255];
    initial begin : xrom_init
        for (int i = 0; i < 256; i++)
            xrom_rom[i] = (i < 228) ? XROM_BYTES[i] : 8'hFF;
    end
    logic [7:0] xrom_q, xrom_q_hi;
    always_ff @(posedge clock) begin
        xrom_q    <= xrom_rom[address[7:0]];
        xrom_q_hi <= xrom_rom[address[7:0] | 8'h01];
    end

    always_comb
    begin
        if (data_bus_out_from_chipset)
        begin
            internal_data_bus_ext = internal_data_bus_chipset;
            data_bus_direction    = 1'b0;
        end
        else if ((~ram_address_select_n) && (~memory_read_n))
        begin
            internal_data_bus_ext = internal_data_bus_ram;
            data_bus_direction    = 1'b0;
        end
        // The built-in 3-mode FDD option ROM. A real adapter carried a
        // BIOS-extension ROM in the D0000 scan slot; ours is the stub
        // assembled from fpga/xrom.asm. It claims the NEC devtype
        // 0x3x/0xBx calls through the 0x4B0 XROM table, marks drives 0/1
        // as 1.44-capable in work-area 0x5AE, and hands INT 1Bh a
        // 1.44-aware F2HD parameter table. Bytes past the image read
        // 0xFF like the empty window that surrounds the slot.
        else if (xrom_read)
        begin
            internal_data_bus_ext = xrom_q;
            data_bus_direction    = 1'b0;
        end
        // IN 08E9h: "is EMS megabyte t there". A mapped window's reads never
        // reach here -- RAM.sv claims them (the SDRAM branch above), an
        // unmapped one falls to the hole below.
        else if ((~io_read_n) && (~address_enable_n)
                 && (address[15:0] == 16'h08E9))
        begin
            internal_data_bus_ext = ems_status;
            data_bus_direction    = 1'b0;
        end
        // The empty option-ROM window. C0000-E7FFF is deliberately not
        // served by the SDRAM (RAM.sv's map), so reads here used to fall
        // through to the external-bus branch below and return whatever the
        // loader had last written there -- residue the POST's option-ROM
        // scan can mistake for a 55 AA signature, and it CALLS into it.
        // The metal derailed exactly there: FD80:27C4 `call far [4AC]`
        // with [4AE]=D200, landing in garbage RAM (landing CS D200, then
        // soup). An empty slot on the real machine reads open bus; answer
        // 0xFF so the scan's signature check never matches and the POST
        // falls through to IVT[1E] and BASIC.
        else if ((~memory_read_n) && (address[19:16] >= 4'hC)
                                          && (address[19:15] < 5'b11101))
        begin
            internal_data_bus_ext = 8'hFF;
            data_bus_direction    = 1'b0;
        end
        else
        begin
            if (internal_data_bus_direction == 1'b1)
            begin
                internal_data_bus_ext = data_bus_ext;
                data_bus_direction    = 1'b1;
            end
            else
            begin
                // Nothing claimed the read: the open bus reads high.
                // np21w io/iocore.c definp8 returns 0xff; device probes
                // compare against that, not 0.
                internal_data_bus_ext = 8'hFF;
                data_bus_direction    = 1'b0;
            end
        end
    end

endmodule

