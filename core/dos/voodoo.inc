# core/dos/voodoo.inc -- 3dfx Voodoo Graphics (SST-1) / Voodoo 2 registers
# (the BAR0 offsets; 86Box's vid_voodoo_regs.h, the SST-1 / CVG specs)

	.set SST_status,	0x000
	.set SST_fvertexAx,	0x088
	.set SST_fvertexAy,	0x08c
	.set SST_fvertexBx,	0x090
	.set SST_fvertexBy,	0x094
	.set SST_fvertexCx,	0x098
	.set SST_fvertexCy,	0x09c
	.set SST_fstartR,	0x0a0	# then G B Z A S T W, 4 bytes apart
	.set SST_fdRdX,		0x0c0
	.set SST_fdRdY,		0x0e0
	.set SST_ftriangleCMD,	0x100
	.set SST_fbzColorPath,	0x104
	.set SST_fogMode,	0x108
	.set SST_alphaMode,	0x10c
	.set SST_fbzMode,	0x110
	.set SST_lfbMode,	0x114
	.set SST_clipLeftRight,	0x118
	.set SST_clipLowYHighY,	0x11c
	.set SST_nopCMD,	0x120
	.set SST_fastfillCMD,	0x124
	.set SST_swapbufferCMD,	0x128
	.set SST_fogColor,	0x12c
	.set SST_zaColor,	0x130
	.set SST_chromaKey,	0x134
	.set SST_color0,	0x144
	.set SST_color1,	0x148
	.set SST_fbiInit4,	0x200
	.set SST_backPorch,	0x208
	.set SST_videoDimensions, 0x20c
	.set SST_fbiInit0,	0x210
	.set SST_fbiInit1,	0x214
	.set SST_fbiInit2,	0x218
	.set SST_fbiInit3,	0x21c
	.set SST_hSync,		0x220
	.set SST_vSync,		0x224
	.set SST_clutData,	0x228
	.set SST_dacData,	0x22c
	.set SST_textureMode,	0x300
	.set SST_tLOD,		0x304
	.set SST_tDetail,	0x308
	.set SST_texBaseAddr,	0x30c

	.set SST_LFB,		0x400000	# linear frame buffer window
	.set SST_TEX,		0x800000	# texture download window

	# status
	.set ST_FIFOFREE,	0x3F		# PCI FIFO free entries (63 = 63+)
	.set ST_BUSY,		0x80

	# fbzMode
	.set FBZ_CLIP,		0x00000001
	.set FBZ_DEPTH,		0x00000010
	.set FBZ_ZLEQUAL,	0x00000060	# depth function 3 (<=)
	.set FBZ_ZALWAYS,	0x000000E0	# depth function 7
	.set FBZ_DITHER,	0x00000100
	.set FBZ_RGBW,		0x00000200
	.set FBZ_ZW,		0x00000400
	.set FBZ_BACK,		0x00004000
	.set FBZ_ZBIAS,		0x00010000

	# fbzColorPath
	.set CP_PARAMADJ,	0x04000000
	.set CP_TEXTURE,	0x08000000

	# alphaMode
	.set AM_TEST,		0x00000001	# function in bits 3:1, ref 31:24
	.set AM_BLEND,		0x00000010	# src rgb 11:8, dst rgb 15:12

	# fogMode
	.set FOG_ON,		0x01
	.set FOG_ALPHA,		0x08		# fog factor = iterated alpha

	# textureMode: 0 perspective, 1 minfilter, 2 magfilter, 6/7 clamp
	# s/t, 11:8 format, 29:12 the TMU's combine (local texel here)
	.set TM_PERSP,		0x00000001
	.set TM_BILERP,		0x00000006
	.set TM_CLAMPS,		0x00000040
	.set TM_CLAMPT,		0x00000080
	.set TM_LOCAL,		0x08241000	# tc/tca: zero other, add local
	.set TF_ARGB1555,	0x0B
	.set TF_ARGB4444,	0x0C
	.set TF_AI88,		0x0D

	# the screen: 640x480, three 16-bit buffers (front, back, depth)
	.set VD_W,		640
	.set VD_H,		480
	.set VD_PAGES,		150		# 640*480*2 / 4096
