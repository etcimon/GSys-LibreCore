PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/witness.json'))['pid'])
PY
)
echo pid=$PID
if [ -n "$PID" ] && [ -d /proc/$PID ]; then taskset -pc 2,5 "$PID"; fi
echo core5users
ps -o pid,psr,args -e | awk '$2==5 || $2==11' | head -15
