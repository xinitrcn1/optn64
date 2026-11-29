# optn64 -- BSD make (bmake / FreeBSD make).
#
#   make              release build  -> build/release/: optn64 + optn64-core (HLE),
#                                      optn64-lle + optn64-core-lle (LLE)
#   make DEBUG=1      debug build    -> build/debug/...
#   make clean

DEBUG?=		0
PROFILE?=	0
.if ${PROFILE} != 0
DEBUG=		1
.endif
# HLE core: Pentium (P5) baseline, no cmov/fcomi (DOS target: Pentium,
# 64 MiB); LLE core: i686 and up (Core 2 Duo, 512 MiB)
AS_hle=		as --32 -march=i486+387
AS_lle=		as --32 -march=i686
AS=		${AS_hle}
LD=		ld.lld
CC=		cc
PYTHON?=	python3
SDL_CFLAGS!=	pkg-config --cflags sdl3
SDL_LIBS!=	pkg-config --libs sdl3

CFLAGS=		-std=c23 -Wall -Wextra -Wpedantic ${SDL_CFLAGS}
ASFLAGS=
CORE_LDFLAGS=	-m elf_i386_fbsd -static --no-pie -z noexecstack -T core/common/core.ld

# core/common: host glue only (platform, shim link, ROM intake, audio out);
# every emulation piece is a core's own.
COMMON_SRCS=	main.s plat.s link.s rom.s ai.s
HLE_EMU=	cpu.s codetrack.s ops.s mem.s rcp.s boot.s flash.s eeprom.s
HLE_SRCS=	${HLE_EMU} unit.s opt.s oshle.s rsp.s rdp.s raster.s gfx.s audio.s jpeg.s
# The LLE core models the whole machine itself; from core/common it takes
# only the host glue (its own main.s replaces the common one).
LLE_COMMON=	plat.s link.s rom.s ai.s
LLE_SRCS=	main.s cpu.s mmu.s alu.s lsu.s fpu.s cache.s bus.s rcp.s sp.s rsp.s vu.s dp.s rdp1.s \
		boot.s flash.s eeprom.s

.if ${DEBUG} != 0
B=		build/debug
ASFLAGS+=	--defsym DEBUG=1 -g
CFLAGS+=	-DOPTN64_DEBUG -g -O1
COMMON_SRCS+=	debug.s
LLE_COMMON+=	debug.s
HLE_SRCS+=	replay.s
EXTRA=		${B}/optn64-gfxreplay
.if ${PROFILE} != 0
B=		build/prof
ASFLAGS+=	--defsym PROFILE=1
GENAS=		--defsym PROFILE=1
.endif
.else
B=		build/release
CFLAGS+=	-O2 -DNDEBUG
CORE_LDFLAGS+=	-s
.endif

# OPTDEFS: --defsym's for debugging/measuring the compiler (work/*.sh)
ASFLAGS+=	${OPTDEFS}

GEN=		${B}/gen
INCS=		core/common/defs.inc core/hle/rdp.inc ${GEN}/layout.inc

all: ${B}/optn64 ${B}/optn64-lle ${B}/optn64-core ${B}/optn64-core-lle ${B}/optn64-core-dos ${EXTRA}

${GEN}/rdptab.inc: tools/genrdptab.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genrdptab.py ${.TARGET}

${GEN}/rsptab.inc: tools/genrsptab.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genrsptab.py ${.TARGET}

${GEN}/layout.h ${GEN}/layout.inc: tools/layout.def tools/genlayout.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genlayout.py tools/layout.def ${GEN}/layout.h ${GEN}/layout.inc

# Each core assembles the common sources itself (--defsym HLE / LLE), with
# its own generated recompiler.

.for f in hle
F_${f}=		${f:S/hle/HLE/:S/lle/LLE/}
${GEN}/${f}/rec_gen.s ${GEN}/${f}/rec_kinds.inc: tools/mips.spec tools/genrec.py
	@mkdir -p ${GEN}/${f}
	${PYTHON} tools/genrec.py tools/mips.spec ${GEN}/${f} ${AS_${f}} ${GENAS} --defsym ${F_${f}}=1

${B}/${f}/rec_gen.o: ${GEN}/${f}/rec_gen.s ${INCS}
	@mkdir -p ${B}/${f}
	${AS_${f}} ${ASFLAGS} --defsym ${F_${f}}=1 -I core/common -I ${GEN} -I ${GEN}/${f} -o ${.TARGET} ${GEN}/${f}/rec_gen.s

OBJS_${f}=
.endfor
OBJS_hle=	${B}/hle/rec_gen.o
F_lle=		LLE
.for f in hle lle
.if ${f} == hle
F_COMMON=	${COMMON_SRCS}
.else
F_COMMON=	${LLE_COMMON}
.endif
.for s in ${F_COMMON}
OBJS_${f}+=	${B}/${f}/common_${s:.s=.o}
${B}/${f}/common_${s:.s=.o}: core/common/${s} ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/${f}
	${AS_${f}} ${ASFLAGS} --defsym ${F_${f}}=1 -I core/common -I ${GEN} -I ${GEN}/${f} -o ${.TARGET} core/common/${s}
.endfor
.endfor

.for s in ${HLE_SRCS}
OBJS_hle+=	${B}/hle/${s:.s=.o}
${B}/hle/${s:.s=.o}: core/hle/${s} ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/hle
	${AS_hle} ${ASFLAGS} --defsym HLE=1 -I core/common -I core/hle -I ${GEN} -I ${GEN}/hle -o ${.TARGET} core/hle/${s}
.endfor
.for s in ${LLE_SRCS}
OBJS_lle+=	${B}/lle/${s:.s=.o}
${B}/lle/${s:.s=.o}: core/lle/${s} core/lle/lle.inc ${INCS} ${GEN}/rsptab.inc ${GEN}/rdptab.inc
	@mkdir -p ${B}/lle
	${AS_lle} ${ASFLAGS} --defsym LLE=1 -I core/common -I core/lle -I ${GEN} -o ${.TARGET} core/lle/${s}
.endfor

# The DOS core (run by dos/O64.COM): the HLE sources again with --defsym
# DOS=1, plus every core/dos/*.s (drivers: sound, video).
DOS_SRCS!=	cd core/dos && ls *.s
OBJS_dos=	${B}/dos/rec_gen.o
${B}/dos/rec_gen.o: ${GEN}/hle/rec_gen.s ${INCS}
	@mkdir -p ${B}/dos
	${AS_hle} ${ASFLAGS} --defsym HLE=1 --defsym DOS=1 -I core/common -I core/dos -I ${GEN} -I ${GEN}/hle -o ${.TARGET} ${GEN}/hle/rec_gen.s
.for s in ${COMMON_SRCS}
OBJS_dos+=	${B}/dos/common_${s:.s=.o}
${B}/dos/common_${s:.s=.o}: core/common/${s} ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/dos
	${AS_hle} ${ASFLAGS} --defsym HLE=1 --defsym DOS=1 -I core/common -I core/dos -I ${GEN} -I ${GEN}/hle -o ${.TARGET} core/common/${s}
.endfor
.for s in ${HLE_SRCS}
OBJS_dos+=	${B}/dos/${s:.s=.o}
${B}/dos/${s:.s=.o}: core/hle/${s} ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/dos
	${AS_hle} ${ASFLAGS} --defsym HLE=1 --defsym DOS=1 -I core/common -I core/hle -I core/dos -I ${GEN} -I ${GEN}/hle -o ${.TARGET} core/hle/${s}
.endfor
.for s in ${DOS_SRCS}
OBJS_dos+=	${B}/dos/dos_${s:.s=.o}
${B}/dos/dos_${s:.s=.o}: core/dos/${s} core/dos/dos.inc core/dos/voodoo.inc ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/dos
	${AS_hle} ${ASFLAGS} --defsym HLE=1 --defsym DOS=1 -I core/common -I core/hle -I core/dos -I ${GEN} -I ${GEN}/hle -o ${.TARGET} core/dos/${s}
.endfor

${B}/optn64-core-dos: ${OBJS_dos} core/common/core.ld
	${LD} ${CORE_LDFLAGS} -o ${.TARGET} ${OBJS_dos}

${B}/optn64-core: ${OBJS_hle} core/common/core.ld
	${LD} ${CORE_LDFLAGS} -o ${.TARGET} ${OBJS_hle}

${B}/optn64-core-lle: ${OBJS_lle} core/common/core.ld
	${LD} ${CORE_LDFLAGS} -o ${.TARGET} ${OBJS_lle}

${B}/optn64-gfxreplay: ${OBJS_hle}
	${LD} ${CORE_LDFLAGS} -e replay_start -o ${.TARGET} ${OBJS_hle}

${B}/optn64: shim/shim.c ${GEN}/layout.h
	${CC} ${CFLAGS} -I ${GEN} -DCORE_NAME='"optn64-core"' -o ${.TARGET} shim/shim.c ${SDL_LIBS}

${B}/optn64-lle: shim/shim.c ${GEN}/layout.h
	${CC} ${CFLAGS} -I ${GEN} -DCORE_NAME='"optn64-core-lle"' -o ${.TARGET} shim/shim.c ${SDL_LIBS}

clean:
	rm -rf build

.PHONY: all clean
