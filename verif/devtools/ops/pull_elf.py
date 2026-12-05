import subprocess, sys, base64, os, hashlib, re, gzip
PROXY = r"E:\cva6\verif\regress\remote\testharness_proxy.py"
def sh(cmd, timeout=60):
    p = subprocess.run([sys.executable, PROXY, "--timeout", str(timeout), "shell", "--allow-overlap", cmd],
                       capture_output=True, text=True, cwd=r"E:\cva6")
    return (p.stdout or "") + (p.stderr or "")
remote="/tmp/mcpc_alt.elf"; tmp="/tmp/_mcpc_alt.b64"
sh(f"gzip -9 -c {remote} | base64 -w0 > {tmp}")
out = sh(f"wc -c {tmp}; md5sum {remote}")
print("SIZE/MD5:", out.strip()[-200:])
m = re.search(r"(\d+)\s+"+re.escape(tmp), out)
total = int(m.group(1)) if m else 0
print("b64 total:", total)
CH=7000; buf=""
for off in range(0,total,CH):
    o = sh(f"dd if={tmp} bs=1 skip={off} count={CH} 2>/dev/null")
    b64chars = "".join(c for c in o if c in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
    buf += b64chars
    print(f"  chunk @{off} got {len(b64chars)} (cum {len(buf)})", flush=True)
raw = base64.b64decode(buf)
data = gzip.decompress(raw)
open(r"E:\cva6\.devin-tmp\mcpc_alt.elf","wb").write(data)
print("WROTE", len(data), "md5", hashlib.md5(data).hexdigest())
sh(f"rm -f {tmp}")
