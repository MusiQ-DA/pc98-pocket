# SPDX-License-Identifier: GPL-3.0-or-later
source scripts/jtag_hub.tcl
wr 0x87 0x800317A8
puts "poll-trap armed at 0x317A8"
