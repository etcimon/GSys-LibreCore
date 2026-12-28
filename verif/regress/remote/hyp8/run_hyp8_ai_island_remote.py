#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Push the hyp8 AI-island RTL + benches to the remote testharness and run, detached:

  1. the canonical full-testharness Verilator lint gate
     (verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh --all
      -> scalar, smt2, mc configs of g6lc_testharness), then
  2. the sharded ai_island suite (verif/tb/ai_island/run-hyp-suite.sh).

The remote source tree is a hardlinked copy of BASE_SRC (the last full-sync
snapshot, which carries third_party/, core/, hpdcache, ... ) overlaid with a
fresh tarball of the AI-island/peripheral/TB cone built from the local working
tree, so only the files that matter are shipped.

Re-runnable: {out}/ai_suite is never deleted, and the suite runs with
HYP_RESUME=1, so re-invoking this script after a remote reboot or an aborted
poll resumes completed benches instead of restarting them.  The lint gate is
idempotent (it rewrites OUT_DIR each launch).

Usage (from WSL or any host with ssh access to the testharness):
    python3 verif/regress/remote/hyp8/run_hyp8_ai_island_remote.py [--host ovh_calltorch]
                                             [--tag hyp8-w16-part7q-ai-<sha>] [--no-wait]
"""
import argparse
import io
import subprocess
import sys
import tarfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import testharness_proxy as tp  # noqa: E402

REPO = Path(__file__).resolve().parents[4]

# Directories whose SV/SH/CPP surface is tarred up and overlaid on BASE_SRC.
SCAN_DIRS = [
    'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cvxif_g6lc_ai',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/include',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/pcie',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/usb',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/can',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/hdmi',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/dp',
    'build-platform/workspace/hyp/hyp_redesign_storamic_8fo4/rtl',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic',
    'verif/tb/ai_island',
    'verif/regress/remote/hyp8',
]
SCAN_SUFFIXES = {'.sv', '.svh', '.v', '.sh', '.cpp', '.cc', '.h', '.hpp', '.py'}

# Extension-less / non-source files the runners need at their committed state.
EXTRA_FILES = [
    'verilator_config.vlt',
    'verif/regress/remote/hyp8/Flist.hyp8_sim',
    'verif/regress/remote/hyp8/Flist.hyp8_mc_sim',
    'build-platform/workspace/hyp/hyp_redesign_storamic_8fo4/Flist.storamic_hyp8',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/Flist.storamic_soc_hyp8',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_dram_backend.sv',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_dram_channels.sv',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_dram_join.sv',
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_litedram_wrap.sv',
    # Gitignored generated LiteDRAM --sim core required by the dram_bw /
    # dram_channels / gemm_channels benches (litcore:litedram_core.v).
    'corev_apu/ai_island/generated/gateware/litedram_core.v',
]

# Last full-sync snapshot: provides everything outside the overlay cone
# (third_party trees, core/, hpdcache, bootrom, ...).
BASE_SRC = '/opt/testharness/runs/hyp8-w16-part7n-all-verify/output/source'

# Remote toolchain (prebuilt, optimized g6lc verilator fork + gcc).
REMOTE_VERILATOR = '/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip'

# Suite shape: 6 shards x HYP_BUILD_JOBS=2 -> <=12 aggregate compiler jobs,
# the remote throughput policy ceiling.  HYP_RESUME=1 makes relaunches cheap.
SUITE_SHARDS = 6
SUITE_JOBS = 2


def _git_sha() -> str:
    try:
        return subprocess.check_output(
            ['git', 'rev-parse', '--short=8', 'HEAD'], cwd=REPO, text=True
        ).strip()
    except Exception:
        return 'worktree'


def collect_files() -> list[str]:
    files = []
    for sd in SCAN_DIRS:
        root = REPO / sd
        if not root.is_dir():
            continue
        for p in root.rglob('*'):
            if p.is_file() and p.suffix in SCAN_SUFFIXES:
                files.append(p.relative_to(REPO).as_posix())
    for extra in EXTRA_FILES:
        if (REPO / extra).exists():
            files.append(extra)
    return sorted(set(files))


def build_tarball(tag: str) -> Path:
    files = collect_files()
    print(f'Packaging {len(files)} AI-island + peripheral + TB files...', flush=True)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:gz') as tf:
        for rel in files:
            data = (REPO / rel).read_bytes()
            ti = tarfile.TarInfo(f'source/{rel}')
            ti.size = len(data)
            ti.mode = 0o755 if rel.endswith(('.sh', '.py')) else 0o644
            tf.addfile(ti, io.BytesIO(data))
    scratch = REPO / '.devin-tmp'
    scratch.mkdir(exist_ok=True)
    tar_local = scratch / f'hyp8_ai_island_remote_{tag}.tgz'
    tar_local.write_bytes(buf.getvalue())
    return tar_local


def make_runner_sh(src: str, out: str) -> str:
    vroot = f'{REMOTE_VERILATOR}/runtime'
    vbin_dir = f'{REMOTE_VERILATOR}/bin'
    gcc_dir = '/opt/testharness/toolchains/gcc-16.2.0-znver4/bin'
    return f"""#!/usr/bin/env bash
# Auto-generated by run_hyp8_ai_island_remote.py -- do not edit on the host.
set -uo pipefail
export VERILATOR_ROOT={vroot}
export VPATH=$VERILATOR_ROOT/include:{src}
export PATH="{vbin_dir}:{gcc_dir}:/usr/local/bin:/usr/bin:/bin:$PATH"
export VERILATOR={vbin_dir}/verilator
export CVA6_REPO_DIR={src}

mkdir -p {out}/ai_suite

echo "[phase1] full-testharness lint gate: scalar + smt2 + mc (parallel)"
# Run each config as its own invocation: lint_hyp8_testharness_local.sh exits
# on the first fatal diagnostic class, so --all would hide smt2/mc results
# whenever scalar reports errors.
for cfg in scalar smt2 mc; do
  (cd {src} && OUT_DIR={out}/lint_gate \\
    VERILATOR="$VERILATOR" VERILATOR_ROOT="$VERILATOR_ROOT" \\
    nice -n 10 bash verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh --$cfg \\
    > {out}/lint_$cfg.log 2>&1; echo $? > {out}/lint_$cfg.rc) &
done
lint_pids=$(jobs -p)

echo "[phase2] ai_island suite: {SUITE_SHARDS} shards x jobs={SUITE_JOBS} (HYP_RESUME=1, HYP_VLT_OPT=1)"
pids=()
for s in $(seq 0 {SUITE_SHARDS - 1}); do
  (cd {src} && HYP_VLT="$VERILATOR" HYP_VLT_ROOT="$VERILATOR_ROOT" HYP_VLT_OPT=1 \\
     HYP_BUILD_JOBS={SUITE_JOBS} HYP_RESUME=1 \\
     HYP_SUITE_OUT="{out}/ai_suite/s$s" HYP_SHARDS={SUITE_SHARDS} HYP_SHARD_ID=$s \\
     bash verif/tb/ai_island/run-hyp-suite.sh > "{out}/ai_suite/s$s.log" 2>&1; \\
     echo $? > "{out}/ai_suite/s$s.rc") &
  pids+=("$!")
done

wait $lint_pids
for cfg in scalar smt2 mc; do
  echo "LINT_$cfg rc=$(cat {out}/lint_$cfg.rc 2>/dev/null || echo '?')"
  tail -n 8 {out}/lint_$cfg.log 2>/dev/null || true
done

for p in "${{pids[@]}}"; do wait "$p" || true; done
echo "=== SUITE PER-SHARD TAILS ==="
for s in $(seq 0 {SUITE_SHARDS - 1}); do
  echo "--- shard $s (rc=$(cat {out}/ai_suite/s$s.rc 2>/dev/null || echo '?')) ---"
  grep -A60 'SUITE SUMMARY' "{out}/ai_suite/s$s.log" 2>/dev/null | tail -n 60 || tail -n 10 "{out}/ai_suite/s$s.log" 2>/dev/null || true
done
echo 0 > {out}/runner.done
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--host', default='ovh_calltorch')
    ap.add_argument('--tag', default=None, help='remote run tag (default hyp8-w16-part7q-ai-<sha>)')
    ap.add_argument('--base-src', default=BASE_SRC)
    ap.add_argument('--no-wait', action='store_true', help='launch detached and exit')
    ap.add_argument('--poll-seconds', type=int, default=60)
    ap.add_argument('--max-polls', type=int, default=720, help='give up after N polls')
    args = ap.parse_args()

    tag = args.tag or f'hyp8-w16-part7q-ai-{_git_sha()}'
    out = f'/opt/testharness/runs/{tag}/output'
    src = f'{out}/source'

    tar_local = build_tarball(tag)
    runner_sh = make_runner_sh(src, out)
    rs_local = REPO / '.devin-tmp' / f'_{tag}_runner.sh'
    rs_local.write_text(runner_sh, encoding='utf-8')

    r = tp.Remote(args.host)
    try:
        setup_cmd = f"""set -euo pipefail
mkdir -p {out}
rm -rf {src} {out}/runner.done {out}/runner.rc {out}/lint_scalar.rc {out}/lint_smt2.rc {out}/lint_mc.rc
cp -al {args.base_src} {src}
"""
        r.run(setup_cmd, capture=True, check=True, timeout=300)
        r.push(tar_local.resolve(), f'{out}/ai_bundle.tgz')
        r.run(f'tar --unlink-first -xzf {out}/ai_bundle.tgz -C {out}',
              capture=True, check=True, timeout=300)
        r.push(rs_local.resolve(), f'{out}/runner.sh')
        r.run(f'chmod +x {out}/runner.sh', capture=True, check=True, timeout=30)
        r.run(
            "python3 -c \"import os, subprocess; "
            f"subprocess.Popen(['{out}/runner.sh'], stdin=subprocess.DEVNULL, "
            f"stdout=open('{out}/runner.log', 'w'), stderr=subprocess.STDOUT, "
            "close_fds=True, start_new_session=True)\"",
            capture=True, check=True, timeout=30)
        print(f'Detached runner launched on {args.host}: {out}', flush=True)
        if args.no_wait:
            return 0

        for step in range(args.max_polls):
            time.sleep(args.poll_seconds)
            st = r.run(
                f'test -f {out}/runner.done && echo DONE || echo RUNNING; '
                f'echo -n "benches_pass="; grep -l "sim rc=0" {out}/ai_suite/s*/*/console 2>/dev/null | wc -l; '
                f'echo -n "lints_done="; ls {out}/lint_*.rc 2>/dev/null | wc -l; '
                f'uptime',
                capture=True, check=False, timeout=60)
            lines = st.stdout.strip().splitlines()
            status = lines[0] if lines else 'UNKNOWN'
            detail = ' | '.join(lines[1:]) if len(lines) > 1 else ''
            print(f'[poll {step + 1}/{args.max_polls}] {status} {detail}', flush=True)
            if status == 'DONE':
                for f in ['runner.log']:
                    print(r.run(f'cat {out}/{f}', capture=True, check=False, timeout=60).stdout)
                for cfg in ['scalar', 'smt2', 'mc']:
                    print(f'--- lint_{cfg}.log tail ---')
                    print(r.run(f'tail -n 30 {out}/lint_{cfg}.log', capture=True, check=False, timeout=60).stdout)
                return 0
        print('Poll budget exhausted; runner may still be going. Re-run with same --tag to resume polling.', flush=True)
        return 1
    finally:
        r.close()


if __name__ == '__main__':
    raise SystemExit(main())
