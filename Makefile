# optn64 -- BSD make (bmake / FreeBSD make).
#
#   make              release build  -> build/release/{optn64,optn64-core}
#   make DEBUG=1      debug build    -> build/debug/...
#   make clean

DEBUG?=		0
AS=		as --32
LD=		ld.lld
CC=		cc
PYTHON?=	python3
SDL_CFLAGS!=	pkg-config --cflags sdl3
SDL_LIBS!=	pkg-config --libs sdl3

CFLAGS=		-std=c23 -Wall -Wextra -Wpedantic ${SDL_CFLAGS}
ASFLAGS=
CORE_LDFLAGS=	-m elf_i386_fbsd -static --no-pie -z noexecstack

CORE_SRCS=	main.s plat.s link.s rom.s

.if ${DEBUG} != 0
B=		build/debug
ASFLAGS+=	--defsym DEBUG=1 -g
CFLAGS+=	-DOPTN64_DEBUG -g -O1
CORE_SRCS+=	debug.s
.else
B=		build/release
CFLAGS+=	-O2 -DNDEBUG
CORE_LDFLAGS+=	-s
.endif

GEN=		${B}/gen
CORE_OBJS=	${CORE_SRCS:%.s=${B}/core/%.o}
CORE_INCS=	core/defs.inc ${GEN}/layout.inc

all: ${B}/optn64 ${B}/optn64-core

${GEN}/layout.h ${GEN}/layout.inc: tools/layout.def tools/genlayout.py
	@mkdir -p ${GEN}
	${PYTHON} tools/genlayout.py tools/layout.def ${GEN}/layout.h ${GEN}/layout.inc

.for s in ${CORE_SRCS}
${B}/core/${s:.s=.o}: core/${s} ${CORE_INCS}
	@mkdir -p ${B}/core
	${AS} ${ASFLAGS} -I core -I ${GEN} -o ${.TARGET} core/${s}
.endfor

${B}/optn64-core: ${CORE_OBJS}
	${LD} ${CORE_LDFLAGS} -o ${.TARGET} ${CORE_OBJS}

${B}/optn64: shim/shim.c ${GEN}/layout.h
	${CC} ${CFLAGS} -I ${GEN} -o ${.TARGET} shim/shim.c ${SDL_LIBS}

clean:
	rm -rf build

.PHONY: all clean
