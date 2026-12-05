import os,subprocess,sys
plus='+time_out=30200000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=100000 +stall_census +hang_dump=2000 +smt_stats +ld_trace +ld_lo=29822000 +ld_hi=29824050'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-squashfix3-ldtrace','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-squashfix3',
 '--env','HYP8_FW_SHA256=46f7fbe3e10e0f1a55c62ddb58fd114b8e207cb1d65a83a8f69c5bddf7e43efc',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=30200000',
 '--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
cp=subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
print('launch_rc',cp.returncode)
raise SystemExit(cp.returncode)
