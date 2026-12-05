d=/opt/testharness/runs/mc-cycq2-smt-t1/output
echo "=== mc_smt_sibling_both_present log non-core123 ==="
grep -vE "gen_core\[[123]\]|SBX slot=" $d/mc_smt_sibling_both_present.log | grep -E "hang|l2-stall|coh-stall|smt|cycprog|SUCCESS|FAILED|verdict" | head -30 | cut -c1-240
echo "=== trace tails (hart 0) ==="
tail -12 $d/trace_rvfi_hart_00.dasm 2>/dev/null | cut -c1-180
echo "=== elf disasm ==="
OD=$(ls /opt/testharness/toolchains/*/bin/riscv*-objdump 2>/dev/null | head -1)
$OD -d $d/elf/mc_smt_sibling_both_present.elf | head -90
echo "=== tracedb history ==="
python3 - <<'PY'
import sqlite3
c = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in c.execute("select id,tag,int_tag,last_cycle,verdict,log_bytes from run where test='mc_smt_sibling_both_present' order by id"):
    print(r)
PY
