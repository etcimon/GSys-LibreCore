set -eu
WD=/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt4-2500/output
mkdir -p "$WD"
cat > "$WD/watch_exactness.py" <<'PY'
#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import json, os, re, signal, time
from pathlib import Path
REF=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/run-hyp8.log')
CUR=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt4-2500/output/run-hyp8.log')
OUT=Path('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt4-2500/output')
WITNESS=OUT/'witness.json'
REPORT=OUT/'exactness-vs-bopt2.json'
LOG=OUT/'exactness.log'
pat=re.compile(r'\[cycprog\].*\bcyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')

def scan(p):
    out={}
    if not p.is_file(): return out
    with p.open(errors='replace') as f:
        for ln in f:
            m=pat.search(ln)
            if m: out[int(m.group(1))]=(int(m.group(2)),m.group(3))
    return out

def note(s):
    with LOG.open('a') as f: f.write(time.strftime('%F %T')+' '+s+'\n')

def kill_witness(reason):
    try:
        pid=json.loads(WITNESS.read_text()).get('pid',0)
        if pid: os.kill(int(pid),signal.SIGTERM)
    except Exception:
        pass
    note('STOP '+reason)

note('START')
last_n=0
while True:
    a=scan(REF); b=scan(CUR)
    keys=sorted(set(a)&set(b))
    mism=[(c,a[c],b[c]) for c in keys if a[c]!=b[c]]
    curmax=max(b) if b else 0
    if len(keys)!=last_n:
        note(f'overlap={len(keys)} mismatches={len(mism)} curmax={curmax}')
        last_n=len(keys)
    if mism:
        rep={'state':'mismatch','overlap':len(keys),'mismatches':mism[:20],'curMaxCycle':curmax}
        REPORT.write_text(json.dumps(rep,indent=2))
        kill_witness('exactness-mismatch')
        raise SystemExit(2)
    text=CUR.read_text(errors='replace')[-200000:] if CUR.is_file() else ''
    if '%Error' in text or 'STORAMIC_CKPT_ERROR' in text:
        rep={'state':'runtime-error','overlap':len(keys),'curMaxCycle':curmax}
        REPORT.write_text(json.dumps(rep,indent=2))
        kill_witness('runtime-error')
        raise SystemExit(3)
    if curmax>=20000000:
        rep={'state':'exact-through-20m','overlap':len(keys),'curMaxCycle':curmax}
        REPORT.write_text(json.dumps(rep,indent=2))
        note('PASS exact-through-20m')
        raise SystemExit(0)
    if CUR.is_file() and not WITNESS.is_file():
        note('log exists without witness metadata; continuing')
    time.sleep(60)
PY
chmod +x "$WD/watch_exactness.py"
if ! pgrep -f "$WD/watch_exactness.py" >/dev/null 2>&1; then
  nohup python3 "$WD/watch_exactness.py" > "$WD/watch_exactness.out" 2>&1 < /dev/null &
  echo $! > "$WD/watch_exactness.pid"
fi
echo exactwatch_pid=$(cat "$WD/watch_exactness.pid" 2>/dev/null || echo unknown)
