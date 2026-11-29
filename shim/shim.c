/*
 * optn64 shim: the amd64 SDL3 front end.
 *
 * It owns the window, audio device and input, and runs the i386 core
 * (optn64-core) as a child process.  Both share one mapping (layout in
 * tools/layout.def) and talk over a socketpair with one-byte messages.
 *
 * Release builds accept exactly one argument: the path to a game.
 * Debug builds (-DOPTN64_DEBUG) also accept the options in usage().
 */
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "layout.h"

extern char **environ;

#define H32(off) (*(volatile uint32_t *)(shm + (off)))
#define HS32(off) (*(volatile int32_t *)(shm + (off)))

static uint8_t *shm;
static int sock = -1;
static pid_t core_pid = -1;

#ifdef OPTN64_DEBUG
static struct {
	bool headless;
	long frames;     /* stop after this many frames, 0 = never */
	const char *dump;/* directory for PPM dumps */
	long every;      /* dump every Nth frame */
	bool nopace;     /* do not throttle to VI rate */
	uint32_t flags;  /* passed to the core in H_DEBUG */
} dbg = { .every = 1 };

static void usage(void)
{
	fprintf(stderr,
	    "usage: optn64 [--headless] [--frames N] [--dump DIR] [--every N]\n"
	    "              [--nopace] [--trace HEXFLAGS] game.n64\n");
	exit(2);
}

static void dump_frame(uint32_t n, const uint8_t *fb, uint32_t w, uint32_t h)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/f%06u.ppm", dbg.dump, n);
	FILE *f = fopen(path, "wb");
	if (!f) {
		perror(path);
		return;
	}
	fprintf(f, "P6\n%u %u\n255\n", w, h);
	for (uint32_t i = 0; i < w * h; i++) {
		const uint8_t *p = fb + i * 4; /* XRGB8888 little-endian: B G R X */
		uint8_t rgb[3] = { p[2], p[1], p[0] };
		fwrite(rgb, 1, 3, f);
	}
	fclose(f);
}
#endif

[[noreturn]] static void die(const char *what)
{
	fprintf(stderr, "optn64: %s: %s\n", what, strerror(errno));
	exit(1);
}

/* Path of the core binary: next to our own executable. */
static char *core_path(void)
{
	static char buf[1024];
	int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1 };
	size_t len = sizeof buf;
	if (sysctl(mib, 4, buf, &len, nullptr, 0) != 0)
		die("sysctl");
	char *slash = strrchr(buf, '/');
	if (!slash || (size_t)(slash - buf) + sizeof "/optn64-core" > sizeof buf)
		die("core path");
	strcpy(slash, "/optn64-core");
	return buf;
}

static void spawn_core(const char *rom)
{
	int shmfd = shm_open(SHM_ANON, O_RDWR, 0600);
	if (shmfd < 0)
		die("shm_open");
	if (ftruncate(shmfd, SHM_SIZE) != 0)
		die("ftruncate");
	shm = mmap(nullptr, SHM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, shmfd, 0);
	if (shm == MAP_FAILED)
		die("mmap");
	H32(H_MAGIC) = SHM_MAGIC;
	H32(H_VERSION) = SHM_VERSION;
#ifdef OPTN64_DEBUG
	H32(H_DEBUG) = dbg.flags;
#endif

	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0)
		die("socketpair");
	sock = sv[0];

	/* Move the child's fds out of the way before dup2'ing onto 3 and 4. */
	int cshm = fcntl(shmfd, F_DUPFD_CLOEXEC, 16);
	int csock = fcntl(sv[1], F_DUPFD_CLOEXEC, 16);
	if (cshm < 0 || csock < 0)
		die("fcntl");
	close(shmfd);
	close(sv[1]);

	posix_spawn_file_actions_t fa;
	posix_spawn_file_actions_init(&fa);
	posix_spawn_file_actions_adddup2(&fa, cshm, SHM_FD);
	posix_spawn_file_actions_adddup2(&fa, csock, SOCK_FD);
	char *path = core_path();
	char *argv[] = { "optn64-core", (char *)rom, nullptr };
	int e = posix_spawn(&core_pid, path, &fa, nullptr, argv, environ);
	if (e != 0) {
		errno = e;
		die(path);
	}
	posix_spawn_file_actions_destroy(&fa);
	close(cshm);
	close(csock);
}

/* Read one message.  Returns -1 on EOF; blocks only if `wait` is set. */
static int recv_msg(uint8_t msg[2], bool wait)
{
	struct pollfd p = { .fd = sock, .events = POLLIN };
	if (poll(&p, 1, wait ? -1 : 0) <= 0)
		return 0;
	ssize_t n = read(sock, msg, 1);
	if (n <= 0)
		return -1;
	if (msg[0] == MSG_FRAME || msg[0] == MSG_QUIT) {
		if (read(sock, msg + 1, 1) != 1)
			return -1;
	}
	return 1;
}

static void send_msg(uint8_t m)
{
	if (write(sock, &m, 1) != 1 && errno != EPIPE)
		die("write");
}

/* Keyboard map, see docs/controls.md. */
static const struct { SDL_Scancode sc; uint32_t bit; } keymap[] = {
	{ SDL_SCANCODE_X, BTN_A },       { SDL_SCANCODE_C, BTN_B },
	{ SDL_SCANCODE_Z, BTN_Z },       { SDL_SCANCODE_RETURN, BTN_START },
	{ SDL_SCANCODE_Q, BTN_L },       { SDL_SCANCODE_E, BTN_R },
	{ SDL_SCANCODE_I, BTN_CU },      { SDL_SCANCODE_K, BTN_CD },
	{ SDL_SCANCODE_J, BTN_CL },      { SDL_SCANCODE_L, BTN_CR },
	{ SDL_SCANCODE_T, BTN_DU },      { SDL_SCANCODE_G, BTN_DD },
	{ SDL_SCANCODE_F, BTN_DL },      { SDL_SCANCODE_H, BTN_DR },
};

static void poll_input(SDL_Gamepad *pad)
{
	const bool *ks = SDL_GetKeyboardState(nullptr);
	uint32_t b = 0;
	for (size_t i = 0; i < sizeof keymap / sizeof keymap[0]; i++)
		if (ks[keymap[i].sc])
			b |= keymap[i].bit;
	int sx = 0, sy = 0;
	if (ks[SDL_SCANCODE_LEFT]) sx -= 80;
	if (ks[SDL_SCANCODE_RIGHT]) sx += 80;
	if (ks[SDL_SCANCODE_UP]) sy += 80;
	if (ks[SDL_SCANCODE_DOWN]) sy -= 80;
	if (pad) {
		static const struct { SDL_GamepadButton gb; uint32_t bit; } pm[] = {
			{ SDL_GAMEPAD_BUTTON_SOUTH, BTN_A },
			{ SDL_GAMEPAD_BUTTON_WEST, BTN_B },
			{ SDL_GAMEPAD_BUTTON_START, BTN_START },
			{ SDL_GAMEPAD_BUTTON_LEFT_SHOULDER, BTN_L },
			{ SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER, BTN_R },
			{ SDL_GAMEPAD_BUTTON_DPAD_UP, BTN_DU },
			{ SDL_GAMEPAD_BUTTON_DPAD_DOWN, BTN_DD },
			{ SDL_GAMEPAD_BUTTON_DPAD_LEFT, BTN_DL },
			{ SDL_GAMEPAD_BUTTON_DPAD_RIGHT, BTN_DR },
		};
		for (size_t i = 0; i < sizeof pm / sizeof pm[0]; i++)
			if (SDL_GetGamepadButton(pad, pm[i].gb))
				b |= pm[i].bit;
		if (SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFT_TRIGGER) > 16000)
			b |= BTN_Z;
		int rx = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTX);
		int ry = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_RIGHTY);
		if (rx < -16000) b |= BTN_CL;
		if (rx > 16000) b |= BTN_CR;
		if (ry < -16000) b |= BTN_CU;
		if (ry > 16000) b |= BTN_CD;
		int lx = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTX);
		int ly = SDL_GetGamepadAxis(pad, SDL_GAMEPAD_AXIS_LEFTY);
		if (lx > 4000 || lx < -4000) sx = lx * 80 / 32767;
		if (ly > 4000 || ly < -4000) sy = -ly * 80 / 32767;
	}
	H32(H_BUTTONS) = b;
	HS32(H_STICK_X) = sx;
	HS32(H_STICK_Y) = sy;
}

int main(int argc, char **argv)
{
	const char *rom = nullptr;
#ifdef OPTN64_DEBUG
	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];
		if (!strcmp(a, "--headless")) dbg.headless = true;
		else if (!strcmp(a, "--nopace")) dbg.nopace = true;
		else if (!strcmp(a, "--frames") && i + 1 < argc) dbg.frames = atol(argv[++i]);
		else if (!strcmp(a, "--dump") && i + 1 < argc) dbg.dump = argv[++i];
		else if (!strcmp(a, "--every") && i + 1 < argc) dbg.every = atol(argv[++i]);
		else if (!strcmp(a, "--trace") && i + 1 < argc) dbg.flags = (uint32_t)strtoul(argv[++i], nullptr, 16);
		else if (a[0] == '-') usage();
		else if (!rom) rom = a;
		else usage();
	}
	if (!rom)
		usage();
	if (dbg.every < 1)
		dbg.every = 1;
	if (dbg.headless)
		SDL_SetHint(SDL_HINT_VIDEO_DRIVER, "dummy");
#else
	if (argc != 2) {
		fprintf(stderr, "usage: optn64 game.n64\n");
		return 2;
	}
	rom = argv[1];
#endif
	signal(SIGPIPE, SIG_IGN);
	spawn_core(rom);

	if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD)) {
		fprintf(stderr, "optn64: SDL_Init: %s\n", SDL_GetError());
		kill(core_pid, SIGKILL);
		return 1;
	}
	SDL_Window *win = nullptr;
	SDL_Renderer *ren = nullptr;
	if (!SDL_CreateWindowAndRenderer("optn64", 960, 720, SDL_WINDOW_RESIZABLE, &win, &ren)) {
		fprintf(stderr, "optn64: window: %s\n", SDL_GetError());
		kill(core_pid, SIGKILL);
		return 1;
	}
	SDL_SetRenderLogicalPresentation(ren, 640, 480, SDL_LOGICAL_PRESENTATION_LETTERBOX);
	SDL_Texture *tex = nullptr;
	uint32_t tw = 0, th = 0;
	SDL_Gamepad *pad = nullptr;

	int status = 0;
	uint64_t next = SDL_GetTicksNS();
	bool running = true;
	while (running) {
		SDL_Event ev;
		while (SDL_PollEvent(&ev)) {
			if (ev.type == SDL_EVENT_QUIT) {
				running = false;
			} else if (ev.type == SDL_EVENT_GAMEPAD_ADDED && !pad) {
				pad = SDL_OpenGamepad(ev.gdevice.which);
			} else if (ev.type == SDL_EVENT_GAMEPAD_REMOVED && pad &&
			    SDL_GetGamepadID(pad) == ev.gdevice.which) {
				SDL_CloseGamepad(pad);
				pad = nullptr;
			}
		}
		if (!running)
			break;
		poll_input(pad);

		uint8_t msg[2];
		int r = recv_msg(msg, false);
		if (r == 0) {
			struct pollfd p = { .fd = sock, .events = POLLIN };
			poll(&p, 1, 2); /* idle until the core speaks or 2 ms pass */
			continue;
		}
		if (r < 0) {
			fprintf(stderr, "optn64: core exited unexpectedly\n");
			status = 1;
			break;
		}
		if (msg[0] == MSG_QUIT) {
			status = msg[1];
			break;
		}
		if (msg[0] != MSG_FRAME)
			continue;

		uint32_t w = H32(H_FB_W), h = H32(H_FB_H);
		if (w == 0 || h == 0 || w > FB_MAX_W || h > FB_MAX_H) {
			send_msg(MSG_ACK);
			continue;
		}
		const uint8_t *fb = shm + (msg[1] ? FB_OFF1 : FB_OFF0);
		[[maybe_unused]] uint32_t n = H32(H_FRAME);
#ifdef OPTN64_DEBUG
		if (dbg.dump && n % (uint32_t)dbg.every == 0)
			dump_frame(n, fb, w, h);
#endif
		if (!tex || w != tw || h != th) {
			if (tex)
				SDL_DestroyTexture(tex);
			tex = SDL_CreateTexture(ren, SDL_PIXELFORMAT_XRGB8888,
			    SDL_TEXTUREACCESS_STREAMING, (int)w, (int)h);
			SDL_SetTextureScaleMode(tex, SDL_SCALEMODE_NEAREST);
			tw = w;
			th = h;
		}
		SDL_UpdateTexture(tex, nullptr, fb, (int)(w * 4));
		SDL_RenderClear(ren);
		SDL_RenderTexture(ren, tex, nullptr, nullptr);
		SDL_RenderPresent(ren);

		uint32_t hz = H32(H_VI_HZ);
		if (hz < 10 || hz > 120)
			hz = 60;
		next += 1000000000ull / hz;
		uint64_t now = SDL_GetTicksNS();
#ifdef OPTN64_DEBUG
		if (dbg.nopace || dbg.headless)
			next = now;
#endif
		if (next > now)
			SDL_DelayPrecise(next - now);
		else if (now - next > 100000000ull)
			next = now; /* fell behind by >100 ms: resync */
		send_msg(MSG_ACK);
#ifdef OPTN64_DEBUG
		if (dbg.frames && n + 1 >= (uint32_t)dbg.frames)
			break;
#endif
	}

	send_msg(MSG_EXIT);
	int ws;
	for (int i = 0; i < 50; i++) {
		if (waitpid(core_pid, &ws, WNOHANG) == core_pid)
			goto reaped;
		SDL_Delay(10);
	}
	kill(core_pid, SIGKILL);
	waitpid(core_pid, &ws, 0);
reaped:
	if (pad)
		SDL_CloseGamepad(pad);
	SDL_Quit();
	return status;
}
