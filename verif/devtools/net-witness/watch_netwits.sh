probe_events() {
  for tag in hyp8-netprobe-speed1000dbg-speedduplex hyp8-netprobe-speed1000-speedcfg1ctl hyp8-netprobe-entropyfix-speedduplex hyp8-openwrtfs45mem16-speedduplex hyp8-netwitness-netbootw43bootready; do
    log=/opt/testharness/runs/$tag/output/run-hyp8.log
    [ -f "$log" ] || continue
    suc=$(grep -ac '\*\*\* SUCCESS' "$log" 2>/dev/null)
    [ "$suc" != "0" ] && echo "EVENT success $tag" && return 0
  done
  return 1
}
dead_events() {
  for pid in 2283853 2370157 2380849 2417348 2502121; do
    kill -0 $pid 2>/dev/null || { echo "EVENT dead pid=$pid"; return 0; }
  done
  return 1
}
marker_events() {
  python3 - <<'PYEOF'
from pathlib import Path
import re,sys
found=False
for tag in ["hyp8-netprobe-speed1000dbg-speedduplex","hyp8-openwrtfs45mem16-speedduplex","hyp8-netwitness-netbootw43bootready","hyp8-netprobe-entropyfix-speedduplex"]:
    p=Path("/opt/testharness/runs/%s/output/run-hyp8.log"%tag)
    if not p.exists(): continue
    t=b"".join(re.findall(rb"\[uart\] (.)",p.read_bytes(),re.S)).decode("utf8","replace")
    interesting=[]
    for key in ["NETWIT_LINK","NETWIT_PACKET","NETWIT_","LINK_PASS","SET_FLAGS_RC","LINK_SPEED","SPEED1000_PASS","PACKET_PASS","PACKET_FAIL","COUNTERS","Run /init","panic","Oops","virtio_net","virtio_mmio"]:
        if key.lower() in t.lower(): interesting.append(key)
    interesting=[k for k in interesting if k!="NETWIT_"] + (["NETWIT_OTHER"] if any(("NETWIT" in l and "INIT_START" not in l) for l in t.splitlines()) else [])
    if interesting:
        print("EVENT markers %s %s"%(tag,",".join(interesting))); found=True
sys.exit(0 if found else 1)
PYEOF
}
report() {
python3 - <<'PYEOF'
import re,subprocess
from pathlib import Path
TC="/opt/testharness/cache/openwrt-norand/staging_dir/toolchain-riscv64_riscv64_gcc-13.3.0_musl/bin/riscv64-openwrt-linux-nm"
VMS={
 "hyp8-netprobe-speed1000dbg-speedduplex":"/opt/testharness/runs/hyp8-net-minlinux33-drain/build/vmlinux",
 "hyp8-openwrtfs45mem16-speedduplex":"/opt/testharness/runs/hyp8-net-minlinux40-openwrtfs/build/vmlinux",
 "hyp8-openwrtfs44earlycon-speedduplex":"/opt/testharness/runs/hyp8-net-minlinux40-openwrtfs/build/vmlinux",
 "hyp8-netwitness-netbootw43bootready":"/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux",
 "hyp8-netprobe-speed1000-speedcfg1ctl":"/opt/testharness/runs/hyp8-net-minlinux33-drain/build/vmlinux",
 "hyp8-netprobe-entropyfix-speedduplex":"/opt/testharness/runs/hyp8-net-minlinux33-drain/build/vmlinux",
}
syms={}
for tag,vm in VMS.items():
    if not Path(vm).exists(): continue
    out=subprocess.run([TC,"-n",vm],capture_output=True,text=True).stdout
    arr=[]
    for line in out.splitlines():
        p=line.split()
        if len(p)>=3 and p[0][0] in "0123456789abcdefABCDEF":
            arr.append((int(p[0],16),p[2]))
    syms[tag]=arr
def lookup(tag,pc):
    arr=syms.get(tag)
    if not arr: return "?"
    try: v=int(pc,16)
    except: return "?"
    best="?"
    for a,n in arr:
        if a<=v: best=n
        else: break
    return best
for tag in VMS:
    p=Path("/opt/testharness/runs/%s/output/run-hyp8.log"%tag)
    if not p.exists(): continue
    lines=[l for l in p.read_bytes().splitlines() if b"cycprog" in l]
    if not lines:
        print(tag,"no-cycprog"); continue
    l=lines[-1].decode("utf8","replace")
    m=re.search(r"cyc=(\d+).*retired=(\d+).*last_pc=(\S+)",l)
    if not m: continue
    print("%s cyc=%s retired=%s %s"%(tag,m.group(1),m.group(2),lookup(tag,m.group(3))))
PYEOF
}
end=$((SECONDS+870))
while [ $SECONDS -lt $end ]; do
  probe_events && exit 0
  dead_events && exit 0
  marker_events && exit 0
  sleep 30
done
echo TIMEOUT
report
