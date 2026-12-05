python3 - <<'PY'
from pathlib import Path
for n in ['g6lc-hyp8-initblj12xrdl7.dts','g6lc-hyp8-initblj12xrdl7z0.dts']:
 s=Path('/opt/testharness/smt2pkg/lean/'+n).read_text()
 line=next((x.strip() for x in s.splitlines() if 'bootargs' in x),'')
 print(n,'len',len(line),'tail',repr(line[-180:]))
PY
