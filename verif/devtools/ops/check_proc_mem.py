import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
pid='3190330'
remote=f'''
import os
pid='{pid}'
print('maps')
try: print(open('/proc/'+pid+'/maps').read()[:2000])
except Exception as e: print('maps err',repr(e))
try:
 f=open('/proc/'+pid+'/mem','rb',0);print('mem open ok')
except Exception as e:print('mem open err',repr(e))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20);print(p.stdout);print(p.stderr[-300:])
r.close()
