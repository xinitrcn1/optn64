#!/usr/bin/env python3
"""run86.py VMDIR [--timeout S] [--shots S] [--regs S] [--key T:HEX]... [--done IMG:FILE]

Runs 86Box (Qt, offscreen) on VMDIR/86box.cfg until it exits (the guest
powers off) or the timeout, as the manager socket's server: takes a
screenshot every --shots seconds (VMDIR/screenshots/) and sends scancodes
(--key 5:1c = Enter at 5 s; needs the local 'screenshot' / 'key' socket
commands).  --done ends the run once FILE exists on the FAT image IMG
(IMG@@OFFSET, else the partition at 1 MiB; some boards' APM power-off
leaves 86Box running).
86Box (dos/86box.patch) gets O64_DEBUGCON=VMDIR/con.txt (guest port 0xE9
console) and O64_EXITPORT=1 (a byte to port 0xEA ends it with that exit
code, printed as guest=N); --regs appends the CPU state to con.txt every S
seconds.  Exit status: 0 the guest ended or powered off or FILE appeared,
1 timeout.
"""
import os, socket, subprocess, sys, time

args = sys.argv[1:]
vm = os.path.abspath(args.pop(0))
timeout, shots, keys, done, regs = 1800.0, 0.0, [], None, 0.0
while args:
    a = args.pop(0)
    if a == '--timeout': timeout = float(args.pop(0))
    elif a == '--shots': shots = float(args.pop(0))
    elif a == '--done': done = args.pop(0).rsplit(':', 1)
    elif a == '--regs': regs = float(args.pop(0))
    elif a == '--key':
        t, k = args.pop(0).split(':'); keys.append((float(t), k))
keys.sort()
box = os.path.expanduser('~/86Box/build/src/86Box')
roms = os.path.expanduser('~/86Box-roms')
sock = '/tmp/86b-%d.sock' % os.getpid()
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock); srv.listen(1)
env = dict(os.environ, QT_QPA_PLATFORM='offscreen', O64_DEBUGCON=os.path.join(vm, 'con.txt'),
           O64_EXITPORT='1', **{'86BOX_MANAGER_SOCKET': sock})
log = open(os.path.join(vm, 'run86.log'), 'w')
p = subprocess.Popen([box, '-P', vm, '-R', roms, '-N', '-L', os.path.join(vm, '86box.log')],
                     env=env, stdout=log, stderr=subprocess.STDOUT)
srv.settimeout(120)			# (86Box can be slow to start)
try:
    c, _ = srv.accept()
except socket.timeout:
    c = None
def done_now():
    if not done:
        return False
    img = done[0] if '@@' in done[0] else done[0] + '@@1048576'
    r = subprocess.run(['mdir', '-b', '-i', img, '::/' + done[1]],
                       env=dict(os.environ, MTOOLS_SKIP_CHECK='1'),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return r.returncode == 0
t0 = time.time(); nshot = shots; ndone = 10.0; nregs = regs
rc = 1
while time.time() - t0 < timeout:
    if p.poll() is not None:
        rc = 0; break
    now = time.time() - t0
    if now >= ndone:
        ndone += 5
        if done_now():
            time.sleep(5)		# (DOS closes the remaining files)
            rc = 0; break
    if c and keys and now >= keys[0][0]:
        c.sendall(('key %s\n' % keys.pop(0)[1]).encode())
    if c and shots and now >= nshot:
        c.sendall(b'screenshot\n'); nshot += shots
    if c and regs and now >= nregs:
        c.sendall(b'regs\n'); nregs += regs
    time.sleep(0.25)
if p.poll() is None:
    if c:
        c.sendall(b'screenshot\n'); time.sleep(2)
    p.kill(); p.wait()
os.unlink(sock)
print('rc=%d secs=%.0f guest=%s' % (rc, time.time() - t0, p.returncode))
sys.exit(rc)
