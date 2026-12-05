# grpslow verdict extraction: marginal-rate compare vs arb1/robfast baselines.
import subprocess, os, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
remote_py = r'''
import re
def series(path):
    try: lines = open(path).read().splitlines()
    except Exception: return []
    out = []
    for l in lines:
        m = re.search(r"cycprog cyc=(\d+) .*hart0_ret=(\d+)", l)
        if m: out.append((int(m.group(1)), int(m.group(2))))
        else:
            m2 = re.search(r"cyc=(\d+).*ret=(\d+)", l)
            if m2 and "cycprog" in l: out.append((int(m2.group(1)), int(m2.group(2))))
    return out
def marginals(s):
    return [(s[i+1][1]-s[i][1])/max(1,(s[i+1][0]-s[i][0])) for i in range(len(s)-1)]
for test, base in [("mc_aluunroll", 0.538), ("mc_depchain", 0.156)]:
    s = series(f"/opt/testharness/runs/mc-directed-grpslow/output/{test}.log")
    if len(s) < 3:
        print(f"{test}: insufficient data ({len(s)} samples)"); continue
    ms = marginals(s)
    steady = ms[len(ms)//3:]
    rate = sum(steady)/len(steady) if steady else 0
    print(f"{test}: rate={rate:.4f} instr/cy baseline={base} ratio={rate/base:.3f} samples={len(s)}")
    cycper = 1.0/rate if rate else 0
    print(f"  = {cycper:.2f} cy/instr; pred-if-theory: aluunroll ~2.3cy/instr, depchain unchanged")
'''
b64 = base64.b64encode(remote_py.encode()).decode()
cmd = f"python3 -c \"import base64;exec(base64.b64decode('{b64}').decode())\" 2>&1 | head -10"
r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=120)
out = "\n".join(l for l in r.stdout.splitlines() if "th-proxy" not in l and "mux_client" not in l and "sendmsg" not in l and "Broken" not in l)
print(out.strip()[:1200], flush=True)
