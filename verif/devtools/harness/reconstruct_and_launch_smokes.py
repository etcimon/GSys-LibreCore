import sys,json,hashlib,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-integ-poshead-squashfix3'
STAG='smokes-squashfix3-t1'
TESTS='hyp8_ghost_commit hyp8_spec_bus_clean hyp8_ctx_switch_clean hyp8_spec_walk_clean hyp8_sv39_load hyp8_branch_cancel hyp8_csr_flush_skip hyp8_trap_entry_clean'
r=th.Remote(th.HOST); r.start_master()
try:
    py=r'''
import json,hashlib,pathlib
base=pathlib.Path('/opt/testharness/runs/hyp8-integ-poshead-squashfix3/output')
rp=base/'results.json'
d=json.loads(rp.read_text())
inputs={}
for elf in sorted((base/'inputs').glob('*.elf')):
    name=elf.stem
    inputs[name]={'rc':0,'tohost':'0x80001000','tohostPlusarg':'+tohost_addr=0x80001000','elfSha256':hashlib.sha256(elf.read_bytes()).hexdigest()}
d['inputs']=inputs
d['note']='directed model with inputs reconstructed for smoke validation'
rp.write_text(json.dumps(d,indent=2))
print('reconstructed',len(inputs),'inputs')
'''
    p=r.run('python3 - <<\'PY2\'\n'+py+'\nPY2',check=False,capture=True,timeout=25)
    print(p.stdout)
    if p.returncode: print('RECONSTRUCT_FAIL',p.stderr[-500:]); raise SystemExit(1)
finally:r.close()

env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',STAG,'--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env',f'HYP8_INT_TAG={TAG}','--env',f'HYP8_TESTS={TESTS}',
 '--env','HYP8_MAX_CYCLES=500000','--env','HYP8_PLUSARGS=+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000',
 '--pull','--dest','/home/etcim/cva6-remote-runs/'+STAG,
 'verif/regress/remote/run_hyp8_smokes.py']
print('LAUNCH_SMOKES',STAG,flush=True)
cp=subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
print('SMOKES_RC',cp.returncode,flush=True)
raise SystemExit(cp.returncode)
