for t in mc-lrscfix-cas-t1 mc-lrscfix-amo-t1; do
  o=/opt/testharness/runs/$t/output; echo "== $t"
  python3 - $o <<'PY'
import json,sys,os
o=sys.argv[1]; p=o+'/mc-directed-results.json'
ts=json.load(open(p))['tests'] if os.path.isfile(p) else {}
for n,e in ts.items(): print("  %-26s %-8s cycles=%s"%(n,e.get('state'),e.get('cycles')))
PY
done
L=/opt/testharness/runs/mc-lrscfix-cas-t1/output/zacas_amocas_d.log
echo "--- zacas_amocas_d final stall ---"
grep -E "^\[(l2|coh)-stall\] final" $L | grep -vE "inv\[[0-9]\] v=0" | sed -E 's/TOP\.g6lc_testharness\.i_cluster\.([a-z0-9_.]*i_l[23][a-z0-9_]*)[^ ]* /\1 /' | cut -c1-290
grep -E "xbar-a|r_owed|mc_cache|mc_hub" $L | cut -c1-330 | head -5
ps -eo etimes,args | grep -E "Variane_testharness .*tohost" | grep -v grep | sed -E 's/ \+debug_disable.*elf\// ... /' | cut -c1-140
for t in hyp8-smtt0fix-aggregate-t1; do o=/opt/testharness/runs/$t/output; echo "$t: objs=$(ls $o/model/*.o 2>/dev/null | wc -l) results=$(ls $o/results.json 2>/dev/null | wc -l)"; done
