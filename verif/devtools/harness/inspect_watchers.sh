echo logs;cat /opt/testharness/runs/autostop-canonical.log /opt/testharness/runs/autostop-diag.log 2>/dev/null
echo procs;ps -eo pid,args|grep -E 'autostop|positive|auto_ingest|watch_openwrt'|grep -v grep
echo scripts;ls -l /opt/testharness/runs/*watch* /opt/testharness/runs/*ingest* 2>/dev/null|head -30
