for tag in hyp8-net-netboot18-pcs-pgo-build hyp8-net-netboot19-scrpcs-pgo-build; do
 echo ---$tag---
 find /opt/testharness/runs/$tag/output -maxdepth 1 -type f -printf '%f %s\n' 2>/dev/null | sort | tail -25
 echo postfinal_logs
 ls /opt/testharness/runs/*netboot18*postfinal* /opt/testharness/runs/*netboot19*postfinal* 2>/dev/null | tail -10
 for f in /opt/testharness/runs/$tag/output/witness-*.log /opt/testharness/runs/$tag/output/*loopback*.log /opt/testharness/runs/$tag/output/*coherence*.log; do
   [ -f "$f" ] || continue
   echo ===$(basename $f)===
   grep -aE 'SUCCESS|FAIL|net_inv|after [0-9]+ cycles' "$f" | tail -8
 done
done
echo ---postfinal processes---
ps aux | grep -E 'netboot1[89].*postfinal|witness' | grep -v grep | tail -12
