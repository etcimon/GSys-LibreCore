echo '===t4 results.json'
cat /opt/testharness/runs/hyp8-zicclsm-all-t4/output/results.json 2>/dev/null || echo missing
echo '===t4 filesizes'
find /opt/testharness/runs/hyp8-zicclsm-all-t4/output -maxdepth 1 -printf '%f %s %TY-%Tm-%TdT%TH:%TM:%TS\n' 2>/dev/null | sort | head -80
for f in hyp8_zicclsm.log mc_store_load_new_line.log mc_zicclsm_ooo_overlap.log build_driver.log; do
  echo "===tail $f"
  tail -80 "/opt/testharness/runs/hyp8-zicclsm-all-t4/output/$f" 2>/dev/null || echo missing
done
echo '===witness all4 filesizes'
find /opt/testharness/runs/hyp8-witness-zicclsm-all4/output -maxdepth 1 -printf '%f %s %TY-%Tm-%TdT%TH:%TM:%TS\n' 2>/dev/null | sort | head -80
echo '===witness all4 witness.json'
cat /opt/testharness/runs/hyp8-witness-zicclsm-all4/output/witness.json 2>/dev/null || echo missing
echo '===witness all4 log tail'
tail -120 /opt/testharness/runs/hyp8-witness-zicclsm-all4/output/run-hyp8.log 2>/dev/null || echo missing
echo '===processes'
ps -eo pid,ppid,etime,pcpu,pmem,args | grep Variane_testharness | grep -v grep || true
