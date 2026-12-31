// SPDX-License-Identifier: GPL-3.0-or-later
//
// A colour as a 98NOTE's LCD shows it: a colour panel, or a monochrome one in
// eight shades.
//
// Colour: black is the panel's dark grey, white falls short of full light, and
// about a quarter of each channel is the brightness of the whole dot, which
// washes the colours out the way those panels did.
//
// Monochrome: weights 4:2:1 for G, R and B put the eight digital colours on the
// eight shades in their own order, as np21w's LCD palette does (vram/palettes.c
// pal_maketext_lcd). Colours between them round to the nearest shade, so a
// gradient stays a gradient. How the real panel's logic maps those is not known;
// np21w's table for them does not keep the order. In its normal setting black
// is the light, unlit panel and white the darkest shade.
//
// The end colours of both are estimates: no measurement of a lit panel was found.
//

`default_nettype none

module pc98_lcd_screen (
    input      [3:0]  r,
    input      [3:0]  g,
    input      [3:0]  b,
    input      [1:0]  screen,   // 1 colour, 2 monochrome, else monochrome in pure grey
    output     [23:0] rgb
);

    wire [6:0] sum = {1'b0, g, 2'b00} + {2'b00, r, 1'b0} + {3'b000, b};   // 0-105

    reg [2:0] shade;    // round(sum / 15)
    always @* begin
        if      (sum < 7'd8)  shade = 3'd0;
        else if (sum < 7'd23) shade = 3'd1;
        else if (sum < 7'd38) shade = 3'd2;
        else if (sum < 7'd53) shade = 3'd3;
        else if (sum < 7'd68) shade = 3'd4;
        else if (sum < 7'd83) shade = 3'd5;
        else if (sum < 7'd98) shade = 3'd6;
        else                  shade = 3'd7;
    end

    // One channel between its value for black and its value for white.
    function automatic [7:0] mix(input integer black, input integer white,
                                 input integer k, input integer n);
        mix = 8'((black * (n - k) + white * k + n / 2) / n);
    endfunction

    // Constants only: a small table for each output bit.
    wire [23:0] mono_q [0:15];
    wire [23:0] own_q  [0:15];
    genvar i;
    generate
        for (i = 0; i < 16; i = i + 1) begin : g_table
            localparam [23:0] MONO = (i < 8)
                ? {mix(216, 40, i % 8, 7), mix(216, 40, i % 8, 7), mix(216, 40, i % 8, 7)}
                : {mix(214, 36, i % 8, 7), mix(220, 42, i % 8, 7), mix(210, 54, i % 8, 7)};
            // what the channel itself adds; the brightness adds up to 52 more
            localparam [23:0] OWN = {mix(28, 174, i, 15), mix(30, 178, i, 15), mix(38, 172, i, 15)};
            assign mono_q[i] = MONO;
            assign own_q[i]  = OWN;
        end
    endgenerate

    wire [7:0]  light = {2'b00, sum[6:1]};
    wire [23:0] colour = {own_q[r][23:16] + light, own_q[g][15:8] + light, own_q[b][7:0] + light};

    assign rgb = (screen == 2'd1) ? colour : mono_q[{screen == 2'd2, shade}];

endmodule

`default_nettype wire
