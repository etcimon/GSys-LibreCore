for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename $f); cat "$f"; done 2>/dev/null
ps auxww | grep 'max-cycles=2000000' | grep -v grep | sed -n '1,2p'
cat /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null | tail -2
