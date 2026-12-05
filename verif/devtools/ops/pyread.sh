echo PYREAD_BEGIN
python3 - <<'PYEOF'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/run-hyp8.log')
print('size',p.stat().st_size)
b=p.read_bytes()[-3000:]
print('tailrepr',repr(b))
u=Path('/opt/testharness/runs/hyp8-netwitness-netbootw20quietstrict/output/uart.txt')
print('uartrepr',repr(u.read_bytes()))
PYEOF
echo PYREAD_END
