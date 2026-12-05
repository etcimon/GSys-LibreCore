import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
OLD='mc-valid-hitmaxl2es-t1'
TAG='mc-valid-hitmaxl2es-t2'
INT='hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0'
SRC='/opt/testharness/src/closure-mc-hitmaxl2es-l2pfevict-l3d8q0'
RUN=f'/opt/testharness/runs/{TAG}'
TESTS='mc_store_load_new_line mc_shared_line_resident mc_shared_line_quiet mc_multi_writer_line mc_l3_evict_inclusion mc_cas_lock_handoff mc_amo_ld_order mc_two_inval_backpressure mc_zicclsm_ooo_overlap mini_wt_delay_ld'
r=th.Remote(th.HOST); r.start_master()
try:
 # Stop the slow stall-census validation attempt; it is a measurement-launch mistake, not RTL evidence.
 py=f'''
import os,signal,time
needle="/opt/testharness/runs/{OLD}/scripts/run_hyp8_mc_directed.py"
v=[]
for pid in filter(str.isdigit,os.listdir("/proc")):
 try: cmd=open(f"/proc/{{pid}}/cmdline","rb").read().decode("utf-8","replace").replace(chr(0)," ")
 except Exception: continue
 if needle in cmd or "/opt/testharness/runs/{OLD}/output/elf/" in cmd: v.append((int(pid),cmd[:120]))
print("OLD_VICTIMS",v)
for pid,cmd in v:
 try: os.kill(pid,signal.SIGTERM)
 except ProcessLookupError: pass
'''
 st=r.run("python3 - <<'EOS'\n"+py+"\nEOS",check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
 st=r.run(f'mkdir -p {RUN}/output {RUN}/scripts && echo PREPARED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
 r.push(Path('verif/regress/remote/run_hyp8_mc_directed.py'),f'{RUN}/scripts/run_hyp8_mc_directed.py')
 launch=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p {RUN}/output
cd {RUN}/output
export TH_OUT_DIR={RUN}/output
export TH_DATA_DIR={SRC}/verif/tests/custom
export HYP8_INT_TAG={INT}
export HYP8_MC_TESTS="{TESTS}"
export HYP8_MAX_CYCLES=2000000
export HYP8_TEST_DEFINES="NHARTS=8"
python3 -u {RUN}/scripts/run_hyp8_mc_directed.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
'''
 lp=Path('.devin-tmp/launch_hitmaxl2es_validation_fast.sh'); lp.write_text(launch)
 r.push(lp,f'{RUN}/launch.sh')
 st=r.run(f'chmod +x {RUN}/launch.sh; cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo FAST_VALIDATION_LAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
