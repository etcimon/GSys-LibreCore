date -u +%FT%TZ
echo positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; tail -6 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | sed '/^$/d' | tail -3; done
echo errors
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo -n "$t "; grep -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_ERROR|\*\*\* FAILED' /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -1 || echo none; done
echo processes
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do python3 - "$t" <<'PY' 2>/dev/null
import json,sys,os
p='/opt/testharness/runs/'+sys.argv[1]+'/output/witness.json'
try:
 w=json.load(open(p));pid=w['pid'];alive=os.path.exists('/proc/'+str(pid));aff='?'
 if alive: aff=open('/proc/'+str(pid)+'/status').read()
 print(sys.argv[1],pid,'alive' if alive else 'dead')
except Exception as e: print(sys.argv[1],'no-witness')
PY
done
echo auto
ps auxww | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || echo automation-none
