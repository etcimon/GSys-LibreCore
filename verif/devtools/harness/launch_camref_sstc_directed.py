import subprocess,os
TESTS='mc_sstc_timer mc_sstc_poll mc_sstc_repeat mc_sstc_stress mc_sstc_sv39 mc_sstc_nonnest mc_sstc_linuxorder mc_sstc_reset_hit mc_sstc_rw mc_sstc_state mc_stip_direct mc_mtimer_wake mc_time_rate'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','mc-camref-sstc-t1','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=200000','--env','HYP8_TEST_DEFINES=NHARTS=8',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/mc-camref-sstc-t1',
 'verif/regress/remote/run_hyp8_mc_directed.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
