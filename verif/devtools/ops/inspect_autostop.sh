ls -l /opt/testharness/runs/autostop* /opt/testharness/runs/*autostop* 2>/dev/null | head
for f in /opt/testharness/runs/autostop*.py /opt/testharness/runs/watch_positive*.py /opt/testharness/runs/hyp8_auto_ingest.py; do [ -f "$f" ]&&{ echo ===$f; grep -nE 'shell|BusyBox|access tty|procd|press Enter|G6LC' "$f"|head -30;};done
