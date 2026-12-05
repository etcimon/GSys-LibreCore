set -x
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4' | grep -v grep | head -10 || true
for p in $(ps auxww | awk '/hyp8-integ-poshead-camref2-storamic-bopt4/ && /(run_hyp8_integration.py|__th_py_runner__)/ && !/awk/ {print $2}'); do taskset -pc 5,11 $p 2>/dev/null || true; done
echo after
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4' | grep -v grep | head -10 || true
