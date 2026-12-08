# blocking autolaunch: waits for the v5 model build to finish, then runs the
# witness launcher. designed to be invoked through the proxy py runner with
# the launch script as a data payload. bounded to ~45 minutes of waiting.
import hashlib, json, os, shutil, subprocess, sys, time
from pathlib import Path

V5 = Path("/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output")
model = V5 / "model" / "Variane_testharness"
log = V5 / "build-harness.log"

deadline = time.time() + 2700
while time.time() < deadline:
    done = False
    try:
        done = "MODEL_BUILD_DONE" in log.read_text(errors="replace")
    except Exception:
        pass
    if done and model.is_file():
        break
    time.sleep(60)
else:
    print("AUTOLAUNCH_TIMEOUT")
    sys.exit(1)

print("BUILD_COMPLETE detected")
time.sleep(5)

# inline the launcher logic (same as launch_v5witnesses.py)
msha = hashlib.sha256(model.read_bytes()).hexdigest()
(V5 / "results.json").write_text(json.dumps({"build": {"modelSha256": msha, "nativeTuning": "pgo"}}))
print("MODEL_SHA256 " + msha)

def fwsha(tag):
    return Path(f"/opt/testharness/runs/fw1cpu-{tag}/output/firmware.sha256").read_text().split()[0]

LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
count = 0
for tag, fwtag in (("usbbm-v5", "usbbm"), ("pciebm-v5", "pciebm")):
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
        print(f"LAUNCHED_{tag.upper()} pid={wj.get('pid')} fw={fwsha(fwtag)[:12]}")
    else:
        print(f"LAUNCHFAIL_{tag}: {(r.stderr or r.stdout)[-200:]}")
print("AUTOLAUNCH_DONE count=%d" % count)
sys.exit(0 if count == 2 else 1)
