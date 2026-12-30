//
// chipset Bus_Arbiter
// Written by kitune-san
//
module BUS_ARBITER (
    input   logic           clock,
    input   logic           cpu_ce_posedge,
    input   logic           cpu_ce_negedge,
    input   logic           reset,
    // CPU
    input   logic   [19:0]  cpu_address,
    input   logic   [7:0]   cpu_data_bus,
    input   logic   [2:0]   processor_status,
    input   logic           processor_lock_n,
    output  logic           processor_transmit_or_receive_n,
    // Ready Logic
    input   logic           dma_ready,
    output  logic           dma_wait_n,
    // Peripherals
    output  logic           interrupt_acknowledge_n,
    input   logic           dma_chip_select_n,
    input   logic           dma_page_chip_select_n,
    output  logic           bus_hold_req,
    // I/O
    output  logic   [19:0]  address,
    input   logic   [19:0]  address_ext,
    output  logic           address_direction,
    input   logic   [7:0]   data_bus_ext,
    output  logic   [7:0]   internal_data_bus,
    output  logic           data_bus_direction,
    output  logic           address_latch_enable,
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
    output  logic           no_command_state,
    input   logic           ext_access_request,
    input   logic   [3:0]   dma_request,
    output  logic   [3:0]   dma_acknowledge_n,
    output  logic           address_enable_n,
    output  logic           terminal_count_n,
    // JTAG probe (PC98_JTAG): why the CPU is off the bus --
    // {hold granted, bus released, dmac wants hold, external master wants
    //  hold, DRQ3..DRQ0 seen as requests (pin low)}.
    output  logic   [7:0]   dbg,
    // JTAG probe (PC98_JTAG): DMA-stream counters. dbg_dma packs
    // {break_cnt, grant_cnt, ack_wr_cnt}; the break/watch entry rings were
    // dropped for LAB headroom once the byte0 wrap-clobber was found.
    output  logic   [127:0] dbg_dma,
    // Write watchpoint: probe slot 0x8a arms a 20-bit guest address;
    // every memory write landing on it is logged, CPU or DMA alike --
    // this is how a byte-0 that the fill wrote correctly still ends
    // up 0x00 afterwards can be attributed to its overwriter.
    // (The ring behind this port is retired -- see dbg_dma3 below --
    // the input stays so CHIPSET's port list does not churn.)
    input   logic   [19:0]  watch_addr,
    output  logic   [127:0] dbg_dma3,
    // JTAG probe (PC98_JTAG): the wedge tap's arbiter/DMA view --
    //   [15]   dce_pin -- the uPD71071's CE half-phase (its clock; a DMA
    //          wedged with this frozen means the divider itself stopped)
    //   [14]   hold_request_ff_1 [13] hold_request_ff_2 -- the grant chain
    //   [12:8] 0
    //   [7:0]  the uPD71071 timing engine's dbg (state, channel, HRQ, TC)
    // Registered at the core_top boundary into the frozen wedge snapshot
    // (probe slot 0xA0 high half).
    output  logic   [15:0]  dbg_w,
    // JTAG probe (PC98_JTAG): the uPD71071's request-side registers
    // (mask/request/pins/lock + the FDC channels' mode/autoinit) -- see
    // upd71071's dbg_mask. Same registration into probe slot 0xA8; the
    // run#976 freeze (state=SI, DRQ2/3 pending) is decided by exactly
    // these bits.
    output  logic   [31:0]  dbg_w2
);

    //
    // Hold Acknowledge Signal
    //
    logic   hold_request_ff_1;
    logic   hold_request_ff_2;
    logic   hold_acknowledge;
    logic   dma_hold_request;

    wire    hold_request = dma_hold_request | ext_access_request;
    assign  bus_hold_req = hold_request;

    always_ff @(posedge clock, posedge reset) begin
        if (reset)
            hold_request_ff_1 <= 1'b0;
        else if (cpu_ce_posedge)
            if (processor_status[0] & processor_status[1] & processor_lock_n & hold_request)
                hold_request_ff_1 <= 1'b1;
            else
                hold_request_ff_1 <= 1'b0;
        else
            hold_request_ff_1 <= hold_request_ff_1;
    end

    always_ff @(posedge clock, posedge reset) begin
        if (reset)
            hold_request_ff_2 <= 1'b0;
        else if (cpu_ce_negedge)
            if (~hold_request)
                hold_request_ff_2 <= 1'b0;
            else if (hold_request_ff_2)
                hold_request_ff_2 <= 1'b1;
            else
                hold_request_ff_2 <= hold_request_ff_1;
        else
            hold_request_ff_2 <= hold_request_ff_2;
    end

    assign  hold_acknowledge = (hold_request) ? hold_request_ff_2 : 1'b0;


    //
    // Address/Command Enable Signal
    //
    // The bus stays the DMAC's until its DACK is gone, not just its HRQ.
    // The 71071 drops HRQ (and IOW/MEMR) at the S4 posedge but DACK only
    // at the following S4->SI negedge, half a DMA clock later. The CPU's
    // next cycle can already be parked in the 8288 -- pc98_cpu_bus_bridge arms
    // it in the half-CE between the passive-status sample and this AEN
    // rise, and the 8288's machine cycle runs on under the grant with
    // only command_enable holding it off -- so the moment AEN fell the
    // parked command fired, inside the DACK window. A parked OUT (the
    // IRQ0 handler's EOI, `out 00h,20h`) then re-latched Peripherals'
    // write_to_fdd, which floppy.v takes as the DMA byte on the DACK
    // fall: one 0x20 in a sector written to disk (the SuperDepth FAT
    // corruption). sim/tb_fdc_dma_iow_stray.
    always_ff @(posedge clock, posedge reset) begin
        if (reset)
            address_enable_n <= 1'b1;
        else if (cpu_ce_posedge)
            address_enable_n <= hold_acknowledge | ~(&dma_acknowledge_n);
        else
            address_enable_n <= address_enable_n;
    end


    //
    // DMA Wait Signal
    //
    logic   dma_wait;

    always_ff @(posedge clock, posedge reset) begin
        if (reset)
            dma_wait <= 1'b0;
        else if (cpu_ce_posedge)
            dma_wait <= address_enable_n;
        else
            dma_wait <= dma_wait;
    end

    assign dma_wait_n = ~dma_wait;


    //
    // DMA Enable Signal
    //
    wire    dma_enable_n = ~(dma_wait & address_enable_n);


    //
    // 8288 Bus Controller
    //
    logic           bc_io_write_n;
    logic           bc_io_read_n;
    logic           bc_enable_io;
    logic           bc_memory_write_n;
    logic           bc_memory_read_n;
    logic           bc_memory_enable;
    logic           direction_transmit_or_receive_n;
    logic           data_enable;

    i8288 u_i8288 (
        .clock                              (clock),
        .cpu_ce_posedge                     (cpu_ce_posedge),
        .cpu_ce_negedge                     (cpu_ce_negedge),
        .reset                              (reset),
        .address_enable_n                   (address_enable_n),
        .command_enable                     (~address_enable_n),
        .io_bus_mode                        (1'b0),
        .processor_status                   (processor_status),
        .enable_io_command                  (bc_enable_io),
        .advanced_io_write_command_n        (bc_io_write_n),
        //.io_write_command_n                 (),
        .io_read_command_n                  (bc_io_read_n),
        .interrupt_acknowledge_n            (interrupt_acknowledge_n),
        .enable_memory_command              (bc_memory_enable),
        .advanced_memory_write_command_n    (bc_memory_write_n),
        //.memory_write_command_n             (),
        .memory_read_command_n              (bc_memory_read_n),
        .direction_transmit_or_receive_n    (direction_transmit_or_receive_n),
        .data_enable                        (data_enable),
        //.master_cascade_enable              (),
        //.peripheral_data_enable_n           (),
        .address_latch_enable               (address_latch_enable)
    );

    assign  processor_transmit_or_receive_n = direction_transmit_or_receive_n;


    //
    // 8237 (DMA Controller)
    //
    logic           dma_io_write_n;
    logic   [7:0]   dma_data_out;
    logic           dma_io_read_n;
    logic           terminal_count;
    logic   [15:0]  dma_address_out;
    logic           dma_memory_read_n;
    logic           dma_memory_write_n;

    // The DMAC's own clock. On the PC-98 the 71071 does not speed up with
    // the CPU, and here it cannot: past the 10 MHz step its transfer
    // cycles outrun the memory path -- a floppy fill at 19.7/21.5 MHz with
    // the display fetch running skipped single bytes outright (no write
    // ever reached the bus; the address and the FDC moved on), which is
    // SuperDepth's lost directory entries. 92/201 of the chipset clock is
    // the 9.83 MHz step's edge rate, held whatever the CPU runs at.
    logic   [8:0]   dce_acc;
    logic           dce_pin;
    logic           dma_ce_posedge, dma_ce_negedge;
    wire    [9:0]   dce_sum = {1'b0, dce_acc} + 10'd92;
    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            dce_acc        <= 9'd0;
            dce_pin        <= 1'b0;
            dma_ce_posedge <= 1'b0;
            dma_ce_negedge <= 1'b0;
        end else begin
            dma_ce_posedge <= 1'b0;
            dma_ce_negedge <= 1'b0;
            if (dce_sum >= 10'd201) begin
                dce_acc <= dce_sum[8:0] - 9'd201;
                dce_pin <= ~dce_pin;
                if (dce_pin) dma_ce_negedge <= 1'b1;
                else         dma_ce_posedge <= 1'b1;
            end else
                dce_acc <= dce_sum[8:0];
        end
    end

    upd71071 u_upd71071 (
        .clock                              (clock),
        .cpu_ce_posedge                     (dma_ce_posedge),
        .cpu_ce_negedge                     (dma_ce_negedge),
        .reset                              (reset),
        .chip_select_n                      (dma_chip_select_n),
        .ready                              (dma_ready),
        .hold_acknowledge                   (hold_acknowledge & ~ext_access_request),
        .dma_request                        (dma_request),
        .data_bus_in                        (internal_data_bus),
        .data_bus_out                       (dma_data_out),
        .io_read_n_in                       (io_read_n),
        .io_read_n_out                      (dma_io_read_n),
        //.io_read_n_io                       (),
        .io_write_n_in                      (io_write_n),
        .io_write_n_out                     (dma_io_write_n),
        //.io_write_n_io                      (),
        .end_of_process_n_in                (1'b1),
        .end_of_process_n_out               (terminal_count),
        // PC-98 puts the DMA controller on the ODD addresses of 0x01-0x1F, so
        // A0 is part of the chip select and the register comes from the bits
        // above it. Same silicon, shifted decode.
        .address_in                         (address[4:1]),
        .address_out                        (dma_address_out),
        //.output_highst_address              (),
        .hold_request                       (dma_hold_request),
        .dma_acknowledge                    (dma_acknowledge_n),
        //.address_enable                     (),
        //.address_strobe                     (),
        .memory_read_n                      (dma_memory_read_n),
        .memory_write_n                     (dma_memory_write_n),
        .dbg                                (dma_dbg),
        .dbg_mask                           (dbg_w2)
    );

    assign  terminal_count_n = ~terminal_count;

    // The wedge tap's view: the DMA's own state plus this arbiter's grant
    // chain. dce_pin is the divider's phase -- if it ever freezes the 71071
    // stops mid-transfer with the bus granted, which is a wedge nothing
    // downstream can clear.
    logic [7:0] dma_dbg;
    assign  dbg_w = {dce_pin, hold_request_ff_1, hold_request_ff_2,
                     5'b00000, dma_dbg};

    assign  dbg = {hold_acknowledge, address_enable_n, dma_hold_request,
                   ext_access_request,
                   ~dma_request[3], ~dma_request[2], ~dma_request[1],
                   ~dma_request[0]};


    //
    // 74xx670 (DMA Page Register)
    //
    logic   [1:0]   bit_select[4] = '{ 2'b00, 2'b01, 2'b10, 2'b11 };
    logic   [3:0]   dma_page_register[4];
    // The 71071 counts sixteen bits; the bank carries (np21w's adrs is one
    // linear counter). Taken as the memory strobe of the byte at the bank's
    // edge ends. The channel's direction is bit 5 of its mode byte (0x17).
    logic   [3:0]   dma_dec;
    logic           dma_strobe_d, dma_at_top, dma_at_bottom;
    logic   [3:0]   dma_ch_d;
    wire            dma_strobe  = (~dma_memory_write_n | ~dma_memory_read_n) & ~(&dma_acknowledge_n);
    wire            dma_carry   = dma_strobe_d & ~dma_strobe;
    // page register of each channel: 0x21 = ch1, 0x23 = ch2, 0x25 = ch3, 0x27 = ch0
    wire    [3:0]   dma_page_act = {dma_ch_d[0], dma_ch_d[3], dma_ch_d[2], dma_ch_d[1]};
    always_ff @(posedge clock, posedge reset) begin
        if (reset) begin
            dma_dec       <= 4'h0;
            dma_strobe_d  <= 1'b0;
            dma_at_top    <= 1'b0;
            dma_at_bottom <= 1'b0;
            dma_ch_d      <= 4'h0;
        end else begin
            dma_strobe_d <= dma_strobe;
            if (dma_strobe) begin
                dma_ch_d      <= ~dma_acknowledge_n;
                dma_at_top    <= (dma_address_out == 16'hFFFF);
                dma_at_bottom <= (dma_address_out == 16'h0000);
            end
            if (~dma_chip_select_n & ~io_write_n & (address[4:1] == 4'hB))
                dma_dec[internal_data_bus[1:0]] <= internal_data_bus[5];
        end
    end
    wire            dma_ch_dec  = |(dma_ch_d & dma_dec);

    genvar dma_page_i;
    generate
    for (dma_page_i = 0; dma_page_i < 4; dma_page_i = dma_page_i + 1) begin : DMA_PAGE_REGISTERS
        always_ff @(posedge clock, posedge reset) begin
            if (reset)
                dma_page_register[dma_page_i] <= 0;
            else if ((~dma_page_chip_select_n) && ~address[3] && (~io_write_n) && (bit_select[dma_page_i] == address[2:1]))
                dma_page_register[dma_page_i] <= internal_data_bus[3:0];
            else if (dma_carry & dma_page_act[dma_page_i] & ~dma_ch_dec & dma_at_top)
                dma_page_register[dma_page_i] <= dma_page_register[dma_page_i] + 4'd1;
            else if (dma_carry & dma_page_act[dma_page_i] &  dma_ch_dec & dma_at_bottom)
                dma_page_register[dma_page_i] <= dma_page_register[dma_page_i] - 4'd1;
            else
                dma_page_register[dma_page_i] <= dma_page_register[dma_page_i];
        end
    end
    endgenerate


    //
    // R/W Command Signals
    //
    wire    ab_io_write_n               = ~((~bc_io_write_n & bc_enable_io) | ~dma_io_write_n);
    wire    ab_io_read_n                = ~((~bc_io_read_n  & bc_enable_io) | ~dma_io_read_n);
    wire    ab_memory_write_n           = ~((~bc_memory_write_n & bc_memory_enable) | ~dma_memory_write_n);
    wire    ab_memory_read_n            = ~((~bc_memory_read_n  & bc_memory_enable) | ~dma_memory_read_n);
    assign  io_write_n_direction        = ab_io_write_n;
    assign  io_read_n_direction         = ab_io_read_n;
    assign  memory_write_n_direction    = ab_memory_write_n;
    assign  memory_read_n_direction     = ab_memory_read_n;
    assign  io_write_n                  = io_write_n_direction     ? io_write_n_ext     : ab_io_write_n;
    assign  io_read_n                   = io_read_n_direction      ? io_read_n_ext      : ab_io_read_n;
    assign  memory_write_n              = memory_write_n_direction ? memory_write_n_ext : ab_memory_write_n;
    assign  memory_read_n               = memory_read_n_direction  ? memory_read_n_ext  : ab_memory_read_n;
    assign no_command_state             = io_write_n & io_read_n & memory_write_n & memory_read_n;


    //
    // DMA sequence-break witness (JTAG probe)
    //
    // The 71071 grants per byte in this design, so "burst boundary" does
    // not isolate anything -- every write is its own grant. What marks a
    // new FDC fill is an address break inside the ack window: fills are
    // contiguous ascending, so the first write of each buffer (and any
    // stray write that escapes the stream) is where address != prev+1.
    // The per-write watchpoint ring that also lived here is retired (see
    // the dbg_dma3 note below); the counters survive -- 0x3e's
    // {break, grant, ack_wr} is the BUS-side count to set against RAM's
    // commit-side sn_dma_cnt at 0x6d.
    //
    logic           prev_ab_mw;
    logic           prev_fdc_ack;
    logic   [7:0]   break_cnt;
    logic   [7:0]   grant_cnt;
    logic   [15:0]  ack_wr_cnt;

    wire    fdc_ack  = ~dma_acknowledge_n[2] | ~dma_acknowledge_n[3];

    always_ff @(posedge clock) begin
        if (reset) begin
            prev_ab_mw    <= 1'b1;
            prev_fdc_ack  <= 1'b0;
            break_cnt     <= 8'd0;
            grant_cnt     <= 8'd0;
            ack_wr_cnt    <= 16'd0;
        end
        else begin
            prev_ab_mw   <= ab_memory_write_n;
            prev_fdc_ack <= fdc_ack;

            if (~prev_fdc_ack & fdc_ack && grant_cnt != 8'hff)
                grant_cnt <= grant_cnt + 8'd1;

            if (prev_ab_mw & ~ab_memory_write_n) begin
                if (fdc_ack && ack_wr_cnt != 16'hffff)
                    ack_wr_cnt <= ack_wr_cnt + 16'd1;
                if (fdc_ack && break_cnt != 8'hff)
                    break_cnt <= break_cnt + 8'd1;
            end
        end
    end

    assign dbg_dma = {break_cnt, grant_cnt, ack_wr_cnt, 96'd0};
    // The write watchpoint ring (slots 0xE1-0xE4) is gone: its hunt -- the
    // SuperDepth turbo START stray store -- answered, and the run#976
    // freeze triage needs its registers (watch_log 3x32, watch_cnt) more
    // than the history. Dropped to buy back LABs at a device that fits at
    // 1848/1848; the 0xA0-0xA9 wedge map keeps the live counters
    // (0x3e) and the request-side snapshot (0xA8).
    assign dbg_dma3 = 128'd0;


    //
    // Address
    //
    always_comb begin
        if (~dma_enable_n && ~(&dma_acknowledge_n))
            if (~dma_acknowledge_n[2]) begin
                address           = {dma_page_register[1], dma_address_out};
                address_direction = 1'b0;
            end
            else if (~dma_acknowledge_n[3]) begin
                address           = {dma_page_register[2], dma_address_out};
                address_direction = 1'b0;
            end
            else if (~dma_acknowledge_n[1]) begin
                address           = {dma_page_register[0], dma_address_out};
                address_direction = 1'b0;
            end
            else begin
                address           = {dma_page_register[3], dma_address_out};
                address_direction = 1'b0;
            end
        else if (~address_enable_n) begin
            address           = cpu_address;
            address_direction = 1'b0;
        end
        else begin
            address           = address_ext;
            address_direction = 1'b1;
        end
    end


    //
    // Data Bus
    //
    always_comb begin
        if (~interrupt_acknowledge_n) begin
            internal_data_bus  = data_bus_ext;
            data_bus_direction = 1'b0;
        end
        else if ((data_enable) && (direction_transmit_or_receive_n)) begin
            internal_data_bus  = cpu_data_bus;
            data_bus_direction = 1'b0;
        end
        else if ((~dma_chip_select_n) && (~io_read_n)) begin
            internal_data_bus  = dma_data_out;
            data_bus_direction = 1'b0;
        end
        else begin
            internal_data_bus  = data_bus_ext;
            data_bus_direction = 1'b1;
        end
    end


endmodule

