cd /mnt/e/cva6
INT=${INT:-hyp8-xbarprobe-aggregate-t1}
WIT=${1:-hyp8-bootprobe-xbar-t1}; MAX=${2:-60000}
st=$(timeout 60 python3 verif/regress/remote/testharness_proxy.py shell --allow-overlap "test -f /opt/testharness/runs/$INT/output/results.json && echo RESULTS_OK || echo NO_RESULTS; pgrep -af 'runs/$INT/scripts' | cut -c1-120; pgrep -af Variane_testharness | cut -c1-160" 2>&1 | grep -vE "th-proxy")
echo "$st"
echo "$st" | grep -q RESULTS_OK || { echo "int results.json missing - not launching"; exit 2; }
python3 verif/regress/remote/testharness_proxy.py --timeout 0 py --tag "$WIT" --threads 1 \
  --env HYP8_ALLOW_OVERLAP=1 \
  --env HYP8_INT_TAG="$INT" \
  --env HYP8_FW_SHA256=04f3b24b2320987a783bafaad9cd276b121362a815b37fd633552c9fe081631b --env HYP8_TOHOST=0x80041730 --env HYP8_MAX_CYCLES=$MAX \
  --env "HYP8_PLUSARGS=+time_out=$MAX +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=${CPI:-5000} +stall_census +hang_dump=2000 +smt_stats ${EXTRA:-}" \
  verif/regress/remote/run_hyp8_witness.py 2>&1 | grep -E "ERROR|Traceback|Assert|finished rc|launched" | cut -c1-220
