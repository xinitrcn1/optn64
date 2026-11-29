; x.asm -- X.COM: end the 86Box run (dos/86box.patch, O64_EXITPORT=1):
; exit code 0 through port 0xEA.  The bench's RUN.BAT runs it last, after
; DOS has closed every file.  nasm -f bin -o X.COM x.asm
	org 0x100
	xor al, al
	out 0xEA, al
	ret
