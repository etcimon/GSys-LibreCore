# unpack the ci snapshot and run the verilator-only usb/pcie attach bench
import os, subprocess, sys, tarfile

def find(name):
    here = os.path.dirname(os.path.abspath(__file__))
    for base in (here, os.path.dirname(here), os.getcwd()):
        for root, _dirs, files in os.walk(base):
            if name in files:
                return os.path.join(root, name)
    return None

tar = find("usbci.tar.gz")
if not tar:
    print("CI_FAIL tarball missing"); sys.exit(1)
root = "/tmp/usbci-v5"
subprocess.run(["rm", "-rf", root])
os.makedirs(root, exist_ok=True)
with tarfile.open(tar) as tf:
    tf.extractall(root)
env = dict(os.environ)
env["PATH"] = "/opt/testharness/toolchains/verilator-v5.008/bin:" + env["PATH"]
r = subprocess.run(["bash", "verif/tb/usb/run-usb-ci.sh"], cwd=root,
                   capture_output=True, text=True, env=env, timeout=1800)
lines = (r.stdout + r.stderr).splitlines()
for l in lines:
    if "PASS" in l or "FAIL" in l or "SKIP" in l or "DONE" in l:
        print(l)
print("CI_RC", r.returncode)
