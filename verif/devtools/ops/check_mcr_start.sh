tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr-800
pid=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr-800/output/witness.json'))['pid'])
PY
)
echo pid=$pid
ps -o pid,stat,%cpu,psr,nlwp,etime,args -p $pid | cut -c1-180
taskset -pc $pid|tail -1
grep '\[cycprog\]' /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null|tail -1
tail -20 /opt/testharness/runs/$tag/output/uart.txt 2>/dev/null|sed -e 's/\r//g'
