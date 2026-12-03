#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build a manifest-pinned hyp8 source closure for remote network validation.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
OUT=${1:?usage: build_netboot_closure.sh <closure-out-dir>}

cd "$ROOT"
exec "${PYTHON:-python3}" "$ROOT/verif/regress/remote/hyp8/build_closure.py" "$OUT"
