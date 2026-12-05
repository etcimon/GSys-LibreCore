set -eu
OUT=/opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output
mkdir -p "$OUT"
cat > "$OUT/run_memtrace.sh" <<'EOS'
#!/bin/bash
set -u
OUT=/opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output
MODEL=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness
FW=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf
[ -x "$MODEL" ] || { echo model-missing; exit 2; }
taskset -c 5,11 env G6LC_SIM_THREADS=2 "$MODEL" \
  +tohost_addr=0x80041730 +debug_disable +max-cycles=100000 +time_out=100000 \
  +rvfi_notrace +core_notrace +g6lc_storamic_mem_trace \
  "$FW" > "$OUT/memtrace.log" 2>&1
echo $? > "$OUT/rc"
python3 - <<'PY'
import json,re,pathlib
p=pathlib.Path('/opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/memtrace.log')
txt=p.read_text(errors='replace') if p.exists() else ''
lines=txt.splitlines()
sto_axi=[x for x in lines if x.startswith('[sto-axi]')]
sto_mem=[x for x in lines if x.startswith('[sto-mem]')]
preload=[x for x in lines if x.startswith('[preload]')]
summary={'axiLines':len(sto_axi),'memLines':len(sto_mem),'preload':preload[-5:],'firstAxi':sto_axi[:8],'firstMem':sto_mem[:8],'lastAxi':sto_axi[-8:],'lastMem':sto_mem[-8:],'errors':[x for x in lines if '%Error' in x or 'STORAMIC_CKPT_ERROR' in x][-10:]}
pathlib.Path('/opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/summary.json').write_text(json.dumps(summary,indent=2))
print(json.dumps({k:(v if not isinstance(v,list) else len(v)) for k,v in summary.items()}))
PY
EOS
chmod +x "$OUT/run_memtrace.sh"
echo prepared
