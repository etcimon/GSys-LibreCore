echo ===bootwatch; grep -n -E 'TAGS|tags|hyp8-bootwitness' /tmp/bootwatch_active.py 2>/dev/null | head -50
echo ===autostop; grep -n -E 'TAGS|tags|hyp8-bootwitness' /tmp/autostop-canonical.py 2>/dev/null | head -80
echo ===autoingest; grep -n -E 'TAGS|tags|hyp8-bootwitness' /tmp/auto-ingest-active.sh 2>/dev/null | head -60
