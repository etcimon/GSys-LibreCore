date +%s
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtblshzmini64-500 hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/sim.log 2>/dev/null | tail -1; done
