import concurrent.futures, os, re, shutil, subprocess, time
from pathlib import Path
REPO=Path('/opt/testharness/repo')
RUNROOT=Path.home()/'.cache'/'g6lc-formal-run'/'manual-parallel'
TASKS=[
('corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby',True),
('core/fetch_B/formal/g6lc_fetch_geo.sby',True),
('core/fetch_B/formal/g6lc_fetch_realign.sby',True),
('core/fetch_B/formal/g6lc_fetch_iq.sby',True),
('core/fetch_B/formal/g6lc_fetch_token.sby',False),
('core/fetch_B/formal/g6lc_fetch_restore.sby',False),
]
env=dict(os.environ)
env['PATH']='/opt/testharness/toolchains/formal/bin:'+env.get('PATH','')
RUNROOT.mkdir(parents=True,exist_ok=True)
def run(item):
 rel,multi=item
 p=REPO/rel
 base=p.stem
 work=RUNROOT/base
 shutil.rmtree(work,ignore_errors=True)
 for q in RUNROOT.glob(base+'_*'):
  if q.is_dir(): shutil.rmtree(q,ignore_errors=True)
 log=RUNROOT/(base+'.top.log')
 cmd=['/opt/testharness/toolchains/formal/bin/sby','-f','-j','4']
 cmd += ['--prefix',str(work)] if multi else ['-d',str(work)]
 cmd.append(p.name)
 t=time.time()
 try:
  with log.open('w') as fh:
   r=subprocess.run(cmd,cwd=p.parent,stdout=fh,stderr=subprocess.STDOUT,env=env,timeout=3600)
  rc=r.returncode
 except subprocess.TimeoutExpired:
  rc=124
 text=log.read_text(errors='replace') if log.exists() else ''
 # Multi-task .sby files print one DONE line per subtask. Require all subtasks
 # to be PASS: the top-level rc is authoritative, and the status is only PASS
 # when no ERROR/FAIL/UNKNOWN appears and at least one PASS does.
 dones=re.findall(r'DONE \(([A-Z]+)',text)
 if rc==0 and dones and all(x=='PASS' for x in dones): status='PASS'
 elif dones: status=dones[-1]
 else: status='UNKNOWN'
 return rel,rc,status,round(time.time()-t,2),str(log)
started=time.time()
print('START tasks=%d'%len(TASKS),flush=True)
with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
 futs={ex.submit(run,t):t for t in TASKS}
 for fut in concurrent.futures.as_completed(futs):
  rel,rc,st,dt,log=fut.result()
  print(f'RESULT {rel} rc={rc} status={st} seconds={dt} log={log}',flush=True)
print('SUITE_WALL',round(time.time()-started,2),flush=True)
