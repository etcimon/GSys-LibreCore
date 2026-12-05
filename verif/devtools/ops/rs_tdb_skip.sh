for t in mc-hartcensus-fast mc-hartcensus1 mc-shootdown-mc1 mc-smode-par-dbg mc-smode-par-mc1; do
  echo "== $t =="
  ls -la /opt/testharness/runs/$t/output | head -12
  head -25 /opt/testharness/runs/$t/output/mc-directed-results.json 2>/dev/null
done
