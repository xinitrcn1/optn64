; o64.asm -- optn64 core loader for DOS (FreeDOS + HIMEMX, no EMM386)
;
;   O64 CORE ROM FRAMES
;
; Runs the unmodified FreeBSD/i386 core (build/*/optn64-core) on a bare
; Pentium-class PC to measure it: the core's only OS contact is int $0x80
; read/write/exit (core/common/plat.s, docs/ipc.md), which this loader
; serves in place of the shim.
;
; Real mode: XMS memory (HIMEMX, locked: physical addresses), unreal mode to
; fill it, page tables with 4 MiB pages giving the core its own layout
; (0x00400000 code/data/jit, 0x7FFF0000 RDRAM, 0xA4000000 SP memory).  Then
; 32-bit protected mode with paging, interrupts off, and a jump to the
; core's entry.  The int $0x80 handler feeds the link: reads get the 'R'
; message (ROM) and then an 'I' message per request; writes are parsed as
; messages, every 'F' header is timestamped (rdtsc), frame FRAMES is kept.
; Exceptions are recorded.  Private syscalls (eax = O64_*, args as for
; read/write) give drivers what a DOS extender would:
;   O64_MAPPHYS(phys, len) -> eax = virtual address of [phys, phys+len),
;     uncached 4 MiB pages from 0xF0000000 (PCI MMIO: Voodoo, VESA LFB)
;   O64_DMABUF() -> eax = 64 KiB buffer, 64 KiB aligned, below 1 MiB, the
;     same address physical and virtual (ISA DMA, 8 or 16 bit); 0 if none
;   O64_TSCHZ() -> eax = TSC rate in Hz (calibrated against the PIT)
;   O64_ATEXIT(fn) -- fn (flat, near ret, core segments) is called once when
;     the run ends, still in protected mode: drivers silence their hardware
;   O64_DUMP(virt, lenp) -- at the end, DUMP.BIN gets [virt, virt + *lenp)
;   O64_ENV() -> eax = linear address of the DOS environment block
; IRQs stay masked (cli) while the core runs: drivers poll.
; Back in real mode the loader prints a report
; and writes TIMES.BIN (u64 rdtsc per frame), FRAME.RAW (the 'F' payload:
; u16 w, u16 h, XRGB8888), LOG.TXT (fd 2 text, debug cores) and DUMP.BIN
; (O64_DUMP, when set).
;
; nasm -f bin -o O64.COM o64.asm

	cpu 686
	bits 16
	org 0x100

SEL_C32		equ 0x08		; loader code, base = load segment
SEL_D32		equ 0x10		; loader data, base = load segment
SEL_FC		equ 0x18		; flat code
SEL_FD		equ 0x20		; flat data
SEL_C16		equ 0x28		; 16-bit code, base = load segment
SEL_D16		equ 0x30		; 16-bit flat data (unreal mode)

V_ROM		equ 0xC0000000		; the 'R' message: header + ROM
V_CAP		equ 0xD0000000		; frame FRAMES' payload (<= 1.25 MiB)
V_LOG		equ 0xD0140000		; fd 2 text, up to 768 KiB
LOG_MAX		equ 0x000C0000
V_TIMES		equ 0xD0200000		; u64 rdtsc per 'F' header
TIMES_MAX	equ 0x00040000		; (2 MiB of them)
V_STK		equ 0xE0400000		; the core's stack top
V_MMIO		equ 0xF0000000		; O64_MAPPHYS windows (to 0xFFC00000)
O64_MAPPHYS	equ 0x6F360001
O64_DMABUF	equ 0x6F360002
O64_TSCHZ	equ 0x6F360003
O64_ATEXIT	equ 0x6F360010
O64_DUMP	equ 0x6F360011
O64_ENV		equ 0x6F360012
PG		equ 0x400000
PDE		equ 0x83		; present, writable, 4 MiB

; report reasons
R_DONE		equ 1			; frame FRAMES captured
R_QUIT		equ 2			; 'Q' message
R_EXC		equ 3			; CPU exception
R_SYS		equ 4			; unknown syscall
R_EXIT		equ 5			; exit()

start:
	cld
	mov di, bss_start		; DOS leaves memory past the file as it was
	mov cx, bss_end - bss_start
	xor al, al
	rep stosb
	mov ax, cs
	mov [back_seg], ax
	movzx eax, ax
	shl eax, 4
	mov [seg_lin], eax
	call parse_args
	movzx eax, word [0x2C]		; the environment segment (PSP)
	shl eax, 4
	mov [env_lin], eax
	mov ah, 0x4A			; keep 64 KiB (a .COM owns all memory)
	mov bx, 0x1000
	int 0x21
	mov ah, 0x48			; 128 KiB for a 64 KiB-aligned DMA buffer
	mov bx, 0x2000
	int 0x21
	jc .nodma
	movzx eax, ax
	shl eax, 4
	add eax, 0xFFFF
	and eax, ~0xFFFF
	mov [dma_phys], eax
.nodma:
	smsw ax				; V86 (EMM386/JEMM): no raw switch
	test al, 1
	jnz err_v86
	mov eax, 1
	cpuid
	test edx, 1 << 3		; PSE
	jz err_cpu
	test edx, 1 << 4		; TSC
	jz err_cpu
	call xms_init
	call unreal
	; page directory: 4 KiB aligned inside pd_area, zeroed; 0-4 MiB identity
	mov eax, [seg_lin]
	add eax, pd_area + 4095
	and eax, ~4095
	mov [pd_phys], eax
	sub eax, [seg_lin]
	mov [pd_off], ax
	mov di, ax
	mov cx, 1024
	xor eax, eax
	rep stosd
	mov di, [pd_off]
	mov dword [di], PDE		; virtual 0-4 MiB = physical 0-4 MiB
	call load_core
	call load_rom
	mov eax, V_CAP			; capture / log / times
	lea edx, [eax + PG]
	call map_range
	mov eax, V_STK - PG
	mov edx, V_STK
	call map_range
	mov dx, msg_loaded
	call print
	call calibrate
	call build_idt
	jmp go

; ------------------------------------------------------------ arguments

parse_args:
	mov si, 0x81
	mov di, args
	mov cx, 3
.next:	lodsb
	test al, al			; (a token ended at the CR)
	jz err_usage
	cmp al, ' '
	je .next
	cmp al, 9
	je .next
	cmp al, 13
	je err_usage
	dec si
	mov [di], si
	add di, 2
.word:	lodsb
	cmp al, ' '
	je .end
	cmp al, 9
	je .end
	cmp al, 13
	je .last
	jmp .word
.last:	dec si				; (keep the CR for the next scan)
	mov byte [si], 0
	jmp .got
.end:	mov byte [si - 1], 0
.got:	loop .next
	mov si, [args + 4]		; FRAMES, decimal
	xor eax, eax
.dec:	movzx edx, byte [si]
	sub dl, '0'
	cmp dl, 9
	ja .decd
	imul eax, 10
	add eax, edx
	inc si
	jmp .dec
.decd:	test eax, eax
	jz err_usage
	mov [want], eax
	ret

; ------------------------------------------------------------ memory

xms_init:
	mov ax, 0x4300
	int 0x2F
	cmp al, 0x80
	jne err_xms
	push es
	mov ax, 0x4310
	int 0x2F
	mov [xms_ptr], bx
	mov [xms_ptr + 2], es
	pop es
	mov ah, 0x03			; global A20 on
	call far [xms_ptr]
	test ax, ax
	jz err_xms
	mov ah, 0x88			; largest free block, KiB (XMS 3)
	call far [xms_ptr]
	test eax, eax
	jz err_xms
	mov [xms_kb], eax
	mov edx, eax
	mov ah, 0x89			; allocate it
	call far [xms_ptr]
	test ax, ax
	jz err_xms
	mov [xms_h], dx
	mov ah, 0x0C			; lock: DX:BX physical
	call far [xms_ptr]
	test ax, ax
	jz err_xms
	shl edx, 16
	mov dx, bx
	mov eax, [xms_kb]
	shl eax, 10
	add eax, edx
	mov [phys_end], eax
	add edx, PG - 1
	and edx, ~(PG - 1)
	mov [phys_next], edx
	ret

xms_free:
	cmp word [xms_h], 0
	je .r
	mov dx, [xms_h]
	mov ah, 0x0D
	call far [xms_ptr]
	mov dx, [xms_h]
	mov ah, 0x0A
	call far [xms_ptr]
	mov word [xms_h], 0
.r:	ret

; unreal -- DS, ES, FS, GS with 4 GiB limits (FS, GS base 0)
unreal:
	pushf
	cli
	call fill_gdt
	lgdt [gdtr]
	mov eax, cr0
	or al, 1
	mov cr0, eax
	jmp short .pm
.pm:	mov bx, SEL_D16
	mov ds, bx
	mov es, bx
	mov fs, bx
	mov gs, bx
	and al, 0xFE
	mov cr0, eax
	jmp short .rm
.rm:	mov ax, cs
	mov ds, ax
	mov es, ax
	xor ax, ax
	mov fs, ax
	mov gs, ax
	popf
	ret

; fill_gdt -- descriptor bases at the load segment, GDTR / IDTR bases
fill_gdt:
	mov eax, [seg_lin]
	mov bx, gdt + SEL_C32
	call set_base
	mov bx, gdt + SEL_D32
	call set_base
	mov bx, gdt + SEL_C16
	call set_base
	mov eax, [seg_lin]
	add eax, gdt
	mov [gdtr + 2], eax
	mov eax, [seg_lin]
	add eax, idt
	mov [idtr + 2], eax
	ret
set_base:
	mov [bx + 2], ax
	push eax
	shr eax, 16
	mov [bx + 4], al
	mov [bx + 7], ah
	pop eax
	ret

; pd_entry(eax=virtual) -> ebx = &PD[virtual >> 22] (an offset here)
pd_entry:
	mov ebx, eax
	shr ebx, 22
	shl ebx, 2
	movzx edx, word [pd_off]
	add ebx, edx
	ret

; map_range(eax=start, edx=end) -- back [start, end) with zeroed 4 MiB frames
map_range:
	pushad
	and eax, ~(PG - 1)
	mov esi, edx
.pg:	cmp eax, esi
	jae .done
	push eax
	call pd_entry
	pop eax
	cmp dword [ebx], 0
	jne .have
	mov edi, [phys_next]
	lea ecx, [edi + PG]
	cmp ecx, [phys_end]
	ja err_mem
	mov [phys_next], ecx
	mov ecx, edi
	or ecx, PDE
	mov [ebx], ecx
	push eax
	push es
	xor cx, cx
	mov es, cx
	mov ecx, PG / 4
	xor eax, eax
	a32 rep stosd
	pop es
	pop eax
.have:	add eax, PG
	jnz .pg				; (stops at the 4 GiB wrap)
.done:	popad
	ret

; v2p(eax=virtual) -> eax = physical, ecx = bytes left in its frame
v2p:
	push ebx
	push edx
	push eax
	call pd_entry
	mov ebx, [ebx]
	pop eax
	test ebx, 1
	jz err_map
	mov ecx, eax
	and ecx, PG - 1
	and ebx, ~(PG - 1)
	add ebx, ecx
	neg ecx
	add ecx, PG
	mov eax, ebx
	pop edx
	pop ebx
	ret

; copy_hi(si=buffer here, edi=virtual, ecx=bytes)
copy_hi:
	pushad
	call unreal
	movzx esi, si
	add esi, [seg_lin]		; source as a physical address
	mov edx, ecx
.lp:	test edx, edx
	jz .done
	mov eax, edi
	push ecx
	call v2p			; eax physical, ecx room
	mov ebx, ecx
	pop ecx
	cmp ebx, edx
	jbe .n
	mov ebx, edx
.n:	push edi
	push es
	push ds
	xor cx, cx
	mov es, cx
	mov ds, cx
	mov edi, eax
	mov ecx, ebx
	a32 rep movsb
	pop ds
	pop es
	pop edi
	add edi, ebx
	sub edx, ebx
	jmp .lp
.done:	popad
	ret

; copy_lo(esi=virtual, di=buffer here, ecx=bytes)
copy_lo:
	pushad
	call unreal
	movzx edi, di
	add edi, [seg_lin]
	mov edx, ecx
.lp:	test edx, edx
	jz .done
	mov eax, esi
	push ecx
	call v2p
	mov ebx, ecx
	pop ecx
	cmp ebx, edx
	jbe .n
	mov ebx, edx
.n:	push esi
	push es
	push ds
	xor cx, cx
	mov es, cx
	mov ds, cx
	mov esi, eax
	mov ecx, ebx
	a32 rep movsb
	pop ds
	pop es
	pop esi
	add esi, ebx
	sub edx, ebx
	jmp .lp
.done:	popad
	ret

; ------------------------------------------------------------ files

; open(dx=name) -> bx = handle
open:
	mov ax, 0x3D00
	int 0x21
	jc err_file
	mov bx, ax
	ret

; seek(bx=handle, eax=offset)
seek:
	push eax
	mov dx, ax
	shr eax, 16
	mov cx, ax
	mov ax, 0x4200
	int 0x21
	pop eax
	jc err_file
	ret

; read_hi(bx=handle, edi=virtual, ecx=bytes) -- through iobuf
read_hi:
	pushad
.lp:	test ecx, ecx
	jz .done
	mov edx, ecx
	cmp edx, IOSZ
	jbe .n
	mov edx, IOSZ
.n:	push ecx
	push edx
	mov cx, dx
	mov dx, iobuf
	mov ah, 0x3F
	int 0x21
	jc err_file
	pop edx
	cmp ax, dx
	jne err_short
	mov ecx, edx
	mov si, iobuf
	call copy_hi
	pop ecx
	add edi, edx
	sub ecx, edx
	jmp .lp
.done:	popad
	ret

; load_core -- the ELF's PT_LOAD segments at their virtual addresses
load_core:
	mov dx, [args]
	call open
	mov [fh], bx
	mov cx, 52
	mov dx, iobuf
	mov ah, 0x3F
	int 0x21
	jc err_file
	cmp dword [iobuf], 0x464C457F
	jne err_elf
	cmp word [iobuf + 18], 3	; EM_386
	jne err_elf
	mov eax, [iobuf + 24]
	mov [entry], eax
	movzx eax, word [iobuf + 44]
	cmp ax, 16
	ja err_elf
	mov [phnum], ax
	mov eax, [iobuf + 28]
	call seek
	mov cx, [phnum]
	shl cx, 5
	mov dx, phbuf
	mov ah, 0x3F
	int 0x21
	jc err_file
	mov si, phbuf
	mov cx, [phnum]
.ph:	push cx
	push si
	cmp dword [si], 1		; PT_LOAD
	jne .skip
	mov eax, [si + 8]		; vaddr
	mov edx, eax
	add edx, [si + 20]		; + memsz
	call map_range
	mov eax, [si + 4]		; file offset
	mov bx, [fh]
	call seek
	mov edi, [si + 8]
	mov ecx, [si + 16]		; filesz
	call read_hi
.skip:	pop si
	pop cx
	add si, 32
	loop .ph
	mov bx, [fh]
	mov ah, 0x3E
	int 0x21
	ret

; load_rom -- 'R' header + the file at V_ROM
load_rom:
	mov dx, [args + 2]
	call open
	mov [fh], bx
	mov ax, 0x4202			; size
	xor cx, cx
	xor dx, dx
	int 0x21
	jc err_file
	shl edx, 16
	mov dx, ax
	mov [rom_size], edx
	lea eax, [edx + 8]
	mov [rd_len], eax
	mov eax, V_ROM
	mov edx, [rd_len]
	add edx, eax
	call map_range
	mov dword [iobuf], 'R'
	mov eax, [rom_size]
	mov [iobuf + 4], eax
	mov si, iobuf
	mov edi, V_ROM
	mov ecx, 8
	call copy_hi
	xor eax, eax
	mov bx, [fh]
	call seek
	mov edi, V_ROM + 8
	mov ecx, [rom_size]
	call read_hi
	mov bx, [fh]
	mov ah, 0x3E
	int 0x21
	ret

; calibrate -- rdtsc across 18 BIOS ticks (18 * 65536 / 1193182 s)
calibrate:
	sti
	mov eax, [fs:0x46C]
.w0:	cmp eax, [fs:0x46C]
	je .w0
	rdtsc
	mov [cal0], eax
	mov [cal0 + 4], edx
	mov ebx, [fs:0x46C]
	add ebx, 18
.w1:	cmp [fs:0x46C], ebx
	jb .w1
	rdtsc
	mov [cal1], eax
	mov [cal1 + 4], edx
	sub eax, [cal0]			; Hz = delta * 1193182 / (18 * 65536)
	mov ecx, 1193182
	mul ecx
	mov ecx, 18 * 65536
	div ecx
	mov [tsc_hz], eax
	ret

; build_idt -- every vector to its stub; 0x80 to the syscall handler
build_idt:
	xor bx, bx
	mov eax, idt_stubs
.lp:	cmp bx, 0x80
	jne .g
	push eax
	mov eax, sys80
	call .gate
	pop eax
	jmp .nx
.g:	call .gate
.nx:	add eax, 16
	inc bx
	cmp bx, 256
	jb .lp
	ret
.gate:	mov di, bx
	shl di, 3
	add di, idt
	mov [di], ax
	mov word [di + 2], SEL_C32
	mov word [di + 4], 0x8E00
	push eax
	shr eax, 16
	mov [di + 6], ax
	pop eax
	ret

; ------------------------------------------------------------ run

go:
	cli
	in al, 0x21
	mov [pic1], al
	in al, 0xA1
	mov [pic2], al
	mov al, 0xFF
	out 0xA1, al
	out 0x21, al
	mov [rm_sp], sp
	call fill_gdt
	lgdt [gdtr]
	lidt [idtr]
	mov eax, cr0
	or al, 1
	mov cr0, eax
	jmp dword SEL_C32:pm32

	bits 32
pm32:
	mov ax, SEL_D32
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov esp, pm_stack_top
	mov eax, cr4
	or eax, 0x10			; PSE
	mov cr4, eax
	mov eax, [pd_phys]
	mov cr3, eax
	mov eax, cr0
	and eax, ~0x0C			; EM, TS off
	or eax, 0x80000022		; PG, NE, MP
	mov cr0, eax
	jmp short .pg
.pg:	fninit
	mov ebx, [entry]
	rdtsc
	mov [tsc_go], eax
	mov [tsc_go + 4], edx
	mov ax, SEL_FD
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov esp, V_STK - 16
	push dword SEL_FC
	push ebx
	retf

; sys80 -- FreeBSD i386 syscall: eax number, args above a dummy return
; (ebp+56 ...), result in eax, CF clear
sys80:
	pushad
	push ds
	push es
	mov ebp, esp			; ebp+36 eax, +48 eflags, +56 args
	mov ax, SEL_D32
	mov ds, ax
	mov ax, SEL_FD
	mov es, ax
	mov eax, [ebp + 36]
	cmp eax, 3
	je sys_read
	cmp eax, 4
	je sys_write
	cmp eax, 1
	je sys_exit
	cmp eax, O64_MAPPHYS
	je sys_mapphys
	cmp eax, O64_DMABUF
	je sys_dmabuf
	cmp eax, O64_TSCHZ
	je sys_tschz
	cmp eax, O64_ATEXIT
	je sys_atexit
	cmp eax, O64_DUMP
	je sys_dump
	cmp eax, O64_ENV
	je sys_env
	mov [r_sys], eax
	mov dword [r_reason], R_SYS
	jmp finish
sys_ret:
	mov [ebp + 36], eax
	and dword [ebp + 48], ~1
	pop es
	pop ds
	popad
	iretd

sys_tschz:
	mov eax, [tsc_hz]
	jmp sys_ret

sys_atexit:
	mov eax, [ebp + 56]
	mov [atexit_fn], eax
	xor eax, eax
	jmp sys_ret

sys_dump:
	mov eax, [ebp + 56]
	mov [dump_virt], eax
	mov eax, [ebp + 60]
	mov [dump_lenp], eax
	xor eax, eax
	jmp sys_ret

sys_env:
	mov eax, [env_lin]
	jmp sys_ret

sys_dmabuf:
	mov eax, [dma_phys]
	jmp sys_ret

; sys_mapphys -- 4 MiB uncached pages (PCD | PWT) for [phys, phys + len)
sys_mapphys:
	mov esi, [ebp + 56]		; phys
	mov ecx, [ebp + 60]		; len
	mov eax, esi
	and eax, PG - 1
	add ecx, eax			; + offset in the first page
	add ecx, PG - 1
	shr ecx, 22			; pages
	mov eax, [mmio_next]
	lea edx, [ecx * 4]
	shl edx, 20
	add edx, eax
	jc .full
	cmp edx, 0xFFC00000
	ja .full
	mov [mmio_next], edx
	push eax
	mov edi, eax			; PD entries from the window
	shr edi, 22
	shl edi, 2
	movzx edx, word [pd_off]
	add edi, edx
	mov edx, esi
	and edx, ~(PG - 1)
	or edx, PDE | 0x18
.pg:	mov [edi], edx
	add edi, 4
	add edx, PG
	loop .pg
	mov eax, cr3			; flush the TLB
	mov cr3, eax
	pop eax
	and esi, PG - 1
	add eax, esi
	jmp sys_ret
.full:	xor eax, eax
	jmp sys_ret

sys_exit:
	mov eax, [ebp + 56]
	mov [r_code], eax
	mov dword [r_reason], R_EXIT
	jmp finish

sys_read:
	mov edi, [ebp + 60]
	mov ecx, [ebp + 64]
	mov eax, [rd_pos]
	cmp eax, [rd_len]
	jae .input
	mov edx, [rd_len]		; the 'R' message
	sub edx, eax
	cmp ecx, edx
	jbe .r1
	mov ecx, edx
.r1:	lea esi, [eax + V_ROM]
	add [rd_pos], ecx
	mov eax, ecx
	push ds
	push es
	pop ds
	rep movsb
	pop ds
	jmp sys_ret
.input:	cmp dword [im_pos], 12		; then 'I' messages, one per request
	jb .i1
	mov dword [im_pos], 0
	inc dword [n_inputs]
.i1:	mov edx, 12
	sub edx, [im_pos]
	cmp ecx, edx
	jbe .i2
	mov ecx, edx
.i2:	mov esi, [im_pos]
	add esi, im_msg
	add [im_pos], ecx
	mov eax, ecx
	rep movsb
	jmp sys_ret

sys_write:
	mov esi, [ebp + 60]
	mov ecx, [ebp + 64]
	mov eax, [ebp + 56]
	cmp eax, 2
	je .log
	cmp eax, 3
	jne .ret
.lp:	test ecx, ecx
	jz .ret
	mov ebx, [h_have]
	cmp ebx, 8
	jae .pay
	mov al, [es:esi]		; header byte
	mov [hdr + ebx], al
	inc esi
	dec ecx
	inc ebx
	mov [h_have], ebx
	cmp ebx, 8
	jne .lp
	mov eax, [hdr + 4]
	mov [p_left], eax
	call on_header
	cmp dword [p_left], 0
	jne .lp
	call on_end
	jmp .lp
.pay:	mov edx, [p_left]
	cmp edx, ecx
	jbe .p1
	mov edx, ecx
.p1:	cmp byte [hdr], 'Q'		; exit code
	jne .p2
	cmp edx, 4
	jb .p2
	mov eax, [es:esi]
	mov [r_code], eax
.p2:	cmp byte [cap_on], 0
	je .p3
	push ecx
	mov edi, [cap_pos]
	add [cap_pos], edx
	add edi, V_CAP
	mov ecx, edx
	push ds
	push es
	pop ds
	rep movsb			; (advances esi)
	pop ds
	pop ecx
	jmp .p4
.p3:	add esi, edx
.p4:	sub ecx, edx
	sub [p_left], edx
	jnz .lp
	call on_end
	jmp .lp
.log:	mov edi, [log_pos]
	mov edx, LOG_MAX
	sub edx, edi
	cmp ecx, edx
	jbe .l1
	mov ecx, edx
.l1:	add [log_pos], ecx
	add edi, V_LOG
	push ds
	push es
	pop ds
	rep movsb
	pop ds
.ret:	mov eax, [ebp + 64]
	jmp sys_ret

; on_header -- a message header is complete (hdr)
on_header:
	cmp byte [hdr], 'F'
	jne .r
	push eax
	push edx
	mov ebx, [n_frames]
	inc dword [n_frames]
	rdtsc
	cmp ebx, TIMES_MAX
	jae .t
	mov [es:V_TIMES + ebx * 8], eax
	mov [es:V_TIMES + ebx * 8 + 4], edx
.t:	mov ebx, [n_frames]
	cmp ebx, [want]
	jne .t1
	mov byte [cap_on], 1
	mov dword [cap_pos], 0
.t1:	pop edx
	pop eax
.r:	ret

; on_end -- a message's payload is complete
on_end:
	mov dword [h_have], 0
	cmp byte [hdr], 'Q'
	jne .f
	mov dword [r_reason], R_QUIT
	jmp finish
.f:	cmp byte [hdr], 'F'
	jne .r
	cmp byte [cap_on], 0
	je .r
	mov dword [r_reason], R_DONE
	jmp finish
.r:	ret

; exceptions: [esp] vector, error code, eip, cs, eflags
exc_common:
	mov bx, SEL_D32
	mov ds, bx
	mov eax, [esp]
	mov [r_vec], eax
	mov eax, [esp + 4]
	mov [r_err], eax
	mov eax, [esp + 8]
	mov [r_eip], eax
	mov eax, cr2
	mov [r_cr2], eax
	mov [r_esp], esp
	mov dword [r_reason], R_EXC
	jmp finish

; atexit_tramp(eax=fn) -- runs in the flat code segment: core segments,
; a near call, back to the loader
atexit_tramp:
	mov bx, SEL_FD
	mov ds, bx
	mov es, bx
	cld
	call eax
	retf

; finish -- back to real mode (from any 32-bit state; DS = loader data)
finish:
	cli
	rdtsc
	mov [tsc_end], eax
	mov [tsc_end + 4], edx
	mov ax, SEL_D32
	mov ds, ax
	mov es, ax
	mov ss, ax
	mov esp, pm_stack_top
	mov eax, [atexit_fn]		; O64_ATEXIT: once (a fault in it ends here)
	test eax, eax
	jz .nx
	mov dword [atexit_fn], 0
	mov ecx, [seg_lin]
	add ecx, atexit_tramp
	mov [far_ptr], ecx
	mov word [far_ptr + 4], SEL_FC
	mov bx, SEL_FD			; on the bottom of the core's stack
	mov ss, bx
	mov esp, V_STK - PG + 0x10000
	call far [far_ptr]
	mov ax, SEL_D32
	mov ds, ax
	mov es, ax
	mov ss, ax
	mov esp, pm_stack_top
.nx:	mov eax, [dump_lenp]		; O64_DUMP: the length, while paged
	test eax, eax
	jz .nd
	push ds
	mov bx, SEL_FD
	mov ds, bx
	mov eax, [eax]
	pop ds
	mov [dump_len], eax
.nd:	mov eax, cr0
	and eax, 0x7FFFFFFF
	mov cr0, eax
	xor eax, eax
	mov cr3, eax
	jmp SEL_C16:pm16

	bits 16
pm16:
	mov ax, SEL_D16
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov eax, cr0
	and al, 0xFE
	mov cr0, eax
	db 0xEA				; jmp far back_seg:rm_back
	dw rm_back
back_seg:
	dw 0
rm_back:
	mov ax, cs
	mov ds, ax
	mov es, ax
	mov ss, ax
	mov sp, [rm_sp]
	xor ax, ax
	mov fs, ax
	mov gs, ax
	lidt [rm_idtr]
	mov al, [pic2]
	out 0xA1, al
	mov al, [pic1]
	out 0x21, al
	sti
	jmp report

; ------------------------------------------------------------ report

report:
	mov dx, msg_rep
	call print
	mov si, rep_tab
.lp:	mov dx, [si]
	test dx, dx
	jz .files
	call print
	mov bx, [si + 2]
	mov eax, [bx + 4]
	cmp word [si + 4], 8
	jne .one
	call hex32
.one:	mov eax, [bx]
	call hex32
	mov dx, msg_nl
	call print
	add si, 6
	jmp .lp
.files:	mov dx, name_times		; TIMES.BIN
	mov esi, V_TIMES
	mov ecx, [n_frames]
	cmp ecx, TIMES_MAX
	jbe .t
	mov ecx, TIMES_MAX
.t:	shl ecx, 3
	call write_file
	mov dx, name_frame		; FRAME.RAW
	mov esi, V_CAP
	mov ecx, [cap_pos]
	call write_file
	mov dx, name_log		; LOG.TXT
	mov esi, V_LOG
	mov ecx, [log_pos]
	call write_file
	mov ecx, [dump_len]		; DUMP.BIN (O64_DUMP)
	jecxz .nodump
	mov dx, name_dump
	mov esi, [dump_virt]
	call write_file
.nodump:
	call xms_free
	mov ax, 0x4C00
	cmp dword [r_reason], R_DONE
	je .x
	mov al, 1
.x:	int 0x21

; write_file(dx=name, esi=virtual, ecx=bytes)
write_file:
	push esi
	push ecx
	mov ah, 0x3C
	xor cx, cx
	int 0x21
	pop ecx
	pop esi
	jc .r
	mov bx, ax
.lp:	test ecx, ecx
	jz .c
	mov edx, ecx
	cmp edx, IOSZ
	jbe .n
	mov edx, IOSZ
.n:	push ecx
	push edx
	mov ecx, edx
	mov di, iobuf
	call copy_lo
	pop edx
	push edx
	mov cx, dx
	mov dx, iobuf
	mov ah, 0x40
	int 0x21
	pop edx
	pop ecx
	add esi, edx
	sub ecx, edx
	jmp .lp
.c:	mov ah, 0x3E
	int 0x21
.r:	ret

; hex32(eax) -- eight hex digits to stdout
hex32:
	push eax
	push cx
	push dx
	mov cx, 8
.lp:	rol eax, 4
	push eax
	and al, 15
	add al, '0'
	cmp al, '9'
	jbe .d
	add al, 'A' - '0' - 10
.d:	mov dl, al
	mov ah, 2
	int 0x21
	pop eax
	loop .lp
	pop dx
	pop cx
	pop eax
	ret

; print(dx='$'-terminated)
print:
	mov ah, 9
	int 0x21
	ret

fail:	call print
	call xms_free
	mov ax, 0x4C02
	int 0x21
err_usage:
	mov dx, msg_usage
	jmp fail
err_v86:
	mov dx, msg_v86
	jmp fail
err_cpu:
	mov dx, msg_cpu
	jmp fail
err_xms:
	mov dx, msg_xms
	jmp fail
err_mem:
	mov dx, msg_mem
	jmp fail
err_map:
	mov dx, msg_map
	jmp fail
err_file:
	mov dx, msg_file
	jmp fail
err_short:
	mov dx, msg_short
	jmp fail
err_elf:
	mov dx, msg_elf
	jmp fail

; ------------------------------------------------------------ data

msg_usage:	db 'usage: O64 CORE ROM FRAMES', 13, 10, '$'
msg_v86:	db 'O64: the CPU is in V86 mode (remove EMM386/JEMM)', 13, 10, '$'
msg_cpu:	db 'O64: needs a CPU with PSE and TSC', 13, 10, '$'
msg_xms:	db 'O64: no usable XMS (HIMEMX)', 13, 10, '$'
msg_mem:	db 'O64: not enough extended memory', 13, 10, '$'
msg_map:	db 'O64: internal: unmapped address', 13, 10, '$'
msg_file:	db 'O64: file error', 13, 10, '$'
msg_short:	db 'O64: short read', 13, 10, '$'
msg_elf:	db 'O64: not an i386 ELF', 13, 10, '$'
msg_loaded:	db 'O64: loaded, running', 13, 10, '$'
msg_rep:	db 'O64 report', 13, 10, '$'
msg_nl:		db 13, 10, '$'
name_times:	db 'TIMES.BIN', 0
name_frame:	db 'FRAME.RAW', 0
name_log:	db 'LOG.TXT', 0
name_dump:	db 'DUMP.BIN', 0

; report lines: label, variable, size (4 or 8)
rep_tab:
	dw .a, r_reason, 4
	dw .b, r_code, 4
	dw .c, n_frames, 4
	dw .d, n_inputs, 4
	dw .e, cal0, 8
	dw .f, cal1, 8
	dw .g, tsc_go, 8
	dw .h, tsc_end, 8
	dw .i, r_vec, 4
	dw .j, r_err, 4
	dw .k, r_eip, 4
	dw .l, r_cr2, 4
	dw .m, r_sys, 4
	dw .n, cap_pos, 4
	dw .o, phys_next, 4
	dw .p, phys_end, 4
	dw 0
.a:	db 'reason=$'
.b:	db 'code=$'
.c:	db 'frames=$'
.d:	db 'inputs=$'
.e:	db 'cal0=$'
.f:	db 'cal1=$'
.g:	db 'go=$'
.h:	db 'end=$'
.i:	db 'vec=$'
.j:	db 'err=$'
.k:	db 'eip=$'
.l:	db 'cr2=$'
.m:	db 'sys=$'
.n:	db 'capture=$'
.o:	db 'phys_next=$'
.p:	db 'phys_end=$'

im_msg:		db 'I', 0, 0, 0
		dd 4, 0			; header, then controller word 0
im_pos:		dd 12
mmio_next:	dd V_MMIO

	align 8
gdt:	dq 0
	dw 0xFFFF, 0			; 0x08 loader code 32
	db 0, 0x9A, 0xCF, 0
	dw 0xFFFF, 0			; 0x10 loader data 32
	db 0, 0x92, 0xCF, 0
	dw 0xFFFF, 0			; 0x18 flat code 32
	db 0, 0x9A, 0xCF, 0
	dw 0xFFFF, 0			; 0x20 flat data 32
	db 0, 0x92, 0xCF, 0
	dw 0xFFFF, 0			; 0x28 loader code 16
	db 0, 0x9A, 0x00, 0
	dw 0xFFFF, 0			; 0x30 flat data 16 (unreal)
	db 0, 0x92, 0x8F, 0
gdt_end:
gdtr:	dw gdt_end - gdt - 1
	dd 0
idtr:	dw 256 * 8 - 1
	dd 0
rm_idtr: dw 0x3FF
	dd 0

; exception stubs: 16 bytes each, error code pushed for all
	bits 32
	align 16
idt_stubs:
%assign v 0
%rep 256
	%if v == 8 || (v >= 10 && v <= 14) || v == 17
	push dword v
	jmp near exc_common
	%else
	push dword 0
	push dword v
	jmp near exc_common
	%endif
	align 16, db 0x90
%assign v v + 1
%endrep
	bits 16

	section .bss
IOSZ		equ 0x8000
bss_start:
args:		resw 3
seg_lin:	resd 1
want:		resd 1
xms_ptr:	resd 1
xms_kb:		resd 1
xms_h:		resw 1
phys_next:	resd 1
phys_end:	resd 1
pd_phys:	resd 1
pd_off:		resw 1
dma_phys:	resd 1
tsc_hz:		resd 1
fh:		resw 1
phnum:		resw 1
entry:		resd 1
rom_size:	resd 1
rd_len:		resd 1
rd_pos:		resd 1
cal0:		resq 1
cal1:		resq 1
tsc_go:		resq 1
tsc_end:	resq 1
pic1:		resb 1
pic2:		resb 1
rm_sp:		resw 1
hdr:		resb 8
h_have:		resd 1
p_left:		resd 1
cap_on:		resb 1
cap_pos:	resd 1
log_pos:	resd 1
n_frames:	resd 1
n_inputs:	resd 1
r_reason:	resd 1
r_code:		resd 1
r_vec:		resd 1
r_err:		resd 1
r_eip:		resd 1
r_cr2:		resd 1
r_esp:		resd 1
r_sys:		resd 1
env_lin:	resd 1
atexit_fn:	resd 1
far_ptr:	resd 2
dump_virt:	resd 1
dump_lenp:	resd 1
dump_len:	resd 1
	alignb 8
idt:		resb 256 * 8
phbuf:		resb 16 * 32
		resb 2048
pm_stack_top:
	alignb 16
iobuf:		resb IOSZ
pd_area:	resb 8192
bss_end:
