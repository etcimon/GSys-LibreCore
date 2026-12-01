import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# Preserve and stop the completed minscan scan-control witness; its kernel-entry measurement is done.
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtminscan600 2>&1 | tail -4',capture=True,check=False,timeout=30);print(p.stdout)
stop='''
import json,os,signal
p='/opt/testharness/runs/hyp8-bootwitness-camref-openwrtminscan600/output/witness.json'
w=json.load(open(p));pid=int(w.get('pid',0));print('minscan_pid',pid)
if pid: os.kill(pid,signal.SIGTERM);print('minscan_stopped')
'''
enc=base64.b64encode(stop.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
script=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC=$BASE/out/opensbi-fastmemcpy
OUT=$BASE/out-openwrt-blsh1mscan
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-openwrt-blsh1mscan/output
mkdir -p "$OUT" "$BUILD" "$RUN"
# hyp8min defconfig already exists in the generic configs directory from the minscan build.
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min \
  FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-patched" \
  FW_FDT_PATH="$BASE/lean/g6lc-hyp8-blsh1m.dtb" \
  CROSS_COMPILE="$CROSS_COMPILE" \
  OPENSBI_ALLOW_NO_PIE=y \
  PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei \
  -j2
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo BLSH1MSCAN_PACKAGE_DONE
'''
enc=base64.b64encode(script.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-blsh1mscan.sh;chmod +x /tmp/build-blsh1mscan.sh;bash /tmp/build-blsh1mscan.sh 2>&1 | tail -30',capture=True,check=False,timeout=180);print(p.stdout);print(p.stderr[-500:])
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-blsh1mscan/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ''
print('sha',sha)
if len(sha)!=64: r.close();raise SystemExit('build/package failed')
tag='hyp8-bootwitness-camref-openwrtblsh1ms500';maxcyc=500000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
# Preserve and stop the redundant first blsh1m witness; the minscan variant replaces it.
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtblsh1m400 2>&1 | tail -4',capture=True,check=False,timeout=30);print(p.stdout)
stop='''
import json,os,signal
p='/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblsh1m400/output/witness.json'
w=json.load(open(p));pid=int(w.get('pid',0));print('blsh1m_pid',pid)
if pid: os.kill(pid,signal.SIGTERM);print('blsh1m_stopped')
'''
enc=base64.b64encode(stop.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
r.close()
