# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Live RPC adapter driving the compiled hyp8 + Storamic SystemVerilog RTL model.

Package independence (AGENTS.md §1 KD0): this module has zero compile- or
import-time dependency on monorepo paths or Verilator. Callers supply an
explicit command/binary path (or set ``AI_TENSOR_STORAMIC_RTL_CMD``) pointing at
a compiled ``Vtb_g6lc_ai_storamic_island +server`` executable.

Exposes :class:`StoramicRtlDevice`, which implements the exact ``Device``
surface consumed by :class:`ai_tensor.torch_backend.AiTensorLinear` and
:func:`ai_tensor.torch_backend.replace_linear`, while recording hardware
``PMU_CYCLES``, ``PMU_R_BEATS``, ``PMU_W_BEATS``, ``{LA, LB, MAC, STC}`` phase
counters, policy-codec snapshots, and VA-Turbo exact weight-panel residency hits
on the Storamic-backed island.
"""

from __future__ import annotations

import hashlib
import os
import shlex
import subprocess
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Sequence, Tuple

from .c_abi import FLAG_ACCMODE_SHIFT, FLAG_NUMFMT_SHIFT, NUMFMT_ELEM_BYTES
from .device import Caps, Pmu, pack_gemm_desc
from .policy import FLAG_REUSE_A, FLAG_REUSE_B, REG_REUSE_EPOCH

DRAM_BASE = 0x8000_0000
STORAMIC_MAGIC = 0x5354_524D  # "STRM"


@dataclass(frozen=True)
class RtlJobRecord:
    """Hardware telemetry captured from one real RTL GEMM descriptor submission."""

    ticket: int
    status: int
    m: int
    n: int
    k: int
    numfmt: int
    accumulate: bool
    reuse_a: bool
    reuse_b: bool
    pmu_cycles: int
    r_beats: int
    w_beats: int
    la_cycles: int
    lb_cycles: int
    mac_cycles: int
    stc_cycles: int
    policy_code: int
    policy_word: int
    policy_topo: int
    policy_event: int
    wall_cycles: int

    @property
    def committed_code(self) -> int:
        return (self.policy_code >> 5) & 0x7

    @property
    def next_code(self) -> int:
        return (self.policy_code >> 8) & 0x7

    @property
    def topo_applied(self) -> bool:
        return bool((self.policy_topo >> 22) & 1)


def _parse_kv(tokens: Sequence[str]) -> Dict[str, int]:
    out: Dict[str, int] = {}
    for tok in tokens:
        if "=" not in tok:
            continue
        k, v = tok.split("=", 1)
        out[k] = int(v, 0)
    return out


class StoramicRtlDevice:
    """Hardware-backed ``Device`` speaking line-RPC to ``Vtb_g6lc_ai_storamic_island +server``."""

    def __init__(
        self,
        server_cmd: Optional[Sequence[str] | str] = None,
        *,
        window_bytes: int = 0x200000,
        reuse_weights: bool = False,
        fetch_descriptors: bool = False,
    ) -> None:
        if server_cmd is None:
            env_cmd = os.environ.get("AI_TENSOR_STORAMIC_RTL_CMD", "").strip()
            if not env_cmd:
                raise RuntimeError("server_cmd not provided and AI_TENSOR_STORAMIC_RTL_CMD unset")
            argv = shlex.split(env_cmd)
        elif isinstance(server_cmd, str):
            argv = shlex.split(server_cmd)
        else:
            argv = list(server_cmd)

        self.backend = "storamic-rtl"
        self.window_bytes = int(window_bytes)
        self.reuse_weights = bool(reuse_weights)
        self.fetch_descriptors = bool(fetch_descriptors)
        self._proc = subprocess.Popen(
            argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self._ticket = 1
        self._epoch = 1
        self._records: List[RtlJobRecord] = []
        self._last_pmu = Pmu()
        # Dedicated Storamic memory layout inside [DRAM_BASE, DRAM_BASE + window_bytes):
        #   +0x000800 : 64 B descriptor fetch slot
        #   +0x001000 : activation A scratch
        #   +0x080000 : output C scratch
        #   +0x100000..end : pinned weight panels (or dynamic B scratch)
        self._desc_addr = DRAM_BASE + 0x000800
        self._a_addr = DRAM_BASE + 0x002000
        self._c_addr = DRAM_BASE + 0x080000
        self._b_base = DRAM_BASE + 0x100000
        self._b_cursor = self._b_base
        # Map sha256(b_bytes, n, k, ldb, numfmt) -> (b_addr, loaded_in_storamic)
        self._pinned_b: Dict[bytes, int] = {}
        # Simulated 2-slot LRU mirror of resident B keys so we know when to set FLAG_REUSE_B
        # (even if we set FLAG_REUSE_B unconditionally for pinned panels, hardware safely
        # fetches on miss and skips on hit!).
        self.ctrl_id = 0
        self._caps = self._init_hardware()

    def _rpc(self, line: str) -> str:
        if self._proc.stdin is None or self._proc.stdout is None:
            raise RuntimeError("RTL server pipe closed")
        self._proc.stdin.write(line + "\n")
        self._proc.stdin.flush()
        while True:
            resp = self._proc.stdout.readline()
            if not resp:
                rc = self._proc.poll()
                raise RuntimeError(f"RTL server EOF (rc={rc}) on command {line.split()[0]!r}")
            resp = resp.strip()
            if resp.startswith("OK"):
                return resp
            if resp.startswith("ERR"):
                raise RuntimeError(f"RTL server error on {line.split()[0]!r}: {resp}")
            # Ignore simulation $display lines (e.g. [equiv], MW_W/MW_R) on stdout.

    def _init_hardware(self) -> Caps:
        cap_line = self._rpc("CAPS")
        kv = _parse_kv(cap_line.split()[2:])
        self.ctrl_id = kv.get("ctrl_id", 0)
        blk = kv["block_mnk"]
        acc_m = 1 << (blk & 0xF)
        acc_n = 1 << ((blk >> 4) & 0xF)
        acc_k = 1 << ((blk >> 8) & 0xF)
        caps = Caps(
            acc_tile_m=acc_m,
            acc_tile_n=acc_n,
            acc_tile_k=acc_k,
            macs_per_cycle=kv["macs"],
            noc_width=kv["noc_width"],
            clusters=kv["clusters"],
            compute_ref=False,
            dtype_mask=kv["dtype_mask"],
            accumulate=bool(kv["accmode"] & 1),
            bank_a_bytes=kv["bank_a_bytes"],
            bank_b_bytes=kv["bank_b_bytes"],
        )
        # Enable island (CTL=1) & program queue-0 AI-3 region over the Storamic window
        self.reg_write(0x0100, 1)
        self._rpc(f"REGION 0 {DRAM_BASE:x} {DRAM_BASE + self.window_bytes:x} 3")
        self.reg_write(REG_REUSE_EPOCH, self._epoch)
        return caps

    def close(self) -> None:
        if self._proc.poll() is None:
            try:
                self._rpc("QUIT")
            except Exception:
                pass
            try:
                self._proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self._proc.kill()

    def __enter__(self) -> "StoramicRtlDevice":
        return self

    def __exit__(self, *_exc) -> None:
        self.close()

    def caps(self) -> Caps:
        return self._caps

    def pmu(self) -> Pmu:
        return self._last_pmu

    @property
    def records(self) -> List[RtlJobRecord]:
        return self._records

    def clear_records(self) -> None:
        self._records.clear()

    def total_pmu_cycles(self) -> int:
        return sum(r.pmu_cycles for r in self._records)

    def total_r_beats(self) -> int:
        return sum(r.r_beats for r in self._records)

    def total_w_beats(self) -> int:
        return sum(r.w_beats for r in self._records)

    def reg_write(self, addr: int, data: int) -> None:
        self._rpc(f"REG_WR {addr:x} {data & 0xFFFFFFFF:x}")

    def reg_read(self, addr: int) -> int:
        resp = self._rpc(f"REG_RD {addr:x}")
        return int(resp.split()[1], 0)

    def bump_reuse_epoch(self) -> int:
        self._epoch = (self._epoch + 1) & 0xFFFFFFFF
        self.reg_write(REG_REUSE_EPOCH, self._epoch)
        return self._epoch

    def mem_write(self, addr: int, data: bytes) -> None:
        if not data:
            return
        # Stream in 32 KiB hex chunks to keep single-line RPC buffers compact
        step = 32768
        for off in range(0, len(data), step):
            chunk = data[off : off + step]
            self._rpc(f"MEM_WR {addr + off:x} {chunk.hex()}")

    def mem_read(self, addr: int, nbytes: int) -> bytes:
        if nbytes <= 0:
            return b""
        out = bytearray()
        step = 32768
        for off in range(0, nbytes, step):
            take = min(step, nbytes - off)
            resp = self._rpc(f"MEM_RD {addr + off:x} {take}")
            out.extend(bytes.fromhex(resp.split()[1]))
        return bytes(out)

    def checkpoint_save(self) -> int:
        return _parse_kv(self._rpc("CKPT save").split()[1:])["cycles"]

    def checkpoint_power_cut(self) -> int:
        return _parse_kv(self._rpc("CKPT cut").split()[1:])["cycles"]

    def checkpoint_restore(self) -> int:
        return _parse_kv(self._rpc("CKPT restore").split()[1:])["cycles"]

    def _stage_b(self, b_bytes: bytes, n: int, k: int, ldb: int, numfmt: int) -> Tuple[int, bool]:
        if not self.reuse_weights:
            self.mem_write(self._b_base, b_bytes)
            return self._b_base, False
        digest = hashlib.sha256(
            f"{n}:{k}:{ldb}:{numfmt}:".encode() + b_bytes
        ).digest()
        if digest in self._pinned_b:
            return self._pinned_b[digest], True
        aligned = (len(b_bytes) + 63) & ~63
        if self._b_cursor + aligned <= DRAM_BASE + self.window_bytes:
            addr = self._b_cursor
            self._b_cursor += aligned
            self.mem_write(addr, b_bytes)
            self._pinned_b[digest] = addr
            return addr, True
        # Window full fallback: overwrite scratch base without pinning
        self.mem_write(self._b_base, b_bytes)
        return self._b_base, False

    def submit_raw(
        self,
        m: int,
        n: int,
        k: int,
        numfmt: int,
        pa: int,
        pb: int,
        pc: int,
        *,
        lda: Optional[int] = None,
        ldb: Optional[int] = None,
        accumulate: bool = False,
        reuse_a: bool = False,
        reuse_b: bool = False,
        fetch: Optional[bool] = None,
        ticket: Optional[int] = None,
    ) -> RtlJobRecord:
        eff_lda = k if lda is None else int(lda)
        eff_ldb = k if ldb is None else int(ldb)
        flags = (int(numfmt) & 0x7) << FLAG_NUMFMT_SHIFT
        if accumulate:
            flags |= 1 << FLAG_ACCMODE_SHIFT
        if reuse_a:
            flags |= FLAG_REUSE_A
        if reuse_b:
            flags |= FLAG_REUSE_B
        desc = pack_gemm_desc(
            m, n, k, pa, pb, pc, 0, flags, lda=eff_lda, ldb=eff_ldb
        )
        if ticket is None:
            use_ticket = self._ticket
            self._ticket = (self._ticket % 0x7FFFF0) + 1
        else:
            use_ticket = int(ticket) & 0x7FFFFF
            if use_ticket == 0:
                use_ticket = 1
        use_fetch = self.fetch_descriptors if fetch is None else bool(fetch)
        resp = self._rpc(
            f"SUBMIT 0 {use_ticket} {1 if use_fetch else 0} {self._desc_addr:x} {desc.hex()}"
        )
        kv = _parse_kv(resp.split()[1:])
        rec = RtlJobRecord(
            ticket=kv["ticket"],
            status=kv["status"],
            m=m,
            n=n,
            k=k,
            numfmt=numfmt,
            accumulate=accumulate,
            reuse_a=reuse_a,
            reuse_b=reuse_b,
            pmu_cycles=kv["pmu_cycles"],
            r_beats=kv["r_beats"],
            w_beats=kv["w_beats"],
            la_cycles=kv["la"],
            lb_cycles=kv["lb"],
            mac_cycles=kv["mac"],
            stc_cycles=kv["stc"],
            policy_code=kv["pol_code"],
            policy_word=kv["pol_word"],
            policy_topo=kv["pol_topo"],
            policy_event=kv["pol_event"],
            wall_cycles=kv["wall_cycles"],
        )
        if rec.status != 0:
            raise RuntimeError(
                f"RTL island refused GEMM m={m} n={n} k={k} fmt={numfmt} acc={accumulate}: status={rec.status}"
            )
        self._last_pmu = Pmu(
            r_beats=rec.r_beats,
            w_beats=rec.w_beats,
            cycles=rec.pmu_cycles,
            gbps_x1000=0,
        )
        self._records.append(rec)
        return rec

    def gemm_native(
        self,
        a_bytes: bytes,
        b_kmajor_bytes: bytes,
        m: int,
        n: int,
        k: int,
        numfmt: int,
        lda: Optional[int] = None,
        ldb: Optional[int] = None,
        *,
        ticket: Optional[int] = None,
        c_init: Optional[bytes] = None,
    ) -> bytes:
        if not (self._caps.dtype_mask & (1 << numfmt)):
            raise ValueError(
                f"numfmt {numfmt} not granted by hardware dtype_mask {self._caps.dtype_mask:#x}"
            )
        if c_init is not None and not self._caps.accumulate:
            raise ValueError("accumulate (accmode 01) not granted by hardware CAP_ACCMODE")

        eff_lda = k if lda is None else int(lda)
        eff_ldb = k if ldb is None else int(ldb)
        self.mem_write(self._a_addr, a_bytes)
        pb, can_reuse_b = self._stage_b(b_kmajor_bytes, n, k, eff_ldb, numfmt)
        if not self.reuse_weights:
            # Ensure cold measurement when weight reuse is disabled
            self.bump_reuse_epoch()
        if c_init is not None:
            self.mem_write(self._c_addr, c_init)

        self.submit_raw(
            m,
            n,
            k,
            numfmt,
            self._a_addr,
            pb,
            self._c_addr,
            lda=eff_lda,
            ldb=eff_ldb,
            accumulate=c_init is not None,
            reuse_a=False,
            reuse_b=can_reuse_b,
            ticket=ticket,
        )
        return self.mem_read(self._c_addr, m * n * 4)
