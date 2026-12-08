
import json, os, shutil, subprocess, sys, hashlib, time
from pathlib import Path

V7 = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v7"
BUILD_LOG = V7 + "/output/build-harness.log"
MODEL = V7 + "/output/model/Variane_testharness"
RESULTS = V7 + "/output/results.json"
LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"

def log(msg):
    print("V7AUTO " + msg, flush=True)

deadline = time.time() + 4 * 3600
done = False
while time.time() < deadline:
    try:
        if "MODEL_BUILD_DONE" in open(BUILD_LOG, errors="replace").read():
            done = True; break
    except FileNotFoundError:
        pass
    time.sleep(60)
if not done or not os.path.exists(MODEL):
    log("BUILD_INCOMPLETE"); sys.exit(1)
log("BUILD_DONE")

# v6 lesson: the harness never writes results.json - write it here
if not os.path.exists(RESULTS):
    sha = hashlib.sha256(open(MODEL, "rb").read()).hexdigest()
    with open(RESULTS, "w") as f:
        json.dump({"build": {"modelSha256": sha, "nativeTuning": "pgo"}}, f)
    log("RESULTS_WRITTEN sha=" + sha[:16])

def fwsha(tag):
    return Path(f"/opt/testharness/runs/fw1cpu-{tag}/output/firmware.sha256").read_text().split()[0]

def launch(tag, fw_elf_sha):
    out = Path(f"/opt/testharness/runs/hyp8-netwitness-{tag}/output")
    out.mkdir(parents=True, exist_ok=True)
    scripts = out.parent / "scripts"
    scripts.mkdir(exist_ok=True)
    if not (scripts / "run_hyp8_witness.py").exists():
        shutil.copyfile(LAUNCHER, scripts / "run_hyp8_witness.py")
    env = dict(os.environ)
    env.update({
        "TH_OUT_DIR": str(out),
        "HYP8_INT_TAG": "hyp8-usbpcie-witness-build-v7",
        "HYP8_FW_SHA256": fw_elf_sha,
        "HYP8_TOHOST": "0",
        "HYP8_MAX_CYCLES": "800000000",
        "HYP8_PLUSARGS": "+core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats",
    })
    r = subprocess.run(["python3", str(scripts / "run_hyp8_witness.py")],
                       capture_output=True, text=True, env=env)
    ok = r.returncode == 0 and (out / "witness.json").exists()
    log(("LAUNCHED_" if ok else "LAUNCHFAIL_") + tag + " " + (r.stdout or r.stderr)[-120:].replace("\n", " "))
    return ok

count = 0
if launch("usbbm-v7", fwsha("usbbm")):
    count += 1
WIT_ELF = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
wit_fw = hashlib.sha256(open(WIT_ELF, "rb").read()).hexdigest()
if launch("boot-v7", wit_fw):
    count += 1
log("AUTOLAUNCH_DONE count=%d" % count)
sys.exit(0 if count >= 1 else 1)
