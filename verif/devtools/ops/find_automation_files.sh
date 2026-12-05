ps -eo pid,args | grep -E 'auto-ingest|bootwatch|autostop' | grep -v grep
ls -l /opt/testharness/tracedb/*auto* /opt/testharness/tracedb/*boot* /opt/testharness/*auto* 2>/dev/null | head -30
