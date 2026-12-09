#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
"""complete_linux_evidence.py — finalize the Linux stock-probe evidence chain.

Run locally (wsl) once the witness boot's autowatcher has written markers in
the remote output directory. This script:
  1. pulls uart-stream.txt + evidence-probes.txt from the remote boot output
  2. runs extract_linux_probe_evidence.py for the formal marker classification
  3. writes the archival evidence file uart-linuxprobe-v7.evidence.txt
     in verif/devtools/usbpcie-witness/ next to the baremetal one
Usage:
  python3 verif/devtools/usbpcie-witness/complete_linux_evidence.py [boottag]
Default boottag: hyp8-netwitness-bootplat-v7-rng5
"""
import os
import subprocess
import sys

BOOTTAG = sys.argv[1] if len(sys.argv) > 1 else 'hyp8-netwitness-bootplat-v7-rng5b'
REMOTE_DIR = '/opt/testharness/runs/%s/output' % BOOTTAG
REPO_WITNESS = 'verif/devtools/usbpcie-witness'
PROXY = 'verif/regress/remote/testharness_proxy.py'


def write_remote_script(path, body):
    with open(path, 'w') as f:
        f.write(body)


def main():
    # 1. pull the artifacts through the proxy (cat them remotely, capture stdout)
    fetcher = '.devin-tmp/rsh/fetch_evidence.py'
    os.makedirs('.devin-tmp/rsh', exist_ok=True)
    write_remote_script(fetcher, '''
import os, base64
outdir = %r
for name in ['uart-stream.txt', 'evidence-probes.txt', 'UNPACK-PASSED.txt', 'PANIC-DETECTED.txt']:
    p = os.path.join(outdir, name)
    if os.path.exists(p):
        with open(p, 'rb') as f:
            data = f.read()
        print('FILE', name, len(data))
        print(base64.b64encode(data).decode())
    else:
        print('MISSING', name)
''' % REMOTE_DIR)
    r = subprocess.run(['python3', PROXY, 'py', fetcher, '--tag', 'fetchev', '--pull'],
                       capture_output=True, text=True)
    log = 'remote-runs/fetchev/output/fetch_evidence.log'
    if not os.path.exists(log):
        print('fetch failed — no log; proxy output:')
        print((r.stdout or '')[-500:], (r.stderr or '')[-300:])
        return 1
    raw = open(log).read()
    files = {}
    lines = raw.splitlines()
    i = 0
    while i < len(lines):
        if lines[i].startswith('FILE '):
            _, name, sz = lines[i].split()
            files[name] = lines[i + 1] if i + 1 < len(lines) else ''
            i += 2
        else:
            i += 1
    if 'uart-stream.txt' not in files:
        print('uart-stream.txt not available remotely yet')
        return 1
    import base64
    stream = base64.b64decode(files['uart-stream.txt'])
    streamdir = '.devin-tmp/evidence/%s' % BOOTTAG
    os.makedirs(streamdir, exist_ok=True)
    local_stream = os.path.join(streamdir, 'uart-stream.txt')
    with open(local_stream, 'wb') as f:
        f.write(stream)
    print('stream pulled:', len(stream), 'bytes ->', local_stream)
    for extra in ['evidence-probes.txt', 'UNPACK-PASSED.txt', 'PANIC-DETECTED.txt']:
        if extra in files:
            data = base64.b64decode(files[extra])
            lp = '.devin-tmp/evidence/%s' % extra
            with open(lp, 'wb') as f:
                f.write(data)
            print('pulled', extra, len(data), 'bytes')

    # 2. formal extraction
    extractor = os.path.join(REPO_WITNESS, 'extract_linux_probe_evidence.py')
    out_arch = os.path.join(REPO_WITNESS, 'uart-linuxprobe-v7.evidence.txt')
    r2 = subprocess.run(['python3', extractor, streamdir, out_arch],
                        capture_output=True, text=True)
    print(r2.stdout[-1500:])
    if r2.returncode != 0:
        print('extractor rc', r2.returncode, r2.stderr[-300:])
        return 1
    print('archival evidence written:', out_arch)
    print('NEXT: review it, commit, and update the close-out sections in')
    print('architecture/uncore/g6lc-usb-subsystem.md and g6lc-pcie-subsystem.md')
    return 0


if __name__ == '__main__':
    sys.exit(main())
