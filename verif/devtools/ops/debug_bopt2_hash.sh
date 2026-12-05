D=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/data/closure-poshead-storamic
sha256sum "$D/verif/regress/remote/hyp8/hyp8-build-harness.sh" 2>/dev/null || echo missing-file
python3 - <<'PY'
import json
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/data/closure-poshead-storamic/manifest.json'
try:
 m=json.load(open(p));print('manifest-entry',m['files'].get('verif/regress/remote/hyp8/hyp8-build-harness.sh'))
except Exception as e: print(e)
PY
ls -l "$D/verif/regress/remote/hyp8/hyp8-build-harness.sh" "$D/manifest.json" 2>/dev/null || true
