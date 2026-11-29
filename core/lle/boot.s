# optn64 LLE core (from the shared original): high-level replacement for the PIF boot ROM and IPL3.
#
# Detects the CIC from the CRC32 of IPL3 (ROM 0x40..0xFFF), copies the
# first megabyte of the game to RDRAM, and sets the CPU, RAM and RCP to the
# state IPL3 leaves behind (n64brew.dev: "PIF-NUS", "IPL3").

	.include "defs.inc"

	.bss
	.globl tv_type, vi_hz
tv_type:	.space 4		# 0 PAL, 1 NTSC, 2 MPAL
vi_hz:		.space 4
boot_unk:	.space 4		# IPL3 not a Nintendo CIC's
ld_elf:		.space 4		# libdragon: ELF offset in ROM
ld_64:		.space 4		# ELF64
ld_ph:		.space 4		# program header cursor
ld_n:		.space 4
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
	movl $1, boot_unk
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

	cmpl $0, boot_unk		# libdragon's open IPL3: load its ELF
	je 6f
	call boot_libdragon
6:	DMSG "boot: entry "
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

	.text
# ------------------------------------------------------------------ libdragon

# boot_libdragon -- replace libdragon's open-source IPL3 (libdragon
# boot/ipl3.c, boot/loader.c, https://github.com/DragonMinded/libdragon):
# find the ELF at a 256-byte aligned ROM offset from 0x1000, clear RDRAM,
# load the PT_LOAD segments, leave the boot information at the start of
# DMEM (memory size, entropy, rom/tv/reset type, ELF offset << 8), set
# $sp to the top of RDRAM - 16 and jump to the ELF entry.  Segments
# compressed with the ELF's own decompressor (PF_N64_COMPRESSED) are not
# supported yet.  Without an ELF the 6102-style boot is left in place.
boot_libdragon:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl $0x1000, %esi
1:	leal 4(%esi), %eax
	cmpl rom_size, %eax
	ja 9f
	cmpl $0x7F454C46, rom(%esi)
	je 2f
	addl $0x100, %esi
	jmp 1b
2:	movl %esi, ld_elf
	DMSG "boot: libdragon ELF at "
	DHEX %esi
	DNL
	movl $rdram, %edi		# IPL3 clears RDRAM
	movl $0x00800000/4, %ecx
	xorl %eax, %eax
	rep stosl
	movl $spmem, %edi		# and DMEM
	movl $0x1000/4, %ecx
	rep stosl
	movl rom+4(%esi), %eax		# EI_CLASS: 2 = ELF64
	shrl $24, %eax
	cmpl $2, %eax
	sete %al
	movzbl %al, %eax
	movl %eax, ld_64
	testl %eax, %eax
	jnz 3f
	movl rom+0x18(%esi), %eax	# ELF32: entry, phoff, phnum
	movl %eax, pc
	movl rom+0x1C(%esi), %eax
	movzwl rom+((0x2C)^2)(%esi), %ecx
	jmp 4f
3:	movl rom+0x1C(%esi), %eax	# ELF64 (low words)
	movl %eax, pc
	movl rom+0x24(%esi), %eax
	movzwl rom+((0x38)^2)(%esi), %ecx
4:	addl %esi, %eax
	movl %eax, ld_ph
	movl %ecx, ld_n
5:	cmpl $0, ld_n
	je 8f
	movl ld_ph, %ebx
	cmpl $1, rom(%ebx)		# PT_LOAD
	jne 7f
	cmpl $0, ld_64
	jne 51f
	movl rom+4(%ebx), %esi		# offset, vaddr, filesz, flags
	movl rom+8(%ebx), %edi
	movl rom+16(%ebx), %ecx
	movl rom+24(%ebx), %edx
	jmp 52f
51:	movl rom+12(%ebx), %esi		# ELF64: flags at 4, then 64-bit fields
	movl rom+20(%ebx), %edi
	movl rom+36(%ebx), %ecx
	movl rom+4(%ebx), %edx
52:	testl $0x1000, %edx		# PF_N64_COMPRESSED
	jz 53f
	jmp .Lreal_ipl3
53:	addl ld_elf, %esi
	andl $0x007FFFFF, %edi
	incl %ecx			# odd sizes: one byte more, as IPL3 does
	andl $~1, %ecx
	jecxz 7f
54:	movl %esi, %eax			# byte copy in guest order
	xorl $3, %eax
	cmpl rom_size, %esi
	jae 55f
	movb rom(%eax), %al
	movl %edi, %edx
	xorl $3, %edx
	andl $0x007FFFFF, %edx
	movb %al, rdram(%edx)
55:	incl %esi
	incl %edi
	decl %ecx
	jnz 54b
7:	movl ld_64, %eax		# next program header
	shll $3, %eax
	leal 0x20(%eax,%eax,2), %eax	# 0x20 or 0x38
	addl %eax, ld_ph
	decl ld_n
	jmp 5b
8:	movl $0x00800000, spmem		# boot information
	movl $0x5EED1234, spmem+4	# entropy
	movl tv_type, %eax
	shll $16, %eax
	movl %eax, spmem+8
	movl ld_elf, %eax
	addl $0x10000000, %eax
	shll $8, %eax
	movl %eax, spmem+12
	movl $0x807FFFF0, gpr+29*8	# sp
	movl $-1, gpr+29*8+4
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
# Compressed segments are unpacked by the ELF's own decompressor, run by
# libdragon's stage-2 loader: run the real IPL3 instead, from DMEM, as
# the PIF leaves it (the registers boot_hle set; RI_SELECT already set
# makes it skip RDRAM calibration and just size and clear memory).
.Lreal_ipl3:
	DMSG "boot: compressed libdragon ELF, running its IPL3\n"
	movl $rom, %esi
	movl $spmem, %edi
	movl $1024, %ecx
	rep movsl
	movl $0xA4000040, pc
	jmp 9b
