p=/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/exact_watch.py
nohup python3 "$p" </dev/null >/dev/null 2>&1 &
echo launched=$!
sleep 1
ps -eo pid,stat,args | grep '[e]xact_watch.py' | grep stqloopfix2 || echo missing
