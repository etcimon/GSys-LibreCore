import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="ps -eo pid,args | grep 'hyp8-integ-poshead-sfencefix/output/model/Variane_testharness' | grep fw_payload | grep -v grep"
 p=r.run(cmd,check=False,capture=True,timeout=20)
 lines=p.stdout.splitlines(); print(lines)
 kills=[]
 for line in lines:
  parts=line.strip().split(None,1)
  if len(parts)<2: continue
  pid,args=parts
  if 'max-cycles=56500000' in args: continue
  if 'max-cycles=200000000' in args or 'max-cycles=1000000000' in args:
   kills.append(pid)
 if kills:
  q=r.run('kill '+' '.join(kills)+' 2>/dev/null || true; echo killed '+' '.join(kills),check=False,capture=True,timeout=20)
  print(q.stdout)
finally:r.close()
