# core/dos/voodoo.s -- 3dfx Voodoo Graphics / Voodoo 2: detection, set-up,
# display, framebuffer transfers (the hardware side of the 3dfx kernel;
# the kernel itself is vd_kernel.s).
#
# The card is found on PCI bus 0 (vendor 0x121A, device 1 = SST-1, 2 =
# Voodoo 2), its 16 MiB BAR0 mapped uncached (O64_MAPPHYS): registers at
# +0, the linear frame buffer at +4 MiB, texture memory at +8 MiB.  It is
# set up by hand (no Glide) for 640x480 at 60 Hz, 16 bpp, double buffered
# with a 16-bit depth buffer, and takes the monitor (fbiInit0 VGA
# pass-through).  The core runs with interrupts off, so everything polls:
# vd_wait(n) waits for n free PCI FIFO entries before a burst of writes.
#
# Display (vd_present = rk_present, once per VI field):
#   - the VI shows the image the Voodoo has been drawing (vd_back_addr,
#     with something drawn): swap buffers (immediately, no vsync wait);
#   - it shows the image already in front: nothing;
#   - else (an image the CPU kernel drew in RDRAM, or never drawn): copy
#     RDRAM to the front buffer through the LFB (scaled like the VESA
#     path), every field, as nothing tells us it did not change.
# The 'F' message goes to the loader without pixels, as with VESA.

	.include "defs.inc"
	.include "dos.inc"
	.include "voodoo.inc"

	.set RDRAM_MASK, 0x007FFFFF
	.ifndef VD_DBGF
	.set VD_DBGF, 199		# debug cores: the field logged in detail
	.endif

	.bss
	.balign 4
	.globl vd_on, vd_regs, vd_type, vd_scale, vd_fscale
	.globl vd_back_addr, vd_back_w, vd_back_size, vd_pending
	.globl vd_front_addr, vd_front_w, vd_front_size
vd_on:		.space 4		# the Voodoo kernel is active
vd_regs:	.space 4		# BAR0, virtual
vd_type:	.space 4		# 1 SST-1, 2 Voodoo 2
vd_pci:		.space 4		# config address of the card
vd_scale:	.space 4		# screen pixels per N64 pixel (1, 2)
vd_fscale:	.space 4		# the same, float
vd_back_addr:	.space 4		# RDRAM image the back buffer holds (-1)
vd_back_w:	.space 4		# its width (pixels) and size (2, 3)
vd_back_size:	.space 4
vd_pending:	.space 4		# the back buffer has unshown drawing
vd_front_addr:	.space 4		# RDRAM image in front (-1: none / RDRAM copy)
vd_front_w:	.space 4
vd_front_size:	.space 4
vd_lfbmode:	.space 4		# lfbMode last written
vd_seed:	.space 4		# back images still to seed from RDRAM
vd_srow:	.space 4		# copy: source row address, row bytes
vd_sstep:	.space 4
vd_y:		.space 4
vd_n:		.space 4
	.balign 32
vd_line:	.space VD_W * 2
	.text

# ------------------------------------------------------------------ PCI

# pci_rd(eax=config address) -> eax
pci_rd:
	pushl %edx
	movw $0xCF8, %dx
	outl %eax, %dx
	movw $0xCFC, %dx
	inl %dx, %eax
	popl %edx
	ret

# pci_wr(eax=config address, edx=value)
pci_wr:
	pushl %edx
	pushl %edx
	movw $0xCF8, %dx
	outl %eax, %dx
	popl %eax
	movw $0xCFC, %dx
	outl %eax, %dx
	movl %eax, %edx
	popl %edx
	ret

# ------------------------------------------------------------------ FIFO

# vd_wait(eax=n) -- until the PCI FIFO has n free entries (n <= 63)
	.globl vd_wait
vd_wait:
	pushl %edx
	movl vd_regs, %edx
1:	movl SST_status(%edx), %ecx
	andl $ST_FIFOFREE, %ecx
	cmpl %eax, %ecx
	jb 1b
	popl %edx
	ret

# vd_idle -- until the chip is idle (FIFO drained, nothing drawing)
	.globl vd_idle
vd_idle:
	pushl %edx
	movl vd_regs, %edx
	movl $0, SST_nopCMD(%edx)
1:	movl SST_status(%edx), %ecx
	testl $ST_BUSY, %ecx
	jnz 1b
	movl SST_status(%edx), %ecx	# (twice: the spec's idle check)
	testl $ST_BUSY, %ecx
	jnz 1b
	popl %edx
	ret

# ------------------------------------------------------------------ set-up

# voodoo_init -> eax = 1 when a Voodoo is up (the kernel entries set)
	.globl voodoo_init
voodoo_init:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl $0x80000000, %ebx		# bus 0, devices 0..31
1:	movl %ebx, %eax
	call pci_rd
	cmpl $0x0001121A, %eax
	je 2f
	cmpl $0x0002121A, %eax
	je 2f
	addl $0x800, %ebx
	cmpl $0x80010000, %ebx
	jb 1b
	jmp .Lnone
2:	shrl $16, %eax
	movl %eax, vd_type
	movl %ebx, vd_pci
	leal 0x10(%ebx), %eax		# BAR0 (16 MiB, the BIOS placed it)
	call pci_rd
	andl $0xFF000000, %eax
	jnz 3f
	movl $0xD8000000, %edx		# unassigned: put it high
	leal 0x10(%ebx), %eax
	call pci_wr
	movl $0xD8000000, %eax
3:	movl %eax, %esi
	leal 4(%ebx), %eax		# memory decoding on (status bits kept 0)
	call pci_rd
	movzwl %ax, %edx
	orl $2, %edx
	leal 4(%ebx), %eax
	call pci_wr
	leal 0x40(%ebx), %eax		# initEnable: init registers, PCI FIFO
	movl $3, %edx
	call pci_wr
	movl $O64_MAPPHYS, %eax		# the whole 16 MiB
	movl %esi, %edx
	movl $0x01000000, %ecx
	call o64_call
	testl %eax, %eax
	jz .Lnone
	movl %eax, vd_regs
	movl %eax, %ebp

	# reset: video and graphics, FIFOs
	movl SST_fbiInit1(%ebp), %eax
	orl $0x100, %eax
	movl %eax, SST_fbiInit1(%ebp)
	movl SST_fbiInit0(%ebp), %eax
	orl $6, %eax
	movl %eax, SST_fbiInit0(%ebp)
	call vd_idle
	movl SST_fbiInit0(%ebp), %eax
	andl $~7, %eax			# (pass-through still off)
	movl %eax, SST_fbiInit0(%ebp)
	call vd_idle

	# video: 640x480, 25 MHz-class dot clock (PLL 0: 14.318 * 55 / 16 / 2)
	movl $(96 | (704 << 16)), SST_hSync(%ebp)
	movl $(2 | (523 << 16)), SST_vSync(%ebp)
	movl $(48 | (33 << 16)), SST_backPorch(%ebp)
	movl $((VD_W - 1) | (VD_H << 16)), SST_videoDimensions(%ebp)
	movl $(4 << 8), SST_dacData(%ebp)		# PLL index 0
	movl $((5 << 8) | 0x35), SST_dacData(%ebp)	# m
	movl $((5 << 8) | 0x2E), SST_dacData(%ebp)	# n1 | n2 << 5
	# fbiInit1: 640 / 32 = 20 tiles (bits 7:4 = tiles / 2), video reset off
	movl SST_fbiInit1(%ebp), %eax
	andl $~0x1F0, %eax
	orl $(10 << 4), %eax
	movl %eax, SST_fbiInit1(%ebp)
	# fbiInit2: buffers VD_PAGES * 4 KiB apart (front, back, depth)
	movl SST_fbiInit2(%ebp), %eax
	andl $~(0x1FF << 11), %eax
	orl $(VD_PAGES << 11), %eax
	movl %eax, SST_fbiInit2(%ebp)
	# gamma: a straight ramp in the 33-entry CLUT
	xorl %ecx, %ecx
4:	movl %ecx, %eax
	shll $3, %eax
	cmpl $255, %eax
	jbe 5f
	movl $255, %eax
5:	movl %eax, %edx
	imull $0x010101, %edx
	movl %ecx, %eax
	shll $24, %eax
	orl %edx, %eax
	movl %eax, SST_clutData(%ebp)
	incl %ecx
	cmpl $33, %ecx
	jb 4b
	# the Voodoo drives the monitor
	movl SST_fbiInit0(%ebp), %eax
	orl $1, %eax
	movl %eax, SST_fbiInit0(%ebp)
	call vd_idle

	# both colour buffers black, depth far
	movl $40, %eax
	call vd_wait
	movl $VD_W, SST_clipLeftRight(%ebp)
	movl $VD_H, SST_clipLowYHighY(%ebp)
	movl $0, SST_color1(%ebp)
	movl $0xFFFF, SST_zaColor(%ebp)
	movl $(FBZ_RGBW | FBZ_ZW), SST_fbzMode(%ebp)	# front
	movl $0, SST_fastfillCMD(%ebp)
	movl $(FBZ_RGBW | FBZ_ZW | FBZ_BACK), SST_fbzMode(%ebp)
	movl $0, SST_fastfillCMD(%ebp)
	movl $0, SST_lfbMode(%ebp)	# 565, write front, read front
	movl $0, vd_lfbmode
	call vd_idle

	DMSG "voodoo: type "
	DHEX vd_type
	DMSG " at "
	DHEX %esi
	DNL
	movl $-1, vd_back_addr
	movl $-1, vd_front_addr
	movl $0, vd_pending
	movl $1, vd_on
	movl $vd_present, rk_present
	call vd_kernel_init		# vd_kernel.s: the drawing entries
	movl $1, %eax
	jmp 9f
.Lnone:
	xorl %eax, %eax
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# vd_setlfb(eax=lfbMode) -- write lfbMode when it changes
	.globl vd_setlfb
vd_setlfb:
	cmpl vd_lfbmode, %eax
	je 1f
	movl %eax, vd_lfbmode
	pushl %eax
	movl $1, %eax
	call vd_wait
	popl %eax
	pushl %edx
	movl vd_regs, %edx
	movl %eax, SST_lfbMode(%edx)
	popl %edx
1:	ret

# ------------------------------------------------------------------ present

# vd_match(eax=RDRAM address, edx=image address) -> ZF set when the VI
# origin eax falls in the image's first two rows (origins may skip a row)
vd_match:
	subl %edx, %eax
	cmpl $2 * 640 * 4, %eax
	jae 1f
	xorl %eax, %eax			# ZF
	ret
1:	orl $1, %eax			# NZ
	ret

	.globl vd_present
vd_present:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl vd_regs, %ebp
	call vi_geom
	testl %eax, %eax
	jz 8f
	movl vi_regs+1*4, %ebx		# ORIGIN
	andl $0x00FFFFFF, %ebx
	.ifdef DEBUG
	movl field_no, %eax
	subl $VD_DBGF, %eax
	cmpl $10, %eax
	jae 7f
	DMSG "present origin "
	DHEX %ebx
	DMSG " back "
	DHEX vd_back_addr
	DMSG " pend "
	DHEX vd_pending
	DMSG " front "
	DHEX vd_front_addr
	DMSG " cimg "
	DHEX cimg_addr
	DHEX cimg_w
	DMSG " viw "
	DHEX vi_regs+2*4
	DNL
7:
	.endif
	cmpl $0, vd_pending
	je 1f
	movl %ebx, %eax
	movl vd_back_addr, %edx
	call vd_match
	jne 1f
	call vd_swap			# the Voodoo's frame
	jmp 8f
1:	cmpl $-1, vd_front_addr
	je 2f
	movl %ebx, %eax
	movl vd_front_addr, %edx
	call vd_match
	je 8f				# still in front
2:	call vd_show_rdram		# a CPU-drawn image
8:
	.ifdef DEBUG
	movl $0, vd_dbg			# log one frame's details
	cmpl $VD_DBGF, field_no
	jne 7f
	movl $1, vd_dbg
7:	incl vd_nfield			# every 60 fields: primitive counts
	cmpl $30, vd_nfield
	jb 9f
	movl $0, vd_nfield
	DMSG "voodoo: native "
	DHEX vd_stats
	DMSG " baked "
	DHEX vd_stats+4
	DMSG " approx "
	DHEX vd_stats+8
	DMSG " cpu "
	DHEX vd_stats+12
	DMSG " tex "
	DHEX vd_stats+16
	DMSG " readback "
	DHEX vd_stats+20
	DNL
9:
	.endif
	xorl %eax, %eax			# 'F' without pixels: timing only
	xorl %edx, %edx
	call fb_publish
	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
	.ifdef DEBUG
	.bss
vd_nfield:	.space 4
	.text
	.endif

# vd_swap -- show the back buffer now (immediate swap)
	.globl vd_swap
vd_swap:
	pushl %edx
	movl $1, %eax
	call vd_wait
	movl vd_regs, %edx
	movl $0, SST_swapbufferCMD(%edx)
	popl %edx
	movl vd_back_addr, %eax
	movl %eax, vd_front_addr
	movl vd_back_w, %eax
	movl %eax, vd_front_w
	movl vd_back_size, %eax
	movl %eax, vd_front_size
	movl $0, vd_pending
	movl $-1, vd_back_addr		# (the old front now: stale)
	ret

# vd_show_rdram -- the VI image (vi_geom: vp_w, vp_h, vp_bpp) from RDRAM
# to the front buffer, scaled to fit 640x480 (x2 when it fits twice)
vd_show_rdram:
	movl $-1, vd_front_addr
	movl $3, vd_seed		# the next Voodoo images start from RDRAM
	movl vi_regs+1*4, %eax		# ORIGIN
	movl %eax, vd_srow
	movl vi_regs+2*4, %eax		# WIDTH pixels per row
	imull vp_bpp, %eax
	movl %eax, vd_sstep
	xorl %eax, %eax			# 565, write front
	jmp vd_copyimg

# vd_seed_back -- a screen image the Voodoo starts drawing just after the
# CPU's frames were shown: its RDRAM contents (borders the game cleared
# with the CPU, 2D drawn before) go to the back buffer first
	.globl vd_seed_back
vd_seed_back:
	cmpl $0, vd_seed
	je 9f
	decl vd_seed
	pushl %ebx
	pushl %esi
	pushl %edi
	movl cimg_addr, %eax
	movl %eax, vd_srow
	movl cimg_size, %ecx		# 2 -> 2 bytes, 3 -> 4
	decl %ecx
	movl $1, %eax
	shll %cl, %eax
	movl %eax, vp_bpp
	movl cimg_w, %eax
	movl %eax, vp_w
	imull vp_bpp, %eax
	movl %eax, vd_sstep
	movl cimg_w, %eax		# height: 3/4 of the width
	imull $3, %eax
	shrl $2, %eax
	movl %eax, vp_h
	movl $0x10, %eax		# 565, write back
	call vd_copyimg
	popl %edi
	popl %esi
	popl %ebx
9:	ret

# vd_copyimg(eax = lfbMode) -- vp_w x vp_h pixels (vp_bpp) from RDRAM
# vd_srow (rows vd_sstep apart) to a buffer, x2 when it fits twice
vd_copyimg:
	call vd_setlfb
	movl $1, %edi			# scale: 2 when it fits twice
	movl vp_w, %eax
	cmpl $VD_W / 2, %eax
	ja 1f
	movl vp_h, %eax
	cmpl $VD_H / 2, %eax
	ja 1f
	incl %edi
1:	movl vp_w, %eax			# clip to the screen
	cmpl $VD_W, %eax
	jbe 1f
	movl $VD_W, vp_w
1:	movl vp_h, %eax
	cmpl $VD_H, %eax
	jbe 1f
	movl $VD_H, vp_h
1:	movl $0, vd_y
.Lsr_row:
	movl vd_y, %eax
	cmpl vp_h, %eax
	jae .Lsr_done
	call vd_row565			# -> vd_line, ecx = dwords
	movl %edi, %ebx			# rows: 1 or 2
	movl vd_y, %edx
	imull %edi, %edx
2:	movl %edx, %eax			# LFB row: + y * 2048
	shll $11, %eax
	addl vd_regs, %eax
	addl $SST_LFB, %eax
	pushl %ecx
	pushl %edx
	pushl %edi
	movl %eax, %edi
	movl $vd_line, %esi
	rep movsl
	popl %edi
	popl %edx
	popl %ecx
	incl %edx
	decl %ebx
	jnz 2b
	movl vd_sstep, %eax
	addl %eax, vd_srow
	incl vd_y
	jmp .Lsr_row
.Lsr_done:
	ret

# vd_row565(edi=scale) -- the row at vd_srow (vp_w pixels, vp_bpp bytes
# each) as 565 into vd_line, each pixel edi times -> ecx = dwords
vd_row565:
	pushl %edi
	movl vd_srow, %esi
	movl vp_w, %ecx
	movl %ecx, vd_n
	pushl %edi
	movl $vd_line, %edi
	popl %eax
	cmpl $2, %eax
	jne .Lr1
.Lr2:	call vd_px565			# doubled: one dword per pixel
	movl %eax, %edx
	shll $16, %edx
	orl %edx, %eax
	movl %eax, (%edi)
	addl $4, %edi
	decl vd_n
	jnz .Lr2
	movl vp_w, %ecx
	popl %edi
	ret
.Lr1:	call vd_px565
	movw %ax, (%edi)
	addl $2, %edi
	decl vd_n
	jnz .Lr1
	movl vp_w, %ecx
	incl %ecx
	shrl $1, %ecx
	popl %edi
	ret

# vd_px565 -- the pixel at esi (RDRAM, vp_bpp) as 565 in eax; esi on
vd_px565:
	movl %esi, %eax
	cmpl $4, vp_bpp
	je 1f
	xorl $2, %eax
	andl $RDRAM_MASK, %eax
	movzwl rdram(%eax), %eax	# RGBA5551
	movl %eax, %edx
	shrl $1, %edx
	andl $0xFFC0, %eax
	andl $0x1F, %edx
	orl %edx, %eax
	addl $2, %esi
	ret
1:	andl $RDRAM_MASK & ~3, %eax
	movl rdram(%eax), %eax		# R<<24 | G<<16 | B<<8 | A
	movl %eax, %edx
	shrl $16, %edx
	andl $0xF800, %edx		# r5
	pushl %edx
	movl %eax, %edx
	shrl $13, %edx
	andl $0x07E0, %edx		# g6
	shrl $11, %eax
	andl $0x001F, %eax		# b5
	orl %edx, %eax
	popl %edx
	orl %edx, %eax
	addl $4, %esi
	ret
