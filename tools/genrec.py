#!/usr/bin/env python3
"""
genrec.py -- build the optn64 dynarec tables from tools/mips.spec.

Copy-and-patch (H. Xu and F. Kjolstad, "Copy-and-Patch Compilation",
OOPSLA 2021, https://doi.org/10.1145/3485513): every instruction template
is assembled once, at build time, by GNU as.  Operand holes are undefined
symbols; the relocations as emits for them give the exact byte offset,
width and addend of every patch point.  This script parses the ELF32
object and writes

  rec_gen.s     template blobs + patch lists, op descriptor table,
                decoder tables and rec_decode()
  rec_kinds.inc .set K_* for the hand-written emitter

usage: genrec.py SPEC OUTDIR [AS...]
"""
import os
import re
import struct
import subprocess
import sys

HOLES = ['RS', 'RT', 'RD', 'FS', 'FT', 'FD', 'FSD', 'FTD', 'FDD',
         'SIMM', 'SIMMHI', 'UIMM', 'SA', 'LUI', 'LUIHI',
         'PC', 'LINK', 'TARGET', 'EPC', 'INSN', 'CYC', 'ARG0', 'ARG1']
KIND = {'REL': 0}
for i, h in enumerate(HOLES):
    KIND[h] = i + 1

OPKINDS = {'normal': 0, 'br': 1, 'brl': 2, 'j': 3, 'jr': 4, 'end': 5, 'jx': 6}
DESTS = {None: 0, 'rt': 1, 'rd': 2}
TARGETS = {None: 0, 'rel': 1, 'abs': 2}
TABLES = {'primary': 64, 'special': 64, 'regimm': 32, 'cop0': 32,
          'cop0co': 64, 'cop1': 32, 'bc1': 4,
          'cop1S': 64, 'cop1D': 64, 'cop1W': 64, 'cop1L': 64}

R_386_32, R_386_PC32, R_386_16, R_386_8 = 1, 2, 20, 22


def die(msg):
    sys.exit('genrec: ' + msg)


# ------------------------------------------------------------------ spec

def expand_for(lines):
    """Expand %for VAR in a b c ... %end blocks (nestable)."""
    out = []
    i = 0
    while i < len(lines):
        ln, text = lines[i]
        m = re.match(r'%for\s+(\w+)\s+in\s+(.*)$', text.strip())
        if not m:
            out.append(lines[i])
            i += 1
            continue
        var, vals = m.group(1), m.group(2).split()
        depth, j = 1, i + 1
        while j < len(lines):
            t = lines[j][1].strip()
            if t.startswith('%for '):
                depth += 1
            elif t == '%end':
                depth -= 1
                if depth == 0:
                    break
            j += 1
        if j == len(lines):
            die(f'spec:{ln}: unterminated %for')
        body = lines[i + 1:j]
        for v in vals:
            sub = [(l, re.sub(r'\$' + var + r'\b', v, t)) for l, t in body]
            out.extend(expand_for(sub))
        i = j + 1
    return out


def parse_spec(path):
    raw = [(n, l.rstrip('\n')) for n, l in enumerate(open(path), 1)]
    prelude, body, in_pre = [], [], False
    for n, l in raw:
        s = l.strip()
        if s == '%prelude':
            in_pre = True
        elif in_pre and s == '%end':
            in_pre = False
        elif in_pre:
            prelude.append(l)
        else:
            body.append((n, l))
    body = expand_for(body)

    ops, tpls = [], []
    cur = None
    for n, l in body:
        s = l.split('#', 1)[0].rstrip() if not l.startswith('\t') else l
        st = s.strip()
        if cur is not None:
            if st == 'end':
                cur = None
            else:
                cur['text'].append(s)
            continue
        if not st or st.startswith('#'):
            continue
        w = st.split()
        if w[0] in ('op', 'hop'):
            if len(w) < 4:
                die(f'spec:{n}: short op line')
            ent = {'name': w[1], 'table': w[2], 'index': eval(w[3]),
                   'kind': 'normal', 'dest': None, 'target': None,
                   'text': [], 'line': n}
            if w[2] not in TABLES:
                die(f'spec:{n}: unknown table {w[2]}')
            rest = w[4:]
            if w[0] == 'hop':
                if not rest:
                    die(f'spec:{n}: hop needs a helper')
                helper, rest = rest[0], rest[1:]
                ent['text'] = ['\tmovl $INSN, %eax', '\tmovl $EPC, %edx',
                               f'\tcall {helper}']
            for f in rest:
                k, _, v = f.partition('=')
                if k == 'kind' and v in OPKINDS:
                    ent['kind'] = v
                elif k == 'dest' and v in DESTS:
                    ent['dest'] = v
                elif k == 'target' and v in TARGETS:
                    ent['target'] = v
                else:
                    die(f'spec:{n}: bad flag {f}')
            ops.append(ent)
            if w[0] == 'op':
                cur = ent
        elif w[0] == 'tpl':
            ent = {'name': w[1], 'text': [], 'line': n}
            tpls.append(ent)
            cur = ent
        else:
            die(f'spec:{n}: unexpected {st}')
    if cur is not None:
        die(f'spec: template {cur["name"]} not closed')
    return prelude, ops, tpls


def sym(name):
    return re.sub(r'[^A-Za-z0-9_]', '_', name)


# ------------------------------------------------------------------ ELF32

class Elf:
    def __init__(self, data):
        self.d = data
        if data[:4] != b'\x7fELF' or data[4] != 1:
            die('not ELF32')
        shoff, = struct.unpack_from('<I', data, 0x20)
        shentsize, shnum, shstrndx = struct.unpack_from('<HHH', data, 0x2E)
        self.sh = []
        for i in range(shnum):
            f = struct.unpack_from('<IIIIIIIIII', data, shoff + i * shentsize)
            self.sh.append(dict(name=f[0], type=f[1], off=f[4], size=f[5],
                                link=f[6], info=f[7], entsize=f[9]))
        strs = self.sh[shstrndx]
        for s in self.sh:
            s['nm'] = self.cstr(strs['off'] + s['name'])
        symtab = next(s for s in self.sh if s['type'] == 2)
        strtab = self.sh[symtab['link']]
        self.syms = []
        for i in range(symtab['size'] // 16):
            nm, val, sz, info, oth, shndx = struct.unpack_from(
                '<IIIBBH', data, symtab['off'] + i * 16)
            self.syms.append(dict(name=self.cstr(strtab['off'] + nm), value=val,
                                  type=info & 15, shndx=shndx))

    def cstr(self, off):
        e = self.d.index(b'\0', off)
        return self.d[off:e].decode()

    def section(self, name):
        i = next((i for i, s in enumerate(self.sh) if s['nm'] == name), None)
        if i is None:
            die(f'missing section {name}')
        s = self.sh[i]
        data = self.d[s['off']:s['off'] + s['size']]
        relocs = []
        for r in self.sh:
            if r['type'] == 9 and r['info'] == i:
                for k in range(r['size'] // 8):
                    off, info = struct.unpack_from('<II', self.d, r['off'] + k * 8)
                    relocs.append((off, info & 0xff, self.syms[info >> 8]))
            elif r['type'] == 4 and r['info'] == i:
                die('RELA relocations not expected for i386')
        return data, sorted(relocs, key=lambda x: x[0])


# ------------------------------------------------------------------ main

def main():
    spec, outdir = sys.argv[1], sys.argv[2]
    asm = sys.argv[3:] or ['as', '--32']
    prelude, ops, tpls = parse_spec(spec)

    names = set()
    for e in ops + tpls:
        if sym(e['name']) in names:
            die(f'duplicate template {e["name"]}')
        names.add(sym(e['name']))

    # 1. assemble all templates, one section each
    src = ['\t.text'] + prelude
    for e in tpls + ops:
        src.append(f'\t.section .t.{sym(e["name"])},"ax",@progbits')
        src.extend(e['text'])
    os.makedirs(outdir, exist_ok=True)
    s_path = os.path.join(outdir, 'templates.s')
    o_path = os.path.join(outdir, 'templates.o')
    open(s_path, 'w').write('\n'.join(src) + '\n')
    r = subprocess.run(asm + ['-o', o_path, s_path], capture_output=True, text=True)
    if r.returncode:
        sys.stderr.write(r.stderr)
        die('assembling templates failed (see ' + s_path + ')')
    elf = Elf(open(o_path, 'rb').read())

    # 2. blobs and patch lists
    out = ['# generated by tools/genrec.py from tools/mips.spec -- do not edit',
           '\t.include "rec_kinds.inc"', '\t.section .rodata', '\t.balign 4']
    total = 0
    for e in tpls + ops:
        data, relocs = elf.section('.t.' + sym(e['name']))
        if len(data) > 0xFFFF:
            die(f'{e["name"]}: template too large')
        patches = []   # (off, kind, size, symbol or None)
        inline = {}    # off -> symbol for link-time .long
        for off, typ, s in relocs:
            nm = s['name']
            if s['shndx'] != 0 or s['type'] == 3:
                die(f'{e["name"]}: relocation against local symbol/section {nm!r}')
            size = {R_386_32: 4, R_386_PC32: 4, R_386_16: 2, R_386_8: 1}.get(typ)
            if size is None:
                die(f'{e["name"]}: unsupported relocation type {typ} on {nm}')
            if nm in KIND:
                if typ == R_386_PC32:
                    die(f'{e["name"]}: PC-relative use of hole {nm}')
                patches.append((off, KIND[nm], size, None))
            elif typ == R_386_32:
                inline[off] = nm
            elif typ == R_386_PC32:
                patches.append((off, 0, 4, nm))
            else:
                die(f'{e["name"]}: narrow relocation against core symbol {nm}')
        lab = 'tpl_' + sym(e['name'])
        out.append(f'\t.globl {lab}')
        out.append(f'{lab}:\t.short {len(data)}, {len(patches)}')
        i, line = 0, []
        while i < len(data):
            if i in inline:
                if line:
                    out.append('\t.byte ' + ','.join(line))
                    line = []
                a, = struct.unpack_from('<i', data, i)
                out.append(f'\t.long {inline[i]}{a:+d}')
                i += 4
                continue
            line.append(f'0x{data[i]:02x}')
            if len(line) == 16:
                out.append('\t.byte ' + ','.join(line))
                line = []
            i += 1
        if line:
            out.append('\t.byte ' + ','.join(line))
        for off, kind, size, s in patches:
            out.append(f'\t.short {off}\n\t.byte {kind}, {size}\n\t.long {s or 0}')
        total += len(data)

    # 3. op descriptors: .long tpl; .byte kind, dest, target, 0
    ops_sorted = sorted(ops, key=lambda e: e['name'] != 'RESERVED')
    if ops_sorted[0]['name'] != 'RESERVED':
        die('spec needs a RESERVED op')
    out += ['', '\t.balign 4', '\t.globl op_tab', 'op_tab:']
    for e in ops_sorted:
        out.append(f'\t.long tpl_{sym(e["name"])}\n\t.byte {OPKINDS[e["kind"]]}, '
                   f'{DESTS[e["dest"]]}, {TARGETS[e["target"]]}, 0')
    out.append(f'\t.set OP_COUNT, {len(ops_sorted)}')

    # 4. decoder tables
    ids = {e['name']: i for i, e in enumerate(ops_sorted)}
    tabs = {t: [0] * n for t, n in TABLES.items()}
    for e in ops_sorted[1:]:
        t, ix = e['table'], e['index']
        if not 0 <= ix < TABLES[t]:
            die(f'{e["name"]}: index {ix} out of range for {t}')
        if tabs[t][ix]:
            die(f'{e["name"]}: slot {t}[{ix}] taken')
        tabs[t][ix] = ids[e['name']]
    for t, v in tabs.items():
        out.append(f'dt_{t}:')
        for k in range(0, len(v), 16):
            out.append('\t.short ' + ','.join(str(x) for x in v[k:k + 16]))

    out.append('''
	.ifdef DEBUG
	.globl op_names
op_names:''')
    for e in ops_sorted:
        out.append(f'\t.long 9f+{sum(len(x["name"]) + 1 for x in ops_sorted[:ids[e["name"]]])}')
    out.append('9:')
    for e in ops_sorted:
        out.append(f'\t.asciz "{e["name"]}"')
    out.append('\t.endif')

    # 5. rec_decode(eax=insn) -> eax = op id
    out.append('''
	.text
	.globl rec_decode
rec_decode:
	movl %eax, %edx
	shrl $26, %edx
	cmpl $1, %edx
	jbe 1f
	cmpl $16, %edx
	je 3f
	cmpl $17, %edx
	je 4f
	movzwl dt_primary(,%edx,2), %eax
	ret
1:	je 2f
	andl $63, %eax				# SPECIAL by funct
	movzwl dt_special(,%eax,2), %eax
	ret
2:	shrl $16, %eax				# REGIMM by rt
	andl $31, %eax
	movzwl dt_regimm(,%eax,2), %eax
	ret
3:	movl %eax, %edx				# COP0
	shrl $21, %edx
	andl $31, %edx
	testl $16, %edx
	jnz 5f
	movzwl dt_cop0(,%edx,2), %eax
	ret
5:	andl $63, %eax
	movzwl dt_cop0co(,%eax,2), %eax
	ret
4:	movl %eax, %ecx				# COP1
	movl %eax, %edx
	shrl $21, %edx
	andl $31, %edx
	andl $63, %eax
	cmpl $8, %edx
	je 6f
	cmpl $16, %edx
	je 7f
	cmpl $17, %edx
	je 8f
	cmpl $20, %edx
	je 9f
	cmpl $21, %edx
	je 10f
	movzwl dt_cop1(,%edx,2), %eax
	ret
6:	shrl $16, %ecx				# BC1 by bits 17:16 (nd, tf)
	andl $3, %ecx
	movzwl dt_bc1(,%ecx,2), %eax
	ret
7:	movzwl dt_cop1S(,%eax,2), %eax
	ret
8:	movzwl dt_cop1D(,%eax,2), %eax
	ret
9:	movzwl dt_cop1W(,%eax,2), %eax
	ret
10:	movzwl dt_cop1L(,%eax,2), %eax
	ret
''')
    open(os.path.join(outdir, 'rec_gen.s'), 'w').write('\n'.join(out) + '\n')

    with open(os.path.join(outdir, 'rec_kinds.inc'), 'w') as f:
        f.write('# generated by tools/genrec.py -- do not edit\n')
        for k, v in KIND.items():
            f.write(f'\t.set K_{k}, {v}\n')
        f.write(f'\t.set K_COUNT, {len(KIND)}\n')
        for k, v in OPKINDS.items():
            f.write(f'\t.set OK_{k.upper()}, {v}\n')
    print(f'genrec: {len(ops)} ops, {len(tpls)} exit templates, {total} template bytes')


main()
