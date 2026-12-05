import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def launch(tag,fwsha,maxcyc):
    plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
    cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1',
     '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={fwsha}',
     '--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}',
     '--env','HYP8_PLUSARGS='+plus,
     'verif/regress/remote/run_hyp8_witness.py']
    env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
    print('launch',tag,fwsha)
    subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)

r=th.Remote(th.HOST);r.start_master()
# Preserve final evidence for the superseded diagnostic witnesses, then stop them.
oldtags=['hyp8-bootwitness-camref-openwrtfastuartdbg600','hyp8-bootwitness-camref-openwrtfastuartsh12m300','hyp8-bootwitness-camref-openwrtleansh300']
for tag in oldtags:
    cmd=f'python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force {tag} 2>&1 | tail -4'
    p=r.run(cmd,capture=True,check=False,timeout=30)
    print('INGEST',tag,p.stdout[-500:])
stop_remote='''
import json,os,signal
for tag in ['hyp8-bootwitness-camref-openwrtfastuartdbg600','hyp8-bootwitness-camref-openwrtfastuartsh12m300','hyp8-bootwitness-camref-openwrtleansh300']:
 p=f'/opt/testharness/runs/{tag}/output/witness.json'
 try:
  w=json.load(open(p));pid=int(w.get('pid',0));print(tag,'pid',pid)
  if pid: os.kill(pid,signal.SIGTERM);print(tag,'stopped')
 except Exception as e: print(tag,'stop error',repr(e))
'''
enc=base64.b64encode(stop_remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout)
# Patch out the CONFIG_CMDLINE_EXTEND hvc/SBI/maxcpus fragment in all plain-text copies.
patch_remote=r'''
from pathlib import Path
import hashlib
needle=b'console=hvc0 earlycon=sbi maxcpus=2'
repl=b' '*len(needle)
pairs=[
 ('/opt/testharness/runs/fw1cpu-openwrt-fastuartdbg/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-fastuartdbgnohvc/output/fw_payload.elf'),
 ('/opt/testharness/runs/fw1cpu-openwrt-leansh/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-leanshnohvc/output/fw_payload.elf'),
]
for src,dst in pairs:
 b=bytearray(Path(src).read_bytes())
 n=b.count(needle)
 print(src,'needle_count',n)
 if n!=3: raise SystemExit('unexpected needle count '+str(n)+' for '+src)
 b=bytearray(b.replace(needle,repl))
 out=Path(dst);out.parent.mkdir(parents=True,exist_ok=True);out.write_bytes(b)
 sha=hashlib.sha256(b).hexdigest();(out.parent/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
 print(dst,sha)
'''
enc=base64.b64encode(patch_remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=30);print(p.stdout)
lines=p.stdout.splitlines()
shas={}
for line in lines:
    parts=line.split()
    if len(parts)==2 and parts[0].endswith('fw_payload.elf') and len(parts[1])==64:
        key='dbg' if 'fastuartdbgnohvc' in parts[0] else 'sh'
        shas[key]=parts[1]
r.close()
if set(shas)!= {'dbg','sh'}:
    raise SystemExit('missing patched firmware sha '+repr(shas))
launch('hyp8-bootwitness-camref-openwrtfastuartdbgnh600',shas['dbg'],600000000)
launch('hyp8-bootwitness-camref-openwrtleanshnh300',shas['sh'],300000000)
