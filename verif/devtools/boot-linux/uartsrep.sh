echo UR_BEGIN
python3 - <<'PYEOF'
from pathlib import Path
for t in ['netbootw17diag','netbootw18full','netbootw20quietstrict']:
 p=Path('/opt/testharness/runs')/('hyp8-netwitness-'+t)/'output/uart.txt'
 b=p.read_bytes()
 print('==',t,len(b),'==')
 print(repr(b))
print('done')
PYEOF
echo UR_END
