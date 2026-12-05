echo children
pgrep -P 1374808 -a || true
for p in $(pgrep -P 1374808); do echo child=$p; pgrep -P $p -a || true; done
ps auxww | grep 'max-cycles=2000000' | grep -v grep || true
