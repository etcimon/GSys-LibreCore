import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
cmd = r'''
ls -la /opt/testharness/runs/mc-sleepgate-wake-t1/output/
echo "=== LOG HEAD/TAIL ==="
head -40 /opt/testharness/runs/mc-sleepgate-wake-t1/output/mc_sleep_gate_wake.log 2>/dev/null || true
echo "=== LOG TAIL ==="
tail -60 /opt/testharness/runs/mc-sleepgate-wake-t1/output/mc_sleep_gate_wake.log 2>/dev/null || true
echo "=== TOHOST SYMBOL ==="
nm /opt/testharness/runs/mc-sleepgate-wake-t1/output/elf/mc_sleep_gate_wake.elf 2>/dev/null | grep -E "tohost|flag|_start|hart" || true
echo "=== RVFI LAST LINES PER HART ==="
for f in /opt/testharness/runs/mc-sleepgate-wake-t1/output/mc_sleep_gate_wake/trace_rvfi_hart_*.dasm; do
  [ -f "$f" ] || continue
  echo "--- $(basename $f) ($(wc -l < $f) lines) ---"
  tail -8 "$f"
done
'''
r = th.Remote(th.HOST); r.start_master()
p = r.run(cmd, check=False, capture=True, timeout=45)
print(p.stdout); print(p.stderr, file=sys.stderr)
r.close()
