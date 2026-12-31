; SPDX-License-Identifier: GPL-3.0-or-later
; pc98_itf.asm -- a free Initial Test Firmware for the PC-98 Pocket core.
;
; A PC-98 powers up in the ITF, a 32 KB ROM banked over F8000-FFFFF. It sets
; the chips up, tests and counts memory and hands over to the system BIOS
; that lies under it. NEC's itf.rom does that when the user has one; this
; image is what runs when they do not. It is written from the machine's
; documented interfaces, not from NEC's code:
;
;   in    reset vector FFFF:0000, ITF bank selected. Port 35h bit 7 clear
;         means "come back from protected mode": SS:SP at 0000:0404h, RETF.
;   out   ROM bank switched by OUT 043Dh,12h from a stub at 0000:04F8h, then
;         FD80:0002, the system BIOS's after-ITF entry.
;
; Register values are np21w's power-on ones (bios/bios.c iodata,
; io/gdc.c defsync*, io/crtc.c crtc_biosreset), BSD-3-Clause.
;
; 80286 code. Not in it: the machine's self-diagnosis, the setup menus and
; the 15 kHz display modes, none of which this core's hardware needs.
;
;   nasm -f bin -o pc98_itf.rom fpga/pc98_itf.asm

        cpu     286
        bits    16
        org     0

CSEG    equ     0F800h          ; where the reset vector enters
RESUME     equ     0404h           ; SS:SP for the return from protected mode
GDT     equ     1000h           ; scratch, cleared before the hand-over
TSEG    equ     1030h           ; word: segment or selector of the text VRAM
%ifdef SIM                      ; simulation: -DSIM skips the waiting
TONE    equ     1
LOOK    equ     1
%else
TONE    equ     9               ; frames per chime tone
LOOK    equ     40              ; frames the result stays up
%endif
ATTR    equ     0E1h            ; white, visible

SEL_CS  equ     08h             ; F8000, code
SEL_LOW equ     10h             ; 00000, data
SEL_TXT equ     18h             ; A0000, data
SEL_EXT equ     20h             ; the 64 KB under test

start:  cli
        cld
        in      al, 35h
        test    al, 80h
        jnz     cold
        xor     ax, ax          ; back from protected mode
        mov     ds, ax
        mov     ss, [RESUME+2]
        mov     sp, [RESUME]
        retf

; ---- chips ---------------------------------------------------------------
cold:   mov     si, iotab
.next:  cs lodsw                ; port
        cmp     ax, 0FFFFh
        je      .done
        mov     dx, ax
        cs lodsb
        out     dx, al
        jmp     short .next
.done:

; ---- the first 64 KB, before there is a stack ------------------------------
        xor     ax, ax
        mov     ds, ax
        mov     es, ax
        mov     ax, 5AA5h
        mov     bp, .p1
        jmp     fill64
.p1:    mov     ax, 0A55Ah
        mov     bp, .p2
        jmp     fill64
.p2:    xor     ax, ax
        mov     bp, .p3
        jmp     fill64
.p3:    mov     ax, 30h
        mov     ss, ax
        mov     sp, 0FEh
        mov     word [TSEG], 0A000h

        call    gdc_init
        call    vram_clear
        mov     al, 0Dh         ; both displays on
        out     62h, al
        call    memsw_init
        call    chime

; ---- conventional memory ---------------------------------------------------
; Bits 0-2 of memory switch 3 (A3FEAh) say how many 128 KB blocks above the
; first 128 KB are fitted.
        mov     ax, 0A000h
        mov     es, ax
        mov     al, [es:3FEAh]
        and     ax, 7
        cmp     al, 4
        jbe     .sw
        mov     al, 4
.sw:    inc     ax
        add     ax, ax          ; 64 KB blocks in all
        mov     cx, ax
        mov     bx, 1           ; blocks good so far
        mov     si, msg_mem
        xor     di, di
        call    print
.conv:  test    bl, 1           ; the figure moves in 128 KB steps
        jnz     .same
        push    cx
        mov     ax, bx
        shl     ax, 6
        mov     di, COL_KB*2
        call    number3
        pop     cx
.same:  cmp     bx, cx
        jae     .ext
        push    cx
        mov     ax, bx
        shl     ax, 12
        mov     es, ax
        mov     ax, 5AA5h
        mov     bp, .q1
        jmp     fill64
.q1:    mov     ax, 0A55Ah
        mov     bp, .q2
        jmp     fill64
.q2:    xor     ax, ax
        mov     bp, .q3
        jmp     fill64
.q3:    pop     cx
        inc     bx
        jmp     short .conv

; ---- extended memory -------------------------------------------------------
.ext:   in      al, 42h
        test    al, 02h         ; a V30 has none
        jnz     .noext
        call    ext_count
.noext: mov     cx, LOOK        ; leave it readable
.look:  call    vsync
        loop    .look

; ---- hand over -------------------------------------------------------------
        call    vram_clear
        xor     ax, ax
        mov     es, ax
        mov     di, GDT         ; our scratch
        mov     cx, 40h
        rep stosw
        call    work_area
        mov     al, 0Fh         ; SHUT0 = 1: a normal start
        out     37h, al
        mov     al, 0Ah
        out     37h, al
        mov     word [04F8h], 0EAEEh    ; OUT DX,AL / JMP FAR FD80:0002
        mov     word [04FAh], 0002h
        mov     word [04FCh], 0FD80h
        mov     dx, 043Dh
        mov     al, 12h
        jmp     0:04F8h

; Fill ES:0-FFFF with AX and read it back. Returns to BP; no stack, because
; the first block it tests is where the stack goes. Uses CX, DI.
fill64: xor     di, di
        mov     cx, 8000h
        rep stosw
        mov     cx, 8000h
        repe scasw
        jne     .bad
        jmp     bp
.bad:   mov     ax, 0A000h      ; no stack may exist: write it by hand
        mov     es, ax
        mov     si, msg_bad
        xor     di, di
.b1:    cs lodsb
        test    al, al
        jz      $
        xor     ah, ah
        mov     byte [es:di+2000h], ATTR
        stosw
        jmp     short .b1

; ---- extended memory count, in protected mode ------------------------------
; Each 64 KB block from 1 MB up is cleared and read back; the first that does
; not hold is the end. 0000:0401h takes the size in 128 KB units, which the
; BIOS (INT 1Fh), HIMEM and DOS read.
ext_count:
        xor     ax, ax
        mov     es, ax
        mov     si, gdt_rom
        mov     di, GDT
        mov     cx, (gdt_end-gdt_rom)/2
.g:     cs lodsw
        stosw
        loop    .g
        mov     al, 0Eh         ; SHUT0 = 0: the reset comes back to us
        out     37h, al
        push    cs
        push    word .back
        mov     [RESUME], sp
        mov     [RESUME+2], ss
        xor     al, al
        out     0F2h, al        ; A20 on
        lgdt    [cs:gdtr]
        smsw    ax
        or      al, 1
        lmsw    ax
        jmp     SEL_CS:.pm
.pm:    mov     ax, SEL_LOW
        mov     ds, ax
        mov     ss, ax
        mov     sp, 0F00h
        mov     word [TSEG], SEL_TXT
        xor     bx, bx          ; good blocks
.blk:   mov     al, bl
        add     al, 10h
        cmp     al, 0F0h        ; 15 MB and up is not memory
        jae     .end
        mov     [GDT+SEL_EXT+4], al
        mov     ax, SEL_EXT
        mov     es, ax
        ; is anything there? two patterns, the other word driven in between
        mov     word [es:0], 5AA5h
        mov     word [es:2], 0A55Ah
        cmp     word [es:0], 5AA5h
        jne     .end
        cmp     word [es:2], 0A55Ah
        jne     .end
        xor     ax, ax
        xor     di, di
        mov     cx, 8000h
        rep stosw
        xor     di, di
        mov     cx, 8000h
        repe scasw
        jne     .end
        inc     bx
        test    bl, 1
        jnz     .blk
        push    bx              ; "+ nnnnKB OK" from the OK onwards
        mov     si, msg_plus
        mov     di, COL_EXT*2
        call    print
        mov     ax, bx
        shl     ax, 6
        call    number
        mov     si, msg_kbok
        call    print
        pop     bx
        jmp     short .blk
.end:   shr     bx, 1
        mov     [0401h], bl
        xor     al, al
        out     0F0h, al        ; a 286 leaves protected mode by a reset
        jmp     short $
.back:  mov     al, 0Fh
        out     37h, al
        mov     word [TSEG], 0A000h
        ret

; ---- display ---------------------------------------------------------------
; A GDC command: SI -> count, command, parameters; BX = command port.
gdc_put:
        cs lodsb
        xor     ah, ah
        mov     cx, ax
        jcxz    .r
        mov     dx, bx          ; command
.b:     push    cx
        push    dx
        lea     dx, [bx-2]
        mov     cx, 2000        ; FIFO empty, but never wait for ever
.w:     in      al, dx
        test    al, 04h
        loopz   .w
        pop     dx
        pop     cx
        cs lodsb
        out     dx, al
        lea     dx, [bx-2]      ; the rest are parameters
        loop    .b
        jmp     short gdc_put
.r:     ret

gdc_init:
        mov     si, gdc_text
        mov     bx, 62h
        call    gdc_put
        mov     si, gdc_graph
        mov     bx, 0A2h
        call    gdc_put
        mov     si, palette     ; the 16-colour palette, then 8 colours again
        mov     al, 01h
        out     6Ah, al
        xor     bx, bx
.c:     mov     al, bl
        out     0A8h, al
        mov     dx, 0AAh        ; green, red, blue
.g:     cs lodsb
        out     dx, al
        add     dx, 2
        cmp     dx, 0B0h
        jne     .g
        inc     bx
        cmp     bl, 16
        jne     .c
        mov     al, 00h
        out     6Ah, al
        mov     si, digital
        mov     dx, 0A8h
.d:     cs lodsb
        out     dx, al
        add     dx, 2
        cmp     dx, 0B0h
        jne     .d
        ret

; Wait for the start of the vertical retrace, or about 40 ms.
vsync:  push    ax
        push    cx
        mov     cx, 0FFFFh
.a:     in      al, 60h
        test    al, 20h
        loopnz  .a
        mov     cx, 0FFFFh
.b:     in      al, 60h
        test    al, 20h
        loopz   .b
        pop     cx
        pop     ax
        ret

vram_clear:
        push    es
        mov     ax, 0A000h
        mov     es, ax
        xor     di, di
        mov     ax, 0020h
        mov     cx, 1000h
        rep stosw
        mov     ax, ATTR        ; up to A3FDF: the memory switch follows
        mov     cx, 0FF0h
        rep stosw
        mov     al, 01h         ; plane E is memory only in 16-colour mode
        out     6Ah, al
        mov     dx, 1           ; both graphics pages, page 0 last
.page:  mov     al, dl
        out     0A6h, al
        mov     ax, 0A800h
        call    .zero8          ; blue
        mov     ax, 0B000h
        call    .zero8          ; red
        mov     ax, 0B800h
        call    .zero8          ; green
        mov     ax, 0E000h
        call    .zero8          ; intensity
        dec     dx
        jns     .page
        xor     al, al
        out     6Ah, al
        pop     es
        ret
.zero8: mov     es, ax
        xor     ax, ax
        xor     di, di
        mov     cx, 4000h
        rep stosw
        ret

; CS:SI -> zero-terminated text, DI = offset in the text VRAM; DI advances.
print:  push    es
        mov     es, [TSEG]
.c:     cs lodsb
        test    al, al
        jz      .r
        xor     ah, ah
        mov     byte [es:di+2000h], ATTR
        stosw
        jmp     short .c
.r:     pop     es
        ret

; AX in decimal, five places, right-aligned at DI; DI advances.
number: push    es
        push    bx
        mov     es, [TSEG]
        mov     bx, 10
        mov     cx, 5
        push    di
        add     di, 8
.d:     xor     dx, dx
        div     bx
        add     dl, '0'
        xor     dh, dh
        mov     [es:di], dx
        mov     byte [es:di+2000h], ATTR
        sub     di, 2
        dec     cx
        test    ax, ax
        jnz     .d
        jcxz    .r
.s:     mov     word [es:di], ' '
        sub     di, 2
        loop    .s
.r:     pop     di
        add     di, 10
        pop     bx
        pop     es
        ret

; AX in decimal, three places with leading zeros, at DI.
number3:
        push    es
        push    bx
        mov     es, [TSEG]
        mov     bx, 10
        mov     cx, 3
        add     di, 4
.d:     xor     dx, dx
        div     bx
        add     dl, '0'
        xor     dh, dh
        mov     [es:di], dx
        sub     di, 2
        loop    .d
        pop     bx
        pop     es
        ret

; DIP switch 2-5 (port 31h bit 4) asks for the memory switch's defaults
; (np21w bios/bios.c msw_default).
memsw_init:
        in      al, 31h
        test    al, 10h
        jz      .r
        mov     al, 0Dh         ; writable
        out     68h, al
        push    es
        mov     ax, 0A000h
        mov     es, ax
        mov     si, .def
        mov     di, 3FE2h
        mov     cx, 8
.n:     cs lodsb
        mov     [es:di], al
        add     di, 4
        loop    .n
        pop     es
        mov     al, 0Ch
        out     68h, al
.r:     ret
.def:   db      48h, 05h, 04h, 00h, 01h, 00h, 00h, 6Eh

; The two-tone start-up sound, timed by the display (9 frames, 160 ms each),
; so that it is the same at every CPU speed.
chime:  mov     bx, 1229        ; 2.4576 MHz / 2 kHz
        in      al, 42h
        test    al, 20h
        jz      .clk
        mov     bx, 998         ; 1.9968 MHz
.clk:   call    .tone
        mov     al, 06h         ; buzzer on
        out     37h, al
        call    .hold
        shl     bx, 1
        call    .tone
        call    .hold
        mov     al, 07h
        out     37h, al
        shr     bx, 1
.tone:  mov     al, 76h
        out     77h, al
        mov     al, bl
        out     73h, al
        mov     al, bh
        out     73h, al
        ret
.hold:  mov     cx, TONE
.h:     call    vsync
        loop    .h
        ret

; ---- what the BIOS expects in its work area --------------------------------
; (np21w bios/bios.c bios_reinitbyswitch, bios/biosmem.h)
work_area:
        mov     byte [0480h], 41h       ; an 80286
        mov     byte [0500h], 01h
        mov     ax, 0A000h
        mov     es, ax
        mov     ah, [es:3FEAh]          ; conventional memory, 128 KB units - 1
        and     ah, 7
        or      ah, 20h
        in      al, 42h
        mov     dl, al
        and     dl, 20h                 ; the 8 MHz clock family
        shl     dl, 2
        or      ah, dl
        test    al, 02h
        jz      .286
        or      ah, 40h                 ; a V30
        mov     byte [0480h], 40h
.286:   mov     [0501h], ah
        ret

; ---- data ------------------------------------------------------------------
; The line the machine's users know: "MEMORY 640KB OK", and with extended
; memory "MEMORY 640KB + 8192KB OK".
COL_KB  equ     7
COL_EXT equ     13
msg_mem db      "MEMORY 000KB OK", 0
msg_plus db     "+", 0
msg_kbok db     "KB OK", 0
msg_bad db      "MEMORY ERROR", 0

%macro  io 2
        dw      %1
        db      %2
%endmacro
iotab:  ; system port and printer PPIs: modes, buzzer off, SHUT0 = 1
        io      37h, 92h
        io      37h, 07h
        io      37h, 0Dh
        io      46h, 82h
        io      46h, 0Fh
        io      37h, 0Ch
        io      37h, 0Fh
        io      37h, 0Ah
        io      50h, 00h        ; NMI off
        io      7FDFh, 93h      ; bus mouse PPI
        ; DMA: banks do not carry, all channels stopped
        io      29h, 00h
        io      29h, 01h
        io      29h, 02h
        io      29h, 03h
        io      1Bh, 00h
        io      27h, 00h
        io      21h, 00h
        io      23h, 00h
        io      25h, 00h
        io      11h, 40h
        ; timers: tick, buzzer, serial
        io      77h, 30h
        io      71h, 00h
        io      71h, 00h
        io      77h, 76h
        io      73h, 0CDh
        io      73h, 04h
        io      77h, 0B6h
        ; interrupts: vectors 08h and 10h, slave on IR7
        io      00h, 11h
        io      02h, 08h
        io      02h, 80h
        io      02h, 1Dh
        io      08h, 11h
        io      0Ah, 10h
        io      0Ah, 07h
        io      0Ah, 09h
        io      02h, 0FFh       ; all masked: the BIOS opens what it uses
        io      0Ah, 0FFh
        ; display: 80x25 colour text, 400-line graphics, nothing fancy
        io      68h, 00h
        io      68h, 02h
        io      68h, 04h
        io      68h, 07h
        io      68h, 09h
        io      68h, 0Ah
        io      68h, 0Ch
        io      6Ah, 00h        ; 8 colours
        io      6Ah, 07h        ; (EGC off, behind its own lock)
        io      6Ah, 04h
        io      6Ah, 06h
        io      70h, 00h
        io      72h, 0Fh
        io      74h, 10h
        io      76h, 00h
        io      78h, 00h
        io      7Ah, 00h
        io      7Ch, 00h        ; GRCG off
        io      6Ch, 00h        ; border
        io      0A4h, 00h       ; graphics page shown, page accessed
        io      0A6h, 00h
        io      68h, 0Fh        ; display enable
        dw      0FFFFh

digital db      37h, 15h, 26h, 04h      ; colour n is n
palette:
%assign n 0
%rep 8
        db      ((n>>2)&1)*7, ((n>>1)&1)*7, (n&1)*7
%assign n n+1
%endrep
        db      4, 4, 4
%assign n 1
%rep 7
        db      ((n>>2)&1)*15, ((n>>1)&1)*15, (n&1)*15
%assign n n+1
%endrep

; GDC programs: length, command, parameters.
gdc_text:
        db      1, 00h
        db      9, 0Eh, 10h, 4Eh, 07h, 25h, 07h, 07h, 90h, 65h  ; SYNC
        db      1, 6Fh                                          ; master
        db      2, 47h, 80                                      ; PITCH
        db      4, 4Bh, 0Fh, 0C0h, 7Bh                          ; CSRFORM
        db      2, 46h, 00h                                     ; ZOOM
        db      17, 70h, 00h, 00h, 0F0h, 1Fh                    ; SCROLL
        db      00h, 00h, 10h, 00h, 00h, 00h, 10h, 00h
        db      00h, 00h, 10h, 00h
        db      4, 49h, 00h, 00h, 00h                           ; CSRW
        db      0
gdc_graph:
        db      1, 00h
        db      9, 0Eh, 06h, 26h, 03h, 11h, 83h, 07h, 90h, 65h
        db      1, 6Eh                                          ; slave
        db      2, 47h, 40
        db      4, 4Bh, 01h, 00h, 00h
        db      2, 46h, 00h
        db      9, 70h, 00h, 00h, 00h, 19h, 00h, 00h, 00h, 19h
        db      1, 0Ch                                          ; stopped
        db      0

        align   2
gdtr:   dw      gdt_end-gdt_rom-1
        dd      GDT
gdt_rom: dw     0, 0, 0, 0
        dw      0FFFFh, 8000h, 9A0Fh, 0         ; F8000
        dw      0FFFFh, 0000h, 9200h, 0         ; 00000
        dw      0FFFFh, 0000h, 920Ah, 0         ; A0000
        dw      0FFFFh, 0000h, 9210h, 0         ; the block under test
gdt_end:

        times   7FF0h-($-$$) db 0
        jmp     CSEG:start
        times   8000h-($-$$) db 0
