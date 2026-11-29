# optn64 LLE core: VR4300 address translation and TLB.
#
# Segments for user/supervisor/kernel mode in 32-bit and 64-bit addressing
# (Status UX/SX/KX), a 32-entry joint TLB with PageMask, R (region), VPN2
# up to bit 39, ASID and G; faults set BadVAddr, Context, XContext and
# EntryHi as the VR4300 User's Manual (ch. 5) describes.  The physical
# address space is 32 bits.

	.include "defs.inc"
	.include "lle.inc"

	.set NTLB, 32

	.bss
	.balign 16
# entry: pagemask, entryhi low, entryhi high, entrylo0, entrylo1, global
tlb_e:		.space NTLB*32
xa_lo:		.space 4		# address being translated
xa_hi:		.space 4
xa_acc:		.space 4
	.globl xa_cached, xa_lo
xa_cached:	.space 4		# the access goes through the caches
	.text

# xlat(eax=vaddr low, edx=vaddr high, ecx=ACC_*) -> eax = physical address.
# Faults raise the exception and do not return.  Preserves ebx.
	.globl xlat
xlat:
	movl %eax, xa_lo
	movl %edx, xa_hi
	movl %ecx, xa_acc
	movl $0, xa_cached
	call mode_64
	movl xa_lo, %eax
	movl xa_hi, %edx
	jnz .Lx64
	# 32-bit addressing: a value that is not sign-extended is an address
	# error, unless its low word is in kuseg: then it goes to the TLB,
	# which still compares R and VPN2 39:32 (n64-systemtest "Address error
	# vs TLB miss" / "Mapped kuseg address with upper address bits set")
	movl %eax, %ecx
	sarl $31, %ecx
	cmpl %ecx, %edx
	je 1f
	testl %eax, %eax
	js .Ladderr
1:	call mode_kernel
	movl xa_lo, %eax
	jz .Lx32_ns			# user or supervisor
	cmpl $0x80000000, %eax
	jb .Ltlb
	cmpl $0xC0000000, %eax
	jae .Ltlb
	jmp .Lkseg01			# kseg0 / kseg1
.Lx32_ns:
	cmpl $0x80000000, %eax
	jb .Ltlb			# useg / suseg
	testl $0x08, cop0+C0_STATUS*4	# KSU = 01: supervisor
	jz .Ladderr
	cmpl $0xC0000000, %eax
	jb .Ladderr
	cmpl $0xE0000000, %eax
	jb .Ltlb			# sseg
	jmp .Ladderr

.Lx64:	call mode_kernel
	movl xa_lo, %eax
	movl xa_hi, %edx
	jz .Lx64_ns
	cmpl $0x100, %edx		# xkuseg
	jb .Ltlb
	movl %edx, %ecx
	shrl $30, %ecx
	cmpl $1, %ecx			# 0x40..: xksseg
	je .Lxsseg
	cmpl $2, %ecx			# 0x80..0xBF: xkphys
	je .Lxkphys
	cmpl $0xFFFFFFFF, %edx		# ckseg*: sign-extended 32-bit
	je .Lck
	cmpl $0xC00000FF, %edx		# xkseg: up to 0xC00000FF_7FFFFFFF
	jb 1f
	ja .Ladderr
	cmpl $0x80000000, %eax
	jae .Ladderr
	jmp .Ltlb
1:	cmpl $0xC0000000, %edx
	jae .Ltlb
	jmp .Ladderr
.Lxsseg:
	cmpl $0x40000100, %edx
	jae .Ladderr
	jmp .Ltlb
.Lxkphys:
	testl $0x07FFFFFF, %edx		# bits 58:32 must be zero (32-bit PA)
	jnz .Ladderr
	shrl $27, %edx			# cache attribute: bits 61:59
	andl $7, %edx
	cmpl $2, %edx
	setne %dl
	movzbl %dl, %edx
	movl %edx, xa_cached
	ret				# eax = physical
.Lck:	cmpl $0x80000000, %eax
	jb .Ladderr
	cmpl $0xC0000000, %eax
	jae .Ltlb
.Lkseg01:				# kseg0 cached per Config.K0, kseg1 not
	cmpl $0xA0000000, %eax
	jae 1f
	movl cop0+C0_CONFIG*4, %ecx
	andl $7, %ecx
	cmpl $2, %ecx
	setne %cl
	movzbl %cl, %ecx
	movl %ecx, xa_cached
1:	andl $0x1FFFFFFF, %eax
	ret
.Lx64_ns:
	cmpl $0x100, %edx		# xuseg / xsuseg
	jb .Ltlb
	testl $0x08, cop0+C0_STATUS*4
	jz .Ladderr
	movl %edx, %ecx			# supervisor: xsseg and csseg
	shrl $30, %ecx
	cmpl $1, %ecx
	je .Lxsseg
	cmpl $0xFFFFFFFF, %edx
	jne .Ladderr
	cmpl $0xC0000000, %eax
	jb .Ladderr
	cmpl $0xE0000000, %eax
	jae .Ladderr
	jmp .Ltlb

.Ladderr:				# AdEL / AdES: BadVAddr, Context,
	call tlb_fault_regs		# XContext and EntryHi as for TLB faults
	movl $EXC_ADEL, %eax
	cmpl $ACC_STORE, xa_acc
	jne 1f
	movl $EXC_ADES, %eax
1:	jmp exc_raise

# set_badvaddr -- BadVAddr = xa
set_badvaddr:
	movl xa_lo, %eax
	movl %eax, cop0+C0_BADVADDR*4
	movl xa_hi, %eax
	movl %eax, cop0_hi+C0_BADVADDR*4
	ret

# ---- TLB lookup
.Ltlb:	pushl %ebx
	pushl %esi
	pushl %edi
	movl $tlb_e, %esi
	movl $NTLB, %edi
	movl cop0+C0_ENTRYHI*4, %ebx
	andl $0xFF, %ebx		# current ASID
1:	movl (%esi), %ecx		# pagemask
	orl $0x1FFF, %ecx
	notl %ecx			# VPN2 compare mask (low word)
	movl xa_lo, %eax
	xorl 4(%esi), %eax
	andl %ecx, %eax
	jnz 2f
	movl xa_hi, %eax		# R and VPN2 39:32
	xorl 8(%esi), %eax
	andl $0xC00000FF, %eax
	jnz 2f
	cmpl $0, 20(%esi)		# global, or the ASID matches
	jne 3f
	movl 4(%esi), %eax
	andl $0xFF, %eax
	cmpl %ebx, %eax
	je 3f
2:	addl $32, %esi
	decl %edi
	jnz 1b
	popl %edi			# no match: refill
	popl %esi
	popl %ebx
	movl $1, %ecx
	call mode_64			# XTLB refill vector in 64-bit mode
	jz 4f
	movl $2, %ecx
4:	movl %ecx, tlb_refill
	jmp .Ltlbfault
3:	movl (%esi), %ecx		# hit: even or odd page
	orl $0x1FFF, %ecx
	shrl $1, %ecx			# offset mask within the page
	leal 1(%ecx), %edx		# the bit choosing EntryLo1
	movl 12(%esi), %eax
	testl %edx, xa_lo
	jz 5f
	movl 16(%esi), %eax
5:	testl $2, %eax			# V
	jz .Lnotvalid
	cmpl $ACC_STORE, xa_acc
	jne 6f
	testl $4, %eax			# D
	jz .Lnotdirty
6:	movl %eax, %edx			# C (bits 5:3): 2 = uncached
	shrl $3, %edx
	andl $7, %edx
	cmpl $2, %edx
	setne %dl
	movzbl %dl, %edx
	movl %edx, xa_cached
	shrl $6, %eax			# PFN
	andl $0x000FFFFF, %eax
	shll $12, %eax
	notl %ecx
	andl %ecx, %eax
	notl %ecx
	andl xa_lo, %ecx
	orl %ecx, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret
.Lnotvalid:
	popl %edi
	popl %esi
	popl %ebx
	jmp .Ltlbfault
.Lnotdirty:
	popl %edi
	popl %esi
	popl %ebx
	call tlb_fault_regs
	movl $EXC_MOD, %eax
	jmp exc_raise
.Ltlbfault:
	call tlb_fault_regs
	movl $EXC_TLBL, %eax
	cmpl $ACC_STORE, xa_acc
	jne 1f
	movl $EXC_TLBS, %eax
1:	jmp exc_raise

# addr_error(eax = vaddr low, edx = high, ecx = ACC_*): address error
# raised outside xlat (alignment)
	.globl addr_error
addr_error:
	movl %eax, xa_lo
	movl %edx, xa_hi
	movl %ecx, xa_acc
	jmp .Ladderr

# tlb_fault_regs -- BadVAddr, Context.BadVPN2, XContext R/BadVPN2, EntryHi
tlb_fault_regs:
	call set_badvaddr
	call set_context
	movl xa_lo, %eax		# EntryHi: VPN2 and R of the address
	andl $0xFFFFE000, %eax
	movl cop0+C0_ENTRYHI*4, %edx
	andl $0xFF, %edx
	orl %edx, %eax
	movl %eax, cop0+C0_ENTRYHI*4
	movl xa_hi, %eax
	andl $0xC00000FF, %eax
	movl %eax, cop0_hi+C0_ENTRYHI*4
	ret

# set_context -- Context.BadVPN2 and XContext R/BadVPN2 from xa
set_context:
	movl xa_lo, %eax		# Context: BadVPN2 = va 31:13 -> 22:4
	shrl $9, %eax
	andl $0x007FFFF0, %eax
	movl cop0+C0_CONTEXT*4, %edx
	andl $0xFF800000, %edx
	orl %edx, %eax
	movl %eax, cop0+C0_CONTEXT*4
	movl xa_lo, %eax		# XContext: BadVPN2 = va 39:13 -> 30:4,
	movl xa_hi, %edx		#           R = va 63:62 -> 32:31
	shrdl $13, %edx, %eax		# va >> 13
	andl $0x07FFFFFF, %eax
	shll $4, %eax			# bits 30:4
	movl xa_hi, %edx
	movl %edx, %ecx
	shrl $30, %ecx			# R
	movl %ecx, %edx
	shll $31, %ecx			# R bit 0 -> bit 31 (low word)
	orl %ecx, %eax
	shrl $1, %edx			# R bit 1 -> bit 32
	movl cop0_hi+C0_XCONTEXT*4, %ecx
	andl $0xFFFFFFFE, %ecx
	orl %ecx, %edx
	movl %eax, cop0+C0_XCONTEXT*4
	movl %edx, cop0_hi+C0_XCONTEXT*4
	ret

# ---- TLB instructions

# tlb_entry(eax=index) -> esi = entry (index taken modulo 32)
tlb_entry:
	andl $NTLB-1, %eax
	shll $5, %eax
	leal tlb_e(%eax), %esi
	ret

	.globl tlb_r, tlb_wi, tlb_wr, tlb_p
tlb_r:
	pushl %esi
	movl cop0+C0_INDEX*4, %eax
	call tlb_entry
	movl (%esi), %eax
	movl %eax, cop0+C0_PAGEMASK*4
	movl 4(%esi), %eax		# VPN2 (under the mask) and ASID
	movl (%esi), %edx
	notl %edx
	orl $0xFF, %edx
	andl %edx, %eax
	movl %eax, cop0+C0_ENTRYHI*4
	movl 8(%esi), %eax
	movl %eax, cop0_hi+C0_ENTRYHI*4
	movl 20(%esi), %edx		# G into both EntryLo
	movl 12(%esi), %eax
	andl $~1, %eax
	orl %edx, %eax
	movl %eax, cop0+C0_ENTRYLO0*4
	movl 16(%esi), %eax
	andl $~1, %eax
	orl %edx, %eax
	movl %eax, cop0+C0_ENTRYLO1*4
	popl %esi
	ret

tlb_wr:
	call random_now
	jmp tlb_write
tlb_wi:
	movl cop0+C0_INDEX*4, %eax
tlb_write:
	pushl %esi
	call tlb_entry
	movl cop0+C0_PAGEMASK*4, %eax	# per bit pair, the upper bit counts
	andl $0x01554000, %eax
	movl %eax, %edx
	shrl $1, %edx
	orl %edx, %eax
	movl %eax, (%esi)
	movl cop0+C0_ENTRYHI*4, %edx	# VPN2 & ~mask, ASID
	notl %eax
	orl $0xFF, %eax
	andl $0xFFFFE0FF, %eax
	andl %eax, %edx
	movl %edx, 4(%esi)
	movl cop0_hi+C0_ENTRYHI*4, %eax
	andl $0xC00000FF, %eax
	movl %eax, 8(%esi)
	movl cop0+C0_ENTRYLO0*4, %eax	# 20-bit PFN, C, D, V (G apart)
	andl $0x03FFFFFF, %eax
	movl %eax, 12(%esi)
	movl cop0+C0_ENTRYLO1*4, %edx
	andl $0x03FFFFFF, %edx
	movl %edx, 16(%esi)
	andl %edx, %eax			# G = G0 & G1
	andl $1, %eax
	movl %eax, 20(%esi)
	popl %esi
	jmp fetch_flush

tlb_p:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $tlb_e, %esi
	xorl %edi, %edi
1:	movl (%esi), %ecx
	orl $0x1FFF, %ecx
	notl %ecx
	movl cop0+C0_ENTRYHI*4, %eax
	xorl 4(%esi), %eax
	andl %ecx, %eax
	jnz 2f
	movl cop0_hi+C0_ENTRYHI*4, %eax
	xorl 8(%esi), %eax
	andl $0xC00000FF, %eax
	jnz 2f
	cmpl $0, 20(%esi)
	jne 3f
	movl cop0+C0_ENTRYHI*4, %eax
	xorl 4(%esi), %eax
	testl $0xFF, %eax
	jz 3f
2:	addl $32, %esi
	incl %edi
	cmpl $NTLB, %edi
	jb 1b
	movl $0x80000000, cop0+C0_INDEX*4	# P: no match
	jmp 4f
3:	movl %edi, cop0+C0_INDEX*4
4:	popl %edi
	popl %esi
	popl %ebx
	ret
