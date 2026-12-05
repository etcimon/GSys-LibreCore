import sys, json, subprocess, os, re, shlex
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

if len(sys.argv) < 3:
    raise SystemExit('usage: run_directed_model.py INT_TAG DIRECTED_TAG [TESTS]')

# Windows Git-for-Windows does not provide rsync here, while WSL does.
# Re-exec through WSL so Windows-launched watchers use the same working
# script and arguments but the POSIX rsync/ssh toolchain.
if os.name == 'nt' and os.environ.get('RUN_DIRECTED_MODEL_WSL') != '1':
    cwd = os.getcwd()
    m = re.match(r'^([A-Za-z]):', cwd)
    if m:
        wsl_cwd = '/mnt/' + m.group(1).lower() + '/' + cwd[2:].lstrip('/' + chr(92)).replace(chr(92), '/')
        args = ' '.join(shlex.quote(a) for a in sys.argv[1:])
        shell_cmd = (
            'cd ' + shlex.quote(wsl_cwd) +
            ' && RUN_DIRECTED_MODEL_WSL=1 python3 .devin-tmp/' + os.path.basename(sys.argv[0]) + ' ' + args
        )
        raise SystemExit(subprocess.run(['wsl', '-e', 'bash', '-lc', shell_cmd], cwd=cwd).returncode)

INT=sys.argv[1]
TAG=sys.argv[2]
TESTS=sys.argv[3] if len(sys.argv)>3 else 'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read mc_branchy'

r=th.Remote(th.HOST); r.start_master()
try:
    q=f"test -x /opt/testharness/runs/{INT}/output/model/Variane_testharness && sha256sum /opt/testharness/runs/{INT}/output/model/Variane_testharness | cut -d' ' -f1"
    p=r.run(q,check=False,capture=True,timeout=30)
    sha=(p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else ''
    if p.returncode or len(sha)!=64:
        raise SystemExit(f'model not ready rc={p.returncode} out={p.stdout} err={p.stderr[-300:]}')
    js=json.dumps({'status':'build_complete','note':f'directed model {INT}','build':{'rc':0,'modelSha256':sha,'warnings':{'%Error':0}},'compilerPgo':False})
    w=f"cat > /opt/testharness/runs/{INT}/output/results.json <<'EOF'\n{js}\nEOF\n"
    p2=r.run(w,check=False,capture=True,timeout=30)
    if p2.returncode: raise SystemExit('results.json write failed: '+p2.stderr)
    print('MODEL_READY',INT,sha)
finally:
    r.close()

cmd=['python' if os.name == 'nt' else 'python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',TAG,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env',f'HYP8_INT_TAG={INT}','--env',f'HYP8_MC_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=1200000','--env','HYP8_TEST_DEFINES=NHARTS=8',
 '--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=200000 +iqdump_from=150000 +iqdump_to=152000 +iqdump_every=200',
 '--data','verif/tests/custom/multicore','--data','verif/tests/custom/common',
 '--pull','--dest','/home/etcim/cva6-remote-runs/'+TAG,
 'verif/regress/remote/run_hyp8_mc_directed.py']
print('LAUNCHING_DIRECTED',TAG)
env=dict(__import__('os').environ)
env.pop('SSH_AUTH_SOCK', None); env.pop('SSH_AGENT_PID', None)
subprocess.run(cmd,cwd=os.getcwd(),check=False,env=env)
