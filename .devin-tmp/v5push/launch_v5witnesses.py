# turnkey v5 witness launch: once the v5 model build completes, records the
# model identity in results.json and launches both baremetal witnesses
# (usb xhci + pcie rc) on it through the established launcher.
import hashlib, json, os, subprocess, sys, time
from pathlib import Path

V5 = Path("/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output")
model = V5 / "model" / "Variane_testharness"
if not model.is_file():
    print("LAUNCHWAIT model not built yet")
    sys.exit(2)

msha = hashlib.sha256(model.read_bytes()).hexdigest()
(V5 / "results.json").write_text(json.dumps({"build": {"modelSha256": msha, "nativeTuning": "pgo"}}))
print("MODEL_SHA " + msha[:16])

def fwsha(tag):
    p = Path(f"/opt/testharness/runs/fw1cpu-{tag}/output/firmware.sha256")
    return p.read_text().split()[0]

LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
launched = []
for tag, fwtag in (("usbbm-v5", "usbbm"), ("pciebm-v5", "pciebm")):
    out = Path(f"/opt/testharness/runs/hyp8-netwitness-{tag}/output")
    out.mkdir(parents=True, exist_ok=True)
    scripts = out.parent / "scripts"
    scripts.mkdir(exist_ok=True)
    if not (scripts / "run_hyp8_witness.py").exists():
        import shutil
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
    if r.returncode == 0:
        wj = json.loads((out / "witness.json").read_text())
        launched.append((tag, wj.get("pid")))
        print(f"LAUNCHED_{tag.upper()} pid={wj.get('pid')}")
    else:
        print(f"LAUNCHFAIL_{tag}: {(r.stderr or r.stdout)[-200:]}")
print("LAUNCH_DONE count=%d" % len(launched))
