grep -n -C1 'xrdl7' /tmp/bootwatch_active.py /tmp/autostop-canonical.py /tmp/auto-ingest-active.sh 2>/dev/null | head -80
python3 -m py_compile /tmp/bootwatch_active.py /tmp/autostop-canonical.py 2>&1 || true
