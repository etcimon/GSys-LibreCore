echo PROCS
ps -eo pid,etime,cmd | grep -E 'run_hyp8_integration.py|testharness_proxy.py|Vg6lc_testharness.mk|Variane_testharness' | grep -v grep || true
echo DIRS
for t in hyp8-integ-poshead-camref2-storamic hyp8-integ-poshead-camref2-storamic-bopt hyp8-bootwitness-camref-storamicbopt2500; do
 echo ==$t
 ls -ld /opt/testharness/runs/$t /opt/testharness/runs/$t/output 2>/dev/null || true
 ls -l /opt/testharness/runs/$t/output/results.json /opt/testharness/runs/$t/output/model/Variane_testharness /opt/testharness/runs/$t/output/witness.json /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null || true
done
echo BOPT_FILES
find /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output -maxdepth 2 -type f 2>/dev/null | head -40
