import os, sys, time, subprocess
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG='hyp8-integ-poshead-squashfix4'
DTAG='mc-squashfix4-directed-t1'
BTAG='hyp8-bootwitness-squashfix4-1cpu'
TESTS='mc_printc_dep mc_zicclsm_nonwrap_probe mc_zicclsm_ooo_overlap mc_branchy mini_fetch_redirect_chain mc_inval_bp_stress mc_wrongpath_window mc_scan_epilogue_alias5 mc_scan_epilogue_alias8'

def clean_env():
    env=dict(os.environ)
    env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
    return env

print('AUTO_SQUASHFIX3_WAIT_BUILD', flush=True)
r=th.Remote(th.HOST); r.start_master()
deadline=time.time()+3*3600
try:
    while time.time()<deadline:
        p=r.run(f'test -x /opt/testharness/runs/{TAG}/output/model/Variane_testharness && echo READY || echo WAIT; cat /opt/testharness/runs/{TAG}/output/results.json 2>/dev/null | head -5',check=False,capture=True,timeout=25)
        out=p.stdout or ''
        state='READY' if 'READY' in out else 'WAIT'
        print('AUTO_SQUASHFIX3_BUILD_STATE',state,flush=True)
        if state=='READY': break
        time.sleep(45)
    else:
        print('AUTO_SQUASHFIX3_BUILD_TIMEOUT',flush=True); raise SystemExit(2)
finally:
    try:r.close()
    except Exception:pass

env=clean_env()
bootcmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',BTAG,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env',f'HYP8_INT_TAG={TAG}',
 '--env','HYP8_FW_SHA256=46f7fbe3e10e0f1a55c62ddb58fd114b8e207cb1d65a83a8f69c5bddf7e43efc',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=200000000',
 '--env','HYP8_PLUSARGS=+time_out=200000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
print('AUTO_SQUASHFIX3_LAUNCH_BOOT',flush=True)
cp=subprocess.run(bootcmd,cwd='/mnt/e/cva6',env=env,check=False)
print('AUTO_SQUASHFIX3_BOOT_LAUNCH_RC',cp.returncode,flush=True)

dircmd=['python3','.devin-tmp/run_directed_model.py',TAG,DTAG,TESTS]
print('AUTO_SQUASHFIX3_LAUNCH_DIRECTED',flush=True)
cp=subprocess.run(dircmd,cwd='/mnt/e/cva6',env=env,check=False)
print('AUTO_SQUASHFIX3_DIRECTED_RC',cp.returncode,flush=True)
if cp.returncode==0:
    ing=['python3','.devin-tmp/ingest_mc_tag.py','--force',DTAG]
    cp2=subprocess.run(ing,cwd='/mnt/e/cva6',env=env,check=False)
    print('AUTO_SQUASHFIX3_INGEST_RC',cp2.returncode,flush=True)
raise SystemExit(cp.returncode)
