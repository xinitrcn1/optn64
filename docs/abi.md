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

## Platform layer

`core/common/plat.s` holds the only three OS entry points (`plat_read`,
`plat_write`, `plat_exit`); see [ipc.md](ipc.md). Errors come back as
negative values. On FreeBSD i386 they are `int $0x80` with the number in
`%eax`, arguments on the stack above a dummy return address, and CF set
on error.

## Inside generated code

The core is static and not position-independent, so guest state (GPRs,
HI/LO, FPRs, COP0) lives at absolute addresses. Generated code refers to it
directly and needs no base register. Details: [cpu.md](cpu.md).
