import subprocess,os
cmd=['python3','verif/regress/remote/testharness_proxy.py','py','--tag','hyp8-lsq-cam-xwref-leaf','--data','.devin-tmp/closure-poshead','.devin-tmp/run_lsq_cam_xwref_remote.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
