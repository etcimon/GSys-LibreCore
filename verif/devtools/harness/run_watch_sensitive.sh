#!/bin/bash
set -u
ELF=/opt/testharness/runs/hyp8-net-l1line-src/hyp8_net_virtio_l1line_coherence.elf
log=/opt/testharness/runs/net-watch-sensitive-summary.log
echo WATCH_SENSITIVE_START >$log
for spec in 'enabled-old hyp8-net-netboot11-pgo-build' 'noinval-old hyp8-net-netboot12-noinval-pgo-build'; do
 set -- $spec; tag=$1; build=$2
 base=/opt/testharness/runs/$build/output
 out=/opt/testharness/runs/hyp8-net-$tag-watch-sensitive/output
 mkdir -p $out; cd $out
 timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace +smt_mem_watch=80001800 $ELF >run.log 2>&1
 echo $tag rc=$? success=$(grep -ac SUCCESS run.log) refill=$(grep -ac wt_refill run.log) inv=$(grep -ac wt_inv run.log) >>$log
 grep -aE 'wt_refill|wt_inv' run.log >events.log
done
echo WATCH_SENSITIVE_DONE >>$log
