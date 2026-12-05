import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote='''
import os
print('user',os.getuid())
print('scope',open('/proc/sys/kernel/yama/ptrace_scope').read().strip() if os.path.exists('/proc/sys/kernel/yama/ptrace_scope') else 'no yama')
for pid in ['3190330','3225388']:
 try: print(pid,'status',open('/proc/'+pid+'/status').read().split('\n')[0:8])
 except Exception as e: print(pid,e)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20);print(p.stdout)
r.close()
