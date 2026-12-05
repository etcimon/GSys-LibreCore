import sys,time,os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
INT='hyp8-witness-hitmax-l2pfevict-l3d8q0'
for _ in range(240):
 os.environ.pop('SSH_AUTH_SOCK',None);os.environ.pop('SSH_AGENT_PID',None)
 try:
  r=th.Remote(th.HOST);r.start_master()
  try:
   p=r.run(f'test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && echo READY || echo WAIT',check=False,capture=True,timeout=15)
   state=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
   if state=='READY':
    q=r.run("pkill -CONT -f '[h]yp8-witness-l3d8q0xpgqr-fsarb' || true; pkill -CONT -f '[h]yp8-witness-l3pf4xpgqr-l2pfevict' || true; pkill -CONT -f '[h]yp8-witness-l3pf4xpgqr-l2es' || true; pkill -CONT -f '[h]yp8-witness-hitmaxm8-l2pfevict-l3d8q0' || true; echo RESUMED",check=False,capture=True,timeout=15)
    print(q.stdout.strip(),flush=True);break
   print('WAIT',flush=True)
  finally:r.close()
 except Exception as e: print('SSH_WAIT',e,flush=True)
 time.sleep(30)
