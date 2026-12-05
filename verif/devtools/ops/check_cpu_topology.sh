lscpu -e 2>/dev/null | head -20
echo affin
for p in 216539 1492471 1569250 1666424 1666437; do echo -n "$p ";taskset -pc $p 2>/dev/null|tail -1; done
