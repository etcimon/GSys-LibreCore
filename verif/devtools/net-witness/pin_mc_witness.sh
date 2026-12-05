tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800
cat /opt/testharness/runs/$tag/output/witness.json 2>/dev/null | grep '"pid"'
pid=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800/output/witness.json'))['pid'])
PY
)
echo pid=$pid
taskset -pc 3,4 $pid
sleep 2
ps -o pid,stat,%cpu,psr,etime,args -p $pid | cut -c1-180
grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|tail -1
