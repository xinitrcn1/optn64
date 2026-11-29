# core/dos: the DOS core's own pieces (drivers).  dos/O64.COM loads the HLE
# core built with --defsym DOS=1 plus these files (docs/platforms.md).  The
# core runs in ring 0, flat, paged, interrupts off: port I/O is direct;
# memory-mapped hardware and DMA memory come from the loader's syscalls.

	.set O64_MAPPHYS,	0x6F360001	# (phys, len) -> eax virtual, uncached
	.set O64_DMABUF,	0x6F360002	# () -> eax 64 KiB ISA DMA buffer (phys = virt)
	.set O64_TSCHZ,		0x6F360003	# () -> eax TSC Hz
