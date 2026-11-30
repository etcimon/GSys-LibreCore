import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''python3 - <<'PY2'
import os,time,json
print('now',int(time.time()))
for tag,pid in [('hyp8-bootwitness-iqkill-1cpu',3132714),('hyp8-bootwitness-iqkill-long1',3154847),('hyp8-bootwitness-iqkill-flowtrace',3133491)]:
 base=f'/opt/testharness/runs/{tag}/output'
 print('TAG',tag,'pid',pid,'proc_exists',os.path.exists(f'/proc/{pid}'))
 if os.path.exists(f'/proc/{pid}'):
  try: print(' proc_cmd',open(f'/proc/{pid}/cmdline','rb').read().replace(b'\0',b' ')[:250])
  except Exception as e: print(' proc_err',e)
 for f in ['summary.json','summary.txt','run_hyp8_witness.log']:
  p=os.path.join(base,f)
  if os.path.exists(p): print(f,'size',os.path.getsize(p),'mtime_age',int(time.time()-os.path.getmtime(p)),'tail',repr(open(p,errors='replace').read()[-1200:]))
 p=os.path.join(base,'run-hyp8.log')
 if os.path.exists(p): print('runlog size',os.path.getsize(p),'mtime_age',int(time.time()-os.path.getmtime(p)))
PY2'''
p=r.run(cmd,check=False,capture=True,timeout=45)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
