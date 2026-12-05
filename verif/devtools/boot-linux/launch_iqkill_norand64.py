import os,subprocess
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-iqkill-norand64','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-iqkill',
 '--env','HYP8_FW_SHA256=49f0cfab8d7c84df703bf085b7a932e1574f261d91467528c2db236ae0b8cc19',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=160000000',
 '--env','HYP8_PLUSARGS=+time_out=160000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
