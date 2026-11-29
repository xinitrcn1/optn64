# optn64 core: entry.

	.include "defs.inc"

	.text

	.globl _start
_start:
	cld
	call rom_receive

	subl $8, %esp			# rates: audio 0 (none yet), VI 50 Hz (PAL)
	movl $0, (%esp)
	movl $50, 4(%esp)
	movl %esp, %edx
	movl $8, %ecx
	movl $MSG_RATE, %eax
	call link_send
	addl $8, %esp

	call wait_input			# first input word starts emulation
	call test_pattern		# M0: no emulation yet

# test_pattern -- moving XOR pattern at 320x240, forever
test_pattern:
	xorl %esi, %esi			# frame number
1:	movl $fb_pixels, %edi
	xorl %edx, %edx			# y
2:	xorl %ecx, %ecx			# x
3:	movl %ecx, %eax
	addl %esi, %eax
	xorl %edx, %eax
	movl %eax, %ebx
	shll $8, %ebx
	orl %edx, %ebx
	shll $8, %ebx
	movb %al, %bl
	addb %cl, %bl
	movl %ebx, (%edi)
	addl $4, %edi
	incl %ecx
	cmpl $320, %ecx
	jb 3b
	incl %edx
	cmpl $240, %edx
	jb 2b
	movl $320, %eax
	movl $240, %edx
	call fb_publish
	incl %esi
	jmp 1b
