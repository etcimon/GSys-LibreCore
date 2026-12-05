export PATH=/opt/testharness/toolchains/formal/bin:$PATH
cd /opt/testharness/repo/core/ooo/formal || exit 2
rm -rf /tmp/g6lc-formal-smoke
sby -f -d /tmp/g6lc-formal-smoke g6lc_ooo_freelist.sby > /tmp/g6lc-formal-smoke.log 2>&1
rc=$?
tail -15 /tmp/g6lc-formal-smoke.log
echo RC=$rc
