import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
INT='hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0'
RUN='/opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1'
SRC='/opt/testharness/runs/mc-l1ld-q-hitmaxl2es-t1'
W='/opt/testharness/runs/l1exact-hitmaxl2es-watcher'
r=th.Remote(th.HOST); r.start_master()
try:
 watcher=f'''#!/usr/bin/env bash
set -u
mkdir -p {W}
exec >{W}/watcher.log 2>&1
for i in $(seq 1 240); do
  if test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness; then
    echo MODEL_READY $(date -Is)
    mkdir -p {RUN}/output {RUN}/scripts
    if [ ! -d {RUN}/data ]; then cp -a {SRC}/data {RUN}/data; fi
    cp {SRC}/scripts/run_hyp8_mc_directed.py {RUN}/scripts/
    cat > {RUN}/launch.sh <<'EOS'
#!/usr/bin/env bash
cd {RUN}
export TH_OUT_DIR={RUN}/output
export TH_DATA_DIR={RUN}/data
export HYP8_INT_TAG={INT}
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 ITER=1"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=250000
python3 -u {RUN}/scripts/run_hyp8_mc_directed.py > {RUN}/output/driver.log 2>&1
echo $? > {RUN}/output/rc
EOS
    chmod +x {RUN}/launch.sh
    cd {RUN}
    setsid ./launch.sh </dev/null >/dev/null 2>&1 &
    echo EXACT_L1_LAUNCHED $(date -Is)
    exit 0
  fi
  echo WAIT $i $(date -Is)
  sleep 60
done
echo WATCHER_TIMEOUT $(date -Is)
exit 2
'''
 lp=Path('.devin-tmp/l1exact_watcher.sh'); lp.write_text(watcher)
 r.push(lp,f'{W}.sh')
 st=r.run(f'chmod +x {W}.sh; mkdir -p {W}; if pgrep -f l1exact-hitmaxl2es-watcher.sh >/dev/null; then echo ALREADY_RUNNING; else setsid {W}.sh </dev/null >/dev/null 2>&1 & echo WATCHER_LAUNCHED; fi',check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
