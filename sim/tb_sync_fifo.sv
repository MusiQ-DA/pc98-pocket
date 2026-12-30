// SPDX-License-Identifier: GPL-3.0-or-later
// tb_sync_fifo -- the audio crossing (sync_fifo.sv) keeps every word of a
// back-to-back pair: the mixer writes {new L, old R}, {new L, new R} on
// adjacent clocks, and losing the second leaves the right channel stale.
`timescale 1ns/1ps
`default_nettype none
module tb_sync_fifo;
    logic cw = 0, cr = 0;
    always #11.64 cw = ~cw;                 // 42.95 MHz
    always #40.69 cr = ~cr;                 // 12.288 MHz
    logic we = 0; logic [31:0] d = 0;
    wire [31:0] q; wire qv;
    sync_fifo #(.WIDTH(32)) dut (.clk_write(cw), .clk_read(cr), .write_en(we), .data(d), .data_s(q), .write_en_s(qv));
    int errors = 0, got = 0; logic [31:0] exp [$];
    always @(posedge cr) if (qv) begin
        got++;
        if (exp.size() == 0 || q !== exp[0]) begin errors++; $display("FAIL word %0d: %h", got, q); end
        if (exp.size() != 0) void'(exp.pop_front());
    end
    initial begin
        repeat (10) @(posedge cr);
        for (int i = 0; i < 200; i++) begin
            for (int k = 0; k < 1 + i % 3; k++) begin
                @(posedge cw); we <= 1; d <= {16'(i), 16'(k)}; exp.push_back({16'(i), 16'(k)});
            end
            @(posedge cw); we <= 0;
            repeat (60 + i % 7) @(posedge cw);
        end
        repeat (40) @(posedge cr);
        if (exp.size() != 0) begin errors++; $display("FAIL %0d words lost", exp.size()); end
        if (errors == 0) $display("PASS tb_sync_fifo (%0d words)", got);
        else             $display("FAIL tb_sync_fifo: %0d", errors);
        $finish;
    end
endmodule
`default_nettype wire
