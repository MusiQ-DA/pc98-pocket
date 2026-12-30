// SPDX-License-Identifier: GPL-3.0-or-later
// tb_fdd_rot -- floppy.v's rotation model (FDD Turbo off) against disk physics.
//
// A 2HD disk (8 x 1024 B, 360 rpm) turns once per 166.7 ms, one sector slot
// per 20.83 ms. With FDD Turbo off the engine must:
//   * finish consecutive sectors of a multi-sector READ DATA one slot apart,
//     the firmware fill (modelled here as 8.5 ms per sector, like
//     fdd_service.c) running in parallel with the turn, not in series;
//   * finish a single READ DATA at the end of sector R's slot, i.e. after a
//     rotational latency in [0, 166.7] ms plus one slot;
//   * not add a revolution when the firmware is slower than a slot (the
//     completion is max(fill, physics));
//   * answer READ ID at the next header (<= one slot), naming that sector.
// With FDD Turbo on the old fast path must be unchanged: completion right
// behind the fill, READ ID after the fixed 500-clock wait.
//
// clock_rate is the real clk_chipset (42.954545 MHz), so a "clock" here is a
// real chipset clock and the numbers are in real milliseconds.
`timescale 1ns/1ps
`default_nettype none

module tb_fdd_rot;
    localparam int  CLK_HZ  = 42_954_545;
    localparam real CLK_MS  = CLK_HZ / 1000.0;
    localparam real SLOT_MS = 1000.0 / (6.0 * 8.0);     // 20.833
    localparam real REV_MS  = 1000.0 / 6.0;             // 166.667

    logic clk = 0, rst = 1;
    always #5 clk = ~clk;
    longint cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    logic [2:0]  fd_addr;
    logic        fd_write = 1'b0, fd_read = 1'b0;
    logic [7:0]  fd_wdata = 8'h00;
    wire  [7:0]  fd_rdata;
    wire         fd_irq, fd_busy;
    wire  [1:0]  fdd_request;

    logic        mgmt_write = 1'b0;
    logic [3:0]  mgmt_address = 4'd0;
    logic [15:0] mgmt_writedata = 16'd0;
    wire  [15:0] mgmt_rdata;

    wire        feed_wr_m, feed_rd_m;
    wire  [3:0] feed_addr_m;
    wire [15:0] feed_wdata_m;
    wire [14:0] feed_lba;
    int         feed_idx;
    wire        dma_mem_wr;
    wire [19:0] dma_mem_addr;
    wire  [7:0] dma_mem_wd;
    logic [7:0] dma_mem [0:262143];
    logic       dma_wr_p = 1'b0;
    logic [7:0] dma_port = 8'd0, dma_wd = 8'd0;
    wire  [7:0] feed_byte = feed_idx[7:0];
    wire        fdc_dreq_w, fdc_ack_p, fdc_tc_p;
    wire  [7:0] fdc_dma_w, fdc_dma_r;
    logic       turbo = 1'b0;

    // The firmware: a request is answered only after feed_delay clocks.
    int   feed_delay = int'(8.5 * CLK_MS);
    int   req_age = 0;
    always_ff @(posedge clk)
        if (!fdd_request[0]) req_age <= 0;
        else if (req_age < 32'h7FFF_FFFF) req_age <= req_age + 1;
    wire feed_en = req_age >= feed_delay;

    always_ff @(posedge clk)
        if (dma_mem_wr) dma_mem[dma_mem_addr] <= dma_mem_wd;

    wire        mgmt_wr_m    = feed_wr_m | mgmt_write;
    wire  [3:0] mgmt_addr_m  = (feed_wr_m | feed_rd_m) ? feed_addr_m : mgmt_address;
    wire [15:0] mgmt_wdata_m = feed_wr_m ? feed_wdata_m : mgmt_writedata;

    floppy #(.NOT_READY_ENDS_COMMAND(1)) u_floppy (
        .clk            (clk),
        .rst_n          (~rst),
        .dma_req        (fdc_dreq_w),
        .dma_ack        (fdc_ack_p),
        .dma_tc         (fdc_tc_p),
        .dma_readdata   (fdc_dma_r),
        .dma_writedata  (fdc_dma_w),
        .irq            (fd_irq),
        .busy           (fd_busy),
        .io_address     (fd_addr),
        .io_read        (fd_read),
        .io_readdata    (fd_rdata),
        .io_write       (fd_write),
        .io_writedata   (fd_wdata),
        .fdd0_inserted  (),
        .mgmt_address   (mgmt_addr_m),
        .mgmt_fddn      (1'b0),
        .mgmt_write     (mgmt_wr_m),
        .mgmt_writedata (mgmt_wdata_m),
        .mgmt_read      (feed_rd_m),
        .mgmt_readdata  (mgmt_rdata),
        .wp             (2'b00),
        .clock_rate     (28'(CLK_HZ)),
        .turbo          (turbo),
        .force_ready    (1'b0),
        .request        (fdd_request)
    );

    tb_fdd_dma_model u_dma (
        .clk        (clk),
        .io_wr      (dma_wr_p),
        .io_rd      (1'b0),
        .io_addr    (dma_port),
        .io_wdata   (dma_wd),
        .io_rdata   (),
        .drq        (fdc_dreq_w),
        .dack       (fdc_ack_p),
        .tc         (fdc_tc_p),
        .ddata_i    (fdc_dma_w),
        .ddata_o    (fdc_dma_r),
        .mem_wr     (dma_mem_wr),
        .mem_addr   (dma_mem_addr),
        .mem_wdata  (dma_mem_wd),
        .mem_rdata  (dma_mem[dma_mem_addr]),
        .feed_en    (feed_en),
        .sec_req    (fdd_request),
        .mgmt_wr    (feed_wr_m),
        .mgmt_addr  (feed_addr_m),
        .mgmt_wdata (feed_wdata_m),
        .mgmt_rd    (feed_rd_m),
        .mgmt_rdata (mgmt_rdata),
        .media_1024 (1'b1),
        .feed_lba   (feed_lba),
        .feed_idx   (feed_idx),
        .feed_byte  (feed_byte)
    );

    // Every sector completion (the S_WAIT exit the rotation gate holds).
    longint done_at [0:31];
    int     done_n = 0;
    int     done_slot [0:31];
    always @(posedge clk)
        if (u_floppy.state == 4'd9 && u_floppy.command_wait_counter == 0
            && u_floppy.rot_gate && !u_floppy.cmd_read_id_in_progress
            && done_n < 32) begin
            done_at[done_n]   <= cyc;
            done_slot[done_n] <= u_floppy.rot_slot;
            done_n            <= done_n + 1;
        end

    int errors = 0;
    task automatic check(input string what, input bit ok, input real v);
        if (!ok) begin errors++; $display("  FAIL %-50s %0.3f", what, v); end
        else            $display("  ok   %-50s %0.3f", what, v);
    endtask

    task automatic wr(input int which, input [7:0] v);
        fd_addr = which[2:0]; fd_wdata = v;
        @(negedge clk); fd_write = 1'b1;
        @(negedge clk); fd_write = 1'b0;
        #1;
    endtask
    task automatic rd(input int which, output logic [7:0] v);
        fd_addr = which[2:0];
        @(negedge clk); fd_read = 1'b1;
        @(negedge clk); fd_read = 1'b0;
        #1; v = fd_rdata; #1;
    endtask
    task automatic dma_wr(input [7:0] port, input [7:0] v);
        @(negedge clk); dma_port = port; dma_wd = v; dma_wr_p = 1'b1;
        @(negedge clk); dma_wr_p = 1'b0;
        #1;
    endtask

    task automatic mount_2hd;
        @(negedge clk); mgmt_address=4'd2; mgmt_writedata=16'd77;   mgmt_write=1'b1;
        @(negedge clk); mgmt_address=4'd3; mgmt_writedata=16'd8;
        @(negedge clk); mgmt_address=4'd4; mgmt_writedata=16'd1232;
        @(negedge clk); mgmt_address=4'd5; mgmt_writedata=16'd2;
        @(negedge clk); mgmt_address=4'd6; mgmt_writedata=16'd1;   // 1024-byte
        @(negedge clk); mgmt_address=4'd0; mgmt_writedata=16'h0001;
        @(negedge clk); mgmt_write=1'b0;
        #1;
    endtask

    // READ DATA C0 H0 R=r N3 EOT8 of n sectors by DMA; returns ms from the
    // last command byte to the interrupt, and ST0.
    task automatic read_n(input [7:0] r, input int n, output real ms, output logic [7:0] st0);
        logic [7:0] b;
        longint t0;
        int guard;
        logic [15:0] cnt;
        cnt = 16'(n * 1024 - 1);
        dma_wr(8'h19, 8'h00);
        dma_wr(8'h17, 8'h46);
        dma_wr(8'h09, 8'h00); dma_wr(8'h09, 8'h00);
        dma_wr(8'h23, 8'h01);
        dma_wr(8'h0B, cnt[7:0]); dma_wr(8'h0B, cnt[15:8]);
        dma_wr(8'h15, 8'h02);
        wr(5, 8'h46); wr(5, 8'h00); wr(5, 8'h00); wr(5, 8'h00);
        wr(5, r);     wr(5, 8'h03); wr(5, 8'h08); wr(5, 8'h1B);
        wr(5, 8'hFF);
        t0 = cyc;
        guard = 0;
        while (!fd_irq && guard < 400_000_000) begin @(negedge clk); guard++; end
        ms = real'(cyc - t0) / CLK_MS;
        rd(5, st0);
        for (int i = 0; i < 6; i++) rd(5, b);
    endtask

    // RECALIBRATE unit u, then SENSE INTERRUPT STATUS; ms to the interrupt.
    task automatic recal(input [7:0] u, output real ms, output logic [7:0] st0);
        logic [7:0] b;
        longint t0;
        int guard;
        wr(5, 8'h07); wr(5, u);
        t0 = cyc;
        guard = 0;
        while (!fd_irq && guard < 400_000_000) begin @(negedge clk); guard++; end
        ms = real'(cyc - t0) / CLK_MS;
        wr(5, 8'h08); rd(5, st0); rd(5, b);
    endtask

    task automatic read_id(output real ms, output logic [7:0] st0, output logic [7:0] rr,
                           input logic [7:0] op = 8'h4A);
        logic [7:0] b;
        longint t0;
        int guard;
        wr(5, op); wr(5, 8'h00);
        t0 = cyc;
        guard = 0;
        while (!fd_irq && guard < 400_000_000) begin @(negedge clk); guard++; end
        ms = real'(cyc - t0) / CLK_MS;
        rd(5, st0); rd(5, b); rd(5, b); rd(5, b); rd(5, b); rd(5, rr); rd(5, b);
    endtask

    initial begin
        real ms, d, lat_min, lat_max;
        logic [7:0] st0, rr;
        int n0;
        $display("=== FDD rotation model (2HD, 360 rpm, 8 x 1024) ===");
        repeat (4) @(posedge clk); rst = 1'b0;
        repeat (2) @(negedge clk);
        mount_2hd;
        wr(2, 8'h3C);           // enable | irq | motor0 | motor1

        // ---- consecutive: 8 sectors in one command, one slot apart ----------
        n0 = done_n;
        read_n(8'd1, 8, ms, st0);
        check("8-sector read ST0 normal", (st0 & 8'hC0) == 0, st0);
        check("8 sector completions seen", done_n - n0 == 8, done_n - n0);
        for (int i = n0 + 1; i < n0 + 8; i++) begin
            d = real'(done_at[i] - done_at[i-1]) / CLK_MS;
            check($sformatf("  sector %0d -> %0d interval ~20.83 ms", i-n0, i-n0+1),
                  d > SLOT_MS - 0.05 && d < SLOT_MS + 0.05, d);
        end
        check("8-sector total in [8, 16] slots",
              ms >= 8 * SLOT_MS - 0.1 && ms <= 8 * SLOT_MS + REV_MS + 0.2, ms);

        // ---- random single-sector reads: rotational latency + one slot -----
        lat_min = 1e9; lat_max = 0;
        for (int k = 0; k < 6; k++) begin
            logic [7:0] r;
            r = 8'(((k * 5 + 3) % 8) + 1);
            repeat ((k * 7919 + 1234) * 97 % 3_000_000) @(negedge clk);
            n0 = done_n;
            read_n(r, 1, ms, st0);
            check($sformatf("random R=%0d ST0 normal", r), (st0 & 8'hC0) == 0, st0);
            check($sformatf("  R=%0d latency in [slot, rev+slot] ms", r),
                  ms >= SLOT_MS - 0.1 && ms <= REV_MS + SLOT_MS + 0.2, ms);
            check($sformatf("  R=%0d ends as slot R-1 leaves the head", r),
                  done_slot[n0] == (r % 8), done_slot[n0]);
            if (ms < lat_min) lat_min = ms;
            if (ms > lat_max) lat_max = ms;
        end
        $display("  random latency spread %0.1f .. %0.1f ms", lat_min, lat_max);
        check("random latencies differ (rotation, not a constant)", lat_max - lat_min > 10.0, lat_max - lat_min);

        // ---- slow firmware: no extra revolution -----------------------------
        feed_delay = int'(30.0 * CLK_MS);
        n0 = done_n;
        read_n(8'd1, 3, ms, st0);
        for (int i = n0 + 1; i < n0 + 3; i++) begin
            d = real'(done_at[i] - done_at[i-1]) / CLK_MS;
            check($sformatf("  30 ms firmware: interval = fill, not +rev (%0d)", i-n0),
                  d > 30.0 && d < 31.0, d);
        end
        feed_delay = int'(8.5 * CLK_MS);

        // ---- READ ID: the next header ---------------------------------------
        for (int k = 0; k < 3; k++) begin
            repeat (k * 400_000 + 77) @(negedge clk);
            read_id(ms, st0, rr);
            check("READ ID ST0 normal", (st0 & 8'hC0) == 0, st0);
            check("  READ ID within one slot", ms <= SLOT_MS + 0.1, ms);
            check("  READ ID names the sector under the head",
                  rr == u_floppy.rot_slot + 1 && rr >= 1 && rr <= 8, rr);
        end

        // ---- ND/MA after two index pulses ------------------------------------
        for (int k = 0; k < 2; k++) begin
            repeat (k * 1_700_000 + 99) @(negedge clk);
            read_id(ms, st0, rr, 8'h0A);    // FM READ ID of MFM media
            check("FM READ ID fails IC0", (st0 & 8'hC0) == 8'h40, st0);
            check("  ...after 2 index pulses [166.7, 333.3] ms",
                  ms >= REV_MS - 0.1 && ms <= 2 * REV_MS + 0.1, ms);
        end
        read_n(8'd9, 1, ms, st0);           // R=9 > spt=8
        check("READ DATA R=9 fails IC0", (st0 & 8'hC0) == 8'h40, st0);
        check("  ...after 2 index pulses [166.7, 333.3] ms",
              ms >= REV_MS - 0.1 && ms <= 2 * REV_MS + 0.1, ms);

        // ---- RECALIBRATE of an absent unit: inside the BIOS's Turbo timeout -
        wr(7, 8'h00);                       // data rate 0: 1 ms SRT units
        wr(5, 8'h03); wr(5, 8'hBF); wr(5, 8'h32);   // SPECIFY SRT=B (5 ms)
        recal(8'h02, ms, st0);
        check("recal unit 2 ends SE|EC|IC0 (0x72)", st0 == 8'h72, st0);
        check("  ...well inside the BIOS sweep's 293 ms at Turbo", ms < 20.0, ms);
        recal(8'h00, ms, st0);
        check("recal unit 0 (at track 0) is quick", ms < 6.0, ms);

        // ---- FDD Turbo: the old fast path -----------------------------------
        turbo = 1'b1;
        for (int k = 0; k < 3; k++) begin
            repeat (k * 1_000_000 + 55) @(negedge clk);
            read_n(8'(k * 3 + 2), 1, ms, st0);
            check("turbo read ST0 normal", (st0 & 8'hC0) == 0, st0);
            check("  turbo read = fill + small (no rotation)",
                  ms > 8.5 && ms < 8.5 + 0.2, ms);
        end
        read_id(ms, st0, rr);
        check("turbo READ ID after the fixed wait (< 0.05 ms)", ms < 0.05, ms);
        read_id(ms, st0, rr, 8'h0A);
        check("turbo FM READ ID fails at once", (st0 & 8'hC0) == 8'h40 && ms < 0.05, ms);
        read_n(8'd9, 1, ms, st0);
        check("turbo READ DATA R=9 fails at once", (st0 & 8'hC0) == 8'h40 && ms < 0.05, ms);
        recal(8'h03, ms, st0);
        check("turbo recal unit 3: one (1/8) step, as before", st0 == 8'h73 && ms < 2.0, ms);

        if (errors == 0) $display("PASS tb_fdd_rot");
        else             $display("FAILED tb_fdd_rot: %0d", errors);
        $finish;
    end
endmodule
