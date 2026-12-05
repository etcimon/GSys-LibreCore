echo ===auto-ingest; cat /tmp/auto-ingest-active.sh 2>/dev/null
echo ===bootwatch; sed -n '1,220p' /tmp/bootwatch_active.py 2>/dev/null
echo ===autostop-diag; sed -n '1,180p' /tmp/autostop-diag.py 2>/dev/null
echo ===autostop-canonical; sed -n '1,180p' /tmp/autostop-canonical.py 2>/dev/null
