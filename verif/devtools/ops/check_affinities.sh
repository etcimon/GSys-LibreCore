for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do python3 - "$t" <<'PY'
import json,sys,subprocess,os
try:
 w=json.load(open('/opt/testharness/runs/'+sys.argv[1]+'/output/witness.json'));pid=str(w['pid'])
 print(sys.argv[1],pid,subprocess.check_output(['taskset','-pc',pid],text=True).strip())
except Exception as e: print(sys.argv[1],e)
PY
done
echo loads
ps -o pid,psr,%cpu,etime,args -p 216539,1342810,1434616 2>/dev/null
