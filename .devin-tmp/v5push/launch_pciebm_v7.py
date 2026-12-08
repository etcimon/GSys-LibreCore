
import json, os, shutil, subprocess
from pathlib import Path
LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
fwsha = Path("/opt/testharness/runs/fw1cpu-pciebm/output/firmware.sha256").read_text().split()[0]
out = Path("/opt/testharness/runs/hyp8-netwitness-pciebm-v7/output")
out.mkdir(parents=True, exist_ok=True)
scripts = out.parent / "scripts"
scripts.mkdir(exist_ok=True)
if not (scripts / "run_hyp8_witness.py").exists():
    shutil.copyfile(LAUNCHER, scripts / "run_hyp8_witness.py")
env = dict(os.environ)
env.update({
    "TH_OUT_DIR": str(out),
    "HYP8_INT_TAG": "hyp8-usbpcie-witness-build-v7",
    "HYP8_FW_SHA256": fwsha,
    "HYP8_TOHOST": "0",
    "HYP8_MAX_CYCLES": "800000000",
    "HYP8_PLUSARGS": "+core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats",
})
r = subprocess.run(["python3", str(scripts / "run_hyp8_witness.py")], capture_output=True, text=True, env=env)
print("PCIEBM_V7_LAUNCH rc=" + str(r.returncode) + " " + (r.stdout or r.stderr)[-120:].replace(chr(10), " "), flush=True)
