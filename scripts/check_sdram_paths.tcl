# check_sdram_paths.tcl -- prove the SDRAM interface is actually being ANALYSED,
# and report the real margin on it.
#
# Run under quartus_sta on a fitted project, from the project directory:
#     quartus_sta -t <this script> ap_core
#
# WHY. Until 2026-09-07 every dram_* pin in this core was unconstrained, so STA
# reported a healthy worst-case slack while analysing ZERO SDRAM paths. The
# Fitter had no goal for those pins, placement changed every build, and the
# interface was marginal in a build-dependent way that simulation cannot see --
# the "all sims pass, hardware is black" bug in the development log (not published).
#
# A good slack number with no paths behind it means nothing. This script fails
# the build if the path count is zero, so that silence cannot come back.
#
# SPDX-License-Identifier: GPL-3.0-or-later

project_open [lindex $quartus(args) 0]

# NOTE: this Quartus (18.1.1 Lite) has NO -post_fit flag -- post-fit is the
# default, and the usage list offers only -post_map for the other direction.
# Passing -post_fit makes it the positional <operating_conditions> argument,
# which then collides with -voltage and fails with a misleading message.
# Corner named explicitly because the tool otherwise derives an invalid one:
#   available here = 8_slow_1100mv_85c, 8_slow_1100mv_0c, MIN_fast_1100mv_*
if {[catch {create_timing_netlist -model slow -speed 8 \
                                  -temperature 85 -voltage 1100} err]} {
    puts "note: explicit corner rejected ($err); retrying with defaults"
    create_timing_netlist
}
read_sdc
update_timing_netlist

set out_ports {dram_a* dram_ba* dram_dqm* dram_dq* dram_cke dram_ras_n dram_cas_n dram_we_n}
set in_ports  {dram_dq[*]}

# get_timing_paths returns a Quartus COLLECTION, not a Tcl list. llength on it
# gives the size of its internal representation (2), and lindex hands back a
# fragment that get_path_info rejects. Use the collection API.
set n_wr [get_collection_size [get_timing_paths -to   [get_ports $out_ports] -npaths 2000 -setup]]
set n_rd [get_collection_size [get_timing_paths -from [get_ports $in_ports]  -npaths 2000 -setup]]

puts "== SDRAM interface path census =="
puts [format "  write/command -> dram_*   %5d paths" $n_wr]
puts [format "  read: dram_dq -> core     %5d paths" $n_rd]

set fail 0
if {$n_wr == 0} { puts "FAIL: no analysed paths TO the SDRAM pins"; set fail 1 }
if {$n_rd == 0} { puts "FAIL: no analysed paths FROM dram_dq";      set fail 1 }

proc worst {mode args} {
    set col [eval get_timing_paths $args -npaths 1 -$mode]
    if {[get_collection_size $col] == 0} { return "    n/a" }
    foreach_in_collection path $col {
        return [format "%7.3f" [get_path_info $path -slack]]
    }
    return "    n/a"
}

# Both edges of both directions.
#
# Setup alone is half the picture, and the two directions are COUPLED: they are
# measured against dram_clk, which is pll.v's phase_shift2 (11640 ps = 180 deg).
# Moving that phase trades margin between them 1:1 -- earlier helps the read and
# hurts the write, later the reverse -- so any phase change has to be judged on
# all four numbers at once, not on the one that was failing.
puts "== worst slack on those paths =="
puts [format "  setup:  write/command %s   read %s" \
        [worst setup -to [get_ports $out_ports]] \
        [worst setup -from [get_ports $in_ports]]]
puts [format "  hold :  write/command %s   read %s" \
        [worst hold  -to [get_ports $out_ports]] \
        [worst hold  -from [get_ports $in_ports]]]

# The number alone cannot say WHERE the budget went -- input buffer, route,
# clock skew -- or whether the capture FF made it into the IOE (the endpoint's
# cell type shows it). Dump the worst read paths to a file the workflow
# uploads (fpga/sta_sdram_*.txt) -- stdout under quartus_sta -t drops the
# report_timing table, so printing it here produced a marker and silence.
puts "== worst read paths, full detail -> sta_sdram_read.txt =="
report_timing -from [get_ports $in_ports] -npaths 8 -setup -detail full_path \
    -file sta_sdram_read.txt

# Per-pin census: for every dram_dq pin, how many setup endpoints it reaches
# and the worst one's name + slack. dram_dq[8:15] showed ZERO packed input
# registers in the fitter report and zero paths in the census above -- this
# answers whether the upper byte reaches a register at all, and under which
# name Quartus renamed it after physical-synthesis retiming.
puts "== per-pin read endpoint census -> sta_sdram_pins.txt =="
set pout [open sta_sdram_pins.txt w]
# No -nowarn: Quartus 18.1 does not know the option and returns the literal
# error template "%s" instead of a collection -- foreach_in_collection then
# dies with 'invalid command name "%s"'. The pins exist anyway.
foreach_in_collection pin [get_ports {dram_dq[*]}] {
    set pname [get_port_info -name $pin]
    # -from must take a get_ports collection -- the element handle $pin itself
    # makes get_timing_paths return the "%s" error template on Quartus 18.1,
    # which get_collection_size then chokes on. Re-query the port by name, the
    # same call shape as the census above. A pin that still fails degrades to a
    # note instead of killing the whole census.
    if {[catch {
        set col [get_timing_paths -from [get_ports $pname] -npaths 32 -setup]
        if {[get_collection_size $col] == 0} {
            puts $pout [format "%-14s NO ANALYSED PATHS" $pname]
        } else {
            foreach_in_collection path $col {
                set to [get_path_info $path -to]
                set tag [expr {[string match *_OTERM* $to] ? "IOE" : "fabric"}]
                puts $pout [format "%-14s slack %7.3f -> %s  [%s]" $pname \
                    [get_path_info $path -slack] $to $tag]
            }
        }
    } err]} {
        puts $pout [format "%-14s census query failed: %s" $pname $err]
    }
}
close $pout
puts "    (see sta_sdram_pins.txt)"

delete_timing_netlist
project_close

if {$fail} {
    puts "check_sdram_paths: FAIL"
    exit 1
}
puts "check_sdram_paths: PASS"
exit 0
