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
	jmp snd_init
