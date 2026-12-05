import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
import re,hashlib
base=Path('/opt/testharness/smt2pkg')
# Start from the corrected reserved-memory/conservative-blacklist DT.
src=base/'lean/g6lc-hyp8-initblj12r2.dts'
s=src.read_text()
if 'reserved-memory' not in s: raise SystemExit('reserved-memory missing')
# External uncompressed full OpenWrt initrd at 0x82000000 (within 64 MiB).
cpio=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio')
raw=cpio.read_bytes()
if len(raw)!=7303680 or raw[:6]!=b'070701': raise SystemExit('unexpected full cpio')
start=0x82000000;end=start+len(raw)
# Insert initrd properties in chosen after bootargs line if absent.
if 'linux,initrd-start' not in s:
 s=s.replace('        bootargs = ',f'        linux,initrd-start = <0x0 0x{start:x}>;\n        linux,initrd-end = <0x0 0x{end:x}>;\n        bootargs = ',1)
out=base/'lean/g6lc-hyp8-initblj12xrd.dts';out.write_text(s)
# Composite payload: exact-mini embedded kernel padded so the external full cpio lands at 0x82000000.
kernel=(base/'Image-openwrt-nohvc-zumini-e').read_bytes()
payload_base=0x80200000
padlen=start-payload_base
if len(kernel)>padlen: raise SystemExit('kernel does not fit before initrd')
comp=kernel+bytes(padlen-len(kernel))+raw
cp=base/'Image-openwrt-nohvc-zumini-e-xrd64';cp.write_bytes(comp)
print('prepared dts',out,'composite',cp,'kernel',len(kernel),'padlen',padlen,'cpio',len(raw),'end',hex(end),'sha',hashlib.sha256(comp).hexdigest())
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
if p.returncode!=0:r.close();raise SystemExit('prep failed')
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initblj12xrd;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initblj12xrd/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initblj12xrd.dts" -o "$BASE/lean/g6lc-hyp8-initblj12xrd.dtb"
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zumini-e-xrd64" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initblj12xrd.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initblj12xrd.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bixrd.sh;bash /tmp/bixrd.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if not shas:r.close();raise SystemExit('build failed')
sha=shas[-1];tag='hyp8-bootwitness-camref-openwrtinitxrd64-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,sha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False);r.close()
