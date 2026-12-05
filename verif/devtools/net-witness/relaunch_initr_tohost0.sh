set -u
TAG=hyp8-bootwitness-camref-openwrtinitblj12r-800
OUT=/opt/testharness/runs/$TAG/output
PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output/witness.json'))['pid'])
PY
)
echo oldpid=$PID
if [ -n "$PID" ] && [ -d "/proc/$PID" ]; then
  kill "$PID" 2>/dev/null || true
  sleep 1
  kill -9 "$PID" 2>/dev/null || true
fi
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
if [ -d "$OUT" ]; then mv "$OUT" "/opt/testharness/runs/$TAG/output.pre-tohost0-$STAMP"; fi
mkdir -p "$OUT"
echo preserved=$STAMP
