#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""High-level GPT-2 & VA-Turbo RTL benchmark suite over hyp8 + Storamic SV.

Drives the compiled hyp8 ``tb_g6lc_ai_storamic_island`` Verilator binaries
(with ``StoramicEn=1`` and LiteDRAM excluded) directly from ``ai-tensor`` to
reproduce and verify the cycle-count reduction benchmarks described in the
top-level ``README.md`` and ``ai-tensor/architecture/APPROXIMATION.md``:

  1. 7-Format + VA-Turbo Residency Cycle-Reduction Stack (``m=8, n=8, k=16``,
     ``PeLanes=8``): FP32 cold -> FP32 resident -> BF16 / FP16 (lm_head) ->
     FP8 E4M3/E5M2 -> INT8 cold -> INT8 resident (~4.8x+ RTL PMU cycle reduction)
     -> INT4, with bit-exact / RNE verification against ``gemm_native``.
  2. Live 512-MAC/cycle GPT-2 Decode Residency & Two-Slot ``va_panels``
     (``PeLanes=512, AccTile=1024x512x512, ReuseBSlots=2``):
       * ``1x512x512`` INT8 decode: cold Storamic load vs resident B (>50x RTL
         ``PMU_CYCLES`` reduction, ``LB`` phase cycles -> 0, ``r_beats`` 32,832 -> 64).
       * ``distilgpt2`` ``d_model=768`` two-panel decode (``1x768x512`` split via
         ``choose_va_blocking`` into ``512x512`` + ``256x512``): proves both panels
         co-reside in ``ReuseBSlots=2`` across autoregressive tokens without eviction.
       * Storamic ST-025 ``save -> power_cut -> restore``: proves GPT-2 weight
         panels survive simulated power loss in Storamic without host reload.
  3. End-to-End PyTorch ``GPT2LMHeadModel`` Autoregressive KV-Cache Inference
     on Live hyp8 + Storamic RTL: compares unoptimized FP32 K-chained baseline
     (``quant="none"``) against the ``distilgpt2-va-select.json`` winning recipe
     (``quant="int8-dynamic", group_k=128`` on transformer blocks + ``FP16``
     ``lm_head`` + ``FLAG_REUSE_B`` weight residency across decode tokens).
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
from pathlib import Path
from typing import Dict, List

import torch
from torch import nn

from ai_tensor import torch_backend as tb
from ai_tensor.c_abi import (
    AI_FMT_BF16,
    AI_FMT_FP16,
    AI_FMT_FP32,
    AI_FMT_FP8_E4M3,
    AI_FMT_FP8_E5M2,
    AI_FMT_INT,
    AI_FMT_INT4,
    NUMFMT_NAMES,
)
from ai_tensor.device import choose_va_blocking, tile_gemm
from ai_tensor.numfmt import gemm_native, pack_bits
from ai_tensor.storamic_rtl import DRAM_BASE, STORAMIC_MAGIC, StoramicRtlDevice


def run_stack_ladder(fp8_cmd: str, *, expect_storamic: bool = True) -> Dict[str, object]:
    """Benchmark 1: 7-format + residency stack at m=8, n=8, k=16 (PeLanes=8)."""
    m, n, k = 8, 8, 16
    pa = DRAM_BASE + 0x01000
    pb = DRAM_BASE + 0x02000
    pc = DRAM_BASE + 0x03000

    rows_out: List[Dict[str, object]] = []
    with StoramicRtlDevice(fp8_cmd, window_bytes=0x200000) as dev:
        if expect_storamic:
            assert dev.ctrl_id == STORAMIC_MAGIC, f"expected STRM magic, got {dev.ctrl_id:#x}"
        else:
            assert dev.ctrl_id == 0, f"expected gate-off ctrl_id=0, got {dev.ctrl_id:#x}"
        assert dev.caps().dtype_mask == 0x00FB, f"unexpected dtype_mask {dev.caps().dtype_mask:#x}"
        assert dev.caps().accumulate is True

        cases = [
            ("fp32_cold", AI_FMT_FP32, False),
            ("fp32_resident_ab", AI_FMT_FP32, True),
            ("bf16_cold", AI_FMT_BF16, False),
            ("fp16_cold", AI_FMT_FP16, False),
            ("fp8_e4m3_cold", AI_FMT_FP8_E4M3, False),
            ("fp8_e5m2_cold", AI_FMT_FP8_E5M2, False),
            ("int8_cold", AI_FMT_INT, False),
            ("int8_resident_b", AI_FMT_INT, "b_only"),
            ("int8_resident_ab", AI_FMT_INT, True),
            ("int4_cold", AI_FMT_INT4, False),
            ("int4_resident_ab", AI_FMT_INT4, True),
        ]

        for name, fmt, res_mode in cases:
            if fmt in (AI_FMT_INT, AI_FMT_INT4):
                mask = 0xF if fmt == AI_FMT_INT4 else 0xFF
                a_vals = [[(((i + t) % 5) - 2) & mask for t in range(k)] for i in range(m)]
                b_vals = [[(((j * 3 + t) % 5) - 2) & mask for t in range(k)] for j in range(n)]
            elif fmt in (AI_FMT_FP8_E4M3, AI_FMT_FP8_E5M2):
                code_one = 0x38 if fmt == AI_FMT_FP8_E4M3 else 0x3C
                a_vals = [[code_one for _ in range(k)] for _ in range(m)]
                b_vals = [[code_one for _ in range(k)] for _ in range(n)]
            elif fmt == AI_FMT_FP16:
                a_vals = [[0x3C00 for _ in range(k)] for _ in range(m)]
                b_vals = [[0x4000 if (j + t) % 2 == 0 else 0x3C00 for t in range(k)] for j in range(n)]
            elif fmt == AI_FMT_BF16:
                a_vals = [[0x3F80 for _ in range(k)] for _ in range(m)]
                b_vals = [[0x4000 if (j + t) % 2 == 0 else 0x3F80 for t in range(k)] for j in range(n)]
            else:
                one = struct.unpack("<I", struct.pack("<f", 1.0))[0]
                two = struct.unpack("<I", struct.pack("<f", 2.0))[0]
                a_vals = [[one for _ in range(k)] for _ in range(m)]
                b_vals = [[two if (j + t) % 2 == 0 else one for t in range(k)] for j in range(n)]

            a_bytes = pack_bits(a_vals, fmt)
            b_bytes = pack_bits(b_vals, fmt)
            ref_c = gemm_native(a_bytes, b_bytes, m, n, k, fmt, dtype_mask=0x00FB)

            if not res_mode:
                dev.bump_reuse_epoch()
                dev.mem_write(pa, a_bytes)
                dev.mem_write(pb, b_bytes)
                rec = dev.submit_raw(m, n, k, fmt, pa, pb, pc, reuse_a=False, reuse_b=False)
            elif res_mode == "b_only":
                rec = dev.submit_raw(m, n, k, fmt, pa, pb, pc, reuse_a=False, reuse_b=True)
            else:
                rec = dev.submit_raw(m, n, k, fmt, pa, pb, pc, reuse_a=True, reuse_b=True)

            got_c = dev.mem_read(pc, m * n * 4)
            assert got_c == ref_c, f"{name}: RTL C mismatch against gemm_native reference"
            rows_out.append(
                {
                    "case": name,
                    "format": NUMFMT_NAMES[fmt],
                    "pmu_cycles": rec.pmu_cycles,
                    "r_beats": rec.r_beats,
                    "w_beats": rec.w_beats,
                    "la_cycles": rec.la_cycles,
                    "lb_cycles": rec.lb_cycles,
                    "mac_cycles": rec.mac_cycles,
                    "stc_cycles": rec.stc_cycles,
                }
            )

    by_name = {r["case"]: r for r in rows_out}
    fp32_base = int(by_name["fp32_cold"]["pmu_cycles"])
    for r in rows_out:
        r["speedup_vs_fp32_cold"] = round(fp32_base / max(1, int(r["pmu_cycles"])), 3)

    assert by_name["fp32_cold"]["pmu_cycles"] > by_name["fp32_resident_ab"]["pmu_cycles"]
    assert by_name["fp32_cold"]["pmu_cycles"] > by_name["fp16_cold"]["pmu_cycles"]
    assert by_name["fp16_cold"]["pmu_cycles"] > by_name["int8_cold"]["pmu_cycles"]
    assert by_name["int8_cold"]["pmu_cycles"] > by_name["int8_resident_b"]["pmu_cycles"]
    assert by_name["int8_resident_b"]["pmu_cycles"] > by_name["int8_resident_ab"]["pmu_cycles"]
    assert by_name["int8_resident_ab"]["pmu_cycles"] > by_name["int4_resident_ab"]["pmu_cycles"]
    assert by_name["int8_resident_ab"]["r_beats"] == 0

    return {
        "fp32_cold_cycles": fp32_base,
        "int8_cold_cycles": by_name["int8_cold"]["pmu_cycles"],
        "int8_resident_ab_cycles": by_name["int8_resident_ab"]["pmu_cycles"],
        "int4_resident_ab_cycles": by_name["int4_resident_ab"]["pmu_cycles"],
        "int8_res_speedup_vs_fp32": by_name["int8_resident_ab"]["speedup_vs_fp32_cold"],
        "int4_res_speedup_vs_fp32": by_name["int4_resident_ab"]["speedup_vs_fp32_cold"],
        "ladder": rows_out,
    }


def run_live512_gpt2_decode_panels(live512_cmd: str) -> Dict[str, object]:
    """Benchmark 2: Live 512-MAC/cycle GPT-2 decode residency + 2-slot half-panels + ST-025."""
    pa = DRAM_BASE + 0x002000
    pb0 = DRAM_BASE + 0x010000  # 512x512 panel (256 KiB; also holds 256x512 half-panel 0)
    pb1 = DRAM_BASE + 0x050000  # 256x512 panel (128 KiB; half-panel 1)
    pc0 = DRAM_BASE + 0x078000
    pc1 = DRAM_BASE + 0x07A000

    with StoramicRtlDevice(live512_cmd, window_bytes=0x0A0000) as dev:
        assert dev.ctrl_id == STORAMIC_MAGIC
        caps = dev.caps()
        assert caps.macs_per_cycle == 512
        assert (caps.acc_tile_m, caps.acc_tile_n, caps.acc_tile_k) == (1024, 512, 512)

        torch.manual_seed(42)
        a_t0 = torch.randint(-3, 4, (1, 512), dtype=torch.int8)
        a_t1 = torch.randint(-3, 4, (1, 512), dtype=torch.int8)
        w_768 = torch.randint(-3, 4, (768, 512), dtype=torch.int8)

        # Verify ai-tensor choose_va_blocking splits d_model=768 into 512x512 + 256x512
        bm, bn, bk = choose_va_blocking(
            1, 768, 512, caps.acc_tile_m, caps.acc_tile_n, caps.acc_tile_k, caps.macs_per_cycle
        )
        tiles = tile_gemm(1, 768, 512, bm, bn, bk)
        assert [(tn, tk) for (_, _, _, _, tn, tk) in tiles] == [(512, 512), (256, 512)]

        w_p0 = w_768[:512, :].contiguous()
        w_p1 = w_768[512:, :].contiguous()
        dev.mem_write(pa, bytes(a_t0.view(torch.uint8).reshape(-1).tolist()))
        dev.mem_write(pb0, bytes(w_p0.view(torch.uint8).reshape(-1).tolist()))
        dev.mem_write(pb1, bytes(w_p1.view(torch.uint8).reshape(-1).tolist()))

        # --- 2A: Single 1x512x512 GPT-2 Decode Panel (cold token 0 -> resident token 1) ---
        rec_512_cold = dev.submit_raw(1, 512, 512, AI_FMT_INT, pa, pb0, pc0, reuse_b=True)
        dev.mem_write(pa, bytes(a_t1.view(torch.uint8).reshape(-1).tolist()))
        rec_512_res = dev.submit_raw(1, 512, 512, AI_FMT_INT, pa, pb0, pc0, reuse_b=True)
        assert rec_512_res.lb_cycles == 0 and rec_512_res.r_beats == 64

        # --- 2B: Two-Slot ReuseBSlots=2 Co-Residency (two 1x256x512 half-panels alternating)
        # On the integer strip (MaxElementBytes=1), BankB = 512x512 = 256 KiB and each of the
        # two ReuseBSlots halves is 256x512 = 128 KiB (small_c=1), so two 256x512 panels
        # co-reside across tokens without evicting each other.
        dev.bump_reuse_epoch()
        dev.mem_write(pa, bytes(a_t0.view(torch.uint8).reshape(-1).tolist()))
        rec_h0_cold = dev.submit_raw(1, 256, 512, AI_FMT_INT, pa, pb0, pc0, reuse_b=True)
        rec_h1_cold = dev.submit_raw(1, 256, 512, AI_FMT_INT, pa, pb1, pc1, reuse_b=True)
        dev.mem_write(pa, bytes(a_t1.view(torch.uint8).reshape(-1).tolist()))
        rec_h0_res = dev.submit_raw(1, 256, 512, AI_FMT_INT, pa, pb0, pc0, reuse_b=True)
        rec_h1_res = dev.submit_raw(1, 256, 512, AI_FMT_INT, pa, pb1, pc1, reuse_b=True)
        assert rec_h0_res.lb_cycles == 0 and rec_h1_res.lb_cycles == 0, "expected 0 B-load cycles on 2-slot half-panel hit"
        assert rec_h0_res.r_beats == 64 and rec_h1_res.r_beats == 64

        # Verify bit-exact C[1, 768] for full d_model=768 (512 + 256) against PyTorch int32
        c0_512 = dev.submit_raw(1, 512, 512, AI_FMT_INT, pa, pb0, pc0, reuse_b=False)
        assert c0_512.status == 0
        c0_raw = dev.mem_read(pc0, 512 * 4)
        c1_raw = dev.mem_read(pc1, 256 * 4)
        c_got = torch.tensor(
            list(struct.unpack("<512i", c0_raw)) + list(struct.unpack("<256i", c1_raw)),
            dtype=torch.int32,
        )
        c_ref = (a_t1.to(torch.int32) @ w_768.to(torch.int32).T).reshape(-1)
        assert torch.equal(c_got, c_ref), "1x768x512 GPT-2 decode output mismatch vs PyTorch"

        # --- 2C: Storamic ST-025 Save -> Power-Cut -> Restore of GPT-2 Weight Panels ---
        save_cy = dev.checkpoint_save()
        cut_cy = dev.checkpoint_power_cut()
        assert dev.mem_read(pb1, 32) == bytes(32), "power cut must zero live Storamic RAM"
        restore_cy = dev.checkpoint_restore()
        dev.bump_reuse_epoch()  # invalidate island SRAM cache to force Storamic reload
        rec_post_restore = dev.submit_raw(1, 256, 512, AI_FMT_INT, pa, pb1, pc1, reuse_b=False)
        c1_post = torch.tensor(list(struct.unpack("<256i", dev.mem_read(pc1, 256 * 4))), dtype=torch.int32)
        assert torch.equal(c1_post, c_ref[512:]), "post-restore Storamic GPT-2 weights mismatch"

        single_speedup = rec_512_cold.pmu_cycles / max(1, rec_512_res.pmu_cycles)
        dual_cold = rec_h0_cold.pmu_cycles + rec_h1_cold.pmu_cycles
        dual_res = rec_h0_res.pmu_cycles + rec_h1_res.pmu_cycles
        dual_speedup = dual_cold / max(1, dual_res)
        assert single_speedup >= 50.0, f"expected >=50x 1x512x512 speedup, got {single_speedup:.2f}x"
        assert dual_speedup >= 35.0, f"expected >=35x dual-slot 2x(1x256x512) speedup, got {dual_speedup:.2f}x"

        return {
            "decode_1x512x512_cold_cycles": rec_512_cold.pmu_cycles,
            "decode_1x512x512_resident_cycles": rec_512_res.pmu_cycles,
            "decode_1x512x512_speedup_x": round(single_speedup, 2),
            "decode_1x512x512_cold_r_beats": rec_512_cold.r_beats,
            "decode_1x512x512_resident_r_beats": rec_512_res.r_beats,
            "dual_slot_2x256x512_cold_cycles": dual_cold,
            "dual_slot_2x256x512_resident_cycles": dual_res,
            "dual_slot_2x256x512_speedup_x": round(dual_speedup, 2),
            "d_model_768_va_panels_bit_exact": True,
            "storamic_save_cycles": save_cy,
            "storamic_cut_cycles": cut_cy,
            "storamic_restore_cycles": restore_cy,
            "post_restore_verified_cycles": rec_post_restore.pmu_cycles,
        }


def run_gpt2_end_to_end_rtl(fp8_cmd: str) -> Dict[str, object]:
    """Benchmark 3: End-to-end PyTorch GPT-2 model through AiTensorLinear on Storamic RTL."""
    from transformers import GPT2Config, GPT2LMHeadModel

    torch.manual_seed(7)
    # GPT-2 causal LM with K=32 (> AccTileK=16 on the 8-lane 7-format model) so:
    #   * Baseline FP32 exercises hardware accmode=01 K-chaining across all projections + lm_head
    #   * Optimized distilgpt2-va-select recipe runs INT8 group_k=16 on all transformer blocks
    #     + FP16 K-chained lm_head + VA-Turbo FLAG_REUSE_B weight residency across decode steps!
    cfg = GPT2Config(
        n_embd=32,
        n_head=4,
        n_inner=64,
        n_layer=2,
        n_positions=32,
        vocab_size=48,
        bos_token_id=0,
        eos_token_id=1,
        resid_pdrop=0.0,
        embd_pdrop=0.0,
        attn_pdrop=0.0,
    )
    base_model = GPT2LMHeadModel(cfg).eval()
    prompt = torch.tensor([[3, 11, 19, 27]], dtype=torch.long)
    decode_steps = 3

    def greedy_kv_decode(model: GPT2LMHeadModel, dev: StoramicRtlDevice | None = None):
        if dev is not None:
            dev.clear_records()
        tokens = prompt.clone()
        past = None
        first_logits = None
        decode_step_cycles: List[int] = []
        with torch.no_grad():
            for step in range(decode_steps + 1):
                before_cy = dev.total_pmu_cycles() if dev is not None else 0
                inp = tokens if past is None else tokens[:, -1:]
                out = model(input_ids=inp, past_key_values=past, use_cache=True)
                past = out.past_key_values
                if step == 0:
                    first_logits = out.logits[:, -1, :].float().clone()
                    prefill_cy = dev.total_pmu_cycles() if dev is not None else 0
                else:
                    if dev is not None:
                        decode_step_cycles.append(dev.total_pmu_cycles() - before_cy)
                nxt = out.logits[:, -1, :].argmax(dim=-1, keepdim=True)
                tokens = torch.cat([tokens, nxt], dim=-1)
        return tokens, first_logits, prefill_cy if dev is not None else 0, decode_step_cycles

    # Pure PyTorch FP32 reference
    ref_tokens, ref_logits, _, _ = greedy_kv_decode(base_model)

    # Run A: Unoptimized FP32 baseline on Storamic RTL (accmode=01 K-chained, cold weights)
    import copy

    m_fp32 = copy.deepcopy(base_model).eval()
    with StoramicRtlDevice(fp8_cmd, window_bytes=0x200000, reuse_weights=False) as dev_fp32:
        rep_fp32 = tb.replace_linear(m_fp32, dev_fp32, quant="none", allow_fallback=False)
        # Untied lm_head clone so lm_head also executes on the island
        m_fp32.lm_head = tb.AiTensorLinear(
            nn.Linear(cfg.n_embd, cfg.vocab_size, bias=False),
            dev_fp32,
            quant="none",
            allow_fallback=False,
            stats=rep_fp32.stats,
        )
        # Copy exact tied embedding weights into the Linear wrapper before repacking
        lin_head_fp32 = nn.Linear(cfg.n_embd, cfg.vocab_size, bias=False)
        lin_head_fp32.weight.data.copy_(base_model.lm_head.weight.detach())
        m_fp32.lm_head = tb.AiTensorLinear(
            lin_head_fp32, dev_fp32, quant="none", allow_fallback=False, stats=rep_fp32.stats
        )

        fp32_tokens, fp32_logits, fp32_prefill_cy, fp32_dec_cy = greedy_kv_decode(m_fp32, dev_fp32)
        fp32_total_cy = dev_fp32.total_pmu_cycles()
        fp32_total_r = dev_fp32.total_r_beats()
        fp32_jobs = len(dev_fp32.records)
        assert rep_fp32.stats.fallback_calls == 0
        assert torch.equal(fp32_tokens, ref_tokens), "RTL FP32 GPT-2 greedy tokens diverged from torch"
        assert float((fp32_logits - ref_logits).abs().max().item()) < 1e-4

    # Run B: README / distilgpt2-va-select Winning Recipe on Storamic RTL:
    #   INT8 dynamic K-grouped transformer blocks + FP16 K-chained lm_head + VA-Turbo weight residency
    m_opt = copy.deepcopy(base_model).eval()
    with StoramicRtlDevice(fp8_cmd, window_bytes=0x200000, reuse_weights=True) as dev_opt:
        rep_opt = tb.replace_linear(
            m_opt,
            dev_opt,
            quant="int8-dynamic",
            group_k=16,
            skip=("lm_head",),
            allow_fallback=False,
        )
        lin_head_fp16 = nn.Linear(cfg.n_embd, cfg.vocab_size, bias=False)
        lin_head_fp16.weight.data.copy_(base_model.lm_head.weight.detach())
        m_opt.lm_head = tb.AiTensorLinear(
            lin_head_fp16,
            dev_opt,
            quant="fp16",
            allow_fallback=False,
            stats=rep_opt.stats,
        )

        opt_tokens, opt_logits, opt_prefill_cy, opt_dec_cy = greedy_kv_decode(m_opt, dev_opt)
        opt_total_cy = dev_opt.total_pmu_cycles()
        opt_total_r = dev_opt.total_r_beats()
        opt_jobs = len(dev_opt.records)
        decode_codes = [r.committed_code for r in dev_opt.records if r.m == 1]
        assert rep_opt.stats.fallback_calls == 0

    cos = float(
        torch.nn.functional.cosine_similarity(
            opt_logits.reshape(1, -1), ref_logits.reshape(1, -1)
        ).item()
    )
    assert cos > 0.99, f"expected cosine > 0.99 on INT8+FP16-head GPT-2, got {cos:.6f}"
    total_speedup = fp32_total_cy / max(1, opt_total_cy)
    warm_decode_speedup = fp32_dec_cy[-1] / max(1, opt_dec_cy[-1])
    r_beat_reduction = fp32_total_r / max(1, opt_total_r)
    assert total_speedup > 2.5, f"expected >2.5x end-to-end GPT-2 cycle speedup, got {total_speedup:.2f}x"
    assert warm_decode_speedup > 2.5, f"expected >2.5x warm decode step speedup, got {warm_decode_speedup:.2f}x"

    return {
        "layers_offloaded": len(rep_opt.replaced) + 1,
        "fallback_calls": rep_opt.stats.fallback_calls,
        "fp32_baseline": {
            "jobs": fp32_jobs,
            "total_pmu_cycles": fp32_total_cy,
            "prefill_cycles": fp32_prefill_cy,
            "decode_step_cycles": fp32_dec_cy,
            "total_r_beats": fp32_total_r,
        },
        "int8_g_fp16_lmhead_resident": {
            "jobs": opt_jobs,
            "total_pmu_cycles": opt_total_cy,
            "prefill_cycles": opt_prefill_cy,
            "decode_step_cycles": opt_dec_cy,
            "total_r_beats": opt_total_r,
            "m1_policy_decode_commits": sum(1 for c in decode_codes if c == 3),
        },
        "total_cycle_speedup_x": round(total_speedup, 3),
        "warm_decode_step_speedup_x": round(warm_decode_speedup, 3),
        "read_beat_reduction_x": round(r_beat_reduction, 3),
        "logit_cosine_vs_fp32": round(cos, 6),
        "greedy_token_match": bool(torch.equal(opt_tokens, ref_tokens)),
    }


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--fp8-cmd", required=True, help="command for 8-lane 7-format Storamic +server binary")
    ap.add_argument("--live512-cmd", required=True, help="command for 512-MAC live decode Storamic +server binary")
    ap.add_argument("--sim-fp8-cmd", default=None, help="optional StoramicEn=0 reference +server binary")
    ap.add_argument("--out", type=Path, default=None)
    args = ap.parse_args(argv)

    report: Dict[str, object] = {
        "schema": "ai-tensor.storamic-gpt2-rtl-bench.v1",
        "backend": "hyp8-ai-island + g6lc_storamic_attach (ProfileModel, LiteDRAM excluded)",
    }
    if args.sim_fp8_cmd:
        report["va_turbo_stack_8x8x16_sim_axi_gate_off"] = run_stack_ladder(
            args.sim_fp8_cmd, expect_storamic=False
        )
    report["va_turbo_stack_8x8x16_storamic"] = run_stack_ladder(args.fp8_cmd, expect_storamic=True)
    report["live_512mac_gpt2_decode_residency"] = run_live512_gpt2_decode_panels(args.live512_cmd)
    report["pytorch_gpt2_kv_decode_e2e"] = run_gpt2_end_to_end_rtl(args.fp8_cmd)
    text = json.dumps(report, indent=2)
    print(text)
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
