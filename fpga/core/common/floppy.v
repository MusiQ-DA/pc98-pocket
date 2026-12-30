/*
 * Copyright (c) 2014, Aleksander Osman
 * Copyright (c) 2020, Alexey Melnikov
 * All rights reserved.
 * 
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions are met:
 * 
 * * Redistributions of source code must retain the above copyright notice, this
 *   list of conditions and the following disclaimer.
 * 
 * * Redistributions in binary form must reproduce the above copyright notice,
 *   this list of conditions and the following disclaimer in the documentation
 *   and/or other materials provided with the distribution.
 * 
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 * DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
 * FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
 * DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
 * SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
 * CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
 * OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

module floppy
#(
	// A drive that can say NOT READY ends a command that needs media; a drive
	// that cannot, does not. On a PC/AT the FDC has no READY input at all --
	// pin 34 of the 34-way cable is DISK CHANGE, and READY is strapped true at
	// the drive -- so a read of an empty PC/AT drive is simply never answered
	// until the host gives up, which is what this file has always modelled:
	// cmd_read_write_hang_at_start accepts the command, sets CB, and stops.
	// A PC-98's 2HD/2DD drives DO drive READY, and np21w models a PC-98
	// exactly that way (io/fdc.c:176-182, FDC_DriveCheck -> fdcsend_error7).
	// Set this to 1 on such a machine and the no-media cases below end in a
	// result phase with a not-ready status instead of parking CB forever;
	// leave it 0 and every wire this adds folds to a constant 0 under a
	// condition that already loses, so the logic is unchanged.
	parameter NOT_READY_ENDS_COMMAND = 0
)
(
	input             clk,
	input             rst_n,

	//dma
	output            dma_req,
	input             dma_ack,
	input             dma_tc,
	input       [7:0] dma_readdata,
	output      [7:0] dma_writedata,

	//irq
	output reg        irq,
	// MSR bit 4 -- command in execution or result bytes still held. The
	// PC-98 glue gates the motor-ready interrupt on it: an interrupt that
	// lands mid-result lets the ISR it dispatches drain bytes the in-flight
	// one is still reading.
	output reg        busy,

	//io buf
	input       [2:0] io_address,
	input             io_read,
	output reg  [7:0] io_readdata,
	input             io_write,
	input       [7:0] io_writedata,

	output            fdd0_inserted,
	//management
	/*
	0x00.[0]:      media present
	0x01.[0]:      media writeprotect
	0x02.[7:0]:    media cylinders
	0x03.[7:0]:    media sectors per track
	0x04.[31:0]:   media total sector count
	0x05.[1:0]:    media heads
	0x06.[0]:      media sectors are 1024 bytes
	0x07:          W: end the waiting sector request with an error, data = ST1
	               R: the write FIFO's next byte, without popping it
	*/
	input       [3:0] mgmt_address,
	input             mgmt_fddn,
	input             mgmt_write,
	input      [15:0] mgmt_writedata,
	input             mgmt_read,
	output     [15:0] mgmt_readdata,
	
	input       [1:0] wp,

	input      [27:0] clock_rate,

	// FDD Turbo, from the OSD's settings file (via CHIPSET/PERIPHERALS, same
	// clock domain): relaxes the two pacing terms this engine owns -- the
	// SRT-derived step-train delay and the fixed per-sector wait -- and switches
	// off the rotation model (see "rotation" below), while the
	// command/status protocol, the request/FIFO handshake and the interrupt
	// behaviour are untouched. Low is the authentic pace.
	input             turbo,

	// The PC-98 control port's bit 6 (0x94 / 0xCC, whichever chgreg makes
	// live -- np21w's fdc.ctrlreg & 0x40): the drive adapter forces READY.
	// The BIOS sets it (0x48) around its RECALIBRATE equipment sweep; a
	// RECALIBRATE of an equipped drive with no disk then ends with SE alone
	// (np21w io/fdc.c FDC_Recalibrate). SENSE DRIVE STATUS does not use it
	// here (see the ST3 reply).
	input             force_ready,

	output      [1:0] request,

	// Debug witnesses. A write to the FIFO is only a command byte if the
	// chip is idle and not mid-result; one that arrives while busy is
	// silently DROPPED, and a dropped opcode turns the parameter behind it
	// into the next opcode -- 07 01 becomes a RECALIBRATE that never
	// happened followed by a SPECIFY that eats whatever comes next. These
	// count both, so the panel can tell "the byte reached the chip" from
	// "the chip took it as a command".
	output reg  [7:0] dbg_cmd_accepts,
	output reg  [7:0] dbg_cmd_drops,
	output      [3:0] dbg_reply_left,
	// {state[3:0], fifo_count[10:0]} -- which wait the transfer died in and
	// how much of the sector is still buffered. The PC-98 boot stalls are
	// visible only from the POST panel, so the state comes out raw.
	output     [14:0] dbg_xfer,
	// The live command register, {op,unit,C,H,R,N,EOT,GPL} -- while the
	// engine is parked in a wait or sitting in a result phase this still
	// names the transaction that got it there, so no latch is needed.
	output     [63:0] dbg_command,
	// {drive[1:0], sd_sector[14:0]}: the LBA the in-flight (or last) SD
	// request named, and which unit's image it went to.
	output     [16:0] dbg_sector_info,
	// The execution-phase view the freeze hunt needs: the run#976 shape
	// (DRQ2/3 pending, 71071 in SI) is decided between this engine's
	// handshake and the 71071's mask -- packed here, frozen with the
	// wedge tap at core_top (probe slot 0xA9):
	//   [29:26] state[3:0]      [25:15] fifo_count[10:0]
	//   [14] execute_ndma       [13] ndma_irq     [12] &ndma_irq_to (TO seen)
	//   [11] dma_irq_enable (0x94 DMAE)  [10] dma_has_terminated (TC seen)
	//   [9] cmd_read_in_progress  [8] cmd_write_in_progress
	//   [7] cmd_format_in_progress
	//   [6] dma_req   [5] irq   [4] busy  [3] in_seek_mode
	//   [2] datareg_ready  [1] transfer_to_cpu  [0] dma_ack (pin)
	output     [29:0] dbg2
);

reg [27:0] clk_rate;
always @(posedge clk) clk_rate <= clock_rate;

assign dbg_reply_left = reply_left;
always @(posedge clk) begin
	if(~rst_n) begin
		dbg_cmd_accepts <= 8'd0;
		dbg_cmd_drops   <= 8'd0;
	end else begin
		if(command_first && dbg_cmd_accepts != 8'hFF)
			dbg_cmd_accepts <= dbg_cmd_accepts + 8'd1;
		if(io_write && io_address == 3'h5 && ~command_first && ~command_next
		   && ~execute_ndma && dbg_cmd_drops != 8'hFF)
			dbg_cmd_drops <= dbg_cmd_drops + 8'd1;
	end
end

//------------------------------------------------------------------------------ media management

assign mgmt_readdata = (!mgmt_address) ? {selected_drive[0], sd_sector[14:0]} : (&mgmt_address || mgmt_address == 4'd7) ? fifo_readdata : 16'd1;
assign request = (state == S_SD_READ_WAIT_FOR_DATA || state == S_SD_WRITE_WAIT_FOR_EMPTY_FIFO || state == S_SD_FORMAT_WAIT_FOR_FILL) ?
					{cmd_write_normal_in_progress | cmd_format_in_progress, cmd_read_normal_in_progress} : 2'b00;

reg media_present[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd0) media_present[mgmt_fddn] <= mgmt_writedata[0];

assign fdd0_inserted = media_present[0];

reg [1:0] wp_sys;
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd1) wp_sys[mgmt_fddn] <= mgmt_writedata[0];
wire [1:0] media_writeprotected = wp_sys | wp;

(* ramstyle = "logic" *) reg [7:0] media_cylinders[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd2) media_cylinders[mgmt_fddn] <= mgmt_writedata[7:0];

(* ramstyle = "logic" *) reg [7:0] media_sectors_per_track[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd3) media_sectors_per_track[mgmt_fddn] <= mgmt_writedata[7:0];

(* ramstyle = "logic" *) reg [15:0] media_sector_count[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd4 && ~mgmt_fddn) media_sector_count[0] <= mgmt_writedata;
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd4 &&  mgmt_fddn) media_sector_count[1] <= mgmt_writedata;

(* ramstyle = "logic" *) reg [1:0] media_heads[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd5) media_heads[mgmt_fddn] <= mgmt_writedata[1:0];

// A PC-98's 2HD disks carry 1024-byte sectors (N=3); everything this file
// served before -- the PC/AT formats and a PC-98's 2DD -- is 512 bytes (N=2).
// The host declares which it mounted, per drive, and everything downstream
// (how full the FIFO must get before a sector is whole, and the N a READ ID
// reports) keys off the MEDIA, because that is what the silicon would key
// off: the controller does not get to choose the sector size, the disk does.
(* ramstyle = "logic" *) reg media_is_1024[2];
always @(posedge clk) if(mgmt_write && mgmt_address == 4'd6) media_is_1024[mgmt_fddn] <= mgmt_writedata[0];

// The disk server could not serve the sector it was asked for -- the image has no
// such sector, or the card failed -- and names the ST1 bits to end the command
// with. Without it a failed read parked here until the guest reset the chip and
// a failed write looked saved.
wire serve_error = mgmt_write && mgmt_address == 4'd7 && |request;

wire fifo_read  = mgmt_read  && &mgmt_address;
wire fifo_write = mgmt_write && &mgmt_address;

//------------------------------------------------------------------------------ io read

wire ndma_read  = io_read  && io_address == 3'd5 && execute_ndma && cmd_read_normal_in_progress;
wire ndma_write = io_write && io_address == 3'd5 && execute_ndma && (cmd_write_normal_in_progress || cmd_format_in_progress);

wire [7:0] io_readdata_prepare =
    (io_address == 3'd2) ? { 2'b0, motor_enable[1], motor_enable[0], dma_irq_enable, enable, selected_drive } : //digital output register
    (io_address == 3'd4) ? { datareg_ready, transfer_to_cpu, execute_ndma, busy, in_seek_mode } :  //main status reg
    (ndma_read)          ? fifo_q :
    (io_address == 3'd5) ? reply[7:0] :
    (io_address == 3'd7) ? { change[selected_drive[0]], 7'h7F } :
                           8'd0;

always @(posedge clk) io_readdata <= io_readdata_prepare;

//------------------------------------------------------------------------------

wire sw_reset = 
	(io_write && io_address == 3'h2 && io_writedata[2] == 1'b0 && enable) ||
	(io_write && io_address == 3'h4 && io_writedata[7]);

reg selected_drive_r;
always @(posedge clk) selected_drive_r <= rst_n & selected_drive[0];

wire [1:0] selected_drive = {1'b0,
(
	(io_write && io_address == 3'h2) ? io_writedata[0]  :
	(cmd_recalibrate_start)          ? io_writedata[0]  :
	(cmd_seek_start)                 ? command[0]       :
	(cmd_read_id_start)              ? io_writedata[0]  :
	(cmd_format_track_start)         ? command[24]      :
	(cmd_read_write_start)           ? command[48]      :
	                                   selected_drive_r
)};

reg motor_enable[2];
reg old_motor_enable[2];
always @(posedge clk) begin
	if(~rst_n)                              motor_enable[0] <= 1'b0;
	else if(io_write && io_address == 3'h2) motor_enable[0] <= io_writedata[4];
	                                        old_motor_enable[0] <= motor_enable[0];
end

always @(posedge clk) begin
	if(~rst_n)                              motor_enable[1] <= 1'b0;
	else if(io_write && io_address == 3'h2) motor_enable[1] <= io_writedata[5];
	                                        old_motor_enable[1] <= motor_enable[1];
end

reg dma_irq_enable;
always @(posedge clk) begin
	if(~rst_n)                              dma_irq_enable <= 1'b1;
	else if(io_write && io_address == 3'h2) dma_irq_enable <= io_writedata[3];
end

reg enable;
always @(posedge clk) begin
	if(~rst_n)                              enable <= 1'b1;
	else if(io_write && io_address == 3'h2) enable <= io_writedata[2];
end

reg [1:0] data_rate;
always @(posedge clk) begin
	if(~rst_n)                              data_rate <= 2'b10;
	else if(io_write && io_address == 3'h4) data_rate <= io_writedata[1:0];
	else if(io_write && io_address == 3'h7) data_rate <= io_writedata[1:0];
end

reg datareg_ready;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                                       datareg_ready <= 1'b1;

	else if(cmd_read_write_ok_at_start)                                         datareg_ready <= 1'b0;
	else if(cmd_read_id_ok_at_start)                                            datareg_ready <= 1'b0;
	else if(cmd_format_ok_at_start)                                             datareg_ready <= 1'b0;
	else if(err_delay_start)                                                    datareg_ready <= 1'b0;

	else if(execute_ndma && state == S_WAIT_FOR_EMPTY_READ_FIFO && ndma_read)   datareg_ready <= 1'b0;
	else if(execute_ndma && state == S_WAIT_FOR_EMPTY_READ_FIFO && ~fifo_empty && rot_data_ok) datareg_ready <= 1'b1;

	else if(execute_ndma && state == S_WAIT_FOR_FULL_WRITE_FIFO && ndma_write)  datareg_ready <= 1'b0;
	else if(execute_ndma && state == S_WAIT_FOR_FULL_WRITE_FIFO)                datareg_ready <= ~fifo_full;

	else if(execute_ndma && state == S_WAIT_FOR_FORMAT_INPUT && ndma_write)     datareg_ready <= 1'b0;
	else if(execute_ndma && state == S_WAIT_FOR_FORMAT_INPUT)                   datareg_ready <= format_data_count < 3'd4;

	else if(enter_result_phase)                                                 datareg_ready <= 1'b1;
end

reg execute_ndma;
// sw_reset must clear this too: the DOR reset aborts the command (np21w
// fdc.c fdcstatusreset -- status back to RQM, event NEUTRAL), so a
// non-DMA execution in flight when the BIOS (or run#977's wild code)
// pulsed it must not leave execute_ndma parked at 1 with the engine
// idle -- the run#977 freeze read exactly that residue (0xA9:
// execute_ndma=1, state=IDLE, fifo=0) and it masked the real picture.
always @(posedge clk) begin
	if(~rst_n | sw_reset)                       execute_ndma <= 1'b0;
	else if(cmd_read_write_ok_at_start && ndma) execute_ndma <= 1'b1;
	else if(cmd_format_ok_at_start && ndma)     execute_ndma <= 1'b1;
	else if(enter_result_phase)                 execute_ndma <= 1'b0;
end

reg [2:0] ndma_irq_to;
always @(posedge clk) begin
	if(ndma_read | ndma_write | ~execute_ndma) ndma_irq_to <= 0;
	else if(~&ndma_irq_to)                     ndma_irq_to <= ndma_irq_to + 1'd1;
end

reg ndma_irq;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                                                 ndma_irq <= 1'b0;

	else if(~execute_ndma)                                                                ndma_irq <= 1'b0;

	else if(state == S_WAIT_FOR_EMPTY_READ_FIFO && ndma_read)                             ndma_irq <= 1'b0;
	else if(state == S_WAIT_FOR_EMPTY_READ_FIFO && ~fifo_empty && rot_data_ok && &ndma_irq_to) ndma_irq <= 1'b1;

	else if(state == S_WAIT_FOR_FULL_WRITE_FIFO && ndma_write)                            ndma_irq <= 1'b0;
	else if(state == S_WAIT_FOR_FULL_WRITE_FIFO && ~fifo_full && &ndma_irq_to)            ndma_irq <= 1'b1;

	else if(state == S_WAIT_FOR_FORMAT_INPUT && ndma_write)                               ndma_irq <= 1'b0;
	else if(state == S_WAIT_FOR_FORMAT_INPUT && format_data_count < 3'd4 && &ndma_irq_to) ndma_irq <= 1'b1;
end

reg transfer_to_cpu;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                        transfer_to_cpu <= 1'b0;
	else if(command_first && ~enter_result_phase)                transfer_to_cpu <= 1'b0;
	else if(execute_ndma && state == S_WAIT_FOR_EMPTY_READ_FIFO) transfer_to_cpu <= 1'b1;
	else if(enter_result_phase)                                  transfer_to_cpu <= 1'b1;
	else if(io_read && io_address == 3'd5 && reply_left == 4'd1) transfer_to_cpu <= 1'b0;
end

always @(posedge clk) begin
	if(~rst_n | sw_reset)                                        busy <= 1'b0;
	else if(command_first)                                       busy <= 1'b1;
	else if(cmd_recalibrate_start)                               busy <= 1'b0;
	else if(cmd_seek_start)                                      busy <= 1'b0;
	else if(cmd_specify_start)                                   busy <= 1'b0;
	else if(enter_result_phase)                                  busy <= 1'b1;
	else if(io_read && io_address == 3'd5 && reply_left == 4'd1) busy <= 1'b0;
end

reg change[2];
always @(posedge clk) begin
	if(~rst_n)                                                          change[0] <= 1'b1;
	else if(~media_present[0])                                          change[0] <= 1'b1;
	else if(reset_changeline && ~selected_drive[0] && media_present[0]) change[0] <= 1'b0;
end

always @(posedge clk) begin
	if(~rst_n)                                                          change[1] <= 1'b1;
	else if(~media_present[1])                                          change[1] <= 1'b1;
	else if(reset_changeline &&  selected_drive[0] && media_present[1]) change[1] <= 1'b0;
end

// ---- seeks, one per DRIVE -------------------------------------------------
//
// The 765 seeks on all four units AT ONCE -- that is what the MSR's drive
// -busy bits are for -- and raises one interrupt per completion, each
// collected by its own SENSE INTERRUPT STATUS. The PC-98 BIOS relies on it
// completely: its drive probe is
//
//     03 BF 32   SPECIFY
//     07 00      RECALIBRATE unit 0
//     07 01      RECALIBRATE unit 1
//     07 02      RECALIBRATE unit 2
//     07 03      RECALIBRATE unit 3
//     08 08 ...  a SENSE INTERRUPT STATUS per completion
//
// read straight off the panel's FIFO ring. One seek engine answered that
// with ONE interrupt: each RECALIBRATE overwrote the last one's drive and
// restarted its timer, the four collapsed into one completion, the BIOS
// collected it, asked for the next and got 80h, and waited for three
// interrupts that no longer existed.
//
// So the seeks are tracked as a pair of bitmaps instead of a single drive:
// seek_busy is who is stepping, seek_done is who has arrived and not yet
// been sensed. The timer stays single -- every drive of this era steps at
// the same rate and the BIOS issues them together -- and its completion
// moves the whole busy set into done at once. Each SENSE INTERRUPT STATUS
// then reports the lowest drive still in done, clears it, and leaves the
// interrupt up for the next one.
reg [3:0] seek_busy;
reg [3:0] seek_done;

wire [1:0] sense_drive = seek_done[0] ? 2'd0 : seek_done[1] ? 2'd1 :
                         seek_done[2] ? 2'd2 :                2'd3;

// ST0 for the drive being sensed: seek end, plus IC = "abnormal" and EC
// when there is no drive under it. Units 2 and 3 do not exist on this
// controller (two sets of registers, two motors), so they always answer the
// way a real machine answers a missing drive -- which is how the BIOS
// learns it has two drives and not four.
// Units 0 and 1 are EQUIPPED whether or not a disk is in them -- a PC-98
// has two internal drives, and np21w's fdc.equip says so. A RECALIBRATE of
// an equipped empty drive ends normally: SE alone while the control port
// forces READY (bit 6, the BIOS's 0x48 around its equipment sweep), SE|NR
// otherwise -- never IC0 (np21w io/fdc.c FDC_Recalibrate). The sweep tests
// ST0 & 0xC0, so the IC0 this used to send marked drive 1 ABSENT: DISK_EQUIP
// (0:055C) read 01 instead of 03, and JDOS(98) 3.02 -- which compares the
// 1-based drive of INT 21h AH=47h against its drive COUNT -- failed getcwd
// on A: as "invalid drive", so Borland's searchpath() never found CSUM.EXE
// (The Incredible Machine 2's START.EXE exited silently).
// A SEEK of an empty drive is still IC0|NR (np21w FDC_Seek).
reg [1:0] recal_last;   // per drive: the last positioning command was a RECALIBRATE
wire [7:0] empty_st0 = recal_last[sense_drive[0]]
                     ? (force_ready ? 8'h00 : 8'h08) : 8'h48;
wire [7:0] sense_st0 = 8'h20 | {6'd0, sense_drive}
                     | ((sense_drive[1] || ~motor_enable[sense_drive[0]])
                        ? 8'h50
                        : (NOT_READY_ENDS_COMMAND != 0 && ~media_present[sense_drive[0]])
                          ? empty_st0 : 8'h00);
wire [7:0] sense_pcn = sense_drive[1] ? 8'd0 : cylinder[sense_drive[0]];

// The MSR's drive-busy bits: stepping, or arrived and not yet sensed.
wire [3:0] in_seek_mode = seek_busy | seek_done;

always @(posedge clk) begin
	if(~rst_n | sw_reset) begin
		seek_busy <= 4'b0000;
		seek_done <= 4'b0000;
		recal_last <= 2'b00;
	end
	else begin
		if(cmd_recalibrate_start)
			seek_busy <= seek_busy | (4'b0001 << io_writedata[1:0]);
		else if(cmd_seek_start)
			seek_busy <= seek_busy | (4'b0001 << command[1:0]);
		else if(delay_last_cycle)
			seek_busy <= 4'b0000;

		if(cmd_recalibrate_start && ~io_writedata[1])
			recal_last[io_writedata[0]] <= 1'b1;
		else if(cmd_seek_start && ~command[1])
			recal_last[command[0]] <= 1'b0;

		if(cmd_sense_interrupt_status_start && |seek_done)
			seek_done <= (seek_done | (delay_last_cycle ? seek_busy : 4'd0))
			             & ~(4'b0001 << sense_drive);
		else if(delay_last_cycle)
			seek_done <= seek_done | seek_busy;
	end
end

//------------------------------------------------------------------------------

wire command_first = io_write && io_address == 3'h5 && state == S_IDLE && !command_left && ~busy;
wire command_next  = io_write && io_address == 3'h5 && state == S_IDLE &&  command_left;

reg [71:0] command;
always @(posedge clk) begin
	if(~rst_n)             command <= 72'd0;
	else if(command_first) command <= io_writedata;
	else if(command_next)  command <= { command[63:0], io_writedata };
end

// READ DIAGNOSTIC (02h) and READ DELETED DATA (0Ch) run as READ DATA, WRITE
// DELETED DATA (09h) as WRITE DATA: np21w io/fdc.c dispatches them that way.
function op_is_read;
	input [4:0] op;
	op_is_read = op == 5'h06 || op == 5'h02 || op == 5'h0C;
endfunction
function op_is_write;
	input [4:0] op;
	op_is_write = op == 5'h05 || op == 5'h09;
endfunction

wire [3:0] command_at_first =
	(io_writedata[4:0] == 5'h03) ? 4'd2 : //specify command
	(io_writedata[4:0] == 5'h04) ? 4'd1 : //get status
	(io_writedata[4:0] == 5'h07) ? 4'd1 : //recalibrate
	(io_writedata[4:0] == 5'h0F) ? 4'd2 : //seek
	(io_writedata[4:0] == 5'h0A) ? 4'd1 : //read ID
	(io_writedata[4:0] == 5'h0D) ? 4'd5 : //format track
	(op_is_write(io_writedata[4:0])) ? 4'd8 : //write normal / deleted data
	(op_is_read(io_writedata[4:0]))  ? 4'd8 : //read normal / deleted data, read diagnostic
	                               4'd0;

reg [3:0] command_size;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                      command_size <= 4'd0;
	else if(command_first && command_at_first) command_size <= command_at_first;
end

reg [3:0] command_left;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                      command_left <= 4'd0;
	else if(command_first && command_at_first) command_left <= command_at_first;
	else if(command_next)                      command_left <= command_left - 4'd1;
end

reg [7:0] pending_command;
always @(posedge clk) begin
	if(~rst_n | sw_reset)               pending_command <= 8'h00;
	else if(cmd_read_write_ok_at_start) pending_command <= command[63:56];
	else if(cmd_read_id_ok_at_start)    pending_command <= 8'h0A;
	else if(cmd_format_ok_at_start)     pending_command <= command[39:32];
	else if(cmd_recalibrate_start)      pending_command <= 8'h07;
	else if(enter_result_phase)         pending_command <= 8'h00;
end

wire cmd_sense_interrupt_status_start = command_first && io_writedata[4:0] == 5'h08; //enters result phase
// The 82077AA's enhanced commands -- DUMPREG 0Eh, VERSION 10h, PERPENDICULAR
// 12h, CONFIGURE 13h, LOCK/UNLOCK 94h/14h -- do not exist on the PC-98's
// uPD765A: np21w io/fdc.c's table sends every one of them to FDC_Invalid, so
// they take the invalid-command reply here too (ST0 = 80h, one byte).

wire cmd_specify_start      = command_size == 4'd2 && command_next && command_left == 4'd1 && command[12:8]  == 5'h03; //immediate finish
wire cmd_get_status_start   = command_size == 4'd1 && command_next && command_left == 4'd1 && command[4:0]   == 5'h04; //enters result phase
wire cmd_recalibrate_start  = command_size == 4'd1 && command_next && command_left == 4'd1 && command[4:0]   == 5'h07; //interrupt after delay
wire cmd_seek_start         = command_size == 4'd2 && command_next && command_left == 4'd1 && command[12:8]  == 5'h0F; //interrupt after delay
wire cmd_read_id_start      = command_size == 4'd1 && command_next && command_left == 4'd1 && command[4:0]   == 5'h0A; //enters result phase
wire cmd_format_track_start = command_size == 4'd5 && command_next && command_left == 4'd1 && command[36:32] == 5'h0D; //enters result pahse
wire cmd_write_normal_start = command_size == 4'd8 && command_next && command_left == 4'd1 && op_is_write(command[60:56]); //enters result phase
wire cmd_read_normal_start  = command_size == 4'd8 && command_next && command_left == 4'd1 && op_is_read(command[60:56]); //enters result phase


wire cmd_invalid_start = command_first &&
	io_writedata[4:0] != 5'h03 &&
	io_writedata[4:0] != 5'h04 &&
	~op_is_read(io_writedata[4:0]) &&
	~op_is_write(io_writedata[4:0]) &&
	io_writedata[4:0] != 5'h07 &&
	io_writedata[4:0] != 5'h08 &&
	io_writedata[4:0] != 5'h0A &&
	io_writedata[4:0] != 5'h0D &&
	io_writedata[4:0] != 5'h0F;

wire cmd_read_write_start = cmd_read_normal_start || cmd_write_normal_start;

wire cmd_read_normal_in_progress  = op_is_read(pending_command[4:0]);
wire cmd_write_normal_in_progress = op_is_write(pending_command[4:0]);
wire cmd_format_in_progress       = pending_command[4:0] == 5'h0D;
wire cmd_read_id_in_progress      = pending_command[4:0] == 5'h0A;

//------------------------------------------------------------------------------ cmd: not ready (NOT_READY_ENDS_COMMAND)
//
// The three commands that need media -- READ/WRITE DATA, READ ID, FORMAT TRACK
// -- each have a *_hang_at_start wire named after what it does: the command is
// accepted (command_first has already set CB), and then the chip answers
// nothing, because the wire appears in neither enter_result_phase nor
// raise_interrupt. On a machine whose drives report READY that is wrong, and on
// THIS machine it is fatal: the PC-98 BIOS's FFA0B (`xor cx,cx / in al,dx /
// test al,0x10 / loopne`) will not send another command until CB clears, and
// FF966 spins 40*65536 polls waiting for the interrupt -- every FDC call for
// the rest of POST then falls out at FFA57 with AH = 0x90, a timeout. The IPL
// probe of an empty drive is issued right after MEMORY 640KB OK.
//
// np21w is the reference for what a PC-98 answers instead:
//
//   READ/WRITE DATA and FORMAT TRACK go through FDC_DriveCheck (io/fdc.c:
//   176-182): !fdd_diskready -> stat = FDCRLT_IC0 | FDCRLT_NR | (hd<<2) | us
//   -> fdcsend_error7(). FDCRLT_IC0 = 0x40, FDCRLT_NR = 0x08 (io/fdc.h:34,37),
//   so ST0 = 0x48 | hd<<2 | us and ST1 = ST2 = 0; fdcsend_error7 (io/fdc.c:
//   97-117) sends seven bytes -- ST0/ST1/ST2 then the command's own C/H/R/N --
//   sets RQM|CB|DIO and interrupts.
//
//   READ ID does not call DriveCheck: fdd_readid() fails and io/fdc.c:646-650
//   sets IC0 | FDCRLT_ND instead, i.e. ST0 = 0x40 | hd<<2 | us with ST1 = 0x04.
//   Followed here rather than "corrected" to NR, because np21w is the model this
//   ROM is known to boot on and READ ID is not on the POST path anyway (the
//   BIOS reaches it only through the INT 1Bh service at FF9E8).
//
// The BIOS reads exactly those meanings back out. Its result decoder at FF98F
// takes ST0 & 0xC0 != 0 to FF9A1 and then tests, in order, EC (ST0 0x10) ->
// AH=0x40, NR (ST0 0x08) -> AH=0x60, ST1 EN -> 0x30, DE -> 0xA0, OR -> 0x50,
// ND -> 0xC0, NW -> 0x70. AH=0x60 is "drive not ready", the answer an empty
// drive is supposed to give and the one the IPL can carry on from. EC is
// tested BEFORE NR, so it must stay clear or the same drive reads as a broken
// one.
//
// The hang wires cover only that. A drive that IS ready answers a sector size
// the media does not carry, a cylinder past the end of the image or a FORMAT
// that does not match it with IC0|ND (see cmd_read_write_incorrect_sector_at_start
// and cmd_format_mismatch_at_start).
//
// Units 2 and 3 are not ready either. selected_drive carries only US0, so
// without the check a command for unit 2 ran against drive 0's disk.
wire [1:0] cmd_unit = cmd_read_id_start ? io_writedata[1:0] :
                      cmd_format_track_start ? command[25:24] : command[49:48];
wire not_ready = (NOT_READY_ENDS_COMMAND != 0) &&
	(~motor_enable[selected_drive[0]] || ~media_present[selected_drive[0]] || cmd_unit[1]);

wire cmd_read_write_notready_at_start = cmd_read_write_start   && not_ready;
wire cmd_read_id_notready_at_start    = cmd_read_id_start      && not_ready;
wire cmd_format_notready_at_start     = cmd_format_track_start && not_ready;

wire cmd_notready_at_start = cmd_read_write_notready_at_start || cmd_read_id_notready_at_start || cmd_format_notready_at_start;

// Every image this controller serves is MFM (double density), so a command
// with MF (bit 6 of the opcode) clear -- an FM access -- finds no address
// marks and fails: np21w diskimage/fddfile.c fdd_readid_common and
// fdd_seek_common return FAILURE for !fdc.mf, and io/fdc.c answers IC0|ND
// (FDC_ReadID, readsector). The PC-98 BIOS boot path depends on it: FFD6A
// tries INT 1Bh AH=2Ah (FM READ ID) first and, if that succeeds, reads
// only 512 bytes FM to 1FE0:0000 and jumps there; only when it fails does
// it take AH=6Ah/46h -- 1024 bytes MFM to 1FC0:0000. A 2HD IPL longer than
// 512 bytes (Falcom's Lord Monarch calls code at IPL+21Fh) was cut in half
// and the CPU ran into the zeroed memory above it.
wire cmd_read_id_fm_at_start = cmd_read_id_start && ~not_ready && ~cmd_read_id_hang_at_start && ~command[6];

// ---- "no ID found" takes two index pulses (FDD Turbo off) ----------------
//
// A real 765 that cannot find the address mark / sector it was asked for
// gives up only after the index hole has passed twice: ND/MA arrives
// 1..2 revolutions (167..333 ms at 360 rpm) after the command, not at once.
// The PC-98 boot path hits this on every drive probe: INT 1Bh AH=2Ah is an FM
// READ ID of the MFM disk, and the 2HD/2DD format probe reads with the wrong
// N. The reply and reply_left are loaded at the start exactly as before; only
// the result phase (RQM/DIO) and the interrupt are held until the second
// index edge of the rotation model. FDD Turbo answers at once, as before.
wire err_delay_start = ~turbo && (cmd_read_id_fm_at_start ||
	(cmd_read_write_start && cmd_read_write_incorrect_sector_at_start && ~cmd_read_write_incorrect_head_at_start));
wire rot_index = rot_edge && rot_slot_next == 5'd0;
reg       err_wait;
reg       err_idx1;
wire      err_fire = err_wait && err_idx1 && rot_index;
always @(posedge clk) begin
	if(~rst_n | sw_reset) begin
		err_wait <= 1'b0;
		err_idx1 <= 1'b0;
	end
	else if(err_delay_start) begin
		err_wait <= 1'b1;
		err_idx1 <= 1'b0;
	end
	else if(err_fire)
		err_wait <= 1'b0;
	else if(err_wait && rot_index)
		err_idx1 <= 1'b1;
end

wire enter_result_phase = err_fire || (~err_delay_start && (
	cmd_invalid_start || cmd_sense_interrupt_status_start ||
	cmd_notready_at_start || cmd_read_id_fm_at_start ||
	(cmd_read_write_start && (cmd_read_write_incorrect_head_at_start || cmd_read_write_incorrect_sector_at_start || cmd_write_and_writeprotected_at_start)) ||
	(state == S_CHECK_TC && (cmd_read_write_finish || cmd_format_finish)) ||
	(cmd_format_track_start && cmd_format_writeprotected_at_start) ||
	cmd_format_mismatch_at_start || serve_error ||
	(state == S_WAIT_FOR_FORMAT_INPUT && cmd_format_in_input_finish) ||
	cmd_get_status_start ||
	cmd_read_id_finished));

// A command's own completion, apart from a seek arriving on the same clock.
wire raise_interrupt = raise_interrupt_cmd || (dma_irq_enable && ~err_delay_start && delay_last_cycle);
wire raise_interrupt_cmd = dma_irq_enable && (err_fire || (~err_delay_start && (
	cmd_notready_at_start || cmd_read_id_fm_at_start ||
	(cmd_read_write_start && (cmd_read_write_incorrect_head_at_start || cmd_read_write_incorrect_sector_at_start)) ||
	(cmd_write_normal_start && cmd_write_and_writeprotected_at_start) ||
	(state == S_CHECK_TC && (cmd_read_write_finish || cmd_format_finish)) ||
	(cmd_format_track_start && cmd_format_writeprotected_at_start) ||
	cmd_format_mismatch_at_start || serve_error ||
	(state == S_WAIT_FOR_FORMAT_INPUT && cmd_format_in_input_finish) ||
	cmd_read_id_finished
)));

wire reset_changeline =
	(cmd_read_write_ok_at_start) ||
	(state == S_UPDATE_SECTOR && increment_cylinder) ||
	(cmd_recalibrate_start && cylinder[selected_drive[0]] != 8'd0) ||
	(cmd_seek_start && cylinder[selected_drive[0]] != io_writedata) ||
	(old_motor_enable[selected_drive[0]] & ~motor_enable[selected_drive[0]]); // on-off-on trick to clear the change status in win98


//------------------------------------------------------------------------------ cmd: read / write

// These conditions count only with cmd_read_write_start, when selected_drive
// is the command's own unit bit. Taken from there directly, they stay clear of
// the select mux: the chain from it through the checks into reply was the
// design's longest.
wire rw_drive = command[48];

wire cmd_read_write_hang_at_start =
	~motor_enable[rw_drive] ||  //motor off
	~media_present[rw_drive] || //no media
	(NOT_READY_ENDS_COMMAND != 0 && command[49]); //no such unit

wire cmd_read_write_incorrect_head_at_start   = motor_enable[rw_drive] && (command[50] != command[32] || (command[32] && media_heads[rw_drive] == 2'd1));
// The N naming a width the mounted media does not carry is an error answer,
// not a hang: the PC-98 BIOS probes a drive in more than one format (2HD
// then 2DD) and must get ST0 back to fall through to the next try, the same
// way an empty drive does.
// The PC-98 BIOS sends EOT=0 and relies on the drive geometry instead, the
// same convention the eot register applies below: compare R against the
// normalized end-of-track, not the raw command byte, or R=1 > EOT=0 would
// reject every real boot read.
wire [7:0] eot_at_start = (command[15:8] == 8'd0) ? media_sectors_per_track[rw_drive] : command[15:8];
// MF clear (command[62], the opcode's bit 6) is an FM access to MFM media:
// no address mark, IC0|ND like a missing sector (see cmd_read_id_fm_at_start).
wire cmd_read_write_incorrect_sector_at_start = ~cmd_read_write_hang_at_start && (~command[62] ||
	command[31:24] == 8'd0 ||                                                         //R counts from 1
	command[47:40] >= media_cylinders[rw_drive] ||                           //past the last cylinder
	command[23:16] != (media_is_1024[rw_drive] ? 8'h03 : 8'h02) ||           //not the media's N
	command[31:24] > media_sectors_per_track[rw_drive] || command[31:24] > eot_at_start);

wire cmd_write_and_writeprotected_at_start    = ~cmd_read_write_hang_at_start && ~cmd_read_write_incorrect_sector_at_start && cmd_write_normal_start && media_writeprotected[rw_drive];
    
wire cmd_read_write_ok_at_start = 
	cmd_read_write_start && ~cmd_read_write_hang_at_start && ~cmd_read_write_incorrect_head_at_start && ~cmd_read_write_incorrect_sector_at_start && ~cmd_write_and_writeprotected_at_start;
    
reg cmd_read_write_multitrack;
always @(posedge clk) begin
    if(~rst_n)                          cmd_read_write_multitrack <= 1'b0;
    else if(cmd_read_write_ok_at_start) cmd_read_write_multitrack <= command[63];
end

wire cmd_read_write_finish =
	(cmd_read_normal_in_progress || cmd_write_normal_in_progress) &&
	((~execute_ndma && dma_has_terminated) || cmd_read_write_was_terminal);

// The sector just moved was the EOT one (on the last head, with MT). That ends
// the command with DMA as well as without: a guest may leave the DMA count
// longer than the transfer and rely on EOT, and running on would write into the
// next cylinder (np21w io/fdc.c: R++ == eot).
reg cmd_read_write_was_terminal;
always @(posedge clk) begin
    if(~rst_n | cmd_read_write_ok_at_start)                                                    cmd_read_write_was_terminal <= 1'd0;
    else if(state == S_UPDATE_SECTOR && sector[selected_drive[0]] == eot[selected_drive[0]] && 
	        (~cmd_read_write_multitrack || {1'b0, head[selected_drive[0]] } == (media_heads[selected_drive[0]] - 2'd1))) cmd_read_write_was_terminal <= 1'd1;
    else if(state == S_UPDATE_SECTOR)                                                          cmd_read_write_was_terminal <= 1'd0;
end

//------------------------------------------------------------------------------ cmd: read id
    
wire cmd_read_id_hang_at_start =
    (NOT_READY_ENDS_COMMAND != 0 && io_writedata[1]) || //no such unit
    ~motor_enable[selected_drive[0]] || //motor off
    ~media_present[selected_drive[0]];  //no media

wire cmd_read_id_ok_at_start = cmd_read_id_start && ~cmd_read_id_hang_at_start && command[6];
wire cmd_read_id_finished = state == S_WAIT && !command_wait_counter && cmd_read_id_in_progress && rot_gate;

//------------------------------------------------------------------------------ cmd: specify
    
reg [3:0] specify_srt;
always @(posedge clk) begin
    if(~rst_n)                 specify_srt <= 4'd0;
    else if(cmd_specify_start) specify_srt <= command[7:4];
end

reg [3:0] specify_hut;
always @(posedge clk) begin
    if(~rst_n)                 specify_hut <= 4'b0;
    else if(cmd_specify_start) specify_hut <= command[3:0];
end

reg [6:0] specify_hlt;
always @(posedge clk) begin
    if(~rst_n)                 specify_hlt <= 7'b0;
    else if(cmd_specify_start) specify_hlt <= io_writedata[7:1];
end

reg ndma;
always @(posedge clk) begin
    if(~rst_n)                 ndma <= 1'b0;
    else if(cmd_specify_start) ndma <= io_writedata[0];
end

//------------------------------------------------------------------------------ cmd: sense interrupt status

always @(posedge clk) begin
	reg old_enable;

	old_enable <= enable;

	if(~rst_n | sw_reset)                                irq <= 1'b0;
	else if(~old_enable & enable)                        irq <= 1'b1;
	else if(ndma_write | ndma_read)                      irq <= 1'b0;
	// A seek completion (delay_last_cycle) is not raised here: the
	// same clock already latches it into seek_done, and the gated
	// re-raise below presents it once the current result phase closes.
	// An edge mid-phase lets the BIOS's early-EOI handler nest while a
	// byte is still unread -- it then polls MSR, sees DIO still set,
	// and burns its whole 65536-iteration timeout before draining.
	else if(ndma_irq | raise_interrupt_cmd) irq <= 1'b1;
	else if(io_read && io_address == 3'd5 && ~ndma_read) irq <= 1'b0;
	// A seek that has arrived and not been sensed keeps asking. The read
	// above lowers the line first, so the next one arrives as a fresh EDGE
	// -- which is the only thing an edge-triggered 8259 will take. The
	// re-raise waits for the result phase to end (transfer_to_cpu clears
	// on the last byte): a SENSE returns ST0 and PCN as one result.
	else if(dma_irq_enable && |seek_done && ~transfer_to_cpu) irq <= 1'b1;
end

reg [2:0] reset_sensei;
always @(posedge clk) begin
	if(~rst_n)                                                reset_sensei <= 3'd0;
	else if(sw_reset)                                         reset_sensei <= 3'd4;
	else if(raise_interrupt)                                  reset_sensei <= 3'd0;
	else if(cmd_sense_interrupt_status_start && reset_sensei) reset_sensei <= reset_sensei - 3'd1;
end

wire [1:0] reset_sensei_drive =
    (reset_sensei == 3'd4) ? 2'd0 :
    (reset_sensei == 3'd3) ? 2'd1 :
    (reset_sensei == 3'd2) ? 2'd2 :
                             2'd3;

reg pending_interrupt;
always @(posedge clk) begin
	if(~rst_n)               pending_interrupt <= 1'b0;
	else if(raise_interrupt) pending_interrupt <= 1'b1;
	else if(~irq)            pending_interrupt <= 1'b0;
end

reg pending_interrupt_last;
always @(posedge clk) pending_interrupt_last <= pending_interrupt;

//------------------------------------------------------------------------------ cmd: recalibrate / seek

reg [7:0] delay_steps;
always @(posedge clk) begin
	if(~rst_n)                                        delay_steps <= 8'd0;
	// Units 2/3 do not exist and a real 765 walks 77 steps (385 ms at SRT=B)
	// before it gives up on one. Not modelled: the BIOS's equipment sweep
	// recalibrates all four and waits in a software loop, which z86 at Turbo
	// with its cache on runs out in ~293 ms -- the sweep then finds no floppy
	// at all and the machine drops to ROM BASIC. One step, as for track 0.
	else if(cmd_recalibrate_start)                    delay_steps <= (io_writedata[1] || cylinder[selected_drive[0]] == 8'd0)? 8'd0 : cylinder[selected_drive[0]] - 8'd1;
	else if(cmd_seek_start)                           delay_steps <= (cylinder[selected_drive[0]] == io_writedata)? 8'd0 : (cylinder[selected_drive[0]] > io_writedata)? cylinder[selected_drive[0]] - io_writedata - 8'd1 : io_writedata - cylinder[selected_drive[0]] - 8'd1; 
	else if(!delay_rate && !delay_srt && delay_steps) delay_steps <= delay_steps - 8'd1;
end

// The uPD765's step rate is the count's complement: (16 - SRT) ms per step
// at 500 kbps, so SRT=B is 5 ms and SRT=0 is the slowest walk at 16 ms.
// The count loaded is one less than the step's length because the reload
// itself costs one tick of the rate chain: 15-SRT loaded = 16-SRT ticks per
// step (the 16-SRT this used to load made every step a tick long -- SRT=B
// walked at 6 ms).
reg [4:0] delay_srt;
always @(posedge clk) begin
	if(~rst_n)                          delay_srt <= 5'd0;
	else if(cmd_recalibrate_start)      delay_srt <= 5'd15 - {1'b0, specify_srt};
	else if(cmd_seek_start)             delay_srt <= 5'd15 - {1'b0, specify_srt};
	else if(!delay_rate && delay_srt)   delay_srt <= delay_srt - 5'd1;
	else if(!delay_rate && delay_steps) delay_srt <= 5'd15 - {1'b0, specify_srt};
end

// turbo shifts the per-rate adder three places up: every tick the delay engine
// counts is an eighth of the authentic one, so a seek's step train -- and the
// recalibrate walk, the same chain -- lands eight times sooner while still
// arriving as timed steps, not a teleport.
wire [27:0] delay_adder = ((data_rate == 2'd0)? 28'd1000 : (data_rate == 2'd1)? 28'd600 : (data_rate == 2'd2)? 28'd500 : 28'd2000) << (turbo ? 3'd3 : 3'd0);

reg [27:0] delay_adder_r;
always @(posedge clk) begin
	if(cmd_recalibrate_start)         delay_adder_r <= delay_adder;
	else if(cmd_seek_start)           delay_adder_r <= delay_adder;
	else if(delay_srt || delay_steps) delay_adder_r <= delay_adder;
end

reg [27:0] delay_rate;
always @(posedge clk) begin
	if(~rst_n)                        delay_rate <= 0;
	else if(cmd_recalibrate_start)    delay_rate <= delay_adder;
	else if(cmd_seek_start)           delay_rate <= delay_adder;
	else if(delay_rate >= clk_rate)   delay_rate <= 1;
	else if(delay_rate == 1)          delay_rate <= 0;
	else if(delay_rate)               delay_rate <= delay_rate + delay_adder_r;
	else if(delay_srt || delay_steps) delay_rate <= delay_adder;
end

wire delay_last_cycle = !delay_steps && !delay_srt && delay_rate == 16'd1;

reg [7:0] status_reg0_temp;
always @(posedge clk) begin
	if(~rst_n)                                                status_reg0_temp <= 8'd0;
	else if(pending_interrupt && ~pending_interrupt_last)     status_reg0_temp <= reply[7:0];
	else if(cmd_sense_interrupt_status_start && reset_sensei) status_reg0_temp <= { 4'hC, 2'b00, reset_sensei_drive };
end

//------------------------------------------------------------------------------ cmd: format

wire cmd_format_writeprotected_at_start = ~cmd_format_hang_on_start && cmd_format_track_start && media_writeprotected[selected_drive[0]];
    
wire cmd_format_hang_on_start =
	~motor_enable[selected_drive[0]] ||                          //motor off
	~media_present[selected_drive[0]] ||                         //no media
	(NOT_READY_ENDS_COMMAND != 0 && command[25]);                //no such unit

// The image's layout is fixed, so a track can only be formatted as it is.
wire cmd_format_mismatch_at_start = cmd_format_track_start && ~cmd_format_hang_on_start && ~cmd_format_writeprotected_at_start && (
	// The N must be the MEDIA's: 2 on 512-byte media, 3 on a PC-98 2HD.
	command[23:16] != (media_is_1024[selected_drive[0]] ? 8'h03 : 8'h02) || //invalid sector size
	command[15:8] != media_sectors_per_track[selected_drive[0]]);           //invalid sector count

wire cmd_format_ok_at_start = cmd_format_track_start && ~cmd_format_writeprotected_at_start && ~cmd_format_hang_on_start && ~cmd_format_mismatch_at_start;

// Where the sector goes is the head's position and the ID's R (np21w
// fdd_formatinit writes at treg/hd); the ID's C is only what the header would
// say. A track or a sector outside the image has nowhere to go and is passed
// over -- it used to be clamped onto the disk's last sector.
wire format_id_done = state == S_WAIT_FOR_FORMAT_INPUT && format_data_count == 3'd4;
wire format_id_outside = cylinder[selected_drive[0]] >= media_cylinders[selected_drive[0]] ||
	format_data[15:8] == 8'd0 || format_data[15:8] > media_sectors_per_track[selected_drive[0]];

reg [31:0] format_data;
always @(posedge clk) begin
	if(~rst_n)                                      format_data <= 32'd0;
	else if(ndma_write && format_data_count < 3'd4) format_data <= { format_data[23:0], io_writedata };
	else if(dma_ack && format_data_count < 3'd4)    format_data <= { format_data[23:0], dma_readdata };
end

reg [2:0] format_data_count;
always @(posedge clk) begin
	if(~rst_n)                                                   format_data_count <= 3'd0;
	else if(state != S_WAIT_FOR_FORMAT_INPUT)                    format_data_count <= 3'd0;
	else if((ndma_write || dma_ack) && format_data_count < 3'd4) format_data_count <= format_data_count + 3'd1;
end

reg [7:0] format_filler_byte;
always @(posedge clk) begin
	if(~rst_n)                      format_filler_byte <= 8'd0;
	else if(cmd_format_ok_at_start) format_filler_byte <= io_writedata;
end

reg [7:0] format_sector_count;
always @(posedge clk) begin
	if(~rst_n)                                                                  format_sector_count <= 8'd0;
	else if(cmd_format_ok_at_start)                                             format_sector_count <= command[15:8];
	else if(state == S_SD_FORMAT_WAIT_FOR_FILL && format_sector_last && fifo_read) format_sector_count <= format_sector_count - 8'd1;
	else if(format_id_done && format_id_outside)                                format_sector_count <= format_sector_count - 8'd1;
end

// Terminal count can land on the last sector's final byte; excluding that just-completed
// sector (format_data_count == 4) lets it format instead of ending the command early.
wire cmd_format_in_input_finish = ~execute_ndma && dma_has_terminated && format_data_count != 3'd4;

wire cmd_format_finish = cmd_format_in_progress && (
	cmd_format_in_input_finish ||
	!format_sector_count
);

//------------------------------------------------------------------------------ reply

reg [3:0] reply_left;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                                        reply_left <= 4'd0;
	else if(cmd_invalid_start)                                                   reply_left <= 4'd1;
	// Ahead of the incorrect-head line: with no media but the motor running,
	// cmd_read_write_incorrect_head_at_start can also be true, and NOT READY is
	// what the drive is actually reporting.
	else if(cmd_notready_at_start)                                               reply_left <= 4'd7;
	else if(cmd_read_id_fm_at_start)                                             reply_left <= 4'd7;
	else if(cmd_read_write_start   && cmd_read_write_incorrect_head_at_start)    reply_left <= 4'd7;
	else if(cmd_read_write_start   && cmd_read_write_incorrect_sector_at_start)  reply_left <= 4'd7;
	else if(cmd_write_normal_start && cmd_write_and_writeprotected_at_start)     reply_left <= 4'd7;
	else if(cmd_format_track_start && cmd_format_writeprotected_at_start)        reply_left <= 4'd7;
	else if(cmd_format_mismatch_at_start || serve_error)                         reply_left <= 4'd7;
	else if(state == S_CHECK_TC && (cmd_read_write_finish || cmd_format_finish)) reply_left <= 4'd7;
	else if(state == S_WAIT_FOR_FORMAT_INPUT && cmd_format_in_input_finish)      reply_left <= 4'd7;
	else if(cmd_read_id_finished)                                                reply_left <= 4'd7;
	else if(cmd_get_status_start)                                                reply_left <= 4'd1;
	// TWO bytes only when there is an interrupt to report. With none
	// pending the 765 treats SENSE INTERRUPT STATUS as an invalid command:
	// ST0 = 80h and a result phase ONE byte long, the same shape
	// cmd_invalid_start takes just above. Promising a second byte nobody
	// comes back for leaves the result phase open -- busy and DIO stay up,
	// every later command write is dropped because command_first needs
	// ~busy, and the machine stops dead. The panel caught it exactly:
	// FW 07 03 08 08 with RB 80 and MS D0, the BIOS having read the 80 and
	// moved on the way the datasheet says it may.
	else if(cmd_sense_interrupt_status_start)                                    reply_left <= (|seek_done || reset_sensei || pending_interrupt) ? 4'd2 : 4'd1;
	else if(io_read && io_address == 3'h5 && reply_left)                         reply_left <= reply_left - 3'd1;
end

reg [79:0] reply;
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                                     reply <= 80'd0;
	else if(cmd_invalid_start)                                                reply <= { reply[79:8], 8'h80 };
	// A seek's arrival writes nothing here: SENSE INTERRUPT STATUS builds its
	// answer from seek_done, and another command's result may be waiting.
	// NOT READY, ahead of the read/write error replies for the reason given at
	// reply_left. Byte order is LSB-first: ST0, ST1, ST2, C, H, R, N.
	//   READ/WRITE DATA: np21w's FDC_DriveCheck -- ST0 = IC0|NR|hd<<2|us, ST1 =
	//   ST2 = 0, and C/H/R/N echoed from the command itself (fdcsend_error7
	//   sends fdc.C/H/R/N, which get_chrn() has just loaded from cmds[1..4]).
	//   The head bit is the command's HDS (command[50]), which is what np21w's
	//   get_hdus() reads; the unit field names the drive whose media_present
	//   was tested, which in this file is selected_drive.
	else if(cmd_read_write_notready_at_start)                                reply <= { 24'd0, command[23:16], command[31:24], 7'b0,command[32], command[47:40], 8'h00, 8'h00, (8'h48 | { 5'd0, command[50], cmd_unit }) };
	//   FORMAT TRACK carries no C/H/R, so this mirrors the write-protect reply
	//   just below it and only the status bytes differ. Its HDS byte is
	//   command[31:24], so the head bit is command[26].
	else if(cmd_format_notready_at_start)                                    reply <= { 24'd0, command[23:16], sector[selected_drive[0]], 7'b0,command[26],             cylinder[selected_drive[0]], 8'h00, 8'h00, (8'h48 | { 5'd0, command[26],  cmd_unit }) };
	//   READ ID: np21w io/fdc.c (FDC_ReadID) gives IC0 without NR and ST1 = ND (0x04)
	//   instead, so the BIOS's FF98F decoder lands on AH = 0xC0 rather than
	//   0x60. Its C/H/R/N come from the same registers the success reply below
	//   uses. READ ID is a two-byte command, so at cmd_read_id_start `command`
	//   still holds only the opcode and the HDS/US byte is on io_writedata --
	//   the head bit is io_writedata[2], the way cmd_recalibrate_start reads
	//   its unit out of io_writedata[0] rather than out of command. The N is
	//   the MEDIA's sector size, not a constant: a READ ID is how the host
	//   asks "what format is this disk", and a 2HD answers N=3.
	else if(cmd_read_id_notready_at_start || cmd_read_id_fm_at_start)        reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h04, (8'h40 | { 5'd0, io_writedata[2], cmd_unit }) };
	else if(cmd_read_write_start && cmd_read_write_incorrect_head_at_start)   reply <= { 24'd0, 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h04, (8'h40 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	else if(cmd_read_write_start && cmd_read_write_incorrect_sector_at_start) reply <= { 24'd0, command[23:16], command[31:24],            7'b0,command[32],             command[47:40],              8'h00, 8'h04, (8'h40 | { 5'd0, command[32],              selected_drive }) };
	// Write-protected media: ST1 = NW alone, ST2 = 0 (np21w io/fdc.c:183,
	// FDCRLT_IC0 | FDCRLT_NW). The 31h/27h this used to send set ST1's DE
	// bit, which the BIOS decoder at FF98F tests before NW -- a write to a
	// protected disk came back to DOS as a CRC data error.
	else if(cmd_write_normal_start && cmd_write_and_writeprotected_at_start)  reply <= { 24'd0, command[23:16], command[31:24],            7'b0,command[32],             command[47:40],              8'h00, 8'h02, (8'h40 | { 5'd0, command[32],              selected_drive }) };
	else if(cmd_format_track_start && cmd_format_writeprotected_at_start)     reply <= { 24'd0, command[23:16], sector[selected_drive[0]], 7'b0,command[26],             cylinder[selected_drive[0]], 8'h00, 8'h02, (8'h40 | { 5'd0, command[26],              selected_drive }) };
	else if(cmd_format_mismatch_at_start)                                     reply <= { 24'd0, command[23:16], sector[selected_drive[0]], 7'b0,command[26],             cylinder[selected_drive[0]], 8'h00, 8'h04, (8'h40 | { 5'd0, command[26],              selected_drive }) };
	else if(serve_error)                                                      reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, mgmt_writedata[7:0], (8'h40 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	else if(state == S_CHECK_TC && cmd_read_write_finish)                     reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h00, (8'h00 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	else if(state == S_CHECK_TC && cmd_format_finish)                         reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h00, (8'h00 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	else if(state == S_WAIT_FOR_FORMAT_INPUT && cmd_format_in_input_finish)   reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, sector[selected_drive[0]], 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h00, (8'h40 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	// R is the sector whose ID field just passed the head (rotation model);
	// FDD Turbo keeps the old answer, the last sector this drive addressed.
	else if(cmd_read_id_finished)                                             reply <= { 24'd0, media_is_1024[selected_drive[0]] ? 8'd3 : 8'd2, turbo ? sector[selected_drive[0]] : {3'b000, rot_slot_inc}, 7'b0,head[selected_drive[0]], cylinder[selected_drive[0]], 8'h00, 8'h00, (8'h00 | { 5'd0, head[selected_drive[0]],  selected_drive }) };
	// A unit with no media (or no drive at all, US>1) must answer with the FAULT
	// bit set -- ST3 = 0x80|HD|US, the np21w "drive not equipped" reply. Returning
	// a merely-not-ready ST3 makes the PC-98 BIOS wait for a ready that can
	// never come: it re-issues SENSE DRIVE STATUS forever and never reaches the
	// drive-A IPL read.
	else if(cmd_get_status_start)                                             reply <= { 72'd0,
		(NOT_READY_ENDS_COMMAND != 0 && (io_writedata[1] || ~media_present[io_writedata[0]]))
			? {1'b1, 4'b0000, io_writedata[2], io_writedata[1:0]}
			: {1'b0, media_writeprotected[io_writedata[0]], NOT_READY_ENDS_COMMAND ? media_present[io_writedata[0]] : 1'b1, !cylinder[io_writedata[0]], 1'b1, io_writedata[2], 1'b0, io_writedata[0]} };
	else if(cmd_sense_interrupt_status_start && |seek_done)                   reply <= { 64'd0, sense_pcn, sense_st0 };
	else if(cmd_sense_interrupt_status_start && reset_sensei)                 reply <= { 64'd0, cylinder[selected_drive[0]], 4'hC, 2'b00, reset_sensei_drive };
	else if(cmd_sense_interrupt_status_start && pending_interrupt)            reply <= { 64'd0, cylinder[selected_drive[0]], status_reg0_temp };
	else if(cmd_sense_interrupt_status_start && ~pending_interrupt)           reply <= { 64'd0, cylinder[selected_drive[0]], 8'h80 };
	else if(io_read && io_address == 3'h5)                                    reply <= { 8'd0, reply[79:8] };
end

//------------------------------------------------------------------------------ state

localparam [3:0] S_IDLE                         = 0;

localparam [3:0] S_PREPARE_COUNT                = 1;
localparam [3:0] S_COUNT_LOGICAL                = 2;

localparam [3:0] S_PREPARE                      = 3;

localparam [3:0] S_SD_CONTROL                   = 4;
localparam [3:0] S_SD_READ_WAIT_FOR_DATA        = 5;
localparam [3:0] S_WAIT_FOR_EMPTY_READ_FIFO     = 6;

localparam [3:0] S_UPDATE_SECTOR                = 7;
localparam [3:0] S_CHECK_TC                     = 8;
localparam [3:0] S_WAIT                         = 9;

localparam [3:0] S_WAIT_FOR_FULL_WRITE_FIFO     = 10;
localparam [3:0] S_SD_WRITE_WAIT_FOR_EMPTY_FIFO = 11;

localparam [3:0] S_WAIT_FOR_FORMAT_INPUT        = 12;
localparam [3:0] S_SD_FORMAT_WAIT_FOR_FILL      = 13;

reg [3:0] state;
always @(posedge clk) begin
	if(~rst_n)                                                                    state <= S_IDLE;

	// A software reset aborts the in-progress command too, like the chip's
	// own: without it, a DOR reset landing in S_SD_READ_WAIT_FOR_DATA cleared
	// pending_command (so the mgmt request dropped, invisible to the disk
	// server) while the state stayed parked waiting on a fifo nobody would
	// ever fill -- the boot's MS=90 stall with the sector request gone.
	else if(sw_reset)                                                             state <= S_IDLE;

	else if(serve_error)                                                          state <= S_IDLE;

	//start read/write
	else if(state == S_IDLE && cmd_read_write_ok_at_start)                        state <= S_PREPARE_COUNT;

	//read
	else if(state == S_COUNT_LOGICAL && !mult_b && cmd_read_normal_in_progress)   state <= S_PREPARE;
	//sd
	else if(state == S_SD_CONTROL && cmd_read_normal_in_progress)                 state <= S_SD_READ_WAIT_FOR_DATA;
	else if(state == S_SD_READ_WAIT_FOR_DATA && fifo_full)                        state <= S_WAIT_FOR_EMPTY_READ_FIFO;
	//a terminal count mid-sector ends the command too -- the dma is done, so the
	//unread tail of the sector is abandoned (the fifo clears at S_IDLE)
	else if(state == S_WAIT_FOR_EMPTY_READ_FIFO && (fifo_empty || cmd_read_write_finish)) state <= S_UPDATE_SECTOR;

	//write
	else if(state == S_COUNT_LOGICAL && !mult_b && cmd_write_normal_in_progress)  state <= S_WAIT_FOR_FULL_WRITE_FIFO;
	else if(state == S_WAIT_FOR_FULL_WRITE_FIFO && fifo_full)                     state <= S_PREPARE;
	//sd
	else if(state == S_SD_CONTROL && cmd_write_normal_in_progress)                state <= S_SD_WRITE_WAIT_FOR_EMPTY_FIFO;
	else if(state == S_SD_WRITE_WAIT_FOR_EMPTY_FIFO && fifo_empty)                state <= S_UPDATE_SECTOR;

	//format
	else if(state == S_IDLE && cmd_format_ok_at_start)                            state <= S_WAIT_FOR_FORMAT_INPUT;
	else if(state == S_WAIT_FOR_FORMAT_INPUT && cmd_format_in_input_finish)       state <= S_IDLE;
	else if(format_id_done)                                                       state <= format_id_outside ? S_WAIT : S_PREPARE_COUNT;
	//count
	else if(state == S_COUNT_LOGICAL && !mult_b && cmd_format_in_progress)        state <= S_PREPARE;
	//sd
	else if(state == S_SD_CONTROL && cmd_format_in_progress)                      state <= S_SD_FORMAT_WAIT_FOR_FILL;
	else if(state == S_SD_FORMAT_WAIT_FOR_FILL && format_sector_last && fifo_read)   state <= S_WAIT;

	//read id
	else if(state == S_IDLE && cmd_read_id_ok_at_start)                           state <= S_WAIT;
	else if(cmd_read_id_finished)                                                 state <= S_IDLE;

	//count
	else if(state == S_PREPARE_COUNT)                                             state <= S_COUNT_LOGICAL;

	//sd read/write
	else if(state == S_PREPARE)                                                   state <= S_SD_CONTROL;

	//update read/write/format
	else if(state == S_UPDATE_SECTOR)                                             state <= S_WAIT;
	else if(state == S_WAIT && !command_wait_counter && ~cmd_read_id_in_progress && rot_gate) state <= S_CHECK_TC;
	else if(state == S_CHECK_TC && (cmd_read_write_finish || cmd_format_finish))  state <= S_IDLE;
	else if(state == S_CHECK_TC && cmd_format_in_progress)                        state <= S_WAIT_FOR_FORMAT_INPUT;
	else if(state == S_CHECK_TC)                                                  state <= S_PREPARE_COUNT;
end

reg [15:0] command_wait_counter;
always @(posedge clk) begin
	if(~rst_n)                                       command_wait_counter <= 0;
	else if(state != S_WAIT)                         command_wait_counter <= turbo ? 16'd500 : 16'd4000; // was calculated floppy_wait_cycles but was buggy, so use fixed wait time; turbo takes an eighth of it
	else if(state == S_WAIT && command_wait_counter) command_wait_counter <= command_wait_counter - 16'd1;
end

//------------------------------------------------------------------------------ rotation (FDD Turbo off)
//
// A real drive answers READ DATA / WRITE DATA / READ ID only when the sector
// comes round under the head. np21w does not model this (fdc_intwait is a flat
// 512 clocks), so the reference here is the media itself:
//
//   2HD  8 x 1024 B  360 rpm  166.7 ms/rev  20.8 ms per sector slot
//   2HC 15 x  512 B  360 rpm  166.7 ms/rev  11.1 ms
//   2DD  8/9 x 512 B 300 rpm  200.0 ms/rev  25.0 / 22.2 ms
//   1.44 18 x 512 B  300 rpm  200.0 ms/rev  11.1 ms
//
// The rpm is inferred from the MOUNTED media (1024-byte sectors or 15 per
// track -> 360, else 300) rather than from the guest's 1 MB / 640 KB mode
// select: a guest whose mode does not match the media cannot read it on real
// hardware either, so the two agree whenever the read can succeed.
//
// One spindle, shared by both drives: the phase of a drive nobody is looking
// at is arbitrary anyway. The track is spt equal slots and sector R sits in
// slot R-1 (no interleave/skew; a D88 with an irregular layout is timed as if
// it were regular). The slot boundary is a phase accumulator on clk_rate --
// rps*spt added per clock, a boundary each time it passes clk_rate -- so a
// slot is exactly clk_rate/(rps*spt) clocks with no divider, and the benches
// that run clock_rate=2000 get a proportionally tiny revolution.
//
// Timing rule: a sector is "passed" at the end of its slot. rot_run marks that
// the first target sector's header has gone by (DMA/PIO data may then flow);
// every later boundary is one more physical sector, banked in rot_credit, and
// the engine may finish a sector (S_WAIT exit) only against a credit. So a
// k-sector transfer ends at max(firmware fill, physical end of sector k) --
// the firmware fill runs WHILE the disk turns, never in series with it, and a
// late fill never costs an extra revolution. READ ID finishes at the next
// header. FORMAT TRACK and FDD Turbo keep the old fixed-wait behaviour.
// Within a sector the bytes are not paced one by one: once the header has
// passed the DMA drains at its own speed; only the completion is physical.
wire [7:0]  rot_spt  = media_sectors_per_track[selected_drive[0]];
wire        rot_360  = media_is_1024[selected_drive[0]] || rot_spt == 8'd15;
wire [10:0] rot_inc  = {1'b0, rot_spt, 2'b00} + (rot_360 ? {2'b00, rot_spt, 1'b0} : {3'b000, rot_spt});
// 26 bits of phase cover any clk_rate below 67 MHz (clk_chipset is 42.95);
// 5-bit slots cover every track this controller serves (N=2/3: 8..18 spt).
reg  [25:0] rot_acc;
wire [25:0] rot_sum  = rot_acc + {15'd0, rot_inc};
wire        rot_edge = {2'b00, rot_sum} >= clk_rate;
always @(posedge clk) begin
	if(~rst_n) rot_acc <= 26'd0;
	else       rot_acc <= rot_edge ? rot_sum - clk_rate[25:0] : rot_sum;
end

reg  [4:0] rot_slot;
wire [4:0] rot_slot_inc  = rot_slot + 5'd1;
wire [4:0] rot_slot_next = ({3'b000, rot_slot_inc} >= rot_spt) ? 5'd0 : rot_slot_inc;
always @(posedge clk) begin
	if(~rst_n)        rot_slot <= 5'd0;
	else if(rot_edge) rot_slot <= rot_slot_next;
end

reg  [4:0] rot_target;
reg        rot_run;
reg  [3:0] rot_credit;
wire rot_data_ok = turbo || rot_run;
wire rot_gate    = turbo || |rot_credit || cmd_format_in_progress;
wire rot_take    = state == S_WAIT && !command_wait_counter && |rot_credit && ~cmd_format_in_progress;
always @(posedge clk) begin
	if(~rst_n | sw_reset) begin
		rot_run    <= 1'b0;
		rot_credit <= 4'd0;
	end
	else if(cmd_read_write_ok_at_start) begin
		rot_target <= command[28:24] - 5'd1;
		rot_run    <= 1'b0;
		rot_credit <= 4'd0;
	end
	else if(cmd_read_id_ok_at_start) begin
		rot_run    <= 1'b1;   // any header will do
		rot_credit <= 4'd0;
	end
	else begin
		if(rot_edge && ~rot_run && rot_slot_next == rot_target) rot_run <= 1'b1;
		rot_credit <= rot_credit + {3'd0, rot_edge && rot_run && ~&rot_credit} - {3'd0, rot_take};
	end
end

//------------------------------------------------------------------------------ count logical sector

reg [15:0] mult_a; //sectors per track * heads
always @(posedge clk) begin
	if(~rst_n)                        mult_a <= 16'd0;
	else if(state == S_PREPARE_COUNT) mult_a <= (media_heads[selected_drive[0]] == 2'd2) ? { 7'd0, media_sectors_per_track[selected_drive[0]], 1'b0 } : { 8'b0, media_sectors_per_track[selected_drive[0]] };
	else if(state == S_COUNT_LOGICAL) mult_a <= { mult_a[14:0], 1'b0 };
end

reg [7:0] mult_b; //cylinder
always @(posedge clk) begin
	if(~rst_n)                        mult_b <= 8'd0;
	else if(state == S_PREPARE_COUNT) mult_b <= cylinder[selected_drive[0]];
	else if(state == S_COUNT_LOGICAL) mult_b <= { 1'b0, mult_b[7:1] };
end

reg [15:0] logical_sector;
always @(posedge clk) begin
	if(~rst_n)                                     logical_sector <= 16'd0;
	else if(state == S_PREPARE_COUNT)              logical_sector <= (head[selected_drive[0]] ? {8'd0, media_sectors_per_track[selected_drive[0]]} : 16'd0) + {8'd0, sector[selected_drive[0]]} - 16'd1;
	else if(state == S_COUNT_LOGICAL && mult_b[0]) logical_sector <= logical_sector + mult_a;
end

//------------------------------------------------------------------------------ location

wire increment_only_sector = sector[selected_drive[0]] < eot[selected_drive[0]] && sector[selected_drive[0]] < media_sectors_per_track[selected_drive[0]];
wire increment_cylinder    = ~increment_only_sector && (~cmd_read_write_multitrack || head[selected_drive[0]] == 1'b1);

wire cmd_unit_absent = (NOT_READY_ENDS_COMMAND != 0) && (
	((cmd_recalibrate_start || cmd_read_id_start || cmd_get_status_start) && io_writedata[1]) ||
	(cmd_seek_start && command[1]));

(* ramstyle = "logic" *) reg [7:0] cylinder[2];
always @(posedge clk) begin
	// A reset of the chip does not move the heads (np21w's fdcstatusreset leaves
	// its track register alone), so only rst_n puts them back on track 0.
	if(~rst_n)                                                                                                           begin cylinder[0] <= 8'd0; cylinder[1] <= 8'd0; end
	else if(cmd_read_write_start && (cmd_read_write_incorrect_sector_at_start || cmd_write_and_writeprotected_at_start)) cylinder[selected_drive[0]] <= command[47:40];
	else if(cmd_read_write_ok_at_start)                                                                                  cylinder[selected_drive[0]] <= command[47:40];
	else if(cmd_unit_absent) ;                                                                                           // units 2/3 move nothing
	else if(cmd_recalibrate_start)                                                                                       cylinder[selected_drive[0]] <= 8'd0;
	else if(cmd_seek_start)                                                                                              cylinder[selected_drive[0]] <= io_writedata;
	else if(state == S_UPDATE_SECTOR && increment_cylinder)                                                              cylinder[selected_drive[0]] <= (cylinder[selected_drive[0]] >= media_cylinders[selected_drive[0]])? media_cylinders[selected_drive[0]] - 8'd1 : cylinder[selected_drive[0]] + 8'd1;
end

reg head[2];
always @(posedge clk) begin
	if(~rst_n)                                                                                                           begin head[0] <= 1'd0; head[1] <= 1'd0; end
	else if(cmd_read_write_start && (cmd_read_write_incorrect_sector_at_start || cmd_write_and_writeprotected_at_start)) head[selected_drive[0]] <= command[32];
	else if(cmd_format_track_start && cmd_format_writeprotected_at_start)                                                head[selected_drive[0]] <= command[26];
	else if(cmd_read_write_ok_at_start)                                                                                  head[selected_drive[0]] <= command[32];
	else if(cmd_format_ok_at_start)                                                                                      head[selected_drive[0]] <= command[26];
	else if(cmd_unit_absent) ;
	else if(cmd_get_status_start)                                                                                        head[selected_drive[0]] <= io_writedata[2];
	else if(cmd_seek_start)                                                                                              head[selected_drive[0]] <= command[2];
	else if(cmd_read_id_start)                                                                                           head[selected_drive[0]] <= io_writedata[2];
	else if(state == S_UPDATE_SECTOR && ~increment_only_sector && cmd_read_write_multitrack)                             head[selected_drive[0]] <= ~head[selected_drive[0]];
end

(* ramstyle = "logic" *) reg [7:0] sector[2];
always @(posedge clk) begin
	if(~rst_n | sw_reset)                                                                                                begin sector[0] <= 8'd1; sector[1] <= 8'd1; end
	else if(cmd_read_write_start && (cmd_read_write_incorrect_sector_at_start || cmd_write_and_writeprotected_at_start)) sector[selected_drive[0]] <= command[31:24];
	else if(cmd_read_write_ok_at_start)                                                                                  sector[selected_drive[0]] <= command[31:24];
	else if(state == S_UPDATE_SECTOR && increment_only_sector)                                                           sector[selected_drive[0]] <= sector[selected_drive[0]] + 8'd1;
	else if(state == S_UPDATE_SECTOR && ~increment_only_sector)                                                          sector[selected_drive[0]] <= 8'd1;
	else if(format_id_done && ~format_id_outside)                                                                        sector[selected_drive[0]] <= format_data[15:8];
end

(* ramstyle = "logic" *) reg [7:0] eot[2];
always @(posedge clk) begin
	if(~rst_n | sw_reset)                begin eot[0] <= 8'd0; eot[1] <= 8'd0; end
	else if(cmd_read_write_ok_at_start)  eot[selected_drive[0]] <= (eot_at_start > media_sectors_per_track[selected_drive[0]])? media_sectors_per_track[selected_drive[0]] : eot_at_start;
end

//------------------------------------------------------------------------------ sd

// FORMAT fills each sector with D for the full sector length, as the media
// does (uPD765 writes 128<<N bytes; this image's N is fixed per media), so a
// 2HD sector is 1024 filler bytes, not 512 with a stale tail.
reg [10:0] format_counter;
always @(posedge clk) begin
	if(state != S_SD_FORMAT_WAIT_FOR_FILL) format_counter <= 11'd0;
	else if(fifo_read)                     format_counter <= format_counter + 11'd1;
end
wire format_sector_last = format_counter == sector_len - 11'd1;

reg [15:0] sd_sector;
always @(posedge clk) begin
	if(~rst_n)                  sd_sector <= 16'd0;
	else if(state == S_PREPARE) sd_sector <= (logical_sector >= media_sector_count[selected_drive[0]])? media_sector_count[selected_drive[0]] - 1'd1 : logical_sector;
end

//------------------------------------------------------------------------------ dma

assign dma_writedata = fifo_q;

assign dma_req = ~execute_ndma   && ~dma_has_terminated && dma_irq_enable && ~dma_ack && (
	(cmd_read_normal_in_progress  && ~fifo_empty && rot_data_ok && state == S_WAIT_FOR_EMPTY_READ_FIFO) ||
	(cmd_write_normal_in_progress && ~fifo_full && state == S_WAIT_FOR_FULL_WRITE_FIFO) ||
	(cmd_format_in_progress       && format_data_count < 3'd4 && state == S_WAIT_FOR_FORMAT_INPUT)
);

reg dma_has_terminated;
always @(posedge clk) begin
	if(~rst_n)               dma_has_terminated <= 1'd0;
	else if(state == S_IDLE) dma_has_terminated <= 1'd0;
	else if(dma_tc)          dma_has_terminated <= 1'd1;
end

//------------------------------------------------------------------------------ fifo

// One sector of the mounted media: 512 bytes for every format this file ever
// served, 1024 for a PC-98 2HD. The FIFO itself is twice the largest sector
// so a full 1024 still leaves headroom for the read and write sides to
// overlap -- the same margin the old fixed-1024-deep FIFO gave a 512.
wire [10:0] sector_len = media_is_1024[selected_drive[0]] ? 11'd1024 : 11'd512;

wire [10:0] fifo_count;
wire        fifo_empty;
wire        fifo_full = (fifo_count >= sector_len);
wire [7:0]  fifo_q;

assign dbg_xfer        = {state, fifo_count};
assign dbg_command     = command[71:8];
assign dbg_sector_info = {selected_drive, sd_sector[14:0]};
assign dbg2            = {state, fifo_count, execute_ndma, ndma_irq, &ndma_irq_to,
                          dma_irq_enable, dma_has_terminated,
                          cmd_read_normal_in_progress, cmd_write_normal_in_progress,
                          cmd_format_in_progress, dma_req, irq, busy, in_seek_mode,
                          datareg_ready, transfer_to_cpu, dma_ack};

reg  [7:0] fifo_readdata;
always @(posedge clk) begin
	if(~rst_n)                      fifo_readdata <= 8'b0;
	else if(cmd_format_in_progress) fifo_readdata <= format_filler_byte;
	else                            fifo_readdata <= fifo_q;
end

wire fifo_from_pc = (state == S_WAIT_FOR_FULL_WRITE_FIFO);
wire fifo_to_pc   = (state == S_WAIT_FOR_EMPTY_READ_FIFO);
wire fifo_pc_wr   = ((ndma_write || (~execute_ndma && dma_ack) || (~execute_ndma && dma_has_terminated)) && ~fifo_full);
wire fifo_pc_rd   = (ndma_read || (~execute_ndma && dma_ack));

// The serve side (an mgmt write to 0xF, from the RAM-image server or the
// firmware bridge) is taken ONLY while a fill is actually waiting for it
// and only while the sector still has room. The server pushes exactly
// sector_len bytes per request and re-checks the request bit on its own
// push cycle, so neither term engages in a healthy transfer -- they are the
// backstop that keeps a straggler byte (a beat that raced its command's
// abort, a re-serve of an already-filled sector) from being INSERTED into
// a draining FIFO or piled onto a full one: every path that leaves
// S_SD_READ_WAIT_FOR_DATA either has sector_len bytes buffered (drain) or
// clears the FIFO (S_IDLE), so a push in any other state is by definition
// unwanted and is dropped rather than mixed into the byte stream.
wire fifo_srv_wr = fifo_write && (state == S_SD_READ_WAIT_FOR_DATA) && ~fifo_full;

simple_fifo #(
	.width      (8),
	.widthu     (11)
)
fifo_to_floppy_inst (
	.clk        (clk),
	.rst_n      (rst_n),

	.sclr       (state == S_IDLE),

	.data       (fifo_from_pc ? (execute_ndma ? io_writedata : dma_has_terminated ? 8'h00 : dma_readdata) : mgmt_writedata[7:0]),
	.wrreq      (fifo_from_pc ? fifo_pc_wr : fifo_srv_wr),

	.rdreq      (fifo_to_pc ? fifo_pc_rd : fifo_read),
	.q          (fifo_q),

	.empty      (fifo_empty),
	.full       (),             // fifo_full is sector_len-based (above)
	.usedw      (fifo_count)
);

//------------------------------------------------------------------------------

endmodule
