for p in 1274571 1274591 1274592 1274710 1274711; do kill -9 "$p" 2>/dev/null || true; done
sleep 1
ps -eo pid,cmd | awk '/hyp8-integ-poshead-camref2-storamic\/output\/model/ && !/awk/ {print}' | head -20
