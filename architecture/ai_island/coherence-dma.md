# Coherence, DMA, and control plane — `desc_engine`/`desc_fetch`/`inval_queue`/`cpl_fifo`/`dram_timing`/`mem_store`/`enq_arb`/`cmd_fifo`/`addr_check`/`cap_window`/`island_apb`/`axi_cut`

Everything around the GEMM engine that is *not* the compute datapath: submission,
fetch, address-check, completion, coherence, DRAM timing, and the register/APB
boundary. Several leaves remain AS-IS copies of frozen spec-reference
`corev_apu/ai_island/`, while `desc_engine` (r7 R4 + r39), `addr_check` (G6), and
`inval_queue` (r35) carry dedicated hyp8 8-FO4 timing decompositions.

## 1. Submission — `g6lc_ai_desc_engine` + `g6lc_ai_desc_fetch` + `g6lc_ai_enq_arb`

**`desc_engine`** — the T2 descriptor spine. Accepts a software-pushed 64-byte
descriptor (doorbell or sideband) on a queue, validates version/op/grants in
`ST_PARSE`, computes operand byte spans in **`ST_SPAN` (`4'd10`, r7 R4 + r39/r127)**,
runs **AI-3 address checks on every pointer** (`ST_CHK_A/B/C/SCALE/DONE`), then for
`OP_GEMM` hands off to the sequencer; other ops complete after pointer checks (no
compute). **Bad pointers and ungranted formats never reach a DMA/compute master**:
refusals jump `ST_PARSE → ST_COMPLETE` in ~2 cycles with zero DRAM traffic, whereas
accepted descriptors enter `ST_SPAN` and kick three parallel `g6lc_ai_mul_seq`
shift-add multipliers (`i_span_a_mul` 32×64 on `(m-1)×stride_a`, `i_span_b_mul` 32×64
on `(n-1)×stride_b`, `i_span_c_mul` 32×32 on `m×n`; 1-cycle zero-operand shortcut,
~35–66 cycles total) followed by per-byte-lane clamping/saturation (`span_{a,b,c}_c`,
`111.9 → 34.40` structural FO4). Address check is combinational (`addr_check` closed
to `8.5` FO4 via shared 65-bit `end65`). Params include `NumQueues, WriteCompletion,
ExecuteGemm, DtypeMask` (must equal what `cap_window` publishes at
`CAP_OFF_DTYPE_MASK` — one constant passed to both), `AccumulateEn`, `BeatBytes`.

**`desc_fetch`** — reads a 64-byte descriptor from system memory over AXI
(read-only master) into a flat `desc_bits_t`. One outstanding transaction; beats
stay 8 bytes (8 beats on 64-bit, still 8 on wider) so an 8-byte-aligned pointer
stays legal. **DRAM stripe rule:** default stripe is 64 B = `DescBytes`; a pointer
not 64 B-aligned would straddle a channel — the engine does *not* split the AR, it
completes with `err` and issues no read. `N=1` accepts every pointer.

**`enq_arb`** — the `ai.enq` sideband arbiter: NC cores' held kicks onto the island's
one sideband. A core holds `{qid,ticket,desc_ptr}` valid until granted (the
coprocessor's `ST_ENQ` waits on `ready`); one kick offered/cycle; grant is
**round-robin from the pointer past the last accepted winner** so no core starves.
The island allocates the ticket (`SbTicketAlloc`) and broadcasts it; `NC==1` is a
wire.

## 2. Address check — `g6lc_ai_addr_check` (AI-3, the security boundary)

Per-queue `[base, limit)` window + R/W permission bits carrying the submitting
context. **Every T2 DMA pointer must pass before issue** — unchecked dereference
from a mapped doorbell is privilege escalation (`isa-encoding.md` §7). Pure
combinational check; programming is FF'd. Two probes: `check_*` (primary) and
`probe_*` (so a descriptor fetch can be checked while the engine holds the primary
request — same committed window). `check_len_i=0` = 1-byte probe.

## 3. Completion — `g6lc_ai_cpl_fifo` + `g6lc_ai_mem_store`

**`cpl_fifo`** — holds completed `{ticket,status,irq}` so host can claim DONE
multiple times without losing intermediate completions. Engine stays
single-outstanding; FIFO depth (`min(QueueDepth,16)`) bounds finishes before SW
claims. Push accepts only with simultaneous valid pop when full. See
`../ai-matrix/completion-fifo.md`.

**`mem_store`** — single-beat AXI store for the 64-bit completion word. On a wider
bus the 8 bytes sit at `addr % DataWidth` (doesn't zero the rest of the beat); a
pointer not 8-byte aligned completes `err` with no write. Strict AW→W→B order (no
parallel AW/W) for conservative xbar behavior. `split_var` on the AXI aggregates
keeps Verilator's cycle check exact (master ready may depend on slave valid, but a
whole-struct view reads as a request↔response loop).

## 4. Coherence — `g6lc_ai_inval_queue` (`DmaInvalEn`)

The island joins the fabric **below the cluster** — its writes (C tiles, completion
words, descriptor status) land in DRAM bypassing the coherence hub, L2/L3, and any
WT L1. A core holding one of those lines keeps a stale copy. This queue turns every
completed island write into an `inval` on the **eWT CMO engine's writer port**
(`g6lc_cmo_engine NR_WRITERS`) — the same path `cbo.inval` takes.

Contract the island top builds on: **`idle_o` ⟺ every write seen is (a) complete
(B returned) and (b) invalidated (done returned).**

- Ordering: inval issued only **after** the write's B (data in DRAM), never at AW —
  an inval before landing lets a core re-fetch old data.
- Line coalescing at the tail: consecutive single-line writes to one 64 B line share
  one entry with a B count — a pair-store C row = one inval per line.
- Backpressures the island's AW when full (no line dropped); **one invalidation in
  flight at a time.**
- Single writer assumption: fetch/GEMM/completion are muxed, one active, so B
  responses return in AW order and one FIFO with two consumers (`b_ptr` walks as
  B's land, `rd` walks as lines invalidate, `rd ≤ b_ptr ≤ wr`) suffices.
- **hyp8 r35 (`52.3 → 26.30` FO4):** adds a 1-slot AW input skid and deferred B
  ownership (`H-RL4`) to sever the cross-module AW/B handshake cone.

`DmaInvalEn=0` → software must `cbo.inval` the output range (Linux non-coherent DMA
model); published at `CAP_OFF_COH` bit0. **Live `AiCfgIsland` has `DmaInvalEn=1`.**

## 5. DRAM timing & gated Storamic backing — `g6lc_ai_dram_timing` + `g6lc_ai_dram_backend`

- **`dram_timing`:** I3 island-DMA page-command delay — **not LiteDRAM, not a backing
  store**; testharness SRAM still holds data. Sits on the island AXI master (not the
  xbar DRAM slave), so core fetch/LSU is unaffected. One 8-bit countdown per AR/AW;
  page hit = `Cas`, miss = `tRP+tRCD+Cas`, empty bank = `tRCD+Cas`. `CasCycles==0` →
  combinational passthrough (live I3-lite identity). `PageBits=12`, `BankBits=3`,
  `NBanks=8`.
- **`dram_backend` (`StoramicEn` / `G6LC_STORAMIC` — mutually exclusive with LiteDRAM):**
  when `StoramicEn || StoramicCheckpointEn` is enabled on `g6lc_ai_dram_backend`,
  `gen_storamic` instantiates `g6lc_storamic_attach` (`g6lc_storamic_top` →
  `g6lc_storamic_axi_memory` → `g6lc_storamic_sim_mem` under `G6LC_STORAMIC_MODEL`,
  exposing `0x5354_524D` `"STRM"` control magic and ST-025 stick-level `save_i` /
  `power_cut_i` / `restore_i` persistence while keeping legacy `ch_{r,w}_beats_o == '0`).
  When `+define+G6LC_STORAMIC` (`run-hyp-island.sh --storamic` / `HYP_STORAMIC_EN=1`) is
  active, LiteDRAM (`g6lc_ai_dram_channels.sv`, `g6lc_ai_litedram_wrap.sv`,
  `litedram_core.v`) is **excluded from compilation and elaboration**, and combining
  `StoramicEn=1` with `G6LC_HAVE_LITEDRAM`, `G6LC_AI_DRAM_CLASS1`, `DramClass != 0`, or
  `NrChannels != 1` fails closed with `STORAMIC_BACKEND_CONFLICT`
  (`g6lc_storamic_soc_cfg_pkg::DirectBackendSelected`).

## 6. Register boundary — `g6lc_ai_cap_window` + `g6lc_ai_island_apb` + `g6lc_ai_axi_cut`

**`cap_window`** — the read-only capability window (`0x0000–0x00FF`), the
*authoritative discovery* for the island plane (never in `aicfg` CSRs —
`scaling-100tops.md` §8, `isa-encoding.md` §8). Publishes clusters, MACs/cycle,
clock, SRAM, acc-tile, DRAM nameplate+measured, queues, QoS, work-quantum,
`DTYPE_MASK`, `LAYOUT`, `COMMAND_QUEUE`, `ACCMODE`, `BANK_{A,B}_BYTES`, `COH`.
`CAP_OFF_DRAM_GBPS` packs `[15:0]`nameplate `| [31:16]`measured-milli-GB/s;
`CAP_OFF_CLUSTERS` packs `[15:0]`present `| [31:16]`enabled (F8). Writes ignored (RO).

**`island_apb`** — APB3 slave in front of `island_top` (simple reg port). Setup arms
one request; access waits `rvalid` including iterative PMU reads. Optional AXI DMA
master for descriptor fetch (`EnableDmaFetch`). Forwards `AiCfg`, `DtypeMask`
(`IslandFpEn ? AiIslandDtypeMask : AiIslandDtypeMask & AiIslandPeImplMask`),
`AccumulateEn`, `ReuseBSlots`, `SbTicketAlloc`. **Default `AiCfg=AiCfgOff`** — "a
directed test can pass a config with VaTurboEn set. The live island does not."

**`axi_cut`** — full register slice on the island's DMA master, all five AXI
channels, two-entry spill registers. **No request VALID or master READY leaves this
module as a combinational function of a fabric signal** — the registered boundary
the island presents to the fabric. `spill_register` per channel, `Bypass` param.

## 7. The cmd plane — `g6lc_ai_cmd_fifo`

`Depth=64, DataWidth=128` synchronous FIFO for the command-queue submission path
(`REG_OFF_CMD_*`, `0x0F20–0x0F4C`). Live `CommandDepth=0` on the latency SKU — the
plane exists but is unpopulated. `push_valid/ready`, `pop_valid/ready`,
`pop_data`, count.

## 8. How it fits the job lifecycle

```
core ai.enq / doorbell ──► enq_arb ──► desc_engine ──► addr_check (every ptr)
        │                                          │
        │                                    OP_GEMM → gemm_seq → cpl_fifo
        │                                    fetch_from_mem → desc_fetch (AXI R)
        ▼
island_apb (APB3) ◄── cap_window (RO) + ctl/doorbell/desc/PMU/va_turbo regs
        │
gemm_seq / desc_fetch / mem_store AXI masters ──► axi_cut (reg slice)
        │                                          │
        ▼                                    inval_queue (DmaInvalEn) ──► CMO writer
dram_timing (page cmds) ──► fabric/DRAM
```

Every write the island completes is (when `DmaInvalEn`) invalidated through the
hierarchy *before* its completion publishes — so `idle_o` on the inval queue is the
gate the completion path waits on.
