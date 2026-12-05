import sys, hashlib
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path

CL = "/opt/testharness/src/closure-mc-arb1"
WS = "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
r = th.Remote(th.HOST)
r.start_master()
try:
    jobs = [
        (Path(WS)/"core/include/g6lc_hyp_pkg.sv", f"{CL}/{WS}/core/include/g6lc_hyp_pkg.sv"),
        (Path(WS)/"core/include/g6lc64_hyp8_mc_config_pkg.sv", f"{CL}/{WS}/core/include/g6lc64_hyp8_mc_config_pkg.sv"),
        (Path("verif/regress/remote/hyp8/hyp8-build-harness.sh"), f"{CL}/verif/regress/remote/hyp8/hyp8-build-harness.sh"),
    ]
    allok = True
    for local, remote in jobs:
        want = hashlib.md5(local.read_bytes()).hexdigest()
        r.push(local, remote)
        p = r.run(f"md5sum {remote} | cut -c1-32", check=False, capture=True, timeout=30)
        got = (p.stdout or '').strip().split()[-1] if p.stdout.strip() else "none"
        ok = got == want
        allok &= ok
        print(f"{local.name}: {'MATCH' if ok else f'MISMATCH got={got[:12]} want={want[:12]}'}", flush=True)
    print("uploads:", "ALL-OK" if allok else "FAILED", flush=True)
    if not allok: raise SystemExit(1)
    # launch.sh via native push
    RUN = "/opt/testharness/runs/hyp8-witness-arb1"
    r.run(f"mkdir -p {RUN}/output/model", check=False, capture=True, timeout=20)
    p = r.run("cat /opt/testharness/runs/hyp8-witness-hpdautopf-pfpace2/launch.sh", check=False, capture=True, timeout=20)
    tmpl = p.stdout or ""
    assert "hyp8-witness-hpdautopf-pfpace2" in tmpl, "template unreadable"
    newl = tmpl.replace("hyp8-witness-hpdautopf-pfpace2", "hyp8-witness-arb1")
    newl = newl.replace("closure-mc-hpdautopf-pfpace2", "closure-mc-arb1")
    newl = newl.replace("SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc", "SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc_arb1")
    tmp = Path(".devin-tmp/launch_arb1.sh"); tmp.write_bytes(newl.encode())
    r.push(tmp, f"{RUN}/launch.sh")
    r.run(f"chmod +x {RUN}/launch.sh", check=False, capture=True, timeout=15)
    p = r.run(f"grep 'BUILD_TARGET' {RUN}/launch.sh", check=False, capture=True, timeout=15)
    print("target line:", (p.stdout or '').strip()[:90], flush=True)
    p = r.run(f"cd {RUN} && nohup bash launch.sh >/dev/null 2>&1 & echo LAUNCHED-$!", check=False, capture=True, timeout=30)
    print((p.stdout or '').strip().splitlines()[-1] if p.stdout.strip() else "launch?", flush=True)
finally:
    try: r.close()
    except Exception: pass
