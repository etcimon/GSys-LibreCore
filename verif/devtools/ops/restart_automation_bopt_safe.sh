set -eu
# Recreate automation from the prior generated scripts if present, correcting the witness tag.
for f in /tmp/auto-ingest-active.sh /tmp/bootwatch_active.py /tmp/autostop-canonical.py; do
  [ -f "$f" ] && sed -i 's/hyp8-bootwitness-camref-storamic2500/hyp8-bootwitness-camref-storamicbopt2500/g' "$f" || true
done
pkill -f '^bash /tmp/auto-ingest-active.sh' 2>/dev/null || true
pkill -f '^python3 /tmp/bootwatch_active.py' 2>/dev/null || true
pkill -f '^python3 /tmp/autostop-canonical.py' 2>/dev/null || true
sleep 1
[ -x /tmp/auto-ingest-active.sh ] && nohup bash /tmp/auto-ingest-active.sh >/dev/null 2>&1 < /dev/null &
[ -f /tmp/bootwatch_active.py ] && nohup python3 /tmp/bootwatch_active.py >/dev/null 2>&1 < /dev/null &
[ -f /tmp/autostop-canonical.py ] && nohup python3 /tmp/autostop-canonical.py >/dev/null 2>&1 < /dev/null &
sleep 1
echo AUTOMATION
ps -eo pid,cmd | grep -E '^ *[0-9]+ +(bash /tmp/auto-ingest-active|python3 /tmp/bootwatch_active|python3 /tmp/autostop-canonical)' || true
echo BUILD
ps -eo pid,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt|run_hyp8_integration.py' | grep -v grep || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/results.json /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/Variane_testharness 2>/dev/null || true
tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/build.log 2>/dev/null || true
