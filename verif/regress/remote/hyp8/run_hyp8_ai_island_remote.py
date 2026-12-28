#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Push the hyp8 AI-island RTL + benches to the remote testharness and run, detached:

  1. the canonical full-testharness Verilator lint gate
     (verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh --scalar|--smt2|--mc
      -> g6lc_testharness configs; skipped with --suite-only for users running an
      independent integration), then
  2. the sharded ai_island suite (verif/tb/ai_island/run-hyp-suite.sh).

Every launch uses a FRESH remote tag: the remote source tree is built from
the local working tree alone -- the full hyp8 closure (every file the
sim/mc flists name, via build_closure.collect_files) plus the
AI-island/peripheral/TB cone -- tarred as source/... over {out}.  --base-src
may name a prior run's output/source as an optional seed for anything outside
the closure; by default no remote seed is used, so stale inherited files
cannot leak into a run.  {out}/ai_suite is never deleted and the suite always
runs HYP_RESUME=0, so re-running this script starts a new isolated run
instead of resuming or colliding with an earlier one.  --poll-only re-attaches
to an already-launched tag and never packages or launches anything.

Usage (from WSL or any host with ssh access to the testharness):
    python3 verif/regress/remote/hyp8/run_hyp8_ai_island_remote.py [--host ovh_calltorch]
                                             [--tag hyp8-w16-part7q-ai-<sha>-<ts>] [--no-wait]
                                             [--poll-only --tag <existing-tag>]
"""
import argparse
import hashlib
import io
import re
import subprocess
import sys
import tarfile
import time
from pathlib import Path, PurePosixPath

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import testharness_proxy as tp  # noqa: E402
from hyp8 import build_closure  # noqa: E402

REPO = Path(__file__).resolve().parents[4]

# Extra sources used by the AI and peripheral benches outside the flists.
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
SCAN_SUFFIXES = {'.sv', '.svh', '.v', '.sh', '.cpp', '.cc', '.h', '.hpp', '.py', '.ys'}

# Extension-less / non-source files the runners need at their committed state.
# Anything already in the build_closure set (verilator_config.vlt, the hyp8
# flists, and every flist-named RTL source) is intentionally absent here.
EXTRA_FILES = [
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

# Remote toolchain (prebuilt, optimized g6lc verilator fork + gcc).
REMOTE_VERILATOR = '/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip'

# Suite shape: shards x jobs must stay <=12 aggregate compiler jobs, the
# remote throughput policy ceiling.  Fresh tags mean HYP_RESUME=0 everywhere.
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
    # Always refresh the harness and its include paths, not just the AI
    # cone: a previous lint using an old base missed full-top regressions.
    _, closure = build_closure.collect_files(mc=True)
    files = list(closure)
    for sd in SCAN_DIRS:
        root = REPO / sd
        if not root.is_dir():
            continue
        for p in root.rglob('*'):
            if p.is_file() and p.suffix in SCAN_SUFFIXES:
                files.append(p.relative_to(REPO).as_posix())
    files.extend(EXTRA_FILES)
    return sorted(set(files))


def build_tarball(tag: str) -> Path:
    files = collect_files()
    print(f'Packaging {len(files)} AI-island + peripheral + TB files...', flush=True)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w:gz') as tf:
        for rel in files:
            path = REPO / rel
            if not path.resolve().is_relative_to(REPO) or '..' in PurePosixPath(rel).parts or PurePosixPath(rel).is_absolute():
                raise ValueError(f'input outside repository: {rel}')
            data = path.read_bytes()
            if rel.endswith('.sh'):
                data = data.replace(b'\r\n', b'\n')
            ti = tarfile.TarInfo(f'source/{rel}')
            ti.size = len(data)
            ti.mode = 0o755 if rel.endswith(('.sh', '.py')) else 0o644
            ti.mtime = 0
            tf.addfile(ti, io.BytesIO(data))
    scratch = REPO / '.devin-tmp'
    scratch.mkdir(exist_ok=True)
    tar_local = scratch / f'hyp8_ai_island_remote_{tag}.tgz'
    tar_local.write_bytes(buf.getvalue())
    return tar_local


def make_runner_sh(src: str, out: str, *, suite_only: bool = False,
                   shards: int = SUITE_SHARDS, jobs: int = SUITE_JOBS) -> str:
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

ulimit -c 0
set -e
trap 'echo $? > {out}/runner.done' EXIT
cd {src}
mkdir {out}/ai_suite
find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > {out}/source.sha256
sha256sum {out}/ai_bundle.tgz "$VERILATOR" "$(command -v verilator_bin)" "$VERILATOR_ROOT/bin/verilator_bin" "$VERILATOR_ROOT/include/verilated_funcs.h" "$(command -v g++)" > {out}/identity.sha256
echo '1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4  {vroot}/include/verilated_funcs.h' | sha256sum -c -
status=0
if (( ! {int(suite_only)} )); then
  for cfg in scalar smt2 mc; do
    rc=0
    OUT_DIR={out}/lint_gate nice -n 10 bash verif/regress/remote/hyp8/lint_hyp8_testharness_local.sh --$cfg > {out}/lint_$cfg.log 2>&1 || rc=$?
    echo "$rc" > {out}/lint_$cfg.rc
    echo "LINT_$cfg rc=$rc"
    if (( rc != 0 )); then status=1; fi
  done
fi
pids=()
for s in $(seq 0 {shards - 1}); do
  HYP_VLT="$VERILATOR" HYP_VLT_ROOT="$VERILATOR_ROOT" HYP_VLT_OPT=1 HYP_BUILD_JOBS={jobs} HYP_RESUME=0 HYP_SUITE_OUT="{out}/ai_suite/s$s" HYP_SHARDS={shards} HYP_SHARD_ID=$s bash verif/tb/ai_island/run-hyp-suite.sh > "{out}/ai_suite/s$s.log" 2>&1 &
  pids+=("$!")
done
for s in "${{!pids[@]}}"; do
  rc=0
  wait "${{pids[$s]}}" || rc=$?
  echo "$rc" > "{out}/ai_suite/s$s.rc"
  echo "shard $s rc=$rc"
  tail -n 14 "{out}/ai_suite/s$s.log"
  if (( rc == 4 )); then
    if (( status == 0 )); then status=4; fi
  elif (( rc != 0 )); then status=1; fi
done
exit "$status"
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--host', default='ovh_calltorch')
    ap.add_argument('--tag', default=None,
                    help='remote run tag; fresh tags only, required with --poll-only')
    ap.add_argument('--base-src', default=None,
                    help='optional extra source tree in a prior remote run; '
                         'by default use only local inputs')
    ap.add_argument('--suite-only', action='store_true',
                    help='skip the lint gate (for users running an independent integration)')
    ap.add_argument('--poll-only', action='store_true',
                    help='only poll an existing tag; never packages or launches')
    ap.add_argument('--shards', type=int, default=SUITE_SHARDS)
    ap.add_argument('--jobs', type=int, default=SUITE_JOBS)
    ap.add_argument('--no-wait', action='store_true', help='launch detached and exit')
    ap.add_argument('--poll-seconds', type=int, default=60)
    ap.add_argument('--max-polls', type=int, default=720, help='give up after N polls')
    args = ap.parse_args()

    if args.poll_only and not args.tag:
        ap.error('--poll-only requires --tag')
    if args.shards <= 0 or args.jobs <= 0 or args.shards * args.jobs > 12:
        ap.error('--shards and --jobs must be positive with product <= 12')

    tag = args.tag or f'hyp8-w16-part7q-ai-{_git_sha()}-{int(time.time())}'
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', tag):
        ap.error(f'invalid --tag {tag!r}')
    if args.base_src and (not re.fullmatch(
            r'/opt/testharness/runs/[A-Za-z0-9_.-]+/output/source', args.base_src)
            or '..' in PurePosixPath(args.base_src).parts):
        ap.error(f'invalid --base-src {args.base_src!r}')
    out = f'/opt/testharness/runs/{tag}/output'
    src = f'{out}/source'

    r = tp.Remote(args.host)
    try:
        if not args.poll_only:
            capacity = r.run('nproc; awk \'/^MemAvailable:/ {print $2}\' /proc/meminfo; '
                             'df -Pk /opt/testharness/runs | awk \'END {print $4}\'; '
                             'ps -C cc1plus,verilator_bin,Variane_testharness -o pid=,comm= || true',
                             capture=True, check=True, timeout=60).stdout.splitlines()
            cpus, ram_kib, disk_kib = map(int, capacity[:3])
            print(f'Capacity: {cpus} CPUs, {ram_kib // 2**20} GiB available, '
                  f'{disk_kib // 2**20} GiB free; active workers: {capacity[3:]}', flush=True)
            if (args.shards * args.jobs + len(capacity[3:]) > cpus or
                    ram_kib < max(16 * args.shards, 16 if args.suite_only else 60) * 2**20 or
                    disk_kib < 16 * 2**20):
                raise SystemExit('Insufficient headroom: reduce parallelism or wait for active runs')
            tar_local = build_tarball(tag)
            runner_sh = make_runner_sh(src, out, suite_only=args.suite_only,
                                       shards=args.shards, jobs=args.jobs)
            rs_local = REPO / '.devin-tmp' / f'_{tag}_runner.sh'
            rs_local.write_text(runner_sh, encoding='utf-8', newline='\n')

            r.run(f'mkdir /opt/testharness/runs/{tag} && mkdir {out}',
                  capture=True, check=True, timeout=60)
            if args.base_src:
                r.run(f'cp -a {args.base_src} {src}',
                      capture=True, check=True, timeout=600)
            r.push(tar_local.resolve(), f'{out}/ai_bundle.tgz')
            sha = hashlib.sha256(tar_local.read_bytes()).hexdigest()
            r.run(f"echo '{sha}  {out}/ai_bundle.tgz' | sha256sum -c -",
                  capture=True, check=True, timeout=60)
            r.run(f'tar -xzf {out}/ai_bundle.tgz -C {out}',
                  capture=True, check=True, timeout=600)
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
            if step:
                time.sleep(args.poll_seconds)
            st = r.run(
                f'if [ -f {out}/runner.done ]; then printf "DONE rc="; cat {out}/runner.done; '
                f'else echo RUNNING; fi; '
                f'echo -n "sim_rc0="; grep -l "sim rc=0" {out}/ai_suite/s*/*/console 2>/dev/null | wc -l; '
                f'echo -n "lints_done="; ls {out}/lint_*.rc 2>/dev/null | wc -l; '
                f'uptime',
                capture=True, check=False, timeout=60)
            lines = st.stdout.strip().splitlines()
            status = lines[0] if lines else 'UNKNOWN'
            detail = ' | '.join(lines[1:]) if len(lines) > 1 else ''
            print(f'[poll {step + 1}/{args.max_polls}] {status} {detail}', flush=True)
            if status.startswith('DONE'):
                m = re.fullmatch(r'DONE rc=([014])', status)
                if not m:
                    print(f'runner.done malformed: {status!r}', flush=True)
                    return 1
                print(r.run(
                    f'cat {out}/runner.log 2>/dev/null; '
                    f'for cfg in scalar smt2 mc; do '
                    f'  if [ -f {out}/lint_$cfg.log ]; then echo "--- lint_$cfg.log tail ---"; tail -n 30 {out}/lint_$cfg.log; fi; '
                    f'done',
                    capture=True, check=False, timeout=120).stdout)
                return int(m.group(1))
        print('Poll budget exhausted; runner may still be going. '
              'Re-run with --poll-only --tag <tag> to resume polling.', flush=True)
        return 1
    finally:
        r.close()


if __name__ == '__main__':
    raise SystemExit(main())
