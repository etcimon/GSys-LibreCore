d=/opt/testharness/runs/mc-coverage-t1/output
for t in mc_l3_stride_scan mc_l2_write_read mc_two_inval_backpressure mc_shared_line_resident; do f=$d/$t.log; echo "== $t lines=$(wc -l <$f) mtime=$(stat -c %y $f|cut -c1-19) start=$(stat -c %w $f|cut -c1-19)"; tail -2 $f | cut -c1-160; done
python3 -c "
import json;d=json.load(open('$d/mc-directed-results.json'))['tests']
for t in ['mc_l3_stride_scan','mc_l2_write_read','mc_two_inval_backpressure','mc_shared_line_resident']: e=d.get(t,{}); print(t,e.get('state'),e.get('kind'),e.get('cycles'),e.get('wallSec'),e.get('timeout'))
"
grep -n "timeout\|TIMEOUT\|wall" /opt/testharness/runs/mc-coverage-t1/scripts/run_hyp8_mc_directed.py | head -12
