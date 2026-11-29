# optn64 HLE core: native replacements of libultra functions.
#
# unit.s (hle_probe) recognises a function at a unit's entry, either
# structurally (cache maintenance: return at once) or by the exact words of
# its opening (the libc routines libultra ships: bzero, bcopy; their two
# instruction schedules in the SDKs seen so far).  The entry block then
# calls the native routine through hle_thunk; a routine that declines
# (eax = 0: say an address outside RDRAM) lets the original code run.
# Routines read their arguments from gpr[] and leave only what the MIPS
# routine would (callers may not rely on temporaries).

	.include "defs.inc"

	.set RDRAM_SIZE, 0x00800000

	.section .rodata
	.balign 4
	# signatures: .long kind, nwords, words...; kind 0 ends the table
	.globl hle_sigs
hle_sigs:
	.long 2, 9	# bzero, PM / MP3 schedule
	.long 0x00041823, 0x28a1000c, 0x1420001d, 0x00000000, 0x30630003
	.long 0x10600003, 0x00a32823, 0xa8800000, 0x00832021
	.long 2, 8	# bzero, OoT / Smash schedule
	.long 0x28a1000c, 0x1420001d, 0x00041823, 0x30630003, 0x10600003
	.long 0x00a32823, 0xa8800000, 0x00832021
	.long 3, 12	# bcopy, PM / MP3 schedule
	.long 0x10c0001b, 0x00a03821, 0x10850019, 0x00000000, 0x00a4082a
	.long 0x14200007, 0x00000000, 0x00861020, 0x00a2082a, 0x10200003
	.long 0x00000000, 0x1000005c
	.long 3, 11	# bcopy, OoT / Smash schedule
	.long 0x10c0001a, 0x00a03825, 0x10850018, 0x00a4082a, 0x54200008
	.long 0x28c10010, 0x00861020, 0x00a2082a, 0x50200004, 0x28c10010
	.long 0x1000005b
	.long 6, 43	# Yay0 decoder (Paper Mario)
	.long 0x8c980004, 0x8c870008, 0x8c99000c, 0x0000302d, 0x0305c020
	.long 0x00e43820, 0x0324c820, 0x20840010, 0x14c00004, 0x00000000
	.long 0x8c880000, 0x24060020, 0x20840004, 0x0100482a, 0x11200006
	.long 0x00000000, 0x832a0000, 0x23390001, 0xa0aa0000, 0x1000000e
	.long 0x20a50001, 0x94ea0000, 0x20e70002, 0x000a5b02, 0x314a0fff
	.long 0x1160000d, 0x00aa4822, 0x216b0002, 0x812affff, 0x216bffff
	.long 0x21290001, 0xa0aa0000, 0x1560fffb, 0x20a50001, 0x00084040
	.long 0x14b8ffe4, 0x20c6ffff, 0x03e00008, 0x00000000, 0x932b0000
	.long 0x23390001, 0x1000fff2, 0x216b0012
	# libultra by masked words (kind | 0x80000000: relocations masked,
	# tools/hlesig.py; one entry per SDK build in the corpus)
	.long 0x80000008	# osVirtualToPhysical (PM / MP3 SDK), masked
	.long 21	# words
	.long 0x27bd0000, 0x3c030000, 0x34630000, 0x3c020000, 0x00821023
	.long 0x0062102b, 0x1040000a, 0xafbf0000, 0x3c020000, 0x00821021
	.long 0x0062102b, 0x10400006, 0x00831024, 0x0c000000, 0x00000000
	.long 0x08000000, 0x00000000, 0x00831024, 0x8fbf0000, 0x03e00008
	.long 0x27bd0000
	.long 0x80000008	# osVirtualToPhysical (OoT / Smash SDK), masked
	.long 31	# words
	.long 0x27bd0000, 0xafa40000, 0x8fae0000, 0x3c010000, 0xafbf0000
	.long 0x01c1082b, 0x14200007, 0x3c010000, 0x01c1082b, 0x10200004
	.long 0x3c010000, 0x34210000, 0x1000000e, 0x01c11024, 0x8faf0000
	.long 0x3c010000, 0x01e1082b, 0x14200007, 0x3c010000, 0x01e1082b
	.long 0x10200004, 0x3c010000, 0x34210000, 0x10000003, 0x01e11024
	.long 0x0c000000, 0x8fa40000, 0x8fbf0000, 0x27bd0000, 0x03e00008
	.long 0x00000000
	.long 0x80000009	# osSendMesg (PM / MP3 SDK), masked
	.long 76	# words
	.long 0x27bd0000, 0xafb00000, 0x00808021, 0xafb50000, 0x00a0a821
	.long 0xafb20000, 0x00c09021, 0xafbf0000, 0xafb40000, 0xafb30000
	.long 0x0c000000, 0xafb10000, 0x8e030000, 0x8e040000, 0x0064182a
	.long 0x14600012, 0x00408821, 0x24140000, 0x24130000, 0x12540005
	.long 0x26040000, 0x0c000000, 0x02202021, 0x08000000, 0x24020000
	.long 0x3c020000, 0x8c420000, 0x0c000000, 0xa4530000, 0x8e020000
	.long 0x8e030000, 0x0043102a, 0x1040fff2, 0x00000000, 0x8e030000
	.long 0x8e040000, 0x8e020000, 0x00641821, 0x0062001a, 0x14400002
	.long 0x00000000, 0x0007000d, 0x24010000, 0x14410004, 0x3c010000
	.long 0x14610002, 0x00000000, 0x0006000d, 0x00001010, 0x8e030000
	.long 0x00021080, 0x00431021, 0xac550000, 0x8e020000, 0x8e030000
	.long 0x24420000, 0xae020000, 0x8c620000, 0x10400005, 0x00000000
	.long 0x0c000000, 0x02002021, 0x0c000000, 0x00402021, 0x0c000000
	.long 0x02202021, 0x00001021, 0x8fbf0000, 0x8fb50000, 0x8fb40000
	.long 0x8fb30000, 0x8fb20000, 0x8fb10000, 0x8fb00000, 0x03e00008
	.long 0x27bd0000
	.long 0x80000009	# osSendMesg (OoT / Smash SDK), masked
	.long 83	# words
	.long 0x27bd0000, 0xafbf0000, 0xafa40000, 0xafa50000, 0xafa60000
	.long 0xafb20000, 0xafb10000, 0x0c000000, 0xafb00000, 0x8fae0000
	.long 0x00408025, 0x8dcf0000, 0x8dd80000, 0x01f8082a, 0x14200018
	.long 0x00000000, 0x8fb90000, 0x24010000, 0x1721000a, 0x00000000
	.long 0x3c090000, 0x8d290000, 0x24080000, 0xa5280000, 0x8fa40000
	.long 0x0c000000, 0x24840000, 0x10000005, 0x00000000, 0x0c000000
	.long 0x02002025, 0x1000002d, 0x24020000, 0x8faa0000, 0x8d4b0000
	.long 0x8d4c0000, 0x016c082a, 0x1020ffea, 0x00000000, 0x8fad0000
	.long 0x8fa80000, 0x8dae0000, 0x8daf0000, 0x8db90000, 0x8da90000
	.long 0x01cfc021, 0x0319001a, 0x00008810, 0x00115080, 0x012a5821
	.long 0xad680000, 0x8fac0000, 0x17200002, 0x00000000, 0x0007000d
	.long 0x24010000, 0x17210004, 0x3c010000, 0x17010002, 0x00000000
	.long 0x0006000d, 0x8d8e0000, 0x25cf0000, 0xad8f0000, 0x8fb80000
	.long 0x8f190000, 0x8f2d0000, 0x11a00006, 0x00000000, 0x0c000000
	.long 0x03002025, 0x00409025, 0x0c000000, 0x02402025, 0x0c000000
	.long 0x02002025, 0x00001025, 0x8fbf0000, 0x8fb00000, 0x8fb10000
	.long 0x8fb20000, 0x03e00008, 0x27bd0000
	.long 0x8000000A	# osRecvMesg (PM / MP3 SDK), masked
	.long 73	# words
	.long 0x27bd0000, 0xafb00000, 0x00808021, 0xafb40000, 0x00a0a021
	.long 0xafb10000, 0x00c08821, 0xafbf0000, 0xafb30000, 0x0c000000
	.long 0xafb20000, 0x8e030000, 0x1460000f, 0x00409021, 0x24130000
	.long 0x16200005, 0x02002021, 0x0c000000, 0x02402021, 0x08000000
	.long 0x24020000, 0x3c020000, 0x8c420000, 0x0c000000, 0xa4530000
	.long 0x8e020000, 0x1040fff4, 0x00000000, 0x12800007, 0x00000000
	.long 0x8e020000, 0x8e030000, 0x00021080, 0x00431021, 0x8c420000
	.long 0xae820000, 0x8e020000, 0x8e030000, 0x24420000, 0x0043001a
	.long 0x14600002, 0x00000000, 0x0007000d, 0x24010000, 0x14610004
	.long 0x3c010000, 0x14410002, 0x00000000, 0x0006000d, 0x00002010
	.long 0x8e020000, 0x8e030000, 0x24420000, 0xae020000, 0xae040000
	.long 0x8c620000, 0x10400005, 0x00000000, 0x0c000000, 0x26040000
	.long 0x0c000000, 0x00402021, 0x0c000000, 0x02402021, 0x00001021
	.long 0x8fbf0000, 0x8fb40000, 0x8fb30000, 0x8fb20000, 0x8fb10000
	.long 0x8fb00000, 0x03e00008, 0x27bd0000
	.long 0x8000000A	# osRecvMesg (OoT / Smash SDK), masked
	.long 78	# words
	.long 0x27bd0000, 0xafbf0000, 0xafa40000, 0xafa50000, 0xafa60000
	.long 0xafb10000, 0x0c000000, 0xafb00000, 0x8fae0000, 0x00408025
	.long 0x8dcf0000, 0x15e00012, 0x00000000, 0x8fb80000, 0x17000005
	.long 0x00000000, 0x0c000000, 0x02002025, 0x10000036, 0x24020000
	.long 0x3c080000, 0x8d080000, 0x24190000, 0xa5190000, 0x0c000000
	.long 0x8fa40000, 0x8fa90000, 0x8d2a0000, 0x1140fff0, 0x00000000
	.long 0x8fab0000, 0x11600008, 0x00000000, 0x8fac0000, 0x8d8e0000
	.long 0x8d8d0000, 0x000e7880, 0x01afc021, 0x8f190000, 0xad790000
	.long 0x8fa80000, 0x8d090000, 0x8d0c0000, 0x252a0000, 0x014c001a
	.long 0x00007010, 0xad0e0000, 0x8fad0000, 0x15800002, 0x00000000
	.long 0x0007000d, 0x24010000, 0x15810004, 0x3c010000, 0x15410002
	.long 0x00000000, 0x0006000d, 0x8daf0000, 0x25f80000, 0xadb80000
	.long 0x8fb90000, 0x8f2b0000, 0x8d690000, 0x11200006, 0x00000000
	.long 0x0c000000, 0x27240000, 0x00408825, 0x0c000000, 0x02202025
	.long 0x0c000000, 0x02002025, 0x00001025, 0x8fbf0000, 0x8fb00000
	.long 0x8fb10000, 0x03e00008, 0x27bd0000
	.long 0x8000000B	# guMtxCatF (PM / MP3), masked
	.long 60	# words
	.long 0x27bd0000, 0x24820000, 0x24a30000, 0x03a05021, 0x00a03821
	.long 0xc4840000, 0xc4e60000, 0x46062202, 0xc48a0000, 0xc4f00000
	.long 0x46105482, 0x46124200, 0xc4840000, 0xc4e60000, 0x46062482
	.long 0x46124200, 0xc48a0000, 0xc4f00000, 0x46105482, 0x46124200
	.long 0xe5480000, 0x24e70000, 0x14e3ffee, 0x254a0000, 0x24840000
	.long 0x1482ffea, 0x00000000, 0xe4c80000, 0x8fa80000, 0x8fa90000
	.long 0x8faa0000, 0x8fab0000, 0x8fac0000, 0x8fad0000, 0x8fae0000
	.long 0x8faf0000, 0x8fb80000, 0x8fb90000, 0x8fa20000, 0x8fa30000
	.long 0x8fa40000, 0x8fa50000, 0x8fa70000, 0xacc80000, 0xacc90000
	.long 0xacca0000, 0xaccb0000, 0xaccc0000, 0xaccd0000, 0xacce0000
	.long 0xaccf0000, 0xacd80000, 0xacd90000, 0xacc20000, 0xacc30000
	.long 0xacc40000, 0xacc50000, 0xacc70000, 0x03e00008, 0x27bd0000
	.long 0x8000000C	# guMtxF2L (PM / MP3), masked
	.long 25	# words
	.long 0x3c010000, 0x44810000, 0x3c190000, 0x24b80000, 0xc4840000
	.long 0x46002182, 0x4600320d, 0xc48a0000, 0x46005402, 0x4600848d
	.long 0x44084000, 0x44099000, 0x01195024, 0x00095c02, 0x014b6025
	.long 0xacac0000, 0x00086c00, 0x312effff, 0x01ae7825, 0xacaf0000
	.long 0x24a50000, 0x14b8ffee, 0x24840000, 0x03e00008, 0x00000000
	.long 0x8000000D	# osSetIntMask (every SDK in the corpus), masked
	.long 40	# words
	.long 0x400c6000, 0x3182ff01, 0x3c080000, 0x25080000, 0x8d0b0000
	.long 0x24010000, 0x01614026, 0x3108ff00, 0x00481025, 0x3c0a0000
	.long 0x8d4a0000, 0x11400005, 0x000b4c02, 0x24010000, 0x01214826
	.long 0x3129003f, 0x01495025, 0x000a5400, 0x004a1025, 0x3c010000
	.long 0x00814024, 0x010b4024, 0x000843c2, 0x3c0a0000, 0x01485021
	.long 0x954a0000, 0x3c010000, 0xac2a0000, 0x3088ff01, 0x3169ff00
	.long 0x01094024, 0x3c010000, 0x34210000, 0x01816024, 0x01886025
	.long 0x408c6000, 0x00000000, 0x00000000, 0x03e00008, 0x00000000
	.long 0x8000000E	# guRotateF (PM / MP3), masked
	.long 88	# words
	.long 0x27bd0000, 0xafb00000, 0x00808021, 0x27a40000, 0xf7b40000
	.long 0x4485a000, 0x27a50000, 0xafa60000, 0x27a60000, 0xafbf0000
	.long 0xf7be0000, 0xf7bc0000, 0xf7ba0000, 0xf7b80000, 0xf7b60000
	.long 0x0c000000, 0xafa70000, 0x3c010000, 0xc4200000, 0x4600a502
	.long 0x0c000000, 0x4600a306, 0x4600a306, 0x0c000000, 0x46000786
	.long 0xc7a20000, 0xc7b60000, 0x46161702, 0xc7b40000, 0x4614b582
	.long 0x3c010000, 0x4481d000, 0x4602a502, 0x46000606, 0x4618d301
	.long 0x460ce702, 0x00000000, 0x460cb582, 0x00000000, 0x460ca502
	.long 0x0c000000, 0x02002021, 0xc7a20000, 0x46021302, 0x460cd001
	.long 0x4600c002, 0xc7a40000, 0xc7a80000, 0x46006000, 0x461e2102
	.long 0xe6000000, 0xc7a00000, 0x46000302, 0x00000000, 0x461e1082
	.long 0x460cd181, 0x4604a000, 0x4606c182, 0x4602b281, 0xe6000000
	.long 0xc7a00000, 0x46066180, 0x46000302, 0x4602b580, 0x4604a501
	.long 0x461e4202, 0x460cd681, 0x4608e001, 0x461ac602, 0x4608e700
	.long 0xe60a0000, 0xe6160000, 0xe6140000, 0x46186600, 0xe61c0000
	.long 0xe6000000, 0xe6060000, 0xe6180000, 0x8fbf0000, 0x8fb00000
	.long 0xd7be0000, 0xd7bc0000, 0xd7ba0000, 0xd7b80000, 0xd7b60000
	.long 0xd7b40000, 0x03e00008, 0x27bd0000
	.long 0x8000000F	# guNormalize (PM / MP3), masked
	.long 21	# words
	.long 0xc4840000, 0xc4a60000, 0xc4c80000, 0x46042282, 0x3c080000
	.long 0x46063402, 0x46105480, 0x46084402, 0x46128280, 0x44889000
	.long 0x46005404, 0x46109283, 0x460a2402, 0x00000000, 0x460a3482
	.long 0x00000000, 0x460a4102, 0xe4900000, 0xe4b20000, 0x03e00008
	.long 0xe4c40000
	.long 0x80000010	# guMtxIdentF (PM / MP3), masked
	.long 18	# words
	.long 0x3c080000, 0xac880000, 0xac800000, 0xac800000, 0xac800000
	.long 0xac800000, 0xac880000, 0xac800000, 0xac800000, 0xac800000
	.long 0xac800000, 0xac880000, 0xac800000, 0xac800000, 0xac800000
	.long 0xac800000, 0x03e00008, 0xac880000
	# libultra sinf / cosf, whole (their double tables are the SDK's in
	# every game of the corpus: sc_p1.. below)
	.long 0x80000011	# sinf (OoT / Smash SDK), masked
	.long 112	# words
	.long 0xe7ac0000, 0x8fa20000, 0xc7a40000, 0x00021d83, 0x306e01ff
	.long 0x29c100ff, 0x10200019, 0x01c01825, 0x29c100e6, 0x14200014
	.long 0x460020a1, 0x46221302, 0x3c030000, 0x24630000, 0xd4660000
	.long 0xd46a0000, 0xd4640000, 0x462c3202, 0x462a4400, 0xd46a0000
	.long 0x462c8482, 0x46249180, 0x462c3202, 0x46285380, 0x462c1402
	.long 0x00000000, 0x462e8482, 0x46229100, 0x03e00008, 0x46202020
	.long 0x03e00008, 0xc7a00000, 0x28610136, 0x10200044, 0xc7a40000
	.long 0xc7a60000, 0x3c010000, 0xd42a0000, 0x460030a1, 0x44804800
	.long 0x462a1002, 0x44804000, 0x3c010000, 0x4620403e, 0x00000000
	.long 0x4502000b, 0x44813800, 0x3c010000, 0x44818800, 0x44808000
	.long 0x00000000, 0x46300480, 0x4620910d, 0x44022000, 0x10000009
	.long 0x44828000, 0x44813800, 0x44803000, 0x00000000, 0x46260281
	.long 0x4620520d, 0x44024000, 0x00000000, 0x44828000, 0x3c010000
	.long 0xd4320000, 0x46808021, 0x3c010000, 0xd4260000, 0x3c030000
	.long 0x24630000, 0x46320102, 0xd4680000, 0xd4720000, 0x30590001
	.long 0x46260282, 0x46241081, 0x462a1081, 0xd46a0000, 0x46221302
	.long 0x00000000, 0x462c4402, 0x46328100, 0xd4720000, 0x462c2182
	.long 0x462a3200, 0x462c4402, 0x17200007, 0x46309380, 0x462c1102
	.long 0x00000000, 0x462e2182, 0x46223280, 0x03e00008, 0x46205020
	.long 0x462c1202, 0x00000000, 0x462e4482, 0x46229400, 0x46208020
	.long 0x03e00008, 0x46000007, 0x46042032, 0x3c010000, 0x45010004
	.long 0x00000000, 0x3c010000, 0x03e00008, 0xc4200000, 0xc4200000
	.long 0x03e00008, 0x00000000
	.long 0x80000012	# cosf (OoT / Smash SDK), masked
	.long 90	# words
	.long 0xe7ac0000, 0x8fa20000, 0xc7a60000, 0xc7aa0000, 0x00027583
	.long 0x31cf01ff, 0x29e10136, 0x50200049, 0x460a5032, 0x44802000
	.long 0x3c010000, 0x44819800, 0x4606203c, 0xc7a00000, 0x3c010000
	.long 0x45020004, 0x46000007, 0x10000002, 0x46003006, 0x46000007
	.long 0xd4280000, 0x46000321, 0x44809000, 0x46286282, 0x44802800
	.long 0x44802000, 0x46325380, 0x462e203e, 0x00000000, 0x45020007
	.long 0x46327281, 0x46327180, 0x4620320d, 0x44024000, 0x10000006
	.long 0x44823000, 0x46327281, 0x4620510d, 0x44022000, 0x00000000
	.long 0x44823000, 0x3c010000, 0xd42a0000, 0x46803221, 0x3c010000
	.long 0xd4260000, 0x3c030000, 0x24630000, 0x46324001, 0x30480001
	.long 0x462a0102, 0xd46a0000, 0x46260202, 0xd4660000, 0x46246081
	.long 0x46281081, 0x46221382, 0x00000000, 0x462e5102, 0x46262200
	.long 0xd4640000, 0x462e4282, 0x46245180, 0xd46a0000, 0x462e3202
	.long 0x15000007, 0x46285400, 0x462e1102, 0x00000000, 0x46302182
	.long 0x46223280, 0x03e00008, 0x46205020, 0x462e1202, 0x00000000
	.long 0x46304102, 0x46222180, 0x46203020, 0x03e00008, 0x46000007
	.long 0x460a5032, 0x3c010000, 0x45010004, 0x00000000, 0x3c010000
	.long 0x03e00008, 0xc4200000, 0xc4200000, 0x03e00008, 0x00000000
	.long 0x80000013	# sinf (MP3 SDK), masked
	.long 104	# words
	.long 0xe7ac0000, 0x8fa20000, 0x00021d83, 0x306301ff, 0x286200ff
	.long 0x1040001b, 0x286200e6, 0x14400017, 0x460061a1, 0x00000000
	.long 0x46263102, 0x3c010000, 0xd4200000, 0x46240002, 0x3c010000
	.long 0xd4220000, 0x46220000, 0x46240002, 0x3c010000, 0xd4220000
	.long 0x46220000, 0x46240002, 0x00000000, 0x46243082, 0x3c010000
	.long 0xd4240000, 0x46240000, 0x46201082, 0x46223000, 0x08000000
	.long 0x46200020, 0x08000000, 0x46006006, 0x28620136, 0x1040003a
	.long 0x00000000, 0x3c010000, 0xd4200000, 0x460061a1, 0x46203102
	.long 0x44800000, 0x44800800, 0x00000000, 0x4624003e, 0x00000000
	.long 0x45000005, 0x00000000, 0x3c010000, 0xd4200000, 0x08000000
	.long 0x46202000, 0x3c010000, 0xd4200000, 0x46202001, 0x4620008d
	.long 0x44031000, 0x3c010000, 0xd4220000, 0x44832000, 0x00000000
	.long 0x46802121, 0x46222082, 0x3c010000, 0xd4200000, 0x46202002
	.long 0x46223181, 0x46203181, 0x46263102, 0x3c010000, 0xd4200000
	.long 0x46240002, 0x3c010000, 0xd4220000, 0x46220000, 0x46240002
	.long 0x3c010000, 0xd4220000, 0x46220000, 0x46240002, 0x00000000
	.long 0x46243082, 0x3c010000, 0xd4240000, 0x46240000, 0x46201082
	.long 0x30620001, 0x14400003, 0x46223000, 0x08000000, 0x46200020
	.long 0x46200020, 0x08000000, 0x46000007, 0x460c6032, 0x00000000
	.long 0x45000004, 0x00000000, 0x3c010000, 0x08000000, 0xc4200000
	.long 0x3c010000, 0xc4200000, 0x03e00008, 0x00000000
	.long 0x80000014	# cosf (MP3 SDK), masked
	.long 84	# words
	.long 0xe7ac0000, 0x8fa20000, 0x00021583, 0x304201ff, 0x28420136
	.long 0x10400043, 0x00000000, 0x44800000, 0x00000000, 0x460c003c
	.long 0x00000000, 0x00000000, 0x45010002, 0x46006106, 0x46006107
	.long 0x3c010000, 0xd4200000, 0x460021a1, 0x46203002, 0x3c010000
	.long 0xd4220000, 0x46220100, 0x44800000, 0x44800800, 0x00000000
	.long 0x4624003e, 0x00000000, 0x00000000, 0x45020002, 0x46222001
	.long 0x46222000, 0x4620008d, 0x44031000, 0x3c010000, 0xd4200000
	.long 0x44832000, 0x00000000, 0x46802121, 0x46202101, 0x3c010000
	.long 0xd4220000, 0x46222082, 0x3c010000, 0xd4200000, 0x46202002
	.long 0x46223181, 0x46203181, 0x46263102, 0x3c010000, 0xd4200000
	.long 0x46240002, 0x3c010000, 0xd4220000, 0x46220000, 0x46240002
	.long 0x3c010000, 0xd4220000, 0x46220000, 0x46240002, 0x00000000
	.long 0x46243102, 0x3c010000, 0xd4220000, 0x46220000, 0x46202102
	.long 0x30620001, 0x14400003, 0x46243000, 0x08000000, 0x46200020
	.long 0x46200020, 0x08000000, 0x46000007, 0x460c6032, 0x00000000
	.long 0x45000004, 0x00000000, 0x3c010000, 0x08000000, 0xc4200000
	.long 0x3c010000, 0xc4200000, 0x03e00008, 0x00000000
	.long 21, 29	# byte copy a0 -> a1 (Smash), v0 = a0
	.long 0x00801025, 0x00a01825, 0x18c00018, 0x00003825, 0x30c50003
	.long 0x10a00009, 0x00a02025, 0x904e0000, 0x24e70001, 0x24630001
	.long 0x24420001, 0x1487fffb, 0xa06effff, 0x10e6000d, 0x00000000
	.long 0x904f0000, 0x24e70004, 0x24630004, 0xa06ffffc, 0x90580001
	.long 0x24420004, 0xa078fffd, 0x9059fffe, 0xa079fffe, 0x9048ffff
	.long 0x14e6fff5, 0xa068ffff, 0x03e00008, 0x00000000
	.long 23, 12	# memcpy (OoT): bytes a1 -> a0, v0 = a0
	.long 0x00801025, 0x18c00007, 0x00a01825, 0x906e0000, 0x24c6ffff
	.long 0x24420001, 0x24630001, 0x1cc0fffb, 0xa04effff, 0x00801025
	.long 0x03e00008, 0x00000000
	.long 24, 18	# __osEnqueueThread (PM / MP3 SDK)
	.long 0x0080c821, 0x8c980000, 0x8caf0004, 0x8f0e0004, 0x01cf082a
	.long 0x14200007, 0x00000000, 0x0300c821, 0x8f180000, 0x8f0e0004
	.long 0x01cf082a, 0x1020fffb, 0x00000000, 0x8f380000, 0xacb80000
	.long 0xaf250000, 0x03e00008, 0xaca40008
	.long 24, 18	# __osEnqueueThread (OoT / Smash SDK)
	.long 0x8c980000, 0x8caf0004, 0x0080c825, 0x8f0e0004, 0x01cf082a
	.long 0x14200007, 0x00000000, 0x0300c825, 0x8f180000, 0x8f0e0004
	.long 0x01cf082a, 0x1020fffb, 0x00000000, 0x8f380000, 0xacb80000
	.long 0xaf250000, 0x03e00008, 0xaca40008
	# IDO's 64-bit helpers (OoT / Smash): __ull_rem (__ll_rem the same
	# words), __ull_div, __ll_div, __ll_mul (the shifts: unit.s inline)
	.long 25, 15
	.long 0xafa40000, 0xafa50004, 0xafa60008, 0xafa7000c, 0xdfaf0008
	.long 0xdfae0000, 0x01cf001f, 0x15e00002, 0x00000000, 0x0007000d
	.long 0x00001010, 0x0002183c, 0x0003183f, 0x03e00008, 0x0002103f
	.long 26, 15
	.long 0xafa40000, 0xafa50004, 0xafa60008, 0xafa7000c, 0xdfaf0008
	.long 0xdfae0000, 0x01cf001f, 0x15e00002, 0x00000000, 0x0007000d
	.long 0x00001012, 0x0002183c, 0x0003183f, 0x03e00008, 0x0002103f
	.long 27, 23
	.long 0xafa40000, 0xafa50004, 0xafa60008, 0xafa7000c, 0xdfaf0008
	.long 0xdfae0000, 0x01cf001e, 0x00000000, 0x15e00002, 0x00000000
	.long 0x0007000d, 0x6401ffff, 0x15e10005, 0x64010001, 0x00010ffc
	.long 0x15c10002, 0x00000000, 0x0006000d, 0x00001012, 0x0002183c
	.long 0x0003183f, 0x03e00008, 0x0002103f
	.long 28, 12
	.long 0xafa40000, 0xafa50004, 0xafa60008, 0xafa7000c, 0xdfaf0008
	.long 0xdfae0000, 0x01cf001d, 0x00001012, 0x0002183c, 0x0003183f
	.long 0x03e00008, 0x0002103f
	.long 0x80000016	# strcmp (Paper Mario's libc), masked
	.long 13	# words
	.long 0x90860000, 0x24840000, 0x90a20000, 0x30c300ff, 0x304200ff
	.long 0x10620003, 0x24a50000, 0x08000000, 0x00621023, 0x14c0fff6
	.long 0x00001021, 0x03e00008, 0x00000000
	.long 0
	.globl hle_fn
hle_fn:	.long 0, 0, hle_bzero, hle_bcopy, os_dispatch, os_yield, hle_yay0, os_exc	# by kind
	.long hle_v2p, hle_sendmesg, hle_recvmesg, hle_mtxcatf, hle_mtxf2l
	.long hle_setintmask, hle_rotatef, hle_normalize, hle_identf
	.long hle_sinf_a, hle_cosf_a, hle_sinf_b, hle_cosf_b
	.long hle_bytecopy, hle_strcmp, hle_memcpy, hle_enqueue
	.long hle_ullrem, hle_ulldiv, hle_lldiv, hle_llmul
	.globl hle_cyc
hle_cyc:	.long 8, 8, 8, 8, 100, 170, 8, 110	# cycles charged per kind
	.long 14, 70, 70, 300, 180, 40, 260, 40, 20
	.long 63, 67, 63, 71			# (sinf / cosf adjust per path)
	.long 9, 11, 6, 12			# (copies / strcmp: + per byte; enqueue + 6 per step)
	.long 14, 14, 18, 12			# (__ll_div: 21 when b = -1)
	.globl hle_host
hle_host:	.long 0, 0, 40, 60, 500, 700, 40, 450	# host instructions a call costs
	.long 12, 50, 50, 220, 140, 60, 120, 40, 20
	.long 50, 50, 50, 50
	.long 60, 40, 50, 30
	.long 120, 120, 140, 50
	.globl hle_epc_kinds
hle_epc_kinds:	.long (1 << 9) | (1 << 10) | (1 << 13)	# store hle_epc, may return 2
					# (estimates; for the profile ratio)
	.text

# hle_thunk(eax=routine) -- like the helper thunks: off the guest stack, at
# the core's x87 precision; eax back from the routine
	.globl hle_thunk
hle_thunk:
	popl thunk_ret
	movl %esp, gpr+29*8
	movl %ebp, gpr+30*8
	movl host_sp, %esp
	fldcw fpu_cw
	call *%eax
	fldcw fpu_cw_s
	movl gpr+29*8, %esp
	movl gpr+30*8, %ebp
	jmp *thunk_ret

# rd_range(eax=guest address, ecx=length) -> CF clear and eax = physical
# address if [address, address + length) is KSEG0/KSEG1 RDRAM
rd_range:
	movl %eax, %edx
	subl $0x80000000, %edx
	cmpl $0x40000000, %edx		# KSEG0 or KSEG1
	jae 9f
	andl $0x1FFFFFFF, %edx
	leal (%edx,%ecx), %eax
	cmpl rdram_eff, %eax
	ja 9f
	movl %edx, %eax
	clc
	ret
9:	stc
	ret

# hle_bzero -- bzero(a0 = dst, a1 = length)
hle_bzero:
	pushl %edi
	movl gpr+5*8, %ecx
	testl %ecx, %ecx
	jle 8f				# (the MIPS routine stores nothing either)
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	pushl %eax
	pushl %ecx
	leal rdram(%eax), %edi		# host = guest physical (word-native)
	xorl %eax, %eax
1:	testl $3, %edi			# head bytes
	jz 2f
	movl %edi, %edx
	xorl $3, %edx
	movb %al, (%edx)
	incl %edi
	decl %ecx
	jnz 1b
	jmp 4f
2:	movl %ecx, %edx			# words, then tail bytes
	shrl $2, %ecx
	rep stosl
	movl %edx, %ecx
	andl $3, %ecx
	jz 4f
3:	movl %edi, %edx
	xorl $3, %edx
	movb %al, (%edx)
	incl %edi
	decl %ecx
	jnz 3b
4:	popl %ecx
	popl %eax
	pushl %ecx
	call code_range_written
	popl %ecx
	shrl $3, %ecx			# a token charge
	subl %ecx, cyc_left
8:	movl $1, %eax
	popl %edi
	ret
9:	xorl %eax, %eax
	popl %edi
	ret

# hle_bcopy -- bcopy(a0 = src, a1 = dst, a2 = length), overlap-safe
hle_bcopy:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+6*8, %ecx
	testl %ecx, %ecx
	jz 8f
	js 9f				# (negative: let the MIPS code decide)
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	movl %eax, %esi			# src phys
	movl gpr+5*8, %eax
	call rd_range
	jc 9f
	movl %eax, %ebx			# dst phys
	cmpl %esi, %ebx
	je 8f
	pushl %ecx
	jb 5f				# dst below src: forwards
	leal (%esi,%ecx), %eax
	cmpl %eax, %ebx
	jae 5f				# no overlap: forwards
	leal -1(%esi,%ecx), %esi	# overlapping, dst above: bytes backwards
	leal -1(%ebx,%ecx), %edi
1:	movl %esi, %edx
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	decl %esi
	decl %edi
	decl %ecx
	jnz 1b
	jmp 7f
5:	call copy_fwd			# forwards
7:	popl %ecx
	movl %ebx, %eax
	pushl %ecx
	call code_range_written
	popl %ecx
	shrl $3, %ecx
	subl %ecx, cyc_left
8:	movl $1, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret
9:	xorl %eax, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# copy_fwd(esi=src phys, ebx=dst phys, ecx>0 bytes) -- forwards, as byte
# by byte (dst inside the source: the bytes repeat, as the guest loops)
copy_fwd:
	pushl %edi
	movl %ebx, %edi
	cmpl %esi, %edi			# dst in (src, src + n): bytes only
	jbe 1f
	leal (%esi,%ecx), %eax
	cmpl %eax, %edi
	jb 6f
1:	movl %esi, %eax
	xorl %edi, %eax
	testl $3, %eax
	jnz 6f				# different alignment: bytes
2:	testl $3, %esi			# head bytes up to a word boundary
	jz 3f
	movl %esi, %edx
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	incl %esi
	incl %edi
	decl %ecx
	jnz 2b
	jmp 7f
3:	movl %ecx, %edx			# whole words: host dwords match
	shrl $2, %ecx
	addl $rdram, %esi
	addl $rdram, %edi
	rep movsl
	subl $rdram, %esi
	subl $rdram, %edi
	movl %edx, %ecx
	andl $3, %ecx
	jz 7f
6:	movl %esi, %edx			# bytes
	xorl $3, %edx
	movb rdram(%edx), %al
	movl %edi, %edx
	xorl $3, %edx
	movb %al, rdram(%edx)
	incl %esi
	incl %edi
	decl %ecx
	jnz 6b
7:	popl %edi
	ret

# VERIFY_FIT base -- (INL_EDGE, verification) eax = cycles beyond the
# kind's hle_cyc 'base': if the guest routine would reach the slice end
# before its return (an internal edge would yield), decline, giving the
# hook's charge back, so that the guest code yields where it always did
	.macro VERIFY_FIT base
	pushl %eax
	addl $\base, %eax
	cmpl cyc_left, %eax
	popl %eax
	jl 1234f
	addl $\base, cyc_left
	jmp 9f
1234:
	.endm

# mc_cyc(ecx = n > 0) -> eax = the byte copy's cycles beyond hle_cyc (9)
mc_cyc:
	pushl %ecx
	movl %ecx, %eax
	andl $~3, %eax
	leal (%eax,%eax,2), %eax	# 12 per 4 bytes
	andl $3, %ecx
	jz 3f
	leal (%ecx,%ecx,2), %ecx	# 6 per head byte, + 2
	leal 2(%eax,%ecx,2), %eax
3:	popl %ecx
	ret

# hle_bytecopy -- Smash's byte copy (a0 = src, a1 = dst, a2 = length; bcopy's
# order, memcpy's v0): v0 = a0 (low word, as its or), the bytes forwards
# (copy_fwd), charged
# as its loops run: n <= 0: 6; r = n & 3: 9 + 12 (n - r) / 4, + 6 r + 2
# more if r (and + 2 - 2 when n = r: its early exit)
hle_bytecopy:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+6*8, %ecx
	testl %ecx, %ecx
	jle 4f
	cmpl $RDRAM_SIZE, %ecx
	jae 9f
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	movl %eax, %esi			# src phys
	movl gpr+5*8, %eax
	call rd_range
	jc 9f
	movl %eax, %ebx			# dst phys
	.ifdef INL_EDGE
	call mc_cyc
	VERIFY_FIT 9
	.endif
	pushl %ecx
	call copy_fwd
	movl (%esp), %ecx
	movl %ebx, %eax
	call code_range_written
	popl %ecx
	call mc_cyc
	subl %eax, cyc_left
	jmp 5f
4:
	.ifdef INL_EDGE
	movl $-3, %eax
	VERIFY_FIT 9
	.endif
	addl $3, cyc_left		# n <= 0: 6
5:	movl gpr+4*8, %eax		# v0 = a0
	movl %eax, gpr+2*8
	movl $1, %eax
	jmp 10f
9:	xorl %eax, %eax
10:	popl %edi
	popl %esi
	popl %ebx
	ret

# hle_memcpy -- OoT's memcpy (a0 = dst, a1 = src, a2 = length): v0 = a0,
# the bytes forwards (copy_fwd); 6 + 6 n guest instructions (n <= 0: 6)
hle_memcpy:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+6*8, %ecx
	testl %ecx, %ecx
	jle 5f
	cmpl $RDRAM_SIZE, %ecx
	jae 9f
	movl gpr+5*8, %eax
	call rd_range
	jc 9f
	movl %eax, %esi			# src phys
	movl gpr+4*8, %eax
	call rd_range
	jc 9f
	movl %eax, %ebx			# dst phys
	leal (%ecx,%ecx,2), %eax	# 6 n beyond hle_cyc
	addl %eax, %eax
	.ifdef INL_EDGE
	VERIFY_FIT 6
	.endif
	subl %eax, cyc_left
	pushl %ecx
	call copy_fwd
	popl %ecx
	movl %ebx, %eax
	call code_range_written
5:	movl gpr+4*8, %eax		# v0 = a0
	movl %eax, gpr+2*8
	movl $1, %eax
	jmp 10f
9:	xorl %eax, %eax
10:	popl %edi
	popl %esi
	popl %ebx
	ret

# IDO's __ull_rem / __ull_div / __ll_div / __ll_mul (a0:a1 op a2:a3): the
# guest's own steps through the core's helpers -- the four stores at sp,
# t6 = a0:a1 and t7 = a2:a3 as its ld leaves them, the ddivu / ddiv /
# dmultu helper (HI / LO as the guest's), then v0 / v1 from mfhi / mflo by
# dsll32 + dsra32 as the 64-bit shifts leave them (unit.s, opt.s SHX).  A
# zero divisor and MIN / -1 (the guest's break) are declined.
hle_ullrem:
	pushl $0x01cf001f		# ddivu t6, t7 ; mfhi
	pushl $r_hi
	pushl $14			# (hle_cyc)
	jmp ll_go
hle_ulldiv:
	pushl $0x01cf001f		# ddivu ; mflo
	pushl $r_lo
	pushl $14
	jmp ll_go
hle_lldiv:
	pushl $0x01cf001e		# ddiv ; mflo
	pushl $r_lo
	pushl $18
	jmp ll_go
hle_llmul:
	pushl $0x01cf001d		# dmultu ; mflo
	pushl $r_lo
	pushl $12
ll_go:
	movl gpr+29*8, %eax		# sw a0..a3, 0..12(sp)
	movl $16, %ecx
	call rd_range
	jc 9f
	movl 8(%esp), %ecx		# a divide: by zero is the guest's
	xorl %edx, %edx			# (cycles beyond hle_cyc)
	cmpl $0x01cf001d, %ecx
	je 2f
	movl gpr+6*8, %edx
	orl gpr+7*8, %edx
	jz 9f
	xorl %edx, %edx
	cmpl $0x01cf001e, %ecx		# __ll_div: b = -1 takes 3 more, and
	jne 2f				# MIN / -1 is the guest's
	cmpl $-1, gpr+6*8
	jne 2f
	cmpl $-1, gpr+7*8
	jne 2f
	cmpl $0x80000000, gpr+4*8
	jne 1f
	cmpl $0, gpr+5*8
	je 9f
1:	movl $3, %edx
2:
	.ifdef INL_EDGE			# (verification: as VERIFY_FIT)
	movl (%esp), %ecx
	addl %edx, %ecx
	cmpl cyc_left, %ecx
	jl 6f
	movl (%esp), %ecx
	addl %ecx, cyc_left
	jmp 9f
6:
	.endif
	subl %edx, cyc_left
	movl gpr+4*8, %edx		# the stores
	movl %edx, rdram(%eax)
	movl gpr+5*8, %edx
	movl %edx, rdram+4(%eax)
	movl gpr+6*8, %edx
	movl %edx, rdram+8(%eax)
	movl gpr+7*8, %edx
	movl %edx, rdram+12(%eax)
	movl gpr+5*8, %eax		# ld t6, 0(sp): {a1, a0, tag a1}
	movl %eax, gpr+14*8
	movl %eax, gpr_tag+14*4
	movl gpr+4*8, %eax
	movl %eax, gpr+14*8+4
	movl gpr+7*8, %eax		# ld t7, 8(sp)
	movl %eax, gpr+15*8
	movl %eax, gpr_tag+15*4
	movl gpr+6*8, %eax
	movl %eax, gpr+15*8+4
	movl 8(%esp), %eax		# the helper
	xorl %edx, %edx
	cmpl $0x01cf001f, %eax
	jne 3f
	call op_ddivu
	jmp 5f
3:	cmpl $0x01cf001e, %eax
	jne 4f
	call op_ddiv
	jmp 5f
4:	call op_dmultu
5:	movl 4(%esp), %ecx		# mfhi / mflo, dsll32 / dsra32:
	movl (%ecx), %eax		# v0 = {hi, hi, tag lo}, v1 = {lo, lo, 0}
	movl 4(%ecx), %edx
	movl %edx, gpr+2*8
	movl %edx, gpr+2*8+4
	movl %eax, gpr_tag+2*4
	movl %eax, gpr+3*8
	movl %eax, gpr+3*8+4
	movl $0, gpr_tag+3*4
	addl $12, %esp
	movl $1, %eax
	ret
9:	addl $12, %esp
	xorl %eax, %eax
	ret

	.ifdef LLTEST
# ll_selftest -- (debugging) the 64-bit natives on fixed operands, printed
	.data
ll_vec:	.long 0x00000001, 0x23456789, 0x00000000, 0x00001234	# a hi lo, b hi lo
	.long 0xFFFFFFFF, 0xFFFFFF00, 0x00000000, 0x00000007
	.long 0x80000000, 0x00000000, 0xFFFFFFFF, 0xFFFFFFFF
	.long 0x12345678, 0x9ABCDEF0, 0xFFFFFFFF, 0xFFFFFFFD
	.long 0x00000000, 0x00000005, 0x00000000, 0x00000000
	.long 0
ll_fns:	.long hle_ullrem, hle_ulldiv, hle_lldiv, hle_llmul, 0
ll_ssp:	.space 4
ll_done: .long 0
	.text
	.globl ll_selftest
ll_selftest:
	cmpl $0, ll_done
	jne 9f
	movl $1, ll_done
	pushal
	movl gpr+29*8, %eax
	movl %eax, ll_ssp
	movl $0x80300000, gpr+29*8
	movl $ll_vec, %esi
1:	cmpl $0, (%esi)
	jne 2f
	cmpl $0, 4(%esi)
	jne 2f
	cmpl $0, 12(%esi)
	je 8f
2:	movl $ll_fns, %edi
3:	movl (%edi), %ebx
	testl %ebx, %ebx
	jz 7f
	movl (%esi), %eax
	movl %eax, gpr+4*8
	movl 4(%esi), %eax
	movl %eax, gpr+5*8
	movl 8(%esi), %eax
	movl %eax, gpr+6*8
	movl 12(%esi), %eax
	movl %eax, gpr+7*8
	movl $0x55555555, gpr+2*8
	movl $0x55555555, gpr+3*8
	movl $1000000, cyc_left
	call *%ebx
	DMSG "lltest "
	DHEX %eax
	DMSG " "
	DHEX gpr+2*8
	DMSG " "
	DHEX gpr+3*8
	DMSG " cyc "
	DHEX cyc_left
	DNL
	addl $4, %edi
	jmp 3b
7:	addl $16, %esi
	jmp 1b
8:	movl ll_ssp, %eax
	movl %eax, gpr+29*8
	popal
9:	ret
	.endif

# rd4(eax=guest address) -> CF clear and eax = phys of an aligned RDRAM word
rd4:
	testl $3, %eax
	jnz 9f
	movl $4, %ecx
	jmp rd_range
9:	stc
	ret

# hle_enqueue -- __osEnqueueThread(a0 = OSThread **queue, a1 = thread):
# after the last thread of priority >= a1's (the run queues end in the
# idle thread, priority -1): a1->next = p->next, p->next = a1 (p the
# queue head first), a1->queue = a0.  12 + 6 per step guest instructions.
# Every pointer an aligned RDRAM word (else declined, before any store);
# the stores go through code_write, as the guest's would.
hle_enqueue:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl gpr+5*8, %eax		# a1: next 0, priority 4, queue 8
	call rd4
	jc 9f
	movl %eax, %edi
	leal 12(%eax), %edx
	cmpl rdram_eff, %edx
	ja 9f
	movl rdram+4(%edi), %ebp	# its priority
	movl gpr+4*8, %eax
	call rd4
	jc 9f
	movl %eax, %ebx			# p (phys): the head
	xorl %esi, %esi			# steps
1:	movl rdram(%ebx), %eax		# t8 = p->next
	call rd4
	jc 9f
	cmpl %ebp, rdram+4(%eax)	# t8->priority < a1's: here
	jl 2f
	movl %eax, %ebx
	incl %esi
	cmpl $100000, %esi
	jb 1b
	jmp 9f
2:	leal (%esi,%esi,2), %eax	# 6 per step beyond hle_cyc
	addl %eax, %eax
	.ifdef INL_EDGE
	VERIFY_FIT 12
	.endif
	subl %eax, cyc_left
	movl rdram(%ebx), %eax		# a1->next = p->next
	movl %eax, rdram(%edi)
	movl %edi, %eax
	call code_write
	movl gpr+5*8, %eax		# p->next = a1
	movl %eax, rdram(%ebx)
	movl %ebx, %eax
	call code_write
	movl gpr+4*8, %eax		# a1->queue = a0
	movl %eax, rdram+8(%edi)
	leal 8(%edi), %eax
	call code_write
	movl $1, %eax
	jmp 10f
9:	xorl %eax, %eax
10:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# hle_strcmp -- strcmp(a0, a1) of Paper Mario's libc: v0 = c1 - c2 at the
# first difference (unsigned bytes), 0 at a common end (low word, as its
# subu / addu); 9 guest instructions per equal byte before that, 11 for
# the last.  Either string reaching the end of RDRAM: declined.
hle_strcmp:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+4*8, %eax
	movl $1, %ecx
	call rd_range
	jc 9f
	movl %eax, %esi
	movl gpr+5*8, %eax
	movl $1, %ecx
	call rd_range
	jc 9f
	movl %eax, %edi
	movl rdram_eff, %ebx		# bytes left in RDRAM for both
	subl %esi, %ebx
	movl rdram_eff, %eax
	subl %edi, %eax
	cmpl %eax, %ebx
	jb 1f
	movl %eax, %ebx
1:	xorl %ecx, %ecx			# i
2:	cmpl %ebx, %ecx
	jae 9f
	leal (%esi,%ecx), %edx
	xorl $3, %edx
	movzbl rdram(%edx), %eax
	leal (%edi,%ecx), %edx
	xorl $3, %edx
	movzbl rdram(%edx), %edx
	subl %edx, %eax
	jnz 3f				# differ: c1 - c2
	cmpl $0, %edx
	je 3f				# both end: 0
	incl %ecx
	jmp 2b
3:	leal (%ecx,%ecx,8), %ecx	# 9 i (+ 11 = hle_cyc)
	.ifdef INL_EDGE
	xchgl %eax, %ecx
	VERIFY_FIT 11
	xchgl %eax, %ecx
	.endif
	movl %eax, gpr+2*8
	subl %ecx, cyc_left
	movl $1, %eax
	jmp 10f
9:	xorl %eax, %eax
10:	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ threads
# libultra's __osDispatchThread and __osEnqueueAndYield, natively.  The
# globals they use are taken from the guest code itself (see match_dispatch
# / match_yield): the run queue, __osRunningThread, __OSGlobalIntMask, the
# RCP interrupt-mask table, and in some SDKs a profiler hook / previous
# thread variable.  OSThread: next 0, priority 4, queue 8, state 0x10 (u16),
# fp 0x18, context 0x20: at..t9 (1..25), gp sp s8 ra (28..31) as u64, lo
# 0x108, hi 0x110, sr 0x118, pc 0x11c, rcp 0x128, fpcsr 0x12c, f0..f30
# (even, u64) from 0x130.  Status, EPC and FCR31 go through the COP0/COP1
# helpers and the RCP mask through mem_w32, so their side effects are the
# usual ones; the routine ends with op_eret (pc set) and the caller leaves
# for the dispatcher.

	.set C_SR, 0x118
	.set C_PC, 0x11C
	.set C_RCP, 0x128
	.set C_FPCSR, 0x12C
	.set C_FP, 0x130

	.bss
d_R:	.space 4		# &run queue head
d_T:	.space 4		# &__osRunningThread
d_M:	.space 4		# &__OSGlobalIntMask
d_H:	.space 4		# &profiler hook (0: none)
d_I:	.space 4		# __osRcpImTable
y_P:	.space 4		# &previous-thread variable (0: none)
m_R:	.space 4		# (a match in progress)
m_T:	.space 4
m_M:	.space 4
m_H:	.space 4
m_I:	.space 4
m_P:	.space 4
	.text

	.section .rodata
	# context offset of GPR n (0: not saved / restored)
ctx_off:	.long 0, 0x20, 0x28, 0x30, 0x38, 0x40, 0x48, 0x50
	.long 0x58, 0x60, 0x68, 0x70, 0x78, 0x80, 0x88, 0x90
	.long 0x98, 0xA0, 0xA8, 0xB0, 0xB8, 0xC0, 0xC8, 0xD0
	.long 0xD8, 0xE0, 0, 0, 0xE8, 0xF0, 0xF8, 0x100
	.text

# kseg0_ok(eax=guest pointer) -> CF clear if a word-aligned KSEG0 RDRAM
# address (then the host address is the same)
kseg0_ok:
	testl $3, %eax
	jnz 9f
	leal -0x80000000+0x200(%eax), %ecx
	cmpl rdram_eff, %ecx
	jae 9f
	clc
	ret
9:	stc
	ret

# pair(edx=lui word, ecx=addiu/lw/sw word) -> eax = hi << 16 + sext(lo)
pair:
	movl %edx, %eax
	shll $16, %eax
	movswl %cx, %ecx
	addl %ecx, %eax
	ret

# find_pair(esi=code, ebx=index, edx=addiu opcode prefix, ecx=lui prefix)
# -> eax = constant from the nearest addiu (with that prefix) at or before
# word ebx and its lui before it (up to 6 back); CF set if none
find_pair:
	pushl %edi
	movl $11, %edi			# the addiu: up to 10 back
1:	decl %edi
	jz 9f
	movl (%esi,%ebx,4), %eax
	shrl $16, %eax
	cmpl %edx, %eax
	je 2f
	decl %ebx
	jmp 1b
2:	pushl (%esi,%ebx,4)		# the addiu; now its lui, up to 6 before
	movl $7, %edi
3:	decl %ebx
	decl %edi
	jz 8f
	movl (%esi,%ebx,4), %eax
	shrl $16, %eax
	cmpl %ecx, %eax
	jne 3b
	movl (%esi,%ebx,4), %edx
	popl %ecx
	call pair
	popl %edi
	clc
	ret
8:	addl $4, %esp
9:	popl %edi
	stc
	ret

# match_dispatch(eax=entry) -> CF clear and d_* set if __osDispatchThread
	.globl match_dispatch
match_dispatch:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	call kseg0_ok
	jc 9f
	movl (%esi), %eax		# lui a0, R ; jal __osPopThread ; addiu a0, a0, R
	shrl $16, %eax
	cmpl $0x3C04, %eax
	jne 9f
	movl 8(%esi), %eax
	shrl $16, %eax
	cmpl $0x2484, %eax
	jne 9f
	movl (%esi), %edx
	movl 8(%esi), %ecx
	call pair
	movl %eax, m_R
	movl 12(%esi), %eax		# lui at, T ; sw v0, T(at)
	shrl $16, %eax
	cmpl $0x3C01, %eax
	jne 9f
	movl 16(%esi), %eax
	shrl $16, %eax
	cmpl $0xAC22, %eax
	jne 9f
	movl 12(%esi), %edx
	movl 16(%esi), %ecx
	call pair
	movl %eax, m_T
	cmpl $0x24080004, 20(%esi)	# state = OS_STATE_RUNNING
	jne 9f
	cmpl $0xA4480010, 24(%esi)
	jne 9f
	movl $7, %ebx			# andi t0, t0, 0xff00: the mask load before it
1:	cmpl $0x3108FF00, (%esi,%ebx,4)
	je 2f
	incl %ebx
	cmpl $40, %ebx
	jb 1b
	jmp 9f
2:	movl %ebx, %edi
	movl $0x2508, %edx
	movl $0x3C08, %ecx
	call find_pair
	jc 9f
	movl %eax, m_M
	movl $0, d_H			# a profiler hook (jalr t0) before it?
	movl $7, %ebx
3:	cmpl %edi, %ebx
	jae 5f
	cmpl $0x0100F809, (%esi,%ebx,4)
	je 4f
	incl %ebx
	jmp 3b
4:	decl %ebx			# its pointer: the lui/addiu t0 before it
	movl $0x2508, %edx
	movl $0x3C08, %ecx
	call find_pair
	jc 9f
	movl %eax, m_H
5:	movl %edi, %ebx			# the RCP mask table: addu k1, k1, k0
6:	cmpl $0x037AD821, (%esi,%ebx,4)
	je 7f
	incl %ebx
	cmpl $170, %ebx
	jb 6b
	jmp 9f
7:	decl %ebx
	movl $0x275A, %edx
	movl $0x3C1A, %ecx
	call find_pair
	jc 9f
	movl %eax, m_I
	xorl %ebx, %ebx			# and an eret
8:	cmpl $0x42000018, (%esi,%ebx,4)
	je 10f
	incl %ebx
	cmpl $180, %ebx
	jb 8b
9:	stc
	jmp 11f
10:	movl m_R, %eax			# matched: commit (a partial match leaves
	movl %eax, d_R			# the globals of earlier hooks alone)
	movl m_T, %eax
	movl %eax, d_T
	movl m_M, %eax
	movl %eax, d_M
	movl m_H, %eax
	movl %eax, d_H
	movl m_I, %eax
	movl %eax, d_I
	clc
11:	popl %edi
	popl %esi
	popl %ebx
	ret

# match_yield(eax=entry) -> CF clear if __osEnqueueAndYield (and its
# __osDispatchThread matched: d_* set, y_P)
	.globl match_yield
match_yield:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	call kseg0_ok
	jc 9f
	movl (%esi), %eax		# lui a1, T ; lw a1, T(a1)
	shrl $16, %eax
	cmpl $0x3C05, %eax
	jne 9f
	movl 4(%esi), %eax
	shrl $16, %eax
	cmpl $0x8CA5, %eax
	jne 9f
	movl (%esi), %edx
	movl 4(%esi), %ecx
	call pair
	movl %eax, %edi			# T
	movl $0, m_P			# lui at, P ; sw a1, P(at)?
	movl 8(%esi), %eax
	shrl $16, %eax
	cmpl $0x3C01, %eax
	jne 1f
	movl 12(%esi), %eax
	shrl $16, %eax
	cmpl $0xAC25, %eax
	jne 1f
	movl 8(%esi), %edx
	movl 12(%esi), %ecx
	call pair
	movl %eax, m_P
1:	xorl %ebx, %ebx			# mfc0 t0, Status ; ori t0, t0, 2
2:	cmpl $0x40086000, (%esi,%ebx,4)
	je 3f
	incl %ebx
	cmpl $6, %ebx
	jb 2b
	jmp 9f
3:	movl $40, %ebx			# j __osDispatchThread near the end
4:	movl (%esi,%ebx,4), %eax
	movl %eax, %edx
	shrl $26, %edx
	cmpl $2, %edx
	je 5f
	incl %ebx
	cmpl $90, %ebx
	jb 4b
	jmp 9f
5:	andl $0x03FFFFFF, %eax
	shll $2, %eax
	movl %esi, %edx
	andl $0xF0000000, %edx
	orl %edx, %eax
	call match_dispatch
	jc 9f
	cmpl d_T, %edi
	jne 9f
	movl m_P, %eax
	movl %eax, y_P
	clc
	jmp 10f
9:	stc
10:	popl %edi
	popl %esi
	popl %ebx
	ret

# os_dispatch -- native __osDispatchThread (eax = 1 done, 0 declined)
	.globl os_dispatch
os_dispatch:
	pushl %ebx
	call disp_check
	jc 9f
	call disp_core
	movl $1, %eax
	popl %ebx
	ret
9:	xorl %eax, %eax
	popl %ebx
	ret

# disp_check -> CF set if the native dispatch must not run (a profiler
# hook set, a queue head that is not plain RDRAM)
disp_check:
	movl d_H, %eax
	testl %eax, %eax
	jz 1f
	cmpl $0, (%eax)
	jne 9f
1:	movl d_R, %eax
	call kseg0_ok
	jc 9f
	movl d_R, %eax
	movl (%eax), %eax
	call kseg0_ok
	jc 9f
	movl d_T, %eax
	call kseg0_ok
	jc 9f
	movl d_M, %eax
	call kseg0_ok
	ret
9:	stc
	ret

# disp_core -- pop the run queue and run its head (keeps esi, edi)
disp_core:
	pushl %esi
	movl d_R, %ecx			# __osPopThread
	movl (%ecx), %ebx
	movl (%ebx), %eax
	movl %eax, (%ecx)
	movl d_T, %ecx			# __osRunningThread = t; state = RUNNING
	movl %ebx, (%ecx)
	movw $4, 0x12(%ebx)		# (u16 at 0x10: host halfword at ^2)
	movl C_SR(%ebx), %eax		# Status: the thread's, interrupt mask merged
	movl d_M, %ecx
	movl (%ecx), %edx
	andl $0xFF00, %edx
	movl %eax, %ecx
	andl $0xFF00, %ecx
	andl %edx, %ecx
	andl $0xFFFF00FF, %eax
	orl %ecx, %eax
	movl %eax, gpr+27*8
	movl $0x409B6000, %eax		# mtc0 k1, Status
	xorl %edx, %edx
	call op_mtc0
	movl $1, %esi			# GPRs (64-bit: high word first in RDRAM)
1:	movl ctx_off(,%esi,4), %ecx
	testl %ecx, %ecx
	jz 2f
	movl 4(%ebx,%ecx), %eax
	movl (%ebx,%ecx), %edx
	movl %eax, gpr(,%esi,8)
	movl %edx, gpr+4(,%esi,8)
	movl %eax, gpr_tag(,%esi,4)
2:	incl %esi
	cmpl $32, %esi
	jb 1b
	movl 0x10C(%ebx), %eax		# lo, hi
	movl %eax, r_lo
	movl 0x108(%ebx), %eax
	movl %eax, r_lo+4
	movl 0x114(%ebx), %eax
	movl %eax, r_hi
	movl 0x110(%ebx), %eax
	movl %eax, r_hi+4
	movl C_PC(%ebx), %eax		# EPC
	movl %eax, gpr+27*8
	movl $0x409B7000, %eax		# mtc0 k1, EPC
	xorl %edx, %edx
	call op_mtc0
	cmpl $0, 0x18(%ebx)		# the FPU, if the thread uses it
	je 4f
	movl C_FPCSR(%ebx), %eax
	movl %eax, gpr+27*8
	movl $0x44DBF800, %eax		# ctc1 k1, FCR31
	xorl %edx, %edx
	call op_ctc1
	xorl %esi, %esi
3:	movl %esi, %eax			# ldc1 f(2i): 64-bit view per FR
	movl $1, %edx
	call fpr_addr
	movl C_FP+4(%ebx,%esi,4), %edx
	movl %edx, (%eax)
	movl C_FP(%ebx,%esi,4), %edx
	movl %edx, 4(%eax)
	addl $2, %esi
	cmpl $32, %esi
	jb 3b
4:	movl C_RCP(%ebx), %eax		# RCP mask: table[rcp & (mask >> 16)]
	movl d_M, %ecx
	movl (%ecx), %edx
	shrl $16, %edx
	andl %edx, %eax
	addl %eax, %eax
	addl d_I, %eax
	xorl $2, %eax
	movzwl (%eax), %edx
	movl %edx, gpr+27*8		# (k0 / k1 as the guest code leaves them)
	movl $0xA430000C, gpr+26*8
	movl $0xA430000C, %eax
	xorl %ecx, %ecx
	call mem_w32
	movl $0x42000018, %eax		# eret
	xorl %edx, %edx
	call op_eret
	popl %esi
	ret

# os_yield -- native __osEnqueueAndYield(a0 = queue or 0): save the running
# thread's callee-saved context, enqueue it, dispatch
	.globl os_yield
os_yield:
	pushl %ebx
	pushl %esi
	pushl %edi
	call disp_check
	jc 9f
	movl d_T, %eax			# a1 = running thread
	movl (%eax), %ebx
	movl %ebx, %eax
	call kseg0_ok
	jc 9f
	movl gpr+4*8, %edi		# a0 = queue (0: none)
	testl %edi, %edi
	jz 1f
	movl %edi, %eax
	call kseg0_ok
	jc 9f
	movl (%edi), %eax
	call kseg0_ok
	jc 9f
1:	movl gpr+31*8, %eax		# resume at ra; callee-saved registers
	movl $0, cy_all
	call ctx_switch
	movl $1, %eax
	jmp 14f
9:	xorl %eax, %eax
14:	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ Yay0
# hle_yay0 -- the Yay0 decoder (a0 = compressed data, a1 = destination):
# header { "Yay0", size, link offset, chunk offset }, then 32-bit mask words
# (1: a literal byte from the chunk stream; 0: a 16-bit link from the link
# stream, length (link >> 12) + 2 or, if 0, chunk byte + 18, copied from
# dst - (link & 0xFFF) - 1).  Word-native memory: byte a at host a ^ 3.
# Every access stays inside RDRAM (physical addresses are masked).
	.globl yay0_rec
	.bss
yay0_rec:	.space 4		# profile builds: record counting its work
y0_end:	.space 4
y0_dst:	.space 4
	.text
	.ifdef YAY0_CHECK
	.set DSTB, y0_shadow
	.else
	.set DSTB, rdram
	.endif
	.macro RB reg, dst		# \dst = byte at physical \reg (zero-extended)
	movl \reg, %edx
	andl $RDRAM_SIZE-1, %edx
	xorl $3, %edx
	movzbl rdram(%edx), \dst
	.endm
hle_yay0:
	.ifdef YAY0_CHECK
	call y0_compare			# the previous call's two results
	.endif
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl gpr+4*8, %eax		# compressed data: the 16-byte header
	movl $16, %ecx
	call rd_range
	jc 9f
	movl %eax, %esi			# esi = src (physical)
	movl rdram+4(%esi), %ecx	# size
	movl gpr+5*8, %eax
	call rd_range
	jc 9f
	movl %eax, %edi			# edi = dst (physical)
	movl %ecx, %eax
	addl %edi, %eax
	movl %eax, y0_end
	movl %edi, y0_dst
	movl rdram+8(%esi), %ebx
	addl %esi, %ebx			# ebx = link stream
	movl rdram+12(%esi), %ebp
	addl %esi, %ebp			# ebp = chunk stream
	addl $16, %esi			# esi = mask words
	xorl %ecx, %ecx			# ch = bits left; mask kept in y0 below
	testl %eax, %eax
	cmpl %edi, y0_end
	je 8f
1:	testb %cl, %cl			# a new mask word
	jnz 2f
	movl %esi, %eax
	andl $RDRAM_SIZE-4, %eax
	movl rdram(%eax), %eax
	movl %eax, y0_mask
	addl $4, %esi
	movb $32, %cl
2:	testl $0x80000000, y0_mask
	jz 3f
	RB %ebp, %eax			# literal
	incl %ebp
	movl %edi, %edx
	andl $RDRAM_SIZE-1, %edx
	xorl $3, %edx
	movb %al, DSTB(%edx)
	incl %edi
	jmp 6f
3:	movl %ebx, %edx			# link: 16 bits at physical ebx
	andl $RDRAM_SIZE-2, %edx
	xorl $2, %edx
	movzwl rdram(%edx), %eax
	addl $2, %ebx
	pushl %ecx
	movl %eax, %ecx
	shrl $12, %ecx			# length code
	andl $0xFFF, %eax
	pushl %esi
	movl %edi, %esi
	subl %eax, %esi
	decl %esi			# esi = source
	testl %ecx, %ecx
	jnz 4f
	RB %ebp, %ecx			# long: chunk byte + 18
	incl %ebp
	addl $18, %ecx
	jmp 5f
4:	addl $2, %ecx
5:	movl %esi, %edx			# copy (may overlap: byte by byte)
	andl $RDRAM_SIZE-1, %edx
	xorl $3, %edx
	movzbl DSTB(%edx), %eax
	incl %esi
	movl %edi, %edx
	andl $RDRAM_SIZE-1, %edx
	xorl $3, %edx
	movb %al, DSTB(%edx)
	incl %edi
	decl %ecx
	jnz 5b
	popl %esi
	popl %ecx
6:	shll $1, y0_mask
	decb %cl
	cmpl y0_end, %edi
	jne 1b
8:
	.ifdef YAY0_CHECK		# decoded into the shadow: let the guest
	movl %edi, y0_cend		# decode too, compare at the next call
	movl $1, y0_pending
	cmpl $10, y0_dumps		# and dump input / output for tools/yay0.py
	jae 9f
	movl y0_dumps, %eax		# (y0inN / y0outN)
	addb $'0', %al
	movb %al, n_y0in+4
	movb %al, n_y0out+5
	incl y0_dumps
	movl gpr+4*8, %edx
	andl $RDRAM_SIZE-1, %edx
	addl $rdram, %edx
	movl $0x10000, %ecx
	movl $n_y0in, %eax
	call dbg_blob
	movl y0_dst, %edx		# (whole words around the output)
	andl $RDRAM_SIZE-4, %edx
	movl y0_cend, %ecx
	addl $3, %ecx
	andl $RDRAM_SIZE-4, %ecx
	subl %edx, %ecx
	addl $y0_shadow, %edx
	movl $n_y0out, %eax
	call dbg_blob
	jmp 9f
	.endif
	movl y0_dst, %eax		# written range: code tracking, a charge
	movl %edi, %ecx
	subl %eax, %ecx
	pushl %ecx
	call code_range_written
	popl %ecx
	.ifdef PROFILE			# (about 8 host instructions per byte)
	movl yay0_rec, %eax
	testl %eax, %eax
	jz 7f
	leal (,%ecx,8), %edx
	addl %edx, (%eax)
7:
	.endif
	shrl $3, %ecx
	subl %ecx, cyc_left
	movl $1, %eax
	jmp 10f
9:	xorl %eax, %eax
10:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret
	.bss
y0_mask:	.space 4
	.text

	.ifdef YAY0_CHECK
	.bss
y0_shadow:	.space RDRAM_SIZE
y0_pending:	.space 4
y0_cend:	.space 4
y0_bad:		.space 4
y0_dumps:	.space 4
	.data
n_y0in:	.asciz "y0in0.bin"
n_y0out: .asciz "y0out0.bin"
	.bss
	.text
y0_compare:
	cmpl $0, y0_pending
	je 9f
	movl $0, y0_pending
	pushl %esi
	movl y0_dst, %esi
	xorl %ecx, %ecx
1:	cmpl y0_cend, %esi
	jae 2f
	movl %esi, %edx
	andl $RDRAM_SIZE-1, %edx
	movb rdram(%edx), %al
	cmpb y0_shadow(%edx), %al
	je 3f
	incl %ecx
3:	incl %esi
	jmp 1b
2:	DMSG "yay0 check: "
	DHEX y0_dst
	DMSG " .. "
	DHEX y0_cend
	DMSG " bad bytes "
	DHEX %ecx
	DNL
	popl %esi
9:	ret
	.endif

# ------------------------------------------------------------------ exceptions
# libultra's __osException entry, natively: from its first instruction up
# to "mfc0 t0, Cause" (where the cause is handled; the guest code goes on
# from there).  The save area S gets at, Status, t0..t2 and fp = 0 as in the
# guest; the running thread gets at / Status / t0..t2 copied from S, every
# other saved GPR (64-bit), lo, hi, Status and RCP mask merged with
# __OSGlobalIntMask, EPC, and fpcsr + even FPRs if it uses the FPU.  Status
# loses EXL / IE through op_mtc0.  k0 = the thread, k1 = merged Status and
# at / t2..t4 are left as the guest leaves them (the cause handling reads
# k0, k1 and its own t0).  Matched by shape: the SDK variants in the corpus
# share the opening; one with a debugger check (MP3) does not match.
	.bss
e_S:	.space 4		# save area (__osThreadSave)
e_T:	.space 4		# &__osRunningThread
e_M:	.space 4		# &__OSGlobalIntMask
e_RES:	.space 4		# resume: the "mfc0 t0, Cause"
m_S:	.space 4		# (match in progress)
m_X:	.space 4
m_E:	.space 4
	.section .rodata
exc_words:	.long 0xff410020, 0x401b6000, 0xaf5b0118, 0x2401fffc, 0x0361d824
	.long 0x409b6000, 0xff480058, 0xff490060, 0xff4a0068, 0xaf400018, 0x40086800
	# the GPRs saved directly into the thread (at and t0..t2 come from S)
exc_regs:	.long 2, 3, 4, 5, 6, 7, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20
	.long 21, 22, 23, 24, 25, 28, 29, 30, 31, 0
	.text

# match_exc(eax=entry) -> CF clear and e_* set if __osException
	.globl match_exc
match_exc:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl %eax, %esi
	call kseg0_ok
	jc 9f
	movl (%esi), %eax		# lui k0, S ; addiu k0, k0, S
	shrl $16, %eax
	cmpl $0x3C1A, %eax
	jne 9f
	movl 4(%esi), %eax
	shrl $16, %eax
	cmpl $0x275A, %eax
	jne 9f
	movl (%esi), %edx
	movl 4(%esi), %ecx
	call pair
	movl %eax, m_S
	xorl %ebx, %ebx			# the fixed opening
1:	movl exc_words(,%ebx,4), %eax
	cmpl 8(%esi,%ebx,4), %eax
	jne 9f
	incl %ebx
	cmpl $11, %ebx
	jb 1b
	movl 52(%esi), %eax		# addu / or t0, k0, zero
	andl $0xFFFFFFF0, %eax
	cmpl $0x03404020, %eax
	jne 9f
	movl 56(%esi), %eax		# lui k0, T ; lw k0, T(k0)
	shrl $16, %eax
	cmpl $0x3C1A, %eax
	jne 9f
	movl 60(%esi), %eax
	shrl $16, %eax
	cmpl $0x8F5A, %eax
	jne 9f
	movl 56(%esi), %edx
	movl 60(%esi), %ecx
	call pair
	movl %eax, m_X			# (T)
	movl $16, %ebx			# the mask pointer: lui/addiu t0, lw t0, 0(t0)
2:	cmpl $0x8D080000, (%esi,%ebx,4)
	je 3f
	incl %ebx
	cmpl $120, %ebx
	jb 2b
	jmp 9f
3:	decl %ebx
	movl $0x2508, %edx
	movl $0x3C08, %ecx
	call find_pair
	jc 9f
	movl %eax, m_E			# (M)
	movl $16, %ebx			# resume: mfc0 t0, Cause ; sw t0, 0x120(k0)
4:	cmpl $0x40086800, (%esi,%ebx,4)
	jne 5f
	cmpl $0xAF480120, 4(%esi,%ebx,4)
	je 6f
5:	incl %ebx
	cmpl $160, %ebx
	jb 4b
	jmp 9f
6:	leal (%esi,%ebx,4), %eax
	movl %eax, e_RES
	movl m_S, %eax			# commit
	movl %eax, e_S
	movl m_X, %eax
	movl %eax, e_T
	movl m_E, %eax
	movl %eax, e_M
	clc
	jmp 10f
9:	stc
10:	popl %edi
	popl %esi
	popl %ebx
	ret

# sd64(esi=guest register, edi=host address of the doubleword) -- the
# register's 64-bit value (high = tag == low ? stored high : sign)
sd64:
	movl gpr(,%esi,8), %eax
	movl %eax, 4(%edi)
	movl %eax, %edx
	sarl $31, %edx
	cmpl gpr_tag(,%esi,4), %eax
	jne 1f
	movl gpr+4(,%esi,8), %edx
1:	movl %edx, (%edi)
	ret

# os_exc -- the native __osException entry (eax = 1; pc = resume)
	.globl os_exc
os_exc:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl e_S, %eax			# plain RDRAM pointers only
	call kseg0_ok
	jc 99f
	movl e_T, %eax
	call kseg0_ok
	jc 99f
	movl e_M, %eax
	call kseg0_ok
	jc 99f
	movl e_T, %eax
	movl (%eax), %ebx		# ebx = running thread
	movl %ebx, %eax
	call kseg0_ok
	jc 99f
	movl e_S, %edi			# S: at, Status, t0..t2, fp = 0
	movl $1, %esi
	addl $0x20, %edi
	call sd64
	movl e_S, %edi
	movl cop0+12*4, %eax
	movl %eax, 0x118(%edi)
	movl $8, %esi
	addl $0x58, %edi
	call sd64
	movl $9, %esi
	addl $8, %edi
	call sd64
	movl $10, %esi
	addl $8, %edi
	call sd64
	movl e_S, %edi
	movl $0, 0x18(%edi)
	movl cop0+12*4, %eax		# Status & ~3 (k1), at = -4
	andl $~3, %eax
	movl %eax, gpr+27*8
	movl $-4, gpr+1*8
	movl $0x409B6000, %eax		# mtc0 k1, Status
	xorl %edx, %edx
	call op_mtc0
	movl e_S, %esi			# thread: at, Status / pc, t0..t2 from S
	movl 0x20(%esi), %eax
	movl %eax, 0x20(%ebx)
	movl 0x24(%esi), %eax
	movl %eax, 0x24(%ebx)
	movl 0x118(%esi), %eax
	movl %eax, 0x118(%ebx)
	movl 0x11C(%esi), %eax
	movl %eax, 0x11C(%ebx)
	movl $0x58, %ecx
1:	movl (%esi,%ecx), %eax
	movl %eax, (%ebx,%ecx)
	addl $4, %ecx
	cmpl $0x70, %ecx
	jb 1b
	movl $exc_regs, %edi		# the other GPRs
	pushl %edi
2:	movl (%esp), %eax
	movl (%eax), %esi
	testl %esi, %esi
	jz 3f
	addl $4, (%esp)
	movl ctx_off(,%esi,4), %edi
	addl %ebx, %edi
	call sd64
	jmp 2b
3:	addl $4, %esp
	movl r_lo, %eax			# lo, hi
	movl %eax, 0x10C(%ebx)
	movl r_lo+4, %eax
	movl %eax, 0x108(%ebx)
	movl r_hi, %eax
	movl %eax, 0x114(%ebx)
	movl r_hi+4, %eax
	movl %eax, 0x110(%ebx)
	movl C_SR(%ebx), %eax		# Status merge (k1, at, t2..t4 as the guest)
	movl %eax, gpr+27*8
	movl %eax, %ecx
	andl $0xFF00, %ecx		# t1 = im
	jz 4f
	movl e_M, %edx
	movl (%edx), %edx		# mask
	pushl %edx
	notl %edx
	andl $0xFF00, %edx		# t2 = ~mask & 0xff00
	movl %edx, gpr+10*8
	orl %ecx, %edx			# t4 = im | t2
	movl %edx, gpr+12*8
	movl %eax, %esi
	andl $0xFFFF00FF, %esi
	orl %esi, %edx			# t3 = new Status in the context
	movl %edx, gpr+11*8
	movl %edx, C_SR(%ebx)
	popl %edx
	andl $0xFF00, %edx
	andl %edx, %ecx			# k1 = (sr & 0xffff00ff) | (im & mask)
	orl %ecx, %esi
	movl %esi, gpr+27*8
	movl $0xFFFF00FF, gpr+1*8
4:	movl mi_regs+12, %ecx		# RCP mask
	testl %ecx, %ecx
	jz 5f
	movl e_M, %edx
	movl (%edx), %edx
	shrl $16, %edx
	notl %edx
	andl $0x3F, %edx
	movl C_RCP(%ebx), %eax
	movl %eax, gpr+12*8		# (t4 = the saved rcp)
	andl %eax, %edx
	orl %edx, %ecx
	movl %ecx, C_RCP(%ebx)
	movl $-1, gpr+1*8
5:	movl cop0+14*4, %eax		# EPC
	movl %eax, C_PC(%ebx)
	cmpl $0, 0x18(%ebx)		# FPU: fpcsr and the even FPRs
	je 7f
	movl fcr31, %eax
	movl %eax, C_FPCSR(%ebx)
	xorl %esi, %esi
6:	movl %esi, %eax
	movl $1, %edx
	call fpr_addr
	movl 4(%eax), %edx
	movl %edx, C_FP(%ebx,%esi,4)
	movl (%eax), %edx
	movl %edx, C_FP+4(%ebx,%esi,4)
	addl $2, %esi
	cmpl $32, %esi
	jb 6b
7:	movl %ebx, gpr+26*8		# k0 = the thread
	movl e_RES, %eax		# on with the cause handling
	movl %eax, pc
	movl $1, %eax
	jmp 98f
99:	xorl %eax, %eax
98:	popl %edi
	popl %esi
	popl %ebx
	ret

# ------------------------------------------------------------------ libultra
# Native replacements matched by masked words.  Each returns eax = 1 when it
# did the call (v0 etc. set), 0 to decline: the guest routine then runs, so
# whatever needs the thread machinery (blocking, waking a thread, the TLB)
# is left to it.  Reads are all checked before anything is written.

# set_v0(eax) -- v0 = eax, sign-extended (tag = low: high word valid)
set_v0:
	movl %eax, gpr+2*8
	movl %eax, gpr_tag+2*4
	sarl $31, %eax
	movl %eax, gpr+2*8+4
	movl gpr+2*8, %eax
	ret

# set_lohi(eax = lo, edx = hi) -- as the guest's DIV leaves them
set_lohi:
	movl %eax, r_lo
	sarl $31, %eax
	movl %eax, r_lo+4
	movl %edx, r_hi
	sarl $31, %edx
	movl %edx, r_hi+4
	ret

# hle_v2p -- osVirtualToPhysical(a0): KSEG0 / KSEG1 -> a0 & 0x1FFFFFFF (the
# TLB case declines: __osProbeTLB)
hle_v2p:
	movl gpr+4*8, %eax
	leal -0x80000000(%eax), %edx
	cmpl $0x40000000, %edx
	jae 9f
	andl $0x1FFFFFFF, %eax
	call set_v0
	movl $1, %eax
	ret
9:	xorl %eax, %eax
	ret

# mq_load -- %ebx = host address of the OSMesgQueue at a0 (CF: not RDRAM)
#   0 mtqueue, 4 fullqueue, 8 validCount, 12 first, 16 msgCount, 20 msg
mq_load:
	movl gpr+4*8, %eax
	movl $24, %ecx
	call rd_range
	jc 9f
	leal rdram(%eax), %ebx
9:	ret

# q_empty(eax = guest OSThread * queue head) -> CF clear, ZF set if no
# thread waits (head->next == NULL); CF set: not RDRAM
q_empty:
	movl $4, %ecx
	call rd_range
	jc 9f
	cmpl $0, rdram(%eax)
	clc
9:	ret

# hle_sendmesg -- osSendMesg(a0 = mq, a1 = msg, a2 = flag): also when it
# blocks (BLOCK on a full queue: the thread waits on fullqueue and retries
# the call when woken) or wakes a WAITING receiver (which may preempt)
	.bss
mq_wk:		.space 4		# a thread to wake once the queue is updated
	.text
hle_sendmesg:
	pushl %edi
	pushl %ebx
	pushl %esi
	call mq_load
	jc 8f
	movl 16(%ebx), %esi		# msgCount
	movl 8(%ebx), %eax
	cmpl %esi, %eax			# validCount >= msgCount: full
	jl 1f
	cmpl $0, gpr+6*8		# NOBLOCK: -1
	je 2f
	cmpl $1, gpr+6*8		# BLOCK: wait on fullqueue, retry later
	jne 8f
	call disp_check
	jc 8f
	call thr_ok
	jc 8f
	movl gpr+4*8, %edi
	addl $4, %edi
	movl hle_epc, %eax
	movw $8, %cx			# OS_STATE_WAITING
	call yield_now
	movl $2, %eax
	jmp 6f
2:	movl $-1, %eax
	call set_v0
	jmp 7f
1:	testl %esi, %esi		# (the divide's traps are the guest's)
	jle 8f
	movl $0, mq_wk
	movl (%ebx), %eax		# a receiver waits: it must be WAITING
	call q_empty
	jc 8f
	jz 3f
	call disp_check
	jc 8f
	movl gpr+4*8, %eax
	call wake_check
	jc 8f
	movl $1, mq_wk
3:	movl 12(%ebx), %eax		# last = (first + validCount) % msgCount
	addl 8(%ebx), %eax
	cltd
	idivl %esi
	pushl %edx
	call set_lohi
	popl %edx
	movl 20(%ebx), %eax		# &msg[last]
	leal (%eax,%edx,4), %eax
	movl $4, %ecx
	call rd_range
	jc 8f				# (nothing written yet but lo / hi)
	movl gpr+5*8, %ecx
	movl %ecx, rdram(%eax)
	incl 8(%ebx)			# validCount++
	xorl %eax, %eax
	call set_v0
	cmpl $0, mq_wk			# wake the receiver (it may preempt us)
	je 7f
	movl gpr+4*8, %eax
	call wake
	cmpl $2, %eax
	jne 7f
	pushl %edi
	movl d_R, %edi			# __osEnqueueAndYield(&__osRunQueue)
	movl gpr+31*8, %eax		# (resume at ra: osSendMesg returned 0)
	movw $2, %cx			# OS_STATE_RUNNABLE
	call yield_now
	popl %edi
	movl $2, %eax
	jmp 6f
7:	movl $1, %eax
6:	popl %esi
	popl %ebx
	popl %edi
	ret
8:	xorl %eax, %eax
	popl %esi
	popl %ebx
	popl %edi
	ret

# hle_recvmesg -- osRecvMesg(a0 = mq, a1 = OSMesg *msg or NULL, a2 = flag):
# also when it blocks (waits on mtqueue, retries when woken) or wakes a
# WAITING sender
hle_recvmesg:
	pushl %ebx
	pushl %esi
	pushl %edi
	call mq_load
	jc 8f
	cmpl $0, 8(%ebx)		# empty
	jne 1f
	cmpl $0, gpr+6*8		# NOBLOCK: -1
	je 2f
	cmpl $1, gpr+6*8		# BLOCK: wait on mtqueue, retry later
	jne 8f
	call disp_check
	jc 8f
	call thr_ok
	jc 8f
	movl gpr+4*8, %edi
	movl hle_epc, %eax
	movw $8, %cx			# OS_STATE_WAITING
	call yield_now
	movl $2, %eax
	jmp 6f
2:	movl $-1, %eax
	call set_v0
	jmp 7f
1:	movl 16(%ebx), %esi		# msgCount
	testl %esi, %esi
	jle 8f
	movl $0, mq_wk
	movl 4(%ebx), %eax		# a sender waits: it must be WAITING
	call q_empty
	jc 8f
	jz 3f
	call disp_check
	jc 8f
	movl gpr+4*8, %eax
	addl $4, %eax
	call wake_check
	jc 8f
	movl $1, mq_wk
3:
	movl 12(%ebx), %eax		# &msg[first]
	shll $2, %eax
	addl 20(%ebx), %eax
	movl $4, %ecx
	call rd_range
	jc 8f
	movl %eax, %edi
	movl gpr+5*8, %eax		# the destination, if any
	testl %eax, %eax
	jz 2f
	movl $4, %ecx
	call rd_range
	jc 8f
	movl rdram(%edi), %ecx		# *msg = msg[first]
	movl %ecx, rdram(%eax)
2:	movl 12(%ebx), %eax		# first = (first + 1) % msgCount
	incl %eax
	cltd
	idivl %esi
	movl %edx, 12(%ebx)
	call set_lohi
	decl 8(%ebx)			# validCount--
	xorl %eax, %eax
	call set_v0
	cmpl $0, mq_wk			# wake the sender (it may preempt us)
	je 7f
	movl gpr+4*8, %eax
	addl $4, %eax
	call wake
	cmpl $2, %eax
	jne 7f
	movl d_R, %edi
	movl gpr+31*8, %eax		# (resume at ra: osRecvMesg returned 0)
	movw $2, %cx
	call yield_now
	movl $2, %eax
	jmp 6f
7:	movl $1, %eax
6:	popl %edi
	popl %esi
	popl %ebx
	ret
8:	xorl %eax, %eax
	popl %edi
	popl %esi
	popl %ebx
	ret

# hle_mtxcatf -- guMtxCatF(a0 = mf, a1 = nf, a2 = res): res = mf * nf, each
# element ((m0 n0 + m1 n1) + m2 n2) + m3 n3 in single precision as the
# guest's mul.s / add.s, through the guest's own temporary at sp - 64 (res
# may be mf or nf)
hle_mtxcatf:
	pushl %ebx
	pushl %esi
	pushl %edi
	pushl %ebp
	movl gpr+4*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %esi		# mf
	movl gpr+5*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edi		# nf
	movl gpr+6*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	pushl %eax			# res
	movl gpr+29*8, %eax
	subl $64, %eax
	movl $64, %ecx
	call rd_range
	popl %edx
	jc 8f
	leal rdram(%eax), %ebp		# temp
	leal rdram(%edx), %ebx		# res
	fldcw fpu_cw_s
	xorl %ecx, %ecx			# i * 16
1:	xorl %edx, %edx			# j * 4
2:	flds (%esi,%ecx)
	fmuls (%edi,%edx)
	flds 4(%esi,%ecx)
	fmuls 16(%edi,%edx)
	faddp
	flds 8(%esi,%ecx)
	fmuls 32(%edi,%edx)
	faddp
	flds 12(%esi,%ecx)
	fmuls 48(%edi,%edx)
	faddp
	leal (%ecx,%edx), %eax
	fstps (%ebp,%eax)
	addl $4, %edx
	cmpl $16, %edx
	jb 2b
	addl $16, %ecx
	cmpl $64, %ecx
	jb 1b
	fldcw fpu_cw
	xorl %ecx, %ecx			# res = temp
3:	movl (%ebp,%ecx), %eax
	movl %eax, (%ebx,%ecx)
	addl $4, %ecx
	cmpl $64, %ecx
	jb 3b
	movl $1, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %ebp
	popl %edi
	popl %esi
	popl %ebx
	ret

# hle_mtxf2l -- guMtxF2L(a0 = mf, a1 = m): s15.16 fixed point, the guest's
# mul.s by 65536 and trunc.w.s (x87: truncating fistp, as the recompiler's)
	.section .rodata
f2l_scale:	.float 65536.0
	.text
hle_mtxf2l:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl gpr+4*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %esi
	movl gpr+5*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edi
	subl $8, %esp
	xorl %ebx, %ebx			# 8 pairs
1:	fldcw fpu_cw_s
	flds (%esi,%ebx,8)
	fmuls f2l_scale
	flds 4(%esi,%ebx,8)
	fmuls f2l_scale
	fldcw fpu_cw_trunc
	fistpl 4(%esp)			# e2
	fistpl (%esp)			# e1
	movl (%esp), %eax
	movl 4(%esp), %edx
	movl %eax, %ecx			# integer parts
	andl $0xFFFF0000, %ecx
	pushl %edx
	shrl $16, %edx
	orl %edx, %ecx
	popl %edx
	movl %ecx, (%edi,%ebx,4)
	shll $16, %eax			# fractions
	andl $0xFFFF, %edx
	orl %edx, %eax
	movl %eax, 32(%edi,%ebx,4)
	incl %ebx
	cmpl $8, %ebx
	jb 1b
	addl $8, %esp
	fldcw fpu_cw
	movl $1, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# ctx_switch(ebx = running thread, edi = queue to enqueue it in or 0, eax =
# the pc it resumes at; cy_all: save every GPR, else the callee-saved ones)
# -- __osEnqueueAndYield's work: save the context, enqueue, dispatch the
# run queue's head
	.bss
cy_pc:		.space 4
cy_all:		.space 4
	.globl hle_epc
hle_epc:	.space 4		# the hooked routine's entry (emitted store)
	.text
ctx_switch:
	pushl %esi
	movl %eax, cy_pc
	movl y_P, %eax			# (SDKs with a previous-thread variable)
	testl %eax, %eax
	jz 2f
	movl %ebx, (%eax)
2:	movl cop0+12*4, %eax		# sr = Status | EXL
	orl $2, %eax
	movl %eax, C_SR(%ebx)
	movl $16, %esi			# s0..s7, gp, sp, s8, ra (64-bit, GETHI)
	cmpl $0, cy_all			# (or every GPR in the context)
	je 4f
	movl $1, %esi
	jmp 4f
3:	cmpl $24, %esi
	jne 4f
	cmpl $0, cy_all
	jne 4f
	movl $28, %esi
4:	movl ctx_off(,%esi,4), %ecx
	testl %ecx, %ecx
	jz 15f
	movl gpr(,%esi,8), %eax
	movl %eax, 4(%ebx,%ecx)
	movl %eax, %edx
	sarl $31, %edx
	cmpl gpr_tag(,%esi,4), %eax
	jne 5f
	movl gpr+4(,%esi,8), %edx
5:	movl %edx, (%ebx,%ecx)
15:	incl %esi
	cmpl $32, %esi
	jb 3b
	movl cy_pc, %eax		# pc
	movl %eax, C_PC(%ebx)
	cmpl $0, 0x18(%ebx)		# FPU: fpcsr, f20..f30
	je 7f
	movl fcr31, %eax
	movl %eax, C_FPCSR(%ebx)
	movl $20, %esi
6:	movl %esi, %eax
	movl $1, %edx
	call fpr_addr
	movl 4(%eax), %edx
	movl %edx, C_FP(%ebx,%esi,4)
	movl (%eax), %edx
	movl %edx, C_FP+4(%ebx,%esi,4)
	addl $2, %esi
	cmpl $32, %esi
	jb 6b
7:	movl C_SR(%ebx), %eax		# interrupt mask bits merged into sr
	movl %eax, %edx
	andl $0xFF00, %edx
	jz 8f
	movl d_M, %ecx
	movl (%ecx), %ecx
	notl %ecx
	andl $0xFF00, %ecx
	orl %ecx, %edx
	andl $0xFFFF00FF, %eax
	orl %edx, %eax
	movl %eax, C_SR(%ebx)
8:	movl mi_regs+12, %eax		# rcp = MI mask (+ masked-off saved bits)
	testl %eax, %eax
	jz 10f
	movl d_M, %ecx
	movl (%ecx), %ecx
	shrl $16, %ecx
	notl %ecx
	andl $0x3F, %ecx
	andl C_RCP(%ebx), %ecx
	orl %ecx, %eax
10:	movl %eax, C_RCP(%ebx)
	testl %edi, %edi		# __osEnqueueThread(a0, a1)
	jz 13f
	movl 4(%ebx), %edx		# priority
	movl %edi, %esi			# t9 = queue
11:	movl (%esi), %eax		# t8 = *t9
	cmpl %edx, 4(%eax)		# t8->priority < ours: insert before it
	jl 12f
	movl %eax, %esi
	jmp 11b
12:	movl %eax, (%ebx)
	movl %ebx, (%esi)
	movl %edi, 8(%ebx)
13:	call disp_core
	popl %esi
	ret

# enq_thread(eax = thread, edx = queue head address) -- __osEnqueueThread:
# before the first thread of lower priority (the tail sentinel has -1)
enq_thread:
	pushl %esi
	pushl %ebx
	movl %eax, %ebx
	movl 4(%ebx), %ecx
	movl %edx, %esi
1:	movl (%esi), %eax
	cmpl %ecx, 4(%eax)
	jl 2f
	movl %eax, %esi
	jmp 1b
2:	movl %eax, (%ebx)
	movl %ebx, (%esi)
	movl %edx, 8(%ebx)
	popl %ebx
	popl %esi
	ret

# thr_ok -> CF set unless the queue at a0 and the running thread are plain
# KSEG0 RDRAM (the thread code uses guest pointers as host addresses)
thr_ok:
	movl gpr+4*8, %eax
	call kseg0_ok
	jc 9f
	movl d_T, %eax
	movl (%eax), %eax
	call kseg0_ok
9:	ret

# wake_check(eax = queue head address) -> CF set: decline (the head thread
# is not WAITING, or a pointer is not plain RDRAM); else eax = the thread
wake_check:
	pushl %eax
	call thr_ok
	popl %eax
	jc 9f
	call kseg0_ok
	jc 9f
	movl (%eax), %eax		# t
	pushl %eax
	call kseg0_ok
	popl %eax
	jc 9f
	cmpw $8, 0x12(%eax)		# OS_STATE_WAITING (u16 at 0x10)
	jne 9f
	clc
	ret
9:	stc
	ret

# wake(eax = queue head address, thread known WAITING) -> eax = 1, or 2 if
# the running thread must yield to it: __osPopThread + osStartThread
wake:
	movl (%eax), %edx		# pop
	movl (%edx), %ecx
	movl %ecx, (%eax)
	movw $2, 0x12(%edx)		# OS_STATE_RUNNABLE
	movl %edx, %eax
	movl d_R, %edx
	call enq_thread
	movl d_T, %eax			# running->priority < run queue head's?
	movl (%eax), %eax
	movl 4(%eax), %ecx
	movl d_R, %edx
	movl (%edx), %edx
	movl $1, %eax
	cmpl 4(%edx), %ecx
	jge 1f
	movl $2, %eax
1:	ret

# yield_now(edi = queue, eax = resume pc, cx = state) -- the running thread
# leaves: state, every GPR saved (v0 as it stands), enqueued, dispatch
yield_now:
	pushl %ebx
	movl d_T, %edx
	movl (%edx), %ebx
	movw %cx, 0x12(%ebx)
	movl $1, cy_all
	call ctx_switch
	popl %ebx
	ret

# hle_setintmask -- osSetIntMask(a0 = mask): returns the old mask (Status
# IM/IE, the global mask, the MI mask), writes MI_INTR_MASK from
# __osRcpImTable and Status, through the guest's own t2 / t4.  The two
# globals come from the routine's lui/addiu and lui/lhu pairs (cached per
# entry).  Returns 2 with pc = ra: the dispatcher sees the Status write
# (an interrupt it unmasks is taken at the return, as after MTC0).
	.bss
si_epc:		.space 4
si_gm:		.space 4		# &__OSGlobalIntMask
si_tab:		.space 4		# __osRcpImTable
	.text
hle_setintmask:
	pushl %ebx
	pushl %esi
	pushl %edi
	movl hle_epc, %esi
	cmpl si_epc, %esi
	je 2f
	movl %esi, %eax
	call kseg0_ok
	jc 8f
	movl 8(%esi), %edx		# lui / addiu: the global mask
	movl 12(%esi), %ecx
	call pair
	movl %eax, %edi
	call kseg0_ok
	jc 8f
	movl 92(%esi), %edx		# lui / lhu: the table
	movl 100(%esi), %ecx
	call pair
	pushl %eax
	call kseg0_ok
	popl %eax
	jc 8f
	movl %eax, si_tab
	movl %edi, si_gm
	movl %esi, si_epc
2:	movl si_gm, %eax
	movl (%eax), %ebx		# t3 = global mask
	movl cop0+12*4, %edi		# t4 = Status
	movl %edi, %eax			# old: Status & 0xFF01 | ~t3 & 0xFF00
	andl $0xFF01, %eax
	movl %ebx, %ecx
	notl %ecx
	andl $0xFF00, %ecx
	orl %ecx, %eax
	movl mi_regs+12, %edx		# | (MI mask | masked-off bits) << 16
	testl %edx, %edx
	jz 3f
	movl %ebx, %ecx
	shrl $16, %ecx
	notl %ecx
	andl $0x3F, %ecx
	orl %ecx, %edx
3:	shll $16, %edx
	orl %edx, %eax
	call set_v0
	movl gpr+4*8, %eax		# MI_INTR_MASK = table[(a0 & t3 & 0x3F0000) >> 16]
	andl $0x3F0000, %eax
	andl %ebx, %eax
	shrl $15, %eax
	addl si_tab, %eax
	xorl $2, %eax
	movzwl (%eax), %edx
	movl %edx, gpr+10*8		# (t2)
	movl $0, gpr+10*8+4
	movl %edx, gpr_tag+10*4
	movl $0xA430000C, %eax
	xorl %ecx, %ecx
	call mem_w32
	movl gpr+4*8, %eax		# Status = Status & ~0xFF00 | (a0 & 0xFF01 & t3 & 0xFF00)
	andl $0xFF01, %eax
	movl %ebx, %ecx
	andl $0xFF00, %ecx
	andl %ecx, %eax
	andl $0xFFFF00FF, %edi
	orl %eax, %edi
	movl %edi, gpr+12*8		# mtc0 t4, Status
	movl %edi, gpr_tag+12*4
	sarl $31, %edi
	movl %edi, gpr+12*8+4
	movl $0x408C6000, %eax
	xorl %edx, %edx
	call op_mtc0
	movl gpr+31*8, %eax		# leave at ra through the dispatcher
	movl %eax, pc
	movl $2, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %edi
	popl %esi
	popl %ebx
	ret

# hle_rotatef -- guRotateF(a0 = mf, a1 = angle in degrees, a2/a3 = x, y,
# z at sp + 16; floats in integer registers, o32): libultra's rotation
# about the normalised axis, in x87 precision with fsincos (not the
# guest's sinf / cosf bit for bit), stored as singles
	.section .rodata
rot_dtor:	.double 0.017453292519943295
rot_one:	.float 1.0
	.bss
	.balign 8
rot_x:	.space 8
rot_y:	.space 8
rot_z:	.space 8
rot_s:	.space 8
rot_c:	.space 8
rot_t:	.space 8
	.text
	# ROTD v, other -- mf[d][d] = v*v + c*(1 - v*v)
	.macro ROTD v, off
	fldl \v
	fmull \v
	fld1
	fsub %st(1), %st
	fmull rot_c
	faddp
	fstps \off(%edi)
	.endm
	# ROTO p, q, w, offm, offp -- (p*q*t) -/+ w*s into offm / offp
	.macro ROTO p, q, w, offm, offp
	fldl \p
	fmull \q
	fmull rot_t
	fldl \w
	fmull rot_s
	fld %st(1)
	fsub %st(1), %st
	fstps \offm(%edi)
	faddp
	fstps \offp(%edi)
	.endm
hle_rotatef:
	pushl %edi
	movl gpr+4*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edi
	movl gpr+29*8, %eax		# z: the fifth argument word
	addl $16, %eax
	movl $4, %ecx
	call rd_range
	jc 8f
	flds gpr+6*8			# normalise (x, y, z)
	fstpl rot_x
	flds gpr+7*8
	fstpl rot_y
	flds rdram(%eax)
	fstpl rot_z
	fldl rot_x
	fmul %st(0), %st
	fldl rot_y
	fmul %st(0), %st
	faddp
	fldl rot_z
	fmul %st(0), %st
	faddp
	fsqrt
	fld1				# 1 / |v| (forms without the AT&T
	fdiv %st(1), %st		# fsubp / fdivp operand swap)
	fstp %st(1)
	fldl rot_x
	fmul %st(1), %st
	fstpl rot_x
	fldl rot_y
	fmul %st(1), %st
	fstpl rot_y
	fmull rot_z
	fstpl rot_z
	flds gpr+5*8			# angle -> sine, cosine, 1 - cosine
	fmull rot_dtor
	fsincos				# st0 cos, st1 sin
	fstl rot_c
	fld1
	fsub %st(1), %st		# 1 - cos
	fstpl rot_t
	fstp %st(0)
	fstpl rot_s
	xorl %eax, %eax			# guMtxIdentF
	movl $15, %ecx
1:	movl %eax, (%edi,%ecx,4)
	decl %ecx
	jns 1b
	movl rot_one, %eax
	movl %eax, 60(%edi)
	ROTD rot_x, 0
	ROTD rot_y, 20
	ROTD rot_z, 40
	ROTO rot_y, rot_z, rot_x, 36, 24	# [2][1] = bc - xs, [1][2] = bc + xs
	ROTO rot_z, rot_x, rot_y, 8, 32		# [0][2] = ca - ys, [2][0] = ca + ys
	ROTO rot_x, rot_y, rot_z, 16, 4		# [1][0] = ab - zs, [0][1] = ab + zs
	movl $1, %eax
	popl %edi
	ret
8:	xorl %eax, %eax
	popl %edi
	ret

# hle_normalize -- guNormalize(a0 = &x, a1 = &y, a2 = &z): each times
# 1 / |v| (x87 precision, stored as singles)
hle_normalize:
	pushl %esi
	pushl %edi
	movl gpr+4*8, %eax
	movl $4, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %esi
	movl gpr+5*8, %eax
	movl $4, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edi
	movl gpr+6*8, %eax
	movl $4, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edx
	flds (%esi)
	fmul %st(0), %st
	flds (%edi)
	fmul %st(0), %st
	faddp
	flds (%edx)
	fmul %st(0), %st
	faddp
	fsqrt
	fld1
	fdiv %st(1), %st		# 1 / |v|
	fstp %st(1)
	flds (%esi)
	fmul %st(1), %st
	fstps (%esi)
	flds (%edi)
	fmul %st(1), %st
	fstps (%edi)
	fmuls (%edx)
	fstps (%edx)
	movl $1, %eax
	jmp 9f
8:	xorl %eax, %eax
9:	popl %edi
	popl %esi
	ret

# hle_identf -- guMtxIdentF(a0 = mf): the 4x4 identity (exact)
hle_identf:
	pushl %edi
	movl gpr+4*8, %eax
	movl $64, %ecx
	call rd_range
	jc 8f
	leal rdram(%eax), %edi
	xorl %eax, %eax
	movl $16, %ecx
	rep stosl
	movl rot_one, %eax
	movl %eax, -64(%edi)
	movl %eax, -44(%edi)
	movl %eax, -24(%edi)
	movl %eax, -4(%edi)
	movl $1, %eax
	popl %edi
	ret
8:	xorl %eax, %eax
	popl %edi
	ret

# ------------------------------------------------------------------ sinf / cosf
# libultra's sinf / cosf (gu/sinf.c, cosf.c) step for step in double
# precision: the x87 at 53 bits (fpu_cw, FCR31's rounding) rounds every
# + - * as the guest's add.d / sub.d / mul.d (all values normal here),
# trunc.w.d is fistp at fpu_cw_trunc, the result is stored as a single
# (cvt.s.d) and negated as a bit (neg.s), so the result is the guest's
# bit for bit.  Path lengths (tools/pathlen.py) are charged exactly: the
# kind's hle_cyc plus the difference.  Status.CU1 clear, |x| >= 2^28 or
# NaN: declined (the guest raises / returns its NaN or zero).
	.section .rodata
	.balign 8
sc_p1:	.long 0xbc83656d, 0xbfc55554
sc_p2:	.long 0x3804c2a0, 0x3f8110ed
sc_p3:	.long 0xeea56814, 0xbf29f6ff
sc_p4:	.long 0x0e314bfe, 0x3ec5dbdf
sc_rpi:	.long 0x6dc9c883, 0x3fd45f30
sc_pihi:	.long 0x50000000, 0x400921fb
sc_pilo:	.long 0x611a6263, 0x3e6110b4
sc_half:	.double 0.5
	# per build: tiny path, polynomial path, reduction path; x < 0 (sinf)
	# or !(0 < x) (cosf); dn < 0; n odd -- added to the reduction path
sc_cyc_a:	.long 13, 30, 63, -2, 0, 1	# sinf, OoT / Smash
sc_ccyc_a:	.long 0, 0, 67, -2, -1, 1	# cosf
sc_cyc_b:	.long 13, 33, 63, 0, -1, 1	# sinf, MP3
sc_ccyc_b:	.long 0, 0, 71, 1, -1, 1	# cosf
	.bss
	.balign 4
sc_n:	.space 4
	.text

hle_sinf_a:
	movl $sc_cyc_a, %ecx
	jmp sc_sin
hle_sinf_b:
	movl $sc_cyc_b, %ecx
	jmp sc_sin
hle_cosf_a:
	movl $sc_ccyc_a, %ecx
	jmp sc_cos
hle_cosf_b:
	movl $sc_ccyc_b, %ecx
	jmp sc_cos

# sc_entry(ecx=table) -> CF clear: eax = x's bits, edx = xpt, the swc1 f12,
# 0(sp) done; ebx = table
sc_entry:
	testl $0x20000000, cop0+12*4	# CU1: else the guest's exception
	jz 9f
	movl fpr+12*8, %eax
	movl %eax, %edx
	sarl $22, %edx
	andl $0x1FF, %edx
	cmpl $310, %edx			# |x| >= 2^28, Inf, NaN
	jae 9f
	pushl %eax
	pushl %edx
	pushl %ecx
	movl gpr+29*8, %eax		# swc1 f12, 0(sp)
	movl $4, %ecx
	call rd_range
	popl %ebx
	popl %edx
	jc 8f
	popl %ecx
	movl %ecx, rdram(%eax)
	movl %ecx, %eax
	clc
	ret
8:	addl $4, %esp
9:	stc
	ret

# sc_poly -- st0 = dx -> st0 = dx + (dx * xsq) * (((P4 xsq + P3) xsq +
# P2) xsq + P1), each step rounded as the guest's
sc_poly:
	fld %st(0)
	fmul %st(1), %st		# xsq
	fldl sc_p4
	fmul %st(1), %st
	faddl sc_p3
	fmul %st(1), %st
	faddl sc_p2
	fmul %st(1), %st
	faddl sc_p1			# poly, xsq, dx
	fxch %st(1)
	fmul %st(2), %st		# dx * xsq, poly, dx
	fmulp %st, %st(1)		# (dx * xsq) * poly, dx
	faddp %st, %st(1)
	ret

# sc_reduce(st0 = dn, eax = x's bits) -- n = (int)(dn +- 0.5) by the sign
# of x (dn has it; the guests test dx or dn) into sc_n; edx += dn < 0
# adjustment; st0 = (double)n
sc_round:
	testl %eax, %eax
	js 1f
	faddl sc_half
	jmp 2f
1:	fsubl sc_half
	addl 16(%ebx), %edx
2:	fldcw fpu_cw_trunc
	fistpl sc_n
	fldcw fpu_cw
	fildl sc_n
	ret

# sc_store -- f0 = (float) st0, negated (bit) if sc_n is odd (edx += its
# cycles); charge edx - hle_cyc
sc_store:
	testl $1, sc_n
	jz 1f
	addl 20(%ebx), %edx
1:	subl 8(%ebx), %edx
	.ifdef INL_EDGE
	call sc_fit
	jnc 2f
	fstp %st(0)
	xorl %eax, %eax
	popl %ebx
	ret
2:
	.endif
	fstps fpr
	testl $1, sc_n
	jz 3f
	xorl $0x80000000, fpr
3:	subl %edx, cyc_left
	movl $1, %eax
	popl %ebx
	ret

	.ifdef INL_EDGE
# sc_fit(edx = cycles beyond hle_cyc) -> CF set (hook charge given back)
# if the guest routine would reach the slice end before its return
sc_fit:
	movl %edx, %eax
	addl 8(%ebx), %eax
	cmpl cyc_left, %eax
	jl 1f
	movl 8(%ebx), %eax
	addl %eax, cyc_left
	stc
	ret
1:	clc
	ret
	.endif

sc_sin:
	pushl %ebx
	call sc_entry
	jc 9f
	cmpl $255, %edx
	jae 3f
	cmpl $230, %edx
	jae 2f
	movl (%ebx), %edx		# |x| < 2^-12: x
	movl $0, sc_n
	jmp 5f
2:	flds fpr+12*8			# |x| < 1.5
	call sc_poly
	movl 4(%ebx), %edx
	movl $0, sc_n
	jmp sc_store
3:	flds fpr+12*8			# dx
	fld %st(0)
	fmull sc_rpi			# dn = dx / pi
	movl 8(%ebx), %edx
	testl %eax, %eax
	jns 4f
	addl 12(%ebx), %edx
4:	call sc_round			# (double) n, dx
	fld %st(0)
	fmull sc_pihi
	fsubrp %st, %st(2)		# dx - dn pihi (AT&T: st(2) = st0 - st(2)... see sc_sub)
	fmull sc_pilo
	fsubrp %st, %st(1)
	call sc_poly
	jmp sc_store
5:	subl 8(%ebx), %edx		# (tiny path: no store from st0)
	.ifdef INL_EDGE
	pushl %eax
	call sc_fit
	popl %eax
	jc 9f
	.endif
	movl %eax, fpr
	subl %edx, cyc_left
	movl $1, %eax
	popl %ebx
	ret
9:	xorl %eax, %eax
	popl %ebx
	ret

sc_cos:
	pushl %ebx
	call sc_entry
	jc 9b
	flds fpr+12*8			# dx = |x| (as the guest: 0 < x ? x : -x)
	movl 8(%ebx), %edx
	testl %eax, %eax
	js 1f
	jnz 2f
1:	fchs
	addl 12(%ebx), %edx
2:	fld %st(0)
	fmull sc_rpi
	faddl sc_half			# dn = dx / pi + 0.5 (>= 0.5)
	xorl %eax, %eax			# (rounds up)
	call sc_round
	fsubl sc_half			# dn = n - 0.5
	fld %st(0)
	fmull sc_pihi
	fsubrp %st, %st(2)
	fmull sc_pilo
	fsubrp %st, %st(1)
	call sc_poly
	jmp sc_store
