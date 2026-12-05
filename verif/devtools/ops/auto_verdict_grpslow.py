# Autonomous grpslow verdict extractor: polls until both tests have data,
# computes marginal rates, writes verdict to .devin-tmp/grpslow_verdict.txt
import subprocess, os, base64, time
env = dict(os.environ); env["PYTHONUTF8"]="1"
OUT = ".devin-tmp/grpslow_verdict.txt"

remote_py = r'''
import re
def series(path):
    try: lines = open(path).read().splitlines()
    except Exception: return [], ""
    cp = [l for l in lines if "cycprog" in l]
    fmt = cp[1][:130] if len(cp) > 1 else ""
    ser = []
    for l in cp:
        mc = re.search(r"cyc=(\d+)", l)
        mr = re.search(r"ret(?:ired)?(?:0|_h0| h0)?[=:](\d+)", l)
        if mc and mr: ser.append((int(mc.group(1)), int(mr.group(1))))
    return ser, fmt
res = {}
fmts = {}
for test in ["mc_aluunroll", "mc_depchain"]:
    ser, fmt = series(f"/opt/testharness/runs/mc-directed-grpslow-b/output/{test}.log")
    if not ser:
        ser, fmt = series(f"/opt/testharness/runs/mc-directed-grpslow/output/{test}.log")
    fmts[test] = fmt
    if len(ser) > 2:
        ms = [(ser[i+1][1]-ser[i][1])/max(1,(ser[i+1][0]-ser[i][0])) for i in range(len(ser)-1) if ser[i+1][0]!=ser[i][0]]
        st = ms[len(ms)//3:]
        res[test] = (sum(st)/len(st), len(ser))
    else:
        res[test] = (0, len(ser))
for t in res: print(f"{t} rate={res[t][0]:.4f} n={res[t][1]}")
print("FMT:", fmts.get("mc_aluunroll") or fmts.get("mc_depchain") or "none")
'''
b64 = base64.b64encode(remote_py.encode()).decode()
cmd = f"python3 -c \"import base64;exec(base64.b64decode('{b64}').decode())\" 2>&1"

deadline = time.time() + 150*60
while time.time() < deadline:
    try:
        r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",cmd], capture_output=True, text=True, env=env, timeout=120)
        out = "\n".join(l for l in r.stdout.splitlines() if not any(x in l for x in ["th-proxy","mux","sendmsg","Broken","still running"]))
        with open(OUT, "w") as f:
            f.write(f"poll {time.strftime('%H:%M:%S')}\n{out}\n")
        if "mc_aluunroll rate=0." not in out or "n=0" not in out:
            # have real aluunroll data
            if "mc_aluunroll rate=" in out and "rate=0.0000" not in out.split("mc_aluunroll")[1][:20]:
                with open(OUT, "a") as f: f.write("VERDICT_READY\n")
                break
    except Exception as e:
        with open(OUT, "a") as f: f.write(f"err {type(e).__name__}\n")
    time.sleep(240)
print("extractor done", flush=True)
