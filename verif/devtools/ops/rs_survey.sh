cd /opt/testharness/runs
echo "== sizes =="
du -sh mc-coverage-t1/output mc-coverage-t2/output mc-casdiag2-t1/output mc-l2hot-bigbudget/output hyp8-witness-zicclsmfix-bounded1m/output hyp8-witness-zicclsmfix-cycprog13/output 2>/dev/null
for t in mc-coverage-t1 mc-coverage-t2 mc-l2hot-bigbudget; do
  echo "== $t results =="
  python3 - "$t" <<'PY'
import json,sys,os,glob
t=sys.argv[1]; p=f"{t}/output/mc-directed-results.json"
if not os.path.isfile(p): print("  no results json"); sys.exit()
d=json.load(open(p)); ts=d.get("tests",{})
from collections import Counter
c=Counter()
for n,e in ts.items():
    k=e.get("state","?")+(("/"+e["oracle"]) if e.get("oracle") else "")
    c[k]+=1
print("  tally:",dict(c),"n=",len(ts))
for n,e in ts.items():
    st=e.get("state"); 
    if st=="pass": continue
    print("  %-34s %-8s kind=%-10s oracle=%-10s cyc=%s exit=%s tohost=%s bus=%s walk=%s"%(n,st,e.get("kind"),e.get("oracle"),e.get("cycles"),e.get("prog_exit",e.get("exit")),e.get("tohost_val"),e.get("bus_err"),e.get("walk_err")))
logs=sorted(glob.glob(f"{t}/output/*.log"),key=os.path.getmtime)
have={os.path.basename(l)[:-4] for l in logs}
print("  logs without verdict entry:",sorted(have-set(ts)-{"run_hyp8_mc_directed"}))
PY
done
echo "== casdiag2 =="
ls -la mc-casdiag2-t1/output/ | sed -n 1,12p
echo "== witness logs =="
for w in bounded1m cycprog13; do d=hyp8-witness-zicclsmfix-$w/output; echo "-- $w"; ls -la $d | sed -n 1,12p; done
