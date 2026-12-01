import os,subprocess,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run("awk '{print $1}' /opt/testharness/runs/fw1cpu-openwrt-norand64sbi1msh/output/firmware.sha256 2>/dev/null",check=False,capture=True,timeout=15)
sha=p.stdout.strip().splitlines()[-1] if p.stdout.strip() else ''
r.close()
if len(sha)!=64:
    raise SystemExit(f'packaged openwrt-norand firmware not ready (sha={sha!r})')
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-camref-openwrt64sbi1msh','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2',
 '--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=200000000',
 '--env','HYP8_PLUSARGS=+time_out=200000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
print('launch sha',sha)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
