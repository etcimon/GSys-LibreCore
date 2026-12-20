#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Refresh a hyp8 source closure in place: copy changed live sources over the
stale closure copies and re-hash manifest.json['files'] so the remote
hash-verification (run_hyp8_integration.py step 1) passes.

Usage: refresh_closure.py [closure_dir] [--repo REPO_ROOT]
"""
import argparse
import hashlib
import json
import shutil
import sys
from pathlib import Path

DEFAULT_REPO = Path(__file__).resolve().parents[4]


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("closure", nargs="?", default="build-platform/workspace/closure-mshr4",
                    help="Closure directory containing manifest.json")
    ap.add_argument("--repo", default=str(DEFAULT_REPO), help="Repository root")
    args = ap.parse_args()

    repo = Path(args.repo).resolve()
    closure = Path(args.closure).resolve()
    manifest_path = closure / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    files = manifest["files"]
    updated, missing_src = [], []
    for rel in sorted(files):
        src = repo / rel
        dst = closure / rel
        if not src.is_file():
            missing_src.append(rel)
            continue
        new_sha = sha256(src)
        old_sha = files[rel]
        if dst.is_file() and sha256(dst) == new_sha and old_sha == new_sha:
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
        files[rel] = new_sha
        updated.append(rel)
    manifest["files"] = files
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"refreshed {len(updated)} file(s); manifest entries={len(files)}; "
          f"no-live-source={len(missing_src)}")
    for rel in updated:
        print("  upd", rel)
    for rel in missing_src[:20]:
        print("  nosrc", rel)
    return 0


if __name__ == "__main__":
    sys.exit(main())
