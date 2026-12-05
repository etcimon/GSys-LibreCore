import subprocess,os
TESTS='mc_time_rate'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','600','py','--tag','mc-camref-time-rate-t2','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=200000','--env','HYP8_TEST_DEFINES=NHARTS=1',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/mc-camref-time-rate-t2',
 'verif/regress/remote/run_hyp8_mc_directed.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
