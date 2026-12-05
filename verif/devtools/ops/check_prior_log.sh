for p in /opt/testharness/runs/hyp8-osbi-scalar-r127m/output/run-hyp8.log /opt/testharness/runs/hyp8-osbi-scalar-r127m*/output/run-hyp8.log; do [ -f "$p" ] && echo $p $(ls -lh "$p"|awk '{print $5}'); done
ls -d /opt/testharness/runs/*r127m* 2>/dev/null | head
