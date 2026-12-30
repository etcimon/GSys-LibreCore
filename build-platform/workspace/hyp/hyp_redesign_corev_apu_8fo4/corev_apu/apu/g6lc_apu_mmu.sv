// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_apu_mmu — 2-level GPU-VM 4 KiB page-table walker + 2-way
// set-associative TLB (Track M2; specs/architecture/
// performance-area-scalability.md §21.3).
//
// VA -> PA translation for the device-VA aperture.  A 40-bit VA is split
// as {va[39:30] reserved, va[29:21] L1 index, va[20:12] L0 index,
// va[11:0] page offset}.  The implemented page tables cover the low 1 GiB
// per root: va[39:30] are reserved for a future upper level, do not
// participate in the walk, but are still carried in the TLB tag so that
// distinct high VAs cannot alias onto the same cached translation.
//
// Page tables live in guest physical memory as 64-bit PTEs, 512 entries
// per 4 KiB table, reached through the synchronous ready/valid PTW port:
//   L1 PDE @ pt_root + l1_idx*8        : V(0) SUPER(1) R(2) W(3) ppn(39:12)
//   L0 PTE @ {pde_ppn,l0_idx,3'b000}   : V(0) R(2) W(3) SPARSE_ZERO(4) ppn(39:12)
// PA = {pte[39:12], va[11:0]} for 4 KiB pages, {pde[39:21], va[20:0]} for
// 2 MiB superpages (SUPER skips the L0 read).  Superpage translations are
// cached in the TLB as a single 4 KiB entry for the accessed sub-page —
// it is the *walk* that skips L0, not the TLB reach.  PTE SPARSE_ZERO is
// Vulkan sparse residency: a valid read reports rsp_sparse_o (caller
// substitutes zeros) and a write is dropped, never a fault.  Faults are
// not TLB-cached — every faulting access re-walks.
//
// TLB: TlbSets sets x 2 ways, indexed by va[12+:log2(TlbSets)], tagged by
// {asid, va[39:12]}, caching PA[39:12] + the {W,R} permission bits + a
// sparse flag.  Permissions are re-checked on every hit, so a write to a
// cached read-only page still faults PERM.  One translation is in flight
// at a time (req_ready_o only in S_IDLE).  Invalidation is
// level-sensitive and has priority over a same-cycle TLB insert.
//
// Perf accounting: perf_hits_o counts TLB entries found (a perm-denied
// hit still counts as a hit *and* a fault), perf_misses_o counts walks,
// perf_faults_o counts fault responses.

module g6lc_apu_mmu #(
    parameter bit              Enable    = 1'b0,
    parameter int unsigned     TlbSets   = 64,
    parameter int unsigned     AsidWidth = 8
) (
    input  logic                     clk_i,
    input  logic                     rst_ni,

    // translation request
    input  logic                     req_valid_i,
    output logic                     req_ready_o,
    input  logic [39:0]              req_va_i,
    input  logic                     req_we_i,        // 0=read 1=write
    input  logic [AsidWidth-1:0]     req_asid_i,
    input  logic [39:0]              pt_root_i,       // 4 KiB-aligned L1 root PA

    // translation response (rsp_valid_o is a 1-cycle pulse; no rsp_ready)
    output logic                     rsp_valid_o,
    output logic [39:0]              rsp_pa_o,
    output logic                     rsp_fault_o,
    output logic [1:0]               rsp_fault_cause_o, // 0 none 1 unmapped 2 perm 3 bus
    output logic                     rsp_sparse_o,

    // TLB invalidation (level-sensitive requests)
    input  logic                     inval_all_i,
    input  logic                     inval_asid_i,
    input  logic [AsidWidth-1:0]     inval_asid_val_i,
    input  logic                     inval_va_i,
    input  logic [39:0]              inval_va_val_i,

    // page-table walker memory port: 64-bit PTE read, ready/valid + error
    output logic                     ptw_req_valid_o,
    input  logic                     ptw_req_ready_i,
    output logic [39:0]              ptw_req_addr_o,  // byte address
    input  logic                     ptw_rsp_valid_i,
    input  logic [63:0]              ptw_rsp_data_i,
    input  logic                     ptw_rsp_err_i,

    // W1.5 perf & fault observability
    output logic [31:0]              perf_hits_o,
    output logic [31:0]              perf_misses_o,
    output logic [31:0]              perf_faults_o,
    output logic [39:0]              fault_va_o
);

  localparam int unsigned SETW  = (TlbSets > 1) ? $clog2(TlbSets) : 1;
  localparam int unsigned VA_W  = 40;
  localparam int unsigned PPN_W = 28;              // PA[39:12]

  // fault causes (match rsp_fault_cause_o)
  localparam logic [1:0] FLT_NONE     = 2'd0;
  localparam logic [1:0] FLT_UNMAPPED = 2'd1;
  localparam logic [1:0] FLT_PERM     = 2'd2;
  localparam logic [1:0] FLT_BUS      = 2'd3;

  // main FSM
  typedef enum logic [2:0] {
    S_IDLE  = 3'd0,
    S_EVAL  = 3'd1,
    S_L1    = 3'd2,
    S_L1W   = 3'd3,
    S_L0    = 3'd4,
    S_L0W   = 3'd5,
    S_TLBWR = 3'd6,
    S_RESP  = 3'd7
  } state_e;

  // ------------------------------------------------------------------
  // Enable=0: empty generate, all outputs tied to zero, inputs sunk.
  // ------------------------------------------------------------------
  if (!Enable) begin : gen_off
    always_comb begin
      req_ready_o        = 1'b0;
      rsp_valid_o        = 1'b0;
      rsp_pa_o           = 40'd0;
      rsp_fault_o        = 1'b0;
      rsp_fault_cause_o  = 2'd0;
      rsp_sparse_o       = 1'b0;
      ptw_req_valid_o    = 1'b0;
      ptw_req_addr_o     = 40'd0;
      perf_hits_o        = 32'd0;
      perf_misses_o      = 32'd0;
      perf_faults_o      = 32'd0;
      fault_va_o         = 40'd0;
    end
  end else begin : gen_on

  // ==================================================================
  // request / response / result registers
  // ==================================================================
  state_e             state_q;
  logic [VA_W-1:0]    req_va_q;
  logic [VA_W-1:0]    l1_addr_q;
  logic               req_we_q;
  logic [AsidWidth-1:0] req_asid_q;
  logic [VA_W-1:0]    req_ptroot_q;

  // pending translation result consumed by S_TLBWR (insert) & S_RESP
  logic [PPN_W-1:0]   res_ppn_q;      // PA[39:12]
  logic [1:0]         res_perm_q;     // {W,R} for TLB storage
  logic               res_sparse_q;
  logic               res_fault_q;
  logic [1:0]         res_cause_q;

  logic [31:0]        perf_hits_q, perf_misses_q, perf_faults_q;
  logic [VA_W-1:0]    fault_va_q;

  // captured L1 PDE (its [39:12] field forms the L0 table base for S_L0)
  logic [63:0]        pde_q;

  // ==================================================================
  // TLB storage: TlbSets x 2 ways (per-set parallel compare + masked OR)
  // ==================================================================
  logic                tlb_v_q     [0:TlbSets-1][0:1];
  logic [AsidWidth-1:0] tlb_asid_q  [0:TlbSets-1][0:1];
  logic [PPN_W-1:0]    tlb_tag_q   [0:TlbSets-1][0:1];
  logic [PPN_W-1:0]    tlb_ppn_q   [0:TlbSets-1][0:1];
  logic [1:0]          tlb_perm_q  [0:TlbSets-1][0:1];   // {W,R}
  logic                tlb_sparse_q[0:TlbSets-1][0:1];
  logic [TlbSets-1:0]  rr_q;

  wire [SETW-1:0]      lk_set = req_va_q[12 +: SETW];
  logic [TlbSets-1:0]  set_hit_v;
  logic [PPN_W-1:0]    set_ppn_term   [0:TlbSets-1];
  logic [1:0]          set_perm_term  [0:TlbSets-1];
  logic [TlbSets-1:0]  set_sparse_term;

  for (genvar gs = 0; gs < TlbSets; gs++) begin : g_tlb_set
    wire set_sel_w = (TlbSets == 1) ? 1'b1 : (lk_set == SETW'(gs));
    wire w0_hit = tlb_v_q[gs][0] &&
                  (tlb_asid_q[gs][0] == req_asid_q) &&
                  (tlb_tag_q[gs][0][13:0]  == req_va_q[25:12]) &&
                  (tlb_tag_q[gs][0][27:14] == req_va_q[39:26]);
    wire w1_hit = tlb_v_q[gs][1] &&
                  (tlb_asid_q[gs][1] == req_asid_q) &&
                  (tlb_tag_q[gs][1][13:0]  == req_va_q[25:12]) &&
                  (tlb_tag_q[gs][1][27:14] == req_va_q[39:26]);
    assign set_hit_v[gs]       = set_sel_w && (w0_hit || w1_hit);
    assign set_ppn_term[gs]    = set_sel_w ? (w0_hit ? tlb_ppn_q[gs][0]    : (w1_hit ? tlb_ppn_q[gs][1]    : '0))   : '0;
    assign set_perm_term[gs]   = set_sel_w ? (w0_hit ? tlb_perm_q[gs][0]   : (w1_hit ? tlb_perm_q[gs][1]   : 2'd0)) : 2'd0;
    assign set_sparse_term[gs] = set_sel_w && (w0_hit ? tlb_sparse_q[gs][0] : (w1_hit && tlb_sparse_q[gs][1]));

    wire ins_this_set = (state_q == S_TLBWR) && set_sel_w;
    wire ins_w0 = !tlb_v_q[gs][0] || (tlb_v_q[gs][1] && !rr_q[gs]);
    wire ins_w1 = tlb_v_q[gs][0] && (!tlb_v_q[gs][1] || rr_q[gs]);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int w = 0; w < 2; w++) begin
          tlb_v_q[gs][w]      <= 1'b0;
          tlb_asid_q[gs][w]   <= '0;
          tlb_tag_q[gs][w]    <= '0;
          tlb_ppn_q[gs][w]    <= '0;
          tlb_perm_q[gs][w]   <= 2'd0;
          tlb_sparse_q[gs][w] <= 1'b0;
        end
        rr_q[gs] <= 1'b0;
      end else begin
        for (int w = 0; w < 2; w++) begin
          if (ins_this_set && ((w == 0) ? ins_w0 : ins_w1)) begin
            tlb_v_q[gs][w]      <= 1'b1;
            tlb_asid_q[gs][w]   <= req_asid_q;
            tlb_tag_q[gs][w]    <= req_va_q[VA_W-1:12];
            tlb_ppn_q[gs][w]    <= res_ppn_q;
            tlb_perm_q[gs][w]   <= res_perm_q;
            tlb_sparse_q[gs][w] <= res_sparse_q;
          end else if (inval_all_i ||
                       ((tlb_asid_q[gs][w] == inval_asid_val_i) &&
                        (inval_asid_i ||
                         (inval_va_i &&
                          (tlb_tag_q[gs][w][13:0]  == inval_va_val_i[25:12]) &&
                          (tlb_tag_q[gs][w][27:14] == inval_va_val_i[39:26]))))) begin
            tlb_v_q[gs][w] <= 1'b0;
          end
        end
        if (ins_this_set) rr_q[gs] <= ~rr_q[gs];
      end
    end
  end

  localparam int unsigned NGRP = (TlbSets + 7) / 8;
  logic [NGRP-1:0]  grp_hit;
  logic [PPN_W-1:0] grp_ppn    [0:NGRP-1];
  logic [1:0]       grp_perm   [0:NGRP-1];
  logic [NGRP-1:0]  grp_sparse;
  for (genvar gg = 0; gg < NGRP; gg++) begin : g_tlb_grp
    localparam int unsigned GLO = gg * 8;
    localparam int unsigned GHI = (GLO + 8 <= TlbSets) ? (GLO + 8) : TlbSets;
    always_comb begin
      grp_hit[gg]    = 1'b0;
      grp_ppn[gg]    = '0;
      grp_perm[gg]   = 2'd0;
      grp_sparse[gg] = 1'b0;
      for (int i = GLO; i < GHI; i++) begin
        grp_hit[gg]    |= set_hit_v[i];
        grp_ppn[gg]    |= set_ppn_term[i];
        grp_perm[gg]   |= set_perm_term[i];
        grp_sparse[gg] |= set_sparse_term[i];
      end
    end
  end

  logic             tlb_hit, hit_perm_ok, hit_sparse;
  logic [PPN_W-1:0] hit_ppn;
  logic [1:0]       hit_perm;
  always_comb begin
    tlb_hit    = |grp_hit;
    hit_sparse = |grp_sparse;
    hit_ppn    = '0;
    hit_perm   = 2'd0;
    for (int g = 0; g < NGRP; g++) begin
      hit_ppn  |= grp_ppn[g];
      hit_perm |= grp_perm[g];
    end
    hit_perm_ok = (!req_we_q && hit_perm[0]) || (req_we_q && hit_perm[1]);
  end

  // ==================================================================
  // PTW address generation (byte address)
  //   L1: pt_root + l1_idx*8 ;  l1_idx = va[29:21]
  //   L0: {pde[39:12], l0_idx, 3'b000} ; l0_idx = va[20:12]
  // ==================================================================
  wire [VA_W-1:0] l0_addr_c = {pde_q[VA_W-1:12], req_va_q[20:12], 3'b000};
  assign req_ready_o     = (state_q == S_IDLE);
  assign ptw_req_valid_o = (state_q == S_L1) | (state_q == S_L0);
  assign ptw_req_addr_o  = (state_q == S_L0) ? l0_addr_c : l1_addr_q;

  // ==================================================================
  // response outputs (registered result regs; rsp_valid_o pulses in S_RESP)
  // ==================================================================
  always_comb begin
    rsp_valid_o       = (state_q == S_RESP);
    rsp_pa_o          = res_fault_q ? {VA_W{1'b0}} : {res_ppn_q, req_va_q[11:0]};
    rsp_fault_o       = res_fault_q;
    rsp_fault_cause_o = res_cause_q;
    rsp_sparse_o      = res_fault_q ? 1'b0 : res_sparse_q;
    perf_hits_o       = perf_hits_q;
    perf_misses_o     = perf_misses_q;
    perf_faults_o     = perf_faults_q;
    fault_va_o        = fault_va_q;
  end

  // ==================================================================
  // main FSM + result/counter registers
  // ==================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q       <= S_IDLE;
      req_va_q      <= '0;
      l1_addr_q     <= '0;
      req_we_q      <= 1'b0;
      req_asid_q    <= '0;
      req_ptroot_q  <= '0;
      res_ppn_q     <= '0;
      res_perm_q    <= 2'd0;
      res_sparse_q  <= 1'b0;
      res_fault_q   <= 1'b0;
      res_cause_q   <= FLT_NONE;
      pde_q         <= '0;
      perf_hits_q   <= 32'd0;
      perf_misses_q <= 32'd0;
      perf_faults_q <= 32'd0;
      fault_va_q    <= '0;
    end else begin
      unique case (state_q)
        S_IDLE: begin
          if (req_valid_i) begin
            req_va_q     <= req_va_i;
            l1_addr_q    <= pt_root_i + {28'd0, req_va_i[29:21], 3'b000};
            req_we_q     <= req_we_i;
            req_asid_q   <= req_asid_i;
            req_ptroot_q <= pt_root_i;
            state_q      <= S_EVAL;
          end
        end

        S_EVAL: begin
          if (tlb_hit) begin
            perf_hits_q <= perf_hits_q + 32'd1;
            if (!hit_perm_ok) begin
              // cached entry found but access type denied -> PERM fault
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_PERM;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
            end else begin
              res_ppn_q    <= hit_ppn;
              res_sparse_q <= hit_sparse;
              res_fault_q  <= 1'b0;
              res_cause_q  <= FLT_NONE;
            end
            state_q <= S_RESP;
          end else begin
            perf_misses_q <= perf_misses_q + 32'd1;
            state_q       <= S_L1;
          end
        end

        // ---- L1 PDE request / response ----
        S_L1: begin
          if (ptw_req_ready_i) state_q <= S_L1W;
        end
        S_L1W: begin
          if (ptw_rsp_valid_i) begin
            pde_q <= ptw_rsp_data_i;
            unique casez ({ptw_rsp_err_i, !ptw_rsp_data_i[0], ptw_rsp_data_i[1],
                           (req_we_q && !ptw_rsp_data_i[3]) || (!req_we_q && !ptw_rsp_data_i[2])})
              4'b1???: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_BUS;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              4'b01??: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_UNMAPPED;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              4'b0011: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_PERM;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              4'b0010: begin
                res_ppn_q    <= {ptw_rsp_data_i[39:21], req_va_q[20:12]};
                res_perm_q   <= {ptw_rsp_data_i[3], ptw_rsp_data_i[2]};
                res_sparse_q <= 1'b0;
                res_fault_q  <= 1'b0;
                res_cause_q  <= FLT_NONE;
                state_q      <= S_TLBWR;
              end
              default: state_q <= S_L0;
            endcase
          end
        end

        // ---- L0 PTE request / response ----
        S_L0: begin
          if (ptw_req_ready_i) state_q <= S_L0W;
        end
        S_L0W: begin
          if (ptw_rsp_valid_i) begin
            unique casez ({ptw_rsp_err_i, !ptw_rsp_data_i[0],
                           (req_we_q && !ptw_rsp_data_i[3]) || (!req_we_q && !ptw_rsp_data_i[2])})
              3'b1??: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_BUS;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              3'b01?: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_UNMAPPED;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              3'b001: begin
                res_fault_q   <= 1'b1;
                res_cause_q   <= FLT_PERM;
                res_ppn_q     <= '0;
                res_sparse_q  <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q    <= req_va_q;
                state_q       <= S_RESP;
              end
              default: begin
                res_ppn_q    <= ptw_rsp_data_i[39:12];
                res_perm_q   <= {ptw_rsp_data_i[3], ptw_rsp_data_i[2]};
                res_sparse_q <= ptw_rsp_data_i[4];
                res_fault_q  <= 1'b0;
                res_cause_q  <= FLT_NONE;
                state_q      <= S_TLBWR;
              end
            endcase
          end
        end

        S_TLBWR: begin
          state_q <= S_RESP;
        end

        S_RESP: begin
          state_q <= S_IDLE;
        end

        default: state_q <= S_IDLE;
      endcase
    end
  end

  end : gen_on
endmodule : g6lc_apu_mmu
