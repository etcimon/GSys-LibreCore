for p in 216539 1033944 1178074 1299106; do echo -n "$p "; taskset -pc $p 2>/dev/null || echo gone; done
for c in 0 1 2 3 4 5; do echo core$c: $(ps -eo psr,comm,args | awk -v c=$c '$1==c || $1==c+6 {print $2}' | sort | uniq -c | tr '\n' ';'); done
