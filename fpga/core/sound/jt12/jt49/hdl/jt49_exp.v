/*  This file is part of JT49.

    JT49 is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    JT49 is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with JT49.  If not, see <http://www.gnu.org/licenses/>.
    
    Author: Jose Tejada Gomez. Twitter: @topapate
    Version: 1.0
    Date: 10-Nov-2018
    
    Based on sqmusic, by the same author
    
    */

// Compression vs dynamic range
// 0 -> 43.6dB
// 1 -> 29.1
// 2 -> 21.8
// 3 -> 13.4
// pc98-pocket local, after doublej472/MiSTer_PC9821: table 5 is the YM2608's own volume law,
// as measured on a PC-9821Xe10, in ten bits (full scale 1023). The other tables
// are upstream's, moved to the same scale.
/* verilator coverage_off */
module jt49_exp(
    input            clk,
    input      [2:0] comp,  // compression
    input      [4:0] din,
    output reg [9:0] dout 
);

reg [9:0] lut[0:191];

always @(posedge clk)
    dout <= lut[ {comp,din} ];

initial begin
    lut[0] = {8'd0, 2'b00};
    lut[1] = {8'd1, 2'b00};
    lut[2] = {8'd1, 2'b00};
    lut[3] = {8'd1, 2'b00};
    lut[4] = {8'd2, 2'b00};
    lut[5] = {8'd2, 2'b00};
    lut[6] = {8'd3, 2'b00};
    lut[7] = {8'd3, 2'b00};
    lut[8] = {8'd4, 2'b00};
    lut[9] = {8'd5, 2'b00};
    lut[10] = {8'd6, 2'b00};
    lut[11] = {8'd7, 2'b00};
    lut[12] = {8'd9, 2'b00};
    lut[13] = {8'd11, 2'b00};
    lut[14] = {8'd13, 2'b00};
    lut[15] = {8'd15, 2'b00};
    lut[16] = {8'd18, 2'b00};
    lut[17] = {8'd22, 2'b00};
    lut[18] = {8'd26, 2'b00};
    lut[19] = {8'd31, 2'b00};
    lut[20] = {8'd37, 2'b00};
    lut[21] = {8'd45, 2'b00};
    lut[22] = {8'd53, 2'b00};
    lut[23] = {8'd63, 2'b00};
    lut[24] = {8'd75, 2'b00};
    lut[25] = {8'd90, 2'b00};
    lut[26] = {8'd107, 2'b00};
    lut[27] = {8'd127, 2'b00};
    lut[28] = {8'd151, 2'b00};
    lut[29] = {8'd180, 2'b00};
    lut[30] = {8'd214, 2'b00};
    lut[31] = {8'd255, 2'b00};
    lut[32] = {8'd0, 2'b00};
    lut[33] = {8'd7, 2'b00};
    lut[34] = {8'd8, 2'b00};
    lut[35] = {8'd10, 2'b00};
    lut[36] = {8'd11, 2'b00};
    lut[37] = {8'd12, 2'b00};
    lut[38] = {8'd14, 2'b00};
    lut[39] = {8'd15, 2'b00};
    lut[40] = {8'd17, 2'b00};
    lut[41] = {8'd20, 2'b00};
    lut[42] = {8'd22, 2'b00};
    lut[43] = {8'd25, 2'b00};
    lut[44] = {8'd28, 2'b00};
    lut[45] = {8'd31, 2'b00};
    lut[46] = {8'd35, 2'b00};
    lut[47] = {8'd40, 2'b00};
    lut[48] = {8'd45, 2'b00};
    lut[49] = {8'd50, 2'b00};
    lut[50] = {8'd56, 2'b00};
    lut[51] = {8'd63, 2'b00};
    lut[52] = {8'd71, 2'b00};
    lut[53] = {8'd80, 2'b00};
    lut[54] = {8'd90, 2'b00};
    lut[55] = {8'd101, 2'b00};
    lut[56] = {8'd113, 2'b00};
    lut[57] = {8'd127, 2'b00};
    lut[58] = {8'd143, 2'b00};
    lut[59] = {8'd160, 2'b00};
    lut[60] = {8'd180, 2'b00};
    lut[61] = {8'd202, 2'b00};
    lut[62] = {8'd227, 2'b00};
    lut[63] = {8'd255, 2'b00};
    lut[64] = {8'd0, 2'b00};
    lut[65] = {8'd18, 2'b00};
    lut[66] = {8'd20, 2'b00};
    lut[67] = {8'd22, 2'b00};
    lut[68] = {8'd24, 2'b00};
    lut[69] = {8'd26, 2'b00};
    lut[70] = {8'd29, 2'b00};
    lut[71] = {8'd31, 2'b00};
    lut[72] = {8'd34, 2'b00};
    lut[73] = {8'd37, 2'b00};
    lut[74] = {8'd41, 2'b00};
    lut[75] = {8'd45, 2'b00};
    lut[76] = {8'd49, 2'b00};
    lut[77] = {8'd53, 2'b00};
    lut[78] = {8'd58, 2'b00};
    lut[79] = {8'd63, 2'b00};
    lut[80] = {8'd69, 2'b00};
    lut[81] = {8'd75, 2'b00};
    lut[82] = {8'd82, 2'b00};
    lut[83] = {8'd90, 2'b00};
    lut[84] = {8'd98, 2'b00};
    lut[85] = {8'd107, 2'b00};
    lut[86] = {8'd116, 2'b00};
    lut[87] = {8'd127, 2'b00};
    lut[88] = {8'd139, 2'b00};
    lut[89] = {8'd151, 2'b00};
    lut[90] = {8'd165, 2'b00};
    lut[91] = {8'd180, 2'b00};
    lut[92] = {8'd196, 2'b00};
    lut[93] = {8'd214, 2'b00};
    lut[94] = {8'd233, 2'b00};
    lut[95] = {8'd255, 2'b00};
    lut[96] = {8'd0, 2'b00};
    lut[97] = {8'd51, 2'b00};
    lut[98] = {8'd54, 2'b00};
    lut[99] = {8'd57, 2'b00};
    lut[100] = {8'd60, 2'b00};
    lut[101] = {8'd63, 2'b00};
    lut[102] = {8'd67, 2'b00};
    lut[103] = {8'd70, 2'b00};
    lut[104] = {8'd74, 2'b00};
    lut[105] = {8'd78, 2'b00};
    lut[106] = {8'd83, 2'b00};
    lut[107] = {8'd87, 2'b00};
    lut[108] = {8'd92, 2'b00};
    lut[109] = {8'd97, 2'b00};
    lut[110] = {8'd103, 2'b00};
    lut[111] = {8'd108, 2'b00};
    lut[112] = {8'd114, 2'b00};
    lut[113] = {8'd120, 2'b00};
    lut[114] = {8'd127, 2'b00};
    lut[115] = {8'd134, 2'b00};
    lut[116] = {8'd141, 2'b00};
    lut[117] = {8'd149, 2'b00};
    lut[118] = {8'd157, 2'b00};
    lut[119] = {8'd166, 2'b00};
    lut[120] = {8'd175, 2'b00};
    lut[121] = {8'd185, 2'b00};
    lut[122] = {8'd195, 2'b00};
    lut[123] = {8'd206, 2'b00};
    lut[124] = {8'd217, 2'b00};
    lut[125] = {8'd229, 2'b00};
    lut[126] = {8'd241, 2'b00};
    lut[127] = {8'd255, 2'b00};
    lut[128] = {8'd0, 2'b00};
    lut[129] = {8'd8, 2'b00};
    lut[130] = {8'd10, 2'b00};
    lut[131] = {8'd12, 2'b00};
    lut[132] = {8'd16, 2'b00};
    lut[133] = {8'd22, 2'b00};
    lut[134] = {8'd29, 2'b00};
    lut[135] = {8'd35, 2'b00};
    lut[136] = {8'd44, 2'b00};
    lut[137] = {8'd50, 2'b00};
    lut[138] = {8'd56, 2'b00};
    lut[139] = {8'd60, 2'b00};
    lut[140] = {8'd64, 2'b00};
    lut[141] = {8'd85, 2'b00};
    lut[142] = {8'd97, 2'b00};
    lut[143] = {8'd103, 2'b00};
    lut[144] = {8'd108, 2'b00};
    lut[145] = {8'd120, 2'b00};
    lut[146] = {8'd127, 2'b00};
    lut[147] = {8'd134, 2'b00};
    lut[148] = {8'd141, 2'b00};
    lut[149] = {8'd149, 2'b00};
    lut[150] = {8'd157, 2'b00};
    lut[151] = {8'd166, 2'b00};
    lut[152] = {8'd175, 2'b00};
    lut[153] = {8'd185, 2'b00};
    lut[154] = {8'd195, 2'b00};
    lut[155] = {8'd206, 2'b00};
    lut[156] = {8'd217, 2'b00};
    lut[157] = {8'd229, 2'b00};
    lut[158] = {8'd241, 2'b00};
    lut[159] = {8'd255, 2'b00};

    lut[160] = 10'd0;
    lut[161] = 10'd0;
    lut[162] = 10'd5;
    lut[163] = 10'd8;
    lut[164] = 10'd11;
    lut[165] = 10'd13;
    lut[166] = 10'd16;
    lut[167] = 10'd19;
    lut[168] = 10'd23;
    lut[169] = 10'd28;
    lut[170] = 10'd33;
    lut[171] = 10'd38;
    lut[172] = 10'd46;
    lut[173] = 10'd55;
    lut[174] = 10'd64;
    lut[175] = 10'd73;
    lut[176] = 10'd90;
    lut[177] = 10'd108;
    lut[178] = 10'd125;
    lut[179] = 10'd142;
    lut[180] = 10'd173;
    lut[181] = 10'd206;
    lut[182] = 10'd240;
    lut[183] = 10'd273;
    lut[184] = 10'd338;
    lut[185] = 10'd404;
    lut[186] = 10'd468;
    lut[187] = 10'd532;
    lut[188] = 10'd646;
    lut[189] = 10'd770;
    lut[190] = 10'd899;
    lut[191] = 10'd1023;
end
endmodule
