# alref: angrylion-rdp-plus as a host reference (needs ~/ref/angrylion-rdp-plus)
AL?=	${HOME}/ref/angrylion-rdp-plus/src/core
alref: alref.c glue.c
	echo '#define GIT_VERSION "ref"' > version.h
	cc -O2 -w -I. -I${AL} -c glue.c -o glue.o
	c++ -O2 -w -I${AL} -c ${AL}/parallel.cpp -o parallel.o
	cc -O2 -w -I${AL} -c alref.c -o alref.o
	c++ -o alref alref.o glue.o parallel.o -lpthread
