import os,subprocess
runner='''import sys,hashlib
from pathlib import Path
sys.path.insert(0,"/opt/testharness/runs/fw-fasttime-verify/scripts")
import patch_fw_fasttime as p
src=Path("/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf")
dst=Path("/opt/testharness/runs/fw-fasttime-verify/output/fw_payload.elf")
dst.parent.mkdir(parents=True,exist_ok=True)
raise SystemExit(p.main(["patch_fw_fasttime.py",str(src),str(dst)]))
'''
Path=None
open('/mnt/e/cva6/th-py-runner-fasttime-verify.py','w').write(runner)
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','fw-fasttime-verify','--threads','1',
 'verif/regress/remote/hyp8/patch_fw_fasttime.py','th-py-runner-fasttime-verify.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
