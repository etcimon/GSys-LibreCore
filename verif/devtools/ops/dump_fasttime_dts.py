import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="python3 - <<'EOF'\nfrom pathlib import Path\nb=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()\nPath('/tmp/fw-fasttime.dtb').write_bytes(b[0x1f000:0x1f000+0x843])\nEOF\nif command -v dtc >/dev/null; then dtc -I dtb -O dts /tmp/fw-fasttime.dtb 2>/dev/null; fi"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
