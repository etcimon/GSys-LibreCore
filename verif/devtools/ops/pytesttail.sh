echo PT_BEGIN
python3 - <<'PYEOF'
from pathlib import Path
for t in ['netbootw17diag','netbootw18full','netbootw20quietstrict']:
 p=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output/run-hyp8.log'
 with open(p,'rb') as f:
  f.seek(0,2); sz=f.tell(); f.seek(max(0,sz-2000)); b=f.read()
 print(t,sz,repr(b[-300:]))
print('done')
PYEOF
echo PT_END
