import subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=240):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)
# generate pfpace launcher from pftrace template
out = sh("sed 's/pftrace/pfpace/g' /opt/testharness/runs/hyp8-witness-hpdautopf-pftrace/launch.sh > /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace-launch.sh 2>/dev/null; mkdir -p /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace/output/model; mv /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace-launch.sh /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace/launch.sh; chmod +x /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace/launch.sh; grep -c pfpace /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace/launch.sh")
print("launch refs:", out.strip()[:80])
