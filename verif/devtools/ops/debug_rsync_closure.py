import sys,subprocess,shlex,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 r.run('mkdir -p /tmp/rsync-closure-test')
 ssh_cmd='ssh '+' '.join(shlex.quote(o) for o in r.base_opts())
 cmd=[*th.RSYNC_BIN,'-az','--delete-delay','-e',ssh_cmd,'/mnt/e/cva6/.devin-tmp/closure-poshead/',f'{r.host}:/tmp/rsync-closure-test/']
 print('cmd',' '.join(shlex.quote(c) for c in cmd)[:1000])
 t=time.time(); p=subprocess.run(cmd,capture_output=True,text=True,timeout=120)
 print('rc',p.returncode,'secs',time.time()-t)
 print('stdout',p.stdout[-2000:])
 print('stderr',p.stderr[-4000:])
finally:r.close()
