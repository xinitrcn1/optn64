# optn64 -- BSD make (bmake / FreeBSD make).
#
#   make              release build  -> build/release/{optn64,optn64-core}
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
CORE_LDFLAGS=	-m elf_i386_fbsd -static --no-pie -z noexecstack -T core/core.ld

CORE_SRCS=	main.s plat.s link.s rom.s boot.s mem.s rcp.s cpu.s unit.s opt.s ops.s rdp.s raster.s gfx.s flash.s eeprom.s audio.s jpeg.s

.if ${DEBUG} != 0
B=		build/debug
ASFLAGS+=	--defsym DEBUG=1 -g
CFLAGS+=	-DOPTN64_DEBUG -g -O1
CORE_SRCS+=	debug.s replay.s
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

GEN=		${B}/gen
CORE_OBJS=	${CORE_SRCS:%.s=${B}/core/%.o} ${B}/core/rec_gen.o
CORE_INCS=	core/defs.inc core/rdp.inc ${GEN}/layout.inc ${GEN}/rec_kinds.inc

all: ${B}/optn64 ${B}/optn64-core ${EXTRA}

${GEN}/layout.h ${GEN}/layout.inc: tools/layout.def tools/genlayout.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genlayout.py tools/layout.def ${GEN}/layout.h ${GEN}/layout.inc

${GEN}/rec_gen.s ${GEN}/rec_kinds.inc: tools/mips.spec tools/genrec.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genrec.py tools/mips.spec ${GEN} ${AS} ${GENAS}

${B}/core/rec_gen.o: ${GEN}/rec_gen.s ${CORE_INCS}
	@mkdir -p ${B}/core
	${AS} ${ASFLAGS} -I core -I ${GEN} -o ${.TARGET} ${GEN}/rec_gen.s

.for s in ${CORE_SRCS}
${B}/core/${s:.s=.o}: core/${s} ${CORE_INCS}
	@mkdir -p ${B}/core
	${AS} ${ASFLAGS} -I core -I ${GEN} -o ${.TARGET} core/${s}
.endfor

${B}/optn64-core: ${CORE_OBJS} core/core.ld
	${LD} ${CORE_LDFLAGS} -o ${.TARGET} ${CORE_OBJS}

${B}/optn64-gfxreplay: ${CORE_OBJS}
	${LD} ${CORE_LDFLAGS} -e replay_start -o ${.TARGET} ${CORE_OBJS}

${B}/optn64: shim/shim.c ${GEN}/layout.h
	${CC} ${CFLAGS} -I ${GEN} -o ${.TARGET} shim/shim.c ${SDL_LIBS}

clean:
	rm -rf build

.PHONY: all clean
