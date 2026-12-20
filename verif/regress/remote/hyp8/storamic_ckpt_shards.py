#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Detached shard launcher and 12-case verdict aggregator for Storamic ckpt suites.

Promoted from `.devin-tmp/{launch_ckpt_shards,agg_ckpt,ckpt_verify_orchestrator}.py`.
Supports:
  - `launch`: stage and detach (`setsid -f`) a `run_hyp8_storamic_ckpt.py` shard
    against an already-built `HYP8_INT_TAG` model (resilient against SSH mux
    drops and Windows Git-Bash `/opt/...` path mangling).
  - `aggregate`: collect and grade `storamic-ckpt-results.json` across shards
    locally or on the remote testharness host.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
REMOTE_DIR = ROOT / "verif/regress/remote"
SUITE_SCRIPT = REMOTE_DIR / "run_hyp8_storamic_ckpt.py"

ALL_CASES = [
    "boot",
    "flow",
    "oracle-expect-b",
    "presence-drop",
    "power-good-drop",
    "hot-swap",
    "cold-recovery",
    "cold-oracle-expect-b",
    "mh-dual-active",
    "mh-oracle-peer-b",
    "skip-boot-cold",
    "skip-boot-oracle-b",
]

DEFAULT_SHARDS: list[tuple[str, list[str]]] = [
    ("a", ["flow", "oracle-expect-b"]),
    ("b", ["cold-recovery", "cold-oracle-expect-b"]),
    ("c", ["mh-dual-active", "mh-oracle-peer-b"]),
    ("d", ["skip-boot-cold", "skip-boot-oracle-b"]),
    ("e", ["boot", "presence-drop", "power-good-drop", "hot-swap"]),
]

GO_SH_TEMPLATE = """#!/bin/bash
set -u
cd "{rundir}" || exit 97
set -a
. {envsh} 2>/dev/null || true
set +a
export TH_PROXY_THREADS=1
export TH_PROXY_TAG={tag}
export HYP8_INT_TAG={int_tag}
export HYP8_CKPT_SRC='{ckpt_src}'
export HYP8_MAX_CYCLES={max_cycles}
export HYP8_NEG_CYCLES={neg_cycles}
export HYP8_CKPT_TESTS='{cases}'
exec python3 -u __th_py_runner__.py > runner.out 2>&1
"""


def sanitize_remote_path(path: str) -> str:
    """Undo MSYS/Git-Bash conversion of `/opt/...` into `C:/Program Files/Git/opt/...`."""
    if re.match(r"^[A-Za-z]:[\\/]", path):
        norm = path.replace("\\", "/")
        for marker in ("/opt/", "/home/", "/tmp/", "/root/"):
            idx = norm.find(marker)
            if idx > 0:
                return norm[idx:]
    return path


def aggregate_result_docs(
    docs: list[tuple[str, dict]],
    int_tag: str,
    expected_cases: list[str] | None = None,
) -> tuple[bool, dict[str, list[dict]]]:
    """Aggregate `(shard_name, storamic-ckpt-results.json)` pairs for `int_tag`."""
    cases = expected_cases if expected_cases is not None else ALL_CASES
    rows: dict[str, list[dict]] = {}
    for shard, doc in docs:
        if doc.get("intTag") != int_tag:
            continue
        for name, sim in doc.get("cases", {}).items():
            if name == "_elfs" or not isinstance(sim, dict):
                continue
            rows.setdefault(name, []).append({
                "shard": shard,
                "pass": bool(sim.get("pass")),
                "prog_exit": sim.get("prog_exit"),
                "fail_code": sim.get("fail_code"),
                "why": sim.get("why"),
                "success": sim.get("success"),
            })
    all_pass = all(c in rows and all(r["pass"] for r in rows[c]) for c in cases)
    return all_pass, rows


def _import_proxy():
    if str(REMOTE_DIR) not in sys.path:
        sys.path.insert(0, str(REMOTE_DIR))
    import testharness_proxy as tp  # type: ignore
    return tp


def _shard_alive(rem, tp, rundir: str) -> bool:
    q = tp.shlex.quote(rundir)
    proc = rem.run(
        f"test -s {q}/runner.out && echo YES || "
        f"pgrep -f 'cwd={q}|{q}/__th_py_runner__' >/dev/null && echo YES || echo NO",
        check=False,
        capture=True,
    )
    return "YES" in (proc.stdout or "")


def launch_shard(
    int_tag: str,
    ckpt_src: str,
    suffix: str,
    cases: list[str],
    max_cycles: int = 12000000,
    neg_cycles: int = 600000,
) -> int:
    tp = _import_proxy()
    ckpt_src = sanitize_remote_path(ckpt_src)
    tag = f"{int_tag}-suite-{suffix}"
    rundir = f"{tp.REMOTE_ROOT}/runs/{tag}"
    envsh = f"{tp.REMOTE_ROOT}/env.sh"
    go = GO_SH_TEMPLATE.format(
        rundir=rundir,
        envsh=tp.shlex.quote(envsh),
        tag=tag,
        int_tag=int_tag,
        ckpt_src=ckpt_src,
        max_cycles=max_cycles,
        neg_cycles=neg_cycles,
        cases=" ".join(cases),
    )

    rem = tp.Remote(tp.HOST)
    rem.start_master()
    try:
        q = tp.shlex.quote(rundir)
        rem.run(f"mkdir -p {q}/scripts {q}/output")
        rem.push(SUITE_SCRIPT, f"{rundir}/scripts/{SUITE_SCRIPT.name}")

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

        b64 = base64.b64encode(go.encode("utf-8")).decode("ascii")
        rem.run(f"echo {b64} | base64 -d > {q}/go.sh && chmod +x {q}/go.sh")

        launched = False
        for _ in range(4):
            rem.run(f"cd {q} && setsid -f bash {q}/go.sh </dev/null >/dev/null 2>&1; true", check=False)
            for _ in range(10):
                time.sleep(2)
                if _shard_alive(rem, tp, rundir):
                    launched = True
                    break
            if launched:
                break
        print(f"launched shard tag={tag} int_tag={int_tag} cases={cases} alive={launched}", flush=True)
        return 0 if launched else 1
    finally:
        rem.close()


def aggregate_remote_or_local(int_tag: str, local_runs_dir: Path | None) -> int:
    if local_runs_dir is not None:
        docs = []
        for p in sorted(local_runs_dir.glob("*-suite-*/output/storamic-ckpt-results.json")):
            try:
                docs.append((p.parents[1].name, json.loads(p.read_text(encoding="utf-8"))))
            except (OSError, json.JSONDecodeError):
                continue
    else:
        tp = _import_proxy()
        rem = tp.Remote(tp.HOST)
        rem.start_master()
        try:
            py_snip = (
                "import glob, json\n"
                "out = []\n"
                "for p in sorted(glob.glob('/opt/testharness/runs/*-suite-*/output/storamic-ckpt-results.json')):\n"
                "    try: out.append([p.split('/runs/')[1].split('/')[0], json.load(open(p))])\n"
                "    except Exception: pass\n"
                "print(json.dumps(out))\n"
            )
            b64 = base64.b64encode(py_snip.encode("utf-8")).decode("ascii")
            proc = rem.run(f"echo {b64} | base64 -d | python3", capture=True)
            docs = [(s, d) for s, d in json.loads(proc.stdout.strip() or "[]")]
        finally:
            rem.close()

    all_pass, rows = aggregate_result_docs(docs, int_tag)
    print(f"INT_TAG {int_tag}")
    for c in ALL_CASES:
        if c not in rows:
            print(f"{c:24s} NOT-RUN")
            continue
        for rec in rows[c]:
            mark = "PASS" if rec["pass"] else "FAIL"
            print(f"{c:24s} {mark:4s} shard={rec['shard']:34s} prog_exit={rec['prog_exit']} "
                  f"fail={rec['fail_code']} succ={rec['success']} why={rec['why']}")
    print("ALL_PASS" if all_pass else "INCOMPLETE_OR_FAIL")
    return 0 if all_pass else 1


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="action", required=True)

    ln = sub.add_parser("launch", help="launch one or all detached ckpt shards")
    ln.add_argument("--int-tag", required=True, help="built integration tag (e.g. hyp8-mc-ckpt-05)")
    ln.add_argument("--ckpt-src", required=True, help="remote verif/tests/custom path")
    ln.add_argument("--suffix", help="shard suffix (omit with --all-default-shards)")
    ln.add_argument("--all-default-shards", action="store_true", help="launch all 5 default shards (a..e)")
    ln.add_argument("--max-cycles", type=int, default=12000000)
    ln.add_argument("--neg-cycles", type=int, default=600000)
    ln.add_argument("cases", nargs="*", help="cases for single shard")

    ag = sub.add_parser("aggregate", help="aggregate 12-case verdicts across shards")
    ag.add_argument("--int-tag", required=True)
    ag.add_argument("--local-runs-dir", type=Path, help="optional local runs root for offline/unit testing")
    return ap


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.action == "launch":
        if args.all_default_shards:
            rc = 0
            for suffix, cases in DEFAULT_SHARDS:
                rc |= launch_shard(args.int_tag, args.ckpt_src, suffix, cases, args.max_cycles, args.neg_cycles)
            return rc
        if not args.suffix or not args.cases:
            raise SystemExit("launch requires either --all-default-shards or --suffix <id> <case>...")
        return launch_shard(args.int_tag, args.ckpt_src, args.suffix, args.cases, args.max_cycles, args.neg_cycles)
    if args.action == "aggregate":
        return aggregate_remote_or_local(args.int_tag, args.local_runs_dir)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
