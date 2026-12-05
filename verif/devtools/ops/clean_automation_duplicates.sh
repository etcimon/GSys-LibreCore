kill 1274129 1274130 2>/dev/null || true
sleep 1
ps auxww | grep -E '/tmp/(auto-ingest-active|bootwatch_active|autostop-canonical)' | grep -v grep || true
