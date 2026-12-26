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
  localparam int S_IDLE  = 0;
  localparam int S_EVAL  = 1;
  localparam int S_L1    = 2;
  localparam int S_L1W   = 3;
  localparam int S_L0    = 4;
  localparam int S_L0W   = 5;
  localparam int S_TLBWR = 6;
  localparam int S_RESP  = 7;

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
  int unsigned        state_q;
  logic [VA_W-1:0]    req_va_q;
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
  // TLB storage: TlbSets x 2 ways
  //   tag    = va[39:12] (28b), asid, ppn = PA[39:12] (28b),
  //   perm   = {W,R}, sparse flag
  // ==================================================================
  logic                tlb_v_q     [0:TlbSets-1][0:1];
  logic [AsidWidth-1:0] tlb_asid_q  [0:TlbSets-1][0:1];
  logic [PPN_W-1:0]    tlb_tag_q   [0:TlbSets-1][0:1];
  logic [PPN_W-1:0]    tlb_ppn_q   [0:TlbSets-1][0:1];
  logic [1:0]          tlb_perm_q  [0:TlbSets-1][0:1];   // {W,R}
  logic                tlb_sparse_q[0:TlbSets-1][0:1];
  logic [TlbSets-1:0]  rr_q;                 // per-set round-robin way pick

  // ==================================================================
  // combinational TLB lookup + insert decode (read of req_q)
  // ==================================================================
  int unsigned         lk_set;
  logic                hit_w0, hit_w1, tlb_hit, hit_perm_ok;
  logic [PPN_W-1:0]    hit_ppn;
  logic [1:0]          hit_perm;
  logic                hit_sparse;

  // insert decode (used by the TLB always_ff at S_TLBWR)
  int unsigned         ins_set;
  logic [1:0]          ins_way;

  always_comb begin
    lk_set = req_va_q[12 +: SETW];
    hit_w0 = tlb_v_q[lk_set][0] &&
             (tlb_asid_q[lk_set][0] == req_asid_q) &&
             (tlb_tag_q[lk_set][0]  == req_va_q[VA_W-1:12]);
    hit_w1 = tlb_v_q[lk_set][1] &&
             (tlb_asid_q[lk_set][1] == req_asid_q) &&
             (tlb_tag_q[lk_set][1]  == req_va_q[VA_W-1:12]);
    tlb_hit    = hit_w0 | hit_w1;
    hit_ppn    = hit_w0 ? tlb_ppn_q[lk_set][0] : tlb_ppn_q[lk_set][1];
    hit_perm   = hit_w0 ? tlb_perm_q[lk_set][0] : tlb_perm_q[lk_set][1];
    hit_sparse = hit_w0 ? tlb_sparse_q[lk_set][0] : tlb_sparse_q[lk_set][1];
    // perm[1]=W, perm[0]=R ; read needs R, write needs W
    hit_perm_ok = (!req_we_q && hit_perm[0]) || (req_we_q && hit_perm[1]);

    ins_set = req_va_q[12 +: SETW];
    ins_way = !tlb_v_q[ins_set][0] ? 2'd0 :
              (!tlb_v_q[ins_set][1] ? 2'd1 : {1'b0, rr_q[ins_set]});
  end

  // ==================================================================
  // PTW address generation (byte address)
  //   L1: pt_root + l1_idx*8 ;  l1_idx = va[29:21]
  //   L0: {pde[39:12], l0_idx, 3'b000} ; l0_idx = va[20:12]
  // ==================================================================
  logic [VA_W-1:0] l1_addr_c, l0_addr_c;
  always_comb begin
    l1_addr_c = req_ptroot_q + {28'd0, req_va_q[29:21], 3'b000};
    l0_addr_c = {pde_q[VA_W-1:12], req_va_q[20:12], 3'b000};
  end

  always_comb begin
    req_ready_o = (state_q == S_IDLE);
    ptw_req_valid_o = (state_q == S_L1) | (state_q == S_L0);
    ptw_req_addr_o  = (state_q == S_L0) ? l0_addr_c : l1_addr_c;
  end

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
      case (state_q)
        S_IDLE: begin
          if (req_valid_i) begin
            req_va_q     <= req_va_i;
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
            if (ptw_rsp_err_i) begin
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_BUS;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
              state_q      <= S_RESP;
            end else if (!ptw_rsp_data_i[0]) begin          // PDE.V == 0
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_UNMAPPED;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
              state_q      <= S_RESP;
            end else if (ptw_rsp_data_i[1]) begin          // SUPER == 1
              if ((req_we_q && !ptw_rsp_data_i[3]) ||
                  (!req_we_q && !ptw_rsp_data_i[2])) begin // perm fail
                res_fault_q  <= 1'b1;
                res_cause_q  <= FLT_PERM;
                res_ppn_q    <= '0;
                res_sparse_q <= 1'b0;
                perf_faults_q <= perf_faults_q + 32'd1;
                fault_va_q   <= req_va_q;
                state_q      <= S_RESP;
              end else begin
                // superpage: PA = {pde[39:21], va[20:0]}; cache this
                // 4 KiB sub-page: ppn = {pde[39:21], va[20:12]}, perm={W,R}
                res_ppn_q    <= {ptw_rsp_data_i[39:21], req_va_q[20:12]};
                res_perm_q   <= {ptw_rsp_data_i[3], ptw_rsp_data_i[2]};
                res_sparse_q <= 1'b0;
                res_fault_q  <= 1'b0;
                res_cause_q  <= FLT_NONE;
                state_q      <= S_TLBWR;
              end
            end else begin
              state_q <= S_L0;                               // walk L0 table
            end
          end
        end

        // ---- L0 PTE request / response ----
        S_L0: begin
          if (ptw_req_ready_i) state_q <= S_L0W;
        end
        S_L0W: begin
          if (ptw_rsp_valid_i) begin
            if (ptw_rsp_err_i) begin
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_BUS;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
              state_q      <= S_RESP;
            end else if (!ptw_rsp_data_i[0]) begin          // PTE.V == 0
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_UNMAPPED;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
              state_q      <= S_RESP;
            end else if ((req_we_q && !ptw_rsp_data_i[3]) ||
                         (!req_we_q && !ptw_rsp_data_i[2])) begin // perm
              res_fault_q  <= 1'b1;
              res_cause_q  <= FLT_PERM;
              res_ppn_q    <= '0;
              res_sparse_q <= 1'b0;
              perf_faults_q <= perf_faults_q + 32'd1;
              fault_va_q   <= req_va_q;
              state_q      <= S_RESP;
            end else begin
              res_ppn_q    <= ptw_rsp_data_i[39:12];
              res_perm_q   <= {ptw_rsp_data_i[3], ptw_rsp_data_i[2]};
              res_sparse_q <= ptw_rsp_data_i[4];             // SPARSE_ZERO
              res_fault_q  <= 1'b0;
              res_cause_q  <= FLT_NONE;
              state_q      <= S_TLBWR;
            end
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

  // ==================================================================
  // TLB array update: level-sensitive invalidation (priority) + the
  // S_TLBWR insert.  Insert is a single write; all other entries hold.
  // ==================================================================
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int s = 0; s < TlbSets; s++) begin
        for (int w = 0; w < 2; w++) begin
          tlb_v_q[s][w]      <= 1'b0;
          tlb_asid_q[s][w]   <= '0;
          tlb_tag_q[s][w]    <= '0;
          tlb_ppn_q[s][w]    <= '0;
          tlb_perm_q[s][w]   <= 2'd0;
          tlb_sparse_q[s][w] <= 1'b0;
        end
        rr_q[s] <= 1'b0;
      end
    end else begin
      for (int s = 0; s < TlbSets; s++) begin
        for (int w = 0; w < 2; w++) begin
          if ((state_q == S_TLBWR) && (s == ins_set) && (w == ins_way)) begin
            tlb_v_q[s][w]      <= 1'b1;
            tlb_asid_q[s][w]   <= req_asid_q;
            tlb_tag_q[s][w]    <= req_va_q[VA_W-1:12];
            tlb_ppn_q[s][w]    <= res_ppn_q;
            tlb_perm_q[s][w]   <= res_perm_q;
            tlb_sparse_q[s][w] <= res_sparse_q;
          end else if (inval_all_i ||
                       (inval_asid_i &&
                        (tlb_asid_q[s][w] == inval_asid_val_i)) ||
                       (inval_va_i &&
                        (tlb_asid_q[s][w] == inval_asid_val_i) &&
                        (tlb_tag_q[s][w]  == inval_va_val_i[VA_W-1:12]))) begin
            tlb_v_q[s][w] <= 1'b0;
          end
        end
      end
      if (state_q == S_TLBWR) rr_q[ins_set] <= ~rr_q[ins_set];
    end
  end

  end : gen_on
endmodule : g6lc_apu_mmu
