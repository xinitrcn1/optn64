# core/dos/dma.s -- the PC's two 8237 DMA controllers (ISA DMA for the sound
# drivers).  Channels 0-3 move bytes, 4-7 words (address and count in words,
# 128 KiB pages).  Ring 0, interrupts off: plain port I/O.

	.include "dos.inc"

	.section .rodata
# per channel: address port, count port, page port
dma_tab:
	.byte 0x00, 0x01, 0x87,  0x02, 0x03, 0x83,  0x04, 0x05, 0x81,  0x06, 0x07, 0x82
	.byte 0xC0, 0xC2, 0x8F,  0xC4, 0xC6, 0x8B,  0xC8, 0xCA, 0x89,  0xCC, 0xCE, 0x8A
# per controller: mask, mode, flip-flop clear, status
dma_ctl:
	.byte 0x0A, 0x0B, 0x0C, 0x08,  0xD4, 0xD6, 0xD8, 0xD0

	.text

# dma_start(eax=channel, edx=physical, ecx=bytes, ebx=mode) -- program and
# unmask a channel.  mode: 0x58 auto-init memory->device, 0x48 single
# memory->device (the channel bits are added here).  The buffer must not
# cross a 64 KiB (8-bit) / 128 KiB (16-bit) boundary.
	.globl dma_start
dma_start:
	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %esi			# channel
	movl %edx, %edi			# physical
	movl %ecx, %ebp			# bytes
	leal (%esi,%esi,2), %ecx
	addl $dma_tab, %ecx		# ecx -> ports
	movl %esi, %eax
	shrl $2, %eax
	leal dma_ctl(,%eax,4), %eax	# eax -> controller ports
	pushl %eax
	movzbl (%eax), %edx		# mask the channel
	movl %esi, %eax
	andl $3, %eax
	orl $4, %eax
	outb %al, %dx
	movl (%esp), %eax
	movzbl 2(%eax), %edx		# flip-flop
	outb %al, %dx
	movzbl 1(%eax), %edx		# mode
	movl %esi, %eax
	andl $3, %eax
	orl %ebx, %eax
	outb %al, %dx
	movl %edi, %eax			# address (words on 4-7)
	cmpl $4, %esi
	jb 1f
	shrl $1, %eax
	shrl $1, %ebp
1:	movzbl (%ecx), %edx
	outb %al, %dx
	movb %ah, %al
	outb %al, %dx
	movl %edi, %eax			# page
	shrl $16, %eax
	cmpl $4, %esi
	jb 2f
	andl $0xFE, %eax
2:	movzbl 2(%ecx), %edx
	outb %al, %dx
	leal -1(%ebp), %eax		# count - 1
	movzbl 1(%ecx), %edx
	outb %al, %dx
	movb %ah, %al
	outb %al, %dx
	popl %eax			# unmask
	movzbl (%eax), %edx
	movl %esi, %eax
	andl $3, %eax
	outb %al, %dx
	popl %ebp
	popl %edi
	popl %esi
	ret

# dma_addr(eax=channel) -> eax = low 16 bits (8-bit channels) / 17 bits
# (16-bit) of the byte address of the channel's next transfer
	.globl dma_addr
dma_addr:
	pushl %esi
	pushl %edi
	movl %eax, %esi
	leal (%esi,%esi,2), %edi
	addl $dma_tab, %edi
	movl %esi, %eax
	shrl $2, %eax
	movzbl dma_ctl+2(,%eax,4), %ecx	# flip-flop port
1:	movl %ecx, %edx			# read twice: the same high byte
	outb %al, %dx
	movzbl (%edi), %edx
	inb %dx, %al
	movb %al, %ah
	inb %dx, %al
	xchgb %al, %ah			# ax = first read
	pushl %eax
	movl %ecx, %edx
	outb %al, %dx
	movzbl (%edi), %edx
	inb %dx, %al
	inb %dx, %al			# high byte again
	popl %edx
	cmpb %al, %dh
	jne 1b
	movzwl %dx, %eax
	cmpl $4, %esi
	jb 2f
	addl %eax, %eax
2:	popl %edi
	popl %esi
	ret

# dma_tc(eax=channel) -> eax nonzero once the channel reached its terminal
# count (reads the controller's status: clears the TC bits of its 4 channels)
	.globl dma_tc
dma_tc:
	movl %eax, %ecx
	shrl $2, %eax
	movzbl dma_ctl+3(,%eax,4), %edx
	xorl %eax, %eax
	inb %dx, %al
	andl $3, %ecx
	shrl %cl, %eax
	andl $1, %eax
	ret

# dma_stop(eax=channel) -- mask the channel
	.globl dma_stop
dma_stop:
	movl %eax, %ecx
	shrl $2, %eax
	movzbl dma_ctl(,%eax,4), %edx
	movl %ecx, %eax
	andl $3, %eax
	orl $4, %eax
	outb %al, %dx
	ret
