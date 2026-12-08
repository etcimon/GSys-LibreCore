
import glob
out = []
for p in [x.split("/")[2] for x in glob.glob("/proc/[0-9]*/cmdline")]:
    try:
        raw = open("/proc/%s/cmdline" % p, "rb").read()
        cmd = raw.replace(chr(0).encode(), b" ").decode(errors="replace")
    except Exception:
        continue
    if "ariane" in cmd.lower() or "Variane" in cmd:
        out.append("PID" + p + ": " + cmd[:120])
print(chr(10).join(sorted(out)) if out else "none")
print("---v5boot-uart:")
try:
    lines = open("/opt/testharness/runs/hyp8-usbpcie-witness-boot-v5/output/uart.txt", errors="replace").readlines()
    print("lines:", len(lines))
    for l in lines[-4:]:
        print(l[:100].rstrip())
except Exception as e:
    print("err", e)
print("---v5boot-log-tail:")
try:
    lines = open("/opt/testharness/runs/hyp8-usbpcie-witness-boot-v5/output/run-hyp8.log", errors="replace").readlines()
    for l in lines[-3:]:
        print(l[:130].rstrip())
except Exception as e:
    print("err", e)
