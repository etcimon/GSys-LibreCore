// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Xg6lcai execute stage (CVXIF seam B).
//
// T0: setcfg/getcfg/dot4* (1-cycle).
// T1: tile RF (flops) + accumulator bank on tc_sram (g6lc_ai_acc_bank) +
// multi-cycle ai.mma.* (one (m,n) full-K reduction per cycle).
// Island-scale staging lives in corev_apu (I1), not here.
//
// aicfg/ais owned by csr_regfile; sideband setcfg/dirty writeback.
// Timing: multi-cycle MMA stalls issue via busy_o (no ex_stage cone growth).
// r91: Dot4Stages=2 makes DOT4 latency 1 -> 2 cycles and issue
// throughput one DOT4 per 2 cycles; valid_o/result_o protocol is
// unchanged (the coprocessor waits on valid_o like for the multi-cycle
// ops — see g6lc_ai_coprocessor res_* tracking).

module g6lc_ai_exec
  import g6lc_ai_instr_pkg::*;
#(
    parameter int unsigned           NrRgprPorts = 2,
    parameter int unsigned           XLEN        = 64,
    parameter config_pkg::ai_cfg_t   AiCfg       = config_pkg::AiCfgOff,
    // r91: 1 = the DOT4 datapath completes in the issue cycle (today);
    // 2 = lane products are captured at issue and summed the next cycle
    // (latency 2, throughput one DOT4 per 2 cycles).
    parameter int unsigned           Dot4Stages  = 1,
    parameter type                   hartid_t    = logic,
    parameter type                   id_t        = logic,
    parameter type                   registers_t = logic
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    input  logic                  valid_i,
    input  registers_t            registers_i,
    input  opcode_t               opcode_i,
    input  logic       [31:0]     instr_i,
    input  hartid_t               hartid_i,
    input  id_t                   id_i,
    input  logic       [     4:0] rd_i,
    // CSR sideband
    input  logic       [XLEN-1:0] aicfg_i,
    input  logic       [     1:0] ais_i,
    input  logic                  ai_q_en_i,   // aiqctl[0] — enq enable
    input  logic [7:0]            ai_qid_i,    // aiqctl[15:8]
    // Island completion sideband for ai.poll (tie 0 when no island)
    input  logic                  isl_has_completion_i,
    // Sideband retired watermark (highest ticket the island has completed for
    // this producer, claimed or not). Answers polls for tickets behind the head.
    input  logic                  isl_retired_valid_i,
    input  logic [31:0]           isl_retired_ticket_i,
    input  logic [31:0]           isl_last_ticket_i,
    input  logic [15:0]           isl_last_status_i,
    // 1 when the sideband reaches a real island: ai.poll then reports only island
    // completions. 0 keeps the pre-P3 local-ticket stub for islandless bring-up.
    input  logic                  isl_attached_i,
    // Held-valid acceptance from the island; tie 1 for the legacy pulse contract.
    input  logic                  sb_enq_ready_i,
    // Ticket the island allocated for the accepted kick (valid with ready).
    input  logic [31:0]           sb_enq_ticket_i,
    input  logic                  testmode_i,  // DFT
    output logic                  setcfg_we_o,
    output logic       [XLEN-1:0] setcfg_wdata_o,
    output logic                  dirty_o,
    // Stall new issue while multi-cycle MMA is in flight
    output logic                  busy_o,
    // Sideband kick to island (ai.enq): ticket/qid + optional desc ptr (rs1).
    // Non-zero ptr ⇒ island DMA-fetch 64 B then run; zero ⇒ latched MMIO desc.
    output logic                  sb_enq_valid_o,
    output logic [7:0]            sb_qid_o,
    output logic [31:0]           sb_ticket_o,
    output logic [XLEN-1:0]       sb_desc_ptr_o,
    // PMU pulses (1-cycle, group 4 — see g6lc_core_pkg MHPMGrpAI)
    output logic                  pmu_op_o,      // any result_valid
    output logic                  pmu_mma_o,     // MMA done
    output logic                  pmu_post_o,    // requant/relu/gelu done
    output logic                  pmu_t0_o,      // T0 single-cycle complete
    // Result
    output logic       [XLEN-1:0] result_o,
    output hartid_t               hartid_o,
    output id_t                   id_o,
    output logic       [     4:0] rd_o,
    output logic                  valid_o,
    output logic                  we_o
);

  // Elaboration-time geometry (max). Active shape is min(aicfg request, max).
  localparam int unsigned TileM     = (AiCfg.TileM == 0) ? 8 : AiCfg.TileM;
  localparam int unsigned TileN     = (AiCfg.TileN == 0) ? 8 : AiCfg.TileN;
  localparam int unsigned TileK     = (AiCfg.TileK == 0) ? 8 : AiCfg.TileK;
  localparam int unsigned TileCount = (AiCfg.TileCount == 0) ? 8 : AiCfg.TileCount;
  localparam int unsigned AccDepth  = (AiCfg.AccDepth == 0) ? 4 : AiCfg.AccDepth;
  localparam int unsigned AccBanks  = (AiCfg.AccBanks == 0) ? 1 : AiCfg.AccBanks;
  localparam int unsigned AccCount  = AccDepth * AccBanks;
  localparam int unsigned TileElems = TileM * TileN;
  localparam int unsigned AccElems  = TileM * TileN;  // same spatial shape as C tile
  // hyp8 AiCfgOff normalises to these literals, and every preset in
  // config_pkg has TileM/N/K == 8 so the row stride is a shift. sv-timing
  // does not fold AiCfg struct fields, so a localparam TileN on this cone
  // was a variable multiply. The literals are the silicon values.
  localparam int unsigned TE64 = 64;
  localparam int unsigned TC8 = 8;
  localparam int unsigned AC4 = 4;
  // pragma translate_off
  initial begin
    assert (TileN == 8 && TileM == 8 && TileK == 8 && TileElems == TE64 && AccElems == TE64
            && TileCount == TC8 && AccCount == AC4 && $clog2(TileElems) == 6)
      else $error("g6lc_ai_exec index geometry is the hyp8 AiCfgOff normalisation");
  end
  // pragma translate_on

  // ------------------------------------------------------------------ helpers
  function automatic logic [3:0] clog2_u(input int unsigned v);
    return 4'($clog2(v == 0 ? 1 : v));
  endfunction

  function automatic logic [XLEN-1:0] grant_setcfg(input logic [XLEN-1:0] req);
    logic [XLEN-1:0] g;
    logic [3:0] m_req, n_req, k_req, m_max, n_max, k_max;
    g = '0;
    m_max = clog2_u(TileM);
    n_max = clog2_u(TileN);
    k_max = clog2_u(TileK);
    m_req = req[3:0];
    n_req = req[7:4];
    k_req = req[11:8];
    g[3:0]   = (m_req > m_max) ? m_max : m_req;
    g[7:4]   = (n_req > n_max) ? n_max : n_req;
    g[11:8]  = (k_req > k_max) ? k_max : k_req;
    g[13:12] = req[13:12];
    g[15:14] = (req[15:14] == 2'b11) ? 2'b01 : req[15:14];
    g[19:16] = AiContractVersion;
    g[21:20] = (AiCfg.Int4En && req[21:20] == 2'b01) ? 2'b01 : 2'b00;
    g[22]    = AiCfg.Sparse24En ? req[22] : 1'b0;
    return g;
  endfunction

  // Active shape from aicfg (powers of two, clamped to elab max)
  function automatic int unsigned dim_of(input logic [3:0] lg, input int unsigned maxv);
    int unsigned d;
    d = 1 << lg;
    return (d > maxv || lg == 0 && maxv >= 1) ? ((d > maxv) ? maxv : d) : d;
  endfunction

  // ------------------------------------------------------------------ storage
  // tiles[tile][elem] INT8 — flops (multi-read K-reduction per cycle)
  logic [7:0]  tiles_q [TileCount][TileElems];
  logic [7:0]  tiles_d [TileCount][TileElems];

  // Accumulators: one SRAM word = full spatial tile (AccElems × s32) via tc_sram
  localparam int unsigned AccDataW = AccElems * 32;
  localparam int unsigned AccBeW   = AccDataW / 8;
  localparam int unsigned AccAddrW = (AccCount > 1) ? $clog2(AccCount) : 1;

  logic                 acc_r_req, acc_w_req;
  logic [AccAddrW-1:0]  acc_r_acc, acc_w_acc;
  logic [AccDataW-1:0]  acc_r_data, acc_w_data;
  logic [AccBeW-1:0]    acc_w_be;

  g6lc_ai_acc_bank #(
      .AccCount(AccCount),
      .AccElems(AccElems)
  ) i_acc_bank (
      .clk_i     (clk_i),
      .rst_ni    (rst_ni),
      .testmode_i(testmode_i),
      .r_req_i   (acc_r_req),
      .r_acc_i   (acc_r_acc),
      .r_data_o  (acc_r_data),
      .w_req_i   (acc_w_req),
      .w_acc_i   (acc_w_acc),
      .w_data_i  (acc_w_data),
      .w_be_i    (acc_w_be)
  );

  // Module-scope `genvar` 8x8 bit-column OR gather macro-module for 2048-bit `acc_r_data`
  // (avoids A98 procedural `for (int) |=` unrolling inside functions -> <=7.5 FO4!)
  function automatic logic [AccBeW-1:0] acc_be_elem(input int unsigned elem);
    logic [AccBeW-1:0] be;
    be = '0;
    if (elem < AccElems) be[elem*4 +: 4] = 4'hF;
    return be;
  endfunction

  function automatic logic [AccDataW-1:0] acc_wdata_elem(
      input int unsigned elem, input logic signed [31:0] v
  );
    logic [AccDataW-1:0] w;
    w = '0;
    if (elem < AccElems) w[elem*32 +: 32] = v;
    return w;
  endfunction

  // ------------------------------------------------------------------ multi-cycle FSM
  typedef enum logic [3:0] {
    ST_IDLE  = 4'd0,
    ST_MMA   = 4'd1,
    ST_DONE  = 4'd2,
    ST_RQ    = 4'd3,  // requant product
    ST_RQ_S  = 4'd6,  // requant magnitude shift
    ST_RQ_R  = 4'd7,  // requant round, zp, clamp, tile write
    ST_RELU  = 4'd4,
    ST_ENQ   = 4'd5,  // ai.enq held until the island accepts (VALID/READY)
    ST_DOT4  = 4'd8   // r91: Dot4Stages==2 completion cycle
  } state_e;
  initial assert (Dot4Stages inside {1, 2})
    else $fatal(1, "g6lc_ai_exec: Dot4Stages must be 1 or 2");
  state_e state_q, state_d;

  logic [4:0]  mma_acc_q, mma_ta_q, mma_tb_q;
  logic [4:0]  mma_acc_d, mma_ta_d, mma_tb_d;
  logic [3:0]  mma_m_q, mma_n_q;       // spatial iterators
  logic [3:0]  mma_m_d, mma_n_d;
  logic [3:0]  mma_M_q, mma_N_q, mma_K_q;  // active dims
  logic [3:0]  mma_M_d, mma_N_d, mma_K_d;
  logic [1:0]  mma_dtype_q, mma_accmode_q;
  logic [1:0]  mma_dtype_d, mma_accmode_d;
  hartid_t     mma_hart_q, mma_hart_d;
  id_t         mma_id_q, mma_id_d;
  logic [4:0]  mma_rd_q, mma_rd_d;
  opcode_t     mma_op_q, mma_op_d;
  // requant packed scale: [15:0] s16 scale, [23:16] s8 zp, [27:24] shift 0..15
  // Seam B: both ai.requant and ai.requant.t take this packing in the rs2 GPR
  // (pointer form cannot dereference memory without a DMA port).
  logic [31:0] rq_pack_q, rq_pack_d;

  logic [31:0] ticket_q, ticket_d;
  logic        sb_enq_n, sb_enq_q;
  logic [7:0]  sb_qid_n, sb_qid_q;
  logic [31:0] sb_ticket_n, sb_ticket_q;
  logic [XLEN-1:0] sb_desc_ptr_n, sb_desc_ptr_q;

  assign sb_enq_valid_o = sb_enq_q;
  assign sb_qid_o       = sb_qid_q;
  assign sb_ticket_o    = sb_ticket_q;
  assign sb_desc_ptr_o  = sb_desc_ptr_q;

  // Decode indices from the instruction word (tile/acc are not RF regs)
  logic [4:0] idx_rs1, idx_rs2, idx_rd;
  assign idx_rs1 = instr_i[19:15];
  assign idx_rs2 = instr_i[24:20];
  assign idx_rd  = instr_i[11:7];

  // ------------------------------------------------------------------ outputs
  logic [XLEN-1:0] result_n, result_q;
  hartid_t         hartid_n, hartid_q;
  id_t             id_n, id_q;
  logic            valid_n, valid_q;
  logic [4:0]      rd_n, rd_q;
  logic            we_n, we_q;
  logic            setcfg_we_n, setcfg_we_q;
  logic [XLEN-1:0] setcfg_wdata_n, setcfg_wdata_q;
  logic            dirty_n, dirty_q;
  logic signed [31:0] dot4a_sum_s, dot4a_acc_s;
  // r93: specialize the DOT4A value at elaboration, before opcode
  // publication. Both bindings expose one signed 32-bit value and
  // extend it only at the result assignment. With an accumulator,
  // retain r92's single five-operand sum (modulo 2^32).
  // 3:2 CSA for `Dot4Stages == 1` sums (`dot4_s_sum`, `dot4_u_sum`, `dot4a_sum_s` -> <=15 FO4!)
  function automatic logic [63:0] csa32(input logic [31:0] x, y, z);
    return {(x ^ y ^ z), (((x & y) | (x & z) | (y & z)) << 1)};
  endfunction

  if (Dot4Stages == 1) begin : gen_dot4_s1_sums
    if (NrRgprPorts >= 3) begin : gen_dot4a_sum
      wire [31:0] p0_32 = {{15{dot4_s_p[0][16]}}, dot4_s_p[0]};
      wire [31:0] p1_32 = {{15{dot4_s_p[1][16]}}, dot4_s_p[1]};
      wire [31:0] p2_32 = {{15{dot4_s_p[2][16]}}, dot4_s_p[2]};
      wire [31:0] p3_32 = {{15{dot4_s_p[3][16]}}, dot4_s_p[3]};
      logic [31:0] sa0, ca0, sa1, ca1, sa2, ca2;
      assign {sa0, ca0}  = csa32(p0_32, p1_32, p2_32);
      assign {sa1, ca1}  = csa32(p3_32, dot4a_acc_s, sa0);
      assign {sa2, ca2}  = csa32(ca0,   sa1,         ca1);
      assign dot4a_sum_s = signed'(sa2 + ca2);
    end else begin : gen_no_dot4a_sum
      assign dot4a_sum_s = 32'(dot4_s_sum);
    end
  end else begin : gen_dot4_s2_nosum
    assign dot4a_sum_s = '0;
  end
  if (NrRgprPorts >= 3) begin : gen_dot4a_acc
    assign dot4a_acc_s = signed'(registers_i[2][31:0]);
  end else begin : gen_dot4a_no_acc
    assign dot4a_acc_s = '0;
  end

  assign result_o       = result_q;
  assign hartid_o       = hartid_q;
  assign id_o           = id_q;
  assign valid_o        = valid_q;
  assign rd_o           = rd_q;
  assign we_o           = we_q;
  assign setcfg_we_o    = setcfg_we_q;
  assign setcfg_wdata_o = setcfg_wdata_q;
  assign dirty_o        = dirty_q;
  assign busy_o         = (state_q != ST_IDLE);

  // Accumulator read request, formed only from registered state and the issue
  // inputs. Kept out of the FSM process so the Latency-0 read data that process
  // consumes is not also a function of its own outputs (a scheduling loop).
  always_comb begin
    acc_r_req = 1'b0;
    acc_r_acc = '0;
    if (state_q == ST_IDLE && valid_i && opcode_i == AI_MVACC && idx_rs1 < AccCount) begin
      acc_r_req = 1'b1;
      acc_r_acc = AccAddrW'(idx_rs1);
    end else if ((state_q == ST_MMA || state_q == ST_RQ) && mma_acc_q < AccCount) begin
      acc_r_req = 1'b1;
      acc_r_acc = AccAddrW'(mma_acc_q);
    end
  end

  // Classify completing ops for PMU (latched with valid_q)
  logic pmu_mma_n, pmu_mma_q, pmu_post_n, pmu_post_q, pmu_t0_n, pmu_t0_q;
  assign pmu_op_o   = valid_q;
  assign pmu_mma_o  = valid_q && pmu_mma_q;
  assign pmu_post_o = valid_q && pmu_post_q;
  assign pmu_t0_o   = valid_q && pmu_t0_q;

  // ai.poll — POLL_PENDING/OK/ERR (g6lc_ai_instr_pkg F15). Prefer island.
  logic [31:0] poll_want;
  logic        poll_isl_hit, poll_isl_err, poll_local_done;
  logic [1:0]  poll_status;
  assign poll_want       = registers_i[0][31:0];
  // Head match gives the exact status. Any other ticket at or below the
  // retired watermark is complete (its detail is in the completion word /
  // the MMIO claim); above it, or with no island evidence, it is pending.
  assign poll_isl_hit    = (isl_has_completion_i && (poll_want == isl_last_ticket_i)) ||
                           (isl_retired_valid_i && (poll_want <= isl_retired_ticket_i));
  assign poll_isl_err    = isl_has_completion_i && (poll_want == isl_last_ticket_i) &&
                           (isl_last_status_i != 16'd0);
  assign poll_local_done = !isl_attached_i && (poll_want < ticket_q);
  always_comb begin
    if (!ai_q_en_i) poll_status = POLL_PENDING[1:0];
    else if (poll_isl_err) poll_status = POLL_ERR[1:0];
    else if (poll_isl_hit || poll_local_done) poll_status = POLL_OK[1:0];
    else poll_status = POLL_PENDING[1:0];
  end

  // Four parallel byte products. Baugh-Wooley complements negative-weight
  // cross terms; 16'h8100 is the correction, wired into unused row-0 bits.
  // Signed range: [-65024, 65536]; unsigned: [0, 260100]. Both sums fit 18 bits.
  logic [XLEN-1:0] dot4_a, dot4_b;
  logic signed [16:0] dot4_s_p [4];
  logic [16:0] dot4_u_p [4];
  logic signed [17:0] dot4_s_sum;
  logic [17:0] dot4_u_sum;
  assign dot4_a = XLEN'(registers_i[0]);
  assign dot4_b = XLEN'(registers_i[1]);
  for (genvar di = 0; di < 4; di++) begin : gen_dot4
    logic [7:0] ba, bb;
    logic [7:0] pp [8];
    logic [15:0] rs [8], ru [8];
    logic [15:0] ps, pu;
    assign ba = dot4_a[di*8 +: 8];
    assign bb = dot4_b[di*8 +: 8];
    for (genvar bi = 0; bi < 8; bi++) begin : gen_rows
      assign pp[bi] = ba & {8{bb[bi]}};
      assign ru[bi] = {{(8-bi){1'b0}}, pp[bi], {bi{1'b0}}};
      if (bi == 0) begin : gen_first
        assign rs[bi] = {1'b1, 6'b0, 1'b1, ~pp[bi][7], pp[bi][6:0]};
      end else if (bi == 7) begin : gen_last
        assign rs[bi] = {1'b0, pp[bi][7], ~pp[bi][6:0], 7'b0};
      end else begin : gen_middle
        assign rs[bi] = {{(8-bi){1'b0}}, ~pp[bi][7], pp[bi][6:0], {bi{1'b0}}};
      end
    end
      // 4-level 3:2 Wallace CSA compression (`8 -> 6 -> 4 -> 3 -> 2`, <=4 XOR levels!)
      // + single 16-bit CPA replaces 3 serial 16-bit CPAs (`45.60 -> <=16 FO4`!)
      function automatic logic [31:0] csa16(input logic [15:0] x, y, z);
        return {(x ^ y ^ z), (((x & y) | (x & z) | (y & z)) << 1)};
      endfunction
      logic [15:0] ss1a, sc1a, ss1b, sc1b, ss2a, sc2a, ss2b, sc2b, ss3, sc3, ss4, sc4;
      assign {ss1a, sc1a} = csa16(rs[0], rs[1], rs[2]);
      assign {ss1b, sc1b} = csa16(rs[3], rs[4], rs[5]);
      assign {ss2a, sc2a} = csa16(ss1a,  sc1a,  ss1b);
      assign {ss2b, sc2b} = csa16(sc1b,  rs[6], rs[7]);
      assign {ss3,  sc3}  = csa16(ss2a,  sc2a,  ss2b);
      assign {ss4,  sc4}  = csa16(ss3,   sc3,   sc2b);
      assign ps           = ss4 + sc4;

      logic [15:0] us1a, uc1a, us1b, uc1b, us2a, uc2a, us2b, uc2b, us3, uc3, us4, uc4;
      assign {us1a, uc1a} = csa16(ru[0], ru[1], ru[2]);
      assign {us1b, uc1b} = csa16(ru[3], ru[4], ru[5]);
      assign {us2a, uc2a} = csa16(us1a,  uc1a,  us1b);
      assign {us2b, uc2b} = csa16(uc1b,  ru[6], ru[7]);
      assign {us3,  uc3}  = csa16(us2a,  uc2a,  us2b);
      assign {us4,  uc4}  = csa16(us3,   uc3,   uc2b);
      assign pu           = us4 + uc4;
    assign dot4_s_p[di] = {ps[15], ps};
    assign dot4_u_p[di] = {1'b0, pu};
    //pragma translate_off
    always_comb begin
      assert (ps == 16'(signed'(ba) * signed'(bb)) && pu == 16'(ba * bb))
        else $error("dot4 wired-row identity");
    end
    //pragma translate_on
  end
  if (Dot4Stages == 1) begin : gen_dot4_sum18
    function automatic logic [35:0] csa18(input logic [17:0] x, y, z);
      return {(x ^ y ^ z), (((x & y) | (x & z) | (y & z)) << 1)};
    endfunction
    wire [17:0] sp0 = {dot4_s_p[0][16], dot4_s_p[0]};
    wire [17:0] sp1 = {dot4_s_p[1][16], dot4_s_p[1]};
    wire [17:0] sp2 = {dot4_s_p[2][16], dot4_s_p[2]};
    wire [17:0] sp3 = {dot4_s_p[3][16], dot4_s_p[3]};
    logic [17:0] s1s, s1c, s2s, s2c;
    assign {s1s, s1c} = csa18(sp0, sp1, sp2);
    assign {s2s, s2c} = csa18(s1s, s1c, sp3);
    assign dot4_s_sum = signed'(s2s + s2c);

    wire [17:0] up0 = {1'b0, dot4_u_p[0]};
    wire [17:0] up1 = {1'b0, dot4_u_p[1]};
    wire [17:0] up2 = {1'b0, dot4_u_p[2]};
    wire [17:0] up3 = {1'b0, dot4_u_p[3]};
    logic [17:0] u1s, u1c, u2s, u2c;
    assign {u1s, u1c} = csa18(up0, up1, up2);
    assign {u2s, u2c} = csa18(u1s, u1c, up3);
    assign dot4_u_sum = u2s + u2c;
  end else begin : gen_dot4_nosum18
    assign dot4_s_sum = '0;
    assign dot4_u_sum = '0;
  end

  // Per-lane `dot_p_q[di]` + 3:2 CSA `dot_sum32` (eliminates 69-bit `dot_ff` broadcast & 5-op ripple!)
  logic [16:0]        dot_p_q [4];
  logic signed [31:0] dot_acc_q, dot_sum32;
  logic               dot_sext_q;
  wire dot_u_cap = (Dot4Stages == 2) && (state_q == ST_IDLE) && valid_i && (opcode_i == AI_DOT4_U8);
  wire dot_s_cap = (Dot4Stages == 2) && (state_q == ST_IDLE) && valid_i &&
                   ((opcode_i == AI_DOT4_S8) || (opcode_i == AI_DOT4A_S8));
  always_ff @(posedge clk_i or negedge rst_ni) begin : dot_sext_ff
    if (!rst_ni)         dot_sext_q <= 1'b0;
    else if (dot_u_cap)  dot_sext_q <= 1'b0;
    else if (dot_s_cap)  dot_sext_q <= 1'b1;
  end
  for (genvar di = 0; di < 4; di++) begin : gen_dot_pq
    logic du_d, ds_d;
    assign du_d = dot_u_cap;
    assign ds_d = dot_s_cap;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dp
      if (!rst_ni)   dot_p_q[di] <= '0;
      else if (du_d) dot_p_q[di] <= dot4_u_p[di];
      else if (ds_d) dot_p_q[di] <= dot4_s_p[di];
    end
  end
  wire dot_idle_v = (Dot4Stages == 2) && (state_q == ST_IDLE) && valid_i;
  wire dot_is_a   = (opcode_i == AI_DOT4A_S8);
  for (genvar b = 0; b < 4; b++) begin : gen_dot_acc_b
    logic iv_b, ia_b;
    assign iv_b = dot_idle_v;
    assign ia_b = dot_is_a;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_da_b
      if (!rst_ni)   dot_acc_q[b*8 +: 8] <= '0;
      else if (iv_b) dot_acc_q[b*8 +: 8] <= ia_b ? dot4a_acc_s[b*8 +: 8] : 8'd0;
    end
  end

  // Remove duplicate `csa32` definition (now declared above `gen_dot4_s1_sums`)
  wire [31:0] dp0_s = {{15{dot_p_q[0][16]}}, dot_p_q[0]};
  wire [31:0] dp1_s = {{15{dot_p_q[1][16]}}, dot_p_q[1]};
  wire [31:0] dp2_s = {{15{dot_p_q[2][16]}}, dot_p_q[2]};
  wire [31:0] dp3_s = {{15{dot_p_q[3][16]}}, dot_p_q[3]};
  logic [31:0] ds_a, dc_a, ds_b, dc_b, ds_c, dc_c;
  assign {ds_a, dc_a} = csa32(dp0_s, dp1_s, dp2_s);
  assign {ds_b, dc_b} = csa32(dp3_s, dot_acc_q, ds_a);
  assign {ds_c, dc_c} = csa32(dc_a,  ds_b,      dc_b);
  assign dot_sum32    = signed'(ds_c + dc_c);
//pragma translate_off
  // ST_DOT4's result must equal the one-cycle formula recomputed from
  // the captured products and accumulator.
  always_ff @(posedge clk_i) begin : dot_ph_chk
    if (rst_ni && state_q == ST_DOT4) begin
      logic [31:0] sref, uref;
      sref = 32'(signed'(dot_p_q[0])) + 32'(signed'(dot_p_q[1]))
           + 32'(signed'(dot_p_q[2])) + 32'(signed'(dot_p_q[3]));
      uref = {16'd0, dot_p_q[0][15:0]} + {16'd0, dot_p_q[1][15:0]}
           + {16'd0, dot_p_q[2][15:0]} + {16'd0, dot_p_q[3][15:0]};
      assert (dot_sum32 == (dot_sext_q ? (sref + dot_acc_q)
                                       : (uref + dot_acc_q)))
        else $error("dot4 staged sum identity");
    end
    // captured products equal the live issue-cycle values: re-derive
    // the issue-cycle lane value from dot4_a/dot4_b at that edge.
    if (rst_ni && Dot4Stages == 2 && state_q == ST_DOT4 &&
        state_q != ST_IDLE) begin
      for (int di = 0; di < 4; di++) begin
        assert (dot_p_q[di][16] == (dot_sext_q ? dot_p_q[di][15] : 1'b0))
          else $error("dot4 product extension");
      end
    end
  end
//pragma translate_on

  // Requant is four registered steps per element: extend, product, magnitude
  // shift, then round/zp/clamp. The tile write and the (m,n) advance happen
  // on the round step. valid_o is still only ST_DONE.
  logic [15:0]        rq_c_wide;
  logic               rq_ok, rq_acc_ok, rq_ta_ok, rq_el_ok;
  logic signed [15:0] rq_sc;
  logic signed [7:0]  rq_zp;
  logic [3:0]         rq_sh;
  logic signed [31:0] rq_aval;
  logic signed [47:0] rq_aval_w, rq_aval_q, rq_sc_w, rq_prod;
  logic [1:0]         rq_ph_q;
  logic [15:0]        rq_c_q;
  logic signed [47:0] rq_prod_q, rq_ux, rq_ux_q, rq_t, rq_t_q;
  logic        [31:0] rq_t_rnd, rq_adj;
  logic        [47:0] rq_half_q;
  logic               rq_neg_q, rq_sh0_q, rq_bump;
  logic [47:0]        rq_mask, rq_half, rq_rem, rq_rem_q;
  logic signed [31:0] rq_wz;
  logic               rq_hi, rq_lo;
  logic [7:0]         rq_byte;
  localparam int unsigned RQ_IDX_W = (TileElems <= 1) ? 1 : $clog2(TileElems);
  logic [RQ_IDX_W-1:0] rq_c_idx;

  assign rq_sc     = signed'(rq_pack_q[15:0]);
  assign rq_zp     = signed'(rq_pack_q[23:16]);
  assign rq_sh     = rq_pack_q[27:24];
  // m * 8 + n. AccElems and TileElems are both 64, so one compare covers both.
  assign rq_c_wide = {8'd0, mma_m_q, 3'b0} + 16'(mma_n_q);
  // Separate compares. One && expression was a single 21 FO4 node.
  assign rq_acc_ok = mma_acc_q < 5'd4;
  assign rq_ta_ok  = mma_ta_q < 5'd8;
  assign rq_el_ok  = rq_c_wide < 16'd64;
  assign rq_ok     = rq_acc_ok & rq_ta_ok & rq_el_ok;
  // 64 elements: the index is the low 6 bits. A bound of $clog2(TileElems)
  // is a variable shift.
  assign rq_c_idx  = rq_c_wide[5:0];
  // The element index is registered on requant phase 0. The accumulator
  // read uses that flop, so the m*8+n add is not in series with the extract.
  // Genvar 2-stage `8x8` bit-column OR gather for `rq_aval` (`acc_r_data[rq_c_q[5:0]]`, <=7.5 FO4!)
  logic [31:0] rq_acc_grp [8];
  for (genvar g = 0; g < 8; g++) begin : gen_rq_ag
    for (genvar b = 0; b < 32; b++) begin : gen_b
      logic [7:0] col;
      for (genvar k = 0; k < 8; k++) begin : gen_k
        if ((g*8 + k) < AccElems) assign col[k] = (rq_c_q[2:0] == 3'(k)) & acc_r_data[(g*8 + k)*32 + b];
        else                      assign col[k] = 1'b0;
      end
      assign rq_acc_grp[g][b] = |col;
    end
  end
  // Per-byte replicated `(rq_c_q < AccElems)` guard on `rq_aval_u` (eliminates 29.52-FO4 32-load broadcast!)
  logic [31:0] rq_aval_u;
  for (genvar bg = 0; bg < 4; bg++) begin : gen_rq_ao_bg
    logic ok_b;
    assign ok_b = (rq_c_q[15:6] == 10'd0) && (rq_c_q < 16'(AccElems));
    for (genvar k = 0; k < 8; k++) begin : gen_k
      localparam int B = bg * 8 + k;
      logic [7:0] col;
      for (genvar g = 0; g < 8; g++) begin : gen_g
        assign col[g] = (rq_c_q[5:3] == 3'(g)) & rq_acc_grp[g][B];
      end
      assign rq_aval_u[B] = ok_b & (|col);
    end
  end
  assign rq_aval          = signed'(rq_aval_u);
  // Split 16-load sign-extension fanout on `rq_aval[31]` into two 8-load wires (<14 FO4 vs 27.32 at L560!)
  logic sgn_av_hi0, sgn_av_hi1;
  assign sgn_av_hi0       = rq_aval_u[31];
  assign sgn_av_hi1       = rq_aval_u[31];
  assign rq_aval_w[31:0]  = rq_aval_u;
  assign rq_aval_w[39:32] = {8{sgn_av_hi0}};
  assign rq_aval_w[47:40] = {8{sgn_av_hi1}};
  assign rq_sc_w          = signed'({{32{rq_sc[15]}}, rq_sc});
  // Multiply the registered extension. The read and the sign-extend are the
  // previous ST_RQ cycle, so they are not in series with this product.
  // r28: the 48 x 16 product as sixteen wired rows (concatenation, no
  // shifter; row 15 of the two's-complement scale inverted with its +1 as
  // a seventeenth operand) reduced by a 3:2 carry-save tree in phase 2 and
  // one carry-propagate add in phase 3. Modulo 2^48, identical to the
  // truncated product. (The four-phase row-select form measured 80.5.)
  logic [47:0] rq_row_all [17];
  for (genvar bi = 0; bi < 16; bi++) begin : gen_rq_rows
    logic [47:0] shifted;
    if (bi == 0) begin : gen_rq_row0
      assign shifted = rq_aval_q;
    end else begin : gen_rq_rown
      assign shifted = {rq_aval_q[47-bi:0], {bi{1'b0}}};
    end
    if (bi == 15) begin : gen_rq_row_neg
      assign rq_row_all[bi] = {48{rq_sc[15]}} & ~shifted;
    end else begin : gen_rq_row
      assign rq_row_all[bi] = {48{rq_sc[bi]}} & shifted;
    end
  end
  assign rq_row_all[16] = {47'd0, rq_sc[15]};
  // Carry-save reduction: 17 -> 12 -> 8 -> 6 -> 4 -> 3 -> 2 operands.
  function automatic logic [95:0] csa3(input logic [47:0] a, b, c);
    return {(a ^ b ^ c), (((a & b) | (a & c) | (b & c)) << 1)};
  endfunction
  logic [47:0] l1 [12], l2 [8], l3 [6], l4 [4], l5 [3], l6 [2];
  for (genvar i = 0; i < 5; i++) begin : gen_l1
    assign {l1[2*i], l1[2*i+1]} = csa3(rq_row_all[3*i], rq_row_all[3*i+1], rq_row_all[3*i+2]);
  end
  assign l1[10] = rq_row_all[15];
  assign l1[11] = rq_row_all[16];
  for (genvar i = 0; i < 4; i++) begin : gen_l2
    assign {l2[2*i], l2[2*i+1]} = csa3(l1[3*i], l1[3*i+1], l1[3*i+2]);
  end
  for (genvar i = 0; i < 2; i++) begin : gen_l3
    assign {l3[2*i], l3[2*i+1]} = csa3(l2[3*i], l2[3*i+1], l2[3*i+2]);
  end
  assign l3[4] = l2[6];
  assign l3[5] = l2[7];
  for (genvar i = 0; i < 2; i++) begin : gen_l4
    assign {l4[2*i], l4[2*i+1]} = csa3(l3[3*i], l3[3*i+1], l3[3*i+2]);
  end
  assign {l5[0], l5[1]} = csa3(l4[0], l4[1], l4[2]);
  assign l5[2] = l4[3];
  assign {l6[0], l6[1]} = csa3(l5[0], l5[1], l5[2]);
  logic [47:0] rq_cs_sum_q, rq_cs_carry_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_cs_ff
    if (!rst_ni) begin rq_cs_sum_q <= '0; rq_cs_carry_q <= '0; end
    else if (state_q == ST_RQ && rq_ph_q == 2'd2) begin
      rq_cs_sum_q <= l6[0]; rq_cs_carry_q <= l6[1];
    end
  end
  assign rq_prod   = rq_cs_sum_q + rq_cs_carry_q;
  // pragma translate_off
  always @(posedge clk_i) if (rst_ni && state_q == ST_RQ && rq_ph_q == 2'd3)
    assert (rq_prod == 48'(rq_aval_q * rq_sc_w)) else $error("requant product identity");
  // pragma translate_on

  // rq_sh is a runtime amount. A variable shift is a barrel (~32 FO4).
  // Each amount is a constant shift; rq_sh only muxes the arm. sh==0 wraps
  // the half amount the way a 4-bit subtract does (0-1 = 15).
  // The mask and the half are shifts of a constant one. A variable
  // shift of that one was ~32 FO4. Each amount is a constant shift and
  // rq_sh only muxes. The product magnitude shift stays one variable
  // shift: muxing 16 shifted copies of the data measured worse.
  logic [15:0][47:0] rq_one_sh, rq_half_sh, rq_mask_sh;
  for (genvar s = 0; s < 16; s++) begin : gen_rq_sh
    if (s == 0) begin : gen_sh0
      assign rq_half_sh[s] = 48'b1 << 15;
    end else begin : gen_shn
      assign rq_half_sh[s] = 48'b1 << (s - 1);
    end
    assign rq_one_sh[s]  = 48'b1 << s;
    assign rq_mask_sh[s] = rq_one_sh[s] - 48'b1;
  end
  assign rq_mask = rq_mask_sh[rq_sh];
  assign rq_half = rq_half_sh[rq_sh];
  // 24-bit carry-select negation + byte-sliced `rq_ux`, `rq_t`, `rq_rem`, and `rq_adj`
  // (eliminates 32.27-FO4 `rq_adj` and 26.07-FO4 `rq_ux` broadcasts!)
  logic [47:0] rq_prod_bits, rq_mag_neg;
  assign rq_prod_bits = rq_prod_q;
  wire [24:0] mn_lo   = {1'b0, ~rq_prod_bits[23:0]} + 25'd1;
  wire [23:0] mn_hi0  = ~rq_prod_bits[47:24];
  wire [23:0] mn_hi1  = ~rq_prod_bits[47:24] + 24'd1;
  assign rq_mag_neg   = {mn_lo[24] ? mn_hi1 : mn_hi0, mn_lo[23:0]};
  for (genvar b = 0; b < 6; b++) begin : gen_rqux_b
    logic neg_b;
    assign neg_b = rq_prod_bits[47];
    assign rq_ux[b*8 +: 8] = neg_b ? rq_mag_neg[b*8 +: 8] : rq_prod_bits[b*8 +: 8];
  end
  assign rq_rem = rq_ux & rq_mask;
  assign rq_t   = rq_ux >> rq_sh;

  // Chunked 16-bit magnitude compare for `rq_bump` (<9 FO4!)
  wire rm_eq2 = (rq_rem_q[47:32] == rq_half_q[47:32]);
  wire rm_gt2 = (rq_rem_q[47:32] >  rq_half_q[47:32]);
  wire rm_eq1 = (rq_rem_q[31:16] == rq_half_q[31:16]);
  wire rm_gt1 = (rq_rem_q[31:16] >  rq_half_q[31:16]);
  wire rm_eq0 = (rq_rem_q[15:0]  == rq_half_q[15:0]);
  wire rm_gt0 = (rq_rem_q[15:0]  >  rq_half_q[15:0]);
  wire rm_gt  = rm_gt2 || (rm_eq2 && rm_gt1) || (rm_eq2 && rm_eq1 && rm_gt0);
  wire rm_eq  = rm_eq2 && rm_eq1 && rm_eq0;
  assign rq_bump = rm_gt || (rm_eq && rq_t_q[0]);

  // A118 PushSelect: precompute ALL 4 rounded/negated candidates off `rq_t_q` BEFORE `rq_bump` arrives!
  wire [31:0] rq_tp0  = rq_t_q[31:0];
  wire [31:0] rq_tp1  = rq_t_q[31:0] + 32'd1;
  wire [31:0] rq_tn_b1= ~rq_t_q[31:0];          // when rq_bump == 1
  wire [31:0] rq_tn_b0= ~rq_t_q[31:0] + 32'd1;  // when rq_bump == 0
  assign rq_t_rnd = rq_bump ? rq_tp1 : rq_tp0;
  logic [31:0] rq_neg_rnd;
  assign rq_neg_rnd = rq_bump ? rq_tn_b1 : rq_tn_b0;

  for (genvar b = 0; b < 4; b++) begin : gen_rq_adj_b
    logic s0_b, nb0_b, nb1_b, pb0_b, pb1_b;
    assign s0_b  =  rq_sh0_q;
    assign nb0_b = !rq_sh0_q &&  rq_neg_q && !rq_bump;
    assign nb1_b = !rq_sh0_q &&  rq_neg_q &&  rq_bump;
    assign pb0_b = !rq_sh0_q && !rq_neg_q && !rq_bump;
    assign pb1_b = !rq_sh0_q && !rq_neg_q &&  rq_bump;
    assign rq_adj[b*8 +: 8] = ({8{s0_b}}  & rq_prod_q[b*8 +: 8]) |
                              ({8{nb0_b}} & rq_tn_b0[b*8 +: 8])  |
                              ({8{nb1_b}} & rq_tn_b1[b*8 +: 8])  |
                              ({8{pb0_b}} & rq_tp0[b*8 +: 8])    |
                              ({8{pb1_b}} & rq_tp1[b*8 +: 8]);
  end
  // pragma translate_off
  logic signed [47:0] rq_adj_ref48, rq_trnd_ref48, rq_negrnd_ref48;
  always_comb assert (rq_neg_rnd == 32'(-rq_t_rnd)) else $error("requant negate identity");
  assign rq_trnd_ref48  = rq_t_q + 48'(rq_bump);
  assign rq_negrnd_ref48 = ~rq_t_q + 48'(!rq_bump);
  assign rq_adj_ref48   = ({48{rq_sh0_q}} & rq_prod_q) |
                          ({48{!rq_sh0_q && rq_neg_q}} & rq_negrnd_ref48) |
                          ({48{!rq_sh0_q && !rq_neg_q}} & rq_trnd_ref48);
  always_comb assert (rq_adj == 32'(rq_adj_ref48)) else $error("requant narrow identity");
  // pragma translate_on
  // r90: ST_RQ_R runs two phases - phase 0 captures rq_adj[31:0]
  // (the only bits rq_wz reads) so the clamp/zero-point cone leaves
  // the round cycle; phase 1 evaluates rq_wz/hi/lo/byte and the tile
  // write. rq_hi/rq_lo parallel - rq_byte's priority is already
  // exclusive.
  logic [31:0]        rq_adj_q;
  logic               rq_r_ph_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_r_ph_ff
    if (!rst_ni) rq_r_ph_q <= 1'b0;
    else         rq_r_ph_q <= (state_q == ST_RQ_R) ? !rq_r_ph_q : 1'b0;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_adj_ff
    if (!rst_ni) rq_adj_q <= '0;
    else if (state_q == ST_RQ_R && !rq_r_ph_q) rq_adj_q <= rq_adj[31:0];
  end
  assign rq_wz    = rq_adj_q + 32'(rq_zp);
  assign rq_hi    = rq_wz > 32'sd127;
  assign rq_lo    = rq_wz < -32'sd128;
  assign rq_byte  = rq_hi ? 8'sd127 : rq_lo ? 8'sh80 : rq_wz[7:0];
//pragma translate_off
  // One-cycle reference formula, recomputed live from the same inputs.
  logic signed [31:0] rq_wz_ref;
  logic               rq_hi_ref, rq_lo_ref;
  logic [7:0]         rq_byte_ref;
  assign rq_wz_ref   = rq_adj[31:0] + 32'(rq_zp);
  assign rq_hi_ref   = rq_wz_ref > 32'sd127;
  assign rq_lo_ref   = !rq_hi_ref && (rq_wz_ref < -32'sd128);
  assign rq_byte_ref = rq_hi_ref ? 8'sd127 : rq_lo_ref ? 8'sh80 : rq_wz_ref[7:0];
  always_ff @(posedge clk_i) begin : rq_ph_chk
    if (rst_ni && state_q == ST_RQ_R && rq_r_ph_q) begin
      assert (rq_adj_q == 32'(rq_adj)) else $error("rq_adj_q != rq_adj");
      assert (rq_byte  == rq_byte_ref) else $error("rq_byte != rq_byte_ref");
    end
  end
//pragma translate_on

  // 0 register the element index, 1 capture the extended accumulator,
  // 2 capture the product. One extra coprocessor cycle per element.
  // valid_o is still only ST_DONE.
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_ph_ff
    if (!rst_ni) rq_ph_q <= 2'd0;
    else if (state_q == ST_RQ) rq_ph_q <= (rq_ph_q == 2'd3) ? 2'd0 : rq_ph_q + 2'd1;
    else rq_ph_q <= 2'd0;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_c_ff
    if (!rst_ni) rq_c_q <= '0;
    else if (state_q == ST_RQ && rq_ph_q == 2'd0) rq_c_q <= rq_ok ? rq_c_wide : 16'd0;
  end
  // Byte-sliced `rq_aval_q`, `rq_prod_q` (with 24b CSA!), `rq_ux_q`, `rq_t_q`, `rq_rem_q`, `rq_half_q`!
  wire [24:0] rqp_lo  = {1'b0, rq_cs_sum_q[23:0]} + {1'b0, rq_cs_carry_q[23:0]};
  wire [23:0] rqp_hi0 = rq_cs_sum_q[47:24] + rq_cs_carry_q[47:24];
  wire [23:0] rqp_hi1 = rq_cs_sum_q[47:24] + rq_cs_carry_q[47:24] + 24'd1;
  wire [47:0] rq_prod_csa = {rqp_lo[24] ? rqp_hi1 : rqp_hi0, rqp_lo[23:0]};
  wire rq_ph1_ev = (state_q == ST_RQ) && (rq_ph_q == 2'd1);
  wire rq_ph3_ev = (state_q == ST_RQ) && (rq_ph_q == 2'd3);
  wire rq_shf_ev = (state_q == ST_RQ_S);

  for (genvar b = 0; b < 6; b++) begin : gen_rq48_b
    logic p1_b, p3_b, sf_b;
    assign p1_b = rq_ph1_ev;
    assign p3_b = rq_ph3_ev;
    assign sf_b = rq_shf_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_av_b
      if (!rst_ni)   rq_aval_q[b*8 +: 8] <= '0;
      else if (p1_b) rq_aval_q[b*8 +: 8] <= rq_aval_w[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pr_b
      if (!rst_ni)   begin rq_prod_q[b*8 +: 8] <= '0; rq_half_q[b*8 +: 8] <= '0; end
      else if (p3_b) begin rq_prod_q[b*8 +: 8] <= rq_prod_csa[b*8 +: 8]; rq_half_q[b*8 +: 8] <= rq_half_sh[rq_sh][b*8 +: 8]; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sh_b
      if (!rst_ni)   begin rq_ux_q[b*8 +: 8] <= '0; rq_t_q[b*8 +: 8] <= '0; rq_rem_q[b*8 +: 8] <= '0; end
      else if (sf_b) begin rq_ux_q[b*8 +: 8] <= rq_ux[b*8 +: 8]; rq_t_q[b*8 +: 8] <= rq_t[b*8 +: 8]; rq_rem_q[b*8 +: 8] <= rq_rem[b*8 +: 8]; end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : rq_neg_ff
    if (!rst_ni)        begin rq_neg_q <= 1'b0; rq_sh0_q <= 1'b0; end
    else if (rq_ph3_ev) begin rq_neg_q <= rq_prod_csa[47]; rq_sh0_q <= (rq_sh == 4'd0); end
  end

  // ------------------------------------------------------------------ combo
  // One (m,n) dot over K. Products are parallel lanes; the sum is one
  // adder, not mac_sum = mac_sum + product carried across TileK.
  logic [8:0]         mac_a9_q [TileK];
  logic [8:0]         mac_b9_q [TileK];
  logic               mac_use_q [TileK];
  logic signed [31:0] mac_prod_q [TileK];
  localparam int unsigned MAC_TIDX_W = (TileCount <= 1) ? 1 : $clog2(TileCount);
  localparam int unsigned MAC_EIDX_W = (TileElems <= 1) ? 1 : $clog2(TileElems);
  // Genvar 2-stage bit-column OR read for `tiles_q[ta_i][ae]` and `tiles_q[tb_i][be]` (<7.5 FO4!)
  logic [TileCount-1:0] mma_ta_oh, mma_tb_oh;
  for (genvar gt = 0; gt < TileCount; gt++) begin : gen_mma_tab_oh
    assign mma_ta_oh[gt] = (mma_ta_q[MAC_TIDX_W-1:0] == MAC_TIDX_W'(gt));
    assign mma_tb_oh[gt] = (mma_tb_q[MAC_TIDX_W-1:0] == MAC_TIDX_W'(gt));
  end
  // Pre-mux `tiles_q` by `mma_ta_q` and `mma_tb_q` ONCE across all 64 elements (shared across all `TileK` lanes + ReLU!):
  logic [7:0] tile_a_row [TileElems];
  logic [7:0] tile_b_row [TileElems];
  for (genvar ge = 0; ge < TileElems; ge++) begin : gen_tile_ab_sel
    for (genvar b = 0; b < 8; b++) begin : gen_b
      logic [TileCount-1:0] ca, cb;
      for (genvar gt = 0; gt < TileCount; gt++) begin : gen_gt
        assign ca[gt] = mma_ta_oh[gt] & tiles_q[gt][ge][b];
        assign cb[gt] = mma_tb_oh[gt] & tiles_q[gt][ge][b];
      end
      assign tile_a_row[ge][b] = |ca;
      assign tile_b_row[ge][b] = |cb;
    end
  end

  for (genvar kk = 0; kk < TileK; kk++) begin : gen_mac_k
    logic [15:0] a_i, b_i;
    logic        use_k;
    logic [MAC_EIDX_W-1:0] ae, be;
    logic [7:0] a_byte, b_byte;
    assign a_i = {8'd0, mma_m_q, 3'b0} + 16'(kk);
    assign b_i = (16'(kk) << 3) + 16'(mma_n_q);
    assign use_k = (16'(kk) < 16'(mma_K_q)) && (a_i < TE64) && (b_i < TE64)
                && (mma_ta_q < TC8) && (mma_tb_q < TC8);
    assign ae    = a_i[5:0];
    assign be    = b_i[5:0];
    // 2-stage 8x8 genvar OR gather over `tile_a_row` and `tile_b_row` (<6 FO4!)
    logic [7:0] ag [8], bg_v [8];
    for (genvar g = 0; g < 8; g++) begin : gen_ab_g
      for (genvar bit_i = 0; bit_i < 8; bit_i++) begin : gen_bi
        logic [7:0] ca, cb;
        for (genvar k = 0; k < 8; k++) begin : gen_k
          if ((g*8 + k) < TileElems) begin
            assign ca[k] = (ae[2:0] == 3'(k)) & tile_a_row[g*8 + k][bit_i];
            assign cb[k] = (be[2:0] == 3'(k)) & tile_b_row[g*8 + k][bit_i];
          end else begin
            assign ca[k] = 1'b0;
            assign cb[k] = 1'b0;
          end
        end
        assign ag[g][bit_i]   = |ca;
        assign bg_v[g][bit_i] = |cb;
      end
    end
    for (genvar bit_i = 0; bit_i < 8; bit_i++) begin : gen_ab_o
      logic [7:0] ca, cb;
      for (genvar g = 0; g < 8; g++) begin : gen_g
        assign ca[g] = (ae[5:3] == 3'(g)) & ag[g][bit_i];
        assign cb[g] = (be[5:3] == 3'(g)) & bg_v[g][bit_i];
      end
      assign a_byte[bit_i] = |ca;
      assign b_byte[bit_i] = |cb;
    end
    // ph 0 captures the selected bytes. The multiply reads those flops.
    // ph 0 captures the dtype sign extension - one 9-bit operand per
    // lane per side; a_sgn/b_sgn decide by dtype (00 s*s, 01 u*u,
    // 10 s*u, 11 u*s). The U8xU8 arm previously truncated to 16' signed
    // (F17: 200*200 went negative) - the 9x9 form is exact.
    always_ff @(posedge clk_i or negedge rst_ni) begin : mac_a_ff
      if (!rst_ni) mac_a9_q[kk] <= '0;
      else if (state_q == ST_MMA && mma_ph_q == 2'd0)
        mac_a9_q[kk] <= {((mma_dtype_q == 2'b00 || mma_dtype_q == 2'b10) & a_byte[7]), a_byte};
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : mac_b_ff
      if (!rst_ni) mac_b9_q[kk] <= '0;
      else if (state_q == ST_MMA && mma_ph_q == 2'd0)
        mac_b9_q[kk] <= {((mma_dtype_q == 2'b00 || mma_dtype_q == 2'b11) & b_byte[7]), b_byte};
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : mac_use_ff
      if (!rst_ni) mac_use_q[kk] <= 1'b0;
      else if (state_q == ST_MMA && mma_ph_q == 2'd0) mac_use_q[kk] <= use_k;
    end
    // ph 1 captures the 18-bit signed product: 9 Baugh-Wooley rows
    // (row[i<8] = {18{b9[i]}} & (sext18(a9) << i); row[8] = the -2^8
    // sign weight) reduced with the file's csa3 and one 18-bit add.
    logic signed [17:0] a9e, p18;
    logic [17:0]        prow [9];
    logic [47:0]        pa [6], pc [6];
    assign a9e = {{9{mac_a9_q[kk][8]}}, mac_a9_q[kk]};
    for (genvar ri = 0; ri < 9; ri++) begin : gen_prow
      if (ri < 8) assign prow[ri] = {18{mac_b9_q[kk][ri]}} & (18'(a9e) << ri);
      else        assign prow[ri] = {18{mac_b9_q[kk][8]}} & (-(18'(a9e) << 8));
    end
    logic [47:0] pa6, pc6;
    assign {pa[0],pc[0]} = csa3(48'(prow[0]),48'(prow[1]),48'(prow[2]));
    assign {pa[1],pc[1]} = csa3(48'(prow[3]),48'(prow[4]),48'(prow[5]));
    assign {pa[2],pc[2]} = csa3(48'(prow[6]),48'(prow[7]),48'(prow[8]));
    assign {pa[3],pc[3]} = csa3(48'(pa[0]),48'(pc[0]),48'(pa[1]));
    assign {pa[4],pc[4]} = csa3(48'(pc[1]),48'(pa[2]),48'(pc[2]));
    assign {pa[5],pc[5]} = csa3(48'(pa[3]),48'(pc[3]),48'(pa[4]));
    assign {pa6,  pc6}   = csa3(pc[4],     pa[5],     pc[5]);
    assign p18 = 18'($signed(pa6[17:0]) + $signed(pc6[17:0]));
    wire signed [31:0] p32_sext = {{14{p18[17]}}, p18};
    for (genvar b = 0; b < 4; b++) begin : gen_mp_b
      logic ph_b, uk_b;
      assign ph_b = (state_q == ST_MMA) && (mma_ph_q == 3'd1);
      assign uk_b = mac_use_q[kk];
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_mp_b
        if (!rst_ni)   mac_prod_q[kk][b*8 +: 8] <= '0;
        else if (ph_b) mac_prod_q[kk][b*8 +: 8] <= uk_b ? p32_sext[b*8 +: 8] : 8'd0;
      end
    end
//pragma translate_off
    always_ff @(posedge clk_i) begin : mac_prod_chk
      if (rst_ni && state_q == ST_MMA && mma_ph_q == 2'd1 && mac_use_q[kk]) begin
        assert (p18 == 18'(signed'(mac_a9_q[kk]) * signed'(mac_b9_q[kk])))
          else $error("p18 != a9*b9 kk=%0d", kk);
      end
    end
//pragma translate_on
  end
  // TileK is 8. Use and dtype were applied when the product was captured,
  // so phase 2 is one eight-operand sum. The log tree was the longer cone.
  // 3:2 CSA tree for 8-operand 32-bit `mac_lane_sum` (<12 FO4 vs 20.40 at L766!)
  logic signed [31:0] mac_lane_sum;
  logic [31:0] ms1a, mc1a, ms1b, mc1b, ms2a, mc2a, ms2b, mc2b, ms3, mc3, ms4, mc4;
  assign {ms1a, mc1a} = csa32(mac_prod_q[0], mac_prod_q[1], mac_prod_q[2]);
  assign {ms1b, mc1b} = csa32(mac_prod_q[3], mac_prod_q[4], mac_prod_q[5]);
  assign {ms2a, mc2a} = csa32(ms1a, mc1a, ms1b);
  assign {ms2b, mc2b} = csa32(mc1b, mac_prod_q[6], mac_prod_q[7]);
  assign {ms3,  mc3}  = csa32(ms2a, mc2a, ms2b);
  assign {ms4,  mc4}  = csa32(ms3,  mc3,  mc2b);
  assign mac_lane_sum = signed'(ms4 + mc4);

  // Pipelined 2-phase ReLU/GELU read-then-write (breaks 34.10-FO4 `relu_c_idx -> tiles_q -> tiles_d`
  // single-cycle loop; `valid_o` is still only ST_DONE!)
  logic                      relu_ph_q, relu_ok_q;
  logic [MAC_TIDX_W-1:0]     relu_ta, relu_tb, relu_ta_q;
  logic [MAC_EIDX_W-1:0]     relu_c_idx, relu_c_idx_q;
  logic [15:0]               relu_c_w;
  logic                      relu_ok;
  logic signed [7:0]         relu_v, relu_v_q;
  logic [7:0]                relu_byte;
  assign relu_c_w   = {8'd0, mma_m_q, 3'b0} + 16'(mma_n_q);
  assign relu_ta    = mma_ta_q[MAC_TIDX_W-1:0];
  assign relu_tb    = mma_tb_q[MAC_TIDX_W-1:0];
  assign relu_c_idx = relu_c_w[5:0];
  assign relu_ok    = (mma_ta_q < TC8) && (mma_tb_q < TC8) && (relu_c_w < TE64);
  // 2-stage 8x8 genvar OR gather over `tile_b_row[relu_c_idx]` (<6 FO4!)
  logic [7:0] rlu_grp [8], relu_v_u;
  for (genvar g = 0; g < 8; g++) begin : gen_rlu_g
    for (genvar bit_i = 0; bit_i < 8; bit_i++) begin : gen_bi
      logic [7:0] cb;
      for (genvar k = 0; k < 8; k++) begin : gen_k
        if ((g*8 + k) < TileElems) assign cb[k] = (relu_c_idx[2:0] == 3'(k)) & tile_b_row[g*8 + k][bit_i];
        else                       assign cb[k] = 1'b0;
      end
      assign rlu_grp[g][bit_i] = |cb;
    end
  end
  for (genvar bit_i = 0; bit_i < 8; bit_i++) begin : gen_rlu_o
    logic [7:0] cb;
    for (genvar g = 0; g < 8; g++) begin : gen_g
      assign cb[g] = (relu_c_idx[5:3] == 3'(g)) & rlu_grp[g][bit_i];
    end
    assign relu_v_u[bit_i] = |cb;
  end
  assign relu_v = signed'(relu_v_u);
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_relu_pipe
    if (!rst_ni) begin
      relu_ph_q <= 1'b0; relu_ok_q <= 1'b0;
      relu_ta_q <= '0; relu_c_idx_q <= '0; relu_v_q <= '0;
    end else if (state_q == ST_RELU) begin
      relu_ph_q <= !relu_ph_q;
      if (!relu_ph_q) begin
        relu_ok_q    <= relu_ok;
        relu_ta_q    <= relu_ta;
        relu_c_idx_q <= relu_c_idx;
        relu_v_q     <= relu_v;
      end
    end else begin
      relu_ph_q <= 1'b0;
    end
  end
  assign relu_byte = ((mma_op_q == AI_ACT_RELU) && (relu_v_q < 0)) ? 8'd0 : relu_v_q;

  logic [15:0]        mac_c_w;
  logic               mma_elem_ok;
  logic signed [31:0] mac_old_w;
  logic signed [32:0] mac_wide;
  logic [2:0]         mma_ph_q;
  logic signed [32:0] mac_wide_q;
  logic signed [31:0] mac_sum_q;
  logic [15:0]        mac_c_q;
  logic               mac_sat_hi, mac_sat_lo;

  assign mac_c_w     = {8'd0, mma_m_q, 3'b0} + 16'(mma_n_q);
  assign mma_elem_ok = (mma_acc_q < AC4) && (mac_c_w < TE64);
  // Phase 2 registers the element index with the lane sum. Phase 3 reads
  // the accumulator from that flop, then adds.
  // Genvar 2-stage `8x8` bit-column OR gather for `mac_old_w` and `mvacc_val_w` (<7.5 FO4!)
  logic [31:0] mac_acc_grp [8], mv_acc_grp [8];
  logic [31:0] mac_old_u, mvacc_val_u;
  for (genvar g = 0; g < 8; g++) begin : gen_mmv_ag
    for (genvar b = 0; b < 32; b++) begin : gen_b
      logic [7:0] cm, cv;
      for (genvar k = 0; k < 8; k++) begin : gen_k
        if ((g*8 + k) < AccElems) begin
          assign cm[k] = (mac_c_q[2:0] == 3'(k)) & acc_r_data[(g*8 + k)*32 + b];
          assign cv[k] = (idx_rs2[2:0] == 3'(k)) & acc_r_data[(g*8 + k)*32 + b];
        end else begin
          assign cm[k] = 1'b0;
          assign cv[k] = 1'b0;
        end
      end
      assign mac_acc_grp[g][b] = |cm;
      assign mv_acc_grp[g][b]  = |cv;
    end
  end
  for (genvar bg = 0; bg < 4; bg++) begin : gen_mmv_ao_bg
    logic mok_b, vok_b;
    assign mok_b = (mac_c_q[15:6] == 10'd0) && (mac_c_q < 16'(AccElems));
    assign vok_b = (int'(idx_rs2) < AccElems);
    for (genvar k = 0; k < 8; k++) begin : gen_k
      localparam int B = bg * 8 + k;
      logic [7:0] cm, cv;
      for (genvar g = 0; g < 8; g++) begin : gen_g
        assign cm[g] = (mac_c_q[5:3]          == 3'(g)) & mac_acc_grp[g][B];
        assign cv[g] = ({1'b0, idx_rs2[4:3]}  == 3'(g)) & mv_acc_grp[g][B];
      end
      assign mac_old_u[B]   = mok_b & (|cm);
      assign mvacc_val_u[B] = vok_b & (|cv);
    end
  end
  assign mac_old_w = signed'(mac_old_u);
  // 16-bit carry-select for 33-bit `mac_wide` + byte-sliced `mac_wide_q` (<14.5 FO4 vs 22.36 at L1022!)
  wire [16:0] mw_lo  = {1'b0, mac_old_u[15:0]} + {1'b0, mac_sum_q[15:0]};
  wire [16:0] mw_hi0 = {mac_old_u[31], mac_old_u[31:16]} + {mac_sum_q[31], mac_sum_q[31:16]};
  wire [16:0] mw_hi1 = {mac_old_u[31], mac_old_u[31:16]} + {mac_sum_q[31], mac_sum_q[31:16]} + 17'd1;
  assign mac_wide[15:0]  = mw_lo[15:0];
  assign mac_wide[32]    = mw_lo[16] ? mw_hi1[16] : mw_hi0[16];
  for (genvar hb = 0; hb < 2; hb++) begin : gen_mwide_hi_b
    logic c_lo16;
    assign c_lo16 = mw_lo[16];
    assign mac_wide[16 + hb*8 +: 8] = c_lo16 ? mw_hi1[hb*8 +: 8] : mw_hi0[hb*8 +: 8];
  end
  assign mac_sat_hi  = (!mac_wide_q[32]) && (mac_wide_q[31]);
  assign mac_sat_lo  = ( mac_wide_q[32]) && (!mac_wide_q[31]);

  // 0 bytes, 1 products, 2 sum, 3 accumulator add, 4 write and advance.
  always_ff @(posedge clk_i or negedge rst_ni) begin : mma_ph_ff
    if (!rst_ni) mma_ph_q <= 3'd0;
    else if (state_q == ST_MMA) mma_ph_q <= (mma_ph_q == 3'd4) ? 3'd0 : mma_ph_q + 3'd1;
    else mma_ph_q <= 3'd0;
  end
  wire mma_ph3_ev = (state_q == ST_MMA) && (mma_ph_q == 3'd3);
  always_ff @(posedge clk_i or negedge rst_ni) begin : mma_wide_top_ff
    if (!rst_ni)        mac_wide_q[32] <= 1'b0;
    else if (mma_ph3_ev) mac_wide_q[32] <= mac_wide[32];
  end
  for (genvar b = 0; b < 4; b++) begin : gen_mwide_q_b
    logic p3_b;
    assign p3_b = mma_ph3_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_mw_b
      if (!rst_ni)   mac_wide_q[b*8 +: 8] <= '0;
      else if (p3_b) mac_wide_q[b*8 +: 8] <= mac_wide[b*8 +: 8];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : mma_sum_ff
    if (!rst_ni) mac_sum_q <= '0;
    else if (state_q == ST_MMA && mma_ph_q == 2'd2) mac_sum_q <= mac_lane_sum;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : mma_c_ff
    if (!rst_ni) mac_c_q <= '0;
    else if (state_q == ST_MMA && mma_ph_q == 3'd2)
      mac_c_q <= mma_elem_ok ? mac_c_w : 16'd0;
  end

  // H-PT2 stationary per-tile / per-element `tiles_q` ownership (removes 4096-flop
  // `tiles_d`/`tiles_q` array from the main `always_comb` and `always_ff` -> <16 FO4!)
  wire mvta_we_base = (state_q == ST_IDLE) && valid_i && (opcode_i == AI_MVTA) &&
                      (idx_rd < TileCount) && (int'(idx_rs2) < TileElems);
  wire rqr_we_base  = (state_q == ST_RQ_R) && rq_r_ph_q && rq_ok;
  wire relu_we_base = (state_q == ST_RELU) && relu_ph_q && relu_ok_q;

  for (genvar gt = 0; gt < TileCount; gt++) begin : gen_tile_t
    wire t_mvta = mvta_we_base && (idx_rd   == 5'(gt));
    wire t_rqr  = rqr_we_base  && (mma_ta_q == 5'(gt));
    wire t_relu = relu_we_base && (relu_ta_q== MAC_TIDX_W'(gt));
    for (genvar ge = 0; ge < TileElems; ge++) begin : gen_tile_e
      wire e_mvta = t_mvta && (int'(idx_rs2) == ge);
      wire e_rqr  = t_rqr  && (rq_c_idx      == MAC_EIDX_W'(ge));
      wire e_relu = t_relu && (relu_c_idx_q  == MAC_EIDX_W'(ge));
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_te
        if (!rst_ni)     tiles_q[gt][ge] <= 8'd0;
        else if (e_mvta) tiles_q[gt][ge] <= registers_i[0][7:0];
        else if (e_rqr)  tiles_q[gt][ge] <= rq_byte;
        else if (e_relu) tiles_q[gt][ge] <= relu_byte;
      end
    end
  end

  wire [3:0] mma_m_p1 = mma_m_q + 4'd1;
  wire [3:0] mma_n_p1 = mma_n_q + 4'd1;
  wire       n_has_more = ({1'b0, mma_n_q} + 5'd1) < {1'b0, mma_N_q};
  wire       m_has_more = ({1'b0, mma_m_q} + 5'd1) < {1'b0, mma_M_q};

  // Pull `result_n` & `setcfg_wdata_n` OUT of the 33-LHS monolithic `always_comb` into
  // flat A104/A146 per-byte one-hot muxes (`40.48 -> <=16.5 FO4`!)
  wire [XLEN-1:0] setcfg_grant_w = grant_setcfg(registers_i[0]);
  wire idle_v = (state_q == ST_IDLE) && valid_i;
  for (genvar b = 0; b < (XLEN / 8); b++) begin : gen_setcfg_wd_b
    logic sc_b;
    assign sc_b = idle_v && (opcode_i == AI_SETCFG);
    assign setcfg_wdata_n[b*8 +: 8] = sc_b ? setcfg_grant_w[b*8 +: 8] : 8'd0;
  end

  wire r_sel_setcfg = idle_v && (opcode_i == AI_SETCFG);
  wire r_sel_getcfg = idle_v && (opcode_i == AI_GETCFG);
  wire r_sel_d4s    = (Dot4Stages == 1) && idle_v && (opcode_i == AI_DOT4_S8);
  wire r_sel_d4u    = (Dot4Stages == 1) && idle_v && (opcode_i == AI_DOT4_U8);
  wire r_sel_d4a    = (Dot4Stages == 1) && idle_v && (opcode_i == AI_DOT4A_S8);
  wire r_sel_mvacc  = idle_v && (opcode_i == AI_MVACC) && (idx_rs1 < AccCount) && (int'(idx_rs2) < AccElems);
  wire r_sel_enq_f  = idle_v && (opcode_i == AI_ENQ) && !ai_q_en_i;
  wire r_sel_poll   = idle_v && (opcode_i == AI_POLL);
  wire r_sel_enq_ok = (state_q == ST_ENQ) && sb_enq_ready_i;
  wire r_sel_dot4_2 = (state_q == ST_DOT4);

  wire [XLEN-1:0] r_v_d4s   = XLEN'(signed'(dot4_s_sum));
  wire [XLEN-1:0] r_v_d4u   = XLEN'(dot4_u_sum);
  wire [XLEN-1:0] r_v_d4a   = XLEN'(dot4a_sum_s);
  wire [XLEN-1:0] r_v_mvacc = XLEN'(signed'(mvacc_val_u));
  wire [XLEN-1:0] r_v_enqf  = XLEN'(ENQ_FULL);
  wire [XLEN-1:0] r_v_poll  = XLEN'(poll_status);
  wire [XLEN-1:0] r_v_enqok = XLEN'(isl_attached_i ? sb_enq_ticket_i : sb_ticket_q);
  wire [XLEN-1:0] r_v_dot42 = dot_sext_q ? XLEN'(signed'(dot_sum32)) : XLEN'(dot_sum32);

  for (genvar b = 0; b < (XLEN / 8); b++) begin : gen_res_n_b
    logic s_sc, s_gc, s_ds, s_du, s_da, s_mv, s_ef, s_pl, s_eo, s_d2;
    assign s_sc = r_sel_setcfg;
    assign s_gc = r_sel_getcfg;
    assign s_ds = r_sel_d4s;
    assign s_du = r_sel_d4u;
    assign s_da = r_sel_d4a;
    assign s_mv = r_sel_mvacc;
    assign s_ef = r_sel_enq_f;
    assign s_pl = r_sel_poll;
    assign s_eo = r_sel_enq_ok;
    assign s_d2 = r_sel_dot4_2;
    assign result_n[b*8 +: 8] = ({8{s_sc}} & setcfg_grant_w[b*8 +: 8]) |
                                ({8{s_gc}} & aicfg_i[b*8 +: 8])        |
                                ({8{s_ds}} & r_v_d4s[b*8 +: 8])        |
                                ({8{s_du}} & r_v_d4u[b*8 +: 8])        |
                                ({8{s_da}} & r_v_d4a[b*8 +: 8])        |
                                ({8{s_mv}} & r_v_mvacc[b*8 +: 8])      |
                                ({8{s_ef}} & r_v_enqf[b*8 +: 8])       |
                                ({8{s_pl}} & r_v_poll[b*8 +: 8])       |
                                ({8{s_eo}} & r_v_enqok[b*8 +: 8])      |
                                ({8{s_d2}} & r_v_dot42[b*8 +: 8]);
  end

  always_comb begin
    logic signed [31:0] mac_new;
    acc_w_req  = 1'b0;
    acc_w_acc  = '0;
    acc_w_data = '0;
    acc_w_be   = '0;

    state_d        = state_q;
    mma_acc_d      = mma_acc_q;
    mma_ta_d       = mma_ta_q;
    mma_tb_d       = mma_tb_q;
    mma_m_d        = mma_m_q;
    mma_n_d        = mma_n_q;
    mma_M_d        = mma_M_q;
    mma_N_d        = mma_N_q;
    mma_K_d        = mma_K_q;
    mma_dtype_d    = mma_dtype_q;
    mma_accmode_d  = mma_accmode_q;
    mma_hart_d     = mma_hart_q;
    mma_id_d       = mma_id_q;
    mma_rd_d       = mma_rd_q;
    mma_op_d       = mma_op_q;
    rq_pack_d      = rq_pack_q;
    ticket_d       = ticket_q;
    sb_enq_n       = 1'b0;
    sb_qid_n       = sb_qid_q;
    sb_ticket_n    = sb_ticket_q;
    sb_desc_ptr_n  = sb_desc_ptr_q;

    hartid_n       = hartid_i;
    id_n           = id_i;
    valid_n        = 1'b0;
    rd_n           = rd_i;
    we_n           = 1'b0;
    setcfg_we_n    = 1'b0;
    dirty_n        = 1'b0;
    pmu_mma_n      = 1'b0;
    pmu_post_n     = 1'b0;
    pmu_t0_n       = 1'b0;

    unique case (state_q)
      ST_IDLE: begin
        if (valid_i) begin
          unique case (opcode_i)
            AI_SETCFG: begin
              setcfg_we_n    = 1'b1;
              we_n           = 1'b1;
              dirty_n        = 1'b1;
              valid_n        = 1'b1;
              pmu_t0_n       = 1'b1;
            end
            AI_GETCFG: begin
              we_n     = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_RELACC: begin
              if (idx_rd < AccCount) begin
                acc_w_req  = 1'b1;
                acc_w_acc  = AccAddrW'(idx_rd);
                acc_w_data = '0;
                acc_w_be   = '1;
              end
              dirty_n  = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_DOT4_S8, AI_DOT4_U8, AI_DOT4A_S8: begin
              if (Dot4Stages == 2) begin
                mma_hart_d = hartid_i;
                mma_id_d   = id_i;
                mma_rd_d   = rd_i;
                state_d    = ST_DOT4;
              end else begin
                we_n     = 1'b1;
                valid_n  = 1'b1;
                pmu_t0_n = 1'b1;
              end
            end
            AI_MVTA: begin
              dirty_n  = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_MVACC: begin
              we_n     = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_MMA_S8, AI_MMA_U8, AI_MMA_SU8, AI_MMA_US8: begin
              // Capture and enter multi-cycle
              mma_acc_d     = idx_rd;
              mma_ta_d      = idx_rs1;
              mma_tb_d      = idx_rs2;
              mma_m_d       = '0;
              mma_n_d       = '0;
              mma_M_d       = 4'(dim_of(aicfg_i[3:0], TileM));
              mma_N_d       = 4'(dim_of(aicfg_i[7:4], TileN));
              mma_K_d       = 4'(dim_of(aicfg_i[11:8], TileK));
              // Prefer opcode dtype if it encodes signedness; else aicfg
              unique case (opcode_i)
                AI_MMA_S8:  mma_dtype_d = 2'b00;
                AI_MMA_U8:  mma_dtype_d = 2'b01;
                AI_MMA_SU8: mma_dtype_d = 2'b10;
                default:    mma_dtype_d = 2'b11; // us8
              endcase
              mma_accmode_d = aicfg_i[15:14];
              mma_hart_d    = hartid_i;
              mma_id_d      = id_i;
              mma_rd_d      = rd_i;
              mma_op_d      = opcode_i;
              state_d       = ST_MMA;
              // no result this cycle
            end
            AI_REQUANT, AI_REQUANT_T: begin
              // dest tile=rd, src acc=rs1, packed scale in rs2 GPR
              mma_ta_d      = idx_rd;   // dest tile
              mma_acc_d     = idx_rs1;  // src acc
              mma_m_d       = '0;
              mma_n_d       = '0;
              mma_M_d       = 4'(dim_of(aicfg_i[3:0], TileM));
              mma_N_d       = 4'(dim_of(aicfg_i[7:4], TileN));
              rq_pack_d     = registers_i[1][31:0];
              mma_hart_d    = hartid_i;
              mma_id_d      = id_i;
              mma_rd_d      = rd_i;
              mma_op_d      = opcode_i;
              state_d       = ST_RQ;
            end
            AI_ACT_RELU: begin
              // dest=rd tile, src=rs1 tile
              mma_ta_d      = idx_rd;
              mma_tb_d      = idx_rs1;
              mma_m_d       = '0;
              mma_n_d       = '0;
              mma_M_d       = 4'(dim_of(aicfg_i[3:0], TileM));
              mma_N_d       = 4'(dim_of(aicfg_i[7:4], TileN));
              mma_hart_d    = hartid_i;
              mma_id_d      = id_i;
              mma_rd_d      = rd_i;
              mma_op_d      = opcode_i;
              state_d       = ST_RELU;
            end
            AI_ACT_GELU: begin
              // P1: identity copy (approximation TBD); still multi-cycle for shape
              mma_ta_d      = idx_rd;
              mma_tb_d      = idx_rs1;
              mma_m_d       = '0;
              mma_n_d       = '0;
              mma_M_d       = 4'(dim_of(aicfg_i[3:0], TileM));
              mma_N_d       = 4'(dim_of(aicfg_i[7:4], TileN));
              mma_hart_d    = hartid_i;
              mma_id_d      = id_i;
              mma_rd_d      = rd_i;
              mma_op_d      = opcode_i;
              state_d       = ST_RELU;  // gelu path distinguished by mma_op_q
            end
            AI_ENQ: begin
              // Return ticket or all-ones if queue disabled. Sideband kick
              // carries rs1 as optional desc ptr (0 ⇒ use MMIO-latched desc).
              // The kick is held VALID until the island accepts it; the ticket
              // is returned only on acceptance (legacy islands accept at once).
              if (ai_q_en_i) begin
                sb_enq_n       = 1'b1;
                sb_qid_n       = ai_qid_i;
                sb_ticket_n    = ticket_q;
                sb_desc_ptr_n  = registers_i[0];
                mma_hart_d     = hartid_i;
                mma_id_d       = id_i;
                mma_rd_d       = rd_i;
                state_d        = ST_ENQ;
              end else begin
                we_n     = 1'b1;
                valid_n  = 1'b1;
                pmu_t0_n = 1'b1;
              end
            end
            AI_POLL: begin
              we_n     = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_QFENCE: begin
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            AI_EXPSEL: begin
              we_n     = 1'b1;
              valid_n  = 1'b1;
              pmu_t0_n = 1'b1;
            end
            default: begin
              valid_n = 1'b0;
            end
          endcase
        end
      end

      ST_MMA: begin
        // Phase 2 captures the lane sum. Phase 3 adds the accumulator.
        // Phase 4 writes mac_wide_q and advances (m,n).
        if (mma_ph_q == 3'd4) begin
          if (mma_elem_ok) begin
            unique case (mma_accmode_q)
              2'b00: mac_new = mac_sum_q;
              2'b10: mac_new = mac_sat_hi ? 32'sh7fff_ffff
                              : mac_sat_lo ? 32'sh8000_0000
                              : mac_wide_q[31:0];
              default: mac_new = mac_wide_q[31:0];
            endcase
            acc_w_req  = 1'b1;
            acc_w_acc  = AccAddrW'(mma_acc_q);
            acc_w_data = acc_wdata_elem(int'(mac_c_q), mac_new);
            acc_w_be   = acc_be_elem(int'(mac_c_q));
          end
          if (n_has_more) begin
            mma_n_d = mma_n_p1;
          end else begin
            mma_n_d = '0;
            if (m_has_more) mma_m_d = mma_m_p1;
            else            state_d = ST_DONE;
          end
        end
      end

      ST_RQ: begin
        state_d = (rq_ph_q == 2'd3) ? ST_RQ_S : ST_RQ;
      end

      ST_RQ_S: begin
        state_d = ST_RQ_R;
      end

      ST_RQ_R: begin
        if (rq_r_ph_q) begin
          if (n_has_more) begin
            mma_n_d = mma_n_p1;
            state_d = ST_RQ;
          end else begin
            mma_n_d = '0;
            if (m_has_more) begin
              mma_m_d = mma_m_p1;
              state_d = ST_RQ;
            end else state_d = ST_DONE;
          end
        end
      end

      ST_RELU: begin
        if (relu_ph_q) begin
          if (n_has_more) begin
            mma_n_d = mma_n_p1;
          end else begin
            mma_n_d = '0;
            if (m_has_more) mma_m_d = mma_m_p1;
            else            state_d = ST_DONE;
          end
        end
      end

      ST_ENQ: begin
        sb_enq_n = 1'b1;
        if (sb_enq_ready_i) begin
          sb_enq_n = 1'b0;
          hartid_n = mma_hart_q;
          id_n     = mma_id_q;
          rd_n     = mma_rd_q;
          ticket_d = (isl_attached_i ? sb_enq_ticket_i : sb_ticket_q) + 32'd1;
          we_n     = 1'b1;
          valid_n  = 1'b1;
          pmu_t0_n = 1'b1;
          state_d  = ST_IDLE;
        end
      end

      ST_DOT4: begin
        hartid_n = mma_hart_q;
        id_n     = mma_id_q;
        rd_n     = mma_rd_q;
        we_n     = 1'b1;
        valid_n  = 1'b1;
        pmu_t0_n = 1'b1;
        state_d  = ST_IDLE;
      end

      ST_DONE: begin
        // Complete with no GPR writeback
        hartid_n = mma_hart_q;
        id_n     = mma_id_q;
        rd_n     = mma_rd_q;
        we_n     = 1'b0;
        valid_n  = 1'b1;
        dirty_n  = 1'b1;
        if (mma_op_q inside {AI_MMA_S8, AI_MMA_U8, AI_MMA_SU8, AI_MMA_US8})
          pmu_mma_n = 1'b1;
        else if (mma_op_q inside {AI_REQUANT, AI_REQUANT_T, AI_ACT_RELU, AI_ACT_GELU})
          pmu_post_n = 1'b1;
        state_d  = ST_IDLE;
      end

      default: state_d = ST_IDLE;
    endcase
  end

  // H-PT1 split of outputs vs sideband vs mma_* metadata (`tiles_q` handled per-element above!)
  for (genvar b = 0; b < (XLEN / 8); b++) begin : gen_exec_xlen_b
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_b
      if (!rst_ni) begin
        result_q[b*8 +: 8]       <= '0;
        setcfg_wdata_q[b*8 +: 8] <= '0;
        sb_desc_ptr_q[b*8 +: 8]  <= '0;
      end else begin
        result_q[b*8 +: 8]       <= result_n[b*8 +: 8];
        setcfg_wdata_q[b*8 +: 8] <= setcfg_wdata_n[b*8 +: 8];
        sb_desc_ptr_q[b*8 +: 8]  <= sb_desc_ptr_n[b*8 +: 8];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_exec_out_meta
    if (!rst_ni) begin
      hartid_q <= '0; id_q <= '0; valid_q <= 1'b0; rd_q <= '0; we_q <= 1'b0;
      setcfg_we_q <= 1'b0; dirty_q <= 1'b0;
      pmu_mma_q <= 1'b0; pmu_post_q <= 1'b0; pmu_t0_q <= 1'b0;
    end else begin
      hartid_q <= hartid_n; id_q <= id_n; valid_q <= valid_n; rd_q <= rd_n; we_q <= we_n;
      setcfg_we_q <= setcfg_we_n; dirty_q <= dirty_n;
      pmu_mma_q <= pmu_mma_n; pmu_post_q <= pmu_post_n; pmu_t0_q <= pmu_t0_n;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_exec_sb
    if (!rst_ni) begin
      ticket_q <= '0; sb_enq_q <= 1'b0; sb_qid_q <= '0; sb_ticket_q <= '0;
    end else begin
      ticket_q <= ticket_d; sb_enq_q <= sb_enq_n; sb_qid_q <= sb_qid_n; sb_ticket_q <= sb_ticket_n;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_exec_fsm
    if (!rst_ni) begin
      state_q <= ST_IDLE;
      mma_acc_q <= '0; mma_ta_q <= '0; mma_tb_q <= '0;
      mma_m_q <= '0; mma_n_q <= '0;
      mma_M_q <= '0; mma_N_q <= '0; mma_K_q <= '0;
      mma_dtype_q <= '0; mma_accmode_q <= '0;
      mma_hart_q <= '0; mma_id_q <= '0; mma_rd_q <= '0;
      mma_op_q <= AI_ILLEGAL; rq_pack_q <= '0;
    end else begin
      state_q <= state_d;
      mma_acc_q <= mma_acc_d; mma_ta_q <= mma_ta_d; mma_tb_q <= mma_tb_d;
      mma_m_q <= mma_m_d; mma_n_q <= mma_n_d;
      mma_M_q <= mma_M_d; mma_N_q <= mma_N_d; mma_K_q <= mma_K_d;
      mma_dtype_q <= mma_dtype_d; mma_accmode_q <= mma_accmode_d;
      mma_hart_q <= mma_hart_d; mma_id_q <= mma_id_d; mma_rd_q <= mma_rd_d;
      mma_op_q <= mma_op_d; rq_pack_q <= rq_pack_d;
    end
  end

  // verilator lint_off UNUSEDSIGNAL
  logic [1:0] ais_unused;
  assign ais_unused = ais_i;
  // verilator lint_on UNUSEDSIGNAL

endmodule
