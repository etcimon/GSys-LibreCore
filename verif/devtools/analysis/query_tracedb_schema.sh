sqlite3 /opt/testharness/tracedb/hyp8-trace.sqlite '.tables' 2>/dev/null
for t in events uart pc_samples witnesses; do echo ===$t; sqlite3 /opt/testharness/tracedb/hyp8-trace.sqlite ".schema $t" 2>/dev/null | head -30; done
