import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep='''
from pathlib import Path
import re
base=Path('/opt/testharness/smt2pkg')
dts=(base/'lean/g6lc-hyp8-leaninit.dts').read_text()
print('orig_timebases',re.findall(r'timebase-frequency = <[^>]+>',dts))
dts2,n=re.subn(r'timebase-frequency = <[^>]+>;','timebase-frequency = <1000000>;',dts,count=1)
print('timebase_replacements',n)
if n!=1: raise SystemExit('timebase replacement failed')
(base/'lean/g6lc-hyp8-initzrb.dts').write_text(dts2)
print('has_rdinit','rdinit=' in dts2,'bootargs',re.search(r'bootargs = "([^"]+)"',dts2).group(1)[:180])
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
build=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC=$BASE/out/opensbi-fastmemcpy
OUT=$BASE/out-openwrt-initzrb
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-openwrt-initzrb/output
mkdir -p "$OUT" "$BUILD" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initzrb.dts" -o "$BASE/lean/g6lc-hyp8-initzrb.dtb"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min \
  FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrbelow" \
  FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initzrb.dtb" \
  CROSS_COMPILE="$CROSS_COMPILE" \
  OPENSBI_ALLOW_NO_PIE=y \
  PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei \
  -j2
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo INITZRB_PACKAGE_DONE
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-initzrb.sh;chmod +x /tmp/build-initzrb.sh;bash /tmp/build-initzrb.sh 2>&1 | tail -25',capture=True,check=False,timeout=180);print(p.stdout);print(p.stderr[-400:])
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-initzrb/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ''
print('sha',sha)
if len(sha)!=64: r.close();raise SystemExit('build/package failed')
tag='hyp8-bootwitness-camref-openwrtinitzrb800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
r.close()
