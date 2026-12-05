import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
dts=r'''// Diagnostic-only lean hyp8 Linux DT: canonical shape, 64 MiB memory.
/dts-v1/;
/ {
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "eth,ariane-bare-dev";
    model = "GSys LibreCore hyp8 simulation";
    chosen {
        stdout-path = "/soc/uart@10000000:115200";
        bootargs = "console=ttyS0 earlycon=uart8250,mmio32,0x10000000 pty.legacy_count=0 rdinit=/bin/sh loglevel=7";
    };
    cpus {
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <12500000>;
        CPU0: cpu@0 {
            device_type = "cpu";
            compatible = "riscv";
            reg = <0>;
            status = "okay";
            riscv,isa = "rv64imafdc_zba_zbb_zbs_zicboz_zicsr_zifencei";
            riscv,isa-base = "rv64i";
            riscv,isa-extensions = "i", "m", "a", "f", "d", "c", "zba", "zbb", "zbs", "zicboz", "zicsr", "zifencei";
            mmu-type = "riscv,sv39";
            tlb-split;
            riscv,cboz-block-size = <64>;
            i-cache-block-size = <16>;
            i-cache-size = <16384>;
            d-cache-block-size = <16>;
            d-cache-size = <32768>;
            CPU0_intc: interrupt-controller {
                #address-cells = <0>;
                #interrupt-cells = <1>;
                interrupt-controller;
                compatible = "riscv,cpu-intc";
            };
        };
        cpu-map { cluster0 { core0 { thread0 { cpu = <&CPU0>; }; }; }; };
    };
    memory@80000000 {
        device_type = "memory";
        reg = <0x0 0x80000000 0x0 0x4000000>;
    };
    soc {
        #address-cells = <2>;
        #size-cells = <2>;
        compatible = "simple-bus";
        ranges;
        clint@2000000 {
            compatible = "sifive,clint0", "riscv,clint0";
            interrupts-extended = <&CPU0_intc 3>, <&CPU0_intc 7>;
            reg = <0x0 0x2000000 0x0 0xc0000>;
        };
        PLIC0: interrupt-controller@c000000 {
            compatible = "sifive,plic-1.0.0", "riscv,plic0";
            #address-cells = <0>;
            #interrupt-cells = <1>;
            interrupt-controller;
            interrupts-extended = <&CPU0_intc 11>, <&CPU0_intc 9>;
            reg = <0x0 0xc000000 0x0 0x4000000>;
            riscv,ndev = <30>;
        };
        uart@10000000 {
            compatible = "ns16550a";
            reg = <0x0 0x10000000 0x0 0x1000>;
            clock-frequency = <50000000>;
            current-speed = <115200>;
            interrupt-parent = <&PLIC0>;
            interrupts = <1>;
            reg-shift = <2>;
            reg-io-width = <4>;
        };
    };
};
'''
script='''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
OUT=$BASE/out-openwrt-leansh
RUN=/opt/testharness/runs/fw1cpu-openwrt-leansh/output
mkdir -p "$OUT" "$RUN" "$BASE/lean"
python3 - <<'PYEX'
from pathlib import Path
fw=Path('/opt/testharness/runs/fw1cpu-openwrt-fastuartsh12m/output/fw_payload.elf').read_bytes()
img=fw[0x26000:0x26000+21871616]
Path('/opt/testharness/smt2pkg/Image-openwrt-patched').write_bytes(img)
import hashlib
print('PATCHED_IMAGE_SHA',hashlib.sha256(img).hexdigest(),len(img))
PYEX
cat /opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dts >/dev/null
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i /opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dts -o /opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dtb
cd "$BASE"
export G6LC_SMT2=$BASE/software/smt2-linux
export SMT2_LINUX_OUT="$OUT"
export OPENSBI_SRC="$BASE/out/opensbi-fastmemcpy"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=$BASE/Image-openwrt-patched
export G6LC_DTS=/opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dts
export G6LC_DTB=/opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dtb
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
cp "$OUT/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo LEANSH_PACKAGE_DONE
'''
encs=base64.b64encode(script.encode()).decode();encd=base64.b64encode(dts.encode()).decode()
cmd='echo '+encd+'|base64 -d > /opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dts 2>/dev/null || { mkdir -p /opt/testharness/smt2pkg/lean; echo '+encd+'|base64 -d > /opt/testharness/smt2pkg/lean/g6lc-hyp8-leansh.dts; };echo '+encs+'|base64 -d > /opt/testharness/build-openwrt-leansh.sh;chmod +x /opt/testharness/build-openwrt-leansh.sh;nohup bash /opt/testharness/build-openwrt-leansh.sh >/opt/testharness/build-logs/openwrt-leansh.log 2>&1 </dev/null & echo LEAN_BUILD_PID=$!'
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);print(p.stderr[-300:]);r.close()
