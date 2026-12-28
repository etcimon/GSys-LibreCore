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
  parameter bit          PerfClassEn = 1'b0,
  parameter int unsigned ShaderLanes  = 8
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
    // H-PT2 + H-PT4: parallel genvar semaphore & ring lookups (0 serial loops, calls=0!)
    logic [63:0] t_hnd_q;
    logic [SEM_N-1:0] sem_hit_v, sem_free_v;
    for (genvar gs = 0; gs < SEM_N; gs++) begin : g_sem_hit
      assign sem_hit_v[gs]  = sem_q[gs].valid && (sem_q[gs].handle == t_hnd_q);
      assign sem_free_v[gs] = !sem_q[gs].valid;
    end
    function automatic logic [3:0] f_prio16(input logic [15:0] v);
      unique casez (v)
        16'bzzzz_zzzz_zzzz_zzz1: return 4'd0;
        16'bzzzz_zzzz_zzzz_zz10: return 4'd1;
        16'bzzzz_zzzz_zzzz_z100: return 4'd2;
        16'bzzzz_zzzz_zzzz_1000: return 4'd3;
        16'bzzzz_zzzz_zzz1_0000: return 4'd4;
        16'bzzzz_zzzz_zz10_0000: return 4'd5;
        16'bzzzz_zzzz_z100_0000: return 4'd6;
        16'bzzzz_zzzz_1000_0000: return 4'd7;
        16'bzzzz_zzz1_0000_0000: return 4'd8;
        16'bzzzz_zz10_0000_0000: return 4'd9;
        16'bzzzz_z100_0000_0000: return 4'd10;
        16'bzzzz_1000_0000_0000: return 4'd11;
        16'bzzz1_0000_0000_0000: return 4'd12;
        16'bzz10_0000_0000_0000: return 4'd13;
        16'bz100_0000_0000_0000: return 4'd14;
        default:                 return 4'd15;
      endcase
    endfunction
    logic       sem_hit_any_q, sem_slot_ok_q;
    logic [3:0] sem_hit_idx_q, sem_slot_idx_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        sem_hit_any_q  <= 1'b0;
        sem_slot_ok_q  <= 1'b0;
        sem_hit_idx_q  <= '0;
        sem_slot_idx_q <= '0;
      end else begin
        sem_hit_any_q  <= (|sem_hit_v);
        sem_slot_ok_q  <= (|sem_hit_v) || (|sem_free_v);
        sem_hit_idx_q  <= f_prio16(sem_hit_v);
        sem_slot_idx_q <= (|sem_hit_v) ? f_prio16(sem_hit_v) : f_prio16(sem_free_v);
      end
    end
    logic       sem_hit_any_w, sem_slot_ok_w;
    logic [3:0] sem_slot_idx_w;
    assign sem_hit_any_w  = sem_hit_any_q;
    assign sem_slot_ok_w  = sem_slot_ok_q;
    assign sem_slot_idx_w = sem_slot_idx_q;
    logic [31:0] t_sem_rid_w;
    assign t_sem_rid_w = sem_hit_any_q ? sem_q[sem_hit_idx_q].rid : 32'h0;

    logic [Rings-1:0] sem_fat_v, sem_pend_v, tsem_fat_v, tsem_pend_v;
    logic [Rings-1:0] semall_fat_v, semall_pend_v;
    for (genvar i = 0; i < Rings; i++) begin : g_sem_rdy
      wire hit  = ring_q[i].live && (ring_q[i].rid == park_q[Rings].srid);
      wire thit = ring_q[i].live && (ring_q[i].rid == t_sem_rid_w);
      assign sem_fat_v[i]    = hit  && ring_q[i].fatal;
      assign sem_pend_v[i]   = hit  && !ring_q[i].fatal && (ring_q[i].tail > ring_q[i].head);
      assign tsem_fat_v[i]   = thit && ring_q[i].fatal;
      assign tsem_pend_v[i]  = thit && !ring_q[i].fatal && (ring_q[i].tail > ring_q[i].head);
      assign semall_fat_v[i] = ring_q[i].live && ring_q[i].fatal;
      assign semall_pend_v[i]= ring_q[i].live && !ring_q[i].fatal &&
                               (ring_q[i].tail > ring_q[i].head);
    end
    logic sem_rdy_q, semall_rdy_q, semall_fat_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        sem_rdy_q    <= 1'b0;
        semall_rdy_q <= 1'b0;
        semall_fat_q <= 1'b0;
      end else begin
        sem_rdy_q    <= (park_q[Rings].live && park_q[Rings].is_sem)
                        ? (!(|sem_pend_v) || (|sem_fat_v)) : 1'b0;
        semall_rdy_q <= !(|semall_pend_v) || (|semall_fat_v);
        semall_fat_q <= |semall_fat_v;
      end
    end
    wire sem_rdy_w    = sem_rdy_q;
    wire tsem_rdy_w   = !(|tsem_pend_v) || (|tsem_fat_v);
    wire tsem_fat_w   = |tsem_fat_v;
    wire semall_rdy_w = semall_rdy_q;

    // H-PT2 + H-RL1: 1-cycle staged park-resume candidate (severs f_ctz64 -> park_q[park_idx]!)
    logic             park_take;
    logic [RIdxW:0]   park_idx;
    logic             park_any, park_any_q;
    logic             park_cand_v_q;
    logic [RIdxW:0]   park_cand_idx_q;
    logic [Rings:0]   park_live_v, park_elig_v, park_r_ok_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) park_r_ok_q <= '0;
      else begin
        for (int k = 0; k <= Rings; k++)
          park_r_ok_q[k] <= !ring_q[park_q[k].wring].live ||
                            (64'({32'h0, ring_q[park_q[k].wring].head}) >= park_q[k].seqno);
      end
    end
    for (genvar i = 0; i <= Rings; i++) begin : g_park_elig
      assign park_live_v[i] = park_q[i].live;
      assign park_elig_v[i] = park_q[i].live &&
          (park_q[i].is_vq
             ? (vq_seqno_q >= park_q[i].seqno)
             : park_q[i].is_sem
               ? ((i == Rings) && sem_rdy_w)
             : park_q[i].is_semall
               ? ((i == Rings) && semall_rdy_w)
               : park_r_ok_q[i]);
    end
    wire [6:0] park_lo_idx   = g6lc_apu_bitops_pkg::f_ctz64(64'(park_elig_v[Rings-1:0]));
    wire [RIdxW:0] park_raw_idx = park_elig_v[Rings] ? (RIdxW+1)'(Rings)
                                                     : (RIdxW+1)'(park_lo_idx);
    assign park_any  = park_any_q;
    assign park_take = park_cand_v_q && park_q[park_cand_idx_q].live &&
                       !ctx_kill_valid_i && !devlost_valid_i;
    assign park_idx  = park_cand_idx_q;

    // execbuffer desc table + H-RL1 precomputed adjusted bases (addr - off, 0 gm_sub subtractor!)
    apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_d_q;
    logic [3:0]   xs_n_q;
    logic [31:0]  xs_boff_q;
    logic [31:0]  xs_off_q [APU_VG_MAX_DESC];
    logic [31:0]  xs_end_q [APU_VG_MAX_DESC];
    logic [63:0]  xs_adj_q [APU_VG_MAX_DESC];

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
                       .PerfClassEn(PerfClassEn),
                       .ShaderLanes(ShaderLanes)) i_fr (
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
      StIdle, StPollPrep, StPollFire, StPollCap, StPollCapD, StPollNext, StPollGap, StIdleWr,
      StDecFire, StDecWait, StDecDisp, StFrontWait, StFrontDone,
      StTrFire, StTrCap, StTrPrep, StTrExec, StTrRof, StTrDo,
      StOtReq, StOtCpl, StOtPrep0, StOtPrep, StOtDo, StCreate,
      StWinNext, StWaitVq, StWaitR, StWaitSem0, StWaitSem, StSemRdy,
      StXsTuple, StXsRep, StXsOpen, StCrRingP0, StCrRingP, StCrRingGo,
      StApWr, StHeadWr, StStatWr, StNext0, StNext, StDecNext, StXsDone,
      StFatal0, StFatal, StFatalWr, StFatalNext0, StFatalNext, StFatalWr2
    } state_e;
    state_e state_q, state_op_q;
    state_e tr_ret_q, rof_ret_q;
    logic [63:0] cr_off_q, cr_sz_q;
    logic [31:0] cr_idl0_q, cr_idl1_q, cr_hd_q, cr_tl_q, cr_st_q;
    logic [31:0] cr_bof_q,  cr_bsz_q,  cr_eof_q, cr_esz_q, cr_idl_clmp_q;
    logic [7:0]  cr_free_q;
    logic        cr_nofree_q, cr_dup_q, cr_hnd_z_q, cr_bad0_q, cr_bad1_q, cr_bad_q, ot_off_ok_q;
    logic [63:0] blob_rem_q, blob_cr_rem_q;
    logic        pcap_err_q, pcap_gt_q;
    logic [31:0] pcap_rd_q, pcap_bytes_q;
    logic        std_rstrm_q, st0_rstrm_q;
    logic [7:0]  std_ctx_q, st0_ctx_q;
    logic [RIdxW-1:0] std_ridx_q, st0_ridx_q;
    logic [8:0]  gap_goal_q, gap_nxt_q;
    logic [APU_VG_AP_WORD_W-1:0] cr_base_w_q, cr_end_w_q, ot_boff_w_q;
    logic [Rings-1:0] cr_ovl_q;
    logic        poll_live_q, poll_fat_q, poll_park_q, poll_idle_q, poll_ito_hit_q, poll_last_q;
    logic [7:0]  poll_ctx_q, bg_cand_ctx_q, mp_p_bctx_q;
    logic [31:0] poll_head_q, poll_icnt_p1_q, fr_rep_b_q;
    logic [APU_VG_AP_WORD_W-1:0] poll_stat_w_q, poll_tail_w_q;
    logic        dec_is_tr_q, dec_is_b4_q, dec_w_gt_q, dec_flt_q, fr_flt_q;
    logic        b3_bad_q, fb_gt_vq_q, fc_le_vq_q, f6_rid_z_q, ot_fit_ok_q;
    logic [63:0] f6_hnd_q, tr_w23_q, tr_w45_q;
    logic [31:0] f6_rid_q;
    logic        rof_hit_q, rof_fat_q, rof_idle_q, rof_eok_q, rof_hge_q;
    logic [RIdxW-1:0] rof_idx_q;
    logic [APU_VG_AP_WORD_W-1:0] rof_extra_q, rof_stat_q;
    logic        sem_imp_q, sem_wait_rdy_q, sem_wait_fat_q;
    logic [3:0]  sem_slot_q;
    logic [31:0] sem_rid_q;
    logic        std_rlive_q, std_ridle_q, st0_ridle_q;
    logic [31:0] std_rhead_q;
    logic [APU_VG_AP_WORD_W-1:0] std_rstat_q, std_rhead_w_q, st0_rstat_q;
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
    wire [1:0]  gm_sel_w  = gm_hit_w[0] ? 2'd0 : gm_hit_w[1] ? 2'd1 : gm_hit_w[2] ? 2'd2 : 2'd3;
    wire [63:0] gm_base_w = (|gm_hit_w) ? xs_adj_q[gm_sel_w] : xs_d_q[2'd0].addr;
    wire [63:0] gm_addr_w = gm_base_w + {32'h0, mp_p_gmboff_q};
    logic [APU_VG_AP_WORD_W-1:0] ap_word_w;
    assign ap_word_w = (st_q[depth_q].kind == SK_RING)
                     ? (ring_q[st_q[depth_q].ring].buf_w +
                        APU_VG_AP_WORD_W'(((st_q[depth_q].base_head + mp_p_apboff_q) &
                                           (ring_q[st_q[depth_q].ring].buf_size - 32'd1)) >> 2))
                     : (st_q[depth_q].base_w + APU_VG_AP_WORD_W'(mp_p_apboff_q >> 2));
    wire [63:0] ap_addr_w = {(62-APU_VG_AP_WORD_W)'(1'b0), ap_word_w, 2'b00};

    // combined decoder read strobe (vndec or vnfront cs)
    logic        cs_re;
    logic [15:0] cs_addr;
    assign cs_re   = dec_re | fr_cre;
    assign cs_addr = dec_re ? dec_addr : fr_caddr;
    logic cs_via_gm;
    assign cs_via_gm = (st_q[depth_q].kind == SK_LIN_GM);

    // ---- low-fanout state_op_q decodes (separate 1-bit wire from 32-bit rd_boff select!) ----
    logic pst_pollf_w, pst_trf_w, pst_trf_sel_w, pst_pwe_w;
    logic pst_otreq_w, pst_otcpl_w, pst_idle_w, pst_gap_w, pst_xsd_w;
    assign pst_pollf_w   = (state_op_q == StPollFire);
    assign pst_trf_w     = (state_op_q == StTrFire);
    assign pst_trf_sel_w = (state_q == StTrFire);
    assign pst_pwe_w     = (state_op_q == StApWr)    || (state_op_q == StIdleWr) ||
                           (state_op_q == StHeadWr)  || (state_op_q == StStatWr) ||
                           ((state_op_q == StFatalWr)  && std_rstrm_q) ||
                           ((state_op_q == StFatalWr2) && st0_rstrm_q);
    assign pst_otreq_w   = (state_op_q == StOtReq);
    assign pst_otcpl_w   = (state_op_q == StOtCpl);
    assign pst_idle_w    = (state_op_q == StIdle);
    assign pst_gap_w     = (state_op_q == StPollGap);
    assign pst_xsd_w     = (state_op_q == StXsDone);

    // ---- pump's own aperture/guest access ------------------------------------
    logic pump_re, pump_we, pump_gm;
    logic [APU_VG_AP_WORD_W-1:0] pump_addr;
    logic [31:0] rd_boff;
    wire  [31:0] rd_tr_boff_w = st_q[depth_q].pos + {14'h0, tb_base_q, 2'b00} + {14'h0, tb_i, 2'b00};
    wire  [31:0] rd_cs_boff_w = st_q[depth_q].pos + {14'h0, cs_addr, 2'b00};
    assign rd_boff   = pst_trf_sel_w ? rd_tr_boff_w : rd_cs_boff_w;
    assign pump_re   = (pst_pollf_w && poll_live_q && !poll_fat_q && !poll_park_q) ||
                       (pst_trf_w && !cs_via_gm);
    assign pump_gm   = pst_trf_w && cs_via_gm;
    assign pump_we   = pst_pwe_w;
    assign pump_addr = poll_tail_w_q;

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
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        bg_cand_v_q    <= 1'b0;
        bg_cand_fat_q  <= 1'b0;
        bg_cand_idx_q  <= '0;
        bg_cand_ctx_q  <= '0;
        bg_cand_addr_q <= '0;
        bg_cand_data_q <= '0;
      end else if ((mp_acc_w && g_bwr_w) || bg_done || ctx_kill_valid_i) begin
        bg_cand_v_q <= 1'b0;
      end else if (bg_any_fat || bg_any_alv) begin
        bg_cand_v_q    <= 1'b1;
        bg_cand_fat_q  <= bg_any_fat;
        bg_cand_idx_q  <= bg_idx_raw_w;
        bg_cand_ctx_q  <= ring_q[bg_idx_raw_w].ctx;
        bg_cand_addr_q <= ring_q[bg_idx_raw_w].status_w;
        bg_cand_data_q <= APU_VNRING_ALIVE |
                          (bg_any_fat ? APU_VNRING_FATAL : 32'h0) |
                          (ring_q[bg_idx_raw_w].idle ? APU_VNRING_IDLE : 32'h0);
      end else begin
        bg_cand_v_q <= 1'b0;
      end
    end
    assign bg_we    = bg_cand_v_q;
    assign bg_fatal = bg_cand_fat_q;
    assign bg_idx   = bg_cand_idx_q;
    assign bg_addr  = bg_cand_addr_q;
    assign bg_data  = bg_cand_data_q;

    // H-PT3 + H-RL4: flat parallel grants + one-hot OR mp launch (cuts 8-tier priority chain 35.4 -> < 9 FO4!)
    logic        mp_req_w, mp_we_w, mp_dom_w, mp_gm_w, mp_ap_w;
    logic [63:0] mp_addr_w, mp_wdata_w;
    logic [7:0]  mp_wstrb_w;
    logic        mp_buf_v_q, mp_buf_we_q, mp_buf_dom_q;
    logic [63:0] mp_buf_addr_q, mp_buf_wdata_q;
    logic [7:0]  mp_buf_wstrb_q;
    owner_e      mp_p_src_q;
    owner_e      mp_buf_src_q;

    logic mp_acc_w;
    assign mp_acc_w  = !mp_p_v_q && !mp_buf_v_q && (rsp_owner_q == OW_NONE);

    assign mp_req_o   = mp_buf_v_q;
    assign mp_we_o    = mp_buf_we_q;
    assign mp_dom_o   = mp_buf_dom_q;
    assign mp_addr_o  = mp_buf_addr_q;
    assign mp_wdata_o = mp_buf_wdata_q;
    assign mp_wstrb_o = mp_buf_wstrb_q;

    logic g_pwr_w, g_frw_w, g_fap_w, g_bwr_w, g_dec_w, g_frd_w, g_prd_w, g_pgm_w;
    assign g_pwr_w = mp_acc_w && pump_we;
    assign g_frw_w = mp_acc_w && !pump_we && fr_rwe;
    assign g_fap_w = mp_acc_w && !pump_we && !fr_rwe && fap_req;
    assign g_bwr_w = mp_acc_w && !pump_we && !fr_rwe && !fap_req && bg_we;
    assign g_dec_w = mp_acc_w && !pump_we && !fr_rwe && !fap_req && !bg_we && dec_re;
    assign g_frd_w = mp_acc_w && !pump_we && !fr_rwe && !fap_req && !bg_we && !dec_re && fr_cre;
    assign g_prd_w = mp_acc_w && !pump_we && !fr_rwe && !fap_req && !bg_we && !cs_re && pump_re;
    assign g_pgm_w = mp_acc_w && !pump_we && !fr_rwe && !fap_req && !bg_we && !cs_re && !pump_re && pump_gm;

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
      unique case ({g_pwr_w, g_frw_w, g_fap_w, g_bwr_w, g_dec_w, g_frd_w, g_prd_w, g_pgm_w})
        8'b1000_0000: begin
          src        = OW_PWR;
          mp_req_w   = 1'b1; mp_we_w = 1'b1; mp_dom_w = 1'b1;
          mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), wr_addr_q, 2'b00};
          mp_wdata_w = {wr_data_q, wr_data_q};
          mp_wstrb_w = wr_addr_q[0] ? 8'hF0 : 8'h0F;
        end
        8'b0100_0000: begin
          src        = OW_FRW;
          mp_req_w   = 1'b1; mp_we_w = 1'b1; mp_dom_w = 1'b1;
          mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), fr_waddr, 2'b00};
          mp_wdata_w = {fr_wdata, fr_wdata};
          mp_wstrb_w = fr_waddr[0] ? 8'hF0 : 8'h0F;
        end
        8'b0010_0000: begin
          src        = OW_FAP;
          mp_req_w   = 1'b1; mp_we_w = fap_we; mp_dom_w = 1'b1;
          mp_addr_w  = {32'h0, fap_addr};
          mp_wdata_w = fap_wdata;
          mp_wstrb_w = fap_wstrb;
        end
        8'b0001_0000: begin
          src        = OW_BWR;
          mp_req_w   = 1'b1; mp_we_w = 1'b1; mp_dom_w = 1'b1;
          mp_addr_w  = {(62-APU_VG_AP_WORD_W)'(1'b0), bg_cand_addr_q, 2'b00};
          mp_wdata_w = {bg_cand_data_q, bg_cand_data_q};
          mp_wstrb_w = bg_cand_addr_q[0] ? 8'hF0 : 8'h0F;
        end
        8'b0000_1000: begin
          src      = OW_DEC;
          mp_req_w = 1'b1; mp_dom_w = !cs_via_gm; mp_gm_w = cs_via_gm; mp_ap_w = !cs_via_gm;
        end
        8'b0000_0100: begin
          src      = OW_FRD;
          mp_req_w = 1'b1; mp_dom_w = !cs_via_gm; mp_gm_w = cs_via_gm; mp_ap_w = !cs_via_gm;
        end
        8'b0000_0010: begin
          src       = OW_PRD;
          mp_req_w  = 1'b1; mp_dom_w = 1'b1; mp_ap_w = pst_trf_w;
          mp_addr_w = {(62-APU_VG_AP_WORD_W)'(1'b0), pump_addr, 2'b00};
        end
        8'b0000_0001: begin
          src      = OW_PRD;
          mp_req_w = 1'b1; mp_gm_w = 1'b1;
        end
        default: ;
      endcase
    end

    logic [31:0] mp_rd32;
    assign mp_rd32    = rsp_hi_q ? mp_rdata_i[63:32] : mp_rdata_i[31:0];
    assign dec_rdy    = g_dec_w;
    assign fr_cs_rdy  = g_frd_w;
    assign fr_rep_rdy = g_frw_w;
    assign fap_rdy    = g_fap_w;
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
    assign pump_ot_v       = pst_otreq_w;
    assign pump_ot_cpl_rdy = pst_otcpl_w;
    assign busy_o          = !pst_idle_w && !pst_gap_w;
    assign xs_ready_o      = pst_idle_w && rst_ni && !park_q[Rings].live;
    assign xs_done_o       = pst_xsd_w;
    assign xs_fault_o      = fatal_stream_q;
    assign xs_active_o     = (st_q[0].live && st_q[0].kind == SK_LIN_GM) ||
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

    // H-PT2: parallel ring_of / ring_free / ring_overlap / pow2nz wires (0 serial loops, calls=0!)
    logic [Rings-1:0] rof_v, rfree_v, cr_ovl_v;
    wire [APU_VG_AP_WORD_W-1:0] cr_lo_w = blob_base_w_q + APU_VG_AP_WORD_W'(cr_off_q[31:0] >> 2);
    wire [APU_VG_AP_WORD_W-1:0] cr_hi_w = blob_base_w_q + APU_VG_AP_WORD_W'((cr_off_q[31:0] + cr_sz_q[31:0]) >> 2);
    for (genvar gr = 0; gr < Rings; gr++) begin : g_ring_scan
      assign rof_v[gr]   = ring_q[gr].live && (ring_q[gr].handle == t_hnd_q) &&
                           (ring_q[gr].ctx == st_q[depth_q].ctx);
      assign rfree_v[gr] = !ring_q[gr].live;
      assign cr_ovl_v[gr]= ring_q[gr].live &&
                           (((cr_lo_w <= ring_q[gr].tail_w) && (ring_q[gr].tail_w < cr_hi_w)) ||
                            ((cr_lo_w <= ring_q[gr].buf_w)  && (ring_q[gr].buf_w  < cr_hi_w)) ||
                            ((ring_q[gr].buf_w <= cr_lo_w)  &&
                             (cr_lo_w < (ring_q[gr].buf_w + APU_VG_AP_WORD_W'(ring_q[gr].buf_size >> 2)))));
    end
    wire       rof_hit_w   = |rof_v;
    wire [6:0] rof_ctz_w   = g6lc_apu_bitops_pkg::f_ctz64(64'(rof_v));
    wire [RIdxW-1:0] rof_idx_w = rof_ctz_w[RIdxW-1:0];
    wire       rfree_any_w = |rfree_v;
    wire [6:0] rfree_ctz_w = g6lc_apu_bitops_pkg::f_ctz64(64'(rfree_v));
    wire [RIdxW-1:0] rfree_idx_w = rfree_ctz_w[RIdxW-1:0];
    wire       cr_pow2_w   = (|cr_bsz_q) && ((cr_bsz_q & (cr_bsz_q - 32'd1)) == 32'h0);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        park_any_q      <= 1'b0;
        park_cand_v_q   <= 1'b0;
        park_cand_idx_q <= '0;
      end else begin
        park_any_q <= |park_live_v;
        if (ctx_kill_valid_i || devlost_valid_i ||
            ((state_q == StIdle || state_q == StPollGap) && park_take)) begin
          park_cand_v_q <= 1'b0;
        end else begin
          park_cand_v_q   <= |park_elig_v;
          park_cand_idx_q <= park_raw_idx;
        end
      end
    end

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
        begin state_q <= StIdle; state_op_q <= StIdle; end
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
          xs_adj_q[i] <= '0;
        end
        xs_n_q <= '0; xs_boff_q <= '0;
        rep_live_q <= 1'b0; rep_base_w_q <= '0;
        rep_size_q <= '0; rep_pos_q <= '0; vq_seqno_q <= '0;
        for (int i = 0; i < TBUF; i++) begin
          tbuf[0][i] <= '0; tbuf[1][i] <= '0;
        end
        tb_i <= '0; tb_base_q <= '0; tb_n_q <= '0;
        tr_ret_q <= StIdle; rof_ret_q <= StIdle;
        cr_off_q <= '0; cr_sz_q <= '0; cr_idl0_q <= '0; cr_idl1_q <= '0;
        cr_hd_q <= '0; cr_tl_q <= '0; cr_st_q <= '0; cr_bof_q <= '0;
        cr_bsz_q <= '0; cr_eof_q <= '0; cr_esz_q <= '0; cr_idl_clmp_q <= '0;
        cr_free_q <= '0; cr_nofree_q <= 1'b0; cr_dup_q <= 1'b0; cr_hnd_z_q <= 1'b0;
        cr_bad0_q <= 1'b0; cr_bad1_q <= 1'b0; cr_bad_q <= 1'b0; ot_off_ok_q <= 1'b0;
        blob_rem_q <= '0; blob_cr_rem_q <= '0;
        pcap_err_q <= 1'b0; pcap_gt_q <= 1'b0; pcap_rd_q <= '0; pcap_bytes_q <= '0;
        std_rstrm_q <= 1'b0; st0_rstrm_q <= 1'b0;
        std_ctx_q <= '0; st0_ctx_q <= '0; std_ridx_q <= '0; st0_ridx_q <= '0;
        gap_goal_q <= 9'd1; gap_nxt_q <= 9'd2;
        cr_base_w_q <= '0; cr_end_w_q <= '0; ot_boff_w_q <= '0; cr_ovl_q <= '0;
        poll_live_q <= 1'b0; poll_fat_q <= 1'b0; poll_park_q <= 1'b0;
        poll_idle_q <= 1'b0; poll_ito_hit_q <= 1'b0; poll_last_q <= 1'b0;
        poll_ctx_q <= '0; mp_p_bctx_q <= '0;
        poll_head_q <= '0; poll_icnt_p1_q <= '0; fr_rep_b_q <= '0;
        poll_stat_w_q <= '0; poll_tail_w_q <= '0;
        dec_is_tr_q <= 1'b0; dec_is_b4_q <= 1'b0; dec_w_gt_q <= 1'b0;
        dec_flt_q <= 1'b0; fr_flt_q <= 1'b0;
        b3_bad_q <= 1'b0; fb_gt_vq_q <= 1'b0; fc_le_vq_q <= 1'b0;
        f6_rid_z_q <= 1'b0; ot_fit_ok_q <= 1'b0;
        f6_hnd_q <= '0; tr_w23_q <= '0; tr_w45_q <= '0; f6_rid_q <= '0;
        rof_hit_q <= 1'b0; rof_fat_q <= 1'b0; rof_idle_q <= 1'b0;
        rof_eok_q <= 1'b0; rof_hge_q <= 1'b0;
        rof_idx_q <= '0; rof_extra_q <= '0; rof_stat_q <= '0;
        sem_imp_q <= 1'b0; sem_wait_rdy_q <= 1'b0; sem_wait_fat_q <= 1'b0;
        sem_slot_q <= '0; sem_rid_q <= '0;
        std_rlive_q <= 1'b0; std_ridle_q <= 1'b0; st0_ridle_q <= 1'b0;
        std_rhead_q <= '0; std_rstat_q <= '0; std_rhead_w_q <= '0; st0_rstat_q <= '0;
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
        fr_start_q  <= 1'b0;
        gap_goal_q  <= (gap_q == 9'd0) ? 9'd1 : gap_q;
        gap_nxt_q   <= (gap_q == 9'd0) ? 9'd2 :
                       (gap_q >= 9'(PollGapMax / 2)) ? 9'(PollGapMax) : {gap_q[7:0], 1'b0};
        // 2-stage registered mp launch pipe: mp_p_*_q -> mp_buf_*_q
        if (mp_rvalid_i)
          rsp_owner_q <= OW_NONE;
        if (mp_buf_v_q && mp_ready_i) begin
          mp_buf_v_q  <= 1'b0;
          rsp_owner_q <= mp_buf_src_q;
          rsp_hi_q    <= mp_buf_addr_q[2];
        end else if (mp_p_v_q && !mp_buf_v_q) begin
          mp_p_v_q <= 1'b0;
          if (!(mp_p_src_q == OW_BWR && ctx_kill_valid_i && (mp_p_bctx_q == ctx_kill_id_i))) begin
            mp_buf_v_q     <= 1'b1;
            mp_buf_we_q    <= mp_p_we_q;
            mp_buf_dom_q   <= mp_p_dom_q;
            mp_buf_addr_q  <= mp_p_gm_q ? gm_addr_w : (mp_p_ap_q ? ap_addr_w : mp_p_addr_q);
            mp_buf_wdata_q <= mp_p_wdata_q;
            mp_buf_wstrb_q <= mp_p_wstrb_q;
            mp_buf_src_q   <= mp_p_src_q;
          end
        end else if (mp_acc_w && mp_req_w) begin
          mp_p_v_q      <= !(g_bwr_w && ctx_kill_valid_i && (bg_cand_ctx_q == ctx_kill_id_i));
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
          mp_p_bctx_q   <= bg_cand_ctx_q;
          if (g_bwr_w) bg_idx_q <= bg_idx;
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
          if (poll_ctx_q == devlost_ctx_i)
            poll_fat_q <= 1'b1;
          if (std_ctx_q == devlost_ctx_i)
            std_rstrm_q <= 1'b0;
          if (st0_ctx_q == devlost_ctx_i)
            st0_rstrm_q <= 1'b0;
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
          if (poll_ctx_q == ctx_kill_id_i)
            poll_live_q <= 1'b0;
          if (st_q[depth_q].ctx == ctx_kill_id_i)
            std_rlive_q <= 1'b0;
          if (std_ctx_q == ctx_kill_id_i)
            std_rstrm_q <= 1'b0;
          if (st0_ctx_q == ctx_kill_id_i)
            st0_rstrm_q <= 1'b0;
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
              begin state_q <= StDecFire; state_op_q <= StDecFire; end
            end else if (xs_valid_i) begin
              gap_q <= '0; gap_cnt_q <= '0;   // new work: no backoff
              xs_d_q <= xs_desc_i;
              xs_n_q <= xs_ndesc_i;
              xs_boff_q <= xs_off_i;
              xs_off_q[0] <= 32'h0;    xs_end_q[0] <= xs_e0_w; xs_adj_q[0] <= xs_desc_i[0].addr;
              xs_off_q[1] <= xs_e0_w;  xs_end_q[1] <= xs_e1_w; xs_adj_q[1] <= xs_desc_i[1].addr - {32'h0, xs_e0_w};
              xs_off_q[2] <= xs_e1_w;  xs_end_q[2] <= xs_e2_w; xs_adj_q[2] <= xs_desc_i[2].addr - {32'h0, xs_e1_w};
              xs_off_q[3] <= xs_e2_w;  xs_end_q[3] <= xs_e3_w; xs_adj_q[3] <= xs_desc_i[3].addr - {32'h0, xs_e2_w};
              st_q[0] <= '{live: 1'b1, kind: SK_LIN_GM, ring: '0,
                           base_head: '0, base_w: '0,
                           bytes: xs_bytes_i, pos: '0,
                           ctx: xs_ctx_i, ring_stream: 1'b0};
              depth_q <= 1'b0;
              fatal_stream_q <= 1'b0;
              begin state_q <= StDecFire; state_op_q <= StDecFire; end
            end else begin
              poll_q <= '0;
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end
          end

          // ---- idle poll loop (2-stage: StPollPrep snapshots ring_q[poll_q]!) ---
          StPollPrep: begin
            poll_live_q    <= ring_q[poll_q].live &&
                              !(ctx_kill_valid_i && (ring_q[poll_q].ctx == ctx_kill_id_i));
            poll_fat_q     <= ring_q[poll_q].fatal ||
                              (devlost_valid_i && (ring_q[poll_q].ctx == devlost_ctx_i));
            poll_park_q    <= ring_q[poll_q].parked;
            poll_idle_q    <= ring_q[poll_q].idle;
            poll_ctx_q     <= ring_q[poll_q].ctx;
            poll_stat_w_q  <= ring_q[poll_q].status_w;
            poll_tail_w_q  <= ring_q[poll_q].tail_w;
            poll_head_q    <= ring_q[poll_q].head;
            poll_icnt_p1_q <= ring_q[poll_q].idle_cnt + 32'd1;
            poll_ito_hit_q <= ((ring_q[poll_q].idle_cnt + 32'd1) >= ring_q[poll_q].idle_to);
            poll_last_q    <= (poll_q == RIdxW'(Rings - 1));
            begin state_q <= StPollFire; state_op_q <= StPollFire; end
          end

          StPollFire: begin
            if (poll_live_q && !poll_fat_q && !poll_park_q) begin
              if (g_prd_w)
                begin state_q <= StPollCap; state_op_q <= StPollCap; end
            end else if (poll_live_q && !poll_fat_q) begin
              if (poll_ito_hit_q) begin
                ring_q[poll_q].idle_cnt <= '0;
                wr_addr_q <= poll_stat_w_q;
                wr_data_q <= APU_VNRING_ALIVE | (poll_idle_q ? APU_VNRING_IDLE : 32'h0);
                begin state_q <= StIdleWr; state_op_q <= StIdleWr; end
              end else begin
                ring_q[poll_q].idle_cnt <= poll_icnt_p1_q;
                if (poll_last_q) begin state_q <= StPollGap; state_op_q <= StPollGap; end
                else begin
                  poll_q  <= poll_q + RIdxW'(1);
                  begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
                end
              end
            end else if (poll_last_q) begin
              begin state_q <= StPollGap; state_op_q <= StPollGap; end
            end else begin
              poll_q  <= poll_q + RIdxW'(1);
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end
          end

          StPollCap: begin
            if (pump_rd_done) begin
              pcap_err_q   <= mp_err_i;
              pcap_rd_q    <= mp_rd32;
              pcap_gt_q    <= (mp_rd32 > poll_head_q);
              pcap_bytes_q <= mp_rd32 - poll_head_q;
              begin state_q <= StPollCapD; state_op_q <= StPollCapD; end
            end
          end

          StPollCapD: begin
            if (!pcap_err_q) ring_q[poll_q].tail <= pcap_rd_q;
            if (pcap_err_q) begin
              ring_q[poll_q].fatal <= 1'b1;
              begin state_q <= StPollNext; state_op_q <= StPollNext; end
            end else if (pcap_gt_q) begin
              st_q[0] <= '{live: 1'b1, kind: SK_RING, ring: poll_q,
                           base_head: poll_head_q,
                           base_w: '0,
                           bytes: pcap_bytes_q,
                           pos: '0, ctx: poll_ctx_q,
                           ring_stream: 1'b1};
              depth_q <= 1'b0;
              fatal_stream_q <= 1'b0;
              ring_q[poll_q].idle_cnt <= '0;
              gap_q <= '0; gap_cnt_q <= '0;
              begin state_q <= StDecFire; state_op_q <= StDecFire; end
            end else if (poll_ito_hit_q) begin
              ring_q[poll_q].idle     <= 1'b1;
              ring_q[poll_q].idle_cnt <= '0;
              wr_addr_q <= poll_stat_w_q;
              wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_IDLE;
              begin state_q <= StIdleWr; state_op_q <= StIdleWr; end
            end else begin
              ring_q[poll_q].idle_cnt <= poll_icnt_p1_q;
              begin state_q <= StPollNext; state_op_q <= StPollNext; end
            end
          end
          StIdleWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              begin state_q <= StPollNext; state_op_q <= StPollNext; end
            end
          end
          StPollNext: begin
            if (poll_last_q) begin state_q <= StPollGap; state_op_q <= StPollGap; end
            else begin
              poll_q  <= poll_q + RIdxW'(1);
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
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
              begin state_q <= StDecFire; state_op_q <= StDecFire; end
            end else if (xs_valid_i) begin
              gap_q <= '0; gap_cnt_q <= '0;
              begin state_q <= StIdle; state_op_q <= StIdle; end
            end else if (gap_cnt_q + 9'd1 < gap_goal_q) begin
              gap_cnt_q <= gap_cnt_q + 9'd1;
            end else begin
              gap_cnt_q <= '0;
              gap_q     <= park_any ? 9'd0 : gap_nxt_q;
              poll_q    <= '0;
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end
          end

          // ---- decode the command at the stream cursor ----------------------
          StDecFire: begin
            dec_start_q <= 1'b1;
            begin state_q <= StDecWait; state_op_q <= StDecWait; end
          end
          StDecWait: begin
            if (dec_done) begin
              cmd_type_q[depth_q]  <= dec_op.cmd_type;
              cmd_words_q[depth_q] <= dec_op.words;
              cmd_cn_q[depth_q]    <= dec_op.chain_n;
              dec_flt_q            <= (dec_op.fault != APU_VN_FAULT_NONE);
              dec_is_tr_q          <= (dec_op.cmd_type <= 32'(TW - 1)) &&
                                      (APU_VN_ACT[dec_op.cmd_type[8:0]].act_class == APU_VN_ACT_TRANSPORT);
              dec_is_b4_q          <= (dec_op.cmd_type == 32'hB4);
              dec_w_gt_q           <= (dec_op.words > 16'(TBUF));
              begin state_q <= StDecDisp; state_op_q <= StDecDisp; end
            end
          end
          StDecDisp: begin
            if (dec_flt_q) begin
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            end else if (dec_is_tr_q) begin
              tb_i      <= '0;
              tb_base_q <= '0;
              tr_ret_q  <= StTrPrep;
              if (dec_is_b4_q) begin
                tb_n_q  <= 7'd5;
                begin state_q <= StTrFire; state_op_q <= StTrFire; end
              end else if (dec_w_gt_q) begin
                begin state_q <= StFatal0; state_op_q <= StFatal0; end
              end else begin
                tb_n_q  <= 7'(cmd_words_q[depth_q]);
                begin state_q <= StTrFire; state_op_q <= StTrFire; end
              end
            end else begin
              fr_start_q <= 1'b1;
              begin state_q <= StFrontWait; state_op_q <= StFrontWait; end
            end
          end

          // ---- vnfront executes a regular command ----------------------------
          StFrontWait: begin
            if (fr_done) begin
              fr_flt_q   <= (fr_fault != APU_VN_FAULT_NONE);
              fr_rep_b_q <= {14'h0, fr_repn, 2'b00};
              begin state_q <= StFrontDone; state_op_q <= StFrontDone; end
            end
          end
          StFrontDone: begin
            if (fr_flt_q) begin
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            end else begin
              rep_pos_q <= rep_pos_q + fr_rep_b_q;
              begin state_q <= StNext0; state_op_q <= StNext0; end
            end
          end

          // ---- transport: stage the whole command into tbuf ------------------
          StTrFire: begin
            if (g_prd_w || g_pgm_w)
              begin state_q <= StTrCap; state_op_q <= StTrCap; end
          end
          StTrCap: begin
            if (pump_rd_done) begin
              if (mp_err_i) begin
                begin state_q <= StFatal0; state_op_q <= StFatal0; end
              end else begin
                tbuf[depth_q][tb_i] <= mp_rd32;
                tb_i <= tb_i + 6'd1;
                if (tb_i + 7'd1 >= tb_n_q)
                  begin state_q <= tr_ret_q; state_op_q <= tr_ret_q; end
                else
                  begin state_q <= StTrFire; state_op_q <= StTrFire; end
              end
            end
          end

          // 1-cycle operand pre-stage before StTrExec (kills dynamic tbuf[cmd_words-k] & 64b compares!)
          StTrPrep: begin
            automatic logic [5:0] w1 = 6'(cmd_words_q[depth_q] - 16'd1);
            automatic logic [5:0] w2 = 6'(cmd_words_q[depth_q] - 16'd2);
            automatic logic [5:0] w3 = 6'(cmd_words_q[depth_q] - 16'd3);
            tr_w23_q   <= {tbuf[depth_q][3], tbuf[depth_q][2]};
            tr_w45_q   <= {tbuf[depth_q][5], tbuf[depth_q][4]};
            f6_hnd_q   <= {tbuf[depth_q][w2], tbuf[depth_q][w3]};
            f6_rid_q   <= tbuf[depth_q][w1];
            f6_rid_z_q <= (tbuf[depth_q][w1] == 32'd0);
            b3_bad_q   <= !rep_live_q || ({tbuf[depth_q][3], tbuf[depth_q][2]} > {32'h0, rep_size_q});
            fb_gt_vq_q <= ({tbuf[depth_q][5], tbuf[depth_q][4]} > vq_seqno_q);
            fc_le_vq_q <= ({tbuf[depth_q][3], tbuf[depth_q][2]} <= vq_seqno_q);
            begin state_q <= StTrExec; state_op_q <= StTrExec; end
          end

          StTrExec: begin
            unique case (cmd_type_q[depth_q])
              32'hB2: begin
                t_rid_q    <= tbuf[depth_q][4];
                t_off64_q  <= {tbuf[depth_q][6], tbuf[depth_q][5]};
                t_size64_q <= {tbuf[depth_q][8], tbuf[depth_q][7]};
                begin state_q <= StOtReq; state_op_q <= StOtReq; end
              end
              32'hB3: begin
                if (b3_bad_q)
                  begin state_q <= StFatal0; state_op_q <= StFatal0; end
                else begin
                  rep_pos_q <= tr_w23_q[31:0];
                  begin state_q <= StNext0; state_op_q <= StNext0; end
                end
              end
              32'hB4: begin
                if (depth_q || tbuf[depth_q][2] == 32'h0 ||
                    tbuf[depth_q][2][31:16] != 16'h0)
                  begin state_q <= StFatal0; state_op_q <= StFatal0; end
                else begin
                  xs_cnt_q  <= tbuf[depth_q][2][15:0];
                  xs_i_q    <= '0;
                  xs_tb_q   <= 16'd5;
                  xs_rp_q   <= 16'd7 +
                               ({tbuf[depth_q][2][13:0], 2'b00} + tbuf[depth_q][2][15:0]);
                  tb_i      <= '0;
                  tb_base_q <= 16'd5;
                  tb_n_q    <= 7'd5;
                  tr_ret_q  <= StXsTuple;
                  begin state_q <= StTrFire; state_op_q <= StTrFire; end
                end
              end
              32'hBC: begin
                t_hnd_q <= tr_w23_q;
                t_rid_q <= tbuf[depth_q][10 + 4 * cmd_cn_q[depth_q]];
                begin state_q <= StOtReq; state_op_q <= StOtReq; end
              end
              32'hBD, 32'hBE: begin
                t_hnd_q   <= tr_w23_q;
                rof_ret_q <= StTrDo;
                begin state_q <= StTrRof; state_op_q <= StTrRof; end
              end
              32'hBF: begin
                t_hnd_q   <= tr_w23_q;
                t_off64_q <= tr_w45_q;
                t_val_q   <= {32'h0, tbuf[depth_q][6]};
                rof_ret_q <= StTrDo;
                begin state_q <= StTrRof; state_op_q <= StTrRof; end
              end
              32'hFB: begin
                if (fb_gt_vq_q)
                  vq_seqno_q <= tr_w45_q;
                begin state_q <= StNext0; state_op_q <= StNext0; end
              end
              32'hFC: begin
                if (fc_le_vq_q)
                  begin state_q <= StNext0; state_op_q <= StNext0; end
                else
                  begin state_q <= StWaitVq; state_op_q <= StWaitVq; end
              end
              32'hFD: begin
                t_hnd_q   <= tr_w23_q;
                t_val_q   <= tr_w45_q;
                rof_ret_q <= StWaitR;
                begin state_q <= StTrRof; state_op_q <= StTrRof; end
              end
              32'hF5: begin
                t_hnd_q <= tr_w45_q;
                begin state_q <= StWaitSem0; state_op_q <= StWaitSem0; end
              end
              32'hF6: begin
                t_hnd_q <= f6_hnd_q;
                t_rid_q <= f6_rid_q;
                if (f6_rid_z_q) begin state_q <= StOtPrep0; state_op_q <= StOtPrep0; end
                else            begin state_q <= StOtReq;   state_op_q <= StOtReq;   end
              end
              default: begin state_q <= StFatal0; state_op_q <= StFatal0; end
            endcase
          end

          StTrRof: begin
            rof_hit_q   <= rof_hit_w;
            rof_idx_q   <= rof_idx_w;
            rof_fat_q   <= ring_q[rof_idx_w].fatal;
            rof_idle_q  <= ring_q[rof_idx_w].idle;
            rof_stat_q  <= ring_q[rof_idx_w].status_w;
            rof_extra_q <= ring_q[rof_idx_w].extra_w + APU_VG_AP_WORD_W'(t_off64_q >> 2);
            rof_eok_q   <= (~(|t_off64_q[63:32])) &&
                           (({1'b0, t_off64_q[31:0]} + 33'd4) <= {1'b0, ring_q[rof_idx_w].extra_size});
            rof_hge_q   <= ({32'h0, ring_q[rof_idx_w].head} >= t_val_q);
            begin state_q <= rof_ret_q; state_op_q <= rof_ret_q; end
          end

          StTrDo: begin
            if (!rof_hit_q) begin
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            end else begin
              unique case (cmd_type_q[depth_q])
                32'hBD: begin
                  ring_q[rof_idx_q].live <= 1'b0;
                  begin state_q <= StNext0; state_op_q <= StNext0; end
                end
                32'hBE: begin
                  ring_q[rof_idx_q].idle_cnt <= '0;
                  ring_q[rof_idx_q].idle     <= 1'b0;
                  gap_q <= '0; gap_cnt_q <= '0;
                  wr_addr_q <= rof_stat_q;
                  wr_data_q <= APU_VNRING_ALIVE | (rof_fat_q ? APU_VNRING_FATAL : 32'h0);
                  begin state_q <= StApWr; state_op_q <= StApWr; end
                end
                32'hBF: begin
                  if (!rof_eok_q)
                    begin state_q <= StFatal0; state_op_q <= StFatal0; end
                  else begin
                    wr_addr_q <= rof_extra_q;
                    wr_data_q <= t_val_q[31:0];
                    begin state_q <= StApWr; state_op_q <= StApWr; end
                  end
                end
                default: begin state_q <= StFatal0; state_op_q <= StFatal0; end
              endcase
            end
          end

          StOtReq: if (ot_req_ready_i) begin state_q <= StOtCpl; state_op_q <= StOtCpl; end
          StOtCpl: begin
            if (ot_cpl_valid_i) begin
              if (ot_cpl_i.status != APU_OBJTAB_OK)
                begin state_q <= StFatal0; state_op_q <= StFatal0; end
              else begin
                blob_base_w_q <=
                  APU_VG_AP_WORD_W'((ot_cpl_i.entry.bind_offset - APU_VG_SHM_BASE) >> 2);
                blob_size_q <= ot_cpl_i.entry.size;
                ot_off_ok_q <= (t_off64_q <= ot_cpl_i.entry.size);
                blob_rem_q  <= ot_cpl_i.entry.size - t_off64_q;
                begin state_q <= StOtPrep; state_op_q <= StOtPrep; end
              end
            end
          end
          StOtPrep0: begin
            begin state_q <= StOtPrep; state_op_q <= StOtPrep; end
          end
          StOtPrep: begin
            ot_fit_ok_q <= ot_off_ok_q && (t_size64_q <= blob_rem_q);
            ot_boff_w_q <= blob_base_w_q + APU_VG_AP_WORD_W'(t_off64_q >> 2);
            sem_imp_q   <= (t_hnd_q != 64'h0) && sem_slot_ok_w;
            sem_slot_q  <= sem_slot_idx_w;
            cr_hnd_z_q  <= (t_hnd_q == 64'h0);
            begin state_q <= StOtDo; state_op_q <= StOtDo; end
          end
          StOtDo: begin
            unique case (cmd_type_q[depth_q])
              32'hB2: begin
                if (!ot_fit_ok_q)
                  begin state_q <= StFatal0; state_op_q <= StFatal0; end
                else begin
                  rep_live_q   <= 1'b1;
                  rep_base_w_q <= ot_boff_w_q;
                  rep_size_q   <= t_size64_q[31:0];
                  rep_pos_q    <= '0;
                  begin state_q <= StNext0; state_op_q <= StNext0; end
                end
              end
              32'hB4: begin
                if (!ot_fit_ok_q)
                  begin state_q <= StFatal0; state_op_q <= StFatal0; end
                else if (rep_live_q) begin
                  tb_i      <= '0;
                  tb_base_q <= xs_rp_q;
                  tb_n_q    <= 7'd2;
                  tr_ret_q  <= StXsRep;
                  begin state_q <= StTrFire; state_op_q <= StTrFire; end
                end else
                  begin state_q <= StXsOpen; state_op_q <= StXsOpen; end
              end
              32'hBC: begin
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
                cr_nofree_q <= !rfree_any_w;
                cr_free_q   <= rfree_any_w ? {{(8-RIdxW){1'b0}}, rfree_idx_w} : 8'h0;
                cr_dup_q    <= rof_hit_w;
                begin state_q <= StCrRingP0; state_op_q <= StCrRingP0; end
              end
              32'hF6: begin
                if (!sem_imp_q)
                  begin state_q <= StFatal0; state_op_q <= StFatal0; end
                else begin
                  sem_q[sem_slot_q] <= '{valid: 1'b1, handle: t_hnd_q, rid: t_rid_q};
                  begin state_q <= StNext0; state_op_q <= StNext0; end
                end
              end
              default: begin state_q <= StFatal0; state_op_q <= StFatal0; end
            endcase
          end
          StCrRingP0: begin
            cr_bad0_q     <= cr_hnd_z_q || cr_nofree_q || cr_dup_q ||
                             (cr_off_q > blob_size_q) || !cr_pow2_w;
            cr_bad1_q     <= ({1'b0, cr_hd_q} + 33'd4 > {1'b0, cr_sz_q[31:0]}) ||
                             ({1'b0, cr_tl_q} + 33'd4 > {1'b0, cr_sz_q[31:0]}) ||
                             ({1'b0, cr_st_q} + 33'd4 > {1'b0, cr_sz_q[31:0]});
            blob_cr_rem_q <= blob_size_q - cr_off_q;
            cr_base_w_q   <= cr_lo_w;
            cr_end_w_q    <= cr_hi_w;
            cr_ovl_q      <= cr_ovl_v;
            cr_idl_clmp_q <= ((|cr_idl1_q) || (cr_idl0_q > IdleToMax)) ? IdleToMax : cr_idl0_q;
            begin state_q <= StCrRingP; state_op_q <= StCrRingP; end
          end
          StCrRingP: begin
            cr_bad_q <= cr_bad0_q || cr_bad1_q || (cr_sz_q > blob_cr_rem_q) ||
                        ({1'b0, cr_bof_q} + {1'b0, cr_bsz_q} > {1'b0, cr_sz_q[31:0]}) ||
                        ({1'b0, cr_eof_q} + {1'b0, cr_esz_q} > {1'b0, cr_sz_q[31:0]});
            begin state_q <= StCrRingGo; state_op_q <= StCrRingGo; end
          end
          StCrRingGo: begin
            if (cr_bad_q) begin
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            end else begin
              gap_q <= '0; gap_cnt_q <= '0;
              for (int g = 0; g < Rings; g++)
                if (cr_ovl_q[g]) ring_q[g].live <= 1'b0;
              ring_q[cr_free_q[RIdxW-1:0]] <=
                '{live: 1'b1, fatal: 1'b0, idle: 1'b0,
                  handle: t_hnd_q,
                  ctx: st_q[depth_q].ctx, head: '0,
                  head_w:     cr_base_w_q + APU_VG_AP_WORD_W'(cr_hd_q  >> 2),
                  tail_w:     cr_base_w_q + APU_VG_AP_WORD_W'(cr_tl_q  >> 2),
                  status_w:   cr_base_w_q + APU_VG_AP_WORD_W'(cr_st_q  >> 2),
                  buf_w:      cr_base_w_q + APU_VG_AP_WORD_W'(cr_bof_q >> 2),
                  buf_size:   cr_bsz_q,
                  extra_w:    cr_base_w_q + APU_VG_AP_WORD_W'(cr_eof_q >> 2),
                  extra_size: cr_esz_q,
                  idle_to:    cr_idl_clmp_q,
                  idle_cnt: '0, parked: 1'b0,
                  rid: t_rid_q, tail: '0};
              wr_addr_q <= cr_base_w_q + APU_VG_AP_WORD_W'(cr_st_q >> 2);
              wr_data_q <= APU_VNRING_ALIVE;
              begin state_q <= StApWr; state_op_q <= StApWr; end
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
            begin state_q <= StOtReq; state_op_q <= StOtReq; end
          end
          StXsRep: begin
            rep_pos_q <= 32'({tbuf[depth_q][1], tbuf[depth_q][0]});
            begin state_q <= StXsOpen; state_op_q <= StXsOpen; end
          end
          StXsOpen: begin
            st_q[1] <= '{live: 1'b1, kind: SK_LIN_AP,
                         ring: '0, base_head: '0,
                         base_w: blob_base_w_q +
                                 APU_VG_AP_WORD_W'(t_off64_q >> 2),
                         bytes: 32'(t_size64_q), pos: '0,
                         ctx: st_q[0].ctx, ring_stream: 1'b0};
            depth_q <= 1'b1;
            begin state_q <= StDecFire; state_op_q <= StDecFire; end
          end

          // ---- ExecuteCommandStreams iteration -------------------------------
          StWinNext: begin
            if (xs_i_q + 16'd1 >= xs_cnt_q) begin
              begin state_q <= StNext0; state_op_q <= StNext0; end
            end else begin
              xs_i_q    <= xs_i_q + 16'd1;
              xs_tb_q   <= xs_tb_q + 16'd5;
              xs_rp_q   <= xs_rp_q + 16'd2;
              tb_i      <= '0;
              tb_base_q <= xs_tb_q + 16'd5;
              tb_n_q    <= 7'd5;
              tr_ret_q  <= StXsTuple;
              begin state_q <= StTrFire; state_op_q <= StTrFire; end
            end
          end

          StWaitVq: begin
            if (tr_w23_q <= vq_seqno_q)
              begin state_q <= StNext0; state_op_q <= StNext0; end
            else begin
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring) : Rings] <=
                '{live: 1'b1, is_vq: 1'b1, is_sem: 1'b0,
                  is_semall: 1'b0,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q, wring: '0, srid: '0,
                  seqno: tr_w23_q};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end
          end

          StWaitR: begin
            if (!rof_hit_q)
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            else if (rof_hge_q)
              begin state_q <= StNext0; state_op_q <= StNext0; end
            else begin
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring) : Rings] <=
                '{live: 1'b1, is_vq: 1'b0, is_sem: 1'b0,
                  is_semall: 1'b0,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q,
                  wring: rof_idx_q,
                  srid: '0, seqno: t_val_q};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end
          end

          StWaitSem0: begin
            begin state_q <= StWaitSem; state_op_q <= StWaitSem; end
          end

          StWaitSem: begin
            sem_imp_q      <= sem_hit_any_w;
            sem_rid_q      <= t_sem_rid_w;
            sem_wait_rdy_q <= sem_hit_any_w ? tsem_rdy_w : semall_rdy_w;
            sem_wait_fat_q <= sem_hit_any_w ? tsem_fat_w : semall_fat_q;
            begin state_q <= StSemRdy; state_op_q <= StSemRdy; end
          end

          StSemRdy: begin
            if (!sem_wait_rdy_q) begin
              park_q[st_q[0].kind == SK_RING ? int'(st_q[0].ring) : Rings] <=
                '{live: 1'b1, is_vq: 1'b0, is_sem: sem_imp_q,
                  is_semall: !sem_imp_q,
                  st0: st_q[0], st1: st_q[1],
                  depth: depth_q, wring: '0,
                  srid: sem_imp_q ? sem_rid_q : '0, seqno: '0};
              if (st_q[0].ring_stream)
                ring_q[st_q[0].ring].parked <= 1'b1;
              st_q[0].live <= 1'b0;
              st_q[1].live <= 1'b0;
              depth_q <= 1'b0;
              poll_q <= '0; gap_q <= '0; gap_cnt_q <= '0;
              begin state_q <= StPollPrep; state_op_q <= StPollPrep; end
            end else if (sem_wait_fat_q)
              begin state_q <= StFatal0; state_op_q <= StFatal0; end
            else
              begin state_q <= StNext0; state_op_q <= StNext0; end
          end

          StApWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              begin state_q <= StNext0; state_op_q <= StNext0; end
            end
          end
          StHeadWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) begin
                ring_q[std_ridx_q].fatal <= 1'b1;
                fatal_stream_q <= 1'b1;
                begin state_q <= StDecNext; state_op_q <= StDecNext; end
              end else if (std_rstrm_q && std_rlive_q) begin
                wr_addr_q <= std_rstat_q;
                wr_data_q <= APU_VNRING_ALIVE | (std_ridle_q ? APU_VNRING_IDLE : 32'h0);
                begin state_q <= StStatWr; state_op_q <= StStatWr; end
              end else begin
                begin state_q <= StDecNext; state_op_q <= StDecNext; end
              end
            end
          end

          StStatWr: begin
            if (pump_wr_done) begin
              if (mp_err_i) fatal_stream_q <= 1'b1;
              begin state_q <= StDecNext; state_op_q <= StDecNext; end
            end
          end

          StNext0: begin
            std_ridx_q    <= st_q[depth_q].ring;
            std_ctx_q     <= st_q[depth_q].ctx;
            std_rstrm_q   <= st_q[depth_q].ring_stream &&
                             !(ctx_kill_valid_i && (st_q[depth_q].ctx == ctx_kill_id_i)) &&
                             !(devlost_valid_i  && (st_q[depth_q].ctx == devlost_ctx_i));
            std_rlive_q   <= ring_q[st_q[depth_q].ring].live &&
                             !(ctx_kill_valid_i && (st_q[depth_q].ctx == ctx_kill_id_i));
            std_ridle_q   <= ring_q[st_q[depth_q].ring].idle;
            std_rhead_q   <= ring_q[st_q[depth_q].ring].head + {14'h0, cmd_words_q[depth_q], 2'b00};
            std_rhead_w_q <= ring_q[st_q[depth_q].ring].head_w;
            std_rstat_q   <= ring_q[st_q[depth_q].ring].status_w;
            begin state_q <= StNext; state_op_q <= StNext; end
          end

          StNext: begin
            st_q[depth_q].pos <= st_q[depth_q].pos + {14'h0, cmd_words_q[depth_q], 2'b00};
            if (std_rstrm_q && std_rlive_q) begin
              ring_q[std_ridx_q].head <= std_rhead_q;
              wr_addr_q <= std_rhead_w_q;
              wr_data_q <= std_rhead_q;
              begin state_q <= StHeadWr; state_op_q <= StHeadWr; end
            end else begin
              begin state_q <= StDecNext; state_op_q <= StDecNext; end
            end
          end

          StDecNext: begin
            if (st_q[depth_q].pos >= st_q[depth_q].bytes) begin
              st_q[depth_q].live <= 1'b0;
              if (depth_q) begin
                depth_q <= 1'b0;
                begin state_q <= StWinNext; state_op_q <= StWinNext; end
              end else if (st_q[0].kind != SK_LIN_GM) begin
                st_q[0].live <= 1'b0;
                begin state_q <= StIdle; state_op_q <= StIdle; end
              end else begin
                begin state_q <= StXsDone; state_op_q <= StXsDone; end
              end
            end else begin
              begin state_q <= StDecFire; state_op_q <= StDecFire; end
            end
          end
          StXsDone: begin state_q <= StIdle; state_op_q <= StIdle; end

          // ---- fatal ------------------------------------------------------------
          StFatal0: begin
            std_ridx_q  <= st_q[depth_q].ring;
            std_ctx_q   <= st_q[depth_q].ctx;
            std_rstrm_q <= st_q[depth_q].ring_stream &&
                           !(ctx_kill_valid_i && (st_q[depth_q].ctx == ctx_kill_id_i)) &&
                           !(devlost_valid_i  && (st_q[depth_q].ctx == devlost_ctx_i));
            std_rstat_q <= ring_q[st_q[depth_q].ring].status_w;
            std_ridle_q <= ring_q[st_q[depth_q].ring].idle;
            begin state_q <= StFatal; state_op_q <= StFatal; end
          end
          StFatal: begin
            if (std_rstrm_q) begin
              ring_q[std_ridx_q].fatal <= 1'b1;
              wr_addr_q <= std_rstat_q;
              wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_FATAL |
                           (std_ridle_q ? APU_VNRING_IDLE : 32'h0);
              begin state_q <= StFatalWr; state_op_q <= StFatalWr; end
            end else begin
              if (st_q[0].kind == SK_LIN_GM)
                fatal_stream_q <= 1'b1;
              st_q[depth_q].live <= 1'b0;
              begin state_q <= StFatalNext0; state_op_q <= StFatalNext0; end
            end
          end
          StFatalWr: begin
            if (pump_wr_done || !std_rstrm_q) begin
              if (std_rstrm_q) fatal_stream_q <= 1'b1;
              st_q[depth_q].live <= 1'b0;
              begin state_q <= StFatalNext0; state_op_q <= StFatalNext0; end
            end
          end
          StFatalNext0: begin
            st0_ridx_q  <= st_q[0].ring;
            st0_ctx_q   <= st_q[0].ctx;
            st0_rstrm_q <= st_q[0].ring_stream &&
                           !(ctx_kill_valid_i && (st_q[0].ctx == ctx_kill_id_i)) &&
                           !(devlost_valid_i  && (st_q[0].ctx == devlost_ctx_i));
            st0_rstat_q <= ring_q[st_q[0].ring].status_w;
            st0_ridle_q <= ring_q[st_q[0].ring].idle;
            begin state_q <= StFatalNext; state_op_q <= StFatalNext; end
          end
          StFatalNext: begin
            if (depth_q) begin
              depth_q <= 1'b0;
              st_q[1].live <= 1'b0;
              if (st0_rstrm_q) begin
                ring_q[st0_ridx_q].fatal <= 1'b1;
                wr_addr_q <= st0_rstat_q;
                wr_data_q <= APU_VNRING_ALIVE | APU_VNRING_FATAL |
                             (st0_ridle_q ? APU_VNRING_IDLE : 32'h0);
                begin state_q <= StFatalWr2; state_op_q <= StFatalWr2; end
              end else if (st_q[0].kind == SK_LIN_GM) begin
                begin state_q <= StXsDone; state_op_q <= StXsDone; end
              end else begin
                begin state_q <= StIdle; state_op_q <= StIdle; end
              end
            end else if (st_q[0].kind != SK_LIN_GM) begin
              begin state_q <= StIdle; state_op_q <= StIdle; end
            end else begin
              begin state_q <= StXsDone; state_op_q <= StXsDone; end
            end
          end
          StFatalWr2: begin
            if (pump_wr_done || !st0_rstrm_q)
              begin state_q <= StIdle; state_op_q <= StIdle; end
          end

          default: begin state_q <= StIdle; state_op_q <= StIdle; end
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
