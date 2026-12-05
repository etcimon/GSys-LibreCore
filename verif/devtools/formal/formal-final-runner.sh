#!/usr/bin/env bash
set -u
out=/tmp/g6lc-formal-final2
rm -rf "$out"
mkdir -p "$out"
cat > "$out/tasks.txt" <<'EOF'
core/ooo/formal/g6lc_ooo_freelist.sby
core/ooo/formal/g6lc_ooo_rob.sby
core/ooo/formal/g6lc_ooo_cancel.sby
core/ooo/formal/g6lc_ooo_rename.sby
core/ooo/formal/g6lc_ooo_age.sby
corev_apu/ai_island/formal/g6lc_ai_gemm_flat.sby
core/fetch_B/formal/g6lc_fetch_align.sby
core/fetch_B/formal/g6lc_fetch_order.sby
core/fetch_B/formal/g6lc_fetch_redirect.sby
core/frontend/formal/g6lc_bp_ckpt.sby
core/fetch_B/formal/g6lc_fetch_smt.sby
core/fetch_B/formal/g6lc_fetch_geo.sby
core/fetch_B/formal/g6lc_fetch_realign.sby
core/fetch_B/formal/g6lc_fetch_iq.sby
core/fetch_B/formal/cva6_fifo_v3_order.sby
core/fetch_B/formal/g6lc_fetch_token.sby
core/fetch_B/formal/g6lc_fetch_restore.sby
EOF
: > "$out/status.txt"
fail=0
while IFS= read -r rel; do
  name=$(basename "$rel" .sby)
  dir=$(dirname "/mnt/e/cva6/$rel")
  file=$(basename "$rel")
  log="$out/$name.log"
  prefix="$out/${name}_work"
  echo "START $(date -u +%H:%M:%S) $rel" | tee -a "$out/status.txt"
  (cd "$dir" && timeout 1200s sby -f -j 8 --prefix "$prefix" "$file") >"$log" 2>&1
  rc=$?
  verdict=FAIL
  if [ "$rc" -eq 0 ] && grep -q 'DONE (PASS, rc=0)' "$log"; then verdict=PASS; fi
  echo "END $(date -u +%H:%M:%S) $rel rc=$rc $verdict" | tee -a "$out/status.txt"
  [ "$verdict" = PASS ] || fail=1
done < "$out/tasks.txt"
echo "FORMAL_FINAL fail=$fail" | tee -a "$out/status.txt"
exit "$fail"
