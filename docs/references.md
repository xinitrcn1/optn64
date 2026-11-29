# References

## Papers

- H. Xu and F. Kjolstad, "Copy-and-Patch Compilation: A Fast Compilation
  Algorithm for High-Level Languages and Bytecode", *Proc. ACM Program.
  Lang.* 5 (OOPSLA), 2021. https://doi.org/10.1145/3485513 — the dynarec's
  template + hole-patching scheme (`tools/genrec.py`).
- F. Bellard, "QEMU, a Fast and Portable Dynamic Translator", USENIX
  Annual Technical Conference, FREENIX Track, 2005.
  https://www.usenix.org/legacy/event/usenix05/tech/freenix/full_papers/bellard/bellard.pdf
  — translation blocks, block chaining, invalidation on code writes.

- S. A. Figueroa, "When is Double Rounding Innocuous?", *ACM SIGNUM
  Newsletter* 30(3), 1995. https://doi.org/10.1145/221332.221334 — why
  single-precision ops can run on the x87 at 53-bit precision.

## Reference implementations

- mupen64plus-rsp-hle, https://github.com/mupen64plus/mupen64plus-rsp-hle
  (GPL-2.0) — semantics of the naudio audio ABI (`alist_naudio.c`,
  `alist.c`, `audio.c`): command fields, ADPCM prediction, the 4-tap
  resampler table, the envelope mixer. `core/audio.s` is an independent
  i686 implementation of the same behaviour.

## Hardware and system documentation

- NEC, *VR4300 64-bit Microprocessor User's Manual*.
- N64brew wiki, https://n64brew.dev — RCP registers, PIF, boot process.
- FreeBSD `sys/kern/syscalls.master` — i386 system call numbers.
