for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do
 echo ===$t files
 find /opt/testharness/runs/$t/output -maxdepth 2 -type f -printf '%T@ %s %p\n' 2>/dev/null | sort -n | tail -25
 echo ===$t log tails
 for f in /opt/testharness/runs/$t/output/*.log /opt/testharness/runs/$t/*.log /opt/testharness/runs/$t/output/model/*.log; do [ -f "$f" ] && echo ---$f && tail -12 "$f"; done
 echo ===results
 cat /opt/testharness/runs/$t/output/results.json 2>/dev/null || true
 echo ===children
 ps -eo pid,ppid,stat,etime,pcpu,args | awk -v t="$t" '$0~t && $0!~/awk/ {print substr($0,1,230)}' | head -12
done
