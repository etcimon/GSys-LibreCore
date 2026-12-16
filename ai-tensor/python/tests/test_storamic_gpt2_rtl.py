# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Opt-in pytest integration for hyp8 + Storamic RTL GPT-2 benchmarks.

Skipped cleanly in standalone hostless CI when ``AI_TENSOR_STORAMIC_RTL_CMD`` /
``AI_TENSOR_STORAMIC_LIVE512_CMD`` are unset (preserving AGENTS.md §1 KD0).
When set, drives the compiled Verilator models directly from ``ai-tensor``.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

pytest.importorskip("torch")

TOOLS_DIR = Path(__file__).resolve().parents[2] / "tools"
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))


@pytest.mark.skipif(
    not os.environ.get("AI_TENSOR_STORAMIC_RTL_CMD"),
    reason="AI_TENSOR_STORAMIC_RTL_CMD unset (hostless CI mode)",
)
def test_storamic_rtl_7format_stack_and_gpt2_e2e():
    import run_gpt2_storamic_rtl_bench as bench

    cmd = os.environ["AI_TENSOR_STORAMIC_RTL_CMD"]
    stack = bench.run_stack_ladder(cmd)
    # On Storamic (~4 cyc/beat C-store tail vs 1 cyc/beat on gen_sim_axi), 8x8x16
    # INT8+residency achieves ~3.37x (and INT4+residency ~4.08x); on 1x512x512
    # decode (below) where B dominates C 128:1, Storamic residency exceeds 50x.
    assert stack["int8_res_speedup_vs_fp32"] >= 3.2
    assert stack["int4_res_speedup_vs_fp32"] >= 3.8
    e2e = bench.run_gpt2_end_to_end_rtl(cmd)
    assert e2e["fallback_calls"] == 0
    assert e2e["total_cycle_speedup_x"] > 2.5
    assert e2e["warm_decode_step_speedup_x"] > 2.5
    assert e2e["logit_cosine_vs_fp32"] > 0.99


@pytest.mark.skipif(
    not os.environ.get("AI_TENSOR_STORAMIC_LIVE512_CMD"),
    reason="AI_TENSOR_STORAMIC_LIVE512_CMD unset (hostless CI mode)",
)
def test_storamic_rtl_live512_gpt2_decode_and_power_cut_restore():
    import run_gpt2_storamic_rtl_bench as bench

    cmd = os.environ["AI_TENSOR_STORAMIC_LIVE512_CMD"]
    res = bench.run_live512_gpt2_decode_panels(cmd)
    assert res["decode_1x512x512_speedup_x"] >= 50.0
    assert res["dual_slot_2x256x512_speedup_x"] >= 35.0
    assert res["d_model_768_va_panels_bit_exact"] is True
