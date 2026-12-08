# relaunch both baremetal witnesses on the v5 model with the plic-validation
# firmwares. same launcher contract as the autolaunch round.
import json, os, shutil, subprocess, sys
from pathlib import Path

def fwsha(tag):
    return Path(f"/opt/testharness/runs/fw1cpu-{tag}/output/firmware.sha256").read_text().split()[0]

LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
count = 0
for tag, fwtag in (("usbbm-v5b", "usbbm"), ("pciebm-v5b", "pciebm")):
    out = Path(f"/opt/testharness/runs/hyp8-netwitness-{tag}/output")
    out.mkdir(parents=True, exist_ok=True)
    scripts = out.parent / "scripts"
    scripts.mkdir(exist_ok=True)
    if not (scripts / "run_hyp8_witness.py").exists():
        shutil.copyfile(LAUNCHER, scripts / "run_hyp8_witness.py")
    env = dict(os.environ)
    env.update({
        "TH_OUT_DIR": str(out),
        "HYP8_INT_TAG": "hyp8-usbpcie-witness-build-v5",
        "HYP8_FW_SHA256": fwsha(fwtag),
        "HYP8_TOHOST": "0",
        "HYP8_MAX_CYCLES": "800000000",
        "HYP8_PLUSARGS": "+core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats",
    })
    r = subprocess.run(["python3", str(scripts / "run_hyp8_witness.py")],
                       capture_output=True, text=True, env=env)
    if r.returncode == 0 and (out / "witness.json").exists():
        wj = json.loads((out / "witness.json").read_text())
        count += 1
        print(f"LAUNCHED_{tag.upper()} pid={wj.get('pid')}")
    else:
        print(f"LAUNCHFAIL_{tag}: {(r.stderr or r.stdout)[-200:]}")
print("RELAUNCH_DONE count=%d" % count)
sys.exit(0 if count == 2 else 1)
