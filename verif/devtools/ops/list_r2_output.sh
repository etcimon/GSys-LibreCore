ls -lh /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output|tail -20
for f in /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/*uart* /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/*console*; do [ -f "$f" ] && echo ===$f && tail -25 "$f"|sed -e 's/\r//g'; done
