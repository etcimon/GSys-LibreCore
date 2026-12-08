# relaunch the linux usb/pcie witness boot on the corrected v5 hardware:
# same firmware as the v4 witness-boot (recovered from the running process
# cmdline), same launcher, fresh output dir. the v4 boot keeps running in
# parallel - on pre-fix hardware any pci config write wedges it, which is
# itself negative evidence of the defect class the v5 hardware fixes.
import json, os, shutil, subprocess, sys
from pathlib import Path

# recover the exact firmware elf from the running v4 witness-boot process
try:
    raw = open("/proc/1761276/cmdline", "rb").read().decode(errors="replace")
except Exception as e:
    print("WBOOT_FAIL cannot read v4 cmdline: %s" % e)
    sys.exit(1)
elf = None
for tok in raw.split("\x00"):
    if tok.endswith("fw_payload.elf") and os.path.exists(tok):
        elf = tok
        break
if not elf:
    print("WBOOT_FAIL elf not found in cmdline")
    sys.exit(1)
import hashlib
sha = hashlib.sha256(open(elf, "rb").read()).hexdigest()
print("WBOOT_FW " + elf + " sha256=" + sha[:16])

out = Path("/opt/testharness/runs/hyp8-usbpcie-witness-boot-v5/output")
out.mkdir(parents=True, exist_ok=True)
scripts = out.parent / "scripts"
scripts.mkdir(exist_ok=True)
LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
if not (scripts / "run_hyp8_witness.py").exists():
    shutil.copyfile(LAUNCHER, scripts / "run_hyp8_witness.py")
env = dict(os.environ)
env.update({
    "TH_OUT_DIR": str(out),
    "HYP8_INT_TAG": "hyp8-usbpcie-witness-build-v5",
    "HYP8_FW_SHA256": sha,
    "HYP8_TOHOST": "0",
    "HYP8_MAX_CYCLES": "800000000",
    "HYP8_PLUSARGS": "+core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats",
})
r = subprocess.run(["python3", str(scripts / "run_hyp8_witness.py")],
                   capture_output=True, text=True, env=env)
if r.returncode == 0 and (out / "witness.json").exists():
    wj = json.loads((out / "witness.json").read_text())
    print("WBOOT_LAUNCHED pid=%s" % wj.get("pid"))
else:
    print("WBOOT_LAUNCHFAIL " + (r.stderr or r.stdout)[-200:])
    sys.exit(1)
