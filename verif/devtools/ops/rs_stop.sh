echo "== before"; ps -eo pid,etimes,args | grep -E "Variane_testharnes[s]|run_hyp8_[m]c_directed|run_hyp8_[w]itness|run_hyp8_[i]ntegration|verilator_bi[n]|cc1plu[s]|make -[j]" | cut -c1-140
pids=$(ps -eo pid,args | grep -E "Variane_testharnes[s]|run_hyp8_[m]c_directed|run_hyp8_[w]itness|run_hyp8_[i]ntegration|verilator_bi[n]|cc1plu[s]|/model.*make|make -[j]" | awk '{print $1}')
[ -n "$pids" ] && kill $pids
sleep 5
left=$(ps -eo pid,args | grep -E "Variane_testharnes[s]|run_hyp8_[m]c_directed|run_hyp8_[w]itness|run_hyp8_[i]ntegration|verilator_bi[n]|cc1plu[s]|make -[j]" | awk '{print $1}')
[ -n "$left" ] && kill -9 $left
sleep 2
echo "== after"; ps -eo pid,etimes,args | grep -E "Variane_testharnes[s]|run_hyp8_|verilator_bi[n]|cc1plu[s]|make -[j]" | cut -c1-140
pgrep -af "autoinges[t]" | cut -c1-80
uptime
