set -eu
OUT=/opt/testharness/runs/hyp8-storamic-memtrace-bopt5/output
mkdir -p "$OUT"
cat > "$OUT/run_memtrace.sh" <<'EOS'
#!/bin/bash
set -u
OUT=/opt/testharness/runs/hyp8-storamic-memtrace-bopt5/output
AB=/opt/testharness/runs/hyp8-storamic-ab-bopt5/output/state.txt
MODEL=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/Variane_testharness
FW=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf
echo waiting-ab > "$OUT/state.txt"
for i in $(seq 1 240); do
  grep -q '^done' "$AB" 2>/dev/null && break
  sleep 30
done
grep -q '^done' "$AB" 2>/dev/null || { echo ab-timeout > "$OUT/state.txt"; exit 2; }
[ -x "$MODEL" ] || { echo model-missing > "$OUT/state.txt"; exit 2; }
echo running > "$OUT/state.txt"
taskset -c 5,11 env G6LC_SIM_THREADS=2 "$MODEL" \
  +tohost_addr=0x80041730 +debug_disable +max-cycles=100000 +time_out=100000 \
  +rvfi_notrace +core_notrace +g6lc_storamic_mem_trace \
  "$FW" > "$OUT/memtrace.log" 2>&1
echo $? > "$OUT/rc"
python3 - <<'PY'
import json,pathlib
out=pathlib.Path('/opt/testharness/runs/hyp8-storamic-memtrace-bopt5/output')
p=out/'memtrace.log';txt=p.read_text(errors='replace') if p.exists() else ''
lines=txt.splitlines()
def pf(x):return [z for z in lines if z.startswith(x)]
summary={'axiLines':len(pf('[sto-axi]')),'outerMemLines':len(pf('[sto-mem]')),'ckptMemLines':len(pf('[sto-ckpt-mem]')),'preload':pf('[preload]')[-5:],'firstAxi':pf('[sto-axi]')[:8],'firstCkptMem':pf('[sto-ckpt-mem]')[:10],'lastCkptMem':pf('[sto-ckpt-mem]')[-10:],'errors':[x for x in lines if '%Error' in x or 'STORAMIC_CKPT_ERROR' in x][-10:]}
(out/'summary.json').write_text(json.dumps(summary,indent=2))
(out/'state.txt').write_text('done axi=%d ckptmem=%d errors=%d\n'%(summary['axiLines'],summary['ckptMemLines'],len(summary['errors'])))
print(json.dumps({k:(v if not isinstance(v,list) else len(v)) for k,v in summary.items()}))
PY
EOS
chmod +x "$OUT/run_memtrace.sh"
if ! pgrep -f "$OUT/run_memtrace.sh" >/dev/null 2>&1; then nohup "$OUT/run_memtrace.sh" > "$OUT/run_memtrace.out" 2>&1 < /dev/null & echo $! > "$OUT/run_memtrace.pid"; fi
echo memtrace_bopt5_pid=$(cat "$OUT/run_memtrace.pid")
