# Firmware

The softcore (PicoRV32) firmware: disk images, GDC drawing commands, the OSD,
settings and the on-screen keyboard.

`firmware.vh`, `firmware.bin` and `firmware.stamp` are generated **and
committed**: Quartus reads the committed `firmware.vh`. After any source edit
run `make` (Homebrew LLVM, see `AGENTS.md`) and commit all three; CI compares
the stamp with the sources.
