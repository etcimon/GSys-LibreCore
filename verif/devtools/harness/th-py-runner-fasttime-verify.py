import sys
from pathlib import Path
sys.path.insert(0,"/opt/testharness/runs/fw-fasttime-verify/scripts")
import patch_fw_fasttime as p
src=Path("/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf")
dst=Path("/opt/testharness/runs/fw-fasttime-verify/output/fw_payload.elf")
dst.parent.mkdir(parents=True,exist_ok=True)
raise SystemExit(p.main(["patch_fw_fasttime.py",str(src),str(dst)]))
