for t in hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800 hyp8-bootwitness-camref-canonical2500r; do
 echo ===$t
 find /opt/testharness/runs/$t/output -maxdepth 1 -type f -printf '%f %s\n' 2>/dev/null | sort | tail -20
 echo '--progress'; grep -a 'smt-progress' /opt/testharness/runs/$t/output/*.log 2>/dev/null | tail -5
 echo '--uart'; grep -a -v '^$' /opt/testharness/runs/$t/output/*uart* 2>/dev/null | tail -10
 echo '--err'; grep -a -E '%Error|panic|Oops|BUG|Run /|login:|Welcome|sh:|procd' /opt/testharness/runs/$t/output/*.log /opt/testharness/runs/$t/output/*uart* 2>/dev/null | tail -12
done
