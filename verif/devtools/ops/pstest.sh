echo PST_BEGIN
python3 - <<'PYEOF'
import json,subprocess
from pathlib import Path
for t in ['netbootw17diag','netbootw18full','netbootw20quietstrict']:
 d=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output'
 print('beforejson',t)
 w=json.loads((d/'witness.json').read_text())
 print('pid',w.get('pid'))
 ps=subprocess.run(['ps','-o','pid,etime,pcpu,pmem,stat','-p',str(w['pid'])],capture_output=True,text=True,timeout=3)
 print('psdone',repr(ps.stdout))
print('done')
PYEOF
echo PST_END
