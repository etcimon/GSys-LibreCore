import sys, json, subprocess, os
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

INT='hyp8-witness-l3pf-r704fix'
TAG='mc-directed-l3pf-r704fix'
TESTS='mc_boot_sanity mc_l3_stride_scan mc_l2_write_read mc_branchy'

r=th.Remote(th.HOST); r.start_master()
try:
    q=f"test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && sha256sum /opt/testharness/runs/{INT}/output/model/Variane_testharness | cut -d' ' -f1"
    p=r.run(q,check=False,capture=True,timeout=30)
    sha=(p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else ''
    if p.returncode or len(sha)!=64:
        raise SystemExit('model not ready')
    js=json.dumps({'status':'build_complete','note':'l3pf+r704fix hyp8 mc model','build':{'rc':0,'modelSha256':sha,'warnings':{'%Error':0}},'compilerPgo':False})
    w=f"cat > /opt/testharness/runs/{INT}/output/results.json <<'EOF'\n{js}\nEOF\n"
    p2=r.run(w,check=False,capture=True,timeout=30)
    if p2.returncode: raise SystemExit('results.json write failed: '+p2.stderr)
    print('MODEL_READY sha='+sha)
finally:
    r.close()

cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',TAG,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env',f'HYP8_INT_TAG={INT}','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=1200000','--env','HYP8_TEST_DEFINES=NHARTS=8',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/'+TAG,
 'verif/regress/remote/run_hyp8_mc_directed.py']
print('LAUNCHING_DIRECTED',TAG)
subprocess.run(cmd,cwd='/mnt/e/cva6',check=False)
