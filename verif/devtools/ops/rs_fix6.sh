for t in mc-lrscfix-cas-t1 mc-lrscfix-amo-t1 mc-smtt0fix-smt-t1 mc-smtt0fix-wall-t1 mc-smtt0fix-wall-t2; do
  o=/opt/testharness/runs/$t/output; echo "== $t"
  python3 - $o <<'PY'
import json,sys,os
o=sys.argv[1]; p=o+'/mc-directed-results.json'
ts=json.load(open(p))['tests'] if os.path.isfile(p) else {}
for n,e in ts.items(): print("  %-28s %-8s cycles=%s%s"%(n,e.get('state'),e.get('cycles'),(' oracle='+e['oracle']) if e.get('oracle') else ''))
PY
done
L=/opt/testharness/runs/hyp8-bootprobe-smtt0fix-t1/output/run-hyp8.log
echo "== boot probe (smtt0fix) core0"; grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | paste - - | tail -4
uptime | sed 's/.*load/load/'
