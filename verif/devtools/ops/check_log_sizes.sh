for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-openwrtinitxrdl7-800;do ls -lh /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null;done
ls -lh /opt/testharness/tracedb/hyp8-trace.sqlite
