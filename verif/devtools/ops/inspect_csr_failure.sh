for tag in hyp8-storamic-ckpt-boot-t1 hyp8-storamic-ckpt-cold-t1; do
 echo ===$tag===
 find /opt/testharness/runs/$tag -maxdepth 3 -type f 2>/dev/null | sed -n '1,80p'
 for f in /opt/testharness/runs/$tag/output/*.log /opt/testharness/runs/$tag/output/*/*.log; do [ -f "$f" ] && { echo ---$f; grep -n -E 'mstatus_d|csr_regfile|32784|3278|%Error' "$f" | tail -20; }; done
done
