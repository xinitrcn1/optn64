# Core ABI

The core is free of any C ABI. Its own convention:

| | |
|---|---|
| arguments | `%eax`, `%edx`, `%ecx`; anything more is documented per routine |
| return | `%eax`, or `%edx:%eax` for 64-bit |
| clobbered | `%eax %ecx %edx`, `%xmm0`–`%xmm7`, flags |
| preserved | `%ebx %esi %edi %ebp %esp` |
| direction flag | always clear |
| FP | SSE/SSE2 only; the x87 unit is never used |

Errors from system-call wrappers come back as `-errno` (the kernel's
carry-flag convention is folded in `core/sys.s`).

## FreeBSD i386 system calls

`int $0x80`, number in `%eax`, arguments on the stack above a dummy return
address, 64-bit `off_t` as two dwords (low first). Result in `%eax`
(`%edx:%eax` for `lseek`), CF set on error.

## Inside generated code

While guest code runs, `%ebp` points 128 bytes into the CPU context so the
32 GPRs (8 bytes each) are reachable with 8-bit displacements. Details
will be in `cpu.md` when the dynarec lands.
