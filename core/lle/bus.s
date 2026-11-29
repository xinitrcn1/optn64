# optn64 LLE core: the physical address map (32-bit word accesses).
#
#   0x00000000  RDRAM (8 MiB here; up to 0x03EFFFFF reads 0)
#   0x03F00000  RDRAM registers        0x04000000  SP DMEM/IMEM, mirrored
#   0x04040000  SP registers ...       0x04800000  SI registers (rcp.s)
#   0x05000000  cartridge domain 2     0x08000000  SRAM / FlashRAM
#   0x10000000  cartridge ROM          0x1FC00000  PIF ROM, 0x1FC007C0 PIF RAM

	.include "defs.inc"
	.include "lle.inc"

	.section .rdram, "aw", @nobits
	.globl rdram
rdram:		.space RDRAM_SIZE	# host 0x80000000 (core.ld)
	.section .spmem, "aw", @nobits
	.globl spmem
spmem:		.space 0x2000		# host 0xA4000000

	.bss
	.balign 16
	.globl pifram, pifrom
pifram:		.space 64
pifrom:		.space 0x7C0
	.ifdef DEBUG
isv_buf:	.space 0x10000		# ISViewer: 0x13FF0000..
isv_out:	.space 0x10000
	.endif
	.text

# Cartridge writes (n64-systemtest tests/cart_memory/write.rs): the PI
# keeps the first written word; the next read from the cartridge returns
# it instead of ROM data, and it decays after a short while (between ~40
# and ~330 CPU cycles on hardware).  STATUS.IOBUSY is set meanwhile.
	.set CL_DECAY, 150
	.bss
cl_val:		.space 4
cl_on:		.space 4
cl_until:	.space 4
	.text
	.globl cart_latch_live
cart_latch_live:			# -> ZF clear while the latch holds
	cmpl $0, cl_on
	je 1f
	movl cyc_lo, %eax
	subl cl_until, %eax
	js 2f
	movl $0, cl_on
1:	xorl %eax, %eax			# ZF set
	ret
2:	orl $1, %eax			# ZF clear
	ret

# bus_r32(eax = physical) -> eax (the word containing it)
	.globl bus_r32, bus_w32
bus_r32:
	andl $~3, %eax
	cmpl $0x03F00000, %eax
	jb .Lr_ram
	cmpl $0x04000000, %eax
	jb io_r32			# RDRAM registers
	cmpl $0x04040000, %eax
	jb .Lr_sp
	cmpl $0x04900000, %eax
	jb io_r32			# RCP registers
	cmpl $0x10000000, %eax
	jb io_r32			# cartridge domain 2 (rcp.s)
	cmpl $0x1FC00000, %eax
	jb .Lr_rom
	cmpl $0x1FC007C0, %eax
	jb .Lr_pifrom
	cmpl $0x1FC00800, %eax
	jb .Lr_pifram
	.ifdef DEBUG
	jmp .Lr_isv
	.endif
.Lr_zero:
	xorl %eax, %eax
	ret
.Lr_ram:
	cmpl $RDRAM_SIZE, %eax
	jae .Lr_zero
	movl rdram(%eax), %eax
	ret
.Lr_sp:	andl $0x1FFC, %eax
	movl spmem(%eax), %eax
	ret
.Lr_rom:
	.ifdef DEBUG
	cmpl $0x13FF0000, %eax
	jb 1f
	cmpl $0x14000000, %eax
	jb .Lr_isv
1:
	.endif
	pushl %eax			# a pending cartridge write answers first
	call cart_latch_live
	popl %eax
	jz 2f
	movl $0, cl_on
	movl cl_val, %eax
	ret
2:	subl $0x10000000, %eax
	cmpl rom_size, %eax
	jae .Lr_zero
	movl rom(%eax), %eax
	ret
.Lr_pifrom:
	subl $0x1FC00000, %eax
	movl pifrom(%eax), %eax
	ret
.Lr_pifram:
	subl $0x1FC007C0, %eax
	movl pifram(%eax), %eax
	ret
	.ifdef DEBUG
.Lr_isv:
	subl $0x13FF0000, %eax
	cmpl $0x10000, %eax
	jae .Lr_zero
	movl isv_buf(%eax), %eax
	ret
	.endif

# bus_w32(eax = physical, edx = value)
bus_w32:
	andl $~3, %eax
	cmpl $0x03F00000, %eax
	jb .Lw_ram
	cmpl $0x04000000, %eax
	jb io_w32
	cmpl $0x04040000, %eax
	jb .Lw_sp
	cmpl $0x04900000, %eax
	jb io_w32
	cmpl $0x10000000, %eax
	jb io_w32
	cmpl $0x1FC007C0, %eax
	jb .Lw_cart
	cmpl $0x1FC00800, %eax
	jb .Lw_pifram
	ret
.Lw_ram:
	cmpl $RDRAM_SIZE, %eax
	jae 1f
	movl %edx, rdram(%eax)
1:	ret
.Lw_sp:	andl $0x1FFC, %eax
	movl %edx, spmem(%eax)
	ret
.Lw_pifram:
	subl $0x1FC007C0, %eax
	movl %edx, pifram(%eax)
	jmp pif_written			# (rcp.s: the PIF reacts to command bytes)
.Lw_cart:
	cmpl $0x10000000, %eax		# domain 1 (ROM space): the PI latches
	jb 2f				# the first write until it is read back
	cmpl $0x1FC00000, %eax		# or decays
	jae 2f
	pushl %eax
	pushl %edx
	call cart_latch_live
	popl %edx
	popl %eax
	jnz 2f
	movl %edx, cl_val
	movl $1, cl_on
	movl cyc_lo, %ecx
	addl $CL_DECAY, %ecx
	movl %ecx, cl_until
2:
	.ifdef DEBUG
	cmpl $0x13FF0014, %eax		# ISViewer length: print the buffer
	je isv_print
	cmpl $0x13FF0000, %eax
	jb 1f
	cmpl $0x14000000, %eax
	jae 1f
	subl $0x13FF0000, %eax
	movl %edx, isv_buf(%eax)
1:
	.endif
	ret				# the ROM is read-only

	.ifdef DEBUG
isv_print:
	movl %edx, isv_buf+0x14
	pushl %esi
	movl %edx, %ecx
	andl $0xFFFF, %ecx
	cmpl $0xFFE0, %ecx
	jbe 1f
	movl $0xFFE0, %ecx
1:	xorl %esi, %esi
	jecxz 3f
2:	movl %esi, %eax			# word-native -> byte order
	xorl $3, %eax
	movb isv_buf+0x20(%eax), %al
	movb %al, isv_out(%esi)
	incl %esi
	cmpl %ecx, %esi
	jb 2b
	movl $2, %eax
	movl $isv_out, %edx
	call plat_write
3:	popl %esi
	ret
	.endif
