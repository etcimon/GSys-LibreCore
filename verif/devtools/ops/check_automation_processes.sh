ps auxww | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || echo none-active
