//
// tb_fdc_errors -- what floppy.v answers when a command cannot be carried out,
// and where it stops when it can. The guest side is the 765 protocol on the I/O
// ports; the management side is a tiny disk server that fills or drains the FIFO
// from `image`, or ends a request with an error (management register 7) for the
// LBA in `bad_lba`.
//
// Checked: a sector the server cannot serve ends READ and WRITE with IC0 and the
// ST1 it named; units 2/3 are not ready and touch neither disk; R=0, a cylinder
// past the end and a foreign N answer IC0|ND; EOT ends a DMA transfer; FORMAT
// TRACK stops after SC sectors, follows the head rather than the ID's C, and
// passes over IDs outside the image; a chip reset mid-command drops the command
// but not the head position; a seek's arrival leaves another result alone.
//
// Build + run (from the repo root):
//   $ verilator --binary --timing -Wno-fatal --top-module tb_fdc_errors \
//     fpga/core/common/floppy.v fpga/core/common/simple_fifo.v \
//     sim/tb_fdc_errors.sv -o fe --Mdir /tmp/obj_fdcerr && /tmp/obj_fdcerr/fe
//
// SPDX-License-Identifier: GPL-3.0-or-later
//
`default_nettype none
`timescale 1ns/1ps

module tb_fdc_errors;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic       dma_ack = 0, dma_tc = 0;
    logic [7:0] dma_rd = 0;
    wire  [7:0] dma_wr, io_q;
    wire        dma_req, irq;
    logic [2:0] a = 0;
    logic       rd = 0, wr = 0;
    logic [7:0] d = 0;
    logic [3:0] ma = 0;
    logic       mdrv = 0, mwr = 0, mrd = 0;
    logic [15:0] md = 0;
    wire  [15:0] mq;
    wire  [1:0] request;

    floppy #(.NOT_READY_ENDS_COMMAND(1)) dut (
        .clk(clk), .rst_n(rst_n),
        .dma_req(dma_req), .dma_ack(dma_ack), .dma_tc(dma_tc),
        .dma_readdata(dma_rd), .dma_writedata(dma_wr), .irq(irq), .busy(),
        .io_address(a), .io_read(rd), .io_readdata(io_q), .io_write(wr), .io_writedata(d),
        .fdd0_inserted(),
        .mgmt_address(ma), .mgmt_fddn(mdrv), .mgmt_write(mwr), .mgmt_writedata(md),
        .mgmt_read(mrd), .mgmt_readdata(mq),
        .wp(2'b00), .clock_rate(28'd200000), .turbo(1'b1), .force_ready(1'b0),
        .request(request),
        .dbg_cmd_accepts(), .dbg_cmd_drops(), .dbg_reply_left(), .dbg_xfer(),
        .dbg_command(), .dbg_sector_info(), .dbg2()
    );

    int fails = 0;
    task automatic check(input logic ok, input string what);
        if (!ok) begin fails++; $display("FAIL %s", what); end
        else $display("ok   %s", what);
    endtask

    // ------------------------------------------------------------ disk server
    localparam int SPT = 8, TOTAL = 80 * 2 * SPT;
    logic [7:0] image [0:1][0:TOTAL-1];   // one byte stands for a whole sector
    int         bad_lba = -1;
    logic [7:0] bad_st1 = 8'h04;
    int         writes = 0;

    task automatic m_wr(input logic drv, input logic [3:0] r, input logic [15:0] v);
        @(posedge clk); ma <= r; mdrv <= drv; md <= v; mwr <= 1;
        @(posedge clk); mwr <= 0;
        @(posedge clk);
    endtask

    logic serving = 0;
    initial forever begin
        @(posedge clk);
        if (serving && request != 0) begin
            automatic logic [15:0] r0;
            automatic logic w = request[1];
            ma <= 0; @(posedge clk); @(posedge clk); r0 = mq;
            if (int'(r0[14:0]) == bad_lba)
                m_wr(r0[15], 4'd7, {8'd0, bad_st1});
            else if (!w)
                for (int i = 0; i < 512; i++) m_wr(r0[15], 4'd15, {8'd0, image[r0[15]][r0[14:0]]});
            else begin
                automatic logic [7:0] peek;
                ma <= 4'd7; repeat (4) @(posedge clk); peek = mq[7:0];
                for (int i = 0; i < 512 && request[1]; i++) begin
                    ma <= 4'd15; repeat (3) @(posedge clk);
                    if (i == 0 && mq[7:0] !== peek) begin fails++; $display("FAIL peek"); end
                    if (i == 511) begin image[r0[15]][r0[14:0]] = mq[7:0]; writes++; end
                    mrd <= 1; @(posedge clk); mrd <= 0;
                end
            end
            repeat (6) @(posedge clk);
        end
    end

    // ------------------------------------------------------------- DMA channel
    int   dma_left = 0, dma_moved = 0;
    logic [7:0] dma_src [0:63];
    int   dma_idx = 0;
    logic dma_const = 1;
    logic [7:0] dma_val = 0, dma_last = 0;
    initial forever begin
        @(posedge clk);
        if (dma_req && dma_left > 0) begin
            repeat (2) @(posedge clk);
            dma_rd <= dma_const ? dma_val : dma_src[dma_idx & 63];
            dma_last <= dma_wr;
            dma_ack <= 1; dma_tc <= dma_left == 1;
            @(posedge clk); dma_ack <= 0; dma_tc <= 0;
            dma_left--; dma_moved++; dma_idx++;
            repeat (2) @(posedge clk);
        end
    end

    // -------------------------------------------------------------- guest side
    logic [7:0] q;
    task automatic in8(input logic [2:0] p);
        @(negedge clk); a = p; rd = 1;
        @(negedge clk); rd = 0; q = io_q;      // registered: one clock after the strobe
        repeat (2) @(posedge clk);
    endtask
    task automatic out8(input logic [2:0] p, input logic [7:0] v);
        @(negedge clk); a = p; d = v; wr = 1;
        @(negedge clk); wr = 0;
        repeat (3) @(posedge clk);
    endtask
    task automatic cmd(input logic [71:0] bytes_, input int n);
        for (int i = n - 1; i >= 0; i--) out8(3'd5, bytes_[8*i +: 8]);
    endtask
    logic [7:0] res [0:6];
    logic       got_irq;
    // Wait for the result phase and collect seven bytes; ST0 = FF on a time-out.
    task automatic result(input int limit = 400000);
        int t; t = 0; got_irq = 0;
        for (int i = 0; i < 7; i++) res[i] = 8'hFF;
        while (t < limit) begin
            @(posedge clk); t++; if (irq) got_irq = 1;
            if ((t & 63) == 0) begin in8(3'd4); if ((q & 8'hD0) == 8'hD0) break; end
        end
        if (t < limit) for (int i = 0; i < 7; i++) begin in8(3'd5); res[i] = q; end
    endtask
    task automatic sense(output logic [7:0] st0, output logic [7:0] pcn);
        out8(3'd5, 8'h08); in8(3'd5); st0 = q; pcn = 8'hFF;
        if (st0 != 8'h80) begin in8(3'd5); pcn = q; end
    endtask
    task automatic seek(input logic [1:0] u, input logic h, input logic [7:0] c);
        automatic logic [7:0] s, p;
        cmd({48'd0, 8'h0F, 5'd0, h, u, c}, 3);
        while (!irq) @(posedge clk);
        sense(s, p);
        check(s[5] && s[1:0] == u, $sformatf("seek unit %0d to %0d: ST0 %02x PCN %0d", u, c, s, p));
    endtask
    function automatic logic [71:0] rw(input logic [7:0] op, input logic [7:0] hu, c, r, n, eot);
        rw = {op, hu, c, 7'd0, hu[2], r, n, eot, 8'h1B, 8'hFF};
    endfunction

    logic [7:0] st0, pcn;


    initial begin
        for (int i = 0; i < TOTAL; i++) begin image[0][i] = 8'(i); image[1][i] = 8'(~i); end
        repeat (10) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
        for (int k = 0; k < 2; k++) begin
            m_wr(k[0], 2, 80); m_wr(k[0], 3, SPT); m_wr(k[0], 4, TOTAL);
            m_wr(k[0], 5, 2); m_wr(k[0], 6, 0); m_wr(k[0], 1, 0); m_wr(k[0], 0, 1);
        end
        serving = 1;
        out8(3'd2, 8'h3C);
        for (int k = 0; k < 4; k++) sense(st0, pcn);
        cmd({48'd0, 24'h03DF02}, 3);                  // SPECIFY, DMA

        // a good read, stopped by TC
        dma_left = 1024;
        cmd(rw(8'hE6, 8'h00, 2, 3, 2, 8), 9); result();
        check(res[0] == 8'h00 && dma_moved == 1024 && dma_last == 8'(2*16+3), $sformatf("read C2 R3-4: ST0 %02x, %0d bytes", res[0], dma_moved));

        // the server has no such sector / the card failed
        bad_lba = 2 * 16 + 2; dma_moved = 0; dma_left = 512;
        cmd(rw(8'hE6, 8'h00, 2, 3, 2, 8), 9); result();
        check(res[0] == 8'h40 && res[1] == 8'h04 && got_irq && dma_moved == 0, $sformatf("missing sector: ST0 %02x ST1 %02x", res[0], res[1]));
        check(res[3] == 2 && res[5] == 3 && res[6] == 2, "missing sector: C/R/N");
        bad_st1 = 8'h20; writes = 0; dma_val = 8'hEE;
        cmd(rw(8'hC5, 8'h00, 2, 3, 2, 8), 9); result();
        check(res[0] == 8'h40 && res[1] == 8'h20 && writes == 0, $sformatf("failed write: ST0 %02x ST1 %02x", res[0], res[1]));
        bad_lba = -1; dma_left = 512;
        cmd(rw(8'hC5, 8'h00, 2, 3, 2, 8), 9); result();
        check(res[0] == 8'h00 && image[0][34] == 8'hEE && writes == 1, "write after the error");

        // unit 2: not ready, neither disk touched, position kept
        seek(2'd0, 1'b0, 8'd40);
        writes = 0; dma_left = 512; dma_moved = 0;
        cmd(rw(8'hC5, 8'h02, 2, 3, 2, 8), 9); result();
        check(res[0] == 8'h4A && writes == 0 && dma_moved == 0, $sformatf("write to unit 2: ST0 %02x", res[0]));
        cmd({56'd0, 16'h4A02}, 2); result();
        check(res[0][7:6] == 2'b01 && res[0][1:0] == 2'd2, $sformatf("READ ID of unit 2: ST0 %02x", res[0]));
        seek(2'd2, 1'b0, 8'd5);
        cmd({56'd0, 16'h4A00}, 2); result();
        check(res[0] == 8'h00 && res[3] == 40, $sformatf("drive 0 still on C%0d", res[3]));

        // IDs the media does not have
        cmd(rw(8'hC5, 8'h00, 1, 0, 2, 8), 9); result();
        check(res[0] == 8'h40 && res[1] == 8'h04 && writes == 0, $sformatf("R=0: ST0 %02x ST1 %02x", res[0], res[1]));
        cmd(rw(8'hE6, 8'h00, 80, 1, 2, 8), 9); result();
        check(res[0] == 8'h40 && res[1] == 8'h04 && res[3] == 80, $sformatf("C=80: ST0 %02x ST1 %02x", res[0], res[1]));
        cmd(rw(8'hE6, 8'h00, 1, 1, 1, 8), 9); result();
        check(res[0] == 8'h40 && res[1] == 8'h04 && res[6] == 1, $sformatf("N=1: ST0 %02x ST1 %02x", res[0], res[1]));

        // EOT ends it although the DMA count is longer
        dma_left = 4096; dma_moved = 0; writes = 0; dma_val = 8'h5A;
        cmd(rw(8'h45, 8'h00, 3, 8, 2, 8), 9); result();
        check(res[0] == 8'h00 && dma_moved == 512 && writes == 1 && image[0][3*16+7] == 8'h5A && image[0][4*16] == 8'(4*16),
              $sformatf("EOT, no TC: ST0 %02x, %0d bytes, %0d sectors", res[0], dma_moved, writes));
        dma_left = 65536; dma_moved = 0;
        cmd(rw(8'hC6, 8'h00, 3, 7, 2, 8), 9); result();
        check(res[0][7:6] == 0 && dma_moved == 10 * 512, $sformatf("EOT with MT runs both heads: %0d bytes", dma_moved));
        dma_left = 65536; dma_moved = 0;
        cmd(rw(8'h46, 8'h00, 3, 7, 2, 8'h20), 9); result();
        check(res[0][7:6] == 0 && dma_moved == 2 * 512, $sformatf("EOT past the track: %0d bytes", dma_moved));

        // deleted-data and diagnostic opcodes run as read / write
        dma_left = 512; dma_moved = 0;
        cmd(rw(8'h4C, 8'h00, 5, 1, 2, 8), 9); result();
        check(res[0] == 0 && dma_moved == 512 && dma_last == 8'(5*16), $sformatf("READ DELETED: ST0 %02x", res[0]));
        dma_left = 512; dma_moved = 0;
        cmd(rw(8'h42, 8'h00, 5, 2, 2, 8), 9); result();
        check(res[0] == 0 && dma_moved == 512 && dma_last == 8'(5*16+1), $sformatf("READ DIAGNOSTIC: ST0 %02x", res[0]));
        dma_left = 512; dma_val = 8'hD9;
        cmd(rw(8'h49, 8'h00, 5, 3, 2, 8), 9); result();
        check(res[0] == 0 && image[0][5*16+2] == 8'hD9, $sformatf("WRITE DELETED: ST0 %02x", res[0]));

        // FORMAT: SC sectors although the DMA count is longer; the head's
        // cylinder, not the ID's; one ID outside the track passed over
        seek(2'd0, 1'b0, 8'd10);
        for (int i = 0; i < 16; i++) begin
            dma_src[i*4] = 8'd30; dma_src[i*4+1] = 0; dma_src[i*4+2] = 8'(i + 1); dma_src[i*4+3] = 2;
        end
        dma_src[7*4+2] = 8'd9;
        dma_const = 0; dma_idx = 0; dma_left = 64; dma_moved = 0; writes = 0;
        cmd({24'd0, 8'h4D, 8'h00, 8'h02, 8'h08, 8'h50, 8'hE5}, 6); result();
        dma_const = 1;
        check(res[0] == 0 && dma_moved == 32 && writes == 7, $sformatf("format: ST0 %02x, %0d ID bytes, %0d sectors", res[0], dma_moved, writes));
        check(image[0][10*16] == 8'hE5 && image[0][10*16+6] == 8'hE5 && image[0][10*16+7] == 8'(10*16+7)
              && image[0][30*16] == 8'(30*16) && image[0][TOTAL-1] == 8'(TOTAL-1), "format: footprint");
        seek(2'd0, 1'b0, 8'd80);
        dma_const = 0; dma_idx = 0; dma_left = 32; writes = 0;
        cmd({24'd0, 8'h4D, 8'h00, 8'h02, 8'h08, 8'h50, 8'hE5}, 6); result();
        dma_const = 1;
        check(res[0][7:6] == 0 && writes == 0 && image[0][TOTAL-1] == 8'(TOTAL-1), "format past the last cylinder writes nothing");
        cmd({24'd0, 8'h4D, 8'h00, 8'h03, 8'h08, 8'h50, 8'hE5}, 6); result();
        check(res[0] == 8'h40 && res[1] == 8'h04, $sformatf("format N=3 on 512-byte media: ST0 %02x ST1 %02x", res[0], res[1]));

        // a reset in the middle of a command's parameters
        seek(2'd0, 1'b0, 8'd40);
        cmd({40'd0, 8'hE6, 8'h00, 8'h02, 8'h00}, 4);
        out8(3'd2, 8'h38); out8(3'd2, 8'h3C);
        for (int k = 0; k < 4; k++) sense(st0, pcn);
        cmd({56'd0, 16'h4A00}, 2); result();
        check(res[0] == 0 && res[3] == 40, $sformatf("after a reset: READ ID ST0 %02x C%0d", res[0], res[3]));

        // a seek landing while another command's result waits
        cmd({48'd0, 24'h0F0114}, 3);
        cmd({56'd0, 16'h0A00}, 2);
        while (!irq) @(posedge clk);
        repeat (400000) @(posedge clk);
        result();
        check(res[0] == 8'h40 && res[1] == 8'h04, $sformatf("FM READ ID with a seek landing: ST0 %02x ST1 %02x", res[0], res[1]));
        while (!irq) @(posedge clk);
        sense(st0, pcn);
        check(st0 == 8'h21 && pcn == 8'h14, $sformatf("... and the seek is still sensed: %02x %02x", st0, pcn));

        if (fails == 0) $display("PASS tb_fdc_errors"); else $display("FAIL tb_fdc_errors: %0d", fails);
        $finish;
    end

    initial begin #200_000_000; $display("FAIL tb_fdc_errors: watchdog"); $finish; end
endmodule
`default_nettype wire
