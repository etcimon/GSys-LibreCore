import sys
WATCH = r'''
probe_events() {
  for tag in hyp8-netprobe-speed1000dbg-speedduplex hyp8-netprobe-speed1000-speedduplex hyp8-netprobe58-speedduplex hyp8-openwrtfs45mem16-speedduplex hyp8-netwitness-netbootw43bootready hyp8-openwrtfs44earlycon-speedduplex; do
    log=/opt/testharness/runs/$tag/output/run-hyp8.log
    [ -f "$log" ] || continue
    suc=$(grep -ac '\*\*\* SUCCESS' "$log" 2>/dev/null)
    [ "$suc" != "0" ] && echo "EVENT success $tag" && return 0
  done
  return 1
}
dead_events() {
  for pid in 2230465 2283853 2361580 2370157 2380849; do
    kill -0 $pid 2>/dev/null || { echo "EVENT dead pid=$pid"; return 0; }
  done
  return 1
}
marker_events() {
  python3 - <<'PY'
from pathlib import Path
import re,sys
found=False
for tag in ["hyp8-netprobe-speed1000dbg-speedduplex","hyp8-netprobe-speed1000-speedduplex","hyp8-openwrtfs45mem16-speedduplex","hyp8-netwitness-netbootw43bootready"]:
    p=Path("/opt/testharness/runs/%s/output/run-hyp8.log"%tag)
    if not p.exists(): continue
    t=b"".join(re.findall(rb"\[uart\] (.)",p.read_bytes(),re.S)).decode("utf8","replace")
    interesting=[]
    for key in ["NETWIT","SET_FLAGS_RC","LINK_SPEED","SPEED1000_PASS","PACKET_PASS","PACKET_FAIL","COUNTERS","Run /init","panic","Oops","virtio_net","virtio_mmio"]:
        if key.lower() in t.lower(): interesting.append(key)
    if interesting:
        print("EVENT markers %s %s"%(tag,",".join(interesting))); found=True
    if "NETPROBE_DEVMAC_VALID" in t and "SET_FLAGS" not in t and len(t)>0 and tag.endswith("dbg-speedduplex"):
        pass
sys.exit(0 if found else 1)
PY
}
end=$((SECONDS+420))
while [ $SECONDS -lt $end ]; do
  probe_events && exit 0
  dead_events && exit 0
  marker_events && exit 0
  sleep 30
done
echo TIMEOUT
for tag in hyp8-netprobe-speed1000dbg-speedduplex hyp8-openwrtfs45mem16-speedduplex hyp8-openwrtfs44earlycon-speedduplex hyp8-netwitness-netbootw43bootready; do
  echo -n "$tag "
  grep -a cycprog /opt/testharness/runs/$tag/output/run-hyp8.log 2>/dev/null | tail -1 | sed -E 's/.*cyc=([0-9]+).*retired=([0-9]+).*last_pc=([^ ]+)/cyc=\1 retired=\2 pc=\3/'
done
'''
sys.stdout.write(WATCH)
