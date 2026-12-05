#!/usr/bin/env bash
cd /mnt/e/cva6
for i in $(seq 1 240); do
  if grep -q 'command completed' .devin-tmp/launch_camref_directed.out 2>/dev/null; then
    python3 .devin-tmp/ingest_mc_tag.py mc-camref-directed-t1 --force > .devin-tmp/ingest_camref_directed.out 2>&1
    exit $?
  fi
  sleep 30
done
echo timeout > .devin-tmp/ingest_camref_directed.out
exit 2
