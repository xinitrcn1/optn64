# optn64 LLE core: VR4300 loads and stores.
#
# Effective addresses are 64-bit (base + sign-extended offset); alignment
# is checked before translation (AdEL/AdES).  RDRAM is word-native: byte a
# lives at host (a ^ 3), halfword a at (a ^ 2).  Everything else goes over
# the RCP bus 32 bits at a time: narrow stores put the whole word on the
# bus with the value shifted into its lane, and SD writes only the upper
# word (n64-systemtest tests/sp_memory, measured on hardware).

	.include "defs.inc"
	.include "lle.inc"

	.bss
ea_lo:	.space 4
ea_hi:	.space 4
ph:	.space 4			# physical address
	.text

# ea(ecx = alignment mask, edx = ACC_*) -> eax = physical address
# (ea_lo/ea_hi hold the virtual address)
ea:	movl %eax, ea_xor		# Reverse Endian lane flip for this size
	pushl %edx
	F_RS %eax
	movl gpr(,%eax,8), %esi
	movl gpr+4(,%eax,8), %edi
	F_IMM %eax
	cltd
	addl %esi, %eax
	adcl %edi, %edx
	movl %eax, ea_lo
	movl %edx, ea_hi
	testl %ecx, %eax
	jnz 1f
	popl %ecx
	call xlat
	movl %eax, ph
	jmp re_apply
1:	popl %ecx			# misaligned: address error
	jmp addr_error

	.macro EA mask, acc, rex=0
	movl $\rex, %eax
	movl $\mask, %ecx
	movl $\acc, %edx
	call ea
	.endm

# re_apply: in user mode with Status.RE, the lanes within a doubleword are
# reversed: the address is xored with ea_xor (byte 7, halfword 6, word 4)
# after translation (BadVAddr keeps the raw address).  eax = ph on return.
	.globl re_apply, re_on
re_apply:
	call re_on
	jz 1f
	movl ea_xor, %eax
	xorl %eax, ph
	xorl %eax, xa_lo
1:	movl ph, %eax
	ret
# re_on -> ZF clear when Reverse Endian applies (user mode, Status.RE)
re_on:	movl cop0+C0_STATUS*4, %eax
	testl $0x02000000, %eax
	jz 1f
	testl $ST_EXL|ST_ERL, %eax
	jnz 2f
	andl $ST_KSU, %eax
	cmpl $0x10, %eax
	jne 2f
	orl $1, %eax			# ZF clear
	ret
2:	xorl %eax, %eax			# ZF set
1:	ret
	.bss
ea_xor:	.space 4
	.text

# rd32(eax = physical, any alignment) -> eax = the aligned word
	.globl rd32
rd32:	andl $~3, %eax
	cmpl $RDRAM_SIZE, %eax
	jae bus_r32
	testl $0x100, mi_regs		# MI ebus test mode: the hidden bits
	jnz hb_read
	movl rdram(%eax), %eax
	ret

# RDRAM's ninth bits (n64brew "RDRAM"; snapper64 RAM9thBit tests): one per
# byte, kept as 2 bits a halfword (bit 1 the even byte), as angrylion does.
# A write sets each written byte's bit from bit 0 of its halfword on the
# bus; in MI ebus mode a word read returns its four bits (byte 0 in bit 3).
	.bss
	.globl rdram_hidden
rdram_hidden:	.space RDRAM_SIZE/2
	.text
hb_read:
	shrl $1, %eax
	movzbl rdram_hidden(%eax), %edx
	movzbl rdram_hidden+1(%eax), %eax
	shll $2, %edx
	orl %edx, %eax
	ret
# hb_write(eax = physical word, edx = data, ecx = byte-lane mask)
	.globl hb_write
hb_write:
	pushl %ebx
	pushl %esi
	movl %eax, %esi
	andl $~3, %esi
	shrl $1, %esi
	movl %edx, %ebx			# halfword 0 (bytes 0, 1): data bit 16
	shrl $16, %ebx
	andl $1, %ebx
	movzbl rdram_hidden(%esi), %eax
	testl $0xFF000000, %ecx
	jz 1f
	andl $1, %eax
	leal (%eax,%ebx,2), %eax
1:	testl $0x00FF0000, %ecx
	jz 2f
	andl $2, %eax
	orl %ebx, %eax
2:	movb %al, rdram_hidden(%esi)
	movl %edx, %ebx			# halfword 1 (bytes 2, 3): data bit 0
	andl $1, %ebx
	movzbl rdram_hidden+1(%esi), %eax
	testl $0x0000FF00, %ecx
	jz 3f
	andl $1, %eax
	leal (%eax,%ebx,2), %eax
3:	testl $0x000000FF, %ecx
	jz 4f
	andl $2, %eax
	orl %ebx, %eax
4:	movb %al, rdram_hidden+1(%esi)
	popl %esi
	popl %ebx
	ret
# wr32(eax = physical, edx = word)
	.globl wr32
wr32:	andl $~3, %eax
	cmpl $RDRAM_SIZE, %eax
	jae bus_w32
	movl %edx, rdram(%eax)
	pushl %ecx
	movl $-1, %ecx
	call hb_write
	popl %ecx
	ret

# mrd(eax = physical) -> eax = the aligned word, through the D-cache when
# the access is cached (xlat's xa_cached, vaddr xa_lo)
	.globl mrd, mwr
mrd:	cmpl $0, xa_cached
	je 1f
	movl %eax, %edx
	movl xa_lo, %eax
	jmp dc_rd32
1:	pushl %eax
	call uc_charge
	popl %eax
	jmp rd32
# mwr(eax = physical, edx = value in its lanes, ecx = lane mask)
mwr:	cmpl $0, xa_cached
	je 1f
	movl $0, wb_merge
	pushl %edi
	movl %ecx, %edi
	movl %edx, %ecx
	movl %eax, %edx
	movl xa_lo, %eax
	call dc_wr32
	popl %edi
	ret
1:	pushl %eax
	call wb_push			# uncached: through the write buffer
	popl %eax
	cmpl $RDRAM_SIZE, %eax
	jae 2f
	testl $0x80, mi_regs		# MI init (repeat) mode: a burst
	jz 3f
	movl %edx, rp_hi
	movl %edx, rp_lo
	jmp rdram_repeat
2:	andl $~3, %eax
	jmp bus_w32			# RCP bus: the whole word
3:	andl $~3, %eax
	pushl %eax
	call hb_write
	popl %eax
	andl %ecx, %edx			# RDRAM: only the lanes written
	notl %ecx
	andl rdram(%eax), %ecx
	orl %ecx, %edx
	movl %edx, rdram(%eax)
	ret

# rdram_repeat(eax = start): MI init ("repeat") mode makes the next RDRAM
# write a burst: the bus doubleword rp_hi:rp_lo fills the bytes from the
# start to (start & ~7) + length, by byte lane, wrapping within the 2 KiB
# block; the mode then ends (n64-systemtest tests/mi/repeat.rs).
	.bss
rp_hi:	.space 4
rp_lo:	.space 4
	.text
rdram_repeat:
	pushl %esi
	pushl %edi
	movl mi_regs, %edi
	andl $0x7F, %edi
	incl %edi
	movl %eax, %esi
	andl $~7, %esi
	addl %esi, %edi			# end
	movl %eax, %esi			# x
	movl %eax, %edx
	andl $~0x7FF, %edx		# block
1:	cmpl %edi, %esi
	jae 2f
	movl %esi, %ecx			# lane x & 7 of the big-endian doubleword
	andl $7, %ecx
	movl rp_hi, %eax
	cmpl $4, %ecx
	jb 3f
	movl rp_lo, %eax
3:	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	movl %esi, %ecx
	andl $0x7FF, %ecx
	orl %edx, %ecx
	pushl %ecx			# ninth bit: bit 0 of the halfword's odd
	pushl %eax			# byte in the burst pattern
	movl %esi, %eax
	orl $1, %eax
	andl $7, %eax
	pushl %ecx
	movl rp_hi, %ecx
	cmpl $4, %eax
	jb 5f
	movl rp_lo, %ecx
5:	andl $3, %eax
	xorl $3, %eax
	shll $3, %eax
	xchgl %eax, %ecx
	shrl %cl, %eax
	andl $1, %eax			# eax = the bit
	popl %ecx
	shrl $1, %ecx
	testl $1, %esi			# even byte: bit 1, odd byte: bit 0
	jnz 6f
	andb $~2, rdram_hidden(%ecx)
	shll $1, %eax
	orb %al, rdram_hidden(%ecx)
	jmp 7f
6:	andb $~1, rdram_hidden(%ecx)
	orb %al, rdram_hidden(%ecx)
7:	popl %eax
	popl %ecx
	xorl $3, %ecx
	movb %al, rdram(%ecx)
	incl %esi
	jmp 1b
2:	andl $~0x80, mi_regs
	popl %edi
	popl %esi
	ret

# ------------------------------------------------------------------ loads

	.globl op_lb, op_lbu, op_lh, op_lhu, op_lw, op_lwu, op_ld
op_lb:	EA 0, ACC_LOAD, 7
	call ld8
	movsbl %al, %eax
	jmp set_rt32
op_lbu:	EA 0, ACC_LOAD, 7
	call ld8
	movzbl %al, %eax
	xorl %edx, %edx
	jmp set_rt
op_lh:	EA 1, ACC_LOAD, 6
	call ld16
	movswl %ax, %eax
	jmp set_rt32
op_lhu:	EA 1, ACC_LOAD, 6
	call ld16
	movzwl %ax, %eax
	xorl %edx, %edx
	jmp set_rt
op_lw:	EA 3, ACC_LOAD, 4
	call mrd
	jmp set_rt32
op_lwu:	call need64
	EA 3, ACC_LOAD, 4
	call mrd
	xorl %edx, %edx
	jmp set_rt
op_ld:	call need64
	EA 7, ACC_LOAD
	call ld64
	jmp set_rt

# ld8 / ld16 (eax = physical) -> eax
ld8:	movl %eax, %ecx
	call cart_narrow
	jc 9f
	pushl %ecx
	call mrd
	popl %ecx
	andl $3, %ecx			# big-endian lane
	xorl $3, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	ret
9:	testl $1, %ecx			# cartridge: a byte of the upper half
	jnz 1f
	shrl $8, %eax
1:	ret
ld16:	movl %eax, %ecx
	call cart_narrow
	jc 9f
	pushl %ecx
	call mrd
	popl %ecx
	andl $2, %ecx
	xorl $2, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	ret
9:	ret

# cart_narrow(ecx = physical): 8/16-bit reads from the cartridge (domain 1)
# fetch the word at ((a & ~1) + 2) & ~3 and see its upper half, so every
# other halfword is unreachable (n64-systemtest tests/cart_memory).
# -> CF set and eax = that upper half; CF clear for other addresses
cart_narrow:
	cmpl $0, xa_cached
	jne 8f
	cmpl $0x10000000, %ecx
	jb 8f
	cmpl $0x1FC00000, %ecx
	jae 8f
	pushl %ecx
	movl %ecx, %eax
	andl $~1, %eax
	addl $2, %eax
	andl $~3, %eax
	call uc_charge
	call bus_r32
	popl %ecx
	shrl $16, %eax
	stc
	ret
8:	clc
	ret
# ld64(eax = physical, 8-aligned) -> edx:eax
ld64:	pushl %eax
	call mrd			# high word first
	movl %eax, %edx
	popl %eax
	pushl %edx
	addl $4, %eax
	call mrd
	popl %edx
	ret

# rt writes (shared with alu.s's convention)
set_rt32:
	cltd
set_rt:	F_RT %ecx
	SETG %ecx
	ret

# ------------------------------------------------------------------ stores

	.globl op_sb, op_sh, op_sw, op_sd
op_sb:	EA 0, ACC_STORE, 7
	movl ph, %ecx			# lane shift 8 * (3 - (a & 3))
	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx
	F_RT %edx
	movl gpr(,%edx,8), %edx
	shll %cl, %edx
	movl $0xFF, %eax
	shll %cl, %eax
	movl %eax, %ecx
	movl ph, %eax
	jmp mwr
op_sh:	EA 1, ACC_STORE, 6
	movl ph, %ecx
	andl $2, %ecx
	xorl $2, %ecx
	shll $3, %ecx
	F_RT %edx
	movl gpr(,%edx,8), %edx
	shll %cl, %edx
	movl $0xFFFF, %eax
	shll %cl, %eax
	movl %eax, %ecx
	movl ph, %eax
	jmp mwr
op_sw:	EA 3, ACC_STORE, 4
	F_RT %ecx
	movl gpr(,%ecx,8), %edx
	movl $-1, %ecx
	movl ph, %eax
	jmp mwr
op_sd:	call need64
	EA 7, ACC_STORE
	cmpl $0, xa_cached		# uncached RDRAM in MI repeat mode
	jne 4f
	cmpl $RDRAM_SIZE, ph
	jae 4f
	testl $0x80, mi_regs
	jz 4f
	F_RT %ecx
	movl gpr+4(,%ecx,8), %edx
	movl %edx, rp_hi
	movl gpr(,%ecx,8), %edx
	movl %edx, rp_lo
	call uc_charge
	movl ph, %eax
	jmp rdram_repeat
4:	F_RT %ecx
	movl gpr+4(,%ecx,8), %edx
	movl $-1, %ecx
	movl ph, %eax
	call mwr
	cmpl $0, xa_cached		# the RCP bus takes only the upper word
	jne 1f
	cmpl $RDRAM_SIZE, ph
	jae 2f
1:	F_RT %ecx
	movl gpr(,%ecx,8), %edx
	movl $-1, %ecx
	movl ph, %eax
	addl $4, %eax
	movl $1, wb_merge		# one write-buffer entry for both words
	jmp mwr
2:	ret

# ------------------------------------------------------------------ unaligned

	.globl op_lwl, op_lwr, op_swl, op_swr, op_ldl, op_ldr, op_sdl, op_sdr
# LWL: the bytes from the address to the end of its word go to the top of
# rt; the result is sign-extended (bit 31 is always loaded)
op_lwl:	EA 0, ACC_LOAD, 7
	call mrd
	movl ph, %ecx
	andl $3, %ecx
	shll $3, %ecx			# 8k
	shll %cl, %eax
	F_RT %edx
	movl $1, %esi
	shll %cl, %esi
	decl %esi			# (1 << 8k) - 1: rt bytes kept
	andl gpr(,%edx,8), %esi
	orl %esi, %eax
	jmp set_rt32
# LWR: the bytes from the start of the word to the address go to the bottom
# of rt; sign-extended only when all four are loaded (k = 3)
op_lwr:	EA 0, ACC_LOAD, 7
	call mrd
	movl ph, %ecx
	andl $3, %ecx
	cmpl $3, %ecx
	je set_rt32
	xorl $3, %ecx
	shll $3, %ecx			# 8(3-k)
	shrl %cl, %eax
	movl $0xFFFFFFFF, %esi
	shrl %cl, %esi
	notl %esi			# rt bytes kept (the top ones)
	F_RT %edx
	andl gpr(,%edx,8), %esi
	orl %esi, %eax
	movl %eax, gpr(,%edx,8)		# high word unchanged
	ret
op_swl:	EA 0, ACC_STORE, 7
	call mrd
	movl ph, %ecx
	andl $3, %ecx
	shll $3, %ecx			# 8k
	movl $0xFFFFFFFF, %esi
	shrl %cl, %esi			# memory bytes replaced
	F_RT %edx
	movl gpr(,%edx,8), %edx
	shrl %cl, %edx
	andl %esi, %edx
	notl %esi
	andl %esi, %eax
	orl %eax, %edx
	movl ph, %eax
	movl $-1, %ecx
	jmp mwr
op_swr:	EA 0, ACC_STORE, 7
	call mrd
	movl ph, %ecx
	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx			# 8(3-k)
	movl $0xFFFFFFFF, %esi
	shll %cl, %esi			# memory bytes replaced
	F_RT %edx
	movl gpr(,%edx,8), %edx
	shll %cl, %edx
	andl %esi, %edx
	notl %esi
	andl %esi, %eax
	orl %eax, %edx
	movl ph, %eax
	movl $-1, %ecx
	jmp mwr

# 64-bit versions on the aligned doubleword (k = address & 7)
	.bss
dw:	.space 8			# memory doubleword (lo, hi)
dm:	.space 8			# mask
dr:	.space 8			# register
	.text
# shl64 / shr64 of (%esi) by ecx (0..63), in place
shl64:	movl (%esi), %eax
	movl 4(%esi), %edx
	testl $32, %ecx
	jz 1f
	movl %eax, %edx
	xorl %eax, %eax
1:	shldl %cl, %eax, %edx
	shll %cl, %eax
	movl %eax, (%esi)
	movl %edx, 4(%esi)
	ret
shr64:	movl (%esi), %eax
	movl 4(%esi), %edx
	testl $32, %ecx
	jz 1f
	movl %edx, %eax
	xorl %edx, %edx
1:	shrdl %cl, %edx, %eax
	shrl %cl, %edx
	movl %eax, (%esi)
	movl %edx, 4(%esi)
	ret
# load the doubleword at ph & ~7 into dw, rt into dr
ld_dw:	movl ph, %eax
	andl $~7, %eax
	call ld64
	movl %eax, dw
	movl %edx, dw+4
	F_RT %ecx
	movl gpr(,%ecx,8), %eax
	movl %eax, dr
	movl gpr+4(,%ecx,8), %eax
	movl %eax, dr+4
	ret
st_dw:	movl ph, %eax
	andl $~7, %eax
	pushl %eax
	movl dw+4, %edx
	movl $-1, %ecx
	call mwr
	popl %eax
	addl $4, %eax
	movl dw, %edx
	movl $-1, %ecx
	jmp mwr
	.macro ONES dst
	movl $-1, \dst
	movl $-1, \dst+4
	.endm
	.macro MERGE			# dw = (dw & ~dm) | (dr & dm)  (or into dr)
	.endm

op_ldl:	call need64
	EA 0, ACC_LOAD, 7
	call ld_dw
	movl ph, %ecx			# dw << 8k into the top; keep low 8k bits
	andl $7, %ecx
	shll $3, %ecx
	movl $dw, %esi
	call shl64
	ONES dm				# dm = (1 << 8k) - 1
	movl $dm, %esi
	call shl64
	notl dm
	notl dm+4
	jmp merge_rt
op_ldr:	call need64
	EA 0, ACC_LOAD, 7
	call ld_dw
	movl ph, %ecx			# dw >> 8(7-k); keep the top bits of rt
	andl $7, %ecx
	xorl $7, %ecx
	shll $3, %ecx
	movl $dw, %esi
	call shr64
	ONES dm
	movl $dm, %esi
	call shr64			# dm = loaded bits
	notl dm
	notl dm+4
merge_rt:				# rt = dw | (dr & dm)
	movl dr, %eax
	andl dm, %eax
	orl dw, %eax
	movl dr+4, %edx
	andl dm+4, %edx
	orl dw+4, %edx
	jmp set_rt
op_sdl:	call need64
	EA 0, ACC_STORE, 7
	call ld_dw
	movl ph, %ecx			# memory from k on = rt >> 8k
	andl $7, %ecx
	shll $3, %ecx
	movl $dr, %esi
	call shr64
	ONES dm
	movl $dm, %esi
	call shr64			# dm = replaced bytes
	jmp merge_mem
op_sdr:	call need64
	EA 0, ACC_STORE, 7
	call ld_dw
	movl ph, %ecx			# memory up to k = rt << 8(7-k)
	andl $7, %ecx
	xorl $7, %ecx
	shll $3, %ecx
	movl $dr, %esi
	call shl64
	ONES dm
	movl $dm, %esi
	call shl64
merge_mem:				# dw = (dw & ~dm) | (dr & dm)
	movl dr, %eax
	andl dm, %eax
	movl dm, %edx
	notl %edx
	andl dw, %edx
	orl %edx, %eax
	movl %eax, dw
	movl dr+4, %eax
	andl dm+4, %eax
	movl dm+4, %edx
	notl %edx
	andl dw+4, %edx
	orl %edx, %eax
	movl %eax, dw+4
	jmp st_dw

# ------------------------------------------------------------------ LL/SC

	.globl op_ll, op_lld, op_sc, op_scd
op_ll:	EA 3, ACC_LOAD, 4
	call set_lladdr
	call mrd
	jmp set_rt32
op_lld:	call need64
	EA 7, ACC_LOAD
	call set_lladdr
	call ld64
	jmp set_rt
set_lladdr:
	movl %eax, %edx
	shrl $4, %edx
	movl %edx, cop0+C0_LLADDR*4
	movl $1, llbit
	ret
op_sc:	EA 3, ACC_STORE, 4
	cmpl $0, llbit
	je sc_fail
	F_RT %ecx
	movl gpr(,%ecx,8), %edx
	movl $-1, %ecx
	movl ph, %eax
	call mwr
	jmp sc_ok
op_scd:	call need64
	EA 7, ACC_STORE
	cmpl $0, llbit
	je sc_fail
	F_RT %ecx
	movl ph, %eax
	movl gpr+4(,%ecx,8), %edx
	movl $-1, %ecx
	call mwr
	F_RT %ecx
	movl ph, %eax
	addl $4, %eax
	movl gpr(,%ecx,8), %edx
	movl $-1, %ecx
	call mwr
sc_ok:	movl $1, %eax
	xorl %edx, %edx
	jmp set_rt
sc_fail:
	xorl %eax, %eax
	xorl %edx, %edx
	jmp set_rt

# ------------------------------------------------------------------ CACHE

# CACHE: COP0-class (needs CU0 outside kernel mode).  Caches are not
# modelled yet; the address is translated so TLB faults happen.
	.globl op_cache
op_cache:
	call mode_kernel
	jnz 1f
	testl $ST_CU0, cop0+C0_STATUS*4
	jnz 1f
	xorl %eax, %eax
	jmp exc_cpu
1:	EA 3, ACC_LOAD			# (index operations use the virtual index)
	movl %eax, %ecx
	movl ea_lo, %edx
	F_RT %eax
	jmp cache_op

# ------------------------------------------------------------------ helpers

# lsu_peek8(eax = KSEG0/KSEG1 virtual address) -> eax = byte (debug output)
	.globl lsu_peek8
lsu_peek8:
	pushl %eax
	movl %eax, %edx
	andl $0x1FFFFFFF, %edx
	call dc_peek32
	popl %ecx
	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	ret

