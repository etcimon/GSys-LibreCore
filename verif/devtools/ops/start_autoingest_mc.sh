nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 &
echo autoingest_started=$!
sleep 1
pat='auto-ingest-active'; pat="$pat.sh"
ps -eo pid,args | grep "$pat" | grep -v grep || true
grep 'for tag' /tmp/auto-ingest-active.sh
echo autostop_has=$(grep -c openwrtinitxrdzfast0imc /tmp/autostop-canonical.py 2>/dev/null)
echo bootwatch_has=$(grep -c openwrtinitxrdzfast0imc /tmp/bootwatch_active.py 2>/dev/null)
