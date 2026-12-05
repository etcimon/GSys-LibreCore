echo ===procs
ps -eo pid,psr,stat,etime,pcpu,pmem,args | grep '/opt/testharness/runs/.*/output/model/Variane_testharness' | grep -v grep
echo ===active_logs
for tag in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshzmini64-500 hyp8-bootwitness-camref-storamic2500; do
 echo ---$tag
 lp=/opt/testharness/runs/$tag/output/run-hyp8.log
 if [ -f $lp ]; then grep -a 'cycprog' $lp | tail -1; else echo no_run_log; fi
 up=/opt/testharness/runs/$tag/output/uart.txt
 if [ -f $up ]; then echo uart_lines=$(wc -l < $up); tail -4 $up | sed 's/^/U:/' ; fi
done
echo ===build_tail
bl=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo-train/train1.log
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/results.json /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/Variane_testharness 2>/dev/null
tail -8 $bl 2>/dev/null || true
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/pgo-phase2.log 2>/dev/null || true
