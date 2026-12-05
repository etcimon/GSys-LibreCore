#!/bin/bash
# poll until atrans verdict exists or suite completes, then exit
for i in $(seq 1 60); do
  if [ -f .devin-tmp/atrans_verdict.txt ]; then echo VERDICT-READY; exit 0; fi
  sleep 60
done
echo TIMEOUT
