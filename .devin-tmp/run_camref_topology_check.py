import subprocess,os
TESTS='mc_wrongpath_window mc_inval_bp_stress'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','300','py','--tag','mc-camref-topology-t2','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_TEST_DEFINES=NHARTS=8',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/mc-camref-topology-t2',
 'verif/regress/remote/run_hyp8_mc_directed.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
