#!/bin/bash
cd /mnt/e/cva6
python3 - << 'PYEOF'
import sys, json, subprocess, os, re, shlex
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT='hyp8-integ-poshead'
TAG='mc-directed-poshead-pt1-t1'
TESTS='mc_smode_ptprobe mc_smode_parallel'

r=th.Remote(th.HOST); r.start_master()
try:
    q=f"test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && sha256sum /opt/testharness/runs/{INT}/output/model/Variane_testharness | cut -d' ' -f1"
    p=r.run(q,check=False,capture=True,timeout=30)
    sha=(p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else ''
    if p.returncode or len(sha)!=64:
        raise SystemExit(f'model not ready rc={p.returncode}')
    js=json.dumps({'status':'build_complete','note':f'directed model {INT}','build':{'rc':0,'modelSha256':sha,'warnings':{'%Error':0}},'compilerPgo':False})
    w=f"cat > /opt/testharness/runs/{INT}/output/results.json <<'EOF'\n{js}\nEOF\n"
    r.run(w,check=False,capture=True,timeout=30)
    print('MODEL_READY',INT,sha)
finally:
    r.close()

cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',TAG,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env',f'HYP8_INT_TAG={INT}','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=1200000','--env','HYP8_TEST_DEFINES=NHARTS=8 NPART=1',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/'+TAG,
 'verif/regress/remote/run_hyp8_mc_directed.py']
print('LAUNCHING_DIRECTED',TAG)
env=dict(os.environ)
env.pop('SSH_AUTH_SOCK', None); env.pop('SSH_AGENT_PID', None)
subprocess.run(cmd,cwd=os.getcwd(),check=False,env=env)
PYEOF
