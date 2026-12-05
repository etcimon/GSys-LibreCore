import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
RUN='/opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1'
W='/opt/testharness/runs/l1exact-result-watcher'
script=f'''#!/usr/bin/env bash
set -u
mkdir -p {W}
exec >{W}/watcher.log 2>&1
for i in $(seq 1 240); do
  if test -f {RUN}/output/rc; then
    echo RUN_RC_READY $(date -Is) rc=$(cat {RUN}/output/rc)
    python3 - <<'EOS' > {W}/result.txt 2>&1
import re,os,json
run='{RUN}'
out=run+'/output'
res={{}}
for fn in ['mc_l2_write_read.log','driver.log']:
 p=out+'/'+fn
 if os.path.exists(p):
  txt=open(p,errors='replace').read()
  if fn.startswith('mc_'):
   m=re.search(r'after (\d+) cycles',txt); res['cycles']=int(m.group(1)) if m else None
   m=re.search(r'program exit code (\d+)',txt); res['program_exit']=int(m.group(1)) if m else None
   m=re.search(r'\*\*\* \[mc_cache\][^\n]+',txt); res['mc_cache']=m.group(0) if m else ''
   if res['mc_cache']:
    pairs=dict((k,int(v)) for k,v in re.findall(r'(\w+):(\d+)',res['mc_cache']))
    res['l1_acc']=pairs.get('l1_acc'); res['l1_miss']=pairs.get('l1_miss')
    if res['l1_acc']:
     res['exact_hitpct']=round(100*(res['l1_acc']-res['l1_miss'])/res['l1_acc'],2)
  else:
   res['driver_tail']='\n'.join(txt.splitlines()[-12:])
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
 lp=Path('.devin-tmp/l1exact_result_watcher.sh'); lp.write_text(script)
 r.push(lp,f'{W}.sh')
 st=r.run(f"chmod +x {W}.sh; setsid {W}.sh </dev/null >/dev/null 2>&1 & echo START_PID=$!",check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
