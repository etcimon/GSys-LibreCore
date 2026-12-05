set -u
for tag in netboot5 netboot6; do
 out=/opt/testharness/runs/hyp8-net-$tag-linuxboot/output
 p=$(cat $out/witness.pid 2>/dev/null || true)
 test -n "$p" && kill $p 2>/dev/null || true
done
sleep 1
for tag in netboot5 netboot6; do
 out=/opt/testharness/runs/hyp8-net-$tag-linuxboot/output
 mkdir -p $out; cd $out
 if test -f run-hyp8.log; then mv run-hyp8.log run-hyp8-buffered-prev.log 2>/dev/null || true; fi
 model=/opt/testharness/runs/hyp8-net-$tag-pgo-build/output/model/Variane_testharness
 nohup stdbuf -o0 -e0 $model +tohost_addr=0 +debug_disable +max-cycles=2500000000 +time_out=2500000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=200000 +smt_stats /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf >run-hyp8.log 2>&1 &
 echo $! >witness.pid
 echo RESTARTED_UNBUFFERED_$tag $(cat witness.pid) $(date -Is)
done
