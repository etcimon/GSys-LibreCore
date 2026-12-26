// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Multi-Pipeline Shader Cluster (g6lc_apu_shcluster): scales shader throughput
// linearly with ShaderCores (1, 2, 4, 8, 16) while preserving exact drop-in
// interface compatibility with g6lc_apu_shcore.
//
// Architecture & FLOPs/area contract:
//   - ShaderCores == 1: zero-overhead direct pass-through to one g6lc_apu_shcore.
//   - ShaderCores >  1:
//     * Module commit/staging/retire/slot-manager requests broadcast in lockstep
//       to all ShaderCores so residency stays coherent with O(1) commit cycles.
//     * Compute dispatches (vkCmdDispatch) partition gx workgroups across all
//       ShaderCores in parallel (round-robin striped gx_c = floor((gx+c)/N)
//       with workgroup-X base offset, maximizing active ALU occupancy and hiding
//       memory latency across cores).
//     * Graphics work batches (VS/FS/TCS/TES/GS) dispatch round-robin to the
//       next idle core so independent shader waves execute concurrently.
//     * Per-core 64-bit memory ports arbitrate via fair round-robin pointer onto
//       the shared apmem requester port, holding each accepted transaction until
//       response and routing mem_rvalid_i back to the issuing core.
//
// Review checklist: strict always_ff/always_comb split, async active-low reset,
// no latches, Enable=0 elaborates zero datapath cells.

module g6lc_apu_shcluster
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable          = 1'b0,
  parameter int unsigned ShaderCores     = 1,
  parameter int unsigned ShaderLanes     = 8,
  parameter int unsigned ShaderVec       = 4,
  parameter int unsigned ShaderRegs      = 1024,
  parameter int unsigned MaxWaves        = 32,
  parameter int unsigned ShaderIds       = 1024,
  parameter int unsigned ShaderSlots     = 8,
  parameter int unsigned ShaderWords     = 8192,
  parameter int unsigned ShaderInit      = 256,
  parameter int unsigned ShaderMembers   = 256,
  parameter int unsigned ScratchBytes    = 4096,
  parameter int unsigned SlabBytes       = 16384,
  parameter int unsigned ShaderBudget    = 32'h0100_0000,
  parameter bit          PerfCountersEn  = 1'b0,
  parameter int unsigned RowCacheEntries = 1024,
  parameter bit          OrderedQuadsEn  = 1'b0,
  parameter bit          TexUnitEn       = 1'b0,
  // Seam-2b: texture-unit count decoupled from ShaderCores.  0 = 1-per-core
  // (legacy); else pow2 <= ShaderCores â€” cores c with c % TexStride == 0
  // own a g6lc_apu_tex_unit, the rest take the W_TXP/W_TXD fallback.
  parameter int unsigned TexUnits        = 0,
  parameter bit          WavePipeEn      = 1'b0
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  // module staging + commit/retire (broadcast to all cores)
  input  logic            wr_en_i,
  input  logic [2:0]      wr_slot_i,
  input  logic [15:0]     wr_addr_i,
  input  logic [31:0]     wr_data_i,
  input  logic            commit_i,
  input  apu_sh_commit_t  commit_pl_i,
  output logic            c_busy_o,
  output logic            c_done_o,
  output apu_sh_cpl_t     c_done_pl_o,
  input  logic            retire_i,
  input  logic [2:0]      retire_slot_i,
  // slot manager
  input  logic            sm_req_i,
  input  apu_sh_sm_req_t  sm_req_pl_i,
  output logic            sm_cpl_o,
  output apu_sh_sm_cpl_t  sm_cpl_pl_o,
  // work dispatch port
  input  logic            work_i,
  output logic            work_ready_o,
  input  logic [31:0]     work_ctype_i,
  input  logic [8*32-1:0] work_imm_i,
  input  logic [2:0]      disp_slot_i,
  input  apu_sh_desc_t    desc_i,
  // Â§23 D-PUSH: resolved push-descriptor operand writes + CB-begin
  // clear, streamed into each core's local push store
  input  apu_sh_pdsc_wr_t pdsc_wr_i,
  input  logic            pdsc_clr_i,
  input  logic [6:0]      push_n_i,
  input  logic [2047:0]   push_i,
  // completion
  output logic            busy_o,
  output logic            mem_drain_o,
  output logic            done_o,
  output apu_sh_done_t    done_pl_o,
  // Wave-8: multi-inflight tagged graphics wave dispatch.  work_tag_i
  // rides the accepted dispatch and is returned on done_tag_o so a
  // raster cluster can route each completion to its originating pipe.
  // Callers that do not tag (compute / single-inflight benches) tie
  // work_tag_i to 4'd0; done_tag_o may be left open.  4 bits carry the
  // Wave-35 GeomFeEn engine index 0..8 (PW==8 producer + 8 consumers);
  // legacy PW<=8 stays in the low 3 bits.
  input  logic [3:0]      work_tag_i,
  output logic [3:0]      done_tag_o,
  // shared 64-bit memory port
  output logic            mem_re_o,
  output logic            mem_we_o,
  output logic [63:0]     mem_addr_o,
  output logic [63:0]     mem_wdata_o,
  output logic [7:0]      mem_wstrb_o,
  input  logic            mem_ready_i,
  input  logic            mem_rvalid_i,
  input  logic [63:0]     mem_rdata_i,
  input  logic            mem_err_i,
  // ObjTab READSLOT port (descriptor memory handle resolution)
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  // ObjPay payload port (broadcast to all cores during module FILL)
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  input  apu_objpay_cpl_t op_cpl_i,
  output logic            sm_busy_o
);
  // Seam-2b: effective texture-unit count + interleave stride.  TexUnitEn
  // off -> 0 units; TexUnits==0 or >=ShaderCores -> 1-per-core (legacy);
  // else TexUnits units striped every TexStride-th core.
  localparam int unsigned EffTexUnits =
      !TexUnitEn ? 0 :
      ((TexUnits == 0 || TexUnits >= ShaderCores) ? ShaderCores : TexUnits);
  localparam int unsigned TexStride =
      (EffTexUnits == 0) ? 1 : (ShaderCores / EffTexUnits);
  // Wave-28 / Cut-2: cluster-shared texture units.  When the effective
  // unit count is below ShaderCores, every core runs TexUnitEn with
  // ExtTexUnit and EffTexUnits cluster g6lc_apu_tex_unit instances +
  // per-unit arbiters serve the TexStride-core groups; at 1:1 the cores
  // keep their local units (ExtTexUnit=0, zero arbiter overhead).
  localparam bit SharedTex = TexUnitEn && (EffTexUnits < ShaderCores);
  if (!Enable) begin : gen_off
    assign c_busy_o       = 1'b0;
    assign c_done_o       = 1'b0;
    assign c_done_pl_o    = '0;
    assign sm_cpl_o       = 1'b0;
    assign sm_cpl_pl_o    = '0;
    assign work_ready_o   = 1'b0;
    assign busy_o         = 1'b0;
    assign mem_drain_o    = 1'b0;
    assign done_o         = 1'b0;
    assign done_pl_o      = '0;
    assign done_tag_o     = 4'd0;
    assign mem_re_o       = 1'b0;
    assign mem_we_o       = 1'b0;
    assign mem_addr_o     = '0;
    assign mem_wdata_o    = '0;
    assign mem_wstrb_o    = '0;
    assign ot_req_valid_o = 1'b0;
    assign ot_req_o       = '0;
    assign ot_cpl_ready_o = 1'b0;
    assign op_req_valid_o = 1'b0;
    assign op_req_o       = '0;
    assign sm_busy_o      = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | wr_en_i | (|wr_slot_i) |
                    (|wr_addr_i) | (|wr_data_i) | commit_i | (|commit_pl_i) |
                    retire_i | (|retire_slot_i) | sm_req_i | (|sm_req_pl_i) |
                    work_i | (|work_ctype_i) | (|work_imm_i) | (|disp_slot_i) |
                    (|desc_i) | (|pdsc_wr_i) | pdsc_clr_i |
                    (|push_n_i) | (|push_i) | (|work_tag_i) | mem_ready_i |
                    mem_rvalid_i | (|mem_rdata_i) | mem_err_i |
                    ot_req_ready_i | ot_cpl_valid_i | (|ot_cpl_i) |
                    op_req_ready_i | op_cpl_valid_i | (|op_cpl_i);
  end else if (ShaderCores <= 1) begin : gen_single
    // Zero-overhead pass-through when ShaderCores == 1.  Single core =>
    // at most one wave in flight, so the tag is a plain accept latch.
    logic [3:0] tag_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) tag_q <= 4'd0;
      else if (work_i && work_ready_o) tag_q <= work_tag_i;
    end
    assign done_tag_o = tag_q;
    g6lc_apu_shcore #(
      .Enable(1'b1), .ShaderLanes(ShaderLanes), .ShaderVec(ShaderVec),
      .ShaderRegs(ShaderRegs), .MaxWaves(MaxWaves), .ShaderIds(ShaderIds),
      .ShaderSlots(ShaderSlots), .ShaderWords(ShaderWords),
      .ShaderInit(ShaderInit), .ShaderMembers(ShaderMembers),
      .ScratchBytes(ScratchBytes), .SlabBytes(SlabBytes),
      .ShaderBudget(ShaderBudget), .PerfCountersEn(PerfCountersEn),
      .RowCacheEntries(RowCacheEntries),
      .OrderedQuadsEn(OrderedQuadsEn),
      .TexUnitEn(TexUnitEn),
      .ExtTexUnit(SharedTex),
      .WavePipeEn(WavePipeEn)
    ) i_core0 (
      .clk_i, .rst_ni, .testmode_i,
      .wr_en_i, .wr_slot_i, .wr_addr_i, .wr_data_i,
      .commit_i, .commit_pl_i, .c_busy_o, .c_done_o, .c_done_pl_o,
      .retire_i, .retire_slot_i,
      .sm_req_i, .sm_req_pl_i, .sm_cpl_o, .sm_cpl_pl_o,
      .work_i, .work_ready_o, .work_ctype_i, .work_imm_i,
      .disp_slot_i, .desc_i, .pdsc_wr_i, .pdsc_clr_i, .push_n_i, .push_i,
      .busy_o, .mem_drain_o, .done_o, .done_pl_o,
      .mem_re_o, .mem_we_o, .mem_addr_o, .mem_wdata_o, .mem_wstrb_o,
      .mem_ready_i, .mem_rvalid_i, .mem_rdata_i, .mem_err_i,
      .ot_req_valid_o, .ot_req_ready_i, .ot_req_o,
      .ot_cpl_valid_i, .ot_cpl_ready_o, .ot_cpl_i,
      .op_req_valid_o, .op_req_ready_i, .op_req_o,
      .op_cpl_valid_i, .op_cpl_i,
      .tu_inval_o(), .tu_req_valid_o(), .tu_lane_mask_o(), .tu_is_bc_o(),
      .tu_bc_fmt_o(), .tu_aniso_taps_o(), .tu_blk_addr_o(), .tu_tx_o(),
      .tu_ty_o(), .tu_fill_req_ready_o(), .tu_fill_rsp_valid_o(),
      .tu_fill_rsp_data_o(),
      .tu_req_ready_i(1'b0), .tu_rsp_valid_i(1'b0), .tu_rsp_rgba_i('0),
      .tu_rsp_is_fp16_i(1'b0), .tu_fill_req_valid_i(1'b0),
      .tu_fill_addr_i('0),
      .sm_busy_o
    );
  end else begin : gen_multi
    localparam int unsigned CIDW = $clog2(ShaderCores);

    logic [ShaderCores-1:0]            c_busy, c_done, sm_cpl;
    apu_sh_cpl_t                       c_done_pl [ShaderCores];
    apu_sh_sm_cpl_t                    sm_cpl_pl [ShaderCores];
    logic [ShaderCores-1:0]            core_work, core_wready, core_busy;
    logic [ShaderCores-1:0]            core_drain, core_done;
    logic [31:0]                       core_ctype [ShaderCores];
    logic [8*32-1:0]                   core_imm [ShaderCores];
    apu_sh_done_t                      core_dpl [ShaderCores];
    logic [ShaderCores-1:0]            m_re, m_we, m_rdy, m_rv;
    logic [63:0]                       m_addr  [ShaderCores];
    logic [63:0]                       m_wdata [ShaderCores];
    logic [7:0]                        m_wstrb [ShaderCores];
    logic [ShaderCores-1:0]            op_req_v, ot_req_v, ot_cpl_rdy, core_sm_busy;
    apu_objpay_req_t                   op_req_p [ShaderCores];
    apu_objtab_req_t                   ot_req_p [ShaderCores];

    // Wave-28 / Cut-2: per-core g6lc_apu_tex_unit client buses, packed so
    // each TexStride-core group slices cleanly with [u*TexStride +: TS].
    // _o side is driven by the shcore output ports; _i side by the shared
    // unit arbiters (or tied idle when !SharedTex).
    logic [ShaderCores-1:0]                 c_reqv;
    logic [ShaderCores-1:0][3:0]            c_lmask;
    logic [ShaderCores-1:0]                 c_isbc;
    logic [ShaderCores-1:0][3:0]            c_bcfmt;
    logic [ShaderCores-1:0][4:0]            c_aniso;
    logic [ShaderCores-1:0][3:0][63:0]      c_blk;
    logic [ShaderCores-1:0][3:0][1:0]       c_tx, c_ty;
    logic [ShaderCores-1:0]                 c_inval;
    logic [ShaderCores-1:0]                 c_frdy;
    logic [ShaderCores-1:0]                 c_frspv;
    logic [ShaderCores-1:0][127:0]          c_frspd;
    wire  [ShaderCores-1:0]                 c_reqrdy;
    wire  [ShaderCores-1:0]                 c_rspv;
    wire  [ShaderCores-1:0][3:0][3:0][15:0] c_rsprgba;
    wire  [ShaderCores-1:0]                 c_rspf16;
    wire  [ShaderCores-1:0]                 c_freqv;
    wire  [ShaderCores-1:0][63:0]           c_faddr;

    // Dispatch tracking: split compute gx across cores or route graphics to rr_q
    logic [ShaderCores-1:0]            inflight_q;
    logic [CIDW-1:0]                   rr_q;
    logic                              done_q;
    apu_sh_done_t                      done_pl_q;
    logic                              err_seen_q;
    apu_sh_done_t                      err_pl_q;

    // Wave-8 multi-inflight tagged graphics dispatch.  Graphics (VS/FS)
    // waves may now be in flight on several cores at once; each carries
    // the caller's work_tag_i and its completion drains back tagged.
    // Compute keeps the original all-inflight barrier contract.
    logic [ShaderCores-1:0]       core_is_gfx_q;
    logic [3:0]                   core_tag_q    [ShaderCores];
    logic [ShaderCores-1:0]       gfx_cpl_pend_q;
    apu_sh_done_t                 gfx_cpl_pl_q  [ShaderCores];
    logic [ShaderCores-1:0]       gfx_hi_mask_q;

    // Memory arbiter: round-robin grant held until mem_rvalid_i returns
    logic                              mem_pend_q;
    logic [CIDW-1:0]                   mem_owner_q, mem_rr_q, mem_gnt;
    logic                              mem_any;

    // ObjTab arbiter: round-robin grant held until the READSLOT
    // completion returns (mirrors the memory arbiter)
    logic                              ot_pend_q;
    logic [CIDW-1:0]                   ot_owner_q, ot_gnt;
    logic [ShaderCores-1:0]            ot_hi_mask_q, ot_rdy, ot_cpl_v;
    logic                              ot_any;

    // TP7: striped compute dispatches convert BOTH vkCmdDispatch and
    // vkCmdDispatchBase into per-core DispatchBase records so each core
    // reports the true global NumWorkgroups.x (imm word 6) while running
    // only its local gx slice (imm word 3).  ShaderCores must be a power
    // of two for the shift-based striping below.
    // pragma translate_off
    `ifndef SYNTHESIS
    if (ShaderCores > 1 && ((ShaderCores & (ShaderCores - 1)) != 0))
      begin : gen_bad_cores
        initial $fatal(1, "g6lc_apu_shcluster: ShaderCores=%0d must be a power of two when > 1",
                       ShaderCores);
      end
    `endif
    // pragma translate_on

    wire is_disp  = (work_ctype_i == 32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT));
    wire is_dbase = (work_ctype_i == 32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT));
    wire is_compute_work = is_disp || is_dbase;

    // DispatchBase carries {bx,by,bz} in imm words 0..2 and the counts
    // {gx,gy,gz} in words 3..5; Dispatch carries {gx,gy,gz} in words
    // 0..2.  Only the low 16 bits of each count/base are significant.
    wire [31:0] bx_in = is_dbase ? work_imm_i[31:0]    : 32'd0;
    wire [31:0] by_in = is_dbase ? work_imm_i[63:32]   : 32'd0;
    wire [31:0] bz_in = is_dbase ? work_imm_i[95:64]   : 32'd0;
    wire [31:0] gx_in = is_dbase ? work_imm_i[127:96]  : work_imm_i[31:0];
    wire [31:0] gy_in = is_dbase ? work_imm_i[159:128] : work_imm_i[63:32];
    wire [31:0] gz_in = is_dbase ? work_imm_i[191:160] : work_imm_i[95:64];

    wire [31:0]   gx_quot = gx_in >> CIDW;             // power-of-two exact shift (0 dividers!)
    wire [CIDW-1:0] gx_rem = gx_in[CIDW-1:0];
    wire stripe = is_compute_work && (gx_in >= 32'(ShaderCores)) &&
                  (gy_in != 32'd0) && (gz_in != 32'd0);
    wire all_wready      = &core_wready;

    // Wave-8: graphics waves may occupy several cores concurrently, so a
    // graphics dispatch targets the round-robin IDLE core (wready, not
    // inflight, no undrained completion) rather than the single rr_q.
    // Compute keeps its stripe/rr_q contract untouched.
    wire [ShaderCores-1:0] idle_cores_w =
        (~inflight_q) & core_wready & (~gfx_cpl_pend_q);
    wire compute_inflight_w = |(inflight_q & (~core_is_gfx_q));
    wire gfx_any_idle       = |idle_cores_w;

    // graphics idle-core round-robin (hi_mask deferred like mem/ot)
    wire [ShaderCores-1:0] gfx_hi_v    = idle_cores_w & gfx_hi_mask_q;
    wire                    gfx_any_hi = |gfx_hi_v;
    wire  [6:0]             gfx_ctz_hi =
        g6lc_apu_bitops_pkg::f_ctz64(64'(gfx_hi_v));
    wire  [6:0]             gfx_ctz_lo =
        g6lc_apu_bitops_pkg::f_ctz64(64'(idle_cores_w));
    wire  [CIDW-1:0]        gfx_gnt_w  = gfx_any_hi
                                          ? gfx_ctz_hi[CIDW-1:0]
                                          : gfx_ctz_lo[CIDW-1:0];

    // H-PT2: structural genvar per-core dispatch (zero dividers, zero dynamic '*')
    for (genvar c = 0; c < ShaderCores; c++) begin : g_disp
      wire c_lt_rem;
      if (c < ShaderCores - 1) begin : g_rem_on
        assign c_lt_rem = (32'(c) < { {(32-CIDW){1'b0}}, gx_rem });
      end else begin : g_rem_off
        assign c_lt_rem = 1'b0;
      end
      wire [31:0] rem_add = c_lt_rem ? 32'd1 : 32'd0;
      wire [31:0] cnt_c   = gx_quot + rem_add;
      wire [31:0] base_c  = (gx_quot * c) + (c_lt_rem ? 32'(c) : { {(32-CIDW){1'b0}}, gx_rem });
      assign core_ctype[c] = stripe ? 32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT)
                                    : work_ctype_i;
      assign core_work[c] = (work_i && work_ready_o)
                            ? (is_compute_work
                               ? (stripe ? (cnt_c != 32'd0)
                                         : (rr_q == CIDW'(c)))
                               : (CIDW'(c) == gfx_gnt_w))
                            : 1'b0;
      // striped: emit a per-core DispatchBase record â€” bx offset by this
      // core's workgroup base, gx = local slice, word6 = global NumWG.x
      assign core_imm[c][31:0]    = stripe ? (bx_in + base_c) : work_imm_i[31:0];
      assign core_imm[c][63:32]   = stripe ? by_in             : work_imm_i[63:32];
      assign core_imm[c][95:64]   = stripe ? bz_in             : work_imm_i[95:64];
      assign core_imm[c][127:96]  = stripe ? cnt_c             : work_imm_i[127:96];
      assign core_imm[c][159:128] = stripe ? gy_in             : work_imm_i[159:128];
      assign core_imm[c][191:160] = stripe ? gz_in             : work_imm_i[191:160];
      assign core_imm[c][223:192] = stripe ? gx_in             : work_imm_i[223:192];
      assign core_imm[c][255:224] = stripe ? 32'h0             : work_imm_i[255:224];
    end

    // H-RL1 + A136 pre-registered hi_mask_q + binary-tree ctz (<= 7.5 FO4!)
    logic [ShaderCores-1:0] hi_mask_q;
    wire  [ShaderCores-1:0] m_req_v = m_re | m_we;
    wire  [ShaderCores-1:0] m_hi_v  = m_req_v & hi_mask_q;
    wire                    any_hi  = |m_hi_v;
    wire                    any_lo  = |m_req_v;
    wire  [6:0]             ctz_hi  = g6lc_apu_bitops_pkg::f_ctz64(64'(m_hi_v));
    wire  [6:0]             ctz_lo  = g6lc_apu_bitops_pkg::f_ctz64(64'(m_req_v));
    assign mem_any = any_lo;
    assign mem_gnt = any_hi ? ctz_hi[CIDW-1:0] : ctz_lo[CIDW-1:0];

    wire [CIDW-1:0] mem_sel = mem_pend_q ? mem_owner_q : mem_gnt;
    assign mem_re_o    = (!mem_pend_q && mem_any) ? m_re[mem_sel]    : 1'b0;
    assign mem_we_o    = (!mem_pend_q && mem_any) ? m_we[mem_sel]    : 1'b0;
    assign mem_addr_o  = m_addr[mem_sel];
    assign mem_wdata_o = m_wdata[mem_sel];
    assign mem_wstrb_o = m_wstrb[mem_sel];

    always_comb begin
      for (int c = 0; c < ShaderCores; c++) begin
        m_rdy[c] = (!mem_pend_q && mem_any && mem_gnt == CIDW'(c)) ? mem_ready_i : 1'b0;
        m_rv[c]  = (mem_pend_q && mem_owner_q == CIDW'(c)) ? mem_rvalid_i : 1'b0;
      end
    end

    // Commit / slot-manager / ObjPay follow core 0 (all cores lockstep-synced)
    assign c_busy_o       = |c_busy;
    assign c_done_o       = c_done[0];
    assign c_done_pl_o    = c_done_pl[0];
    assign sm_cpl_o       = sm_cpl[0];
    assign sm_cpl_pl_o    = sm_cpl_pl[0];
    // ObjTab round-robin arbiter: one READSLOT in flight cluster-wide;
    // ot_req/ot_cpl route to the granted owner only
    wire [ShaderCores-1:0] ot_hi_v = ot_req_v & ot_hi_mask_q;
    wire                    ot_any_hi = |ot_hi_v;
    wire  [6:0]             ot_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(ot_hi_v));
    wire  [6:0]             ot_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(ot_req_v));
    assign ot_any = |ot_req_v;
    assign ot_gnt = ot_any_hi ? ot_ctz_hi[CIDW-1:0] : ot_ctz_lo[CIDW-1:0];
    // A104 one-hot owner mask eliminates dynamic bit-index ot_cpl_rdy[ot_owner_q] (8.15 -> <= 5.5 FO4!)
    logic [ShaderCores-1:0] ot_owner_oh_q;
    wire [CIDW-1:0] ot_sel = ot_pend_q ? ot_owner_q : ot_gnt;
    assign ot_req_valid_o = !ot_pend_q && ot_any;
    assign ot_req_o       = ot_req_p[ot_sel];
    assign ot_cpl_ready_o = |(ot_cpl_rdy & ot_owner_oh_q);

    always_comb begin
      for (int c = 0; c < ShaderCores; c++) begin
        ot_rdy[c]   = (!ot_pend_q && ot_any && ot_gnt == CIDW'(c))
                      ? ot_req_ready_i : 1'b0;
        ot_cpl_v[c] = ot_owner_oh_q[c] ? ot_cpl_valid_i : 1'b0;
      end
    end

    wire ot_issue_w = !ot_pend_q && ot_any && ot_req_ready_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ot_pend_q     <= 1'b0;
        ot_owner_q    <= '0;
        ot_owner_oh_q <= '0;
      end else if (ot_issue_w) begin
        ot_pend_q  <= 1'b1;
        ot_owner_q <= ot_gnt;
        for (int c = 0; c < ShaderCores; c++)
          ot_owner_oh_q[c] <= (ot_gnt == CIDW'(c));
      end else if (ot_pend_q && ot_cpl_valid_i &&
                   (|(ot_cpl_rdy & ot_owner_oh_q))) begin
        ot_pend_q     <= 1'b0;
        ot_owner_oh_q <= '0;
      end
    end

    // pre-registered hi_mask LUT (<=7 FO4), deferred one cycle like mem
    logic [ShaderCores-1:0] ot_hi_mask_lut [ShaderCores];
    always_comb begin
      for (int k = 0; k < ShaderCores; k++)
        ot_hi_mask_lut[k] = (k == ShaderCores - 1) ? {ShaderCores{1'b1}}
                                                : ({ShaderCores{1'b1}} << (k + 1));
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)         ot_hi_mask_q <= '1;
      else if (ot_pend_q)  ot_hi_mask_q <= ot_hi_mask_lut[ot_owner_q];
    end

    assign op_req_valid_o = op_req_v[0];
    assign op_req_o       = op_req_p[0];
    assign sm_busy_o      = |core_sm_busy;

    // Wave-8 accept rules: compute keeps the original all-inflight
    // barrier (and now also waits out any undrained graphics
    // completions); a graphics wave only needs ONE idle wready core and
    // no compute wave in flight, so several graphics waves coexist.
    assign work_ready_o   = is_compute_work
                            ? ((inflight_q == '0) &&
                               (gfx_cpl_pend_q == '0) && all_wready)
                            : (!compute_inflight_w && gfx_any_idle);
    assign busy_o         = (inflight_q != '0) || (|core_busy) |
                            (|gfx_cpl_pend_q);
    assign mem_drain_o    = |core_drain;

    // H-PT1 Domain 1a: inflight & done pulse (split from rr/err -> <= 7.0 FO4!)
    // A graphics accept ADDS its granted core to the inflight set so
    // sibling graphics waves stay tracked; a compute accept still
    // replaces it (inflight_q is '0 by contract) and every cycle drops
    // finished cores.
    wire [ShaderCores-1:0] next_inf = (work_i && work_ready_o)
                                      ? (is_compute_work ? core_work
                                                         : ((inflight_q | core_work)
                                                            & ~core_done))
                                      : (inflight_q & ~core_done);

    // compute cores = the non-graphics inflight set; the compute batch
    // done is the original all-inflight-clear pulse, now scoped to
    // compute cores only (graphics waves retire individually through
    // gfx_cpl_pend_q so coincident finishes are never dropped).
    wire [ShaderCores-1:0] comp_busy_w  = inflight_q & (~core_is_gfx_q);
    wire [ShaderCores-1:0] comp_done_v  = core_done & comp_busy_w;
    wire                    comp_done_w = (comp_busy_w != '0) &&
                                          ((comp_busy_w & ~core_done) == '0);

    wire [ShaderCores-1:0] err_done_v;
    for (genvar c = 0; c < ShaderCores; c++) begin : g_err_v
      assign err_done_v[c] = comp_done_v[c] &&
                             (core_dpl[c].code != APU_SH_DONE_OK);
    end
    wire       err_in_done = |err_done_v;
    wire [6:0] err_idx_w   = g6lc_apu_bitops_pkg::f_ctz64(64'(err_done_v));
    // lowest-index COMPUTE core completing this cycle â€” graphics dones
    // are routed by tag through gfx_cpl_pend_q instead
    wire [6:0] done_idx_w  = g6lc_apu_bitops_pkg::f_ctz64(64'(comp_done_v));

    // graphics completion drain: the lowest pending wave-completion
    // retires into done_o each cycle, tagged with its work_tag
    wire [6:0] cpl_idx_w = g6lc_apu_bitops_pkg::f_ctz64(64'(gfx_cpl_pend_q));
    wire       cpl_fire  = (|gfx_cpl_pend_q) && !done_q;
    assign done_o     = done_q | cpl_fire;
    assign done_pl_o  = cpl_fire ? gfx_cpl_pl_q[cpl_idx_w[CIDW-1:0]]
                                 : done_pl_q;
    assign done_tag_o = cpl_fire ? core_tag_q[cpl_idx_w[CIDW-1:0]] : 4'd0;

    // 2-stage compute barrier completion (comp_done_s1_q -> done_q/done_pl_q)
    // severs f_ctz64(err_done_v/comp_done_v) from the core_dpl[idx] mux (10.00 -> <= 7.0 FO4!)
    logic                      comp_done_s1_q, comp_use_err_s1_q;
    logic [CIDW-1:0]           comp_idx_s1_q;
    apu_sh_done_t              core_dpl_s1_q [ShaderCores];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        inflight_q        <= '0;
        comp_done_s1_q    <= 1'b0;
        comp_use_err_s1_q <= 1'b0;
        comp_idx_s1_q     <= '0;
        done_q            <= 1'b0;
        for (int c = 0; c < ShaderCores; c++) core_dpl_s1_q[c] <= '0;
      end else begin
        inflight_q        <= next_inf;
        comp_done_s1_q    <= comp_done_w;
        comp_use_err_s1_q <= err_seen_q;
        comp_idx_s1_q     <= err_in_done ? err_idx_w[CIDW-1:0] : done_idx_w[CIDW-1:0];
        for (int c = 0; c < ShaderCores; c++) core_dpl_s1_q[c] <= core_dpl[c];
        done_q            <= comp_done_s1_q;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rr_q <= '0;
      else if (work_i && work_ready_o) rr_q <= rr_q + CIDW'(1);
    end
    // graphics/mem dispatch hi-bit mask LUT â€” declared ahead of first use
    logic [ShaderCores-1:0] hi_mask_lut [ShaderCores];
    // Wave-8 graphics wave classification/tag + completion capture/drain.
    // A graphics accept marks its granted core gfx and stores work_tag_i;
    // a graphics core_done captures the payload into gfx_cpl_pl_q and
    // frees the core for the next wave; cpl_fire retires the lowest
    // pending completion into done_o one per cycle.
    // S-RL (H-PT2) row-local per-core graphics tag/completion registers +
    // H-RL8 1-cycle-deferred gfx_hi_mask_q off registered gfx_owner_q (<= 7.5 FO4!).
    logic [CIDW-1:0] gfx_owner_q;
    logic            gfx_iss_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        gfx_owner_q <= '0;
        gfx_iss_q   <= 1'b0;
      end else begin
        gfx_iss_q <= work_i & work_ready_o & ~is_compute_work;
        if (work_i & work_ready_o & ~is_compute_work)
          gfx_owner_q <= gfx_gnt_w;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)       gfx_hi_mask_q <= '1;
      else if (gfx_iss_q) gfx_hi_mask_q <= hi_mask_lut[gfx_owner_q];
    end

    for (genvar gc = 0; gc < ShaderCores; gc++) begin : g_gfx_row
      wire iss_c  = work_i & work_ready_o & core_work[gc];
      wire cpl_c  = cpl_fire & (cpl_idx_w[CIDW-1:0] == CIDW'(gc));
      wire done_c = core_done[gc] & core_is_gfx_q[gc] & ~gfx_cpl_pend_q[gc];
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          core_is_gfx_q[gc]  <= 1'b0;
          core_tag_q[gc]     <= 4'd0;
          gfx_cpl_pend_q[gc] <= 1'b0;
          gfx_cpl_pl_q[gc]   <= '0;
        end else begin
          if (iss_c) begin
            core_is_gfx_q[gc] <= ~is_compute_work;
            if (~is_compute_work) core_tag_q[gc] <= work_tag_i;
          end else if (done_c) begin
            core_is_gfx_q[gc] <= 1'b0;
          end
          if (done_c) begin
            gfx_cpl_pend_q[gc] <= 1'b1;
            gfx_cpl_pl_q[gc]   <= core_dpl[gc];
          end else if (cpl_c) begin
            gfx_cpl_pend_q[gc] <= 1'b0;
          end
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        done_pl_q  <= '0;
        err_seen_q <= 1'b0;
        err_pl_q   <= '0;
      end else begin
        if (work_i && work_ready_o) begin
          err_seen_q <= 1'b0;
          err_pl_q   <= '0;
        end else if (err_in_done && !err_seen_q) begin
          err_seen_q <= 1'b1;
          err_pl_q   <= core_dpl[err_idx_w[CIDW-1:0]];
        end
        if (comp_done_s1_q)
          done_pl_q <= comp_use_err_s1_q ? err_pl_q
                                         : core_dpl_s1_q[comp_idx_s1_q];
      end
    end

    // H-PT1 Domain 2: decoupled mem_pend/owner & 1-cycle-deferred LUT hi_mask_q (<= 7.0 FO4!)
    always_comb begin
      for (int k = 0; k < ShaderCores; k++)
        hi_mask_lut[k] = (k == ShaderCores - 1) ? {ShaderCores{1'b1}}
                                                : ({ShaderCores{1'b1}} << (k + 1));
    end
    wire mem_issue_w = !mem_pend_q && mem_any && mem_ready_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mem_pend_q  <= 1'b0;
        mem_owner_q <= '0;
      end else if (mem_issue_w) begin
        mem_pend_q  <= 1'b1;
        mem_owner_q <= mem_gnt;
      end else if (mem_pend_q && mem_rvalid_i) begin
        mem_pend_q <= 1'b0;
      end
    end
    // Update hi_mask_q directly from registered mem_owner_q while beat is in flight (0 comb hop from mem_gnt!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)         hi_mask_q <= '1;
      else if (mem_pend_q) hi_mask_q <= hi_mask_lut[mem_owner_q];
    end

    for (genvar c = 0; c < ShaderCores; c++) begin : g_core
      g6lc_apu_shcore #(
        .Enable(1'b1), .ShaderLanes(ShaderLanes), .ShaderVec(ShaderVec),
        .ShaderRegs(ShaderRegs), .MaxWaves(MaxWaves), .ShaderIds(ShaderIds),
        .ShaderSlots(ShaderSlots), .ShaderWords(ShaderWords),
        .ShaderInit(ShaderInit), .ShaderMembers(ShaderMembers),
        .ScratchBytes(ScratchBytes), .SlabBytes(SlabBytes),
        .ShaderBudget(ShaderBudget), .PerfCountersEn(PerfCountersEn),
        .RowCacheEntries(RowCacheEntries),
        .OrderedQuadsEn(OrderedQuadsEn),
      .TexUnitEn(TexUnitEn),
      .ExtTexUnit(SharedTex),
      .WavePipeEn(WavePipeEn)
      ) i_core (
        .clk_i, .rst_ni, .testmode_i,
        .wr_en_i, .wr_slot_i, .wr_addr_i, .wr_data_i,
        .commit_i, .commit_pl_i,
        .c_busy_o(c_busy[c]), .c_done_o(c_done[c]), .c_done_pl_o(c_done_pl[c]),
        .retire_i, .retire_slot_i,
        .sm_req_i, .sm_req_pl_i,
        .sm_cpl_o(sm_cpl[c]), .sm_cpl_pl_o(sm_cpl_pl[c]),
        .work_i(core_work[c]), .work_ready_o(core_wready[c]),
        .work_ctype_i(core_ctype[c]), .work_imm_i(core_imm[c]),
        .disp_slot_i, .desc_i, .pdsc_wr_i(pdsc_wr_i), .pdsc_clr_i(pdsc_clr_i),
        .push_n_i, .push_i,
        .busy_o(core_busy[c]), .mem_drain_o(core_drain[c]),
        .done_o(core_done[c]), .done_pl_o(core_dpl[c]),
        .mem_re_o(m_re[c]), .mem_we_o(m_we[c]),
        .mem_addr_o(m_addr[c]), .mem_wdata_o(m_wdata[c]), .mem_wstrb_o(m_wstrb[c]),
        .mem_ready_i(m_rdy[c]), .mem_rvalid_i(m_rv[c]),
        .mem_rdata_i, .mem_err_i,
        .ot_req_valid_o(ot_req_v[c]),
        .ot_req_ready_i(ot_rdy[c]),
        .ot_req_o(ot_req_p[c]),
        .ot_cpl_valid_i(ot_cpl_v[c]),
        .ot_cpl_ready_o(ot_cpl_rdy[c]),
        .ot_cpl_i(ot_cpl_i),
        .op_req_valid_o(op_req_v[c]),
        // lockstep ObjPay FILL: every core sees the shared ready so the
        // broadcast module stream stays cycle-aligned across cores
        .op_req_ready_i(op_req_ready_i),
        .op_req_o(op_req_p[c]),
        .op_cpl_valid_i(op_cpl_valid_i),
        .op_cpl_i(op_cpl_i),
        // Wave-28 shared tex_unit client bundle
        .tu_inval_o(c_inval[c]), .tu_req_valid_o(c_reqv[c]),
        .tu_lane_mask_o(c_lmask[c]), .tu_is_bc_o(c_isbc[c]),
        .tu_bc_fmt_o(c_bcfmt[c]), .tu_aniso_taps_o(c_aniso[c]),
        .tu_blk_addr_o(c_blk[c]), .tu_tx_o(c_tx[c]), .tu_ty_o(c_ty[c]),
        .tu_fill_req_ready_o(c_frdy[c]),
        .tu_fill_rsp_valid_o(c_frspv[c]), .tu_fill_rsp_data_o(c_frspd[c]),
        .tu_req_ready_i(c_reqrdy[c]), .tu_rsp_valid_i(c_rspv[c]),
        .tu_rsp_rgba_i(c_rsprgba[c]), .tu_rsp_is_fp16_i(c_rspf16[c]),
        .tu_fill_req_valid_i(c_freqv[c]), .tu_fill_addr_i(c_faddr[c]),
        .sm_busy_o(core_sm_busy[c])
      );
    end

    // ---- CS-4 shared texture units (Wave-28 / Cut-2) -----------------
    // EffTexUnits cluster g6lc_apu_tex_unit instances, each arbitrated
    // across its TexStride-core group by a transaction-locked RR arbiter
    // (lock-on-accept, fill routed to the owning core's mem port, cache
    // invalidate OR-ed across the group).  Only elaborated when SharedTex.
    if (SharedTex) begin : g_tu
      for (genvar u = 0; u < EffTexUnits; u++) begin : g_unit
        g6lc_apu_tex_shared #(
          .Enable(1'b1), .CacheSets(32), .MaxAniso(16),
          .Clients(TexStride)
        ) i_tush (
          .clk_i            (clk_i),
          .rst_ni           (rst_ni),
          .req_valid_i      (c_reqv [u*TexStride +: TexStride]),
          .lane_mask_i      (c_lmask[u*TexStride +: TexStride]),
          .is_bc_i          (c_isbc [u*TexStride +: TexStride]),
          .bc_fmt_i         (c_bcfmt[u*TexStride +: TexStride]),
          .aniso_taps_i     (c_aniso[u*TexStride +: TexStride]),
          .blk_addr_i       (c_blk  [u*TexStride +: TexStride]),
          .tx_i             (c_tx   [u*TexStride +: TexStride]),
          .ty_i             (c_ty   [u*TexStride +: TexStride]),
          .inval_i          (c_inval[u*TexStride +: TexStride]),
          .fill_rdy_i       (c_frdy [u*TexStride +: TexStride]),
          .fill_rsp_valid_i (c_frspv[u*TexStride +: TexStride]),
          .fill_rsp_data_i  (c_frspd[u*TexStride +: TexStride]),
          .req_ready_o      (c_reqrdy[u*TexStride +: TexStride]),
          .rsp_valid_o      (c_rspv  [u*TexStride +: TexStride]),
          .rsp_rgba_o       (c_rsprgba[u*TexStride +: TexStride]),
          .rsp_is_fp16_o    (c_rspf16[u*TexStride +: TexStride]),
          .fill_req_valid_o (c_freqv[u*TexStride +: TexStride]),
          .fill_addr_o      (c_faddr [u*TexStride +: TexStride]),
          .perf_hits_o      (),
          .perf_misses_o    ()
        );
      end
    end else begin : g_tu_off
      // !SharedTex: every core keeps a local unit (or none) â€” the shared
      // arbiter inputs idle so the ExtTexUnit=0 cores see no tex traffic.
      for (genvar c = 0; c < ShaderCores; c++) begin : g_tie
        assign c_reqrdy[c]  = 1'b0;
        assign c_rspv[c]    = 1'b0;
        assign c_rsprgba[c] = '0;
        assign c_rspf16[c]  = 1'b0;
        assign c_freqv[c]   = 1'b0;
        assign c_faddr[c]   = '0;
      end
    end
  end
endmodule

// Synthesis-check fixture: exposes the full cluster port list so yosys
// read_slang + hierarchy can elaborate Enable=0/1 at ShaderCores=1/2/4.
module g6lc_apu_shcluster_fixture
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable          = 1'b0,
  parameter int unsigned ShaderCores     = 1,
  parameter int unsigned ShaderLanes     = 8,
  parameter int unsigned ShaderVec       = 4,
  parameter int unsigned ShaderRegs      = 1024,
  parameter int unsigned MaxWaves        = 32,
  parameter int unsigned ShaderIds       = 1024,
  parameter int unsigned ShaderSlots     = 8,
  parameter int unsigned ShaderWords     = 8192,
  parameter int unsigned ShaderInit      = 256,
  parameter int unsigned ShaderMembers   = 256,
  parameter int unsigned ScratchBytes    = 4096,
  parameter int unsigned SlabBytes       = 16384,
  parameter int unsigned ShaderBudget    = 32'h0100_0000,
  parameter bit          PerfCountersEn  = 1'b0,
  parameter int unsigned RowCacheEntries = 1024,
  parameter bit          OrderedQuadsEn  = 1'b0,
  parameter bit          TexUnitEn       = 1'b0,
  // Seam-2b: texture-unit count decoupled from ShaderCores.  0 = 1-per-core
  // (legacy); else pow2 <= ShaderCores â€” cores c with c % TexStride == 0
  // own a g6lc_apu_tex_unit, the rest take the W_TXP/W_TXD fallback.
  parameter int unsigned TexUnits        = 0,
  parameter bit          WavePipeEn      = 1'b0
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  input  logic            wr_en_i,
  input  logic [2:0]      wr_slot_i,
  input  logic [15:0]     wr_addr_i,
  input  logic [31:0]     wr_data_i,
  input  logic            commit_i,
  input  apu_sh_commit_t  commit_pl_i,
  output logic            c_busy_o,
  output logic            c_done_o,
  output apu_sh_cpl_t     c_done_pl_o,
  input  logic            retire_i,
  input  logic [2:0]      retire_slot_i,
  input  logic            sm_req_i,
  input  apu_sh_sm_req_t  sm_req_pl_i,
  output logic            sm_cpl_o,
  output apu_sh_sm_cpl_t  sm_cpl_pl_o,
  input  logic            work_i,
  output logic            work_ready_o,
  input  logic [31:0]     work_ctype_i,
  input  logic [8*32-1:0] work_imm_i,
  input  logic [2:0]      disp_slot_i,
  input  apu_sh_desc_t    desc_i,
  input  apu_sh_pdsc_wr_t pdsc_wr_i,
  input  logic            pdsc_clr_i,
  input  logic [6:0]      push_n_i,
  input  logic [2047:0]   push_i,
  output logic            busy_o,
  output logic            mem_drain_o,
  output logic            done_o,
  output apu_sh_done_t    done_pl_o,
  input  logic [3:0]      work_tag_i,
  output logic [3:0]      done_tag_o,
  output logic            mem_re_o,
  output logic            mem_we_o,
  output logic [63:0]     mem_addr_o,
  output logic [63:0]     mem_wdata_o,
  output logic [7:0]      mem_wstrb_o,
  input  logic            mem_ready_i,
  input  logic            mem_rvalid_i,
  input  logic [63:0]     mem_rdata_i,
  input  logic            mem_err_i,
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  input  apu_objpay_cpl_t op_cpl_i,
  output logic            sm_busy_o
);
  g6lc_apu_shcluster #(.Enable(Enable), .ShaderCores(ShaderCores),
      .ShaderLanes(ShaderLanes), .ShaderVec(ShaderVec),
      .ShaderRegs(ShaderRegs), .MaxWaves(MaxWaves), .ShaderIds(ShaderIds),
      .ShaderSlots(ShaderSlots), .ShaderWords(ShaderWords),
      .ShaderInit(ShaderInit), .ShaderMembers(ShaderMembers),
      .ScratchBytes(ScratchBytes), .SlabBytes(SlabBytes),
      .ShaderBudget(ShaderBudget), .PerfCountersEn(PerfCountersEn),
      .RowCacheEntries(RowCacheEntries),
      .OrderedQuadsEn(OrderedQuadsEn),
      .TexUnitEn(TexUnitEn),
      .TexUnits(TexUnits),
      .WavePipeEn(WavePipeEn)
    ) i_dut (.*);
endmodule
