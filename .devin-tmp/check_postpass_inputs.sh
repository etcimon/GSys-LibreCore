for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800; do echo ===$t; ls -l /opt/testharness/runs/$t/output/witness.json 2>&1; cat /opt/testharness/runs/$t/output/witness.json 2>/dev/null; done
echo watcherlog; cat /opt/testharness/runs/postpass-capacity-watch.log 2>/dev/null | tail -20
echo imcrproc; ps -o pid,stat,psr,pcpu,etime,cmd -p 1904683 2>/dev/null
