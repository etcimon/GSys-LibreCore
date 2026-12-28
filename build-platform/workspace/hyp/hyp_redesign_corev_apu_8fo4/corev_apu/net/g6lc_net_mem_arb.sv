// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Two-client arbiter for the leaf-level exact-length network memory port.

module g6lc_net_mem_arb #(
  parameter integer ReadDepth = 8,
  parameter integer BurstHold = 4,
  parameter bit     OutPipeEn = 1'b0
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        a_req_valid_i,
    output logic        a_req_ready_o,
    input  logic        a_req_write_i,
    input  logic [63:0] a_addr_i,
    input  logic [2:0]  a_len_i,
    input  logic [63:0] a_wdata_i,
    input  logic [7:0]  a_wstrb_i,
    output logic        a_rsp_valid_o,
    output logic [63:0] a_rsp_data_o,

    input  logic        b_req_valid_i,
    output logic        b_req_ready_o,
    input  logic        b_req_write_i,
    input  logic [63:0] b_addr_i,
    input  logic [2:0]  b_len_i,
    input  logic [63:0] b_wdata_i,
    input  logic [7:0]  b_wstrb_i,
    output logic        b_rsp_valid_o,
    output logic [63:0] b_rsp_data_o,

    output logic        mem_req_valid_o,
    input  logic        mem_req_ready_i,
    output logic        mem_req_write_o,
    output logic [63:0] mem_addr_o,
    output logic [2:0]  mem_len_o,
    output logic [63:0] mem_wdata_o,
    output logic [7:0]  mem_wstrb_o,
    input  logic        mem_rsp_valid_i,
    input  logic [63:0] mem_rdata_i
);

  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);
  localparam logic [3:0]    BurstHoldCount = 4'(BurstHold);

  logic turn_q, last_is_a_q, last_write_q;
  logic [63:0] last_addr_next_q;
  logic [3:0]  burst_cnt_q;
  logic [ReadDepth-1:0] owner_q, wr_owner_q;
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q, wr_wptr_q, wr_rptr_q;
  logic [PtrW:0]   rd_count_q, wr_count_q;
  logic read_full_q, write_full_q, rd_nz_q, wr_nz_q, burst_hold_ok_q;

  wire allow_write = !write_full_q && (!OutPipeEn || !rd_nz_q);
  wire allow_read  = !read_full_q  && (!OutPipeEn || !wr_nz_q);
  wire a_ok        = a_req_valid_i && (a_req_write_i ? allow_write : allow_read);
  wire b_ok        = b_req_valid_i && (b_req_write_i ? allow_write : allow_read);
  wire prefer_write= wr_nz_q && !rd_nz_q;
  wire prefer_read = rd_nz_q && !wr_nz_q;

  wire a_addr_eq = (a_addr_i[15:0]  == last_addr_next_q[15:0])  &&
                   (a_addr_i[31:16] == last_addr_next_q[31:16]) &&
                   (a_addr_i[47:32] == last_addr_next_q[47:32]) &&
                   (a_addr_i[63:48] == last_addr_next_q[63:48]);
  wire b_addr_eq = (b_addr_i[15:0]  == last_addr_next_q[15:0])  &&
                   (b_addr_i[31:16] == last_addr_next_q[31:16]) &&
                   (b_addr_i[47:32] == last_addr_next_q[47:32]) &&
                   (b_addr_i[63:48] == last_addr_next_q[63:48]);
  wire hold_a = (BurstHold > 1) && burst_hold_ok_q && last_is_a_q  && a_ok && (a_req_write_i == last_write_q) && a_addr_eq;
  wire hold_b = (BurstHold > 1) && burst_hold_ok_q && !last_is_a_q && b_ok && (b_req_write_i == last_write_q) && b_addr_eq;

  wire ab_diff_rw = a_req_write_i ^ b_req_write_i;
  wire pref_a_win = ab_diff_rw && ((prefer_write && a_req_write_i) || (prefer_read && !a_req_write_i));
  wire pref_b_win = ab_diff_rw && ((prefer_write && b_req_write_i) || (prefer_read && !b_req_write_i));
  wire tie_a_win  = pref_a_win || (!pref_b_win && turn_q);
  wire select_a   = hold_a || (!hold_b && (a_ok ? (!b_ok || tie_a_win) : (!b_ok && a_req_valid_i && (!b_req_valid_i || turn_q))));

  wire sel_valid = a_ok || b_ok;
  wire sel_write = select_a ? a_req_write_i : b_req_write_i;
  wire [2:0] sel_len   = select_a ? a_len_i   : b_len_i;
  wire [7:0] sel_wstrb = select_a ? a_wstrb_i : b_wstrb_i;

  // A146 per-byte replicated `select_a` on 64-bit `sel_addr` and `sel_wdata`
  // (breaks 145-load broadcast on `select_a` -> <12.5 FO4!)
  logic [63:0] sel_addr, sel_wdata;
  for (genvar b = 0; b < 8; b++) begin : gen_sel_b
    logic sa_a, sa_d;
    assign sa_a = select_a;
    assign sa_d = select_a;
    assign sel_addr[b*8 +: 8]  = sa_a ? a_addr_i[b*8 +: 8]  : b_addr_i[b*8 +: 8];
    assign sel_wdata[b*8 +: 8] = sa_d ? a_wdata_i[b*8 +: 8] : b_wdata_i[b*8 +: 8];
  end

  logic pipe_ready;
  generate
    if (OutPipeEn) begin : gen_out_pipe
      logic        op_v_q, op_w_q;
      logic [63:0] op_addr_q, op_wdata_q;
      logic [2:0]  op_len_q;
      logic [7:0]  op_wstrb_q;
      assign pipe_ready      = !op_v_q || mem_req_ready_i;
      assign mem_req_valid_o = op_v_q;
      assign mem_req_write_o = op_w_q;
      assign mem_addr_o      = op_addr_q;
      assign mem_len_o       = op_len_q;
      assign mem_wdata_o     = op_wdata_q;
      assign mem_wstrb_o     = op_wstrb_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_out_pipe_meta
        if (!rst_ni) begin
          op_v_q <= 1'b0; op_w_q <= 1'b0; op_len_q <= 3'd0; op_wstrb_q <= 8'h0;
        end else if (pipe_ready) begin
          op_v_q <= sel_valid;
          if (sel_valid) begin
            op_w_q <= sel_write; op_len_q <= sel_len; op_wstrb_q <= sel_wstrb;
          end
        end
      end
      for (genvar b = 0; b < 8; b++) begin : gen_op_b
        logic pe_b;
        assign pe_b = pipe_ready && sel_valid;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_op_ad
          if (!rst_ni)   begin op_addr_q[b*8 +: 8] <= '0; op_wdata_q[b*8 +: 8] <= '0; end
          else if (pe_b) begin op_addr_q[b*8 +: 8] <= sel_addr[b*8 +: 8]; op_wdata_q[b*8 +: 8] <= sel_wdata[b*8 +: 8]; end
        end
      end
    end else begin : gen_comb_out
      assign pipe_ready      = mem_req_ready_i;
      assign mem_req_valid_o = sel_valid;
      assign mem_req_write_o = sel_write;
      assign mem_addr_o      = sel_addr;
      assign mem_len_o       = sel_len;
      assign mem_wdata_o     = sel_wdata;
      assign mem_wstrb_o     = sel_wstrb;
    end
  endgenerate

  assign a_req_ready_o = pipe_ready &&  select_a && sel_valid;
  assign b_req_ready_o = pipe_ready && !select_a && sel_valid;
  wire req_fire   = sel_valid && pipe_ready;
  wire read_fire  = req_fire && !sel_write;
  wire write_fire = req_fire &&  sel_write;

  wire write_rsp = mem_rsp_valid_i && wr_nz_q;
  wire read_rsp  = mem_rsp_valid_i && !wr_nz_q && rd_nz_q;

  // H-PT2 one-hot owner lookup + stationary per-slot writes
  logic [ReadDepth-1:0] rd_r_oh, wr_r_oh;
  for (genvar e = 0; e < ReadDepth; e++) begin : gen_own_oh
    assign rd_r_oh[e] = (rd_rptr_q == PtrW'(e));
    assign wr_r_oh[e] = (wr_rptr_q == PtrW'(e));
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_own_e
      if (!rst_ni) begin
        owner_q[e]    <= 1'b0;
        wr_owner_q[e] <= 1'b0;
      end else begin
        if (read_fire  && (rd_wptr_q == PtrW'(e))) owner_q[e]    <= !select_a;
        if (write_fire && (wr_wptr_q == PtrW'(e))) wr_owner_q[e] <= !select_a;
      end
    end
  end
  wire rd_own_b = |(rd_r_oh & owner_q);
  wire wr_own_b = |(wr_r_oh & wr_owner_q);

  assign a_rsp_valid_o = (read_rsp && !rd_own_b) || (write_rsp && !wr_own_b);
  assign b_rsp_valid_o = (read_rsp &&  rd_own_b) || (write_rsp &&  wr_own_b);
  assign a_rsp_data_o  = mem_rdata_i;
  assign b_rsp_data_o  = mem_rdata_i;

  // A118 PushSelect on `last_addr_next_q`: precompute `a_addr + 8` and `b_addr + 8`
  // in parallel with `select_a`!
  wire [63:0] a_addr_p8 = a_addr_i + 64'd8;
  wire [63:0] b_addr_p8 = b_addr_i + 64'd8;
  for (genvar b = 0; b < 8; b++) begin : gen_last_ad_b
    logic rf_b, sa_b;
    assign rf_b = req_fire;
    assign sa_b = select_a;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_la_b
      if (!rst_ni)   last_addr_next_q[b*8 +: 8] <= '0;
      else if (rf_b) last_addr_next_q[b*8 +: 8] <= sa_b ? a_addr_p8[b*8 +: 8] : b_addr_p8[b*8 +: 8];
    end
  end

  wire [PtrW-1:0] rd_w_nxt = (rd_wptr_q == PtrW'(ReadDepth - 1)) ? '0 : (rd_wptr_q + 1'b1);
  wire [PtrW-1:0] rd_r_nxt = (rd_rptr_q == PtrW'(ReadDepth - 1)) ? '0 : (rd_rptr_q + 1'b1);
  wire [PtrW-1:0] wr_w_nxt = (wr_wptr_q == PtrW'(ReadDepth - 1)) ? '0 : (wr_wptr_q + 1'b1);
  wire [PtrW-1:0] wr_r_nxt = (wr_rptr_q == PtrW'(ReadDepth - 1)) ? '0 : (wr_rptr_q + 1'b1);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_arb_meta
    if (!rst_ni) begin
      turn_q <= 1'b1; last_is_a_q <= 1'b0; last_write_q <= 1'b0;
      burst_cnt_q <= 4'd0; burst_hold_ok_q <= 1'b0;
    end else if (req_fire) begin
      turn_q       <= !select_a;
      last_is_a_q  <= select_a;
      last_write_q <= sel_write;
      if ((select_a && hold_a) || (!select_a && hold_b)) begin
        burst_cnt_q     <= burst_cnt_q + 4'd1;
        burst_hold_ok_q <= ((burst_cnt_q + 4'd1) < BurstHoldCount);
      end else begin
        burst_cnt_q     <= 4'd1;
        burst_hold_ok_q <= (4'd1 < BurstHoldCount);
      end
    end else if (!sel_valid) begin
      burst_cnt_q     <= 4'd0;
      burst_hold_ok_q <= 1'b0;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_q
    if (!rst_ni) begin
      rd_wptr_q <= '0; rd_rptr_q <= '0; rd_count_q <= '0;
      read_full_q <= 1'b0; rd_nz_q <= 1'b0;
    end else begin
      if (read_fire) rd_wptr_q <= rd_w_nxt;
      if (read_rsp)  rd_rptr_q <= rd_r_nxt;
      unique case ({read_fire, read_rsp})
        2'b10: begin
          rd_count_q  <= rd_count_q + 1'b1;
          read_full_q <= ((rd_count_q + 1'b1) == ReadDepthCount);
          rd_nz_q     <= 1'b1;
        end
        2'b01: begin
          rd_count_q  <= rd_count_q - 1'b1;
          read_full_q <= 1'b0;
          rd_nz_q     <= (rd_count_q != (PtrW+1)'(1));
        end
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_q
    if (!rst_ni) begin
      wr_wptr_q <= '0; wr_rptr_q <= '0; wr_count_q <= '0;
      write_full_q <= 1'b0; wr_nz_q <= 1'b0;
    end else begin
      if (write_fire) wr_wptr_q <= wr_w_nxt;
      if (write_rsp)  wr_rptr_q <= wr_r_nxt;
      unique case ({write_fire, write_rsp})
        2'b10: begin
          wr_count_q   <= wr_count_q + 1'b1;
          write_full_q <= ((wr_count_q + 1'b1) == ReadDepthCount);
          wr_nz_q      <= 1'b1;
        end
        2'b01: begin
          wr_count_q   <= wr_count_q - 1'b1;
          write_full_q <= 1'b0;
          wr_nz_q      <= (wr_count_q != (PtrW+1)'(1));
        end
        default: ;
      endcase
    end
  end

endmodule
