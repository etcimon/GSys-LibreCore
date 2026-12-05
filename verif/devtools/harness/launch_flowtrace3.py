import os,subprocess,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
# Pre-check disk before starting another multi-GB trace.
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('df -h /opt/testharness | tail -1',check=False,capture=True,timeout=20)
 print(p.stdout.strip())
finally:r.close()
plus='+time_out=30200000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats +disp_trace +smt_flow_trace +ld_state +trace_from=29200000 +trace_to=29950000'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-squashfix3-flowtrace3','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-squashfix3',
 '--env','HYP8_FW_SHA256=46f7fbe3e10e0f1a55c62ddb58fd114b8e207cb1d65a83a8f69c5bddf7e43efc',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=30200000',
 '--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
cp=subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
print('launch_rc',cp.returncode)
raise SystemExit(cp.returncode)
