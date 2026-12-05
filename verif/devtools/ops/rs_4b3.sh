for t in mc-casack2-l3-t1 mc-casack2-l2hot-t1; do f=$(ls /opt/testharness/runs/$t/output/*.log 2>/dev/null | grep -v gcc | head -1); echo "== $t"; grep -E "^\[cycprog\].*gen_core\[0\]" $f | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -3; grep -E "mc_cache|SUCCESS|FAILED|\[hang\] cyc|stall\]" $f | head -3 | cut -c1-200; done
L=/opt/testharness/runs/hyp8-bootprobe-casack2-t1/output/run-hyp8.log
grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -3; grep -aE "OpenSBI|Platform Name|Boot HART" $L | head -3
