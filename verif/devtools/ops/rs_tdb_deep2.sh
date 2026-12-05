DB=/opt/testharness/tracedb/hyp8-trace.sqlite
ING=/opt/testharness/tracedb/ingest.py

echo "=== 1. Ingest the 5 remaining un-ingested tags ==="
python3 "$ING" --db "$DB" mc-hartcensus-fast mc-hartcensus1 mc-shootdown-mc1 mc-smode-par-dbg mc-smode-par-mc1 2>&1 | grep -E "^\s+[+=]|^db:"

echo "=== 2. Check full context of assert.g6lc_tlb, assert.load_unit, wbuf.drop, axi.r.untagged, hang.fu2.op62 ==="
for p in \
  /opt/testharness/runs/hyp8-osbi-scalar-r129b-mmustaged-diag2/output/run-hyp8.log \
  /opt/testharness/runs/hyp8-osbi-scalar-r129-deep/output/run-hyp8.log \
  /opt/testharness/runs/hyp8-osbi-scalar-r131/output/run-hyp8.log \
  /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/run-hyp8.log; do
  [ -f "$p" ] || continue
  echo "--- $(basename $(dirname $(dirname $p))) ---"
  grep -n -B2 -A4 "Assertion failed\|L1 obligation dropped\|hang\] cyc=396954" "$p" 2>/dev/null | head -25 | cut -c1-240
done

echo "=== 3. Check logs of the never-passed directed tests (tail + hang + rob) ==="
for p in \
  /opt/testharness/runs/mc-coverage-t1/output/mc_shared_line_resident.log \
  /opt/testharness/runs/mc-coverage-t1/output/mc_l2_write_read.log \
  /opt/testharness/runs/mc-coverage-t1/output/mc_two_inval_backpressure.log \
  /opt/testharness/runs/mc-coverage-t1/output/mc_store_load_new_line.log \
  /opt/testharness/runs/mc-coverage-t2/output/mc_branchy.log \
  /opt/testharness/runs/mc-coverage-t2/output/mc_chase.log \
  /opt/testharness/runs/mc-coverage-t2/output/mc_csr_prologue.log \
  /opt/testharness/runs/mc-coverage-t2/output/mini_csr_pmp_probe.log \
  /opt/testharness/runs/mc-smode-tlb-t1/output/mc_smode_parallel.log \
  /opt/testharness/runs/mc-smode-par-mc1/output/mc_smode_parallel.log; do
  [ -f "$p" ] || continue
  echo "--- $(basename $(dirname $(dirname $p)))/$(basename $p) (lines=$(wc -l < $p)) ---"
  grep -E "SUCCESS|FAILED|mc_verdict|SB head|Assertion|stall-census\] final.*hart=0|\[ptw-err\]" "$p" | head -6 | cut -c1-220
  tail -3 "$p" | cut -c1-200
done
