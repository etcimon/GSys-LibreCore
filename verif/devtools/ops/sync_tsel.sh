set -euo pipefail
cd /mnt/e/cva6
tail -3 build-platform/workspace/build/lrscfix-mc-remote/lrscfix.aggregate.log | cut -c1-200
st=$(timeout 60 python3 verif/regress/remote/testharness_proxy.py shell --allow-overlap "cd /opt/testharness/runs/hyp8-lrscfix-aggregate-t1 && sha256sum data/*/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_axi_lrsc.sv output/source/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_axi_lrsc.sv 2>/dev/null | cut -c1-16,65-; ls output | tr '\n' ' '; grep -c '%Error' output/lint-scalar.log output/lint-smt2.log 2>/dev/null; ls output/model 2>/dev/null | wc -l" 2>&1 | grep -v th-proxy)
echo "$st"
echo "$st" | grep -q "^0b4cab9ae2d65dd9" || { echo "remote lrscfix copy not confirmed - not touching closure"; exit 3; }
C=build-platform/workspace/build/closure-mc-zicclsmfix
R=build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/smt/g6lc_thread_select.sv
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
sed -e 's/^TAG=lrscfix/TAG=smtt0fix/' -e 's#lrscfix-mc-remote#smtt0fix-mc-remote#' \
    -e '3c# (R-producing atomics counted at the AW handshake) + g6lc_thread_select bounded `li t0` deferral.' \
    build-platform/workspace/build/lrscfix-mc-remote-gate.sh > build-platform/workspace/build/smtt0fix-mc-remote-gate.sh
setsid nohup bash build-platform/workspace/build/smtt0fix-mc-remote-gate.sh > /dev/null 2>&1 < /dev/null &
sleep 2; pgrep -af "mc-remote-gate" | cut -c1-90
