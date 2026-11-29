# optn64 LLE core (from the shared original): 1 Mbit FlashRAM (Macronix MX29L1100), cartridge domain 2.
#
# Command register 0x08010000, status/data 0x08000000.  Behaviour follows
# libultra's osFlash* usage and the n64brew.dev FlashRAM page:
#   4B pppp  sector erase: set offset (page * 128)     78  erase execute
#   3C       chip erase                                 D2  execute (erase or program)
#   B4       next PI write fills the 128-byte page buffer
#   A5 pppp  program: set offset, then D2 writes the buffer
#   E1       status/ID mode                             F0  read-array mode
# In read-array mode a PI read from 0x08000000 + a reads flash offset a*2.
#
# The same domain holds SRAM on other cartridges (Ocarina of Time).  Nothing
# in the ROM says which; flash games always write a command to 0x08010000
# before touching data, SRAM games never do.  So the domain acts as plain
# SRAM (DMA in/out at the cart offset) until the first flash command, and as
# FlashRAM from then on.  Either way the image lives here and the shim
# persists it (MSG_FLASH both ways).

	.include "defs.inc"

	.set FLASH_SIZE, 0x20000
	.set M_READ, 0
	.set M_STATUS, 1
	.set M_ERASE, 2
	.set M_WRITE, 3
	.set M_CHIP, 4

	.bss
	.balign 4
	.globl flash
flash:		.space FLASH_SIZE		# guest byte order
fl_buf:		.space 128
fl_mode:	.space 4
fl_offset:	.space 4
fl_status:	.space 8			# hi, lo words
fl_is_flash:	.space 4			# a flash command was seen
	.text

	.globl flash_init
flash_init:
	movl $flash, %edi		# erased until the shim sends an image
	movl $FLASH_SIZE/4, %ecx
	movl $0xFFFFFFFF, %eax
	rep stosl
	movl $M_READ, fl_mode
	movl $0x11118004, fl_status
	movl $0xF0000000, fl_status+4
	ret

# flash_r32(eax=phys) -> status word
	.globl flash_r32
flash_r32:
	movl fl_status, %eax
	ret

# flash_w32(eax=phys, edx=value)
	.globl flash_w32
flash_w32:
	cmpl $0x08010000, %eax
	jae 1f
	ret				# writes to the status register: clear
1:	movl $1, fl_is_flash
	movl %edx, %eax
	shrl $24, %eax
	andl $0xFFFF, %edx
	shll $7, %edx			# page * 128
	cmpl $0x4B, %eax
	je .Lsector
	cmpl $0x3C, %eax
	je .Lchip
	cmpl $0x78, %eax
	je .Lexec
	cmpl $0xD2, %eax
	je .Lexec
	cmpl $0xB4, %eax
	je .Lwrbuf
	cmpl $0xA5, %eax
	je .Lprogram
	cmpl $0xE1, %eax
	je .Lstatus
	cmpl $0xF0, %eax
	je .Lread
	ret
.Lsector:
	andl $FLASH_SIZE-1, %edx
	movl %edx, fl_offset
	movl $M_ERASE, fl_mode
	movl $0x11118008, fl_status
	movl $0x00C2001E, fl_status+4
	ret
.Lchip:
	movl $M_CHIP, fl_mode
	movl $0x11118008, fl_status
	movl $0x00C2001E, fl_status+4
	ret
.Lwrbuf:
	movl $M_WRITE, fl_mode
	movl $0x11118004, fl_status
	movl $0x00C2001E, fl_status+4
	ret
.Lprogram:
	andl $FLASH_SIZE-1, %edx
	movl %edx, fl_offset
	movl $M_WRITE, fl_mode
	movl $0x11118004, fl_status
	movl $0x00C2001E, fl_status+4
	ret
.Lstatus:
	movl $M_STATUS, fl_mode
	movl $0x11118001, fl_status
	movl $0x00C2001E, fl_status+4
	ret
.Lread:
	movl $M_READ, fl_mode
	movl $0x11118004, fl_status
	movl $0xF0000000, fl_status+4
	ret
.Lexec:
	pushl %edi
	pushl %esi
	movl fl_mode, %eax
	cmpl $M_ERASE, %eax
	je 1f
	cmpl $M_CHIP, %eax
	je 2f
	cmpl $M_WRITE, %eax
	jne 9f
	movl $fl_buf, %esi		# program the page buffer
	movl fl_offset, %edi
	andl $FLASH_SIZE-128, %edi
	addl $flash, %edi
	movl $32, %ecx
	rep movsl
	jmp 8f
1:	movl fl_offset, %edi		# erase a 16 KiB sector
	andl $FLASH_SIZE-0x4000, %edi
	addl $flash, %edi
	movl $0x4000/4, %ecx
	jmp 3f
2:	movl $flash, %edi
	movl $FLASH_SIZE/4, %ecx
3:	movl $0xFFFFFFFF, %eax
	rep stosl
8:	call flash_send			# persist
9:	popl %esi
	popl %edi
	ret

# flash_dma_read(esi=flash-domain offset, edi=dram, ebx=len)
	.globl flash_dma_read
flash_dma_read:
	pushl %edi
	pushl %ebx
	pushl %esi
	cmpl $0, fl_is_flash
	je 1f				# SRAM: offset as is
	cmpl $M_STATUS, fl_mode
	je .Ldr_status
	addl %esi, %esi			# read array: offset * 2
1:	testl %ebx, %ebx
	jz 9f
	andl $FLASH_SIZE-1, %esi
	movb flash(%esi), %al
	movl %edi, %ecx
	xorl $3, %ecx
	andl $0x7FFFFF, %ecx
	movb %al, rdram(%ecx)
	incl %esi
	incl %edi
	decl %ebx
	jmp 1b
.Ldr_status:				# 8 bytes of status / silicon ID
	movl %edi, %ecx
	andl $0x7FFFFC, %ecx
	movl fl_status, %eax
	movl %eax, rdram(%ecx)
	movl fl_status+4, %eax
	movl %eax, rdram+4(%ecx)
9:	popl %esi
	popl %ebx
	popl %edi
	ret

# flash_dma_write(esi=dram, ebx=len, edi=cart offset) -- fills the page
# buffer (flash) or writes SRAM
	.globl flash_dma_write
flash_dma_write:
	cmpl $0, fl_is_flash
	jne 0f
	pushl %esi			# SRAM: store at the cart offset, persist
	pushl %edi
	pushl %ebx
1:	testl %ebx, %ebx
	jz 2f
	movl %esi, %ecx
	xorl $3, %ecx
	andl $0x7FFFFF, %ecx
	movb rdram(%ecx), %al
	movl %edi, %ecx
	andl $FLASH_SIZE-1, %ecx
	movb %al, flash(%ecx)
	incl %esi
	incl %edi
	decl %ebx
	jmp 1b
2:	popl %ebx
	popl %edi
	popl %esi
	jmp flash_send
0:	pushl %esi
	pushl %edi
	pushl %ebx
	xorl %edi, %edi
1:	cmpl $128, %edi
	jae 9f
	cmpl %ebx, %edi
	jae 9f
	movl %esi, %ecx
	xorl $3, %ecx
	andl $0x7FFFFF, %ecx
	movb rdram(%ecx), %al
	movb %al, fl_buf(%edi)
	incl %esi
	incl %edi
	jmp 1b
9:	popl %ebx
	popl %edi
	popl %esi
	ret

# flash_receive(ecx=len) -- payload of MSG_FLASH from the shim
	.globl flash_receive
flash_receive:
	cmpl $FLASH_SIZE, %ecx
	jne 1f
	movl $flash, %edx
	jmp link_payload
1:	movl %ecx, %eax
	jmp link_skip

flash_send:
	movl $MSG_FLASH, %eax
	movl $flash, %edx
	movl $FLASH_SIZE, %ecx
	jmp link_send_big
