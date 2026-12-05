import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="python3 - <<'RP'\nfrom pathlib import Path\np=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf')\nb=p.read_bytes(); out=Path('/opt/testharness/runs/fw1cpu-fasttime/output/payload_kernel.bin')\nout.write_bytes(b[0x27000:0x27000+0x3ee3808])\nprint(out,out.stat().st_size)\nRP"
p=r.run(cmd,check=False,capture=True,timeout=30);print(p.stdout)
dest=Path('/home/etcim/cva6-remote-runs/payload-fasttime')
r.pull('/opt/testharness/runs/fw1cpu-fasttime/output/payload_kernel.bin',dest,optional=True)
print('pulled',dest)
r.close()
