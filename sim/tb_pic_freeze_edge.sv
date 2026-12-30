//
// tb_pic_freeze_edge -- a one-clock interrupt request, or an external IRR
// clear, that lands inside an acknowledge must not be lost.
//
// The CRT's vsync request, the bus mouse's tick and the FDC's motor pulses are
// one clock wide; the request register is frozen for the whole INTA pair.
//
// SPDX-License-Identifier: GPL-3.0-or-later
//
`default_nettype none
`timescale 1ns/1ps
module tb_pic_freeze_edge;
    logic clock = 0, reset = 1, freeze = 0;
    always #5 clock = ~clock;
    logic [7:0] ext_clr = 0, clr = 0, pin = 0;
    // through flops, as the design's own sources are (and so that Verilator
    // 5.020 settles the detector's wires before the clock)
    logic [7:0] pin_q = 0, clr_q = 0, ext_q = 0; logic frz_q = 0;
    always_ff @(posedge clock) begin pin_q <= pin; clr_q <= clr; ext_q <= ext_clr; frz_q <= freeze; end
    wire  [7:0] irr;
    int errors = 0;
    i8259_Interrupt_Request dut (
        .clock(clock), .reset(reset), .level_or_edge_toriggered_config(1'b0),
        .freeze(frz_q), .external_irr_clear(ext_q), .clear_interrupt_request(clr_q),
        .interrupt_request_pin(pin_q), .interrupt_request_register(irr));
    task automatic pulse_pin(input int b);
        @(posedge clock) pin[b] <= 1; @(posedge clock) pin[b] <= 0;
    endtask
    task automatic want(input string w, input logic [7:0] e);
        repeat (4) @(posedge clock);
        if (irr !== e) begin errors++; $display("FAIL %s: IRR %02x, want %02x", w, irr, e); end
        else $display("ok   %s", w);
    endtask
    initial begin
        repeat (4) @(posedge clock); reset <= 0; repeat (4) @(posedge clock);
        pulse_pin(2);                                   want("a pulse latches", 8'h04);
        // an acknowledge of IRQ2 clears it at its first pulse; IRQ5 and a new
        // IRQ2 pulse arrive while the register is held
        @(posedge clock) begin freeze <= 1; clr <= 8'h04; end
        @(posedge clock) clr <= 0;                       want("acknowledged", 8'h00);
        pulse_pin(5); pulse_pin(2); repeat (3) @(posedge clock);
        want("held through the freeze", 8'h00);
        @(posedge clock) freeze <= 0; @(posedge clock);  want("both delivered after it", 8'h24);
        repeat (6) @(posedge clock);                    want("once, not again", 8'h24);
        @(posedge clock) freeze <= 1;
        @(posedge clock) ext_clr <= 8'h04; @(posedge clock) ext_clr <= 0;
        want("a cancel is held too", 8'h24);
        @(posedge clock) freeze <= 0; @(posedge clock);  want("and applied", 8'h20);
        if (errors == 0) $display("PASS tb_pic_freeze_edge");
        else             $display("FAIL tb_pic_freeze_edge: %0d", errors);
        $finish;
    end
endmodule
`default_nettype wire
