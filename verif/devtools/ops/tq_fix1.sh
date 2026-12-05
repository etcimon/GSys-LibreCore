cd /mnt/e/cva6
tail -5 build-platform/workspace/build/fixval-hyp8-lrscfix-aggregate-t1.log | cut -c1-200
for t in mc-lrscfix-cas-t1 mc-lrscfix-amo-t1; do
  f=/home/etcim/cva6-remote-runs/$t/mc-directed-results.json
  [ -f $f ] && python3 - $f <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
for n,e in d['tests'].items(): print("  %-26s %-8s cycles=%s progExit=%s bus=%s model_err=%s"%(n,e.get('state'),e.get('cycles'),e.get('prog_exit'),e.get('bus_err'),e.get('model_err')))
PY
done
