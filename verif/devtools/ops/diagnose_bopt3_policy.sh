set -eu
S=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/source/verif/regress/remote
M=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model
P=$S/hyp8/policies/hyp8_mc_perf.lua
T=$S/g6lc_hyp8_tuning_diag.py
cp $S/g6lc_hyp8_tuning.py $T
python3 - <<'PY'
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/source/verif/regress/remote/g6lc_hyp8_tuning_diag.py'
s=open(p).read()
old='        if any(not totals[op] for _, _, op in policy):\n            raise UnsupportedLayout("no matches for a requested transform")'
new='        if any(not totals[op] for _, _, op in policy):\n            print("ZERO_OPS", sorted({op for _, _, op in policy if not totals[op]}), file=sys.stderr)\n            print("TOTALS", dict(totals), file=sys.stderr)\n            print("POLICY", policy, file=sys.stderr)\n            raise UnsupportedLayout("no matches for a requested transform")'
assert old in s
open(p,'w').write(s.replace(old,new))
PY
cd $S
PYTHONPATH=$S python3 $T $M --plugin $P 2>&1 | head -80 || true
rm -rf $M/hyp8-packed-tiled; rm -f $T
