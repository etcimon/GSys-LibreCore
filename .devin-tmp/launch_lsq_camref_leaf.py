import subprocess,os
cmd=['python3','verif/regress/remote/testharness_proxy.py','py','--tag','hyp8-lsq-camref-leaf','--data','.devin-tmp/closure-poshead','.devin-tmp/run_lsq_ras_5bug_remote.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
