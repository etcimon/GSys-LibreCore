import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''set -eu
M=/opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/model/Variane_testharness
F=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf
R=/opt/testharness/runs/hyp8-net-netboot2-linuxboot/output
mkdir -p "$R"
if [ ! -x "$M" ]; then echo "missing model $M"; exit 2; fi
if [ ! -f "$F" ]; then echo "missing firmware $F"; exit 2; fi
if [ -s "$R/witness.pid" ] && kill -0 "$(cat "$R/witness.pid")" 2>/dev/null; then echo "already running"; exit 0; fi
cd "$R"
nohup "$M" +tohost_addr=0 +debug_disable +max-cycles=2500000000 +time_out=2500000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats "$F" > run-hyp8.log 2>&1 &
pid=$!
echo "$pid" > witness.pid
printf '{"kind":"witness","tag":"hyp8-net-netboot2-linuxboot","pid":%s,"model":"hyp8-net-netboot2-pgo-build","firmware":"hyp8-net-coherent-firmware2/build-linux-scalar","purpose":"virtio-net OpenWrt boot validation"}\n' "$pid" > witness.json
echo "launched pid=$pid"
'''
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr)
r.close()
