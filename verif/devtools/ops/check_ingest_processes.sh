ps -eo pid,etime,%cpu,args|grep -E 'auto-ingest-active|tracedb/ingest|restart-auto'|grep -v grep
