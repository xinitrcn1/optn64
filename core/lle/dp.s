# optn64 LLE core: the RDP (DP command interface and rasterizer).
#
# Command interface (n64brew.dev "Reality Display Processor/Interface",
# n64-systemtest tests/rdp): START is latched once (start-valid) until
# END is written; END makes CURRENT = START and the RDP fetches 64-bit
# command words from RDRAM, or from DMEM when XBUS is set, up to END;
# partial commands wait for more.  Freeze holds the fetch.  A list runs
# with START_GCLK | PIPE_BUSY set until SYNC_FULL, which raises the DP
# interrupt.
#
# Rasterizer: the edge walker and span renderers follow angrylion's
# RDP (angrylion-rdp-plus, n64video/rdp/rasterizer.c), which matches the
# hardware bit for bit: 4 sub-scanlines a line, x in s15.16 snapped and
# clipped per sub-scanline, a line's span = the min/max over its valid
# sub-scanlines.

	.include "defs.inc"
	.include "lle.inc"

	.set DS_XBUS, 0x001
	.set DS_FREEZE, 0x002
	.set DS_FLUSH, 0x004
	.set DS_GCLK, 0x008
	.set DS_TMEM, 0x010
	.set DS_PIPE, 0x020
	.set DS_CMD, 0x040
	.set DS_CBUF, 0x080
	.set DS_START_VALID, 0x400
	.set MI_DP, 0x20
	.set NSPAN, 1040

	.bss
	.balign 4
	.globl dp_start, dp_end, dp_cur, dp_status
dp_start:	.space 4
dp_end:		.space 4
dp_cur:		.space 4
dp_status:	.space 4
dp_crashed:	.space 4
cmd_buf:	.space 44*4		# the command being assembled
cmd_pos:	.space 4		# words so far
cmd_len:	.space 4		# words it needs

# state set by commands
fb_addr:	.space 4
fb_fmt:		.space 4
fb_size:	.space 4		# 0 4-bit, 1 8-bit, 2 16-bit, 3 32-bit
fb_width:	.space 4
fill_color:	.space 4
om_hi:		.space 4		# other modes
om_lo:		.space 4
clip_xh:	.space 4		# 10.2
clip_yh:	.space 4
clip_xl:	.space 4
clip_yl:	.space 4
sc_field:	.space 4
sc_keepodd:	.space 4

# edge walker
ew:		.space 44*4
e_flip:		.space 4
e_yl:		.space 4
e_ym:		.space 4
e_yh:		.space 4
e_xl:		.space 4
e_xm:		.space 4
e_xh:		.space 4
e_dxldy:	.space 4
e_xleft:	.space 4
e_xright:	.space 4
e_xlinc:	.space 4
e_xrinc:	.space 4
e_yllimit:	.space 4
e_yhlimit:	.space 4
e_ylfar:	.space 4
e_yhclose:	.space 4
e_cxl:		.space 4		# clip.xl << 1
e_cxh:		.space 4
e_lx:		.space 4		# running span bounds of the line
e_rx:		.space 4
e_allover:	.space 4
e_allunder:	.space 4
e_allinval:	.space 4
e_over:		.space 4
e_under:	.space 4
span_lx:	.space NSPAN*4
span_rx:	.space NSPAN*4
span_valid:	.space NSPAN
	.balign 4
span_majx:	.space NSPAN*4*2	# per sub-scanline (13 bits), for coverage
span_minx:	.space NSPAN*4*2
span_inval:	.space NSPAN*4
	.text

# ------------------------------------------------------------------ registers

	.globl dp_io_r, dp_io_w, rdp_run_dp, pif_written
dp_io_r:				# eax = register index 0..7
	cmpl $0, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	cmpl $2, %eax
	je 3f
	cmpl $3, %eax
	je 4f
	cmpl $4, %eax
	je 5f
	xorl %eax, %eax			# busy counters
	ret
5:	pushl %ecx			# CLOCK: RCP cycles (2 per 3 CPU cycles),
	pushl %edx			# 24 bits (n64-systemtest rsp_timing)
	movl cyc_lo, %eax
	movl cyc_hi, %edx
	addl %eax, %eax
	adcl %edx, %edx
	movl %eax, %ecx			# 64-bit / 3
	movl %edx, %eax
	xorl %edx, %edx
	pushl %ebx
	movl $3, %ebx
	divl %ebx
	movl %ecx, %eax
	divl %ebx
	popl %ebx
	cmpl $0, in_rsp
	je 6f
	subl rsp_owed, %eax
6:	andl $0x00FFFFFF, %eax
	popl %edx
	popl %ecx
	ret
1:	movl dp_start, %eax
	ret
2:	movl dp_end, %eax
	ret
3:	movl dp_cur, %eax
	ret
4:	movl dp_status, %eax
	orl $DS_CBUF, %eax
	ret

dp_io_w:				# eax = index, edx = value
	cmpl $0, %eax
	je 1f
	cmpl $1, %eax
	je 2f
	cmpl $3, %eax
	je 3f
	ret
1:	testl $DS_START_VALID, dp_status	# START: latched once
	jnz 9f
	andl $0x00FFFFF8, %edx
	movl %edx, dp_start
	orl $DS_START_VALID, dp_status
9:	ret
2:	andl $0x00FFFFF8, %edx		# END
	movl %edx, dp_end
	testl $DS_START_VALID, dp_status
	jz 5f
	movl dp_start, %eax
	movl %eax, dp_cur
	andl $~DS_START_VALID, dp_status
	movl $0, cmd_pos		# a new list drops a partial command
5:	orl $DS_GCLK|DS_PIPE, dp_status
	jmp rdp_run_dp
3:	movl dp_status, %eax		# STATUS: clear/set pairs
	testl $0x01, %edx
	jz 1f
	andl $~DS_XBUS, %eax
1:	testl $0x02, %edx
	jz 2f
	orl $DS_XBUS, %eax
2:	testl $0x08, %edx
	jz 3f
	orl $DS_FREEZE, %eax
3:	testl $0x04, %edx
	jz 4f
	andl $~DS_FREEZE, %eax
4:	testl $0x10, %edx
	jz 5f
	andl $~DS_FLUSH, %eax
5:	testl $0x20, %edx
	jz 6f
	orl $DS_FLUSH, %eax
6:	testl $0x40, %edx		# clear the TMEM / pipe / cmd counters
	jz 7f
	andl $~DS_TMEM, %eax
7:	testl $0x80, %edx
	jz 8f
	andl $~DS_PIPE, %eax
8:	testl $0x100, %edx
	jz 10f
	andl $~DS_CMD, %eax
10:	movl %eax, dp_status
	jmp rdp_run_dp			# unfrozen: carry on

# rdp_run_dp -- fetch and run commands from CURRENT to END
rdp_run_dp:
	testl $DS_FREEZE, dp_status
	jnz 9f
	cmpl $0, dp_crashed
	jne 9f
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
1:	movl dp_cur, %eax
	cmpl dp_end, %eax
	jae 8f
	call fetch64			# edx:eax = the word (hi:lo)
	addl $8, dp_cur
	movl cmd_pos, %ecx
	movl %edx, cmd_buf(,%ecx,4)
	movl %eax, cmd_buf+4(,%ecx,4)
	testl %ecx, %ecx
	jnz 2f
	shrl $24, %edx			# first word: the command's length
	andl $0x3F, %edx
	movzbl cmd_words(%edx), %eax
	movl %eax, cmd_len
2:	addl $2, %ecx
	movl %ecx, cmd_pos
	cmpl cmd_len, %ecx
	jb 1b
	movl $0, cmd_pos
	movzbl cmd_buf+3, %eax
	andl $0x3F, %eax
	call *cmd_tab(,%eax,4)
	cmpl $0, dp_crashed
	je 1b
8:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
9:	ret

fetch64:				# eax = address -> edx:eax
	testl $DS_XBUS, dp_status
	jnz 1f
	andl $0x00FFFFF8, %eax
	cmpl $RDRAM_SIZE, %eax
	jae 2f
	movl rdram(%eax), %edx
	movl rdram+4(%eax), %eax
	ret
1:	andl $0xFF8, %eax		# DMEM, wrapping
	movl spmem(%eax), %edx
	movl spmem+4(%eax), %eax
	ret
2:	xorl %eax, %eax
	xorl %edx, %edx
	ret

	.section .rodata
cmd_words:				# command lengths in 32-bit words
	.byte 2,2,2,2,2,2,2,2, 8,12,24,28,24,28,40,44
	.fill 20, 1, 2
	.byte 4,4			# 0x24, 0x25 texture rectangles
	.fill 26, 1, 2
	.balign 4
cmd_tab:
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop
	.long c_tri, c_tri, c_tri, c_tri, c_tri, c_tri, c_tri, c_tri
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop	# 20: texrect
	.long c_nop, c_sync_full, c_nop, c_nop, c_nop, c_scissor	# 26..2D
	.long c_nop, c_other_modes					# 2E, 2F
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_fill_rect, c_fill_color	# 30..37
	.long c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_nop, c_color_image	# 38..3F
	.text

# ------------------------------------------------------------------ commands
# cmd_buf: word 0 = bits 63:32 of the first command word, word 1 = 31:0, ...

c_nop:	ret
c_sync_full:
	andl $~(DS_GCLK|DS_PIPE|DS_TMEM|DS_CMD), dp_status
	movl $MI_DP, %eax
	jmp mi_raise
c_scissor:
	movl cmd_buf, %eax
	movl %eax, %edx
	shrl $12, %edx
	andl $0xFFF, %edx
	movl %edx, clip_xh
	andl $0xFFF, %eax
	movl %eax, clip_yh
	movl cmd_buf+4, %eax
	movl %eax, %edx
	shrl $12, %edx
	andl $0xFFF, %edx
	movl %edx, clip_xl
	movl %eax, %edx
	andl $0xFFF, %edx
	movl %edx, clip_yl
	movl %eax, %edx
	shrl $25, %edx
	andl $1, %edx
	movl %edx, sc_field
	shrl $24, %eax
	andl $1, %eax
	movl %eax, sc_keepodd
	ret
c_other_modes:
	movl cmd_buf, %eax
	andl $0x00FFFFFF, %eax
	movl %eax, om_hi
	movl cmd_buf+4, %eax
	movl %eax, om_lo
	ret
c_fill_color:
	movl cmd_buf+4, %eax
	movl %eax, fill_color
	ret
c_color_image:
	movl cmd_buf, %eax
	movl %eax, %edx
	shrl $21, %edx
	andl $7, %edx
	movl %edx, fb_fmt
	movl %eax, %edx
	shrl $19, %edx
	andl $3, %edx
	movl %edx, fb_size
	andl $0x3FF, %eax
	incl %eax
	movl %eax, fb_width
	movl cmd_buf+4, %eax
	andl $0x00FFFFFF, %eax
	movl %eax, fb_addr
	ret

# cycle type: other modes bits 53:52
	.macro CYCLE reg
	movl om_hi, \reg
	shrl $20, \reg
	andl $3, \reg
	.endm

c_fill_rect:				# as an edge-walker primitive (flip set)
	movl cmd_buf, %eax
	movl %eax, %ecx
	shrl $12, %ecx
	andl $0xFFF, %ecx		# xl
	andl $0xFFF, %eax		# yl
	CYCLE %edx
	cmpl $2, %edx			# copy / fill: the whole last line
	jb 1f
	orl $3, %eax
1:	movl %eax, %edx
	orl $0x36800000, %edx
	movl %edx, ew			# ew[0] = 0x3680 << 16 | yl
	movl cmd_buf+4, %edx
	movl %edx, %esi
	shrl $12, %esi
	andl $0xFFF, %esi		# xh
	andl $0xFFF, %edx		# yh
	shll $16, %eax
	orl %edx, %eax
	movl %eax, ew+4			# ew[1] = yl << 16 | yh
	movl %ecx, %eax			# ew[2] = ew[6] = xl int << 16 | frac << 14
	shrl $2, %eax
	andl $0x3FF, %eax
	shll $16, %eax
	andl $3, %ecx
	shll $14, %ecx
	orl %ecx, %eax
	movl %eax, ew+8
	movl %eax, ew+24
	movl %esi, %eax			# ew[4] = xh
	shrl $2, %eax
	andl $0x3FF, %eax
	shll $16, %eax
	andl $3, %esi
	shll $14, %esi
	orl %esi, %eax
	movl %eax, ew+16
	movl $0, ew+12
	movl $0, ew+20
	movl $0, ew+28
	jmp edgewalk

c_tri:
	.ifdef DEBUG
	cmpl $0, dbg_trilog
	je 3f
	DMSG "rdp:tri"
	xorl %ecx, %ecx
2:	DMSG "|"
	movl cmd_buf(,%ecx,4), %edx
	DHEX %edx
	incl %ecx
	cmpl $8, %ecx
	jb 2b
	DMSG "|clip|"
	DHEX clip_xh
	DHEX clip_yh
	DHEX clip_xl
	DHEX clip_yl
	DMSG "|fb|"
	DHEX fb_addr
	DHEX fb_width
	DHEX fill_color
	DNL
3:
	.endif
	movl $0, %ecx			# the edge coefficients
1:	movl cmd_buf(,%ecx,4), %eax
	movl %eax, ew(,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	jmp edgewalk

# ------------------------------------------------------------------ edge walker

	.macro SIGNX reg, bits		# sign-extend from bits
	shll $(32-\bits), \reg
	sarl $(32-\bits), \reg
	.endm

edgewalk:
	movl ew, %eax
	shrl $23, %eax
	andl $1, %eax
	movl %eax, e_flip
	movl ew, %eax
	SIGNX %eax, 14
	movl %eax, e_yl
	movl ew+4, %eax
	sarl $16, %eax
	SIGNX %eax, 14
	movl %eax, e_ym
	movl ew+4, %eax
	SIGNX %eax, 14
	movl %eax, e_yh
	movl ew+8, %eax
	SIGNX %eax, 28
	movl %eax, e_xl
	movl ew+16, %eax
	SIGNX %eax, 28
	andl $~1, %eax
	movl %eax, e_xright		# xright = xh & ~1
	movl ew+24, %eax
	SIGNX %eax, 28
	andl $~1, %eax
	movl %eax, e_xleft		# xleft = xm & ~1
	movl ew+12, %eax
	SIGNX %eax, 30
	movl %eax, e_dxldy
	movl ew+20, %eax		# xright_inc = (dxhdy >> 2) & ~1
	SIGNX %eax, 30
	sarl $2, %eax
	andl $~1, %eax
	movl %eax, e_xrinc
	movl ew+28, %eax		# xleft_inc = (dxmdy >> 2) & ~1
	SIGNX %eax, 30
	sarl $2, %eax
	andl $~1, %eax
	movl %eax, e_xlinc

	movl e_yl, %eax			# yllimit
	testl $0x2000, %eax
	jnz 2f
	testl $0x1000, %eax
	jnz 1f
	andl $0xFFF, %eax
	cmpl clip_yl, %eax
	jl 2f
1:	movl clip_yl, %eax
	jmp 3f
2:	movl e_yl, %eax
3:	movl %eax, e_yllimit
	orl $3, %eax			# ylfar
	movl %eax, e_ylfar
	movl e_yl, %ecx
	sarl $2, %ecx
	sarl $2, %eax
	cmpl %eax, %ecx
	jle 4f
	addl $4, e_ylfar
	jmp 5f
4:	movl e_yllimit, %eax		# the next line's span is not valid
	sarl $2, %eax
	js 5f
	cmpl $1023, %eax
	jge 5f
	movb $0, span_valid+1(%eax)
5:	movl e_yh, %eax			# yhlimit
	testl $0x2000, %eax
	jnz 7f
	testl $0x1000, %eax
	jnz 6f
	cmpl clip_yh, %eax
	jge 6f
7:	movl clip_yh, %eax
6:	movl %eax, e_yhlimit
	andl $~3, %eax
	movl %eax, e_yhclose
	movl clip_xl, %eax
	shll $1, %eax
	movl %eax, e_cxl
	movl clip_xh, %eax
	shll $1, %eax
	movl %eax, e_cxh

	movl e_yh, %ebp			# k = ycur
	andl $~3, %ebp
.Lew_loop:
	cmpl e_ylfar, %ebp
	jg .Lew_done
	cmpl e_ym, %ebp			# the minor edge changes at ym
	jne 1f
	movl e_xl, %eax
	andl $~1, %eax
	movl %eax, e_xleft
	movl e_dxldy, %eax
	sarl $2, %eax
	andl $~1, %eax
	movl %eax, e_xlinc
1:	cmpl e_yhclose, %ebp
	jl .Lew_next
	movl %ebp, %edi
	sarl $2, %edi			# edi = line j
	movl %ebp, %ebx
	andl $3, %ebx			# ebx = sub-scanline
	jnz 2f
	movl $1, e_allover
	movl $1, e_allunder
	movl $1, e_allinval
	cmpl $0, e_flip
	je 3f
	movl $0, e_lx			# flip: lx = max of minor, rx = min of major
	movl $0xFFF, e_rx
	jmp 2f
3:	movl $0xFFF, e_lx		# else: lx = min of minor, rx = max of major
	movl $0, e_rx
2:	movl e_xright, %eax		# major edge
	call xclip
	movl %eax, %esi			# esi = xrsc
	leal (%ebx,%edi,4), %ecx
	andl $0x1FFF, %eax
	movw %ax, span_majx(,%ecx,2)
	movl e_xleft, %eax		# minor edge
	call xclip
	pushl %eax			# xlsc
	leal (%ebx,%edi,4), %ecx
	andl $0x1FFF, %eax
	movw %ax, span_minx(,%ecx,2)
	# invaly = k < yhlimit || k >= yllimit || cross
	xorl %edx, %edx
	cmpl e_yhlimit, %ebp
	jl 4f
	cmpl e_yllimit, %ebp
	jge 4f
	movl e_xleft, %eax		# cross: compare the 14 integer bits
	xorl $0x08000000, %eax
	andl $0x0FFFC000, %eax
	movl e_xright, %ecx
	xorl $0x08000000, %ecx
	andl $0x0FFFC000, %ecx
	cmpl $0, e_flip
	je 5f
	cmpl %ecx, %eax			# flip: left < right crosses
	jl 4f
	jmp 6f
5:	cmpl %eax, %ecx			# else: right < left crosses
	jl 4f
6:	jmp 7f
4:	movl $1, %edx
7:	leal (%ebx,%edi,4), %ecx
	movb %dl, span_inval(%ecx)
	andl %edx, e_allinval
	popl %eax			# xlsc
	testl %edx, %edx
	jnz 8f
	shrl $3, %eax
	andl $0xFFF, %eax		# minor
	shrl $3, %esi
	andl $0xFFF, %esi		# major
	cmpl $0, e_flip
	je 9f
	cmpl e_lx, %eax			# flip: lx = max, rx = min
	jle 10f
	movl %eax, e_lx
10:	cmpl e_rx, %esi
	jge 8f
	movl %esi, e_rx
	jmp 8f
9:	cmpl e_lx, %eax			# lx = min, rx = max
	jge 11f
	movl %eax, e_lx
11:	cmpl e_rx, %esi
	jle 8f
	movl %esi, e_rx
8:	cmpl $3, %ebx
	jne .Lew_next
	movl e_lx, %eax			# end of the line
	movl %eax, span_lx(,%edi,4)
	movl e_rx, %eax
	movl %eax, span_rx(,%edi,4)
	xorl %eax, %eax
	cmpl $0, e_allinval
	jne 12f
	cmpl $0, e_allover
	jne 12f
	cmpl $0, e_allunder
	jne 12f
	cmpl $0, sc_field		# scissor field: odd or even lines only
	je 13f
	movl %edi, %ecx
	andl $1, %ecx
	xorl sc_keepodd, %ecx
	jnz 12f
13:	movl $1, %eax
12:	movb %al, span_valid(%edi)
.Lew_next:
	movl e_xlinc, %eax
	addl %eax, e_xleft
	movl e_xrinc, %eax
	addl %eax, e_xright
	incl %ebp
	jmp .Lew_loop
.Lew_done:
	CYCLE %eax
	cmpl $3, %eax
	je render_fill
	ret				# (1/2-cycle and copy: not yet)

# xclip(eax = x, s15.16-ish edge position) -> eax = clipped 13-bit x
# (x in half-pixel units with a sticky bit); accumulates over / under
xclip:
	pushl %ebx
	movl %eax, %ebx
	movl %eax, %ecx			# sticky = ((x >> 1) & 0x1FFF) != 0
	shrl $1, %ecx
	andl $0x1FFF, %ecx
	setnz %cl
	movzbl %cl, %ecx
	movl %ebx, %edx			# t = ((x >> 13) & 0x1FFE) | sticky
	sarl $13, %edx
	andl $0x1FFE, %edx
	orl %ecx, %edx
	xorl %eax, %eax			# under
	testl $0x08000000, %ebx
	jnz 1f
	cmpl e_cxh, %edx
	jge 2f
	testl $0x04000000, %ebx
	jnz 2f
1:	movl $1, %eax
2:	andl %eax, e_allunder
	testl %eax, %eax
	jz 3f
	movl e_cxh, %edx
	jmp 4f
3:	movl %ebx, %edx
	sarl $13, %edx
	andl $0x3FFE, %edx
	orl %ecx, %edx
4:	xorl %eax, %eax			# over
	testl $0x2000, %edx
	jnz 5f
	movl %edx, %ecx
	andl $0x1FFF, %ecx
	cmpl e_cxl, %ecx
	jl 6f
5:	movl $1, %eax
	movl e_cxl, %edx
6:	andl %eax, e_allover
	movl %edx, %eax
	popl %ebx
	ret

# ------------------------------------------------------------------ fill mode

render_fill:
	cmpl $0, fb_size
	je 9f				# 4-bit: the RDP hangs
	movl om_lo, %eax		# image read or z compare: hangs
	testl $0x50, %eax
	jnz 8f
	movl e_yhlimit, %ebp		# lines yhlimit >> 2 .. yllimit >> 2
	sarl $2, %ebp
1:	movl e_yllimit, %eax
	sarl $2, %eax
	cmpl %eax, %ebp
	jg 7f
	cmpl $0, %ebp
	jl 6f
	cmpl $NSPAN, %ebp
	jae 6f
	cmpb $0, span_valid(%ebp)
	je 6f
	movl span_rx(,%ebp,4), %esi	# x = xendsc
	movl span_lx(,%ebp,4), %ecx
	movl %ecx, %ebx			# length
	subl %esi, %ebx
	cmpl $0, e_flip
	jne 2f
	negl %ebx
2:	testl %ebx, %ebx
	js 6f
	movl fb_width, %edi		# curpixel = width * line + x
	imull %ebp, %edi
	addl %esi, %edi
3:	call fill_px
	cmpl $0, e_flip
	je 4f
	incl %edi
	jmp 5f
4:	decl %edi
5:	decl %ebx
	jns 3b
	movl om_lo, %eax		# z update without z source: hangs after
	andl $0x24, %eax
	cmpl $0x20, %eax
	je 8f
6:	incl %ebp
	jmp 1b
7:	ret
8:	movl $1, dp_crashed
9:	movl $1, dp_crashed
	ret

fill_px:				# edi = pixel index
	movl fb_size, %eax
	cmpl $3, %eax
	je 3f
	cmpl $2, %eax
	je 2f
	movl fb_addr, %eax		# 8-bit: byte of the fill colour by lane
	addl %edi, %eax
	andl $0x00FFFFFF, %eax
	cmpl $RDRAM_SIZE, %eax
	jae 9f
	movl %eax, %ecx
	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx
	movl fill_color, %edx
	shrl %cl, %edx
	pushl %eax
	movl %edx, %ecx			# (ninth bit from the fill halfword)
	andl $0xFF, %ecx
	imull $0x01010101, %ecx
	movl %ecx, %edx
	movl (%esp), %eax
	xorl $3, %eax
	andl $3, %eax
	shll $3, %eax
	movl %eax, %ecx
	movl $0xFF, %eax
	shll %cl, %eax
	movl %eax, %ecx
	movl (%esp), %eax
	xorl $3, %eax
	call hb_write
	popl %eax
	xorl $3, %eax
	movb %dl, rdram(%eax)
	ret
2:	movl fb_addr, %eax		# 16-bit: the half by pixel parity
	shrl $1, %eax
	addl %edi, %eax
	movl fill_color, %edx
	testl $1, %eax
	jnz 4f
	shrl $16, %edx
4:	shll $1, %eax
	andl $0x00FFFFFE, %eax
	cmpl $RDRAM_SIZE, %eax
	jae 9f
	pushl %eax
	movl %edx, %ecx			# (both ninth bits from bit 0)
	andl $0xFFFF, %edx
	movl %edx, %ecx
	shll $16, %ecx
	orl %ecx, %edx
	movl $0xFFFF0000, %ecx
	testl $2, %eax
	jz 5f
	movl $0x0000FFFF, %ecx
5:	call hb_write
	popl %eax
	xorl $2, %eax
	movw %dx, rdram(%eax)
	ret
3:	movl fb_addr, %eax		# 32-bit
	shrl $2, %eax
	addl %edi, %eax
	shll $2, %eax
	andl $0x00FFFFFC, %eax
	cmpl $RDRAM_SIZE, %eax
	jae 9f
	movl fill_color, %edx
	movl %edx, rdram(%eax)
	movl $-1, %ecx
	call hb_write
9:	ret

pif_written:
	ret
	.ifdef DEBUG
	.data
	.globl dbg_trilog
dbg_trilog:	.long 1			# log triangle commands (debug builds)
	.text
	.endif
