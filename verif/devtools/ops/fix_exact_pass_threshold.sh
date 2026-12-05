set -eu
python3 - <<'PY'
from pathlib import Path
tags=['hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200']
for tag in tags:
 p=Path('/opt/testharness/runs')/tag/'output/exact_watch.py'
 s=p.read_text()
 if 'cur=max(b) if b else 0' not in s:
  s=s.replace('mx=max(keys) if keys else 0','mx=max(keys) if keys else 0\n cur=max(b) if b else 0')
 s=s.replace('if mx>=140000000:','if cur>=140000000:')
 s=s.replace("'PASS beyond-old-abort max',mx,'mismatch'","'PASS beyond-old-abort current',cur,'overlap',mx,'mismatch'")
 p.write_text(s)
 print(tag,'patched',p)
PY
for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200; do
 WD=/opt/testharness/runs/$t/output
 echo ===$t
 grep -n -E 'cur=max|if cur|PASS beyond' "$WD/exact_watch.py"
 pid=$(pgrep -f "$WD/exact_watch.py" | head -1 || true)
 if [ -n "$pid" ]; then kill "$pid"; echo stopped-old-watch=$pid; sleep 1; fi
 nohup python3 "$WD/exact_watch.py" >/dev/null 2>&1 </dev/null & echo $! > "$WD/exact-watch.pid"
 echo new-watch=$(cat "$WD/exact-watch.pid")
 echo watcher-restart-passfix $(date -u '+%F %T') >> "$WD/exact-watch.log"
done
pgrep -af 'exact_watch.py'
