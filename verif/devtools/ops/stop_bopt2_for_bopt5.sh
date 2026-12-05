set -u
# bopt2 has been force-ingested through 69.5M cycles; stop it before replacing with the faster, HTIF-safe bopt5 witness.
kill 1342810 2>/dev/null || true
sleep 1
kill -9 1342810 2>/dev/null || true
ps -p 1342810 -o pid,stat,args 2>/dev/null || echo bopt2-stopped
