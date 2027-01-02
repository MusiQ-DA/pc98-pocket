; SPDX-License-Identifier: GPL-3.0-or-later
; pc98_scsi_rom.asm -- the PC-9801-55's disk BIOS for the PC-98 Pocket core.
;
; The NEC option-ROM format, the 0x4B0 XROM dispatch table and the INT 1Bh
; register frame are the same protocol fpga/xrom.asm implements for the
; 1.44MB FDD path; this image lives in the next window down (D200, the
; -55's slot) and handles the SCSI device classes 0x2x (LBA) and 0xAx (CHS).
; Everything else -- FDD classes, other option ROMs -- never reaches here:
; the BIOS's own dispatcher indexes the table by AL's high nibble.
;
; The board side it talks to is fpga/core/pc98_scsi.sv: an indirect index
; at 0xCC0, the control-register file at 0xCC2 (auto-incrementing), the
; byte buffer port at 0xCC6 (independent read/write pointers), the command
; toggle at index 0x18, and SCSI status at index 0x17. The firmware service
; (firmware/scsi_service.c) reads the CDB from control registers 0x03..0x0E,
; works against the mounted HDD image and completes with auxstatus bit 7
; plus a status byte -- TEST UNIT READY, REQUEST SENSE, FORMAT (a safe
; no-op there), READ/WRITE(6,10), INQUIRY, MODE SENSE, READ CAPACITY, and
; friends. One command carries at most 8 KB (16 x 512-byte sectors); this
; BIOS chunks anything larger itself. The sector is the image's own, 256, 512
; or 1024 bytes, as READ CAPACITY states it.
;
; Function coverage mirrors np21w bios/sxsibios.c for the SCSI classes:
;   fn1 verify    fn3 init      fn4 sense (x04 ready / x24 set / x44 query /
;   fn5 write     fn6 read      x84 geometry read)
;   fn7 nop       fnA setsec    fnC change-info
;   fnD format    fnF nop       else -> 0x40
; Status follows the house rule everywhere: AH < 0x20 succeeds (CF clear),
; AH >= 0x20 is an error (CF set). SCSI sense keys map to NEC codes:
; NOT READY -> 0x60, ILLEGAL REQUEST -> 0xD0, anything else -> 0x20.
;
; Geometry: the target states it in MODE SENSE pages 4 (cylinders, heads)
; and 3 (sectors per track) -- the header's C/H/S for an NHD/HDI/VHD image,
; np21w's .hdn flat-image 8 surfaces x 25 sectors x (sectors / 200) for a
; raw one (firmware/scsi_service.c, scsi_probe). A target that answers
; neither page gets that same flat geometry computed here. The ROM must use
; the image's own geometry: DOS's IPL and IO.SYS address the disk in CHS
; (DA 0xA0), and the partition table stores cylinder numbers.
;
; Two copies of it:
;   0x0460 + 4*unit  the PUBLIC table, in the NEC scsiinf 4-byte form {spt,
;        heads|cylhi, cyl_lo, inf_hi}, where the real -55 BIOS and np21w
;        (bios/sxsibios.c scsibios_init / scsibios_set) keep it. Guests
;        read it directly: NEC's fixed-disk boot menu (the MS-DOS IPL's
;        partition menu, version 2.30) walks units A0-A6, counts a SCSI
;        disk only where [0x460+4u] is non-zero, and maps its device list
;        back to a DA/UA through that count. With the table empty -- this
;        ROM once kept it at 0x05A0 only -- the menu lost its auto-boot,
;        labelled the disk "#1" and, from the device list, read DA 0x00/
;        0x80 (SASI, not fitted): "disk read failed". Sense 0x24 rewrites
;        the table and 0x44/0x84 read it back, as np21w's scsibios_sense
;        does. bios.rom and DOS leave the area alone (np2kai runs the same
;        bios.rom with the table filled through the whole DOS boot).
;   0x05A0  this ROM's private copy of the TARGET's geometry, which get_lba
;        bounds and translates CHS calls with, as {spt, heads, cylinders
;        (word)} -- the scsiinf form has only four bits for the heads.
;        np21w's sxsi_pos uses the
;        device's own C/H/S too, never scsiinf, so a guest's 0x24 cannot move
;        where a CHS read lands. The capacity for LBA-mode bounds sits at
;        0x05A6, in a measured-free work-area gap ahead of MEMB_F144_SUP at
;        0x5AE.
; Unit 0's presence goes in DISK_EQUIPS (0x482) bit 0, as np21w
; scsibios_init does: that byte is how DOS learns a SCSI disk is fitted.
;
; Boot: the system BIOS has no built-in HDD boot (FCC9, its per-device
; booter, only serves the FDD classes). Its boot sweep at FF91 walks device
; numbers AL = 1..15 (or only A3FF2's high nibble when that is set), and
; for each one far-calls every claimed ROM's entry 0x15 with AL, then tries
; its own FDDs for that number. SCSI unit 0 is device 0x0C -- np21w's
; scsibios.res boots there and nowhere else -- so the standard order is
; floppy first, hard disk after, and the Boot Device setting's "SCSI HD"
; (A3FF2 = 0xC1) picks the disk alone. The IPL (the first 1024 bytes, from
; LBA 0) goes to 1FC0:0000 and is far-called on the POST stack with
; np21w's register set: AX = 00A0 (status 0, DA/UA), BX = 0400, CX = DX =
; BP = 0, ES = 1FC0, DISK_BOOT [0x584] = A0. An IPL that RETFs falls back
; into the sweep and on to BASIC.
;
; Entry 0x12 used to boot here. That pass runs at FF04 -- BEFORE the sweep
; and so before any floppy boot -- so a mounted disk shadowed every
; floppy, and the Boot Device setting could not choose.
;
; After editing: nasm -f bin -o scsi_rom.bin pc98_scsi_rom.asm, then fold the
; bytes into fpga/core/pc98_scsi_rom.hex (one byte per line, 4096 entries) for
; the $readmemh in fpga/core/pc98_scsi_rom.sv.

        cpu 186
        org 0

        times 0x09 db 0
        db 0x55, 0xAA           ; signature word AA55h at offset 9
        db 0x90

        times 0x0C - ($ - $$) db 0x90
post0:  jmp post_init           ; pass 1: claim, register, probe
        times 0x0F - ($ - $$) db 0x90
post1:  jmp post_init           ; pass 2: same, idempotent
        times 0x12 - ($ - $$) db 0x90
post2:  retf                    ; pass 3: nothing -- it runs before the FDDs
        times 0x15 - ($ - $$) db 0x90
post3:  jmp post_boot           ; pass 4: the boot sweep, AL = device number
        times 0x18 - ($ - $$) db 0x90

; ==================== disk-BIOS extension entry (0x18) ====================
; Entered by far jmp from the INT 1Bh dispatcher with DS=0, BP=SP and the
; caller's frame on the stack:
;   [bp+00]=AX(AL devtype,AH fn) [bp+02]=BX(bytes) [bp+04]=CX(cyl / LBA lo)
;   [bp+06]=DX(DL sec|LBA hi, DH head) [bp+08]=BP(buffer off)
;   [bp+0A]=ES(buffer seg) [bp+0C]=DI [bp+0E]=SI [bp+10]=DS
;   [bp+12]=IP [bp+14]=CS [bp+16]=FLAGS
; The BIOS tail-jumps here through 0000:04B0[devtype nibble]. We handle
; unit 0 only -- a single HDD image is mounted.

%define SCSIINF  0x0460        ; NEC per-unit scsiinf table, 8 x 4 bytes
%define GEO      0x05A0        ; unit 0: spt, heads, cylinders (word) (get_lba)
%define GEOEQUIP 0x05A4        ; bit0: unit 0 present
%define GEOCLS   0x05A5        ; sector size class: 256 << n bytes, n = 0..2
%define TOTALS   0x05A6        ; dword: capacity in sectors, the LBA bound
%define EQUIPS   0x0482        ; DISK_EQUIPS: bit n = SCSI unit n fitted
%define BOOTDEV  0x0C          ; the boot sweep's number for SCSI unit 0

; Mailbox poll bounds, in outer loops of ~64K polls. These are NOT a
; latency budget, they are a dead-firmware fuse: a command the ROM abandons
; is still run by the firmware, and its late completion (auxstatus 0x80 +
; status GOOD) then answers the NEXT command before the firmware has even
; read it. That desync is how the boot hung: at power-on the softcore is
; busy mounting images and loading rhythm/drive-sound data over the SD
; card, the old 4-loop bound (~60 ms at Turbo) expired, and the IPL read
; "completed" on a stale completion -- the 1024 bytes copied to 1FC0:0000
; were the READ CAPACITY reply (00 00 6A 40 00 00 02 00 ...), which the
; boot sweep then far-called. A healthy firmware answers every command, so
; only a wedged one ever reaches these bounds (several seconds each).
%define WAIT_SHORT 64          ; mailbox poll outer loops (x ~64K inner)
%define WAIT_LONG  512         ; formats and first commands may dawdle

scsi_disk:
        push si                         ; [bp-2]
        push di                         ; [bp-4]
        push ax                         ; [bp-6]  lba bits 0-15
        push ax                         ; [bp-8]  lba bits 16-31
        push ax                         ; [bp-10] whole sectors remaining
        push ax                         ; [bp-12] tail byte count
        push ax                         ; [bp-14] blocks in the command
        push ax                         ; [bp-16] opcode
        push ax                         ; [bp-18] mode: 0 read, 1 verify, 2 write

        mov  si, [bp+0]                 ; caller's AX: AL=devtype, AH=fn
        test si, 0x000F                 ; one mounted image: unit 0 only
        jnz  .badunit
        mov  al, [bp+1]                 ; function low nibble
        and  al, 0x0F
        cmp  al, 0x01
        je   fn_verify
        cmp  al, 0x03
        je   fn_nop                     ; init: probe happened at POST
        cmp  al, 0x04
        je   fn_sense
        cmp  al, 0x05
        je   fn_write
        cmp  al, 0x06
        je   fn_read
        cmp  al, 0x07
        je   fn_nop                     ; recalibrate: nothing moves
        cmp  al, 0x0A
        je   fn_setsec
        cmp  al, 0x0C
        je   fn_chginf
        cmp  al, 0x0D
        je   fn_format
        cmp  al, 0x0F
        je   fn_nop
        mov  ah, 0x40                   ; unknown function on our device
        jmp  done
.badunit:
        mov  ah, 0x60                   ; unit not present
        jmp  done

; ---- fn 4: sense -------------------------------------------------------
; AH=0x04 TEST UNIT READY; AH=0x24 install caller's geometry;
; AH=0x44 "how many parameter words"; AH=0x84 read geometry.
fn_sense:
        mov  ax, si
        cmp  ah, 0x24
        je   sense_set
        cmp  ah, 0x44
        je   sense_q44
        cmp  ah, 0x84
        je   sense_read
        ; TEST UNIT READY
        xor  cl, cl
        mov  al, 0x00
        call emit_op6
        mov  bx, WAIT_SHORT
        call scsi_go
        jc   .nr
        test al, al
        jnz  .cc
        xor  ah, ah
        jmp  done
.nr:    mov  ah, 0x60
        jmp  done
.cc:    call sense_map
        jmp  done

sense_set:                              ; AH=0x24: DL=spt DH=heads(+cylhi)
        mov  al, [bp+6]                 ;       CX=cyl  BX=sector size
        mov  [SCSIINF+0], al
        mov  dx, [bp+4]
        mov  al, [bp+7]
        test dh, 0xF0                   ; caller's cyl bits 12-15 ride in
        jz   .ns                        ;       the DH high nibble
        mov  ah, dh
        and  ah, 0xF0
        or   al, ah
.ns:    mov  [SCSIINF+1], al
        mov  ax, dx
        and  ax, 0x0FFF
        test dh, 0xF0
        jz   .ne
        or   ax, 0x4000                 ; extended-cylinder flag
.ne:    mov  cx, [bp+2]
        cmp  cx, 512
        jne  .a
        or   ax, 0x1000
.a:     cmp  cx, 1024
        jne  .b
        or   ax, 0x2000
.b:     mov  [SCSIINF+2], ax            ; hwsec bit 0, like np21w's sense path
        xor  ah, ah
        jmp  done

sense_q44:                              ; AH=0x44: BX = 2 if hwsec else 1
        mov  cx, 1
        test byte [SCSIINF+3], 0x80
        jz   .w
        mov  cx, 2
.w:     mov  [bp+2], cx
        xor  ah, ah
        jmp  done

sense_read:                             ; AH=0x84: geometry -> CX/DX, BX=size
        mov  dl, [SCSIINF+0]            ; np21w reads scsiinf, so a 0x24
        mov  dh, [SCSIINF+1]            ; set is what 0x84 reports back
        and  dh, 0x0F
        mov  cl, [SCSIINF+2]
        mov  ch, [SCSIINF+3]
        and  ch, 0x0F
        test byte [SCSIINF+3], 0x40     ; extended cylinders?
        jz   .nx
        mov  al, [SCSIINF+1]
        and  al, 0xF0
        or   ch, al                     ; cyl bits 12-15 back into CH
.nx:    mov  [bp+6], dx
        mov  [bp+4], cx
        mov  al, [SCSIINF+3]
        xor  ah, ah
        mov  cl, 4
        shr  ax, cl
        and  ax, 0x03                   ; size-class bits
        mov  cl, al
        mov  ax, 0x0100                 ; 256 << class
        shl  ax, cl
        mov  [bp+2], ax
        xor  ah, ah
        jmp  done

; ---- fn A: setsec -------------------------------------------------------
; np21w: succeeds only when 128 << (BH&3) is the disk's sector.
fn_setsec:
        mov  al, [bp+3]                 ; caller's BH
        and  al, 0x03
        dec  al
        cmp  al, [GEOCLS]
        jne  .bad
        xor  ah, ah
        jmp  done
.bad:   mov  ah, 0x40
        jmp  done

; ---- fn C: change-information -------------------------------------------
; A non-removable image never changes: CX = 0 = "same since last call".
fn_chginf:
        mov  word [bp+4], 0
        xor  ah, ah
        jmp  done

; ---- fn D: format --------------------------------------------------------
; Whole-disk when the function's bit7 is set, else the named track --
; which on np21w must name the track's first sector (DL=0). The mounted
; image is already media-complete; the command is issued so real format
; flows see a compliant target, and the firmware answers it as a no-op.
fn_format:
        test byte [bp+1], 0x80
        jnz  .go                        ; whole-disk: no position needed
        mov  al, [bp+6]
        or   al, al
        jz   .pos
        mov  ah, 0x30                   ; mid-track format: not defined
        jmp  done
.pos:   call get_lba                    ; validates CX/DH/DL vs geometry
        jc   done
.go:    xor  cl, cl
        mov  al, 0x04                   ; FORMAT UNIT
        call emit_op6
        mov  bx, WAIT_LONG
        call scsi_go
        jc   .to
        test al, al
        jnz  .cc
        xor  ah, ah
        jmp  done
.to:    mov  ah, 0x60
        jmp  done
.cc:    call sense_map
        jmp  done

; ---- fn 7 / fn F / fn 3: no state to change ------------------------------
fn_nop:
        xor  ah, ah
        jmp  done

; ---- fn 1 / 5 / 6: transfers ---------------------------------------------
; BX bytes (0 = the whole 64 KB) at ES:BP, position per get_lba.
fn_read:
        mov  word [bp-18], 0
        jmp  xfer
fn_verify:
        mov  word [bp-18], 1
        jmp  xfer
fn_write:
        mov  word [bp-18], 2
xfer:
        mov  byte [bp-16], 0x28         ; READ10
        cmp  word [bp-18], 2
        jne  .op
        mov  byte [bp-16], 0x2A         ; WRITE10
.op:    call get_lba                    ; -> BX:SI = LBA
        jc   done
        mov  [bp-6], si
        mov  [bp-8], bx
        mov  ax, [bp+2]                 ; byte count -> sectors + tail
        call set_counts
        cmp  word [bp-18], 2            ; writes must be whole sectors:
        jne  .buf                       ; a tail would leave the sector's
        cmp  word [bp-12], 0            ; balance undefined (np21w pads with
        je   .buf                       ; its own buffer; we refuse cleanly)
        mov  ah, 0xD0
        jmp  done
.buf:   mov  es, [bp+0x0A]              ; caller's buffer
        mov  di, [bp+8]
.lp:    mov  ax, [bp-10]
        or   ax, ax
        jz   .tail
        mov  dx, 32                     ; the board's buffer: 8 KB
        mov  cl, [GEOCLS]
        shr  dx, cl
        cmp  ax, dx
        jbe  .n
        mov  ax, dx
.n:     mov  [bp-14], ax
        sub  [bp-10], ax
        call chunk_bytes
        cmp  word [bp-18], 2            ; write: stream to the board first
        jne  .issue
        call buf_out
.issue: call issue_xfer                 ; CDB + command; lba advances
        jc   done
        call chunk_bytes                ; the mailbox poll ate CX: rebuild
        cmp  word [bp-18], 0            ; read: pull the payload
        jne  .v
        call pull_in
        jmp  .lp
.v:     cmp  word [bp-18], 1            ; verify: pull-and-discard
        jne  .lp
        call pull_skip
        jmp  .lp
.tail:  mov  ax, [bp-12]
        or   ax, ax
        jz   .ok
        mov  word [bp-12], 0
        mov  word [bp-14], 1            ; one sector carries the tail
        push ax
        call issue_xfer
        pop  cx
        jc   done
        cmp  word [bp-18], 0            ; reads deliver the tail bytes;
        jne  .ok                        ; verify just lets them pass
        call pull_in
.ok:    xor  ah, ah
        jmp  done

; ============================ epilogue ===================================
done:
        mov  [bp+1], ah                 ; status back through the frame
        and  byte [bp+0x16], 0xFE       ; CF clear
        cmp  ah, 0x20                   ; the BIOS's own rule: >=0x20 is error
        jb   .nc
        or   byte [bp+0x16], 0x01       ; CF set
.nc:    lea  sp, [bp-4]                 ; drop the locals
        pop  di
        pop  si
        pop  ax
        pop  bx
        pop  cx
        pop  dx
        pop  bp
        pop  es
        pop  di
        pop  si
        pop  ds
        iret

; ============================ SCSI plumbing ==============================
; emit_op6 -- a group-0 CDB (6 bytes): AL=opcode, CL=byte 4 (alloc/count).
; Written at control-register index 0x03, where the firmware reads it.
emit_op6:
        mov  dx, 0xCC0
        mov  ah, al
        mov  al, 0x03
        out  dx, al
        mov  al, ah
        mov  dx, 0xCC2
        out  dx, al                     ; cdb[0] opcode
        xor  al, al
        out  dx, al                     ; cdb[1]
        out  dx, al                     ; cdb[2]
        out  dx, al                     ; cdb[3]
        mov  al, cl
        out  dx, al                     ; cdb[4]
        xor  al, al
        out  dx, al                     ; cdb[5] control
        ret

; emit_cap -- READ CAPACITY (10-byte CDB, only the opcode nonzero).
emit_cap:
        mov  dx, 0xCC0
        mov  al, 0x03
        out  dx, al
        mov  dx, 0xCC2
        mov  al, 0x25
        out  dx, al
        xor  al, al
        mov  cx, 9                      ; CX, not CL: the CH scsi_go left
                                        ; behind (its poll count) made this
                                        ; ~65K OUTs, walking the index
                                        ; through 0x18 and firing a second
                                        ; command toggle mid-CDB
.z:     out  dx, al
        loop .z
        ret

; emit_rw10 -- READ10/WRITE10: AL=opcode, BX:SI=LBA, CL=block count.
emit_rw10:
        mov  dx, 0xCC0
        mov  ah, al
        mov  al, 0x03
        out  dx, al
        mov  al, ah
        mov  dx, 0xCC2
        out  dx, al                     ; cdb[0] opcode
        xor  al, al
        out  dx, al                     ; cdb[1] reserved/LUN
        mov  al, bh
        out  dx, al                     ; cdb[2] lba 24-31
        mov  al, bl
        out  dx, al                     ; cdb[3] lba 16-23
        mov  ax, si
        push ax
        mov  al, ah
        out  dx, al                     ; cdb[4] lba 8-15
        pop  ax
        out  dx, al                     ; cdb[5] lba 0-7
        xor  al, al
        out  dx, al                     ; cdb[6] reserved
        out  dx, al                     ; cdb[7] blocks hi (never >32)
        mov  al, cl
        out  dx, al                     ; cdb[8] blocks lo
        xor  al, al
        out  dx, al                     ; cdb[9] control
        ret

; scsi_go -- commit the command and wait for the firmware's completion.
; In: BX = outer poll bound. Out: CF=1 timeout; else AL = SCSI status byte.
scsi_go:
        ; Drop a completion left over from a command this ROM gave up on
        ; (or one in flight across a guest reset) -- reading 0xCC0 clears
        ; the bits it returns -- so only the command issued below can end
        ; the poll.
        mov  dx, 0xCC0
        in   al, dx
        mov  al, 0x18
        out  dx, al
        mov  dx, 0xCC2
        mov  al, 0x20                   ; CMD: toggles cmd_req, firmware runs
        out  dx, al
        mov  dx, 0xCC0
.o:     mov  cx, 0                      ; ~64K of polls per outer count
.p:     in   al, dx                     ; auxstatus bit 7: command finished
        test al, 0x80                   ; (the read also clears it)
        jnz  .done
        loop .p
        dec  bx
        jnz  .o
        stc                             ; firmware never answered
        ret
.done:  mov  dx, 0xCC0
        mov  al, 0x17                   ; SCSI status byte
        out  dx, al
        mov  dx, 0xCC2
        in   al, dx
        clc
        ret

; issue_xfer -- one transfer command for the current chunk.
; [bp-6]/[bp-8]=LBA, [bp-14]=blocks, [bp-16]=opcode. Advances the lba on
; success. CF+AH on failure.
issue_xfer:
        mov  si, [bp-6]
        mov  bx, [bp-8]
        mov  cx, [bp-14]
        mov  ax, [bp-16]
        call emit_rw10
        mov  bx, WAIT_LONG
        call scsi_go
        jc   .to
        test al, al
        jnz  .cc
        mov  ax, [bp-14]
        add  [bp-6], ax
        adc  word [bp-8], 0
        clc
        ret
.to:    mov  ah, 0x60
        stc
        ret
.cc:    call sense_map
        stc
        ret

; sense_map -- REQUEST SENSE after a CHECK CONDITION; AH = NEC status.
sense_map:
        mov  cl, 0x12                   ; 18-byte fixed sense data
        mov  al, 0x03
        call emit_op6
        mov  bx, WAIT_SHORT
        call scsi_go
        jc   .tmout
        test al, al
        jnz  .self                      ; sense itself failed
        mov  dx, 0xCC6
        mov  cx, 18
        xor  bx, bx
.rl:    in   al, dx
        cmp  cx, 16                     ; byte 2: sense key
        jne  .n1
        mov  bl, al
.n1:    cmp  cx, 6                      ; byte 12: ASC
        jne  .n2
        mov  bh, al
.n2:    loop .rl
        cmp  bl, 0x02                   ; NOT READY
        je   .nr
        cmp  bl, 0x05                   ; ILLEGAL REQUEST
        je   .il
        cmp  bl, 0x07                   ; DATA PROTECT
        je   .dp
        mov  ah, 0x20                   ; error, generic
        ret
.nr:    mov  ah, 0x60                   ; unit not ready
        ret
.il:    mov  ah, 0xD0                   ; out of range / bad command
        ret
.dp:    mov  ah, 0x70                   ; write protected
        ret
.tmout: mov  ah, 0x60
        ret
.self:  mov  ah, 0x20
        ret

; pull_in -- CX bytes from the board's buffer to ES:DI; ES walks on wrap.
pull_in:
        mov  dx, 0xCC6
.p:     in   al, dx
        mov  es:[di], al
        inc  di
        jnz  .n
        mov  ax, es
        add  ax, 0x1000
        mov  es, ax
.n:     loop .p
        ret

; pull_skip -- drain CX bytes of buffer the caller does not want.
pull_skip:
        mov  dx, 0xCC6
.p:     in   al, dx
        loop .p
        ret

; buf_out -- CX bytes from ES:DI into the board's buffer.
buf_out:
        mov  dx, 0xCC6
.p:     mov  al, es:[di]
        out  dx, al
        inc  di
        jnz  .n
        mov  ax, es
        add  ax, 0x1000
        mov  es, ax
.n:     loop .p
        ret

; ============================ position ====================================
; get_lba -- the caller's position to a linear sector in BX:SI.
; CHS (AL&0x80): CX=cylinder, DH=head, DL=zero-based sector -- bounds per
;   np21w's sxsi_pos (0xD0 on any out-of-range).
; LBA (AL&0x7F): pos = DL:CX for our <16M-sector images, bound pos<totals.
get_lba:
        mov  bl, [GEO+0]                ; sectors/track
        mov  bh, [GEO+1]                ; surfaces
        or   bl, bl
        jz   .err                       ; not probed: no geometry
        or   bh, bh
        jz   .err
        mov  di, [GEO+2]                ; DI = cylinder bound
        test byte [bp+0], 0x80
        jnz  .chs
        ; LBA mode: DL is bits 16-23 of the position, CX the low word.
        mov  bl, [bp+6]                 ; DL
        xor  bh, bh
        mov  si, [bp+4]                 ; CX
        mov  ax, [TOTALS]               ; the capacity READ CAPACITY gave --
        mov  dx, [TOTALS+2]             ; not cylinders x 200, which is only
        cmp  bx, dx                     ; right for the flat 8 x 25 geometry
        ja   .err
        jb   .okl
        cmp  si, ax
        jae  .err
.okl:   clc
        ret
.chs:
        mov  al, [bp+6]                 ; sector < spt
        cmp  al, bl
        jae  .err
        mov  al, [bp+7]                 ; head < surfaces
        cmp  al, bh
        jae  .err
        mov  ax, [bp+4]                 ; cylinder < cylinders
        cmp  ax, di
        jae  .err
        ; pos = (cyl*heads + head) * spt + sector   (DX:AX intermediates)
        mov  cl, bh
        xor  ch, ch
        mul  cx                         ; DX:AX = cyl * heads
        mov  cl, [bp+7]
        add  ax, cx                     ; + head   -> t = DX:AX
        adc  dx, 0
        mov  cl, bl                     ; spt
        push dx
        mul  cx                         ; DX:AX = t_lo * spt
        mov  si, ax
        mov  bx, dx
        pop  ax
        mul  cx                         ; DX:AX = t_hi * spt (AX suffices)
        add  bx, ax
        mov  al, [bp+6]                 ; + sector
        xor  ah, ah
        add  si, ax
        adc  bx, 0                      ; BX:SI = linear sector
        clc
        ret
.err:   mov  ah, 0xD0
        stc
        ret

; set_counts -- AX byte count -> [bp-10] whole sectors, [bp-12] tail bytes.
; Zero means the whole 64 KB, np21w's convention.
set_counts:
        mov  cl, [GEOCLS]
        or   ax, ax
        jnz  .n
        mov  word [bp-10], 256          ; 65536 bytes
        shr  word [bp-10], cl
        mov  [bp-12], ax
        ret
.n:     add  cl, 8
        mov  bx, ax
        shr  bx, cl
        mov  [bp-10], bx
        shl  bx, cl
        sub  ax, bx
        mov  [bp-12], ax
        ret

; chunk_bytes -- CX = the payload of the [bp-14] sectors in this command.
chunk_bytes:
        push bx
        mov  bx, [bp-14]
        mov  cl, [GEOCLS]
        add  cl, 8
        shl  bx, cl
        mov  cx, bx
        pop  bx
        ret

; ============================ init & boot =================================
; disk_init -- probe the mounted image and publish its geometry.
; Clobbers AX BX CX DX SI DI; DS=0 throughout.
disk_init:
        push ds
        pop  es
        cld
        mov  di, GEO
        xor  ax, ax
        mov  cx, 5
        rep  stosw                      ; clear the record, equip, totals
        mov  di, SCSIINF                ; and the public table, all eight
        mov  cx, 16                     ; units -- np21w scsibios_init's
        rep  stosw                      ; ZeroMemory(mem + 0x460, 0x20)
        and  byte [EQUIPS], 0xFE        ; unit 0 absent until proven
        ; TEST UNIT READY -- is an image there at all?
        xor  cl, cl
        mov  al, 0x00
        call emit_op6
        mov  bx, WAIT_SHORT
        call scsi_go
        jc   .out
        test al, al
        jnz  .out
        ; READ CAPACITY -> last lba + block size (8 bytes)
        call emit_cap
        mov  bx, WAIT_SHORT
        call scsi_go
        jc   .out
        test al, al
        jnz  .out
        mov  dx, 0xCC6
        in   al, dx
        mov  bh, al
        in   al, dx
        mov  bl, al
        in   al, dx
        mov  ch, al
        in   al, dx
        mov  cl, al                     ; BX:CX = last lba
        in   al, dx
        in   al, dx
        in   al, dx                     ; block length bits 8-15: 1, 2 or 4
        mov  ah, al
        in   al, dx                     ; (bits 0-7 are zero)
        shr  ah, 1
        mov  [GEOCLS], ah
        add  cx, 1
        adc  bx, 0                      ; BX:CX = total sectors
        mov  [TOTALS], cx
        mov  [TOTALS+2], bx
        ; The target's own geometry: page 4 -> cylinders, heads ...
        mov  al, 0x04
        call mode_page
        jc   .flat
        in   al, dx                     ; cylinders 16-23
        mov  ah, al
        in   al, dx
        mov  ch, al                     ; cylinders 8-15
        in   al, dx
        mov  cl, al                     ; cylinders 0-7
        in   al, dx
        mov  bl, al                     ; heads
        or   ah, ah
        jz   .c16
        mov  cx, 0xFFFF                 ; scsiinf holds 16 bits of cylinder
.c16:   jcxz .flat
        or   bl, bl
        jz   .flat
        ; ... and page 3 -> sectors per track (page bytes 10-11)
        push cx
        push bx
        mov  al, 0x03
        call mode_page
        pop  bx
        pop  cx
        jc   .flat
        mov  ah, 8
.s3:    in   al, dx                     ; page bytes 2-9: zone/alternates
        dec  ah
        jnz  .s3
        in   al, dx
        mov  ah, al                     ; spt hi -- must be 0
        in   al, dx
        mov  bh, al                     ; spt lo
        or   ah, ah
        jnz  .flat
        or   bh, bh
        jnz  .have
.flat:  ; No usable pages: np21w's .hdn flat geometry, 8 heads x 25 spt,
        ; cylinders = totals / 200, capped at 0xFFFF.
        mov  ax, [TOTALS]
        mov  dx, [TOTALS+2]
        mov  bx, 0x1908                 ; BH = 25 spt, BL = 8 heads
        cmp  dx, 200
        jae  .cap
        mov  cx, 200
        div  cx                         ; AX = cylinders
        or   ax, ax
        jz   .out                       ; <200 sectors: not a usable disk
        mov  cx, ax
        jmp  .have
.cap:   mov  cx, 0xFFFF
        ; CX = cylinders, BL = heads, BH = spt: kept whole for get_lba, and
        ; published in np21w scsibios_set's form, where 16 or more surfaces
        ; do not fit beside the cylinder's high bits.
.have:  mov  [GEO+0], bh                ; spt
        mov  [GEO+1], bl                ; surfaces
        mov  [GEO+2], cx                ; cylinders
        mov  [SCSIINF+0], bh
        mov  al, ch
        and  al, 0xF0                   ; cyl bits 12-15 -> surfaces hi nibble
        or   al, bl                     ; surfaces
        mov  [SCSIINF+1], al
        mov  ax, cx
        and  ax, 0x0FFF
        or   ah, 0x80                   ; hwsec=1
        mov  dl, [GEOCLS]
        shl  dl, 4
        or   ah, dl                     ; the sector size class
        test ch, 0xF0
        jz   .ne
        or   ax, 0x4000                 ; extended cylinders
.ne:    mov  [SCSIINF+2], ax            ; where the -55 BIOS keeps unit 0's
                                        ; record (see the header)
        or   byte [GEOEQUIP], 0x01
        or   byte [EQUIPS], 0x01        ; DISK_EQUIPS: SCSI unit 0 fitted
.out:   ret

; mode_page -- MODE SENSE(6) with DBD for page AL. On success CF=0, DX =
; 0xCC6 and the buffer's read pointer sits on the page's byte 2 (any block
; descriptors the target sent anyway are skipped). CF=1 on any failure.
; Clobbers AX BX CX DX SI.
mode_page:
        mov  ah, al
        mov  si, ax                     ; SI high byte: the page we asked for
        mov  dx, 0xCC0
        mov  al, 0x03
        out  dx, al
        mov  dx, 0xCC2
        mov  al, 0x1A
        out  dx, al                     ; cdb[0] MODE SENSE(6)
        mov  al, 0x08
        out  dx, al                     ; cdb[1] DBD
        mov  al, ah
        out  dx, al                     ; cdb[2] page, current values
        xor  al, al
        out  dx, al                     ; cdb[3]
        mov  al, 36
        out  dx, al                     ; cdb[4] header + descriptor + page
        xor  al, al
        out  dx, al                     ; cdb[5]
        mov  bx, WAIT_SHORT
        call scsi_go
        jc   .no
        test al, al
        jnz  .no
        ; A target that answers GOOD without the page (the firmware before
        ; scsi_probe sent a bare 4-byte header) must not hand us stale
        ; buffer bytes as geometry: the length has to cover a 24-byte page
        ; and the page code has to be the one asked for.
        mov  dx, 0xCC6
        in   al, dx                     ; mode data length
        cmp  al, 3 + 24
        jb   .no
        in   al, dx                     ; medium type
        in   al, dx                     ; device-specific
        in   al, dx                     ; block descriptor length
        xor  ah, ah
        mov  cx, ax
        jcxz .pg
.sk:    in   al, dx                     ; skip descriptors sent anyway
        loop .sk
.pg:    in   al, dx                     ; page code
        and  al, 0x3F
        mov  cx, si
        cmp  al, ch
        jne  .no
        in   al, dx                     ; page length
        cmp  al, 0x16
        jb   .no
        clc
        ret
.no:    stc
        ret

; post_common -- the scan's contract: claim our flag slot, register the
; SCSI devtypes in the XROM table. BX = our window's flag-table byte.
post_common:
        mov  byte [bx], 0xC2            ; np21w scsibios.res's claim: bit 6
                                        ; keeps the later passes calling us
        mov  ax, cs
        mov  al, ah                     ; our segment's high byte (0xD2)
        mov  [0x04B2], al               ; devtype 0x2x -- SCSI, LBA calls
        mov  [0x04BA], al               ; devtype 0xAx -- SCSI, CHS calls
        ret

post_init:                              ; entries 0x0C and 0x0F
        push ax
        push bx
        push cx
        push dx
        push si
        push di
        push bp
        push es
        push ds
        xor  ax, ax
        mov  ds, ax
        mov  es, ax
        call post_common
        call disk_init
        pop  ds
        pop  es
        pop  bp
        pop  di
        pop  si
        pop  dx
        pop  cx
        pop  bx
        pop  ax
        retf

post_boot:                              ; entry 0x15, AL = sweep device
        cmp  al, BOOTDEV
        je   .ours
        retf                            ; another device's turn
.ours:  push ax
        push bx
        push cx
        push dx
        push si
        push di
        push bp
        push es
        push ds
        xor  ax, ax
        mov  ds, ax
        mov  es, ax
        call post_common
        call disk_init
        cmp  byte [GEOEQUIP], 0
        je   .out                       ; nothing mounted: leave it to BASIC
        ; the IPL: 1024 bytes at LBA 0 -> 1FC0:0000
        mov  ax, 0x1FC0
        mov  es, ax
        xor  di, di
        xor  si, si
        xor  bx, bx
        mov  ax, 4                      ; 1024 bytes in the disk's sectors
        mov  cl, [GEOCLS]
        shr  ax, cl
        mov  cl, al
        mov  ax, 0x28                   ; READ10
        call emit_rw10
        mov  bx, WAIT_LONG
        call scsi_go
        jc   .out
        test al, al
        jnz  .out                       ; read failed: fall through to BASIC
        mov  dx, 0xCC6
        mov  cx, 0x400
.pb:    in   al, dx
        mov  es:[di], al
        inc  di
        loop .pb
        ; np21w scsibios.res's hand-off, which is the INT 1Bh read's own
        ; result: AH = 0 status, AL = DA/UA, BX = bytes, CX = DX = BP = 0,
        ; ES = the buffer; DISK_BOOT names the unit. A far CALL on the POST
        ; stack, like the BIOS's own FDD boot at FDA6: an IPL that RETFs
        ; lands back here and the sweep runs on. (The old hand-off set AX
        ; and then zeroed it pushing the RETF offset: every IPL saw AL = 0.)
        mov  byte [0x0584], 0xA0        ; DISK_BOOT: SCSI unit 0
        mov  ax, 0x1FC0
        mov  es, ax
        mov  ax, 0x00A0
        mov  bx, 0x0400
        xor  cx, cx
        xor  dx, dx
        xor  bp, bp
        call 0x1FC0:0x0000

.out:   pop  ds
        pop  es
        pop  bp
        pop  di
        pop  si
        pop  dx
        pop  cx
        pop  bx
        pop  ax
        retf

        times 0x1000 - ($ - $$) db 0xFF ; the window is 4 KB
