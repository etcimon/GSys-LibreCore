import subprocess, sys, base64, re, gzip, hashlib
PROXY = r"E:\cva6\verif\regress\remote\testharness_proxy.py"
def sh(cmd, timeout=60):
    p = subprocess.run([sys.executable, PROXY, "--timeout", str(timeout), "shell", "--allow-overlap", cmd],
                       capture_output=True, text=True, cwd=r"E:\cva6")
    return (p.stdout or "") + (p.stderr or "")
tmp="/tmp/_mcpc_alt.b64"
out = sh(f"cat {tmp}")  # whole 2000-byte b64 in one cat
# extract the pure-base64 line (longest run of b64 chars)
best=""
for ln in out.splitlines():
    ln=ln.strip()
    if len(ln)>len(best) and re.fullmatch(r"[A-Za-z0-9+/=]+", ln or " "):
        best=ln
print("b64 len:", len(best))
raw=base64.b64decode(best); data=gzip.decompress(raw)
open(r"E:\cva6\.devin-tmp\mcpc_alt.elf","wb").write(data)
print("WROTE",len(data),"md5",hashlib.md5(data).hexdigest(),"expect 8ad30cfbdcb13a4975139e5b894baf07")
