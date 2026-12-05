import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
old='hyp8-bootwitness-camref-openwrtinitzrone800'
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+old+' 2>&1|tail -4',capture=True,check=False,timeout=40);print(p.stdout)
stop='''
import json,os,signal
tag='hyp8-bootwitness-camref-openwrtinitzrone800'
w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print('old pid',pid)
if pid: os.kill(pid,signal.SIGTERM);print('stopped')
'''
enc=base64.b64encode(stop.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
prep='''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
s=(base/'lean/g6lc-hyp8-initzrb.dts').read_text()
if 'loglevel=7' not in s: raise SystemExit('loglevel=7 missing')
s=s.replace('loglevel=7','loglevel=8',1)
(base/'lean/g6lc-hyp8-initzlog8.dts').write_text(s)
print('loglevel8',('loglevel=8' in s),('initcall_debug' in s))
'''
enc=base64.b64encode(prep.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initzlog8;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initzlog8/output
mkdir -p "$OUT" "$BUILD" "$RUN"
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initzlog8.dts" -o "$BASE/lean/g6lc-hyp8-initzlog8.dtb"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrone" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initzlog8.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initzlog8.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bil8.sh;bash /tmp/bil8.sh 2>&1|tail -5',capture=True,check=False,timeout=180);print(p.stdout)
sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ''
if len(sha)!=64: r.close();raise SystemExit('build failed')
tag='hyp8-bootwitness-camref-openwrtinitzlog8-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,sha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False);r.close()
