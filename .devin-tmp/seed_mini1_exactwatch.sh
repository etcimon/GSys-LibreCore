WD=/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output
cat > "$WD/exact_watch.py" <<'PY'
#!/usr/bin/env python3
import re,time,os,signal,json
from pathlib import Path
old=Path('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log')
new=Path('/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log')
out=open('/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log','a',buffering=1)
pat=re.compile(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-fA-F]+)')
def load(p):
 d={}
 try:
  for ln in p.open(errors='replace'):
   m=pat.search(ln)
   if m:d[int(m.group(1))]=(int(m.group(2)),m.group(3).lower())
 except FileNotFoundError: pass
 return d
def text(p):
 try:return p.read_text(errors='replace')
 except FileNotFoundError:return ''
reported=0
while True:
 a,b=load(old),load(new)
 keys=sorted(set(a)&set(b))
 mism=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
 mx=max(keys) if keys else 0
 cur=max(b) if b else 0
 if mx//5000000>reported or mism:
  print(time.strftime('%F %T'),'overlap',len(keys),'max',mx,'mismatch',len(mism),mism[:3],file=out)
  reported=mx//5000000
 tx=text(new)
 if 'Active region did not converge' in tx or '%Error' in tx:
  print(time.strftime('%F %T'),'FAIL convergence/error',mx,file=out);break
 if cur>=140000000:
  print(time.strftime('%F %T'),'PASS beyond-old-abort current',cur,'overlap',mx,'mismatch',len(mism),file=out);break
 time.sleep(30)
PY
chmod +x "$WD/exact_watch.py"
if ! pgrep -f "$WD/exact_watch.py" >/dev/null; then nohup python3 "$WD/exact_watch.py" >/dev/null 2>&1 </dev/null & echo $! > "$WD/exact-watch.pid"; fi
echo exactwatch=$(cat "$WD/exact-watch.pid")
