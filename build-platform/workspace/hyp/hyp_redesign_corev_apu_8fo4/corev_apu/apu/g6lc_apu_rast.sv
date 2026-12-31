// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Raster engine (G2a): CLEAR fills one attachment per work item —
// color attachment 0 by default, or the depth attachment `da` when
// da_valid is set (D32_SFLOAT raw f32 words, D16_UNORM packed u16);
// DRAW runs the vertex→raster→fragment chain.  Attribute gather
// reads the vertex buffers into VS input records
// (APU_SH_ATTR_STRIDE, 9 slots — slot 8 carries
// {VertexIndex, InstanceIndex, 0, 0}) honoring per-binding
// inputRate (instance-rate attributes are indexed by the absolute
// instance index), issues an APU_SH_WORK_VS batch per ≤
// APU_RAST_VS_BATCH vertices on the ShaderCore work port, then
// scan-converts each primitive against the VS output records: a
// clip-space Sutherland–Hodgman clipper cuts each primitive against
// the six frustum planes (w≤0 vertices are regenerated, not
// dropped), NDC+viewport transform to 16.8 fixed point,
// signed-area cull/front-face handling, a scissor-clamped bounding
// box, and a top-left-rule point sample at each pixel center.
// Triangle list/strip/fan topologies; indexed
// draws fetch UINT16/UINT32 indices (OOB → index 0 + robust) and
// gl_VertexIndex = index + vertexOffset.  With a depth attachment,
// early-Z tests (and optionally writes) the interpolated z before
// the fragment enters the FS batch — unless the FS module flags
// fs_late (writes FragDepth or contains kill/demote), in which
// case the depth test+write moves to the ROP and sources z from
// FS-out record slot 8 (APU_SH_FSOUT_BI: word0 FragDepth when the
// module declares builtin 22, else the interpolated z; word1 bit0
// is the shader discard flag, which suppresses colour AND depth
// writes).  Fragments accumulate into FS
// input records (FragCoord at slot 0, the fs_in_mask locations
// perspective-corrected) and flush in APU_SH_WORK_FS batches of ≤
// APU_RAST_FS_BATCH; the ROP then processes every valid color
// attachment (FS-out location l → ca[l]): per-attachment blending
// in f32 on the fpnew units (dst read-back, VkBlendFactor/Op on
// color and alpha, blendConstants from the draw record), encode to
// R8G8B8A8/B8G8R8A8_UNORM or _SRGB (12-bit linear → 8-bit sRGB via
// APU_SRGB_ENC, alpha stays linear), and byte strobes per
// colorWriteMask.
//
// The scratch rings (vs_in/vs_out/fs_in/fs_out, in the pkg's fixed
// order, each 64 B aligned) are carved once from the device-private
// arena through one lazy vgpages ALLOC_PRIV of
// APU_RAST_SCRATCH_BYTES at the first work record and never freed.
//
// Datapath: exactly one each of fpnew_fma (FP32), the E906
// correctly-rounding fpnew_divsqrt_th_32, and fpnew_cast_multi.
// The per-fragment chain (S_F_LE0) and the per-location varying
// chain (S_F_V0) issue one job per cycle on the shared units —
// operands latch in fp_*_q while the unit computes the previous
// job and its result is captured the following cycle.  Other float
// work still uses the t_fpgo()/S_FPW request-return path: fp_iss_q
// is held until the targeted unit's in_ready, out_valid is a single-
// cycle pulse, and the return state captures fp_res_q at its ENTRY.
// (S_FPS stays in the enum but is no longer visited.)
// Integer edge/area math is
// plain 64-bit logic.  The big tables are flops in v1: the
// 3-vertex × 8-location × vec4 varying cache (3 KiBit), the
// 64-entry fs_xy fragment table, and the 24-byte gather window —
// first pixel, not throughput.
//
// Timing/area note: the FSM is a slow micro-sequencer (one memory
// word in flight); the only wide combinational cone is the three
// 64-bit edge multiplies in the scan state.  All float operands are
// still registered before the unit and all results registered after
// it — interleaving adds no new combinational path.  FMA and
// converter jobs are flop → unit → flop in a single cycle with no
// unit input register; the divider keeps its register (its accepted
// operands live in that register, so the chains may reuse fp_a_q/
// fp_b_q once dq_ir shows acceptance).  The flop tables above
// dominate the area (~5 KiBit).
//
// RP4 write-behind queue: the eleven record-write states (clear
// beats, vs_in attribute + slot-8 writes, depth/stencil, fs_in slot0
// + varying writes, ROP pixel writes) no longer park in S_MPW for
// their own response.  Each pushes {addr,data,strb} into a two-entry
// flop FIFO (wq_*) and advances; the port mux serves the FIFO head
// first — still exactly one outstanding request — and pops it on the
// response.  S_MPW keeps serving the unconverted reads and is gated
// on an empty queue, so the accepted-request order (and therefore
// every (addr,data,strb,we) the port sees) is identical to the
// pre-RP4 sequence, only issued back-to-back instead of one state
// round-trip apart.  Wave launch (S_VS_ISS/S_FLUSH) and done
// (S_FIN_OK/S_FIN_BAD) hold while any entry is valid, so the shader
// core never starts on unresponded writes and done is never reported
// with a write pending.
//
// Timing impact: the queue is flops only (~2 x 136 bits + 3 state
// bits); the port mux adds one 2:1 select in front of mp_req_o and
// mp_req_valid_o.  There is no new combinational path from the port
// response into the datapath beyond wq_pop -> wq_ok -> the issuing
// state's hold enable; push addresses/data are the same flop-sourced
// expressions the old mp_*_q registers captured.
//
// Review checklist: always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 constant-zero netlist, queue entries
// flops only (no SRAM), FIFO order preserved, one outstanding
// request, drain before wave launch / done.
//
// Known limits: stencil is the D24S8 high byte (front ops only).
// Point list is one pixel at the vertex.
// Line list/strip are 1 px Bresenham, flat colour from the first
// vertex, no line clip or width. Strips and fans must fit one
// vertex batch, subpass color reference l → attachment l
// (identity), no MSAA, single viewport.
// depthClampEnable clamps window z to the viewport and skips
// near/far clipping.
// Constant depth bias is applied (r = 1 for D32, 2^-16 for D16),
// then slopeFactor times the triangle's max edge |dz|/span, then
// depthBiasClamp. Lines and points have slope 0.
// area/edge values are shifted into int32 for the float λ path (the
// exact inside test stays 64-bit), scissor offsets are unsigned.
module g6lc_apu_rast
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_srgb_pkg::*;
#(
  parameter bit Enable = 1'b0,
  // draw-path counters (W1.5; also the source for primitives-generated
  // and pipeline-statistics queries).  0 = no cells.
  parameter bit PerfCountersEn = 1'b0,
  // FP0: per-stage busy-cycle classes (bench-read; 0 = no cells)
  parameter bit PerfClassEn = 1'b0,
  // TP5 vertex reuse: post-transform cache entries; 0 = reuse off
  parameter int unsigned VtxCacheEntries = 0,
  // FP10-B: on-chip 16x16 tile buffer + 4x4 HiZ early-reject; 0 = off
  parameter bit TileBufEn = 1'b0,
  // W8: post-VS TES primitive generator + GS primitive assembler between
  // the VS batch and primitive assembly; 0 = bit-identical legacy path
  parameter bit TessGsEn = 1'b0,
  // FP3: NR1 write-burst clear beats per AXI burst (1,2,4,8).  1 keeps
  // the legacy single-beat t_wq clear path bit- and cycle-identical.
  parameter int unsigned ClearBurstBeats = 1,
  // RP5: scan two adjacent 2x2 quads per step when both are empty
  // (1 = legacy single-quad skip, 2 = dual-quad empty-span skip).
  parameter int unsigned ScanQuadsPerClk = 1,
  // FP6-B: fragment/varying interpolation FMA lanes.  2 = legacy two-lane
  // component-pair issue; 4 = quad-FMA vec4 + overlapped LE0/PXI/PY2.
  parameter int unsigned InterpFmaLanes = 2,
  // FP10-C: ROP fast path — active-attachment priority skip + 2-beat
  // NR1 FS-out read burst.  0 = legacy per-attachment scan.
  parameter bit RopFastEn = 1'b0,
  // Wave-4 cycle-centric knobs (CS-1/CS-2/CS-6).  0 = legacy bit- and
  // cycle-identical.  InterpPipeEn pipelines the quad-FMA interp chain
  // (requires InterpFmaLanes>=4); RopWcEn coalesces wq writes through the
  // NR1 write-combiner; VtxBurstEn bursts the vertex window gather.
  parameter bit InterpPipeEn = 1'b0,
  parameter bit RopWcEn      = 1'b0,
  parameter bit VtxBurstEn   = 1'b0,
  // Wave-6 screen-space pipe partitioning: this instance rasterizes only
  // the 16-row strips owned by PipeId within a PipeCount-pipe cluster
  // (g6lc_apu_rast_cluster).  PipeCount==1 owns every strip -> 100%
  // cycle- and bit-identical to the legacy single pipe; PipeCount>1 makes
  // the ownership tests compile-time and deletes the skip arms.
  parameter int unsigned PipeCount   = 1,
  parameter int unsigned PipeId      = 0,
  // Wave-10B: opt-in post-setup triangle broadcast from Pipe 0 to peers
  // (default 0: measured +3.6%/+7.7% regression on rasterize-dominated
  // draws because Pipe 0's monolithic FSM starves peers while shading its
  // own pixels; keep available for setup/clip-heavy workloads or future
  // decoupled Geometry Front-End).
  parameter bit          PrimBcastEn = 1'b0,
  // Wave-35 Cut-A1: GeomFeOnly = dedicated geometry front-end + descriptor
  // producer (never rasterizes); PixBeMode = pure pixel consumer that keeps
  // its own PipeId for tile ownership (PipeId==0 is a valid consumer).
  // Both default 0 -> legacy behaviour unchanged.
  parameter bit          GeomFeOnly = 1'b0,
  parameter bit QuadPipeEn = 1'b0,
  parameter bit InterpAheadEn = 1'b0,
  parameter bit RopPipeEn = 1'b0,
  parameter bit          PixBeMode  = 1'b0,
  // Wave-N Early-Z depth prefetch pipe (g6lc_apu_depth_pipe): overlaps a
  // single-beat depth-attachment read with fragment interpolation so
  // S_DZ_RD consumes a parked texel.  0 = legacy on-demand read.
  parameter bit DepthPipeEn = 1'b0,
  // Wave-N opt-in 8x8 fine tile distribution (TS=3) for >=4 pipes.
  parameter bit TileFineEn = 1'b0,
  // Cut-1 dedicated blend/RMW path: a blend-enabled UNORM8 colour
  // attachment drains through a two-phase read-modify-write (FS-out read,
  // packed-dst read, g6lc_apu_rop_blend) instead of the raw write.
  parameter bit RopBlendEn = 1'b0,
  // Cut-3 double-buffered VSO ring + async batch-header FIFO (GeomFeEn).
  parameter bit BatPipeEn = 1'b0,
  // Cut-4 coherent per-pipe 16-entry 64-bit tile read cache.
  parameter bit TileRcacheEn = 1'b0
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  // cmdexec work-port record + draw sideband (rd_i/desc_i/push_*
  // valid with work_valid_i; rd_i is the resolved draw record)
  input  logic              work_valid_i,
  output logic              work_ready_o,
  input  apu_cmdexec_work_t work_i,
  input  apu_rast_draw_t    rd_i,
  input  apu_sh_desc_t      desc_i,
  input  logic [6:0]        push_n_i,
  input  logic [2047:0]     push_i,
  output logic              done_o,
  output apu_sh_done_t      done_pl_o,
  // ShaderCore work port (VS/FS wave batches; desc/push are the
  // latched draw-accept copies replayed with every wave)
  output logic              sh_work_valid_o,
  input  logic              sh_work_ready_i,
  output logic [31:0]       sh_ctype_o,
  output logic [7:0][31:0]  sh_imm_o,
  output logic [2:0]        sh_slot_o,
  output apu_sh_desc_t      sh_desc_o,
  output logic [6:0]        sh_push_n_o,
  output logic [2047:0]     sh_push_o,
  input  logic              sh_done_i,
  input  apu_sh_done_t      sh_done_pl_i,
  // Wave-engine watchdog drain: a returned shader completion may still
  // own an accepted memory response; draw retirement must wait for it.
  input  logic              sh_drain_i,
  // shared aperture memory port (dom=1, single outstanding)
  output logic              mp_req_valid_o,
  input  logic              mp_req_ready_i,
  output apu_mp_req_t       mp_req_o,
  input  logic              mp_rsp_valid_i,
  input  apu_mp_rsp_t       mp_rsp_i,
  // CS-2c: dedicated write-combiner aperture.  When RopWcEn==1 the
  // g6lc_apu_rop_wc NR1 write stream owns this port outright, so
  // framebuffer write bursts never arbitrate against the S_MPW read
  // port above; the cluster/vgtop/vgsys chain widens apmem by one
  // port per raster pipe to carry it.  Constant-idle when RopWcEn==0.
  output logic              rop_mp_req_valid_o,
  input  logic              rop_mp_req_ready_i,
  output apu_mp_req_t       rop_mp_req_o,
  input  logic              rop_mp_rsp_valid_i,
  input  apu_mp_rsp_t       rop_mp_rsp_i,
  // vgpages requester (lazy one-time ALLOC_PRIV of the scratch rings)
  output logic              pg_req_valid_o,
  input  logic              pg_req_ready_i,
  output apu_vgpages_req_t  pg_req_o,
  input  logic              pg_cpl_valid_i,
  output logic              pg_cpl_ready_o,
  input  apu_vgpages_cpl_t  pg_cpl_i,
  output logic              busy_o,
  // {pixel writes, triangles assembled (before culling), busy cycles}
  // since reset
  output logic [3*32-1:0]   stat_o,
  // §3a query-statistics bus {fs_invocations, occlusion_samples,
  //   ia_primitives, ia_vertices} — the four draw-stage counters the
  //   bounded statistics mask 0x87 reads (VS-invocations reuse the
  //   ia_vertices value per the model).  All four are free-running and
  //   monotonic; cmdexec differences them across a Begin/End window.
  output logic [4*32-1:0]   qry_stat_o,
  // R3 record store: the record/clip carve's aperture (dom=1) base —
  // vsi_q, the lowest of the six OFF_* buffers (OFF_VSI=0) — and its
  // valid strobe (scr_ok_q, set once S_ALLOC_W latches the ALLOC_PRIV
  // base).  vgsys forwards these to apmem.rec_base_i/rec_en_i so the
  // apmem tc_sram fast-path can recognise record accesses.  The window
  // is [scratch_base_o, +APU_REC_CARVE_BYTES); it covers all six
  // buffers (max extent ~39 KiB < 64 KiB).
  output logic [31:0]       scratch_base_o,
  output logic              scratch_valid_o,
  // ---- Wave-7 shared geometry front-end broadcast + batch barrier ----
  // g6lc_apu_rast_cluster wires PipeId==0's fe_*_o broadcast into every
  // PipeId>0 pipe's fe_*_i so the peers skip the gather/VS/TessGs front-end
  // and assemble directly on Pipe 0's transformed-vertex stream.  All of
  // this is dead logic when PipeCount<=1 (the *_i inputs carry safe
  // defaults so a standalone g6lc_apu_rast needs no external wiring).
  //   fe_bat_valid_o : 1-cycle pulse when Pipe 0's front-end commits a
  //     batch to primitive assembly (S_PR_I0), batch-skip (S_BATNEXT) or
  //     fault (S_FIN_BAD); the qualifier/data outputs are stable that cycle.
  output logic              fe_bat_valid_o,
  output logic [31:0]       fe_vso_base_o,
  output logic [63:0]       fe_brk_o,
  output logic [5:0]        fe_nv_o,
  output logic              fe_fault_o,
  output logic              fe_discard_o,
  // batch-end barrier: high while this pipe waits at S_BATSYNC for every
  // peer (fe_all_bat_done_i = AND of all pipes' fe_bat_done_o) before the
  // next S_DR_BATCH, so Pipe 0 cannot overwrite vso_q under a peer's reads.
  output logic              fe_bat_done_o,
  // fe_*_i are only consumed when PipeCount>1 && PipeId>0 (and
  // fe_all_bat_done_i only inside S_BATSYNC, entered only when PipeCount>1),
  // so unconnected standalone instances safely read them as 0.
  input  logic              fe_bat_valid_i,
  input  logic [31:0]       fe_vso_base_i,
  input  logic [63:0]       fe_brk_i,
  input  logic [5:0]        fe_nv_i,
  input  logic              fe_fault_i,
  input  logic              fe_discard_i,
  input  logic              fe_all_bat_done_i,
  // ---- Wave-10B shared post-setup triangle broadcast (PipeCount>1) ----
  // fe_tri_bcast_o is a held level: this draw is a broadcastable triangle
  // topology (list/strip/fan/adjacency, no tess/GS) so Pipe0 runs setup once
  // and peers rasterize only their owned tiles.  Peers latch it on
  // fe_bat_valid_i into fe_tb_q.  Pipe0 pushes one apu_fe_prim_t per output
  // triangle (S_PR_RCD) plus one eob token per batch (S_BATNEXT) into the
  // cluster's per-peer 2-deep FIFOs; peers pop them in S_PR_WAIT.  These are
  // dead when PipeCount<=1.
  //   fe_prim_mask_o bit i targets peer pipe (i+1); bit PipeId==0 unused.
  //   fe_clp_rd_o reports a peer still fetching varyings out of Pipe0's clip
  //   ring; the cluster ORs it with FIFO clip-pending into
  //   fe_peers_clp_safe_i so Pipe0 cannot overwrite clp_q/ctp_q under those
  //   reads (S_CLP_WAIT before the next S_CP_* clip).
  output logic              fe_tri_bcast_o,
  input  logic              fe_tri_bcast_i,
  output logic              fe_prim_vld_o,
  input  logic              fe_prim_rdy_i,
  output apu_fe_prim_t      fe_prim_o,
  // Wave-35: mask is now pipe-indexed [7:0] — bit p targets pixel pipe p
  // (p = 0..PipeCount-1).  Legacy PrimBcastEn producers leave bit 0 clear
  // (Pipe0 rasterizes its own share); a GeomFeOnly producer sets bit p for
  // every pixel pipe p that owns a tile of the bbox (incl. pipe 0).
  output logic [7:0]        fe_prim_mask_o,
  output logic              fe_prim_pop_o,
  input  logic              fe_prim_avail_i,
  input  apu_fe_prim_t      fe_prim_i,
  output logic              fe_clp_rd_o,
  input  logic              fe_peers_clp_safe_i,
  // Cut-3 BatPipeEn consumer readiness: high while this consumer sits in
  // S_FE_WAIT awaiting the next batch header from the cluster FIFO.
  output logic              fe_need_bat_o
);
  if (!Enable) begin : gen_off
    assign stat_o = '0;
    assign qry_stat_o = '0;
    assign work_ready_o = 1'b0;
    assign done_o = 1'b0; assign done_pl_o = '0;
    assign sh_work_valid_o = 1'b0; assign sh_ctype_o = '0;
    assign sh_imm_o = '0; assign sh_slot_o = '0;
    assign sh_desc_o = '{default: '0}; assign sh_push_n_o = '0; assign sh_push_o = '0;
    assign mp_req_valid_o = 1'b0; assign mp_req_o = '0;
    assign rop_mp_req_valid_o = 1'b0; assign rop_mp_req_o = '0;
    assign pg_req_valid_o = 1'b0; assign pg_req_o = '0;
    assign pg_cpl_ready_o = 1'b0;
    assign busy_o = 1'b0;
    assign scratch_base_o = '0; assign scratch_valid_o = 1'b0;
    assign fe_bat_valid_o = 1'b0; assign fe_vso_base_o = '0;
    assign fe_brk_o = '0; assign fe_nv_o = '0;
    assign fe_fault_o = 1'b0; assign fe_discard_o = 1'b0;
    assign fe_bat_done_o = 1'b0;
    assign fe_tri_bcast_o = 1'b0; assign fe_prim_vld_o = 1'b0;
    assign fe_prim_o = '0; assign fe_prim_mask_o = '0;
    assign fe_prim_pop_o = 1'b0; assign fe_clp_rd_o = 1'b0;
    assign fe_need_bat_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | work_valid_i |
                    (|work_i) | (|rd_i) | (|desc_i) | (|push_n_i) |
                    (|push_i) | sh_work_ready_i | sh_done_i |
                    (|sh_done_pl_i) | sh_drain_i |
                    mp_req_ready_i | mp_rsp_valid_i |
                    (|mp_rsp_i) | rop_mp_req_ready_i | rop_mp_rsp_valid_i |
                    (|rop_mp_rsp_i) |
                    pg_req_ready_i | pg_cpl_valid_i |
                    (|pg_cpl_i) | fe_bat_valid_i | fe_fault_i |
                    fe_discard_i | fe_all_bat_done_i |
                    (|fe_vso_base_i) | (|fe_brk_i) | (|fe_nv_i);
  end else begin : gen_on

    // Wave-38 Cut-1A: pixel datapath present only when NOT a pure
    // GeomFeOnly front-end.  Compile-time constant -> generate blocks and
    // the st_eff FSM remap below fold it away per configuration.
    localparam bit HasPixBe = !GeomFeOnly;
    localparam int unsigned VSB  = APU_RAST_VS_BATCH;   // 63
    localparam int unsigned FSB  = APU_RAST_FS_BATCH;   // 64
    localparam int unsigned ASTR = APU_SH_ATTR_STRIDE;  // 144
    localparam int unsigned VSTR = APU_SH_VARY_STRIDE;  // 160 (largePoints slot 9)
    // FS-in records are 176 B (144 B FragCoord+varyings + 24 B
    // barycentric payload + 8 B PointCoord vec2); VS-out/clip/
    // vertex-cache records are 160 B (the VSTR largePoints slot);
    // VS-in/FS-out attribute records stay 144 B.
    localparam int unsigned FSISTR = APU_SH_FSIN_STRIDE;  // 176
    // scratch carve order (pkg): vs_in, vs_out, fs_in, fs_out,
    // clip_out, clip_tmp — each base 64 B aligned.  The two 9-record
    // clip rings are the S-H ping-pong buffers; clip_out always
    // holds the final polygon (the fan-triangulated records the
    // setup path then reads through the selectable record base).
    localparam int unsigned OFF_VSI = 0;
    localparam int unsigned OFF_VSO = VSB * ASTR;                          // 9072
    localparam int unsigned OFF_FSI = (OFF_VSO + VSB * VSTR + 63) & ~63;   // 19200
    localparam int unsigned OFF_FSO = OFF_FSI + FSB * FSISTR;              // 30464
    localparam int unsigned OFF_CLP = (OFF_FSO + FSB * ASTR + 63) & ~63;
    localparam int unsigned OFF_CTP = OFF_CLP + ((9 * VSTR + 63) & ~63);
    // TP5 vertex reuse (scatter-v1).  The six rings above end at
    // CTP_END = 42112, leaving ~23 KiB of carve slack to 64 KiB —
    // OFF_VTXC parks the compacted VS-output ring (vso_c, VSB*VSTR)
    // there so it is served by the existing isrec_w window.  The
    // post-transform cache entries do NOT fit the carve; they live in
    // apmem's parallel isvtx_w window appended at scratch_base+128 KiB
    // (VTX_WIN_B bytes), which is why the ALLOC_PRIV request below grows
    // by exactly that amount.  Cache entry stride = one tag word (8 B)
    // + the VSTR post-transform record = VSTR+8 = 168 B, mirroring
    // g6lc_apu_pkg::APU_VTX_ENTRY_WORDS/BYTES on the apmem side.
    localparam int unsigned CTP_END  = OFF_CTP + ((9 * VSTR + 63) & ~63);
    localparam int unsigned OFF_VTXC = CTP_END;                    // 42112
    localparam int unsigned VTXC_STR = VSTR + 8;                  // 168 B/entry
    localparam int unsigned VTX_WIN_B = VtxCacheEntries * VTXC_STR;
    // FP6 frag-pipeline overlap: bank-1 frag-in (FSI) records park in the
    // carve slack right after the vso_c ring (OFF_VTXC + VSB*VSTR ends at
    // 52736).  FSI bank-1 = FSB*FSISTR = 11264 B -> OFF_FSI1+11264 = 64000,
    // still < 64 KiB, so NO record-SRAM growth is needed (unlike a full
    // FSI+FSO pair).  FSO stays single: its writer (shader) and reader
    // (ROP) are ordered by the deferred drain before each wave launch.
    localparam int unsigned OFF_FSI1 = (OFF_VTXC + VSB * VSTR + 63) & ~63; // 52224
    // FP6 double-buffered FS-out: the deferred drain reads the frag bank
    // the shader just wrote, so a second FSO window lets frag production
    // run a full batch ahead without the single fso_q aliasing.  Bank 1
    // reuses scratch the pixel pipe never touches: on PixBeMode the VSO
    // record ring (9072..18287) is dead (vso_q is overwritten by the
    // front-end peer's fe_vso_q); elsewhere 64 KiB..74 KiB sits inside
    // the already-allocated 128 KiB APU_RAST_SCRATCH_BYTES window.
    localparam int unsigned OFF_FSO1 = PixBeMode ? OFF_VSO : 32'h0001_0000;

    typedef enum logic [8:0] {
      S_IDLE,
      S_ALLOC, S_ALLOC_W,
      S_OP,
      S_CLR_X, S_CLR_N,
      S_DR_HW, S_DR_HH, S_DR_DZ,
      S_DR_BATCH,
      S_GA_ISET, S_GA_IBX,
      S_GA_ATTR, S_GA_DIV, S_GA_RD, S_GA_CVT,
      S_GA_U8I, S_GA_U8M, S_GA_U8S,
      S_GA_W0, S_GA_W1, S_GA_S8A, S_GA_S8B,
      S_VS_ISS, S_VS_WAIT,
      S_PR_I0, S_PR_I0B, S_PR_I1, S_PR_I2, S_PR_W,
      S_T0R, S_T1R, S_T2R,
      S_T0X, S_T0Y, S_T0Z, S_T1X, S_T1Y, S_T1Z, S_T2X, S_T2Y, S_T2Z,
      S_T0SA, S_T0SF, S_T0SM, S_T0SC, S_T0YA, S_T0YF, S_T0YM, S_T0YC,
      S_T0ZF,
      S_T1SA, S_T1SF, S_T1SM, S_T1SC, S_T1YA, S_T1YF, S_T1YM, S_T1YC,
      S_T1ZF,
      S_T2SA, S_T2SF, S_T2SM, S_T2SC, S_T2YA, S_T2YF, S_T2YM, S_T2YC,
      S_T2ZF,
      // Cut D (InterpPipeEn): zero-bubble + i_dsq-overlapped vertex
      // transform.  S_TVP_A waits for the background 1/w(i_dsq) operand
      // accept (dq_ir) so fp_*_q is free for the i_fma/i_cvt stream;
      // S_TVP runs the per-vertex NDC/viewport op chain one op/cycle.
      S_TVP_A, S_TVP,
      S_PR_AREA, S_PR_SHF, S_PR_BBX,
      S_PR_RCI, S_PR_RCD, S_PR_VF, S_PR_VF2,
      // Wave3: S_PR_VB is an mp_ret_q marker (never a st_q value) that
      // selects the 2-beat NR1 varying-prefetch read burst in S_MPW.
      S_PR_VB,
      S_SCAN,
      S_F_LE0, S_F_LE1, S_F_LE2,
      S_F_L0, S_F_L1, S_F_L2,
      S_F_P0, S_F_P1, S_F_P2,
      S_F_S0, S_F_S1, S_F_RD,
      S_F_Z1, S_F_Z2, S_F_Z3,
      S_F_PXI, S_F_PXM, S_F_PYI, S_F_PYM,
      S_DZ_RD, S_DZ_DI, S_DZ_DM, S_DZ_C2, S_DZ_WR,
      S_F_W0, S_F_W1,
      S_F_LSET,
      S_F_V0, S_F_V1, S_F_V2, S_F_VS, S_F_VN,
      S_F_VW0, S_F_VW1,
      // G2b clip-space clipper: outcode eval (gw = 4096*w per
      // vertex), then Sutherland–Hodgman over the violated planes
      // ping-ponging {in,out} vertex rings; emit states write
      // VS-out-format records (slot 0 + fs_in_mask locations)
      S_OC_G1, S_OC_G2, S_OC_G3, S_OC,
      S_CP_RP0, S_CP_RP1, S_CP_RP2, S_CP_DD, S_CP_DG,
      S_CP_EDGE, S_CP_ENX,
      S_CP_IT0, S_CP_IT1, S_CP_IT2,
      S_CP_ILP,
      S_CP_IR0, S_CP_IR1, S_CP_IR2, S_CP_IR3,
      S_CP_IS, S_CP_IF, S_CP_IW2, S_CP_IW3, S_CP_IW4,
      S_CP_CB0, S_CP_CB1, S_CP_CBL, S_CP_CBR, S_CP_CBQ, S_CP_CBW,
      S_CP_PDN,
      S_F_PY2, S_F_LNEXT,
      S_FLUSH, S_FS_WAIT, S_DGATE,
      S_ROP_R0, S_ROP_R1, S_ROP_R2, S_ROP_D1, S_ROP_D2,
      // FP10-C: S_ROP_RB is an mp_ret_q marker (never a st_q value) that
      // selects the 2-beat NR1 FS-out colour read burst inside S_MPW.
      S_ROP_RB,
      S_ROP_F8, S_ROP_LRD, S_ROP_LDI, S_ROP_LDM,
      S_ROP_LC, S_ROP_LWR,
      S_ROP_DI, S_ROP_DM, S_ROP_DS,
      S_BL_SAT, S_BL_MM,
      S_BL_F1, S_BL_F1B, S_BL_F2B,
      S_BL_M2, S_BL_OP, S_BL_ST,
      S_ROP_WR, S_ROP_NX,
      S_BATNEXT,
      S_FIN_OK, S_FIN_BAD,
      S_MPW,
      S_FPS, S_FPW,
      // 1 px line list/strip.  Appended so the clip-state numbers
      // the unit TB pins (S_OC_G1 .. S_CP_PDN) do not move.
      S_LN_VF, S_LN_VF2, S_LN_VF3, S_LN_INIT, S_LN_PIX, S_LN_STEP,
      S_DB0, S_DBCR, S_DB1, S_DB2,
      S_DS0, S_DS1, S_DS2, S_DS3, S_DS4, S_DS5, S_DS6,
      S_ROP_LOP,
      // Line clip.  Appended so earlier state numbers stay put.
      S_LC_D0, S_LC_DG, S_LC_DD, S_LC_T0, S_LC_T1, S_LC_TL,
      S_LC_C0, S_LC_C1, S_LC_C2, S_LC_N,
      // TP5 vertex-cache reuse (VtxCacheEntries>0, indexed, instance==1,
      // !xfb, !vs_sidefx).  Appended so all earlier state numbers hold.
      S_VT_TAG,      // classify the probed cache tag (hit vs miss)
      S_VT_HIT,      // hit: arm the 20-word cache->vso[j_q] copy burst
      S_VT_CP,       // copy burst: read cache word -> queue vso write
      S_VT_MISS,     // miss: record out_slot, enter packed-miss gather
      S_VT_SC,       // post-VS scatter: vso_c[m] -> vso[out_slot[m]]
      S_VT_F0,       // fill miss setup: cache tag write + first rec read
      S_VT_FL,       // post-VS cache fill: vso_c[m] -> cache entry record
      // fragmentShaderBarycentric: per-fragment barycentric payload
      // writes at FS-in record +144.  Appended so all earlier state
      // numbers hold.  S_F_W1 exits here only when |dr_q.fs_bary_mask;
      // rs_q is final (the deferred rdiv capture has drained) and the
      // ik-chain's lam_q/pv_q still hold this fragment's weights.
      S_F_WB0,       // issue MUL(pv0*rs) fp + MUL(pv1*rs) fp2 in parallel
      S_F_WB1,       // capture pv0*rs/pv1*rs -> conv_q[0..1]; issue MUL(pv2*rs)
      S_F_WB2,       // capture pv2*rs -> conv_q[2]
      S_F_WB3,       // t_wq @+144 {persp.y, persp.x}
      S_F_WB4,       // t_wq @+152 {nopersp.x, persp.z}
      S_F_WB5,       // t_wq @+160 {nopersp.z, nopersp.y} -> S_F_LSET
      // lgpt largePoints: POINT_LIST fetches gl_PointSize (VS-out record
      // slot 9, byte 144) before varying/init so S_LN_INIT can size the
      // point square.  Appended so all earlier state numbers hold.
      S_PT_PSZ,      // capture PointSize f32 -> continue varying/init
      // lgpt PointCoord: FS-in record +168 {t,s} f32 for point
      // primitives.  S_LN_INIT issues one DIV for the per-point scale
      // K = 2^-8/size (S_PC_K captures it); each fragment then runs two
      // I2F + two FMADD t_fpgo jobs (S_PC_X0..S_PC_T1) and one t_wq.
      // Appended so all earlier state numbers hold.
      S_PC_K,        // capture K = 1/(256*size) -> S_LN_PIX
      S_PC_X0,       // issue I2F(num_x); ret S_PC_Y0
      S_PC_Y0,       // capture num_x_f; issue I2F(num_y); ret S_PC_S0
      S_PC_S0,       // capture num_y_f; issue FMADD(num_x_f*K+0.5); ret S_PC_T0
      S_PC_T0,       // capture s; issue FMADD(num_y_f*K+0.5); ret S_PC_T1
      S_PC_T1,       // capture t -> t_wq FSIN@168 {t,s} -> S_F_LSET
      // MSAA Stage C: per-sample early-Z depth+stencil.  Appended so all
      // earlier state numbers hold.  Entered from S_F_PY2 (and the
      // depth-bias return db_ret_q) only when dr_q.msaa_samples!=1; the
      // single-sample S_DZ_* path is untouched.  The fragment's centre
      // depth zc_w is shared by every sample (sampleShading off); each
      // covered sample gets its own plane-offset read/decode/compare/
      // stencil/write on the serial mp port, accumulating ms_dpass_q.
      S_MSD0,        // latch coverage, clear pass mask, find first sample
      S_MSD_RD,      // issue mp read at ms_daddr_w -> S_MPW
      S_MSD_DI,      // decode depth texel (+stencil byte) like S_DZ_DI
      S_MSD_DM,      // fp normalize like S_DZ_DM -> S_MSD_C
      S_MSD_C,       // stencil test + depth compare -> pass bit, ->WR/NX
      S_MSD_WR,      // t_wq depth(+stencil) for this sample -> S_MSD_NX
      S_MSD_NX,      // advance sample cursor -> S_MSD_RD or S_MSD_DONE
      S_MSD_DONE,    // all samples done -> help_q if none passed -> S_F_W0
      // MSAA Stage D: per-sample colour write for the shareable (no
      // blend / no logic-op) passthrough — rop_data/rop_strb are
      // sample-invariant so only the write ADDRESS differs per sample.
      S_ROP_WI,      // latch colour mask, find first covered sample
      S_ROP_WS,      // t_wq colour to sample ms_c_s_q -> next/NX
      // MSAA Stage D remainder: per-sample blend + logic-op.  Both need
      // each covered sample's OWN dst texel (samples diverge once any
      // earlier fragment wrote them), so the whole dst-read -> op ->
      // write sequence re-runs per sample.  S_ROP_BN issues the dst
      // read at ms_ca_addr_w (sample-plane offset) and re-enters
      // S_ROP_DI (blend) or S_ROP_LOP (logic-op, selected by ms_lop_q);
      // S_ROP_WR writes the result to the same per-sample address then
      // loops back through S_ROP_BN until the coverage cursor
      // (ms_cnxt_w) is exhausted.  Dual-src blend (S_ROP_D1/D2) is the
      // remaining single-sample dst-read path — the oracle has no
      // dual-src support, so it cannot be verified yet.
      S_ROP_BN,      // issue per-sample dst read -> S_MPW/S_ROP_DI|LOP
      // W8 TES/GS vertex stages (TessGsEn).  Appended so all earlier state
      // numbers hold.  Entered from the three post-VS handoffs when the
      // draw record enables TES or GS; each runs its unit's full
      // generate/assemble sequence and rejoins primitive assembly on the
      // original VS records (S_PR_I0).
      S_TESS_GO,     // pulse u_tess.start_i -> S_TESS_RUN
      S_TESS_RUN,    // free-run tessellation; latch prim_count on done
      S_GS_GO,       // pulse u_gs_asm.inv_start_i, clear vertex cursor
      S_GS_RUN,      // one emit_vtx_i strobe per VS vertex (tag=gs_idx_q)
      S_GS_END,      // wait for the 2-cycle counter pipeline, then join
      // FP3 NR1 write-burst clear (ClearBurstBeats>1).  Appended so all
      // earlier state numbers hold.  S_CLR_B streams the captured beats
      // on the shared mp port (req_ready is the per-beat accept strobe);
      // S_CLR_BW awaits the single write response, then advances the
      // clear cursor exactly like S_CLR_N.
      S_CLR_B, S_CLR_BW,
      // Wave-7 shared front-end broadcast + batch-end barrier.  Appended
      // so all earlier state numbers hold.  S_FE_WAIT parks a PipeId>0
      // pipe (which skips gather/VS/TessGs) until Pipe 0's fe_bat_valid
      // broadcast lands the shared vso/brk/nv; S_BATSYNC is the barrier
      // every pipe crosses before the next S_DR_BATCH.  Both are dead
      // when PipeCount<=1.
      S_FE_WAIT, S_BATSYNC,
      // Wave-10B shared post-setup triangle broadcast.  Appended so all
      // earlier state numbers hold; dead when PipeCount<=1 or the draw is
      // not a broadcastable triangle topology.
      //   S_PR_PUSH : Pipe0 holds a post-S_PR_RCD descriptor (or the batch
      //     eob token) until the cluster accepts it into every targeted
      //     peer FIFO (fe_prim_rdy_i), then continues.
      //   S_PR_WAIT : PipeId>0 peer pops its next descriptor; eob ->
      //     S_BATNEXT, else loads the post-setup registers and joins
      //     S_PR_VF (skipping all of S_PR_I0..S_PR_RCD).
      //   S_CLP_WAIT: Pipe0 parks before a clip-space clip (S_CP_RP0)
      //     until every peer has drained its clip-ring reads
      //     (fe_peers_clp_safe_i), so clp_q/ctp_q are never overwritten
      //     under a peer's varying fetch.
      S_PR_PUSH, S_PR_WAIT, S_CLP_WAIT,
      S_GA_CVT0, S_GA_IBXB, S_POST_VS, S_PR_I0A, S_PR_I0W, S_PR_RCD2,
      S_CLR_Y, S_CLR_YSKIP, S_FLUSH_FQ,
      S_F_PXI2, S_F_PY3, S_DZ_C2B, S_MSD_CB,
      S_ROP_LC0, S_ROP_LC1, S_FS_OK,
      S_DS1B, S_DS2B, S_DB1B,
      S_BL_MMB, S_BL_F1A, S_BL_F1C,
      S_OCB, S_CP_PDNB, S_LC_T0B,
      S_LN_INIT2, S_LN_PIX0, S_LN_BSTEP, S_BATNEXT2,
      S_OP_DRAW, S_GA_CVT_F16, S_GA_U8SB, S_SCAN_WRAP, S_SCAN_XWRAP, S_SCAN_XSKIP, S_SCAN_YSKIP, S_DZ_C2A, S_BL_F10, S_BL_F1B0,
      S_FMA_HOLD
    } st_e;
    st_e st_q;

    // ---- latched record + sideband -------------------------------------
    apu_rast_draw_t dr_q;
    apu_sh_desc_t   desc_q;
    logic [6:0]     push_n_q;
    logic [2047:0]  push_q;
    logic [31:0]    wid_q;
    logic [31:0]    robust_q;
    logic [7:0]     code_q;

    // ---- scratch ring bases (carved once) ------------------------------
    logic           scr_ok_q;
    logic [31:0]    vsi_q, vso_q, vso0_q, fsi_q, fso_q, fso1_q, clp_q, ctp_q;
    logic [31:0]    fsi1_q;                 // FP6 frag-in bank-1 base

    // ---- memory-port sequencer ------------------------------------------
    // S_MPW issues one request (held until ready), then waits for the
    // single response; mp_acked_q marks the accepted request.  The
    // windowed gather (mp_ret_q == S_GA_RD) chains word reads; the
    // varying prefetch chains two words via S_PR_VF/S_PR_VF2.
    logic           mp_acked_q, mp_we_q;
    logic [63:0]    mp_addr_q, mp_data_q;
    logic [7:0]     mp_strb_q;
    logic [63:0]    mp_res_q;
    st_e            mp_ret_q;

    // RP4 write-behind queue: a two-entry FIFO in front of the memory
    // port.  The eleven record-write states push {addr,data,strb}
    // here and advance immediately instead of parking in S_MPW; the
    // port serves the head entry first (the one-outstanding-request
    // contract is unchanged) and pops it when its response returns.
    // S_MPW still serves the unconverted reads and is gated on an
    // empty queue, so a read can never be accepted before every
    // earlier queued write has responded.
    logic [1:0]         wq_v_q;
    logic [1:0]         wq_fsi_q;
    logic               wq_acked_q;
    logic [63:0]        wq_addr_q [2];
    logic [63:0]        wq_data_q [2];
    logic [7:0]         wq_strb_q [2];
    logic               wq_pop, wq_ok;
    // FP3: marks the S_CLR_B/S_CLR_BW clear-burst mp transaction as
    // outstanding (beats accepted, single write response still due) so the
    // RP4 response invariant accounts for this third mp source alongside
    // the wq head and the S_MPW read.
    logic               clr_mp_out_q;
    // CS-2: NR1 write-combiner (g6lc_apu_rop_wc) taps the wq head — it
    // accepts each head beat into its coalescing buffer (pix_ready_o)
    // and drains runs of adjacent beats as NR1 bursts, so every t_wq
    // call site and the two-entry queue are untouched.  RopWcEn=0 leaves
    // the gen_off tie-offs and the legacy direct wq->mp path identical.
    logic               wc_pix_ready, wc_idle_raw;
    logic               wc_from_queue_q;
    wire                wc_pop_w, wc_idle_w, wq_empty_w, wc_flush_w;
    // CS-2b: FS-out scratch reads (fso_q ring) are disjoint from every
    // framebuffer attachment the wq/combiner writes — they may proceed
    // while combiner-buffered pixel beats keep coalescing, provided the
    // NR1 port itself is not mid-burst.  All mp_ret_q values below are
    // only ever assigned at fso_q read sites (S_ROP_R0 colour/FragDepth,
    // S_ROP_R1/R2 second beats, S_ROP_D1/D2 dualSrc secondary source,
    // and the S_ROP_WR fused next-fragment colour prefetch).
    wire                mp_disjoint_rd_w, wq_disjoint_ok_w;

    // ---- FP10-B tile_buf + 4x4 HiZ early-reject -------------------------
    // u_tile_buf shadows one 16x16 tile of D32 depth so a fully-covered
    // 4x4 quad can early-reject an occluded fragment before its DRAM
    // depth read (see g6lc_apu_tile_buf.sv).  TileBufEn=0 leaves the
    // gen_off tie-offs and the gate below off — bit-identical.
    logic        tb_valid_q;
    logic [11:0] tb_tx_q, tb_ty_q;
    logic [31:0] perf_hiz_rej_q;

    // ---- W8 tess_unit + gs_asm (TessGsEn) -------------------------------
    // Post-VS TES/GS vertex stages inserted between the VS batch and
    // primitive assembly.  Counters/pulses are observable FSM state; the
    // units' vertex/primitive payloads are not fed back into
    // rasterization — S_PR_I0 still consumes the original VS records.
    logic [31:0] perf_tess_prims_q;
    logic [31:0] perf_gs_prims_q;
    logic [31:0] perf_gs_verts_q;
    logic        perf_gs_clamped_q;
    logic [6:0]  gs_idx_q;
    logic [1:0]  gs_wait_q;
    logic        tess_start_q, gs_start_q, gs_emit_q, gs_endp_q;
    // registered unit-output taps (driven by the instances below)
    wire         tess_done_w, gs_clamped_w;
    wire [15:0]  tess_pcnt_w, gs_prims_w, gs_verts_w;
    // TES outer levels ride the draw-unused clear_color slots so tests
    // pass exact FP32 levels with no struct bloat (0 -> default 2.0f);
    // inner = {outer[0], outer[1]}.
    wire [3:0][31:0] tess_outer_w = {
        (dr_q.clear_color[3] != 32'h0) ? dr_q.clear_color[3] : 32'h4000_0000,
        (dr_q.clear_color[2] != 32'h0) ? dr_q.clear_color[2] : 32'h4000_0000,
        (dr_q.clear_color[1] != 32'h0) ? dr_q.clear_color[1] : 32'h4000_0000,
        (dr_q.clear_color[0] != 32'h0) ? dr_q.clear_color[0] : 32'h4000_0000 };
    // GS max output verts clamped to the assembler's 128-vertex cap.
    wire [7:0]  gs_maxv_w   = (dr_q.gs_max_verts > 9'd128)
                              ? 8'd128 : dr_q.gs_max_verts[7:0];
    // u_tess free-runs while the FSM waits in S_TESS_RUN.
    wire         tess_vrdy_w = (st_q == S_TESS_RUN);

    // ---- fpnew sequencer --------------------------------------------------
    // fp_kind_q 0=fma 1=dsq 2=cvt; fp_o_q: fma 0=FMADD 1=ADD 2=MUL,
    // cvt 0=I2F 1=F2I; fp_mod_q: fma-ADD subtract / cvt unsigned.
    logic [1:0]     fp_kind_q, fp_o_q;
    logic           fp_mod_q;
    logic [31:0]    fp_a_q, fp_b_q, fp_c_q, fp_res_q;
    st_e            fp_ret_q;
    logic           fp_iss_q;
    // FP6-opt(i): second FMA lane for the S_F_V0 varying chain.  The 16
    // per-location jobs form 4 independent per-component accumulator
    // chains; two component jobs of the same op issue per cycle on
    // i_fma / i_fma2.  fp2_* mirror the fp_* operand flops for lane B.
    logic [1:0]     fp2_o_q;
    logic           fp2_mod_q;
    logic [31:0]    fp2_a_q, fp2_b_q, fp2_c_q;
    logic           fp2_iss_q;
    // FP6-B: lanes C/D operand flops for the quad-FMA (InterpFmaLanes==4)
    // vec4 varying chain and the overlapped S_F_LE0 fragment chain.
    // fp3_*/fp4_* mirror fp2_*; written only on the InterpFmaLanes>=4
    // paths so InterpFmaLanes==2 leaves them constant (no cells after
    // synthesis once i_fma3/i_fma4 are generate-gated off).
    logic [1:0]     fp3_o_q, fp4_o_q;
    logic           fp3_mod_q, fp4_mod_q;
    logic [31:0]    fp3_a_q, fp3_b_q, fp3_c_q;
    logic [31:0]    fp4_a_q, fp4_b_q, fp4_c_q;
    logic           fp3_iss_q, fp4_iss_q;
    // RP2: per-cycle issue step counters for the two interpolation
    // chains (S_F_LE0 fragment chain, S_F_V0 varying chain).  ik_q is
    // 0 on entry to either and returns to 0 on exit; rsd_q marks a
    // divider result still pending when the chain reached its end.
    logic [4:0]     ik_q;
    logic           rsd_q;
    // FP6: rdiv_q marks a deferred 1/wsum divider capture — set when
    // S_F_LE0 leaves its chain with the divider still in flight on a
    // frag that takes the direct S_F_PY2->S_F_W0 path (no early-Z, so
    // no second divider or fp issue can interleave).  dq_res is then
    // grabbed in the always_ff tail and rs_q is first consumed at
    // S_F_W1, which holds until rdiv_q clears.
    logic           rdiv_q;
    // Cut D (InterpPipeEn): pipelined vertex-transform state.  tv_v_q is
    // the vertex being transformed (0,1,2); tv_st_q the one-op/cycle
    // pipeline step (0..13); vdiv_q marks a background i_dsq 1/w divide
    // for vertex tv_v_q+1 still in flight — dq_res is captured into
    // vrw_q[tv_v_q+1] by the async dq_ov grab ahead of the FSM case so a
    // same-cycle S_TVP relaunch of the NEXT divide still wins.
    logic [1:0]     tv_v_q;
    logic [3:0]     tv_st_q;
    logic           vdiv_q;
    // Cut C (pipe4_w): S_F_VW1 pre-launch tag — armed by t_prelaunch_vw1
    // on the accepted S_F_V0 exit (ik_q==4, or ik_q==3 under unit_norm_w)
    // or on the accepted S_F_VW0 write —
    // 0 = none, 1 = next-varying op0 already issued on all four lanes,
    // 2 = next-fragment N_c already issued on lanes B/C/D.
    logic [1:0]     vw1_pre_q;

    // fpnew wiring
    logic [2:0][31:0] fma_ops;
    fpnew_pkg::operation_e fma_op;
    logic                 fma_mod, fma_iv, fma_ir, fma_ov;
    logic [31:0]          fma_res;
    // FP6-opt(i): lane-B FMA wires (S_F_V0 component pairs only).
    logic [2:0][31:0] fma2_ops;
    fpnew_pkg::operation_e fma2_op;
    logic                 fma2_mod, fma2_iv, fma2_ir, fma2_ov;
    logic [31:0]          fma2_res;
    // FP6-B: lanes C/D fpnew wires (InterpFmaLanes>=4 only).
    logic [2:0][31:0] fma3_ops, fma4_ops;
    fpnew_pkg::operation_e fma3_op, fma4_op;
    logic                 fma3_mod, fma3_iv, fma3_ir, fma3_ov;
    logic                 fma4_mod, fma4_iv, fma4_ir, fma4_ov;
    logic [31:0]          fma3_res, fma4_res;
    logic [1:0][31:0]     dq_ops;
    fpnew_pkg::operation_e dq_op;
    logic                 dq_iv, dq_ir, dq_ov;
    logic [31:0]          dq_res;
    logic [31:0]          cv_ops;
    fpnew_pkg::operation_e cv_op;
    fpnew_pkg::roundmode_e cv_rnd;
    logic                 cv_mod, cv_iv, cv_ir, cv_ov;
    logic [31:0]          cv_res;
    // CS-1b: dedicated I2F lanes for the S_F_LE0 parallel-CVT collapse
    // (InterpPipeEn only).  Operands are driven combinationally from the
    // stable e_q/shf_q fragment edges; results are read one cycle later
    // exactly like cv_res.  Tied to 0 when the generate block is off.
    logic [31:0]          cv2_res, cv3_res;

    // The FSM holds one operand bundle. Issue each lane once and let
    // its output register park the result until the whole bundle retires.
    logic [3:0] fma_sent_q;
    wire [3:0] fma_req_w = {fma4_iv, fma3_iv, fma2_iv, fma_iv};
    wire [3:0] fma_valid_w = {fma4_ov, fma3_ov, fma2_ov, fma_ov};
    wire [3:0] fma_offer_w = fma_req_w & ~fma_sent_q;
    wire [3:0] fma_fire_w = fma_offer_w & {fma4_ir, fma3_ir, fma2_ir, fma_ir};
    wire fma_stall_w = |(fma_req_w & ~fma_valid_w);
    wire fma_write_wait_w;
    wire fma_out_ready_w = !fma_stall_w && !fma_write_wait_w;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) fma_sent_q <= '0;
      else if (fma_out_ready_w) fma_sent_q <= '0;
      else fma_sent_q <= fma_sent_q | fma_fire_w;
    end

    g6lc_apu_fpnew_fma #(
      .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(0),
      .PipeConfig(fpnew_pkg::BEFORE),
      .TagType(logic), .AuxType(logic)
    ) i_fma (
      .clk_i, .rst_ni,
      .operands_i(fma_ops), .is_boxed_i(3'b111),
      .rnd_mode_i(fpnew_pkg::RNE), .op_i(fma_op),
      .op_mod_i(fma_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(fma_offer_w[0]), .in_ready_o(fma_ir),
      .flush_i(1'b0),
      .result_o(fma_res), .status_o(),
      .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(fma_ov), .out_ready_i(fma_out_ready_w),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );
    // FP6-opt(i): dedicated second FMA lane, used only by the S_F_V0
    // component-pair issue.  Same parameters as i_fma so both lanes
    // produce bit-identical results for the same operands/op.
    // Wave-38: i_fma2 is issued only from pixel fragment states
    // (S_F_LE0/S_F_W*/S_F_V0/S_ROP_* via fp2_iss_q), never by the
    // GeomFeOnly front-end -> generate-gate it off under GeomFeOnly.
    if (HasPixBe) begin : gen_fma2
      g6lc_apu_fpnew_fma #(
        .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(0),
        .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_fma2 (
        .clk_i, .rst_ni,
        .operands_i(fma2_ops), .is_boxed_i(3'b111),
        .rnd_mode_i(fpnew_pkg::RNE), .op_i(fma2_op),
        .op_mod_i(fma2_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(fma_offer_w[1]), .in_ready_o(fma2_ir),
        .flush_i(1'b0),
        .result_o(fma2_res), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(fma2_ov), .out_ready_i(fma_out_ready_w),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
    end else begin : gen_no_fma2
      assign fma2_res = 32'h0;
      assign fma2_ov  = 1'b0;
      assign fma2_ir  = 1'b1;
    end
    // FP6-B: lanes C/D — two more single-cycle FMA units, instantiated
    // only when InterpFmaLanes==4 so the 2-lane build keeps zero extra
    // cells.  Identical configuration to i_fma/i_fma2.  Wave-38: also
    // gated on HasPixBe (pixel interpolation lanes only).
    if (HasPixBe && (InterpFmaLanes >= 4)) begin : gen_fma34
      g6lc_apu_fpnew_fma #(
        .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(0),
        .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_fma3 (
        .clk_i, .rst_ni,
        .operands_i(fma3_ops), .is_boxed_i(3'b111),
        .rnd_mode_i(fpnew_pkg::RNE), .op_i(fma3_op),
        .op_mod_i(fma3_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(fma_offer_w[2]), .in_ready_o(fma3_ir),
        .flush_i(1'b0),
        .result_o(fma3_res), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(fma3_ov), .out_ready_i(fma_out_ready_w),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
      g6lc_apu_fpnew_fma #(
        .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(0),
        .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_fma4 (
        .clk_i, .rst_ni,
        .operands_i(fma4_ops), .is_boxed_i(3'b111),
        .rnd_mode_i(fpnew_pkg::RNE), .op_i(fma4_op),
        .op_mod_i(fma4_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(fma_offer_w[3]), .in_ready_o(fma4_ir),
        .flush_i(1'b0),
        .result_o(fma4_res), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(fma4_ov), .out_ready_i(fma_out_ready_w),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
    end else begin : gen_no_fma34
      assign fma3_res = 32'h0;
      assign fma4_res = 32'h0;
      assign fma3_ov  = 1'b0;
      assign fma4_ov  = 1'b0;
      assign fma3_ir  = 1'b0;
      assign fma4_ir  = 1'b0;
    end
    fpnew_divsqrt_th_32 #(
      .NumPipeRegs(1), .PipeConfig(fpnew_pkg::BEFORE),
      .TagType(logic), .AuxType(logic)
    ) i_dsq (
      .clk_i, .rst_ni,
      .operands_i(dq_ops),
      .is_boxed_i({fpnew_pkg::NUM_FP_FORMATS{2'b11}}),
      .rnd_mode_i(fpnew_pkg::RNE), .op_i(dq_op),
      .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(dq_iv), .in_ready_o(dq_ir),
      .flush_i(1'b0),
      .result_o(dq_res), .status_o(),
      .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(dq_ov), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );
    g6lc_apu_fpnew_cast_multi #(
      // fmt_logic_t is [0:4]: index 0 (FP32) is the MSB;
      // ifmt_logic_t is [0:3]: index 2 (INT32)
      .FpFmtConfig(5'b10000), .IntFmtConfig(4'b0010),
      .NumPipeRegs(0), .PipeConfig(fpnew_pkg::BEFORE),
      .TagType(logic), .AuxType(logic)
    ) i_cvt (
      .clk_i, .rst_ni,
      .operands_i(cv_ops), .is_boxed_i(1'b1),
      .rnd_mode_i(cv_rnd), .op_i(cv_op), .op_mod_i(cv_mod),
      .src_fmt_i(fpnew_pkg::FP32), .dst_fmt_i(fpnew_pkg::FP32),
      .int_fmt_i(fpnew_pkg::INT32),
      .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(cv_iv), .in_ready_o(cv_ir), .flush_i(1'b0),
      .result_o(cv_res), .status_o(),
      .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(cv_ov), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );
    assign fma_ops = {fp_c_q, fp_b_q, fp_a_q};
    assign fma_op  = (fp_o_q == 2'd0) ? fpnew_pkg::FMADD :
                     (fp_o_q == 2'd1) ? fpnew_pkg::ADD : fpnew_pkg::MUL;
    assign fma_mod = fp_mod_q;
    assign fma_iv  = fp_iss_q && fp_kind_q == 2'd0;
    // FP6-opt(i): lane B is FMA-only and dedicated to S_F_V0 pairs.
    assign fma2_ops = {fp2_c_q, fp2_b_q, fp2_a_q};
    assign fma2_op  = (fp2_o_q == 2'd0) ? fpnew_pkg::FMADD :
                      (fp2_o_q == 2'd1) ? fpnew_pkg::ADD : fpnew_pkg::MUL;
    assign fma2_mod = fp2_mod_q;
    assign fma2_iv  = fp2_iss_q;
    // FP6-B: lanes C/D are FMA-only, dedicated to the InterpFmaLanes>=4
    // quad-FMA / overlapped-fragment paths (same op decode as lane B).
    assign fma3_ops = {fp3_c_q, fp3_b_q, fp3_a_q};
    assign fma3_op  = (fp3_o_q == 2'd0) ? fpnew_pkg::FMADD :
                      (fp3_o_q == 2'd1) ? fpnew_pkg::ADD : fpnew_pkg::MUL;
    assign fma3_mod = fp3_mod_q;
    assign fma3_iv  = fp3_iss_q;
    assign fma4_ops = {fp4_c_q, fp4_b_q, fp4_a_q};
    assign fma4_op  = (fp4_o_q == 2'd0) ? fpnew_pkg::FMADD :
                      (fp4_o_q == 2'd1) ? fpnew_pkg::ADD : fpnew_pkg::MUL;
    assign fma4_mod = fp4_mod_q;
    assign fma4_iv  = fp4_iss_q;
    assign dq_ops  = {fp_b_q, fp_a_q};
    assign dq_op   = fpnew_pkg::DIV;
    assign dq_iv   = fp_iss_q && fp_kind_q == 2'd1;
    assign cv_ops  = fp_a_q;
    assign cv_op   = (fp_o_q == 2'd0) ? fpnew_pkg::I2F : fpnew_pkg::F2I;
    assign cv_rnd  = fpnew_pkg::RNE;
    assign cv_mod  = fp_mod_q;
    assign cv_iv   = fp_iss_q && fp_kind_q == 2'd2;

    // ---- helpers --------------------------------------------------------
    // fp32 -> UNORM8/12/16/24, clamped, round-to-nearest:
    // Algebraic identity (p + (1<<(sh-1))) >> sh === ((p >> (sh-1)) + 1) >> 1
    // eliminates the 40/48-bit variable left-shifter and wide pre-shift CPA!
    function automatic logic [7:0] f_f32_u8(input logic [31:0] f);
      logic [31:0] p;
      logic [8:0]  q;
      if (f[31] || (f[30:23] <= 8'd117)) return 8'h00;
      if (f[30:23] >= 8'd127)            return 8'hff;
      p = {1'b1, f[22:0], 8'h00} - {8'h00, 1'b1, f[22:0]};
      q = p[31:23] >> (4'(8'd126 - f[30:23]));
      return 8'((q + 9'd1) >> 1);
    endfunction

    function automatic logic [15:0] f_f32_u16(input logic [31:0] f);
      logic [39:0] p;
      logic [16:0] q;
      if (f[31] || (f[30:23] <= 8'd109)) return 16'h0000;
      if (f[30:23] >= 8'd127)            return 16'hFFFF;
      p = {1'b1, f[22:0], 16'h0000} - {16'h0000, 1'b1, f[22:0]};
      q = p[39:23] >> (5'(8'd126 - f[30:23]));
      return 16'((q + 17'd1) >> 1);
    endfunction

    function automatic logic [23:0] f_f32_u24(input logic [31:0] f);
      logic [47:0] p;
      logic [24:0] q;
      if (f[31] || (f[30:23] <= 8'd101)) return 24'h000000;
      if (f[30:23] >= 8'd127)            return 24'hFFFFFF;
      p = {1'b1, f[22:0], 24'h000000} - {24'h000000, 1'b1, f[22:0]};
      q = p[47:23] >> (5'(8'd126 - f[30:23]));
      return 24'((q + 25'd1) >> 1);
    endfunction

    // p + 0.5 as fp32, exact: binary-tree MSB16 + 4-stage barrel shift (0 17-iter serial loop!)
    function automatic logic [31:0] f_pxc(input logic [15:0] p);
      logic [16:0] m, n;
      logic [7:0]  v8; logic [3:0] v4; logic [1:0] v2;
      logic [3:0]  idx;
      logic [4:0]  hi, sh;
      m = {p, 1'b1};
      if (p == 16'h0) return 32'h3F00_0000; // 0.5f exact
      idx[3] = |p[15:8]; v8 = idx[3] ? p[15:8] : p[7:0];
      idx[2] = |v8[7:4]; v4 = idx[2] ? v8[7:4] : v8[3:0];
      idx[1] = |v4[3:2]; v2 = idx[1] ? v4[3:2] : v4[1:0];
      idx[0] = v2[1];
      hi = {1'b0, idx} + 5'd1;
      sh = 5'd16 - hi;
      n  = sh[3] ? {m[8:0],  8'h0} : m;
      n  = sh[2] ? {n[12:0], 4'h0} : n;
      n  = sh[1] ? {n[14:0], 2'h0} : n;
      n  = sh[0] ? {n[15:0], 1'b0} : n;
      return {1'b0, 8'd126 + {3'h0, hi}, n[15:0], 7'h0};
    endfunction
    function automatic logic [4:0] f_pxc_hi(input logic [15:0] p);
      logic [7:0] v8; logic [3:0] v4; logic [1:0] v2; logic [3:0] idx;
      idx[3] = |p[15:8]; v8 = idx[3] ? p[15:8] : p[7:0];
      idx[2] = |v8[7:4]; v4 = idx[2] ? v8[7:4] : v8[3:0];
      idx[1] = |v4[3:2]; v2 = idx[1] ? v4[3:2] : v4[1:0];
      idx[0] = v2[1];
      return {1'b0, idx} + 5'd1;
    endfunction
    function automatic logic [31:0] f_pxc_s2(
        input logic [15:0] p, input logic [4:0] hi, input logic [4:0] sh);
      logic [16:0] n;
      n = {p, 1'b1} << sh[3:0];
      return (p == 16'h0) ? 32'h3F00_0000
                          : {1'b0, (8'd126 + {3'h0, hi}), n[15:0], 7'h0};
    endfunction

    function automatic logic f_scmp(input logic [2:0] op,
                                    input logic [7:0] s,
                                    input logic [7:0] rf,
                                    input logic [7:0] mask);
      logic [7:0] a, b;
      a = s & mask;
      b = rf & mask;
      unique case (op)
        3'd0:     f_scmp = 1'b0;
        3'd1:     f_scmp = a < b;
        3'd2:     f_scmp = a == b;
        3'd3:     f_scmp = a <= b;
        3'd4:     f_scmp = a > b;
        3'd5:     f_scmp = a != b;
        3'd6:     f_scmp = a >= b;
        default:  f_scmp = 1'b1;
      endcase
    endfunction

    function automatic logic [7:0] f_sop(input logic [2:0] op,
                                         input logic [7:0] oldb,
                                         input logic [7:0] rf,
                                         input logic [7:0] mask);
      logic [7:0] n;
      unique case (op)
        3'd0:     n = oldb;
        3'd1:     n = 8'h00;
        3'd2:     n = rf;
        3'd3:     n = (oldb == 8'hFF) ? 8'hFF : oldb + 8'd1;
        3'd4:     n = (oldb == 8'h00) ? 8'h00 : oldb - 8'd1;
        3'd5:     n = ~oldb;
        3'd6:     n = oldb + 8'd1;
        default:  n = oldb - 8'd1;
      endcase
      f_sop = (oldb & ~mask) | (n & mask);
    endfunction

    function automatic logic [11:0] f_f32_u12(input logic [31:0] f);
      logic [35:0] p;
      logic [12:0] q;
      if (f[31] || (f[30:23] <= 8'd113)) return 12'h000;
      if (f[30:23] >= 8'd127)            return 12'hFFF;
      p = {1'b1, f[22:0], 12'h000} - {12'h000, 1'b1, f[22:0]};
      q = p[35:23] >> (4'(8'd126 - f[30:23]));
      return 12'((q + 13'd1) >> 1);
    endfunction

    // f32 a < b on magnitudes (NaN → false; -0 == +0)
    function automatic logic f_f32_lt(input logic [31:0] a,
                                      input logic [31:0] b);
      if ({a[30:0], b[30:0]} == 62'h0) return 1'b0;
      if (a[31] != b[31])              return a[31];
      return a[31] ? (a > b) : (a < b);
    endfunction

    // depth compare (VkCompareOp 0..7) on f32 values
    function automatic logic f_dcmp(input logic [2:0] op,
                                    input logic [31:0] a,
                                    input logic [31:0] b);
      unique case (op)
        3'd0:     f_dcmp = 1'b0;                       // NEVER
        3'd1:     f_dcmp = f_f32_lt(a, b);             // LESS
        3'd2:     f_dcmp = (a == b);                   // EQUAL
        3'd3:     f_dcmp = f_f32_lt(a, b) || (a == b); // LEQUAL
        3'd4:     f_dcmp = f_f32_lt(b, a);             // GREATER
        3'd5:     f_dcmp = (a != b);                   // NOTEQUAL
        3'd6:     f_dcmp = f_f32_lt(b, a) || (a == b); // GEQUAL
        default:  f_dcmp = 1'b1;                       // ALWAYS
      endcase
    endfunction

    // Wave-42 (Cut 1.2A): fast residual-Newton-Raphson 1/wsum.  For a
    // normal finite FP32 x={s,exp,frac} the 256-entry LUT indexes the top-8
    // fraction bits and returns round((2/m_mid - 1)*1024) with
    // m_mid = 1+(idx+0.5)/256 the bucket-midpoint significand; the seed
    // y0 = {sign, 253-exp, lut, 13'h0} is a ~9-bit-accurate reciprocal that
    // three residual-NR steps on i_fma (y'=fma(y,fma(-x,y,1),y)) refine to
    // full FP32 precision (2 steps leave rare 1-ULP double-rounding diffs).  rcp_fast_ok confines the fast path to the
    // exponent range whose result stays normal (exp in [2,252]); every
    // other exponent falls back to the i_dsq divider unchanged.
    function automatic logic [9:0] f_rcp_lut(input logic [7:0] i);
      case (i)
        8'd0: f_rcp_lut = 10'd1020; 8'd1: f_rcp_lut = 10'd1012; 8'd2: f_rcp_lut = 10'd1004; 8'd3: f_rcp_lut = 10'd996;
        8'd4: f_rcp_lut = 10'd989; 8'd5: f_rcp_lut = 10'd981; 8'd6: f_rcp_lut = 10'd973; 8'd7: f_rcp_lut = 10'd966;
        8'd8: f_rcp_lut = 10'd958; 8'd9: f_rcp_lut = 10'd951; 8'd10: f_rcp_lut = 10'd943; 8'd11: f_rcp_lut = 10'd936;
        8'd12: f_rcp_lut = 10'd929; 8'd13: f_rcp_lut = 10'd921; 8'd14: f_rcp_lut = 10'd914; 8'd15: f_rcp_lut = 10'd907;
        8'd16: f_rcp_lut = 10'd900; 8'd17: f_rcp_lut = 10'd893; 8'd18: f_rcp_lut = 10'd886; 8'd19: f_rcp_lut = 10'd879;
        8'd20: f_rcp_lut = 10'd872; 8'd21: f_rcp_lut = 10'd865; 8'd22: f_rcp_lut = 10'd859; 8'd23: f_rcp_lut = 10'd852;
        8'd24: f_rcp_lut = 10'd845; 8'd25: f_rcp_lut = 10'd838; 8'd26: f_rcp_lut = 10'd832; 8'd27: f_rcp_lut = 10'd825;
        8'd28: f_rcp_lut = 10'd819; 8'd29: f_rcp_lut = 10'd812; 8'd30: f_rcp_lut = 10'd806; 8'd31: f_rcp_lut = 10'd800;
        8'd32: f_rcp_lut = 10'd793; 8'd33: f_rcp_lut = 10'd787; 8'd34: f_rcp_lut = 10'd781; 8'd35: f_rcp_lut = 10'd775;
        8'd36: f_rcp_lut = 10'd768; 8'd37: f_rcp_lut = 10'd762; 8'd38: f_rcp_lut = 10'd756; 8'd39: f_rcp_lut = 10'd750;
        8'd40: f_rcp_lut = 10'd744; 8'd41: f_rcp_lut = 10'd738; 8'd42: f_rcp_lut = 10'd732; 8'd43: f_rcp_lut = 10'd727;
        8'd44: f_rcp_lut = 10'd721; 8'd45: f_rcp_lut = 10'd715; 8'd46: f_rcp_lut = 10'd709; 8'd47: f_rcp_lut = 10'd703;
        8'd48: f_rcp_lut = 10'd698; 8'd49: f_rcp_lut = 10'd692; 8'd50: f_rcp_lut = 10'd687; 8'd51: f_rcp_lut = 10'd681;
        8'd52: f_rcp_lut = 10'd675; 8'd53: f_rcp_lut = 10'd670; 8'd54: f_rcp_lut = 10'd665; 8'd55: f_rcp_lut = 10'd659;
        8'd56: f_rcp_lut = 10'd654; 8'd57: f_rcp_lut = 10'd648; 8'd58: f_rcp_lut = 10'd643; 8'd59: f_rcp_lut = 10'd638;
        8'd60: f_rcp_lut = 10'd633; 8'd61: f_rcp_lut = 10'd627; 8'd62: f_rcp_lut = 10'd622; 8'd63: f_rcp_lut = 10'd617;
        8'd64: f_rcp_lut = 10'd612; 8'd65: f_rcp_lut = 10'd607; 8'd66: f_rcp_lut = 10'd602; 8'd67: f_rcp_lut = 10'd597;
        8'd68: f_rcp_lut = 10'd592; 8'd69: f_rcp_lut = 10'd587; 8'd70: f_rcp_lut = 10'd582; 8'd71: f_rcp_lut = 10'd577;
        8'd72: f_rcp_lut = 10'd572; 8'd73: f_rcp_lut = 10'd567; 8'd74: f_rcp_lut = 10'd562; 8'd75: f_rcp_lut = 10'd558;
        8'd76: f_rcp_lut = 10'd553; 8'd77: f_rcp_lut = 10'd548; 8'd78: f_rcp_lut = 10'd543; 8'd79: f_rcp_lut = 10'd539;
        8'd80: f_rcp_lut = 10'd534; 8'd81: f_rcp_lut = 10'd529; 8'd82: f_rcp_lut = 10'd525; 8'd83: f_rcp_lut = 10'd520;
        8'd84: f_rcp_lut = 10'd516; 8'd85: f_rcp_lut = 10'd511; 8'd86: f_rcp_lut = 10'd507; 8'd87: f_rcp_lut = 10'd502;
        8'd88: f_rcp_lut = 10'd498; 8'd89: f_rcp_lut = 10'd493; 8'd90: f_rcp_lut = 10'd489; 8'd91: f_rcp_lut = 10'd485;
        8'd92: f_rcp_lut = 10'd480; 8'd93: f_rcp_lut = 10'd476; 8'd94: f_rcp_lut = 10'd472; 8'd95: f_rcp_lut = 10'd468;
        8'd96: f_rcp_lut = 10'd463; 8'd97: f_rcp_lut = 10'd459; 8'd98: f_rcp_lut = 10'd455; 8'd99: f_rcp_lut = 10'd451;
        8'd100: f_rcp_lut = 10'd447; 8'd101: f_rcp_lut = 10'd443; 8'd102: f_rcp_lut = 10'd438; 8'd103: f_rcp_lut = 10'd434;
        8'd104: f_rcp_lut = 10'd430; 8'd105: f_rcp_lut = 10'd426; 8'd106: f_rcp_lut = 10'd422; 8'd107: f_rcp_lut = 10'd418;
        8'd108: f_rcp_lut = 10'd414; 8'd109: f_rcp_lut = 10'd410; 8'd110: f_rcp_lut = 10'd407; 8'd111: f_rcp_lut = 10'd403;
        8'd112: f_rcp_lut = 10'd399; 8'd113: f_rcp_lut = 10'd395; 8'd114: f_rcp_lut = 10'd391; 8'd115: f_rcp_lut = 10'd387;
        8'd116: f_rcp_lut = 10'd383; 8'd117: f_rcp_lut = 10'd380; 8'd118: f_rcp_lut = 10'd376; 8'd119: f_rcp_lut = 10'd372;
        8'd120: f_rcp_lut = 10'd369; 8'd121: f_rcp_lut = 10'd365; 8'd122: f_rcp_lut = 10'd361; 8'd123: f_rcp_lut = 10'd358;
        8'd124: f_rcp_lut = 10'd354; 8'd125: f_rcp_lut = 10'd350; 8'd126: f_rcp_lut = 10'd347; 8'd127: f_rcp_lut = 10'd343;
        8'd128: f_rcp_lut = 10'd340; 8'd129: f_rcp_lut = 10'd336; 8'd130: f_rcp_lut = 10'd333; 8'd131: f_rcp_lut = 10'd329;
        8'd132: f_rcp_lut = 10'd326; 8'd133: f_rcp_lut = 10'd322; 8'd134: f_rcp_lut = 10'd319; 8'd135: f_rcp_lut = 10'd315;
        8'd136: f_rcp_lut = 10'd312; 8'd137: f_rcp_lut = 10'd308; 8'd138: f_rcp_lut = 10'd305; 8'd139: f_rcp_lut = 10'd302;
        8'd140: f_rcp_lut = 10'd298; 8'd141: f_rcp_lut = 10'd295; 8'd142: f_rcp_lut = 10'd292; 8'd143: f_rcp_lut = 10'd288;
        8'd144: f_rcp_lut = 10'd285; 8'd145: f_rcp_lut = 10'd282; 8'd146: f_rcp_lut = 10'd279; 8'd147: f_rcp_lut = 10'd275;
        8'd148: f_rcp_lut = 10'd272; 8'd149: f_rcp_lut = 10'd269; 8'd150: f_rcp_lut = 10'd266; 8'd151: f_rcp_lut = 10'd263;
        8'd152: f_rcp_lut = 10'd259; 8'd153: f_rcp_lut = 10'd256; 8'd154: f_rcp_lut = 10'd253; 8'd155: f_rcp_lut = 10'd250;
        8'd156: f_rcp_lut = 10'd247; 8'd157: f_rcp_lut = 10'd244; 8'd158: f_rcp_lut = 10'd241; 8'd159: f_rcp_lut = 10'd238;
        8'd160: f_rcp_lut = 10'd235; 8'd161: f_rcp_lut = 10'd232; 8'd162: f_rcp_lut = 10'd229; 8'd163: f_rcp_lut = 10'd226;
        8'd164: f_rcp_lut = 10'd223; 8'd165: f_rcp_lut = 10'd220; 8'd166: f_rcp_lut = 10'd217; 8'd167: f_rcp_lut = 10'd214;
        8'd168: f_rcp_lut = 10'd211; 8'd169: f_rcp_lut = 10'd208; 8'd170: f_rcp_lut = 10'd205; 8'd171: f_rcp_lut = 10'd202;
        8'd172: f_rcp_lut = 10'd200; 8'd173: f_rcp_lut = 10'd197; 8'd174: f_rcp_lut = 10'd194; 8'd175: f_rcp_lut = 10'd191;
        8'd176: f_rcp_lut = 10'd188; 8'd177: f_rcp_lut = 10'd185; 8'd178: f_rcp_lut = 10'd183; 8'd179: f_rcp_lut = 10'd180;
        8'd180: f_rcp_lut = 10'd177; 8'd181: f_rcp_lut = 10'd174; 8'd182: f_rcp_lut = 10'd172; 8'd183: f_rcp_lut = 10'd169;
        8'd184: f_rcp_lut = 10'd166; 8'd185: f_rcp_lut = 10'd164; 8'd186: f_rcp_lut = 10'd161; 8'd187: f_rcp_lut = 10'd158;
        8'd188: f_rcp_lut = 10'd156; 8'd189: f_rcp_lut = 10'd153; 8'd190: f_rcp_lut = 10'd150; 8'd191: f_rcp_lut = 10'd148;
        8'd192: f_rcp_lut = 10'd145; 8'd193: f_rcp_lut = 10'd142; 8'd194: f_rcp_lut = 10'd140; 8'd195: f_rcp_lut = 10'd137;
        8'd196: f_rcp_lut = 10'd135; 8'd197: f_rcp_lut = 10'd132; 8'd198: f_rcp_lut = 10'd130; 8'd199: f_rcp_lut = 10'd127;
        8'd200: f_rcp_lut = 10'd124; 8'd201: f_rcp_lut = 10'd122; 8'd202: f_rcp_lut = 10'd119; 8'd203: f_rcp_lut = 10'd117;
        8'd204: f_rcp_lut = 10'd115; 8'd205: f_rcp_lut = 10'd112; 8'd206: f_rcp_lut = 10'd110; 8'd207: f_rcp_lut = 10'd107;
        8'd208: f_rcp_lut = 10'd105; 8'd209: f_rcp_lut = 10'd102; 8'd210: f_rcp_lut = 10'd100; 8'd211: f_rcp_lut = 10'd97;
        8'd212: f_rcp_lut = 10'd95; 8'd213: f_rcp_lut = 10'd93; 8'd214: f_rcp_lut = 10'd90; 8'd215: f_rcp_lut = 10'd88;
        8'd216: f_rcp_lut = 10'd86; 8'd217: f_rcp_lut = 10'd83; 8'd218: f_rcp_lut = 10'd81; 8'd219: f_rcp_lut = 10'd79;
        8'd220: f_rcp_lut = 10'd76; 8'd221: f_rcp_lut = 10'd74; 8'd222: f_rcp_lut = 10'd72; 8'd223: f_rcp_lut = 10'd69;
        8'd224: f_rcp_lut = 10'd67; 8'd225: f_rcp_lut = 10'd65; 8'd226: f_rcp_lut = 10'd63; 8'd227: f_rcp_lut = 10'd60;
        8'd228: f_rcp_lut = 10'd58; 8'd229: f_rcp_lut = 10'd56; 8'd230: f_rcp_lut = 10'd54; 8'd231: f_rcp_lut = 10'd51;
        8'd232: f_rcp_lut = 10'd49; 8'd233: f_rcp_lut = 10'd47; 8'd234: f_rcp_lut = 10'd45; 8'd235: f_rcp_lut = 10'd43;
        8'd236: f_rcp_lut = 10'd41; 8'd237: f_rcp_lut = 10'd38; 8'd238: f_rcp_lut = 10'd36; 8'd239: f_rcp_lut = 10'd34;
        8'd240: f_rcp_lut = 10'd32; 8'd241: f_rcp_lut = 10'd30; 8'd242: f_rcp_lut = 10'd28; 8'd243: f_rcp_lut = 10'd26;
        8'd244: f_rcp_lut = 10'd24; 8'd245: f_rcp_lut = 10'd21; 8'd246: f_rcp_lut = 10'd19; 8'd247: f_rcp_lut = 10'd17;
        8'd248: f_rcp_lut = 10'd15; 8'd249: f_rcp_lut = 10'd13; 8'd250: f_rcp_lut = 10'd11; 8'd251: f_rcp_lut = 10'd9;
        8'd252: f_rcp_lut = 10'd7; 8'd253: f_rcp_lut = 10'd5; 8'd254: f_rcp_lut = 10'd3; 8'd255: f_rcp_lut = 10'd1;
        default: f_rcp_lut = 10'd1;
      endcase
    endfunction

    // y0 = sign | biased-exp (253-E) | {lut,13'h0}; the exponent field is
    // only in normal range when f_rcp_fast_ok(x) — the result is ignored
    // otherwise, so the seed need not clamp it.
    function automatic logic [31:0] f_rcp_seed(input logic [31:0] x);
      f_rcp_seed = {x[31], 8'(253 - x[30:23]), f_rcp_lut(x[22:15]), 13'h0};
    endfunction

    function automatic logic f_rcp_fast_ok(input logic [31:0] x);
      f_rcp_fast_ok = (x[30:23] >= 8'd2) && (x[30:23] <= 8'd252);
    endfunction

    // attachment row pitch — the Xfer device-linear rule
    // (align(w*bpp,64)); bpp is 4 for the color/D32 formats and 2
    // for D16_UNORM.
    function automatic logic [31:0] f_pitch2(input logic [15:0] w,
                                             input logic [3:0]  bpp);
      logic [31:0] rb;
      unique case (bpp)
        4'd1:    rb = {16'h0, w};
        4'd2:    rb = {15'h0, w, 1'b0};
        4'd4:    rb = {14'h0, w, 2'b0};
        4'd8:    rb = {13'h0, w, 3'b0};
        default: rb = {14'h0, w, 2'b0};
      endcase
      return (rb + 32'd63) & ~32'd63;
    endfunction

    // raw32 single-word colour attachments (R32_SFLOAT/R32_UINT): the
    // stored pixel is the 32-bit word of fragment-output channel 0
    // (res_q[0]) written raw — no UNORM conversion, no clamp; channels
    // 1..3 are ignored.  colourWriteMask reduces to the R bit (set ->
    // all four bytes, clear -> untouched).  No blending on either;
    // logic op applies to R32_UINT on the whole word but not to
    // R32_SFLOAT (the same rule as sRGB).
    function automatic logic f_is_raw32(input logic [7:0] f);
      return f == 8'(APU_IMG_FMT_R32_SFLOAT) ||
             f == 8'(APU_IMG_FMT_R32_UINT);
    endfunction
    // bytes per pixel for the colour formats the ROP packs into its
    // 8 B write word.  R8_UNORM and R8G8_UNORM are the sub-word
    // attachments — several pixels share one write word and the byte
    // strobes pick the pixel's lanes; R16G16B16A16_SFLOAT is the
    // wide format — one whole 8 B beat per pixel; every other accepted
    // colour format is a 4 B pixel.  Depth formats have their own dpitch.
    function automatic logic [3:0] f_cbpp(input logic [7:0] f);
      if (f == 8'(APU_IMG_FMT_R8_UNORM))           return 4'd1;
      if (f == 8'(APU_IMG_FMT_R8G8_UNORM))         return 4'd2;
      if (f == 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT)) return 4'd8;
      return 4'd4;
    endfunction
    // colour formats that carry no blending: integer RGBA8 and the raw32
    // single-word formats.  R8_UNORM, R8G8_UNORM and R16G16B16A16_SFLOAT
    // are blendable — f_dec_i2f decodes the sub-word dst lanes and
    // S_ROP_DI decodes the fp16 dst beat directly.
    function automatic logic f_noblend(input logic [7:0] f);
      return f == 8'(APU_IMG_FMT_R8G8B8A8_UINT) || f_is_raw32(f);
    endfunction
    // color-attachment format legality
    function automatic logic f_cfmt_ok(input logic [7:0] f);
      return f == 8'(APU_IMG_FMT_R8_UNORM)      ||
             f == 8'(APU_IMG_FMT_R8G8_UNORM)    ||
             f == 8'(APU_IMG_FMT_R8G8B8A8_UNORM) ||
             f == 8'(APU_IMG_FMT_B8G8R8A8_UNORM) ||
             f == 8'(APU_IMG_FMT_R8G8B8A8_SRGB)  ||
             f == 8'(APU_IMG_FMT_B8G8R8A8_SRGB)  ||
             // T3: integer RGBA8 (f_enc8 keeps the low byte, no blend)
             f == 8'(APU_IMG_FMT_R8G8B8A8_UINT)  ||
             // RGBA16F: fp16 channels, whole-beat store, no blend yet
             f == 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT) ||
             f_is_raw32(f);
    endfunction
    function automatic logic f_dfmt_ok(input logic [7:0] f);
      return f == 8'(APU_IMG_FMT_D32_SFLOAT) ||
             f == 8'(APU_IMG_FMT_D16_UNORM) ||
             f == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT);
    endfunction
    // O(1) generated format property LUTs from g6lc_apu_vn_pkg (Plan Pass P3 Step 2)
    function automatic logic f_is_srgb(input logic [7:0] f);
      return f_vn_img_is_srgb(f);
    endfunction
    function automatic logic f_is_bgr(input logic [7:0] f);
      return f_vn_img_is_bgr(f);
    endfunction

    // attribute byte count per accepted format (0 = unsupported)
    // IEEE binary16 -> binary32.  Subnormals flush to signed zero.
    function automatic logic [31:0] f_f16_f32(input logic [15:0] h);
      logic [4:0] e;
      e = h[14:10];
      if (e == 5'h00)
        f_f16_f32 = {h[15], 31'h0};
      else if (e == 5'h1F)
        f_f16_f32 = {h[15], 8'hFF, h[9:0], 13'h0};
      else
        f_f16_f32 = {h[15], 8'(e) + 8'd112, h[9:0], 13'h0};
    endfunction
    // fp32 -> fp16 (RNE, saturates to inf) — same bit-exact port the
    // xfer/shwave engines carry; used by the RGBA16F attachment store
    function automatic logic [15:0] f_f32_f16(input logic [31:0] f);
      logic        s;
      logic [7:0]  e;
      logic [10:0] mr;
      logic [9:0]  sh;
      logic [23:0] m, msh, half;
      s = f[31]; e = f[30:23];
      if (e == 8'hff)
        return {s, 5'h1f, |f[22:0] ? 10'h1 : 10'h0};
      if (e >= 8'd143) return {s, 5'h1f, 10'h0};
      if (e < 8'd102)  return {s, 15'h0};
      m = {1'b1, f[22:0]};
      if (e >= 8'd113) begin
        // normal fp16: exponent field e-112 in [1,30], RNE 23->10
        mr = {1'b0, f[22:13]} +
             (f[12] && (|f[11:0] || f[13]) ? 11'd1 : 11'd0);
        return {s, 15'({5'(e - 8'd112), 10'h0} + {4'h0, mr})};
      end
      // denormal: D = RNE(m / 2^(126-e)); a carry into bit 10 folds
      // into exponent bit 0, giving min-normal naturally
      sh   = 10'(8'd126 - e);                    // e in [102,112]
      half = 24'h1 << (sh - 10'd1);
      msh  = m >> sh;
      if ((m & half) != 24'h0 &&
          ((m & (half - 24'h1)) != 24'h0 || msh[0]))
        msh = msh + 24'd1;
      return {s, 15'(msh[10:0])};
    endfunction

    function automatic logic [31:0] f_sxt8(input logic [7:0] b);
      f_sxt8 = {{24{b[7]}}, b};
    endfunction
    function automatic logic [31:0] f_sxt16(input logic [15:0] h);
      f_sxt16 = {{16{h[15]}}, h};
    endfunction
    // Integer attributes are copied as raw bits.  A missing alpha is
    // the integer 1, not the float 1.
    function automatic logic f_is_int(input logic [7:0] f);
      f_is_int = f == APU_RAST_VF_R32_UINT || f == APU_RAST_VF_R32_SINT ||
                 f == APU_RAST_VF_RG32_UINT || f == APU_RAST_VF_RG32_SINT ||
                 f == APU_RAST_VF_RGB32_UINT || f == APU_RAST_VF_RGB32_SINT ||
                 f == APU_RAST_VF_RGBA32_UINT || f == APU_RAST_VF_RGBA32_SINT;
    endfunction
    // 8- and 16-bit vertex integers are raw words.  Missing components
    // are (0, 0, 0, 1), with the 1 an integer.
    function automatic logic f_is_i8(input logic [7:0] f);
      f_is_i8 = f == APU_RAST_VF_R8_UINT || f == APU_RAST_VF_R8_SINT ||
                f == APU_RAST_VF_RG8_UINT || f == APU_RAST_VF_RG8_SINT ||
                f == APU_RAST_VF_RGB8_UINT || f == APU_RAST_VF_RGB8_SINT ||
                f == APU_RAST_VF_RGBA8_UINT || f == APU_RAST_VF_RGBA8_SINT;
    endfunction
    function automatic logic f_is_i16(input logic [7:0] f);
      f_is_i16 = f == APU_RAST_VF_R16_UINT || f == APU_RAST_VF_R16_SINT ||
                 f == APU_RAST_VF_RG16_UINT || f == APU_RAST_VF_RG16_SINT ||
                 f == APU_RAST_VF_RGB16_UINT || f == APU_RAST_VF_RGB16_SINT ||
                 f == APU_RAST_VF_RGBA16_UINT || f == APU_RAST_VF_RGBA16_SINT;
    endfunction
    function automatic logic f_is_sint(input logic [7:0] f);
      f_is_sint = f == APU_RAST_VF_R8_SINT || f == APU_RAST_VF_RG8_SINT ||
                  f == APU_RAST_VF_RGB8_SINT || f == APU_RAST_VF_RGBA8_SINT ||
                  f == APU_RAST_VF_R16_SINT || f == APU_RAST_VF_RG16_SINT ||
                  f == APU_RAST_VF_RGB16_SINT || f == APU_RAST_VF_RGBA16_SINT;
    endfunction
    function automatic logic [2:0] f_nc(input logic [7:0] f);
      if (f == APU_RAST_VF_R8_UINT || f == APU_RAST_VF_R8_SINT ||
          f == APU_RAST_VF_R16_UINT || f == APU_RAST_VF_R16_SINT)
        f_nc = 3'd1;
      else if (f == APU_RAST_VF_RG8_UINT || f == APU_RAST_VF_RG8_SINT ||
               f == APU_RAST_VF_RG16_UINT || f == APU_RAST_VF_RG16_SINT)
        f_nc = 3'd2;
      else if (f == APU_RAST_VF_RGB8_UINT || f == APU_RAST_VF_RGB8_SINT ||
               f == APU_RAST_VF_RGB16_UINT || f == APU_RAST_VF_RGB16_SINT)
        f_nc = 3'd3;
      else
        f_nc = 3'd4;
    endfunction
    function automatic logic [31:0] f_icomp(
        input logic [191:0] w, input logic [2:0] off,
        input logic [1:0] comp, input logic wide, input logic sgn,
        input logic [2:0] nc);
      logic [15:0] h;
      logic [7:0]  b;
      if ({1'b0, comp} >= nc)
        f_icomp = (comp == 2'd3) ? 32'h1 : 32'h0;
      else if (wide) begin
        h = w[8*off + 16*comp +: 16];
        f_icomp = sgn ? {{16{h[15]}}, h} : {16'h0, h};
      end else begin
        b = w[8*off + 8*comp +: 8];
        f_icomp = sgn ? {{24{b[7]}}, b} : {24'h0, b};
      end
    endfunction

    function automatic logic [4:0] f_asz(input logic [7:0] f);
      unique case (f)
        APU_RAST_VF_R32_SFLOAT:    f_asz = 5'd4;
        APU_RAST_VF_RG32_SFLOAT:   f_asz = 5'd8;
        APU_RAST_VF_RGB32_SFLOAT:  f_asz = 5'd12;
        APU_RAST_VF_RGBA32_SFLOAT: f_asz = 5'd16;
        APU_RAST_VF_R8_UNORM:      f_asz = 5'd1;
        APU_RAST_VF_RG8_UNORM:     f_asz = 5'd2;
        APU_RAST_VF_RGB8_UNORM:    f_asz = 5'd3;
        APU_RAST_VF_RGBA8_UNORM:   f_asz = 5'd4;
        APU_RAST_VF_R8_SNORM:      f_asz = 5'd1;
        APU_RAST_VF_RG8_SNORM:     f_asz = 5'd2;
        APU_RAST_VF_RGB8_SNORM:    f_asz = 5'd3;
        APU_RAST_VF_RGBA8_SNORM:   f_asz = 5'd4;
        APU_RAST_VF_R8_UINT, APU_RAST_VF_R8_SINT: f_asz = 5'd1;
        APU_RAST_VF_RG8_UINT, APU_RAST_VF_RG8_SINT: f_asz = 5'd2;
        APU_RAST_VF_RGB8_UINT, APU_RAST_VF_RGB8_SINT: f_asz = 5'd3;
        APU_RAST_VF_RGBA8_UINT, APU_RAST_VF_RGBA8_SINT: f_asz = 5'd4;
        APU_RAST_VF_R16_UNORM:     f_asz = 5'd2;
        APU_RAST_VF_RG16_UNORM:    f_asz = 5'd4;
        APU_RAST_VF_RGB16_UNORM:   f_asz = 5'd6;
        APU_RAST_VF_RGBA16_UNORM:  f_asz = 5'd8;
        APU_RAST_VF_R16_SNORM:     f_asz = 5'd2;
        APU_RAST_VF_RG16_SNORM:    f_asz = 5'd4;
        APU_RAST_VF_RGB16_SNORM:   f_asz = 5'd6;
        APU_RAST_VF_RGBA16_SNORM:  f_asz = 5'd8;
        APU_RAST_VF_R16_UINT, APU_RAST_VF_R16_SINT: f_asz = 5'd2;
        APU_RAST_VF_RG16_UINT, APU_RAST_VF_RG16_SINT: f_asz = 5'd4;
        APU_RAST_VF_RGB16_UINT, APU_RAST_VF_RGB16_SINT: f_asz = 5'd6;
        APU_RAST_VF_RGBA16_UINT, APU_RAST_VF_RGBA16_SINT: f_asz = 5'd8;
        APU_RAST_VF_R16_SFLOAT:    f_asz = 5'd2;
        APU_RAST_VF_RG16_SFLOAT:   f_asz = 5'd4;
        APU_RAST_VF_RGB16_SFLOAT:  f_asz = 5'd6;
        APU_RAST_VF_RGBA16_SFLOAT: f_asz = 5'd8;
        APU_RAST_VF_R32_UINT, APU_RAST_VF_R32_SINT: f_asz = 5'd4;
        APU_RAST_VF_RG32_UINT, APU_RAST_VF_RG32_SINT: f_asz = 5'd8;
        APU_RAST_VF_RGB32_UINT, APU_RAST_VF_RGB32_SINT: f_asz = 5'd12;
        APU_RAST_VF_RGBA32_UINT, APU_RAST_VF_RGBA32_SINT: f_asz = 5'd16;
        default:                   f_asz = 5'd0;
      endcase
    endfunction

    // blend-factor operand base for factor code f on component c
    // (the ONE_MINUS_* variants share the code's base and are flagged
    // by f_fminus; SRC_ALPHA_SATURATE uses the precomputed 1-dst.a)
    function automatic logic f_fminus(input logic [4:0] f);
      return f == APU_RAST_BF_OM_SRC_COLOR   ||
             f == APU_RAST_BF_OM_DST_COLOR   ||
             f == APU_RAST_BF_OM_SRC_ALPHA   ||
             f == APU_RAST_BF_OM_DST_ALPHA   ||
             f == APU_RAST_BF_OM_CONST_COLOR ||
             f == APU_RAST_BF_OM_CONST_ALPHA ||
             f == APU_RAST_BF_OM_SRC1_COLOR  ||
             f == APU_RAST_BF_OM_SRC1_ALPHA;
    endfunction
    // f32 strictly positive and finite (w > 0 keeps the prim)
    function automatic logic f_wpos(input logic [31:0] w);
      return !w[31] && (w[30:0] != 31'h0) && (w[30:23] != 8'hFF);
    endfunction

    // highest set bit of |v| (for the λ shift); 63 = no bit found
    function automatic logic [5:0] f_msb(input logic [63:0] v);
      logic [63:0] a;
      a = v[63] ? ~v + 64'd1 : v;
      f_msb = 6'd63;
      for (int i = 62; i >= 0; i--)
        if (a[i] && f_msb == 6'd63) f_msb = 6'(i);
    endfunction

    // ---- state -----------------------------------------------------------
    // CLEAR: pre-register converted clear pixel word in its own cold domain (H-PT1)
    logic [63:0]  clr_pix_q;
    logic [31:0]  clr_p32_pre_q;
    logic [63:0]  clr_f16_pre_q;
    logic         clr_rdy_q;
    logic [15:0]  lzc_u16_q;
    logic [15:0]  cy_q, cx_q;
    logic [1:0]   clr_s_q;                  // MSAA: sample-plane cursor
    // FP3 NR1 write-burst clear: captured burst length (beats), remaining
    // beat accepts, and the burst base address.  Only live when
    // ClearBurstBeats>1; the single-beat t_wq path never touches them.
    logic [3:0]   clr_blen_q, clr_brem_q;
    logic [63:0]  clr_baddr_q;
    // DRAW setup
    logic [31:0]  vphw_q, vphh_q, vpdz_q;   // vp.w/2, vp.h/2, maxz-minz
    logic [31:0]  inst_q, bat_q;
    logic [5:0]   nv_q, j_q;
    logic [3:0]   a_q;
    logic [15:0]  lstip_q;                  // Vulkan 1.4 line stipple counter
    logic [7:0]   lstip_sub_q;              // running mod stip_fac (0 dividers!)
    logic [3:0]   lstip_bit_q;              // running pattern bit index (0..15)
    // Iterative restoring divider for rare non-pow2 vb_div (0 combinational '/'!)
    logic [31:0]  gdiv_q_q, gdiv_r_q, gdiv_d_q;
    logic [5:0]   gdiv_i_q;
    logic         gdiv_v_q;
    // Vulkan 1.4 wideLines + multiViewport/Layer + MSAA state
    logic [6:0]   lw_px_q;                  // clamped integer line width [1..64]
    logic signed [7:0] lw_off_q, lw_lo_q, lw_hi_q;
    logic         lw_xmaj_q;                // 1 = X-major (expand Y), 0 = Y-major (expand X)
    // lgpt largePoints: raw f32 gl_PointSize latched from VS-out record
    // slot 9 (byte 144) at S_PT_PSZ; integer size derives via f_line_w.
    logic [31:0]  psz_q;
    // lgpt PointCoord: per-point scale K = 1/(256*size) (f32) latched at
    // S_LN_INIT; per-fragment I2F operands/results for {t,s} at FS-in +168
    logic [31:0]  pc_k_q, pc_fx_q, pc_fy_q, pc_sq_q;
    logic [15:0]  prim_layer_q;             // active primitive Layer (0..2047)
    logic [3:0]   prim_vp_q;                // active primitive ViewportIndex (0..15)
    logic [3:0]   msaa_cov_q;               // per-sample MSAA coverage mask [3:0]
    logic [1:0]   msaa_s_q;                 // active MSAA sample index (0..3)
    // MSAA Stage C: per-sample early-Z depth+stencil result.  ms_dpass_q
    // bit s = covered sample s passed depth+stencil (colour-eligible);
    // ms_dran_q marks that the S_MSD_* sequence ran for the fragment
    // currently in flight so S_F_LSET can fold it into fs_msaa_q.
    logic [3:0]   ms_dpass_q;
    logic         ms_dran_q;
    // MSAA Stage D: per-sample colour-write cursor for the shareable
    // passthrough path (S_ROP_WI/S_ROP_WS).  ms_c_s_q is the sample
    // currently being written; the coverage mask is read live from
    // fs_msaa_q[pend_bank_q][r_q] & dr_q.sample_mask (stable across the
    // whole attachment loop for this fragment).
    logic [1:0]   ms_c_s_q;
    // MSAA Stage D remainder: set by S_ROP_R2's plain-blend branch when
    // the fragment is multisampled, marking that S_ROP_WR is inside the
    // per-sample dst-read+re-blend loop (S_ROP_BN) rather than the
    // single-sample/logic-op/dual-src paths that also reach S_ROP_WR.
    // Cleared by S_ROP_NX at the end of every attachment's ROP drain.
    logic         ms_blend_q;
    // MSAA Stage D remainder: logic-op twin of ms_blend_q — set by
    // S_ROP_R2's lop_on_w branch for multisampled fragments so the same
    // S_ROP_BN->S_ROP_LOP->S_ROP_WR per-sample dst-read+op+write loop
    // runs (logic-op is byte-wise f_lop, no f32 decode).  Mutually
    // exclusive with ms_blend_q; cleared by S_ROP_NX alongside it.
    logic         ms_lop_q;
    // MSAA alphaToCoverage: per-sample coverage-modulation mask latched
    // by S_ROP_R2 from the fragment alpha (mp_res_q[63:32] = the src
    // colour's alpha channel, the same value res_q[3] takes).  bit s is
    // the a2c pass for sample s; the per-sample write states AND it into
    // each t_wq so an a2c-excluded sample keeps its dst texel.  4'hF when
    // alphaToCoverage is off or the draw is single-sample (ms_c_s_q is
    // only ever nonzero under MSAA).  Iteration still walks the full
    // geometric coverage — excluded samples are visited but not written,
    // which is observationally identical to masking coverage for colour.
    logic [3:0]   ms_a2c_q;
    logic [1:0]   i_q;                      // window word cursor
    logic [1:0]   t_q;                      // triangle vertex cursor
    logic signed [31:0] ib_i;               // current vertex index
    logic [191:0] win_q;                    // gather window (3 words)
    logic [1:0]   wn_q;                     // words still to read
    // CS-6: latched per-request flag — this S_GA_RD window read was
    // issued as a multi-beat NR1 burst (VtxBurstEn && >=2 words && no
    // 4 KiB crossing), so S_MPW consumes one rsp per beat until `last`
    // instead of the legacy single-beat re-issue chain.
    logic         ga_burst_q;
    logic [31:0]  caddr_q, gbase_q, gsize_q;// gather addr / bounds
    logic [4:0]   csz_q;
    st_e          gret_q;
    logic [3:0][31:0] conv_q;               // converted attr / frag tmp
    logic [2:0]   c_q;                      // component cursor
    logic [2:0]   u8n_q;                    // UNORM8/SNORM8 components present
    logic         snorm_q, u16_q;
    // primitive transform results
    logic [3:0][31:0] pos_q [3];            // raw Position x,y,z,w
    logic [31:0]  vrw_q [3];                // 1/w
    logic [31:0]  vnd_q [3][3];             // ndc x,y,z
    logic [31:0]  vz_q  [3];                // viewport z
    logic signed [31:0] vxi_q [3], vyi_q [3]; // 16.8 screen coords
    // max |pixel delta| of the three edges, at least 1.  Depth-bias
    // slope is max |dz| over this span.
    function automatic logic [15:0] f_uad(input logic signed [31:0] a,
                                          input logic signed [31:0] b);
      logic signed [15:0] d;
      d = 16'(a >>> 8) - 16'(b >>> 8);
      f_uad = d[15] ? 16'(-d) : 16'(d);
    endfunction
    function automatic logic [15:0] f_mx2(input logic [15:0] a,
                                          input logic [15:0] b);
      f_mx2 = (a > b) ? a : b;
    endfunction
    // TP5: direct-mapped cache entry for a resolved vertex index.
    // ib_i is signed; $unsigned keeps the map total and deterministic.
    // The stored tag (full resolved index + generation + valid) catches
    // every collision, so any bounded map is functionally correct — the
    // modulo only spreads entries across the window.  Guarded against
    // VtxCacheEntries==0 so the (dead) address wires never divide by 0.
    localparam int unsigned VTX_MASK = (VtxCacheEntries > 0) ? (VtxCacheEntries - 1) : 0;
    function automatic logic [15:0] f_vt_ent(input logic signed [31:0] i);
      f_vt_ent = (VtxCacheEntries == 0) ? 16'd0 : 16'($unsigned(i) & VTX_MASK);
    endfunction
    // Next active varying location strictly above cur in the per-draw
    // fs_in_mask (varm_q), or 8 when none remains.  The mask is constant
    // for a draw, so the S_F_LSET inactive-location scan collapses to one
    // priority jump instead of one cycle per masked-off slot.
    // Low-FO4 3-level binary-tree next active varying location (0 8-step serial loop!)
    function automatic logic [3:0] f_nvar(input logic [7:0] m,
                                          input logic [3:0] cur);
      logic [7:0] hi, msk;
      logic [3:0] n4;
      logic [1:0] n2;
      logic [2:0] idx;
      if (cur >= 4'd7) return 4'd8;
      unique case (cur[2:0])
        3'd0:    msk = 8'hFE;
        3'd1:    msk = 8'hFC;
        3'd2:    msk = 8'hF8;
        3'd3:    msk = 8'hF0;
        3'd4:    msk = 8'hE0;
        3'd5:    msk = 8'hC0;
        default: msk = 8'h80;
      endcase
      hi = m & msk;
      if (hi == 8'h00) return 4'd8;
      idx[2] = ~(|hi[3:0]);
      n4     = idx[2] ? hi[7:4] : hi[3:0];
      idx[1] = ~(|n4[1:0]);
      n2     = idx[1] ? n4[3:2] : n4[1:0];
      idx[0] = ~n2[0];
      return {1'b0, idx};
    endfunction
    wire [15:0] span_w = f_mx2(16'd1, f_mx2(
        f_mx2(f_uad(vxi_q[1], vxi_q[0]), f_uad(vyi_q[1], vyi_q[0])),
        f_mx2(f_mx2(f_uad(vxi_q[2], vxi_q[0]), f_uad(vyi_q[2], vyi_q[0])),
              f_mx2(f_uad(vxi_q[2], vxi_q[1]), f_uad(vyi_q[2], vyi_q[1])))));
    // edges: E_k anchored at vertex (k+1)%3, direction to (k+2)%3
    logic signed [31:0] ex_q [3], ey_q [3], edx_q [3], edy_q [3];
    logic [2:0]   tl_q;
    logic signed [63:0] area_q;
    logic [5:0]   shf_q;
    logic [31:0]  rcpa_q;
    logic [15:0]  bx0_q, bx1_q, by0_q, by1_q;
    logic [15:0]  sx_q, sy_q;               // scan cursor
    logic [5:0]   p_q;                      // primitive cursor
    logic [5:0]   base_q;                   // first vertex of this strip/fan
    logic [62:0]  brk_q;                    // indexed restart sentinel per slot
    // ---- TP5 vertex-cache reuse (scatter-v1) ----------------------------
    // All of this is dead logic when VtxCacheEntries==0 (reuse_en is a
    // parameter-folded 0), so the disabled path stays bit-identical and
    // synthesis strips the cone.  mi_q is the packed miss-record index
    // into the dense vsi/vso_c rings; j_q stays the dense assembly
    // position (0..nv_q-1) that primitive setup consumes.  out_sl_q[m]
    // records the assembly position of the m-th miss so the post-VS
    // scatter can place vso_c[m] back at vso[out_sl_q[m]]; m_idx_q[m]
    // latches the resolved index for the post-VS cache tag/fill so the
    // fill loop needs no second index-buffer read.
    logic [5:0]   mi_q;                     // packed miss record index
    logic [4:0]   vt_w;                     // word cursor 0..19
    logic [5:0]   vt_m;                     // scatter/fill miss cursor
    logic [5:0]   vt_j;                     // hit-copy target assembly pos
    logic [5:0]   vt_os;                    // current miss's out_slot
    logic [15:0]  vt_e;                     // cache entry index
    logic [31:0]  vt_ib;                    // resolved index (tag/fill)
    // 31-bit draw generation: the tag is {gen[30:0], idx[31:0], valid} =
    // exactly 64 b, so gen gets every spare bit.  2^31 draws before wrap
    // is unreachable in practice; a wider gen would force truncating the
    // 32-bit resolved index and admit false hits.
    logic [30:0]  vt_gen;                   // per-draw generation serial
    // SRAM retains tags over reset and the generation can wrap. Skip
    // probes until this draw has actually populated the indexed slot.
    localparam int unsigned VtSlots = (VtxCacheEntries == 0) ? 1 : VtxCacheEntries;
    localparam int unsigned VtBits = (VtSlots == 1) ? 1 : $clog2(VtSlots);
    logic [VtSlots-1:0] vt_filled_q;
    logic [5:0]   out_sl_q [VSB];           // assembly pos per miss
    logic [31:0]  m_idx_q  [VSB];           // resolved vertex index per miss
    // reuse_en: indexed draw, single instance, pure VS, cache present.
    // instance_count==1 keeps the key the resolved index alone (Q2);
    // vs_sidefx blocks reuse when the VS may side-effect globally.
    // There is no XFB path in this APU, so no transform-feedback term.
    wire reuse_en = (VtxCacheEntries != 0) &&
                    (dr_q.ib_type != 2'd0) &&
                    (dr_q.instance_count == 32'd1) &&
                    !dr_q.vs_sidefx;
    // Vertex-cache window base (apmem isvtx_w) sits at
    // scratch_base+128 KiB = vsi_q+APU_RAST_SCRATCH_BYTES (OFF_VSI==0).
    // vso_c is the compacted VS-output ring parked at OFF_VTXC in the
    // carve slack, still served by the isrec_w window.  Kept 64-bit so
    // the +128 KiB window offset can never wrap a 32-bit base.
    wire [63:0]  vtx_base_w = apu_mp_vtx_base(vsi_q);
    wire [63:0]  vso_c_w    = {32'h0, vsi_q} + 64'(OFF_VTXC);
    // Resolved vertex index for the vertex currently being probed in
    // S_GA_IBX (mirrors the ib_i assignment there; ib_i itself only
    // updates next cycle, so the probe address needs this comb view).
    // Meaningful only while st_q==S_GA_IBX.
    wire signed [31:0] vt_cur_ib =
        dr_q.vertex_offset +
        (dr_q.ib_type == 2'd3
         ? {24'h0, win_q[8*caddr_q[2:0] +: 8]}
         : dr_q.ib_type == 2'd1
           ? {16'h0, win_q[8*caddr_q[2:0] +: 16]}
           : win_q[8*caddr_q[2:0] +: 32]);
    // Cache byte addresses (8 B aligned).  Entry stride VTXC_STR=168 B:
    // word0 = tag, words1..20 = the VSTR post-transform record.  The
    // entry*168 product is kept in a 48-bit self-determined width (entry
    // <=390 -> <=65520) so nothing truncates before the 64-bit add.
    // Exact 24-bit shift-add constant-stride helpers (eliminates 64-bit carry chains!)
    function automatic logic [63:0] f_mul144(input logic [15:0] e);
      logic [23:0] m;
      m = {1'b0, e, 7'h0} + {4'h0, e, 4'h0};
      return {40'h0, m};
    endfunction
    function automatic logic [63:0] f_mul160(input logic [15:0] e);
      logic [23:0] m;
      m = {1'b0, e, 7'h0} + {3'h0, e, 5'h0};
      return {40'h0, m};
    endfunction
    function automatic logic [63:0] f_mul2b(input logic [31:0] p, input logic [1:0] s);
      logic [33:0] m;
      unique case (s)
        2'd1:    m = {2'b0, p};
        2'd2:    m = {1'b0, p, 1'b0};
        2'd3:    m = {1'b0, p, 1'b0} + {2'b0, p};
        default: m = 34'h0;
      endcase
      return {30'h0, m};
    endfunction
    function automatic logic [63:0] f_mul168(input logic [15:0] e);
      logic [23:0] m;
      m = ({1'b0, e, 7'h0} + {3'h0, e, 5'h0}) + {5'h0, e, 3'h0};
      return {40'h0, m};
    endfunction
    function automatic logic [63:0] f_mulfsin(input logic [15:0] e);
      logic [23:0] m;
      m = ({1'b0, e, 7'h0} + {3'h0, e, 5'h0}) + {4'h0, e, 4'h0};
      return {40'h0, m};
    endfunction
    function automatic logic [63:0] f_add_rec160(input logic [31:0] base, input logic [5:0] idx, input logic [7:0] off);
      logic [13:0] m;
      logic [32:0] s;
      m = ({1'b0, idx, 7'h0} + {3'h0, idx, 5'h0}) + {6'h0, off};
      s = {1'b0, base} + {19'h0, m};
      return {31'h0, s};
    endfunction
    function automatic logic [63:0] f_add_rec144(input logic [31:0] base, input logic [5:0] idx, input logic [7:0] off);
      logic [13:0] m;
      logic [32:0] s;
      m = ({1'b0, idx, 7'h0} + {4'h0, idx, 4'h0}) + {6'h0, off};
      s = {1'b0, base} + {19'h0, m};
      return {31'h0, s};
    endfunction
    wire [63:0]  vt_tag_addr_w  = vtx_base_w + f_mul168(f_vt_ent(vt_cur_ib));
    wire [63:0]  vt_rec_addr_w  = vt_tag_addr_w + 64'd8;   // record word0
    wire [63:0]  vt_e_tag_w     = vtx_base_w + f_mul168(vt_e);
    wire [63:0]  vt_e_rec_w     = vt_e_tag_w + 64'd8;
    // Scatter/fill record + word byte addresses (all exact 64-bit).
    //   vt_src_rec = vso_c[vt_m] record base;  vt_woff* = vt_w*8 / +1*8
    //   vt_vso_os / vt_vso_j = dense vso record bases for scatter/hit.
    wire [63:0]  vt_src_rec  = vso_c_w + f_mul160({10'h0, vt_m});
    wire [63:0]  vt_src_rec_n = vso_c_w + f_mul160({10'h0, vt_m + 6'd1});
    wire [63:0]  vt_vso_os   = {32'h0, vso_q} + f_mul160({10'h0, vt_os});
    wire [63:0]  vt_vso_j    = {32'h0, vso_q} + f_mul160({10'h0, vt_j});
    wire [63:0]  vt_woff     = {56'h0, vt_w, 3'h0};
    wire [63:0]  vt_woff_n   = {56'h0, vt_w + 5'd1, 3'h0};
    wire [63:0]  vt_cch_w    = vt_e_rec_w + vt_woff;         // cache rec wrd
    wire [63:0]  vt_fill_tag = vtx_base_w + f_mul168(f_vt_ent(m_idx_q[vt_m]));
    // Packed miss-record index for the dense vsi ring: when reuse is on,
    // only misses reach S_GA_ATTR..S_GA_S8B and they index vsi by mi_q;
    // when off, every vertex indexes by j_q (bit-identical).
    wire [5:0]   rec_idx_w = reuse_en ? mi_q : j_q;
    logic         ln_q;                     // fragment return is the line walk
    logic         poly_ln_q;                // triangle drawn as three edges
    logic         poly_pt_q;                // triangle drawn as one point per vertex
    logic [1:0]   le_q;
    logic         db_late_q;                 // bias updates FragDepth, else fz
    logic         db_done_q;
    st_e          db_ret_q;
    logic [31:0]  db_cr_q, db_dz_q;
    // FP6-overlap late-Z slope snapshot: the deferred frag drain runs the
    // S_DB0->S_DS* depth-bias chain AFTER frag production may have advanced
    // to the next primitive and overwritten the live vz_q/span_w.  The
    // pending batch's per-primitive slope is captured into the wr_bank_q
    // slot at frag-complete (f_q==0, when vz_q/span_w still belong to the
    // producing primitive — a prim-boundary S_FLUSH already sees the NEXT
    // prim's values); db_late_q selects it for the drain path while early-Z
    // keeps the live registers.  Two banks match the frag-flop ping-pong.
    logic [31:0]  ds_vz_q [2][3];
    logic [15:0]  ds_span_q [2];
    logic [7:0]   stn_q;
    logic [23:0]  std_q;
    logic         st_hold_q;
    logic signed [15:0] lx_q, ly_q, lxe_q, lye_q;
    logic signed [15:0] ldx_q, ldy_q, lxs_q, lys_q;
    logic signed [16:0] lerr_q;
    logic [5:0]   f_q;                      // queued frags (0..FSB-1)
    logic [6:0]   nf_q;                     // in-flight frag count
    // FP6 frag-pipeline overlap: frag records are double-buffered so the
    // rasterizer produces batch N+1 while the shader/ROP drains batch N.
    // wr_bank_q selects the bank frag production writes (FSI + flops);
    // pend_bank_q/dnf_q describe the launched-but-undrained batch the
    // deferred drain (S_FS_WAIT/S_ROP) consumes.  They alternate each
    // flush, so production and drain never share a bank.
    logic         wr_bank_q, pend_bank_q;
    logic         pend_v_q;                 // a launched wave awaits drain
    logic [6:0]   dnf_q;                    // pend batch frag count
    logic [7:0]   pend_layer_q;             // FP6: pend batch primitive Layer[7:0]
    // FP6 decoupled drain lifetime: once the pending wave's FS reports OK
    // the frag batch is handed to i_drain and pend_* is released so frag
    // production for the NEXT batch overlaps the read/write drain.
    // drain_* owns the bank i_drain is actively reading; pend_* describes
    // the wave still inside the shader — they may differ, which is the
    // entire point of the decoupling (double-buffered frag banks).
    logic         drain_v_q;                // i_drain owns a frag bank
    logic         drain_bank_q;             // bank i_drain reads
    logic [6:0]   drain_cnt_q;              // handed-off frag count
    logic [7:0]   drain_layer_q;            // handed-off primitive Layer[7:0]
    st_e          dret_q;                   // drain return (S_FLUSH/S_FIN_OK)
    // ---- Wave-7 shared front-end broadcast + batch barrier ------------
    // PipeId==0: fe_src_q marks "this batch's gather/VS/TessGs front-end is
    // in flight"; when the FSM next lands on a commit state (S_PR_I0 /
    // S_BATNEXT / S_FIN_BAD) the detection block pulses fe_bv_q once and
    // records the discard/fault qualifier — catching EVERY front-end exit
    // (incl. S_MPW detours) without instrumenting each site.  PipeId>0:
    // the free-running capture latches Pipe 0's broadcast into fe_*_q on
    // fe_bat_valid_i (skew-immune); S_FE_WAIT then moves it into
    // vso_q/brk_q/nv_q.  fe_rdy_q is the sticky valid, cleared on consume.
    // Dead logic when PipeCount<=1.
    logic         fe_src_q, fe_bv_q, fe_dc_q, fe_fl_q;
    logic         fe_rdy_q, fe_flt_q, fe_dsc_q;
    logic [31:0]  fe_vso_q;
    logic [63:0]  fe_brk_q;
    logic [5:0]   fe_nv_q;
    // ---- Wave-10B shared post-setup triangle broadcast ------------------
    // PipeId>0: fe_tb_q latches fe_tri_bcast_i on fe_bat_valid_i (this batch
    // uses descriptor broadcast -> S_PR_WAIT instead of primitive assembly).
    // PipeId==0: tb_peer_q marks "this batch has peers consuming descriptors"
    // (set at the fe_bv commit when the draw is a broadcastable triangle
    // topology and the commit was S_PR_I0, i.e. not discard/fault); eob_sent_q
    // guards the single end-of-batch token pushed at S_BATNEXT.  push_eob_q/
    // push_ret_q steer S_PR_PUSH (descriptor vs eob, return state).  clp_rd_q
    // (PipeId>0) is set while a popped clip=1 descriptor's varyings are still
    // being fetched out of Pipe0's clp_q ring; the cluster folds it with FIFO
    // clip-pending into fe_peers_clp_safe_i.  Dead when PipeCount<=1.
    logic         fe_tb_q, clp_rd_q;
    logic         tb_peer_q, eob_sent_q, push_eob_q;
    st_e          push_ret_q;
    // per-fragment temporaries
    logic signed [63:0] e_q [3];
    logic [31:0]  lam_q [3], pv_q [3], rs_q, frag_invw_q, fz_q;
    logic [3:0]   lc_q;                     // location cursor (0..8)
    // fragment tables (flops, v1 — see header note); banked for overlap
    logic [31:0]  fsxy_q  [2][FSB];         // {py[15:0], px[15:0]}
    logic         fs_help_q [2][FSB];       // G2b helper-lane flags
    logic [31:0]  fsz_q   [2][FSB];         // interpolated z (late-Z source)
    // MSAA Stage B: per-fragment per-sample coverage mask [3:0] (bit s =
    // sample s inside).  Written at frag-complete alongside fsxy_q, gated
    // on dr_q.msaa_samples>1; consumed by the Stage C/D depth+colour
    // per-sample paths (unused until then).
    logic [3:0]   fs_msaa_q [2][FSB];
    logic [31:0]  lz_q;                     // late-Z candidate (slot8 word0 or fsz)
    logic         lzdone_q;                 // current fragment's late step ran
    logic [31:0]  var_q [3][8][4];          // [vert][loc][comp] cache
    logic [7:0]   varm_q;                   // locs fetched this prim
    // next ACTIVE varying location above the cursor (or 8 = fragment
    // done); consumed by S_F_VW1 to skip the LSET dispatch on hits
    wire  [3:0]   nva_w = f_nvar(varm_q, lc_q);
    // Wave5 (pipe4_w): 1/wsum is consumed only by the barycentric
    // perspective products (S_F_WB0) and smooth-varying normalization
    // (S_F_V0 op3).  When neither exists the 14-cycle DIV(1.0,WSUM) in
    // S_F_LE0 is provably dead and is skipped outright.  PerVertexKHR
    // locations take the conv_q preload path and never read rs_q.
    wire          need_rs_w = (|dr_q.fs_bary_mask) ||
                              (|(varm_q & ~dr_q.fs_per_vtx_mask));
    // first ACTIVE varying location (0..7) or 8 = none; mirrors the
    // lc_q walk S_F_LSET would perform, hoisted into S_F_W1.
    wire  [3:0]   first_var_w = varm_q[0] ? 4'd0 : f_nvar(varm_q, 4'd0);
    // CS-1: pipeline-overlap enable for the interp chain — legal only
    // with the quad-FMA array (InterpFmaLanes>=4), so the fp3/fp4 lanes
    // it borrows always exist.  InterpPipeEn=0 or IFMA<4 -> legacy.
    wire          pipe4_w = InterpPipeEn && (InterpFmaLanes >= 4);
    // A completed op2 already has the final FP32 bits when normalization
    // is by +1.0. Keep op3 as a buffer if the first write cannot issue.
    wire unit_norm_w = pipe4_w && (ik_q == 5'd3) && !rdiv_q &&
                       (rs_q == 32'h3f800000) && wq_ok;
    wire first_smooth_w = pipe4_w && !(|dr_q.fs_bary_mask) &&
                          first_var_w != 4'd8 && !dr_q.fs_per_vtx_mask[first_var_w[2:0]];
    // Wave-42 (Cut 1.2A): fast residual-NR 1/wsum on i_fma under
    // pipe4_w (6 FMAs over ik5,8..13 — still ~2x faster than i_dsq).  rcp_fast_w selects it at S_F_LE0 ik5 for normal finite
    // WSUM (every other exponent keeps the i_dsq divider); rcp_y0_w is
    // the combinational LUT seed = f_rcp_seed(WSUM), captured into rs_q
    // and fed to NR-FMA#1 as y0.  rcp_fast_w is defined below (after
    // help_q) once the defer predicate's inputs are in scope.
    wire  [31:0]  rcp_y0_w   = f_rcp_seed(fma2_res);
    // CS-1b: two extra I2F converters let S_F_LE0 convert e1/e2 in
    // parallel with i_cvt's e0 at ik_q==0 instead of serializing three
    // CVT issues across ik0..ik2.  Identical fpnew_cast_multi
    // configuration to i_cvt; operands are the same
    // 32'(e_q[i] >>> shf_q) edge values. With lookahead enabled, ik2/3
    // reuse the converters for the following lane after ik1 consumes them.
    // (Placed below the e_q/shf_q declarations for slang
    // declaration-before-use.)  Instantiated only when
    // InterpPipeEn&&InterpFmaLanes>=4 so the InterpPipeEn=0 build keeps
    // zero extra cells.
    // Wave-38: i_cvt2/i_cvt3 are pixel-interpolation I2F lanes issued only
    // from S_F_LE0 — gate them off under GeomFeOnly as well.
    // Interleave lane N+1 casts on the two otherwise idle side converters
    // while N owns the FMA lanes. Only the next lane's results are buffered.
    wire cast_pair, cast_last;
    wire [31:0] ahead_edge [3];
    logic [31:0] ahead_cv_q [3];
    wire [31:0] side2_operand = cast_pair ? ahead_edge[0] :
                               cast_last ? ahead_edge[2] : 32'(e_q[1] >>> shf_q);
    wire [31:0] side3_operand = cast_pair ? ahead_edge[1] : 32'(e_q[2] >>> shf_q);
    if (HasPixBe && InterpPipeEn && (InterpFmaLanes >= 4)) begin : gen_cvt23
      g6lc_apu_fpnew_cast_multi #(
        .FpFmtConfig(5'b10000), .IntFmtConfig(4'b0010),
        .NumPipeRegs(0), .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_cvt2 (
        .clk_i, .rst_ni,
        .operands_i(side2_operand), .is_boxed_i(1'b1),
        .rnd_mode_i(cv_rnd), .op_i(fpnew_pkg::I2F), .op_mod_i(1'b0),
        .src_fmt_i(fpnew_pkg::FP32), .dst_fmt_i(fpnew_pkg::FP32),
        .int_fmt_i(fpnew_pkg::INT32),
        .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i((st_q == S_F_LE0 && ik_q <= 5'd1) || cast_pair || cast_last),
        .in_ready_o(), .flush_i(1'b0),
        .result_o(cv2_res), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(), .out_ready_i(1'b1),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
      g6lc_apu_fpnew_cast_multi #(
        .FpFmtConfig(5'b10000), .IntFmtConfig(4'b0010),
        .NumPipeRegs(0), .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_cvt3 (
        .clk_i, .rst_ni,
        .operands_i(side3_operand), .is_boxed_i(1'b1),
        .rnd_mode_i(cv_rnd), .op_i(fpnew_pkg::I2F), .op_mod_i(1'b0),
        .src_fmt_i(fpnew_pkg::FP32), .dst_fmt_i(fpnew_pkg::FP32),
        .int_fmt_i(fpnew_pkg::INT32),
        .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i((st_q == S_F_LE0 && ik_q <= 5'd1) || cast_pair || cast_last),
        .in_ready_o(), .flush_i(1'b0),
        .result_o(cv3_res), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(), .out_ready_i(1'b1),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
    end else begin : gen_no_cvt23
      assign cv2_res = 32'h0;
      assign cv3_res = 32'h0;
    end
    // Wave-N TileFineEn: opt-in 8x8 fine tile distribution.  TS is the
    // tile-index LSB (pixel = 1<<TS): TS=3 -> 8-px tiles, TS=4 -> the
    // legacy 16-px tiles.  Fine tiles engage only with >=4 pipes (the
    // cfg legality already enforces !TileBufEn); PipeCount<4 or
    // TileFineEn==0 folds TS back to 4 so every partition below is
    // bit-identical to the legacy 16-px scheme.
    localparam int unsigned TS      = (TileFineEn && PipeCount >= 4) ? 3 : 4;
    localparam int unsigned TILE_PX = 1 << TS;
    // Wave-6 pipe ownership: does this pipe rasterize the TILE_PX-row
    // screen strip containing absolute pixel row y?  PipeCount==1 ->
    // every row; PipeCount==2 -> strips alternate on y[TS]; PipeCount==4
    // -> the SAME y[TS] cadence as 2p (y[TS]==PipeId[1]) so the X
    // dimension can split each strip between two pipes (see
    // f_pipe_owns_x).  Compile-time constant when PipeCount==1, so the
    // partition logic synthesizes to nothing on the single-pipe path.
    function automatic logic f_pipe_owns_y(input logic [15:0] y);
      if (PipeCount <= 1)      f_pipe_owns_y = 1'b1;
      else if (PipeCount == 2) f_pipe_owns_y = (y[TS] == PipeId[0]);
      else if (PipeCount == 4) f_pipe_owns_y = (y[TS] == PipeId[1]);
      else                     f_pipe_owns_y = (y[TS] == PipeId[2]);
    endfunction
    // Wave-9/Seam-1b: does this pipe rasterize the TILE_PX-px X tile
    // containing absolute pixel column x?  PipeCount==4 partitions X on
    // x[TS] (the second dimension of the {y[TS],x[TS]} grid); PipeCount==8
    // uses the finer x[TS+1:TS] field — four TILE_PX tiles per
    // 4*TILE_PX-px period, the pipe owning x[TS+1:TS]==PipeId[1:0].
    // PipeCount<=2 owns every column -> folds to constant 1'b1 (zero
    // overhead).
    function automatic logic f_pipe_owns_x(input logic [15:0] x);
      if (PipeCount <= 2)      f_pipe_owns_x = 1'b1;
      else if (PipeCount == 4) f_pipe_owns_x = (x[TS] == PipeId[0]);
      else                     f_pipe_owns_x = (x[TS+1:TS] == PipeId[1:0]);
    endfunction
    // Wave-7/9 early bbox cull: does this primitive's bbox [x0,x1]x[y0,y1]
    // intersect any 16-row strip (and, for PipeCount==4, any 16-px X tile)
    // owned by this pipe?  A primitive spanning multiple strips/tiles must
    // be assembled by every pipe that owns at least one of them (the
    // per-row/per-tile S_SCAN skip then partitions the pixels); a single-
    // strip/single-tile bbox is owned by exactly one pipe, letting the
    // others cull before the 14-cycle 1/area divide and the varying
    // reads.  Dead logic when PipeCount<=1 (always returns 1).
    // Seam-1b PipeCount==8 X-bbox ownership: does column range [x0,x1]
    // intersect a TILE_PX-px tile whose within-period tile index
    // x[TS+1:TS] equals xid (the pipe's 2-bit X partition,
    // PipeId[1:0] or pid[1:0])?  Tile index t = x[15:TS]; a tile is owned
    // iff t[1:0]==xid.  The first owned tile at/after x0's tile is
    // t0 + ((xid - t0[1:0]) mod 4) — exact, zero-division; owned iff that
    // index <= x1's tile.  t0/t1 are zero-extended to 16 bits so the same
    // body covers TS=3 (13-bit index) and TS=4 (12-bit index).
    function automatic logic f_xbbox8(input logic [15:0] x0,
                                      input logic [15:0] x1,
                                      input logic [1:0]   xid);
      logic [15:0] t0, t1;
      logic [1:0]  xd;
      t0 = x0[15:TS];
      t1 = x1[15:TS];
      xd = xid - t0[1:0];              // mod-4 tiles to next owned tile
      f_xbbox8 = (t0 + {14'b0, xd}) <= t1;
    endfunction
    function automatic logic f_pipe_owns_bbox(input logic [15:0] x0,
                                              input logic [15:0] x1,
                                              input logic [15:0] y0,
                                              input logic [15:0] y1);
      if (PipeCount <= 1)      f_pipe_owns_bbox = 1'b1;
      else if (PipeCount == 2) f_pipe_owns_bbox = (y1[15:TS] > y0[15:TS]) ||
                                          (y0[TS] == PipeId[0]);
      else if (PipeCount == 4) f_pipe_owns_bbox =
          (((y1[15:TS] > y0[15:TS]) || (y0[TS] == PipeId[1])) &&
           ((x1[15:TS] > x0[15:TS]) || (x0[TS] == PipeId[0])));
      else                     f_pipe_owns_bbox =
          (((y1[15:TS] > y0[15:TS]) || (y0[TS] == PipeId[2])) &&
           f_xbbox8(x0, x1, PipeId[1:0]));
    endfunction
    // Wave-6: next TILE_PX-row strip boundary above the scan row sy_q
    // (32-bit, overflow-safe); S_SCAN uses it to skip a non-owned strip
    // wholesale.
    wire [31:0] sy_strip_nxt_w = ({16'h0, sy_q} & ~32'(TILE_PX - 1)) +
                                 32'(TILE_PX);
    // Wave-9: next TILE_PX-px X-tile boundary above the scan column sx_q
    // — S_SCAN uses it (PipeCount>2) to skip a non-owned X tile wholesale.
    wire [31:0] sx_xtile_nxt_w = ({16'h0, sx_q} & ~32'(TILE_PX - 1)) +
                                 32'(TILE_PX);
    // Seam-1b PipeCount==8: jump straight to the next OWNED TILE_PX tile
    // in one cycle (skips up to 3 non-owned tiles).  Owned X tiles sit at
    // x[TS+1:TS]==PipeId[1:0] inside each 4*TILE_PX-px period (4 tiles of
    // TILE_PX).  From a non-owned sx_q the forward tile distance
    // (PipeId[1:0]-sx_q[TS+1:TS]) mod 4 is 1..3 — never 0, since this arm
    // only runs when f_pipe_owns_x(sx_q) is false — and
    // sx_q[TS+1:TS]+that distance is the owned tile's index within the
    // period, wrapping to +4 (the next period) when it passes 3.  Computed
    // on the period-aligned base so the sum carries into the next period
    // automatically; the result is a TILE_PX boundary, so S_SCAN resumes
    // at pixel 0 of the owned tile and a target past bx1_q is caught by
    // the >bx1_q row-exit.
    wire [31:0] sx_pb8_w  = {16'h0, sx_q} & ~32'(4 * TILE_PX - 1);
    // The mod-4 forward tile distance MUST be evaluated at 2 bits.  Wrapping
    // the raw subtract in the 3'() cast below sizes it to 3 bits, so a borrow
    // (PipeId[1:0] < sx_q[TS+1:TS]) yields 7 not 3, overflowing sx_st_sum to
    // 0 — sx_own8_w->0, sx_skip_w->0, sx_q<=0 and sy_q never advances
    // (infinite re-scan).  Compute xd at [1:0] first (same pattern as
    // f_xbbox8), then widen; st_sum stays in {0..7} so the 3-bit field
    // never overflows.
    wire [1:0]  sx_xd8    = PipeId[1:0] - sx_q[TS+1:TS];
    wire [2:0]  sx_st_sum = 3'(sx_q[TS+1:TS]) + 3'(sx_xd8);
    wire [31:0] sx_own8_w = sx_pb8_w + (32'(sx_st_sum) <<< TS);
    // <=4 pipes keep the single-TILE_PX-tile step (x[TS] alternates per
    // tile); ==8 uses the multi-tile owned-tile jump.  Constant-folds per
    // config.
    wire [31:0] sx_skip_w = (PipeCount == 8) ? sx_own8_w : sx_xtile_nxt_w;
    // ---- Wave-10B shared post-setup triangle broadcast --------------------
    // Broadcastable triangle topology: filled triangle list/strip/fan and
    // both adjacency forms (VkPrimitiveTopology 3,4,5,8,9).  Excludes points,
    // lines, PATCH_LIST(10) and any draw with a tess/GS stage (the front-end
    // produces those primitives, so peers cannot reconstruct them from a
    // post-setup descriptor).  poly_mode must be FILL: LINE/POINT polygon
    // mode diverts every unclipped triangle onto the S_LN_* edge/point
    // walker at S_T2ZF — it never reaches S_PR_RCD, so there is no
    // descriptor to broadcast and peers would starve in S_PR_WAIT.  Dead
    // when PipeCount<=1.
    wire tri_bcast_topo_w =
        ((dr_q.topology == 8'd3) || (dr_q.topology == 8'd4) ||
         (dr_q.topology == 8'd5) || (dr_q.topology == 8'd8) ||
         (dr_q.topology == 8'd9)) &&
        (dr_q.poly_mode == 2'd0) &&
        !(dr_q.tcs_en || dr_q.tes_en || dr_q.gs_en);
    // ---- Wave-35 broadcast role --------------------------------------
    // fe_prod_w = this instance is the geometry/descriptor producer: a
    // legacy PipeId==0 pipe, or a GeomFeOnly instance (which is always
    // PipeId==0 and never PixBeMode).  fe_peer_w = this instance is a
    // broadcast consumer: a legacy PipeId>0 peer, or ANY PixBeMode pixel
    // pipe — including index 0, which is why the consumer test can no
    // longer be "PipeId>0".  Exactly one of the two is high whenever
    // PipeCount>1; both fold to 0 on the single-pipe path.
    wire fe_prod_w = (PipeCount > 1) && (PipeId == 0) && !PixBeMode;
    wire fe_peer_w = (PipeCount > 1) && (PixBeMode || (PipeId > 0));
    // The producer drives this held level on every broadcastable triangle
    // draw; consumers latch it on fe_bat_valid_i.  GeomFeOnly produces for
    // tri_bcast_topo_w draws even though it rasterizes nothing itself.
    wire bcast0_w = fe_prod_w && (GeomFeOnly || PrimBcastEn) && tri_bcast_topo_w;
    // This pipe consumes the producer's broadcast this batch (fe_tb_q =
    // "this batch is a broadcastable triangle draw").
    wire bcastp_w = fe_peer_w && (PixBeMode || PrimBcastEn) && fe_tb_q;
    // Does peer pipe `pid` own any tile of bbox [x0,x1]x[y0,y1] under the
    // Wave-9 {y[4],x[4]} partition?  Mirrors f_pipe_owns_bbox but indexed by
    // an explicit pipe number so Pipe0 can compute the broadcast mask.
    function automatic logic f_peer_owns_bbox(input int unsigned pid,
                                              input logic [15:0] x0,
                                              input logic [15:0] x1,
                                              input logic [15:0] y0,
                                              input logic [15:0] y1);
      if (PipeCount <= 2)      f_peer_owns_bbox = (y1[15:TS] > y0[15:TS]) ||
                                          (y0[TS] == pid[0]);
      else if (PipeCount == 4) f_peer_owns_bbox =
          (((y1[15:TS] > y0[15:TS]) || (y0[TS] == pid[1])) &&
           ((x1[15:TS] > x0[15:TS]) || (x0[TS] == pid[0])));
      else                     f_peer_owns_bbox =
          (((y1[15:TS] > y0[15:TS]) || (y0[TS] == pid[2])) &&
           f_xbbox8(x0, x1, pid[1:0]));
    endfunction
    // peer_mask_w[p] = pixel pipe p owns part of the current bbox — now
    // PIPE-INDEXED [7:0] (bit p targets pipe p, p = 0..PipeCount-1).  A
    // GeomFeOnly producer targets every pixel pipe p = 0..PipeCount-1
    // (pipe 0 is a pure consumer with a FIFO slot); a legacy Pipe0
    // producer targets only its peers p = 1..PipeCount-1, leaving bit 0
    // clear because Pipe0 rasterizes its own share and has no FIFO.
    // Only the producer's S_PR_PUSH consumes it; consumers leave it '0.
    logic [7:0] peer_mask_w;
    // eob targets every consumer pipe regardless of tile ownership: all
    // pixel pipes for a GeomFeOnly producer, peers 1..PipeCount-1 for a
    // legacy Pipe0.  Same consumer index range as peer_mask_w.
    logic [7:0] all_peer_mask_w;
    always_comb begin
      peer_mask_w     = 8'b0;
      all_peer_mask_w = 8'b0;
      for (int p = (GeomFeOnly ? 0 : 1); p < PipeCount; p++) begin
        all_peer_mask_w[p] = 1'b1;
        if (f_peer_owns_bbox(p, bx0_q, bx1_q, by0_q, by1_q))
          peer_mask_w[p] = 1'b1;
      end
    end
    // conservative-raster edge bias, recomputed on pop from the descriptor's
    // edx/edy (identical to the S_PR_BBX pre-register; dr_q.conserv_mode is
    // shared draw state).  Saves carrying 3x64b in the descriptor.
    function automatic logic signed [63:0] f_consb(
        input logic signed [31:0] dx, input logic signed [31:0] dy);
      logic signed [63:0] m;
      m = (((dx[31] ? -64'(dx) : 64'(dx)) +
            (dy[31] ? -64'(dy) : 64'(dy))) <<< 7);
      if      (dr_q.conserv_mode == 2'd1) f_consb =  m;
      else if (dr_q.conserv_mode == 2'd2) f_consb = -m;
      else                                f_consb = 64'sd0;
    endfunction
    // Post-S_PR_RCD register snapshot presented to the peer FIFOs while
    // Pipe0 sits in S_PR_PUSH (prim_desc_w is assigned beside the fe_*_o
    // outputs once every register it reads is declared).  eob mirrors
    // push_eob_q; geometry fields are the live post-setup, post-area-swap
    // register values — don't-care on an eob push.
    // FP6-opt(i): S_F_V0 pair-step decode.  ik_q counts pair-steps
    // 0..8 (8=done); step p issues the two jobs {2p,2p+1}: op = p[2:1],
    // comps {fp_ca,fp_cb} = {p[0]?2:0, +1}.  The comp-pair alternates
    // {0,1}/{2,3} each step so the result capture and the next issue
    // never touch the same conv_q slot in one cycle.  Meaningful only
    // inside S_F_V0 (ik_q is shared with S_F_LE0).
    wire  [1:0]   fp_ca = {ik_q[0], 1'b0};   // lane-A comp: 0 or 2
    wire  [1:0]   fp_cb = fp_ca + 2'd1;      // lane-B comp: 1 or 3
    wire  [1:0]   fp_pa = {~ik_q[0], 1'b0};  // prev-step lane-A comp
    wire  [1:0]   fp_pb = fp_pa + 2'd1;      // prev-step lane-B comp
    wire  [1:0]   fp_op = ik_q[2:1];         // op 0..3
    // G2b quad scan: (sx_q,sy_q) is the even-aligned 2x2 block base,
    // (px_q,py_q) the pixel of the lane under construction; lane_q
    // is the 0..3 lane cursor inside the block and help_q its flag
    logic [1:0]   lane_q;
    logic         help_q;
    // Wave-42 (Cut 1.2A): NR-vs-divider select for S_F_LE0 ik5.  nr_defer_w
    // mirrors the ik7 early-exit/defer predicate verbatim (dr_q/help_q are
    // stable across the ik loop): fragments that would defer the divider
    // wait to S_F_W1 keep i_dsq so their 1/wsum still overlaps downstream
    // work; only fragments that would hard-stall on dq_ov at ik7 take the
    // fixed-latency NR chain.  Declared here because help_q is only in
    // scope from this point.
    // NOTE: a Cut-B variant that dropped the !da_valid/help_q/fs_late terms
    // (forcing NR on every no-early-Z frag) was tried and REVERTED — it is
    // bit-exact but a net LOSS: NR serializes ~6 in-chain FMAs where i_dsq
    // defers its 14-cycle latency to S_F_W1 (fpn +209k, interp +59k, cycles
    // +17.8k on the w48 corpus).  i_dsq+defer is already the faster path
    // for fragments with no early-Z depth work to overlap.
    wire          nr_defer_w = !dr_q.da_valid || help_q || dr_q.fs_late ||
                      (dr_q.da_valid && !help_q && !dr_q.fs_late &&
                       (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT)) &&
                       !dr_q.stencil_en && !dr_q.depth_bias_en &&
                       (dr_q.msaa_samples <= 3'd1));
    wire          rcp_fast_w = need_rs_w && f_rcp_fast_ok(fma2_res) &&
                              !nr_defer_w;
    // For x = 1+d the residual d*d/x is positive (except at unity)
    // and below half an ulp here. Below unity it breaks odd half-way
    // cases upward. Decode two 256-code windows without a wide adder.
    function automatic logic [32:0] f_rcp_window(input logic [31:0] x);
      case (x[31:8])
        24'h3f7fff: return {1'b1, 24'h3f8000, (8'd128 - {1'b0, x[7:1]})};
        24'h3f8000: return (x[7:0] == 0) ? {1'b1, 32'h3f800000} :
                           {1'b1, 23'h1fbfff, (8'd0 - x[7:0]), 1'b0};
        default: return '0;
      endcase
    endfunction
    wire [32:0] wsum_rcp_w = f_rcp_window(fma2_res);
    logic [15:0]  px_q, py_q;
    logic         front_q;                  // accepted prim's front bit
    // A1.3 (2026-10-16): front bit of the fragments currently in the
    // open FS batch — set when the first fragment of a fresh batch is
    // recorded (S_F_LSET f_q==0).  Adjacent same-facing primitives
    // merge into one batch; a facing change with the batch open
    // flushes before the new primitive scans.  imm[3] carries this
    // per-batch bit to the wave.
    logic         bat_front_q;
    logic         vsw_q;                    // geom slots 1/2 swapped this prim
    // ---- G2b clip-space clipper state -----------------------------------
    // Clip planes (bit order): 0 near z>=0, 1 far z<=w, 2 w>=1e-5,
    // 3 |x|<=4096w, 4 |y|<=4096w — outcodes + the violating-plane mask
    localparam logic [31:0] CLIP_EPS = 32'h3727C5AC;  // 1e-5f
    localparam logic [31:0] CLIP_GB  = 32'h45800000;  // 4096.0f
    logic [4:0]   oc_q [3];                 // per-vertex outcodes
    logic [31:0]  gw_q [3];                 // 4096*w per vertex
    logic [4:0]   cpm_q;                    // planes still to clip
    logic [2:0]   cpl_q;                    // current plane
    logic [3:0]   cn_q, co_q;               // in-poly / out-poly counts
    logic [3:0]   ce_q, ceb_q;              // edge cursor + its b vertex
    logic [31:0]  cib_q, cob_q;             // in/out ring byte bases
    logic         cmap_q;                   // in-rec index = f_pi (vso)
    logic         cslot_q;                  // emit cursor: 1 = slot 0
    logic         cemitb_q;                 // emit copy of b after interp
    logic [31:0]  cpos_q [9][4];            // in-poly positions
    logic [31:0]  cdis_q [9];               // in-poly plane distances
    logic [8:0]   cin_q;                    // in-poly inside mask
    logic [31:0]  cva_q [4], cvb_q [4];     // a/b varying staging
    logic [31:0]  ctt_q;                    // edge-crossing t
    logic         clip_q;                   // fan-triangulate clip_out
    logic         lc_out_q;                 // line clip: vertex 0 is outside
    logic [3:0]   cfan_q;                   // fan cursor (tri = 0,ci,ci+1)
    logic [3:0]   cpn_q;                    // final polygon vertex count
    // early-Z / ROP
    logic [31:0]  dz_q;                     // decoded depth texel
    logic [5:0]   r_q;
    logic [2:0]   at_q;                     // attachment cursor (0..7)
    logic [3:0][31:0] src_q;                // fs_out color (f32)
    logic [3:0][31:0] src1_q;               // dual-source blend secondary fs_out (loc 1, f32)
    logic [3:0][31:0] dst_q;                // decoded dst texel (f32)
    logic [3:0][31:0] res_q;                // blend result / src pass
    logic [31:0]  sf_q, df_q;               // blend factors
    logic [31:0]  bm1_q, bm2_q;             // s*sf, d*df products
    logic [31:0]  omd3_q;                   // 1 - dst.a (SATURATE)
    // RP3 dst-decode pipeline: the four channel I2F (cvt) jobs and the
    // four scale-MUL (fma) jobs issue back-to-back one per cycle, the
    // same in-order-capture discipline as S_F_LE0 — job k's result is
    // read from cv_res/fma_res one step after it was issued.  dcv_q[c]
    // holds channel c's decoded-but-unscaled I2F result until its MUL.
    logic [3:0]   dd_q;                     // decode job cursor (0..9)
    logic [3:0][31:0] dcv_q;                // per-channel I2F results
    // flush return state + sticky shader-done latch
    st_e          flr_q;
    logic         shd_q;
    apu_sh_done_t shdp_q;
    // FP6: a second done latch for FS-wave completions.  The overlap
    // lets an FS frag-batch wave stay in flight while the NEXT vertex
    // batch's VS wave runs — both share sh_done_i, so a single shd_q
    // would let a VS done satisfy S_FS_WAIT (or an FS done satisfy
    // S_VS_WAIT).  Dones are routed by work_id pseudo-ctype: FS ->
    // fshd_q (S_FS_WAIT), everything else -> shd_q (S_VS_WAIT).
    logic         fshd_q;
    apu_sh_done_t fsdp_q;

    // blend factor base value: picks src/dst colour, alpha or the
    // blend constant per the factor id (declared after the ROP regs
    // so slang sees the operands before use)
    function automatic logic [31:0] f_fbase(input logic [4:0] f,
                                            input logic [1:0] c);
      unique case (f)
        APU_RAST_BF_ZERO:          f_fbase = 32'h00000000;
        APU_RAST_BF_ONE:           f_fbase = 32'h3F800000;
        APU_RAST_BF_SRC_COLOR,
        APU_RAST_BF_OM_SRC_COLOR:  f_fbase = src_q[c];
        APU_RAST_BF_DST_COLOR,
        APU_RAST_BF_OM_DST_COLOR:  f_fbase = dst_q[c];
        APU_RAST_BF_SRC_ALPHA,
        APU_RAST_BF_OM_SRC_ALPHA:  f_fbase = src_q[3];
        APU_RAST_BF_DST_ALPHA,
        APU_RAST_BF_OM_DST_ALPHA:  f_fbase = dst_q[3];
        APU_RAST_BF_CONST_COLOR,
        APU_RAST_BF_OM_CONST_COLOR: f_fbase = dr_q.blend_const[c];
        APU_RAST_BF_CONST_ALPHA,
        APU_RAST_BF_OM_CONST_ALPHA: f_fbase = dr_q.blend_const[3];
        APU_RAST_BF_SRC1_COLOR,
        APU_RAST_BF_OM_SRC1_COLOR:  f_fbase = src1_q[c];
        APU_RAST_BF_SRC1_ALPHA,
        APU_RAST_BF_OM_SRC1_ALPHA:  f_fbase = src1_q[3];
        default: // SRC_ALPHA_SATURATE: min(As, 1-Ad) on RGB, 1 on alpha
          f_fbase = (c == 2'd3) ? 32'h3F800000
                    : ((src_q[3][31] || !sat_lt_q) ? src_q[3] : omd3_q);
      endcase
    endfunction

    // primitive vertex slot (batch-local): list/strip/fan + adjacency (6..9) + patch (10)
    wire line_w  = (dr_q.topology == 8'd1) || (dr_q.topology == 8'd2) ||
                   (dr_q.topology == 8'd6) || (dr_q.topology == 8'd7);
    wire point_w = (dr_q.topology == 8'd0);
    // Only filled, single-sample triangles guarantee complete 2x2 groups.
    // Do not let early depth/stencil suppress ordered shader side effects.
    wire ordered_bad = dr_q.fs_ordered &&
                       (dr_q.topology < 8'd3 || dr_q.topology > 8'd5 ||
                        dr_q.poly_mode != 0 || dr_q.msaa_samples > 3'd1 ||
                        dr_q.sample_shading_en || dr_q.da_valid ||
                        dr_q.conserv_mode != 0 || FSB % 4 != 0);
    // Non-carrying list topologies may span multiple vertex batches
    wire topo_list_w = (dr_q.topology == 8'd0) || (dr_q.topology == 8'd1) ||
                       (dr_q.topology == 8'd3) || (dr_q.topology == 8'd6) ||
                       (dr_q.topology == 8'd8) || (dr_q.topology == 8'd10);
    // batch size: primitive-aligned multiple (VSB=63 -> line=62, adj4=60, adj6=60)
    wire [5:0] batch_v_w = (dr_q.topology == 8'd1) ? 6'(VSB & ~1)
                         : (dr_q.topology == 8'd6 || dr_q.topology == 8'd8) ? 6'd60
                         : 6'(VSB);
    // Late-Z slope bias is per-primitive: the S_ROP_LC bias uses the
    // last-scanned primitive's vz_q/span_w, so a merged same-facing batch
    // would give every fragment that primitive's slope.  When the slope
    // term is live under fs_late, flush the FS batch at each primitive
    // boundary so every batch is single-primitive and the registers are
    // correct at ROP time.  Constant-only bias is draw-uniform (safe to
    // merge); early-Z recomputes per fragment during the scan (correct).
    wire slope_bias_late = dr_q.depth_bias_en && dr_q.fs_late &&
                           (dr_q.depth_test || dr_q.depth_write) &&
                           (dr_q.depth_bias_slope[30:0] != 31'h0);
    // FP6-overlap late-Z slope: the deferred frag drain runs the
    // S_ROP_LC -> S_DB0..S_DS* bias chain possibly AFTER frag production
    // advanced to the next primitive and overwrote the live vz_q/span_w
    // (the case43 "slope leak").  Rather than force those draws synchronous
    // (the old frag_sync), each batch's per-primitive slope is captured
    // into the wr_bank_q ds_vz_q/ds_span_q slot at frag-complete (f_q==0) —
    // the moment vz_q/span_w still belong to the producing primitive, even
    // though a prim-boundary S_FLUSH already sees the NEXT prim's values.
    // db_late_q selects the pending bank's snapshot for the late-Z drain
    // path; early-Z keeps the live regs.  All draws now overlap (early-Z
    // bias is per-fragment during the scan; const-only bias is
    // draw-uniform; the slope chain is skipped for point/line/poly and
    // slope==0).
    wire [31:0] svz0_w = db_late_q ? ds_vz_q[pend_bank_q][0] : vz_q[0];
    wire [31:0] svz1_w = db_late_q ? ds_vz_q[pend_bank_q][1] : vz_q[1];
    wire [31:0] svz2_w = db_late_q ? ds_vz_q[pend_bank_q][2] : vz_q[2];
    wire [15:0] sspan_w = db_late_q ? ds_span_q[pend_bank_q] : span_w;
    wire [2:0] st_cmp_w = front_q ? dr_q.stencil_cmp : dr_q.stencil_cmp_b;
    wire [2:0] st_fail_w = front_q ? dr_q.stencil_fail : dr_q.stencil_fail_b;
    wire [2:0] st_pass_w = front_q ? dr_q.stencil_pass : dr_q.stencil_pass_b;
    wire [2:0] st_dfail_w = front_q ? dr_q.stencil_dfail : dr_q.stencil_dfail_b;
    wire [7:0] st_ref_w = front_q ? dr_q.stencil_ref : dr_q.stencil_ref_b;
    wire [7:0] st_cmask_w = front_q ? dr_q.stencil_cmp_mask
                                    : dr_q.stencil_cmp_mask_b;
    wire [7:0] st_wmask_w = front_q ? dr_q.stencil_wr_mask
                                    : dr_q.stencil_wr_mask_b;
    wire [1:0] l0_w = (poly_ln_q || poly_pt_q) ? le_q : 2'd0;
    wire [1:0] l1_w = (point_w || poly_pt_q) ? l0_w :
                      poly_ln_q ? ((le_q == 2'd2) ? 2'd0 : le_q + 2'd1) : 2'd1;
    function automatic logic [5:0] f_topo_step(input logic [7:0] topo);
      unique case (topo)
        8'd1, 8'd9: f_topo_step = 6'd2;  // LINE_LIST, TRI_STRIP_ADJ
        8'd3, 8'd10: f_topo_step = 6'd3; // TRI_LIST, PATCH_LIST
        8'd6:        f_topo_step = 6'd4; // LINE_LIST_ADJ
        8'd8:        f_topo_step = 6'd6; // TRI_LIST_ADJ
        default:     f_topo_step = 6'd1; // POINT/LINE_STRIP/TRI_STRIP/FAN/LINE_STRIP_ADJ
      endcase
    endfunction

    function automatic logic [5:0] f_pi(input logic [1:0] t);
      if (clip_q)
        f_pi = (t == 2'd0) ? 6'd0 : {2'b0, cfan_q} + 6'(t) - 6'd1;
      else if (dr_q.topology == 8'd6 || dr_q.topology == 8'd7)
        f_pi = p_q + 6'd1 + 6'(t); // LINE_*_WITH_ADJACENCY core segment (v1, v2)
      else if (line_w)
        f_pi = p_q + 6'(t);
      else if (dr_q.topology == 8'd8)
        f_pi = p_q + {3'b0, t, 1'b0}; // TRIANGLE_LIST_WITH_ADJACENCY (v0, v2, v4)
      else if (dr_q.topology == 8'd9)
        f_pi = p_q + (((p_q[1] ^ base_q[1]) && t != 2'd0)
                      ? (t == 2'd1 ? 6'd4 : 6'd2) : {3'b0, t, 1'b0});
      else if (dr_q.topology == 8'd5)
        f_pi = (t == 2'd0) ? base_q : p_q + 6'(t);
      else if (dr_q.topology == 8'd4 && (p_q[0] ^ base_q[0]))
        f_pi = p_q + 6'(t == 2'd0 ? 0 : t == 2'd1 ? 2 : 1);
      else
        f_pi = p_q + 6'(t);
    endfunction

    // ---- G2b + Vulkan 1.4 depthClipControl/depthClampZeroOne clip helpers -
    // 5-bit outcode for clip-space vertex p with guard product gw=4096*w:
    //   0 near (z<-w when depth_clip_neg_one else z<0) | 1 far z>w
    //   2 w<1e-5 | 3 |x|>gw | 4 |y|>gw
    function automatic logic [4:0] f_oc(input logic [3:0][31:0] p,
                                        input logic [31:0] gw);
      logic [31:0] near_lo;
      near_lo = dr_q.depth_clip_neg_one ? {~p[3][31], p[3][30:0]} : 32'h0;
      f_oc[0] = !dr_q.depth_clamp && f_f32_lt(p[2], near_lo);
      f_oc[1] = !dr_q.depth_clamp && f_f32_lt(p[3], p[2]);
      f_oc[2] = f_f32_lt(p[3], CLIP_EPS);
      f_oc[3] = f_f32_lt(gw, {1'b0, p[0][30:0]});
      f_oc[4] = f_f32_lt(gw, {1'b0, p[1][30:0]});
    endfunction

    // Wide-line f32 width -> clamped integer pixel width [1..64]
    function automatic logic [6:0] f_line_w(input logic [31:0] lw);
      logic [7:0] exp;
      logic [31:0] val;
      if (lw[31] || f_f32_lt(lw, 32'h3FC00000)) return 7'd1; // <= 1.5 -> 1px fast path
      exp = lw[30:23];
      if (exp >= 8'd133) return 7'd64;                        // >= 64.0 -> clamp 64
      val = ({9'h1, lw[22:0]} + (32'h1 << (8'd149 - exp))) >> (8'd150 - exp);
      return (val == 32'd0) ? 7'd1 : (val > 32'd64) ? 7'd64 : val[6:0];
    endfunction

    // lgpt largePoints: left/top pixel index of the point square.  The
    // square has side s = pointSize pixels centred on the window coord
    // v/256; the covered run is the s consecutive pixels beginning at
    // floor(v/256 - s/2 + 0.5).  This yields exactly s pixels per axis
    // (s == 1 collapses to the single pixel floor(v/256), matching the
    // legacy 1-px point path) and centres the block on the point.
    function automatic logic signed [15:0] f_pt_lo(
        input logic signed [31:0] v, input logic [6:0] s);
      logic signed [31:0] sv, n;
      sv = s;
      n  = v - (sv * 32'sd128) + 32'sd128;   // v - 128*s + 128
      return n >>> 8;                          // floor(n/256)
    endfunction

    // Standard Vulkan MSAA sub-pixel sample offsets (8-bit fixed [0..255])
    function automatic logic [8:0] f_msaa_x(input logic [2:0] ns, input logic [1:0] s);
      if (ns == 3'd2) return s[0] ? 9'd64 : 9'd192;           // (0.75,0.75),(0.25,0.25)
      if (ns == 3'd4) begin
        unique case (s)
          2'd0: return 9'd96;                                  // 0.375
          2'd1: return 9'd224;                                 // 0.875
          2'd2: return 9'd32;                                  // 0.125
          default: return 9'd160;                              // 0.625
        endcase
      end
      return 9'd128;                                           // 1x: 0.5
    endfunction
    function automatic logic [8:0] f_msaa_y(input logic [2:0] ns, input logic [1:0] s);
      if (ns == 3'd2) return s[0] ? 9'd64 : 9'd192;
      if (ns == 3'd4) begin
        unique case (s)
          2'd0: return 9'd32;                                  // 0.125
          2'd1: return 9'd96;                                  // 0.375
          2'd2: return 9'd160;                                 // 0.625
          default: return 9'd224;                              // 0.875
        endcase
      end
      return 9'd128;
    endfunction

    // H-PT1 + A134: 2-stage pre-registered clip record base addresses
    // + 0-cycle constant-LUT cob_rec_w (eliminates 51 FO4 & stale co_q!)
    logic [5:0]  oc_pi_lut_q [4];
    logic [13:0] crec_m_ce_q, crec_m_ceb_q;
    logic [63:0] crec_ce_q, crec_ce16_q, crec_ceb_q;
    logic [1:0]  crec_rp_st_q;
    wire  [5:0]  pi_ce_w     = cmap_q ? oc_pi_lut_q[ce_q[1:0]]  : {2'b0, ce_q};
    wire  [5:0]  pi_ceb_w    = cmap_q ? oc_pi_lut_q[ceb_q[1:0]] : {2'b0, ceb_q};
    wire  [11:0] cob_off12_w = ({1'b0, co_q, 7'h0} + {3'h0, co_q, 5'h0});
    wire  [63:0] cob_rec_w   = {31'h0, ({1'b0, cob_q} + {21'h0, cob_off12_w})};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int i = 0; i < 4; i++) oc_pi_lut_q[i] <= '0;
        crec_m_ce_q  <= '0; crec_m_ceb_q <= '0;
        crec_ce_q    <= '0; crec_ce16_q  <= '0; crec_ceb_q <= '0;
        crec_rp_st_q <= '0;
      end else begin
        for (int i = 0; i < 4; i++) oc_pi_lut_q[i] <= f_pi(2'(i));
        crec_m_ce_q  <= {1'b0, pi_ce_w,  7'h0} + {3'h0, pi_ce_w,  5'h0};
        crec_m_ceb_q <= {1'b0, pi_ceb_w, 7'h0} + {3'h0, pi_ceb_w, 5'h0};
        crec_ce_q    <= {31'h0, ({1'b0, cib_q} + {19'h0, crec_m_ce_q})};
        crec_ce16_q  <= {31'h0, ({1'b0, cib_q} + {19'h0, crec_m_ce_q[13:5], 1'b1, 4'h0})};
        crec_ceb_q   <= {31'h0, ({1'b0, cib_q} + {19'h0, crec_m_ceb_q})};
        if (st_q != S_CP_RP0) crec_rp_st_q <= '0;
        else if (crec_rp_st_q != 2'd2) crec_rp_st_q <= crec_rp_st_q + 2'd1;
      end
    end

    // H-PT1 + A134: pre-register batch-constant vertex/index bases (settles during S_DR_BATCH!)
    logic [31:0] ga_vbase_q;
    logic [63:0] ga_ib_baddr_q;
    wire  [31:0] ga_ib_idx0_w = dr_q.first_index + bat_q;
    wire  [63:0] ga_ib_off0_w = (dr_q.ib_type == 2'd3) ? {32'h0, ga_ib_idx0_w}
                              : (dr_q.ib_type == 2'd1) ? {31'h0, ga_ib_idx0_w, 1'b0}
                                                       : {30'h0, ga_ib_idx0_w, 2'b00};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ga_vbase_q    <= '0;
        ga_ib_baddr_q <= '0;
      end else begin
        ga_vbase_q    <= dr_q.first_vertex + bat_q;
        ga_ib_baddr_q <= dr_q.ib_base + ga_ib_off0_w;
      end
    end

    // next violated plane after cpl_q (7 = none — mask bits above)
    function automatic logic [2:0] f_npl(input logic [4:0] m,
                                         input logic [2:0] c);
      f_npl = 3'd7;
      for (int p = 4; p >= 0; p--)
        if (p > int'(c) && m[p]) f_npl = 3'(p);
    endfunction
    // Lowest set plane.  7 means the mask is empty.
    function automatic logic [2:0] f_lpl(input logic [4:0] m);
      f_lpl = 3'd7;
      for (int p = 4; p >= 0; p--)
        if (m[p]) f_lpl = 3'(p);
    endfunction

    // prim done: advance the topo cursor, or the clip fan cursor while
    // fan tris of the clipped polygon remain (fan ends the whole prim)
    task automatic t_pd;
      if (clip_q) begin
        if (cfan_q >= cpn_q - 4'd2) begin
          clip_q <= 1'b0;
          p_q    <= p_q + f_topo_step(dr_q.topology);
        end else
          cfan_q <= cfan_q + 4'd1;
      end else begin
        p_q <= p_q + f_topo_step(dr_q.topology);
      end
    endtask

    // issue the float job latched in fp_*_q: raise the issue strobe
    // and enter the wait state in the same cycle (S_FPS is bypassed)
    task automatic t_fpgo;
      fp_iss_q <= 1'b1;
      st_q     <= S_FPW;
    endtask

    // RP4: enqueue one memory write behind the queue head.  Call only
    // while wq_ok holds (entry 1 free, or the head pops this cycle).
    // Slot pick: a pop with entry 1 valid promotes it to head, so the
    // new write takes entry 1; a pop with only the head valid empties
    // the queue and the write takes entry 0; no pop with a busy head
    // takes entry 1; an empty queue takes entry 0.  These assignments
    // follow the pop/ack block in the FSM always_ff, so on a pop+push
    // cycle the push wins the tail slot while the pop's head shift
    // still lands.
    task automatic t_wq(input logic [63:0] a, input logic [63:0] d,
                         input logic [7:0] s, input logic fsi = 1'b0);
// pragma translate_off
      assert (wq_ok) else $fatal(1, "write queue overflow in %s", st_q.name());
// pragma translate_on
      if (wq_pop && wq_v_q[1]) begin
        wq_addr_q[1] <= a; wq_data_q[1] <= d; wq_strb_q[1] <= s;
        wq_fsi_q[1] <= fsi;
        wq_v_q <= 2'b11;
      end else if (!wq_pop && wq_v_q[0]) begin
        wq_addr_q[1] <= a; wq_data_q[1] <= d; wq_strb_q[1] <= s;
        wq_fsi_q[1] <= fsi;
        wq_v_q <= 2'b11;
      end else begin
        wq_addr_q[0] <= a; wq_data_q[0] <= d; wq_strb_q[0] <= s;
        wq_fsi_q[0] <= fsi;
        wq_v_q <= 2'b01;
      end
    endtask

    // Only private shader-input records may pass a pending colour write.
    task automatic t_fsi_wq(input logic [63:0] a, input logic [63:0] d,
                            input logic [7:0] s);
      t_wq(a, d, s, 1'b1);
    endtask

    // CS-1: issue the quad-FMA op0 (pv0 * V0[loc][c], c=0..3) for varying
    // location loc on all four lanes — the pre-issued first step of an
    // S_F_V0 run so the chain resumes at ik_q==1 with no issue bubble.
    // Operands are identical to the S_F_V0 ik_q==0 op0 arm.
    task automatic t_fv0op0(input logic [2:0] loc);
      fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
      fp_o_q <= 2'd2; fp_a_q <= pv_q[0];
      fp_b_q <= var_q[0][loc][0]; fp_c_q <= '0;
      fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
      fp2_o_q <= 2'd2; fp2_a_q <= pv_q[0];
      fp2_b_q <= var_q[0][loc][1]; fp2_c_q <= '0;
      fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
      fp3_o_q <= 2'd2; fp3_a_q <= pv_q[0];
      fp3_b_q <= var_q[0][loc][2]; fp3_c_q <= '0;
      fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
      fp4_o_q <= 2'd2; fp4_a_q <= pv_q[0];
      fp4_b_q <= var_q[0][loc][3]; fp4_c_q <= '0;
    endtask

    // Issue op1 after op0 overlapped either FragCoord or varying writeback.
    // acc = the just-computed op0 fma*_res forwarded through fp*_c_q,
    // bit-identical to the S_F_V0 ik_q==1 op1 arm.  held=1 (split_hold_q)
    // keeps the parked fp3_c_q/fp4_c_q addends across an S_F_W0 XY retry
    // instead of refetching fma3_res/fma4_res.
    task automatic t_fv1op(input logic [2:0] loc, input logic held);
      fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
      fp_o_q <= 2'd0; fp_a_q <= pv_q[1];
      fp_b_q <= var_q[1][loc][0]; fp_c_q <= fma_res;
      fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
      fp2_o_q <= 2'd0; fp2_a_q <= pv_q[1];
      fp2_b_q <= var_q[1][loc][1]; fp2_c_q <= fma2_res;
      fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
      fp3_o_q <= 2'd0; fp3_a_q <= pv_q[1];
      fp3_b_q <= var_q[1][loc][2];
      if (!held) fp3_c_q <= fma3_res;
      fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
      fp4_o_q <= 2'd0; fp4_a_q <= pv_q[1];
      fp4_b_q <= var_q[1][loc][3];
      if (!held) fp4_c_q <= fma4_res;
    endtask

    // Issue op2 after op1 overlapped either FragCoord or varying
    // writeback.  acc = the just-computed op1 fma*_res forwarded through
    // fp*_c_q, bit-identical to the S_F_V0 ik_q==2 op2 arm.
    task automatic t_fv2op(input logic [2:0] loc);
      fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
      fp_o_q <= 2'd0; fp_a_q <= pv_q[2];
      fp_b_q <= var_q[2][loc][0]; fp_c_q <= fma_res;
      fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
      fp2_o_q <= 2'd0; fp2_a_q <= pv_q[2];
      fp2_b_q <= var_q[2][loc][1]; fp2_c_q <= fma2_res;
      fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
      fp3_o_q <= 2'd0; fp3_a_q <= pv_q[2];
      fp3_b_q <= var_q[2][loc][2]; fp3_c_q <= fma3_res;
      fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
      fp4_o_q <= 2'd0; fp4_a_q <= pv_q[2];
      fp4_b_q <= var_q[2][loc][3]; fp4_c_q <= fma4_res;
    endtask

    // ---- combinational views -------------------------------------------
    // clear target: the depth attachment wins a depth-clear record,
    // else color attachment 0 (one CLEAR work per attachment)
    wire        clr_is_d = dr_q.da_valid;
    wire [31:0] clr_base = clr_is_d ? dr_q.da.base : dr_q.ca[0].base;
    wire [15:0] clr_w    = clr_is_d ? dr_q.da.w    : dr_q.ca[0].w;
    wire [15:0] clr_h    = clr_is_d ? dr_q.da.h    : dr_q.ca[0].h;
    wire [3:0]  clr_bpp  = clr_is_d
                           ? (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                              ? 4'd2 : 4'd4)
                           : f_cbpp(dr_q.ca[0].fmt);
    wire [31:0] clr_pitch = f_pitch2(clr_w, clr_bpp);
    wire [31:0] clr_rowb = (clr_bpp == 4'd1) ? {16'h0, clr_w} :
                           (clr_bpp == 4'd2) ? {15'h0, clr_w, 1'b0} :
                           (clr_bpp == 4'd4) ? {14'h0, clr_w, 2'b0} :
                           (clr_bpp == 4'd8) ? {13'h0, clr_w, 3'b0} :
                                               {12'h0, clr_w, 4'b0};
    // MSAA: the clear target's log2(sampleCount) and per-sample plane
    // stride (layer_bytes>>samples, same formula as the depth/colour
    // ROP paths).  clr_s_q sweeps the sample planes; samples=0 gives
    // clr_ns=1 and clr_plane=layer_bytes so the sweep is unchanged.
    wire [1:0]  clr_smp_l2 = clr_is_d ? dr_q.da.samples   : dr_q.ca[0].samples;
    wire [2:0]  clr_ns      = 3'd1 << clr_smp_l2;
    wire [31:0] clr_plane   = (clr_is_d ? dr_q.da.layer_bytes
                                       : dr_q.ca[0].layer_bytes) >> clr_smp_l2;
    wire        clr_more    = ({1'b0, clr_s_q} != clr_ns - 3'd1);
    // ---- FP3 NR1 write-burst clear --------------------------------------
    // The burst base address is the same byte address S_CLR_X hands to
    // t_wq for the single beat at (cy_q,cx_q,clr_s_q).  rem_full counts
    // complete 8-byte beats left on this row (the sub-8 tail stays on the
    // single-beat path); to_4k counts beats to the next 4 KiB AXI
    // boundary so a burst never straddles one.  clr_burst_go folds to 0
    // whenever ClearBurstBeats==1, leaving the legacy path untouched.
    logic [31:0] clr_yoff_w;
    always_comb begin
      logic [31:0] s0, s1, s2, s3;
      s0 = (cy_q[0] ? clr_pitch        : 32'h0) + (cy_q[1] ? (clr_pitch << 1)  : 32'h0) +
           (cy_q[2] ? (clr_pitch << 2) : 32'h0) + (cy_q[3] ? (clr_pitch << 3)  : 32'h0);
      s1 = (cy_q[4] ? (clr_pitch << 4) : 32'h0) + (cy_q[5] ? (clr_pitch << 5)  : 32'h0) +
           (cy_q[6] ? (clr_pitch << 6) : 32'h0) + (cy_q[7] ? (clr_pitch << 7)  : 32'h0);
      s2 = (cy_q[8] ? (clr_pitch << 8) : 32'h0) + (cy_q[9] ? (clr_pitch << 9)  : 32'h0) +
           (cy_q[10]? (clr_pitch << 10): 32'h0) + (cy_q[11]? (clr_pitch << 11) : 32'h0);
      s3 = (cy_q[12]? (clr_pitch << 12): 32'h0);
      clr_yoff_w = (s0 + s1) + (s2 + s3);
    end
    wire [63:0] clr_addr_w = {32'h0, clr_base} +
        f_mul2b(clr_plane, clr_s_q) + {32'h0, clr_yoff_w} +
        {29'h0, cx_q, 3'h0};
    wire [31:0] clr_rem_full = (clr_rowb - {16'h0, cx_q, 3'h0}) >> 3;
    wire [9:0]  clr_to_4k    = 10'd512 - {1'b0, clr_addr_w[11:3]};
    wire [31:0] clr_blen_a   = (clr_rem_full < clr_to_4k)
                               ? clr_rem_full : clr_to_4k;
    wire [31:0] clr_blen_w   = (clr_blen_a < 32'(ClearBurstBeats))
                               ? clr_blen_a : 32'(ClearBurstBeats);
    // Wave-9/Wave-N: PipeCount>2 partitions each clear row into TILE_PX-px
    // X tiles owned by x[TS+1:TS]==PipeId[1:0] (8p) / x[TS]==PipeId[0]
    // (4p).  clr_bpp is in {1,2,4,8}, so a TILE_PX-px tile spans
    // (TILE_PX/8)*clr_bpp 8-byte beats ({1,2,4,8} fine / {2,4,8,16}
    // coarse) — always a power of two, so beats never straddle a tile
    // boundary and the beat index cx_q maps to pixel x =
    // cx_q*(8/clr_bpp) (clr_ppb_w).
    wire [4:0]  clr_tb_w    = (TILE_PX == 16) ? {clr_bpp, 1'b0} : {1'b0, clr_bpp}; // beats / tile
    wire [15:0] clr_tbmsk_w = 16'(clr_tb_w - 5'd1);      // low-bit tile mask
    wire [31:0] clr_cpx_w   = (clr_bpp == 4'd1) ? {13'h0, cx_q, 3'b0} :
                              (clr_bpp == 4'd2) ? {14'h0, cx_q, 2'b0} :
                              (clr_bpp == 4'd4) ? {15'h0, cx_q, 1'b0} :
                                                  {16'h0, cx_q}; // pixel x of beat
    // next 16-px tile boundary above cx_q, in beats, and its row byte
    // offset (beat*8); clr_bit_w is cx_q's position inside the tile.
    wire [31:0] clr_xtile_b  = ({16'h0, cx_q} & {16'h0, ~clr_tbmsk_w}) +
                               32'(clr_tb_w);
    wire [31:0] clr_xtile_by = {clr_xtile_b[28:0], 3'b0};
    wire [15:0] clr_bit_w    = cx_q & clr_tbmsk_w;
    // tile-clamped burst length: for PipeCount>2 a burst may not write
    // past the current tile's last beat (the next tile belongs to a
    // different pipe).  PipeCount<=2 -> clr_blen_w (legacy, unchanged).
    wire [31:0] clr_blen_x_w = (PipeCount > 2 &&
            (32'(clr_tb_w) - 32'(clr_bit_w)) < clr_blen_w)
                               ? (32'(clr_tb_w) - 32'(clr_bit_w))
                               : clr_blen_w;
    wire        clr_burst_go = (clr_blen_x_w >= 32'd2);
    // Wave-6: next TILE_PX-row strip boundary above cy_q's strip (32-bit
    // so a boundary past 65535 cannot wrap cy_q); used to skip a
    // non-owned strip in one cycle.  Compile-time dead when PipeCount==1.
    wire [31:0] clr_strip_nxt_w = ({16'h0, cy_q} & ~32'(TILE_PX - 1)) +
                                  32'(TILE_PX);
    // 32-bit clear pattern: an encoded color for 4 B formats, the
    // replicated sub-word channel bytes for R8/RG8, the raw word for
    // raw32, {u16,u16} for D16, {depth,stencil} for D24S8.  Every
    // format but RGBA16F writes {clr_p32, clr_p32} as the 8 B beat;
    // RGBA16F's pixel is the whole beat (four fp16 channels).
    // 2-stage clear-word encoder (Stage 0 latches u8/u12/u16/u24; Stage 1 runs
    // f_srgb_enc12 & packs clr_p32_pre_q in parallel with clr_f16_pre_q -> 0 extra cycles!)
    logic [2:0][11:0] clr_u12_q;
    logic [3:0][7:0]  clr_u8_q;
    logic [15:0]      clr_u16_q;
    logic [23:0]      clr_u24_q;
    logic [16:0]      clr_row_beats_q;
    logic [15:0]      clr_h_m1_q;
    wire  [3:0][7:0]  clr_enc_b_w;
    for (genvar gcb = 0; gcb < 4; gcb++) begin : g_clr_enc_b
      if (gcb < 3) begin : g_rgb
        assign clr_enc_b_w[gcb] = (dr_q.ca[0].fmt == 8'(APU_IMG_FMT_R8G8B8A8_UINT))
                                ? dr_q.clear_color[gcb][7:0]
                                : (f_is_srgb(dr_q.ca[0].fmt) ? f_srgb_enc12(clr_u12_q[gcb])
                                                             : clr_u8_q[gcb]);
      end else begin : g_a
        assign clr_enc_b_w[gcb] = (dr_q.ca[0].fmt == 8'(APU_IMG_FMT_R8G8B8A8_UINT))
                                ? dr_q.clear_color[3][7:0]
                                : clr_u8_q[3];
      end
    end
    wire [31:0] clr_p32_s1_w = clr_is_d
        ? (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
           ? {2{clr_u16_q}}
           : dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT)
           ? {dr_q.clear_color[1][7:0], clr_u24_q}
           : dr_q.clear_color[0])
        : (f_is_raw32(dr_q.ca[0].fmt)
           ? dr_q.clear_color[0]
           : f_cbpp(dr_q.ca[0].fmt) == 4'd1
           ? {4{clr_enc_b_w[0]}}
           : f_cbpp(dr_q.ca[0].fmt) == 4'd2
           ? {2{clr_enc_b_w[1], clr_enc_b_w[0]}}
           : f_is_bgr(dr_q.ca[0].fmt)
           ? {clr_enc_b_w[3], clr_enc_b_w[0], clr_enc_b_w[1], clr_enc_b_w[2]}
           : {clr_enc_b_w[3], clr_enc_b_w[2], clr_enc_b_w[1], clr_enc_b_w[0]});
    // 2-stage FP32->FP16 converter for CLEAR color (H-PT4: pure genvar wires outside always_ff!)
    wire [3:0]       clr_f16_den_w;
    wire [3:0]       clr_f16_sgn_w;
    wire [3:0][15:0] clr_f16_fast_w;
    wire [3:0][23:0] clr_f16_msh_w;
    wire [3:0]       clr_f16_rnd_w;
    for (genvar gcf = 0; gcf < 4; gcf++) begin : g_clr_f16_prep
      wire [31:0] fc_w  = dr_q.clear_color[gcf];
      wire [7:0]  ec_w  = fc_w[30:23];
      wire [23:0] mc_w  = {1'b1, fc_w[22:0]};
      wire [10:0] mrc_w = {1'b0, fc_w[22:13]} +
                          ((fc_w[12] && ((|fc_w[11:0]) || fc_w[13])) ? 11'd1 : 11'd0);
      wire [4:0]  shc_w = 5'(8'd126 - ec_w);
      wire [23:0] hc_w  = 24'h1 << (shc_w - 5'd1);
      wire [23:0] msh_w = mc_w >> shc_w;
      assign clr_f16_sgn_w[gcf]  = fc_w[31];
      assign clr_f16_den_w[gcf]  = (ec_w >= 8'd102) && (ec_w < 8'd113);
      assign clr_f16_fast_w[gcf] = (ec_w == 8'hff)  ? {fc_w[31], 5'h1f, (|fc_w[22:0]) ? 10'h1 : 10'h0}
                                 : (ec_w >= 8'd143) ? {fc_w[31], 5'h1f, 10'h0}
                                 : (ec_w <  8'd102) ? {fc_w[31], 15'h0}
                                                    : {fc_w[31], 15'({5'(ec_w - 8'd112), 10'h0} + {4'h0, mrc_w})};
      assign clr_f16_msh_w[gcf]  = msh_w;
      assign clr_f16_rnd_w[gcf]  = ((mc_w & hc_w) != 24'h0) &&
                                   (((mc_w & (hc_w - 24'h1)) != 24'h0) || msh_w[0]);
    end
    logic [3:0][23:0] clr_f16_msh_q;
    logic [3:0]       clr_f16_rnd_q;
    logic [3:0][15:0] clr_f16_fast_q;
    logic [3:0]       clr_f16_den_q;
    logic [3:0]       clr_f16_sgn_q;
    logic [1:0]       clr_st_q;
    // H-PT1 split 4-stage CLEAR precompute (each stage < 16 FO4!)
    wire clr_act_w = (st_q == S_OP) && (dr_q.op == APU_RAST_OP_CLEAR) && !GeomFeOnly;
    logic       clr_s0_q, clr_s1_q, clr_s2_q, clr_use_f16_q;
    logic [3:0][31:0] clr_p32_q;
    logic [2:0][35:0] clr_p36_q;
    logic [39:0]      clr_p40_q;
    logic [47:0]      clr_p48_q;
    logic [3:0][14:0] clr_f16_mant_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        clr_st_q  <= '0;
        clr_rdy_q <= 1'b0;
        clr_s0_q  <= 1'b0; clr_s1_q <= 1'b0; clr_s2_q <= 1'b0;
      end else if (!clr_act_w) begin
        clr_st_q  <= '0;
        clr_rdy_q <= 1'b0;
        clr_s0_q  <= 1'b0; clr_s1_q <= 1'b0; clr_s2_q <= 1'b0;
      end else begin
        clr_s0_q <= (clr_st_q == 2'd0);
        clr_s1_q <= (clr_st_q == 2'd1);
        clr_s2_q <= (clr_st_q == 2'd2);
        unique case (clr_st_q)
          2'd0: clr_st_q <= 2'd1;
          2'd1: clr_st_q <= 2'd2;
          2'd2: begin clr_st_q <= 2'd3; clr_rdy_q <= 1'b1; end
          default: clr_rdy_q <= 1'b0;
        endcase
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        clr_p32_q <= '0; clr_p36_q <= '0; clr_p40_q <= '0; clr_p48_q <= '0;
        clr_row_beats_q <= '0; clr_h_m1_q <= '0;
        clr_f16_sgn_q <= '0; clr_f16_den_q <= '0;
        clr_f16_fast_q <= '0; clr_f16_msh_q <= '0; clr_f16_rnd_q <= '0;
      end else begin
        for (int c = 0; c < 4; c++)
          clr_p32_q[c] <= {1'b1, dr_q.clear_color[c][22:0], 8'h00} -
                          {8'h00, 1'b1, dr_q.clear_color[c][22:0]};
        for (int c = 0; c < 3; c++)
          clr_p36_q[c] <= {1'b1, dr_q.clear_color[c][22:0], 12'h000} -
                          {12'h000, 1'b1, dr_q.clear_color[c][22:0]};
        clr_p40_q <= {1'b1, dr_q.clear_color[0][22:0], 16'h0000} -
                     {16'h0000, 1'b1, dr_q.clear_color[0][22:0]};
        clr_p48_q <= {1'b1, dr_q.clear_color[0][22:0], 24'h000000} -
                     {24'h000000, 1'b1, dr_q.clear_color[0][22:0]};
        if (clr_act_w && (clr_st_q == 2'd0)) begin
          clr_row_beats_q <= 17'((clr_rowb + 32'd7) >> 3);
          clr_h_m1_q      <= clr_h - 16'd1;
          clr_f16_sgn_q   <= clr_f16_sgn_w;
          clr_f16_den_q   <= clr_f16_den_w;
          clr_f16_fast_q  <= clr_f16_fast_w;
          clr_f16_msh_q   <= clr_f16_msh_w;
          clr_f16_rnd_q   <= clr_f16_rnd_w;
        end
      end
    end
    wire [8:0]  clr_q8_w  [4];
    wire [12:0] clr_q12_w [3];
    for (genvar gcq = 0; gcq < 4; gcq++) begin : g_clr_q
      assign clr_q8_w[gcq] = clr_p32_q[gcq][31:23] >> (4'(8'd126 - dr_q.clear_color[gcq][30:23]));
      if (gcq < 3) begin : g_q12
        assign clr_q12_w[gcq] = clr_p36_q[gcq][35:23] >> (4'(8'd126 - dr_q.clear_color[gcq][30:23]));
      end
    end
    wire [16:0] clr_q16_w = clr_p40_q[39:23] >> (5'(8'd126 - dr_q.clear_color[0][30:23]));
    wire [24:0] clr_q24_w = clr_p48_q[47:23] >> (5'(8'd126 - dr_q.clear_color[0][30:23]));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        clr_u12_q <= '0; clr_u8_q <= '0; clr_u16_q <= '0; clr_u24_q <= '0;
        clr_f16_mant_q <= '0;
      end else if (clr_s0_q) begin
        for (int c = 0; c < 4; c++) begin
          clr_u8_q[c]       <= (dr_q.clear_color[c][31] || dr_q.clear_color[c][30:23] <= 8'd117) ? 8'h00 :
                               (dr_q.clear_color[c][30:23] >= 8'd127) ? 8'hff : 8'((clr_q8_w[c] + 9'd1) >> 1);
          clr_f16_mant_q[c] <= 15'(clr_f16_msh_q[c][10:0] + {10'h0, clr_f16_rnd_q[c]});
        end
        for (int c = 0; c < 3; c++) begin
          clr_u12_q[c] <= (dr_q.clear_color[c][31] || dr_q.clear_color[c][30:23] <= 8'd113) ? 12'h000 :
                          (dr_q.clear_color[c][30:23] >= 8'd127) ? 12'hfff : 12'((clr_q12_w[c] + 13'd1) >> 1);
        end
        clr_u16_q <= (dr_q.clear_color[0][31] || dr_q.clear_color[0][30:23] <= 8'd109) ? 16'h0000 :
                     (dr_q.clear_color[0][30:23] >= 8'd127) ? 16'hffff : 16'((clr_q16_w + 17'd1) >> 1);
        clr_u24_q <= (dr_q.clear_color[0][31] || dr_q.clear_color[0][30:23] <= 8'd101) ? 24'h000000 :
                     (dr_q.clear_color[0][30:23] >= 8'd127) ? 24'hffffff : 24'((clr_q24_w + 25'd1) >> 1);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        clr_p32_pre_q <= '0;
        clr_f16_pre_q <= '0;
        clr_use_f16_q <= 1'b0;
      end else if (clr_s1_q) begin
        clr_p32_pre_q <= clr_p32_s1_w;
        clr_use_f16_q <= (!clr_is_d && (f_cbpp(dr_q.ca[0].fmt) == 4'd8));
        for (int c = 0; c < 4; c++) begin
          clr_f16_pre_q[16*c +: 16] <= clr_f16_den_q[c]
              ? {clr_f16_sgn_q[c], clr_f16_mant_q[c]}
              : clr_f16_fast_q[c];
        end
      end
    end
    wire [63:0] clr_p32_dup_w = {clr_p32_pre_q, clr_p32_pre_q};
    for (genvar gcp = 0; gcp < 8; gcp++) begin : g_clr_pix_b
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          clr_pix_q[8*gcp +: 8] <= '0;
        end else if (clr_s2_q) begin
          clr_pix_q[8*gcp +: 8] <= clr_use_f16_q ? clr_f16_pre_q[8*gcp +: 8]
                                                 : clr_p32_dup_w[8*gcp +: 8];
        end
      end
    end
    // clear-target format legality (DRAW legality is per-attachment
    // in S_OP)
    wire        fmt_ok   = clr_is_d
                           ? f_dfmt_ok(dr_q.da.fmt)
                           : f_cfmt_ok(dr_q.ca[0].fmt);
    // ---- FP6 decoupled ROP drain cursor -------------------------------
    // i_drain (g_drain below) walks the pending frag batch's FS-out
    // records: index_o is the fragment under read/write, att_o the MRT
    // attachment inside it.  The combiner write side (drain_write)
    // selects that attachment's format/offset through pack_at; the
    // normal S_ROP path keeps at_q.  pack_at collapses to at_q whenever
    // the drain is not writing, so every ROP encode wire below is shared.
    wire        drain_req, drain_read, drain_write, drain_busy, drain_done;
    wire [5:0]  drain_index;
    wire [2:0]  drain_att;
    wire [127:0] drain_color;
    // RopBlendEn dst read-modify-write sideband: drain_dst_req qualifies a
    // drain_req as the packed-UNORM8 destination read (vs the FS-out
    // colour record), drain_dst_data parks its single-beat response, and
    // drain_dst_hazard_w stalls the DstWait issue while a same-coordinate
    // combiner write is still in flight.  drain_blend_en_w marks the
    // attachment currently being drained as blend-eligible.
    wire        drain_dst_req, drain_dst_rsp, rcache_b_consume_w;
    wire        drain_blend_s0_w, drain_blend_s1_w;
    wire [63:0] drain_dst_data;
    wire        drain_dst_hazard_w;
    wire        xy_wr_hazard_w, xy_wr_full_w, xy_sb_empty_w;
    // Skip the two-phase dst RMW read when all channels are masked off by
    // colorWriteMask or VK_EXT_color_write_enable (rop_strb == 8'h00).
    wire        drain_blend_en_w = RopBlendEn && dr_q.blend[drain_att].en &&
                                   !dr_q.cwe_disable[drain_att] &&
                                   (dr_q.blend[drain_att].mask != 4'h0);
    // Keep an active record run together. Count accepted beats only;
    // the fourth opportunity always belongs to a waiting drain.
    logic [1:0] wc_defer_q;
    wire wc_ready_raw;
    // Blend must retire promptly to release the previous fragment bank.
    wire prefer_fsi_w = pipe4_w && RopWcEn && wc_from_queue_q && !drain_blend_en_w &&
                        wq_v_q[0] && wq_fsi_q[0] && !(&wc_defer_q);
    wire wc_drain_sel = drain_write && !prefer_fsi_w;
    assign wc_pix_ready = wc_ready_raw && !prefer_fsi_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) wc_defer_q <= '0;
      else if (!drain_write || wc_pix_ready) wc_defer_q <= '0;
      else if (wc_pop_w) wc_defer_q <= wc_defer_q + 2'd1;
    end
    wire [2:0]  pack_at = drain_write ? drain_att : at_q;
    // Wave-N Early-Z depth prefetch pipe (g6lc_apu_depth_pipe): a single
    // outstanding single-beat depth-attachment read armed during fragment
    // interpolation and consumed at S_DZ_RD.  dpipe_req/dpipe_read claim
    // the shared mp aperture (below drain, above clear/wq/S_MPW);
    // dpipe_hit_w/dpipe_rdata publish the parked texel; dpipe_busy marks
    // an in-flight transaction for draw teardown.
    wire        dpipe_req, dpipe_read, dpipe_hit_w, dpipe_busy, dpipe_fill_v;
    wire [63:0] dpipe_rdata, dpipe_addr;
    wire        dpipe_arm_w, dpipe_consume_w, dpipe_cancel_w;
    wire        dpipe_port_free_w, dpipe_sel_w, dpipe_req_ready_w;
    // Cut-4 coherent per-pipe tile read cache (g6lc_apu_tile_rcache):
    wire        rcache_a_hit_w, rcache_b_hit_w;
    wire [63:0] rcache_a_data_w, rcache_b_data_w;
    wire        rcache_a_take_w, rcache_b_take_w;
    // pitch of the color attachment under the ROP cursor, and of the
    // depth attachment (early-Z)
    wire [31:0] cpitch_w = f_pitch2(dr_q.ca[pack_at].w,
                                     f_cbpp(dr_q.ca[pack_at].fmt));
    wire [31:0] dpitch_w = f_pitch2(
        dr_q.da.w, dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                   ? 4'd2 : 4'd4);
    // current scan pixel center, 16.8 fixed
    wire signed [31:0] cpx = {16'(sx_q), 8'd0} + 32'd128;
    wire signed [31:0] cpy = {16'(sy_q), 8'd0} + 32'd128;
    // edge functions at the pixel center (edge opposite vertex k,
    // anchored at (k+1)%3 toward (k+2)%3):  E = d × (P - anchor),
    // interior-positive for the post-swap positive-area winding, so
    // E_k / area is exactly the barycentric weight of vertex k
    // ---- A136 Incremental Multiplier-Free Edge Evaluator -----------------
    // E_k(x, y) = edx_k * ((2*y+1)*128 - ey_k) - edy_k * ((2*x+1)*128 - ex_k).
    // Initialized once per triangle in 8 radix-16 steps (ec_arm_q -> ec_cnt_q
    // 7..0, hidden inside S_PR_RCI / S_PR_VF), then stepped across every
    // S_SCAN / quad_mode X/Y advance using pure constant shifts & add/sub
    // (0 combinational 32x32 multipliers across the entire rasterizer!).
    logic signed [63:0] ec_row_q  [3];
    logic signed [63:0] ec_q      [3];
    logic signed [32:0] ec_dpx_q  [3];
    logic signed [32:0] ec_dpy_q  [3];
    logic signed [33:0] ec_edx3_q [3];
    logic signed [33:0] ec_edy3_q [3];
    logic signed [35:0] ec_term_q [3];
    logic               ec_arm_q, ec_prep_q, ec_s2_q, ec_s3_q, ec_drain_q;
    logic        [4:0]  ec_cnt_q;
    wire                ec_busy_w = HasPixBe && (ec_arm_q || ec_prep_q || ec_s2_q || ec_s3_q || ec_drain_q || (ec_cnt_q != 5'd0));

    function automatic logic signed [35:0] f_ec_dib_sel(
        input logic signed [31:0] x1, input logic signed [33:0] x3, input logic [1:0] dib);
      unique case (dib)
        2'd0:    return 36'sd0;
        2'd1:    return 36'(x1);
        2'd2:    return 36'(x1) <<< 1;
        default: return 36'(x3);
      endcase
    endfunction

    wire signed [31:0] ec_dpx0_w [3];
    wire signed [31:0] ec_dpy0_w [3];
    for (genvar gk = 0; gk < 3; gk++) begin : g_ec_d0
      assign ec_dpx0_w[gk] = ({8'h0, sx_q, 8'd0} + 32'sd128) - ex_q[gk];
      assign ec_dpy0_w[gk] = ({8'h0, sy_q, 8'd0} + 32'sd128) - ey_q[gk];
    end
    wire [15:0] ec_dx_skip_w = 16'(sx_skip_w) - sx_q;
    wire [5:0]  ec_dx_half_w = ec_dx_skip_w[6:1];
    wire [15:0] ec_dy_skip_w = 16'(sy_strip_nxt_w) - sy_q;
    wire [3:0]  ec_dy_half_w = ec_dy_skip_w[4:1];
    // Pre-registered radix-8 (0..7*edy) and 16-entry (0..15*edx) tables + lane deltas
    logic signed [34:0] ec_xlut_q [3][8];
    logic signed [35:0] ec_ylut_q [3][16];
    logic signed [63:0] ec_le_d_q [3][4];
    logic signed [63:0] ec_xskip_delta_w [3];
    logic signed [63:0] ec_yskip_delta_w [3];
    for (genvar gkx = 0; gkx < 3; gkx++) begin : g_ec_xlut
      logic signed [34:0] dy5_q;
      logic signed [35:0] dx5_q, dx7_q, dx9_q, dx11_q, dx13_q, dx15_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          dy5_q <= '0;
          dx5_q <= '0; dx7_q <= '0; dx9_q <= '0; dx11_q <= '0; dx13_q <= '0; dx15_q <= '0;
          for (int m = 0; m < 8;  m++) ec_xlut_q[gkx][m] <= '0;
          for (int m = 0; m < 16; m++) ec_ylut_q[gkx][m] <= '0;
          for (int m = 0; m < 4;  m++) ec_le_d_q[gkx][m] <= '0;
        end else if (HasPixBe) begin
          if (ec_arm_q) begin
            dy5_q  <= (35'(edy_q[gkx]) <<< 2) + 35'(edy_q[gkx]);
            dx5_q  <= (36'(edx_q[gkx]) <<< 2) + 36'(edx_q[gkx]);
            dx7_q  <= (36'(edx_q[gkx]) <<< 3) - 36'(edx_q[gkx]);
            dx9_q  <= (36'(edx_q[gkx]) <<< 3) + 36'(edx_q[gkx]);
            dx15_q <= (36'(edx_q[gkx]) <<< 4) - 36'(edx_q[gkx]);
          end else if (ec_prep_q) begin
            ec_xlut_q[gkx][0] <= 35'sd0;
            ec_xlut_q[gkx][1] <= 35'(edy_q[gkx]);
            ec_xlut_q[gkx][2] <= 35'(edy_q[gkx]) <<< 1;
            ec_xlut_q[gkx][3] <= 35'(ec_edy3_q[gkx]);
            ec_xlut_q[gkx][4] <= 35'(edy_q[gkx]) <<< 2;
            ec_xlut_q[gkx][5] <= dy5_q;
            ec_xlut_q[gkx][6] <= 35'(ec_edy3_q[gkx]) <<< 1;
            ec_xlut_q[gkx][7] <= (35'(edy_q[gkx]) <<< 3) - 35'(edy_q[gkx]);
            dx11_q            <= (36'(edx_q[gkx]) <<< 3) + 36'(ec_edx3_q[gkx]);
            dx13_q            <= (36'(ec_edx3_q[gkx]) <<< 2) + 36'(edx_q[gkx]);
            ec_ylut_q[gkx][0]  <= 36'sd0;
            ec_ylut_q[gkx][1]  <= 36'(edx_q[gkx]);
            ec_ylut_q[gkx][2]  <= 36'(edx_q[gkx]) <<< 1;
            ec_ylut_q[gkx][3]  <= 36'(ec_edx3_q[gkx]);
            ec_ylut_q[gkx][4]  <= 36'(edx_q[gkx]) <<< 2;
            ec_ylut_q[gkx][5]  <= dx5_q;
            ec_ylut_q[gkx][6]  <= 36'(ec_edx3_q[gkx]) <<< 1;
            ec_ylut_q[gkx][7]  <= dx7_q;
            ec_ylut_q[gkx][8]  <= 36'(edx_q[gkx]) <<< 3;
            ec_ylut_q[gkx][9]  <= dx9_q;
            ec_ylut_q[gkx][10] <= dx5_q <<< 1;
            ec_ylut_q[gkx][12] <= 36'(ec_edx3_q[gkx]) <<< 2;
            ec_ylut_q[gkx][14] <= dx7_q <<< 1;
            ec_ylut_q[gkx][15] <= dx15_q;
            ec_le_d_q[gkx][0] <= 64'sd0;
            ec_le_d_q[gkx][1] <= -(64'(edy_q[gkx]) <<< 8);
            ec_le_d_q[gkx][2] <=  (64'(edx_q[gkx]) <<< 8);
            ec_le_d_q[gkx][3] <=  64'(33'(edx_q[gkx]) - 33'(edy_q[gkx])) <<< 8;
          end else if (ec_s2_q) begin
            ec_ylut_q[gkx][11] <= dx11_q;
            ec_ylut_q[gkx][13] <= dx13_q;
          end
        end
      end
      wire [3:0] ylut_idx_w = (quad_mode && !scan_skip_y) ? 4'd1 : ec_dy_half_w;
      wire signed [38:0] xlo_w = 39'(ec_xlut_q[gkx][ec_dx_half_w[2:0]]);
      wire signed [38:0] xhi_w = 39'(ec_xlut_q[gkx][ec_dx_half_w[5:3]]) <<< 3;
      assign ec_xskip_delta_w[gkx] = 64'(xlo_w + xhi_w) <<< 9;
      assign ec_yskip_delta_w[gkx] = 64'(ec_ylut_q[gkx][ylut_idx_w]) <<< 9;
    end

    function automatic logic signed [63:0] f_mul_msaa_off(
        input logic signed [31:0] coeff, input logic [8:0] pos);
      logic signed [63:0] s5, s6;
      s5 = 64'(coeff) <<< 5;
      s6 = 64'(coeff) <<< 6;
      unique case (pos)
        9'd32:   return -(s6 + s5);
        9'd64:   return -s6;
        9'd96:   return -s5;
        9'd160:  return  s5;
        9'd192:  return  s6;
        9'd224:  return  s6 + s5;
        default: return  64'sd0;
      endcase
    endfunction

    function automatic logic signed [63:0] f_msaa_bias(
        input logic signed [31:0] dx, input logic signed [31:0] dy,
        input logic [2:0] ns, input logic [1:0] s);
      return f_mul_msaa_off(dx, f_msaa_y(ns, s)) -
             f_mul_msaa_off(dy, f_msaa_x(ns, s));
    endfunction

    logic signed [63:0] ec [3];
    logic signed [63:0] conserv_bias_q [3];
    logic signed [63:0] msaa_bias_q    [4][3];
    // 3-stage setup pipeline inside the 9-cycle ec_busy_w window (zero extra cycles!):
    // Stage 0 (ec_arm_q): latch |dx|, |dy|, and unsigned MSAA s5+s6 magnitudes
    // Stage 1 (ec_prep_q): latch |dx|+|dy| and signed msaa_dx_q / msaa_dy_q
    // Stage 2 (ec_s2_q):   latch conserv_bias_q and msaa_bias_q = msaa_dx_q - msaa_dy_q
    logic [31:0]        ec_adx_q  [3];
    logic [31:0]        ec_ady_q  [3];
    logic [32:0]        ec_asum_q [3];
    logic signed [38:0] msaa_magx_q [4][3], msaa_magy_q [4][3];
    logic               msaa_negx_q [4][3], msaa_negy_q [4][3];
    logic signed [63:0] msaa_dx_q [4][3];
    logic signed [63:0] msaa_dy_q [4][3];
    logic [63:0]        vf_rec_q  [3];
    logic [5:0]         vf_pi_q   [3];
    logic [5:0]         vso_unsw_pi_q  [3];
    logic [63:0]        vso_unsw_rec_q [3];
    function automatic logic signed [38:0] f_msaa_mag(
        input logic signed [31:0] coeff, input logic [8:0] pos);
      logic signed [38:0] s5, s6;
      s5 = 39'(coeff) <<< 5;
      s6 = 39'(coeff) <<< 6;
      unique case (pos)
        9'd32,  9'd224: return s6 + s5;
        9'd64,  9'd192: return s6;
        9'd96,  9'd160: return s5;
        default:        return 39'sd0;
      endcase
    endfunction
    function automatic logic f_msaa_neg(input logic [8:0] pos);
      return (pos == 9'd32) || (pos == 9'd64) || (pos == 9'd96);
    endfunction
    // H-PT1 + H-PT2 + A146: per-(k,s) genvar flops with local 1-bit shadow enables
    // eliminate 768-bit enable broadcast (drops 44.00/41.00 -> <20.00 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) ec_s2_q <= 1'b0;
      else if (HasPixBe) ec_s2_q <= ec_prep_q;
    end
    for (genvar gk = 0; gk < 3; gk++) begin : g_ec_bias_k
      logic               ec_s2_k_q, adx_neg_q, ady_neg_q;
      logic [1:0]         cmode_k_q;
      logic signed [33:0] asum_neg_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ec_s2_k_q    <= 1'b0; cmode_k_q <= '0;
          ec_adx_q[gk] <= '0; adx_neg_q <= 1'b0;
          ec_ady_q[gk] <= '0; ady_neg_q <= 1'b0;
        end else if (HasPixBe) begin
          ec_s2_k_q <= ec_prep_q;
          cmode_k_q <= dr_q.conserv_mode;
          if (ec_arm_q) begin
            ec_adx_q[gk] <= edx_q[gk][31] ? ~edx_q[gk] : edx_q[gk];
            adx_neg_q    <= edx_q[gk][31];
            ec_ady_q[gk] <= edy_q[gk][31] ? ~edy_q[gk] : edy_q[gk];
            ady_neg_q    <= edy_q[gk][31];
          end
        end
      end
      wire [32:0] asum_w = ({1'b0, ec_adx_q[gk]} + {1'b0, ec_ady_q[gk]}) +
                           ({32'h0, adx_neg_q} + {32'h0, ady_neg_q});
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ec_asum_q[gk] <= '0;
          asum_neg_q    <= '0;
        end else if (HasPixBe && ec_prep_q) begin
          ec_asum_q[gk] <= asum_w;
          asum_neg_q    <= -34'({1'b0, asum_w});
        end
      end
      for (genvar gcb = 0; gcb < 4; gcb++) begin : g_cb16
        logic       ec_s2_cb_q;
        logic [1:0] cmode_cb_q;
        wire [63:0] cb_pos_w = {24'h0, ec_asum_q[gk], 7'h0};
        wire [63:0] cb_neg_w = {{23{asum_neg_q[33]}}, asum_neg_q, 7'h0};
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            ec_s2_cb_q <= 1'b0; cmode_cb_q <= '0;
            conserv_bias_q[gk][16*gcb +: 16] <= '0;
          end else if (HasPixBe) begin
            ec_s2_cb_q <= ec_prep_q;
            cmode_cb_q <= dr_q.conserv_mode;
            if (ec_s2_cb_q) begin
              unique case (cmode_cb_q)
                2'd1:    conserv_bias_q[gk][16*gcb +: 16] <= cb_pos_w[16*gcb +: 16];
                2'd2:    conserv_bias_q[gk][16*gcb +: 16] <= cb_neg_w[16*gcb +: 16];
                default: conserv_bias_q[gk][16*gcb +: 16] <= 16'h0;
              endcase
            end
          end
        end
      end
      for (genvar gs = 0; gs < 4; gs++) begin : g_msaa_s
        logic ec_s2_ms_q;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            ec_s2_ms_q <= 1'b0;
            msaa_magx_q[gs][gk] <= '0; msaa_magy_q[gs][gk] <= '0;
            msaa_negx_q[gs][gk] <= 1'b0; msaa_negy_q[gs][gk] <= 1'b0;
          end else if (HasPixBe) begin
            ec_s2_ms_q <= ec_prep_q;
            if (ec_arm_q) begin
              msaa_magx_q[gs][gk] <= f_msaa_mag(edx_q[gk], f_msaa_y(dr_q.msaa_samples, 2'(gs)));
              msaa_negx_q[gs][gk] <= f_msaa_neg(f_msaa_y(dr_q.msaa_samples, 2'(gs)));
              msaa_magy_q[gs][gk] <= f_msaa_mag(edy_q[gk], f_msaa_x(dr_q.msaa_samples, 2'(gs)));
              msaa_negy_q[gs][gk] <= f_msaa_neg(f_msaa_x(dr_q.msaa_samples, 2'(gs)));
            end
          end
        end
        wire signed [39:0] dx40_w = msaa_negx_q[gs][gk] ? -40'(msaa_magx_q[gs][gk]) : 40'(msaa_magx_q[gs][gk]);
        wire signed [39:0] dy40_w = msaa_negy_q[gs][gk] ? -40'(msaa_magy_q[gs][gk]) : 40'(msaa_magy_q[gs][gk]);
        wire signed [63:0] dx64_w = 64'(dx40_w);
        wire signed [63:0] dy64_w = 64'(dy40_w);
        for (genvar gdm = 0; gdm < 4; gdm++) begin : g_dxy16
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) begin
              msaa_dx_q[gs][gk][16*gdm +: 16] <= '0;
              msaa_dy_q[gs][gk][16*gdm +: 16] <= '0;
            end else if (HasPixBe && ec_prep_q) begin
              msaa_dx_q[gs][gk][16*gdm +: 16] <= dx64_w[16*gdm +: 16];
              msaa_dy_q[gs][gk][16*gdm +: 16] <= dy64_w[16*gdm +: 16];
            end
          end
        end
        wire signed [40:0] mb_diff41_w = 41'($signed(msaa_dx_q[gs][gk][39:0])) -
                                         41'($signed(msaa_dy_q[gs][gk][39:0]));
        wire signed [63:0] mb_diff_w   = 64'(mb_diff41_w);
        for (genvar gmb = 0; gmb < 4; gmb++) begin : g_mb16
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni)                     msaa_bias_q[gs][gk][16*gmb +: 16] <= '0;
            else if (HasPixBe && ec_s2_ms_q) msaa_bias_q[gs][gk][16*gmb +: 16] <= mb_diff_w[16*gmb +: 16];
          end
        end
      end
    end
    logic [13:0] vso_unsw_m_q [3];
    logic [63:0] clp_unsw_rec_q [3];
    logic [13:0] vf_m_q       [3];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int k = 0; k < 3; k++) begin
          vso_unsw_pi_q[k]  <= '0;
          vso_unsw_m_q[k]   <= '0;
          vso_unsw_rec_q[k] <= '0;
          clp_unsw_rec_q[k] <= '0;
        end
      end else begin
        for (int k = 0; k < 3; k++) begin
          vso_unsw_pi_q[k]  <= f_pi(2'(k));
          vso_unsw_m_q[k]   <= {1'b0, vso_unsw_pi_q[k], 7'h0} + {3'h0, vso_unsw_pi_q[k], 5'h0};
          vso_unsw_rec_q[k] <= {31'h0, ({1'b0, vso_q} + {19'h0, vso_unsw_m_q[k]})};
          clp_unsw_rec_q[k] <= {31'h0, ({1'b0, clp_q} + {19'h0, vso_unsw_m_q[k]})};
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int k = 0; k < 3; k++) begin
          vf_pi_q[k]  <= '0;
          vf_m_q[k]   <= '0;
          vf_rec_q[k] <= '0;
        end
      end else if (HasPixBe) begin
        if (ec_prep_q) begin
          vf_pi_q[0] <= vso_unsw_pi_q[0];
          vf_pi_q[1] <= vsw_q ? vso_unsw_pi_q[2] : vso_unsw_pi_q[1];
          vf_pi_q[2] <= vsw_q ? vso_unsw_pi_q[1] : vso_unsw_pi_q[2];
        end else if (ec_s2_q) begin
          for (int k = 0; k < 3; k++)
            vf_m_q[k] <= ({1'b0, vf_pi_q[k], 7'h0} + {3'h0, vf_pi_q[k], 5'h0}) + 14'd16;
        end else if (ec_s3_q) begin
          for (int k = 0; k < 3; k++)
            vf_rec_q[k] <= {31'h0, ({1'b0, (clip_q ? clp_q : vso_q)} + {19'h0, vf_m_q[k]})};
        end
      end
    end
    always_comb begin
      for (int k = 0; k < 3; k++) begin
        ec[k] = HasPixBe ? ec_q[k] : 64'sd0;
      end
    end
// pragma translate_off
    logic signed [63:0] ec_ref_w [3];
    always_comb begin
      for (int k = 0; k < 3; k++) begin
        logic signed [31:0] dpx, dpy;
        dpx = cpx - ex_q[k];
        dpy = cpy - ey_q[k];
        ec_ref_w[k] = ($signed(edx_q[k]) * $signed(dpy)) -
                      ($signed(edy_q[k]) * $signed(dpx));
      end
    end
// pragma translate_on
    function automatic logic signed [63:0] f_le(
        input int k, input logic [1:0] l);
      f_le = ec[k] + (l[0] ? -(64'(edy_q[k]) <<< 8) : 64'sd0)
                   + (l[1] ?  (64'(edx_q[k]) <<< 8) : 64'sd0);
    endfunction

    // Flat parallel genvar coverage evaluators (H-PT2 + H-PT4: zero nested
    // function call chains inside always_ff).
    wire [3:0] lcov_w;
    wire [3:0] lcov_nx_w;
    wire [3:0][3:0] mscov_raw_w;
    wire [3:0] mlany_w;
    for (genvar gl = 0; gl < 4; gl++) begin : g_cov_lanes
      wire [15:0] lx_w    = sx_q + {15'h0, gl[0]};
      wire [15:0] lx_nx_w = sx_q + {15'h0, gl[0]} + 16'd2;
      wire [15:0] ly_w    = sy_q + {15'h0, gl[1]};
      wire        in_yb_w = (ly_w >= by0_q) && (ly_w <= by1_q);
      wire        in_bb_w = (lx_w >= bx0_q) && (lx_w <= bx1_q) && in_yb_w;
      wire        in_nx_w = (lx_nx_w >= bx0_q) && (lx_nx_w <= bx1_q) && in_yb_w;
      wire signed [63:0] le0_w = ec[0] + (gl[0] ? -(64'(edy_q[0]) <<< 8) : 64'sd0)
                                       + (gl[1] ?  (64'(edx_q[0]) <<< 8) : 64'sd0);
      wire signed [63:0] le1_w = ec[1] + (gl[0] ? -(64'(edy_q[1]) <<< 8) : 64'sd0)
                                       + (gl[1] ?  (64'(edx_q[1]) <<< 8) : 64'sd0);
      wire signed [63:0] le2_w = ec[2] + (gl[0] ? -(64'(edy_q[2]) <<< 8) : 64'sd0)
                                       + (gl[1] ?  (64'(edx_q[2]) <<< 8) : 64'sd0);
      wire signed [63:0] ce0_w = le0_w + conserv_bias_q[0];
      wire signed [63:0] ce1_w = le1_w + conserv_bias_q[1];
      wire signed [63:0] ce2_w = le2_w + conserv_bias_q[2];
      wire signed [63:0] ne0_w = ce0_w - (64'(edy_q[0]) <<< 9);
      wire signed [63:0] ne1_w = ce1_w - (64'(edy_q[1]) <<< 9);
      wire signed [63:0] ne2_w = ce2_w - (64'(edy_q[2]) <<< 9);
      wire tl0_c = tl_q[0] || (dr_q.conserv_mode == 2'd1);
      wire tl1_c = tl_q[1] || (dr_q.conserv_mode == 2'd1);
      wire tl2_c = tl_q[2] || (dr_q.conserv_mode == 2'd1);
      assign lcov_w[gl] = in_bb_w &&
          ((ce0_w > 64'sd0) || (ce0_w == 64'sd0 && tl0_c)) &&
          ((ce1_w > 64'sd0) || (ce1_w == 64'sd0 && tl1_c)) &&
          ((ce2_w > 64'sd0) || (ce2_w == 64'sd0 && tl2_c));
      assign lcov_nx_w[gl] = in_nx_w &&
          ((ne0_w > 64'sd0) || (ne0_w == 64'sd0 && tl0_c)) &&
          ((ne1_w > 64'sd0) || (ne1_w == 64'sd0 && tl1_c)) &&
          ((ne2_w > 64'sd0) || (ne2_w == 64'sd0 && tl2_c));
      for (genvar gs = 0; gs < 4; gs++) begin : g_cov_smp
        wire signed [63:0] me0_w = le0_w + msaa_bias_q[gs][0];
        wire signed [63:0] me1_w = le1_w + msaa_bias_q[gs][1];
        wire signed [63:0] me2_w = le2_w + msaa_bias_q[gs][2];
        assign mscov_raw_w[gl][gs] = (3'(gs) < dr_q.msaa_samples) &&
            ((me0_w > 64'sd0) || (me0_w == 64'sd0 && tl_q[0])) &&
            ((me1_w > 64'sd0) || (me1_w == 64'sd0 && tl_q[1])) &&
            ((me2_w > 64'sd0) || (me2_w == 64'sd0 && tl_q[2]));
      end
      assign mlany_w[gl] = in_bb_w && (|mscov_raw_w[gl]);
    end

    function automatic logic f_lcov(input logic [1:0] l);
      return lcov_w[l];
    endfunction
    wire blk_hit = |lcov_w;
    wire blk_hit_nx = (ScanQuadsPerClk >= 2) ? (|lcov_nx_w) : 1'b1;
    // alphaToCoverage sample mask (implementation-defined per spec —
    // this picks the fixed-threshold scheme so RTL and oracle agree
    // bit-exact).  Sample s is covered iff alpha >= (s+1)/ns, giving
    // popcount = floor(alpha*ns) covered samples filled low-index first:
    // ns=4 thresholds {0.25,0.5,0.75,1.0}, ns=2 {0.5,1.0}.  ns==1 and
    // any non-{2,4} count return full coverage (single-sample a2c is
    // degenerate).  >= is !f_f32_lt so an alpha exactly on a threshold
    // still covers that sample.
    function automatic logic [3:0] f_a2c(input logic [31:0] a,
                                         input logic [2:0] ns);
      unique case (ns)
        3'd4: f_a2c = { !f_f32_lt(a, 32'h3F800000),  // s3: a >= 1.0
                       !f_f32_lt(a, 32'h3F400000),  // s2: a >= 0.75
                       !f_f32_lt(a, 32'h3F000000),  // s1: a >= 0.5
                       !f_f32_lt(a, 32'h3E800000) };// s0: a >= 0.25
        3'd2: f_a2c = { 2'b00,
                       !f_f32_lt(a, 32'h3F800000),  // s1: a >= 1.0
                       !f_f32_lt(a, 32'h3F000000) };// s0: a >= 0.5
        default: f_a2c = 4'hF;
      endcase
    endfunction
    wire [3:0] msaa_cov_w = mscov_raw_w[lane_q];
    function automatic logic f_mlany(input logic [1:0] l);
      return mlany_w[l];
    endfunction
    wire blk_hit_msaa = |mlany_w;
    wire blk_hit_eff = (dr_q.msaa_samples > 3'd1) ? blk_hit_msaa : blk_hit;

    // One fall-through quad slot. Primitive coefficients cannot change until
    // the walker and the queued and active contexts have all retired.
    wire quad_mode = QuadPipeEn && HasPixBe && tri_bcast_topo_w && dr_q.msaa_samples <= 1;
    // Slot 0 is private shader input, not the ROP's pixel/depth record.
    // A zero-initialized descriptor always retains the original writes.
    wire skip_coord_w = pipe4_w && quad_mode && dr_q.fs_skip_coord &&
                        !dr_q.fs_ordered && !dr_q.no_fs && !ln_q &&
                        !(|dr_q.fs_bary_mask) && !dr_q.fs_pcoord;
    wire coord_ready_w = skip_coord_w || wq_ok;
    typedef struct packed {
      logic [15:0] x, y;
      logic [3:0] mask;
      logic [2:0][63:0] base;
    } quad_t;
    quad_t slot_q, active_q;
    logic slot_valid_q, walk_q;
    wire [3:0] quad_mask = {f_lcov(3), f_lcov(2), f_lcov(1), f_lcov(0)};
    wire quad_t candidate = '{x:sx_q, y:sy_q, mask:quad_mask, base:{ec[2],ec[1],ec[0]}};
    wire quad_t head_quad = slot_valid_q ? slot_q : candidate;
    wire scan_skip_y = PipeCount > 1 && !f_pipe_owns_y(sy_q);
    wire scan_skip_x = PipeCount > 2 && !f_pipe_owns_x(sx_q);
    wire scan_wrap = sx_q > bx1_q || (scan_skip_x && sx_skip_w > {16'h0, bx1_q});
    wire scan_end = scan_skip_y ? sy_strip_nxt_w > {16'h0, by1_q} :
                    scan_wrap && sy_q >= by1_q;
    wire scan_hit = !scan_skip_y && !scan_wrap && !scan_skip_x && blk_hit;
    // Wave-N: the dual-quad pair may not straddle a TILE_PX boundary —
    // sx_q[TS-1:0]==(TILE_PX-2) puts the +2 companion quad on the next
    // tile (a different pipe's tile), so fall back to the +2 step and let
    // the X-skip own the crossing.  TS=4 reproduces the legacy ==14 guard.
    wire scan_pair = ScanQuadsPerClk >= 2 && !blk_hit && !blk_hit_nx &&
                     sx_q + 16'd2 <= bx1_q &&
                     !(PipeCount > 2 && sx_q[TS-1:0] == (TILE_PX - 2));
    wire ahead_mode = quad_mode && InterpAheadEn && pipe4_w;
    wire [1:0] next_lane = lane_q + 2'd1;
    function automatic logic signed [63:0] f_active_edge(input int k, input logic [1:0] l);
      return $signed(active_q.base[k]) + (l[0] ? -(64'(edy_q[k]) <<< 8) : 64'sd0)
                                      + (l[1] ?  (64'(edx_q[k]) <<< 8) : 64'sd0);
    endfunction
    for (genvar k = 0; k < 3; k++) begin : g_ahead
      // Cut A: on the quad boundary (lane_q==3) the next fragment is
      // slot_q's lane 0, whose edge is the bare base coefficient (no
      // edx/edy lane offset).  slot_q is only consumed when
      // slot_valid_q, which cast_pair/cast_last below also require.
      assign ahead_edge[k] = (lane_q == 2'd3)
          ? 32'($signed(slot_q.base[k]) >>> shf_q)
          : 32'(f_active_edge(k, next_lane) >>> shf_q);
    end
    logic ahead_valid_q;
    logic ahead_pair_q;
    // Cut A: records whether the buffered ahead_cv_q prefetch belongs to
    // the next quad's lane 0 (slot_q, set when the casting fragment was
    // lane_q==3) rather than the same quad's next lane.  Captured at
    // cast_last and cleared alongside ahead_valid_q.
    logic        ahead_is_quad_q;
    // frag_done_fire_w is true on exactly the cycles t_frag_done() runs —
    // all three call sites (S_F_LSET lc_q==8, the S_F_W1 no-varying fast
    // path, and the S_F_VW1 last-location inline).  fold_nobf_w adds the
    // non-line, non-batch-full guard t_frag_done applies internally, so
    // fold_lane_w/fold_quad_w are precisely "this t_frag_done takes the
    // direct S_F_LE0(ik=2) fold".  fold_quad_w is OR-ed into take_quad so
    // the slot/active/walk advance stays in lockstep with the folded
    // fragment launch (head_quad==slot_q because slot_valid_q==1).
    wire frag_done_fire_w = !fma_stall_w && (
        (st_q == S_F_LSET && lc_q == 4'd8) ||
        (st_q == S_F_W1 && pipe4_w && (|dr_q.fs_bary_mask == 2'b00) &&
         (first_var_w == 4'd8) && coord_ready_w && !rdiv_q) ||
        (st_q == S_F_VW1 && wq_ok && pipe4_w && (nva_w == 4'd8)));
    wire fold_nobf_w = !ln_q && (({1'b0, f_q} + 7'd1) != 7'(FSB));
    wire fold_lane_w = ahead_mode && frag_done_fire_w && fold_nobf_w &&
        (lane_q != 2'd3) && ahead_valid_q && !ahead_is_quad_q &&
        (!fp_iss_q || vw1_pre_q == 2'd3);
    wire fold_quad_w = ahead_mode && frag_done_fire_w && fold_nobf_w &&
        (lane_q == 2'd3) && slot_valid_q && ahead_valid_q && ahead_is_quad_q &&
        (!fp_iss_q || vw1_pre_q == 2'd3);
    wire take_quad = (quad_mode && st_q == S_SCAN && (slot_valid_q || scan_hit)) ||
                     fold_quad_w;
    // Start on ik3 normally. A fast ik4 entry has no outstanding pair;
    // retry there also when a quad slot appeared one cycle late.
    assign cast_pair = !fma_stall_w && ahead_mode && st_q == S_F_LE0 &&
                       (lane_q != 2'd3 || slot_valid_q) &&
                       (ik_q == 3 || (ik_q == 4 && !ahead_pair_q));
    assign cast_last = !fma_stall_w && ahead_mode && st_q == S_F_LE0 &&
                       ahead_pair_q && (ik_q == 4 || ik_q == 5);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ahead_cv_q       <= '{default:'0};
        ahead_valid_q    <= 1'b0;
        ahead_pair_q     <= 1'b0;
        ahead_is_quad_q  <= 1'b0;
        active_q         <= '0;
        slot_q           <= '0;
        slot_valid_q     <= 1'b0;
        walk_q           <= 1'b0;
      end else begin
        if (!fma_stall_w) ahead_pair_q <= cast_pair;
        if (cast_pair) begin
          ahead_cv_q[0] <= cv2_res;
          ahead_cv_q[1] <= cv3_res;
        end
        if (cast_last) begin
          ahead_cv_q[2]   <= cv2_res;
          ahead_valid_q   <= 1'b1;
          ahead_is_quad_q <= (lane_q == 2'd3);
        end else if ((st_q inside {S_IDLE, S_FIN_BAD, S_PR_I0, S_PR_WAIT, S_F_LNEXT}) ||
                     take_quad || fold_lane_w || fold_quad_w) begin
          ahead_valid_q   <= 1'b0;
          ahead_is_quad_q <= 1'b0;
        end
        if (st_q inside {S_IDLE, S_FIN_BAD, S_PR_I0, S_PR_WAIT}) begin
          walk_q       <= 1'b0;
          slot_valid_q <= 1'b0;
        end else if (take_quad) begin
          active_q     <= head_quad;
          walk_q       <= !scan_end;
          slot_valid_q <= 1'b0;
        end else if (walk_q && scan_end) begin
          walk_q <= 1'b0;
        end else if (walk_q && scan_hit && !slot_valid_q) begin
          slot_q       <= candidate;
          slot_valid_q <= 1'b1;
        end
      end
    end

    // f_mscov_nx(cov, from): lowest set-bit index >= `from`, or 4 when
    // none — the S_MSD_* sample cursor advance.  cov already has the
    // s < msaa_samples mask applied, so uncovered/extra samples read 0.
    function automatic logic [2:0] f_mscov_nx(input logic [3:0] cov,
                                            input logic [2:0] from);
      logic [2:0] r;
      r = 3'd4;
      for (int i = 0; i < 4; i++)
        if (3'(i) >= from && cov[i] && (r == 3'd4)) r = 3'(i);
      return r;
    endfunction
    // signed area of the current vertex set (standard shoelace in
    // framebuffer coordinates): computed in 8 radix-16 steps during the
    // S_T2YC -> S_FPS -> S_FPW -> S_T2ZF Z-viewport FMA window (0 Mul!).
    // Radix-4 (2-bit/step) pre-multiple shoelace with H-PT1 split accumulate:
    // Precomputes 3*dx10 & 3*dx20 once on area_arm_q so each dibit select has
    // ZERO adders inside the mux (cuts 44.50 FO4 -> <20.00 FO4, 0 Mul!).
    logic               area_arm_q, area_prep_q, area_drain_q;
    logic        [4:0]  area_cnt_q;
    logic signed [34:0] area_dx10_q, area_dx10_3_q;
    logic signed [34:0] area_dx20_q, area_dx20_3_q;
    logic signed [32:0] area_dy20_q, area_dy10_q;
    logic signed [36:0] area_term_q;
    logic signed [63:0] area_acc_q;
    wire                area_busy_w = area_arm_q || area_prep_q || area_drain_q || (area_cnt_q != 5'd0);

    function automatic logic signed [36:0] f_dib_sel(
        input logic signed [34:0] x1, input logic signed [34:0] x3, input logic [1:0] dib);
      unique case (dib)
        2'd0:    return 37'sd0;
        2'd1:    return 37'(x1);
        2'd2:    return 37'(x1) <<< 1;
        default: return 37'(x3);
      endcase
    endfunction

    wire signed [32:0] area_dx10_w = 33'($signed(vxi_q[1])) - 33'($signed(vxi_q[0]));
    wire signed [32:0] area_dx20_w = 33'($signed(vxi_q[2])) - 33'($signed(vxi_q[0]));
    wire signed [32:0] area_dy20_w = 33'($signed(vyi_q[2])) - 33'($signed(vyi_q[0]));
    wire signed [32:0] area_dy10_w = 33'($signed(vyi_q[1])) - 33'($signed(vyi_q[0]));

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        area_dx10_q   <= '0; area_dx10_3_q <= '0;
        area_dx20_q   <= '0; area_dx20_3_q <= '0;
      end else if (area_arm_q) begin
        area_dx10_q   <= 35'(area_dx10_w);
        area_dx10_3_q <= (35'(area_dx10_w) <<< 1) + 35'(area_dx10_w);
        area_dx20_q   <= 35'(area_dx20_w);
        area_dx20_3_q <= (35'(area_dx20_w) <<< 1) + 35'(area_dx20_w);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        area_prep_q  <= 1'b0;
        area_drain_q <= 1'b0;
        area_cnt_q   <= '0;
        area_dy20_q  <= '0;
        area_dy10_q  <= '0;
        area_term_q  <= '0;
      end else begin
        area_term_q <= f_dib_sel(area_dx10_q, area_dx10_3_q, area_dy20_q[31:30]) -
                       f_dib_sel(area_dx20_q, area_dx20_3_q, area_dy10_q[31:30]);
        if (area_arm_q) begin
          area_dy20_q  <= area_dy20_w;
          area_dy10_q  <= area_dy10_w;
          area_prep_q  <= 1'b1;
          area_drain_q <= 1'b0;
          area_cnt_q   <= '0;
        end else if (area_prep_q || (area_cnt_q != 5'd0)) begin
          area_prep_q  <= 1'b0;
          area_dy20_q  <= {area_dy20_q[30:0], 2'b00};
          area_dy10_q  <= {area_dy10_q[30:0], 2'b00};
          area_cnt_q   <= area_prep_q ? 5'd15 : (area_cnt_q - 5'd1);
          area_drain_q <= (!area_prep_q && (area_cnt_q == 5'd1));
        end else begin
          area_drain_q <= 1'b0;
        end
      end
    end
    wire signed [35:0] area_init36_w =
        (area_dy10_q[32] ? 36'(area_dx20_q) : 36'sd0) -
        (area_dy20_q[32] ? 36'(area_dx10_q) : 36'sd0);
    wire signed [63:0] area_init_w = 64'(area_init36_w);
    wire signed [63:0] area_step_w = (area_acc_q <<< 2) + 64'(area_term_q);
    for (genvar gab = 0; gab < 4; gab++) begin : g_area_acc16
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          area_acc_q[16*gab +: 16] <= '0;
        end else if (area_prep_q) begin
          area_acc_q[16*gab +: 16] <= area_init_w[16*gab +: 16];
        end else if ((area_cnt_q != 5'd0) || area_drain_q) begin
          area_acc_q[16*gab +: 16] <= area_step_w[16*gab +: 16];
        end
      end
    end
    wire signed [63:0] area_w = area_acc_q;
// pragma translate_off
    wire signed [63:0] area_ref_w =
        (64'(vxi_q[1]) - 64'(vxi_q[0])) * (64'(vyi_q[2]) - 64'(vyi_q[0])) -
        (64'(vxi_q[2]) - 64'(vxi_q[0])) * (64'(vyi_q[1]) - 64'(vyi_q[0]));
// pragma translate_on
    // Vulkan face orientation: the spec's signed area is the NEGATED
    // shoelace (a = -1/2 * sum x_i*y_{i+1} - x_{i+1}*y_i), so CCW
    // front-facing means area < 0 here and CW means area > 0.
    wire front_w = (area_q < 64'sd0) == dr_q.front_ccw;
    // vertex bbox (16.8 -> covered pixel centers)
    wire signed [31:0] xmin_w =
        vxi_q[0] < vxi_q[1]
        ? (vxi_q[0] < vxi_q[2] ? vxi_q[0] : vxi_q[2])
        : (vxi_q[1] < vxi_q[2] ? vxi_q[1] : vxi_q[2]);
    wire signed [31:0] xmax_w =
        vxi_q[0] > vxi_q[1]
        ? (vxi_q[0] > vxi_q[2] ? vxi_q[0] : vxi_q[2])
        : (vxi_q[1] > vxi_q[2] ? vxi_q[1] : vxi_q[2]);
    wire signed [31:0] ymin_w =
        vyi_q[0] < vyi_q[1]
        ? (vyi_q[0] < vyi_q[2] ? vyi_q[0] : vyi_q[2])
        : (vyi_q[1] < vyi_q[2] ? vyi_q[1] : vyi_q[2]);
    wire signed [31:0] ymax_w =
        vyi_q[0] > vyi_q[1]
        ? (vyi_q[0] > vyi_q[2] ? vyi_q[0] : vyi_q[2])
        : (vyi_q[1] > vyi_q[2] ? vyi_q[1] : vyi_q[2]);
    wire signed [31:0] vlo_x = xmin_w >>> 8;
    wire signed [31:0] vhi_x = (xmax_w - 32'sd128) >>> 8;
    wire signed [31:0] vlo_y = ymin_w >>> 8;
    wire signed [31:0] vhi_y = (ymax_w - 32'sd128) >>> 8;
    // Active viewport/scissor selection (multiViewport + shaderOutputViewportIndex)
    wire apu_rast_vp_t act_vp_w = dr_q.vs_writes_vp_idx ? dr_q.vp_arr[prim_vp_q] : dr_q.vp;
    wire [15:0] act_sc_x = dr_q.vs_writes_vp_idx ? dr_q.sc_x_arr[prim_vp_q] : dr_q.sc_x;
    wire [15:0] act_sc_y = dr_q.vs_writes_vp_idx ? dr_q.sc_y_arr[prim_vp_q] : dr_q.sc_y;
    wire [15:0] act_sc_w = dr_q.vs_writes_vp_idx ? dr_q.sc_w_arr[prim_vp_q] : dr_q.sc_w;
    wire [15:0] act_sc_h = dr_q.vs_writes_vp_idx ? dr_q.sc_h_arr[prim_vp_q] : dr_q.sc_h;
    // Low-FO4 shift-add attachment address builders (0 Mul for layer, y*pitch, x*bpp!)
    function automatic logic [31:0] f_mul8_sa(input logic [7:0] k, input logic [31:0] v);
      logic [31:0] s0, s1;
      s0 = (k[0] ? v        : 32'h0) + (k[1] ? (v << 1) : 32'h0) +
           (k[2] ? (v << 2) : 32'h0) + (k[3] ? (v << 3) : 32'h0);
      s1 = (k[4] ? (v << 4) : 32'h0) + (k[5] ? (v << 5) : 32'h0) +
           (k[6] ? (v << 6) : 32'h0) + (k[7] ? (v << 7) : 32'h0);
      return s0 + s1;
    endfunction
    function automatic logic [31:0] f_mul13_sa(input logic [12:0] y, input logic [31:0] p);
      logic [31:0] s0, s1, s2, s3;
      s0 = (y[0] ? p        : 32'h0) + (y[1] ? (p << 1)  : 32'h0) +
           (y[2] ? (p << 2) : 32'h0) + (y[3] ? (p << 3)  : 32'h0);
      s1 = (y[4] ? (p << 4) : 32'h0) + (y[5] ? (p << 5)  : 32'h0) +
           (y[6] ? (p << 6) : 32'h0) + (y[7] ? (p << 7)  : 32'h0);
      s2 = (y[8] ? (p << 8) : 32'h0) + (y[9] ? (p << 9)  : 32'h0) +
           (y[10]? (p << 10): 32'h0) + (y[11]? (p << 11) : 32'h0);
      s3 = (y[12]? (p << 12): 32'h0);
      return (s0 + s1) + (s2 + s3);
    endfunction
    function automatic logic [31:0] f_x_bpp(input logic [15:0] x, input logic [7:0] bpp);
      unique case (bpp)
        8'd1:    return {16'h0, x};
        8'd2:    return {15'h0, x, 1'b0};
        8'd4:    return {14'h0, x, 2'b0};
        8'd8:    return {13'h0, x, 3'b0};
        8'd16:   return {12'h0, x, 4'b0};
        default: return {14'h0, x, 2'b0};
      endcase
    endfunction
    // Keep one FSO allocation live until the final write has entered the
    // combiner. No shader re-launch or bank reuse before S_FS_WAIT retires.
    logic shv_q;
    localparam bit HasDrain = HasPixBe && RopPipeEn && RopFastEn && RopWcEn;
    // Wave-N Early-Z depth prefetch: only pixel pipes (HasPixBe) run the
    // fragment/depth path, so the GeomFeOnly producer never instantiates it.
    localparam bit HasDepthPipe = HasPixBe && DepthPipeEn;
    localparam bit HasTileRcache = HasPixBe && TileRcacheEn;
    // Per-attachment colour legality for the deferred drain.  With
    // RopBlendEn==0 only blend-disabled attachments qualify — the drain
    // issues raw FS-out -> combiner writes with no blend hardware — so
    // ca_blend_ok_w folds to !blend.en and the drain_mode mask below is
    // bit-identical to the legacy ca_blend_mask_w check.  With
    // RopBlendEn==1 a blend-enabled attachment additionally qualifies when
    // its format is a packed UNORM8 the dedicated g6lc_apu_rop_blend ALU
    // handles and every factor/op stays inside the non-dual-source Vulkan
    // set (factor <= 14 rejects the SRC1_* codes 15..18; op <= 4 bounds
    // the five VkBlendOps).  Early-Z (da_valid) and multi-attachment
    // (ca_valid != 1) draws qualify — i_drain walks each valid attachment
    // via att_o.
    logic [7:0] ca_blend_ok_w;
    logic [7:0] ca_blend_active_w;
    always_comb begin
      ca_blend_ok_w = 8'h00;
      ca_blend_active_w = 8'h00;
      for (int a = 0; a < 8; a++) begin
        ca_blend_ok_w[a] = !dr_q.blend[a].en ||
            (RopBlendEn &&
             (dr_q.ca[a].fmt == 8'(APU_IMG_FMT_R8G8B8A8_UNORM) ||
              dr_q.ca[a].fmt == 8'(APU_IMG_FMT_B8G8R8A8_UNORM)) &&
             dr_q.blend[a].src_c <= 5'd14 && dr_q.blend[a].dst_c <= 5'd14 &&
             dr_q.blend[a].src_a <= 5'd14 && dr_q.blend[a].dst_a <= 5'd14 &&
             dr_q.blend[a].op_c <= 3'd4 && dr_q.blend[a].op_a <= 3'd4);
        ca_blend_active_w[a] = dr_q.ca_valid[a] && dr_q.blend[a].en &&
            !dr_q.cwe_disable[a] && (|dr_q.blend[a].mask);
      end
    end
    wire drain_mode = HasDrain && tri_bcast_topo_w && !dr_q.fs_ordered &&
                      !dr_q.fs_late && !dr_q.logic_op_en &&
                      dr_q.msaa_samples <= 1 && (dr_q.ca_valid != 8'h0) &&
                      ((dr_q.ca_valid & ~ca_blend_ok_w) == 8'h0) && !dr_q.no_fs;
    // Handoff fires the moment the pending batch's FS wave reports OK and
    // no drain is active — frag production need not route through
    // S_FS_WAIT to release pend_*, so the drain overlaps the next batch.
    wire drain_handoff = drain_mode && pend_v_q && fshd_q &&
                         fsdp_q.code == APU_SH_DONE_OK && !drain_v_q &&
                         !(st_q inside {S_IDLE, S_FIN_BAD});
    // Double-buffered FS-out: bank 1 writes/reads the alternate window
    // (fso1_q) so the drain of one batch never aliases the shader's
    // FS-out writes for the next.  Single-bank/legacy keeps fso_q.
    wire [31:0] fso_wr_w    = (HasDrain && drain_mode && wr_bank_q)
                              ? fso1_q : fso_q;
    wire [31:0] fso_drain_w = drain_bank_q ? fso1_q : fso_q;
    // frag coordinate of the record i_drain is currently reading — the
    // (px,py) the xy scoreboard tracks for the ready-to-use hazard seam.
    wire [15:0] dpx_w = fsxy_q[drain_bank_q][drain_index][15:0];
    wire [15:0] dpy_w = fsxy_q[drain_bank_q][drain_index][31:16];
    wire        xy_hazard_w;
    if (HasDrain) begin : g_drain
      // Decoupled drain lifetime: snapshot the handed-off pending batch
      // into drain_*; release drain_v_q when i_drain reports done, on a
      // fault (once the in-flight read has retired), or back at IDLE.
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          drain_v_q     <= 1'b0;
          drain_bank_q  <= 1'b0;
          drain_cnt_q   <= '0;
          drain_layer_q <= '0;
        end else begin
          if (drain_handoff) begin
            drain_v_q     <= 1'b1;
            drain_bank_q  <= pend_bank_q;
            drain_cnt_q   <= dnf_q;
            drain_layer_q <= pend_layer_q;
          end
          if (drain_done || st_q == S_IDLE ||
              (st_q == S_FIN_BAD && !drain_busy))
            drain_v_q <= 1'b0;
        end
      end
      g6lc_apu_rop_pipe i_drain (
        .clk_i, .rst_ni, .start_i(drain_handoff),
        // never drop drain_read mid-request: a fault/IDLE retires the
        // pipe only once the outstanding FS-out read has completed.
        // count_i must be the handing-off batch's frag count on the
        // start_i cycle itself: drain_cnt_q is only latched <= dnf_q at
        // this same edge, so sampling it here would read the PREVIOUS
        // drain's count (0 on the first handoff -> i_drain sees
        // count_i==0 and jumps straight to Done, dropping every pixel).
        // dnf_q still holds the pending batch's count this cycle; once
        // registered drain_cnt_q carries it for the rest of the drain.
        .retire_i(drain_done || (st_q == S_FIN_BAD && !drain_read) ||
                  st_q == S_IDLE),
        .count_i(drain_handoff ? dnf_q : drain_cnt_q),
        .ca_valid_i(dr_q.ca_valid),
        .index_o(drain_index), .att_o(drain_att),
        .helper_i(fs_help_q[drain_bank_q][drain_index]),
        // the mp aperture is one-outstanding: the drain only requests
        // while no depth prefetch holds it.  dpipe_busy (registered
        // Request||Read) is used rather than the combinational
        // dpipe_req&&dpipe_read so this port_free has no comb path back
        // through dpipe_port_free_w->drain_req (UNOPTFLAT); the single
        // Idle-arm transient resolves through the mux's drain priority.
        // dpipe_busy ties to 0 when HasDepthPipe==0 (legacy no-op).
        .port_free_i(st_q != S_MPW && !dpipe_busy),
        .req_ready_i(mp_req_ready_i),
        .req_valid_o(drain_req), .reading_o(drain_read),
        .rsp_valid_i(mp_rsp_valid_i), .rsp_last_i(mp_rsp_i.last),
        .rsp_data_i(mp_rsp_i.rdata), .color_o(drain_color),
        .blend_en_i(drain_blend_en_w), .dst_hazard_i(drain_dst_hazard_w),
        .dst_hit_i(rcache_b_take_w), .dst_hit_data_i(rcache_b_data_w),
        .dst_req_o(drain_dst_req), .dst_rsp_o(drain_dst_rsp),
        .dst_hit_take_o(rcache_b_consume_w),
        .dst_data_o(drain_dst_data),
        .blend_s0_o(drain_blend_s0_w), .blend_s1_o(drain_blend_s1_w),
        .write_valid_o(drain_write), .write_ready_i(wc_pix_ready),
        .busy_o(drain_busy), .done_o(drain_done));
      // In-flight drain coordinate scoreboard: pushed once per FSO record
      // read (!drain_dst_req keeps 1:1 push/pop under RopBlendEn), popped
      // when its combiner write retires, cleared at draw boundaries.
      g6lc_apu_xy_scoreboard #(.Entries(4)) u_xy_sb (
        .clk_i, .rst_ni,
        .push_i(drain_req && !drain_dst_req && mp_req_ready_i),
        .pop_i(drain_write && wc_pix_ready),
        .clear_i(st_q inside {S_IDLE, S_FIN_BAD}),
        .push_x_i(dpx_w), .push_y_i(dpy_w),
        .push_tag_i(3'b0), .probe_tag_i(3'b0),
        .probe_x_i(px_q),   .probe_y_i(py_q),
        .hazard_o(xy_hazard_w), .full_o(), .empty_o(xy_sb_empty_w));
      // Write-side colour hazard for the blend dst read (RAW): a
      // drain_write accepted into the combiner can still be in flight on
      // rop_mp_* when a later same-coordinate dst read issues on mp_req_o.
      // u_xy_wr_sb tracks the (x,y) of every combiner-accepted colour
      // write and is bulk-cleared once the combiner reports fully drained
      // (or at draw boundaries), so only genuinely-overlapping reads
      // stall.  The !wr_push_w guard on the idle clear keeps a just-
      // accepted write from being dropped the same cycle the combiner
      // still reports idle — u_xy_sb prioritises clear over push, so the
      // clear must not fire concurrently with the push it would erase.
      wire wr_push_w  = drain_write && wc_pix_ready;
      wire wr_clear_w = (st_q inside {S_IDLE, S_FIN_BAD}) ||
                        (wc_idle_raw && !wr_push_w);
      // Keep-newest write scoreboard: on a push while full, pop the
      // oldest entry the same cycle so the table always holds the most
      // recent writes — exactly the ones still able to sit uncommitted
      // in the combiner.  Entries=64 covers the combiner's worst-case
      // in-flight window (collect+drain banks <=16 beats, <=2 merged
      // pixels/beat -> <=32 writes) with margin, so xy_wr_hazard_w is a
      // precise RAW check and no conservative full-table stall is needed.
      g6lc_apu_xy_scoreboard #(.Entries(64)) u_xy_wr_sb (
        .clk_i, .rst_ni,
        .push_i(wr_push_w), .pop_i(wr_push_w && xy_wr_full_w),
        .clear_i(wr_clear_w),
        // Key by 64-bit beat X-pair ({x[15:1],1'b0}) + attachment tag so a
        // DRAM dst-read miss never fetches an 8B beat whose companion pixel
        // still sits uncommitted in u_rop_wc (preserving u_tile_rcache fill
        // coherence).  Coherent rcache hits bypass dst_hazard_i in i_drain.
        .push_x_i({dpx_w[15:1], 1'b0}), .push_y_i(dpy_w),
        .push_tag_i(drain_att), .probe_tag_i(drain_att),
        .probe_x_i({dpx_w[15:1], 1'b0}), .probe_y_i(dpy_w),
        .hazard_o(xy_wr_hazard_w), .full_o(xy_wr_full_w), .empty_o());
      // RAW hazard for the blend dst read: stall only when the probed
      // fragment coordinate is itself among the still-recent writes.
      // (!wq_empty_w && !RopWcEn) covers a legacy non-combiner write path.
      assign drain_dst_hazard_w = xy_wr_hazard_w ||
                                  (!wq_empty_w && !RopWcEn);
    end else begin : g_no_drain
      assign drain_req = 1'b0;
      assign drain_read = 1'b0;
      assign drain_write = 1'b0;
      assign drain_busy = 1'b0;
      assign drain_done = 1'b0;
      assign drain_index = '0;
      assign drain_att = '0;
      assign drain_color = '0;
      assign drain_dst_req = 1'b0;
      assign drain_dst_rsp = 1'b0;
      assign rcache_b_consume_w = 1'b0;
      assign drain_blend_s0_w = 1'b0;
      assign drain_blend_s1_w = 1'b0;
      assign drain_dst_data = '0;
      assign drain_dst_hazard_w = 1'b0;
      assign drain_layer_q = '0;
      assign drain_v_q = 1'b0;
      assign drain_bank_q = 1'b0;
      assign drain_cnt_q = '0;
      assign xy_hazard_w = 1'b0;
      assign xy_wr_hazard_w = 1'b0;
      assign xy_wr_full_w = 1'b0;
      assign xy_sb_empty_w = 1'b1;
    end
    wire [5:0] pack_index = drain_write ? drain_index : r_q;
    // frag coordinate: the drain reads its OWN bank (drain_bank_q), the
    // normal ROP drain reads the pending bank (pend_bank_q).
    wire [15:0] fr_px = fsxy_q[drain_write ? drain_bank_q : pend_bank_q][pack_index][15:0];
    wire [15:0] fr_py = fsxy_q[drain_write ? drain_bank_q : pend_bank_q][pack_index][31:16];
    wire [31:0] ca_layer_off_w = f_mul8_sa(drain_write ? drain_layer_q : prim_layer_q[7:0],
                                           dr_q.ca[pack_at].layer_bytes);
    wire [31:0] da_layer_off_w = f_mul8_sa(prim_layer_q[7:0], dr_q.da.layer_bytes);
    wire [63:0] dz_da_addr_w   = {32'h0, dr_q.da.base + da_layer_off_w + f_mul13_sa(py_q[12:0], dpitch_w) +
                                  ((dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM) ? {15'h0, px_q, 1'b0} : {14'h0, px_q, 2'b0}) & ~32'd7)};
    wire [63:0] rop_da_addr_w  = {32'h0, dr_q.da.base + da_layer_off_w + f_mul13_sa(fr_py[12:0], dpitch_w) +
                                  ((dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM) ? {15'h0, fr_px, 1'b0} : {14'h0, fr_px, 2'b0}) & ~32'd7)};
    wire [63:0] rop_ca_addr_w  = {32'h0, dr_q.ca[pack_at].base + ca_layer_off_w + f_mul13_sa(fr_py[12:0], cpitch_w) +
                                  (f_x_bpp(fr_px, f_cbpp(dr_q.ca[pack_at].fmt)) & ~32'd7)};
    // Dedicated drain colour address for the blend dst read.  Unlike
    // rop_ca_addr_w (which follows pack_at/pend_bank outside Write) this
    // is pinned to the drain's own bank/layer/attachment and the current
    // drain fragment coordinate, so it stays valid and stable through the
    // whole Read->DstWait->DstRequest->DstRead->Write sequence.  Only a
    // UNORM8 attachment reaches it (ca_blend_ok_w), so f_cbpp is 4 and the
    // 8-byte alignment keeps the single-beat read on the pixel's beat.
    wire [31:0] dcpitch_w  = f_pitch2(dr_q.ca[drain_att].w,
                                      f_cbpp(dr_q.ca[drain_att].fmt));
    wire [31:0] dclayer_off_w = f_mul8_sa(drain_layer_q,
                                          dr_q.ca[drain_att].layer_bytes);
    wire [63:0] drain_ca_addr_w = {32'h0,
        dr_q.ca[drain_att].base + dclayer_off_w +
        f_mul13_sa(dpy_w[12:0], dcpitch_w) +
        (f_x_bpp(dpx_w, f_cbpp(dr_q.ca[drain_att].fmt)) & ~32'd7)};
    // ---- MSAA Stage C: per-sample depth addressing --------------------
    // Sample-planar layout (Stage A): within an array layer the samples
    // are contiguous planes, plane_bytes = layer_bytes >> samples
    // (layer_bytes already = count*plane_bytes).  Sample s of the pixel
    // under test sits plane_bytes*s past the single-sample address.
    wire [31:0] ms_plane_w  = dr_q.da.layer_bytes >> dr_q.da.samples;
    wire [63:0] ms_daddr_w  = dz_da_addr_w + f_mul2b(ms_plane_w, msaa_s_q);
    // depth value used by the per-sample compare: D16/D24 normalize
    // through fp_res_q, D32_SFLOAT is the raw f32 texel in dz_q.
    wire [31:0] ms_dval_w   = (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM) ||
                               dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))
                              ? fp_res_q : dz_q;
    // first / next covered sample for the S_MSD_* cursor.  msaa_cov_q is
    // the coverage latched at S_MSD0; ms_nx_w searches strictly past the
    // in-flight msaa_s_q, ms_first_w from index 0.
    wire [2:0]  ms_first_w  = f_mscov_nx(msaa_cov_w, 3'd0);
    wire [2:0]  ms_nx_w     = f_mscov_nx(msaa_cov_q, {1'b0, msaa_s_q} + 3'd1);
    // MSAA early-Z depth is taken when the draw is multisampled, has a
    // depth attachment, is not a helper/fs_late fragment, and does any
    // depth work (test or write).  stencil-only (no depth test/write)
    // keeps the single-sample S_F_W0 skip, matching S_DZ_* gating.
    wire        msaa_dpath  = (dr_q.msaa_samples > 3'd1) && dr_q.da_valid &&
                              !help_q && !dr_q.fs_late &&
                              (dr_q.depth_test || dr_q.depth_write);
    // ---- MSAA Stage D: per-sample colour addressing (shareable path) --
    // ca_plane_w = per-sample plane stride of the CURRENT colour
    // attachment (layer_bytes>>samples, same formula as depth).  The
    // sample s texel sits plane*s past the single-sample address; the
    // plane stride is >=64-aligned so rop_lane/rop_strb (px-derived byte
    // lanes) are unchanged per sample.
    wire [31:0] ca_plane_w  = dr_q.ca[at_q].layer_bytes >> dr_q.ca[at_q].samples;
    wire [63:0] ms_ca_addr_w = rop_ca_addr_w + f_mul2b(ca_plane_w, ms_c_s_q);
    // colour-eligible sample mask for the fragment under ROP drain:
    // fs_msaa_q already folds coverage (and early-Z depth-pass) — AND
    // the draw's sample_mask.  Read live; stable while r_q/pend_bank_q
    // hold for this fragment's attachment loop.
    wire [3:0]  ms_cmask_w  = fs_msaa_q[pend_bank_q][r_q] & dr_q.sample_mask[3:0];
    wire [2:0]  ms_cfirst_w = f_mscov_nx(ms_cmask_w, 3'd0);
    wire [2:0]  ms_cnxt_w   = f_mscov_nx(ms_cmask_w, {1'b0, ms_c_s_q} + 3'd1);
    // attachment extent for the scissor∩attachment clamp: the
    // lowest-index valid colour attachment, else the depth attachment,
    // else unclamped.  ca[0] is not guaranteed present — depth-only,
    // sparse-MRT and no-attachment draws all leave ca_valid[0]=0 — so
    // reading dr_q.ca[0].{w,h} unconditionally yields -1 and silently
    // drops every fragment.
    logic [15:0] att_w_w, att_h_w;
    logic        att_dim_v;
    always_comb begin
      att_dim_v = 1'b0;
      att_w_w   = 16'h0;
      att_h_w   = 16'h0;
      for (int i = 0; i < 8; i++)
        if (!att_dim_v && dr_q.ca_valid[i]) begin
          att_dim_v = 1'b1;
          att_w_w   = dr_q.ca[i].w;
          att_h_w   = dr_q.ca[i].h;
        end
      if (!att_dim_v && dr_q.da_valid) begin
        att_dim_v = 1'b1;
        att_w_w   = dr_q.da.w;
        att_h_w   = dr_q.da.h;
      end
      if (!att_dim_v) begin
        att_w_w = 16'hFFFF;
        att_h_w = 16'hFFFF;
      end
    end
    // scissor ∩ attachment clamp
    wire signed [31:0] slo_x = 32'({16'h0, act_sc_x});
    wire signed [31:0] slo_y = 32'({16'h0, act_sc_y});
    wire signed [31:0] shi_x = slo_x + 32'({16'h0, act_sc_w}) - 32'sd1;
    wire signed [31:0] shi_y = slo_y + 32'({16'h0, act_sc_h}) - 32'sd1;
    wire signed [31:0] whi_x = 32'({16'h0, att_w_w}) - 32'sd1;
    wire signed [31:0] whi_y = 32'({16'h0, att_h_w}) - 32'sd1;
    wire signed [31:0] cov_pad = (dr_q.conserv_mode == 2'd1) ? 32'sd1 : 32'sd0;
    wire signed [31:0] mxlo_x = (vlo_x - cov_pad) > slo_x ? (vlo_x - cov_pad) : slo_x;
    wire signed [31:0] mxhi_x = (vhi_x + cov_pad) < shi_x ? (vhi_x + cov_pad) : shi_x;
    wire signed [31:0] mxlo_y = (vlo_y - cov_pad) > slo_y ? (vlo_y - cov_pad) : slo_y;
    wire signed [31:0] mxhi_y = (vhi_y + cov_pad) < shi_y ? (vhi_y + cov_pad) : shi_y;
    wire signed [31:0] blo_x = mxlo_x < 0 ? 0 : mxlo_x;
    wire signed [31:0] blo_y = mxlo_y < 0 ? 0 : mxlo_y;
    wire signed [31:0] bhi_x = mxhi_x > whi_x ? whi_x : mxhi_x;
    wire signed [31:0] bhi_y = mxhi_y > whi_y ? whi_y : mxhi_y;
    wire              bbox_empty = bhi_x < blo_x || bhi_y < blo_y;
    // current attribute fields
    wire [7:0]  a_fmt = dr_q.attr[a_q].fmt;
    wire [3:0]  a_bnd = dr_q.attr[a_q].binding;
    wire [31:0] a_off = 32'({18'h0, dr_q.attr[a_q].offset});
    wire        attr_ok = dr_q.attr[a_q].valid && f_asz(a_fmt) != 5'd0;
    // gather-range bounds check (signed: a negative vertex index must
    // not wrap below the buffer base)
    wire        g_oob = $signed(caddr_q) < $signed(gbase_q) ||
                        caddr_q + {27'h0, csz_q} > gbase_q + gsize_q;
    // fragment pixel coordinates (fsxy widened to 16+16); the deferred
    // drain reads the pending batch's bank (pend_bank_q), not the bank
    // frag production is currently writing (wr_bank_q).
    // frag-in record base for the bank frag production is writing —
    // used by the four t_wq FSI record writes and by the wave launch.
    wire [31:0] fsi_wr_w = wr_bank_q ? fsi1_q : fsi_q;
    // ROP encode: comp c -> byte (sRGB LUT on rgb comps of sRGB
    // formats; linear elsewhere)
    function automatic logic [7:0] f_enc8(input logic [7:0] fmt,
                                          input logic [1:0] c,
                                          input logic [31:0] f);
      // T3 R8G8B8A8_UINT: the value is an integer (shader uvec4 output
      // or VkClearColorValue.uint32) — the attachment keeps its low 8
      // bits; no fp conversion, and no blend (integer formats carry no
      // COLOR_ATTACHMENT_BLEND, so blendEnable is invalid usage)
      if (fmt == 8'(APU_IMG_FMT_R8G8B8A8_UINT))
        return f[7:0];
      if (f_is_srgb(fmt) && c != 2'd3)
        return f_srgb_enc12(f_f32_u12(f));
      return f_f32_u8(f);
    endfunction
    // packed dst-byte position for comp c under the attachment's
    // channel order
    function automatic logic [1:0] f_cbyte(input logic [7:0] fmt,
                                           input logic [1:0] c);
      if (f_is_bgr(fmt))
        return (c == 2'd0) ? 2'd2 : (c == 2'd1) ? 2'd1
               : (c == 2'd2) ? 2'd0 : 2'd3;
      return c;
    endfunction
    // RP3 dst decode: the per-channel I2F operand and scale factor,
    // identical to the values the serial S_ROP_DI/S_ROP_DM states used.
    function automatic logic [31:0] f_dec_i2f(input logic [1:0] ch);
      logic [3:0] bpp;
      logic [2:0] lane;
      bpp  = f_cbpp(dr_q.ca[at_q].fmt);
      lane = 3'(f_x_bpp(fr_px, {4'h0, bpp}));
      if (bpp == 4'd1) begin
        // R8_UNORM: one byte per pixel at lane; absent G/B read 0 and
        // the synthesized alpha reads 255 (x1/255 = 1.0f)
        f_dec_i2f = (ch == 2'd0) ? {24'h0, mp_res_q[8*lane +: 8]}
                  : (ch == 2'd3) ? 32'd255
                  : 32'd0;
      end else if (bpp == 4'd2) begin
        // R8G8_UNORM: R at lane, G at lane+1; absent B reads 0, alpha 1.0
        f_dec_i2f = (ch == 2'd0) ? {24'h0, mp_res_q[8*lane +: 8]}
                  : (ch == 2'd1) ? {24'h0, mp_res_q[8*(lane + 3'd1) +: 8]}
                  : (ch == 2'd3) ? 32'd255
                  : 32'd0;
      end else begin
        f_dec_i2f = (f_is_srgb(dr_q.ca[at_q].fmt) && ch != 2'd3)
          ? {16'h0, APU_SRGB_TO_LIN[
              mp_res_q[32*fr_px[0] +
                       8*f_cbyte(dr_q.ca[at_q].fmt, ch) +: 8]]}
          : {24'h0, mp_res_q[32*fr_px[0] +
                            8*f_cbyte(dr_q.ca[at_q].fmt, ch) +: 8]};
      end
    endfunction
    function automatic logic [31:0] f_dec_scale(input logic [1:0] ch);
      f_dec_scale = (f_is_srgb(dr_q.ca[at_q].fmt) && ch != 2'd3)
                  ? 32'h37800080                    // *1/65535
                  : 32'h3B808081;                   // *1/255
    endfunction
    // Wave-33 33A: a single-sample no-blend/no-logic-op write that
    // RopFastEn completes inline at S_ROP_R2 feeds the would-be res_q
    // value through this 128-bit select so the shared encode/pack below
    // emits identical rop_data/rop_strb — one mux, zero extra
    // UNORM/SRGB/FP16 conversion hardware.  r2_wr_fold_w is also the
    // gen_stat pixel-count term (the write never enters S_ROP_WR).
    wire        r2_wr_fold_w;
    wire [3:0][31:0] rop_src_w;
    wire [7:0] rop_b0 = f_enc8(dr_q.ca[pack_at].fmt, 2'd0, rop_src_w[0]);
    wire [7:0] rop_b1 = f_enc8(dr_q.ca[pack_at].fmt, 2'd1, rop_src_w[1]);
    wire [7:0] rop_b2 = f_enc8(dr_q.ca[pack_at].fmt, 2'd2, rop_src_w[2]);
    // alphaToOne replaces output alpha with 1.0f before format encode
    wire [7:0] rop_b3 = f_enc8(dr_q.ca[pack_at].fmt, 2'd3,
                               dr_q.alpha_to_one ? 32'h3F800000 : rop_src_w[3]);
    // sub-word pixels replicate their bytes across the 32-bit write
    // half so whichever 8 B lanes the strobes enable carry the pixel
    wire [31:0] rop_pix = f_is_raw32(dr_q.ca[pack_at].fmt)
        ? rop_src_w[0]
        : f_cbpp(dr_q.ca[pack_at].fmt) == 4'd1
        ? {4{rop_b0}}
        : f_cbpp(dr_q.ca[pack_at].fmt) == 4'd2
        ? {2{rop_b1, rop_b0}}
        : f_is_bgr(dr_q.ca[pack_at].fmt)
        ? {rop_b3, rop_b0, rop_b1, rop_b2}
        : {rop_b3, rop_b2, rop_b1, rop_b0};
    // RGBA16F (bpp 8): the pixel is a whole 8 B beat — four fp16
    // channels, little-endian R,G,B,A.  f_f32_f16 converts each
    // interpolated f32 channel (no UNORM scale, no clamp — raw float
    // store, inf on overflow).
    wire [63:0] rop_pix64 = {f_f32_f16(rop_src_w[3]), f_f32_f16(rop_src_w[2]),
                             f_f32_f16(rop_src_w[1]), f_f32_f16(rop_src_w[0])};
    // VkLogicOp on the encoded attachment bytes.  Blend is not used.
    function automatic logic [7:0] f_lop(input logic [3:0] op,
                                         input logic [7:0] s,
                                         input logic [7:0] d);
      case (op)
        4'd0:  f_lop = 8'h00;
        4'd1:  f_lop = s & d;
        4'd2:  f_lop = s & ~d;
        4'd3:  f_lop = s;
        4'd4:  f_lop = ~s & d;
        4'd5:  f_lop = d;
        4'd6:  f_lop = s ^ d;
        4'd7:  f_lop = s | d;
        4'd8:  f_lop = ~(s | d);
        4'd9:  f_lop = ~(s ^ d);
        4'd10: f_lop = ~d;
        4'd11: f_lop = s | ~d;
        4'd12: f_lop = ~s;
        4'd13: f_lop = ~s | d;
        4'd14: f_lop = ~(s & d);
        default: f_lop = 8'hFF;
      endcase
    endfunction
    logic [31:0] lop_pix_q;
    // byte strobes for the pixel under the ROP cursor.  colorWriteMask
    // names logical channels (R,G,B,A); f_cbyte gives each channel's
    // byte in the attachment's order, so BGRA swaps the R and B strobes.
    wire [3:0] rop_msk = f_is_raw32(dr_q.ca[pack_at].fmt)
        ? {4{dr_q.blend[pack_at].mask[0]}}
        : f_is_bgr(dr_q.ca[pack_at].fmt)
        ? {dr_q.blend[pack_at].mask[3], dr_q.blend[pack_at].mask[0],
           dr_q.blend[pack_at].mask[1], dr_q.blend[pack_at].mask[2]}
        : dr_q.blend[pack_at].mask;
    // rop_pmask: per-byte-lane write mask inside the pixel, in
    // attachment byte order.  For the sub-word formats only the
    // existing components' mask bits apply — R8 keeps mask[0], RG8
    // keeps mask[1:0]; B/A bits name components the format lacks.
    // RGBA16F channels are fp16 pairs: mask bit c enables both bytes
    // of channel c (the pixel is the whole beat, lane is always 0).
    wire [7:0] rop_pmask_raw = f_cbpp(dr_q.ca[pack_at].fmt) == 4'd1
        ? {7'h0, dr_q.blend[pack_at].mask[0]}
        : f_cbpp(dr_q.ca[pack_at].fmt) == 4'd2
        ? {6'h0, dr_q.blend[pack_at].mask[1:0]}
        : f_cbpp(dr_q.ca[pack_at].fmt) == 4'd8
        ? {dr_q.blend[pack_at].mask[3], dr_q.blend[pack_at].mask[3],
           dr_q.blend[pack_at].mask[2], dr_q.blend[pack_at].mask[2],
           dr_q.blend[pack_at].mask[1], dr_q.blend[pack_at].mask[1],
           dr_q.blend[pack_at].mask[0], dr_q.blend[pack_at].mask[0]}
        : {4'h0, rop_msk};
    // VK_EXT_color_write_enable: cwe_disable[pack_at]=1 gates all color byte writes to zero
    wire [7:0] rop_pmask = dr_q.cwe_disable[pack_at] ? 8'h00 : rop_pmask_raw;
    // byte lane of the pixel inside its 8 B write word: (x*bpp) mod 8
    wire [2:0] rop_lane =
        3'(f_x_bpp(fr_px, {4'h0, f_cbpp(dr_q.ca[pack_at].fmt)}));
    wire [7:0] rop_strb = ({1'b0, rop_pmask} << rop_lane);
    // VkLogicOp (1B/2B/4B integer and linear UNORM attachments)
    wire lop_on_w = dr_q.logic_op_en && !f_is_srgb(dr_q.ca[pack_at].fmt) &&
                    dr_q.ca[pack_at].fmt != 8'(APU_IMG_FMT_R32_SFLOAT) &&
                    (f_cbpp(dr_q.ca[pack_at].fmt) <= 4'd4);
    // Wave-33 33A fold predicate: at S_ROP_R2 the no-blend/no-logic-op
    // single-sample write completes inline when RopFastEn has a write-queue
    // slot — skips the S_ROP_WR visit.  Mirrors the S_ROP_R2 arm guards
    // (!lop_on_w, !blend.en || logic_op_en) plus msaa<=1 and wq_ok.
    assign r2_wr_fold_w = RopFastEn && (st_q == S_ROP_R2) && !lop_on_w &&
                          (!dr_q.blend[at_q].en || dr_q.logic_op_en) &&
                          (dr_q.msaa_samples <= 3'd1) && wq_ok;
    // Would-be res_q one cycle early — identical to the S_ROP_R2
    // assignment {mp_res_q[63:32], mp_res_q[31:0], src_q[1], src_q[0]}.
    assign rop_src_w = drain_write ? drain_color : (st_q == S_ROP_R2) ? {mp_res_q[63:32], mp_res_q[31:0],
                                      src_q[1], src_q[0]} : res_q;
    // alpha-to-coverage mask computed one cycle early (== ms_a2c_q's
    // next value); f_a2c returns 4'hF for msaa<=1 so the write gate is
    // always open in the fold, matching S_ROP_WR.
    wire [3:0] a2c_r2_w = dr_q.alpha_to_cov
        ? f_a2c(mp_res_q[63:32], dr_q.msaa_samples) : 4'hF;
    // 64-bit write-beat data: RGBA16F is the beat itself; every other
    // format replicates its 32-bit pixel (or logic-op result) so the
    // enabled byte lanes all carry the pixel.
    wire [63:0] rop_data = f_cbpp(dr_q.ca[pack_at].fmt) == 4'd8
        ? rop_pix64 : {2{lop_on_w ? lop_pix_q : rop_pix}};
    // Window depth clamp (Vulkan 1.0 + depthClampZeroOne + EXT_depth_clamp_control).
    function automatic logic [31:0] f_zcl(input logic [31:0] z);
      logic [31:0] lo, hi, v_lo, v_hi;
      v_lo = f_f32_lt(act_vp_w.maxz, act_vp_w.minz) ? act_vp_w.maxz : act_vp_w.minz;
      v_hi = f_f32_lt(act_vp_w.maxz, act_vp_w.minz) ? act_vp_w.minz : act_vp_w.maxz;
      if (dr_q.depth_clamp_zero_one) begin
        lo = 32'h0;
        hi = 32'h3F800000;
      end else if (dr_q.depth_clamp_range_en) begin
        lo = dr_q.depth_clamp_min;
        hi = dr_q.depth_clamp_max;
      end else if (dr_q.depth_clamp) begin
        lo = v_lo;
        hi = v_hi;
      end else begin
        lo = 32'h0;
        hi = 32'h3F800000;
      end
      if (f_f32_lt(z, lo)) f_zcl = lo;
      else if (f_f32_lt(hi, z)) f_zcl = hi;
      else f_zcl = z;
    endfunction
    wire [31:0] zc_w = f_zcl(fz_q);
    wire [31:0] lzc_w = f_zcl(lz_q);

    // ---- FP10-B tile_buf track/anchor/commit/HiZ view --------------------
    // The early-Z depth path tracks px_q/py_q/zc_w; the deferred ROP
    // (fs_late) depth write tracks fr_px/fr_py/lzc_w.  [15:4] of the
    // absolute pixel coord is the 16x16 tile index, [3:0] the in-tile
    // coord, [3:2] the 4x4 HiZ quad.  clear_depth_i is +Inf so
    // ordered_z(clr_d_q)==0 and hiz_reject_o can never fire on a quad
    // that has not been fully written this tile.
    wire tb_early_w = (st_q == S_DZ_RD) || (st_q == S_DZ_WR);
    wire tb_rop_w   = (st_q == S_ROP_LWR);
    wire [11:0] tb_atx_w = tb_rop_w ? fr_px[15:4] : px_q[15:4];
    wire [11:0] tb_aty_w = tb_rop_w ? fr_py[15:4] : py_q[15:4];
    wire        tb_match_w  = ({tb_aty_w, tb_atx_w} == {tb_ty_q, tb_tx_q});
    wire        tb_anchor_w = TileBufEn && (tb_early_w || tb_rop_w) &&
                              (!tb_valid_q || !tb_match_w);
    wire        tb_clear_w  = TileBufEn &&
                              ((st_q == S_IDLE && work_valid_i) ||
                               tb_anchor_w);
    // Depth-write commit into the tile buffer: the early-Z path commits
    // one pixel per S_DZ_WR/wq_ok beat (zc_w is the D32_SFLOAT word written
    // to apmem); the ROP path commits one per S_ROP_LWR issue (lzc_w).
    // Single-sample D32_SFLOAT only.  On a tile_clear cycle dep_we is
    // suppressed — that pixel stays un-recorded, which only delays
    // hiz_full (conservative), never causes a false cull.
    wire tb_commit_early = (st_q == S_DZ_WR) && wq_ok;
    wire tb_commit_rop   = (st_q == S_ROP_LWR);
    wire tb_commit_w     = TileBufEn && (tb_commit_early || tb_commit_rop) &&
                           tb_valid_q && tb_match_w &&
                           (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT)) &&
                           (dr_q.msaa_samples <= 3'd1) &&
                           !tb_clear_w;
    wire [3:0]  tb_px_w  = tb_rop_w ? fr_px[3:0] : px_q[3:0];
    wire [3:0]  tb_py_w  = tb_rop_w ? fr_py[3:0] : py_q[3:0];
    wire [31:0] tb_pz_w  = tb_rop_w ? lzc_w : zc_w;
    wire        tb_hiz_rej_w;
    // Vulkan-legal HiZ reject: single-sample D32_SFLOAT with no stencil or
    // depth-bounds side effects, and a LESS/LEQUAL compare whose pass
    // condition the per-quad max bound can decide before the DRAM read.
    wire hiz_can_rej_w = TileBufEn && tb_valid_q && tb_match_w &&
                         (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT)) &&
                         (dr_q.msaa_samples <= 3'd1) &&
                         !dr_q.stencil_en && !dr_q.depth_bounds_en &&
                         (dr_q.depth_op == 3'd1 || dr_q.depth_op == 3'd3) &&
                         tb_hiz_rej_w;

    // per-sample compare helpers (meaningful only inside S_MSD_C, where
    // stn_q/std_q/dz_q/fp_res_q hold the in-flight sample's values):
    //   ms_st_act  - stencil ops apply (stencil_en on a D24S8 attachment)
    //   ms_st_fail - this sample's stencil compare fails
    //   ms_dcmp    - this sample's depth passes (auto-pass w/o depth_test)
    wire        ms_st_act   = dr_q.stencil_en &&
                              (dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT));
    wire        ms_st_fail  = !f_scmp(st_cmp_w, stn_q, st_ref_w, st_cmask_w);
    wire        ms_dcmp     = !dr_q.depth_test ||
                              f_dcmp(dr_q.depth_op, zc_w, ms_dval_w);
    // blend-state field selects for the comp under the blend cursor
    wire [4:0] bsf_w = (c_q[1:0] == 2'd3) ? dr_q.blend[at_q].src_a
                                        : dr_q.blend[at_q].src_c;
    wire [4:0] bdf_w = (c_q[1:0] == 2'd3) ? dr_q.blend[at_q].dst_a
                                        : dr_q.blend[at_q].dst_c;
    wire [2:0] bop_w = (c_q[1:0] == 2'd3) ? dr_q.blend[at_q].op_a
                                        : dr_q.blend[at_q].op_c;

    assign busy_o = st_q != S_IDLE;
    // R3: publish the record/clip carve base + valid for apmem's
    // tc_sram fast-path (vsi_q is the lowest OFF_* buffer).
    assign scratch_base_o   = vsi_q;
    assign scratch_valid_o  = scr_ok_q;
    // Wave-7 front-end broadcast: only PipeId==0 of a multi-pipe cluster
    // drives the shared-vertex outputs; every pipe (incl. PipeId==0)
    // drives its own barrier-done strobe.  All constant-0/dead when
    // PipeCount<=1.
    assign fe_bat_valid_o = fe_prod_w ? fe_bv_q : 1'b0;
    assign fe_vso_base_o  = fe_prod_w ? vso_q  : '0;
    assign fe_brk_o       = fe_prod_w ? {1'b0, brk_q} : '0;
    assign fe_nv_o        = fe_prod_w ? nv_q   : 6'd0;
    assign fe_fault_o     = fe_prod_w ? fe_fl_q : 1'b0;
    assign fe_discard_o   = fe_prod_w ? fe_dc_q : 1'b0;
    assign fe_bat_done_o  = (PipeCount > 1) ? (st_q == S_BATSYNC) : 1'b0;
    assign fe_need_bat_o  = fe_peer_w ? ((st_q == S_FE_WAIT) && !fe_rdy_q) : 1'b0;
    // ---- Wave-10B post-setup triangle broadcast -------------------------
    // Descriptor snapshot of every register S_PR_VF/S_SCAN read that setup
    // produced.  Only meaningful while Pipe0 is in S_PR_PUSH (fe_prim_vld_o);
    // peers leave their own fe_prim_o undriven ('0) — the cluster only
    // consumes pipe 0's.
    wire apu_fe_prim_t prim_desc_w;
    assign prim_desc_w = '{
      eob:       push_eob_q,
      front:     front_q,   vsw: vsw_q,   clip: clip_q,
      cfan:      cfan_q,    cpn: cpn_q,
      p:         p_q,       base: base_q,
      prim_layer: prim_layer_q, prim_vp: prim_vp_q,
      bx0: bx0_q, bx1: bx1_q, by0: by0_q, by1: by1_q,
      shf: shf_q, tl: tl_q,
      rcpa: rcpa_q, clp: clp_q,
      area: area_q,
      vxi0: vxi_q[0], vxi1: vxi_q[1], vxi2: vxi_q[2],
      vyi0: vyi_q[0], vyi1: vyi_q[1], vyi2: vyi_q[2],
      vz0: vz_q[0], vz1: vz_q[1], vz2: vz_q[2],
      vrw0: vrw_q[0], vrw1: vrw_q[1], vrw2: vrw_q[2],
      ex0: ex_q[0], ex1: ex_q[1], ex2: ex_q[2],
      ey0: ey_q[0], ey1: ey_q[1], ey2: ey_q[2],
      edx0: edx_q[0], edx1: edx_q[1], edx2: edx_q[2],
      edy0: edy_q[0], edy1: edy_q[1], edy2: edy_q[2]
    };
    assign fe_tri_bcast_o = bcast0_w;
    assign fe_prim_vld_o  = (fe_prod_w && st_q == S_PR_PUSH);
    assign fe_prim_o      = prim_desc_w;
    assign fe_prim_mask_o = push_eob_q ? all_peer_mask_w : peer_mask_w;
    assign fe_prim_pop_o  = (fe_peer_w && st_q == S_PR_WAIT &&
                             fe_prim_avail_i);
    // fe_clp_rd_o is high from the pop cycle (comb term covers the gap
    // before clp_rd_q registers) until the peer's clip varying fetch ends.
    assign fe_clp_rd_o    = fe_peer_w ?
                            (clp_rd_q | (fe_prim_pop_o & fe_prim_i.clip))
                          : 1'b0;
    // ---- Wave-35 QSTAT (no extra gating needed) --------------------------
    // ia_vtx/ia_prim stay counted on PipeId==0 exactly as before, and the
    // GeomFeEn reach-pattern keeps the totals exact with ZERO changes:
    //   * i_geom_fe (PipeId==0, GeomFeOnly) front-ends EVERY draw, so it
    //     reaches S_VS_ISS on all draws -> counts ia_vtx once.  It reaches
    //     S_PR_W (assembly) ONLY on broadcastable draws -> counts ia_prim
    //     there; on non-broadcastable it skips assembly at S_PR_I0.
    //   * pixel pipe 0 (PipeId==0, PixBeMode) consumes the broadcast: on
    //     broadcastable draws it pops descriptors (S_PR_WAIT->S_PR_VF,
    //     never S_VS_ISS/S_PR_W); on non-broadcastable it assembles on the
    //     shared vso and reaches S_PR_W -> counts ia_prim there.
    //   * pixel pipes p>0 have PipeId>0 -> never count.
    // Net: every draw's ia_vtx/ia_prim is counted exactly once, matching
    // the legacy PipeId==0 totals bit-for-bit.
    st_e st_cls_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) st_cls_q <= S_IDLE;
      else         st_cls_q <= st_q;
    end
    if (PerfCountersEn) begin : gen_stat
      logic [31:0] n_busy_q, n_prim_q, n_pix_q;
      logic [31:0] q_vtx_q, q_fs_q, q_occ_q;
      logic        in_wr_q, in_vsi_q;
      logic        q_fs_inc_q, q_occ_inc_q, q_vtx_go_q;
      logic [5:0]  q_vtx_inc_q;
      wire q_fs_hit_w = frag_done_fire_w;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          n_busy_q <= '0; n_prim_q <= '0; n_pix_q <= '0;
          q_vtx_q <= '0; q_fs_q <= '0; q_occ_q <= '0;
          in_wr_q <= 1'b0; in_vsi_q <= 1'b0;
          q_fs_inc_q <= 1'b0; q_occ_inc_q <= 1'b0;
          q_vtx_inc_q <= '0; q_vtx_go_q <= 1'b0;
        end else begin
          in_wr_q     <= (st_q == S_ROP_WR);
          in_vsi_q    <= (st_q == S_VS_ISS);
          q_fs_inc_q  <= q_fs_hit_w;
          q_occ_inc_q <= q_fs_hit_w && !help_q;
          q_vtx_go_q  <= (PipeId == 0) && (st_q == S_VS_ISS) && !in_vsi_q;
          q_vtx_inc_q <= reuse_en ? mi_q : nv_q;
          if (st_cls_q != S_IDLE) n_busy_q <= n_busy_q + 32'd1;
          if (PipeId == 0 && st_q == S_PR_W && !clip_q)
            n_prim_q <= n_prim_q + 32'd1;
          if ((st_q == S_ROP_WR && !in_wr_q) || r2_wr_fold_w ||
              (drain_write && wc_pix_ready))
            n_pix_q <= n_pix_q + 32'd1;
          if (q_vtx_go_q) q_vtx_q <= q_vtx_q + {26'h0, q_vtx_inc_q};
          if (q_fs_inc_q)  q_fs_q  <= q_fs_q + 32'd1;
          if (q_occ_inc_q) q_occ_q <= q_occ_q + 32'd1;
        end
      end
      assign stat_o = {n_pix_q, n_prim_q, n_busy_q};
      // {fs_inv, occ, ia_prim, ia_vtx}; VS-invocations reuse ia_vtx
      assign qry_stat_o = {q_fs_q, q_occ_q, n_prim_q, q_vtx_q};
    end else begin : gen_nostat
      assign stat_o = '0;
      assign qry_stat_o = '0;
    end
    // ---- FP0 cycle classes (performance-area-scalability.md §9.3) -------
    // PerfClassEn: one busy-cycle counter per frame stage, read
    // hierarchically by the benches (no port; 0 = no cells).  The shared
    // sequencer states (S_MPW, S_FPS, S_FPW) are charged to the class of
    // the state that entered them and are also counted on their own
    // axis: memory-wait cycles, accepted memory requests, float-unit
    // wait cycles, accepted float-unit jobs.  The classes partition
    // busy time: their sum equals stat_o's busy count.
    if (PerfClassEn) begin : gen_cls
      localparam int unsigned NCLS = 11;
      typedef enum logic [3:0] {
        CL_CTL, CL_CLEAR, CL_GATHER, CL_VSWAIT, CL_SETUP, CL_CLIP,
        CL_SCAN, CL_INTERP, CL_DEPTH, CL_FSWAIT, CL_MERGE
      } cls_e;
      function automatic cls_e f_cls(input st_e s);
        if (s inside {S_CLR_X, S_CLR_N, S_CLR_Y, S_CLR_YSKIP, S_CLR_B, S_CLR_BW})
          return CL_CLEAR;
        if (s inside {S_GA_ISET, S_GA_IBX, S_GA_IBXB, S_GA_ATTR, S_GA_RD, S_GA_CVT0, S_GA_CVT, S_GA_CVT_F16,
                      S_GA_U8I, S_GA_U8M, S_GA_U8S, S_GA_U8SB, S_GA_W0, S_GA_W1,
                      S_GA_S8A, S_GA_S8B,
                      S_VT_TAG, S_VT_HIT, S_VT_CP, S_VT_MISS,
                      S_VT_F0}) return CL_GATHER;
        if (s inside {S_VS_ISS, S_VS_WAIT, S_POST_VS}) return CL_VSWAIT;
        if (s inside {S_PR_I0, S_PR_I0A, S_PR_I0W, S_PR_I0B, S_PR_I1, S_PR_I2, S_PR_W,
                      S_T0R, S_T1R, S_T2R,
                      S_T0X, S_T0Y, S_T0Z, S_T1X, S_T1Y, S_T1Z,
                      S_T2X, S_T2Y, S_T2Z,
                      S_T0SA, S_T0SF, S_T0SM, S_T0SC, S_T0YA, S_T0YF,
                      S_T0YM, S_T0YC, S_T0ZF,
                      S_T1SA, S_T1SF, S_T1SM, S_T1SC, S_T1YA, S_T1YF,
                      S_T1YM, S_T1YC, S_T1ZF,
                      S_T2SA, S_T2SF, S_T2SM, S_T2SC, S_T2YA, S_T2YF,
                      S_T2YM, S_T2YC, S_T2ZF,
                      S_TVP_A, S_TVP,
                      S_PR_AREA, S_PR_SHF, S_PR_BBX, S_PR_RCI, S_PR_RCD, S_PR_RCD2,
                      S_PR_VF, S_PR_VF2, S_PR_VB,
                      S_LN_VF, S_LN_VF2, S_LN_VF3, S_LN_INIT, S_LN_INIT2,
                      S_TESS_GO, S_TESS_RUN, S_GS_GO, S_GS_RUN, S_GS_END,
                      S_VT_SC, S_VT_FL})
          return CL_SETUP;
        if (s inside {S_OC_G1, S_OC_G2, S_OC_G3, S_OC, S_OCB,
                      S_CP_RP0, S_CP_RP1, S_CP_RP2, S_CP_DD, S_CP_DG,
                      S_CP_EDGE, S_CP_ENX, S_CP_IT0, S_CP_IT1, S_CP_IT2,
                      S_CP_ILP, S_CP_IR0, S_CP_IR1, S_CP_IR2, S_CP_IR3,
                      S_CP_IS, S_CP_IF, S_CP_IW2, S_CP_IW3, S_CP_IW4,
                      S_CP_CB0, S_CP_CB1, S_CP_CBL, S_CP_CBR, S_CP_CBQ,
                      S_CP_CBW, S_CP_PDN, S_CP_PDNB,
                      S_LC_D0, S_LC_DG, S_LC_DD, S_LC_T0, S_LC_T0B, S_LC_T1,
                      S_LC_TL, S_LC_C0, S_LC_C1, S_LC_C2, S_LC_N})
          return CL_CLIP;
        if (s inside {S_SCAN, S_SCAN_WRAP, S_SCAN_XWRAP, S_SCAN_XSKIP, S_SCAN_YSKIP, S_LN_PIX0, S_LN_PIX, S_LN_STEP, S_LN_BSTEP}) return CL_SCAN;
        if (s inside {S_F_LE0, S_F_LE1, S_F_LE2, S_F_L0, S_F_L1, S_F_L2,
                      S_F_P0, S_F_P1, S_F_P2, S_F_S0, S_F_S1, S_F_RD,
                      S_F_Z1, S_F_Z2, S_F_Z3,
                      S_F_PXI, S_F_PXI2, S_F_PXM, S_F_PYI, S_F_PYM, S_F_PY2, S_F_PY3,
                      S_F_W0, S_F_W1, S_F_LSET,
                      S_F_WB0, S_F_WB1, S_F_WB2, S_F_WB3, S_F_WB4,
                      S_F_WB5,
                      S_F_V0, S_F_V1, S_F_V2, S_F_VS, S_F_VN,
                      S_F_VW0, S_F_VW1, S_F_LNEXT}) return CL_INTERP;
        if (s inside {S_DZ_RD, S_DZ_DI, S_DZ_DM, S_DZ_C2, S_DZ_C2A, S_DZ_C2B, S_DZ_WR,
                      S_MSD0, S_MSD_RD, S_MSD_DI, S_MSD_DM, S_MSD_C, S_MSD_CB,
                      S_MSD_WR, S_MSD_NX, S_MSD_DONE,
                      S_DB0, S_DBCR, S_DB1, S_DB1B, S_DB2,
                      S_DS0, S_DS1, S_DS1B, S_DS2, S_DS2B, S_DS3, S_DS4, S_DS5, S_DS6,
                      S_ROP_F8, S_ROP_LRD, S_ROP_LDI, S_ROP_LDM,
                      S_ROP_LC0, S_ROP_LC1, S_ROP_LC, S_ROP_LWR}) return CL_DEPTH;
        if (s inside {S_FLUSH, S_FLUSH_FQ, S_FS_WAIT, S_FS_OK, S_DGATE}) return CL_FSWAIT;
        if (s inside {S_ROP_R0, S_ROP_R1, S_ROP_R2, S_ROP_D1, S_ROP_D2,
                      S_ROP_DI, S_ROP_DM, S_ROP_DS,
                      S_BL_SAT, S_BL_MM, S_BL_MMB, S_BL_F1, S_BL_F10, S_BL_F1A, S_BL_F1B, S_BL_F1B0, S_BL_F1C,
                      S_BL_F2B, S_BL_M2, S_BL_OP, S_BL_ST,
                      S_ROP_WR, S_ROP_NX, S_ROP_LOP, S_ROP_RB,
                      S_ROP_WI, S_ROP_WS, S_ROP_BN}) return CL_MERGE;
        return CL_CTL;
      endfunction
      cls_e                  cls_q, cls_w;
      logic [2:0]            fpn_inc_q;
      logic                  fpn_nz_q;
      logic [NCLS-1:0][31:0] cyc_q;
      logic [31:0]           mpw_q, mpn_q, fpw_q, fpn_q;
      logic [31:0]           dvw_q, wqw_q;
      assign cls_w = (st_cls_q inside {S_MPW, S_FPS, S_FPW}) ? cls_q
                                                             : f_cls(st_cls_q);
      wire [5:0] fpn_ev_w = {(!fma_stall_w && cv_iv && cv_ir), (dq_iv && dq_ir),
                             fma_fire_w};
      for (genvar gc = 0; gc < NCLS; gc++) begin : g_cyc_row
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) cyc_q[gc] <= '0;
          else if ((st_cls_q != S_IDLE) && (cls_w == cls_e'(gc)))
            cyc_q[gc] <= cyc_q[gc] + 32'd1;
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          cls_q <= CL_CTL; fpn_inc_q <= '0; fpn_nz_q <= 1'b0;
          mpw_q <= '0; mpn_q <= '0; fpw_q <= '0; fpn_q <= '0;
          dvw_q <= '0; wqw_q <= '0;
        end else begin
          cls_q      <= cls_w;
          fpn_inc_q  <= 3'($countones(fpn_ev_w));
          fpn_nz_q   <= (|fpn_ev_w);
          if (st_cls_q == S_MPW) mpw_q <= mpw_q + 32'd1;
          if (mp_req_valid_o && mp_req_ready_i) mpn_q <= mpn_q + 32'd1;
          if (st_cls_q inside {S_FPS, S_FPW}) fpw_q <= fpw_q + 32'd1;
          if (fpn_nz_q) fpn_q <= fpn_q + {29'd0, fpn_inc_q};
          if (st_cls_q == S_F_LE0 && ik_q >= 5'd14) dvw_q <= dvw_q + 32'd1;
          if (st_cls_q inside {S_F_VW0, S_F_VW1} && !wq_ok)
            wqw_q <= wqw_q + 32'd1;
        end
      end
    end
    // ---- FP10-C RopFastEn: active-attachment priority skip -------------
    // f_first_ca returns the lowest set attachment index in mask[7:0]
    // (4'd8 when none); f_next_ca returns the lowest set index strictly
    // above cur (4'd8 when none).  Loop-free priority encoders — slang
    // cannot statically unroll a data-dependent for-bound.
    function automatic logic [3:0] f_first_ca(input logic [7:0] m);
      if      (m[0]) f_first_ca = 4'd0;
      else if (m[1]) f_first_ca = 4'd1;
      else if (m[2]) f_first_ca = 4'd2;
      else if (m[3]) f_first_ca = 4'd3;
      else if (m[4]) f_first_ca = 4'd4;
      else if (m[5]) f_first_ca = 4'd5;
      else if (m[6]) f_first_ca = 4'd6;
      else if (m[7]) f_first_ca = 4'd7;
      else           f_first_ca = 4'd8;
    endfunction
    function automatic logic [3:0] f_next_ca(input logic [7:0] m,
                                             input logic [2:0] cur);
      // mask off attachments 0..cur (shift is 4-bit so cur==7 -> <<8 -> 0),
      // then take the lowest remaining set bit.
      f_next_ca = f_first_ca(m & (8'hFF << (cur + 4'd1)));
    endfunction
    // Gated next/first attachment + done/step wires.  When RopFastEn==0
    // the parameter folds the ternaries so ca_fst_w==0, ca_done_w==
    // (at_q==7) and ca_step_w==at_q+1 — bit-identical to the legacy
    // sequential at_q walk, and the priority encoders synthesize away.
    wire [3:0] ca_fst_w  = RopFastEn ? f_first_ca(dr_q.ca_valid) : 4'd0;
    wire [3:0] ca_nxt_w  = RopFastEn ? f_next_ca(dr_q.ca_valid, at_q) : 4'd0;
    wire       ca_done_w = RopFastEn ? (ca_nxt_w == 4'd8) : (at_q == 3'd7);
    wire [2:0] ca_step_w = RopFastEn ? ca_nxt_w[2:0] : (at_q + 3'd1);
    // Wave5 (RopFastEn): when S_ROP_WR's fused advance lands on a
    // (frag,attachment) that S_ROP_R0 would immediately turn into an
    // S_ROP_RB colour read, the read is launched here instead — saving
    // the whole S_ROP_R0 evaluation cycle.  nxt_* recompute exactly the
    // cursor values the advance assigns, so the launched read is
    // identical to the one R0 would have issued.
    wire [5:0] nxt_r_w  = ca_done_w ? (r_q + 6'd1) : r_q;
    // 6-bit wrap keeps the index inside fs_help_q[..][FSB=64] even at
    // r_q==63 (the value is only consumed under the r_q+2<dnf_q guard).
    wire [5:0] r_p1_w   = r_q + 6'd1;
    wire [2:0] nxt_at_w = ca_done_w ? ca_fst_w[2:0] : ca_step_w;
    wire       nxt_lz_w = ca_done_w ? 1'b0 : lzdone_q;
    // mirrors S_ROP_R0's fall-through-to-read guards for the NEXT
    // cursor: not a helper frag, not a pending late-Z, attachments
    // exist and the target one is present.
    wire nxt_can_rb_w = !fs_help_q[pend_bank_q][nxt_r_w] &&
                        !(dr_q.fs_late && !nxt_lz_w) &&
                        (dr_q.ca_valid != 8'h0) &&
                        dr_q.ca_valid[nxt_at_w];
    // Wave-33 33B: mirrors nxt_can_rb_w for the S_ROP_R0 helper-skip —
    // after skipping frag r_q the cursor lands on (r_p1_w, ca_fst_w[2:0],
    // lzdone=0), and when that fragment is a plain colour read its
    // S_ROP_RB burst can be launched immediately instead of spending a
    // cycle re-evaluating S_ROP_R0.  lzdone_next is 0 so the late-Z
    // guard reduces to !dr_q.fs_late.
    wire hp1_can_rb_w = RopFastEn &&
                        !fs_help_q[pend_bank_q][r_p1_w] &&
                        !dr_q.fs_late &&
                        (dr_q.ca_valid != 8'h0) &&
                        dr_q.ca_valid[ca_fst_w[2:0]];
    assign work_ready_o = st_q == S_IDLE;
    // RP4: the port serves the write-behind queue head whenever one
    // is valid — queue writes always take priority over the S_MPW
    // request, which only reaches the port once the queue is empty.
    // Queue entries are writes only, so we is constant 1 on that arm.
    // FP3: S_CLR_B owns the port for the clear burst — it is only
    // entered with the write-behind queue drained, so it never collides
    // with the wq or S_MPW arms.  beats==clr_blen_q (>=2) makes apmem
    // stream the per-beat wdata/wstrb accepts on req_ready and return a
    // single write response; the clear pattern is uniform so wdata and
    // wstrb stay constant for every beat of the burst.
    // CS-6: a vertex window gather may burst its 2..3 word read as one
    // NR1 transaction when VtxBurstEn is set, wn_q leaves >=2 words, and
    // the run cannot cross a 4 KiB AXI boundary (the last beat's 8-byte
    // index within the page stays <512).  wn_q/mp_addr_q are stable
    // while the request is unaccepted, so the beats field cannot glitch.
    wire ga_burst_go_w = VtxBurstEn && (mp_ret_q == S_GA_RD) &&
        (wn_q != 2'd0) &&
        (({1'b0, mp_addr_q[11:3]} + {8'd0, wn_q}) < 10'd512);
    wire clr_burst_v = (st_q == S_CLR_B);
    // CS-2: the write-combiner owns the write side of the port whenever
    // it has a burst to issue; the legacy wq-head arm is disabled under
    // RopWcEn (the head feeds u_rop_wc instead).  Reads still reach the
    // port only once wq_empty_w holds — no read can observe memory ahead
    // of an earlier (now combiner-buffered) write.  CS-2c: u_rop_wc's
    // NR1 stream moved to the dedicated rop_mp_* port, so mp_req_o now
    // carries only reads, clear bursts and (RopWcEn==0) legacy wq writes.
    // The secondary requester only starts on an idle aperture and holds
    // ownership across backpressure and both response beats.
    // Wave-N: the depth prefetch sits below the drain but above every
    // other requester.  dpipe_read (response pending) masks the whole
    // lower half to keep the shared aperture one-outstanding; the drain
    // cannot collide because i_drain.port_free_i already yields to it.
    assign mp_req_valid_o = drain_req ? 1'b1 : drain_read ? 1'b0 :
                                    dpipe_req ? 1'b1 : dpipe_read ? 1'b0 :
                                    clr_burst_v ? 1'b1
                                    : (!RopWcEn && wq_v_q[0]) ? !wq_acked_q
                                    : (st_q == S_MPW &&
                                       (wq_empty_w || wq_disjoint_ok_w) &&
                                       !mp_acked_q);
    // drain_req covers both the FS-out colour-record read (dst_req low,
    // 2-beat FSO burst) and — under RopBlendEn — the single-beat packed
    // UNORM8 destination read (dst_req high) the rop_pipe issues for its
    // read-modify-write.  drain_dst_req is only ever high while blend_en_i
    // selected the dst phase, so the legacy path keeps the 2-beat FSO
    // read bit-identically.
    assign mp_req_o = drain_req
                     ? (drain_dst_req
                        ? '{beats: 4'd0, dom: 1'b1, we: 1'b0,
                           addr: {drain_ca_addr_w[63:3], 3'b0},
                           wdata: '0, wstrb: '0}
                        : '{beats: 4'd2, dom: 1'b1, we: 1'b0,
                           addr: {32'h0, fso_drain_w} + f_mul144(16'(drain_index)) +
                                 {28'h0, drain_att, 4'h0},
                           wdata: '0, wstrb: '0})
                     : dpipe_req
                     ? '{beats: 4'd0, dom: 1'b1, we: 1'b0, addr: dpipe_addr,
                        wdata: '0, wstrb: '0} : clr_burst_v
                     ? '{beats: clr_blen_q, dom: 1'b1, we: 1'b1,
                        addr: clr_baddr_q, wdata: clr_pix_q, wstrb: 8'hFF}
                     : (!RopWcEn && wq_v_q[0])
                     ? '{beats: 4'd0, dom: 1'b1, we: 1'b1, addr: wq_addr_q[0],
                        wdata: wq_data_q[0], wstrb: wq_strb_q[0]}
                     : '{beats: (mp_ret_q == S_ROP_RB ||
                                mp_ret_q == S_PR_VB) ? 4'd2 :
                                ga_burst_go_w ? (4'(wn_q) + 4'd1) : 4'd0,
                        dom: 1'b1, we: mp_we_q, addr: mp_addr_q,
                        wdata: mp_data_q, wstrb: mp_strb_q};
    // head pops on its write response (accepted => acked); under CS-2 it
    // instead pops into the combiner on pix_ready_o — a push is legal
    // while entry 1 is free or the head pops this same cycle
    assign wc_pop_w = RopWcEn && !wc_drain_sel && wq_v_q[0] && wc_ready_raw;
    assign wq_pop = RopWcEn ? wc_pop_w
                          : (wq_v_q[0] && wq_acked_q && mp_rsp_valid_i);
    assign wq_ok  = !wq_v_q[1] || wq_pop;
    // CS-2 drain observability: the combiner is busy while it holds
    // buffered beats or has a burst in flight; "writes fully drained"
    // then means wq empty AND combiner idle.  RopWcEn=0 -> wc_idle_w=1
    // so wq_empty_w reduces to the legacy !wq_v_q[0] check.
    assign wc_idle_w  = RopWcEn ? wc_idle_raw : 1'b1;
    assign wq_empty_w = !wq_v_q[0] && wc_idle_w;
    // CS-2b/CS-2c disjoint read bypass: an FS-out (fso_q) read cannot
    // observe any write the wq/combiner still holds (those are all
    // framebuffer attachments), so it only needs the raw wq drained.
    // CS-2c: u_rop_wc now drains on the dedicated rop_mp_* port in
    // parallel with this read on mp_req_o, so no combiner-busy term is
    // needed — buffered beats keep coalescing across the read.
    assign mp_disjoint_rd_w = RopWcEn && !mp_we_q &&
        (mp_ret_q inside {S_ROP_F8, S_ROP_RB, S_ROP_R1, S_ROP_R2,
                          S_ROP_D1, S_ROP_D2});
    assign wq_disjoint_ok_w = mp_disjoint_rd_w && !wq_v_q[0];
    // ---- Wave-N Early-Z depth prefetch pipe ---------------------------
    // Arm a single-beat depth-attachment read while the fragment is still
    // interpolating (S_F_LE0, past the first issue step) so the texel
    // overlaps the rest of the varying/depth setup instead of stalling
    // S_DZ_RD on a cold mp round-trip.  Only simple single-sample
    // depth-tested draws without bias/MSAA qualify; the write queue must
    // be drained (no read may observe a pending write) and the fragment
    // coordinate must not collide with an in-flight drain write.
    // Separate a predicted read from permission to issue it. A cold
    // depth beat can start draining older stores during interpolation.
    wire depth_miss_w = HasDepthPipe && (st_q == S_F_LE0) &&
                        (ik_q >= 5'd1) && !help_q && dr_q.da_valid &&
                        !dr_q.fs_late && dr_q.depth_test &&
                        !dr_q.depth_bias_en && !msaa_dpath &&
                        !xy_hazard_w && !rcache_a_hit_w;
    // The weight-sum exit can latch a coherent D32 beat alongside fz_q.
    // Never use the previous pixel's zc_w for the HiZ decision here.
    wire depth_cache_safe_w = HasTileRcache && !wq_v_q[0] && !xy_hazard_w &&
                              rcache_a_hit_w;
    wire depth_inline_w = !fma_stall_w && pipe4_w && st_q == S_F_LE0 && ik_q == 5'd5 &&
                          (!need_rs_w || wsum_rcp_w[32]) && !help_q &&
                          dr_q.da_valid && !dr_q.fs_late && dr_q.depth_test &&
                          !dr_q.depth_bias_en && !dr_q.depth_bounds_en &&
                          !dr_q.stencil_en && !msaa_dpath &&
                          dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT) &&
                          !dpipe_busy && !dpipe_hit_w && depth_cache_safe_w;
    logic inline_z_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) inline_z_q <= 1'b0;
      else inline_z_q <= depth_inline_w;
    end
    assign dpipe_arm_w = depth_miss_w && wq_empty_w;
    assign rcache_a_take_w = depth_inline_w ||
                             (st_q == S_DZ_RD && !hiz_can_rej_w &&
                              depth_cache_safe_w);
    assign rcache_b_take_w = HasTileRcache && drain_blend_en_w &&
                             rcache_b_hit_w;
    wire [63:0] dz_fast_w = (HasDepthPipe && dpipe_hit_w) ? dpipe_rdata : rcache_a_data_w;
    // Consume the parked texel at S_DZ_RD only when it is not a HiZ
    // early-reject (that path never reads memory) and the armed address
    // still matches the live request (hit_o).
    assign dpipe_consume_w = HasDepthPipe && (st_q == S_DZ_RD) &&
                             !hiz_can_rej_w && dpipe_hit_w;
    // Cancel on draw/fragment boundaries and on the HiZ/rcache bypass that
    // skips the depth read entirely — any exit from the depth path.
    assign dpipe_cancel_w = (st_q inside {S_IDLE, S_FIN_BAD, S_SCAN,
                                          S_F_LNEXT, S_F_W0, S_F_W1}) ||
                            (st_q == S_DZ_RD &&
                             (hiz_can_rej_w || (rcache_a_take_w && !dpipe_hit_w)));
    // The prefetch only issues on a genuinely idle aperture: no S_MPW
    // read, no drain or clear burst in flight, and (legacy wq) no
    // buffered write that a depth read could observe ahead of.
    assign dpipe_port_free_w = (st_q != S_MPW) && !drain_req && !drain_read &&
                               !clr_burst_v && !(!RopWcEn && wq_v_q[0]);
    // req_ready_i may only pulse when THIS pipe's request is the one the
    // aperture accepted: the mux gives the drain priority, so a drain
    // accept pulse would otherwise be mistaken for the prefetch's own
    // handshake and publish the wrong read as depth data.
    assign dpipe_sel_w       = dpipe_req && !drain_req && !drain_read;
    assign dpipe_req_ready_w = mp_req_ready_i && dpipe_sel_w;
    if (HasDepthPipe) begin : g_dpipe
      g6lc_apu_depth_pipe u_dpipe (
        .clk_i, .rst_ni,
        .arm_i(dpipe_arm_w), .consume_i(dpipe_consume_w),
        .cancel_i(dpipe_cancel_w), .addr_i(dz_da_addr_w),
        .port_free_i(dpipe_port_free_w), .req_ready_i(dpipe_req_ready_w),
        .req_valid_o(dpipe_req), .reading_o(dpipe_read),
        .rsp_valid_i(mp_rsp_valid_i), .rsp_data_i(mp_rsp_i.rdata),
        .hit_o(dpipe_hit_w), .rdata_o(dpipe_rdata), .busy_o(dpipe_busy),
        .addr_o(dpipe_addr), .fill_valid_o(dpipe_fill_v));
    end else begin : g_no_dpipe
      assign dpipe_req = 1'b0;   assign dpipe_read = 1'b0;
      assign dpipe_hit_w = 1'b0; assign dpipe_rdata = '0;
      assign dpipe_busy = 1'b0;  assign dpipe_addr = '0;
      assign dpipe_fill_v = 1'b0;
    end
    // A new fragment's XY normally starts a different run. Start the
    // previous queued run during edge math, but keep drain pixels open
    // for adjacent colour writes. Only accepted beats change ownership.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) wc_from_queue_q <= 1'b0;
      else if (RopWcEn && HasPixBe && pipe4_w && wc_ready_raw &&
               (drain_write || wq_v_q[0])) wc_from_queue_q <= !wc_drain_sel;
    end
    wire record_flush_w = pipe4_w && st_q == S_F_LE0 && wc_from_queue_q;
    // flush_i pushes any buffered combiner beats out at barrier states —
    // every state that waits on wq_empty_w (reads, clear bursts, wave
    // launches, draw finish) plus S_IDLE between works.  Mid-fragment
    // states are excluded so adjacent pixels keep coalescing, except a
    // predicted cold depth miss (depth_miss_w) which starts the drain
    // early so the coming depth read does not queue behind older stores,
    // and record_flush_w which starts draining a completed queued run
    // during the next fragment's edge math.
    // CS-2b: S_MPW only flushes for non-disjoint traffic; an fso_q read
    // leaves the combiner collecting so consecutive opaque pixels merge.
    assign wc_flush_w = RopWcEn && !drain_write && !wq_v_q[0] &&
        (record_flush_w || (depth_miss_w && !dpipe_busy && !dpipe_hit_w) ||
         (st_q inside {S_IDLE, S_CLR_X, S_CLR_B, S_CLR_BW,
                       S_VS_ISS, S_FLUSH, S_DGATE, S_FIN_OK, S_FIN_BAD}) ||
         (st_q == S_MPW && !mp_disjoint_rd_w));
    assign pg_req_valid_o = st_q == S_ALLOC;
    // TP5: reserve the 64 KiB record carve PLUS the isvtx_w vertex-cache
    // window appended at scratch_base+128 KiB, so vgpages cannot hand the
    // vertex window to another ALLOC_PRIV client.  VtxCacheEntries=0 ->
    // VTX_WIN_B=0 -> identical 128 KiB request (bit-identical).
    assign pg_req_o = '{op: APU_VGPAGES_OP_ALLOC_PRIV, base: '0,
                       excl_hi: '0,
                       bytes: 32'(APU_RAST_SCRATCH_BYTES + VTX_WIN_B)};
    assign pg_cpl_ready_o = st_q == S_ALLOC_W;
    // shv_q: registered work-valid — the ctype/imm/slot payload is
    // written in the same state entry, so valid is delayed one cycle;
    // a peer that is ready on entry never latches a stale record.

    assign sh_work_valid_o = shv_q;
    assign sh_desc_o = desc_q;
    assign sh_push_n_o = push_n_q;
    assign sh_push_o = push_q;

    // ---- per-attachment draw legality, reduced over all 8 colour slots -
    // (was four hand-unrolled checks; the record now carries 8)
    logic        ca_fmt_bad, ca_noblend, ca_blend_bad, ca_subw;
    always_comb begin
      ca_fmt_bad = 1'b0; ca_noblend = 1'b0;
      ca_blend_bad = 1'b0; ca_subw = 1'b0;
      for (int i = 0; i < 8; i++) begin
        if (dr_q.ca_valid[i]) begin
          if (!f_cfmt_ok(dr_q.ca[i].fmt)) ca_fmt_bad = 1'b1;
          // T3/raw32/sub-word: blending these is invalid usage — refuse
          if (dr_q.blend[i].en) begin
            if (f_noblend(dr_q.ca[i].fmt)) ca_noblend = 1'b1;
            // Allow full Vulkan 1.4 blend factors including dual-source SRC1_* (15..18)
            if (dr_q.blend[i].src_c > 5'd18 || dr_q.blend[i].dst_c > 5'd18 ||
                dr_q.blend[i].src_a > 5'd18 || dr_q.blend[i].dst_a > 5'd18 ||
                dr_q.blend[i].op_c  > 3'd4  || dr_q.blend[i].op_a  > 3'd4)
              ca_blend_bad = 1'b1;
          end
          // Logic op supported on 1B/2B/4B attachments; only 8B FP16 unsupported
          if (f_cbpp(dr_q.ca[i].fmt) > 4'd4) ca_subw = 1'b1;
        end
      end
    end

    // ---- low-FO4 hoisted combinational helpers (zero blocking locals in always_ff) ----
    wire [31:0] ga_inst_delta_w = inst_q - dr_q.first_instance;
    wire        ga_div_slow_w   = dr_q.vb_rate[a_bnd] && dr_q.vb_div_en[a_bnd] && !gdiv_v_q &&
                                  (dr_q.vb_div[a_bnd] != 32'd0) && (dr_q.vb_div[a_bnd] != 32'd1) &&
                                  (dr_q.vb_div[a_bnd] != 32'd2) && (dr_q.vb_div[a_bnd] != 32'd4) &&
                                  (dr_q.vb_div[a_bnd] != 32'd8) && (dr_q.vb_div[a_bnd] != 32'd16);
    wire [31:0] ga_inst_eff_w   =
        !dr_q.vb_div_en[a_bnd] ? inst_q :
        (dr_q.vb_div[a_bnd] == 32'd0)  ? dr_q.first_instance :
        (dr_q.vb_div[a_bnd] == 32'd1)  ? inst_q :
        (dr_q.vb_div[a_bnd] == 32'd2)  ? ((ga_inst_delta_w >> 1) + dr_q.first_instance) :
        (dr_q.vb_div[a_bnd] == 32'd4)  ? ((ga_inst_delta_w >> 2) + dr_q.first_instance) :
        (dr_q.vb_div[a_bnd] == 32'd8)  ? ((ga_inst_delta_w >> 3) + dr_q.first_instance) :
        (dr_q.vb_div[a_bnd] == 32'd16) ? ((ga_inst_delta_w >> 4) + dr_q.first_instance) :
        (gdiv_q_q + dr_q.first_instance);
    wire [63:0] gdiv_sh_w  = {gdiv_r_q, gdiv_q_q} << 1;
    wire [32:0] gdiv_dif_w = {1'b0, gdiv_sh_w[63:32]} - {1'b0, gdiv_d_q};
    wire [1:0]  pv_idx_w  = dr_q.provoking_last ? 2'd2 : 2'd0;
    wire [6:0]  ln_lw_w   = poly_pt_q ? 7'd1 : f_line_w(dr_q.line_width);
    wire [15:0] ln_adx_w  = (vxi_q[l0_w] >>> 8) >= (vxi_q[l1_w] >>> 8)
                            ? 16'((vxi_q[l0_w] >>> 8) - (vxi_q[l1_w] >>> 8))
                            : 16'((vxi_q[l1_w] >>> 8) - (vxi_q[l0_w] >>> 8));
    wire [15:0] ln_ady_w  = (vyi_q[l0_w] >>> 8) >= (vyi_q[l1_w] >>> 8)
                            ? 16'((vyi_q[l0_w] >>> 8) - (vyi_q[l1_w] >>> 8))
                            : 16'((vyi_q[l1_w] >>> 8) - (vyi_q[l0_w] >>> 8));
    wire signed [15:0] ln_lxe_w = lw_xmaj_q ? lx_q : lx_q + signed'({{8{lw_off_q[7]}}, lw_off_q});
    wire signed [15:0] ln_lye_w = lw_xmaj_q ? ly_q + signed'({{8{lw_off_q[7]}}, lw_off_q}) : ly_q;
    wire [7:0]  stip_fac_eff_w  = (dr_q.stip_fac == 8'd0) ? 8'd1 : dr_q.stip_fac;
    // lgpt largePoints: square bounds for a point primitive.  The point
    // vertex index is l0_w — 0 for POINT_LIST, le_q for POLYGON_MODE_POINT
    // — so the square centres on vxi_q[l0_w]/vyi_q[l0_w].  pt_sz_w is the
    // integer point size in pixels [1..64] (f_line_w clamps + rounds);
    // each axis covers exactly pt_sz_w consecutive pixels from the lo
    // bound.  dr_q.vs_ptsz gates the read: when the VS did not write a
    // gl_PointSize output, record slot 9 is stale and the point falls
    // back to the 1 px default (s==1 collapses to the legacy pixel).
    // pt_sq_w selects the square walk: POINT_LIST always, and
    // POLYGON_MODE_POINT only when the VS writes PointSize (else the
    // legacy degenerate 1 px vertex point is kept).
    wire        pt_sq_w   = point_w || (poly_pt_q && dr_q.vs_ptsz);
    wire [6:0]  pt_sz_w   = dr_q.vs_ptsz ? f_line_w(psz_q) : 7'd1;
    wire signed [15:0] pt_px0_w = f_pt_lo(vxi_q[l0_w], pt_sz_w);
    wire signed [15:0] pt_px1_w = pt_px0_w + signed'({1'b0, pt_sz_w}) - 16'sd1;
    wire signed [15:0] pt_py0_w = f_pt_lo(vyi_q[l0_w], pt_sz_w);
    // lgpt PointCoord (FS-in record +168): active only for point
    // primitives whose FS declares the builtin.  The per-axis value is
    //   coord = 0.5 + (fragCenter - pointCenter)/size
    //         = 0.5 + num*K,  num = frag*256 + 128 - vtx   (1/256 px int)
    //         K   = 1/(256*size) = 2^-8/size               (f32, pc_k_q)
    // fragCenter = px+0.5 -> frag*256+128 in 1/256 px units; vtx = the
    // point vertex window coord vxi_q[l0_w]/vyi_q[l0_w] (16.8).  num is
    // an exact signed integer so I2F is lossless for in-range points.
    wire        pc_en     = dr_q.fs_pcoord && (point_w || poly_pt_q);
    wire signed [31:0] pc_nx_w = signed'({16'h0, px_q} <<< 8) + 32'sd128 - vxi_q[l0_w];
    wire signed [31:0] pc_ny_w = signed'({16'h0, py_q} <<< 8) + 32'sd128 - vyi_q[l0_w];
    // Effective Bresenham endpoints (signed 16.8 -> integer pixel, kept at
    // 32 bits so the delta comparisons match the legacy vxi_q>>>8 width).
    // For a point primitive the point square is walked as a
    // degenerate horizontal "line": start at the square's top-left
    // (px0,py0), end at (px1,py0) — the y extent is supplied by the
    // lw_off perpendicular expansion below, not by the endpoint.  For
    // lines/segments the real vertex endpoints are used.
    wire signed [31:0] ln_x0_w = pt_sq_w ? 32'(pt_px0_w) : (vxi_q[l0_w] >>> 8);
    wire signed [31:0] ln_y0_w = pt_sq_w ? 32'(pt_py0_w) : (vyi_q[l0_w] >>> 8);
    wire signed [31:0] ln_x1_w = pt_sq_w ? 32'(pt_px1_w) : (vxi_q[l1_w] >>> 8);
    wire signed [31:0] ln_y1_w = pt_sq_w ? 32'(pt_py0_w) : (vyi_q[l1_w] >>> 8);

    // Low-FO4 16-bit stride shift-add (eliminates 32x16 Mul on S_GA_ATTR!)
    function automatic logic [31:0] f_mul_stride_sa(input logic [31:0] idx, input logic [15:0] str);
      logic [31:0] s0, s1, s2, s3;
      s0 = (str[0]  ? idx        : 32'h0) + (str[1]  ? (idx << 1)  : 32'h0) +
           (str[2]  ? (idx << 2) : 32'h0) + (str[3]  ? (idx << 3)  : 32'h0);
      s1 = (str[4]  ? (idx << 4) : 32'h0) + (str[5]  ? (idx << 5)  : 32'h0) +
           (str[6]  ? (idx << 6) : 32'h0) + (str[7]  ? (idx << 7)  : 32'h0);
      s2 = (str[8]  ? (idx << 8) : 32'h0) + (str[9]  ? (idx << 9)  : 32'h0) +
           (str[10] ? (idx << 10): 32'h0) + (str[11] ? (idx << 11) : 32'h0);
      s3 = (str[12] ? (idx << 12): 32'h0) + (str[13] ? (idx << 13) : 32'h0) +
           (str[14] ? (idx << 14): 32'h0) + (str[15] ? (idx << 15) : 32'h0);
      return (s0 + s1) + (s2 + s3);
    endfunction
    wire [31:0] ga_vidx_w = dr_q.vb_rate[a_bnd] ? ga_inst_eff_w : 32'(ib_i);
    wire [31:0] ga_voff_w = f_mul_stride_sa(ga_vidx_w, dr_q.vb_stride[a_bnd]);

    // ---- Wave-29 Cut-1: folded S_F_PXI / S_F_W0 resolution --------------
    // pipe4_w already runs the per-fragment interp chain zero-bubble; these
    // wires + t_pxi_fold let the S_F_LE0 pipe4_w exits skip the S_F_PXI
    // dispatch cycle (29A) and, when the early-Z select lands straight on
    // the colour path, the S_F_W0 push cycle too (29B).  pxi_nxt_w is the
    // exact next-state the S_F_PXI pipe4_w arm resolves to; pxi_dbmiss_w
    // reproduces its depth-bounds helper side-effect.  zc_w is correct on
    // the ik7 divider exits (fz_q latched at ik5); the ik5 fast exit is
    // folded only when depth_bounds_en==0, which makes the bounds term —
    // zc_w's sole consumer here — dead, so the still-in-flight fz_q capture
    // cannot corrupt the decision.
    wire        pxi_dbmiss_w = dr_q.depth_bounds_en && dr_q.da_valid &&
                              !help_q &&
                              (f_f32_lt(zc_w, dr_q.depth_bounds_min) ||
                               f_f32_lt(dr_q.depth_bounds_max, zc_w));
    wire  st_e  pxi_dbret_w  = msaa_dpath ? S_MSD0
                            : dr_q.depth_test ? S_DZ_RD : S_DZ_WR;
    wire  st_e  pxi_nxt_w    = pxi_dbmiss_w ? S_F_W0
                            : (!dr_q.da_valid || help_q || dr_q.fs_late) ? S_F_W0
                            : (dr_q.depth_bias_en &&
                               (dr_q.depth_test || dr_q.depth_write)) ? S_DB0
                            : msaa_dpath ? S_MSD0
                            : dr_q.depth_test ? S_DZ_RD
                            : dr_q.depth_write ? S_DZ_WR
                            : S_F_W0;
    // FP6 bank-reuse hazard: frag production commits fsxy_q/fs_help_q/
    // fsz_q/fs_msaa_q (and the ds_* late-Z snapshot) into the wr_bank_q
    // slot inside t_frag_done, which every colour fragment reaches via
    // S_F_W0 or the t_pxi_fold inline S_F_W1 jump.  While i_drain still
    // owns that same frag bank (drain_v_q && drain_bank_q == wr_bank_q)
    // those flops must not be overwritten — the drain reads them for the
    // pixel coordinate, helper skip and depth.  frag_bank_hold_w gates
    // BOTH write-path entry points so no fragment can reach t_frag_done
    // on a bank the drain is reading.
    wire        frag_bank_hold_w = drain_v_q && (drain_bank_q == wr_bank_q);

    // C/D are free during z01 and WSUM. Only speculate for direct XY
    // candidates; a divide detour discards the work, while an XY queue
    // or bank stall retains the high pair in the C/D addend flops.
    wire split_first_w = first_smooth_w && !dr_q.depth_bounds_en &&
                         (!dr_q.da_valid || help_q || dr_q.fs_late);
    wire split_take_w = !fma_stall_w && split_first_w && st_q == S_F_LE0 && ik_q == 5'd5;
    // Set when the ik5 inline split XY stalls in S_F_W0: the op0 high pair
    // is parked in fp3_c_q/fp4_c_q while conv_q[2:3] keeps the low pair, so
    // the retry resumes at op1 instead of discarding and restarting op0.
    logic split_hold_q;
    task automatic t_first_pair(input logic upper, input logic [31:0] p0);
      fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
      fp3_a_q <= p0; fp3_b_q <= var_q[0][first_var_w[2:0]][{upper,1'b0}]; fp3_c_q <= '0;
      fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
      fp4_a_q <= p0; fp4_b_q <= var_q[0][first_var_w[2:0]][{upper,1'b1}]; fp4_c_q <= '0;
    endtask

    // Cut C/Q2: pre-launch the next unit of work on the accepted low
    // varying write so the chain resumes one ik-step ahead — no speculative
    // fp issue while the write is stalled.  vw1_pre_q records which
    // (default-cleared pre-case):
    //   1 = next-varying op0 already issued on all 4 lanes
    //   2 = next-fragment N_c already issued on lanes B/C/D
    //   3 = (Cut Q2) next-fragment z0/P_c/lam also issued during the low
    //       (S_F_VW0) write stall — fold resumes at ik4
    //   0 = nothing pre-issued -> legacy S_F_VW1 path.
    wire can_pre_edge_w = ahead_mode && fold_nobf_w && ahead_valid_q &&
                          ((lane_q != 2'd3 && !ahead_is_quad_q) ||
                           (lane_q == 2'd3 && slot_valid_q &&
                            ahead_is_quad_q));
    // Cut Q2 narrowed: the lookahead pays only where the drain is
    // priority-held — blend attachments still owed a drain — never on the
    // opaque (non-blend) queue path, which showed no stall to hide behind.
    wire pre_low_w = pipe4_w && nva_w == 4'd8 && can_pre_edge_w &&
                     !dr_q.da_valid && drain_mode && (|ca_blend_active_w);
    wire early_unit_w = pre_low_w && ik_q == 5'd3 && !rdiv_q &&
                        rs_q == 32'h3f800000 && !wq_ok;
    // next fragment's N_c = ahead_cv_q*rcpa on lanes B/C/D (results land
    // in fma2/3/4_res); lane A stays idle — z0/P is issued by
    // t_issue_z0_p on the low-write stall.
    task automatic t_pre_edge;
      fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
      fp2_a_q <= ahead_cv_q[0]; fp2_b_q <= rcpa_q;
      fp2_c_q <= '0; fp2_iss_q <= 1'b1;
      fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
      fp3_a_q <= ahead_cv_q[1]; fp3_b_q <= rcpa_q;
      fp3_c_q <= '0; fp3_iss_q <= 1'b1;
      fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0;
      fp4_a_q <= ahead_cv_q[2]; fp4_b_q <= rcpa_q;
      fp4_c_q <= '0; fp4_iss_q <= 1'b1;
      vw1_pre_q <= 2'd2;
    endtask
    task automatic t_prelaunch_vw1;
      if ((nva_w != 4'd8) &&
          !dr_q.fs_per_vtx_mask[nva_w[2:0]]) begin
        t_fv0op0(nva_w[2:0]);
        vw1_pre_q <= 2'd1;
      end else if ((nva_w == 4'd8) && can_pre_edge_w) t_pre_edge();
    endtask

    // Both FragCoord entry paths issue the next interpolation op only on
    // an accepted XY push: op0 normally, or op1 when the C/D lanes already
    // produced op0 during S_F_LE0 (split_take_w) or parked it across an
    // S_F_W0 retry (split_hold_q).  W1 holds the registered operands and
    // the ik_q tag across backpressure so it issues the following op;
    // neither consumes the reciprocal, so an accepted background divide is
    // safe.
    task automatic t_frag_xy(input logic [31:0] x, input logic [31:0] y);
      if (!skip_coord_w) t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}), {y, x}, 8'hFF);
      if (split_take_w || split_hold_q) begin
        // Low pair parked at ik4, high pair forwarded from ik5 — or held
        // in fp3_c_q/fp4_c_q while the XY push waited in S_F_W0.
        t_fv1op(first_var_w[2:0], split_hold_q);
        fp_c_q <= conv_q[2];
        fp2_c_q <= conv_q[3];
        ik_q <= 5'd2;
      end else if (first_smooth_w) begin
        t_fv0op0(first_var_w[2:0]);
        ik_q <= 5'd1;
      end
      st_q <= S_F_W1;
    endtask

    // Common acceptance gate for the inline and retry paths. No bank
    // metadata or varying work may advance before XY is accepted; the
    // FragCoord slot itself may be omitted (skip_coord_w) but never
    // bypasses the bank-reuse hold.
    task automatic t_try_frag_xy(input logic [31:0] x, input logic [31:0] y);
      if (coord_ready_w && !frag_bank_hold_w) t_frag_xy(x, y);
      else begin
        // Preserve the high product pair in the idle C/D addend flops.
        // The low pair stays in conv_q[2:3] throughout the XY retry.
        if (split_take_w) begin
          fp3_c_q <= fma3_res;
          fp4_c_q <= fma4_res;
          split_hold_q <= 1'b1;
        end
        st_q <= S_F_W0;
      end
    endtask

    // D32 is already a float. Keep the comparison behind the texel flop
    // regardless of whether the beat came from memory, prefetch or cache.
    task automatic t_depth_beat(input logic [63:0] beat);
      if (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT) && !dr_q.stencil_en) begin
        dz_q <= beat[32*px_q[0] +: 32];
        st_q <= S_DZ_C2;
      end else begin
        mp_res_q <= beat;
        st_q <= S_DZ_DI;
      end
    endtask

    // FP10-B HiZ early-reject shared by the S_DZ_RD read path and the
    // inline-D32 fast path (which skips S_DZ_RD but must still honour the
    // quad-behind reject).  Mirrors the S_DZ_C2 depth-fail transition.
    task automatic t_hiz_reject;
      help_q <= 1'b1;
      perf_hiz_rej_q <= perf_hiz_rej_q + 32'd1;
      st_q <= S_F_W0;
    endtask

    // Depth router shared by the S_F_PXI/S_F_PY2 dispatch and the
    // t_pxi_fold fast path: applies the depth-bounds helper side-effect
    // and picks the early-Z next state (pxi_dbmiss_w / pxi_nxt_w).
    // t_pxi_fold captures the two FragCoord conversions (conv_q[0]/[1])
    // before calling this with fold_xy=1; the S_F_PY2 arm calls it with
    // fold_xy=0 after capturing conv_q[1].  When the select resolves to
    // the colour path (pxi_nxt_w == S_F_W0) and fold_xy is set, the
    // {px,py} record push is accepted inline via t_try_frag_xy — jumping
    // to S_F_W1 on coord_ready_w && !frag_bank_hold_w, else falling back to
    // S_F_W0 which re-issues the identical push once the queue drains.
    // Early-Z resolutions (S_DB0/S_MSD0/S_DZ_*) keep conv_q[0]/[1] so the
    // later W0 still reads px/py exactly as the unfused path would.
    // frag_bank_hold_w also falls back to S_F_W0 so the bank-reuse guard
    // there decides whether the frag may enter the frag-complete path.
    task automatic t_route_depth(input logic fold_xy);
      if (pxi_dbmiss_w) help_q <= 1'b1;
      if (!pxi_dbmiss_w && dr_q.depth_bias_en && dr_q.da_valid &&
          !help_q && !dr_q.fs_late &&
          (dr_q.depth_test || dr_q.depth_write)) begin
        db_late_q <= 1'b0;
        db_ret_q  <= pxi_dbret_w;
      end
      if (fold_xy && pxi_nxt_w == S_F_W0) t_try_frag_xy(f_pxc(px_q), f_pxc(py_q));
      else if (depth_inline_w) t_depth_beat(rcache_a_data_w);
      else st_q <= pxi_nxt_w;
    endtask

    task automatic t_pxi_fold;
      conv_q[0] <= f_pxc(px_q);
      conv_q[1] <= f_pxc(py_q);
      t_route_depth(1'b1);
    endtask

    // Cut Q/Q2: z0 (lane A) + P_c (lanes B/C/D) + lam capture — the ik2 body
    // of the pipe4 collapsed chain.  Shared by the S_F_LE0 5'd2 arm, the
    // S_F_VW0 low-write lookahead and the t_resume_edges ik3 entry.
    task automatic t_issue_z0_p;
      fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
      fp_a_q <= fma2_res; fp_b_q <= vz_q[0];
      fp_c_q <= 32'h0; fp_iss_q <= 1'b1;
      fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
      fp2_a_q <= fma2_res; fp2_b_q <= vrw_q[0];
      fp2_c_q <= '0; fp2_iss_q <= 1'b1;
      fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
      fp3_a_q <= fma3_res; fp3_b_q <= vrw_q[1];
      fp3_c_q <= '0; fp3_iss_q <= 1'b1;
      fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0;
      fp4_a_q <= fma4_res; fp4_b_q <= vrw_q[2];
      fp4_c_q <= '0; fp4_iss_q <= 1'b1;
      lam_q[0] <= fma2_res;
      lam_q[1] <= fma3_res;
      lam_q[2] <= fma4_res;
    endtask

    // Cut Q/R: z01 (lane A) + W01 (lane B) + pv capture — the ik3 body of
    // the pipe4 collapsed chain.  split_first_w parks the low product pair
    // identically on the live chain and the lookahead — tag3 arms only with
    // !da_valid, where the depth-aware successor split coincides.
    task automatic t_issue_z01_w01;
      fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
      fp_a_q <= lam_q[1]; fp_b_q <= vz_q[1];
      fp_c_q <= fma_res; fp_iss_q <= 1'b1;
      fp2_o_q <= 2'd1; fp2_mod_q <= 1'b0;
      fp2_a_q <= '0; fp2_b_q <= fma2_res;
      fp2_c_q <= fma3_res; fp2_iss_q <= 1'b1;
      fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
      if (split_first_w) t_first_pair(1'b0, fma2_res);
      pv_q[0] <= fma2_res;
      pv_q[1] <= fma3_res;
      pv_q[2] <= fma4_res;
    endtask

    // The retiring fragment no longer consumes lambda. Advance its successor
    // on a blocked low write, but do not change pixel or bank ownership.
    // Tag 3 excludes depth attachments, so split_first_w is independent
    // of the helper status that changes when the next pixel takes over.
    task automatic t_resume_edges;
      if (vw1_pre_q == 2'd3) begin
        t_issue_z01_w01();
        ik_q <= 5'd4;
      end else if (vw1_pre_q == 2'd2) begin
        t_issue_z0_p();
        ik_q <= 5'd3;
      end else begin
        fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
        fp2_a_q <= ahead_cv_q[0]; fp2_b_q <= rcpa_q; fp2_c_q <= '0;
        fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
        fp3_a_q <= ahead_cv_q[1]; fp3_b_q <= rcpa_q; fp3_c_q <= '0;
        fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
        fp4_a_q <= ahead_cv_q[2]; fp4_b_q <= rcpa_q; fp4_c_q <= '0;
        ik_q <= 5'd2;
      end
      st_q <= S_F_LE0;
    endtask

    // fragment-complete + 2x2-quad / batch advance — the exact body of the
    // S_F_LSET lc_q==8 arm, shared by the S_F_LSET dispatch and the
    // S_F_VW1 / S_F_W1 pipe4_w completion folds (Wave-29 29C).  Records the
    // finished fragment's pixel/helper/depth/msaa word, snapshots the
    // batch-front + late-Z slope on the first frag of a batch, then advances
    // f_q / lane_q / sx_q and picks the next state (S_LN_STEP for lines,
    // S_SCAN at a quad boundary, S_F_LNEXT for the next lane, or the
    // S_DGATE+S_FLUSH batch-full drain).
    task automatic t_frag_done;
      // fragment complete: record pixel + helper flag, then
      // the next lane of the 2x2 block (or the next block).
      // f_q is always ≡0 mod 4 at a block boundary, so a
      // batch-full flush can only split between blocks.
      // A line emits one fragment per pixel and returns to
      // the Bresenham step instead of the triangle scan.
      fsxy_q[wr_bank_q][f_q]   <= {py_q, px_q};
      fs_help_q[wr_bank_q][f_q] <= help_q;
      fsz_q[wr_bank_q][f_q]    <= fz_q;
      // MSAA Stage B/C: per-sample coverage, folded with the
      // Stage C early-Z depth+stencil result when that sequence
      // ran (ms_dran_q) — bit s then means "sample s is covered
      // AND passed depth/stencil", i.e. colour-eligible for the
      // Stage D write.  Without early-Z depth the mask stays the
      // pure geometric coverage.  Triangles carry the real mask
      // (edge coeffs live for !ln_q); line/point fragments take
      // a full-coverage placeholder pending the per-sample
      // line/point path.
      fs_msaa_q[wr_bank_q][f_q] <= ln_q ? 4'hF :
          (ms_dran_q ? ms_dpass_q : msaa_cov_w);
      ms_dran_q <= 1'b0;
      // A1.3: the first fragment of a fresh batch adopts the
      // accepting primitive's facing — a mid-draw flush
      // (facing change) keeps emitting the OLD batch's bit
      if (f_q == 6'd0) begin
        bat_front_q <= ln_q ? 1'b1 : front_q;
        // FP6-overlap: snapshot this batch's per-primitive late-Z
        // slope while vz_q/span_w still belong to the producing
        // primitive (a prim-boundary S_FLUSH already sees the
        // next prim's values, so the capture must happen here at
        // frag-production, not at flush).  Indexed by wr_bank_q
        // like the frag flops; only the late-Z drain path reads it.
        for (int i = 0; i < 3; i++) ds_vz_q[wr_bank_q][i] <= vz_q[i];
        ds_span_q[wr_bank_q] <= span_w;
      end
      if (ln_q) begin
        if ({1'b0, f_q} + 7'd1 == 7'(FSB)) begin
          nf_q <= {1'b0, f_q} + 7'd1; f_q <= '0;
          flr_q <= S_LN_STEP;
          dret_q <= S_FLUSH; st_q <= S_DGATE;
        end else begin
          f_q  <= f_q + 6'd1;
          st_q <= S_LN_STEP;
        end
      end else begin
      lane_q <= lane_q + 2'd1;
      if ({1'b0, f_q} + 7'd1 == 7'(FSB)) begin
        nf_q <= {1'b0, f_q} + 7'd1; f_q <= '0;
        if (!quad_mode && lane_q == 2'd3) begin
          sx_q <= sx_q + 16'd2;
          for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - (64'(edy_q[k]) <<< 9);
        end
        flr_q <= (lane_q == 2'd3) ? S_SCAN : S_F_LNEXT;
        dret_q <= S_FLUSH; st_q <= S_DGATE;
      end else begin
        f_q <= f_q + 6'd1;
        if (!quad_mode && lane_q == 2'd3) begin
          sx_q <= sx_q + 16'd2;
          for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - (64'(edy_q[k]) <<< 9);
        end
        // Cut A/Q: ahead-prefetch fold — launch the next fragment's
        // interpolated chain directly into S_F_LE0, skipping the
        // S_F_LNEXT (same quad) or S_SCAN (next quad) dispatch cycle.
        // t_resume_edges picks the ik entry from vw1_pre_q: ik2 for a
        // cold N_c prefetch, ik3 once N_c is parked (Cut C), ik4 once
        // the low-write lookahead already issued z0/P (Cut Q2).
        // fold_lane_w/fold_quad_w are the same predicates that clear
        // ahead_valid_q and (for quads) extend take_quad, so
        // slot/active/walk stay in lockstep.
        if (fold_lane_w) begin
          help_q <= !active_q.mask[next_lane];
          px_q   <= active_q.x + {15'h0, next_lane[0]};
          py_q   <= active_q.y + {15'h0, next_lane[1]};
          for (int k = 0; k < 3; k++) e_q[k] <= f_active_edge(k, next_lane);
          t_resume_edges();
        end else if (fold_quad_w) begin
          help_q <= !slot_q.mask[0];
          px_q   <= slot_q.x;
          py_q   <= slot_q.y;
          for (int k = 0; k < 3; k++) e_q[k] <= slot_q.base[k];
          t_resume_edges();
        end else begin
          st_q <= (lane_q == 2'd3) ? S_SCAN : S_F_LNEXT;
        end
      end
      end
    endtask

    // ---- Wave-38 Cut-1A: GeomFeOnly pixel-datapath dead-strip -----------
    // A GeomFeOnly producer never rasterizes: it runs only the front-end
    // (gather/VS/clip/primitive-setup) and descriptor push, retiring each
    // broadcast triangle back to S_PR_I0 and each non-broadcast draw to
    // S_BATNEXT->S_BATSYNC.  Its only excursions into the post-geometry
    // region are the shared boundary states S_BATNEXT/S_BATSYNC/S_MPW/
    // S_FPS/S_FPW and the draw-end S_DGATE->S_FIN_OK drain (pend_v_q is
    // always 0 — no fragment wave is ever launched — so it never reaches
    // S_FS_WAIT/S_ROP_*); every fragment-count-guarded drain (f_q!=0)
    // bypasses because f_q/nf_q stay 0.  Every state in fe_pix_st_w is
    // therefore unreachable while GeomFeOnly==1.  st_eff remaps those
    // states to S_IDLE so synthesis proves the entire pixel
    // raster/interp/depth/ROP/blend case-arm cone — and the fs_* fragment
    // banks, ROP packer and pixel-only FP lanes they feed — dead and
    // strips it.  Because st_q never actually enters a pixel state under
    // GeomFeOnly, st_eff==st_q on every reachable cycle (zero functional
    // change); when GeomFeOnly==0, st_eff==st_q identically.
    // NOTE: S_CLR_* is NOT here — a GeomFeOnly front-end still executes
    // APU_RAST_OP_CLEAR draws itself (S_OP -> S_CLR_X -> ... -> S_FIN_OK),
    // so the clear states are reachable and must keep their real arms.
    wire fe_pix_st_w = (st_q inside {
        // scan + fragment interpolation
        S_SCAN, S_SCAN_WRAP, S_SCAN_XWRAP, S_SCAN_XSKIP, S_SCAN_YSKIP, S_F_LNEXT,
        S_F_LE0, S_F_LE1, S_F_LE2, S_F_L0, S_F_L1, S_F_L2,
        S_F_P0, S_F_P1, S_F_P2, S_F_S0, S_F_S1, S_F_RD,
        S_F_Z1, S_F_Z2, S_F_Z3,
        S_F_PXI, S_F_PXI2, S_F_PXM, S_F_PYI, S_F_PYM, S_F_PY2, S_F_PY3,
        S_F_W0, S_F_W1, S_F_LSET,
        S_F_WB0, S_F_WB1, S_F_WB2, S_F_WB3, S_F_WB4, S_F_WB5,
        S_F_V0, S_F_V1, S_F_V2, S_F_VS, S_F_VN,
        S_F_VW0, S_F_VW1,
        S_DZ_RD, S_DZ_DI, S_DZ_DM, S_DZ_C2, S_DZ_C2A, S_DZ_C2B, S_DZ_WR,
        S_MSD0, S_MSD_RD, S_MSD_DI, S_MSD_DM, S_MSD_C, S_MSD_CB, S_MSD_WR,
        S_MSD_NX, S_MSD_DONE,
        // fragment batch flush/launch + FS-done wait (S_DGATE & S_FLUSH_FQ
        // excluded — GeomFeOnly reaches S_FLUSH_FQ on primitive exhaustion!)
        S_FLUSH, S_FS_WAIT, S_FS_OK,
        // point raster + point-coord payload
        S_PT_PSZ, S_PC_K, S_PC_X0, S_PC_Y0, S_PC_S0, S_PC_T0, S_PC_T1,
        // line raster
        S_LN_VF, S_LN_VF2, S_LN_VF3, S_LN_INIT, S_LN_INIT2, S_LN_PIX0, S_LN_PIX, S_LN_STEP, S_LN_BSTEP,
        // depth bias + stencil
        S_DB0, S_DBCR, S_DB1, S_DB1B, S_DB2,
        S_DS0, S_DS1, S_DS1B, S_DS2, S_DS2B, S_DS3, S_DS4, S_DS5, S_DS6,
        // ROP per-fragment colour/depth/logic-op drain
        S_ROP_R0, S_ROP_R1, S_ROP_R2, S_ROP_D1, S_ROP_D2, S_ROP_F8,
        S_ROP_LRD, S_ROP_LDI, S_ROP_LDM, S_ROP_LC0, S_ROP_LC1, S_ROP_LC, S_ROP_LWR,
        S_ROP_DI, S_ROP_DM, S_ROP_DS, S_ROP_LOP, S_ROP_WR, S_ROP_NX,
        S_ROP_WI, S_ROP_WS, S_ROP_BN,
        // blend factor/pipe states
        S_BL_SAT, S_BL_MM, S_BL_MMB, S_BL_F1, S_BL_F10, S_BL_F1A, S_BL_F1B, S_BL_F1B0, S_BL_F1C, S_BL_F2B,
        S_BL_M2, S_BL_OP, S_BL_ST,
        // line clip
        S_LC_D0, S_LC_DG, S_LC_DD, S_LC_T0, S_LC_T0B, S_LC_T1, S_LC_TL,
        S_LC_C0, S_LC_C1, S_LC_C2, S_LC_N
    });
    wire pb_fe_st_w = (st_q inside {
        S_GA_ISET, S_GA_IBX, S_GA_IBXB, S_GA_ATTR, S_GA_DIV, S_GA_RD, S_GA_CVT0, S_GA_CVT, S_GA_CVT_F16,
        S_GA_U8I, S_GA_U8M, S_GA_U8S, S_GA_U8SB, S_GA_W0, S_GA_W1, S_GA_S8A, S_GA_S8B,
        S_VT_TAG, S_VT_HIT, S_VT_CP, S_VT_MISS, S_VT_SC, S_VT_F0, S_VT_FL,
        S_VS_ISS, S_VS_WAIT, S_POST_VS,
        S_TESS_GO, S_TESS_RUN,
        S_GS_GO, S_GS_RUN, S_GS_END
    });
    assign fma_write_wait_w = ((st_q == S_F_W1) && !coord_ready_w) ||
                              ((st_q == S_F_VW0 || st_q == S_F_VW1) && !wq_ok);

    st_e st_eff;
    if (!GeomFeOnly && !PixBeMode) begin : g_st_direct
      assign st_eff = fma_stall_w ? S_FMA_HOLD : st_q;
    end else begin : g_st_strip
      assign st_eff = fma_stall_w ? S_FMA_HOLD :
                      (((GeomFeOnly && fe_pix_st_w) ||
                        (PixBeMode && fe_peer_w && pb_fe_st_w)) ? S_IDLE : st_q);
    end

    // Pre-registered helper wires/flops for Pass 4 (< 20 FO4)
    logic [127:0] ga_win_q;
    logic [2:0]   ga_cls_q;
    logic         ga_is_int_q, ga_ib_rst_q;
    logic         pri0_rst0_q, pri0_rst12_q, pri0_done_q, rcd_owns_q, ln_pix_drop_q, bat_done_q, inst_done_q;
    logic [1:0]   pri0_step_q;
    logic [15:0]  pxc_p_q;
    logic [4:0]   pxc_hi_q, pxc_sh_q;
    logic [31:0]  lzc_reg_q, zc_reg_q, dz_rhs_q, db_clamp_q, bl_mm_val_q, bl_sf_val_q, bl_df_val_q, vs_sh_imm3_q, vs_sh_imm6_q;
    logic [31:0]  oc_cob_q, iw2_addr_q, vf_addr_q, ilp_addr_q, u8s_val_q, di_i2f_q [4];
    logic [31:0]  ga_f16_q [4];
    logic [3:0]   bsf_reg_q_pad;
    logic [4:0]   bsf_reg_q, bdf_reg_q;
    logic         bl_lt_sd_q, bl_lt_ds_q, db_lt_hi_q, db_lt_lo_q, op_draw_bad_q, clr_bw_end_q;
    logic         u8s_clamp_q, sat_lt_q;
    logic [15:0]  di_srgb_lin_q;
    logic [31:0]  di_fp_a_nxt_q;
    logic [7:0]   di_raw_b_q [4];
    logic [15:0]  clr_bw_nxt_q;
    logic [39:0]  lzc_p40_q;
    logic         lzc_dcmp_q, bl_sf_m_q, bl_df_m_q, ds_lt_q, lc_lt0_q, lc_lt1_q;
    logic         dz_scmp_q, dz_dcmp_q, msd_scmp_q, msd_dcmp_q, clr_yskip_end_q;
    logic [7:0]   dz_sop_f_q, dz_sop_d_q, dz_sop_p_q;
    logic [4:0]   oc_or3_q, oc_and3_q, oc_or2_q, oc_and2_q;
    logic [2:0]   pdn_npl_q;
    logic signed [16:0] ln_dx_abs_q, ln_dy_abs_q;
    logic [31:0]  fso_r_addr_q, fso_rp1_addr_q;
    logic         di_is8_q, di_srgb_q, di_bpp1_q, di_bpp2_q, di_bpple2_q, bx1_ge2_q;
    logic [15:0]  bx1_m2_q;
    logic [3:0]   di_bpp_q;
    logic [2:0]   di_lane_q, di_lane_p1_q;
    logic [1:0]   di_cb_q [4];

    // Pre-registered bbox ownership (2-stage) & ROP DI decode metadata & VS imm3/6 & VF/ILP addrs!
    logic [15:0] rcd_bx0_q, rcd_bx1_q, rcd_by0_q, rcd_by1_q;
    logic [12:0] rcd_t0_sum_q, rcd_t1_q;
    logic        rcd_y_ok_q, rcd_x_ok4_q;
    wire signed [63:0] ec_init64_w [3];
    wire signed [63:0] ec_edy9_w   [3];
    wire signed [63:0] ec_edy10_w  [3];
    for (genvar gci = 0; gci < 3; gci++) begin : g_ec_init_w
      wire signed [34:0] ei35_w = (ec_dpx_q[gci][32] ? 35'(edy_q[gci]) : 35'sd0) -
                                  (ec_dpy_q[gci][32] ? 35'(edx_q[gci]) : 35'sd0);
      assign ec_init64_w[gci] = {{29{ei35_w[34]}}, ei35_w};
      assign ec_edy9_w[gci]   = {{23{edy_q[gci][31]}}, edy_q[gci], 9'h0};
      assign ec_edy10_w[gci]  = {{22{edy_q[gci][31]}}, edy_q[gci], 10'h0};
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rcd_bx0_q <= '0; rcd_bx1_q <= '0; rcd_by0_q <= '0; rcd_by1_q <= '0;
        rcd_t0_sum_q <= '0; rcd_t1_q <= '0;
        rcd_y_ok_q <= 1'b0; rcd_x_ok4_q <= 1'b0;
        rcd_owns_q <= 1'b0; vs_sh_imm3_q <= '0; vs_sh_imm6_q <= '0;
        vf_addr_q <= '0; ilp_addr_q <= '0; di_fp_a_nxt_q <= '0;
        di_is8_q <= 1'b0; di_srgb_q <= 1'b0;
        di_bpp1_q <= 1'b0; di_bpp2_q <= 1'b0; di_bpple2_q <= 1'b0;
        bx1_ge2_q <= 1'b0; bx1_m2_q <= '0;
        di_bpp_q <= '0; di_lane_q <= '0; di_lane_p1_q <= '0;
        for (int c = 0; c < 4; c++) di_cb_q[c] <= '0;
      end else begin
        rcd_bx0_q    <= bx0_q; rcd_bx1_q <= bx1_q; rcd_by0_q <= by0_q; rcd_by1_q <= by1_q;
        bx1_ge2_q    <= (bx1_q >= 16'd2);
        bx1_m2_q     <= bx1_q - 16'd2;
        rcd_y_ok_q   <= (PipeCount <= 1) ? 1'b1
                      : (PipeCount == 2) ? ((rcd_by1_q[15:TS] > rcd_by0_q[15:TS]) || (rcd_by0_q[TS] == PipeId[0]))
                      : (PipeCount == 4) ? ((rcd_by1_q[15:TS] > rcd_by0_q[15:TS]) || (rcd_by0_q[TS] == PipeId[1]))
                      :                    ((rcd_by1_q[15:TS] > rcd_by0_q[15:TS]) || (rcd_by0_q[TS] == PipeId[2]));
        rcd_x_ok4_q  <= ((rcd_bx1_q[15:TS] > rcd_bx0_q[15:TS]) || (rcd_bx0_q[TS] == PipeId[0]));
        rcd_t0_sum_q <= 13'(rcd_bx0_q[15:TS]) + 13'(2'(PipeId[1:0] - rcd_bx0_q[TS+1:TS]));
        rcd_t1_q     <= 13'(rcd_bx1_q[15:TS]);
        rcd_owns_q   <= rcd_y_ok_q &&
                        ((PipeCount <= 2) ? 1'b1 :
                         (PipeCount == 4) ? rcd_x_ok4_q :
                                            (rcd_t0_sum_q <= rcd_t1_q));
        vs_sh_imm3_q <= (dr_q.ib_type == 2'd0) ? ga_vbase_q : 32'h0;
        vs_sh_imm6_q <= (dr_q.ib_type == 2'd0) ? dr_q.first_vertex : 32'(dr_q.vertex_offset);
        vf_addr_q    <= cob_rec_w[31:0] + {24'h0, ({1'b0, lc_q[2:0]} + 4'd1), 4'h0};
        ilp_addr_q   <= cob_rec_w[31:0] + {24'h0, ({1'b0, lc_q[2:0]} + 4'd1), 4'h8};
        di_bpp_q     <= f_cbpp(dr_q.ca[at_q].fmt);
        di_bpp1_q    <= (f_cbpp(dr_q.ca[at_q].fmt) == 4'd1);
        di_bpp2_q    <= (f_cbpp(dr_q.ca[at_q].fmt) == 4'd2);
        di_bpple2_q  <= (f_cbpp(dr_q.ca[at_q].fmt) <= 4'd2);
        di_is8_q     <= (f_cbpp(dr_q.ca[at_q].fmt) == 4'd8);
        di_srgb_q    <= f_is_srgb(dr_q.ca[at_q].fmt);
        di_lane_q    <= 3'(f_x_bpp(fr_px, {4'h0, f_cbpp(dr_q.ca[at_q].fmt)}));
        di_lane_p1_q <= 3'(f_x_bpp(fr_px, {4'h0, f_cbpp(dr_q.ca[at_q].fmt)})) + 3'd1;
        for (int c = 0; c < 4; c++) di_cb_q[c] <= f_cbyte(dr_q.ca[at_q].fmt, 2'(c));
        unique case (dd_q[1:0])
          2'd1: di_fp_a_nxt_q <= di_bpple2_q ? di_i2f_q[0]
                               : di_srgb_q   ? {16'h0, di_srgb_lin_q}
                                             : {24'h0, di_raw_b_q[0]};
          2'd2: di_fp_a_nxt_q <= di_bpp1_q   ? 32'h0
                               : di_bpp2_q   ? di_i2f_q[1]
                               : di_srgb_q   ? {16'h0, di_srgb_lin_q}
                                             : {24'h0, di_raw_b_q[1]};
          2'd3: di_fp_a_nxt_q <= di_bpple2_q ? 32'h0
                               : di_srgb_q   ? {16'h0, di_srgb_lin_q}
                                             : {24'h0, di_raw_b_q[2]};
          default: di_fp_a_nxt_q <= di_bpple2_q ? 32'd255
                                                : {24'h0, di_raw_b_q[3]};
        endcase
      end
    end
    function automatic logic [31:0] f_dec_i2f_fast(input logic [1:0] ch);
      if (di_bpp_q == 4'd1)
        return (ch == 2'd0) ? {24'h0, mp_res_q[{di_lane_q, 3'b0} +: 8]}
             : (ch == 2'd3) ? 32'd255 : 32'd0;
      if (di_bpp_q == 4'd2)
        return (ch == 2'd0) ? {24'h0, mp_res_q[{di_lane_q, 3'b0} +: 8]}
             : (ch == 2'd1) ? {24'h0, mp_res_q[{(di_lane_q + 3'd1), 3'b0} +: 8]}
             : (ch == 2'd3) ? 32'd255 : 32'd0;
      return (di_srgb_q && (ch != 2'd3))
          ? {16'h0, APU_SRGB_TO_LIN[mp_res_q[{fr_px[0], di_cb_q[ch], 3'b0} +: 8]]}
          : {24'h0, mp_res_q[{fr_px[0], di_cb_q[ch], 3'b0} +: 8]};
    endfunction
    wire [7:0] ga_j_off_w = (dr_q.ib_type == 2'd3) ? {2'b0, j_q}
                          : (dr_q.ib_type == 2'd1) ? {1'b0, j_q, 1'b0}
                          :                          {j_q, 2'b00};
    wire signed [63:0] lnext_edge_w [3];
    for (genvar gle = 0; gle < 3; gle++) begin : g_lnext_e
      logic signed [63:0] dl_w;
      always_comb begin
        unique case (lane_q)
          2'd0:    dl_w = 64'sd0;
          2'd1:    dl_w = ec_le_d_q[gle][1];
          2'd2:    dl_w = ec_le_d_q[gle][2];
          default: dl_w = ec_le_d_q[gle][3];
        endcase
      end
      assign lnext_edge_w[gle] = (quad_mode ? $signed(active_q.base[gle]) : ec[gle]) + dl_w;
    end
    wire [1:0] quad_mode_sel_w = (scan_skip_y || scan_wrap) ? 2'd0
                               : scan_skip_x                ? 2'd1
                               : scan_pair                  ? 2'd2 : 2'd3;
    wire bstep_gt_ndy_w = ($signed({lerr_q, 1'b0}) > -$signed({2'b0, ldy_q}));
    wire bstep_lt_dx_w  = ($signed({lerr_q, 1'b0}) <  $signed({2'b0, ldx_q}));

    // ---- the FSM ---------------------------------------------------------
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        st_q <= S_IDLE;
        ga_win_q <= '0; ga_cls_q <= '0; ga_is_int_q <= 1'b0; ga_ib_rst_q <= 1'b0;
        pri0_rst0_q <= 1'b0; pri0_rst12_q <= 1'b0; pri0_done_q <= 1'b0; pri0_step_q <= '0;
        ln_pix_drop_q <= 1'b0; bat_done_q <= 1'b0; inst_done_q <= 1'b0;
        pxc_p_q <= '0; pxc_hi_q <= '0; pxc_sh_q <= '0;
        lzc_reg_q <= '0; zc_reg_q <= '0; dz_rhs_q <= '0; lzc_p40_q <= '0; lzc_dcmp_q <= 1'b0;
        oc_cob_q <= '0; iw2_addr_q <= '0; u8s_val_q <= '0;
        bsf_reg_q <= '0; bdf_reg_q <= '0;
        bl_lt_sd_q <= 1'b0; bl_lt_ds_q <= 1'b0; db_lt_hi_q <= 1'b0; db_lt_lo_q <= 1'b0;
        op_draw_bad_q <= 1'b0; clr_bw_end_q <= 1'b0; clr_bw_nxt_q <= '0;
        u8s_clamp_q <= 1'b0; sat_lt_q <= 1'b0; bsf_reg_q_pad <= '0; di_srgb_lin_q <= '0;
        for (int c = 0; c < 4; c++) begin di_i2f_q[c] <= '0; ga_f16_q[c] <= '0; di_raw_b_q[c] <= '0; end
        db_clamp_q <= '0; bl_mm_val_q <= '0; bl_sf_val_q <= '0; bl_df_val_q <= '0;
        bl_sf_m_q <= 1'b0; bl_df_m_q <= 1'b0; ds_lt_q <= 1'b0; lc_lt0_q <= 1'b0; lc_lt1_q <= 1'b0;
        dz_scmp_q <= 1'b0; dz_dcmp_q <= 1'b0; msd_scmp_q <= 1'b0; msd_dcmp_q <= 1'b0;
        clr_yskip_end_q <= 1'b0;
        dz_sop_f_q <= '0; dz_sop_d_q <= '0; dz_sop_p_q <= '0;
        oc_or3_q <= '0; oc_and3_q <= '0; oc_or2_q <= '0; oc_and2_q <= '0; pdn_npl_q <= '0;
        ln_dx_abs_q <= '0; ln_dy_abs_q <= '0;
        fso_r_addr_q <= '0; fso_rp1_addr_q <= '0;
        dr_q <= '{op: APU_RAST_OP_NONE, default: '0}; desc_q <= '{default: '0}; push_n_q <= '0; push_q <= '0;
        wid_q <= '0; robust_q <= '0; code_q <= '0;
        scr_ok_q <= 1'b0;
        vsi_q <= '0; vso_q <= '0; vso0_q <= '0; fsi_q <= '0; fso_q <= '0; fso1_q <= '0;
        mp_acked_q <= 1'b0; mp_we_q <= 1'b0; mp_addr_q <= '0;
        mp_data_q <= '0; mp_strb_q <= '0; mp_res_q <= '0;
        mp_ret_q <= S_IDLE;
        wq_v_q <= 2'b00; wq_fsi_q <= '0; wq_acked_q <= 1'b0;
        wq_addr_q[0] <= '0; wq_addr_q[1] <= '0;
        wq_data_q[0] <= '0; wq_data_q[1] <= '0;
        wq_strb_q[0] <= '0; wq_strb_q[1] <= '0;
        fp_kind_q <= '0; fp_o_q <= '0; fp_mod_q <= 1'b0;
        fp_a_q <= '0; fp_b_q <= '0; fp_c_q <= '0; fp_res_q <= '0;
        fp2_o_q <= '0; fp2_mod_q <= 1'b0;
        fp2_a_q <= '0; fp2_b_q <= '0; fp2_c_q <= '0; fp2_iss_q <= 1'b0;
        fp3_o_q <= '0; fp4_o_q <= '0; fp3_mod_q <= 1'b0; fp4_mod_q <= 1'b0;
        fp3_a_q <= '0; fp3_b_q <= '0; fp3_c_q <= '0; fp3_iss_q <= 1'b0;
        fp4_a_q <= '0; fp4_b_q <= '0; fp4_c_q <= '0; fp4_iss_q <= 1'b0;
        fp_ret_q <= S_IDLE; fp_iss_q <= 1'b0;
        ik_q <= '0; rsd_q <= 1'b0; rdiv_q <= 1'b0;
        tv_v_q <= '0; tv_st_q <= '0; vdiv_q <= 1'b0; vw1_pre_q <= '0;
        split_hold_q <= 1'b0;
        cy_q <= '0; cx_q <= '0; clr_s_q <= '0;
        clr_blen_q <= '0; clr_brem_q <= '0; clr_baddr_q <= '0;
        clr_mp_out_q <= 1'b0;
        vphw_q <= '0; vphh_q <= '0; vpdz_q <= '0;
        inst_q <= '0; bat_q <= '0; nv_q <= '0; j_q <= '0; a_q <= '0;
        lstip_q <= '0; lstip_sub_q <= '0; lstip_bit_q <= '0;
        gdiv_q_q <= '0; gdiv_r_q <= '0; gdiv_d_q <= '0; gdiv_i_q <= '0; gdiv_v_q <= 1'b0;
        lw_px_q <= 7'd1; lw_off_q <= '0; lw_lo_q <= '0; lw_hi_q <= '0;
        lw_xmaj_q <= 1'b1; prim_layer_q <= '0; prim_vp_q <= '0;
        msaa_cov_q <= 4'hF; msaa_s_q <= 2'd0;
        ms_dpass_q <= 4'h0; ms_dran_q <= 1'b0; ms_c_s_q <= 2'd0;
        ms_blend_q <= 1'b0; ms_lop_q <= 1'b0; ms_a2c_q <= 4'hF;
        i_q <= '0; t_q <= '0; ib_i <= '0; win_q <= '0; wn_q <= '0;
        ga_burst_q <= 1'b0;
        caddr_q <= '0; gbase_q <= '0; gsize_q <= '0; csz_q <= '0;
        gret_q <= S_IDLE;
        conv_q <= '0; c_q <= '0;
        for (int v = 0; v < 3; v++) begin
          pos_q[v] <= '0; vrw_q[v] <= '0; vz_q[v] <= '0;
          vxi_q[v] <= '0; vyi_q[v] <= '0;
          vnd_q[v][0] <= '0; vnd_q[v][1] <= '0; vnd_q[v][2] <= '0;
          ex_q[v] <= '0; ey_q[v] <= '0; edx_q[v] <= '0; edy_q[v] <= '0;
          e_q[v] <= '0; lam_q[v] <= '0; pv_q[v] <= '0;
          ec_row_q[v] <= '0; ec_q[v] <= '0;
          ec_dpx_q[v]  <= '0; ec_dpy_q[v]  <= '0;
          ec_edx3_q[v] <= '0; ec_edy3_q[v] <= '0;
          ec_term_q[v] <= '0;
        end
        ec_arm_q <= 1'b0; ec_prep_q <= 1'b0; ec_drain_q <= 1'b0; ec_cnt_q <= '0;
        area_arm_q <= 1'b0;
        tl_q <= '0; area_q <= '0; shf_q <= '0; rcpa_q <= '0;
        vsw_q <= 1'b0;
        bx0_q <= '0; bx1_q <= '0; by0_q <= '0; by1_q <= '0;
        sx_q <= '0; sy_q <= '0; p_q <= '0; base_q <= '0;
        brk_q <= '0; ln_q <= 1'b0; poly_ln_q <= 1'b0; poly_pt_q <= 1'b0;
        // TP5 reuse state
        mi_q <= '0; vt_w <= '0; vt_m <= '0; vt_j <= '0; vt_e <= '0;
        vt_os <= '0; vt_ib <= '0; vt_gen <= '0; vt_filled_q <= '0; ec_s2_q <= 1'b0; ec_s3_q <= 1'b0;
        db_done_q <= 1'b0;
        for (int b = 0; b < 2; b++) begin
          for (int i = 0; i < 3; i++) ds_vz_q[b][i] <= '0;
          ds_span_q[b] <= '0;
        end
        f_q <= '0; nf_q <= '0;
        wr_bank_q <= 1'b0; pend_bank_q <= 1'b0; pend_v_q <= 1'b0;
        dnf_q <= '0; dret_q <= S_IDLE;
        fsi1_q <= '0;
        rs_q <= '0; frag_invw_q <= '0; fz_q <= '0; lc_q <= '0;
        lz_q <= '0; lzdone_q <= 1'b0; bat_front_q <= 1'b0;
        for (int i = 0; i < FSB; i++) begin
          for (int b = 0; b < 2; b++) begin
            fsxy_q[b][i] <= '0; fs_help_q[b][i] <= 1'b0; fsz_q[b][i] <= '0;
            fs_msaa_q[b][i] <= '0;
          end
        end
        for (int v = 0; v < 3; v++)
          for (int l = 0; l < 8; l++)
            for (int c = 0; c < 4; c++) var_q[v][l][c] <= '0;
        varm_q <= '0;
        lane_q <= '0; help_q <= 1'b0; px_q <= '0; py_q <= '0;
        front_q <= 1'b0;
        for (int v = 0; v < 3; v++) begin
          oc_q[v] <= '0; gw_q[v] <= '0;
        end
        cpm_q <= '0; cpl_q <= '0; cn_q <= '0; co_q <= '0;
        ce_q <= '0; ceb_q <= '0; cib_q <= '0; cob_q <= '0;
        clp_q <= '0; ctp_q <= '0;
        cmap_q <= 1'b0; cslot_q <= 1'b0; cemitb_q <= 1'b0;
        for (int v = 0; v < 9; v++) begin
          cpos_q[v] <= '{default: '0};
          cdis_q[v] <= '0;
        end
        cin_q <= '0;
        cva_q <= '{default: '0}; cvb_q <= '{default: '0};
        ctt_q <= '0; clip_q <= 1'b0; cfan_q <= '0; cpn_q <= '0;
        dz_q <= '0; lzc_u16_q <= '0;
        r_q <= '0; at_q <= '0;
        src_q <= '0; src1_q <= '0; dst_q <= '0; res_q <= '0;
        sf_q <= '0; df_q <= '0; bm1_q <= '0; bm2_q <= '0; omd3_q <= '0;
        dd_q <= '0; dcv_q <= '0;
        flr_q <= S_IDLE;
        shd_q <= 1'b0; shdp_q <= '0; shv_q <= 1'b0;
        fshd_q <= 1'b0; fsdp_q <= '0;
        tb_valid_q <= 1'b0; tb_tx_q <= '0; tb_ty_q <= '0;
        perf_hiz_rej_q <= '0;
        perf_tess_prims_q <= '0; perf_gs_prims_q <= '0;
        perf_gs_verts_q <= '0; perf_gs_clamped_q <= 1'b0;
        gs_idx_q <= '0; gs_wait_q <= '0;
        tess_start_q <= 1'b0; gs_start_q <= 1'b0;
        gs_emit_q <= 1'b0; gs_endp_q <= 1'b0;
        fe_src_q <= 1'b0; fe_bv_q <= 1'b0; fe_dc_q <= 1'b0; fe_fl_q <= 1'b0;
        fe_rdy_q <= 1'b0; fe_flt_q <= 1'b0; fe_dsc_q <= 1'b0;
        fe_vso_q <= '0; fe_brk_q <= '0; fe_nv_q <= '0;
        fe_tb_q <= 1'b0; clp_rd_q <= 1'b0;
        tb_peer_q <= 1'b0; eob_sent_q <= 1'b0;
        push_eob_q <= 1'b0; push_ret_q <= S_PR_I0;
        done_o <= 1'b0; done_pl_o <= '0;
      end else begin
        area_arm_q <= 1'b0;
        if (HasPixBe) begin
          ec_s2_q <= ec_prep_q;
          ec_s3_q <= ec_s2_q;
          for (int k = 0; k < 3; k++) begin
            ec_term_q[k] <= f_ec_dib_sel(edx_q[k], ec_edx3_q[k], ec_dpy_q[k][31:30]) -
                            f_ec_dib_sel(edy_q[k], ec_edy3_q[k], ec_dpx_q[k][31:30]);
          end
          if (ec_arm_q) begin
            ec_arm_q   <= 1'b0;
            ec_prep_q  <= 1'b1;
            ec_drain_q <= 1'b0;
            ec_cnt_q   <= '0;
            for (int k = 0; k < 3; k++) begin
              ec_dpx_q[k]  <= 33'(ec_dpx0_w[k]);
              ec_dpy_q[k]  <= 33'(ec_dpy0_w[k]);
              ec_edx3_q[k] <= (34'(edx_q[k]) <<< 1) + 34'(edx_q[k]);
              ec_edy3_q[k] <= (34'(edy_q[k]) <<< 1) + 34'(edy_q[k]);
            end
          end else if (ec_prep_q) begin
            ec_prep_q  <= 1'b0;
            ec_drain_q <= 1'b0;
            ec_cnt_q   <= 5'd15;
            for (int k = 0; k < 3; k++) begin
              ec_row_q[k] <= ec_init64_w[k];
              ec_q[k]     <= ec_init64_w[k];
              ec_dpx_q[k] <= {ec_dpx_q[k][30:0], 2'b00};
              ec_dpy_q[k] <= {ec_dpy_q[k][30:0], 2'b00};
            end
          end else if (ec_cnt_q != 5'd0) begin
            ec_cnt_q   <= ec_cnt_q - 5'd1;
            ec_drain_q <= (ec_cnt_q == 5'd1);
            for (int k = 0; k < 3; k++) begin
              ec_row_q[k] <= (ec_row_q[k] <<< 2) + 64'(ec_term_q[k]);
              ec_q[k]     <= (ec_row_q[k] <<< 2) + 64'(ec_term_q[k]);
              ec_dpx_q[k] <= {ec_dpx_q[k][30:0], 2'b00};
              ec_dpy_q[k] <= {ec_dpy_q[k][30:0], 2'b00};
            end
          end else if (ec_drain_q) begin
            ec_drain_q <= 1'b0;
            for (int k = 0; k < 3; k++) begin
              ec_row_q[k] <= (ec_row_q[k] <<< 2) + 64'(ec_term_q[k]);
              ec_q[k]     <= (ec_row_q[k] <<< 2) + 64'(ec_term_q[k]);
            end
          end
        end
        if (quad_mode && (walk_q || st_q == S_SCAN) && !slot_valid_q && !scan_end) begin
          unique case (quad_mode_sel_w)
            2'd0: begin
              sy_q <= scan_skip_y ? 16'(sy_strip_nxt_w) : (sy_q + 16'd2);
              sx_q <= bx0_q & ~16'd1;
              for (int k = 0; k < 3; k++) begin
                ec_row_q[k] <= ec_row_q[k] + ec_yskip_delta_w[k];
                ec_q[k]     <= ec_row_q[k] + ec_yskip_delta_w[k];
              end
            end
            2'd1: begin
              sx_q <= 16'(sx_skip_w);
              for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_xskip_delta_w[k];
            end
            2'd2: begin
              sx_q <= sx_q + 16'd4;
              for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_edy10_w[k];
            end
            default: begin
              sx_q <= sx_q + 16'd2;
              for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_edy9_w[k];
            end
          endcase
        end
        done_o <= 1'b0;
        if (sh_done_i) begin
          // FP6: route graphics-wave dones by pseudo-ctype so a pending
          // FS frag-batch wave and an in-flight VS wave never collide on
          // the single done port (the overlap makes both able to be
          // outstanding at once).
          if (sh_done_pl_i.work_id == APU_SH_WORK_FS) begin
            fshd_q <= 1'b1; fsdp_q <= sh_done_pl_i;
          end else begin
            shd_q <= 1'b1; shdp_q <= sh_done_pl_i;
          end
        end
        // RP4 write-behind queue sequencing: pop the accepted head on
        // its response (entry 1, if valid, becomes the new head and
        // must be accepted afresh), else mark the head accepted when
        // the port takes it.  t_wq calls inside the case below issue
        // their assignments after this block, so a same-cycle push
        // overrides the tail slots and valid bits while the pop's
        // head shift still lands.
        if (wq_pop) begin
          wq_v_q <= {1'b0, wq_v_q[1]};
          wq_fsi_q <= {1'b0, wq_fsi_q[1]};
          wq_addr_q[0] <= wq_addr_q[1];
          wq_data_q[0] <= wq_data_q[1];
          wq_strb_q[0] <= wq_strb_q[1];
          wq_acked_q <= 1'b0;
        end else if (!RopWcEn && wq_v_q[0] && !wq_acked_q && mp_req_ready_i)
          wq_acked_q <= 1'b1;
        // FP10-B: invalidate tile tracking on each accepted work record,
        // then (re)anchor the active 16x16 tile on the first depth-path
        // state that sees a different tile.  tile_clear_i has priority
        // over dep_we that cycle, so the anchor pixel is conservatively
        // left un-recorded — it only delays hiz_full, never false-culls.
        if (TileBufEn) begin
          if (st_q == S_IDLE && work_valid_i)
            tb_valid_q <= 1'b0;
          if (tb_anchor_w) begin
            tb_tx_q    <= tb_atx_w;
            tb_ty_q    <= tb_aty_w;
            tb_valid_q <= 1'b1;
          end
        end
        // ---- Wave-7 front-end broadcast pulse + Pipe>0 capture --------
        // PipeId==0 pulses fe_bv_q exactly once per batch: fe_src_q is set
        // at S_DR_BATCH and the FIRST arrival at a commit state
        // (S_PR_I0/S_BATNEXT/S_FIN_BAD) fires the pulse and clears it, so
        // per-primitive S_PR_I0 re-entries during assembly and every
        // front-end S_MPW detour are handled uniformly.  fe_dc_q/fe_fl_q
        // record whether the commit skipped assembly (discard/zero-output)
        // or faulted.  PipeId>0 free-runs the capture on fe_bat_valid_i
        // (immune to any state skew); S_FE_WAIT consumes fe_rdy_q.
        fe_bv_q <= 1'b0; fe_dc_q <= 1'b0; fe_fl_q <= 1'b0;
        if (fe_src_q && (st_q == S_PR_I0 || st_q == S_BATNEXT ||
                         st_q == S_FIN_BAD)) begin
          fe_bv_q  <= 1'b1;
          fe_dc_q  <= (st_q == S_BATNEXT);
          fe_fl_q  <= (st_q == S_FIN_BAD);
          fe_src_q <= 1'b0;
          // Wave-10B: peers consume post-setup descriptors only when this
          // batch committed to real primitive assembly (S_PR_I0) on a
          // broadcastable triangle draw — discard/fault commits leave them
          // on the Wave-7/9 path, so no eob is owed.  eob_sent_q re-arms
          // the single end-of-batch token for the coming S_BATNEXT.
          tb_peer_q  <= (st_q == S_PR_I0) && bcast0_w;
          eob_sent_q <= 1'b0;
        end
        if (fe_peer_w && fe_bat_valid_i) begin
          fe_rdy_q <= 1'b1;
          fe_vso_q <= fe_vso_base_i;
          fe_brk_q <= fe_brk_i;
          fe_nv_q  <= fe_nv_i;
          fe_flt_q <= fe_fault_i;
          fe_dsc_q <= fe_discard_i;
          fe_tb_q  <= fe_tri_bcast_i;
        end
        // FP6 decoupled drain handoff: the pending batch's FS wave has
        // reported OK and no drain is active — snapshot it into the
        // drain registers (g_drain) and release pend_v_q immediately so
        // frag production for the NEXT batch overlaps the i_drain read/
        // write drain.  Placed before the case so a same-cycle S_FLUSH
        // re-pend (pend_v_q<=1) still wins; robust_q accumulates exactly
        // once here (S_FS_WAIT no longer adds it on the drain path).
        if (drain_handoff) begin
          pend_v_q <= 1'b0;
          fshd_q   <= 1'b0;
          robust_q <= robust_q + fsdp_q.robust;
        end
        // Cut D: background vertex 1/w divider capture + hygiene clear.
        // vdiv_q arms when S_T0R / S_TVP launches a DIV(1.0,
        // pos_q[v+1][3]) on i_dsq; the divide runs concurrently with the
        // i_fma/i_cvt transform stream.  Placed BEFORE the case so that on
        // the cycle dq_ov lands, a same-cycle S_TVP next-vertex transition
        // can still re-arm vdiv_q<=1 for the following divide (its
        // assignment is later in NBA order and wins).  vrw_q[tv_v_q+1]
        // uses the pre-increment tv_v_q — the vertex whose divide just
        // completed is always tv_v_q+1 (the in-flight divide targets the
        // next vertex).  The else-if clears vdiv_q on every non-transform
        // state so an abnormal S_FIN_BAD/S_IDLE exit cannot leak a stale
        // arm into the next draw (S_T0R/S_TVP re-arm it later in the case).
        if (vdiv_q && dq_ov) begin
          vrw_q[tv_v_q + 2'd1] <= dq_res;
          vdiv_q <= 1'b0;
        end else if (!(st_q inside {S_TVP_A, S_TVP})) begin
          vdiv_q <= 1'b0;
        end
        // split_hold_q survives an S_F_W0 XY stall only until the push is
        // accepted (or the fragment leaves W0); clear it in every other case.
        if (!fma_stall_w && (st_eff != S_F_W0 || (coord_ready_w && !frag_bank_hold_w))) split_hold_q <= 1'b0;
        // Keep the tag with the held FMA operands until the second write
        // is accepted. S_F_V0 can arm a new tag later in this same block.
        if (!fma_stall_w && (!(st_eff inside {S_F_VW0,S_F_VW1}) || wq_ok)) vw1_pre_q <= 2'd0;
        unique case (st_eff)
          // ============================================================
          S_IDLE: begin
            if (work_valid_i) begin
              dr_q <= rd_i;
              // Non-shader failures have no instruction location. Stage
              // shader diagnostics in the idle completion payload.
              done_pl_o.pc <= '0;
              done_pl_o.wave <= '0;
              desc_q <= desc_i;
              push_n_q <= push_n_i;
              push_q <= push_i;
              wid_q <= wid_q + 32'd1;
              robust_q <= '0;
              shd_q <= 1'b0; fshd_q <= 1'b0;
              if (rd_i.op == APU_RAST_OP_DRAW) begin
                vt_gen <= vt_gen + 31'd1;
                vt_filled_q <= '0;
              end
              if (BatPipeEn && GeomFeOnly && scr_ok_q)
                vso_q <= vso0_q;
              if (!scr_ok_q) st_q <= S_ALLOC;
              else           st_q <= S_OP;
            end
          end
          // ---- one-time private scratch allocation ---------------------
          S_ALLOC:
            if (pg_req_ready_i) st_q <= S_ALLOC_W;
          S_ALLOC_W:
            if (pg_cpl_valid_i) begin
              if (pg_cpl_i.status == APU_VGPAGES_OK) begin
                scr_ok_q <= 1'b1;
                // R3 note: the on-chip record store (apmem tc_sram
                // fast-path) is implemented but NOT yet activated —
                // the carve stays on its dynamic ALLOC_PRIV base until
                // the record aperture window is plumbed to apmem (the
                // fixed high-window re-point was reverted: it forced
                // every bypass-apmem memory model to cover a 128 MiB-
                // scale aperture offset the small unit benches cannot
                // afford).  See .cache/apu-perf/r3-brief.md.
                vsi_q <= pg_cpl_i.base + 32'(OFF_VSI);
                vso_q <= pg_cpl_i.base + 32'(OFF_VSO);
                vso0_q <= pg_cpl_i.base + 32'(OFF_VSO);
                fsi_q <= pg_cpl_i.base + 32'(OFF_FSI);
                fsi1_q <= pg_cpl_i.base + 32'(OFF_FSI1);
                fso_q <= pg_cpl_i.base + 32'(OFF_FSO);
                fso1_q <= pg_cpl_i.base + 32'(OFF_FSO1);
                clp_q <= pg_cpl_i.base + 32'(OFF_CLP);
                ctp_q <= pg_cpl_i.base + 32'(OFF_CTP);
                st_q <= S_OP;
              end else begin
                code_q <= APU_SH_DONE_FAULT;
                st_q <= S_FIN_BAD;
              end
            end
          // ---- opcode dispatch -----------------------------------------
          S_OP: begin
            unique case (dr_q.op)
              APU_RAST_OP_CLEAR: begin
                cy_q <= '0; cx_q <= '0; clr_s_q <= '0;
                if ((!dr_q.da_valid && !dr_q.ca_valid[0]) ||
                    !fmt_ok || clr_w == 16'd0 || clr_h == 16'd0) begin
                  code_q <= APU_SH_DONE_UNSUPPORTED;
                  st_q   <= S_FIN_BAD;
                end else if (GeomFeOnly) begin
                  st_q <= S_FIN_OK;
                end else if (clr_rdy_q) begin
                  st_q <= S_CLR_X;
                end
              end
              APU_RAST_OP_DRAW: begin
                op_draw_bad_q <= ordered_bad || (dr_q.topology > 8'd10) ||
                                 (!topo_list_w && dr_q.vertex_count > 32'(VSB)) ||
                                 (dr_q.ib_type != 2'd0 && dr_q.ib_size == 32'd0) ||
                                 ca_fmt_bad ||
                                 (dr_q.da_valid && !f_dfmt_ok(dr_q.da.fmt)) ||
                                 ca_noblend || ca_blend_bad ||
                                 (dr_q.logic_op_en && ca_subw);
                st_q <= S_OP_DRAW;
              end
              default: begin
                code_q <= APU_SH_DONE_UNSUPPORTED;
                st_q <= S_FIN_BAD;
              end
            endcase
          end
          S_OP_DRAW: begin
            if (op_draw_bad_q) begin
              code_q <= APU_SH_DONE_UNSUPPORTED;
              st_q   <= S_FIN_BAD;
            end else if (dr_q.vertex_count == 32'd0 || dr_q.instance_count == 32'd0) begin
              st_q <= S_FIN_OK;
            end else begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
              fp_a_q    <= act_vp_w.w;
              fp_b_q    <= 32'h3F000000;
              fp_ret_q  <= S_DR_HW;
              t_fpgo();
            end
          end
          // ---- CLEAR: 8-byte beats across the clear target --------
          S_CLR_X: begin
            if (PipeCount > 1 && !f_pipe_owns_y(cy_q)) begin
              cx_q            <= '0;
              clr_yskip_end_q <= (clr_strip_nxt_w >= {16'h0, clr_h});
              st_q            <= S_CLR_YSKIP;
            end
            // Wave-9: cx_q's 8-byte beat sits inside a non-owned 16-px X
            // tile — skip to the next tile boundary in one cycle.  A beat
            // never straddles a tile boundary (tile size 2*clr_bpp is a
            // power of two and beats are tile-aligned), so checking the
            // first pixel's x[4] via clr_cpx_w owns the whole beat.  When
            // the next boundary reaches the row's byte end, the rest of
            // the row is all non-owned -> take S_CLR_N's row-end advance.
            // PipeCount<=2 folds f_pipe_owns_x to 1 -> dead logic.
            else if (PipeCount > 2 && !f_pipe_owns_x(16'(clr_cpx_w))) begin
              if (clr_xtile_by >= clr_rowb) begin
                cx_q <= '0;
                st_q <= S_CLR_Y;
              end else begin
                cx_q <= 16'(clr_xtile_b);
                st_q <= S_CLR_X;
              end
            end
            else if (clr_burst_go) begin
              if (wq_empty_w) begin
                clr_blen_q   <= 4'(clr_blen_x_w);
                clr_brem_q   <= 4'(clr_blen_x_w);
                clr_baddr_q  <= clr_addr_w;
                clr_mp_out_q <= 1'b1;
                st_q         <= S_CLR_B;
              end
            end else if (wq_ok) begin
              t_wq(clr_addr_w,
                   clr_pix_q,
                   (clr_rowb - {16'h0, cx_q, 3'h0} >= 32'd8)
                   ? 8'hFF
                   : 8'hFF >> (4'd8 - 4'(clr_rowb -
                                        {16'h0, cx_q, 3'h0})));
              st_q <= S_CLR_N;
            end
          end
          S_CLR_B: begin
            clr_bw_end_q <= (({1'b0, cx_q} + {13'h0, clr_blen_q}) >= clr_row_beats_q);
            clr_bw_nxt_q <= cx_q + {12'h0, clr_blen_q};
            if (mp_req_ready_i) begin
              if (clr_brem_q == 4'd1) st_q <= S_CLR_BW;
              else                    clr_brem_q <= clr_brem_q - 4'd1;
            end
          end
          S_CLR_BW: begin
            if (mp_rsp_valid_i) begin
              clr_mp_out_q <= 1'b0;
              cx_q         <= clr_bw_end_q ? 16'h0   : clr_bw_nxt_q;
              st_q         <= clr_bw_end_q ? S_CLR_Y : S_CLR_X;
            end
          end
          S_CLR_YSKIP: begin
            if (clr_yskip_end_q) begin
              if (clr_more) begin
                clr_s_q <= clr_s_q + 2'd1;
                cy_q    <= '0;
                st_q    <= S_CLR_X;
              end else begin
                st_q <= S_FIN_OK;
              end
            end else begin
              cy_q <= 16'(clr_strip_nxt_w);
              st_q <= S_CLR_X;
            end
          end
          S_CLR_N: begin
            if (({1'b0, cx_q} + 17'd1) >= clr_row_beats_q) begin
              cx_q <= '0;
              st_q <= S_CLR_Y;
            end else begin
              cx_q <= cx_q + 16'd1;
              st_q <= S_CLR_X;
            end
          end
          S_CLR_Y: begin
            if (cy_q == clr_h_m1_q) begin
              if (clr_more) begin
                clr_s_q <= clr_s_q + 2'd1;
                cy_q    <= '0;
                st_q    <= S_CLR_X;
              end else begin
                st_q <= S_FIN_OK;
              end
            end else begin
              cy_q <= cy_q + 16'd1;
              st_q <= S_CLR_X;
            end
          end
          // ---- DRAW: viewport constants --------------------------------
          S_DR_HW: begin
            vphw_q <= fp_res_q;
            fp_a_q <= act_vp_w.h; fp_b_q <= 32'h3F000000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_DR_HH; t_fpgo();
          end
          S_DR_HH: begin
            vphh_q <= fp_res_q;
            fp_a_q <= '0;
            fp_b_q <= act_vp_w.maxz; fp_c_q <= act_vp_w.minz;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1; // SUB b-c
            fp_ret_q <= S_DR_DZ; t_fpgo();
          end
          S_DR_DZ: begin
            vpdz_q <= fp_res_q;
            inst_q <= dr_q.first_instance;
            bat_q <= '0;
            st_q <= S_DR_BATCH;
          end
          // ---- batch / gather ------------------------------------------
          S_DR_BATCH: begin
            if (!topo_list_w)
              // strips and fans stay in one vertex batch (≤63)
              nv_q <= 6'(dr_q.vertex_count[5:0]);
            else
              // point/line/triangle lists: independent primitives, so
              // batch boundaries fall on a primitive multiple (BatchV:
              // 63 points/triangles, 62 line-list vertices)
              nv_q <= 6'((dr_q.vertex_count - bat_q >= 32'(batch_v_w))
                         ? batch_v_w : dr_q.vertex_count - bat_q);
            j_q <= '0;
            brk_q <= '0;
            // TP5: packed-miss count restarts each batch; vt_gen is
            // per-draw so it deliberately persists across batches.
            mi_q <= '0;
            base_q <= '0;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] rast batch nv=%0d vb0={b=%08x s=%08x st=%0d} a0={v=%0d b=%0d f=%0d o=%0d} a1={v=%0d b=%0d f=%0d o=%0d} t=%0t",
                     dr_q.vertex_count - bat_q, dr_q.vb_base[0],
                     dr_q.vb_size[0], dr_q.vb_stride[0],
                     dr_q.attr[0].valid, dr_q.attr[0].binding,
                     dr_q.attr[0].fmt, dr_q.attr[0].offset,
                     dr_q.attr[1].valid, dr_q.attr[1].binding,
                     dr_q.attr[1].fmt, dr_q.attr[1].offset, $time);
`endif
// pragma translate_on
            // Wave-7/35: a broadcast consumer parks in S_FE_WAIT for the
            // producer's fe_bat_valid; only the producer (fe_prod_w) marks
            // fe_src_q so it alone pulses fe_bat_valid_o.  The GeomFeOnly
            // producer front-ends EVERY draw (broadcastable or not), so a
            // PixBeMode pixel pipe always consumes — fe_tb_q then picks
            // S_PR_WAIT (broadcastable) vs S_PR_I0 assembly (fallback).
            // PipeCount<=1 -> S_GA_ISET, fe_src_q tied 0 (dead, identical).
            st_q     <= fe_peer_w ? S_FE_WAIT : S_GA_ISET;
            fe_src_q <= fe_prod_w;
          end
          // Wave-7: PipeId>0 waits here for Pipe 0's fe_bat_valid broadcast
          // (fe_rdy_q + fe_*_q were captured free-running, so any 1-cycle
          // skew is absorbed).  On consume it adopts Pipe 0's vso/brk/nv
          // and rejoins primitive assembly — or skips it on discard, or
          // finishes clean on a Pipe-0 front-end fault (the cluster merges
          // Pipe 0's error payload into done_pl_o).
          S_FE_WAIT: begin
            if (fe_rdy_q) begin
              fe_rdy_q <= 1'b0;
              if (fe_flt_q) begin
                st_q <= S_FIN_OK;
              end else begin
                nv_q   <= fe_nv_q;
                brk_q  <= fe_brk_q[62:0];
                vso_q  <= fe_vso_q;
                p_q    <= '0; base_q <= '0; f_q <= '0;
                // Wave-10B: a broadcast triangle batch skips primitive
                // assembly entirely — the peer pops Pipe0's post-setup
                // descriptors in S_PR_WAIT instead of running S_PR_I0.
                st_q   <= fe_dsc_q ? S_BATNEXT :
                         (fe_tb_q ? S_PR_WAIT : S_PR_I0);
              end
            end
          end
          S_GA_ISET: begin
            ib_i <= $signed(ga_vbase_q + {26'h0, j_q});
            if (dr_q.ib_type == 2'd0) begin
              a_q  <= '0;
              st_q <= S_GA_ATTR;
            end else begin
              caddr_q <= {ga_ib_baddr_q[63:32], (ga_ib_baddr_q[31:0] + {24'h0, ga_j_off_w})};
              csz_q   <= (dr_q.ib_type == 2'd3) ? 5'd1 :
                         (dr_q.ib_type == 2'd1) ? 5'd2 : 5'd4;
              gbase_q <= dr_q.ib_base;
              gsize_q <= dr_q.ib_size;
              gret_q  <= S_GA_IBX;
              st_q    <= S_GA_RD;
            end
          end
          S_GA_IBX: begin
            ga_ib_rst_q <= dr_q.restart && (dr_q.ib_type != 2'd0) &&
                           ((dr_q.ib_type == 2'd3 && win_q[8*caddr_q[2:0] +: 8]  == 8'hFF) ||
                            (dr_q.ib_type == 2'd1 && win_q[8*caddr_q[2:0] +: 16] == 16'hFFFF) ||
                            (dr_q.ib_type == 2'd2 && win_q[8*caddr_q[2:0] +: 32] == 32'hFFFF_FFFF));
            ib_i  <= vt_cur_ib;
            vt_ib <= vt_cur_ib;
            vt_e  <= f_vt_ent(vt_cur_ib);
            st_q  <= S_GA_IBXB;
          end
          S_GA_IBXB: begin
            if (ga_ib_rst_q) begin
              brk_q[j_q] <= 1'b1;
              if (j_q + 6'd1 >= nv_q) st_q <= S_VS_ISS;
              else begin
                j_q  <= j_q + 6'd1;
                st_q <= S_GA_ISET;
              end
            end else begin
              brk_q[j_q] <= 1'b0;
              if (reuse_en && j_q < nv_q) begin
                mp_addr_q  <= vt_e_tag_w;
                mp_we_q    <= 1'b0;
                mp_data_q  <= '0;
                mp_strb_q  <= '0;
                mp_ret_q   <= S_VT_TAG;
                mp_acked_q <= 1'b0;
                // Draw mask mux: one packed-bit select on the FSM
                // next-state; cold slots take S_VT_MISS with no SRAM read.
                st_q <= vt_filled_q[VtBits'(f_vt_ent(vt_cur_ib))] ? S_MPW : S_VT_MISS;
              end else begin
                a_q <= '0;
                st_q <= S_GA_ATTR;
              end
            end
          end
          // ---- attribute gather -----------------------------------------
          S_GA_ATTR: begin
            if (j_q >= nv_q) begin
              st_q <= S_VS_ISS;
            end else if (!dr_q.attr[a_q].valid) begin
              if (a_q == 4'd15) begin
                a_q <= '0;
                st_q <= S_GA_S8A;   // slot-8 write ends vertex j
              end
              else a_q <= a_q + 4'd1;
            end else if (!attr_ok) begin
              // valid flag set but unknown format -> honest refusal
              code_q <= APU_SH_DONE_UNSUPPORTED;
              st_q <= S_FIN_BAD;
            end else if (ga_div_slow_w) begin
              // Rare arbitrary non-pow2 vb_div: 32-cycle restoring shift-sub (0 comb '/')
              gdiv_q_q <= ga_inst_delta_w;
              gdiv_r_q <= '0;
              gdiv_d_q <= dr_q.vb_div[a_bnd];
              gdiv_i_q <= '0;
              st_q     <= S_GA_DIV;
            end else begin
              gdiv_v_q    <= 1'b0;
              caddr_q     <= dr_q.vb_base[a_bnd] + ga_voff_w + a_off;
              csz_q       <= f_asz(a_fmt);
              gbase_q     <= dr_q.vb_base[a_bnd];
              gsize_q     <= dr_q.vb_size[a_bnd];
              ga_is_int_q <= f_is_int(a_fmt);
              gret_q      <= S_GA_CVT0;
              st_q        <= S_GA_RD;
            end
          end
          S_GA_DIV: begin
            gdiv_r_q <= !gdiv_dif_w[32] ? gdiv_dif_w[31:0] : gdiv_sh_w[63:32];
            gdiv_q_q <= !gdiv_dif_w[32] ? (gdiv_sh_w[31:0] | 32'd1) : gdiv_sh_w[31:0];
            if (gdiv_i_q == 6'd31) begin
              gdiv_v_q <= 1'b1;
              st_q     <= S_GA_ATTR;
            end else begin
              gdiv_i_q <= gdiv_i_q + 6'd1;
            end
          end
          // shared small window read (1..3 words) into win_q; bounds
          // checked against [gbase, gbase+gsize) — OOB reads a zero
          // window and counts robust
          S_GA_RD: begin
            if (g_oob) begin
              win_q <= '0;
              robust_q <= robust_q + 32'd1;
              st_q <= gret_q;
            end else begin
              wn_q <= 2'((caddr_q[2:0] + csz_q + 5'd7) >> 3) - 2'd1;
              i_q <= '0;
              win_q <= '0;
              mp_we_q <= 1'b0;
              mp_addr_q <= {32'h0, caddr_q[31:3], 3'h0};
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_GA_RD;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          S_GA_CVT0: begin
            ga_win_q <= 128'(win_q >> {caddr_q[2:0], 3'b0});
            unique case (a_fmt)
              APU_RAST_VF_R8_UNORM,  APU_RAST_VF_RG8_UNORM,
              APU_RAST_VF_RGB8_UNORM,APU_RAST_VF_RGBA8_UNORM,
              APU_RAST_VF_R8_SNORM,  APU_RAST_VF_RG8_SNORM,
              APU_RAST_VF_RGB8_SNORM,APU_RAST_VF_RGBA8_SNORM: ga_cls_q <= 3'd0;
              APU_RAST_VF_R16_UNORM,  APU_RAST_VF_RG16_UNORM,
              APU_RAST_VF_RGB16_UNORM,APU_RAST_VF_RGBA16_UNORM,
              APU_RAST_VF_R16_SNORM,  APU_RAST_VF_RG16_SNORM,
              APU_RAST_VF_RGB16_SNORM,APU_RAST_VF_RGBA16_SNORM: ga_cls_q <= 3'd1;
              APU_RAST_VF_R16_SFLOAT,  APU_RAST_VF_RG16_SFLOAT,
              APU_RAST_VF_RGB16_SFLOAT,APU_RAST_VF_RGBA16_SFLOAT: ga_cls_q <= 3'd2;
              default: ga_cls_q <= (f_is_i8(a_fmt) || f_is_i16(a_fmt)) ? 3'd3 : 3'd4;
            endcase
            st_q <= S_GA_CVT;
          end
          S_GA_CVT: begin
            unique case (ga_cls_q)
              3'd0: begin
                conv_q[0] <= '0; conv_q[1] <= '0; conv_q[2] <= '0;
                conv_q[3] <= 32'h3F800000;
                snorm_q <= (a_fmt == APU_RAST_VF_R8_SNORM  || a_fmt == APU_RAST_VF_RG8_SNORM ||
                            a_fmt == APU_RAST_VF_RGB8_SNORM|| a_fmt == APU_RAST_VF_RGBA8_SNORM);
                u16_q <= 1'b0;
                u8n_q <= (a_fmt == APU_RAST_VF_R8_UNORM  || a_fmt == APU_RAST_VF_R8_SNORM)  ? 3'd1 :
                         (a_fmt == APU_RAST_VF_RG8_UNORM || a_fmt == APU_RAST_VF_RG8_SNORM) ? 3'd2 :
                         (a_fmt == APU_RAST_VF_RGB8_UNORM|| a_fmt == APU_RAST_VF_RGB8_SNORM)? 3'd3 : 3'd4;
                c_q  <= '0;
                st_q <= S_GA_U8I;
              end
              3'd1: begin
                conv_q[0] <= '0; conv_q[1] <= '0; conv_q[2] <= '0;
                conv_q[3] <= 32'h3F800000;
                snorm_q <= (a_fmt == APU_RAST_VF_R16_SNORM  || a_fmt == APU_RAST_VF_RG16_SNORM ||
                            a_fmt == APU_RAST_VF_RGB16_SNORM|| a_fmt == APU_RAST_VF_RGBA16_SNORM);
                u16_q <= 1'b1;
                u8n_q <= (a_fmt == APU_RAST_VF_R16_UNORM  || a_fmt == APU_RAST_VF_R16_SNORM)  ? 3'd1 :
                         (a_fmt == APU_RAST_VF_RG16_UNORM || a_fmt == APU_RAST_VF_RG16_SNORM) ? 3'd2 :
                         (a_fmt == APU_RAST_VF_RGB16_UNORM|| a_fmt == APU_RAST_VF_RGB16_SNORM)? 3'd3 : 3'd4;
                c_q  <= '0;
                st_q <= S_GA_U8I;
              end
              3'd2: begin
                ga_f16_q[0] <= f_f16_f32(ga_win_q[0  +: 16]);
                ga_f16_q[1] <= f_f16_f32(ga_win_q[16 +: 16]);
                ga_f16_q[2] <= f_f16_f32(ga_win_q[32 +: 16]);
                ga_f16_q[3] <= f_f16_f32(ga_win_q[48 +: 16]);
                st_q        <= S_GA_CVT_F16;
              end
              3'd3: begin
                conv_q[0] <= f_icomp({64'h0, ga_win_q}, 3'd0, 2'd0, f_is_i16(a_fmt), f_is_sint(a_fmt), f_nc(a_fmt));
                conv_q[1] <= f_icomp({64'h0, ga_win_q}, 3'd0, 2'd1, f_is_i16(a_fmt), f_is_sint(a_fmt), f_nc(a_fmt));
                conv_q[2] <= f_icomp({64'h0, ga_win_q}, 3'd0, 2'd2, f_is_i16(a_fmt), f_is_sint(a_fmt), f_nc(a_fmt));
                conv_q[3] <= f_icomp({64'h0, ga_win_q}, 3'd0, 2'd3, f_is_i16(a_fmt), f_is_sint(a_fmt), f_nc(a_fmt));
                st_q <= S_GA_W0;
              end
              default: begin
                conv_q[0] <= (csz_q >= 5'd4)  ? ga_win_q[0  +: 32] : '0;
                conv_q[1] <= (csz_q >= 5'd8)  ? ga_win_q[32 +: 32] : '0;
                conv_q[2] <= (csz_q >= 5'd12) ? ga_win_q[64 +: 32] : '0;
                conv_q[3] <= (csz_q >= 5'd16) ? ga_win_q[96 +: 32]
                                              : (ga_is_int_q ? 32'h1 : 32'h3F800000);
                st_q <= S_GA_W0;
              end
            endcase
          end
          S_GA_U8I: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd0;
            fp_mod_q  <= snorm_q ? 1'b0 : 1'b1;
            fp_a_q    <= u16_q
                ? (snorm_q ? f_sxt16(ga_win_q[{c_q[1:0], 4'b0} +: 16])
                           : {16'h0, ga_win_q[{c_q[1:0], 4'b0} +: 16]})
                : (snorm_q ? f_sxt8(ga_win_q[{c_q[1:0], 3'b0} +: 8])
                           : {24'h0, ga_win_q[{c_q[1:0], 3'b0} +: 8]});
            fp_ret_q  <= S_GA_U8M;
            t_fpgo();
          end
          S_GA_U8M: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_b_q <= (u16_q && snorm_q) ? 32'h38000100 :
                      u16_q ? 32'h37800080 :
                      snorm_q ? 32'h3C010204 : 32'h3B808081;
            fp_ret_q <= S_GA_U8S;
            t_fpgo();
          end
          S_GA_CVT_F16: begin
            conv_q[0] <= ga_f16_q[0];
            conv_q[1] <= (csz_q >= 5'd4) ? ga_f16_q[1] : '0;
            conv_q[2] <= (csz_q >= 5'd6) ? ga_f16_q[2] : '0;
            conv_q[3] <= (csz_q >= 5'd8) ? ga_f16_q[3] : 32'h3F800000;
            st_q      <= S_GA_W0;
          end
          S_GA_U8S: begin
            u8s_clamp_q <= snorm_q && f_f32_lt(fp_res_q, 32'hBF800000);
            st_q        <= S_GA_U8SB;
          end
          S_GA_U8SB: begin
            unique case (c_q[1:0])
              2'd0:    conv_q[0] <= u8s_clamp_q ? 32'hBF800000 : fp_res_q;
              2'd1:    conv_q[1] <= u8s_clamp_q ? 32'hBF800000 : fp_res_q;
              2'd2:    conv_q[2] <= u8s_clamp_q ? 32'hBF800000 : fp_res_q;
              default: conv_q[3] <= u8s_clamp_q ? 32'hBF800000 : fp_res_q;
            endcase
            if ({1'b0, c_q} + 4'd1 == {1'b0, u8n_q}) st_q <= S_GA_W0;
            else begin
              c_q <= c_q + 3'd1;
              st_q <= S_GA_U8I;
            end
          end
          // two-word record write into vs_in
          S_GA_W0: begin
            if (wq_ok) begin
              t_wq({32'h0, vsi_q} +
                   f_mul144({10'h0, rec_idx_w}) +
                   {29'h0, dr_q.attr[a_q].loc[2:0], 4'h0},
                   {conv_q[1], conv_q[0]}, 8'hFF);
              st_q <= S_GA_W1;
            end
          end
          S_GA_W1: begin
            if (wq_ok) begin
              t_wq({32'h0, vsi_q} +
                   f_mul144({10'h0, rec_idx_w}) +
                   {29'h0, dr_q.attr[a_q].loc[2:0], 4'h0} + 64'd8,
                   {conv_q[3], conv_q[2]}, 8'hFF);
              if (a_q == 4'd15) a_q <= '0;
              else              a_q <= a_q + 4'd1;
              st_q <= (a_q == 4'd15) ? S_GA_S8A : S_GA_ATTR;
            end
          end
          // slot 8 of the VS-in record = {VertexIndex, InstanceIndex,
          // {draw_idx,view_idx}, base_vertex}; the ShaderCore reads builtins
          S_GA_S8A: begin
            if (wq_ok) begin
              t_wq({32'h0, vsi_q} +
                   f_mul144({10'h0, rec_idx_w}) + 64'd128,
                   {inst_q, 32'(ib_i)}, 8'hFF);
              st_q <= S_GA_S8B;
            end
          end
          S_GA_S8B: begin
            if (wq_ok) begin
              t_wq({32'h0, vsi_q} +
                   f_mul144({10'h0, rec_idx_w}) + 64'd136,
                   {(dr_q.ib_type == 2'd0 ? dr_q.first_vertex : 32'(dr_q.vertex_offset)),
                    dr_q.draw_idx, dr_q.view_idx}, 8'hFF);
              j_q <= j_q + 6'd1;
              // TP5: only misses reach this state under reuse_en, so
              // mi_q (the packed miss count) advances here; hits advance
              // j_q alone inside S_VT_CP.
              if (reuse_en) mi_q <= mi_q + 6'd1;
              st_q <= S_GA_ISET;
            end
          end
          // ---- TP5 vertex-cache reuse ------------------------------------
          // S_VT_TAG: mp_res_q holds the probed entry's tag word0.
          //   {gen[63:33], index[32:1], valid[0]} — a hit needs valid +
          //   this draw's generation + the full resolved index.
          S_VT_TAG: begin
            if (mp_res_q[0] && (mp_res_q[32:1] == vt_ib) &&
                (mp_res_q[63:33] == vt_gen))
              st_q <= S_VT_HIT;
            else
              st_q <= S_VT_MISS;
          end
          // S_VT_MISS: remember this miss's dense assembly position and
          // resolved index (for the post-VS scatter target + cache tag),
          // then gather its attributes into the packed vsi[mi_q] record.
          S_VT_MISS: begin
            out_sl_q[mi_q] <= j_q;
            m_idx_q[mi_q]  <= vt_ib;
            a_q <= '0;
            st_q <= S_GA_ATTR;
          end
          // S_VT_HIT: arm the 20-word cache->vso[j_q] copy burst.
          S_VT_HIT: begin
            vt_w <= 5'd0;
            vt_j <= j_q;
            mp_addr_q  <= vt_e_rec_w;
            mp_we_q    <= 1'b0;
            mp_data_q  <= '0;
            mp_strb_q  <= '0;
            mp_ret_q   <= S_VT_CP;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          // S_VT_CP: mp_res_q = cache record word vt_w; queue it into
          // vso[vt_j][vt_w], then read the next word (or finish the copy).
          // j_q advances (the hit consumed an assembly slot) but mi_q does
          // not — hits are not misses.
          S_VT_CP: begin
            if (wq_ok) begin
              t_wq(vt_vso_j + vt_woff, mp_res_q, 8'hFF);
              if (vt_w == 5'd19) begin
                j_q <= j_q + 6'd1;
                st_q <= S_GA_ISET;
              end else begin
                vt_w <= vt_w + 5'd1;
                mp_addr_q  <= vt_e_rec_w + vt_woff_n;
                mp_we_q    <= 1'b0;
                mp_data_q  <= '0;
                mp_strb_q  <= '0;
                mp_ret_q   <= S_VT_CP;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end
            end
          end
          // S_VT_SC: post-VS scatter.  mp_res_q = vso_c[vt_m][vt_w]; copy it
          // to the dense vso record at out_sl_q[vt_m] (held in vt_os).
          // Self-loops over the 20 record words then the mi_q misses.
          S_VT_SC: begin
            if (wq_ok) begin
              t_wq(vt_vso_os + vt_woff, mp_res_q, 8'hFF);
              if (vt_w != 5'd19) begin
                vt_w <= vt_w + 5'd1;
                mp_addr_q  <= vt_src_rec + vt_woff_n;
                mp_we_q    <= 1'b0;
                mp_data_q  <= '0;
                mp_strb_q  <= '0;
                mp_ret_q   <= S_VT_SC;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end else if (vt_m + 6'd1 < mi_q) begin
                vt_m  <= vt_m + 6'd1;
                vt_w  <= 5'd0;
                vt_os <= out_sl_q[vt_m + 6'd1];
                mp_addr_q  <= vt_src_rec_n;
                mp_we_q    <= 1'b0;
                mp_data_q  <= '0;
                mp_strb_q  <= '0;
                mp_ret_q   <= S_VT_SC;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end else begin
                // scatter complete -> fill miss 0
                vt_m <= '0; vt_w <= 5'd0;
                st_q <= S_VT_F0;
              end
            end
          end
          // S_VT_F0: fill setup for miss vt_m — latch the cache entry for
          // its resolved index, queue the tag word, and read vso_c[vt_m][0].
          S_VT_F0: begin
            if (wq_ok) begin
              vt_e <= f_vt_ent(m_idx_q[vt_m]);
              t_wq(vt_fill_tag,
                   {vt_gen, m_idx_q[vt_m], 1'b1}, 8'hFF);
              mp_addr_q  <= vt_src_rec;
              mp_we_q    <= 1'b0;
              mp_data_q  <= '0;
              mp_strb_q  <= '0;
              mp_ret_q   <= S_VT_FL;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          // S_VT_FL: post-VS cache fill.  mp_res_q = vso_c[vt_m][vt_w];
          // write it into cache[vt_e].record[vt_w].  Self-loops over the
          // 20 record words then the mi_q misses (each miss re-enters
          // S_VT_F0 for its tag + entry).
          S_VT_FL: begin
            if (wq_ok) begin
              t_wq(vt_cch_w, mp_res_q, 8'hFF);
              if (vt_w == 5'd19) vt_filled_q[VtBits'(vt_e)] <= 1'b1;
              if (vt_w != 5'd19) begin
                vt_w <= vt_w + 5'd1;
                mp_addr_q  <= vt_src_rec + vt_woff_n;
                mp_we_q    <= 1'b0;
                mp_data_q  <= '0;
                mp_strb_q  <= '0;
                mp_ret_q   <= S_VT_FL;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end else if (vt_m + 6'd1 < mi_q) begin
                vt_m  <= vt_m + 6'd1;
                vt_w  <= 5'd0;
                st_q <= S_VT_F0;
              end else begin
                st_q <= S_POST_VS;
              end
            end
          end
          S_POST_VS: begin
            if (TessGsEn && dr_q.tes_en)
              st_q <= S_TESS_GO;
            else if (TessGsEn && dr_q.gs_en)
              st_q <= S_GS_GO;
            else if (dr_q.rast_discard)
              st_q <= S_BATNEXT;
            else begin
              p_q <= '0; base_q <= '0; f_q <= '0;
              st_q <= S_PR_I0;
            end
          end
          S_VS_ISS: begin
            if (reuse_en && mi_q == 6'd0) begin
              st_q <= S_POST_VS;
            end else begin
              if (!shv_q && wq_empty_w) begin
                sh_ctype_o <= APU_SH_WORK_VS;
                sh_slot_o <= dr_q.vs_slot;
                sh_imm_o[0] <= {26'h0, reuse_en ? mi_q : nv_q};
                sh_imm_o[1] <= vsi_q;
                sh_imm_o[2] <= reuse_en ? 32'(vso_c_w) : vso_q;
                sh_imm_o[3] <= vs_sh_imm3_q;
                sh_imm_o[4] <= inst_q;
                sh_imm_o[5] <= {dr_q.draw_idx, dr_q.view_idx};
                sh_imm_o[6] <= vs_sh_imm6_q;
                sh_imm_o[7] <= dr_q.first_instance;
                shv_q <= 1'b1;
              end
              if (shv_q && sh_work_ready_i) begin
                shv_q <= 1'b0;
                shd_q <= 1'b0;
                st_q <= S_VS_WAIT;
              end
            end
          end
          S_VS_WAIT:
            if (shd_q) begin
              shd_q <= 1'b0;
              if (shdp_q.code != APU_SH_DONE_OK) begin
                code_q <= shdp_q.code;
                done_pl_o.pc <= shdp_q.pc;
                done_pl_o.wave <= shdp_q.wave;
                st_q <= S_FIN_BAD;
              end else begin
                robust_q <= robust_q + shdp_q.robust;
                if (reuse_en) begin
                  vt_m <= '0; vt_w <= 5'd0; vt_os <= out_sl_q[0];
                  mp_addr_q  <= {32'h0, vso_c_w};
                  mp_we_q    <= 1'b0;
                  mp_data_q  <= '0;
                  mp_strb_q  <= '0;
                  mp_ret_q   <= S_VT_SC;
                  mp_acked_q <= 1'b0;
                  st_q <= S_MPW;
                end else begin
                  st_q <= S_POST_VS;
                end
              end
            end
          // ---- W8 TES/GS vertex stages (TessGsEn) -------------------------
          // Entered from the three post-VS handoffs when the draw record
          // enables TES or GS.  Each unit free-runs its full
          // generate/assemble sequence; the rasterizer only consumes the
          // exact Vulkan query counters, then rejoins primitive assembly
          // on the original VS records — TES/GS payloads are not
          // re-rasterized.
          S_TESS_GO: begin
            tess_start_q <= 1'b1;
            st_q <= S_TESS_RUN;
          end
          S_TESS_RUN: begin
            tess_start_q <= 1'b0;
            if (tess_done_w) begin
              perf_tess_prims_q <= perf_tess_prims_q +
                                   {16'h0, tess_pcnt_w};
              if (TessGsEn && dr_q.gs_en)
                st_q <= S_GS_GO;
              else if (dr_q.rast_discard)
                st_q <= S_BATNEXT;
              else begin
                p_q <= '0; base_q <= '0; f_q <= '0;
                st_q <= S_PR_I0;
              end
            end
          end
          S_GS_GO: begin
            gs_start_q <= 1'b1;
            gs_idx_q   <= '0;
            gs_emit_q  <= 1'b0;
            gs_endp_q  <= 1'b0;
            st_q <= S_GS_RUN;
          end
          S_GS_RUN: begin
            gs_start_q <= 1'b0;
            if (gs_emit_q) begin
              // this cycle strobed vertex gs_idx_q; advance the cursor
              gs_emit_q <= 1'b0;
              gs_idx_q  <= gs_idx_q + 7'd1;
            end else if (gs_idx_q < {1'b0, nv_q}) begin
              // arm the emit strobe for the next cycle (tag = gs_idx_q)
              gs_emit_q <= 1'b1;
            end else begin
              gs_endp_q <= 1'b1;
              gs_wait_q <= 2'd2;
              st_q <= S_GS_END;
            end
          end
          S_GS_END: begin
            gs_endp_q <= 1'b0;
            // u_gs_asm's prims_total/verts_total/clamped counters sit
            // behind a 2-cycle emit_ev_q/pv_q pipeline, so dwell until
            // they have settled before latching the draw's deltas.
            if (gs_wait_q != 2'd0)
              gs_wait_q <= gs_wait_q - 2'd1;
            else begin
              perf_gs_prims_q   <= perf_gs_prims_q + {16'h0, gs_prims_w};
              perf_gs_verts_q   <= perf_gs_verts_q + {16'h0, gs_verts_w};
              perf_gs_clamped_q <= gs_clamped_w;
              if (dr_q.rast_discard || (gs_prims_w == 16'd0))
                // zero-output GS invocation draws nothing — retire the
                // batch without entering the primitive loop (no deadlock)
                st_q <= S_BATNEXT;
              else begin
                p_q <= '0; base_q <= '0; f_q <= '0;
                st_q <= S_PR_I0;
              end
            end
          end
          // ---- primitive loop ---------------------------------------------
          // Position fetch: two words per vertex, t_q = 0..2
          S_PR_I0: begin
            pri0_rst0_q  <= !clip_q && dr_q.restart && (dr_q.ib_type != 2'd0) &&
                            (p_q < nv_q) && brk_q[p_q];
            pri0_rst12_q <= !clip_q && dr_q.restart && (dr_q.ib_type != 2'd0) &&
                            !point_w &&
                            ((line_w ? ({1'b0, p_q} + 7'd1) : ({1'b0, p_q} + 7'd2)) < {1'b0, nv_q}) &&
                            (brk_q[p_q + 6'd1] || (!line_w && brk_q[p_q + 6'd2]));
            pri0_step_q  <= brk_q[p_q] ? 2'd1 : brk_q[p_q + 6'd1] ? 2'd2 : 2'd3;
            pri0_done_q  <= !clip_q &&
                            (({1'b0, p_q} + (point_w ? 7'd0 : line_w ? 7'd1 : 7'd2)) >= {1'b0, nv_q});
            if (bcastp_w)                 st_q <= S_PR_WAIT;
            else if (GeomFeOnly && !bcast0_w) st_q <= S_BATNEXT;
            else                          st_q <= S_PR_I0A;
          end
          S_PR_I0A: begin
            unique casez ({pri0_rst0_q, pri0_rst12_q, pri0_done_q})
              3'b1zz: begin
                p_q    <= p_q + 6'd1;
                base_q <= p_q + 6'd1;
                st_q   <= S_PR_I0;
              end
              3'b01z: begin
                p_q    <= p_q + {4'b0, pri0_step_q};
                base_q <= p_q + {4'b0, pri0_step_q};
                st_q   <= S_PR_I0;
              end
              3'b001: begin
                flr_q <= S_BATNEXT;
                st_q  <= S_FLUSH_FQ;
              end
              default: begin
                t_q  <= '0;
                st_q <= S_PR_I0W;
              end
            endcase
          end
          S_PR_I0W: begin
            st_q <= S_PR_I0B;
          end
          S_PR_I0B: begin
            mp_we_q    <= 1'b0;
            mp_addr_q  <= clip_q ? clp_unsw_rec_q[t_q] : vso_unsw_rec_q[t_q];
            mp_data_q  <= '0; mp_strb_q <= '0;
            mp_ret_q   <= S_PR_I1;
            mp_acked_q <= 1'b0;
            st_q       <= S_MPW;
          end
          S_PR_I1: begin
            pos_q[t_q][0] <= mp_res_q[31:0];
            pos_q[t_q][1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_PR_I2;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_PR_I2: begin
            pos_q[t_q][2] <= mp_res_q[31:0];
            pos_q[t_q][3] <= mp_res_q[63:32];
            if (t_q == 2'd2 || (line_w && t_q == 2'd1) ||
                (point_w && t_q == 2'd0)) st_q <= S_PR_W;
            else begin
              t_q <= t_q + 2'd1;
              st_q <= S_PR_I0B;
            end
          end
          S_PR_W: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] rast prim p=%0d pos0=%08x %08x %08x %08x pos1=%08x %08x %08x %08x pos2=%08x %08x %08x %08x t=%0t",
                     p_q, pos_q[0][0], pos_q[0][1], pos_q[0][2],
                     pos_q[0][3], pos_q[1][0], pos_q[1][1], pos_q[1][2],
                     pos_q[1][3], pos_q[2][0], pos_q[2][1], pos_q[2][2],
                     pos_q[2][3], $time);
`endif
// pragma translate_on
            // G2b: evaluate outcodes instead of the w<=0 skip.  gw =
            // 4096*w per vertex (guard band), then S_OC decides
            // trivial-reject / trivial-accept / clip.  Fan tris of an
            // already-clipped polygon skip the eval: the S-H output is
            // inside by construction, and re-clipping under f32 is not
            // idempotent — a lerped vertex can land 1 ulp outside its
            // plane and re-clip forever.
            if (clip_q) begin
              fp_kind_q <= 2'd1; fp_o_q <= '0;
              fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[0][3];
              fp_ret_q <= S_T0R;
            end else begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
              fp_a_q <= CLIP_GB; fp_b_q <= pos_q[0][3];
              fp_ret_q <= S_OC_G1;
            end
            t_fpgo();
          end
          S_OC_G1: begin
            gw_q[0] <= fp_res_q;
            // A point has one vertex.  A line has two.  The third
            // slot is stale and must not enter the outcode.
            if (point_w) begin
              oc_q[0] <= f_oc(pos_q[0], fp_res_q);
              oc_q[1] <= '0;
              oc_q[2] <= '0;
              st_q <= S_OC;
            end else begin
              fp_a_q <= CLIP_GB; fp_b_q <= pos_q[1][3];
              fp_ret_q <= S_OC_G2; t_fpgo();
            end
          end
          S_OC_G2: begin
            gw_q[1] <= fp_res_q;
            if (line_w) begin
              oc_q[0] <= f_oc(pos_q[0], gw_q[0]);
              oc_q[1] <= f_oc(pos_q[1], fp_res_q);
              oc_q[2] <= '0;
              st_q <= S_OC;
            end else begin
              fp_a_q <= CLIP_GB; fp_b_q <= pos_q[2][3];
              fp_ret_q <= S_OC_G3; t_fpgo();
            end
          end
          S_OC_G3: begin
            gw_q[2] <= fp_res_q;
            oc_q[0] <= f_oc(pos_q[0], gw_q[0]);
            oc_q[1] <= f_oc(pos_q[1], gw_q[1]);
            oc_q[2] <= f_oc(pos_q[2], fp_res_q);
            st_q <= S_OC;
          end
          S_OC: begin
            oc_or2_q  <= oc_q[0] | oc_q[1];
            oc_and2_q <= oc_q[0] & oc_q[1];
            oc_or3_q  <= oc_q[0] | oc_q[1] | oc_q[2];
            oc_and3_q <= oc_q[0] & oc_q[1] & oc_q[2];
            oc_cob_q  <= (^(oc_q[0] | oc_q[1] | oc_q[2])) ? clp_q : ctp_q;
            st_q      <= S_OCB;
          end
          S_OCB: begin
            if (point_w) begin
              if (|oc_q[0]) begin
                t_pd();
                st_q <= S_PR_I0;
              end else begin
                fp_kind_q <= 2'd1; fp_o_q <= '0;
                fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[0][3];
                fp_ret_q <= S_T0R;
                t_fpgo();
              end
            end else if (line_w) begin
              if (|oc_and2_q) begin
                t_pd();
                st_q <= S_PR_I0;
              end else if (!(|oc_or2_q)) begin
                fp_kind_q <= 2'd1; fp_o_q <= '0;
                fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[0][3];
                fp_ret_q <= S_T0R;
                t_fpgo();
              end else begin
                cpm_q <= oc_or2_q;
                cpl_q <= f_lpl(oc_or2_q);
                ce_q  <= '0;
                st_q  <= S_LC_D0;
              end
            end else if (|oc_and3_q) begin
              p_q  <= p_q + f_topo_step(dr_q.topology);
              st_q <= S_PR_I0;
            end else if (!(|oc_or3_q)) begin
              fp_kind_q <= 2'd1; fp_o_q <= '0;
              fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[0][3];
              fp_ret_q <= S_T0R;
              t_fpgo();
            end else begin
              cpm_q  <= oc_or3_q;
              cpl_q  <= oc_or3_q[0] ? 3'd0 : oc_or3_q[1] ? 3'd1 :
                        oc_or3_q[2] ? 3'd2 : oc_or3_q[3] ? 3'd3 : 3'd4;
              cn_q   <= 4'd3; ce_q <= '0; co_q <= '0; cin_q <= '0;
              cib_q  <= vso_q; cmap_q <= 1'b1;
              cob_q  <= oc_cob_q;
              st_q   <= bcast0_w ? S_CLP_WAIT : S_CP_RP0;
            end
          end
          // ---- clip-space clipping (G2b) ---------------------------------
          // Per in-polygon vertex: fetch Position from the in-ring,
          // evaluate its signed distance to the current plane (f32 on
          // the fpnew units) and its inside bit, then the edge walk
          // emits the out-polygon as VS-out-format records.  Every
          // crossing interpolates Position and all fs_in_mask
          // locations linearly in CLIP space; the later perspective
          // divide restores exact perspective correctness because a
          // clip-space lerp commutes with it.
          S_CP_RP0: begin
            if (crec_rp_st_q == 2'd2) begin
              mp_we_q <= 1'b0;
              mp_addr_q <= crec_ce_q;
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_CP_RP1;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          S_CP_RP1: begin
            cpos_q[ce_q][0] <= mp_res_q[31:0];
            cpos_q[ce_q][1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_CP_RP2;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_RP2: begin
            cpos_q[ce_q][2] <= mp_res_q[31:0];
            cpos_q[ce_q][3] <= mp_res_q[63:32];
            unique case (cpl_q)
              3'd0: begin                     // near: dist = z (or z+w when depth_clip_neg_one)
                if (dr_q.depth_clip_neg_one) begin
                  fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
                  fp_a_q <= '0;
                  fp_b_q <= mp_res_q[31:0];
                  fp_c_q <= mp_res_q[63:32];
                  fp_ret_q <= S_CP_DD;
                  t_fpgo();
                end else begin
                  cdis_q[ce_q] <= mp_res_q[31:0];
                  cin_q[ce_q]  <= !f_f32_lt(mp_res_q[31:0], 32'h0);
                  if (ce_q == cn_q - 4'd1) begin
                    ce_q <= '0; st_q <= S_CP_EDGE;
                  end else begin
                    ce_q <= ce_q + 4'd1; st_q <= S_CP_RP0;
                  end
                end
              end
              3'd3, 3'd4: begin               // guard: 4096*w first
                fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                fp_a_q <= CLIP_GB; fp_b_q <= mp_res_q[63:32];
                fp_ret_q <= S_CP_DG;
                t_fpgo();
              end
              default: begin                  // far: w-z; eps: w-1e-5
                fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
                fp_a_q <= '0;
                fp_b_q <= mp_res_q[63:32];
                fp_c_q <= (cpl_q == 3'd1) ? mp_res_q[31:0] : CLIP_EPS;
                fp_ret_q <= S_CP_DD;
                t_fpgo();
              end
            endcase
          end
          S_CP_DG: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_a_q <= '0;
            fp_b_q <= fp_res_q;                // 4096*w
            fp_c_q <= {1'b0, cpos_q[ce_q][cpl_q == 3'd3 ? 0 : 1][30:0]};
            fp_ret_q <= S_CP_DD;
            t_fpgo();
          end
          S_CP_DD: begin
            cdis_q[ce_q] <= fp_res_q;
            cin_q[ce_q]  <= !f_f32_lt(fp_res_q, 32'h0);
            if (ce_q == cn_q - 4'd1) begin
              ce_q <= '0; st_q <= S_CP_EDGE;
            end else begin
              ce_q <= ce_q + 4'd1; st_q <= S_CP_RP0;
            end
          end
          // edge (a=ce_q -> b): emit rules of Sutherland–Hodgman
          S_CP_EDGE: begin
            ceb_q <= (ce_q == cn_q - 4'd1) ? 4'd0 : ce_q + 4'd1;
            unique case ({cin_q[ce_q],
                          cin_q[(ce_q == cn_q - 4'd1)
                                ? 4'd0 : ce_q + 4'd1]})
              2'b11:  st_q <= S_CP_CB0;              // in->in: copy b
              2'b01: begin                           // out->in: i, b
                     cemitb_q <= 1'b1; st_q <= S_CP_IT0; end
              2'b10: begin                           // in->out: i
                     cemitb_q <= 1'b0; st_q <= S_CP_IT0; end
              default: st_q <= S_CP_ENX;             // out->out: none
            endcase
          end
          S_CP_ENX: begin
            if (ce_q == cn_q - 4'd1)
              st_q <= S_CP_PDN;
            else begin
              ce_q <= ce_q + 4'd1;
              st_q <= S_CP_EDGE;
            end
          end
          // ---- interpolation t = da/(da-db), then record emit -------
          S_CP_IT0: begin                     // sub: da - db
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_a_q <= '0;
            fp_b_q <= cdis_q[ce_q];
            fp_c_q <= cdis_q[(ce_q == cn_q - 4'd1)
                             ? 4'd0 : ce_q + 4'd1];
            fp_ret_q <= S_CP_IT1; t_fpgo();
          end
          S_CP_IT1: begin                     // div: da/(da-db)
            fp_kind_q <= 2'd1; fp_o_q <= '0;
            fp_a_q <= cdis_q[ce_q]; fp_b_q <= fp_res_q;
            fp_ret_q <= S_CP_IT2; t_fpgo();
          end
          S_CP_IT2: begin
            ctt_q <= fp_res_q;
            c_q <= '0; lc_q <= '0;
            cslot_q <= 1'b1;                  // Position slot first
            st_q <= S_CP_ILP;
          end
          // emit pump: slot 0, then every masked varying location
          S_CP_ILP: begin
            if (cslot_q) begin
              c_q <= '0;
              st_q <= S_CP_IS;
            end else if (lc_q == 4'd8) begin
              // record complete
              co_q <= co_q + 4'd1;
              if (cemitb_q) begin
                cemitb_q <= 1'b0;
                st_q <= S_CP_CB0;
              end else
                st_q <= S_CP_ENX;
            end else if (!dr_q.fs_in_mask[lc_q[2:0]]) begin
              lc_q <= lc_q + 4'd1;
            end else begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= crec_ce16_q[31:0] + {25'h0, lc_q[2:0], 4'h0};
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_CP_IR0;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          // chain: a.lo, a.hi, b.lo, b.hi of the location
          S_CP_IR0: begin
            cva_q[0] <= mp_res_q[31:0]; cva_q[1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_CP_IR1;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_IR1: begin
            cva_q[2] <= mp_res_q[31:0]; cva_q[3] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= crec_ceb_q + 64'd16 +
                         {28'h0, lc_q[2:0], 4'h0};
            mp_ret_q <= S_CP_IR2;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_IR2: begin
            cvb_q[0] <= mp_res_q[31:0]; cvb_q[1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_CP_IR3;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_IR3: begin
            cvb_q[2] <= mp_res_q[31:0]; cvb_q[3] <= mp_res_q[63:32];
            c_q <= '0;
            st_q <= S_CP_IS;
          end
          // per comp: (vb - va), then t*(vb-va) + va
          S_CP_IS: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_a_q <= '0;
            fp_b_q <= cslot_q ? cpos_q[ceb_q][c_q[1:0]]
                              : cvb_q[c_q[1:0]];
            fp_c_q <= cslot_q ? cpos_q[ce_q][c_q[1:0]]
                              : cva_q[c_q[1:0]];
            fp_ret_q <= S_CP_IF; t_fpgo();
          end
          S_CP_IF: begin
            iw2_addr_q <= cslot_q ? cob_rec_w[31:0] : vf_addr_q;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= ctt_q; fp_b_q <= fp_res_q;
            fp_c_q <= cslot_q ? cpos_q[ce_q][c_q[1:0]]
                              : cva_q[c_q[1:0]];
            fp_ret_q <= S_CP_IW2; t_fpgo();
          end
          S_CP_IW2: begin
            conv_q[c_q[1:0]] <= fp_res_q;
            if (c_q[1:0] == 2'd3) begin
              mp_we_q          <= 1'b1;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= iw2_addr_q;
              mp_data_q <= {conv_q[1], conv_q[0]};
              mp_strb_q <= 8'hFF;
              mp_ret_q  <= S_CP_IW3;
              mp_acked_q <= 1'b0;
              st_q      <= S_MPW;
            end else begin
              c_q  <= c_q + 3'd1;
              st_q <= S_CP_IS;
            end
          end
          S_CP_IW3: begin
            mp_we_q <= 1'b1;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_data_q <= {conv_q[3], conv_q[2]};
            mp_strb_q <= 8'hFF;
            mp_ret_q <= S_CP_IW4;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_IW4: begin
            if (cslot_q) begin
              cslot_q <= 1'b0;
              st_q <= S_CP_ILP;
            end else begin
              lc_q <= lc_q + 4'd1;
              st_q <= S_CP_ILP;
            end
          end
          // ---- emit an unmodified inside vertex b --------------------
          S_CP_CB0: begin
            mp_we_q <= 1'b1;
            mp_addr_q <= cob_rec_w;
            mp_data_q <= {cpos_q[ceb_q][1], cpos_q[ceb_q][0]};
            mp_strb_q <= 8'hFF;
            mp_ret_q <= S_CP_CB1;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_CB1: begin
            mp_we_q <= 1'b1;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_data_q <= {cpos_q[ceb_q][3], cpos_q[ceb_q][2]};
            mp_strb_q <= 8'hFF;
            mp_ret_q <= S_CP_CBL;
            mp_acked_q <= 1'b0;
            lc_q <= '0;
            st_q <= S_MPW;
          end
          S_CP_CBL: begin
            if (lc_q == 4'd8) begin
              co_q <= co_q + 4'd1;
              st_q <= S_CP_ENX;
            end else if (!dr_q.fs_in_mask[lc_q[2:0]]) begin
              lc_q <= lc_q + 4'd1;
            end else begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= crec_ceb_q[31:0] + (32'd16 + {25'h0, lc_q[2:0], 4'h0});
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_CP_CBR;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          S_CP_CBR: begin
            mp_we_q          <= 1'b1;
            mp_addr_q[63:32] <= 32'h0;
            mp_addr_q[31:0]  <= vf_addr_q;
            mp_data_q <= mp_res_q;
            mp_strb_q <= 8'hFF;
            mp_ret_q <= S_CP_CBQ;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_CBQ: begin
            mp_we_q          <= 1'b0;
            mp_addr_q[63:32] <= 32'h0;
            mp_addr_q[31:0]  <= crec_ceb_q[31:0] + {24'h0, ({1'b0, lc_q[2:0]} + 4'd1), 4'h8};
            mp_data_q <= '0; mp_strb_q <= '0;
            mp_ret_q <= S_CP_CBW;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_CP_CBW: begin
            mp_we_q          <= 1'b1;
            mp_addr_q[63:32] <= 32'h0;
            mp_addr_q[31:0]  <= ilp_addr_q;
            mp_data_q <= mp_res_q;
            mp_strb_q <= 8'hFF;
            mp_ret_q <= S_CP_CBL;
            mp_acked_q <= 1'b0;
            lc_q <= lc_q + 4'd1;
            st_q <= S_MPW;
          end
          // plane done: swap the rings, next plane or finish
          S_CP_PDN: begin
            pdn_npl_q <= f_npl(cpm_q, cpl_q);
            if (co_q < 4'd3) begin
              t_pd();
              st_q <= S_PR_I0;
            end else begin
              st_q <= S_CP_PDNB;
            end
          end
          S_CP_PDNB: begin
            cn_q   <= co_q;
            co_q   <= '0; ce_q <= '0; cin_q <= '0;
            cmap_q <= 1'b0;
            cib_q  <= cob_q;
            cob_q  <= (cob_q == clp_q) ? ctp_q : clp_q;
            if (pdn_npl_q == 3'd7) begin
              clip_q <= 1'b1; cfan_q <= 4'd1; cpn_q <= co_q;
              st_q   <= S_PR_I0;
            end else begin
              cpl_q <= pdn_npl_q;
              st_q  <= S_CP_RP0;
            end
          end
          // -- per-vertex: rcp_w then ndc = pos.xyz * rcp_w ----------------
          S_T0R: begin
            vrw_q[0] <= fp_res_q;
            if (InterpPipeEn) begin
              // Cut D: zero-bubble + i_dsq-overlapped vertex transform.
              // vrw_q[0]=1/w0 is already in fp_res_q; the remaining 1/w
              // divides run on i_dsq in the BACKGROUND (vdiv_q) while
              // S_TVP streams the i_fma/i_cvt transform one op/cycle —
              // no S_FPW serialization.  point_w needs only 1/w0, so it
              // skips both extra divides entirely.
              if (point_w) begin
                tv_v_q   <= 2'd0;
                tv_st_q  <= 4'd0;
                vdiv_q   <= 1'b0;
                fp_iss_q <= 1'b0;
                st_q     <= S_TVP;
              end else begin
                // launch background 1/w1 = DIV(1.0, pos_q[1][3])
                fp_kind_q <= 2'd1; fp_o_q <= '0;
                fp_a_q    <= 32'h3F800000; fp_b_q <= pos_q[1][3];
                fp_iss_q  <= 1'b1;
                vdiv_q    <= 1'b1;
                tv_v_q    <= 2'd0;
                tv_st_q   <= 4'd0;
                st_q      <= S_TVP_A;
              end
            end else begin
              // legacy serialized path: 1/w1 via t_fpgo->S_FPW
              fp_kind_q <= 2'd1; fp_o_q <= '0;
              fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[1][3];
              fp_ret_q <= S_T1R; t_fpgo();
            end
          end
          S_T1R: begin
            vrw_q[1] <= fp_res_q;
            fp_kind_q <= 2'd1; fp_o_q <= '0;
            fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[2][3];
            fp_ret_q <= S_T2R; t_fpgo();
          end
          S_T2R: begin
            vrw_q[2] <= fp_res_q;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= pos_q[0][0]; fp_b_q <= vrw_q[0];
            fp_ret_q <= S_T0X; t_fpgo();
          end
          S_T0X: begin
            vnd_q[0][0] <= fp_res_q;
            fp_a_q <= pos_q[0][1]; fp_b_q <= vrw_q[0];
            fp_ret_q <= S_T0Y; t_fpgo();
          end
          S_T0Y: begin
            vnd_q[0][1] <= fp_res_q;
            fp_a_q <= pos_q[0][2]; fp_b_q <= vrw_q[0];
            fp_ret_q <= S_T0Z; t_fpgo();
          end
          S_T0Z: begin
            vnd_q[0][2] <= fp_res_q;
            fp_a_q <= pos_q[1][0]; fp_b_q <= vrw_q[1];
            fp_ret_q <= S_T1X; t_fpgo();
          end
          S_T1X: begin
            vnd_q[1][0] <= fp_res_q;
            fp_a_q <= pos_q[1][1]; fp_b_q <= vrw_q[1];
            fp_ret_q <= S_T1Y; t_fpgo();
          end
          S_T1Y: begin
            vnd_q[1][1] <= fp_res_q;
            fp_a_q <= pos_q[1][2]; fp_b_q <= vrw_q[1];
            fp_ret_q <= S_T1Z; t_fpgo();
          end
          S_T1Z: begin
            vnd_q[1][2] <= fp_res_q;
            fp_a_q <= pos_q[2][0]; fp_b_q <= vrw_q[2];
            fp_ret_q <= S_T2X; t_fpgo();
          end
          S_T2X: begin
            vnd_q[2][0] <= fp_res_q;
            fp_a_q <= pos_q[2][1]; fp_b_q <= vrw_q[2];
            fp_ret_q <= S_T2Y; t_fpgo();
          end
          S_T2Y: begin
            vnd_q[2][1] <= fp_res_q;
            fp_a_q <= pos_q[2][2]; fp_b_q <= vrw_q[2];
            fp_ret_q <= S_T2Z; t_fpgo();
          end
          S_T2Z: begin
            vnd_q[2][2] <= fp_res_q;
            fp_a_q <= '0;
            fp_b_q <= vnd_q[0][0]; fp_c_q <= 32'h3F800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0SA; t_fpgo();
          end
          // -- screen transform per vertex: x=fma(ndc.x+1,vphw,vp.x), ----
          //    xi=F2I(x*256 RNE); same for y; z=fma(ndc.z,vpdz,vp.minz)
          S_T0SA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphw_q; fp_c_q <= act_vp_w.x;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0SF; t_fpgo();
          end
          S_T0SF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000; // *256
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0SM; t_fpgo();
          end
          S_T0SM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0; // F2I s32
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T0SC; t_fpgo();
          end
          S_T0SC: begin
            vxi_q[0] <= fp_res_q;
            fp_a_q <= '0;
            fp_b_q <= vnd_q[0][1]; fp_c_q <= 32'h3F800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0YA; t_fpgo();
          end
          S_T0YA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphh_q; fp_c_q <= act_vp_w.y;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0YF; t_fpgo();
          end
          S_T0YF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0YM; t_fpgo();
          end
          S_T0YM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T0YC; t_fpgo();
          end
          S_T0YC: begin
            vyi_q[0] <= fp_res_q;
            fp_a_q <= vnd_q[0][2]; fp_b_q <= vpdz_q;
            fp_c_q <= act_vp_w.minz;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T0ZF; t_fpgo();
          end
          S_T0ZF: begin
            vz_q[0] <= fp_res_q;
            if (point_w) begin
              ln_q   <= 1'b1;
              varm_q <= dr_q.fs_in_mask;
              if (pos_q[0][3][31]) begin
                ln_q <= 1'b0;
                t_pd();
                st_q <= S_PR_I0;
              end else begin
                mp_we_q <= 1'b0;
                mp_addr_q <= vso_unsw_rec_q[0] + 64'd144;
                mp_data_q <= '0; mp_strb_q <= '0;
                mp_ret_q <= S_PT_PSZ;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end
            end else begin
              fp_a_q <= '0;
              fp_b_q <= vnd_q[1][0]; fp_c_q <= 32'h3F800000;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
              fp_ret_q <= S_T1SA; t_fpgo();
            end
          end
          S_T1SA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphw_q; fp_c_q <= act_vp_w.x;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1SF; t_fpgo();
          end
          S_T1SF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1SM; t_fpgo();
          end
          S_T1SM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T1SC; t_fpgo();
          end
          S_T1SC: begin
            vxi_q[1] <= fp_res_q;
            fp_a_q <= '0;
            fp_b_q <= vnd_q[1][1]; fp_c_q <= 32'h3F800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1YA; t_fpgo();
          end
          S_T1YA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphh_q; fp_c_q <= act_vp_w.y;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1YF; t_fpgo();
          end
          S_T1YF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1YM; t_fpgo();
          end
          S_T1YM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T1YC; t_fpgo();
          end
          S_T1YC: begin
            vyi_q[1] <= fp_res_q;
            fp_a_q <= vnd_q[1][2]; fp_b_q <= vpdz_q;
            fp_c_q <= act_vp_w.minz;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T1ZF; t_fpgo();
          end
          S_T1ZF: begin
            vz_q[1] <= fp_res_q;
            if (line_w) begin
              // no polygon: flat colour from endpoint 0, then Bresenham
              ln_q    <= 1'b1;
              varm_q  <= dr_q.fs_in_mask;
              if (pos_q[0][3][31] || pos_q[1][3][31]) begin
                ln_q <= 1'b0;
                t_pd();
                st_q <= S_PR_I0;
              end else if (dr_q.fs_in_mask[0]) begin
                mp_we_q <= 1'b0;
                mp_addr_q <= vso_unsw_rec_q[0] + 64'd16;
                mp_data_q <= '0; mp_strb_q <= '0;
                mp_ret_q <= S_LN_VF2;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end else
                st_q <= S_LN_INIT;
            end else begin
              fp_a_q <= '0;
              fp_b_q <= vnd_q[2][0]; fp_c_q <= 32'h3F800000;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
              fp_ret_q <= S_T2SA; t_fpgo();
            end
          end
          S_T2SA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphw_q; fp_c_q <= act_vp_w.x;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2SF; t_fpgo();
          end
          S_T2SF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2SM; t_fpgo();
          end
          S_T2SM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T2SC; t_fpgo();
          end
          S_T2SC: begin
            vxi_q[2] <= fp_res_q;
            fp_a_q <= '0;
            fp_b_q <= vnd_q[2][1]; fp_c_q <= 32'h3F800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2YA; t_fpgo();
          end
          S_T2YA: begin
            fp_a_q <= fp_res_q; fp_b_q <= vphh_q; fp_c_q <= act_vp_w.y;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2YF; t_fpgo();
          end
          S_T2YF: begin
            fp_a_q <= fp_res_q; fp_b_q <= 32'h43800000;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2YM; t_fpgo();
          end
          S_T2YM: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_ret_q <= S_T2YC; t_fpgo();
          end
          S_T2YC: begin
            vyi_q[2] <= fp_res_q;
            area_arm_q <= 1'b1;
            fp_a_q <= vnd_q[2][2]; fp_b_q <= vpdz_q;
            fp_c_q <= act_vp_w.minz;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_ret_q <= S_T2ZF; t_fpgo();
          end
          S_T2ZF: begin
            if (!area_busy_w) begin
              vz_q[2] <= fp_res_q;
              area_q <= area_w;
              // Unclipped triangle.  LINE walks the three edges.  POINT
              // plots one pixel at each vertex.  A clipped polygon stays
              // on the fill walker.  poly_mode is the raw VkPolygonMode
              // (FILL 0, LINE 1, POINT 2) as the pipeline stored it.
              if ((dr_q.poly_mode == 2'd1 || dr_q.poly_mode == 2'd2) &&
                  !line_w && !point_w &&
                  !clip_q && !pos_q[0][3][31] && !pos_q[1][3][31] &&
                  !pos_q[2][3][31]) begin
                le_q <= 2'd0;
                poly_ln_q <= (dr_q.poly_mode == 2'd1);
                poly_pt_q <= (dr_q.poly_mode == 2'd2);
                ln_q <= 1'b1;
                varm_q <= dr_q.fs_in_mask;
                if (dr_q.poly_mode == 2'd2 && dr_q.vs_ptsz) begin
                  // lgpt: POLYGON_MODE_POINT with a PointSize-writing VS —
                  // fetch vertex0 gl_PointSize (record slot 9 @ byte 144)
                  // first; S_PT_PSZ then chains to the varying/init path so
                  // S_LN_INIT sizes this vertex's point square.
                  mp_we_q <= 1'b0;
                  mp_addr_q <= vso_unsw_rec_q[0] + 64'd144;
                  mp_data_q <= '0; mp_strb_q <= '0;
                  mp_ret_q <= S_PT_PSZ;
                  mp_acked_q <= 1'b0;
                  st_q <= S_MPW;
                end else if (dr_q.fs_in_mask[0]) begin
                  mp_we_q <= 1'b0;
                  mp_addr_q <= vso_unsw_rec_q[0] + 64'd16;
                  mp_data_q <= '0; mp_strb_q <= '0;
                  mp_ret_q <= S_LN_VF2;
                  mp_acked_q <= 1'b0;
                  st_q <= S_MPW;
                end else
                  st_q <= S_LN_INIT;
              end else
                st_q <= S_PR_AREA;
            end
          end
          // -- Cut D: zero-bubble + i_dsq-overlapped vertex transform ----
          // S_TVP_A waits for the background 1/w divide's operand accept
          // (dq_ir) so i_dsq holds the operands in its input pipe register
          // and fp_*_q is free for the i_fma/i_cvt stream — the same
          // release S_FPW performs, minus the result wait (dq_ov is
          // polled by the vdiv_q grab ahead of the case instead).
          S_TVP_A: begin
            if (dq_ir) begin
              fp_iss_q <= 1'b0;
              st_q     <= S_TVP;
            end
          end
          // S_TVP: one fp op/cycle on lane A's shared fp_*_q port
          // (i_fma/i_cvt via fp_kind_q; i_fma2..4 are unused here so this
          // is identical on InterpFmaLanes==2 and GeomFeOnly==1).  tv_st_q
          // 0..12 replicate S_T{v}X..S_T{v}ZF's IEEE-754 ops and operands
          // bit-identically for vertex tv_v_q; the NEXT vertex's 1/w
          // divide overlaps on i_dsq in the background (vdiv_q).
          S_TVP: begin
            if (tv_st_q == 4'd12) begin
              // last step of vertex tv_v_q: capture viewport z + fp_res_q
              // (the *ZF dispatch states re-latch vz_q from fp_res_q with
              // the identical value), then advance or exit.
              vz_q[tv_v_q] <= fma_res;
              fp_res_q     <= fma_res;
              fp_iss_q     <= 1'b0;
              if (tv_v_q == 2'd0 && point_w) begin
                st_q <= S_T0ZF;
              end else if (tv_v_q == 2'd1 && line_w) begin
                st_q <= S_T1ZF;
              end else if (tv_v_q == 2'd2) begin
                st_q <= S_T2ZF;
              end else if (!vdiv_q || dq_ov) begin
                // next vertex's 1/w is available (the pre-case grab wrote
                // vrw_q[tv_v_q+1] on dq_ov, or it landed earlier).
                if (tv_v_q == 2'd0 && !line_w) begin
                  // triangle: launch background 1/w2 = DIV(1.0,pos_q[2][3])
                  fp_kind_q <= 2'd1; fp_o_q <= '0;
                  fp_a_q    <= 32'h3F800000; fp_b_q <= pos_q[2][3];
                  fp_iss_q  <= 1'b1;
                  vdiv_q    <= 1'b1;
                  tv_v_q    <= 2'd1;
                  tv_st_q   <= 4'd0;
                  st_q      <= S_TVP_A;
                end else begin
                  // line v0->v1 / tri v1->v2: needed 1/w already captured,
                  // no fresh divide — stay in S_TVP for the next vertex.
                  tv_v_q  <= tv_v_q + 2'd1;
                  tv_st_q <= 4'd0;
                end
              end else begin
                // next 1/w still computing — park until dq_ov.
                tv_st_q <= 4'd13;
              end
            end else if (tv_st_q == 4'd13) begin
              // wait-for-divide sub-step: identical next-vertex transition.
              if (!vdiv_q || dq_ov) begin
                if (tv_v_q == 2'd0 && !line_w) begin
                  fp_kind_q <= 2'd1; fp_o_q <= '0;
                  fp_a_q    <= 32'h3F800000; fp_b_q <= pos_q[2][3];
                  fp_iss_q  <= 1'b1;
                  vdiv_q    <= 1'b1;
                  tv_v_q    <= 2'd1;
                  tv_st_q   <= 4'd0;
                  st_q      <= S_TVP_A;
                end else begin
                  tv_v_q  <= tv_v_q + 2'd1;
                  tv_st_q <= 4'd0;
                end
              end
            end else begin
              // steps 0..11: capture the previous op's result and issue
              // the next — i_fma/i_cvt are fully pipelined (1-cycle), so
              // one op/cycle with the prior result read directly is
              // bit-identical to the serialized S_FPW chain.
              fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
              unique case (tv_st_q)
                4'd0: begin  // vnd[tv][0] = pos[tv][0]*vrw[tv]
                  fp_o_q <= 2'd2; fp_a_q <= pos_q[tv_v_q][0];
                  fp_b_q <= vrw_q[tv_v_q]; fp_c_q <= '0;
                end
                4'd1: begin  // vnd[tv][1] = pos[tv][1]*vrw[tv]
                  vnd_q[tv_v_q][0] <= fma_res;
                  fp_o_q <= 2'd2; fp_a_q <= pos_q[tv_v_q][1];
                  fp_b_q <= vrw_q[tv_v_q]; fp_c_q <= '0;
                end
                4'd2: begin  // vnd[tv][2] = pos[tv][2]*vrw[tv]
                  vnd_q[tv_v_q][1] <= fma_res;
                  fp_o_q <= 2'd2; fp_a_q <= pos_q[tv_v_q][2];
                  fp_b_q <= vrw_q[tv_v_q]; fp_c_q <= '0;
                end
                4'd3: begin  // ndc.x+1
                  vnd_q[tv_v_q][2] <= fma_res;
                  fp_o_q <= 2'd1; fp_a_q <= '0;
                  fp_b_q <= vnd_q[tv_v_q][0]; fp_c_q <= 32'h3F800000;
                end
                4'd4: begin  // x_screen = (ndc.x+1)*vphw + vp.x
                  fp_o_q <= 2'd0; fp_a_q <= fma_res;
                  fp_b_q <= vphw_q; fp_c_q <= act_vp_w.x;
                end
                4'd5: begin  // x_screen * 256
                  fp_o_q <= 2'd2; fp_a_q <= fma_res;
                  fp_b_q <= 32'h43800000; fp_c_q <= '0;
                end
                4'd6: begin  // F2I -> vxi (cvt)
                  fp_kind_q <= 2'd2; fp_o_q <= 2'd1;
                  fp_a_q <= fma_res;
                end
                4'd7: begin  // vxi = cv_res; issue ndc.y+1
                  vxi_q[tv_v_q] <= cv_res;
                  fp_o_q <= 2'd1; fp_a_q <= '0;
                  fp_b_q <= vnd_q[tv_v_q][1]; fp_c_q <= 32'h3F800000;
                end
                4'd8: begin  // y_screen = (ndc.y+1)*vphh + vp.y
                  fp_o_q <= 2'd0; fp_a_q <= fma_res;
                  fp_b_q <= vphh_q; fp_c_q <= act_vp_w.y;
                end
                4'd9: begin  // y_screen * 256
                  fp_o_q <= 2'd2; fp_a_q <= fma_res;
                  fp_b_q <= 32'h43800000; fp_c_q <= '0;
                end
                4'd10: begin // F2I -> vyi (cvt)
                  fp_kind_q <= 2'd2; fp_o_q <= 2'd1;
                  fp_a_q <= fma_res;
                end
                default: begin // 4'd11: vyi = cv_res; arm area on v2; z FMADD
                  vyi_q[tv_v_q] <= cv_res;
                  if (tv_v_q == 2'd2) area_arm_q <= 1'b1;
                  fp_o_q <= 2'd0; fp_a_q <= vnd_q[tv_v_q][2];
                  fp_b_q <= vpdz_q; fp_c_q <= act_vp_w.minz;
                end
              endcase
              tv_st_q <= tv_st_q + 4'd1;
            end
          end
          // -- area, cull, top-left, bbox, rcp_area --------------------------
          S_PR_AREA: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] rast area=%0d (%016x) front=%0d cull=%0d ff=%0d xy=(%0d,%0d)(%0d,%0d)(%0d,%0d) t=%0t",
                     area_q, area_q, front_w, dr_q.cull, dr_q.front_ccw,
                     32'(vxi_q[0]), 32'(vyi_q[0]), 32'(vxi_q[1]),
                     32'(vyi_q[1]), 32'(vxi_q[2]), 32'(vyi_q[2]), $time);
`endif
// pragma translate_on
            // front = (signed area > 0) == front_ccw, evaluated on the
            // PRE-swap area; cull[0]=FRONT, cull[1]=BACK.  G2b: the
            // face/cull decision is taken once on the clipped
            // polygon's first fan tri; later fan tris share its
            // winding (degenerate-area still drops each tri)
            if (clip_q && cfan_q > 4'd1) begin
              if (area_q == 64'sd0) begin
                t_pd();
                st_q <= S_PR_I0;
              end else begin
                vsw_q <= (area_q < 64'sd0);
                if (area_q < 64'sd0) begin
                  area_q <= -area_q;
                  {vxi_q[1], vxi_q[2]} <= {vxi_q[2], vxi_q[1]};
                  {vyi_q[1], vyi_q[2]} <= {vyi_q[2], vyi_q[1]};
                  {vz_q[1], vz_q[2]}   <= {vz_q[2], vz_q[1]};
                  {vrw_q[1], vrw_q[2]} <= {vrw_q[2], vrw_q[1]};
                end
                st_q <= S_PR_SHF;
              end
            end else if (area_q == 64'sd0 ||
                         (front_w && dr_q.cull[0]) ||
                         (!front_w && dr_q.cull[1])) begin
              clip_q <= 1'b0;      // cull aborts the whole clip fan
              p_q    <= p_q + f_topo_step(dr_q.topology);
              st_q   <= S_PR_I0;
            end else begin
              front_q <= front_w;
              vsw_q <= (area_q < 64'sd0);
              if (area_q < 64'sd0) begin
                // swap v1/v2: the math below sees a positive area
                area_q <= -area_q;
                {vxi_q[1], vxi_q[2]} <= {vxi_q[2], vxi_q[1]};
                {vyi_q[1], vyi_q[2]} <= {vyi_q[2], vyi_q[1]};
                {vz_q[1], vz_q[2]}   <= {vz_q[2], vz_q[1]};
                {vrw_q[1], vrw_q[2]} <= {vrw_q[2], vrw_q[1]};
              end
              // A1.3: same-facing primitives merge into the open FS
              // batch; a facing change with fragments pending flushes
              // first so the wave's per-batch FrontFacing bit stays
              // uniform.  slope_bias_late additionally flushes at every
              // primitive boundary so the late-Z bias sees a single
              // primitive's vz_q/span_w.  The flush runs the whole FS
              // wave + ROP and resumes here (S_PR_SHF) — the prim's
              // vertex/varying state is untouched by the flush.
              if (f_q != 6'd0 && (front_w != bat_front_q || slope_bias_late)) begin
                nf_q <= {1'b0, f_q}; f_q <= '0;
                flr_q <= S_PR_SHF;
                dret_q <= S_FLUSH; st_q <= S_DGATE;
              end else
                st_q <= S_PR_SHF;
            end
          end
          S_PR_SHF: begin
            shf_q <= (f_msb(area_q) > 6'd28) ? f_msb(area_q) - 6'd28
                                             : 6'd0;
            // edge geometry (post-swap order); E_k anchored at (k+1)%3,
            // direction to (k+2)%3
            ex_q[0]  <= vxi_q[1]; ey_q[0]  <= vyi_q[1];
            edx_q[0] <= vxi_q[2] - vxi_q[1];
            edy_q[0] <= vyi_q[2] - vyi_q[1];
            ex_q[1]  <= vxi_q[2]; ey_q[1]  <= vyi_q[2];
            edx_q[1] <= vxi_q[0] - vxi_q[2];
            edy_q[1] <= vyi_q[0] - vyi_q[2];
            ex_q[2]  <= vxi_q[0]; ey_q[2]  <= vyi_q[0];
            edx_q[2] <= vxi_q[1] - vxi_q[0];
            edy_q[2] <= vyi_q[1] - vyi_q[0];
            // top-left flags: include a zero edge iff it goes "up"
            // (anchor.y > end.y) or is a horizontal top edge (same y,
            // anchor.x < end.x); the opposite direction is never
            // top-left, so shared edges draw exactly once
            tl_q[0] <= (vyi_q[1] > vyi_q[2]) ||
                       (vyi_q[1] == vyi_q[2] && vxi_q[1] < vxi_q[2]);
            tl_q[1] <= (vyi_q[2] > vyi_q[0]) ||
                       (vyi_q[2] == vyi_q[0] && vxi_q[2] < vxi_q[0]);
            tl_q[2] <= (vyi_q[0] > vyi_q[1]) ||
                       (vyi_q[0] == vyi_q[1] && vxi_q[0] < vxi_q[1]);
            st_q <= S_PR_BBX;
          end
          S_PR_BBX: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] rast bbox empty=%0d x=[%0d,%0d] y=[%0d,%0d] sc=%0d,%0d %0dx%0d t=%0t",
                     bbox_empty, blo_x, bhi_x, blo_y, bhi_y,
                     dr_q.sc_x, dr_q.sc_y, dr_q.sc_w, dr_q.sc_h, $time);
`endif
// pragma translate_on
            // Wave-7: also cull when the bbox's strip range misses every
            // strip this pipe owns — skips S_PR_RCI (the 14-cycle 1/area
            // divide), S_PR_VF varying reads and the whole S_SCAN.  Dead
            // when PipeCount<=1 (f_pipe_owns_bbox always returns 1).
            // Wave-10B: Pipe0 in a broadcast draw must NOT cull on its own
            // tile ownership — a peer may own this bbox, and Pipe0 still has
            // to run setup once and push the descriptor at S_PR_RCD.  Only
            // bbox_empty (provably nothing rasterizes anywhere) culls here.
            if (bbox_empty ||
                (!bcast0_w &&
                 !f_pipe_owns_bbox(16'(blo_x), 16'(bhi_x),
                                   16'(blo_y), 16'(bhi_y)))) begin
              t_pd();
              st_q <= S_PR_I0;
            end else begin
              bx0_q <= 16'(blo_x); bx1_q <= 16'(bhi_x);
              by0_q <= 16'(blo_y); by1_q <= 16'(bhi_y);
              // G2b: the scan walks even-aligned 2x2 blocks, so the
              // cursor starts at the even pixel <= the bbox corner
              sx_q <= 16'(blo_x) & ~16'd1;
              sy_q <= 16'(blo_y) & ~16'd1;
              ec_arm_q <= HasPixBe;
              // I2F(area >> shf) then 1/x
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
              fp_a_q <= 32'(area_q >>> shf_q);
              fp_ret_q <= S_PR_RCI;
              t_fpgo();
            end
          end
          S_PR_RCI: begin
            fp_kind_q <= 2'd1; fp_o_q <= '0;
            fp_a_q <= 32'h3F800000; fp_b_q <= fp_res_q;
            fp_ret_q <= S_PR_RCD;
            t_fpgo();
          end
          S_PR_RCD: begin
            rcpa_q <= fp_res_q;
            varm_q <= dr_q.fs_in_mask;
            lc_q   <= '0;
            t_q    <= '0;
            if (bcast0_w) st_q <= S_PR_RCD2;
            else          st_q <= S_PR_VF;
          end
          S_PR_RCD2: begin
            if (|peer_mask_w) begin
              push_eob_q <= 1'b0;
              push_ret_q <= GeomFeOnly ? S_PR_I0 : (rcd_owns_q ? S_PR_VF : S_PR_I0);
              st_q       <= S_PR_PUSH;
            end else if (!GeomFeOnly && rcd_owns_q) begin
              st_q <= S_PR_VF;
            end else begin
              t_pd();
              st_q <= S_PR_I0;
            end
          end
          // ---- Wave-10B broadcast push / peer pop / clip-ring gate --------
          // S_PR_PUSH: Pipe0 holds one post-S_PR_RCD descriptor (or the
          // per-vertex-batch eob token) until the cluster accepts it into
          // every targeted peer FIFO.  fe_prim_vld_o/fe_prim_o/fe_prim_mask_o
          // are live for the whole state (prim_desc_w + push_eob_q).
          S_PR_PUSH: begin
            if (fe_prim_rdy_i) begin
              if (push_eob_q) eob_sent_q <= 1'b1;
              // Pipe0 owns no tile of this bbox -> retire the prim exactly
              // like the S_PR_BBX ownership-cull path did.
              if (!push_eob_q && push_ret_q == S_PR_I0) t_pd();
              st_q <= push_ret_q;
            end
          end
          // S_PR_WAIT: PipeId>0 peer pops its next broadcast descriptor.
          // fe_prim_pop_o is high this whole state while fe_prim_avail_i;
          // fe_prim_i is the FIFO head.  eob -> S_BATNEXT; a triangle
          // descriptor loads every post-S_PR_RCD register in one cycle and
          // rejoins the raster path at S_PR_VF, replicating the S_PR_AREA
          // facing/slope flush so each pipe's fragment batches stay
          // uniform-facing (and per-primitive under slope_bias_late).
          S_PR_WAIT: begin
            if (fe_prim_avail_i) begin
              if (fe_prim_i.eob) begin
                // Batch end = this pipe's prim-stream end: close the open
                // frag batch exactly like S_PR_I0's nv_q-exhaustion arm
                // (frags merge across same-facing prims; the batch closes
                // here, on a facing change, or on FSB full — never per
                // prim).  Peers bypass S_PR_I0, so without this the last
                // frag batch of every vertex batch would never launch.
                if (f_q != 6'd0) begin
                  nf_q <= {1'b0, f_q}; f_q <= '0;
                  flr_q <= S_BATNEXT;
                  dret_q <= S_FLUSH; st_q <= S_DGATE;
                end else
                  st_q <= S_BATNEXT;
              end else begin
                front_q      <= fe_prim_i.front;
                vsw_q        <= fe_prim_i.vsw;
                clip_q       <= fe_prim_i.clip;
                cfan_q       <= fe_prim_i.cfan;
                cpn_q        <= fe_prim_i.cpn;
                p_q          <= fe_prim_i.p;
                base_q       <= fe_prim_i.base;
                prim_layer_q <= fe_prim_i.prim_layer;
                prim_vp_q    <= fe_prim_i.prim_vp;
                bx0_q <= fe_prim_i.bx0; bx1_q <= fe_prim_i.bx1;
                by0_q <= fe_prim_i.by0; by1_q <= fe_prim_i.by1;
                shf_q <= fe_prim_i.shf; tl_q <= fe_prim_i.tl;
                rcpa_q <= fe_prim_i.rcpa; clp_q <= fe_prim_i.clp;
                area_q <= fe_prim_i.area;
                vxi_q[0] <= fe_prim_i.vxi0; vxi_q[1] <= fe_prim_i.vxi1;
                vxi_q[2] <= fe_prim_i.vxi2;
                vyi_q[0] <= fe_prim_i.vyi0; vyi_q[1] <= fe_prim_i.vyi1;
                vyi_q[2] <= fe_prim_i.vyi2;
                vz_q[0]  <= fe_prim_i.vz0;  vz_q[1]  <= fe_prim_i.vz1;
                vz_q[2]  <= fe_prim_i.vz2;
                vrw_q[0] <= fe_prim_i.vrw0; vrw_q[1] <= fe_prim_i.vrw1;
                vrw_q[2] <= fe_prim_i.vrw2;
                ex_q[0]  <= fe_prim_i.ex0;  ex_q[1]  <= fe_prim_i.ex1;
                ex_q[2]  <= fe_prim_i.ex2;
                ey_q[0]  <= fe_prim_i.ey0;  ey_q[1]  <= fe_prim_i.ey1;
                ey_q[2]  <= fe_prim_i.ey2;
                edx_q[0] <= fe_prim_i.edx0; edx_q[1] <= fe_prim_i.edx1;
                edx_q[2] <= fe_prim_i.edx2;
                edy_q[0] <= fe_prim_i.edy0; edy_q[1] <= fe_prim_i.edy1;
                edy_q[2] <= fe_prim_i.edy2;
                sx_q <= fe_prim_i.bx0 & ~16'd1;
                sy_q <= fe_prim_i.by0 & ~16'd1;
                ec_arm_q <= HasPixBe;
                varm_q <= dr_q.fs_in_mask;
                lc_q <= '0; t_q <= '0;
                // Broadcast tris are always polygon-FILL: clear any line/
                // point walker state a previous non-broadcast batch left.
                poly_ln_q <= 1'b0; poly_pt_q <= 1'b0;
                ln_q <= 1'b0; le_q <= '0;
                // Track clip-ring reads so Pipe0's S_CLP_WAIT knows this
                // peer still needs clp_q untouched (cleared at S_SCAN).
                clp_rd_q <= fe_prim_i.clip;
                // Replicate the S_PR_AREA facing/slope flush: with fragments
                // pending, a facing change (or the per-prim late-Z slope
                // mode) must drain the open batch before this prim scans.
                if (f_q != 6'd0 &&
                    (fe_prim_i.front != bat_front_q || slope_bias_late)) begin
                  nf_q <= {1'b0, f_q}; f_q <= '0;
                  flr_q <= S_PR_VF;
                  dret_q <= S_FLUSH; st_q <= S_DGATE;
                end else begin
                  st_q <= S_PR_VF;
                end
              end
            end
          end
          // S_CLP_WAIT: Pipe0 parks before a clip-space clip (S_CP_RP0)
          // until every peer has drained its clip-ring reads — clp_q is a
          // per-pipe scratch page peers alias via the broadcast descriptor,
          // so overwriting it under an in-flight peer varying fetch would
          // corrupt that peer's rasterization.  fe_peers_clp_safe_i is the
          // cluster's AND of (no clip descriptor queued in any peer FIFO)
          // and (no peer clp_rd_o).  Reached only from S_OC's triangle clip
          // branch while bcast0_w; dead when PipeCount<=1.
          S_CLP_WAIT: begin
            if (fe_peers_clp_safe_i) st_q <= S_CP_RP0;
          end
          // -- varying prefetch: masked locs × 3 verts → var_q --------------
          // (S_MPW chains the second word for mp_ret S_PR_VF/S_PR_VF2)
          S_PR_VF: begin
            if ((ec_arm_q || ec_prep_q || ec_s2_q || ec_s3_q) && HasPixBe) begin
              // wait 4 cycles for vso_unsw_pi_q -> vf_pi_q -> vf_m_q -> vf_rec_q to latch
            end else if (lc_q == 4'd8) begin
              // All (vert,loc) varying reads consumed — a broadcast peer's
              // clip-ring reads are done, so Pipe0's S_CLP_WAIT may proceed.
              if (!ec_busy_w) begin
                clp_rd_q <= 1'b0;
                st_q <= S_SCAN;
              end
            end else if (!varm_q[lc_q[2:0]]) begin
              lc_q <= lc_q + 4'd1;
            end else begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= vf_rec_q[t_q][31:0] + {25'h0, lc_q[2:0], 4'h0};
              mp_data_q <= '0; mp_strb_q <= '0;
              // Wave3: RopFastEn issues the whole 16 B varying record as
              // one 2-beat NR1 read (S_PR_VB); legacy keeps the two
              // single-beat S_PR_VF/S_PR_VF2 round-trips.
              mp_ret_q <= RopFastEn ? S_PR_VB : S_PR_VF;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          // -- scan loop: 2x2 blocks; a block with any covered pixel
          // emits four lane records (uncovered lanes = helpers) ------
          S_SCAN: begin
            // Wave-6: when the current quad row sits in a non-owned
            // 16-row strip, skip the whole strip in one cycle.  sy_q is
            // even-aligned and the strip boundary is a multiple of 16
            // (still even), so 2x2 quad and 16x16 TileBuf alignment are
            // preserved.  Jumping past by1_q takes the same primitive-
            // done exit as the normal row wrap (t_pd -> S_PR_I0).  The
            // compare uses '>' because a row AT by1_q is still scannable
            // (the normal exit fires on the >= test at that row's wrap,
            // after it has been scanned).  PipeCount==1 folds this arm
            // to dead logic.
            if (quad_mode) begin
              if (take_quad) begin
                lane_q <= '0;
                help_q <= !head_quad.mask[0];
                px_q <= head_quad.x;
                py_q <= head_quad.y;
                for (int k = 0; k < 3; k++) e_q[k] <= head_quad.base[k];
                if (pipe4_w && !fp_iss_q) begin
                  fp_kind_q <= 2'd2; fp_o_q <= '0; fp_mod_q <= 1'b0;
                  fp_a_q <= 32'($signed(head_quad.base[0]) >>> shf_q);
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd1;
                end
                st_q <= S_F_LE0;
              end else if (scan_end) begin
                t_pd();
                st_q <= S_PR_I0;
              end
            end else if (PipeCount > 1 && !f_pipe_owns_y(sy_q)) begin
              st_q <= S_SCAN_YSKIP;
            end
            else if (sx_q > bx1_q) begin
              sx_q <= bx0_q & ~16'd1;
              st_q <= S_SCAN_XWRAP;
            end
            // Wave-9: sx_q sits inside a non-owned 16-px X tile — skip
            // the whole tile in one cycle, landing on the next 16-px
            // boundary.  When that boundary lands past bx1_q the row is
            // done, so take the same wrap exit as sx_q>bx1_q (reset
            // sx_q, advance sy_q or finish the primitive).  PipeCount<=2
            // folds f_pipe_owns_x to 1 and this arm to dead logic.
            else if (PipeCount > 2 && !f_pipe_owns_x(sx_q)) begin
              st_q <= S_SCAN_XSKIP;
            end else if (blk_hit_eff) begin
              lane_q <= 2'd0;
              // MSAA: a lane is a helper only when NONE of its samples
              // are covered (off-centre coverage still shades).
              help_q <= (dr_q.msaa_samples > 3'd1) ? !f_mlany(2'd0)
                                                     : !f_lcov(2'd0);
              px_q   <= sx_q;
              py_q   <= sy_q;
              e_q[0] <= ec[0];
              e_q[1] <= ec[1];
              e_q[2] <= ec[2];
              if (pipe4_w && !fp_iss_q) begin
                fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                fp_a_q    <= 32'(ec[0] >>> shf_q);
                fp_iss_q  <= 1'b1;
                ik_q      <= 5'd1;
              end
              st_q <= S_F_LE0;
            end else begin
              if ((ScanQuadsPerClk >= 2) && (dr_q.msaa_samples <= 3'd1) &&
                  bx1_ge2_q && (sx_q <= bx1_m2_q) && !blk_hit_nx &&
                  !(PipeCount > 2 && sx_q[TS-1:0] == (TILE_PX - 2))) begin
                sx_q <= sx_q + 16'd4;
                for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_edy10_w[k];
              end else begin
                sx_q <= sx_q + 16'd2;
                for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_edy9_w[k];
              end
            end
          end
          S_SCAN_WRAP: begin
            for (int k = 0; k < 3; k++) begin
              ec_row_q[k] <= ec_row_q[k] + (64'(edx_q[k]) <<< 9);
              ec_q[k]     <= ec_row_q[k] + (64'(edx_q[k]) <<< 9);
            end
            st_q <= S_SCAN;
          end
          S_SCAN_XWRAP: begin
            if (sy_q >= by1_q) begin
              t_pd();
              st_q <= S_PR_I0;
            end else begin
              sy_q <= sy_q + 16'd2;
              for (int k = 0; k < 3; k++) begin
                ec_row_q[k] <= ec_row_q[k] + (64'(edx_q[k]) <<< 9);
                ec_q[k]     <= ec_row_q[k] + (64'(edx_q[k]) <<< 9);
              end
              st_q <= S_SCAN;
            end
          end
          S_SCAN_YSKIP: begin
            if (sy_strip_nxt_w > {16'h0, by1_q}) begin
              t_pd();
              st_q <= S_PR_I0;
            end else begin
              sy_q <= 16'(sy_strip_nxt_w);
              sx_q <= bx0_q & ~16'd1;
              for (int k = 0; k < 3; k++) begin
                ec_row_q[k] <= ec_row_q[k] + ec_yskip_delta_w[k];
                ec_q[k]     <= ec_row_q[k] + ec_yskip_delta_w[k];
              end
              st_q <= S_SCAN;
            end
          end
          S_SCAN_XSKIP: begin
            if (sx_skip_w > {16'h0, bx1_q}) begin
              sx_q <= bx0_q & ~16'd1;
              if (sy_q >= by1_q) begin
                t_pd();
                st_q <= S_PR_I0;
              end else begin
                sy_q <= sy_q + 16'd2;
                st_q <= S_SCAN_WRAP;
              end
            end else begin
              sx_q <= 16'(sx_skip_w);
              for (int k = 0; k < 3; k++) ec_q[k] <= ec_q[k] - ec_xskip_delta_w[k];
              st_q <= S_SCAN;
            end
          end
          // next lane of the block: reload its edge functions and
          // helper flag, then rerun the interpolation sequence
          S_F_LNEXT: begin
            help_q <= quad_mode ? !active_q.mask[lane_q] :
                      (dr_q.msaa_samples > 3'd1) ? !f_mlany(lane_q) : !f_lcov(lane_q);
            px_q <= (quad_mode ? active_q.x : sx_q) + {15'h0, lane_q[0]};
            py_q <= (quad_mode ? active_q.y : sy_q) + {15'h0, lane_q[1]};
            for (int k = 0; k < 3; k++) e_q[k] <= lnext_edge_w[k];
            if (ahead_mode && ahead_valid_q && !fp_iss_q) begin
              fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
              fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
              fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
              fp2_a_q <= ahead_cv_q[0]; fp2_b_q <= rcpa_q; fp2_c_q <= '0;
              fp3_a_q <= ahead_cv_q[1]; fp3_b_q <= rcpa_q; fp3_c_q <= '0;
              fp4_a_q <= ahead_cv_q[2]; fp4_b_q <= rcpa_q; fp4_c_q <= '0;
              ik_q <= 5'd2;
            end else begin
              ik_q <= 5'd0;
            end
            st_q <= S_F_LE0;
          end
          // -- per-fragment fp sequence (RP2): jobs issue one per
          //    cycle; each step captures the previous job's result and
          //    issues the next.  Step order matches the original arms
          //    except the divide moved ahead of the last two FMADDs so
          //    the divider works in parallel with them.  rs_q is the
          //    partial-sum scratch until the reciprocal lands in it.
          S_F_LE0: begin
            if (InterpFmaLanes >= 4) begin
              if (pipe4_w) begin
                // CS-1b collapsed fragment chain: i_cvt2/i_cvt3 convert
                // e1/e2 during ik0 alongside i_cvt's e0, so all three
                // N_c=E_c*rcpa issues land on lanes B/C/D at ik1; z0 and
                // P_c=N_c*vrw_c fan out at ik2, z01=W01's operands at
                // ik3, z/WSUM at ik4 — every fp op sees bit-identical
                // operands and opcodes to the serial ik0..6 chain in the
                // else branch, just issued one cycle earlier per stage.
                // Test the rounded WSUM, not vertex W: even equal vertex
                // weights can sum to a neighbouring float after rounding.
                if (ik_q == 5'd5 && (!need_rs_w || wsum_rcp_w[32])) begin
                  if (need_rs_w) rs_q <= wsum_rcp_w[31:0];
                  frag_invw_q <= fma2_res;
                  fz_q        <= fma_res;
                  fp_iss_q  <= 1'b0; fp2_iss_q <= 1'b0;
                  fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                  ik_q <= '0;
                  // Wave-29 29A: fold S_F_PXI inline.  fz_q is still being
                  // captured this cycle so zc_w is stale — only safe when
                  // depth_bounds_en==0 makes the bounds term dead; with
                  // bounds enabled keep the S_F_PXI dispatch so it sees
                  // the latched fz_q next cycle.
                  if (!dr_q.depth_bounds_en) t_pxi_fold();
                  else                       st_q <= S_F_PXI;
                end else if (ik_q <= 5'd5) begin
                  unique case (ik_q)
                    5'd0: begin   // CS-1b: CVT(e0) lane A; i_cvt2/i_cvt3
                                   // convert e1/e2 in parallel
                      fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                      fp_a_q <= 32'(e_q[0] >>> shf_q);
                      fp_iss_q <= 1'b1;
                    end
                    5'd1: begin   // N_c=E_c*rcpa on lanes B/C/D in parallel
                      fp_iss_q <= 1'b0;
                      fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
                      fp2_a_q <= cv_res;  fp2_b_q <= rcpa_q; fp2_c_q <= '0;
                      fp2_iss_q <= 1'b1;
                      fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
                      fp3_a_q <= cv2_res; fp3_b_q <= rcpa_q; fp3_c_q <= '0;
                      fp3_iss_q <= 1'b1;
                      fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0;
                      fp4_a_q <= cv3_res; fp4_b_q <= rcpa_q; fp4_c_q <= '0;
                      fp4_iss_q <= 1'b1;
                    end
                    5'd2: begin   // z0=N0*vz0+0 (A); P_c=N_c*vrw_c (B/C/D);
                                   // cap lam_q[0..2]<=N_c
                      t_issue_z0_p();
                    end
                    5'd3: begin   // z01=N1*vz1+z0 (A); W01=P0+P1 (B);
                                   // cap pv_q[0..2]<=P_c
                      t_issue_z01_w01();
                    end
                    5'd4: begin   // z=N2*vz2+z01 (A); WSUM=W01+P2 (B)
                      fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                      fp_a_q <= lam_q[2]; fp_b_q <= vz_q[2];
                      fp_c_q <= fma_res; fp_iss_q <= 1'b1;
                      fp2_o_q <= 2'd1; fp2_mod_q <= 1'b0;
                      fp2_a_q <= '0; fp2_b_q <= fma2_res;
                      fp2_c_q <= pv_q[2]; fp2_iss_q <= 1'b1;
                      fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                      if (split_first_w) begin
                        conv_q[2] <= fma3_res;
                        conv_q[3] <= fma4_res;
                        t_first_pair(1'b1, pv_q[0]);
                      end
                    end
                    default: begin // ik5: cap fz/frag_invw; 1/wsum on A
                      // FragCoord.w is sum(lambda_i / w_i), not the
                      // reciprocal used to normalize smooth varyings.
                      frag_invw_q <= fma2_res;
                      fz_q        <= fma_res;
                      fp2_iss_q <= 1'b0; fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                      if (rcp_fast_w) begin
                        // Wave-42: residual NR 1/wsum on i_fma — seed y0
                        // into rs_q and issue r0=fma(-x,y0,1.0); the
                        // ik8..ik13 arms finish y1..y3 = 1/wsum.
                        rs_q      <= rcp_y0_w;
                        fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                        fp_a_q <= {~fma2_res[31], fma2_res[30:0]}; // -x
                        fp_b_q <= rcp_y0_w;                        // y0
                        fp_c_q <= 32'h3F800000;                    // 1.0
                        fp_iss_q <= 1'b1;
                      end else begin
                        fp_kind_q <= 2'd1; fp_o_q <= 2'd0;
                        fp_a_q <= 32'h3F800000; fp_b_q <= fma2_res;
                        fp_iss_q <= 1'b1;
                      end
                    end
                  endcase
                  ik_q <= (ik_q == 5'd5 && rcp_fast_w) ? 5'd8 : (ik_q + 5'd1);
                end else if (ik_q == 5'd6) begin
                  // divider holds its accepted operands in its input pipe
                  // register; free fp_*_q once dq_ir shows acceptance
                  if (dq_ir) begin fp_iss_q <= 1'b0; ik_q <= 5'd7; end
                end else if (ik_q == 5'd7) begin // wait divider result / defer
                  if (dq_ov) begin
                    rs_q <= dq_res;                 // 1/wsum
                    // Wave-29 29A: fz_q was latched at ik5, so the folded
                    // S_F_PXI select sees the correct clamped z here.
                    ik_q <= '0; t_pxi_fold();
                  end else if (!dr_q.da_valid || help_q || dr_q.fs_late ||
                      // Wave3 D32 early-Z overlap: a single-sample
                      // D32_SFLOAT attachment with no stencil/bias runs
                      // S_DZ_* -> S_F_W0 -> S_F_W1 issuing zero fp or
                      // divider jobs (S_DZ_DI takes the raw-dz else arm,
                      // S_DZ_C2 is a comb compare, S_DZ_WR/S_F_W* are
                      // t_wq pushes), so the 1/wsum wait defers to the
                      // S_F_W1 rdiv_q drain exactly like the direct-to-W0
                      // path.  help_q may still set inside S_DZ_C2 — the
                      // frag then exits via S_F_W0 -> S_F_W1 which drains
                      // rdiv_q before rs_q is first consumed.
                      (dr_q.da_valid && !help_q && !dr_q.fs_late &&
                       (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT)) &&
                       !dr_q.stencil_en && !dr_q.depth_bias_en &&
                       (dr_q.msaa_samples <= 3'd1))) begin
                    // direct-to-W0 / D32-early-Z path: no fp job issues
                    // and no second divider can run before S_F_W1, so
                    // defer the 1/wsum wait — rdiv_q arms the async
                    // dq_res capture and the stall moves to S_F_W1
                    // (same as the legacy ik16 arm).
                    rdiv_q <= 1'b1;
                    ik_q    <= '0;
                    // Wave-29 29A: fz_q was latched at ik5 — fold S_F_PXI
                    // inline (29B may then fold S_F_W0 straight to W1).
                    t_pxi_fold();
                  end
                end else if (ik_q == 5'd8) begin
                  // Wave-42 NR step1: y1 = fma(y0, r0, y0) — rs_q=y0,
                  // fma_res=r0 (issued at ik5).  fp_kind_q stays 2'd0.
                  fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= rs_q; fp_b_q <= fma_res; fp_c_q <= rs_q;
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd9;
                end else if (ik_q == 5'd9) begin
                  // NR step2a: latch y1; r1 = fma(-x, y1, 1.0)
                  rs_q <= fma_res;
                  fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= {~frag_invw_q[31], frag_invw_q[30:0]}; // -x
                  fp_b_q <= fma_res;               // y1
                  fp_c_q <= 32'h3F800000;          // 1.0
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd10;
                end else if (ik_q == 5'd10) begin
                  // NR step2b: y2 = fma(y1, r1, y1)
                  fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= rs_q; fp_b_q <= fma_res; fp_c_q <= rs_q;
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd11;
                end else if (ik_q == 5'd11) begin
                  // NR step3a: latch y2; r2 = fma(-x, y2, 1.0)
                  rs_q <= fma_res;
                  fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= {~frag_invw_q[31], frag_invw_q[30:0]}; // -x
                  fp_b_q <= fma_res;               // y2
                  fp_c_q <= 32'h3F800000;          // 1.0
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd12;
                end else if (ik_q == 5'd12) begin
                  // NR step3b: y3 = fma(y2, r2, y2) = 1/wsum
                  fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= rs_q; fp_b_q <= fma_res; fp_c_q <= rs_q;
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd13;
                end else begin // ik_q == 5'd13: capture y3 = 1/wsum
                  rs_q <= fma_res;
                  fp_iss_q <= 1'b0;
                  ik_q <= '0;
                  // fz_q latched at ik5 -> folded S_F_PXI sees correct z.
                  t_pxi_fold();
                end
              end else begin
              // FP6-B overlapped fragment chain: lane A (i_fma + i_cvt +
              // i_dsq on the shared fp_*_q port) carries the serial
              // backbone CVT(e0..2) -> FMADD z-chain -> DIV(1/wsum); lanes
              // B/C/D (i_fma2/3/4, FMA-only) run the independent fan-out
              // N_c=E_c*rcpa, P_c=N_c*vrw_c, W01=P0+P1, WSUM=W01+P2 in
              // parallel.  Results are forwarded straight from fma*_res /
              // cv_res into the next op's operand flops (zero bubble), so
              // every fp op sees bit-identical operands to the legacy
              // register-read chain.  DIV issues at ik6 instead of ik13.
              if (ik_q == 5'd6 && pipe4_w && !need_rs_w) begin
                // Wave5 5A: no rs_q consumer exists (no barycentric
                // payload, no smooth varying) so the DIV(1.0,WSUM) and
                // the ik7/ik8 divider waits are dead cycles.  frag_invw_q
                // /fz_q still latch WSUM/z from the ik5/ik6 FMA results;
                // rdiv_q stays 0 so S_F_W1 never stalls and no late
                // dq_res can arrive.  Only reached on the quad path.
                frag_invw_q <= fma3_res;
                fz_q        <= fma_res;
                fp_iss_q  <= 1'b0; fp2_iss_q <= 1'b0;
                fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                ik_q <= '0;
                st_q <= S_F_PXI;
              end else if (ik_q <= 5'd6) begin
                unique case (ik_q)
                  5'd0: begin   // CVT(e0) lane A
                    fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                    fp_a_q <= 32'(e_q[0] >>> shf_q);
                    fp_iss_q <= 1'b1;
                  end
                  5'd1: begin   // CVT(e1) lane A; N0=E0*rcpa lane B
                    fp_a_q <= 32'(e_q[1] >>> shf_q);
                    fp_iss_q <= 1'b1;
                    fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
                    fp2_a_q <= cv_res; fp2_b_q <= rcpa_q; fp2_c_q <= '0;
                    fp2_iss_q <= 1'b1;
                  end
                  5'd2: begin   // CVT(e2) lane A; P0=N0*vrw0 lane B;
                                 // N1=E1*rcpa lane C; cap lam_q[0]<=N0
                    fp_a_q <= 32'(e_q[2] >>> shf_q);
                    fp_iss_q <= 1'b1;
                    fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
                    fp2_a_q <= fma2_res; fp2_b_q <= vrw_q[0];
                    fp2_c_q <= '0; fp2_iss_q <= 1'b1;
                    fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
                    fp3_a_q <= cv_res; fp3_b_q <= rcpa_q; fp3_c_q <= '0;
                    fp3_iss_q <= 1'b1;
                    lam_q[0] <= fma2_res;
                  end
                  5'd3: begin   // F0=N0*vz0+0 lane A; P1=N1*vrw1 lane C;
                                 // N2=E2*rcpa lane D; cap pv_q[0],lam_q[1]
                    fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                    fp_a_q <= lam_q[0]; fp_b_q <= vz_q[0];
                    fp_c_q <= 32'h0; fp_iss_q <= 1'b1;
                    fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
                    fp3_a_q <= fma3_res; fp3_b_q <= vrw_q[1];
                    fp3_c_q <= '0; fp3_iss_q <= 1'b1;
                    fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0;
                    fp4_a_q <= cv_res; fp4_b_q <= rcpa_q; fp4_c_q <= '0;
                    fp4_iss_q <= 1'b1;
                    pv_q[0]  <= fma2_res;
                    lam_q[1] <= fma3_res;
                  end
                  5'd4: begin   // F01=N1*vz1+F0 lane A; W01=P0+P1 lane B;
                                 // P2=N2*vrw2 lane D; cap lam_q[2],pv_q[1],fz_q
                    fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                    fp_a_q <= lam_q[1]; fp_b_q <= vz_q[1];
                    fp_c_q <= fma_res; fp_iss_q <= 1'b1;
                    fp2_o_q <= 2'd1; fp2_mod_q <= 1'b0;
                    fp2_a_q <= '0; fp2_b_q <= pv_q[0];
                    fp2_c_q <= fma3_res; fp2_iss_q <= 1'b1;
                    fp4_o_q <= 2'd2; fp4_mod_q <= 1'b0;
                    fp4_a_q <= fma4_res; fp4_b_q <= vrw_q[2];
                    fp4_c_q <= '0; fp4_iss_q <= 1'b1;
                    lam_q[2] <= fma4_res;
                    pv_q[1]  <= fma3_res;
                    fz_q     <= fma_res;
                  end
                  5'd5: begin   // Fz=N2*vz2+F01 lane A; WSUM=W01+P2 lane C;
                                 // cap pv_q[2],fz_q
                    fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                    fp_a_q <= lam_q[2]; fp_b_q <= vz_q[2];
                    fp_c_q <= fma_res; fp_iss_q <= 1'b1;
                    fp3_o_q <= 2'd1; fp3_mod_q <= 1'b0;
                    fp3_a_q <= '0; fp3_b_q <= fma2_res;
                    fp3_c_q <= fma4_res; fp3_iss_q <= 1'b1;
                    pv_q[2] <= fma4_res;
                    fz_q    <= fma_res;
                  end
                  default: begin // ik6: DIV(1.0,WSUM) lane A; cap fz_q,frag_invw_q
                    // FragCoord.w is sum(lambda_i / w_i), not the
                    // reciprocal used to normalize smooth varyings.
                    frag_invw_q <= fma3_res;
                    fz_q        <= fma_res;
                    fp_kind_q <= 2'd1; fp_o_q <= 2'd0;
                    fp_a_q <= 32'h3F800000; fp_b_q <= fma3_res;
                    fp_iss_q <= 1'b1;
                    fp2_iss_q <= 1'b0; fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                  end
                endcase
                ik_q <= ik_q + 5'd1;
              end else if (ik_q == 5'd7) begin
                // divider holds its accepted operands in its input pipe
                // register; free fp_*_q once dq_ir shows acceptance
                if (dq_ir) begin fp_iss_q <= 1'b0; ik_q <= 5'd8; end
              end else begin // ik_q == 8: wait divider result / defer
                if (dq_ov) begin
                  rs_q <= dq_res;                 // 1/wsum
                  ik_q <= '0; st_q <= S_F_PXI;
                end else if (!dr_q.da_valid || help_q || dr_q.fs_late ||
                    // Wave3 D32 early-Z overlap: a single-sample
                    // D32_SFLOAT attachment with no stencil/bias runs
                    // S_DZ_* -> S_F_W0 -> S_F_W1 issuing zero fp or
                    // divider jobs (S_DZ_DI takes the raw-dz else arm,
                    // S_DZ_C2 is a comb compare, S_DZ_WR/S_F_W* are
                    // t_wq pushes), so the 1/wsum wait defers to the
                    // S_F_W1 rdiv_q drain exactly like the direct-to-W0
                    // path.  help_q may still set inside S_DZ_C2 — the
                    // frag then exits via S_F_W0 -> S_F_W1 which drains
                    // rdiv_q before rs_q is first consumed.
                    (dr_q.da_valid && !help_q && !dr_q.fs_late &&
                     (dr_q.da.fmt == 8'(APU_IMG_FMT_D32_SFLOAT)) &&
                     !dr_q.stencil_en && !dr_q.depth_bias_en &&
                     (dr_q.msaa_samples <= 3'd1))) begin
                  // direct-to-W0 / D32-early-Z path: no fp job issues
                  // and no second divider can run before S_F_W1, so
                  // defer the 1/wsum wait — rdiv_q arms the async
                  // dq_res capture and the stall moves to S_F_W1
                  // (same as the legacy ik16 arm).
                  rdiv_q <= 1'b1;
                  ik_q    <= '0;
                  st_q    <= S_F_PXI;
                end
              end
              end
            end else begin
              unique case (ik_q)
                5'd0: begin
                  fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                  fp_a_q <= 32'(e_q[0] >>> shf_q);
                  fp_iss_q <= 1'b1;
                  ik_q <= 5'd1;
                end
                5'd1: begin lam_q[0] <= cv_res;
                       fp_a_q <= 32'(e_q[1] >>> shf_q);
                       fp_iss_q <= 1'b1; ik_q <= 5'd2; end
                5'd2: begin lam_q[1] <= cv_res;
                       fp_a_q <= 32'(e_q[2] >>> shf_q);
                       fp_iss_q <= 1'b1; ik_q <= 5'd3; end
                5'd3: begin lam_q[2] <= cv_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                       fp_a_q <= lam_q[0]; fp_b_q <= rcpa_q;
                       fp_iss_q <= 1'b1; ik_q <= 5'd4; end
                5'd4: begin lam_q[0] <= fma_res;
                       fp_a_q <= lam_q[1]; fp_b_q <= rcpa_q;
                       fp_iss_q <= 1'b1; ik_q <= 5'd5; end
                5'd5: begin lam_q[1] <= fma_res;
                       fp_a_q <= lam_q[2]; fp_b_q <= rcpa_q;
                       fp_iss_q <= 1'b1; ik_q <= 5'd6; end
                5'd6: begin lam_q[2] <= fma_res;
                       fp_a_q <= lam_q[0]; fp_b_q <= vrw_q[0];
                       fp_iss_q <= 1'b1; ik_q <= 5'd7; end
                5'd7: begin pv_q[0] <= fma_res;
                       fp_a_q <= lam_q[1]; fp_b_q <= vrw_q[1];
                       fp_iss_q <= 1'b1; ik_q <= 5'd8; end
                5'd8: begin pv_q[1] <= fma_res;
                       fp_a_q <= lam_q[2]; fp_b_q <= vrw_q[2];
                       fp_iss_q <= 1'b1; ik_q <= 5'd9; end
                5'd9: begin pv_q[2] <= fma_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
                       fp_a_q <= '0; fp_b_q <= pv_q[0]; fp_c_q <= pv_q[1];
                       fp_iss_q <= 1'b1; ik_q <= 5'd10; end
                5'd10: begin rs_q <= fma_res;
                        fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                        fp_a_q <= lam_q[0]; fp_b_q <= vz_q[0];
                        fp_c_q <= 32'h0;
                        fp_iss_q <= 1'b1; ik_q <= 5'd11; end
                5'd11: begin fz_q <= fma_res;
                        fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
                        fp_a_q <= '0; fp_b_q <= rs_q; fp_c_q <= pv_q[2];
                        fp_iss_q <= 1'b1; ik_q <= 5'd12; end
                5'd12: begin rs_q <= fma_res;
                        fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                        fp_a_q <= lam_q[1]; fp_b_q <= vz_q[1];
                        fp_c_q <= fz_q;
                        fp_iss_q <= 1'b1; ik_q <= 5'd13; end
                5'd13: begin fz_q <= fma_res;
                        frag_invw_q <= rs_q;
                        fp_kind_q <= 2'd1; fp_o_q <= 2'd0;
                        fp_a_q <= 32'h3F800000; fp_b_q <= rs_q;
                        fp_iss_q <= 1'b1; ik_q <= 5'd14; end
                5'd14: begin
                  if (dq_ir) begin
                    fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                    fp_a_q <= lam_q[2]; fp_b_q <= vz_q[2]; fp_c_q <= fz_q;
                    fp_iss_q <= 1'b1;
                    ik_q <= 5'd15;
                  end
                end
                5'd15: begin
                  fz_q <= fma_res;
                  fp_iss_q <= 1'b0;
                  if (dq_ov) begin rs_q <= dq_res; rsd_q <= 1'b1; end
                  ik_q <= 5'd16;
                end
                5'd16: begin
                  unique casez ({dq_ov, rsd_q, (!dr_q.da_valid || help_q || dr_q.fs_late)})
                    3'b1zz: begin
                      rs_q  <= dq_res;
                      rsd_q <= 1'b0;
                      ik_q  <= '0;
                      st_q  <= S_F_PXI;
                    end
                    3'b01z: begin
                      rsd_q <= 1'b0;
                      ik_q  <= '0;
                      st_q  <= S_F_PXI;
                    end
                    3'b001: begin
                      rdiv_q <= 1'b1;
                      ik_q   <= '0;
                      st_q   <= S_F_PXI;
                    end
                    default: ;
                  endcase
                end
                default: ;
              endcase
            end
          end
          S_F_PXI: begin
            if (pipe4_w) t_pxi_fold();
            else begin
              pxc_p_q  <= px_q;
              pxc_hi_q <= f_pxc_hi(px_q);
              pxc_sh_q <= 5'd16 - f_pxc_hi(px_q);
              st_q     <= S_F_PXI2;
            end
          end
          S_F_PXI2: begin
            conv_q[0] <= f_pxc_s2(pxc_p_q, pxc_hi_q, pxc_sh_q);
            st_q      <= S_F_PY2;
          end
          S_F_PY2: begin
            pxc_p_q  <= py_q;
            pxc_hi_q <= f_pxc_hi(py_q);
            pxc_sh_q <= 5'd16 - f_pxc_hi(py_q);
            st_q     <= S_F_PY3;
          end
          S_F_PY3: begin
            conv_q[1] <= f_pxc_s2(pxc_p_q, pxc_hi_q, pxc_sh_q);
            t_route_depth(1'b0);
          end
          // ---- early-Z: read depth, compare, optionally write ----
          S_DZ_RD: begin
            // FP10-B: 4x4 HiZ early-reject — the fragment is strictly
            // behind every depth already written in its quad (LESS/
            // LEQUAL only), so the DRAM depth read is skipped entirely.
            // Mirrors the S_DZ_C2 depth-fail transition exactly.
            if (hiz_can_rej_w) t_hiz_reject();
            else if ((HasDepthPipe && dpipe_hit_w) || rcache_a_take_w) begin
              // Wave-N / Cut-4: consume the prefetched or tile-cached 8B
              // depth beat without paying the S_MPW round-trip.
              t_depth_beat(dz_fast_w);
            end else if (!dpipe_busy) begin
              // A late prefetch still owns the aperture. Recheck its
              // parked result before falling back to a demand read.
              mp_we_q <= 1'b0;
              mp_addr_q <= dz_da_addr_w;
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_DZ_DI;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          S_DZ_DI: begin
            if (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)) begin
              // u16 -> f32 then *1/65535
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
              fp_a_q <= {16'h0, mp_res_q[16*px_q[1:0] +: 16]};
              fp_ret_q <= S_DZ_DM;
              t_fpgo();
            end else if (dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT)) begin
              stn_q <= mp_res_q[32*px_q[0] + 24 +: 8];
              std_q <= mp_res_q[32*px_q[0] +: 24];
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
              fp_a_q <= {8'h0, mp_res_q[32*px_q[0] +: 24]};
              fp_ret_q <= S_DZ_DM;
              t_fpgo();
            end else begin
              dz_q <= mp_res_q[32*px_q[0] +: 32];
              st_q <= S_DZ_C2;
            end
          end
          S_DZ_DM: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_b_q <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM))
                      ? 32'h37800080 : 32'h33800001;
            fp_ret_q <= S_DZ_C2;
            t_fpgo();
          end
          S_DZ_C2: begin
            if (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM) ||
                dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))
              dz_q <= fp_res_q;
            zc_reg_q   <= zc_w;
            dz_rhs_q   <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM) ||
                           dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))
                          ? fp_res_q : dz_q;
            dz_scmp_q  <= f_scmp(st_cmp_w, stn_q, st_ref_w, st_cmask_w);
            dz_sop_f_q <= f_sop(st_fail_w,  stn_q, st_ref_w, st_wmask_w);
            dz_sop_d_q <= f_sop(st_dfail_w, stn_q, st_ref_w, st_wmask_w);
            dz_sop_p_q <= f_sop(st_pass_w,  stn_q, st_ref_w, st_wmask_w);
            if (inline_z_q && hiz_can_rej_w) t_hiz_reject();
            else                             st_q <= S_DZ_C2A;
          end
          S_DZ_C2A: begin
            dz_dcmp_q <= f_dcmp(dr_q.depth_op, zc_reg_q, dz_rhs_q);
            st_q      <= S_DZ_C2B;
          end
          S_DZ_C2B: begin
            if (dr_q.stencil_en &&
                dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT) &&
                !dz_scmp_q) begin
              stn_q     <= dz_sop_f_q;
              st_hold_q <= 1'b1;
              help_q    <= 1'b1;
              st_q      <= S_DZ_WR;
            end else if (dr_q.stencil_en &&
                         dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT) &&
                         !dz_dcmp_q) begin
              stn_q     <= dz_sop_d_q;
              st_hold_q <= 1'b1;
              help_q    <= 1'b1;
              st_q      <= S_DZ_WR;
            end else begin
              st_hold_q <= 1'b0;
              if (dr_q.stencil_en && dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))
                stn_q <= dz_sop_p_q;
              if (!dz_dcmp_q) begin
                help_q <= 1'b1;
                if (pipe4_w) t_try_frag_xy(conv_q[0], conv_q[1]);
                else         st_q <= S_F_W0;
              end else if (dr_q.depth_write ||
                           (dr_q.stencil_en && dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))) begin
                st_q <= S_DZ_WR;
              end else begin
                if (pipe4_w) t_try_frag_xy(conv_q[0], conv_q[1]);
                else         st_q <= S_F_W0;
              end
            end
          end
          S_DZ_WR: begin
            if (wq_ok) begin
              t_wq(dz_da_addr_w,
                   dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                   ? {4{f_f32_u16(zc_w)}}
                   : dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT)
                   ? {2{stn_q, st_hold_q ? std_q : f_f32_u24(zc_w)}}
                   : {2{zc_w}},
                   dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                   ? 8'h03 << {px_q[1:0], 1'b0}
                   : 8'h0F << {px_q[0], 2'b00});
              st_q <= S_F_W0;
            end
          end
          // ---- MSAA Stage C: per-sample early-Z depth+stencil ---------
          // zc_w (the centre depth) is shared by every sample; only the
          // attachment address (+msaa_s_q*plane), the texel, and the
          // stencil byte differ per sample.  A failed sample clears only
          // its own ms_dpass_q bit — the fragment survives while any
          // covered sample still passes, and S_F_LSET folds the mask
          // into fs_msaa_q for the Stage D colour write.
          S_MSD0: begin
            // latch this fragment's coverage (lane_q/edge coeffs hold
            // for the whole loop) and arm the ran flag + clear mask.
            msaa_cov_q <= msaa_cov_w;
            ms_dpass_q <= 4'h0;
            ms_dran_q  <= 1'b1;
            if (ms_first_w == 3'd4) begin
              help_q <= 1'b1;                 // no covered sample (guard)
              st_q   <= S_F_W0;
            end else begin
              msaa_s_q <= ms_first_w[1:0];
              st_q    <= S_MSD_RD;
            end
          end
          S_MSD_RD: begin
            mp_we_q    <= 1'b0;
            mp_addr_q  <= ms_daddr_w;
            mp_data_q  <= '0; mp_strb_q <= '0;
            mp_ret_q   <= S_MSD_DI;
            mp_acked_q <= 1'b0;
            st_q       <= S_MPW;
          end
          S_MSD_DI: begin
            // decode this sample's texel exactly like S_DZ_DI — the
            // byte lanes are per-pixel (px_q) so they are sample-invariant.
            if (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)) begin
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
              fp_a_q <= {16'h0, mp_res_q[16*px_q[1:0] +: 16]};
              fp_ret_q <= S_MSD_DM;
              t_fpgo();
            end else if (dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT)) begin
              stn_q <= mp_res_q[32*px_q[0] + 24 +: 8];
              std_q <= mp_res_q[32*px_q[0] +: 24];
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
              fp_a_q <= {8'h0, mp_res_q[32*px_q[0] +: 24]};
              fp_ret_q <= S_MSD_DM;
              t_fpgo();
            end else begin
              dz_q <= mp_res_q[32*px_q[0] +: 32];
              st_q <= S_MSD_C;
            end
          end
          S_MSD_DM: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_b_q <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM))
                    ? 32'h37800080 : 32'h33800001;
            fp_ret_q <= S_MSD_C;
            t_fpgo();
          end
          S_MSD_C: begin
            msd_scmp_q <= ms_st_fail;
            msd_dcmp_q <= ms_dcmp;
            dz_sop_f_q <= f_sop(st_fail_w,  stn_q, st_ref_w, st_wmask_w);
            dz_sop_d_q <= f_sop(st_dfail_w, stn_q, st_ref_w, st_wmask_w);
            dz_sop_p_q <= f_sop(st_pass_w,  stn_q, st_ref_w, st_wmask_w);
            st_q       <= S_MSD_CB;
          end
          S_MSD_CB: begin
            if (ms_st_act && msd_scmp_q) begin
              stn_q                <= dz_sop_f_q;
              st_hold_q            <= 1'b1;
              ms_dpass_q[msaa_s_q] <= 1'b0;
              st_q                 <= S_MSD_WR;
            end else if (ms_st_act && !msd_dcmp_q) begin
              stn_q                <= dz_sop_d_q;
              st_hold_q            <= 1'b1;
              ms_dpass_q[msaa_s_q] <= 1'b0;
              st_q                 <= S_MSD_WR;
            end else begin
              st_hold_q <= 1'b0;
              if (ms_st_act) stn_q <= dz_sop_p_q;
              if (!msd_dcmp_q) begin
                ms_dpass_q[msaa_s_q] <= 1'b0;
                st_q                 <= S_MSD_NX;
              end else begin
                ms_dpass_q[msaa_s_q] <= 1'b1;
                // write this sample's depth(+stencil): always for
                // D24S8+stencil_en (stencil updates on every outcome),
                // else only a passing depth_write.
                st_q <= (dr_q.depth_write || ms_st_act) ? S_MSD_WR
                                                       : S_MSD_NX;
              end
            end
          end
          S_MSD_WR: begin
            if (wq_ok) begin
              t_wq(ms_daddr_w,
                   dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                   ? {4{f_f32_u16(zc_w)}}
                   : dr_q.da.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT)
                   ? {2{stn_q, st_hold_q ? std_q : f_f32_u24(zc_w)}}
                   : {2{zc_w}},
                   dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)
                   ? 8'h03 << {px_q[1:0], 1'b0}
                   : 8'h0F << {px_q[0], 2'b00});
              st_q <= S_MSD_NX;
            end
          end
          S_MSD_NX: begin
            if (ms_nx_w == 3'd4)
              st_q <= S_MSD_DONE;
            else begin
              msaa_s_q <= ms_nx_w[1:0];
              st_q    <= S_MSD_RD;
            end
          end
          S_MSD_DONE: begin
            // no covered sample passed depth+stencil -> the whole
            // fragment is a helper; per-sample depth/stencil writes
            // already landed.  Any pass leaves help_q clear so Stage D
            // can colour the surviving samples.
            if (ms_dpass_q == 4'h0) help_q <= 1'b1;
            st_q <= S_F_W0;
          end
          // write fs_in slot0 {px+.5, py+.5, z, inverse clip W}
          S_F_W0: begin
            // FP6 bank-reuse guard: while i_drain still owns the bank
            // frag production would write (frag_bank_hold_w), hold here —
            // do NOT issue t_wq or reach t_frag_done, which would
            // overwrite the fsxy_q/fs_help_q the drain is reading.  Every
            // frag-XY acceptance path shares t_try_frag_xy's
            // coord_ready_w && !frag_bank_hold_w gate (the FragCoord slot
            // may be omitted on skip_coord_w but the bank hold still
            // applies) — the inline t_route_depth
            // and S_DZ_C2 fast paths call it directly and only detour
            // through this state on a full queue or held bank, so no
            // fs_*_q[wr_bank_q] write can slip past the drain.
            t_try_frag_xy(conv_q[0], conv_q[1]);
          end
          S_F_W1: begin
            // FP6: rdiv_q still armed means the deferred 1/wsum capture
            // has not landed. Drain it before advancing to the varyings.
            if (pipe4_w) begin
              // Wave5 5B: dispatch the first post-FragCoord step directly
              // from here, overlapping the 1/wsum divider with the
              // interpolation chain instead of draining it up front.
              // Every arm pushes the identical {frag_invw_q,fz_q} FragCoord
              // zw record word as the legacy path (omitted when
              // skip_coord_w drops the slot); only the FOLLOW-ON state and
              // (for the rs_q consumers) the drain gate differ.
              if (|dr_q.fs_bary_mask != 2'b00) begin
                // Case1 barycentric: rs_q feeds the WB0 perspective
                // products, so still drain rdiv_q — but issue those
                // products this same cycle and land on WB1 (skips WB0).
                if (wq_ok && !rdiv_q) begin
                  t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd8,
                       {frag_invw_q, fz_q}, 8'hFF);
                  lc_q <= '0;
                  // identical operands to S_F_WB0's quad issue
                  fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                  fp_a_q <= pv_q[0]; fp_b_q <= rs_q; fp_c_q <= '0;
                  fp_iss_q <= 1'b1;
                  fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
                  fp2_a_q <= pv_q[1]; fp2_b_q <= rs_q; fp2_c_q <= '0;
                  fp2_iss_q <= 1'b1;
                  fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
                  fp3_a_q <= pv_q[2]; fp3_b_q <= rs_q; fp3_c_q <= '0;
                  fp3_iss_q <= 1'b1;
                  st_q <= S_F_WB1;
                end
              end else if (first_var_w == 4'd8) begin
                // Case2: no active varying locations — land directly on
                // the fragment-complete check (lc_q==8).  need_rs_w==0
                // here so 5A already skipped the divider (rdiv_q==0).
                if (coord_ready_w && !rdiv_q) begin
                  if (!skip_coord_w) t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd8,
                       {frag_invw_q, fz_q}, 8'hFF);
                  lc_q <= 4'd8;
                  // Wave-29 29C: no varyings — run the fragment-complete
                  // + quad advance inline, skipping the S_F_LSET cycle.
                  t_frag_done();
                end
              end else if (dr_q.fs_per_vtx_mask[first_var_w[2:0]]) begin
                // Case3 PerVertexKHR first location: no interpolation
                // and no rs_q — preload conv_q and take the VW0 write
                // path immediately, without waiting on the divider.
                if (coord_ready_w) begin
                  if (!skip_coord_w) t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd8,
                       {frag_invw_q, fz_q}, 8'hFF);
                  conv_q[0] <= var_q[pv_idx_w][first_var_w[2:0]][0];
                  conv_q[1] <= var_q[pv_idx_w][first_var_w[2:0]][1];
                  conv_q[2] <= var_q[pv_idx_w][first_var_w[2:0]][2];
                  conv_q[3] <= var_q[pv_idx_w][first_var_w[2:0]][3];
                  lc_q <= first_var_w;
                  c_q  <= '0;
                  st_q <= S_F_VW0;
                end
              end else begin
                // Case4 smooth first location (hot): push FragCoord.w/z
                // now (skipped when skip_coord_w omits the slot) and run
                // op1..op2 while the divider finishes; the
                // S_F_V0 ik5 sub-step covers a still-in-flight rs_q at
                // op3, so no rdiv drain is needed here.
                if (coord_ready_w) begin
                  if (!skip_coord_w) t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd8,
                       {frag_invw_q, fz_q}, 8'hFF);
                  lc_q <= first_var_w;
                  c_q  <= '0;
                  if (ik_q == 5'd2) begin
                    t_fv2op(first_var_w[2:0]);
                    ik_q <= 5'd3;
                  end else begin
                    t_fv1op(first_var_w[2:0], 1'b0);
                    ik_q <= 5'd2;
                  end
                  st_q <= S_F_V0;
                end
              end
            end else if (wq_ok && !rdiv_q) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd8,
                   {frag_invw_q, fz_q}, 8'hFF);
              lc_q <= '0;
              // fragmentShaderBarycentric: when the FS declares either
              // BaryCoord*KHR builtin, detour through the BP states to
              // emit the 24 B payload at record +144 before the
              // per-location varying writes.  rs_q is final here (the
              // rdiv drain above just proved it) and lam_q/pv_q still
              // hold this fragment's ik-chain weights.
              st_q <= |dr_q.fs_bary_mask ? S_F_WB0 : S_F_LSET;
            end
          end
          // -- fragmentShaderBarycentric payload -------------------------
          // FS-in record +144..167: {BaryCoordKHR.xyz = pv_i*rs_q
          // (perspective-corrected), BaryCoordNoPerspKHR.xyz = lam_q
          // (screen-space linear λ_i, already normalized by 1/area)}.
          // Three 8 B t_wq writes cover all six words; the nopersp half
          // needs no fp work — lam_q[i] are already final f32 values.
          // fp discipline mirrors S_F_LE0/S_F_V0: operands sit in the
          // fp_*_q flops, the NumPipeRegs(0) FMA returns fma_res
          // combinationally the same cycle in_valid is high, and the
          // next state captures it.
          S_F_WB0: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= pv_q[0]; fp_b_q <= rs_q; fp_c_q <= '0;
            fp_iss_q <= 1'b1;
            fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
            fp2_a_q <= pv_q[1]; fp2_b_q <= rs_q; fp2_c_q <= '0;
            fp2_iss_q <= 1'b1;
            if (pipe4_w) begin
              // CS-1: issue pv2*rs on the third lane in parallel — all
              // three perspective products land in WB1, skipping WB2.
              fp3_o_q <= 2'd2; fp3_mod_q <= 1'b0;
              fp3_a_q <= pv_q[2]; fp3_b_q <= rs_q; fp3_c_q <= '0;
              fp3_iss_q <= 1'b1;
            end
            st_q <= S_F_WB1;
          end
          S_F_WB1: begin
            conv_q[0] <= fma_res;              // persp.x = pv0*rs
            conv_q[1] <= fma2_res;             // persp.y = pv1*rs
            conv_q[2] <= fma3_res;             // persp.z = pv2*rs (lane C)
            if (pipe4_w) begin
              fp_iss_q <= 1'b0; fp2_iss_q <= 1'b0; fp3_iss_q <= 1'b0;
              if (wq_ok) begin
                // CS-1: fold S_F_WB3's +144 push into this cycle —
                // {fma2_res,fma_res} = {persp.y,persp.x} exactly as
                // WB3's {conv_q[1],conv_q[0]} would read next cycle.
                t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) +
                     64'd144, {fma2_res, fma_res}, 8'hFF);
                st_q <= S_F_WB4;
              end else
                st_q <= S_F_WB3;   // wq full: WB3 pushes +144 from conv_q
            end else begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
              fp_a_q <= pv_q[2]; fp_b_q <= rs_q; fp_c_q <= '0;
              fp_iss_q <= 1'b1;
              fp2_iss_q <= 1'b0;
              st_q <= S_F_WB2;
            end
          end
          S_F_WB2: begin
            conv_q[2] <= fma_res;              // persp.z = pv2*rs
            fp_iss_q <= 1'b0;
            st_q <= S_F_WB3;
          end
          S_F_WB3: begin
            if (wq_ok) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd144,
                   {conv_q[1], conv_q[0]}, 8'hFF);   // {persp.y, persp.x}
              st_q <= S_F_WB4;
            end
          end
          S_F_WB4: begin
            if (wq_ok) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd152,
                   {lam_q[0], conv_q[2]}, 8'hFF);    // {nopersp.x, persp.z}
              st_q <= S_F_WB5;
            end
          end
          S_F_WB5: begin
            if (wq_ok) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd160,
                   {lam_q[2], lam_q[1]}, 8'hFF);     // {nopersp.z, nopersp.y}
              st_q <= S_F_LSET;
            end
          end
          // per-location interpolation
          S_F_LSET: begin
            if (lc_q == 4'd8) t_frag_done();
            else if (!varm_q[lc_q[2:0]]) begin
              lc_q <= lc_q + 4'd1;
            end else if (dr_q.fs_per_vtx_mask[lc_q[2:0]]) begin
              // KHR_fragment_shader_barycentric PerVertexKHR + EXT_provoking_vertex
              conv_q[0] <= var_q[pv_idx_w][lc_q[2:0]][0];
              conv_q[1] <= var_q[pv_idx_w][lc_q[2:0]][1];
              conv_q[2] <= var_q[pv_idx_w][lc_q[2:0]][2];
              conv_q[3] <= var_q[pv_idx_w][lc_q[2:0]][3];
              c_q  <= '0;
              st_q <= S_F_VW0;
            end else begin
              c_q <= '0;
              if (pipe4_w) begin
                // CS-1: pre-issue op0 for this location so S_F_V0
                // resumes at ik_q==1 (op1) — same zero-bubble entry as
                // the S_F_VW1 hand-off.
                t_fv0op0(lc_q[2:0]);
                ik_q <= 5'd1;
              end
              st_q <= S_F_V0;
            end
          end
          S_F_V0: begin
            if (InterpFmaLanes >= 4) begin
              // FP6-B quad-FMA: the 16 per-location jobs form 4
              // independent per-component chains; issue all four
              // components of one op per cycle on the four FMA lanes —
              // ik_q counts vec4-steps 0..4 (4=done).  Step s covers op s:
              //   0 MUL pv0*V0[c]          1 FMADD pv1*V1[c]+acc
              //   2 FMADD pv2*V2[c]+acc    3 MUL acc*rs_q
              // lane->comp: i_fma->0 i_fma2->1 i_fma3->2 i_fma4->3.
              // The accumulator for op s+1 is the just-computed
              // fma*_res of op s (available this cycle), captured into
              // fp*_c_q — bit-identical to the legacy conv_q-read
              // accumulator with ZERO pipeline bubble.  conv_q[c] is
              // overwritten each step and only the final result is
              // consumed downstream — op3 normally, or op2 directly
              // when unit_norm_w skips the ×1.0 (rs_q==1.0) step.
              // Wave5 5B: ik_q==5 is the wait-for-rs_q sub-step — conv_q
              // must keep holding op2's accumulator there, so skip the
              // capture while parked.
              if (ik_q != 5'd0 && ik_q != 5'd5) begin
                conv_q[0] <= fma_res;
                conv_q[1] <= fma2_res;
                conv_q[2] <= fma3_res;
                conv_q[3] <= fma4_res;
                fp_res_q <= fma2_res;
              end
              if (ik_q == 5'd4 || unit_norm_w || early_unit_w) begin
                fp_iss_q <= 1'b0; fp2_iss_q <= 1'b0;
                fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                ik_q <= '0;
                if (pipe4_w && wq_ok) begin
                  // CS-1: fold S_F_VW0's {comp1,comp0} write into this
                  // exit cycle — conv_q already latched the final
                  // results above (op3, or op2 under unit_norm_w) for
                  // S_F_VW1's {comp3,comp2} push.  fma*_res still hold
                  // those same final results this cycle.
                  t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) +
                       64'd16 + {28'h0, lc_q[2:0], 4'h0},
                       {fma2_res, fma_res}, 8'hFF);
                  // Cut C: pre-launch the next unit of work on this
                  // accepted exit so S_F_VW1 resumes the chain one
                  // ik-step ahead (see t_prelaunch_vw1).
                  t_prelaunch_vw1();
                  st_q <= S_F_VW1;
                end else begin
                  if (pre_low_w) t_pre_edge(); else vw1_pre_q <= 2'd0;
                  st_q <= S_F_VW0;
                end
              end else if (pipe4_w && ik_q == 5'd3 && rdiv_q) begin
                // Wave5 5B: op3 multiplies by rs_q but the deferred
                // 1/wsum divider has not landed yet.  conv_q already
                // holds op2's accumulator (captured above this cycle);
                // park at ik_q==5 and deassert every lane until rdiv_q
                // clears — op0..op2 already ran in parallel with it.
                fp_iss_q  <= 1'b0; fp2_iss_q <= 1'b0;
                fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                ik_q <= 5'd5;
              end else if (pipe4_w && ik_q == 5'd5) begin
                // Wave5 5B wait-for-rs_q sub-step: once the divider
                // result has been grabbed (rdiv_q==0 -> rs_q final)
                // issue op3 = conv_q[op2 acc]*rs_q on all four lanes.
                // conv_q is NOT re-captured here (guarded above) so it
                // still holds op2's exact per-component accumulator —
                // bit-identical to the zero-bubble fma*_res forward.
                if (!rdiv_q) begin
                  fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
                  fp_o_q <= 2'd2; fp_a_q <= conv_q[0];
                  fp_b_q <= rs_q; fp_c_q <= '0;
                  fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
                  fp2_o_q <= 2'd2; fp2_a_q <= conv_q[1];
                  fp2_b_q <= rs_q; fp2_c_q <= '0;
                  fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
                  fp3_o_q <= 2'd2; fp3_a_q <= conv_q[2];
                  fp3_b_q <= rs_q; fp3_c_q <= '0;
                  fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
                  fp4_o_q <= 2'd2; fp4_a_q <= conv_q[3];
                  fp4_b_q <= rs_q; fp4_c_q <= '0;
                  ik_q <= 5'd4;
                end
              end else begin
                fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
                fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
                fp3_mod_q <= 1'b0; fp3_iss_q <= 1'b1;
                fp4_mod_q <= 1'b0; fp4_iss_q <= 1'b1;
                unique case (ik_q[1:0])
                  2'd0: begin  // op0: pv0*V0[c]
                    fp_o_q <= 2'd2; fp_a_q <= pv_q[0];
                    fp_b_q <= var_q[0][lc_q[2:0]][0]; fp_c_q <= '0;
                    fp2_o_q <= 2'd2; fp2_a_q <= pv_q[0];
                    fp2_b_q <= var_q[0][lc_q[2:0]][1]; fp2_c_q <= '0;
                    fp3_o_q <= 2'd2; fp3_a_q <= pv_q[0];
                    fp3_b_q <= var_q[0][lc_q[2:0]][2]; fp3_c_q <= '0;
                    fp4_o_q <= 2'd2; fp4_a_q <= pv_q[0];
                    fp4_b_q <= var_q[0][lc_q[2:0]][3]; fp4_c_q <= '0;
                  end
                  2'd1: begin  // op1: pv1*V1[c]+acc
                    fp_o_q <= 2'd0; fp_a_q <= pv_q[1];
                    fp_b_q <= var_q[1][lc_q[2:0]][0]; fp_c_q <= fma_res;
                    fp2_o_q <= 2'd0; fp2_a_q <= pv_q[1];
                    fp2_b_q <= var_q[1][lc_q[2:0]][1]; fp2_c_q <= fma2_res;
                    fp3_o_q <= 2'd0; fp3_a_q <= pv_q[1];
                    fp3_b_q <= var_q[1][lc_q[2:0]][2]; fp3_c_q <= fma3_res;
                    fp4_o_q <= 2'd0; fp4_a_q <= pv_q[1];
                    fp4_b_q <= var_q[1][lc_q[2:0]][3]; fp4_c_q <= fma4_res;
                  end
                  2'd2: t_fv2op(lc_q[2:0]);  // op2: pv2*V2[c]+acc
                  default: begin  // op3: acc*rs_q
                    fp_o_q <= 2'd2; fp_a_q <= fma_res;
                    fp_b_q <= rs_q; fp_c_q <= '0;
                    fp2_o_q <= 2'd2; fp2_a_q <= fma2_res;
                    fp2_b_q <= rs_q; fp2_c_q <= '0;
                    fp3_o_q <= 2'd2; fp3_a_q <= fma3_res;
                    fp3_b_q <= rs_q; fp3_c_q <= '0;
                    fp4_o_q <= 2'd2; fp4_a_q <= fma4_res;
                    fp4_b_q <= rs_q; fp4_c_q <= '0;
                  end
                endcase
                ik_q <= ik_q + 5'd1;
              end
            end else begin
            // per-location varying chain (RP2 + FP6-opt(i)): the 16
            // jobs form 4 independent per-component chains, so they
            // issue as 8 component PAIRS, two per cycle — ik_q counts
            // pair-steps 0..8 (8=done).  Step p covers jobs {2p,2p+1}:
            //   op = p[2:1]: 0 MUL pv0*V0[c]   1 FMADD pv1*V1[c]+acc
            //                 2 FMADD pv2*V2[c]+acc   3 MUL acc*rs_q
            //   lane A (i_fma) -> comp fp_ca, lane B (i_fma2) -> fp_cb.
            // The two jobs in a pair are the same op on adjacent
            // components — independent, so both lanes run in parallel;
            // per-component op order is unchanged (bit-identical).
            // conv_q[c] is the per-component accumulator: a pair-step
            // captures the previous pair's two results one cycle after
            // issue; the comp-pairs alternate {0,1}/{2,3} so the capture
            // and the next issue never touch the same conv_q slot.
            if (ik_q != 5'd0) begin
              conv_q[fp_pa] <= fma_res;
              conv_q[fp_pb] <= fma2_res;
              fp_res_q <= fma2_res;
            end
            if (ik_q == 5'd8) begin
              fp_iss_q <= 1'b0; fp2_iss_q <= 1'b0;
              ik_q <= '0; st_q <= S_F_VW0;
            end else begin
              fp_kind_q <= 2'd0; fp_mod_q <= 1'b0; fp_iss_q <= 1'b1;
              fp2_mod_q <= 1'b0; fp2_iss_q <= 1'b1;
              unique case (fp_op)
                2'd0: begin  // op0: pv0*V0[c]
                  fp_o_q <= 2'd2; fp_a_q <= pv_q[0];
                  fp_b_q <= var_q[0][lc_q[2:0]][fp_ca];
                  fp_c_q <= '0;
                  fp2_o_q <= 2'd2; fp2_a_q <= pv_q[0];
                  fp2_b_q <= var_q[0][lc_q[2:0]][fp_cb];
                  fp2_c_q <= '0;
                end
                2'd1: begin  // op1: pv1*V1[c]+conv[c]
                  fp_o_q <= 2'd0; fp_a_q <= pv_q[1];
                  fp_b_q <= var_q[1][lc_q[2:0]][fp_ca];
                  fp_c_q <= conv_q[fp_ca];
                  fp2_o_q <= 2'd0; fp2_a_q <= pv_q[1];
                  fp2_b_q <= var_q[1][lc_q[2:0]][fp_cb];
                  fp2_c_q <= conv_q[fp_cb];
                end
                2'd2: begin  // op2: pv2*V2[c]+conv[c]
                  fp_o_q <= 2'd0; fp_a_q <= pv_q[2];
                  fp_b_q <= var_q[2][lc_q[2:0]][fp_ca];
                  fp_c_q <= conv_q[fp_ca];
                  fp2_o_q <= 2'd0; fp2_a_q <= pv_q[2];
                  fp2_b_q <= var_q[2][lc_q[2:0]][fp_cb];
                  fp2_c_q <= conv_q[fp_cb];
                end
                default: begin  // op3: conv[c]*rs_q
                  fp_o_q <= 2'd2; fp_a_q <= conv_q[fp_ca];
                  fp_b_q <= rs_q; fp_c_q <= '0;
                  fp2_o_q <= 2'd2; fp2_a_q <= conv_q[fp_cb];
                  fp2_b_q <= rs_q; fp2_c_q <= '0;
                end
              endcase
              ik_q <= ik_q + 5'd1;
            end
            end
          end
          S_F_VW0: begin
            if (wq_ok) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) +
                   64'd16 + {28'h0, lc_q[2:0], 4'h0},
                   {conv_q[1], conv_q[0]}, 8'hFF);
              if (pipe4_w) begin
                // Match the S_F_V0 exit: hold all four lanes idle, then let
                // the prelaunch assert only the lanes it needs.  This is
                // the same tag schedule the direct S_F_V0->S_F_VW1 route
                // uses, moved onto the accepted write so nothing is
                // speculated while the queue is full.  Cut Q2: when the
                // low write stalled with the successor's N_c parked (tag
                // 2), issue its z0/P_c/lam now (tag 3) so the fold resumes
                // at ik4 — the S_F_VW1 window no longer carries lookahead.
                fp_iss_q  <= 1'b0; fp2_iss_q <= 1'b0;
                fp3_iss_q <= 1'b0; fp4_iss_q <= 1'b0;
                if (vw1_pre_q == 2'd2) begin
                  t_issue_z0_p();
                  vw1_pre_q <= 2'd3;
                end else t_prelaunch_vw1();
              end
              st_q <= S_F_VW1;
            end
          end
          S_F_VW1: begin
            if (wq_ok) begin
              // Cut C/Q2: vw1_pre_q still reads its pre-clear value this
              // cycle (the pre-case default-clear lands next edge), so
              // the branches below and t_frag_done see what the accepted
              // S_F_V0 exit or S_F_VW0 low write armed.  The flag
              // self-clears via that default.
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) +
                   64'd16 + {28'h0, lc_q[2:0], 4'h0} + 64'd8,
                   {conv_q[3], conv_q[2]}, 8'hFF);
              // land the cursor on the next ACTIVE location (nva_w) or 8
              // = fragment done; a hit goes straight to V0 and skips the
              // LSET dispatch cycle, masked-off slots cost nothing.
              lc_q <= nva_w;
              c_q  <= '0;
              if (pipe4_w && (nva_w != 4'd8) &&
                  !dr_q.fs_per_vtx_mask[nva_w[2:0]]) begin
                if (vw1_pre_q == 2'd1) begin
                  // Cut C: op0 for nva_w was pre-issued at the prior
                  // accepted write — launch op1 now (acc = op0's fma*_res)
                  // and resume S_F_V0 at ik_q==2 (op2).
                  t_fv1op(nva_w[2:0], 1'b0);
                  ik_q <= 5'd2;
                end else begin
                  // CS-1: pre-issue op0 for the next varying location so
                  // S_F_V0 resumes at ik_q==1 (op1) — saves the issue
                  // bubble.  PerVertexKHR locations route through S_F_LSET
                  // so they take the identical VW0 path as legacy.
                  t_fv0op0(nva_w[2:0]);
                  ik_q <= 5'd1;
                end
                st_q <= S_F_V0;
              end else if (pipe4_w && (nva_w == 4'd8)) begin
                // Wave-29 29C: last location written — run the
                // fragment-complete + quad advance inline and skip the
                // S_F_LSET dispatch cycle (lc_q already latched to 8).
                // vw1_pre_q picks the fold's S_F_LE0 entry ik via
                // t_resume_edges (2->ik3, 3->ik4, else->ik2).
                t_frag_done();
              end else
                st_q <= (nva_w == 4'd8) ? S_F_LSET : S_F_V0;
            end
          end
          // ---- 1 px line list / strip (Bresenham) ----------------------
          // lgpt: PointSize fetch returned — latch the f32 (low 32 of the
          // 8-byte read at record byte 144) then resume the normal
          // varying-fetch (loc0 @ +16) or straight to S_LN_INIT.  The
          // record index is f_pi(l0_w): 0 for POINT_LIST, le_q for
          // POLYGON_MODE_POINT so each polygon vertex gets its own size.
          S_PT_PSZ: begin
            psz_q <= mp_res_q[31:0];
            if (dr_q.fs_in_mask[0]) begin
              mp_we_q <= 1'b0;
              mp_addr_q <= vso_unsw_rec_q[l0_w] + 64'd16;
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_LN_VF2;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end else
              st_q <= S_LN_INIT;
          end
          // ---- lgpt PointCoord: {t,s} f32 -> FS-in record +168 ---------
          // Reached from S_LN_PIX for a point fragment when pc_en.  px_q/
          // py_q are settled (S_LN_PIX latched them), vxi_q[l0_w]/
          // vyi_q[l0_w] hold this point's window centre and pc_k_q its
          // 1/(256*size) scale.  coord = 0.5 + I2F(num)*K with
          // num = frag*256 + 128 - vtx (exact int, 1/256 px units).  All
          // fp jobs run the shared t_fpgo -> S_FPW -> fp_res_q path; the
          // result register is captured one state after each issue.
          S_PC_K: begin
            pc_k_q <= fp_res_q;
            st_q   <= S_LN_PIX0;
          end
          S_PC_X0: begin
            fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;  // I2F
            fp_a_q <= pc_nx_w;
            fp_ret_q <= S_PC_Y0;
            t_fpgo();
          end
          S_PC_Y0: begin
            pc_fx_q <= fp_res_q;                // num_x_f = I2F(num_x)
            fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= pc_ny_w;
            fp_ret_q <= S_PC_S0;
            t_fpgo();
          end
          S_PC_S0: begin
            pc_fy_q <= fp_res_q;                // num_y_f = I2F(num_y)
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;  // FMADD
            fp_a_q <= pc_fx_q; fp_b_q <= pc_k_q; fp_c_q <= 32'h3F00_0000;
            fp_ret_q <= S_PC_T0;
            t_fpgo();
          end
          S_PC_T0: begin
            pc_sq_q <= fp_res_q;                // s = num_x_f*K + 0.5
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= pc_fy_q; fp_b_q <= pc_k_q; fp_c_q <= 32'h3F00_0000;
            fp_ret_q <= S_PC_T1;
            t_fpgo();
          end
          S_PC_T1: begin
            // fp_res_q = t = num_y_f*K + 0.5 (stable: no new fp job is
            // issued while parked on wq_ok).  vec2 {s,t}: s -> +168 low,
            // t -> +172 high, matching the FragCoord {x,y} byte order.
            if (wq_ok) begin
              t_fsi_wq({32'h0, fsi_wr_w} + f_mulfsin({10'h0, f_q}) + 64'd168,
                   {fp_res_q, pc_sq_q}, 8'hFF);
              st_q <= S_F_LSET;
            end
          end
          S_LN_VF2: begin
            var_q[0][0][0] <= mp_res_q[31:0];
            var_q[0][0][1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_LN_VF3;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_LN_VF3: begin
            var_q[0][0][2] <= mp_res_q[31:0];
            var_q[0][0][3] <= mp_res_q[63:32];
            st_q <= S_LN_INIT;
          end
          S_LN_INIT: begin
            lx_q        <= 16'(ln_x0_w);
            ly_q        <= 16'(ln_y0_w);
            lxe_q       <= 16'(ln_x1_w);
            lye_q       <= 16'(ln_y1_w);
            ln_dx_abs_q <= (ln_x0_w >= ln_x1_w) ? 17'(ln_x0_w - ln_x1_w) : 17'(ln_x1_w - ln_x0_w);
            ln_dy_abs_q <= (ln_y0_w >= ln_y1_w) ? 17'(ln_y0_w - ln_y1_w) : 17'(ln_y1_w - ln_y0_w);
            lxs_q       <= (ln_x0_w < ln_x1_w) ? 16'sd1 : -16'sd1;
            lys_q       <= (ln_y0_w < ln_y1_w) ? 16'sd1 : -16'sd1;
            pv_q[0]     <= 32'h3F800000;
            pv_q[1]     <= '0;
            pv_q[2]     <= '0;
            rs_q        <= 32'h3F800000;
            frag_invw_q <= 32'h3F800000;
            fz_q        <= poly_pt_q ? vz_q[l0_w] : vz_q[0];
            help_q      <= 1'b0;
            lstip_q     <= 16'd0;
            lstip_sub_q <= 8'd0;
            lstip_bit_q <= 4'd0;
            lw_px_q     <= pt_sq_w ? pt_sz_w : ln_lw_w;
            lw_lo_q     <= pt_sq_w ? 8'sd0 : -signed'({1'b0, (ln_lw_w - 7'd1) >> 1});
            lw_hi_q     <= pt_sq_w ? 8'(pt_sz_w - 7'd1) : signed'({1'b0, ln_lw_w >> 1});
            lw_off_q    <= pt_sq_w ? 8'sd0 : -signed'({1'b0, (ln_lw_w - 7'd1) >> 1});
            lw_xmaj_q   <= pt_sq_w ? 1'b1 : (ln_adx_w >= ln_ady_w);
            st_q        <= S_LN_INIT2;
          end
          S_LN_INIT2: begin
            ldx_q  <= ln_dx_abs_q[15:0];
            ldy_q  <= ln_dy_abs_q[15:0];
            lerr_q <= ln_dx_abs_q - ln_dy_abs_q;
            if (pc_en) begin
              if (dr_q.vs_ptsz) begin
                fp_kind_q <= 2'd1; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
                fp_a_q <= 32'h3B80_0000; fp_b_q <= psz_q;
                fp_ret_q <= S_PC_K;
                t_fpgo();
              end else begin
                pc_k_q <= 32'h3B80_0000;
                st_q   <= S_LN_PIX0;
              end
            end else begin
              st_q <= S_LN_PIX0;
            end
          end
          S_LN_PIX0: begin
            ln_pix_drop_q <= (ln_lxe_w < 16'sd0) || (ln_lye_w < 16'sd0) ||
                             (ln_lxe_w < signed'(act_sc_x)) || (ln_lye_w < signed'(act_sc_y)) ||
                             (ln_lxe_w >= (signed'(act_sc_x) + signed'(act_sc_w))) ||
                             (ln_lye_w >= (signed'(act_sc_y) + signed'(act_sc_h))) ||
                             (!poly_pt_q && dr_q.stip_en && !dr_q.stip_pat[lstip_bit_q]) ||
                             (PipeCount > 1 && !f_pipe_owns_y(16'(ln_lye_w))) ||
                             (PipeCount > 2 && !f_pipe_owns_x(16'(ln_lxe_w)));
            st_q          <= S_LN_PIX;
          end
          S_LN_PIX: begin
            if (ln_pix_drop_q)
              st_q <= S_LN_STEP;
            else begin
              px_q <= 16'(ln_lxe_w);
              py_q <= 16'(ln_lye_w);
              lc_q <= '0;
              c_q  <= '0;
              st_q <= pc_en ? S_PC_X0 : S_F_LSET;
            end
          end
          S_LN_STEP: begin
            if ((!poly_pt_q || pt_sq_w) && lw_off_q < lw_hi_q) begin
              lw_off_q <= lw_off_q + 8'sd1;
              st_q     <= S_LN_PIX0;
            end else begin
              lw_off_q <= lw_lo_q;
              lstip_q  <= lstip_q + 16'd1;
              if (lstip_sub_q + 8'd1 >= stip_fac_eff_w) begin
                lstip_sub_q <= 8'd0;
                lstip_bit_q <= lstip_bit_q + 4'd1;
              end else begin
                lstip_sub_q <= lstip_sub_q + 8'd1;
              end
              if (lx_q == lxe_q && ly_q == lye_q) begin
                if ((poly_ln_q || poly_pt_q) && le_q != 2'd2) begin
                  if (poly_pt_q && dr_q.vs_ptsz) begin
                    mp_we_q    <= 1'b0;
                    mp_addr_q  <= vso_unsw_rec_q[le_q + 2'd1] + 64'd144;
                    mp_data_q  <= '0; mp_strb_q <= '0;
                    mp_ret_q   <= S_PT_PSZ;
                    mp_acked_q <= 1'b0;
                    le_q       <= le_q + 2'd1;
                    st_q       <= S_MPW;
                  end else if (poly_pt_q && dr_q.fs_in_mask[0]) begin
                    mp_we_q    <= 1'b0;
                    mp_addr_q  <= vso_unsw_rec_q[le_q + 2'd1] + 64'd16;
                    mp_data_q  <= '0; mp_strb_q <= '0;
                    mp_ret_q   <= S_LN_VF2;
                    mp_acked_q <= 1'b0;
                    le_q       <= le_q + 2'd1;
                    st_q       <= S_MPW;
                  end else begin
                    le_q <= le_q + 2'd1;
                    st_q <= S_LN_INIT;
                  end
                end else begin
                  poly_ln_q <= 1'b0;
                  poly_pt_q <= 1'b0;
                  ln_q      <= 1'b0;
                  t_pd();
                  flr_q     <= S_PR_I0;
                  st_q      <= S_FLUSH_FQ;
                end
              end else begin
                st_q <= S_LN_BSTEP;
              end
            end
          end
          S_LN_BSTEP: begin
            unique case ({bstep_gt_ndy_w, bstep_lt_dx_w})
              2'b11: begin
                lerr_q <= (lerr_q - 17'(ldy_q)) + 17'(ldx_q);
                lx_q   <= lx_q + lxs_q;
                ly_q   <= ly_q + lys_q;
              end
              2'b10: begin
                lerr_q <= lerr_q - 17'(ldy_q);
                lx_q   <= lx_q + lxs_q;
              end
              default: begin
                lerr_q <= lerr_q + 17'(ldx_q);
                ly_q   <= ly_q + lys_q;
              end
            endcase
            st_q <= S_LN_PIX0;
          end
          S_FLUSH_FQ: begin
            if (f_q != 6'd0) begin
              nf_q   <= {1'b0, f_q};
              f_q    <= '0;
              dret_q <= S_FLUSH;
              st_q   <= S_DGATE;
            end else begin
              st_q <= flr_q;
            end
          end
          // constantFactor * r, plus slopeFactor * max|dz|/span,
          // then depthBiasClamp, then add to z.
          S_DB0: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= dr_q.depth_bias_const;
            fp_b_q <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM))
                      ? 32'h37800000 : 32'h3F800000;
            fp_ret_q <= S_DBCR;
            t_fpgo();
          end
          S_DBCR: begin
            db_cr_q <= fp_res_q;
            if (point_w || line_w || poly_ln_q || poly_pt_q ||
                dr_q.depth_bias_slope[30:0] == 31'h0)
              st_q <= S_DB1;
            else begin
              fp_b_q <= svz1_w; fp_c_q <= svz0_w;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_ret_q <= S_DS0;
              t_fpgo();
            end
          end
          S_DS0: begin
            db_dz_q <= {1'b0, fp_res_q[30:0]};
            fp_b_q <= svz2_w; fp_c_q <= svz0_w;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_ret_q <= S_DS1;
            t_fpgo();
          end
          S_DS1: begin
            ds_lt_q <= f_f32_lt(db_dz_q, {1'b0, fp_res_q[30:0]});
            st_q    <= S_DS1B;
          end
          S_DS1B: begin
            if (ds_lt_q) db_dz_q <= {1'b0, fp_res_q[30:0]};
            fp_b_q <= svz2_w; fp_c_q <= svz1_w;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_ret_q <= S_DS2;
            t_fpgo();
          end
          S_DS2: begin
            ds_lt_q <= f_f32_lt(db_dz_q, {1'b0, fp_res_q[30:0]});
            st_q    <= S_DS2B;
          end
          S_DS2B: begin
            if (ds_lt_q) db_dz_q <= {1'b0, fp_res_q[30:0]};
            fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= {16'h0, sspan_w};
            fp_ret_q <= S_DS3;
            t_fpgo();
          end
          S_DS3: begin
            fp_kind_q <= 2'd1; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= db_dz_q; fp_b_q <= fp_res_q;
            fp_ret_q <= S_DS4;
            t_fpgo();
          end
          S_DS4: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= dr_q.depth_bias_slope; fp_b_q <= fp_res_q;
            fp_ret_q <= S_DS5;
            t_fpgo();
          end
          S_DS5: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= 32'h3F800000; fp_b_q <= fp_res_q; fp_c_q <= db_cr_q;
            fp_ret_q <= S_DB1;
            t_fpgo();
          end
          S_DB1: begin
            db_lt_hi_q <= f_f32_lt(dr_q.depth_bias_clamp, fp_res_q);
            db_lt_lo_q <= f_f32_lt(fp_res_q, dr_q.depth_bias_clamp);
            st_q       <= S_DB1B;
          end
          S_DB1B: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q    <= 32'h3F800000;
            fp_b_q    <= db_late_q ? lz_q : fz_q;
            fp_c_q    <= (dr_q.depth_bias_clamp[30:0] != 31'h0 &&
                          ((!dr_q.depth_bias_clamp[31] && db_lt_hi_q) ||
                           ( dr_q.depth_bias_clamp[31] && db_lt_lo_q)))
                         ? dr_q.depth_bias_clamp : fp_res_q;
            fp_ret_q  <= S_DB2;
            t_fpgo();
          end
          S_DB2: begin
            if (db_late_q) lz_q <= fp_res_q;
            else           fz_q <= fp_res_q;
            db_done_q <= 1'b1;
            st_q <= db_ret_q;
          end
          // ---- FS batch flush ----------------------------------------------
          S_FLUSH: begin
            // RP4: hold the FS wave launch while record writes are
            // still queued — same drain rule as S_VS_ISS.
            if (dr_q.no_fs) begin
              // VS-only pipeline: no fragment stage — early-Z already
              // committed depth; skip the FS wave launch and frag drain
              st_q <= flr_q;
            end else begin
            // Present the wave only while the launch gate is open and no
            // handshake is already in flight.  The commit below is kept
            // OUTSIDE that gate on purpose: once shv_q is high the wave is
            // already presented to the shader arbiter, so the ready/commit
            // must complete every cycle — otherwise the arbiter accepts the
            // wave while the pipe never retires it and re-dispatches the
            // same batch (observed as duplicate FS waves / inflated
            // fs_batches under TileFineEn).
            if (!shv_q && wq_empty_w && !(drain_v_q && drain_bank_q == wr_bank_q)) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              if (!shv_q)
                $display("[DBG] rast flush: nf=%0d ret=%0d t=%0t",
                         nf_q, flr_q, $time);
`endif
// pragma translate_on
              sh_ctype_o <= APU_SH_WORK_FS;
              sh_slot_o <= dr_q.fs_slot;
              sh_imm_o[0] <= {25'h0, nf_q};
              sh_imm_o[1] <= fsi_wr_w;
              sh_imm_o[2] <= fso_wr_w;
              // imm[3].0 = the batch's front-facing bit for the
              // FrontFacing builtin; uniform because a facing change
              // flushes the open batch before the new primitive scans
              sh_imm_o[3] <= {31'h0, bat_front_q};
              sh_imm_o[4] <= {dr_q.draw_idx, dr_q.view_idx};
              // imm[5]/imm[6] = per-record helper-lane mask (bits
              // [223:160] of the dispatch payload — the wave engine
              // suppresses helper side effects: atomics, image writes,
              // device-memory stores)
              for (int i = 0; i < 32; i++) begin
                sh_imm_o[5][i] <= fs_help_q[wr_bank_q][i];
                sh_imm_o[6][i] <= fs_help_q[wr_bank_q][i + 32];
              end
              sh_imm_o[7] <= {31'h0, dr_q.fs_ordered};
              shv_q <= 1'b1;
            end
            if (shv_q && sh_work_ready_i) begin
              shv_q <= 1'b0;
              shd_q <= 1'b0; fshd_q <= 1'b0;
              // FP6 overlap: the just-launched wave becomes the
              // pending drain (pend_bank_q/dnf_q/pend_layer_q) the
              // NEXT flush's S_DGATE->S_FS_WAIT consumes; frag
              // production resumes immediately into the other bank
              // (wr_bank_q toggles) so interp hides the shader+ROP
              // drain.  Task-2 MRT: at_q is decoupled from the drain —
              // i_drain walks attachments via att_o/pack_at instead.
              pend_v_q     <= 1'b1;
              pend_bank_q  <= wr_bank_q;
              dnf_q        <= nf_q;
              pend_layer_q <= prim_layer_q[7:0];
              wr_bank_q    <= ~wr_bank_q;
              st_q <= flr_q;
            end
            end
          end
          // FP6: frag-batch flush gate — drain the previously launched
          // wave (its FS/ROP work ran under the batch just produced)
          // before launching this batch's wave, unless this is the
          // first batch (no pend).  dret_q is where control goes once
          // the drain finishes (S_FLUSH to launch, S_FIN_OK at draw end)
          // or immediately when there is nothing to drain.
          S_DGATE: begin
            if (pend_v_q) st_q <= S_FS_WAIT;
            else          st_q <= dret_q;
          end
          S_FS_WAIT: begin
            if (drain_mode) begin
              // Decoupled drain: the pre-case handoff block already
              // consumed pend_v_q/fshd_q and accumulated robust_q when
              // it fired, so here the FSM only gates its return — exit
              // as soon as the pending slot is released (handoff done)
              // or fires this same cycle.  An FS fault abandons both
              // the pending drain and any in-flight i_drain.
              if (fshd_q && fsdp_q.code != APU_SH_DONE_OK) begin
                fshd_q   <= 1'b0;
                pend_v_q <= 1'b0;
                code_q   <= fsdp_q.code;
                done_pl_o.pc   <= fsdp_q.pc;
                done_pl_o.wave <= fsdp_q.wave;
                st_q <= S_FIN_BAD;
              end else if (!pend_v_q || drain_handoff)
                st_q <= dret_q;
              // else: pend_v_q && !fshd_q -> FS wave still running
            end else if (fshd_q) begin
              fshd_q <= 1'b0;
              if (fsdp_q.code != APU_SH_DONE_OK) begin
                code_q         <= fsdp_q.code;
                done_pl_o.pc   <= fsdp_q.pc;
                done_pl_o.wave <= fsdp_q.wave;
                st_q           <= S_FIN_BAD;
              end else begin
                st_q <= S_FS_OK;
              end
            end
          end
          S_FS_OK: begin
            robust_q       <= robust_q + fsdp_q.robust;
            r_q            <= '0;
            fso_r_addr_q   <= fso_q;
            fso_rp1_addr_q <= fso_q + 32'd144;
            at_q           <= ca_fst_w[2:0];
            lzdone_q       <= 1'b0;
            st_q           <= S_ROP_R0;
          end
          // ---- ROP: per fragment × per valid attachment ---------------
          // FS-out location l -> ca[l]; dst read-back + f32 blend when
          // enabled, per-format encode, colorWriteMask strobes
          S_ROP_R0: begin
            db_done_q <= 1'b0;
            if (fs_help_q[pend_bank_q][r_q]) begin
              at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
              if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
              else if (RopFastEn && ({1'b0, r_q} + 7'd2 < dnf_q) &&
                       fs_help_q[pend_bank_q][r_p1_w]) begin
                r_q            <= r_q + 6'd2;
                fso_r_addr_q   <= fso_rp1_addr_q + 32'd144;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd288;
                st_q           <= S_ROP_R0;
              end else begin
                r_q            <= r_q + 6'd1;
                fso_r_addr_q   <= fso_rp1_addr_q;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                if (hp1_can_rb_w) begin
                  mp_we_q          <= 1'b0;
                  mp_addr_q[63:32] <= 32'h0;
                  mp_addr_q[31:0]  <= fso_rp1_addr_q + {25'h0, ca_fst_w[2:0], 4'h0};
                  mp_data_q <= '0; mp_strb_q <= '0;
                  mp_ret_q <= S_ROP_RB;
                  mp_acked_q <= 1'b0;
                  st_q <= S_MPW;
                end else
                  st_q <= S_ROP_R0;
              end
            end else if (dr_q.fs_late && !lzdone_q) begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= fso_r_addr_q + 32'(APU_SH_FSOUT_BI * 16);
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= S_ROP_F8;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end else if (dr_q.ca_valid == 8'h0) begin
              at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
              if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
              else begin
                r_q            <= r_q + 6'd1;
                fso_r_addr_q   <= fso_rp1_addr_q;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                st_q           <= S_ROP_R0;
              end
            end else if (!dr_q.ca_valid[at_q]) begin
              if (ca_done_w) begin
                at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
                if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
                else begin
                  r_q            <= r_q + 6'd1;
                  fso_r_addr_q   <= fso_rp1_addr_q;
                  fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                  st_q           <= S_ROP_R0;
                end
              end else
                at_q <= ca_step_w;
            end else begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= fso_r_addr_q + {25'h0, at_q, 4'h0};
              mp_data_q <= '0; mp_strb_q <= '0;
              mp_ret_q <= RopFastEn ? S_ROP_RB : S_ROP_R1;
              mp_acked_q <= 1'b0;
              st_q <= S_MPW;
            end
          end
          S_ROP_R1: begin
            src_q[0] <= mp_res_q[31:0];
            src_q[1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_ROP_R2;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_ROP_R2: begin
            src_q[2] <= mp_res_q[31:0];
            src_q[3] <= mp_res_q[63:32];
            // alphaToCoverage: latch this attachment's src-alpha sample
            // mask now — mp_res_q[63:32] is the frag alpha (src_q[3]) for
            // every colour path that reaches R2 (lop/no-blend/blend; the
            // dual-src path leaves R2 for S_ROP_D1 and stays single-
            // sample).  4'hF when a2c is off or ns is not 2/4.
            ms_a2c_q <= dr_q.alpha_to_cov ?
                        f_a2c(mp_res_q[63:32], dr_q.msaa_samples) : 4'hF;
            if (lop_on_w) begin
              res_q <= {mp_res_q[63:32], mp_res_q[31:0],
                        src_q[1], src_q[0]};
              if (dr_q.msaa_samples > 3'd1) begin
                // MSAA logic-op: per-sample dst read + f_lop + write via
                // the shared S_ROP_BN loop (ms_lop_q selects S_ROP_LOP as
                // the read return).  res_q (the src operand) is latched
                // above and stays stable across the whole sample loop.
                if (ms_cfirst_w == 3'd4)
                  st_q <= S_ROP_NX;
                else begin
                  ms_lop_q  <= 1'b1;
                  ms_c_s_q  <= ms_cfirst_w[1:0];
                  st_q       <= S_ROP_BN;
                end
              end else begin
                ms_lop_q <= 1'b0;
                mp_we_q <= 1'b0;
                mp_addr_q <= rop_ca_addr_w;
                mp_data_q <= '0; mp_strb_q <= '0;
                mp_ret_q <= S_ROP_LOP;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end
            end else if (!dr_q.blend[at_q].en || dr_q.logic_op_en) begin
              res_q <= {mp_res_q[63:32], mp_res_q[31:0],
                        src_q[1], src_q[0]};
              if (r2_wr_fold_w) begin
                // Wave-33 33A: single-sample no-blend/no-logic-op write —
                // run the S_ROP_WR write + RopFastEn advance inline and skip
                // the S_ROP_WR visit.  rop_src_w already carries this
                // fragment's colour so rop_data/rop_strb are the identical
                // packed beat; a2c_r2_w is ms_a2c_q's value one cycle early
                // (== 4'hF for msaa<=1, so the gate is open as in WR).
                if (a2c_r2_w[ms_c_s_q])
                  t_wq(rop_ca_addr_w, rop_data, rop_strb);
                ms_blend_q <= 1'b0; ms_lop_q <= 1'b0;
                if (ca_done_w) begin
                  at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
                  if ({1'b0, r_q} + 7'd1 >= dnf_q) begin
                    pend_v_q <= 1'b0; st_q <= dret_q;
                  end else begin
                    r_q            <= r_q + 6'd1;
                    fso_r_addr_q   <= fso_rp1_addr_q;
                    fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                    if (nxt_can_rb_w) begin
                      db_done_q        <= 1'b0;
                      mp_we_q          <= 1'b0;
                      mp_addr_q[63:32] <= 32'h0;
                      mp_addr_q[31:0]  <= fso_rp1_addr_q + {25'h0, nxt_at_w, 4'h0};
                      mp_data_q <= '0; mp_strb_q <= '0;
                      mp_ret_q <= S_ROP_RB;
                      mp_acked_q <= 1'b0;
                      st_q <= S_MPW;
                    end else
                      st_q <= S_ROP_R0;
                  end
                end else begin
                  at_q <= ca_step_w;
                  if (nxt_can_rb_w) begin
                    db_done_q        <= 1'b0;
                    mp_we_q          <= 1'b0;
                    mp_addr_q[63:32] <= 32'h0;
                    mp_addr_q[31:0]  <= fso_r_addr_q + {25'h0, nxt_at_w, 4'h0};
                    mp_data_q <= '0; mp_strb_q <= '0;
                    mp_ret_q <= S_ROP_RB;
                    mp_acked_q <= 1'b0;
                    st_q <= S_MPW;
                  end else
                    st_q <= S_ROP_R0;
                end
              end else begin
                st_q <= (dr_q.msaa_samples > 3'd1) ? S_ROP_WI : S_ROP_WR;
              end
            end else if ((at_q == 3'd0) &&
                         ((dr_q.blend[0].src_c >= 5'd15) || (dr_q.blend[0].dst_c >= 5'd15) ||
                          (dr_q.blend[0].src_a >= 5'd15) || (dr_q.blend[0].dst_a >= 5'd15))) begin
              mp_we_q          <= 1'b0;
              mp_addr_q[63:32] <= 32'h0;
              mp_addr_q[31:0]  <= fso_r_addr_q + 32'd16;
              mp_data_q  <= '0; mp_strb_q <= '0;
              mp_ret_q   <= S_ROP_D1;
              mp_acked_q <= 1'b0;
              st_q       <= S_MPW;
            end else begin
              // blend needs the dst texel decoded to f32
              c_q <= '0; dd_q <= '0;
              if (dr_q.msaa_samples > 3'd1) begin
                // MSAA Stage D remainder: per-sample blend loop.  Each
                // covered sample reads its OWN dst texel (samples
                // diverge once earlier fragments wrote them), so the
                // whole read->decode->blend->write re-runs per sample.
                // ms_blend_q marks S_ROP_WR to loop; S_ROP_BN picks the
                // first covered sample and issues its dst read.  A
                // fragment with no covered sample writes nothing.
                if (ms_cfirst_w == 3'd4)
                  st_q <= S_ROP_NX;
                else begin
                  ms_blend_q <= 1'b1;
                  ms_c_s_q    <= ms_cfirst_w[1:0];
                  st_q         <= S_ROP_BN;
                end
              end else begin
                ms_blend_q <= 1'b0;
                mp_we_q <= 1'b0;
                mp_addr_q <= rop_ca_addr_w;
                mp_data_q <= '0; mp_strb_q <= '0;
                mp_ret_q <= S_ROP_DI;
                mp_acked_q <= 1'b0;
                st_q <= S_MPW;
              end
            end
          end
          S_ROP_D1: begin
            src1_q[0] <= mp_res_q[31:0];
            src1_q[1] <= mp_res_q[63:32];
            mp_we_q <= 1'b0;
            mp_addr_q <= mp_addr_q + 64'd8;
            mp_ret_q <= S_ROP_D2;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_ROP_D2: begin
            src1_q[2] <= mp_res_q[31:0];
            src1_q[3] <= mp_res_q[63:32];
            c_q <= '0; dd_q <= '0;
            mp_we_q <= 1'b0;
            mp_addr_q <= rop_ca_addr_w;
            mp_data_q <= '0; mp_strb_q <= '0;
            mp_ret_q <= S_ROP_DI;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          // ---- G3a-i late-Z: slot-8 flags/FragDepth, then the ----
          // depth test+write that fs_late deferred from early-Z ----
          S_ROP_F8: begin
            if (mp_res_q[32]) begin
              at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
              if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
              else begin
                r_q            <= r_q + 6'd1;
                fso_r_addr_q   <= fso_rp1_addr_q;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                st_q           <= S_ROP_R0;
              end
            end else begin
              lz_q <= dr_q.fs_fdepth ? mp_res_q[31:0] : fsz_q[pend_bank_q][r_q];
              if (dr_q.da_valid &&
                  (dr_q.depth_test || dr_q.depth_write))
                st_q <= S_ROP_LRD;
              else begin
                lzdone_q <= 1'b1;
                st_q <= S_ROP_R0;
              end
            end
          end
          S_ROP_LRD: begin
            mp_we_q <= 1'b0;
            mp_addr_q <= rop_da_addr_w;
            mp_data_q <= '0; mp_strb_q <= '0;
            mp_ret_q <= S_ROP_LDI;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          S_ROP_LDI: begin
            if (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)) begin
              fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
              fp_a_q <= {16'h0, mp_res_q[16*fr_px[1:0] +: 16]};
              fp_ret_q <= S_ROP_LDM;
              t_fpgo();
            end else begin
              dz_q <= mp_res_q[32*fr_px[0] +: 32];
              st_q <= S_ROP_LC;
            end
          end
          S_ROP_LDM: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= fp_res_q;
            fp_b_q <= 32'h37800080;              // *1/65535
            fp_ret_q <= S_ROP_LC;
            t_fpgo();
          end
          S_ROP_LC: begin
            if (dr_q.depth_bias_en && !db_done_q) begin
              db_late_q <= 1'b1;
              db_ret_q  <= S_ROP_LC;
              st_q      <= S_DB0;
            end else begin
              db_done_q <= 1'b0;
              if (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM))
                dz_q <= fp_res_q;
              lzc_reg_q <= lzc_w;
              st_q      <= S_ROP_LC0;
            end
          end
          S_ROP_LC0: begin
            lzc_dcmp_q <= f_dcmp(dr_q.depth_op, lzc_reg_q, dz_q);
            lzc_p40_q  <= {1'b1, lzc_reg_q[22:0], 16'h0000} -
                          {16'h0000, 1'b1, lzc_reg_q[22:0]};
            st_q       <= S_ROP_LC1;
          end
          S_ROP_LC1: begin
            if (!lzc_dcmp_q) begin
              at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
              if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
              else begin
                r_q            <= r_q + 6'd1;
                fso_r_addr_q   <= fso_rp1_addr_q;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                st_q           <= S_ROP_R0;
              end
            end else if (dr_q.depth_write) begin
              lzdone_q  <= 1'b1;
              lzc_u16_q <= (lzc_reg_q[31] || lzc_reg_q[30:23] <= 8'd109) ? 16'h0000 :
                           (lzc_reg_q[30:23] >= 8'd127)                  ? 16'hFFFF :
                           16'(((lzc_p40_q[39:23] >> (5'(8'd126 - lzc_reg_q[30:23]))) + 17'd1) >> 1);
              st_q      <= S_ROP_LWR;
            end else begin
              lzdone_q <= 1'b1;
              st_q     <= S_ROP_R0;
            end
          end
          S_ROP_LWR: begin
            mp_we_q          <= 1'b1;
            mp_addr_q        <= rop_da_addr_w;
            mp_data_q[31:0]  <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)) ? {2{lzc_u16_q}} : lzc_reg_q;
            mp_data_q[63:32] <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM)) ? {2{lzc_u16_q}} : lzc_reg_q;
            mp_strb_q        <= (dr_q.da.fmt == 8'(APU_IMG_FMT_D16_UNORM))
                                ? (8'h03 << {fr_px[1:0], 1'b0})
                                : (8'h0F << {fr_px[0], 2'b00});
            mp_ret_q   <= S_ROP_R0;
            mp_acked_q <= 1'b0;
            st_q       <= S_MPW;
          end
          S_ROP_DI: begin
            if (di_is8_q) begin
              dst_q[0] <= f_f16_f32(mp_res_q[15:0]);
              dst_q[1] <= f_f16_f32(mp_res_q[31:16]);
              dst_q[2] <= f_f16_f32(mp_res_q[47:32]);
              dst_q[3] <= f_f16_f32(mp_res_q[63:48]);
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= 32'h3F800000;
              fp_c_q <= f_f16_f32(mp_res_q[63:48]);
              fp_ret_q <= S_BL_SAT;
              t_fpgo();
            end else if (dd_q == 4'd0) begin
              fp_iss_q <= 1'b0;
              for (int ch = 0; ch < 3; ch++)
                di_raw_b_q[ch] <= mp_res_q[{fr_px[0], di_cb_q[ch], 3'b0} +: 8];
              di_raw_b_q[3] <= (di_bpp_q <= 4'd2) ? mp_res_q[{di_lane_q, 3'b0} +: 8]
                                                  : mp_res_q[{fr_px[0], di_cb_q[3], 3'b0} +: 8];
              di_srgb_lin_q <= APU_SRGB_TO_LIN[mp_res_q[{fr_px[0], di_cb_q[0], 3'b0} +: 8]];
              di_i2f_q[0]   <= {24'h0, mp_res_q[{di_lane_q,    3'b0} +: 8]};
              di_i2f_q[1]   <= {24'h0, mp_res_q[{di_lane_p1_q, 3'b0} +: 8]};
              dd_q <= 4'd1;
              st_q <= S_ROP_DI;
            end else if (dd_q == 4'd1) begin
              fp_iss_q      <= 1'b0;
              di_srgb_lin_q <= APU_SRGB_TO_LIN[di_raw_b_q[1]];
              dd_q          <= 4'd2;
              st_q          <= S_ROP_DI;
            end else if (dd_q != 4'd10) begin
              fp_iss_q <= 1'b1;
              unique case (dd_q)
                4'd2: begin fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
                       di_srgb_lin_q <= APU_SRGB_TO_LIN[di_raw_b_q[2]];
                       fp_a_q <= di_fp_a_nxt_q; end
                4'd3: begin dcv_q[0] <= cv_res;
                       fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
                       fp_a_q <= di_fp_a_nxt_q; end
                4'd4: begin dcv_q[1] <= cv_res;
                       fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
                       fp_a_q <= di_fp_a_nxt_q; end
                4'd5: begin dcv_q[2] <= cv_res;
                       fp_kind_q <= 2'd2; fp_o_q <= 2'd0; fp_mod_q <= 1'b1;
                       fp_a_q <= di_fp_a_nxt_q; end
                4'd6: begin dcv_q[3] <= cv_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                       fp_a_q <= dcv_q[0]; fp_b_q <= f_dec_scale(2'd0); end
                4'd7: begin dst_q[0] <= fma_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                       fp_a_q <= dcv_q[1]; fp_b_q <= f_dec_scale(2'd1); end
                4'd8: begin dst_q[1] <= fma_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                       fp_a_q <= dcv_q[2]; fp_b_q <= f_dec_scale(2'd2); end
                4'd9: begin dst_q[2] <= fma_res;
                       fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                       fp_a_q <= dcv_q[3]; fp_b_q <= f_dec_scale(2'd3); end
                default: ;
              endcase
              dd_q <= dd_q + 4'd1;
              st_q <= S_ROP_DI;
            end else begin
              dst_q[3] <= fma_res;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= 32'h3F800000; fp_c_q <= fma_res;
              fp_ret_q <= S_BL_SAT;
              t_fpgo();
            end
          end
          S_BL_SAT: begin
            omd3_q   <= fp_res_q;
            sat_lt_q <= f_f32_lt(fp_res_q, src_q[3]);
            c_q      <= '0;
            st_q     <= (dr_q.blend[at_q].op_c >= 3'd3) ? S_BL_MM : S_BL_F1;
          end
          // MIN/MAX ignore the factors (fp f32 compare in int domain)
          S_BL_MM: begin
            bl_lt_sd_q <= f_f32_lt(src_q[c_q[1:0]], dst_q[c_q[1:0]]);
            bl_lt_ds_q <= f_f32_lt(dst_q[c_q[1:0]], src_q[c_q[1:0]]);
            st_q       <= S_BL_MMB;
          end
          S_BL_MMB: begin
            unique case (c_q[1:0])
              2'd0:    res_q[0] <= ((bop_w == APU_RAST_BO_MIN) ? bl_lt_sd_q : bl_lt_ds_q) ? src_q[0] : dst_q[0];
              2'd1:    res_q[1] <= ((bop_w == APU_RAST_BO_MIN) ? bl_lt_sd_q : bl_lt_ds_q) ? src_q[1] : dst_q[1];
              2'd2:    res_q[2] <= ((bop_w == APU_RAST_BO_MIN) ? bl_lt_sd_q : bl_lt_ds_q) ? src_q[2] : dst_q[2];
              default: res_q[3] <= ((bop_w == APU_RAST_BO_MIN) ? bl_lt_sd_q : bl_lt_ds_q) ? src_q[3] : dst_q[3];
            endcase
            if (c_q[1:0] == 2'd3) st_q <= S_ROP_WR;
            else begin
              c_q  <= c_q + 3'd1;
              st_q <= (c_q[1:0] == 2'd2 && dr_q.blend[at_q].op_a >= 3'd3) ? S_BL_MM
                    : (c_q[1:0] == 2'd2 || dr_q.blend[at_q].op_c < 3'd3)  ? S_BL_F1
                    : S_BL_MM;
            end
          end
          S_BL_F1: begin
            bsf_reg_q <= bsf_w;
            bdf_reg_q <= bdf_w;
            st_q      <= S_BL_F10;
          end
          S_BL_F10: begin
            bl_sf_m_q   <= f_fminus(bsf_reg_q);
            bl_df_m_q   <= f_fminus(bdf_reg_q);
            bl_sf_val_q <= f_fbase(bsf_reg_q, c_q[1:0]);
            bl_df_val_q <= f_fbase(bdf_reg_q, c_q[1:0]);
            st_q        <= S_BL_F1A;
          end
          S_BL_F1A: begin
            if (bl_sf_m_q) begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= 32'h3F800000;
              fp_c_q <= bl_sf_val_q;
              fp_ret_q <= S_BL_F1B;
              t_fpgo();
            end else begin
              sf_q <= bl_sf_val_q;
              if (bl_df_m_q) begin
                fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
                fp_a_q <= '0;
                fp_b_q <= 32'h3F800000;
                fp_c_q <= bl_df_val_q;
                fp_ret_q <= S_BL_F2B;
                t_fpgo();
              end else begin
                df_q <= bl_df_val_q;
                fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
                fp_a_q <= src_q[c_q[1:0]];
                fp_b_q <= bl_sf_val_q;
                fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
                fp2_a_q <= dst_q[c_q[1:0]];
                fp2_b_q <= bl_df_val_q;
                fp2_c_q <= '0; fp2_iss_q <= 1'b1;
                fp_ret_q <= S_BL_OP;
                t_fpgo();
              end
            end
          end
          S_BL_F1B: begin
            sf_q      <= fp_res_q;
            bdf_reg_q <= bdf_w;
            st_q      <= S_BL_F1B0;
          end
          S_BL_F1B0: begin
            bl_df_m_q   <= f_fminus(bdf_reg_q);
            bl_df_val_q <= f_fbase(bdf_reg_q, c_q[1:0]);
            st_q        <= S_BL_F1C;
          end
          S_BL_F1C: begin
            if (bl_df_m_q) begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= 32'h3F800000;
              fp_c_q <= bl_df_val_q;
              fp_ret_q <= S_BL_F2B;
              t_fpgo();
            end else begin
              df_q <= bl_df_val_q;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
              fp_a_q <= src_q[c_q[1:0]]; fp_b_q <= sf_q;
              fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
              fp2_a_q <= dst_q[c_q[1:0]];
              fp2_b_q <= bl_df_val_q;
              fp2_c_q <= '0; fp2_iss_q <= 1'b1;
              fp_ret_q <= S_BL_OP;
              t_fpgo();
            end
          end
          S_BL_F2B: begin
            // RP3: fuse the dst-factor capture with the src*sf FMA issue that
            // S_BL_M1 would otherwise spend a dedicated cycle on. df_q is not
            // an operand of this job (it feeds S_BL_M2 two jobs later), and
            // src_q/sf_q are already stable, so the merge is operand-safe.
            df_q <= fp_res_q;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= src_q[c_q[1:0]]; fp_b_q <= sf_q;
            // FP10-A: dual-issue dst*df = dst_q[c] * fp_res_q(=df) on i_fma2,
            // bypass S_BL_M2.  fp_res_q is the dst-factor SUB result sampled
            // at issue; i_fma2 latches it before FPW overwrites fp_res_q.
            fp2_o_q <= 2'd2; fp2_mod_q <= 1'b0;
            fp2_a_q <= dst_q[c_q[1:0]]; fp2_b_q <= fp_res_q;
            fp2_c_q <= '0; fp2_iss_q <= 1'b1;
            fp_ret_q <= S_BL_OP;
            t_fpgo();
          end
          S_BL_M2: begin
            bm1_q <= fp_res_q;
            fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
            fp_a_q <= dst_q[c_q[1:0]]; fp_b_q <= df_q;
            fp_ret_q <= S_BL_OP;
            t_fpgo();
          end
          S_BL_OP: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1;
            fp_a_q <= '0;
            // ADD: b+c; SUBTRACT: s-d; REVERSE_SUBTRACT: d-s
            // FP10-A: src*sf arrives as fp_res_q (i_fma via FPW), dst*df as
            // fma2_res (i_fma2 raw output, dual-issued at the src*sf site).
            // S_BL_M2 is bypassed so bm1_q/bm2_q are no longer produced.
            fp_b_q <= (bop_w == APU_RAST_BO_REVERSE_SUBTRACT)
                      ? fma2_res : fp_res_q;
            fp_c_q <= (bop_w == APU_RAST_BO_REVERSE_SUBTRACT)
                      ? fp_res_q : fma2_res;
            fp_mod_q <= (bop_w != APU_RAST_BO_ADD);
            fp_ret_q <= S_BL_ST;
            t_fpgo();
          end
          S_BL_ST: begin
            res_q[c_q[1:0]] <= fp_res_q;
            if (c_q[1:0] == 2'd3) st_q <= S_ROP_WR;
            else begin
              c_q <= c_q + 3'd1;
              st_q <= (c_q[1:0] == 2'd2 &&
                       dr_q.blend[at_q].op_a >= 3'd3) ? S_BL_MM
                      : (c_q[1:0] == 2'd2 ||
                         dr_q.blend[at_q].op_c < 3'd3) ? S_BL_F1
                      : S_BL_MM;
            end
          end
          S_ROP_LOP: begin
            // rop_pix already encodes and replicates sub-word sources.
            // Select the matching destination half; rop_strb gates bytes.
            for (int b = 0; b < 4; b++)
              lop_pix_q[8*b +: 8] <= f_lop(dr_q.logic_op, rop_pix[8*b +: 8],
                                           mp_res_q[32*rop_lane[2] + 8*b +: 8]);
            st_q <= S_ROP_WR;
          end
          S_ROP_WR: begin
            if (wq_ok) begin
              // MSAA Stage D remainder: inside a per-sample loop
              // (ms_blend_q blend / ms_lop_q logic-op) the write must
              // land on the CURRENT sample's plane (ms_ca_addr_w) and
              // then advance the coverage cursor for the next sample's
              // dst-read+op, rather than finishing the attachment after
              // a single plane-0 write.  alphaToCoverage gates each
              // sample's write: an a2c-excluded sample keeps its dst.
              if (ms_a2c_q[ms_c_s_q])
                t_wq((ms_blend_q || ms_lop_q) ? ms_ca_addr_w : rop_ca_addr_w,
                     rop_data,
                     rop_strb);
              if (ms_blend_q || ms_lop_q) begin
                if (ms_cnxt_w == 3'd4)
                  st_q <= S_ROP_NX;
                else begin
                  ms_c_s_q <= ms_cnxt_w[1:0];
                  st_q      <= S_ROP_BN;
                end
              end else if (RopFastEn) begin
                // Wave3: fuse S_ROP_NX into the write beat — the
                // single-sample (no ms_blend/ms_lop) advance is
                // identical, saving one full cycle per attachment.
                ms_blend_q <= 1'b0; ms_lop_q <= 1'b0;
                if (ca_done_w) begin
                  at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
                  if ({1'b0, r_q} + 7'd1 >= dnf_q) begin
                    pend_v_q <= 1'b0; st_q <= dret_q;
                  end else begin
                    r_q            <= r_q + 6'd1;
                    fso_r_addr_q   <= fso_rp1_addr_q;
                    fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                    if (nxt_can_rb_w) begin
                      db_done_q        <= 1'b0;
                      mp_we_q          <= 1'b0;
                      mp_addr_q[63:32] <= 32'h0;
                      mp_addr_q[31:0]  <= fso_rp1_addr_q + {25'h0, nxt_at_w, 4'h0};
                      mp_data_q <= '0; mp_strb_q <= '0;
                      mp_ret_q <= S_ROP_RB;
                      mp_acked_q <= 1'b0;
                      st_q <= S_MPW;
                    end else
                      st_q <= S_ROP_R0;
                  end
                end else begin
                  at_q <= ca_step_w;
                  if (nxt_can_rb_w) begin
                    db_done_q        <= 1'b0;
                    mp_we_q          <= 1'b0;
                    mp_addr_q[63:32] <= 32'h0;
                    mp_addr_q[31:0]  <= fso_r_addr_q + {25'h0, nxt_at_w, 4'h0};
                    mp_data_q <= '0; mp_strb_q <= '0;
                    mp_ret_q <= S_ROP_RB;
                    mp_acked_q <= 1'b0;
                    st_q <= S_MPW;
                  end else
                    st_q <= S_ROP_R0;
                end
              end else
                st_q <= S_ROP_NX;
            end
          end
          S_ROP_NX: begin
            ms_blend_q <= 1'b0; ms_lop_q <= 1'b0;
            if (ca_done_w) begin
              at_q <= ca_fst_w[2:0]; lzdone_q <= 1'b0;
              if ({1'b0, r_q} + 7'd1 >= dnf_q) begin pend_v_q <= 1'b0; st_q <= dret_q; end
              else begin
                r_q            <= r_q + 6'd1;
                fso_r_addr_q   <= fso_rp1_addr_q;
                fso_rp1_addr_q <= fso_rp1_addr_q + 32'd144;
                st_q           <= S_ROP_R0;
              end
            end else begin
              at_q <= ca_step_w;
              st_q <= S_ROP_R0;
            end
          end
          // ---- MSAA Stage D: per-sample shareable colour write ---------
          // Entered from S_ROP_R2's no-blend/no-logic-op passthrough when
          // dr_q.msaa_samples!=1.  rop_data/rop_strb are sample-invariant
          // (res_q is the shared FS colour); only the destination address
          // differs per covered+passing+sample_mask'd sample.  The mask
          // fs_msaa_q[pend_bank_q][r_q] is stable for the whole attachment
          // loop of this fragment.
          S_ROP_WI: begin
            if (ms_cfirst_w == 3'd4) begin
              // no covered sample survived (defensive — a live fragment
              // normally has >=1) -> nothing to write this attachment
              st_q <= S_ROP_NX;
            end else begin
              ms_c_s_q <= ms_cfirst_w[1:0];
              st_q    <= S_ROP_WS;
            end
          end
          S_ROP_WS: begin
            if (wq_ok) begin
              // alphaToCoverage: skip the write for a2c-excluded samples
              // (dst keeps the clear/previous value); iteration still
              // advances over the full geometric coverage.
              if (ms_a2c_q[ms_c_s_q])
                t_wq(ms_ca_addr_w, rop_data, rop_strb);
              if (ms_cnxt_w == 3'd4)
                st_q <= S_ROP_NX;
              else begin
                ms_c_s_q <= ms_cnxt_w[1:0];
                st_q    <= S_ROP_WS;
              end
            end
          end
          // ---- MSAA Stage D remainder: per-sample blend dst fetch ------
          // Entered from S_ROP_R2 (first covered sample) and S_ROP_WR
          // (each subsequent covered sample).  ms_c_s_q already holds the
          // sample to process, so ms_ca_addr_w selects its dst plane.
          // The read returns through S_MPW into S_ROP_DI, which re-runs
          // the dst decode -> blend -> encode for THIS sample's dst
          // before S_ROP_WR stores it and loops back here.  c_q/dd_q are
          // re-zeroed so the decode/blend cursors restart per sample;
          // dst_q/dcv_q/res_q are fully rewritten by the chain.
          S_ROP_BN: begin
            c_q  <= '0; dd_q <= '0;
            mp_we_q    <= 1'b0;
            mp_addr_q  <= ms_ca_addr_w;
            mp_data_q  <= '0; mp_strb_q <= '0;
            // blend re-enters the dst decode chain; logic-op consumes the
            // raw dst bytes directly in S_ROP_LOP (no decode needed).
            mp_ret_q   <= ms_lop_q ? S_ROP_LOP : S_ROP_DI;
            mp_acked_q <= 1'b0;
            st_q <= S_MPW;
          end
          // ---- batch / instance advance ------------------------------------
          S_BATNEXT: begin
            if (fe_prod_w && tb_peer_q && !eob_sent_q) begin
              push_eob_q <= 1'b1;
              push_ret_q <= S_BATNEXT;
              st_q       <= S_PR_PUSH;
            end else begin
              bat_done_q  <= ((bat_q + {26'h0, nv_q}) >= dr_q.vertex_count);
              inst_done_q <= ((inst_q + 32'd1) >= (dr_q.first_instance + dr_q.instance_count));
              st_q        <= S_BATNEXT2;
            end
          end
          S_BATNEXT2: begin
            if (bat_done_q) begin
              bat_q <= '0;
              if (inst_done_q) begin
                dret_q <= S_FIN_OK;
                st_q   <= S_DGATE;
              end else begin
                inst_q <= inst_q + 32'd1;
                st_q   <= (PipeCount > 1) ? S_BATSYNC : S_DR_BATCH;
              end
            end else begin
              bat_q <= bat_q + {26'h0, nv_q};
              st_q  <= (PipeCount > 1) ? S_BATSYNC : S_DR_BATCH;
            end
          end
          // Wave-7 batch-end barrier: every pipe holds here (fe_bat_done_o
          // high) until all peers arrive (fe_all_bat_done_i = AND), then
          // all leave into S_DR_BATCH on the same cycle.  Reached only via
          // S_BATNEXT's next-batch/next-instance arms, never the draw-end
          // S_DGATE arm.  Dead when PipeCount<=1.
          S_BATSYNC: begin
            if (fe_all_bat_done_i) begin
              // Cut-3 BatPipeEn: on the standalone geometry front-end,
              // toggle vso_q between OFF_VSO (vso0_q) and the unused
              // OFF_FSI (fsi_q) carve window so batch k+1 transforms into
              // the alternate bank while pixel consumers still read batch k.
              if (BatPipeEn && GeomFeOnly)
                vso_q <= (vso_q == vso0_q) ? fsi_q : vso0_q;
              st_q <= S_DR_BATCH;
            end
          end
          // ---- shared sequencers ------------------------------------------
          S_MPW: begin
            // RP4/CS-2/CS-2c: while the write-behind queue still holds
            // writes, this read's request is neither accepted nor its
            // response consumed — no read can observe memory ahead of
            // an earlier write.  CS-2b: an FS-out (fso_q) read is
            // disjoint from every buffered framebuffer write, so it
            // proceeds once the raw wq is empty; the combiner keeps its
            // buffered beats and drains them on the dedicated rop_mp_*
            // port in parallel.  Aliasing traffic still waits on the
            // full wq_empty_w (combiner idle) drain.
            // Once accepted, both beats belong to this reader even if a
            // concurrent opaque write refills the combiner in the meantime.
            // Wave-N: also yield the aperture while a depth prefetch
            // holds a request or awaits its response — the shared mp
            // port is one-outstanding, so S_MPW can neither issue nor
            // consume until the prefetch retires.  dpipe_* tie to 0 when
            // HasDepthPipe==0, leaving the legacy gate bit-identical.
            if (!drain_req && !drain_read && !dpipe_req && !dpipe_read &&
                ((HasDrain && mp_acked_q) || wq_empty_w || wq_disjoint_ok_w)) begin
              if (!mp_acked_q && mp_req_ready_i) begin
                mp_acked_q <= 1'b1;
                // CS-6: snapshot whether this accept was a gather burst
                // (ga_burst_go_w is stable until the first response).
                ga_burst_q <= ga_burst_go_w;
              end
              if (mp_acked_q && mp_rsp_valid_i) begin
                mp_res_q <= mp_rsp_i.rdata;
                if (HasDepthPipe && mp_ret_q == S_DZ_DI) t_depth_beat(mp_rsp_i.rdata);
                else if (mp_ret_q == S_GA_RD) begin
                  // windowed gather: chain until the byte range is covered
                  win_q[64 * i_q +: 64] <= mp_rsp_i.rdata;
                  if (ga_burst_q) begin
                    // CS-6 burst read: one rsp per beat, `last` ends the
                    // window; mp_acked_q stays set so no re-issue occurs.
                    if (mp_rsp_i.last)
                      st_q <= gret_q;
                    else
                      i_q <= i_q + 2'd1;
                  end else if (wn_q != 2'd0) begin
                    wn_q <= wn_q - 2'd1;
                    i_q <= i_q + 2'd1;
                    mp_addr_q <= mp_addr_q + 64'd8;
                    mp_acked_q <= 1'b0;
                  end else
                    st_q <= gret_q;
                end else if (mp_ret_q == S_PR_VB) begin
                  // Wave3 2-beat varying prefetch: beat0 (!last) carries
                  // var_q comps 0..1, beat1 (last) comps 2..3 plus the
                  // t_q/lc_q advance — one mp round-trip per (vert,loc)
                  // instead of the legacy S_PR_VF/S_PR_VF2 pair.  One
                  // accepted request spans both beats, so mp_acked_q
                  // stays set and no re-issue occurs (S_ROP_RB model).
                  if (!mp_rsp_i.last) begin
                    var_q[t_q][lc_q[2:0]][0] <= mp_rsp_i.rdata[31:0];
                    var_q[t_q][lc_q[2:0]][1] <= mp_rsp_i.rdata[63:32];
                  end else begin
                    var_q[t_q][lc_q[2:0]][2] <= mp_rsp_i.rdata[31:0];
                    var_q[t_q][lc_q[2:0]][3] <= mp_rsp_i.rdata[63:32];
                    if (t_q == 2'd2) begin
                      t_q <= '0;
                      lc_q <= lc_q + 4'd1;
                    end else
                      t_q <= t_q + 2'd1;
                    st_q <= S_PR_VF;
                  end
                end else if (mp_ret_q == S_PR_VF) begin
                  var_q[t_q][lc_q[2:0]][0] <= mp_rsp_i.rdata[31:0];
                  var_q[t_q][lc_q[2:0]][1] <= mp_rsp_i.rdata[63:32];
                  mp_addr_q <= mp_addr_q + 64'd8;
                  mp_acked_q <= 1'b0;
                  mp_ret_q <= S_PR_VF2;
                end else if (mp_ret_q == S_PR_VF2) begin
                  var_q[t_q][lc_q[2:0]][2] <= mp_rsp_i.rdata[31:0];
                  var_q[t_q][lc_q[2:0]][3] <= mp_rsp_i.rdata[63:32];
                  if (t_q == 2'd2) begin
                    t_q <= '0;
                    lc_q <= lc_q + 4'd1;
                  end else
                    t_q <= t_q + 2'd1;
                  st_q <= S_PR_VF;
                end else if (mp_ret_q == S_ROP_RB) begin
                  // FP10-C 2-beat FS-out colour read: beat0 (!last)
                  // carries src_q[0..1] (low 8B), beat1 (last) carries
                  // src_q[2..3] via mp_res_q -> S_ROP_R2.  mp_acked_q
                  // stays set across both beats (one accepted request),
                  // so req_valid stays low and no re-issue occurs.
                  if (!mp_rsp_i.last) begin
                    src_q[0] <= mp_rsp_i.rdata[31:0];
                    src_q[1] <= mp_rsp_i.rdata[63:32];
                  end else
                    st_q <= S_ROP_R2;
                end else
                  st_q <= mp_ret_q;
              end
            end
          end
          S_FPS: begin
            fp_iss_q <= 1'b1;
            st_q <= S_FPW;
          end
          S_FPW: begin
            if ((fp_kind_q == 2'd0 && fma_ov) ||
                (fp_kind_q == 2'd1 && dq_ir) ||
                (fp_kind_q == 2'd2 && cv_ir)) fp_iss_q <= 1'b0;
            // FP10-A: release the merge-borrowed i_fma2 lane once it has
            // accepted dst*df.  fp2_iss_q is only raised by the S_BL_* dual
            // issue (S_F_V0 drives it outside FPW), so this is inert there.
            if (fma2_ov) fp2_iss_q <= 1'b0;
            if (fma_ov || dq_ov || cv_ov) begin
              fp_res_q <= fma_ov ? fma_res : dq_ov ? dq_res : cv_res;
              st_q <= fp_ret_q;
            end
          end
          // ---- completion --------------------------------------------------
          // ---- line segment against one frustum plane -----------------
          // Distances match the triangle clipper.  The outside
          // endpoint moves onto the plane.  Flat colour stays the
          // original vertex 0 record.
          S_LC_D0: begin
            if (cpl_q == 3'd0) begin
              if (dr_q.depth_clip_neg_one) begin
                fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b0;
                fp_a_q <= '0;
                fp_b_q <= pos_q[ce_q[0]][2];
                fp_c_q <= pos_q[ce_q[0]][3];
                fp_ret_q <= S_LC_DD;
                t_fpgo();
              end else begin
                cdis_q[ce_q] <= pos_q[ce_q[0]][2];
                if (ce_q == 4'd0) begin
                  ce_q <= 4'd1;
                  st_q <= S_LC_D0;
                end else
                  st_q <= S_LC_T0;
              end
            end else if (cpl_q == 3'd1) begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= pos_q[ce_q[0]][3];
              fp_c_q <= pos_q[ce_q[0]][2];
              fp_ret_q <= S_LC_DD;
              t_fpgo();
            end else if (cpl_q == 3'd2) begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q <= '0;
              fp_b_q <= pos_q[ce_q[0]][3];
              fp_c_q <= CLIP_EPS;
              fp_ret_q <= S_LC_DD;
              t_fpgo();
            end else begin
              fp_kind_q <= 2'd0; fp_o_q <= 2'd2; fp_mod_q <= 1'b0;
              fp_a_q <= CLIP_GB; fp_b_q <= pos_q[ce_q[0]][3];
              fp_ret_q <= S_LC_DG;
              t_fpgo();
            end
          end
          S_LC_DG: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_a_q <= '0;
            fp_b_q <= fp_res_q;
            fp_c_q <= {1'b0, pos_q[ce_q[0]][cpl_q == 3'd3 ? 0 : 1][30:0]};
            fp_ret_q <= S_LC_DD;
            t_fpgo();
          end
          S_LC_DD: begin
            cdis_q[ce_q] <= fp_res_q;
            if (ce_q == 4'd0) begin
              ce_q <= 4'd1;
              st_q <= S_LC_D0;
            end else
              st_q <= S_LC_T0;
          end
          S_LC_T0: begin
            lc_lt0_q <= f_f32_lt(cdis_q[0], 32'h0);
            lc_lt1_q <= f_f32_lt(cdis_q[1], 32'h0);
            st_q     <= S_LC_T0B;
          end
          S_LC_T0B: begin
            if (lc_lt0_q && lc_lt1_q) begin
              t_pd();
              st_q <= S_PR_I0;
            end else if (!lc_lt0_q && !lc_lt1_q) begin
              st_q <= S_LC_N;
            end else begin
              lc_out_q  <= !lc_lt0_q;
              fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
              fp_a_q    <= '0;
              fp_b_q    <= lc_lt0_q ? cdis_q[0] : cdis_q[1];
              fp_c_q    <= lc_lt0_q ? cdis_q[1] : cdis_q[0];
              fp_ret_q  <= S_LC_T1;
              t_fpgo();
            end
          end
          S_LC_T1: begin
            fp_kind_q <= 2'd1; fp_o_q <= '0;
            fp_a_q <= cdis_q[lc_out_q];
            fp_b_q <= fp_res_q;
            fp_ret_q <= S_LC_TL;
            t_fpgo();
          end
          S_LC_TL: begin
            ctt_q <= fp_res_q;
            c_q   <= '0;
            st_q  <= S_LC_C0;
          end
          S_LC_C0: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd1; fp_mod_q <= 1'b1;
            fp_a_q <= '0;
            fp_b_q <= pos_q[!lc_out_q][c_q[1:0]];
            fp_c_q <= pos_q[lc_out_q][c_q[1:0]];
            fp_ret_q <= S_LC_C1;
            t_fpgo();
          end
          S_LC_C1: begin
            fp_kind_q <= 2'd0; fp_o_q <= 2'd0; fp_mod_q <= 1'b0;
            fp_a_q <= ctt_q; fp_b_q <= fp_res_q;
            fp_c_q <= pos_q[lc_out_q][c_q[1:0]];
            fp_ret_q <= S_LC_C2;
            t_fpgo();
          end
          S_LC_C2: begin
            pos_q[lc_out_q][c_q[1:0]] <= fp_res_q;
            if (c_q[1:0] == 2'd3) st_q <= S_LC_N;
            else begin
              c_q  <= c_q + 3'd1;
              st_q <= S_LC_C0;
            end
          end
          S_LC_N: begin
            if (f_lpl(cpm_q & ~(5'b1 << cpl_q)) == 3'd7) begin
              fp_kind_q <= 2'd1; fp_o_q <= '0;
              fp_a_q <= 32'h3F800000; fp_b_q <= pos_q[0][3];
              fp_ret_q <= S_T0R;
              t_fpgo();
            end else begin
              cpm_q <= cpm_q & ~(5'b1 << cpl_q);
              cpl_q <= f_lpl(cpm_q & ~(5'b1 << cpl_q));
              ce_q  <= '0;
              st_q  <= S_LC_D0;
            end
          end
          S_FIN_OK: begin
            // RP4/CS-2: never report done while a queued or combiner-
            // buffered write is still awaiting its memory-port response,
            // while the shader wave still owns a post-fault drain, or
            // (FP6) while a handed-off frag batch still drains — both
            // the i_drain pipe (drain_busy) and the frag bank it owns
            // (drain_v_q) plus any not-yet-handed pending wave.
            if (wq_empty_w && !sh_drain_i && !drain_v_q && !drain_busy &&
                !dpipe_busy && !pend_v_q) begin
              pend_v_q <= 1'b0;             // FP6: last frag drain done
              done_o <= 1'b1;
              done_pl_o <= '{code: APU_SH_DONE_OK, wave: '0, pc: '0,
                             robust: robust_q, work_id: wid_q - 32'd1};
              st_q <= S_IDLE;
            end
          end
          S_FIN_BAD: begin
            // RP4/CS-2: same drain rule as S_FIN_OK — on a fault we do
            // not wait on drain_v_q/pend_v_q; g_drain releases the frag
            // bank once i_drain is no longer busy and pend_v_q clears
            // here, then S_IDLE forces i_drain to retire.
            if (wq_empty_w && !sh_drain_i && !drain_busy && !dpipe_busy) begin
              pend_v_q <= 1'b0;             // FP6
              done_o <= 1'b1;
              done_pl_o.code <= code_q;
              done_pl_o.robust <= robust_q;
              done_pl_o.work_id <= wid_q - 32'd1;
              st_q <= S_IDLE;
            end
          end
          S_FMA_HOLD: ;
          default: st_q <= S_IDLE;
        endcase
        // FP6 deferred divider capture: while rdiv_q is armed the FSM
        // is on the direct S_F_PY2->S_F_W0 frag path, where no other fp
        // job issues and no second divider can run — so a dq_ov here is
        // unambiguously this frag's 1/wsum result.  Grab it into rs_q;
        // S_F_W1 holds until rdiv_q clears before advancing.
        if (dq_ov && rdiv_q) begin
          rs_q   <= dq_res;
          rdiv_q <= 1'b0;
        end else if (fma_stall_w && dq_ov && st_q == S_F_LE0 && ik_q == 5'd15) begin
          rs_q  <= dq_res;
          rsd_q <= 1'b1;
        end
      end
    end

// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
    // debug probe: which state reaches S_FIN_BAD + the shader code
    // when a VS/FS wave fails (temporary G1c bring-up aid)
    logic [7:0] dbg_st_q;
    always_ff @(posedge clk_i) begin
      if (st_q == S_FIN_BAD && dbg_st_q != S_FIN_BAD)
        $display("[DBG] rast FIN_BAD: from=%0d code=%0d op=%0d topo=%0d ibt=%0d vc=%0d ic=%0d fmtok=%0d shcode=%0d t=%0t",
                 dbg_st_q, code_q, dr_q.op, dr_q.topology, dr_q.ib_type,
                 dr_q.vertex_count, dr_q.instance_count, fmt_ok,
                 shdp_q.code, $time);
      if (sh_done_i && sh_done_pl_i.code != APU_SH_DONE_OK)
        $display("[DBG] rast sh wave fault: st=%0d code=%0d wid=%08x t=%0t",
                 st_q, sh_done_pl_i.code, sh_done_pl_i.work_id, $time);
      // blend decode evidence: dump the draw record's attachment-0
      // blend state on work accept (guest blend_layers mismatch)
      if (st_q == S_IDLE && work_valid_i &&
          rd_i.op == APU_RAST_OP_DRAW)
        $display("[DBG] rast draw blend0={en=%0d sc=%0d dc=%0d oc=%0d sa=%0d da=%0d oa=%0d mask=%x} cav=%x t=%0t",
                 rd_i.blend[0].en, rd_i.blend[0].src_c,
                 rd_i.blend[0].dst_c, rd_i.blend[0].op_c,
                 rd_i.blend[0].src_a, rd_i.blend[0].dst_a,
                 rd_i.blend[0].op_a, rd_i.blend[0].mask,
                 rd_i.ca_valid, $time);
      dbg_st_q <= 8'(st_q);
    end
`endif
// pragma translate_on

    // pragma translate_off
    // F5 wedge hunt invariants:
    //  - S_MPW consumes a response only while mp_acked_q is set, so a
    //    response arriving the same cycle as (or before) request
    //    acceptance would be dropped and the FSM would wait forever
    // RP4/CS-2/CS-2c: a response is only legal for an accepted request —
    // the write-behind queue head when one is valid (legacy path only;
    // under RopWcEn the head feeds the combiner on the dedicated
    // rop_mp_* port instead), else the S_MPW read or the FP3
    // S_CLR_B/S_CLR_BW clear burst (clr_mp_out_q).  mp_rsp_valid_i can
    // no longer coincide with a combiner burst — those responses arrive
    // on rop_mp_rsp_valid_i, legal only while !wc_idle_raw.
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        // Wave-N: dpipe_read marks the depth prefetch's response window —
        // while it is set the outstanding mp read is the prefetch's own.
        mp_rsp_valid_i |-> (dpipe_read ||
            (RopWcEn
            ? (mp_acked_q || clr_mp_out_q || drain_read)
            : (wq_v_q[0] ? wq_acked_q : (mp_acked_q || clr_mp_out_q)))));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        rop_mp_rsp_valid_i |-> (RopWcEn && !wc_idle_raw));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == S_MPW && mp_acked_q |-> !drain_req && !drain_read &&
                          !dpipe_req && !dpipe_read);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        // FP6 decoupled drain: while i_drain is busy it owns drain_v_q's
        // frag bank; the pending wave (if any) must be on the OTHER bank
        // — pend_v_q may already be clear once the handoff fired, and
        // pack_at (not at_q) now selects the MRT attachment.
        drain_busy |-> drain_v_q && (!pend_v_q || drain_bank_q != pend_bank_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        slot_valid_q && !take_quad &&
        !(st_q inside {S_IDLE, S_FIN_BAD, S_PR_I0, S_PR_WAIT}) |=> $stable(slot_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        quad_mode && (st_q inside {S_PR_I0, S_PR_WAIT}) |-> !walk_q && !slot_valid_q);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        ahead_mode && st_q == S_F_LNEXT |-> ahead_valid_q);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (fma_valid_w & ~fma_sent_q) == '0);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (|fma_req_w) && !fma_out_ready_w |=> $stable(fma_req_w));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        fma_out_ready_w |-> fma_valid_w == fma_req_w);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        drain_done |-> xy_sb_empty_w);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (st_q == S_T2ZF && !area_busy_w) |-> (area_w === area_ref_w));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (HasPixBe && ((st_q == S_SCAN) || (quad_mode && walk_q) ||
                      (!quad_mode && st_q == S_F_LNEXT)))
        |-> (!ec_busy_w &&
             (ec[0] === ec_ref_w[0]) &&
             (ec[1] === ec_ref_w[1]) &&
             (ec[2] === ec_ref_w[2])));
    wire interp_window_hit = !fma_stall_w && pipe4_w && st_q == S_F_LE0 && ik_q == 5'd5 &&
                             need_rs_w && wsum_rcp_w[32] && fma2_res != 32'h3f800000;
    wire interp_div_wait = pipe4_w && st_q == S_F_V0 && ik_q == 5'd5 && rdiv_q;
    wire interp_vary = pipe4_w && st_q == S_F_V0;
    wire interp_edges = pipe4_w && st_q == S_F_LE0;
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        depth_inline_w |=> inline_z_q && st_q == S_DZ_C2 &&
          fz_q == $past(fma_res) &&
          dz_q == $past(rcache_a_data_w[32*px_q[0] +: 32]));
    wire interp_xy = pipe4_w && st_q == S_F_W0;
    wire interp_zw = pipe4_w && st_q == S_F_W1;
    wire interp_vwrite = pipe4_w && (st_q inside {S_F_VW0, S_F_VW1});
    wire interp_full = ((interp_xy || interp_zw) && !coord_ready_w) ||
                       (interp_vwrite && !wq_ok);
    wire interp_lost_grant = interp_full && drain_write && wc_pix_ready;
    wire interp_wc_wait = interp_full && RopWcEn && !wc_ready_raw;
    wire interp_zw_wait = interp_full && interp_zw;
    wire interp_vw_wait = interp_full && interp_vwrite;
    wire interp_pass = drain_write && wc_pop_w;
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        interp_pass |-> !drain_blend_en_w && wq_fsi_q[0] && !wc_pix_ready && !(&wc_defer_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (RopWcEn && interp_full) |-> (interp_lost_grant ^ interp_wc_wait));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (drain_write && (&wc_defer_q)) |-> wc_drain_sel && !wc_pop_w);
    wire interp_bank = interp_xy && coord_ready_w && frag_bank_hold_w;
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (interp_xy && frag_bank_hold_w) |=> st_q == S_F_W0);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (skip_coord_w && interp_zw) |-> !frag_bank_hold_w);
    wire interp_reuse = split_hold_q && interp_xy && coord_ready_w && !frag_bank_hold_w;
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        split_hold_q |-> (interp_xy && first_smooth_w && !fp3_iss_q && !fp4_iss_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (split_hold_q && !interp_reuse) |=> split_hold_q &&
          $stable({conv_q[3],conv_q[2],fp4_c_q,fp3_c_q}));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        interp_reuse |=> (st_q == S_F_W1 && ik_q == 5'd2 && !split_hold_q &&
          {fp4_c_q,fp3_c_q,fp2_c_q,fp_c_q} == $past({fp4_c_q,fp3_c_q,conv_q[3],conv_q[2]})));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_LE0 && split_first_w && (ik_q == 5'd4 || ik_q == 5'd5))
        |-> (fma3_ov && fma4_ov));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (split_take_w && wsum_rcp_w[32] && coord_ready_w && !frag_bank_hold_w)
        |=> (st_q == S_F_W1 && ik_q == 5'd2));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        interp_window_hit |=> !rdiv_q && rs_q == $past(wsum_rcp_w[31:0]) &&
                              frag_invw_q == $past(fma2_res));
    for (genvar j = 1; j < $bits(wq_v_q); j++) begin : g_wq_order
      wire [136:0] row = {wq_fsi_q[j], wq_addr_q[j], wq_data_q[j], wq_strb_q[j]};
      wire [136:0] prev_row = {wq_fsi_q[j-1], wq_addr_q[j-1], wq_data_q[j-1], wq_strb_q[j-1]};
      assert property (@(posedge clk_i) disable iff (!rst_ni)
          wq_v_q[j] |-> wq_v_q[j-1]);
      assert property (@(posedge clk_i) disable iff (!rst_ni)
          (wq_pop && wq_v_q[j]) |=> wq_v_q[j-1] && prev_row == $past(row));
      assert property (@(posedge clk_i) disable iff (!rst_ni)
          (!wq_pop && wq_v_q[j-1]) |=> wq_v_q[j-1] && $stable(prev_row));
    end
    // Non-owned clear strips may skip to completion with a busy queue.
    // Only an owned beat must hold. Check actual pushes inside t_wq.
    wire clr_owned = (PipeCount <= 1 || f_pipe_owns_y(cy_q)) &&
                     (PipeCount <= 2 || f_pipe_owns_x(16'(clr_cpx_w)));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (((st_q == S_CLR_X && clr_owned) ||
          ((st_q inside {S_F_W0,S_F_W1}) && !skip_coord_w) ||
          st_q inside {S_GA_W0, S_GA_W1, S_GA_S8A, S_GA_S8B,
                      S_DZ_WR, S_MSD_WR, S_F_VW0, S_F_VW1,
                      S_ROP_WR, S_ROP_WS, S_F_WB3, S_F_WB4, S_F_WB5, S_PC_T1}) && !wq_ok)
        |=> (st_q == $past(st_q))) else $fatal(1, "blocked write advanced to %s", st_q.name());
    //  - fpnew ops issue from S_FPW (the t_fpgo path) or from the
    //    merged interpolation chains S_F_LE0 / S_F_V0 (RP2); in_valid
    //    is only raised in those states.  CS-1: InterpPipeEn also
    //    pre-issues the next op0 from S_F_VW1/S_F_LSET (and the WB
    //    chain's lane-C pv2*rs from S_F_WB0).
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (fma_iv || fma2_iv || dq_iv || cv_iv) |->
        (st_q == S_FPW || st_q == S_F_LE0 || st_q == S_F_V0 ||
         (st_q == S_F_W1 && first_smooth_w && !dq_iv && !cv_iv) ||
         st_q == S_ROP_DI || st_q == S_F_VW1 || st_q == S_F_LSET ||
         (st_q == S_F_VW0 && vw1_pre_q == 2'd2 && !cv_iv && !dq_iv) ||
         st_q == S_TVP_A || st_q == S_TVP ||
         st_q inside {S_F_WB0, S_F_WB1, S_F_WB2}));
    //  - out_valid pulses are consumed in S_FPW, or land inside the
    //    merged chains whose steps read fma_res/cv_res directly and
    //    handshake dq_ov (divider result pending).  FP6: a deferred
    //    1/wsum capture (rdiv_q) legally observes dq_ov on the direct
    //    S_F_PY2->S_F_W0 frag path before S_F_W1 consumes rs_q.
    //    RP3: S_ROP_DI is the pipelined dst-decode chain (reads
    //    cv_res/fma_res one step after issue, S_F_LE0 discipline).
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (fma_ov || fma2_ov || cv_ov) |->
        (st_q == S_FPW || st_q == S_F_LE0 || st_q == S_F_V0 ||
         (st_q == S_F_W1 && first_smooth_w && !cv_ov) ||
         (st_q == S_F_VW1 && pipe4_w && vw1_pre_q != 0 && !cv_ov) ||
         (st_q == S_F_VW0 && vw1_pre_q == 2'd2 && !cv_iv && !dq_iv) ||
         st_q == S_ROP_DI || st_q == S_TVP_A || st_q == S_TVP ||
         st_q inside {S_F_WB0, S_F_WB1, S_F_WB2}));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_V0 && unit_norm_w) |=>
        (st_q == S_F_VW1 && {conv_q[3], conv_q[2]} == $past({fma4_res, fma3_res})));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_W1 && first_smooth_w) |-> (fma_ov && fma2_ov && fma3_ov && fma4_ov));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (st_q == S_DZ_RD && dpipe_busy) |=> st_q != S_MPW);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_VW1 && vw1_pre_q[1] && wq_ok) |-> (fold_lane_w || fold_quad_w));
    wire interp_look = !fma_stall_w && st_q == S_F_VW1 && vw1_pre_q == 2'd3 && wq_ok;
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && vw1_pre_q == 2'd3) |-> !dr_q.da_valid && st_q == S_F_VW1 &&
        fma_ov && fma2_ov && fma3_ov && fma4_ov);
    // Cut Q2: the z0/P lookahead now resolves on the low (S_F_VW0) write,
    // so a tag still parked at S_F_VW1 simply holds — assert only that the
    // fragment bookkeeping and the tag itself stay stable through the stall.
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (st_q == S_F_VW1 && vw1_pre_q[1] && (!wq_ok || fma_stall_w)) |=>
        $stable({px_q,py_q,lane_q,f_q,wr_bank_q,conv_q[3],conv_q[2],vw1_pre_q}));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        interp_look |=> st_q == S_F_LE0 && ik_q == 5'd4 && split_first_w == $past(split_first_w));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_VW0 && vw1_pre_q == 2'd2) |->
        fma2_ov && fma3_ov && fma4_ov && can_pre_edge_w);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (!fma_stall_w && st_q == S_F_V0 && early_unit_w) |=>
        st_q == S_F_VW0 && vw1_pre_q == 2'd2 &&
        {conv_q[3],conv_q[2],conv_q[1],conv_q[0]} ==
        $past({fma4_res,fma3_res,fma2_res,fma_res}));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        dq_ov |->
        (st_q == S_FPW || st_q == S_F_LE0 || st_q == S_F_V0 || rdiv_q ||
         vdiv_q || st_q == S_TVP_A || st_q == S_TVP));
    // wedge watchdog: non-idle states are all bounded waits — print
    // once when a state parks far past any legal latency so a guest
    // freeze names its FSM instead of hanging silently
    logic [23:0] dbg_wd_q;
    st_e         dbg_wd_st_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        dbg_wd_q    <= '0;
        dbg_wd_st_q <= S_IDLE;
      end else begin
        if (st_q != dbg_wd_st_q) begin
          dbg_wd_q    <= '0;
          dbg_wd_st_q <= st_q;
        end else if (st_q != S_IDLE && !(&dbg_wd_q)) begin
          dbg_wd_q <= dbg_wd_q + 24'd1;
        end
        if (dbg_wd_q == 24'h7ffffe && st_q != S_IDLE)
          $display("[DBG] rast WATCHDOG: st_q=%0d parked mp_acked=%0d fp_iss=%0d ret=%0d fret=%0d t=%0t",
                   st_q, mp_acked_q, fp_iss_q, mp_ret_q, fp_ret_q, $time);
      end
    end
    // pragma translate_on

    // ---- FP10-B: one-tile on-chip depth shadow + 4x4 HiZ --------------
    // Only the depth-write port and the HiZ query are live; the colour,
    // FSI and resolve ports are tied off.  TileBufEn=0 elaborates the
    // empty gen_off (hiz_reject_o=0, all inputs sunk).
    g6lc_apu_tile_buf #(.Enable(TileBufEn && HasPixBe), .TileMrts(8)) u_tile_buf (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .tile_clear_i(tb_clear_w),
      .clear_color_i(32'h0),
      .clear_depth_i(32'h7F80_0000),   // +Inf -> ordered_z 0, no false cull
      .dont_care_wr_i(1'b0),
      .px_valid_i(tb_commit_w),
      .px_we_i(tb_commit_w),
      .px_mrt_i(3'h0),
      .px_is_depth_i(1'b1),
      .px_x_i(tb_px_w),
      .px_y_i(tb_py_w),
      .vrs_rate_i(2'd0),
      .px_wdata_i(tb_pz_w),
      .px_rdata_o(),
      .px_rvalid_o(),
      .hiz_quad_i({py_q[3:2], px_q[3:2]}),
      .hiz_z_min_i(zc_w),
      .hiz_reject_o(tb_hiz_rej_w),
      .fsi_acq_i(1'b0), .fsi_rel_i(1'b0), .fsi_px_i(8'h0),
      .fsi_granted_o(),
      .res_en_i(1'b0), .res_mrt_i(3'h0),
      .res_qx_i(3'h0), .res_qy_i(3'h0),
      .res_valid_o(), .res_rgba_o(),
      .tile_dirty_o());

    // ---- RopBlendEn: dedicated UNORM8 blend/RMW write data -------------
    // When the drain writes a blend-enabled attachment the packed pixel
    // is not rop_data (the raw FS-out encode) but the result of
    // g6lc_apu_rop_blend over {drain_color src, drain_dst_data dst}.  The
    // ALU is purely combinational and separate from the interpolation
    // FMA array; RopBlendEn==0 removes it entirely and drain_blend_en_w
    // stays 0 so pix_wdata falls back to rop_data bit-identically.
    wire [31:0] blend_out_word;
    wire [31:0] blend_word_w = dr_q.alpha_to_one
                               ? {8'hFF, blend_out_word[23:0]}
                               : blend_out_word;
    wire [63:0] drain_wr_data_w = drain_blend_en_w ? {2{blend_word_w}} : rop_data;
    if (RopBlendEn) begin : g_rop_blend
      g6lc_apu_rop_blend u_rop_blend (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .s0_en_i(drain_blend_s0_w), .s1_en_i(drain_blend_s1_w),
        .src_rgba_i(drain_color),
        .dst_word_i(drain_dst_data[32*dpx_w[0] +: 32]),
        .is_bgra_i(f_is_bgr(dr_q.ca[drain_att].fmt)),
        .src_rgb_i(dr_q.blend[drain_att].src_c),
        .dst_rgb_i(dr_q.blend[drain_att].dst_c),
        .op_rgb_i (dr_q.blend[drain_att].op_c),
        .src_a_i  (dr_q.blend[drain_att].src_a),
        .dst_a_i  (dr_q.blend[drain_att].dst_a),
        .op_a_i   (dr_q.blend[drain_att].op_a),
        .wmask_i  (dr_q.blend[drain_att].mask),
        .bconst_i({dr_q.blend_const[3], dr_q.blend_const[2],
                   dr_q.blend_const[1], dr_q.blend_const[0]}),
        .out_word_o(blend_out_word));
    end else begin : g_rop_blend_off
      assign blend_out_word = 32'h0;
    end

    // ---- CS-2/CS-2c: NR1 write-combiner on the wq head ----------------
    // Accepts each wq head beat (8B-aligned pixel_store write), merges
    // same-beat lanes and appends consecutive beats into <=8-beat NR1
    // write bursts toward apmem.  RopWcEn=0 -> gen_off, zero cells, and
    // the legacy wq->mp single-beat path is untouched.  CS-2c: the
    // combiner's NR1 stream owns the dedicated rop_mp_* port outright —
    // no arbitration against S_MPW reads on mp_req_o; ordering vs
    // aliasing reads is still enforced by the wq_empty_w drain gate.
    g6lc_apu_rop_wc #(.Enable(RopWcEn && HasPixBe), .MaxBurst(8)) u_rop_wc (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .pix_valid_i(drain_write || wq_v_q[0]),
      .pix_ready_o(wc_ready_raw),
      .pix_addr_i(wc_drain_sel ? rop_ca_addr_w : wq_addr_q[0]),
      .pix_wdata_i(wc_drain_sel ? drain_wr_data_w : wq_data_q[0]),
      .pix_wstrb_i(wc_drain_sel ? rop_strb : wq_strb_q[0]),
      .pix_dom_i(1'b1),
      .flush_i(wc_flush_w),
      // Keep depth-cache traffic on response-edge handoff.
      .park_en_i(pipe4_w && !dr_q.da_valid),
      .idle_o(wc_idle_raw),
      .mp_busy_o(),
      .mp_req_valid_o(rop_mp_req_valid_o),
      .mp_req_ready_i(rop_mp_req_ready_i),
      .mp_req_o(rop_mp_req_o),
      .mp_rsp_valid_i(rop_mp_rsp_valid_i),
      .mp_rsp_i(rop_mp_rsp_i),
      .err_o(),
      .perf_pix_in_o(), .perf_beats_out_o(), .perf_bursts_out_o());

    if (HasTileRcache) begin : g_rcache
      wire rcache_flush_w = (st_q == S_IDLE && work_valid_i) ||
                            (st_q inside {S_CLR_X, S_CLR_B, S_CLR_N, S_FIN_BAD});
      wire rcache_mpw_dz_fill = (st_q == S_MPW) && mp_acked_q && mp_rsp_valid_i &&
                                (mp_ret_q == S_DZ_DI) && !mp_we_q &&
                                !drain_req && !drain_read &&
                                !dpipe_req && !dpipe_read;
      wire        rcache_fill_v    = dpipe_fill_v || drain_dst_rsp || rcache_mpw_dz_fill;
      wire [63:0] rcache_fill_addr = dpipe_fill_v  ? dpipe_addr :
                                     drain_dst_rsp ? {drain_ca_addr_w[63:3], 3'b0} :
                                                     mp_addr_q;
      wire        rcache_wq0_wr    = !RopWcEn && wq_v_q[0] && !wq_acked_q &&
                                     !clr_burst_v && !drain_busy && !dpipe_busy;
      wire        rcache_mpw_wr    = (st_q == S_MPW) && mp_we_q && !mp_acked_q &&
                                     (RopWcEn || !wq_v_q[0]) &&
                                     (wq_empty_w || wq_disjoint_ok_w) &&
                                     !clr_burst_v && !drain_busy && !dpipe_busy;
      wire        rcache_s0_pend    = rcache_wq0_wr || rcache_mpw_wr;
      wire        rcache_s0_v       = mp_req_ready_i && rcache_s0_pend;
      wire [63:0] rcache_s0_addr    = rcache_wq0_wr ? wq_addr_q[0] : mp_addr_q;
      wire [63:0] rcache_s0_data    = rcache_wq0_wr ? wq_data_q[0] : mp_data_q;
      wire [7:0]  rcache_s0_strb    = rcache_wq0_wr ? wq_strb_q[0] : mp_strb_q;
      wire        rcache_s1_pend    = RopWcEn && (drain_write || wq_v_q[0]);
      wire        rcache_s1_v       = rcache_s1_pend && wc_ready_raw;
      g6lc_apu_tile_rcache #(.Entries(16)) u_tile_rcache (
        .clk_i, .rst_ni,
        .flush_i(rcache_flush_w),
        .rd_a_addr_i(dz_da_addr_w),
        .rd_a_hit_o(rcache_a_hit_w),
        .rd_a_data_o(rcache_a_data_w),
        .rd_b_addr_i({drain_ca_addr_w[63:3], 3'b0}),
        .rd_b_hit_o(rcache_b_hit_w),
        .rd_b_data_o(rcache_b_data_w),
        .fill_valid_i(rcache_fill_v),
        .fill_addr_i(rcache_fill_addr),
        .fill_data_i(mp_rsp_i.rdata),
        .snoop0_pend_i(rcache_s0_pend),
        .snoop0_valid_i(rcache_s0_v),
        .snoop0_addr_i(rcache_s0_addr),
        .snoop0_data_i(rcache_s0_data),
        .snoop0_strb_i(rcache_s0_strb),
        .snoop1_pend_i(rcache_s1_pend),
        .snoop1_valid_i(rcache_s1_v),
        .snoop1_addr_i(wc_drain_sel ? rop_ca_addr_w : wq_addr_q[0]),
        .snoop1_data_i(wc_drain_sel ? drain_wr_data_w : wq_data_q[0]),
        .snoop1_strb_i(wc_drain_sel ? rop_strb : wq_strb_q[0]));
    end else begin : g_no_rcache
      assign rcache_a_hit_w  = 1'b0;
      assign rcache_a_data_w = '0;
      assign rcache_b_hit_w  = 1'b0;
      assign rcache_b_data_w = '0;
    end

    // ---- W8: TES primitive generator + GS primitive assembler ----------
    // TessGsEn gates both units (Enable=0 -> empty gen_off).  The FSM
    // drives the registered start/emit strobes from S_TESS_*/S_GS_* and
    // only consumes the query counters; generated vertices/primitives
    // are not fed back into rasterization.
    g6lc_apu_tess_unit #(.Enable(TessGsEn)) u_tess (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .start_i(tess_start_q),
      .domain_i(dr_q.tess_domain),
      .spacing_i(dr_q.tess_spacing),
      .ccw_i(dr_q.tess_ccw),
      .point_mode_i(dr_q.tess_point_mode),
      .outer_i(tess_outer_w),
      .inner_i({tess_outer_w[1], tess_outer_w[0]}),
      .busy_o(),
      .done_o(tess_done_w),
      .vtx_valid_o(),
      .vtx_ready_i(tess_vrdy_w),
      .vtx_u_o(), .vtx_v_o(), .vtx_w_o(),
      .prim_end_o(),
      .prim_count_o(tess_pcnt_w));
    g6lc_apu_gs_asm #(.Enable(TessGsEn), .Streams(4), .MaxVerts(128)) u_gs_asm (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .inv_start_i(gs_start_q),
      .out_topo_i(dr_q.gs_out_prim),
      .max_verts_i(gs_maxv_w),
      .emit_vtx_i(gs_emit_q),
      .end_prim_i(gs_endp_q),
      .stream_i(2'd0),
      .vtx_tag_i({25'h0, gs_idx_q}),
      .prim_valid_o(), .prim_stream_o(), .prim_odd_o(),
      .prim_v0_o(), .prim_v1_o(), .prim_v2_o(),
      .qry_clr_i(gs_start_q),
      .inv_verts_o(),
      .prims_total_o(gs_prims_w),
      .verts_total_o(gs_verts_w),
      .clamped_o(gs_clamped_w));
  end
endmodule

// enable-0 fixture for the synthesis screen
module g6lc_apu_rast_fixture
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit Enable = 1'b0,
  parameter int unsigned VtxCacheEntries = 0,
  parameter bit TileBufEn = 1'b0,
  parameter bit TessGsEn = 1'b0,
  parameter int unsigned ClearBurstBeats = 1,
  parameter int unsigned ScanQuadsPerClk = 1,
  parameter int unsigned InterpFmaLanes = 2,
  parameter bit RopFastEn = 1'b0,
  parameter bit InterpPipeEn = 1'b0,
  parameter bit RopWcEn      = 1'b0,
  parameter bit VtxBurstEn   = 1'b0,
  parameter int unsigned PipeCount   = 1,
  parameter int unsigned PipeId      = 0,
  // Wave-10B: opt-in post-setup triangle broadcast from Pipe 0 to peers
  // (default 0: measured +3.6%/+7.7% regression on rasterize-dominated
  // draws because Pipe 0's monolithic FSM starves peers while shading its
  // own pixels; keep available for setup/clip-heavy workloads or future
  // decoupled Geometry Front-End).
  parameter bit          PrimBcastEn = 1'b0,
  // Wave-35 Cut-A1: GeomFeOnly = dedicated geometry front-end + descriptor
  // producer (never rasterizes); PixBeMode = pure pixel consumer that keeps
  // its own PipeId for tile ownership (PipeId==0 is a valid consumer).
  // Both default 0 -> legacy behaviour unchanged.
  parameter bit          GeomFeOnly = 1'b0,
  parameter bit QuadPipeEn = 1'b0,
  parameter bit InterpAheadEn = 1'b0,
  parameter bit RopPipeEn = 1'b0,
  parameter bit          PixBeMode  = 1'b0,
  // Wave-N Early-Z depth prefetch pipe (g6lc_apu_depth_pipe): overlaps a
  // single-beat depth-attachment read with fragment interpolation so
  // S_DZ_RD consumes a parked texel.  0 = legacy on-demand read.
  parameter bit DepthPipeEn = 1'b0,
  // Wave-N opt-in 8x8 fine tile distribution (TS=3) for >=4 pipes.
  parameter bit TileFineEn = 1'b0,
  // Cut-1 dedicated blend/RMW path: a blend-enabled UNORM8 colour
  // attachment drains through a two-phase read-modify-write (FS-out read,
  // packed-dst read, g6lc_apu_rop_blend) instead of the raw write.
  parameter bit RopBlendEn = 1'b0,
  // Cut-3 double-buffered VSO ring + async batch-header FIFO (GeomFeEn).
  parameter bit BatPipeEn = 1'b0,
  // Cut-4 coherent per-pipe 16-entry 64-bit tile read cache.
  parameter bit TileRcacheEn = 1'b0
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  input  logic              work_valid_i,
  output logic              work_ready_o,
  input  apu_cmdexec_work_t work_i,
  input  apu_rast_draw_t    rd_i,
  input  apu_sh_desc_t      desc_i,
  input  logic [6:0]        push_n_i,
  input  logic [2047:0]     push_i,
  output logic              done_o,
  output apu_sh_done_t      done_pl_o,
  output logic              sh_work_valid_o,
  input  logic              sh_work_ready_i,
  output logic [31:0]       sh_ctype_o,
  output logic [7:0][31:0]  sh_imm_o,
  output logic [2:0]        sh_slot_o,
  output apu_sh_desc_t      sh_desc_o,
  output logic [6:0]        sh_push_n_o,
  output logic [2047:0]     sh_push_o,
  input  logic              sh_done_i,
  input  apu_sh_done_t      sh_done_pl_i,
  input  logic              sh_drain_i,
  // Wave-7 front-end broadcast ports (mirror g6lc_apu_rast).  Exposed so
  // the synthesis-screen fixture's i_dut (.* ) resolves every port; a
  // standalone PipeId>0 instance simply leaves them as top-level pins.
  output logic              fe_bat_valid_o,
  output logic [31:0]       fe_vso_base_o,
  output logic [63:0]       fe_brk_o,
  output logic [5:0]        fe_nv_o,
  output logic              fe_fault_o,
  output logic              fe_discard_o,
  output logic              fe_bat_done_o,
  input  logic              fe_bat_valid_i,
  input  logic [31:0]       fe_vso_base_i,
  input  logic [63:0]       fe_brk_i,
  input  logic [5:0]        fe_nv_i,
  input  logic              fe_fault_i,
  input  logic              fe_discard_i,
  input  logic              fe_all_bat_done_i,
  // Wave-10B post-setup triangle broadcast ports (mirror g6lc_apu_rast).
  // Exposed so the synthesis-screen fixture's i_dut (.* ) resolves every
  // port; a standalone instance leaves them as top-level pins.
  output logic              fe_tri_bcast_o,
  input  logic              fe_tri_bcast_i,
  output logic              fe_prim_vld_o,
  input  logic              fe_prim_rdy_i,
  output apu_fe_prim_t      fe_prim_o,
  // Wave-35: mask is now pipe-indexed [7:0] — bit p targets pixel pipe p
  // (p = 0..PipeCount-1).  Legacy PrimBcastEn producers leave bit 0 clear
  // (Pipe0 rasterizes its own share); a GeomFeOnly producer sets bit p for
  // every pixel pipe p that owns a tile of the bbox (incl. pipe 0).
  output logic [7:0]        fe_prim_mask_o,
  output logic              fe_prim_pop_o,
  input  logic              fe_prim_avail_i,
  input  apu_fe_prim_t      fe_prim_i,
  output logic              fe_clp_rd_o,
  input  logic              fe_peers_clp_safe_i,
  output logic              fe_need_bat_o,
  output logic              mp_req_valid_o,
  input  logic              mp_req_ready_i,
  output apu_mp_req_t       mp_req_o,
  input  logic              mp_rsp_valid_i,
  input  apu_mp_rsp_t       mp_rsp_i,
  output logic              rop_mp_req_valid_o,
  input  logic              rop_mp_req_ready_i,
  output apu_mp_req_t       rop_mp_req_o,
  input  logic              rop_mp_rsp_valid_i,
  input  apu_mp_rsp_t       rop_mp_rsp_i,
  output logic              pg_req_valid_o,
  input  logic              pg_req_ready_i,
  output apu_vgpages_req_t  pg_req_o,
  input  logic              pg_cpl_valid_i,
  output logic              pg_cpl_ready_o,
  input  apu_vgpages_cpl_t  pg_cpl_i,
  output logic              busy_o,
  output logic [3*32-1:0]   stat_o,
  output logic [4*32-1:0]   qry_stat_o
);
  // R3 scratch-carve observability outputs sink here (i_dut .* binds by
  // name); the unit bench does not drive the apmem record window, so the
  // bases are captured but unused.
  logic [31:0] scratch_base_o;
  logic        scratch_valid_o;
  g6lc_apu_rast #(.Enable(Enable),
                  .VtxCacheEntries(VtxCacheEntries),
                  .TileBufEn(TileBufEn),
                  .TessGsEn(TessGsEn),
                  .ClearBurstBeats(ClearBurstBeats),
                  .ScanQuadsPerClk(ScanQuadsPerClk),
                  .InterpFmaLanes(InterpFmaLanes),
                  .RopFastEn(RopFastEn),
                  .InterpPipeEn(InterpPipeEn),
                  .RopWcEn(RopWcEn),
                  .VtxBurstEn(VtxBurstEn),
                  .PipeCount(PipeCount),
                  .PipeId(PipeId),
                  .PrimBcastEn(PrimBcastEn),
                  .GeomFeOnly(GeomFeOnly),
                  .QuadPipeEn(QuadPipeEn),
                  .InterpAheadEn(InterpAheadEn),
                  .RopPipeEn(RopPipeEn),
                  .PixBeMode(PixBeMode),
                  .DepthPipeEn(DepthPipeEn),
                  .TileFineEn(TileFineEn),
                  .RopBlendEn(RopBlendEn),
                  .BatPipeEn(BatPipeEn),
                  .TileRcacheEn(TileRcacheEn)) i_dut (.*);
endmodule
