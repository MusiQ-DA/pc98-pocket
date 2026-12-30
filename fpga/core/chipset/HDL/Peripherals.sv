//
// PC-98 Peripherals (grown out of the MiSTer PCXT base)
// Ported by @spark2k06
//
// Based on chipset written by @kitune-san
//

module PERIPHERALS #(
		parameter clk_rate = 28'd50000000,
		parameter bit CPU_286 = 0      // port 0x42 bit 1 clear (see sysport_data)
    ) (
        input   logic           clock,
        // Sixteen-colour mode, out to the memory path: it decides whether
        // E0000-E7FFF is the fourth graphics plane or nothing at all.
        output  logic           pc98_analog,
        // The GRCG's registers, out to the sequencer that owns the planes.
        output  logic           grcg_active,
        output  logic           grcg_rmw,
        output  logic   [3:0]   grcg_mask,
        output  logic   [7:0]   grcg_tile [0:3],
        // The graphics pages: 0xA4's display bit is the raster's to consume,
        // 0xA6's access bit banks the CPU's plane windows (pc98_gvram_seq).
        output  logic           gvram_disp_page,
        output  logic           gvram_access_page,
        // The EGC's state: the arm-and-switch pair off mode2, and the
        // 0x4A0-0x4AF register writes, forwarded to the sequencer that owns
        // the engine.
        output  logic           egc_active,
        output  logic           egc_wr,
        output  logic   [3:0]   egc_rg,
        output  logic   [7:0]   egc_d,
        input   logic           cpu_ce_negedge,
        input   logic   [1:0]   clk_select,
        input   logic           reset,
        // CPU
        output  logic           interrupt_to_cpu,
        // Bus Arbiter
        input   logic           interrupt_acknowledge_n,
        output  logic           dma_chip_select_n,
        output  logic           dma_page_chip_select_n,
        // PC-98 video
        input   logic           clk_pc98_dot,
        output  logic           de_o,
        // PC-98 ANK font load, straight off the loader (core_top's dl_wr).
        // Glyph reads from SDRAM, the controller's second port.
        output  logic           font_rd_req,
        output  logic   [23:0]  font_rd_addr,
        output  logic    [3:0]  font_rd_len,
        input   logic           font_rd_ack,
        input   logic           font_rd_valid,
        input   logic   [15:0]  font_rd_data,
        input   logic           font_rd_done,
        output  logic           cg_rd_req,
        output  logic   [23:0]  cg_rd_addr,
        output  logic    [3:0]  cg_rd_len,
        input   logic           cg_rd_ack,
        input   logic           cg_rd_valid,
        input   logic   [15:0]  cg_rd_data,
        input   logic           cg_rd_done,
        // Third SDRAM reader: the graphics planes' display fetch.
        output  logic           gv_rd_req,
        output  logic   [23:0]  gv_rd_addr,
        output  logic    [3:0]  gv_rd_len,
        input   logic           gv_rd_ack,
        input   logic           gv_rd_valid,
        input   logic   [15:0]  gv_rd_data,
        input   logic           gv_rd_done,
        input   logic           font_wr_clk,
        input   logic           font_wr_en,
        input   logic   [11:0]  font_wr_addr,
        input   logic   [15:0]  font_wr_data,
        output  logic   [5:0]   VID_R,
        output  logic   [5:0]   VID_G,
        output  logic   [5:0]   VID_B,
        output  logic           VID_HSYNC,
        output  logic           VID_VSYNC,
        output  logic           VID_HBlank,
        output  logic           VID_VBlank,
        // mode1 bit 4 (port 0x68): the 200-line mabiki flag -- on hardware
        // the odd rasterlines of the graphics layer are never drawn while
        // this is set. np21w makegrph.c checks `!(liney & 1) || !(mode1 &
        // 0x10)`. It is NOT the doubling itself (that is the slave's
        // CSRFORM LR); it only darkens the odd rasterlines.
        output  logic           mabiki,
        // Registered in lockstep with VID_R/G/B: the composited dot is a text
        // cell's, not the graphics planes'. The text plane runs the master's
        // own 400-line timing even under a doubled graphics mode, so the
        // mabiki thinning must not touch it.
        output  logic           VID_TXT,
        // I/O Ports
        input   logic   [19:0]  address,
        output  logic   [19:0]  latch_address,
        input   logic   [7:0]   internal_data_bus,
        output  logic   [7:0]   data_bus_out,
        output  logic           data_bus_out_from_chipset,
        // The SCSI option ROM's odd byte, for the data_bus_hi mux in Chipset
        // -- the low lane alone cannot deliver the AA55 signature word.
        output  wire    [7:0]   scsi_rom_hi,
        // The TVRAM window's odd byte, for the same mux -- word reads and
        // odd-address byte reads in A0000-A3FFF take their high half here.
        output  wire    [7:0]   tvram_q_hi,
        // The CPU's own bus-cycle flags, needed by the byte-wide TVRAM:
        // the odd write half and the 16-bit marker that says it is valid.
        // cpu_word is cpu_word_access already qualified with
        // ~address_enable_n, same term the GVRAM sequencer consumes.
        input   logic   [7:0]   cpu_data_bus_hi,
        input   logic           cpu_word,
        input   logic   [7:0]   interrupt_request,
        input   logic           io_read_n,
        input   logic           io_write_n,
        input   logic           memory_read_n,
        input   logic           memory_write_n,
        input   logic           address_enable_n,
        // Peripherals
        output  logic   [2:0]   timer_counter_out,
        output  logic           speaker_out,
        input   logic   [7:0]   kb_byte,
        input   logic           kb_valid,
        output  logic           kb_ready,
        // JTOPL
        // The row buffer's own view of row 0's first eight cells, latched as the
    // fill reads them -- what the renderer will actually draw. If the banks
    // dropped a write, or the fill's first sample is stale, it shows HERE
    // even while the bus snoops (TVC/TVH) read clean.
    // Where the TEXT renderer is POINTED, as opposed to where the guest
    // writes. pc98_text_render takes its start address and pitch from the
    // master GDC, so a guest that reprograms the GDC in a way this decode does
    // not follow writes one region and displays another -- which is exactly
    // what "the characters are in TVRAM but the screen is blank" looks like.
    // unk_cmd/unk_count are the commands the decode did not recognise.
    // The drawing server: the softcore's GDC engine. Two channels, master
    // and slave; each carries the EXECUTE handshake (req/busy + opcode) and
    // the five snapshot words, and takes back a done LEVEL whose rising
    // edge (synchronised here, the softcore is in another domain) retires
    // the command and runs the vector reset.
    output  logic   [1:0]   gdc_draw_req,
    output  logic   [1:0]   gdc_draw_busy,
    output  logic  [15:0]   gdc_draw_ops,
    output  logic [511:0]  gdc_draw_snaps,
    input   logic   [1:0]   gdc_srv_done_levels,
    // Watchdog pulses {slave, master}: a draw the server never answered.
    // Probe-only plumbing -- the pulses are latched in core_top's JTAG
    // block, where a set bit reads "the same undispatched-draw stall".
    output  logic   [1:0]   gdc_draw_to,
    // Sticky: a guest byte write set 0000:054D bit 6 -- the ITF/BIOS
    // GRCG-works flag the ITF test ORs in after its A800/B000 readback
    // passes. One flop; the probe reads it as "detection succeeded".
    output  logic           dbg_egc_flag,
    // pc98_sysport_c as the guest sees it -- the shutdown/resume flag in
    // bit 7 is the ITF's cold-boot-vs-OUT-0F0h test at F8005B, and the
    // probe reads it to check the 0x37 BSR write really cleared it.
    output  logic   [7:0]   dbg_sysport,
    // JTAG screen probe + TVRAM dump: cell index in, two read-back views
    // out -- dbg_word is {attr|memsw,char_hi,char_lo} (the memsw registers
    // through the attr-region addressing), dbg_q is {cell echo, attr,
    // char_hi, char_lo} riding the guest read pipeline's idle cycles.
    input   logic   [11:0]  tvram_dbg_cell,
    output  logic   [23:0]  tvram_dbg_word,
    output  logic   [31:0]  tvram_dbg_q,
        // PC-9801-86 OPNA, stereo. Zero on a non-PC-98 build.
    output  logic signed [15:0] opna_snd_l,
    output  logic signed [15:0] opna_snd_r,
        // FDD
        input   logic   [15:0]  mgmt_address,
        input   logic           mgmt_read,
        output  logic   [15:0]  mgmt_readdata,
        input   logic           mgmt_write,
        input   logic   [15:0]  mgmt_writedata,
        input   logic   [1:0]   floppy_wp,
        // OSD FDD Turbo, into floppy.v's turbo input: relaxes the SRT step
        // pacing and the fixed per-sector wait. The settings file lives on
        // this clock (clk_sys IS this clock), so no synchroniser.
        input   logic           fdd_turbo,
        // Machine configuration, composed in the softcore from the Settings
        // rows. cfg_dipsw2 is the whole DIP-switch-2 byte port 0x31 returns;
        // the cfg_a3f* bytes override the tvram's memory-switch cells A3FEA /
        // A3FEE / A3FF2 on read.
        input   logic   [7:0]   cfg_dipsw2,
        input   logic   [7:0]   cfg_a3fea,
        input   logic   [7:0]   cfg_a3fee,
        input   logic   [7:0]   cfg_a3ff2,
        // The calendar, packed the way pc98_upd4990 wants it (see the module):
        // year BCD, month<<4|week, day, hour, min, sec -- from the Pocket's
        // bridge RTC. A PC-98 reads the date off this chip's serial line.
        input   logic   [47:0]  rtc_time,
        output  logic   [1:0]   fdd_present,
        output  logic   [1:0]   fdd_request,
        // fdd_request qualified by the requesting drive's media: the access
        // lamp's view (the softcore keeps the raw bits).
        output  logic           fdd_media_req,
        output  logic           scsi_request,
        output  logic  [33:0]   dbg_scsi,
        output  logic           fdd_dma_req,
        // The interface port 0xBE selects: 1 = 2HD (DMA channel 2), 0 = 2DD
        // (channel 3).
        output  logic           fdd_dma_2hd,
        // Low while a read of the CG window has to wait for its glyph
        output  wire            cg_ready,
        // JTAG probe readout of the floppy transfer engine: dbg_fdc packs
        // where the transaction stands, dbg_fdc_cmd is the live command
        // register {op,unit,C,H,R,N,EOT,GPL}.
        output  wire    [63:0]  dbg_fdc,
        output  wire    [63:0]  dbg_fdc_cmd,
        // JTAG probe (PC98_JTAG): the execution-phase view the freeze hunt
        // needs -- floppy.v's dbg2 (state/fifo/execute_ndma/ndma_irq/DMAE/
        // TC-seen/cmd kinds/handshake pins) plus the TC latch, frozen with
        // the wedge tap at core_top (probe slot 0xA9). See floppy.v's dbg2.
        output  wire    [31:0]  dbg_fdc2,
        // JTAG probe readout of the slave GDC's display state -- the wires
        // pc98_gvram_display actually consumes, so a mis-shaped picture can
        // be read back against what the guest programmed: {sad0,len0} in
        // the high word, flags/LR/AL/PITCH in the low.
        output  wire    [63:0]  dbg_gdc_s,
        // JTAG probe: slave GDC partitions one to three -- DEPTH's stage
        // wipe walks them while SAD0 stays pinned at zero.
        output  wire    [63:0]  dbg_gdc_s2,
        output  wire    [63:0]  dbg_gdc_s3,
        // Graphics display-fetch underrun telemetry -- skip/late/max_fill in
        // the low word, live fill-FSM and line state in the high word.
        output  wire    [63:0]  dbg_gvdisp,
        // JTAG probe: the graphics display's black-band / PRAM-timing witness.
        output  wire    [95:0]  dbg_gvband,
        // JTAG probe readout of the CRT (IRQ2) interrupt path: the master
        // PIC's {IMR,ISR,IRR}, the 0x64 arm and pending flags, and event
        // counters -- see the dbg_crt assign by crt_armed.
        output  wire    [63:0]  dbg_crt,
        input   logic           fdd_dma_ack,
        input   logic           terminal_count,
        // Others
        output  logic           pause_core
        // PC-98 keyboard injection: the Set-2 -> PC-98 translator's output
        // (dock USB keyboard + virtual keyboard), landing on the 8251's
        // receive wire. stb toggles per event; byte's bit 7 is set on a
        // release. Passed through from core_top via CHIPSET.
        ,
        input   logic           pc98_key_stb,
        input   logic   [7:0]   pc98_key_byte,
        // Bus mouse: the shared pc98_mouse_src stream, same clock domain.
        // ev strobes once per movement step; btn is {right, left} pressed.
        input   logic signed [15:0] mouse_dx,
        input   logic signed [15:0] mouse_dy,
        input   logic               mouse_ev,
        input   logic   [1:0]       mouse_btn,
        // The -86 board's joystick port, an active-low byte in np21w's
        // joymng.h order -- core_top fills it from the pad when the OSD's
        // Gamepad setting is "Joystick". 8'hFF reads as nothing fitted.
        input   logic   [7:0]       opna_joy

    );

    //

    wire    iorq = ~io_read_n | ~io_write_n;

    // ------------------------------------------------- PC-98 chip selects
    //
    // On a PC-98, A0 says WHICH CHIP, not which register. Two devices
    // interleave through the same range on even and odd addresses, and the
    // register within a device is selected by the bits above A0. Nothing about
    // the upstream decode above survives that: it splits I/O space into 32-byte
    // blocks by address[7:5] and hands each block to one device.
    //
    //   0x00-0x0F  even  8259 PIC     odd  8237 DMA
    //   0x30-0x3F  even  8251         odd  8255 system port
    //   0x70-0x7F  even  CRTC/GRCG    odd  8253 PIT
    //
    // Master 8259 at 0x00/0x02, slave at 0x08/0x0A. Only the master is wired
    // for now, so the slave's addresses are left undecoded rather than
    // answered wrongly.
    //
    // The register selects change with the map: the 8259's A0 comes from
    // address[1], and the 8253's and 8255's two bits from address[2:1].
    // Qualified the way the upstream decode above qualifies: A9 and A8 low, and
    // nothing said about A15-A10 -- which is not just what the original did,
    // but what a PC-98 does. The machine's own I/O map mirrors 0000-00FF at
    // 0100-03FF, 0400-0FFF and beyond, so the upper lines are genuinely
    // don't care to the chipset. (The BIOS's 8253 test at FD885 reads counter
    // 0 at 0071; a boot simulation of exactly that cycle shows 0071 on the
    // latched address, so the upper bits are not garbage either -- the loose
    // decode is for fidelity, not to rescue a missing select.)
    wire pc98_io  = iorq & ~address_enable_n & ~address[9] & ~address[8];

    // The single-port stubs below stay strict: they answer one address each and
    // have no business claiming aliases.
    wire pc98_io_exact = iorq & ~address_enable_n & (address[15:8] == 8'h00);

    assign dma_chip_select_n        = ~(pc98_io &  address[0] & ~address[7] & ~address[6] & ~address[5]);
    wire   interrupt_chip_select_n  = ~(pc98_io & ~address[0] & (address[7:3] == 5'b00000));
    // The 8253 answers twice on this bus: 0x71-0x77 odd, and again at
    // 0x3FD9-0x3FDF odd -- the alias np21w io/pit.c (itimer_bind) attaches
    // pit_o71/o73/o75/o77 to. Beep-pitch code that walks the alias (DEPTH.EXE
    // loads dx=3FDB/3FDF) otherwise writes into nothing and the tone never
    // moves.
    wire   timer_alias_cs           = iorq & ~address_enable_n
                                      & (address[15:4] == 12'h3FD)
                                      & address[3] & address[0];
    wire   timer_chip_select_n      = ~((pc98_io &  address[0] & (address[7:4] == 4'h7))
                                       | timer_alias_cs);

    // 0x21-0x27 odd: the DMA bank (page) registers. 0x29 (the increment mode)
    // and 0x2B are not banks; the arbiter always carries, as np21w does.
    assign dma_page_chip_select_n   = ~(pc98_io &  address[0] & (address[7:3] == 5'b00100));

    wire   [0:0] pic_reg_addr  = address[1];
    wire   [1:0] pit_reg_addr  = address[2:1];

    // ---------------------------------------------- floppy interface glue
    //
    // The control-side ports around the real uPD765. The MSR and data
    // register come from floppy.v through pc98_fdc_glue; these three have no
    // counterpart on the uPD765 file so the glue answers them and the mux below selects
    // that answer -- or 0xFF for the window chgreg did not select.
    //
    //   0x00BE  FDD interface select ("chgreg"). Bit 0 picks which port group
    //           is live (1 = 0x9x / 2HD); readback is (chgreg & 3) | 0xF8.
    //           The ITF does IN AL,0BEh / TEST AL,1 / JZ, and bit 0 is what
    //           it is testing.
    //   0x0094  control register (2HD). 0x00CC is the 2DD half.
    //
    // 0x0090/0x0092 and 0x00C8/0x00CA are the controller itself; they are not
    // decoded here at all.
    wire fdd_be_select = pc98_io_exact & (address[7:0] == 8'hBE);
    wire fdd_94_select = pc98_io_exact & (address[7:0] == 8'h94);

    // 0x00CC  2DD drive/motor control (MAME fdc_2hd_2dd_ctrl<0>). The write
    //          latches; bit 3 is the motor; bit 0's rising edge arms a
    //          ~100 ms timer whose expiry raises the drive interrupt --
    //          MAME's fdc_trigger pulses the SLAVE PIC's IRQ2, and only
    //          when bit 2 (XTMASK) is set. The VM BIOS writes 0x09/0x0C
    //          here and waits for that interrupt; with nothing wired it
    //          rewrote the port forever (N frozen at 17244, IO 00CC 00CC
    //          00CC). In this build the whole port -- the latch, the timer
    //          and the IRQ10 pulse -- lives in pc98_fdc_glue.
    wire fdd_cc_select = pc98_io_exact & (address[7:0] == 8'hCC);

    // The house strobes: one cycle after the command drops, used by the FDC
    // glue and its witness counters below.
    logic prev_io_read_n;
    logic prev_io_write_n;

    always_ff @(posedge clock) begin
        prev_io_read_n  <= io_read_n;
        prev_io_write_n <= io_write_n;
    end

    // 0x90/0x92 and 0xC8/0xCA now come from the real controller. 0xBE, 0x94
    // and 0xCC have no upstream counterpart at all, so pc98_fdc_glue answers them:
    // 0xBE is a real latch (the BIOS steers itself with the readback -- ITF
    // FAFD0 tests bit 0 to pick between 0x90 and 0xC8, BIOS FF3C3 does a
    // read-modify-write of it), and 0x94/0xCC are np21w's fdc_i94 constants
    // rather than the written byte. The glue is instantiated two thousand
    // lines down, beside floppy.v; these are its outputs reaching back.
    logic [7:0] fdc_mode_readback;   // 0xBE
    logic [7:0] fdc_144_readback;    // 0x4BE (3-mode density)
    logic [7:0] fdc_ctrl_readback;   // 0x94 / 0xCC
    logic       fdc_group_live;      // this cycle's window is chgreg's choice
    logic       fdc_glue_irq_2hd;    // slave IRQ11 -> INT 13h
    logic       fdc_glue_irq_2dd;    // slave IRQ10 -> INT 12h

    // np21w's guard (io/fdc.c, first statement of fdc_o92/fdc_i90/fdc_i92):
    // the window chgreg did NOT select ignores writes and reads 0xFF. Decoded
    // here rather than from floppy0_chip_select_n because that is declared a
    // hundred lines further down; the four ports are the same four.
    wire fdd_dead_select = pc98_io_exact & ~fdc_group_live
                         & ((address[7:0] == 8'h90) || (address[7:0] == 8'h92)
                         ||  (address[7:0] == 8'hC8) || (address[7:0] == 8'hCA));

    // 0x4BE -- the 3-mode drive's density register, read on the live address.
    // It sits in the 0x04 page, outside pc98_io_exact's 0x00-page window.
    wire fdd_144_select = iorq & ~address_enable_n & (address[15:0] == 16'h04BE);

    wire fdd_stub_read = (fdd_be_select | fdd_94_select
                          | fdd_cc_select | fdd_dead_select
                          | fdd_144_select) & ~io_read_n;
    wire [7:0] fdd_stub_data = fdd_be_select   ? fdc_mode_readback
                             : (fdd_94_select | fdd_cc_select)
                                               ? fdc_ctrl_readback
                             : fdd_144_select  ? fdc_144_readback
                             :                   8'hFF;   // the dead window

    // PC-98 text VRAM, A0000-A3FFF: characters at A0000 (two bytes per cell)
    // and attributes at A2000. A BRAM in the guest's address space, qualified
    // with AEN so a DMA cycle carrying a matching address cannot reach it.
    wire    tvram_mem_select        = ~iorq && ~address_enable_n
                                    && (address[19:14] == 6'b101000);
    // A4000-A4FFF: the character generator window. RAM.sv already keeps SDRAM
    // out of A0000-A7FFF; this claims the read AND the write, because the
    // window is RAM -- the ITF's CG test writes a pattern through it and reads
    // the pattern back, and user-defined characters load the same way.
    wire    cgwin_mem_select        = ~iorq && ~address_enable_n
                                    && (address[19:12] == 8'b10100100);

    // THE REAL uPD765 ON THE PC-98's PORTS.
    //
    // floppy.v is a uPD765, which is the right chip -- a PC-98's FDC is a
    // uPD765A -- and it holds the disk image and the DMA path. What was wrong
    // was only WHERE it listened: 0x03F0-0x03F7, the AT window. A PC-98
    // guest writes 0x90/0x92 (2HD) and 0xC8/0xCA (2DD).
    //
    // np21w io/fdc.c attaches both groups to the same four handlers
    // (`iocore_attachcmnoutex(0x0090, 0x00f9, fdco90, 4)` and the same for
    // 0x00c8), so the two windows are one register set:
    //
    //     0x90 / 0xC8   read: main status (MSR)
    //     0x92 / 0xCA   read/write: the data register
    //     0x94 / 0xCC   control -- PC-98-specific, so it keeps the handling
    //                   below rather than being translated
    //
    // The translation is therefore only of the two that do correspond: MSR at
    // the upstream offset 4, data at 5. sim/tb_pc98_fdc_glue runs the BIOS's own
    // sequence against the real floppy.v behind the real glue, interrupt loop
    // and all, and against an EMPTY DRIVE, which used to hang floppy.v with
    // CB set forever and now ends in a not-ready result phase (see
    // NOT_READY_ENDS_COMMAND at the instantiation below, and config.tcl).
    wire    floppy0_chip_select_n   = ~(~address_enable_n
                                     && (address[15:8] == 8'h00)
                                     && ((address[7:0] == 8'h90) || (address[7:0] == 8'h92)
                                      || (address[7:0] == 8'hC8) || (address[7:0] == 8'hCA)));

    //
    // I/O Ports
    //
    // Address
    always_comb begin
        latch_address   = address;
    end


    //
    // 8259
    //
    // PC-98 carries two: the master at 0000-0007 even, the slave at 0008-000F
    // even. The BIOS initializes both (ICW3 master 0x80: the slave hangs off
    // IRQ7; slave ID 7) and then tests each IMR by writing and reading back --
    // an absent slave reads FF, and the VM BIOS halts at FDA65 on exactly
    // that. The timer stays on the master's IRQ0; the slave's own lines are
    // quiet until something needs IRQ8-15.
    logic           timer_interrupt;
    logic           keybord_interrupt;
    logic           fdd_interrupt;
    logic           fdd_busy;
    logic   [7:0]   interrupt_data_bus_out;
    logic           interrupt_to_cpu_buf;
    wire    [23:0]  pic_m_dbg;      // master {IMR,ISR,IRR} for dbg_crt

    logic   [7:0]   interrupt2_data_bus_out;
    logic           interrupt2_data_bus_io;
    logic           interrupt2_to_cpu;
    logic   [2:0]   interrupt_cascade_out;
    logic           interrupt_cascade_io;

    // np21w's timer-write quirk, decoded at the source: the byte lands in the
    // i8253 on the trailing edge of the I/O write, and on that same edge the
    // master PIC's IRR bit 0 drops if the byte was a channel-0 count or a
    // control word aimed at channel 0 with a real read/load code (a latch
    // command arms nothing, so np21w leaves the request alone for it).
    logic           pit_write_cycle_q;
    wire            pit_write_cycle  = ~timer_chip_select_n & ~io_write_n;
    wire            pit_write_done   = pit_write_cycle_q & ~pit_write_cycle;
    wire            pit0_write_clears_irr0 = pit_write_done &
           (  (pit_reg_addr == 2'b00)
            | ((pit_reg_addr == 2'b11) & (internal_data_bus[7:6] == 2'b00)
                                      & (internal_data_bus[5:4] != 2'b00)));
    always_ff @(posedge clock, posedge reset)
    begin
        if (reset)
            pit_write_cycle_q    <= 1'b0;
        else
            pit_write_cycle_q    <= pit_write_cycle;
    end

    wire    interrupt2_chip_select_n;

    // The AT floppy line has no PC-98 counterpart: the 2HD window's
    // interrupt is slave IRQ11 and the 2DD one's is slave IRQ10 -- never
    // master IRQ6.
    wire    pc98_master_irq6 = 1'b0;

    // np21w io/pic.c + io/pit.c: the timer interrupt is a discrete event
    // (pic_setirq at terminal count), not a level.  Forcing IRQ0 to edge
    // capture keeps a guest's ICW1.LTIM=1 write from turning the PIT's
    // parked-high OUT pin into an interrupt storm under SFNM.
    i8259 #(.edge_requests (8'h01)) u_i8259
    (
        // Bus
        .clock                      (clock),
        .reset                      (reset),
        .chip_select_n              (interrupt_chip_select_n),
        .read_enable_n              (io_read_n),
        .write_enable_n             (io_write_n),
        .address                    (pic_reg_addr),
        .data_bus_in                (internal_data_bus),
        .data_bus_out               (interrupt_data_bus_out),

        // I/O
        .cascade_in                 (3'b000),
        .cascade_out                (interrupt_cascade_out),
        .cascade_io                 (interrupt_cascade_io),
        .slave_program_n            (1'b1),
        //.buffer_enable              (),
        //.slave_program_or_enable_buffer     (),
        .interrupt_acknowledge_n    (interrupt_acknowledge_n),
        .interrupt_to_cpu           (interrupt_to_cpu_buf),
        // np21w (io/pit.c): writing the interval timer -- a count byte for
        // channel 0, or a control word aimed at it -- clears the master's IRR
        // bit 0, so an interrupt latched before the reprogram cannot fire
        // after it.  The strobe is decoded below, next to the PIT. Bit 2 is
        // the same shape for the CRT interrupt: np21w pccore.c screendisp
        // clears a CRTV request the CPU never took (pi->irr &= ~PIC_CRTV)
        // and re-arms the GDC flag -- see crt_cancel above.
        .external_irr_clear         ({5'b0, crt_cancel, 1'b0,
                                        pit0_write_clears_irr0}),
        .dbg_regs                   (pic_m_dbg),
        // IRQ7 is the slave's cascade line; the machine's own IRQ7 has to
        // stand down for it. IRQ2 is the CRT interrupt -- see crt_vsync_irq
        // above; without it the BIOS parks at FED44 for good. The drive's
        // own interrupts live on the slave (IRQ2 XTMASK, IRQ3 FDC).
        //
        // MASTER IRQ6 IS NOT THE FLOPPY. That is the AT wiring; on a
        // PC-98 IRQ6 is INT3, a free expansion line, and the FDC is slave
        // IRQ10/IRQ11 -- np21w io/fdc.c's fdc_intwait (pic_setirq 0x0a / 0x0b) and
        // the BIOS's own gates at FF438 and FF4B3, which read the SLAVE mask
        // at 0x0A and refuse the call if bit 2 / bit 3 is set. Driving
        // floppy.v's irq in here is what put LVL 41 on the POST panel: a
        // request nobody had a handler for, latched high for good because the
        // only thing that lowers it is the result-phase read the handler
        // would have done.
        .interrupt_request          ({interrupt2_to_cpu,
                                        pc98_master_irq6,
                                        interrupt_request[5],
                                        1'b0,
                                        1'b0,
                                        crt_vsync_irq,
                                        keybord_interrupt,
                                        timer_interrupt})
    );

    // Declared here rather than beside pc98_opna: the board's interrupt is a
    // slave-PIC line and the slave is instantiated two thousand lines before
    // the sound board is.
`ifdef ENABLE_OPNA
    wire opna_irq;
`else
    wire opna_irq = 1'b0;
`endif

    // The bus mouse's IRQ13 feeds slave bit 5; declared ahead of the slave
    // PIC, the module itself sits with the other I/O below.
    logic       busmouse_read_select;
    logic [7:0] busmouse_read_data;
    logic       busmouse_irq;
    wire        scsi_irq;             // the SCSI board's INT3 = IRQ9, slave bit 1

    // The slave PIC, 0008-000F even. Its INT feeds the master's IRQ7 and its
    // cascade lines close the loop, so an IRQ8-15 acknowledge gets its vector
    // from the slave exactly the way the metal does it.
    assign interrupt2_chip_select_n = ~(pc98_io & ~address[0] & address[3]
                                        & (address[7:4] == 4'h0));

    i8259 u_i8259_2
    (
        // Bus
        .clock                      (clock),
        .reset                      (reset),
        .chip_select_n              (interrupt2_chip_select_n),
        .read_enable_n              (io_read_n),
        .write_enable_n             (io_write_n),
        .address                    (pic_reg_addr),
        .data_bus_in                (internal_data_bus),
        .data_bus_out               (interrupt2_data_bus_out),
        .data_bus_io                (interrupt2_data_bus_io),

        // I/O
        .cascade_in                 (interrupt_cascade_out),
        .cascade_out                (),
        .cascade_io                 (),
        .slave_program_n            (1'b0),
        .interrupt_acknowledge_n    (interrupt_acknowledge_n),
        .interrupt_to_cpu           (interrupt2_to_cpu),
        .external_irr_clear         (8'h00),
        .dbg_regs                   (),
        // IRQ3 is the FDC's own interrupt (RECALIBRATE finding no drive);
        // IRQ2 is the XTMASK pulse the 100 ms 0xCC timer fires. IRQ4 is the
        // PC-9801-86's: np21w sound/opntimer.c (s_irqtable) has the board's four jumper
        // positions as {0x03, 0x0d, 0x0a, 0x0c} -- INT0/INT6/INT41/INT5 -- and
        // the factory setting is INT5, which is IRQ12, slave bit 4.
        //
        // With the real controller those two lines come from floppy.v through
        // pc98_fdc_glue, steered by chgreg exactly as np21w's fdc_intwait
        // steers pic_setirq (io/fdc.c:46-51): 2HD window -> IRQ11 (bit 3,
        // INT 13h, handler at FFAF6), 2DD window -> IRQ10 (bit 2, INT 12h,
        // handler at FFB69). Slave bit 5 is IRQ13, the bus mouse's line --
        // np21w's mouseint pulses pic_setirq(0x0d) on its timer.
        .interrupt_request          ({2'b0, busmouse_irq, opna_irq,
                                     fdc_glue_irq_2hd, fdc_glue_irq_2dd, scsi_irq, 1'b0})
    );

    always_ff @(posedge clock, posedge reset)
        if (reset)
            interrupt_to_cpu    <= 1'b0;
        else if (cpu_ce_negedge)
            interrupt_to_cpu    <= interrupt_to_cpu_buf;
        else
            interrupt_to_cpu    <= interrupt_to_cpu;


    //
    // 8253
    //
    // The PC-98 interval timer counts at the machine's 2.4576 MHz PIT clock
    // (1.9968 MHz on the 8 MHz class; np21w's clk_base for this VM is 2.4576).
    // A 1.193181 MHz source is half that and halves every programmed
    // rate: the BIOS's FDE20 load of 0x6000 ticks at 50 Hz instead of 100 Hz.
    // 42.954545 MHz is not an integer multiple (17.48...), so phase-accumulate
    // and toggle on carry: a square wave whose falling edges -- what the chip
    // counts -- land at exactly 2.4576 MHz on average.
    logic           timer_clock;
    logic [31:0]    pit_clk_phase;
    localparam logic [31:0] PIT_CLK_HZ_TOGGLE = 32'd4_915_200;  // 2 toggles per period
    localparam logic [31:0] CHIPSET_HZ       = 32'd42_954_545;
    always_ff @(posedge clock, posedge reset)
    begin
        if (reset) begin
            timer_clock     <= 1'b0;
            pit_clk_phase   <= 32'd0;
        end
        else begin
            if ({1'b0, pit_clk_phase} + PIT_CLK_HZ_TOGGLE >= CHIPSET_HZ) begin
                pit_clk_phase <= pit_clk_phase + PIT_CLK_HZ_TOGGLE - CHIPSET_HZ;
                timer_clock   <= ~timer_clock;
            end
            else
                pit_clk_phase <= pit_clk_phase + PIT_CLK_HZ_TOGGLE;
        end
    end

    logic   [7:0]   timer_data_bus_out;

    // The AT gates counter 2 off port B bit 0 (speaker gate). A PC-98 keeps
    // all three PIT gates hard-wired high and mutes the beeper downstream
    // instead -- and it matters: the VM BIOS tests counter 2 at FD885 before
    // writing a single byte to the 8255 (nothing but the two control words to
    // 0x37 precede it in the trace). With port B at its reset value the AT
    // wiring held counter 2's gate low, it never counted, the readback
    // returned the load value, and the test read that as a dead chip and
    // halted. That is exactly where the machine stopped: N=34 is counter 2's
    // first pass through the loop, one latch short of the read that halts.
    //
    // The beeper's TONE is counter 1, not counter 2. Counter 2 is the
    // RS-232C baud source (np21w io/pit.c: pit_o75 -> pit_setrs232cspeed);
    // the B6h the ITF writes at F805DC is that channel's init, not a beep.
    // The boot beep is the ITF's F80738 76h -- counter 1, LSB+MSB, mode 3
    // -- with the divisor fed to 0x73 at F80740/48, exactly the channel
    // np21w's beeper follows (pit_o73 -> beep_hzset / beep_lheventset).
    //
    // The beeper's MUTE is system-port C bit 3, INVERTED: 1 = silent,
    // 0 = sounding (np21w sound/beepc.c: buz = (sysport.c & 8) ? 0 : 1), and
    // the latch resets to 0xF9 -- muted. The gate is the LATCH, the thing
    // 0x35 reads back, not the 8255's port C pin: the BIOS only ever
    // issues bit set/reset words to 0x37, never a mode word, so the chip
    // holds port C in input mode and port_c_io[3] never drops. Keying the
    // enable on ~port_c_io muted the beeper forever -- the machine's boot
    // beep was silent while 0037 stacked up in the IO history.
    wire    tim2gatespk = 1'b1;
    wire    spktone     = timer_counter_out[1];
    wire    spkdata     = ~pc98_sysport_c[3];

    i8253 u_i8253 
    (
        // Bus
        .clock                      (clock),
        .reset                      (reset),
        .chip_select_n              (timer_chip_select_n),
        .read_enable_n              (io_read_n),
        .write_enable_n             (io_write_n),
        .address                    (pit_reg_addr),
        .data_bus_in                (internal_data_bus),
        .data_bus_out               (timer_data_bus_out),

        // I/O
        .counter_0_clock            (timer_clock),
        .counter_0_gate             (1'b1),
        .counter_0_out              (timer_counter_out[0]),
        .counter_1_clock            (timer_clock),
        .counter_1_gate             (1'b1),
        .counter_1_out              (timer_counter_out[1]),
        .counter_2_clock            (timer_clock),
        .counter_2_gate             (tim2gatespk),
        .counter_2_out              (timer_counter_out[2])
    );

    assign  timer_interrupt = timer_counter_out[0];
    // np21w sound/beepc.c beep_hzset: in the tone modes (control bits 3:2
    // nonzero) a counter-1 reload below 0x80 -- above ~15.6 kHz on the
    // 1.9968 MHz clock, and zero, which np21w does not read as 65536 --
    // sets g_beep.hz = 0 and the beeper is silent. A real piezo cannot
    // follow that either. Driven straight out of the PIT here, the square
    // wave folds back off the 48 kHz mixer into an audible whine: what
    // SuperDepth's note driver (D9xx-DBxx, divisors from a table divided
    // per octave) produced on hardware. Counter 1's reload is snooped off
    // the bus the way pit_setcount assembles it -- the RW field of the
    // last control word picks LSB, MSB or LSB-then-MSB, and the control
    // word restarts the pair.
    logic        pit1_wr_n_q;
    logic  [7:0] pit1_wdata;
    logic  [1:0] pit1_wreg;         // the register the strobe addressed
    logic  [1:0] pit1_rw;           // control word RW field for counter 1
    logic  [1:0] pit1_mode32;       // control word bits 3:2
    logic        pit1_msb_next;     // LSB/MSB pair: the MSB is next
    logic [15:0] pit1_count;
    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            pit1_wr_n_q   <= 1'b1;
            pit1_wdata    <= 8'h00;
            pit1_wreg     <= 2'd0;
            pit1_rw       <= 2'b11;
            pit1_mode32   <= 2'b01;
            pit1_msb_next <= 1'b0;
            pit1_count    <= 16'h0000;
        end else begin
            pit1_wr_n_q <= io_write_n | timer_chip_select_n;
            if (~timer_chip_select_n & ~io_write_n) begin
                pit1_wdata <= internal_data_bus;
                pit1_wreg  <= pit_reg_addr;
            end
            // The write lands at the trailing edge of the strobe.
            if (~pit1_wr_n_q & (io_write_n | timer_chip_select_n)) begin
                if (pit1_wreg == 2'd3) begin
                    // SC = 01 selects counter 1; RW = 00 is a latch command
                    // and leaves the mode alone.
                    if (pit1_wdata[7:6] == 2'b01 && pit1_wdata[5:4] != 2'b00) begin
                        pit1_rw       <= pit1_wdata[5:4];
                        pit1_mode32   <= pit1_wdata[3:2];
                        pit1_msb_next <= 1'b0;
                    end
                end else if (pit1_wreg == 2'd1) begin
                    case (pit1_rw)
                        2'b01:   pit1_count <= {8'h00, pit1_wdata};
                        2'b10:   pit1_count <= {pit1_wdata, 8'h00};
                        default: begin
                            if (pit1_msb_next) pit1_count[15:8] <= pit1_wdata;
                            else               pit1_count[7:0]  <= pit1_wdata;
                            pit1_msb_next <= ~pit1_msb_next;
                        end
                    endcase
                end
            end
        end
    end
    wire    pit1_audible = (pit1_mode32 == 2'b00) | (pit1_count[15:7] != 9'd0);

    assign  speaker_out     = spktone & spkdata & pit1_audible;


    //
    // ps2_keyboard -- kept for the pacing, not for the keycodes.
    //
    // Nothing on this machine reads its legacy keycode buffer: a PC-98's keyboard
    // is the 8251 at 0x41/0x43, and pc98_kbd_ps2 taps the Set-2 stream
    // UPSTREAM of this converter. What it still does is pace that stream --
    // kb_ready is the only thing stopping pocket_keyboard's queue from
    // running ahead of the consumer.
    //
    // Its output side is drained unconditionally (clear_keycode = 1). Left to
    // wait for the port-0x61 PB7 acknowledge its legacy BIOS handshake expects, the irq
    // latch would stay high after the first byte, kb_ready would never come
    // back, and exactly one key event would ever cross.
    //
    wire            clear_keycode = 1'b1;
    logic           kb_ready_int;
    assign  kb_ready = kb_ready_int;

    ps2_keyboard #(.clk_rate(clk_rate)) u_ps2_keyboard
    (
        // Bus
        .clock                      (clock),
        .reset                      (reset),

        // Set-2 byte in
        .kb_byte                    (kb_byte),
        .kb_valid                   (kb_valid),
        .kb_ready                   (kb_ready_int),

        // I/O
        .irq                        (),
        .keycode                    (),
        .clear_keycode              (clear_keycode),
        .pause_core                 (pause_core)
    );

//
// The PC-98 keyboard 8251's RxRDY line -- declared here because the IRQ
// synchroniser below is its first user; the model itself sits down at the
// 0x41/0x43 decode.
    logic   kbd8251_irq;
    logic   keybord_interrupt_ff;
    always_ff @(posedge clock, posedge reset)
    begin
        if (reset)
        begin
            keybord_interrupt_ff    <= 1'b0;
            keybord_interrupt       <= 1'b0;
        end
        else
        begin
            // PC-98: IRQ1 is the 8251's RxRDY line -- the machine has no
            // port 0x60 keyboard, and a PS/2 byte raising IRQ1 only made the
            // BIOS's FE65D handler read a phantom 0x41.
            keybord_interrupt_ff    <= kbd8251_irq;
            keybord_interrupt       <= keybord_interrupt_ff;
        end
    end

    // ---------------------------------------------------------- PC-98 video
    //
    // One plane, one mode: 640x400 text on the 21.0526 MHz dot clock, which
    // core_top routes in as clk_pc98_dot.
    wire [11:0] tvram_vid_cell_w;   // renderer -> TVRAM, instanced further down
    wire [9:0] pc98_h, pc98_v;
    wire       pc98_hs, pc98_vs, pc98_hb, pc98_vb, pc98_de, pc98_fs;

    // Free-running: the raster does not belong to the guest.
    //
    // Held by `reset`, the timing generator stops whenever the guest does --
    // and the OSD is composited into the frame this produces, so holding the
    // guest takes the display with it -- the screen would go dark exactly when
    // a held-guest state has something to say.
    //
    // These are free-running counters with no state worth resetting, and the
    // dot clock is up long before anything else, so there is nothing to hold
    // them for.
    pc98_video_timing u_pc98_timing (
        .clk(clk_pc98_dot), .ce(1'b1), .rst(1'b0),
        .hcount(pc98_h), .vcount(pc98_v),
        .hsync(pc98_hs), .vsync(pc98_vs),
        .hblank(pc98_hb), .vblank(pc98_vb), .de(pc98_de), .frame_start(pc98_fs)
    );

    // Blink, about 2 Hz: one toggle every 32 frames of 56.4 Hz is 1.76 Hz.
    // Initialised at declaration rather than reset, for the same reason as the
    // timing generator: it must keep running while the guest is held.
    logic [5:0] pc98_blink_cnt = 6'd0;
    logic       pc98_blink     = 1'b1;
    always_ff @(posedge clk_pc98_dot) begin
        if (pc98_fs) begin
            pc98_blink_cnt <= pc98_blink_cnt + 6'd1;
            if (pc98_blink_cnt == 6'd31) begin
                pc98_blink_cnt <= 6'd0;
                pc98_blink     <= ~pc98_blink;
            end
        end
    end

    // ------------------------------------------------------ GDC status
    //
    // The CRT interrupt, np21w's vsyncint lifecycle (io/gdc.c gdc_o64,
    // pccore.c screenvsync/screendisp, io/pic.c pic_setirq):
    //
    //   * any write to 0x64 ARMS (gdc_o64: gdc.vsyncint = 1);
    //   * screenvsyncrise -- the START OF THE SYNC PULSE, VFP lines into
    //     vblank -- consumes the arm and delivers IRQ2 (pic_setirq(2));
    //   * if the request is STILL PENDING at screendisp (masked, or the CPU
    //     never took it) the request is cancelled and the arm is restored --
    //     the shot retries next frame;
    //   * pic_setirq landing while CRTV is still in service drops the new
    //     request and re-arms, same net effect;
    //   * a request the CPU acknowledges is CONSUMED -- np21w re-arms only
    //     on another 0x64 write or the two collision paths, NOT on service.
    //
    // The BIOS's FED23 sequence installs a handler on INT 0x0A, unmasks IRQ2
    // (IMR bit 2), and spins at FED44 until the handler clears 0x53C bit 6 --
    // which is where the machine sits without this.
    //
    // The edges are detected in the chipset clock domain -- the arm flag and
    // the 8259 both live here, and the pulse the edge-triggered PIC latches
    // is then a full chipset clock wide. The service edge is the master PIC
    // driving IRQ2's vector (ICW2 base 0x08 + IR2 = INT 0x0A) during INTA.
    // crt_pend shadows the PIC's IRR bit 2: np21w inspects pi->irr at
    // screendisp, and the only way to cancel a latched request here is the
    // external_irr_clear port the timer's IRR0 quirk already uses.
    //
    // The IRQ edge is the SYNC PULSE's leading edge, np21w rev107's
    // screenvsyncrise (default build, GDC_VSYNC_IRQ_ON_FALL 0) -- the
    // VSIRRCHK survey (np21w docs/vsync.html) found IRQ2 at the start of
    // VSync on nearly every machine (Xa10/Xe10 fire at its end). rev106 and
    // this core before it fired at the start of vblank, 7 lines early. The
    // cancel still rides vblank's end: screendisp is unchanged.
    logic vs_irq_s1 = 1'b0, vs_irq_s2 = 1'b0, vs_irq_s3 = 1'b0;
    logic vp_irq_s1 = 1'b0, vp_irq_s2 = 1'b0, vp_irq_s3 = 1'b0;
    always_ff @(posedge clock) begin
        vs_irq_s1 <= pc98_vb;
        vs_irq_s2 <= vs_irq_s1;
        vs_irq_s3 <= vs_irq_s2;
        vp_irq_s1 <= pc98_vs;
        vp_irq_s2 <= vp_irq_s1;
        vp_irq_s3 <= vp_irq_s2;
    end
    wire crt_vsync_edge = vp_irq_s2 & ~vp_irq_s3;   // pulse IN: screenvsyncrise
    wire crt_dispe_edge = ~vs_irq_s2 & vs_irq_s3;   // vblank OUT: screendisp

    wire gdc_arm_w = pc98_io_exact & ~io_write_n & (address[7:0] == 8'h64);
    wire crt_isr   = pic_m_dbg[10];                 // IRQ2 in service
    logic crt_armed = 1'b0;
    wire  crt_pend  = pic_m_dbg[2];                 // IRQ2 requested
    // Unserviced by the time the picture comes back: drop the latched IRR
    // bit and re-arm -- np21w's screendisp path, the retry that keeps a
    // masked IRQ2 from being lost forever.
    wire crt_cancel = crt_dispe_edge & crt_pend;
    // The arm is spent at the vsync that raises the request (screenvsync), not
    // at the service: a port 0x64 write made while the request waits arms the
    // NEXT frame and has to survive.
    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            crt_armed <= 1'b0;
        end else begin
            if (gdc_arm_w | crt_cancel) crt_armed <= 1'b1;
            else if (crt_vsync_edge)    crt_armed <= 1'b0;
        end
    end
    wire crt_vsync_irq = crt_vsync_edge & crt_armed;

    // Probe telemetry for the CRT interrupt (dbg_crt). A guest that waits on
    // a VSYNC-counted frame stalls for good if IRQ2 stops: these say whether
    // the arm was consumed without a handler run (isr_n vs arm_n), the pulse
    // fell on the PIC's acknowledge freeze (lost_n: fired, IRR bit 2 still
    // clear a cycle later), or the PIC answered an INTA with IRQ7's spurious
    // vector (spur_n). Counters wrap.
    logic       crt_isr_d = 1'b0, gdc_arm_d = 1'b0, spur_d = 1'b0;
    logic       crt_fire_d = 1'b0;
    logic [7:0] crt_fire_n = 8'd0, crt_isr_n = 8'd0, crt_arm_n = 8'd0;
    logic [3:0] crt_lost_n = 4'd0, crt_cancel_n = 4'd0, crt_spur_n = 4'd0;
    wire        pic_spur = ~interrupt_acknowledge_n
                         & (interrupt_data_bus_out == 8'h0F);
    always_ff @(posedge clock) begin
        crt_isr_d  <= crt_isr;
        gdc_arm_d  <= gdc_arm_w;
        spur_d     <= pic_spur;
        crt_fire_d <= crt_vsync_irq;
        if (crt_vsync_irq)              crt_fire_n   <= crt_fire_n + 8'd1;
        if (crt_isr & ~crt_isr_d)       crt_isr_n    <= crt_isr_n + 8'd1;
        if (gdc_arm_w & ~gdc_arm_d)     crt_arm_n    <= crt_arm_n + 8'd1;
        if (crt_fire_d & ~pic_m_dbg[2]) crt_lost_n   <= crt_lost_n + 4'd1;
        if (crt_cancel)                 crt_cancel_n <= crt_cancel_n + 4'd1;
        if (pic_spur & ~spur_d)         crt_spur_n   <= crt_spur_n + 4'd1;
    end
    assign dbg_crt = { crt_fire_n, crt_isr_n, crt_arm_n,
                       crt_lost_n, crt_cancel_n,
                       pic_m_dbg,
                       crt_spur_n, 1'b0, crt_pend, crt_armed,
                       interrupt_to_cpu_buf };

    assign fdd_dma_2hd = fdc_mode_readback[0];

    // The ITF's first hard gate. At F80388 it does IN AL,60h / TEST AL,20h and
    // waits for bit 5 to go low, high, low -- twice -- before it will go on.
    // With that port answering a constant it spins there forever, which is
    // exactly what the hardware showed: LIVE parked at 08383, which is ROM
    // offset 0383 because (F8000 + off) & FFFF is 8000 + off.
    //
    // uPD7220 status: [7] light pen, [6] HBLANK, [5] VSYNC, [4] DMA execute,
    // [3] drawing, [2] FIFO empty, [1] FIFO full, [0] data ready. Bit 5 is
    // np21w rev107's gdc.vsync flag -- the sync pulse (pc98_vs) only, see
    // pc98_gdc's port comment; gdc_vb_q stays for the frame-edge latches.
    //
    // Crossing into the chipset clock: two flops, because a status bit read one
    // cycle stale is a status bit, and a metastable one is a coin toss.
    logic gdc_vs_s1, gdc_vb_q, gdc_hb_s1, gdc_hb_q;
    always_ff @(posedge clock) begin
        gdc_vs_s1 <= pc98_vb;  gdc_vb_q <= gdc_vs_s1;
        gdc_hb_s1 <= pc98_hb;  gdc_hb_q <= gdc_hb_s1;
    end
    wire gdc_vp_q = vp_irq_s2;   // sync pulse, already two flops deep
    // THE MOCK IS GONE. pc98_gdc is the real command and parameter interface --
    // see its header for what it does and does not implement, and for the two things np21w's enum would have got wrong.
    // Bit 7 (light-pen detect) stays CLEAR in there: no pen is fitted, and a
    // set bit walks the BIOS into the LPRD/DRDY poll at F307C forever.
    //
    // Text GDC at 0x60/0x62, graphics GDC at 0xA0/0xA2. The even port is
    // status (read) and parameter (write); the odd-numbered one two up is the
    // read-back FIFO and the command port. Both watch the same raster, because
    // this core generates it in pc98_video_timing rather than in either GDC.
    wire gdc_m_cs = pc98_io_exact & ((address[7:0] == 8'h60) | (address[7:0] == 8'h62));
    wire gdc_s_cs = pc98_io_exact & ((address[7:0] == 8'hA0) | (address[7:0] == 8'hA2));

    wire [7:0] gdc_m_dout, gdc_s_dout;

    // The display registers are consumed below: the master's SAD/pitch/bend
    // drive pc98_text_render and pc98_text_rowbase, the slave's drive
    // pc98_gvram_display. One partition at SAD 0 is the regression shape --
    // it reduces to the fixed cell index the renderer had before.
    wire        gdc_m_disp_on, gdc_s_disp_on;
    wire [7:0]  gdc_m_pitch,   gdc_s_pitch;
    wire [15:0] gdc_m_sad [0:3], gdc_s_sad [0:3];
    wire [9:0]  gdc_m_len [0:3], gdc_s_len [0:3];
    // Row-unit partition boundaries for the text consumers -- np21w counts
    // the master's LEN in rasterlines, pc98_gdc divides by the row height.
    wire [5:0]  gdc_m_bend [0:2];
    wire [15:0] gdc_m_cur_addr,  gdc_s_cur_addr;
    wire [3:0]  gdc_m_cur_dot,   gdc_s_cur_dot;
    wire        gdc_m_cur_en,    gdc_s_cur_en;
    wire        gdc_m_cur_bl,    gdc_s_cur_bl;
    wire [4:0]  gdc_m_cur_top,   gdc_s_cur_top;
    wire [4:0]  gdc_m_cur_bot,   gdc_s_cur_bot;
    wire [4:0]  gdc_m_lrep;
    wire [5:0]  gdc_m_cur_rate,  gdc_s_cur_rate;
    wire [1:0]  gdc_m_zoom,      gdc_s_zoom;
    wire [4:0]  gdc_s_lrep;                  // slave CSRFORM LR (GRPH_LR)
    wire [9:0]  gdc_s_al;                    // slave SYNC AL field, raw
    wire [3:0]  gdc_s_pbyte;                 // per-partition LEN[14] pitch unit
    // SYNC VBP fields, one per GDC -- np21w's dispsync_renewalvertical puts
    // the larger-VBP plane that many rasterlines further down, so the two
    // deltas are the plane vertical offsets (both zero for the BIOS tables).
    wire [5:0]  gdc_m_vbp,   gdc_s_vbp;
    // The drawing-server plumbing: the two channels' handshakes and the
    // done-level synchronisers (the softcore writes the level; the rising
    // edge here retires the EXECUTE in the GDC).
    wire        gdc_m_draw_req, gdc_m_draw_busy, gdc_m_done_stb;
    wire        gdc_s_draw_req, gdc_s_draw_busy, gdc_s_done_stb;
    wire        gdc_m_draw_to,  gdc_s_draw_to;
    wire [7:0]  gdc_m_draw_op,  gdc_s_draw_op;
    wire [31:0] gdc_m_draw_snap [0:7];
    wire [31:0] gdc_s_draw_snap [0:7];

    logic [1:0] srv_done_s1 = 2'b00, srv_done_s2 = 2'b00, srv_done_s3 = 2'b00;
    always_ff @(posedge clock) begin
        srv_done_s1 <= gdc_srv_done_levels;
        srv_done_s2 <= srv_done_s1;
        srv_done_s3 <= srv_done_s2;
    end

    assign gdc_draw_req   = {gdc_s_draw_req,   gdc_m_draw_req};
    assign gdc_draw_busy  = {gdc_s_draw_busy,  gdc_m_draw_busy};
    assign gdc_draw_ops   = {gdc_s_draw_op,    gdc_m_draw_op};
    assign gdc_m_done_stb = srv_done_s2[0] & ~srv_done_s3[0];
    assign gdc_s_done_stb = srv_done_s2[1] & ~srv_done_s3[1];
    genvar dsg;
    generate
        for (dsg = 0; dsg < 8; dsg = dsg + 1) begin : g_dsnap
            assign gdc_draw_snaps[dsg*32 +: 32]      = gdc_m_draw_snap[dsg];
            assign gdc_draw_snaps[256 + dsg*32 +: 32] = gdc_s_draw_snap[dsg];
        end
    endgenerate

    pc98_gdc u_gdc_m (
        .clk(clock), .reset(reset),
        .cs(gdc_m_cs), .a1(address[1]),
        .io_read_n(io_read_n), .io_write_n(io_write_n),
        .data_in(internal_data_bus), .data_out(gdc_m_dout),
        .hblank(gdc_hb_q), .vsync(gdc_vp_q),
        .disp_on(gdc_m_disp_on), .pitch(gdc_m_pitch),
        .part_sad(gdc_m_sad), .part_len(gdc_m_len),
        .part_pbyte(),
        .part_bend(gdc_m_bend),
        .cursor_addr(gdc_m_cur_addr), .cursor_dot(gdc_m_cur_dot),
        .cursor_en(gdc_m_cur_en), .cursor_blink_en(gdc_m_cur_bl),
        .cursor_top(gdc_m_cur_top), .cursor_bottom(gdc_m_cur_bot),
        .cursor_rate(gdc_m_cur_rate), .zoom_disp(gdc_m_zoom),
        .line_rep(gdc_m_lrep), .vlines(), .vbp(gdc_m_vbp),
        .draw_req(gdc_m_draw_req), .draw_op(gdc_m_draw_op),
        .draw_busy(gdc_m_draw_busy), .draw_timeout(gdc_m_draw_to),
        .srv_done_stb(gdc_m_done_stb),
        .draw_snap(gdc_m_draw_snap)
    );

    pc98_gdc #(.MASTER(1'b0)) u_gdc_s (
        .clk(clock), .reset(reset),
        .cs(gdc_s_cs), .a1(address[1]),
        .io_read_n(io_read_n), .io_write_n(io_write_n),
        .data_in(internal_data_bus), .data_out(gdc_s_dout),
        .hblank(gdc_hb_q), .vsync(gdc_vp_q),
        .disp_on(gdc_s_disp_on), .pitch(gdc_s_pitch),
        .part_sad(gdc_s_sad), .part_len(gdc_s_len),
        .part_pbyte(gdc_s_pbyte),
        .part_bend(),
        .cursor_addr(gdc_s_cur_addr), .cursor_dot(gdc_s_cur_dot),
        .cursor_en(gdc_s_cur_en), .cursor_blink_en(gdc_s_cur_bl),
        .cursor_top(gdc_s_cur_top), .cursor_bottom(gdc_s_cur_bot),
        .cursor_rate(gdc_s_cur_rate), .zoom_disp(gdc_s_zoom),
        .line_rep(gdc_s_lrep), .vlines(gdc_s_al), .vbp(gdc_s_vbp),
        .draw_req(gdc_s_draw_req), .draw_op(gdc_s_draw_op),
        .draw_busy(gdc_s_draw_busy), .draw_timeout(gdc_s_draw_to),
        .srv_done_stb(gdc_s_done_stb),
        .draw_snap(gdc_s_draw_snap)
    );

    wire       gdc_stat_read = (gdc_m_cs | gdc_s_cs) & ~io_read_n;
    wire [7:0] gdc_status    = gdc_m_cs ? gdc_m_dout : gdc_s_dout;

    assign gdc_draw_to = {gdc_s_draw_to, gdc_m_draw_to};

    // The guest-visible "GRCG/EGC present" bit: the ITF probe ORs 40h into
    // 0000:054D only after its tile-fill readback matches (trace F81F12).
    // Software like egcview keys off that flag, so latch the write that
    // sets it -- probe slot 0x32 reports detection without a display.
    // The probe is the only reader, so the detector itself is JTAG-build
    // only and ties off otherwise.
`ifdef PC98_JTAG
    logic egc_flag_seen;
    always_ff @(posedge clock, posedge reset) begin
        if (reset) egc_flag_seen <= 1'b0;
        else if (~memory_write_n & ~address_enable_n
                 & (address == 20'h0054D) & internal_data_bus[6])
            egc_flag_seen <= 1'b1;
    end
    assign dbg_egc_flag = egc_flag_seen;
`else
    assign dbg_egc_flag = 1'b0;
`endif
    assign dbg_sysport = pc98_sysport_c;
    // np21w gdc_i68/gdc_i6a: the mode flip-flops read back -- save/restore
    // code (TSRs, mode switches) depends on seeing what it wrote.
    wire       gdc_mode_read = (mode68_select | mode6a_select) & ~io_read_n;

    // ------------------------------------------------- system port stubs
    //
    // 0x35 is the 8255's port C on a PC-98, and the BIOS reads it on its second
    // instruction: FD809 is IN AL,35h / TEST AL,80h / JNZ. Bits 7 and 5 have to
    // read 1 or it branches away before it has done anything. The 8255 here is
    // a real chip with its port C pins tied off, so the read is answered
    // directly rather than by inventing pin values for it.
    //
    // 0x42 is the printer side of 0x40-0x4F; the ITF trace has it tested for
    // bit 1 clear. Zero satisfies that and claims nothing else.
    // 0x31 is DIP switch 2 (np21w's default set is 3E E3 7B; the E3 is this
    // port). Bit 0 set is the boot order: the ROM goes straight to int 1E and
    // skips IVT[1F]'s D800:2A00, an entry for a BASIC option-ROM card nothing
    // here has. Bit 4 CLEAR tells the ROM NOT to re-initialise the memory
    // switch at A3FE0 -- on a real machine that is battery-backed VRAM, and
    // np21w keeps the bit clear because it pre-writes the switch bytes itself
    // at every reset. pc98_tvram does the same now (it pre-seeds
    // {48 05 04 08 01 00 00 6E} on reset and drops guest writes to those
    // cells), so the bit must be clear here too: the ROM's own writer tops
    // out at A3FEA=2 (512 KB class) where a 640 KB machine carries 4.
    //
    // This port used to answer 0x10 -- bit 4 SET, "please initialise" -- for
    // the opposite reason: the tvram came up empty and the ROM was the only
    // writer. With the pre-seed in place that answer would now fight it, and
    // MEMORY 128KB OK on a 640 KB machine was the old result anyway.
    // 0x35, the system port's port-C latch -- and the shutdown flag.
    //
    // Bit 7 is what the ITF reads at F805B to tell a power-on from a return
    // from OUT 0F0h: set means cold boot, clear means "restore SS:SP from
    // 0000:0404 and RETF". It clears the bit through the 8255's bit
    // set/reset -- out 37h, 0Eh -- just before asking for the reset.
    //
    // A constant A0 could never carry that: the flag has to be written and
    // read back. So the latch lives here, resetting to F9 and answering both
    // the whole-byte write at 0x35 and the single-bit write at 0x37 (np21w
    // io/sysport.c, sysp_o35 and sysp_o37, as a behaviour reference). Note
    // that a MODE word -- anything with a bit set in the top nibble -- leaves
    // it alone; only the bit set/reset form touches it.
    logic [7:0] pc98_sysport_c;
    logic       sysp_prev_wr_n;
    logic [7:0] sysp_wr_data;
    wire sysport_37_select = pc98_io_exact & (address[7:0] == 8'h37);
    wire sysp_addr_35 = ~address_enable_n & (address[15:8] == 8'h00)
                      & (address[7:0] == 8'h35);
    wire sysp_addr_37 = ~address_enable_n & (address[15:8] == 8'h00)
                      & (address[7:0] == 8'h37);

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            pc98_sysport_c <= 8'hF9;
            sysp_prev_wr_n <= 1'b1;
            sysp_wr_data   <= 8'h00;
        end else begin
            sysp_prev_wr_n <= io_write_n;
            if ((sysport_35_select | sysport_37_select) & ~io_write_n)
                sysp_wr_data <= internal_data_bus;
            if (io_write_n & ~sysp_prev_wr_n) begin
                if (sysp_addr_35)
                    pc98_sysport_c <= sysp_wr_data;
                else if (sysp_addr_37 && (sysp_wr_data[7:4] == 4'h0))
                    pc98_sysport_c[sysp_wr_data[3:1]] <= sysp_wr_data[0];
            end
        end
    end

    wire sysport_31_select = pc98_io_exact & (address[7:0] == 8'h31);
    wire sysport_35_select = pc98_io_exact & (address[7:0] == 8'h35);
    wire sysport_42_select = pc98_io_exact & (address[7:0] == 8'h42);

    // 0x33, the 8255's port B: bit 3 an inverted DIP, bits 7-5 the RS-232C
    // modem lines, bit 0 the calendar clock -- uPD4990's cdat, the serial
    // data line the BIOS clocks 48 bits out of (FD80's 0x15D3C loop issues
    // the uPD4990 read command at 0x20 and samples THIS bit eight times per
    // byte, six bytes: the date). np21w answers bit3 | rs232c_stat()&0xe0 |
    // uPD4990.cdat; with the stock dip set (3E -> bit3=1), no modem (0) and
    // a resting clock line (0) that is 0x08. The port used to be unmodelled
    // here and read as open-bus FF -- every date bit 1, a calendar no real
    // chip produces -- and the BIOS sat validating it forever with LIVE
    // dancing on the work buffer and the drive probe never advancing.
    wire sysport_33_select = pc98_io_exact & (address[7:0] == 8'h33);

    // The calendar chip's command port: every write is one STB/CLK/DATA
    // phase, latched while the cycle is live and strobed at its end -- the
    // same shape the memory-switch writer below uses.
    wire sysport_20_wlevel = pc98_io_exact & (address[7:0] == 8'h20)
                           & ~io_write_n;
    logic       upd4990_wr_stb = 1'b0;
    logic       upd4990_wr_lvl_q = 1'b0;
    logic [7:0] upd4990_wr_data = 8'h00;
    logic       upd4990_cdat;
    always_ff @(posedge clock or posedge reset) begin
        if (reset) begin
            upd4990_wr_lvl_q <= 1'b0;
            upd4990_wr_stb   <= 1'b0;
            upd4990_wr_data  <= 8'h00;
        end else begin
            upd4990_wr_lvl_q <= sysport_20_wlevel;
            upd4990_wr_stb   <=  upd4990_wr_lvl_q & ~sysport_20_wlevel;
            if (sysport_20_wlevel)
                upd4990_wr_data <= internal_data_bus;
        end
    end
    pc98_upd4990 u_upd4990 (
        .clk      (clock),
        .rst      (reset),
        .wr_stb   (upd4990_wr_stb),
        .wr_data  (upd4990_wr_data),
        .time_in  (rtc_time),
        .cdat     (upd4990_cdat)
    );
    wire sysport_read      = (sysport_31_select | sysport_33_select
                            | sysport_35_select | sysport_42_select) & ~io_read_n;

    // ---- gate A20 -- the CPU control pair at 0xF0/0xF2 (np21w io/cpuio.c).
    //
    // cpuio_bind attaches an eight-entry table at 0x00F0 with mask 0x0CF1,
    // so only the even addresses decode. Of the eight, the 286 build fills
    // exactly these:
    //
    //   OUT 0F0h  gate A20 OFF and reset the CPU   (cpuio_of0)
    //   OUT 0F2h  gate A20 ON                      (cpuio_of2)
    //   IN  0F0h  sound detect                     (cpuio_if0)
    //   IN  0F2h  A20 status                       (cpuio_if2)
    //
    // The reset half of OUT 0F0h is core_top's f0_port_write ->
    // soft_reset_cpu; this block owns the A20 half. np21w drops the gate in
    // the same write handler that asks for the reset -- so the flag cannot
    // live on reset_chipset, which OUT 0F0h deliberately does NOT pulse --
    // and it must clear on this write even though the CPU is the only thing
    // that restarts. Power-on state is MASKED (np21w i286c/i286c.c:178,
    // I286_ADRSMASK = 0xfffff).
    //
    // IN 0F2h is cpuio_if2's `0xFF - ((CPU_ADRSMASK >> 20) & 1)`: FEh with
    // the gate open, FFh masked -- bit 0 low means A20 enabled, and drivers
    // that enable the gate poll exactly that bit to confirm it took.
    //
    // IN 0F0h answers cpuio_if0's non-AMD-98 branch, 0x00 (an AMD-98 would
    // read 0x18; this machine is OPNA). Claiming it matters: left open the
    // port reads 0xFF, whose bits 3 and 4 are the AMD-98 signature software
    // probes for.
    //
    // The mask itself needs no address path. np21w applies CPU_ADRSMASK
    // inside cpumem on every CPU access, but here the CPU's cpu_adr_o is 20
    // bits and every downstream port -- ad_out, the Chipset address, RAM's
    // -- is [19:0]: the bus can never carry bit 20 at all, so "masked" is
    // the only behaviour the memory path can express in EITHER state, and
    // the flag is what software actually observes. (HMA software would
    // additionally need RAM at 0x100000, which this machine does not fit:
    // pc98_sdram_map.svh tops the guest space at 0xFFFFF.)
    //
    // 0xF6, the data-driven gate, is IA32-only in np21w's cpuio table --
    // this is a 286-class machine, so the port is left unclaimed.
    logic       a20_en;
    wire a20_f0_sel = ~address_enable_n & (address[15:8] == 8'h00)
                    & (address[7:0] == 8'hF0);
    wire a20_f2_sel = ~address_enable_n & (address[15:8] == 8'h00)
                    & (address[7:0] == 8'hF2);

    always_ff @(posedge clock or posedge reset) begin
        if (reset)
            a20_en <= 1'b0;
        // Apply at the end of the write strobe, when the latched address
        // names the port actually written -- the address sweep through F0
        // while ALE is still open cannot reach here (the strobe has not
        // fallen yet), which is the same qualification core_top gives the
        // write before it pulses soft_reset_cpu.
        else if (io_write_n & ~prev_io_write_n) begin
            if (a20_f0_sel)      a20_en <= 1'b0;
            else if (a20_f2_sel) a20_en <= 1'b1;
        end
    end

    wire a20_f0_read = pc98_io_exact & (address[7:0] == 8'hF0) & ~io_read_n;
    wire a20_f2_read = pc98_io_exact & (address[7:0] == 8'hF2) & ~io_read_n;
    wire cpuif_read  = a20_f0_read | a20_f2_read;
    wire [7:0] cpuif_data = a20_f2_read ? {7'b1111111, ~a20_en} : 8'h00;

    // ---- ARTIC -- the relative counter at 0x5C-0x5F (np21w io/artic.c).
    //
    // A free-running 24-bit counter the guest reads for elapsed time:
    // np21w derives it as CPU_clocks*2/mul with mul=16, which lands on
    // 2457600*2/16 = 307.2 kHz -- a fixed-rate counter that does not scale
    // with the CPU speed setting. The accumulator below ticks 307/42950 of
    // the 42.95 MHz clock per cycle, giving
    // exactly 307.2 kHz -- the chip runs off its own 2.4576 MHz crystal /8
    // (np21w io/artic.c: 2*baseclock/16 with baseclock 2457600; the host
    // CPU's speed setting does not scale it). Reads: 0x5C = byte 0,
    // 0x5D/0x5E = byte 1, 0x5F = byte 2; the 0x5F write only costs time on
    // the real chip, so it is left unclaimed. Games that pace their main
    // loop off 0x5D (DEPTH.EXE polls it ~96 sites deep) hang at the title
    // screen when it never advances.
    logic [23:0] artic_cnt;
    logic [15:0] artic_acc;
    always_ff @(posedge clock) begin
        if (reset) begin
            artic_cnt <= 24'd0;
            artic_acc <= 16'd0;
        end
        else if (artic_acc + 16'd307 >= 16'd42950) begin
            artic_acc <= artic_acc + 16'd307 - 16'd42950;
            artic_cnt <= artic_cnt + 24'd1;
        end
        else
            artic_acc <= artic_acc + 16'd307;
    end
    wire       artic_sel  = pc98_io & (address[7:2] == 6'b010111);
    // A word read is two byte cycles here and one sample in np21w (artic_r16):
    // the odd byte right after an even one comes from the even one's sample.
    logic [23:0] artic_smp;
    logic  [6:0] artic_age;
    wire         artic_rd = artic_sel & ~io_read_n;
    logic        artic_rd_q;
    always_ff @(posedge clock) begin
        artic_rd_q <= artic_rd;
        if (reset)                                    artic_age <= 7'd0;
        else if (artic_rd & ~artic_rd_q & ~address[0]) begin
            artic_smp <= artic_cnt;
            artic_age <= 7'd127;
        end
        else if (artic_rd)                            artic_age <= artic_age;
        else if (artic_age != 7'd0)                   artic_age <= artic_age - 7'd1;
    end
    wire [23:0] artic_val = (artic_rd_q & ~address[0]) | (address[0] & (artic_age != 7'd0))
                          ? artic_smp : artic_cnt;
    wire [7:0] artic_data = address[1]
                          ? (address[0] ? artic_val[23:16] : artic_val[15:8])
                          : (address[0] ? artic_val[15:8]  : artic_val[7:0]);
    // 0x42 bit 1: 1 = "V30-class CPU", 0 = "286-class" (np21w printif.c
    // prt_i42: base 0x84, +0x20 at 8 MHz, +dip bits, +0x02 when V30).
    //
    // The port answers 8'h02 -- bit1 set, V30 class. The 286 presentation
    // experiment (8'h84 -- bit1 clear -- plus an 0F 01 NOP-stub) was tried
    // and walked back: bit1=0 makes the ITF run its 286-detection probe at
    // F8B95, which does rep stosw fills of [0:8000], sidt/sgdt stores to
    // [0:9000] and a repe scasw compare over four passes. That needs real
    // descriptor registers, MSW and #GP -- a CPU-core project, not a stub:
    // with the stub the first pass mismatches and the fail path is
    // out 0x37,0x0B -> out 0xF0 = a soft RESET (proved in sim + hardware:
    // "640KB OK" then a boot loop). The 0F 01 NOP-consume microcode stays
    // (dead on the V30 path, harmless); a genuine 286 instruction still
    // traps through INVOP/INTD and the pc_hist freeze names it.
    //
    // CPU_286 (core_top, with z86's PM286 protected mode) answers 8'h00:
    // the 286 class. The ITF's self-test at F8B9E is skipped by core_top's
    // loader patch (jz F8B9E -> jz +0, into the jmp F8FA2 the V30 path
    // takes), and F8FA2's protected-mode memory check then counts the
    // extended memory. The BIOS DOES read bit 1 (the old note here said it
    // did not): FD8B1 points vector 10h at 0936h for a 286, FDA21/FDC4A let
    // INT 1Fh AH=90h/91h (the protected-mode block move) run instead of
    // returning CF=1, and FFEBD scans 04D0h for D7/D9 boards with a delay.
    //
    // The other bits are np21w's (io/printif.c prt_i42, lines 118-154):
    //   0x84 always -- bit 7, and bit 2 = printer not BUSY (it only drops
    //        for a moment after a strobe);
    //   0x20 CPUMODE_8MHZ -- clear: this machine is the 2.4576 MHz / 10 MHz
    //        line (the ARTIC runs at 307.2 kHz);
    //   0x10 dipsw[0] bit 2 (SW1-3) -- np21w's default DIP SW1 is 3Eh, so
    //        set; clear makes the ITF switch the display to plasma (F824E:
    //        OUT 6Ah,41h) and Lord Monarch default to its 8-tone LCD palette;
    //   0x08 dipsw[0] bit 7 (SW1-8) -- clear (3Eh);
    //   0x02 V30 only.
    // So 94h for the 286, which np21w answers too. The BIOS/ITF readers of
    // bits other than 1: F8170/F82B0 (bit 3), F8569/F864E/F92D7 (bit 5),
    // F949B (bits 7, 6 -> 0501h bits 5, 4: 0501h = 20h as np21w's own BIOS
    // writes it), FD8FF (bit 3), FD94D/FF42F (bit 0), FE03C (bit 2, the
    // printer status). It answered 00h before, so 0501h bit 5, the printer
    // "ready" bit and the plasma OUT are what changed.
    // 0x31 = 0xE3. The detour through 0x12 is worth recording.
    //
    // When 0xE3 first went in, the Pocket's screen went completely blank and
    // this value was the obvious suspect, so it was walked back to 0x12 --
    // 0x10's bits plus bit 1, with bit 4 SET so the ITF initialises the
    // memory switch itself. The screen stayed blank, and the real cause
    // turned out to be the keyboard 8251 claiming ports 0x41/0x43. With that
    // gated off the picture came back -- and said MEMORY SWITCH ERROR,
    // because bit 4 set asks the ROM to write a switch that pc98_tvram
    // write-protects: the ITF's initialisation is swallowed and the readback
    // disagrees with what it just wrote.
    //
    // So bit 4 stays CLEAR, which is what it was always for: the switch is
    // the tvram's to hold, pre-seeded at reset, not the ROM's to rewrite.
    // Bit 0 is boot-first (int 1E, skip IVT[1F]) and bit 1 skips the
    // protected-mode block described above.
    // The byte itself now comes from the softcore's settings composition
    // (cfg_dipsw2); its default is still 0xE3.
    wire [7:0] sysport_data = sysport_35_select ? pc98_sysport_c
                            : sysport_31_select ? cfg_dipsw2
                            : sysport_33_select ? (8'h08 | {7'd0, upd4990_cdat})
                            : sysport_42_select ? (CPU_286 ? 8'h94 : 8'h96)
                            :                     8'h00;

    // ------------------------------------------------- keyboard 8251
    //
    // 0x41 data / 0x43 status+command: the keyboard's 8251. The chip model
    // itself -- np21w's io/serial.c semantics, the break-edge reset, the 0x60
    // answer and its timing against the ITF's poll window -- lives in
    // pc98_kbd_8251.sv with the full derivation; here it is only decoded and
    // wired. Note the decode is exact and 0x73 is NOT claimed: 0x73 is the
    // beep data port (np21w pit_o73), and the ITF's no-keyboard path programs
    // it twice -- arming ACKs there is what blanked the Pocket's screen.
    wire kbd_data_select = pc98_io_exact & (address[7:0] == 8'h41);
    wire kbd_stat_select = pc98_io_exact & (address[7:0] == 8'h43);

    logic       kbd8251_read_select;
    logic [7:0] kbd8251_read_data;

    pc98_kbd_8251 u_pc98_kbd_8251 (
        .clock              (clock),
        .reset              (reset),
        .ctrl_write_strobe  (kbd_stat_select & ~io_write_n),
        .data_read_strobe   (kbd_data_select & ~io_read_n),
        .stat_read_strobe   (kbd_stat_select & ~io_read_n),
        .data_in            (internal_data_bus),
        .key_stb            (pc98_key_stb),
        .key_byte           (pc98_key_byte),
        .read_select        (kbd8251_read_select),
        .read_data          (kbd8251_read_data),
        .irq                (kbd8251_irq)
    );

    // ------------------------------------------------- bus mouse
    //
    // The second 8255 at 0x7FD9-0x7FDF (odd ports, low nibble 9/B/D/F) plus
    // the interrupt-timing write at 0xBFDB -- np21w io/mouseif.c.
    // Full 16-bit decode: these sit above the
    // classic pc98_io window, so they are matched on the whole address word
    // rather than pc98_io_exact. The movement/button stream is the shared
    // dock+gamepad source that also feeds the COM1 serial mouse. The
    // interrupt is slave IRQ13, bit 5 of the slave's request vector.
    wire bm_cs     = iorq & ~address_enable_n
                   & (address[15:4] == 12'h7FD) & address[3] & address[0];
    wire bm_tmr_cs = iorq & ~address_enable_n & (address[15:0] == 16'hBFDB);

    pc98_busmouse #(.clk_rate(clk_rate)) u_pc98_busmouse (
        .clk          (clock),
        .rst          (reset),
        .cs           (bm_cs),
        .sel          (address[2:1]),
        .wr           (~io_write_n),
        .rd           (~io_read_n),
        .tmr_cs       (bm_tmr_cs),
        .din          (internal_data_bus),
        .dout         (busmouse_read_data),
        .read_select  (busmouse_read_select),
        .irq          (busmouse_irq),
        .m_dx         (mouse_dx),
        .m_dy         (mouse_dy),
        .m_ev         (mouse_ev),
        .m_btn        (mouse_btn)
    );



    wire [7:0] pc98_font_row;      // driven by the row buffer below
    wire [6:0] pc98_font_cell;
    wire [3:0] pc98_font_line;
    wire       pc98_font_alt, pc98_font_ahead;
    wire [2:0] pc98_grb;
    wire       pc98_pixel, pc98_kanji_seen;

    // The master GDC's display registers, carried into the pixel domain.
    //
    // TAKEN AT VSYNC, not synchronised bit by bit. gdc_pitch and gdc_sad are
    // multi-bit and the guest writes them a byte at a time, so a two-flop
    // synchroniser would eventually hand the renderer half of one value and
    // half of the next -- a torn start address is a screen that jumps. Real
    // hardware latches these at the frame boundary and so does this, which
    // also means a program that writes them mid-frame sees the change on the
    // next one, as it would on the machine.
    //
    // The moment is line 424, late in the vertical blank: a program that waits
    // for VSYNC (lines 407-414) and then scrolls is in time for the next
    // picture. The glyph row buffer fetches from the same copy, and refetches
    // row 0 right after it, so characters and attributes always agree.
    localparam [9:0] SNAP_LINE = 10'd424;
    wire pc98_frame_snap = (pc98_v == SNAP_LINE) & (pc98_h == 10'd0);
    //
    // gdc_on is one bit and is synchronised plainly; the renderer falls back
    // to 80 columns from cell 0 while it is low, which is the picture that
    // works today.
    logic gdc_on_s1, gdc_on_px;
    logic gdc_s_on_s1, gdc_s_on_px;
    logic pc98_vs_s1, pc98_vs_px, pc98_vs_px_d;
    logic [7:0]  gdc_pitch_px;
    logic [15:0] gdc_sad_px [0:3];
    logic [5:0]  gdc_bend_px [0:2];
    logic [5:0]  gdc_vbp_m_px, gdc_vbp_s_px;
    logic [15:0] gdc_cur_addr_px;
    logic [4:0]  gdc_cur_top_px, gdc_cur_bot_px;
    logic        gdc_wide_px, gdc_sg_px;
    logic gdc_cur_en_s1, gdc_cur_en_px;
    logic gdc_cur_bl_s1, gdc_cur_bl_px;
    logic [4:0] crtc_bl_px = 5'h0F, crtc_cl_px = 5'h10;
    logic [4:0] crtc_pl_px = 5'd0;
    logic [4:0] gdc_lrep_px = 5'h0F;
    logic [4:0] crtc_b [0:5];     // the CRTC file -- written at 0x70-0x7A below

    always_ff @(posedge clk_pc98_dot) begin
        gdc_on_s1  <= gdc_m_disp_on;  gdc_on_px  <= gdc_on_s1;
        gdc_s_on_s1 <= gdc_s_disp_on; gdc_s_on_px <= gdc_s_on_s1;
        pc98_vs_s1 <= pc98_vs;        pc98_vs_px <= pc98_vs_s1;
        pc98_vs_px_d <= pc98_vs_px;
        gdc_cur_en_s1 <= gdc_m_cur_en; gdc_cur_en_px <= gdc_cur_en_s1;
        gdc_cur_bl_s1 <= gdc_m_cur_bl; gdc_cur_bl_px <= gdc_cur_bl_s1;
        if (pc98_frame_snap) begin
            gdc_pitch_px <= gdc_m_pitch;
            // All four PRAM partitions, sampled like the rest so a mid-frame
            // SCROLL rewrite tears at most the frame it lands in
            // (pc98_text_part.svh walks them -- split screens reach the
            // renderer as {SAD,bend} quartets, not one start address).
            gdc_sad_px   <= gdc_m_sad;
            gdc_bend_px  <= gdc_m_bend;
            // The SYNC VBP pair rides in with the rest: a mid-frame SYNC
            // rewrite moves the planes from the next frame, not mid-line.
            gdc_vbp_m_px <= gdc_m_vbp;
            gdc_vbp_s_px <= gdc_s_vbp;
            gdc_cur_addr_px <= gdc_m_cur_addr;
            gdc_cur_top_px  <= gdc_m_cur_top;
            gdc_cur_bot_px  <= gdc_m_cur_bot;
            // The 40-column switch, sampled the same way: a mode flip mid-frame
            // would only tear one frame's worth of columns.
            gdc_wide_px     <= pc98_mode1[2];
            gdc_sg_px       <= pc98_mode1[0];
            // CRTC cell geometry -- pl is the topline offset, bl/cl the
            // font window; the row pitch itself is the master GDC's
            // CSRFORM raster count (line_rep), np21w maketext.c's TEXT_LR.
            crtc_pl_px      <= crtc_b[0];
            crtc_bl_px      <= crtc_b[1];
            crtc_cl_px      <= crtc_b[2];
            gdc_lrep_px     <= gdc_m_lrep;
        end
    end

    // np21w dispsync_renewalvertical: the plane whose SYNC carries the
    // larger VBP starts (own - other) rasterlines further down; the other
    // plane's offset is zero. Both zero for every BIOS table, so the
    // everyday picture is unchanged.
    wire [5:0] gdc_tshift_px = (gdc_vbp_m_px > gdc_vbp_s_px)
                            ? gdc_vbp_m_px - gdc_vbp_s_px : 6'd0;
    wire [5:0] gdc_gshift_px = (gdc_vbp_s_px > gdc_vbp_m_px)
                            ? gdc_vbp_s_px - gdc_vbp_m_px : 6'd0;

    pc98_text_render u_pc98_text (
        .clk(clk_pc98_dot), .pix_ce(1'b1), .vshift(gdc_tshift_px),
        .gdc_on(gdc_on_px), .gdc_pitch(gdc_pitch_px),
        .gdc_sad(gdc_sad_px), .gdc_bend(gdc_bend_px),
        .wide(gdc_wide_px), .sg_mode(gdc_sg_px), .crtc_pl(crtc_pl_px),
        .crtc_bl(crtc_bl_px), .crtc_cl(crtc_cl_px), .line_rep(gdc_lrep_px),
        .cur_addr(gdc_cur_addr_px), .cur_en(gdc_cur_en_px),
        .cur_blink(gdc_cur_bl_px),
        .cur_top(gdc_cur_top_px), .cur_bot(gdc_cur_bot_px),
        .hcount(pc98_h), .vcount(pc98_v), .blink_on(pc98_blink),
        .tv_cell(tvram_vid_cell_w), .tv_attr(tvram_vid_attr),
        .font_cell(pc98_font_cell), .font_line(pc98_font_line),
        .font_alt(pc98_font_alt), .font_ahead(pc98_font_ahead),
        .font_row(pc98_font_row),
        .grb(pc98_grb), .pixel(pc98_pixel),
        .txt_row_tick(txt_row_tick), .txt_next_row(txt_next_row)
    );

    // The graphics half of the picture: the slave GDC's planes, fetched a
    // line ahead over the SDRAM controller's port D and shifted out a dot
    // behind the raster -- see pc98_gvram_display for the pipeline, whose
    // +1 rd_clk offset is why the composite below delays the text pixel.
    wire [3:0] gfx_dot_w;

    pc98_gvram_display u_gvram_disp (
        .clk(clock), .rst(reset),
        .rd_clk(clk_pc98_dot),
        .hcount(pc98_h), .vcount(pc98_v),
        .disp_on(gdc_s_on_px),
        .disp_page(gvram_disp_page),
        .analog_mode(pc98_analog),
        .pitch(gdc_s_pitch),
        .mhz5(&gdc_clk),
        .dbl(gdc_s_dbl), .lrep(gdc_s_lrep),
        .part_sad(gdc_s_sad), .part_len(gdc_s_len),
        .part_pbyte(gdc_s_pbyte), .vshift(gdc_gshift_px),
        .p_req(gv_rd_req), .p_addr(gv_rd_addr), .p_len(gv_rd_len),
        .p_ack(gv_rd_ack), .p_rvalid(gv_rd_valid), .p_rdata(gv_rd_data),
        .p_done(gv_rd_done),
        .gfx_dot(gfx_dot_w),
        .dbg(dbg_gvdisp),
        .dbg_band(dbg_gvband)
    );

    // The layer also stays dark until the machine has written a graphics
    // window since reset. SDRAM powers up (and survives a guest reset) with
    // whatever bytes were last there; a BIOS or loader that starts the slave
    // display before clearing it would otherwise flash that garbage under the
    // text. First write through any plane window -- plain, GRCG or EGC --
    // turns it on, the same moment real software has something to show.
    logic gv_wrote;
    always_ff @(posedge clock) begin
        if (reset)
            gv_wrote <= 1'b0;
        else if (~iorq & ~memory_write_n
              && ((address[19:15] == 5'b10101)           // A8000-AFFFF
               || (address[19:16] == 4'hB)               // B0000-BFFFF
               || (pc98_analog && address[19:15] == 5'b11100))) // E0000
            gv_wrote <= 1'b1;
        else if (gdc_s_draw_req)                     // the GDC draws there too
            gv_wrote <= 1'b1;
    end
    logic gv_wrote_s1, gv_wrote_px;
    always_ff @(posedge clk_pc98_dot) begin
        gv_wrote_s1 <= gv_wrote;
        gv_wrote_px <= gv_wrote_s1;
    end
    wire [3:0] gfx_idx = gfx_dot_w;

    // ------------------------------------------------- glyphs, out of SDRAM
    //
    // The ANK font in BRAM covers 256 characters; the kanji is 282 KB and
    // lives in SDRAM. Rather than two sources in the renderer, EVERY glyph now
    // comes through the row buffer, which fetches a text row's worth at a time
    // over the controller's second port.
    //
    // The fill runs on the chipset clock -- that is where the TVRAM and the
    // SDRAM port are -- and the renderer reads on the dot clock, so the start
    // of a row crosses domains as a toggle rather than a synchronised pulse
    // (pulse_cdc).
    wire       pc98_row_fill;
    wire       pc98_fill_busy;

    // One pulse at the top of each text row, on the dot clock: line 0 of the
    // cell, first dot. The renderer owns the cadence now -- its raster/row
    // counters track the CRTC's cell pitch, so the tick and the row index it
    // hands out stay right when the BIOS picks a 20-line mode.
    // The row FETCHED is the NEXT one, because the buffer is double-buffered
    // and the renderer is reading the row being displayed.
    wire       txt_row_tick;
    wire [5:0] txt_next_row;
    // The row index and the half to fill are held here, a dot ahead of the
    // pulse. Row 0, first fetched during the last row of the frame before, is
    // fetched again into the same half once the frame snapshot is taken.
    //
    // The renderer reads the half NOT being filled -- except in the last
    // character time before a new row, when it already fetches that row's
    // first cell and the halves have not changed over yet.
    logic       pc98_fill_bank = 1'b0;
    logic [5:0] pc98_fill_row  = 6'd0;
    logic       pc98_row_start = 1'b0;
    wire        pc98_refill = (pc98_v == SNAP_LINE) & (pc98_h == 10'd2);
    always_ff @(posedge clk_pc98_dot) begin
        pc98_row_start <= txt_row_tick | pc98_refill;
        if (txt_row_tick) begin
            pc98_fill_bank <= ~pc98_fill_bank;
            pc98_fill_row  <= txt_next_row;
        end else if (pc98_refill)
            pc98_fill_row  <= 6'd0;
    end
    wire pc98_read_bank = pc98_font_ahead ? pc98_fill_bank : ~pc98_fill_bank;

    pulse_cdc u_pc98_rowsync (
        .src_clk(clk_pc98_dot), .src_rst(reset), .src_pulse(pc98_row_start),
        .src_busy(),
        .dst_clk(clock), .dst_rst(reset), .dst_pulse(pc98_row_fill)
    );

    // LOW12(SAD + row*PITCH) for the row being fetched; falls back to row*80
    // while the master GDC is unprogrammed.
    wire [11:0] pc98_row_base;
    pc98_text_rowbase u_pc98_text_rowbase (
        .gdc_on(gdc_on_px), .gdc_pitch(gdc_pitch_px),
        .gdc_sad(gdc_sad_px), .gdc_bend(gdc_bend_px),
        .row(pc98_fill_row), .base(pc98_row_base)
    );

    wire        pc98_f_req, pc98_f_busy, pc98_f_valid;
    wire [19:0] pc98_f_addr;
    wire  [7:0] pc98_f_data;
    wire  [7:0] pc98_ank_code;
    wire  [3:0] pc98_ank_line;
    wire  [7:0] pc98_ank_row;

    // ------------------------------------------------ GDC mode (port 0x68)
    //
    // The mode flip-flops the BIOS drives around its CRT and CG-window
    // sequences -- see pc98_gdc_mode1's header for the ROM measurements. Bit
    // 5 decides whether a cell's high byte can make it a kanji at all, and
    // the POST's own printer (FE0F0) stores single bytes into the code plane
    // and never clears that high byte, so the machine HAS to be able to
    // honour the "all cells ANK" mode the same way np21w's gdc_restorekacmode
    // does. Same trailing-edge shape as the system port above it: address and
    // command do not change together, and a mode flip taken from a glitched
    // sweep through 0x68 would change every cell's width.
    wire  mode68_select = pc98_io_exact & (address[7:0] == 8'h68);
    wire  mode68_addr   = ~address_enable_n & (address[15:8] == 8'h00)
                        & (address[7:0] == 8'h68);
    logic       mode68_prev_wr_n;
    logic [7:0] mode68_data;

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            mode68_prev_wr_n <= 1'b1;
            mode68_data      <= 8'h00;
        end else begin
            mode68_prev_wr_n <= io_write_n;
            if (mode68_select & ~io_write_n)
                mode68_data <= internal_data_bus;
        end
    end

    wire mode68_wr = io_write_n & ~mode68_prev_wr_n & mode68_addr;

    // Port 0x6A, the same bit set/reset shape as 0x68 and for the same reason:
    // its bit 0 is sixteen-colour mode, which MOVES THE MEMORY MAP by bringing
    // the fourth graphics plane at E0000-E7FFF into existence.
    wire  mode6a_select = pc98_io_exact & (address[7:0] == 8'h6A);
    wire  mode6a_addr   = ~address_enable_n & (address[15:8] == 8'h00)
                        & (address[7:0] == 8'h6A);
    logic       mode6a_prev_wr_n;
    logic [7:0] mode6a_data;

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            mode6a_prev_wr_n <= 1'b1;
            mode6a_data      <= 8'h00;
        end else begin
            mode6a_prev_wr_n <= io_write_n;
            if (mode6a_select & ~io_write_n)
                mode6a_data <= internal_data_bus;
        end
    end

    wire mode6a_wr = io_write_n & ~mode6a_prev_wr_n & mode6a_addr;

    logic [7:0] mode2_q;
    logic [1:0] gdc_clk;
    logic       egc_prev_wr_n;

    pc98_gdc_mode2 u_gdc_mode2 (
        .clk            (clock),
        .rst            (reset),
        .wr             (mode6a_wr),
        .d              (mode6a_data),
        // This core has the four planes, so it admits to the hardware. The
        // input exists so that is a decision rather than an assumption.
        .analog_capable (1'b1),
        .mode2          (mode2_q),
        .gdc_clk        (gdc_clk),
        .analog         (pc98_analog),
        .egc_on         (egc_active)
    );

    // Ports 0xA4/0xA6: the display and access page bits (np21w gdc_oa4/
    // gdc_oa6 -- gdcs.disp and gdcs.access). The access bit banks every
    // graphics window between the two 640x400 pages, and pc98_gvram_seq
    // consumes it; the display bit is the graphics raster's to consume.
    wire pg_a4_cs = pc98_io_exact & (address[7:0] == 8'hA4);
    wire pg_a6_cs = pc98_io_exact & (address[7:0] == 8'hA6);

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            gvram_disp_page   <= 1'b0;
            gvram_access_page <= 1'b0;
        end else begin
            if (pg_a4_cs & ~io_write_n) gvram_disp_page   <= internal_data_bus[0];
            if (pg_a6_cs & ~io_write_n) gvram_access_page <= internal_data_bus[0];
        end
    end

    // Ports 0xA8-0xAE: the analogue palette. 0xA8 takes the slot index, then
    // 0xAA/0xAC/0xAE take green, red and blue nibbles for it -- the order the
    // BIOS itself programs at F803FC (see the ITF analysis notes (not published)). Sixteen
    // colours of 256 shades. On a 9801 they are write-only; reads stay 0xFF.
    //
    // In digital eight-colour mode the same ports are a separate register set
    // (np21w's degpal): each byte holds two GRB colours, for index n in the
    // high nibble and n+4 in the low one, n = 3, 1, 2, 0 for 0xA8..0xAE.
    wire pal_idx_cs = pc98_io_exact & (address[7:0] == 8'hA8);
    wire pal_grn_cs = pc98_io_exact & (address[7:0] == 8'hAA);
    wire pal_red_cs = pc98_io_exact & (address[7:0] == 8'hAC);
    wire pal_blu_cs = pc98_io_exact & (address[7:0] == 8'hAE);

    logic [3:0]  apal_idx;
    logic [11:0] apal [0:15];              // {green, red, blue} nibbles

    logic [5:0]  degpal [0:3];             // {colour n, colour n+4}, GRB each

    // The reset table is the one the BIOS POST loads (trace F8042F, three
    // bytes a slot in green/red/blue order): dim colours 0-7, a dark grey
    // at 8, bright 9-15. Held at reset so the screen is right even if the
    // display starts before the palette write lands.
    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            apal_idx <= 4'd0;
            apal[ 0] <= 12'h000; apal[ 1] <= 12'h007;
            apal[ 2] <= 12'h070; apal[ 3] <= 12'h077;
            apal[ 4] <= 12'h700; apal[ 5] <= 12'h707;
            apal[ 6] <= 12'h770; apal[ 7] <= 12'h777;
            apal[ 8] <= 12'h444; apal[ 9] <= 12'h00F;
            apal[10] <= 12'h0F0; apal[11] <= 12'h0FF;
            apal[12] <= 12'hF00; apal[13] <= 12'hF0F;
            apal[14] <= 12'hFF0; apal[15] <= 12'hFFF;
            for (int i = 0; i < 4; i++) degpal[i] <= {3'(i), 3'(i + 4)};
        end else if (~pc98_analog) begin
            if (pal_idx_cs & ~io_write_n) degpal[3] <= {internal_data_bus[6:4], internal_data_bus[2:0]};
            if (pal_grn_cs & ~io_write_n) degpal[1] <= {internal_data_bus[6:4], internal_data_bus[2:0]};
            if (pal_red_cs & ~io_write_n) degpal[2] <= {internal_data_bus[6:4], internal_data_bus[2:0]};
            if (pal_blu_cs & ~io_write_n) degpal[0] <= {internal_data_bus[6:4], internal_data_bus[2:0]};
        end else begin
            if (pal_idx_cs & ~io_write_n) apal_idx <= internal_data_bus[3:0];
            if (pal_grn_cs & ~io_write_n) apal[apal_idx][11:8] <= internal_data_bus[3:0];
            if (pal_red_cs & ~io_write_n) apal[apal_idx][ 7:4] <= internal_data_bus[3:0];
            if (pal_blu_cs & ~io_write_n) apal[apal_idx][ 3:0] <= internal_data_bus[3:0];
        end
    end

    // Pixel-domain copy, latched once a frame like the master's SAD/PITCH --
    // a palette rewritten mid-frame lands whole next frame, which also keeps
    // the dot-clock read free of torn nibbles.
    //
    // The master display enable (port 0x68 bit 7) goes with it: np21w's
    // scrndraw draws neither text nor graphics while it is clear.
    logic [11:0] apal_px [0:15];
    logic [5:0]  degpal_px [0:3];
    logic        disp_en_px = 1'b1;
    always_ff @(posedge clk_pc98_dot) begin
        if (pc98_vs_px & ~pc98_vs_px_d) begin
            for (int i = 0; i < 16; i++) apal_px[i] <= apal[i];
            for (int i = 0; i < 4; i++)  degpal_px[i] <= degpal[i];
            disp_en_px <= pc98_mode1[7];
        end
    end

    // Ports 0x4A0-0x4AF: the EGC register file, forwarded one strobe at a
    // time to the sequencer that owns the engine. np21w hangs no read
    // handlers on these (iocore_attachout only), so neither does this.
    // The 0x04 page sits outside pc98_io_exact's 0x00-page window (same
    // reason fdd_144_select bypasses it), so it decodes the raw address.
    // No iorq term -- egc_wr is a RELEASE-edge strobe, and iorq falls with
    // io_write_n's own rise, so an iorq-qualified chip select makes egc_wr
    // unreachable: on hardware every guest write to the register file was
    // dropped (the engine armed through 0x6A but stayed all zeroes).
    // mode6a_addr/mode68_addr already decode this way for the same reason;
    // the address still names the port while the strobe completes.
    wire egc_cs = ~address_enable_n & (address[15:4] == 12'h04A);

    // ...and latch the decode, the register number and the byte while the
    // strobe is low. The release edge runs one cycle after io_write_n
    // rises, where the bus bridge is already free to move address onto the
    // next prefetch -- the live decode held on hardware because the bridge
    // idles the pins, but the write should be bound to the port the STROBE
    // named, the way the FDC's own release-edge handlers capture theirs.
    logic       egc_cs_q;
    logic [3:0] egc_rg_q;

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            egc_prev_wr_n <= 1'b1;
            egc_cs_q      <= 1'b0;
            egc_rg_q      <= 4'h0;
            egc_d         <= 8'h00;
        end else begin
            egc_prev_wr_n <= io_write_n;
            if (~io_write_n) begin
                egc_cs_q <= egc_cs;
                if (egc_cs) begin
                    egc_rg_q <= address[3:0];
                    egc_d    <= internal_data_bus;
                end
            end
        end
    end

    assign egc_rg = egc_rg_q;
    assign egc_wr = io_write_n & ~egc_prev_wr_n & egc_cs_q;

    // ---- CRTC text-cell geometry ---------------------------------------
    //
    // np21w io/crtc.c: even ports 0x70-0x7A write b[0..5] = {pl, bl, cl,
    // ssl, sur, sdr}, five bits each. bl+1 marks the underline raster
    // (maketext's TEXT_BL, nowline+1 == lines) and cl how many rasters carry
    // font (TEXT_CL, clamped to 16): the BIOS writes bl=0x11 for the 20-line
    // mode that dipsw2 bit 3 selects -- 0x13 is the matching GDC CSRFORM
    // raster count, a different register (np21w bios/bios18.c crtdata).
    // pl/ssl/sur/sdr are the scroll-split registers -- captured for
    // completeness, unused until smooth scroll is modelled.
    wire crtc_cs = pc98_io & ~address[0] & (address[7:4] == 4'h7)
                 & (address[3:1] <= 3'd5);
    always_ff @(posedge clock) begin
        if (reset) begin
            // np21w crtc_biosreset, the dipsw[0] bit-0-clear (24 kHz) set.
            crtc_b[0] <= 5'd0;              // pl
            crtc_b[1] <= 5'h0F;             // bl: 16-raster cells, 25 rows
            crtc_b[2] <= 5'h10;             // cl: all sixteen font rasters
            crtc_b[3] <= 5'd0;              // ssl
            crtc_b[4] <= 5'd0;              // sur
            crtc_b[5] <= 5'd0;              // sdr
        end else if (crtc_cs & ~io_write_n) begin
            crtc_b[address[3:1]] <= internal_data_bus[4:0];
        end
    end

    // The GRCG's own two ports. 0x7C is the mode register (and writing it
    // resets the tile counter); 0x7E walks the four tile registers.
    wire grcg_mode_cs = pc98_io_exact & (address[7:0] == 8'h7C);
    wire grcg_tile_cs = pc98_io_exact & (address[7:0] == 8'h7E);
    wire [7:0] grcg_mode_rd;

    pc98_grcg u_pc98_grcg (
        .clk(clock), .reset(reset),
        .cs_mode(grcg_mode_cs), .cs_tile(grcg_tile_cs),
        .io_read_n(io_read_n), .io_write_n(io_write_n),
        .io_data_in(internal_data_bus), .io_data_out(grcg_mode_rd),
        .active(grcg_active), .rmw(grcg_rmw), .plane_mask(grcg_mask),
        .tile_o(grcg_tile),
        // The transform's own ports are unused here: the sequencer in CHIPSET
        // does the plane arithmetic, and it takes the registers rather than
        // the transform, because it is the one that has the planes' contents.
        .cpu_wdata(8'h00),
        .plane_rdata('{8'h00, 8'h00, 8'h00, 8'h00}),
        .plane_wdata(), .plane_we(), .cpu_rdata()
    );

    wire [7:0] pc98_bitac;
    wire [7:0] pc98_mode1;

    pc98_gdc_mode1 u_gdc_mode1 (
        .clk  (clock),
        .rst  (reset),
        .wr   (mode68_wr),
        .d    (mode68_data),
        // mode1 bit 2 is the 40-column switch the text renderer reads; bit 3
        // picks the font bank -- set is the 8x16 ANK, clear the 8x8 ANK each
        // of whose rows serves two cell lines. The graphics-display bits are
        // future work.
        .mode1 (pc98_mode1),
        .bitac(pc98_bitac)
    );

    // The font-bank select, latched at the frame boundary the way
    // gdc_wide_px is on the dot clock: the fill below runs a row ahead of the
    // raster, and taking mode1[3] raw could put a mixed bank into one row.
    // The fill's column stride is the same story for mode1[2].
    logic pc98_ank8 = 1'b0;
    logic pc98_wide = 1'b0;
    logic gdc_vb_q3 = 1'b0;
    // A "200 line" graphics mode means each VRAM line serves two rasterlines
    // on this fixed 400-line raster (np21w's GRPH_LR=1 walk, maketgrp).
    // Two sources flag it: the slave GDC's CSRFORM LR field (np21w
    // makegrph's `mg.lr = (para[GDC_CSRFORM] & 0x1f) + 1`) and a ~200-line
    // SYNC AL (a guest programming 200 active lines means a shorter frame
    // on hardware; doubling is how the fixed 400-line raster presents it).
    // mode1 bit 4 is deliberately NOT here: in np21w it only keeps the odd
    // rasterlines dark (mabiki) and does not stretch the picture -- folding
    // it into the repeat doubled every 400-line display, which is how the
    // BIOS leaves the machine. Latched at the frame edge like the text-mode
    // bits so a mode flip tears at most one frame.
    logic gdc_s_dbl = 1'b0;
    logic gdc_s_mab = 1'b0;
    always_ff @(posedge clock) begin
        gdc_vb_q3 <= gdc_vb_q;
        if (gdc_vb_q & ~gdc_vb_q3) begin
            pc98_ank8 <= ~pc98_mode1[3];
            pc98_wide <=  pc98_mode1[2];
            gdc_s_mab <=  pc98_mode1[4];
            gdc_s_dbl <= (gdc_s_lrep != 5'd0)
                      || ((gdc_s_al != 10'd0) && (gdc_s_al < 10'd256));
        end
    end

    // Probe snapshot of the slave's display registers, exactly as the
    // graphics fetch consumes them: {sad0,len0} high, then the flags that
    // shape the raster -- disp_on, the 0xA4 page bit, analogue mode, the
    // 5MHz clock field, the doubled-200-line flag, CSRFORM's LR, SYNC's AL
    // and PITCH.
    assign dbg_gdc_s = { 6'd0, gdc_s_sad[0], gdc_s_len[0],
                         4'd0, gdc_s_disp_on, gvram_disp_page,
                         pc98_analog, &gdc_clk, gdc_s_dbl,
                         gdc_s_lrep, gdc_s_al, gdc_s_pitch };

    assign dbg_gdc_s2 = { 16'd0, gdc_s_sad[3], gdc_s_sad[2], gdc_s_sad[1] };
    assign dbg_gdc_s3 = { 34'd0, gdc_s_len[3], gdc_s_len[2], gdc_s_len[1] };

    pc98_glyph_rowbuf u_pc98_rowbuf (
        .clk(clock), .rst(reset),
        .fill_start(pc98_row_fill), .row_base(pc98_row_base),
        .bitac(pc98_bitac), .wide(pc98_wide), .sel8(pc98_ank8),
        .busy(pc98_fill_busy),
        .tv_cell(tvram_fil_cell),
        .tv_char_lo(tvram_vid_char_lo), .tv_char_hi(tvram_vid_char_hi),
        .f_req(pc98_f_req), .f_addr(pc98_f_addr), .f_busy(pc98_f_busy),
        .f_valid(pc98_f_valid), .f_data(pc98_f_data),
        // ANK cells read the local 4 KB BRAM instead of the SDRAM -- the bytes
        // the loader wrote straight in, with no bank redirect and no video
        // port between them and the screen.
        .ank_code(pc98_ank_code), .ank_line(pc98_ank_line),
        .ank_row(pc98_ank_row),
        // Gaiji cells (ku 0x56/0x57) read the user-defined character RAM --
        // the same store the guest fills through port 0xA9 / the CG window.
        .gaiji_addr(pc98_gaiji_b_addr), .gaiji_data(pc98_gaiji_b_rdata),
        // Indexed by the cell the renderer is FETCHING, not the one it is
        // drawing: it runs one cell ahead, and using the current column here
        // would shift every line by one.
        .rd_clk(clk_pc98_dot), .rd_cell(pc98_font_cell), .rd_line(pc98_font_line),
        .rd_alt(pc98_font_alt), .rd_byte(pc98_font_row),
        .fill_bank(pc98_fill_bank), .rd_bank(pc98_read_bank),
        .kanji_seen(pc98_kanji_seen)
    );


    // ------------------------------------------------------- CG window
    //
    // The guest reads glyphs through A4000-A4FFF, having set the code on ports
    // 0x00A1/0x00A3/0x00A5. Its own SDRAM port, because it is idle almost all
    // the time -- one prefetch per character asked for -- while the row buffer
    // runs for the whole visible frame.
    //
    // The port decode is qualified the way every other one here had to be, and
    // for the same reason: address and command lines do not change together, so
    // a write on its way to another port sweeps through these for a cycle. A
    // corrupted window makes the guest draw the wrong character, which is
    // harder to notice than a corrupted POST code.
    wire cg_io_hit = ~io_write_n & ~address_enable_n
                   & ((address[15:0] == 16'h00A1)
                   |  (address[15:0] == 16'h00A3)
                   |  (address[15:0] == 16'h00A5)
                   |  (address[15:0] == 16'h00A9));
    logic cg_io_q, cg_io_qq;
    logic  [7:0] cg_io_data;
    logic [15:0] cg_io_port;
    logic        cg_io_commit;

    always_ff @(posedge clock) begin
        cg_io_commit <= 1'b0;
        if (reset) begin
            cg_io_q <= 1'b0; cg_io_qq <= 1'b0;
        end else begin
            cg_io_q  <= cg_io_hit;
            cg_io_qq <= cg_io_q;
            if (cg_io_hit) begin
                cg_io_data <= internal_data_bus;
                cg_io_port <= address[15:0];
            end
            if (cg_io_q && cg_io_qq && ~cg_io_hit) cg_io_commit <= 1'b1;
        end
    end

    wire [7:0] cgwin_q;
    wire       cg_f_req, cg_f_busy, cg_f_valid;
    wire [19:0] cg_f_addr;
    wire  [7:0] cg_f_data;

    // The gaiji store: user-definable characters at ku 0x56/0x57, written
    // through port 0xA9 or the CG window and drawn by the text row buffer.
    // np21w io/cgrom.c keeps them in fontrom; here they get their own M10K
    // because the renderer's kanji bytes live in SDRAM.
    wire        pc98_gaiji_a_we;
    wire [12:0] pc98_gaiji_a_addr;
    wire  [7:0] pc98_gaiji_a_wdata, pc98_gaiji_a_rdata;
    wire [12:0] pc98_gaiji_b_addr;
    wire  [7:0] pc98_gaiji_b_rdata;
    wire  [7:0] cg_a9_data;

    pc98_gaiji_ram u_pc98_gaiji (
        .clk(clock),
        .a_we(pc98_gaiji_a_we), .a_addr(pc98_gaiji_a_addr),
        .a_wdata(pc98_gaiji_a_wdata), .a_rdata(pc98_gaiji_a_rdata),
        .b_addr(pc98_gaiji_b_addr), .b_rdata(pc98_gaiji_b_rdata)
    );

    wire        cg_pend;
    pc98_cgwindow u_pc98_cgwin (
        .clk(clock), .rst(reset),
        .io_wr(cg_io_commit), .io_port(cg_io_port), .io_data(cg_io_data),
        .mem_wr(cgwin_mem_select & ~memory_write_n),
        .mem_rd(cgwin_mem_select & ~memory_read_n),
        .wr_addr(address[11:0]), .wr_data(internal_data_bus),
        .rd_addr(address[11:0]), .rd_data(cgwin_q),
        .a9_data(cg_a9_data), .ank8(~pc98_mode1[3]),
        .g_we(pc98_gaiji_a_we), .g_addr(pc98_gaiji_a_addr),
        .g_wdata(pc98_gaiji_a_wdata), .g_rdata(pc98_gaiji_a_rdata),
        .f_req(cg_f_req), .f_addr(cg_f_addr), .f_busy(cg_f_busy),
        .f_valid(cg_f_valid), .f_data(cg_f_data), .busy(cg_pend)
    );

    // Selecting a code starts a fetch from SDRAM; a read that comes before it
    // is done waits. The limit is far above any fetch (~50 us) and only there
    // so that a fetch that never ends cannot stop the machine.
    logic [10:0] cg_wait_cnt;
    wire        cg_read = (cgwin_mem_select & ~memory_read_n)
                        | (pc98_io_exact & (address[7:0] == 8'hA9) & ~io_read_n);
    always_ff @(posedge clock)
        if (reset | ~cg_pend)               cg_wait_cnt <= 11'd0;
        else if (cg_read & ~&cg_wait_cnt)   cg_wait_cnt <= cg_wait_cnt + 11'd1;
    assign cg_ready = ~(cg_read & cg_pend) | (&cg_wait_cnt);

    pc98_font_fetch u_pc98_cgfetch (
        .clk(clock), .rst(reset),
        .f_req(cg_f_req), .f_addr(cg_f_addr), .f_busy(cg_f_busy),
        .f_valid(cg_f_valid), .f_data(cg_f_data),
        .p_req(cg_rd_req), .p_addr(cg_rd_addr), .p_len(cg_rd_len),
        .p_ack(cg_rd_ack), .p_rvalid(cg_rd_valid), .p_rdata(cg_rd_data),
        .p_done(cg_rd_done)
    );

    pc98_font_fetch u_pc98_fetch (
        .clk(clock), .rst(reset),
        .f_req(pc98_f_req), .f_addr(pc98_f_addr), .f_busy(pc98_f_busy),
        .f_valid(pc98_f_valid), .f_data(pc98_f_data),
        .p_req(font_rd_req), .p_addr(font_rd_addr), .p_len(font_rd_len),
        .p_ack(font_rd_ack), .p_rvalid(font_rd_valid), .p_rdata(font_rd_data),
        .p_done(font_rd_done)
    );

    // The ANK BRAM: the row buffer's ANK source, on the same clock as its FSM.
    // Plain text comes out of here -- the SDRAM burst path is for kanji only.
    pc98_font_ank u_pc98_font (
        .wr_clk(font_wr_clk), .wr_en(font_wr_en),
        .wr_addr(font_wr_addr), .wr_data(font_wr_data),
        .rd_clk(clock),
        .code(pc98_ank_code), .line(pc98_ank_line),
        .sel8(pc98_ank8),
        .row(pc98_ank_row)
    );

    // A stopped master GDC shows no text (INT 18h AH=0Dh, np21w gdc_work's
    // STOP clearing GDCSCRN_ENABLE) -- see pc98_text_gate for the reading.
    wire txt_pixel;
    pc98_text_gate u_pc98_text_gate (
        .clk(clock), .reset(reset), .disp_on(gdc_m_disp_on),
        .clk_dot(clk_pc98_dot), .disp_on_dot(gdc_on_px),
        .pixel_in(pc98_pixel),
        .pixel_out(txt_pixel), .text_off()
    );

    // The attribute's colour field is G R B, so it maps to the output that way
    // round. Full intensity: PC-98 text has no half-bright. The pixel is
    // delayed one dot clock to line up with the graphics plane's own +1
    // pipeline, then superimposed over it: text where the text pixel is lit,
    // the graphics dot's colour anywhere else, which is the machine's overlay.
    logic       t_pix_q;
    logic [2:0] t_grb_q;
    always_ff @(posedge clk_pc98_dot) begin
        t_pix_q <= txt_pixel & disp_en_px;
        t_grb_q <= pc98_grb;
    end

    // The graphics dot's colour. The index is {E,G,R,B}: in analogue mode it
    // selects one of the sixteen palette entries written at 0xA8-0xAE (the
    // per-frame copy keeps the read whole), each channel a nibble stretched
    // to six bits; in digital mode the low three bits go through the packed
    // eight-colour palette, whose colours are full bright.
    wire [5:0]  deg_pair = degpal_px[gfx_idx[1:0]];
    wire [2:0]  deg_grb  = gfx_idx[2] ? deg_pair[2:0] : deg_pair[5:3];
    wire        gfx_show = gv_wrote_px & disp_en_px;
    wire [11:0] apal_rgb = apal_px[gfx_idx];
    wire [5:0] gfx_r = gfx_show
                     ? (pc98_analog ? {apal_rgb[7:4],  apal_rgb[7:6]}
                                    : (deg_grb[1] ? 6'h3F : 6'h00))
                     : 6'h00;
    wire [5:0] gfx_g = gfx_show
                     ? (pc98_analog ? {apal_rgb[11:8], apal_rgb[11:10]}
                                    : (deg_grb[2] ? 6'h3F : 6'h00))
                     : 6'h00;
    wire [5:0] gfx_b = gfx_show
                     ? (pc98_analog ? {apal_rgb[3:0],  apal_rgb[3:2]}
                                    : (deg_grb[0] ? 6'h3F : 6'h00))
                     : 6'h00;

    assign VID_R     = t_pix_q ? (t_grb_q[1] ? 6'h3F : 6'h00) : gfx_r;
    assign VID_G     = t_pix_q ? (t_grb_q[2] ? 6'h3F : 6'h00) : gfx_g;
    assign VID_B     = t_pix_q ? (t_grb_q[0] ? 6'h3F : 6'h00) : gfx_b;
    assign VID_HSYNC = pc98_hs;
    assign VID_VSYNC = pc98_vs;
    assign VID_HBlank = pc98_hb;
    assign VID_VBlank = pc98_vb;
    assign de_o      = pc98_de;
    assign mabiki    = gdc_s_mab;
    assign VID_TXT   = t_pix_q;

    wire [7:0]  tvram_cpu_q;
    wire [11:0] tvram_vid_cell = tvram_vid_cell_w;   // renderer, attributes
    wire [11:0] tvram_fil_cell;                      // row buffer, codes
    wire [7:0]  tvram_vid_char_lo, tvram_vid_char_hi, tvram_vid_attr;

    pc98_tvram u_tvram (
        .clk         (clock),
        // Reloads the memory switch registers at A3FE2+4i -- see the module.
        .rst         (reset),
        .cpu_addr    (address[13:0]),
        .cpu_wren    (tvram_mem_select & ~memory_write_n),
        .cpu_rden    (tvram_mem_select & ~memory_read_n),
        .cpu_wdata   (internal_data_bus),
        .cpu_q       (tvram_cpu_q),
        .cpu_word    (cpu_word),
        .cpu_wdata_hi(cpu_data_bus_hi),
        .cpu_q_hi    (tvram_q_hi),
        // JTAG debug read port -- shares the guest read stage's idle
        // cycles; see the module header for the two output views.
        .dbg_cell    (tvram_dbg_cell),
        .dbg_q       (tvram_dbg_q),
        .dbg_word    (tvram_dbg_word),
        // Character codes to the row buffer, on the chipset clock.
        .fil_clk     (clock),
        .fil_cell    (tvram_fil_cell),
        .fil_char_lo (tvram_vid_char_lo),
        .fil_char_hi (tvram_vid_char_hi),
        // The attribute to the renderer, on the dot clock.
        .vid_clk     (clk_pc98_dot),
        .vid_cell    (tvram_vid_cell),
        .vid_attr    (tvram_vid_attr),
        // Settings-driven overrides for the memory-switch bytes the Settings
        // UI owns (A3FEA RAM size, A3FEE option-ROM mask, A3FF2 boot device).
        .cfg_a3fea   (cfg_a3fea),
        .cfg_a3fee   (cfg_a3fee),
        .cfg_a3ff2   (cfg_a3ff2)
    );


    //
    // SCSI -- the PC-9801-55 board at 0x0CC0-0x0CC7
    //
    // The window itself is pc98_scsi.sv; this is the decode and the softcore's
    // way in. mgmt chip-select 0xF4, next to floppy.v's 0xF2.
    //
    // The management side is eight registers, because mgmt_address carries
    // only four bits of register within a chip-select and the data buffer is
    // 8 KB. An index-plus-autoincrementing-data-port pair reaches both the
    // control file and the buffer -- the same shape the floppy bridge uses for
    // its own buffer window.
    //
    //   0  R: {cmd_byte, 7'd0, cmd_req}   W: bit0 acknowledges the request
    //   1  W: control-register index
    //   2  R/W: control register at the index, index post-increments
    //   3  W: buffer pointer (13 bits)
    //   4  R/W: buffer byte at the pointer, pointer post-increments
    //   5  W: auxstatus, the byte 0xCC0 hands the guest
    //   6  W: scsistatus, the byte index 0x17 hands the guest
    //   7  W: bit0 rewinds the guest's read pointer, bit1 its write pointer
    //
    wire scsi_cs = iorq & ~address_enable_n & (address[15:3] == 13'h198);

    // The board's option ROM at D2000-D2FFF. The BIOS scan at FFF23 walks
    // sixteen 4 KB windows from D000 and far-calls offset 000C of any that
    // carries 55 AA at offset 9; D200 is the third. The SDRAM map does not
    // cover D0000-DFFFF (pc98_sdram_map.svh: a[19:16] >= 0xC and below
    // 0b11101 hits nothing), so this window is the only thing there.
    wire    scsi_rom_select = ~iorq && ~address_enable_n
                            && (address[19:12] == 8'hD2);
    wire [7:0] scsi_rom_q;

    pc98_scsi_rom u_pc98_scsi_rom (
        .clk     (clock),
        .addr    (address[11:0]),
        // The signature's 55h sits at the ODD offset 9: it reaches the CPU on
        // the high lane, so the odd byte gets its own read port and a wire up
        // to the data_bus_hi mux in Chipset.
        .addr_hi (address[11:0] | 12'h001),
        .q       (scsi_rom_q),
        .q_hi    (scsi_rom_hi)
    );

    logic        mgmt_scsi_cs;
    assign       mgmt_scsi_cs = (mgmt_address[15:8] == 8'hF4);
    wire         mgmt_scsi_wr = mgmt_write & mgmt_scsi_cs;
    wire         mgmt_scsi_rd = mgmt_read  & mgmt_scsi_cs;
    wire  [3:0]  mgmt_scsi_reg = mgmt_address[3:0];

    logic  [4:0] scsi_mg_reg_addr;
    logic [12:0] scsi_mg_buf_addr;
    logic        scsi_cmd_ack;            // the firmware's copy of cmd_req

    wire   [7:0] scsi_mg_reg_rdata;
    wire   [7:0] scsi_mg_buf_rdata;
    wire         scsi_cmd_req;
    assign       scsi_request = scsi_cmd_req ^ scsi_cmd_ack;
    wire   [7:0] scsi_cmd_byte;
    wire   [7:0] scsi_data_out;
    wire         scsi_read_select;

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            scsi_mg_reg_addr <= 5'd0;
            scsi_mg_buf_addr <= 13'd0;
            scsi_cmd_ack     <= 1'b0;
        end else begin
            if (mgmt_scsi_wr) begin
                case (mgmt_scsi_reg)
                    4'd0: if (mgmt_writedata[0]) scsi_cmd_ack <= scsi_cmd_req;
                    4'd1: scsi_mg_reg_addr <= mgmt_writedata[4:0];
                    4'd2: scsi_mg_reg_addr <= scsi_mg_reg_addr + 5'd1;
                    4'd3: scsi_mg_buf_addr <= mgmt_writedata[12:0];
                    4'd4: scsi_mg_buf_addr <= scsi_mg_buf_addr + 13'd1;
                    default: ;
                endcase
            end
            // A read advances the same way a write does, so the firmware can
            // stream a sector out of the buffer without re-addressing it.
            if (mgmt_scsi_rd) begin
                case (mgmt_scsi_reg)
                    4'd2: scsi_mg_reg_addr <= scsi_mg_reg_addr + 5'd1;
                    4'd4: scsi_mg_buf_addr <= scsi_mg_buf_addr + 13'd1;
                    default: ;
                endcase
            end
        end
    end

    logic [15:0] mgmt_scsi_readdata;
    always_comb begin
        case (mgmt_scsi_reg)
            4'd0: mgmt_scsi_readdata = {scsi_cmd_byte,
                                        7'd0, scsi_cmd_req ^ scsi_cmd_ack};
            4'd2: mgmt_scsi_readdata = {8'd0, scsi_mg_reg_rdata};
            4'd4: mgmt_scsi_readdata = {8'd0, scsi_mg_buf_rdata};
            default: mgmt_scsi_readdata = 16'h0000;
        endcase
    end

    pc98_scsi u_pc98_scsi (
        .clk                (clock),
        .rst                (reset),
        .cs                 (scsi_cs),
        .a1a2               (address[2:1]),
        .io_read_n          (io_read_n),
        .io_write_n         (io_write_n),
        .data_in            (internal_data_bus),
        .data_out           (scsi_data_out),
        .read_select        (scsi_read_select),
        .cmd_req            (scsi_cmd_req),
        .cmd_byte           (scsi_cmd_byte),
        .irq                (scsi_irq),
        .mg_reg_addr        (scsi_mg_reg_addr),
        .mg_reg_we          (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd2)),
        .mg_reg_wdata       (mgmt_writedata[7:0]),
        .mg_reg_rdata       (scsi_mg_reg_rdata),
        .mg_buf_addr        (scsi_mg_buf_addr),
        .mg_buf_we          (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd4)),
        .mg_buf_wdata       (mgmt_writedata[7:0]),
        .mg_buf_rdata       (scsi_mg_buf_rdata),
        .mg_auxstatus       (mgmt_writedata[7:0]),
        .mg_auxstatus_we    (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd5)),
        .mg_scsistatus      (mgmt_writedata[7:0]),
        .mg_scsistatus_we   (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd6)),
        .mg_rdptr_clr       (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd7) & mgmt_writedata[0]),
        .mg_wrptr_clr       (mgmt_scsi_wr & (mgmt_scsi_reg == 4'd7) & mgmt_writedata[1])
    );

    // Debug witnesses for the JTAG probe: did the BIOS scan fetch the ROM, did
    // the firmware's mgmt reads happen, did the guest ever post a command.
    // Each counts a rising edge of its source so one bus cycle is one count.
    logic        scsi_rom_rd_d, scsi_cmd_req_d, scsi_mg_rd_d;
    logic [15:0] scsi_rom_rd_count;
    logic [7:0]  scsi_cmd_post_count, scsi_mg_rd_count;
    wire         scsi_rom_rd = scsi_rom_select & ~memory_read_n;

    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            scsi_rom_rd_d       <= 1'b0;
            scsi_cmd_req_d      <= 1'b0;
            scsi_mg_rd_d        <= 1'b0;
            scsi_rom_rd_count   <= 16'd0;
            scsi_cmd_post_count <= 8'd0;
            scsi_mg_rd_count    <= 8'd0;
        end else begin
            scsi_rom_rd_d  <= scsi_rom_rd;
            scsi_cmd_req_d <= scsi_cmd_req;
            scsi_mg_rd_d   <= mgmt_scsi_rd;
            if (scsi_rom_rd & ~scsi_rom_rd_d)
                scsi_rom_rd_count <= scsi_rom_rd_count + 16'd1;
            if (scsi_cmd_req ^ scsi_cmd_req_d)
                scsi_cmd_post_count <= scsi_cmd_post_count + 8'd1;
            if (mgmt_scsi_rd & ~scsi_mg_rd_d)
                scsi_mg_rd_count <= scsi_mg_rd_count + 8'd1;
        end
    end

    assign dbg_scsi = {scsi_cmd_ack, scsi_cmd_req,
                       scsi_mg_rd_count, scsi_cmd_post_count,
                       scsi_rom_rd_count};

    // The mgmt chip-select decodes even when the board is parked: the
    // window has to answer ABSENT, not alias onto the floppy readback.
    logic        mgmt_opna_cs;
    assign       mgmt_opna_cs = (mgmt_address[15:8] == 8'hF5);

`ifdef ENABLE_OPNA
    //
    // OPNA -- the PC-9801-86 sound board's YM2608 at 0x0188-0x018F
    //
    // The chip and its register router are pc98_opna.sv; this is the decode,
    // the softcore's way in, and the one register the board keeps outside the
    // chip. mgmt chip-select 0xF5, next to pc98_scsi's 0xF4.
    //
    // np21w cbus/board86.c (board86_bind) binds the ports as
    //   cbuscore_attachsndex(0x188 + g_opna[0].s.base, opna_o, opna_i)
    // with s.base 0 for the default dip setting (board86.c:158-162), and only
    // the even addresses in the window are the board.
    //
    // 0xA460 bit 0 is the odd one out: it is not a YM2608 register at all.
    // np21w cbus/pcm86io.c's pcm86_oa460 calls fmboard_extenable(val&1)
    // and board86.c:107-120 makes that the difference between a 6-channel
    // stereo OPNA with a second register pair and a 3-channel mono OPN. Every
    // PC-98 FM driver sets it, and without it half the chip is invisible.
    // The rest of 0xA460-0xA46C is the -86's own 16-bit PCM, which this core
    // does not have.
    //
    wire opna_cs = iorq & ~address_enable_n
                 & (address[15:3] == 13'h031) & ~address[0];

    wire opna_a460_wr = iorq & ~address_enable_n & ~io_write_n
                      & (address[15:0] == 16'hA460);

    logic opna_extend;
    always_ff @(posedge clock, posedge reset) begin
        if (reset)             opna_extend <= 1'b0;
        else if (opna_a460_wr) opna_extend <= internal_data_bus[0];
    end

    // Reading 0xA460 answers the board's ID and the extend bit: np21w
    // cbus/pcm86io.c pcm86_ia460 returns soundflags, which pcm86io_setopt
    // builds as ((~snd86opt) >> 1) & 0x70 | extend -- 0x40 for the default
    // dip setting (snd86opt 0x7F: ID 4, ports at 0x188), the value this
    // core's port map matches. Drivers (and demos like NEON) read it to find
    // the -86 and save/restore it around their run; unimplemented it read
    // open bus, so they saw no board ID and restored 0xFF on exit.
    wire opna_a460_rd = iorq & ~address_enable_n & ~io_read_n
                      & (address[15:0] == 16'hA460);

    wire         mgmt_opna_wr = mgmt_write & mgmt_opna_cs;
    wire  [3:0]  mgmt_opna_reg = mgmt_address[3:0];
    wire [15:0]  mgmt_opna_readdata;

    wire  [7:0]  opna_data_out;
    wire         opna_read_select;
    wire [23:0]  opna_adpcmb_addr;
    wire         opna_adpcmb_roe_n;

    // USE_ADPCM=1 restores the ADPCM-A block (the rhythm voices): the EGC
    // raster engine was dropped, so the LABs it paid for are free again -- the 1848-ALM device cannot carry both. The
    // guest's rhythm writes now reach a chip with ADPCM blocks; the
    // firmware fills the 32 KB rhythm store at boot when rhythm.bin is
    // present. OMGMT_CAPS (mg_reg 8) bit0 reads 1, which is what tells
    // rhythm.c to run its load. USE_PCM=0: with ADPCM on that is the
    // full-resolution stereo FM path (jt10_acc FULLFM, 14 bits per
    // operator) rather than the YM2612's 9-bit one, whose quantisation made
    // quiet FM gritty next to np21w. (The YM2203 mono fallback only applies
    // to a USE_ADPCM=0 build.)
    // DELTA-T stays dark either way (pc98_opna wires use_adpcmb=0 -- its
    // 256 KB SDRAM window is a known gap).
    pc98_opna #(.USE_ADPCM(1), .USE_PCM(0)) u_pc98_opna (
        .clk          (clock),
        .rst          (reset),
        .cs           (opna_cs),
        .a2a1         (address[2:1]),
        .io_read_n    (io_read_n),
        .io_write_n   (io_write_n),
        .data_in      (internal_data_bus),
        .data_out     (opna_data_out),
        .read_select  (opna_read_select),
        .ext_enable   (opna_extend),
        .joy          (opna_joy),
        .irq          (opna_irq),
        .mg_reg       (mgmt_opna_reg),
        .mg_wr        (mgmt_opna_wr),
        .mg_wdata     (mgmt_writedata),
        .mg_rdata     (mgmt_opna_readdata),
        // No fourth sdram_mp.sv port yet, so the board's 256 KB of ADPCM RAM
        // reads as zero and the DELTA-T channel is silent. Nothing else in the
        // chip depends on it; see the gap list in pc98_opna.sv.
        .adpcmb_addr  (opna_adpcmb_addr),
        .adpcmb_roe_n (opna_adpcmb_roe_n),
        .adpcmb_data  (8'h00),
        .snd_l        (opna_snd_l),
        .snd_r        (opna_snd_r)
    );
`else
    // The build without the board: silent outputs, everything else stays.
    // See config.tcl for the switch.
    assign opna_snd_l = 16'sd0;
    assign opna_snd_r = 16'sd0;
`endif

    //
    // FDC
    //
    logic           mgmt_fdd_cs;
    logic   [15:0]  mgmt_fdd_readdata;
    logic   [7:0]   write_to_fdd;
    logic   [2:0]   fdd_io_address;
    logic           fdd_io_read;
    logic           fdd_io_read_1;
    logic           fdd_io_write;
    logic   [7:0]   fdd_io_writedata;
    logic   [7:0]   fdd_readdata_wire;
    logic   [7:0]   fdd_dma_readdata;
    logic   [7:0]   fdd_readdata;
    logic           fdd_dma_req_wire;
    logic           fdc_dma_enable;   // 0x94 bit 4 (DMAE), the DRQ/DACK gate
    logic           fdc_force_ready;  // 0x94 bit 6, the adapter's forced READY
    logic           fdd_dma_read;
    logic           prev_fdd_dma_ack;
    logic           fdd_dma_rw_ack;
    logic           fdd_dma_tc;

    assign  mgmt_fdd_cs = (mgmt_address[15:8] == 8'hF2);

    always_ff @(posedge clock)
    begin
        if (mgmt_write & mgmt_fdd_cs & (mgmt_address[3:0] == 4'd0))
            fdd_present[mgmt_address[7]] <= mgmt_writedata[0];
    end

    always_ff @(posedge clock)
    begin
        if (~io_write_n)
            write_to_fdd  <= internal_data_bus;
        else
            write_to_fdd  <= write_to_fdd;
    end

    // The PC-98 ports onto floppy.v's AT register file. The MSR and FIFO
    // map straight across; the control port has to BECOME a Digital Output
    // Register, because a PC-98 has none and floppy.v will not run without
    // one. pc98_fdc_glue does that -- see it for what each bit becomes and
    // why.
    wire [2:0] fdc_glue_addr;
    wire       fdc_glue_write;
    wire       fdc_glue_read;
    wire [7:0] fdc_glue_wdata;

    // THE WRITE IS DECODED FROM A LATCHED ADDRESS, and this is the whole
    // reason the FDC never worked.
    //
    // The house idiom fires a write one cycle AFTER the strobe ends
    // (io_write_n & ~prev_io_write_n) and decodes the port from the LIVE
    // address bus at that moment. By then the address has usually moved on
    // to the next bus cycle -- the prefetch that follows the OUT. So the
    // decode catches a write only when the guest happens to do nothing on
    // the bus right after it, and the counters said exactly that:
    //
    //   ITF 1BA3   in 0BEh / out 0BEh,al        -> plain code follows: MISSED
    //              out 94h,80h / LOOP $         -> 65536 idle iterations: HIT
    //              out 94h,10h / (loop above)   -> HIT
    //   BIOS       out 94h,08h / ret            -> stack + prefetch: MISSED
    //              the command bytes to 0x92    -> a tight loop of bus
    //                                             cycles: ALWAYS MISSED
    //
    // n94 02 (the two ITF writes with LOOP behind them, and nothing else),
    // nBE 00, nD 00, and an LB of 48 -- a byte no ROM ever writes to these
    // ports, because the address that latched it belonged to one write and
    // the data to another.
    //
    // So the port is captured WHILE the write is on the bus and used at the
    // end -- the same shape write_to_fdd uses for the byte, and for the same
    // reason. Not at the start: capturing on the falling edge of io_write_n
    // took n94 from 02 to 00 and nCC from 03 to 00 on metal, which says the
    // address is not settled yet when the strobe goes low. Sampled on every
    // low cycle, what survives is the last one before the strobe rises --
    // the real port, and immune to the next bus cycle claiming the pins on
    // the very clock the strobe ends. Reads are untouched: they decode live,
    // on their own start-of-read strobe.
    logic [15:0] io_wr_addr_q = 16'h0000;
    logic        io_wr_aen_q  = 1'b1;
    always_ff @(posedge clock) begin
        if (~io_write_n) begin
            io_wr_addr_q <= address[15:0];
            io_wr_aen_q  <= address_enable_n;
        end
    end

    wire        fdc_wr_edge  = io_write_n & ~prev_io_write_n;
    wire [15:0] fdc_addr_eff = fdc_wr_edge ? io_wr_addr_q     : address[15:0];
    wire        fdc_aen_eff  = fdc_wr_edge ? io_wr_aen_q      : address_enable_n;

    wire pc98_addr_win = ~fdc_aen_eff & (fdc_addr_eff[15:8] == 8'h00);
    wire fdd_ctrl_win  = pc98_addr_win & ((fdc_addr_eff[7:0] == 8'h94)
                                        |  (fdc_addr_eff[7:0] == 8'hCC));
    wire fdd_mode_win  = pc98_addr_win &  (fdc_addr_eff[7:0] == 8'hBE);
    // 0x4BE sits above the 0x00-page the FDC windows live in, so it is not on
    // pc98_addr_win; it decodes the whole 16-bit address. This is the 3-mode
    // drive's density select (np21w fdc_o4be), present when a 1.44-capable
    // drive is attached.
    wire fdd_mode144_win = ~fdc_aen_eff & (fdc_addr_eff[15:0] == 16'h04BE);
    // The MSR/FIFO pairs, the same set floppy0_chip_select_n covers, but off
    // the effective address so a write lands on the port it was issued to.
    wire fdd_fifo_win  = pc98_addr_win & ((fdc_addr_eff[7:0] == 8'h90)
                                        |  (fdc_addr_eff[7:0] == 8'h92)
                                        |  (fdc_addr_eff[7:0] == 8'hC8)
                                        |  (fdc_addr_eff[7:0] == 8'hCA));

    pc98_fdc_glue u_pc98_fdc_glue (
        .clk           (clock),
        .rst           (reset),
        // floppy0_chip_select_n covers 0x90/0x92/0xC8/0xCA in this build;
        // address[1] is what separates status from data within each pair, and
        // address[6] is what separates the 2HD window from the 2DD one --
        // 0x90/0x92/0x94 have it clear, 0xC8/0xCA/0xCC set. The glue needs
        // that to apply np21w's ((port >> 4) ^ chgreg) & 1 guard and to know
        // which slave line an interrupt belongs on.
        .sel_stat      (fdd_fifo_win & ~fdc_addr_eff[1]),
        .sel_data      (fdd_fifo_win &  fdc_addr_eff[1]),
        .sel_ctrl      (fdd_ctrl_win),
        .sel_mode      (fdd_mode_win),
        .sel_mode144   (fdd_mode144_win),
        .port_2dd      (fdc_addr_eff[6]),
        // The selects already carry the window -- and, on the end-of-write
        // cycle, the window of the write that just finished.
        .wr_stb        (fdc_wr_edge),
        .wr_data       (write_to_fdd),
        .rd_stb        (~io_read_n & prev_io_read_n & ~floppy0_chip_select_n),
        .fd_addr       (fdc_glue_addr),
        .fd_write      (fdc_glue_write),
        .fd_read       (fdc_glue_read),
        .fd_wdata      (fdc_glue_wdata),
        .fd_irq        (fdd_interrupt),
        .fd_busy       (fdd_busy),
        .fd_media      (fdd_present),
        .ctrl_readback (fdc_ctrl_readback),
        .mode_readback (fdc_mode_readback),
        .reg144_readback (fdc_144_readback),
        .group_live    (fdc_group_live),
        .irq_2hd       (fdc_glue_irq_2hd),
        .irq_2dd       (fdc_glue_irq_2dd),
        .dma_enable    (fdc_dma_enable),
        .force_ready   (fdc_force_ready)
    );

    always_ff @(posedge clock)
    begin
        fdd_io_address     <= fdc_glue_addr;
        // The read strobe carries the guard too, and the glue applies it. A
        // read of the window chgreg did not select must not reach floppy.v at
        // all: register 5 is where the interrupt gets acknowledged (floppy.v
        // lowers irq on exactly `io_read && io_address == 5`), and a probe of
        // the dead window would otherwise throw away the interrupt the live
        // one is holding.
        fdd_io_read        <= fdc_glue_read;
        fdd_io_read_1      <= fdd_io_read;
        fdd_io_write       <= fdc_glue_write;
        // AND THE BYTE. fd_wdata is not the guest's byte: on a 0x94 write the
        // glue addresses register 2 and hands over a SYNTHESISED DOR, and on
        // a pending reset register 4 with 0x80. floppy.v was wired straight
        // to write_to_fdd -- the raw guest byte -- so the DOR it latched was
        // whatever the PC-98 control port happened to hold, and bit 2 of that
        // is not "enable". LB 48 clears it, which holds floppy.v in reset:
        // MSR never raises RQM, the BIOS polls 0x90 forever and never writes
        // a command byte (nD 00 on metal, with n94 02 / nCC 03 above it).
        // The address and the strobe are registered here, so the byte has to
        // be registered with them or it arrives a cycle early.
        fdd_io_writedata   <= fdc_glue_wdata;
    end

    assign  fdd_dma_read    = fdd_dma_ack & ~io_read_n;

    always_ff @(posedge clock)
    begin
        prev_fdd_dma_ack   <= fdd_dma_ack;
    end

    assign  fdd_dma_rw_ack  = prev_fdd_dma_ack & ~fdd_dma_ack;

    always_ff @(posedge clock)
    begin
        if (fdd_dma_ack)
            if (fdd_dma_tc == 1'b0)
                fdd_dma_tc <= terminal_count;
            else
                fdd_dma_tc <= fdd_dma_tc;
        else
            fdd_dma_tc <= 1'b0;
    end

    // NOT_READY_ENDS_COMMAND is a property of the DRIVES: a PC-98's
    // 2HD/2DD drives return READY and the upstream model's do not (see floppy.v). With no
    // disk in the drive -- this core's normal state -- it is the difference
    // between a result phase carrying ST0 = 48h and a CB bit that never clears.

    floppy #(
        .NOT_READY_ENDS_COMMAND     (1)
    ) floppy
    (
        .clk                        (clock),
        .rst_n                      (~reset),

        //dma
        .dma_req                    (fdd_dma_req_wire),
        .dma_ack                    (fdd_dma_rw_ack),
        .dma_tc                     (fdd_dma_tc & fdd_dma_rw_ack),
        .dma_readdata               (write_to_fdd),
        .dma_writedata              (fdd_dma_readdata),

        //irq
        .irq                        (fdd_interrupt),
        .busy                       (fdd_busy),

        //io buf
        .io_address                 (fdd_io_address),
        .io_read                    (fdd_io_read),
        .io_readdata                (fdd_readdata_wire),
        .io_write                   (fdd_io_write),
        .io_writedata               (fdd_io_writedata),

        //        .fdd0_inserted              (),

        .mgmt_address               (mgmt_address[3:0]),
        .mgmt_fddn                  (mgmt_address[7]),
        .mgmt_write                 (mgmt_write & mgmt_fdd_cs),
        .mgmt_writedata             (mgmt_writedata),
        .mgmt_read                  (mgmt_read  & mgmt_fdd_cs),
        .mgmt_readdata              (mgmt_fdd_readdata),

        .wp                         (floppy_wp),

        // floppy.v runs on `clock` (clk_chipset, fixed), so its step timer
        // must count that clock's real rate whatever the CPU setting. The
        // PCXT base divided it by the CPU speed select, which made a seek
        // 2x fast at 12 MHz and 4x at Turbo; FDD Turbo is the one switch
        // that is meant to shorten the mechanics.
        .clock_rate                 (clk_rate),

        .turbo                      (fdd_turbo),
        .force_ready                (fdc_force_ready),
        .request                    (fdd_request),

        .dbg_cmd_accepts            (fdc_dbg_accepts),
        .dbg_cmd_drops              (fdc_dbg_drops),
        .dbg_reply_left             (fdc_dbg_reply_left),
        .dbg_xfer                   (fdc_dbg_xfer),
        .dbg_command                (fdc_dbg_command),
        .dbg_sector_info            (fdc_dbg_sector_info),
        .dbg2                       (fdc_dbg2)
    );

    logic   [7:0]   fdc_dbg_accepts;
    logic   [7:0]   fdc_dbg_drops;
    logic   [3:0]   fdc_dbg_reply_left;
    logic   [14:0]  fdc_dbg_xfer;
    logic   [63:0]  fdc_dbg_command;
    logic   [16:0]  fdc_dbg_sector_info;
    logic   [29:0]  fdc_dbg2;
    // Where a failed floppy boot is parked: the engine state and how much
    // of the sector is still buffered, command-level counters, the SD-side
    // request bits, the LBA the request named, and the DMA handshake. A
    // stall in S_SD_* with request up says the softcore never served it;
    // fifo_count>0 with no acks says the 71071 never came.
    assign dbg_fdc = { 4'd0,
                       fdc_dbg_sector_info,
                       fdd_busy, fdd_interrupt, fdc_dma_enable,
                       fdd_dma_tc, fdd_dma_rw_ack, fdd_dma_req_wire,
                       fdd_request,
                       fdc_dbg_reply_left,
                       fdc_dbg_drops, fdc_dbg_accepts,
                       fdc_dbg_xfer };
    assign dbg_fdc_cmd = fdc_dbg_command;
    // floppy.v's execution view, one bit of glue appended: [0] is the TC
    // latch the 71071's terminal-count pulses set (floppy's own dma_tc
    // input is the same latch gated by the ack pulse); [30:1] carry
    // floppy.v's dbg2 unchanged, [31] pads -- see floppy.v's dbg2 comment
    // for the field map.
    assign dbg_fdc2 = {1'b0, fdc_dbg2, fdd_dma_tc};

    // The lamp's view of the sector request. floppy.v's request bits name the
    // command kind, not the drive -- the drive a pending request targets is
    // the in-flight command's selected_drive, which reaches this file in
    // dbg_sector_info[15] (the same bit mgmt register 0 reports as
    // FDD_LBA_DRIVE). Media is only tested at command start, so an eject
    // mid-command leaves the bit raised while the softcore drains the dying
    // transfer; count it for the lamp only while that drive still has media.
    assign fdd_media_req = |(fdd_request & {2{fdd_present[fdc_dbg_sector_info[15]]}});

    always_ff @(posedge clock)
    begin
        if (fdd_dma_ack)
            fdd_dma_req <= 1'b0;
        else if (cpu_ce_negedge)
            // The PC-98's DMAE flip-flop (0x94 bit 4) sits on the DRQ line:
            // the 765A may raise its request, but the 71071 only sees it
            // once the BIOS has armed DMA. Resampled each CE so a control
            // write closing the gate takes effect at the next negedge.
            fdd_dma_req <= fdd_dma_req_wire & fdc_dma_enable;
        else
            fdd_dma_req <= fdd_dma_req;
    end

    always_ff @(posedge clock)
    begin
        if ((fdd_io_read_1) && (~address_enable_n))
            fdd_readdata <= fdd_readdata_wire;
        else if (fdd_dma_read)
            fdd_readdata <= fdd_dma_readdata;
        else
            fdd_readdata <= fdd_readdata;
    end


    //
    // mgmt_readdata
    //
    // Reg 0xE of the floppy window used to carry the drive-noise event taps;
    // that feature is gone and the address now reads 0 (floppy.v itself
    // would answer 1 for it).
    wire        fdd_rsvd_e_cs = mgmt_fdd_cs && (mgmt_address[3:0] == 4'hE);

`ifdef ENABLE_OPNA
    assign mgmt_readdata = mgmt_scsi_cs ? mgmt_scsi_readdata
                         : mgmt_opna_cs ? mgmt_opna_readdata
                         : fdd_rsvd_e_cs ? 16'h0000 : mgmt_fdd_readdata;
`else
    // OPNA parked: its mgmt window must answer ABSENT, not alias onto the
    // floppy readback -- a stray 1 in OMGMT_CAPS's bit0 convinces the
    // firmware a board is fitted and every injection then burns a full
    // DISK_SPIN_LIMIT wait on a busy flag that never clears.
    assign mgmt_readdata = mgmt_scsi_cs ? mgmt_scsi_readdata
                         : mgmt_opna_cs ? 16'h0000
                         : fdd_rsvd_e_cs ? 16'h0000 : mgmt_fdd_readdata;
`endif


    //
    // data_bus_out
    //
    // The mux below registers every source one clock deep. For the FDC's
    // DMA-read byte that makes the bus three stages late overall (floppy
    // fifo head -> fdd_readdata -> data_bus_out), so the first clocks of
    // each io_read_n window still carry the previous byte. A 71071 memory
    // write strobe sampled inside that window lands the stale byte, which
    // is how byte 0 of every sector fill arrives as 0x00. fdd_dma_readdata
    // is the fifo head and is already registered inside the floppy, so it
    // is forwarded combinationally while a DMA read is in flight; every
    // other source keeps the registered path.
    logic   [7:0]   data_bus_out_q;
    logic           data_bus_out_from_chipset_q;

    always_ff @(posedge clock)
    begin
        if (~interrupt_acknowledge_n)
        begin
            // During the acknowledge the master either drives its own vector
            // or puts the slave's ID on the cascade lines and stands down --
            // data_bus_io is how the slave says it recognized itself.
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= (~interrupt2_data_bus_io) ? interrupt2_data_bus_out
                                                        : interrupt_data_bus_out;
        end
        else if ((~interrupt2_chip_select_n) && (~io_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= interrupt2_data_bus_out;
        end
        else if ((~interrupt_chip_select_n) && (~io_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= interrupt_data_bus_out;
        end
        else if ((~timer_chip_select_n) && (~io_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= timer_data_bus_out;
        end
        // BEFORE the 8255, and this order is the whole point.
        //
        // 0x31, 0x35 and 0x37 are the PPI's registers on a PC-98 as well, so
        // the chip answers them -- and its port C resets to zero. The ITF
        // reads bit 7 of 0x35 at F805D to tell a power-on from a return from
        // OUT 0F0h; zero means "resume", so it restored SS:SP from an
        // uninitialised 0000:0404 and RETF'd into nothing. On the hardware
        // that is a machine parked at FD807 with one I/O write to its name.
        //
        // The bench never had a PPI on those addresses, answered from its own
        // model, and booted -- which is exactly the kind of divergence a bench
        // is supposed to catch rather than create.
        else if (sysport_read)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= sysport_data;
        end
        // The CPU control pair: IN 0F0h the sound detect, IN 0F2h the gate
        // A20 status (np21w io/cpuio.c, cpuio_if0/cpuio_if2).
        else if (cpuif_read)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= cpuif_data;
        end
        // ARTIC: 0x5C-0x5F, the free-running counter games pace loops off.
        else if (artic_sel & ~io_read_n)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= artic_data;
        end
        // The keyboard 8251 at 0x41/0x43, claiming exactly those two ports.
        // The decode is exact so nothing above can collide with it; this
        // entry sits after the timer/interrupt/sysport ones only to keep the
        // mux's history.
        else if (kbd8251_read_select)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= kbd8251_read_data;
        end
        // Bus mouse 0x7FD9/B/D -- 7FDF reads stay unclaimed, like np21w.
        else if (busmouse_read_select)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= busmouse_read_data;
        end
        else if (scsi_rom_select && (~memory_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= scsi_rom_q;
        end
        else if (scsi_read_select)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= scsi_data_out;
        end
`ifdef ENABLE_OPNA
        else if (opna_read_select)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= opna_data_out;
        end
        else if (opna_a460_rd)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= {7'b0100_000, opna_extend};
        end
`endif
        else if (grcg_mode_cs & ~io_read_n)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= grcg_mode_rd;
        end
        else if (pg_a4_cs & ~io_read_n)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= {7'b0, gvram_disp_page};   // np21w gdc_ia4
        end
        else if (pg_a6_cs & ~io_read_n)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= {7'b0, gvram_access_page}; // np21w gdc_ia6
        end
        else if (gdc_stat_read)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= gdc_status;
        end
        else if (gdc_mode_read)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= (address[7:0] == 8'h68) ? pc98_mode1 : mode2_q;
        end
        else if (fdd_stub_read)
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= fdd_stub_data;
        end
        else if (tvram_mem_select && (~memory_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= tvram_cpu_q;
        end
        else if (cgwin_mem_select && (~memory_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= cgwin_q;
        end
        // CG data port (np21w cgrom_ia9): the glyph byte at the code/line/half
        // the guest last set on 0xA1/A3/A5. The gaiji RAM's read registers on
        // this clock, so the value settles while the read strobe is still low
        // and is captured here on the cycles that follow.
        else if ((address[15:0] == 16'h00A9) && (~io_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= cg_a9_data;
        end
        else if ((~floppy0_chip_select_n || fdd_dma_read) && (~io_read_n))
        begin
            data_bus_out_from_chipset_q <= 1'b1;
            data_bus_out_q <= fdd_readdata;
        end
        else
        begin
            data_bus_out_from_chipset_q <= 1'b0;
            data_bus_out_q <= 8'b00000000;
        end
    end

    always_comb
    begin
        // The fifo head is already registered inside the floppy, so it can
        // reach the bus combinationally for the whole acknowledged slot --
        // not only while io_read_n is low -- which removes every setup gap
        // a memory-write strobe could otherwise sample stale data through.
        // io_write_n stays high for a read byte; on a write byte it falls
        // inside the slot and hands the bus back to the registered path
        // before the memory data arrives.
        if (fdd_dma_ack && io_write_n)
        begin
            data_bus_out_from_chipset = 1'b1;
            data_bus_out = fdd_dma_readdata;
        end
        else
        begin
            data_bus_out_from_chipset = data_bus_out_from_chipset_q;
            data_bus_out = data_bus_out_q;
        end
    end

endmodule
