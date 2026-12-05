ps -eo pid,etime,args|grep -E 'autostop|bootmile|bootwatch|auto-ingest'|grep -v grep
