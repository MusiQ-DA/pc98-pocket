// SPDX-License-Identifier: GPL-3.0-or-later
//
// tb_pc98_textframe -- the text plane's row and frame boundaries, through the
// whole PERIPHERALS block: the guest's bus writes in, pixels out.
//
//   A. The first scanline of a row's first cell belongs to that row. Rows of
//      full blocks alternate with empty rows, so the row above shows at once.
//   B. A new start address written during VSYNC moves characters and
//      attributes together, and in the very next picture. The two screens have
//      different half blocks in different colours.
//
`timescale 1ns/1ps
`default_nettype none

module tb_pc98_textframe;

    // clock: the chipset clock (~42.95 MHz; 24 ns here). clk_pc98_dot:
    // the raster's dot clock (~21.05 MHz; 48 ns). Deliberately incommensurate
    // so the two-flop vblank synchronisers see a real crossing.
    logic clock = 1'b0, dot = 1'b0;
    always #12 clock = ~clock;
    always #24 dot   = ~dot;

    logic        reset = 1'b1;
    logic [19:0] address = 20'h0;
    logic [7:0]  din = 8'h00;
    logic        io_rd = 1'b1, io_wr = 1'b1;
    logic        mem_rd = 1'b1, mem_wr = 1'b1;
    logic        aen_n = 1'b0;
    logic        inta_n = 1'b1;

    wire         int_to_cpu;
    wire [7:0]   dout;
    wire         dout_cs;
    wire         vid_vb, vid_vs, vid_hb, vid_hs, de_o;

    wire [5:0] vid_r, vid_g, vid_b;
    wire       vid_txt;
    int errors = 0;

    task automatic iow(input logic [7:0] a, input logic [7:0] d);
        @(posedge clock) begin address <= {12'h0, a}; din <= d; end
        repeat (2) @(posedge clock); io_wr <= 1'b0;
        repeat (4) @(posedge clock); io_wr <= 1'b1;
        repeat (6) @(posedge clock);
    endtask
    task automatic memw(input logic [19:0] a, input logic [7:0] d);
        @(posedge clock) begin address <= a; din <= d; end
        @(posedge clock); mem_wr <= 1'b0;
        repeat (2) @(posedge clock); mem_wr <= 1'b1;
        @(posedge clock);
    endtask
    task automatic cell_w(input int c, input logic [7:0] ch, input logic [7:0] at);
        memw(20'hA0000 + 20'(2*c), ch);
        memw(20'hA0001 + 20'(2*c), 8'h00);
        memw(20'hA2000 + 20'(2*c), at);
    endtask
    task automatic scroll(input logic [11:0] sad);
        iow(8'h62, 8'h70);
        iow(8'h60, sad[7:0]); iow(8'h60, {4'h0, sad[11:8]});
        iow(8'h60, 8'h00); iow(8'h60, 8'h19);            // 400 lines
    endtask

    PERIPHERALS u_periph (
        .clock                  (clock),
        .pc98_analog            (),
        .grcg_active            (),
        .grcg_rmw               (),
        .grcg_mask              (),
        .grcg_tile              (),
        .gvram_disp_page        (),
        .gvram_access_page      (),
        .egc_active             (),
        .egc_wr                 (),
        .egc_rg                 (),
        .egc_d                  (),
        .cpu_ce_negedge         (1'b1),
        .clk_select             (2'b00),
        .reset                  (reset),
        .interrupt_to_cpu       (int_to_cpu),
        .interrupt_acknowledge_n(inta_n),
        .dma_chip_select_n      (),
        .dma_page_chip_select_n (),
        .clk_pc98_dot           (dot),
        .de_o                   (de_o),
        .font_rd_req            (),
        .font_rd_addr           (),
        .font_rd_len            (),
        .font_rd_ack            (1'b0),
        .font_rd_valid          (1'b0),
        .font_rd_data           (16'h0),
        .font_rd_done           (1'b0),
        .cg_rd_req              (),
        .cg_rd_addr             (),
        .cg_rd_len              (),
        .cg_rd_ack              (1'b0),
        .cg_rd_valid            (1'b0),
        .cg_rd_data             (16'h0),
        .cg_rd_done             (1'b0),
        .gv_rd_req              (),
        .gv_rd_addr             (),
        .gv_rd_len              (),
        .gv_rd_ack              (1'b0),
        .gv_rd_valid            (1'b0),
        .gv_rd_data             (16'h0),
        .gv_rd_done             (1'b0),
        .font_wr_clk            (1'b0),
        .font_wr_en             (1'b0),
        .font_wr_addr           (12'h0),
        .font_wr_data           (16'h0),
        .VID_R                  (vid_r),
        .VID_G                  (vid_g),
        .VID_B                  (vid_b),
        .VID_HSYNC              (vid_hs),
        .VID_VSYNC              (vid_vs),
        .VID_HBlank             (vid_hb),
        .VID_VBlank             (vid_vb),
        .mabiki                 (),
        .VID_TXT                (vid_txt),
        .address                (address),
        .latch_address          (),
        .internal_data_bus      (din),
        .data_bus_out           (dout),
        .data_bus_out_from_chipset(dout_cs),
        .scsi_rom_hi            (),
        .interrupt_request      (8'h00),
        .io_read_n              (io_rd),
        .io_write_n             (io_wr),
        .memory_read_n          (mem_rd),
        .memory_write_n         (mem_wr),
        .address_enable_n       (aen_n),
        .timer_counter_out      (),
        .speaker_out            (),
        .kb_byte                (8'h00),
        .kb_valid               (1'b0),
        .kb_ready               (),
        .gdc_draw_req           (),
        .gdc_draw_busy          (),
        .gdc_draw_ops           (),
        .gdc_draw_snaps         (),
        .gdc_srv_done_levels    (2'b00),
        .gdc_draw_to            (),
        .dbg_egc_flag           (),
        .dbg_sysport            (),
        .tvram_dbg_cell         (12'h0),
        .tvram_dbg_word         (),
        .tvram_dbg_q            (),
        .opna_snd_l             (),
        .opna_snd_r             (),
        .mgmt_address           (16'h0),
        .mgmt_read              (1'b0),
        .mgmt_readdata          (),
        .mgmt_write             (1'b0),
        .mgmt_writedata         (16'h0),
        .floppy_wp              (2'b11),
        .fdd_turbo              (1'b0),
        .cfg_dipsw2             (8'h00),
        .cfg_a3fea              (8'h00),
        .cfg_a3fee              (8'h00),
        .cfg_a3ff2              (8'h00),
        .rtc_time               (48'h0),
        .fdd_present            (),
        .fdd_request            (),
        .fdd_media_req          (),
        .scsi_request           (),
        .dbg_scsi               (),
        .fdd_dma_req            (),
        .dbg_fdc                (),
        .dbg_fdc_cmd            (),
        .dbg_gdc_s              (),
        .fdd_dma_ack            (1'b0),
        .terminal_count         (1'b0),
        .pause_core             (),
        .pc98_key_stb           (1'b0),
        .pc98_key_byte          (8'h00),
        .mouse_dx               (16'sd0),
        .mouse_dy               (16'sd0),
        .mouse_ev               (1'b0),
        .mouse_btn              (2'b00),
        .opna_joy               (8'hFF)
    );

    // Sample the picture: the text pixel leaves a dot after the raster.
    logic [9:0] h1, v1;
    always @(posedge dot) begin
        h1 <= u_periph.pc98_h; v1 <= u_periph.pc98_v;
    end
    int mode = 0, bad = 0, seen = 0;     // 1: bars, 2: screen 0, 3: screen 1
    always @(negedge dot) if (mode != 0 && v1 < 400 && h1 < 16) begin : chk
        logic lit; logic [2:0] col;
        case (mode)
            1:       begin lit = ~v1[4];            col = 3'b111; end
            2:       begin lit = (h1[2:0] < 4);     col = 3'b010; end   // left, red
            default: begin lit = (h1[2:0] >= 4);    col = 3'b100; end   // right, green
        endcase
        seen++;
        if ({vid_txt, vid_g[5], vid_r[5], vid_b[5]} !== (lit ? {1'b1, col} : 4'b0000)) begin
            bad++;
            if (bad <= 6) $display("  mode %0d x=%0d y=%0d: txt %b g%b r%b b%b", mode, h1, v1, vid_txt, vid_g[5], vid_r[5], vid_b[5]);
        end
    end
    task automatic frame(input int m, input string what);
        // from here to the end of the next whole picture
        @(posedge dot iff (u_periph.pc98_v == 439)); mode = m; bad = 0; seen = 0;
        @(posedge dot iff (u_periph.pc98_v == 405)); mode = 0;
        if (bad != 0 || seen != 6400) begin errors++; $display("FAIL %s: %0d of %0d pixels", what, bad, seen); end
        else $display("ok   %s", what);
    endtask

    initial begin
        repeat (20) @(posedge clock); reset = 1'b0; repeat (20) @(posedge clock);
        iow(8'h68, 8'h01);                               // attribute bit 4 = block graphics
        iow(8'h68, 8'h0F);                               // display on
        iow(8'h62, 8'h47); iow(8'h60, 8'h50);            // PITCH 80
        iow(8'h62, 8'h4B); iow(8'h60, 8'h0F); iow(8'h60, 8'h00); iow(8'h60, 8'h7B);
        scroll(12'd0);
        iow(8'h62, 8'h0D);                               // START
        for (int r = 0; r < 25; r++)
            for (int c = 0; c < 2; c++) cell_w(r*80 + c, r[0] ? 8'h00 : 8'hFF, 8'hF1);
        repeat (2) @(posedge vid_vs);
        frame(1, "A: every row starts on its own first line");

        for (int r = 0; r < 25; r++)
            for (int c = 0; c < 2; c++) begin
                cell_w(r*80 + c,        8'h0F, 8'h51);   // left halves, red
                cell_w(2000 + r*80 + c, 8'hF0, 8'h91);   // right halves, green
            end
        repeat (2) @(posedge vid_vs);
        frame(2, "B: the first screen");
        for (int k = 0; k < 2; k++) begin
            @(posedge vid_vs); scroll(k[0] ? 12'd0 : 12'd2000);
            frame(k[0] ? 2 : 3, "B: the start moved in VSYNC, the next picture has it");
        end
        if (errors == 0) $display("PASS tb_pc98_textframe");
        else             $display("FAIL tb_pc98_textframe: %0d", errors);
        $finish;
    end
    initial begin #400_000_000; $display("FAIL: timeout"); $finish; end
endmodule
`default_nettype wire
