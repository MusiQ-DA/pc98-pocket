//
// sdram_shim — wraps sdram_mp in the request/flag handshake RAM.sv speaks.
//
// RAM.sv uses a level-request / pulse-flag protocol for one word at a time,
// which is a subset of what sdram_mp does. The mapping is:
//
//   write_request/read_request  ->  p_req + p_we, one word (p_len = 0)
//   write_flag / read_flag      ->  held while the transaction is in flight
//   idle                        ->  "a command can be accepted now", low
//                                   during refresh
//   data_out                    ->  latched from p_rdata on p_rvalid
//
// `enable_refresh` is ignored: sdram_mp refreshes on its own interval counter
// rather than being told when the bus is quiet. `refresh_mode` still has to be
// reported, because RAM.sv drops access_ready when a command collides with a
// refresh.
//
// Clocking: this runs the controller at whatever `sdram_clock` the chipset
// supplies (clk_chipset, 42.95 MHz) rather than at clk_core.
//
// SPDX-License-Identifier: GPL-3.0-or-later
//

`default_nettype none

module sdram_shim #(
    // Published so the port list can use them; the internals below re-derive
    // the same values as localparams.
    parameter int ADDR_BITS_PUB    = 24,
    parameter int LEN_BITS_PUB     = 4,
    parameter int MASK_BITS_PUB    = sdram_data_width/8,
    parameter int sdram_col_width  = 9,
    parameter int sdram_row_width  = 13,
    parameter int sdram_bank_width = 2,
    parameter int sdram_data_width = 16,
    // Timing in sdram_clock cycles. Defaults suit 42.95 MHz (23.3 ns); they are
    // deliberately loose, since one wait state costs nothing at one word per
    // transaction.
    parameter int T_RCD            = 2,
    parameter int T_RP             = 2,
    parameter int T_WR             = 2,
    parameter int T_RFC            = 4,
    // Back to CL=2. CL=3 was tried (testB22) on the theory that it would buy a
    // clock of read margin; STA did not move (-2.357 vs -2.408) and neither did
    // the hardware. It was the wrong lever: the constraint measures the pin-to-
    // pin relationship between the part launching data and the FPGA capturing
    // it, and CL changes when the data comes out, not how it is caught.
    parameter int CAS_LATENCY      = 2,
    parameter int INIT_NOP         = 10000,  // 233 us: the SDRAM's own init wait
    parameter int REFRESH_INT      = 288     // <= 7.8 us at 42.95 MHz, with
                                             // headroom for a 16-beat burst
                                             // in flight when the timer dues
                                             // (wait ~36 -> 324 < 335 spec)
) (
    input  wire                               sdram_clock,
    input  wire                               sdram_reset,

    input  wire  [sdram_col_width
                  + sdram_row_width
                  + sdram_bank_width-1:0]     address,
    input  wire  [sdram_col_width-1:0]        access_num,
    input  wire  [sdram_data_width-1:0]       data_in,
    output logic [sdram_data_width-1:0]       data_out,
    // The second word of a two-word access on this port. RAM.sv stores ONE
    // GUEST BYTE PER 16-BIT SDRAM WORD (access_data_in is {8'h00, byte} and
    // the write mask is all-ones), so the guest's byte N and byte N+1 are
    // consecutive SDRAM WORDS. That makes a V30 word access one burst of two
    // rather than two transactions: one arbitration, one ACTIVATE, one extra
    // column clock. access_num picks the shape -- 1 or 2, nothing else -- and
    // these two carry the second word in each direction.
    //
    // A two-word read lands beat by beat: the first word is the addressed
    // byte, the second its odd half. RAM.sv only asks for two words when
    // word_access is up -- a guest word at an address the SDRAM serves.
    input  wire  [sdram_data_width-1:0]       data_in_hi,
    output logic [sdram_data_width-1:0]       data_out_hi,
    // Port A's write byte lanes, one mask per burst beat (beat 0 = the
    // addressed word, beat 1 = its word-access twin), active high. A
    // THREE-word port-A write is an interleaved GVRAM word (RAM.sv
    // wr_words_*: offsets n and n+1 of one plane are words W and W+2):
    // its middle beat belongs to the other plane pair and is always
    // written with every lane closed; beat 2 takes a_wmask1 and the
    // data_in_hi word. The
    // interleaved GVRAM packs TWO guest bytes per SDRAM word (plane pair
    // B:R / G:E), so a byte write must mask the lane it does not own --
    // the neighbour plane's byte lives there. Held for the whole
    // transaction like data_in; sampled at the WRITE beats via the same
    // p_wcnt select the write data uses. Full mask (all ones) gives the
    // old behaviour: main RAM stores one guest byte per word with the
    // spare lane zero-filled and writes it whole.
    input  wire  [MASK_BITS_PUB-1:0]          a_wmask0,
    input  wire  [MASK_BITS_PUB-1:0]          a_wmask1,
    // Per-beat read taps for the prefetch engine: a_rvalid pulses the cycle
    // AFTER each p_rvalid, so a_beat already holds that beat's word. Only
    // port A produces them; a burst's beats arrive in address order.
    output logic                              a_rvalid,
    output logic [sdram_data_width-1:0]       a_beat,
    input  wire                               write_request,
    input  wire                               read_request,
    input  wire                               enable_refresh,
    output logic                              write_flag,
    output logic                              read_flag,
    output logic                              refresh_mode,
    output logic                              idle,

    output logic [sdram_row_width-1:0]        sdram_address,
    output logic                              sdram_cke,
    output logic                              sdram_cs,
    output logic                              sdram_ras,
    output logic                              sdram_cas,
    output logic                              sdram_we,
    output logic [sdram_bank_width-1:0]       sdram_ba,
    // The DQM the controller derived from the granted port's p_wmask. This
    // used to be discarded and the pins driven "always open" from RAM.sv's
    // state outputs -- harmless while every write was a full 16-bit word,
    // wrong the moment the interleave packed two guest bytes per word.
    output logic [MASK_BITS_PUB-1:0]          sdram_dqm,
    input  wire  [sdram_data_width-1:0]       sdram_dq_in,
    output logic [sdram_data_width-1:0]       sdram_dq_out,
    output logic                              sdram_dq_io,

    // ---------------------------------------------------------------- port B
    //
    // A second, read-only master, for the video side's font fetch. This is
    // what sdram_mp being multi-port was for: FONT.ROM is 282 KB against about
    // 202 KB of free M10K, so it lives in SDRAM and glyphs are read while the
    // picture is drawn.
    //
    // The controller is instanced with two ports on BOTH machines rather than
    // conditionally, because making the port count depend on a macro makes
    // every signal width depend on it too. Tie b_req low if unused: the
    // round-robin never grants it, and the guest path behaves as it did.
    input  wire                               b_req,      /* tie low if unused */
    input  wire  [ADDR_BITS_PUB-1:0]          b_addr,
    input  wire  [LEN_BITS_PUB-1:0]           b_len,
    output logic                              b_ack,
    output logic                              b_rvalid,
    output logic [sdram_data_width-1:0]       b_rdata,
    output logic                              b_done,

    // ---------------------------------------------------------------- port C
    //
    // The character generator window, which the guest reads glyphs through. It
    // is idle almost all the time -- one prefetch per character the guest asks
    // for -- so it gets a port of its own rather than a priority scheme against
    // the row buffer, which runs for the whole visible frame.
    input  wire                               c_req,
    input  wire  [ADDR_BITS_PUB-1:0]          c_addr,
    input  wire  [LEN_BITS_PUB-1:0]           c_len,
    output logic                              c_ack,
    output logic                              c_rvalid,
    output logic [sdram_data_width-1:0]       c_rdata,
    output logic                              c_done,

    // ---------------------------------------------------------------- port D
    //
    // The graphics plane's display fetch: twenty sixteen-word bursts per
    // scanline, four planes of eighty bytes each. Like C it is read-only; the
    // round robin inside sdram_mp shares the line time with the row buffer's
    // five bursts and the guest's traffic.
    input  wire                               d_req,
    input  wire  [ADDR_BITS_PUB-1:0]          d_addr,
    input  wire  [LEN_BITS_PUB-1:0]           d_len,
    output logic                              d_ack,
    output logic                              d_rvalid,
    output logic [sdram_data_width-1:0]       d_rdata,
    output logic                              d_done,

    // ---------------------------------------------------------------- port E
    //
    // pc98_fdd_ramimg's carve-out access: single-word writes while a JTAG upload
    // fills the image, sixteen-word read bursts while it serves sectors.
    // Unlike B/C/D this port writes, so it carries wdata -- held stable for
    // the whole transaction, because sdram_mp samples p_wdata at each WRITE
    // beat rather than at grant time.
    input  wire                               e_req,      /* tie low if unused */
    input  wire                               e_we,
    input  wire  [ADDR_BITS_PUB-1:0]          e_addr,
    input  wire  [LEN_BITS_PUB-1:0]           e_len,
    input  wire  [sdram_data_width-1:0]       e_wdata,
    output logic                              e_ack,
    output logic                              e_rvalid,
    output logic [sdram_data_width-1:0]       e_rdata,
    output logic                              e_done,

    // ---------------------------------------------------------------- port F
    //
    // The CPU's line cache (z86_cache): line fills as bursts of up to sixteen
    // words, and write-through stores of one or two words. Like E it writes,
    // and its payload is held for the whole transaction; f_wdata1 is the
    // second word of a two-word store -- nothing longer is ever written, so
    // the p_wcnt select below needs only the two. The caller keeps a burst
    // inside one 512-word column.
    input  wire                               f_req,      /* tie low if unused */
    input  wire                               f_we,
    input  wire  [ADDR_BITS_PUB-1:0]          f_addr,
    input  wire  [LEN_BITS_PUB-1:0]           f_len,
    input  wire  [sdram_data_width-1:0]       f_wdata0,
    input  wire  [sdram_data_width-1:0]       f_wdata1,
    output logic                              f_ack,
    output logic                              f_rvalid,
    output logic [sdram_data_width-1:0]       f_rdata,
    output logic                              f_done,
    output logic [4:0]                        f_wcnt,     // p_wcnt: the word a port-F burst wants
                                                          // (and a port-G one: one counter, one grant)

    // ---------------------------------------------------------------- port G
    //
    // The GRCG RMW line buffer (pc98_gvram_seq): one plane's 16-byte line
    // as one sixteen-word burst -- the fill (read) and the write-back
    // (write, data served by word on f_wcnt like port F's). Graphics VRAM
    // is never cached, so nothing snoops it.
    input  wire                               g_req,      /* tie low if unused */
    input  wire                               g_we,
    output logic                              g_rvalid,
    output logic [sdram_data_width-1:0]       g_rdata,
    input  wire  [ADDR_BITS_PUB-1:0]          g_addr,
    input  wire  [LEN_BITS_PUB-1:0]           g_len,
    input  wire  [sdram_data_width-1:0]       g_wdata,
    // Port G's write lanes, consumed combinationally per WRITE beat (the
    // caller sees the beat index on f_wcnt and drives this like g_wdata).
    // Full mask keeps the old whole-word write-back.
    input  wire  [MASK_BITS_PUB-1:0]          g_wmask,
    output logic                              g_ack,
    output logic                              g_done,

    // Port A write-commit snoop, for the cache to invalidate against: a_wr_v
    // pulses for the one cycle in which a guest/DMA/loader write on port A
    // has completed in the SDRAM, with that write's word address and length
    // (words - 1: 0 or 1, port A writes a byte or a V30 word). addr_r/len_r
    // are frozen while busy, so the pair is valid alongside the pulse. Port
    // E (the floppy carve-out, never cached) is not snooped.
    output logic                              a_wr_v,
    output logic [ADDR_BITS_PUB-1:0]          a_wr_addr,
    output logic [LEN_BITS_PUB-1:0]           a_wr_len,
    // JTAG probe (PC98_JTAG): the wedge tap's port-A / controller view.
    //   [39:32] a_req_age  -- clk cycles req has waited for a grant
    //                         (saturates 0xFF; the round-robin grants port A
    //                         within ~a refresh + one 16-beat burst, so a
    //                         pegged counter means starvation or a lost req)
    //   [31:24] a_busy_age -- clk cycles the taken transaction has run
    //                         without p_done (saturates; a normal word is
    //                         ~10-40 clk incl. refresh)
    //   [23:18] mp_req     -- the six live p_req lines, {F,E,D,C,B,A}
    //   [17:4]  mp dbg     -- sdram_mp's {state[3:0], rr_ptr[2:0],
    //                         refresh_due, pre_guard!=0, stat_idle, have_req,
    //                         grant[2:0]}
    //   [3] busy [2] req [1] we_r -- the port-A handshake registers
    //   [0] 0
    // Registered at the core_top boundary into the frozen wedge snapshot
    // (probe slots 0xA2/0xA3).
    output logic [39:0]                       dbg_w
);

    localparam int ADDR_BITS = sdram_col_width + sdram_row_width + sdram_bank_width;
    localparam int MASK_BITS = sdram_data_width/8;

    // Port A's caller only ever asks for one word at a time, so it never bursts and
    // its address never has to be checked against a column boundary. BURST_MAX
    // is 16 for port B: a glyph is sixteen bytes and RAM.sv stores one byte per
    // word, so that is one transaction instead of sixteen.
    localparam int BURST_MAX = 16;
    localparam int LEN_BITS  = (BURST_MAX > 1) ? $clog2(BURST_MAX) : 1;
    localparam int PORTS     = 7;

    // sdram_mp schedules its own refresh and has no cs pin: the SDRAM's chip
    // select is permanently asserted.
    wire _unused_refresh = enable_refresh;
    assign sdram_cs = 1'b0;

    logic        req, we_r, busy;
    logic [ADDR_BITS-1:0] addr_r;
    logic [LEN_BITS-1:0]  len_r;      // words - 1, latched with the request
    logic [LEN_BITS-1:0]  rbeat;      // which word of the burst is next
    logic [sdram_data_width-1:0] wdata_r, wdata_hi_r;
    logic        p_ack, p_done, p_rvalid, stat_idle, stat_refresh;
    logic [sdram_data_width-1:0] p_rdata;
    logic        mp_rvalid;
    logic [sdram_data_width-1:0] mp_rdata;

    // Request latch, shared by both far ends. Two different clocks apply here:
    // the request fields are captured the first cycle the requester is seen --
    // not when the far end can accept a command -- because req stays up until
    // p_ack and early capture costs nothing downstream. The write payload is
    // the opposite: data_in is RAM.sv's latch_data, a registered follower of
    // internal_data_bus, so on the request's first cycle it is still the
    // PREVIOUS byte. It is therefore resampled for the whole transaction and
    // frozen at p_done. The byte is guaranteed on the bus for the duration:
    // CPU and loader writes hold it until ready, and ready only rises from
    // COMPLETE_RAM_RW -- after p_done; a µPD71071 DMA write drops its strobe
    // at S4 but the FDC's byte stays driven on data_bus_out until the next
    // beat, dozens of clocks past any plausible commit. Sampled live at the
    // WRITE command instead -- which is what a single-port controller got away
    // with by never queueing behind other ports -- a delayed grant committed whatever
    // the bus had moved on to, and the sector image landed shifted.
    always_ff @(posedge sdram_clock or posedge sdram_reset) begin
        if (sdram_reset) begin
            req         <= 1'b0;
            we_r        <= 1'b0;
            busy        <= 1'b0;
            addr_r      <= '0;
            len_r       <= '0;
            rbeat       <= 1'b0;
            wdata_r     <= '0;
            wdata_hi_r  <= '0;
            data_out    <= '0;
            data_out_hi <= '0;
            a_rvalid    <= 1'b0;
            a_beat      <= '0;
        end else begin
            if (busy && we_r) begin
                wdata_r    <= data_in;
                wdata_hi_r <= data_in_hi;
            end
            // Read beats arrive in address order: the first belongs to the
            // addressed byte and the second to the odd half. rbeat saturates
            // at the burst's last index instead of toggling, so on a longer
            // burst (a bridge fill-on-miss read) data_out/data_out_hi stay
            // pinned on beats 0/1 -- the guest's own bytes -- while the
            // a_beat stream carries every word for the window append.
            if (p_rvalid) begin
                if (rbeat == LEN_BITS'(0))      data_out    <= p_rdata;
                else if (rbeat == LEN_BITS'(1)) data_out_hi <= p_rdata;
                if (rbeat != len_r)             rbeat       <= rbeat + 1'b1;
            end
            // One-beat-delayed view for prefetch captures: at a_rvalid's
            // cycle, a_beat and data_out/data_out_hi are all settled.
            a_rvalid <= p_rvalid;
            if (p_rvalid) a_beat <= p_rdata;

            if (!busy) begin
                if (write_request || read_request) begin
                    req        <= 1'b1;
                    we_r       <= write_request;
                    addr_r     <= address[ADDR_BITS-1:0];
                    // One to BURST_MAX words now: prefetch reads ask for the
                    // whole run and clamp at the port's ceiling. The burst
                    // must still fit inside one column -- the caller keeps it
                    // below the 512-word boundary by construction.
                    len_r  <= (access_num > sdram_col_width'(BURST_MAX))
                            ? LEN_BITS'(BURST_MAX - 1)
                            : (access_num == '0) ? '0
                            : LEN_BITS'(access_num - 1'b1);
                    rbeat  <= 1'b0;
                    busy   <= 1'b1;
                end
            end else begin
                if (p_ack)  req  <= 1'b0;
                if (p_done) busy <= 1'b0;
            end
        end
    end

    // The flag rises for the duration of the access and drops when the word
    // has landed; RAM.sv's state machine edges on both transitions.
    assign write_flag   = busy &  we_r;
    assign read_flag    = busy & ~we_r;
    // idle means "the controller can take a command now" and is low during
    // refresh. RAM.sv latches access_ready from it.
    //
    // ...and it matters far more than "matching" suggests. RAM.sv's CPU-facing
    // ready is OPEN LOOP:
    //
    //     else if (state == IDLE) access_ready <= idle;
    //
    // taken in the very cycle the command appears, and then held. Nothing waits
    // for the access to finish. What protects the CPU is only the length of
    // its bus cycle: it asserts MEMR in T2 and latches at the end of T3, one CPU
    // clock later, which at 4.77 MHz is nine chipset cycles. A controller that
    // answers in five fits; sdram_mp answers in ten, so it does not, and the CPU
    // latches the PREVIOUS access's byte every single time (tb_cpu_timing:
    // 64/64 wrong on CPU timing, 0/64 when the same reads wait for completion).
    // That is the whole bisection: every testbench passed because every
    // testbench waited.
    //
    // Dropping idle in the same cycle the request is seen turns that open loop
    // into a real handshake. access_ready latches 0 at the start of the access,
    // holds 0 through RAM_READ_1/2, and only returns in COMPLETE_RAM_RW, so the
    // CPU inserts wait states until the data is genuinely there. Correctness
    // then does not depend on the controller being fast enough -- which matters,
    // because bursts and extra ports will only make it slower.
    //
    // Safe against RAM.sv's other users of idle: initilized_sdram latches on the
    // first idle, long before any command, and the WAIT state is only entered
    // after the command has dropped.
    assign idle         = stat_idle & ~busy & ~(write_request | read_request);
    // RAM.sv's only mechanism for "the controller cannot serve you yet" is:
    //
    //     else if ((read_command) && (refresh_mode)) access_ready <= 1'b0;
    //
    // and unlike the IDLE-cycle latch above, that branch fires in ANY state, so
    // it does not depend on which value of RAM.sv's `state` the access_ready
    // block happens to see (RAM.sv assigns state with a BLOCKING assignment
    // inside always_ff, so that ordering is not even well defined in
    // simulation). Holding it through the transaction makes the CPU insert
    // wait states until COMPLETE_RAM_RW puts access_ready back up -- a real
    // handshake instead of a race against the bus-cycle length.
    //
    // It is a small lie -- we are busy, not refreshing -- but refresh_mode has
    // exactly one consumer in RAM.sv and this is what it is for.
    assign refresh_mode = stat_refresh | busy;

    // Far end: sdram_mp, the six-port controller.
    // ---------------------------------------------------------------------
    logic init_done;

    // Port A is the guest (the request/flag handshake, one word at a time),
    // port B the font fetch, C the CG window, D the display fetch, E the
    // RAM-image floppy server, and F the CPU cache. Packed so the widths
    // follow the controller's parameters.
    wire [PORTS-1:0] mp_req  = {g_req, f_req,  e_req,  d_req, c_req, b_req, req};
    wire [PORTS-1:0] mp_we   = {g_we,  f_we,   e_we,   1'b0,  1'b0,  1'b0, we_r};
    wire [PORTS-1:0][ADDR_BITS-1:0] mp_addr  = {g_addr, f_addr, e_addr, d_addr, c_addr,
                                                b_addr, addr_r};
    wire [PORTS-1:0][LEN_BITS-1:0]  mp_len   = {g_len,  f_len,  e_len,  d_len,  c_len,
                                                b_len,  len_r};
    // sdram_mp publishes the index of the word it wants in p_wcnt and consumes
    // p_wdata combinationally, so a two-word write is just this select. Ports
    // B, C and D are read-only; port E's write data is held by pc98_fdd_ramimg for
    // the whole transaction, which is what the combinational consume needs,
    // and port F's two words are held by the cache the same way.
    wire [LEN_BITS-1:0] mp_wcnt;
    wire [PORTS-1:0][sdram_data_width-1:0] mp_wdata =
        {g_wdata,
         (mp_wcnt == LEN_BITS'(0)) ? f_wdata0 : f_wdata1,
         e_wdata, {sdram_data_width{1'b0}}, {sdram_data_width{1'b0}},
         {sdram_data_width{1'b0}},
         (mp_wcnt == LEN_BITS'(0)) ? wdata_r : wdata_hi_r};
    wire [PORTS-1:0][MASK_BITS-1:0] mp_wmask =
         {g_wmask,
          {MASK_BITS{1'b1}}, {MASK_BITS{1'b1}}, {MASK_BITS{1'b1}},
          {MASK_BITS{1'b1}}, {MASK_BITS{1'b1}},
          (mp_wcnt == LEN_BITS'(0)) ? a_wmask0
        : ((len_r == LEN_BITS'(2)) && (mp_wcnt == LEN_BITS'(1)))
                                     ? {MASK_BITS{1'b0}} : a_wmask1};
    wire [PORTS-1:0] mp_ack, mp_done;
    wire [$clog2(PORTS)-1:0] mp_grant;

    assign p_ack    = mp_ack[0];
    assign p_done   = mp_done[0];
    assign b_ack    = mp_ack[1];
    assign b_done   = mp_done[1];
    assign c_ack    = mp_ack[2];
    assign c_done   = mp_done[2];
    assign d_ack    = mp_ack[3];
    assign d_done   = mp_done[3];
    assign e_ack    = mp_ack[4];
    assign e_done   = mp_done[4];
    assign f_ack    = mp_ack[5];
    assign f_done   = mp_done[5];
    assign f_wcnt   = 5'(mp_wcnt);
    assign g_ack    = mp_ack[6];
    assign g_done   = mp_done[6];
    // Read data is tagged with the owning port, so each master sees only its own.
    assign p_rvalid = mp_rvalid & (mp_grant == 3'd0);
    assign b_rvalid = mp_rvalid & (mp_grant == 3'd1);
    assign c_rvalid = mp_rvalid & (mp_grant == 3'd2);
    assign d_rvalid = mp_rvalid & (mp_grant == 3'd3);
    assign e_rvalid = mp_rvalid & (mp_grant == 3'd4);
    assign f_rvalid = mp_rvalid & (mp_grant == 3'd5);
    assign g_rvalid = mp_rvalid & (mp_grant == 3'd6);
    assign p_rdata  = mp_rdata;
    assign b_rdata  = mp_rdata;
    assign c_rdata  = mp_rdata;
    assign d_rdata  = mp_rdata;
    assign e_rdata  = mp_rdata;
    assign f_rdata  = mp_rdata;
    assign g_rdata  = mp_rdata;

    // p_done[0] is a registered one-cycle pulse; we_r/addr_r/len_r only move
    // when !busy, and busy drops on the same edge p_done is seen, so all three
    // still describe the finished write in the pulse's cycle.
    // Port A write commits (guest, DMA, loader), for the cache to snoop:
    // one-cycle pulse, SDRAM word address, words - 1.
    assign a_wr_v    = mp_done[0] & we_r;
    assign a_wr_addr = ADDR_BITS_PUB'(addr_r);
    assign a_wr_len  = LEN_BITS_PUB'(len_r);

    // Port-A stall ages for the wedge tap: a_req_age counts an un-granted
    // request's wait, a_busy_age an in-flight transaction without p_done.
    // Both saturate rather than wrap, so a wedged read shows 0xFF forever
    // while a healthy machine never leaves single digits.
    logic [7:0] a_req_age, a_busy_age;
    always_ff @(posedge sdram_clock or posedge sdram_reset) begin
        if (sdram_reset) begin
            a_req_age  <= 8'd0;
            a_busy_age <= 8'd0;
        end else begin
            if (!req | p_ack)
                a_req_age <= 8'd0;
            else if (a_req_age != 8'hFF)
                a_req_age <= a_req_age + 8'd1;
            if (!busy | p_done)
                a_busy_age <= 8'd0;
            else if (a_busy_age != 8'hFF)
                a_busy_age <= a_busy_age + 8'd1;
        end
    end

    logic [13:0] mp_dbg;
    assign dbg_w = {a_req_age, a_busy_age, mp_req[5:0], mp_dbg,
                    busy, req, we_r, 1'b0};

    sdram_mp #(
        .PORTS       (PORTS),
        .ROW_BITS    (sdram_row_width),
        .COL_BITS    (sdram_col_width),
        .BANK_BITS   (sdram_bank_width),
        .DQ_BITS     (sdram_data_width),
        .BURST_MAX   (BURST_MAX),
        .CAS_LATENCY (CAS_LATENCY),
        .T_RCD       (T_RCD),
        .T_RP        (T_RP),
        .T_WR        (T_WR),
        .T_RFC       (T_RFC),
        .INIT_NOP    (INIT_NOP),
        .REFRESH_INT (REFRESH_INT)
    ) u_mp (
        .clk          (sdram_clock),
        .rst          (sdram_reset),
        .p_req        (mp_req),
        .p_we         (mp_we),
        .p_addr       (mp_addr),
        .p_len        (mp_len),
        .p_ack        (mp_ack),
        .p_wcnt       (mp_wcnt),
        .p_wdata      (mp_wdata),
        .p_wmask      (mp_wmask),
        .grant        (mp_grant),
        .p_rvalid     (mp_rvalid),
        .p_rdata      (mp_rdata),
        .p_done       (mp_done),
        .init_done    (init_done),
        .stat_idle    (stat_idle),
        .stat_refresh (stat_refresh),
        .dbg          (mp_dbg),
        .sdram_a      (sdram_address),
        .sdram_ba     (sdram_ba),
        .sdram_cke    (sdram_cke),
        .sdram_ras_n  (sdram_ras),
        .sdram_cas_n  (sdram_cas),
        .sdram_we_n   (sdram_we),
        .sdram_dqm    (sdram_dqm),
        .sdram_dq_in  (sdram_dq_in),
        .sdram_dq_out (sdram_dq_out),
        .sdram_dq_io  (sdram_dq_io)
    );

    wire _unused_init_done = init_done;

endmodule

`default_nettype wire
