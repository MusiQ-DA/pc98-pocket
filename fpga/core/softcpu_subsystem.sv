//
// PicoRV32 softcore subsystem.
//
// A small RISC-V computer that services the disk controllers and draws the
// on-screen keyboard. It runs firmware from an on-chip ROM, with work RAM for its
// stack and buffers, and reaches the disk bridge (softcpu_fdd_bridge) through
// memory-mapped registers at 0x3xxxxxxx; the bridge pulls sectors from an APF
// dataslot and streams them into the floppy controller's mgmt FIFO. It
// also owns the OSD framebuffer, read out below in the video clock domain.
//
// The CPU runs on clk_pico, a clock derived from clk_sys by gating it down to a
// single-cycle pulse every six cycles (about 8.3 MHz). Every clk_pico edge is
// also a clk_sys edge, so a register written in the clk_pico domain is stable for
// the whole period and can be read from clk_sys logic without a synchroniser.
//
// Adapted from the softcore approach in the myc64-pocket and OpenFPGA ZX Spectrum
// Pocket cores.
//

module softcpu_subsystem (
    input clk_sys,   // clk_chipset, 50 MHz
    input clk_74a,   // APF bridge clock
    input reset,     // softcore reset: FPGA infrastructure not ready, independent of the guest reset
    // Firmware image load, from an SD data slot. The ROM's $readmemh contents
    // are the default; this overwrites them when a slot supplies a file.
    input        fw_wr_clk,
    input        fw_wr_en,
    input [13:0] fw_wr_addr,
    input [31:0] fw_wr_data,

    // Softcore clock, exported so core_top can clock the datatable's port A with it.
    output reg clk_pico,

    // floppy.v request flags (CHIPSET fdd_request): {write-pending, read-pending}
    input [1:0] fdd_request,

    // Mounted floppy image size in sectors, per drive (from the dataslot-update event).
    input [31:0] fdd0_disk_size,
    input [31:0] fdd1_disk_size,
    // Hard-disk image size in BYTES (the SCSI mount parses the file's header against it),
    // from the slot-5 dataslot-update event; 0 until the host binds an image.
    input [31:0] hdd0_disk_bytes,

    // Datatable port A, routed on to the disk bridge (softcpu_fdd_bridge) where the
    // firmware reads the Settings (and rhythm) slot sizes by id.
    output  [9:0] datatable_addr,
    output [31:0] datatable_data,
    output        datatable_wren,
    input  [31:0] datatable_q,

    // Per-floppy-drive image-rebind toggle: flips on every dataslot update so the
    // firmware re-mounts a swapped image even at an unchanged size.
    input        fdd0_rebind,
    input        fdd1_rebind,
    input        hdd0_rebind,     // the same toggle for the hard disk (slot 5)
    input        rom_load_err,    // a ROM byte was lost on its way into the SDRAM

    // Management-bus master to floppy.v via CHIPSET
    output [15:0] mgmt_addr,
    output [15:0] mgmt_dout,
    output        mgmt_wr,
    output        mgmt_rd,
    input  [15:0] mgmt_din,
    input         mgmt_stall,

    // APF host DMA into the disk bridge RAM
    input         bridge_wr,
    input  [31:0] bridge_addr,
    input  [31:0] bridge_wr_data,

    // APF target-dataslot transfer handshake
    output        target_dataslot_read,
    output        target_dataslot_write,
    output [15:0] target_dataslot_id,
    output [31:0] target_dataslot_slotoffset,
    output [31:0] target_dataslot_bridgeaddr,
    output [31:0] target_dataslot_length,
    input         target_dataslot_ack,
    input         target_dataslot_done,
    input   [2:0] target_dataslot_err,

    output [31:0] bridge_rd_data_out,

    // OSD overlay: framebuffer read out in the video clock domain (clk_pix),
    // located by the raster counters from the video output stage. The CPU write
    // side of the framebuffer lands in clk_pico.
    input         clk_pix,
    input   [9:0] osd_hcnt,
    input   [9:0] osd_vcnt,
    output  [3:0] osd_palette_idx,
    output        osd_in_area,

    // Controller-1 buttons in; OSD-shown flag out (both firmware-facing).
    input  [15:0] cont1_key,
    input   [7:0] dock_key_code,  // last docked-keyboard make, for the key picker
    input         dock_key_ext,   // its E0 flag
    input         dock_key_stb,   // toggles per docked make; firmware change-detects it
    input         osd_open_req,   // bridge 0x54 written: every setting back to its default
    input         pc_reset_req,   // interact "Reset PC" is holding the guest in reset
    input   [9:0] raster_w,       // presented raster size, for overlay placement
    input   [9:0] raster_h,
    input         dataslots_ready, // APF has finished the initial dataslot load
    output        soft_guest_hold, // boot-master guest reset: held until settings are staged
    output        soft_vid_blank,  // bit1 of the same register: force the presented frame dark
    output        scsi_media,      // firmware's HDD-mounted flag, for the disk lamp's scsi gate
    // The drawing server's view of the two GDCs, already in this domain via
    // the synchronisers below; the done LEVEL the engine writes back.
    input   [1:0]  gdc_draw_req,
    input   [1:0]  gdc_draw_busy,
    input  [15:0]  gdc_draw_ops,
    input [511:0]  gdc_draw_snaps,
    output  [1:0]  gdc_srv_done_levels,

    // The guest-VRAM service channel: the firmware's vr_read8/vr_write8
    // (firmware/gdc_service.c) drive 0x5000_0000-0x5000_000C and the GVRAM
    // sequencer in CHIPSET runs the byte op -- through the GRCG/EGC charger
    // when one is armed, which is what the drawing engine wants.
    output           st_req,
    output           st_we,
    output           st_raw,
    output    [19:0] st_addr,
    output     [7:0] st_wdata,
    input            st_done,
    input      [7:0] st_rdata,
    input      [7:0] accel_status,
    output        osd_active,
    output        osd_disk_led,
    output  [1:0] osd_extmem,
    output        osd_dbl_skip,
    output        osd_fdd_turbo,
    output        osd_cpu_cache,        // z86's cache enable (Settings > CPU Cache)
    // JTAG readout of the whole settings array, four bytes per group:
    // osd_set_word = {set[4g+3], set[4g+2], set[4g+1], set[4g]} for g = sel.
    // clk_pico-domain values, quasi-static: the probe samples them raw.
    input   [2:0] osd_set_sel,
    output [31:0] osd_set_word,
    // Machine configuration, composed from the Settings rows into the bytes
    // the guest actually reads: DIP switch 2 on port 0x31 and the three
    // memory-switch cells pc98_tvram exposes.
    output  [7:0] osd_dipsw2,
    output  [7:0] osd_a3fea,
    output  [7:0] osd_a3fee,
    output  [7:0] osd_a3ff2,

    // Virtual-keyboard key event: {make, Set-2 code}, with a strobe that toggles
    // per firmware write so pocket_keyboard pushes exactly one queue entry.
    output  [8:0] vkb_key,
    output        vkb_stb,

    // Machine settings edited in the OSD, driven out to core_top (clk_sys), one output per wired
    // setting; the indices into osd_settings[] below match settings_ui.c's SET_* enum.
    output  [2:0] osd_palette,
    output  [1:0] osd_cpu_speed,
    output  [1:0] osd_bios_wr,
    output  [1:0] osd_boost,
    output  [1:0] osd_spk_vol,
    output  [1:0] osd_stereo,

    output  [1:0] osd_gamepad,
    output  [1:0] osd_mouse_speed,

    // Per-control key config {ext, Set-2 code}, one 9-bit entry per D-pad direction and button,
    // read out by pocket_keyboard one entry at a time (key_cfg_idx -> key_cfg_q, one clk_sys of
    // latency). key_cfg_diag: a diagonal D-pad preset is loaded (ids 11-14 not all unmapped).
    // Slot ids are documented at KEYCFG_REG.
    input   [3:0] key_cfg_idx,
    output  [8:0] key_cfg_q,
    output        key_cfg_diag,

    // JTAG-probe window into this domain (core_top slot 0x2A): fetch/poll
    // counters plus the OSD-request and trap flags -- the only way to tell a
    // dead softcore from a dead OSD path from outside.
    output [31:0] dbg_pico
);

    //
    // CPU clock: gate clk_sys down to one pulse every six cycles, about 8.3 MHz.
    //
    reg [2:0] clk_div;
    always @(posedge clk_sys) begin
        clk_div  <= (clk_div == 3'd5) ? 3'd0 : clk_div + 3'd1;
        clk_pico <= (clk_div == 3'd0);
    end

    //
    // The 0x2000_0000 status word (buttons, the docked-key picker tap, the
    // OSD request, dataslots_ready) comes from clk_sys registers that change
    // whenever their own logic says -- pocket_keyboard's kbd_code/kbd_ext/
    // kbd_stb on any USB make. Read raw, a change on the clk_sys edge that
    // IS the clk_pico edge races the capture: clk_pico leaves a fabric
    // register, so it reaches the softcore ~6 ns after clk_sys, and that
    // skew is the -2.2 ns clk_pico hold violation CI #1121 reported
    // (kbd_code[3] -> picorv32 decoded_imm_j/reg_out); a fit that pads it
    // still lets one read see a new kbd_stb beside the old kbd_code.
    //
    // So the word is re-registered on clk_sys at ONE fixed phase of clk_div,
    // all 32 bits on the same edge. clk_pico rises on the clk_sys edge that
    // takes clk_div 0 -> 1; cont1_word updates on the 2 -> 3 edge, two
    // clk_sys cycles after one clk_pico edge and four before the next. Every
    // read therefore sees one coherent snapshot (stb and code from the same
    // instant), and core_constraints.sdc times these registers against
    // clk_pico with the real 4-cycle setup / 2-cycle hold window.
    reg [31:0] cont1_word;
    always @(posedge clk_sys) begin
        if (clk_div == 3'd2)
            cont1_word <= {3'd0, dock_key_stb, dock_key_ext, dataslots_ready,
                           osd_open_req, pc_reset_req, dock_key_code, cont1_key};
    end

    //
    // PicoRV32 CPU. RV32IM: the firmware is built for -march=rv32im with no
    // libgcc, so the CPU must provide both the multiplier and the divider. No
    // compressed ISA, no interrupts.
    //
    wire        cpu_mem_valid;
    wire        cpu_mem_instr;
    reg         cpu_mem_ready;
    wire [31:0] cpu_mem_addr;
    wire [31:0] cpu_mem_wdata;
    wire  [3:0] cpu_mem_wstrb;
    reg  [31:0] cpu_mem_rdata;
    // PicoRV32 trap output, deliberately unmonitored: the softcore should never trap, and
    // Reset PC is the recovery if it somehow does.
    wire        cpu_trap;

    // The built-in timer interrupt drives the OSD service (see the firmware irq handler),
    // so a disk transfer can block without starving the keyboard. No external IRQ lines.
    picorv32 #(
        .COMPRESSED_ISA(0),
        .ENABLE_IRQ(1),
        .ENABLE_MUL(1),
        // No divider. picorv32_pcpi_div was 216 ALMs and this firmware had six
        // division instructions -- two menu wraps and the disk services'
        // LBA-to-CHS maths -- all of which are now compares and a
        // shift-subtract helper (gdc_service.c's udiv32). The multiplier stays:
        // seventeen uses, and
        // it is inside the core rather than a separate 216-ALM block. Verified
        // by objdump: the image contains no div/divu/rem/remu.
        .ENABLE_DIV(0),
        // The fast multiplier is a DSP block instead of ~140 ALMs of
        // iterative shift-add; firmware never notices the cycle gain.
        .ENABLE_FAST_MUL(1),
        // Fit headroom: the trap output is deliberately unmonitored (see the
        // cpu_trap wire above), so the misalign/illegal-insn catchers buy
        // nothing, and rdcycle in vkb_ui.c reads only the low word.
        .CATCH_MISALIGN(0),
        .CATCH_ILLINSN(0),
        .ENABLE_COUNTERS64(0),
        // ... and rdcycle is the only counter it reads (objdump: no
        // rdinstret), so the 32-bit instret counter and its adder go.
        .ENABLE_COUNTERS_INSTR(0),
        // One shift step per cycle instead of two: shifts >=4 bits take up
        // to 31 cycles instead of 16. The firmware's hot loops barely shift
        // (udiv32's restoring-divide loop shifts 1 bit and is not a hot
        // path), so this trades a little softcore speed for ~20-40 ALMs.
        .TWO_STAGE_SHIFT(0)
    ) pico (
        .clk       (clk_pico),
        .resetn    (~reset),
        .trap      (cpu_trap),
        .irq       (32'd0),
        .mem_valid (cpu_mem_valid),
        .mem_instr (cpu_mem_instr),
        .mem_ready (cpu_mem_ready),
        .mem_addr  (cpu_mem_addr),
        .mem_wdata (cpu_mem_wdata),
        .mem_wstrb (cpu_mem_wstrb),
        .mem_rdata (cpu_mem_rdata),
        .pcpi_wr   (1'b0),
        .pcpi_rd   (32'd0),
        .pcpi_wait (1'b0),
        .pcpi_ready(1'b0)
    );

    //
    // Address decode. ROM at 0x0xxxxxxx, work RAM at 0x1xxxxxxx, status/control at
    // 0x2xxxxxxx, the disk bridge at 0x3xxxxxxx, the OSD framebuffer at 0x4xxxxxxx,
    // the OSD font at 0x7xxxxxxx.
    //
    wire sel_rom    = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h0);
    wire sel_ram    = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h1);
    wire sel_status = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h2);


    wire sel_fdd    = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h3);
    wire sel_fb     = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h4);
    // Region 0x7: the OSD font load window (see the font RAM below). Not 0x6:
    // that prefix is the bridge RAM's APF-side address space (FDD_BRIDGE_BASE),
    // which the CPU never addresses directly but which shares a number with it
    // in every datasheet that matters.
    wire sel_font   = cpu_mem_valid && (cpu_mem_addr[31:28] == 4'h7);

    // The drawing server's handshake synchronisers: req/busy cross from the
    // chipset domain (quasi-static -- the engine holds each state for
    // microseconds), and the done LEVEL the engine writes toggles per
    // command; Peripherals edge-detects its synchronized rise.
    logic [1:0] draw_req_s1 = 2'b00, draw_req_s = 2'b00;
    logic [1:0] draw_busy_s = 2'b00;
    reg   [1:0] gdc_srv_done_levels_r = 2'b00;
    always @(posedge clk_pico) begin
        draw_req_s1  <= gdc_draw_req;
        draw_req_s   <= draw_req_s1;
        draw_busy_s  <= gdc_draw_busy;
        if (cpu_mem_valid && cpu_mem_wstrb[0] && cpu_mem_addr == 32'h5000_015C)
            gdc_srv_done_levels_r[0] <= cpu_mem_wdata[0];
        if (cpu_mem_valid && cpu_mem_wstrb[0] && cpu_mem_addr == 32'h5000_019C)
            gdc_srv_done_levels_r[1] <= cpu_mem_wdata[0];
    end
    assign gdc_srv_done_levels = gdc_srv_done_levels_r;

    // The guest-VRAM self-test/service window -- the register half of the
    // channel removed with sdram_selftest_master in dabf4e1 and now back as
    // the GVRAM sequencer's svc port. Exact-word decode, not a region: the
    // drawing server's registers live at 0x5000_0140+ in this same nibble,
    // and the removed version's whole-region claim would shadow them.
    //
    //   0x5000_0000  W  guest byte address (20 bits)
    //   0x5000_0004  W  write data (8 bits)
    //   0x5000_0008  W  trigger: low two bits nonzero launches; bit0 = write
    //   0x5000_000C  R  {23'b0, req-in-flight, rdata[7:0]} -- the sequencer's
    //                    svc_done clears the pending bit; reads poll it.
    //   0x5000_0010  R  charger state: {4'b0, access_page, egc, rmw, grcg}
    //
    // The request holds until the sequencer acks, and a trigger write while
    // one is in flight is ignored -- same shape as the removed master's.
    reg        st_req_r   = 1'b0;
    reg        st_we_r    = 1'b0;
    reg        st_raw_r   = 1'b0;
    reg [19:0] st_addr_r  = 20'd0;
    reg [7:0] st_wdata_r = 8'd0;
    // Witness regs: capture the TRIGGER STORE's own fingerprint at the
    // accepted launch -- {wstrb, wdata[15:0]} plus wdata[7:0] -- because the
    // firmware only ever stores 1/2 there, so whatever the bus carried is
    // the decisive split for a parked raw arm. They are parked onto
    // st_addr/st_wdata when the op's st_done retires it (the seq latched
    // the operands at accept, and no module-boundary nets are free: a new
    // output port here trips the VPR tdc_util crash again). A parked 0x3f
    // then reads {trig wstrb, trig wdata[15:0], trig wdata[7:0], req,we,
    // raw}: a clean sw-1 parks 0xF0001/0x01, a raw sw-5 parks 0xF0005/0x05,
    // an sb-5 parks 0x10505/0x05, an s5=0x2FF leak parks 0xF02FF/0xFF.
    reg [19:0] st_taddr_r = 20'd0;
    reg  [7:0] st_tbyte_r = 8'd0;
    wire       st_trig    = cpu_mem_valid && cpu_mem_wstrb[0] &&
                            (cpu_mem_addr == 32'h5000_0008);
    always @(posedge clk_pico) begin
        if (reset) begin
            st_req_r   <= 1'b0;
            st_we_r    <= 1'b0;
            st_raw_r   <= 1'b0;
            st_addr_r  <= 20'd0;
            st_wdata_r <= 8'd0;
            st_taddr_r <= 20'd0;
            st_tbyte_r <= 8'd0;
        end else begin
            // Park first so a same-cycle new operand store wins.
            if (st_req_r && st_done) begin
                st_addr_r  <= st_taddr_r;
                st_wdata_r <= st_tbyte_r;
            end
            if (cpu_mem_valid && cpu_mem_wstrb[0]) begin
                if (cpu_mem_addr == 32'h5000_0000)
                    st_addr_r  <= cpu_mem_wdata[19:0];
                if (cpu_mem_addr == 32'h5000_0004)
                    st_wdata_r <= cpu_mem_wdata[7:0];
            end
            if (st_trig && !st_req_r && (cpu_mem_wdata[1:0] != 2'b00)) begin
                st_we_r  <= cpu_mem_wdata[0];
                // bit2 = bypass the charger: the GDC engine's WDAT is a raw
                // write into video memory in np21w (io/gdc_sub.c
                // gdcsub_write), not an access through the EGC/GRCG path.
                st_raw_r   <= cpu_mem_wdata[2];
                st_taddr_r <= {cpu_mem_wstrb, cpu_mem_wdata[15:0]};
                st_tbyte_r <= cpu_mem_wdata[7:0];
                st_req_r   <= 1'b1;
            end else if (st_req_r && st_done) begin
                st_req_r <= 1'b0;
            end
        end
    end
    // The LINE engine (pc98_gdc_draw): np21w's gdcsub_vectl in hardware.
    // The firmware still decodes the slave's command, stores np21w's x/y at
    // 0x5000_0020 and the launch word at 0x5000_002C (the engine takes the
    // rest from the slave's snapshot, static until the retire) and polls
    // 0x5000_002C until it drops; meanwhile the engine owns the service
    // channel and issues the same byte ops vr_read8/vr_write8 did.
    // Ready-qualified so the two-cycle store fires once.
    wire        ln_busy, ln_req, ln_we;
    wire [19:0] ln_addr;
    wire  [7:0] ln_wdata;
    pc98_gdc_draw u_gdc_draw (
        .clk      (clk_pico),
        .reset    (reset),
        .wr       (cpu_mem_valid && cpu_mem_ready && cpu_mem_wstrb[0] &&
                   (cpu_mem_addr[31:4] == 28'h5000_002)),
        .wr_sel   (cpu_mem_addr[3:2]),
        .wr_data  (cpu_mem_wdata),
        .snap     (gdc_draw_snaps[511:256]),
        .busy     (ln_busy),
        .st_req   (ln_req),
        .st_we    (ln_we),
        .st_addr  (ln_addr),
        .st_wdata (ln_wdata),
        .st_done  (st_done),
        .st_rdata (st_rdata)
    );

    assign st_req   = st_req_r | ln_req;
    assign st_we    = ln_busy ? ln_we    : st_we_r;
    assign st_raw   = ~ln_busy & st_raw_r;
    assign st_addr  = ln_busy ? ln_addr  : st_addr_r;
    assign st_wdata = ln_busy ? ln_wdata : st_wdata_r;

    // OSD control at 0x20000004: bit0 = overlay shown.
    reg osd_active_r = 1'b0;
    always @(posedge clk_pico) begin
        if (reset)
            osd_active_r <= 1'b0;
        else if (sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[4:2] == 3'd1)
            osd_active_r <= cpu_mem_wdata[0];
    end
    assign osd_active = osd_active_r;

    // Boot-master guest hold at 0x2000001C: powers up asserted so the guest stays in reset until
    // the firmware releases it (writes 0); the firmware writes 1 to re-assert it for an
    // orchestrated guest reset. Re-armed only by the softcore reset, not a guest reset.
    // Bit 1 forces the presented picture dark while it is set: the raster is free-running, so
    // the GDC keeps scanning the old VRAM through a reset and the dead screen stays up until
    // the BIOS repaints over it, unless the output is blanked.
    reg soft_guest_hold_r = 1'b1;
    reg soft_vid_blank_r  = 1'b0;
    always @(posedge clk_pico) begin
        if (reset) begin
            soft_guest_hold_r <= 1'b1;
            soft_vid_blank_r  <= 1'b0;
        end else if (sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[4:2] == 3'd7) begin
            soft_guest_hold_r <= cpu_mem_wdata[0];
            soft_vid_blank_r  <= cpu_mem_wdata[1];
        end
    end
    assign soft_guest_hold = soft_guest_hold_r;
    assign soft_vid_blank  = soft_vid_blank_r;

    // HDD-mounted flag at 0x20000030, bit0: the firmware's "an image is fitted"
    // for the on-screen disk lamp. The SCSI poll answers the option ROM's TEST
    // UNIT READY probes even on an empty machine, and every probe still toggles
    // the request line -- this bit is how the lamp tells a real transfer from
    // one of those. Its own address rather than a spare bit in SOFT_GUEST_HOLD
    // et al., because the firmware writes those registers whole-word.
    reg scsi_media_r = 1'b0;
    always @(posedge clk_pico) begin
        if (reset)
            scsi_media_r <= 1'b0;
        else if (sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[7:0] == 8'h30)
            scsi_media_r <= cpu_mem_wdata[0];
    end
    assign scsi_media = scsi_media_r;

    // Compositor origin at 0x20000014: {y[25:16], x[9:0]}, the raster position of
    // the framebuffer's top-left; the firmware derives it from the presented
    // raster size (read back at 0x20000018).
    reg [9:0] osd_org_x = 10'd0;
    reg [9:0] osd_org_y = 10'd0;
    always @(posedge clk_pico) begin
        if (reset) begin
            osd_org_x <= 10'd0;
            osd_org_y <= 10'd0;
        end else if (sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[4:2] == 3'd5) begin
            osd_org_x <= cpu_mem_wdata[9:0];
            osd_org_y <= cpu_mem_wdata[25:16];
        end
    end

    // Virtual-keyboard key event, written by the firmware at 0x20000008. The CPU
    // holds a store across two clk_pico cycles, so the write is edge-detected to
    // toggle the strobe exactly once; pocket_keyboard reads the strobe directly
    // (clk_pico is a gated clk_sys) and turns each toggle into one queue push.
    wire      vkb_wr = sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[4:2] == 3'd2;
    reg       vkb_wr_d  = 1'b0;
    reg [8:0] vkb_key_r = 9'd0;
    reg       vkb_stb_r = 1'b0;
    always @(posedge clk_pico) begin
        if (reset) begin
            vkb_wr_d  <= 1'b0;
            vkb_key_r <= 9'd0;
            vkb_stb_r <= 1'b0;
        end else begin
            vkb_wr_d <= vkb_wr;
            if (vkb_wr && !vkb_wr_d) begin
                vkb_key_r <= cpu_mem_wdata[8:0];
                vkb_stb_r <= ~vkb_stb_r;
            end
        end
    end
    assign vkb_key = vkb_key_r;
    assign vkb_stb = vkb_stb_r;

    // OSD-edited machine settings, written by the firmware at 0x2000000C as {index[12:8],
    // value[7:0]} into a small register file; the index order matches settings_ui.c's SET_* enum.
    // A plain value latch: the two-cycle PicoRV32 store just writes the same value twice, so no
    // strobe or edge-detect is needed. Only the settings wired to an output leave this module.
    // The file deliberately survives machine resets (registers power up 0): reset-latched
    // consumers sample it at reset release, before the restarted firmware can re-push
    // values.
    // The index order is the firmware's SET_* enum (settings_ui.c): index 6 is
    // the retired Lo-tech EMS slot, reused for FDD turbo, and 7 is the retired
    // EMS-frame slot, reused for the 200-line presentation.
    localparam SET_IDX_CPU_SPEED = 5'd0;   // System
    localparam SET_IDX_BIOS_WR   = 5'd1;
    localparam SET_IDX_BOOST     = 5'd2;   // Audio & Video
    localparam SET_IDX_SPK_VOL   = 5'd3;
    localparam SET_IDX_STEREO    = 5'd4;
    localparam SET_IDX_DISPLAY   = 5'd5;
    // The slot's resting value in old blobs is 1 (the reserved entry's
    // default), so the firmware stores Off at index 1 and the bit below is
    // inverted: slot 0 = turbo on, slot 1 = authentic pacing. Power-up rests
    // at turbo-on until the first push lands -- harmless, the guest is held
    // in reset while settings are staged.
    localparam SET_IDX_FDD_TURBO = 5'd6;   // Hardware: floppy seek/sector pacing
    localparam SET_IDX_MODE200   = 5'd7;   // 200-line presentation: 0 = double, 1 = skip
    localparam SET_IDX_DISK_LED  = 5'd10;  // on-screen access lamp
    localparam SET_IDX_EXTMEM    = 5'd11;  // Ext Memory above 1 MB: 0 none, 1 8 MB, 2 4 MB, 3 2 MB (z86_cache ext_size)
    // Index 12 was the firmware's Drive Sound row, now retired; the slot
    // stays reserved (SET_RSVD_12) so the persisted indices below do not move.
    localparam SET_IDX_TXT_LINES = 5'd13;  // 0 = 25 rows / 1 = 20 rows (dipsw2 bit 3)
    localparam SET_IDX_TXT_COLS  = 5'd14;  // 0 = 80 cols / 1 = 40 cols (dipsw2 bit 2)
    localparam SET_IDX_BOOT_BSC  = 5'd15;  // 0 = disks first / 1 = ROM BASIC (inverted dipsw2 bit 0)
    localparam SET_IDX_BOOT_DEV  = 5'd16;  // A3FF2 high nibble: 0 std / 2 = 640K FD / 4 = 1M FD / 8 = BASIC / A = HD1 / B = HD2 / C = SCSI
    localparam SET_IDX_RAM_SZ    = 5'd17;  // 1-5 = 128-640 KB in 128 KB units (0 = unset -> 640)
    localparam SET_IDX_DEL_BS    = 5'd18;  // A3FEA bit 7: DEL key emits BS
    localparam SET_IDX_EXTROM    = 5'd19;
    localparam SET_IDX_CPU_CACHE = 5'd20;  // 0 = z86 cache on (default), 1 = off  // A3FEE bit 4: option ROM present in the D0000 window
    // index 8 is the D-pad preset, delivered through key_cfg rather than an osd_settings slot.
    localparam SET_IDX_GAMEPAD   = 5'd9;   // Controls
    localparam SET_IDX_MOUSE_SPEED = 5'd12; // Hardware
    reg [7:0] osd_settings [0:31];
    wire settings_wr = sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[4:2] == 3'd3;
    always @(posedge clk_pico) begin
        if (settings_wr) begin
            osd_settings[cpu_mem_wdata[12:8]] <= cpu_mem_wdata[7:0];
        end
    end
    assign osd_palette   = osd_settings[SET_IDX_DISPLAY][2:0];
    assign osd_cpu_speed = osd_settings[SET_IDX_CPU_SPEED][1:0];
    assign osd_bios_wr   = osd_settings[SET_IDX_BIOS_WR][1:0];
    assign osd_boost     = osd_settings[SET_IDX_BOOST][1:0];
    assign osd_spk_vol   = osd_settings[SET_IDX_SPK_VOL][1:0];
    assign osd_stereo    = osd_settings[SET_IDX_STEREO][1:0];

    assign osd_gamepad   = osd_settings[SET_IDX_GAMEPAD][1:0];
    assign osd_mouse_speed = osd_settings[SET_IDX_MOUSE_SPEED][1:0];
    assign osd_disk_led  = osd_settings[SET_IDX_DISK_LED][0];
    assign osd_extmem    = osd_settings[SET_IDX_EXTMEM][1:0];
    assign osd_dbl_skip  = osd_settings[SET_IDX_MODE200][0];
    assign osd_fdd_turbo = ~osd_settings[SET_IDX_FDD_TURBO][0];
    // Inverted: a byte no firmware wrote (older images stop at index 19)
    // reads 0, and that must leave the cache on.
    assign osd_cpu_cache = ~osd_settings[SET_IDX_CPU_CACHE][0];
    assign osd_set_word  = {osd_settings[{osd_set_sel, 2'd3}], osd_settings[{osd_set_sel, 2'd2}],
                            osd_settings[{osd_set_sel, 2'd1}], osd_settings[{osd_set_sel, 2'd0}]};

    // Probe-visible liveness (clk_pico domain, read raw from clk_sys -- pico
    // regs hold for the whole pico period so the sample is clean). A frozen
    // fetch count is a dead softcore; a frozen poll count with a moving
    // fetch count is a wedged main loop; the sticky bits keep one-cycle
    // events. Free-running from power-up: guest resets must not wipe the
    // evidence of what the softcore was doing.
    reg [15:0] pico_fetch_cnt = 16'd0;
    reg  [7:0] pico_poll_cnt  = 8'd0;
    reg        pico_osd_seen  = 1'b0;
    reg        pico_trap_seen = 1'b0;
    always @(posedge clk_pico) begin
        if (cpu_mem_valid && cpu_mem_ready && cpu_mem_instr)
            pico_fetch_cnt <= pico_fetch_cnt + 16'd1;
        if (sel_status && cpu_mem_ready && (cpu_mem_addr == 32'h2000_0000)
            && (cpu_mem_wstrb == 4'b0000))
            pico_poll_cnt <= pico_poll_cnt + 8'd1;
        pico_osd_seen  <= pico_osd_seen  | cont1_word[25];   // osd_open_req, staged
        pico_trap_seen <= pico_trap_seen | cpu_trap;
    end
    assign dbg_pico = {pico_fetch_cnt, pico_poll_cnt,
                       2'b00, osd_cpu_speed,
                       pico_osd_seen, pico_trap_seen, cpu_trap, osd_open_req};

    // Machine configuration bytes. Bits the Settings rows do not own are
    // pinned to the 0xE3 / 0x04 / 0x00 / 0x01 defaults the machine has always
    // shipped: dipsw2 bit 4 must stay clear (it asks the ROM to re-initialise
    // the memory switch, which the tvram write-protects) and bit 1 set (it
    // skips the BIOS's 286 protected-mode sizing block). An unwritten
    // osd_settings word reads zero, and every compose below is arranged so
    // that zero means the default byte.
    assign osd_dipsw2 = {3'b111, 1'b0,
                         osd_settings[SET_IDX_TXT_LINES][0],
                         osd_settings[SET_IDX_TXT_COLS][0],
                         1'b1, ~osd_settings[SET_IDX_BOOT_BSC][0]};
    wire [2:0] ram_units = ((osd_settings[SET_IDX_RAM_SZ] >= 8'd1)
                         && (osd_settings[SET_IDX_RAM_SZ] <= 8'd5))
                         ? 3'(osd_settings[SET_IDX_RAM_SZ][2:0] - 3'd1)
                         : 3'd4;
    assign osd_a3fea  = {osd_settings[SET_IDX_DEL_BS][0], 4'b0000, ram_units};
    assign osd_a3fee  = {3'b000, osd_settings[SET_IDX_EXTROM][0], 4'b0000};
    // BOOT_DEV packs the SW5 nibble values without holes so the Settings row
    // can be a plain list: 0 = std, 1 = 640K FD, 2 = 1M FD, 3 = BASIC,
    // 4 = HD#1, 5 = HD#2, 6 = SCSI HD.
    logic [3:0] boot_nib;
    always_comb begin
        case (osd_settings[SET_IDX_BOOT_DEV])
            8'd1:    boot_nib = 4'h2;
            8'd2:    boot_nib = 4'h4;
            8'd3:    boot_nib = 4'h8;
            8'd4:    boot_nib = 4'hA;
            8'd5:    boot_nib = 4'hB;
            8'd6:    boot_nib = 4'hC;
            default: boot_nib = 4'h0;
        endcase
    end
    assign osd_a3ff2  = {boot_nib, 4'h1};

    // Per-control key config, written at KEYCFG_REG (0x20000020) as {id[12:9], ext[8], code[7:0]}.
    // pocket_keyboard reads one 9-bit {ext, code} per D-pad direction (ids 0-3) and button (ids 4-10);
    // the firmware key-binding and D-pad-preset code fill it. Separate from osd_settings so a scancode
    // never shares a byte with an option value.
    // A 16x9 block RAM, not 144 flops and a 16:1 mux: the keyboard scan reads one id per clock.
    (* ramstyle = "M10K" *) reg [8:0] key_cfg [0:15];
    reg  [8:0] key_cfg_q_r = 9'd0;
    reg  [3:0] key_diag_nz = 4'd0;
    wire keycfg_wr = sel_status && cpu_mem_wstrb[0] && cpu_mem_addr[5:2] == 4'd8;
    wire [3:0] keycfg_id = cpu_mem_wdata[12:9];
    always @(posedge clk_pico) begin
        if (keycfg_wr) begin
            key_cfg[keycfg_id] <= cpu_mem_wdata[8:0];
            if (keycfg_id >= 4'd11 && keycfg_id <= 4'd14)
                key_diag_nz[2'(keycfg_id - 4'd11)] <= |cpu_mem_wdata[7:0];
        end
    end
    always @(posedge clk_sys)
        key_cfg_q_r <= key_cfg[key_cfg_idx];
    assign key_cfg_q    = key_cfg_q_r;
    assign key_cfg_diag = |key_diag_nz;

    //
    // Memory ready. The ROM read is registered, so it needs two clk_pico cycles;
    // RAM completes in one. Any other (undecoded) access still gets a ready, so a
    // stray load or store cannot wedge the CPU.
    //
    reg [1:0] rom_wait_cnt;
    reg       cpu_mem_ready_rom;
    reg       cpu_mem_ready_other;

    always @(posedge clk_pico) begin
        if (reset) begin
            rom_wait_cnt      <= 0;
            cpu_mem_ready_rom <= 0;
        end else if (sel_rom) begin
            if (rom_wait_cnt == 0 && cpu_mem_valid)
                rom_wait_cnt <= 1;
            else if (rom_wait_cnt == 1) begin
                rom_wait_cnt      <= 0;
                cpu_mem_ready_rom <= 1;
            end else
                cpu_mem_ready_rom <= 0;
        end else begin
            rom_wait_cnt      <= 0;
            cpu_mem_ready_rom <= 0;
        end
    end

    always @(posedge clk_pico) begin
        if (reset)
            cpu_mem_ready_other <= 0;
        else
            cpu_mem_ready_other <= ~cpu_mem_ready_other & cpu_mem_valid & ~sel_rom;
    end

    assign cpu_mem_ready = cpu_mem_ready_rom | cpu_mem_ready_other;

    //
    // Firmware ROM, initialised from the built firmware image.
    // The path is relative to the Quartus project directory (src/fpga).
    //
    wire [31:0] rom_rdata;

    sprom #(
        .aw(14),
        .dw(32),
        // 12288 words = 48 KB. OPNA brought the rhythm loader, the ADPCM-A
        // encoder (and, once, the drive-noise service), which the 32 KB image no
        // longer held; the M10K budget (~70 blocks free) has the room and
        // the data_loader's fw_word widens the same way.
        .numwords(12288),
        .MEM_INIT_FILE("../firmware/firmware.vh")
    ) pico_rom (
        .clk  (clk_pico),
        .rst  (reset),
        .ce   (sel_rom),
        .oe   (1'b1),
        .addr (cpu_mem_addr[15:2]),
        .dout (rom_rdata),
        .wr_clk  (fw_wr_clk),
        .wr_en   (fw_wr_en),
        .wr_addr (fw_wr_addr),
        .wr_data (fw_wr_data)
    );

    //
    // Work RAM: 2 KB as four byte lanes (512 x 8 each), so byte and halfword
    // stores land through cpu_mem_wstrb. Registered read, one clk_pico of
    // latency.
    //
    // It ran as one 512 x 32 byte-enabled altsyncram for one build, for the
    // two M10K blocks that would save (8 -> 2). Hardware said no: the machine
    // came up black with the guest held, which is what a CPU whose memory
    // returns the wrong bytes looks like -- and byte enables with an
    // unregistered output is exactly the corner a behavioural simulation stub
    // cannot disagree about. Until that corner is understood, the shape that
    // has been on hardware since run#371 is the one that ships: four M10K
    // blocks instead of two, and the difference is not worth a dead machine.
    //
    // The size is the measured one: .data + .bss come to 1149 bytes and the
    // deepest stack the image can reach is about 656 bytes -- the 384-byte
    // live chain at its deepest point (main -> gdc_poll -> (pset_at) ->
    // svc_yield -> scsi_poll -> scsi_probe, a service nested in another's
    // yield) plus the 272-byte interrupt chain (irq -> vkb_ui_tick ->
    // settings_input -> vkb_ui_open_picker -> vkb_draw_keyboard -> ...).
    // Both come from -fstack-usage frames walked over the call graph; 2 KB
    // leaves ~240 bytes (~110 with ENABLE_OPNA) over the worst case.
    //
    // The lanes ignore address bits above [10], so a stray access past
    // 0x100007FF aliases here rather than faulting. The linker script's 2K RAM
    // keeps the firmware (and its stack top) inside the window.
    //
    wire [8:0] ram_word_addr = cpu_mem_addr[10:2];

    reg [7:0] ram0 [0:511];
    reg [7:0] ram1 [0:511];
    reg [7:0] ram2 [0:511];
    reg [7:0] ram3 [0:511];

    reg [7:0] ram0_q, ram1_q, ram2_q, ram3_q;

    always @(posedge clk_pico) begin
        if (sel_ram) begin
            if (cpu_mem_wstrb[0]) ram0[ram_word_addr] <= cpu_mem_wdata[7:0];
            if (cpu_mem_wstrb[1]) ram1[ram_word_addr] <= cpu_mem_wdata[15:8];
            if (cpu_mem_wstrb[2]) ram2[ram_word_addr] <= cpu_mem_wdata[23:16];
            if (cpu_mem_wstrb[3]) ram3[ram_word_addr] <= cpu_mem_wdata[31:24];
            ram0_q <= ram0[ram_word_addr];
            ram1_q <= ram1[ram_word_addr];
            ram2_q <= ram2[ram_word_addr];
            ram3_q <= ram3[ram_word_addr];
        end
    end

    wire [31:0] ram_rdata = {ram3_q, ram2_q, ram1_q, ram0_q};

    //
    // OSD framebuffer: full-screen 640x200 at 4bpp (two pixels per byte), four byte lanes. Each
    // lane is one true-dual-port M10K: Port A (clk_sys) is the GPU's read-modify-write, Port B
    // (clk_pix) is the scanout read, both one-cycle reads (unregistered output over the registered
    // address).
    //
    wire [7:0] pa_q [0:3];   // Port A read data per lane (GPU read-modify-write)
    wire [7:0] fbq [0:3];    // Port B read data per lane (scanout)

    genvar fbl;
    generate
        for (fbl = 0; fbl < 4; fbl = fbl + 1) begin : fb_lane
            altsyncram #(
                .operation_mode ("BIDIR_DUAL_PORT"),
                .width_a        (8),
                .widthad_a      (14),
                .numwords_a     (16384),
                .width_b        (8),
                .widthad_b      (14),
                .numwords_b     (16384),
                .address_reg_b  ("CLOCK1"),
                .outdata_reg_a  ("UNREGISTERED"),
                .outdata_reg_b  ("UNREGISTERED"),
                .lpm_type       ("altsyncram"),
                .intended_device_family ("Cyclone V")
            ) fb (
                .clock0    (clk_sys),
                .address_a (pa_addr),
                .data_a    (pa_wd),
                .wren_a    (pa_we[fbl]),
                .q_a       (pa_q[fbl]),

                .clock1    (clk_pix),
                .address_b (osd_word_addr),
                .data_b    (8'd0),
                .wren_b    (1'b0),
                .q_b       (fbq[fbl]),

                .aclr0 (1'b0),
                .aclr1 (1'b0),
                .addressstall_a (1'b0),
                .addressstall_b (1'b0),
                .byteena_a (1'b1),
                .byteena_b (1'b1),
                .clocken0 (1'b1),
                .clocken1 (1'b1),
                .clocken2 (1'b1),
                .clocken3 (1'b1),
                .eccstatus (),
                .rden_a (1'b1),
                .rden_b (1'b1)
            );
        end
    endgenerate

    localparam [15:0] OSD_STRIDE = 16'd320; // framebuffer bytes per row (640 / 2)

    //
    // OSD GPU. The CPU no longer writes pixels; it writes drawing commands at 0x4xxxxxxx
    // (clk_pico) and a small FSM renders them into the framebuffer at clk_sys. Command
    // registers:
    //   0x40000000 XY   {y[15:0], x[15:0]}
    //   0x40000004 WH   {h[15:0], w[15:0]}
    //   0x40000008 FILL color[3:0]                  -> fill the XY/WH rectangle
    //   0x40000010 STATUS (read) bit0 = busy
    //   0x40000014 OUTLINE {round, color[3:0]}       -> outline the XY/WH rectangle
    //   0x40000018 CHAR {tall, transp, bg[3:0], fg[3:0], char[7:0]} -> glyph at XY;
    //                 tall=0 draws an 8x8 cell from the 8x8 bank, tall=1 an 8x16
    //                 cell from the 8x16 bank (see the font RAM below)
    // A launch write toggles gpu_req; the FSM acknowledges when the command completes.
    // clk_pico is a gated clk_sys pulse, so the parameter registers are stable when the
    // FSM samples them; req/ack cross the domains through two-flop synchronisers.
    //
    localparam [1:0] OP_FILL = 2'd0, OP_OUTLINE = 2'd1, OP_CHAR = 2'd2;

    reg [15:0] gpu_x, gpu_y, gpu_w, gpu_h;
    reg  [3:0] gpu_color;             // FILL/OUTLINE colour, or CHAR foreground
    reg  [3:0] gpu_bg;                // CHAR background (drawn only when not transparent)
    reg  [7:0] gpu_char;              // CHAR glyph index
    reg  [1:0] gpu_op;
    reg        gpu_round;             // OUTLINE: omit the four corner pixels (1px-rounded look)
    reg        gpu_transp;            // CHAR: leave background pixels untouched
    reg        gpu_tall;              // CHAR: 16-row glyph from the 8x16 bank
    reg        gpu_req;
    // A PicoRV32 store holds the bus for two clk_pico cycles, so a raw write select asserts
    // twice. Committing on cpu_mem_ready (asserted only on the single accept cycle) fires each
    // write once; the launch toggle is edge-detected on top of that so it can never cancel
    // itself, which would leave req == ack, busy stuck low, and any command issued mid-draw
    // dropped. FILL, OUTLINE and CHAR are launches.
    wire gpu_cmd_wr = sel_fb && cpu_mem_wstrb[0] && cpu_mem_ready;
    wire gpu_launch = gpu_cmd_wr && (cpu_mem_addr[4:2] == 3'd2 || cpu_mem_addr[4:2] == 3'd5 ||
                                     cpu_mem_addr[4:2] == 3'd6);
    reg  gpu_launch_d;
    always @(posedge clk_pico) begin
        if (reset) begin
            gpu_req      <= 1'b0;
            gpu_launch_d <= 1'b0;
        end else begin
            gpu_launch_d <= gpu_launch;
            if (gpu_cmd_wr) begin
                case (cpu_mem_addr[4:2])
                    3'd0: begin gpu_x <= cpu_mem_wdata[15:0]; gpu_y <= cpu_mem_wdata[31:16]; end
                    3'd1: begin gpu_w <= cpu_mem_wdata[15:0]; gpu_h <= cpu_mem_wdata[31:16]; end
                    3'd2: begin gpu_color <= cpu_mem_wdata[3:0]; gpu_op <= OP_FILL; end
                    3'd5: begin
                        gpu_color <= cpu_mem_wdata[3:0];
                        gpu_round <= cpu_mem_wdata[4];
                        gpu_op    <= OP_OUTLINE;
                    end
                    3'd6: begin
                        gpu_char   <= cpu_mem_wdata[7:0];
                        gpu_color  <= cpu_mem_wdata[11:8];
                        gpu_bg     <= cpu_mem_wdata[15:12];
                        gpu_transp <= cpu_mem_wdata[16];
                        gpu_tall   <= cpu_mem_wdata[17];
                        gpu_op     <= OP_CHAR;
                    end
                    default: ;
                endcase
            end
            if (gpu_launch && !gpu_launch_d) gpu_req <= ~gpu_req; // one toggle per command
        end
    end

    // The command hand-off crosses clocks: gpu_req (clk_pico) is synchronised into clk_sys for
    // the FSM, and the FSM's gpu_ack (clk_sys) is synchronised back so busy = req != ack reads
    // in the CPU's own domain. Each side toggles only its own bit.
    reg gpu_ack;                        // toggled by the FSM (clk_sys)
    reg gpu_ack_s1, gpu_ack_s2;         // gpu_ack -> clk_pico
    always @(posedge clk_pico) begin
        if (reset) {gpu_ack_s2, gpu_ack_s1} <= 2'b00;
        else       {gpu_ack_s2, gpu_ack_s1} <= {gpu_ack_s1, gpu_ack};
    end
    wire [31:0] gpu_status = {31'd0, gpu_req != gpu_ack_s2};

    reg gpu_req_s1, gpu_req_s2;         // gpu_req -> clk_sys
    always @(posedge clk_sys) begin
        if (reset) {gpu_req_s2, gpu_req_s1} <= 2'b00;
        else       {gpu_req_s2, gpu_req_s1} <= {gpu_req_s1, gpu_req};
    end

    //
    // Drawing FSM (clk_sys). Each pixel is one nibble, so the byte is read, the nibble
    // replaced, and written back: GS_RD issues the read, GS_WR writes the modified byte and
    // steps to the next pixel. FILL, OUTLINE and CHAR all walk a rectangle row by row (CHAR a
    // fixed 8x8 cell); OUTLINE writes only the edge pixels and CHAR only the pixels its glyph
    // lights, so each costs a fill of its bounding box. The byte address is an accumulator (row
    // base plus x/2) so there is no per-pixel multiply. A FILL byte that lies fully inside the
    // span is written as one solid byte covering two pixels, so an aligned fill costs one
    // read-write pair per byte instead of one per pixel.
    //
    localparam GS_IDLE = 2'd0, GS_RD = 2'd1, GS_WR = 2'd2;
    reg  [1:0] gs;
    reg [15:0] beg_x, cur_x, end_x, beg_y, cur_y, end_y;
    reg [15:0] row_base, baddr;
    reg        nib;
    reg  [3:0] draw_col, gs_bg;
    reg        gs_outline, gs_round, gs_char, gs_transp, gs_tall;
    reg  [7:0] gs_glyph;
    reg  [2:0] gx;                    // glyph-local column within the 8-dot-wide cell
    reg  [3:0] gy;                    // glyph-local row: 8 or 16 per cell

    // OSD font RAM: two ANK banks, each one 8-pixel row bitmap per byte (bit 7 =
    // leftmost). Byte 0x0000-0x07FF is the 8x8 bank (256 glyphs x 8 rows) and
    // 0x0800-0x17FF the 8x16 bank (256 x 16) -- font.rom's own offsets, so the
    // boot load is a straight copy of the file's first 6 KB (osd_font.c). A CHAR
    // command's tall bit picks the bank and the row count.
    // Port B (clk_sys) is the glyph read the CHAR op drives; port A (clk_pico) is the
    // firmware's load window at 0x7xxxxxxx, word-addressed with byte enables so any
    // store width lands (the loader's copy uses words; the glyph patch could use bytes).
    // A PicoRV32 store holds the bus for two clk_pico cycles, so each byte is written
    // twice with identical data: idempotent.
    //
    // The contents are deliberately NOT in the bitstream. The font this panel
    // showed was IBM CP437 / NEC font.rom lineage baked in through $readmemh,
    // which put copyrighted glyph data into a public repository and every build
    // artifact. Instead the firmware copies font.rom's ANK banks (a file the
    // user must already place as a required data slot) into this RAM at boot
    // and patches in this core's own symbol glyphs; until that load the glyphs
    // read as zero, and nothing draws before it (see osd_font.c and main.c's
    // boot order). The CPU-side read serves the same window for bring-up checks.
    // (font_q / font_cpu_q are declared with the font RAM below)

    wire [1:0]  cur_lane = baddr[1:0];
    wire [7:0]  cur_byte = pa_q[cur_lane];   // Port A read of the current lane
    // CHAR paints a glyph's lit pixels in the foreground colour and, when not transparent, the
    // rest in the background; FILL and OUTLINE paint their single colour.
    wire       font_bit = font_q[3'd7 - gx];
    wire [3:0] draw_nib = gs_char ? (font_bit ? draw_col : gs_bg) : draw_col;
    wire [7:0]  cur_byte_mod = nib ? {cur_byte[7:4], draw_nib} : {draw_nib, cur_byte[3:0]};
    wire [13:0] pa_addr = baddr[15:2];
    // A FILL byte fully inside the span (byte-aligned, so this nibble and the next are both
    // filled) is written as one solid byte, both pixels at once. OUTLINE, CHAR and a FILL's
    // ragged first/last nibble take the per-nibble read-modify-write path.
    wire fill_byte = !gs_outline && !gs_char && (nib == 1'b0) && (cur_x < end_x);
    // What each op writes at the current pixel: OUTLINE only the rectangle edges (a rounded
    // outline drops the four corners); CHAR only lit pixels unless it is opaque; FILL every one.
    wire on_edge   = (cur_x == beg_x) || (cur_x == end_x) || (cur_y == beg_y) || (cur_y == end_y);
    wire at_corner = (cur_x == beg_x || cur_x == end_x) && (cur_y == beg_y || cur_y == end_y);
    wire draw_px   = gs_char    ? (font_bit || !gs_transp)
                   : gs_outline ? (on_edge && !(gs_round && at_corner))
                   :              1'b1;
    wire  [3:0] pa_we   = (gs == GS_WR && draw_px) ? (4'd1 << cur_lane) : 4'd0;
    wire  [7:0] pa_wd   = fill_byte ? {draw_col, draw_col} : cur_byte_mod;

    // Font RAM. Four same-width 8-bit lanes -- the pattern the framebuffer
    // above uses -- because Quartus refuses a mixed-width dual port outright
    // (Error 272006: cannot use port A width with port B width), M10K or not.
    // Port A is the CPU load window on clk_pico (byte enables become per-lane
    // wren, so a byte, halfword or word store all land); port B is the GPU's
    // glyph read on clk_sys. All four lanes see the same word address, and the
    // addressed byte is picked out of the four registered lane outputs with a
    // combinational mux, so the glyph row keeps the framebuffer's one-cycle
    // read contract. The CPU's read-back word reassembles the lanes the same
    // way as q_a did.
    wire [7:0] font_q;
    wire [31:0] font_cpu_q;
    // A concatenation cannot be bit-selected directly in Quartus's Verilog
    // front-end (Error 10170 at the "["), so the byte address lands on a wire
    // first and is sliced off it. The tall bank sits at byte 0x0800, which
    // overlaps the glyph field's own bit 11, so it has to be an add.
    wire [13:0] font_addr = gs_tall ? (14'h0800 + {2'b00, gs_glyph, gy})
                                    : {3'b000, gs_glyph, gy[2:0]};
    wire [10:0] font_waddr = font_addr[12:2];
    wire [1:0]  font_lane  = font_addr[1:0];
    wire [7:0] font_a_lane0, font_a_lane1, font_a_lane2, font_a_lane3;
    wire [7:0] font_b_lane0, font_b_lane1, font_b_lane2, font_b_lane3;

    // Four hand-written instances: Quartus's front-end wants no unpacked-array
    // wires and no generate-conditional assigns here, so plain is plainest.
    altsyncram #(
        .operation_mode ("BIDIR_DUAL_PORT"), .width_a (8), .widthad_a (11),
        .numwords_a (2048), .width_b (8), .widthad_b (11), .numwords_b (2048),
        .address_reg_b ("CLOCK1"), .outdata_reg_a ("UNREGISTERED"),
        .outdata_reg_b ("UNREGISTERED"), .lpm_type ("altsyncram"),
        .intended_device_family ("Cyclone V")
    ) font_lane0 (
        .clock0 (clk_pico), .address_a (cpu_mem_addr[12:2]),
        .data_a (cpu_mem_wdata[7:0]), .wren_a (sel_font && cpu_mem_wstrb[0]),
        .q_a (font_a_lane0),
        .clock1 (clk_sys), .address_b (font_waddr), .data_b (8'd0),
        .wren_b (1'b0), .q_b (font_b_lane0),
        .aclr0 (1'b0), .aclr1 (1'b0), .addressstall_a (1'b0),
        .addressstall_b (1'b0), .byteena_a (1'b1), .byteena_b (1'b1),
        .clocken0 (1'b1), .clocken1 (1'b1), .clocken2 (1'b1), .clocken3 (1'b1),
        .eccstatus (), .rden_a (1'b1), .rden_b (1'b1)
    );
    altsyncram #(
        .operation_mode ("BIDIR_DUAL_PORT"), .width_a (8), .widthad_a (11),
        .numwords_a (2048), .width_b (8), .widthad_b (11), .numwords_b (2048),
        .address_reg_b ("CLOCK1"), .outdata_reg_a ("UNREGISTERED"),
        .outdata_reg_b ("UNREGISTERED"), .lpm_type ("altsyncram"),
        .intended_device_family ("Cyclone V")
    ) font_lane1 (
        .clock0 (clk_pico), .address_a (cpu_mem_addr[12:2]),
        .data_a (cpu_mem_wdata[15:8]), .wren_a (sel_font && cpu_mem_wstrb[1]),
        .q_a (font_a_lane1),
        .clock1 (clk_sys), .address_b (font_waddr), .data_b (8'd0),
        .wren_b (1'b0), .q_b (font_b_lane1),
        .aclr0 (1'b0), .aclr1 (1'b0), .addressstall_a (1'b0),
        .addressstall_b (1'b0), .byteena_a (1'b1), .byteena_b (1'b1),
        .clocken0 (1'b1), .clocken1 (1'b1), .clocken2 (1'b1), .clocken3 (1'b1),
        .eccstatus (), .rden_a (1'b1), .rden_b (1'b1)
    );
    altsyncram #(
        .operation_mode ("BIDIR_DUAL_PORT"), .width_a (8), .widthad_a (11),
        .numwords_a (2048), .width_b (8), .widthad_b (11), .numwords_b (2048),
        .address_reg_b ("CLOCK1"), .outdata_reg_a ("UNREGISTERED"),
        .outdata_reg_b ("UNREGISTERED"), .lpm_type ("altsyncram"),
        .intended_device_family ("Cyclone V")
    ) font_lane2 (
        .clock0 (clk_pico), .address_a (cpu_mem_addr[12:2]),
        .data_a (cpu_mem_wdata[23:16]), .wren_a (sel_font && cpu_mem_wstrb[2]),
        .q_a (font_a_lane2),
        .clock1 (clk_sys), .address_b (font_waddr), .data_b (8'd0),
        .wren_b (1'b0), .q_b (font_b_lane2),
        .aclr0 (1'b0), .aclr1 (1'b0), .addressstall_a (1'b0),
        .addressstall_b (1'b0), .byteena_a (1'b1), .byteena_b (1'b1),
        .clocken0 (1'b1), .clocken1 (1'b1), .clocken2 (1'b1), .clocken3 (1'b1),
        .eccstatus (), .rden_a (1'b1), .rden_b (1'b1)
    );
    altsyncram #(
        .operation_mode ("BIDIR_DUAL_PORT"), .width_a (8), .widthad_a (11),
        .numwords_a (2048), .width_b (8), .widthad_b (11), .numwords_b (2048),
        .address_reg_b ("CLOCK1"), .outdata_reg_a ("UNREGISTERED"),
        .outdata_reg_b ("UNREGISTERED"), .lpm_type ("altsyncram"),
        .intended_device_family ("Cyclone V")
    ) font_lane3 (
        .clock0 (clk_pico), .address_a (cpu_mem_addr[12:2]),
        .data_a (cpu_mem_wdata[31:24]), .wren_a (sel_font && cpu_mem_wstrb[3]),
        .q_a (font_a_lane3),
        .clock1 (clk_sys), .address_b (font_waddr), .data_b (8'd0),
        .wren_b (1'b0), .q_b (font_b_lane3),
        .aclr0 (1'b0), .aclr1 (1'b0), .addressstall_a (1'b0),
        .addressstall_b (1'b0), .byteena_a (1'b1), .byteena_b (1'b1),
        .clocken0 (1'b1), .clocken1 (1'b1), .clocken2 (1'b1), .clocken3 (1'b1),
        .eccstatus (), .rden_a (1'b1), .rden_b (1'b1)
    );

    reg [7:0] font_q_mux;
    always @* case (font_lane)
        2'd0: font_q_mux = font_b_lane0;
        2'd1: font_q_mux = font_b_lane1;
        2'd2: font_q_mux = font_b_lane2;
        2'd3: font_q_mux = font_b_lane3;
    endcase
    assign font_q     = font_q_mux;
    assign font_cpu_q = {font_a_lane3, font_a_lane2, font_a_lane1, font_a_lane0};

    always @(posedge clk_sys) begin
        if (reset) begin
            gs      <= GS_IDLE;
            gpu_ack <= 1'b0;
        end else begin
            case (gs)
                GS_IDLE:
                    if (gpu_req_s2 != gpu_ack) begin
                        draw_col   <= gpu_color;
                        gs_bg      <= gpu_bg;
                        gs_outline <= (gpu_op == OP_OUTLINE);
                        gs_round   <= gpu_round;
                        gs_char    <= (gpu_op == OP_CHAR);
                        gs_transp  <= gpu_transp;
                        gs_tall    <= gpu_tall;
                        gs_glyph   <= gpu_char;
                        gx         <= 3'd0;
                        gy         <= 4'd0;
                        beg_x      <= gpu_x;
                        cur_x      <= gpu_x;
                        beg_y      <= gpu_y;
                        cur_y      <= gpu_y;
                        end_x      <= (gpu_op == OP_CHAR) ? (gpu_x + 16'd7) : (gpu_x + gpu_w - 16'd1);
                        end_y      <= (gpu_op == OP_CHAR)
                                      ? (gpu_y + (gpu_tall ? 16'd15 : 16'd7))
                                      : (gpu_y + gpu_h - 16'd1);
                        row_base   <= gpu_y * OSD_STRIDE;
                        baddr      <= gpu_y * OSD_STRIDE + {1'b0, gpu_x[15:1]};
                        nib        <= gpu_x[0];
                        gs         <= GS_RD;
                    end
                GS_RD: gs <= GS_WR;
                GS_WR:
                    if (fill_byte ? (cur_x + 16'd1 >= end_x) : (cur_x >= end_x)) begin
                        if (cur_y >= end_y) begin
                            gpu_ack <= ~gpu_ack;
                            gs      <= GS_IDLE;
                        end else begin
                            cur_y    <= cur_y + 16'd1;
                            row_base <= row_base + OSD_STRIDE;
                            cur_x    <= beg_x;
                            baddr    <= row_base + OSD_STRIDE + {1'b0, beg_x[15:1]};
                            nib      <= beg_x[0];
                            gx       <= 3'd0;
                            gy       <= gy + 4'd1;
                            gs       <= GS_RD;
                        end
                    end else if (fill_byte) begin
                        cur_x <= cur_x + 16'd2;         // solid byte covers two pixels
                        baddr <= baddr + 16'd1;
                        gs    <= GS_RD;
                    end else begin
                        cur_x <= cur_x + 16'd1;
                        if (nib) baddr <= baddr + 16'd1;
                        nib   <= ~nib;
                        gx    <= gx + 3'd1;
                        gs    <= GS_RD;
                    end
            endcase
        end
    end

    // Display area: the 640x200 framebuffer drawn 1:1 with its top-left at the compositor
    // origin. The origin is quasi-static, so it crosses into clk_pix through two plain
    // register stages; a word torn mid-change costs at most one frame of a misplaced overlay.
    localparam [9:0] OSD_W = 10'd640;
    localparam [9:0] OSD_H = 10'd200;

    reg [19:0] osd_org_pix_s = 20'd0;
    reg [19:0] osd_org_pix   = 20'd0;
    always @(posedge clk_pix) begin
        osd_org_pix_s <= {osd_org_y, osd_org_x};
        osd_org_pix   <= osd_org_pix_s;
    end

    // Stride 320 bytes/row, so the row offset is a constant multiply.
    wire  [9:0] osd_x = osd_hcnt - osd_org_pix[9:0];                        // 0..639
    wire  [9:0] osd_y = osd_vcnt - osd_org_pix[19:10];                      // 0..199

    wire osd_in_bounds = (osd_hcnt >= osd_org_pix[9:0])  && (osd_x < OSD_W) &&
                         (osd_vcnt >= osd_org_pix[19:10]) && (osd_y < OSD_H);
    wire [15:0] osd_byte_addr = osd_y[7:0] * 16'd320 + {7'd0, osd_x[9:1]};  // y*320 + x/2
    wire [13:0] osd_word_addr = osd_byte_addr[15:2];

    // Port B scanout is the altsyncram's clk_pix side (one-cycle read); the lane/nibble/area
    // selectors are pipelined one stage to match it.
    reg [1:0] osd_lane_r;
    reg       osd_nib_r;
    reg       osd_in_area_r;
    always @(posedge clk_pix) begin
        osd_lane_r    <= osd_byte_addr[1:0];
        osd_nib_r     <= osd_x[0];
        osd_in_area_r <= osd_in_bounds;
    end

    wire [7:0] osd_byte = fbq[osd_lane_r];

    assign osd_palette_idx = osd_nib_r ? osd_byte[3:0] : osd_byte[7:4];
    assign osd_in_area     = osd_in_area_r;

    //
    // Disk bridge: APF dataslot to floppy.v mgmt bus, mapped at 0x3xxxxxxx.
    //
    wire [31:0] fdd_rdata;

    softcpu_fdd_bridge #(
        .BRIDGE_ADDR(32'h60000000)
    ) fdd_bridge (
        .clk_pico   (clk_pico),
        .clk_sys    (clk_sys),
        .clk_74a    (clk_74a),
        .reset      (reset),

        .cpu_valid  (sel_fdd),
        .cpu_addr   (cpu_mem_addr),
        .cpu_wdata  (cpu_mem_wdata),
        .cpu_wstrb  (cpu_mem_wstrb),
        .cpu_rdata  (fdd_rdata),

        .fdd_request(fdd_request),
        .fdd0_disk_size(fdd0_disk_size),
        .fdd1_disk_size(fdd1_disk_size),
        .hdd0_disk_bytes(hdd0_disk_bytes),
        .datatable_addr(datatable_addr),
        .datatable_data(datatable_data),
        .datatable_wren(datatable_wren),
        .datatable_q(datatable_q),
        .fdd0_rebind(fdd0_rebind),
        .fdd1_rebind(fdd1_rebind),
        .hdd0_rebind(hdd0_rebind),
        .rom_load_err(rom_load_err),
        .mgmt_addr  (mgmt_addr),
        .mgmt_dout  (mgmt_dout),
        .mgmt_wr    (mgmt_wr),
        .mgmt_rd    (mgmt_rd),
        .mgmt_din   (mgmt_din),
        .mgmt_stall (mgmt_stall),

        .bridge_wr      (bridge_wr),
        .bridge_addr    (bridge_addr),
        .bridge_wr_data (bridge_wr_data),

        .target_dataslot_read       (target_dataslot_read),
        .target_dataslot_write      (target_dataslot_write),
        .target_dataslot_id         (target_dataslot_id),
        .target_dataslot_slotoffset (target_dataslot_slotoffset),
        .target_dataslot_bridgeaddr (target_dataslot_bridgeaddr),
        .target_dataslot_length     (target_dataslot_length),
        .target_dataslot_ack        (target_dataslot_ack),
        .target_dataslot_done       (target_dataslot_done),
        .target_dataslot_err        (target_dataslot_err),

        .bridge_rd_data_out (bridge_rd_data_out)
    );

    //
    // CPU read mux.
    //
    always_comb begin
        casez (cpu_mem_addr)
            32'h0???_????: cpu_mem_rdata = rom_rdata;
            32'h1???_????: cpu_mem_rdata = ram_rdata;
            32'h2000_0000: cpu_mem_rdata = cont1_word;   // staged above
            32'h2000_0018: cpu_mem_rdata = {6'd0, raster_h, 6'd0, raster_w};

            32'h3???_????: cpu_mem_rdata = fdd_rdata;
            32'h4???_????: cpu_mem_rdata = gpu_status;
            32'h7???_????: cpu_mem_rdata = font_cpu_q;
            // ---- the guest-VRAM service window ----------------------------
            // Pending bit + the byte the sequencer's svc port last returned.
            32'h5000_000C: cpu_mem_rdata = {23'd0, st_req, st_rdata};
            32'h5000_0010: cpu_mem_rdata = {24'd0, accel_status};
            32'h5000_002C: cpu_mem_rdata = {31'd0, ln_busy};
            // ---- the drawing server --------------------------------------
            // 0x140/0x180: {busy, req, opcode} for master/slave; +4..+0x18:
            // the seven snapshot words (the last two carry TEXTW[2..7],
            // the bytes np21w's textdraw reads). 0x15C/0x19C (writes): the
            // done LEVEL -- the engine writes 1 then 0, whose rising edge
            // retires the EXECUTE in the GDC's own domain.
            32'h5000_0140: cpu_mem_rdata = {22'd0, draw_req_s[0],
                                            draw_busy_s[0], gdc_draw_ops[7:0]};
            32'h5000_0144: cpu_mem_rdata = gdc_draw_snaps[31:0];
            32'h5000_0148: cpu_mem_rdata = gdc_draw_snaps[63:32];
            32'h5000_014C: cpu_mem_rdata = gdc_draw_snaps[95:64];
            32'h5000_0150: cpu_mem_rdata = gdc_draw_snaps[127:96];
            32'h5000_0154: cpu_mem_rdata = gdc_draw_snaps[159:128];
            32'h5000_0158: cpu_mem_rdata = gdc_draw_snaps[191:160];
            32'h5000_0160: cpu_mem_rdata = gdc_draw_snaps[223:192];
            32'h5000_0164: cpu_mem_rdata = gdc_draw_snaps[255:224];
            32'h5000_0180: cpu_mem_rdata = {22'd0, draw_req_s[1],
                                            draw_busy_s[1], gdc_draw_ops[15:8]};
            32'h5000_0184: cpu_mem_rdata = gdc_draw_snaps[287:256];
            32'h5000_0188: cpu_mem_rdata = gdc_draw_snaps[319:288];
            32'h5000_018C: cpu_mem_rdata = gdc_draw_snaps[351:320];
            32'h5000_0190: cpu_mem_rdata = gdc_draw_snaps[383:352];
            32'h5000_0194: cpu_mem_rdata = gdc_draw_snaps[415:384];
            32'h5000_0198: cpu_mem_rdata = gdc_draw_snaps[447:416];
            32'h5000_01A0: cpu_mem_rdata = gdc_draw_snaps[479:448];
            32'h5000_01A4: cpu_mem_rdata = gdc_draw_snaps[511:480];
            default:       cpu_mem_rdata = 32'd0;
        endcase
    end

endmodule
