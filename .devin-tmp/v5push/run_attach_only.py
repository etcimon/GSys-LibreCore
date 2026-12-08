# run just the verilator usb/pcie attach bench against the fixed rtl snapshot
import os, subprocess, sys, tarfile

def find(name):
    here = os.path.dirname(os.path.abspath(__file__))
    for base in (here, os.path.dirname(here), os.getcwd()):
        for root, _dirs, files in os.walk(base):
            if name in files:
                return os.path.join(root, name)
    return None

tar = find("attachci.tar.gz")
if not tar:
    print("CI_FAIL tarball missing"); sys.exit(1)
root = "/tmp/attachci-v5"
subprocess.run(["rm", "-rf", root])
os.makedirs(root, exist_ok=True)
with tarfile.open(tar) as tf:
    tf.extractall(root)

files = """verif/tb/usb/g6lc_attach_axi_pkg.sv
corev_apu/src/g6lc_usb_pcie_attach.sv
corev_apu/net/g6lc_net_axi_slave32.sv
corev_apu/net/g6lc_net_dma_axi.sv
corev_apu/usb/g6lc_usb_subsystem.sv
corev_apu/usb/g6lc_xhci.sv
corev_apu/usb/g6lc_xhci_regs.sv
corev_apu/usb/g6lc_xhci_ring_walk.sv
corev_apu/usb/g6lc_xhci_cmd.sv
corev_apu/usb/g6lc_xhci_slot.sv
corev_apu/usb/g6lc_xhci_irq.sv
corev_apu/usb/g6lc_usb2_link.sv
corev_apu/usb/g6lc_usb_dma_adapt.sv
corev_apu/usb/g6lc_xhci_portsc.sv
corev_apu/pcie/g6lc_pcie_rc_subsystem.sv
corev_apu/pcie/g6lc_pcie_rc.sv
corev_apu/pcie/g6lc_pcie_ep.sv
corev_apu/pcie/g6lc_pcie_msi_irq.sv
verif/tb/usb/tb_g6lc_usb_pcie_attach.sv""".split()

obj = os.path.join(root, "obj-attach")
vlt = "/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator_bin"
env = dict(os.environ)
env["VERILATOR_ROOT"] = "/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/share/verilator"
cmd = [vlt, "--binary", "--timing", "-Wno-fatal", "--Mdir", obj] + files + ["--top-module", "tb_g6lc_usb_pcie_attach"]
r = subprocess.run(cmd, cwd=root, capture_output=True, text=True, env=env, timeout=1500)
if r.returncode != 0:
    print("CI_FAIL verilator compile rc=%d" % r.returncode)
    print((r.stdout + r.stderr)[-1500:])
    sys.exit(1)
r2 = subprocess.run([os.path.join(obj, "Vtb_g6lc_usb_pcie_attach")], cwd=root,
                    capture_output=True, text=True, timeout=600)
tail = (r2.stdout + r2.stderr).splitlines()
for l in tail[-12:]:
    print(l)
ok = any("PASS tb_g6lc_usb_pcie_attach" in l for l in tail)
print("CI_ATTACH_RESULT", "PASS" if ok else "FAIL")
sys.exit(0 if ok else 1)
