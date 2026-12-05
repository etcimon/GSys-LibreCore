#!/bin/bash
set -u
log=/opt/testharness/runs/net-coh-l2trace-summary.log
echo L2TRACE_START $(date -Is) >$log
for spec in 'netboot11 hyp8-net-netboot11-pgo-build' 'netboot12-noinval hyp8-net-netboot12-noinval-pgo-build'; do
  set -- $spec; tag=$1; build=$2
  base=/opt/testharness/runs/$build/output
  elf=$base/inputs/hyp8_net_virtio_cache_coherence.elf
  test -f $elf || elf=$base/inputs/hyp8_net_virtio_loopback_asm.elf
  out=/opt/testharness/runs/hyp8-net-$tag-coh-l2trace/output
  mkdir -p $out; cd $out
  timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace +l2_trace +l2_trace_file=l2_trace.log $elf >run.log 2>&1
  rc=$?
  echo $tag rc=$rc $(grep -a SUCCESS run.log | tail -1) >>$log
  echo $tag trace_lines $(wc -l < l2_trace.log 2>/dev/null) >>$log
  grep -aE ' inv |wclr|ar addr|aw addr' l2_trace.log 2>/dev/null | tail -30 > trace_tail.log
done
echo L2TRACE_DONE $(date -Is) >>$log
