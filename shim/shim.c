/*
 * optn64 shim: the amd64 SDL3 front end.
 *
 * It owns the window, audio device, input and the ROM file, and runs the
 * i386 core (optn64-core) as a child process.  The two talk only through a
 * socketpair on the core's fd 3 with framed messages (docs/ipc.md), so the
 * core needs no system calls beyond read, write and exit.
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
#include <sys/socket.h>
#include <libgen.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "layout.h"

extern char **environ;

static int sock = -1;
static pid_t core_pid = -1;

static bool send_msg(uint8_t tag, const void *payload, uint32_t len);

#ifdef OPTN64_DEBUG
static struct {
	bool headless;
	long frames;     /* stop after this many frames, 0 = never */
	const char *dump;/* directory for PPM dumps */
	long every;      /* dump every Nth frame */
	bool nopace;     /* do not throttle to the VI rate */
	long state_at[16]; /* request a state dump after these frames */
	int nstate;
	long dl_at;      /* log the display list of the task after this frame */
	long gfx_at;     /* capture the inputs of the graphics tasks after this frame */
	bool ctl;        /* interactive control on stdin */
	long ctl_run;    /* frames left before the next command */
	uint32_t ctl_hold, ctl_tap; /* held word, and a word held for ctl_run frames */
	struct { uint32_t at, word, len; } press[1024];
	int npress;
} dbg = { .every = 0 };

/* Scripted input: OR in the controller words scheduled for frame n. */
static uint32_t scripted(uint32_t n, uint32_t word)
{
	for (int i = 0; i < dbg.npress; i++)
		if (n >= dbg.press[i].at && n < dbg.press[i].at + dbg.press[i].len)
			word |= dbg.press[i].word;
	return word;
}

static void usage(void)
{
	fprintf(stderr,
	    "usage: optn64 [--headless] [--frames N] [--dump DIR] [--every N]\n"
	    "              [--nopace] [--press FRAME:HEXWORD[:LEN]]... [--state-at N]\n"
	    "  --dump DIR is where captures go; frames are written only with --every N\n"
	    "              [--dl-at N] [--gfx-at N] [--ctl]\n"
	    "  --ctl reads commands on stdin between frames (emulation waits):\n"
	    "    run N | hold HEX | tap HEX N | mash HEX LEN GAP COUNT | src FILE |\n"
	    "    poke ADDR HEXBYTES |\n"
	    "    shot FILE.ppm | state | dl | gfx | quit\n"
	    "              game.n64\n"
	    "  --press holds controller word bits (layout.def BTN_* << 16) for LEN\n"
	    "  frames (default 5) starting at FRAME\n");
	exit(2);
}

static void write_ppm(const char *path, const uint8_t *fb, uint32_t w, uint32_t h)
{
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

static void dump_frame(uint32_t n, const uint8_t *fb, uint32_t w, uint32_t h)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/f%06u.ppm", dbg.dump, n);
	write_ppm(path, fb, w, h);
}

/* --ctl: read commands until one lets frames run; returns false on quit */
static uint8_t *ctl_fb;
static uint32_t ctl_w, ctl_h;
static struct { long n, len, gap; uint32_t word; int phase; } mash;
static FILE *ctl_src;
static bool ctl_wait(uint32_t frame)
{
	char line[1100];
	while (dbg.ctl_run <= 0) {
		if (mash.n > 0) {		/* mash: tap for len, release for gap */
			if (mash.phase == 0) {
				dbg.ctl_tap = mash.word;
				dbg.ctl_run = mash.len;
				mash.phase = 1;
			} else {
				dbg.ctl_tap = 0;
				dbg.ctl_run = mash.gap;
				mash.phase = 0;
				mash.n--;
			}
			continue;
		}
		if (ctl_src) {			/* src FILE: commands from a file first */
			if (!fgets(line, sizeof line, ctl_src)) {
				fclose(ctl_src);
				ctl_src = nullptr;
				continue;
			}
		} else {
			printf("ready %u\n", frame);
			fflush(stdout);
			if (!fgets(line, sizeof line, stdin))
				return false;
		}
		char cmd[16], arg[1024] = "";
		unsigned long n = 0, word = 0;
		if (sscanf(line, "%15s %1023s", cmd, arg) < 1)
			continue;
		if (!strcmp(cmd, "run")) {
			dbg.ctl_run = atol(arg);
			dbg.ctl_tap = 0;
		} else if (!strcmp(cmd, "hold")) {
			dbg.ctl_hold = (uint32_t)strtoul(arg, nullptr, 16);
		} else if (!strcmp(cmd, "tap") && sscanf(line, "%*s %lx %lu", &word, &n) == 2) {
			dbg.ctl_tap = (uint32_t)word;
			dbg.ctl_run = (long)n;
		} else if (!strcmp(cmd, "shot") && arg[0] && ctl_fb) {
			write_ppm(arg, ctl_fb, ctl_w, ctl_h);
			printf("wrote %s\n", arg);
		} else if (!strcmp(cmd, "state")) {
			send_msg(MSG_DBGREQ, &(uint32_t){ 1 }, 4);
			printf("state requested\n");
		} else if (!strcmp(cmd, "dl")) {
			send_msg(MSG_DBGREQ, &(uint32_t){ 2 }, 4);
			printf("display list trace requested\n");
		} else if (!strcmp(cmd, "gfx")) {
			send_msg(MSG_DBGREQ, &(uint32_t){ 3 }, 4);
			printf("graphics capture requested\n");
		} else if (!strcmp(cmd, "poke") && sscanf(line, "%*s %lx", &word) == 1) {
			/* poke ADDR HEXBYTES: write guest bytes at ADDR (KSEG0 or physical) */
			char hex[1024] = "";
			sscanf(line, "%*s %*s %1023s", hex);
			for (size_t k = 0; hex[k] && hex[k + 1]; k += 2) {
				char b[3] = { hex[k], hex[k + 1], 0 };
				uint32_t req[3] = { 4, (uint32_t)word + (uint32_t)(k / 2),
						    (uint32_t)strtoul(b, nullptr, 16) };
				send_msg(MSG_DBGREQ, req, sizeof req);
			}
		} else if (cmd[0] == '#') {
			continue;
		} else if (!strcmp(cmd, "mash")) {
			unsigned long len = 3, gap = 47, cnt = 1;
			if (sscanf(line, "%*s %lx %lu %lu %lu", &word, &len, &gap, &cnt) >= 1) {
				mash.word = (uint32_t)word;
				mash.len = (long)len;
				mash.gap = (long)gap;
				mash.n = (long)cnt;
				mash.phase = 0;
			}
		} else if (!strcmp(cmd, "src") && arg[0]) {
			ctl_src = fopen(arg, "r");
			if (!ctl_src)
				printf("cannot open %s\n", arg);
		} else if (!strcmp(cmd, "quit")) {
			return false;
		} else {
			printf("? %s", line);
		}
	}
	return true;
}
#endif

[[noreturn]] static void die(const char *what)
{
	fprintf(stderr, "optn64: %s: %s\n", what, strerror(errno));
	if (core_pid > 0)
		kill(core_pid, SIGKILL);
	exit(1);
}

/* The core this shim runs: optn64-core (HLE) or optn64-core-lle (LLE). */
#ifndef CORE_NAME
#define CORE_NAME "optn64-core"
#endif

/* Path of the core binary: next to our own executable. */
static char *core_path(void)
{
	static char buf[1024];
	int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1 };
	size_t len = sizeof buf;
	if (sysctl(mib, 4, buf, &len, nullptr, 0) != 0)
		die("sysctl");
	char *slash = strrchr(buf, '/');
	if (!slash || (size_t)(slash - buf) + sizeof "/" CORE_NAME > sizeof buf)
		die("core path");
	strcpy(slash, "/" CORE_NAME);
	return buf;
}

static void spawn_core(void)
{
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) != 0)
		die("socketpair");
	sock = sv[0];
	posix_spawn_file_actions_t fa;
	posix_spawn_file_actions_init(&fa);
	posix_spawn_file_actions_adddup2(&fa, sv[1], LINK_FD);
	char *path = core_path();
	char *argv[] = { CORE_NAME, nullptr };
	int e = posix_spawn(&core_pid, path, &fa, nullptr, argv, environ);
	if (e != 0) {
		errno = e;
		die(path);
	}
	posix_spawn_file_actions_destroy(&fa);
	close(sv[1]);
}

static bool read_full(void *buf, size_t len)
{
	uint8_t *p = buf;
	while (len) {
		ssize_t n = read(sock, p, len);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return false;
		p += n;
		len -= (size_t)n;
	}
	return true;
}

static bool write_full(const void *buf, size_t len)
{
	const uint8_t *p = buf;
	while (len) {
		ssize_t n = write(sock, p, len);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return false;
		p += n;
		len -= (size_t)n;
	}
	return true;
}

static bool send_msg(uint8_t tag, const void *payload, uint32_t len)
{
	uint8_t hdr[MSG_HDR] = { tag };
	memcpy(hdr + 4, &len, 4);
	return write_full(hdr, sizeof hdr) && (len == 0 || write_full(payload, len));
}

static void send_rom(const char *path)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		die(path);
	struct stat st;
	if (fstat(fd, &st) != 0)
		die(path);
	if (st.st_size <= 0 || st.st_size > ROM_MAX) {
		fprintf(stderr, "optn64: %s: not a cartridge image\n", path);
		exit(1);
	}
	uint32_t len = (uint32_t)st.st_size;
	uint8_t *buf = malloc(len);
	if (!buf)
		die("malloc");
	for (uint32_t got = 0; got < len;) {
		ssize_t n = read(fd, buf + got, len - got);
		if (n <= 0)
			die(path);
		got += (uint32_t)n;
	}
	close(fd);
	if (!send_msg(MSG_ROM, buf, len))
		die("send rom");
	free(buf);
}

/* Save data: $HOME/.optn64/<rom file name>.fla (128 KiB FlashRAM) and
 * .eep (EEPROM), written atomically whenever the core sends an image. */
static char save_path[1024], eep_path[1024];

static void save_init(const char *rom)
{
	const char *home = getenv("HOME");
	char tmp[1024];
	if (!home || !*home)
		return;
	snprintf(tmp, sizeof tmp, "%s", rom);
	snprintf(save_path, sizeof save_path, "%s/.optn64", home);
	mkdir(save_path, 0755);
	snprintf(save_path, sizeof save_path, "%s/.optn64/%s.fla", home, basename(tmp));
	snprintf(eep_path, sizeof eep_path, "%s/.optn64/%s.eep", home, basename(tmp));
	static uint8_t img[FLASH_BYTES];
	FILE *f = fopen(save_path, "rb");
	if (f) {
		if (fread(img, 1, FLASH_BYTES, f) == FLASH_BYTES && !send_msg(MSG_FLASH, img, FLASH_BYTES))
			die("send save");
		fclose(f);
	}
	f = fopen(eep_path, "rb");
	if (f) {
		if (fread(img, 1, EEPROM_BYTES, f) == EEPROM_BYTES && !send_msg(MSG_EEPROM, img, EEPROM_BYTES))
			die("send save");
		fclose(f);
	}
}

static void save_write(const char *path, const uint8_t *img, uint32_t len)
{
	if (!path[0])
		return;
	char tmp[1100];
	snprintf(tmp, sizeof tmp, "%s.tmp", path);
	FILE *f = fopen(tmp, "wb");
	if (!f)
		return;
	bool ok = fwrite(img, 1, len, f) == len;
	ok = fclose(f) == 0 && ok;
	if (ok)
		rename(tmp, path);
	else
		unlink(tmp);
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

/* Controller word in PIF format: buttons << 16 | stick x << 8 | stick y. */
static uint32_t read_input(SDL_Gamepad *pad)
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
	return b << 16 | (uint32_t)(uint8_t)sx << 8 | (uint8_t)sy;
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
		else if (!strcmp(a, "--dl-at") && i + 1 < argc) dbg.dl_at = atol(argv[++i]);
		else if (!strcmp(a, "--gfx-at") && i + 1 < argc) dbg.gfx_at = atol(argv[++i]);
		else if (!strcmp(a, "--ctl")) dbg.ctl = true;
		else if (!strcmp(a, "--state-at") && i + 1 < argc && dbg.nstate < 16)
			dbg.state_at[dbg.nstate++] = atol(argv[++i]);
		else if (!strcmp(a, "--press") && i + 1 < argc && dbg.npress < 1024) {
			unsigned at, word, len = 5;
			if (sscanf(argv[++i], "%u:%x:%u", &at, &word, &len) < 2)
				usage();
			dbg.press[dbg.npress].at = at;
			dbg.press[dbg.npress].word = word;
			dbg.press[dbg.npress++].len = len;
		}
		else if (a[0] == '-') usage();
		else if (!rom) rom = a;
		else usage();
	}
	if (!rom)
		usage();
	if (dbg.every < 0)
		dbg.every = 0;
	if (dbg.headless) {
		SDL_SetHint(SDL_HINT_VIDEO_DRIVER, "dummy");
		SDL_SetHint(SDL_HINT_AUDIO_DRIVER, "dummy");
	}
#else
	if (argc != 2) {
		fprintf(stderr, "usage: optn64 game.n64\n");
		return 2;
	}
	rom = argv[1];
#endif
	signal(SIGPIPE, SIG_IGN);
	spawn_core();
	send_rom(rom);
	save_init(rom);

	if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMEPAD | SDL_INIT_AUDIO)) {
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
	uint32_t tw = 0, th = 0, vi_hz = 60, audio_hz = 0;
	SDL_AudioStream *astream = nullptr;
#ifdef OPTN64_DEBUG
	FILE *araw = nullptr;
#endif
	[[maybe_unused]] uint32_t frame = 0;
	SDL_Gamepad *pad = nullptr;
	uint8_t *payload = malloc(16 + 0x00800000); /* largest: a debug RDRAM dump */
	if (!payload)
		die("malloc");

	int status = 0;
	uint64_t next = SDL_GetTicksNS();
	bool running = send_msg(MSG_INPUT, &(uint32_t){ 0 }, 4);
	while (running) {
		SDL_Event ev;
		while (SDL_PollEvent(&ev)) {
			if (ev.type == SDL_EVENT_QUIT) {
				running = false;
#ifdef OPTN64_DEBUG
			} else if (ev.type == SDL_EVENT_KEY_DOWN && !ev.key.repeat &&
			    ev.key.scancode == SDL_SCANCODE_TAB) {
				dbg.nopace = !dbg.nopace; /* debug key: uncap the frame rate */
				SDL_SetWindowTitle(win, dbg.nopace ? "optn64 (uncapped)" : "optn64");
#endif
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

		struct pollfd p = { .fd = sock, .events = POLLIN };
		if (poll(&p, 1, 4) <= 0)
			continue;
		uint8_t hdr[MSG_HDR];
		uint32_t len;
		if (!read_full(hdr, sizeof hdr)) {
			fprintf(stderr, "optn64: core exited unexpectedly\n");
			status = 1;
			break;
		}
		memcpy(&len, hdr + 4, 4);
		if (len > 16 + 0x00800000 || !read_full(payload, len)) {
			fprintf(stderr, "optn64: bad message from core\n");
			status = 1;
			break;
		}

		if (hdr[0] == MSG_QUIT && len == 4) {
			memcpy(&status, payload, 4);
			if (status)
				fprintf(stderr, "optn64: core stopped (code %d)\n", status);
			break;
		}
		if (hdr[0] == MSG_FLASH && len == FLASH_BYTES) {
			save_write(save_path, payload, len);
			continue;
		}
		if (hdr[0] == MSG_EEPROM && len == EEPROM_BYTES) {
			save_write(eep_path, payload, len);
			continue;
		}
		if (hdr[0] == MSG_AUDIO) {
			/* s16 stereo, host order; drop when > 250 ms is queued */
			if (astream && SDL_GetAudioStreamQueued(astream) < (int)(audio_hz))
				SDL_PutAudioStreamData(astream, payload, (int)len);
#ifdef OPTN64_DEBUG
			if (dbg.dump) {
				if (!araw) {
					char path[1024];
					snprintf(path, sizeof path, "%s/audio.s16", dbg.dump);
					araw = fopen(path, "wb");
				}
				if (araw)
					fwrite(payload, 1, len, araw);
			}
#endif
			continue;
		}
		if (hdr[0] == MSG_RATE && len == 8) {
			uint32_t hz;
			memcpy(&hz, payload, 4);
			if (hz >= 4000 && hz <= 96000 && hz != audio_hz) {
				audio_hz = hz;
				if (astream)
					SDL_DestroyAudioStream(astream);
				SDL_AudioSpec spec = { SDL_AUDIO_S16, 2, (int)hz };
				astream = SDL_OpenAudioDeviceStream(SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK,
				    &spec, nullptr, nullptr);
				if (astream)
					SDL_ResumeAudioStreamDevice(astream);
#ifdef OPTN64_DEBUG
				fprintf(stderr, "optn64: audio %u Hz\n", hz);
#endif
			}
			memcpy(&vi_hz, payload + 4, 4);
			if (vi_hz < 10 || vi_hz > 120)
				vi_hz = 60;
			continue;
		}
#ifdef OPTN64_DEBUG
		if (hdr[0] == MSG_DBGDUMP && len >= 16) {
			char path[1024], name[17] = { 0 };
			memcpy(name, payload, 16);
			snprintf(path, sizeof path, "%s/s%06u_%s", dbg.dump ? dbg.dump : ".", frame, name);
			FILE *f = fopen(path, "wb");
			if (f) {
				fwrite(payload + 16, 1, len - 16, f);
				fclose(f);
			}
			fprintf(stderr, "optn64: wrote %s\n", path);
			continue;
		}
#endif
		if (hdr[0] != MSG_FRAME || len < 4)
			continue;

		uint16_t w, h;
		memcpy(&w, payload, 2);
		memcpy(&h, payload + 2, 2);
		if (w && h && w <= FB_MAX_W && h <= FB_MAX_H && len == 4u + w * h * 4u) {
			const uint8_t *fb = payload + 4;
#ifdef OPTN64_DEBUG
			if (dbg.dump && dbg.every && frame % (uint32_t)dbg.every == 0)
				dump_frame(frame, fb, w, h);
			if (dbg.ctl) {
				static uint8_t keep[FB_MAX_W * FB_MAX_H * 4];
				memcpy(keep, fb, (size_t)w * h * 4);
				ctl_fb = keep;
				ctl_w = w;
				ctl_h = h;
			}
#endif
			if (!tex || w != tw || h != th) {
				if (tex)
					SDL_DestroyTexture(tex);
				tex = SDL_CreateTexture(ren, SDL_PIXELFORMAT_XRGB8888,
				    SDL_TEXTUREACCESS_STREAMING, w, h);
				SDL_SetTextureScaleMode(tex, SDL_SCALEMODE_NEAREST);
				tw = w;
				th = h;
			}
			SDL_UpdateTexture(tex, nullptr, fb, w * 4);
			SDL_RenderClear(ren);
			SDL_RenderTexture(ren, tex, nullptr, nullptr);
			SDL_RenderPresent(ren);
		}
		frame++;

		next += 1000000000ull / vi_hz;
		uint64_t now = SDL_GetTicksNS();
#ifdef OPTN64_DEBUG
		if (dbg.nopace || dbg.headless)
			next = now;
#endif
		if (next > now)
			SDL_DelayPrecise(next - now);
		else if (now - next > 100000000ull)
			next = now; /* fell behind by >100 ms: resync */
		SDL_PumpEvents();
		uint32_t in = read_input(pad);
#ifdef OPTN64_DEBUG
		if (dbg.ctl) {
			if (!ctl_wait(frame))
				break;
			in |= dbg.ctl_hold | dbg.ctl_tap;
			dbg.ctl_run--;
		}
		in = scripted(frame, in);
		for (int k = 0; k < dbg.nstate; k++)
			if (frame == (uint32_t)dbg.state_at[k])
				send_msg(MSG_DBGREQ, &(uint32_t){ 1 }, 4);
		if (dbg.dl_at && frame == (uint32_t)dbg.dl_at)
			send_msg(MSG_DBGREQ, &(uint32_t){ 2 }, 4);
		if (dbg.gfx_at && frame == (uint32_t)dbg.gfx_at)
			send_msg(MSG_DBGREQ, &(uint32_t){ 3 }, 4);
#endif
		if (!send_msg(MSG_INPUT, &in, 4))
			break;
#ifdef OPTN64_DEBUG
		if (dbg.frames && frame >= (uint32_t)dbg.frames)
			break;
#endif
	}

	send_msg(MSG_EXIT, nullptr, 0);
	if (astream)
		SDL_DestroyAudioStream(astream);
#ifdef OPTN64_DEBUG
	if (araw)
		fclose(araw);
#endif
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
