#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot33-unmasked-pgo-build/output
log=/opt/testharness/runs/netboot33-f14-postfinal.log
echo F14_WATCH_START $(date -Is) >>$log
for i in $(seq 1 720); do
  grep -aq 'BUILD OK' $base/build-harness.log 2>/dev/null && test -x $base/model/Variane_testharness && break
  sleep 10
done
test -x $base/model/Variane_testharness || { echo NO_MODEL >>$log; exit 1; }
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
SRC=$base/source; IN=$base/inputs; mkdir -p $IN
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/hyp8_f14_store_offset.elf $SRC/verif/tests/custom/hyp8_f14_store_offset.S >>$log 2>&1
echo BUILD_RC=$? >>$log
out=/opt/testharness/runs/hyp8-net-netboot33-f14/output; mkdir -p $out; cd $out
timeout 120 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=1000000 +time_out=1000000 +rvfi_notrace +core_notrace $IN/hyp8_f14_store_offset.elf >run.log 2>&1
rc=$?; echo RUN_RC=$rc $(date -Is) >>$log
grep -aE 'SUCCESS|FAILED|rvfi F14|TERMINATED' run.log | tail -8 >>$log
echo F14_DONE >>$log
