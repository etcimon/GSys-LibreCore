import subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
def sh(cmd, timeout=240):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)
# verify harness exists in closure then launch detached
print("harness:", sh("ls /opt/testharness/src/closure-mc-hpdautopf-pfpace/verif/regress/remote/hyp8/hyp8-build-harness.sh 2>/dev/null && echo OK")[:100])
print("launch:", sh("cd /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED-$!")[:120])
