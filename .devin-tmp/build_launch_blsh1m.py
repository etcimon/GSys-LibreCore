import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
prep=r'''
from pathlib import Path
import re
base=Path('/opt/testharness/smt2pkg')
dts=(base/'lean/g6lc-hyp8-blsh.dts').read_text()
dts2,n=re.subn(r'timebase-frequency = <12500000>;','timebase-frequency = <1000000>;',dts,count=1)
print('timebase_replacements',n)
if n!=1: raise SystemExit('timebase replacement failed')
(base/'lean/g6lc-hyp8-blsh1m.dts').write_text(dts2)
print('image_exists',(base/'Image-openwrt-nohvc-patched').exists(),(base/'Image-openwrt-nohvc-patched').stat().st_size if (base/'Image-openwrt-nohvc-patched').exists() else 0)
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
build=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
OUT=$BASE/out-openwrt-blsh1m
RUN=/opt/testharness/runs/fw1cpu-openwrt-blsh1m/output
mkdir -p "$OUT" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i /opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh1m.dts -o /opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh1m.dtb
cd "$BASE"
export G6LC_SMT2=$BASE/software/smt2-linux
export SMT2_LINUX_OUT="$OUT"
export OPENSBI_SRC="$BASE/out/opensbi-fastmemcpy"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=$BASE/Image-openwrt-nohvc-patched
export G6LC_DTS=/opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh1m.dts
export G6LC_DTB=/opt/testharness/smt2pkg/lean/g6lc-hyp8-blsh1m.dtb
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
cp "$OUT/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo BLSH1M_PACKAGE_DONE
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-blsh1m.sh;chmod +x /tmp/build-blsh1m.sh;bash /tmp/build-blsh1m.sh 2>&1 | tail -25',capture=True,check=False,timeout=120);print(p.stdout);print(p.stderr[-400:])
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-blsh1m/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else '';r.close()
print('sha',sha)
if len(sha)!=64: raise SystemExit('build/package failed')
tag='hyp8-bootwitness-camref-openwrtblsh1m400';maxcyc=400000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
