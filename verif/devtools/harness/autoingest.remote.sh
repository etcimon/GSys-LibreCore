set -e
printf '%s\n' '--- autoingest process/script ---'
ps -eo pid,ppid,etime,args | grep -E 'autoingest\.sh' | grep -v grep || true
for f in /opt/testharness/tracedb/autoingest.sh /opt/testharness/autoingest.sh; do [ -f "$f" ] && echo FILE:$f && sed -n '1,180p' "$f"; done
printf '%s\n' '--- tracedb dir ---'
ls -la /opt/testharness/tracedb | sed -n '1,80p'
