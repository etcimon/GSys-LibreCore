base=/opt/testharness/runs/hyp8-net-netboot5-pgo-build/output
mkdir -p /opt/testharness/runs/hyp8-net-netboot5-loopback-final/output
cd /opt/testharness/runs/hyp8-net-netboot5-loopback-final/output
timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $base/inputs/hyp8_net_virtio_loopback_asm.elf >run.log 2>&1
rc=$?
echo NB5_FINAL_LOOPBACK_RC=$rc
grep -aE 'SUCCESS|FAILED|TERMINATED' run.log | tail -3
