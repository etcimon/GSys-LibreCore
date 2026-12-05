echo start
wc -l -c /opt/testharness/runs/hyp8-zicclsm-all-t4/output/mc_zicclsm_ooo_overlap.log
echo wc-done
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-zicclsm-all-t4/output/mc_zicclsm_ooo_overlap.log')
b=p.read_bytes()
print('read',len(b),'nul',b.count(b'\0'),'lines',b.count(b'\n'))
print(b[-2000:].decode('utf-8','replace'))
PY
echo py-done
