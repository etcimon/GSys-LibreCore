#!/usr/bin/env bash
done_r=0; done_c=0
for i in $(seq 1 200); do
  if [ $done_r -eq 0 ]; then
    if python -c "
import sys; sys.path.insert(0,'verif/regress/remote')
try:
    import testharness_proxy as th
    r=th.Remote(th.HOST); r.start_master()
    st=r.run('cat /opt/testharness/runs/hyp8-witness-hpdautopf-rtab16/results.json 2>/dev/null',check=False,capture=True,timeout=25)
    sys.exit(0 if 'BUILD_COMPLETE' in (st.stdout or '') else 1)
except Exception: sys.exit(1)
" 2>/dev/null; then
      echo "$(date +%H:%M:%S) rtab16 built, measuring" >> .devin-tmp/watch-rc.log
      python .devin-tmp/run_directed_model.py hyp8-witness-hpdautopf-rtab16 mc-directed-rtab16-t1 "mc_boot_sanity mc_l3_stride_scan mc_l2_write_read" > .devin-tmp/mc-rtab16.log 2>&1 &
      done_r=1
    fi
  fi
  if [ $done_c -eq 0 ]; then
    if python -c "
import sys; sys.path.insert(0,'verif/regress/remote')
try:
    import testharness_proxy as th
    r=th.Remote(th.HOST); r.start_master()
    st=r.run('cat /opt/testharness/runs/hyp8-witness-hpdautopf-combo/results.json 2>/dev/null',check=False,capture=True,timeout=25)
    sys.exit(0 if 'BUILD_COMPLETE' in (st.stdout or '') else 1)
except Exception: sys.exit(1)
" 2>/dev/null; then
      echo "$(date +%H:%M:%S) combo built, measuring" >> .devin-tmp/watch-rc.log
      python .devin-tmp/run_directed_model.py hyp8-witness-hpdautopf-combo mc-directed-combo-t1 "mc_boot_sanity mc_l3_stride_scan mc_l2_write_read" > .devin-tmp/mc-combo.log 2>&1 &
      done_c=1
    fi
  fi
  [ $done_r -eq 1 ] && [ $done_c -eq 1 ] && exit 0
  sleep 150
done
