ps auxww | grep -E 'ingest|boot.*watch|autostop|canonical.*watch|status_boot' | grep -v grep | tail -30
