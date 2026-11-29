# optn64 core: cartridge ROM loading.
#
# Memory images (ROM, RDRAM, SP memories) are kept "word-native": every
# big-endian 32-bit word is stored as a little-endian x86 dword at the same
# offset.  32-bit accesses are plain loads; a byte at guest offset a lives
# at host offset a^3, a halfword at a^2.

	.include "defs.inc"

	.set ROM_MAX, 0x04000000	# 64 MiB, largest retail cartridge

	.bss
	.balign 4
	.globl rom_base, rom_size
rom_base:	.space 4
rom_size:	.space 4

	.text

# rom_load(eax=path) -- exits with code 3 on any failure
	.globl rom_load
rom_load:
	pushl %ebx
	pushl %esi
	pushl %edi
	xorl %edx, %edx
	xorl %ecx, %ecx
	call sys_open
	testl %eax, %eax
	js .Lfail
	movl %eax, %ebx			# fd

	movl %ebx, %eax
	xorl %edx, %edx
	movl $SEEK_END, %ecx
	call sys_lseek
	testl %eax, %eax
	jle .Lfail
	cmpl $ROM_MAX, %eax
	ja .Lfail
	cmpl $0x101000, %eax		# header + IPL3 + 1 MiB boot segment
	jb .Lfail
	movl %eax, rom_size
	movl %ebx, %eax
	xorl %edx, %edx
	movl $SEEK_SET, %ecx
	call sys_lseek

	movl $ROM_MAX, %eax		# always map the full window, reads past
	movl $PROT_READ|PROT_WRITE, %edx	# the end then see zeros
	call map_anon
	cmpl $-4096, %eax
	ja .Lfail
	movl %eax, rom_base

	movl %eax, %esi			# esi = dst
	movl rom_size, %edi		# edi = remaining
1:	movl %ebx, %eax
	movl %esi, %edx
	movl %edi, %ecx
	call sys_read
	testl %eax, %eax
	jle .Lfail
	addl %eax, %esi
	subl %eax, %edi
	jnz 1b
	movl %ebx, %eax
	call sys_close

	# byte order from the first word (PI_BSD_DOM1 config, 0x80371240 BE)
	movl rom_base, %esi
	movl (%esi), %eax
	cmpl $0x40123780, %eax		# .z64 big-endian bytes 80 37 12 40
	je .Lz64
	cmpl $0x12408037, %eax		# .v64 halfword-swapped 37 80 40 12
	je .Lv64
	cmpl $0x80371240, %eax		# .n64 little-endian: already native
	je .Ldone
	DMSG "rom: unknown byte order "
	DHEX %eax
	DNL
	jmp .Lfail

.Lz64:	DMSG "rom: z64\n"
	movl rom_size, %ecx
	addl $3, %ecx
	shrl $2, %ecx
2:	movl (%esi), %eax
	bswapl %eax
	movl %eax, (%esi)
	addl $4, %esi
	decl %ecx
	jnz 2b
	jmp .Ldone

.Lv64:	DMSG "rom: v64\n"
	movl rom_size, %ecx
	addl $15, %ecx
	shrl $4, %ecx
	# rol 16 on every dword, four at a time with SSE2
3:	movdqu (%esi), %xmm0
	movdqa %xmm0, %xmm1
	pslld $16, %xmm0
	psrld $16, %xmm1
	por %xmm1, %xmm0
	movdqu %xmm0, (%esi)
	addl $16, %esi
	decl %ecx
	jnz 3b

.Ldone:
	DMSG "rom: size "
	DHEX rom_size
	DMSG " entry "
	movl rom_base, %eax
	DHEX 8(%eax)
	DMSG " crc "
	DHEX 0x10(%eax)
	DMSG " "
	DHEX 0x14(%eax)
	DNL
	popl %edi
	popl %esi
	popl %ebx
	ret

.Lfail:
	DMSG "rom: cannot load\n"
	movl $3, %eax
	jmp core_exit
