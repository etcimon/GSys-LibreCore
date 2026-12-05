ps -eo pid,args|grep '[a]uto-ingest-active.sh' | grep -v grep
pkill -f '[a]uto-ingest-active.sh' 2>/dev/null || true
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 &
echo autoingest=$!
sleep 1
ps -eo pid,args|grep '[a]uto-ingest-active.sh' | grep -v grep
grep 'for tag' /tmp/auto-ingest-active.sh
echo autostop_has=$(grep -c openwrtinitxrdzfast0imc /tmp/autostop-canonical.py 2>/dev/null)
echo bootwatch_has=$(grep -c openwrtinitxrdzfast0imc /tmp/bootwatch_active.py 2>/dev/null)
