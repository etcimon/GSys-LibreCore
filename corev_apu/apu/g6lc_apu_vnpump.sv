// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Venus ring pump (§6b of architecture/uncore/apu-vulkan-engine.md).
// Owns <= Rings ring descriptors (geometry from vkCreateRingMESA), the
// reply-stream state {blob aperture base, size, pos}, a virtqueue
// seqno counter, one aperture word port and one guest-memory read
// port.  It executes Venus command streams from three sources:
//   * a created ring's buffer      (aperture, vn_ring wrap semantics)
//   * a SUBMIT_3D execbuffer       (guest memory, xs_* hand-off)
//   * an ExecuteCommandStreams     (aperture blob window, depth 1)
//
// Per command the pump first decodes through a private g6lc_apu_vndec
// (type, consumed `words`, fault).  TRANSPORT-class commands
// (APU_VN_ACT_TRANSPORT) are executed by the pump itself: the whole
// command is staged into tbuf (<= TBUF words) and arguments are
// parsed at the wire offsets used by
// tools/vn_golden.py::TransportModel.t_cmd.  Every other command runs
// through g6lc_apu_vnfront on the same translated stream window and
// the current reply window.
//
// Ring semantics (vn_ring.c): tail/head are u32 byte seqnos; the
// buffer is power-of-two and commands wrap at `buf_size-1`; the pump
// polls tail while a ring is active, consumes [head,tail), stores
// head only after the command's reply/side effects, parks with IDLE
// after idleTimeout polls of no work, clears IDLE on NotifyRing, and
// sets FATAL on any decode/stream fault with no further head advance.
// WaitRingSeqno/WaitVirtqueueSeqno park the current stream until the
// condition holds.
//
// Timing impact: one aperture or guest-mem word per micro-step; the
// transport staging is a <=40-word sequential fetch.  No SRAM; ring
// descriptors and stream state are flops.
//
// Review checklist: async active-low reset; no latches; single
// always_ff for state; Enable=0 elaborates no datapath.  Deviation
// noted for review: a replying command issued with no reply window
// (never produced by the driver) faults FATAL through the vnrep
// overrun path, where Mesa would discard the reply.

module g6lc_apu_vnpump
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vnfront_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit          Enable  = 1'b0,
  // G3b-i API-X4: each Venus device/context claims ring slots through
  // vkCreateRingMESA; Rings=4 capped the guest at two ring pairs, so
  // the 5th vkCreateDevice's CreateRing went StFatal (the CTS-0
  // multiple_devices OOM).  64 slots covers CTS max_concurrent (32
  // instances × ring pair) with headroom — the descriptor/park state
  // below is real flops, not a bare constant.
  parameter int unsigned Rings   = 64,
  parameter int unsigned TBUF    = 40,  // transport arg stage words
  // staging depth of the front end it owns; default = the front
  // end's default
  parameter int unsigned PayStageWords = 32768,
  // Ring ALIVE heartbeat: the guest-side ring watchdog clears the
  // ALIVE status bit on every wait iteration and aborts if the
  // renderer never re-asserts it, so every live ring's status word is
  // refreshed every 2**AliveTickLog2 cycles.  The default (~1 ms at
  // a 1 GHz silicon clock) keeps the guest's ~100 ms-scale patience
  // far away; simulation fixtures override to 12 (4096 cycles).
  parameter int unsigned AliveTickLog2 = 20,
  // FP0 frame counters: decode/poll/park/xfer/ctl class breakdown, read
  // hierarchically by benches (no port; 0 = no cells)
  parameter bit          PerfClassEn = 1'b0
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  // execbuffer hand-off from vgctl (guest-memory stream)
  input  logic            xs_valid_i,
  output logic            xs_ready_o,
  input  apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_desc_i,
  input  logic [3:0]      xs_ndesc_i,
  input  logic [31:0]     xs_off_i,      // payload byte off in read space
  input  logic [31:0]     xs_bytes_i,
  input  logic [7:0]      xs_ctx_i,
  output logic            xs_done_o,
  output logic            xs_fault_o,
  output logic            xs_active_o,   // pump owns the guest-mem port
  // shared memory port (§6c apu_mp handshake): one request at a time
  // for aperture words (dom=1, aperture-relative byte offset),
  // execbuffer guest reads (dom=0, absolute guest byte address), pump
  // head/status writes and vnrep reply writes.  Requests are held
  // until mp_ready_i; exactly one mp_rvalid_i returns per request —
  // writes included.  mp_err_i returns zero data, no usable beat.
  output logic            mp_req_o,
  output logic            mp_we_o,
  output logic            mp_dom_o,
  output logic [63:0]     mp_addr_o,
  output logic [63:0]     mp_wdata_o,
  output logic [7:0]      mp_wstrb_o,
  input  logic            mp_ready_i,
  input  logic            mp_rvalid_i,
  input  logic [63:0]     mp_rdata_i,
  input  logic            mp_err_i,
  // ObjTab port (shared pump/front, muxed inside)
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  // CmdRec pass-through (vnfront inside)
  output logic            cr_req_valid_o,
  input  logic            cr_req_ready_i,
  output apu_cmdrec_req_t cr_req_o,
  input  logic            cr_cpl_valid_i,
  output logic            cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t cr_cpl_i,
  // CmdRec payload stream pass-through (vnfront inside)
  output logic            cr_pay_valid_o,
  output logic [31:0]     cr_pay_data_o,
  input  logic            cr_pay_ready_i,
  // ObjPay port (vnfront inside)
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  output logic            op_cpl_ready_o,
  input  apu_objpay_cpl_t op_cpl_i,
  // ShaderCore residency-manager pass-through (vnfront inside, G3b-ii)
  // — sm_gnt_i marks the arbitrated accept cycle (vgtop priority:
  // front > exec > ctl, gated by shcore's sm_busy_o during a FILL)
  output logic               sm_req_o,
  output apu_sh_sm_req_t     sm_req_pl_o,
  input  logic               sm_gnt_i,
  input  logic               sm_cpl_i,
  input  apu_sh_sm_cpl_t     sm_cpl_pl_i,
  // aperture page allocator pass-through (vnfront inside, §7b)
  output logic               pg_req_valid_o,
  input  logic               pg_req_ready_i,
  output apu_vgpages_req_t   pg_req_o,
  input  logic               pg_cpl_valid_i,
  output logic               pg_cpl_ready_o,
  input  apu_vgpages_cpl_t   pg_cpl_i,
  // cmdexec pass-through (vnfront inside)
  output logic               ex_submit_valid_o,
  input  logic               ex_submit_ready_i,
  output apu_cmdexec_submit_t ex_submit_o,
  input  logic [15:0]        ex_done_seq_i,
  input  logic [15:0]        ex_fence_signaled_i,
  input  logic [15:0]        ex_fence_lost_i,
  output logic [15:0]        ex_fence_clr_o,
  // §7b exception contract: vnfront's failed-submit fence pulse,
  // routed to cmdexec fence_fail_i
  output logic [15:0]        ex_fence_fail_o,
  // context kill (§12.3 5b-r2): registered pulse from vgctl's
  // CTX_DESTROY — retire the context's rings deterministically so a
  // later memory blob remapped at the same window never sees a dead
  // ring's FATAL/idle status or head publish
  input  logic               ctx_kill_valid_i,
  input  logic [7:0]         ctx_kill_id_i,
  // §7b exception contract (2026-10-16): device loss from cmdexec's
  // work watchdog — the context's rings go FATAL *with* a status
  // write (the blob is still mapped, so the guest's ring watchdog
  // observes it) and in-flight streams/parks of the ctx are demoted
  // like a CTX_DESTROY
  input  logic               devlost_valid_i,
  input  logic [7:0]         devlost_ctx_i,
  // observability
  output logic            busy_o,
  output logic [Rings-1:0]       ring_active_o,
  output logic [Rings-1:0][31:0] ring_status_o,
  output logic [Rings-1:0][31:0] ring_head_o,
  output logic [Rings-1:0][APU_VG_AP_WORD_W-1:0] ring_extra_w_o
);
  localparam logic [1:0] SK_RING = 2'd0, SK_LIN_AP = 2'd1,
                        SK_LIN_GM = 2'd2;
  localparam int unsigned TW = APU_VN_DEC_TYPE_MAX + 1;
  // Venus vkCreateRingMESA carries idleTimeout as a u64 in *nanoseconds*.
  // The pump has no wall clock — it counts ring-poll rounds — so the
  // requested timeout is saturated to IdleToMax rounds.  That keeps the
  // IDLE/ALIVE status refresh cadence bounded (the Mesa ring watchdog
  // clears ALIVE on every warn iteration and needs the renderer to
  // re-assert it while the ring is parked); a shorter renderer-side idle
  // timeout only costs the guest extra vkNotifyRingMESA submits.
  localparam logic [31:0] IdleToMax = 32'd32;

  if (!Enable) begin : gen_off
    assign xs_ready_o = 1'b0;   assign xs_done_o = 1'b0;
    assign xs_fault_o = 1'b0;   assign xs_active_o = 1'b0;
    assign mp_req_o = 1'b0;     assign mp_we_o = 1'b0;
    assign mp_dom_o = 1'b0;     assign mp_addr_o = '0;
    assign mp_wdata_o = '0;     assign mp_wstrb_o = '0;
    assign ot_req_valid_o = 1'b0; assign ot_req_o = '0;
    assign ot_cpl_ready_o = 1'b0;
    assign cr_req_valid_o = 1'b0; assign cr_req_o = '0;
    assign cr_cpl_ready_o = 1'b0;
    assign cr_pay_valid_o = 1'b0; assign cr_pay_data_o = '0;
    assign op_req_valid_o = 1'b0; assign op_req_o = '0;
    assign op_cpl_ready_o = 1'b0;
    assign sm_req_o = 1'b0;        assign sm_req_pl_o = '0;
    assign pg_req_valid_o = 1'b0;  assign pg_req_o = '0;
    assign pg_cpl_ready_o = 1'b0;
    assign ex_submit_valid_o = 1'b0; assign ex_submit_o = '0;
    assign ex_fence_clr_o = '0;   assign ex_fence_fail_o = '0;
    assign busy_o = 1'b0;
    for (genvar g = 0; g < Rings; g++) begin : g_off_ring
      assign ring_active_o[g] = 1'b0;
      assign ring_status_o[g] = '0;
      assign ring_head_o[g] = '0;
      assign ring_extra_w_o[g] = '0;
    end
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | xs_valid_i |
                    (|xs_ndesc_i) | (|xs_off_i) | (|xs_bytes_i) |
                    (|xs_ctx_i) | (|mp_rdata_i) | mp_ready_i |
                    mp_rvalid_i | mp_err_i |
                    ot_req_ready_i | ot_cpl_valid_i | (|ot_cpl_i) |
                    cr_req_ready_i | cr_cpl_valid_i | (|cr_cpl_i) |
                    cr_pay_ready_i |
                    op_req_ready_i | op_cpl_valid_i | (|op_cpl_i) |
                    sm_gnt_i | sm_cpl_i | (|sm_cpl_pl_i) |
                    pg_req_ready_i | pg_cpl_valid_i | (|pg_cpl_i) |
                    ex_submit_ready_i | (|ex_done_seq_i) |
                    (|ex_fence_signaled_i) | (|ex_fence_lost_i) |
                    ctx_kill_valid_i | (|ctx_kill_id_i) |
                    devlost_valid_i | (|devlost_ctx_i) |
                    (|xs_desc_i[0]) | (|xs_desc_i[1]) |
                    (|xs_desc_i[2]) | (|xs_desc_i[3]);
  end else begin : gen_on

    // ---- ring descriptor table ------------------------------------------
    typedef struct packed {
      logic        live;
      logic        fatal;
      logic        idle;          // aperture status IDLE bit we wrote
      logic [63:0] handle;
      logic [7:0]  ctx;
      logic [31:0] head;          // byte seqno consumed by device
      logic [31:0] tail;          // last polled guest tail (byte seqno)
      logic [31:0] rid;           // resourceId this ring was created on
      logic [APU_VG_AP_WORD_W-1:0] head_w;        // aperture word addrs
      logic [APU_VG_AP_WORD_W-1:0] tail_w;
      logic [APU_VG_AP_WORD_W-1:0] status_w;
      logic [APU_VG_AP_WORD_W-1:0] buf_w;
      logic [31:0] buf_size;      // bytes, power of two
      logic [APU_VG_AP_WORD_W-1:0] extra_w;
      logic [31:0] extra_size;
      logic [31:0] idle_to;
      logic [31:0] idle_cnt;
      logic        parked;        // stream is parked on a seqno wait
    } ring_t;
    ring_t ring_q [Rings];
    logic [63:0] vq_seqno_q;

    // ---- stream state (2-deep: outer + one exec window) ------------------
    localparam int unsigned RIdxW = (Rings > 1) ? $clog2(Rings) : 1;

    typedef struct packed {
      logic        live;
      logic [1:0]  kind;          // SK_*
      logic [RIdxW-1:0]  ring;    // ring slot when SK_RING
      logic [31:0] base_head;     // ring head at stream start (bytes)
      logic [APU_VG_AP_WORD_W-1:0] base_w;        // ap word base (SK_LIN_AP)
      logic [31:0] bytes;         // stream size in bytes
      logic [31:0] pos;           // bytes consumed so far
      logic [7:0]  ctx;
      logic        ring_stream;
    } stream_t;
    stream_t st_q [2];
    logic        depth_q;
    logic        fatal_stream_q;

    // Parked streams: a seqno wait that cannot yet be satisfied is
    // lifted out of the FSM entirely so the poll loop keeps running —
    // the same FSM must advance the waited ring's head (or see the
    // next SubmitVirtqueueSeqno) and spinning it deadlocked the guest.
    // One entry per stream id: ring slots 0..Rings-1 for ring streams,
    // Rings for the execbuffer stream.  On resume the saved stack is
    // restored and the wait state re-runs: satisfied -> StNext (pos
    // had not been advanced past the record), dead ring -> the
    // ring_of miss -> StFatal.
    typedef struct packed {
      logic        live;
      logic        is_vq;         // 1 = WaitVirtqueueSeqno
      logic        is_sem;        // 1 = WaitSemaphoreResource (bound rid)
      logic        is_semall;     // 1 = WaitSemaphoreResource (device-only)
      stream_t     st0;
      stream_t     st1;
      logic        depth;
      logic [RIdxW-1:0] wring;    // waited ring slot (is_vq == 0)
      logic [31:0] srid;          // bound resourceId (is_sem == 1)
      logic [63:0] seqno;
    } park_t;
    park_t park_q [Rings+1];

    // Imported external-semaphore bindings (vkImportSemaphoreResource-
    // MESA): semaphore handle -> the blob resourceId it was imported
    // against.  Bounded; a nonzero rid's ObjTab resolve already proved
    // the resource is a live mapped blob, matching the native blob_of
    // check; rid 0 is the signaled sync-fd sentinel and binds with no
    // resource at all.  A fresh import with no free slot faults
    // (fail-closed).
    localparam int unsigned SEM_N = 16;
    typedef struct packed {
      logic        valid;
      logic [63:0] handle;
      logic [31:0] rid;
    } sem_t;
    sem_t sem_q [SEM_N];

    // ---- imported-semaphore bindings ------------------------------------
    // sem_of: live binding slot for a handle, -1 if never imported.
    // sem_slot: the handle's slot, else the first free slot, else -1 —
    // used by import to rebind a live handle or claim a fresh one.
    function automatic int sem_of(input logic [63:0] h);
      for (int i = 0; i < SEM_N; i++)
        if (sem_q[i].valid && sem_q[i].handle == h) return i;
      return -1;
    endfunction
    function automatic int sem_slot(input logic [63:0] h);
      int f;
      f = -1;
      for (int i = 0; i < SEM_N; i++)
        if (sem_q[i].valid && sem_q[i].handle == h) return i;
      for (int i = 0; i < SEM_N; i++)
        if (!sem_q[i].valid && f < 0) f = i;
      return f;
    endfunction
    // rid bound to a handle ('0 when unbound — callers gate on sem_of)
    function automatic logic [31:0] sem_rid_of(input logic [63:0] h);
      for (int i = 0; i < SEM_N; i++)
        if (sem_q[i].valid && sem_q[i].handle == h) return sem_q[i].rid;
      return '0;
    endfunction
    // a live fatal ring on the resource -> the wait is device-lost
    function automatic logic sem_fatal(input logic [31:0] rid);
      for (int i = 0; i < Rings; i++)
        if (ring_q[i].live && ring_q[i].rid == rid && ring_q[i].fatal)
          return 1'b1;
      return 1'b0;
    endfunction
    // resume/finalize predicate for a parked semaphore wait: ready when
    // no non-fatal ring on rid still holds unconsumed submissions
    // (last-polled tail ahead of the consumed head), or a fatal ring
    // makes the wait moot (the re-run then takes StFatal).  Single
    // fused scan — park_take evaluates this once per parked entry.
    // H-PT2 parallel genvar semaphore-wait readiness (0 64-iter serial loop!)
    logic [63:0] t_hnd_q;
    wire [31:0] t_sem_rid_w = sem_rid_of(t_hnd_q);
    logic [Rings-1:0] sem_fat_v, sem_pend_v, tsem_fat_v, tsem_pend_v;
    logic [Rings-1:0] semall_fat_v, semall_pend_v;
    for (genvar i = 0; i < Rings; i++) begin : g_sem_rdy
      wire hit  = ring_q[i].live && (ring_q[i].rid == park_q[Rings].srid);
      wire thit = ring_q[i].live && (ring_q[i].rid == t_sem_rid_w);
      assign sem_fat_v[i]   = hit  && ring_q[i].fatal;
      assign sem_pend_v[i]  = hit  && !ring_q[i].fatal && (ring_q[i].tail > ring_q[i].head);
      assign tsem_fat_v[i]  = thit && ring_q[i].fatal;
      assign tsem_pend_v[i] = thit && !ring_q[i].fatal && (ring_q[i].tail > ring_q[i].head);
      // device-only semaphore wait: no rid filter — any live ring's
      // unconsumed submissions or fatal state gates the wait
      assign semall_fat_v[i]  = ring_q[i].live && ring_q[i].fatal;
      assign semall_pend_v[i] = ring_q[i].live && !ring_q[i].fatal &&
                                (ring_q[i].tail > ring_q[i].head);
    end
    wire sem_rdy_w  = (park_q[Rings].live && park_q[Rings].is_sem)
                      ? (!(|sem_pend_v) || (|sem_fat_v)) : 1'b0;
    wire tsem_rdy_w = !(|tsem_pend_v) || (|tsem_fat_v);
    wire semall_rdy_w = !(|semall_pend_v) || (|semall_fat_v);

    // H-PT2 parallel genvar park-resume eligibility + binary-tree f_ctz64 select (0 65-iter serial loop!)
    logic             park_take;
    logic [RIdxW:0]   park_idx;
    logic             park_any;
    logic [Rings:0]   park_live_v, park_elig_v;
    for (genvar i = 0; i <= Rings; i++) begin : g_park_elig
      assign park_live_v[i] = park_q[i].live;
      assign park_elig_v[i] = park_q[i].live &&
          (park_q[i].is_vq
             ? (vq_seqno_q >= park_q[i].seqno)
             : park_q[i].is_sem
               ? ((i == Rings) && sem_rdy_w)
             : park_q[i].is_semall
               ? ((i == Rings) && semall_rdy_w)
               : (!ring_q[park_q[i].wring].live ||
                  64'({32'h0, ring_q[park_q[i].wring].head}) >= park_q[i].seqno));
    end
    assign park_any  = |park_live_v;
    assign park_take = |park_elig_v;
    wire [6:0] park_lo_idx = g6lc_apu_bitops_pkg::f_ctz64(64'(park_elig_v[Rings-1:0]));
    assign park_idx  = park_elig_v[Rings] ? (RIdxW+1)'(Rings)
                                          : (RIdxW+1)'(park_lo_idx);

    // execbuffer desc table (guest read-space walk) + H-RL1 precomputed prefix offsets
    apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_d_q;
    logic [3:0]   xs_n_q;
    logic [31:0]  xs_boff_q;
    logic [31:0]  xs_off_q [APU_VG_MAX_DESC];
    logic [31:0]  xs_end_q [APU_VG_MAX_DESC];

    // reply window
    logic        rep_live_q;
    logic [APU_VG_AP_WORD_W-1:0] rep_base_w_q;
    logic [31:0] rep_size_q;
    logic [31:0] rep_pos_q;       // bytes into the window

    // transport staging + working registers; indexed by depth_q so an
    // ExecuteCommandStreams window cannot clobber the outer command's
    // staged words / wire fields
    logic [31:0] tbuf [2][TBUF];
    logic [5:0]  tb_i;
    // cursor fetch: stage a slice of the record — tb_base_q/tb_n_q
    // pick the record words, tb_i walks them, tr_ret_q is the state
    // after the slice lands.  ExecuteCommandStreams uses this to read
    // its stream tuples and reply positions on demand; the only
    // stream-count bound left is the decoder's 16-bit record length.
    logic [15:0] tb_base_q;
    logic [6:0]  tb_n_q;
    logic [15:0] cmd_words_q [2];
    logic [31:0] cmd_type_q [2];
    logic [3:0]  cmd_cn_q [2];
    logic [63:0] t_val_q, t_off64_q, t_size64_q;
    logic [31:0] t_rid_q;
    // ExecuteCommandStreams iteration: stream index plus the running
    // record-word offsets of the current tuple and its reply position
    logic [15:0] xs_cnt_q;
    logic [15:0] xs_i_q;
    logic [15:0] xs_tb_q;
    logic [15:0] xs_rp_q;
    logic [APU_VG_AP_WORD_W-1:0] blob_base_w_q;
    logic [63:0] blob_size_q;
    logic [APU_VG_AP_WORD_W-1:0] wr_addr_q;
    logic [31:0] wr_data_q;

    // poll bookkeeping
    logic [RIdxW-1:0]  poll_q;
    // §12.3 E: exponential poll backoff — an idle poll round (a full
    // sweep over the rings that found no new tail) waits `gap_q`
    // cycles before the next round; the gap doubles from 1 up to
    // PollGapMax and collapses to 0 on any new work, NotifyRing or
    // ring creation so a live ring's tail is not re-read every cycle
    // while it sits idle
    localparam int unsigned PollGapMax = 256;
    logic [8:0]  gap_q;
    logic [8:0]  gap_cnt_q;

    // ---- vndec + vnfront wiring -------------------------------------------
    logic        dec_start_q, dec_busy, dec_done, dec_re;
    logic [15:0] dec_addr;
    logic [31:0] dec_rdata;
    logic        dec_rdy, dec_rv;
    apu_vn_op_t  dec_op;
    g6lc_apu_vndec #(.Enable(1'b1)) i_dec (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .start_i(dec_start_q), .cs_base_i(16'h0),
      .cs_len_i(16'(st_q[depth_q].bytes - st_q[depth_q].pos > 32'hFFFF
                   ? 32'hFFFF : st_q[depth_q].bytes - st_q[depth_q].pos)),
      .cs_re_o(dec_re), .cs_addr_o(dec_addr), .cs_ready_i(dec_rdy),
      .cs_rvalid_i(dec_rv), .cs_rdata_i(dec_rdata), .cs_err_i(mp_err_i),
      .busy_o(dec_busy), .done_o(dec_done), .op_o(dec_op),
      // the pump-level decoder only frames transport headers; its
      // KEEP stream belongs to the vnfront's own decoder instance
      .pay_valid_o(), .pay_data_o());

    logic        fr_start_q, fr_busy, fr_done, fr_cre, fr_rwe;
    logic [15:0] fr_caddr, fr_raddr;
    logic [31:0] fr_rdata, fr_wdata;
    logic        fr_cs_rdy, fr_cs_rv, fr_rep_rdy, fr_rep_done;
    logic        fr_ot_v, fr_cpl_rdy;
    apu_objtab_req_t fr_ot_req;
    logic        fr_cr_v, fr_cr_cpl_rdy;
    apu_cmdrec_req_t fr_cr_req;
    logic        fr_op_v, fr_op_cpl_rdy;
    apu_objpay_req_t fr_op_req;
    // §12.3 F5: front descriptor-record aperture port, arbitrated
    // onto mp as owner OW_FAP (dom=1, aperture byte address)
    logic        fap_req, fap_we, fap_rdy, fap_done;
    logic [31:0] fap_addr;
    logic [63:0] fap_wdata;
    logic [7:0]  fap_wstrb;
    logic [31:0] fr_result;
    logic [15:0] fr_repn;
    logic [3:0]  fr_fault;

    g6lc_apu_vnfront #(.Enable(1'b1),
                       .PayStageWords(PayStageWords),
                       .PerfClassEn(PerfClassEn)) i_fr (
      .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
      .start_i(fr_start_q),
      .cs_base_i(16'h0), .cs_len_i(cmd_words_q[depth_q]),
      .rep_base_i(16'(rep_pos_q >> 2)),
      .rep_len_i(rep_live_q ? 16'((rep_size_q - rep_pos_q) >> 2)
                            : 16'h0),
      .ctx_i(st_q[depth_q].ctx),
      .cs_re_o(fr_cre), .cs_addr_o(fr_caddr), .cs_ready_i(fr_cs_rdy),
      .cs_rvalid_i(fr_cs_rv), .cs_rdata_i(fr_rdata), .cs_err_i(mp_err_i),
      .rep_we_o(fr_rwe), .rep_addr_o(fr_raddr), .rep_wdata_o(fr_wdata),
      .rep_ready_i(fr_rep_rdy), .rep_done_i(fr_rep_done),
      .rep_err_i(mp_err_i),
      .ot_req_valid_o(fr_ot_v), .ot_req_ready_i(ot_req_ready_i),
      .ot_req_o(fr_ot_req),
      .ot_cpl_valid_i(ot_cpl_valid_i), .ot_cpl_ready_o(fr_cpl_rdy),
      .ot_cpl_i(ot_cpl_i),
      .cr_req_valid_o(fr_cr_v), .cr_req_ready_i(cr_req_ready_i),
      .cr_req_o(fr_cr_req),
      .cr_cpl_valid_i(cr_cpl_valid_i), .cr_cpl_ready_o(fr_cr_cpl_rdy),
      .cr_cpl_i(cr_cpl_i),
      .cr_pay_valid_o(cr_pay_valid_o), .cr_pay_data_o(cr_pay_data_o),
      .cr_pay_ready_i(cr_pay_ready_i),
      .op_req_valid_o(fr_op_v), .op_req_ready_i(op_req_ready_i),
      .op_req_o(fr_op_req),
      .op_cpl_valid_i(op_cpl_valid_i), .op_cpl_ready_o(fr_op_cpl_rdy),
      .op_cpl_i(op_cpl_i),
      .sm_req_o(sm_req_o), .sm_req_pl_o(sm_req_pl_o),
      .sm_gnt_i(sm_gnt_i),
      .sm_cpl_i(sm_cpl_i), .sm_cpl_pl_i(sm_cpl_pl_i),
      .pg_req_valid_o(pg_req_valid_o), .pg_req_ready_i(pg_req_ready_i),
      .pg_req_o(pg_req_o),
      .pg_cpl_valid_i(pg_cpl_valid_i), .pg_cpl_ready_o(pg_cpl_ready_o),
      .pg_cpl_i(pg_cpl_i),
      .ap_req_o(fap_req), .ap_we_o(fap_we), .ap_addr_o(fap_addr),
      .ap_wdata_o(fap_wdata), .ap_wstrb_o(fap_wstrb),
      .ap_ready_i(fap_rdy), .ap_done_i(fap_done),
      .ap_rdata_i(mp_rdata_i), .ap_err_i(mp_err_i),
      .ex_submit_valid_o(ex_submit_valid_o),
      .ex_submit_ready_i(ex_submit_ready_i),
      .ex_submit_o(ex_submit_o),
      .ex_done_seq_i(ex_done_seq_i),
      .ex_fence_signaled_i(ex_fence_signaled_i),
      .ex_fence_lost_i(ex_fence_lost_i),
      .ex_fence_clr_o(ex_fence_clr_o),
      .ex_fence_fail_o(ex_fence_fail_o),
      .busy_o(fr_busy), .done_o(fr_done), .result_o(fr_result),
      .rep_words_o(fr_repn), .fault_o(fr_fault));

    // ---- FSM ---------------------------------------------------------------
    typedef enum logic [5:0] {
      StIdle, StPollFire, StPollCap, StPollNext, StPollGap, StIdleWr,
      StDecFire, StDecWait, StFrontWait,
      StTrFire, StTrCap, StTrExec, StTrDo,
      StOtReq, StOtCpl, StOtDo, StCreate,
      StWinNext, StWaitVq, StWaitR, StWaitSem,
      StXsTuple, StXsRep, StXsOpen, StCrRingP,
      StApWr, StHeadWr, StStatWr, StNext, StDecNext, StXsDone,
      StFatal, StFatalWr, StFatalNext, StFatalWr2
    } state_e;
    state_e state_q;
    state_e tr_ret_q;
    logic [63:0] cr_off_q, cr_sz_q;
    logic [31:0] cr_idl0_q, cr_idl1_q, cr_hd_q, cr_tl_q, cr_st_q;
    logic [31:0] cr_bof_q,  cr_bsz_q,  cr_eof_q, cr_esz_q;
    logic [7:0]  cr_free_q;
    logic        cr_nofree_q, cr_dup_q;
    // pragma translate_off
`ifndef SYNTHESIS
    // +pump_fatal_trace: name the state (and decoder fault) that
    // entered StFatal — a ring FATAL otherwise only shows as status bit1
    state_e dbg_prev_q;
    always @(posedge clk_i) begin
      dbg_prev_q <= state_q;
      if (state_q == StFatal && dbg_prev_q != StFatal && $test$plusargs("pump_fatal_trace"))
        $display("[pump_fatal t=%0t] from %s", $time, dbg_prev_q.name());
      if (state_q == StDecWait && dec_done && $test$plusargs("pump_fatal_trace") &&
          (dec_op.fault != APU_VN_FAULT_NONE || dec_op.words > 16'(TBUF)))
        $display("[pump_fatal t=%0t] dec cmd=%0d words=%0d fault=%0d depth=%0d",
                 $time, dec_op.cmd_type, dec_op.words, dec_op.fault, depth_q);
    end
`endif
    // pragma translate_on

    // ---- stream byte addressing --------------------------------------------
    // byte offset of a word index within the current stream
    function automatic logic [APU_VG_AP_WORD_W-1:0] apw(input logic [31:0] boff);
      if (st_q[depth_q].kind == SK_RING)
        return ring_q[st_q[depth_q].ring].buf_w +
               APU_VG_AP_WORD_W'(((st_q[depth_q].base_head + boff) &
                    (ring_q[st_q[depth_q].ring].buf_size - 32'd1))
                   >> 2);
      return st_q[depth_q].base_w + APU_VG_AP_WORD_W'(boff >> 2);
    endfunction

    // H-RL4 Stage-1 guest-memory single-adder descriptor lookup from REGISTERED mp_p_gmboff_q!
    // Breaks the 4-adder rd_boff -> gm_boff -> gm_hit -> gm_sub -> gm_addr 74-FO4 chain in half!
    logic        mp_p_v_q, mp_p_we_q, mp_p_dom_q, mp_p_gm_q, mp_p_ap_q;
    logic [31:0] mp_p_gmboff_q, mp_p_apboff_q;
    logic [63:0] mp_p_addr_q, mp_p_wdata_q;
    logic [7:0]  mp_p_wstrb_q;

    wire [3:0]  gm_hit_w  = {
        (xs_n_q > 4'd3) && !xs_d_q[3].write && (mp_p_gmboff_q >= xs_off_q[3]) && (mp_p_gmboff_q < xs_end_q[3]),
        (xs_n_q > 4'd2) && !xs_d_q[2].write && (mp_p_gmboff_q >= xs_off_q[2]) && (mp_p_gmboff_q < xs_end_q[2]),
        (xs_n_q > 4'd1) && !xs_d_q[1].write && (mp_p_gmboff_q >= xs_off_q[1]) && (mp_p_gmboff_q < xs_end_q[1]),
        (xs_n_q > 4'd0) && !xs_d_q[0].write && (mp_p_gmboff_q >= xs_off_q[0]) && (mp_p_gmboff_q < xs_end_q[0])
    };
    wire [1:0]  gm_sel_w  = gm_hit_w[0] ? 2'd0 : gm_hit_w[1] ? 2'd1 : gm_hit_w[2] ? 2'd2 : gm_hit_w[3] ? 2'd3 : 2'd0;
    wire [31:0] gm_sub_w  = (|gm_hit_w) ? (mp_p_gmboff_q - xs_off_q[gm_sel_w]) : mp_p_gmboff_q;
    wire [63:0] gm_addr_w = xs_d_q[gm_sel_w].addr + {32'h0, gm_sub_w};
    wire [63:0] ap_addr_w = {(62-APU_VG_AP_WORD_W)'(1'b0), apw(mp_p_apboff_q), 2'b00};

    // combined decoder read strobe (vndec or vnfront cs)
    logic        cs_re;
    logic [15:0] cs_addr;
    assign cs_re   = dec_re | fr_cre;
    assign cs_addr = dec_re ? dec_addr : fr_caddr;
    logic cs_via_gm;
    assign cs_via_gm = st_q[depth_q].kind == SK_LIN_GM;

    // ---- pump's own aperture/guest access ------------------------------------
    logic pump_re, pump_we, pump_gm;
    logic [APU_VG_AP_WORD_W-1:0] pump_addr;
    // A85 3-input CSA + A122 PushSelect: eliminates chained (tb_base + tb_i) -> + pos CPA!
    logic [31:0] rd_boff;
    wire  [31:0] rd_tr_boff_w = st_q[depth_q].pos + {14'h0, tb_base_q, 2'b00} + {14'h0, tb_i, 2'b00};
    wire  [31:0] rd_cs_boff_w = st_q[depth_q].pos + {14'h0, cs_addr, 2'b00};
    assign rd_boff = (state_q == StTrFire) ? rd_tr_boff_w : rd_cs_boff_w;

    assign pump_re = (state_q == StPollFire &&
                      ring_q[poll_q].live && !ring_q[poll_q].fatal &&
                      !ring_q[poll_q].parked) ||
                     ((state_q == StTrFire) && !cs_via_gm);
    assign pump_gm = (state_q == StTrFire) && cs_via_gm;
    assign pump_we = (state_q == StApWr)   || (state_q == StIdleWr) ||
                     (state_q == StHeadWr) || (state_q == StStatWr) ||
                     (state_q == StFatalWr) || (state_q == StFatalWr2);
    always_comb begin
      pump_addr = '0;
      unique case (state_q)
        StPollFire: pump_addr = ring_q[poll_q].tail_w;
        StTrFire:   pump_addr = apw(rd_boff);
        default:    pump_addr = wr_addr_q;
      endcase
    end

    // ---- shared mp port arbitration ------------------------------------------
    // One request outstanding.  Fixed pick order: pump writes, front
    // reply writes, front descriptor-aperture traffic, front/decoder
    // CS reads, pump ring/transport reads.
    // The pick is academic — the engines serialize themselves (front
    // runs alone, pump write/read states run while it is idle) — but
    // a stall is always safe since every requester holds its request.
    typedef enum logic [2:0] {
      OW_NONE, OW_PWR, OW_FRW, OW_FAP, OW_DEC, OW_FRD, OW_PRD, OW_BWR
    } owner_e;
    owner_e src;
    owner_e rsp_owner_q;
    logic   rsp_hi_q;          // addr[2] of the accepted request
    logic [APU_VG_AP_WORD_W-1:0] fr_waddr;
    assign fr_waddr = rep_base_w_q + APU_VG_AP_WORD_W'(fr_raddr);

    // ---- background ALIVE refresher ------------------------------------------
    // The guest clears a ring's ALIVE bit while it waits (on a seqno
    // or on ring space) and aborts if the renderer never re-asserts
    // it.  The idle-poll and head-publish refreshes only fire while
    // the poll loop or command stream advances; a single long command
    // (an ObjTab sweep can take orders of magnitude longer than the
    // guest's wait window) starves both.  Every AliveTick cycles all
    // live rings get a bare ALIVE write through a low-priority owner.
    localparam int unsigned AliveTick = 1 << AliveTickLog2;
    logic [AliveTickLog2-1:0] alive_tk_q;
    logic [Rings-1:0] alive_pend_q;
    // §7b exception contract: one-shot FATAL status writes queued by
    // the cmdexec watchdog's device-loss pulse — they take precedence
    // over the ALIVE refresh so the guest's ring watchdog sees the
    // fault on the earliest possible read
    logic [Rings-1:0] fatal_pend_q;
    logic [RIdxW-1:0] bg_idx_q;
    logic             bg_we;
    logic             bg_fatal;
    logic [RIdxW-1:0] bg_idx;
    logic [APU_VG_AP_WORD_W-1:0] bg_addr;
    logic [31:0]      bg_data;
    wire bg_done = mp_rvalid_i && rsp_owner_q == OW_BWR;
    // H-PT2: parallel genvar ring heartbeat/fatal eligibility + prefix-OR isolate (<= 8 FO4)
    logic [Rings-1:0] bg_fat_v, bg_alv_v, bg_sel_v;
    for (genvar i = 0; i < Rings; i++) begin : g_bg_elig
      wire not_killed = !(ctx_kill_valid_i && (ring_q[i].ctx == ctx_kill_id_i));
      assign bg_fat_v[i] = fatal_pend_q[i] && ring_q[i].live && not_killed;
      assign bg_alv_v[i] = alive_pend_q[i] && ring_q[i].live && !ring_q[i].fatal && not_killed;
    end
    wire bg_any_fat = |bg_fat_v;
    wire bg_any_alv = |bg_alv_v;
    assign bg_sel_v = bg_any_fat ? bg_fat_v : bg_alv_v;
    wire [6:0] bg_ctz_w = g6lc_apu_bitops_pkg::f_ctz64(64'(bg_sel_v));
    wire [RIdxW-1:0] bg_idx_raw_w = bg_ctz_w[RIdxW-1:0];
    // H-RL4: 1-cycle staged background heartbeat pick (severs f_ctz64 -> ring_q[bg_idx] -> mp_p_*_q!)
    logic                      bg_cand_v_q, bg_cand_fat_q;
    logic [RIdxW-1:0]          bg_cand_idx_q;
    logic [APU_VG_AP_WORD_W-1:0] bg_cand_addr_q;
    logic [31:0]               bg_cand_data_q;
    wire bg_cand_live_w = bg_cand_v_q && ring_q[bg_cand_idx_q].live &&
                          !(ctx_kill_valid_i && (ring_q[bg_cand_idx_q].ctx == ctx_kill_id_i)) &&
                          (bg_cand_fat_q ? fatal_pend_q[bg_cand_idx_q]
                                         : (alive_pend_q[bg_cand_idx_q] && !ring_q[bg_cand_idx_q].fatal));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        bg_cand_v_q    <= 1'b0;
        bg_cand_fat_q  <= 1'b0;
        bg_cand_idx_q  <= '0;
        bg_cand_addr_q <= '0;
        bg_cand_data_q <= '0;
      end else if ((mp_acc_w && src == OW_BWR) || bg_done) begin
        bg_cand_v_q <= 1'b0;
      end else if (bg_any_fat || bg_any_alv) begin
        bg_cand_v_q    <= 1'b1;
        bg_cand_fat_q  <= bg_any_fat;
        bg_cand_idx_q  <= bg_idx_raw_w;
        bg_cand_addr_q <= ring_q[bg_idx_raw_w].status_w;
        bg_cand_data_q <= APU_VNRING_ALIVE |
                          (bg_any_fat ? APU_VNRING_FATAL : 32'h0) |
                          (ring_q[bg_idx_raw_w].idle ? APU_VNRING_IDLE : 32'h0);
      end else begin
        bg_cand_v_q <= 1'b0;
      end
    end
    assign bg_we    = bg_cand_live_w;
    assign bg_fatal = bg_cand_fat_q;
    assign bg_idx   = bg_cand_idx_q;
    assign bg_addr  = bg_cand_addr_q;
    assign bg_data  = bg_cand_data_q;
    // H-RL4 2-stage registered mp launch pipe (mp_p_*_q -> mp_buf_*_q: cuts 74-FO4 gm_addr cone!)
    logic        mp_req_w, mp_we_w, mp_dom_w, mp_gm_w, mp_ap_w;
    logic [63:0] mp_addr_w, mp_wdata_w;
    logic [7:0]  mp_wstrb_w;
    logic        mp_buf_v_q, mp_buf_we_q, mp_buf_dom_q;
    logic [63:0] mp_buf_addr_q, mp_buf_wdata_q;
    logic [7:0]  mp_buf_wstrb_q;
    owner_e      mp_p_src_q;
    owner_e      mp_buf_src_q;

    wire        mp_acc_w  = !mp_p_v_q && !mp_buf_v_q && (rsp_owner_q == OW_NONE);

    assign mp_req_o   = mp_buf_v_q;
    assign mp_we_o    = mp_buf_we_q;
    assign mp_dom_o   = mp_buf_dom_q;
    assign mp_addr_o  = mp_buf_addr_q;
    assign mp_wdata_o = mp_buf_wdata_q;
    assign mp_wstrb_o = mp_buf_wstrb_q;

    always_comb begin
      src        = OW_NONE;
      mp_req_w   = 1'b0;
      mp_we_w    = 1'b0;
      mp_dom_w   = 1'b0;
      mp_gm_w    = 1'b0;
      mp_ap_w    = 1'b0;
      mp_addr_w  = '0;
      mp_wdata_w = '0;
      mp_wstrb_w = '0;
      if (!mp_acc_w) begin end
      else if (pump_we) begin
        src        = OW_PWR;
        mp_req_w   = 1'b1;
        mp_we_w    = 1'b1;
        mp_dom_w   = 1'b1;
        mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), wr_addr_q, 2'b00};
        mp_wdata_w = {2{wr_data_q}};
        mp_wstrb_w = wr_addr_q[0] ? 8'hF0 : 8'h0F;
      end else if (fr_rwe) begin
        src        = OW_FRW;
        mp_req_w   = 1'b1;
        mp_we_w    = 1'b1;
        mp_dom_w   = 1'b1;
        mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), fr_waddr, 2'b00};
        mp_wdata_w = {2{fr_wdata}};
        mp_wstrb_w = fr_waddr[0] ? 8'hF0 : 8'h0F;
      end else if (fap_req) begin
        src        = OW_FAP;
        mp_req_w   = 1'b1;
        mp_we_w    = fap_we;
        mp_dom_w   = 1'b1;
        mp_addr_w  = {32'h0, fap_addr};
        mp_wdata_w = fap_wdata;
        mp_wstrb_w = fap_wstrb;
      end else if (bg_we) begin
        src        = OW_BWR;
        mp_req_w   = 1'b1;
        mp_we_w    = 1'b1;
        mp_dom_w   = 1'b1;
        mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), bg_addr, 2'b00};
        mp_wdata_w = {2{bg_data}};
        mp_wstrb_w = bg_addr[0] ? 8'hF0 : 8'h0F;
      end else if (cs_re) begin
        src       = dec_re ? OW_DEC : OW_FRD;
        mp_req_w  = 1'b1;
        mp_we_w   = 1'b0;
        mp_dom_w  = !cs_via_gm;
        mp_gm_w   =  cs_via_gm;
        mp_ap_w   = !cs_via_gm;
      end else if (pump_re) begin
        src       = OW_PRD;
        mp_req_w  = 1'b1;
        mp_we_w   = 1'b0;
        mp_dom_w  = 1'b1;
        mp_ap_w   = (state_q == StTrFire);
        mp_addr_w = {(62-APU_VG_AP_WORD_W)'(1'b0), pump_addr, 2'b00};
      end else if (pump_gm) begin
        src       = OW_PRD;
        mp_req_w  = 1'b1;
        mp_we_w   = 1'b0;
        mp_dom_w  = 1'b0;
        mp_gm_w   = 1'b1;
      end
    end

    // response routing: the pending request's owner sees rvalid; the
    // 32-bit payload is the half selected by the issued address bit 2
    logic [31:0] mp_rd32;
    assign mp_rd32    = rsp_hi_q ? mp_rdata_i[63:32] : mp_rdata_i[31:0];
    assign dec_rdy    = mp_acc_w && src == OW_DEC;
    assign fr_cs_rdy  = mp_acc_w && src == OW_FRD;
    assign fr_rep_rdy = mp_acc_w && src == OW_FRW;
    assign fap_rdy    = mp_acc_w && src == OW_FAP;
    assign fap_done   = mp_rvalid_i && rsp_owner_q == OW_FAP;
    assign dec_rv       = mp_rvalid_i && rsp_owner_q == OW_DEC;
    assign fr_cs_rv     = mp_rvalid_i && rsp_owner_q == OW_FRD;
    assign fr_rep_done  = mp_rvalid_i && rsp_owner_q == OW_FRW;
    logic pump_rd_done, pump_wr_done;
    assign pump_rd_done = mp_rvalid_i && rsp_owner_q == OW_PRD;
    assign pump_wr_done = mp_rvalid_i && rsp_owner_q == OW_PWR;
    // ctx-kill same-cycle guard: a kill pulse landing in the cycle a
    // ring stream was about to publish head or write FATAL status must
    // still suppress the write (the registered retire applies from
    // the next cycle)
    wire kill_strm = ctx_kill_valid_i &&
                     st_q[depth_q].ctx == ctx_kill_id_i;
    wire kill_strm0 = ctx_kill_valid_i &&
                      st_q[0].ctx == ctx_kill_id_i;
    assign dec_rdata = mp_rd32;
    assign fr_rdata  = mp_rd32;

    // ---- ObjTab mux (front while busy, pump otherwise) ------------------------
    logic pump_ot_v, pump_ot_cpl_rdy;
    apu_objtab_req_t pump_ot_req;
    assign ot_req_valid_o = fr_busy ? fr_ot_v : pump_ot_v;
    assign ot_req_o       = fr_busy ? fr_ot_req : pump_ot_req;
    assign ot_cpl_ready_o = fr_busy ? fr_cpl_rdy : pump_ot_cpl_rdy;
    assign cr_req_valid_o = fr_cr_v;
    assign cr_req_o = fr_cr_req;
    assign cr_cpl_ready_o = fr_cr_cpl_rdy;
    assign op_req_valid_o = fr_op_v;
    assign op_req_o = fr_op_req;
    assign op_cpl_ready_o = fr_op_cpl_rdy;

    // pump's own ObjTab request: LOOKUP a transport resource id
    // (kind is enforced for non-ALLOC resolves -> BLOB_SHMEM)
    assign pump_ot_req = '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VG_ID_TAG | {32'h0, t_rid_q},
                           kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
                           default: '0};
    assign pump_ot_v = state_q == StOtReq;
    assign pump_ot_cpl_rdy = state_q == StOtCpl;

    // the idle-poll sweep reports busy so observers see a sweep in
    // progress, but the inter-round backoff wait is quiescent: a
    // completed sweep that found no work deasserts busy_o exactly
    // where the un-paced loop used to pass through StIdle
    assign busy_o = state_q != StIdle && state_q != StPollGap;
    // a parked execbuffer stream keeps vgctl waiting (xs_active) and
    // parks claim the execbuffer slot: a second in-flight vq stream
    // would collide with the saved stack on resume
    assign xs_ready_o = state_q == StIdle && rst_ni &&
                        !park_q[Rings].live;
    assign xs_done_o = state_q == StXsDone;
    assign xs_fault_o = fatal_stream_q;
    assign xs_active_o = (st_q[0].live && st_q[0].kind == SK_LIN_GM) ||
                         park_q[Rings].live;
    for (genvar g = 0; g < Rings; g++) begin : g_ring_obs
      assign ring_active_o[g] = ring_q[g].live && !ring_q[g].fatal;
      // aperture status image: {ALIVE,FATAL,IDLE} (bit2/bit1/bit0)
      assign ring_status_o[g] =
        {29'h0, ring_q[g].live, ring_q[g].fatal, ring_q[g].idle};
      assign ring_head_o[g] = ring_q[g].head;
      assign ring_extra_w_o[g] = ring_q[g].extra_w;
    end

    // ring lookup by (ctx, handle) / first free slot (fixture sized):
    // Venus ring handles are per-context — Mesa's ring id is a
    // per-process counter, so two contexts legitimately hold the same
    // handle; a handle-addressed record must only ever reach the ring
    // its own context owns
    function automatic int ring_of(input logic [63:0] h,
                                   input logic [7:0] ctx);
      for (int i = 0; i < Rings; i++)
        if (ring_q[i].live && ring_q[i].handle == h &&
            ring_q[i].ctx == ctx) return i;
      return -1;
    endfunction
    function automatic int ring_free();
      for (int i = 0; i < Rings; i++)
        if (!ring_q[i].live) return i;
      return -1;
    endfunction

    // live ring g's poll tail or command buffer collides with a
    // candidate ring window [lo,hi) (or its buffer covers the
    // candidate): the guest reused the shmem window without
    // vkDestroyRingMESA (process teardown frees the blob while
    // the device slot stays live); the stale slot's cached head
    // would mis-frame the new owner's stream and its FATAL/idle
    // status writes would corrupt it, so the slot is retired
    function automatic logic ring_overlap(input int g,
        input logic [APU_VG_AP_WORD_W-1:0] lo,
        input logic [APU_VG_AP_WORD_W-1:0] hi);
      return ring_q[g].live &&
             ((lo <= ring_q[g].tail_w && ring_q[g].tail_w < hi) ||
              (lo <= ring_q[g].buf_w  && ring_q[g].buf_w  < hi) ||
              (ring_q[g].buf_w <= lo &&
               lo < ring_q[g].buf_w +
                    APU_VG_AP_WORD_W'(ring_q[g].buf_size >> 2)));
    endfunction

    // power of two and non-zero
    function automatic logic pow2nz(input logic [31:0] v);
      return v != 32'h0 && (v & (v - 32'd1)) == 32'h0;
    endfunction

    // H-RL1 hoisted descriptor prefix lengths (zero blocking locals inside always_ff!)
    wire [31:0] xs_l0_w = (xs_ndesc_i > 4'd0 && !xs_desc_i[0].write) ? xs_desc_i[0].len : 32'h0;
    wire [31:0] xs_l1_w = (xs_ndesc_i > 4'd1 && !xs_desc_i[1].write) ? xs_desc_i[1].len : 32'h0;
    wire [31:0] xs_l2_w = (xs_ndesc_i > 4'd2 && !xs_desc_i[2].write) ? xs_desc_i[2].len : 32'h0;
    wire [31:0] xs_l3_w = (xs_ndesc_i > 4'd3 && !xs_desc_i[3].write) ? xs_desc_i[3].len : 32'h0;
    wire [31:0] xs_e0_w = xs_l0_w;
    wire [31:0] xs_e1_w = xs_l0_w + xs_l1_w;
    wire [31:0] xs_e2_w = xs_e1_w + xs_l2_w;
    wire [31:0] xs_e3_w = xs_e2_w + xs_l3_w;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= StIdle;
        for (int i = 0; i < Rings; i++) ring_q[i] <= '{default: '0};
        // Rings+1 slots unrolls past Verilator's 64-iteration limit at
        // Rings=64 (BLKLOOPINIT drops NBA in rolled loops): the exec
        // stream slot is split out to keep the loop at Rings
        for (int i = 0; i < Rings; i++) park_q[i] <= '{default: '0};
        park_q[Rings] <= '{default: '0};
        for (int i = 0; i < SEM_N; i++) sem_q[i] <= '{default: '0};
        st_q[0] <= '{default: '0}; st_q[1] <= '{default: '0};
        depth_q <= 1'b0; fatal_stream_q <= 1'b0;
        for (int i = 0; i < APU_VG_MAX_DESC; i++) begin
          xs_d_q[i] <= '{default: '0};
          xs_off_q[i] <= '0;
          xs_end_q[i] <= '0;
        end
        xs_n_q <= '0; xs_boff_q <= '0;
        rep_live_q <= 1'b0; rep_base_w_q <= '0;
        rep_size_q <= '0; rep_pos_q <= '0; vq_seqno_q <= '0;
        for (int i = 0; i < TBUF; i++) begin
          tbuf[0][i] <= '0; tbuf[1][i] <= '0;
        end
        tb_i <= '0; tb_base_q <= '0; tb_n_q <= '0;
        tr_ret_q <= StIdle;
        cmd_words_q <= '{default: '0}; cmd_type_q <= '{default: '0};
        cmd_cn_q <= '{default: '0};
        t_hnd_q <= '0; t_val_q <= '0; t_off64_q <= '0; t_size64_q <= '0;
        t_rid_q <= '0;
        xs_cnt_q <= '0; xs_i_q <= '0;
        xs_tb_q <= '0; xs_rp_q <= '0;
        blob_base_w_q <= '0; blob_size_q <= '0;
        wr_addr_q <= '0; wr_data_q <= '0;
        poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
        rsp_owner_q <= OW_NONE; rsp_hi_q <= 1'b0;
        mp_p_v_q <= 1'b0; mp_p_we_q <= 1'b0; mp_p_dom_q <= 1'b0;
        mp_p_gm_q <= 1'b0; mp_p_ap_q <= 1'b0;
        mp_p_gmboff_q <= '0; mp_p_apboff_q <= '0;
        mp_p_addr_q <= '0; mp_p_wdata_q <= '0; mp_p_wstrb_q <= '0;
        mp_p_src_q <= OW_NONE;
        mp_buf_v_q <= 1'b0; mp_buf_we_q <= 1'b0; mp_buf_dom_q <= 1'b0;
        mp_buf_addr_q <= '0; mp_buf_wdata_q <= '0; mp_buf_wstrb_q <= '0;
        mp_buf_src_q <= OW_NONE;
        dec_start_q <= 1'b0; fr_start_q <= 1'b0;
        alive_tk_q <= '0; alive_pend_q <= '0; bg_idx_q <= '0;
        fatal_pend_q <= '0;
      end else begin
        dec_start_q <= 1'b0;
        fr_start_q <= 1'b0;
        // 2-stage registered mp launch pipe: mp_p_*_q -> mp_buf_*_q
        if (mp_rvalid_i)
          rsp_owner_q <= OW_NONE;
        if (mp_buf_v_q && mp_ready_i) begin
          mp_buf_v_q  <= 1'b0;
          rsp_owner_q <= mp_buf_src_q;
          rsp_hi_q    <= mp_buf_addr_q[2];
        end else if (mp_p_v_q && !mp_buf_v_q) begin
          mp_p_v_q       <= 1'b0;
          mp_buf_v_q     <= 1'b1;
          mp_buf_we_q    <= mp_p_we_q;
          mp_buf_dom_q   <= mp_p_dom_q;
          mp_buf_addr_q  <= mp_p_gm_q ? gm_addr_w : (mp_p_ap_q ? ap_addr_w : mp_p_addr_q);
          mp_buf_wdata_q <= mp_p_wdata_q;
          mp_buf_wstrb_q <= mp_p_wstrb_q;
          mp_buf_src_q   <= mp_p_src_q;
        end else if (mp_acc_w && mp_req_w) begin
          mp_p_v_q      <= 1'b1;
          mp_p_we_q     <= mp_we_w;
          mp_p_dom_q    <= mp_dom_w;
          mp_p_gm_q     <= mp_gm_w;
          mp_p_ap_q     <= mp_ap_w;
          mp_p_gmboff_q <= xs_boff_q + rd_boff;
          mp_p_apboff_q <= rd_boff;
          mp_p_addr_q   <= mp_addr_w;
          mp_p_wdata_q  <= mp_wdata_w;
          mp_p_wstrb_q  <= mp_wstrb_w;
          mp_p_src_q    <= src;
          if (src == OW_BWR) bg_idx_q <= bg_idx;
        end

        // ring ALIVE heartbeat: every AliveTick cycles every live ring
        // gets a pending write; a completed (or dead) ring clears its
        // bit, a ring that dies while pending cancels the write — its
        // aperture blob can already belong to another context
        alive_tk_q <= alive_tk_q + AliveTickLog2'(1);
        if (&alive_tk_q) begin
          for (int i = 0; i < Rings; i++)
            if (ring_q[i].live && !ring_q[i].fatal)
              alive_pend_q[i] <= 1'b1;
        end
        for (int i = 0; i < Rings; i++)
          if (!ring_q[i].live) alive_pend_q[i] <= 1'b0;
        for (int i = 0; i < Rings; i++)
          if (!ring_q[i].live) fatal_pend_q[i] <= 1'b0;
        if (bg_done) begin
          alive_pend_q[bg_idx_q] <= 1'b0;
          fatal_pend_q[bg_idx_q] <= 1'b0;
        end

        // §7b exception contract device loss: cmdexec's watchdog found
        // an engine that never returned — mark the context's rings
        // FATAL *and* publish the status (the aperture blob is still
        // mapped, unlike ctx_kill).  Streams and parked waits of the
        // ctx demote exactly like CTX_DESTROY so nothing ever writes
        // their heads again; the executor is already dead, so the
        // rings drain.
        if (devlost_valid_i) begin
          for (int i = 0; i < Rings; i++)
            if (ring_q[i].live && ring_q[i].ctx == devlost_ctx_i &&
                !ring_q[i].fatal) begin
              ring_q[i].fatal    <= 1'b1;
              fatal_pend_q[i]    <= 1'b1;
            end
          for (int i = 0; i < 2; i++)
            if (st_q[i].live && st_q[i].ring_stream &&
                st_q[i].ctx == devlost_ctx_i)
              st_q[i].ring_stream <= 1'b0;
          for (int i = 0; i < Rings; i++)
            if (park_q[i].live &&
                park_q[i].st0.ctx == devlost_ctx_i)
              park_q[i].live <= 1'b0;
          if (park_q[Rings].live &&
              park_q[Rings].st0.ctx == devlost_ctx_i)
            park_q[Rings].live <= 1'b0;
        end

        // §12.3 5b-r2 CTX_DESTROY: retire every live ring of the dead
        // context with NO status write — the aperture window can be
        // re-assigned to another context's memory blob at once, and a
        // dead ring must never write FATAL/IDLE there.  In-flight ring
        // streams of that ctx are demoted (ring_stream <= 0) so they
        // neither publish head (StNext gate) nor write status on fault
        // (StFatal gate); they still drain their bytes harmlessly —
        // ObjTab lookups under the tombstoned ctx fail truthfully.
        // ring_overlap stays as defence in depth for window reuse.
        if (ctx_kill_valid_i) begin
          for (int i = 0; i < Rings; i++)
            if (ring_q[i].live && ring_q[i].ctx == ctx_kill_id_i)
              ring_q[i].live <= 1'b0;
          for (int i = 0; i < 2; i++)
            if (st_q[i].live && st_q[i].ring_stream &&
                st_q[i].ctx == ctx_kill_id_i)
              st_q[i].ring_stream <= 1'b0;
          // parked streams of the dead ctx die with it — their rings
          // are already being tombstoned above
          for (int i = 0; i < Rings; i++)
            if (park_q[i].live &&
                park_q[i].st0.ctx == ctx_kill_id_i)
              park_q[i].live <= 1'b0;
          // exec-stream park slot (loop split for the unroll limit)
          if (park_q[Rings].live &&
              park_q[Rings].st0.ctx == ctx_kill_id_i)
            park_q[Rings].live <= 1'b0;
        end

        unique case (state_q)
          // ------------------------------------------------------------
          StIdle: begin
            if (park_take) begin
              // a parked stream's wait resolved — restore its stack
              // and re-decode the record (pos was never advanced past
              // it): t_hnd_q/t_val_q/tbuf/cmd_words_q have been reused
              // by other streams, so the wait state must re-stage its
              // operands.  A satisfied wait then takes StNext; a dead
              // waited ring takes the same ring_of-miss StFatal the
              // original execution would have
              st_q[0] <= park_q[park_idx].st0;
              st_q[1] <= park_q[park_idx].st1;
              depth_q <= park_q[park_idx].depth;
              if (park_q[park_idx].st0.ring_stream)
                ring_q[park_q[park_idx].st0.ring].parked <= 1'b0;
              park_q[park_idx].live <= 1'b0;
              fatal_stream_q <= 1'b0;
              state_q <= StDecFire;
            end else if (xs_valid_i) begin
              gap_q <= '0; gap_cnt_q <= '0;   // new work: no backoff
              xs_d_q <= xs_desc_i;
              xs_n_q <= xs_ndesc_i;
              xs_boff_q <= xs_off_i;
              xs_off_q[0] <= 32'h0;    xs_end_q[0] <= xs_e0_w;
              xs_off_q[1] <= xs_e0_w;  xs_end_q[1] <= xs_e1_w;
              xs_off_q[2] <= xs_e1_w;  xs_end_q[2] <= xs_e2_w;
              xs_off_q[3] <= xs_e2_w;  xs_end_q[3] <= xs_e3_w;
              st_q[0] <= '{live: 1'b1, kind: SK_LIN_GM, ring: '0,
                           base_head: '0, base_w: '0,
                           bytes: xs_bytes_i, pos: '0,
                           ctx: xs_ctx_i, ring_stream: 1'b0};
              depth_q <= 1'b0;
              fatal_stream_q <= 1'b0;
              state_q <= StDecFire;
            end else begin
              poll_q <= '0;
              state_q <= StPollFire;
            end
          end

          // ---- idle poll loop ----------------------------------------------
          StPollFire: begin
            // mp request on ring_q[poll_q].tail_w while in this state;
            // parked rings hold their in-flight window in park_q and
            // must not be re-polled (head/pos would desync)
            if (ring_q[poll_q].live && !ring_q[poll_q].fatal &&
                !ring_q[poll_q].parked) begin
              if (mp_acc_w && src == OW_PRD)
                state_q <= StPollCap;
            end else if (ring_q[poll_q].live && !ring_q[poll_q].fatal) begin
              // parked on a seqno wait: the ring cannot be re-polled
              // without desyncing head/pos, but a guest blocked on
              // that wait still needs ALIVE re-asserted — refresh on
              // the same idle_to cadence, without the IDLE bit
              if (ring_q[poll_q].idle_cnt + 32'd1 >=
                  ring_q[poll_q].idle_to) begin
                ring_q[poll_q].idle_cnt <= '0;
                wr_addr_q <= ring_q[poll_q].status_w;
                wr_data_q <= APU_VNRING_ALIVE |
                             (ring_q[poll_q].idle ? APU_VNRING_IDLE
                                                  : 32'h0);
                state_q   <= StIdleWr;
              end else begin
                ring_q[poll_q].idle_cnt <=
                  ring_q[poll_q].idle_cnt + 32'd1;
                if (poll_q == RIdxW'(Rings - 1)) state_q <= StPollGap;
                else poll_q <= poll_q + RIdxW'(1);
              end
            end else if (poll_q == RIdxW'(Rings - 1))
              state_q <= StPollGap;   // idle round complete
            else
              poll_q <= poll_q + RIdxW'(1);
          end
          StPollCap: begin
            if (pump_rd_done) begin
              // cache the observed guest tail: the semaphore-resource
              // wait's pending predicate (tail > head) is evaluated
              // combinationally in park_take, so the value must live
              // in a register refreshed on every successful poll
              if (!mp_err_i) ring_q[poll_q].tail <= mp_rd32;
              if (mp_err_i) begin
                // aperture miss on the ring tail: FATAL like a decode
                // fault, keep polling the rest
                ring_q[poll_q].fatal <= 1'b1;
                state_q <= StPollNext;
              end else if (mp_rd32 > ring_q[poll_q].head) begin
                st_q[0] <= '{live: 1'b1, kind: SK_RING, ring: poll_q,
                             base_head: ring_q[poll_q].head,
                             base_w: '0,
                             bytes: mp_rd32 - ring_q[poll_q].head,
                             pos: '0, ctx: ring_q[poll_q].ctx,
                             ring_stream: 1'b1};
                depth_q <= 1'b0;
                fatal_stream_q <= 1'b0;
                ring_q[poll_q].idle_cnt <= '0;
                gap_q <= '0; gap_cnt_q <= '0;   // new tail: no backoff
                state_q <= StDecFire;
              end else begin
                if (ring_q[poll_q].idle_cnt + 32'd1 >=
                    ring_q[poll_q].idle_to) begin
                  // periodic ALIVE|IDLE refresh (the guest ring watchdog
                  // clears ALIVE while it waits and needs re-assertion);
                  // re-arm the counter so writes happen every idle_to
                  // rounds, not every round
                  ring_q[poll_q].idle <= 1'b1;
                  ring_q[poll_q].idle_cnt <= '0;
                  wr_addr_q <= ring_q[poll_q].status_w;
                  wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_IDLE;
                  state_q <= StIdleWr;
                end else begin
                  ring_q[poll_q].idle_cnt <=
                    ring_q[poll_q].idle_cnt + 32'd1;
                  state_q <= StPollNext;
                end
              end
            end
          end
          StIdleWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              state_q <= StPollNext;
            end
          end
          StPollNext: begin
            if (poll_q == RIdxW'(Rings - 1)) state_q <= StPollGap;
            else begin
              poll_q <= poll_q + RIdxW'(1);
              state_q <= StPollFire;
            end
          end
          // §12.3 E: inter-round backoff — sit here for `gap_q` cycles
          // (a zero gap still costs one state visit, i.e. the first
          // idle round waits ~1 cycle), then double the gap up to
          // PollGapMax and start the next sweep.  An execbuf push
          // aborts the wait immediately
          StPollGap: begin
            if (park_take) begin
              st_q[0] <= park_q[park_idx].st0;
              st_q[1] <= park_q[park_idx].st1;
              depth_q <= park_q[park_idx].depth;
              if (park_q[park_idx].st0.ring_stream)
                ring_q[park_q[park_idx].st0.ring].parked <= 1'b0;
              park_q[park_idx].live <= 1'b0;
              fatal_stream_q <= 1'b0;
              state_q <= StDecFire;
            end else if (xs_valid_i) begin
              gap_q <= '0; gap_cnt_q <= '0;
              state_q <= StIdle;
            end else if (gap_cnt_q + 9'd1 <
                         (gap_q == 9'd0 ? 9'd1 : gap_q)) begin
              gap_cnt_q <= gap_cnt_q + 9'd1;
            end else begin
              gap_cnt_q <= '0;
              // a parked wait must not starve behind the backoff —
              // cap the gap at the base while any entry is parked
              gap_q     <= park_any                        ? 9'd0 :
                           (gap_q == 9'd0)                 ? 9'd2 :
                           (gap_q >= 9'(PollGapMax / 2))   ? 9'(PollGapMax)
                                                          : {gap_q[7:0], 1'b0};
              poll_q    <= '0;
              state_q   <= StPollFire;
            end
          end

          // ---- decode the command at the stream cursor ----------------------
          StDecFire: begin
            dec_start_q <= 1'b1;
            state_q <= StDecWait;
          end
          StDecWait: begin
            if (dec_done) begin
              cmd_type_q[depth_q] <= dec_op.cmd_type;
              cmd_words_q[depth_q] <= dec_op.words;
              cmd_cn_q[depth_q] <= dec_op.chain_n;
              if (dec_op.fault != APU_VN_FAULT_NONE)
                state_q <= StFatal;
              else if ((dec_op.cmd_type <= 32'(TW - 1)) &&
                  APU_VN_ACT[dec_op.cmd_type[8:0]].act_class
                  == APU_VN_ACT_TRANSPORT) begin
                tb_i <= '0;
                tb_base_q <= '0;
                tr_ret_q <= StTrExec;
                if (dec_op.cmd_type == 32'hB4) begin
                  // ExecuteCommandStreams is cursor-driven: stage the
                  // 5-word header only; stream tuples and reply
                  // positions are fetched on demand so the record is
                  // never bounded by TBUF
                  tb_n_q  <= 7'd5;
                  state_q <= StTrFire;
                end else if (dec_op.words > 16'(TBUF)) begin
                  state_q <= StFatal;
                end else begin
                  tb_n_q  <= 7'(dec_op.words);
                  state_q <= StTrFire;
                end
              end else begin
                fr_start_q <= 1'b1;
                state_q <= StFrontWait;
              end
            end
          end

          // ---- vnfront executes a regular command ----------------------------
          StFrontWait: begin
            if (fr_done) begin
              if (fr_fault != APU_VN_FAULT_NONE) begin
                state_q <= StFatal;
              end else begin
                rep_pos_q <= rep_pos_q + 32'(fr_repn) * 32'd4;
                state_q <= StNext;
              end
            end
          end

          // ---- transport: stage the whole command into tbuf ------------------
          StTrFire: begin
            if (mp_acc_w && src == OW_PRD)
              state_q <= StTrCap;
          end
          StTrCap: begin
            if (pump_rd_done) begin
              if (mp_err_i) begin
                state_q <= StFatal;      // memory fault = decode fault
              end else begin
                tbuf[depth_q][tb_i] <= mp_rd32;
                tb_i <= tb_i + 6'd1;
                if (tb_i + 7'd1 >= tb_n_q)
                  state_q <= tr_ret_q;
                else
                  state_q <= StTrFire;
              end
            end
          end

          // ---- transport dispatch (args at fixed wire offsets) ---------------
          // layouts mirror vn_golden.py::TransportModel.t_cmd
          StTrExec: begin
            unique case (cmd_type_q[depth_q])
              32'hB2: begin // SetReply {rid w4, off w5-6, size w7-8}
                t_rid_q <= tbuf[depth_q][4];
                t_off64_q <= {tbuf[depth_q][6], tbuf[depth_q][5]};
                t_size64_q <= {tbuf[depth_q][8], tbuf[depth_q][7]};
                state_q <= StOtReq;
              end
              32'hB3: begin // SeekReply {pos w2-3}
                if (!rep_live_q || {tbuf[depth_q][3], tbuf[depth_q][2]} > 64'(rep_size_q))
                  state_q <= StFatal;
                else begin
                  rep_pos_q <= 32'({tbuf[depth_q][3], tbuf[depth_q][2]});
                  state_q <= StNext;
                end
              end
              32'hB4: begin // ExecuteCommandStreams
                // cursor-driven: the 5-word header is already staged;
                // a stream count wider than 16 bits cannot fit any
                // legal record (words are 16-bit), so it faults like
                // a truncated stream.  xs_rp_q = 7 + 5*cnt positions
                // the reply-position u64 array one multiply here only.
                if (depth_q || tbuf[depth_q][2] == 32'h0 ||
                    tbuf[depth_q][2][31:16] != 16'h0)
                  state_q <= StFatal;
                else begin
                  xs_cnt_q  <= tbuf[depth_q][2][15:0];
                  xs_i_q    <= '0;
                  xs_tb_q   <= 16'd5;
                  xs_rp_q   <= 16'd7 +
                               16'd5 * tbuf[depth_q][2][15:0];
                  tb_i      <= '0;
                  tb_base_q <= 16'd5;
                  tb_n_q    <= 7'd5;
                  tr_ret_q  <= StXsTuple;
                  state_q   <= StTrFire;
                end
              end
              32'hBC: begin // CreateRing
                // self fields start at f = 9 + 4*chain_n:
                //   f+0 flags, f+1 resourceId, f+2 off, f+4 size,
                //   f+6 idleTo, f+8 head, f+10 tail, f+12 status,
                //   f+14 buf, f+16 bufSize, f+18 extra, f+20 extraSize
                t_hnd_q <= {tbuf[depth_q][3], tbuf[depth_q][2]};
                t_rid_q <= tbuf[depth_q][10 + 4 * cmd_cn_q[depth_q]];
                state_q <= StOtReq;
              end
              32'hBD: begin // DestroyRing {hnd w2-3}
                t_hnd_q <= {tbuf[depth_q][3], tbuf[depth_q][2]};
                state_q <= StTrDo;
              end
              32'hBE: begin // NotifyRing {hnd w2-3}
                t_hnd_q <= {tbuf[depth_q][3], tbuf[depth_q][2]};
                state_q <= StTrDo;
              end
              32'hBF: begin // WriteRingExtra {hnd w2-3, off w4-5, val w6}
                t_hnd_q <= {tbuf[depth_q][3], tbuf[depth_q][2]};
                t_off64_q <= {tbuf[depth_q][5], tbuf[depth_q][4]};
                t_val_q <= 64'(tbuf[depth_q][6]);
                state_q <= StTrDo;
              end
              32'hFB: begin // SubmitVirtqueueSeqno {ring w2-3, seq w4-5}
                if ({tbuf[depth_q][5], tbuf[depth_q][4]} > vq_seqno_q)
                  vq_seqno_q <= {tbuf[depth_q][5], tbuf[depth_q][4]};
                state_q <= StNext;
              end
              32'hFC: begin // WaitVirtqueueSeqno {seq w2-3}
                if ({tbuf[depth_q][3], tbuf[depth_q][2]} <= vq_seqno_q)
                  state_q <= StNext;
                else
                  state_q <= StWaitVq;
              end
              32'hFD: begin // WaitRingSeqno {ring w2-3, seq w4-5}
                t_hnd_q <= {tbuf[depth_q][3], tbuf[depth_q][2]};
                t_val_q <= {tbuf[depth_q][5], tbuf[depth_q][4]};
                state_q <= StWaitR;
              end
              32'hF5: begin // vkWaitSemaphoreResourceMESA {sem u64 @ w4-5}
                t_hnd_q <= {tbuf[depth_q][5], tbuf[depth_q][4]};
                state_q <= StWaitSem;
              end
              32'hF6: begin // vkImportSemaphoreResourceMESA
                // the semaphore u64 and resourceId u32 close the
                // record after the pNext chain (len(w)==cmd_words_q):
                // sem = {w[-2], w[-3]}, resourceId = w[-1].  The tbuf
                // index is TBUF-wide ($clog2(40)=6), so the 16-bit
                // word-count arithmetic is narrowed to 6 bits.
                t_hnd_q <= {tbuf[depth_q][6'(cmd_words_q[depth_q] - 16'd2)],
                            tbuf[depth_q][6'(cmd_words_q[depth_q] - 16'd3)]};
                t_rid_q <= tbuf[depth_q][6'(cmd_words_q[depth_q] - 16'd1)];
                // resourceId 0 is the signaled sync-fd payload sentinel:
                // Mesa vn_queue.c sends it unconditionally for
                // IMPORTED_SYNC_FD and virglrenderer asserts
                // resourceId==0 with no blob lookup (imports a signaled
                // sync_fd -1 payload).  Bind directly through StOtDo's
                // 0xF6 arm — it consumes only t_hnd_q/t_rid_q, never the
                // ObjTab-resolved blob window — skipping the LOOKUP that
                // would fault on an absent blob 0.
                state_q <= (tbuf[depth_q][6'(cmd_words_q[depth_q] - 16'd1)]
                            == 32'd0) ? StOtDo : StOtReq;
              end
              default: state_q <= StFatal;
            endcase
          end

          // per-command direct actions
          StTrDo: begin
            unique case (cmd_type_q[depth_q])
              32'hBD: begin // DestroyRing
                if (ring_of(t_hnd_q, st_q[depth_q].ctx) < 0) state_q <= StFatal;
                else begin
                  ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].live <= 1'b0;
                  state_q <= StNext;
                end
              end
              32'hBE: begin // NotifyRing: clear IDLE (|= ~IDLE)
                if (ring_of(t_hnd_q, st_q[depth_q].ctx) < 0) state_q <= StFatal;
                else begin
                  ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].idle_cnt <= '0;
                  ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].idle <= 1'b0;
                  gap_q <= '0; gap_cnt_q <= '0;
                  wr_addr_q <= ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].status_w;
                  wr_data_q <= APU_VNRING_ALIVE |
                               (ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].fatal
                                ? APU_VNRING_FATAL : 32'h0);
                  state_q <= StApWr;
                end
              end
              32'hBF: begin // WriteRingExtra
                if (ring_of(t_hnd_q, st_q[depth_q].ctx) < 0) state_q <= StFatal;
                else if (t_off64_q + 64'd4 >
                         64'(ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].extra_size))
                  state_q <= StFatal;
                else begin
                  wr_addr_q <= ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].extra_w +
                               APU_VG_AP_WORD_W'(t_off64_q >> 2);
                  wr_data_q <= 32'(t_val_q);
                  state_q <= StApWr;
                end
              end
              default: state_q <= StFatal;
            endcase
          end

          // ---- ObjTab blob resolve (SetReply/ExecStreams/CreateRing) --------
          // hold valid until ready: the ObjTab port is arbitrated and
          // may not accept on the first cycle
          StOtReq: if (ot_req_ready_i) state_q <= StOtCpl;
          StOtCpl: begin
            if (ot_cpl_valid_i) begin
              if (ot_cpl_i.status != APU_OBJTAB_OK)
                state_q <= StFatal;
              else begin
                blob_base_w_q <=
                  APU_VG_AP_WORD_W'((ot_cpl_i.entry.bind_offset - APU_VG_SHM_BASE) >> 2);
                blob_size_q <= ot_cpl_i.entry.size;
                state_q <= StOtDo;
              end
            end
          end
          StOtDo: begin
            unique case (cmd_type_q[depth_q])
              32'hB2: begin // SetReply: window must fit the blob
                if (t_off64_q + t_size64_q > blob_size_q)
                  state_q <= StFatal;
                else begin
                  rep_live_q <= 1'b1;
                  rep_base_w_q <= blob_base_w_q + APU_VG_AP_WORD_W'(t_off64_q >> 2);
                  rep_size_q <= 32'(t_size64_q);
                  rep_pos_q <= '0;
                  state_q <= StNext;
                end
              end
              32'hB4: begin // window for stream xs_i_q
                if (t_off64_q + t_size64_q > blob_size_q)
                  state_q <= StFatal;
                else if (rep_live_q) begin
                  // positions array: n u64s at record words
                  // (7+5n+2i) — fetch this stream's pair on demand;
                  // blob_base_w_q/blob_size_q stay valid across the
                  // fetch (no ObjTab op in between)
                  tb_i      <= '0;
                  tb_base_q <= xs_rp_q;
                  tb_n_q    <= 7'd2;
                  tr_ret_q  <= StXsRep;
                  state_q   <= StTrFire;
                end else
                  state_q <= StXsOpen;
              end
              32'hBC: begin
                // 2-stage CreateRing (42.60 -> <=32.65 FO4): Stage 0 snapshots
                // the 12 dynamic tbuf[depth_q][K + 4*cmd_cn_q] words + ring_free!
                cr_off_q    <= {tbuf[depth_q][12 + 4 * cmd_cn_q[depth_q]],
                                tbuf[depth_q][11 + 4 * cmd_cn_q[depth_q]]};
                cr_sz_q     <= {tbuf[depth_q][14 + 4 * cmd_cn_q[depth_q]],
                                tbuf[depth_q][13 + 4 * cmd_cn_q[depth_q]]};
                cr_idl0_q   <= tbuf[depth_q][15 + 4 * cmd_cn_q[depth_q]];
                cr_idl1_q   <= tbuf[depth_q][16 + 4 * cmd_cn_q[depth_q]];
                cr_hd_q     <= tbuf[depth_q][17 + 4 * cmd_cn_q[depth_q]];
                cr_tl_q     <= tbuf[depth_q][19 + 4 * cmd_cn_q[depth_q]];
                cr_st_q     <= tbuf[depth_q][21 + 4 * cmd_cn_q[depth_q]];
                cr_bof_q    <= tbuf[depth_q][23 + 4 * cmd_cn_q[depth_q]];
                cr_bsz_q    <= tbuf[depth_q][25 + 4 * cmd_cn_q[depth_q]];
                cr_eof_q    <= tbuf[depth_q][27 + 4 * cmd_cn_q[depth_q]];
                cr_esz_q    <= tbuf[depth_q][29 + 4 * cmd_cn_q[depth_q]];
                cr_nofree_q <= (ring_free() < 0);
                cr_free_q   <= (ring_free() < 0) ? 8'h0 : 8'(ring_free());
                cr_dup_q    <= (ring_of(t_hnd_q, st_q[depth_q].ctx) >= 0);
                state_q     <= StCrRingP;
              end
              32'hF6: begin // ImportSemaphoreResource: blob resolved
                // APU_OBJTAB_OK above already proved the resourceId is
                // a live mapped blob (the native blob_of check).  A
                // null semaphore or a full table with no matching
                // handle faults; a live handle rebinds in place.
                if (t_hnd_q == 64'h0 || sem_slot(t_hnd_q) < 0)
                  state_q <= StFatal;
                else begin
                  sem_q[sem_slot(t_hnd_q)] <=
                    '{valid: 1'b1, handle: t_hnd_q, rid: t_rid_q};
                  state_q <= StNext;
                end
              end
              default: state_q <= StFatal;
            endcase
          end
          StCrRingP: begin
            if (t_hnd_q == 64'h0 || cr_nofree_q || cr_dup_q ||
                (cr_off_q + cr_sz_q > blob_size_q) ||
                !pow2nz(cr_bsz_q) ||
                ({1'b0, cr_bof_q} + {1'b0, cr_bsz_q} > {1'b0, cr_sz_q[31:0]}) ||
                ({1'b0, cr_hd_q}  + 33'd4 > {1'b0, cr_sz_q[31:0]}) ||
                ({1'b0, cr_tl_q}  + 33'd4 > {1'b0, cr_sz_q[31:0]}) ||
                ({1'b0, cr_st_q}  + 33'd4 > {1'b0, cr_sz_q[31:0]}) ||
                ({1'b0, cr_eof_q} + {1'b0, cr_esz_q} > {1'b0, cr_sz_q[31:0]}))
              state_q <= StFatal;
            else begin
              gap_q <= '0; gap_cnt_q <= '0;
              for (int g = 0; g < Rings; g++)
                if (ring_overlap(g,
                        blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2),
                        blob_base_w_q + APU_VG_AP_WORD_W'((cr_off_q[31:0] + cr_sz_q[31:0]) >> 2)))
                  ring_q[g].live <= 1'b0;
              ring_q[cr_free_q[$clog2(Rings)-1:0]] <=
                '{live: 1'b1, fatal: 1'b0, idle: 1'b0,
                  handle: t_hnd_q,
                  ctx: st_q[depth_q].ctx, head: '0,
                  head_w:   blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_hd_q >> 2),
                  tail_w:   blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_tl_q >> 2),
                  status_w: blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_st_q >> 2),
                  buf_w:    blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_bof_q >> 2),
                  buf_size: cr_bsz_q,
                  extra_w:  blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_eof_q >> 2),
                  extra_size: cr_esz_q,
                  idle_to: (|cr_idl1_q || (cr_idl0_q > IdleToMax)) ? IdleToMax : cr_idl0_q,
                  idle_cnt: '0, parked: 1'b0,
                  rid: t_rid_q, tail: '0};
              wr_addr_q <= blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2) + APU_VG_AP_WORD_W'(cr_st_q >> 2);
              wr_data_q <= APU_VNRING_ALIVE;
              state_q   <= StApWr;
            end
          end

          // ---- ExecuteCommandStreams cursor ---------------------------------
          // each stream's 5-word tuple {rid, off64, size64} and 2-word
          // reply position are fetched from the record on demand —
          // running word offsets, no multipliers in the loop
          StXsTuple: begin
            t_rid_q    <= tbuf[depth_q][0];
            t_off64_q  <= {tbuf[depth_q][2], tbuf[depth_q][1]};
            t_size64_q <= {tbuf[depth_q][4], tbuf[depth_q][3]};
            state_q    <= StOtReq;
          end
          StXsRep: begin
            rep_pos_q <= 32'({tbuf[depth_q][1], tbuf[depth_q][0]});
            state_q   <= StXsOpen;
          end
          StXsOpen: begin
            st_q[1] <= '{live: 1'b1, kind: SK_LIN_AP,
                         ring: '0, base_head: '0,
                         base_w: blob_base_w_q +
                                 APU_VG_AP_WORD_W'(t_off64_q >> 2),
                         bytes: 32'(t_size64_q), pos: '0,
                         ctx: st_q[0].ctx, ring_stream: 1'b0};
            depth_q <= 1'b1;
            state_q <= StDecFire;
          end

          // ---- ExecuteCommandStreams iteration -------------------------------
          StWinNext: begin
            if (xs_i_q + 16'd1 >= xs_cnt_q) begin
              state_q <= StNext;        // outer command done
            end else begin
              xs_i_q    <= xs_i_q + 16'd1;
              xs_tb_q   <= xs_tb_q + 16'd5;
              xs_rp_q   <= xs_rp_q + 16'd2;
              tb_i      <= '0;
              tb_base_q <= xs_tb_q + 16'd5;
              tb_n_q    <= 7'd5;
              tr_ret_q  <= StXsTuple;
              state_q   <= StTrFire;
            end
          end

          // ---- seqno waits (re-checked every cycle) ---------------------------
          StWaitVq: begin
            if ({tbuf[depth_q][3], tbuf[depth_q][2]} <= vq_seqno_q)
              state_q <= StNext;
            else begin
              // park and free the FSM — a later SubmitVirtqueueSeqno on
              // another stream is what satisfies this wait
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring)
                                             : Rings] <=
                '{live: 1'b1, is_vq: 1'b1, is_sem: 1'b0,
                  is_semall: 1'b0,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q, wring: '0, srid: '0,
                  seqno: {tbuf[depth_q][3], tbuf[depth_q][2]}};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              state_q <= StPollFire;
            end
          end
          StWaitR: begin
            if (ring_of(t_hnd_q, st_q[depth_q].ctx) < 0)
              state_q <= StFatal;
            else if (64'({32'h0,
                          ring_q[ring_of(t_hnd_q, st_q[depth_q].ctx)].head})
                     >= t_val_q)
              state_q <= StNext;
            else begin
              // park and free the FSM — the ring poll that advances
              // the waited head is this same FSM; spinning here
              // deadlocked the guest (a ring waiting on its own
              // future seqno simply parks forever: guest bug)
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring)
                                             : Rings] <=
                '{live: 1'b1, is_vq: 1'b0, is_sem: 1'b0,
                  is_semall: 1'b0,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q,
                  wring: RIdxW'(ring_of(t_hnd_q, st_q[depth_q].ctx)),
                  srid: '0, seqno: t_val_q};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              state_q <= StPollFire;
            end
          end

          // ---- semaphore-resource wait (vkWaitSemaphoreResourceMESA) -----
          // the bound resource must have no live fatal ring (device
          // lost) and no live ring still holding unconsumed
          // submissions.  Pending parks the stream exactly like
          // StWaitR: the same FSM must keep draining rings, so the
          // wait lifts into park_q and re-runs on resume via StDecFire.
          StWaitSem: begin
            if (sem_of(t_hnd_q) < 0) begin
              // never imported: a device-only semaphore carries no
              // per-semaphore signal state to the device (submit
              // signal/wait arrays are consumed host-side in venus —
              // vkWaitSemaphores already resolves them as
              // wait-for-idle).  Wait until every live ring drains;
              // a fatal ring is device lost.  Reference:
              // virglrenderer blocks in vkGetSemaphoreFdKHR on the
              // renderer semaphore — equivalent ordering barrier.
              if (!semall_rdy_w) begin
                park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring)
                                               : Rings] <=
                  '{live: 1'b1, is_vq: 1'b0, is_sem: 1'b0,
                    is_semall: 1'b1,
                    st0: st_q[0], st1: st_q[1],
                    depth: depth_q, wring: '0,
                    srid: '0, seqno: '0};
                if (st_q[0].ring_stream)
                  ring_q[st_q[0].ring].parked <= 1'b1;
                st_q[0].live <= 1'b0;
                st_q[1].live <= 1'b0;
                depth_q <= 1'b0;
                poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
                state_q <= StPollFire;
              end else if (|semall_fat_v)
                state_q <= StFatal;
              else
                state_q <= StNext;
            end else if (!tsem_rdy_w) begin
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring)
                                             : Rings] <=
                '{live: 1'b1, is_vq: 1'b0, is_sem: 1'b1,
                  is_semall: 1'b0,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q, wring: '0,
                  srid: sem_rid_of(t_hnd_q), seqno: '0};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              state_q <= StPollFire;
            end else if (sem_fatal(sem_rid_of(t_hnd_q)))
              state_q <= StFatal;
            else
              state_q <= StNext;
          end

          // ---- aperture write commit / ring head store --------------------------
          StApWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              state_q <= StNext;
            end
          end
          StHeadWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) begin
                // a head publish that misses the aperture kills the ring
                ring_q[st_q[depth_q].ring].fatal <= 1'b1;
                fatal_stream_q <= 1'b1;
                state_q <= StDecNext;
              end else if (st_q[depth_q].ring_stream &&
                           ring_q[st_q[depth_q].ring].live) begin
                // §6b liveness: the guest clears ALIVE in the ring's
                // status word on every wait iteration and aborts if
                // the renderer never re-asserts it.  An idle-only
                // refresh never fires while the ring drains a large
                // backlog — the CTS object_management floods observed
                // it — so publish ALIVE alongside every consumed head.
                wr_addr_q <= ring_q[st_q[depth_q].ring].status_w;
                wr_data_q <= APU_VNRING_ALIVE |
                             (ring_q[st_q[depth_q].ring].idle
                              ? APU_VNRING_IDLE : 32'h0);
                state_q <= StStatWr;
              end else begin
                state_q <= StDecNext;
              end
            end
          end

          StStatWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              state_q <= StDecNext;
            end
          end

          StNext: begin
            // side effects complete: publish consumed head for rings
            st_q[depth_q].pos <= st_q[depth_q].pos +
                                 32'(cmd_words_q[depth_q]) * 32'd4;
            // a slot retired by a same-window CreateRing mid-stream
            // (or guest DestroyRing) must not publish head -- the
            // words now belong to the ring's new owner
            if (st_q[depth_q].ring_stream &&
                ring_q[st_q[depth_q].ring].live && !kill_strm) begin
              ring_q[st_q[depth_q].ring].head <=
                ring_q[st_q[depth_q].ring].head +
                32'(cmd_words_q[depth_q]) * 32'd4;
              wr_addr_q <= ring_q[st_q[depth_q].ring].head_w;
              wr_data_q <= ring_q[st_q[depth_q].ring].head +
                           32'(cmd_words_q[depth_q]) * 32'd4;
              state_q <= StHeadWr;
            end else begin
              state_q <= StDecNext;
            end
          end

          StDecNext: begin
            // StNext already advanced pos by this command's size; a
            // second add would end the stream a command early whenever
            // the remaining bytes fit inside the last command's size
            // (ring drains self-heal via re-poll; exec windows lose the
            // tail commands outright)
            if (st_q[depth_q].pos >= st_q[depth_q].bytes) begin
              st_q[depth_q].live <= 1'b0;
              if (depth_q) begin
                depth_q <= 1'b0;
                state_q <= StWinNext;
              end else if (st_q[0].kind != SK_LIN_GM) begin
                // ring streams — including ones demoted by ctx-kill —
                // drain silently to idle; xs_done_o/xs_fault_o belong
                // to execbuffer streams only, so a killed ring must
                // not pulse a phantom completion to vgctl
                st_q[0].live <= 1'b0;
                state_q <= StIdle;
              end else begin
                state_q <= StXsDone;
              end
            end else begin
              state_q <= StDecFire;
            end
          end
          StXsDone: state_q <= StIdle;

          // ---- fatal ------------------------------------------------------------
          StFatal: begin
            if (st_q[depth_q].ring_stream && !kill_strm) begin
              ring_q[st_q[depth_q].ring].fatal <= 1'b1;
              wr_addr_q <= ring_q[st_q[depth_q].ring].status_w;
              wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_FATAL |
                           (ring_q[st_q[depth_q].ring].idle
                            ? APU_VNRING_IDLE : 32'h0);
              state_q <= StFatalWr;
            end else begin
              // only execbuffer streams may set xs_fault_o; a ring
              // stream demoted by ctx-kill (or faulting in a nested
              // window under a ring outer) drains silently instead
              if (st_q[0].kind == SK_LIN_GM)
                fatal_stream_q <= 1'b1;
              st_q[depth_q].live <= 1'b0;
              state_q <= StFatalNext;
            end
          end
          StFatalWr: begin
            if (pump_wr_done) begin
              fatal_stream_q <= 1'b1;
              st_q[depth_q].live <= 1'b0;
              state_q <= StFatalNext;
            end
          end
          StFatalNext: begin
            if (depth_q) begin
              // a nested-window fault kills the outer stream too
              depth_q <= 1'b0;
              st_q[1].live <= 1'b0;
              if (st_q[0].ring_stream && !kill_strm0) begin
                ring_q[st_q[0].ring].fatal <= 1'b1;
                wr_addr_q <= ring_q[st_q[0].ring].status_w;
                wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_FATAL |
                             (ring_q[st_q[0].ring].idle
                              ? APU_VNRING_IDLE : 32'h0);
                state_q <= StFatalWr2;
              end else begin
                // execbuffer outers report; ring outers (live or
                // ctx-kill demoted) drain silently
                state_q <= st_q[0].kind == SK_LIN_GM ? StXsDone
                                                     : StIdle;
              end
            end else if (st_q[0].kind != SK_LIN_GM) begin
              state_q <= StIdle;   // ring dead until DestroyRing
            end else begin
              state_q <= StXsDone;
            end
          end
          StFatalWr2: begin
            if (pump_wr_done)
              state_q <= StIdle;
          end

          default: state_q <= StIdle;
        endcase
      end
    end

    // FP0 frame counters: decode/poll/park/xfer/ctl class breakdown of
    // non-StIdle cycles, read hierarchically by benches (no port;
    // PerfClassEn=0 -> no cells).  Mirrors g6lc_apu_rast's gen_cls: a
    // comb f_vpcls(state) index into per-class busy counters.  Class
    // counts cover every non-StIdle cycle (incl. StPollGap poll waits);
    // busy_q tracks busy_o (StIdle && StPollGap excluded) for reference.
    if (PerfClassEn) begin : gen_pcls
      localparam int unsigned NCLS = 6;
      typedef enum logic [3:0] {
        VP_DECODE, VP_EXEC, VP_POLL, VP_PARK, VP_XFER, VP_CTL
      } vpcls_e;
      function automatic vpcls_e f_vpcls(input state_e s);
        // VP_DECODE = vndec header decode only (StDecFire/Wait/Next);
        // StFrontWait is the vnfront per-command EXECUTE wait and gets its
        // own class so decode-fetch and command-execute are not conflated.
        if (s inside {StDecFire, StDecWait, StDecNext})
          return VP_DECODE;
        if (s == StFrontWait) return VP_EXEC;
        if (s inside {StPollFire, StPollCap, StPollNext, StPollGap,
                      StIdleWr}) return VP_POLL;
        if (s inside {StWaitVq, StWaitR, StWaitSem}) return VP_PARK;
        if (s inside {StTrFire, StTrCap, StTrExec, StTrDo, StOtReq, StOtCpl,
                      StOtDo, StCreate, StWinNext, StXsTuple, StXsRep,
                      StXsOpen, StApWr, StHeadWr, StStatWr, StNext,
                      StXsDone}) return VP_XFER;
        return VP_CTL;
      endfunction
      vpcls_e cls_w;
      logic [NCLS-1:0][31:0] cyc_q;
      logic [31:0]           busy_q;
      assign cls_w = f_vpcls(state_q);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          cyc_q <= '0; busy_q <= '0;
        end else begin
          if (state_q != StIdle)
            cyc_q[cls_w] <= cyc_q[cls_w] + 32'd1;
          if (busy_o) busy_q <= busy_q + 32'd1;
        end
      end
    end
  end
endmodule

// Fixture wrapper for the *_SYNTH=1 screens.
module g6lc_apu_vnpump_fixture
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vnfront_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit          Enable  = 1'b0,
  parameter int unsigned Rings   = 64,
  parameter int unsigned TBUF    = 40,
  parameter int unsigned PayStageWords = 32768
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  input  logic            xs_valid_i,
  output logic            xs_ready_o,
  input  apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_desc_i,
  input  logic [3:0]      xs_ndesc_i,
  input  logic [31:0]     xs_off_i,
  input  logic [31:0]     xs_bytes_i,
  input  logic [7:0]      xs_ctx_i,
  output logic            xs_done_o,
  output logic            xs_fault_o,
  output logic            xs_active_o,
  output logic            mp_req_o,
  output logic            mp_we_o,
  output logic            mp_dom_o,
  output logic [63:0]     mp_addr_o,
  output logic [63:0]     mp_wdata_o,
  output logic [7:0]      mp_wstrb_o,
  input  logic            mp_ready_i,
  input  logic            mp_rvalid_i,
  input  logic [63:0]     mp_rdata_i,
  input  logic            mp_err_i,
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  output logic            cr_req_valid_o,
  input  logic            cr_req_ready_i,
  output apu_cmdrec_req_t cr_req_o,
  input  logic            cr_cpl_valid_i,
  output logic            cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t cr_cpl_i,
  output logic            cr_pay_valid_o,
  output logic [31:0]     cr_pay_data_o,
  input  logic            cr_pay_ready_i,
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  output logic            op_cpl_ready_o,
  input  apu_objpay_cpl_t op_cpl_i,
  output logic               sm_req_o,
  output apu_sh_sm_req_t     sm_req_pl_o,
  input  logic               sm_gnt_i,
  input  logic               sm_cpl_i,
  input  apu_sh_sm_cpl_t     sm_cpl_pl_i,
  output logic               pg_req_valid_o,
  input  logic               pg_req_ready_i,
  output apu_vgpages_req_t   pg_req_o,
  input  logic               pg_cpl_valid_i,
  output logic               pg_cpl_ready_o,
  input  apu_vgpages_cpl_t   pg_cpl_i,
  output logic               ex_submit_valid_o,
  input  logic               ex_submit_ready_i,
  output apu_cmdexec_submit_t ex_submit_o,
  input  logic [15:0]        ex_done_seq_i,
  input  logic [15:0]        ex_fence_signaled_i,
  input  logic [15:0]        ex_fence_lost_i,
  output logic [15:0]        ex_fence_clr_o,
  output logic [15:0]        ex_fence_fail_o,
  input  logic            ctx_kill_valid_i,
  input  logic [7:0]      ctx_kill_id_i,
  input  logic            devlost_valid_i,
  input  logic [7:0]      devlost_ctx_i,
  output logic            busy_o,
  output logic [Rings-1:0]       ring_active_o,
  output logic [Rings-1:0][31:0] ring_status_o,
  output logic [Rings-1:0][31:0] ring_head_o,
  output logic [Rings-1:0][APU_VG_AP_WORD_W-1:0] ring_extra_w_o
);
  g6lc_apu_vnpump #(.Enable(Enable), .Rings(Rings),
                    .TBUF(TBUF), .PayStageWords(PayStageWords)) i_dut
                    (.*);
endmodule
