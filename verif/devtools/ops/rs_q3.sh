for f in $(ls -t /opt/testharness/runs/*/output/mc_cas_lock_handoff.log | head -12); do echo "$f $(stat -c %y $f|cut -c1-16) :: $(grep -hE 'SUCCESS|FAILED' $f | head -1 | cut -c60-180)"; done
