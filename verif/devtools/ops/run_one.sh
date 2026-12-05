cd /mnt/e/cva6
INT="$1"; TAG="$2"; CYC="$3"; TESTS="${4//,/ }"
python3 verif/regress/remote/testharness_proxy.py --timeout 0 py --tag "$TAG" --threads 1 --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_INT_TAG="$INT" --env "HYP8_MC_TESTS=$TESTS" --env HYP8_MAX_CYCLES="$CYC" --env HYP8_TEST_DEFINES=NHARTS=8 \
  --env HYP8_PLUSARGS="+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats" \
  --data verif/tests/custom/multicore --data verif/tests/custom/common \
  --pull --dest "/home/etcim/cva6-remote-runs/$TAG" verif/regress/remote/run_hyp8_mc_directed.py 2>&1 | grep -E "finished rc|ERROR|Traceback" | cut -c1-120
python3 - "/home/etcim/cva6-remote-runs/$TAG/mc-directed-results.json" <<'PY'
import json,sys
for n,e in json.load(open(sys.argv[1]))['tests'].items():
    print("  %-24s %-8s cycles=%s verdict=%s"%(n,e.get('state'),e.get('cycles'),(e.get('verdict') or [''])[-1][-90:]))
PY
grep -hE "mc_cache|xbar-a|r_owed" /home/etcim/cva6-remote-runs/$TAG/*.log | cut -c1-200 | head -4
