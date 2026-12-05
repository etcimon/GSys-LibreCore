term() { # pattern
  for p in $(pgrep -f -- "$1"); do
    [ "$p" = "$$" ] && continue
    c=$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-110)
    case "$c" in *stop_tests*|*base64*|*pgrep*) continue;; esac
    kill -TERM $p 2>/dev/null && echo "TERM $p :: $c"
  done
}
echo "== runners =="
term "runs/mc-coverage-t1/scripts/run_hyp8_mc_directed.py"
term "runs/mc-coverage-t2/scripts/run_hyp8_mc_directed.py"
term "runs/mc-casdiag2-t1/scripts/run_hyp8_mc_directed.py"
term "runs/hyp8-witness-zicclsmfix-.*/scripts/run_hyp8_witness.py"
sleep 2
echo "== sims =="
term "Variane_testharness .*runs/mc-coverage-t1/output/elf"
term "Variane_testharness .*runs/mc-coverage-t2/output/elf"
term "Variane_testharness .*runs/mc-casdiag2-t1/output/elf"
term "hyp8-zicclsmfix-aggregate-t1/output/model/Variane_testharness .*fw_payload.elf"
for i in $(seq 1 20); do
  n=$(ps -eo args | grep -c "^[^ ]*Variane_testharness ")
  [ "$n" = "0" ] && break; sleep 5
done
echo "== remaining sims/runners =="
ps -eo pid,ppid,etimes,pcpu,args | grep -E "Variane_testharness|run_hyp8_mc_directed|run_hyp8_witness" | grep -v grep | cut -c1-200
echo "== load =="; uptime
