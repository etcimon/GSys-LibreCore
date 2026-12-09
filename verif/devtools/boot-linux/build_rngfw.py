#!/usr/bin/env python3
# rng-fixed firmware build: linux-scalar only, adapted from build_boot_firmware.py
import hashlib, json, os, shutil, subprocess, sys
from pathlib import Path

DATA = Path('/opt/testharness/runs/hyp8-usbpcie-fwplat/data/hyp8-usbpcie-firmware')
OUT = Path('/opt/testharness/runs/hyp8-usbpcie-fwplat/fwout-rng2')
CROSS = '/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-'
COMMIT = '455de672dd7c2aa1992df54dfb08dc11abbc1b1a'

def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()

def command(argv, log, timeout=900):
    logp = OUT / log
    with open(logp, 'w') as stream:
        c = subprocess.run(argv, stdout=stream, stderr=subprocess.STDOUT, timeout=timeout)
    if c.returncode:
        raise RuntimeError(f'rc={c.returncode}: {log}')

def pick(name):
    found = [p for p in DATA.rglob(name) if p.is_file()]
    if len(found) != 1:
        raise ValueError(f'expected one {name}, found {len(found)}')
    return found[0]

def main():
    if OUT.exists():
        print('OUT exists; refusing to clobber')
        return 1
    OUT.mkdir(parents=True)
    source = OUT / 'opensbi'
    inputs = OUT / 'inputs'
    inputs.mkdir()
    source.mkdir()

    import tarfile
    archive = pick('hyp8-opensbi-455de672.tar')
    with tarfile.open(archive) as packed:
        packed.extractall(source, filter='data')
    for name in ['patch_opensbi_nopie.py', 'wrap_pie_flags.py', 'patch_opensbi_g6lc_clint.py']:
        recipe = pick(name)
        target = source if name == 'patch_opensbi_g6lc_clint.py' else source / 'Makefile'
        command([sys.executable, str(recipe), str(target)], name + '.log', 60)

    # kernel payload: the hvc-enabled 6.6.93 Image (already validated sha)
    shutil.copy2('/opt/testharness/runs/hyp8-usbpcie-fwplat/payload.bin', inputs / 'linux-payload.bin')

    # dts sources
    any_dts = pick('g6lc-hyp8-linux.dts')
    dts_src = inputs / 'dts-src'
    dts_src.mkdir()
    for candidate in any_dts.parent.glob('g6lc-hyp8*.dts*'):
        shutil.copy2(candidate, dts_src / candidate.name)

    # usb/pcie node injection (same as upstream builder, 1 ctrl + 1 host)
    platform = dts_src / 'g6lc-hyp8-platform.dtsi'
    text = platform.read_text()
    extra = []
    extra.append("""        usb@60000000 {
            compatible = "generic-xhci";
            reg = <0x0 0x60000000 0x0 0x4000>;
            interrupt-parent = <&PLIC0>;
            interrupts = <17>;
            usb3-lpm-capable;
        };
""")
    extra.append("""        pcie@61000000 {
            compatible = "pci-host-ecam-generic";
            device_type = "pci";
            reg = <0x0 0x61000000 0x0 0x1000000>;
            bus-range = <0x0 0xf>;
            #address-cells = <3>;
            #size-cells = <2>;
            ranges = <0x02000000 0x0 0x00000000 0x0 0x62000000 0x0 0x08000000>;
        };
""")
    marker = '        uart@10000000 {'
    if marker not in text:
        raise RuntimeError('uart marker missing')
    platform.write_text(text.replace(marker, ''.join(extra) + marker, 1))

    # THE FIX: linux overlay gets rng-seed + trust_bootloader + dual console
    overlay = dts_src / 'g6lc-hyp8-linux.dts'
    otext = overlay.read_text()
    seed = ' '.join('%02x' % b for b in os.urandom(64))
    bootargs = ('console=ttyS0,115200 console=hvc0 earlycon=sbi maxcpus=1 nokaslr '
                'rdinit=/init loglevel=7 random.trust_bootloader=on')
    import re
    otext, n = re.subn(r'bootargs = "[^"]*"', 'bootargs = "%s"' % bootargs, otext)
    if n != 1:
        raise RuntimeError(f'bootargs replace count {n}')
    otext = otext.replace('bootargs =', 'rng-seed = [%s];\n\t\tbootargs =' % seed, 1)
    overlay.write_text(otext)
    print('overlay patched:')
    print(otext)

    dtc = shutil.which('dtc')
    dtb = inputs / 'g6lc-hyp8-linux.dtb'
    command([dtc, '-i', str(dts_src), '-I', 'dts', '-O', 'dtb', '-o', str(dtb),
             str(dts_src / 'g6lc-hyp8-linux.dts')], 'dtc.log', 60)
    print('dtb size:', os.path.getsize(dtb), 'sha:', sha(dtb)[:32])

    build = OUT / 'build-linux-scalar'
    argv = [
        'make', '-C', str(source), f'O={build}', 'PLATFORM=generic',
        'FW_TEXT_START=0x80000000', 'FW_PAYLOAD_OFFSET=0x200000',
        'FW_PAYLOAD_FDT_ADDR=0x88000000',
        f'FW_PAYLOAD_PATH={inputs / "linux-payload.bin"}', f'FW_FDT_PATH={inputs / "g6lc-hyp8-linux.dtb"}',
        f'CROSS_COMPILE={CROSS}', 'OPENSBI_ALLOW_NO_PIE=y',
        'PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei', '-j4',
    ]
    command(argv, 'build-linux-scalar.log')
    elf = build / 'platform/generic/firmware/fw_payload.elf'
    print('BUILT elf:', elf, os.path.getsize(elf), 'sha:', sha(elf)[:48])
    # verify rng-seed inside the embedded dtb
    data = open(elf, 'rb').read()
    i = data.find(b'\xd0\x0d\xfe\xed')
    print('embedded dtb at', hex(i))
    chk = subprocess.run(['dtc', '-I', 'dtb', '-O', 'dts', '-o', '-'],
                         input=data[i:i+4096], capture_output=True)
    txt = chk.stdout.decode(errors='replace')
    print('rng-seed present:', 'rng-seed' in txt, '| trust_bootloader present:', 'trust_bootloader' in txt,
          '| usb node:', 'usb@60000000' in txt, '| pcie node:', 'pcie@61000000' in txt)
    print('HYP8_RNG_FIRMWARE_DONE')
    return 0

if __name__ == '__main__':
    sys.exit(main())
