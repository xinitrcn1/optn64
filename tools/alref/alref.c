/* alref: run one RDP command list through angrylion-rdp-plus (the
 * reference RDP, github.com/ata4/angrylion-rdp-plus) on a zeroed RDRAM and
 * dump RDRAM plus its hidden bits.  A host tool for checking the LLE RDP
 * against snapper64 references; not part of the emulator.
 * usage: alref CMDS.bin OUT.bin    (CMDS: big-endian 64-bit command words)
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "n64video.h"

void msg_error(const char *e, ...) { (void)e; }
void msg_warning(const char *e, ...) { (void)e; }
void msg_debug(const char *e, ...) { (void)e; }
extern uint8_t alref_hidden(uint32_t i);

static uint8_t rdram[0x800000 + 0x10000];
static uint8_t dmem[0x1000];
static uint32_t dp[DP_NUM_REG], vi[VI_NUM_REG], mi_intr;
static uint32_t *dpp[DP_NUM_REG], *vip[VI_NUM_REG];
static void cb(void) {}

int main(int argc, char **argv)
{
	FILE *f = fopen(argv[1], "rb");
	uint8_t buf[0x10000];
	size_t n = fread(buf, 1, sizeof buf, f);
	fclose(f);
	uint32_t at = 0x700000;			/* the list goes here */
	for (size_t i = 0; i + 3 < n; i += 4) {
		uint32_t w = (uint32_t)buf[i] << 24 | buf[i + 1] << 16 | buf[i + 2] << 8 | buf[i + 3];
		memcpy(rdram + at + i, &w, 4);	/* host-order words, as plugins see RDRAM */
	}
	for (int i = 0; i < DP_NUM_REG; i++) dpp[i] = &dp[i];
	for (int i = 0; i < VI_NUM_REG; i++) vip[i] = &vi[i];
	struct n64video_config c;
	n64video_config_init(&c);
	c.gfx.rdram = rdram; c.gfx.rdram_size = 0x800000; c.gfx.dmem = dmem;
	c.gfx.vi_reg = vip; c.gfx.dp_reg = dpp; c.gfx.mi_intr_reg = &mi_intr; c.gfx.mi_intr_cb = cb;
	c.parallel = false;
	n64video_init(&c);
	dp[DP_START] = dp[DP_CURRENT] = at;
	dp[DP_END] = at + (uint32_t)n;
	n64video_process_list();
	f = fopen(argv[2], "wb");
	fwrite(rdram, 1, 0x700000, f);
	for (uint32_t i = 0; i < 0x700000 / 2; i++) { uint8_t h = alref_hidden(i); fputc(h, f); }
	fclose(f);
	return 0;
}
