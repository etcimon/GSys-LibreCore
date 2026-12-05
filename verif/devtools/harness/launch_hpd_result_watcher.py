import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
RUN='/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1'
W='/opt/testharness/runs/hpdautopf-result-watcher'
script=f'''#!/usr/bin/env bash
set -u
mkdir -p {W}
exec >{W}/watcher.log 2>&1
for i in $(seq 1 360); do
  if test -f {RUN}/output/rc; then
    echo RUN_RC_READY $(date -Is)
    python3 - <<'EOS' > {W}/result.txt 2>&1
import re, os, json
run='{RUN}'
out=run+'/output'
log=out+'/mc_l2_write_read.log'
rv=out+'/trace_rvfi_hart_00.dasm'
res={{}}
if os.path.exists(log):
 txt=open(log,errors='replace').read()
 m=re.search(r'after (\d+) cycles',txt); res['cycles']=int(m.group(1)) if m else None
 m=re.search(r'program exit code (\d+)',txt); res['program_exit']=int(m.group(1)) if m else None
 m=re.search(r'\*\*\* \[mc_cache\][^\n]+',txt); res['mc_cache']=m.group(0) if m else ''
 vals={{}}
 if os.path.exists(rv):
  for line in open(rv,errors='replace'):
   mm=re.search(r'mem 0x000000008000(1000|1010|1018|1020) 0x([0-9a-f]+)',line)
   if mm: vals[mm.group(1)]=int(mm.group(2),16)
 res['tohost_raw']=vals.get('1000')
 res['hitpct']=(vals.get('1000')-1)//2 if vals.get('1000') is not None and vals.get('1000')&1 else None
 res['loads']=vals.get('1010'); res['misses']=vals.get('1018'); res['stores']=vals.get('1020')
 print(json.dumps(res,sort_keys=True))
EOS
    cat {W}/result.txt
    exit 0
  fi
  echo WAIT $i $(date -Is)
  sleep 60
done
echo WATCHER_TIMEOUT
exit 2
'''
r=th.Remote(th.HOST); r.start_master()
try:
 lp=Path('.devin-tmp/hpd_result_watcher.sh'); lp.write_text(script)
 r.push(lp,f'{W}.sh')
 cmd=f"chmod +x {W}.sh; if pgrep -f 'bash {W}.sh' >/dev/null; then echo ALREADY_RUNNING; else setsid {W}.sh </dev/null >/dev/null 2>&1 & echo STARTED; fi"
 st=r.run(cmd,check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
