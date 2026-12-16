// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
//
// Debug bench: reproduce the island_sim (sim_main.cpp) advanced spine scenarios
// against g6lc_ai_island_top with EnableDmaFetch=0, while $monitor-ing the
// completion FIFO push/pop stream and submit-path state.  Goal: identify why
// the C++ harness reports stale/wrong tickets and lost admissions.
//
// Not a pass/fail bench -- it dumps a trace; verdict is read from the log.

`timescale 1ns/1ps

module tb_g6lc_ai_island_dbg;
  import g6lc_ai_island_cfg_pkg::*;
  import g6lc_ai_desc_pkg::*;

  logic clk = 0, rst_ni = 0;
  always #5 clk = ~clk;   // 100 MHz-ish; matches other island TBs

  // MMIO master signals (mirrors sim_main.cpp)
  logic        req = 0, we = 0;
  logic [15:0] addr;
  logic [31:0] wdata;
  logic [31:0] rdata;
  logic        rvalid, rerror, irq;

  // Sideband / DMA tie-offs (EnableDmaFetch=0 spine smoke)
  logic        sb_enq_valid = 0;
  logic        sb_enq_ready;
  logic [7:0]  sb_qid = 0;
  logic [31:0] sb_ticket = 0;
  logic [31:0] sb_enq_ticket;
  logic [63:0] sb_desc_ptr = 0;
  logic [31:0] sb_last_ticket;
  logic [15:0] sb_last_status;
  logic        sb_has_completion, sb_retired_valid;
  logic [31:0] sb_retired_ticket;
  logic        dma_inval_valid, dma_inval_ready = 1, dma_inval_done = 1;
  logic [63:0] dma_inval_addr;
  logic        dram_init_done = 1;
  logic [AI_DRAM_MAX_CHANNELS-1:0][31:0] ch_r_beats = '0,
                                  ch_w_beats = '0;

  // axi_req_t/axi_resp_t are `logic` stubs under EnableDmaFetch=0.
  logic        axi_dma_req_o;
  logic        axi_dma_resp_i = 0;

  g6lc_ai_island_top #(
      .AiCfg          ( config_pkg::AiCfgOff ),
      .IslandCfg      ( g6lc_ai_island_cfg_pkg::AiIslandLatencyDefault ),
      .EnableDmaFetch ( 1'b0 ),
      .axi_req_t      ( logic ),
      .axi_resp_t     ( logic )
  ) dut (
      .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
      .req_i(req), .we_i(we), .addr_i(addr), .wdata_i(wdata),
      .rdata_o(rdata), .rvalid_o(rvalid), .rerror_o(rerror), .irq_o(irq),
      .sb_enq_valid_i(sb_enq_valid), .sb_enq_ready_o(sb_enq_ready),
      .sb_qid_i(sb_qid), .sb_ticket_i(sb_ticket), .sb_enq_ticket_o(sb_enq_ticket),
      .sb_desc_ptr_i(sb_desc_ptr),
      .sb_last_ticket_o(sb_last_ticket), .sb_last_status_o(sb_last_status),
      .sb_has_completion_o(sb_has_completion),
      .sb_retired_valid_o(sb_retired_valid), .sb_retired_ticket_o(sb_retired_ticket),
      .axi_dma_req_o(axi_dma_req_o), .axi_dma_resp_i(axi_dma_resp_i),
      .dma_inval_valid_o(dma_inval_valid), .dma_inval_addr_o(dma_inval_addr),
      .dma_inval_ready_i(dma_inval_ready), .dma_inval_done_i(dma_inval_done),
      .dram_init_done_i(dram_init_done),
      .ch_r_beats_i(ch_r_beats), .ch_w_beats_i(ch_w_beats)
  );

  // ---- internal trace -------------------------------------------------
  // Completion push stream + FIFO occupancy + submit path.
  always @(posedge clk) begin
    if (rst_ni) begin
      if (dut.cpl_push)
        $display("[%0t] CPL_PUSH  tkt=%0d st=%0d irq=%b  (engine dv tkt=%0d st=%0d)",
                 $time, dut.cpl_push_ticket, dut.cpl_push_status, dut.cpl_push_irq,
                 dut.done_ticket, dut.done_status);
      if (dut.cpl_pop)
        $display("[%0t] CPL_POP   count_before=%0d head_tkt=%0d head_st=%0d",
                 $time, dut.i_cpl_fifo.count_q,
                 dut.i_cpl_fifo.mem_q[dut.i_cpl_fifo.rd_q].ticket,
                 dut.i_cpl_fifo.mem_q[dut.i_cpl_fifo.rd_q].status);
      if (dut.submit_valid_mux)
        $display("[%0t] SUBMIT    src_sb=%b qid=%0d tkt=%0d pend=%b pulse=%b engstate=%0d",
                 $time, dut.submit_src_sb_mux, dut.submit_qid_mux,
                 dut.submit_ticket_mux, dut.db_pending_q, dut.submit_pulse_q,
                 dut.i_engine.state_q);
    end
  end

  // ---- MMIO helpers (mirror sim_main.cpp protocol) --------------------
  task automatic mwr(input logic [15:0] a, input logic [31:0] d);
    begin
      @(negedge clk); req <= 1; we <= 1; addr <= a; wdata <= d;
      @(posedge clk); #1;
      req <= 0; we <= 0;
    end
  endtask

  task automatic mrd(input logic [15:0] a, output logic [31:0] d);
    integer i;
    begin
      @(negedge clk); req <= 1; we <= 0; addr <= a;
      @(posedge clk); #1;
      req <= 0;
      // response registered: poll rvalid up to a few cycles
      d = '0;
      for (i = 0; i < 8; i++) begin
        @(negedge clk);
        if (rvalid) begin d = rdata; break; end
      end
    end
  endtask

  task automatic load_desc;
    logic [31:0] w [16];
    integer i;
    begin
      for (i = 0; i < 16; i++) w[i] = 0;
      w[0]  = 32'h0001_0002;         // version=2 op=GEMM
      w[1]  = 0;
      w[2]  = 8;  w[3]  = 8;          // m,n
      w[4]  = 8;                      // k
      w[5]  = 0x00080008;             // ld_ab
      w[6]  = 32'h8001_0000; w[7]  = 0;   // ptr_a
      w[8]  = 32'h8001_1000; w[9]  = 0;   // ptr_b
      w[10] = 32'h8001_2000; w[11] = 0;   // ptr_c
      w[12] = 0; w[13] = 0;           // ptr_scale
      w[14] = 32'h8001_3000; w[15] = 0;   // ptr_done
      for (i = 0; i < 16; i++) mwr(16'h0140 + i*4, w[i]);
    end
  endtask

  task automatic program_region(input int q, input logic [63:0] base,
                                input logic [63:0] limit, input logic [1:0] perm);
    logic [15:0] b;
    begin
      b = (q == 0) ? 16'h0120 : 16'h01A0 + (q-1)*16'h20;
      mwr(b + 16'h00, base[31:0]);
      mwr(b + 16'h04, base[63:32]);
      mwr(b + 16'h08, limit[31:0]);
      mwr(b + 16'h0C, limit[63:32]);
      mwr(b + 16'h10, {30'h0, perm});
    end
  endtask

  task automatic doorbell(input logic [7:0] qid, input logic [23:0] tkt);
    begin
      mwr(16'h0108, {tkt[23:0], qid});   // [30:8]=ticket [7:0]=qid
    end
  endtask

  task automatic claim;
    logic [31:0] d;
    begin
      mwr(16'h010C, 32'h1);
      mrd(16'h0110, d);
    end
  endtask

  logic [31:0] sticky, tkt, stat;

  initial begin
    repeat (4) @(posedge clk); rst_ni <= 1;
    repeat (4) @(posedge clk);

    $display("=== DBG: enable + region0 + good desc tkt=1 ===");
    mwr(16'h0100, 32'h1);
    program_region(0, 64'h8001_0000, 64'h8001_4000, 2'b11);
    load_desc;
    doorbell(8'd0, 24'd1);
    repeat (80) @(posedge clk);
    mrd(16'h010C, sticky); mrd(16'h0110, tkt); mrd(16'h0114, stat);
    $display("after tkt1: sticky=%h tkt=%0d st=%0d", sticky, tkt, stat & 16'hFFFF);
    claim;   // pop

    $display("=== DBG: disabled submit tkt=14 ===");
    mwr(16'h0100, 32'h0);
    load_desc;
    doorbell(8'd0, 24'd14);
    repeat (40) @(posedge clk);
    mrd(16'h010C, sticky); mrd(16'h0110, tkt); mrd(16'h0114, stat);
    $display("disabled tkt14: sticky=%h tkt=%0d st=%0d", sticky, tkt, stat & 16'hFFFF);
    claim;

    $display("=== DBG: re-enable, CPL multi-claim 20/21/22 ===");
    mwr(16'h0100, 32'h1);
    program_region(0, 64'h8001_0000, 64'h8001_4000, 2'b11);
    load_desc; doorbell(8'd0, 24'd20);
    repeat (60) @(posedge clk);
    load_desc; doorbell(8'd0, 24'd21);
    repeat (60) @(posedge clk);
    load_desc; doorbell(8'd0, 24'd22);
    repeat (120) @(posedge clk);
    mrd(16'h010C, sticky); mrd(16'h0110, tkt); mrd(16'h0114, stat);
    $display("CPL head: sticky=%h tkt=%0d st=%0d (expect tkt=20 st=0)", sticky, tkt, stat & 16'hFFFF);
    claim;
    mrd(16'h0110, tkt); mrd(16'h0114, stat); mrd(16'h010C, sticky);
    $display("after pop1: sticky=%h tkt=%0d st=%0d (expect tkt=21)", sticky, tkt, stat & 16'hFFFF);
    claim;
    mrd(16'h0110, tkt); mrd(16'h0114, stat); mrd(16'h010C, sticky);
    $display("after pop2: sticky=%h tkt=%0d st=%0d (expect tkt=22)", sticky, tkt, stat & 16'hFFFF);
    claim;
    mrd(16'h010C, sticky);
    $display("after pop3: sticky=%h (expect 0)", sticky);

    $display("=== DBG: qid=1 tkt=30 ===");
    program_region(1, 64'h8001_0000, 64'h8001_4000, 2'b11);
    load_desc; doorbell(8'd1, 24'd30);
    repeat (80) @(posedge clk);
    mrd(16'h010C, sticky); mrd(16'h0110, tkt); mrd(16'h0114, stat);
    $display("qid1 tkt30: sticky=%h tkt=%0d st=%0d (expect tkt=30 st=0)", sticky, tkt, stat & 16'hFFFF);
    claim;

    $display("=== DBG: invalid qid=2 tkt=31 (doorbell) ===");
    load_desc; doorbell(8'd2, 24'd31);
    repeat (40) @(posedge clk);
    mrd(16'h010C, sticky); mrd(16'h0110, tkt); mrd(16'h0114, stat);
    $display("badqid2 tkt31: sticky=%h tkt=%0d st=%0d (expect tkt=31 st=5)", sticky, tkt, stat & 16'hFFFF);
    claim;

    $display("=== DBG DONE ===");
    $finish;
  end

endmodule
