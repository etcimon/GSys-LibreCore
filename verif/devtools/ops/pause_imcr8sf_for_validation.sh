pid=$(python3 - <<'PY'
import json
try: print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800/output/witness.json'))['pid'])
except Exception: print(0)
PY
)
if [ "$pid" != 0 ] && ps -p "$pid" -o stat= | grep -q '^R'; then
  kill -STOP "$pid"
  echo paused=$pid
else
  echo not_running_or_already_paused pid=$pid stat=$(ps -p "$pid" -o stat= 2>/dev/null)
fi
ps -o pid,stat,etime,pcpu,args -p "$pid" 2>/dev/null | cut -c1-160
