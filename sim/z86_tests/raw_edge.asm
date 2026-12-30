; SPDX-License-Identifier: GPL-3.0-or-later
; raw_edge -- accesses that straddle two worlds (PM286 build): a word at
; FFFFFh with A20 open (its second byte is extended memory), the last byte
; of extended memory (2FFFFFh with EXT_MB=2; byte instructions read words),
; and np21w's word-I/O termination on the ports z86 itself has to know
; (io/iocore16.tbl): odd ports, and AH kept by a word IN from D0-DE.
;
; The bench's I/O space is its memory: port nn is byte 0:00nn.
;
; Results at 0600h (expected bytes in scripts/sim_z86_tests.sh):
;   600 FFFF:0010 after a WORD out to F2 (A20 still closed: wraps)  CD AB
;   602 word at FFFFF, written then read                            12 34
;   604 word at 0000:0000 (nothing wrapped)                         CD AB
;   606 byte at 100000h / byte at FFFFFh                            34 12
;   608 IN AX,01h (terminated)                                      88 25
;   60A IN AX,D8h with AH = 12h                                     77 12
;   60C IN AX,71h (low byte only)                                   66 FF
;   60E OUT 09h,AX: ports 09h and 0Ah as they were                  11 22
;   610 OUT 71h,AX: port 71h written, 72h as it was                 44 55
;   612 the word at 100000h, whole again after it all               34 A7
;   614 byte at 2FFFFFh, written and read as a byte                 5A
;   615 word at 2FFFFFh, written 7B6Ch                              6C FF
;   617 done marker                                                 A5
bits 16
cpu 286
org 0x400
    cli
    xor ax,ax
    mov ds,ax
    mov es,ax
    mov ss,ax
    mov sp,0x0800
    mov word [0x0000],0xABCD
    mov word [0x0009],0x2211
    mov word [0x0071],0x5566
    mov byte [0x00D8],0x77
    out 0xF2,ax                 ; TERM_WORD: goes nowhere
    mov ax,0xFFFF
    mov ds,ax
    mov ax,[0x0010]
    mov [es:0x0600],ax
    out 0xF2,al                 ; A20 open
    mov byte [0x0011],0xA7      ; 100001h
    mov word [0x000F],0x3412
    mov ax,[0x000F]
    mov [es:0x0602],ax
    mov ax,[es:0x0000]
    mov [es:0x0604],ax
    mov al,[0x0010]
    mov [es:0x0606],al
    mov al,[0x000F]
    mov [es:0x0607],al
    in  ax,0x01
    mov [es:0x0608],ax
    mov ax,0x1234
    in  ax,0xD8
    mov [es:0x060A],ax
    in  ax,0x71
    mov [es:0x060C],ax
    mov ax,0x9944
    out 0x09,ax
    in  al,0x09
    mov [es:0x060E],al
    in  al,0x0A
    mov [es:0x060F],al
    mov ax,0x9944
    out 0x71,ax
    in  al,0x71
    mov [es:0x0610],al
    in  al,0x72
    mov [es:0x0611],al
    mov ax,[0x0010]
    mov [es:0x0612],ax
    ; ---- the top of extended memory, through a protected-mode segment
    xor ax,ax
    mov ds,ax
    cld
    mov si,gdt
    mov di,0x2000
    mov cx,(gdt_end-gdt)/2
    rep movsw
    mov si,gdtr
    lgdt [si]
    mov ax,1
    lmsw ax
    jmp 0x08:pm_entry
pm_entry:
    mov ax,0x10
    mov ds,ax                   ; 2F0001h: FFFE is the last byte
    mov ax,0x18
    mov es,ax                   ; base 600h
    mov byte [0xFFFE],0x5A
    mov al,[0xFFFE]
    mov [es:0x14],al
    mov word [0xFFFE],0x7B6C
    mov ax,[0xFFFE]
    mov [es:0x15],ax
    mov byte [es:0x17],0xA5
    hlt
align 2
gdtr:   dw 0x001F
        dd 0x002000
gdt:
    dq 0
    db 0xFF,0xFF, 0x00,0x00,0x00, 0x9B, 0,0      ; 08 code, base 0
    db 0xFF,0xFF, 0x01,0x00,0x2F, 0x93, 0,0      ; 10 2F0001h
    db 0xFF,0xFF, 0x00,0x06,0x00, 0x93, 0,0      ; 18 600h
gdt_end:
