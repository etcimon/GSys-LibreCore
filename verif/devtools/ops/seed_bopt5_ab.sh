set -eu
OUT=/opt/testharness/runs/hyp8-storamic-ab-bopt5/output
mkdir -p "$OUT"
cat > "$OUT/run_ab.sh" <<'EOS'
#!/bin/bash
set -u
OUT=/opt/testharness/runs/hyp8-storamic-ab-bopt5/output
B5I=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output
FW=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf
echo waiting-build > "$OUT/state.txt"
for i in $(seq 1 240); do
  python3 - "$B5I/results.json" >/dev/null 2>&1 <<'PY' && break
import json,sys,os
p=sys.argv[1]
x=json.load(open(p))
assert x.get('status')=='build_complete' and x.get('build',{}).get('rc')==0
assert os.path.exists(os.path.join(os.path.dirname(p),'model','Variane_testharness'))
PY
  sleep 30
done
python3 - "$B5I/results.json" >/dev/null 2>&1 <<'PY' || { echo build-not-complete > "$OUT/state.txt"; exit 2; }
import json,sys,os
p=sys.argv[1]
x=json.load(open(p))
assert x.get('status')=='build_complete' and x.get('build',{}).get('rc')==0
assert os.path.exists(os.path.join(os.path.dirname(p),'model','Variane_testharness'))
PY
echo running > "$OUT/state.txt"
/usr/bin/time -f 'wall=%e user=%U sys=%S maxrss=%M' -o "$OUT/bopt5.r1.time" \
  taskset -c 5,11 env G6LC_SIM_THREADS=2 "$B5I/model/Variane_testharness" \
  +tohost_addr=0x80041730 +debug_disable +max-cycles=2000000 +time_out=2000000 \
  +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census \
  "$FW" > "$OUT/bopt5.r1.log" 2>&1
echo $? > "$OUT/bopt5.r1.rc"
python3 - <<'PY'
import json,re,pathlib
out=pathlib.Path('/opt/testharness/runs/hyp8-storamic-ab-bopt5/output')
ref=pathlib.Path('/opt/testharness/runs/hyp8-storamic-ab-bopt4/output/bopt2.r1.log')
cur=out/'bopt5.r1.log'
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
def scan(p):
 d={}
 if p.exists():
  for ln in p.open(errors='replace'):
   m=pat.search(ln)
   if m:d[int(m.group(1))]=(int(m.group(2)),m.group(3))
 return d
a=scan(ref);b=scan(cur);keys=sorted(set(a)&set(b));mis=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
time=(out/'bopt5.r1.time').read_text(errors='replace') if (out/'bopt5.r1.time').exists() else ''
m=re.search(r'wall=([0-9.]+)',time);wall=float(m.group(1)) if m else None
res={'overlap':len(keys),'mismatches':len(mis),'maxOverlap':max(keys) if keys else 0,'firstMismatches':mis[:5], 'bopt5Wall':wall,'bopt2ReferenceWall':325.87,'ratioVsBopt2':(wall/325.87 if wall else None),'time':time}
(out/'summary.json').write_text(json.dumps(res,indent=2))
out.joinpath('state.txt').write_text('done exact=%s wall=%s\n'%(not mis,wall))
PY
EOS
chmod +x "$OUT/run_ab.sh"
if ! pgrep -f "$OUT/run_ab.sh" >/dev/null 2>&1; then
  nohup "$OUT/run_ab.sh" > "$OUT/run_ab.out" 2>&1 < /dev/null &
  echo $! > "$OUT/run_ab.pid"
fi
echo bopt5_ab_pid=$(cat "$OUT/run_ab.pid" 2>/dev/null || echo unknown)
