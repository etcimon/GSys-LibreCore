pid=2632821
if test -d /proc/$pid; then
 echo cwd=$(readlink /proc/$pid/cwd)
 echo exe=$(readlink /proc/$pid/exe)
 echo fd1=$(readlink /proc/$pid/fd/1 2>/dev/null)
 echo fd2=$(readlink /proc/$pid/fd/2 2>/dev/null)
 echo elapsed=$(ps -o etime= -p $pid)
 echo cmd=$(tr '\0' ' ' </proc/$pid/cmdline | cut -c1-220)
 cwd=$(readlink /proc/$pid/cwd)
 for f in "$cwd/run.log" "$cwd/output.log" "$cwd/stdout.log"; do
  if test -f "$f"; then echo "---$f"; ls -l "$f"; grep -aE 'random MAC|virtio|eth0|login:|Kernel panic|Oops|BUG:' "$f" | tail -20 || true; tail -5 "$f" | tr -d '\000'; fi
 done
else echo netprobe-not-running; fi
