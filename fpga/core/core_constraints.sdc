#
# user core constraints
#
# Asynchronous clock-domain groups. Clocks within a group are related and timed
# normally; paths between groups are cut (their crossings are handled in RTL).
#
#   pll (system):   [0] clk_chipset 42.95   [1] open               [2] clk_sdram_ph 42.95@180
#                   [3] clk_28_636          [4] open               [5] open
#   pll_video_pc98: [0] clk_pc98_dot 21.05  [1] clk_pc98_dot_90     (raster clock, clk_pix)
#   audio_pll:   [0] audio_mclk 12.288   [1] audio_sclk 3.072
#   APF / bridge:   clk_74a, clk_74b, bridge_spiclk
#
# One VCO feeds the chipset and SDRAM-phase clocks, so they are mutually synchronous
# and timed as a single group. The raster clock (clk_pix) comes from its own PLL
# (u_pll_pc98), which is why it is a separate group below. The cut boundaries are
# the inherent Pocket bridge clocks, the audio PLL, and the gated softcore clock
# (clk_pico).
#
# PicoRV32 softcore clock: clk_chipset (42.95 MHz) gated to one pulse in six (~7.16 MHz),
# from softcpu_subsystem.sv. A generated clock of clk_chipset, kept in its group so the
# clk_pico <-> clk_chipset crossings are timed rather than cut.
create_generated_clock -name clk_pico -divide_by 6 \
 -source [get_pins {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] \
 [get_nets {core_top:ic|softcpu_subsystem:u_softcpu|clk_pico}]

set_clock_groups -asynchronous \
 -group { \
   ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|pll|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|pll|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|pll|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|pll|altera_pll_i|general[4].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|pll|altera_pll_i|general[5].gpll~PLL_OUTPUT_COUNTER|divclk \
   clk_pico } \
 -group { \
   ic|audio_mixer|audio_pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|audio_mixer|audio_pll|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk } \
 -group { \
   ic|u_pll_pc98|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk \
   ic|u_pll_pc98|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk } \
 -group { clk_74a } \
 -group { clk_74b } \
 -group { bridge_spiclk }

# u_pll_pc98 (clk_pix / clk_pix_90, refclk clk_74b) is a second PLL and so
# asynchronous to every other domain -- it belonged in the group list from the
# start. Without it the 129k chipset->pixel crossings were timed as
# synchronous, reported -80 ns of setup slack, and sat on the Fitter's
# impossible-goal pile exactly like the unconstrained SDRAM pins once did.
# The crossings that matter are already handled in RTL (synch_3 on the OSD
# config, the video pipeline's own staging for pixel data).

# clk_pico holds each value six clk_chipset cycles, so the clk_pico -> clk_chipset crossing
# has a six-cycle window (the reverse captures on clk_pico, so one cycle already suffices).
set_multicycle_path -setup -end 6 \
 -from [get_clocks clk_pico] \
 -to   [get_clocks {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
set_multicycle_path -hold -end 5 \
 -from [get_clocks clk_pico] \
 -to   [get_clocks {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]

# ---------------------------------------------------------------------------
# SDRAM I/O TIMING  (added 2026-09-07, testB7)
# ---------------------------------------------------------------------------
# WHY THIS EXISTS. Until this block, EVERY dram_* pin was unconstrained. Proof,
# from build/artifact_54/ap_core.sta.rpt (the testB6 build):
#
#   Unconstrained Input Ports:   dram_dq[*]  "No input delay ... found"
#   Unconstrained Output Ports:  dram_a[*] dram_ba[*] dram_dqm[*] dram_clk
#                                dram_ras_n dram_cas_n dram_we_n dram_dq[*]
#
# So the SDRAM interface had ZERO analysed timing paths. Three consequences,
# and they are exactly the bug we spent three hardware builds chasing:
#
#   * the Fitter had no timing goal for these pins and placed the registers
#     that drive them wherever it liked;
#   * STA's "worst-case slack" was SILENT about the SDRAM, not clean -- every
#     "all green" report in this bisection said nothing at all about it;
#   * placement therefore changed with every recompile, so the interface was
#     marginal in a way that varied BUILD TO BUILD and that no simulation can
#     reproduce. That is the "all sims pass, hardware is black" signature.
#
# The fit-lottery shows up in the reports as well. Ranking the six bisection
# builds by the video-domain (general[3], now clk_pc98_dot) total negative slack -- a proxy for how
# hard the Fitter was struggling -- separates them perfectly by hardware result:
#
#   #49 testB3 pure KF     BOOTS   -1.30      #46 testB2 mp   black  -5.26
#   #51 testB4 KF far end  BOOTS   -1.07      #53 testB5 mp   black  -3.89
#                                             #54 testB6 mp   black  -6.35
#
# and it is not a size effect: testB4, the best-scoring build, is also the
# LARGEST (12,233 ALMs vs 12,170 for testB6).
#
# The numbers below are board+chip properties (SDRAM tAC/tOH/tSU/tHD plus trace
# flight), taken from the sibling Pocket core that runs this same part on this
# same board (../MacLC_MiSTer-derived src/fpga/core/core_constraints.sdc).
# They are not frequency dependent, so they carry over to 42.95 MHz unchanged.
#
# NOT ported: that core's `set_multicycle_path -from <chip clk> -setup -end 2`.
# It is correct for ITS controller and WRONG for ours. dram_clk here is
# clk_chipset inverted, so the part launches read data on our falling edge and
# the controller captures it on the very NEXT rising edge -- a genuine
# single-cycle transfer with a half-period (11.64 ns) window. Crediting two
# periods would hide a real violation, which is the trap this file exists to
# avoid. If these paths fail, fix the pipelining, do not relax the check.
#
# general[0] = clk_chipset 42.95      -- the controller clock
# general[2] = clk_sdram_ph 42.95@180 -- drives the dram_clk pin
#
# Both are already in the same clock group above, which is what makes the
# launch->chip relationship exist at all. Listing them as asynchronous would
# cut every path here and silently turn this whole block into a no-op.
#
# VERIFY AFTER ANY CHANGE HERE with scripts/check_sdram_paths.tcl (wired into
# CI). A healthy slack number with no paths behind it means nothing.

set dram_cont_clk "ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk"
set dram_chip_clk "ic|pll|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk"

# Read path: data launched by the SDRAM, relative to the clock the SDRAM sees.
# -max = tAC + max trace flight; -min = tOH + min trace flight.
# -add_delay on the SECOND of each min/max pair is required: without it Quartus
# REPLACES the previous delay on the port instead of adding to it.
#
# ★ 2026-09-07, CALIBRATED AGAINST THE BOOTING REFERENCE. The sibling core's
# 5.9 ns was tried first and is too pessimistic here. Proof: run#59 built pure
# the first controller that booted this board -- against these constraints and it missed
# the 5.9 ns read path by 2.357 ns, essentially the same as sdram_mp's 2.408.
# A constraint that the known-good configuration cannot meet is not measuring
# the interface, it is just miscalibrated, and an unreachable goal also makes
# the Fitter give up ground elsewhere (the video domain went -0.386 -> -0.905
# between #57 and #58).
#
# 5.9 - 2.357 = 3.54 ns is an upper bound on the real tAC + flight that this
# interface achieves. 3.5 was tried on that reasoning in run#60 and WITHDRAWN:
# relaxing the input delay should only ever help setup, but the chipset domain
# went from -2.408 / TNS -17.914 (run#58, -max 5.9) to -5.222 / TNS -31.923,
# with roughly twice as many failing endpoints. Whatever the Fitter did with
# the slack it was handed, it did not spend it here, and the net result was
# worse. Do not re-apply the number without understanding that first.
#
# Back to 5.9 -- the value the hardware build that finally produced a POST beep
# (testB7b / run#58) was built with, and the value the earlier controller was
# measured against, so the two stay comparable.
set_input_delay -clock $dram_chip_clk -reference_pin [get_ports {dram_clk}] \
    -max 5.9 [get_ports {dram_dq[*]}]
set_input_delay -clock $dram_chip_clk -reference_pin [get_ports {dram_clk}] \
    -min 0.9 -add_delay [get_ports {dram_dq[*]}]

# Write/command path: -max = chip tSU + max flight, -min = -(chip tHD + min
# flight). dram_dq* and dram_dqm* are included because this core does SDRAM
# writes; leaving them out would repeat the same mistake on the write side.
set_output_delay -clock $dram_chip_clk -reference_pin [get_ports {dram_clk}] \
    -max 2.0 [get_ports {dram_cke dram_a[*] dram_ba[*] dram_dqm[*] dram_dq[*] \
                         dram_ras_n dram_cas_n dram_we_n}]
set_output_delay -clock $dram_chip_clk -reference_pin [get_ports {dram_clk}] \
    -min -1.0 -add_delay [get_ports {dram_cke dram_a[*] dram_ba[*] dram_dqm[*] dram_dq[*] \
                                     dram_ras_n dram_cas_n dram_we_n}]

# ---------------------------------------------------------------------------
# CE-PACED LOGIC (added 2026-09-20, the derail hunt)
# ---------------------------------------------------------------------------
# WHY THIS EXISTS. Two big register banks advance on clock-enables, not on
# every clk_chipset edge, and the SDC never told the tool. STA timed them
# single-cycle, the Fitter chased an impossible goal, and the placement
# pressure displaced everything else -- the same mechanism the SDRAM block
# above documents (the fit lottery: unconstrained paths pull placement,
# build-to-build, in ways simulation cannot see). The metal-only derail --
# every boot to the same address, every simulable path clean, the ROM copy
# byte-perfect -- has exactly that signature.
#
# The honest pacing:
#
#  * The i8253's counters decrement on count_edge -- a detected edge of the
#    2.4576 MHz timer_clock, which the phase accumulator in PERIPHERALS
#    toggles at 4.9152 MHz. 42.954545/4.9152 = 8.74, so consecutive
#    count_edges land 8 or 9 clk_chipset cycles apart, and BOTH count and
#    counter_out only change on those edges (i8253_Counter.sv: "Update
#    Count" and "Output" blocks are both count_edge-gated). count ->
#    counter_out therefore has eight cycles, not one.
#
#  * The nuV30's registers advanced on v30_ce = cpu_ce_posedge && !parked
#    (46/201 ratio, five cycles per intra-core path) -- the core went Zet
#    in 2026-10, z86 later the same month; no intra-core multicycle since.
#
# NOT covered, deliberately: the "Turbo (max)" menu step (2'b11) runs the
# core CE every chipset cycle -- at 21.5 MHz this design is overclocked and
# on its own. And paths that LEAVE these blocks stay single-cycle: the
# bridge, the glue, the PICs clock for real every edge.

set pit_counters [get_keepers -nocase {*i8253_Counter*}]
set pit_counts   [get_keepers -nocase {*i8253_Counter*|count[*]}]
set pit_outs     [get_keepers -nocase {*i8253_Counter*|counter_out}]
if {[llength $pit_counts] > 0 && [llength $pit_outs] > 0} {
    set_multicycle_path -setup -end 8 -from $pit_counts -to $pit_outs
    set_multicycle_path -hold  -end 7 -from $pit_counts -to $pit_outs
}

# NOTE: a Quartus collection stringifies to a HANDLE, so [llength] of one is
# 1 no matter how many keepers it holds -- the original "> 1" guard here was
# always false and skipped both multicycles in silence. "> 0" it is.

# The nuV30-era constraints went with the core: the CE-paced core-core
# multicycle (5/4) and the -to $v30_core input-surface multicycle.

# The z86 core runs full-rate on the gated zet_clk: its pipeline is
# registered (fetch/decode/execute/write-back stages), so intra-core paths
# are honestly single-cycle and get NO multicycle. Boundary paths stay
# single-cycle as before: a bridge register's change can still be sampled
# by the very next delivered edge, and a core register's change reaches the
# clk-domain bridge one clk later.

# ---------------------------------------------------------------------------
# clk_chipset -> clk_pico INPUTS (added 2026-11-12, CI #1121 hold -2.239)
# ---------------------------------------------------------------------------
# clk_pico is a fabric register (softcpu_subsystem's clk_div compare) put on
# a clock network, so its edges reach the softcore ~6 ns after the clk_sys
# edge they stand for (#1121 path report: clock skew 6.212 ns). A clk_sys
# register read raw by the softcore therefore races every clk_pico capture
# that coincides with its own update, and the fit has to pad >6 ns into
# each such path. #1121 failed it on two families:
#
#   * pocket_keyboard kbd_code[3] -> picorv32 decoded_imm_j/reg_out
#     (-2.239 Slow 0C) -- the 0x2000_0000 status word, NOT synchronised by
#     protocol (kbd_stb and kbd_code change on the same edge and the
#     firmware reads them in one load). Fixed in RTL: softcpu_subsystem
#     re-registers the whole word as cont1_word on the clk_sys edge that
#     takes clk_div 2 -> 3. clk_pico rises on the 0 -> 1 edge, so the word
#     is stable from 2 clk_sys cycles after one clk_pico edge to 4 cycles
#     before the next: setup gets 4 cycles, and the next change lands 2
#     cycles after the capture edge (a hold relationship of -2 cycles). The
#     explicit delays below are exactly that window (T = 23.281 ns), clock
#     skew still counted.
#
#   * pc98_gdc u_gdc_s snap[*] / draw_op_r -> picorv32 (-0.265) -- the
#     drawing server's snapshot, synchronised by protocol: the GDC writes
#     it in the same clock it raises draw_pending, the firmware sees that
#     request only through the draw_req_s two-flop synchroniser, reads the
#     snapshot afterwards, and the GDC cannot rewrite it until the firmware
#     retires the draw (snap/draw_op_r load only while !draw_pending &&
#     !draw_busy_r -- pc98_gdc.sv). Whenever the softcore's read mux selects
#     it the value is static, so the crossing is cut.
set c1w [get_keepers -nocase {*softcpu_subsystem:u_softcpu|cont1_word[*}]
if {[get_collection_size $c1w] > 0} {
    set_max_delay -from $c1w -to [get_clocks {clk_pico}] 93.0
    set_min_delay -from $c1w -to [get_clocks {clk_pico}] -46.0
}
set gdcsnap [get_keepers -nocase {*pc98_gdc:u_gdc_s|snap[* *pc98_gdc:u_gdc_s|draw_op_r[*}]
if {[get_collection_size $gdcsnap] > 0} {
    set_false_path -from $gdcsnap -to [get_clocks {clk_pico}]
}

# The drawing server's request level enters the softcore through a two-flop
# synchroniser (softcpu_subsystem draw_req_s1 -> draw_req_s); its first flop
# may miss an edge by design, so the path into it is cut. Timed, it cost the
# debug fit of 18a559c0 a -4.060 hold. draw_busy_s is a single flop and stays
# timed.
set dreqs1 [get_keepers -nocase {*softcpu_subsystem:u_softcpu|draw_req_s1[*}]
if {[get_collection_size $dreqs1] > 0} {
    set_false_path -to $dreqs1
}

# ---------------------------------------------------------------------------
# Hold margin, for the fitter only
# ---------------------------------------------------------------------------
# The softcore's own hold paths came out of the fit with 0.06-0.14 ns at the
# fast corner and went negative on some placements (-0.102 on 1f2ff1fe, two
# or three endpoints, on a change nowhere near it). Ask the router for 0.2 ns
# more than it needs; setup has a ~140 ns period to pay from. Sign-off
# (quartus_sta) does not see this.
if {[info exists ::quartus(nameofexecutable)] && $::quartus(nameofexecutable) eq "quartus_fit"} {
    # Quartus derives the uncertainties by itself only while no SDC sets one.
    derive_clock_uncertainty
    # A hold check launches and latches on the same edge, and the uncertainty
    # is ignored there without -enable_same_physical_edge.
    set_clock_uncertainty -hold -add -enable_same_physical_edge \
     -from [get_clocks {clk_pico}] -to [get_clocks {clk_pico}] 0.200
    set_clock_uncertainty -hold -add -enable_same_physical_edge \
     -from [get_clocks {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] \
     -to [get_clocks {clk_pico}] 0.200
    # The debug build's z86 hold came out between -0.066 and +0.120 from fit
    # to fit, so it gets a margin too. Not the release build: there the extra
    # routing cost the z86 its setup (-0.171 on cb09d265). jtag_thr_num is a
    # register in the debug build only.
    set dbgreg [get_keepers -nowarn {*core_top:ic|jtag_thr_num[*}]
    if {[get_collection_size $dbgreg] > 0} {
        set_clock_uncertainty -hold -add -enable_same_physical_edge \
         -from [get_clocks {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] \
         -to [get_clocks {ic|pll|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}] 0.060
    }
}
