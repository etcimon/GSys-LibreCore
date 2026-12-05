PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output/witness.json'))['pid'])
PY
)
echo stop_r_pid=$PID
if [ -n "$PID" ] && [ -d "/proc/$PID" ]; then kill "$PID" 2>/dev/null || true; sleep 1; kill -9 "$PID" 2>/dev/null || true; fi
