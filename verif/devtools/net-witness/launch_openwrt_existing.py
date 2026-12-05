import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG = sys.argv[1] if len(sys.argv) > 1 else 'hyp8-witness-l3pf4'
MAXC = sys.argv[2] if len(sys.argv) > 2 else '50000000'
RUN = f'/opt/testharness/runs/{TAG}'
cmd = f'''
set -euo pipefail
test -x {RUN}/output/model/Variane_testharness
if pgrep -f "^{RUN}/output/model/Variane_testharness .*fw_payload.elf" >/dev/null; then
  echo ALREADY_RUNNING
  exit 0
fi
nohup {RUN}/output/model/Variane_testharness \
  +tohost_addr=0x80041730 \
  +max-cycles={MAXC} \
  +time_out={MAXC} \
  +rvfi_notrace +core_notrace +debug_disable \
  +stall_census +hang_dump=2000 +smt_stats +smt_progress +smt_cyc_progress=1000000 \
  /opt/testharness/runs/localmc-stage/output/fw_payload.elf \
  >{RUN}/output/run-hyp8.log 2>&1 </dev/null &
echo OPENWRT_PID=$!
'''
r = th.Remote(th.HOST); r.start_master()
try:
    p = r.run(cmd, check=False, capture=True, timeout=30)
    print(p.stdout)
    if p.stderr:
        print('STDERR', p.stderr)
    raise SystemExit(p.returncode)
finally:
    r.close()
