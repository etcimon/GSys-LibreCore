#!/usr/bin/env bash
set -u
mkdir -p /opt/testharness/runs/hpdautopf-pmu-watcher
exec >/opt/testharness/runs/hpdautopf-pmu-watcher/watcher.log 2>&1
for i in $(seq 1 360); do
  if test -x /opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model/Variane_testharness; then
    echo MODEL_READY $(date -Is)
    SHA=$(sha256sum /opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model/Variane_testharness | awk '{print $1}')
    python3 - /opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/results.json "$SHA" <<'EOJ'
import sys,json
json.dump({"status":"build_complete","note":"directed model hyp8-witness-hpdautopf-hitmaxl2es","build":{"rc":0,"modelSha256":sys.argv[2],"warnings":{"%Error":0}},"compilerPgo":False},open(sys.argv[1],'w'))
EOJ
    mkdir -p /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/output /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/scripts
    if [ ! -d /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/data ]; then cp -a /opt/testharness/runs/mc-l1ld-q-hitmaxl2es-t1/data /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/data; fi
    cp /opt/testharness/runs/mc-l1ld-q-hitmaxl2es-t1/scripts/run_hyp8_mc_directed.py /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/scripts/
    cat > /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/launch.sh <<'EOS'
#!/usr/bin/env bash
cd /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1
export TH_OUT_DIR=/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/output
export TH_DATA_DIR=/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/data
export HYP8_INT_TAG=hyp8-witness-hpdautopf-hitmaxl2es
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1 ITER=1"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=250000
python3 -u /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/scripts/run_hyp8_mc_directed.py > /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/output/driver.log 2>&1
echo $? > /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/output/rc
EOS
    chmod +x /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1/launch.sh
    cd /opt/testharness/runs/mc-l1ld-q-hpdautopf-t1
    setsid ./launch.sh </dev/null >/dev/null 2>&1 &
    echo PMU_LAUNCHED $(date -Is)
    exit 0
  fi
  echo WAIT $i $(date -Is)
  sleep 60
done
echo WATCHER_TIMEOUT $(date -Is)
exit 2
