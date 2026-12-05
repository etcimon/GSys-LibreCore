#!/bin/bash
for i in $(seq 1 240); do
  python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-net-netboot2-linuxboot >/dev/null 2>&1
  sleep 600
done
