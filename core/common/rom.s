# optn64 core: cartridge ROM intake.
#
# Memory images (ROM, RDRAM, SP memories) are kept "word-native": every
# big-endian 32-bit word is stored as a little-endian x86 dword at the same
# offset.  32-bit accesses are plain loads; a byte at guest offset a lives
# at host offset a^3, a halfword at a^2.

	.include "defs.inc"

	.bss
	.balign 4096
	.globl rom, rom_size
rom:		.space ROM_MAX
rom_size:	.space 4

	.text

# rom_receive -- wait for the shim's ROM message, store and normalise it
	.globl rom_receive
rom_receive:
	pushl %esi
	call link_recv
	cmpl $MSG_ROM, %eax
	jne .Lbad
	cmpl $ROM_MAX, %edx
	ja .Lbad
	cmpl $0x1000, %edx		# at least the header and IPL3 (shorter
	jb .Lbad			# homebrew is zero-padded: rom is static)
	movl %edx, rom_size
	.ifdef DOS			# the loader pages the file in, word-native
	.ifndef NO_MAPROM
	movl $O64_MAPROM, %eax		# (byte order converted): nothing to copy
	movl $rom, %edx
	movl $ROM_MAX, %ecx
	call o64_call
	DMSG "rom: mapped\n"
	jmp .Ldone
	.endif
	.endif
	movl %edx, %ecx
	movl $rom, %edx
	call link_payload

	# byte order from the first word (PI_BSD_DOM1 config, 0x80371240 BE)
	movl $rom, %esi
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
	jmp .Lbad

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
	addl $3, %ecx
	shrl $2, %ecx
3:	roll $16, (%esi)		# swap the halfwords of every dword
	addl $4, %esi
	decl %ecx
	jnz 3b

.Ldone:
	DMSG "rom: size "
	DHEX rom_size
	DMSG " entry "
	DHEX rom+8
	DMSG " crc "
	DHEX rom+0x10
	DMSG " "
	DHEX rom+0x14
	DNL
	popl %esi
	ret

.Lbad:
	DMSG "rom: unusable\n"
	movl $EXIT_ROM, %eax
	jmp core_exit
