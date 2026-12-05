import os,subprocess
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-iqkill-fasttrustsmall','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-iqkill',
 '--env','HYP8_FW_SHA256=6e30ac901ffcd85c978cd4acf59934ad991d7dde0c40e47286c63fe3125a8e07',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=160000000',
 '--env','HYP8_PLUSARGS=+time_out=160000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
