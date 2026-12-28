// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Modified by: Etienne Cimon (2026), r32 rank + r40 SHAPE/fact ownership decomposition.
module g6lc_ai_policy_subcode
  import g6lc_ai_policy_pkg::*;
#(
    parameter bit Enabled = 1'b0,
    parameter bit CacheEn = 1'b0,
    parameter int unsigned ReadBytesPerCycle = 128,
    parameter int unsigned MinSavingsCycles = 2,
    parameter int unsigned SwitchCycles = 2,
    parameter logic [31:0] FormatStepCycles = 32'h11111111,
    parameter logic [31:0] FormatMinReductionLog2 = 32'h00000000,
    parameter logic [23:0] GroupShapeLog2 = 24'h4420ca
) (
    input logic clk_i, rst_ni, testmode_i, enable_i, flush_i, cancel_i, start_i,
    input policy_code_t code_i,
    input logic [2:0] numfmt_i,
    input logic [15:0] m_i, n_i, k_i,
    input policy_topology_t baseline_i,
    output logic ready_o, busy_o, valid_o, evaluated_o, cache_hit_o,
    output logic [2:0] subcode_o,
    output policy_topology_t topology_o,
    output logic [31:0] baseline_cycles_o, selected_cycles_o
);
  localparam int unsigned EvaluationCycles = 32;
  localparam int unsigned ReadShift = $clog2(ReadBytesPerCycle);

`ifndef SYNTHESIS
  initial begin
    assert (!CacheEn || Enabled)
      else $fatal(1, "Subcode cache requires the evaluator");
    assert (ReadBytesPerCycle >= 1 && ReadBytesPerCycle <= 4096 &&
        (ReadBytesPerCycle & (ReadBytesPerCycle - 1)) == 0)
      else $fatal(1, "Subcode read service must be a power of two in [1,4096]");
    assert (MinSavingsCycles <= 65535 && SwitchCycles <= 65535)
      else $fatal(1, "Subcode cost margins must fit 16 bits");
    for (int f = 0; f < 8; f++) begin
      assert (FormatStepCycles[f*4 +: 4] != 0 && FormatMinReductionLog2[f*4 +: 4] <= 9)
        else $fatal(1, "Invalid subcode format service parameters");
    end
    for (int g = 0; g < 4; g++) begin
      assert (GroupShapeLog2[g*6+3 +: 3] <= 4 && GroupShapeLog2[g*6 +: 3] <= 4 &&
          int'(GroupShapeLog2[g*6+3 +: 3]) + int'(GroupShapeLog2[g*6 +: 3]) <= 4)
        else $fatal(1, "Subcode group shape exceeds 16 output slots");
    end
  end
`endif

  if (Enabled) begin : gen_on
    // r25: COST evaluates the byte/service terms from facts registered in PREP.
    typedef enum logic [3:0] {IDLE, PREP, COST, SERVICE, TOTAL, COMPARE, CACHED, RANK, SHAPE} state_t;
    state_t state_q;
    policy_topology_t base_q, candidate_q, candidate_d, best_q, winner;
    logic [8:0] m_q, n_q, k_q;
    logic [2:0] fmt_q, index_q, best_index_q, winner_index;
    logic [1:0] group_q, input_group;
    logic cache_valid_q, cache_match;
    logic candidate_ok_q, candidate_ok, eligible, better, choose;
    logic better_q;
    logic [7:0] m_align_q, n_align_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) better_q <= 1'b0;
      else if (flush_i || !enable_i || cancel_i) better_q <= 1'b0;
      else if (state_q == RANK) better_q <= candidate_ok_q && cost_q < best_cost_q;
    end
    for (genvar ga = 0; ga < 8; ga++) begin : gen_alignment
      if (ga > 0 && ga <= 4) begin : gen_mask
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin m_align_q[ga] <= 1'b0; n_align_q[ga] <= 1'b0; end
          else if (state_q == IDLE && start_i) begin
            m_align_q[ga] <= m_i[ga-1:0] == '0;
            n_align_q[ga] <= n_i[ga-1:0] == '0;
          end
        end
      end else begin : gen_constant
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin m_align_q[ga] <= 1'b0; n_align_q[ga] <= 1'b0; end
          else if (state_q == IDLE && start_i) begin
            m_align_q[ga] <= ga == 0;
            n_align_q[ga] <= ga == 0;
          end
        end
      end
    end
    logic [2:0] r, c;
    logic [3:0] d;
    logic [5:0] group_shape_i, group_shape_q;
    logic [2:0] shape_r, shape_c;
    logic [3:0] shape_sum_q;
    always_comb begin
      case (input_group)
        2'd0: group_shape_i = GroupShapeLog2[5:0];
        2'd1: group_shape_i = GroupShapeLog2[11:6];
        2'd2: group_shape_i = GroupShapeLog2[17:12];
        default: group_shape_i = GroupShapeLog2[23:18];
      endcase
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) group_shape_q <= '0;
      else if (state_q == IDLE && start_i) group_shape_q <= group_shape_i;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin r <= '0; c <= '0; shape_sum_q <= '0; end
      else if (state_q == SHAPE) begin
        r <= shape_r;
        c <= shape_c;
        shape_sum_q <= {1'b0, shape_r} + {1'b0, shape_c};
      end
    end
    logic [8:0] mgroups, ngroups;
    logic [16:0] groups_q;
    logic [8:0] full_q;
    logic [15:0] full_service_q, tail_service_q;
    logic [14:0] service_q;
    logic [27:0] cost_q, best_cost_q, base_cost_q, winner_cost;
    logic [9:0] depth, tail;
    logic [5:0] inputs_per_group;
    logic [15:0] full_bytes, tail_bytes;
    logic [15:0] full_service, tail_service;
    logic [3:0] step_cycles;
    // r26: the reuse gain depends only on (r, c) in 0..4: an elaboration
    // table selected by the pair replaces the package function's divide.
    localparam logic [3:0] reuse_gain_tab [8][8] = '{
      '{4'd0,4'd4,4'd6,4'd7,4'd7,4'd7,4'd15,4'd7},
      '{4'd4,4'd8,4'd10,4'd11,4'd11,4'd11,4'd7,4'd3},
      '{4'd6,4'd10,4'd12,4'd13,4'd13,4'd5,4'd3,4'd1},
      '{4'd7,4'd11,4'd13,4'd14,4'd6,4'd2,4'd1,4'd0},
      '{4'd7,4'd11,4'd13,4'd6,4'd3,4'd1,4'd0,4'd0},
      '{4'd7,4'd11,4'd5,4'd2,4'd1,4'd0,4'd0,4'd0},
      '{4'd15,4'd7,4'd3,4'd1,4'd0,4'd0,4'd0,4'd0},
      '{4'd7,4'd3,4'd1,4'd0,4'd0,4'd0,4'd0,4'd0}};
    // pragma translate_off
    always @(posedge clk_i) if (rst_ni && state_q == PREP)
      assert (reuse_gain_tab[r][c] == policy_reuse_gain(r, c)) else $error("reuse gain table");
    // pragma translate_on
    // r26: the self-charging threshold is one registered fact per
    // evaluation; the per-candidate decision is a single compare.
    logic [27:0] threshold_q;
    logic threshold_ok_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin threshold_q <= '0; threshold_ok_q <= 1'b0; end
      else begin
        threshold_ok_q <= 64'(base_cost_q) > 64'(SwitchCycles) + 64'(EvaluationCycles) + 64'(MinSavingsCycles);
        threshold_q <= 28'(64'(base_cost_q) - 64'(SwitchCycles) - 64'(EvaluationCycles) - 64'(MinSavingsCycles));
      end
    end
    // r30 shared sequential multiplier: launched on entry to each product
    // state; done is a one-cycle pulse the state consumes.
    logic mul_start, mul_done, mul_done_raw, mul_launched_q;
    logic mul_pending_q, mul_owned_q, eval_abort;
    assign eval_abort = flush_i || !enable_i || cancel_i;
    assign mul_done = mul_done_raw && mul_owned_q && !eval_abort;
    logic [31:0] mul_a, mul_b;
    logic [63:0] mul_product;
    always_comb begin
      mul_a = '0; mul_b = '0;
      case (state_q)
        COST: begin mul_a = 32'(mgroups_q); mul_b = 32'(ngroups_q); end
        SERVICE: begin mul_a = 32'(full_q); mul_b = 32'(full_service_q); end
        TOTAL: begin mul_a = 32'(groups_q); mul_b = 32'(service_q); end
        default: ;
      endcase
    end
    assign mul_start = state_q inside {COST, SERVICE, TOTAL} &&
        !mul_launched_q && !mul_pending_q && !eval_abort;
    // The shared multiplier cannot cancel. Drain aborted work before relaunch,
    // and only publish completion owned by the current evaluation.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin mul_pending_q <= 1'b0; mul_owned_q <= 1'b0; end
      else begin
        if (mul_done_raw) begin mul_pending_q <= 1'b0; mul_owned_q <= 1'b0; end
        if (mul_start) begin mul_pending_q <= 1'b1; mul_owned_q <= 1'b1; end
        if (eval_abort) mul_owned_q <= 1'b0;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) mul_launched_q <= 1'b0;
      else if (eval_abort || mul_done || !(state_q inside {COST, SERVICE, TOTAL})) mul_launched_q <= 1'b0;
      else if (mul_start) mul_launched_q <= 1'b1;
    end
    g6lc_ai_mul_seq #(.WA(32), .WB(32)) i_mul (
      .clk_i, .rst_ni, .start_i(mul_start), .a_i(mul_a), .b_i(mul_b),
      .done_o(mul_done_raw), .product_o(mul_product)
    );
    // pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      mul_done && state_q == TOTAL |-> 28'(mul_product) == 28'(28'(groups_q) * 28'(service_q)));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        mul_done |-> mul_pending_q && mul_launched_q &&
        (state_q inside {COST, SERVICE, TOTAL}));
    // pragma translate_on
    // r25/H-RL4 registered shape facts: latch depth_q/tail_q in PREP and compute
    // rb_full_q/rb_tail_q in COST during the 33-cycle sequential multiply (0 added cycles).
    logic [2:0] r_q, c_q;
    logic [9:0] depth_q, tail_q;
    logic [11:0] rb_full_q, rb_tail_q;
    logic [8:0] mgroups_q, ngroups_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        r_q <= '0; c_q <= '0; depth_q <= '0; tail_q <= '0;
        mgroups_q <= '0; ngroups_q <= '0;
      end else if (state_q == PREP) begin
        r_q <= r; c_q <= c; depth_q <= depth; tail_q <= tail;
        mgroups_q <= mgroups; ngroups_q <= ngroups;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rb_cost
      if (!rst_ni) begin
        rb_full_q <= '0; rb_tail_q <= '0;
      end else if (state_q == COST) begin
        rb_full_q <= row_bytes(depth_q, fmt_q);
        rb_tail_q <= row_bytes(tail_q, fmt_q);
      end
    end

    function automatic logic [11:0] row_bytes(input logic [9:0] count, input logic [2:0] fmt);
      case (fmt)
        3'(config_pkg::AI_FMT_INT4): return 12'(({1'b0, count} + 11'd1) >> 1);
        3'(config_pkg::AI_FMT_FP16), 3'(config_pkg::AI_FMT_BF16): return {1'b0, count, 1'b0};
        3'(config_pkg::AI_FMT_FP32): return {count, 2'b00};
        default: return {2'b00, count};
      endcase
    endfunction

    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_policy_subcode  region=6824  makespan=60.342 FO4  cycle_count=8  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: base_cost_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to base_cost_q
// order expect: base_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to base_q
// order expect: baseline_cycles_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to baseline_cycles_o
// order expect: best_cost_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to best_cost_q
// order expect: best_index_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to best_index_q
// order expect: best_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to best_q
// order expect: cache_hit_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to cache_hit_o
// order expect: cache_valid_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to cache_valid_q
// order expect: candidate_ok_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to candidate_ok_q
// order expect: candidate_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to candidate_q
// order expect: cost_q  ready_cycle=8  ready_fo4=60.342  OpenSTA: report_timing -from clk_i -to cost_q
// order expect: evaluated_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to evaluated_o
// order expect: fmt_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to fmt_q
// order expect: full_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to full_q
// order expect: full_service_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to full_service_q
// order expect: group_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to group_q
// order expect: groups_q  ready_cycle=7  ready_fo4=52.280  OpenSTA: report_timing -from clk_i -to groups_q
// order expect: index_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to index_q
// order expect: k_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to k_q
// order expect: m_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to m_q
// order expect: n_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to n_q
// order expect: selected_cycles_o  ready_cycle=3  ready_fo4=17.000  OpenSTA: report_timing -from clk_i -to selected_cycles_o
// order expect: service_q  ready_cycle=8  ready_fo4=59.300  OpenSTA: report_timing -from clk_i -to service_q
// order expect: state_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: subcode_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to subcode_o
// order expect: tail_service_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to tail_service_q
// order expect: topology_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to topology_o
// order expect: valid_o  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to valid_o
// --- factor stage 1/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node23925 c=3.50 slack=56.84 */
//     /* node23926 c=3.50 slack=56.84 */
//     /* node23927 c=3.50 slack=56.84 */
//     /* node23928 c=3.50 slack=56.84 */
//     /* node23929 c=3.50 slack=56.84 */
//     /* node23930 c=3.50 slack=56.84 */
//     /* node23931 c=3.50 slack=56.84 */
//     /* node23932 c=3.50 slack=56.84 */
//     /* node23933 c=3.50 slack=56.84 */
//     /* node23934 c=3.50 slack=56.84 */
//     /* node23935 c=3.50 slack=56.84 */
//     /* node23936 c=3.50 slack=56.84 */
//     /* node23937 c=3.50 slack=56.84 */
//     /* node23938 c=3.50 slack=56.84 */
//     /* node23939 c=3.50 slack=56.84 */
//     /* node23940 c=3.50 slack=56.84 */
//     /* node23941 c=3.50 slack=56.84 */
//     /* node23942 c=3.50 slack=56.84 */
//     /* node23943 c=3.50 slack=56.84 */
//     /* node23944 c=3.50 slack=56.84 */
//     /* node23945 c=3.50 slack=56.84 */
//     /* node23946 c=3.50 slack=56.84 */
//     /* node23947 c=3.50 slack=56.84 */
//     /* node23948 c=3.50 slack=56.84 */
//     /* node23949 c=3.50 slack=56.84 */
//     /* node23950 c=3.50 slack=56.84 */
//     /* node23951 c=3.50 slack=56.84 */
//     /* node23952 c=3.50 slack=56.84 */
//     /* node24028 c=0.00 slack=60.34 */
//     /* node24029 c=0.00 slack=60.34 */
//     /* node24030 c=0.00 slack=60.34 */
//     /* node24031 c=0.00 slack=60.34 */
//     /* node24037 c=0.00 slack=60.34 */
//     /* node24038 c=0.00 slack=60.34 */
//     /* node24039 c=0.00 slack=60.34 */
//     /* node24040 c=0.00 slack=60.34 */
//     /* node24041 c=0.00 slack=60.34 */
//     /* node24042 c=0.00 slack=60.34 */
//     /* node24043 c=0.00 slack=60.34 */
//   end
// end
// --- factor stage 2/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     base_cost_q <= …; // sv-timing: cycle 2/8 on clk_i
//     base_q <= …; // sv-timing: cycle 2/8 on clk_i
//     baseline_cycles_o <= …; // sv-timing: cycle 2/8 on clk_i
//     best_cost_q <= …; // sv-timing: cycle 2/8 on clk_i
//     best_index_q <= …; // sv-timing: cycle 2/8 on clk_i
//     best_q <= …; // sv-timing: cycle 2/8 on clk_i
//     cache_hit_o <= …; // sv-timing: cycle 2/8 on clk_i
//     cache_valid_q <= …; // sv-timing: cycle 2/8 on clk_i
//     candidate_ok_q <= …; // sv-timing: cycle 2/8 on clk_i
//     candidate_q <= …; // sv-timing: cycle 2/8 on clk_i
//     evaluated_o <= …; // sv-timing: cycle 2/8 on clk_i
//     fmt_q <= …; // sv-timing: cycle 2/8 on clk_i
//     full_q <= …; // sv-timing: cycle 2/8 on clk_i
//     full_service_q <= …; // sv-timing: cycle 2/8 on clk_i
//     group_q <= …; // sv-timing: cycle 2/8 on clk_i
//     index_q <= …; // sv-timing: cycle 2/8 on clk_i
//     k_q <= …; // sv-timing: cycle 2/8 on clk_i
//     m_q <= …; // sv-timing: cycle 2/8 on clk_i
//     n_q <= …; // sv-timing: cycle 2/8 on clk_i
//     state_q <= …; // sv-timing: cycle 2/8 on clk_i
//     subcode_o <= …; // sv-timing: cycle 2/8 on clk_i
//     tail_service_q <= …; // sv-timing: cycle 2/8 on clk_i
//     topology_o <= …; // sv-timing: cycle 2/8 on clk_i
//     valid_o <= …; // sv-timing: cycle 2/8 on clk_i
//     /* node23953 c=10.50 slack=49.84 */
//     /* node23954 c=10.50 slack=49.84 */
//     /* node23955 c=10.50 slack=49.84 */
//     /* node23956 c=10.50 slack=49.84 */
//     /* node23957 c=10.50 slack=49.84 */
//     /* node23958 c=10.50 slack=49.84 */
//     /* node23959 c=10.50 slack=49.84 */
//     /* node23960 c=10.50 slack=49.84 */
//     /* node23961 c=10.50 slack=49.84 */
//     /* node23962 c=10.50 slack=49.84 */
//     /* node23963 c=10.50 slack=49.84 */
//     /* node23964 c=10.50 slack=49.84 */
//     /* node23965 c=10.50 slack=49.84 */
//     /* node23966 c=10.50 slack=49.84 */
//     /* node23967 c=10.50 slack=49.84 */
//     /* node23968 c=10.50 slack=49.84 */
//     /* node23969 c=10.50 slack=49.84 */
//     /* node23970 c=10.50 slack=49.84 */
//     /* node23971 c=10.50 slack=49.84 */
//     /* node23972 c=10.50 slack=49.84 */
//     /* node23973 c=10.50 slack=49.84 */
//     /* node23974 c=10.50 slack=49.84 */
//     /* node23975 c=10.50 slack=49.84 */
//     /* node23976 c=10.50 slack=49.84 */
//     /* node23977 c=10.50 slack=49.84 */
//     /* node23978 c=10.50 slack=49.84 */
//     /* node23979 c=10.50 slack=49.84 */
//     /* node23980 c=10.50 slack=49.84 */
//     /* node23981 c=11.50 slack=48.84 */
//     /* node23982 c=11.50 slack=48.84 */
//     /* node23983 c=11.50 slack=48.84 */
//     /* node23984 c=11.50 slack=48.84 */
//     /* node23985 c=11.50 slack=48.84 */
//     /* node23986 c=11.50 slack=48.84 */
//     /* node23987 c=11.50 slack=48.84 */
//     /* node23988 c=11.50 slack=48.84 */
//     /* node23989 c=12.50 slack=47.84 */
//     /* node23990 c=12.50 slack=47.84 */
//     /* node23991 c=12.50 slack=47.84 */
//     /* node23992 c=12.50 slack=47.84 */
//     /* node23993 c=12.50 slack=47.84 */
//     /* node23994 c=12.50 slack=47.84 */
//     /* node23995 c=12.50 slack=47.84 */
//     /* node23996 c=12.50 slack=47.84 */
//     /* node23997 c=12.50 slack=47.84 */
//     /* node23998 c=12.50 slack=47.84 */
//     /* node23999 c=12.50 slack=47.84 */
//     /* node24000 c=12.50 slack=47.84 */
//     /* node24001 c=12.50 slack=47.84 */
//     /* node24002 c=12.50 slack=47.84 */
//     /* node24003 c=12.50 slack=47.84 */
//     /* node24004 c=12.50 slack=47.84 */
//     /* node24005 c=12.50 slack=47.84 */
//     /* node24006 c=12.50 slack=47.84 */
//     /* node24007 c=12.50 slack=47.84 */
//     /* node24008 c=11.50 slack=48.84 */
//     /* node24009 c=11.50 slack=48.84 */
//     /* node24011 c=11.50 slack=48.84 */
//     /* node24012 c=11.50 slack=48.84 */
//     /* node24013 c=11.50 slack=48.84 */
//     /* node24014 c=11.50 slack=48.84 */
//     /* node24016 c=11.50 slack=48.84 */
//     /* node24018 c=11.50 slack=48.84 */
//     /* node24019 c=12.50 slack=47.84 */
//     /* node24020 c=12.50 slack=47.84 */
//     /* node24021 c=12.50 slack=47.84 */
//     /* node24022 c=12.50 slack=47.84 */
//     /* node24023 c=12.50 slack=47.84 */
//     /* node24024 c=12.50 slack=47.84 */
//     /* node24025 c=12.50 slack=47.84 */
//     /* node24026 c=12.50 slack=47.84 */
//     /* node24032 c=12.50 slack=47.84 */
//     /* node24033 c=12.50 slack=47.84 */
//     /* node24034 c=12.50 slack=47.84 */
//     /* node24035 c=12.50 slack=47.84 */
//     /* node24036 c=12.50 slack=47.84 */
//     /* node24044 c=11.50 slack=48.84 */
//     /* node24045 c=11.50 slack=48.84 */
//   end
// end
// --- factor stage 3/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     selected_cycles_o <= …; // sv-timing: cycle 3/8 on clk_i
//     /* node24027 c=17.00 slack=43.34 */
//   end
// end
// --- factor stage 4/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 4: no capture on this edge (slack) */
//   end
// end
// --- factor stage 5/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 5: no capture on this edge (slack) */
//   end
// end
// --- factor stage 6/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 6: no capture on this edge (slack) */
//   end
// end
// --- factor stage 7/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     groups_q <= …; // sv-timing: cycle 7/8 on clk_i
//     /* node24010 c=52.28 slack=8.06 */
//   end
// end
// --- factor stage 8/8  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     cost_q <= …; // sv-timing: cycle 8/8 on clk_i
//     service_q <= …; // sv-timing: cycle 8/8 on clk_i
//     /* node24015 c=59.30 slack=1.04 */
//     /* node24017 c=60.34 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
    // r7 R1: job-event outputs registered (one-cycle-delayed state).
    logic ready_q, busy_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ready_q <= 1'b0; busy_q <= 1'b0;
      end else begin
        ready_q <= enable_i && !flush_i && !cancel_i && state_q == IDLE;
        busy_q  <= state_q != IDLE;
      end
    end
    assign ready_o = ready_q;
    assign busy_o  = busy_q;
    always_comb begin
      case (code_i)
        POLICY_DECODE: input_group = 2'd1;
        POLICY_ROUTED: input_group = 2'd2;
        POLICY_SPARSE: input_group = 2'd3;
        default: input_group = 2'd0;
      endcase
    end
    // Chunked `eligible` & `cache_match` (eliminates 25.30-FO4 wide serial `&&` chain at L478!)
    wire m_ok = (m_i != 16'd0) && (m_i[15:9] == 7'd0) && ((m_i == 16'd256) || !m_i[8]);
    wire n_ok = (n_i != 16'd0) && (n_i[15:9] == 7'd0) && ((n_i == 16'd256) || !n_i[8]);
    wire k_ok = (k_i != 16'd0) && (k_i[15:9] == 7'd0) && ((k_i == 16'd256) || !k_i[8]);
    wire code_elig = (code_i == POLICY_BULK) || (code_i == POLICY_DECODE) ||
                     (code_i == POLICY_ROUTED) || (code_i == POLICY_SPARSE);
    wire [3:0] b_rc_sum = {1'b0, baseline_i.rows_log2} + {1'b0, baseline_i.cols_log2};
    wire [4:0] b_tot_sum= {1'b0, b_rc_sum} + {1'b0, baseline_i.reduction_log2};
    wire m_b_al = (baseline_i.rows_log2 == 3'd0) ||
                  ((baseline_i.rows_log2 == 3'd1) && !m_i[0]) ||
                  ((baseline_i.rows_log2 == 3'd2) && (m_i[1:0] == 2'd0)) ||
                  ((baseline_i.rows_log2 == 3'd3) && (m_i[2:0] == 3'd0)) ||
                  ((baseline_i.rows_log2 == 3'd4) && (m_i[3:0] == 4'd0));
    wire n_b_al = (baseline_i.cols_log2 == 3'd0) ||
                  ((baseline_i.cols_log2 == 3'd1) && !n_i[0]) ||
                  ((baseline_i.cols_log2 == 3'd2) && (n_i[1:0] == 2'd0)) ||
                  ((baseline_i.cols_log2 == 3'd3) && (n_i[2:0] == 3'd0)) ||
                  ((baseline_i.cols_log2 == 3'd4) && (n_i[3:0] == 4'd0));

    assign eligible = baseline_i.valid && policy_format_known(numfmt_i) &&
                      m_ok && n_ok && k_ok && code_elig &&
                      (baseline_i.slots_log2 >= 4'd1) && (baseline_i.slots_log2 <= 4'd9) &&
                      (baseline_i.rows_log2 <= 3'd4) && (baseline_i.cols_log2 <= 3'd4) &&
                      (b_rc_sum <= 4'd4) && (b_tot_sum == {1'b0, baseline_i.slots_log2}) &&
                      (baseline_i.element_bits_log2 == policy_element_bits_log2(numfmt_i)) &&
                      m_b_al && n_b_al;

    wire mnk_match = (m_i[8:0] == m_q) && (n_i[8:0] == n_q) && (k_i[8:0] == k_q) &&
                     (m_i[15:9] == 7'd0) && (n_i[15:9] == 7'd0) && (k_i[15:9] == 7'd0);
    assign cache_match = CacheEn && cache_valid_q && eligible && (baseline_i == base_q) &&
                         mnk_match && (numfmt_i == fmt_q) && (input_group == group_q);

    // r8 P6: one always_comb per output family -- the single block
    // composed candidate/cost/winner as a serial makespan (~96.4).
    // Family 1: candidate terms (r/c/d/ok/candidate_d).
    always_comb begin
      shape_r = '0;
      shape_c = '0;
      case (index_q)
        3'd0: begin shape_r = base_q.rows_log2; shape_c = base_q.cols_log2; end
        3'd2: shape_c = 3'd4;
        3'd3: begin shape_r = 3'd1; shape_c = 3'd3; end
        3'd4: begin shape_r = 3'd2; shape_c = 3'd2; end
        3'd5: begin shape_r = 3'd3; shape_c = 3'd1; end
        3'd6: shape_r = 3'd4;
        3'd7: begin shape_r = group_shape_q[5:3]; shape_c = group_shape_q[2:0]; end
        default: begin end
      endcase
    end
    assign d = base_q.slots_log2 - shape_sum_q;
    assign candidate_ok = r <= 3'd4 && c <= 3'd4 && shape_sum_q <= 4'd4 &&
        shape_sum_q <= base_q.slots_log2 && m_align_q[r] && n_align_q[c] &&
        (index_q == 0 || d >= FormatMinReductionLog2[int'(fmt_q)*4 +: 4]);
    always_comb begin
      candidate_d = base_q;
      if (index_q != 0) begin
        candidate_d.rows_log2 = r;
        candidate_d.cols_log2 = c;
        candidate_d.reduction_log2 = d;
        candidate_d.apply = r != 0 || c != 0;
        candidate_d.gain_16ths = reuse_gain_tab[r][c];
      end
    end

    // Family 2: cost/service terms (reads family-1 leaf wires r/c/d).
    always_comb begin
      mgroups = m_q >> r;
      ngroups = n_q >> c;
      depth = 10'd1 << d;
      tail = {1'b0, k_q} & (depth - 10'd1);
      inputs_per_group = (6'd1 << r) + (6'd1 << c);
    end
    // Independent byte and service cones; preserve the original truncations.
    // Narrow (17-bit) service arithmetic + parallel floor test:
    // ((bytes + B - 1) >> S) < step_cycles  <==>  (bytes + B - 1) < (step_cycles << S)
    // (for non-overflowing 16-bit full_service_raw), evaluated in parallel with the shift.
    // Constant 5-way shift muxes for `r_q, c_q in 0..4` + parallel `< step_scaled` (<13 FO4!)
    function automatic logic [15:0] sh16_u4(input logic [11:0] v, input logic [2:0] sh);
      unique case (sh)
        3'd0:    return {4'd0, v};
        3'd1:    return {3'd0, v, 1'b0};
        3'd2:    return {2'd0, v, 2'b0};
        3'd3:    return {1'b0, v, 3'b0};
        default: return {v, 4'b0};
      endcase
    endfunction

    // 3:2 carry-save compression for `sh16(rb, r_q) + sh16(rb, c_q) + (ReadBytesPerCycle - 1)`
    // (replaces TWO serial 16/17-bit adders with ONE 17-bit adder -> <=14.5 FO4!)
    logic [15:0] full_service_raw, tail_service_raw;
    logic [16:0] full_pad, tail_pad, step_scaled, step_thresh_p1;
    wire  [16:0] fb_r   = {1'b0, sh16_u4(rb_full_q, r_q)};
    wire  [16:0] fb_c   = {1'b0, sh16_u4(rb_full_q, c_q)};
    wire  [16:0] tb_r   = {1'b0, sh16_u4(rb_tail_q, r_q)};
    wire  [16:0] tb_c   = {1'b0, sh16_u4(rb_tail_q, c_q)};
    localparam logic [16:0] PAD_C = 17'(ReadBytesPerCycle - 1);
    assign full_bytes   = fb_r[15:0] + fb_c[15:0];
    assign tail_bytes   = tb_r[15:0] + tb_c[15:0];
    wire  [16:0] fp_xor = fb_r ^ fb_c ^ PAD_C;
    wire  [16:0] fp_car = ((fb_r & fb_c) | (fb_r & PAD_C) | (fb_c & PAD_C)) << 1;
    wire  [16:0] tp_xor = tb_r ^ tb_c ^ PAD_C;
    wire  [16:0] tp_car = ((tb_r & tb_c) | (tb_r & PAD_C) | (tb_c & PAD_C)) << 1;
    assign full_pad     = fp_xor + fp_car;
    assign tail_pad     = tp_xor + tp_car;
    assign step_cycles  = FormatStepCycles[int'(fmt_q)*4 +: 4];
    assign step_scaled  = 17'(step_cycles) << ReadShift;
    wire   step_gt_zero = (step_cycles != 4'd0);
    assign step_thresh_p1 = step_scaled - PAD_C;
    wire   full_use_step  = step_gt_zero && (17'(full_bytes) < step_thresh_p1);
    wire   tail_use_step  = step_gt_zero && (17'(tail_bytes) < step_thresh_p1);
    assign full_service_raw = 16'(full_pad >> ReadShift);
    assign tail_service_raw = 16'(tail_pad >> ReadShift);
    wire   tail_is_z        = (tail_q == '0);
    for (genvar sb = 0; sb < 2; sb++) begin : gen_ft_serv_b
      wire [7:0] st_byte = (sb == 0) ? {4'd0, step_cycles} : 8'd0;
      logic fu_b, tz_b, tu_b;
      assign fu_b = full_use_step;
      assign tz_b = tail_is_z;
      assign tu_b = tail_use_step;
      assign full_service[sb*8 +: 8] = fu_b ? st_byte : full_service_raw[sb*8 +: 8];
      assign tail_service[sb*8 +: 8] = tz_b ? 8'd0 : (tu_b ? st_byte : tail_service_raw[sb*8 +: 8]);
    end

    // Family 3: better/winner/choose (reads registered cost/candidate_ok).
    logic candidate_choose_q, best_choose_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin candidate_choose_q <= 1'b0; best_choose_q <= 1'b0; end
      else if (state_q == RANK) begin
        candidate_choose_q <= index_q != 0 && threshold_ok_q && cost_q < threshold_q;
        best_choose_q <= best_index_q != 0 && threshold_ok_q && best_cost_q < threshold_q;
      end
    end
    assign better = better_q;
    assign winner = better_q ? candidate_q : best_q;
    assign winner_index = better_q ? index_q : best_index_q;
    assign winner_cost = better_q ? cost_q : best_cost_q;
    // The evaluator charges ITSELF: a candidate must beat the baseline after
    // paying the switch cost, the 32-cycle evaluation tax and a minimum
    // margin. Without those terms it would report wins it cannot bank.
    assign choose = better_q ? candidate_choose_q : best_choose_q;
    // pragma translate_off
    always @(posedge clk_i) if (rst_ni) begin
      if (state_q == PREP) begin
        assert ({r, c} == {shape_r, shape_c} &&
            shape_sum_q == {1'b0, r} + {1'b0, c}) else $fatal(1, "r40 shape ownership");
        assert (d == base_q.slots_log2 - {1'b0, r} - {1'b0, c})
          else $fatal(1, "r40 reduction geometry");
        assert (candidate_ok == (r <= 4 && c <= 4 && int'(r) + int'(c) <= 4 &&
            int'(r) + int'(c) <= int'(base_q.slots_log2) && m_align_q[r] && n_align_q[c] &&
            (index_q == 0 || d >= FormatMinReductionLog2[int'(fmt_q)*4 +: 4])))
          else $fatal(1, "r40 candidate eligibility");
      end
      if (state_q == COMPARE)
        assert (choose == (winner_index != 0 &&
            64'(winner_cost) + 64'(SwitchCycles) + 64'(EvaluationCycles) +
            64'(MinSavingsCycles) < 64'(base_cost_q)))
          else $fatal(1, "r40 winner threshold identity");
    end
    // pragma translate_on

    // H-PT1 split of the 25-LHS evaluator state into 5 narrow independent owners (<15.5 FO4!)
    wire sc_hard_clr = flush_i || !enable_i || (!CacheEn && cancel_i);
    wire sc_soft_clr = !sc_hard_clr && cancel_i;
    wire sc_run      = !sc_hard_clr && !cancel_i;
    wire sc_idle_go  = sc_run && (state_q == IDLE) && start_i;
    wire sc_new_eval = sc_idle_go && !cache_match && eligible;
    wire sc_prep_ev  = sc_run && (state_q == PREP);
    wire sc_cost_ev  = sc_run && (state_q == COST);
    wire sc_serv_ev  = sc_run && (state_q == SERVICE) && mul_done;
    wire sc_tot_ev   = sc_run && (state_q == TOTAL)   && mul_done;
    wire sc_cmp_ev   = sc_run && (state_q == COMPARE);
    wire sc_cmp_last = sc_cmp_ev && (index_q == 3'd7);
    wire sc_cach_ev  = sc_run && (state_q == CACHED);

    // Owner 1: narrow FSM + `index_q` + `cache_valid_q` + output strobes
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_fsm
      if (!rst_ni) begin
        state_q <= IDLE; index_q <= '0; cache_valid_q <= 1'b0;
        valid_o <= 1'b0; evaluated_o <= 1'b0; cache_hit_o <= 1'b0;
      end else if (sc_hard_clr) begin
        state_q <= IDLE; index_q <= '0; cache_valid_q <= 1'b0;
        valid_o <= 1'b0; evaluated_o <= 1'b0; cache_hit_o <= 1'b0;
      end else if (sc_soft_clr) begin
        state_q <= IDLE;
        valid_o <= 1'b0; evaluated_o <= 1'b0; cache_hit_o <= 1'b0;
      end else if (testmode_i || (state_q != IDLE) || start_i) begin
        unique case (state_q)
          IDLE: if (start_i) begin
            valid_o       <= !eligible;
            evaluated_o   <= 1'b0;
            cache_hit_o   <= 1'b0;
            cache_valid_q <= cache_match;
            if (cache_match)   state_q <= CACHED;
            else if (eligible) begin index_q <= '0; state_q <= SHAPE; end
          end
          SHAPE:   state_q <= PREP;
          PREP:    state_q <= COST;
          COST:    if (mul_done) state_q <= SERVICE;
          SERVICE: if (mul_done) state_q <= TOTAL;
          TOTAL:   if (mul_done) state_q <= RANK;
          RANK:    state_q <= COMPARE;
          COMPARE: begin
            if (index_q == 3'd7) begin
              if (CacheEn) cache_valid_q <= 1'b1;
              evaluated_o <= 1'b1;
              valid_o     <= 1'b1;
              state_q     <= IDLE;
            end else begin
              index_q <= index_q + 3'd1;
              state_q <= SHAPE;
            end
          end
          CACHED: begin
            if (CacheEn) begin
              evaluated_o <= 1'b1;
              valid_o     <= 1'b1;
              cache_hit_o <= 1'b1;
            end
            state_q <= IDLE;
          end
          default: state_q <= IDLE;
        endcase
      end
    end

    // Owner 2: write-once request capture (`base_q`, `m_q`, `n_q`, `k_q`, `fmt_q`, `group_q`)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_cap
      if (!rst_ni) begin
        base_q <= '0; m_q <= '0; n_q <= '0; k_q <= '0; fmt_q <= '0; group_q <= '0;
      end else if (sc_hard_clr) begin
        base_q <= '0; m_q <= '0; n_q <= '0; k_q <= '0; fmt_q <= '0; group_q <= '0;
      end else if (sc_new_eval) begin
        base_q <= baseline_i;
        m_q <= m_i[8:0]; n_q <= n_i[8:0]; k_q <= k_i[8:0];
        fmt_q <= numfmt_i; group_q <= input_group;
      end
    end

    // Isolate `full_service_q` and `tail_service_q` into byte-sliced 8-bit flops!
    for (genvar sb = 0; sb < 2; sb++) begin : gen_ft_sq_b
      logic hc_b, ce_b;
      assign hc_b = sc_hard_clr;
      assign ce_b = sc_cost_ev;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_fts_b
        if (!rst_ni || hc_b) begin
          full_service_q[sb*8 +: 8] <= '0;
          tail_service_q[sb*8 +: 8] <= '0;
        end else if (ce_b) begin
          full_service_q[sb*8 +: 8] <= full_service[sb*8 +: 8];
          tail_service_q[sb*8 +: 8] <= tail_service[sb*8 +: 8];
        end
      end
    end

    // Owner 3: candidate & intermediate cost pipeline (`candidate_q`, `full_q`, `groups_q`, `service_q`, `cost_q`)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_cand
      if (!rst_ni || sc_hard_clr) begin
        candidate_q <= '0; candidate_ok_q <= 1'b0; full_q <= '0;
        groups_q <= '0; service_q <= '0; cost_q <= '0;
      end else begin
        if (sc_prep_ev) begin
          candidate_q    <= candidate_d;
          candidate_ok_q <= candidate_ok;
          full_q         <= k_q >> d;
        end
        if (sc_cost_ev && mul_done) groups_q <= 17'(mul_product);
        if (sc_serv_ev) service_q <= 15'(25'(mul_product) + 25'(tail_service_q));
        if (sc_tot_ev)  cost_q    <= 28'(mul_product);
      end
    end

    // Owner 4: split `base_cost_q`, byte-sliced `best_cost_q`, `best_q`, and `best_index_q` (<15 FO4!)
    wire sc_b0   = sc_cmp_ev && (index_q == 3'd0);
    wire sc_b7c  = sc_cmp_ev && (index_q == 3'd7) && CacheEn;
    wire sc_bbet = sc_cmp_ev && (index_q != 3'd0) && !((index_q == 3'd7) && CacheEn) && better;

    for (genvar b = 0; b < 4; b++) begin : gen_sc_bcost_b
      localparam int LO = b * 7;
      localparam int HI = ((LO + 6) < 28) ? (LO + 6) : 27;
      logic hc_b, b0_b, b7_b, bb_b, ch_b;
      assign hc_b = sc_hard_clr;
      assign b0_b = sc_b0;
      assign b7_b = sc_b7c;
      assign bb_b = sc_bbet;
      assign ch_b = choose;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bac_b
        if (!rst_ni)   base_cost_q[HI:LO] <= '0;
        else if (hc_b) base_cost_q[HI:LO] <= '0;
        else if (b0_b) base_cost_q[HI:LO] <= cost_q[HI:LO];
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bec_b
        if (!rst_ni)          best_cost_q[HI:LO] <= '0;
        else if (hc_b)        best_cost_q[HI:LO] <= '0;
        else if (b0_b | bb_b) best_cost_q[HI:LO] <= cost_q[HI:LO];
        else if (b7_b)        best_cost_q[HI:LO] <= ch_b ? winner_cost[HI:LO] : base_cost_q[HI:LO];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_bidx
      if (!rst_ni)                        best_index_q <= '0;
      else if (sc_hard_clr || sc_new_eval) best_index_q <= '0;
      else if (sc_b7c)                    best_index_q <= choose ? winner_index : 3'd0;
      else if (sc_bbet)                   best_index_q <= index_q;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_btop
      if (!rst_ni)          best_q <= '0;
      else if (sc_hard_clr) best_q <= '0;
      else if (sc_new_eval) best_q <= baseline_i;
      else if (sc_b7c)      best_q <= choose ? winner : base_q;
      else if (sc_bbet)     best_q <= candidate_q;
    end

    // Owner 5: A118 precomputed `winner_cost + SwitchCycles` vs `base_cost_q` before `choose` mux!
    wire [31:0] cyc_if_cand  = 32'(candidate_q != '0 ? cost_q : cost_q) + SwitchCycles + EvaluationCycles;
    wire [31:0] cyc_if_best  = 32'(best_cost_q) + SwitchCycles + EvaluationCycles;
    wire [31:0] cyc_if_base  = 32'(base_cost_q) + EvaluationCycles;
    wire [31:0] cmp_sel_cyc  = choose ? (better_q ? cyc_if_cand : cyc_if_best) : cyc_if_base;
    wire [31:0] cach_sel_cyc = 32'(best_cost_q) + ((best_index_q != 3'd0) ? SwitchCycles : 32'd0) + 32'd1;
    wire [31:0] base_cyc32   = 32'(base_cost_q);

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sc_out_meta
      if (!rst_ni) begin
        subcode_o <= '0; topology_o <= '0;
      end else if (sc_hard_clr || sc_soft_clr) begin
        subcode_o <= '0; topology_o <= '0;
      end else if (sc_idle_go) begin
        subcode_o  <= '0;
        topology_o <= baseline_i;
      end else if (sc_cmp_last) begin
        subcode_o  <= choose ? winner_index : 3'd0;
        topology_o <= choose ? winner       : base_q;
      end else if (sc_cach_ev && CacheEn) begin
        subcode_o  <= best_index_q;
        topology_o <= best_q;
      end
    end

    for (genvar b = 0; b < 4; b++) begin : gen_sc_cyc_b
      logic clr_b, cl_b, ca_b;
      assign clr_b = sc_hard_clr || sc_soft_clr || sc_idle_go;
      assign cl_b  = sc_cmp_last;
      assign ca_b  = sc_cach_ev && CacheEn;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_cyc_b
        if (!rst_ni) begin
          baseline_cycles_o[b*8 +: 8] <= '0;
          selected_cycles_o[b*8 +: 8] <= '0;
        end else if (clr_b) begin
          baseline_cycles_o[b*8 +: 8] <= '0;
          selected_cycles_o[b*8 +: 8] <= '0;
        end else if (cl_b) begin
          baseline_cycles_o[b*8 +: 8] <= base_cyc32[b*8 +: 8];
          selected_cycles_o[b*8 +: 8] <= cmp_sel_cyc[b*8 +: 8];
        end else if (ca_b) begin
          baseline_cycles_o[b*8 +: 8] <= base_cyc32[b*8 +: 8];
          selected_cycles_o[b*8 +: 8] <= cach_sel_cyc[b*8 +: 8];
        end
      end
    end
  end else begin : gen_off
    assign ready_o = 1'b0;
    assign busy_o = 1'b0;
    assign valid_o = 1'b0;
    assign evaluated_o = 1'b0;
    assign cache_hit_o = 1'b0;
    assign subcode_o = '0;
    assign topology_o = '0;
    assign baseline_cycles_o = '0;
    assign selected_cycles_o = '0;
  end
endmodule
