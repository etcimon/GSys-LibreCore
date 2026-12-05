import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import os,re,time
print('DF')
os.system("df -h /opt/testharness | tail -1")
print('PROCS')
os.system("ps -eo pid,etimes,stat,cmd | grep -E 'hyp8-bootwitness-iqkill' | grep -v grep | head -20")
for tag in ['hyp8-bootwitness-iqkill-1cpu','hyp8-bootwitness-iqkill-long1','hyp8-bootwitness-iqkill-flowtrace']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 u=f'/opt/testharness/runs/{tag}/output/uart.txt'
 print('TAG',tag,'exists',os.path.exists(p),'size',os.path.getsize(p) if os.path.exists(p) else -1,'mtime',int(os.path.getmtime(p)) if os.path.exists(p) else -1)
 if not os.path.exists(p): continue
 # Normal logs are small. For the multi-GB flowtrace log, use tail-only liveness
 # checks; the decisive r68 absence is established by the untraced witnesses.
 sz=os.path.getsize(p)
 if sz < 200000000:
  data=open(p,errors='replace').read()
 else:
  with open(p,'rb') as f:
   f.seek(max(0,sz-1000000)); data=f.read().decode(errors='replace')
 print('tailscan', 'r68',data.count('g6lc_r68_iqleg_head_only'),'oops',data.count('Oops'),'panic',data.lower().count('panic'),'error',data.count('%Error'),'assert',data.count('Assertion failed'))
 ms=list(re.finditer(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',data))
 print('lastprog',ms[-1].groups() if ms else None,'nprog_tail',len(ms))
 lines=data.splitlines()
 sal=[x for x in lines if any(k in x.lower() for k in ['oops','panic','%error','assertion failed','illegal instruction','segfault','linux version','memory:','percpu:','freeing unused','openwrt','login:'])]
 print('salient_tail')
 for x in sal[-12:]: print(x[:260])
 if os.path.exists(u):
  ud=open(u,errors='replace').read()
  print('uart_len',len(ud),'mem',ud.find('Memory:'),'free',ud.find('Freeing unused'),'init',ud.find('Run /sbin/init'),'openwrt',ud.find('OpenWrt'),'login',ud.find('login:'),'oops',ud.find('Oops'),'panic',ud.find('Kernel panic'))
  print('uart_tail',repr(ud[-500:]))
 else:
  print('uart_missing')
'''
try:
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=90)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally:r.close()
