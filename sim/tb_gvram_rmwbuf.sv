//
// tb_gvram_rmwbuf -- pc98_gvram_seq's two-line RMW buffer against a flat model.
//
// The sequencer as the Chipset builds it (RMWBUF, posted writes, prefetch) over
// one interleaved backing store reached by both of its ports: port A (byte and
// word legs, random latency) and port G (16-word fills, write-backs and tile
// bursts with byte lanes, random latency). A random guest mixes GRCG RMW and TDW
// writes through all four plane windows, plain accesses, reads, mask, tile and
// page changes and idle spells, while a second process runs firmware service
// reads and writes. Every read is checked against the model as it happens, and
// the whole store at the end.
//
// The accesses cluster on a few lines and favour 00/FF operands: that is where
// a dirty line meets its write-back, its prefetched neighbour, the other
// window's view of it, or a service op.
//
// Build + run (from the repo root):
//   $ verilator --binary --timing -Wno-fatal --top-module tb_gvram_rmwbuf \
//     -Isim -Ifpga/core sim/tb_gvram_rmwbuf.sv fpga/core/pc98_gvram_seq.sv \
//     fpga/core/pc98_egc.sv -o rb --Mdir /tmp/obj_rb && /tmp/obj_rb/rb
//
// SPDX-License-Identifier: GPL-3.0-or-later
//
`default_nettype none
`timescale 1ns/1ps

module tb_gvram_rmwbuf #(parameter int OPS = 100000);
    logic clk = 0, reset = 1;
    always #5 clk = ~clk;

    logic        cpu_rd = 0, cpu_wr = 0, cpu_word = 0;
    logic [19:0] cpu_addr = 0;
    logic [7:0]  cpu_wd = 0, cpu_wdh = 0;
    wire  [7:0]  cpu_q, cpu_qh;
    wire         cpu_ready;
    logic        g_on = 0, g_rmw = 0, analog = 1, page = 0, disp = 1;
    logic [3:0]  g_mask = 0;
    logic [7:0]  g_tile [0:3];
    wire  [19:0] ma; wire [7:0] mwd, mwdh; wire mword, mrd, mwr, mpg;
    logic [7:0]  mq = 0, mqh = 0;
    logic        mdone = 0;
    wire         greq, gwe; wire [23:0] gaddr; wire [3:0] glen; wire [15:0] gwd; wire [1:0] gmask;
    logic        gack = 0, gdone = 0, grv = 0; logic [15:0] grd = 0; logic [4:0] gwcnt = 0;
    logic        sreq = 0, swe = 0, sraw = 0; logic [19:0] saddr = 0; logic [7:0] swd = 0;
    wire         sdone; wire [7:0] sq;
    logic        a_quiet;
    logic        mready;

    pc98_gvram_seq #(.EGC(1'b0), .RMWBUF(1'b1), .PWPOST(1'b1), .WBACK(1'b1), .RB_PF(1'b1)) dut (
        .clk(clk), .reset(reset), .rmwbuf_off(1'b0), .dx_seq(2'b00), .disp_page(disp),
        .cpu_gvram(cpu_rd | cpu_wr), .cpu_rd(cpu_rd), .cpu_wr(cpu_wr), .cpu_word(cpu_word), .cpu_pf_len(5'd0),
        .cpu_addr(cpu_addr), .cpu_wdata(cpu_wd), .cpu_wdata_hi(cpu_wdh),
        .cpu_rdata(cpu_q), .cpu_rdata_hi(cpu_qh), .cpu_ready(cpu_ready), .cpu_wr_taken(), .cpu_rd_own(),
        .grcg_active(g_on), .grcg_rmw(g_rmw), .grcg_mask(g_mask), .grcg_tile(g_tile), .analog_mode(analog),
        .mem_addr(ma), .mem_wdata(mwd), .mem_wdata_hi(mwdh), .mem_word(mword), .mem_pf_len(),
        .mem_rd(mrd), .mem_wr(mwr), .mem_rdata(mq), .mem_rdata_hi(mqh), .mem_done(mdone), .mem_own(1'b1),
        .mem_ready(mready), .mem_wr_taken(mready & mwr),
        .pf_beat_v(1'b0), .pf_beat_dat(8'h00), .pf_beat_seq(),
        .gvwb_req(greq), .gvwb_we(gwe), .gvwb_rvalid(grv), .gvwb_rdata(grd), .gv_a_quiet(a_quiet),
        .gvwb_addr(gaddr), .gvwb_len(glen), .gvwb_wdata(gwd), .gvwb_wmask(gmask),
        .gvwb_ack(gack), .gvwb_done(gdone), .gvwb_wcnt(gwcnt),
        .access_page(page), .mem_page1(mpg),
        .egc_active(1'b0), .egc_wr(1'b0), .egc_rg(4'd0), .egc_d(8'd0),
        .svc_req(sreq), .svc_we(swe), .svc_raw(sraw), .svc_addr(saddr), .svc_wdata(swd),
        .svc_done(sdone), .svc_rdata(sq), .dbg(), .gv_word_ok(), .dbg2()
    );

    // ---- the store and the model: [plane][page][offset] -------------------
    logic [7:0] st [0:3][0:65535];
    logic [7:0] md [0:3][0:65535];

    function automatic int plane(input logic [19:0] a);
        plane = (a[19:15] == 5'b11100) ? 3 : (a[19:15] == 5'b10101) ? 0 : a[15] ? 2 : 1;
    endfunction
    function automatic logic [19:0] win(input int p);
        win = (p == 0) ? 20'hA8000 : (p == 1) ? 20'hB0000 : (p == 2) ? 20'hB8000 : 20'hE0000;
    endfunction

    // page one has no guest address: the leg carries {plane, offset}
    function automatic int aplane(input logic pg1, input logic [19:0] a);
        aplane = pg1 ? int'(a[16:15]) : plane(a);
    endfunction

    // ---- port A ------------------------------------------------------------
    // One access per presented operand set; RAM.sv's shapes: done pulses, and
    // ready stays up until the command drops or its operands move.
    int   a_lat = 0;
    logic a_busy = 0, a_cov = 0;
    logic [38:0] a_op, a_opq;
    assign a_op   = {mrd, mwr, mpg, mword, ma, mwd, mwdh[6:0]};
    assign mready = a_cov & (a_op == a_opq);
    assign a_quiet = ~a_busy & ~mrd & ~mwr;
    always_ff @(posedge clk) begin
        mdone <= 0;
        if (!(mrd | mwr)) begin a_cov <= 0; a_busy <= 0; end
        else if (a_busy) begin
            if (a_lat != 0) a_lat <= a_lat - 1;
            else begin
                a_busy <= 0; a_cov <= 1; mdone <= 1;
                if (mwr) begin
                    st[aplane(mpg, ma)][{mpg, ma[14:0]}] <= mwd;
                    if (mword) st[aplane(mpg, ma)][{mpg, ma[14:1], 1'b1}] <= mwdh;
                end
                mq  <= st[aplane(mpg, ma)][{mpg, ma[14:0]}];
                mqh <= st[aplane(mpg, ma)][{mpg, ma[14:1], 1'b1}];
            end
        end else if (!a_cov || a_op != a_opq) begin
            a_busy <= 1; a_cov <= 0; a_opq <= a_op; a_lat <= $urandom_range(0, 6);
        end
    end

    // ---- port G ------------------------------------------------------------
    int   g_left = 0, g_wait = 0;
    logic g_run = 0, g_w = 0;
    logic [23:0] g_a = 0;
    // word address -> planes {hi,lo} = {par*2+1, par*2}, offset {page, a[15:1]}
    always_ff @(posedge clk) begin
        gack <= 0; gdone <= 0; grv <= 0;
        if (!g_run) begin
            if (greq && !gack) begin
                if (g_wait != 0) g_wait <= g_wait - 1;
                else begin
                    gack <= 1; g_run <= 1; g_w <= gwe; g_a <= gaddr; g_left <= int'(glen) + 1; gwcnt <= 0;
                    g_wait <= $urandom_range(0, 9);
                end
            end
        end else if (g_left != 0) begin
            if (g_w) begin
                if (gmask[0]) st[{g_a[0], 1'b0}][g_a[16:1]] <= gwd[7:0];
                if (gmask[1]) st[{g_a[0], 1'b1}][g_a[16:1]] <= gwd[15:8];
                gwcnt <= gwcnt + 1; g_a <= g_a + 1; g_left <= g_left - 1;
            end else if ($urandom_range(0, 1) == 0) begin
                grv <= 1;
                grd <= {st[{g_a[0], 1'b1}][g_a[16:1]], st[{g_a[0], 1'b0}][g_a[16:1]]};
                g_a <= g_a + 1; g_left <= g_left - 1;
            end
        end else begin
            gdone <= 1; g_run <= 0;
        end
    end

    // ---- the reference -----------------------------------------------------
    int errors = 0, nrd = 0, nsv = 0;
    task automatic m_write(input logic [19:0] a, input logic [7:0] v, input logic raw);
        automatic logic [15:0] o = {page, a[14:0]};
        if (g_on && !raw) begin
            for (int p = 0; p < 4; p++) if (!g_mask[p] && (p < 3 || analog))
                md[p][o] = g_rmw ? ((md[p][o] & ~v) | (g_tile[p] & v)) : g_tile[p];
        end else md[plane(a)][o] = v;
    endtask
    function automatic logic [7:0] m_read(input logic [19:0] a, input logic svc);
        automatic logic [15:0] o = {page, a[14:0]};
        automatic logic [7:0] x = 0;
        if (g_on && !g_rmw && !svc) begin
            for (int p = 0; p < 4; p++) if (!g_mask[p] && (p < 3 || analog)) x |= md[p][o] ^ g_tile[p];
            m_read = ~x;
        end else m_read = md[plane(a)][o];
    endfunction
    task automatic bad(input string what, input logic [19:0] a, input logic [7:0] got, exp);
        errors++;
        if (errors < 12) $display("FAIL %0t %s %05x page %0d: %02x, want %02x", $time, what, a, page, got, exp);
    endtask

    // the few lines everything happens on
    logic [14:0] base = 15'h0400;
    function automatic logic [19:0] pick(input logic word);
        automatic logic [14:0] o = base + 15'($urandom_range(0, 63));
        if (word) o[0] = 0;
        pick = win($urandom_range(0, analog ? 3 : 2)) | 20'(o);   // no plane E in digital mode
    endfunction
    function automatic logic [7:0] operand();
        case ($urandom_range(0, 4))
            0: operand = 8'h00;
            1, 2: operand = 8'hFF;
            default: operand = 8'($urandom);
        endcase
    endfunction

    task automatic access(input logic rd);
        automatic logic w = $urandom_range(0, 1);
        automatic logic [19:0] a = pick(w);
        automatic logic [7:0] el, eh, v = operand(), vh = operand();
        if ($urandom_range(0, 3) == 0) vh = v;
        @(posedge clk); #1;
        cpu_addr = a; cpu_word = w; cpu_wd = v; cpu_wdh = vh; cpu_rd = rd; cpu_wr = ~rd;
        el = m_read(a, 0); eh = m_read(a | 20'd1, 0);
        if (!rd) begin m_write(a, v, 0); if (w) m_write(a | 20'd1, vh, 0); end
        @(posedge clk);
        while (!cpu_ready) @(posedge clk);
        if (rd) begin
            // the pass-through's byte is registered: one clock behind ready,
            // as the chipset's ready synchroniser takes it
            repeat (2) @(posedge clk);
            nrd++;
            if (cpu_q !== el) bad("guest read", a, cpu_q, el);
            if (w && cpu_qh !== eh) bad("guest read hi", a, cpu_qh, eh);
        end
        // the strobe can outlive its ready
        if (!rd && $urandom_range(0, 2) == 0) repeat ($urandom_range(1, 6)) @(posedge clk);
        #1; cpu_rd = 0; cpu_wr = 0;
        repeat ($urandom_range(1, 3)) @(posedge clk);
    endtask

    task automatic svc(input logic we);
        automatic logic [19:0] a = pick(0);
        automatic logic raw = $urandom_range(0, 1);
        automatic logic [7:0] v = operand(), e;
        @(posedge clk); #1;
        saddr = a; swe = we; sraw = we & raw; swd = v; sreq = 1;
        e = m_read(a, 1);
        if (we) m_write(a, v, raw);
        while (!sdone) @(posedge clk);
        nsv++;
        if (!we && sq !== e) bad("service read", a, sq, e);
        #1; sreq = 0;
        while (sdone) @(posedge clk);
    endtask

    initial begin
        for (int p = 0; p < 4; p++) for (int i = 0; i < 65536; i++) begin
            st[p][i] = 8'($urandom); md[p][i] = st[p][i];
        end
        for (int p = 0; p < 4; p++) g_tile[p] = 8'($urandom);
        repeat (8) @(posedge clk); reset = 0; repeat (8) @(posedge clk);
        for (int n = 0; n < OPS && errors == 0; n++) begin
            case ($urandom_range(0, 99)) inside
                [0:5]: begin                     // the charger
                    #1 g_on = $urandom_range(0, 7) != 0; g_rmw = $urandom_range(0, 5) != 0;
                    g_mask = $urandom_range(0, 1) ? 4'h0 : 4'($urandom);
                end
                [6:9]:   #1 g_tile[$urandom_range(0, 3)] = 8'($urandom);
                [10:11]: #1 begin page = $urandom_range(0, 1); disp = $urandom_range(0, 3) == 0 ? page : ~page; end
                [12:12]: base = {$urandom_range(0, 1) ? 7'h7F : 7'($urandom), 8'h00} + 15'($urandom_range(0, 12) * 16);
                [13:16]: repeat ($urandom_range(0, 200)) @(posedge clk);
                [17:24]: access(1);
                // a service op while the posting strobe may still be up, or
                // right behind the write that dirtied its line
                [25:36]: svc($urandom_range(0, 1));
                [37:44]: begin
                    // raise the request inside a guest write's ready window
                    automatic logic [19:0] a = pick(0), b = pick(0);
                    automatic logic [7:0] v = operand(), e, sv = operand();
                    automatic logic we = $urandom_range(0, 1), raw = $urandom_range(0, 1);
                    @(posedge clk); #1;
                    cpu_addr = a; cpu_word = 0; cpu_wd = v; cpu_wr = 1;
                    m_write(a, v, 0);
                    @(posedge clk);
                    while (!cpu_ready) @(posedge clk);
                    #1; saddr = b; swe = we; sraw = we & raw; swd = sv; sreq = 1;
                    e = m_read(b, 1);
                    if (we) m_write(b, sv, raw);
                    repeat ($urandom_range(1, 12)) @(posedge clk);
                    #1; cpu_wr = 0;
                    while (!sdone) @(posedge clk);
                    nsv++;
                    if (!we && sq !== e) bad("service read under a strobe", b, sq, e);
                    #1; sreq = 0;
                    while (sdone) @(posedge clk);
                end
                // port 6Ah, maybe with a posted walk still going
                [45:46]: #1 analog = ~analog;
                default: access(0);
            endcase
        end
        #1 disp = ~disp;                        // a flip writes everything back
        repeat (2000) @(posedge clk);
        for (int p = 0; p < 4; p++) for (int i = 0; i < 65536; i++)
            if (st[p][i] !== md[p][i]) bad($sformatf("final plane %0d", p), 20'(i), st[p][i], md[p][i]);
        $display("%0d guest reads, %0d service ops", nrd, nsv);
        if (errors == 0) $display("PASS tb_gvram_rmwbuf"); else $display("FAIL tb_gvram_rmwbuf: %0d", errors);
        $finish;
    end

    // +trace: every access as the ports see it
    logic trc = $test$plusargs("trace") != 0;
    always_ff @(posedge clk) if (trc) begin
        if (cpu_ready & (cpu_rd | cpu_wr)) $display("%0t guest %s%s %05x %02x%02x pg%0d on%0d rmw%0d mask%b tiles %02x %02x %02x %02x", $time, cpu_rd ? "R" : "W", cpu_word ? "w" : "b", cpu_addr, cpu_wdh, cpu_wd, page, g_on, g_rmw, g_mask, g_tile[0], g_tile[1], g_tile[2], g_tile[3]);
        if (sreq & sdone) $display("%0t svc %s raw%0d %05x %02x -> %02x", $time, swe ? "W" : "R", sraw, saddr, swd, sq);
        if (mdone) $display("%0t   A %s%s %05x pg%0d %02x%02x", $time, a_opq[38] ? "R" : "W", mword ? "w" : "b", ma, mpg, mwdh, mwd);
        if (dut.b0_we | dut.b1_we) $display("%0t     bank we%b%b wa %02x %02x d %04x %04x st%0d gp%0d ws%0d fws%0d mru%0d v%x%x d%x%x", $time, dut.b1_we, dut.b0_we, dut.b1_wa, dut.b0_wa, dut.b1_wd, dut.b0_wd, dut.st, dut.gp, dut.ws, dut.fws, dut.mru, dut.rb_v[1], dut.rb_v[0], dut.rb_d[1], dut.rb_d[0]);
        if ($test$plusargs("st")) $display("%0t . st%0d c%b%b rdy%0d exp%0d sv%0d%0d%0d hold%0d pw%0d%0d m%b%b mr%0d", $time, dut.st, cpu_rd, cpu_wr, cpu_ready, dut.expand, sreq, dut.svc_hold, sdone, dut.fl_hold, dut.pw_hold, dut.pw_ack, mrd, mwr, mready);
        if (dut.cp_q) $display("%0t     copy w%0d <- %04x ph%0d", $time, dut.cp_w, dut.cp_w[1] ? dut.rbq1 : dut.rbq0, dut.fl_ph);
        if (g_run && g_w && g_left != 0) $display("%0t     beat %06x wcnt%0d %04x mask%b", $time, g_a, gwcnt, gwd, gmask);
        if (gack) $display("%0t   G %s %06x len %0d mask%b", $time, gwe ? "W" : "R", gaddr, glen, gmask);
    end

    // watchdog: no ready, no done
    int idle = 0;
    always_ff @(posedge clk) begin
        idle <= ((cpu_rd | cpu_wr) && !cpu_ready) || (sreq && !sdone) ? idle + 1 : 0;
        if (idle > 20000) begin
            $display("FAIL tb_gvram_rmwbuf: stuck at %0t (st %0d)", $time, dut.st); $finish;
        end
    end
endmodule
`default_nettype wire
