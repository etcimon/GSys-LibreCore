#!/usr/bin/env python3
"""Analyze an rvfi tracer dasm file around a boot fault.

Finds the tail-end execution pattern (e.g. panic/udelay loop), backs up to the
trap entry, and prints the last N instructions before it with symbol resolution.
Usage: analyze_rvfi_fault.py <dasm-path> [vmlinux-path] [--lines N]
Designed to run remotely on the testharness where the trace lives; reads the
file tail-first in chunks to avoid loading multi-GB traces.
"""
import sys, os, re, subprocess, bisect as bs

def read_tail_lines(path, max_lines=4000, chunk=1 << 20):
    """yield lines from the end of a huge file without loading it all"""
    size = os.path.getsize(path)
    buf = b''
    pos = size
    lines = []
    while pos > 0 and len(lines) < max_lines:
        step = min(chunk, pos)
        pos -= step
        with open(path, 'rb') as f:
            f.seek(pos)
            buf = f.read(step) + buf
        lines = buf.splitlines()
    return [l.decode(errors='replace') for l in lines[-max_lines:]]

def main():
    dasm = sys.argv[1]
    vm = sys.argv[2] if len(sys.argv) > 2 and not sys.argv[2].startswith('--') else None
    nlines = 4000
    lines = read_tail_lines(dasm, nlines)
    # parse instruction records: lines like "core   0: 0xPC (0xENC) DASM(...)"
    recs = []
    for l in lines:
        m = re.match(r'core\s+0: 0x([0-9a-f]+) \(0x([0-9a-f]+)\)', l)
        if m:
            recs.append((int(m.group(1), 16), int(m.group(2), 16), l.strip()))
    print('instruction records in tail:', len(recs))
    if not recs:
        return 1
    # detect repetition: find where the final tight loop begins (pc set narrows)
    # scan backward: loop region = trailing run where unique-pc-count in any
    # 200-instr window <= 12
    start = len(recs)
    for end in range(len(recs), max(0, len(recs) - 600), -50):
        w = recs[max(0, end - 200):end]
        if len(set(r[0] for r in w)) > 12:
            start = end
            break
    else:
        start = max(0, len(recs) - 600)
    print('tight-loop region starts near record', start)
    pre = recs[max(0, start - 120):start]
    print('--- 120 instructions before the tight loop (the fault entry region):')
    # symbol resolution optional
    syms, addrs = [], []
    if vm and os.path.exists(vm):
        out = subprocess.run(['nm', '-n', vm], capture_output=True, text=True, timeout=600).stdout
        for line in out.splitlines():
            parts = line.split()
            if len(parts) == 3:
                try:
                    syms.append((int(parts[0], 16), parts[2]))
                except ValueError:
                    pass
        addrs = [s[0] for s in syms]
    def res(pc):
        if not addrs:
            return ''
        i = bs.bisect_right(addrs, pc) - 1
        if 0 <= i < len(syms):
            return ' <' + syms[i][1] + '+0x%x>' % (pc - syms[i][0])
        return ''
    for pc, enc, raw in pre:
        print('  ', raw[:90], res(pc))
    return 0

if __name__ == '__main__':
    sys.exit(main())
