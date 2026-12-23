// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed unit testbench for the frontend post-fetch-exception fetch hold
// (fe_ex_hold_q in core/fetch_B/frontend.sv). A fetch that returns an I$
// exception must stop the sequential +0x10/+0x20/+0x30 demand/prefetch
// cascade until a redirect (flush / trap / mispredict / replay / reseed)
// re-seeds the stream.
//
// The live `frontend` is exercised at the hyp8 shape
// (g6lc64_hyp8_config_pkg::g6lc_cfg -> build_config, NrIssuePorts=4 so
// FtqEn=1/FdipEn=1/LoopBufEn=1, NrHarts=1 so SmtEn=0) against a behavioral
// one-outstanding I$ stub that echoes the request token/vaddr and injects a
// fetch exception on the next DEMAND accept (prefetch replies are discarded
// by want_pf_q and never reach icache_take, so fault injection is qualified
// on dut.demand_req).
//
// Cases:
//   C1  normal stream: ex.valid=0 replies stream, fe_ex_hold_q stays 0.
//   C2  post-fault suppression: a demand reply with ex.valid=1,
//       cause=INSTR_PAGE_FAULT engages the hold -> icache_dreq_o.req==0.
//   C3  flush_i + ex_valid_i trap release -> fetch resumes at trap_vector_base.
//   C4  is_mispredict release -> fetch resumes at the resolve target.
//   C5  same-cycle flush_i+ex_valid_i coincident with the ex reply consume:
//       the clear wins over the set (no deadlock), resume at trap vector.
//
// Compile/run: remote pinned PGO Verilator 5.008 (--binary --timing --assert)
// against the materialized hyp8 core flist with this file as top module.

module tb_g6lc_fe_ex_hold_hyp8;
  localparam config_pkg::g6lc_cfg_t C =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
  localparam g6lc_hyp_pkg::g6lc_hyp_cfg_t HC = g6lc_config_pkg::HypCfg;

  localparam int unsigned VLEN   = C.VLEN;
  localparam int unsigned XLEN   = C.XLEN;
  localparam int unsigned GPLEN  = C.GPLEN;
  localparam int unsigned FW     = C.FETCH_WIDTH;
  localparam int unsigned USERW  = C.FETCH_USER_WIDTH;
  localparam int unsigned NI     = C.NrIssuePorts;
  localparam int unsigned NH     = C.NrHarts;
  localparam int unsigned HW     = (NH <= 1) ? 1 : $clog2(NH);
  localparam int unsigned TBITS  = C.TRANS_ID_BITS;

  localparam logic [VLEN-1:0] BOOT     = 64'h0000_0000_8000_0000;
  localparam logic [VLEN-1:0] TRAP_VEC = 64'h0000_0000_8000_1000;
  localparam logic [VLEN-1:0] MISP_TGT = 64'h0000_0000_8000_2000;
  localparam logic [XLEN-1:0] C2_TVAL  = 64'h0000_1a40_0000_0000;

  // ---- parameter-type payloads (field-exact with g6lc_core.sv) -------------
  typedef struct packed {
    logic [XLEN-1:0]  cause;
    logic [XLEN-1:0]  tval;
    logic [GPLEN-1:0] tval2;
    logic [31:0]      tinst;
    logic             gva;
    logic             valid;
  } exc_t;

  typedef struct packed {
    g6lc_core_pkg::cf_t cf;
    logic [VLEN-1:0]    predict_address;
    logic             ckpt_v;
    logic [7:0]       ckpt_idx;
    logic             is_call;
    logic             is_ret;
  } bp_t;

  typedef struct packed {
    logic [VLEN-1:0]  address;
    logic [31:0]      instruction;
    bp_t              branch_predict;
    exc_t             ex;
    logic [HW-1:0]    hart_id;
  } entry_t;

  typedef struct packed {
    logic             valid;
    logic [VLEN-1:0]  pc;
    logic [VLEN-1:0]  target_address;
    logic             is_mispredict;
    logic             is_taken;
    g6lc_core_pkg::cf_t cf_type;
    logic [HW-1:0]    hart_id;
    logic             ckpt_restore;
    logic [TBITS-1:0] trans_id;
    logic             ckpt_v;
    logic [7:0]       ckpt_idx;
    logic             is_call;
    logic [VLEN-1:0]  next_pc;
  } bpr_t;

  typedef struct packed {
    logic             req;
    logic             kill_s1;
    logic             kill_s2;
    logic             spec;
    logic [1:0]       token;
    logic [VLEN-1:0]  vaddr;
  } idreq_t;

  typedef struct packed {
    logic             ready;
    logic             valid;
    logic [FW-1:0]    data;
    logic [USERW-1:0] user;
    logic [1:0]       token;
    logic [VLEN-1:0]  vaddr;
    exc_t             ex;
  } idrsp_t;

  // ---- clock / reset / stimulus -------------------------------------------
  logic clk = 0, rst_n = 0;
  logic flush_manual = 0, exvalid_manual = 0;
  logic [VLEN-1:0] trap_base = TRAP_VEC;
  logic [VLEN-1:0] epc_in = '0, smt_npc = '0, pc_commit = '0;
  bpr_t rb = '0;

  idreq_t req;
  idrsp_t rsp;

  // I-cache stub: registered one-cycle response; echoes token/vaddr; injects
  // an exception only on a DEMAND accept while ex_arm is set.
  logic            rsp_ready = 1;
  logic            rsp_v_q = 0;
  logic [VLEN-1:0] rsp_a_q = '0;
  logic [FW-1:0]   rsp_d_q = '0;
  logic [1:0]      rsp_t_q = '0;
  exc_t            rsp_ex_q;
  bit              ex_arm = 0;
  logic [XLEN-1:0] inj_cause = 0;
  logic [XLEN-1:0] inj_tval  = 0;

  wire accept = req.req && rsp_ready;

  function automatic logic [FW-1:0] data_for(input logic [VLEN-1:0] a);
    // compressed-NOP stream: no control flow -> clean sequential fetch, no
    // loop-buffer arm, no branch-predict pending.
    return {(FW/16){16'h0001}};
  endfunction

  // C5 coincidence: flush_i/ex_valid_i go high exactly on the cycle a fetch
  // exception reply is being consumed (icache_take && valid && ex.valid), so
  // the clear has priority over the set in p_fe_ex_hold.
  //
  // Note: kill_s1 also fires on reseed_now/replay/smt_restore_flush, which the
  // bind-attached g6lc_fetch_dbg allow-set now observes directly (it was
  // extended to match the frontend kill_s1 expression), so no flush_i
  // back-feeding is needed here — and holding flush_i through the reseed
  // window would re-flush the just-reseeded FTQ.
  logic c5_arm = 0;
  wire  c5_consume = c5_arm && dut.icache_take && rsp.valid && rsp.ex.valid;
  wire  flush_i    = flush_manual | c5_consume;
  wire  ex_valid_i = exvalid_manual | c5_consume;

  // ---- DUT -----------------------------------------------------------------
  frontend #(
    .G6LCCfg      (C),
    .HypCfg       (HC),
    .bp_resolve_t (bpr_t),
    .fetch_entry_t(entry_t),
    .icache_dreq_t(idreq_t),
    .icache_drsp_t(idrsp_t)
  ) dut (
    .clk_i                    (clk),
    .rst_ni                   (rst_n),
    .boot_addr_i              (BOOT),
    .flush_bp_i               (1'b0),
    .flush_i                  (flush_i),
    .halt_i                   (1'b0),
    .halt_frontend_i          (1'b0),
    .fetch_translation_en_i   (1'b0),
    .set_pc_commit_i          (1'b0),
    .commit_hart_i            ('0),
    .pc_commit_i              (pc_commit),
    .mem_replay_pc_i          (1'b0),
    .commit_step_i            (1'b0),
    .ex_valid_i               (ex_valid_i),
    .resolved_branch_i        (rb),
    .eret_i                   (1'b0),
    .epc_i                    (epc_in),
    .trap_vector_base_i       (trap_base),
    .set_debug_pc_i           (1'b0),
    .debug_mode_i             (1'b0),
    .smt_hart_i               ('0),
    .smt_restore_i            (1'b0),
    .smt_npc_restore_i        (smt_npc),
    .peer_restart_valid_i     (1'b0),
    .peer_restart_pc_i        ('0),
    .npc_q_o                  (),
    .fetch_frontier_pc_o      (),
    .queue_oldest_valid_o     (),
    .queue_oldest_pc_o        (),
    .smt_trap_hold_o          (),
    .icache_dreq_o            (req),
    .icache_dreq_i            (rsp),
    .fetch_entry_o            (),
    .fetch_entry_valid_o      (),
    .fetch_entry_ready_i      ({NI{1'b1}}),
    .hyp_fe_override1_o       (),
    .hyp_fe_override2_o       ()
  );

  // ---- I-cache stub sequential logic ---------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rsp_v_q   <= 1'b0;
      rsp_ex_q  <= '0;
      rsp_a_q   <= '0;
      rsp_d_q   <= '0;
      rsp_t_q   <= '0;
    end else begin
      rsp_v_q <= accept;
      if (accept) begin
        rsp_a_q <= req.vaddr;
        rsp_d_q <= data_for(req.vaddr);
        rsp_t_q <= req.token;
        if (ex_arm && dut.demand_req) begin
          rsp_ex_q.valid <= 1'b1;
          rsp_ex_q.cause <= inj_cause;
          rsp_ex_q.tval  <= inj_tval;
          rsp_ex_q.tval2 <= '0;
          rsp_ex_q.tinst <= '0;
          rsp_ex_q.gva   <= 1'b0;
        end else begin
          rsp_ex_q.valid <= 1'b0;
        end
      end
    end
  end
  assign rsp = '{ready: rsp_ready, valid: rsp_v_q, data: rsp_d_q,
                user: '0, token: rsp_t_q, vaddr: rsp_a_q, ex: rsp_ex_q};

  // ---- helpers -------------------------------------------------------------
  int  errors  = 0;
  int  nchecks = 0;
  bit  wgot    = 0;
  task automatic tick; clk = 1; #2; clk = 0; #2; endtask
  task automatic check(input bit cond, input string msg);
    nchecks++;
    if (!cond) begin
      errors++;
      $display("FE_EX_HOLD_FAIL %s", msg);
    end
  endtask

  // tick until dut.fe_ex_hold_q===1 or timeout; wgot=1 if seen
  task automatic wait_hold(input int maxcyc);
    int i = 0; wgot = 0;
    while (i < maxcyc && !wgot) begin
      tick();
      if (dut.fe_ex_hold_q === 1'b1) wgot = 1;
      i++;
    end
  endtask

  // tick until a request/response for `target` appears or timeout; wgot=1 if seen
  task automatic wait_target(input logic [VLEN-1:0] target, input int maxcyc);
    int i = 0; wgot = 0;
    while (i < maxcyc && !wgot) begin
      tick();
      if ((req.req && (req.vaddr == target)) ||
          (rsp.valid && (rsp.vaddr == target))) wgot = 1;
      i++;
    end
  endtask

  // tick n times asserting icache_dreq_o.req stays 0
  task automatic hold_low_check(input int n, input string tag);
    int i;
    for (i = 0; i < n; i++) begin
      tick();
      nchecks++;
      if (req.req !== 1'b0) begin
        errors++;
        $display("FE_EX_HOLD_FAIL %s req_high_during_hold req=%b vaddr=%h",
                 tag, req.req, req.vaddr);
      end
    end
  endtask

  // ===========================================================================
  initial begin
    int i;
    bit ok;
    $display("TB_FE_EX_HOLD start VLEN=%0d FW=%0d NI=%0d NH=%0d FtqDepth=%0d Fdip=%0d Lbuf=%0d",
             VLEN, FW, NI, NH, C.FtqDepth, C.FdipEn, C.LoopBufEn);

    // reset + let the stream bootstrap
    repeat (3) tick();
    rst_n = 1;
    repeat (8) tick();

    // ============================ C1: normal stream =========================
    // ex_arm=0 -> every reply is a clean fetch; hold must never engage.
    begin : c1
      int reqcyc = 0, rspcyc = 0;
      for (i = 0; i < 40; i++) begin
        tick();
        if (req.req) reqcyc++;
        if (rsp.valid) rspcyc++;
        nchecks++;
        if (dut.fe_ex_hold_q !== 1'b0) begin
          errors++;
          $display("FE_EX_HOLD_FAIL C1 hold_set_without_fault cyc=%0d", i);
        end
      end
      check(reqcyc > 0, "C1 no icache requests issued");
      check(rspcyc > 0, "C1 no icache responses received");
      $display("FE_EX_HOLD_C1 reqcyc=%0d rspcyc=%0d", reqcyc, rspcyc);
    end

    // ====================== C2: post-fault suppression ======================
    // Arm an INSTR_PAGE_FAULT on the next DEMAND accept; once the hold
    // engages, icache_dreq_o.req must stay 0 (no +0x10/+0x20/+0x30 cascade).
    begin : c2
      inj_cause = riscv::INSTR_PAGE_FAULT;
      inj_tval  = C2_TVAL;
      ex_arm    = 1;
      wait_hold(80);
      nchecks++;
      check(wgot, "C2 hold_never_engaged");
      if (wgot) begin
        $display("FE_EX_HOLD_C2 hold_engaged");
        hold_low_check(10, "C2");
      end
      ex_arm = 0; inj_cause = 0; inj_tval = 0;
    end

    // ============== C3: flush_i + ex_valid_i trap release ====================
    // Assert flush_i=1, ex_valid_i=1, trap_vector_base_i=TRAP_VEC for one
    // cycle: clears the hold and redirects fetch to the trap vector.
    begin : c3
      trap_base      = TRAP_VEC;
      flush_manual   = 1;
      exvalid_manual = 1;
      tick();                 // SRC_EX (trap) redirect registers
      exvalid_manual = 0;     // commit event is a 1-cycle pulse; flush held
      tick();                 // one more cycle spanning reseed_now->kill_s1
      flush_manual  = 0;      // (g6lc_fetch_dbg now accepts reseed kills);
                             // release -> FTQ reseeded head survives
      wait_target(TRAP_VEC, 120);   // reseeded head survives, fetch resumes
      nchecks++;
      check(wgot, "C3 fetch did not resume at trap vector");
      ok = 1;
      for (i = 0; i < 20; i++) begin
        tick();
        if (dut.fe_ex_hold_q !== 1'b0) ok = 0;
      end
      nchecks++;
      check(ok, "C3 hold re-engaged after trap release");
    end

    // ================= C4: is_mispredict release =============================
    // Re-fault to re-engage the hold, then resolve a mispredict to MISP_TGT.
    begin : c4
      inj_cause = riscv::INSTR_PAGE_FAULT;
      inj_tval  = C2_TVAL;
      ex_arm    = 1;
      wait_hold(80);
      ex_arm = 0; inj_cause = 0; inj_tval = 0;  // fault consumed; stop re-faulting
      nchecks++;
      check(wgot, "C4 hold_never_reengaged");
      if (wgot) begin
        rb         = '0;
        rb.valid          = 1'b1;
        rb.pc             = BOOT;
        rb.target_address = MISP_TGT;
        rb.is_mispredict  = 1'b1;
        rb.is_taken       = 1'b1;
        rb.cf_type        = g6lc_core_pkg::Branch;
        rb.hart_id        = '0;
        rb.next_pc        = MISP_TGT;
        flush_manual      = 1;   // real mispredict also raises flush_if
        tick();                 // SRC_MISP registers; held one cycle to span
        rb = '0;                // reseed_now->kill_s1 (dbg accepts reseeds)
        tick();
        flush_manual = 0;
        wait_target(MISP_TGT, 120);
        nchecks++;
        check(wgot, "C4 fetch did not resume at mispredict target");
        ok = 1;
        for (i = 0; i < 20; i++) begin
          tick();
          if (dut.fe_ex_hold_q !== 1'b0) ok = 0;
        end
        nchecks++;
        check(ok, "C4 hold re-engaged after mispredict release");
      end
      ex_arm = 0; inj_cause = 0; inj_tval = 0;
    end

    // ====== C5: same-cycle flush_i + ex_valid_i coincident with ex reply =====
    // c5_consume drives flush_i/ex_valid_i high exactly on the consume cycle
    // of a demand fetch-exception reply: p_fe_ex_hold's clear branch wins over
    // the set branch, so the hold never engages and fetch resumes at trap_base.
    begin : c5
      trap_base = TRAP_VEC;
      c5_arm    = 1;
      inj_cause = riscv::INSTR_ACCESS_FAULT;
      inj_tval  = 64'h0000_0000_8000_3000;
      ex_arm    = 1;
      wait_target(TRAP_VEC, 160);
      nchecks++;
      check(wgot, "C5 fetch did not resume at trap vector");
      // decisive: over the post-release window the stream must issue requests
      // (no deadlock) and the hold must be clear at the end.
      begin : c5b
        int rq = 0, rs = 0;
        for (i = 0; i < 20; i++) begin
          tick();
          if (req.req) rq++;
          if (rsp.valid) rs++;
        end
        nchecks++;
        check(rq > 0 || rs > 0, "C5 stream deadlocked after coincident flush+ex");
        nchecks++;
        check(dut.fe_ex_hold_q === 1'b0, "C5 hold stuck after coincident flush+ex");
      end
      c5_arm = 0; ex_arm = 0; inj_cause = 0; inj_tval = 0;
    end

    if (errors == 0) begin
      $display("PASS tb_g6lc_fe_ex_hold_hyp8 cases=5 checks=%0d", nchecks);
      $finish;
    end else begin
      $display("FAIL tb_g6lc_fe_ex_hold_hyp8 cases=5 checks=%0d errors=%0d",
               nchecks, errors);
      $fatal(1);
    end
  end
endmodule
