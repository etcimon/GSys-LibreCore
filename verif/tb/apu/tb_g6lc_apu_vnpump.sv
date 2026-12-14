// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Unit test of g6lc_apu_vnpump (§6b of
// architecture/uncore/apu-vulkan-engine.md): the Venus ring pump
// exercised through its execbuffer hand-off (xs_*) and ring polling,
// against the real g6lc_apu_objtab with pre-seeded BLOB_SHMEM
// aperture mappings.  The TB models the aperture (apm) and guest
// memory (gmem) arrays, the four blob resources of the transport
// fixture, and checks ring create/poll/head/status/extra/idle,
// ExecuteCommandStreams windows, the reply-window path, and the
// mutation arms:
//   non-power-of-two bufferSize, ring offsets outside the blob,
//   ExecuteCommandStreams window outside the blob, nested
//   ExecuteCommandStreams, unknown command type, truncated
//   execbuffer stream, and ring FATAL/head-stop.
//
// Command vectors are the literal wire encodings produced by
// vn_golden.py's encoder (same model that generates
// ue_sm5_transport.hex); layouts are commented per command.
//
// Blob aperture placement (word bases in the 1 MiB window):
//   RES_RING0 rid 100 -> page 0  (word    0) size  4096
//   RES_REPLY rid 101 -> page 1  (word 1024) size 16384
//   RES_EXEC  rid 103 -> page 5  (word 5120) size  4096
//   RES_RING1 rid 102 -> page 6  (word 6144) size  8192
// Ring geometry: head@0 tail@64 status@128 buffer@192.

// AliveTickLog2=12 (~4096 cycles) exercises the ring ALIVE heartbeat
// inside a unit sim; silicon keeps the module default 20 (~1 ms).
module tb_g6lc_apu_vnpump
  #(parameter int unsigned Rings = 16,
    parameter int unsigned AliveTickLog2 = 12);
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vnfront_pkg::*;

  localparam int unsigned GMW   = 32'h40000;   // 1 MiB guest RAM
  localparam int unsigned APW   = 32'h40000;   // 1 MiB aperture
  localparam logic [63:0] GXBUF = 64'h10000;   // execbuffer in gmem
  localparam int unsigned GXW   = 32'h4000;    // GXBUF as a word index
  localparam int unsigned TMO   = 200000;

  localparam int unsigned R0_BASE = 0;         // ap word bases
  localparam int unsigned RP_BASE = 1024;
  localparam int unsigned EX_BASE = 5120;
  localparam int unsigned R1_BASE = 6144;

  localparam logic [31:0] ST_ALIVE = APU_VNRING_ALIVE;          // 4
  localparam logic [31:0] ST_IDLE  = APU_VNRING_ALIVE |
                                     APU_VNRING_IDLE;           // 5
  localparam logic [31:0] ST_FATAL = APU_VNRING_ALIVE |
                                     APU_VNRING_FATAL;          // 6

  logic clk = 0, rst_ni = 0;
  int unsigned cycles = 0, checks = 0, errors = 0, cases = 0;

  // ---- DUT execbuffer interface ------------------------------------
  logic         xs_v, xs_rdy, xs_done, xs_fault, xs_active;
  apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_d;
  logic [3:0]   xs_n;
  logic [31:0]  xs_off, xs_bytes;
  logic [7:0]   xs_ctx;

  // ---- mp port (dom=0 guest-absolute, dom=1 aperture byte offset) ---
  logic        mp_req, mp_we, mp_dom;
  logic [63:0] mp_addr, mp_wdata;
  logic [7:0]  mp_wstrb;
  logic        mp_rv = 0;
  logic [63:0] mp_rdata = '0;

  // ---- ObjTab (real engine, TB-seeded while the pump is quiet) ------
  logic            ot_v, ot_r;
  apu_objtab_req_t ot_req;
  logic            ot_cv, ot_cr;
  apu_objtab_cpl_t ot_cpl;
  // pump side of the mux
  logic            d_ot_v, d_ot_cr;
  apu_objtab_req_t d_ot_req;
  // seed side
  logic            seeding;
  logic            s_ot_v;
  apu_objtab_req_t s_ot_req;

  // ---- cmdrec / cmdexec / objpay tie-offs (no RECORD/submit in this TB)
  logic            cr_v, cr_cr;
  apu_cmdrec_req_t cr_req;
  logic            cr_pay_v;
  logic [31:0]     cr_pay_d;
  apu_objpay_req_t op_req;
  logic            op_v;
  logic            ex_sv;
  apu_cmdexec_submit_t ex_s;
  logic [15:0]     ex_fclr;

  logic        busy;
  // G3b-i / API-X4: ring-table geometry parameterized -- the
  // directed multi-ring arm needs Rings>=6 (default 16 covers the
  // create_multiple_devices=5 lift; -GRings=N rebuilds sweep it).
  logic [Rings-1:0]       ring_active;
  logic [Rings-1:0][31:0] ring_status;
  logic [Rings-1:0][31:0] ring_head;
  logic [Rings-1:0][APU_VG_AP_WORD_W-1:0] ring_extra;
  // ctx-kill pulse (vgctl CTX_DESTROY)
  logic        ctx_kill_v;
  logic [7:0]  ctx_kill_id;

  g6lc_apu_vnpump #(.Enable(1'b1), .Rings(Rings),
                    .AliveTickLog2(AliveTickLog2),
                    .PerfClassEn(1'b1)) dut (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .xs_valid_i(xs_v), .xs_ready_o(xs_rdy),
    .xs_desc_i(xs_d), .xs_ndesc_i(xs_n), .xs_off_i(xs_off),
    .xs_bytes_i(xs_bytes), .xs_ctx_i(xs_ctx),
    .xs_done_o(xs_done), .xs_fault_o(xs_fault),
    .xs_active_o(xs_active),
    .mp_req_o(mp_req), .mp_we_o(mp_we), .mp_dom_o(mp_dom),
    .mp_addr_o(mp_addr), .mp_wdata_o(mp_wdata),
    .mp_wstrb_o(mp_wstrb),
    .mp_ready_i(1'b1), .mp_rvalid_i(mp_rv), .mp_rdata_i(mp_rdata),
    .mp_err_i(1'b0),
    .ot_req_valid_o(d_ot_v), .ot_req_ready_i(ot_r && !seeding),
    .ot_req_o(d_ot_req),
    .ot_cpl_valid_i(ot_cv && !seeding), .ot_cpl_ready_o(d_ot_cr),
    .ot_cpl_i(ot_cpl),
    .cr_req_valid_o(cr_v), .cr_req_ready_i(1'b1), .cr_req_o(cr_req),
    .cr_cpl_valid_i(1'b0), .cr_cpl_ready_o(cr_cr), .cr_cpl_i('0),
    .cr_pay_valid_o(cr_pay_v), .cr_pay_data_o(cr_pay_d),
    .cr_pay_ready_i(1'b0),
    .op_req_valid_o(op_v), .op_req_ready_i(1'b0), .op_req_o(op_req),
    .op_cpl_valid_i(1'b0), .op_cpl_ready_o(), .op_cpl_i('0),
    // §7b/5a-ii pass-throughs: no shader-module/pipeline or memory
    // commands in this tape, so the backends stay idle.
    .sm_req_o(), .sm_req_pl_o(),
    .sm_gnt_i(1'b1), .sm_cpl_i(1'b0), .sm_cpl_pl_i('0),
    .pg_req_valid_o(), .pg_req_ready_i(1'b0), .pg_req_o(),
    .pg_cpl_valid_i(1'b0), .pg_cpl_ready_o(), .pg_cpl_i('0),
    .ex_submit_valid_o(ex_sv), .ex_submit_ready_i(1'b1),
    .ex_submit_o(ex_s),
    .ex_done_seq_i(16'h0), .ex_fence_signaled_i(16'h0),
    .ex_fence_lost_i(16'h0), .ex_fence_clr_o(ex_fclr),
    .ex_fence_fail_o(),
    .ctx_kill_valid_i(ctx_kill_v), .ctx_kill_id_i(ctx_kill_id),
    .devlost_valid_i(1'b0), .devlost_ctx_i(8'h0),
    .busy_o(busy),
    .ring_active_o(ring_active), .ring_status_o(ring_status),
    .ring_head_o(ring_head), .ring_extra_w_o(ring_extra));

  // Enable=0 fixture: outputs stay quiet
  logic        z_rdy, z_done, z_fault, z_act, z_busy;
  logic        z_mpreq, z_mpwe, z_otv, z_otcr;
  logic        z_crv, z_crcr, z_exsv;
  logic        z_cpayv, z_opv;
  logic        z_smv, z_pgv, z_pgcr;
  apu_sh_sm_req_t   z_smpl;
  apu_vgpages_req_t z_pgreq;
  logic [3:0]       z_ract;
  logic [3:0][31:0] z_rstat, z_rhead;
  g6lc_apu_vnpump #(.Enable(1'b0), .Rings(Rings)) dut_off (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .xs_valid_i(1'b1), .xs_ready_o(z_rdy),
    .xs_desc_i('{default: '0}), .xs_ndesc_i(4'd1), .xs_off_i(32'h0),
    .xs_bytes_i(32'h40), .xs_ctx_i(8'h0),
    .xs_done_o(z_done), .xs_fault_o(z_fault), .xs_active_o(z_act),
    .mp_req_o(z_mpreq), .mp_we_o(z_mpwe), .mp_dom_o(),
    .mp_addr_o(), .mp_wdata_o(), .mp_wstrb_o(),
    .mp_ready_i(1'b1), .mp_rvalid_i(1'b0), .mp_rdata_i(64'h0),
    .mp_err_i(1'b0),
    .ot_req_valid_o(z_otv), .ot_req_ready_i(1'b1), .ot_req_o(),
    .ot_cpl_valid_i(1'b0), .ot_cpl_ready_o(z_otcr), .ot_cpl_i('0),
    .cr_req_valid_o(z_crv), .cr_req_ready_i(1'b1), .cr_req_o(),
    .cr_cpl_valid_i(1'b0), .cr_cpl_ready_o(z_crcr), .cr_cpl_i('0),
    .cr_pay_valid_o(z_cpayv), .cr_pay_data_o(),
    .cr_pay_ready_i(1'b0),
    .op_req_valid_o(z_opv), .op_req_ready_i(1'b0), .op_req_o(),
    .op_cpl_valid_i(1'b0), .op_cpl_ready_o(), .op_cpl_i('0),
    .sm_req_o(z_smv), .sm_req_pl_o(z_smpl),
    .sm_gnt_i(1'b1), .sm_cpl_i(1'b0), .sm_cpl_pl_i('0),
    .pg_req_valid_o(z_pgv), .pg_req_ready_i(1'b0), .pg_req_o(z_pgreq),
    .pg_cpl_valid_i(1'b0), .pg_cpl_ready_o(z_pgcr), .pg_cpl_i('0),
    .ex_submit_valid_o(z_exsv), .ex_submit_ready_i(1'b1),
    .ex_submit_o(),
    .ex_done_seq_i(16'h0), .ex_fence_signaled_i(16'h0),
    .ex_fence_lost_i(16'h0), .ex_fence_clr_o(), .ex_fence_fail_o(),
    .ctx_kill_valid_i(1'b0), .ctx_kill_id_i(8'h0),
    .devlost_valid_i(1'b0), .devlost_ctx_i(8'h0),
    .busy_o(z_busy),
    .ring_active_o(z_ract), .ring_status_o(z_rstat),
    .ring_head_o(z_rhead), .ring_extra_w_o());

  // ---- objmem plumbing (ObjTab-V DRAM backing) --------------------
  localparam int unsigned ObjEntries = 256;
  localparam int unsigned PayMemB    = 64 * 1024;
  logic         omt_v, omt_r, omt_rv;
  apu_omt_req_t omt_req;
  apu_omt_rsp_t omt_rsp;
  logic         ompr_r, ompr_rv;
  apu_omp_rsp_t ompr_rsp;
  logic         mmp_v, mmp_r, mmp_rv;
  apu_mp_req_t  mmp_req;
  apu_mp_rsp_t  mmp_rsp;

  g6lc_apu_objtab #(.Enable(1'b1), .ObjEntries(ObjEntries)) i_tab (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .req_valid_i(ot_v), .req_ready_o(ot_r), .req_i(ot_req),
    .cpl_valid_o(ot_cv), .cpl_ready_i(ot_cr), .cpl_o(ot_cpl),
    .live_o(),
    .omt_req_valid_o(omt_v), .omt_req_ready_i(omt_r),
    .omt_req_o(omt_req),
    .omt_rsp_valid_i(omt_rv), .omt_rsp_i(omt_rsp));

  g6lc_apu_objmem #(.Enable(1'b1), .ObjEntries(ObjEntries),
                    .PayMemBytes(PayMemB),
                    .DirCacheSets(16), .EntCacheLines(8),
                    .PayCacheLines(4)) i_omm (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .omt_req_valid_i(omt_v), .omt_req_ready_o(omt_r),
    .omt_req_i(omt_req),
    .omt_rsp_valid_o(omt_rv), .omt_rsp_o(omt_rsp),
    .omp_req_valid_i(1'b0), .omp_req_ready_o(ompr_r),
    .omp_req_i(apu_omp_req_t'(0)),
    .omp_rsp_valid_o(ompr_rv), .omp_rsp_o(ompr_rsp),
    .mp_req_valid_o(mmp_v), .mp_req_ready_i(mmp_r),
    .mp_req_o(mmp_req),
    .mp_rsp_valid_i(mmp_rv), .mp_rsp_i(mmp_rsp));

  // objmem's own aperture responder over the static carve window
  tb_apu_mp_mem #(.N(1), .GMW(1), .APW(0),
                  .PWB(32'(APU_OBJMEM_OFF >> 2)),
                  .PPW(32'((apu_objmem_pay_off(ObjEntries) +
                            64'(PayMemB) - APU_OBJMEM_OFF) >> 2) +
                        64))
      i_omem (
    .clk_i(clk), .rst_ni(rst_ni),
    .req_valid_i(mmp_v), .req_ready_o(mmp_r), .req_i('{mmp_req}),
    .rsp_valid_o(mmp_rv), .rsp_o('{mmp_rsp}));

  assign ot_v   = seeding ? s_ot_v   : d_ot_v;
  assign ot_req = seeding ? s_ot_req : d_ot_req;
  assign ot_cr  = seeding ? 1'b1     : d_ot_cr;

  // sticky capture: cpl_valid and xs_done are single-cycle pulses that
  // post-edge task polling can miss
  int unsigned      s_seen = 0;
  apu_objtab_cpl_t  s_cpl;
  always @(posedge clk) if (seeding && ot_cv) begin
    s_seen++; s_cpl <= ot_cpl;
  end
  int unsigned xs_seen = 0;
  always @(posedge clk) if (xs_done) xs_seen++;
  // §12.3 E observability: aperture reads issued (ring tail polls are
  // the dominant source while the pump sits idle-but-live)
  int unsigned ap_rd = 0;
  always @(posedge clk) if (mp_req && !mp_we && mp_dom) ap_rd++;
  // aperture writes — a dead ctx must never issue one (T18)
  int unsigned ap_wr = 0;
  always @(posedge clk) if (mp_req && mp_we && mp_dom) ap_wr++;
  // accept counters sampled at the same posedge the engines use
  int unsigned ot_acc = 0, xs_acc = 0;
  always @(posedge clk) if (ot_v && ot_r) ot_acc++;
  always @(posedge clk) if (xs_v && xs_rdy) xs_acc++;

  // ---- mp memory model (ready=1, rvalid next cycle; dom selects the
  // aperture or guest array; rdata is the aligned 64-bit beat, wstrb
  // is beat-positioned) -------------------------------------------------
  logic [31:0] gmem [GMW];
  logic [31:0] apm  [APW];
  function automatic logic [31:0] mp_word(input logic [63:0] a,
                                          input int unsigned w);
    int unsigned idx = 32'((a >> 3) * 2) + w;
    if (mp_dom && idx >= APW)
      $fatal(1, "aperture word %d past dense model (%d)", idx, APW);
    return mp_dom ? apm[idx] : gmem[idx];
  endfunction
  always @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) begin
      mp_rv <= 1'b0; mp_rdata <= '0;
    end else begin
      mp_rv <= 1'b0;
      if (mp_req && !mp_we)
        begin mp_rv <= 1'b1;
          mp_rdata <= {mp_word(mp_addr, 1), mp_word(mp_addr, 0)}; end
      else if (mp_req && mp_we) begin
        mp_rv <= 1'b1;
        for (int b = 0; b < 8; b++)
          if (mp_wstrb[b]) begin
            if (mp_dom) begin
              automatic int unsigned idx =
                  32'((mp_addr >> 3) * 2) + (b >= 4 ? 1 : 0);
              if (idx >= APW)
                $fatal(1, "aperture write word %d past dense model", idx);
              apm[idx][b[1:0] * 8 +: 8] <= mp_wdata[b * 8 +: 8];
            end
            else
              gmem[32'((mp_addr >> 3) * 2) + (b >= 4 ? 1 : 0)]
                  [b[1:0] * 8 +: 8] <= mp_wdata[b * 8 +: 8];
          end
      end
    end
  end

  always #5 clk = ~clk;
  always @(posedge clk) cycles++;

  task automatic check(input bit ok, input string msg);
    checks++;
    if (!ok) begin
      errors++;
      $display("FAIL %s (t=%0d)", msg, cycles);
      if (errors > 60) $fatal(1, "too many errors");
    end
  endtask

  // ---- ObjTab seed ops (driven while `seeding`) ----------------------
  task automatic ot_op(input apu_objtab_req_t r,
                       output apu_objtab_status_e st);
    int unsigned s0 = s_seen;
    int unsigned a0 = ot_acc;
    @(negedge clk);
    s_ot_req = r; s_ot_v = 1'b1;
    // hold valid until the posedge where valid&&ready are both
    // sampled high (the accept); then deassert at the next negedge
    // so the engine sees one request exactly once
    begin int unsigned tt = 0;
      while (ot_acc == a0 && tt < TMO) begin @(posedge clk); tt++; end
    end
    @(negedge clk);
    s_ot_v = 1'b0;
    begin int unsigned tt = 0;
      while (s_seen == s0 && tt < TMO) begin @(posedge clk); tt++; end
    end
    st = s_cpl.status;
    @(posedge clk);
  endtask

  task automatic seed_blob(input logic [31:0] rid,
                           input int unsigned page,
                           input logic [63:0] size);
    apu_objtab_status_e st;
    ot_op('{op: APU_OBJTAB_OP_ALLOC, id: APU_VG_ID_TAG | 64'(rid),
           kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), parent_id: 64'h0,
           ctx: 8'd4, default: '0}, st);
    check(st == APU_OBJTAB_OK, "seed blob ALLOC");
    ot_op('{op: APU_OBJTAB_OP_SETBIND, id: APU_VG_ID_TAG | 64'(rid),
           kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
           mem_id: APU_VG_ID_TAG | 64'(rid),
           offset: APU_VG_SHM_BASE + 64'(page) * 64'd4096, size: size,
           default: '0}, st);
    check(st == APU_OBJTAB_OK, "seed blob SETBIND");
  endtask

  // ---- execbuffer driver --------------------------------------------
  // payload = command words, staged at GXBUF + 32 (a fake 32-byte
  // virtio execbuffer header, mirroring vgctl's xs_off=32)
  task automatic xs_go(input logic [31:0] words [$],
                       input bit exp_fault, input string tag);
    xs_goc(words, 8'd4, exp_fault, tag);
  endtask

  // ctx-parameterized variant (T18 runs a second context)
  task automatic xs_goc(input logic [31:0] words [$],
                        input logic [7:0] ctx,
                        input bit exp_fault, input string tag);
    int unsigned t;
    cases++;
    for (int i = 0; i < 8; i++) gmem[GXW + i] = 32'h0;
    for (int i = 0; i < words.size(); i++)
      gmem[GXW + 8 + i] = words[i];
    xs_d[0] = '{addr: GXBUF, len: 32'(32 + words.size() * 4),
                write: 1'b0, default: '0};
    xs_d[1] = '0; xs_d[2] = '0; xs_d[3] = '0;
    xs_n = 4'd1; xs_off = 32'd32;
    xs_bytes = 32'(words.size() * 4); xs_ctx = ctx;
    begin int unsigned s0 = xs_seen;
      int unsigned a0 = xs_acc;
      @(negedge clk);
      xs_v = 1'b1;
      t = 0;
      while (xs_acc == a0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": no idle cycle for accept"});
      @(negedge clk);
      xs_v = 1'b0;
      t = 0;
      while (xs_seen == s0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": xs_done timeout"});
      check(xs_fault == exp_fault, {tag, ": xs_fault"});
      t = 0;
      while (!xs_rdy && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": never returned to idle"});
    end
  endtask

  // truncated variant: xs_bytes shorter than the staged payload
  task automatic xs_go_trunc(input logic [31:0] words [$],
                             input int unsigned nbytes,
                             input string tag);
    int unsigned t;
    cases++;
    for (int i = 0; i < 8; i++) gmem[GXW + i] = 32'h0;
    for (int i = 0; i < words.size(); i++)
      gmem[GXW + 8 + i] = words[i];
    xs_d[0] = '{addr: GXBUF, len: 32'(32 + words.size() * 4),
                write: 1'b0, default: '0};
    xs_d[1] = '0; xs_d[2] = '0; xs_d[3] = '0;
    xs_n = 4'd1; xs_off = 32'd32;
    xs_bytes = 32'(nbytes); xs_ctx = 8'd4;
    begin int unsigned s0 = xs_seen;
      int unsigned a0 = xs_acc;
      @(negedge clk);
      xs_v = 1'b1;
      t = 0;
      while (xs_acc == a0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": no idle cycle for accept"});
      @(negedge clk);
      xs_v = 1'b0;
      t = 0;
      while (xs_seen == s0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": xs_done timeout"});
      t = 0;
      while (!xs_rdy && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, {tag, ": never returned to idle"});
    end
  endtask

  // ---- ring helpers ---------------------------------------------------
  // write command bytes into a ring buffer at its current head (with
  // wrap), then publish tail
  task automatic ring_put(input int unsigned buf_w,
                          input int unsigned head_bytes,
                          input logic [31:0] words [$],
                          input int unsigned tail_w,
                          input int unsigned new_tail);
    for (int i = 0; i < words.size(); i++)
      apm[buf_w + ((head_bytes + i * 4) & 2047) / 4] = words[i];
    apm[tail_w] = 32'(new_tail);
  endtask

  task automatic wait_ap(input int unsigned addr,
                         input logic [31:0] exp, input string tag);
    int unsigned t = 0;
    cases++;
    while (apm[addr] !== exp && t < TMO) begin @(posedge clk); t++; end
    check(t < TMO, {tag, ": wait timeout"});
    if (t < TMO)
      check(apm[addr] == exp, {tag, ": value"});
  endtask

  // ---- generated command vectors -------------------------------------
  // CRING0: vkCreateRingMESA ring=0x100 res=100 size=2240 idleTo=300
  //   head@0 tail@64 status@128 buf@192 bufSize=2048 extra@0 sz=0
  localparam logic [31:0] CRING0 [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000100, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000064, 32'h00000000,
    32'h00000000, 32'h000008c0, 32'h00000000, 32'h0000012c,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00000080, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h00000800, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000};
  // CRING1: ring=0x400 res=102 size=2256 idleTo=4 extra@2240 sz=16
  localparam logic [31:0] CRING1 [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000066, 32'h00000000,
    32'h00000000, 32'h000008d0, 32'h00000000, 32'h00000004,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00000080, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h00000800, 32'h00000000, 32'h000008c0,
    32'h00000000, 32'h00000010, 32'h00000000};
  // CRING_REUSE: ring=0x200 res=100 -- same window as CRING0 (shmem
  // reuse after process teardown without vkDestroyRingMESA)
  localparam logic [31:0] CRING_REUSE [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000200, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000064, 32'h00000000,
    32'h00000000, 32'h000008c0, 32'h00000000, 32'h0000012c,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00000080, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h00000800, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000};
  // CRING_X4: ring=0x200 res=102 — same handle as the ctx5 CRING_REUSE
  //   ring but issued under ctx 4 into a different window: Venus ring
  //   handles are per-context, so this must coexist with ctx5's 0x200
  localparam logic [31:0] CRING_X4 [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000200, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000066, 32'h00000000,
    32'h00000000, 32'h000008d0, 32'h00000000, 32'h00000004,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00000080, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h00000800, 32'h00000000, 32'h000008c0,
    32'h00000000, 32'h00000010, 32'h00000000};
  // DESTROY2 ring=0x200 — the colliding handle
  localparam logic [31:0] DESTROY2 [4] = '{
    32'h000000bd, 32'h00000000, 32'h00000200, 32'h00000000};
  // WAITR2 ring=0x200 seq=24 — colliding-handle seqno wait
  localparam logic [31:0] WAITR2 [6] = '{
    32'h000000fd, 32'h00000000, 32'h00000200, 32'h00000000,
    32'h00000018, 32'h00000000};
  // WAITR_HI ring=0x200 seq=136 — wait parked ahead of the ring head
  localparam logic [31:0] WAITR_HI [6] = '{
    32'h000000fd, 32'h00000000, 32'h00000200, 32'h00000000,
    32'h00000088, 32'h00000000};
  // EXEC24: stream {res=103, off=0, size=24} — inner is one SUBVQ7
  localparam logic [31:0] EXEC24 [18] = '{
    32'h000000b4, 32'h00000000, 32'h00000001, 32'h00000001,
    32'h00000000, 32'h00000067, 32'h00000000, 32'h00000000,
    32'h00000018, 32'h00000000, 32'h00000001, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000};
  // WAITR_B ring=0x400 seq=8 — cross-ring seqno wait
  localparam logic [31:0] WAITR_B [6] = '{
    32'h000000fd, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000008, 32'h00000000};
  // WAITR_FAR ring=0x400 seq=0x1000 — never satisfiable while parked
  localparam logic [31:0] WAITR_FAR [6] = '{
    32'h000000fd, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00001000, 32'h00000000};
  // WAITVQ11 seq=11 / SUBVQ11 ring=0x100 seq=11
  localparam logic [31:0] WAITVQ11 [4] = '{
    32'h000000fc, 32'h00000000, 32'h0000000b, 32'h00000000};
  localparam logic [31:0] SUBVQ11 [6] = '{
    32'h000000fb, 32'h00000000, 32'h00000100, 32'h00000000,
    32'h0000000b, 32'h00000000};
  // CRING_BADSZ: bufferSize=2000 (not a power of two)
  localparam logic [31:0] CRING_BADSZ [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000200, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000064, 32'h00000000,
    32'h00000000, 32'h000008c0, 32'h00000000, 32'h0000012c,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00000080, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h000007d0, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000};
  // CRING_BADOFF: statusOffset=5000 outside the ring window
  localparam logic [31:0] CRING_BADOFF [35] = '{
    32'h000000bc, 32'h00000000, 32'h00000300, 32'h00000000,
    32'h00000001, 32'h00000000, 32'h3ba0a600, 32'h00000001,
    32'h00000000, 32'h3ba0a606, 32'h00000000, 32'h00000000,
    32'h000003e8, 32'h00000000, 32'h00000064, 32'h00000000,
    32'h00000000, 32'h000008c0, 32'h00000000, 32'h0000012c,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000040,
    32'h00000000, 32'h00001388, 32'h00000000, 32'h000000c0,
    32'h00000000, 32'h00000800, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000};
  // WREXTRA ring=0x400 off=0 val=0xdeadbeef
  localparam logic [31:0] WREXTRA [7] = '{
    32'h000000bf, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000000, 32'h00000000, 32'hdeadbeef};
  // SUBVQ7 ring=0x100 seq=7 ; WAITVQ7 seq=7
  localparam logic [31:0] SUBVQ7 [6] = '{
    32'h000000fb, 32'h00000000, 32'h00000100, 32'h00000000,
    32'h00000007, 32'h00000000};
  localparam logic [31:0] WAITVQ7 [4] = '{
    32'h000000fc, 32'h00000000, 32'h00000007, 32'h00000000};
  // SETREPLY resourceId=101 off=0 size=16384
  localparam logic [31:0] SETREPLY [9] = '{
    32'h000000b2, 32'h00000000, 32'h00000001, 32'h00000000,
    32'h00000065, 32'h00000000, 32'h00000000, 32'h00004000,
    32'h00000000};
  // EXEC32: stream {res=103, off=0, size=32}, reply pos 0
  localparam logic [31:0] EXEC32 [18] = '{
    32'h000000b4, 32'h00000000, 32'h00000001, 32'h00000001,
    32'h00000000, 32'h00000067, 32'h00000000, 32'h00000000,
    32'h00000020, 32'h00000000, 32'h00000001, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000};
  // EXECBAD: stream {res=103, off=4080, size=64} > blob size
  localparam logic [31:0] EXECBAD [18] = '{
    32'h000000b4, 32'h00000000, 32'h00000001, 32'h00000001,
    32'h00000000, 32'h00000067, 32'h00000ff0, 32'h00000000,
    32'h00000040, 32'h00000000, 32'h00000001, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000};
  // EXECNEST: stream {res=103, off=0, size=72} -> inner is EXEC32
  localparam logic [31:0] EXECNEST [18] = '{
    32'h000000b4, 32'h00000000, 32'h00000001, 32'h00000001,
    32'h00000000, 32'h00000067, 32'h00000000, 32'h00000000,
    32'h00000048, 32'h00000000, 32'h00000001, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000,
    32'h00000000, 32'h00000000};
  // GBMR: vkGetBufferMemoryRequirements device=0x1000 buffer=0x2000
  //   (both bogus -> error reply through the front/reply path)
  localparam logic [31:0] GBMR [8] = '{
    32'h0000001e, 32'h00000001, 32'h00001000, 32'h00000000,
    32'h00002000, 32'h00000000, 32'h00000001, 32'h00000000};
  // DESTROY0/DESTROY1 ring=0x100/0x400; NOTIFY1; WAITR1 seq=28
  localparam logic [31:0] DESTROY0 [4] = '{
    32'h000000bd, 32'h00000000, 32'h00000100, 32'h00000000};
  localparam logic [31:0] DESTROY1 [4] = '{
    32'h000000bd, 32'h00000000, 32'h00000400, 32'h00000000};
  localparam logic [31:0] NOTIFY1 [6] = '{
    32'h000000be, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000000, 32'h00000000};
  // NOTIFY0 ring=0x100 (for the T16 backoff-liveness push)
  localparam logic [31:0] NOTIFY0 [6] = '{
    32'h000000be, 32'h00000000, 32'h00000100, 32'h00000000,
    32'h00000000, 32'h00000000};
  localparam logic [31:0] WAITR1 [6] = '{
    32'h000000fd, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h0000001c, 32'h00000000};
  // BADCMD: unknown command type (decode fault)
  localparam logic [31:0] BADCMD [4] = '{
    32'h0000dead, 32'h00000000, 32'h00000000, 32'h00000000};
  // SEMIMP: vkImportSemaphoreResourceMESA sem=0x5000 -> resourceId=100
  //   (RES_RING0 blob); sem u64 + rid u32 close the record
  localparam logic [31:0] SEMIMP [12] = '{
    32'h000000f6, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00000001, 32'h00000000, 32'h3ba0a604, 32'h00000000,
    32'h00000000, 32'h00005000, 32'h00000000, 32'h00000064};
  // SEMWAIT: vkWaitSemaphoreResourceMESA sem=0x5000 (words 4-5)
  localparam logic [31:0] SEMWAIT [6] = '{
    32'h000000f5, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00005000, 32'h00000000};
  // SEMWAIT_UNK: wait on sem=0x6000 (never imported -> fault)
  localparam logic [31:0] SEMWAIT_UNK [6] = '{
    32'h000000f5, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00006000, 32'h00000000};
  // SEMIMP_NULL: import sem=0 -> fault; SEMIMP_BADRID: rid=999 unmapped
  localparam logic [31:0] SEMIMP_NULL [12] = '{
    32'h000000f6, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00000001, 32'h00000000, 32'h3ba0a604, 32'h00000000,
    32'h00000000, 32'h00000000, 32'h00000000, 32'h00000064};
  localparam logic [31:0] SEMIMP_BADRID [12] = '{
    32'h000000f6, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00000001, 32'h00000000, 32'h3ba0a604, 32'h00000000,
    32'h00000000, 32'h00005000, 32'h00000000, 32'h000003e7};
  // SEMIMP0: vkImportSemaphoreResourceMESA sem=0x5001 -> resourceId=0
  //   (signaled sync-fd payload sentinel — no blob lookup); SEMWAIT0
  //   waits on 0x5001 and must complete immediately (no rings on rid 0)
  localparam logic [31:0] SEMIMP0 [12] = '{
    32'h000000f6, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00000001, 32'h00000000, 32'h3ba0a604, 32'h00000000,
    32'h00000000, 32'h00005001, 32'h00000000, 32'h00000000};
  localparam logic [31:0] SEMWAIT0 [6] = '{
    32'h000000f5, 32'h00000000, 32'h20001002, 32'h00004000,
    32'h00005001, 32'h00000000};
  // WAITVQ64 seq=0x40 / SUBVQ64 seq=0x40 — park ringA on an
  // unsubmitted vqueue seqno (its cached tail stays ahead of head
  // while parked), then supply it from ringB's stream
  localparam logic [31:0] WAITVQ64 [4] = '{
    32'h000000fc, 32'h00000000, 32'h00000040, 32'h00000000};
  localparam logic [31:0] SUBVQ64 [6] = '{
    32'h000000fb, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000040, 32'h00000000};
  // WAITVQ128 seq=0x80 / SUBVQ128 seq=0x80 — second park/drain round
  // for the device-only semaphore wait (vq_seqno_q is already 0x40)
  localparam logic [31:0] WAITVQ128 [4] = '{
    32'h000000fc, 32'h00000000, 32'h00000080, 32'h00000000};
  localparam logic [31:0] SUBVQ128 [6] = '{
    32'h000000fb, 32'h00000000, 32'h00000400, 32'h00000000,
    32'h00000080, 32'h00000000};

  logic [31:0] wq [$];

  initial begin
`ifndef SYNTHESIS
    $dumpfile("/tmp/vnpump.vcd");
    $dumpvars(3, tb_g6lc_apu_vnpump);
`endif
    xs_v = 0; xs_d = '{default: '0}; xs_n = '0;
    xs_off = '0; xs_bytes = '0; xs_ctx = '0;
    ctx_kill_v = 1'b0; ctx_kill_id = '0;
    seeding = 1'b0; s_ot_v = 1'b0; s_ot_req = '0;
    repeat (8) @(posedge clk);
    rst_ni = 1;
    repeat (4) @(posedge clk);

    // ---- Enable=0 fixture stays quiet --------------------------------
    cases++;
    repeat (4) @(posedge clk);
    check(!z_rdy && !z_done && !z_fault && !z_busy && !z_mpreq &&
          !z_mpwe && !z_otv && !z_crv && !z_exsv &&
          !z_cpayv && !z_opv && !z_smv &&
          !z_pgv && !z_pgcr && z_smpl == '0 &&
          z_pgreq == '0,
          "Enable=0 quiet");

    // ---- seed the four fixture blobs ----------------------------------
    seeding = 1'b1;
    seed_blob(32'd100, 0, 64'd4096);     // RES_RING0
    seed_blob(32'd101, 1, 64'd16384);    // RES_REPLY
    seed_blob(32'd103, 5, 64'd4096);     // RES_EXEC
    seed_blob(32'd102, 6, 64'd8192);     // RES_RING1
    seeding = 1'b0;
    repeat (4) @(posedge clk);

    // ---- T1: execbuf vkCreateRingMESA ring0 ---------------------------
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING0[i]);
    xs_go(wq, 1'b0, "T1 create ring0");
    cases++;
    check(ring_active[0] == 1'b1, "T1 ring0 active");
    check(ring_status[0] == ST_ALIVE, "T1 ring0 status ALIVE");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T1 status word stored");
    check(ring_head[0] == 32'h0, "T1 head 0");

    // ---- T2: non-power-of-two bufferSize ------------------------------
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING_BADSZ[i]);
    xs_go(wq, 1'b1, "T2 bufferSize not pow2");
    cases++;
    check(ring_active[1] == 1'b0, "T2 no ring created");

    // ---- T3: ring offsets outside the blob -----------------------------
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING_BADOFF[i]);
    xs_go(wq, 1'b1, "T3 statusOffset outside window");
    check(ring_active[1] == 1'b0, "T3 no ring created");

    // ---- T4: truncated execbuffer stream -------------------------------
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING0[i]);
    xs_go_trunc(wq, 16, "T4 truncated stream");
    cases++;
    check(xs_fault == 1'b1, "T4 fault on truncated stream");

    // ---- T5: unknown command type --------------------------------------
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(BADCMD[i]);
    xs_go(wq, 1'b1, "T5 unknown type");

    // ---- T6: ring0 stream [SubmitVirtqueueSeqno + WaitVirtqueueSeqno] --
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SUBVQ7[i]);
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ7[i]);
    ring_put(R0_BASE + 48, 0, wq, R0_BASE + 16, 40);
    wait_ap(R0_BASE, 32'd40, "T6 ring0 head=40");
    cases++;
    check(ring_head[0] == 32'd40, "T6 ring_head_o");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T6 status stays ALIVE");

    // ---- T8: execbuf vkCreateRingMESA ring1 (extra + short idle) -------
    // created while ring0 still occupies slot 0 -> ring1 lands in slot 1
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING1[i]);
    xs_go(wq, 1'b0, "T8 create ring1");
    cases++;
    check(ring_active[1] == 1'b1, "T8 ring1 active");
    check(apm[R1_BASE + 32] == ST_ALIVE, "T8 status stored");

    // ---- T7: execbuf vkDestroyRingMESA ring0 ---------------------------
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(DESTROY0[i]);
    xs_go(wq, 1'b0, "T7 destroy ring0");
    cases++;
    check(ring_active[0] == 1'b0, "T7 ring0 dead");
    check(ring_active[1] == 1'b1, "T7 ring1 survives");

    // ---- T9: ring1 stream [WriteRingExtra] ------------------------------
    wq = {};
    for (int i = 0; i < 7; i++) wq.push_back(WREXTRA[i]);
    ring_put(R1_BASE + 48, 0, wq, R1_BASE + 16, 28);
    wait_ap(R1_BASE, 32'd28, "T9 ring1 head=28");
    cases++;
    check(apm[R1_BASE + 560] == 32'hdeadbeef, "T9 extra word");
    check(ring_extra[1] == APU_VG_AP_WORD_W'(R1_BASE + 560), "T9 extra_w");

    // ---- T10: idle timeout publishes IDLE, NotifyRing clears -----------
    wait_ap(R1_BASE + 32, ST_IDLE, "T10 IDLE published");
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(NOTIFY1[i]);
    xs_go(wq, 1'b0, "T10 NotifyRing");
    wait_ap(R1_BASE + 32, ST_ALIVE, "T10 IDLE cleared");

    // ---- T11: ExecuteCommandStreams window outside the blob ------------
    wq = {};
    for (int i = 0; i < 18; i++) wq.push_back(EXECBAD[i]);
    xs_go(wq, 1'b1, "T11 exec window outside blob");

    // ---- T12: nested ExecuteCommandStreams ------------------------------
    // exec blob contains EXEC32 (a complete ExecuteCommandStreams)
    for (int i = 0; i < 18; i++) apm[EX_BASE + i] = EXEC32[i];
    wq = {};
    for (int i = 0; i < 18; i++) wq.push_back(EXECNEST[i]);
    xs_go(wq, 1'b1, "T12 nested exec");

    // ---- T13: reply path: SetReply + exec window [GBMR] ------------------
    // inner stream: one vkGetBufferMemoryRequirements (8 words = 32 B)
    // on bogus handles -> front replies {type=0x1e, result!=0} into
    // the RES_REPLY window at aperture word RP_BASE.
    for (int i = 0; i < 8; i++) apm[EX_BASE + i] = GBMR[i];
    wq = {};
    for (int i = 0; i < 9; i++) wq.push_back(SETREPLY[i]);
    for (int i = 0; i < 18; i++) wq.push_back(EXEC32[i]);
    xs_go(wq, 1'b0, "T13 setreply+exec");
    cases++;
    // model error reply for this command: {0x1e, 1, 0, 0x20400000,0,0,0,0}
    check(apm[RP_BASE] == 32'h0000001e, "T13 reply type word");
    check(apm[RP_BASE + 1] == 32'h00000001, "T13 reply prefix lo");
    check(apm[RP_BASE + 2] == 32'h00000000, "T13 reply prefix hi");

    // ---- T14: ring1 FATAL on unknown command, head stops -----------------
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(BADCMD[i]);
    ring_put(R1_BASE + 48, 28, wq, R1_BASE + 16, 44);
    wait_ap(R1_BASE + 32, ST_FATAL, "T14 ring1 FATAL");
    cases++;
    check(apm[R1_BASE] == 32'd28, "T14 head frozen at 28");
    check(ring_active[1] == 1'b0, "T14 ring1 not active");
    check(ring_status[1] == ST_FATAL, "T14 status FATAL");
    // further ring1 writes are never consumed
    ring_put(R1_BASE + 48, 28, wq, R1_BASE + 16, 60);
    repeat (400) @(posedge clk);
    check(apm[R1_BASE] == 32'd28, "T14 no advance after fatal");

    // ---- T15: destroy the fatal ring via execbuf -------------------------
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(DESTROY1[i]);
    xs_go(wq, 1'b0, "T15 destroy fatal ring1");
    cases++;
    // DestroyRing clears the live bit; fatal/idle bits remain as observed
    check(ring_status[1][2] == 1'b0, "T15 ring1 cleared");

    // ---- T16: §12.3 E poll backoff -------------------------------------
    // fresh live ring; let the exponential gap saturate, then count
    // aperture reads over a fixed idle-but-live window.  Unpaced the
    // pump would issue one tail read every ~3 cycles; the backoff
    // (1..256, doubling) must cut that by far more than 8x
    // a real guest initialises the ring buffer it hands to
    // vkCreateRingMESA (head=tail=0); the old ring0 left tail=40 in
    // the aperture, so recreate on the same window must clear it or
    // the first poll would legitimately consume 40 stale bytes
    apm[R0_BASE]      = 32'd0;   // head
    apm[R0_BASE + 16] = 32'd0;   // tail
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING0[i]);
    xs_go(wq, 1'b0, "T16 re-create ring0");
    check(ring_active[0] == 1'b1, "T16 ring0 active");
    begin
      automatic int unsigned rd0;
      automatic int unsigned rd_win = 4096;
      repeat (2048) @(posedge clk);     // gap saturates well before this
      rd0 = ap_rd;
      repeat (rd_win) @(posedge clk);
      cases++;
      // unpaced: ~rd_win/3 reads; paced: ~rd_win/260 + ramp -> bound
      // rd_win/16 is comfortably >8x fewer and far above the real value
      $display("T16 idle-but-live aperture reads=%0d over %0d cycles",
               ap_rd - rd0, rd_win);
      check(ap_rd - rd0 <= rd_win / 16,
            "T16 poll reads collapse >8x with backoff");
      // liveness: work pushed mid-backoff is still consumed within a
      // bounded latency (one NotifyRing command = 24 bytes)
      wq = {};
      for (int i = 0; i < 6; i++) wq.push_back(NOTIFY0[i]);
      ring_put(R0_BASE + 48, 0, wq, R0_BASE + 16, 24);
      wait_ap(R0_BASE, 32'd24, "T16 head catches new work");
    end

    // ---- T17: same-window CreateRing retires the stale slot -----------
    // guest process teardown frees a ring's shmem without
    // vkDestroyRingMESA; the aperture window is reused by the next
    // vkCreateRingMESA.  The stale slot must be retired silently (no
    // head/status writes) or its mis-framed stream would FATAL-poison
    // the new owner's control block (stock-guest vkimage failure).
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING_REUSE[i]);
    xs_go(wq, 1'b0, "T17 create ring same window");
    cases++;
    check(ring_active[0] == 1'b0, "T17 stale ring0 retired");
    check(ring_active[1] == 1'b1, "T17 new ring active in slot 1");
    // the new owner consumes its own stream from seqno 0; the retired
    // slot must never publish a head or FATAL into the shared control
    apm[R0_BASE]      = 32'd0;   // head  (guest re-inits on create)
    apm[R0_BASE + 16] = 32'd0;   // tail
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SUBVQ7[i]);
    ring_put(R0_BASE + 48, 0, wq, R0_BASE + 16, 24);
    wait_ap(R0_BASE, 32'd24, "T17 new ring head advances");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T17 status stays ALIVE");
    check(ring_status[1] == ST_ALIVE, "T17 new ring status");

    // ---- T18: CTX_DESTROY kill retires a live ring mid-stream (5b-r2) --
    // The T17 ring (slot 1, ctx 4, R0 window) is fed a long stream so
    // it is in-flight with pending head publishes when ctx_kill_v
    // pulses: the slot must die with NO status write and the demoted
    // stream must never publish head or FATAL/IDLE into the window —
    // which a different context's memory blob may already own.
    wq = {};
    for (int c = 0; c < 60; c++)
      for (int i = 0; i < 6; i++) wq.push_back(SUBVQ7[i]);
    ring_put(R0_BASE + 48, 24, wq, R0_BASE + 16, 24 + 1440);
    wait_ap(R0_BASE, 32'd48, "T18 stream in-flight");
    begin
      automatic int unsigned wr0;
      automatic logic [31:0] head0, stat0;
      @(negedge clk);
      ctx_kill_id = 8'd4; ctx_kill_v = 1'b1;
      @(negedge clk);
      ctx_kill_v = 1'b0;
      // let any head/status write that was already in flight when the
      // pulse landed drain before the baselines are captured
      repeat (32) @(posedge clk);
      cases++;
      check(ring_active[1] == 1'b0, "T18 ctx kill retires ring slot");
      head0 = apm[R0_BASE];
      stat0 = apm[R0_BASE + 32];
      wr0 = ap_wr;
      // ~1400 B of demoted stream still drains: plenty of cycles for a
      // stale head publish or FATAL/IDLE write to leak if it could
      repeat (2000) @(posedge clk);
      cases++;
      check(ap_wr == wr0, "T18 dead ctx issued no aperture write");
      check(apm[R0_BASE] == head0, "T18 head frozen");
      check(apm[R0_BASE + 32] == stat0, "T18 status untouched");
    end
    // ctx 5 claims the same window and runs bit-exactly
    apm[R0_BASE]      = 32'd0;   // guest re-inits the control block
    apm[R0_BASE + 16] = 32'd0;
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING_REUSE[i]);
    xs_goc(wq, 8'd5, 1'b0, "T18 create ring ctx5 same window");
    cases++;
    check(ring_active[0] == 1'b1, "T18 new ring active");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T18 new ring ALIVE");
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SUBVQ7[i]);
    ring_put(R0_BASE + 48, 0, wq, R0_BASE + 16, 24);
    wait_ap(R0_BASE, 32'd24, "T18 ctx5 head advances");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T18 status stays ALIVE");

    // ---- T19: cross-context handle collision (§12.3 ring fix) --------
    // Slot 0 holds ctx5's ring handle=0x200.  Ring handles are
    // per-context (Mesa's per-process ring counter), so ctx4 records
    // addressing 0x200 must never touch ctx5's ring — the guest-wedge
    // tombstone where one process's teardown killed the next one's ring.
    // ctx4 destroys a handle it does not own: must fault (miss), and
    // ctx5's ring must survive
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(DESTROY2[i]);
    xs_goc(wq, 8'd4, 1'b1, "T19 foreign destroy faults");
    cases++;
    check(ring_active[0] == 1'b1, "T19 ctx5 ring survives foreign destroy");
    // a seqno wait addressed at a handle ctx4 does not own must fault,
    // not park the stream on the wrong ring's head (the guest wedge:
    // WaitRingSeqno resolving a stale same-handle ring froze the pump)
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(WAITR2[i]);
    xs_goc(wq, 8'd4, 1'b1, "T19 foreign seqno wait faults");
    // ctx4 creates its own ring with the same handle on a different
    // window — per-context handles must allow it (no cross-ctx dup)
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING_X4[i]);
    xs_goc(wq, 8'd4, 1'b0, "T19 ctx4 create same handle");
    cases++;
    check(ring_active[1] == 1'b1, "T19 ctx4 ring live");
    check(apm[R1_BASE + 32] == ST_ALIVE, "T19 ctx4 ring status ALIVE");
    // ctx4 destroys its own 0x200 — kills slot 1, leaves ctx5's slot 0
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(DESTROY2[i]);
    xs_goc(wq, 8'd4, 1'b0, "T19 ctx4 destroy own handle");
    cases++;
    check(ring_active[1] == 1'b0, "T19 ctx4 ring destroyed");
    check(ring_active[0] == 1'b1, "T19 ctx5 ring still live");
    // and ctx5's ring still consumes: submit+wait pair advances head
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SUBVQ7[i]);
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ7[i]);
    ring_put(R0_BASE + 48, 24, wq, R0_BASE + 16, 24 + 40);
    wait_ap(R0_BASE, 32'd64, "T19 ctx5 head advances post-collision");
    check(apm[R0_BASE + 32] == ST_ALIVE, "T19 ctx5 status stays ALIVE");

    // ---- T20a–d: park/resume seqno waits ------------------------------
    // The guest wedge: a seqno wait reached while the waited-on head
    // is behind the target must NOT spin — the single pump FSM is the
    // engine that polls the waited ring's tail, so spinning starves
    // its own resolution.  The wait parks the stream stack into
    // park_q (ring streams get ring_q[].parked so the poll skips
    // them) and the FSM goes back to polling; the resume scan in
    // StIdle/StPollGap re-arms the stream when the seqno lands (or
    // faults it when the waited ring dies).  All ring execution stays
    // at depth 0 — a parked drain must never run ring records inside
    // the exec-window slot, where ExecuteCommandStreams is fatal.
    // ctx5's ring (slot 0, handle 0x200) sits at head=tail=64.

    // ---- T20a: vq stream waits ring0; ring0's data is an exec window
    // The discriminating case against nesting the drain: pending ring
    // data containing ExecuteCommandStreams must run as an ordinary
    // depth-0 ring stream (inner window at depth 1), not be pushed
    // into the exec slot itself.
    for (int i = 0; i < 6; i++) apm[EX_BASE + i] = SUBVQ7[i];
    for (int i = 0; i < 8; i++) gmem[GXW + i] = 32'h0;
    for (int i = 0; i < 6; i++) gmem[GXW + 8 + i] = WAITR_HI[i];
    xs_d[0] = '{addr: GXBUF, len: 32'd56,
                write: 1'b0, default: '0};
    xs_d[1] = '0; xs_d[2] = '0; xs_d[3] = '0;
    xs_n = 4'd1; xs_off = 32'd32;
    xs_bytes = 32'd24; xs_ctx = 8'd5;
    begin
      automatic int unsigned s0 = xs_seen;
      automatic int unsigned a0 = xs_acc;
      automatic int unsigned t;
      cases++;
      @(negedge clk);
      xs_v = 1'b1;
      t = 0;
      while (xs_acc == a0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, "T20a wait stream accepted");
      @(negedge clk);
      xs_v = 1'b0;
      // let the wait record reach the pump and park on it
      repeat (512) @(posedge clk);
      check(apm[R0_BASE] == 32'd64, "T20a head parked at 64");
      check(xs_rdy == 1'b0, "T20a parked execbuf blocks xs_ready");
      // the ring data lands mid-wait: one EXEC24 record -> head 136
      wq = {};
      for (int i = 0; i < 18; i++) wq.push_back(EXEC24[i]);
      ring_put(R0_BASE + 48, 64, wq, R0_BASE + 16, 136);
      wait_ap(R0_BASE, 32'd136,
              "T20a ring drained its exec window through the wait");
      $display("T20a diag: ring0 status=%08x head=%0d",
               apm[R0_BASE + 32], apm[R0_BASE]);
      check((apm[R0_BASE + 32] & APU_VNRING_FATAL) == 0,
            "T20a ring not FATAL (no nested-depth fatal)");
      t = 0;
      while (xs_seen == s0 && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, "T20a parked wait resolves, stream retires");
      check(!xs_fault, "T20a wait stream clean");
      t = 0;
      while (!xs_rdy && t < TMO) begin @(posedge clk); t++; end
      check(t < TMO, "T20a pump back to idle");
    end

    // ---- T20b: ring0 waits ring1 (cross-ring); ring1 data lands late
    // the R1 window was recycled by earlier tests — re-init its
    // control block like a guest mapping a fresh ring
    apm[R1_BASE]      = 32'd0;
    apm[R1_BASE + 16] = 32'd0;
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING1[i]);
    xs_goc(wq, 8'd5, 1'b0, "T20b create ring1 ctx5");
    cases++;
    check(ring_active[1] == 1'b1, "T20b ring1 active");
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(WAITR_B[i]);
    ring_put(R0_BASE + 48, 136, wq, R0_BASE + 16, 160);
    repeat (512) @(posedge clk);
    cases++;
    check(apm[R0_BASE] == 32'd136,
          "T20b ring0 parked: wait record unpublished");
    // ring1's data lands later — the park scan sees head >= 8
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ7[i]);
    ring_put(R1_BASE + 48, 0, wq, R1_BASE + 16, 16);
    wait_ap(R1_BASE, 32'd16, "T20b ring1 consumed");
    wait_ap(R0_BASE, 32'd160,
            "T20b ring0 resumed, head publishes after wait");
    check((apm[R0_BASE + 32] & APU_VNRING_FATAL) == 0,
          "T20b ring0 not FATAL");

    // ---- T20c: ring0 waits a virtqueue seqno supplied by an execbuf
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ11[i]);
    ring_put(R0_BASE + 48, 160, wq, R0_BASE + 16, 176);
    repeat (512) @(posedge clk);
    cases++;
    check(apm[R0_BASE] == 32'd160,
          "T20c ring0 parked on vq seqno");
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SUBVQ11[i]);
    xs_goc(wq, 8'd5, 1'b0, "T20c execbuf submits vq seqno");
    wait_ap(R0_BASE, 32'd176, "T20c ring0 resumed on vq seqno");
    check((apm[R0_BASE + 32] & APU_VNRING_FATAL) == 0,
          "T20c ring0 not FATAL");

    // ---- T20d: waited ring destroyed while parked -> fault path ----
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(WAITR_FAR[i]);
    ring_put(R0_BASE + 48, 176, wq, R0_BASE + 16, 200);
    repeat (512) @(posedge clk);
    cases++;
    check(apm[R0_BASE] == 32'd176,
          "T20d ring0 parked on unsatisfiable seqno");
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(DESTROY1[i]);
    xs_goc(wq, 8'd5, 1'b0, "T20d destroy waited ring");
    // the fault write ORs FATAL into the current status — the ring may
    // already carry IDLE — so match on the bit, not the whole word
    begin
      automatic int unsigned t = 0;
      cases++;
      while ((apm[R0_BASE + 32] & APU_VNRING_FATAL) == 0 && t < TMO)
        begin @(posedge clk); t++; end
      check(t < TMO,
            "T20d parked wait resumes into the fault path");
    end
    check(ring_active[0] == 1'b0, "T20d ring0 FATAL");
    // nothing else wedged: the pump still accepts and retires work
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ7[i]);
    xs_goc(wq, 8'd5, 1'b0, "T20d pump still services execbufs");

    // ---- T21: API-X4 — six live CreateRings at once --------------------
    // create_multiple_devices needs >=5 concurrent rings; this arm
    // holds six slots live together (all earlier rings are retired by
    // T20d).  Gated on the Rings parameter so -GRings=4 sweeps keep
    // their own coverage.
    if (Rings >= 6) begin
      seeding = 1'b1;
      for (int r = 0; r < 6; r++)
        seed_blob(32'(110 + r), 16 + r, 64'd4096);
      seeding = 1'b0;
      repeat (4) @(posedge clk);
      for (int r = 0; r < 6; r++) begin
        automatic int unsigned rb = (16 + r) * 1024;
        apm[rb]      = 32'd0;
        apm[rb + 16] = 32'd0;
        wq = {};
        for (int i = 0; i < 35; i++) wq.push_back(CRING0[i]);
        wq[2]  = 32'h500 + 32'(r) * 32'h100;   // ring handle
        wq[14] = 32'(110 + r);                  // bound resource
        xs_go(wq, 1'b0, $sformatf("T21 create ring r%0d", r));
        cases++;
        check(apm[rb + 32] == ST_ALIVE,
              $sformatf("T21 ring r%0d status ALIVE", r));
      end
      cases++;
      check($countones(ring_active) == 6,
            "T21 six rings live concurrently");
      for (int r = 0; r < 6; r++) begin
        wq = {};
        for (int i = 0; i < 4; i++) wq.push_back(DESTROY0[i]);
        wq[2] = 32'h500 + 32'(r) * 32'h100;
        xs_go(wq, 1'b0, $sformatf("T21 destroy ring r%0d", r));
      end
      cases++;
      check(ring_active == '0, "T21 all rings retired");
    end

    // ---- T22: parked ring keeps IDLE through the alive refresh ----
    // The Mesa watchdog clears ALIVE while it waits; the heartbeat
    // (and the parked-ring refresh) must re-assert it WITHOUT dropping
    // a published IDLE bit — a bare-ALIVE write makes the guest skip
    // the NotifyRing the pump is waiting for.
    apm[R1_BASE]      = 32'd0;   // head  (guest re-inits the control)
    apm[R1_BASE + 16] = 32'd0;   // tail
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING1[i]);
    xs_go(wq, 1'b0, "T22 create ring1 (idleTo=4)");
    wait_ap(R1_BASE + 32, ST_IDLE, "T22 IDLE published");
    // park the ring's stream on an unreachable seqno; the ring stays
    // live+idle-published while its stream sits in park_q
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(WAITR_FAR[i]);
    ring_put(R1_BASE + 48, 0, wq, R1_BASE + 16, 24);
    repeat (64) @(posedge clk);          // let the park settle
    // guest role: clear ALIVE while waiting (the watchdog protocol)
    apm[R1_BASE + 32] = APU_VNRING_IDLE;
    // the next refresh must restore ALIVE *and* keep IDLE — a bare
    // ALIVE write would leave the word at ST_ALIVE and time out here
    wait_ap(R1_BASE + 32, ST_IDLE,
            "T22 refresh re-asserts ALIVE, keeps IDLE");
    cases++;
    check(ring_active != '0, "T22 parked ring still live");
    // at AliveTickLog2=12 one heartbeat tick is guaranteed inside a
    // 4300-cycle window; IDLE must still be set after it
    repeat (4300) @(posedge clk);
    cases++;
    check(apm[R1_BASE + 32] == ST_IDLE,
          "T22 IDLE survives heartbeat tick");

    // ---- T23: external semaphore resource import/wait -----------------
    // vkImportSemaphoreResourceMESA binds a semaphore handle to a blob
    // resourceId (the ObjTab resolve proves a live mapped blob — the
    // native blob_of check); vkWaitSemaphoreResourceMESA waits until no
    // live ring on that resource holds unconsumed work or goes fatal.
    // SEMIMP binds sem 0x5000 -> rid 100 (RES_RING0, page 0 / R0_BASE);
    // SEMWAIT waits on 0x5000.  A pending wait parks the execbuf stream
    // in park_q like a seqno wait while ring work drains.

    // T23a: import binds the handle (ObjTab resolves rid 100)
    wq = {};
    for (int i = 0; i < 12; i++) wq.push_back(SEMIMP[i]);
    xs_go(wq, 1'b0, "T23a import sem->rid100");
    begin
      automatic bit bound = 1'b0;
      for (int i = 0; i < 16; i++)
        if (dut.gen_on.sem_q[i].valid &&
            dut.gen_on.sem_q[i].handle == 64'h5000 &&
            dut.gen_on.sem_q[i].rid == 32'd100) bound = 1'b1;
      cases++;
      check(bound, "T23a sem_q bound 0x5000->rid100");
    end

    // T23a2: resourceId=0 signaled sync-fd sentinel — binds with no
    // ObjTab blob lookup and the wait completes immediately (no ring
    // is ever created on resource 0, so there is no pending work)
    wq = {};
    for (int i = 0; i < 12; i++) wq.push_back(SEMIMP0[i]);
    xs_go(wq, 1'b0, "T23a2 import sem->rid0 signaled");
    begin
      automatic bit bound = 1'b0;
      for (int i = 0; i < 16; i++)
        if (dut.gen_on.sem_q[i].valid &&
            dut.gen_on.sem_q[i].handle == 64'h5001 &&
            dut.gen_on.sem_q[i].rid == 32'd0) bound = 1'b1;
      cases++;
      check(bound, "T23a2 sem_q bound 0x5001->rid0");
    end
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SEMWAIT0[i]);
    xs_go(wq, 1'b0, "T23a2 wait on signaled rid0 sem");

    // T23b: wait on a never-imported semaphore is NOT a fault — it is
    // a device-only semaphore, which the device resolves as
    // wait-for-idle over ALL live rings.  Kill the ctx4/ctx5 residue
    // first: T20d left ring0 (ctx5, R0_BASE) live+FATAL and T22 left
    // ring1 (ctx4, R1_BASE) live+parked with tail>head — both would
    // gate semall forever.  T23e/f recreate fresh rings on the same
    // windows, so nothing downstream depends on the old slots.
    @(negedge clk);
    ctx_kill_id = 8'd4; ctx_kill_v = 1'b1;
    @(negedge clk);
    ctx_kill_v = 1'b0;
    ctx_kill_id = 8'd5; ctx_kill_v = 1'b1;
    @(negedge clk);
    ctx_kill_v = 1'b0;
    repeat (32) @(posedge clk);
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SEMWAIT_UNK[i]);
    xs_go(wq, 1'b0, "T23b wait unimported sem = device-only idle");

    // T23c/d: import null semaphore / unmapped resourceId -> fault
    wq = {};
    for (int i = 0; i < 12; i++) wq.push_back(SEMIMP_NULL[i]);
    xs_go(wq, 1'b1, "T23c import null sem faults");
    wq = {};
    for (int i = 0; i < 12; i++) wq.push_back(SEMIMP_BADRID[i]);
    xs_go(wq, 1'b1, "T23d import unmapped rid faults");

    // T23e: fresh ring on res=100 (ctx6, handle 0x100 — CRING0 geometry)
    // drained/empty -> the wait succeeds immediately
    apm[R0_BASE]      = 32'd0;    // head
    apm[R0_BASE + 16] = 32'd0;    // tail
    apm[R0_BASE + 32] = 32'd0;    // status
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING0[i]);
    xs_goc(wq, 8'd6, 1'b0, "T23e create ring res100 ctx6");
    cases++;
    check(ring_active != '0, "T23e ring on rid100 live");
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SEMWAIT[i]);
    xs_go(wq, 1'b0, "T23e wait on drained resource");

    // T23f: pending ring work parks the wait; it resumes once drained.
    // A live ring only shows tail>head to the wait while PARKED — an
    // actively-draining ring holds the single FSM so no execbuf is
    // accepted, and a not-yet-polled tail is not yet in the cache the
    // wait scans.  Park ringA on an unsubmitted vqueue seqno (its
    // cached tail stays ahead of head), let the execbuf wait park in
    // park_q[Rings], then supply the seqno from ringB's stream: ringB
    // auto-drains (ring streams are not gated by park_q[Rings]), the
    // vq seqno lands, ringA resumes and drains, and the wait follows.
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ64[i]);
    ring_put(R0_BASE + 48, 0, wq, R0_BASE + 16, 16);
    // ringB (rid102) is the seqno supplier — fresh window, ctx6
    apm[R1_BASE]      = 32'd0;
    apm[R1_BASE + 16] = 32'd0;
    apm[R1_BASE + 32] = 32'd0;
    wq = {};
    for (int i = 0; i < 35; i++) wq.push_back(CRING1[i]);
    xs_goc(wq, 8'd6, 1'b0, "T23f create ringB res102 ctx6");
    begin
      automatic int g = -1;
      automatic int unsigned t;
      for (int i = 0; i < Rings; i++)
        if (dut.gen_on.ring_q[i].live && dut.gen_on.ring_q[i].rid == 32'd100)
          g = i;
      cases++;
      check(g >= 0, "T23f rid100 ring slot found");
      // ringA must park on the vq seqno: head frozen at 0 (the wait
      // record is not consumed), cached tail ahead at 16
      t = 0;
      while (g >= 0 && !dut.gen_on.ring_q[g].parked && t < TMO)
        begin @(posedge clk); t++; end
      cases++;
      check(g >= 0 && t < TMO && dut.gen_on.ring_q[g].head == 32'd0 &&
            dut.gen_on.ring_q[g].tail == 32'd16,
            "T23f ringA parked with pending tail");
      // issue the wait asynchronously
      for (int i = 0; i < 8; i++) gmem[GXW + i] = 32'h0;
      for (int i = 0; i < 6; i++) gmem[GXW + 8 + i] = SEMWAIT[i];
      xs_d[0] = '{addr: GXBUF, len: 32'd56, write: 1'b0, default: '0};
      xs_d[1] = '0; xs_d[2] = '0; xs_d[3] = '0;
      xs_n = 4'd1; xs_off = 32'd32;
      xs_bytes = 32'd24; xs_ctx = 8'd4;
      begin
        automatic int unsigned s0 = xs_seen;
        automatic int unsigned a0 = xs_acc;
        @(negedge clk);
        xs_v = 1'b1;
        t = 0;
        while (xs_acc == a0 && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23f wait stream accepted");
        @(negedge clk);
        xs_v = 1'b0;
        // the wait must park while ringA holds unconsumed work
        t = 0;
        while (!(dut.gen_on.park_q[Rings].live &&
                 dut.gen_on.park_q[Rings].is_sem &&
                 dut.gen_on.park_q[Rings].srid == 32'd100) && t < TMO)
          begin @(posedge clk); t++; end
        cases++;
        check(t < TMO, "T23f semaphore wait parked on pending work");
        // supply the vq seqno from ringB -> ringA drains -> wait resumes
        wq = {};
        for (int i = 0; i < 6; i++) wq.push_back(SUBVQ64[i]);
        ring_put(R1_BASE + 48, 0, wq, R1_BASE + 16, 24);
        t = 0;
        while (xs_seen == s0 && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23f parked wait resolves after drain");
        check(!xs_fault, "T23f wait stream clean");
        wait_ap(R0_BASE, 32'd16, "T23f ringA fully drained");
        check(!dut.gen_on.park_q[Rings].live, "T23f park slot released");
        t = 0;
        while (!xs_rdy && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23f pump back to idle");
      end
    end

    // T23h: device-only semaphore wait parks while ANY ring holds
    // unconsumed work, then resolves once all rings drain — same
    // park/drain shape as T23f but with is_semall (no rid scope).
    // ringA re-parks on vq seqno 0x80 (vq_seqno_q is 0x40 after T23f);
    // ringB supplies SUBVQ128 to release it.
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(WAITVQ128[i]);
    ring_put(R0_BASE + 48, 16, wq, R0_BASE + 16, 32);
    begin
      automatic int g = -1;
      automatic int unsigned t;
      for (int i = 0; i < Rings; i++)
        if (dut.gen_on.ring_q[i].live && dut.gen_on.ring_q[i].rid == 32'd100)
          g = i;
      cases++;
      check(g >= 0, "T23h rid100 ring slot found");
      t = 0;
      while (g >= 0 && !dut.gen_on.ring_q[g].parked && t < TMO)
        begin @(posedge clk); t++; end
      cases++;
      check(g >= 0 && t < TMO && dut.gen_on.ring_q[g].head == 32'd16 &&
            dut.gen_on.ring_q[g].tail == 32'd32,
            "T23h ringA parked with pending tail");
      // issue the device-only wait asynchronously
      for (int i = 0; i < 8; i++) gmem[GXW + i] = 32'h0;
      for (int i = 0; i < 6; i++) gmem[GXW + 8 + i] = SEMWAIT_UNK[i];
      xs_d[0] = '{addr: GXBUF, len: 32'd56, write: 1'b0, default: '0};
      xs_d[1] = '0; xs_d[2] = '0; xs_d[3] = '0;
      xs_n = 4'd1; xs_off = 32'd32;
      xs_bytes = 32'd24; xs_ctx = 8'd4;
      begin
        automatic int unsigned s0 = xs_seen;
        automatic int unsigned a0 = xs_acc;
        @(negedge clk);
        xs_v = 1'b1;
        t = 0;
        while (xs_acc == a0 && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23h wait stream accepted");
        @(negedge clk);
        xs_v = 1'b0;
        // the wait must park while ringA holds unconsumed work
        t = 0;
        while (!(dut.gen_on.park_q[Rings].live &&
                 dut.gen_on.park_q[Rings].is_semall) && t < TMO)
          begin @(posedge clk); t++; end
        cases++;
        check(t < TMO, "T23h device-only wait parked on pending work");
        // supply the vq seqno from ringB -> ringA drains -> wait resumes
        wq = {};
        for (int i = 0; i < 6; i++) wq.push_back(SUBVQ128[i]);
        ring_put(R1_BASE + 48, 24, wq, R1_BASE + 16, 48);
        t = 0;
        while (xs_seen == s0 && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23h parked wait resolves after drain");
        check(!xs_fault, "T23h wait stream clean");
        wait_ap(R0_BASE, 32'd32, "T23h ringA fully drained");
        check(!dut.gen_on.park_q[Rings].live, "T23h park slot released");
        t = 0;
        while (!xs_rdy && t < TMO) begin @(posedge clk); t++; end
        check(t < TMO, "T23h pump back to idle");
      end
    end

    // T23g: a fatal ring on the bound resource fails the wait
    // (head/tail are 32/32 after T23h's drain — append at byte 32)
    wq = {};
    for (int i = 0; i < 4; i++) wq.push_back(BADCMD[i]);
    ring_put(R0_BASE + 48, 32, wq, R0_BASE + 16, 48);
    begin
      automatic int unsigned t = 0;
      cases++;
      while ((apm[R0_BASE + 32] & APU_VNRING_FATAL) == 0 && t < TMO)
        begin @(posedge clk); t++; end
      check(t < TMO, "T23g ring went FATAL on bad command");
    end
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SEMWAIT[i]);
    xs_go(wq, 1'b1, "T23g wait on fatal resource faults");

    // T23i: the device-only wait has no rid scope — ringA's fatal
    // state is visible to semall, so the unbound wait faults too
    wq = {};
    for (int i = 0; i < 6; i++) wq.push_back(SEMWAIT_UNK[i]);
    xs_go(wq, 1'b1, "T23i device-only wait on fatal ring faults");

    // FP0 class counters (aggregate across cases; PerfClassEn=1 arm)
    $display("PERF vnpump busy=%0d decode=%0d exec=%0d poll=%0d park=%0d xfer=%0d ctl=%0d",
             dut.gen_on.gen_pcls.busy_q,
             dut.gen_on.gen_pcls.cyc_q[0],
             dut.gen_on.gen_pcls.cyc_q[1],
             dut.gen_on.gen_pcls.cyc_q[2],
             dut.gen_on.gen_pcls.cyc_q[3],
             dut.gen_on.gen_pcls.cyc_q[4],
             dut.gen_on.gen_pcls.cyc_q[5]);
    if (errors == 0)
      $display("PASS tb_g6lc_apu_vnpump cases=%0d checks=%0d cycles=%0d",
               cases, checks, cycles);
    else
      $display("FAIL tb_g6lc_apu_vnpump cases=%0d checks=%0d errors=%0d",
               cases, checks, errors);
    $finish;
  end
endmodule
