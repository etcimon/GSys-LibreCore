set -euo pipefail
cd /mnt/e/cva6
C=build-platform/workspace/build/closure-mc-zicclsmfix
R=build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/wt_dcache_missunit.sv
test -f "$C/$R"
cp "$R" "$C/$R"
python3 - "$C" "$R" <<'PY'
import json, hashlib, sys
c, r = sys.argv[1], sys.argv[2]
m = json.load(open(f'{c}/manifest.json'))
old = m['files'][r]
new = hashlib.sha256(open(f'{c}/{r}','rb').read()).hexdigest()
m['files'][r] = new
json.dump(m, open(f'{c}/manifest.json','w'), indent=2)
print('manifest', r.split('/')[-1], old[:16], '->', new[:16])
PY
grep -n "cas_amo_sel) begin" "$C/$R"
for f in core/smt/g6lc_thread_select.sv cache_subsystem/x; do :; done
sed -e 's/^TAG=smtt0fix/TAG=casack/' -e 's#smtt0fix-mc-remote#casack-mc-remote#' \
    -e '3c# + g6lc_thread_select bounded `li t0` deferral + wt_dcache_missunit AMOCAS.D miss-ack mask.' \
    build-platform/workspace/build/smtt0fix-mc-remote-gate.sh > build-platform/workspace/build/casack-mc-remote-gate.sh
setsid nohup bash build-platform/workspace/build/casack-mc-remote-gate.sh > /dev/null 2>&1 < /dev/null &
sleep 2; pgrep -af "mc-remote-gate" | cut -c1-90
