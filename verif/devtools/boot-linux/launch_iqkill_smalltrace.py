import os,subprocess
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-iqkill-smalltrace','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-iqkill',
 '--env','HYP8_FW_SHA256=2b331e703e7977bab11aee3af2c12ba8c536e7e907a6803627ad0659d203f22e',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=52000000',
 '--env','HYP8_PLUSARGS=+time_out=52000000 +rvfi_notrace +core_notrace +disp_trace +smt_flow_trace +ld_state +trace_from=45500000 +trace_to=50000000 +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
