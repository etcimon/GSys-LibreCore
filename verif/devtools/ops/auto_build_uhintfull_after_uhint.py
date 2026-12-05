import sys,time,subprocess,os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
BIN='/opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4uhint/output/model/Variane_testharness'
print('AUTO_UHINTFULL_WAIT',flush=True)
for _ in range(720):
    try:
        os.environ.pop('SSH_AUTH_SOCK',None);os.environ.pop('SSH_AGENT_PID',None)
        r=th.Remote(th.HOST);r.start_master()
        p=r.run('test -x '+BIN+' && echo READY || echo WAIT',check=False,capture=True,timeout=20)
        r.close()
        state=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else 'WAIT'
    except BaseException as e:
        state='SSH_WAIT';print('AUTO_UHINTFULL_SSH_ERR',e,flush=True)
    print('AUTO_UHINTFULL_STATE',state,flush=True)
    if state=='READY':
        env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
        cp=subprocess.run(['python3','.devin-tmp/prepare_launch_witness_l2pfm4uhintfull.py'],cwd='/mnt/e/cva6',env=env)
        print('AUTO_UHINTFULL_BUILD_LAUNCH_RC',cp.returncode,flush=True)
        raise SystemExit(cp.returncode)
    time.sleep(30)
print('AUTO_UHINTFULL_TIMEOUT',flush=True)
raise SystemExit(2)
