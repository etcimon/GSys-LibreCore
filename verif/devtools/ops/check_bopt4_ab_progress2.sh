date -u +%FT%TZ
echo times
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename "$f"); cat "$f"; done 2>/dev/null
echo progress
python3 - <<'PY'
import re,pathlib
p=pathlib.Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output/bopt4.r1.log')
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
last=None
if p.exists():
 for ln in p.open(errors='replace'):
  m=pat.search(ln)
  if m:last=m.groups()
print(last)
PY
ps auxww | grep 'max-cycles=2000000' | grep -v grep | sed -n '1,3p'
echo luacheck
luac -p /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/source/verif/regress/remote/hyp8/policies/hyp8_scalar_perf.lua 2>&1 || true
