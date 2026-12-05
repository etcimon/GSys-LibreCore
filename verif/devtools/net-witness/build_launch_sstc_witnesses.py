import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# Preserve then retire the just-started wrong-ISA xlog scan; its replacement is cheap to restart.
old='hyp8-bootwitness-camref-openwrtinitxlog8-800'
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+old+' 2>&1|tail -2',capture=True,check=False,timeout=50);print(p.stdout)
stop='''
import json,os,signal
tag='hyp8-bootwitness-camref-openwrtinitxlog8-800'
try:
 w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print('old pid',pid)
 if pid: os.kill(pid,signal.SIGTERM);print('stopped')
except Exception as e: print('stop error',repr(e))
'''
enc=base64.b64encode(stop.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout)
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
isa='riscv,isa = "rv64imafdc_zba_zbb_zbs_zicbom_zicboz_zacas";'
ext='riscv,isa-extensions = "i", "m", "a", "f", "d", "c", "b", "zicntr", "zicsr", "zifencei", "zihpm", "zba", "zbb", "zbs", "zcb", "zicond", "zicbom", "zicboz", "zicbop", "zacas", "zkn", "sstc", "sscofpmf", "zihintpause", "svpbmt", "zimop", "zcmop", "zihintntl", "zfhmin", "zfa", "zicclsm", "za64rs", "ziccif", "ziccrse", "ziccamoa", "zawrs", "zabha";'
for srcname,dstname in [
 ('g6lc-hyp8-blshzfast.dts','g6lc-hyp8-blshzsstc.dts'),
 ('g6lc-hyp8-initzlog8.dts','g6lc-hyp8-initxsstc.dts')]:
 s=(base/'lean'/srcname).read_text()
 lines=[];donei=donee=False
 for ln in s.splitlines():
  if 'riscv,isa =' in ln and not donei:
   ln=ln[:len(ln)-len(ln.lstrip())]+isa;donei=True
  elif 'riscv,isa-extensions =' in ln and not donee:
   ln=ln[:len(ln)-len(ln.lstrip())]+ext;donee=True
  lines.append(ln)
 out='\n'.join(lines)+'\n'
 if not (donei and donee):raise SystemExit('missing isa lines '+srcname)
 (base/'lean'/dstname).write_text(out)
 print(dstname,'sstc',('sstc' in out),'zicclsm',('zicclsm' in out))
'''
enc=base64.b64encode(prep.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
build_one() {
 local name="$1" dts="$2" image="$3"
 local out="$BASE/out-$name"; local build="$out/opensbi-build"; local run="/opt/testharness/runs/fw1cpu-$name/output"
 mkdir -p "$out" "$build" "$run"
 python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/$dts.dts" -o "$BASE/lean/$dts.dtb"
 make -C "$SRC" O="$build" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/$image" FW_FDT_PATH="$BASE/lean/$dts.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"/tmp/build-$name.log" 2>&1
 cp "$build/platform/generic/firmware/fw_payload.elf" "$run/fw_payload.elf"
 sha256sum "$run/fw_payload.elf" | awk '{print $1}' | tee "$run/firmware.sha256"
}
build_one openwrt-blshzsstc g6lc-hyp8-blshzsstc Image-openwrt-nohvc-zrone
build_one openwrt-initxsstc g6lc-hyp8-initxsstc Image-openwrt-nohvc-zrxlog
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bsstc.sh;bash /tmp/bsstc.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if len(shas)<2:r.close();raise SystemExit('build failed')
for tag,fwsha,maxcyc in [
 ('hyp8-bootwitness-camref-openwrtblshzsstc500',shas[0],500000000),
 ('hyp8-bootwitness-camref-openwrtinitxsstc800',shas[1],800000000)]:
 plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
 cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={fwsha}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
 env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,fwsha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
r.close()
