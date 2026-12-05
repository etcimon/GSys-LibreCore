import sys,shlex,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 ssh_cmd='ssh '+' '.join(shlex.quote(o) for o in r.base_opts())
 cmd=[*th.RSYNC_BIN,'-az','-e',ssh_cmd,f'{r.host}:/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/origin_window.raw','.devin-tmp/flow3_origin_window.raw']
 p=subprocess.run(cmd,capture_output=True,text=True)
 print('rc',p.returncode,p.stderr[-300:])
finally:r.close()
