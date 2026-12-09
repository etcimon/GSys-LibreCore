import re, time, os
outdir = '/opt/testharness/runs/hyp8-netwitness-bootplat-v7-rng5/output'
pat = re.compile(rb'\[uart\] (.)', re.DOTALL)
deadline = time.time() + 60*60*8
evidence_written = False
NL = chr(10)
while time.time() < deadline:
    try:
        with open(outdir + '/run-hyp8.log', 'rb') as f:
            data = f.read()
        body = b''.join(pat.findall(data))
        with open(outdir + '/uart-stream.txt', 'wb') as f:
            f.write(body)
        txt = body.decode(errors='replace')
        hits = []
        for line in txt.splitlines():
            ll = line.lower()
            if ('xhci' in ll or 'pci' in ll or 'pcie' in ll or 'usb' in ll):
                hits.append(line)
        if hits and not evidence_written and len(hits) > 12:
            with open(outdir + '/evidence-probes.txt', 'w') as f:
                f.write('AUTO-EXTRACTED PROBE-RELEVANT LINES (rng5 boot)' + NL)
                f.write(NL.join(hits[-200:]) + NL)
                f.write('=== LAST 2000 chars ===' + NL + txt[-2000:])
            evidence_written = True
        if 'Kernel panic' in txt and not os.path.exists(outdir + '/PANIC-DETECTED.txt'):
            with open(outdir + '/PANIC-DETECTED.txt', 'w') as f:
                f.write(txt[-3000:])
        if 'Freeing initrd memory' in txt and not os.path.exists(outdir + '/UNPACK-PASSED.txt'):
            with open(outdir + '/UNPACK-PASSED.txt', 'w') as f:
                f.write('initramfs unpack completed - rng3 livelock defeated' + NL)
    except Exception:
        pass
    time.sleep(20)
