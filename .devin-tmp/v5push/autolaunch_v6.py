# v6 autolaunch: wait for MODEL_BUILD_DONE, then launch (a) the extcap-extended
# usb bm witness, (b) a fresh linux witness boot on the v6 model for stock
# driver evidence. firmware: bm from fw1cpu-usbbm (extcap build), linux boot
# reuses the witness fw (kernel/dtb are hardware-independent).
import json, os, shutil, subprocess, sys, time
from pathlib import Path

V6 = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v6"
BUILD_LOG = V6 + "/output/build-harness.log"
MODEL = V6 + "/output/model/Variane_testharness"
LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"

def log(msg):
    print("V6AUTO " + msg, flush=True)

# 1. wait for build completion (build takes ~1h; poll every 60s, give up after 3h)
deadline = time.time() + 3 * 3600
done = False
while time.time() < deadline:
    try:
        txt = open(BUILD_LOG, errors="replace").read()
        if "MODEL_BUILD_DONE" in txt:
            done = True
            break
    except FileNotFoundError:
        pass
    time.sleep(60)
if not done or not os.path.exists(MODEL):
    log("BUILD_INCOMPLETE - giving up"); sys.exit(1)
log("BUILD_DONE model ready")

def fwsha(tag):
    return Path(f"/opt/testharness/runs/fw1cpu-{tag}/output/firmware.sha256").read_text().split()[0]

def launch(tag, fw_elf_sha, extra_plusargs=""):
    out = Path(f"/opt/testharness/runs/hyp8-netwitness-{tag}/output")
    out.mkdir(parents=True, exist_ok=True)
    scripts = out.parent / "scripts"
    scripts.mkdir(exist_ok=True)
    if not (scripts / "run_hyp8_witness.py").exists():
        shutil.copyfile(LAUNCHER, scripts / "run_hyp8_witness.py")
    env = dict(os.environ)
    env.update({
        "TH_OUT_DIR": str(out),
        "HYP8_INT_TAG": "hyp8-usbpcie-witness-build-v6",
        "HYP8_FW_SHA256": fw_elf_sha,
        "HYP8_TOHOST": "0",
        "HYP8_MAX_CYCLES": "800000000",
        "HYP8_PLUSARGS": "+core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats" + (" " + extra_plusargs if extra_plusargs else ""),
    })
    r = subprocess.run(["python3", str(scripts / "run_hyp8_witness.py")],
                       capture_output=True, text=True, env=env)
    if r.returncode == 0 and (out / "witness.json").exists():
        wj = json.loads((out / "witness.json").read_text())
        log(f"LAUNCHED_{tag} pid={wj.get('pid')}")
        return True
    log(f"LAUNCHFAIL_{tag} {(r.stderr or r.stdout)[-160:]}")
    return False

count = 0
if launch("usbbm-v6", fwsha("usbbm")):
    count += 1
# linux witness boot: reuse the witness-boot firmware (sha recorded in fw2 build)
import hashlib
WIT_ELF = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
if not os.path.exists(WIT_ELF):
    log("WITNESS_FW_MISSING " + WIT_ELF); sys.exit(1)
wit_fw = hashlib.sha256(open(WIT_ELF, "rb").read()).hexdigest()
if launch("boot-v6", wit_fw):
    count += 1
log("AUTOLAUNCH_DONE count=%d" % count)
sys.exit(0 if count >= 1 else 1)
