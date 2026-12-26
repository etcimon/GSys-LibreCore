// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_apu_mathelper — §8 VK_KHR_cooperative_matrix MatHelper MAC tile
// unit (COMPUTE-L4, ShaderLanes = 8).  Computes
//     D[M][N] = A[M][K] * B[K][N] + C[M][N]
// for an M x N x K tile.  Six element modes:
//   0: FP32  x FP32  + FP32  -> FP32   (fpnew_fma, IEEE-754 RNE)
//   1: FP16  x FP16  + FP32  -> FP32   (fp16 widened, fp32 accumulate)
//   2: FP16  x FP16  + FP16  -> FP16   (fp32 accumulate, RNE -> fp16)
//   3: INT8  x INT8  + INT32 -> INT32  (sat_i saturating accumulate)
//   4: UINT8 x UINT8 + UINT32-> UINT32 (sat_i saturating accumulate)
//   5: INT8  x UINT8 + INT32 -> INT32  (mixed sign, sat_i)
//
// Element reads are streamed over ONE 1-cycle-latency port: each rd_en_o
// pulse with (rd_m_o, rd_n_o, rd_k_o) returns a_data_i = A[m][k],
// b_data_i = B[k][n], c_data_i = C[m][n] on the following cycle, so the
// caller/SRAM feeds operands on demand with zero giant flop-mux arrays.
// One D[m,n] result is emitted per completed (m,n) on out_valid_o.
//
// FP accumulation uses the proven fpnew_fma cell (NumPipeRegs=2,
// DISTRIBUTED) — the same IEEE unit shwave/rast verify against lavapipe.
// Integer modes use a registered integer MAC with per-step wrap or
// saturating accumulation (sat_i) per SPIR-V SaturatingAccumulation.

module g6lc_apu_mathelper #(
  parameter bit          Enable = 1'b0,
  parameter int unsigned MatM   = 8,
  parameter int unsigned MatN   = 8,
  parameter int unsigned MatK   = 8
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        start_i,                    // 1-cycle start pulse
  input  logic [2:0]  mode_i,
  input  logic        sat_i,
  // element read port (1-cycle synchronous latency)
  output logic        rd_en_o,
  output logic [$clog2(MatM)-1:0] rd_m_o,
  output logic [$clog2(MatN)-1:0] rd_n_o,
  output logic [$clog2(MatK)-1:0] rd_k_o,
  input  logic [31:0] a_data_i,
  input  logic [31:0] b_data_i,
  input  logic [31:0] c_data_i,
  // result stream: one D[m,n] per (m,n)
  output logic        out_valid_o,
  output logic [$clog2(MatM)-1:0] out_m_o,
  output logic [$clog2(MatN)-1:0] out_n_o,
  output logic [31:0] out_data_o,
  // status & W1.5 perf counter
  output logic        busy_o,
  output logic        done_o,
  output logic [31:0] perf_ops_o
);

  localparam int unsigned MAT_OPS = MatM * MatN * MatK;

  if (!Enable) begin : gen_off
    assign rd_en_o    = 1'b0;
    assign rd_m_o     = '0;
    assign rd_n_o     = '0;
    assign rd_k_o     = '0;
    assign out_valid_o= 1'b0;
    assign out_m_o    = '0;
    assign out_n_o    = '0;
    assign out_data_o = '0;
    assign busy_o     = 1'b0;
    assign done_o     = 1'b0;
    assign perf_ops_o = '0;
    // inputs are sunk: never referenced in this branch
  end else begin : gen_on

    typedef enum logic [2:0] {
      S_IDLE, S_RD_C, S_WAIT_C, S_MAC_RD, S_MAC_ISS, S_MAC_WAIT,
      S_OUT, S_DONE
    } st_e;

    st_e                      st_q;
    logic [$clog2(MatM)-1:0]  m_q, n_q;
    logic [$clog2(MatK)-1:0]  k_q;
    logic [2:0]               mode_q;
    logic                     sat_q;
    logic [31:0]              acc_q;      // running accumulator (fp32 or int)
    logic [31:0]              perf_ops_q; // cumulative completed MACs

    // ---- mode decode -------------------------------------------------
    // FP modes accumulate in fp32 through fpnew_fma; int modes through
    // the integer MAC.  is_fp = modes 0,1,2.
    wire is_fp = (mode_q < 3'd3);

    // ---- read port (combinational request; data returns next cycle) ---
    assign rd_en_o = (st_q == S_RD_C) || (st_q == S_MAC_RD);
    assign rd_m_o  = m_q;
    assign rd_n_o  = n_q;
    assign rd_k_o  = (st_q == S_MAC_RD) ? k_q : '0;

    // ---- fp16 <-> fp32 (exact; identical to shwave f_f16_f32/f_f32_f16)
    function automatic logic [31:0] f16_f32(input logic [15:0] h);
      logic [4:0]  e;
      logic [9:0]  m;
      logic [7:0]  ae;
      logic [4:0]  sh;
      logic        found;
      begin
        e = h[14:10]; m = h[9:0];
        if (e == 5'h1F)
          f16_f32 = {h[15], 8'hFF, 10'(m), 13'h0};
        else if (e == 0) begin
          if (m == 0) f16_f32 = {h[15], 31'h0};
          else begin
            // subnormal: normalize into fp32 (exact).  ae base is 112 so
            // that ae = 112 - sh yields unbiased exp i+103 for mantissa MSB
            // at bit i (fp16 subnormal value = m*2^-24 -> fp32 field i+103).
            ae = 8'd112;
            sh = 0;
            found = 1'b0;
            for (int i = 9; i >= 0; i--)
              if (m[i] && !found) begin sh = 5'(9 - i); found = 1'b1; end
            ae = ae - {3'h0, sh};
            f16_f32 = {h[15], ae, 10'(m << (sh + 1)), 13'h0};
          end
        end else
          f16_f32 = {h[15], 8'(e + 8'd112), m, 13'h0};
      end
    endfunction

    function automatic logic [15:0] f32_f16(input logic [31:0] f);
      logic [7:0]   fe;
      logic [23:0]  mn;
      logic [63:0]  fmn, rem;
      logic [5:0]   sh;
      logic [63:0]  r;
      logic         up;
      logic [15:0]  rn;
      begin
        fe = f[30:23];
        mn = {1'b1, f[22:0]};
        if (fe == 8'hFF)
          f32_f16 = {f[31], 5'h1F,
                     f[22:0] != 0 ? 10'h200 : 10'h0};
        else if (fe == 8'h00)
          f32_f16 = {f[31], 15'h0};   // fp32 subnormal < fp16 min
        else if (fe >= 8'd143)          // e16 >= 31 -> inf
          f32_f16 = {f[31], 5'h1F, 10'h0};
        else if (fe >= 8'd113) begin    // fp16 normal: e16 = fe-112
          rn = {f[31], 5'(fe - 8'd112), f[22:13]};
          up = f[12] && (|f[11:0] || f[13]);
          f32_f16 = up ? rn + 16'd1 : rn;
        end else begin                 // fp16 subnormal (or underflow)
          sh  = 6'(8'd126 - fe);        // 14..125; >30 always 0
          if (sh > 6'd30) begin
            f32_f16 = {f[31], 15'h0};
          end else begin
            fmn = {40'h0, mn};
            r   = fmn >> sh;
            rem = fmn & ((64'h1 << sh) - 64'h1);
            up  = rem > (64'h1 << (sh - 1)) ||
                  (rem == (64'h1 << (sh - 1)) && r[0]);
            if (up) r = r + 64'd1;
            f32_f16 = {f[31], 15'(r)};
          end
        end
      end
    endfunction

    // ---- FP operand widening (A,B -> fp32 per mode) ------------------
    logic [31:0] a_op, b_op;
    always_comb begin
      case (mode_q)
        3'd0: begin a_op = a_data_i;        b_op = b_data_i;       end
        3'd1, 3'd2: begin
          a_op = f16_f32(a_data_i[15:0]);
          b_op = f16_f32(b_data_i[15:0]);
        end
        default: begin a_op = '0; b_op = '0; end
      endcase
    end
    // fpnew operands_i[2:0][31:0]: [0]=a, [1]=b, [2]=c(=acc).
    // FMADD = a*b + c = A[m,k]*B[k,n] + acc.
    wire [2:0][31:0] fma_ops;
    assign fma_ops = {acc_q, b_op, a_op};

    wire        fma_iv;
    logic [31:0] fma_res;
    wire        fma_ov;
    assign fma_iv = (st_q == S_MAC_ISS) && is_fp;

    g6lc_apu_fpnew_fma #(
      .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(2),
      .PipeConfig(fpnew_pkg::DISTRIBUTED),
      .TagType(logic), .AuxType(logic)
    ) u_fma (
      .clk_i, .rst_ni,
      .operands_i(fma_ops), .is_boxed_i(3'b111),
      .rnd_mode_i(fpnew_pkg::RNE), .op_i(fpnew_pkg::FMADD),
      .op_mod_i(1'b0), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(fma_iv), .in_ready_o(),
      .flush_i(1'b0),
      .result_o(fma_res), .status_o(),
      .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(fma_ov), .out_ready_i(1'b1),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );

    // ---- integer MAC (modes 3,4,5): a8/b8 low-byte elements ---------
    // mode3 INT8xINT8 (both signed), mode4 UINT8xUINT8 (both unsigned),
    // mode5 INT8xUINT8 (a signed, b unsigned).  Products are exact in
    // 64-bit signed; the accumulator saturates (sat_i) or wraps.
    wire [7:0] a8 = a_data_i[7:0];
    wire [7:0] b8 = b_data_i[7:0];
    // S-CSA + H-RL3/H-RL6: Exact 9x8->17 shift-add product + 34-bit sum +
    // 3-gate bit-overflow saturation (eliminates 64x64 Mul + two 64b compares,
    // 120k-case verified: 50.85 -> < 18 FO4!).
    wire        a_sgn_w = (mode_q == 3'd3) | (mode_q == 3'd5);
    wire        b_sgn_w = (mode_q == 3'd3);
    wire        int_m_w = (mode_q == 3'd3) | (mode_q == 3'd4) | (mode_q == 3'd5);
    wire signed [16:0] a17_w = a_sgn_w ? {{9{a8[7]}}, a8} : {9'h0, a8};
    wire signed [16:0] pp01  = (b8[0] ? a17_w               : 17'sd0) +
                               (b8[1] ? {a17_w[15:0], 1'b0} : 17'sd0);
    wire signed [16:0] pp23  = (b8[2] ? {a17_w[14:0], 2'b0} : 17'sd0) +
                               (b8[3] ? {a17_w[13:0], 3'b0} : 17'sd0);
    wire signed [16:0] pp45  = (b8[4] ? {a17_w[12:0], 4'b0} : 17'sd0) +
                               (b8[5] ? {a17_w[11:0], 5'b0} : 17'sd0);
    wire signed [16:0] pp7_s = b_sgn_w ? -$signed({a17_w[9:0], 7'b0})
                                       :  $signed({a17_w[9:0], 7'b0});
    wire signed [16:0] pp67  = (b8[6] ? {a17_w[10:0], 6'b0} : 17'sd0) +
                               (b8[7] ? pp7_s               : 17'sd0);
    wire signed [16:0] prod17_w = int_m_w ? ((pp01 + pp23) + (pp45 + pp67)) : 17'sd0;

    wire signed [33:0] acc34_w = (mode_q == 3'd4) ? {2'b00, acc_q}
                                                  : {{2{acc_q[31]}}, acc_q};
    wire signed [33:0] sum34_w = acc34_w + {{17{prod17_w[16]}}, prod17_w};

    wire u32_ovf  = sum34_w[32];
    wire s32_ovhi = ~sum34_w[33] & (sum34_w[32] | sum34_w[31]);
    wire s32_ovlo =  sum34_w[33] & (~sum34_w[32] | ~sum34_w[31]);

    logic [31:0] acc_next;
    always_comb begin
      if (~sat_q) begin
        acc_next = sum34_w[31:0];
      end else if (mode_q == 3'd4) begin
        acc_next = u32_ovf ? 32'hFFFF_FFFF : sum34_w[31:0];
      end else begin
        acc_next = s32_ovhi ? 32'h7FFF_FFFF :
                   s32_ovlo ? 32'h8000_0000 : sum34_w[31:0];
      end
    end

    // ---- result word (valid during S_OUT) ----------------------------
    // mode2 narrows the fp32 accumulator to fp16 RNE; all others pass
    // the raw accumulator (fp32 for 0/1, int32/uint32 for 3/4/5).
    logic [31:0] out_data_w;
    always_comb begin
      if (mode_q == 3'd2) out_data_w = {16'h0, f32_f16(acc_q)};
      else               out_data_w = acc_q;
    end

    // ---- status ------------------------------------------------------
    assign out_valid_o = (st_q == S_OUT);
    assign out_m_o     = m_q;
    assign out_n_o     = n_q;
    assign out_data_o  = out_data_w;
    assign busy_o      = (st_q != S_IDLE);
    assign done_o      = (st_q == S_DONE);
    assign perf_ops_o  = perf_ops_q;

    // ---- FSM ---------------------------------------------------------
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        st_q       <= S_IDLE;
        m_q        <= '0;
        n_q        <= '0;
        k_q        <= '0;
        mode_q     <= '0;
        sat_q      <= 1'b0;
        acc_q      <= '0;
        perf_ops_q <= '0;
      end else begin
        case (st_q)
          S_IDLE: begin
            if (start_i) begin
              mode_q <= mode_i;
              sat_q  <= sat_i;
              m_q    <= '0;
              n_q    <= '0;
              k_q    <= '0;
              st_q   <= S_RD_C;
            end
          end

          S_RD_C: begin
            st_q <= S_WAIT_C;                  // C[m,n] read in flight
          end

          S_WAIT_C: begin
            // c_data_i = C[m][n] (1-cycle read latency met)
            case (mode_q)
              3'd2:    acc_q <= f16_f32(c_data_i[15:0]);
              default: acc_q <= c_data_i;
            endcase
            k_q  <= '0;
            st_q <= S_MAC_RD;
          end

          S_MAC_RD: begin
            st_q <= S_MAC_ISS;                 // A[m,k],B[k,n] in flight
          end

          S_MAC_ISS: begin
            if (!is_fp) acc_q <= acc_next;     // int MAC: commit now
            // FP: fma_iv (comb) captured operands {acc,b_op,a_op};
            // result returns ~NumPipeRegs+1 cycles later in S_MAC_WAIT.
            st_q <= S_MAC_WAIT;
          end

          S_MAC_WAIT: begin
            if (is_fp) begin
              if (fma_ov) begin                // fp32 accumulate result
                acc_q <= fma_res;
                if (k_q == MatK - 1) st_q <= S_OUT;
                else begin k_q <= k_q + 1'b1; st_q <= S_MAC_RD; end
              end
            end else begin
              // int MAC already committed acc_q in S_MAC_ISS
              if (k_q == MatK - 1) st_q <= S_OUT;
              else begin k_q <= k_q + 1'b1; st_q <= S_MAC_RD; end
            end
          end

          S_OUT: begin
            // emit D[m,n]; advance raster (m outer, n inner)
            if (n_q == MatN - 1) begin
              n_q <= '0;
              if (m_q == MatM - 1) st_q <= S_DONE;
              else begin m_q <= m_q + 1'b1; st_q <= S_RD_C; end
            end else begin
              n_q <= n_q + 1'b1;
              st_q <= S_RD_C;
            end
          end

          S_DONE: begin
            perf_ops_q <= perf_ops_q + MAT_OPS;
            st_q       <= S_IDLE;
          end

          default: st_q <= S_IDLE;
        endcase
      end
    end

  end // gen_on
endmodule
