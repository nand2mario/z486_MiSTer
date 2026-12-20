; VGA3.COM - three things every IBM-compatible VGA does, checked on the machine it runs on.
;   nasm -f bin -o VGA3.COM vga3.asm
;
; Runs on any PC with a VGA, a real one included (8086 code, DOS 2 or later, colour or mono VGA).
; A real VGA and a correct emulation pass all three; each test stands for one defect found in the
; VGA model of the ao486 / z486 FPGA cores by reading its code (2026-11-18):
;
;   1. The CRTC index register can be read back, at 3D4h and at 3B4h alike. The program flips
;      bit 0 of the Miscellaneous Output register for a moment (interrupts off), which moves the
;      CRTC to the other pair of addresses, writes two index values there and reads them back.
;      Skipped when a monochrome adapter is installed beside the VGA (it owns 3B4h).
;   2. Write mode 3 sends the set/reset value through the logical function (replace, AND, OR, XOR
;      with the latches), as write modes 0 and 2 do. In mode 0Dh one byte beyond the picture is
;      filled plane by plane, written in write mode 3 with each function, and read back.
;   3. The Character Map Select register shows the font block it names, also when both of its
;      fields name the same block. A copy of the ROM font whose letters F, I and L look like P, S
;      and S goes into font block 1, so the four letters "FAIL" read "PASS" when block 1 is on
;      screen. Three screens: both fields on block 1; only the field for bright characters; only
;      the field for normal characters. You look and answer y or n.
;
;   VGA3        all three tests, then a report
;   VGA3 B      batch: no questions; the font screens stay up for three seconds each and are not
;               judged. The report goes through DOS, so "VGA3 B > RESULT.TXT" keeps it.
; ERRORLEVEL = number of failed tests (0 to 3), 255 without a VGA.
        bits 16
        cpu 8086
        org 100h

start:  cld
        mov si, 81h
.arg:   lodsb
        cmp al, ' '
        je .arg
        and al, 0DFh
        cmp al, 'B'
        jne .vgaq
        mov byte [batch], 1
.vgaq:  mov ax, 1A00h                   ; display combination code: 7 or 8 = VGA
        int 10h
        cmp al, 1Ah
        jne .novga
        cmp bl, 7
        je .vga
        cmp bl, 8
        je .vga
.novga: mov dx, m_novga
        call puts
        mov ax, 4CFFh
        int 21h
.vga:   mov [dcc], bx
        call t_crtc
        call t_wm3
        call t_font
        call report
        mov al, [failed]
        mov ah, 4Ch
        int 21h

; ---------------------------------------------------------------- 1. CRTC index read-back
t_crtc: mov bx, [dcc]
        cmp bl, 1                       ; a monochrome adapter with its display: 3B4h is not ours
        je .skip
        cmp bh, 1
        je .skip
        cli
        mov dx, 3CCh
        in al, dx
        mov [misc], al
        mov dx, 3D4h
        test al, 1
        jnz .have
        mov dx, 3B4h
.have:  mov [port_use], dx
        in al, dx
        mov [idx_save], al
        call idx_test                   ; the addresses in use
        mov [r_use], al
        mov [got_use], ah
        mov al, [misc]                  ; the other pair: flip the I/O address select bit
        xor al, 1
        mov dx, 3C2h
        out dx, al
        mov dx, [port_use]
        xor dx, 60h                     ; 3D4h <-> 3B4h
        mov [port_alt], dx
        call idx_test
        mov [r_alt], al
        mov [got_alt], ah
        mov al, [misc]
        mov dx, 3C2h
        out dx, al
        mov dx, [port_use]
        mov al, [idx_save]
        out dx, al
        sti
        ret
.skip:  mov byte [r_use], 2
        mov byte [r_alt], 2
        ret

idx_test:                               ; DX = index port -> AL = 0 pass / 1 fail, AH = the value read on a failure
        mov bl, 0Ah
        call .one
        jne .bad
        mov bl, 15h
        call .one
        jne .bad
        xor ax, ax
        ret
.bad:   mov al, 1
        ret
.one:   mov al, bl
        out dx, al
        jmp short $+2
        in al, dx
        mov ah, al
        and al, 1Fh
        cmp al, bl
        ret

; ---------------------------------------------------------------- 2. write mode 3 and the logical function
t_wm3:  mov ax, 000Dh                   ; 320x200, 16 colours, planar
        int 10h
        mov ax, 0A000h
        mov es, ax
        mov di, 3000h                   ; a byte below the picture's 8000
        xor bx, bx                      ; BX = function 0 replace, 1 AND, 2 OR, 3 XOR
.func:  mov ax, 0005h                   ; graphics 05h = 00h: write mode 0, read mode 0
        call gcw
        mov ax, 0003h                   ; 03h = 00h: no rotate, replace
        call gcw
        mov ax, 0001h                   ; 01h = 00h: enable set/reset off
        call gcw
        mov ax, 0FF08h                  ; 08h = FFh: bit mask
        call gcw
        xor si, si                      ; SI = plane
.fill:  mov cx, si
        mov ah, 1
        shl ah, cl
        mov al, 2                       ; sequencer 02h: this plane only
        call sqw
        mov al, [fill+si]
        mov [es:di], al
        inc si
        cmp si, 4
        jb .fill
        mov ax, 0F02h                   ; all four planes
        call sqw
        mov ax, 0500h                   ; graphics 00h = 05h: set/reset value, planes 0 and 2
        call gcw
        mov ax, 0305h                   ; 05h = 03h: write mode 3
        call gcw
        mov ah, bl                      ; 03h: the function in bits 4:3
        shl ah, 1
        shl ah, 1
        shl ah, 1
        mov al, 3
        call gcw
        mov al, [es:di]                 ; load the latches
        mov byte [es:di], 3Ch           ; the write under test: mask 3Ch
        mov ax, 0005h                   ; read mode 0 again
        call gcw
        xor si, si
.rd:    mov ax, si
        mov ah, al
        mov al, 4                       ; graphics 04h: read map select
        call gcw
        mov al, [es:di]
        push bx
        shl bx, 1
        shl bx, 1
        add bx, si
        mov [got+bx], al
        pop bx
        inc si
        cmp si, 4
        jb .rd
        inc bx
        cmp bx, 4
        jb .func
        mov ax, 0003h                   ; function replace; the mode set restores the rest
        call gcw
        mov ax, 0003h
        int 10h
        push ds
        pop es
        xor bx, bx
.cmp:   mov si, got
        mov di, expect
        mov ax, bx
        shl ax, 1
        shl ax, 1
        add si, ax
        add di, ax
        mov cx, 4
        repe cmpsb
        mov al, 0
        je .ok
        mov al, 1
.ok:    mov [r_wm3+bx], al
        inc bx
        cmp bx, 4
        jb .cmp
        ret
gcw:    mov dx, 3CEh
        out dx, ax
        ret
sqw:    mov dx, 3C4h
        out dx, ax
        ret

; ---------------------------------------------------------------- 3. font block select
t_font: mov ax, 1130h                   ; the ROM's 8x16 font
        mov bh, 06h
        int 10h                         ; ES:BP
        push ds
        push es
        pop ds
        mov si, bp
        pop es
        push es
        mov di, font
        mov cx, 4096/2
        rep movsw
        pop ds
        mov si, font + 'P'*16           ; in the copy the letters of "FAIL" get the shapes of "PASS"
        mov di, font + 'F'*16
        call .glyph
        mov si, font + 'S'*16
        mov di, font + 'I'*16
        call .glyph
        mov si, font + 'S'*16
        mov di, font + 'L'*16
        call .glyph
        mov ax, 1100h                   ; load it into font block 1
        mov bx, 1001h                   ; 16 bytes a character, block 1
        mov cx, 0100h
        xor dx, dx
        mov bp, font
        int 10h
        mov word [scr], 0
.sub:   call cls
        mov bx, [scr]
        mov ax, 1103h                   ; Character Map Select
        mov bl, [fsel+bx]
        int 10h
        mov dx, 0102h
        call setcur
        mov dx, m_f1
        call bputs
        mov al, [scr]
        add al, '1'
        call bputc
        mov dx, m_f2
        call bputs
        mov dx, 0302h
        call setcur
        mov bx, [scr]
        shl bx, 1
        mov dx, [fdesc+bx]
        call bputs
        mov dx, 0506h
        call setcur
        mov al, '['
        call bputc
        push ds
        pop es
        mov bx, [scr]                   ; the four letters, in the attribute this screen is about
        mov bl, [fattr+bx]
        mov bh, 0
        mov ax, 1301h
        mov cx, 4
        mov dx, 0507h
        mov bp, s_fail
        int 10h
        mov dx, m_f3
        call bputs
        cmp byte [batch], 0
        jne .wait
        mov dx, 0702h
        call setcur
        mov dx, m_f4
        call bputs
.key:   xor ax, ax
        int 16h
        or al, 20h
        mov ah, 0
        cmp al, 'y'
        je .ans
        mov ah, 1
        cmp al, 'n'
        jne .key
        jmp short .ans
.wait:  xor ax, ax                      ; batch: three seconds on screen, not judged
        int 1Ah
        mov bx, dx
.tick:  xor ax, ax
        int 1Ah
        sub dx, bx
        cmp dx, 55
        jb .tick
        mov ah, 2
.ans:   mov bx, [scr]
        mov [r_font+bx], ah
        inc word [scr]
        cmp word [scr], 3
        jb .sub
        mov ax, 1103h                   ; block 0 for both sets again
        mov bl, 0
        int 10h
        call cls
        ret
.glyph: mov cx, 16
        rep movsb
        ret

cls:    mov ax, 0600h
        mov bh, 07h
        xor cx, cx
        mov dx, 184Fh
        int 10h
        xor dx, dx
setcur: mov ah, 2                       ; DH = row, DL = column
        mov bh, 0
        int 10h
        ret
bputc:  push si                         ; through the BIOS: stays on screen when DOS output is redirected
        push bp
        mov ah, 0Eh
        mov bx, 0007h
        int 10h
        pop bp
        pop si
        ret
bputs:  mov si, dx
.l:     lodsb
        cmp al, '$'
        je .e
        call bputc
        jmp .l
.e:     ret

; ---------------------------------------------------------------- the report (through DOS)
report: mov dx, m_head
        call puts
        ; 1
        mov dx, m_t1
        call puts
        mov ax, [port_use]
        mov bl, [r_use]
        mov bh, [got_use]
        call .port
        mov ax, [port_alt]
        mov bl, [r_alt]
        mov bh, [got_alt]
        call .port
        mov al, [r_use]
        or al, [r_alt]
        call .count
        ; 2
        mov dx, m_t2
        call puts
        xor si, si
.f:     mov bx, si
        shl bx, 1
        mov dx, [fname+bx]
        call puts
        mov al, [r_wm3+si]
        call verdict
        inc si
        cmp si, 4
        jb .f
        call crlf
        xor si, si
.fd:    cmp byte [r_wm3+si], 0
        je .fn
        mov dx, m_ind
        call puts
        mov bx, si
        shl bx, 1
        mov dx, [fname+bx]
        call puts
        mov dx, m_left
        call puts
        mov bx, got
        call .four
        mov dx, m_vga
        call puts
        mov bx, expect
        call .four
        call crlf
.fn:    inc si
        cmp si, 4
        jb .fd
        mov al, [r_wm3]
        or al, [r_wm3+1]
        or al, [r_wm3+2]
        or al, [r_wm3+3]
        call .count
        ; 3
        mov dx, m_t3
        call puts
        xor si, si
.s:     mov dx, m_ind
        call puts
        mov bx, si
        shl bx, 1
        mov dx, [fshort+bx]
        call puts
        mov al, [r_font+si]
        call verdict
        call crlf
        inc si
        cmp si, 3
        jb .s
        mov al, [r_font]
        or al, [r_font+1]
        or al, [r_font+2]
        call .count
        ; the bottom line
        call crlf
        mov al, [failed]
        test al, al
        jnz .some
        mov dx, m_allok
        jmp puts
.some:  add al, '0'
        call putc
        mov dx, m_nfail
        jmp puts

.count: test al, 1                      ; AL = the test's results ORed: bit 0 set = something failed
        jz .c0
        inc byte [failed]
.c0:    ret

.port:  push bx                         ; AX = port, BL = result, BH = value read
        push ax
        mov dx, m_at
        call puts
        pop ax
        call hex16
        mov dx, m_h
        call puts
        pop bx
        mov al, bl
        push bx
        call verdict
        pop bx
        cmp bl, 1
        jne .pe
        mov dx, m_read
        call puts
        mov al, bh
        call hex8
        mov dx, m_wrote
        call puts
.pe:    jmp crlf

.four:  mov ax, si                      ; four bytes of row SI from the table at BX
        shl ax, 1
        shl ax, 1
        add bx, ax
        mov cx, 4
.fo:    mov al, [bx]
        push bx
        push cx
        call hex8
        mov al, ' '
        call putc
        pop cx
        pop bx
        inc bx
        loop .fo
        ret

verdict:                                ; AL = 0 PASS, 1 FAIL, 2 not judged / skipped
        mov dx, m_pass
        cmp al, 0
        je puts
        mov dx, m_fail
        cmp al, 1
        je puts
        mov dx, m_skip
puts:   mov ah, 9
        int 21h
        ret
putc:   mov dl, al
        mov ah, 2
        int 21h
        ret
crlf:   mov dx, m_crlf
        jmp puts
hex16:  push ax
        mov al, ah
        call hex8
        pop ax
hex8:   push ax
        mov cl, 4
        shr al, cl
        call .n
        pop ax
        and al, 0Fh
.n:     add al, '0'
        cmp al, '9'
        jbe putc
        add al, 7
        jmp putc

; ---------------------------------------------------------------- data
batch   db 0
failed  db 0
dcc     dw 0
misc    db 0
idx_save db 0
port_use dw 3D4h
port_alt dw 3B4h
r_use   db 2
r_alt   db 2
got_use db 0
got_alt db 0
scr     dw 0
fill    db 0AAh, 0CCh, 0F0h, 00Fh       ; what planes 0 to 3 hold before the write
;        with set/reset 5 (FFh in planes 0 and 2), mask 3Ch:  replace           AND               OR                XOR
expect  db 0BEh,0C0h,0FCh,003h, 0AAh,0C0h,0F0h,003h, 0BEh,0CCh,0FCh,00Fh, 096h,0CCh,0CCh,00Fh
got     times 16 db 0
r_wm3   times 4 db 0
r_font  times 3 db 2
fsel    db 05h, 04h, 01h                ; Character Map Select: both on block 1; bright set; normal set
fattr   db 07h, 0Fh, 07h                ; the attribute of the four letters
fdesc   dw m_d1, m_d2, m_d3
fshort  dw m_s1, m_s2, m_s3
fname   dw m_n0, m_n1, m_n2, m_n3
s_fail  db 'FAIL'
m_novga db 'VGA3 needs a VGA.', 13, 10, '$'
m_f1    db 'vga3, font screen $'
m_f2    db ' of 3$'
m_f3    db ']   <- must read PASS$'
m_f4    db 'does the bracket read PASS? (y/n) $'
m_d1    db 'both character sets on font block 1  (int 10h ax=1103h bl=05h)$'
m_d2    db 'the set for bright characters on block 1, the other on block 0  (bl=04h)$'
m_d3    db 'the set for normal characters on block 1, the other on block 0  (bl=01h)$'
m_head  db 'VGA3: three things a VGA does', 13, 10, 13, 10, '$'
m_t1    db '1. the CRTC index register reads back', 13, 10, '$'
m_at    db '     at $'
m_h     db 'h: $'
m_read  db '  (read $'
m_wrote db ' after writing 0A or 15)$'
m_t2    db '2. write mode 3 uses the logical function', 13, 10, '    $'
m_n0    db ' replace: $'
m_n1    db ' AND: $'
m_n2    db ' OR: $'
m_n3    db ' XOR: $'
m_left  db 'left $'
m_vga   db 'in planes 0-3, a VGA leaves $'
m_t3    db '3. the Character Map Select register shows the font block it names', 13, 10, '$'
m_s1    db 'both sets on block 1: $'
m_s2    db 'bright set on block 1: $'
m_s3    db 'normal set on block 1: $'
m_ind   db '     $'
m_pass  db 'PASS$'
m_fail  db 'FAIL$'
m_skip  db 'not judged$'
m_allok db 'All three as on a VGA.', 13, 10, '$'
m_nfail db ' of the 3 tests FAILED.', 13, 10, '$'
m_crlf  db 13, 10, '$'

section .bss
font:   resb 4096
