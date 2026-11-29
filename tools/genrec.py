#!/usr/bin/env python3
"""
genrec.py -- build the optn64 dynarec tables from tools/mips.spec.

Copy-and-patch (H. Xu and F. Kjolstad, "Copy-and-Patch Compilation",
OOPSLA 2021, https://doi.org/10.1145/3485513): every instruction template
is assembled once, at build time, by GNU as.  Operand holes are undefined
symbols; the relocations as emits for them give the exact byte offset,
width and addend of every patch point.  This script parses the ELF32
object and writes

  rec_gen.s     template blobs + patch lists, register-binding variant
                tables, specialised alternates, op descriptors, decoder
                tables, rec_decode() and the helper thunks
  rec_kinds.inc .set K_* / OK_* / C_* for the hand-written compiler

Register binding: guest $sp and $fp live in %esp and %ebp.  Every template
that names RS/RT/RD is assembled in up to 27 variants (each field bound to
memory, %esp or %ebp); the compiler picks one per instruction.

usage: genrec.py SPEC OUTDIR [AS...]
"""
import itertools
import os
import re
import struct
import subprocess
import sys

HOLES = ['RS', 'RT', 'RD', 'RSH', 'RTH', 'RDH', 'RST', 'RTT', 'RDT',
         'FS', 'FT', 'FD', 'FSD', 'FTD', 'FDD',
         'SIMM', 'SIMMHI', 'SIMMB', 'SIMMH', 'UIMM', 'SA', 'LUI',
         'PC', 'LINK', 'TARGET', 'EPC', 'INSN', 'CYC', 'ARG0', 'ARG1',
         'ARG2', 'ARG3', 'J0', 'J1', 'PROFC']
RELHOLES = {'J0', 'J1'}            # PC-relative uses (jmp / jcc to a hole)
KIND = {'REL': 0}
for i, h in enumerate(HOLES):
    KIND[h] = i + 1
KREL_FLAG = 0x80                    # patch kind flag: value is a jump target

OPKINDS = {'normal': 0, 'br': 1, 'brl': 2, 'j': 3, 'jr': 4, 'end': 5, 'jx': 6}
DESTS = {None: 0, 'rt': 1, 'rd': 2}
TARGETS = {None: 0, 'rel': 1, 'abs': 2}
TABLES = {'primary': 64, 'special': 64, 'regimm': 32, 'cop0': 32,
          'cop0co': 64, 'cop1': 32, 'bc1': 4,
          'cop1S': 64, 'cop1D': 64, 'cop1W': 64, 'cop1L': 64}
CONDS = {'rs=rt': 1, 'rs=rd': 2, 'rt=rd': 4, 'rs=0': 8, 'rt=0': 16,
         'imm=0': 32, 'sa=0': 64, 'rs=sp': 128}
FIELDS = ['RS', 'RT', 'RD']
BIND = [None, '%esp', '%ebp']       # 0 memory, 1 $sp, 2 $fp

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

    ops, tpls, byname = [], [], {}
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
                   'text': [], 'line': n, 'alts': []}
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
            byname[ent['name']] = ent
            if w[0] == 'op':
                cur = ent
        elif w[0] == 'alt':
            if len(w) != 4 or w[2] != 'if' or w[1] not in byname:
                die(f'spec:{n}: alt NAME if COND,... after its op')
            mask = 0
            for c in w[3].split(','):
                if c not in CONDS:
                    die(f'spec:{n}: unknown condition {c}')
                mask |= CONDS[c]
            alt = {'name': w[1], 'mask': mask, 'text': [], 'line': n}
            byname[w[1]]['alts'].append(alt)
            cur = alt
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


def fields_used(text):
    joined = '\n'.join(text)
    return [f for f in FIELDS if re.search(r'\b' + f + r'\b', joined)]


def bind_text(text, binding):
    """binding: dict field -> 0/1/2"""
    out = []
    for line in text:
        for f, b in binding.items():
            if BIND[b]:
                line = re.sub(r'\b' + f + r'\b', BIND[b], line)
        out.append(line)
    return out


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
        self.byname = {}
        for i, s in enumerate(self.sh):
            s['nm'] = self.cstr(strs['off'] + s['name'])
            self.byname[s['nm']] = i
        symtab = next(s for s in self.sh if s['type'] == 2)
        strtab = self.sh[symtab['link']]
        self.syms = []
        for i in range(symtab['size'] // 16):
            nm, val, sz, info, oth, shndx = struct.unpack_from(
                '<IIIBBH', data, symtab['off'] + i * 16)
            self.syms.append(dict(name=self.cstr(strtab['off'] + nm), value=val,
                                  type=info & 15, shndx=shndx))
        self.rels = {}
        for r in self.sh:
            if r['type'] == 4:
                die('RELA relocations not expected for i386')
            if r['type'] == 9:
                lst = self.rels.setdefault(r['info'], [])
                for k in range(r['size'] // 8):
                    off, info = struct.unpack_from('<II', self.d, r['off'] + k * 8)
                    lst.append((off, info & 0xff, self.syms[info >> 8]))

    def cstr(self, off):
        e = self.d.index(b'\0', off)
        return self.d[off:e].decode()

    def section(self, name):
        i = self.byname.get(name)
        if i is None:
            die(f'missing section {name}')
        s = self.sh[i]
        return (self.d[s['off']:s['off'] + s['size']],
                sorted(self.rels.get(i, []), key=lambda x: x[0]))


# ------------------------------------------------------------------ fast path

# Host instructions on a template's fast path, for the profile build's
# guest/host instruction ratio.  The walk starts at offset 0, falls through
# conditional jumps (slow paths are forward "jcc 1f" branches) unless the
# source marks the jump "# hot", follows local jmp, and stops at ret, an
# indirect jmp or a jump to a unit label (J0/J1).  Instructions touching the
# PROFC hole are the profiler's own and are not counted.
JCC = re.compile(r'\s*j(?!mp)[a-z]+\s')
DISLINE = re.compile(r'^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$')


def disassemble(o_path):
    r = subprocess.run(['llvm-objdump', '-d', '--no-show-raw-insn', o_path],
                       capture_output=True, text=True)
    if r.returncode:
        die('llvm-objdump failed: ' + r.stderr[:400])
    res, cur = {}, None
    for line in r.stdout.splitlines():
        m = re.match(r'Disassembly of section (\S+):', line)
        if m:
            cur = res.setdefault(m.group(1), [])
            continue
        m = DISLINE.match(line)
        if m and cur is not None:
            cur.append((int(m.group(1), 16), m.group(2), m.group(3)))
    return res


def fast_count(ins, relocs, hot):
    if not ins:
        return 0
    offs = [o for o, _, _ in ins]
    index = {o: i for i, o in enumerate(offs)}
    ends = offs[1:] + [1 << 30]
    jumpholes = {off for off, _, s in relocs if s['name'] in ('J0', 'J1')}
    profs = {off for off, _, s in relocs if s['name'] == 'PROFC'}
    jcc_no = {}
    for i, (o, mn, _) in enumerate(ins):
        if mn.startswith('j') and not mn.startswith('jmp'):
            jcc_no[o] = len(jcc_no)
    n, i, seen = 0, 0, set()
    while i < len(ins) and i not in seen:
        seen.add(i)
        o, mn, ops = ins[i]
        if any(o <= p < ends[i] for p in profs):
            i += 1
            continue
        n += 1
        hole = any(o <= p < ends[i] for p in jumpholes)
        if mn.startswith('ret'):
            break
        tgt = re.match(r'0x([0-9a-f]+)', ops)
        if mn.startswith('jmp'):
            if hole or ops.startswith('*') or not tgt:
                break
            i = index.get(int(tgt.group(1), 16), len(ins))
            continue
        if o in jcc_no and not hole and tgt:
            k = jcc_no[o]
            if k < len(hot) and hot[k]:
                i = index.get(int(tgt.group(1), 16), len(ins))
                continue
        i += 1
    return n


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

    # 1. one assembly unit, one section per (template, binding) variant
    units = []          # (label, section, text)
    def add_variants(label, text):
        used = fields_used(text)
        table = {}
        for combo in itertools.product(range(3), repeat=len(used)):
            binding = dict(zip(used, combo))
            vlabel = label + ''.join(f'_{f[1].lower()}{b}' for f, b in binding.items())
            units.append((vlabel, '.t.' + vlabel, bind_text(text, binding)))
            table[combo] = vlabel
        vt = []         # 27 entries, index = b_rs + 3*b_rt + 9*b_rd
        for idx in range(27):
            b = {'RS': idx % 3, 'RT': idx // 3 % 3, 'RD': idx // 9}
            vt.append(table[tuple(b[f] for f in used)])
        return vt

    for e in tpls:
        units.append(('tpl_' + sym(e['name']), '.t.tpl_' + sym(e['name']), e['text']))
    for e in ops:
        e['vt'] = add_variants('t_' + sym(e['name']), e['text'])
        for k, a in enumerate(e['alts']):
            a['vt'] = add_variants(f't_{sym(e["name"])}_a{k}', a['text'])

    src = ['\t.text'] + prelude
    for label, sec, text in units:
        src.append(f'\t.section {sec},"ax",@progbits')
        src.extend(text)
    os.makedirs(outdir, exist_ok=True)
    s_path = os.path.join(outdir, 'templates.s')
    o_path = os.path.join(outdir, 'templates.o')
    open(s_path, 'w').write('\n'.join(src) + '\n')
    r = subprocess.run(asm + ['-o', o_path, s_path], capture_output=True, text=True)
    if r.returncode:
        sys.stderr.write(r.stderr[:4000])
        die('assembling templates failed (see ' + s_path + ')')
    elf = Elf(open(o_path, 'rb').read())
    dis = disassemble(o_path)
    hot = {label: [('# hot' in l) for l in text if JCC.match(l)]
           for label, _, text in units}

    # 2. blobs and patch lists
    out = ['# generated by tools/genrec.py from tools/mips.spec -- do not edit',
           '\t.include "rec_kinds.inc"', '\t.section .rodata', '\t.balign 4']
    total = 0
    helpers = set()
    calls = set()      # template labels that call a core helper
    for label, sec, _ in units:
        data, relocs = elf.section(sec)
        if len(data) > 0xFFFF:
            die(f'{label}: template too large')
        patches = []   # (off, kind, size, symbol or None)
        inline = {}    # off -> symbol for link-time .long
        for off, typ, s in relocs:
            nm = s['name']
            if s['shndx'] != 0 or s['type'] == 3:
                die(f'{label}: relocation against local symbol/section {nm!r}')
            size = {R_386_32: 4, R_386_PC32: 4, R_386_16: 2, R_386_8: 1}.get(typ)
            if size is None:
                die(f'{label}: unsupported relocation type {typ} on {nm}')
            if nm in KIND:
                if typ == R_386_PC32:
                    if nm not in RELHOLES:
                        die(f'{label}: PC-relative use of hole {nm}')
                    patches.append((off, KIND[nm] | KREL_FLAG, 4, None))
                elif nm in RELHOLES:
                    die(f'{label}: absolute use of jump hole {nm}')
                else:
                    patches.append((off, KIND[nm], size, None))
            elif typ == R_386_32:
                inline[off] = nm
            elif typ == R_386_PC32:
                helpers.add(nm)                 # call helper -> call its thunk
                calls.add(label)
                patches.append((off, 0, 4, 'th_' + nm))
            else:
                die(f'{label}: narrow relocation against core symbol {nm}')
        nins = fast_count(dis.get(sec, []), relocs, hot.get(label, []))
        out.append(f'\t.globl {label}')
        out.append(f'{label}:\t.short {len(data)}, {len(patches)}, {nins}, 0')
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

    # 3. variant tables, alternates, op descriptors
    #    op_tab entry (16 bytes): .long vtab, alts; .byte kind, dest, target, nalts;
    #    .long flags (bit 0: some variant calls a core helper, i.e. may raise
    #    an exception or read guest state behind the template)
    ops_sorted = sorted(ops, key=lambda e: e['name'] != 'RESERVED')
    if ops_sorted[0]['name'] != 'RESERVED':
        die('spec needs a RESERVED op')
    out += ['', '\t.balign 4']
    for e in ops_sorted:
        s = sym(e['name'])
        out.append(f'vt_{s}:\t.long ' + ','.join(e['vt']))
        for k, a in enumerate(e['alts']):
            out.append(f'vt_{s}_a{k}:\t.long ' + ','.join(a['vt']))
        if e['alts']:
            out.append(f'alts_{s}:')
            for k, a in enumerate(e['alts']):
                out.append(f'\t.long {a["mask"]}, vt_{s}_a{k}')
    out += ['\t.balign 4', '\t.globl op_tab', 'op_tab:']
    for e in ops_sorted:
        s = sym(e['name'])
        alts = f'alts_{s}' if e['alts'] else '0'
        labels = set(e['vt']) | {l for a in e['alts'] for l in a['vt']}
        flags = 1 if labels & calls else 0
        out.append(f'\t.long vt_{s}, {alts}\n\t.byte {OPKINDS[e["kind"]]}, '
                   f'{DESTS[e["dest"]]}, {TARGETS[e["target"]]}, {len(e["alts"])}\n'
                   f'\t.long {flags}')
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
    off = 0
    for e in ops_sorted:
        out.append(f'\t.long 9f+{off}')
        off += len(e['name']) + 1
    out.append('9:')
    for e in ops_sorted:
        out.append(f'\t.asciz "{e["name"]}"')
    out.append('\t.endif')

    # 5. helper thunks: run a core helper on the host stack.  Guest $sp/$fp
    #    are spilled to gpr[] (helpers and exceptions see them there) and
    #    reloaded afterwards; only the transient return address of the call
    #    lands below the guest stack pointer.
    out.append('\n\t.text')
    for h in sorted(helpers):
        out.append(f'''\t.globl th_{h}
th_{h}:
	popl thunk_ret
	movl %esp, gpr+29*8
	movl %ebp, gpr+30*8
	movl host_sp, %esp
	.ifdef HLE			# helpers run at the core's x87 precision
	fldcw fpu_cw
	.endif
	call {h}
	.ifdef HLE
	fldcw fpu_cw_s
	.endif
	movl gpr+29*8, %esp
	movl gpr+30*8, %ebp
	jmp *thunk_ret''')

    # 6. rec_decode(eax=insn) -> eax = op id
    out.append('''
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
        f.write(f'\t.set K_COUNT, {len(KIND)}\n\t.set K_RELFLAG, {KREL_FLAG}\n')
        for k, v in OPKINDS.items():
            f.write(f'\t.set OK_{k.upper()}, {v}\n')
        for k, v in CONDS.items():
            f.write(f'\t.set C_{sym(k).upper()}, {v}\n')
    nvar = len(units) - len(tpls)
    print(f'genrec: {len(ops)} ops, {sum(len(e["alts"]) for e in ops)} alternates, '
          f'{nvar} variants, {len(helpers)} thunks, {total} template bytes')


main()
