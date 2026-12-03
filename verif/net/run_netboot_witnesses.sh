#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Compile and run the durable bare-metal virtio-net witness set against a
# completed remote hyp8 network model. This script is normally executed on the
# testharness host by run_netboot_regression.sh, but it is also useful there
# directly for a witness-only rerun.
#
# Environment:
#   TAG               required remote build tag
#   BASE              default /opt/testharness/runs/$TAG/output
#   TESTS             whitespace-separated witness names (positive default)
#   EXPECT_FAIL_TESTS whitespace-separated witnesses that must fail (default empty)
#   WAIT_SECONDS      model wait cap, default 7200
#   TIMEOUT_SECONDS   per-witness wall timeout, default 240
#   MAX_CYCLES        per-witness simulation cap, default 5000000
set -u

TAG=${TAG:?set TAG to the remote build tag}
BASE=${BASE:-/opt/testharness/runs/$TAG/output}
LOG=${LOG:-/opt/testharness/runs/${TAG}-witnesses.log}
TESTS=${TESTS:-hyp8_f14_store_offset hyp8_net_virtio_mmio hyp8_net_virtio_payload_coherence hyp8_net_virtio_txcsum_loopback hyp8_net_virtio_loopback_asm hyp8_net_virtio_cache_coherence hyp8_net_virtio_dirty_coherence hyp8_net_virtio_l1line_coherence hyp8_net_virtio_perf8_loopback hyp8_net_virtio_perf32_loopback}
EXPECT_FAIL_TESTS=${EXPECT_FAIL_TESTS:-}
WAIT_SECONDS=${WAIT_SECONDS:-7200}
TIMEOUT_SECONDS=${TIMEOUT_SECONDS:-240}
MAX_CYCLES=${MAX_CYCLES:-5000000}
GCC=${RISCV_GCC:-/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc}

say() { echo "$@" | tee -a "$LOG"; }

say NET_WITNESS_WATCH_START $(date -Is) tag=$TAG
ready=0
elapsed=0
while (( elapsed < WAIT_SECONDS )); do
  if grep -aq 'BUILD OK' "$BASE/build-harness.log" 2>/dev/null && test -x "$BASE/model/Variane_testharness"; then
    ready=1
    break
  fi
  sleep 10
  elapsed=$((elapsed + 10))
done
if (( !ready )); then
  say NO_FINAL_MODEL $(date -Is) tag=$TAG
  exit 1
fi
say FINAL_MODEL_READY $(date -Is) tag=$TAG

SRC=$BASE/source
IN=$BASE/inputs
mkdir -p "$IN"
build_fail=0
for test in $TESTS; do
  src=$SRC/verif/tests/custom/$test.S
  if [[ ! -f $src ]]; then
    say BUILD_MISSING_$test $(date -Is)
    build_fail=1
    continue
  fi
  "$GCC" -march=rv64imafdc_zicsr_zifencei -mabi=lp64d -mcmodel=medany -O2 \
    -nostdlib -nostartfiles -T "$SRC/verif/tests/custom/common/link_verilator.ld" \
    -o "$IN/$test.elf" "$src" >>"$LOG" 2>&1
  rc=$?
  say BUILD_RC_$test=$rc $(date -Is)
  if (( rc != 0 )); then build_fail=1; fi
done
if (( build_fail )); then
  say WITNESS_BUILD_FAILED $(date -Is) tag=$TAG
  exit 1
fi

failures=0
for test in $TESTS; do
  out=/opt/testharness/runs/${TAG}-witness-$test/output
  mkdir -p "$out"
  (
    cd "$out" || exit 1
    timeout "$TIMEOUT_SECONDS" "$BASE/model/Variane_testharness" \
      +tohost_addr=0x80001000 +debug_disable +max-cycles="$MAX_CYCLES" \
      +time_out="$MAX_CYCLES" +rvfi_notrace +core_notrace \
      "$IN/$test.elf" >run.log 2>&1
  )
  rc=$?
  pass=0
  if (( rc == 0 )) && grep -aq '\*\*\* SUCCESS \*\*\*' "$out/run.log"; then
    pass=1
  fi
  expected_fail=0
  for negative in $EXPECT_FAIL_TESTS; do
    if [[ $negative == "$test" ]]; then expected_fail=1; fi
  done
  if (( expected_fail )); then
    if (( rc != 0 )) && grep -aq '\*\*\* FAILED \*\*\*' "$out/run.log"; then
      verdict=EXPECTED_FAIL
    else
      verdict=UNEXPECTED_PASS_OR_TIMEOUT
      failures=$((failures + 1))
    fi
  elif (( pass )); then
    verdict=PASS
  else
    verdict=FAIL
    failures=$((failures + 1))
  fi
  say RUN_RC_$test=$rc verdict=$verdict $(date -Is)
  grep -aE 'SUCCESS|FAILED|TERMINATED|net_inv_|l1_acc' "$out/run.log" | tail -4 >>"$LOG" 2>&1
done

if (( failures )); then
  say WITNESS_FAILED count=$failures $(date -Is) tag=$TAG
  exit 1
fi
say WITNESS_PASS $(date -Is) tag=$TAG
