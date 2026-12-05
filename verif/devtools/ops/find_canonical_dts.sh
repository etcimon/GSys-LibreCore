grep -R -l -F 'uio_pdrv_genirq.of_id=g6lc,ai-matrix' /opt/testharness/smt2pkg/lean /opt/testharness/smt2pkg/software 2>/dev/null | head -20
for f in $(grep -R -l -F 'uio_pdrv_genirq.of_id=g6lc,ai-matrix' /opt/testharness/smt2pkg/lean 2>/dev/null | head -3); do echo ===$f; grep -n -A10 -B2 -E 'reserved-memory|memory@' "$f" | head -80; done
