python3 - <<'PY'
from pathlib import Path
p=Path('/tmp/autostop-canonical.py');s=p.read_text()
tag='hyp8-bootwitness-camref-openwrtblshzmini64-500'
if tag not in s:
 s=s.replace("'hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8-800']",f"'hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8-800', '{tag}']")
 p.write_text(s)
print('has_mini',tag in p.read_text())
PY
for x in $(ps -eo pid,args|awk '/autostop-canonical.py/ && !/awk/ {print $1}'); do kill "$x" 2>/dev/null || true; done
sleep 1
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo autostop=$!
sleep 1
ps -eo pid,args|grep autostop-canonical|grep -v grep
