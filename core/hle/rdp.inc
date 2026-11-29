# optn64 core: RDP state layout shared by rdp.s, raster.s and gfx.s.

	# tile descriptor, TILE_SZ bytes each, 8 tiles
	.set TILE_SZ,	64
	.set T_FMT,	0	# byte: 0 RGBA 1 YUV 2 CI 3 IA 4 I
	.set T_SIZE,	1	# byte: 0 4b 1 8b 2 16b 3 32b
	.set T_CMS,	2	# byte: bit0 mirror, bit1 clamp
	.set T_CMT,	3
	.set T_MASKS,	4
	.set T_MASKT,	5
	.set T_SHIFTS,	6
	.set T_SHIFTT,	7
	.set T_LINE,	8	# dword: bytes per TMEM row
	.set T_TMEM,	12	# dword: byte address in TMEM
	.set T_PAL,	16	# dword: palette number (CI4)
	.set T_ULS,	20	# dword: 10.2 tile rectangle
	.set T_ULT,	24
	.set T_LRS,	28
	.set T_LRT,	32
	.set T_CLAMPS,	36	# dword: clamp limit in texels (lrs-uls)/4
	.set T_CLAMPT,	40

	# pixel "register file" slots (4 bytes R,G,B,A each)
	.set S_COMB,	0
	.set S_T0,	1
	.set S_T1,	2
	.set S_PRIM,	3
	.set S_SHADE,	4
	.set S_ENV,	5
	.set S_ONE,	6
	.set S_ZERO,	7
	.set S_NOISE,	8
	.set S_KEYC,	9
	.set S_KEYS,	10
	.set S_CMBA,	11
	.set S_T0A,	12
	.set S_T1A,	13
	.set S_PRIMA,	14
	.set S_SHADEA,	15
	.set S_ENVA,	16
	.set S_LODF,	17
	.set S_PLODF,	18
	.set S_K4,	19
	.set S_K5,	20
	.set S_COUNT,	21

	# othermode bits
	.set OMH_CYCLE_SHIFT,	20	# 0 1cyc 1 2cyc 2 copy 3 fill
	.set OMH_PERSP,		0x00080000
	.set OMH_FILT_SHIFT,	12	# 0 point 2 bilerp 3 average
	.set OMH_TLUT_SHIFT,	14	# 0 none 2 rgba16 3 ia16
	.set OML_ACMP,		0x00000001
	.set OML_ZSRC,		0x00000004
	.set OML_ZCMP,		0x00000010
	.set OML_ZUPD,		0x00000020
	.set OML_ZMODE_SHIFT,	10	# 3 = decal
	.set OML_CVGXA,		0x00001000
	.set OML_CVGSEL,	0x00002000
	.set OML_FORCEBL,	0x00004000

	# screen-space vertex handed to the rasterizer (floats)
	.set RV_X,	0
	.set RV_Y,	4
	.set RV_ATTR,	8	# 8 attributes:
	.set A_Z,	0	#   depth 0..65535
	.set A_Q,	1	#   1/w (1 when not perspective)
	.set A_R,	2
	.set A_G,	3
	.set A_B,	4
	.set A_A,	5
	.set A_SQ,	6	#   s * q, texels
	.set A_TQ,	7	#   t * q
	.set RV_SZ,	48
