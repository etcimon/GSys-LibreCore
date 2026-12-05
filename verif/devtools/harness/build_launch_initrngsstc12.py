import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
seed='9d 3a 51 c7 18 e2 44 b6 7f 05 d9 28 ac 61 83 0e f4 72 1b 59 c0 36 aa 8d 24 e7 90 4c d3 16 68 be'
prep=r'''
from pathlib import Path
base=Path('/opt/testharness/smt2pkg')
s=(base/'lean/g6lc-hyp8-initfastsstc12.dts').read_text()
if 'rng-seed' in s: print('rng-seed already present in source')
s=s.replace('        stdout-path = "/soc/uart@10000000:115200";\n','        stdout-path = "/soc/uart@10000000:115200";\n        rng-seed = [SEEDREP];\n',1)
if 'rng-seed' not in s or 'initcall_debug' in s or 'rdinit=' in s:raise SystemExit('bad rngseed dts')
(base/'lean/g6lc-hyp8-initrngsstc12.dts').write_text(s)
print('prepared','sstc' in s,'<12500000>' in s,'rngseed',s.count('rng-seed'))
'''.replace('SEEDREP',seed)
enc=base64.b64encode(prep.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout)
build=r'''#!/bin/bash
set -euo pipefail
BASE=/opt/testharness/smt2pkg;SRC=$BASE/out/opensbi-fastmemcpy;OUT=$BASE/out-openwrt-initrngsstc12;BUILD=$OUT/opensbi-build;RUN=/opt/testharness/runs/fw1cpu-openwrt-initrngsstc12/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
python3 /opt/testharness/smt2pkg/software/smt2-linux/scripts/dts_to_dtb.py -i "$BASE/lean/g6lc-hyp8-initrngsstc12.dts" -o "$BASE/lean/g6lc-hyp8-initrngsstc12.dtb"
python3 - <<'PYDTB'
from pathlib import Path
b=(Path('/opt/testharness/smt2pkg/lean/g6lc-hyp8-initrngsstc12.dtb')).read_bytes()
print('dtb_rng_seed_bytes',b.count(bytes.fromhex('9d3a51c718e244b6')))
PYDTB
make -C "$SRC" O="$BUILD" PLATFORM=generic PLATFORM_DEFCONFIG=hyp8min FW_TEXT_START=0x80000000 FW_PAYLOAD_PATH="$BASE/Image-openwrt-nohvc-patched" FW_FDT_PATH="$BASE/lean/g6lc-hyp8-initrngsstc12.dtb" CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >/tmp/build-initrngsstc12.log 2>&1
cp "$BUILD/platform/generic/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
'''
enc=base64.b64encode(build.encode()).decode();p=r.run('echo '+enc+'|base64 -d >/tmp/birng12.sh;bash /tmp/birng12.sh 2>&1|tail -6',capture=True,check=False,timeout=180);print(p.stdout)
lines=p.stdout.strip().splitlines();shas=[x for x in lines if len(x)==64 and all(c in '0123456789abcdef' for c in x)]
if not shas:r.close();raise SystemExit('build failed')
sha=shas[-1];tag='hyp8-bootwitness-camref-openwrtinitrngsstc12-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None);print('launch',tag,sha);subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False);r.close()
