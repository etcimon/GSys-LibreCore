d=/opt/testharness/runs/mc-cycq2-smt-t1/output
python3 - <<'PY'
import json
d = json.load(open('/opt/testharness/runs/mc-cycq2-smt-t1/output/mc-directed-results.json'))
for n, e in d['tests'].items():
    print(f"  {n:30s} {e.get('state'):8s} cyc={e.get('cycles')} progExit={e.get('progExit')} held={e.get('heldMask')} ret={e.get('retiredMask')} tohost={e.get('tohostVal')}")
PY
echo "=== mc_smt_sibling_both_present core0 stall-census & smt-drain ==="
grep -E "SUCCESS|FAILED|mc_verdict|stall-census\] final|smt-drain\] FINAL" $d/mc_smt_sibling_both_present.log | head -25 | cut -c1-240
echo "=== compare with old passing run mc-coverage-t1 ==="
grep -E "SUCCESS|FAILED|mc_verdict|stall-census\] final|smt-drain\] FINAL" /opt/testharness/runs/mc-coverage-t1/output/mc_smt_sibling_both_present.log 2>/dev/null | head -12 | cut -c1-240
