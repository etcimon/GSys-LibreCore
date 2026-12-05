import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# Preserve then retire the short-lived zero-scalar variants before replacing them
# with the rejection-safe one-scalar variants.
for tag in ['hyp8-bootwitness-camref-openwrtblshzrb500','hyp8-bootwitness-camref-openwrtinitzrb800']:
 p=r.run(f'python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force {tag} 2>&1 | tail -4',capture=True,check=False,timeout=30);print(p.stdout)
stop='''
import json,os,signal
for tag in ['hyp8-bootwitness-camref-openwrtblshzrb500','hyp8-bootwitness-camref-openwrtinitzrb800']:
 try:
  w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print(tag,'pid',pid)
  if pid: os.kill(pid,signal.SIGTERM);print(tag,'stopped')
 except Exception as e: print(tag,'stop error',repr(e))
'''
enc=base64.b64encode(stop.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
patch='''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrbelow')
dst=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone')
b=bytearray(src.read_bytes());base=0xffffffff80000000
one=bytes.fromhex('1305100067800000')  # li a0,1; ret
zero=bytes.fromhex('1305000067800000') # li a0,0; ret
oldzero=bytes.fromhex('1305000067800000')
orig=bytes.fromhex('397122f806fc8000')
# Scalar producers return one. This is rejection-safe for inline constant-ceiling
# fast paths because ceil*1 has low half ceil, always above the strict rejection bound.
for name,va in [('get_random_u8',0xffffffff8036121e),('get_random_u16',0xffffffff803612d2),('get_random_u32',0xffffffff8036138a),('get_random_u64',0xffffffff803614a0)]:
 off=va-base;old=bytes(b[off:off+8]);print(name,hex(off),'old',old.hex())
 if old not in (orig,oldzero): raise SystemExit('unexpected scalar prologue '+name)
 b[off:off+8]=one
# Out-of-line variable-ceiling helper remains an immediate deterministic zero.
va=0xffffffff8036143e;off=va-base
print('below',hex(off),bytes(b[off:off+8]).hex())
if bytes(b[off:off+8])!=zero: raise SystemExit('below is not zero-patched')
dst.write_bytes(b)
print('image',dst,'sha',hashlib.sha256(b).hexdigest(),len(b))
'''
enc=base64.b64encode(patch.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
if 'image /' not in p.stdout: r.close();raise SystemExit('patch failed')
# Build both payloads sequentially in fresh OpenSBI output directories.
build=r'''#!/bin/bash
set -euxo pipefail
BASE=/opt/testharness/smt2pkg
SRC=$BASE/out/opensbi-fastmemcpy
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
for spec in blshzrone:g6lc-hyp8-blsh1m.dtb initzrone:g6lc-hyp8-initzrb.dtb; do
  name=${spec%%:*}; dtb=${spec#*:}
  OUT=$BASE/out-openwrt-$name; BUILD=$OUT/opensbi-build; RUN=/opt/testharness/runs/fw1cpu-openwrt-$name/output
  mkdir -p "$OUT" "$BUILD" "$RUN"
  make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min \
    FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-zrone" FW_FDT_PATH="$BASE/lean/$dtb" \
    CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-$name.log 2>&1
  cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
  sha256sum "$RUN/fw_payload.elf" | awk '{print $1"  fw_payload.elf"}' | tee "$RUN/firmware.sha256"
  echo ${name}_PACKAGE_DONE
done
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/build-zrone.sh;chmod +x /tmp/build-zrone.sh;bash /tmp/build-zrone.sh 2>&1 | tail -25',capture=True,check=False,timeout=360);print(p.stdout);print(p.stderr[-400:])
shas=[]
for d in ['fw1cpu-openwrt-blshzrone','fw1cpu-openwrt-initzrone']:
 p=r.run("awk '{print $1}' /opt/testharness/runs/"+d+"/output/firmware.sha256 2>/dev/null",capture=True,check=False,timeout=10);sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else '';print(d,sha);shas.append(sha)
if any(len(x)!=64 for x in shas): r.close();raise SystemExit('build/package failed')
for tag,sha,maxcyc in [('hyp8-bootwitness-camref-openwrtblshzrone500',shas[0],500000000),('hyp8-bootwitness-camref-openwrtinitzrone800',shas[1],800000000)]:
 plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
 cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
  '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}',
  '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,
  'verif/regress/remote/run_hyp8_witness.py']
 env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
 print('launch',tag)
 subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
r.close()
