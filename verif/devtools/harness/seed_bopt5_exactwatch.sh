set -eu
OUT=/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output
cp /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt4-2500/output/watch_exactness.py "$OUT/watch_exactness.py"
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/watch_exactness.py')
s=p.read_text()
s=s.replace('storamicbopt4-2500','storamicbopt5-2500')
s=s.replace("if curmax>=20000000:","if curmax>=65000000:")
s=s.replace("exact-through-20m","exact-through-65m")
p.write_text(s)
p.chmod(0o755)
PY
if ! pgrep -f "$OUT/watch_exactness.py" >/dev/null 2>&1; then nohup python3 "$OUT/watch_exactness.py" > "$OUT/watch_exactness.out" 2>&1 < /dev/null & echo $! > "$OUT/watch_exactness.pid"; fi
echo exactwatch_pid=$(cat "$OUT/watch_exactness.pid")
