/* alref glue: angrylion's core in one translation unit, plus a reader for
 * its hidden-bit array (HB_CLEAN = derived from the data's bit 0). */
#include "n64video.c"
uint8_t alref_hidden(uint32_t i)
{
	uint8_t h = rdram_hidden[i];
	if (h & HB_CLEAN) {
		uint16_t v = ((uint16_t *)config.gfx.rdram)[i ^ 1];
		return (v & 1) ? 3 : 0;
	}
	return h & 3;
}
