for p in 1274219 1274221 1273524; do kill "$p" 2>/dev/null || true; done
sleep 1
for p in 1274219 1274221 1273524; do kill -9 "$p" 2>/dev/null || true; done
echo remaining-old
ps -eo pid,cmd | grep '/hyp8-integ-poshead-camref2-storamic/' | grep -v grep || true
echo corrected
ps -eo pid,etime,cmd | grep '/hyp8-integ-poshead-camref2-storamic-bopt/' | grep -v grep | head -8 || true
