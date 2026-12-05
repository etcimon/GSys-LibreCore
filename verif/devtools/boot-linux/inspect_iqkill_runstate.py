import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''python3 - <<'PY2'
import os,json,time
for tag in ['hyp8-bootwitness-iqkill-1cpu','hyp8-bootwitness-iqkill-long1','hyp8-bootwitness-iqkill-flowtrace']:
 print('TAG',tag)
 base=f'/opt/testharness/runs/{tag}'
 for sub in ['', 'output']:
  d=os.path.join(base,sub)
  print('DIR',sub or '.', sorted(os.listdir(d))[-20:] if os.path.isdir(d) else 'missing')
 for f in ['witness.json','output/witness.json','output/result.json','output/status.json','output/cmd.txt','output/stdout.txt','output/stderr.txt']:
  p=os.path.join(base,f)
  if os.path.exists(p):
   print('FILE',f,'size',os.path.getsize(p),'tail',repr(open(p,errors='replace').read()[-1000:]))
print('PSMODEL')
os.system("ps -eo pid,etimes,stat,cmd | grep -E 'g6lc|verilator|run-hyp8|hyp8' | grep -v grep | head -30")
PY2'''
p=r.run(cmd,check=False,capture=True,timeout=45)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
