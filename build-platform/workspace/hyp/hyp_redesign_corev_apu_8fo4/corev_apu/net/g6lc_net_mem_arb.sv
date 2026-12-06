// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Two-client arbiter for the leaf-level exact-length network memory port.
// Read data returns in request order on the fixed-ID downstream DMA port.
// Small owner FIFOs therefore permit multiple pipelined reads and writes.
// Completion responses return in request order on the serialized downstream
// DMA path and are routed back to the requesting client. Round-robin turns
// prevent permanent starvation.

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
  localparam logic [3:0] BurstHoldCount = 4'(BurstHold);

  logic turn_q;
  logic last_is_a_q;
  logic last_write_q;
  logic [63:0] last_addr_next_q;
  logic [3:0] burst_cnt_q;
  logic owner_q [ReadDepth];
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic read_full, write_full, select_a, req_is_read, req_fire, read_fire, write_fire, read_rsp, write_rsp;
  logic a_ok, b_ok, hold_a, hold_b, prefer_write, prefer_read;
  logic wr_owner_q [ReadDepth];
  logic [PtrW-1:0] wr_wptr_q, wr_rptr_q;
  logic [PtrW:0] wr_count_q;
  // A134 companion flags registered alongside rd_count_q/wr_count_q/burst_cnt_q
  // so a_ok/b_ok/hold_a/hold_b/sel_valid start directly at 0-FO4 flops.
  logic read_full_q, write_full_q, rd_nz_q, wr_nz_q, burst_hold_ok_q;

  // Mutual exclusion of in-flight reads & writes prevents OutPipeEn=1 from
  // overlapping rd_count_q and wr_count_q and misrouting read_rsp as write_rsp.
  wire allow_write = !write_full_q && (!OutPipeEn || !rd_nz_q);
  wire allow_read  = !read_full_q  && (!OutPipeEn || !wr_nz_q);
  assign read_full = read_full_q;
  assign write_full = write_full_q;
  assign a_ok = a_req_valid_i && (a_req_write_i ? allow_write : allow_read);
  assign b_ok = b_req_valid_i && (b_req_write_i ? allow_write : allow_read);
  assign prefer_write = wr_nz_q && !rd_nz_q;
  assign prefer_read  = rd_nz_q && !wr_nz_q;
  // Split 64-bit address equality into 4 parallel 16-bit comparators (A140).
  wire a_addr_eq = (a_addr_i[15:0]  == last_addr_next_q[15:0])  &&
                   (a_addr_i[31:16] == last_addr_next_q[31:16]) &&
                   (a_addr_i[47:32] == last_addr_next_q[47:32]) &&
                   (a_addr_i[63:48] == last_addr_next_q[63:48]);
  wire b_addr_eq = (b_addr_i[15:0]  == last_addr_next_q[15:0])  &&
                   (b_addr_i[31:16] == last_addr_next_q[31:16]) &&
                   (b_addr_i[47:32] == last_addr_next_q[47:32]) &&
                   (b_addr_i[63:48] == last_addr_next_q[63:48]);
  assign hold_a = (BurstHold > 1) && burst_hold_ok_q &&
                  last_is_a_q && a_ok && (a_req_write_i == last_write_q) && a_addr_eq;
  assign hold_b = (BurstHold > 1) && burst_hold_ok_q &&
                  !last_is_a_q && b_ok && (b_req_write_i == last_write_q) && b_addr_eq;

  // Flat boolean select_a (eliminates 7-deep if/else-if chain) + direct sel_valid
  wire ab_diff_rw = a_req_write_i ^ b_req_write_i;
  wire pref_a_win = ab_diff_rw && ((prefer_write && a_req_write_i) || (prefer_read && !a_req_write_i));
  wire pref_b_win = ab_diff_rw && ((prefer_write && b_req_write_i) || (prefer_read && !b_req_write_i));
  wire tie_a_win  = pref_a_win || (!pref_b_win && turn_q);
  assign select_a = hold_a || (!hold_b && (a_ok ? (!b_ok || tie_a_win) : (!b_ok && a_req_valid_i && (!b_req_valid_i || turn_q))));
  assign req_is_read = select_a ? !a_req_write_i : !b_req_write_i;
  // Exact identity: sel_valid == (a_ok || b_ok), decoupling valid from select_a!
  wire sel_valid = a_ok || b_ok;
  wire        sel_write = select_a ? a_req_write_i : b_req_write_i;
  wire [63:0] sel_addr  = select_a ? a_addr_i      : b_addr_i;
  wire [2:0]  sel_len   = select_a ? a_len_i       : b_len_i;
  wire [63:0] sel_wdata = select_a ? a_wdata_i     : b_wdata_i;
  wire [7:0]  sel_wstrb = select_a ? a_wstrb_i     : b_wstrb_i;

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
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_out_pipe
        if (!rst_ni) begin
          op_v_q <= 1'b0; op_w_q <= 1'b0; op_addr_q <= 64'h0;
          op_len_q <= 3'd0; op_wdata_q <= 64'h0; op_wstrb_q <= 8'h0;
        end else if (pipe_ready) begin
          op_v_q <= sel_valid;
          if (sel_valid) begin
            op_w_q <= sel_write; op_addr_q <= sel_addr;
            op_len_q <= sel_len; op_wdata_q <= sel_wdata; op_wstrb_q <= sel_wstrb;
          end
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

  assign a_req_ready_o = pipe_ready && select_a && sel_valid;
  assign b_req_ready_o = pipe_ready && !select_a && sel_valid;
  assign req_fire = sel_valid && pipe_ready;
  assign read_fire = req_fire && !sel_write;
  assign write_fire = req_fire && sel_write;
  assign write_rsp = mem_rsp_valid_i && (wr_count_q != 0);
  assign read_rsp = mem_rsp_valid_i && (wr_count_q == 0) && (rd_count_q != 0);

  assign a_rsp_valid_o = (read_rsp && !owner_q[rd_rptr_q]) || (write_rsp && !wr_owner_q[wr_rptr_q]);
  assign b_rsp_valid_o = (read_rsp && owner_q[rd_rptr_q]) || (write_rsp && wr_owner_q[wr_rptr_q]);
  assign a_rsp_data_o = mem_rdata_i;
  assign b_rsp_data_o = mem_rdata_i;

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      turn_q <= 1'b1;
      last_is_a_q <= 1'b0;
      last_write_q <= 1'b0;
      last_addr_next_q <= 64'h0;
      burst_cnt_q <= 4'd0;
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      wr_wptr_q <= '0;
      wr_rptr_q <= '0;
      wr_count_q <= '0;
      read_full_q <= 1'b0;
      write_full_q <= 1'b0;
      rd_nz_q <= 1'b0;
      wr_nz_q <= 1'b0;
      burst_hold_ok_q <= 1'b0;
    end else begin
      if (req_fire) begin
        turn_q <= !select_a;
        last_is_a_q <= select_a;
        last_write_q <= sel_write;
        last_addr_next_q <= sel_addr + 64'd8;
        if ((select_a && hold_a) || (!select_a && hold_b)) begin
          burst_cnt_q <= burst_cnt_q + 4'd1;
          burst_hold_ok_q <= ((burst_cnt_q + 4'd1) < BurstHoldCount);
        end else begin
          burst_cnt_q <= 4'd1;
          burst_hold_ok_q <= (4'd1 < BurstHoldCount);
        end
      end else if (!sel_valid) begin
        burst_cnt_q <= 4'd0;
        burst_hold_ok_q <= 1'b0;
      end
      if (read_fire) begin
        owner_q[rd_wptr_q] <= !select_a;
        rd_wptr_q <= ptr_next(rd_wptr_q);
      end
      if (write_fire) begin
        wr_owner_q[wr_wptr_q] <= !select_a;
        wr_wptr_q <= ptr_next(wr_wptr_q);
      end
      if (write_rsp) wr_rptr_q <= ptr_next(wr_rptr_q);
      if (read_rsp) rd_rptr_q <= ptr_next(rd_rptr_q);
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
        default: rd_count_q <= rd_count_q;
      endcase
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
        default: wr_count_q <= wr_count_q;
      endcase
    end
  end

endmodule
