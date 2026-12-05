echo before
ps auxww | grep -E '/tmp/(auto-ingest-active|bootwatch_active|autostop-canonical)' | grep -v grep || true
# Kill by exact script path in argv[1] using pgrep output, excluding this shell pid and its parent.
for pat in '/tmp/auto-ingest-active.sh' '/tmp/bootwatch_active.py' '/tmp/autostop-canonical.py'; do
  for pid in $(pgrep -f "$pat" 2>/dev/null || true); do
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "$PPID" ] && continue
    cmd=$(tr '\0' ' ' < /proc/$pid/cmdline 2>/dev/null || true)
    case "$cmd" in *"$pat"*) kill "$pid" 2>/dev/null || true;; esac
  done
done
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/dev/null 2>&1 < /dev/null &
nohup python3 /tmp/bootwatch_active.py >/dev/null 2>&1 < /dev/null &
nohup python3 /tmp/autostop-canonical.py >/dev/null 2>&1 < /dev/null &
echo after
ps auxww | grep -E '/tmp/(auto-ingest-active|bootwatch_active|autostop-canonical)' | grep -v grep || true
echo scripts
ls -l /tmp/auto-ingest-active.sh /tmp/bootwatch_active.py /tmp/autostop-canonical.py
head -4 /tmp/auto-ingest-active.sh
grep -n STORAMIC /tmp/bootwatch_active.py /tmp/autostop-canonical.py | head
