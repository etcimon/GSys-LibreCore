// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Submit-time command executor (§6 of
// architecture/uncore/apu-vulkan-engine.md).  A depth-4 submit FIFO
// carries {fence slot, up to 4 command buffers}; each buffer's records
// are read back from cmdrec, every stored handle re-resolved through
// objtab LOOKUP by {gen,slot} so a destroyed object between record and
// submit loses the submission (DEVICE_LOST on the fence).  State
// records update the executor state registers; work records are issued
// on work_valid_o/work_ready_i with a state snapshot; PipelineBarrier
// and submit end drain outstanding work via work_done_i.  Buffers are
// PINned at submit and UNPINned when their records complete.
//
// done_seq_o counts completed submissions; fence_signaled_o /
// fence_lost_o give the WAIT class per-fence OK / DEVICE_LOST;
// fence_clr_i (one-cycle mask pulse) implements vkResetFences.
//
// Timing impact: one objtab or cmdreq transaction per micro-step, all
// handshakes registered; the widest cones are the 512-bit record
// unpacking and the state-register update mux.  The submit FIFO and
// state registers are flops; no SRAM.
//
// Review checklist: async active-low reset; no latches; single
// always_ff; Enable=0 elaborates no datapath; done_seq wraps mod 2^16.

module g6lc_apu_cmdexec
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_mp_pkg::*;
#(
  parameter bit          Enable = 1'b0,
  parameter int unsigned Fences = 16,
  // §7b exception contract (2026-10-16): per-work-item watchdog — if
  // 2**WorkBudgetLog2 cycles pass with work outstanding and neither a
  // work issue nor a completion, an engine did not return: true
  // device loss.  The default (~1 s at 1 GHz) sits far above any
  // legal work item; verification fixtures override it.
  parameter int unsigned WorkBudgetLog2 = 30,
  // sticky execution-fault registers, one per context tag
  parameter int unsigned FaultCtxs = 32,
  // FP0 frame counters: assembly vs work-wait class breakdown, read
  // hierarchically by benches (no port; 0 = no cells)
  parameter bit          PerfClassEn = 1'b0,
  // CS-6b: multi-beat NR1 burst for the indirect-operand fetch
  // (StIndRd) — one burst request streams all record beats instead of
  // a single-beat round-trip per 64-bit word.  0 = legacy per-beat.
  parameter bit          VtxBurstEn = 1'b0
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic               testmode_i,
  input  logic               submit_valid_i,
  output logic               submit_ready_o,
  input  apu_cmdexec_submit_t submit_i,
  output logic               cr_req_valid_o,
  input  logic               cr_req_ready_i,
  output apu_cmdrec_req_t    cr_req_o,
  input  logic               cr_cpl_valid_i,
  output logic               cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t    cr_cpl_i,
  output logic               ot_req_valid_o,
  input  logic               ot_req_ready_i,
  output apu_objtab_req_t    ot_req_o,
  input  logic               ot_cpl_valid_i,
  output logic               ot_cpl_ready_o,
  input  apu_objtab_cpl_t    ot_cpl_i,
  // §7b/5a-ii: ObjPay port (descriptor-set storage reads during
  // dispatch assembly; grant-arbitrated with vnfront in vgtop)
  output logic               op_req_valid_o,
  input  logic               op_req_ready_i,
  output apu_objpay_req_t    op_req_o,
  input  logic               op_cpl_valid_i,
  output logic               op_cpl_ready_o,
  input  apu_objpay_cpl_t    op_cpl_i,
  // G3b-ii: ShaderCore residency-manager client — pipeline module
  // handle -> slot resolve (LOOKUP / FILL) and slot pin release
  // (UNPIN).  sm_req_o is level-held until sm_gnt_i; a completion
  // pulses sm_cpl_i with sm_cpl_pl_i.  Shares the shcore manager
  // port with vnfront through the vgtop arbiter.
  output logic               sm_req_o,
  output apu_sh_sm_req_t     sm_req_pl_o,
  input  logic               sm_gnt_i,
  input  logic               sm_cpl_i,
  input  apu_sh_sm_cpl_t     sm_cpl_pl_i,
  // §5a G3b-iii: dedicated aperture word port (vgtop mp index 5 /
  // APU_MP_EXEC) — indirect-command operand words are fetched from
  // the bound buffer's aperture extent at issue time, the same path
  // xfer uses for bulk transfers
  output logic               mp_req_valid_o,
  input  logic               mp_req_ready_i,
  output apu_mp_req_t        mp_req_o,
  input  logic               mp_rsp_valid_i,
  input  apu_mp_rsp_t        mp_rsp_i,
  output logic               work_valid_o,
  input  logic               work_ready_i,
  output apu_cmdexec_work_t  work_o,
  input  logic               work_done_i,
  input  apu_sh_done_t       work_done_pl_i,
  // §7b/5a-ii: shcore dispatch sideband (valid with work_o)
  output apu_xfer_desc_t     xf_o,   // §12.3 C/5a: Xfer operand desc
  // G1c: resolved raster draw sideband — valid alongside work_o for
  // vkCmdDraw/vkCmdDrawIndexed and the internal BeginRenderPass CLEAR
  // work (issued under ctype VK_CMD_CLEAR_ATTACHMENTS_EXT)
  output apu_rast_draw_t     rd_o,
  output logic [2:0]         disp_slot_o,
  output apu_sh_desc_t       desc_o, // §12.3 F5 descriptor sideband
  // §23 D-PUSH: resolved push-descriptor operand writes -> shwave
  // store + CB-begin clear pulse (see apu_sh_pdsc_wr_t)
  output apu_sh_pdsc_wr_t    pdsc_wr_o,
  output logic               pdsc_clr_o,
  output logic [6:0]         push_n_o,
  output logic [2047:0]      push_o,
  output logic [15:0]        done_seq_o,
  output logic [Fences-1:0]  fence_signaled_o,
  output logic [Fences-1:0]  fence_lost_o,
  input  logic [Fences-1:0]  fence_clr_i,
  // §7b exception contract: vnfront pulses a fence's bit when the
  // submit that carried it failed before reaching the executor —
  // the slot goes signaled+lost so the guest's vkWaitForFences
  // terminates (DEVICE_LOST) instead of waiting on an unarmed fence
  input  logic [Fences-1:0]  fence_fail_i,
  // §12.3 3d-d: vgctl relocation hold — while high the executor
  // dequeues and issues no NEW submission; an in-flight submission
  // runs to completion.  idle_o = nothing in flight (FSM at rest and
  // no outstanding work); queued FIFO submissions stay held, so
  // idle_o deliberately does not consult fifo_n_q.
  input  logic               hold_i,
  output logic               idle_o,
  // §7b exception contract (2026-10-16): watchdog device loss — a
  // one-cycle pulse with the faulting submission's ctx tag; vnpump
  // marks that context's rings FATAL.  dead_o is the sticky level.
  output logic               devlost_valid_o,
  output logic [7:0]         devlost_ctx_o,
  output logic               dead_o,
  // drained indication: FSM idle, submit FIFO empty, no outstanding
  // work items (used by the vgsys idle_o / reset sequencer)
  output logic               busy_o,
  // §3a query-statistics bus from the raster {fs_invocations,
  //   occlusion_samples, ia_primitives, ia_vertices} — free-running and
  //   monotonic; Begin/End difference it across the drain-bounded
  //   window.  Constant '0 while the raster's PerfCountersEn is 0.
  input  logic [4*32-1:0]    qry_stat_i
);
  if (!Enable) begin : gen_off
    // Constant fills on multi-Kbit structs (rd_o is ~9.4 Kbit) trip
    // WIDTHCONCAT's >8k replication heuristic; they are deliberate zeros.
    /*verilator lint_off WIDTHCONCAT*/
    assign submit_ready_o  = 1'b0;
    assign busy_o          = 1'b0;
    assign cr_req_valid_o  = 1'b0;
    assign cr_req_o        = '0;
    assign cr_cpl_ready_o  = 1'b0;
    assign ot_req_valid_o  = 1'b0;
    assign ot_req_o        = '0;
    assign ot_cpl_ready_o  = 1'b0;
    assign op_req_valid_o  = 1'b0;
    assign op_req_o        = '0;
    assign op_cpl_ready_o  = 1'b0;
    assign sm_req_o        = 1'b0;
    assign sm_req_pl_o     = '0;
    assign mp_req_valid_o  = 1'b0;
    assign mp_req_o        = '0;
    assign work_valid_o    = 1'b0;
    assign work_o          = '0;
    assign xf_o            = '0;
    assign rd_o            = '0;
    assign disp_slot_o     = '0;
    assign desc_o          = '{default: '0};
    assign pdsc_wr_o       = '{default: '0};
    assign pdsc_clr_o      = 1'b0;
    assign push_n_o        = '0;
    assign push_o          = '0;
    assign done_seq_o      = '0;
    assign fence_signaled_o = '0;
    assign fence_lost_o    = '0;
    assign idle_o          = 1'b1;
    assign devlost_valid_o = 1'b0;
    assign devlost_ctx_o   = '0;
    assign dead_o          = 1'b0;
    /*verilator lint_on WIDTHCONCAT*/
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | submit_valid_i |
                    hold_i |
                    cr_req_ready_i | cr_cpl_valid_i | (|cr_cpl_i) |
                    ot_req_ready_i | ot_cpl_valid_i | (|ot_cpl_i) |
                    op_req_ready_i | op_cpl_valid_i | (|op_cpl_i) |
                    mp_req_ready_i | mp_rsp_valid_i | (|mp_rsp_i) |
                    sm_gnt_i | sm_cpl_i | (|sm_cpl_pl_i) |
                    work_ready_i | work_done_i | (|work_done_pl_i) |
                    (|fence_clr_i) | (|submit_i) | (|fence_fail_i);
  end else begin : gen_on
    localparam int unsigned Fifo = 4;
    localparam logic [4:0]   FENCE_NONE = 5'd31;

    typedef enum logic [7:0] {
      StIdle, StPinReq, StPinCpl, StCntReq, StCntCpl,
      StRdReq, StRdCpl, StResReq, StResCpl, StDispatch,
      StWork, StDrain, StUnpReq, StUnpCpl, StNextBuf,
      StBufDone, StFinalDrain, StCbRes, StCbResCpl, StDone,
      // G3b-ii: shcore residency-manager client + module resolver —
      // StSmReq/StSmCpl are the request subroutine (level-held req,
      // gnt accept, cpl); StRsReq/..C resolve {handle,park} -> slot
      // via LOOKUP, FILL on miss (pinning the slot for the record),
      // execution-fault on a scan-faulting fill; StUnpD drains the
      // completed-work pending-UNPIN queue (FILL-BUSY backoff and
      // per-buffer hygiene); StPBR/StPBRC read one ObjPay word of a
      // pipeline module-handle block
      StSmReq, StSmCpl, StRsReq, StRsLookC, StRsFillC, StUnpD,
      StPBR, StPBRC,
      StDsModR0, StDsModR1, StDsModR2, StDsModRC,
      StDrModR0, StDrModR1, StDrModR2, StDrModR3,
      StDrModRC0, StDrModRC1,
      StPayReq, StPayCpl, StPayPdHdr, StPayPdClr, StPayPdCommit,
      // §23 D-PUSH stage 2: per-element objtab resolve of the decoded
      // pd_raw_q operands — buffer LOOKUP (handle->bind_mem/bind_off/
      // size) then bound-memory READSLOT (kind/gen/UNBACKED/bounds) ->
      // {mh,eb,esz,ok} into the pdsc_* overlay store
      StPdRes, StPdBufReq, StPdBufCpl, StPdMemReq, StPdMemCpl,
      StPdOk0, StPdDone,
      // §23 D-PUSH image/texel arm: dtype 0..3 resolve view LOOKUP ->
      // image READSLOT -> per-mip offset/dim walk (StPdMip) -> bound-
      // memory READSLOT -> sampler LOOKUP (dtype 0/1) -> mid={w2..w6}
      // record words into the same pdsc beat.  dtype 4/5 (texel) and
      // the model-rejected forms fail closed through StPdOk0.
      StPdVwReq, StPdVwCpl, StPdImgReq, StPdImgCpl, StPdMip0, StPdMip,
      StPdIMemReq, StPdIMemCpl, StPdSmpReq, StPdSmpCpl, StPdImgOk,
      // §7b/5a-ii + §12.3 F5: dispatch assembly — pipeline -> pipeline
      // layout -> per bound set {layout compat, pool liveness, poison,
      // binding rows}; resolves into the desc sideband, no flop bind
      // table
      StDsPipeReq, StDsPipeCpl,
      StDsLayReq, StDsLayCpl, StDsLayGo,
      StDsSetCk, StDsSetCkN,
      StDsSlRd, StDsSlRdC, StDsSlHi, StDsSlHiC,
      StDsSlReq, StDsSlCpl,
      StDsSetReq, StDsSetCpl,
      StDsDslReq, StDsDslCpl,
      StDsPoolReq, StDsPoolCpl,
      StDsRowNb, StDsRowNbC,
      StDsIssue, StDsDone, StDsDoneInd,
      StXfBufReq, StXfBufCpl, StXfBufGo, StXfMemReq, StXfMemCpl, StXfMemGo0, StXfMemGo,
      StBrpRpReq, StBrpRpCpl, StBrpPayReq, StBrpPayCpl, StBrpPaySp,
      StBrpFbReq, StBrpFbCpl, StBrpVwLo, StBrpVwLoC,
      StBrpVwHi, StBrpVwHiC, StBrpVwReq, StBrpVwCpl,
      StBrpIssue, StBrpClrN, StBrpClrGo, StNextSubpass, StDispDraw, StDrainGo,
      StDrPay, StDrPayReq, StDrPayCpl, StDrPayW71, StDrVbN, StDrIbN,
      StXcFetch, StXcFetchC, StXcLk, StXcLkC, StXcPop,
      StEvSet, StEvSetC, StWvRd, StWvRdC, StWvLk, StWvLkC, StWvWait,
      StIndRd, StIndRdC, StIndDone, StIndCnt, StIndDraw,
      StQryLk, StQryLkC, StQryLkGo, StQryW, StQryWC, StQryBegS, StQryEndD,
      StCpBufReq, StCpBufCpl, StCpMemReq, StCpMemCpl, StCpMemGo0a, StCpMemGo0, StCpMemGo,
      StCpRd, StCpRdC, StCpWr, StCpWrReq, StCpWrC
    } state_e;
    state_e              state_q, state_io_q, state_cls_q;
    // submit FIFO (flops)
    apu_cmdexec_submit_t fifo_q [Fifo];
    logic [2:0]          fifo_head_q, fifo_tail_q, fifo_n_q;
    // execution registers
    apu_cmdexec_submit_t cur_q;
    logic [2:0]          buf_i_q;       // buffer index within submit
    logic [2:0]          pin_i_q;       // pin substep
    logic [15:0]         rec_i_q;       // record cursor (chunked
                                        // buffers exceed 8 bits)
    logic [15:0]         rec_n_q;       // record count
    logic [31:0]         cur_cbd_q;     // current buffer's descriptor
                                        // word address (§5a G3b-iii)
    // §5a G3b-iii: one-deep secondary-command-buffer stack —
    // {cbd, cursor, count} of the suspended primary
    logic                sec_v_q;
    logic [31:0]         sec_cbd_q;
    logic [31:0]         sec_payb_q;  // ExecuteCommands payload base
    logic [15:0]         sec_ri_q, sec_rn_q;
    logic [15:0]         sxc_i_q, sxc_n_q;  // ExecuteCommands list walk
    logic [31:0]         xc_hnd_q;          // secondary handle fetched
    logic [31:0]         xc_cbd_q;          // resolved secondary cbd
    // §5a G3b-iii: command-buffer event machinery — pending action
    // after the barrier drain (0 none, 1 set, 2 reset, 3 wait)
    logic [1:0]          bar_act_q;
    logic [15:0]         wv_i_q, wv_n_q;    // WaitEvents list walk
    logic [6:0]          wv_cyc_q;          // 64-cycle poll divider
    logic [31:0]         wv_hnd_q;          // event under poll
    // §5a G3b-iii: indirect-command operand fetch — the bound
    // buffer's resolved aperture base + byte span, beat cursor, and
    // the fetched words (up to 4 aligned 64-bit beats cover the
    // 12/16/20-byte command at any 4-byte-aligned offset)
    logic                ind_q;             // record is indirect
    logic                ind_idx_q;         // DrawIndexedIndirect
    logic [63:0]         ind_base_q;        // aperture byte base
    logic [2:0]          ind_i_q, ind_nb_q; // beat cursor / count
    logic [7:0][31:0]    ind_w_q;           // raw beat halves
    // CS-6b: set when the in-flight StIndRd request was issued as an
    // NR1 burst — StIndRdC then consumes the streamed beats back-to-
    // back instead of returning to StIndRd for a fresh request.
    logic                ind_burst_q;
    // Vulkan 1.x multi-draw-indirect: drawCount>1 re-arms the operand
    // fetch at ind_base + i*stride.  ind_left_q counts draws still to
    // issue after the in-flight one; ind_stride_q/ind_len_q carry the
    // record's stride and the fixed command byte length; ind_xb_q/
    // ind_xs_q keep the resolved aperture base + operand extent so the
    // loop can bounds-check each stride step like the first fetch.
    logic                ind_loop_q;        // multi-draw indirect active
    logic [31:0]         ind_left_q;        // draws remaining after cur
    logic [31:0]         ind_stride_q;      // stride bytes per command
    logic [4:0]          ind_len_q;         // command byte length
    logic [63:0]         ind_xb_q;          // resolved aperture base
    logic [31:0]         ind_xs_q;          // operand extent bytes
    // Vulkan 1.2 DrawIndirectCount: while set, the in-flight indirect
    // fetch is the countBuffer word (not a Vk*IndirectCommand); the
    // StIndRdC completion clamps it to maxDrawCount and arms the real
    // command fetch.  ind_xb_q/ind_xs_q/ind_len_q/ind_stride_q already
    // hold the COMMANDS-buffer extent across the count fetch.
    logic                ind_cnt_q;
    apu_cmdrec_rec_t     rec_q;         // current record
    logic [2:0]          h_i_q;         // handle resolve cursor
    logic [6:0]          pay_i_q;       // §7b arena read cursor
    logic [6:0]          pay_n_q;       // §7b arena reads left
    logic                pay_push_q;    // walk feeds the push shadow
    logic [5:0]          pay_dst_q;     // push shadow word offset
    logic [4:0]          pay_nset_q;    // bind walk: sets/bindings in the call
    logic [3:0][4:0]     pay_dnb_q;     // bind walk: ndyn per set
                                        // (call order)
    // §23 D-PUSH: vkCmdPushDescriptorSet{,2} — the pay stream is a
    // nested VkWriteDescriptorSet array: per write a 4-word header
    // {dstBinding,dstArrayElement,descriptorCount,descriptorType}
    // then descriptorCount elements of stride(dtype) union words
    // (6=buffer {buf,off,rng} u64s, 5=image {smp,view,layout},
    // 2=texel {view}).  The shared pay_i_q is only 7 bits (<128 words)
    // while a legal push can exceed that, so the walk uses its own
    // 10-bit cursor pd_cur_q and terminates on writeCount==imm[2]
    // rather than pay_n_q.  Completed elements land in pd_raw_q as
    // {set,binding,element,dtype,handle,off,rng} for the objtab pass.
    logic                pay_pdesc_q;
    logic [9:0]          pd_cur_q;      // pay word cursor (10b, 1 chunk)
    logic [4:0]          pd_wr_q;       // writes completed (imm[2])
    logic [2:0]          pd_hd_q;       // header word index 0..3
    logic [3:0]          pd_st_q;       // element stride this write
    logic [15:0]         pd_el_q;       // elements emitted this write
    logic [2:0]          pd_wi_q;       // word index inside element
    logic [15:0]         pd_bind_q;     // dstBinding
    logic [15:0]         pd_e0_q;       // dstArrayElement
    logic [15:0]         pd_cnt_q;      // descriptorCount
    logic [7:0]          pd_type_q;     // descriptorType
    logic [5:0][31:0]    pd_ew_q;       // current element's raw words
    // parsed-element buffer (decode stage output); the objtab pass
    // resolves each {binding,element,dtype,w[]} into the push-operand
    // store the shwave overlay consults.  set is uniform = imm[1].
    logic [5:0]          pd_raw_n_q;    // elements buffered (cap 32)
    logic [31:0]         pd_raw_bind_q [32];
    logic [31:0]         pd_raw_el_q   [32];
    logic [31:0]         pd_raw_ty_q   [32];
    logic [31:0]         pd_raw_w0_q   [32];
    logic [31:0]         pd_raw_w1_q   [32];
    logic [31:0]         pd_raw_w2_q   [32];
    logic [31:0]         pd_raw_w3_q   [32];
    logic [31:0]         pd_raw_w4_q   [32];
    logic [31:0]         pd_raw_w5_q   [32];
    // §23 D-PUSH stage 2: resolved push-operand store.  Overlay key
    // (set=imm[1], binding, element) -> the record fields shwave
    // consumes; mh={mem_gen,mem_slot} is re-resolved to the aperture
    // base by the W_DSA path at the overlay consult.  Buffer dtype
    // 6/7 resolve here; image 0-3 / texel 4-5 / dynamic 8-9 stay ok=0
    // (fail-closed) until their operand arms land.
    logic [5:0]          pdsc_n_q;     // operands stored (cap 32)
    logic [7:0]          pdsc_set_q  [32];
    logic [15:0]         pdsc_bind_q [32];
    logic [15:0]         pdsc_el_q   [32];
    logic [7:0]          pdsc_ty_q   [32];
    logic [31:0]         pdsc_mh_q   [32];
    logic [31:0]         pdsc_eb_q   [32];
    logic [31:0]         pdsc_es_q   [32];
    logic                pdsc_ok_q   [32];
    // resolve iteration + per-element working registers
    logic [5:0]          pd_ri_q;      // raw element index
    logic [63:0]         pd_buf_q;     // buffer handle u64
    logic [63:0]         pd_off_q;     // VkDescriptorBufferInfo.offset
    logic [63:0]         pd_rng_q;     // VkDescriptorBufferInfo.range
    logic [63:0]         pd_boff_q;    // buffer bind_offset
    logic [63:0]         pd_bsz_q;     // buffer size
    logic [15:0]         pd_mg_q;      // bound memory gen (bind_mgen)
    logic [15:0]         pd_ms_q;      // bound memory slot
    logic [31:0]         pd_rbd_q;     // element dstBinding
    logic [31:0]         pd_rel_q;     // element absolute index
    logic [7:0]          pd_rty_q;     // element dtype
    logic                pd_is_img_q;  // element is an image dtype (0..3)
    // §23 D-PUSH image arm operands: the 5-word VkDescriptorImageInfo
    // {sampler u64, imageView u64, imageLayout u32} staged per element,
    // then the resolved view/image/memory/sampler fields the record
    // pack consumes.  iw[] holds record words w2..w6 ([0]=w2 .. [4]=w6);
    // iw[0] bit8 (elok) stays 0 here and is patched with pd_ok_w at the
    // beat, matching the buffer {ok,ty} word.
    logic [63:0]         pd_smp_q;     // sampler handle u64 {w1,w0}
    logic [63:0]         pd_vwh_q;     // imageView handle u64 {w3,w2}
    logic [63:0]         pd_vw_q;      // image-view aux (see vnfront)
    logic [31:0]         pd_img_bo_q;  // image bind_offset low32
    logic [15:0]         pd_img_mg_q;  // bound memory gen (bind_mem[31:16])
    logic [15:0]         pd_img_ms_q;  // bound memory slot (bind_mem[15:0])
    logic [31:0]         pd_ilay_q;    // layer_bytes = state[18:0]<<6
    // mip-walk registers (mirror vnfront imw_*): cursor im, level count
    // in, capture target it (=view baseMip), running byte acc ia, image
    // base dims iw/ih + fmt, and the captured {off,w,h} at target.
    logic [4:0]          pd_im_q;
    logic [4:0]          pd_in_q;
    logic [4:0]          pd_it_q;
    logic [31:0]         pd_ia_q;
    logic [15:0]         pd_iw16_q;
    logic [15:0]         pd_ih16_q;
    logic [7:0]          pd_ifmt_q;
    logic [31:0]         pd_ioff_q;    // mip_offset (bytes before baseMip)
    logic [15:0]         pd_iwm_q;     // width  at baseMip
    logic [15:0]         pd_ihm_q;     // height at baseMip
    logic [31:0]         pd_iw_q [5];   // record words w2..w6 ([0]=w2)
    logic [3:0]          pinned_q;      // per-buffer pin success
    logic                lost_q;        // DEVICE_LOST on this submit
    logic [7:0]          outst_q;       // outstanding work items
    logic [7:0]          dsd_skip_q;    // dones owed to older works
    logic [15:0]         done_seq_q;
    logic [Fences-1:0]   fsig_q, flost_q;
    // §7b exception contract (2026-10-16): sticky per-context
    // execution-fault registers — {count, work_id[7:0], code, pc, wave}
    logic [FaultCtxs-1:0][63:0] fault_q;
    logic [WorkBudgetLog2-1:0]  wb_cnt_q;
    logic                dead_q;
    logic                devlost_q;
    logic [7:0]          devlost_ctx_q;
    wire                 wd_fire = (&wb_cnt_q) && outst_q != 8'h0 &&
                                   !dead_q;
    apu_cmdexec_state_t  snap_q;
    // §3a query-pool ops: pool LOOKUP -> result-extent write walk.
    // Slot layout (16 words): word[0] bit0 = availability, words[1:4]
    // hold up to four 32-bit counter deltas in spec-bit order (the
    // read path zero-extends each to the u64 result), rest reserved.
    // qry_op_q selects the op; BEGIN/END additionally ride a drain
    // (qry_drain_q) so the free-running qry_stat_i counters are
    // differenced over exactly the bracketing draw window.
    logic [2:0]          qry_op_q;      // 0 reset,1 ts,2 begin,3 end
    logic [31:0]         qry_pool_q;    // pool {gen,slot} handle
    logic [31:0]         qry_i_q;       // first / query index
    logic [31:0]         qry_n_q;       // reset count / begin flags
    logic [31:0]         qry_base_q;    // result extent word base
    logic [7:0]          qry_type_q;    // pool queryType (aux[7:0])
    logic [31:0]         qry_stats_q;   // statistics mask (aux[31:8])
    logic [31:0]         qry_cnt_q;     // queryCount (entry.size)
    logic [15:0]         qry_idx_q;     // slot walk index
    logic [3:0]          qry_wsub_q;    // word sub-index in slot
    logic [3:0]          qry_nc_q;      // counters in this pool's slot
    // open-query table: Begin snapshots qry_stat_i per {pool,index};
    // End differences it after the drain.  QRY_OPEN bounds concurrent
    // opens — overflow loses the submission like any profile bound.
    localparam int       QRY_OPEN = 8;
    logic [QRY_OPEN-1:0]        qry_ov_q;
    logic [QRY_OPEN-1:0][31:0]  qry_opool_q;
    logic [QRY_OPEN-1:0][15:0]  qry_oidx_q;
    logic [QRY_OPEN-1:0][127:0] qry_osnap_q;
    // post-drain query continuation
    logic                qry_drain_q;   // StDrain routes to qry_post_q
    logic [1:0]          qry_post_q;    // 0 begin-snap, 1 end-write
    logic [2:0]          qry_ti_q;      // chosen open-table index (0..QRY_OPEN-1)
    logic [31:0]         qry_bp_q;      // pending begin pool handle
    logic [15:0]         qry_bi_q;      // pending begin query index
    // slot-order counter deltas packed at End (post-drain) — 11 Vulkan
    // pipeline-statistics bits + occlusion/primitives-generated
    logic [11:0][31:0]   qry_cd_q;
    // Compute shader invocation counter (for pipelineStatistics bit 10)
    logic [31:0]         cs_inv_q;
    logic [QRY_OPEN-1:0][31:0] qry_cs_snap_q;
    // Free-running 64-bit monotonic timestamp counter (S-TS /
    // timestampPeriod=1ns @1GHz).  qry_ts_q captures it at the
    // timestamp-slot commit so the two StQryW counter words are a
    // stable lo/hi pair; vn_golden marks those reply words wild —
    // the value is real elapsed engine cycles, not a model constant.
    logic [63:0]         ts_cnt_q;
    logic [63:0]         qry_ts_q;
    // combinational open-table search for the pending {pool,index}:
    // open_hit = matching entry or QRY_OPEN; free_hit = first invalid
    logic [3:0]          qry_open_hit;
    logic [3:0]          qry_free_hit;
    // COPY_QUERY_POOL_RESULTS (ctype 131): dst VkBuffer handle plus
    // the u64 dstOffset/stride operand pair, the resolved aperture
    // base + effective capacity, and the per-query {READN fetch ->
    // word writes} walk.  Each record lands [counter results]
    // [availability][zero pad to stride]; every field is 4 or 8 bytes
    // so the write side emits aligned 4-byte aperture words only.
    logic [31:0]         cp_buf_q;     // dst VkBuffer handle
    logic [31:0]         cp_first_q;   // firstQuery
    logic [31:0]         cp_count_q;   // queryCount
    logic [31:0]         cp_flags_q;   // result flags (subset of 0x9)
    logic [63:0]         cp_dstoff_q;  // dstOffset into dstBuffer
    logic [63:0]         cp_stride_q;  // per-query stride (bytes)
    logic [15:0]         cp_ms_q;      // bound memory slot
    logic [15:0]         cp_mg_q;      // bound memory generation
    logic [63:0]         cp_bo_q;      // bind_offset into memory
    logic [63:0]         cp_bs_q;      // buffer size
    logic [63:0]         cp_dst_q;     // dst aperture byte base
    logic [31:0]         cp_cap_q;     // effective dst capacity
    logic [15:0]         cp_i_q;       // query walk index
    logic [3:0]          cp_nc_q;      // counters per record (<=4)
    logic [4:0]          cp_rb_q;      // READN beat cursor (0..nc)
    logic [3:0][31:0]    cp_cw_q;      // captured counter words
    logic                cp_av_q;      // captured availability
    logic [63:0]         cp_rbase_q;   // current record byte address
    logic [31:0]         cp_fw_q;      // output word cursor in stride
    logic [31:0]         cp_tw_q;      // stride>>2 words per query
    logic [31:0]         cp_rw_q;      // record data words (excl pad)
    // comb next-count for the COPY pool: one result per enabled
    // {0,1,2,7} mask bit in spec order (aux[31:8] bit k lives at
    // aux[8+k]); every other admitted pool type yields one result.
    // Read only inside the op==4 branch of StQryLkC where ot_cpl_i is
    // the live pool completion — a continuous assign keeps the
    // always_ff block free of automatic temporaries.
    wire  [3:0]          cp_ncv_w;
    // COPY dst-extent geometry, comb from the live buffer/memory
    // completion + staged operands — consumed only inside StCpMemCpl
    // where ot_cpl_i is the bound-memory entry
    logic [63:0]         cp_rem_m_w;    // memory extent past bind_offset
    logic [31:0]         cp_xs_w;       // effective dst capacity (min)
    logic [63:0]         cp_xb_w;       // aperture byte base + bind_offset
    logic [63:0]         cp_span_w;     // dstOffset+(count-1)*stride+record
    logic                cp_strd_big_w; // stride exceeds capacity, count>1
    // §23 D-PUSH stage 2: resolved buffer-descriptor operand fields,
    // computed unconditionally (consumed only in StPdMemCpl) — legality
    // mirrors vn_golden's buffer arm: DEVICE_MEMORY kind, bind-time gen
    // still live, backed aperture, off<=bsz, rng_eff<=bsz-off and
    // boff+off+rng_eff<=mem.size.  rng==VK_WHOLE_SIZE clamps to bsz-off.
    logic [63:0]         pd_bsz_w;     // buffer size (zero-ext)
    logic [63:0]         pd_boff_w;    // bind_offset (zero-ext low32)
    logic [63:0]         pd_rngeff_w;  // effective descriptor range
    logic                pd_leg_w;     // operand legality (model parity)
    logic [31:0]         pd_eb_w;      // bind_off + desc offset
    logic [31:0]         pd_es_w;      // esz = rng_eff low32
    logic [31:0]         pd_mh_w;      // {mem_gen,mem_slot} = bind_mem
    // COPY result-word formatting for the StCpWr aperture write —
    // computed in cp_fmt_comb so the issue always_comb stays a pure
    // request mux with no per-branch temporaries
    logic [63:0]         cp_wr_addr;
    logic [63:0]         cp_wr_wdata;
    logic [7:0]          cp_wr_wstrb;
    // query-op spare-operand violation: a nonzero imm[2:7] on a
    // non-COPY query record is a record-time resolve miss — the
    // submission is lost like a dead object (model rejects these)
    wire                 qspare_bad;
    // §7b/5a-ii + §12.3 F5: dispatch assembly state
    logic [2:0]          ds_slot_q;     // resolved module slot
    // G3b-ii: module-resolver operand ({handle, {chunk,words}} from
    // the pipeline's ObjPay block), resolved slot, fill-fault flag,
    // and subroutine returns; sm client request/completion holding
    logic [31:0]         ds_mh_q;       // compute module handle
    logic [31:0]         ds_mc_q;       // compute module {chunk,words}
    logic [31:0]         rs_hnd_q, rs_cw_q, rs_spec_q;
    logic [2:0]          rs_slot_q;
    logic                rs_fault_q;
    state_e              rs_ret_q;
    apu_sh_sm_op_e       sm_op_q;
    logic                sm_pin_q;
    logic [2:0]          sm_slot_q;
    logic [31:0]         sm_hnd_q;
    logic [15:0]         sm_chk_q, sm_nw_q;
    logic                sm_ok_q, sm_busy_q;
    logic [2:0]          sm_rslot_q;
    logic                sm_ordered_q;
    logic                sm_skip_coord_q;
    logic [7:0]          sm_flt_q;
    state_e              sm_ret_q, unp_ret_q;
    // pin bookkeeping: every issued work pushes the record's pin
    // bundle {bvalid,bslot,avalid,aslot}; a work_done pops the oldest
    // bundle into the pending-UNPIN ring, drained at FILL-BUSY backoff
    // and per buffer end so residency pins track true in-flight work
    localparam int unsigned PinQ = 16;  // ring depth caps the works in
                                        // flight per drain window —
                                        // issue stalls, never drops
    logic [7:0]          rec_pin_q;
    logic [15:0][7:0]    pinq_q;
    logic [4:0]          pinq_h_q, pinq_t_q;
    logic [4:0]          pinq_due_q;    // done-but-unpopped bundles
    logic [15:0][7:0]    unpq_q;
    logic [4:0]          unp_h_q, unp_t_q;
    logic                unp_ph_q;      // drain: a-slot done phase
    logic                unp_src_q;     // StUnpD drains rec_pin_q
    wire                 pinq_full = (pinq_t_q - pinq_h_q) == 5'(PinQ);
    wire                 unpq_full = (unp_t_q - unp_h_q) == 5'(PinQ);
    // generic pipeline-block ObjPay read (module {handle,park} words)
    logic [31:0]         pbr_addr_q;
    logic [31:0]         pbr_data_q;
    state_e              pbr_ret_q;
    logic [31:0]         gp_mh_q [2];   // draw stage module handles
    logic [31:0]         gp_mc_q [2];   // draw stage {chunk,words}
    logic [2:0]          ds_set_q;      // set index 0..7 (Vulkan 1.4)
    logic [15:0]         ds_pl_q;       // pipeline-layout slot
    logic [15:0]         ds_plg_q;      // pipeline-layout generation
    logic [31:0]         ds_plpay_q;    // pipeline-layout pay base
    logic [15:0]         ds_plw_q;      // pipeline-layout pay words
    logic [63:0]         ds_slid_q;     // setLayout client id
    logic [31:0]         ds_slo_q;      // setLayout objectpay base
    logic [15:0]         ds_slw_q;      // setLayout payload words
    logic [31:0]         ds_slh_q;      // setLayout handle {gen,slot}
    // §12.3 F5-d: content-hash compatibility — the pipeline layout's
    // DSL carries its FNV-1a row hash in state[31:0]; the bound set's
    // DSL (aux[63:32] {gen,slot}) is READSLOT'd and must hash equal
    logic [31:0]         ds_slhash_q;   // pipeline DSL content hash
    logic [15:0]         ds_sdsl_q;     // set's DSL slot
    logic [15:0]         ds_sdg_q;      // set's DSL generation
    logic [31:0]         ds_pool_q;     // bound set's pool handle
    logic [15:0]         ds_epoch_q;    // bound set's pool epoch
    apu_sh_desc_t        desc_q;        // F5 sideband being assembled
    logic [2047:0]       push_sh_q;     // 64-word push shadow (256 B)
    logic [6:0]          push_max_q;    // highest written word + 1
    // bind-descriptor-set arena walk cursor
    logic                pay_bind_q;
    // §12.3 C/5a: Xfer assembly — operand cursor and resolved extents
    logic [1:0]          xf_opnd_q;     // operand walk cursor (0/1)
    logic [15:0]         xf_ms_q;       // bound memory slot
    logic [15:0]         xf_mg_q;       // §12.3 3d-d: bound memory gen
    logic [63:0]         xf_bo_q;       // resource bind_offset
    logic [63:0]         xf_bs_q;       // resource bound size
    logic [31:0]         xf_src_base_q, xf_src_size_q;
    logic [31:0]         xf_dst_base_q, xf_dst_size_q;
    apu_xfer_img_t       xf_img0_q, xf_img1_q;
    // G1c: graphics executor state — the raster gets these via rd_o,
    // not the work snapshot (the work record stays compute-shaped)
    logic [15:0][31:0]   vb_hnd_q;        // bound vb {gen,slot}
    logic [15:0][31:0]   vb_off_q;        // vkCmdBindVertexBuffers offset
    logic [31:0]         ib_hnd_q;
    logic [31:0]         ib_off_q;
    logic [1:0]          ib_type_q;       // 1 UINT16, 2 UINT32
    logic [5:0][31:0]    vp_q;            // viewport f32 words
    logic [3:0][31:0]    sc_q;            // scissor {x,y,w,h}
    // G2a: per-attachment clear values — flat 4-word VkClearValue per
    // attachment index (10 slots = 8 colour + depth + stencil, indexed
    // by the render pass's attachment index, not the subpass position)
    logic [39:0][31:0]   clearv_q;
    apu_xfer_img_t [9:0] att_img_q;       // resolved image per att idx
    logic [9:0][1:0]     att_ld_q;        // per-attachment loadOp
    apu_xfer_img_t [7:0] ca_q;            // subpass color attachments
    logic [7:0]          ca_valid_q;
    apu_xfer_img_t       da_q;            // subpass depth attachment
    logic                da_valid_q;
    logic [3:0][31:0]    bconst_q;        // vkCmdSetBlendConstants f32
    apu_rast_draw_t      rd_q;            // draw sideband in assembly
    // G1c: Xfer operand resolver modes — 0 record operand (xfer), 1 vb
    // binding dr_bq, 2 index buffer, 3 attachment image (READSLOT)
    logic [1:0]          xf_for_q;
    logic [31:0]         xf_xoff_q;       // operand extra offset
    logic [4:0]          dr_bq;           // vb binding resolve cursor
    logic [15:0]         dr_vbmask_q;     // valid binding bits (pipe w1..16)
    logic [7:0]          dr_pi_q;         // pipeline ObjPay read cursor (0..239)
    // multi-viewport/scissor ObjPay fetch state: w71 carries the static
    // element counts; dr_vpv_q/dr_vps_q walk the w80..175 viewport array
    // (16 viewports x 6 fields) without a combinational /6 %6
    logic [4:0]          dr_vp_sta_n_q, dr_sc_sta_n_q;
    logic [3:0]          dr_vpv_q;
    logic [2:0]          dr_vps_q;
    logic                dr_bcdyn_q;      // w25: BLEND_CONSTANTS dynamic
    logic [23:0]         dr_dynmask_q;    // w61: Vulkan 1.0/1.3/1.4 dynamic mask
    // Vulkan 1.0/1.3/1.4 command-buffer dynamic state shadows
    logic [1:0]          dyn_cull_q;
    logic                dyn_ff_q;
    logic [7:0]          dyn_top_q;
    logic                dyn_dte_q, dyn_dwr_q, dyn_dbn_q, dyn_sten_q;
    logic [2:0]          dyn_dcmp_q;
    logic                dyn_rsd_q, dyn_dbe_q, dyn_re_q;
    logic [31:0]         dyn_dbc_q, dyn_dbk_q, dyn_dbs_q;
    logic [31:0]         dyn_dbmin_q, dyn_dbmax_q;
    logic [7:0]          dyn_sfm_q, dyn_sfw_q, dyn_sfr_q;
    logic [7:0]          dyn_sbm_q, dyn_sbw_q, dyn_sbr_q;
    logic [2:0]          dyn_sff_q, dyn_sfp_q, dyn_sfd_q, dyn_sfc_q;
    logic [2:0]          dyn_sbf_q, dyn_sbp_q, dyn_sbd_q, dyn_sbc_q;
    logic [7:0]          dyn_stip_fac_q;
    logic [15:0]         dyn_stip_pat_q;
    logic [31:0]         dyn_lw_q;        // vkCmdSetLineWidth f32 (default 1.0f)
    // Multi-viewport & multi-scissor shadow arrays (up to 16 viewports)
    logic [15:0][5:0][31:0] vp_arr_q;
    logic [15:0][3:0][31:0] sc_arr_q;
    logic [3:0]             vp_cnt_q;
    logic [3:0]             pay_vp_idx_q;
    logic [2:0]             pay_vp_sub_q;
    logic [15:0][15:0]   dyn_vb_stride_q;
    logic [15:0]         dyn_vb_stride_v_q;
    logic [31:0]         view_mask_q;     // multiview active viewMask
    logic [15:0]         view_cur_q;      // current view index
    logic [15:0]         draw_idx_q;      // current draw index
    logic                dyn_rend_q;      // active dynamic rendering pass
    logic [7:0][3:0]     loc_map_q;       // 1.4 local-read attachment location map
    // w25[17:16] static-state flags + w34..43 baked viewport/scissor:
    // when set they override the streamed SetViewport/SetScissor
    // shadows at the end of the ObjPay walk
    logic                dr_vpsta_q, dr_scsta_q;
    logic [5:0][31:0]    dr_vp_q;
    logic [3:0][31:0]    dr_sc_q;
    logic [31:0]         rd_gpay_q;       // pipeline ObjPay base (aux[31:16])
    logic [31:0]         brp_rpay_q;      // render-pass ObjPay base
    logic [15:0]         brp_rpw_q;       // render-pass ObjPay word count
    logic [31:0]         brp_fpay_q;      // framebuffer ObjPay base
    logic [5:0]          brp_pi_q;        // rp ObjPay word cursor
    logic [2:0]          brp_ph_q;        // rp parse phase
    logic [3:0]          brp_att_q;       // attachmentCount (1..10)
    logic [2:0]          brp_nsp_q;       // subpassCount (1..4)
    logic [1:0]          brp_sp_q;        // subpass parse cursor
    logic [3:0]          brp_ak_q;        // attachment resolve/clear idx
    logic [1:0]          brp_ai_q;        // per-attachment word cursor
    logic [2:0]          brp_cj_q;        // subpass color-ref cursor (0..7)
    // bounded multi-subpass table: per-subpass {colorAttachmentCount,
    // colour refs, depth ref}; the active subpass's row is snapshotted
    // into ca_q/da_q at BeginRenderPass and re-snapshotted on
    // vkCmdNextSubpass.  S>1 payloads are depth-free (an extra depth
    // word per subpass would be ambiguous with the next block's
    // colorAttachmentCount), so sp_dref_q stays 4'hF for i>0.
    logic [3:0][3:0]     sp_ncl_q;        // per-subpass colorAttachmentCount (0..8)
    logic [3:0][7:0][3:0] sp_cref_q;      // per-subpass colour refs (8 locs)
    logic [3:0][3:0]     sp_dref_q;       // per-subpass depth ref (F=none)
    logic [63:0]         brp_viewid_q;    // framebuffer view id in flight
    logic [15:0]         brp_islot_q;     // view's image slot
    // pay-walk selector (exactly one): push merge, bind-sets stream,
    // vb bind stream, viewport, scissor, BeginRP clear values,
    // blend constants, BindIndexBuffer's u64 offset
    logic                pay_vb_q, pay_vp_q, pay_sc_q, pay_clr_q,
                         pay_ib_q, pay_bc_q, clr_ok_q;
    state_e              pay_ret_q;       // post-walk continuation

    // XFER-class record types, assembled through the StXf* states
    wire work_is_xfer = apu_cmdexec_is_xfer(rec_q.ctype);
    // operand handles pack the non-commandBuffer lookup slots
    // sequentially: {srcBuffer,dstImage}, {srcImage,dstBuffer},
    // {srcImage,dstImage}, {image} — operand n rides handle[n].
    wire [1:0] xf_hsel = xf_opnd_q;
    wire xf_i2i_rec = rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_2_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_2_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BLIT_IMAGE_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BLIT_IMAGE_2_EXT);
    wire xf_dsclr_rec =
        rec_q.ctype ==
        32'(APU_VN_TYPE_VK_CMD_CLEAR_DEPTH_STENCIL_IMAGE_EXT);
    wire xf_op_img =
        xf_for_q == 2'd3 ||
        (xf_for_q == 2'd0 &&
         ((rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_CLEAR_COLOR_IMAGE_EXT)) ||
          xf_dsclr_rec ||
          xf_i2i_rec ||
          ((rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT) ||
            rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT))
           && xf_opnd_q == 2'd1) ||
          ((rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_EXT) ||
            rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_2_EXT))
           && xf_opnd_q == 2'd0)));
    // image-desc slot: I2I's second operand lands in img1
    wire xf_img_sel = xf_i2i_rec && xf_opnd_q == 2'd1;
    // two-operand records revisit the walk once (record mode only)
    wire xf_two_ops = xf_for_q == 2'd0 && (
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_EXT) ||
                      rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_2_EXT) ||
                      xf_i2i_rec);

    // ---- record classification --------------------------------------
    function automatic apu_cmdexec_cls_e rec_cls(logic [31:0] t);
      case (t)
        APU_VN_TYPE_VK_CMD_BIND_PIPELINE_EXT,
        APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT,
        APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_2_EXT,
        APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_EXT,
        APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_2_EXT,
        APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_EXT,
        APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_2_EXT,
        APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_EXT,
        APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_2_EXT,
        APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_EXT,
        APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_2_EXT,
        APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT,
        APU_VN_TYPE_VK_CMD_SET_VIEWPORT_WITH_COUNT_EXT,
        APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT,
        APU_VN_TYPE_VK_CMD_SET_SCISSOR_WITH_COUNT_EXT,
        APU_VN_TYPE_VK_CMD_SET_BLEND_CONSTANTS_EXT,
        APU_VN_TYPE_VK_CMD_SET_LINE_WIDTH_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_BIAS_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_BOUNDS_EXT,
        APU_VN_TYPE_VK_CMD_SET_STENCIL_COMPARE_MASK_EXT,
        APU_VN_TYPE_VK_CMD_SET_STENCIL_WRITE_MASK_EXT,
        APU_VN_TYPE_VK_CMD_SET_STENCIL_REFERENCE_EXT,
        APU_VN_TYPE_VK_CMD_SET_CULL_MODE_EXT,
        APU_VN_TYPE_VK_CMD_SET_FRONT_FACE_EXT,
        APU_VN_TYPE_VK_CMD_SET_PRIMITIVE_TOPOLOGY_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_TEST_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_WRITE_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_COMPARE_OP_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_BOUNDS_TEST_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_STENCIL_TEST_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_STENCIL_OP_EXT,
        APU_VN_TYPE_VK_CMD_SET_RASTERIZER_DISCARD_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEPTH_BIAS_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_PRIMITIVE_RESTART_ENABLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_LINE_STIPPLE_EXT,
        APU_VN_TYPE_VK_CMD_SET_DEVICE_MASK_EXT,
        APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_EXT,
        APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_2_EXT,
        APU_VN_TYPE_VK_CMD_NEXT_SUBPASS_EXT,
        APU_VN_TYPE_VK_CMD_NEXT_SUBPASS_2_EXT,
        APU_VN_TYPE_VK_CMD_END_RENDER_PASS_EXT,
        APU_VN_TYPE_VK_CMD_END_RENDER_PASS_2_EXT,
        APU_VN_TYPE_VK_CMD_BEGIN_RENDERING_EXT,
        APU_VN_TYPE_VK_CMD_END_RENDERING_EXT,
        APU_VN_TYPE_VK_CMD_SET_RENDERING_ATTACHMENT_LOCATIONS_EXT,
        APU_VN_TYPE_VK_CMD_SET_RENDERING_INPUT_ATTACHMENT_INDICES_EXT,
        APU_VN_TYPE_VK_CMD_RESET_QUERY_POOL_EXT,
        APU_VN_TYPE_VK_CMD_BEGIN_QUERY_EXT,
        APU_VN_TYPE_VK_CMD_END_QUERY_EXT,
        APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_EXT,
        APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_2_EXT,
        APU_VN_TYPE_VK_CMD_BEGIN_QUERY_INDEXED_EXT_EXT,
        APU_VN_TYPE_VK_CMD_END_QUERY_INDEXED_EXT_EXT,
        APU_VN_TYPE_VK_CMD_COPY_QUERY_POOL_RESULTS_EXT:
          return APU_CMDEXEC_CLS_STATE;
        APU_VN_TYPE_VK_CMD_PIPELINE_BARRIER_EXT,
        APU_VN_TYPE_VK_CMD_PIPELINE_BARRIER_2_EXT,
        // §5a G3b-iii + sync2: event records ride the drain
        APU_VN_TYPE_VK_CMD_SET_EVENT_EXT,
        APU_VN_TYPE_VK_CMD_SET_EVENT_2_EXT,
        APU_VN_TYPE_VK_CMD_RESET_EVENT_EXT,
        APU_VN_TYPE_VK_CMD_RESET_EVENT_2_EXT,
        APU_VN_TYPE_VK_CMD_WAIT_EVENTS_EXT,
        APU_VN_TYPE_VK_CMD_WAIT_EVENTS_2_EXT:
          return APU_CMDEXEC_CLS_BARRIER;
        APU_VN_TYPE_VK_CMD_DRAW_EXT,
        APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT,
        APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT,
        APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT,
        APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT,
        APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT,
        APU_VN_TYPE_VK_CMD_DISPATCH_EXT,
        APU_VN_TYPE_VK_CMD_DISPATCH_INDIRECT_EXT,
        APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT,
        APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT,
        APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT,
        APU_VN_TYPE_VK_CMD_COPY_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_COPY_IMAGE_2_EXT,
        APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT,
        APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_EXT,
        APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_2_EXT,
        APU_VN_TYPE_VK_CMD_BLIT_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_BLIT_IMAGE_2_EXT,
        APU_VN_TYPE_VK_CMD_FILL_BUFFER_EXT,
        APU_VN_TYPE_VK_CMD_UPDATE_BUFFER_EXT,
        APU_VN_TYPE_VK_CMD_CLEAR_COLOR_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_CLEAR_DEPTH_STENCIL_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT,
        APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_EXT,
        APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_2_EXT,
        APU_VN_TYPE_VK_CMD_EXECUTE_COMMANDS_EXT:
          return APU_CMDEXEC_CLS_WORK;
        default: return APU_CMDEXEC_CLS_NOP;
      endcase
    endfunction

    // ---- port steering -----------------------------------------------
    assign submit_ready_o = fifo_n_q != 3'(Fifo);
    assign busy_o         = state_q != StIdle || fifo_n_q != 3'd0 ||
                            outst_q != 8'd0;
    // §12.3 3d-d: "nothing in flight" for the relocation drain — the
    // FIFO may hold a queued submission hold_i is blocking, so it is
    // deliberately not consulted here
    assign idle_o         = state_q == StIdle && outst_q == 8'd0;
    assign done_seq_o     = done_seq_q;
    assign fence_signaled_o = fsig_q;
    assign fence_lost_o   = flost_q;
    assign devlost_valid_o = devlost_q;
    assign devlost_ctx_o   = devlost_ctx_q;
    assign dead_o         = dead_q;
    assign cr_cpl_ready_o = 1'b1;
    assign ot_cpl_ready_o = 1'b1;
    assign op_cpl_ready_o = 1'b1;
    assign disp_slot_o    = ds_slot_q;
    // §12.3 C/5a: assembled Xfer descriptor — valid with work_o for
    // XFER-class records (the engine replays the U64 operands out of
    // the record's payload arena at pay_base = imm[7])
    assign xf_o = '{op: (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT) ||
                         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT))
                        ? APU_XFER_OP_COPY :
                    rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_FILL_BUFFER_EXT)
                        ? APU_XFER_OP_FILL :
                    rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_UPDATE_BUFFER_EXT)
                        ? APU_XFER_OP_UPDATE :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT))
                        ? APU_XFER_OP_B2I :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_2_EXT))
                        ? APU_XFER_OP_I2B :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_IMAGE_2_EXT))
                        ? APU_XFER_OP_I2I :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_2_EXT))
                        ? APU_XFER_OP_RESOLVE :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BLIT_IMAGE_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BLIT_IMAGE_2_EXT))
                        ? APU_XFER_OP_BLIT : APU_XFER_OP_CLEARI,
                   pay_base: rec_q.imm[7],
                   regions:  xf_dsclr_rec
                             ? rec_q.imm[3][15:0]
                             : xf_i2i_rec
                               ? rec_q.imm[2][15:0]
                               : (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT) ||
                                  rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT) ||
                                  rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_FILL_BUFFER_EXT) ||
                                  rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_UPDATE_BUFFER_EXT))
                                 ? rec_q.imm[0][15:0] : rec_q.imm[1][15:0],
                   // depth-stencil clear carries its value in rec.imm:
                   // depth=imm[1], stencil=imm[2], and dst_size[0]=1
                   // flags the CLEARI depth path (colour clears pass 0)
                   src_base: xf_dsclr_rec ? rec_q.imm[1] : xf_src_base_q,
                   src_size: xf_dsclr_rec ? rec_q.imm[2] : xf_src_size_q,
                   dst_base: xf_dst_base_q,
                   dst_size: xf_dsclr_rec ? 32'd1
                            : rec_q.ctype ==
                              32'(APU_VN_TYPE_VK_CMD_CLEAR_COLOR_IMAGE_EXT)
                              ? 32'd0 : xf_dst_size_q,
                   img0: xf_img0_q, img1: xf_img1_q};
    assign desc_o         = desc_q;
    assign push_n_o       = push_max_q;
    assign push_o         = push_sh_q;
    // G1c: assembled raster draw sideband — rd_q is assembled during
    // the BeginRP / Draw resolve chains and is valid with work_o
    assign rd_o           = rd_q;
    wire rec_is_draw =
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT) ||
        // §5a G3b-iii + Vulkan 1.2 drawIndirectCount
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT);
    // Count variants carry maxDrawCount in imm[0] and read the real
    // draw count from countBuffer[countBufferOffset] (handle[1]) —
    // clamped to maxDrawCount before the loop arms.
    wire rec_is_cnt_draw =
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT);
    // multi-draw-indirect loop eligibility: every indirect draw ctype
    // loops once its draw count is known (imm[0] for non-Count, the
    // clamped countBuffer word for Count).  Re-checked at StDsDone so a
    // stale ind_loop_q left by a mid-assembly abort can never divert a
    // different record.
    wire rec_is_ind_draw =
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT) ||
        rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT) ||
        rec_is_cnt_draw;
    // fetched indirect-command word w (the operand can start on the
    // second half of an aligned aperture beat).  The word arriving on
    // this cycle's response beat must read through — the ind_w_q
    // writes are nonblocking, so without the bypass the operand's
    // trailing word would read one fetch stale (last-beat race: a
    // DispatchIndirect operand issued gz=0 -> silent zero-dimension
    // retire).
    function automatic logic [31:0] f_iw(input logic [2:0] w);
      automatic logic [2:0] iw = w + {2'b0, ind_base_q[2]};
      if (iw == {ind_i_q, 1'b0}) return mp_rsp_i.rdata[31:0];
      if (iw == {ind_i_q, 1'b1}) return mp_rsp_i.rdata[63:32];
      return ind_w_q[iw];
    endfunction

    // §23 D-PUSH image arm: per-mip geometry helpers, mirrored from
    // vnfront's StImgMip walk so a pushed image descriptor resolves to
    // the same record a bound one produces.  f_mdim = max(1, d>>m);
    // f_mpitch = 64B-aligned row pitch at mip m; f_mul10_32 = shift-add
    // layer multiply (no multiplier, mirrors vnfront).
    function automatic logic [15:0] f_mdim(input logic [15:0] d,
                                           input logic [4:0]  m);
      logic [15:0] s;
      s = d >> m;
      return s == 16'h0 ? 16'd1 : s;
    endfunction
    function automatic logic [31:0] f_mpitch(input logic [15:0] w,
                                             input logic [7:0]  fmt,
                                             input logic [4:0]  m);
      logic [15:0] dw;
      logic [31:0] rb;
      dw = f_mdim(w, m);
      unique case (APU_VN_IMG_BPP[fmt[5:0]])
        8'd1:    rb = {16'h0, dw};
        8'd2:    rb = {15'h0, dw, 1'b0};
        8'd4:    rb = {14'h0, dw, 2'b0};
        8'd8:    rb = {13'h0, dw, 3'b0};
        8'd16:   rb = {12'h0, dw, 4'b0};
        default: rb = {14'h0, dw, 2'b0};
      endcase
      return (rb + 32'd63) & ~32'd63;
    endfunction
    function automatic logic [31:0] f_mul12_32(input logic [31:0] a,
                                               input logic [11:0] b);
      logic [31:0] p0, p1, p2, p3, p4, p5;
      p0 = (b[0] ? a             : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
      p1 = (b[2] ? {a[29:0], 2'b0} : 32'h0) + (b[3] ? {a[28:0], 3'b0} : 32'h0);
      p2 = (b[4] ? {a[27:0], 4'b0} : 32'h0) + (b[5] ? {a[26:0], 5'b0} : 32'h0);
      p3 = (b[6] ? {a[25:0], 6'b0} : 32'h0) + (b[7] ? {a[24:0], 7'b0} : 32'h0);
      p4 = (b[8] ? {a[23:0], 8'b0} : 32'h0) + (b[9] ? {a[22:0], 9'b0} : 32'h0);
      p5 = (b[10]? {a[21:0], 10'b0}: 32'h0) + (b[11]? {a[20:0], 11'b0}: 32'h0);
      return (((p0 + p1) + (p2 + p3)) + p4) + p5;
    endfunction

    // §3a open-query table search — evaluated on the pending pool
    // handle + query index captured at record dispatch
    always_comb begin
      qry_open_hit = 4'(QRY_OPEN);
      qry_free_hit = 4'(QRY_OPEN);
      for (int k = 0; k < QRY_OPEN; k++) begin
        if (qry_ov_q[k] && qry_opool_q[k] == qry_pool_q &&
            qry_oidx_q[k] == qry_i_q[15:0])
          qry_open_hit = 4'(k);
        if (!qry_ov_q[k] && qry_free_hit == 4'(QRY_OPEN))
          qry_free_hit = 4'(k);
      end
    end

    assign cp_ncv_w = (ot_cpl_q.entry.aux[7:0] == 8'd1)
        ? 4'(ot_cpl_q.entry.aux[8]) +
          4'(ot_cpl_q.entry.aux[9]) +
          4'(ot_cpl_q.entry.aux[10]) +
          4'(ot_cpl_q.entry.aux[15])
        : 4'd1;

    // query-op spare operands: RESET/WRITE_TS(+2)/BEGIN(+INDEXED)/
    // END(+INDEXED) keep imm[0],[1] live and must leave imm[2:7] at
    // zero — imm is a packed [7:0][31:0] so the spare words are
    // OR-ed element-wise (a bare imm[7:2] range select does not
    // reduce the intended words under Verilator)
    assign qspare_bad =
        (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESET_QUERY_POOL_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_2_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BEGIN_QUERY_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_BEGIN_QUERY_INDEXED_EXT_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_END_QUERY_EXT) ||
         rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_END_QUERY_INDEXED_EXT_EXT)) &&
        (|{rec_q.imm[7], rec_q.imm[6], rec_q.imm[5],
           rec_q.imm[4], rec_q.imm[3], rec_q.imm[2]}) != 1'b0;

    // dst-extent geometry for StCpMemCpl — unconditional assigns keep
    // the always_ff block free of automatic temporaries; the values
    // are only consumed while ot_cpl_i holds the bound-memory entry
    // 1-stage protocol-transparent input pipes for op_cpl & ot_cpl (ready_o = 1'b1!)
    logic                op_cpl_va_q, op_cpl_vb_q, op_cpl_bad_q;
    apu_objpay_cpl_t     op_cpl_q;
    logic                ot_cpl_va_q, ot_cpl_vb_q, ot_cpl_bad_q;
    apu_objtab_cpl_t     ot_cpl_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        op_cpl_va_q  <= 1'b0; op_cpl_vb_q  <= 1'b0; op_cpl_bad_q <= 1'b0;
        op_cpl_q     <= '0;
        ot_cpl_va_q  <= 1'b0; ot_cpl_vb_q  <= 1'b0; ot_cpl_bad_q <= 1'b0;
        ot_cpl_q     <= '0;
      end else begin
        op_cpl_va_q  <= op_cpl_valid_i;
        op_cpl_vb_q  <= op_cpl_valid_i;
        op_cpl_bad_q <= (op_cpl_i.status != APU_OBJPAY_OK);
        op_cpl_q     <= op_cpl_i;
        ot_cpl_va_q  <= ot_cpl_valid_i;
        ot_cpl_vb_q  <= ot_cpl_valid_i;
        ot_cpl_bad_q <= (ot_cpl_i.status != APU_OBJTAB_OK);
        ot_cpl_q     <= ot_cpl_i;
      end
    end

    // Staged request/calc flops for StDrPayReq / StCpWrReq / StCpMemGo / StXfMemGo / VB
    logic [31:0]         dr_op_addr_q, dr_op_words_q, pd_cpl_q, cp_xs_q, xf_ind_cnt_m1_q, pd_last_w_q, ind_dr_q, ind_dr_m1_q;
    logic                ind_dr_z_q, ind_dr_gt1_q;
    logic [32:0]         xf_xsub33_q;
    logic [2:0]          xf_ind_nb0_q, ind_cnt_nb_q, pd_st_m1_q;
    logic [3:0]          pd_raw_go_q;
    logic [2:0]          pd_raw_slot_q;
    logic                pd_ew_clr_q, pd_ew_we_q, pd_el_last_q, pd_wr_last_q;
    logic [2:0]          pd_ew_idx_q;
    logic [31:0]         pd_ew_wdata_q;
    logic [31:0]         pd_el_abs_q;
    for (genvar ge = 0; ge < 6; ge++) begin : g_pd_ew
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni || pd_ew_clr_q) pd_ew_q[ge] <= '0;
        else if (pd_ew_we_q && (pd_ew_idx_q == 3'(ge))) pd_ew_q[ge] <= pd_ew_wdata_q;
      end
    end
    for (genvar gp = 0; gp < 32; gp++) begin : g_pd_raw_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          pd_raw_bind_q[gp] <= '0; pd_raw_el_q[gp] <= '0; pd_raw_ty_q[gp] <= '0;
          pd_raw_w0_q[gp]   <= '0; pd_raw_w1_q[gp] <= '0; pd_raw_w2_q[gp] <= '0;
          pd_raw_w3_q[gp]   <= '0; pd_raw_w4_q[gp] <= '0; pd_raw_w5_q[gp] <= '0;
        end else if (pd_raw_go_q[gp/8] && (pd_raw_slot_q == 3'(gp % 8))) begin
          pd_raw_bind_q[gp] <= {16'h0, pd_bind_q};
          pd_raw_el_q[gp]   <= pd_el_abs_q;
          pd_raw_ty_q[gp]   <= {24'h0, pd_type_q};
          pd_raw_w0_q[gp]   <= pd_ew_q[0];
          pd_raw_w1_q[gp]   <= pd_ew_q[1];
          pd_raw_w2_q[gp]   <= pd_ew_q[2];
          pd_raw_w3_q[gp]   <= pd_ew_q[3];
          pd_raw_w4_q[gp]   <= pd_ew_q[4];
          pd_raw_w5_q[gp]   <= pd_ew_q[5];
        end
      end
    end
    logic [15:0]         pd_cwm_q, pd_chm_q, qry_end_idx_q;
    logic [63:0]         cp_wr_addr_q, cp_waddr_q, cp_rem_m_q, cp_rem_d_q, cp_xb_q, cp_span_lo_q, cp_span_hi_q;
    logic [63:0]         cp_wr_wdata_q;
    logic [7:0]          cp_wr_wstrb_q;
    logic                cp_mem_bad_q, cp_mem_err_q, xf_mem_bad_q, xf_buf_bad_q, xf_is_src_q, xf_ind0_bad_q, xf_ind1_bad_q;
    logic                ds_lay_bad_q, pd_is_tgt_q, pd_is_done_q, ind_step_bad_q;
    logic                vb_clr_q, vb_hnd_we_q, vb_off_we_q;
    logic                qlk_bad_q, qlk_cp_ovf_q, qlk_op0_bad_q, qlk_op2_bad_q, qlk_op3_bad_q, qlk_op4_bad_q;
    logic [31:0]         xf_xb_q, xf_xs_q, xf_xrem_q, vb_wdata_q;
    logic [4:0]          pay_vb_slot_q;
    for (genvar gv = 0; gv < 16; gv++) begin : g_vb_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          vb_hnd_q[gv] <= '0;
          vb_off_q[gv] <= '0;
        end else if (vb_clr_q) begin
          vb_hnd_q[gv] <= '0;
          vb_off_q[gv] <= '0;
        end else begin
          if (vb_hnd_we_q && (pay_vb_slot_q == 5'(gv))) vb_hnd_q[gv] <= vb_wdata_q;
          if (vb_off_we_q && (pay_vb_slot_q == 5'(gv))) vb_off_q[gv] <= vb_wdata_q;
        end
      end
    end

    // 12x32 shift-add helper for (cp_count_q - 1) * cp_stride_q[31:0] (cp_count_q <= 4096!)
    wire [11:0] cp_cnt_m1_w = (cp_count_q <= 32'd1) ? 12'd0 : 12'(cp_count_q[12:0] - 13'd1);
    wire [43:0] cp_strd44_w = {12'h0, cp_stride_q[31:0]};
    wire [43:0] cp_prod_a_w =
        (cp_cnt_m1_w[0] ? cp_strd44_w        : 44'h0) +
        (cp_cnt_m1_w[1] ? (cp_strd44_w << 1) : 44'h0) +
        (cp_cnt_m1_w[2] ? (cp_strd44_w << 2) : 44'h0) +
        (cp_cnt_m1_w[3] ? (cp_strd44_w << 3) : 44'h0) +
        (cp_cnt_m1_w[4] ? (cp_strd44_w << 4) : 44'h0) +
        (cp_cnt_m1_w[5] ? (cp_strd44_w << 5) : 44'h0);
    wire [43:0] cp_prod_b_w =
        (cp_cnt_m1_w[6]  ? (cp_strd44_w << 6)  : 44'h0) +
        (cp_cnt_m1_w[7]  ? (cp_strd44_w << 7)  : 44'h0) +
        (cp_cnt_m1_w[8]  ? (cp_strd44_w << 8)  : 44'h0) +
        (cp_cnt_m1_w[9]  ? (cp_strd44_w << 9)  : 44'h0) +
        (cp_cnt_m1_w[10] ? (cp_strd44_w << 10) : 44'h0) +
        (cp_cnt_m1_w[11] ? (cp_strd44_w << 11) : 44'h0);
    always_comb begin
      cp_rem_m_w    = cp_rem_m_q;
      cp_xs_w       = (cp_bs_q[31:0] < cp_rem_m_q[31:0])
                      ? cp_bs_q[31:0] : cp_rem_m_q[31:0];
      cp_xb_w       = cp_xb_q;
      cp_span_w     = (cp_span_lo_q + cp_span_hi_q) + ({32'h0, cp_rw_q} << 2);
      cp_strd_big_w = (cp_count_q > 32'd1) &&
                      (cp_stride_q > {32'h0, cp_xs_q});
    end

    // COPY result-word formatting for the StCpWr aperture write:
    // counters occupy fields 0..nc-1, availability field nc, then zero
    // pad to the stride.  64-bit fields emit the low word then a zero
    // high word; byte strobes/wdata are pre-positioned for the 8-byte
    // beat on addr[2] exactly like the vqwalk publish writes.  The
    // temporaries are assigned unconditionally so no latch is inferred.
    always_comb begin
      automatic logic [31:0] f_idx =
          cp_flags_q[0] ? cp_fw_q[31:1] : cp_fw_q;
      automatic logic        is_data = cp_fw_q < cp_rw_q;
      automatic logic        is_av   = is_data &&
          (f_idx == {28'h0, cp_nc_q});
      automatic logic [31:0] fval = is_av ? {31'h0, cp_av_q}
          : (cp_av_q ? cp_cw_q[f_idx[1:0]] : 32'h0);
      automatic logic        w_lo = !(cp_flags_q[0] && cp_fw_q[0]);
      automatic logic [31:0] wv = (is_data && w_lo) ? fval : 32'h0;
      cp_wr_addr  = cp_waddr_q;
      cp_wr_wdata = cp_waddr_q[2] ? {wv, 32'h0} : {32'h0, wv};
      cp_wr_wstrb = cp_waddr_q[2] ? 8'hF0 : 8'h0F;
    end

    // §23 D-PUSH stage 2: buffer-descriptor operand geometry.  Unconditional
    // (like cp_*_w) — only registered while StPdMemCpl holds the bound
    // memory entry in ot_cpl_q.  No automatic temporaries leak into
    // always_ff; every net is a module-level wire.
    // Tree 5 #2: bounded 34-bit push-descriptor buffer range check (eliminates
    // three chained 64-bit subtract/add/compare operators on pd_leg_w!)
    wire pd_whole_w  = (pd_rng_q == 64'hFFFF_FFFF_FFFF_FFFF);
    wire pd_off_hi_w = |pd_off_q[63:32];
    wire pd_rng_hi_w = (!pd_whole_w) && (|pd_rng_q[63:32]);
    wire [32:0] pd_rem33_w = {1'b0, pd_bsz_q[31:0]} - {1'b0, pd_off_q[31:0]};
    wire [33:0] pd_end34_w = pd_whole_w
                           ? ({2'b0, pd_boff_q[31:0]} + {2'b0, pd_bsz_q[31:0]})
                           : ({2'b0, pd_boff_q[31:0]} + {2'b0, pd_off_q[31:0]} + {2'b0, pd_rng_q[31:0]});
    always_comb begin
      pd_bsz_w    = {32'h0, pd_bsz_q[31:0]};
      pd_boff_w   = {32'h0, pd_boff_q[31:0]};
      pd_rngeff_w = pd_whole_w ? (pd_bsz_w - pd_off_q) : pd_rng_q;
      pd_leg_w    = (ot_cpl_q.entry.kind == 6'(APU_VN_KIND_VK_DEVICE_MEMORY)) &&
                    (ot_cpl_q.entry.gen == pd_mg_q) &&
                    (ot_cpl_q.entry.aux[63:32] != APU_MEM_UNBACKED) &&
                    (ot_cpl_q.entry.size[63:32] == 32'h0) &&
                    !pd_off_hi_w && !pd_rng_hi_w && !pd_rem33_w[32] &&
                    (pd_whole_w || ({1'b0, pd_rng_q[31:0]} <= pd_rem33_w)) &&
                    (pd_end34_w <= {2'b0, ot_cpl_q.entry.size[31:0]});
      pd_eb_w     = pd_boff_q[31:0] + pd_off_q[31:0];
      pd_es_w     = pd_whole_w ? pd_rem33_w[31:0] : pd_rng_q[31:0];
      pd_mh_w     = {pd_mg_q[15:0], pd_ms_q[15:0]};
    end

    // §23 D-PUSH image arm comb: the mip walk evaluates one level per
    // StPdMip cycle at cursor pd_im_q — dims/pitch/plane-bytes mirror
    // vnfront's imw_* exactly (plane = pitch*height as a 14-bit
    // shift-add, no multiplier).  eb/es/mh are the record's w7/w1/w0:
    // eb = bind_offset + baseLayer*layer_bytes + mip_offset,
    // es = layerCount*layer_bytes - mip_offset, mh = bound {gen,slot}.
    wire [15:0] pd_cwm_w  = f_mdim(pd_iw16_q, pd_im_q);
    wire [15:0] pd_chm_w  = f_mdim(pd_ih16_q, pd_im_q);
    wire [31:0] pd_cpt_w  = f_mpitch(pd_iw16_q, pd_ifmt_q, pd_im_q);
    wire [31:0] pd_cpl0_w = (pd_chm_w[0]  ? pd_cpt_w        : 32'h0) +
                            (pd_chm_w[1]  ? (pd_cpt_w << 1)  : 32'h0) +
                            (pd_chm_w[2]  ? (pd_cpt_w << 2)  : 32'h0) +
                            (pd_chm_w[3]  ? (pd_cpt_w << 3)  : 32'h0);
    wire [31:0] pd_cpl1_w = (pd_chm_w[4]  ? (pd_cpt_w << 4)  : 32'h0) +
                            (pd_chm_w[5]  ? (pd_cpt_w << 5)  : 32'h0) +
                            (pd_chm_w[6]  ? (pd_cpt_w << 6)  : 32'h0) +
                            (pd_chm_w[7]  ? (pd_cpt_w << 7)  : 32'h0);
    wire [31:0] pd_cpl2_w = (pd_chm_w[8]  ? (pd_cpt_w << 8)  : 32'h0) +
                            (pd_chm_w[9]  ? (pd_cpt_w << 9)  : 32'h0) +
                            (pd_chm_w[10] ? (pd_cpt_w << 10) : 32'h0) +
                            (pd_chm_w[11] ? (pd_cpt_w << 11) : 32'h0);
    wire [31:0] pd_cpl3_w = (pd_chm_w[12] ? (pd_cpt_w << 12) : 32'h0) +
                            (pd_chm_w[13] ? (pd_cpt_w << 13) : 32'h0);
    wire [31:0] pd_cpl_w  = (pd_cpl0_w + pd_cpl1_w) + (pd_cpl2_w + pd_cpl3_w);
    // image record extents — valid once StPdIMemCpl/StPdSmpCpl hold the
    // resolved fields (iw[]/eb/es regs are stable through the commit)
    wire [31:0] pd_ieb_w  = pd_img_bo_q +
                            f_mul12_32(pd_ilay_q, {1'b0, pd_vw_q[61], pd_vw_q[45:36]}) +
                            pd_ioff_q;
    wire [31:0] pd_ies_w  = f_mul12_32(pd_ilay_q, {pd_vw_q[63:62], pd_vw_q[55:46]}) -
                            pd_ioff_q;
    wire [31:0] pd_imh_w  = {pd_img_mg_q, pd_img_ms_q};
    // view-compat gate for the image resolve: usage bits must cover the
    // descriptor type (STORAGE_IMAGE needs bit3, sampled/combined bit2)
    wire        pd_iuse_bad_w =
        ((ot_cpl_q.entry.aux[63:54] &
          ((pd_rty_q[7:0] == 8'd3) ? 10'h008 : 10'h004)) !=
         ((pd_rty_q[7:0] == 8'd3) ? 10'h008 : 10'h004));

    // §23 D-PUSH stage 4: stream each resolved push element to shwave's
    // CB-local operand store.  `we` is high for exactly the commit cycle
    // — StPdMemCpl's ok=1 write or StPdOk0's fail-closed null — and only
    // while the append cursor is in range (mirrors the pdsc_* 32-cap so
    // idx never wraps).  `pdsc_clr_o` pulses on each PRIMARY command-
    // buffer begin — the same !sec_v_q gate that clears the other CB-
    // local dynamic state (push descriptors are not inherited by
    // secondaries and do not survive a new primary buffer).
    wire        pd_ok_w  = ((state_q == StPdMemCpl) && ot_cpl_va_q &&
                            (ot_cpl_q.status == APU_OBJTAB_OK) && pd_leg_w) ||
                           (state_q == StPdImgOk);
    wire        pd_bad_w = (state_q == StPdOk0);
    wire        pd_wr_w  = (pd_ok_w || pd_bad_w) && (pdsc_n_q < 6'd32);
    wire        pd_clr_w = (state_q == StCntCpl) && cr_cpl_valid_i &&
                           (cr_cpl_i.status == APU_CMDREC_OK) &&
                           (cr_cpl_i.count != 32'h0) && !sec_v_q;
    always_comb begin
      pdsc_wr_o = '{default: '0};
      if (pd_wr_w) begin
        pdsc_wr_o.we   = 1'b1;
        pdsc_wr_o.idx  = pdsc_n_q[4:0];
        pdsc_wr_o.dstset  = rec_q.imm[1][2:0];
        pdsc_wr_o.binding = pd_rbd_q[15:0];
        pdsc_wr_o.el   = pd_rel_q[15:0];
        pdsc_wr_o.ty   = pd_rty_q[7:0];
        pdsc_wr_o.mh   = pd_ok_w ? (pd_is_img_q ? pd_imh_w : pd_mh_w)
                                 : 32'h0;
        pdsc_wr_o.eb   = pd_ok_w ? (pd_is_img_q ? pd_ieb_w : pd_eb_w)
                                 : 32'h0;
        pdsc_wr_o.es   = pd_ok_w ? (pd_is_img_q ? pd_ies_w : pd_es_w)
                                 : 32'h0;
        // record words w2..w6 verbatim.  Buffer elements carry only the
        // {ok,ty} kind word at w2 (w3..w6 stay 0); image elements fill
        // w2..w6 with {width,flags,kind}/{dim,mips,fmt,h}/{swz,layers}/
        // {sampler aux lo,hi} resolved by the StPdImg* chain.  `mid` is
        // the authoritative record payload — shwave packs {eb,mid,es,mh}
        // verbatim into dsc_rec_q.  iw[0] bit8 (elok) is patched with
        // pd_ok_w here exactly like the buffer {ok,ty} word.
        pdsc_wr_o.mid  = pd_is_img_q
                         ? {pd_iw_q[4], pd_iw_q[3], pd_iw_q[2],
                            pd_iw_q[1], {pd_iw_q[0][31:9], pd_ok_w,
                                         pd_iw_q[0][7:0]}}
                         : {128'h0, {23'h0, pd_ok_w, pd_rty_q}};
        pdsc_wr_o.ok   = pd_ok_w;
      end
      pdsc_clr_o = pd_clr_w;
    end

    always_comb begin
      cr_req_valid_o = 1'b0;
      cr_req_o       = '0;
      ot_req_valid_o = 1'b0;
      ot_req_o       = '0;
      op_req_valid_o = 1'b0;
      op_req_o       = '0;
      mp_req_valid_o = 1'b0;
      mp_req_o       = '0;
      sm_req_o       = 1'b0;
      sm_req_pl_o    = '0;
      work_valid_o   = 1'b0;
      work_o         = '0;
      case (state_io_q)
        // G3b-ii: level-held sm client request until the arbiter
        // grants; the payload rides smr_q's staged fields
        StSmReq: begin
          sm_req_o    = 1'b1;
          sm_req_pl_o = '{op: sm_op_q, pin: sm_pin_q,
                          slot: sm_slot_q, handle: sm_hnd_q,
                          chunk: sm_chk_q, words: sm_nw_q,
                          spec: rs_spec_q};
        end
        StPBR: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: pbr_addr_q, default: '0};
        end
        StPinReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_PIN,
                             id: {32'h0, cur_q.chndl[pin_i_q[1:0]]},
                             kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                             default: '0};
        end
        StCntReq: begin
          cr_req_valid_o = 1'b1;
          cr_req_o       = '{op: APU_CMDREC_OP_COUNT,
                             cbd: cur_cbd_q, default: '0};
        end
        StRdReq: begin
          cr_req_valid_o = 1'b1;
          cr_req_o       = '{op: APU_CMDREC_OP_READ,
                             cbd: cur_cbd_q, idx: rec_i_q,
                             default: '0};
        end
        StResReq: begin
          ot_req_valid_o = h_i_q != 3'd4 &&
                           rec_q.handle[h_i_q[1:0]] != 32'h0;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, rec_q.handle[h_i_q[1:0]]},
                             kind: 6'(rec_q.kind[h_i_q[1:0]]),
                             default: '0};
        end
        StPayReq: begin
          // §5a G3b-iii: payloads are PayMem-resident — one ObjPay
          // READ per word at the record's absolute payload base
          // (imm[7]).  The PushConstants payload keeps the offset+size
          // header words (pay[0..1]); the values start at +2
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: rec_q.imm[7] +
                                   // §23 D-PUSH: dedicated 10-bit cursor
                                   // (pay_i_q is only 7 bits)
                                   (pay_pdesc_q ? 32'(pd_cur_q) :
                                    32'(pay_i_q) +
                                    (pay_push_q ? 32'd2 :
                                     // BeginRP stream leads with
                                     // {rp id, fb id, area} — 8 words
                                     // before clearValueCount
                                     pay_clr_q ? 32'd8 : 32'd0)),
                             default: '0};
        end
        // §5a G3b-iii: vkCmdExecuteCommands — the secondary-buffer
        // {gen,slot} handles stream from the record's ObjPay payload;
        // sec_payb_q holds the ExecuteCommands imm[7] because rec_q is
        // overwritten by each secondary's own records
        StXcFetch: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: sec_payb_q + 32'(sxc_i_q),
                             default: '0};
        end
        StXcLk: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, xc_hnd_q},
                             kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                             default: '0};
        end
        // §5a G3b-iii: CmdSetEvent/CmdResetEvent — after the drain the
        // event's ObjTab state bit 0 is written (EVENT_SET=1)
        StEvSet: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_SETSTATE,
                             id: {32'h0, rec_q.handle[0]},
                             kind: 6'(APU_VN_KIND_VK_EVENT),
                             mask: 32'h1,
                             value: bar_act_q == 2'd2 ? 32'h0
                                                      : 32'h1,
                             default: '0};
        end
        // §5a G3b-iii: CmdWaitEvents — event {gen,slot} handles stream
        // from the record's ObjPay payload (imm[7] + i)
        StWvRd: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: rec_q.imm[7] + 32'(wv_i_q),
                             default: '0};
        end
        StWvLk: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, wv_hnd_q},
                             kind: 6'(APU_VN_KIND_VK_EVENT),
                             default: '0};
        end
        // §5a G3b-iii: indirect operand fetch — aligned 64-bit
        // aperture beats (dom=1, byte address).  CS-6b: the first beat
        // of a multi-beat record may issue one NR1 burst covering all
        // ind_nb_q beats; StIndRdC then streams the responses.
        StIndRd: begin
          mp_req_valid_o = 1'b1;
          mp_req_o       = '{beats: ind_burst_go_w ? 4'(ind_nb_q) : 4'd0,
                            dom: 1'b1, we: 1'b0,
                            addr: ind_addr_w,
                            wdata: '0, wstrb: '0};
        end
        StDsPipeReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, snap_q.pipeline},
                             kind: 6'(APU_VN_KIND_VK_PIPELINE),
                             default: '0};
        end
        StDsLayReq: begin
          ot_req_valid_o = 1'b1;
          // §12.3 F5: the pipeline layout slot recorded on the
          // pipeline object; no generation tag on READSLOT — the gen
          // check is done against ds_plg_q in the completion
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, ds_pl_q},
                             kind: 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT),
                             default: '0};
        end
        StDsSlRd: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: ds_plpay_q + 32'd2 +
                                   (32'(ds_set_q) << 1),
                             default: '0};
        end
        StDsSlHi: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: ds_plpay_q + 32'd3 +
                                   (32'(ds_set_q) << 1),
                             default: '0};
        end
        StDsSlReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | ds_slid_q,
                             kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
                             default: '0};
        end
        StDsSetReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, snap_q.dset[ds_set_q]},
                             kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                             default: '0};
        end
        StDsDslReq: begin
          ot_req_valid_o = 1'b1;
          // §12.3 F5-d: the set's own DSL — content hash vs the
          // pipeline layout's (identical-layout objects are
          // Vulkan-compatible; the generation still pins liveness)
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, ds_sdsl_q},
                             kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
                             default: '0};
        end
        StDsPoolReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, ds_pool_q[15:0]},
                             kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                             default: '0};
        end
        StDsRowNb: begin
          op_req_valid_o = 1'b1;
          // ds_slo_q is the layout payload word base
          // (aux[63:48] << 6), a 22-bit address.  The header sits at
          // that base; a 16-bit slice aliases every layout whose
          // chunk index is >= 1024.
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: ds_slo_q,
                             default: '0};
        end
        StDsIssue: begin
          work_valid_o = !pinq_full;
          work_o       = '{ctype: rec_q.ctype, snap: snap_q, rec: rec_q};
        end
        StXfBufReq: begin
          // §5a: re-resolve the operand resource (kind already proven
          // by the StRes walk; we need the live entry fields).
          // G1c: xf_for_q == VB/IB resolves a bound vertex/index
          // buffer by its recorded {gen,slot}; == IMG READSLOTs the
          // BeginRP attachment's image by slot (no record handle).
          ot_req_valid_o = 1'b1;
          if (xf_for_q == 2'd3) begin
            ot_req_o     = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, brp_islot_q},
                             kind: 6'(APU_VN_KIND_VK_IMAGE),
                             default: '0};
          end else begin
            ot_req_o     = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0,
                                  xf_for_q == 2'd1
                                      ? vb_hnd_q[dr_bq[3:0]] :
                                  xf_for_q == 2'd2
                                      ? ib_hnd_q :
                                        rec_q.handle[xf_hsel]},
                             kind: xf_op_img
                                  ? 6'(APU_VN_KIND_VK_IMAGE)
                                  : 6'(APU_VN_KIND_VK_BUFFER),
                             default: '0};
          end
        end
        StXfMemReq: begin
          ot_req_valid_o = 1'b1;
          // same seam as the dispatch path: READSLOT the bound memory
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, xf_ms_q},
                             kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                             default: '0};
        end
        // §23 D-PUSH stage 2: resolve one decoded element.  StPdBufReq
        // LOOKUPs the tagged-u64 buffer client id through the directory
        // (APU_VN_ID_TAG forces the id-form probe); StPdMemReq READSLOTs
        // the bound memory {gen,slot} for the bounds/UNBACKED/gen check.
        StPdBufReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | pd_buf_q,
                             kind: 6'(APU_VN_KIND_VK_BUFFER),
                             default: '0};
        end
        StPdMemReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, pd_ms_q},
                             kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                             default: '0};
        end
        // §23 D-PUSH image arm requests — same LOOKUP/READSLOT idiom as
        // vnfront's StUpdImg*: the view is a tagged client id, the image
        // and bound memory resolve by raw slot, the sampler is tagged.
        StPdVwReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | pd_vwh_q,
                             kind: 6'(APU_VN_KIND_VK_IMAGE_VIEW),
                             default: '0};
        end
        StPdImgReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, pd_vw_q[15:0]},
                             kind: 6'(APU_VN_KIND_VK_IMAGE),
                             default: '0};
        end
        StPdIMemReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, pd_img_ms_q},
                             kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                             default: '0};
        end
        StPdSmpReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | pd_smp_q,
                             kind: 6'(APU_VN_KIND_VK_SAMPLER),
                             default: '0};
        end
        StUnpReq: begin
          ot_req_valid_o = pinned_q[buf_i_q[1:0]];
          ot_req_o       = '{op: APU_OBJTAB_OP_UNPIN,
                             id: {32'h0, cur_q.chndl[buf_i_q[1:0]]},
                             kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                             default: '0};
        end
        StCbRes: begin
          // §12.3 3d-d: execution complete — the command buffer leaves
          // PENDING and is EXECUTABLE again; a resubmit after the
          // fence is the stock frame-loop pattern
          ot_req_valid_o = buf_i_q < {2'b0, cur_q.nbufs};
          ot_req_o       = '{op: APU_OBJTAB_OP_SETSTATE,
                             id: {32'h0, cur_q.chndl[buf_i_q[1:0]]},
                             kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                             mask: 32'hF, value: 32'h2,
                             default: '0};
        end
        // ---- G1c: BeginRenderPass attachment resolve -----------------
        StBrpRpReq: begin
          // record handles pack in q-slot order: [0] = renderPass,
          // [1] = framebuffer (the commandBuffer q-slot is skipped)
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, rec_q.handle[0]},
                             kind: 6'(APU_VN_KIND_VK_RENDER_PASS),
                             default: '0};
        end
        StBrpPayReq: begin
          // G2a: rp ObjPay word brp_pi_q — the phase machine in
          // StBrpPayCpl walks {attachmentCount, {format,loadOp,
          // storeOp}×A, subpassCount, per subpass {colorAttachmentCount,
          // colour refs×C, [depth ref on the last block only]}}
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: brp_rpay_q + 32'(brp_pi_q),
                             default: '0};
        end
        StBrpFbReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, rec_q.handle[1]},
                             kind: 6'(APU_VN_KIND_VK_FRAMEBUFFER),
                             default: '0};
        end
        // fb ObjPay: {rp id 2w, attachmentCount, view ids 2w each,
        // width, height, layers} — attachment brp_ak's view id at
        // w3+2ak/w4+2ak
        StBrpVwLo: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: brp_fpay_q + 32'd3 +
                                   32'({brp_ak_q, 1'b0}),
                             default: '0};
        end
        StBrpVwHi: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READ,
                             addr: brp_fpay_q + 32'd4 +
                                   32'({brp_ak_q, 1'b0}),
                             default: '0};
        end
        StBrpVwReq: begin
          // framebuffer payload carries raw 64-bit client ids
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | brp_viewid_q,
                             kind: 6'(APU_VN_KIND_VK_IMAGE_VIEW),
                             default: '0};
        end
        // G1c: graphics-pipeline ObjPay — 71-word state block fetched
        // as six READN bursts {0..15},{16..31},{32..43},{48..60},
        // {61..63},{64..70}; the w44..47 stage descriptors are read
        // separately via pbr.  Each burst stays inside one 16-word
        // ObjPay line (n<=16, addr[3:0]+n<=16) — the P4 tail is split
        // at the w63/w64 line boundary.  dr_pi_q is the segment base
        // at issue; the beats stream back on op_cpl_valid and
        // StDrPayCpl decodes them by dr_pi_q.
        // The 8-colour-attachment extension appends colour blend states
        // for attachments 4..7 at w57..60 (w26..29 carry 0..3); P4 adds
        // w61 dynmask + w62..69 vertex attrs 8..15.
        StDrPayReq: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READN,
                             addr: dr_op_addr_q, words: dr_op_words_q,
                             default: '0};
        end
        // the internal render-pass CLEAR rides the work port with the
        // CLEAR_ATTACHMENTS carrier so vgtop routes it to the raster
        StBrpIssue: begin
          work_valid_o = !pinq_full;
          work_o       = '{ctype:
                              32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT),
                          snap: snap_q, rec: rec_q};
        end
        StWork: begin
          work_valid_o = !pinq_full;
          work_o       = '{ctype: rec_q.ctype, snap: snap_q, rec: rec_q};
        end
        // §3a: query-pool handle -> ObjTab LOOKUP (kind VK_QUERY_POOL);
        // the completion carries aux={type|stats,extent} + size=count
        StQryLk: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, qry_pool_q},
                             kind: 6'(APU_VN_KIND_VK_QUERY_POOL),
                             default: '0};
        end
        // §3a: result-extent word write — slot stride is 16 words,
        // word[0] bit0 is availability, words[1:4] hold up to four
        // 32-bit counter deltas in spec order.  reset clears avail;
        // timestamp/end set avail then commit their counter words
        // (timestamp's captured ts_cnt lo/hi — a real free-running
        // engine-cycle count, wild to the bounded model; end's
        // differenced deltas ride cd[])
        StQryW: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_WRITE,
                             addr: qry_base_q + (32'(qry_idx_q) << 4) +
                                   {28'h0, qry_wsub_q},
                             wdata: (qry_op_q == 3'd0) ? 32'd0 :
                                    (qry_wsub_q == 4'd0) ? 32'd1 :
                                    (qry_op_q == 3'd3 && qry_type_q != 8'd2)
                                      ? qry_cd_q[(qry_wsub_q == 4'd0)
                                          ? 4'd0
                                          : (qry_wsub_q - 4'd1)]
                                      : (qry_wsub_q == 4'd1)
                                          ? qry_ts_q[31:0]
                                          : qry_ts_q[63:32],
                             default: '0};
        end
        // ---- COPY_QUERY_POOL_RESULTS operand resolve ---------------
        // dst VkBuffer LOOKUP (record handle[1]); the bound memory is
        // then READSLOT'd by slot with its generation re-checked —
        // the same seam the Xfer operand path uses
        StCpBufReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_LOOKUP,
                             id: {32'h0, cp_buf_q},
                             kind: 6'(APU_VN_KIND_VK_BUFFER),
                             default: '0};
        end
        StCpMemReq: begin
          ot_req_valid_o = 1'b1;
          ot_req_o       = '{op: APU_OBJTAB_OP_READSLOT,
                             id: {48'h0, cp_ms_q},
                             kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                             default: '0};
        end
        // per-query slot fetch: one READN covers the slot's first
        // nc+1 words (availability at word 0, counters at 1..nc) —
        // the slot is a 16-word-aligned ObjPay line so the burst
        // never crosses a line boundary
        StCpRd: begin
          op_req_valid_o = 1'b1;
          op_req_o       = '{op: APU_OBJPAY_OP_READN,
                             addr: qry_base_q +
                                   ((cp_first_q + {16'h0, cp_i_q})
                                    << 4),
                             words: {28'h0, cp_nc_q} + 32'd1,
                             default: '0};
        end
        // formatted result word -> dst buffer through the EXEC
        // aperture port.  Every emitted word is 4-byte aligned; the
        // byte strobe/wdata pair is pre-positioned for the 8-byte
        // beat exactly like the vqwalk publish writes.  Counter and
        // availability values are <=32 bits so a 64-bit field's high
        // word is always zero; stride padding emits zeros too, which
        // is what the bounded model writes.
        StCpWrReq: begin
          mp_req_valid_o = 1'b1;
          mp_req_o       = '{beats: 4'd0, dom: 1'b1, we: 1'b1, addr: cp_wr_addr_q,
                             wdata: cp_wr_wdata_q, wstrb: cp_wr_wstrb_q};
        end
        default: ;
      endcase
    end

// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
    // FSM transition trace for lost-submit bring-up (sim-only)
    logic [7:0] st_prev_q;
    always @(posedge clk_i) begin
      st_prev_q <= state_q;
      if (rst_ni && state_q != st_prev_q)
        $display("[ST %0t] %0d->%0d ctype=%08h buf=%0d rec=%0d/%0d pay=%0d/%0d",
                 $time, st_prev_q, state_q, rec_q.ctype, buf_i_q,
                 rec_i_q, rec_n_q, pay_i_q, pay_n_q);
    end
`endif
// pragma translate_on

    // ---- low-FO4 hoisted combinational helpers (zero blocking locals in always_ff) ----
    logic [2:0]  dyn_bs_w;
    logic [4:0]  dyn_bk_w;
    always_comb begin
      logic [6:0] w;
      logic [4:0] c1, c2, c3;
      w  = pay_i_q - {1'b0, pay_nset_q, 1'b0};
      c1 = pay_dnb_q[0];
      c2 = c1 + pay_dnb_q[1];
      c3 = c2 + pay_dnb_q[2];
      if (w < {2'h0, c1})      begin dyn_bs_w = 3'd0; dyn_bk_w = 5'(w); end
      else if (w < {2'h0, c2}) begin dyn_bs_w = 3'd1; dyn_bk_w = 5'(w - {2'h0, c1}); end
      else if (w < {2'h0, c3}) begin dyn_bs_w = 3'd2; dyn_bk_w = 5'(w - {2'h0, c2}); end
      else                     begin dyn_bs_w = 3'd3; dyn_bk_w = 5'(w - {2'h0, c3}); end
    end

    wire [63:0] ind_nbase_w  = ind_base_q + {32'h0, ind_stride_q};
    wire [63:0] ind_noff_w   = ind_nbase_w - ind_xb_q;
    wire [63:0] ind_xsz_w    = {32'h0, ind_xs_q};
    wire [63:0] ind_nl_w     = {32'h0, ind_len_q};
    wire [31:0] ind_cnt0_w   = ind_w_q[{2'b0, ind_base_q[2]}];
    wire [31:0] ind_dr_w     = (ind_cnt0_w < rec_q.imm[0]) ? ind_cnt0_w : rec_q.imm[0];
    wire [63:0] ind_nb_cnt_w = ind_xb_q + {32'h0, rec_q.imm[2]};
    wire [4:0]  bds_max_w    = (rec_q.imm[1] < 32'd8) ? (5'd8 - rec_q.imm[1][4:0]) : 5'd0;
    wire [4:0]  bds_nset_w   = (rec_q.imm[1] >= 32'd8) ? 5'd0
                             : (rec_q.imm[2] < {27'h0, bds_max_w}) ? rec_q.imm[2][4:0] : bds_max_w;
    wire [6:0]  bds_ndyn_w   = (rec_q.imm[3] > 32'd64) ? 7'd64 : rec_q.imm[3][6:0];

    // CS-6b: aligned aperture beat address for the StIndRd request and
    // the burst-eligibility decode — a whole-record NR1 read is taken
    // only on the first beat (ind_i_q==0), for 2..4 beats (the ind_w_q
    // capture depth), and while the run cannot cross a 4 KiB AXI
    // boundary (beat index addr[11:3] + count stays <= 512).  All three
    // operands are stable while the request sits unaccepted, so the
    // beats field cannot glitch.
    wire [63:0] ind_addr_w = {ind_base_q[63:3], 3'b000} +
                             {58'h0, ind_i_q, 3'b000};
    wire        ind_burst_go_w = VtxBurstEn && (ind_i_q == 3'd0) &&
        (ind_nb_q >= 3'd2) && (ind_nb_q <= 3'd4) &&
        (({1'b0, ind_addr_w[11:3]} + {7'b0, ind_nb_q}) <= 10'd512);

    wire [63:0] xf_rem_m_w = ot_cpl_q.entry.size - xf_bo_q;
    wire [31:0] xf_xs_w    = (xf_bs_q < xf_rem_m_w) ? xf_bs_q[31:0] : xf_rem_m_w[31:0];
    wire [31:0] xf_xb_w    = ot_cpl_q.entry.aux[63:32] + xf_bo_q[31:0];
    wire [4:0]  xf_lenb_w  = ind_idx_q ? 5'd20 :
                             (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT) ||
                              rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT))
                                 ? 5'd16 : 5'd12;
    wire [63:0] xf_ib_w    = 64'(xf_xb_w) + {32'h0, rec_q.imm[2]};
    wire [63:0] xf_cb_w    = 64'(xf_xb_w) + {32'h0, rec_q.imm[4]};

    // H-PT2 parallel prefix-popcount query compaction (0 11-stage serial k chain!)
    wire [31:0] qry_dvtx_w  = qry_stat_i[31:0]   - qry_osnap_q[qry_ti_q][31:0];
    wire [31:0] qry_dprim_w = qry_stat_i[63:32]  - qry_osnap_q[qry_ti_q][63:32];
    wire [31:0] qry_dfs_w   = qry_stat_i[127:96] - qry_osnap_q[qry_ti_q][127:96];
    wire [31:0] qry_dcs_w   = cs_inv_q           - qry_cs_snap_q[qry_ti_q];
    // H-RL1: balanced 2-level prefix popcount + parallel one-hot mux (kills 57.6 FO4 chain!)
    wire [1:0] qp_p01 = {1'b0, qry_stats_q[0]} + {1'b0, qry_stats_q[1]};
    wire [1:0] qp_p23 = {1'b0, qry_stats_q[2]} + {1'b0, qry_stats_q[3]};
    wire [1:0] qp_p45 = {1'b0, qry_stats_q[4]} + {1'b0, qry_stats_q[5]};
    wire [1:0] qp_p67 = {1'b0, qry_stats_q[6]} + {1'b0, qry_stats_q[7]};
    wire [1:0] qp_p89 = {1'b0, qry_stats_q[8]} + {1'b0, qry_stats_q[9]};
    wire [2:0] qp_q03 = {1'b0, qp_p01} + {1'b0, qp_p23};
    wire [2:0] qp_q47 = {1'b0, qp_p45} + {1'b0, qp_p67};
    wire [3:0] qp_q07 = {1'b0, qp_q03} + {1'b0, qp_q47};
    wire [3:0] qry_pos_w [11];
    assign qry_pos_w[0]  = 4'd0;
    assign qry_pos_w[1]  = {3'b0, qry_stats_q[0]};
    assign qry_pos_w[2]  = {2'b0, qp_p01};
    assign qry_pos_w[3]  = {2'b0, qp_p01} + {3'b0, qry_stats_q[2]};
    assign qry_pos_w[4]  = {1'b0, qp_q03};
    assign qry_pos_w[5]  = {1'b0, qp_q03} + {3'b0, qry_stats_q[4]};
    assign qry_pos_w[6]  = {1'b0, qp_q03} + {2'b0, qp_p45};
    assign qry_pos_w[7]  = {1'b0, qp_q03} + {2'b0, qp_p45} + {3'b0, qry_stats_q[6]};
    assign qry_pos_w[8]  = qp_q07;
    assign qry_pos_w[9]  = qp_q07 + {3'b0, qry_stats_q[8]};
    assign qry_pos_w[10] = qp_q07 + {2'b0, qp_p89};
    wire [3:0] qry_pack_nc_w = qp_q07 + {2'b0, qp_p89} + {3'b0, qry_stats_q[10]};

    wire [31:0] qry_src_w [11];
    assign qry_src_w[0]  = qry_dvtx_w;  assign qry_src_w[1]  = qry_dprim_w;
    assign qry_src_w[2]  = qry_dvtx_w;  assign qry_src_w[3]  = qry_dprim_w;
    assign qry_src_w[4]  = qry_dprim_w; assign qry_src_w[5]  = qry_dprim_w;
    assign qry_src_w[6]  = qry_dprim_w; assign qry_src_w[7]  = qry_dfs_w;
    assign qry_src_w[8]  = qry_dprim_w; assign qry_src_w[9]  = qry_dvtx_w;
    assign qry_src_w[10] = qry_dcs_w;

    // Parallel one-hot OR reduction per output slot (0 serial loop!)
    wire [31:0] qry_pack_cd_w [11];
    for (genvar s = 0; s < 11; s++) begin : g_qry_pack
      wire [31:0] term [11];
      for (genvar b = 0; b < 11; b++) begin : g_b
        if (b >= s) begin : g_hi
          assign term[b] = (qry_stats_q[b] && (qry_pos_w[b] == 4'(s))) ? qry_src_w[b] : 32'h0;
        end else begin : g_lo
          assign term[b] = 32'h0;
        end
      end
      assign qry_pack_cd_w[s] =
          ((term[0] | term[1]) | (term[2] | term[3])) |
          ((term[4] | term[5]) | (term[6] | term[7])) |
          ((term[8] | term[9]) | term[10]);
    end

    // H-PT1 + H-PT2: row-local sticky fault_q[0:FaultCtxs-1] isolated from the
    // 461-LHS main FSM (eliminates 32-way x 64-bit dynamic LHS demux!)
    wire flt_wd_fire_w = work_done_i &&
                         (work_done_pl_i.code != 8'(APU_SH_DONE_OK)) &&
                         (cur_q.ctx < 8'(FaultCtxs));
    wire flt_rs_fire_w = rs_fault_q &&
                         ((state_q == StDsModRC) || (state_q == StDrModRC0) || (state_q == StDrModRC1)) &&
                         (cur_q.ctx < 8'(FaultCtxs));
    wire [47:0] flt_pay_w = flt_rs_fire_w
                          ? {rec_i_q, sm_flt_q, 8'h0, 16'h0}
                          : {work_done_pl_i.work_id[7:0], work_done_pl_i.code,
                             work_done_pl_i.pc, work_done_pl_i.wave};
    // H-PT1 + H-PT2 + A146: 4-group replicated staging for fault_q[0:FaultCtxs-1]
    // eliminates 32x48-bit fanout broadcast (drops cmdexec 53.20 -> 38.30 FO4!)
    for (genvar gfg = 0; gfg < 4; gfg++) begin : g_fault_grp
      logic        ev_q;
      logic [7:0]  ctx_q;
      logic [47:0] pay_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ev_q  <= 1'b0;
          ctx_q <= '0;
          pay_q <= '0;
        end else begin
          ev_q  <= flt_rs_fire_w || flt_wd_fire_w;
          ctx_q <= cur_q.ctx;
          pay_q <= flt_pay_w;
        end
      end
      for (genvar gfl = 0; gfl < (FaultCtxs / 4); gfl++) begin : g_row
        localparam int unsigned GFC = gfg * (FaultCtxs / 4) + gfl;
        wire hit_c = ev_q && (ctx_q == 8'(GFC));
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)      fault_q[GFC][63:48] <= '0;
          else if (hit_c)   fault_q[GFC][63:48] <= (&fault_q[GFC][63:48]) ? 16'hFFFF
                                                                          : (fault_q[GFC][63:48] + 16'h1);
        end
        for (genvar gfb = 0; gfb < 3; gfb++) begin : g_pay16
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni)    fault_q[GFC][16*gfb +: 16] <= '0;
            else if (hit_c) fault_q[GFC][16*gfb +: 16] <= pay_q[16*gfb +: 16];
          end
        end
      end
    end

    // ---- sequential --------------------------------------------------
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        begin state_q <= StIdle; state_io_q <= StIdle; end
        for (int i = 0; i < Fifo; i++) fifo_q[i] <= '0;
        fifo_head_q <= '0;
        fifo_tail_q <= '0;
        fifo_n_q    <= '0;
        cur_q       <= '0;
        buf_i_q     <= '0;
        pin_i_q     <= '0;
        rec_i_q     <= '0;
        rec_n_q     <= '0;
        cur_cbd_q   <= '0;
        sec_v_q     <= 1'b0;
        sec_cbd_q   <= '0;
        sec_payb_q  <= '0;
        sec_ri_q    <= '0;
        sec_rn_q    <= '0;
        sxc_i_q     <= '0;
        sxc_n_q     <= '0;
        xc_hnd_q    <= '0;
        xc_cbd_q    <= '0;
        bar_act_q   <= '0;
        wv_i_q      <= '0;
        wv_n_q      <= '0;
        wv_cyc_q    <= '0;
        wv_hnd_q    <= '0;
        ind_q       <= 1'b0;
        ind_idx_q   <= 1'b0;
        ind_base_q  <= '0;
        ind_i_q     <= '0;
        ind_nb_q    <= '0;
        ind_w_q     <= '0;
        ind_burst_q <= 1'b0;
        ind_loop_q  <= 1'b0;
        ind_left_q  <= '0;
        ind_stride_q<= '0;
        ind_len_q   <= '0;
        ind_xb_q    <= '0;
        ind_xs_q    <= '0;
        ind_cnt_q   <= 1'b0;
        rec_q       <= '0;
        h_i_q       <= '0;
        pay_i_q     <= '0;
        pay_n_q     <= '0;
        pinned_q    <= '0;
        lost_q      <= 1'b0;
        outst_q     <= '0;
        dsd_skip_q  <= '0;
        rec_pin_q   <= '0;
        pinq_h_q    <= '0;
        pinq_t_q    <= '0;
        pinq_due_q  <= '0;
        unp_h_q     <= '0;
        unp_t_q     <= '0;
        unp_ph_q    <= 1'b0;
        unp_src_q   <= 1'b0;
        ds_mh_q     <= '0;
        ds_mc_q     <= '0;
        rs_hnd_q    <= '0;
        rs_cw_q     <= '0;
        rs_spec_q   <= '0;
        rs_slot_q   <= '0;
        rs_fault_q  <= 1'b0;
        rs_ret_q    <= StIdle;
        sm_op_q     <= APU_SH_SM_LOOKUP;
        sm_pin_q    <= 1'b0;
        sm_slot_q   <= '0;
        sm_hnd_q    <= '0;
        sm_chk_q    <= '0;
        sm_nw_q     <= '0;
        sm_ok_q     <= 1'b0;
        sm_busy_q   <= 1'b0;
        sm_rslot_q  <= '0;
        sm_ordered_q <= 1'b0;
        sm_skip_coord_q <= 1'b0;
        sm_flt_q    <= '0;
        sm_ret_q    <= StIdle;
        unp_ret_q   <= StIdle;
        pbr_addr_q  <= '0;
        pbr_data_q  <= '0;
        pbr_ret_q   <= StIdle;
        gp_mh_q     <= '{default: '0};
        gp_mc_q     <= '{default: '0};
        done_seq_q  <= '0;
        fsig_q      <= '0;
        flost_q     <= '0;
        wb_cnt_q    <= '0;
        dead_q      <= 1'b0;
        devlost_q   <= 1'b0;
        devlost_ctx_q <= '0;
        snap_q      <= '0;
        ds_slot_q   <= '0;
        ds_set_q    <= '0;
        ds_pl_q     <= '0;   ds_plg_q <= '0;
        ds_plpay_q  <= '0;   ds_plw_q <= '0;
        ds_slid_q   <= '0;   ds_slo_q <= '0;
        ds_slw_q    <= '0;   ds_slh_q <= '0;
        ds_slhash_q <= '0;
        ds_sdsl_q   <= '0;   ds_sdg_q <= '0;
        ds_pool_q   <= '0;   ds_epoch_q <= '0;
        desc_q      <= '{default: '0};
        pay_bind_q  <= 1'b0;
        pay_nset_q  <= '0;   pay_dnb_q <= '0;
        push_sh_q   <= '0;
        push_max_q  <= '0;
        pay_push_q  <= 1'b0;
        pay_dst_q   <= '0;
        pay_pdesc_q <= 1'b0;
        pd_cur_q    <= '0;   pd_wr_q <= '0;   pd_hd_q <= '0;
        pd_st_q     <= '0;   pd_el_q <= '0;   pd_wi_q <= '0;
        pd_bind_q   <= '0;   pd_e0_q <= '0;   pd_cnt_q <= '0;
        pd_type_q   <= '0;
        pd_ew_clr_q <= 1'b0; pd_ew_we_q <= 1'b0; pd_ew_idx_q <= '0; pd_ew_wdata_q <= '0;
        pd_el_last_q <= 1'b0; pd_wr_last_q <= 1'b0;
        pd_raw_n_q  <= '0;
        pdsc_n_q    <= '0;
        for (int i = 0; i < 32; i++) begin
          pdsc_set_q[i]    <= '0; pdsc_bind_q[i] <= '0;
          pdsc_el_q[i]     <= '0; pdsc_ty_q[i]  <= '0;
          pdsc_mh_q[i]     <= '0; pdsc_eb_q[i]  <= '0;
          pdsc_es_q[i]     <= '0; pdsc_ok_q[i]  <= '0;
        end
        pd_ri_q     <= '0;
        pd_buf_q    <= '0; pd_off_q <= '0; pd_rng_q <= '0;
        pd_boff_q   <= '0; pd_bsz_q <= '0; pd_mg_q <= '0; pd_ms_q <= '0;
        pd_rbd_q    <= '0; pd_rel_q <= '0; pd_rty_q <= '0;
        pd_is_img_q <= 1'b0;
        pd_smp_q    <= '0; pd_vwh_q <= '0; pd_vw_q <= '0;
        pd_img_bo_q <= '0; pd_img_mg_q <= '0; pd_img_ms_q <= '0;
        pd_ilay_q   <= '0; pd_ioff_q <= '0; pd_iwm_q <= '0; pd_ihm_q <= '0;
        pd_im_q     <= '0; pd_in_q <= '0; pd_it_q <= '0; pd_ia_q <= '0;
        pd_iw16_q   <= '0; pd_ih16_q <= '0; pd_ifmt_q <= '0;
        for (int i = 0; i < 5; i++) pd_iw_q[i] <= '0;
        xf_opnd_q   <= '0;
        xf_ms_q     <= '0;
        xf_mg_q     <= '0;
        xf_bo_q     <= '0;
        xf_bs_q     <= '0;
        xf_src_base_q <= '0; xf_src_size_q <= '0;
        xf_dst_base_q <= '0; xf_dst_size_q <= '0;
        xf_img0_q   <= '0; xf_img1_q <= '0;
        ib_hnd_q    <= '0; ib_off_q <= '0; ib_type_q <= '0;
        dr_op_addr_q <= '0; dr_op_words_q <= '0; pd_cpl_q <= '0;
        cp_xs_q <= '0; xf_ind_cnt_m1_q <= '0; pd_last_w_q <= '0; ind_dr_q <= '0; ind_dr_m1_q <= '0;
        ind_dr_z_q <= 1'b0; ind_dr_gt1_q <= 1'b0;
        xf_xsub33_q <= '0; xf_ind_nb0_q <= '0; ind_cnt_nb_q <= '0; pd_st_m1_q <= '0;
        pd_raw_go_q <= '0; pd_raw_slot_q <= '0;
        pd_el_abs_q <= '0;
        pd_cwm_q <= '0; pd_chm_q <= '0; qry_end_idx_q <= '0;
        cp_wr_addr_q <= '0; cp_waddr_q <= '0; cp_wr_wdata_q <= '0; cp_wr_wstrb_q <= '0;
        cp_rem_m_q <= '0; cp_rem_d_q <= '0; cp_xb_q <= '0; cp_span_lo_q <= '0; cp_span_hi_q <= '0;
        cp_mem_bad_q <= 1'b0; cp_mem_err_q <= 1'b0;
        xf_mem_bad_q <= 1'b0; xf_buf_bad_q <= 1'b0; xf_is_src_q <= 1'b0; xf_ind0_bad_q <= 1'b0; xf_ind1_bad_q <= 1'b0;
        ds_lay_bad_q <= 1'b0; pd_is_tgt_q <= 1'b0; pd_is_done_q <= 1'b0; ind_step_bad_q <= 1'b0;
        qlk_bad_q <= 1'b0; qlk_cp_ovf_q <= 1'b0; qlk_op0_bad_q <= 1'b0;
        qlk_op2_bad_q <= 1'b0; qlk_op3_bad_q <= 1'b0; qlk_op4_bad_q <= 1'b0;
        vb_clr_q <= 1'b0; vb_hnd_we_q <= 1'b0; vb_off_we_q <= 1'b0;
        state_cls_q <= state_q;
        xf_xb_q <= '0; xf_xs_q <= '0; xf_xrem_q <= '0; vb_wdata_q <= '0;
        pay_vb_slot_q <= '0;
        vp_q        <= '0; sc_q <= '0;
        clearv_q    <= '0;
        att_img_q   <= '0; att_ld_q <= '0;
        ca_q        <= '0; ca_valid_q <= '0;
        da_q        <= '0; da_valid_q <= 1'b0;
        bconst_q    <= '0;
        qry_op_q    <= '0;
        qry_pool_q  <= '0;
        qry_i_q     <= '0;
        qry_n_q     <= '0;
        qry_base_q  <= '0;
        qry_type_q  <= '0;
        qry_stats_q <= '0;
        qry_cnt_q   <= '0;
        qry_idx_q   <= '0;
        qry_wsub_q  <= '0;
        qry_nc_q    <= '0;
        qry_ov_q    <= '0;
        qry_opool_q <= '0;
        qry_oidx_q  <= '0;
        qry_osnap_q <= '0;
        qry_drain_q <= 1'b0;
        qry_post_q  <= '0;
        qry_ti_q    <= '0;
        qry_bp_q    <= '0;
        qry_bi_q    <= '0;
        qry_cd_q    <= '0;
        cs_inv_q    <= '0;
        qry_cs_snap_q <= '0;
        ts_cnt_q    <= 64'd1;
        qry_ts_q    <= '0;
        dyn_lw_q    <= 32'h3F800000;
        vp_arr_q    <= '0;
        sc_arr_q    <= '0;
        vp_cnt_q    <= 4'd0;
        pay_vp_idx_q <= 4'd0;
        pay_vp_sub_q <= 3'd0;
        cp_buf_q    <= '0; cp_first_q <= '0; cp_count_q <= '0;
        cp_flags_q  <= '0; cp_dstoff_q <= '0; cp_stride_q <= '0;
        cp_ms_q     <= '0; cp_mg_q    <= '0; cp_bo_q <= '0;
        cp_bs_q     <= '0; cp_dst_q   <= '0; cp_cap_q <= '0;
        cp_i_q      <= '0; cp_nc_q    <= '0; cp_rb_q <= '0;
        cp_cw_q     <= '0; cp_av_q    <= '0; cp_rbase_q <= '0;
        cp_fw_q     <= '0; cp_tw_q    <= '0; cp_rw_q <= '0;
        rd_q        <= '{op: APU_RAST_OP_NONE, default: '0};
        xf_for_q    <= '0; xf_xoff_q <= '0;
        dr_bq       <= '0; dr_vbmask_q <= '0; dr_pi_q <= '0;
        dr_vp_sta_n_q <= '0; dr_sc_sta_n_q <= '0;
        dr_vpv_q     <= '0; dr_vps_q <= '0;
        dr_bcdyn_q  <= 1'b0; dr_dynmask_q <= '0;
        dyn_cull_q  <= '0; dyn_ff_q <= 1'b0; dyn_top_q <= 8'd3;
        dyn_dte_q   <= 1'b0; dyn_dwr_q <= 1'b0; dyn_dbn_q <= 1'b0;
        dyn_sten_q  <= 1'b0; dyn_dcmp_q <= '0;
        dyn_rsd_q   <= 1'b0; dyn_dbe_q <= 1'b0; dyn_re_q <= 1'b0;
        dyn_dbc_q   <= '0; dyn_dbk_q <= '0; dyn_dbs_q <= '0;
        dyn_dbmin_q <= '0; dyn_dbmax_q <= 32'h3F80_0000;
        dyn_sfm_q   <= 8'hFF; dyn_sfw_q <= 8'hFF; dyn_sfr_q <= 8'h0;
        dyn_sbm_q   <= 8'hFF; dyn_sbw_q <= 8'hFF; dyn_sbr_q <= 8'h0;
        dyn_sff_q   <= '0; dyn_sfp_q <= '0; dyn_sfd_q <= '0; dyn_sfc_q <= '0;
        dyn_sbf_q   <= '0; dyn_sbp_q <= '0; dyn_sbd_q <= '0; dyn_sbc_q <= '0;
        dyn_stip_fac_q <= 8'd1; dyn_stip_pat_q <= 16'hFFFF;
        dyn_vb_stride_q <= '0; dyn_vb_stride_v_q <= '0;
        view_mask_q <= '0; view_cur_q <= '0; draw_idx_q <= '0;
        dyn_rend_q  <= 1'b0;
        for (int i = 0; i < 8; i++) loc_map_q[i] <= 4'(i);
        dr_vpsta_q  <= 1'b0; dr_scsta_q <= 1'b0;
        dr_vp_q     <= '0; dr_sc_q <= '0;
        rd_gpay_q   <= '0;
        brp_rpay_q  <= '0; brp_rpw_q <= '0; brp_fpay_q <= '0;
        brp_pi_q    <= '0; brp_ph_q <= '0;
        brp_att_q   <= '0; brp_nsp_q <= '0; brp_sp_q <= '0;
        brp_ak_q    <= '0;
        brp_ai_q    <= '0; brp_cj_q <= '0;
        sp_ncl_q    <= '0; sp_cref_q <= '0; sp_dref_q <= '1;
        brp_viewid_q <= '0; brp_islot_q <= '0;
        pay_vb_q    <= 1'b0; pay_vp_q <= 1'b0;
        pay_sc_q    <= 1'b0; pay_clr_q <= 1'b0;
        pay_ib_q    <= 1'b0; pay_bc_q <= 1'b0; clr_ok_q <= 1'b0;
        pay_ret_q   <= StNextBuf;
      end else begin
        vb_clr_q <= 1'b0; vb_hnd_we_q <= 1'b0; vb_off_we_q <= 1'b0;
        pd_raw_go_q <= '0; pd_ew_clr_q <= 1'b0; pd_ew_we_q <= 1'b0;
        state_cls_q <= state_q;
        // S-TS: the device timestamp counter free-runs on the engine
        // clock — one tick per cycle, 64-bit, reset to 1 so the first
        // stamp is never the reset value
        ts_cnt_q <= ts_cnt_q + 64'd1;
        // work completions retire outstanding items.  A non-OK done
        // code (FAULT/BUDGET/UNSUPPORTED) is an EXECUTION-TIME fault:
        // the work item retires with undefined results, the
        // submission continues through its remaining records and
        // command buffers (Mesa's feedback write still lands and the
        // fence signals normally), and the fault is recorded in the
        // context's sticky fault register — it never loses the
        // submission.  Submit-level failures set lost_q directly.
        if (work_done_i && outst_q != 8'h0) outst_q <= outst_q - 8'h1;
        // G3b-ii: residency-pin FIFO — every accepted work pushes the
        // record's pin bundle {bv,bs[2:0],av,as[2:0]} (zero for
        // pin-less records so the FIFO stays aligned with outst_q);
        // a work_done pops the oldest bundle into the pending-UNPIN
        // ring, which StUnpD drains (FILL-BUSY backoff + buffer end)
        if (work_valid_o && work_ready_i) begin
          pinq_q[pinq_t_q[3:0]] <= rec_pin_q;
          pinq_t_q              <= pinq_t_q + 5'd1;
          // the queue owns the bundle now — a record that faults after
          // issue must not release it a second time
          rec_pin_q             <= '0;
        end
        // a completion owes the oldest bundle a pop; the pop is
        // level-triggered so a full UNPIN ring only defers it — a
        // dropped bundle would pin a residency slot forever.  EVERY
        // work completion owes a pop: dispatch/draw works wait in
        // StDsDone and never count into outst_q, so gating on outst
        // would orphan their bundles (a pinned slot forever).  The
        // count never exceeds the pushed-but-unpopped entries, so a
        // stray done after a watchdog clear cannot phantom-pop a stale
        // bundle into the UNPIN ring.
        pinq_due_q <= pinq_due_q +
                      ((work_done_i &&
                        (pinq_t_q - pinq_h_q) > pinq_due_q)
                           ? 5'd1 : 5'd0) -
                      ((pinq_due_q != 5'd0 &&
                        (pinq_q[pinq_h_q[3:0]] == 8'h0 ||
                         !unpq_full)) ? 5'd1 : 5'd0);
        if (pinq_due_q != 5'd0 &&
            (pinq_q[pinq_h_q[3:0]] == 8'h0 || !unpq_full)) begin
          if (pinq_q[pinq_h_q[3:0]] != 8'h0) begin
            unpq_q[unp_t_q[3:0]] <= pinq_q[pinq_h_q[3:0]];
            unp_t_q              <= unp_t_q + 5'd1;
          end
          pinq_h_q <= pinq_h_q + 5'd1;
        end
// pragma translate_off
`ifdef G6LC_APU_DBG_PINQ
        if (work_valid_o && work_ready_i)
          $display("[PQ] push rec_pin=%02x t=%0t", rec_pin_q, $time);
        if (work_done_i)
          $display("[PQ] done outst=%0d st=%0d due=%0d t=%0t",
                   outst_q, state_q, pinq_due_q, $time);
        if (pinq_due_q != 5'd0 &&
            (pinq_q[pinq_h_q[3:0]] == 8'h0 || !unpq_full))
          $display("[PQ] pop head=%02x unp=%0d/%0d t=%0t",
                   pinq_q[pinq_h_q[3:0]], unp_h_q, unp_t_q, $time);
        if (state_q == StUnpD)
          $display("[PQ] unpd src=%0d rec=%02x unp=%0d/%0d due=%0d ret=%0d t=%0t",
                   unp_src_q, rec_pin_q, unp_h_q, unp_t_q, pinq_due_q,
                   unp_ret_q, $time);
`endif
// pragma translate_on
        if (outst_q == 8'h0 || (work_valid_o && work_ready_i) ||
            work_done_i)
          wb_cnt_q <= '0;
        else if (!dead_q)
          wb_cnt_q <= wb_cnt_q + WorkBudgetLog2'(1);
        devlost_q <= 1'b0;
        // fence clear mask (vkResetFences)
        fsig_q  <= (fsig_q & ~fence_clr_i) | fence_fail_i;
        flost_q <= (flost_q & ~fence_clr_i) | fence_fail_i;
        // submit FIFO push
        if (submit_valid_i && submit_ready_o) begin
          fifo_q[fifo_tail_q[1:0]] <= submit_i;
          fifo_tail_q <= fifo_tail_q + 3'd1;
          fifo_n_q    <= fifo_n_q + 3'd1;
        end

        case (state_q)
          StIdle: begin
            // §12.3 3d-d: the relocation hold blocks dequeue — the
            // queued submission starts once hold_i drops.  On a dead
            // device every submission retires immediately with the
            // fence lost; the context is unusable until CTX_DESTROY.
            if (fifo_n_q != 3'd0 && !hold_i) begin
              cur_q       <= fifo_q[fifo_head_q[1:0]];
              fifo_head_q <= fifo_head_q + 3'd1;
              fifo_n_q    <= fifo_n_q - 3'd1;
              pin_i_q     <= '0;
              buf_i_q     <= '0;
              pinned_q    <= '0;
              lost_q      <= dead_q;
              begin state_q <= fifo_q[fifo_head_q[1:0]].nbufs == 3'd0 ||
                             dead_q ? StDone : StPinReq; state_io_q <= fifo_q[fifo_head_q[1:0]].nbufs == 3'd0 ||
                             dead_q ? StDone : StPinReq; end
            end
          end

          // ---- pin each buffer's objtab handle ----------------------
          StPinReq: if (ot_req_ready_i) begin state_q <= StPinCpl; state_io_q <= StPinCpl; end
          StPinCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_q.status == APU_OBJTAB_OK)
              pinned_q[pin_i_q[1:0]] <= 1'b1;
            else
              lost_q <= 1'b1;
            if (pin_i_q + 3'd1 >= {2'b0, cur_q.nbufs}) begin
              // §5a G3b-iii: first buffer's descriptor block
              cur_cbd_q <= cur_q.crec[0];
              begin state_q <= StCntReq; state_io_q <= StCntReq; end
            end else begin
              pin_i_q <= pin_i_q + 3'd1;
              begin state_q <= StPinReq; state_io_q <= StPinReq; end
            end
          end

          // ---- per-buffer record walk --------------------------------
          StCntReq: if (cr_req_ready_i) begin state_q <= StCntCpl; state_io_q <= StCntCpl; end
          StCntCpl: if (cr_cpl_valid_i) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] bufwalk cbd=%08x status=%0d count=%0d bufidx=%0d t=%0t",
                     cur_cbd_q, cr_cpl_i.status, cr_cpl_i.count,
                     buf_i_q, $time);
`endif
// pragma translate_on
            if (cr_cpl_i.status != APU_CMDREC_OK) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else if (cr_cpl_i.count == 32'h0) begin
              // §5a G3b-iii: an empty SECONDARY retires its
              // ExecuteCommands step (pop), only a primary ends the
              // buffer walk
              begin state_q <= sec_v_q ? StXcPop : StUnpReq; state_io_q <= sec_v_q ? StXcPop : StUnpReq; end
            end else begin
              // G6LC vkBeginCommandBuffer semantics: a PRIMARY command
              // buffer starts with undefined dynamic state — bound
              // pipeline/descriptor-set/vertex+index-buffer/viewport/
              // scissor/push-constant/attachment state must NOT leak in
              // from an earlier buffer or submission, or a draw
              // re-resolves a stale (freed) object and the submit
              // aborts.  Secondaries (sec_v_q==1) inherit the primary's
              // live state, so the reset is primary-only.
              if (!sec_v_q) begin
                snap_q      <= '0;
                vb_clr_q    <= 1'b1;
                ib_hnd_q    <= '0; ib_off_q <= '0; ib_type_q <= '0;
                vp_q        <= '0; sc_q <= '0;
                clearv_q    <= '0;
                att_img_q   <= '0; att_ld_q <= '0;
                ca_q        <= '0; ca_valid_q <= '0;
                da_q        <= '0; da_valid_q <= 1'b0;
                bconst_q    <= '0;
                push_sh_q   <= '0; push_max_q <= '0;
                // §23 D-PUSH: push-descriptor operands are CB-local
                // dynamic state — cleared at primary-begin like the
                // push-constant window.  pdsc_n_q is the store count;
                // stale entries beyond it are unreachable to W_DS0.
                pdsc_n_q    <= '0;
                dr_dynmask_q <= '0;
                dyn_cull_q  <= '0; dyn_ff_q <= 1'b0; dyn_top_q <= 8'd3;
                dyn_dte_q   <= 1'b0; dyn_dwr_q <= 1'b0; dyn_dbn_q <= 1'b0;
                dyn_sten_q  <= 1'b0; dyn_dcmp_q <= '0;
                dyn_rsd_q   <= 1'b0; dyn_dbe_q <= 1'b0; dyn_re_q <= 1'b0;
                dyn_dbc_q   <= '0; dyn_dbk_q <= '0; dyn_dbs_q <= '0;
                dyn_dbmin_q <= '0; dyn_dbmax_q <= 32'h3F80_0000;
                dyn_sfm_q   <= 8'hFF; dyn_sfw_q <= 8'hFF; dyn_sfr_q <= 8'h0;
                dyn_sbm_q   <= 8'hFF; dyn_sbw_q <= 8'hFF; dyn_sbr_q <= 8'h0;
                dyn_sff_q   <= '0; dyn_sfp_q <= '0; dyn_sfd_q <= '0; dyn_sfc_q <= '0;
                dyn_sbf_q   <= '0; dyn_sbp_q <= '0; dyn_sbd_q <= '0; dyn_sbc_q <= '0;
                dyn_stip_fac_q <= 8'd1; dyn_stip_pat_q <= 16'hFFFF;
                dyn_vb_stride_q <= '0; dyn_vb_stride_v_q <= '0;
                view_mask_q <= '0; view_cur_q <= '0; draw_idx_q <= '0;
                dyn_rend_q  <= 1'b0;
                for (int i = 0; i < 8; i++) loc_map_q[i] <= 4'(i);
              end
              rec_n_q <= cr_cpl_i.count[15:0];
              rec_i_q <= '0;
              begin state_q <= StRdReq; state_io_q <= StRdReq; end
            end
          end
          StRdReq: if (cr_req_ready_i) begin state_q <= StRdCpl; state_io_q <= StRdCpl; end
          StRdCpl: if (cr_cpl_valid_i) begin
            if (cr_cpl_i.status != APU_CMDREC_OK) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] rdrec status=%0d idx=%0d bufidx=%0d t=%0t",
                       cr_cpl_i.status, rec_i_q, buf_i_q, $time);
`endif
// pragma translate_on
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              rec_q   <= cr_cpl_i.rec;
              h_i_q   <= '0;
              // G3b-ii: this record's issued works carry no residency
              // pins until a module resolve deposits them
              rec_pin_q <= '0;
              // G1c: clear the pay-walk mode selectors — the dispatch
              // case arms re-arm the one the record needs
              pay_push_q <= 1'b0;
              pay_bind_q <= 1'b0;
              pay_vb_q   <= 1'b0;
              pay_vp_q   <= 1'b0;
              pay_sc_q   <= 1'b0;
              pay_clr_q  <= 1'b0;
              pay_ib_q   <= 1'b0;
              pay_bc_q   <= 1'b0;
              pay_pdesc_q <= 1'b0;
              clr_ok_q   <= 1'b0;
              pay_ret_q  <= StNextBuf;
              xf_for_q   <= 2'd0;
              // per-record indirect state: a submission lost mid-fetch
              // (StUnpReq) can leave ind_q/ind_cnt_q/ind_loop_q set —
              // clear them here so the next record's StXfMemCpl/StDsDone
              // never sees a stale indirect operand or loop.  StRdCpl
              // runs once per record before dispatch re-arms these and
              // never fires inside the multi-draw StDsDone->StIndRd loop.
              ind_q       <= 1'b0;
              ind_cnt_q   <= 1'b0;
              ind_loop_q  <= 1'b0;
              ind_left_q  <= '0;
              begin state_q <= StResReq; state_io_q <= StResReq; end
            end
          end

          // ---- re-resolve stored handles -----------------------------
          StResReq: begin
            if (h_i_q == 3'd4) begin
              begin state_q <= StDispatch; state_io_q <= StDispatch; end
            end else if (rec_q.handle[h_i_q[1:0]] == 32'h0) begin
              h_i_q <= h_i_q + 3'd1;
            end else if (ot_req_valid_o && ot_req_ready_i) begin
              begin state_q <= StResCpl; state_io_q <= StResCpl; end
            end
          end
          StResCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q) begin
              // stale generation / dead object: submission lost
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] resfail ctype=%0d hi=%0d hnd=%08x kind=%0d status=%0d bufidx=%0d t=%0t",
                       rec_q.ctype, h_i_q, rec_q.handle[h_i_q[1:0]],
                       rec_q.kind[h_i_q[1:0]], ot_cpl_q.status,
                       buf_i_q, $time);
`endif
// pragma translate_on
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              h_i_q   <= h_i_q + 3'd1;
              begin state_q <= StResReq; state_io_q <= StResReq; end
            end
          end

          // ---- §7b: record-payload walk (§5a G3b-iii: ObjPay) -------
          StPayReq: if (op_req_ready_i) begin state_q <= StPayCpl; state_io_q <= StPayCpl; end
          StPayCpl: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] pay rd i=%0d imm7=%08x rd=%08x vb=%0d push=%0d st=%0d t=%0t",
                       pay_i_q, rec_q.imm[7], op_cpl_q.rdata, pay_vb_q,
                       pay_push_q, op_cpl_q.status, $time);
`endif
// pragma translate_on
              if (pay_pdesc_q) begin
                pd_ew_idx_q   <= pd_wi_q;
                pd_ew_wdata_q <= op_cpl_q.rdata;
                if (pd_hd_q < 3'd4) begin
                  case (pd_hd_q)
                    3'd0: pd_bind_q <= op_cpl_q.rdata[15:0];
                    3'd1: pd_e0_q   <= op_cpl_q.rdata[15:0];
                    3'd2: pd_cnt_q  <= op_cpl_q.rdata[15:0];
                    default: begin
                      automatic logic [3:0] st_w =
                          (op_cpl_q.rdata inside {32'd6,32'd7,32'd8,32'd9}) ? 4'd6 :
                          (op_cpl_q.rdata <= 32'd3)                         ? 4'd5 :
                          (op_cpl_q.rdata inside {32'd4,32'd5})             ? 4'd2 : 4'd0;
                      pd_type_q  <= op_cpl_q.rdata[7:0];
                      pd_st_q    <= st_w;
                      pd_st_m1_q <= 3'(st_w - 4'd1);
                    end
                  endcase
                  if (pd_hd_q == 3'd3) begin
                    begin state_q <= StPayPdHdr; state_io_q <= StPayPdHdr; end
                  end else begin
                    pd_hd_q <= pd_hd_q + 3'd1;
                    begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                end else begin
                  pd_ew_we_q <= 1'b1;
                  if (pd_wi_q == pd_st_m1_q) begin
                    pd_raw_go_q[0] <= (pd_raw_n_q[5:3] == 3'd0);
                    pd_raw_go_q[1] <= (pd_raw_n_q[5:3] == 3'd1);
                    pd_raw_go_q[2] <= (pd_raw_n_q[5:3] == 3'd2);
                    pd_raw_go_q[3] <= (pd_raw_n_q[5:3] == 3'd3);
                    pd_raw_slot_q  <= pd_raw_n_q[2:0];
                    pd_el_last_q   <= ((pd_el_q + 16'd1) == pd_cnt_q);
                    pd_wr_last_q   <= ((pd_wr_q + 5'd1)  == 5'(rec_q.imm[2]));
                    pd_wi_q        <= 3'd0;
                    begin state_q <= StPayPdCommit; state_io_q <= StPayPdCommit; end
                  end else begin
                    pd_wi_q <= pd_wi_q + 3'd1;
                    begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                end
              end else if (pay_push_q) begin
                // §7b: merge the PushConstants payload into the
                // 64-word shadow at the imm[1] word offset
                push_sh_q[32*(pay_dst_q + pay_i_q[5:0]) +: 32] <=
                    op_cpl_q.rdata;
                if (pay_dst_q + pay_i_q[5:0] + 7'd1 > push_max_q)
                  push_max_q <= pay_dst_q + pay_i_q[5:0] + 7'd1;
              end else if (pay_vb_q) begin
                vb_wdata_q <= op_cpl_q.rdata;
                if (pay_i_q < {2'b0, pay_nset_q}) begin
                  vb_hnd_we_q   <= !pay_vb_slot_q[4];
                  pay_vb_slot_q <= ((pay_i_q + 7'd1) == {2'b0, pay_nset_q})
                                   ? ((rec_q.imm[0] < 32'd16) ? rec_q.imm[0][4:0] : 5'd16)
                                   : (pay_vb_slot_q[4] ? 5'd16 : (pay_vb_slot_q + 5'd1));
                end else if (pay_i_q[0] == pay_nset_q[0]) begin
                  vb_off_we_q <= !pay_vb_slot_q[4];
                end else begin
                  pay_vb_slot_q <= pay_vb_slot_q[4] ? 5'd16 : (pay_vb_slot_q + 5'd1);
                end
              end else if (pay_ib_q) begin
                // G1c: BindIndexBuffer's u64 offset — lo word only
                if (pay_i_q == 7'd0) ib_off_q <= op_cpl_q.rdata;
              end else if (pay_vp_q) begin
                if (pay_vp_idx_q == 4'd0 && pay_vp_sub_q < 3'd6)
                  vp_q[pay_vp_sub_q] <= op_cpl_q.rdata;
                if (pay_vp_sub_q < 3'd6)
                  vp_arr_q[pay_vp_idx_q][pay_vp_sub_q] <= op_cpl_q.rdata;
                if (pay_vp_sub_q == 3'd5) begin
                  pay_vp_sub_q <= 3'd0;
                  pay_vp_idx_q <= pay_vp_idx_q + 4'd1;
                end else begin
                  pay_vp_sub_q <= pay_vp_sub_q + 3'd1;
                end
              end else if (pay_sc_q) begin
                if (pay_vp_idx_q == 4'd0 && pay_vp_sub_q < 3'd4)
                  sc_q[pay_vp_sub_q[1:0]] <= op_cpl_q.rdata;
                if (pay_vp_sub_q < 3'd4)
                  sc_arr_q[pay_vp_idx_q][pay_vp_sub_q[1:0]] <= op_cpl_q.rdata;
                if (pay_vp_sub_q == 3'd3) begin
                  pay_vp_sub_q <= 3'd0;
                  pay_vp_idx_q <= pay_vp_idx_q + 4'd1;
                end else begin
                  pay_vp_sub_q <= pay_vp_sub_q + 3'd1;
                end
              end else if (pay_bc_q) begin
                // G2a: vkCmdSetBlendConstants — four f32 words
                if (pay_i_q < 7'd4)
                  bconst_q[2'(pay_i_q)] <= op_cpl_q.rdata;
              end else if (pay_clr_q) begin
                // word 0 of the walk is clearValueCount; the per-
                // attachment 4-word clear values follow (G2a)
                if (pay_i_q == 7'd0)
                  clr_ok_q <= op_cpl_q.rdata != 32'h0;
                else if (clr_ok_q)
                  clearv_q[6'(pay_i_q - 7'd1)] <= op_cpl_q.rdata;
              end else if (pay_bind_q) begin
                // §12.3 F5 bind stream: {set handle, ndyn} pairs for
                // each bound set, then the call's dynamic-offset
                // words — consumed per set in call order
                if (pay_i_q < {pay_nset_q, 1'b0}) begin
                  if (pay_i_q[0] == 1'b0) begin
                    snap_q.dset[3'(rec_q.imm[1] +
                                    {25'h0, pay_i_q[6:1]})] <=
                        op_cpl_q.rdata;
                  end else begin
                    pay_dnb_q[2'(pay_i_q[6:1])] <=
                        op_cpl_q.rdata[4:0];
                  end
                end else begin
                  if ({2'b0, dyn_bs_w} < pay_nset_q && dyn_bk_w < 5'd16)
                    snap_q.dyn[3'(rec_q.imm[1] + {29'h0, dyn_bs_w})]
                            [dyn_bk_w[3:0]] <= op_cpl_q.rdata;
                end
              end else begin
                snap_q.dset[3'(rec_q.imm[1] + {24'h0, pay_i_q})] <=
                    op_cpl_q.rdata;
              end
              if (pay_pdesc_q) begin
                // D-PUSH: dedicated cursor; state_q was set by the
                // decode branch (StPayReq / pay_ret_q / StUnpReq)
                pd_cur_q <= pd_cur_q + 10'd1;
              end else begin
                pay_i_q <= pay_i_q + 7'd1;
                begin state_q <= pay_i_q + 7'd1 >= pay_n_q
                           ? pay_ret_q : StPayReq; state_io_q <= pay_i_q + 7'd1 >= pay_n_q
                           ? pay_ret_q : StPayReq; end
              end
            end
          end

          // ---- §23 D-PUSH stage 2: operand resolve ------------------
          // Walk pd_raw_q; buffer dtype 6/7 resolve handle->bind_mem->
          // bound memory into {mh,eb,esz,ok}.  EVERY failure (objtab
          // miss/gen/kind, illegal bounds, non-buffer dtype) stores a
          // fail-closed ok=0 operand — model elok=0 parity, never a
          // device-lost (a bad descriptor is a null operand).
          StPdRes: begin
            if (pd_ri_q >= pd_raw_n_q) begin
              begin state_q <= StPdDone; state_io_q <= StPdDone; end
            end else begin
              pd_rbd_q <= pd_raw_bind_q[pd_ri_q[4:0]];
              pd_rel_q <= pd_raw_el_q[pd_ri_q[4:0]];
              pd_rty_q <= pd_raw_ty_q[pd_ri_q[4:0]][7:0];
              // buffer-backed dtypes 6-9 (uniform/storage buffer +
              // dynamic variants) share the 6-word VkBuffer layout and
              // resolve identically.  Image dtypes 0-3 stage the 5-word
              // VkDescriptorImageInfo {sampler u64, imageView u64,
              // imageLayout u32} and take the StPdImg* chain; texel
              // 4-5 (model-rejected) and anything else fail closed.
              if (pd_raw_ty_q[pd_ri_q[4:0]][7:0] inside
                  {8'd6, 8'd7, 8'd8, 8'd9}) begin
                pd_is_img_q <= 1'b0;
                pd_buf_q <= {pd_raw_w1_q[pd_ri_q[4:0]], pd_raw_w0_q[pd_ri_q[4:0]]};
                pd_off_q <= {pd_raw_w3_q[pd_ri_q[4:0]], pd_raw_w2_q[pd_ri_q[4:0]]};
                pd_rng_q <= {pd_raw_w5_q[pd_ri_q[4:0]], pd_raw_w4_q[pd_ri_q[4:0]]};
                begin state_q <= StPdBufReq; state_io_q <= StPdBufReq; end
              end else if (pd_raw_ty_q[pd_ri_q[4:0]][7:0] <= 8'd3) begin
                pd_is_img_q <= 1'b1;
                // {smp u64, view u64, layout u32}: sampler = {w1,w0},
                // view = {w3,w2}, layout word w4 unused (matches
                // vnfront StUpdImgRd).  iw[] clears; iw[0] carries the
                // dtype kind now and gains the base-mip width later.
                pd_smp_q <= {pd_raw_w1_q[pd_ri_q[4:0]],
                             pd_raw_w0_q[pd_ri_q[4:0]]};
                pd_vwh_q <= {pd_raw_w3_q[pd_ri_q[4:0]],
                             pd_raw_w2_q[pd_ri_q[4:0]]};
                pd_iw_q  <= '{default: '0};
                pd_iw_q[0] <= {16'h0, 7'h0, 1'b0,
                               pd_raw_ty_q[pd_ri_q[4:0]][7:0]};
                // extent regs start clean — a pure SAMPLER (dtype 0)
                // never reaches the image/memory resolve, so these stay
                // 0 and the record commits mh=eb=es=0 like vnfront.
                pd_img_bo_q <= '0; pd_img_mg_q <= '0; pd_img_ms_q <= '0;
                pd_ilay_q   <= '0; pd_ioff_q <= '0;
                pd_iwm_q    <= '0; pd_ihm_q <= '0;
                // SAMPLER(0) resolves the sampler pair only; the image
                // types walk view->image->mip->memory first.
                begin state_q <= (pd_raw_ty_q[pd_ri_q[4:0]][7:0] == 8'd0)
                           ? StPdSmpReq : StPdVwReq; state_io_q <= (pd_raw_ty_q[pd_ri_q[4:0]][7:0] == 8'd0)
                           ? StPdSmpReq : StPdVwReq; end
              end else begin
                pd_is_img_q <= 1'b0;
                begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
              end
            end
          end
          StPdBufReq: if (ot_req_ready_i) begin state_q <= StPdBufCpl; state_io_q <= StPdBufCpl; end
          StPdBufCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE ||
                |ot_cpl_q.entry.size[63:32]) begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end else begin
              pd_boff_q <= ot_cpl_q.entry.bind_offset;
              pd_bsz_q  <= ot_cpl_q.entry.size;
              pd_mg_q   <= ot_cpl_q.entry.bind_mem[31:16];
              pd_ms_q   <= ot_cpl_q.entry.bind_mem[15:0];
              begin state_q <= StPdMemReq; state_io_q <= StPdMemReq; end
            end
          end
          StPdMemReq: if (ot_req_ready_i) begin state_q <= StPdMemCpl; state_io_q <= StPdMemCpl; end
          StPdMemCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_q.status == APU_OBJTAB_OK && pd_leg_w) begin
              // §23 D-PUSH: append into the CB-local push-operand store.
              // pdsc_n_q is the running append cursor/count across ALL
              // push commands in this buffer (later pushes append; the
              // W_DS0 consumer picks the last match per key).  Capped at
              // 32 (= profile maxPushDescriptors); overflow drops the
              // store but the resolve walk still drains cleanly.
              if (pdsc_n_q < 6'd32) begin
                pdsc_set_q[pdsc_n_q[4:0]]  <= rec_q.imm[1][7:0];
                pdsc_bind_q[pdsc_n_q[4:0]] <= pd_rbd_q[15:0];
                pdsc_el_q[pdsc_n_q[4:0]]   <= pd_rel_q[15:0];
                pdsc_ty_q[pdsc_n_q[4:0]]   <= pd_rty_q;
                pdsc_mh_q[pdsc_n_q[4:0]]   <= pd_mh_w;
                pdsc_eb_q[pdsc_n_q[4:0]]   <= pd_eb_w;
                pdsc_es_q[pdsc_n_q[4:0]]   <= pd_es_w;
                pdsc_ok_q[pdsc_n_q[4:0]]   <= 1'b1;
                pdsc_n_q <= pdsc_n_q + 6'd1;
              end
              pd_ri_q <= pd_ri_q + 6'd1;
              begin state_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                         ? StPdDone : StPdRes; state_io_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                         ? StPdDone : StPdRes; end
            end else begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end
          end
          StPdOk0: begin
            // fail-closed null operand (model elok=0): same append slot.
            if (pdsc_n_q < 6'd32) begin
              pdsc_set_q[pdsc_n_q[4:0]]  <= rec_q.imm[1][7:0];
              pdsc_bind_q[pdsc_n_q[4:0]] <= pd_rbd_q[15:0];
              pdsc_el_q[pdsc_n_q[4:0]]   <= pd_rel_q[15:0];
              pdsc_ty_q[pdsc_n_q[4:0]]   <= pd_rty_q;
              pdsc_mh_q[pdsc_n_q[4:0]]   <= '0;
              pdsc_eb_q[pdsc_n_q[4:0]]   <= '0;
              pdsc_es_q[pdsc_n_q[4:0]]   <= '0;
              pdsc_ok_q[pdsc_n_q[4:0]]   <= 1'b0;
              pdsc_n_q <= pdsc_n_q + 6'd1;
            end
            pd_ri_q <= pd_ri_q + 6'd1;
            begin state_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                       ? StPdDone : StPdRes; state_io_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                       ? StPdDone : StPdRes; end
          end
          StPdDone: begin
            begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
          end

          // ---- §23 D-PUSH image arm: view->image->mip->memory->sampler
          // Mirrors vnfront StUpdImg*; every miss/kind/gen/usage failure
          // drops to StPdOk0 (fail-closed ok=0, model elok=0 parity).
          StPdVwReq: if (ot_req_ready_i) begin state_q <= StPdVwCpl; state_io_q <= StPdVwCpl; end
          StPdVwCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q) begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end else begin
              pd_vw_q  <= ot_cpl_q.entry.aux;
              begin state_q <= StPdImgReq; state_io_q <= StPdImgReq; end
            end
          end
          StPdImgReq: if (ot_req_ready_i) begin state_q <= StPdImgCpl; state_io_q <= StPdImgCpl; end
          StPdImgCpl: if (ot_cpl_va_q) begin
            // image entry: kind, a bound memory slot, and usage covering
            // the descriptor type (STORAGE_IMAGE bit3, sampled bit2)
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.kind != 6'(APU_VN_KIND_VK_IMAGE) ||
                ot_cpl_q.entry.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE ||
                pd_iuse_bad_w) begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end else begin
              pd_img_bo_q <= ot_cpl_q.entry.bind_offset[31:0];
              pd_img_mg_q <= ot_cpl_q.entry.bind_mem[31:16];
              pd_img_ms_q <= ot_cpl_q.entry.bind_mem[15:0];
              // layer_bytes was baked into state[18:0]<<6 at create
              pd_ilay_q   <= {7'h0, ot_cpl_q.entry.state[18:0], 6'h0};
              // seed the mip walk at level 0, capture target = the
              // view's baseMip (vw[31:28]); nm = image mipLevels
              pd_im_q   <= '0;
              pd_in_q   <= 5'(ot_cpl_q.entry.aux[44:40]);
              pd_it_q   <= {1'b0, pd_vw_q[31:28]};
              pd_ia_q   <= '0;
              pd_iw16_q <= ot_cpl_q.entry.aux[15:0];
              pd_ih16_q <= ot_cpl_q.entry.aux[31:16];
              pd_ifmt_q <= ot_cpl_q.entry.aux[39:32];
              begin state_q <= StPdMip0; state_io_q <= StPdMip0; end
            end
          end
          StPdMip0: begin
            pd_cwm_q     <= pd_cwm_w;
            pd_chm_q     <= pd_chm_w;
            pd_cpl_q     <= pd_cpl_w;
            pd_is_tgt_q  <= (pd_im_q == pd_it_q);
            pd_is_done_q <= ((pd_im_q + 5'd1) >= pd_in_q);
            begin state_q <= StPdMip; state_io_q <= StPdMip; end
          end
          StPdMip: begin
            if (pd_is_tgt_q) begin
              pd_ioff_q <= pd_ia_q;
              pd_iwm_q  <= pd_cwm_q;
              pd_ihm_q  <= pd_chm_q;
            end
            if (pd_is_done_q) begin
              begin state_q <= StPdIMemReq; state_io_q <= StPdIMemReq; end
            end else begin
              pd_ia_q <= pd_ia_q + pd_cpl_q;
              pd_im_q <= pd_im_q + 5'd1;
              begin state_q <= StPdMip0; state_io_q <= StPdMip0; end
            end
          end
          StPdIMemReq: if (ot_req_ready_i) begin state_q <= StPdIMemCpl; state_io_q <= StPdIMemCpl; end
          StPdIMemCpl: if (ot_cpl_va_q) begin
            // bound memory: kind, live generation, backed aperture —
            // mirrors vnfront StUpdImgMC (no explicit extent bound; the
            // record's eb/es are consumed by W_TX).
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.kind !=
                    6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
                ot_cpl_q.entry.gen != pd_img_mg_q ||
                ot_cpl_q.entry.aux[63:32] == APU_MEM_UNBACKED) begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end else begin
              // record w2={width@baseMip,flags0,kind}, w3={dim,mips,fmt,
              // height@baseMip}, w4={0,swz,layers}; sampler words w5/w6
              // fill at StPdSmpCpl for COMBINED/SAMPLER, stay 0 else.
              pd_iw_q[0] <= {pd_iwm_q, 7'h0, 1'b0, pd_rty_q[7:0]};
              pd_iw_q[1] <= {{1'b0, pd_vw_q[58:56], pd_vw_q[35:32]},
                             pd_ifmt_q, pd_ihm_q};
              pd_iw_q[2] <= {4'h0, pd_vw_q[27:16],
                             16'({pd_vw_q[63:62], pd_vw_q[55:46]})};
              if (pd_rty_q[7:0] == 8'd1) begin
                begin state_q <= StPdSmpReq; state_io_q <= StPdSmpReq; end   // COMBINED_IMAGE_SAMPLER
              end else begin
                pd_iw_q[3] <= '0;
                pd_iw_q[4] <= '0;
                begin state_q <= StPdImgOk; state_io_q <= StPdImgOk; end
              end
            end
          end
          StPdSmpReq: if (ot_req_ready_i) begin state_q <= StPdSmpCpl; state_io_q <= StPdSmpCpl; end
          StPdSmpCpl: if (ot_cpl_va_q) begin
            // sampler resolved: record w5/w6 = its packed aux
            if (ot_cpl_q.status == APU_OBJTAB_OK) begin
              pd_iw_q[3] <= ot_cpl_q.entry.aux[31:0];
              pd_iw_q[4] <= ot_cpl_q.entry.aux[63:32];
              begin state_q <= StPdImgOk; state_io_q <= StPdImgOk; end
            end else begin
              begin state_q <= StPdOk0; state_io_q <= StPdOk0; end
            end
          end
          // image commit: same append slot as the buffer ok path; the
          // beat's pd_ok_w fires on this state and packs {eb,mid,es,mh}
          // from the resolved image fields.
          StPdImgOk: begin
            if (pdsc_n_q < 6'd32) begin
              pdsc_set_q[pdsc_n_q[4:0]]  <= rec_q.imm[1][7:0];
              pdsc_bind_q[pdsc_n_q[4:0]] <= pd_rbd_q[15:0];
              pdsc_el_q[pdsc_n_q[4:0]]   <= pd_rel_q[15:0];
              pdsc_ty_q[pdsc_n_q[4:0]]   <= pd_rty_q;
              pdsc_mh_q[pdsc_n_q[4:0]]   <= pd_imh_w;
              pdsc_eb_q[pdsc_n_q[4:0]]   <= pd_ieb_w;
              pdsc_es_q[pdsc_n_q[4:0]]   <= pd_ies_w;
              pdsc_ok_q[pdsc_n_q[4:0]]   <= 1'b1;
              pdsc_n_q <= pdsc_n_q + 6'd1;
            end
            pd_ri_q <= pd_ri_q + 6'd1;
            begin state_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                       ? StPdDone : StPdRes; state_io_q <= (pd_ri_q + 6'd1 >= pd_raw_n_q)
                       ? StPdDone : StPdRes; end
          end

          // ---- dispatch ----------------------------------------------
          StDispatch: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] cmd ri=%0d ctype=%0d h0=%08x h1=%08x bufidx=%0d t=%0t",
                     rec_i_q, rec_q.ctype, rec_q.handle[0], rec_q.handle[1],
                     buf_i_q, $time);
`endif
// pragma translate_on
            case (rec_cls(rec_q.ctype))
              APU_CMDEXEC_CLS_STATE: begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                case (rec_q.ctype)
                  APU_VN_TYPE_VK_CMD_BIND_PIPELINE_EXT: begin
                    snap_q.pipeline <= rec_q.handle[0];
                  end
                  APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT,
                  APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_2_EXT: begin
                    pay_i_q    <= '0;
                    pay_push_q <= 1'b0;
                    pay_dst_q  <= '0;
                    pay_bind_q <= 1'b1;
                    pay_dnb_q  <= '0;
                    pay_nset_q <= bds_nset_w;
                    pay_n_q    <= {1'b0, bds_nset_w, 1'b0} + bds_ndyn_w;
                    for (int i = 0; i < 8; i++)
                      if (rec_q.imm[1] + 32'(i) < 32'd8 &&
                          32'(i) < rec_q.imm[2])
                        snap_q.dyn[3'(rec_q.imm[1] + 32'(i))] <= '0;
                    if (rec_q.imm[1] < 32'd8 && rec_q.imm[2] != 32'h0)
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_EXT,
                  APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_2_EXT: begin
                    snap_q.vtx    <= rec_q.handle[0];
                    pay_vb_q      <= 1'b1;
                    pay_ret_q     <= StNextBuf;
                    pay_i_q       <= '0;
                    pay_vb_slot_q <= (rec_q.imm[0] < 32'd16) ? rec_q.imm[0][4:0] : 5'd16;
                    pay_nset_q    <= 5'(rec_q.imm[1]);
                    pay_n_q       <= {rec_q.imm[1][5:0], 1'b0} + rec_q.imm[1][6:0];
                    if (rec_q.imm[1] != 32'h0) begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_EXT,
                  APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_2_EXT: begin
                    snap_q.ibo <= rec_q.handle[0];
                    ib_hnd_q   <= rec_q.handle[0];
                    pay_ib_q   <= 1'b1;
                    pay_ret_q  <= StNextBuf;
                    pay_i_q    <= '0;
                    pay_n_q    <= 7'd2;
                    ib_type_q  <= (rec_q.imm[0] == 32'd1000265000)
                                  ? 2'd3 : (2'(rec_q.imm[0][1:0]) + 2'd1);
                    begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT,
                  APU_VN_TYPE_VK_CMD_SET_VIEWPORT_WITH_COUNT_EXT: begin
                    snap_q.vp    <= rec_q.imm[0];
                    pay_vp_q     <= 1'b1;
                    pay_ret_q    <= StNextBuf;
                    pay_i_q      <= '0;
                    pay_vp_idx_q <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT))
                                    ? rec_q.imm[0][3:0] : 4'd0;
                    pay_vp_sub_q <= 3'd0;
                    vp_cnt_q     <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT))
                                    ? ((rec_q.imm[1] > 32'd16) ? 4'd15 : 4'(rec_q.imm[1] - 32'd1))
                                    : ((rec_q.imm[0] > 32'd16) ? 4'd15 : 4'(rec_q.imm[0] - 32'd1));
                    pay_n_q      <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT))
                                    ? ((rec_q.imm[1] > 32'd16) ? 7'd96 : ({rec_q.imm[1][4:0], 2'b0} + {1'b0, rec_q.imm[1][4:0], 1'b0}))
                                    : ((rec_q.imm[0] > 32'd16) ? 7'd96 : ({rec_q.imm[0][4:0], 2'b0} + {1'b0, rec_q.imm[0][4:0], 1'b0}));
                    if ((rec_q.ctype == APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT &&
                         rec_q.imm[0] == 32'h0 && rec_q.imm[1] != 32'h0) ||
                        (rec_q.ctype == APU_VN_TYPE_VK_CMD_SET_VIEWPORT_WITH_COUNT_EXT &&
                         rec_q.imm[0] != 32'h0))
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT,
                  APU_VN_TYPE_VK_CMD_SET_SCISSOR_WITH_COUNT_EXT: begin
                    snap_q.sc    <= rec_q.imm[0];
                    pay_sc_q     <= 1'b1;
                    pay_ret_q    <= StNextBuf;
                    pay_i_q      <= '0;
                    pay_vp_idx_q <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT))
                                    ? rec_q.imm[0][3:0] : 4'd0;
                    pay_vp_sub_q <= 3'd0;
                    pay_n_q      <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT))
                                    ? ((rec_q.imm[1] > 32'd16) ? 7'd64 : {rec_q.imm[1][4:0], 2'b0})
                                    : ((rec_q.imm[0] > 32'd16) ? 7'd64 : {rec_q.imm[0][4:0], 2'b0});
                    if ((rec_q.ctype == APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT &&
                         rec_q.imm[0] == 32'h0 && rec_q.imm[1] != 32'h0) ||
                        (rec_q.ctype == APU_VN_TYPE_VK_CMD_SET_SCISSOR_WITH_COUNT_EXT &&
                         rec_q.imm[0] != 32'h0))
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_EXT,
                  APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_2_EXT: begin
                    snap_q.push      <= rec_q.imm[0][15:0];
                    snap_q.push_base <= rec_q.imm[7][15:0];
                    snap_q.push_len  <= rec_q.imm[2][15:0];
                    pay_i_q    <= '0;
                    pay_push_q <= 1'b1;
                    pay_bind_q <= 1'b0;
                    pay_dst_q  <= 6'(rec_q.imm[1] >> 2);
                    pay_n_q    <= rec_q.imm[1] >= 32'd256
                                  ? 7'd0
                                  : (rec_q.imm[2] >> 2) >
                                    32'd64 - (rec_q.imm[1] >> 2)
                                    ? 7'(32'd64 - (rec_q.imm[1] >> 2))
                                    : 7'(rec_q.imm[2] >> 2);
                    if (rec_q.imm[1] < 32'd256 && rec_q.imm[2] >= 32'd4)
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_SET_BLEND_CONSTANTS_EXT: begin
                    pay_bc_q  <= 1'b1;
                    pay_i_q   <= '0;
                    pay_n_q   <= 7'd4;
                    pay_ret_q <= StNextBuf;
                    begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  // Vulkan 1.0 + 1.3 + 1.4 dynamic state setters
                  APU_VN_TYPE_VK_CMD_SET_LINE_WIDTH_EXT: begin
                    dyn_lw_q <= rec_q.imm[0];
                  end
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_BIAS_EXT: begin
                    dyn_dbc_q <= rec_q.imm[0];
                    dyn_dbk_q <= rec_q.imm[1];
                    dyn_dbs_q <= rec_q.imm[2];
                  end
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_BOUNDS_EXT: begin
                    dyn_dbmin_q <= rec_q.imm[0];
                    dyn_dbmax_q <= rec_q.imm[1];
                  end
                  APU_VN_TYPE_VK_CMD_SET_STENCIL_COMPARE_MASK_EXT: begin
                    if (rec_q.imm[0][0]) dyn_sfm_q <= rec_q.imm[1][7:0];
                    if (rec_q.imm[0][1]) dyn_sbm_q <= rec_q.imm[1][7:0];
                  end
                  APU_VN_TYPE_VK_CMD_SET_STENCIL_WRITE_MASK_EXT: begin
                    if (rec_q.imm[0][0]) dyn_sfw_q <= rec_q.imm[1][7:0];
                    if (rec_q.imm[0][1]) dyn_sbw_q <= rec_q.imm[1][7:0];
                  end
                  APU_VN_TYPE_VK_CMD_SET_STENCIL_REFERENCE_EXT: begin
                    if (rec_q.imm[0][0]) dyn_sfr_q <= rec_q.imm[1][7:0];
                    if (rec_q.imm[0][1]) dyn_sbr_q <= rec_q.imm[1][7:0];
                  end
                  APU_VN_TYPE_VK_CMD_SET_CULL_MODE_EXT:
                    dyn_cull_q <= rec_q.imm[0][1:0];
                  APU_VN_TYPE_VK_CMD_SET_FRONT_FACE_EXT:
                    dyn_ff_q   <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_PRIMITIVE_TOPOLOGY_EXT:
                    dyn_top_q  <= rec_q.imm[0][7:0];
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_TEST_ENABLE_EXT:
                    dyn_dte_q  <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_WRITE_ENABLE_EXT:
                    dyn_dwr_q  <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_COMPARE_OP_EXT:
                    dyn_dcmp_q <= rec_q.imm[0][2:0];
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_BOUNDS_TEST_ENABLE_EXT:
                    dyn_dbn_q  <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_STENCIL_TEST_ENABLE_EXT:
                    dyn_sten_q <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_STENCIL_OP_EXT: begin
                    if (rec_q.imm[0][0]) begin
                      dyn_sff_q <= rec_q.imm[1][2:0];
                      dyn_sfp_q <= rec_q.imm[2][2:0];
                      dyn_sfd_q <= rec_q.imm[3][2:0];
                      dyn_sfc_q <= rec_q.imm[4][2:0];
                    end
                    if (rec_q.imm[0][1]) begin
                      dyn_sbf_q <= rec_q.imm[1][2:0];
                      dyn_sbp_q <= rec_q.imm[2][2:0];
                      dyn_sbd_q <= rec_q.imm[3][2:0];
                      dyn_sbc_q <= rec_q.imm[4][2:0];
                    end
                  end
                  APU_VN_TYPE_VK_CMD_SET_RASTERIZER_DISCARD_ENABLE_EXT:
                    dyn_rsd_q <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_DEPTH_BIAS_ENABLE_EXT:
                    dyn_dbe_q <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_PRIMITIVE_RESTART_ENABLE_EXT:
                    dyn_re_q  <= rec_q.imm[0][0];
                  APU_VN_TYPE_VK_CMD_SET_LINE_STIPPLE_EXT: begin
                    dyn_stip_fac_q <= rec_q.imm[0][7:0];
                    dyn_stip_pat_q <= rec_q.imm[1][15:0];
                  end
                  APU_VN_TYPE_VK_CMD_SET_DEVICE_MASK_EXT,
                  APU_VN_TYPE_VK_CMD_SET_RENDERING_ATTACHMENT_LOCATIONS_EXT,
                  APU_VN_TYPE_VK_CMD_SET_RENDERING_INPUT_ATTACHMENT_INDICES_EXT: ;
                  APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_EXT,
                  APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_2_EXT: begin
                    // §23 D-PUSH: decode the nested VkWriteDescriptorSet
                    // pay stream into pd_raw_q, then resolve each element
                    // into the pdsc_* overlay store.  Legality (model
                    // parity): bindPoint==0, set<4, 0<writeCount<=16 —
                    // gated by the StPayReq route below; illegal no-ops.
                    pay_pdesc_q <= 1'b1;
                    pd_cur_q    <= '0;
                    pd_wr_q     <= '0;
                    pd_hd_q     <= '0;
                    pd_el_q     <= '0;
                    pd_wi_q     <= '0;
                    pd_raw_n_q  <= '0;
                    pd_ri_q     <= '0;
                    // pdsc_n_q is NOT reset here — it is the CB-local
                    // append cursor that accumulates across push
                    // commands (cleared only at primary-begin/reset).
                    pay_ret_q   <= StPdRes;
                    if (rec_q.imm[0] == 32'h0 && rec_q.imm[1] < 32'd4 &&
                        rec_q.imm[2] != 32'h0 && rec_q.imm[2] <= 32'd16)
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                  end
                  APU_VN_TYPE_VK_CMD_BEGIN_RENDERING_EXT: begin
                    snap_q.rp_active <= 1'b1;
                    snap_q.subpass   <= '0;
                    ca_valid_q       <= '0;
                    da_valid_q       <= 1'b0;
                    dyn_rend_q       <= 1'b1;
                    view_mask_q      <= rec_q.imm[6];
                    view_cur_q       <= '0;
                    for (int i = 0; i < 8; i++) loc_map_q[i] <= 4'(i);
                  end
                  APU_VN_TYPE_VK_CMD_END_RENDERING_EXT: begin
                    snap_q.rp_active <= 1'b0;
                    dyn_rend_q       <= 1'b0;
                    view_mask_q      <= '0;
                  end
                  APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_EXT,
                  APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_2_EXT: begin
                    snap_q.rp_active <= 1'b1;
                    snap_q.subpass   <= '0;
                    ca_valid_q       <= '0;
                    da_valid_q       <= 1'b0;
                    clearv_q  <= '0;
                    att_ld_q  <= '0;
                    att_img_q <= '0;
                    pay_clr_q <= 1'b1;
                    pay_ret_q <= StBrpRpReq;
                    pay_i_q   <= '0;
                    pay_n_q   <= 7'd1 + 7'(rec_q.imm[4] > 32'd10 ? 32'd40 : rec_q.imm[4] << 2);
                    if (rec_q.handle[0] == 32'h0 || rec_q.handle[1] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin
                      begin state_q <= StPayReq; state_io_q <= StPayReq; end
                    end
                  end
                  APU_VN_TYPE_VK_CMD_NEXT_SUBPASS_EXT,
                  APU_VN_TYPE_VK_CMD_NEXT_SUBPASS_2_EXT: begin
                    begin state_q <= StNextSubpass; state_io_q <= StNextSubpass; end
                  end
                  APU_VN_TYPE_VK_CMD_END_RENDER_PASS_EXT,
                  APU_VN_TYPE_VK_CMD_END_RENDER_PASS_2_EXT:
                    snap_q.rp_active <= 1'b0;
                  APU_VN_TYPE_VK_CMD_RESET_QUERY_POOL_EXT: begin
                    qry_op_q   <= 3'd0;
                    qry_pool_q <= rec_q.handle[0];
                    qry_i_q    <= rec_q.imm[0];
                    qry_n_q    <= rec_q.imm[1];
                    if (qspare_bad || rec_q.handle[0] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_EXT: begin
                    qry_op_q   <= 3'd1;
                    qry_pool_q <= rec_q.handle[0];
                    qry_i_q    <= rec_q.imm[1];
                    qry_n_q    <= 32'h0;
                    if (qspare_bad || rec_q.handle[0] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  APU_VN_TYPE_VK_CMD_WRITE_TIMESTAMP_2_EXT: begin
                    qry_op_q   <= 3'd1;
                    qry_pool_q <= rec_q.handle[0];
                    qry_i_q    <= rec_q.imm[0];
                    qry_n_q    <= 32'h0;
                    if (qspare_bad || rec_q.handle[0] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  APU_VN_TYPE_VK_CMD_BEGIN_QUERY_EXT,
                  APU_VN_TYPE_VK_CMD_BEGIN_QUERY_INDEXED_EXT_EXT: begin
                    qry_op_q   <= 3'd2;
                    qry_pool_q <= rec_q.handle[0];
                    qry_i_q    <= rec_q.imm[0];
                    qry_n_q    <= rec_q.imm[1];
                    if (qspare_bad || rec_q.handle[0] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  APU_VN_TYPE_VK_CMD_END_QUERY_EXT,
                  APU_VN_TYPE_VK_CMD_END_QUERY_INDEXED_EXT_EXT: begin
                    qry_op_q   <= 3'd3;
                    qry_pool_q <= rec_q.handle[0];
                    qry_i_q    <= rec_q.imm[0];
                    qry_n_q    <= rec_q.imm[1];
                    if (qspare_bad || rec_q.handle[0] == 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  APU_VN_TYPE_VK_CMD_COPY_QUERY_POOL_RESULTS_EXT: begin
                    qry_op_q    <= 3'd4;
                    qry_pool_q  <= rec_q.handle[0];
                    cp_buf_q    <= rec_q.handle[1];
                    cp_first_q  <= rec_q.imm[0];
                    cp_count_q  <= rec_q.imm[1];
                    cp_flags_q  <= rec_q.imm[2];
                    cp_dstoff_q <= {rec_q.imm[4], rec_q.imm[3]};
                    cp_stride_q <= {rec_q.imm[6], rec_q.imm[5]};
                    if (rec_q.imm[7] != 32'h0 ||
                        (rec_q.imm[2] & ~32'h0000_0009) != 32'h0 ||
                        rec_q.handle[0] == 32'h0 ||
                        rec_q.handle[1] == 32'h0 ||
                        rec_q.handle[2] != 32'h0 ||
                        rec_q.handle[3] != 32'h0) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin state_q <= StQryLk; state_io_q <= StQryLk; end
                  end
                  default: ;
                endcase
              end
              APU_CMDEXEC_CLS_WORK: begin
                if (rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT) ||
                    rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT)) begin
                  // §7b/5a-ii: no bound pipeline -> DEVICE_LOST, no
                  // dispatch is issued.  §5a G3b-iii: DispatchBase
                  // assembles identically — its imm carries
                  // {baseX,Y,Z} at [0..2] and {gx,gy,gz} at [3..5],
                  // which shcore decodes directly
                  if (snap_q.pipeline == 32'h0) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    desc_q  <= '{default: '0};
                    begin state_q <= StDsPipeReq; state_io_q <= StDsPipeReq; end
                  end
                end else if (rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DISPATCH_INDIRECT_EXT)) begin
                  // §5a G3b-iii: fetch the 12-byte
                  // VkDispatchIndirectCommand from the bound buffer
                  // (record handle[0]) at aperture offset imm[2:3]
                  if (snap_q.pipeline == 32'h0) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    ind_q     <= 1'b1;
                    ind_idx_q <= 1'b0;
                    xf_for_q  <= 2'd0;
                    xf_opnd_q <= 2'd0;
                    begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
                  end
                end else if (rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT) ||
                    rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT) ||
                    rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT) ||
                    rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT)) begin
                  // a draw is legal only inside an active render-pass
                  // instance — attachment count is irrelevant (a
                  // no-attachment pass still rasterizes for queries)
                  if (snap_q.pipeline == 32'h0 || !snap_q.rp_active) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else if (rec_q.imm[0] == 32'h0) begin
                    // non-Count: imm[0]=drawCount; Count: maxDrawCount —
                    // either way a zero bound means no draws can issue
                    begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                  end else begin
                    ind_q     <= 1'b1;
                    ind_idx_q <= (rec_q.ctype ==
                        32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT) ||
                        rec_q.ctype ==
                        32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT));
                    // Count variants resolve the countBuffer (handle[1])
                    // after the commands buffer before any draw fetch
                    ind_cnt_q <= rec_is_cnt_draw;
                    xf_for_q  <= 2'd0;
                    xf_opnd_q <= 2'd0;
                    begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
                  end
                end else if (rec_q.ctype ==
                    32'(APU_VN_TYPE_VK_CMD_EXECUTE_COMMANDS_EXT)) begin
                  // §5a G3b-iii: one-deep {cbd,cursor} stack — the
                  // primary suspends while each listed secondary runs
                  // to its own count; dynamic state deliberately does
                  // NOT restore on the pop
                  if (sec_v_q) begin
                    // a secondary inside a secondary: beyond the
                    // settled one-deep stack
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else if (rec_q.imm[0] == 32'h0) begin
                    begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                  end else begin
                    sec_v_q   <= 1'b1;
                    sec_cbd_q <= cur_cbd_q;
                    sec_payb_q <= rec_q.imm[7];
                    sec_ri_q  <= rec_i_q;
                    sec_rn_q  <= rec_n_q;
                    sxc_i_q   <= '0;
                    sxc_n_q   <= 16'(rec_q.imm[0]);
                    begin state_q <= StXcFetch; state_io_q <= StXcFetch; end
                  end
                end else if (rec_is_draw) begin
                  if (snap_q.pipeline == 32'h0 || !snap_q.rp_active) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    begin state_q <= StDispDraw; state_io_q <= StDispDraw; end
                  end
                end else if (work_is_xfer) begin
                  // §12.3 C/5a: resolve the operands before issue
                  xf_opnd_q <= 1'b0;
                  begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
                end else begin
                  begin state_q <= StWork; state_io_q <= StWork; end
                end
              end
              APU_CMDEXEC_CLS_BARRIER: begin
                // §5a G3b-iii + sync2: 0 plain barrier, 1 SetEvent(2),
                // 2 ResetEvent(2), 3 WaitEvents(2)
                bar_act_q <=
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_EVENT_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_SET_EVENT_2_EXT))   ? 2'd1 :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESET_EVENT_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_RESET_EVENT_2_EXT)) ? 2'd2 :
                    (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_WAIT_EVENTS_EXT) ||
                     rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_WAIT_EVENTS_2_EXT)) ? 2'd3 :
                                                                               2'd0;
                begin state_q <= StDrain; state_io_q <= StDrain; end
              end
              default:                  begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
            endcase
          end
          StDispDraw: begin
            desc_q              <= '{default: '0};
            rd_q.op             <= APU_RAST_OP_DRAW;
            rd_q.ca             <= ca_q;
            rd_q.ca_valid       <= ca_valid_q;
            rd_q.da             <= da_q;
            rd_q.da_valid       <= da_valid_q;
            rd_q.vp             <= '{x: vp_q[0], y: vp_q[1],
                                     w: vp_q[2], h: vp_q[3],
                                     minz: vp_q[4], maxz: vp_q[5]};
            rd_q.sc_x           <= sc_q[0][15:0];
            rd_q.sc_y           <= sc_q[1][15:0];
            rd_q.sc_w           <= sc_q[2][15:0];
            rd_q.sc_h           <= sc_q[3][15:0];
            rd_q.vb_base        <= '0;
            rd_q.vb_size        <= '0;
            rd_q.vb_stride      <= '0;
            rd_q.vb_rate        <= '0;
            rd_q.attr           <= '0;
            rd_q.ib_base        <= '0;
            rd_q.ib_size        <= '0;
            rd_q.ib_type        <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT))
                                   ? ib_type_q : 2'd0;
            rd_q.vertex_count   <= rec_q.imm[0];
            rd_q.instance_count <= rec_q.imm[1];
            rd_q.first_vertex   <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT))
                                   ? 32'h0 : rec_q.imm[2];
            rd_q.first_index    <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT))
                                   ? rec_q.imm[2] : 32'h0;
            rd_q.vertex_offset  <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT))
                                   ? rec_q.imm[3] : 32'h0;
            rd_q.first_instance <= (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT))
                                   ? rec_q.imm[4] : rec_q.imm[3];
            begin state_q <= StDsPipeReq; state_io_q <= StDsPipeReq; end
          end
          StWork: if (pinq_full && unpq_full) begin
            unp_ret_q <= StWork;
            unp_ph_q  <= 1'b0;
            begin state_q <= StUnpD; state_io_q <= StUnpD; end
          end else if (work_ready_i && !pinq_full) begin
            if (!(work_done_i && outst_q != 8'h0))
              outst_q <= outst_q + 8'h1;
            begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
          end

          // ---- §7b/5a-ii + §12.3 F5: dispatch assembly ---------------
          // pipeline -> {ObjPay module block, pipeline-layout
          // {slot,gen}}; G3b-ii: slots are a residency cache — the
          // module {handle,park} words are read from the pipeline's
          // ObjPay block (w0/1 compute, w44..47 graphics) and
          // resolved through the shcore manager (LOOKUP/FILL)
          StDsPipeReq: if (ot_req_ready_i) begin state_q <= StDsPipeCpl; state_io_q <= StDsPipeCpl; end
          StDsPipeCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else if (rec_is_draw && !ot_cpl_q.entry.aux[6]) begin
              // G1c: a draw bound to a compute pipeline loses the
              // submission (aux[6] marks a graphics pipeline)
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else if (rec_is_draw &&
                         snap_q.subpass != {2'b0, ot_cpl_q.entry.aux[9:8]}) begin
              // pipeline-subpass admission: the pipeline's declared
              // subpass (aux[9:8], staged by vnfront from the keep
              // word) must equal the render pass's active subpass —
              // a mismatch loses the submission like a dead pipeline
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] dsco pipe=%08x g=%0d aux6=%0d sub=%0d pay=%04x lay=%04x bufidx=%0d t=%0t",
                       snap_q.pipeline, ot_cpl_q.entry.gen,
                       ot_cpl_q.entry.aux[6], ot_cpl_q.entry.aux[9:8],
                       ot_cpl_q.entry.aux[31:16], ot_cpl_q.entry.aux[63:48],
                       buf_i_q, $time);
`endif
// pragma translate_on
              ds_pl_q   <= ot_cpl_q.entry.aux[47:32];
              ds_plg_q  <= ot_cpl_q.entry.aux[63:48];
              // §5a: the ObjPay block base is a 64-word chunk index —
              // compute parks {handle,park} at w0/1; graphics carries
              // the state block there and the stage descriptors at
              // w44..47
              rd_gpay_q   <= 32'(ot_cpl_q.entry.aux[31:16]) << 6;
              dr_vbmask_q <= '0;
              dr_pi_q     <= '0;
              dr_vp_sta_n_q <= '0; dr_sc_sta_n_q <= '0;
              dr_vpv_q     <= '0; dr_vps_q <= '0;
              desc_q      <= '{default: '0};
              rs_fault_q  <= 1'b0;
              rs_spec_q   <= '0;
              pbr_addr_q  <= (32'(ot_cpl_q.entry.aux[31:16]) << 6) +
                             (rec_is_draw ? 32'd44 : 32'd0);
              pbr_ret_q   <= rec_is_draw ? StDrModR0 : StDsModR0;
              begin state_q <= StPBR; state_io_q <= StPBR; end
            end
          end
          // module-handle block reads: compute needs w0..1; a draw
          // needs w44..47 ({VS handle,VS park,FS handle,FS park})
          StDsModR0: begin
            ds_mh_q    <= pbr_data_q;
            pbr_addr_q <= pbr_addr_q + 32'd1;
            pbr_ret_q  <= StDsModR1;
            begin state_q <= StPBR; state_io_q <= StPBR; end
          end
          StDsModR1: begin
            ds_mc_q    <= pbr_data_q;
            rs_hnd_q   <= ds_mh_q;
            rs_cw_q    <= pbr_data_q;
            pbr_addr_q <= pbr_addr_q + 32'd1;
            pbr_ret_q  <= StDsModR2;
            begin state_q <= StPBR; state_io_q <= StPBR; end
          end
          StDsModR2: begin
            rs_spec_q <= pbr_data_q;
            rs_ret_q  <= StDsModRC;
            begin state_q <= StRsReq; state_io_q <= StRsReq; end
          end
          StDsModRC: begin
            if (rs_fault_q) begin
              if (rec_pin_q != 8'h0) begin
                // no work was issued — the bundle never reached pinq;
                // release the slot pins before the next record
                unp_src_q <= 1'b1;
                unp_ph_q  <= 1'b0;
                unp_ret_q <= StNextBuf;
                begin state_q <= StUnpD; state_io_q <= StUnpD; end
              end else begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            end else begin
              ds_slot_q         <= rs_slot_q;
              rec_pin_q[3:0]    <= {1'b1, rs_slot_q};
              begin state_q <= StDsLayReq; state_io_q <= StDsLayReq; end
            end
          end
          StDrModR0: begin
            gp_mh_q[0] <= pbr_data_q;
            pbr_addr_q <= pbr_addr_q + 32'd1;
            pbr_ret_q  <= StDrModR1;
            begin state_q <= StPBR; state_io_q <= StPBR; end
          end
          StDrModR1: begin
            gp_mc_q[0] <= pbr_data_q;
            pbr_addr_q <= pbr_addr_q + 32'd1;
            pbr_ret_q  <= StDrModR2;
            begin state_q <= StPBR; state_io_q <= StPBR; end
          end
          StDrModR2: begin
            gp_mh_q[1] <= pbr_data_q;
            pbr_addr_q <= pbr_addr_q + 32'd1;
            pbr_ret_q  <= StDrModR3;
            begin state_q <= StPBR; state_io_q <= StPBR; end
          end
          StDrModR3: begin
            gp_mc_q[1] <= pbr_data_q;
            rs_hnd_q   <= gp_mh_q[0];
            rs_cw_q    <= gp_mc_q[0];
            rs_ret_q   <= StDrModRC0;
            begin state_q <= StRsReq; state_io_q <= StRsReq; end
          end
          StDrModRC0: begin
            if (rs_fault_q) begin
              if (rec_pin_q != 8'h0) begin
                // no work was issued — release the slot pins before
                // the next record (the bundle never reached pinq)
                unp_src_q <= 1'b1;
                unp_ph_q  <= 1'b0;
                unp_ret_q <= StNextBuf;
                begin state_q <= StUnpD; state_io_q <= StUnpD; end
              end else begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            end else begin
              rd_q.vs_slot      <= rs_slot_q;
              rec_pin_q[3:0]    <= {1'b1, rs_slot_q};
              if (gp_mc_q[1] == 32'h0) begin
                // VS-only pipeline (ObjPay w47 == 0): no FS module park
                // -> depth-only draw; skip the fragment residency
                // resolve and mark the record no_fs for the rasterizer
                rd_q.no_fs      <= 1'b1;
                rd_q.fs_slot    <= 3'd0;
                rd_q.fs_ordered <= 1'b0;
                rd_q.fs_skip_coord <= 1'b0;
                begin state_q <= StDsLayReq; state_io_q <= StDsLayReq; end
              end else begin
                rd_q.no_fs      <= 1'b0;
                rs_hnd_q        <= gp_mh_q[1];
                rs_cw_q         <= gp_mc_q[1];
                rs_ret_q        <= StDrModRC1;
                begin state_q <= StRsReq; state_io_q <= StRsReq; end
              end
            end
          end
          StDrModRC1: begin
            if (rs_fault_q) begin
              if (rec_pin_q != 8'h0) begin
                // the VS resolve already pinned its slot — release it;
                // no work was issued so the bundle never reached pinq
                unp_src_q <= 1'b1;
                unp_ph_q  <= 1'b0;
                unp_ret_q <= StNextBuf;
                begin state_q <= StUnpD; state_io_q <= StUnpD; end
              end else begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            end else begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] drawfs pipe=%08x fshnd=%08x fsext=%08x fsslot=%0d bufidx=%0d t=%0t",
                       snap_q.pipeline, rs_hnd_q, rs_cw_q, rs_slot_q,
                       buf_i_q, $time);
`endif
// pragma translate_on
              rd_q.fs_slot      <= rs_slot_q;
              // LOOKUP and FILL both return the pinned module's entry.
              rd_q.fs_ordered   <= sm_ordered_q;
              rd_q.fs_skip_coord <= sm_skip_coord_q;
              rec_pin_q[7:4]    <= {1'b1, rs_slot_q};
              begin state_q <= StDsLayReq; state_io_q <= StDsLayReq; end
            end
          end
          // ---- G3b-ii: shcore residency-manager subroutine ---------
          // StRsReq resolves {rs_hnd_q,rs_cw_q} -> rs_slot_q with the
          // slot pinned for the record's work; a faulting FILL sets
          // rs_fault_q and returns.  StSmReq/StSmCpl are the generic
          // level-held request/completion arm.
          StRsReq: begin
            sm_op_q  <= APU_SH_SM_LOOKUP;
            sm_pin_q <= 1'b1;
            sm_hnd_q <= rs_hnd_q;
            sm_ret_q <= StRsLookC;
            begin state_q <= StSmReq; state_io_q <= StSmReq; end
          end
          StRsLookC: begin
            if (sm_ok_q) begin
              rs_slot_q <= sm_rslot_q;
              begin state_q <= rs_ret_q; state_io_q <= rs_ret_q; end
            end else if (sm_busy_q) begin
              begin state_q <= StRsReq; state_io_q <= StRsReq; end             // defensive: retry
            end else begin
              // miss: FILL streams the module's parked pCode from
              // ObjPay through the shmod scanner into an LRU slot
              sm_op_q  <= APU_SH_SM_FILL;
              sm_pin_q <= 1'b1;
              sm_chk_q <= rs_cw_q[31:16];
              sm_nw_q  <= rs_cw_q[15:0];
              sm_ret_q <= StRsFillC;
              begin state_q <= StSmReq; state_io_q <= StSmReq; end
            end
          end
          StRsFillC: begin
            if (sm_ok_q) begin
              rs_slot_q <= sm_rslot_q;
              begin state_q <= rs_ret_q; state_io_q <= rs_ret_q; end
            end else if (sm_busy_q) begin
              // every slot pinned: free completed-work pins, then
              // retry — in-flight works release theirs as their done
              // pulses land in the pending-UNPIN ring
              unp_ret_q <= StRsReq;
              begin state_q <= StUnpD; state_io_q <= StUnpD; end
            end else begin
              rs_fault_q <= 1'b1;
              begin state_q <= rs_ret_q; state_io_q <= rs_ret_q; end
            end
          end
          StUnpD: begin
            if (unp_src_q) begin
              // rec_pin_q holds a bundle taken by a record that never
              // issued work (fill fault or lost submit): release its
              // slots here — it never enters the queue
              if (rec_pin_q == 8'h0) begin
                unp_src_q <= 1'b0;
                unp_ph_q  <= 1'b0;
                begin state_q <= unp_ret_q; state_io_q <= unp_ret_q; end
              end else if (rec_pin_q[3]) begin
                sm_op_q        <= APU_SH_SM_UNPIN;
                sm_pin_q       <= 1'b0;
                sm_slot_q      <= rec_pin_q[2:0];
                rec_pin_q[3:0] <= 4'h0;
                sm_ret_q       <= StUnpD;
                begin state_q <= StSmReq; state_io_q <= StSmReq; end
              end else begin
                sm_op_q        <= APU_SH_SM_UNPIN;
                sm_pin_q       <= 1'b0;
                sm_slot_q      <= rec_pin_q[6:4];
                rec_pin_q[7:4] <= 4'h0;
                sm_ret_q       <= StUnpD;
                begin state_q <= StSmReq; state_io_q <= StSmReq; end
              end
            end else if (unp_h_q == unp_t_q && pinq_due_q == 5'd0) begin
              // due>0 entries still owe a pop — wait for them so a
              // deferred bundle is not left behind
              unp_ph_q <= 1'b0;
              begin state_q <= unp_ret_q; state_io_q <= unp_ret_q; end
            end else if (unp_h_q != unp_t_q &&
                         unpq_q[unp_h_q[3:0]][3] && !unp_ph_q) begin
              sm_op_q   <= APU_SH_SM_UNPIN;
              sm_pin_q  <= 1'b0;
              sm_slot_q <= unpq_q[unp_h_q[3:0]][2:0];
              unp_ph_q  <= 1'b1;
              sm_ret_q  <= StUnpD;
              begin state_q <= StSmReq; state_io_q <= StSmReq; end
            end else if (unp_h_q != unp_t_q &&
                         unpq_q[unp_h_q[3:0]][7]) begin
              sm_op_q   <= APU_SH_SM_UNPIN;
              sm_pin_q  <= 1'b0;
              sm_slot_q <= unpq_q[unp_h_q[3:0]][6:4];
              unp_ph_q  <= 1'b0;
              unp_h_q   <= unp_h_q + 5'd1;
              sm_ret_q  <= StUnpD;
              begin state_q <= StSmReq; state_io_q <= StSmReq; end
            end else if (unp_h_q != unp_t_q) begin
              unp_ph_q <= 1'b0;
              unp_h_q  <= unp_h_q + 5'd1;
            end
          end
          StSmReq: if (sm_gnt_i) begin state_q <= StSmCpl; state_io_q <= StSmCpl; end
          StSmCpl: if (sm_cpl_i) begin
            sm_ok_q    <= sm_cpl_pl_i.ok;
            sm_busy_q  <= sm_cpl_pl_i.busy;
            sm_rslot_q <= sm_cpl_pl_i.slot;
            sm_ordered_q <= sm_cpl_pl_i.entry.fs_ordered;
            sm_skip_coord_q <= sm_cpl_pl_i.ok && sm_cpl_pl_i.entry.fs_skip_coord;
            sm_flt_q   <= sm_cpl_pl_i.fault.code;
            begin state_q <= sm_ret_q; state_io_q <= sm_ret_q; end
// pragma translate_off
            if ($test$plusargs("smtrace"))
              $display("[sm t=%0d] op=%0d hnd=%08x slot=%0d ok=%0d busy=%0d rslot=%0d flt=%02x",
                       $time, sm_op_q, sm_hnd_q, sm_slot_q,
                       sm_cpl_pl_i.ok, sm_cpl_pl_i.busy,
                       sm_cpl_pl_i.slot, sm_cpl_pl_i.fault.code);
// pragma translate_on
          end
          // one-word ObjPay read of a pipeline module block
          StPBR:  if (op_req_ready_i) begin state_q <= StPBRC; state_io_q <= StPBRC; end
          StPBRC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              // a corrupt pipeline block is a submit-level failure
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              pbr_data_q <= op_cpl_q.rdata;
              begin state_q <= pbr_ret_q; state_io_q <= pbr_ret_q; end
            end
          end
          // pipeline layout object: live + right generation -> its
          // ObjPay payload {setLayoutCount, pushRangeCount, setLayout
          // ids (2w each), push ranges (3w each)}
          StDsLayReq: if (ot_req_ready_i) begin state_q <= StDsLayCpl; state_io_q <= StDsLayCpl; end
          StDsLayCpl: if (ot_cpl_va_q) begin
            ds_lay_bad_q <= ot_cpl_bad_q ||
                            (ot_cpl_q.entry.kind != 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT)) ||
                            (ot_cpl_q.entry.gen != ds_plg_q);
            ds_plpay_q   <= 32'(ot_cpl_q.entry.aux[63:48]) << 6;
            ds_plw_q     <= ot_cpl_q.entry.aux[47:32];
            ds_set_q     <= '0;
            begin state_q <= StDsLayGo; state_io_q <= StDsLayGo; end
          end
          StDsLayGo: begin
            if (ds_lay_bad_q) begin
              lost_q <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              begin state_q <= StDsSetCk; state_io_q <= StDsSetCk; end
            end
          end
          // sets 0..7: skip the unbound and the set indices the
          // pipeline layout does not declare
          StDsSetCk: begin
            if (snap_q.dset[ds_set_q] == 32'h0 ||
                {16'h0, ds_plw_q} <
                    32'd4 + (32'(ds_set_q) << 1)) begin
              if (ds_set_q == 3'd7)
                begin state_q <= rec_is_draw ? StDrPay : StDsIssue; state_io_q <= rec_is_draw ? StDrPay : StDsIssue; end
              else                  ds_set_q <= ds_set_q + 3'd1;
            end else begin
              begin state_q <= StDsSlRd; state_io_q <= StDsSlRd; end
            end
          end
          // advance after a resolved/skipped set
          StDsSetCkN: begin
            if (ds_set_q == 3'd7) begin
              begin state_q <= rec_is_draw ? StDrPay : StDsIssue; state_io_q <= rec_is_draw ? StDrPay : StDsIssue; end
            end else begin
              ds_set_q <= ds_set_q + 3'd1;
              begin state_q <= StDsSetCk; state_io_q <= StDsSetCk; end
            end
          end
          // pipeline-layout slot s -> setLayout client id (2 objpay
          // words) -> DSL handle {gen,slot}
          StDsSlRd:  if (op_req_ready_i) begin state_q <= StDsSlRdC; state_io_q <= StDsSlRdC; end
          StDsSlRdC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              ds_slid_q[31:0] <= op_cpl_q.rdata;
              begin state_q <= StDsSlHi; state_io_q <= StDsSlHi; end
            end
          end
          StDsSlHi:  if (op_req_ready_i) begin state_q <= StDsSlHiC; state_io_q <= StDsSlHiC; end
          StDsSlHiC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              ds_slid_q[63:32] <= op_cpl_q.rdata;
              begin state_q <= StDsSlReq; state_io_q <= StDsSlReq; end
            end
          end
          StDsSlReq: if (ot_req_ready_i) begin state_q <= StDsSlCpl; state_io_q <= StDsSlCpl; end
          StDsSlCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              ds_slh_q <= ot_cpl_q.handle;
              // §5a: parked payload base is a 64-word chunk index
              ds_slo_q <= 32'(ot_cpl_q.entry.aux[63:48]) << 6;
              ds_slw_q <= ot_cpl_q.entry.aux[47:32];
              // §12.3 F5-d: content hash minted at create — the
              // compatibility key against the set's own layout
              ds_slhash_q <= ot_cpl_q.entry.state;
              begin state_q <= StDsSetReq; state_io_q <= StDsSetReq; end
            end
          end
          // bound set: live, unpoisoned; layout compatibility is by
          // content hash (checked at StDsDslCpl), not object identity
          StDsSetReq: if (ot_req_ready_i) begin state_q <= StDsSetCpl; state_io_q <= StDsSetCpl; end
          StDsSetCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.aux[APU_DESC_POISON]) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              desc_q.set_base[ds_set_q] <=
                  {5'h0, ot_cpl_q.entry.aux[24:0], 2'b00};
              desc_q.dyn_off[ds_set_q]  <= snap_q.dyn[ds_set_q];
              ds_sdsl_q  <= ot_cpl_q.entry.aux[47:32];
              ds_sdg_q   <= ot_cpl_q.entry.aux[63:48];
              ds_pool_q  <= ot_cpl_q.entry.size[31:0];
              ds_epoch_q <= ot_cpl_q.entry.state[15:0];
              begin state_q <= StDsDslReq; state_io_q <= StDsDslReq; end
            end
          end
          // the set's DSL must still live at its minted generation and
          // hash-identical to the pipeline's layout for this slot
          StDsDslReq: if (ot_req_ready_i) begin state_q <= StDsDslCpl; state_io_q <= StDsDslCpl; end
          StDsDslCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.kind !=
                    6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT) ||
                ot_cpl_q.entry.gen != ds_sdg_q ||
                ot_cpl_q.entry.state != ds_slhash_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              begin state_q <= StDsPoolReq; state_io_q <= StDsPoolReq; end
            end
          end
          // pool liveness: slot resolves, generation and reset epoch
          // still match the values sampled when the set was minted
          StDsPoolReq: if (ot_req_ready_i) begin state_q <= StDsPoolCpl; state_io_q <= StDsPoolCpl; end
          StDsPoolCpl: if (ot_cpl_va_q) begin
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.kind !=
                    6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) ||
                ot_cpl_q.entry.gen != ds_pool_q[31:16] ||
                ot_cpl_q.entry.state[15:0] != ds_epoch_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              begin state_q <= StDsRowNb; state_io_q <= StDsRowNb; end
            end
          end
          // layout payload word0 = {pad, nbind}; D-BIND: the rows
          // themselves live in the set's memory directory — the
          // sideband only needs the count for the LSU's walk bound
          StDsRowNb:  if (op_req_ready_i) begin state_q <= StDsRowNbC; state_io_q <= StDsRowNbC; end
          StDsRowNbC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              desc_q.dir_cnt[ds_set_q] <= op_cpl_q.rdata[15:0];
              begin state_q <= StDsSetCkN; state_io_q <= StDsSetCkN; end
            end
          end
          // issue on the shcore work port; wait work_done
          StDsIssue: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] dsissue ctype=%08x rd_vb={b=%08x s=%08x st=%0d} a0v=%0d vs=%0d fs=%0d t=%0t",
                     rec_q.ctype, rd_q.vb_base[0], rd_q.vb_size[0],
                     rd_q.vb_stride[0], rd_q.attr[0].valid,
                     rd_q.vs_slot, rd_q.fs_slot, $time);
            $display("[DBG] ds0 base=%08x dircnt0=%0d set1=%08x",
                     desc_q.set_base[0], desc_q.dir_cnt[0],
                     desc_q.set_base[1]);
`endif
// pragma translate_on
            if (pinq_full && unpq_full) begin
              // both pin rings saturated: drain the UNPIN ring to open
              // room, then retry the issue — never drop a bundle
              unp_ret_q <= StDsIssue;
              unp_ph_q  <= 1'b0;
              begin state_q <= StUnpD; state_io_q <= StUnpD; end
            end else if (work_ready_i && !pinq_full) begin
              // work_done_i pulses are unordered across engines: the
              // next outst_q completions retire older works (a
              // serialized done queue may deliver them cycles after the
              // engine pulse).  Skip them so StDsDone only consumes the
              // done for THIS record's work.
              dsd_skip_q <= outst_q -
                            ((work_done_i && outst_q != 8'h0) ? 8'h1
                                                              : 8'h0);
              begin state_q <= StDsDone; state_io_q <= StDsDone; end
            end
          end
          StDsDone: if (work_done_i) begin
            unique casez ({(dsd_skip_q != 8'h0), lost_q, (rec_is_ind_draw && ind_loop_q && ind_left_q != 32'd0)})
              3'b1zz: dsd_skip_q <= dsd_skip_q - 8'h1;
              3'b01z: begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
              3'b001: begin
                ind_step_bad_q <= (ind_noff_w > ind_xsz_w) || ((ind_xsz_w - ind_noff_w) < ind_nl_w);
                begin state_q <= StDsDoneInd; state_io_q <= StDsDoneInd; end
              end
              default: begin
                ind_loop_q <= 1'b0;
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            endcase
          end
          StDsDoneInd: begin
            if (ind_step_bad_q) begin
              lost_q     <= 1'b1;
              ind_loop_q <= 1'b0;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              ind_left_q <= ind_left_q - 32'd1;
              ind_base_q <= ind_nbase_w;
              ind_nb_q   <= 3'((32'(ind_len_q) + (ind_nbase_w[2] ? 32'd4 : 32'd0) + 7) >> 3);
              ind_i_q    <= '0;
              begin state_q <= StIndRd; state_io_q <= StIndRd; end
            end
          end
          StDrain: if (outst_q == 8'h0 ||
                       (outst_q == 8'h1 && work_done_i)) begin
            begin state_q <= StDrainGo; state_io_q <= StDrainGo; end
          end
          StDrainGo: begin
            unique casez ({qry_drain_q, bar_act_q})
              3'b1zz: begin
                qry_drain_q <= 1'b0;
                if (qry_post_q == 2'd0) begin state_q <= StQryBegS; state_io_q <= StQryBegS; end
                else                    begin state_q <= StQryEndD; state_io_q <= StQryEndD; end
              end
              3'b001, 3'b010: begin
                begin state_q <= StEvSet; state_io_q <= StEvSet; end
              end
              3'b011: begin
                wv_i_q   <= '0;
                wv_cyc_q <= '0;
                wv_n_q   <= 16'(rec_q.imm[0]);
                if (rec_q.imm[0] == 32'h0) begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                else                       begin state_q <= StWvRd;    state_io_q <= StWvRd; end
              end
              default: begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            endcase
          end
          // set/reset: ObjTab SETSTATE on the record's event handle —
          // a dead event between the resolve and the write loses the
          // submission like any stale object
          StEvSet:  if (ot_req_ready_i) begin state_q <= StEvSetC; state_io_q <= StEvSetC; end
          StEvSetC: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
            end
          end
          // wait-events: fetch the i-th event handle from the record's
          // ObjPay payload, LOOKUP it, poll state[0] every 64 cycles
          StWvRd:  if (op_req_ready_i) begin state_q <= StWvRdC; state_io_q <= StWvRdC; end
          StWvRdC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              wv_hnd_q <= op_cpl_q.rdata;
              begin state_q <= StWvLk; state_io_q <= StWvLk; end
            end
          end
          StWvLk:  if (ot_req_ready_i) begin state_q <= StWvLkC; state_io_q <= StWvLkC; end
          StWvLkC: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              // a dead event handle loses the submission like any
              // stale record-time object
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else if (ot_cpl_q.entry.state[0]) begin
              // event set — advance to the next listed event
              if (wv_i_q + 16'd1 < wv_n_q) begin
                wv_i_q  <= wv_i_q + 16'd1;
                begin state_q <= StWvRd; state_io_q <= StWvRd; end
              end else begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end
            end else begin
              wv_cyc_q <= '0;
              begin state_q <= StWvWait; state_io_q <= StWvWait; end
            end
          end
          StWvWait: begin
            if (wv_cyc_q == 7'd63) begin
              wv_cyc_q <= '0;
              begin state_q <= StWvLk; state_io_q <= StWvLk; end   // re-poll state[0]
            end else begin
              wv_cyc_q <= wv_cyc_q + 7'd1;
            end
          end
          // indirect operand fetch: aligned 64-bit aperture beats —
          // one request per beat, or (CS-6b) a single NR1 burst whose
          // beats stream into StIndRdC; the two halves land as flat
          // stream words and f_iw extracts the command's word w
          StIndRd:  if (mp_req_ready_i) begin
            ind_burst_q <= ind_burst_go_w;
            begin state_q <= StIndRdC; state_io_q <= StIndRdC; end
          end
          StIndRdC: if (mp_rsp_valid_i) begin
            if (mp_rsp_i.err) begin
              // out-of-window aperture read: submission lost, never a
              // silent fabricated operand
              ind_burst_q <= 1'b0;
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              ind_w_q[{ind_i_q, 1'b0}] <= mp_rsp_i.rdata[31:0];
              ind_w_q[{ind_i_q, 1'b1}] <= mp_rsp_i.rdata[63:32];
`ifdef G6LC_APU_DEBUG
              $display("[ind t=%0d] base=%x i=%0d rd=%x", $time,
                       ind_base_q, ind_i_q, mp_rsp_i.rdata);
`endif
              if (ind_i_q + 3'd1 >= ind_nb_q) begin
                ind_burst_q <= 1'b0;
                begin state_q <= StIndDone; state_io_q <= StIndDone; end
              end else begin
                ind_i_q <= ind_i_q + 3'd1;
                begin state_q <= ind_burst_q ? StIndRdC : StIndRd; state_io_q <= ind_burst_q ? StIndRdC : StIndRd; end
              end
            end
          end
          StIndDone: begin
            if (ind_cnt_q) begin
              ind_dr_z_q   <= (ind_dr_w == 32'd0);
              ind_dr_gt1_q <= (ind_dr_w > 32'd1);
              ind_dr_m1_q  <= ind_dr_w - 32'd1;
              ind_cnt_nb_q <= 3'((32'(ind_len_q) +
                                  ((ind_xb_q[2] ^ rec_q.imm[2][2]) ? 32'd4 : 32'd0) + 7) >> 3);
              begin state_q <= StIndCnt; state_io_q <= StIndCnt; end
            end else begin
              ind_q <= 1'b0;
              unique case (rec_q.ctype)
                APU_VN_TYPE_VK_CMD_DISPATCH_INDIRECT_EXT: begin
                  rec_q.imm[0] <= ind_w_q[3'd0 + {2'b0, ind_base_q[2]}];
                  rec_q.imm[1] <= ind_w_q[3'd1 + {2'b0, ind_base_q[2]}];
                  rec_q.imm[2] <= ind_w_q[3'd2 + {2'b0, ind_base_q[2]}];
                  desc_q       <= '{default: '0};
                  begin state_q <= StDsPipeReq; state_io_q <= StDsPipeReq; end
                end
                APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT,
                APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT,
                APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT,
                APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT: begin
                  begin state_q <= StIndDraw; state_io_q <= StIndDraw; end
                end
                default: begin
                  lost_q <= 1'b1;
                  begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                end
              endcase
            end
          end
          StIndCnt: begin
            ind_cnt_q <= 1'b0;
            if (ind_dr_z_q) begin
              ind_q      <= 1'b0;
              ind_loop_q <= 1'b0;
              ind_left_q <= '0;
              begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
            end else begin
              ind_base_q <= ind_nb_cnt_w;
              ind_nb_q   <= ind_cnt_nb_q;
              ind_i_q    <= '0;
              ind_loop_q <= ind_dr_gt1_q;
              ind_left_q <= ind_dr_gt1_q ? ind_dr_m1_q : 32'h0;
              begin state_q <= StIndRd; state_io_q <= StIndRd; end
            end
          end
          StIndDraw: begin
            desc_q              <= '{default: '0};
            rd_q.op             <= APU_RAST_OP_DRAW;
            rd_q.ca             <= ca_q;
            rd_q.ca_valid       <= ca_valid_q;
            rd_q.da             <= da_q;
            rd_q.da_valid       <= da_valid_q;
            rd_q.vp             <= '{x: vp_q[0], y: vp_q[1],
                                     w: vp_q[2], h: vp_q[3],
                                     minz: vp_q[4], maxz: vp_q[5]};
            rd_q.sc_x           <= sc_q[0][15:0];
            rd_q.sc_y           <= sc_q[1][15:0];
            rd_q.sc_w           <= sc_q[2][15:0];
            rd_q.sc_h           <= sc_q[3][15:0];
            rd_q.vb_base        <= '0;
            rd_q.vb_size        <= '0;
            rd_q.vb_stride      <= '0;
            rd_q.vb_rate        <= '0;
            rd_q.attr           <= '0;
            rd_q.ib_base        <= '0;
            rd_q.ib_size        <= '0;
            rd_q.ib_type        <= ind_idx_q ? ib_type_q : 2'd0;
            rd_q.vertex_count   <= ind_w_q[3'd0 + {2'b0, ind_base_q[2]}];
            rd_q.instance_count <= ind_w_q[3'd1 + {2'b0, ind_base_q[2]}];
            rd_q.first_vertex   <= ind_idx_q ? 32'h0 : ind_w_q[3'd2 + {2'b0, ind_base_q[2]}];
            rd_q.first_index    <= ind_idx_q ? ind_w_q[3'd2 + {2'b0, ind_base_q[2]}] : 32'h0;
            rd_q.vertex_offset  <= ind_idx_q ? ind_w_q[3'd3 + {2'b0, ind_base_q[2]}] : 32'h0;
            rd_q.first_instance <= ind_idx_q ? ind_w_q[3'd4 + {2'b0, ind_base_q[2]}]
                                             : ind_w_q[3'd3 + {2'b0, ind_base_q[2]}];
            begin state_q <= StDsPipeReq; state_io_q <= StDsPipeReq; end
          end
          // ---- §5a G3b-iii: secondary command buffers ---------------
          // the record's payload streams {gen,slot} handle words; each
          // is re-resolved live to its descriptor-block cbd
          StXcFetch: if (op_req_ready_i) begin state_q <= StXcFetchC; state_io_q <= StXcFetchC; end
          StXcFetchC: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              xc_hnd_q <= op_cpl_q.rdata;
              begin state_q <= StXcLk; state_io_q <= StXcLk; end
            end
          end
          StXcLk:   if (ot_req_ready_i) begin state_q <= StXcLkC; state_io_q <= StXcLkC; end
          StXcLkC: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              // the secondary's descriptor block rides its aux[63:32]
              cur_cbd_q <= ot_cpl_q.entry.aux[63:32];
              rec_i_q   <= '0;
              begin state_q <= StCntReq; state_io_q <= StCntReq; end
            end
          end
          // a secondary ran to its count: fetch the next listed
          // secondary, or restore the primary and advance past the
          // ExecuteCommands record — no dynamic-state restore
          StXcPop: begin
            if (sxc_i_q + 16'd1 < sxc_n_q) begin
              sxc_i_q <= sxc_i_q + 16'd1;
              begin state_q <= StXcFetch; state_io_q <= StXcFetch; end
            end else begin
              cur_cbd_q <= sec_cbd_q;
              rec_i_q   <= sec_ri_q;
              rec_n_q   <= sec_rn_q;
              sec_v_q   <= 1'b0;
              begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
            end
          end

          // ---- §12.3 C/5a: Xfer operand assembly ----------------------
          // operand resource -> {bind_mem{gen,slot}, bind_offset,
          // size};
          // §12.3 C/5b: image operands additionally carry the layout
          // vnfront packed into aux={usage,layers,mips,fmt,h,w} and
          // state=layer_bytes>>6
          StXfBufReq: if (ot_req_ready_i) begin state_q <= StXfBufCpl; state_io_q <= StXfBufCpl; end
          StXfBufCpl: if (ot_cpl_vb_q) begin
            xf_buf_bad_q <= ot_cpl_bad_q ||
                            (ot_cpl_q.entry.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE) ||
                            (|ot_cpl_q.entry.size[63:32]);
            xf_ms_q      <= ot_cpl_q.entry.bind_mem[15:0];
            xf_mg_q      <= ot_cpl_q.entry.bind_mem[31:16];
            xf_bo_q      <= ot_cpl_q.entry.bind_offset;
            xf_bs_q      <= ot_cpl_q.entry.size;
            xf_xoff_q    <= (xf_for_q == 2'd1) ? vb_off_q[dr_bq[3:0]] :
                            (xf_for_q == 2'd2) ? ib_off_q : 32'h0;
            begin state_q <= StXfBufGo; state_io_q <= StXfBufGo; end
          end
          StXfBufGo: begin
            if (xf_buf_bad_q) begin
              lost_q <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              if (xf_for_q == 2'd3) begin
                att_img_q[brp_ak_q].w           <= ot_cpl_q.entry.aux[15:0];
                att_img_q[brp_ak_q].h           <= ot_cpl_q.entry.aux[31:16];
                att_img_q[brp_ak_q].fmt         <= ot_cpl_q.entry.aux[39:32];
                att_img_q[brp_ak_q].mips        <= ot_cpl_q.entry.aux[44:40];
                att_img_q[brp_ak_q].layers      <= {ot_cpl_q.entry.state[23:21], ot_cpl_q.entry.aux[53:45]};
                att_img_q[brp_ak_q].itype       <= ot_cpl_q.entry.state[20:19];
                att_img_q[brp_ak_q].samples     <= ot_cpl_q.entry.state[25:24];
                att_img_q[brp_ak_q].layer_bytes <= {7'h0, ot_cpl_q.entry.state[18:0], 6'h0};
              end else if (xf_op_img) begin
                if (xf_img_sel) begin
                  xf_img1_q.w           <= ot_cpl_q.entry.aux[15:0];
                  xf_img1_q.h           <= ot_cpl_q.entry.aux[31:16];
                  xf_img1_q.fmt         <= ot_cpl_q.entry.aux[39:32];
                  xf_img1_q.mips        <= ot_cpl_q.entry.aux[44:40];
                  xf_img1_q.layers      <= {ot_cpl_q.entry.state[23:21], ot_cpl_q.entry.aux[53:45]};
                  xf_img1_q.itype       <= ot_cpl_q.entry.state[20:19];
                  xf_img1_q.samples     <= ot_cpl_q.entry.state[25:24];
                  xf_img1_q.layer_bytes <= {7'h0, ot_cpl_q.entry.state[18:0], 6'h0};
                end else begin
                  xf_img0_q.w           <= ot_cpl_q.entry.aux[15:0];
                  xf_img0_q.h           <= ot_cpl_q.entry.aux[31:16];
                  xf_img0_q.fmt         <= ot_cpl_q.entry.aux[39:32];
                  xf_img0_q.mips        <= ot_cpl_q.entry.aux[44:40];
                  xf_img0_q.layers      <= {ot_cpl_q.entry.state[23:21], ot_cpl_q.entry.aux[53:45]};
                  xf_img0_q.itype       <= ot_cpl_q.entry.state[20:19];
                  xf_img0_q.samples     <= ot_cpl_q.entry.state[25:24];
                  xf_img0_q.layer_bytes <= {7'h0, ot_cpl_q.entry.state[18:0], 6'h0};
                end
              end
              begin state_q <= StXfMemReq; state_io_q <= StXfMemReq; end
            end
          end
          StXfMemReq: if (ot_req_ready_i) begin state_q <= StXfMemCpl; state_io_q <= StXfMemCpl; end
          StXfMemCpl: if (ot_cpl_vb_q) begin
            xf_mem_bad_q  <= (ot_cpl_bad_q) ||
                             (ot_cpl_q.entry.kind != 6'(APU_VN_KIND_VK_DEVICE_MEMORY)) ||
                             (|ot_cpl_q.entry.size[63:32]) ||
                             (ot_cpl_q.entry.gen != xf_mg_q) ||
                             (ot_cpl_q.entry.aux[63:32] == APU_MEM_UNBACKED) ||
                             (xf_bo_q > ot_cpl_q.entry.size);
            xf_is_src_q   <= (xf_two_ops && xf_opnd_q == 2'd0 &&
                              (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT) ||
                               rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT))) ||
                             (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT)) ||
                             (rec_q.ctype == 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT));
            xf_xb_q       <= xf_xb_w;
            xf_xs_q       <= xf_xs_w;
            xf_xsub33_q   <= {1'b0, xf_xs_w} - {1'b0, xf_xoff_q};
            begin state_q <= StXfMemGo0; state_io_q <= StXfMemGo0; end
          end
          StXfMemGo0: begin
            xf_xrem_q       <= xf_xsub33_q[32] ? 32'h0 : xf_xsub33_q[31:0];
            xf_ind0_bad_q   <= (rec_q.imm[2] > xf_xs_q) ||
                               ((xf_xs_q - rec_q.imm[2]) < 32'(xf_lenb_w));
            xf_ind1_bad_q   <= (rec_q.imm[5] != 32'h0) || (rec_q.imm[4] > xf_xs_q) ||
                               ((xf_xs_q - rec_q.imm[4]) < 32'd4);
            xf_ind_cnt_m1_q <= (rec_is_ind_draw && (rec_q.imm[0] > 32'd1))
                               ? (rec_q.imm[0] - 32'd1) : 32'h0;
            xf_ind_nb0_q    <= 3'((32'(xf_lenb_w) +
                                   ((xf_xb_q[2] ^ rec_q.imm[2][2]) ? 32'd4 : 32'd0) + 7) >> 3);
            begin state_q <= StXfMemGo; state_io_q <= StXfMemGo; end
          end
          StXfMemGo: begin
            if (xf_mem_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              unique casez ({ind_q, xf_for_q})
                3'b1zz: begin
                  if (xf_opnd_q == 2'd0) begin
                    if (xf_ind0_bad_q) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin
                      ind_xb_q     <= {32'h0, xf_xb_q};
                      ind_xs_q     <= xf_xs_q;
                      ind_len_q    <= xf_lenb_w;
                      ind_stride_q <= rec_q.imm[1];
                      if (rec_is_cnt_draw) begin
                        xf_opnd_q <= 2'd1;
                        begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
                      end else begin
                        ind_base_q <= {32'h0, xf_xb_q} + {32'h0, rec_q.imm[2]};
                        ind_nb_q   <= xf_ind_nb0_q;
                        ind_i_q    <= '0;
                        ind_loop_q <= (xf_ind_cnt_m1_q != 32'h0);
                        ind_left_q <= xf_ind_cnt_m1_q;
                        begin state_q <= StIndRd; state_io_q <= StIndRd; end
                      end
                    end
                  end else begin
                    if (xf_ind1_bad_q) begin
                      lost_q  <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end else begin
                      ind_base_q <= {32'h0, xf_xb_q} + {32'h0, rec_q.imm[4]};
                      ind_nb_q   <= 3'd1;
                      ind_i_q    <= '0;
                      begin state_q <= StIndRd; state_io_q <= StIndRd; end
                    end
                  end
                end
                3'b001: begin
                  rd_q.vb_base[dr_bq[3:0]] <= xf_xb_q + xf_xoff_q;
                  rd_q.vb_size[dr_bq[3:0]] <= xf_xrem_q;
                  dr_bq   <= dr_bq + 5'd1;
                  begin state_q <= StDrVbN; state_io_q <= StDrVbN; end
                end
                3'b010: begin
                  rd_q.ib_base <= xf_xb_q + xf_xoff_q;
                  rd_q.ib_size <= xf_xrem_q;
                  begin state_q <= StDsIssue; state_io_q <= StDsIssue; end
                end
                3'b011: begin
                  att_img_q[brp_ak_q].base <= xf_xb_q;
                  att_img_q[brp_ak_q].size <= xf_xs_q;
                  if (brp_ak_q + 3'd1 < brp_att_q) begin
                    brp_ak_q <= brp_ak_q + 3'd1;
                    begin state_q <= StBrpVwLo; state_io_q <= StBrpVwLo; end
                  end else begin
                    brp_ak_q <= '0;
                    begin state_q <= StBrpClrN; state_io_q <= StBrpClrN; end
                  end
                end
                default: begin
                  unique casez ({xf_op_img, xf_img_sel, xf_is_src_q})
                    3'b11z: begin xf_img1_q.base <= xf_xb_q; xf_img1_q.size <= xf_xs_q; end
                    3'b10z: begin xf_img0_q.base <= xf_xb_q; xf_img0_q.size <= xf_xs_q; end
                    3'b0z1: begin xf_src_base_q  <= xf_xb_q; xf_src_size_q  <= xf_xs_q; end
                    default:begin xf_dst_base_q  <= xf_xb_q; xf_dst_size_q  <= xf_xs_q; end
                  endcase
                  if (xf_two_ops && xf_opnd_q == 2'd0) begin
                    xf_opnd_q <= 2'd1;
                    begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
                  end else begin
                    begin state_q <= StWork; state_io_q <= StWork; end
                  end
                end
              endcase
            end
          end

          // ---- G1c/G2a: BeginRenderPass attachment resolve -----------
          // rp LOOKUP -> ObjPay parse (attachment table, subpass
          // colour/depth refs) -> fb LOOKUP -> per-attachment view id
          // -> view LOOKUP -> shared image operand resolver
          // (xf_for=IMG) -> per-attachment CLEAR issues -> ca/da snap
          StBrpRpReq: if (ot_req_ready_i) begin state_q <= StBrpRpCpl; state_io_q <= StBrpRpCpl; end
          StBrpRpCpl: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              // §5a: parked payload base is a 64-word chunk index
              brp_rpay_q <= 32'(ot_cpl_q.entry.aux[63:48]) << 6;
              brp_rpw_q  <= ot_cpl_q.entry.aux[47:32];
              brp_pi_q   <= '0;
              brp_ph_q   <= '0;
              brp_nsp_q  <= '0;
              brp_sp_q   <= '0;
              sp_ncl_q   <= '0;
              sp_cref_q  <= '0;
              sp_dref_q  <= '1;
              begin state_q <= StBrpPayReq; state_io_q <= StBrpPayReq; end
            end
          end
          StBrpPayReq: if (op_req_ready_i) begin state_q <= StBrpPayCpl; state_io_q <= StBrpPayCpl; end
          StBrpPayCpl: if (op_cpl_va_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              brp_pi_q <= brp_pi_q + 6'd1;
              begin state_q <= StBrpPayReq; state_io_q <= StBrpPayReq; end
              unique case (brp_ph_q)
                3'd0: begin
                  // attachmentCount — v2: 0..10 (8 colour + depth +
                  // stencil); 0 is a legal no-attachment render pass
                  // (framebufferNoAttachmentsSampleCounts)
                  if (op_cpl_q.rdata > 32'd10) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    brp_att_q <= 4'(op_cpl_q.rdata);
                    brp_ak_q  <= '0;
                    brp_ai_q  <= '0;
                    // 0 attachments skips the per-attachment
                    // format/loadOp/storeOp walk straight to subpassCount
                    brp_ph_q  <= (op_cpl_q.rdata == 32'd0) ? 3'd2 : 3'd1;
                  end
                end
                3'd1: begin
                  // {format, loadOp, storeOp} per attachment — only
                  // loadOp is consumed (format/usage were validated
                  // at image+view creation)
                  if (brp_ai_q == 2'd1)
                    att_ld_q[brp_ak_q] <= op_cpl_q.rdata[1:0];
                  if (brp_ai_q == 2'd2) begin
                    brp_ai_q <= '0;
                    brp_ak_q <= brp_ak_q + 3'd1;
                    if (brp_ak_q + 3'd1 >= brp_att_q) begin
                      brp_ph_q <= 3'd2;
                      brp_cj_q <= '0;
                    end
                  end else begin
                    brp_ai_q <= brp_ai_q + 2'd1;
                  end
                end
                3'd2: begin
                  // subpassCount — bounded profile admits 1..4; each
                  // subpass then contributes one {C, refs*C} block
                  if (op_cpl_q.rdata == 32'd0 ||
                      op_cpl_q.rdata > 32'd4) begin
                    lost_q  <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    brp_nsp_q <= 3'(op_cpl_q.rdata);
                    brp_sp_q  <= '0;
                    brp_ph_q  <= 3'd3;
                  end
                end
                3'd3: begin
                  if (op_cpl_q.rdata > 32'd8) begin
                    lost_q <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    sp_ncl_q[brp_sp_q] <= 4'(op_cpl_q.rdata);
                    if (op_cpl_q.rdata == 32'd0) begin
                      begin state_q <= StBrpPaySp; state_io_q <= StBrpPaySp; end
                    end else begin
                      brp_cj_q <= '0;
                      brp_ph_q <= 3'd4;
                    end
                  end
                end
                3'd4: begin
                  sp_cref_q[brp_sp_q][brp_cj_q] <=
                      op_cpl_q.rdata == 32'hFFFF_FFFF ? 4'hF : op_cpl_q.rdata[3:0];
                  if ({2'b0, brp_cj_q} + 3'd1 >= {1'b0, sp_ncl_q[brp_sp_q]}) begin
                    begin state_q <= StBrpPaySp; state_io_q <= StBrpPaySp; end
                  end else begin
                    brp_cj_q <= brp_cj_q + 2'd1;
                  end
                end
                3'd5: begin
                  // pDepthStencilAttachment.attachment (F = UNUSED) —
                  // reachable only for subpassCount == 1; multi-subpass
                  // payloads are depth-free by the exact-consumption
                  // bound, and any trailing preserve words are ignored
                  sp_dref_q[brp_sp_q] <= op_cpl_q.rdata == 32'hFFFF_FFFF
                                        ? 4'hF : op_cpl_q.rdata[3:0];
                  brp_ak_q   <= '0;
                  begin state_q <= StBrpFbReq; state_io_q <= StBrpFbReq; end
                end
                default: begin
                  lost_q  <= 1'b1;
                  begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                end
              endcase
            end
          end
          StBrpFbReq: if (ot_req_ready_i) begin state_q <= StBrpFbCpl; state_io_q <= StBrpFbCpl; end
          StBrpFbCpl: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              // §5a: parked payload base is a 64-word chunk index
              brp_fpay_q <= 32'(ot_cpl_q.entry.aux[63:48]) << 6;
              brp_ak_q   <= '0;
              // a 0-attachment framebuffer has no view ids to fetch —
              // skip the per-attachment view walk straight to the clear
              begin state_q <= (brp_att_q == 4'd0) ? StBrpClrN : StBrpVwLo; state_io_q <= (brp_att_q == 4'd0) ? StBrpClrN : StBrpVwLo; end
            end
          end
          StBrpVwLo:  if (op_req_ready_i) begin state_q <= StBrpVwLoC; state_io_q <= StBrpVwLoC; end
          StBrpVwLoC: if (op_cpl_vb_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              brp_viewid_q[31:0] <= op_cpl_q.rdata;
              begin state_q <= StBrpVwHi; state_io_q <= StBrpVwHi; end
            end
          end
          StBrpVwHi:  if (op_req_ready_i) begin state_q <= StBrpVwHiC; state_io_q <= StBrpVwHiC; end
          StBrpVwHiC: if (op_cpl_vb_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              brp_viewid_q[63:32] <= op_cpl_q.rdata;
              begin state_q <= StBrpVwReq; state_io_q <= StBrpVwReq; end
            end
          end
          StBrpVwReq: if (ot_req_ready_i) begin state_q <= StBrpVwCpl; state_io_q <= StBrpVwCpl; end
          StBrpVwCpl: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              // view aux[15:0] = the image's ObjTab slot; the shared
              // resolver takes it from there (bind_mem -> memory base)
              brp_islot_q <= ot_cpl_q.entry.aux[15:0];
              xf_for_q    <= 2'd3;
              begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
            end
          end
          // internal render-pass clear work: one issued work item per
          // loadOp-CLEAR attachment
          StBrpIssue: if (pinq_full && unpq_full) begin
            unp_ret_q <= StBrpIssue;
            unp_ph_q  <= 1'b0;
            begin state_q <= StUnpD; state_io_q <= StUnpD; end
          end else if (work_ready_i && !pinq_full) begin
            if (!(work_done_i && outst_q != 8'h0))
              outst_q <= outst_q + 8'h1;
            brp_ak_q <= brp_ak_q + 3'd1;
            begin state_q <= StBrpClrN; state_io_q <= StBrpClrN; end
          end
          StNextSubpass: begin
            if (!snap_q.rp_active ||
                (snap_q.subpass + 4'd1) >= {1'b0, brp_nsp_q}) begin
              lost_q <= 1'b1;
            end else begin
              automatic logic [1:0] nsp = snap_q.subpass[1:0] + 2'd1;
              ca_q       <= '0;
              ca_valid_q <= '0;
              da_q       <= '0;
              da_valid_q <= 1'b0;
              for (int l = 0; l < 8; l++) begin
                if (4'(l) < sp_ncl_q[nsp] && sp_cref_q[nsp][l] != 4'hF) begin
                  if (sp_cref_q[nsp][l] < 4'(brp_att_q)) begin
                    ca_q[l]       <= att_img_q[sp_cref_q[nsp][l]];
                    ca_valid_q[l] <= 1'b1;
                  end else lost_q <= 1'b1;
                end
              end
              if (sp_dref_q[nsp] != 4'hF) begin
                if (sp_dref_q[nsp] < 4'(brp_att_q)) begin
                  da_q       <= att_img_q[sp_dref_q[nsp]];
                  da_valid_q <= 1'b1;
                end else lost_q <= 1'b1;
              end
              snap_q.subpass <= snap_q.subpass + 4'd1;
            end
            begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
          end
          // G2a: per-attachment CLEAR issue, then the subpass
          // attachment snapshot — subpass colour refs land at
          // ca[location] (v1 identity mapping); a malformed ref loses
          // the submission like a dead object
          StBrpClrN: begin
            if (brp_ak_q >= brp_att_q) begin
              ca_q       <= '0;
              ca_valid_q <= '0;
              da_q       <= '0;
              da_valid_q <= 1'b0;
              for (int l = 0; l < 8; l++)
                if (4'(l) < sp_ncl_q[snap_q.subpass[1:0]] &&
                    sp_cref_q[snap_q.subpass[1:0]][l] != 4'hF) begin
                  if (sp_cref_q[snap_q.subpass[1:0]][l] <
                      4'(brp_att_q)) begin
                    ca_q[l] <= att_img_q[sp_cref_q[snap_q.subpass[1:0]][l]];
                    ca_valid_q[l] <= 1'b1;
                  end else begin
                    lost_q <= 1'b1;
                  end
                end
              if (sp_dref_q[snap_q.subpass[1:0]] != 4'hF) begin
                if (sp_dref_q[snap_q.subpass[1:0]] < 4'(brp_att_q)) begin
                  da_q       <= att_img_q[sp_dref_q[snap_q.subpass[1:0]]];
                  da_valid_q <= 1'b1;
                end else begin
                  lost_q <= 1'b1;
                end
              end
              begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
            end else if (att_ld_q[brp_ak_q] == 2'd1) begin
              begin state_q <= StBrpClrGo; state_io_q <= StBrpClrGo; end
            end else begin
              brp_ak_q <= brp_ak_q + 3'd1;
              begin state_q <= StBrpClrN; state_io_q <= StBrpClrN; end
            end
          end
          StBrpClrGo: begin
            rd_q.op          <= APU_RAST_OP_CLEAR;
            rd_q.ca          <= '0;
            rd_q.ca_valid    <= '0;
            rd_q.da          <= '0;
            rd_q.da_valid    <= 1'b0;
            rd_q.clear_color <= '0;
            if ({1'b0, sp_dref_q[snap_q.subpass[1:0]]} == {1'b0, brp_ak_q}) begin
              rd_q.da             <= att_img_q[brp_ak_q];
              rd_q.da_valid       <= 1'b1;
              rd_q.clear_color[0] <= clearv_q[{brp_ak_q, 2'b00}];
              rd_q.clear_color[1] <= clearv_q[{brp_ak_q, 2'b00} + 5'd1];
            end else begin
              rd_q.ca[0]       <= att_img_q[brp_ak_q];
              rd_q.ca_valid[0] <= 1'b1;
              rd_q.clear_color <=
                  {clearv_q[{brp_ak_q, 2'b00} + 5'd3],
                   clearv_q[{brp_ak_q, 2'b00} + 5'd2],
                   clearv_q[{brp_ak_q, 2'b00} + 5'd1],
                   clearv_q[{brp_ak_q, 2'b00}]};
            end
            begin state_q <= StBrpIssue; state_io_q <= StBrpIssue; end
          end
          StBrpPaySp: begin
            brp_cj_q <= '0;
            unique casez ({(brp_nsp_q == 3'd1),
                           ({10'h0, brp_pi_q} < brp_rpw_q),
                           ({1'b0, brp_sp_q} + 3'd1 < {1'b0, brp_nsp_q}),
                           ({10'h0, brp_pi_q} == brp_rpw_q)})
              4'b11zz: begin
                brp_ph_q <= 3'd5;
                begin state_q <= StBrpPayReq; state_io_q <= StBrpPayReq; end
              end
              4'b10zz,
              4'b0z01: begin
                brp_ak_q <= '0;
                begin state_q <= StBrpFbReq; state_io_q <= StBrpFbReq; end
              end
              4'b0z1z: begin
                brp_sp_q <= brp_sp_q + 2'd1;
                brp_ph_q <= 3'd3;
                begin state_q <= StBrpPayReq; state_io_q <= StBrpPayReq; end
              end
              default: begin
                lost_q <= 1'b1;
                begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
              end
            endcase
          end

          // ---- G1c/G2a: draw assembly tail -----------------------------
          // 44-word graphics-pipeline ObjPay block -> rd_q
          StDrPay: begin
            dr_op_addr_q <= rd_gpay_q + {24'h0, dr_pi_q};
            unique case (dr_pi_q)
              8'd32:   dr_op_words_q <= 32'd12;
              8'd48:   dr_op_words_q <= 32'd13;
              8'd61:   dr_op_words_q <= 32'd3;
              8'd64:   dr_op_words_q <= 32'd8;
              default: dr_op_words_q <= 32'd16;
            endcase
            begin state_q <= StDrPayReq; state_io_q <= StDrPayReq; end
          end
          StDrPayReq: if (op_req_ready_i) begin state_q <= StDrPayCpl; state_io_q <= StDrPayCpl; end
          StDrPayCpl: if (op_cpl_vb_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              case (dr_pi_q)
                8'd0: begin
                  rd_q.fs_in_mask <= op_cpl_q.rdata[31:24];
                  rd_q.topology   <= op_cpl_q.rdata[23:16];
                  rd_q.restart    <= op_cpl_q.rdata[6];
                  rd_q.cull       <= op_cpl_q.rdata[3:2];
                  rd_q.front_ccw  <= op_cpl_q.rdata[1];
                  rd_q.fs_fdepth  <= op_cpl_q.rdata[5];
                  rd_q.fs_late    <= op_cpl_q.rdata[4];
                end
                8'd1, 8'd2, 8'd3, 8'd4, 8'd5, 8'd6, 8'd7, 8'd8,
                8'd9, 8'd10, 8'd11, 8'd12, 8'd13, 8'd14, 8'd15,
                8'd16: begin
                  // key by the description's Vk binding number — rast
                  // selects vb_* with attr.binding, not the table index.
                  // Invalid entries carry binding 0 — they must not
                  // clobber a valid entry that already claimed it
                  if (op_cpl_q.rdata[20]) begin
                    dr_vbmask_q[op_cpl_q.rdata[19:16]] <= 1'b1;
                    rd_q.vb_stride[op_cpl_q.rdata[19:16]] <=
                        op_cpl_q.rdata[15:0];
                    // G2a: binding word bit 21 = inputRate INSTANCE
                    rd_q.vb_rate[op_cpl_q.rdata[19:16]] <=
                        op_cpl_q.rdata[21];
                  end
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
                  $display("[DBG] gpaybind i=%0d rd=%08x idx=%0d t=%0t",
                           dr_pi_q, op_cpl_q.rdata, op_cpl_q.rdata[19:16],
                           $time);
`endif
// pragma translate_on
                end
                8'd17, 8'd18, 8'd19, 8'd20,
                8'd21, 8'd22, 8'd23, 8'd24: begin
                  rd_q.attr[4'(dr_pi_q - 8'd17)].valid   <=
                      op_cpl_q.rdata[31];
                  rd_q.attr[4'(dr_pi_q - 8'd17)].loc     <=
                      op_cpl_q.rdata[27:24];
                  rd_q.attr[4'(dr_pi_q - 8'd17)].binding <=
                      op_cpl_q.rdata[23:20];
                  rd_q.attr[4'(dr_pi_q - 8'd17)].fmt     <=
                      op_cpl_q.rdata[19:12];
                  rd_q.attr[4'(dr_pi_q - 8'd17)].offset  <=
                      op_cpl_q.rdata[11:0];
                end
                8'd25: begin
                  // G2a: depth state + dynamic-blend-constants flag +
                  // w25[17:16] static-viewport/scissor flags
                  rd_q.depth_test  <= op_cpl_q.rdata[0];
                  rd_q.depth_write <= op_cpl_q.rdata[1];
                  rd_q.depth_op    <= op_cpl_q.rdata[6:4];
                  rd_q.depth_bias_en <= op_cpl_q.rdata[7];
                  rd_q.stencil_en    <= op_cpl_q.rdata[8];
                  rd_q.depth_clamp   <= op_cpl_q.rdata[15];
                  rd_q.poly_mode     <= op_cpl_q.rdata[10:9];
                  rd_q.rast_discard  <= op_cpl_q.rdata[11];
                  rd_q.depth_bounds_en <= op_cpl_q.rdata[3];
                  rd_q.logic_op_en   <= op_cpl_q.rdata[18];
                  rd_q.logic_op      <= op_cpl_q.rdata[22:19];
                  // TP5: w25[23] = VS module global-side-effect flag —
                  // gates vertex-shader reuse in the rasteriser
                  rd_q.vs_sidefx            <= op_cpl_q.rdata[23];
                  // Vulkan 1.4 extended rasterization bits packed in w25[30:24]
                  rd_q.depth_clamp_zero_one <= op_cpl_q.rdata[24];
                  rd_q.depth_clip_neg_one   <= op_cpl_q.rdata[25];
                  rd_q.msaa_samples         <= (op_cpl_q.rdata[27:26] == 2'd2) ? 3'd4 :
                                               (op_cpl_q.rdata[27:26] == 2'd1) ? 3'd2 : 3'd1;
                  rd_q.sample_shading_en    <= op_cpl_q.rdata[28];
                  rd_q.alpha_to_cov         <= op_cpl_q.rdata[29];
                  rd_q.alpha_to_one         <= op_cpl_q.rdata[30];
                  // w25[31] = FS declares BaryCoordKHR/BaryCoordNoPerspKHR
                  // → the rasterizer emits the 24 B barycentric payload
                  // at FS-in record +144 (bit0 = any-bary for now; the
                  // per-variant bits stay 0 until gated writes land)
                  rd_q.fs_bary_mask         <= {1'b0, op_cpl_q.rdata[31]};
                  rd_q.sample_mask          <= 32'hFFFF_FFFF;
                  rd_q.line_width           <= 32'h3F800000;
                  dr_bcdyn_q       <= op_cpl_q.rdata[2];
                  dr_vpsta_q       <= op_cpl_q.rdata[16];
                  dr_scsta_q       <= op_cpl_q.rdata[17];
                end
                8'd26, 8'd27, 8'd28, 8'd29: begin
                  // per-attachment blend state, apu_rast_blend_t layout
                  rd_q.blend[2'(dr_pi_q - 8'd26)] <=
                      apu_rast_blend_t'(op_cpl_q.rdata);
                end
                8'd30, 8'd31, 8'd32, 8'd33: begin
                  // w30..33: static blendConstants (dynamic ones are
                  // overlaid from bconst_q at the walk's end)
                  if (!dr_bcdyn_q)
                    rd_q.blend_const[2'(dr_pi_q - 8'd30)] <=
                        op_cpl_q.rdata;
                end
                8'd34, 8'd35, 8'd36, 8'd37, 8'd38, 8'd39:
                  // w34..39: baked static VkViewport f32[6]
                  dr_vp_q[3'(dr_pi_q - 8'd34)] <= op_cpl_q.rdata;
                8'd48: rd_q.depth_bias_const <= op_cpl_q.rdata;
                8'd49: rd_q.depth_bias_clamp <= op_cpl_q.rdata;
                8'd50: rd_q.depth_bias_slope <= op_cpl_q.rdata;
                8'd51: begin
                  rd_q.stencil_cmp_mask <= op_cpl_q.rdata[7:0];
                  rd_q.stencil_wr_mask  <= op_cpl_q.rdata[15:8];
                  rd_q.stencil_ref      <= op_cpl_q.rdata[23:16];
                end
                8'd52: begin
                  rd_q.stencil_fail  <= op_cpl_q.rdata[2:0];
                  rd_q.stencil_dfail <= op_cpl_q.rdata[5:3];
                  rd_q.stencil_pass  <= op_cpl_q.rdata[8:6];
                  rd_q.stencil_cmp   <= op_cpl_q.rdata[11:9];
                end
                8'd53: begin
                  rd_q.stencil_cmp_mask_b <= op_cpl_q.rdata[7:0];
                  rd_q.stencil_wr_mask_b  <= op_cpl_q.rdata[15:8];
                  rd_q.stencil_ref_b      <= op_cpl_q.rdata[23:16];
                end
                8'd54: begin
                  rd_q.stencil_fail_b  <= op_cpl_q.rdata[2:0];
                  rd_q.stencil_dfail_b <= op_cpl_q.rdata[5:3];
                  rd_q.stencil_pass_b  <= op_cpl_q.rdata[8:6];
                  rd_q.stencil_cmp_b   <= op_cpl_q.rdata[11:9];
                end
                8'd55: rd_q.depth_bounds_min <= op_cpl_q.rdata;
                8'd56: rd_q.depth_bounds_max <= op_cpl_q.rdata;
                8'd57, 8'd58, 8'd59, 8'd60: begin
                  rd_q.blend[3'(dr_pi_q - 8'd53)] <=
                      apu_rast_blend_t'(op_cpl_q.rdata);
                end
                8'd61: begin
                  // P4 Vulkan 1.0/1.3/1.4 per-field dynamic state mask
                  dr_dynmask_q <= op_cpl_q.rdata[23:0];
                  // lgpt: VS writes gl_PointSize -> VS-out record slot 9
                  // is fresh; the rasteriser may size points from it
                  rd_q.vs_ptsz <= op_cpl_q.rdata[24];
                  // lgpt PointCoord: FS declares the builtin -> raster
                  // emits the {s,t} vec2 at FS-in record +168
                  rd_q.fs_pcoord <= op_cpl_q.rdata[25];
                end
                8'd62, 8'd63, 8'd64, 8'd65,
                8'd66, 8'd67, 8'd68, 8'd69: begin
                  rd_q.attr[4'(dr_pi_q - 8'd54)].valid   <= op_cpl_q.rdata[31];
                  rd_q.attr[4'(dr_pi_q - 8'd54)].loc     <= op_cpl_q.rdata[27:24];
                  rd_q.attr[4'(dr_pi_q - 8'd54)].binding <= op_cpl_q.rdata[23:20];
                  rd_q.attr[4'(dr_pi_q - 8'd54)].fmt     <= op_cpl_q.rdata[19:12];
                  rd_q.attr[4'(dr_pi_q - 8'd54)].offset  <= op_cpl_q.rdata[11:0];
                end
                8'd70:
                  // w70: static VkPipelineRasterizationStateCreateInfo
                  // .lineWidth f32 — overrides the w25 1.0f default; the
                  // dynmask[2] LINE_WIDTH dynamic overlay still wins.
                  rd_q.line_width <= op_cpl_q.rdata;
                // w40..43: baked static VkRect2D i32[4] — explicit so the
                // multi-viewport words (dr_pi_q >= 80) never alias here
                8'd40, 8'd41, 8'd42, 8'd43:
                  dr_sc_q[2'(dr_pi_q - 8'd40)] <= op_cpl_q.rdata;
                default: begin
                  // dr_pi_q >= 80: multi-viewport ObjPay fetch.
                  //   w80..175 = static VkViewport[16] f32[6], element
                  //     dr_vpv_q field dr_vps_q (0=x,1=y,2=w,3=h,4=minz,
                  //     5=maxz) — the counters step once per word.
                  //   w176..239 = static VkRect2D[16] i32[4], element
                  //     (dr_pi_q-176)>>2 field dr_pi_q[1:0] (pure shifts).
                  // w44..47 (module handles), w71 (counts) and w72..79
                  // (pad) never reach a field decode here.
                  if (dr_pi_q >= 8'd80 && dr_pi_q <= 8'd175) begin
                    case (dr_vps_q)
                      3'd0: rd_q.vp_arr[dr_vpv_q].x    <= op_cpl_q.rdata;
                      3'd1: rd_q.vp_arr[dr_vpv_q].y    <= op_cpl_q.rdata;
                      3'd2: rd_q.vp_arr[dr_vpv_q].w    <= op_cpl_q.rdata;
                      3'd3: rd_q.vp_arr[dr_vpv_q].h    <= op_cpl_q.rdata;
                      3'd4: rd_q.vp_arr[dr_vpv_q].minz <= op_cpl_q.rdata;
                      default: rd_q.vp_arr[dr_vpv_q].maxz <= op_cpl_q.rdata;
                    endcase
                  end else if (dr_pi_q >= 8'd176 && dr_pi_q <= 8'd239) begin
                    case (dr_pi_q[1:0])
                      2'd0: rd_q.sc_x_arr[4'((dr_pi_q - 8'd176) >> 2)] <=
                             op_cpl_q.rdata[15:0];
                      2'd1: rd_q.sc_y_arr[4'((dr_pi_q - 8'd176) >> 2)] <=
                             op_cpl_q.rdata[15:0];
                      2'd2: rd_q.sc_w_arr[4'((dr_pi_q - 8'd176) >> 2)] <=
                             op_cpl_q.rdata[15:0];
                      default: rd_q.sc_h_arr[4'((dr_pi_q - 8'd176) >> 2)] <=
                               op_cpl_q.rdata[15:0];
                    endcase
                  end
                end
              endcase
              unique casez ({(dr_pi_q == 8'd43),
                             (dr_pi_q == 8'd60),
                             (dr_pi_q == 8'd71),
                             (dr_pi_q == 8'd175),
                             (dr_pi_q == 8'd239),
                             (dr_pi_q >= 8'd80 && dr_pi_q[3:0] == 4'hF),
                             (dr_pi_q == 8'd15 || dr_pi_q == 8'd31 || dr_pi_q == 8'd63)})
                7'b1zzzzzz: begin
                  if (dr_bcdyn_q) rd_q.blend_const <= bconst_q;
                  if (dr_vpsta_q)
                    rd_q.vp <= '{x: dr_vp_q[0], y: dr_vp_q[1],
                                 w: dr_vp_q[2], h: dr_vp_q[3],
                                 minz: dr_vp_q[4], maxz: dr_vp_q[5]};
                  if (dr_scsta_q) begin
                    rd_q.sc_x <= dr_sc_q[0][15:0];
                    rd_q.sc_y <= dr_sc_q[1][15:0];
                    rd_q.sc_w <= dr_sc_q[2][15:0];
                    rd_q.sc_h <= op_cpl_q.rdata[15:0];
                  end
                  dr_bq   <= '0;
                  dr_pi_q <= 8'd48;
                  begin state_q <= StDrPay; state_io_q <= StDrPay; end
                end
                7'b01zzzzz: begin
                  dr_pi_q <= 8'd61;
                  begin state_q <= StDrPay; state_io_q <= StDrPay; end
                end
                7'b001zzzz: begin
                  dr_vp_sta_n_q <= op_cpl_q.rdata[4:0];
                  dr_sc_sta_n_q <= op_cpl_q.rdata[9:5];
                  begin state_q <= StDrPayW71; state_io_q <= StDrPayW71; end
                end
                7'b0001zzz: begin
                  if (dr_sc_sta_n_q > 5'd1) begin
                    dr_pi_q <= 8'd176;
                    begin state_q <= StDrPay; state_io_q <= StDrPay; end
                  end else begin
                    begin state_q <= StDrVbN; state_io_q <= StDrVbN; end
                  end
                end
                7'b00001zz: begin
                  begin state_q <= StDrVbN; state_io_q <= StDrVbN; end
                end
                7'b000001z,
                7'b0000001: begin
                  dr_pi_q <= dr_pi_q + 8'd1;
                  begin state_q <= StDrPay; state_io_q <= StDrPay; end
                end
                default: begin
                  dr_pi_q <= dr_pi_q + 8'd1;
                  begin state_q <= StDrPayCpl; state_io_q <= StDrPayCpl; end
                end
              endcase
              if (dr_pi_q >= 8'd80 && dr_pi_q < 8'd175) begin
                if (dr_vps_q == 3'd5) begin
                  dr_vps_q <= 3'd0;
                  dr_vpv_q <= dr_vpv_q + 4'd1;
                end else begin
                  dr_vps_q <= dr_vps_q + 3'd1;
                end
              end
            end
          end
          StDrPayW71: begin
            if (dr_dynmask_q[3]) begin
              rd_q.depth_bias_const <= dyn_dbc_q;
              rd_q.depth_bias_clamp <= dyn_dbk_q;
              rd_q.depth_bias_slope <= dyn_dbs_q;
            end
            if (dr_dynmask_q[5]) begin
              rd_q.depth_bounds_min <= dyn_dbmin_q;
              rd_q.depth_bounds_max <= dyn_dbmax_q;
            end
            if (dr_dynmask_q[6]) begin
              rd_q.stencil_cmp_mask   <= dyn_sfm_q;
              rd_q.stencil_cmp_mask_b <= dyn_sbm_q;
            end
            if (dr_dynmask_q[7]) begin
              rd_q.stencil_wr_mask   <= dyn_sfw_q;
              rd_q.stencil_wr_mask_b <= dyn_sbw_q;
            end
            if (dr_dynmask_q[8]) begin
              rd_q.stencil_ref   <= dyn_sfr_q;
              rd_q.stencil_ref_b <= dyn_sbr_q;
            end
            if (dr_dynmask_q[9])  rd_q.cull          <= dyn_cull_q;
            if (dr_dynmask_q[10]) rd_q.front_ccw     <= dyn_ff_q;
            if (dr_dynmask_q[11]) rd_q.topology      <= dyn_top_q;
            if (dr_dynmask_q[13]) rd_q.depth_test    <= dyn_dte_q;
            if (dr_dynmask_q[14]) rd_q.depth_write   <= dyn_dwr_q;
            if (dr_dynmask_q[15]) rd_q.depth_op      <= dyn_dcmp_q;
            if (dr_dynmask_q[16]) rd_q.depth_bounds_en <= dyn_dbn_q;
            if (dr_dynmask_q[17]) rd_q.stencil_en    <= dyn_sten_q;
            if (dr_dynmask_q[18]) begin
              rd_q.stencil_fail    <= dyn_sff_q;
              rd_q.stencil_pass    <= dyn_sfp_q;
              rd_q.stencil_dfail   <= dyn_sfd_q;
              rd_q.stencil_cmp     <= dyn_sfc_q;
              rd_q.stencil_fail_b  <= dyn_sbf_q;
              rd_q.stencil_pass_b  <= dyn_sbp_q;
              rd_q.stencil_dfail_b <= dyn_sbd_q;
              rd_q.stencil_cmp_b   <= dyn_sbc_q;
            end
            if (dr_dynmask_q[19]) rd_q.rast_discard  <= dyn_rsd_q;
            if (dr_dynmask_q[20]) rd_q.depth_bias_en <= dyn_dbe_q;
            if (dr_dynmask_q[21]) rd_q.restart       <= dyn_re_q;
            if (dr_dynmask_q[2])  rd_q.line_width    <= dyn_lw_q;
            if (dr_dynmask_q[22]) begin
              rd_q.stip_en  <= 1'b1;
              rd_q.stip_fac <= dyn_stip_fac_q;
              rd_q.stip_pat <= dyn_stip_pat_q;
            end
            rd_q.vp_cnt <= (dr_vp_sta_n_q != 5'd0)
                           ? 4'(dr_vp_sta_n_q - 5'd1) : vp_cnt_q;
            for (int v = 0; v < 16; v++) begin
              rd_q.vp_arr[v]   <= '{x: vp_arr_q[v][0], y: vp_arr_q[v][1],
                                    w: vp_arr_q[v][2], h: vp_arr_q[v][3],
                                    minz: vp_arr_q[v][4], maxz: vp_arr_q[v][5]};
              rd_q.sc_x_arr[v] <= sc_arr_q[v][0][15:0];
              rd_q.sc_y_arr[v] <= sc_arr_q[v][1][15:0];
              rd_q.sc_w_arr[v] <= sc_arr_q[v][2][15:0];
              rd_q.sc_h_arr[v] <= sc_arr_q[v][3][15:0];
            end
            if (dr_vp_sta_n_q == 5'd1) rd_q.vp_arr[0] <= rd_q.vp;
            if (dr_sc_sta_n_q == 5'd1) begin
              rd_q.sc_x_arr[0] <= rd_q.sc_x;
              rd_q.sc_y_arr[0] <= rd_q.sc_y;
              rd_q.sc_w_arr[0] <= rd_q.sc_w;
              rd_q.sc_h_arr[0] <= rd_q.sc_h;
            end
            rd_q.view_idx <= view_cur_q;
            rd_q.draw_idx <= draw_idx_q;
            if (dr_vp_sta_n_q > 5'd1) begin
              dr_pi_q  <= 8'd80;
              dr_vpv_q <= 4'd0;
              dr_vps_q <= 3'd0;
              begin state_q <= StDrPay; state_io_q <= StDrPay; end
            end else if (dr_sc_sta_n_q > 5'd1) begin
              dr_pi_q <= 8'd176;
              begin state_q <= StDrPay; state_io_q <= StDrPay; end
            end else begin
              begin state_q <= StDrVbN; state_io_q <= StDrVbN; end
            end
          end
          // next valid vertex binding -> shared buffer resolver
          StDrVbN: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] drvb n bq=%0d mask=%04x vbh=%08x stride0=%0d t=%0t",
                     dr_bq, dr_vbmask_q, vb_hnd_q[dr_bq[3:0]],
                     rd_q.vb_stride[0], $time);
`endif
// pragma translate_on
            if (dr_bq == 5'd16) begin
              begin state_q <= StDrIbN; state_io_q <= StDrIbN; end
            end else if (dr_vbmask_q[dr_bq[3:0]] &&
                         vb_hnd_q[dr_bq[3:0]] != 32'h0) begin
              xf_for_q <= 2'd1;
              begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
            end else begin
              dr_bq   <= dr_bq + 5'd1;
              begin state_q <= StDrVbN; state_io_q <= StDrVbN; end
            end
          end
          StDrIbN: begin
            if ((rec_q.ctype ==
                     32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT) ||
                 rec_q.ctype ==
                     32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT) ||
                 rec_q.ctype ==
                     32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT)) &&
                ib_hnd_q != 32'h0) begin
              xf_for_q <= 2'd2;
              begin state_q <= StXfBufReq; state_io_q <= StXfBufReq; end
            end else begin
              begin state_q <= StDsIssue; state_io_q <= StDsIssue; end
            end
          end

          // ---- next record / buffer -----------------------------------
          StNextBuf: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] nextbuf ri=%0d rn=%0d sec=%0d pinned=%0d lost=%0d bufidx=%0d t=%0t",
                     rec_i_q, rec_n_q, sec_v_q, pinned_q[buf_i_q[1:0]],
                     lost_q, buf_i_q, $time);
`endif
// pragma translate_on
            if (rec_i_q + 16'h1 < rec_n_q) begin
              rec_i_q <= rec_i_q + 16'h1;
              begin state_q <= StRdReq; state_io_q <= StRdReq; end
            end else if (sec_v_q) begin
              // §5a G3b-iii: the running secondary hit its count —
              // return to the suspended primary or the next listed
              // secondary
              begin state_q <= StXcPop; state_io_q <= StXcPop; end
            end else begin
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end
          end
          StUnpReq: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            if (lost_q)
              $display("[DBG] unpreq ri=%0d ctype=%0d rn=%0d h0=%08x bufidx=%0d t=%0t",
                       rec_i_q, rec_q.ctype, rec_n_q, rec_q.handle[0],
                       buf_i_q, $time);
`endif
// pragma translate_on
            if (rec_pin_q != 8'h0) begin
              // a record abandoned mid-walk (lost submit) may still
              // hold module pins — its work never issued so the
              // bundle never reached pinq; release before the
              // buffer's own UNPIN
              unp_src_q <= 1'b1;
              unp_ph_q  <= 1'b0;
              unp_ret_q <= StUnpReq;
              begin state_q <= StUnpD; state_io_q <= StUnpD; end
            end else if (!pinned_q[buf_i_q[1:0]]) begin
              begin state_q <= StBufDone; state_io_q <= StBufDone; end      // nothing pinned: skip UNPIN
            end else if (ot_req_ready_i) begin
              begin state_q <= StUnpCpl; state_io_q <= StUnpCpl; end
            end
          end
          StUnpCpl: if (ot_cpl_vb_q) begin state_q <= StBufDone; state_io_q <= StBufDone; end
          StBufDone: begin
            unique casez ({(unp_h_q != unp_t_q), (buf_i_q + 3'd1 < {2'b0, cur_q.nbufs})})
              2'b1z: begin
                unp_ret_q <= StBufDone;
                begin state_q <= StUnpD; state_io_q <= StUnpD; end
              end
              2'b01: begin
                buf_i_q   <= buf_i_q + 3'd1;
                cur_cbd_q <= cur_q.crec[buf_i_q[1:0] + 2'd1];
                rec_i_q   <= '0;
                begin state_q <= StCntReq; state_io_q <= StCntReq; end
              end
              default: begin
                begin state_q <= StFinalDrain; state_io_q <= StFinalDrain; end
              end
            endcase
          end
          // a submit is complete when all its issued work is done
          StFinalDrain: begin
            if (outst_q == 8'h0 ||
                (outst_q == 8'h1 && work_done_i)) begin
              buf_i_q <= '0;
              // G3b-ii: the last works can complete inside the drain —
              // their pin bundles landed in the UNPIN ring and must
              // drain before the submission completes, else a pinned
              // slot outlives the submit and a later module-create FILL
              // can starve forever on an all-pinned victim set
              unp_ph_q  <= 1'b0;
              unp_ret_q <= StCbRes;
              begin state_q <= StUnpD; state_io_q <= StUnpD; end
            end
          end

          // restore each command buffer's EXECUTABLE bit (PENDING was
          // set at submit); a dead slot answers MISS — harmless, the
          // object is gone anyway
          StCbRes: begin
            if (buf_i_q >= {2'b0, cur_q.nbufs}) begin
              begin state_q <= StDone; state_io_q <= StDone; end
            end else if (ot_req_ready_i) begin
              begin state_q <= StCbResCpl; state_io_q <= StCbResCpl; end
            end
          end
          StCbResCpl: if (ot_cpl_vb_q) begin
            buf_i_q <= buf_i_q + 3'd1;
            begin state_q <= StCbRes; state_io_q <= StCbRes; end
          end

          StDone: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] subdone fidx=%0d lost=%0d seq=%0d t=%0t",
                     cur_q.fence_idx, lost_q, done_seq_q, $time);
`endif
// pragma translate_on
            done_seq_q <= done_seq_q + 16'h1;
            // a submission that ended mid-secondary (lost) clears the
            // stack — the next submission must not pop into it
            sec_v_q <= 1'b0;
            if (cur_q.fence_idx != FENCE_NONE &&
                cur_q.fence_idx < 5'(Fences)) begin
              fsig_q[cur_q.fence_idx[$clog2(Fences)-1:0]] <= 1'b1;
              if (lost_q)
                flost_q[cur_q.fence_idx[$clog2(Fences)-1:0]] <= 1'b1;
            end
            begin state_q <= StIdle; state_io_q <= StIdle; end
          end

          // ---- §3a query-pool ops ----------------------------------
          // pool LOOKUP request in flight
          StPayPdHdr: begin
            unique casez ({(pd_st_q == 4'd0), (pd_cnt_q == 16'd0), (pd_wr_q + 5'd1 == 5'(rec_q.imm[2]))})
              3'b1zz: begin
                lost_q <= 1'b1;
                begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
              end
              3'b011: begin
                begin state_q <= pay_ret_q; state_io_q <= pay_ret_q; end
              end
              3'b010: begin
                pd_wr_q <= pd_wr_q + 5'd1;
                pd_hd_q <= 3'd0;
                begin state_q <= StPayReq; state_io_q <= StPayReq; end
              end
              default: begin
                pd_hd_q     <= 3'd4;
                pd_el_q     <= 16'd0;
                pd_el_abs_q <= {16'h0, pd_e0_q};
                pd_wi_q     <= 3'd0;
                begin state_q <= StPayPdClr; state_io_q <= StPayPdClr; end
              end
            endcase
          end
          StPayPdClr: begin
            pd_ew_clr_q <= 1'b1;
            begin state_q <= StPayReq; state_io_q <= StPayReq; end
          end
          StPayPdCommit: begin
            if (!pd_raw_n_q[5]) pd_raw_n_q <= pd_raw_n_q + 6'd1;
            pd_el_abs_q <= pd_el_abs_q + 32'd1;
            unique casez ({pd_el_last_q, pd_wr_last_q})
              2'b11: begin
                begin state_q <= pay_ret_q; state_io_q <= pay_ret_q; end
              end
              2'b10: begin
                pd_wr_q <= pd_wr_q + 5'd1;
                pd_hd_q <= 3'd0;
                begin state_q <= StPayReq; state_io_q <= StPayReq; end
              end
              default: begin
                pd_el_q <= pd_el_q + 16'd1;
                begin state_q <= StPayPdClr; state_io_q <= StPayPdClr; end
              end
            endcase
          end
          StQryLk: if (ot_req_ready_i) begin state_q <= StQryLkC; state_io_q <= StQryLkC; end
          // completion: kind/type/range validation, capture the
          // result-extent word base, then branch per op.  Range and
          // pool-type checks run in 64 bits so a malformed {first,
          // count} pair cannot wrap a 32-bit sum past the bound.
          StQryLkC: if (ot_cpl_vb_q) begin
            automatic logic [3:0] ncv = cp_ncv_w;
            qlk_bad_q     <= (ot_cpl_bad_q) ||
                             (ot_cpl_q.entry.kind != 6'(APU_VN_KIND_VK_QUERY_POOL));
            qlk_cp_ovf_q  <= ({32'h0, cp_first_q} + {32'h0, cp_count_q}) > ot_cpl_q.entry.size;
            qlk_op0_bad_q <= (({1'b0, qry_i_q} + {1'b0, qry_n_q}) > ot_cpl_q.entry.size[32:0]);
            qlk_op2_bad_q <= (ot_cpl_q.entry.aux[7:0] != 8'd0 && ot_cpl_q.entry.aux[7:0] != 8'd1) ||
                             (qry_n_q > 32'd1) ||
                             (qry_open_hit != 4'(QRY_OPEN)) ||
                             (qry_free_hit == 4'(QRY_OPEN));
            qlk_op3_bad_q <= (ot_cpl_q.entry.aux[7:0] != 8'd0 && ot_cpl_q.entry.aux[7:0] != 8'd1) ||
                             (qry_n_q != 32'd0) ||
                             (qry_open_hit == 4'(QRY_OPEN));
            qlk_op4_bad_q <= (|(cp_flags_q & 32'hFFFF_FFF6)) ||
                             (cp_stride_q[63:32] != 32'h0) ||
                             (cp_stride_q[1:0] != 2'b00) ||
                             (cp_dstoff_q[1:0] != 2'b00) ||
                             (cp_flags_q[0] &&
                              (cp_dstoff_q[2:0] != 3'b000 ||
                               (cp_count_q > 32'd1 && cp_stride_q[2:0] != 3'b000))) ||
                             (cp_stride_q <
                              (({28'h0, ncv} + (cp_flags_q[3] ? 32'd1 : 32'd0)) <<
                               (cp_flags_q[0] ? 3 : 2))) ||
                             (cp_count_q > 32'd1 && cp_stride_q == 64'h0);
            qry_end_idx_q <= qry_i_q[15:0] + qry_n_q[15:0];
            qry_type_q    <= ot_cpl_q.entry.aux[7:0];
            qry_stats_q   <= ot_cpl_q.entry.aux[31:8];
            qry_cnt_q     <= ot_cpl_q.entry.size[31:0];
            qry_base_q    <= {16'h0, ot_cpl_q.entry.aux[63:48]} << 6;
            cp_nc_q       <= ncv;
            begin state_q <= StQryLkGo; state_io_q <= StQryLkGo; end
          end
          StQryLkGo: begin
            if (qlk_bad_q) begin
              lost_q <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              unique case (qry_op_q)
                3'd0: begin
                  if (qlk_op0_bad_q) begin
                    lost_q <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    qry_idx_q  <= qry_i_q[15:0];
                    qry_wsub_q <= '0;
                    if (qry_n_q == 32'h0) begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                    else                  begin state_q <= StQryW;    state_io_q <= StQryW; end
                  end
                end
                3'd1: begin
                  if (qry_type_q != 8'd2 || qry_i_q >= qry_cnt_q) begin
                    lost_q <= 1'b1;
                    begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                  end else begin
                    qry_idx_q  <= qry_i_q[15:0];
                    qry_wsub_q <= '0;
                    qry_ts_q   <= ts_cnt_q;
                    qry_nc_q   <= 4'd2;
                    begin state_q <= StQryW; state_io_q <= StQryW; end
                  end
                end
                3'd2: begin
                  unique casez ({(qry_i_q >= qry_cnt_q), (qry_type_q == 8'd2), (qry_n_q != 32'd0), qlk_op2_bad_q})
                    4'b1zzz, 4'b011z, 4'b00z1: begin
                      lost_q <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end
                    4'b010z: begin
                      qry_idx_q  <= qry_i_q[15:0];
                      qry_wsub_q <= '0;
                      qry_ts_q   <= ts_cnt_q;
                      qry_nc_q   <= 4'd2;
                      begin state_q <= StQryW; state_io_q <= StQryW; end
                    end
                    default: begin
                      qry_bp_q    <= qry_pool_q;
                      qry_bi_q    <= qry_i_q[15:0];
                      qry_ti_q    <= qry_free_hit[2:0];
                      qry_drain_q <= 1'b1;
                      qry_post_q  <= 2'd0;
                      begin state_q <= StDrain; state_io_q <= StDrain; end
                    end
                  endcase
                end
                3'd3: begin
                  unique casez ({(qry_i_q >= qry_cnt_q), (qry_type_q == 8'd2), (qry_n_q != 32'd0), qlk_op3_bad_q})
                    4'b1zzz, 4'b011z, 4'b00z1: begin
                      lost_q <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end
                    4'b010z: begin
                      qry_idx_q  <= qry_i_q[15:0];
                      qry_wsub_q <= '0;
                      qry_ts_q   <= ts_cnt_q;
                      qry_nc_q   <= 4'd2;
                      begin state_q <= StQryW; state_io_q <= StQryW; end
                    end
                    default: begin
                      qry_ti_q    <= qry_open_hit[2:0];
                      qry_drain_q <= 1'b1;
                      qry_post_q  <= 2'd1;
                      begin state_q <= StDrain; state_io_q <= StDrain; end
                    end
                  endcase
                end
                default: begin
                  unique casez ({qlk_cp_ovf_q, (cp_count_q == 32'h0), qlk_op4_bad_q})
                    3'b1zz, 3'b001: begin
                      lost_q <= 1'b1;
                      begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
                    end
                    3'b01z: begin
                      begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                    end
                    default: begin
                      cp_tw_q <= 32'(cp_stride_q[31:2]);
                      cp_rw_q <= ({28'h0, cp_nc_q} +
                                  (cp_flags_q[3] ? 32'd1 : 32'd0)) <<
                                 (cp_flags_q[0] ? 1 : 0);
                      begin state_q <= StCpBufReq; state_io_q <= StCpBufReq; end
                    end
                  endcase
                end
              endcase
            end
          end
          // post-drain BEGIN: latch the drained counter snapshot and
          // publish the open entry — single-cycle, then retire record
          StQryBegS: begin
            qry_ov_q[qry_ti_q]      <= 1'b1;
            qry_opool_q[qry_ti_q]   <= qry_bp_q;
            qry_oidx_q[qry_ti_q]    <= qry_bi_q;
            qry_osnap_q[qry_ti_q]   <= qry_stat_i;
            qry_cs_snap_q[qry_ti_q] <= cs_inv_q;
            begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
          end
          // post-drain END: difference the drained counters against
          // the stored baseline, pack deltas into the slot-order
          // counter array (all 11 VkQueryPipelineStatisticFlagBits in
          // ascending spec-bit order 0..10, or occlusion/primitives-gen).
          StQryEndD: begin
            qry_cd_q <= '0;
            if (qry_type_q == 8'd0) begin
              qry_cd_q[4'd0] <= qry_stat_i[95:64] -
                                qry_osnap_q[qry_ti_q][95:64];
              qry_nc_q   <= 4'd1;
            end else begin
              for (int q = 0; q < 11; q++) qry_cd_q[q] <= qry_pack_cd_w[q];
              qry_nc_q <= qry_pack_nc_w;
            end
            qry_idx_q  <= qry_i_q[15:0];
            qry_wsub_q <= '0;
            begin state_q <= StQryW; state_io_q <= StQryW; end
          end
          // extent word write issued; completion advances the walk.
          // reset clears avail once per slot over [first,+count);
          // timestamp/end write word0=avail then counter words
          // wsub=1..nc (timestamp nc=2 -> ts_cnt lo/hi; end nc=popcount)
          StQryW: if (op_req_ready_i) begin state_q <= StQryWC; state_io_q <= StQryWC; end
          StQryWC: if (op_cpl_vb_q) begin
            unique casez ({(op_cpl_bad_q), (qry_op_q == 3'd0)})
              2'b1z: begin
                lost_q  <= 1'b1;
                begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
              end
              2'b01: begin
                if ((qry_idx_q + 16'd1) == qry_end_idx_q) begin
                  begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                end else begin
                  qry_idx_q <= qry_idx_q + 16'd1;
                  begin state_q <= StQryW; state_io_q <= StQryW; end
                end
              end
              default: begin
                if (qry_wsub_q == qry_nc_q) begin
                  if (qry_op_q == 3'd3) qry_ov_q[qry_ti_q] <= 1'b0;
                  begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
                end else begin
                  qry_wsub_q <= qry_wsub_q + 4'd1;
                  begin state_q <= StQryW; state_io_q <= StQryW; end
                end
              end
            endcase
          end

          // ---- COPY_QUERY_POOL_RESULTS walk -------------------------
          // dst VkBuffer LOOKUP: must be bound to a sub-4 GiB
          // DEVICE_MEMORY — the same operand contract the Xfer path
          // enforces
          StCpBufReq: if (ot_req_ready_i) begin state_q <= StCpBufCpl; state_io_q <= StCpBufCpl; end
          StCpBufCpl: if (ot_cpl_vb_q) begin
            if (ot_cpl_bad_q ||
                ot_cpl_q.entry.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE ||
                |ot_cpl_q.entry.size[63:32]) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              cp_ms_q <= ot_cpl_q.entry.bind_mem[15:0];
              cp_mg_q <= ot_cpl_q.entry.bind_mem[31:16];
              cp_bo_q <= ot_cpl_q.entry.bind_offset;
              cp_bs_q <= ot_cpl_q.entry.size;
              begin state_q <= StCpMemReq; state_io_q <= StCpMemReq; end
            end
          end
          // bound memory READSLOT: kind/gen/unbacked/range checks
          // mirror StXfMemCpl; the aperture base + bind offset is the
          // dst window and the clamped buffer extent its capacity
          StCpMemReq: if (ot_req_ready_i) begin state_q <= StCpMemCpl; state_io_q <= StCpMemCpl; end
          StCpMemCpl: if (ot_cpl_vb_q) begin
            cp_mem_bad_q <= (ot_cpl_bad_q) ||
                            (ot_cpl_q.entry.kind != 6'(APU_VN_KIND_VK_DEVICE_MEMORY)) ||
                            (|ot_cpl_q.entry.size[63:32]) ||
                            (ot_cpl_q.entry.gen != cp_mg_q) ||
                            (ot_cpl_q.entry.aux[63:32] == APU_MEM_UNBACKED) ||
                            (cp_bo_q > ot_cpl_q.entry.size);
            cp_rem_m_q   <= ot_cpl_q.entry.size - cp_bo_q;
            cp_xb_q      <= {32'h0, ot_cpl_q.entry.aux[63:32]} + cp_bo_q;
            cp_span_lo_q <= {20'h0, cp_prod_a_w};
            cp_span_hi_q <= {20'h0, cp_prod_b_w};
            begin state_q <= StCpMemGo0a; state_io_q <= StCpMemGo0a; end
          end
          StCpMemGo0a: begin
            cp_xs_q    <= cp_xs_w;
            cp_rem_d_q <= {32'h0, cp_xs_w} - cp_dstoff_q;
            begin state_q <= StCpMemGo0; state_io_q <= StCpMemGo0; end
          end
          StCpMemGo0: begin
            cp_mem_err_q <= cp_mem_bad_q || cp_strd_big_w ||
                            (cp_dstoff_q > {32'h0, cp_xs_q}) ||
                            (cp_span_w > cp_rem_d_q) ||
                            (cp_xb_w[1:0] != 2'b00);
            begin state_q <= StCpMemGo; state_io_q <= StCpMemGo; end
          end
          StCpMemGo: begin
            if (cp_mem_err_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              cp_dst_q   <= cp_xb_w;
              cp_cap_q   <= cp_xs_w;
              cp_rbase_q <= cp_xb_w + cp_dstoff_q;
              cp_waddr_q <= cp_xb_w + cp_dstoff_q;
              cp_i_q     <= '0;
              cp_rb_q    <= '0;
              begin state_q <= StCpRd; state_io_q <= StCpRd; end
            end
          end
          // per-query slot fetch issued; each READN beat lands one
          // completion — beat 0 is availability, beats 1..nc the
          // counter words in slot order
          StCpRd: if (op_req_ready_i) begin state_q <= StCpRdC; state_io_q <= StCpRdC; end
          StCpRdC: if (op_cpl_vb_q) begin
            if (op_cpl_bad_q) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else begin
              if (cp_rb_q == 5'd0)
                cp_av_q <= (op_cpl_q.rdata != 32'h0);
              else
                cp_cw_q[cp_rb_q - 5'd1] <= op_cpl_q.rdata;
              if (cp_rb_q == {1'b0, cp_nc_q}) begin
                cp_fw_q  <= '0;
                begin state_q <= StCpWr; state_io_q <= StCpWr; end
              end else begin
                cp_rb_q  <= cp_rb_q + 5'd1;
              end
            end
          end
          // one formatted 4-byte result word issued; the completion
          // walks the stride — data words then zero pad — and the
          // last word of the last query retires the record
          StCpWr: begin
            cp_wr_addr_q  <= cp_wr_addr;
            cp_wr_wdata_q <= cp_wr_wdata;
            cp_wr_wstrb_q <= cp_wr_wstrb;
            begin state_q <= StCpWrReq; state_io_q <= StCpWrReq; end
          end
          StCpWrReq: if (mp_req_ready_i) begin state_q <= StCpWrC; state_io_q <= StCpWrC; end
          StCpWrC: if (mp_rsp_valid_i) begin
            if (mp_rsp_i.err) begin
              lost_q  <= 1'b1;
              begin state_q <= StUnpReq; state_io_q <= StUnpReq; end
            end else if (cp_fw_q + 32'd1 >= cp_tw_q) begin
              if ({16'h0, cp_i_q} + 32'd1 >= cp_count_q) begin
                begin state_q <= StNextBuf; state_io_q <= StNextBuf; end
              end else begin
                cp_i_q     <= cp_i_q + 16'd1;
                cp_rbase_q <= cp_rbase_q + cp_stride_q;
                cp_waddr_q <= cp_rbase_q + cp_stride_q;
                cp_rb_q    <= '0;
                begin state_q <= StCpRd; state_io_q <= StCpRd; end
              end
            end else begin
              cp_fw_q    <= cp_fw_q + 32'd1;
              cp_waddr_q <= cp_waddr_q + 64'd4;
              begin state_q <= StCpWr; state_io_q <= StCpWr; end
            end
          end

          default: begin state_q <= StIdle; state_io_q <= StIdle; end
        endcase

        if (wd_fire) begin
          dead_q        <= 1'b1;
          lost_q        <= 1'b1;
          outst_q       <= '0;
          devlost_q     <= 1'b1;
          devlost_ctx_q <= cur_q.ctx;
          rec_pin_q     <= '0;
          pinq_h_q      <= '0;
          pinq_t_q      <= '0;
          pinq_due_q    <= '0;
          unp_h_q       <= '0;
          unp_t_q       <= '0;
          unp_ph_q      <= 1'b0;
          unp_src_q     <= 1'b0;
          state_q       <= StUnpReq;
          state_io_q    <= StUnpReq; end
      end
    end

// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
    // debug probe: report the record/state that loses a submission and
    // any non-OK work completion (temporary G1c bring-up aid)
    logic        dbg_lost_q;
    logic [7:0]  dbg_state_q;
    logic [31:0] dbg_ctype_q;
    logic [7:0]  dbg_otst_q;
    logic [31:0] dbg_othnd_q, dbg_otrid_q;
    logic [63:0] dbg_otaux_q;
    logic [2:0]  dbg_hi_q;
    always_ff @(posedge clk_i) begin
      if (lost_q && !dbg_lost_q)
        $display("[DBG] cmdexec lost: state=%0d ctype=%08x wdcode=%0d otst=%0d othnd=%08x otid=%08x otaux=%016x hi=%0d t=%0t",
                 dbg_state_q, dbg_ctype_q, work_done_pl_i.code,
                 dbg_otst_q, dbg_othnd_q, dbg_otrid_q, dbg_otaux_q,
                 dbg_hi_q, $time);
      if (work_done_i && work_done_pl_i.code != 8'(APU_SH_DONE_OK))
        $display("[DBG] cmdexec work fault: code=%0d outst=%0d wid=%08x t=%0t",
                 work_done_pl_i.code, outst_q, work_done_pl_i.work_id, $time);
      if (work_valid_o && work_ready_i)
        $display("[DBG] cmdexec work issue: ctype=%08x rdop=%0d cafmt=%0d cawh=%0dx%0d outst=%0d t=%0t",
                 work_o.ctype, rd_q.op, rd_q.ca[0].fmt, rd_q.ca[0].w,
                 rd_q.ca[0].h,
                 outst_q, $time);
      if (state_q == StDsPipeCpl && ot_cpl_vb_q)
        $display("[DBG] pipecpl: status=%0d kind=%0d aux=%016x phnd=%08x chnd=%08x t=%0t",
                 ot_cpl_q.status, ot_cpl_q.entry.kind, ot_cpl_q.entry.aux,
                 snap_q.pipeline, ot_cpl_q.handle,
                 $time);
      if (state_q == StDrPayCpl && op_cpl_vb_q)
        $display("[DBG] gpay[%0d] = %08x (gpay=%04x) t=%0t",
                 dr_pi_q, op_cpl_q.rdata, rd_gpay_q, $time);
      if (state_q == StBrpPayCpl && op_cpl_vb_q)
        $display("[DBG] rp loadOp=%08x rpay=%04x t=%0t",
                 op_cpl_q.rdata, brp_rpay_q, $time);
      if ((state_q == StBrpVwLoC || state_q == StBrpVwHiC) &&
          op_cpl_vb_q)
        $display("[DBG] fb viewid rd st=%0d = %08x (fpay=%04x) t=%0t",
                 state_q, op_cpl_q.rdata, brp_fpay_q, $time);
      dbg_lost_q  <= lost_q;
      dbg_state_q <= 8'(state_q);
      dbg_ctype_q <= rec_q.ctype;
      dbg_otst_q  <= ot_cpl_q.status;
      dbg_othnd_q <= ot_cpl_q.handle;
      dbg_otrid_q <= ot_req_o.id[31:0];
      dbg_otaux_q <= ot_cpl_q.entry.aux;
      dbg_hi_q    <= h_i_q;
    end
`endif
// pragma translate_on

    // FP0c: split CD_ASM_DISP into DOTO (pipeline/layout/module/
    // issue) vs DRES (descriptor-set layout/pool/row resolution) so the
    // dominant dispatch-assembly sub-cost is visible.
    if (PerfClassEn) begin : gen_pcls
      localparam int unsigned NCLS = 11;
      typedef enum logic [3:0] {
        CD_ASM_REC, CD_ASM_DOTO, CD_ASM_DRES, CD_ASM_DRAW,
        CD_ASM_XFER, CD_ASM_BRP, CD_ASM_EVT, CD_ASM_QRY, CD_WORK,
        CD_CTL, CD_ASM_OTH
      } cmdcls_e;
      function automatic cmdcls_e f_cmdcls(input state_e s);
        if (s inside {
                      StPinReq, StPinCpl, StCntReq, StCntCpl, StRdReq,
                      StRdCpl, StResReq, StResCpl, StUnpReq, StUnpCpl,
                      StSmReq, StSmCpl, StRsReq, StRsLookC, StRsFillC,
                      StUnpD, StPBR, StPBRC
        }) return CD_ASM_REC;
        if (s inside {
                      StDsModR0, StDsModR1, StDsModR2, StDsModRC,
                      StDsPipeReq, StDsPipeCpl, StDsLayReq, StDsLayCpl
        }) return CD_ASM_DOTO;
        if (s inside {
                      StDsSetCk, StDsSetCkN, StDsSlRd, StDsSlRdC, StDsSlHi,
                      StDsSlHiC, StDsSlReq, StDsSlCpl, StDsSetReq,
                      StDsSetCpl, StDsDslReq, StDsDslCpl, StDsPoolReq,
                      StDsPoolCpl, StDsRowNb, StDsRowNbC
        }) return CD_ASM_DRES;
        if (s inside {
                      StDrModR0, StDrModR1, StDrModR2, StDrModR3, StDrModRC0,
                      StDrModRC1, StPayReq, StPayCpl, StDrPay, StDrPayCpl,
                      StDrVbN, StDrIbN
        }) return CD_ASM_DRAW;
        if (s inside {
                      StXfBufReq, StXfBufCpl, StXfMemReq, StXfMemCpl,
                      StXcFetch, StXcFetchC, StXcLk, StXcLkC, StXcPop,
                      StIndRd, StIndRdC
        }) return CD_ASM_XFER;
        if (s inside {
                      StBrpRpReq, StBrpRpCpl, StBrpPayReq, StBrpPayCpl,
                      StBrpFbReq, StBrpFbCpl, StBrpVwLo, StBrpVwLoC,
                      StBrpVwHi, StBrpVwHiC, StBrpVwReq, StBrpVwCpl,
                      StBrpIssue, StBrpClrN
        }) return CD_ASM_BRP;
        if (s inside {
                      StEvSet, StEvSetC, StWvRd, StWvRdC, StWvLk, StWvLkC,
                      StWvWait
        }) return CD_ASM_EVT;
        if (s inside {
                      StQryLk, StQryLkC, StQryW, StQryWC, StQryBegS,
                      StQryEndD, StCpBufReq, StCpBufCpl, StCpMemReq,
                      StCpMemCpl, StCpRd, StCpRdC, StCpWr, StCpWrC
        }) return CD_ASM_QRY;
        if (s inside {
                      StDispatch, StWork, StDrain, StNextBuf, StBufDone,
                      StFinalDrain, StCbRes, StCbResCpl, StDone, StDsIssue,
                      StDsDone
        }) return CD_WORK;
        if (s == StIdle) return CD_CTL;
        return CD_ASM_OTH;
      endfunction
      cmdcls_e cls_q;
      logic    busy_prev_q;
      logic [NCLS-1:0][31:0] cyc_q;
      logic [31:0]           busy_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          cls_q <= CD_CTL; busy_prev_q <= 1'b0; busy_q <= '0;
        end else begin
          cls_q       <= f_cmdcls(state_cls_q);
          busy_prev_q <= (state_cls_q != StIdle);
          if (busy_prev_q) busy_q <= busy_q + 32'd1;
        end
      end
      for (genvar gc = 0; gc < NCLS; gc++) begin : g_cyc_cls
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) cyc_q[gc] <= '0;
          else if (busy_prev_q && (cls_q == cmdcls_e'(gc)))
            cyc_q[gc] <= cyc_q[gc] + 32'd1;
        end
      end
    end
  end
endmodule

// enable-0 fixture for the synthesis screen
module g6lc_apu_cmdexec_fixture
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_mp_pkg::*;
#(parameter bit Enable = 1'b0,
  parameter int unsigned Fences = 16,
  parameter int unsigned WorkBudgetLog2 = 30,
  parameter int unsigned FaultCtxs = 32,
  parameter bit VtxBurstEn = 1'b0) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic               testmode_i,
  input  logic               submit_valid_i,
  output logic               submit_ready_o,
  input  apu_cmdexec_submit_t submit_i,
  output logic               cr_req_valid_o,
  input  logic               cr_req_ready_i,
  output apu_cmdrec_req_t    cr_req_o,
  input  logic               cr_cpl_valid_i,
  output logic               cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t    cr_cpl_i,
  output logic               ot_req_valid_o,
  input  logic               ot_req_ready_i,
  output apu_objtab_req_t    ot_req_o,
  input  logic               ot_cpl_valid_i,
  output logic               ot_cpl_ready_o,
  input  apu_objtab_cpl_t    ot_cpl_i,
  output logic               op_req_valid_o,
  input  logic               op_req_ready_i,
  output apu_objpay_req_t    op_req_o,
  input  logic               op_cpl_valid_i,
  output logic               op_cpl_ready_o,
  input  apu_objpay_cpl_t    op_cpl_i,
  output logic               sm_req_o,
  output apu_sh_sm_req_t     sm_req_pl_o,
  input  logic               sm_gnt_i,
  input  logic               sm_cpl_i,
  input  apu_sh_sm_cpl_t     sm_cpl_pl_i,
  output logic               mp_req_valid_o,
  input  logic               mp_req_ready_i,
  output apu_mp_req_t        mp_req_o,
  input  logic               mp_rsp_valid_i,
  input  apu_mp_rsp_t        mp_rsp_i,
  output logic               work_valid_o,
  input  logic               work_ready_i,
  output apu_cmdexec_work_t  work_o,
  input  logic               work_done_i,
  input  apu_sh_done_t       work_done_pl_i,
  output logic [2:0]         disp_slot_o,
  output apu_sh_desc_t       desc_o,
  output apu_sh_pdsc_wr_t    pdsc_wr_o,
  output logic               pdsc_clr_o,
  output logic [6:0]         push_n_o,
  output logic [2047:0]      push_o,
  output logic [15:0]        done_seq_o,
  output logic [Fences-1:0]  fence_signaled_o,
  output logic [Fences-1:0]  fence_lost_o,
  input  logic [Fences-1:0]  fence_clr_i,
  input  logic [Fences-1:0]  fence_fail_i,
  output apu_xfer_desc_t     xf_o,
  output apu_rast_draw_t     rd_o,
  input  logic               hold_i,
  output logic               idle_o,
  output logic               devlost_valid_o,
  output logic [7:0]         devlost_ctx_o,
  output logic               dead_o,
  output logic               busy_o,
  input  logic [4*32-1:0]    qry_stat_i
);
  g6lc_apu_cmdexec #(.Enable(Enable), .Fences(Fences),
                     .WorkBudgetLog2(WorkBudgetLog2),
                     .FaultCtxs(FaultCtxs), .VtxBurstEn(VtxBurstEn)) i_dut (.*);
endmodule
