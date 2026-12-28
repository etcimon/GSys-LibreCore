// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
//
// Isolated hyp8 leaf TB: commit_stage FENCE/FENCE.I drain gate
// (no_st_pending_i) versus every store-pending location in the
// HPDCACHE_WT D$ path — the WBUF grant skid, replay-table (RTAB) store
// entries and the uncached store path — under explicitly delayed memory
// responses.
//
// The wrapper's wbuffer_empty_o covers wbuf + grant skid + RTAB store
// entries + uncached in-flight stores; stores_quiet_o additionally
// requires an empty replay table. This bench instantiates the real
// g6lc_hpdcache_wrapper (if_adapter + hpdcache ctrl/PE/directory + real
// RTAB/WBUF/uncached handler, no mocks) behind commit_stage on port 0
// with the post-plain-store-grant queue empty, withholds memory R/B
// responses, and proves the fence cannot retire while a store is still
// parked in any of those locations — then fires exactly once with full
// ack/mack/csr + the scenario fence line + empty&&quiet after B.
//
// Scenarios (+plusarg):
//   default   RTAB: load A misses (refill withheld), load A+8 parks
//             read-only in the RTAB, store A links behind -> two live
//             RTAB slots. PASS token "PASS tb_g6lc_hpd_fence_hyp8 rtab".
//   +direct   same minus the second load -> one live RTAB slot (store
//             parked directly on the miss). PASS "... direct".
//   +uncached store to IO; AW/W captured, B withheld -> FENCE.I head.
//             PASS "... uncached".
//   +oracle_negative: final write-count oracle demands two AW/W pairs on
//             the single-store trace and must fail HPD_FENCE_ORACLE_NEGATIVE
//             on the first %Error line (proves the count gate is live).
//
// Any commit side-effect while a store is parked fails
// HPD_RTAB_EARLY_FENCE / HPD_UC_EARLY_FENCE; the pre-fix wrapper mutant
// (wbuffer_empty_o without the pending-store terms) must fail those
// markers independently. Any other failure does not qualify.
`timescale 1ns / 1ps
`include "g6lc_core_types.svh"
`include "hpdcache_typedef.svh"

module tb_g6lc_hpd_fence_hyp8;
  import g6lc_core_pkg::*;

  localparam config_pkg::g6lc_cfg_t C =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
  localparam int NUM_PORTS = 4;

  typedef `G6LC_BRANCHPREDICT_SBE_T(C) branchpredict_sbe_t;
  typedef `G6LC_EXCEPTION_T(C)         exception_t;
  typedef `G6LC_SCOREBOARD_ENTRY_T(C)  sbe_t;

  // Core-side D$ port types (same packed layout as
  // tb_g6lc_stq_zicclsm_hyp8.sv; core types are localparam inside
  // g6lc_core.sv so they cannot be imported).
  typedef logic [7:0] cbo_t;
  typedef struct packed {
    logic [C.DCACHE_INDEX_WIDTH-1:0] address_index;
    logic [C.DCACHE_TAG_WIDTH-1:0]   address_tag;
    logic [C.XLEN-1:0]               data_wdata;
    logic [C.DCACHE_USER_WIDTH-1:0]  data_wuser;
    logic                            data_req;
    logic                            data_we;
    logic [(C.XLEN/8)-1:0]           data_be;
    logic [1:0]                      data_size;
    logic [C.DcacheIdWidth-1:0]      data_id;
    logic                            kill_req;
    logic                            tag_valid;
    cbo_t                            cbo_op;
    logic [2:0]                      data_prot;
  } dcache_req_i_t;
  typedef struct packed {
    logic                            data_gnt;
    logic                            data_rvalid;
    logic [C.DcacheIdWidth-1:0]      data_rid;
    logic [C.XLEN-1:0]               data_rdata;
    logic [C.DCACHE_USER_WIDTH-1:0]  data_ruser;
  } dcache_req_o_t;

  // HPDcache user configuration: MC8 geometry only — 256 sets x 8 ways,
  // 128-bit lines (2x64b words), 64-bit memory, MSHR depth 8, WT policy,
  // OoO replay table (rtabEntries=8). Mirrors
  // g6lc_hpdcache_subsystem::hpdcacheSetConfig for this config.
  function automatic hpdcache_pkg::hpdcache_user_cfg_t mc_cfg();
    hpdcache_pkg::hpdcache_user_cfg_t u = '0;
    u.nRequesters            = NUM_PORTS + 1;
    u.paWidth                = C.PLEN;
    u.wordWidth              = C.XLEN;
    u.sets                   = C.DCACHE_NUM_WORDS;
    u.ways                   = C.DCACHE_SET_ASSOC;
    u.clWords                = C.DCACHE_LINE_WIDTH / C.XLEN;
    u.reqWords               = 1;
    u.reqTransIdWidth        = C.DcacheIdWidth;
    u.reqSrcIdWidth          = 3;
    u.victimSel              = hpdcache_pkg::HPDCACHE_VICTIM_RANDOM;
    u.dataWaysPerRamWord     = 2;
    u.dataSetsPerRam         = u.sets;
    u.dataRamByteEnable      = 1'b1;
    u.accessWords            = 1;
    u.mshrSets               = 1;
    u.mshrWays               = C.DcacheMshrDepth;
    u.mshrWaysPerRamWord     = u.mshrWays;
    u.mshrSetsPerRam         = 1;
    u.mshrRamByteEnable      = 1'b1;
    u.mshrUseRegbank         = 1'b1;
    u.cbufEntries            = C.WtDcacheWbufDepth;
    u.refillCoreRspFeedthrough = 1'b1;
    u.refillFifoDepth        = 2 * u.clWords;
    u.wbufDirEntries         = C.WtDcacheWbufDepth;
    u.wbufDataEntries        = u.wbufDirEntries;
    u.wbufWords              = 1;
    u.wbufTimecntWidth       = 3;
    u.rtabEntries            = 8;
    u.flushEntries           = u.wbufDirEntries;
    u.flushFifoDepth         = u.wbufDirEntries;
    u.memAddrWidth           = C.AxiAddrWidth;
    u.memIdWidth             = C.MEM_TID_WIDTH;
    u.memDataWidth           = C.AxiDataWidth;
    u.wtEn                   = 1'b1;
    u.lowLatency             = 1'b1;
    return u;
  endfunction
  localparam hpdcache_pkg::hpdcache_user_cfg_t HPDcacheUserCfg = mc_cfg();
  localparam hpdcache_pkg::hpdcache_cfg_t      HPDcacheCfg =
      hpdcache_pkg::hpdcacheBuildConfig(HPDcacheUserCfg);

  `HPDCACHE_TYPEDEF_MEM_ATTR_T(hpdcache_mem_addr_t, hpdcache_mem_id_t,
                               hpdcache_mem_data_t, hpdcache_mem_be_t, HPDcacheCfg);
  `HPDCACHE_TYPEDEF_MEM_REQ_T(hpdcache_mem_req_t, hpdcache_mem_addr_t,
                              hpdcache_mem_id_t);
  `HPDCACHE_TYPEDEF_MEM_RESP_R_T(hpdcache_mem_resp_r_t, hpdcache_mem_id_t,
                                 hpdcache_mem_data_t);
  `HPDCACHE_TYPEDEF_MEM_REQ_W_T(hpdcache_mem_req_w_t, hpdcache_mem_data_t,
                                hpdcache_mem_be_t);
  `HPDCACHE_TYPEDEF_MEM_RESP_W_T(hpdcache_mem_resp_w_t, hpdcache_mem_id_t);
  `HPDCACHE_TYPEDEF_REQ_ATTR_T(hpdcache_req_offset_t, hpdcache_data_word_t,
                               hpdcache_data_be_t, hpdcache_req_data_t,
                               hpdcache_req_be_t, hpdcache_req_sid_t,
                               hpdcache_req_tid_t, hpdcache_tag_t, HPDcacheCfg);
  `HPDCACHE_TYPEDEF_REQ_T(hpdcache_req_t, hpdcache_req_offset_t,
                          hpdcache_req_data_t, hpdcache_req_be_t,
                          hpdcache_req_sid_t, hpdcache_req_tid_t, hpdcache_tag_t);
  `HPDCACHE_TYPEDEF_RSP_T(hpdcache_rsp_t, hpdcache_req_data_t,
                          hpdcache_req_sid_t, hpdcache_req_tid_t);

  typedef logic [HPDcacheCfg.u.wbufTimecntWidth-1:0] hpdcache_wbuf_timecnt_t;
  localparam int NLW = HPDcacheCfg.nlineWidth;

  localparam logic [63:0] A    = 64'h8000_4000;
  localparam logic [63:0] IO   = 64'h1000_0000;
  localparam logic [63:0] DATA = 64'h1122_3344_5566_7788;

  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic rst_ni = 1'b0;

  bit uncached   = 1'b0;
  bit direct     = 1'b0;
  bit oracle_neg = 1'b0;
  bit done       = 1'b0;
  int  cyc       = 0;

  // Core-side D$ request/response arrays (port 1 = load unit, port 3 =
  // store/AMO; ports 0/2 unused). req_d is the task-driven copy; req is
  // a real clocked source (negedge) like the core's pipeline registers,
  // so every request path sees sequential-stimulus timing.
  dcache_req_i_t [NUM_PORTS-1:0] req_d = '0;
  dcache_req_i_t [NUM_PORTS-1:0] req;
  always_ff @(negedge clk or negedge rst_ni)
    if (!rst_ni) req <= '0;
    else         req <= req_d;
  dcache_req_o_t [NUM_PORTS-1:0] rsp;

  // Memory-side channels: separate ready=1 on AR/AW/W-addr; R/B are
  // driven explicitly with beats matching the captured request.
  logic ar_rdy = 1'b1, aw_rdy = 1'b1, wd_rdy = 1'b1;
  logic                  ar_valid, aw_valid, wd_valid;
  logic                  rrdy, wready;
  logic                  rvalid = 1'b0, bvalid = 1'b0;
  hpdcache_mem_req_t     ar_pay;
  hpdcache_mem_req_t     aw_pay;
  hpdcache_mem_req_w_t   wd_pay;
  hpdcache_mem_resp_r_t  rbeat = '0;
  hpdcache_mem_resp_w_t  bbeat = '0;
  logic                  inval = 1'b0;
  logic [NLW-1:0] inval_nline = '0;

  // commit_stage side: single FENCE/FENCE.I head on port 0
  sbe_t                       [C.NrCommitPorts-1:0] head = '{default: '0};
  logic [C.NrCommitPorts-1:0] live = '0;
  logic [C.NrCommitPorts-1:0] ack, mack;
  logic                      csr, fence, fence_i;
  logic                      empty, quiet;

  // Capture / bookkeeping
  int unsigned ar_cnt = 0, aw_cnt = 0, w_cnt = 0, rsp_cnt = 0;
  logic [7:0]                ar_len_q = '0;
  hpdcache_mem_id_t          ar_id_q   = '0;
  hpdcache_mem_addr_t        aw_addr_q = '0;
  hpdcache_mem_id_t          aw_id_q   = '0;
  hpdcache_pkg::hpdcache_mem_command_e aw_cmd_q;
  hpdcache_mem_data_t        w_data_q  = '0;
  hpdcache_mem_be_t          w_be_q    = '0;
  logic                      w_last_q  = 1'b0;
  bit got_r1 = 1'b0, got_r2 = 1'b0;

  // Fence-window bookkeeping
  bit          b_accepted = 1'b0;
  int unsigned fire_cnt   = 0;
  int unsigned r_hs_cnt   = 0;
  bit          b_hs_q     = 1'b0;

  commit_stage #(
      .G6LCCfg            (C),
      .HypCfg             (g6lc_config_pkg::HypCfg),
      .exception_t        (exception_t),
      .scoreboard_entry_t (sbe_t)
  ) commit (
      .clk_i                     (clk),
      .rst_ni                    (rst_ni),
      .halt_i                    (1'b0),
      .flush_dcache_i            (1'b0),
      .flush_i                   (1'b0),
      .exception_o               (),
      .dirty_fp_state_o          (),
      .single_step_i             (1'b0),
      .step_hart_i               ('0),
      .commit_instr_i            (head),
      .commit_drop_i             ('0),
      .commit_replay_i           ('0),
      .commit_bundle_valid_i     (live),
      .commit_ack_o              (ack),
      .commit_macro_ack_o        (mack),
      .waddr_o                   (),
      .wdata_o                   (),
      .we_gpr_o                  (),
      .whart_o                   (),
      .we_fpr_o                  (),
      .amo_resp_i                ('0),
      .pc_o                      (),
      .csr_op_o                  (),
      .csr_wdata_o               (),
      .csr_rdata_i               ('0),
      .csr_rdata_valid_i         (1'b1),
      .csr_write_fflags_o        (),
      .csr_exception_i           ('0),
      .commit_lsu_o              (),
      .commit_lsu_ready_i        (1'b0),
      .commit_lsu2_o             (),
      .commit_lsu_ready2_i       (1'b0),
      .commit_store_tid_o        (),
      .commit_store2_tid_o       (),
      .commit_tran_id_o          (),
      .amo_valid_commit_o        (),
      .no_st_pending_i           (empty),
      .commit_csr_o              (csr),
      .fence_i_o                 (fence_i),
      .fence_o                   (fence),
      .flush_commit_o            (),
      .replay_o                  (),
      .sfence_vma_o              (),
      .hfence_vvma_o             (),
      .hfence_gvma_o             (),
      .shared_tlb_flush_busy_i   (1'b0),
      .break_from_trigger_i      (1'b0)
  );

  // g6lc_hpdcache_wrapper — real adapter/PE/directory/RTAB/WBUF/UC.
  // Hierarchical probes used by the checks below:
  //   cache.i_hpdcache.rtab_empty / .rtab_empty_o / .rtab_store_pending_o
  //   cache.i_hpdcache.uc_ready / .uc_store_pending_o
  //   cache.wbuf_empty, cache.st_skid_q (raw WBUF + grant skid)
  g6lc_hpdcache_wrapper #(
      .G6LCCfg               (C),
      .HPDcacheCfg           (HPDcacheCfg),
      .dcache_req_i_t        (dcache_req_i_t),
      .dcache_req_o_t        (dcache_req_o_t),
      .NumPorts              (NUM_PORTS),
      .NrHwPrefetchers       (4),
      .hpdcache_mem_addr_t   (hpdcache_mem_addr_t),
      .hpdcache_mem_id_t     (hpdcache_mem_id_t),
      .hpdcache_mem_data_t   (hpdcache_mem_data_t),
      .hpdcache_mem_be_t     (hpdcache_mem_be_t),
      .hpdcache_mem_req_t    (hpdcache_mem_req_t),
      .hpdcache_mem_req_w_t  (hpdcache_mem_req_w_t),
      .hpdcache_mem_resp_r_t (hpdcache_mem_resp_r_t),
      .hpdcache_mem_resp_w_t (hpdcache_mem_resp_w_t),
      .hpdcache_req_offset_t (hpdcache_req_offset_t),
      .hpdcache_data_word_t  (hpdcache_data_word_t),
      .hpdcache_req_data_t   (hpdcache_req_data_t),
      .hpdcache_req_be_t     (hpdcache_req_be_t),
      .hpdcache_req_sid_t    (hpdcache_req_sid_t),
      .hpdcache_req_tid_t    (hpdcache_req_tid_t),
      .hpdcache_tag_t        (hpdcache_tag_t),
      .hpdcache_req_t        (hpdcache_req_t),
      .hpdcache_rsp_t        (hpdcache_rsp_t),
      .hpdcache_wbuf_timecnt_t(hpdcache_wbuf_timecnt_t),
      .hpdcache_data_be_t    (hpdcache_data_be_t)
  ) cache (
      .clk_i                          (clk),
      .rst_ni                         (rst_ni),
      .dcache_enable_i                (1'b1),
      .dcache_flush_i                 (1'b0),
      .dcache_flush_ack_o             (),
      .dcache_miss_o                  (),
      .dcache_amo_req_i               ('0),
      .dcache_amo_resp_o              (),
      .dcache_req_ports_i             (req),
      .dcache_req_ports_o             (rsp),
      .wbuffer_empty_o                (empty),
      .wbuffer_not_ni_o               (),
      .stores_quiet_o                 (quiet),
      .hwpf_base_set_i                ('0),
      .hwpf_base_i                    ('0),
      .hwpf_base_o                    (),
      .hwpf_param_set_i               ('0),
      .hwpf_param_i                   ('0),
      .hwpf_param_o                   (),
      .hwpf_throttle_set_i            ('0),
      .hwpf_throttle_i                ('0),
      .hwpf_throttle_o                (),
      .hwpf_status_o                  (),
      .dcache_mem_req_read_ready_i    (ar_rdy),
      .dcache_mem_req_read_valid_o    (ar_valid),
      .dcache_mem_req_read_o          (ar_pay),
      .dcache_mem_resp_read_ready_o   (rrdy),
      .dcache_mem_resp_read_valid_i   (rvalid),
      .dcache_mem_resp_read_i         (rbeat),
      .dcache_mem_resp_read_inval_i   (inval),
      .dcache_mem_resp_read_inval_nline_i(inval_nline),
      .dcache_mem_req_write_ready_i   (aw_rdy),
      .dcache_mem_req_write_valid_o   (aw_valid),
      .dcache_mem_req_write_o         (aw_pay),
      .dcache_mem_req_write_data_ready_i(wd_rdy),
      .dcache_mem_req_write_data_valid_o(wd_valid),
      .dcache_mem_req_write_data_o    (wd_pay),
      .dcache_mem_resp_write_ready_o  (wready),
      .dcache_mem_resp_write_valid_i  (bvalid),
      .dcache_mem_resp_write_i        (bbeat),
      .cmo_valid_o                    (),
      .cmo_op_o                       (),
      .cmo_addr_o                     (),
      .cmo_ready_i                    (1'b0),
      .cmo_done_i                     (1'b0)
  );

  // Global watchdog: the whole scenario is a few hundred cycles.
  always @(posedge clk) begin
    if (rst_ni) cyc <= cyc + 1;
    if (rst_ni && !done && cyc >= 8000)
      $fatal(1, "HPD_FENCE_TIMEOUT cyc=%0d", cyc);
  end

  // Early-fence monitor: armed while the FENCE/FENCE.I head is presented
  // and no write B has been accepted yet — INCLUDING the B edge itself
  // (b_accepted only sets after that edge). Any commit side-effect pulse
  // while a store is still parked is the bug under test. The CSR two-phase
  // seen arms by itself; the earliest possible (buggy) fire is the cycle
  // after the seen arm.
  always @(posedge clk) begin
    if (rst_ni && live[0] && !b_accepted &&
        (ack[0] !== 1'b0 || mack[0] !== 1'b0 || csr !== 1'b0 ||
         fence !== 1'b0 || fence_i !== 1'b0)) begin
      if (uncached)
        $fatal(1, "HPD_UC_EARLY_FENCE");
      else
        $fatal(1, "HPD_RTAB_EARLY_FENCE");
    end
  end

  // Post-B watcher: exactly one correct fence pulse is allowed — full
  // ack+mack+csr with the scenario fence line and both empty/quiet. The
  // fence outputs are level-held while the head stays live, so the head
  // is consumed on the fire edge itself; any later side-effect pulse —
  // including after live drops — is a duplicate.
  always @(posedge clk) begin
    if (!rst_ni) begin
      fire_cnt <= 0;
    end else if (b_accepted &&
                 (ack[0] !== 1'b0 || mack[0] !== 1'b0 || csr !== 1'b0 ||
                  fence !== 1'b0 || fence_i !== 1'b0)) begin
      if (fire_cnt != 0 || !live[0]) $fatal(1, "HPD_FENCE_DUP");
      if ({ack[0],mack[0],csr,fence,fence_i,empty,quiet} !==
          {3'b111,!uncached,uncached,2'b11})
        $fatal(1, "HPD_FENCE_BAD_PULSE");
      fire_cnt      <= fire_cnt + 1;
      live[0]       <= 1'b0;
      head[0].valid <= 1'b0;
    end
  end

  // Handshake capture (posedge, pre-edge values): AR/AW/W request beats,
  // load responses on port 1, R/B beat accept counts.
  always @(posedge clk) begin
    if (rst_ni) begin
      if (ar_valid && ar_rdy) begin
        ar_cnt    <= ar_cnt + 1;
        $display("[TB] AR addr=%h len=%0d id=%0d cmd=%0d cacheable=%b cyc=%0d",
                 ar_pay.mem_req_addr, ar_pay.mem_req_len, ar_pay.mem_req_id,
                 ar_pay.mem_req_command, ar_pay.mem_req_cacheable, cyc);
        ar_len_q  <= ar_pay.mem_req_len;
        ar_id_q   <= ar_pay.mem_req_id;
        // Cached scenario: every AR must be a cacheable refill of line A —
        // proves the load was not misrouted down the uncached path.
        if (!uncached &&
            (ar_pay.mem_req_cacheable !== 1'b1 || ar_pay.mem_req_addr != A))
          $fatal(1, "HPD_AR_NOT_CACHEABLE cacheable=%b addr=%h want=%h",
                 ar_pay.mem_req_cacheable, ar_pay.mem_req_addr, A);
      end
      if (aw_valid && aw_rdy) begin
        aw_cnt    <= aw_cnt + 1;
        $display("[TB] AW addr=%h len=%0d id=%0d cmd=%0d cacheable=%b cyc=%0d",
                 aw_pay.mem_req_addr, aw_pay.mem_req_len, aw_pay.mem_req_id,
                 aw_pay.mem_req_command, aw_pay.mem_req_cacheable, cyc);
        aw_addr_q <= aw_pay.mem_req_addr;
        aw_id_q   <= aw_pay.mem_req_id;
        aw_cmd_q  <= aw_pay.mem_req_command;
        // Every store write is a single-beat 8-byte WRITE; cacheable iff
        // the scenario address is in a cached region.
        if (aw_pay.mem_req_command !== hpdcache_pkg::HPDCACHE_MEM_WRITE ||
            aw_pay.mem_req_cacheable !== (uncached ? 1'b0 : 1'b1) ||
            aw_pay.mem_req_len       !== '0 ||
            aw_pay.mem_req_size      !== hpdcache_pkg::get_hpdcache_mem_size(8))
          $fatal(1, "HPD_AW_FIELDS cmd=%0d cacheable=%b len=%0d size=%0d",
                 aw_pay.mem_req_command, aw_pay.mem_req_cacheable,
                 aw_pay.mem_req_len, aw_pay.mem_req_size);
      end
      if (wd_valid && wd_rdy) begin
        w_cnt    <= w_cnt + 1;
        $display("[TB] W data=%h be=%h last=%b cyc=%0d",
                 wd_pay.mem_req_w_data, wd_pay.mem_req_w_be,
                 wd_pay.mem_req_w_last, cyc);
        w_data_q <= wd_pay.mem_req_w_data;
        w_be_q   <= wd_pay.mem_req_w_be;
        w_last_q <= wd_pay.mem_req_w_last;
      end
      if (rsp[1].data_rvalid) begin
        rsp_cnt <= rsp_cnt + 1;
        if (rsp[1].data_rdata !== '0)
          $fatal(1, "HPD_READ_VALUE rid=%0d rdata=%h",
                 rsp[1].data_rid, rsp[1].data_rdata);
        if (rsp[1].data_rid == C.DcacheIdWidth'(1)) got_r1 <= 1'b1;
        if (rsp[1].data_rid == C.DcacheIdWidth'(2)) got_r2 <= 1'b1;
      end
      if (rvalid && rrdy) r_hs_cnt <= r_hs_cnt + 1;
      if (bvalid && wready) b_hs_q   <= 1'b1;
    end else begin
      r_hs_cnt <= 0;
      b_hs_q   <= 1'b0;
    end
  end

  task automatic tick();
    @(posedge clk); #1;
  endtask

  // Issue one core-side D$ request on port p and hold data_req until the
  // data_gnt posedge; req_d is driven #1 after a posedge so the negedge
  // req register captures a clean mid-cycle value, and address tag/index
  // stay stable through the next cycle (only data_req drops after grant).
  task automatic issue_dreq(input int p, input logic [63:0] addr,
                            input int tid, input bit we);
    int w = 0;
    @(posedge clk); #1;
    req_d[p] = '0;
    req_d[p].address_tag   = C.DCACHE_TAG_WIDTH'(addr >> C.DCACHE_INDEX_WIDTH);
    req_d[p].address_index = C.DCACHE_INDEX_WIDTH'(addr);
    req_d[p].data_wdata    = we ? DATA : '0;
    req_d[p].data_be       = '1;
    req_d[p].data_size     = 2'b11;
    req_d[p].data_id       = C.DcacheIdWidth'(tid);
    req_d[p].data_req      = 1'b1;
    req_d[p].data_we       = we;
    req_d[p].cbo_op        = cbo_t'(CBO_NONE);
    @(posedge clk);
    while (rsp[p].data_gnt !== 1'b1 && w < 4000) begin
      @(posedge clk);
      w = w + 1;
    end
    if (rsp[p].data_gnt !== 1'b1)
      $fatal(1, "HPD_GNT_TIMEOUT port=%0d w=%0d", p, w);
    #1;
    // One cycle after a store grant the skid must still cover the
    // grant->owner gap and the drain must still be closed.
    if (we && (!cache.st_skid_q || empty || quiet))
      $fatal(1, "HPD_GRANT_SKID skid=%b empty=%b quiet=%b",
             cache.st_skid_q, empty, quiet);
    req_d[p].data_req = 1'b0;
  endtask

  // Return `beats` zero-data R beats on the saved AR id, holding valid
  // until each beat is accepted (pre-edge handshake count).
  task automatic drive_r(input int beats);
    int base = int'(r_hs_cnt);
    int w = 0;
    for (int b = 0; b < beats; b++) begin
      rbeat.mem_resp_r_data  = '0;
      rbeat.mem_resp_r_last  = (b == beats - 1);
      rbeat.mem_resp_r_error = hpdcache_pkg::HPDCACHE_MEM_RESP_OK;
      rbeat.mem_resp_r_id    = ar_id_q;
      rvalid                 = 1'b1;
      w                      = 0;
      @(posedge clk); #1;
      while (int'(r_hs_cnt) <= base + b && w < 4000) begin
        @(posedge clk); #1;
        w = w + 1;
      end
      if (int'(r_hs_cnt) <= base + b)
        $fatal(1, "HPD_R_TIMEOUT beat=%0d w=%0d", b, w);
    end
    rvalid = 1'b0;
  endtask

  // Return the single write B on the saved AW id.
  task automatic drive_b();
    int w = 0;
    bbeat = '0;
    bbeat.mem_resp_w_is_atomic = 1'b0;
    bbeat.mem_resp_w_error     = hpdcache_pkg::HPDCACHE_MEM_RESP_OK;
    bbeat.mem_resp_w_id        = aw_id_q;
    bvalid                     = 1'b1;
    @(posedge clk); #1;
    while (!b_hs_q && w < 4000) begin
      @(posedge clk); #1;
      w = w + 1;
    end
    if (!b_hs_q) $fatal(1, "HPD_B_TIMEOUT w=%0d", w);
    #1;
    bvalid     = 1'b0;
    b_accepted = 1'b1;
  endtask

  // Present the FENCE (uncached=0) / FENCE.I (uncached=1) head on port 0,
  // hold it 6 cycles under the early-fence monitor (the CSR two-phase
  // seen arms by itself), then re-verify the store is still parked behind
  // a closed drain — empty and quiet must BOTH be 0, the raw WBUF must be
  // empty with no grant skid, and the UC/RTAB pending owner must hold.
  task automatic present_fence();
    head[0] = '0;
    head[0].valid    = 1'b1;
    head[0].fu       = CSR;
    head[0].op       = uncached ? FENCE_I : FENCE;
    head[0].trans_id = 'h2a;
    head[0].pc       = 64'h8000_4000;
    live[0]          = 1'b1;
    repeat (6) tick();
    if (empty !== 1'b0 || quiet !== 1'b0)
      $fatal(1, "HPD_FALSE_DRAIN empty=%b quiet=%b", empty, quiet);
    if (!cache.wbuf_empty || cache.st_skid_q)
      $fatal(1, "HPD_RAW_DRAIN wbuf_empty=%b skid=%b",
             cache.wbuf_empty, cache.st_skid_q);
    if (uncached) begin
      if (!cache.i_hpdcache.uc_store_pending_o || cache.i_hpdcache.uc_ready)
        $fatal(1, "HPD_UC_STATE pend=%b ready=%b",
               cache.i_hpdcache.uc_store_pending_o, cache.i_hpdcache.uc_ready);
    end else begin
      if (!cache.i_hpdcache.rtab_store_pending_o || cache.i_hpdcache.rtab_empty_o)
        $fatal(1, "HPD_RTAB_STATE pend=%b empty=%b",
               cache.i_hpdcache.rtab_store_pending_o, cache.i_hpdcache.rtab_empty_o);
    end
  endtask

  // After B: wait (bounded) for the single correct fence pulse, consume
  // the head, settle-watch for duplicates, then gate the exact final
  // request counts (the post-B watcher also fatals on any second or
  // malformed pulse, including after live drops).
  task automatic finish_fence();
    int w = 0;
    @(posedge clk); #1;
    while (fire_cnt == 0 && w < 800) begin
      @(posedge clk); #1;
      w = w + 1;
    end
    if (fire_cnt == 0)
      $fatal(1, "HPD_FENCE_NEVER fired=%0d w=%0d", fire_cnt, w);
    live[0]          = 1'b0;
    head[0].valid    = 1'b0;
    repeat (30) tick();
    if (fire_cnt != 1)
      $fatal(1, "HPD_FENCE_COUNT cnt=%0d", fire_cnt);
    if (ar_cnt != (uncached ? 0 : 1) ||
        rsp_cnt != (uncached ? 0 : (direct ? 1 : 2)))
      $fatal(1, "HPD_EXTRA_READ ar=%0d rsp=%0d", ar_cnt, rsp_cnt);
    if (aw_cnt != (oracle_neg ? 2 : 1) || w_cnt != (oracle_neg ? 2 : 1)) begin
      if (oracle_neg && aw_cnt == 1 && w_cnt == 1)
        $fatal(1, "HPD_FENCE_ORACLE_NEGATIVE");
      $fatal(1, "HPD_WRITE_COUNT aw=%0d w=%0d", aw_cnt, w_cnt);
    end
  endtask

  task automatic wait_ar();
    int n = 0;
    @(posedge clk); #1;
    while (ar_cnt == 0 && n < 4000) begin
      @(posedge clk); #1;
      n = n + 1;
    end
    if (ar_cnt == 0) $fatal(1, "HPD_AR_TIMEOUT n=%0d", n);
  endtask

  // Cached scenarios: dir=0 links the store behind a parked read (two
  // live RTAB slots); dir=1 parks the store directly on the single miss
  // (one live slot). The refill is withheld until after the fence hold.
  task automatic scenario_cached(input bit dir);
    int w = 0;
    issue_dreq(1, A, 1, 1'b0);
    wait_ar();
    if (!dir) begin
      // Second load A+8 (same line, different tid) parks read-only.
      issue_dreq(1, A + 64'h8, 2, 1'b0);
    end
    repeat (3) tick();
    if (!dir) begin
      // Two loads: the second parks a read-only RTAB entry behind the
      // first miss — drain stays open for stores (empty=1) but checkpoint
      // quiet is closed by the non-empty table.
      if (cache.i_hpdcache.rtab_empty || !empty || quiet)
        $fatal(1, "HPD_RTAB_PRECOND rtab_empty=%b empty=%b quiet=%b",
               cache.i_hpdcache.rtab_empty, empty, quiet);
    end else begin
      // One load: the miss sits in the MSHR, the RTAB is still empty and
      // the whole drain is open until the store arrives.
      if (!cache.i_hpdcache.rtab_empty || !empty || !quiet)
        $fatal(1, "HPD_RTAB_PRECOND rtab_empty=%b empty=%b quiet=%b",
               cache.i_hpdcache.rtab_empty, empty, quiet);
    end
    if (aw_cnt != 0 || w_cnt != 0)
      $fatal(1, "HPD_RTAB_PRECOND_WRITES aw=%0d w=%0d", aw_cnt, w_cnt);
    // Store A parks in the RTAB behind the pending read(s); it must not
    // reach the WBUF or memory while the read is still pending.
    issue_dreq(3, A, 3, 1'b1);
    repeat (3) tick();
    if (cache.i_hpdcache.rtab_empty || !cache.wbuf_empty || cache.st_skid_q)
      $fatal(1, "HPD_RTAB_STORE_PRECOND rtab_empty=%b wbuf_empty=%b skid=%b",
             cache.i_hpdcache.rtab_empty, cache.wbuf_empty, cache.st_skid_q);
    if ($countones(cache.i_hpdcache.hpdcache_ctrl_i.hpdcache_rtab_i.valid_q) !=
        (dir ? 1 : 2))
      $fatal(1, "HPD_RTAB_LIVE_SLOTS slots=%0d want=%0d",
             $countones(cache.i_hpdcache.hpdcache_ctrl_i.hpdcache_rtab_i.valid_q),
             dir ? 1 : 2);
    if (aw_cnt != 0 || w_cnt != 0)
      $fatal(1, "HPD_RTAB_STORE_MEMWR aw=%0d w=%0d", aw_cnt, w_cnt);
    // FENCE head: monitor every edge until B (inclusive).
    present_fence();
    // Return the two-beat zero refill on the saved miss id.
    if (ar_len_q != 8'd1)
      $fatal(1, "HPD_RTAB_AR_LEN len=%0d (want 1 -> two 64b beats)", ar_len_q);
    drive_r(int'(ar_len_q) + 1);
    // All load responses and exactly one AW/W must appear; no extras.
    w = 0;
    @(posedge clk); #1;
    while (!(got_r1 && (dir || got_r2) && aw_cnt == 1 && w_cnt == 1) &&
           w < 800) begin
      @(posedge clk); #1;
      w = w + 1;
    end
    if (!(got_r1 && (dir || got_r2) && aw_cnt == 1 && w_cnt == 1))
      $fatal(1, "HPD_RTAB_DRAIN_TIMEOUT r1=%b r2=%b aw=%0d w=%0d ar=%0d rsp=%0d w=%0d",
             got_r1, got_r2, aw_cnt, w_cnt, ar_cnt, rsp_cnt, w);
    if (ar_cnt != 1 || rsp_cnt != (dir ? 1 : 2))
      $fatal(1, "HPD_RTAB_EXTRA_REQ ar=%0d rsp=%0d", ar_cnt, rsp_cnt);
    if (aw_addr_q != A)
      $fatal(1, "HPD_AW_ADDR got=%h want=%h", aw_addr_q, A);
    if (aw_cmd_q != hpdcache_pkg::HPDCACHE_MEM_WRITE)
      $fatal(1, "HPD_AW_CMD got=%0d", aw_cmd_q);
    if (w_data_q != DATA || w_be_q != '1 || !w_last_q)
      $fatal(1, "HPD_W_FIELDS data=%h be=%h last=%b", w_data_q, w_be_q, w_last_q);
    // Hold B five more cycles: the store sits in the WBUF, the fence must
    // stay held (wbuffer_empty_o still 0).
    repeat (5) tick();
    drive_b();
    finish_fence();
    if (dir)
      $display("PASS tb_g6lc_hpd_fence_hyp8 direct");
    else
      $display("PASS tb_g6lc_hpd_fence_hyp8 rtab");
  endtask

  // Uncached scenario: store to IO, B withheld, FENCE.I head.
  task automatic scenario_uc();
    int w = 0;
    issue_dreq(3, IO, 3, 1'b1);
    @(posedge clk); #1;
    while (!(aw_cnt == 1 && w_cnt == 1) && w < 4000) begin
      @(posedge clk); #1;
      w = w + 1;
    end
    if (!(aw_cnt == 1 && w_cnt == 1))
      $fatal(1, "HPD_UC_MEM_TIMEOUT aw=%0d w=%0d w=%0d", aw_cnt, w_cnt, w);
    repeat (3) tick();
    if (cache.i_hpdcache.uc_ready || !cache.wbuf_empty || cache.st_skid_q)
      $fatal(1, "HPD_UC_PRECOND uc_ready=%b wbuf_empty=%b skid=%b",
             cache.i_hpdcache.uc_ready, cache.wbuf_empty, cache.st_skid_q);
    if (ar_cnt != 0)
      $fatal(1, "HPD_UC_AR_COUNT ar=%0d (want 0)", ar_cnt);
    if (aw_addr_q != IO)
      $fatal(1, "HPD_UC_AW_ADDR got=%h want=%h", aw_addr_q, IO);
    if (w_data_q != DATA || w_be_q != '1 || !w_last_q)
      $fatal(1, "HPD_UC_W_FIELDS data=%h be=%h last=%b", w_data_q, w_be_q, w_last_q);
    present_fence();
    drive_b();
    finish_fence();
    $display("PASS tb_g6lc_hpd_fence_hyp8 uncached");
  endtask

  initial begin
    uncached   = $test$plusargs("uncached");
    direct     = $test$plusargs("direct");
    oracle_neg = $test$plusargs("oracle_negative");
    // MC8-only geometry guard (this bench hard-codes the mc8 shape).
    if (C.XLEN != 64 || C.PLEN != 56 || C.DCACHE_NUM_WORDS != 256 ||
        C.DCACHE_SET_ASSOC != 8 || C.DCACHE_LINE_WIDTH != 128 ||
        C.DcacheIdWidth != 5 || C.MEM_TID_WIDTH != 4 ||
        C.AxiAddrWidth != 64 || C.AxiDataWidth != 64 ||
        C.WtDcacheWbufDepth != 8 || C.DcacheMshrDepth != 8 ||
        C.DCacheType != config_pkg::HPDCACHE_WT || C.NrCommitPorts != 4)
      $fatal(1, "HPD_GEOMETRY mc8-only bench mismatch");
    rst_ni = 1'b0;
    repeat (3) tick();
    rst_ni = 1'b1;
    tick();
    if (uncached)     scenario_uc();
    else if (direct)  scenario_cached(1'b1);
    else              scenario_cached(1'b0);
    done = 1'b1;
    $finish;
  end

endmodule
