#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Poll a remote Storamic checkpoint integration build and auto-launch the 5-shard
12-case verification matrix once results.json reports build_complete.

Usage:
  CKPT_INT_TAG=hyp8-mc-ckpt-05 CKPT_REMOTE_SRC=/opt/testharness/runs/.../verif/tests/custom \
    python3 verif/devtools/harness/ckpt_verify_orchestrator.py
"""
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as tp  # noqa: E402

LAUNCH = Path(__file__).resolve().parent / "launch_ckpt_shards.py"

DEFAULT_SHARDS = [
    ("a", ["flow", "oracle-expect-b"]),
    ("b", ["cold-recovery", "cold-oracle-expect-b"]),
    ("c", ["mh-dual-active", "mh-oracle-peer-b"]),
    ("d", ["skip-boot-cold", "skip-boot-oracle-b"]),
    ("e", ["boot", "presence-drop", "power-good-drop", "hot-swap"]),
]


def build_status(rem, tag: str):
    proc = rem.run(
        f"cat /opt/testharness/runs/{tp.shlex.quote(tag)}/output/results.json 2>/dev/null "
        "| python3 -c 'import sys,json; print(json.load(sys.stdin).get(\"status\",\"\"))' 2>/dev/null || true",
        check=False,
        capture=True,
    )
    out = (proc.stdout or "").strip()
    status = out.splitlines()[-1].strip() if out else ""
    return status, proc.returncode


def main():
    int_tag = os.environ.get("CKPT_INT_TAG", "hyp8-mc-ckpt-05")
    ckpt_src = os.environ.get(
        "CKPT_REMOTE_SRC",
        f"/opt/testharness/runs/{int_tag}/data/mc-ckpt-closure-04/verif/tests/custom",
    )
    rem = None
    while True:
        if rem is None:
            os.environ.pop("SSH_AUTH_SOCK", None)
            os.environ.pop("SSH_AGENT_PID", None)
            try:
                rem = tp.Remote(tp.HOST)
                rem.start_master()
                print("[orch] transport up", flush=True)
            except BaseException as exc:
                print(f"[orch] connect error: {exc}", flush=True)
                rem = None
                time.sleep(30)
                continue
        try:
            st, rc = build_status(rem, int_tag)
        except BaseException as exc:
            print(f"[orch] poll error: {exc}", flush=True)
            rc, st = 1, ""
        if rc != 0:
            try:
                rem.close()
            except BaseException:
                pass
            rem = None
            time.sleep(15)
            continue
        print(f"[orch] {int_tag} status={st!r}", flush=True)
        if st in {"build_complete", "ok"}:
            for suffix, cases in DEFAULT_SHARDS:
                cmd = [sys.executable, str(LAUNCH), int_tag, ckpt_src, suffix, *cases]
                print(f"[orch] launch {' '.join(cmd)}", flush=True)
                subprocess.run(cmd, check=False)
                time.sleep(15)
            print("[orch] all verification shards launched", flush=True)
            return
        if st and st not in {"started", "running", "building"}:
            raise SystemExit(f"[orch] terminal failure status={st}")
        time.sleep(60)


if __name__ == "__main__":
    main()
