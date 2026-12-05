for f in /tmp/auto-ingest-active.sh /tmp/autostop-bootwitnesses.sh /tmp/watch-bootmilestones.sh; do echo ===$f; test -f $f && grep -o 'hyp8-bootwitness-[A-Za-z0-9._-]*' $f | sort -u; done
