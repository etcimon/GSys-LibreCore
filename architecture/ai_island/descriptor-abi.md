# Descriptor ABI and MMIO map — hyp8 island

Normative contract: `../ai-matrix/isa-encoding.md` §7. This file records the hyp8
*implementation* of that contract — the packed types in
`build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/include/g6lc_ai_desc_pkg.sv`
(mirroring frozen spec-reference `corev_apu/ai_island/include/g6lc_ai_desc_pkg.sv`) and the
register decode in `g6lc_ai_island_top.sv`. Where they disagree the contract wins.

## 1. The 64-byte T2 descriptor (`desc_t` / `Desc64`)

`ContractVersion = 2`, `DESC_B_K_MAJOR = 1`. The engine never reads `aicfg`; the
descriptor is self-describing so a job outlives the CSR state that enqueued it.

| Byte | Field | Notes |
|---|---|---|
| `0x00` | `version[15:0]` | must equal `DESC_VERSION` (=2) else `ST_BAD_VER` |
| `0x02` | `op[15:0]` | `OP_GEMM=1`, `OP_CONV2D=2`, `OP_LAYOUT=3`, `OP_PREFETCH=4` |
| `0x04` | `flags[31:0]` | subfields below |
| `0x08` | `m[31:0]` | rows |
| `0x0C` | `n[31:0]` | cols |
| `0x10` | `k[31:0]` | reduction depth |
| `0x14` | `ld_ab[31:0]` | `lda \| (ldb << 16)` — element strides |
| `0x18` | `ptr_a[63:0]` | A base (effective addr in submitter ctx) |
| `0x20` | `ptr_b[63:0]` | B base |
| `0x28` | `ptr_c[63:0]` | C base |
| `0x30` | `ptr_scale[63:0]` | per-channel scale/zero table, or 0 |
| `0x38` | `ptr_done[63:0]` | completion-word address |

Packed wire form `desc_bits_t` is 512 bits; `bits_to_desc`/`desc_to_bits` are the
only (de)serializers. `desc_compute_numfmt` resolves `numfmt==0 && ew==1` → INT4.

### Operand layout (version 2 — deliberate break)

```
C[i,j] (i32) = sum_t A[i,t] * B[j,t]
  A  row-major [m][k], lda strides i, contiguous along t (reduction axis)
  B  k-major  [n][k], ldb strides j, contiguous along t   ← torch Linear.weight
  C  row-major [m][n], ldc = n (no ldc field)
```

Both operands keep the reduction axis contiguous — one loader and one format-scaling
rule serve both, and sub-byte packing (two INT4/byte) only works because packed
pairs are consecutive `t`. `ldb >= k` is the legality rule (was `ldb >= n` in v1).
A general row-major B is repacked once via `OP_LAYOUT`, not per GEMM.

### `flags` bit assignment

| Bits | Field | Encoding / rule |
|---|---|---|
| `0`,`1` | *unassigned* | no fence field exists in v2 — reserved |
| `2` | IRQ on completion | `FLAG_IRQ` |
| `3` | fused requant | **not an executable post-op** — engine refuses the descriptor rather than run the plain GEMM and return `ST_OK` |
| `4`–`7` | *unassigned* | reserved |
| `8:9` | `dtype[1:0]` | signedness class |
| `10:11` | `accmode[1:0]` | `00` overwrite, `01` accumulate, `10` acc-saturating, `11` rsvd |
| `12:13` | `ew[1:0]` | `00` 8-bit, `01` 4-bit, else rsvd |
| `14` | `sp24` | structured 2:4 sparsity on A |
| `15` | `reuse_b` | keep B panel when `VaTurboEn=1`; ignored otherwise; MAC count unchanged |
| `16:19` | `prio[3:0]` | priority class, `0` default; clamped by per-queue max (S-mode only) |
| `20:22` | `numfmt[2:0]` | `AI_FMT_*` (carved from previously-reserved `flags[22:20]`); ungranted ⇒ `ST_BAD_FMT`, **never demoted** |
| `23` | `reuse_a` | keep A panel when `VaTurboEn=1` |
| `24:31` | *unassigned* | reserved — candidate space for a workload-class hint (minor ABI change) |

`accmode==01` (accumulate) seeds each `C[i][j]` reduction from the stored C word —
the host K-split mechanism. Executable only when `CAP_OFF_ACCMODE` bit0 is set;
ungranted ⇒ `ST_BAD_FMT`. Bit-identity with one long reduction holds when the K
split is a multiple of the PE lane count (the lane tree partitions each step).

`desc_compute_mode_legal` refuses: nonzero `dtype`, `accmode ≥ 2`, `sp24`,
`numfmt==SP24`, `ew ≥ 2`, and float formats with nonzero `ew`. Notice the **two-stage
legality split**:
- **Format-grant helper (`desc_numfmt_granted`)** = `desc_compute_mode_legal(d) &&
  mask[{1'b0, desc_compute_numfmt(d)}]` — indexes the grant mask by the **effective**
  `desc_compute_numfmt(d)` (`numfmt==0 && ew==1 → 1`, INT4) rather than raw `numfmt`,
  and treats `accmode==01` (accumulate) as structurally legal-as-request (`granted_o=1`
  when the effective format bit is set).
- **Engine execution gate (`g6lc_ai_desc_engine` `ST_PARSE`)** = accepts iff
  `desc_numfmt_granted(desc_q, DtypeMask) && !(desc_accumulate(desc_q) && !AccumulateEn)`
  — refusing `accmode==01` with `ST_BAD_FMT` prior to `ST_SPAN` or any pointer/DRAM
  activity whenever `AccumulateEn=0`.

## 2. Completion word and status codes

Completion word at `ptr_done`: `[31:0]` ticket, `[47:32]` status, `[63:48]` reserved.
Written **once** with release semantics after all data writes are globally visible.
`make_completion(ticket,status) = {16'h0, status, ticket}`.

| Code | Name | Meaning |
|---|---|---|
| `0` | `ST_OK` | success |
| `1` | `ST_ERR` | generic engine error |
| `2` | `ST_BAD_VER` | version ≠ contract |
| `3` | `ST_BAD_OP` | unknown opcode |
| `4` | `ST_BAD_PTR` | AI-3 address/permission check fail |
| `5` | `ST_BAD_QID` | bad queue id |
| `6` | `ST_DISABLED` | island/queue disabled |
| `7` | `ST_WATCHDOG` | deadline expiry (completes with error, never wedges) |
| `8` | `ST_BAD_FMT` | requested `numfmt` not in grant mask |

The DMA word keeps the GEMM status; the FIFO and status register follow the
completion-beat write response — a beat failure reports `ST_ERR` on the FIFO even
when the word says `ST_OK` (matches `ai-tensor-rt` `DmaThenClaim`).

## 3. MMIO register map (island-relative, BAR0)

Two apertures: a **CAP window** (RO, `0x0000–0x00FF`, registered inside `i_cap`)
and the **control/descriptor/PMU window** decoded in `island_top`.

### CAP window (read-only capability, `0x0000–0x00FF`)

All fields are `localparam CAP_OFF_*` in `g6lc_ai_island_cfg_pkg.sv`, read through
`g6lc_ai_cap_window` (masked-OR `cap_arm[]`, writes ignored). Packings verified
against `cap_arm[]`:

| Offset | `CAP_OFF_*` | Content |
|---|---|---|
| `0x0000` | `VERSION` | `AiIslandCapVersion` = 1 |
| `0x0004` | `CLUSTERS` | `[31:16]`ClustersEnabled `[15:0]`Clusters (F8) |
| `0x0008` | `MACS_CYCLE` | `MacsPerCycle` (= `PeLanes`) |
| `0x000C` | `CLOCK_KHZ` | island clock nameplate |
| `0x0010` | `SRAM_BYTES` | per-cluster staging + weight SRAM |
| `0x0014` | `BLOCK_MNK` | nibbles `[11:8]`log2K `[7:4]`log2N `[3:0]`log2M of `AccTile*` |
| `0x0018` | `DRAM_GBPS` | `[15:0]`nameplate GB/s `[31:16]`measured milli-GB/s (saturates 0xFFFF) |
| `0x001C` | `QUEUES` | `[31:16]`QueueDepth `[15:0]`Queues |
| `0x0020` | `QOS` | `QosClasses` |
| `0x0024` | `QUANTUM` | `WorkQuantumK` |
| `0x0028` | `DTYPE_MASK` | `[15:0]` grant bitmap over `AI_FMT_*` (bit0 INT8 mandatory) |
| `0x002C` | `DRAM_MEAS_X1000` | full 32-bit measured milli-GB/s (F14; use for ≥66 GB/s) |
| `0x0030` | `CLUSTER_EN` | enabled-cluster bitmap, bit i = cluster i (`(1<<en)-1`, sat 0xFFFFFFFF) |
| `0x0034` | `DRAM_CLASS` | 0=sim AXI, 1=DDR4, 2=LPDDR5 |
| `0x0038` | `DRAM_CHANS` | `[23:16]`ChanShift `[15:0]`Channels |
| `0x003C` | `NOC_WIDTH` | bits |
| `0x0040` | `MAX_AR_OUT` | GEMM multi-outstanding AR depth |
| `0x0044` | `DRAM_TIMING` | `[7:0]`Cas `[15:8]`tRCD `[23:16]`tRP (0=bypass) |
| `0x0048` | `DRAM_STATUS` | `[0]`init_done `[1]`timing_en |
| `0x004C` | `LAYOUT` | bit0=A k-major, bit1=B k-major (`AiIslandLayoutWord`=3 live) |
| `0x0050`/`0x0070` | `DRAM_CH_R`/`DRAM_CH_W` | 8×32 SoC per-channel occupancy beats (not GEMM PMU) |
| `0x0090` | `COMMAND_QUEUE` | `{CommandDepth, VERSION=1, FLAGS=0x07}` (0 if `CommandDepth==0`) |
| `0x0094` | `ACCMODE` | bit0 = accumulate grant |
| `0x0098`/`0x009C` | `BANK_A/B_BYTES` | operand bank capacity (flat-panel byte capacity) |
| `0x00A0` | `COH` | bit0 = island DMA writes invalidated through hierarchy before completion (`DmaInvalEn`) |

Software must never hard-code geometry — it reads this window (`ai.setcfg` grant
is authoritative for the core plane; this window for the island plane).

### Control / descriptor / queue window

| Offset | Name | Access |
|---|---|---|
| `0x0100` | `CTL` | `[0]`enable `[1]`wr_cpl_en |
| `0x0104` | `STATUS` | `[0]`busy `[1]`fetch_busy `[31:16]`last_status |
| `0x0108` | `DOORBELL` | `[7:0]`qid `[30:8]`ticket `[31]`fetch_from_mem |
| `0x010C` | `DONE`/`CPL` | sticky done; write-1 claims CPL FIFO head |
| `0x0110` | done ticket (RO) | CPL FIFO head |
| `0x0114` | done status (RO) | CPL FIFO head |
| `0x0118/0x011C` | `DESC_PTR_LO/HI` | fetch source when doorbell[31]=1 |
| `0x0120` | `REG0` queue-0 region | `+0`base_lo `+4`base_hi `+8`limit_lo `+12`limit_hi … |
| `0x0140` | `DESC` latch | 16×32-bit descriptor window (not a queue stride) |
| `0x01A0` | `REG_QUEUE_TAIL` | q≥1 regions, stride `0x20` (q1 is *not* `0x0120+0x20`) |

Completion FIFO depth = `min(QueueDepth, 16)` (`g6lc_ai_cpl_fifo`).

### VA-turbo / reuse / policy registers

| Offset | Name | Access / semantics |
|---|---|---|
| `0x0F00` | `REG_REUSE_EPOCH` | reuse epoch; applied only when `VaTurboEn`; new epoch misses, same hits |
| `0x0F04` | `REG_VA_TURBO_LEVEL` | requested level `[3:0]`; applied `[11:8]` reads 0 — **MAC path does not read it** |
| `0x0F08` | `PMU_VA_TURBO_LEVEL` | latched copy on GEMM completion |
| `0x0F0C` | `REG_VA_TURBO_RECIPE` | requested `{bank[1:0],subcode[2:0]}` `[4:0]`; applied `[12:8]` reads 0 |
| `0x0F10` | `PMU_VA_TURBO_RECIPE` | latched copy on completion |
| `0x0F14` | `REG_VA_TURBO_WINDOW` | evidence-window claim bit; cleared by any level/recipe/epoch write |
| `0x0F18` | `PMU_VA_TURBO_WINDOW` | latched copy on completion |

A level/recipe/window write clears the window bit; the claim does not change the
product — it only records that level+recipe+epoch still match the evidence.

### GEMM + phase PMU (sticky last GEMM, RO)

| Offset | Field |
|---|---|
| `0x0180` | `PMU_R_BEATS` |
| `0x0184` | `PMU_W_BEATS` |
| `0x0188` | `PMU_CYCLES` |
| `0x018C` | `PMU_GBPS_X1000` |
| `0x0F50`–`0x0F5C` | phase PMU `{LA,LB,MAC,STC}` cycles (stage-2 characterization, sticky last GEMM) |
| `0x0F60`–`0x0F68` | stall PMU `{AR,R,W}` holds |
| `0x0190`–`0x019C` | policy snapshot `CODE`/`WORD`/`TOPO`/`EVENT` (via `policy_publish`) |

The policy PMU payload is `{code_hold, policy_word_hold, topo_hold, event_hold}`
(128 bits) joined by `g6lc_ai_policy_publish` on `gemm_done && result_valid` in
either order — telemetry only, never delays `gemm_done`.

## 4. Command queue (optional second submission path)

`REG_OFF_CMD_*` window (`0x0F20`–`0x0F48`): `CMD_MODE 0x0F20`, `CMD_PTR_LO 0x0F24`,
`CMD_PTR_HI 0x0F28`, `CMD_TICKET 0x0F2C`, `CMD_QID 0x0F30`, `CMD_SUBMIT 0x0F34`,
`CMD_CREDITS 0x0F38`, `CMD_RECEIPT_TICKET 0x0F3C`, `CMD_RECEIPT_CODE 0x0F40`,
`CMD_ACCEPTED 0x0F44`, `CMD_REJECTED 0x0F48`. Receipt codes: `CMD_ACCEPTED=0`,
`CMD_FULL=1`, `CMD_DISABLED=2`.
A separate `g6lc_ai_cmd_fifo` (depth `IslandCfg.CommandDepth`) accepts descriptor
submissions when `cmd_mode_q` is set; receipt gives accepted/rejected counts.
Live `CommandDepth=0` on the latency SKU.

## 5. Rings and scheduling contract

Ring: `aiqbase` + power-of-two entries (`aiqctl[7:4]`), producer index in the
doorbell page, consumer index owned by hardware. Full is signalled by `ai.enq`
returning all-ones, never by blocking. `ai.poll`/`ai.enq` return contract is
`POLL_PENDING=0 / POLL_OK=1 / POLL_ERR=2 / ENQ_FULL=all-ones` — see
`isa-encoding.md` §7 F15.

Scheduling (§7.1 normative): bounded work quantum `Q` reported in CAP, restartable
state `(descriptor, k-offset, accumulator bank)`, round-robin within priority class
+ strict class ordering + starvation floor, per-queue address checking (AI-3),
watchdog deadline → error completion. `flags[19:16]` is the per-descriptor priority.
