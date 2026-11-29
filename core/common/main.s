# optn64 core: entry.

	.include "defs.inc"

	.text

	.globl _start
_start:
	cld
	call cpu_detect
	.ifdef DOS
	.ifndef NO_EARLY
	call dos_early			# memory: code caches, RDRAM size
	.endif
	.endif
	call rom_receive
	call boot_hle
	call mem_init
	call rcp_init
	call rdp_init
	call raster_init
	call flash_init
	call eeprom_init
	.ifdef DOS
	call dos_init			# drivers (core/dos)
	.endif

	subl $8, %esp			# rates: audio 0 (none yet), VI field rate
	movl $0, (%esp)
	movl vi_hz, %eax
	movl %eax, 4(%esp)
	movl %esp, %edx
	movl $8, %ecx
	movl $MSG_RATE, %eax
	call link_send
	addl $8, %esp

	call wait_input			# first input word starts emulation
	jmp cpu_run

# cpu_detect -- cpu_tsc = 1 if the CPU has a time-stamp counter (CPUID,
# when EFLAGS.ID can be toggled, function 1, EDX bit 4); a 486 may have
# neither CPUID nor a TSC
	.bss
	.globl cpu_tsc
cpu_tsc:	.space 4
	.text
cpu_detect:
	pushl %ebx
	pushfl
	popl %eax
	movl %eax, %ecx
	xorl $0x00200000, %eax		# EFLAGS.ID
	pushl %eax
	popfl
	pushfl
	popl %eax
	pushl %ecx
	popfl
	xorl %ecx, %eax
	testl $0x00200000, %eax
	jz 9f				# no CPUID: no TSC
	xorl %eax, %eax
	.byte 0x0F, 0xA2		# cpuid
	testl %eax, %eax
	jz 9f
	movl $1, %eax
	.byte 0x0F, 0xA2
	shrl $4, %edx
	andl $1, %edx
	movl %edx, cpu_tsc
9:	popl %ebx
	ret
