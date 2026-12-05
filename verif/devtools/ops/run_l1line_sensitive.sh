#!/bin/bash
set -u
SRCD=/opt/testharness/runs/hyp8-net-l1line-src
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
log=/opt/testharness/runs/net-l1line-sensitive-summary.log
echo SENSITIVE_START $(date -Is) >$log
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRCD/link_verilator.ld -o $SRCD/hyp8_net_virtio_l1line_coherence.elf $SRCD/hyp8_net_virtio_l1line_coherence.S >$SRCD/build.log 2>&1
echo compile_rc=$? >>$log
for spec in 'enabled-old hyp8-net-netboot11-pgo-build' 'noinval-old hyp8-net-netboot12-noinval-pgo-build'; do
 set -- $spec; tag=$1; build=$2
 base=/opt/testharness/runs/$build/output
 out=/opt/testharness/runs/hyp8-net-$tag-l1line-sensitive/output
 mkdir -p $out; cd $out
 timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $SRCD/hyp8_net_virtio_l1line_coherence.elf >run.log 2>&1
 rc=$?
 echo $tag rc=$rc success=$(grep -ac 'SUCCESS' run.log) failt=$(grep -aE 'tohost = [1-9a-f]' run.log | tail -1) cycles=$(grep -aE 'after [0-9]+ cycles' run.log | tail -1) >>$log
done
echo SENSITIVE_DONE $(date -Is) >>$log
