sleep 120
date -u +%FT%TZ
for f in /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time; do echo ===$(basename $f); cat "$f"; done 2>/dev/null
ps auxww | grep 'max-cycles=2000000' | grep -v grep | sed -n '1,4p'
echo state $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
