#!/bin/bash
set -u
SRC=/opt/testharness/runs/hyp8-net-l1line-src
mkdir -p $SRC
cp /opt/testharness/runs/hyp8-net-netboot13-pqram-pgo-build/src/verif/tests/custom/common/link_verilator.ld $SRC/ 2>/dev/null || cp /opt/testharness/runs/hyp8-net-netboot11-pgo-build/src/verif/tests/custom/common/link_verilator.ld $SRC/
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -nostdlib -nostartfiles -T $SRC/link_verilator.ld -o $SRC/hyp8_net_virtio_l1line_coherence.elf $SRC/hyp8_net_virtio_l1line_coherence.S >$SRC/build.log 2>&1
rc=$?
echo compile_rc=$rc >/opt/testharness/runs/net-l1line-coh-summary.log
if [ $rc -ne 0 ]; then cat $SRC/build.log >>/opt/testharness/runs/net-l1line-coh-summary.log; exit 0; fi
for spec in 'enabled hyp8-net-netboot11-pgo-build' 'noinval hyp8-net-netboot12-noinval-pgo-build'; do
  set -- $spec; tag=$1; build=$2
  base=/opt/testharness/runs/$build/output
  out=/opt/testharness/runs/hyp8-net-$tag-l1line-coh/output
  mkdir -p $out; cd $out
  timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $SRC/hyp8_net_virtio_l1line_coherence.elf >run.log 2>&1
  rc=$?
  echo $tag rc=$rc result="$(grep -a -E 'SUCCESS|FAILED|\*\*\*' run.log | tail -2 | tr '\n' '|')" mc="$(grep -a mc_cache run.log | tail -1)" >>/opt/testharness/runs/net-l1line-coh-summary.log
done
echo L1LINE_DONE $(date -Is) >>/opt/testharness/runs/net-l1line-coh-summary.log
