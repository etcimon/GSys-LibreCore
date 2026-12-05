for tag in hyp8-net-netboot18-pcs-pgo-build hyp8-net-netboot19-scrpcs-pgo-build; do
 echo ---$tag---
 tail -4 /opt/testharness/runs/$tag/output/build-harness.log 2>/dev/null
 grep -a 'BUILD OK' /opt/testharness/runs/$tag/output/build-harness.log 2>/dev/null | tail -1
done
echo ---netprobe---
ps -p 2632821 -o pid,pcpu,etime,cmd 2>/dev/null
printf 'uart bytes '; wc -c /opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log 2>/dev/null
printf 'markers '; tr -d '\000' < /opt/testharness/runs/hyp8-net-netboot10-netprobe/output/run-hyp8.log 2>/dev/null | grep -aE 'random MAC|eth0|login:|panic|Oops|BUG' | tail -5
