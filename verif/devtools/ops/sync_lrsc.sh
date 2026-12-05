set -euo pipefail
cd /mnt/e/cva6
C=build-platform/workspace/build/closure-mc-zicclsmfix
R=build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_axi_lrsc.sv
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
sed -e 's/^TAG=xbarprobe/TAG=lrscfix/' -e 's#xbarprobe-mc-remote#lrscfix-mc-remote#' \
    -e '2,4c# Remote integration build of closure-mc-zicclsmfix + g6lc_axi_lrsc read-slot fix\n# (R-producing atomics counted at the AW handshake; mc_cas_lock_handoff wedge).' \
    build-platform/workspace/build/xbarprobe-mc-remote-gate.sh > build-platform/workspace/build/lrscfix-mc-remote-gate.sh
head -6 build-platform/workspace/build/lrscfix-mc-remote-gate.sh
setsid nohup bash build-platform/workspace/build/lrscfix-mc-remote-gate.sh > /dev/null 2>&1 < /dev/null &
sleep 3; pgrep -af lrscfix-mc-remote-gate | head -2
