# optn64 core: high-level replacement for the PIF boot ROM and IPL3.
#
# Detects the CIC from the CRC32 of IPL3 (ROM 0x40..0xFFF), copies the
# first megabyte of the game to RDRAM, and sets the CPU, RAM and RCP to the
# state IPL3 leaves behind (n64brew.dev: "PIF-NUS", "IPL3").

	.include "defs.inc"

	.bss
	.globl tv_type, vi_hz
tv_type:	.space 4		# 0 PAL, 1 NTSC, 2 MPAL
vi_hz:		.space 4
	.text

	.section .rodata
	.balign 4
# crc, seed, entry adjust, osMemSize location
cic_tab:
	.long 0x6170A4A1, 0x3F, 0x000000, 0x318	# 6101
	.long 0x90BB6CB5, 0x3F, 0x000000, 0x318	# 6102 / 7101
	.long 0x0B050EE0, 0x78, 0x100000, 0x318	# 6103 / 7103
	.long 0x98BC2C86, 0x91, 0x000000, 0x3F0	# 6105 / 7105
	.long 0xACC8580A, 0x85, 0x200000, 0x318	# 6106 / 7106
	.long 0x009E9EA3, 0x3F, 0x000000, 0x318	# 7102
cic_end:
	.text

# ipl3_crc() -> eax = CRC-32 (IEEE, reflected) of guest bytes 0x40..0xFFF
ipl3_crc:
	pushl %ebx
	movl $0xFFFFFFFF, %eax
	movl $0x40, %ebx
1:	movl %ebx, %ecx
	xorl $3, %ecx
	movzbl rom(%ecx), %ecx
	xorl %ecx, %eax
	movl $8, %ecx
2:	shrl $1, %eax
	jnc 3f
	xorl $0xEDB88320, %eax
3:	decl %ecx
	jnz 2b
	incl %ebx
	cmpl $0x1000, %ebx
	jb 1b
	notl %eax
	popl %ebx
	ret

# boot_hle -- leaves pc at the game's entry point
	.globl boot_hle
boot_hle:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl $rom, %esi			# DMEM holds the header and IPL3
	movl $spmem, %edi
	movl $1024, %ecx
	rep movsl

	call ipl3_crc
	movl $cic_tab, %ebx
1:	cmpl (%ebx), %eax
	je 2f
	addl $16, %ebx
	cmpl $cic_end, %ebx
	jb 1b
	DMSG "boot: unknown IPL3 crc "
	DHEX %eax
	DMSG ", assuming 6102\n"
	movl $cic_tab+16, %ebx
2:	DMSG "boot: cic crc "
	DHEX (%ebx)
	DNL

	movl $1, %eax			# TV type from the region code (0x3E)
	movzbl rom+(0x3E^3), %ecx
	cmpb $'B', %cl
	jne 3f
	movl $2, %eax
	jmp 4f
3:	movl $tv_pal, %edi		# PAL region letters
	movl $tv_pal_end-tv_pal, %ecx
	movb rom+(0x3E^3), %al
	repne scasb
	movl $1, %eax
	jne 4f
	xorl %eax, %eax
4:	movl %eax, tv_type
	movl $60, vi_hz
	testl %eax, %eax
	jnz 5f
	movl $50, vi_hz

5:	movl rom+8, %edi		# entry point, minus the CIC's offset
	subl 8(%ebx), %edi
	movl %edi, pc
	andl $0x1FFFFFFF, %edi		# copy ROM 0x1000.. (1 MiB) there
	addl $rdram, %edi
	movl $rom+0x1000, %esi
	movl $0x100000/4, %ecx
	rep movsl

	# registers IPL3 leaves behind (sign-extended KSEG addresses)
	movl tv_type, %eax
	movl %eax, gpr+20*8		# s4: TV type
	movl 4(%ebx), %eax
	movl %eax, gpr+22*8		# s6: CIC seed
	movl $0xA4000040, gpr+11*8	# t3
	movl $-1, gpr+11*8+4
	movl $0xA4001FF0, gpr+29*8	# sp
	movl $-1, gpr+29*8+4
	movl $0xA4001550, gpr+31*8	# ra
	movl $-1, gpr+31*8+4

	movl $0x34000000, cop0+12*4	# Status: CU0 CU1 FR
	movl $0x7006E463, cop0+16*4	# Config
	movl $0x00000B22, cop0+15*4	# PRId
	movl $0x0000001F, cop0+1*4	# Random
	movl $0xFFFFFFFF, cop0+14*4	# EPC
	movl $0xFFFFFFFF, cop0+30*4	# ErrorEPC
	fninit
	movl fpu_cw_near, %eax
	movl %eax, fpu_cw
	fldcw fpu_cw

	# the low-memory variables libultra reads (osTvType ... osMemSize)
	movl tv_type, %eax
	movl %eax, rdram+0x300
	movl $0, rdram+0x304		# osRomType: cartridge
	movl $0xB0000000, rdram+0x308	# osRomBase
	movl $0, rdram+0x30C		# osResetType: cold
	movl $0, rdram+0x314		# osVersion
	movl 12(%ebx), %eax
	movl $0x00800000, rdram(%eax)	# osMemSize: 8 MiB

	# PI domain 1 timings from the ROM header's first word
	movl rom, %eax
	movl %eax, %edx
	andl $0xFF, %edx
	movl %edx, pi_regs+5*4		# LAT
	movl %eax, %edx
	shrl $8, %edx
	andl $0xFF, %edx
	movl %edx, pi_regs+6*4		# PWD
	movl %eax, %edx
	shrl $16, %edx
	andl $0x0F, %edx
	movl %edx, pi_regs+7*4		# PGS
	shrl $20, %eax
	andl $0x03, %eax
	movl %eax, pi_regs+8*4		# RLS

	DMSG "boot: entry "
	DHEX pc
	DMSG " tv "
	DHEX tv_type
	DNL
	popl %edi
	popl %esi
	popl %ebx
	ret

	.section .rodata
tv_pal:	.ascii "DFHIPSUWXY"
tv_pal_end:
