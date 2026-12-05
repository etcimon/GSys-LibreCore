#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot12-noinval-pgo-build/output
SRC=$base/source
IN=$base/inputs
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
log=/opt/testharness/runs/netboot12-noinval-coherence-manual.log
echo MANUAL_COHERENCE_START $(date -Is) >$log
for test in hyp8_net_virtio_cache_coherence hyp8_net_virtio_dirty_coherence; do
  echo BUILD_$test $(date -Is) >>$log
  $GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/$test.elf $SRC/verif/tests/custom/$test.S >>$log 2>&1
  brc=$?
  echo BUILD_RC_$test=$brc >>$log
  if test $brc -ne 0; then continue; fi
  out=/opt/testharness/runs/hyp8-net-netboot12-noinval-$test/output
  mkdir -p $out; cd $out
  timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $IN/$test.elf >run.log 2>&1
  rc=$?
  echo RUN_RC_$test=$rc $(date -Is) >>$log
  grep -aE 'SUCCESS|FAILED|TERMINATED|l1_acc' run.log | tail -4 >>$log
done
echo MANUAL_COHERENCE_DONE $(date -Is) >>$log
