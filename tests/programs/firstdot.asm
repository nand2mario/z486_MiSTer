; FIRSTDOT.COM - is the first column of an 800x600 picture on the screen?
;   nasm -f bin -o FIRSTDOT.COM firstdot.asm
;
; Sets VESA mode 102h (800x600, 16 colours), then 103h (800x600, 256 colours), and draws the
; same picture in each: a white line along the top and the bottom row, and four white vertical
; lines at each side, in columns 0, 2, 4, 6 and 793, 795, 797, 799. A key goes on to the second
; picture, another key back to DOS.
;
; A VGA card shows four lines at the left edge, as at the right. With the first picture dot
; missing (tests/tb_vga_first_dot.sv has the cause) there are three at the left, and the top
; and bottom lines start one dot in.
;
; Needs a VESA BIOS with modes 102h and 103h and a 64 KB window at A000h. 8086 code.
        bits 16
        cpu 8086
        org 100h

start:  cld
        ; ---- 102h: four planes, 100 bytes a line, the whole picture inside one 64 KB window.
        ; After the mode set all planes are enabled and the bit mask is FFh: a byte written
        ; makes its 1 bits colour 15 and its 0 bits colour 0.
        mov ax, 4F02h
        mov bx, 0102h
        int 10h
        cmp ax, 004Fh
        jne novbe
        mov ax, 0A000h
        mov es, ax
        xor di, di                      ; top row
        mov cx, 100
        mov al, 0FFh
        rep stosb
        mov di, 599 * 100               ; bottom row
        mov cx, 100
        rep stosb
        mov di, 100                     ; rows 1 to 598
        mov cx, 598
.row:   mov byte [es:di], 0AAh          ; columns 0, 2, 4, 6
        mov byte [es:di + 99], 55h      ; columns 793, 795, 797, 799
        add di, 100
        loop .row
        call key

        ; ---- 103h: one byte a pixel, banked through window A
        push ds
        pop es
        mov ax, 4F01h                   ; mode information: granularity, window segment, line length
        mov cx, 0103h
        mov di, modeinfo
        int 10h
        cmp ax, 004Fh
        jne novbe
        mov ax, 64
        xor dx, dx
        mov bx, [modeinfo + 4]          ; window granularity in KB
        or bx, bx
        jz .g64
        div bx
        mov [per64k], ax
.g64:   mov ax, 4F02h
        mov bx, 0103h
        int 10h
        cmp ax, 004Fh
        jne novbe
        mov es, [modeinfo + 8]          ; window A segment
        xor si, si                      ; y
.line:  or si, si
        jz .full
        cmp si, 599
        je .full
        mov cx, 8
        mov bp, xs
.edge:  mov bx, [bp]
        call pix
        add bp, 2
        loop .edge
        jmp .next
.full:  xor bx, bx
.dot:   call pix
        inc bx
        cmp bx, 800
        jb .dot
.next:  inc si
        cmp si, 600
        jb .line
        call key

        mov ax, 0003h
        int 10h
        mov dx, msg
        mov ah, 9
        int 21h
        mov dx, msg_i                   ; what the BIOS reported for mode 103h
        mov ah, 9
        int 21h
        mov ax, [modeinfo + 8]
        call hex4
        mov ax, [modeinfo + 4]
        call hex4
        mov ax, [modeinfo + 16]
        call hex4
        mov ax, [per64k]
        call hex4
        mov ax, 4C00h
        int 21h

hex4:   mov cx, 4                       ; AX as four hex digits and a space
.d:     rol ax, 1
        rol ax, 1
        rol ax, 1
        rol ax, 1
        push ax
        and al, 0Fh
        add al, '0'
        cmp al, '9'
        jbe .p
        add al, 7
.p:     mov dl, al
        mov ah, 2
        int 21h
        pop ax
        loop .d
        mov dl, ' '
        mov ah, 2
        int 21h
        ret

novbe:  mov ax, 0003h
        int 10h
        mov dx, msg_no
        mov ah, 9
        int 21h
        mov ax, 4C01h
        int 21h

key:    xor ah, ah
        int 16h
        ret

; a white dot at column BX of row SI (mode 103h). Keeps BX, CX, SI, BP.
pix:    mov ax, [modeinfo + 16]         ; bytes per line
        mul si
        add ax, bx
        adc dx, 0                       ; DX:AX = address, DX = the 64 KB bank
        mov di, ax
        cmp dx, [bank]
        je .same
        mov [bank], dx
        push bx
        push cx
        push si
        push di
        push bp
        mov ax, dx
        mul word [per64k]               ; the bank in units of the window granularity
        mov dx, ax
        mov ax, 4F05h
        xor bx, bx                      ; set the position of window A
        int 10h
        pop bp
        pop di
        pop si
        pop cx
        pop bx
.same:  mov byte [es:di], 0Fh
        ret

xs:     dw 0, 2, 4, 6, 793, 795, 797, 799
bank:   dw 0FFFFh
per64k: dw 1
msg:    db 'Both pictures: four lines at the left edge, as at the right, on a VGA card.', 13, 10, '$'
msg_no: db 'No VESA mode 102h / 103h here.', 13, 10, '$'
msg_i:  db 'Mode 103h: window segment, granularity (KB), bytes per line, steps per 64 KB (hex): $'
modeinfo: times 256 db 0
