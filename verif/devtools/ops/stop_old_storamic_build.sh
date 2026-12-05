for p in $(pgrep -f 'hyp8-integ-poshead-camref2-storamic|watch_launch.py'); do
  case "$p" in *[!0-9]*|'') continue;; esac
  kill "$p" 2>/dev/null || true
done
sleep 1
for p in $(pgrep -f 'hyp8-integ-poshead-camref2-storamic'); do kill -9 "$p" 2>/dev/null || true; done
printf 'remaining\n'
ps -eo pid,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic|watch_launch.py' | grep -v grep || true
