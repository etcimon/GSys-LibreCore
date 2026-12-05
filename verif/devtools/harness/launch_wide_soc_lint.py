import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

script = r'''set -euo pipefail
base=/opt/testharness/runs/hyp8-net-wide-soc-lint
src=/opt/testharness/runs/hyp8-net-wide-lint-source
rm -rf "$base"; mkdir -p "$base"
cat > "$base/run.sh" <<'EOS'
#!/bin/bash
set -u
base=/opt/testharness/runs/hyp8-net-wide-soc-lint
src=/opt/testharness/runs/hyp8-net-wide-lint-source
vltroot=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
vlt=$vltroot/bin/verilator
cd "$src" || exit 2
export CVA6_REPO_DIR="$src"
export VERILATOR_ROOT="$vltroot/runtime"
export VPATH="$vltroot/runtime/include:$src"
run_lint() {
  name=$1; shift
  "$vlt" --lint-only --no-timing --assert "$@" -Wall \
    -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
    -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
    -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
    --top-module g6lc_soc_top \
    -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt \
    >"$base/lint-$name.log" 2>&1
  rc=$?
  errs=$(grep -c '^%Error' "$base/lint-$name.log" 2>/dev/null || true)
  echo "$name rc=$rc errors=$errs" >>"$base/status.txt"
}
run_lint byte-stream
run_lint byte-gmii -GNetPhyMode=1
run_lint wide-stream -GNetDataWidth=64
echo DONE $(date -Is) >>"$base/status.txt"
EOS
chmod +x "$base/run.sh"
nohup "$base/run.sh" >"$base/nohup.log" 2>&1 & echo $! >"$base/pid"
echo WIDE_SOC_LINT_PID=$(cat "$base/pid")
'''
rem = th.Remote('ovh_calltorch')
rem.start_master()
try:
    rem.run(script, timeout=30)
finally:
    rem.close()
