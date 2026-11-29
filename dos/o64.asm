; o64.asm -- optn64 core loader for DOS (FreeDOS + HIMEMX, no EMM386)
;
;   O64 CORE ROM FRAMES
;
; Runs the i386 ELF core (the DOS core: build/*/optn64-core-dos) on a PC
; from an i486 with 16 MiB up: the core's only OS contact is int $0x80
; read/write/exit (core/common/plat.s, docs/ipc.md), which this loader
; serves in place of the shim, plus a few private calls (docs/platforms.md).
;
; Memory is demand-paged with 4 KiB pages (no PSE: a 486 has none).  The
; page directory maps itself at PD[1023] (page tables at 0xFFC00000); the
; low 4 MiB are identity-mapped (this loader, its buffers, BIOS data).  A
; region table says what a first touch of a page gets: zeros, a 32-bit
; pattern, or file contents (the core's ELF segments; the ROM, byte order
; converted, its pages evictable when frames run out).  Frames come from
; one locked XMS block.  File pages are read by dropping to real mode for
; DOS (rm_call) and coming back.  Without a TSC, IRQ0 (the master PIC moved
; to 0x20) counts ticks for the clock; with one, interrupts stay off.
;
; The core runs flat in ring 3 with IOPL 3 (port I/O, cli/sti): every
; interrupt and exception switches to this loader's stack (TSS), so a page
; fault on the core's own stack (or below a guest $sp) is just a page-in.  Exceptions other than page-ins end the run
; with a report.  int $0x80: read (the 'R' header, the ROM streamed from
; the file unless O64_MAPROM took it, then an 'I' message per request),
; write (messages parsed, every 'F' header timestamped, frame FRAMES kept;
; fd 2 to a log), exit, and:
;   O64_MAPPHYS(phys, len) -> eax = virtual address (uncached, 0xF0000000+)
;   O64_DMABUF() -> eax = 64 KiB ISA DMA buffer below 1 MiB (phys = virt)
;   O64_TSCHZ() -> eax = TSC Hz (0: no TSC)
;   O64_CLOCK() -> eax = &u64 IRQ0 tick count (no TSC; PIT 65536 per tick)
;   O64_MAPROM(virt, max) -> eax = ROM size: the ROM file, word-native
;     (byte order converted), paged in at virt; the 'R' payload is skipped
;   O64_REGION(virt, len, pattern) -> 0: untouched pages there read as the
;     pattern (present ones are discarded first)
;   O64_DISCARD(virt, len) -> 0: drop the pages (frames freed; the next
;     touch gets the region's contents again)
;   O64_MEMINFO() -> eax = 4 KiB frames free or evictable
;   O64_TRAP(virt, len) -> 0: touching those pages ends the run (an
;     exception report with the EIP: memory that must stay untouched)
;   O64_ATEXIT(fn) -- fn is called once at the end, still in protected mode
;   O64_DUMP(virt, lenp) -- at the end, DUMP.BIN gets [virt, virt + *lenp)
;   O64_ENV() -> eax = linear address of the DOS environment block
;   O64_VBESET(w, h) -> eax = address of {LFB physical (0: banked), pitch,
;     w, h, bpp, mode, window physical, granularity, window size} (low
;     memory, identity) after setting a VBE mode w x h, direct colour, 16
;     bpp (else 15), with a linear framebuffer, or else a 64 KiB window
;     (VBE 1.2); 0 if there is none (int 10h through rm_call).  Text mode
;     is restored when the run ends.
;   O64_VBEBANK(bank) -> eax = VBE status: window A to bank (granularity
;     units)
; Back in real mode: RESULT.TXT (stdout), TIMES.BIN (u64 clock per frame),
; FRAME.RAW, LOG.TXT, DUMP.BIN.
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
SEL_UC		equ 0x38 | 3		; the core: flat code, ring 3
SEL_UD		equ 0x40 | 3		; the core: flat data, ring 3
SEL_TSS		equ 0x48		; ring 0 stack for every interrupt

V_CAP		equ 0xD0000000		; frame FRAMES' payload (<= 1.25 MiB)
V_LOG		equ 0xD0140000		; fd 2 text, up to 768 KiB
LOG_MAX		equ 0x000C0000
V_TIMES		equ 0xD0200000		; u64 clock per 'F' header
TIMES_MAX	equ 0x00040000
V_STK		equ 0xE0400000		; the core's stack top (4 MiB below)
V_MMIO		equ 0xF0000000		; O64_MAPPHYS windows (to 0xFF800000)
V_SCR		equ 0xFFBFF000		; scratch page (free-list links)
V_PT		equ 0xFFC00000		; page tables (PD[1023] = PD)
V_PD		equ 0xFFFFF000
O64_MAPPHYS	equ 0x6F360001
O64_DMABUF	equ 0x6F360002
O64_TSCHZ	equ 0x6F360003
O64_CLOCK	equ 0x6F360004
O64_MAPROM	equ 0x6F360005
O64_REGION	equ 0x6F360006
O64_DISCARD	equ 0x6F360007
O64_MEMINFO	equ 0x6F360008
O64_TRAP	equ 0x6F360009
O64_ATEXIT	equ 0x6F360010
O64_DUMP	equ 0x6F360011
O64_ENV		equ 0x6F360012
O64_VBESET	equ 0x6F360020		; 0x6F360020-2F: video services
O64_VBEBANK	equ 0x6F360021

; regions: 32 bytes each
RG_START	equ 0
RG_END		equ 4
RG_KIND		equ 8			; K_ZERO, K_PAT, K_FILE
RG_PAT		equ 12			; pattern / file: number (0 core, 1 ROM)
RG_FOFF		equ 16			; file offset of RG_START
RG_FLEN		equ 20			; file bytes from there (then zeros)
RG_CONV		equ 24			; 0 none, 1 bswap (z64), 2 rol 16 (v64)
RG_EVICT	equ 28			; 1: clean, may be dropped (ROM)
RG_SIZE		equ 32
NREG		equ 32
K_ZERO		equ 1
K_PAT		equ 2
K_FILE		equ 3
K_TRAP		equ 4
FIFO_N		equ 16384		; evictable pages tracked (64 MiB)

; report reasons
R_DONE		equ 1			; frame FRAMES captured
R_QUIT		equ 2			; 'Q' message
R_EXC		equ 3			; CPU exception
R_SYS		equ 4			; unknown syscall
R_EXIT		equ 5			; exit()
R_OOM		equ 6			; no frame for a page

; MARKR col, ch (real mode, FS = 0) / MARKP col, ch (PM, ES flat): a
; progress mark on the bottom text row (-DO64DBG; -DWATCHDOG: IRQ0 always
; on, the interrupted EIP shown; -DRING0: the core in ring 0, to compare)
%ifdef O64DBG
%macro MARKR 2
	mov byte [fs:dword 0xB8000 + 24 * 160 + %1 * 2], %2
%endmacro
%macro MARKP 2
	mov byte [es:0xB8000 + 24 * 160 + %1 * 2], %2
%endmacro
%macro SPINP 1
	inc byte [es:0xB8000 + 24 * 160 + %1 * 2]
%endmacro
%else
%macro MARKR 2
%endmacro
%macro MARKP 2
%endmacro
%macro SPINP 1
%endmacro
%endif

start:
	cld
	mov di, bss_start		; DOS leaves memory past the file as it was
	mov cx, bss_end - bss_start
	xor al, al
	rep stosb
	mov ax, cs
	mov [back_seg], ax
	mov [..@rmc_seg], ax
	movzx eax, ax
	shl eax, 4
	mov [seg_lin], eax
	call parse_args
	movzx eax, word [0x2C]		; the environment segment (PSP)
	shl eax, 4
	mov [env_lin], eax
	mov di, s_con			; O64CON=1: messages, the report and the
	call env_has			; core's fd 2 to port 0xE9 as well
	mov [con_on], al		; (86Box O64_DEBUGCON, Bochs, QEMU)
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
.nodma:	mov ah, 0x48			; the evictable-page FIFO (64 KiB)
	mov bx, FIFO_N * 4 / 16
	int 0x21
	jc err_mem
	movzx eax, ax
	shl eax, 4
	mov [fifo_lin], eax
	smsw ax				; V86 (EMM386/JEMM): no raw switch
	test al, 1
	jnz err_v86
	call cpu_check
	call xms_init
	call unreal
	MARKR 0, 'b'
	call pg_init
	MARKR 1, 'c'
	call load_core
	MARKR 2, 'd'
	call open_rom
	MARKR 3, 'e'
	mov dx, msg_loaded
	call print
	call unreal
	call calibrate
	MARKR 4, 'f'
	call build_idt
	MARKR 5, 'g'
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

; ------------------------------------------------------------ CPU

; cpu_check -- a 486 (EFLAGS.AC toggles: invlpg, bswap) with an FPU; CPUID
; if EFLAGS.ID toggles, TSC from it
cpu_check:
	pushfd
	pop eax
	mov ecx, eax
	xor eax, 1 << 18		; AC
	push eax
	popfd
	pushfd
	pop eax
	push ecx
	popfd
	xor eax, ecx
	test eax, 1 << 18
	jz err_cpu
	fninit				; an FPU leaves a zero status word
	mov word [fpu_sw], 0x5A5A
	fnstsw [fpu_sw]
	cmp word [fpu_sw], 0
	jne err_fpu
	pushfd
	pop eax
	mov ecx, eax
	xor eax, 1 << 21		; ID: CPUID
	push eax
	popfd
	pushfd
	pop eax
	push ecx
	popfd
	xor eax, ecx
	test eax, 1 << 21
	jz .r
	xor eax, eax
	cpuid
	test eax, eax
	jz .r
	mov eax, 1
	cpuid
	shr edx, 4
	and edx, 1
	mov [has_tsc], dl
.r:	ret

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
	and eax, ~0xFFF
	mov [phys_end], eax
	add edx, 0xFFF
	and edx, ~0xFFF
	mov [phys_next], edx
	mov [phys_lo], edx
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
	add eax, tss
	mov bx, gdt + SEL_TSS
	call set_base
	mov byte [gdt + SEL_TSS + 5], 0x89	; (not busy: ltr follows)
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

; rm_frame -> eax = a zeroed frame from the XMS block (setup, real mode)
rm_frame:
	mov eax, [phys_next]
	lea ecx, [eax + 0x1000]
	cmp ecx, [phys_end]
	ja err_mem
	mov [phys_next], ecx
	push edi
	push eax
	mov edi, eax
	xor eax, eax
	mov ecx, 1024
.z:	mov [fs:edi], eax
	add edi, 4
	loop .z
	pop eax
	pop edi
	ret

; pg_init -- page directory (itself at PD[1023]), the low 4 MiB identity,
; the scratch page's table; the core's stack and the loader's areas zero
; regions
pg_init:
	call rm_frame
	mov [pd_phys], eax
	mov ebx, eax
	or eax, 3
	mov [fs:ebx + 1023 * 4], eax	; recursive
	call rm_frame			; 0-4 MiB identity (user: the core reads
	mov edi, eax			; the tick count, drivers the DMA buffer)
	or eax, 7
	mov [fs:ebx], eax
	xor ecx, ecx
	mov eax, 7
.id:	mov [fs:edi + ecx * 4], eax
	add eax, 0x1000
	inc ecx
	cmp ecx, 1024
	jb .id
	call rm_frame			; the table of 0xFF800000 (scratch)
	or eax, 3
	mov [fs:ebx + 1022 * 4], eax
	mov eax, V_CAP			; loader areas, the core's stack: zeros
	mov edx, V_CAP + 0x400000
	mov ecx, K_ZERO
	call rg_add
	mov eax, V_STK - 0x400000
	mov edx, V_STK
	mov ecx, K_ZERO
	call rg_add
	ret

; rg_add(eax=start, edx=end, ecx=kind) -> bx = the entry (other fields 0)
rg_add:
	movzx ebx, word [nreg]
	cmp bx, NREG
	jae err_reg
	inc word [nreg]
	shl bx, 5
	add bx, regions
	mov [bx + RG_START], eax
	mov [bx + RG_END], edx
	mov [bx + RG_KIND], ecx
	xor ecx, ecx
	mov [bx + RG_PAT], ecx
	mov [bx + RG_FOFF], ecx
	mov [bx + RG_FLEN], ecx
	mov [bx + RG_CONV], ecx
	mov [bx + RG_EVICT], ecx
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

; load_core -- the ELF's PT_LOAD segments as file regions (paged in)
load_core:
	mov dx, [args]
	call open
	mov [fhs], bx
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
	cmp dword [si], 1		; PT_LOAD
	jne .skip
	mov eax, [si + 8]		; vaddr (page aligned in the core.ld)
	mov edx, eax
	add edx, [si + 20]		; + memsz
	add edx, 0xFFF
	and edx, ~0xFFF
	mov ecx, K_FILE
	call rg_add
	mov dword [bx + RG_PAT], 0	; the core file
	mov eax, [si + 4]
	mov edi, [si + 8]		; (an offset into the first page)
	and edi, 0xFFF
	sub eax, edi
	mov [bx + RG_FOFF], eax
	mov eax, [si + 16]		; filesz
	add eax, edi
	mov [bx + RG_FLEN], eax
	and dword [bx + RG_START], ~0xFFF
.skip:	pop cx
	add si, 32
	loop .ph
	ret

; open_rom -- size and byte order (the core may map it or read it)
open_rom:
	mov dx, [args + 2]
	call open
	mov [fhs + 2], bx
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
	xor eax, eax
	call seek
	mov cx, 4
	mov dx, iobuf
	mov ah, 0x3F
	int 0x21
	jc err_file
	mov eax, [iobuf]		; first word, file order
	mov dword [rom_conv], 1
	cmp eax, 0x40123780		; z64: 80 37 12 40
	je .r
	mov dword [rom_conv], 2
	cmp eax, 0x12408037		; v64: 37 80 40 12
	je .r
	mov dword [rom_conv], 0		; n64 (or unknown: as is)
.r:	ret

; calibrate -- the TSC across 18 BIOS ticks; without one the clock is the
; PIT: cal1 - cal0 = 18 * 65536 says 1193182 Hz
calibrate:
	cmp byte [has_tsc], 0
	jne .tsc
	mov dword [cal1], 18 * 65536
	ret
.tsc:	sti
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

; build_idt -- exception stubs; #PF, the syscall, IRQ0 / IRQ7 (at 0x20)
build_idt:
	xor bx, bx
	mov eax, idt_stubs
.lp:	push eax
	cmp bx, 0x0E
	jne .1
	mov eax, pf_entry
.1:	cmp bx, 0x80
	jne .2
	mov eax, sys80
.2:	cmp bx, 0x20
	jne .3
	mov eax, irq0
.3:	cmp bx, 0x27
	jne .4
	mov eax, irq_spur
.4:	call .gate
	cmp bx, 0x80			; int $0x80 from ring 3
	jne .5
	mov word [di + 4], 0xEE00
.5:	pop eax
	add eax, 16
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

; pic_init(bl=master base, bh=master mask) -- reprogram the master 8259
pic_init:
	mov al, 0x11			; ICW1: edge, cascade, ICW4
	out 0x20, al
	out 0x80, al
	mov al, bl			; ICW2: vector base
	out 0x21, al
	out 0x80, al
	mov al, 0x04			; ICW3: slave on IRQ2
	out 0x21, al
	out 0x80, al
	mov al, 0x01			; ICW4: 8086
	out 0x21, al
	out 0x80, al
	mov al, bh
	out 0x21, al
	ret

; pic_pm -- protected mode: master at 0x20, IRQ0 only if the clock needs
; it; the slave masked
pic_pm:
	mov al, 0xFF
	out 0xA1, al
	mov bx, 0xFF20
%ifndef WATCHDOG
	cmp byte [has_tsc], 0
	jne .m
%endif
	mov bh, 0xFE
.m:	jmp pic_init

; pic_rm -- back to the BIOS: master at 0x08, the masks found at start
pic_rm:
	mov bl, 0x08
	mov bh, [pic1]
	call pic_init
	mov al, [pic2]
	out 0xA1, al
	ret

; ------------------------------------------------------------ run

go:
	cli
	in al, 0x21
	mov [pic1], al
	in al, 0xA1
	mov [pic2], al
	mov [rm_sp], sp
	call pic_pm
	MARKR 6, 'h'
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
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov esp, pm_stack_top
	mov ax, SEL_FD
	mov es, ax
	mov eax, [pd_phys]
	mov cr3, eax
	mov eax, cr0
	and eax, ~0x0C			; EM, TS off
	or eax, 0x80000022		; PG, NE, MP
	mov cr0, eax
	jmp short .pg
.pg:	MARKP 7, 'i'
	fninit
	mov ebx, [entry]
	movzx ecx, byte [has_tsc]
	call clock_read
	mov [tsc_go], eax
	mov [tsc_go + 4], edx
	mov dword [tss + 4], pm_stack_top	; esp0 / ss0
	mov dword [tss + 8], SEL_D32
	mov word [tss + 102], 104		; no I/O bitmap: IOPL rules
	mov ax, SEL_TSS
	ltr ax
	MARKP 8, 'j'
%ifdef RING0				; debug: the core in ring 0 (no stack
	mov eax, V_STK - 0x10000	; switch: its stack and RDRAM mapped
.pf0:	push eax			; up front)
	call page_in
	pop eax
	add eax, 0x1000
	cmp eax, V_STK
	jb .pf0
	mov eax, 0x7FFF0000
.pf1:	push eax
	call page_in
	pop eax
	add eax, 0x1000
	cmp eax, 0x80800000
	jb .pf1
	mov ax, SEL_FD
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov esp, V_STK - 16
	pushfd
	pop eax
	or eax, 0x3000
	and eax, ~0x200
%ifdef WATCHDOG
	or eax, 0x200
%endif
	push eax
	push dword SEL_FC
	push ebx
	iretd
%endif
	mov ax, SEL_UD
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	push dword SEL_UD		; ring 3: ss, esp, eflags, cs, eip
	push dword V_STK - 16
	pushfd
	pop eax
	or eax, 0x3000			; IOPL 3
	and eax, ~0x200
%ifndef WATCHDOG
	test ecx, ecx
	jnz .go
%endif
	or eax, 0x200			; no TSC: the IRQ0 clock runs
.go:	push eax
	push dword SEL_UC
	push ebx
	iretd

; ------------------------------------------------------------ clock

; clock_read -> edx:eax: the TSC, or ticks * 65536 + the PIT's progress in
; this tick (an IRQ0 pending on a just-wrapped counter counts)
clock_read:
	cmp byte [has_tsc], 0
	je .pit
	rdtsc
	ret
.pit:	push ecx
	pushfd
	cli
	mov al, 0			; latch channel 0
	out 0x43, al
	in al, 0x40
	mov ah, al
	in al, 0x40
	xchg al, ah
	movzx ecx, ax
	neg ecx
	add ecx, 0x10000
	and ecx, 0xFFFF			; elapsed in this tick
	mov al, 0x0A			; IRR: IRQ0 pending?
	out 0x20, al
	in al, 0x20
	mov eax, [ticks]
	mov edx, [ticks + 4]
	test al, 1
	jz .np
	cmp ecx, 0x8000			; pending and the counter just wrapped
	jae .np
	add eax, 1
	adc edx, 0
.np:	shld edx, eax, 16
	shl eax, 16
	add eax, ecx
	adc edx, 0
	popfd
	pop ecx
	ret

irq0:
	push eax
	push ds
	mov ax, SEL_D32
	mov ds, ax
	add dword [ticks], 1
	adc dword [ticks + 4], 0
%ifdef WATCHDOG				; debug: the interrupted EIP on screen
	push es
	push ecx
	push edx
	mov ax, SEL_FD
	mov es, ax
	mov edx, [esp + 20]		; eip
	xor ecx, ecx
.hx:	rol edx, 4
	mov al, dl
	and al, 15
	add al, '0'
	cmp al, '9'
	jbe .d
	add al, 7
.d:	mov [es:0xB8000 + 24 * 160 + 40 + ecx * 2], al
	inc ecx
	cmp ecx, 8
	jb .hx
	pop edx
	pop ecx
	pop es
%endif
	mov al, 0x20
	out 0x20, al
	pop ds
	pop eax
	iretd

irq_spur:
	iretd

; ------------------------------------------------------------ paging (PM)
; DS = loader data, ES = flat; interrupts off

; FLUSH_TLB -- after a PTE change: CR3 reloaded (whole TLB).  invlpg with a
; segment override is not honoured by every emulator (86Box), and DS here
; is not flat
%macro FLUSH_TLB 0
	push eax
	mov eax, cr3
	mov cr3, eax
	pop eax
%endmacro

; ensure_pt(eax=va) -- the page table of va present (CF: no frame)
ensure_pt:
	push eax
	push ecx
	push edi
	mov edi, eax
	shr edi, 22
	test dword [es:V_PD + edi * 4], 1
	jnz .ok
	call frame_alloc
	test eax, eax
	jz .no
	or eax, 7
	mov [es:V_PD + edi * 4], eax
	shl edi, 12
	add edi, V_PT
	FLUSH_TLB			; (edi)
	xor eax, eax
	mov ecx, 1024
	rep stosd
.ok:	clc
	pop edi
	pop ecx
	pop eax
	ret
.no:	stc
	pop edi
	pop ecx
	pop eax
	ret

; pte(eax=va) -> edx = flat address of its PTE (table present)
%macro PTE 0
	mov edx, eax
	shr edx, 12
	lea edx, [V_PT + edx * 4]
%endmacro

; map_scr(eax=phys) -- the scratch page onto a frame
map_scr:
	or eax, 3
	mov [es:V_PT + (V_SCR >> 12) * 4], eax
	FLUSH_TLB
	ret

; frame_alloc -> eax = a frame (free list, the XMS block, an evicted ROM
; page), 0 if none
frame_alloc:
	mov eax, [free_head]
	test eax, eax
	jz .bump
	push eax
	call map_scr
	mov eax, [es:V_SCR]
	mov [free_head], eax
	pop eax
	dec dword [nfree]
	ret
.bump:	mov eax, [phys_next]
	cmp eax, [phys_end]
	jae .evict
	add dword [phys_next], 0x1000
	ret
.evict:	push ebx
	push ecx
	push edx
	mov ecx, [fifo_cnt]		; second chance: at most one lap
	shl ecx, 1
.ev:	cmp dword [fifo_cnt], 0
	je .none
	mov ebx, [fifo_head]
	mov eax, [fifo_lin]
	mov eax, [es:eax + ebx * 4]	; va
	inc ebx
	and ebx, FIFO_N - 1
	mov [fifo_head], ebx
	dec dword [fifo_cnt]
	PTE
	mov ebx, [es:edx]
	test ebx, 1
	jz .ev				; (gone already: discarded)
	test ebx, 0x20			; accessed: once more around
	jz .take
	dec ecx
	js .take
	and dword [es:edx], ~0x20
	FLUSH_TLB			; (eax)
	call fifo_push
	jmp .ev
.take:	mov dword [es:edx], 0
	FLUSH_TLB			; (eax)
	and ebx, ~0xFFF
	mov eax, ebx
	inc dword [n_evict]
	jmp .r
.none:	xor eax, eax
.r:	pop edx
	pop ecx
	pop ebx
	ret

; frame_free(eax=phys)
frame_free:
	push eax
	call map_scr
	mov eax, [free_head]
	mov [es:V_SCR], eax
	pop eax
	mov [free_head], eax
	inc dword [nfree]
	ret

; fifo_push(eax=va) -- an evictable page
fifo_push:
	push ebx
	push ecx
	cmp dword [fifo_cnt], FIFO_N
	jae .r
	mov ebx, [fifo_head]
	add ebx, [fifo_cnt]
	and ebx, FIFO_N - 1
	mov ecx, [fifo_lin]
	mov [es:ecx + ebx * 4], eax
	inc dword [fifo_cnt]
.r:	pop ecx
	pop ebx
	ret

; rg_find(eax=va) -> ebx = region (newest first), CF if none
rg_find:
	push ecx
	movzx ecx, word [nreg]
	mov ebx, ecx
	shl ebx, 5
	add ebx, regions
.lp:	sub ebx, RG_SIZE
	dec ecx
	js .no
	cmp eax, [ebx + RG_START]
	jb .lp
	cmp eax, [ebx + RG_END]
	jae .lp
	clc
	pop ecx
	ret
.no:	stc
	pop ecx
	ret

; page_in(eax=va) -- map and fill the page (and, for files, the next ones
; of the cluster while free frames last); CF: no region / no frame
page_in:
	pushad
	and eax, ~0xFFF
	call rg_find
	jc .fail
	cmp dword [ebx + RG_KIND], K_TRAP
	je .fail
	call ensure_pt
	jc .oom
	PTE
	test dword [es:edx], 1
	jnz .done			; (a cluster brought it in)
	cmp dword [ebx + RG_KIND], K_FILE
	je .file
	call frame_alloc
	test eax, eax
	jz .oom
	or eax, 7
	mov [es:edx], eax
	mov eax, [esp + 28]		; va (pushad's eax)
	and eax, ~0xFFF
	FLUSH_TLB			; (eax)
	mov edi, eax
	xor eax, eax
	cmp dword [ebx + RG_KIND], K_PAT
	jne .z
	mov eax, [ebx + RG_PAT]
.z:	mov ecx, 1024
	rep stosd
	inc dword [n_anon]
.done:	clc
	popad
	ret
.oom:	mov dword [pf_oom], 1
.fail:	stc
	popad
	ret

	; a file page: read up to IOSZ from its offset, map the pages
.file:	mov esi, eax			; va
	sub eax, [ebx + RG_START]	; offset in the region
	mov ecx, [ebx + RG_FLEN]
	sub ecx, eax			; file bytes left (<= 0: zeros)
	jg .rd
	xor ecx, ecx
	jmp .got
.rd:	cmp ecx, IOSZ
	jbe .r1
	mov ecx, IOSZ
.r1:	mov edx, [ebx + RG_FOFF]
	add edx, eax
	mov [rmc_off], edx
	mov [rmc_len], ecx
	mov eax, [ebx + RG_PAT]
	mov ax, [fhs + eax * 2]
	mov [rmc_fh], ax
	mov eax, rm_read
	call rm_call
	mov ecx, [rmc_ret]		; bytes read
.got:	mov [pi_have], ecx
	mov dword [pi_off], 0
.pg:	call frame_alloc		; the faulting page always, the others
	test eax, eax			; only while frames last unevicted
	jz .pgno
	push eax
	mov eax, esi
	call ensure_pt
	jc .oompop
	PTE
	pop eax
	or eax, 7
	mov [es:edx], eax
	FLUSH_TLB			; (esi)
	mov edi, esi			; copy 4 KiB (or what was read), zeros
	mov eax, [pi_have]
	sub eax, [pi_off]
	jg .c1
	xor eax, eax
.c1:	cmp eax, 0x1000
	jbe .c2
	mov eax, 0x1000
.c2:	mov ecx, eax
	push esi
	mov esi, iobuf
	add esi, [pi_off]
	rep movsb			; (DS = loader: iobuf)
	pop esi
	mov ecx, 0x1000
	sub ecx, eax
	xor eax, eax
	rep stosb
	mov eax, [ebx + RG_CONV]	; byte order, per word
	test eax, eax
	jz .cv9
	mov edi, esi
	mov ecx, 1024
	cmp eax, 1
	jne .cv2
.cv1:	mov eax, [es:edi]
	bswap eax
	mov [es:edi], eax
	add edi, 4
	loop .cv1
	jmp .cv9
.cv2:	rol dword [es:edi], 16
	add edi, 4
	loop .cv2
.cv9:	inc dword [n_filein]
	cmp dword [ebx + RG_EVICT], 0
	je .ne
	mov eax, esi
	call fifo_push
.ne:	add dword [pi_off], 0x1000	; the next page of the cluster?
	add esi, 0x1000
	mov eax, [pi_off]
	cmp eax, [pi_have]
	jae .done
	cmp esi, [ebx + RG_END]
	jae .done
	mov eax, [free_head]		; only from free frames
	or eax, eax
	jnz .nx
	mov eax, [phys_next]
	cmp eax, [phys_end]
	jae .done
.nx:	mov eax, esi
	call ensure_pt
	jc .done
	PTE
	test dword [es:edx], 1
	jnz .done
	jmp .pg
.pgno:	cmp dword [pi_off], 0
	je .oom
	jmp .done
.oompop: pop eax
	jmp .oom

; discard(eax=start, edx=end) -- drop present pages, frames freed
discard:
	pushad
	and eax, ~0xFFF
.lp:	cmp eax, edx
	jae .r
	mov ecx, eax
	shr ecx, 22
	test dword [es:V_PD + ecx * 4], 1
	jz .next4m
	push edx
	PTE
	mov ebx, [es:edx]
	test ebx, 1
	jz .np
	mov dword [es:edx], 0
	FLUSH_TLB			; (eax)
	push eax
	mov eax, ebx
	and eax, ~0xFFF
	call frame_free
	pop eax
.np:	pop edx
	add eax, 0x1000
	jmp .lp
.next4m: add eax, 0x400000		; no table: the whole 4 MiB is empty
	and eax, ~0x3FFFFF
	jmp .lp
.r:	popad
	ret

; pf_entry -- #PF: page in, or end the run as an exception
pf_entry:
	pushad
	push ds
	push es
	mov ax, SEL_D32
	mov ds, ax
	mov ax, SEL_FD
	mov es, ax
	inc dword [n_pf]
	SPINP 10
	test byte [esp + 40], 1		; present: a protection fault
	jnz .bad
	mov eax, cr2
	call page_in
	jc .bad
	pop es
	pop ds
	popad
	add esp, 4			; the error code
	iretd
.bad:	mov eax, [esp + 40]
	mov [r_err], eax
	mov eax, [esp + 44]
	mov [r_eip], eax
	mov eax, cr2
	mov [r_cr2], eax
	mov dword [r_vec], 14
	mov dword [r_reason], R_EXC
	cmp dword [pf_oom], 0
	je finish
	mov dword [r_reason], R_OOM
	jmp finish

; ------------------------------------------------------------ real-mode calls

; rm_call(eax = 16-bit routine) -- run it in real mode with the BIOS
; interrupts back, then return here (PM, paging); interrupts off on entry
	bits 32
rm_call:
	SPINP 14
	MARKP 16, '0'
	pushad
	push ds
	push es
	push fs
	push gs
	mov [rmc_fn], ax
	mov [rmc_esp], esp
	mov [rmc_ss], ss
	mov ax, SEL_D32
	mov ss, ax
	mov esp, rmc_stack_top
	mov eax, cr0			; paging off (this code is identity-mapped)
	and eax, 0x7FFFFFFF
	mov cr0, eax
	jmp SEL_C16:.p16
	bits 16
.p16:	mov ax, SEL_D16
	mov ds, ax
	mov es, ax
	mov fs, ax
	mov gs, ax
	mov ss, ax
	mov eax, cr0
	and al, 0xFE
	mov cr0, eax
	db 0xEA
	dw .real
..@rmc_seg: dw 0
.real:	mov ax, cs
	mov ds, ax
	mov es, ax
	mov ss, ax
	mov sp, [rm_sp]
	xor ax, ax
	mov fs, ax
	mov gs, ax
	lidt [rm_idtr]
	MARKR 16, '1'
	call pic_rm
	in al, 0x21			; but not the keyboard: its bytes stay in
	or al, 2			; the 8042 for kbd_poll (the BIOS would
	out 0x21, al			; take them, release codes too)
	MARKR 16, '2'
	mov eax, [fs:0x46C]
	mov [rmc_t0], eax
	sti
	call [rmc_fn]
	mov ah, 0x03			; A20 on again (DOS / the BIOS may have
	call far [xms_ptr]		; turned it off; paging needs it)
	cli
	MARKR 16, '3'
	mov eax, [fs:0x46C]		; BIOS ticks meanwhile: the PM clock's
	sub eax, [rmc_t0]
	add [ticks], eax
	adc dword [ticks + 4], 0
	call pic_pm
	MARKR 16, '4'
	call fill_gdt
	lgdt [gdtr]
	lidt [idtr]
	mov eax, cr0
	or al, 1
	mov cr0, eax
	jmp dword SEL_C32:.p32
	bits 32
.p32:	mov ax, SEL_D32
	mov ds, ax
	mov ss, ax
	mov esp, rmc_stack_top
	mov eax, cr0
	or eax, 0x80000000
	mov cr0, eax
	jmp short .pg
.pg:	and byte [gdt + SEL_TSS + 5], ~2	; TR again (busy bit cleared)
	mov ax, SEL_TSS
	ltr ax
	mov ax, SEL_FD			; (the saved ES comes back below)
	mov es, ax
	MARKP 16, '7'
	lss esp, [rmc_esp]
	pop gs
	pop fs
	pop es
	pop ds
	popad
	ret

	bits 16
; rm_read -- seek rmc_fh to rmc_off, read rmc_len into iobuf: rmc_ret
rm_read:
	mov bx, [rmc_fh]
	mov eax, [rmc_off]
	mov dx, ax
	shr eax, 16
	mov cx, ax
	mov ax, 0x4200
	int 0x21
	jc .e
	mov bx, [rmc_fh]
	mov cx, [rmc_len]
	mov dx, iobuf
	mov ah, 0x3F
	int 0x21
	jc .e
	movzx eax, ax
	mov [rmc_ret], eax
	ret
.e:	mov dword [rmc_ret], 0
	ret

	bits 16
; vbe_setbank (real mode) -- window A to bank vbe_bank (granularity units)
vbe_setbank:
	mov ax, 0x4F05
	xor bx, bx
	mov dx, [vbe_bank]
	int 0x10
	movzx eax, ax
	mov [rm_ret], eax
	ret

; vbe_set (real mode) -- find a VBE mode vbe_w x vbe_h, direct colour,
; 16 bpp (else 15), with a linear framebuffer (VBE 2.0) or else a
; writable 64 KiB window A (VBE 1.2: the S3 and Cirrus BIOSes in 86Box);
; set it, fill vbe_out; rm_ret = its linear address or 0
VBE_MI		equ iobuf + 512		; ModeInfoBlock
vbe_set:
	mov dword [rm_ret], 0
	mov word [vbe_best], 0xFFFF
	mov byte [vbe_rank], 0
	mov di, iobuf
	mov dword [di], 'VBE2'
	mov ax, 0x4F00
	int 0x10
	cmp ax, 0x004F
	jne .r
	cmp word [iobuf + 4], 0x0102
	jb .r
	mov si, [iobuf + 14]		; mode list (far pointer)
	mov ax, [iobuf + 16]
	mov [vbe_lseg], ax
.next:	push es
	mov es, [vbe_lseg]
	mov cx, [es:si]
	pop es
	cmp cx, 0xFFFF
	je .set
	add si, 2
	push si
	push cx
	mov ax, 0x4F01
	mov di, VBE_MI
	int 0x10
	pop cx
	pop si
	cmp ax, 0x004F
	jne .next
	mov ax, [VBE_MI]		; supported, graphics
	and ax, 0x0011
	cmp ax, 0x0011
	jne .next
	mov ax, [vbe_w]
	cmp [VBE_MI + 18], ax
	jne .next
	mov ax, [vbe_h]
	cmp [VBE_MI + 20], ax
	jne .next
	cmp byte [VBE_MI + 27], 6	; direct colour
	jne .next
	xor dl, dl			; rank: LFB 4, else window 2; 16 bpp +1
	test byte [VBE_MI], 0x80
	jz .win
	cmp dword [VBE_MI + 40], 0
	je .win
	mov dl, 4
	jmp .bpp
.win:	mov al, [VBE_MI + 2]		; window A: exists, writable
	and al, 5
	cmp al, 5
	jne .next
	cmp word [VBE_MI + 8], 0xA000
	jne .next
	mov dl, 2
.bpp:	mov al, [VBE_MI + 25]
	cmp al, 16
	je .b16
	cmp al, 15
	jne .next
	jmp .rk
.b16:	inc dl
.rk:	cmp dl, [vbe_rank]
	jbe .next
	mov [vbe_rank], dl
	mov [vbe_best], cx
	jmp .next
.set:	mov cx, [vbe_best]
	cmp cx, 0xFFFF
	je .r
	mov ax, 0x4F01			; its mode info again
	mov di, VBE_MI
	int 0x10
	mov bx, [vbe_best]
	xor eax, eax
	cmp byte [vbe_rank], 4
	jb .s
	or bx, 0x4000			; with the linear framebuffer
	mov eax, [VBE_MI + 40]		; PhysBasePtr
.s:	mov [vbe_out], eax
	mov ax, 0x4F02
	int 0x10
	cmp ax, 0x004F
	jne .r
	mov byte [vbe_on], 1
	movzx eax, word [VBE_MI + 16]	; BytesPerScanLine
	mov [vbe_out + 4], eax
	movzx eax, word [vbe_w]
	mov [vbe_out + 8], eax
	movzx eax, word [vbe_h]
	mov [vbe_out + 12], eax
	movzx eax, byte [VBE_MI + 25]	; bits per pixel
	mov [vbe_out + 16], eax
	movzx eax, word [vbe_best]
	mov [vbe_out + 20], eax
	movzx eax, word [VBE_MI + 8]	; window A segment, granularity, size
	shl eax, 4
	mov [vbe_out + 24], eax
	movzx eax, word [VBE_MI + 4]
	shl eax, 10
	mov [vbe_out + 28], eax
	movzx eax, word [VBE_MI + 6]
	shl eax, 10
	mov [vbe_out + 32], eax
	mov eax, [seg_lin]
	add eax, vbe_out
	mov [rm_ret], eax
.r:	ret
	bits 32
; ------------------------------------------------------------ syscalls

; sys80 -- FreeBSD i386 syscall from ring 3: eax number, args above a
; dummy return on the user stack (copied to sc_a0..2), result in eax, CF
; clear (frame: ebp+36 eax, +40 eip, +48 eflags, +52 user esp)
sys80:
	pushad
	push ds
	push es
	mov ebp, esp			; ebp+36 eax, +48 eflags, +56 args
	mov ax, SEL_D32
	mov ds, ax
	mov ax, SEL_FD
	mov es, ax
	SPINP 12
%ifdef RING0
	lea esi, [ebp + 52]		; (same privilege: no esp pushed)
%else
	mov esi, [ebp + 52]		; user esp: dummy, a0, a1, a2
%endif
	mov eax, [es:esi + 4]
	mov [sc_a0], eax
	mov eax, [es:esi + 8]
	mov [sc_a1], eax
	mov eax, [es:esi + 12]
	mov [sc_a2], eax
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
	cmp eax, O64_CLOCK
	je sys_clock
	cmp eax, O64_MAPROM
	je sys_maprom
	cmp eax, O64_REGION
	je sys_region
	cmp eax, O64_DISCARD
	je sys_discard
	cmp eax, O64_MEMINFO
	je sys_meminfo
	cmp eax, O64_TRAP
	je sys_trap
	cmp eax, O64_ATEXIT
	je sys_atexit
	cmp eax, O64_DUMP
	je sys_dump
	cmp eax, O64_ENV
	je sys_env
	cmp eax, O64_VBESET
	je sys_vbeset
	cmp eax, O64_VBEBANK
	je sys_vbebank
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

sys_clock:
	mov eax, [seg_lin]
	add eax, ticks
	jmp sys_ret

sys_atexit:
	mov eax, [sc_a0]
	mov [atexit_fn], eax
	xor eax, eax
	jmp sys_ret

sys_dump:
	mov eax, [sc_a0]
	mov [dump_virt], eax
	mov eax, [sc_a1]
	mov [dump_lenp], eax
	xor eax, eax
	jmp sys_ret

sys_env:
	mov eax, [env_lin]
	jmp sys_ret

; sys_vbeset(w, h) / sys_vbebank(bank) -- int 10h VBE through rm_call
sys_vbeset:
	mov eax, [sc_a0]
	mov [vbe_w], ax
	mov eax, [sc_a1]
	mov [vbe_h], ax
	mov eax, vbe_set
	call rm_call
	mov eax, [rm_ret]
	jmp sys_ret
sys_vbebank:
	mov eax, [sc_a0]
	mov [vbe_bank], ax
	mov eax, vbe_setbank
	call rm_call
	mov eax, [rm_ret]
	jmp sys_ret

sys_dmabuf:
	mov eax, [dma_phys]
	jmp sys_ret

sys_meminfo:
	mov eax, [phys_end]
	sub eax, [phys_next]
	shr eax, 12
	add eax, [nfree]
	add eax, [fifo_cnt]
	jmp sys_ret

; sys_maprom(virt, max) -- the ROM file as a converted, evictable region
sys_maprom:
	mov eax, [sc_a0]
	mov edx, [rom_size]
	cmp edx, [sc_a1]
	jbe .s
	mov edx, [sc_a1]
.s:	add edx, 0xFFF
	and edx, ~0xFFF
	add edx, eax
	push eax
	call discard			; (nothing should be there)
	pop eax
	push ebx
	call rg_add32
	mov dword [ebx + RG_KIND], K_FILE
	mov dword [ebx + RG_PAT], 1
	mov dword [ebx + RG_FOFF], 0
	mov eax, [rom_size]
	mov [ebx + RG_FLEN], eax
	mov eax, [rom_conv]
	mov [ebx + RG_CONV], eax
	mov dword [ebx + RG_EVICT], 1
	pop ebx
	mov eax, [rd_len]		; the 'R' payload: skipped
	mov [rd_pos], eax
	mov eax, [rom_size]
	jmp sys_ret

; sys_region(virt, len, pattern) -- the whole pages inside the range
; (bytes of partial pages at its ends are not touched)
sys_region:
	mov eax, [sc_a0]
	mov edx, eax
	add edx, [sc_a1]
	and edx, ~0xFFF
	add eax, 0xFFF
	and eax, ~0xFFF
	call discard
	push ebx
	call rg_add32
	mov dword [ebx + RG_KIND], K_PAT
	mov ecx, [sc_a2]
	mov [ebx + RG_PAT], ecx
	pop ebx
	xor eax, eax
	jmp sys_ret

; sys_trap(virt, len) -- whole pages: a fault there ends the run
sys_trap:
	mov eax, [sc_a0]
	mov edx, eax
	add edx, [sc_a1]
	and edx, ~0xFFF
	add eax, 0xFFF
	and eax, ~0xFFF
	call discard
	push ebx
	call rg_add32
	mov dword [ebx + RG_KIND], K_TRAP
	pop ebx
	xor eax, eax
	jmp sys_ret

; sys_discard(virt, len)
sys_discard:
	mov eax, [sc_a0]
	mov edx, eax
	add edx, [sc_a1]
	add eax, 0xFFF			; whole pages inside the range only
	and eax, ~0xFFF
	and edx, ~0xFFF
	call discard
	xor eax, eax
	jmp sys_ret

; rg_add32(eax=start, edx=end) -> ebx = a new region (PM)
rg_add32:
	movzx ebx, word [nreg]
	cmp bx, NREG
	jae .full
	inc word [nreg]
	shl ebx, 5
	add ebx, regions
	mov [ebx + RG_START], eax
	mov [ebx + RG_END], edx
	xor eax, eax
	mov [ebx + RG_KIND], eax
	mov [ebx + RG_PAT], eax
	mov [ebx + RG_FOFF], eax
	mov [ebx + RG_FLEN], eax
	mov [ebx + RG_CONV], eax
	mov [ebx + RG_EVICT], eax
	ret
.full:	mov dword [r_reason], R_SYS
	mov dword [r_sys], -1
	jmp finish

; sys_mapphys -- uncached 4 KiB pages (PCD | PWT) for [phys, phys + len)
sys_mapphys:
	mov esi, [sc_a0]		; phys
	mov ecx, [sc_a1]		; len
	mov eax, esi
	and eax, 0xFFF
	add ecx, eax
	add ecx, 0xFFF
	shr ecx, 12			; pages
	mov eax, [mmio_next]
	mov edx, ecx
	shl edx, 12
	add edx, eax
	jc .full
	cmp edx, V_SCR & ~0x3FFFFF
	ja .full
	mov [mmio_next], edx
	push eax
	mov edi, eax
	and esi, ~0xFFF
.pg:	mov eax, edi
	call ensure_pt
	jc .oom
	PTE
	mov eax, esi
	or eax, 0x1F			; present, writable, user, PWT, PCD
	mov [es:edx], eax
	FLUSH_TLB			; (edi)
	add edi, 0x1000
	add esi, 0x1000
	loop .pg
	pop eax
	mov edx, [sc_a0]
	and edx, 0xFFF
	add eax, edx
	jmp sys_ret
.oom:	pop eax
.full:	xor eax, eax
	jmp sys_ret

sys_exit:
	mov eax, [sc_a0]
	mov [r_code], eax
	mov dword [r_reason], R_EXIT
	jmp finish

; sys_read -- the 'R' header, the ROM streamed from the file (unless
; mapped), then 'I' messages
sys_read:
	mov edi, [sc_a1]
	mov ecx, [sc_a2]
	mov eax, [rd_pos]
	cmp eax, [rd_len]
	jae .input
	cmp eax, 8
	jae .rom
	mov edx, 8			; the header
	sub edx, eax
	cmp ecx, edx
	jbe .h1
	mov ecx, edx
.h1:	lea esi, [rhdr + eax]
	mov eax, [rom_size]
	mov [rhdr + 4], eax
	add [rd_pos], ecx
	mov eax, ecx
	rep movsb
	jmp sys_ret
.rom:	mov edx, [rd_len]		; ROM bytes, file order, through iobuf
	sub edx, eax
	cmp ecx, edx
	jbe .r1
	mov ecx, edx
.r1:	cmp ecx, IOSZ
	jbe .r2
	mov ecx, IOSZ
.r2:	sub eax, 8
	mov [rmc_off], eax
	mov [rmc_len], ecx
	mov ax, [fhs + 2]
	mov [rmc_fh], ax
	mov eax, rm_read
	call rm_call
	mov ecx, [rmc_ret]
	test ecx, ecx
	jz .eof
	add [rd_pos], ecx
	mov eax, ecx
	mov esi, iobuf
	rep movsb			; (may page the core's buffer in)
	jmp sys_ret
.eof:	xor eax, eax
	jmp sys_ret
.input:	cmp dword [im_pos], 12		; then 'I' messages, one per request
	jb .i1
	mov dword [im_pos], 0
	inc dword [n_inputs]
	call kbd_poll			; the controller word from the keyboard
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

; kbd_poll -- read the 8042 (IRQ1 stays masked, also in rm_call: the
; bytes wait in the controller) and build the controller word in im_msg:
; buttons << 16 | stick x << 8 | stick y, keys as in docs/controls.md.
; Scan code set 1 (the 8042 translates); a key pressed since the last poll
; counts even if already released (a field can take a second on a 486).
; F10 ends the run (reason quit; not Esc: the harness sends Esc past the
; BIOS prompt).
kbd_poll:
	push ebx
	push ecx
	push edx
	push esi
.rd:	in al, 0x64
	test al, 1
	jz .build
	in al, 0x60			; (no mouse on these machines: status
	cmp al, 0xE0			; bit 5 is a timeout on AT controllers)
	je .rd				; (arrows: E0 xx = keypad xx)
	movzx ebx, al
	and bl, 0x7F
	test al, 0x80
	jnz .up
	cmp bl, 0x44			; F10
	je .esc
	mov byte [kbd_st + ebx], 3	; down, seen
	jmp .rd
.up:	and byte [kbd_st + ebx], 2	; up (seen stays until built)
	jmp .rd
.esc:	mov dword [r_reason], R_QUIT
	jmp finish
.build:	xor edx, edx			; buttons
	mov esi, kbd_map
.b:	movzx ebx, byte [esi]
	test ebx, ebx
	jz .stick
	cmp byte [kbd_st + ebx], 0
	je .b1
	or dx, [esi + 1]
.b1:	add esi, 3
	jmp .b
.stick:	shl edx, 16
	xor ecx, ecx			; x, y
	cmp byte [kbd_st + 0x4B], 0	; left
	je .s1
	sub ecx, 80
.s1:	cmp byte [kbd_st + 0x4D], 0	; right
	je .s2
	add ecx, 80
.s2:	mov dh, cl
	xor ecx, ecx
	cmp byte [kbd_st + 0x48], 0	; up
	je .s3
	add ecx, 80
.s3:	cmp byte [kbd_st + 0x50], 0	; down
	je .s4
	sub ecx, 80
.s4:	mov dl, cl
	mov [im_msg + 8], edx
	mov ecx, 128			; presses are counted once
	xor ebx, ebx
.c:	and byte [kbd_st + ebx], 1
	inc ebx
	loop .c
	pop esi
	pop edx
	pop ecx
	pop ebx
	ret

sys_write:
	mov esi, [sc_a1]
	mov ecx, [sc_a2]
	mov eax, [sc_a0]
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
.log:	cmp byte [con_on], 0		; fd 2 to the debug console as well
	je .lg
	push esi
	push ecx
	jecxz .l9
.l8:	mov al, [es:esi]
	out 0xE9, al
	inc esi
	loop .l8
.l9:	pop ecx
	pop esi
.lg:	mov edi, [log_pos]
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
.ret:	mov eax, [sc_a2]
	jmp sys_ret

; on_header -- a message header is complete (hdr)
on_header:
	cmp byte [hdr], 'F'
	jne .r
	push eax
	push edx
	mov ebx, [n_frames]
	inc dword [n_frames]
	call clock_read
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
	mov ax, SEL_D32
	mov ds, ax
	mov ax, SEL_FD
	mov es, ax
	call clock_read
	mov [tsc_end], eax
	mov [tsc_end + 4], edx
	mov ax, SEL_D32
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
	mov ecx, [seg_lin]		; on this loader's stack, flat: the
	add ecx, pm_stack_top		; core's stack pages may not be present,
	mov bx, SEL_FD			; and a page fault in ring 0 on its own
	mov ss, bx			; stack is a triple fault
	mov esp, ecx
	call far [far_ptr]
	mov ax, SEL_D32
	mov ds, ax
	mov ss, ax
	mov esp, pm_stack_top
	mov ax, SEL_FD
	mov es, ax
.nx:	mov eax, [dump_lenp]		; O64_DUMP: the length, while paged
	test eax, eax
	jz .nd
	mov eax, [es:eax]
	mov [dump_len], eax
.nd:	mov ax, SEL_D32
	mov es, ax
	mov eax, cr0
	and eax, 0x7FFFFFFF
	mov cr0, eax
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
	call pic_rm
	sti
	cmp byte [vbe_on], 0		; back to text mode after O64_VBESET
	je report
	mov ax, 0x0003
	int 0x10
	jmp report

; ------------------------------------------------------------ report

report:
	mov eax, [phys_next]		; frames ever taken from the block
	sub eax, [phys_lo]
	shr eax, 12
	mov [n_frames_used], eax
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
.files:	call rg_report
	mov dx, name_times		; TIMES.BIN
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
	mov bx, [fhs]
	mov ah, 0x3E
	int 0x21
	mov bx, [fhs + 2]
	mov ah, 0x3E
	int 0x21
	call xms_free
	mov ax, 0x4C00
	cmp dword [r_reason], R_DONE
	je .x
	mov al, 1
.x:	int 0x21

; rg_report -- per region: start, end, resident pages (real mode, after
; the run: where the frames went)
rg_report:
	call unreal
	xor bx, bx
.r:	cmp bx, [nreg]
	jae .x
	push bx
	shl bx, 5
	add bx, regions
	mov dx, msg_rg
	call print
	mov eax, [bx + RG_START]
	call hex32
	mov dx, msg_sp
	call print
	mov eax, [bx + RG_END]
	call hex32
	mov dx, msg_sp
	call print
	mov esi, [bx + RG_START]	; count present pages
	xor edi, edi
.p:	cmp esi, [bx + RG_END]
	jae .c
	mov eax, esi
	call v2p_rm
	test eax, eax
	jz .n
	inc edi
.n:	add esi, 0x1000
	jmp .p
.c:	mov eax, edi
	call hex32
	cmp dword [bx + RG_START], 0x00434000	; core data: resident runs
	jae .runs
	jmp .rd
.runs:	cmp dword [bx + RG_START], 0x00500000
	jae .rd
	mov esi, [bx + RG_START]	; " start+pages" for every run
	xor edi, edi			; edi = run length
.rl:	cmp esi, [bx + RG_END]
	jae .re
	mov eax, esi
	call v2p_rm
	test eax, eax
	jz .r0
	test edi, edi
	jnz .r1
	mov dx, msg_sp
	call print
	mov eax, esi
	call hex32
	mov dl, '+'
	mov ah, 2
	int 0x21
	cmp byte [con_on], 0
	je .r1
	mov al, '+'
	out 0xE9, al
.r1:	inc edi
	jmp .rn
.r0:	test edi, edi
	jz .rn
	mov eax, edi
	call hex32
	xor edi, edi
.rn:	add esi, 0x1000
	jmp .rl
.re:	test edi, edi
	jz .nm
	mov eax, edi
	call hex32
	jmp .nm
.rd:	cmp dword [bx + RG_START], 0x7FFF0000	; RDRAM: resident pages per MiB
	jne .nm
	mov esi, 0x80000000
.mb:	xor edi, edi
	mov ecx, 256
.mp:	mov eax, esi
	push ecx
	call v2p_rm
	pop ecx
	test eax, eax
	jz .mn
	inc edi
.mn:	add esi, 0x1000
	loop .mp
	mov dx, msg_sp
	call print
	mov eax, edi
	call hex32
	cmp esi, 0x80800000
	jb .mb
.nm:	mov dx, msg_nl
	call print
	pop bx
	inc bx
	jmp .r
.x:	ret

; v2p_rm(eax=virtual) -> eax = physical or 0 (not present), ecx = bytes
; left in its page (real mode, after the run: walks the tables)
v2p_rm:
	push ebx
	push edx
	mov edx, eax
	mov ebx, eax
	shr ebx, 22
	mov ecx, [pd_phys]
	mov ebx, [fs:ecx + ebx * 4]
	test ebx, 1
	jz .no
	and ebx, ~0xFFF
	mov ecx, edx
	shr ecx, 12
	and ecx, 1023
	mov ebx, [fs:ebx + ecx * 4]
	test ebx, 1
	jz .no
	and ebx, ~0xFFF
	mov eax, edx
	and eax, 0xFFF
	add eax, ebx
	jmp .r
.no:	xor eax, eax
.r:	mov ecx, edx
	and ecx, 0xFFF
	neg ecx
	add ecx, 0x1000
	pop edx
	pop ebx
	ret

; copy_lo(esi=virtual, di=buffer here, ecx=bytes) -- absent pages: zeros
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
	call v2p_rm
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
	mov ecx, ebx
	test eax, eax
	jz .zero
	mov esi, eax
	a32 rep movsb
	jmp .c
.zero:	xor al, al
	a32 rep stosb
.c:	pop ds
	pop es
	pop esi
	add esi, ebx
	sub edx, ebx
	jmp .lp
.done:	popad
	ret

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
.d:	cmp byte [con_on], 0
	je .n
	out 0xE9, al
.n:	mov dl, al
	mov ah, 2
	int 0x21
	pop eax
	loop .lp
	pop dx
	pop cx
	pop eax
	ret

; print(dx='$'-terminated) -- to stdout, and the debug console if any
print:
	cmp byte [con_on], 0
	je .d
	push si
	push ax
	mov si, dx
.c:	mov al, [si]
	cmp al, '$'
	je .e
	out 0xE9, al
	inc si
	jmp .c
.e:	pop ax
	pop si
.d:	mov ah, 9
	int 0x21
	ret

; env_has(di = "NAME=value", NUL) -> al = 1 if the DOS environment has
; that string (keeps the others)
env_has:
	push ds
	push si
	push bx
	mov bx, di
	xor ah, ah
	mov ax, [0x2C]
	mov ds, ax
	xor si, si
	mov ah, 0
.v:	cmp byte [si], 0		; end of the block
	je .r
	mov di, bx
	push si
.m:	mov al, [cs:di]
	test al, al
	jz .hit
	cmp al, [si]
	jne .no
	inc si
	inc di
	jmp .m
.hit:	pop si
	mov ah, 1
	jmp .r
.no:	pop si
.sk:	lodsb				; next string
	test al, al
	jnz .sk
	jmp .v
.r:	mov al, ah
	pop bx
	pop si
	pop ds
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
err_fpu:
	mov dx, msg_fpu
	jmp fail
err_xms:
	mov dx, msg_xms
	jmp fail
err_mem:
	mov dx, msg_mem
	jmp fail
err_reg:
	mov dx, msg_reg
	jmp fail
err_file:
	mov dx, msg_file
	jmp fail
err_elf:
	mov dx, msg_elf
	jmp fail

; ------------------------------------------------------------ data

msg_usage:	db 'usage: O64 CORE ROM FRAMES', 13, 10, '$'
msg_v86:	db 'O64: the CPU is in V86 mode (remove EMM386/JEMM)', 13, 10, '$'
msg_cpu:	db 'O64: needs an i486 or later', 13, 10, '$'
msg_fpu:	db 'O64: needs an FPU (486DX, or SX with a 487)', 13, 10, '$'
msg_xms:	db 'O64: no usable XMS (HIMEMX)', 13, 10, '$'
msg_mem:	db 'O64: not enough memory', 13, 10, '$'
msg_reg:	db 'O64: too many regions', 13, 10, '$'
msg_file:	db 'O64: file error', 13, 10, '$'
msg_elf:	db 'O64: not an i386 ELF', 13, 10, '$'
msg_loaded:	db 'O64: loaded, running', 13, 10, '$'
msg_rep:	db 'O64 report', 13, 10, '$'
msg_nl:		db 13, 10, '$'
msg_rg:		db 'region $'
msg_sp:		db ' $'
name_times:	db 'TIMES.BIN', 0
name_frame:	db 'FRAME.RAW', 0
name_log:	db 'LOG.TXT', 0
name_dump:	db 'DUMP.BIN', 0
s_con:		db 'O64CON=1', 0
con_on:		db 0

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
	dw .o, n_frames_used, 4
	dw .p, xms_kb, 4
	dw .q, n_pf, 4
	dw .r, n_filein, 4
	dw .s, n_anon, 4
	dw .t, n_evict, 4
	dw .u, has_tsc4, 4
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
.o:	db 'pages_used=$'
.p:	db 'xms_kb=$'
.q:	db 'faults=$'
.r:	db 'file_pages=$'
.s:	db 'anon_pages=$'
.t:	db 'evictions=$'
.u:	db 'tsc=$'

im_msg:		db 'I', 0, 0, 0
		dd 4, 0			; header, then controller word 0
im_pos:		dd 12
kbd_st:		times 128 db 0		; per set-1 code: 1 down, 2 pressed since
					; the last poll
kbd_map:	db 0x2D			; set-1 code, then the button bits
		dw 0x8000		; X: A
		db 0x2E
		dw 0x4000		; C: B
		db 0x2C
		dw 0x2000		; Z: Z
		db 0x1C
		dw 0x1000		; Enter: Start
		db 0x14
		dw 0x0800		; T G F H: D-pad
		db 0x22
		dw 0x0400
		db 0x21
		dw 0x0200
		db 0x23
		dw 0x0100
		db 0x10
		dw 0x0020		; Q E: L R
		db 0x12
		dw 0x0010
		db 0x17
		dw 0x0008		; I K J L: C buttons
		db 0x25
		dw 0x0004
		db 0x24
		dw 0x0002
		db 0x26
		dw 0x0001
		db 0
rhdr:		db 'R', 0, 0, 0
		dd 0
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
	dw 0xFFFF, 0			; 0x38 flat code 32, ring 3
	db 0, 0xFA, 0xCF, 0
	dw 0xFFFF, 0			; 0x40 flat data 32, ring 3
	db 0, 0xF2, 0xCF, 0
	dw 103, 0			; 0x48 TSS (base set at run time)
	db 0, 0x89, 0x00, 0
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
phys_lo:	resd 1
phys_next:	resd 1
phys_end:	resd 1
pd_phys:	resd 1
free_head:	resd 1
nfree:		resd 1
fifo_lin:	resd 1
fifo_head:	resd 1
fifo_cnt:	resd 1
dma_phys:	resd 1
tsc_hz:		resd 1
has_tsc:	resb 1
		resb 3
has_tsc4	equ has_tsc
fpu_sw:		resw 1
fhs:		resw 2			; core, ROM
phnum:		resw 1
entry:		resd 1
rom_size:	resd 1
rom_conv:	resd 1
rd_len:		resd 1
rd_pos:		resd 1
	alignb 8
ticks:		resq 1
cal0:		resq 1
cal1:		resq 1
tsc_go:		resq 1
tsc_end:	resq 1
pic1:		resb 1
pic2:		resb 1
rm_sp:		resw 1
rmc_fn:		resw 1
rmc_fh:		resw 1
rmc_esp:	resd 1
rmc_ss:		resw 1
rmc_off:	resd 1
rmc_len:	resd 1
rmc_ret:	resd 1
rmc_t0:		resd 1
pi_have:	resd 1
pi_off:		resd 1
pf_oom:		resd 1
n_pf:		resd 1
n_filein:	resd 1
n_anon:		resd 1
n_evict:	resd 1
n_frames_used:	resd 1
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
nreg:		resw 1
rm_ret:		resd 1			; VBE routines' result
vbe_out:	resd 9			; O64_VBESET result
vbe_w:		resw 1
vbe_h:		resw 1
vbe_bank:	resw 1
vbe_lseg:	resw 1
vbe_best:	resw 1
vbe_rank:	resb 1
vbe_on:		resb 1
sc_a0:		resd 1
sc_a1:		resd 1
sc_a2:		resd 1
	alignb 4
tss:		resb 104
	alignb 8
regions:	resb NREG * RG_SIZE
idt:		resb 256 * 8
phbuf:		resb 16 * 32
		resb 4096		; (also O64_ATEXIT's)
pm_stack_top:
		resb 1024
rmc_stack_top:
	alignb 16
iobuf:		resb IOSZ
bss_end:
