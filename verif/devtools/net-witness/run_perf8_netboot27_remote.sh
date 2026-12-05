#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot27-neggate-pgo-build/output
log=/opt/testharness/runs/perf8-netboot27.log
GCC=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc
NM=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm
test=hyp8_net_virtio_perf8_loopback
in=/opt/testharness/runs/$test.S
out=/opt/testharness/runs/hyp8-net-netboot27-perf8/output
mkdir -p $out
echo PERF8_START $(date -Is) >$log
$GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $base/source/verif/tests/custom/common/link_verilator.ld -o $out/$test.elf $in >>$log 2>&1
rc=$?
echo BUILD_RC=$rc >>$log
if test $rc -ne 0; then exit $rc; fi
$NM -n $out/$test.elf | grep ' tohost' >>$log 2>&1
cd $out
timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $out/$test.elf >run.log 2>&1
rc=$?
echo RUN_RC=$rc $(date -Is) >>$log
grep -aE 'SUCCESS|FAILED|TERMINATED|net_inv_|l1_acc' run.log | tail -5 >>$log
echo PERF8_DONE $(date -Is) >>$log
