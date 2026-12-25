# LibreCore APU ordered fragment work

## Graphics command and response boundaries

Before rasterization, VnFront records both push-constant forms with the
same 256-byte payload limit. Both vertex-buffer forms validate the full
binding range without wrapping and resolve buffer handles before recording
64-bit offsets. BindVertexBuffers2 does not enable dynamic stride. The
index-buffer and viewport/scissor count forms keep their decoder payloads;
CmdExec still receives the original command ID. These paths do not require
ordered quads.

GET_DISPLAY_INFO writes a six-word header and sixteen six-word modes.
The response staging index follows the array depth, not the short capset
length. The headless reply clears all modes; the single-scanout test
checks the existing 640 by 480 mode. This does not negotiate a host
surface or drive a physical output.

Timing review: additional command comparisons and the binding carry bit
feed record selection. The response read mux now covers the upper words
before the registered write beat. No clock, reset, pipeline stage, SRAM,
scan chain, ISA, configuration preset or device-tree change. Inspect
these paths in STA before physical sign-off. The synthesis wrappers expose
the existing scanout signals so wildcard port binding remains complete.

## Ordered fragment execution

`OrderedQuadsEn` is a default-off uncore `apu_cfg_t` experiment. All six
presets leave it off. `apu_cfg_legal` requires an enabled Venus device.
`APU_ORDERED_QUADS=1` enables the main VgSys test fixture. FS immediate
bit 224 requests sequential
execution of 1 to 16 complete quads, each with four distinct pixel lanes.
The caller must supply primitive order, full 64-record address headroom
for both buffers, and no subgroup-size-sensitive operations. Disabled,
empty, partial, oversized and wrap-risk requests return UNSUPPORTED.

An enabled module scanner also accepts capability 5378 with the SPIR-V
extension, ordered pixel mode 5366 and exactly one begin/end pair in a
straight-line fragment entry. No calls, branches, kill or collectives.
Entry word 3 bit 25 requests serialization independently of the work
override. The module is assumed to have passed general SPIR-V validation.
The scan adds an extension-string comparison in `S_OP` and a phase
register; this path and `W_ENT1` layout selection need timing review.
Begin/end check region state and invalidate held reads and texture cache
entries. Other quads wait for full retirement, not merely end-of-region.

`W_EOW` advances the record bases by four strides and shifts the helper
mask after a quad retires. Scratch, live and discard state restart via
`W_WG0`. The instruction budget, robust count, slot and completion ID
span the batch. Only the final quad completes the work; faults exit via
`W_DONE` instead of advancing. A four-bit countdown and two constant
address increments use the existing clock and reset. No new SRAM,
clock domain, CPU ISA, device tree, or discovery bit. Timing, power and
area are unmeasured. The existing wave counters cover the full batch.

`W_F8A` issues each slot-8 store once. `W_F8B` waits for its response,
counting a memory error as a robust access. This adds one response cycle
per tail word with the baseline memory model. For accepted LSU or tail
requests that time out, fault notification releases the region but does
not mean the port is idle. One resettable drain bit gates busy/ready
until the late response arrives. This applies even with ordered work off:
the port has no tags. No response means no further work until a coordinated
reset. The fabric must eventually respond; accepted stores are not undone.

Successive dispatches on the same ShaderCore and slot have been checked
against a continuous SSBO history in the isolated memory model.
Shader residency returns `fs_ordered` on both hits and fills. CmdExec
samples this alongside the resolved slot, avoiding a second authority in
pipeline payloads. Raster accepts only filled, single-sample triangle
lists, strips or fans without depth/stencil, conservative raster or sample
shading. Its existing helper generator emits complete quads; the flag
travels in FS word 7, leaving the VS first-instance field unchanged.
Review: one-bit metadata follows existing reset, residency and pin paths;
the admission comparison precedes vertex fetch. No new memory, clocks,
CPU configuration, device tree or ISA change. Integrated timing is unmeasured.
The `ue_gpos_interlock_1` virtqueue replay checks one real ordered draw.
Regenerate with `python3 corev_apu/apu/tools/vn_golden.py --graphics-session ue_gpos_interlock_1 1`
using glslangValidator and spirv-val, then run the remote VgSys bench with
`-GOrderedQuadsEn=1 +vec=ue_gpos_interlock_1` (compile and runtime options
respectively). The 17 triangles overlap at (32,32). Each writes its
predecessor and updates a rolling hash. Check the hash, all predecessors,
two canaries and the entire copied image. This is an internal tape, not
device discovery. The CmdRec fix moves the payload mux before word selection;
Xfer grant derivation is constant. No new clocks, memories, ISA or DT changes.
`ue_gpos_interlock_refill_1` adds eight distinct modules after the first
fence. The same pinned FS handle hits on the first submission, then misses
and refills on the second. Both draws check the complete SSBO history.
`ue_gpos_interlock_recover_1` delays the first accepted accumulator AXI read
by 4608 cycles. ShaderCore returns a work fault before the response drains;
CmdExec records one fault, not device loss. The SSBO remains unchanged and
the same command buffer succeeds after resetting its fence.
`ue_gpos_interlock_write_1` delays the B response of an accepted accumulator
store by 4608 cycles. The wave exports `mem_drain_o` (the same resettable
drain bit that gates busy/ready) through shcore and shcluster; raster
`S_FIN_OK`/`S_FIN_BAD` now wait for `!wq_v_q[0] && !sh_drain_i`, so a draw
cannot retire while a post-fault memory response is still in flight. The
replay passes 17,453 checks / 853,458 cycles on `vqprobe-affdf7fb4c`;
recover, base ordered, refill and the three controls also pass. Accepted
stores still are not undone; drain only extends resource lifetime.

Review: VS and FS faults stage PC and wave in the existing registered raster
completion payload until write drain finishes. Admission clears both fields.
Only `done_o` qualifies the payload. No new storage array, port, clock,
reset, configuration, ISA or DTS change. Added register input selection
is off the normal shader issue path; timing and power are not measured.
Drain lifetime is now covered for delayed read and write responses on the
integrated path; a fabric that never responds still wedges by design. Do not
expose fragment interlock until broader module legality and
feature-specific requirements are covered. Sample and shading-rate
interlock are separate.

## Primitive delivery and completion

The dedicated geometry engine is present only with `GeomFeEn` and at least
two pixel pipes. It validates clears but does not own attachment writes.
Only pixel engines own tiles; their completion still participates in the
cluster-wide work fence. With one pipe the integrated engine keeps its
configured vertex cache and tessellation path.

`PrimFifoDepth` selects 2, 4 or 8 descriptor slots per consumer (0 selects
4). `PrimEarlyEn=0` retains atomic broadcast. When enabled, the producer
holds its descriptor, mask and end-of-batch bit until all targeted queues
accept. Each accepted owner is masked out on retries. A full queue may reuse
its retiring head slot on the same edge. This is not out-of-order issue:
no later descriptor can pass a missing acknowledgement. Clip storage is
protected by both queued references and active readers. The batch barrier,
ordered shader work and final write drain are unchanged.

### Overlapping pixel work

`QuadPipeEn` queues a single covered 2x2 block while the active block
interpolates. Each context keeps its origin, coverage and three unbiased
edge values. The walker can skip empty tiles but cannot retire a primitive
past a queued block. Helper lanes still occupy their original record slots.
`InterpAheadEn` computes only the next lane's three edge casts; no later
lane executes a depth test, shader side effect or store ahead of its turn.

`RopPipeEn` never handles ordered shaders. The separate reader handles
successful, single-sample, opaque attachment-zero batches without late
tests, depth/stencil or logic operations. All three paths require filled
triangle topology without tessellation or geometry shaders. Other draws
retain the applicable serial stages. On a qualifying draw the reader
skips helpers, locks each two-beat read until `last`, and submits colors
in record order. A pending bank cannot be reused before the last color
enters the combiner. Work completion additionally requires a drained
combiner. This is local ordering, not a cross-work visibility proof.

`DepthPipeEn` adds an early-Z depth prefetch on the same overlap idea. A
small `g6lc_apu_depth_pipe` arms at `S_F_LE0` once interpolation is
running and issues the depth read on the shared memory port ahead of the
`S_DZ_RD` consume, gated by `da_valid`, non-late depth, no bias, no MSAA,
an empty write queue and no pending coordinate hazard. The consumed hit
is bit-identical to the serial read; the arm conditions are deliberately
narrow, so it engages only on clean early-Z fragments and stays off by
default.

`TileFineEn` changes partition granularity rather than overlap: with
`PipeCount>=4` the ownership tile drops from 16 px (`TS=4`) to 8 px
(`TS=3`), which keeps all eight pipes busy on small frames where coarse
tiles would leave half of them idle, and coexists cleanly with `TileBufEn`
because each 8x8 sub-tile addresses disjoint 4x4 HiZ quads inside the
16x16 tile anchor.

`RopBlendEn` extends `g6lc_apu_rop_pipe` with a two-phase destination
read (`DstWait -> DstRequest -> DstRead -> Write`) and a dedicated
combinational Q0.16 UNORM8 blend ALU (`g6lc_apu_rop_blend`) for
`R8G8B8A8_UNORM` and `B8G8R8A8_UNORM` attachments with non-dual-source
Vulkan factors (`0..14`). An attachment-tagged 64-entry write scoreboard
(`u_xy_wr_sb`) enforces same-`(x,y,att)` RAW ordering against in-flight
combiner writes while allowing cross-attachment MRT traffic to proceed.
Dual-source factors, non-UNORM8 blend formats, logic operations, `fs_late`,
`fs_ordered`, and MSAA remain on the serial FSM path.

`BatPipeEn` (`GeomFeEn` with `>=2` pipes) double-buffers the geometry
producer's `vso_q` ring across `OFF_VSO` and its unused `OFF_FSI` carve
window and inserts 2-deep per-consumer batch-header FIFOs (`bfq`), so
pixel consumers cross batch boundaries without stalling on slower peers
at `S_BATSYNC` and `i_geom_fe` can run one vertex batch ahead on
triangle-broadcast draws. `TileRcacheEn` adds a 16-entry 64-bit per-pipe
coherent tile read cache (`g6lc_apu_tile_rcache`) snooping single-beat
`mp_req_o` and `u_rop_wc` writes to serve intra-quad and overlap Early-Z /
blend-destination hits without combinational handshake loops. `g6lc_apu_sys_mc`
(`ExtDmaChannels` in `{1,2,4}`) exposes multi-channel AXI4 DMA masters
above `g6lc_apu_vgsys` while keeping `g6lc_apu_sys` single-port compatible.
