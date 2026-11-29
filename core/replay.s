# optn64 debug tool: replay one captured graphics task (optn64-gfxreplay).
#
# Linked from the same core objects with entry point replay_start; built
# in debug builds only.  stdin: 8 MiB RDRAM, 8 KiB SP memory and a u32 of
# GFXDBG_* flags (raster.s).  stdout: u32 width, u32 height, u32 size
# (2 = 16 bpp, 3 = 32 bpp), u32 colour-image address, then height lines
# of the colour image in guest byte order.  See tools/gfxreplay.py.

	.include "defs.inc"

	.bss
	.balign 4
rp_hdr:	.space 16
rp_line: .space 640*4
	.text

	.globl replay_start
replay_start:
	cld
	movl $rdram, %edx
	movl $0x00800000, %ecx
	call rp_read
	movl $spmem, %edx
	movl $0x2000, %ecx
	call rp_read
	movl $gfx_dbg_flags, %edx
	movl $4, %ecx
	call rp_read
	call mem_init
	call rdp_init
	call raster_init
	finit
	fldcw fpu_cw_near
	movl fpu_cw_near, %eax
	movl %eax, fpu_cw
	call gfx_task
	movl cimg_w, %eax
	movl %eax, rp_hdr
	movl $240, rp_hdr+4
	movl cimg_size, %eax
	movl %eax, rp_hdr+8
	movl cimg_addr, %eax
	movl %eax, rp_hdr+12
	movl $rp_hdr, %edx
	movl $16, %ecx
	call rp_write
	xorl %ebx, %ebx			# lines, converted to guest byte order
1:	movl cimg_w, %ecx		# bytes per line
	cmpl $3, cimg_size
	je 2f
	addl %ecx, %ecx
	jmp 3f
2:	shll $2, %ecx
3:	movl %ecx, %ebp
	movl %ebx, %esi
	imull %ebp, %esi
	addl cimg_addr, %esi
	xorl %edi, %edi
4:	leal (%esi,%edi), %eax
	xorl $3, %eax
	andl $0x7FFFFF, %eax
	movb rdram(%eax), %al
	movb %al, rp_line(%edi)
	incl %edi
	cmpl %ebp, %edi
	jb 4b
	movl $rp_line, %edx
	movl %ebp, %ecx
	call rp_write
	incl %ebx
	cmpl $240, %ebx
	jb 1b
	xorl %eax, %eax
	jmp plat_exit

rp_read:				# edx=buf ecx=len, from fd 0
	pushl %ebx
	pushl %esi
	movl %edx, %ebx
	movl %ecx, %esi
1:	testl %esi, %esi
	jz 2f
	xorl %eax, %eax
	movl %ebx, %edx
	movl %esi, %ecx
	call plat_read
	testl %eax, %eax
	jle 9f
	addl %eax, %ebx
	subl %eax, %esi
	jmp 1b
2:	popl %esi
	popl %ebx
	ret
9:	movl $1, %eax
	jmp plat_exit

rp_write:				# edx=buf ecx=len, to fd 1
	pushl %ebx
	pushl %esi
	movl %edx, %ebx
	movl %ecx, %esi
1:	testl %esi, %esi
	jz 2f
	movl $1, %eax
	movl %ebx, %edx
	movl %esi, %ecx
	call plat_write
	testl %eax, %eax
	jle 9b
	addl %eax, %ebx
	subl %eax, %esi
	jmp 1b
2:	popl %esi
	popl %ebx
	ret
