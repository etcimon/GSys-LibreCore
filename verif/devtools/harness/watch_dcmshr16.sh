#!/usr/bin/env bash
# poll for build completion then launch measurement
for i in $(seq 1 120); do
  res=$(python - <<'PY' 2>/dev/null
import sys
sys.path.insert(0,'verif/regress/remote')
try:
    import testharness_proxy as th
    r=th.Remote(th.HOST); r.start_master()
    st=r.run("cat /opt/testharness/runs/hyp8-witness-hpdautopf-dcmshr16/results.json 2>/dev/null",check=False,capture=True,timeout=25)
    print('BUILT' if 'BUILD_COMPLETE' in (st.stdout or '') else 'WAIT')
    r.close()
except Exception:
    print('WAIT')
PY
)
  if [ "$res" = "BUILT" ]; then
    echo "$(date +%H:%M:%S) build done, launching measurement" >> .devin-tmp/watch-dcmshr16.log
    python .devin-tmp/run_directed_model.py hyp8-witness-hpdautopf-dcmshr16 mc-directed-dcmshr16-t1 "mc_boot_sanity mc_l3_stride_scan mc_l2_write_read" > .devin-tmp/mc-dcmshr16.log 2>&1
    echo "$(date +%H:%M:%S) measurement finished" >> .devin-tmp/watch-dcmshr16.log
    exit 0
  fi
  sleep 120
done
