L=/opt/testharness/runs/hyp8-bootprobe-casack2-t1/output/run-hyp8.log
ls -la $L 2>&1 | cut -c1-120
grep -E "^\[cycprog\]" $L | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -4
for t in mc-casack2-l3-t1 mc-casack2-l2hot-t1; do f=$(ls /opt/testharness/runs/$t/output/*.log 2>/dev/null | grep -v gcc | head -1); echo "== $t $(basename $f 2>/dev/null)"; grep -E "^\[cycprog\]" $f 2>/dev/null | tail -2 | cut -c1-160; done
uptime
