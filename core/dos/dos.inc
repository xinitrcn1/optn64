# core/dos: the DOS core's own pieces (drivers).  dos/O64.COM loads the HLE
# core built with --defsym DOS=1 plus these files (docs/platforms.md).  The
# core runs in ring 0, flat, paged, interrupts off: port I/O is direct;
# memory-mapped hardware and DMA memory come from the loader's syscalls.

	.set O64_MAPPHYS,	0x6F360001	# (phys, len) -> eax virtual, uncached
	.set O64_DMABUF,	0x6F360002	# () -> eax 64 KiB ISA DMA buffer (phys = virt)
	.set O64_TSCHZ,		0x6F360003	# () -> eax TSC Hz
	.set O64_CLOCK,		0x6F360004	# () -> eax &u64 IRQ0 ticks (PIT, 65536 per tick)
	.set O64_ATEXIT,	0x6F360010	# (fn) called once at the end of the run
	.set O64_DUMP,		0x6F360011	# (virt, lenp) -> DUMP.BIN at the end
	.set O64_ENV,		0x6F360012	# () -> eax DOS environment block
