R=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxsstc12-800/output
ls -l "$R" 2>/dev/null|head
echo pos;grep '\[cycprog\]' "$R/run-hyp8.log" 2>/dev/null|tail -2
echo tail;tail -30 "$R/uart.txt" 2>/dev/null
echo verdict;cat "$R/results.json" 2>/dev/null|tail -30
