#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""patch_fw_dtb.py - patch the embedded FDT of a fw_payload.elf in place.

Locates the embedded DTB (magic 0xd00dfeed), decompiles with dtc, applies
text edits to the dts (bootargs replacement, rng-seed injection), recompiles,
and splices the result back into a copy of the ELF. Size is not constrained
the way byte-surgery is: the DTB region in fw_payload images has slack, and
the script refuses to write if the new dtb exceeds the original allocation
unless --allow-grow is passed (the fw_payload FDT copy area is followed by
padding in these builds; verify against your own image layout).

Key use case - CRNG livelock remedy (see README boot-cost knowledge):
  python patch_fw_dtb.py fw_payload.elf out.elf \
      --set-bootargs "console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr loglevel=7 random.trust_bootloader=on" \
      --inject-rng-seed

Verified workflow on the hyp8 usb/pcie evidence campaign: the difference
between a boot that never prints and a boot that completes the initcall
sweep is exactly this entropy provisioning.
"""
import argparse, struct, subprocess, sys, os, tempfile

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('src')
    ap.add_argument('dst')
    ap.add_argument('--set-bootargs')
    ap.add_argument('--inject-rng-seed', action='store_true')
    ap.add_argument('--allow-grow', action='store_true')
    a = ap.parse_args()

    data = bytearray(open(a.src, 'rb').read())
    i = data.find(b'\xd0\x0d\xfe\xed')
    assert i >= 0, 'no dtb magic found'
    size = struct.unpack('>I', data[i+4:i+8])[0]
    print(f'embedded dtb at 0x{i:x}, size {size}')

    with tempfile.TemporaryDirectory() as td:
        dtb = os.path.join(td, 'in.dtb')
        dts = os.path.join(td, 'in.dts')
        open(dtb, 'wb').write(bytes(data[i:i+size]))
        subprocess.run(['dtc', '-I', 'dtb', '-O', 'dts', dtb, '-o', dts], check=True)
        text = open(dts).read()
        if a.set_bootargs:
            import re
            text, n = re.subn(r'bootargs = "[^"]*"', 'bootargs = "%s"' % a.set_bootargs, text)
            assert n == 1, f'bootargs replace count {n}'
            print('bootargs replaced')
        if a.inject_rng_seed:
            import os as _os
            seed = ','.join('0x%02x' % b for b in _os.urandom(64))
            # insert rng-seed into /chosen after bootargs line
            assert 'chosen' in text
            text = text.replace('bootargs =', 'rng-seed = <%s>;\n\t\tbootargs =' % seed.replace(',', ' '), 1)
            print('rng-seed injected (64 bytes)')
        open(dts, 'w').write(text)
        outdtb = os.path.join(td, 'out.dtb')
        subprocess.run(['dtc', '-I', 'dts', '-O', 'dtb', dts, '-o', outdtb], check=True)
        new = open(outdtb, 'rb').read()
    print('new dtb size:', len(new), 'old:', size)
    if len(new) > size and not a.allow_grow:
        print('REFUSING: new dtb larger than embedded allocation; use --allow-grow after verifying slack')
        sys.exit(1)
    assert len(new) <= size or a.allow_grow
    data[i:i+len(new)] = new
    open(a.dst, 'wb').write(bytes(data))
    print('written:', a.dst)

if __name__ == '__main__':
    main()
