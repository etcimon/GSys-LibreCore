set -u
echo BEFORE; ps -p 2472343,2494944 -o pid,etime,pcpu,args --no-headers 2>/dev/null || true
kill 2472343 2494944 2>/dev/null || true
sleep 1
echo AFTER; ps -p 2472343,2494944 -o pid,etime,pcpu,args --no-headers 2>/dev/null || echo stopped
# Restart netboot5 with the completed final PGO model; preserve the instrumented-run evidence.
out=/opt/testharness/runs/hyp8-net-netboot5-linuxboot/output
cd $out
if test -f run-hyp8.log && ! test -f run-hyp8-pgo-gen.log; then mv run-hyp8.log run-hyp8-pgo-gen.log; fi
model=/opt/testharness/runs/hyp8-net-netboot5-pgo-build/output/model/Variane_testharness
if test -x $model; then
  nohup $model +tohost_addr=0 +debug_disable +max-cycles=2500000000 +time_out=2500000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf >run-hyp8.log 2>&1 &
  echo $! > witness.pid
  echo RESTARTED_NETBOOT5_FINAL $(cat witness.pid) $(date -Is)
else echo NO_FINAL_MODEL_NETBOOT5; fi
