// SPDX-License-Identifier: GPL-3.0-or-later
//
// core_bridge_cmd's 00B8 (OS Notify: Display Mode): a grayscale LCD mode is
// known by its ID or by bit 0, and answered 444D; the others clear it.
//
`timescale 1ns/1ps
`default_nettype none

module tb_display_mode;
    logic clk = 0;
    always #6.734 clk = ~clk;

    logic [31:0] addr = 0, wdata = 0;
    logic        wr = 0;
    wire         gray;
    int          errors = 0;

    /* verilator lint_off PINMISSING */
    core_bridge_cmd dut (
        .clk (clk), .bridge_endian_little (1'b0),
        .bridge_addr (addr), .bridge_rd (1'b0), .bridge_wr (wr), .bridge_wr_data (wdata),
        .osnotify_grayscale (gray)
    );
    /* verilator lint_on PINMISSING */

    task automatic put(input [31:0] a, input [31:0] d);
        @(negedge clk); addr = a; wdata = d; wr = 1;
        @(negedge clk); wr = 0;
    endtask

    task automatic mode(input [7:0] id, input bit only, input bit want);
        put(32'hF8000020, {16'd0, id, 7'd0, only});
        put(32'hF8000000, 32'h434D00B8);
        repeat (20) @(negedge clk);
        $display("mode %02x bit0 %0d -> gray %0d, answer %04x", id, only, gray, dut.host_40[15:0]);
        if (gray !== want || dut.host_40[15:0] !== (want ? 16'h444D : 16'h0)) errors++;
    endtask

    initial begin
        repeat (10) @(negedge clk);
        mode(8'h20, 0, 1);
        mode(8'h10, 0, 0);
        mode(8'h20, 1, 1);
        mode(8'h30, 0, 0);
        mode(8'h23, 1, 1);
        mode(8'h40, 0, 0);
        mode(8'h00, 0, 0);
        $display("RESULT: %s", errors == 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule

// The data table is not part of this check.
module mf_datatable (
    input  wire [9:0]  address_a, address_b,
    input  wire        clock_a, clock_b,
    input  wire [31:0] data_a, data_b,
    input  wire        wren_a, wren_b,
    output wire [31:0] q_a, q_b
);
    assign q_a = 32'd0;
    assign q_b = 32'd0;
endmodule

`default_nettype wire
