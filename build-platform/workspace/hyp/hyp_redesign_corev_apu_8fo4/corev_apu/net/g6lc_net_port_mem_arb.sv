// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Round-robin N-port arbiter with burst-sticky contiguous hold (BurstHold) and
// optional 1-slot registered output skid stage (OutPipeEn=1) to break the
// cross-module combinational valid/ready loop at 8-FO4 targets (ALGORITHMS-
// EXPERTS Part XII / A118 / A134 / A140).

module g6lc_net_port_mem_arb #(
  parameter integer NumPorts = 1,
  parameter integer ReadDepth = 8,
  parameter integer BurstHold = 4,
  parameter bit     OutPipeEn = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,

  input  logic [NumPorts-1:0] req_valid_i,
  output logic [NumPorts-1:0] req_ready_o,
  input  logic [NumPorts-1:0] req_write_i,
  input  logic [NumPorts*64-1:0] addr_i,
  input  logic [NumPorts*3-1:0] len_i,
  input  logic [NumPorts*64-1:0] wdata_i,
  input  logic [NumPorts*8-1:0] wstrb_i,
  output logic [NumPorts-1:0] rsp_valid_o,
  output logic [NumPorts*64-1:0] rsp_data_o,

  output logic mem_req_valid_o,
  input  logic mem_req_ready_i,
  output logic mem_req_write_o,
  output logic [63:0] mem_addr_o,
  output logic [2:0] mem_len_o,
  output logic [63:0] mem_wdata_o,
  output logic [7:0] mem_wstrb_o,
  input  logic mem_rsp_valid_i,
  input  logic [63:0] mem_rdata_i
);

  localparam integer Sw = (NumPorts > 1) ? $clog2(NumPorts) : 1;
  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);
  localparam logic [3:0] BurstHoldCount = 4'(BurstHold);

  logic [Sw-1:0] turn_q;
  logic [Sw-1:0] last_port_q;
  logic          last_write_q;
  logic [63:0]   last_addr_next_q;
  logic [3:0]    burst_cnt_q;
  logic [Sw-1:0] owner_q [ReadDepth];
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic [Sw-1:0] sel;
  logic sel_valid, sel_write, fire, read_fire, write_fire, read_rsp, write_rsp, read_full, write_full;
  logic hold_eligible, prefer_write, prefer_read;
  logic [Sw-1:0] wr_owner_q [ReadDepth];
  logic [PtrW-1:0] wr_wptr_q, wr_rptr_q;
  logic [PtrW:0] wr_count_q;
  // A134 companion flags registered alongside rd_count_q/wr_count_q/burst_cnt_q
  // so elig_all/elig_pref/hold_eligible start directly at 0-FO4 flops.
  logic read_full_q, write_full_q, rd_nz_q, wr_nz_q, burst_hold_ok_q;

  assign read_full = read_full_q;
  assign write_full = write_full_q;
  assign prefer_write = wr_nz_q && !rd_nz_q;
  assign prefer_read  = rd_nz_q && !wr_nz_q;

  // Mutual exclusion of in-flight reads & writes prevents OutPipeEn=1 from
  // accepting a write into the output pipe while an older read is in flight
  // (which would set wr_count_q!=0 and misroute the read's response as write_rsp).
  wire allow_write = !write_full_q && (!OutPipeEn || !rd_nz_q);
  wire allow_read  = !read_full_q  && (!OutPipeEn || !wr_nz_q);

  wire [63:0] sel_addr;
  wire [2:0]  sel_len;
  wire [63:0] sel_wdata;
  wire [7:0]  sel_wstrb;

  // H-PT1/A136: single-port fast path via localparam-folded selects (the
  // sv-timing analyzer constant-folds localparam ternaries but does not prune
  // generate-if branches, so both cones must remain structurally present with
  // the dead side selected out by SINGLE_PORT). With NumPorts==1 there is
  // exactly one requester: sel==0, every selected field is the port's input
  // directly, prefer_write/prefer_read are provable no-ops, and the owner
  // queues collapse to constant port 0 — the elig_pref/elig_use/hi-lo encoder
  // and dynamic owner-index cones drop out of the live path entirely.
  localparam bit SINGLE_PORT = (NumPorts == 1);

  // General N-port encoder cone (selected out when SINGLE_PORT).
  logic [Sw-1:0] sel_gen;
  logic          sel_valid_gen, sel_write_gen, hold_eligible_gen;
  logic [NumPorts-1:0] elig_all_g, elig_pref_g, elig_use_g;
  logic [63:0] sel_addr_g;
  logic [2:0]  sel_len_g;
  logic [63:0] sel_wdata_g;
  logic [7:0]  sel_wstrb_g;

  // Split 64-bit address equality into 4 parallel 16-bit comparators
  wire [63:0] hold_addr_g = addr_i[last_port_q*64 +: 64];
  wire hold_eq_g = (hold_addr_g[15:0]  == last_addr_next_q[15:0])  &&
                   (hold_addr_g[31:16] == last_addr_next_q[31:16]) &&
                   (hold_addr_g[47:32] == last_addr_next_q[47:32]) &&
                   (hold_addr_g[63:48] == last_addr_next_q[63:48]);

  assign hold_eligible_gen = (BurstHold > 1) && burst_hold_ok_q &&
                             req_valid_i[last_port_q] &&
                             (req_write_i[last_port_q] == last_write_q) &&
                             ((last_write_q && allow_write) || (!last_write_q && allow_read)) &&
                             hold_eq_g;
  assign elig_all_g  = req_valid_i & ((req_write_i & {NumPorts{allow_write}}) |
                                      (~req_write_i & {NumPorts{allow_read}}));
  assign elig_pref_g = prefer_write ? (elig_all_g & req_write_i) :
                       prefer_read  ? (elig_all_g & ~req_write_i) : elig_all_g;
  assign elig_use_g  = (|elig_pref_g) ? elig_pref_g : elig_all_g;

  // Flat split priority select: upper-mask (>= turn_q) vs wrap-mask (all)
  // evaluated in parallel, then 2:1 selected (A136 absolute-order ring search).
  logic [NumPorts-1:0] hi_mask;
  logic [Sw-1:0] sel_hi, sel_lo;
  logic          any_hi, any_lo;
  always_comb begin : p_arb_sel
    hi_mask = '0;
    for (int p = 0; p < NumPorts; p++) hi_mask[p] = (Sw'(p) >= turn_q);
    sel_hi = '0; any_hi = 1'b0;
    sel_lo = '0; any_lo = 1'b0;
    for (int p = NumPorts - 1; p >= 0; p--) begin
      if (elig_use_g[p] && hi_mask[p]) begin sel_hi = Sw'(p); any_hi = 1'b1; end
      if (elig_use_g[p])               begin sel_lo = Sw'(p); any_lo = 1'b1; end
    end
    if (hold_eligible_gen) begin
      sel_gen = last_port_q;
      sel_valid_gen = 1'b1;
    end else if (any_hi) begin
      sel_gen = sel_hi;
      sel_valid_gen = 1'b1;
    end else begin
      sel_gen = sel_lo;
      sel_valid_gen = any_lo;
    end
    sel_write_gen = req_write_i[sel_gen];
  end

  assign sel_addr_g  = addr_i[sel_gen*64 +: 64];
  assign sel_len_g   = len_i[sel_gen*3 +: 3];
  assign sel_wdata_g = wdata_i[sel_gen*64 +: 64];
  assign sel_wstrb_g = wstrb_i[sel_gen*8 +: 8];

  // Single-port cone: direct port-0 fields, no encoder, no owner index.
  wire hold_eq_sp = (addr_i[15:0]  == last_addr_next_q[15:0])  &&
                    (addr_i[31:16] == last_addr_next_q[31:16]) &&
                    (addr_i[47:32] == last_addr_next_q[47:32]) &&
                    (addr_i[63:48] == last_addr_next_q[63:48]);
  wire hold_eligible_sp = (BurstHold > 1) && burst_hold_ok_q &&
                          req_valid_i[0] &&
                          (req_write_i[0] == last_write_q) &&
                          ((last_write_q && allow_write) || (!last_write_q && allow_read)) &&
                          hold_eq_sp;
  wire elig_all_sp = req_valid_i[0] & (req_write_i[0] ? allow_write : allow_read);

  assign hold_eligible = SINGLE_PORT ? hold_eligible_sp : hold_eligible_gen;
  assign sel           = SINGLE_PORT ? '0          : sel_gen;
  assign sel_valid     = SINGLE_PORT ? (hold_eligible_sp | elig_all_sp) : sel_valid_gen;
  assign sel_write     = SINGLE_PORT ? req_write_i[0] : sel_write_gen;
  assign sel_addr      = SINGLE_PORT ? addr_i         : sel_addr_g;
  assign sel_len       = SINGLE_PORT ? len_i[0 +: 3]  : sel_len_g;
  assign sel_wdata     = SINGLE_PORT ? wdata_i        : sel_wdata_g;
  assign sel_wstrb     = SINGLE_PORT ? wstrb_i[0 +: 8]: sel_wstrb_g;

  // Downstream handshake: OutPipeEn=1 inserts a 1-slot registered output stage
  // breaking the cross-module ready/valid combinational loop. PIPE_EN is a
  // localparam so the analyzer folds the dead side of every select.
  localparam bit PIPE_EN = OutPipeEn;
  logic        pipe_ready;
  logic        op_v_q, op_w_q;
  logic [63:0] op_addr_q, op_wdata_q;
  logic [2:0]  op_len_q;
  logic [7:0]  op_wstrb_q;

  assign pipe_ready      = PIPE_EN ? (!op_v_q || mem_req_ready_i) : mem_req_ready_i;
  assign mem_req_valid_o = PIPE_EN ? op_v_q     : sel_valid;
  assign mem_req_write_o = PIPE_EN ? op_w_q     : sel_write;
  assign mem_addr_o      = PIPE_EN ? op_addr_q  : sel_addr;
  assign mem_len_o       = PIPE_EN ? op_len_q   : sel_len;
  assign mem_wdata_o     = PIPE_EN ? op_wdata_q : sel_wdata;
  assign mem_wstrb_o     = PIPE_EN ? op_wstrb_q : sel_wstrb;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out_pipe
    if (!rst_ni) begin
      op_v_q     <= 1'b0;
      op_w_q     <= 1'b0;
      op_addr_q  <= 64'h0;
      op_len_q   <= 3'd0;
      op_wdata_q <= 64'h0;
      op_wstrb_q <= 8'h0;
    end else if (PIPE_EN && pipe_ready) begin
      op_v_q <= sel_valid;
      if (sel_valid) begin
        op_w_q     <= sel_write;
        op_addr_q  <= sel_addr;
        op_len_q   <= sel_len;
        op_wdata_q <= sel_wdata;
        op_wstrb_q <= sel_wstrb;
      end
    end
  end

  assign fire = sel_valid && pipe_ready;
  assign read_fire = fire && !sel_write;
  assign write_fire = fire && sel_write;
  // rd_nz_q/wr_nz_q are A134 companions of rd_count_q/wr_count_q != 0, so the
  // response qualifiers collapse to single-bit flag reads (no count compares).
  assign write_rsp = mem_rsp_valid_i && wr_nz_q;
  assign read_rsp = mem_rsp_valid_i && !wr_nz_q && rd_nz_q;

  // SINGLE_PORT folds the owner queues to constant port 0, removing the
  // dynamic index decode and wide demux from the response path entirely.
  wire [Sw-1:0] rd_owner = SINGLE_PORT ? '0 : owner_q[rd_rptr_q];
  wire [Sw-1:0] wr_owner = SINGLE_PORT ? '0 : wr_owner_q[wr_rptr_q];

  always_comb begin : p_rsp_route
    req_ready_o = '0;
    rsp_valid_o = '0;
    rsp_data_o = '0;
    if (sel_valid) req_ready_o[sel] = pipe_ready;
    if (read_rsp) begin
      rsp_valid_o[rd_owner] = 1'b1;
      rsp_data_o[rd_owner*64 +: 64] = mem_rdata_i;
    end
    if (write_rsp) begin
      rsp_valid_o[wr_owner] = 1'b1;
      rsp_data_o[wr_owner*64 +: 64] = 64'h0;
    end
  end

  // H-RL3: for power-of-2 ReadDepth (>1) the wrap compare collapses to natural
  // PtrW-bit overflow — ptr+1 already returns 0 at the top of the ring.
  localparam bit ReadDepthPow2 = (ReadDepth > 1) && ((ReadDepth & (ReadDepth-1)) == 0);
  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ReadDepthPow2) return PtrW'(ptr + 1'b1);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_arb_state
    if (!rst_ni) begin
      turn_q <= '0;
      last_port_q <= '0;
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
      if (fire) begin
        turn_q <= (sel == Sw'(NumPorts-1)) ? '0 : sel + 1'b1;
        last_port_q <= sel;
        last_write_q <= sel_write;
        last_addr_next_q <= sel_addr + 64'd8;
        if (hold_eligible) begin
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
      // Owner queues + ring pointers exist solely to route multi-port
      // responses; SINGLE_PORT folds rd_owner/wr_owner to constant 0, so the
      // whole block is dead state and drops out of the live cones.
      if (!SINGLE_PORT) begin
        if (read_fire) begin
          owner_q[rd_wptr_q] <= sel;
          rd_wptr_q <= ptr_next(rd_wptr_q);
        end
        if (write_fire) begin
          wr_owner_q[wr_wptr_q] <= sel;
          wr_wptr_q <= ptr_next(wr_wptr_q);
        end
        if (write_rsp) wr_rptr_q <= ptr_next(wr_rptr_q);
        if (read_rsp) rd_rptr_q <= ptr_next(rd_rptr_q);
      end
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
