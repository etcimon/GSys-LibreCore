import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
cmd = r'''
for f in /opt/testharness/runs/mc-sleepgate-wake-t1/output/trace_rvfi_hart_*.dasm; do
  echo "=== $(basename $f) ==="
  cat "$f"
done
'''
r = th.Remote(th.HOST); r.start_master()
p = r.run(cmd, check=False, capture=True, timeout=30)
print(p.stdout); print(p.stderr, file=sys.stderr)
r.close()
