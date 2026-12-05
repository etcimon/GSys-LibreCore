tag=hyp8-bootwitness-camref-openwrtblshzmini64-500
out=/opt/testharness/runs/$tag/output
echo process;pid=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/witness.json'))['pid'])
PY
);ps -o pid,stat,%cpu,etime,args -p $pid 2>/dev/null || echo process_gone
echo logtail;tail -80 $out/run-hyp8.log 2>/dev/null | sed -n '1,120p'
echo results;cat $out/results.json 2>/dev/null || true
echo autostop;tail -20 /opt/testharness/runs/autostop-canonical.log 2>/dev/null
