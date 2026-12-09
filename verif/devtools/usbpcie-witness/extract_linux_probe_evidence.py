#!/usr/bin/env python3
"""Extract Linux driver probe evidence (xhci/pci/usb/hub) from a reassembled
uart-stream.txt of a hyp8 witness boot, and write the archival evidence file.

Usage: python3 extract_linux_probe_evidence.py <outdir> <evidence-out-path> [label]
The outdir is the remote or local boot output dir containing uart-stream.txt.
"""
import sys, os, re

def main():
    outdir = sys.argv[1]
    outpath = sys.argv[2]
    label = sys.argv[3] if len(sys.argv) > 3 else 'hyp8 linux driver probe'
    stream = os.path.join(outdir, 'uart-stream.txt')
    if not os.path.exists(stream):
        print('no stream at', stream)
        return 1
    text = open(stream, errors='replace').read()
    lines = text.splitlines()

    # evidence-relevant line selectors: probe/driver/bind/enum events
    pat = re.compile(
        r'(xhci|pci[-_ ]|pci \d|PCI|usb usb|usb\d|hub \d|roothub|New USB device|'
        r'pci-host|ecam|host bridge|bus number|probe of|driver .usb|random: crng|'
        r'bootconsole|console \[|Machine model|clk_|irqchip|plic)', re.IGNORECASE)
    hits = [l.strip() for l in lines if pat.search(l)]

    # classify decisive markers
    decisive = {
        'xhci_probe': any('xHCI Host Controller' in l or 'xhci_hcd' in l.lower() and 'probe' in l.lower() for l in hits),
        'xhci_roothub': any('new USB bus registered' in l for l in hits),
        'usb_hub': any('USB hub found' in l for l in hits),
        'pci_host': any('host bridge' in l.lower() or 'pci-host' in l.lower() for l in hits),
        'crng_init': any('crng init done' in l for l in hits),
    }

    with open(outpath, 'w') as f:
        f.write(f'# {label}\n')
        f.write(f'# source stream: {stream} ({len(text)} bytes)\n')
        f.write(f'# decisive markers: ' + ' '.join(f'{k}={v}' for k, v in decisive.items()) + '\n')
        f.write('LINUXPROBE_BEGIN\n')
        for l in hits:
            f.write(l + '\n')
        f.write('LINUXPROBE_END\n')
    print('wrote', outpath, 'hits:', len(hits), 'markers:', decisive)
    return 0

if __name__ == '__main__':
    sys.exit(main())
