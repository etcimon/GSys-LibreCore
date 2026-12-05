set -eu
OUT=/opt/testharness/runs/hyp8-storamic-ab-bopt4/output
mkdir -p "$OUT"
cat > "$OUT/run_ab.sh" <<'EOS'
#!/bin/bash
set -u
OUT=/opt/testharness/runs/hyp8-storamic-ab-bopt4/output
B2I=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output
B4I=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output
FW=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf
echo waiting-build > "$OUT/state.txt"
for i in $(seq 1 240); do
  python3 - "$B4I/results.json" >/dev/null 2>&1 <<'PY' && break
import json,sys,os
p=sys.argv[1]
x=json.load(open(p))
assert x.get('status')=='build_complete' and x.get('build',{}).get('rc')==0
assert os.path.exists(os.path.join(os.path.dirname(p),'model','Variane_testharness'))
PY
  sleep 30
done
python3 - "$B4I/results.json" >/dev/null 2>&1 <<'PY' || { echo build-not-complete > "$OUT/state.txt"; exit 2; }
import json,sys,os
p=sys.argv[1]
x=json.load(open(p))
assert x.get('status')=='build_complete' and x.get('build',{}).get('rc')==0
assert os.path.exists(os.path.join(os.path.dirname(p),'model','Variane_testharness'))
PY
echo running > "$OUT/state.txt"
run_arm() {
  local arm=$1 rep=$2 model=$3
  local log="$OUT/${arm}.r${rep}.log" tm="$OUT/${arm}.r${rep}.time"
  /usr/bin/time -f 'wall=%e user=%U sys=%S maxrss=%M' -o "$tm" \
    taskset -c 5,11 env G6LC_SIM_THREADS=2 "$model" \
    +tohost_addr=0x80041730 +debug_disable +max-cycles=2000000 +time_out=2000000 \
    +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census \
    "$FW" > "$log" 2>&1
  echo $? > "$OUT/${arm}.r${rep}.rc"
}
run_arm bopt2 1 "$B2I/model/Variane_testharness"
run_arm bopt4 1 "$B4I/model/Variane_testharness"
run_arm bopt4 2 "$B4I/model/Variane_testharness"
run_arm bopt2 2 "$B2I/model/Variane_testharness"
python3 - <<'PY'
import json,re,pathlib
out=pathlib.Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output')
res={'arms':{},'exact':True}
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
for arm in ('bopt2','bopt4'):
 rows=[]
 for rep in (1,2):
  log=out/f'{arm}.r{rep}.log';tm=out/f'{arm}.r{rep}.time'
  last=None
  if log.exists():
   for ln in log.open(errors='replace'):
    m=pat.search(ln)
    if m:last=(int(m.group(1)),int(m.group(2)),m.group(3))
  timing=tm.read_text(errors='replace').strip() if tm.exists() else ''
  wall=None
  m=re.search(r'wall=([0-9.]+)',timing)
  if m:wall=float(m.group(1))
  rows.append({'rep':rep,'last':last,'time':timing,'wall':wall,'rc':int((out/f'{arm}.r{rep}.rc').read_text()) if (out/f'{arm}.r{rep}.rc').exists() else None})
 res['arms'][arm]=rows
for rep in (0,1):
 a=res['arms']['bopt2'][rep]['last'];b=res['arms']['bopt4'][rep]['last']
 res[f'rep{rep+1}Equal']=a==b
 res['exact']=res['exact'] and a==b
(out/'summary.json').write_text(json.dumps(res,indent=2))
out.joinpath('state.txt').write_text('done exact=%s\n'%res['exact'])
PY
EOS
chmod +x "$OUT/run_ab.sh"
if ! pgrep -f "$OUT/run_ab.sh" >/dev/null 2>&1; then
  nohup "$OUT/run_ab.sh" > "$OUT/run_ab.out" 2>&1 < /dev/null &
  echo $! > "$OUT/run_ab.pid"
fi
echo ab_pid=$(cat "$OUT/run_ab.pid" 2>/dev/null || echo unknown)
