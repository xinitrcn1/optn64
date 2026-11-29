# optn64 core: audio microcode HLE ("naudio" ABI) and AI output.
#
# Paper Mario's audio ucode is the naudio variant of Nintendo's audio ABI
# (identified by ucode_data+0x10 = 0x127c).  Command semantics follow the
# mupen64plus-rsp-hle implementation (alist_naudio.c, alist.c, audio.c,
# https://github.com/mupen64plus/mupen64plus-rsp-hle, GPL-2.0); the code
# here is an independent implementation in i686 integer assembly.
#
# The work buffer is word-native like all guest memory: guest byte b of it
# is at au_buf + (b ^ 3), guest sample i (16-bit) at au_buf + ((2i) ^ 2).
# State saved to RDRAM by ENVMIXER/RESAMPLE is private to this HLE; ADPCM
# state and loop predictors are guest data and read in guest order.

	.include "defs.inc"

	.set MAIN,	0x4F0
	.set MAIN2,	0x660
	.set DRY_L,	0x9D0
	.set DRY_R,	0xB40
	.set WET_L,	0xCB0
	.set WET_R,	0xE20
	.set COUNT,	0x170
	.set RDMASK,	0x007FFFFF
	.set VI_CLOCK_PAL, 49656530
	.set VI_CLOCK_NTSC, 48681812

	.bss
	.balign 16
au_buf:		.space 0x1000
au_table:	.space 256*2		# ADPCM codebook, host s16, guest order
au_vol:		.space 8		# s32 each (s16 values)
au_target:	.space 8
au_rate:	.space 8
au_dry:		.space 4
au_wet:		.space 4
au_loop:	.space 4
au_frame:	.space 32		# ADPCM last frame (16 x s16)
au_dec:		.space 32		# decoded residuals (16 x s16)
au_w0:		.space 4
au_w1:		.space 4
au_warned:	.space 4
au_abi:		.space 4		# command table of the running task
nd_in:		.space 4		# nead SETBUFF: in, out, count
nd_out:		.space 4
nd_count:	.space 4
nd_env:		.space 3*4		# envelope values / steps (u16)
nd_step:	.space 3*4
nd_warn:	.space 4
au_tmp:		.space 4

	.text

# helpers ---------------------------------------------------------

# SPTR reg: reg = sample index -> host address
	.macro SPTR r
	addl \r, \r
	xorl $2, \r
	andl $0xFFE, \r
	addl $au_buf, \r
	.endm

# CLAMP16 -- clamp eax to s16 (the rare cases out of line)
	.macro CLAMP16
	cmpl $32767, %eax
	jg .Lc16hi\@
	cmpl $-32768, %eax
	jl .Lc16lo\@
.Lc16b\@:
	.pushsection .text, 1
.Lc16hi\@:
	movl $32767, %eax
	jmp .Lc16b\@
.Lc16lo\@:
	movl $-32768, %eax
	jmp .Lc16b\@
	.popsection
	.endm

# rd16g(eax=guest addr) -> eax s16 ; wr16g(eax=addr, edx=value)
rd16g:
	xorl $2, %eax
	andl $RDMASK, %eax
	movswl rdram(%eax), %eax
	ret
wr16g:
	xorl $2, %eax
	andl $RDMASK, %eax
	movw %dx, rdram(%eax)
	ret

# ------------------------------------------------------------------ task

	.data
	.globl au_mute
au_mute:	.long 0			# audio tasks not run (DOS: no card to
	.text				# hear them; the game never reads them)
	.globl audio_task
audio_task:
	cmpl $0, au_mute
	jne .Lau_ret
	movl spmem+0xFD8, %eax		# ucode_data + 0x10 identifies the ABI
	andl $RDMASK & ~3, %eax
	movl $au_tab, au_abi
	cmpl $0x0000127C, rdram+0x10(%eax)	# naudio
	je 0f
	movl $nead_tab, au_abi		# nead (ABI 2): Zelda OoT / MM
	cmpl $1, rdram(%eax)
	jne 2f
	cmpl $0x1F681230, rdram+0x10(%eax)
	je 0f
	cmpl $0x1F801250, rdram+0x10(%eax)
	je 0f
2:
	.ifdef DEBUG
	cmpl $0, au_warned
	jne 1f
	movl $1, au_warned
	DMSG "audio: unsupported audio ucode, ucode_data+0 "
	DHEX rdram(%eax)
	DMSG " +10 "
	DHEX rdram+0x10(%eax)
	DMSG " +28 "
	DHEX rdram+0x28(%eax)
	DMSG " +30 "
	DHEX rdram+0x30(%eax)
	DNL
1:
	.endif
	ret
0:	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl spmem+0xFF0, %esi		# data_ptr
	andl $RDMASK & ~7, %esi
	movl spmem+0xFF4, %ebp		# size
	shrl $3, %ebp
	jz 9f
1:	movl rdram(%esi), %eax
	movl rdram+4(%esi), %edx
	movl %eax, au_w0
	movl %edx, au_w1
	movl %eax, %ecx
	shrl $24, %ecx
	andl $0x7F, %ecx
	cmpl $au_tab, au_abi
	jne 3f
	andl $15, %ecx			# naudio: 16 commands
	jmp 4f
3:	cmpl $0x18, %ecx		# nead: 24 commands
	jae 5f
4:	pushl %esi
	pushl %ebp
	movl au_abi, %eax
	call *(%eax,%ecx,4)
	popl %ebp
	popl %esi
5:	addl $8, %esi
	decl %ebp
	jnz 1b
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
.Lau_ret:
	ret

	.section .rodata
	.balign 4
au_tab:	.long a_nop, a_adpcm, a_clear, a_envmix, a_load, a_resample, a_save, a_nop
	.long a_nop, a_setvol, a_move, a_loadadpcm, a_mixer, a_interleave, a_02b0, a_setloop
	.text

a_nop:
	ret

a_02b0:					# rate[1] low half = w1
	movl au_rate+4, %eax
	andl $0xFFFF0000, %eax
	movzwl au_w1, %ecx
	orl %ecx, %eax
	movl %eax, au_rate+4
	ret

a_setloop:
	movl au_w1, %eax
	andl $0xFFFFFF, %eax
	movl %eax, au_loop
	ret

a_setvol:
	movl au_w0, %eax
	movswl %ax, %edx		# s16 of w0
	shrl $16, %eax
	testl $4, %eax			# A_VOL
	jz 2f
	testl $2, %eax			# A_LEFT
	jz 1f
	movl %edx, au_vol
	movl au_w1, %ecx
	sarl $16, %ecx
	movl %ecx, au_dry
	movswl au_w1, %ecx
	movl %ecx, au_wet
	ret
1:	movl %edx, au_target+4		# right
	movl au_w1, %ecx
	movl %ecx, au_rate+4
	ret
2:	movl %edx, au_target		# A_RATE
	movl au_w1, %ecx
	movl %ecx, au_rate
	ret

# CLEARBUFF: dmem = (u16)w0 + MAIN, count = w1 & 0xfff (bytes)
a_clear:
	movzwl au_w0, %edx
	addl $MAIN, %edx
	movl au_w1, %ecx
	andl $0xFFF, %ecx
	jz 2f
	movl %edx, %eax			# whole words: a word at a time (the
	orl %ecx, %eax			# bytes of a word stay in it)
	testl $3, %eax
	jz 3f
1:	movl %edx, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb $0, au_buf(%eax)
	incl %edx
	decl %ecx
	jnz 1b
2:	ret
3:	shrl $2, %ecx
4:	andl $0xFFC, %edx
	movl $0, au_buf(%edx)
	addl $4, %edx
	decl %ecx
	jnz 4b
	ret

# DMEMMOVE: in = (u16)w0 + MAIN, out = (w1>>16) + MAIN, count = (u16)w1 rounded to 4
a_move:
	movzwl au_w0, %esi
	addl $MAIN, %esi
	movl au_w1, %edi
	shrl $16, %edi
	addl $MAIN, %edi
	movzwl au_w1, %ecx
	addl $3, %ecx
	andl $~3, %ecx
	jz 2f
	movl %esi, %eax			# both word-aligned: words (forward, as
	orl %edi, %eax			# the bytes go)
	testl $3, %eax
	jz 3f
1:	movl %esi, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb au_buf(%eax), %dl
	movl %edi, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb %dl, au_buf(%eax)
	incl %esi
	incl %edi
	decl %ecx
	jnz 1b
2:	ret
3:	shrl $2, %ecx
4:	andl $0xFFC, %esi
	andl $0xFFC, %edi
	movl au_buf(%esi), %eax
	movl %eax, au_buf(%edi)
	addl $4, %esi
	addl $4, %edi
	decl %ecx
	jnz 4b
	ret

# LOADBUFF / SAVEBUFF: count = (w0>>12)&0xfff, dmem = (w0&0xfff)+MAIN, addr = w1
# Both sides word-native and 4-aligned: copy dwords.
	.macro BUFARGS
	movl au_w0, %ecx
	shrl $12, %ecx
	andl $0xFFF, %ecx
	addl $7, %ecx
	andl $~7, %ecx
	shrl $2, %ecx			# dwords
	movl au_w0, %edx
	andl $0xFFF, %edx
	addl $MAIN, %edx
	andl $~3, %edx
	movl au_w1, %ebx
	andl $RDMASK & ~7, %ebx
	.endm
a_load:
	BUFARGS
	jecxz 2f
1:	movl rdram(%ebx), %eax
	andl $0xFFC, %edx
	movl %eax, au_buf(%edx)
	addl $4, %ebx
	addl $4, %edx
	decl %ecx
	jnz 1b
2:	ret
a_save:
	BUFARGS
	jecxz 2f
	pushl %ebx
	pushl %ecx
1:	andl $0xFFC, %edx
	movl au_buf(%edx), %eax
	movl %eax, rdram(%ebx)
	addl $4, %ebx
	addl $4, %edx
	decl %ecx
	jnz 1b
	popl %ecx			# a SAVEBUFF may land on code
	popl %eax
	shll $2, %ecx
	call code_range_written
2:	ret

# LOADADPCM: (u16)w0 bytes of codebook from w1
a_loadadpcm:
	movl $0, ad_pok			# the books' product tables again
	movzwl au_w0, %ecx
	shrl $1, %ecx
	cmpl $256, %ecx
	jbe 1f
	movl $256, %ecx
1:	movl au_w1, %ebx
	andl $0xFFFFFF, %ebx
	xorl %esi, %esi
	jecxz 3f
2:	leal (%ebx,%esi,2), %eax
	call rd16g
	movw %ax, au_table(,%esi,2)
	incl %esi
	cmpl %ecx, %esi
	jb 2b
3:	ret

# MIXER: gain = (s16)w0, in = (w1>>16)+MAIN, out = (u16)w1 + MAIN, COUNT bytes
a_mixer:
	movswl au_w0, %ebp
	testl %ebp, %ebp		# gain 0: adds nothing
	jz 9f
	movl au_w1, %esi
	shrl $16, %esi
	addl $MAIN, %esi
	shrl $1, %esi			# sample indices
	movzwl au_w1, %edi
	addl $MAIN, %edi
	shrl $1, %edi
	movl $COUNT/2, %ecx
1:	movl %esi, %eax
	SPTR %eax
	movswl (%eax), %eax
	testl %eax, %eax		# a zero sample adds nothing
	jz 2f
	imull %ebp, %eax
	sarl $15, %eax
	movl %edi, %edx
	SPTR %edx
	movswl (%edx), %ebx
	addl %ebx, %eax
	CLAMP16
	movw %ax, (%edx)
2:	incl %esi
	incl %edi
	decl %ecx
	jnz 1b
9:	ret

# INTERLEAVE: MAIN <- L0 R0 L1 R1 ... from DRY_L / DRY_R, COUNT bytes each
a_interleave:
	xorl %ecx, %ecx
1:	leal DRY_L/2(%ecx), %eax
	SPTR %eax
	movw (%eax), %bx
	leal DRY_R/2(%ecx), %eax
	SPTR %eax
	movw (%eax), %dx
	leal MAIN/2(%ecx,%ecx), %eax
	SPTR %eax
	movw %bx, (%eax)
	leal MAIN/2+1(%ecx,%ecx), %eax
	SPTR %eax
	movw %dx, (%eax)
	incl %ecx
	cmpl $COUNT/2, %ecx
	jb 1b
	ret

# ------------------------------------------------------------------ resample

	.section .rodata
	.balign 2
resample_lut:
	.short 0x0c39,0x66ad,0x0d46,0xffdf, 0x0b39,0x6696,0x0e5f,0xffd8
	.short 0x0a44,0x6669,0x0f83,0xffd0, 0x095a,0x6626,0x10b4,0xffc8
	.short 0x087d,0x65cd,0x11f0,0xffbf, 0x07ab,0x655e,0x1338,0xffb6
	.short 0x06e4,0x64d9,0x148c,0xffac, 0x0628,0x643f,0x15eb,0xffa1
	.short 0x0577,0x638f,0x1756,0xff96, 0x04d1,0x62cb,0x18cb,0xff8a
	.short 0x0435,0x61f3,0x1a4c,0xff7e, 0x03a4,0x6106,0x1bd7,0xff71
	.short 0x031c,0x6007,0x1d6c,0xff64, 0x029f,0x5ef5,0x1f0b,0xff56
	.short 0x022a,0x5dd0,0x20b3,0xff48, 0x01be,0x5c9a,0x2264,0xff3a
	.short 0x015b,0x5b53,0x241e,0xff2c, 0x0101,0x59fc,0x25e0,0xff1e
	.short 0x00ae,0x5896,0x27a9,0xff10, 0x0063,0x5720,0x297a,0xff02
	.short 0x001f,0x559d,0x2b50,0xfef4, 0xffe2,0x540d,0x2d2c,0xfee8
	.short 0xffac,0x5270,0x2f0d,0xfedb, 0xff7c,0x50c7,0x30f3,0xfed0
	.short 0xff53,0x4f14,0x32dc,0xfec6, 0xff2e,0x4d57,0x34c8,0xfebd
	.short 0xff0f,0x4b91,0x36b6,0xfeb6, 0xfef5,0x49c2,0x38a5,0xfeb0
	.short 0xfedf,0x47ed,0x3a95,0xfeac, 0xfece,0x4611,0x3c85,0xfeab
	.short 0xfec0,0x4430,0x3e74,0xfeac, 0xfeb6,0x424a,0x4060,0xfeaf
	.short 0xfeaf,0x4060,0x424a,0xfeb6, 0xfeac,0x3e74,0x4430,0xfec0
	.short 0xfeab,0x3c85,0x4611,0xfece, 0xfeac,0x3a95,0x47ed,0xfedf
	.short 0xfeb0,0x38a5,0x49c2,0xfef5, 0xfeb6,0x36b6,0x4b91,0xff0f
	.short 0xfebd,0x34c8,0x4d57,0xff2e, 0xfec6,0x32dc,0x4f14,0xff53
	.short 0xfed0,0x30f3,0x50c7,0xff7c, 0xfedb,0x2f0d,0x5270,0xffac
	.short 0xfee8,0x2d2c,0x540d,0xffe2, 0xfef4,0x2b50,0x559d,0x001f
	.short 0xff02,0x297a,0x5720,0x0063, 0xff10,0x27a9,0x5896,0x00ae
	.short 0xff1e,0x25e0,0x59fc,0x0101, 0xff2c,0x241e,0x5b53,0x015b
	.short 0xff3a,0x2264,0x5c9a,0x01be, 0xff48,0x20b3,0x5dd0,0x022a
	.short 0xff56,0x1f0b,0x5ef5,0x029f, 0xff64,0x1d6c,0x6007,0x031c
	.short 0xff71,0x1bd7,0x6106,0x03a4, 0xff7e,0x1a4c,0x61f3,0x0435
	.short 0xff8a,0x18cb,0x62cb,0x04d1, 0xff96,0x1756,0x638f,0x0577
	.short 0xffa1,0x15eb,0x643f,0x0628, 0xffac,0x148c,0x64d9,0x06e4
	.short 0xffb6,0x1338,0x655e,0x07ab, 0xffbf,0x11f0,0x65cd,0x087d
	.short 0xffc8,0x10b4,0x6626,0x095a, 0xffd0,0x0f83,0x6669,0x0a44
	.short 0xffd8,0x0e5f,0x6696,0x0b39, 0xffdf,0x0d46,0x66ad,0x0c39
	.text

# RESAMPLE: state = w0, flags = w1>>30, pitch = (u16)(w1>>14) << 1,
# in = ((w1>>2)&0xfff)+MAIN, out = MAIN2 if (w1&3) else MAIN; COUNT bytes out.
# State (private): 4 history samples + pitch accumulator, 5 guest halfwords.
	.bss
rs_acc:	.space 4
rs_pitch: .space 4
rs_state: .space 4
rs_init: .space 4
rs_d:	.space 12			# the words holding this output's taps
	.text
a_resample:
	movl au_w0, %eax
	andl $0xFFFFFF, %eax
	movl %eax, rs_state
	movl au_w1, %eax
	shrl $14, %eax
	andl $0xFFFF, %eax
	addl %eax, %eax
	movl %eax, rs_pitch
	movl au_w1, %esi		# ipos = in/2 - 4
	shrl $2, %esi
	andl $0xFFF, %esi
	addl $MAIN, %esi
	shrl $1, %esi
	subl $4, %esi
	movl $MAIN/2, %edi		# opos
	testl $3, au_w1
	jz 1f
	movl $MAIN2/2, %edi
1:	movl $COUNT/2, %ebp
	movl au_w1, %eax		# A_INIT
	shrl $30, %eax
	andl $1, %eax
	movl %eax, rs_init

# RSTAP off, k -- tap k from the s16 at rs_d + off (a zero sample adds
# nothing)
	.macro RSTAP off, k
	movswl rs_d+\off, %eax
	testl %eax, %eax
	jz .Lrz\@
	movswl \k*2(%ebx), %ecx
	imull %ecx, %eax
	addl %eax, %edx
.Lrz\@:
	.endm
	.macro RSTAPS o0, o1, o2, o3
	RSTAP \o0, 0
	RSTAP \o1, 1
	RSTAP \o2, 2
	RSTAP \o3, 3
	.endm

# resample_run(esi = first input sample index - 4, edi = output sample index,
# ebp = output samples, rs_init, rs_state, rs_pitch)
resample_run:
	cmpl $0, rs_init
	je 2f
	xorl %ecx, %ecx			# zero history
	movl $0, rs_acc
3:	leal (%esi,%ecx), %eax
	SPTR %eax
	movw $0, (%eax)
	incl %ecx
	cmpl $4, %ecx
	jb 3b
	jmp 4f
2:	xorl %ecx, %ecx			# load history from the state
5:	movl rs_state, %eax
	leal (%eax,%ecx,2), %eax
	call rd16g
	leal (%esi,%ecx), %edx
	SPTR %edx
	movw %ax, (%edx)
	incl %ecx
	cmpl $4, %ecx
	jb 5b
	movl rs_state, %eax
	addl $8, %eax
	call rd16g
	movzwl %ax, %eax
	movl %eax, rs_acc
4:
6:	movl rs_acc, %ebx		# lut = resample_lut + ((acc & 0xfc00) >> 8) halfwords
	andl $0xFC00, %ebx
	shrl $8, %ebx
	leal resample_lut(%ebx,%ebx), %ebx
	leal (%esi,%esi), %ecx		# the 3 words holding the taps (guest
	andl $0xFFC, %ecx		# sample 2k in a word's high half)
	movl au_buf(%ecx), %eax
	movl %eax, rs_d
	addl $4, %ecx
	andl $0xFFC, %ecx
	movl au_buf(%ecx), %eax
	movl %eax, rs_d+4
	addl $4, %ecx
	andl $0xFFC, %ecx
	movl au_buf(%ecx), %eax
	movl %eax, rs_d+8
	xorl %edx, %edx			# accumulate 4 taps in edx
	testl $1, %esi
	jnz 7f
	RSTAPS 2, 0, 6, 4
	jmp 9f
7:	RSTAPS 0, 6, 4, 10
9:	movl %edx, %eax
	sarl $15, %eax
	CLAMP16
	movl %edi, %edx
	SPTR %edx
	movw %ax, (%edx)
	incl %edi
	movl rs_acc, %eax
	addl rs_pitch, %eax
	movl %eax, %edx
	shrl $16, %edx
	addl %edx, %esi
	andl $0xFFFF, %eax
	movl %eax, rs_acc
	decl %ebp
	jnz 6b
	xorl %ecx, %ecx			# save history and accumulator
8:	leal (%esi,%ecx), %eax
	SPTR %eax
	movswl (%eax), %edx
	movl rs_state, %eax
	leal (%eax,%ecx,2), %eax
	call wr16g
	incl %ecx
	cmpl $4, %ecx
	jb 8b
	movl rs_state, %eax
	addl $8, %eax
	movl rs_acc, %edx
	jmp wr16g

# ------------------------------------------------------------------ ADPCM

# ADPCM: state = w0, flags = w1>>28, count = ((w1>>16)&0xfff + 31) & ~31,
# in = ((w1>>12)&0xf)+MAIN, out = (w1&0xfff)+MAIN.  4-bit samples only.
	.bss
ad_state: .space 4
ad_count: .space 4
ad_flags: .space 4
ad_in:	.space 4
ad_out:	.space 4
	.text
a_adpcm:
	movl au_w0, %eax
	andl $0xFFFFFF, %eax
	movl %eax, ad_state
	movl au_w1, %eax
	shrl $16, %eax
	andl $0xFFF, %eax
	addl $31, %eax
	andl $~31, %eax
	movl %eax, ad_count
	movl au_w1, %eax
	shrl $12, %eax
	andl $0xF, %eax
	addl $MAIN, %eax
	movl %eax, ad_in		# byte offset
	movl au_w1, %eax
	andl $0xFFF, %eax
	addl $MAIN, %eax
	shrl $1, %eax
	movl %eax, ad_out		# sample index
	movl au_w1, %ebx
	shrl $28, %ebx			# flags (no 2-bit samples in naudio)
	andl $3, %ebx

# adpcm_run(ebx = flags: 1 init, 2 loop, 4 two-bit samples; ad_state,
# ad_count, ad_in (byte offset), ad_out (sample index))
adpcm_run:
	movl %ebx, ad_flags
	testl $1, %ebx			# A_INIT: silence
	jz 1f
	movl $au_frame, %edi
	xorl %eax, %eax
	movl $8, %ecx
	rep stosl
	jmp 3f
1:	movl ad_state, %esi		# A_LOOP: predictor from the loop point
	testl $2, %ebx
	jz 2f
	movl au_loop, %esi
2:	xorl %ecx, %ecx
4:	leal (%esi,%ecx,2), %eax
	call rd16g
	movw %ax, au_frame(,%ecx,2)
	incl %ecx
	cmpl $16, %ecx
	jb 4b
3:	call ad_emit			# the previous frame comes out first
.Lframe:
	cmpl $0, ad_count
	jle .Lad_done
	movl ad_in, %eax		# header: scale << 4 | book
	xorl $3, %eax
	andl $0xFFF, %eax
	movzbl au_buf(%eax), %ebx
	incl ad_in
	movl %ebx, %ecx
	shrl $4, %ecx			# scale
	movl $12, %ebp
	testl $4, ad_flags
	jz 7f
	movl $14, %ebp			# 2-bit samples
7:	subl %ecx, %ebp			# rshift = 12|14 - scale (>= 0)
	jns 5f
	xorl %ebp, %ebp
5:	andl $15, %ebx
	movl $12, %eax			# residual = nibble << k, k = 12|14 - rshift
	testl $4, ad_flags
	jz 9f
	movl $14, %eax
9:	subl %ebp, %eax
	movl %eax, ad_k
	call ad_book			# the book's products b2[m] * n
	shll $5, %ebx			# 16 s16 per book entry
	addl $au_table, %ebx		# ebx = codebook entry
	xorl %edi, %edi
	testl $4, ad_flags
	jnz .Ltwobit
	# 8 bytes -> 16 nibble samples in au_dec
6:	movl ad_in, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movzbl au_buf(%eax), %edx
	incl ad_in
	movl %edx, %eax			# high nibble: (b & 0xf0) << 8, s16 >> rshift
	andl $0xF0, %eax
	shll $8, %eax
	movswl %ax, %eax
	movl %eax, ad_nib(,%edi,4)	# (nibble << 12: >> 12 below)
	movl %ebp, %ecx
	sarl %cl, %eax
	movw %ax, au_dec(,%edi,2)
	movl %edx, %eax			# low nibble: (b & 0x0f) << 12
	andl $0x0F, %eax
	shll $12, %eax
	movswl %ax, %eax
	movl %eax, ad_nib+4(,%edi,4)
	sarl %cl, %eax
	movw %ax, au_dec+2(,%edi,2)
	addl $2, %edi
	cmpl $16, %edi
	jb 6b
	jmp .Lresid
.Ltwobit:				# 4 bytes -> 16 two-bit samples
8:	movl ad_in, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movzbl au_buf(%eax), %edx
	incl ad_in
	movl %ebp, %ecx
	.irp sh, 8, 10, 12, 14
	movl %edx, %eax			# (b & mask) << sh, s16 >> rshift
	.if \sh == 8
	andl $0xC0, %eax
	.elseif \sh == 10
	andl $0x30, %eax
	.elseif \sh == 12
	andl $0x0C, %eax
	.else
	andl $0x03, %eax
	.endif
	shll $\sh, %eax
	movswl %ax, %eax
	movl %eax, ad_nib(,%edi,4)	# (value << 14: >> 14 below)
	sarl %cl, %eax
	movw %ax, au_dec(,%edi,2)
	incl %edi
	.endr
	cmpl $16, %edi
	jb 8b
.Lresid:
	movl $12, %ecx			# nibbles -> n (signed)
	testl $4, ad_flags
	jz 1f
	movl $14, %ecx
1:	xorl %edi, %edi
2:	sarl %cl, ad_nib(,%edi,4)
	incl %edi
	cmpl $16, %edi
	jb 2b
	movl $ad_nib, ad_np
	# residuals: first half predicted from frame[14], frame[15]
	movl $au_frame, %edi		# dst
	movl $au_dec, %esi		# src
	movswl au_frame+28, %eax	# l1
	movswl au_frame+30, %edx	# l2
	call ad_half
	movl $ad_nib+32, ad_np
	movl $au_frame+16, %edi
	movl $au_dec+16, %esi
	movswl au_frame+12, %eax	# new frame[6], frame[7]
	movswl au_frame+14, %edx
	call ad_half
	call ad_emit
	subl $32, ad_count
	jmp .Lframe
.Lad_done:
	xorl %ecx, %ecx			# frame -> state
7:	movswl au_frame(,%ecx,2), %edx
	movl ad_state, %eax
	leal (%eax,%ecx,2), %eax
	call wr16g
	incl %ecx
	cmpl $16, %ecx
	jb 7b
	ret

# ad_book(ebx = book index) -- ad_ptb = &ad_pt[book], built on first use
# after a LOADADPCM: book2[m] * n for n = -8 .. 7 by additions (keeps ebx,
# ebp)
ad_book:
	movl %ebx, %eax
	shll $9, %eax			# 8 * 16 * 4
	addl $ad_pt, %eax
	movl %eax, ad_ptb
	btsl %ebx, ad_pok
	jc 9f
	pushl %esi
	pushl %edi
	movl %eax, %edi
	movl %ebx, %esi
	shll $5, %esi
	addl $au_table+16, %esi		# book2
	xorl %ecx, %ecx			# m
1:	movswl (%esi,%ecx,2), %edx	# b
	movl %edx, %eax			# -8b, then + b each
	shll $3, %eax
	negl %eax
	pushl %ecx
	movl $16, %ecx
2:	movl %eax, (%edi)
	addl $4, %edi
	addl %edx, %eax
	decl %ecx
	jnz 2b
	popl %ecx
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	popl %edi
	popl %esi
9:	ret

# ad_emit -- 16 samples of au_frame to the output
ad_emit:
	testl $1, ad_out		# even: sample pairs are words (the first
	jz 3f				# in the high half)
	xorl %ecx, %ecx
1:	movl ad_out, %eax
	addl %ecx, %eax
	SPTR %eax
	movw au_frame(,%ecx,2), %dx
	movw %dx, (%eax)
	incl %ecx
	cmpl $16, %ecx
	jb 1b
	addl $16, ad_out
	ret
3:	movl ad_out, %edx
	addl %edx, %edx
	xorl %ecx, %ecx
4:	andl $0xFFC, %edx
	movl au_frame(,%ecx,4), %eax
	roll $16, %eax
	movl %eax, au_buf(%edx)
	addl $4, %edx
	incl %ecx
	cmpl $8, %ecx
	jb 4b
	addl $16, ad_out
	ret

# ad_half(edi=dst 8 s16, esi=src 8 s16, eax=l1, edx=l2, ebx=codebook entry)
# dst[i] = clamp((src[i] << 11 + book1[i]*l1 + book2[i]*l2
#                 + sum_{j<i} book2[i-1-j]*src[j]) >> 11)
	.bss
ah_l1:	.space 4
ah_l2:	.space 4
ah_n:	.space 4
ah_acc:	.space 8*4
ah_sum:	.space 8*4
ad_nib:	.space 16*4			# residual nibbles n (signed)
ad_np:	.space 4			# this half's
ad_k:	.space 4			# residual = n << k
ad_ptb:	.space 4			# &ad_pt[book]
ad_pok:	.space 4			# bit per book: ad_pt built
	.balign 4
ad_pt:	.space 16*8*16*4		# [book][m][n + 8] = book2[m] * n
	.text
ad_half:
	pushl %ebp
	movl %eax, ah_l1
	movl %edx, ah_l2
	xorl %ecx, %ecx			# acc[i] = src[i] << 11 + book1[i]*l1
1:	movswl (%esi,%ecx,2), %ebp	#   + book2[i]*l2 (l = 0: nothing)
	shll $11, %ebp
	cmpl $0, ah_l1
	je 2f
	movswl (%ebx,%ecx,2), %eax
	imull ah_l1, %eax
	addl %eax, %ebp
2:	cmpl $0, ah_l2
	je 2f
	movswl 16(%ebx,%ecx,2), %eax
	imull ah_l2, %eax
	addl %eax, %ebp
2:	movl %ebp, ah_acc(,%ecx,4)
	incl %ecx
	cmpl $8, %ecx
	jb 1b
	# + book2[i-1-j]*src[j] for j < i, src[j] = n[j] << k: the sum of
	# the book's products book2[m]*n (ad_pt) shifted once (the same 32-bit
	# value); by columns, a zero n[j] adds nothing
	xorl %eax, %eax
	movl %eax, ah_sum
	movl %eax, ah_sum+4
	movl %eax, ah_sum+8
	movl %eax, ah_sum+12
	movl %eax, ah_sum+16
	movl %eax, ah_sum+20
	movl %eax, ah_sum+24
	movl %eax, ah_sum+28
	pushl %esi
	movl ad_np, %esi
	xorl %ecx, %ecx			# j
2:	movl (%esi,%ecx,4), %ebp	# n[j]
	testl %ebp, %ebp
	jz 4f
	leal 32(,%ebp,4), %ebp		# &ad_pt[book][0][n + 8]
	addl ad_ptb, %ebp
	leal 1(%ecx), %edx		# i = j+1 .. 7: m = i-1-j = 0 ..
3:	movl (%ebp), %eax
	addl %eax, ah_sum(,%edx,4)
	addl $64, %ebp
	incl %edx
	cmpl $8, %edx
	jb 3b
4:	incl %ecx
	cmpl $7, %ecx
	jb 2b
	popl %esi
	movb ad_k, %cl
	xorl %edx, %edx
6:	movl ah_sum(,%edx,4), %eax
	shll %cl, %eax
	addl %eax, ah_acc(,%edx,4)
	incl %edx
	cmpl $8, %edx
	jb 6b
	xorl %ecx, %ecx
5:	movl ah_acc(,%ecx,4), %eax
	sarl $11, %eax
	CLAMP16
	movw %ax, (%edi,%ecx,2)
	incl %ecx
	cmpl $8, %ecx
	jb 5b
	popl %ebp
	ret

# ------------------------------------------------------------------ envelope mixer

# ENVMIXER: vol[1] = (s16)w0, flags = w0>>16, state = w1.  For every sample
# of MAIN the two ramps (left/right volume) step and the sample is mixed
# into dry L/R and wet L/R with gains (vol * dry|wet + 0x4000) >> 15.
# State (private, 6 dwords at w1): wet, dry, value0, value1, step0, step1,
# target0, target1.
	.bss
em_state: .space 4
em_val:	.space 8
em_step: .space 8
em_tgt:	.space 8
em_dry:	.space 4
em_wet:	.space 4
em_gain: .space 16
em_gl:	.space 4			# volumes em_gain is for (none: 0x10000)
em_gr:	.space 4
	.text
# EMIX base, gain -- buf[base + k] = clamp(buf + (src * gain) >> 15)
# (esi = src, ebp = k)
	.macro EMIX base, gain
	leal \base(%ebp), %edx
	SPTR %edx
	movl %esi, %eax
	imull \gain, %eax
	sarl $15, %eax
	movswl (%edx), %ecx
	addl %ecx, %eax
	CLAMP16
	movw %ax, (%edx)
	.endm

.macro EMGAINS
	movswl em_val+2, %ebx		# l_vol = value0 >> 16
	movswl em_val+6, %edi		# r_vol
	cmpl em_gl, %ebx		# the same volumes as the last gains
	jne .Lemg0\@
	cmpl em_gr, %edi
	je .Lemg2\@
.Lemg0\@:
	movl %ebx, em_gl
	movl %edi, em_gr
	xorl %eax, %eax			# gains: l*dry r*dry l*wet r*wet, each
	movl %eax, em_gain		# clamp((x + 0x4000) >> 15); 0 when dry
	movl %eax, em_gain+4		# or wet is 0
	movl %eax, em_gain+8
	movl %eax, em_gain+12
	cmpl $0, em_dry
	je .Lemg1\@
	movl %ebx, %eax
	imull em_dry, %eax
	addl $0x4000, %eax
	sarl $15, %eax
	CLAMP16
	movl %eax, em_gain
	movl %edi, %eax
	imull em_dry, %eax
	addl $0x4000, %eax
	sarl $15, %eax
	CLAMP16
	movl %eax, em_gain+4
.Lemg1\@:
	cmpl $0, em_wet
	je .Lemg2\@
	movl %ebx, %eax
	imull em_wet, %eax
	addl $0x4000, %eax
	sarl $15, %eax
	CLAMP16
	movl %eax, em_gain+8
	movl %edi, %eax
	imull em_wet, %eax
	addl $0x4000, %eax
	sarl $15, %eax
	CLAMP16
	movl %eax, em_gain+12
.Lemg2\@:
.endm

# EMIXNZ -- EMIX unless the gain is 0 (adds nothing to an s16 sample)
	.macro EMIXNZ base, gain
	cmpl $0, \gain
	je .Lemz\@
	EMIX \base, \gain
.Lemz\@:
	.endm

a_envmix:
	movl $0x10000, em_gl		# (no volume is this: gains recomputed)
	movswl au_w0, %eax
	movl %eax, au_vol+4
	movl au_w1, %eax
	andl $RDMASK & ~3, %eax
	movl %eax, em_state
	testl $0x00010000, au_w0	# A_INIT
	jz 1f
	movl au_dry, %eax
	movl %eax, em_dry
	movl au_wet, %eax
	movl %eax, em_wet
	xorl %ecx, %ecx
2:	movl au_rate(,%ecx,4), %eax	# step = rate / 8 (C division)
	cltd
	andl $7, %edx
	addl %edx, %eax
	sarl $3, %eax
	movl %eax, em_step(,%ecx,4)
	movl au_vol(,%ecx,4), %eax
	shll $16, %eax
	movl %eax, em_val(,%ecx,4)
	movl au_target(,%ecx,4), %eax
	shll $16, %eax
	movl %eax, em_tgt(,%ecx,4)
	incl %ecx
	cmpl $2, %ecx
	jb 2b
	jmp 3f
1:	movl em_state, %esi		# continue from the saved state
	movl rdram(%esi), %eax
	movl %eax, em_wet
	movl rdram+4(%esi), %eax
	movl %eax, em_dry
	movl rdram+8(%esi), %eax
	movl %eax, em_val
	movl rdram+12(%esi), %eax
	movl %eax, em_val+4
	movl rdram+16(%esi), %eax
	movl %eax, em_step
	movl rdram+20(%esi), %eax
	movl %eax, em_step+4
	movl rdram+24(%esi), %eax
	movl %eax, em_tgt
	movl rdram+28(%esi), %eax
	movl %eax, em_tgt+4
3:	xorl %ebp, %ebp			# sample k
.Lem:
	xorl %ecx, %ecx			# step both ramps
4:	movl em_val(,%ecx,4), %eax
	movl em_step(,%ecx,4), %edx
	addl %edx, %eax
	jo 6f				# overflow: target reached
	testl %edx, %edx
	jg 5f
	cmpl em_tgt(,%ecx,4), %eax	# step <= 0: reached when value <= target
	jle 6f
	jmp 7f
5:	cmpl em_tgt(,%ecx,4), %eax
	jl 7f
6:	movl em_tgt(,%ecx,4), %eax
	movl $0, em_step(,%ecx,4)
7:	movl %eax, em_val(,%ecx,4)
	incl %ecx
	cmpl $2, %ecx
	jb 4b
	movl em_step, %eax		# both ramps done: the values (and the
	orl em_step+4, %eax		# gains) stay as they are to the end
	jz .Lem_flat
	leal MAIN/2(%ebp), %eax		# input sample
	SPTR %eax
	movswl (%eax), %esi
	testl %esi, %esi		# zero: adds nothing (the gains are only
	jz .Lem_z			# used here)
	EMGAINS
	EMIXNZ DRY_L/2, em_gain
	EMIXNZ DRY_R/2, em_gain+4
	EMIXNZ WET_L/2, em_gain+8
	EMIXNZ WET_R/2, em_gain+12
.Lem_z:
	incl %ebp
	cmpl $COUNT/2, %ebp
	jb .Lem
	jmp .Lem_save
# The rest with fixed gains (a step of 0 keeps a value, or sets it to a
# target it is below, which was done for this sample): a gain of 0 adds
# nothing to an s16 sample, so that mix is skipped.
.Lem_flat:
	EMGAINS
1:	leal MAIN/2(%ebp), %eax		# input sample
	SPTR %eax
	movswl (%eax), %esi
	testl %esi, %esi
	jz 2f
	EMIXNZ DRY_L/2, em_gain
	EMIXNZ DRY_R/2, em_gain+4
	EMIXNZ WET_L/2, em_gain+8
	EMIXNZ WET_R/2, em_gain+12
2:	incl %ebp
	cmpl $COUNT/2, %ebp
	jb 1b
.Lem_save:
	movl em_state, %esi		# save
	movl em_wet, %eax
	movl %eax, rdram(%esi)
	movl em_dry, %eax
	movl %eax, rdram+4(%esi)
	movl em_val, %eax
	movl %eax, rdram+8(%esi)
	movl em_val+4, %eax
	movl %eax, rdram+12(%esi)
	movl em_step, %eax
	movl %eax, rdram+16(%esi)
	movl em_step+4, %eax
	movl %eax, rdram+20(%esi)
	movl em_tgt, %eax
	movl %eax, rdram+24(%esi)
	movl em_tgt+4, %eax
	movl %eax, rdram+28(%esi)
	ret




# ------------------------------------------------------------------ nead (ABI 2)
# Zelda OoT / MM audio ucode; DMEM addresses are explicit.  Semantics from
# mupen64plus-rsp-hle alist_nead.c / alist.c (GPL-2.0), reimplemented here.

	.section .rodata
	.balign 4
nead_tab:
	.long a_nop, n_adpcm, n_clear, a_nop			# 00-03
	.long n_addmixer, n_resample, n_resample_zoh, n_filter	# 04-07
	.long n_setbuff, n_duplicate, n_move, a_loadadpcm	# 08-0B
	.long n_mixer, n_interleave, n_hilogain, a_setloop	# 0C-0F
	.long n_copyblocks, n_interl, n_envsetup1, n_envmixer	# 10-13
	.long n_load, n_save, n_envsetup2, a_nop		# 14-17
	.text

n_setbuff:
	movzwl au_w0, %eax
	movl %eax, nd_in
	movl au_w1, %eax
	shrl $16, %eax
	movl %eax, nd_out
	movzwl au_w1, %eax
	movl %eax, nd_count
	ret

n_clear:				# dmem = (u16)w0, count = w1 & 0xfff
	movzwl au_w0, %edx
	movl au_w1, %ecx
	andl $0xFFF, %ecx
	jz 2f
1:	movl %edx, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb $0, au_buf(%eax)
	incl %edx
	decl %ecx
	jnz 1b
2:	ret

n_move:					# in = (u16)w0, out = w1>>16, count = (u16)w1
	movzwl au_w0, %esi
	movl au_w1, %edi
	shrl $16, %edi
	movzwl au_w1, %ecx
	testl %ecx, %ecx
	jz 2f
	addl $3, %ecx
	andl $~3, %ecx
1:	movl %esi, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb au_buf(%eax), %dl
	movl %edi, %eax
	xorl $3, %eax
	andl $0xFFF, %eax
	movb %dl, au_buf(%eax)
	incl %esi
	incl %edi
	decl %ecx
	jnz 1b
2:	ret

	.macro NBUFARGS			# count (w0>>12)&0xfff, dmem w0&0xfff, addr w1
	movl au_w0, %ecx
	shrl $12, %ecx
	andl $0xFFF, %ecx
	addl $7, %ecx
	andl $~7, %ecx
	shrl $2, %ecx
	movl au_w0, %edx
	andl $0xFFC, %edx
	movl au_w1, %ebx
	andl $RDMASK & ~7, %ebx
	.endm
n_load:
	NBUFARGS
	jecxz 2f
1:	movl rdram(%ebx), %eax
	andl $0xFFC, %edx
	movl %eax, au_buf(%edx)
	addl $4, %ebx
	addl $4, %edx
	decl %ecx
	jnz 1b
2:	ret
n_save:
	NBUFARGS
	jecxz 2f
	pushl %ebx
	pushl %ecx
1:	andl $0xFFC, %edx
	movl au_buf(%edx), %eax
	movl %eax, rdram(%ebx)
	addl $4, %ebx
	addl $4, %edx
	decl %ecx
	jnz 1b
	popl %ecx
	popl %eax
	shll $2, %ecx
	call code_range_written
2:	ret

# sample-wise ops on byte offsets: esi = in, edi = out (bytes), ecx = bytes
n_mixer:				# count (w0>>12)&0xff0, gain (s16)w0, in w1>>16, out (u16)w1
	movswl au_w0, %ebp
	jmp 1f
n_addmixer:
	movl $0x8000, %ebp		# add: gain 1.0 (handled below)
1:	movl au_w0, %ecx
	shrl $12, %ecx
	andl $0xFF0, %ecx
	shrl $1, %ecx			# samples
	jz 9f
	movl au_w1, %esi
	shrl $17, %esi			# sample indices
	movzwl au_w1, %edi
	shrl $1, %edi
2:	movl %esi, %eax
	SPTR %eax
	movswl (%eax), %eax
	cmpl $0x8000, %ebp
	je 3f
	imull %ebp, %eax
	sarl $15, %eax
3:	movl %edi, %edx
	SPTR %edx
	movswl (%edx), %ebx
	addl %ebx, %eax
	CLAMP16
	movw %ax, (%edx)
	incl %esi
	incl %edi
	decl %ecx
	jnz 2b
9:	ret

n_hilogain:				# gain (s8)(w0>>16) Q4.4, count w0&0xfff, dmem w1>>16
	movl au_w0, %eax
	shrl $16, %eax
	movsbl %al, %ebp
	movl au_w0, %ecx
	andl $0xFFF, %ecx
	shrl $1, %ecx
	jz 9f
	movl au_w1, %edi
	shrl $17, %edi
1:	movl %edi, %edx
	SPTR %edx
	movswl (%edx), %eax
	imull %ebp, %eax
	sarl $4, %eax
	CLAMP16
	movw %ax, (%edx)
	incl %edi
	decl %ecx
	jnz 1b
9:	ret

n_interleave:				# count (w0>>12)&0xff0, out (u16)w0, L w1>>16, R (u16)w1
	movl au_w0, %ecx
	shrl $12, %ecx
	andl $0xFF0, %ecx
	shrl $1, %ecx			# samples per channel... count/2 bytes -> count/4
	shrl $1, %ecx
	addl %ecx, %ecx
	movzwl au_w0, %edi
	shrl $1, %edi
	movl au_w1, %esi
	shrl $17, %esi			# left
	movzwl au_w1, %ebp
	shrl $1, %ebp			# right
	xorl %ebx, %ebx
	testl %ecx, %ecx
	jz 9f
1:	leal (%esi,%ebx), %eax
	SPTR %eax
	movw (%eax), %dx
	pushl %edx
	leal (%ebp,%ebx), %eax
	SPTR %eax
	movw (%eax), %dx
	leal 1(%edi,%ebx,2), %eax
	SPTR %eax
	movw %dx, (%eax)
	popl %edx
	leal (%edi,%ebx,2), %eax
	SPTR %eax
	movw %dx, (%eax)
	incl %ebx
	cmpl %ecx, %ebx
	jb 1b
9:	ret

n_interl:				# count (u16)w0 samples: out[k] = in[2k]
	movzwl au_w0, %ecx
	movl au_w1, %esi
	shrl $17, %esi
	movzwl au_w1, %edi
	shrl $1, %edi
	jecxz 9f
1:	movl %esi, %eax
	SPTR %eax
	movw (%eax), %dx
	movl %edi, %eax
	SPTR %eax
	movw %dx, (%eax)
	addl $2, %esi
	incl %edi
	decl %ecx
	jnz 1b
9:	ret

n_duplicate:				# count (w0>>16)&0xff, in (u16)w0, out w1>>16: 128 bytes x count
	movl au_w0, %ecx
	shrl $16, %ecx
	andl $0xFF, %ecx
	jecxz 9f
	movzwl au_w0, %esi
	andl $0xFFC, %esi
	movl au_w1, %edi
	shrl $16, %edi
	andl $0xFFC, %edi
	subl $128, %esp			# copy of the source block
	xorl %edx, %edx
1:	leal (%esi,%edx), %eax
	andl $0xFFC, %eax
	movl au_buf(%eax), %eax
	movl %eax, (%esp,%edx)
	addl $4, %edx
	cmpl $128, %edx
	jb 1b
2:	xorl %edx, %edx
3:	movl (%esp,%edx), %eax
	pushl %eax
	leal (%edi,%edx), %eax
	andl $0xFFC, %eax
	popl au_tmp
	pushl %ecx
	movl au_tmp, %ecx
	movl %ecx, au_buf(%eax)
	popl %ecx
	addl $4, %edx
	cmpl $128, %edx
	jb 3b
	addl $128, %edi
	decl %ecx
	jnz 2b
	addl $128, %esp
9:	ret

n_copyblocks:				# count (w0>>16)&0xff blocks of (u16)w1 bytes, in 32-byte steps
	movl au_w0, %ecx
	shrl $16, %ecx
	andl $0xFF, %ecx
	jecxz 9f
	movzwl au_w0, %esi
	movl au_w1, %edi
	shrl $16, %edi
	movzwl au_w1, %ebp		# block size
1:	movl %ebp, %ebx
2:	xorl %edx, %edx			# 0x20 bytes
3:	leal (%esi,%edx), %eax
	andl $0xFFC, %eax
	movl au_buf(%eax), %eax
	pushl %eax
	leal (%edi,%edx), %eax
	andl $0xFFC, %eax
	popl au_buf(%eax)
	addl $4, %edx
	cmpl $0x20, %edx
	jb 3b
	addl $0x20, %esi
	addl $0x20, %edi
	subl $0x20, %ebx
	jg 2b
	decl %ecx
	jnz 1b
9:	ret

n_envsetup1:				# value[2] = (w0>>8)&0xff00, step[2] = (u16)w0, step[0..1] = w1
	movl au_w0, %eax
	shrl $8, %eax
	andl $0xFF00, %eax
	movl %eax, nd_env+8
	movzwl au_w0, %eax
	movl %eax, nd_step+8
	movl au_w1, %eax
	shrl $16, %eax
	movl %eax, nd_step
	movzwl au_w1, %eax
	movl %eax, nd_step+4
	ret
n_envsetup2:
	movl au_w1, %eax
	shrl $16, %eax
	movl %eax, nd_env
	movzwl au_w1, %eax
	movl %eax, nd_env+4
	ret

# ENVMIXER: in (w0>>12)&0xff0, count (w0>>8)&0xff samples (multiple of 8),
# swap wet L/R (w0 bit 4), xor masks (w0 bits 3..0), buffers dl dr wl wr in w1
	.bss
ne_x:	.space 16			# xor masks l r l2 r2
ne_buf:	.space 16			# sample indices dl dr wl wr
ne_in:	.space 4
ne_n:	.space 4
	.text
# NEACC -- buf[k] = clamp(buf[k] + eax) (edx = buffer base sample index,
# ebp = k)
	.macro NEACC
	addl %ebp, %edx
	SPTR %edx
	movswl (%edx), %ecx
	addl %ecx, %eax
	CLAMP16
	movw %ax, (%edx)
	.endm

n_envmixer:
	movl au_w0, %eax
	shrl $12, %eax
	andl $0xFF0, %eax
	shrl $1, %eax
	movl %eax, ne_in
	movl au_w0, %eax
	shrl $8, %eax
	andl $0xFF, %eax
	addl $7, %eax
	andl $~7, %eax
	movl %eax, ne_n
	movl au_w0, %edx		# xors: bit1 -> l, bit0 -> r, bit3 -> l2, bit2 -> r2
	xorl %eax, %eax
	testl $2, %edx
	setnz %al
	negl %eax
	movl %eax, ne_x
	xorl %eax, %eax
	testl $1, %edx
	setnz %al
	negl %eax
	movl %eax, ne_x+4
	xorl %eax, %eax
	testl $8, %edx
	setnz %al
	negl %eax
	movl %eax, ne_x+8
	xorl %eax, %eax
	testl $4, %edx
	setnz %al
	negl %eax
	movl %eax, ne_x+12
	movl au_w1, %eax		# dl (w1>>20)&0xff0, dr (w1>>12)&0xff0, wl (w1>>4)&0xff0, wr (w1<<4)&0xff0
	shrl $20, %eax
	andl $0xFF0, %eax
	shrl $1, %eax
	movl %eax, ne_buf
	movl au_w1, %eax
	shrl $12, %eax
	andl $0xFF0, %eax
	shrl $1, %eax
	movl %eax, ne_buf+4
	movl au_w1, %eax
	shrl $4, %eax
	andl $0xFF0, %eax
	shrl $1, %eax
	movl %eax, ne_buf+8
	movl au_w1, %eax
	shll $4, %eax
	andl $0xFF0, %eax
	shrl $1, %eax
	movl %eax, ne_buf+12
	testl $0x10, %edx		# swap wet L/R
	jz 1f
	movl ne_buf+8, %eax
	xchgl %eax, ne_buf+12
	movl %eax, ne_buf+8
1:	xorl %ebp, %ebp			# sample k
2:	cmpl ne_n, %ebp
	jae 9f
	movl ne_in, %eax		# in[k]
	addl %ebp, %eax
	SPTR %eax
	movswl (%eax), %esi
	movl %esi, %eax			# l = (in * env0) >> 16 ^ x0
	imull nd_env, %eax
	sarl $16, %eax
	xorl ne_x, %eax
	movswl %ax, %ebx		# ebx = l
	movl %esi, %eax			# r
	imull nd_env+4, %eax
	sarl $16, %eax
	xorl ne_x+4, %eax
	movswl %ax, %edi		# edi = r
	movl %ebx, %eax			# dl += l
	movl ne_buf, %edx
	NEACC
	movl %edi, %eax			# dr += r
	movl ne_buf+4, %edx
	NEACC
	movl %ebx, %eax			# l2 = (l * env2) >> 16 ^ x2
	imull nd_env+8, %eax
	sarl $16, %eax
	xorl ne_x+8, %eax
	movswl %ax, %eax
	movl ne_buf+8, %edx
	NEACC
	movl %edi, %eax			# r2
	imull nd_env+8, %eax
	sarl $16, %eax
	xorl ne_x+12, %eax
	movswl %ax, %eax
	movl ne_buf+12, %edx
	NEACC
	incl %ebp
	testl $7, %ebp			# every 8 samples the envelopes step (u16)
	jnz 2b
	xorl %ecx, %ecx
3:	movl nd_env(,%ecx,4), %eax
	addl nd_step(,%ecx,4), %eax
	andl $0xFFFF, %eax
	movl %eax, nd_env(,%ecx,4)
	incl %ecx
	cmpl $3, %ecx
	jb 3b
	jmp 2b
9:	ret


n_resample:				# flags (w0>>16), pitch (u16)w0, state w1
	movl au_w1, %eax
	andl $0xFFFFFF, %eax
	movl %eax, rs_state
	movzwl au_w0, %eax
	addl %eax, %eax
	movl %eax, rs_pitch
	movl au_w0, %eax
	shrl $16, %eax
	andl $1, %eax
	movl %eax, rs_init
	movl nd_in, %esi
	shrl $1, %esi
	subl $4, %esi
	movl nd_out, %edi
	shrl $1, %edi
	movl nd_count, %ebp
	addl $15, %ebp
	andl $~15, %ebp
	shrl $1, %ebp
	jz 9f
	jmp resample_run
9:	ret

n_resample_zoh:				# pitch (u16)w0, accumulator (u16)w1
	movzwl au_w0, %ebx
	addl %ebx, %ebx
	movzwl au_w1, %edx
	movl nd_in, %esi
	shrl $1, %esi
	movl nd_out, %edi
	shrl $1, %edi
	movl nd_count, %ecx
	shrl $1, %ecx
	jecxz 9f
1:	movl %esi, %eax
	SPTR %eax
	movw (%eax), %ax
	pushl %eax
	movl %edi, %eax
	SPTR %eax
	popl %ebp
	movw %bp, (%eax)
	incl %edi
	addl %ebx, %edx
	movl %edx, %eax
	shrl $16, %eax
	addl %eax, %esi
	andl $0xFFFF, %edx
	decl %ecx
	jnz 1b
9:	ret

n_adpcm:				# flags (w0>>16), state w1; in/out/count from SETBUFF
	movl au_w1, %eax
	andl $0xFFFFFF, %eax
	movl %eax, ad_state
	movl nd_count, %eax
	addl $31, %eax
	andl $~31, %eax
	movl %eax, ad_count
	movl nd_in, %eax
	movl %eax, ad_in
	movl nd_out, %eax
	shrl $1, %eax
	movl %eax, ad_out
	movl au_w0, %ebx
	shrl $16, %ebx
	andl $7, %ebx
	jmp adpcm_run

n_filter:				# FIR filter: not implemented yet (pass-through)
	.ifdef DEBUG
	cmpl $0, nd_warn
	jne 1f
	movl $1, nd_warn
	DMSG "audio: nead FILTER not implemented (pass-through)\n"
1:
	.endif
	ret

