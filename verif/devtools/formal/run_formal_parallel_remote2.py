import concurrent.futures, os, re, shutil, subprocess, time
from pathlib import Path
REPO=Path('/opt/testharness/repo')
RUNROOT=Path.home()/'.cache'/'g6lc-formal-run'/'manual-parallel'
DONE=set()
try:
 import re as _re
 for _l in Path('/opt/testharness/runs/formal-parallel-remote.log').read_text().splitlines():
  _m=_re.match(r'RESULT (\S+) rc=0 status=PASS',_l)
  if _m: DONE.add(_m.group(1))
except Exception: pass
TASKS=[
('core/frontend/formal/g6lc_bp_ckpt.sby',True),
('corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby',True),
('core/ooo/formal/g6lc_ooo_freelist.sby',False),
('core/ooo/formal/g6lc_ooo_rob.sby',False),
('core/ooo/formal/g6lc_ooo_cancel.sby',False),
('core/ooo/formal/g6lc_ooo_rename.sby',False),
('core/ooo/formal/g6lc_ooo_age.sby',False),
('core/fetch_B/formal/g6lc_fetch_align.sby',False),
('core/fetch_B/formal/g6lc_fetch_order.sby',False),
('core/fetch_B/formal/g6lc_fetch_redirect.sby',False),
('core/fetch_B/formal/g6lc_fetch_smt.sby',True),
('core/fetch_B/formal/g6lc_fetch_geo.sby',True),
('core/fetch_B/formal/g6lc_fetch_realign.sby',True),
('core/fetch_B/formal/g6lc_fetch_iq.sby',True),
('core/fetch_B/formal/cva6_fifo_v3_order.sby',False),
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
 # also clear multi-task siblings produced by --prefix
 for q in RUNROOT.glob(base+'_*'):
  if q.is_dir(): shutil.rmtree(q,ignore_errors=True)
 log=RUNROOT/(base+'.top.log')
 cmd=['/opt/testharness/toolchains/formal/bin/sby','-f','-j','4']
 if multi: cmd += ['--prefix',str(work)]
 else: cmd += ['-d',str(work)]
 cmd.append(p.name)
 t=time.time()
 with log.open('w') as fh:
  r=subprocess.run(cmd,cwd=p.parent,stdout=fh,stderr=subprocess.STDOUT,env=env,timeout=3600)
 text=log.read_text(errors='replace')
 ms=re.findall(r'DONE \(([A-Z]+)',text)
 status=ms[-1] if ms else 'UNKNOWN'
 return rel,r.returncode,status,round(time.time()-t,2),str(log)
started=time.time()
TASKS=[t for t in TASKS if t[0] not in DONE]
print('SKIP_DONE',len(DONE),flush=True)
with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
 futs={ex.submit(run,t):t for t in TASKS}
 for fut in concurrent.futures.as_completed(futs):
  rel,rc,st,dt,log=fut.result()
  print(f'RESULT {rel} rc={rc} status={st} seconds={dt} log={log}',flush=True)
print('SUITE_WALL',round(time.time()-started,2),flush=True)
