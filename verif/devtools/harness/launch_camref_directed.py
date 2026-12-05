import subprocess,os
TESTS='mc_printc_dep mc_zicclsm_nonwrap_probe mc_zicclsm_ooo_overlap mc_branchy mini_fetch_redirect_chain mc_inval_bp_stress mc_wrongpath_window mc_scan_epilogue_alias5 mc_scan_epilogue_alias8 mc_sfence_nonzero_probe mc_sfence_addr_shootdown'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','mc-camref-directed-t1','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=1200000','--env','HYP8_TEST_DEFINES=NHARTS=8',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/mc-camref-directed-t1',
 'verif/regress/remote/run_hyp8_mc_directed.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
