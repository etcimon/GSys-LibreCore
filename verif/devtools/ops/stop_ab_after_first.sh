set -u
echo stopping-ab
kill 1374808 2>/dev/null || true
pkill -f 'hyp8-storamic-ab-bopt4/output/.*max-cycles=2000000' 2>/dev/null || true
sleep 1
ps auxww | grep 'max-cycles=2000000' | grep -v grep || echo ab-stopped
python3 - <<'PY'
import re,pathlib,json
out=pathlib.Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output')
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
def scan(name):
 d={}
 p=out/name
 if p.exists():
  for ln in p.open(errors='replace'):
   m=pat.search(ln)
   if m:d[int(m.group(1))]=(int(m.group(2)),m.group(3))
 return d
a=scan('bopt2.r1.log');b=scan('bopt4.r1.log')
keys=sorted(set(a)&set(b));mis=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
res={'overlap':len(keys),'mismatches':len(mis),'maxOverlap':max(keys) if keys else 0,'bopt2Wall':325.87,'bopt4Wall':344.81,'ratio':344.81/325.87}
(out/'first-arm-analysis.json').write_text(json.dumps(res,indent=2))
print(json.dumps(res))
PY
