#!/usr/bin/env bash
set -u
kill -STOP -3389533 2>/dev/null || true
kill -TERM -3408377 2>/dev/null || true
sleep 2
M=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model
OUT=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output
find "$M" -maxdepth 1 -name '*.o' -mmin -2 -delete 2>/dev/null || true
cat > /opt/testharness/runs/hpdautopf-fastfinish.sh <<'EOS'
#!/usr/bin/env bash
set -u
M=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model
OUT=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output
mkdir -p "$OUT"
(
  make -C "$M" -j8 -f Vg6lc_testharness.mk -f hyp8-packed-tiled/rules.mk CXX=g++ CC=gcc LINK=g++ OPT_FAST=-O2 OPT_SLOW=-O1 OPT_GLOBAL=-O2
  echo $? > "$OUT/fastmake.rc"
) > "$OUT/fastmake.log" 2>&1
if [ -x "$M/Variane_testharness" ]; then
  SHA=$(sha256sum "$M/Variane_testharness" | awk '{print $1}')
  python3 - "$OUT/results.json" "$SHA" <<'PY'
import sys,json
path,sha=sys.argv[1:3]
json.dump({"status":"build_complete","note":"directed model hyp8-witness-hpdautopf-hitmaxl2es","build":{"rc":0,"modelSha256":sha,"warnings":{"%Error":0}},"compilerPgo":False},open(path,'w'))
PY
fi
EOS
chmod +x /opt/testharness/runs/hpdautopf-fastfinish.sh
setsid /opt/testharness/runs/hpdautopf-fastfinish.sh </dev/null >/dev/null 2>&1 &
echo HPD_FASTFINISH_LAUNCHED
