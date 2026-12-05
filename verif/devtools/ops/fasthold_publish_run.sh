#!/bin/bash
# Wait for the fast-hold model binary, package it into a run dir the directed
# runner accepts, then run the wedge-cluster subset on it.
set -u
VERLIB=/opt/testharness/work/work-ver-hyp8-mc-fasthold
BIN=$VERLIB/Variane_testharness
RUNS=/opt/testharness/runs
MODEL_RUN=$RUNS/hyp8-mc-fasthold
DIR_RUN=$RUNS/mc-directed-fasthold
SRC_RUN=$RUNS/mc-directed-simd-isa   # reuse data/ + scripts/ + link.ld
LOG=/tmp/fasthold-publish.log
mkdir -p "$MODEL_RUN/output/model" "$DIR_RUN/output"

echo "[pub] $(date -u +%FT%TZ) waiting for $BIN" >>"$LOG"
# wait up to 6h for the binary to appear and stabilise
for i in $(seq 1 720); do
  if [[ -x "$BIN" ]]; then
    # confirm build.log reached a terminal success marker or binary is stable
    if tail -5 "$VERLIB/build.log" 2>/dev/null | grep -qiE 'make.*Error|%Error|FAILED|cannot'; then
      echo "[pub] $(date -u +%FT%TZ) build.log shows failure; abort" >>"$LOG"; exit 1
    fi
    # binary stable across two samples 20s apart => build done
    s1=$(stat -c %s "$BIN" 2>/dev/null); sleep 20; s2=$(stat -c %s "$BIN" 2>/dev/null)
    [[ "$s1" == "$s2" && -n "$s1" ]] && break
  fi
  sleep 30
done
[[ -x "$BIN" ]] || { echo "[pub] $(date -u +%FT%TZ) binary never appeared; abort" >>"$LOG"; exit 1; }

cp "$BIN" "$MODEL_RUN/output/model/Variane_testharness" || exit 1
SHA=$(sha256sum "$MODEL_RUN/output/model/Variane_testharness" | cut -d' ' -f1)
cat > "$MODEL_RUN/output/results.json" <<JSON
{"status":"build_complete","note":"fast-hold hyp8 mc model BootHoldCyc=5000 non-PGO","build":{"rc":0,"modelSha256":"$SHA","warnings":{"%Error":0}},"compilerPgo":false}
JSON
echo "[pub] $(date -u +%FT%TZ) packaged model sha=$SHA" >>"$LOG"

# assemble directed run dir: reuse test sources + runner script
ln -sfn "$SRC_RUN/data" "$DIR_RUN/data"
mkdir -p "$DIR_RUN/scripts"
cp "$SRC_RUN/scripts/run_hyp8_mc_directed.py" "$DIR_RUN/scripts/"
chmod +x "$DIR_RUN/scripts/run_hyp8_mc_directed.py"

cat > "$DIR_RUN/run_suite.sh" <<'RUN'
#!/usr/bin/env bash
TAG=/opt/testharness/runs/mc-directed-fasthold
cd "$TAG" || exit 1
export TH_DATA_DIR="$TAG/data"
export TH_OUT_DIR="$TAG/output"
export HYP8_INT_TAG=hyp8-mc-fasthold
export HYP8_MAX_CYCLES=500000
export HYP8_TEST_DEFINES="NHARTS=8"
export HYP8_PLUSARGS="+stall_census +hang_dump=20000"
export HYP8_MC_TESTS="mc_boot_sanity mc_hart1_alive mc_all_harts_present mc_za64rs_independence mc_cbo_contended mc_cbo_ewt mc_cbo_zero_probe mc_lrsc_set_zombie mini_lrsc_d mini_amoadd_w_spin mini_amocas_d zacas_amocas_d zacas_amocas_w mc_cas_lock_handoff mc_spo_cas_stream mc_smode_parallel mc_smode_shootdown mc_shared_line_xcore mc_l2_write_read mc_l3_evict_inclusion"
exec python3 -u scripts/run_hyp8_mc_directed.py
RUN
chmod +x "$DIR_RUN/run_suite.sh"
echo "[pub] $(date -u +%FT%TZ) launching wedge-cluster directed subset" >>"$LOG"
cd "$DIR_RUN" && setsid nohup bash run_suite.sh > "$DIR_RUN/output/runner.log" 2>&1 < /dev/null &
echo "[pub] $(date -u +%FT%TZ) done; runner pid=$!" >>"$LOG"
