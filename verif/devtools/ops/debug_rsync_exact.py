import sys,subprocess,shlex,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 dst='/opt/testharness/runs/hyp8-integ-poshead-lbypkill/data/closure-poshead/'
 r.run('mkdir -p '+dst)
 ssh_cmd='ssh '+' '.join(shlex.quote(o) for o in r.base_opts())
 cmd=[*th.RSYNC_BIN,'-az','--delete-delay','-e',ssh_cmd,'/mnt/e/cva6/.devin-tmp/closure-poshead/',f'{r.host}:{dst}']
 t=time.time(); p=subprocess.run(cmd,capture_output=True,text=True,timeout=180)
 print('rc',p.returncode,'secs',time.time()-t)
 print('stdout',p.stdout[-1000:])
 print('stderr',p.stderr[-5000:])
finally:r.close()
