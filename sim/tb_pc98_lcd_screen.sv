// SPDX-License-Identifier: GPL-3.0-or-later
//
// pc98_lcd_screen: on a monochrome screen the eight digital colours are eight
// different shades in order, dark on light, and the untinted one is pure grey,
// which the Pocket's Grayscale LCD mode demands. On the colour one all 4096
// colours stay different, no channel wraps, and black is dark. On both, more of
// a channel never goes back.
//
`timescale 1ns/1ps
`default_nettype none

module tb_pc98_lcd_screen;
    logic [3:0]  r = 0, g = 0, b = 0;
    logic [1:0]  screen = 0;
    wire  [23:0] rgb;
    int errors = 0, prev, dir;
    logic [23:0] was;
    logic seen [logic [23:0]];

    pc98_lcd_screen dut (.r(r), .g(g), .b(b), .screen(screen), .rgb(rgb));

    function automatic int light(input [23:0] c);
        light = int'(c[23:16]) + int'(c[15:8]) + int'(c[7:0]);
    endfunction

    initial begin
        for (int s = 0; s < 4; s++) begin
            screen = 2'(s);
            dir = (s == 1) ? 1 : -1;
            for (int c = 0; c < 8; c++) begin           // GRB order
                r = c[1] ? 4'hF : 4'h0; g = c[2] ? 4'hF : 4'h0; b = c[0] ? 4'hF : 4'h0; #1;
                $display("screen %0d colour %0d -> %06x", s, c, rgb);
                if (s != 1 && c != 0 && light(rgb) >= prev) errors++;
                if ((s == 0 || s == 3) && (rgb[23:16] != rgb[15:8] || rgb[15:8] != rgb[7:0])) errors++;
                if (s == 1 && c == 0 && light(rgb) > 120) errors++;
                if (s == 1 && c == 7 && light(rgb) < 640) errors++;
                prev = light(rgb);
            end
            for (int i = 0; i < 4096; i++) begin
                {r, g, b} = 12'(i); #1;
                if (s == 1) begin
                    if (seen.exists(rgb)) errors++;
                    seen[rgb] = 1'b1;
                end
                for (int k = 0; k < 3; k++) begin
                    {r, g, b} = 12'(i); #1;
                    was = rgb;
                    if (k == 0 && r != 15) r++;
                    if (k == 1 && g != 15) g++;
                    if (k == 2 && b != 15) b++;
                    #1;
                    if (s == 1) begin
                        if (rgb[23:16] < was[23:16] || rgb[15:8] < was[15:8] || rgb[7:0] < was[7:0]) errors++;
                    end else if ((light(rgb) - light(was)) * dir < 0) errors++;
                end
            end
        end
        $display("RESULT: %s", errors == 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule

`default_nettype wire
