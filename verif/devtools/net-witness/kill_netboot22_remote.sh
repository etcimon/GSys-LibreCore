self=$$
for p in $(pgrep -f 'hyp8-net-netboot22-gbxtrain-pgo-build'); do
  if [ "$p" != "$self" ]; then
    kill "$p" 2>/dev/null && echo killed:$p
  fi
done
sleep 2
for p in $(pgrep -f 'hyp8-net-netboot22-gbxtrain-pgo-build'); do
  if [ "$p" != "$self" ]; then
    kill -9 "$p" 2>/dev/null && echo killed9:$p
  fi
done
echo remaining
pgrep -af 'hyp8-net-netboot22-gbxtrain-pgo-build' | head -10 || true
