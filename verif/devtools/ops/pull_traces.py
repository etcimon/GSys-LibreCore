import subprocess, os, base64
env = dict(os.environ); env["PYTHONUTF8"]="1"
remote = "base64 -w0 /opt/testharness/runs/mc-directed-pftrace-t1/output/mc_l3_stride_scan.log"
r = subprocess.run(["python","verif/regress/remote/testharness_proxy.py","shell",remote], capture_output=True, text=True, env=env)
lines = r.stdout.splitlines()
# keep only pure-base64-looking long lines
data = "".join(l.strip() for l in lines if l.strip() and all(c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=" for c in l.strip()))
print("b64 len:", len(data))
try:
    dec = base64.b64decode(data).decode(errors="replace")
    open(".devin-tmp/pftrace_scan_full.log","w").write(dec)
    print("decoded lines:", dec.count(chr(10)))
except Exception as e:
    print("decode err:", e)
