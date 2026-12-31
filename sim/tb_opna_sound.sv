//
// tb_opna_sound -- do the levels and rates that software hears match a real
// board? tb_pc98_opna covers the ports and tb_fm_replay the output stage;
// this one covers the corrections taken from doublej472/MiSTer_PC9821, whose
// author measured a PC-9821Xe10 with a -86 board:
//   1. the SSG's sixteen volumes
//   2. the SSG against the FM: a full 440 Hz square is 8.8 dB under a TL 0
//      440 Hz sine
//   3. the length of an LFO step, eight rates
//   4. tremolo with the LFO off: the full depth, not none (AMS 3: 11.8 dB)
//   5. 0xAC-0xAE and 0xA4-0xA6 are two latches
//   6. a key-off with the SSG-EG inverted does not jump in level
//
// SPDX-License-Identifier: GPL-3.0-or-later
//

`default_nettype none
`timescale 1ns/1ps

module tb_opna_sound;
    logic clk = 0;
    always #11.64 clk = ~clk;           // clk_chipset, 42.954545 MHz

    logic       rst = 1'b1;
    logic       cs = 1'b0;
    logic [1:0] a2a1 = 2'b00;
    logic       io_write_n = 1'b1;
    logic [7:0] data_in = 8'h00;
    wire signed [15:0] snd_l, snd_r;

    // as Peripherals.sv builds it
    pc98_opna #(.USE_ADPCM(1), .USE_PCM(0)) dut (
        .clk(clk), .rst(rst), .cs(cs), .a2a1(a2a1),
        .io_read_n(1'b1), .io_write_n(io_write_n),
        .data_in(data_in), .data_out(), .read_select(),
        .ext_enable(1'b1), .joy(8'hFF), .irq(),
        .mg_reg(4'd0), .mg_wr(1'b0), .mg_wdata(16'd0), .mg_rdata(),
        .adpcmb_addr(), .adpcmb_roe_n(), .adpcmb_data(8'h00),
        .snd_l(snd_l), .snd_r(snd_r)
    );

    int errors = 0;
    task automatic check(input string what, input logic ok);
        if (!ok) errors++;
        $display("  %s %s", ok ? "ok  " : "FAIL", what);
    endtask

    task automatic io_wr(input [1:0] port, input [7:0] v);
        @(negedge clk);
        a2a1 = port; data_in = v; cs = 1'b1; io_write_n = 1'b0;
        repeat (4) @(negedge clk);
        io_write_n = 1'b1; cs = 1'b0;
        repeat (8) @(negedge clk);
    endtask

    task automatic wr(input [7:0] r, input [7:0] v);
        io_wr(2'b00, r);
        io_wr(2'b01, v);
        repeat (1200) @(negedge clk);   // the register's slot comes round
    endtask

    // RMS around the mean, in dB, over 'n' clocks
    task automatic level(input int n, output real db);
        real s, s2, x;
        s = 0; s2 = 0;
        for (int i = 0; i < n; i++) begin
            @(negedge clk);
            x = real'(snd_l); s += x; s2 += x * x;
        end
        s = s / n;
        db = 10.0 * $log10(s2 / n - s * s + 1.0e-9);
    endtask

    localparam int T440 = 97624;        // clocks in one 440 Hz period
    localparam int VOL [16] = '{0, 8, 13, 19, 28, 38, 55, 73, 108, 142, 206,
                                273, 404, 532, 770, 1023};
    localparam int STEP [8] = '{108, 77, 71, 67, 62, 44, 8, 5};

    // attenuation of all 24 slots, one turn apart
    logic [9:0] eg_hist [24];
    int         eg_i = 0;
    int         eg_jump = 0;
    logic       eg_watch = 1'b0;
    always @(posedge clk) if (dut.u_opna.clk_en) begin
        automatic int d = int'(dut.u_opna.u_eg.eg_V) - int'(eg_hist[eg_i]);
        if (d < 0) d = -d;
        if (!eg_watch) eg_jump <= 0;
        else if (d > eg_jump) eg_jump <= d;
        eg_hist[eg_i] <= dut.u_opna.u_eg.eg_V;
        eg_i <= (eg_i == 23) ? 0 : eg_i + 1;
    end

    real fm_db, ssg_db, am_db;
    int  top, n, t;
    logic [6:0] m;

    initial begin
        repeat (256) @(negedge clk);
        rst = 1'b0;
        repeat (3000) @(negedge clk);

        // --- FM: ch1, algorithm 7, slot 1 alone at TL 0, 440 Hz -----------
        wr(8'hB0, 8'h07); wr(8'hB4, 8'hC0);
        wr(8'h40, 8'h00); wr(8'h44, 8'h7F); wr(8'h48, 8'h7F); wr(8'h4C, 8'h7F);
        wr(8'h30, 8'h01); wr(8'h50, 8'h1F); wr(8'h60, 8'h00); wr(8'h70, 8'h00);
        wr(8'h80, 8'h0F);
        wr(8'hA4, 8'h24); wr(8'hA0, 8'h10);
        wr(8'h28, 8'h10);
        repeat (T440) @(negedge clk);
        level(4 * T440, fm_db);

        // the same voice with AM on and the LFO off
        wr(8'hB4, 8'hF0); wr(8'h60, 8'h80);
        repeat (T440 / 4) @(negedge clk);
        level(4 * T440, am_db);
        $display("tremolo depth with the LFO off: %.2f dB", fm_db - am_db);
        check("AMS 3 with the LFO off is the full 11.8 dB",
              fm_db - am_db > 11.5 && fm_db - am_db < 12.1);
        wr(8'h28, 8'h00); wr(8'h60, 8'h00); wr(8'hB4, 8'hC0);

        // --- SSG: channel A, 440 Hz ---------------------------------------
        wr(8'h00, 8'h1C); wr(8'h01, 8'h01); wr(8'h07, 8'h3E);
        wr(8'h09, 8'h00); wr(8'h0A, 8'h00); wr(8'h08, 8'h0F);
        repeat (T440) @(negedge clk);
        level(4 * T440, ssg_db);
        $display("SSG square against FM sine: %.2f dB", ssg_db - fm_db);
        check("the SSG is 8.8 dB under the FM",
              ssg_db - fm_db > -9.1 && ssg_db - fm_db < -8.5);

        wr(8'h00, 8'h08); wr(8'h01, 8'h00);     // short period for the sweep
        for (int v = 0; v < 16; v++) begin
            wr(8'h08, 8'(v));
            top = 0;
            repeat (8000) begin
                @(negedge clk);
                if (int'(dut.u_opna.psg_snd) > top) top = int'(dut.u_opna.psg_snd);
            end
            if (top != VOL[v]) $display("  volume %0d: %0d, want %0d", v, top, VOL[v]);
            check($sformatf("SSG volume %0d", v), top == VOL[v]);
        end
        wr(8'h08, 8'h00);

        // --- LFO step ------------------------------------------------------
        for (int f = 0; f < 8; f++) begin
            wr(8'h22, 8'(8 + f));
            m = dut.u_opna.lfo_mod;
            while (dut.u_opna.lfo_mod == m) @(negedge clk);
            m = dut.u_opna.lfo_mod;
            n = 0;
            while (dut.u_opna.lfo_mod == m) begin
                if (dut.u_opna.zero && dut.u_opna.clk_en) n++;
                @(negedge clk);
            end
            if (n != STEP[f]) $display("  rate %0d: %0d samples, want %0d", f, n, STEP[f]);
            check($sformatf("LFO rate %0d", f), n == STEP[f]);
        end
        wr(8'h22, 8'h00);

        // --- the two frequency latches ---------------------------------------
        wr(8'hAC, 8'h15); wr(8'hA4, 8'h22); wr(8'hA9, 8'h34);
        check("0xA4 leaves the 0xAC latch alone",
              {dut.u_opna.u_mmr.block_ch3op1, dut.u_opna.u_mmr.fnum_ch3op1} == 14'h1534);
        wr(8'hA4, 8'h22); wr(8'hAC, 8'h15); wr(8'hA0, 8'h69);
        // block 4, F-number 0x269 on ch1: seen where the channel is read out
        t = 0;
        repeat (4000) begin
            @(negedge clk);
            if ({dut.u_opna.u_mmr.block_I, dut.u_opna.u_mmr.fnum_I} == 14'h2269) t = 1;
        end
        check("0xAC leaves the 0xA4 latch alone", t == 1);

        // --- key-off under an inverted SSG envelope ---------------------------
        // shape 0x0C starts inverted; release rate 0 is the slowest, so nothing
        // but a level jump moves the attenuation far within one sample
        wr(8'h90, 8'h0C); wr(8'h60, 8'h12); wr(8'h70, 8'h00); wr(8'h80, 8'hF0);
        wr(8'h28, 8'h10);
        repeat (150000) @(negedge clk);
        eg_watch = 1'b1;
        wr(8'h28, 8'h00);
        repeat (20000) @(negedge clk);
        $display("largest level step across the key-off: %0d", eg_jump);
        check("the release goes on from the level that sounded", eg_jump < 32);

        if (errors == 0) $display("PASS tb_opna_sound");
        else             $display("FAIL tb_opna_sound: %0d", errors);
        $finish;
    end
endmodule
`default_nettype wire
