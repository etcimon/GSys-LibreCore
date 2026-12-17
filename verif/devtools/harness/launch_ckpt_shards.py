#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Launch parallel Storamic checkpoint suite shards detached on the remote harness.

Usage:
  python3 verif/devtools/harness/launch_ckpt_shards.py <int-tag> <remote-ckpt-src> <suffix> <case> [<case>...]
"""
import base64
import os
import re
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as tp  # noqa: E402

SUITE = (ROOT / "verif/regress/remote/run_hyp8_storamic_ckpt.py").resolve()

GO_SH = """#!/bin/bash
set -u
cd "{rundir}" || exit 97
set -a
. {envsh} 2>/dev/null || true
set +a
export TH_PROXY_THREADS=1
export TH_PROXY_TAG={tag}
export HYP8_INT_TAG={int_tag}
export HYP8_CKPT_SRC='{ckpt_src}'
export HYP8_MAX_CYCLES=12000000
export HYP8_NEG_CYCLES=600000
export HYP8_CKPT_TESTS='{cases}'
exec python3 -u __th_py_runner__.py > runner.out 2>&1
"""


def _alive(rem, rundir):
    proc = rem.run(
        f"test -s {tp.shlex.quote(rundir)}/runner.out && echo YES || "
        f"pgrep -f 'cwd={tp.shlex.quote(rundir)}|{tp.shlex.quote(rundir)}/__th_py_runner__' >/dev/null && echo YES || echo NO",
        check=False,
        capture=True,
    )
    return "YES" in (proc.stdout or "")


def _sanitize_remote_path(p: str) -> str:
    if re.match(r"^[A-Za-z]:[\\/]", p):
        for marker in ("/opt/", "/home/", "/tmp/", "/root/"):
            i = p.find(marker)
            if i > 0:
                return p[i:]
    return p


def launch(tag: str, int_tag: str, ckpt_src: str, cases: list[str]) -> int:
    ckpt_src = _sanitize_remote_path(ckpt_src)
    rundir = f"{tp.REMOTE_ROOT}/runs/{tag}"
    envsh = tp.REMOTE_ROOT + "/env.sh"
    go = GO_SH.format(
        rundir=rundir,
        envsh=tp.shlex.quote(envsh),
        tag=tag,
        int_tag=int_tag,
        ckpt_src=ckpt_src,
        cases=" ".join(cases),
    )

    rem = tp.Remote(tp.HOST)
    rem.start_master()
    try:
        rem.run(f"mkdir -p {tp.shlex.quote(rundir)}/scripts {tp.shlex.quote(rundir)}/output")
        rem.push(SUITE, f"{rundir}/scripts/{SUITE.name}")

        runner = tp._build_py_runner(tag)
        fd, lp = tempfile.mkstemp(suffix=".py", prefix="th-py-runner-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(runner)
            rem.push(Path(lp).resolve(), f"{rundir}/__th_py_runner__.py")
        finally:
            try:
                os.unlink(lp)
            except OSError:
                pass

        b64 = base64.b64encode(go.encode()).decode()
        rem.run(
            f"echo {b64} | base64 -d > {tp.shlex.quote(rundir)}/go.sh && "
            f"chmod +x {tp.shlex.quote(rundir)}/go.sh"
        )

        launched = False
        for attempt in range(4):
            rem.run(
                f"cd {tp.shlex.quote(rundir)} && "
                f"setsid -f bash {tp.shlex.quote(rundir)}/go.sh </dev/null >/dev/null 2>&1; true",
                check=False,
            )
            for _ in range(10):
                time.sleep(2)
                try:
                    if _alive(rem, rundir):
                        launched = True
                        break
                except BaseException:
                    try:
                        rem.close()
                    except BaseException:
                        pass
                    os.environ.pop("SSH_AUTH_SOCK", None)
                    os.environ.pop("SSH_AGENT_PID", None)
                    rem = tp.Remote(tp.HOST)
                    rem.start_master()
            if launched:
                break
            print(f"[launch] {tag} attempt {attempt + 1}: no runner yet, retrying", flush=True)
        print(f"launched shard tag={tag} int_tag={int_tag} cases={cases} alive={launched}", flush=True)
        return 0 if launched else 1
    finally:
        try:
            rem.close()
        except BaseException:
            pass


if __name__ == "__main__":
    if len(sys.argv) < 5:
        raise SystemExit(f"Usage: {sys.argv[0]} <int-tag> <remote-ckpt-src> <suffix> <case> [<case>...]")
    int_tag = sys.argv[1]
    ckpt_src = sys.argv[2]
    suffix = sys.argv[3]
    cases = sys.argv[4:]
    tag = f"{int_tag}-suite-{suffix}"
    raise SystemExit(launch(tag, int_tag, ckpt_src, cases))
