for f in /tmp/autostop-diag.py /tmp/bootwatch_active.py /tmp/autostop-canonical.py /tmp/auto-ingest-active.sh; do echo ===$f; grep -o 'hyp8-bootwitness-[A-Za-z0-9._-]*' $f 2>/dev/null | sort -u; done
