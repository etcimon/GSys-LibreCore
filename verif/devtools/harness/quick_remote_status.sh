echo '=== processes'
ps -eo pid,stat,pcpu,etime,args | grep -E 'Variane_testharness|run_hyp8_witness|bootwatch|auto-ingest|autostop' | grep -v grep | head -30
echo '=== witness summaries'
for t in hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800 hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtblshzmini64-500; do
  echo ---$t
  tail -5 /opt/testharness/runs/$t/output/witness.json 2>/dev/null || echo nojson
  ls -l /opt/testharness/runs/$t/output/sim.log /opt/testharness/runs/$t/output/uart.log 2>/dev/null || true
  tail -4 /opt/testharness/runs/$t/output/sim.log 2>/dev/null || true
done
