cat > /opt/testharness/runs/netboot14-invalfix-postfinal.sh <<'EOF_WATCH'
#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-netboot14-invalfix-pgo-build/output
log=/opt/testharness/runs/netboot14-invalfix-postfinal.log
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
for test in hyp8_net_virtio_loopback_asm hyp8_net_virtio_cache_coherence hyp8_net_virtio_dirty_coherence hyp8_net_virtio_l1line_coherence; do
  if test -f $SRC/verif/tests/custom/$test.S; then
    $GCC -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 -nostdlib -nostartfiles -T $SRC/verif/tests/custom/common/link_verilator.ld -o $IN/$test.elf $SRC/verif/tests/custom/$test.S >>$log 2>&1
    echo BUILD_RC_$test=$? >>$log
  fi
done
for test in hyp8_net_virtio_loopback_asm hyp8_net_virtio_cache_coherence hyp8_net_virtio_dirty_coherence hyp8_net_virtio_l1line_coherence; do
  out=/opt/testharness/runs/hyp8-net-netboot14-invalfix-$test/output
  mkdir -p $out; cd $out
  timeout 240 $base/model/Variane_testharness +tohost_addr=0x80001000 +debug_disable +max-cycles=5000000 +time_out=5000000 +rvfi_notrace +core_notrace $IN/$test.elf >run.log 2>&1
  rc=$?
  echo RUN_RC_$test=$rc $(date -Is) >>$log
  grep -aE 'SUCCESS|FAILED|TERMINATED|l1_acc' run.log | tail -4 >>$log
done
out=/opt/testharness/runs/hyp8-net-netboot14-invalfix-linuxboot/output
mkdir -p $out; cd $out
nohup $base/model/Variane_testharness +tohost_addr=0 +debug_disable +max-cycles=2500000000 +time_out=2500000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf >run-hyp8.log 2>&1 &
echo $! >witness.pid
echo FINAL_LINUX_PID=$(cat witness.pid) $(date -Is) >>$log
echo FINAL_DONE $(date -Is) >>$log
EOF_WATCH
chmod +x /opt/testharness/runs/netboot14-invalfix-postfinal.sh
nohup /opt/testharness/runs/netboot14-invalfix-postfinal.sh >/opt/testharness/runs/netboot14-invalfix-postfinal.nohup 2>&1 & echo POSTFINAL_PID=$!
