tag=hyp8-integ-poshead-camref2-storamic
echo lintjson
for f in /opt/testharness/runs/$tag/output/command-lint-*.json; do echo ==$f; cat $f; done | head -100
echo tree
ps -o pid,ppid,stat,etime,pcpu,pmem,cmd --forest -g $(ps -o sid= -p 1249648 2>/dev/null | tr -d ' ') 2>/dev/null | head -80 || true
echo children
ps --ppid 1250070 -o pid,stat,etime,pcpu,pmem,cmd 2>/dev/null || true
echo rundir
find /opt/testharness/runs/$tag/output -maxdepth 2 -type f -printf '%s %p\n' 2>/dev/null | sort -nr | head -30
echo builddir
ls -la /opt/testharness/runs/$tag/output/source/work-verilator-hyp8 2>/dev/null | head || true
ls -la /opt/testharness/runs/$tag/output/source 2>/dev/null | head || true
