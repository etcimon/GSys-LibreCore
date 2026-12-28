// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Wave-engine test through g6lc_apu_shcore (§7a).  Two hard gates:
//
//   Gate 1 (bit-exact): every output word and the robustness count
//   must equal spirv_model.py — the reference interpreter for the
//   §7a 4a subset that replicates the RTL's own micro-sequences
//   (see "ShaderCore arithmetic definitions" in
//   g6lc_apu_vn_tables.md).  Applies to every committed case,
//   INCLUDING mutated modules (the .exp model section is the
//   mutant's own model run).
//
//   Gate 2 (oracle): RTL vs the lavapipe oracle words —
//   integer/bool-classed words bit-exact, float-classed words
//   within 2 ULP (sign-aware, ±0 equal, NaN==NaN).  Per-shader
//   max ULP and 1/2-ULP word counts are reported.  For mutated
//   modules Gate 2 is only the §7a "output differs" rule (the
//   oracle section carries the UNMUTATED oracle words).
//
// Commit-fault cases fault at commit; the Enable=0 fixture is
// monitored continuously for any output activity.  Cycles per
// dispatch are reported per case.
//
// .exp layout (shader_vectors.py v2):
//   [0] fault code  [1] fault opcode  [2] MODEL robust count
//   [3] expect_done [4] n_bindings
//   nb × {binding, size_bytes, mem_addr, is_out}
//   oracle section:  per is_out binding, size/4 lavapipe words
//   model section:   per is_out binding, size/4 spirv_model words
//   class section:   per is_out binding, size/4 class words
//                    (0 = int/bool bit-exact, 1 = float ≤2 ULP)
//
// §12.3 F5: the vector's {set,binding,size,addr} binding list is
// materialised as aperture-resident descriptor records (32 B each,
// {base,size,kind,flags} in the first two 64-bit beats) plus a
// desc sideband {set_base, boff rows, dyn_off} — matches
// g6lc_apu_shwave's LSU resolver.  Records park at RECBASE upward
// per set (512 B window each), above every buffer the vectors use.
localparam int unsigned RECBASE = 32'hF0000;   // 960 KiB, 2 KiB/set

module tb_g6lc_apu_shwave
  #(parameter int unsigned ShaderLanes = 8,
    parameter int unsigned MaxWaves = 32,
    parameter int unsigned RowCacheEntries = 1024,
    parameter bit          TexUnitEn      = 1'b0,
    parameter bit          WavePipeEn     = 1'b0,
    // Wave-28 seam check: 1 = route the wave engine's tu_* client bundle to
    // an external cluster-shared g6lc_apu_tex_shared (Clients=1) instead of
    // the shwave-local i_tex_unit.  0 = legacy local unit (default, so all
    // existing runs are unchanged).
    parameter bit          ExtTexUnit     = 1'b0);
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_sfu_pkg::*;

  localparam int unsigned MAXW = 262144;   // hex/exp word buffers
  localparam int unsigned MEMW = 131072;   // 64-bit mem words (1 MiB)
  string  shv;
  string  only;
  string  pdscnm;   // +pdscnm=name: arm the §23 push-descriptor probe
  // +only=a,b,c: run just the named cases (comma list; empty = all) —
  // a pair list reproduces order-dependent state between two cases
  function automatic bit only_skip(input string nm);
    int s;
    if (only == "") return 1'b0;
    s = 0;
    for (int i = 0; i <= only.len(); i++)
      if (i == only.len() || only[i] == ",") begin
        if (only.substr(s, i - 1) == nm) return 1'b0;
        s = i + 1;
      end
    return 1'b1;
  endfunction
  bit     dbg_sc, dbg_wd;
  int     checks, cases, fails;
  int     ulp1c, ulp2c, maxulp;            // Gate-2 ULP counters
  longint cyc, dcyc;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  always_ff @(posedge clk) cyc <= cyc + 1;
  // Wave-engine state histogram over the whole suite, printed as HIST
  // lines before PASS: where the cycles go, state by state (state codes
  // are positions in g6lc_apu_shwave's st_e).  Bench-only measurement.
  int unsigned st_hist [256];
  logic [7:0]  st_code;
  assign st_code = dut.gen_on.i_wave.gen_on.st_q;
  always @(posedge clk) st_hist[st_code] = st_hist[st_code] + 1;
  // scheduler-state watchdog, one line per 100k cycles (+dbg_wd)
  always_ff @(posedge clk)
    if (dbg_wd && cyc % 100000 == 99999)
      $display("DBG cyc=%0d st=%0d wv=%0d pc=%0d cfn=%0d act=%x fin=%x bar=%x nwg=%0d",
               cyc, dut.gen_on.i_wave.gen_on.st_q,
               dut.gen_on.i_wave.gen_on.wave_q,
               dut.gen_on.i_wave.gen_on.pc_q[
                 dut.gen_on.i_wave.gen_on.wave_q],
               dut.gen_on.i_wave.gen_on.cfn_q[
                 dut.gen_on.i_wave.gen_on.wave_q],
               dut.gen_on.i_wave.gen_on.cmask_q[
                 dut.gen_on.i_wave.gen_on.wave_q],
               dut.gen_on.i_wave.gen_on.wfin_q,
               dut.gen_on.i_wave.gen_on.wbar_q,
               dut.gen_on.i_wave.gen_on.nwaves_q);
  // +dbg_cf: per-cycle control-flow trace at W_CF0 (+ dbg of the pop)
  bit dbg_cf;
  initial dbg_cf = $test$plusargs("dbg_cf");
  always_ff @(posedge clk)
    if (dbg_cf && dut.gen_on.i_wave.gen_on.st_q == 8'd71) begin
      automatic int w = dut.gen_on.i_wave.gen_on.wave_q;
      $display("CF cyc=%0d opc=%0d wv=%0d act=%x dead=%x csp=%0d cfn=%0d ret=%0d fin=%0d jok=%0d jmp=%0d np0=%x nr0=%x np1=%x nr1=%x fl0=%x fl1=%x flr=%0d",
               cyc, dut.gen_on.i_wave.gen_on.opc_q, w,
               dut.gen_on.i_wave.gen_on.act_w,
               dut.gen_on.i_wave.gen_on.dead_q[w],
               dut.gen_on.i_wave.gen_on.csp_q[w],
               dut.gen_on.i_wave.gen_on.cfn_q[w],
               dut.gen_on.i_wave.gen_on.cf_ret,
               dut.gen_on.i_wave.gen_on.cf_fin,
               dut.gen_on.i_wave.gen_on.cf_jok,
               dut.gen_on.i_wave.gen_on.cf_jmp,
               dut.gen_on.i_wave.gen_on.cfp_q[w][0],
               dut.gen_on.i_wave.gen_on.cfr_q[w][0],
               dut.gen_on.i_wave.gen_on.cfp_q[w][1],
               dut.gen_on.i_wave.gen_on.cfr_q[w][1],
               dut.gen_on.i_wave.gen_on.cfln_q[w][0],
               dut.gen_on.i_wave.gen_on.cfln_q[w][1],
               dut.gen_on.i_wave.gen_on.cf_floor);
    end

  // ---- DUT ----------------------------------------------------------
  logic         wr_en;  logic [2:0]  wr_slot;  logic [15:0] wr_addr;
  logic [31:0]  wr_data;
  logic         commit; apu_sh_commit_t commit_pl;
  logic         c_busy; logic c_done; apu_sh_cpl_t c_done_pl;
  logic         retire; logic [2:0]  retire_slot;
  logic         work;   logic        work_ready;
  logic [31:0]  work_ctype;
  logic [8*32-1:0] work_imm;
  logic [2:0]   disp_slot;
  apu_sh_desc_t desc;
  logic [6:0]   push_n;
  logic [2047:0] push;
  // §23 D-PUSH consumer probe: a synthetic push beat driven on
  // pdsc_wr_i for the +pdscnm= vector, plus clr to drop the CB-local
  // store afterwards so later corpus cases stay clean.
  apu_sh_pdsc_wr_t pdsc_wr;
  logic            pdsc_clr = 1'b0;
  logic         busy, done; apu_sh_done_t done_pl;
  logic         mem_re, mem_we;
  logic [63:0]  mem_addr, mem_wdata;
  logic [7:0]   mem_wstrb;
  logic [63:0]  mem_rdata;

  // Wave-28 ExtTexUnit seam: the wave engine's tu_* client bundle.  The
  // *_o outputs feed the external shared unit (when ExtTexUnit=1) and the
  // *_i inputs come back from it; when ExtTexUnit=0 the *_i inputs are tied
  // to the same constants as before (the local i_tex_unit ignores them).
  logic            tu_o_inval, tu_o_rv, tu_o_isbc;
  logic [3:0]      tu_o_lm, tu_o_bcfmt;
  logic [4:0]      tu_o_aniso;
  logic [3:0][63:0] tu_o_blk;
  logic [3:0][1:0] tu_o_tx, tu_o_ty;
  logic            tu_o_frdy, tu_o_frspv;
  logic [127:0]    tu_o_frspd;
  logic            tu_i_rrdy, tu_i_rspv, tu_i_rspf16;
  logic [3:0][3:0][15:0] tu_i_rsprgba;
  logic            tu_i_freqv;
  logic [63:0]     tu_i_faddr;

  g6lc_apu_shcore #(.Enable(1), .PerfCountersEn(1), .OrderedQuadsEn(1),
                    .ShaderLanes(ShaderLanes), .MaxWaves(MaxWaves),
                    .TexUnitEn(TexUnitEn), .WavePipeEn(WavePipeEn),
                    .ExtTexUnit(ExtTexUnit),
                    .RowCacheEntries(RowCacheEntries)) dut (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .wr_en_i(wr_en), .wr_slot_i(wr_slot), .wr_addr_i(wr_addr),
    .wr_data_i(wr_data),
    .commit_i(commit), .commit_pl_i(commit_pl),
    .c_busy_o(c_busy), .c_done_o(c_done), .c_done_pl_o(c_done_pl),
    .retire_i(retire), .retire_slot_i(retire_slot),
    .sm_req_i(1'b0), .sm_req_pl_i('0), .sm_cpl_o(), .sm_cpl_pl_o(),
    .work_i(work), .work_ready_o(work_ready),
    .work_ctype_i(work_ctype), .work_imm_i(work_imm),
    .disp_slot_i(disp_slot), .desc_i(desc),
    .pdsc_wr_i(pdsc_wr), .pdsc_clr_i(pdsc_clr),
    .push_n_i(push_n), .push_i(push),
    .busy_o(busy), .mem_drain_o(), .done_o(done), .done_pl_o(done_pl),
    .mem_re_o(mem_re), .mem_we_o(mem_we), .mem_addr_o(mem_addr),
    .mem_wdata_o(mem_wdata), .mem_wstrb_o(mem_wstrb),
    .mem_ready_i(1'b1), .mem_rvalid_i(mem_rv),
    .mem_rdata_i(mem_rdata), .mem_err_i(1'b0),
    .ot_req_valid_o(otb_v), .ot_req_ready_i(1'b1),
    .ot_req_o(otb_req),
    .ot_cpl_valid_i(otb_cv), .ot_cpl_ready_o(), .ot_cpl_i(otb_cpl),
    .op_req_valid_o(), .op_req_ready_i(1'b0), .op_req_o(),
    .op_cpl_valid_i(1'b0), .op_cpl_i('0),
    .tu_inval_o(tu_o_inval), .tu_req_valid_o(tu_o_rv),
    .tu_lane_mask_o(tu_o_lm), .tu_is_bc_o(tu_o_isbc),
    .tu_bc_fmt_o(tu_o_bcfmt), .tu_aniso_taps_o(tu_o_aniso),
    .tu_blk_addr_o(tu_o_blk), .tu_tx_o(tu_o_tx), .tu_ty_o(tu_o_ty),
    .tu_fill_req_ready_o(tu_o_frdy), .tu_fill_rsp_valid_o(tu_o_frspv),
    .tu_fill_rsp_data_o(tu_o_frspd),
    .tu_req_ready_i(tu_i_rrdy), .tu_rsp_valid_i(tu_i_rspv),
    .tu_rsp_rgba_i(tu_i_rsprgba), .tu_rsp_is_fp16_i(tu_i_rspf16),
    .tu_fill_req_valid_i(tu_i_freqv), .tu_fill_addr_i(tu_i_faddr),
    .sm_busy_o());

  // External cluster-shared texture unit for the ExtTexUnit=1 arm.  A
  // Clients=1 g6lc_apu_tex_shared is exactly the module the cluster
  // instantiates per core-group; wiring it here exercises the real shared
  // request/fill/response path through the tu_* port bundle.  The fill side
  // is serviced by the wave engine's own W_TUF* 128-bit line fetch (the same
  // mem_rv/mem_rdata model), exactly as the local i_tex_unit's fill was.
  if (ExtTexUnit) begin : g_ext_tu
    g6lc_apu_tex_shared #(
      .Enable(1'b1), .CacheSets(32), .MaxAniso(16), .Clients(1)
    ) ext_tu (
      .clk_i(clk), .rst_ni(rst_n),
      .req_valid_i(tu_o_rv), .lane_mask_i(tu_o_lm), .is_bc_i(tu_o_isbc),
      .bc_fmt_i(tu_o_bcfmt), .aniso_taps_i(tu_o_aniso),
      .blk_addr_i(tu_o_blk), .tx_i(tu_o_tx), .ty_i(tu_o_ty),
      .inval_i(tu_o_inval),
      .fill_rdy_i(tu_o_frdy), .fill_rsp_valid_i(tu_o_frspv),
      .fill_rsp_data_i(tu_o_frspd),
      .req_ready_o(tu_i_rrdy), .rsp_valid_o(tu_i_rspv),
      .rsp_rgba_o(tu_i_rsprgba), .rsp_is_fp16_o(tu_i_rspf16),
      .fill_req_valid_o(tu_i_freqv), .fill_addr_o(tu_i_faddr),
      .perf_hits_o(), .perf_misses_o()
    );
  end else begin : g_no_ext_tu
    assign tu_i_rrdy    = 1'b0;
    assign tu_i_rspv    = 1'b0;
    assign tu_i_rsprgba = '0;
    assign tu_i_rspf16  = 1'b0;
    assign tu_i_freqv   = 1'b0;
    assign tu_i_faddr   = '0;
  end

  // §12.3 3d-d: ObjTab READSLOT stub for record memory-handle
  // resolve.  The record writer names handle {gen:1,slot:1} and puts
  // the binding's absolute base in record +28, so a resolved base is
  // the same address the old absolute-base record carried — the .hex
  // vector format is unchanged.  Knobs drive the negative arms:
  //   otb_dead=1  -> MISS (freed slot)
  //   otb_gen!=1  -> generation drift (slot recycled)
  //   otb_size    -> tiny extent (off+size > mem.size)
  logic            otb_v;
  apu_objtab_req_t otb_req;
  logic            otb_cv = 1'b0;
  apu_objtab_cpl_t otb_cpl;
  logic            otb_dead = 1'b0;
  logic [15:0]     otb_gen  = 16'd1;
  logic [63:0]     otb_size = '1;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      otb_cv <= 1'b0; otb_cpl <= '0;
    end else begin
      otb_cv <= 1'b0;
      if (otb_v) begin
        otb_cv  <= 1'b1;
        otb_cpl <= '{status: otb_dead ? APU_OBJTAB_MISS
                                     : APU_OBJTAB_OK,
                     entry: '{live: !otb_dead,
                              kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                              gen: otb_gen,
                              aux: {32'h0, 32'(APU_MEM_DEVBACKED)},
                              size: otb_size,
                              default: '0},
                     default: '0};
      end
    end
  end

  // §23 D-PUSH consumer probe.  Armed for the +pdscnm= vector: records
  // whether the CB-local push store matched a descriptor fetch
  // (pdsc_hit_w -> pdsc_rec_w pack) and whether the resolved operand
  // base landed on the pushed extent.  pdsc_arm brackets one dispatch.
  // pdsc_arm is task-driven (set/cleared around the armed dispatch);
  // the probe flops below only read it and self-clear on its rise.
  logic        pdsc_arm = 1'b0;
  logic        pdsc_arm_q = 1'b0;
  logic        pdsc_hit_seen = 1'b0;
  logic        pdsc_bind_ok = 1'b0;
  logic [255:0] pdsc_rec_seen = '0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pdsc_arm_q <= 1'b0; pdsc_hit_seen <= 1'b0;
      pdsc_bind_ok <= 1'b0; pdsc_rec_seen <= '0;
    end else begin
      pdsc_arm_q <= pdsc_arm;
      if (pdsc_arm && !pdsc_arm_q) begin
        pdsc_hit_seen <= 1'b0; pdsc_bind_ok <= 1'b0;
        pdsc_rec_seen <= '0;
      end else if (pdsc_arm) begin
        if (dut.gen_on.i_wave.gen_on.pdsc_hit_w) begin
          pdsc_hit_seen <= 1'b1;
          pdsc_rec_seen  <= dut.gen_on.i_wave.gen_on.pdsc_rec_w;
        end
        // ls_bind_q resolves a few cycles after the W_DS0 consult; the
        // pushed extent base is unique to this arm.  Two beats share the
        // {set,binding,el} key — last-match must resolve the LATER
        // append (0xB000, idx1), proving both store order and the
        // high->low winning scan.
        if (dut.gen_on.i_wave.gen_on.ls_bind_q == 64'h0000_B000)
          pdsc_bind_ok <= 1'b1;
      end
    end
  end

  // Enable=0 fixture — every externally visible output is wired and
  // monitored continuously below.
  logic        off_cbusy, off_cdone; apu_sh_cpl_t off_cpl;
  logic        off_ready, off_busy, off_done; apu_sh_done_t off_pl;
  logic        off_re, off_we;
  logic [63:0] off_addr, off_wdata;
  logic [7:0]  off_strb;
  g6lc_apu_shcore #(.Enable(0)) off (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .wr_en_i(wr_en), .wr_slot_i(wr_slot), .wr_addr_i(wr_addr),
    .wr_data_i(wr_data),
    .commit_i(commit), .commit_pl_i(commit_pl),
    .c_busy_o(off_cbusy), .c_done_o(off_cdone),
    .c_done_pl_o(off_cpl),
    .retire_i(retire), .retire_slot_i(retire_slot),
    .sm_req_i(1'b0), .sm_req_pl_i('0), .sm_cpl_o(), .sm_cpl_pl_o(),
    .work_i(work), .work_ready_o(off_ready),
    .work_ctype_i(work_ctype), .work_imm_i(work_imm),
    .disp_slot_i(disp_slot), .desc_i(desc),
    .pdsc_wr_i('{default:'0}), .pdsc_clr_i(1'b0),
    .push_n_i(push_n), .push_i(push),
    .busy_o(off_busy), .mem_drain_o(), .done_o(off_done), .done_pl_o(off_pl),
    .mem_re_o(off_re), .mem_we_o(off_we), .mem_addr_o(off_addr),
    .mem_wdata_o(off_wdata), .mem_wstrb_o(off_strb),
    .mem_ready_i(1'b1), .mem_rvalid_i(1'b0),
    .mem_rdata_i('0), .mem_err_i(1'b0),
    .ot_req_valid_o(), .ot_req_ready_i(1'b0),
    .ot_req_o(),
    .ot_cpl_valid_i(1'b0), .ot_cpl_ready_o(), .ot_cpl_i('0),
    .op_req_valid_o(), .op_req_ready_i(1'b0), .op_req_o(),
    .op_cpl_valid_i(1'b0), .op_cpl_i('0),
    .tu_inval_o(), .tu_req_valid_o(), .tu_lane_mask_o(), .tu_is_bc_o(),
    .tu_bc_fmt_o(), .tu_aniso_taps_o(), .tu_blk_addr_o(), .tu_tx_o(),
    .tu_ty_o(), .tu_fill_req_ready_o(), .tu_fill_rsp_valid_o(),
    .tu_fill_rsp_data_o(),
    .tu_req_ready_i(1'b0), .tu_rsp_valid_i(1'b0), .tu_rsp_rgba_i('0),
    .tu_rsp_is_fp16_i(1'b0), .tu_fill_req_valid_i(1'b0),
    .tu_fill_addr_i('0),
    .sm_busy_o());

  // continuous Enable=0 quiet monitor — sticky flag; the failure is
  // counted once at the end (fails is written from the initial
  // process, so the monitor only sets the flag).
  logic off_bad;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) off_bad <= 1'b0;
    else if (!off_bad &&
             (off_cbusy | off_cdone | (|off_cpl) |
              off_ready | off_busy | off_done | (|off_pl) |
              off_re | off_we | (|off_addr) | (|off_wdata) |
              (|off_strb))) begin
      off_bad <= 1'b1;
      $display("FAIL Enable=0 activity at cycle %0d", cyc);
    end
  end

  // ---- memory model: handshake port (normally rvalid next cycle) ---
  logic         mem_rv = 0;
  bit delay_read, delay_write, release_rsp, delayed;
  logic [63:0] delay_addr;
  bit delay_tail;
  logic [63:0] tail_addr;
  logic [4:0] tail_wait;
  bit tail_seen;
  logic [63:0] mem [0:MEMW-1];
  logic         dbg_dsc;  int dbg_dsc_n = 0;
  initial dbg_dsc = $test$plusargs("dbg_dsc");
  // +dbg_flt: report the state that raised a dispatch fault
  logic dbg_flt;
  logic [7:0] flt_prev;
  initial begin dbg_flt = $test$plusargs("dbg_flt"); flt_prev = '0; end
  always_ff @(posedge clk) begin
    if (dbg_flt && flt_prev != 8'hFF &&
        dut.gen_on.i_wave.gen_on.done_code_q ==
          APU_SH_DONE_FAULT) begin
      $display("FLT cyc=%0d prev_st=%0d pc=%0d opc=%0d wc=%0d lane=%0d csp=%0d frow=%08x",
               cyc, flt_prev,
               dut.gen_on.i_wave.gen_on.pc_q[
                 dut.gen_on.i_wave.gen_on.wave_q],
               dut.gen_on.i_wave.gen_on.opc_q,
               dut.gen_on.i_wave.gen_on.wc_q,
               dut.gen_on.i_wave.gen_on.ls_lane_q,
               dut.gen_on.i_wave.gen_on.csp_q[
                 dut.gen_on.i_wave.gen_on.wave_q],
               dut.gen_on.i_wave.gen_on.frow_q);
      flt_prev <= 8'hFF;
    end else if (dut.gen_on.i_wave.gen_on.done_code_q !=
                 APU_SH_DONE_FAULT)
      flt_prev <= 8'(dut.gen_on.i_wave.gen_on.st_q);
  end

  // +dbg_tx: dump the texture-path datapath for one op
  logic dbg_tx;
  initial dbg_tx = $test$plusargs("dbg_tx");
  always_ff @(posedge clk)
    if (dbg_tx) begin
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd110)    // W_TX2
        $display("TX1 cyc=%0d pc=%0d wv=%0d act=%x lane=%0d v1=%08x %08x %08x %08x iu=%0d iv=%0d",
                 cyc,
                 dut.gen_on.i_wave.gen_on.pc_q[
                   dut.gen_on.i_wave.gen_on.wave_q],
                 dut.gen_on.i_wave.gen_on.wave_q,
                 dut.gen_on.i_wave.gen_on.cmask_q[
                   dut.gen_on.i_wave.gen_on.wave_q],
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.va_q[1][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.va_q[1][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][1],
                 dut.gen_on.i_wave.gen_on.va_q[1][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][2],
                 dut.gen_on.i_wave.gen_on.va_q[1][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][3],
                 dut.gen_on.i_wave.gen_on.tx_iu_q,
                 dut.gen_on.i_wave.gen_on.tx_iv_q);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd24)     // W_FU0
        $display("FU0 cyc=%0d lane=%0d xop=%0d ja=%02x jb=%02x jca=%0d jcb=%0d opa=%08x opb=%08x opc=%08x txfa=%08x %08x",
                 cyc,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.xop_q,
                 dut.gen_on.i_wave.gen_on.ja_q,
                 dut.gen_on.i_wave.gen_on.jb_q,
                 dut.gen_on.i_wave.gen_on.jca_q,
                 dut.gen_on.i_wave.gen_on.jcb_q,
                 dut.gen_on.i_wave.gen_on.fma_ops[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0][0],
                 dut.gen_on.i_wave.gen_on.fma_ops[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0][1],
                 dut.gen_on.i_wave.gen_on.fma_ops[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0][2],
                 dut.gen_on.i_wave.gen_on.txfa_q[0],
                 dut.gen_on.i_wave.gen_on.txfa_q[1]);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd25)     // W_FU1
        $display("FU1 cyc=%0d lane=%0d act=%x ov=%x res=%08x rc=%08x dn=%x ret=%0d",
                 cyc,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.fuact_q,
                 dut.gen_on.i_wave.gen_on.fma_ov[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]],
                 dut.gen_on.i_wave.gen_on.fma_res[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.fu_rc_q[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.fu_dn_q[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]],
                 dut.gen_on.i_wave.gen_on.ret_q);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd130 ||  // W_TXC0A
          dut.gen_on.i_wave.gen_on.st_q == 8'd129 ||  // W_TXC0
          dut.gen_on.i_wave.gen_on.st_q == 8'd133)    // W_TXC2
        $display("TXB cyc=%0d st=%0d lane=%0d bsl=%0d msk=%02x lam=%08x va2=%08x txfa=%08x %08x t2=%08x",
                 cyc, dut.gen_on.i_wave.gen_on.st_q,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.tx_bsl_q,
                 dut.gen_on.i_wave.gen_on.tx_msk_q,
                 dut.gen_on.i_wave.gen_on.t0_q[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.va_q[2][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.txfa_q[0],
                 dut.gen_on.i_wave.gen_on.txfa_q[1],
                 dut.gen_on.i_wave.gen_on.t2_q[
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0]);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        (dut.gen_on.i_wave.gen_on.st_q == 8'd65 ||   // W_EOW
         dut.gen_on.i_wave.gen_on.st_q == 8'd68 ||   // W_WG0
         dut.gen_on.i_wave.gen_on.st_q == 8'd66 ||   // W_DONE
         dut.gen_on.i_wave.gen_on.st_q == 8'd2))     // W_ENT1
      $display("TE  cyc=%0d st=%0d gx=%0d gy=%0d gz=%0d wgx=%0d wgy=%0d wgz=%0d wfin=%x",
               cyc, dut.gen_on.i_wave.gen_on.st_q,
               dut.gen_on.i_wave.gen_on.gx_q,
               dut.gen_on.i_wave.gen_on.gy_q,
               dut.gen_on.i_wave.gen_on.gz_q,
               dut.gen_on.i_wave.gen_on.wgx_q,
               dut.gen_on.i_wave.gen_on.wgy_q,
               dut.gen_on.i_wave.gen_on.wgz_q,
               dut.gen_on.i_wave.gen_on.wfin_q);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd6) begin  // W_F1
      $display("TF  cyc=%0d pc=%04x opc=%0d wc=%0d wv=%0d", cyc,
               dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.prog_data_i[15:0],
               dut.gen_on.i_wave.gen_on.prog_data_i[31:16],
               dut.gen_on.i_wave.gen_on.wave_q);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd18) begin // W_RV1
      $display("TRV cyc=%0d pc=%04x vk=%0d slot=%0d ridx=%0d rd0=%08x rd1=%08x",
               cyc, dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.vk_q,
               dut.gen_on.i_wave.gen_on.res_slot_q,
               dut.gen_on.i_wave.gen_on.ridx_q,
               dut.gen_on.i_wave.gen_on.rf_rdata[31:0],
               dut.gen_on.i_wave.gen_on.rf_rdata[159:128]);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd14) begin // W_RMC
      $display("TRM cyc=%0d pc=%04x opc=%0d vk=%0d rid=%04x idx=%0d tag=%0d tid=%04x",
               cyc, dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.opc_q,
               dut.gen_on.i_wave.gen_on.vk_q,
               dut.gen_on.i_wave.gen_on.res_id_q,
               dut.gen_on.i_wave.gen_on.rm_idx,
               dut.gen_on.i_wave.gen_on.rm_tag,
               dut.gen_on.i_wave.gen_on.rm_tid);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd20) begin // W_CC1
      $display("TCC cyc=%0d vk=%0d ccp=%0d nva=%0d tyc=%0d va3l0=%08x",
               cyc, dut.gen_on.i_wave.gen_on.vk_q,
               dut.gen_on.i_wave.gen_on.ccp_q,
               dut.gen_on.i_wave.gen_on.nva_q,
               dut.gen_on.i_wave.gen_on.ty_comps,
               dut.gen_on.i_wave.gen_on.va_q[3][0][0]);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd23 &&
        dut.gen_on.i_wave.gen_on.opc_q == 16'd12)
      $display("TXT cyc=%0d pc=%04x xnum=%0d xq=%0d nva=%0d va00=%08x",
               cyc, dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.xnum_q,
               dut.gen_on.i_wave.gen_on.xq_q,
               dut.gen_on.i_wave.gen_on.nva_q,
               dut.gen_on.i_wave.gen_on.va_q[0][0][0]);
  always_ff @(posedge clk)
    if (dbg_tx && cyc >= 14345 && cyc <= 14375)
      $display("TQ2 cyc=%0d st=%0d pc=%04x wb0=%08x wb1=%08x v00=%08x v10=%08x v01=%08x v11=%08x",
               cyc, dut.gen_on.i_wave.gen_on.st_q,
               dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.wb_q[0][0],
               dut.gen_on.i_wave.gen_on.wb_q[1][0],
               dut.gen_on.i_wave.gen_on.va_q[0][0][0],
               dut.gen_on.i_wave.gen_on.va_q[0][1][0],
               dut.gen_on.i_wave.gen_on.va_q[0][0][1],
               dut.gen_on.i_wave.gen_on.va_q[0][1][1]);
  always_ff @(posedge clk)
    if (dbg_tx && dut.gen_on.i_wave.gen_on.pc_q[0] == 32'h334 &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd63)
      for (int l = 0; l < 8; l++)
        $display("TWQ cyc=%0d l%0d %08x %08x", cyc, l,
                 dut.gen_on.i_wave.gen_on.wb_q[l][0],
                 dut.gen_on.i_wave.gen_on.wb_q[l][1]);
  always_ff @(posedge clk)
    if (dbg_tx && dut.gen_on.i_wave.gen_on.pc_q[0] == 32'h334 &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd23)
      $display("TXP cyc=%0d pk0=%08x pk1=%08x",
               cyc,
               {16'(dut.gen_on.i_wave.gen_on.f_f32_f16(
                    dut.gen_on.i_wave.gen_on.va_q[0][0][1])),
                dut.gen_on.i_wave.gen_on.f_f32_f16(
                    dut.gen_on.i_wave.gen_on.va_q[0][0][0])},
               {16'(dut.gen_on.i_wave.gen_on.f_f32_f16(
                    dut.gen_on.i_wave.gen_on.va_q[0][1][1])),
                dut.gen_on.i_wave.gen_on.f_f32_f16(
                    dut.gen_on.i_wave.gen_on.va_q[0][1][0])});
  always_ff @(posedge clk)
    if (dbg_tx && dut.gen_on.i_wave.gen_on.pc_q[0] == 32'h334 &&
        dut.gen_on.i_wave.gen_on.st_q inside {8'd13, 8'd14, 8'd17,
                                             8'd18, 8'd21, 8'd22,
                                             8'd37, 8'd38, 8'd23,
                                             8'd63})
      $display("TQ cyc=%0d st=%0d wb0=%08x wb1=%08x va00=%08x va10=%08x",
               cyc, dut.gen_on.i_wave.gen_on.st_q,
               dut.gen_on.i_wave.gen_on.wb_q[0][0],
               dut.gen_on.i_wave.gen_on.wb_q[1][0],
               dut.gen_on.i_wave.gen_on.va_q[0][0][0],
               dut.gen_on.i_wave.gen_on.va_q[0][1][0]);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.rf_we &&
        dut.gen_on.i_wave.gen_on.rf_addr[7:0] == 8'd87)
      $display("TRF cyc=%0d pc=%04x st=%0d be=%016x wd0=%08x wd1=%08x",
               cyc, dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.st_q,
               dut.gen_on.i_wave.gen_on.rf_be[31:0],
               dut.gen_on.i_wave.gen_on.rf_wdata[31:0],
               dut.gen_on.i_wave.gen_on.rf_wdata[159:128]);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd23 &&
        dut.gen_on.i_wave.gen_on.pc_q[0] == 32'h334)
      for (int l = 0; l < 8; l++)
        $display("TVA cyc=%0d l%0d %08x %08x %08x %08x", cyc, l,
                 dut.gen_on.i_wave.gen_on.va_q[0][l][0],
                 dut.gen_on.i_wave.gen_on.va_q[0][l][1],
                 dut.gen_on.i_wave.gen_on.va_q[0][l][2],
                 dut.gen_on.i_wave.gen_on.va_q[0][l][3]);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.pc_q[0] == 32'he8 &&
        dut.gen_on.i_wave.gen_on.st_q != 8'd23)
      $display("TST cyc=%0d st=%0d", cyc,
               dut.gen_on.i_wave.gen_on.st_q);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd37) // W_RW0
      $display("TRW cyc=%0d pc=%04x opc=%0d rmw=%04x rmidx=%0d", cyc,
               dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.opc_q,
               dut.gen_on.i_wave.gen_on.ops_q[1][9:0],
               dut.gen_on.i_wave.gen_on.rm_idx);
  always_ff @(posedge clk)
    if (dbg_tx && dut.gen_on.i_wave.gen_on.sc_req) begin
      if (dut.gen_on.i_wave.gen_on.sc_we)
        $display("SCRW cyc=%0d a=%05x d=%08x", cyc,
                 dut.gen_on.i_wave.gen_on.sc_addr,
                 dut.gen_on.i_wave.gen_on.sc_wdata);
      else
        $display("SCRR cyc=%0d a=%05x", cyc,
                 dut.gen_on.i_wave.gen_on.sc_addr);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd178 &&
        dut.gen_on.i_wave.gen_on.dmcol_q == 3'd3) begin // W_DM1 last col
      for (int k = 0; k < 4; k++)
        $display("TDM cyc=%0d dtm[%0d] l0 %08x %08x %08x %08x", cyc, k,
                 dut.gen_on.i_wave.gen_on.dtm_q[k][0][0],
                 dut.gen_on.i_wave.gen_on.dtm_q[k][0][1],
                 dut.gen_on.i_wave.gen_on.dtm_q[k][0][2],
                 dut.gen_on.i_wave.gen_on.dtm_q[k][0][3]);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd180) // W_DMN
      $display("DMS cyc=%0d dmp=%0d l0 t0=%08x %08x %08x %08x t1=%08x %08x %08x %08x t2=%08x %08x %08x %08x dres=%08x %08x %08x %08x | %08x %08x %08x %08x | %08x %08x %08x %08x | %08x %08x %08x %08x",
               cyc, dut.gen_on.i_wave.gen_on.dmp_q,
               dut.gen_on.i_wave.gen_on.t0_q[0][0],
               dut.gen_on.i_wave.gen_on.t0_q[0][1],
               dut.gen_on.i_wave.gen_on.t0_q[0][2],
               dut.gen_on.i_wave.gen_on.t0_q[0][3],
               dut.gen_on.i_wave.gen_on.t1_q[0][0],
               dut.gen_on.i_wave.gen_on.t1_q[0][1],
               dut.gen_on.i_wave.gen_on.t1_q[0][2],
               dut.gen_on.i_wave.gen_on.t1_q[0][3],
               dut.gen_on.i_wave.gen_on.t2_q[0][0],
               dut.gen_on.i_wave.gen_on.t2_q[0][1],
               dut.gen_on.i_wave.gen_on.t2_q[0][2],
               dut.gen_on.i_wave.gen_on.t2_q[0][3],
               dut.gen_on.i_wave.gen_on.dres_q[0][0][0],
               dut.gen_on.i_wave.gen_on.dres_q[0][0][1],
               dut.gen_on.i_wave.gen_on.dres_q[0][0][2],
               dut.gen_on.i_wave.gen_on.dres_q[0][0][3],
               dut.gen_on.i_wave.gen_on.dres_q[1][0][0],
               dut.gen_on.i_wave.gen_on.dres_q[1][0][1],
               dut.gen_on.i_wave.gen_on.dres_q[1][0][2],
               dut.gen_on.i_wave.gen_on.dres_q[1][0][3],
               dut.gen_on.i_wave.gen_on.dres_q[2][0][0],
               dut.gen_on.i_wave.gen_on.dres_q[2][0][1],
               dut.gen_on.i_wave.gen_on.dres_q[2][0][2],
               dut.gen_on.i_wave.gen_on.dres_q[2][0][3],
               dut.gen_on.i_wave.gen_on.dres_q[3][0][0],
               dut.gen_on.i_wave.gen_on.dres_q[3][0][1],
               dut.gen_on.i_wave.gen_on.dres_q[3][0][2],
               dut.gen_on.i_wave.gen_on.dres_q[3][0][3]);
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd181) begin // W_DMF
      $display("TDMF cyc=%0d col=%0d l0 wb=%08x %08x %08x %08x", cyc,
               dut.gen_on.i_wave.gen_on.dmcol_q,
               dut.gen_on.i_wave.gen_on.wb_q[0][0],
               dut.gen_on.i_wave.gen_on.wb_q[0][1],
               dut.gen_on.i_wave.gen_on.wb_q[0][2],
               dut.gen_on.i_wave.gen_on.wb_q[0][3]);
    end
  always_ff @(posedge clk)
    if (dbg_tx &&
        dut.gen_on.i_wave.gen_on.st_q == 8'd63) begin // W_WB
      $display("TWB cyc=%0d pc=%04x opc=%0d wreg=%0d", cyc,
               dut.gen_on.i_wave.gen_on.pc_q[0],
               dut.gen_on.i_wave.gen_on.opc_q,
               dut.gen_on.i_wave.gen_on.wreg_q);
      for (int l = 0; l < 8; l++)
        $display("TWB cyc=%0d l%0d %08x %08x %08x %08x", cyc, l,
                 dut.gen_on.i_wave.gen_on.wb_q[l][0],
                 dut.gen_on.i_wave.gen_on.wb_q[l][1],
                 dut.gen_on.i_wave.gen_on.wb_q[l][2],
                 dut.gen_on.i_wave.gen_on.wb_q[l][3]);
    end
  always_ff @(posedge clk)
    if (dbg_tx) begin
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd112)   // W_TX2
        $display("TX2 cyc=%0d opc=%0d lane=%0d set=%0d bd=%0d idx=%0d rec=%08x tg=%08x",
                 cyc,
                 dut.gen_on.i_wave.gen_on.opc_q,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.dsc_set_q,
                 dut.gen_on.i_wave.gen_on.dsc_bd_q,
                 dut.gen_on.i_wave.gen_on.dsc_idx_q,
                 dut.gen_on.i_wave.gen_on.tx_rec_q[31:0],
                 dut.gen_on.i_wave.gen_on.va_q[0][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][1]);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd143)   // W_TXD
        $display("TXD cyc=%0d pc=%0d wv=%0d act=%x lane=%0d gi=%0d gn=%0d td0=%x td1=%x brd=%0d ta=%x",
                 cyc,
                 dut.gen_on.i_wave.gen_on.pc_q[
                   dut.gen_on.i_wave.gen_on.wave_q],
                 dut.gen_on.i_wave.gen_on.wave_q,
                 dut.gen_on.i_wave.gen_on.cmask_q[
                   dut.gen_on.i_wave.gen_on.wave_q],
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.tx_gi_q,
                 dut.gen_on.i_wave.gen_on.tx_gn_q,
                 dut.gen_on.i_wave.gen_on.tx_td_q[0],
                 dut.gen_on.i_wave.gen_on.tx_td_q[1],
                 dut.gen_on.i_wave.gen_on.tx_brd_q,
                 dut.gen_on.i_wave.gen_on.tx_ta_q);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd137)   // W_TXT0
        $display("TXG cyc=%0d lane=%0d smp=%016x lin=%0d gn=%0d g0=%0d,%0d,b%0d,w%0d g1=%0d,%0d,b%0d,w%0d g2=%0d,%0d,b%0d,w%0d g3=%0d,%0d,b%0d,w%0d g4=%0d,%0d,b%0d,w%0d g5=%0d,%0d,b%0d,w%0d g6=%0d,%0d,b%0d,w%0d g7=%0d,%0d,b%0d,w%0d",
                 cyc,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.tx_smp_q,
                 dut.gen_on.i_wave.gen_on.tx_lin_q,
                 dut.gen_on.i_wave.gen_on.tx_gn_q,
                 dut.gen_on.i_wave.gen_on.tx_gu_q[0],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[0],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[0],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[0],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[1],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[1],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[1],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[1],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[2],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[2],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[2],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[2],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[3],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[3],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[3],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[3],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[4],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[4],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[4],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[4],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[5],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[5],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[5],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[5],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[6],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[6],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[6],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[6],
                 dut.gen_on.i_wave.gen_on.tx_gu_q[7],
                 dut.gen_on.i_wave.gen_on.tx_gv_q[7],
                 dut.gen_on.i_wave.gen_on.tx_gb_q[7],
                 dut.gen_on.i_wave.gen_on.tx_gw_q[7]);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd148)   // W_TXR0
        $display("TXR cyc=%0d pc=%0d lane=%0d acc=%x %x %x %x bad=%0d int=%0d flt=%0d",
                 cyc,
                 dut.gen_on.i_wave.gen_on.pc_q[
                   dut.gen_on.i_wave.gen_on.wave_q],
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.tx_acc_q[0],
                 dut.gen_on.i_wave.gen_on.tx_acc_q[1],
                 dut.gen_on.i_wave.gen_on.tx_acc_q[2],
                 dut.gen_on.i_wave.gen_on.tx_acc_q[3],
                 dut.gen_on.i_wave.gen_on.tx_bad_q,
                 dut.gen_on.i_wave.gen_on.tx_isint_q,
                 dut.gen_on.i_wave.gen_on.tx_isflt_q);
      if (dut.gen_on.i_wave.gen_on.st_q == 8'd54)    // W_LS0
        $display("LS0 cyc=%0d pc=%04x opc=%0d lane=%0d comp=%0d ptr=%08x tg=%08x v1=%08x",
                 cyc,
                 dut.gen_on.i_wave.gen_on.pc_q[0],
                 dut.gen_on.i_wave.gen_on.opc_q,
                 dut.gen_on.i_wave.gen_on.ls_lane_q,
                 dut.gen_on.i_wave.gen_on.ls_comp_q,
                 dut.gen_on.i_wave.gen_on.va_q[0][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][0],
                 dut.gen_on.i_wave.gen_on.va_q[0][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][1],
                 dut.gen_on.i_wave.gen_on.va_q[1][
                   dut.gen_on.i_wave.gen_on.ls_lane_q[2:0]][
                   dut.gen_on.i_wave.gen_on.ls_comp_q[1:0]]);
      if (dut.gen_on.i_wave.gen_on.sc_req)
        $display("SC  cyc=%0d we=%0d addr=%x wd=%x",
                 cyc,
                 dut.gen_on.i_wave.gen_on.sc_we,
                 dut.gen_on.i_wave.gen_on.sc_addr,
                 dut.gen_on.i_wave.gen_on.sc_wdata);
    end
  always_ff @(posedge clk or negedge rst_n) begin
    logic [63:0] wm;
    if (!rst_n) begin
      mem_rv <= 1'b0; mem_rdata <= '0; delayed <= 1'b0;
      tail_wait <= '0; tail_seen <= 0;
    end else begin
      mem_rv <= 1'b0;
      if (!delay_tail) tail_seen <= 0;
      if (tail_wait != 0) begin
        if (mem_re || mem_we || done || work_ready)
          $fatal(1, "work overtook final discard acknowledgement");
        tail_wait <= tail_wait - 1;
        mem_rv <= tail_wait == 1;
      end
      if (delayed) begin
        if (mem_we || mem_re) $fatal(1, "request overtook delayed response");
        if (release_rsp) begin
          mem_rv <= 1'b1;
          delayed <= 1'b0;
        end
      end
      if (mem_we || mem_re) begin
        if (mem_addr >= 64'(MEMW) * 8)
          $fatal(1, "mem access out of bounds: %x", mem_addr);
      end
      if (mem_we) begin
        wm = mem[mem_addr[19:3]];
        for (int b = 0; b < 8; b++)
          if (mem_wstrb[b]) wm[8*b +: 8] = mem_wdata[8*b +: 8];
        if (dbg_tx)
          $display("MEMW cyc=%0d addr=%x wd=%x strb=%x", cyc, mem_addr,
                   mem_wdata, mem_wstrb);
        mem[mem_addr[19:3]] <= wm;
        mem_rv <= 1'b1;
      end
      if (mem_re) begin
        mem_rdata <= mem[mem_addr[19:3]];
        mem_rv <= 1'b1;
        if (dbg_dsc && dbg_dsc_n < 40) begin
          dbg_dsc_n <= dbg_dsc_n + 1;
          $display("DSCRD cyc=%0d addr=%x -> %x", cyc, mem_addr,
                   mem[mem_addr[19:3]]);
        end
      end
      if (delay_tail && mem_we && mem_addr == tail_addr && mem_wstrb == 8'hf0) begin
        tail_seen <= 1;
        tail_wait <= 16;
        mem_rv <= 1'b0;
      end
      if (((mem_re && delay_read) || (mem_we && delay_write)) &&
          mem_addr == delay_addr) begin
        if (!dut.gen_on.i_wave.gen_on.interlock_held_q)
          $fatal(1, "expected memory access inside ordered region");
        mem_rv <= 1'b0;
        delayed <= 1'b1;
      end
      if (dbg_dsc && mem_we && mem_addr >= 64'hF0000)
        $display("DSCWR cyc=%0d addr=%x data=%x", cyc, mem_addr,
                 mem_wdata);
    end
  end

  logic [31:0] wbuf [MAXW];
  logic [31:0] ebuf [MAXW];

  task automatic cmp(input string nm, input logic [31:0] got,
                     input logic [31:0] exp);
    checks++;
    if (got !== exp) begin
      fails++;
      if (fails < 3000)
        $display("FAIL %s got=%08x exp=%08x", nm, got, exp);
    end
  endtask

  // Gate-2 float compare: returns the sign-aware ULP distance
  // (0 = equal incl. ±0 and NaN==NaN), capped at 32'h7FFF_FFFF.
  function automatic int unsigned ulpd(input logic [31:0] a,
                                       input logic [31:0] b);
    logic [31:0] d;
    begin
      if (a === b) return 0;
      if ((a & 32'h7FFF_FFFF) == 0 && (b & 32'h7FFF_FFFF) == 0)
        return 0;
      if (a[30:23] == 8'hFF && a[22:0] != 0 &&
          b[30:23] == 8'hFF && b[22:0] != 0)
        return 0;                          // any NaN equals any NaN
      if (a[31] != b[31]) return 32'h7FFF_FFFF;
      d = (a > b) ? a - b : b - a;
      return int'(d);
    end
  endfunction

  // fp32 bits -> real (Gate-2 'u' class; Verilator-safe manual unpack)
  function automatic real f32r(input logic [31:0] b);
    int e;
    real m;
    e = b[30:23];
    if (e == 0)
      m = b[22:0] * (2.0 ** (-149));
    else if (e == 255)
      m = 0.0;                        // inf/NaN never in unorm data
    else
      m = (1.0 + b[22:0] * (2.0 ** (-23))) * (2.0 ** (e - 127));
    return b[31] ? -m : m;
  endfunction

  task automatic wr_words(input int base, input int n, input int slot);
    for (int i = 0; i < n; i++) begin
      @(negedge clk);
      wr_en = 1; wr_slot = slot[2:0]; wr_addr = i[15:0];
      wr_data = wbuf[base + i];
    end
    @(negedge clk); wr_en = 0;
  endtask

  task automatic do_commit(input int nwords, input int slot,
                           output apu_sh_cpl_t pl);
    @(negedge clk);
    commit = 1;
    commit_pl = '{slot: slot[2:0], nwords: nwords[15:0]};
    @(negedge clk); commit = 0;
    for (int g = 0; g < 2000000; g++) begin
      @(negedge clk);
      if (c_done) break;
    end
    if (!c_done) begin
      fails++; $display("FAIL commit timeout slot=%0d", slot);
    end
    pl = c_done_pl;
  endtask

  task automatic do_dispatch(input int gx, input int gy, input int gz,
                             input int slot, output apu_sh_done_t pl,
                             input int bx = 0, input int by = 0,
                             input int bz = 0);
    longint t0;
    // valid/ready: assert only after the engine is observed idle —
    // holding work high across the ready-wait lets a second accept
    // slip through on the posedge between the first observed ready
    // and deassertion (the whole dispatch ran twice).
    // G3b-iii: a nonzero {bx,by,bz} issues DISPATCH_BASE — shcore
    // decodes {gx,gy,gz} from imm[5:7] halves and the base group
    // from imm[0:2].
    work_ctype = (bx | by | bz) != 0
               ? 32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT)
               : 32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT);
    work_imm = '0;
    if ((bx | by | bz) != 0) begin
      work_imm[15:0]    = bx[15:0];
      work_imm[47:32]   = by[15:0];
      work_imm[79:64]   = bz[15:0];
      work_imm[111:96]  = gx[15:0];
      work_imm[143:128] = gy[15:0];
      work_imm[175:160] = gz[15:0];
    end else begin
      work_imm[15:0]  = gx[15:0];
      work_imm[47:32] = gy[15:0];
      work_imm[79:64] = gz[15:0];
    end
    disp_slot = slot[2:0];
    t0 = cyc;
    do @(negedge clk); while (!work_ready);
    work = 1;
    @(negedge clk); work = 0;
    for (int g = 0; g < 20000000; g++) begin
      @(negedge clk);
      if (done) break;
    end
    if (!done) begin
      fails++; $display("FAIL dispatch timeout");
    end
    pl = done_pl;
    dcyc = cyc - t0;
  endtask

  // G1a graphics wave work: WORK_VS/FS pseudo-ctype, imm = {count,
  // in_base, out_base, vbase, inst}; the done record's work_id is the
  // ctype (distinguishes it from a compute dispatch).
  task automatic do_gfx(input int ctype, input int cnt,
                        input int inb, input int outb, input int vb,
                        input int inst, input int slot,
                        input longint help = 0,
                        input bit ordered = 0,
                        output apu_sh_done_t pl);
    longint t0;
    work_ctype = 32'(ctype);
    work_imm = '0;
    work_imm[31:0]    = cnt[31:0];
    work_imm[63:32]   = inb[31:0];
    work_imm[95:64]   = outb[31:0];
    work_imm[127:96]  = vb[31:0];
    work_imm[159:128] = inst[31:0];
    work_imm[191:160] = help[31:0];    // G3a-i: FS helper-lane mask
    work_imm[223:192] = help[63:32];   // shwave reads imm[223:160]
    work_imm[APU_SH_FS_ORDERED_BIT] = ordered;
    disp_slot = slot[2:0];
    t0 = cyc;
    for (int g = 0; g < 20000000; g++) begin
      @(negedge clk);
      if (work_ready) break;
    end
    if (!work_ready) $fatal(1, "graphics work port did not recover");
    work = 1;
    @(negedge clk); work = 0;
    for (int g = 0; g < 20000000; g++) begin
      @(negedge clk);
      if (done) break;
    end
    if (!done) begin
      fails++; $display("FAIL gfx dispatch timeout");
    end
    pl = done_pl;
    dcyc = cyc - t0;
    cmp("gfx.work_id", pl.work_id, 32'(ctype));
  endtask

  task automatic retire_do(input int slot);
    @(negedge clk); retire = 1; retire_slot = slot[2:0];
    @(negedge clk); retire = 0;
  endtask

  // run one vector: commit, load buffers, dispatch, compare
  // 4b-opt: saved unopt output words for the unopt==opt bit-exact
  // check — uout[name idx][seed][word pos over out bindings].
  // First dim must cover names[] (indices are position-based):
  // overflow drops the stash silently and opt reads zeros.
  localparam int UoNames = 168;
  logic [31:0] uout [UoNames][4][2048];
  int          cur_nidx, cur_seed, ou_mism, ou_mism_t, ou_words;
  bit          is_opt;

  localparam int Capacity = ShaderLanes * MaxWaves;
  bit check_residency, forbid_requests;
  logic [255:0] stored;
  int dst_addr;
  // Check accepted writes independently of the final memory image.
  always @(posedge clk) begin
    if (forbid_requests && (mem_we || mem_re || otb_v))
      $fatal(1, "work rejected after an external request");
    if (check_residency && mem_we) begin
      if (|mem_addr[63:20]) $fatal(1,"residency store outside fixture");
      for (int h = 0; h < 2; h++) begin
        if (|mem_wstrb[4*h +: 4]) begin
          automatic int i = int'(mem_addr[19:3])*2 + h - (dst_addr >> 2);
          if (i < 0 || i >= 256 || mem_wstrb[4*h +: 4] != 4'hf || stored[i])
            $fatal(1, "unexpected or duplicate store index=%0d", i);
          stored[i] = 1;
        end
      end
    end
  end

  // §12.3 3d-d: null_mode=1 is the record-handle negative arm — the
  // otb_* stub knobs are set by the caller so every record resolves
  // dead/stale/out-of-bounds: the dispatch must still commit OK with
  // a nonzero robust count (zero loads / dropped stores), and the
  // output compares below do not apply.
  task automatic run_vec(input string nm, input string file,
                         input int null_mode = 0, input int resident_count = 0);
    int n, nb, np, gx, gy, gz, flags;
    bit gfx;
    int gstage, gcount, gin, gout, gvb, ginst, gnin;
    longint ghlp;
    int base, ebase, mbase, cbase, now;
    int dbx, dby, dbz, hoff;
    int boff_w [32];                 // bind entry -> .hex word off
    apu_sh_cpl_t cpl;
    apu_sh_done_t dpl;
    int mut, diffs;
    int cmax, cn1, cn2, smax;
    int wpos;
    int f0 = fails;
    for (int i = 0; i < MAXW; i++) begin
      wbuf[i] = '0; ebuf[i] = '0;
    end
    $readmemh({shv, "/", file, ".hex"}, wbuf);
    $readmemh({shv, "/", file, ".exp"}, ebuf);
    n  = wbuf[0]; nb = wbuf[1]; np = wbuf[2];
    gx = wbuf[3]; gy = wbuf[4]; gz = wbuf[5];
    flags = wbuf[6];
    mut = flags[1];
    // G3b-iii DispatchBase (flags bit4): {gbx,gby,gbz} at [8..10]
    // shifts the module image to [11..].
    dbx = 0; dby = 0; dbz = 0; hoff = 8;
    if (flags[4]) begin
      dbx = int'(wbuf[8]); dby = int'(wbuf[9]); dbz = int'(wbuf[10]);
      hoff = 11;
    end
    if (resident_count != 0) begin
      // Retarget both LocalSize and the WorkgroupSize constant in the
      // existing x-only shader. The original oracle is valid for its prefix.
      int modes, sizes;
      modes = 0; sizes = 0;
      if (file != "localsize256_1" || nb != 2 || gx != 1 || gy != 1 || gz != 1)
        $fatal(1,"bad residency fixture");
      for (int p=hoff+5; p<hoff+n; p+=wbuf[p]>>16) begin
        if (wbuf[p][31:16]==0) $fatal(1,"invalid SPIR-V word count");
        if (wbuf[p]==32'h00060010 && wbuf[p+2]==17 && wbuf[p+3]==256) begin
          wbuf[p+3]=resident_count; modes++;
        end
        if (wbuf[p]==32'h0004002b && wbuf[p+3]==256) begin
          wbuf[p+3]=resident_count; sizes++;
        end
      end
      if (modes!=1 || sizes!=1) $fatal(1,"unexpected LocalSize fixture");
    end

    // Mutate the validated pixel module before committing the original.
    if (file == "fs_interlock_1") begin
      int first, last, mode, ext;
      first = 0; last = 0; mode = 0; ext = 0;
      for (int p = hoff + 5; p < hoff + n; p += wbuf[p] >> 16) begin
        if (wbuf[p][31:16] == 0) $fatal(1, "invalid interlock fixture");
        case (wbuf[p][15:0])
          5364: first = p;
          5365: last = p;
          16: if (wbuf[p+2] == 5366) mode = p+2;
          10: if (wbuf[p+1] == 32'h5f565053) ext = p+1;
          default: ;
        endcase
      end
      if (!first || !last || !mode || !ext || flags[5])
        $fatal(1, "expected SPIR-V interlock without explicit dispatch override");
      for (int k = 0; k < 5; k++) begin
        automatic int pos = k == 0 ? first : k <= 2 ? last : k == 3 ? mode : ext;
        automatic logic [31:0] saved = wbuf[pos];
        wbuf[pos] = k < 2 ? 32'h00010000 : k == 2 ? wbuf[first] : saved + 1;
        wr_words(hoff, n, 0);
        do_commit(n, 0, cpl);
        cmp("interlock.bad.ok", {31'h0, cpl.ok}, 0);
        cmp("interlock.bad.mode", {24'h0, cpl.fault.code}, APU_SH_FAULT_EXECMODE);
        wbuf[pos] = saved;
        retire_do(0);
      end
    end
    // commit module words at [hoff..hoff+n)
    wr_words(hoff, n, 0);
    do_commit(n, 0, cpl);
    if (resident_count > 256) begin
      cmp("scanner rejected oversized X", cpl.ok, 0);
      cmp("scanner local size fault", cpl.fault.code, APU_SH_FAULT_LOCALSIZE);
      retire_do(0);
      return;
    end
    if (ebuf[0] != 0) begin                 // expected commit fault
      cmp({file, ".ok"}, {31'h0, cpl.ok}, 0);
      cmp({file, ".code"}, {24'h0, cpl.fault.code}, ebuf[0]);
      if (ebuf[1] != 0)
        cmp({file, ".opc"}, {16'h0, cpl.fault.opcode}, ebuf[1]);
      retire_do(0);
      return;
    end
    cmp({file, ".ok"}, {31'h0, cpl.ok}, 1);
    if (!cpl.ok) begin
      $display("  %s commit fault code=%0d opc=%0d word=%0d", file,
               cpl.fault.code, cpl.fault.opcode, cpl.fault.word);
      retire_do(0);
      return;
    end
    if (file == "fs_color_1" || file == "fs_kill_1" || file == "vs_passthru_1")
      cmp({file, ".keep_coord"}, {31'h0,cpl.entry.fs_skip_coord}, 0);
    if (file == "fs_ubo_1")
      cmp({file, ".skip_coord"}, {31'h0,cpl.entry.fs_skip_coord}, 1);

    // bindings → F5 aperture descriptor records + desc sideband.
    // Each entry is 5 words {set,binding,size,addr,aux} where
    // aux = {kind[23:16], dyn[8], elem_idx[7:0]}; elements of one
    // (set,binding) share a boff row.  §12.3 C/5b: aux bit24 marks
    // an image/sampler bind — 5 meta words follow carrying the
    // record's bytes 10..27 ({h,w},{layers,mdim,fmt},swz,smp0,smp1).
    base = hoff + n;
    desc = '{default: '0};
    begin
      int ecnt [4];                    // record cursor (32 B units)
      int dord [4];                    // dynamic-element ordinal
      int nrow [4];                    // binding-row cursor
      int row_of [32];                 // bind entry -> row index
      int row_cnt [4][16];
      int row_off [4][16];
      int row_dynb [4][16];
      logic [7:0] row_bd [4][16];
      bit row_dyn [4][16];
      int dirw [4];                   // D-BIND directory words/set
      int q;
      q = base;
      for (int b = 0; b < nb; b++) begin
        boff_w[b] = q;
        q += wbuf[q + 4][24] ? 10 : 5;
      end
      for (int i = 0; i < 4; i++) begin
        ecnt[i] = 0; dord[i] = 0; nrow[i] = 0;
        desc.set_base[i] = RECBASE + 32'(i) * 32'd2048;
        for (int r = 0; r < 16; r++) begin
          row_cnt[i][r] = 0; row_off[i][r] = 0;
          row_dynb[i][r] = 0; row_dyn[i][r] = 0;
          row_bd[i][r] = 8'h0;
        end
      end
      // pass 1: assign each bind entry a row within its set
      for (int b = 0; b < nb; b++) begin
        logic [7:0] st, bd;
        st = wbuf[boff_w[b] + 0][7:0];
        bd = wbuf[boff_w[b] + 1][7:0];
        row_of[b] = -1;
        for (int c = 0; c < b; c++)
          if (wbuf[boff_w[c] + 0][7:0] == st &&
              wbuf[boff_w[c] + 1][7:0] == bd)
            row_of[b] = row_of[c];
        if (row_of[b] < 0 && st < 4 && nrow[st] < 16) begin
          row_of[b] = nrow[st];
          row_off[st][nrow[st]] = ecnt[st];
          row_dyn[st][nrow[st]] = wbuf[boff_w[b] + 4][8];
          row_dynb[st][nrow[st]] = dord[st];
          row_bd[st][nrow[st]] = bd;
          nrow[st]++;
        end
        if (row_of[b] >= 0) begin
          int r = row_of[b];
          int i2 = wbuf[boff_w[b] + 4][7:0];
          row_cnt[st][r] = (i2 + 1 > row_cnt[st][r])
                           ? i2 + 1 : row_cnt[st][r];
          ecnt[st] = row_off[st][r] + row_cnt[st][r] > ecnt[st]
                     ? row_off[st][r] + row_cnt[st][r] : ecnt[st];
          if (row_dyn[st][r])
            dord[st] = (row_dynb[st][r] + i2 + 1 > dord[st])
                       ? row_dynb[st][r] + i2 + 1 : dord[st];
        end
      end
      // pass 1.5: D-BIND — each set's slice opens with ceil(nrow/4)
      // 32-byte words of packed bindrows; records shift by that prefix
      for (int i = 0; i < 4; i++) begin
        dirw[i] = (nrow[i] + 3) >> 2;
        desc.dir_cnt[i] = 16'(nrow[i]);
      end
      // pass 2: directory rows into aperture mem + records into
      // aperture mem.  Directory row j sits at set_base + j*8; its
      // off32 field carries the absolute record offset (directory
      // prefix included), matching vnfront's StDi* emit.
      for (int i = 0; i < 4; i++)
        for (int r = 0; r < nrow[i]; r++)
          mem[(64'(desc.set_base[i]) + 64'(r) * 8) >> 3] =
              {7'h0, 16'(row_bd[i][r]), 16'(row_cnt[i][r]),
               20'(dirw[i] + row_off[i][r]), row_dyn[i][r],
               4'(row_dynb[i][r])};
      for (int b = 0; b < nb; b++) begin
        logic [7:0] st, bd, kind;
        logic [31:0] sz;
        logic [63:0] ad;
        int        i2, r;
        longint    ra;
        st   = wbuf[boff_w[b] + 0][7:0];
        bd   = wbuf[boff_w[b] + 1][7:0];
        sz   = wbuf[boff_w[b] + 2];
        ad   = {32'h0, wbuf[boff_w[b] + 3]};
        i2   = wbuf[boff_w[b] + 4][7:0];
        kind = wbuf[boff_w[b] + 4][23:16];
        // buffer binds with no explicit kind default to UBO(6); image/
        // sampler binds (aux bit24) keep kind verbatim so a standalone
        // SAMPLER descriptor (kind 0) reaches the record — the CTS
        // sampled_image/sampler descriptor_copy shapes need it.
        if (kind == 8'h00 && !wbuf[boff_w[b] + 4][24])
          kind = 8'h06;
        if (row_of[b] >= 0) begin
          r  = row_of[b];
          ra = 64'(desc.set_base[st[1:0]]) +
               64'(dirw[st[1:0]] + row_off[st][r] + i2) * 32;
          // §12.3 3d-d record: beat 0 {size,memh{gen,slot}}; beat 1
          // {kind,flags=1}; +28 = resource offset (the .hex binding's
          // absolute base — the stub memory has base 0, so the
          // resolved base is byte-identical to the old record's +0)
          mem[ra >> 3]        = {sz, 32'h0001_0001};
          if (wbuf[boff_w[b] + 4][24]) begin
            // image record: meta words carry bytes 10..27
            logic [31:0] hw, mlf, swz, s0, s1;
            hw  = wbuf[boff_w[b] + 5];
            mlf = wbuf[boff_w[b] + 6];
            swz = wbuf[boff_w[b] + 7];
            s0  = wbuf[boff_w[b] + 8];
            s1  = wbuf[boff_w[b] + 9];
            mem[(ra + 8) >> 3]  = {{mlf[15:0], hw[31:16]},
                                   {hw[15:0], 8'h01, kind}};
            mem[(ra + 16) >> 3] = {s0, {4'h0, swz[11:0],
                                        mlf[31:16]}};
            mem[(ra + 24) >> 3] = {ad[31:0], s1};
          end else begin
            mem[(ra + 8) >> 3]  = {48'h0, 8'h01, kind};
            mem[(ra + 24) >> 3] = {ad[31:0], 32'h0};
          end
        end
      end
      base = q;
    end
    push_n = np[6:0];
    push = '0;
    for (int i = 0; i < np && i < 64; i++)
      push[i*32 +: 32] = wbuf[base + i];
    base += np;
    // dynamic-offset section: n entries {set, ord, off}
    begin
      int nd = int'(wbuf[base]);
      base += 1;
      for (int d = 0; d < nd; d++) begin
        desc.dyn_off[wbuf[base + d*3 + 0][1:0]]
                    [wbuf[base + d*3 + 1][3:0]] =
            wbuf[base + d*3 + 2];
      end
      base += nd * 3;
    end
    for (int b = 0; b < nb; b++) begin
      logic [31:0] sz;
      logic [63:0] ad;
      sz = wbuf[boff_w[b] + 2];
      ad = {32'h0, wbuf[boff_w[b] + 3]};
      for (int w2 = 0; w2 < sz/4; w2++) begin
        if ((ad + w2*4) & 7)
          mem[(ad + w2*4) >> 3][63:32] = wbuf[base + w2];
        else
          mem[(ad + w2*4) >> 3][31:0] = wbuf[base + w2];
      end
      base += sz/4;
    end

    // G1a graphics wave work (flags bit2): {stage, count, in_base,
    // out_base, vbase, inst, n_in} + the input-record image
    gfx = flags[2];
    gstage = 0; gcount = 0; gin = 0; gout = 0; gvb = 0; ginst = 0;
    gnin = 0; ghlp = 0;
    if (gfx) begin
      gstage = int'(wbuf[base]);
      gcount = int'(wbuf[base + 1]);
      gin    = int'(wbuf[base + 2]);
      gout   = int'(wbuf[base + 3]);
      gvb    = int'(wbuf[base + 4]);
      ginst  = int'(wbuf[base + 5]);
      gnin   = int'(wbuf[base + 6]);
      base += 7;
      for (int w2 = 0; w2 < gnin; w2++) begin
        if ((gin + w2*4) & 7)
          mem[(gin + w2*4) >> 3][63:32] = wbuf[base + w2];
        else
          mem[(gin + w2*4) >> 3][31:0] = wbuf[base + w2];
      end
      base += gnin;
      // G3a-i: per-record helper-lane mask {lo, hi}
      ghlp = {32'(wbuf[base + 1]), wbuf[base]};
      base += 2;
      // the output arena is shared between gfx vectors; the model
      // treats unwritten bytes as zero, so the batch extent
      // (count*out_stride) must start clean
      for (int w2 = 0;
           w2 < gcount * int'((gstage == 0) ? APU_SH_VARY_STRIDE
                                           : APU_SH_ATTR_STRIDE) / 8;
           w2++)
        mem[(gout >> 3) + w2] = '0;
    end
    if (resident_count != 0) begin
      cmp("entry local size", 32'(cpl.entry.lx)+1, resident_count);
      dst_addr = wbuf[boff_w[1]+3];
      stored = '0;
      forbid_requests = 1;
      if (resident_count == ShaderLanes+1) begin
        int accepts, replies, stalls;
        accepts=0; replies=0; stalls=0;
        @(negedge clk);
        work_ctype=32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT); work_imm='0; disp_slot=0; work=1;
        for (int tick=0; tick<100; tick++) begin
          @(posedge clk);
          if (work && work_ready) accepts++;
          if (work && !work_ready) stalls++;
          if (done) begin
            cmp("queued grid status",done_pl.code,replies==0 ? APU_SH_DONE_OK : APU_SH_DONE_UNSUPPORTED);
            replies++;
          end
          @(negedge clk);
          work=accepts<4;
          work_ctype=accepts==2 ? 32'(APU_VN_TYPE_VK_CMD_DISPATCH_INDIRECT_EXT) :
                     accepts==3 ? 32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT) : 32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT);
          work_imm='0;
          if (accepts==1) work_imm[31:0]=65536;
          if (accepts==2) work_imm[95:64]=65537;
          if (accepts==3) begin
            work_imm[63:32]=65535; work_imm[159:128]=1;
          end
        end
        work=0;
        cmp("queued grid accepted",accepts,4);
        cmp("queued grid completions",replies,4);
        cmp("queued grid backpressure",stalls>0,1);
      end
      do_dispatch(0,1,1,0,dpl);
      cmp("empty dispatch",dpl.code,APU_SH_DONE_OK);
      forbid_requests = resident_count > Capacity;
      check_residency = 1;
      do_dispatch(1,1,1,0,dpl);
      check_residency = 0; forbid_requests = 0;
      cmp("residency status", dpl.code, resident_count > Capacity ? APU_SH_DONE_UNSUPPORTED : APU_SH_DONE_OK);
      cmp("residency robust", dpl.robust, 0);
      for (int i=0; i<256; i++) begin
        automatic bit live = resident_count<=Capacity && i<resident_count;
        cmp("invocation coverage",stored[i],live);
        if (live) cmp("invocation value",mem[(dst_addr>>3)+i/2][32*(i%2) +: 32],ebuf[13+i]);
      end
      $display("RESIDENT count=%0d lanes=%0d waves=%0d stores=%0d code=%0d",resident_count,ShaderLanes,MaxWaves,$countones(stored),dpl.code);
      retire_do(0);
      return;
    end
    if ($test$plusargs("residency") && (file=="fs_color_1" || file=="vs_passthru_1")) begin
      // The next standard vector must recover in the very same slot.
      forbid_requests=1;
      for (int k=0; k<3; k++) begin
        do_gfx(gstage==0 ? APU_SH_WORK_VS : APU_SH_WORK_FS,
               k==0 ? Capacity+1 : k==1 ? -1 : 0,gin,gout,gvb,ginst,0,0,0,dpl);
        cmp("invalid graphics count",dpl.code,APU_SH_DONE_UNSUPPORTED);
        cmp("rejected graphics ID",dpl.work_id,gstage==0 ? APU_SH_WORK_VS : APU_SH_WORK_FS);
      end
      forbid_requests=0;
    end

    // dispatch
    if (gfx && (flags[5] || nm == "fs_interlock")) begin
      // Invalid batches must leave the SSBO untouched and release the
      // work port for the following well-formed submission.
      for (int k = 0; k < 4; k++) begin
        do_gfx(APU_SH_WORK_FS, k == 0 ? 0 : k == 1 ? 5 : k == 2 ? 68 : 64,
               k == 3 ? 32'hffff_ff00 : gin, gout, gvb, ginst, 0, ghlp, flags[5], dpl);
        cmp({file, ".bad_layout"}, {24'h0, dpl.code}, APU_SH_DONE_UNSUPPORTED);
      end
    end
    if (file == "fs_interlock_1") begin
      for (int k = 0; k < 2; k++) begin
        // The first history write stores zero. Accept it exactly once;
        // only delay the acknowledgement, never roll back memory.
        delay_addr = 64'(wbuf[boff_w[0] + 3]) + (k == 0 ? 0 : 16);
        delay_read = k == 0;
        delay_write = k == 1;
        do_gfx(APU_SH_WORK_FS, gcount, gin, gout, gvb, ginst, 0, ghlp, 0, dpl);
        delay_read = 0;
        delay_write = 0;
        cmp("interlock.timeout", dpl.code, APU_SH_DONE_FAULT);
        cmp("interlock.pending", delayed, 1);
        cmp("interlock.released", dut.gen_on.i_wave.gen_on.interlock_held_q, 0);
        cmp("interlock.fault_pc", wbuf[hoff + dpl.pc][15:0], k == 0 ? 61 : 62);
        repeat (12) begin
          @(negedge clk);
          cmp("interlock.drain", {busy, work_ready, done}, 3'b100);
        end
        release_rsp = 1;
        @(negedge clk);
        release_rsp = 0;
        @(negedge clk);
        cmp("interlock.recovered", {busy, work_ready, done}, 3'b010);
        for (int j = 0; j < 34; j++)
          cmp("interlock.no_later_store", |mem[(wbuf[boff_w[0]+3] >> 3) + j], 0);
      end
    end
    // §23 D-PUSH consumer probe (+pdscnm=<name>): stream TWO synthetic
    // push beats for binding index 0 — same {set,binding,el} key, later
    // append wins per Vulkan "later writes win" — redirecting the
    // operand base to scratch extents holding a copy of the bound
    // input bytes, so the .exp compare still validates execution while
    // the probe proves the push overlay fed W_DSA and that the LAST
    // match (0xB000, idx1) shadowed the earlier (0xA000, idx0).  The
    // store is CB-local; clr drops it after this vector.
    if (nm == pdscnm) begin
      automatic int pdsc_src = int'(wbuf[boff_w[0] + 3]) >> 3;
      automatic int pdsc_nw  = int'(wbuf[boff_w[0] + 2]) / 8;
      for (int i = 0; i < pdsc_nw; i++) begin
        mem[32'h1400 + i] = mem[pdsc_src + i];    // bound -> 0xA000
        mem[32'h1600 + i] = mem[pdsc_src + i];    // bound -> 0xB000
      end
      // idx0 -> 0xA000 (shadowed), idx1 -> 0xB000 (must win); each beat
      // is held across exactly one posedge, set/clear on negedge.
      @(negedge clk);
      pdsc_wr = '{we: 1'b1, idx: 5'd0,
                  dstset: wbuf[boff_w[0] + 0][2:0],
                  binding: {8'h0, wbuf[boff_w[0] + 1][7:0]},
                  el: 16'd0, ty: 8'd6,
                  mh: 32'h0001_0001, eb: 32'h0000_A000,
                  es: wbuf[boff_w[0] + 2],
                  mid: {128'h0, {23'h0, 1'b1, 8'd6}}, ok: 1'b1};
      @(negedge clk);
      pdsc_wr = '{we: 1'b1, idx: 5'd1,
                  dstset: wbuf[boff_w[0] + 0][2:0],
                  binding: {8'h0, wbuf[boff_w[0] + 1][7:0]},
                  el: 16'd0, ty: 8'd6,
                  mh: 32'h0001_0001, eb: 32'h0000_B000,
                  es: wbuf[boff_w[0] + 2],
                  mid: {128'h0, {23'h0, 1'b1, 8'd6}}, ok: 1'b1};
      @(negedge clk);
      pdsc_wr = '{default: '0};
      pdsc_arm = 1'b1;
    end
    if (nm == "fs_ordered") begin
      delay_tail = 1;
      tail_addr = 64'(gout) + (gcount - 1)*APU_SH_ATTR_STRIDE + 128;
    end
    if (nm == "fs_interlock") begin
      // Keep the committed slot and SSBO live. The original Rust history
      // must match across both dispatches, even for non-word mask splits.
      automatic int cut = file == "fs_interlock_1" ? 4 :
                          file == "fs_interlock_2" ? 28 : 60;
      do_gfx(APU_SH_WORK_FS, cut, gin, gout, gvb, ginst, 0, ghlp, 0, dpl);
      cmp("interlock.prefix", dpl.code, APU_SH_DONE_OK);
      cmp("interlock.prefix.robust", dpl.robust, 0);
      for (int p = 0; p < 4; p++) begin
        automatic logic [31:0] expected = 0;
        for (int j = p; j < cut; j += 4)
          if (!ghlp[j]) expected = expected * 33 + j + 1;
        cmp("interlock.visible", mem[(wbuf[boff_w[0]+3] >> 3) + p/2][32*(p%2) +: 32],
            expected);
      end
      // FS input records are 168 B (barycentric payload); output
      // records stay 144 B
      do_gfx(APU_SH_WORK_FS, gcount - cut, gin + cut*APU_SH_FSIN_STRIDE,
             gout + cut*APU_SH_ATTR_STRIDE, gvb, ginst, 0, ghlp >> cut, 0, dpl);
    end else if (gfx)
      do_gfx(gstage == 0 ? APU_SH_WORK_VS : APU_SH_WORK_FS,
             gcount, gin, gout, gvb, ginst, 0, ghlp, flags[5], dpl);
    else
      do_dispatch(gx, gy, gz, 0, dpl, dbx, dby, dbz);
    if (nm == pdscnm) begin
      // §23 D-PUSH probe verdicts: the store matched a {set,binding,el}
      // fetch, packed the synthesized record, and W_DSA resolved the
      // pushed base.  Then drop the CB-local store for later cases.
      checks += 3;
      if (!pdsc_hit_seen) begin
        fails++; $display("FAIL %s pdsc: no push-descriptor match", nm);
      end
      if (!pdsc_bind_ok) begin
        fails++; $display("FAIL %s pdsc: operand base not pushed", nm);
      end
      // synthesized record must carry the WINNING push {mh,eb=0xB000,
      // es,ok,ty} — the later append shadowing idx0's 0xA000.
      if (pdsc_rec_seen[31:0]  != 32'h0001_0001 ||
          pdsc_rec_seen[255:224] != 32'h0000_B000 ||
          pdsc_rec_seen[72]      != 1'b1 ||
          pdsc_rec_seen[71:64]   != 8'd6 ||
          pdsc_rec_seen[63:32]   != wbuf[boff_w[0] + 2]) begin
        fails++; $display("FAIL %s pdsc: record pack mismatch %h",
                          nm, pdsc_rec_seen);
      end
      pdsc_arm = 1'b0;
      @(negedge clk); pdsc_clr = 1'b1;
      @(negedge clk); pdsc_clr = 1'b0;
    end
    if (delay_tail) begin
      cmp("ordered.tail_ack", {tail_seen, tail_wait}, 6'b100000);
      delay_tail = 0;
    end
    if (ebuf[3] == 1) begin
      cmp({file, ".done"}, {24'h0, dpl.code}, APU_SH_DONE_OK);
    end else if (ebuf[3] == 2) begin
      cmp({file, ".done"}, {24'h0, dpl.code}, APU_SH_DONE_FAULT);
    end
    // The stored subgroup oracle is eight-wide. For this signed sequence
    // [-1,2,-3,4,-5,6,-7,8] each four-lane half sums to 2 and rotates
    // independently by three. Do not compare to an eight-lane oracle.
    if (ShaderLanes==4 && (file=="sg_i8_add_1" || file=="sg_i8_rot_n_1")) begin
      cmp("subgroup robust",dpl.robust,0);
      for (int i=0; i<8; i++) begin
        automatic int j=(i/4)*4+(i+3)%4;
        automatic int value=(j%2==0) ? -(j+1) : j+1;
        cmp("subgroup result",mem[(wbuf[boff_w[1]+3]>>3)+i/2][32*(i%2) +: 32],
            file=="sg_i8_add_1" ? 2 : value);
      end
      retire_do(0);
      return;
    end
    if (null_mode) begin
      // null records: every access robust-faulted but the dispatch
      // commits cleanly (§12.3 3d-d resolve-to-null)
      checks++;
      if (dpl.code != APU_SH_DONE_OK || dpl.robust == 0) begin
        fails++;
        $display("FAIL %s null-record arm code=%0d robust=%0d",
                 file, dpl.code, dpl.robust);
      end
      retire_do(0);
      return;
    end
    // Gate 1 robust: model predicts the count for every committed
    // module (including mutants — the .exp robust is the mutant's own
    // model count).
    cmp({file, ".robust"}, dpl.robust, ebuf[2]);

    // section offsets: oracle words, model words, class words
    ebase = 5 + ebuf[4] * 4;
    now = 0;
    for (int b = 0; b < ebuf[4]; b++)
      if (ebuf[5 + b*4 + 3]) now += int'(ebuf[5 + b*4 + 1]) / 4;
    mbase = ebase + now;
    cbase = mbase + now;

    diffs = 0; cmax = 0; cn1 = 0; cn2 = 0; smax = 0; wpos = 0;
    ou_mism = 0;
    for (int b = 0; b < ebuf[4]; b++) begin
      logic [31:0] sz, eo;
      logic [63:0] ad;
      sz = ebuf[5 + b*4 + 1];
      ad = {32'h0, ebuf[5 + b*4 + 2]};
      eo = ebuf[5 + b*4 + 3];
      if (eo) begin
        for (int w2 = 0; w2 < sz/4; w2++) begin
          logic [31:0] got, xo, xm, xc;
          longint    aa;
          int unsigned u;
          aa = ad + w2*4;
          got = (aa & 7) ? mem[aa >> 3][63:32]
                         : mem[aa >> 3][31:0];
          xo = ebuf[ebase + w2];            // lavapipe oracle
          xm = ebuf[mbase + w2];            // spirv_model
          xc = ebuf[cbase + w2];            // 0=int/bool 1=float
          // ---- Gate 1: bit-exact vs model -----------------------
          checks++;
          if (got !== xm) begin
            fails++;
            if (fails < 3000)
              $display("FAIL-G1 %s b%0d[%0d]@%x got=%08x model=%08x",
                       file, b, w2, aa, got, xm);
          end
          // ---- Gate 2: vs lavapipe --------------------------------
          if (!mut) begin
            checks++;
            if (xc == 0) begin              // integer/bool: bit-exact
              if (got !== xo) begin
                fails++;
                if (fails < 3000)
                  $display(
                    "FAIL-G2i %s b%0d[%0d]@%x got=%08x orc=%08x",
                    file, b, w2, aa, got, xo);
              end
            end else if (xc == 2) begin
              // §12.3 C/5b: unorm-sampled float — |d| <= ~2/255
              // (8-bit fractional weights vs lavapipe's float mul).
              // f32r: $bitstoshortreal has 64-bit semantics under
              // this simulator, so unpack the fp32 by hand.
              real rg, ro, rd;
              rg = f32r(got);
              ro = f32r(xo);
              rd = rg - ro;
              if (rd < 0.0) rd = -rd;
              if (rd > 0.005) begin
                fails++;
                if (fails < 3000)
                  $display(
                    "FAIL-G2u %s b%0d[%0d]@%x got=%08x orc=%08x d=%f",
                    file, b, w2, aa, got, xo, rd);
              end
            end else if (xc == 3) begin
              // packed unorm/sRGB byte lanes: +-1 code per byte
              for (int bb = 0; bb < 4; bb++) begin
                int dg, do_;
                dg = got[bb*8 +: 8]; do_ = xo[bb*8 +: 8];
                if ((dg > do_ ? dg - do_ : do_ - dg) > 1) begin
                  fails++;
                  if (fails < 3000)
                    $display(
                      "FAIL-G2p %s b%0d[%0d]@%x got=%08x orc=%08x",
                      file, b, w2, aa, got, xo);
                  break;
                end
              end
            end else if (xc[3:0] == 4) begin
              // §7d GLSL.std.450 SFU ops: class word = 4|(op<<8),
              // op = xnum-13.  The bound comes from the generated
              // g6lc_apu_sfu_pkg — no hand tolerances: a nonzero
              // APU_SFU_BND_ABS[op] is an absolute-error bound
              // (f32 bits); otherwise APU_SFU_BND_E20[op]/2^20 is
              // the ULP bound.
              int unsigned sop;
              sop = xc >> 8;
              if (APU_SFU_BND_ABS[sop] != 0) begin
                real rg, ro, rd, rb;
                rg = f32r(got);
                ro = f32r(xo);
                rb = f32r(APU_SFU_BND_ABS[sop]);
                if (got === xo) rd = 0.0;
                else if (got[30:23] == 8'hFF && got[22:0] != 0 &&
                         xo[30:23] == 8'hFF && xo[22:0] != 0)
                  rd = 0.0;                 // NaN==NaN
                else if ((got[30:23] == 8'hFF && got[22:0] != 0) ||
                         (xo[30:23] == 8'hFF && xo[22:0] != 0))
                  rd = rb + 1.0;            // NaN vs number: fail
                else begin
                  rd = rg - ro;
                  if (rd < 0.0) rd = -rd;
                end
                if (rd > rb) begin
                  fails++;
                  if (fails < 3000)
                    $display(
                      "FAIL-G2s %s b%0d[%0d]@%x got=%08x orc=%08x op=%0d d=%f bnd=%f",
                      file, b, w2, aa, got, xo, sop, rd, rb);
                end
              end else begin
                u = ulpd(got, xo);
                if ((longint'(u) << 20) > APU_SFU_BND_E20[sop]) begin
                  fails++;
                  if (fails < 3000)
                    $display(
                      "FAIL-G2s %s b%0d[%0d]@%x got=%08x orc=%08x op=%0d ulp=%0d",
                      file, b, w2, aa, got, xo, sop, u);
                end else if (u > smax) begin
                  smax = u;
                end
              end
            end else begin                  // float: <=2 ULP
              u = ulpd(got, xo);
              if (u > 2) begin
                fails++;
                if (fails < 3000)
                  $display(
                    "FAIL-G2f %s b%0d[%0d]@%x got=%08x orc=%08x ulp=%0d",
                    file, b, w2, aa, got, xo, u);
              end else begin
                if (u == 1) begin ulp1c++; cn1++; end
                if (u == 2) begin ulp2c++; cn2++; end
                if (u > cmax) cmax = u;
              end
            end
          end
          if (got !== xo) diffs++;
          // ---- unopt==opt: stash/compare per-word ------------------
          if (!is_opt && cur_nidx >= 0 && cur_seed >= 1)
            uout[cur_nidx][cur_seed][wpos] = got;
          else if (is_opt) begin
            ou_words++;
            if (got !== uout[cur_nidx][cur_seed][wpos]) begin
              ou_mism++;
              if (ou_mism <= 16)
                $display(
                  "FAIL-OU %s b%0d[%0d]@%x opt=%08x unopt=%08x",
                  file, b, w2, aa, got,
                  uout[cur_nidx][cur_seed][wpos]);
            end
          end
          wpos++;
        end
        ebase += int'(sz) / 4;
        mbase += int'(sz) / 4;
        cbase += int'(sz) / 4;
      end
    end
    // Graphics records follow all optional SSBO expectation sections.
    // {n_out_words, out_base} + model words + class words —
    // Gate-1 bit-exact vs the spirv_model output records.
    if (gfx) begin
      int gn, gbo;
      gn  = int'(ebuf[cbase]);
      gbo = int'(ebuf[cbase + 1]);
      for (int w2 = 0; w2 < gn; w2++) begin
        logic [31:0] got, xm;
        longint    aa;
        aa  = gbo + w2 * 4;
        got = (aa & 7) ? mem[aa >> 3][63:32] : mem[aa >> 3][31:0];
        xm  = ebuf[cbase + 2 + w2];
        checks++;
        if (got !== xm) begin
          fails++;
          if (fails < 3000)
            $display("FAIL-G1 %s gout[%0d]@%x got=%08x model=%08x",
                     file, w2, aa, got, xm);
        end
      end
    end
    // opt case: the whole output must equal the unoptimized build's
    // RTL output bit-exact (spirv-opt -O preserves IEEE semantics).
    if (is_opt) begin
      checks++;
      ou_mism_t += ou_mism;
      if (ou_mism != 0) begin
        fails++;
        $display("FAIL %s opt output differs from unopt on %0d words",
                 file, ou_mism);
      end
      $display("OU %s words=%0d mism=%0d", file, wpos, ou_mism);
    end
    if (mut) begin
      checks++;
      if (diffs == 0) begin
        fails++;
        $display("FAIL %s mutated module did not differ", file);
      end
    end
    $display("CYC %s cycles=%0d code=%0d pc=%0d wave=%0d robust=%0d wsw=%0d nwaves=%0d",
             file, dcyc, dpl.code, dpl.pc, dpl.wave, dpl.robust,
             dut.gen_on.i_wave.gen_on.wsw_q,
             dut.gen_on.i_wave.gen_on.nwaves_q);
    // W1.5 counters of this dispatch (informational, not checked)
    $display("PERF %s busy=%0d insns=%0d mem=%0d lsu=%0d fpu=%0d tex=%0d rhit=%0d",
             file, dut.gen_on.i_wave.perf_o[31:0],
             dut.gen_on.i_wave.perf_o[63:32],
             dut.gen_on.i_wave.perf_o[95:64],
             dut.gen_on.i_wave.perf_o[127:96],
             dut.gen_on.i_wave.perf_o[159:128],
             dut.gen_on.i_wave.perf_o[191:160],
             dut.gen_on.i_wave.perf_o[223:192]);
    // §7c: a multi-wave workgroup must have actually interleaved the
    // round-robin scheduler at least once during the dispatch.
    checks++;
    if (dpl.code == APU_SH_DONE_OK &&
        dut.gen_on.i_wave.gen_on.nwaves_q > 1 &&
        dut.gen_on.i_wave.gen_on.wsw_q == 0) begin
      fails++;
      $display("FAIL %s multi-wave dispatch never switched waves", file);
    end
    if (!mut)
      $display("ULP %s max=%0d ulp1=%0d ulp2=%0d sfumax=%0d", file,
               cmax, cn1, cn2, smax);
    // +dbg_sc: per-case scratch slab and RF dump for bring-up debug
    if (dbg_sc) begin
      // SP3/TP3a: scratch is LAN per-lane banks depth-tiled into
      // g_scbt[]; the old flat array's first 128 words were
      // wave0/lane0/words0-127, which is tile 0's first 128 words —
      // output unchanged.
      for (int w = 0; w < 128; w++)
        $display("DSC %s sc[%3d] = %08x", file, w,
                 dut.gen_on.i_wave.gen_on.g_scb[0].g_scbt[0].i_scratch.sram[w]);
      for (int r = 8; r < 80; r++)
        $display("DRF %s rf[%2d] = %08x %08x %08x %08x", file, r,
                 dut.gen_on.i_wave.gen_on.g_rfl[0].g_rft[0].i_rf.sram[r][31:0],
                 dut.gen_on.i_wave.gen_on.g_rfl[0].g_rft[0].i_rf.sram[r][63:32],
                 dut.gen_on.i_wave.gen_on.g_rfl[0].g_rft[0].i_rf.sram[r][95:64],
                 dut.gen_on.i_wave.gen_on.g_rfl[0].g_rft[0].i_rf.sram[r][127:96]);
    end
    if (cmax > maxulp) maxulp = cmax;
    if (fails != f0)
      $display("CASE %s fails=%0d", file, fails - f0);
    retire_do(0);
  endtask

  // G1a graphics wave work — no mut/bad/opt arms (single vector each)
  string gfx_names [24] = '{"vs_passthru",
                          // storageInputOutput16: f16/i16/u16 vertex
                          // inputs -> f16 out + f32 dbg (LSU lane-edge
                          // f32<->fp16 / truncate+extend conversion)
                          "io16",
                          // G3a-ii: vertex-stage ExplicitLod sample
                          "vs_texlod", "fs_color",
                          // fragmentShaderBarycentric: BaryCoordKHR +
                          // BaryCoordNoPerspKHR passthrough — proves the
                          // +144/+156 FS-in payload delivery bit-exact
                          "fs_bary",
                          // descriptor_copy.graphics shape: FS reads a
                          // UBO descriptor (kind6) bound at set0/binding0
                          "fs_ubo",
                          // UBO descriptor array: u[1].c must hit element 1
                          "fs_ubo_array",
                          // descriptor_copy.graphics shapes: FS reads a
                          // uniform texel-buffer (kind4) and a storage
                          // image (kind3) — the SC_IMAGE/tx_* descriptor
                          // kinds distinct from the buffer F5 resolve
                          "fs_texbuf", "fs_img",
                          // separate texture2D(kind2)+sampler(kind0) ->
                          // OpSampledImage -> the W_TX3 kind0 record fetch
                          "fs_smp",
                          "fs_deriv", "fs_tex_implicit",
                          // G3a-i: FS function calls, discard, GLSL.450
                          // geometry ops, FS SSBO atomics, demote
                          // private-store / all-dead callee unwind
                          "fs_fncall", "fs_kill", "geomops",
                          "atomic_frag", "fs_demote_deriv",
                          "fs_kill_fn",
                          // G3a-ii §7d: Dref implicit/explicit + PCF,
                          // Proj*, Gather/DrefGather, QueryLod
                          "fs_tex_shadow", "fs_tex_proj",
                          "fs_tex_gather", "fs_tex_qlod",
                          // G3a-ii CTS fixes: Bias image operand +
                          // sampler2DArray implicit LOD
                          "fs_tex_bias", "fs_tex_array"};

  // single-vector arms — fn_deep: DONE_FAULT expected (depth-10 chain
  // overflows the CallDepth=8 stack); zerodim: gx=0 dispatch retires
  // DONE_OK with no waves and no stores (preload image untouched);
  // dispbase: DispatchBase {3,5,2} — WorkgroupId/GlobalInvocationId
  // carry the base offset (flags bit4 header extension)
  string fault_names [3] = '{"fn_deep", "zerodim", "dispbase"};
  string directed_names [8] = '{"fs_interlock", "fs_ordered", "fs_helper_quad", "sg_loop", "quad", "scan", "ballot", "copymemory"};

  string names [UoNames] = '{"arrlen", "bufcopy", "bufscale", "builtin_gid",
      "builtin_lid", "builtin_lindex", "compare", "composite",
      "intmix", "localsize32", "localsize64", "localsize128",
      "localsize256", "localsize256y", "localsize16x16", "localsize100",
      "math450", "oob",
      "pushscale", "pushwide", "vec4arith",
      // §7c 4b corpus
      "ifelse", "loopfor", "loopwhile", "switchcase", "shortcircuit",
      "earlyret", "phiflow", "barrier_prefix", "barrier_reduce",
      "barrier_reduce128", "barrier_reduce256",
      "matvec", "matmat", "precise_dot",
      // §12.3 F5 memory-resident descriptor corpus
      "descarr", "descarr_vc", "descarr_rt", "multiset", "arroob",
      // read_unbound_ssbo guest variant (StorageBuffer class)
      "cts_arrlensb",
      // webgl_spirv_loop probe: Function-var zero initializer
      "cts_wgloop",
      // copy_image_to_ssbo_large probe: r32ui imageLoad -> SSBO
      "cts_imgcopy",
      // T3: rgba8ui (device fmt 15) imageLoad + imageStore
      "imgcopy_rgba8ui", "texfetch_rgba8ui",
      // T3+: rgba32ui (device fmt 11) imageLoad + imageStore — the
      // wide-integer (16-byte texel) storage-image path
      "imgcopy_rgba32ui",
      // T3+: rgba16f (device fmt 6) imageLoad + imageStore — the
      // half-float (fp16<->fp32) storage-image path
      "imgcopy_rgba16f",
      // T3+: r32f (device fmt 7) imageLoad + imageStore — single-channel
      // float storage-image path
      "imgcopy_r32f",
      // StorageImageExtendedFormats: rg32f (device fmt 8,
      // R32G32_SFLOAT) imageLoad + imageStore — the first extended
      // storage format; glslang emits OpCapability 49 for it
      "imgcopy_rg32f",
      // rgba16f storage image + VkComponentMapping swz=0x4CD — probes
      // whether OpImageRead/OpImageWrite apply the view swizzle
      "imgcopy_swz",
      // row-major SSBO matrices (load/column/element/store)
      "ssbo_rowmajor",
      // copy_ssbo_* probe: NumWorkGroups*WorkGroupSize + ArrayLength
      "cts_b2b",
      // max_local_size/shared_var probes: 64-inv 8-wave geometry,
      // workgroup-slab exchange across a barrier
      "cts_mls64", "cts_shared1", "cts_sharedg",
      // §12.3 C/5b image corpus (texelFetch/imageLoad/imageStore/
      // textureLod bilinear+mip/address modes, sRGB, 2D-array, query)
      "texfetch", "texfetch_mip", "texlod_lin", "texlod_mip",
      // §12.3 C/5b unnormalizedCoordinates=VK_TRUE: texel-space coords on
      // a 4x4 RGBA8 image, mip0 only — texN NEAREST+CLAMP_TO_EDGE and
      // texL LINEAR+CLAMP_TO_BORDER (sampler word0[21]=unnorm)
      "tex_unnorm",
      // T3+: texfetch on an R16G16B16A16_SFLOAT sampled image — the
      // fp16->fp32 OpImageFetch texel decode (same format-agnostic
      // sampler2D shader as texfetch, fmt=6 descriptor)
      "texfetch_f16",
      // T3+: texfetch on an R32G32_SFLOAT sampled image — dual-channel
      // fp32 texel decode; fmt 8 is an extended *storage* format but
      // sampled images carry no qualifier so it is reachable here
      "texfetch_rg32f",
      // T3+: texfetch on R32G32B32A32_SFLOAT / R8_UNORM / R8G8_UNORM
      // sampled images — full fp32, and the sub-word (1 & 2 byte/px)
      // normalized texel decode with missing-component defaults
      "texfetch_rgba32f", "texfetch_r8unorm", "texfetch_rg8unorm",
      // T3+: texfetch on an R32G32B32A32_UINT sampled image — the
      // uint32 (uvec4) SAMPLED_IMAGE decode, sampled counterpart of
      // imgcopy_rgba32ui's storage path
      "texfetch_rgba32ui",
      // T3+: texfetch on an R32_SFLOAT sampled image — single-channel
      // fp32 texel decode (float missing-component defaults)
      "texfetch_r32f",
      // T3+: texfetch on an R32_UINT sampled image — the single-u32
      // SAMPLED_IMAGE decode (uint .x channel, bit-exact)
      "texfetch_r32ui",
      // T3+: texfetch on a B8G8R8A8_UNORM sampled image — the ATTR
      // bgr=1 byte-swizzle decode (storage B,G,R,A surfaces as R,G,B,A)
      "texfetch_bgra8unorm",
      // T3+: texfetch on a B8G8R8A8_SRGB sampled image — the combined
      // bgr=1 byte-swizzle + srgb=1 decode LUT in one fetch
      "texfetch_bgra8srgb",
      // T3+: texfetch on an R8G8B8A8_UNORM sampled image whose view
      // carries a VkComponentMapping swizzle (out = B,0,R,1.0) — the
      // only session exercising the swz component-swizzle decode
      "texfetch_swz",
      // NR6 / textureCompressionBC: combined image-samplers bound to
      // BC1_RGBA_UNORM/BC3_UNORM/BC4_UNORM/BC5_UNORM/BC1_RGB_SRGB
      // 16x16 (4x4 block) images under NEAREST + LINEAR, plus one
      // texelFetch — exercises g6lc_apu_bc_dec + block addressing
      "tex_bc",
      // BC2_UNORM/BC4_SNORM/BC5_SNORM/BC6H_UFLOAT/BC6H_SFLOAT/BC7_UNORM
      // 16x16 (4x4 block) images under NEAREST + LINEAR, plus one
      // texelFetch — exercises the BC6H/BC7 decode paths in
      // g6lc_apu_bc_dec + spirv_model.bc_dec vs lavapipe.
      "tex_bc267",
      "imgloadstore", "texarr", "texsrgb", "texquery",
      // §12.3 texel-buffer corpus (Dim=Buffer): OpImageFetch on
      // textureBuffer (kind 4) + OpImageRead/OpImageWrite/OpImageTexelPointer
      // on imageBuffer (kind 5); base seeds only — no mut/bad/opt arm yet
      "texbuf", "texbuf_img", "texbuf_wr", "texbuf_atom",
      // §12.3 F5 image descriptor array: sampler2D texs[4] indexed by
      // gid/8 (dsc_idx_q); combined-image-sampler elements kind=2.
      // base seeds only — no mut/bad/opt arm yet
      "imgarr",
      // §12.3 F5 storage-image descriptor array: image2D imgs[4]
      // kind=3 at binding 0, gid/8 (dsc_idx_q); imageLoad+imageStore.
      // base seeds only — no mut/bad/opt arm yet
      "imgarr_st",
      // §12.3 F5 sampled-image descriptor array: texture2D texs[4]
      // kind=1 at binding 0, gid/8 (dsc_idx_q); texelFetch (no sampler).
      // base seeds only — no mut/bad/opt arm yet
      "imgarr_smp",
      // §12.3 F5 texel-buffer descriptor array: textureBuffer texs[4]
      // kind=4 at binding 0, gid/8 (dsc_idx_q); texelFetch Dim=Buffer.
      // base seeds only — no mut/bad/opt arm yet
      "texbuf_arr",
      // §12.3 F5 storage-texel-buffer descriptor array: imageBuffer
      // imgs[4] kind=5 at binding 0, gid/8 (dsc_idx_q); imageLoad+
      // imageStore+imageLoad race-free per-lane texels.
      // base seeds only — no mut/bad/opt arm yet
      "texbuf_arr_st",
      // §12.3 texel-buffer query: OpImageQuerySize(104) on Dim=Buffer —
      // textureSize (kind4 textureBuffer) + imageSize (kind5 imageBuffer)
      // return the single texel count as scalar int.  base/opt/bad arms.
      "texbuf_query",
      // G3a-i: function calls, atomics, integer/bit ops, pack/unpack
      // + Modf/Frexp/Ldexp, dynamic vector ops
      "fn_call", "atomic_hist", "atomic_cas", "bitops", "packops",
      "dynvec", "fn_divret", "nclamp", "isnan_isinf",
      // scalar-64 (f64/i64/u64) Function-variable memory round-trip —
      // the plain-LSU hi-word path (CTS float64_isnan_isinf root cause)
      "s64mem",
      // CTS float64_isnan_isinf leaf: OpFConvert f32->f64 -> Function-var
      // -> OpIsNan/OpIsInf.  Isolates the convert+predicate path.
      "f64conv",
      // scalar-64 ALU: every g6lc_apu_alu64 opcode — i64/u64/f64 arith,
      // all int+fp compares (incl. unordered), shifts, bitwise — plus a
      // 64-bit loop-carried OpPhi and OpSelect.  Hand-assembled
      // .spvasm; operands are SSBO uint64 edge patterns (NaN/Inf/
      // INT64_MIN/hi32-only diffs) so spirv-opt cannot fold them.
      "alu64",
      // true 64-bit integer atomics: all fifteen OpAtomic* u64 ops on
      // StorageBuffer + Workgroup (Int64Atomics).  Commutative ops
      // contend on shared slots; Load/Store/Exchange/CAS use per-lane
      // dedicated slots -> deterministic.  Hand-assembled .spvasm;
      // needs the ShaderAtomicInt64 lavapipe features (oracle api 1.2).
      "atom64",
      // scalar-64 multi-cycle ALU: g6lc_apu_alu64 idiv64 (134/135/137/
      // 138/139 int div/rem/mod), fpnew_divsqrt f64 div (136), and
      // fpnew_cast 64-bit float<->int converts (109-112) across every
      // 64-bit combo.  Hand-assembled .spvasm; operands are SSBO edge
      // patterns (non-zero divisors, in-range converts, IEEE specials).
      "alu64x",
      // G3a-ii §7d SFU corpus (class-4 Gate-2 op bounds from
      // g6lc_apu_sfu_pkg)
      "sfu_exp", "sfu_log", "sfu_pow", "sfu_trig", "sfu_atrig",
      "sfu_hyper",
      // ssbo.layout.single_struct_array probe (1x1, std140 block)
      "ssbo_sarr",
      // same block with the CTS compare-function shape (296 RF rows,
      // 58 branch targets). Commit used to fault REGS and BRANCH.
      "ssbo_cap",
      // OpCopyLogical (opcode 400): aggregate copy across logically
      // matching but distinct type IDs — hand-assembled, no .comp twin
      "copylogical",
      // whole-aggregate values: struct OpLoad/OpStore, OpCopyLogical
      // across ArrayStride / MatrixStride / row-major layouts
      "agg_struct", "cl_arr", "cl_mix",
      "agg_arr", "agg_local", "agg_ins", "agg_con", "agg_sel",
      // shaderExpectAssume: OpExpectKHR result + OpAssumeTrueKHR no-op,
      // hand-assembled .spvasm — out[0] is the expect result
      "expect_assume",
      // SPV_KHR_integer_dot_product: six scalar-packed dot ops
      // (SDot/UDot/SUDot + AccSat), hand-assembled .spvasm —
      // glslang has no GL_EXT_integer_dot_product
      "intdot",
      // subgroup Reduce: f32/f16 add,mul,min,max and sign-extended i8/i16
      "sg_f32_add", "sg_f32_mul", "sg_f32_min", "sg_f32_max",
      "sg_f16_add", "sg_f16_mul", "sg_f16_min", "sg_f16_max",
      "sg_i8_add", "sg_i16_add",
      // real OpTypeInt 8/16 subgroup operands (build_narrow): signed
      // reduce set that stays canonical — shaderSubgroupExtendedTypes
      "sg_i8_add_n", "sg_i8_smin_n", "sg_i8_smax_n",
      "sg_i16_add_n", "sg_i16_smin_n", "sg_i16_smax_n",
      // extended narrow reduce set (sg_reduce_spv.py): unsigned min/max,
      // logic and multiply — exercises U/SConvert canonicalisation
      "sg_i8_imul_n", "sg_i8_umin_n", "sg_i8_umax_n",
      "sg_i8_band_n", "sg_i8_bor_n", "sg_i8_bxor_n",
      "sg_i16_imul_n", "sg_i16_umin_n", "sg_i16_umax_n",
      "sg_i16_band_n", "sg_i16_bor_n", "sg_i16_bxor_n",
      // narrow permute forms (build_perm_narrow): OpTypeInt 8/16
      // Broadcast/BroadcastFirst operands — extended-types permute path
      "sg_i8_bfirst_n", "sg_i8_bcast_n",
      "sg_i16_bfirst_n", "sg_i16_bcast_n",
      "sg_i8_rot_n", "sg_i16_rot_n",
      "sg_i8_shuf_n", "sg_i8_shufxor_n", "sg_i8_shup_n", "sg_i8_shdown_n",
      "sg_i16_shuf_n", "sg_i16_shufxor_n", "sg_i16_shup_n", "sg_i16_shdown_n",
      // lane 0 inactive; lanes 1 and 2 fold 2.0+3.0
      "sg_f32_add_mask",
      // TP2 narrow-element storage (i16 SSBO): narrowssbo = scalar
      // int16 load(sign-ext)/store packing; narrowssbo_v = i16vec2
      // load/store exercising the comp*esz packed stride
      "narrowssbo", "narrowssbo_v",
      // narrow coverage of the remaining storage classes + 8-bit:
      // narrowubo = i16/i8 UNIFORM-buffer load (kind6), narrowpush =
      // i16/i8 push-constant load (inline push_q path), narrowssbo8 =
      // scalar-i8 SSBO load/store round-trip (esz=1)
      "narrowubo", "narrowpush", "narrowssbo8"};

  int n_names, n_fault, n_gfx, n_seeds;

  initial begin
    checks = 0; cases = 0; fails = 0; cyc = 0; dcyc = 0;
    ulp1c = 0; ulp2c = 0; maxulp = 0; ou_mism_t = 0;
    if (!$value$plusargs("shv=%s", shv)) shv = "verif/tb/apu/sh_vectors";
    dbg_sc = $test$plusargs("dbg_sc");
    dbg_wd = $test$plusargs("dbg_wd");
    if (!$value$plusargs("only=%s", only)) only = "";
    if (!$value$plusargs("pdscnm=%s", pdscnm)) pdscnm = "";
    // Corpus loop bounds are read at run time on purpose.  With constant
    // bounds Verilator unrolls every corpus loop and inlines run_vec once
    // per iteration (535 copies): one 196 MB / 1.96 M-line coroutine that
    // needs ~19 GB to compile.  Run-time bounds keep one copy per call
    // site.  The plusargs only ever shorten a run.
    if (!$value$plusargs("n_names=%d", n_names) ||
        n_names > $size(names)) n_names = $size(names);
    if (!$value$plusargs("n_fault=%d", n_fault) ||
        n_fault > $size(fault_names)) n_fault = $size(fault_names);
    if (!$value$plusargs("n_gfx=%d", n_gfx) ||
        n_gfx > $size(gfx_names)) n_gfx = $size(gfx_names);
    if (!$value$plusargs("n_seeds=%d", n_seeds) || n_seeds > 3)
      n_seeds = 3;
    wr_en = 0; commit = 0; retire = 0; work = 0; work_ctype = 0;
    work_imm = '0; disp_slot = 0; desc = '{default: '0}; push_n = 0; push = '0;
    pdsc_wr = '{default: '0}; pdsc_clr = 1'b0;
    for (int i = 0; i < MEMW; i++) mem[i] = '0;
    repeat (8) @(negedge clk); rst_n = 1;
    repeat (4) @(negedge clk);

    is_opt = 0; cur_nidx = -1; cur_seed = 0; ou_words = 0;
    if ($test$plusargs("residency")) begin
      int limit;
      limit = Capacity > 256 ? 256 : Capacity;
      for (int l=0; l<ShaderLanes; l++) begin
        cmp("subgroup GE",dut.gen_on.i_wave.gen_on.f_bi(APU_SH_BI_SGGEMASK,4'(l),0), (1<<ShaderLanes)-(1<<l));
        cmp("subgroup GT",dut.gen_on.i_wave.gen_on.f_bi(APU_SH_BI_SGGTMASK,4'(l),0), (1<<ShaderLanes)-(2<<l));
      end
      for (int i=0; i<4; i++) begin
        cases++;
        run_vec("localsize256","localsize256_1",0,i==3 ? ShaderLanes+1 : limit+i-1);
      end
    end
    foreach (directed_names[i]) begin
      if (only_skip(directed_names[i])) continue;
      for (int s = 1; s <= n_seeds; s++) begin
        cases++;
        run_vec(directed_names[i], {directed_names[i], "_", $sformatf("%0d", s)});
      end
    end
    for (int i = 0; i < n_names; i++) begin
      for (int s = 1; s <= n_seeds; s++) begin
        if (only_skip(names[i])) continue;
        cases++;
        cur_nidx = i; cur_seed = s;
        run_vec(names[i],
                {names[i], "_", $sformatf("%0d", s)});
      end
    end
    cur_nidx = -1; cur_seed = 0;
    for (int i = 0; i < n_names; i++) begin
      if (only_skip(names[i])) continue;
      // atomic_hist has no mut arm: a flipped index op can move one
      // atomic onto another's cell and the result then depends on
      // wave interleave order — not bit-reproducible by construction.
      // cts_arrlensb carries no flippable arithmetic op either.
      // cts_wgloop's only site is the loop-counter increment —
      // flipping it would hang the loop (mut=False in DESC).
      // cts_shared1's flippable ops are all shared-slab index math:
      // oracle-invisible, and the single oracle-visible site is
      // model-invisible (mut=False in DESC — no _mut_0 emitted).
      if (names[i] == "atomic_hist" || names[i] == "cts_arrlensb" ||
          names[i] == "cts_wgloop" || names[i] == "cts_shared1" ||
          names[i] == "ssbo_sarr" || names[i] == "ssbo_cap" ||
          // pure copies: no arithmetic op to flip (mut=False in DESC)
          names[i] == "agg_struct" || names[i] == "cl_arr" ||
          names[i] == "cl_mix" || names[i] == "agg_arr" ||
          names[i] == "agg_local" || names[i] == "agg_ins" ||
          names[i] == "agg_con" || names[i] == "agg_sel" ||
          names[i] == "expect_assume" || names[i] == "intdot" ||
          names[i] == "isnan_isinf" || names[i] == "s64mem" ||
          names[i] == "f64conv" || names[i] == "alu64" ||
          // alu64x: flippable sites are 32-bit pool-index/operand math,
          // not the 64-bit div/cvt datapath (mut=False)
          names[i] == "alu64x" ||
          // atom64: the flippable sites are 32-bit slot/operand index
          // math, not the 64-bit RMW datapath; a flipped index moves an
          // atomic onto another lane's cell -> order-dependent (mut=False)
          names[i] == "atom64" ||
          // pushwide mut arm ENABLED for the constant-access-chain-index
          // probe: pushwide_mut_0.hex/.exp generated; verifies whether
          // shwave resolves a bare OpConstant index operand (elem -> 0).
          // (was skip-listed under a disproven lane-index hypothesis)
          // texel-buffer: no mut arm emitted (oracle is model-only)
          names[i] == "texbuf" || names[i] == "texbuf_img" ||
          names[i] == "texbuf_wr" || names[i] == "texbuf_atom" ||
          names[i] == "imgarr" || names[i] == "imgarr_st" || names[i] == "imgarr_smp" || names[i] == "texbuf_arr" || names[i] == "texbuf_arr_st" ||
          // image copy/fetch rgba32ui + rgba16f + rg32f + swz: the
          // selected flippable op is an SSBO spill offset (i*4+c /
          // i*2+1); IAdd->ISub sign-flip lands lane i+1's component on
          // lane i's slot -> undefined cross-lane store order
          // (sequential model vs SIMD wave).
          names[i] == "imgcopy_rgba32ui" || names[i] == "imgcopy_rgba16f" ||
          names[i] == "imgcopy_rg32f" || names[i] == "imgcopy_swz" ||
          names[i] == "texfetch_rgba32ui" || names[i] == "texbuf_query" ||
          names[i] == "sg_f32_add" || names[i] == "sg_f32_mul" ||
          names[i] == "sg_f32_min" || names[i] == "sg_f32_max" ||
          names[i] == "sg_f16_add" || names[i] == "sg_f16_mul" ||
          names[i] == "sg_f16_min" || names[i] == "sg_f16_max" ||
          names[i] == "sg_i8_add" || names[i] == "sg_i16_add" ||
          names[i] == "sg_i8_add_n" || names[i] == "sg_i8_smin_n" ||
          names[i] == "sg_i8_smax_n" ||
          names[i] == "sg_i16_add_n" || names[i] == "sg_i16_smin_n" ||
          names[i] == "sg_i16_smax_n" ||
          names[i] == "sg_i8_imul_n" || names[i] == "sg_i8_umin_n" ||
          names[i] == "sg_i8_umax_n" || names[i] == "sg_i8_band_n" ||
          names[i] == "sg_i8_bor_n" || names[i] == "sg_i8_bxor_n" ||
          names[i] == "sg_i16_imul_n" || names[i] == "sg_i16_umin_n" ||
          names[i] == "sg_i16_umax_n" || names[i] == "sg_i16_band_n" ||
          names[i] == "sg_i16_bor_n" || names[i] == "sg_i16_bxor_n" ||
          names[i] == "sg_i8_bfirst_n" || names[i] == "sg_i8_bcast_n" ||
          names[i] == "sg_i16_bfirst_n" || names[i] == "sg_i16_bcast_n" ||
          names[i] == "sg_i8_rot_n" || names[i] == "sg_i16_rot_n" ||
          names[i] == "sg_i8_shuf_n" || names[i] == "sg_i8_shufxor_n" ||
          names[i] == "sg_i8_shup_n" || names[i] == "sg_i8_shdown_n" ||
          names[i] == "sg_i16_shuf_n" || names[i] == "sg_i16_shufxor_n" ||
          names[i] == "sg_i16_shup_n" || names[i] == "sg_i16_shdown_n" ||
          names[i] == "sg_f32_add_mask" ||
          // narrow i16/i8 storage: mutate() found no oracle-observable
          // op flip (mut arm skipped in generation — mut=False in DESC)
          names[i] == "narrowssbo" || names[i] == "narrowssbo_v" ||
          names[i] == "narrowubo" || names[i] == "narrowpush" ||
          names[i] == "narrowssbo8" ||
          names[i] == "descarr_vc" || names[i] == "descarr_rt")
        continue;
      cases++;
      run_vec(names[i], {names[i], "_mut_0"});
    end
    for (int i = 0; i < n_names; i++) begin
      if (only_skip(names[i])) continue;
      if (names[i] == "ssbo_sarr" || names[i] == "ssbo_cap" ||
          names[i] == "texbuf" || names[i] == "texbuf_img" ||
          names[i] == "texbuf_wr" || names[i] == "texbuf_atom" ||
          names[i] == "imgarr" || names[i] == "imgarr_st" || names[i] == "imgarr_smp" || names[i] == "texbuf_arr" || names[i] == "texbuf_arr_st" || names[i] == "texbuf_query" ||
          names[i] == "sg_f32_add" || names[i] == "sg_f32_mul" ||
          names[i] == "sg_f32_min" || names[i] == "sg_f32_max" ||
          names[i] == "sg_f16_add" || names[i] == "sg_f16_mul" ||
          names[i] == "sg_f16_min" || names[i] == "sg_f16_max" ||
          names[i] == "sg_i8_add" || names[i] == "sg_i16_add" ||
          names[i] == "sg_i8_add_n" || names[i] == "sg_i8_smin_n" ||
          names[i] == "sg_i8_smax_n" ||
          names[i] == "sg_i16_add_n" || names[i] == "sg_i16_smin_n" ||
          names[i] == "sg_i16_smax_n" ||
          names[i] == "sg_i8_imul_n" || names[i] == "sg_i8_umin_n" ||
          names[i] == "sg_i8_umax_n" || names[i] == "sg_i8_band_n" ||
          names[i] == "sg_i8_bor_n" || names[i] == "sg_i8_bxor_n" ||
          names[i] == "sg_i16_imul_n" || names[i] == "sg_i16_umin_n" ||
          names[i] == "sg_i16_umax_n" || names[i] == "sg_i16_band_n" ||
          names[i] == "sg_i16_bor_n" || names[i] == "sg_i16_bxor_n" ||
          names[i] == "sg_i8_bfirst_n" || names[i] == "sg_i8_bcast_n" ||
          names[i] == "sg_i16_bfirst_n" || names[i] == "sg_i16_bcast_n" ||
          names[i] == "sg_i8_rot_n" || names[i] == "sg_i16_rot_n" ||
          names[i] == "sg_i8_shuf_n" || names[i] == "sg_i8_shufxor_n" ||
          names[i] == "sg_i8_shup_n" || names[i] == "sg_i8_shdown_n" ||
          names[i] == "sg_i16_shuf_n" || names[i] == "sg_i16_shufxor_n" ||
          names[i] == "sg_i16_shup_n" || names[i] == "sg_i16_shdown_n" ||
          names[i] == "sg_f32_add_mask" || names[i] == "descarr_vc" ||
          names[i] == "descarr_rt") continue;
      cases++;
      run_vec(names[i], {names[i], "_bad_0"});
    end

    // G1a graphics wave work: vertex/fragment record batches
    // G3a-i runtime-fault arms
    for (int i = 0; i < n_fault; i++) begin
      if (only_skip(fault_names[i])) continue;
      cases++;
      run_vec(fault_names[i], {fault_names[i], "_0"});
    end
    for (int i = 0; i < n_gfx; i++) begin
      if (only_skip(gfx_names[i])) continue;
      cases++;
      run_vec(gfx_names[i], {gfx_names[i], "_1"});
    end

    // 4b-opt: the `spirv-opt -O` build of every .comp shader (no
    // phiflow — it is hand-assembled, no .comp source).  Gates 1+2
    // plus the unopt==opt bit-exact check against the outputs stashed
    // during the base runs above.
    is_opt = 1;
    for (int i = 0; i < n_names; i++) begin
      // no spirv-opt twin for hand-assembled phiflow or the G3a-i
      // corpus (the optimizer inlines calls/folds atomics away)
      // cts_arrlensb has no optimizer twin either (CTS-probe corpus)
      if (names[i] == "phiflow" || names[i] == "fn_call" ||
          names[i] == "atomic_hist" || names[i] == "atomic_cas" ||
          names[i] == "bitops" || names[i] == "packops" ||
          names[i] == "dynvec" || names[i] == "fn_divret" ||
          names[i] == "cts_arrlensb" || names[i] == "nclamp" ||
          names[i] == "cts_wgloop" || names[i] == "cts_mls64" ||
          names[i] == "cts_shared1" || names[i] == "cts_sharedg" ||
          names[i] == "ssbo_sarr" || names[i] == "ssbo_cap" ||
          names[i] == "copylogical" || names[i] == "agg_struct" ||
          names[i] == "cl_arr" || names[i] == "cl_mix" || names[i] == "agg_arr" ||
          names[i] == "agg_local" || names[i] == "agg_ins" ||
          names[i] == "agg_con" || names[i] == "agg_sel" ||
          names[i] == "expect_assume" || names[i] == "isnan_isinf" ||
          names[i] == "s64mem" || names[i] == "f64conv" ||
          names[i] == "texbuf" || names[i] == "texbuf_img" ||
          names[i] == "texbuf_wr" || names[i] == "texbuf_atom" ||
          names[i] == "imgarr" || names[i] == "imgarr_st" || names[i] == "imgarr_smp" || names[i] == "texbuf_arr" || names[i] == "texbuf_arr_st" ||
          names[i] == "sg_f32_add" || names[i] == "sg_f32_mul" ||
          names[i] == "sg_f32_min" || names[i] == "sg_f32_max" ||
          names[i] == "sg_f16_add" || names[i] == "sg_f16_mul" ||
          names[i] == "sg_f16_min" || names[i] == "sg_f16_max" ||
          names[i] == "sg_i8_add" || names[i] == "sg_i16_add" ||
          names[i] == "sg_i8_add_n" || names[i] == "sg_i8_smin_n" ||
          names[i] == "sg_i8_smax_n" ||
          names[i] == "sg_i16_add_n" || names[i] == "sg_i16_smin_n" ||
          names[i] == "sg_i16_smax_n" ||
          names[i] == "sg_i8_imul_n" || names[i] == "sg_i8_umin_n" ||
          names[i] == "sg_i8_umax_n" || names[i] == "sg_i8_band_n" ||
          names[i] == "sg_i8_bor_n" || names[i] == "sg_i8_bxor_n" ||
          names[i] == "sg_i16_imul_n" || names[i] == "sg_i16_umin_n" ||
          names[i] == "sg_i16_umax_n" || names[i] == "sg_i16_band_n" ||
          names[i] == "sg_i16_bor_n" || names[i] == "sg_i16_bxor_n" ||
          names[i] == "sg_i8_bfirst_n" || names[i] == "sg_i8_bcast_n" ||
          names[i] == "sg_i16_bfirst_n" || names[i] == "sg_i16_bcast_n" ||
          names[i] == "sg_i8_rot_n" || names[i] == "sg_i16_rot_n" ||
          names[i] == "sg_i8_shuf_n" || names[i] == "sg_i8_shufxor_n" ||
          names[i] == "sg_i8_shup_n" || names[i] == "sg_i8_shdown_n" ||
          names[i] == "sg_i16_shuf_n" || names[i] == "sg_i16_shufxor_n" ||
          names[i] == "sg_i16_shup_n" || names[i] == "sg_i16_shdown_n" ||
          names[i] == "sg_f32_add_mask" ||
          names[i] == "descarr_vc" || names[i] == "descarr_rt")
        continue;
      for (int s = 1; s <= n_seeds; s++) begin
        if (only_skip(names[i])) continue;
        cases++;
        cur_nidx = i; cur_seed = s;
        run_vec(names[i],
                {names[i], "_opt_", $sformatf("%0d", s)});
      end
    end
    is_opt = 0; cur_nidx = -1; cur_seed = 0;

    // ---- §12.3 3d-d: record-handle resolve negative arms ----------
    // bufcopy_1's records all name {gen:1,slot:1} — drive the stub to
    // dead / stale-generation / tiny-extent; every load then returns
    // zeros (stores dropped) and robust counts them.
    cases++;
    otb_dead = 1'b1;
    run_vec("nul_dead", "bufcopy_1", 1);
    otb_dead = 1'b0;
    cases++;
    otb_gen = 16'd2;                    // slot recycled under the record
    run_vec("nul_gen", "bufcopy_1", 1);
    otb_gen = 16'd1;
    cases++;
    otb_size = 64'd8;                   // off + size > mem.size
    run_vec("nul_oob", "bufcopy_1", 1);
    otb_size = '1;

    checks++;
    if (off_bad) begin
      fails++; $display("FAIL Enable=0 not quiet");
    end

    for (int i = 0; i < 256; i++)
      if (st_hist[i] != 0) $display("HIST st=%0d cyc=%0d", i, st_hist[i]);
    if (fails == 0)
      $display("PASS tb_g6lc_apu_shwave cases=%0d checks=%0d ulp1=%0d ulp2=%0d maxulp=%0d ouw=%0d oum=%0d cycles=%0d",
               cases, checks, ulp1c, ulp2c, maxulp, ou_words,
               ou_mism_t, cyc);
    else begin
      $display("FAILURES=%0d (no PASS)", fails);
      $fatal(1);
    end
    $finish;
  end
endmodule
