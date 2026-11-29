# core/dos: the DOS core's own pieces (drivers).  dos/O64.COM loads the HLE
# core built with --defsym DOS=1 plus these files (docs/platforms.md).  The
# core runs in ring 0, flat, paged, interrupts off: port I/O is direct;
# memory-mapped hardware and DMA memory come from the loader's syscalls.

	.set O64_MAPPHYS,	0x6F360001	# (phys, len) -> eax virtual, uncached
	.set O64_DMABUF,	0x6F360002	# () -> eax 64 KiB ISA DMA buffer (phys = virt)
	.set O64_TSCHZ,		0x6F360003	# () -> eax TSC Hz
	.set O64_CLOCK,		0x6F360004	# () -> eax &u64 IRQ0 ticks (PIT, 65536 per tick)
	.set O64_MAPROM,	0x6F360005	# (virt, max) -> eax ROM size, paged in word-native
	.set O64_REGION,	0x6F360006	# (virt, len, pattern): untouched pages read as it
	.set O64_DISCARD,	0x6F360007	# (virt, len): drop the pages (zeros / pattern again)
	.set O64_MEMINFO,	0x6F360008	# () -> eax 4 KiB frames free or evictable
	.set O64_TRAP,		0x6F360009	# (virt, len): touching it ends the run
	.set O64_ATEXIT,	0x6F360010	# (fn) called once at the end of the run
	.set O64_DUMP,		0x6F360011	# (virt, lenp) -> DUMP.BIN at the end
	.set O64_ENV,		0x6F360012	# () -> eax DOS environment block
	.set O64_VBESET,	0x6F360020	# (w, h) -> eax &{LFB phys, pitch, w, h, bpp, mode} or 0
	.set O64_VBEBANK,	0x6F360021	# (bank) -> eax VBE status (window A, granularity units)
