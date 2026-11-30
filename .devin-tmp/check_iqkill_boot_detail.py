import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import os,re
for tag in ["hyp8-bootwitness-iqkill-1cpu","hyp8-bootwitness-iqkill-flowtrace"]:
 p=f"/opt/testharness/runs/{tag}/output/run-hyp8.log"
 print("TAG",tag,"exists",os.path.exists(p),"size",os.path.getsize(p) if os.path.exists(p) else -1)
 if not os.path.exists(p): continue
 data=open(p,errors="replace").read()
 print("r68",data.count("g6lc_r68_iqleg_head_only"),"oops",data.count("Oops"),"panic",data.lower().count("panic"),"error",data.count("%Error"),"assert",data.count("Assertion failed"))
 for pat in ["Linux version","bootconsole","Memory:","percpu:","Freeing unused","Run /sbin/init","OpenWrt","login:","Kernel panic"]:
  print(pat, data.find(pat))
 ms=list(re.finditer(r"\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)",data))
 print("lastprog", ms[-1].groups() if ms else None, "nprog",len(ms))
 lines=data.splitlines()
 sal=[x for x in lines if any(k in x.lower() for k in ["oops","panic","%error","assertion failed","illegal instruction","segfault","linux version","memory:","percpu:","freeing unused","openwrt","login:"])]
 print("salient_tail")
 for x in sal[-20:]: print(x[:300])
'''
try:
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=60)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
