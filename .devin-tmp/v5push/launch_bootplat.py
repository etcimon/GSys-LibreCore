import json, os, shutil, subprocess, hashlib
from pathlib import Path
LAUNCHER = "/opt/testharness/runs/hyp8-netwitness-pciebm/scripts/run_hyp8_witness.py"
ELF = "/opt/testharness/runs/hyp8-usbpcie-fwplat/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
fwsha = hashlib.sha256(open(ELF, "rb").read()).hexdigest()
out = Path("/opt/testharness/runs/hyp8-netwitness-bootplat-v7/output")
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
print("BOOTPLAT_LAUNCH rc=" + str(r.returncode) + " " + (r.stdout or r.stderr)[-150:].replace(chr(10), " "), flush=True)

archiver_lines = [
    "import time, re",
    'OUT = "/opt/testharness/runs/hyp8-netwitness-bootplat-v7/output"',
    'dest = OUT + "/linux-driver-evidence.txt"',
    "seen = set()",
    'pat = re.compile("pci|xhci|usb|hub ", re.I)',
    "deadline = time.time() + 60*3600",
    "while time.time() < deadline:",
    '    for f in (OUT + "/uart.txt", OUT + "/run-hyp8.log"):',
    "        try:",
    '            for line in open(f, errors="replace"):',
    "                s = line.strip()",
    "                if pat.search(s) and len(s) < 300 and s not in seen:",
    "                    seen.add(s)",
    '                    with open(dest, "a") as o:',
    "                        o.write(s + chr(10))",
    "        except FileNotFoundError:",
    "            pass",
    "    time.sleep(120)",
]
open("/tmp/evwatch_plat.py", "w").write(chr(10).join(archiver_lines) + chr(10))
subprocess.run(["bash", "-c", "setsid nohup python3 /tmp/evwatch_plat.py > /tmp/evwatch_plat.log 2>&1 < /dev/null & echo started"], capture_output=True)
print("ARCHIVER_STARTED", flush=True)
