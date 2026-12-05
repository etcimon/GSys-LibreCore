ls -lh /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output | sed -n '1,100p'
for f in /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/*uart* /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/*serial* /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/*console*; do [ -f "$f" ] && { echo ===$f; tail -50 "$f"; }; done
