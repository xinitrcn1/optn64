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

# dos_init -- called once from _start before emulation (drivers hook in here)
	.globl dos_init
dos_init:
	call clock_init
	jmp snd_init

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
