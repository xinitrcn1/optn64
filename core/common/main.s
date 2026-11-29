# optn64 core: entry.

	.include "defs.inc"

	.text

	.globl _start
_start:
	cld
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
