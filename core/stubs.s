# optn64 core: placeholders for subsystems of later milestones
# (docs/roadmap.md).  Each is replaced by its own file when it lands.

	.include "defs.inc"

	.text
	.globl audio_task, audio_out

audio_task:			# M8: audio microcode HLE
audio_out:			# M8: AI buffer -> shim
	ret

