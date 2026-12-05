echo dirs
find /opt/testharness/runs -maxdepth 2 -type d -name 'hyp8-storamic*' 2>/dev/null | sort | head -80
echo files
for d in $(find /opt/testharness/runs -maxdepth 2 -type d -name 'hyp8-storamic*' 2>/dev/null | sort | head -10); do echo ==$d; find $d -maxdepth 3 -type f | head -20; done
