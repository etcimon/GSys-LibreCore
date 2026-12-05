python3 - <<'PY'
from pathlib import Path
import os,time
for tag in ['hyp8-zicclsm-all-t4','hyp8-witness-zicclsm-all4','hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3']:
    out=Path('/opt/testharness/runs')/tag/'output'
    print('===',tag,'exists',out.exists())
    if not out.exists(): continue
    for name in ['results.json','mc-directed-results.json','smokes-results.json','witness.json','hyp8_zicclsm.log','mc_store_load_new_line.log','mc_zicclsm_ooo_overlap.log','build_driver.log','run-hyp8.log','uart.txt','auto_ingest.txt','watcher.log']:
        p=out/name
        if p.exists():
            st=p.stat()
            print(name, 'bytes',st.st_size,'mtime',time.strftime('%Y-%m-%d %H:%M:%S',time.gmtime(st.st_mtime)))
print('===processes===')
os.system("ps -eo pid,ppid,etime,pcpu,pmem,args | grep Variane_testharness | grep -v grep || true")
PY
