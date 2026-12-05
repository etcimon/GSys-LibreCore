for t in mc-lrscfix-cas-t1 mc-lrscfix-amo-t1; do
  o=/opt/testharness/runs/$t/output; echo "== $t"
  python3 - $o <<'PY'
import json,sys,os,glob,re
o=sys.argv[1]; p=o+'/mc-directed-results.json'
ts=json.load(open(p))['tests'] if os.path.isfile(p) else {}
for n,e in ts.items(): print("  %-26s %-8s cycles=%s progExit=%s bus=%s merr=%s"%(n,e.get('state'),e.get('cycles'),e.get('prog_exit'),e.get('bus_err'),e.get('model_err')))
for l in sorted(glob.glob(o+'/*.log'), key=os.path.getmtime)[-1:]:
    if l.endswith('.gcc.log') or 'run_hyp8' in l: continue
    t=open(l,errors='replace').read()
    m=re.findall(r'\[hang\] cyc=(\d+)',t); print("  in-flight:",os.path.basename(l),"bytes",len(t),"hang dumps",len(m), m[-1:] , "assert", len(re.findall(r'%Error',t)))
PY
done
ps -eo etimes,pcpu,args | grep -E "Variane_testharness .*tohost" | grep -v grep | sed -E 's/ \+debug_disable.*elf\// ... /' | cut -c1-150
