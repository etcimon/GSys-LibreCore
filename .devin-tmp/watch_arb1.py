import sys, time, subprocess, os
env = dict(os.environ); env["PYTHONUTF8"]="1"
sys.path.insert(0, 'verif/regress/remote')
DEADLINE = time.time() + 200*60

def sh(cmd, timeout=60):
    r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=timeout)
    return "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l)

print("WATCH_ARB1 armed", flush=True)
while time.time() < DEADLINE:
    try:
        out = sh("test -x /opt/testharness/runs/hyp8-witness-arb1/output/model/Variane_testharness && echo READY || echo WAIT", timeout=30)
        state = out.strip().splitlines()[-1] if out.strip() else "SSH_WAIT"
    except Exception as e:
        state = "SSH_WAIT"
    if state == "READY":
        print("WATCH_ARB1 binary ready — launching directed measurement", flush=True)
        cp = subprocess.run(["python", ".devin-tmp/run_directed_model.py", "hyp8-witness-arb1", "mc-directed-arb1", "mc_depchain mc_aluind mc_loadhit"], cwd="/mnt/e/cva6", env=env)
        print(f"WATCH_ARB1 measurement rc={cp.returncode}", flush=True)
        raise SystemExit(0)
    # also watch for fatal build errors
    try:
        err = sh("tail -3 /opt/testharness/runs/hyp8-witness-arb1/output/build_driver.log 2>/dev/null | grep -iE 'error|fatal' | head -2", timeout=30)
        if err.strip():
            print(f"WATCH_ARB1 build error: {err.strip()[:150]}", flush=True)
    except Exception: pass
    time.sleep(120)
print("WATCH_ARB1 timeout", flush=True)
