#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Execute one verif/net shell script on the testharness host.

Direct ``ssh`` often cannot reuse the key-unlocking machinery embedded in
``testharness_proxy.py`` (especially when invoked from Windows/WSL development
shells). This helper uses the proxy transport itself, uploads the script to a
temporary remote path, executes it with the requested environment, and returns
the remote exit status.
"""
from __future__ import annotations

import argparse
import base64
import os
import shlex
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as th  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--script", type=Path, required=True)
    ap.add_argument("--env", action="append", default=[], metavar="NAME=VALUE")
    ap.add_argument("--host", default=os.environ.get("TH_REMOTE_HOST", th.HOST))
    args = ap.parse_args()

    script = args.script.resolve()
    if not script.is_file():
        raise SystemExit(f"script not found: {script}")

    env_parts = []
    for item in args.env:
        if "=" not in item:
            raise SystemExit(f"--env must be NAME=VALUE, got {item!r}")
        name, value = item.split("=", 1)
        if not name.replace("_", "").isalnum() or name[:1].isdigit():
            raise SystemExit(f"invalid environment name {name!r}")
        env_parts.append(f"{name}={shlex.quote(value)}")

    # Upload the small verif/net helper directory, not only the entrypoint:
    # regression scripts intentionally compose companions such as
    # run_soc_net_lint.sh. Keeping their relative layout makes that contract
    # work the same way locally and on the testharness.
    remote_dir = f"/tmp/g6lc-net-scripts-{os.getpid()}"
    remote_path = f"{remote_dir}/{script.name}"
    remote = th.Remote(args.host)
    try:
        remote.start_master()
        remote.run(f"mkdir -p {shlex.quote(remote_dir)}", check=True, capture=True, timeout=10)
        helpers = sorted(
            path for path in script.parent.iterdir()
            if path.is_file() and path.suffix in {".sh", ".py", ".S", ".c"}
        )
        for helper in helpers:
            helper_remote = f"{remote_dir}/{helper.name}"
            if shutil.which("rsync"):
                remote.push(helper, helper_remote)
            else:
                # Windows development shells often have ssh but not rsync. These
                # validation scripts are small, so use a base64 shell transfer as
                # a dependency-free fallback.
                payload = base64.b64encode(helper.read_bytes()).decode("ascii")
                remote.run(
                    f"printf %s {shlex.quote(payload)} | base64 -d > {shlex.quote(helper_remote)}",
                    check=True,
                    capture=True,
                    timeout=20,
                )
        prefix = " ".join(env_parts)
        if prefix:
            prefix += " "
        proc = remote.run(
            f"{prefix}bash {shlex.quote(remote_path)}",
            check=False,
            timeout=0,
        )
        return proc.returncode
    finally:
        try:
            remote.run(f"rm -rf {shlex.quote(remote_dir)}", check=False, capture=True, timeout=10)
        except Exception:
            pass
        remote.close()


if __name__ == "__main__":
    sys.exit(main())
