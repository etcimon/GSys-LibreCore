# extract the embedded fdt from the witness fw_payload and verify usb/pcie nodes
import struct, subprocess, sys

F = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
data = open(F, "rb").read()
magic = b"\xd0\x0d\xfe\xed"
pos = 0
found = None
while True:
    i = data.find(magic, pos)
    if i < 0:
        break
    if i + 8 <= len(data):
        totalsize = struct.unpack(">I", data[i+4:i+8])[0]
        if 1024 < totalsize < 262144 and i + totalsize <= len(data):
            blob = data[i:i+totalsize]
            open("/tmp/witness_extracted.dtb", "wb").write(blob)
            found = (i, totalsize)
            break
    pos = i + 4
if not found:
    print("DTB_EXTRACT_NONE")
    sys.exit(1)
print("DTB_EXTRACTED off=%d size=%d" % found)
r = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", "/tmp/witness_extracted.dtb"],
                   capture_output=True, text=True)
if r.returncode != 0:
    print("DTB_DTC_FAIL", r.stderr[:200]); sys.exit(1)
open("/tmp/witness_extracted.dts", "w").write(r.stdout)
# report the usb/pcie node blocks
lines = r.stdout.splitlines()
grab = False
count = 0
for idx, l in enumerate(lines):
    ls = l.strip()
    if ls.startswith("usb@") or ls.startswith("pcie@"):
        grab = True
        count = 0
    if grab:
        print("DTBNODE " + ls[:110])
        count += 1
        if ls == "};" or count > 14:
            grab = False
print("DTB_DONE")
