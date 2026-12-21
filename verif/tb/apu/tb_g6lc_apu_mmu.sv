// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_g6lc_apu_mmu — directed bench for the Track-M2 GPU-VM MMU
// (g6lc_apu_mmu): a 2-level 4 KiB page-table walker + 2-way set-associative
// TLB with ASID tagging, permission re-check on every hit, Vulkan sparse
// zero-page residency, and level-sensitive TLB invalidation.  A flat
// physical-memory model serves the ready/valid PTW port with 1-cycle read
// latency and per-address bus-error injection.
//
// Page-table image (all PA < 1 MiB, 8-byte aligned PTEs):
//   case1 proot 0x1000 : VA 0x00123456 -> PA 0x50456 (cold miss + warm hit)
//   case2 proot 0x3000 : l1=2 SUPER PDE -> 2 MiB superpage @ PA 0x800000
//   case3 proot 0x5000 : RO page, unmapped L1/L0, PTW bus error
//   case4 proot 0x9000 : sparse zero-page PTE
//   case5 prootA0xB000 / prootB0xD000 : same VA, ASID1->PA_A, ASID2->PA_B
//
// Cases:
//   1  cold 4 KiB miss -> L1+L0 PTW -> warm same-page TLB hit (no PTW)
//   2  2 MiB superpage leaf (1 PTW read each, skips L0) across 2 4KiB pages
//   3  R-only page: read ok / write PERM-on-hit; unmapped L1 & L0; bus err
//   4  sparse zero-page: valid read+write -> rsp_sparse_o, never a fault
//   5  ASID isolation + inval_asid / inval_va / inval_all
//   6  Enable=0 tie-off (all outputs 0)

`timescale 1ns/1ps

module tb_g6lc_apu_mmu;

  // ------------------------------------------------------------------
  // clock / reset
  // ------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  // ------------------------------------------------------------------
  // DUT signals
  // ------------------------------------------------------------------
  logic        req_valid_i, req_ready_o, req_we_i;
  logic [39:0] req_va_i, pt_root_i;
  logic [7:0]  req_asid_i;
  logic        rsp_valid_o, rsp_fault_o, rsp_sparse_o;
  logic [39:0] rsp_pa_o;
  logic [1:0]  rsp_fault_cause_o;
  logic        inval_all_i, inval_asid_i, inval_va_i;
  logic [7:0]  inval_asid_val_i;
  logic [39:0] inval_va_val_i;
  logic        ptw_req_valid_o, ptw_req_ready_i, ptw_rsp_valid_i, ptw_rsp_err_i;
  logic [39:0] ptw_req_addr_o;
  logic [63:0] ptw_rsp_data_i;
  logic [31:0] perf_hits_o, perf_misses_o, perf_faults_o;
  logic [39:0] fault_va_o;

  g6lc_apu_mmu #(
    .Enable(1'b1), .TlbSets(64), .AsidWidth(8)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .req_valid_i(req_valid_i), .req_ready_o(req_ready_o),
    .req_va_i(req_va_i), .req_we_i(req_we_i),
    .req_asid_i(req_asid_i), .pt_root_i(pt_root_i),
    .rsp_valid_o(rsp_valid_o), .rsp_pa_o(rsp_pa_o),
    .rsp_fault_o(rsp_fault_o), .rsp_fault_cause_o(rsp_fault_cause_o),
    .rsp_sparse_o(rsp_sparse_o),
    .inval_all_i(inval_all_i), .inval_asid_i(inval_asid_i),
    .inval_asid_val_i(inval_asid_val_i),
    .inval_va_i(inval_va_i), .inval_va_val_i(inval_va_val_i),
    .ptw_req_valid_o(ptw_req_valid_o), .ptw_req_ready_i(ptw_req_ready_i),
    .ptw_req_addr_o(ptw_req_addr_o),
    .ptw_rsp_valid_i(ptw_rsp_valid_i), .ptw_rsp_data_i(ptw_rsp_data_i),
    .ptw_rsp_err_i(ptw_rsp_err_i),
    .perf_hits_o(perf_hits_o), .perf_misses_o(perf_misses_o),
    .perf_faults_o(perf_faults_o), .fault_va_o(fault_va_o)
  );

  // Enable=0 tie-off instance: inputs driven hard, every output must stay 0.
  logic        off_reqv, off_ready, off_we, off_fault, off_sparse, off_rspv;
  logic [39:0] off_va, off_pa, off_proot, off_invalva;
  logic [7:0]  off_asid, off_invalasid;
  logic [1:0]  off_cause;
  logic        off_invalall, off_invalasid_en, off_invalva_en;
  logic        off_ptw_v, off_ptw_ready, off_ptw_rv, off_ptw_err;
  logic [39:0] off_ptw_addr;
  logic [63:0] off_ptw_data;
  logic [31:0] off_hits, off_misses, off_faults;
  logic [39:0] off_faultva;

  g6lc_apu_mmu #(
    .Enable(1'b0), .TlbSets(64), .AsidWidth(8)
  ) dut_off (
    .clk_i(clk), .rst_ni(rst_n),
    .req_valid_i(off_reqv), .req_ready_o(off_ready),
    .req_va_i(off_va), .req_we_i(off_we),
    .req_asid_i(off_asid), .pt_root_i(off_proot),
    .rsp_valid_o(off_rspv), .rsp_pa_o(off_pa),
    .rsp_fault_o(off_fault), .rsp_fault_cause_o(off_cause),
    .rsp_sparse_o(off_sparse),
    .inval_all_i(off_invalall), .inval_asid_i(off_invalasid_en),
    .inval_asid_val_i(off_invalasid),
    .inval_va_i(off_invalva_en), .inval_va_val_i(off_invalva),
    .ptw_req_valid_o(off_ptw_v), .ptw_req_ready_i(off_ptw_ready),
    .ptw_req_addr_o(off_ptw_addr),
    .ptw_rsp_valid_i(off_ptw_rv), .ptw_rsp_data_i(off_ptw_data),
    .ptw_rsp_err_i(off_ptw_err),
    .perf_hits_o(off_hits), .perf_misses_o(off_misses),
    .perf_faults_o(off_faults), .fault_va_o(off_faultva)
  );

  // ------------------------------------------------------------------
  // physical-memory model for the PTW port (flat 64 KiB window of
  // 64-bit PTEs; index = byte_addr[19:3], covers PA < 1 MiB)
  // ------------------------------------------------------------------
  localparam int PMEM_QW = 131072;              // 1 MiB / 8
  logic [63:0]   ptmem [0:PMEM_QW-1];
  bit  [PMEM_QW-1:0] ptmem_err;
  logic [63:0]   ptw_rsp_data_q;
  logic          ptw_rsp_err_q, ptw_rsp_val_q;
  int unsigned   ptw_rd_count;

  function automatic int pm_idx(input logic [39:0] a);
    return int'(a[19:3]);
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ptw_rsp_val_q <= 1'b0;
      ptw_rsp_data_q<= '0;
      ptw_rsp_err_q <= 1'b0;
      ptw_rd_count  <= 0;
    end else begin
      ptw_rsp_val_q <= 1'b0;
      if (ptw_req_valid_o && ptw_req_ready_i) begin
        ptw_rsp_val_q  <= 1'b1;
        ptw_rsp_data_q <= ptmem[pm_idx(ptw_req_addr_o)];
        ptw_rsp_err_q  <= ptmem_err[pm_idx(ptw_req_addr_o)];
        ptw_rd_count   <= ptw_rd_count + 1;
      end
    end
  end
  assign ptw_rsp_valid_i = ptw_rsp_val_q;
  assign ptw_rsp_data_i  = ptw_rsp_data_q;
  assign ptw_rsp_err_i   = ptw_rsp_err_q;
  assign ptw_req_ready_i = 1'b1;                  // memory always ready

  // ------------------------------------------------------------------
  // response monitor: capture each rsp_valid_o pulse
  // ------------------------------------------------------------------
  int unsigned rsp_n;
  logic [39:0] m_pa;
  logic        m_fault, m_sparse;
  logic [1:0]  m_cause;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rsp_n <= 0; m_pa <= '0; m_fault <= 0; m_cause <= 0; m_sparse <= 0;
    end else if (rsp_valid_o) begin
      rsp_n    <= rsp_n + 1;
      m_pa     <= rsp_pa_o;
      m_fault  <= rsp_fault_o;
      m_cause  <= rsp_fault_cause_o;
      m_sparse <= rsp_sparse_o;
    end
  end

  // ------------------------------------------------------------------
  // self-check plumbing
  // ------------------------------------------------------------------
  int unsigned checks;
  int unsigned errors;

  task automatic chk_rsp(input string tag, input logic [39:0] va,
                         input logic [39:0] exp_pa, input logic exp_f,
                         input logic [1:0] exp_c, input logic exp_s);
    checks++;
    if (m_pa !== exp_pa || m_fault !== exp_f ||
        m_cause !== exp_c || m_sparse !== exp_s) begin
      $display("  MISMATCH %s va=%08h: got pa=%08h f=%b c=%0d s=%b | exp pa=%08h f=%b c=%0d s=%b",
               tag, va, m_pa, m_fault, m_cause, m_sparse,
               exp_pa, exp_f, exp_c, exp_s);
      errors++;
    end
  endtask

  task automatic chk_val(input string tag, input logic [63:0] got,
                         input logic [63:0] exp);
    checks++;
    if (got !== exp) begin
      $display("  MISMATCH %s: got=%0d/%h exp=%0d/%h", tag, got, got, exp, exp);
      errors++;
    end
  endtask

  task automatic chk_true(input string tag, input logic cond);
    checks++;
    if (!cond) begin
      $display("  FAIL %s", tag);
      errors++;
    end
  endtask

  // ------------------------------------------------------------------
  // page-table image helpers
  // ------------------------------------------------------------------
  // 64-bit PDE: field f28 -> bits[39:12]; flags {W,R,SUPER,V} -> bits[3:0]
  function automatic logic [63:0] mk_pde(input logic [27:0] f28,
                                         input logic v, input logic s,
                                         input logic r, input logic w);
    return {24'd0, f28, 12'd0} | {60'd0, w, r, s, v};
  endfunction
  // 64-bit PTE: ppn -> bits[39:12]; flags {SPARSE,W,R,0,V} -> bits[4:0]
  function automatic logic [63:0] mk_pte(input logic [27:0] ppn,
                                         input logic v, input logic r,
                                         input logic w, input logic sp);
    return {24'd0, ppn, 12'd0} | {59'd0, sp, w, r, 1'b0, v};
  endfunction

  task automatic w64(input logic [39:0] a, input logic [63:0] d);
    ptmem[pm_idx(a)] = d;
  endtask
  task automatic w64e(input logic [39:0] a);
    ptmem_err[pm_idx(a)] = 1'b1;
  endtask
  // L1 PDE for index l1 under root proot; f28 = PDE[39:12]
  //   (non-super: L0-table PPN = table_PA>>12 ; super: {superbase19,9'b0})
  task automatic set_pde(input logic [39:0] proot, input logic [8:0] l1,
                         input logic v, input logic s, input logic r,
                         input logic w, input logic [27:0] f28);
    w64(proot + {28'd0, l1, 3'b000}, mk_pde(f28, v, s, r, w));
  endtask
  // L0 PTE for index l0 under 4KiB-aligned table base tbl; ppn = PA[39:12]
  task automatic set_pte(input logic [39:0] tbl, input logic [8:0] l0,
                         input logic v, input logic r, input logic w,
                         input logic sp, input logic [27:0] ppn);
    w64(tbl + {28'd0, l0, 3'b000}, mk_pte(ppn, v, r, w, sp));
  endtask

  // ------------------------------------------------------------------
  // request driver: issue one translation, wait for its response
  // ------------------------------------------------------------------
  task automatic send_req(input logic [39:0] va, input logic we,
                          input logic [7:0] asid, input logic [39:0] proot);
    int unsigned tgt;
    begin
      tgt = rsp_n + 1;
      @(negedge clk);
      req_valid_i = 1'b1; req_va_i = va; req_we_i = we;
      req_asid_i = asid;   pt_root_i = proot;
      while (rsp_n < tgt) @(negedge clk);
      req_valid_i = 1'b0;
    end
  endtask

  // ------------------------------------------------------------------
  // invalidation pulses (level-sensitive; held high across one posedge)
  // ------------------------------------------------------------------
  task automatic do_inval_all;
    begin
      @(negedge clk); inval_all_i = 1'b1;
      @(posedge clk); @(negedge clk); inval_all_i = 1'b0;
    end
  endtask
  task automatic do_inval_asid(input logic [7:0] a);
    begin
      @(negedge clk); inval_asid_i = 1'b1; inval_asid_val_i = a;
      @(posedge clk); @(negedge clk);
      inval_asid_i = 1'b0; inval_asid_val_i = 8'd0;
    end
  endtask
  task automatic do_inval_va(input logic [39:0] v, input logic [7:0] a);
    begin
      @(negedge clk); inval_va_i = 1'b1; inval_va_val_i = v;
                        inval_asid_val_i = a;
      @(posedge clk); @(negedge clk);
      inval_va_i = 1'b0; inval_va_val_i = 40'd0; inval_asid_val_i = 8'd0;
    end
  endtask

  // ------------------------------------------------------------------
  // main
  // ------------------------------------------------------------------
  initial begin
    // defaults
    rst_n=0; req_valid_i=0; req_va_i=0; req_we_i=0; req_asid_i=0; pt_root_i=0;
    inval_all_i=0; inval_asid_i=0; inval_asid_val_i=0;
    inval_va_i=0; inval_va_val_i=0;
    off_reqv=0; off_va=0; off_we=0; off_asid=0; off_proot=0;
    off_invalall=0; off_invalasid_en=0; off_invalasid=0;
    off_invalva_en=0; off_invalva=0; off_ptw_ready=0; off_ptw_rv=0; off_ptw_err=0;
    off_ptw_data=0;
    for (int i=0;i<PMEM_QW;i++) ptmem[i]=64'd0;
    ptmem_err = '0;
    checks=0; errors=0;

    repeat (6) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ================================================================
    // CASE 1 — cold 4 KiB miss -> L1+L0 PTW -> warm same-page TLB hit
    //   proot=0x1000, PDE[0]->L0tbl@0x2000, PTE[0x123]->ppn 0x50 (PA 0x50000)
    //   VA 0x00123456: l1=0 l0=0x123 off=0x456 -> PA 0x50456
    // ================================================================
    begin : case1
      logic [31:0] h0,m0,f0; int unsigned p0;
      set_pde(40'h0000_0000_0000_1000, 9'd0, 1'b1,1'b0,1'b1,1'b1, 28'd2);
      set_pte(40'h0000_0000_0000_2000, 9'h123, 1'b1,1'b1,1'b1,1'b0, 28'h50);
      do_inval_all;
      @(negedge clk); h0=perf_hits_o; m0=perf_misses_o; f0=perf_faults_o; p0=ptw_rd_count;
      send_req(40'h0000_0000_0012_3456, 1'b0, 8'd0, 40'h0000_0000_0000_1000);
      chk_rsp("c1 cold", 40'h00123456, 40'h0000_0000_0005_0456, 1'b0, 2'd0, 1'b0);
      chk_val("c1 cold misses+1", {32'd0,perf_misses_o-m0}, 64'd1);
      chk_val("c1 cold hits+0",  {32'd0,perf_hits_o-h0},   64'd0);
      chk_val("c1 cold ptw==2",  {32'd0,ptw_rd_count-p0}, 64'd2);
      // warm hit: same 4KiB page, different offset -> no PTW traffic
      @(negedge clk); h0=perf_hits_o; m0=perf_misses_o; f0=perf_faults_o; p0=ptw_rd_count;
      send_req(40'h0000_0000_0012_3ABC, 1'b0, 8'd0, 40'h0000_0000_0000_1000);
      chk_rsp("c1 warm", 40'h00123ABC, 40'h0000_0000_0005_0ABC, 1'b0, 2'd0, 1'b0);
      chk_val("c1 warm hits+1",  {32'd0,perf_hits_o-h0},   64'd1);
      chk_val("c1 warm misses+0",{32'd0,perf_misses_o-m0}, 64'd0);
      chk_val("c1 warm ptw==0",  {32'd0,ptw_rd_count-p0}, 64'd0);
      $display("CASE 1 cold-miss + warm-hit: ok");
    end

    // ================================================================
    // CASE 2 — 2 MiB superpage leaf (SUPER=1 skips L0 walk)
    //   proot=0x3000, PDE[l1=2] SUPER -> superbase PA 0x800000
    //   VA1=0x441234 (va[20:0]=0x41234) -> PA 0x841234
    //   VA2=0x449234 (va[20:0]=0x49234, diff 4KiB page) -> PA 0x849234
    // ================================================================
    begin : case2
      int unsigned p0;
      // superbase = PA[39:21] of 0x800000 = 4 ; f28 = {4, 9'b0} = 0x800
      set_pde(40'h0000_0000_0000_3000, 9'd2, 1'b1,1'b1,1'b1,1'b1, 28'h800);
      do_inval_all;
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0044_1234, 1'b0, 8'd0, 40'h0000_0000_0000_3000);
      chk_rsp("c2 super VA1", 40'h00441234, 40'h0000_0000_0084_1234, 1'b0, 2'd0, 1'b0);
      send_req(40'h0000_0000_0044_9234, 1'b0, 8'd0, 40'h0000_0000_0000_3000);
      chk_rsp("c2 super VA2", 40'h00449234, 40'h0000_0000_0084_9234, 1'b0, 2'd0, 1'b0);
      // two distinct 4KiB pages in the same 2MiB superpage: 1 PTW read each
      chk_val("c2 super ptw==2", {32'd0,ptw_rd_count-p0}, 64'd2);
      // repeat VA1 -> TLB hit, no further PTW
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0044_1234, 1'b0, 8'd0, 40'h0000_0000_0000_3000);
      chk_rsp("c2 super VA1 hit", 40'h00441234, 40'h0000_0000_0084_1234, 1'b0, 2'd0, 1'b0);
      chk_val("c2 super hit ptw==0", {32'd0,ptw_rd_count-p0}, 64'd0);
      $display("CASE 2 2MiB-superpage: ok");
    end

    // ================================================================
    // CASE 3 — permissions, unmapped, PTW bus error, fault_va latch
    //   proot=0x5000:
    //     l1=0 -> L0tbl@0x6000, PTE[0] RO page ppn 0x40 -> PA 0x40000
    //     l1=1 -> L0tbl@0x7000, PTE[3] V=0 (unmapped L0)
    //     l1=5 -> PDE V=0 (unmapped L1)
    //     l1=2 -> L0tbl@0x8000, PTE[4] @0x8020 bus-error
    // ================================================================
    begin : case3
      logic [39:0] fv;
      set_pde(40'h0000_0000_0000_5000, 9'd0, 1'b1,1'b0,1'b1,1'b0, 28'h6);
      set_pte(40'h0000_0000_0000_6000, 9'd0,  1'b1,1'b1,1'b0,1'b0, 28'h40);
      set_pde(40'h0000_0000_0000_5000, 9'd1, 1'b1,1'b0,1'b1,1'b1, 28'h7);
      set_pte(40'h0000_0000_0000_7000, 9'd3,  1'b0,1'b0,1'b0,1'b0, 28'h0);
      // l1=5 PDE left 0 -> V=0 (unmapped L1)
      set_pde(40'h0000_0000_0000_5000, 9'd2, 1'b1,1'b0,1'b1,1'b1, 28'h8);
      w64e(40'h0000_0000_0000_8020);            // PTE[4] under tbl 0x8000 -> bus err
      do_inval_all;

      // read-only page: read ok (miss+cache), write -> PERM fault on HIT
      @(negedge clk);
      send_req(40'h0000_0000_0000_0321, 1'b0, 8'd0, 40'h0000_0000_0000_5000);
      chk_rsp("c3 ro read", 40'h00000321, 40'h0000_0000_0004_0321, 1'b0, 2'd0, 1'b0);
      @(negedge clk);
      send_req(40'h0000_0000_0000_0321, 1'b1, 8'd0, 40'h0000_0000_0000_5000);
      chk_rsp("c3 ro write", 40'h00000321, 40'h0, 1'b1, 2'd2, 1'b0);
      fv = fault_va_o; chk_val("c3 ro write fault_va", {24'd0,fv}, 64'h321);

      // unmapped L0 (PTE.V=0) -> cause UNMAPPED ; VA=0x203111 l1=1 l0=3
      send_req(40'h0020_3111, 1'b0, 8'd0, 40'h0000_0000_0000_5000);
      chk_rsp("c3 unmap L0", 40'h00203111, 40'h0, 1'b1, 2'd1, 1'b0);
      fv = fault_va_o; chk_val("c3 unmapL0 fault_va", {24'd0,fv}, 64'h00203111);

      // unmapped L1 (PDE.V=0) -> cause UNMAPPED ; VA=0xA00456 l1=5
      send_req(40'h00A0_0456, 1'b0, 8'd0, 40'h0000_0000_0000_5000);
      chk_rsp("c3 unmap L1", 40'h00A00456, 40'h0, 1'b1, 2'd1, 1'b0);
      fv = fault_va_o; chk_val("c3 unmapL1 fault_va", {24'd0,fv}, 64'h00A00456);

      // PTW bus error on the L0 PTE read -> cause PTW_BUS_ERR ; VA=0x404222
      send_req(40'h0040_4222, 1'b0, 8'd0, 40'h0000_0000_0000_5000);
      chk_rsp("c3 bus err", 40'h00404222, 40'h0, 1'b1, 2'd3, 1'b0);
      fv = fault_va_o; chk_val("c3 buserr fault_va", {24'd0,fv}, 64'h00404222);
      $display("CASE 3 perm/unmapped/bus-err faults: ok");
    end

    // ================================================================
    // CASE 4 — Vulkan sparse zero-page residency
    //   proot=0x9000, l1=0 -> L0tbl@0xA000, PTE[0] V=1 SPARSE_ZERO=1
    //   VA 0x777: read -> sparse, write -> sparse (dropped, no fault)
    // ================================================================
    begin : case4
      int unsigned p0;
      set_pde(40'h0000_0000_0000_9000, 9'd0, 1'b1,1'b0,1'b1,1'b1, 28'hA);
      set_pte(40'h0000_0000_0000_A000, 9'd0, 1'b1,1'b1,1'b1,1'b1, 28'h0);
      do_inval_all;
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_0777, 1'b0, 8'd0, 40'h0000_0000_0000_9000);
      chk_rsp("c4 sparse read", 40'h00000777, 40'h0000_0000_0000_0777, 1'b0, 2'd0, 1'b1);
      chk_val("c4 sparse read ptw==2", {32'd0,ptw_rd_count-p0}, 64'd2);
      // write to sparse: hits cached entry, dropped cleanly -> sparse, no fault
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_0777, 1'b1, 8'd0, 40'h0000_0000_0000_9000);
      chk_rsp("c4 sparse write", 40'h00000777, 40'h0000_0000_0000_0777, 1'b0, 2'd0, 1'b1);
      chk_val("c4 sparse write ptw==0", {32'd0,ptw_rd_count-p0}, 64'd0);
      $display("CASE 4 sparse zero-page: ok");
    end

    // ================================================================
    // CASE 5 — ASID isolation + selective/global TLB invalidation
    //   VA_X=0x7123 (l1=0,l0=7,off=0x123)
    //   prootA=0xB000 (ASID1) -> PA 0x30123 ; prootB=0xD000 (ASID2) -> PA 0x60123
    // ================================================================
    begin : case5
      int unsigned p0;
      // table A (ASID1 context)
      set_pde(40'h0000_0000_0000_B000, 9'd0, 1'b1,1'b0,1'b1,1'b1, 28'hC);
      set_pte(40'h0000_0000_0000_C000, 9'd7, 1'b1,1'b1,1'b1,1'b0, 28'h30);
      // table B (ASID2 context)
      set_pde(40'h0000_0000_0000_D000, 9'd0, 1'b1,1'b0,1'b1,1'b1, 28'hE);
      set_pte(40'h0000_0000_0000_E000, 9'd7, 1'b1,1'b1,1'b1,1'b0, 28'h60);
      do_inval_all;

      // both ASIDs map the SAME VA to DIFFERENT PAs; coexist in 2-way set
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd1, 40'h0000_0000_0000_B000);
      chk_rsp("c5 asid1 cold", 40'h00007123, 40'h0000_0000_0003_0123, 1'b0, 2'd0, 1'b0);
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd2, 40'h0000_0000_0000_D000);
      chk_rsp("c5 asid2 cold", 40'h00007123, 40'h0000_0000_0006_0123, 1'b0, 2'd0, 1'b0);
      // both now resident: repeat -> hits, no PTW
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd1, 40'h0000_0000_0000_B000);
      chk_rsp("c5 asid1 hit", 40'h00007123, 40'h0000_0000_0003_0123, 1'b0, 2'd0, 1'b0);
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd2, 40'h0000_0000_0000_D000);
      chk_rsp("c5 asid2 hit", 40'h00007123, 40'h0000_0000_0006_0123, 1'b0, 2'd0, 1'b0);
      chk_val("c5 both-hit ptw==0", {32'd0,ptw_rd_count-p0}, 64'd0);

      // inval_asid(1): evict ASID1 only; ASID2 must still hit
      do_inval_asid(8'd1);
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd2, 40'h0000_0000_0000_D000);
      chk_rsp("c5 asid2 surv asid-inval", 40'h00007123, 40'h0000_0000_0006_0123, 1'b0, 2'd0, 1'b0);
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd1, 40'h0000_0000_0000_B000);
      chk_rsp("c5 asid1 rewalk", 40'h00007123, 40'h0000_0000_0003_0123, 1'b0, 2'd0, 1'b0);
      chk_val("c5 asid1 rewalk ptw==2", {32'd0,ptw_rd_count-p0}, 64'd2);

      // inval_va(va_X, asid=2): evict ASID2's page; ASID1 still hits
      do_inval_va(40'h0000_0000_0000_7123, 8'd2);
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd1, 40'h0000_0000_0000_B000);
      chk_rsp("c5 asid1 surv va-inval", 40'h00007123, 40'h0000_0000_0003_0123, 1'b0, 2'd0, 1'b0);
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd2, 40'h0000_0000_0000_D000);
      chk_rsp("c5 asid2 rewalk", 40'h00007123, 40'h0000_0000_0006_0123, 1'b0, 2'd0, 1'b0);
      chk_val("c5 asid2 rewalk ptw==2", {32'd0,ptw_rd_count-p0}, 64'd2);

      // inval_all: flush everything -> next access misses
      do_inval_all;
      @(negedge clk); p0=ptw_rd_count;
      send_req(40'h0000_0000_0000_7123, 1'b0, 8'd1, 40'h0000_0000_0000_B000);
      chk_rsp("c5 asid1 post-flush", 40'h00007123, 40'h0000_0000_0003_0123, 1'b0, 2'd0, 1'b0);
      chk_val("c5 flush ptw==2", {32'd0,ptw_rd_count-p0}, 64'd2);
      $display("CASE 5 ASID isolation + invalidation: ok");
    end

    // ================================================================
    // CASE 6 — Enable=0 tie-off: all outputs stay 0
    // ================================================================
    begin : case6
      int bad6;
      bad6 = 0;
      @(negedge clk);
      off_reqv=1'b1; off_va=40'h0000_0000_0012_3456; off_we=1'b1;
      off_asid=8'hA5; off_proot=40'h0000_0000_0000_1000;
      off_invalall=1'b1; off_invalasid_en=1'b1; off_invalasid=8'hFF;
      off_invalva_en=1'b1; off_invalva=40'hFF_FFFF_FFFF;
      off_ptw_ready=1'b1; off_ptw_rv=1'b1; off_ptw_err=1'b1; off_ptw_data=64'hDEAD_BEEF;
      repeat (40) @(negedge clk);
      if (off_ready    !== 1'b0) begin $display("FAIL off: req_ready=%b", off_ready);    bad6++; end
      if (off_rspv     !== 1'b0) begin $display("FAIL off: rsp_valid=%b", off_rspv);     bad6++; end
      if (off_pa       !== 40'h0) begin $display("FAIL off: pa=%h", off_pa);            bad6++; end
      if (off_fault    !== 1'b0) begin $display("FAIL off: fault=%b", off_fault);        bad6++; end
      if (off_cause    !== 2'd0) begin $display("FAIL off: cause=%0d", off_cause);       bad6++; end
      if (off_sparse   !== 1'b0) begin $display("FAIL off: sparse=%b", off_sparse);      bad6++; end
      if (off_ptw_v    !== 1'b0) begin $display("FAIL off: ptw_valid=%b", off_ptw_v);    bad6++; end
      if (off_ptw_addr !== 40'h0) begin $display("FAIL off: ptw_addr=%h", off_ptw_addr); bad6++; end
      if (off_hits     !== 32'h0) begin $display("FAIL off: hits=%h", off_hits);         bad6++; end
      if (off_misses   !== 32'h0) begin $display("FAIL off: misses=%h", off_misses);     bad6++; end
      if (off_faults   !== 32'h0) begin $display("FAIL off: faults=%h", off_faults);     bad6++; end
      if (off_faultva  !== 40'h0) begin $display("FAIL off: faultva=%h", off_faultva);   bad6++; end
      if (bad6 == 0) $display("CASE off   Enable=0 tie-off: all outputs 0  ok");
      else           errors += bad6;
    end

    $display("--------------------------------------------------------");
    $display("tb_g6lc_apu_mmu: checks=%0d errors=%0d", checks, errors);
    if (errors == 0)
      $display("PASS tb_g6lc_apu_mmu cases=6 checks=%0d", checks);
    else
      $display("FAIL tb_g6lc_apu_mmu cases=6 checks=%0d errors=%0d", checks, errors);
    $finish;
  end

endmodule : tb_g6lc_apu_mmu
