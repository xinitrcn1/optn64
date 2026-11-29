/* optn64 core layout: code and data at the usual place, guest memories at
   host addresses equal to their KSEG0/KSEG1 guest addresses, so guest $sp
   can serve as the host stack pointer (docs/cpu.md). */
PHDRS
{
	text   PT_LOAD FILEHDR PHDRS FLAGS(5);
	rodata PT_LOAD FLAGS(4);
	data   PT_LOAD FLAGS(6);
	jit    PT_LOAD FLAGS(7);
	rdram  PT_LOAD FLAGS(6);
	spmem  PT_LOAD FLAGS(6);
}
SECTIONS
{
	. = 0x00400000 + SIZEOF_HEADERS;
	.text   : { *(.text .text.*) } :text
	. = ALIGN(0x1000);
	.rodata : { *(.rodata .rodata.*) } :rodata
	. = ALIGN(0x1000);
	.data   : { *(.data .data.*) } :data
	.bss    : { *(.bss .bss.*) *(COMMON) } :data
	. = ALIGN(0x1000);
	.jit    : { *(.jit) } :jit
	/* 64 KiB below RDRAM: helper calls push their return address under
	   guest $sp, which a program may set to the very bottom of RDRAM */
	.rdram 0x7FFF0000 (NOLOAD) : { . = . + 0x10000; *(.rdram) } :rdram
	.spmem 0xA4000000 (NOLOAD) : { *(.spmem) } :spmem
	/DISCARD/ : { *(.comment) *(.note.*) }
}
