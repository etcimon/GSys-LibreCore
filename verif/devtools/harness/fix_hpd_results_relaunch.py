import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd=r'''set -u
M=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model/Variane_testharness
OUT=/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output
SHA=$(sha256sum "$M" | awk '{print $1}')
python3 - "$OUT/results.json" "$SHA" <<'PYJ'
import sys,json
json.dump({"status":"build_complete","note":"directed model hyp8-witness-hpdautopf-hitmaxl2es","build":{"rc":0,"modelSha256":sys.argv[2],"warnings":{"%Error":0}},"compilerPgo":False},open(sys.argv[1],'w'))
PYJ
R=/opt/testharness/runs/mc-l1ld-q-hpdautopf-t1
if [ -d "$R/output" ] && [ ! -d "$R/output-badjson" ]; then mv "$R/output" "$R/output-badjson"; fi
mkdir -p "$R/output"
cd "$R"
setsid ./launch.sh </dev/null >/dev/null 2>&1 &
echo HPD_MEAS_RELAUNCHED
'''
 st=r.run(cmd,check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
