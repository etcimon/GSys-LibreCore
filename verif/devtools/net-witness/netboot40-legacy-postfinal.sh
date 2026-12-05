#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot40-legacy-pgo-build/output
log=/opt/testharness/runs/netboot40-legacy-postfinal.log
echo FINAL_WATCH_START $(date -Is) >>$log
for i in $(seq 1 720); do
  if grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null && test -x $base/model/Variane_testharness; then break; fi
  sleep 10
done
if ! grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null || ! test -x $base/model/Variane_testharness; then echo NO_FINAL_MODEL $(date -Is) >>$log; exit 1; fi
echo FINAL_MODEL_READY $(date -Is) >>$log
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
SRC=$base/source
IN=$base/inputs; mkdir -p $IN
for test in hyp8_net_legacy_loopback hyp8_net_virtio_mmio hyp8_net_virtio_loopback_asm; do
  if test -f $SRC/verif/tests/custom/$test.S; then
    $GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/$test.elf $SRC/verif/tests/custom/$test.S >>$log 2>&1
    echo BUILD_RC_$test=$? >>$log
  else
    echo MISSING_$test >>$log
  fi
done
for test in hyp8_net_legacy_loopback hyp8_net_virtio_mmio hyp8_net_virtio_loopback_asm; do
  out=/opt/testharness/runs/hyp8-net-netboot40-$test/output
  mkdir -p $out; cd $out
  timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $IN/$test.elf >run.log 2>&1
  rc=$?
  echo RUN_RC_$test=$rc $(date -Is) >>$log
  grep -aE 'SUCCESS|FAILED|TERMINATED|net_inv_|rvfi F14' run.log | tail -5 >>$log
done
echo FINAL_DONE $(date -Is) >>$log
