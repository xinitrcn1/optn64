# optn64 LLE core (from the shared original): cartridge EEPROM (joybus channel 4), 4 or 16 Kbit.
#
# Commands (n64brew.dev "Joybus Protocol"): 00/FF status -> 00 80 00
# (4 Kbit) or 00 C0 00 (16 Kbit), 04 read block -> 8 bytes, 05 write block
# (8 bytes) -> 00.  The cartridge does not say which size it has; games
# known to need 16 Kbit are listed by their 3-letter game code.  The image
# lives here; the shim persists it (MSG_EEPROM).

	.include "defs.inc"

	.bss
	.balign 4
	.globl eeprom
eeprom:		.space EEPROM_BYTES	# guest byte order
eep_kind:	.space 4		# status byte 2: 0x80 4 Kbit, 0xC0 16 Kbit
	.text

	.section .rodata
eep16k:	.ascii "NMV"			# Mario Party 3
	.ascii "NB7"			# Banjo-Tooie
	.ascii "NDO"			# Donkey Kong 64
	.ascii "NYS"			# Yoshi's Story
eep16k_end:
	.text

# eeprom_init -- size from the game code at ROM 0x3B..0x3D
	.globl eeprom_init
eeprom_init:
	pushl %esi
	movl $0x80, eep_kind
	movl $eep16k, %esi
1:	cmpl $eep16k_end, %esi
	jae 3f
	movb rom+(0x3B^3), %al
	cmpb (%esi), %al
	jne 2f
	movb rom+(0x3C^3), %al
	cmpb 1(%esi), %al
	jne 2f
	movb rom+(0x3D^3), %al
	cmpb 2(%esi), %al
	jne 2f
	movl $0xC0, eep_kind
	jmp 3f
2:	addl $3, %esi
	jmp 1b
3:	popl %esi
	ret

	.macro PB_RD reg, idx		# PIF RAM guest byte idx -> reg
	movl \idx, %eax
	xorl $3, %eax
	movzbl pifram(%eax), \reg
	.endm
	.macro PB_WR idx, val		# byte val (register, low 8 bits)
	pushl \idx
	xorl $3, (%esp)
	popl %eax
	movb \val, pifram(%eax)
	.endm

# eeprom_cmd(eax=index of the first tx data byte, ecx=command, edx=index of
# the first rx byte) -- clobbers ebx, esi
	.globl eeprom_cmd
eeprom_cmd:
	cmpl $0x00, %ecx
	je .Lstatus
	cmpl $0xFF, %ecx
	je .Lstatus
	cmpl $0x04, %ecx
	je .Lread
	cmpl $0x05, %ecx
	je .Lwrite
	ret
.Lstatus:
	movl %edx, %esi
	xorl %ebx, %ebx
	PB_WR %esi, %bl			# 00 80|C0 00
	incl %esi
	movl eep_kind, %ebx
	PB_WR %esi, %bl
	incl %esi
	xorl %ebx, %ebx
	PB_WR %esi, %bl
	ret
.Lread:					# tx: block; rx: 8 bytes
	PB_RD %ebx, %eax		# eax = tx index on entry
	andl $0xFF, %ebx
	shll $3, %ebx
	andl $EEPROM_BYTES-8, %ebx
	movl $8, %esi
1:	movb eeprom(%ebx), %cl
	pushl %edx
	xorl $3, %edx
	movb %cl, pifram(%edx)
	popl %edx
	incl %ebx
	incl %edx
	decl %esi
	jnz 1b
	ret
.Lwrite:				# tx: block, 8 data bytes; rx: 00
	pushl %edx
	movl %eax, %esi
	PB_RD %ebx, %esi
	shll $3, %ebx
	andl $EEPROM_BYTES-8, %ebx
	incl %esi
	movl $8, %ecx
2:	PB_RD %edx, %esi
	movb %dl, eeprom(%ebx)
	incl %ebx
	incl %esi
	decl %ecx
	jnz 2b
	popl %edx
	xorl %ebx, %ebx
	PB_WR %edx, %bl
	movl $MSG_EEPROM, %eax		# persist
	movl $eeprom, %edx
	movl $EEPROM_BYTES, %ecx
	jmp link_send_big

# eeprom_receive(ecx=len) -- payload of MSG_EEPROM from the shim
	.globl eeprom_receive
eeprom_receive:
	cmpl $EEPROM_BYTES, %ecx
	jne 1f
	movl $eeprom, %edx
	jmp link_payload
1:	movl %ecx, %eax
	jmp link_skip
