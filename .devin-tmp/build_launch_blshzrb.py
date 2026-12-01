import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# Preserve the two witnesses before stopping them: both carry the scalar-zero-random
# diagnostic flaw and either are or would be trapped in __get_random_u32_below.
for tag in ['hyp8-bootwitness-camref-openwrtblsh300','hyp8-bootwitness-camref-openwrtblsh1ms500']:
 p=r.run(f'python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force {tag} 2>&1 | tail -4',capture=True,check=False,timeout=30);print(p.stdout)
stop='''
import json,os,signal
for tag in ['hyp8-bootwitness-camref-openwrtblsh300','hyp8-bootwitness-camref-openwrtblsh1ms500']:
 try:
  w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print(tag,'pid',pid)
  if pid: os.kill(pid,signal.SIGTERM);print(tag,'stopped')
 except Exception as e: print(tag,'stop error',repr(e))
'''
enc=base64.b64encode(stop.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
# Patch __get_random_u32_below as well as the already patched scalar u32/u64 producers.
patch='''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched')
dst=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrbelow')
b=bytearray(src.read_bytes())
base=0xffffffff80000000
patch=bytes.fromhex('1305000067800000')
# Verify the existing scalar patches remain present.
for name,va in [('get_random_u32',0xffffffff8036138a),('get_random_u64',0xffffffff803614a0)]:
 off=va-base
 print(name,hex(off),bytes(b[off:off+8]).hex())
 if bytes(b[off:off+8])!=patch: raise SystemExit('missing prior scalar patch '+name)
va=0xffffffff8036143e;off=va-base
old=bytes(b[off:off+8]);print('below_old',hex(off),old.hex())
if old!=bytes.fromhex('011122e826e406ec'): raise SystemExit('unexpected below prologue')
b[off:off+8]=patch
dst.write_bytes(b)
print('below_new',bytes(b[off:off+8]).hex())
print('image',dst,'sha',hashlib.sha256(b).hexdigest(),len(b))
'''
enc=base64.b64encode(patch.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
if 'below_new' not in p.stdout: r.close();raise SystemExit('patch failed')
build=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC=$BASE/out/opensbi-fastmemcpy
OUT=$BASE/out-openwrt-blshzrb
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-openwrt-blshzrb/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min \
  FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrbelow" \
  FW_FDT_PATH="$BASE/lean/g6lc-hyp8-blsh1m.dtb" \
  CROSS_COMPILE="$CROSS_COMPILE" \
  OPENSBI_ALLOW_NO_PIE=y \
  PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei \
  -j2
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
echo BLSHZRB_PACKAGE_DONE
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-blshzrb.sh;chmod +x /tmp/build-blshzrb.sh;bash /tmp/build-blshzrb.sh 2>&1 | tail -28',capture=True,check=False,timeout=180);print(p.stdout);print(p.stderr[-400:])
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-blshzrb/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ''
print('sha',sha)
if len(sha)!=64: r.close();raise SystemExit('build/package failed')
tag='hyp8-bootwitness-camref-openwrtblshzrb500';maxcyc=500000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
r.close()
