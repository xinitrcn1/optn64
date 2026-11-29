# optn64 core: guest memory map, virtual page tables, slow paths, TLB.
#
# vtlb_r / vtlb_w hold one entry per 4 KiB guest virtual page:
#   entry = host address of the page - guest virtual address of the page
# so host = entry + vaddr.  Real entries are multiples of 4096 (KSEG0 RDRAM
# is identity-mapped, entry 0); the odd value VSLOW means "slow path".  KSEG0/KSEG1
# views of RDRAM, SP memory and the cartridge are filled at start-up;
# TLB-mapped pages are filled lazily on a slow-path hit and dropped on any
# TLB change.  RDRAM pages holding compiled code have no vtlb_w entry, so
# the first store to them reaches code_invalidate.

	.include "defs.inc"

	.set RDRAM_SIZE,	0x00800000
	.set INST_MAX,		512		# lazily installed TLB pages tracked
	.set VSLOW,		1		# page table entry: take the slow path

	# RDRAM and SP memory sit at fixed host addresses equal to their KSEG0 /
	# KSEG1 guest addresses (Makefile: --section-start), so guest $sp in
	# %esp is a valid host stack pointer and stack accesses need no lookup.
	.section .rdram, "aw", @nobits
	.globl rdram
rdram:		.space RDRAM_SIZE	# host 0x80000000
	.section .spmem, "aw", @nobits
	.globl spmem
spmem:		.space 0x2000		# host 0xA4000000: DMEM, then IMEM

	.bss
	.balign 4096
	.globl pifram, vtlb_r, vtlb_w, w64_hi, scratch64
w64_hi:		.space 4		# high word for mem_w64 (generated code)
scratch64:	.space 4		# template scratch
	.balign 4096			# (whole pages: O64_REGION)
vtlb_r:		.space 0x100000*4
vtlb_w:		.space 0x100000*4
pifram:		.space 64
	.globl tlb
tlb:		.space 32*16		# { pagemask, entryhi, entrylo0, entrylo1 }
inst:		.space INST_MAX*4	# vpages installed from the TLB
ninst:		.space 4		# count, or INST_MAX+1 after overflow

	.text

# map_range(eax=vaddr, edx=host, ecx=bytes, [esp+4]=1 also writable)
map_range:
	pushl %ebx
	pushl %esi
	movl %edx, %ebx
	subl %eax, %ebx			# entry value
	shrl $12, %eax
	shrl $12, %ecx
	jz 3f				# nothing to map
1:	movl %ebx, vtlb_r(,%eax,4)
	cmpl $0, 12(%esp)
	je 2f
	movl %ebx, vtlb_w(,%eax,4)
2:	incl %eax
	decl %ecx
	jnz 1b
3:	popl %esi
	popl %ebx
	ret

# mem_init -- static KSEG0/KSEG1 mappings
	.globl mem_init
mem_init:
	pushl %edi
	.ifdef DOS_REGION		# demand-paged: pages read as VSLOW (both page-aligned)
	pushl $VSLOW			# until written (O64_REGION)
	movl $O64_REGION, %eax
	movl $vtlb_r, %edx
	movl $0x100000*4, %ecx
	call o64_call3
	movl $O64_REGION, %eax
	movl $vtlb_w, %edx
	movl $0x100000*4, %ecx
	call o64_call3
	addl $4, %esp
	.else
	movl $VSLOW, %eax		# every page slow until mapped
	movl $vtlb_r, %edi
	movl $0x100000, %ecx
	rep stosl
	movl $vtlb_w, %edi
	movl $0x100000, %ecx
	rep stosl
	.endif
	popl %edi
	pushl $1
	movl $0x80000000, %eax		# (rdram_eff: 4 MiB without the
	movl $rdram, %edx		# Expansion Pak, the rest open bus)
	movl rdram_eff, %ecx
	call map_range
	movl $0xA0000000, %eax
	movl $rdram, %edx
	movl rdram_eff, %ecx
	call map_range
	movl $0xA4000000, %eax
	movl $spmem, %edx
	movl $0x2000, %ecx
	call map_range
	movl $0x84000000, %eax
	movl $spmem, %edx
	movl $0x2000, %ecx
	call map_range
	addl $4, %esp
	movl rom_size, %ecx		# cartridge: read only (stores take the
	addl $0xFFF, %ecx		# slow path and are dropped)
	andl $~0xFFF, %ecx
	pushl %ecx
	pushl $0
	movl $0xB0000000, %eax
	movl $rom, %edx
	call map_range
	movl 4(%esp), %ecx
	movl $0x90000000, %eax
	movl $rom, %edx
	call map_range
	addl $8, %esp
	ret

# ------------------------------------------------------------------ code protection

# alias(eax=phys page) helpers: KSEG0 and KSEG1 vpage indices
# code_protect(eax=phys) -- page now holds code: stores must trap
	.globl code_protect
code_protect:
	movl %eax, %edx
	shrl $12, %edx
	cmpb $0, page_code(%edx)
	jne 1f
	movb $1, page_code(%edx)
	movl $VSLOW, vtlb_w+0x80000*4(,%edx,4)
	movl $VSLOW, vtlb_w+0xA0000*4(,%edx,4)
	cmpl $0, ninst
	jne tlb_drop			# TLB aliases may point here too
1:	ret

# code_unprotect(eax=phys page address)
	.globl code_unprotect
code_unprotect:
	shrl $12, %eax
	movb $0, page_code(%eax)
	movl $rdram - 0x80000000, vtlb_w+0x80000*4(,%eax,4)
	movl $rdram - 0xA0000000, vtlb_w+0xA0000*4(,%eax,4)
	ret

# ------------------------------------------------------------------ TLB

# tlb_drop -- forget every lazily installed TLB page
	.globl tlb_drop
tlb_drop:
	movl ninst, %ecx
	cmpl $INST_MAX, %ecx
	ja 3f
	jecxz 2f
1:	movl inst-4(,%ecx,4), %eax
	movl $VSLOW, vtlb_r(,%eax,4)
	movl $VSLOW, vtlb_w(,%eax,4)
	decl %ecx
	jnz 1b
2:	movl $0, ninst
	ret
3:	pushl %edi			# overflowed: clear KUSEG, KSEG2, KSEG3
	movl $VSLOW, %eax
	movl $vtlb_r, %edi
	movl $0x80000, %ecx
	rep stosl
	movl $vtlb_w, %edi
	movl $0x80000, %ecx
	rep stosl
	movl $vtlb_r+0xC0000*4, %edi
	movl $0x40000, %ecx
	rep stosl
	movl $vtlb_w+0xC0000*4, %edi
	movl $0x40000, %ecx
	rep stosl
	popl %edi
	movl $0, ninst
	ret

# tlb_lookup(eax=vaddr) -> eax = entrylo (0 if no match), edx = page offset mask
# Matches VPN2 under PageMask with G or the current ASID.
tlb_lookup:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	xorl %ebx, %ebx
1:	movl tlb(%ebx), %edi		# pagemask
	orl $0x1FFF, %edi
	notl %edi			# ~mask: VPN2 compare bits
	movl %esi, %eax
	xorl tlb+4(%ebx), %eax		# entryhi
	testl %edi, %eax
	jnz 3f
	movl tlb+8(%ebx), %eax		# G = lo0.G & lo1.G
	andl tlb+12(%ebx), %eax
	testl $1, %eax
	jnz 2f
	movl tlb+4(%ebx), %eax		# ASID
	xorl cop0+10*4, %eax
	testl $0xFF, %eax
	jnz 3f
2:	notl %edi			# mask | 0x1FFF
	movl %edi, %edx
	shrl $1, %edx			# offset mask within the even/odd page
	movl tlb+8(%ebx), %eax
	leal 1(%edx), %ecx
	testl %ecx, %esi
	jz 4f
	movl tlb+12(%ebx), %eax
4:	popl %edi
	popl %esi
	popl %ebx
	ret
3:	addl $16, %ebx
	cmpl $32*16, %ebx
	jb 1b
	xorl %eax, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# tlb_fault(eax=vaddr, ecx=epc, edx=code, [refill flag in tlb_refill])
tlb_fault:
	movl %eax, cop0+8*4		# BadVAddr
	pushl %eax
	andl $0xFFFFE000, %eax		# EntryHi.VPN2, keep ASID
	movl cop0+10*4, %ebx
	andl $0xFF, %ebx
	orl %ebx, %eax
	movl %eax, cop0+10*4
	popl %eax
	shrl $9, %eax			# Context.BadVPN2 (bits 22:4)
	andl $0x007FFFF0, %eax
	movl cop0+4*4, %ebx
	andl $0xFF800000, %ebx
	orl %ebx, %eax
	movl %eax, cop0+4*4
	movl %edx, %eax
	movl %ecx, %edx
	jmp cpu_exception

# xlate(eax=vaddr, edx=1 for a store, ecx=epc) -> eax = physical address
# Clobbers ebx (callers save it).  TLB faults do not return.
	.globl xlate
xlate:
	leal 0x80000000(%eax), %ebx	# KSEG0/1: 0x80000000..0xBFFFFFFF
	cmpl $0x40000000, %ebx
	jae 1f
	andl $0x1FFFFFFF, %eax
	ret
1:	pushl %esi
	pushl %edi
	pushl %ebp
	movl %eax, %esi			# vaddr
	movl %edx, %edi			# store?
	movl %ecx, %ebp			# epc
	call tlb_lookup			# eax = entrylo, edx = offset mask
	testl %eax, %eax
	jz .Lmiss
	testl $2, %eax			# V
	jz .Linvalid
	testl %edi, %edi
	jz 2f
	testl $4, %eax			# D
	jz .Lmod
2:	shrl $6, %eax			# PFN << 12
	shll $12, %eax
	movl %esi, %ecx
	andl %edx, %ecx
	orl %eax, %ecx			# ecx = phys
	cmpl rdram_eff, %ecx
	jae .Lxdone
	movl %esi, %ebx			# install this 4 KiB page
	shrl $12, %ebx
	movl ninst, %eax
	cmpl $INST_MAX, %eax
	jae 3f
	movl %ebx, inst(,%eax,4)
	incl ninst
	jmp 4f
3:	movl $INST_MAX+1, ninst
4:	movl %ecx, %eax
	andl $~0xFFF, %eax
	addl $rdram, %eax
	movl %esi, %edx
	andl $~0xFFF, %edx
	subl %edx, %eax			# entry = host page - vpage
	movl %eax, vtlb_r(,%ebx,4)
	testl %edi, %edi		# writable only once a store saw D set,
	jz .Lxdone			# and never over code
	movl %ecx, %edx
	shrl $12, %edx
	cmpb $0, page_code(%edx)
	jne .Lxdone
	movl %eax, vtlb_w(,%ebx,4)
.Lxdone:
	movl %ecx, %eax
	popl %ebp
	popl %edi
	popl %esi
	ret
.Lmiss:
	movl $1, tlb_refill
.Linvalid:
	movl $2, %edx			# TLBL
	testl %edi, %edi
	jz 1f
	movl $3, %edx			# TLBS
	jmp 1f
.Lmod:
	movl $1, %edx
1:	movl %esi, %eax
	movl %ebp, %ecx
	jmp tlb_fault

	.globl op_tlbr, op_tlbwi, op_tlbwr, op_tlbp
op_tlbr:
	movl cop0+0*4, %eax
	andl $31, %eax
	shll $4, %eax
	movl tlb(%eax), %edx
	movl %edx, cop0+5*4
	movl tlb+4(%eax), %edx
	movl %edx, cop0+10*4
	movl tlb+8(%eax), %edx
	movl %edx, cop0+2*4
	movl tlb+12(%eax), %edx
	movl %edx, cop0+3*4
	ret
op_tlbwr:
	call time_now			# Random: anything in [Wired, 31]
	movl $32, %ecx
	subl cop0+6*4, %ecx
	jbe 1f
	xorl %edx, %edx
	divl %ecx
	leal (%edx), %eax
	addl cop0+6*4, %eax
	jmp tlb_write
1:	movl $31, %eax
	jmp tlb_write
op_tlbwi:
	movl cop0+0*4, %eax
tlb_write:
	andl $31, %eax
	shll $4, %eax
	movl cop0+5*4, %edx
	andl $0x01FFE000, %edx
	movl %edx, tlb(%eax)
	notl %edx
	andl cop0+10*4, %edx
	andl $0xFFFFE0FF, %edx		# VPN2 under the mask + ASID
	movl %edx, tlb+4(%eax)
	movl cop0+2*4, %edx
	movl %edx, tlb+8(%eax)
	movl cop0+3*4, %edx
	movl %edx, tlb+12(%eax)
	jmp tlb_drop
op_tlbp:
	pushl %ebx
	movl cop0+10*4, %eax
	xorl %ecx, %ecx
1:	movl %ecx, %ebx
	shll $4, %ebx
	movl tlb(%ebx), %edx
	orl $0x1FFF, %edx
	notl %edx
	pushl %eax
	xorl tlb+4(%ebx), %eax
	testl %edx, %eax
	popl %eax
	jnz 2f
	movl tlb+8(%ebx), %edx
	andl tlb+12(%ebx), %edx
	testl $1, %edx
	jnz 3f
	movl %eax, %edx
	xorl tlb+4(%ebx), %edx
	testl $0xFF, %edx
	jz 3f
2:	incl %ecx
	cmpl $32, %ecx
	jb 1b
	movl $0x80000000, cop0+0*4
	popl %ebx
	ret
3:	movl %ecx, cop0+0*4
	popl %ebx
	ret

# ------------------------------------------------------------------ physical access

# phys_ptr(eax=phys) -> eax = host address (same low bits), or 0 for I/O
phys_ptr:
	cmpl rdram_eff, %eax
	jae 1f
	addl $rdram, %eax
	ret
1:	leal -0x04000000(%eax), %edx
	cmpl $0x2000, %edx
	jae 2f
	leal spmem(%edx), %eax
	ret
2:	leal -0x10000000(%eax), %edx
	cmpl rom_size, %edx
	jae 3f
	leal rom(%edx), %eax
	ret
3:	leal -0x1FC007C0(%eax), %edx
	cmpl $64, %edx
	jae 4f
	leal pifram(%edx), %eax
	ret
4:
	.ifdef DEBUG
	leal -0x13FF0000(%eax), %edx	# ISViewer: reads back what was written
	cmpl $0x10000, %edx
	jae 5f
	leal isv_buf(%edx), %eax
	ret
5:
	.endif
	xorl %eax, %eax
	ret

# phys_r32(eax=phys) -> eax
	.globl phys_r32
phys_r32:
	pushl %eax
	call phys_ptr
	testl %eax, %eax
	jz 1f
	addl $4, %esp
	andl $~3, %eax
	movl (%eax), %eax
	ret
1:	popl %eax
	andl $~3, %eax
	jmp io_r32

# phys_w32(eax=phys, edx=value)
	.globl phys_w32
phys_w32:
	pushl %edx
	pushl %eax
	call phys_ptr_w
	testl %eax, %eax
	jz 1f
	andl $~3, %eax
	popl %edx
	popl %edx
	movl %edx, (%eax)
	ret
1:	popl %eax
	popl %edx
	andl $~3, %eax
	.ifdef DEBUG
	cmpl $0x13FF0014, %eax
	jne 2f
	movl %edx, isv_buf+0x14
	jmp isv_print
2:
	.endif
	jmp io_w32

# phys_ptr_w(eax=phys) -> host address for a store (0: I/O or ignored)
# Invalidates code on RDRAM pages; the cartridge is read-only.
phys_ptr_w:
	cmpl rdram_eff, %eax
	jae 1f
	movl %eax, %edx
	shrl $12, %edx
	cmpb $0, page_code(%edx)
	je 2f
	call code_write			# line-level: only code lines invalidate
2:	addl $rdram, %eax
	ret
1:	leal -0x10000000(%eax), %edx	# cartridge domain 1: drop
	cmpl $0x0FC00000, %edx
	jae 3f
	.ifdef DEBUG
	cmpl $0x13FF0014, %eax		# ISViewer length: an I/O write
	jne 4f
	xorl %eax, %eax
	ret
4:	leal -0x13FF0000(%eax), %edx	# the rest of its page is memory
	cmpl $0x10000, %edx
	jae 5f
	leal isv_buf(%edx), %eax
	ret
5:
	.endif
	movl $ignore_sink, %eax
	ret
3:	jmp phys_ptr

# ------------------------------------------------------------------ slow paths
# Called from generated code.  eax=vaddr, ecx=epc (stores: edx=value).
# Preserve ebx esi edi ebp.

	.globl mem_r8, mem_r16, mem_r32, mem_r64
mem_r32:
	pushl %ebx
	xorl %edx, %edx
	call xlate
	popl %ebx
	jmp phys_r32

mem_r16:
	pushl %ebx
	xorl %edx, %edx
	call xlate
	popl %ebx
	pushl %eax
	call phys_r32
	popl %ecx
	testl $2, %ecx			# guest halfword 0 = high half of the word
	jnz 1f
	shrl $16, %eax
1:	andl $0xFFFF, %eax
	ret

mem_r8:
	pushl %ebx
	xorl %edx, %edx
	call xlate
	popl %ebx
	pushl %eax
	call phys_r32
	popl %ecx
	andl $3, %ecx			# guest byte 0 = bits 31:24
	xorl $3, %ecx
	shll $3, %ecx
	shrl %cl, %eax
	andl $0xFF, %eax
	ret

mem_r64:
	pushl %ebx
	xorl %edx, %edx
	call xlate
	popl %ebx
	pushl %eax
	call phys_r32
	xchgl %eax, (%esp)		# high word saved, eax = phys
	addl $4, %eax
	call phys_r32
	popl %edx
	ret

	.globl mem_w8, mem_w16, mem_w32, mem_w64
mem_w32:
	.ifdef DEBUG
	incl st_slow
	.endif
	pushl %ebx
	pushl %edx
	movl $1, %edx
	call xlate
	popl %edx
	popl %ebx
	jmp phys_w32

# narrow stores: memory gets a byte/halfword, I/O gets the shifted word
mem_w16:
	pushl %ebx
	pushl %edx
	movl $1, %edx
	call xlate
	popl %edx
	popl %ebx
	pushl %edx
	pushl %eax
	call phys_ptr_w
	testl %eax, %eax
	popl %ecx			# phys
	popl %edx
	jz 1f
	xorl $2, %eax
	movw %dx, (%eax)
	ret
1:	testl $2, %ecx
	jnz 2f
	shll $16, %edx
2:	movl %ecx, %eax
	andl $~3, %eax
	jmp io_w32

mem_w8:
	pushl %ebx
	pushl %edx
	movl $1, %edx
	call xlate
	popl %edx
	popl %ebx
	pushl %edx
	pushl %eax
	call phys_ptr_w
	testl %eax, %eax
	popl %ecx			# phys
	popl %edx
	jz 1f
	xorl $3, %eax
	movb %dl, (%eax)
	ret
1:	pushl %ecx
	andl $3, %ecx
	xorl $3, %ecx
	shll $3, %ecx
	andl $0xFF, %edx
	shll %cl, %edx
	popl %eax
	andl $~3, %eax
	jmp io_w32

# mem_w64(eax=vaddr, edx=low word, w64_hi=high word, ecx=epc)
mem_w64:
	pushl %ebx
	pushl %edx
	movl $1, %edx
	call xlate
	popl %edx
	popl %ebx
	pushl %edx			# low
	pushl %eax			# phys
	movl w64_hi, %edx		# high
	call phys_w32
	popl %eax
	popl %edx
	addl $4, %eax
	jmp phys_w32

	.bss
ignore_sink:	.space 8

	.text
	.ifdef DEBUG
# ISViewer (IS-Viewer 64 debug port, used by libdragon and test ROMs):
# text is stored at cartridge 0x13FF0020.., then its length at 0x13FF0014.
# Debug builds copy it to stderr.
isv_print:
	pushl %ebx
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
	popl %ebx
	ret
	.bss
	.balign 4
isv_buf:	.space 0x10000
isv_out:	.space 0x10000
	.text
	.endif
