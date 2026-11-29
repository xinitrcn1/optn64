# core/dos/dos.s -- DOS core start-up and loader calls (docs/platforms.md)

	.include "dos.inc"

	.text

# o64_call(eax=O64_*, edx=arg0, ecx=arg1) -> eax -- a loader syscall
# (FreeBSD layout: args above a dummy return address)
	.globl o64_call
o64_call:
	pushl %ecx
	pushl %edx
	pushl $0
	int $0x80
	addl $12, %esp
	ret

# o64_call3(eax=O64_*, edx=arg0, ecx=arg1, [esp+4]=arg2) -> eax
	.globl o64_call3
o64_call3:
	pushl 4(%esp)
	pushl %ecx
	pushl %edx
	pushl $0
	int $0x80
	addl $16, %esp
	ret

# dos_early -- before the ROM and boot: size the code caches and RDRAM to
# the machine (O64_MEMINFO: frames free or evictable).  What is left after
# RDRAM and ~3 MiB of fixed tables is split: half to the code caches
# (3/4 main, 1/4 cold; 512 KiB .. the full 16 + 16 MiB), half to the ROM's
# page cache.  Under 24 MiB, the game is told 4 MiB of RDRAM (no Expansion
# Pak: its pages are never touched).
	.globl dos_early
dos_early:
	pushl %ebx
	movl $O64_MEMINFO, %eax
	call o64_call
	shll $12, %eax			# bytes
	movl $0x00800000, %ebx		# RDRAM the game sees
	cmpl $24 << 20, %eax
	jae 1f
	movl $0x00400000, %ebx
	movl %ebx, rdram_eff
	pushl %eax			# RDRAM above it: nothing may touch it
	pushl %ecx
	movl $O64_TRAP, %eax
	movl $rdram + 0x00400000, %edx
	movl $0x00400000, %ecx
	call o64_call
	popl %ecx
	popl %eax
1:	subl %ebx, %eax			# code caches: the rest after RDRAM, the
	subl $9 << 19, %eax		# core's tables (~4 MiB resident) and
	jae 2f				# the ROM's pages (evictable)
	xorl %eax, %eax
2:	cmpl $2 << 20, %eax		# (each half above JIT_RESERVE)
	jae 3f
	movl $2 << 20, %eax
3:	cmpl $32 << 20, %eax
	jbe 4f
	movl $32 << 20, %eax
4:	movl %eax, %ebx			# main 1/2, cold 1/2 (each <= 16 MiB):
	shrl $1, %ebx			# OoT fills them about equally
	subl %ebx, %eax
	cmpl $16 << 20, %eax
	jbe 5f
	movl $16 << 20, %eax
5:	addl $jit, %eax
	movl %eax, %ecx
	subl $JIT_RESERVE_V, %eax
	movl %eax, jit_lim_res
	movl %ecx, %eax
	subl $0x10000, %eax		# (JIT_SLACK)
	movl %eax, jit_lim_slack
	cmpl $16 << 20, %ebx
	jbe 6f
	movl $16 << 20, %ebx
6:	addl $jitc, %ebx
	subl $JIT_RESERVE_V, %ebx
	movl %ebx, cold_lim_res
	popl %ebx
	ret

# dos_init -- called once from _start before emulation (drivers hook in here)
# Display: a 3dfx Voodoo (its own raster kernel, the card scans out), or
# else VESA for the CPU kernel's frames.
	.globl dos_init
dos_init:
	call clock_init
	call snd_init
	call quality_init
	call voodoo_init
	testl %eax, %eax
	jnz 1f
	call vesa_init
1:	ret

# quality_init -- shortcuts for small / slow machines (4 MiB of RDRAM, or
# no TSC: a 486): the CPU raster kernel samples filtered tiles nearest
# (ras_nearest).  O64NEAR=0 / 1 in the DOS environment overrides.  With
# no sound card the audio tasks are not run (au_mute; O64AUDIO=1 runs them).
# O64SKIP=n: frame skipping, n of every n+1 graphics tasks not rasterized
# (an approximation, off by default).
	.section .rodata
s_o64near:	.asciz "O64NEAR="
s_o64audio:	.asciz "O64AUDIO="
s_o64skip:	.asciz "O64SKIP="
	.text
quality_init:
	xorl %eax, %eax
	cmpl $0x00400000, rdram_eff
	jbe 1f
	cmpl $0, cpu_tsc
	jne 2f
1:	incl %eax
2:	movl %eax, ras_nearest
	movl $s_o64near, %eax
	call env_get
	testl %eax, %eax
	jz 3f
	movzbl (%eax), %eax
	subl $'0', %eax
	cmpl $1, %eax
	ja 3f
	movl %eax, ras_nearest
3:	xorl %eax, %eax			# no sound card: audio tasks not run
	cmpl $0, snd_drv		# (O64AUDIO=1 runs them anyway)
	sete %al
	movl %eax, au_mute
	movl $s_o64audio, %eax
	call env_get
	testl %eax, %eax
	jz 4f
	cmpb $'1', (%eax)
	jne 4f
	movl $0, au_mute
4:	movl $s_o64skip, %eax		# O64SKIP=n: frame skipping (raster.s)
	call env_get
	testl %eax, %eax
	jz 5f
	movzbl (%eax), %eax
	subl $'0', %eax
	cmpl $9, %eax
	ja 5f
	movl %eax, ras_skip_n
5:	ret

# clock_init -- dos_clock's source: the TSC if the CPU has one (cpu_tsc),
# else the loader's IRQ0 tick count plus PIT channel 0 (1193182 Hz)
	.bss
	.globl dos_clock_hz
dos_clock_hz:	.space 4
clk_ticks:	.space 4		# &u64 IRQ0 ticks (the loader's)
clk_last:	.space 8		# last value returned (monotonic)
	.text
clock_init:
	cmpl $0, cpu_tsc
	je 1f
	movl $O64_TSCHZ, %eax
	call o64_call
	movl %eax, dos_clock_hz
	ret
1:	movl $O64_CLOCK, %eax
	call o64_call
	movl %eax, clk_ticks
	movl $1193182, dos_clock_hz
	ret

# dos_clock -> edx:eax = a monotonic time in dos_clock_hz units (keeps
# every other register, like rdtsc)
	.globl dos_clock
dos_clock:
	cmpl $0, cpu_tsc
	je 1f
	.byte 0x0F, 0x31		# rdtsc (assembled for the i486)
	ret
1:	pushl %ebx
	pushl %ecx
	pushfl
	cli
	movl clk_ticks, %ebx
2:	movl (%ebx), %ecx		# ticks (low), then PIT channel 0 latched
	xorl %eax, %eax
	outb %al, $0x43
	inb $0x40, %al
	movb %al, %ah
	inb $0x40, %al
	xchgb %al, %ah			# count, counting down from 65536
	cmpl (%ebx), %ecx		# a tick in between: again
	jne 2b
	movzwl %ax, %eax
	negl %eax			# elapsed in this tick: 65536 - count
	addl $65536, %eax
	andl $0xFFFF, %eax
	movl 4(%ebx), %edx		# ticks * 65536 + elapsed
	shldl $16, %ecx, %edx
	shll $16, %ecx
	addl %ecx, %eax
	adcl $0, %edx
	cmpl clk_last+4, %edx		# monotonic (an IRQ still pending)
	ja 3f
	jb 4f
	cmpl clk_last, %eax
	jae 3f
4:	movl clk_last, %eax
	movl clk_last+4, %edx
3:	movl %eax, clk_last
	movl %edx, clk_last+4
	popfl
	popl %ecx
	popl %ebx
	ret
