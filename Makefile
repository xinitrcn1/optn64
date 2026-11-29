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
AS=		as --32 -march=i686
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
HLE_SRCS=	${HLE_EMU} unit.s opt.s rsp.s rdp.s raster.s gfx.s audio.s jpeg.s
LLE_SRCS=	rsp.s
# until the LLE core has its own, it borrows the HLE core's CPU, memory map,
# RCP registers, boot and save chips, and draws DP lists with the HLE RDP
LLE_BORROW=	${HLE_EMU} rdp.s raster.s

.if ${DEBUG} != 0
B=		build/debug
ASFLAGS+=	--defsym DEBUG=1 -g
CFLAGS+=	-DOPTN64_DEBUG -g -O1
COMMON_SRCS+=	debug.s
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

all: ${B}/optn64 ${B}/optn64-lle ${B}/optn64-core ${B}/optn64-core-lle ${EXTRA}

${GEN}/layout.h ${GEN}/layout.inc: tools/layout.def tools/genlayout.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genlayout.py tools/layout.def ${GEN}/layout.h ${GEN}/layout.inc

# Each core assembles the common sources itself (--defsym HLE / LLE), with
# its own generated recompiler.
.for f in hle lle
F_${f}=		${f:S/hle/HLE/:S/lle/LLE/}
${GEN}/${f}/rec_gen.s ${GEN}/${f}/rec_kinds.inc: tools/mips.spec tools/genrec.py
	@mkdir -p ${GEN}/${f}
	${PYTHON} tools/genrec.py tools/mips.spec ${GEN}/${f} ${AS} ${GENAS} --defsym ${F_${f}}=1

${B}/${f}/rec_gen.o: ${GEN}/${f}/rec_gen.s ${INCS}
	@mkdir -p ${B}/${f}
	${AS} ${ASFLAGS} --defsym ${F_${f}}=1 -I core/common -I ${GEN} -I ${GEN}/${f} -o ${.TARGET} ${GEN}/${f}/rec_gen.s

OBJS_${f}=	${B}/${f}/rec_gen.o
.for s in ${COMMON_SRCS}
OBJS_${f}+=	${B}/${f}/common_${s:.s=.o}
${B}/${f}/common_${s:.s=.o}: core/common/${s} ${INCS} ${GEN}/${f}/rec_kinds.inc
	@mkdir -p ${B}/${f}
	${AS} ${ASFLAGS} --defsym ${F_${f}}=1 -I core/common -I ${GEN} -I ${GEN}/${f} -o ${.TARGET} core/common/${s}
.endfor
.endfor

.for s in ${HLE_SRCS}
OBJS_hle+=	${B}/hle/${s:.s=.o}
${B}/hle/${s:.s=.o}: core/hle/${s} ${INCS} ${GEN}/hle/rec_kinds.inc
	@mkdir -p ${B}/hle
	${AS} ${ASFLAGS} --defsym HLE=1 -I core/common -I core/hle -I ${GEN} -I ${GEN}/hle -o ${.TARGET} core/hle/${s}
.endfor
.for s in ${LLE_SRCS}
OBJS_lle+=	${B}/lle/${s:.s=.o}
${B}/lle/${s:.s=.o}: core/lle/${s} ${INCS} ${GEN}/lle/rec_kinds.inc
	@mkdir -p ${B}/lle
	${AS} ${ASFLAGS} --defsym LLE=1 -I core/common -I core/lle -I ${GEN} -I ${GEN}/lle -o ${.TARGET} core/lle/${s}
.endfor
.for s in ${LLE_BORROW}
OBJS_lle+=	${B}/lle/hle_${s:.s=.o}
${B}/lle/hle_${s:.s=.o}: core/hle/${s} ${INCS} ${GEN}/lle/rec_kinds.inc
	@mkdir -p ${B}/lle
	${AS} ${ASFLAGS} --defsym LLE=1 -I core/common -I core/hle -I ${GEN} -I ${GEN}/lle -o ${.TARGET} core/hle/${s}
.endfor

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
