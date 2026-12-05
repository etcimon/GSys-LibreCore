import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
# Retire the 1 MHz first-pass SSTC witnesses before they burn scan time; the canonical-rate replacements are the meaningful experiment.
stopscr='''
import json,os,signal
for tag in ['hyp8-bootwitness-camref-openwrtblshzsstc500','hyp8-bootwitness-camref-openwrtinitxsstc800']:
 try:
  w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print(tag,'pid',pid)
  if pid:os.kill(pid,signal.SIGTERM);print(tag,'stopped')
 except Exception as e:print(tag,'stop',type(e).__name__)
'''
enc=base64.b64encode(stopscr.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout)
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
for srcname,dstname in [('g6lc-hyp8-blshzsstc.dts','g6lc-hyp8-blshzsstc12.dts'),('g6lc-hyp8-initxsstc.dts','g6lc-hyp8-initxsstc12.dts')]:
 s=(base/'lean'/srcname).read_text()
 if 'timebase-frequency = <1000000>;' not in s:raise SystemExit('missing 1mhz '+srcname)
 s=s.replace('timebase-frequency = <1000000>;','timebase-frequency = <12500000>;',1)
 (base/'lean'/dstname).write_text(s)
 print(dstname,'tb12500000',('<12500000>' in s),'sstc',('sstc' in s))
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
build_one openwrt-blshzsstc12 g6lc-hyp8-blshzsstc12 Image-openwrt-nohvc-zrone
build_one openwrt-initxsstc12 g6lc-hyp8-initxsstc12 Image-openwrt-nohvc-zrxlog
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/bsstc12.sh;bash /tmp/bsstc12.sh 2>&1|tail -8',capture=True,check=False,timeout=240);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if len(shas)<2:r.close();raise SystemExit('build failed')
for tag,fwsha,maxcyc in [
 ('hyp8-bootwitness-camref-openwrtblshzsstc12-500',shas[0],500000000),
 ('hyp8-bootwitness-camref-openwrtinitxsstc12-800',shas[1],800000000)]:
 plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
 cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={fwsha}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
 env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,fwsha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
r.close()
