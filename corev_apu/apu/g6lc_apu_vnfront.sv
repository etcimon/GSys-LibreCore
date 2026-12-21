// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Venus command front-end sequencer (§4c/§6 of
// architecture/uncore/apu-vulkan-engine.md).  One command at a time:
// `start_i` points at the serialized command stream window and the
// reply window; the sequencer runs vndec, classifies through the
// generated APU_VN_ACT table, performs the ObjTab/CmdRec/cmdexec
// side effects of the action class, then runs vnrep when the command
// carries GENERATE_REPLY.  `done_o` reports {result, rep_words,
// fault}; the queue path publishes the consumed element after done.
//
// Class behaviour:
//   ALLOC      ObjTab.ALLOC of the NEW-role id (or each id of the
//              out-handle blob for multi-creates); parent = first
//              LOOKUP handle; vkCreateBuffer/Image record the created
//              size/extent product in entry.size;
//              vkAllocateCommandBuffers also assigns a cmdrec arena
//              index into aux[7:0] (FULL arena ->
//              VK_ERROR_OUT_OF_DEVICE_MEMORY)
//   RETIRE     ObjTab.RETIRE of the RETIRE-role id; CMDBUF retires
//              also free the arena bit (pre-LOOKUP for aux)
//   BIND       ObjTab.SETBIND(resource, memory, offset)
//   QUERY      LOOKUP validation; exec_w filled for the
//              memory-requirements commands (buffer: size rounded up
//              to 256, align 256, typeBits 3; image: w*h*4 rounded up
//              to 4096, align 4096, typeBits 3), vkEnumeratePhysical
//              Devices (registers the client-supplied PD id, exec
//              count) and vkEnumerateDeviceExtensionProperties
//              (count 0)
//   CB_*       CmdRec.BEGIN/END/RESET + lifecycle SETSTATE
//   RECORD     requires RECORDING; appends the resolved record;
//              vkCmd* on a non-recording buffer marks it INVALID
//   SUBMIT     every blob CB id LOOKUPed, EXECUTABLE required;
//              pushes {fence, crec, chndl} to the executor; marks
//              buffers PENDING
//   WAIT       WaitIdle polls pushed==done_seq; WaitForFences polls
//              the fence mask; GetFenceStatus/ResetFences use the
//              executor's signaled/lost/clear vectors
//   POOL_RESET CmdRec.RESET + state clear for every CB of the pool
//   MAP/NOP_OK LOOKUP validation / no-op
//   UNSUPPORTED VK_ERROR_FEATURE_NOT_PRESENT, no reply program
//
// §7b payload handling (5a-i): the decoder's KEEP stream lands in a
// staging tc_sram (PayStageWords, 32768).  That holds a maximum
// vkCmdUpdateBuffer (65536 bytes + the 4-word header).  A longer
// KEEP stream reports APU_VN_FAULT_PAYLOAD and kills the command
// like any decode fault.
// After decode:
//   ALLOC     VkDescriptorSetLayout/VkPipelineLayout allocate an
//             ObjPay extent first (FULL -> OUT_OF_DEVICE_MEMORY, no
//             object).  §12.3 F5: the layout's payload is a row table,
//             word0={pad,nbind} then per binding {binding,type,count} +
//             {off32,dyn,dynbase} built from the staged quad; aux =
//             {{base,words}, {ndyn, set_bytes}}.  VkPipelineLayout
//             copies staging verbatim (count words prepended) and
//             parks aux[63:32] = {base,words} via SETAUXHI.  Compute
//             pipelines store the whole payload extent once and the
//             first created pipeline object parks it.
//             vkCreateDescriptorPool sums pPoolSizes.descriptorCount
//             into dsum_q, vgpages-allocates dsum*APU_DESC_BYTES of
//             record storage, and mints aux = {{nsets,bump}, base},
//             size = capacity bytes, state = {maxSets, epoch}.
//             vkAllocateDescriptorSets bump-allocates each set's table
//             from the pool (dead pool / maxSets / capacity ->
//             VK_ERROR_OUT_OF_POOL_MEMORY and the rest of the elements
//             echo VK_NULL_HANDLE), zeroes the records through the
//             ap_* port, and mints aux = {layout {gen,slot},
//             poison|ndyn|set_base}, size = pool {gen,slot},
//             state[15:0] = pool epoch.
//   RETIRE    payload kinds free their ObjPay extent from aux[63:32];
//             descriptor pools free their vgpages extent (aux[31:0],
//             size bytes) — minted sets stay in ObjTab but their
//             pool-gen/epoch check turns a dispatch into DEVICE_LOST
//   UPDATE    vkUpdateDescriptorSets writes 32-byte records through
//             ap_*: for each staged write it resolves the set, its
//             pool (epoch + generation — a dead pool skips the write
//             silently) and its layout row (binding-number scan), then
//             per element resolves the buffer, its bound memory
//             (READSLOT) and writes {base,size,kind,flags} at
//             set_base + (off32 + dstArrayElement + i)*32.  Any
//             row miss, type mismatch, array overrun or failed buffer
//             bound-write sets the set's poison bit (aux[31]) so the
//             dispatch is DEVICE_LOST.  Copies resolve src and dst
//             sets the same way and move the record bytes.
//   RECORD    vkCmdPushConstants/vkCmdBindDescriptorSets stream their
//             payloads into the cmdrec per-buffer arena; the record's
//             imm[7] carries the arena base.  BindDescriptorSets
//             resolves each staged set id through ObjTab at record
//             time (a MISS stores a null handle) and emits {handle,
//             ndyn} pairs ahead of the dynamic-offset words.
//             pValues over 256 B takes the INVALID path.
//   POOL_RESET vkResetDescriptorPool bumps the pool's epoch and
//             clears {nsets,bump} — minted sets become dead for any
//             later dispatch (their ObjTab slots persist until
//             destroy/context reset; documented device limit).
//
// exec_w contract (vnrep EXEC words): filled from the front of the
// device profile (APU_VN_PROFILE[0..63]) at command start, then
// overridden by the semantic fills above in reply-program order.
// REXEC chain bodies for arbitrary chained property structs are a
// follow-up (needs a generated skeleton table); the session only
// exercises chains whose reply bodies are RCONST.
//
// Timing impact: one ObjTab/CmdRec/CS transaction per micro-step; the
// widest cones are the 64-word exec fill and the resolve scan.  No
// SRAM; the CB arena bitmap and pool shadow table are flops.
//
// Review checklist: async active-low reset; no latches; single
// always_ff for state; Enable=0 elaborates no datapath.

module g6lc_apu_vnfront
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vnfront_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit          Enable = 1'b0,
  parameter int unsigned Fences = 16,
  parameter int unsigned CbBufs = 16,
  // §7b: decoder payload staging.  32768 words covers
  // vkCmdUpdateBuffer's spec maximum (65536 bytes) plus its
  // 4-word header.  A KEEP stream past this window is still a
  // decode-class PAYLOAD fault.
  parameter int unsigned PayStageWords = 32768,
  // FP0: per-class busy-cycle counters over the front FSM state.  =0
  // elaborates no counter cells (observe-only; never in the datapath).
  parameter bit          PerfClassEn = 1'b0
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic               testmode_i,
  input  logic               start_i,
  input  logic [15:0]        cs_base_i,
  input  logic [15:0]        cs_len_i,
  input  logic [15:0]        rep_base_i,
  input  logic [15:0]        rep_len_i,
  input  logic [7:0]         ctx_i,      // ObjTab ctx tag for this stream
  // shared command-stream read port, handshake form (front reads
  // blob ids while the engines are idle; decoder wins, then rep)
  output logic               cs_re_o,
  output logic [15:0]        cs_addr_o,
  input  logic               cs_ready_i,
  input  logic               cs_rvalid_i,
  input  logic [31:0]        cs_rdata_i,
  input  logic               cs_err_i,
  // reply write port (vnrep writes through; held until rep_ready_i,
  // completed by rep_done_i)
  output logic               rep_we_o,
  output logic [15:0]        rep_addr_o,
  output logic [31:0]        rep_wdata_o,
  input  logic               rep_ready_i,
  input  logic               rep_done_i,
  input  logic               rep_err_i,
  // ObjTab port
  output logic               ot_req_valid_o,
  input  logic               ot_req_ready_i,
  output apu_objtab_req_t    ot_req_o,
  input  logic               ot_cpl_valid_i,
  output logic               ot_cpl_ready_o,
  input  apu_objtab_cpl_t    ot_cpl_i,
  // CmdRec port
  output logic               cr_req_valid_o,
  input  logic               cr_req_ready_i,
  output apu_cmdrec_req_t    cr_req_o,
  input  logic               cr_cpl_valid_i,
  output logic               cr_cpl_ready_o,  // state-gated by pl_sweep_q (pool sweeps)
  input  apu_cmdrec_cpl_t    cr_cpl_i,
  // CmdRec payload stream (APPEND payload producer, §7b)
  output logic               cr_pay_valid_o,
  output logic [31:0]        cr_pay_data_o,
  input  logic               cr_pay_ready_i,
  // ObjPay port (§7b object payload store)
  output logic               op_req_valid_o,
  input  logic               op_req_ready_i,
  output apu_objpay_req_t    op_req_o,
  input  logic               op_cpl_valid_i,
  output logic               op_cpl_ready_o,
  input  apu_objpay_cpl_t    op_cpl_i,
  // ShaderCore residency manager (G3b-ii): module create/destroy and
  // pipeline commit use LOOKUP/FILL/INVAL — the staging/commit ports
  // are internal to shcore now.  sm_req_o is level-held until
  // sm_gnt_i (vgtop arbitrates front > exec > ctl, gated by a FILL
  // in flight); sm_cpl_i pulses the completion.
  output logic               sm_req_o,
  output apu_sh_sm_req_t     sm_req_pl_o,
  input  logic               sm_gnt_i,
  input  logic               sm_cpl_i,
  input  apu_sh_sm_cpl_t     sm_cpl_pl_i,
  // aperture page allocator (§7b/5a-ii, arbitrated in vgtop)
  output logic               pg_req_valid_o,
  input  logic               pg_req_ready_i,
  output apu_vgpages_req_t   pg_req_o,
  input  logic               pg_cpl_valid_i,
  output logic               pg_cpl_ready_o,
  input  apu_vgpages_cpl_t   pg_cpl_i,
  // §12.3 F5: descriptor-record aperture port — vnpump arbitrates
  // this onto the shared mp port (dom=1, aperture-relative byte
  // address, 8-byte beats).  ap_req_o is held until ap_ready_i; every
  // accepted request sees exactly one ap_done_i.
  output logic               ap_req_o,
  output logic               ap_we_o,
  output logic [31:0]        ap_addr_o,
  output logic [63:0]        ap_wdata_o,
  output logic [7:0]         ap_wstrb_o,
  input  logic               ap_ready_i,
  input  logic               ap_done_i,
  input  logic [63:0]        ap_rdata_i,
  input  logic               ap_err_i,
  // cmdexec submit + fence interface
  output logic               ex_submit_valid_o,
  input  logic               ex_submit_ready_i,
  output apu_cmdexec_submit_t ex_submit_o,
  input  logic [15:0]        ex_done_seq_i,
  input  logic [Fences-1:0]  ex_fence_signaled_i,
  input  logic [Fences-1:0]  ex_fence_lost_i,
  output logic [Fences-1:0]  ex_fence_clr_o,
  // §7b exception contract: a QueueSubmit that fails before reaching
  // the executor still completes the fence it carried — cmdexec
  // marks the slot signaled+lost so vkWaitForFences returns
  // DEVICE_LOST instead of polling an unarmed fence forever
  // (the CTS texture wedges were exactly this hang).
  output logic [Fences-1:0]  ex_fence_fail_o,
  // completion
  output logic               busy_o,
  output logic               done_o,
  output logic [31:0]        result_o,
  output logic [15:0]        rep_words_o,
  output logic [3:0]         fault_o
);
  if (!Enable) begin : gen_off
    assign cs_re_o = 1'b0;        assign cs_addr_o = '0;
    assign rep_we_o = 1'b0;       assign rep_addr_o = '0;
    assign rep_wdata_o = '0;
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
    assign ap_req_o = 1'b0;   assign ap_we_o = 1'b0;
    assign ap_addr_o = '0;    assign ap_wdata_o = '0;
    assign ap_wstrb_o = '0;
    assign ex_submit_valid_o = 1'b0; assign ex_submit_o = '0;
    assign ex_fence_clr_o = '0;   assign ex_fence_fail_o = '0;
    assign busy_o = 1'b0;         assign done_o = 1'b0;
    assign result_o = '0;         assign rep_words_o = '0;
    assign fault_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | start_i |
                    cs_rdata_i[0] | cs_ready_i | cs_rvalid_i |
                    cs_err_i | rep_ready_i | rep_done_i | rep_err_i |
                    ot_req_ready_i | ot_cpl_valid_i |
                    (|ot_cpl_i) | cr_req_ready_i | cr_cpl_valid_i |
                    (|cr_cpl_i) | cr_pay_ready_i | op_req_ready_i |
                    op_cpl_valid_i | (|op_cpl_i) |
                    sm_gnt_i | sm_cpl_i | (|sm_cpl_pl_i) |
                    pg_req_ready_i | pg_cpl_valid_i | (|pg_cpl_i) |
                    ex_submit_ready_i | (|ex_done_seq_i) |
                    (|ex_fence_signaled_i) | (|ex_fence_lost_i) |
                    (|cs_base_i) | (|cs_len_i) | (|rep_base_i) |
                    (|rep_len_i);
  end else begin : gen_on
    localparam logic [4:0] FENCE_NONE = 5'd31;

    typedef enum logic [8:0] {
      StIdle, StDec, StDecWait, StResolve, StResCpl, StAct,
      StOtReq, StOtCpl, StCrReq, StCrCpl, StCsRd, StCsCap,
      StBlobRd, StBlobLo, StBlobHi,
      StElemAlloc, StElemAllocCpl, StElemAuxCpl,
      StElemPd, StElemPdCpl,
      StElemSub, StElemSubCpl, StElemSubW,
      StElemFenc, StElemFencCpl,
      StElemRec, StElemRecCpl,
      StElemRetL, StElemRetR, StElemRetCpl, StElemRetPay,
      StAllocGo, StAllocCpl, StAllocAux, StRetCpl, StRetPre,
      StRetKids, StRetPgF,
      StBindMemCk,
      StBind2Rd, StBind2ResC, StBind2MemC, StBind2SetC,
      // §12.3 3d-d: bind-time device backing — ALLOC_HI completion
      // check, DEVBACKED aux write, then the SETBIND (single/array)
      StBindDev, StBindDevCas, StBindSet, StBind2Set,
      StCbGo, StCbCrCpl, StCbSetCpl, StCbPendW,
      StRecFill, StRecApp, StAppendCpl,
      StSubPush, StSubState, StSubStateNext,
      StWaitIdle, StFencPoll, StFencClr,
      StPoolLoop, StPoolSet,
      // §5a G3b-iii: command-buffer descriptor machinery — the CB
      // object parks a 64-word ObjPay descriptor block (aux[63:32])
      // and links into the owning pool's chain at ALLOC; free unlinks
      // (w10/w11), RESETs the record/payload chains and frees the
      // block.  Pool reset/destroy consume the cmdrec RESET_POOL /
      // DESTROY_POOL SWEEP stream (one interim per buffer, pdata =
      // the buffer's own {gen,slot} handle).
      StCbPayC, StCbPoolC, StCbDescW, StCbDescC, StCbLinkN, StCbAuxP,
      StCbAuxP2, StCbFailF, StCbFailR,
      StCbFRd, StCbFU, StCbFF, StCbFU2, StCbFD, StCbFRet,
      StPoolSweep, StPoolSweepS, StPoolDes,
      // §5a G3b-iii: FREE_DESCRIPTOR_SET pools carry a first-fit free
      // list of {off[15:0],len[15:0]} extents (32 B units) in the
      // pool's ObjPay block — w0 = used slots, dead slots are len==0.
      // Parked in the pool's size[63:32] = {base>>6, words}; the
      // record-store capacity keeps size[31:0].
      StDPoolFlC, StDPoolFlF, StDPoolRsF,
      StFlRdNC, StFlSc, StFlScC, StFlWrC, StFlHit, StFlMiss, StFlIns,
      StDsFPl, StDsFLay, StDsFNs, StDsFRet,
      // §7b: payload machinery
      StOpReq, StOpCpl, StStgRd, StStgCap,
      StPayAlcCpl, StPayLoop, StPayNext, StPayWr, StAuxSet,
      StAuxHiCpl,
      // §12.3 F5: generic SETAUX-lo / SETSTATE subroutines
      StAuxLo, StAuxLoCpl, StStSet, StStSetCpl,
      // §12.3 F5: aperture-record port subroutine
      StApReq, StApCpl,
      // §12.3 F5: descriptor-pool create (pPoolSizes sum -> pages)
      //           and reset (epoch++)
      StDPoolSum, StDPoolSumC, StDPoolPgC, StDPoolAuxH,
      StDPoolAuxS,
      StDPoolRs, StDPoolRsK, StDPoolRsHi,
      // §12.3 F5: descriptor-set-layout row build in objpay
      StDslHdrC, StDslRd, StDslPick, StDslEmit,
      StDslWr, StDslWrC, StDslAuxL, StDslHash,
      StDslPtr, StDslPtrC, StDslSamLo, StDslSamHi, StDslSamC,
      StDslSamW0C, StDslSamW1C, StDslFail,
      StDslVfCntC, StDslVfC, StDslFszC,
      // §12.3 F5: descriptor-set allocation element chain
      StDSetLayLo, StDSetLayHi, StDSetLayId, StDSetLayCpl,
      StDSetVdscC, StDSetCntC, StDSetSize,
      StDSetPoolC, StDSetObj, StDSetOCpl, StDSetAuxH,
      StDSetEpoch, StDSetZero, StDSetZeroC, StDSetBump, StDSetBumpC,
      StDiHdr, StDiHdrC, StDiRow, StDiRow0C, StDiRow1C,
      StDiDirWrC,
      StDiPtrC, StDiSam0C, StDiSam1C, StDiWrite, StDiWriteC,
      StDiFail, StDiFailC,
      // §12.3 F5: vkUpdateDescriptorSets — resolve-set and
      // binding-row-scan subroutines, then record writes/copies
      StRsvLuC, StRsvPoolC, StRsvLayC, StRsvHdrC,
      StRowSc, StRowW0C, StRowW1C,
      StUpdHdrC, StUpdSetCpl, StUpdWBegin, StUpdWBad, StUpdSpillC, StUpdWNext,
      StUpdInfo, StUpdInfoC, StUpdBufGo, StUpdBufCpl, StUpdMemCpl,
      StUpdImgRd, StUpdImgGo, StUpdImgVC, StUpdImgIC, StUpdImgMW,
      StUpdImgMC, StUpdImgSC,
      StUpdTexRd, StUpdTexGo, StUpdTexVC, StUpdTexBC, StUpdTexMC,
      StUpdWr0, StUpdWr1, StUpdWr2, StUpdWr3, StUpdWrO, StUpdElemCk,
      StUpdPoisC,
      StUpdCpRd, StUpdCpS, StUpdCpD, StUpdCpDSet, StUpdCpGo,
      StUpdCpPC, StUpdCpRC, StUpdCpBC, StUpdCpNext,
      StPayProd, StPayResLo, StPayResHi, StPayResCpl, StPayCapW,
      StPaySend,
      // §7b/5a-ii + G3b-ii: residency-manager client, module extent
      // staging into ObjPay, pipeline commit, aperture pages
      StSmReq, StSmCpl,
      StShRd, StShWr, StShWrC,
      StShFill, StShFillC, StShFillR,
      StPgReq, StPgCpl,
      StShModObj, StShModCpl,
      StPipeH0, StPipeH1, StPipeH2, StPipeH3, StPipeH4,
      StPipeSpId, StPipeSpOff, StPipeSpSz0, StPipeSpSz1,
      StPipeSpDs0, StPipeSpDs1, StPipeSpDat, StPipeSpLay,
      StPipeLay0, StPipeModCpl, StPipeModPin, StPipeLayCpl,
      StPipeSpAlc, StPipeSpWn, StPipeSpWp, StPipeSpEnd,
      StPipeAlcP, StPipeW1, StPipeW2, StPipeAllocC,
      StPipeAuxC, StPipeAuxCpl, StPipeAuxHiC, StPipeFail,
      StPipeFaux,
      // G3b-ii: module/pipeline retire — RETIRE_LAZY, zombie-safe
      // UNPIN chain (ZDONE frees the module extent + INVALs shcore
      // residency), graphics-block module-handle reads
      StRetLazyC, StRetModI,
      StRetPBR, StRetPBR2, StRetPSW, StRetPipeC,
      StRetUnp, StRetUnpC, StRetUnpF, StRetUnpI,
      StRetPNext, StRetPSChk, StRetPSRd, StRetPFree,
      // G1c: graphics-pipeline element — staged keep-word parse in
      // vk.xml decode order (StGpRd/StGpCap walk a phase counter),
      // the VS/FS module FILL + ObjTab-PIN loop, then the 48-word
      // ObjPay state block + the aux pair; StGpUnr unwinds taken
      // module pins on failure
      StGpRd, StGpCap, StGpModL, StGpModC, StGpFillC, StGpPinC,
      StGpLayC, StGpAlcC, StGpPayW, StGpPayWd, StGpObjC,
      StGpAuxH, StGpUnr,
      // G1c: BeginRenderPass record handles — the staged
      // renderPass/framebuffer ids resolve into rec.handle[0..1]
      StBrpIdLo, StBrpIdHi, StBrpIdCpl,
      // §12.3 C/5b: image layout walk, image/view/sampler create,
      // subresource layout reply
      StImgCk, StImgMip, StImgAuxH, StImgState,
      StImgVwCk, StImgVwAuxH, StSamCk, StSamAuxH, StImgSubRep,
      // §12.3 texel-buffer view create: buffer-bound extent check via a
      // second ObjTab read (mirrors StUpdBufCpl/StUpdMemCpl), then the
      // {range,offset} size + {bufhandle,fmt} aux pack
      StBufVwCk, StBufVwMC, StBufVwAuxH,
      // vkGetQueryPoolResults: pool-field capture + per-query ObjPay
      // slot read (avail word0 + counter words1..nc) -> exec_w_q
      // REXBUF payload; WAIT re-polls until every slot is available
      StQryGo, StQryRd, StQryRdC, StQryFmt, StQryWait, StQryEnd,
      // Vulkan 1.2/1.3/1.4 host helpers: hostQueryReset, BDA memory
      // lookup, timeline semaphore signal, maintenance4 image req
      StQryHostRst, StQryHostRstC, StBdaMemC, StSigSemRd, StSigSemHi,
      StSigSemLk, StSigSemAuxH, StDevImgReqRep,
      StRep, StRepKick, StRepWait, StDone
    } state_e;
    state_e              state_q, ot_ret_q, cr_ret_q, cs_ret_q;
    state_e              pw_ret_q;
    state_e              blob_ret_q, blob_done_q;
    state_e              op_ret_q, stg_ret_q, auxhi_ret_q,
                         auxlo_ret_q, stv_ret_q, ap_ret_q,
                         pro_ret_q, pay_done_q, fl_ret_q;
    state_e              sm_ret_q, pg_ret_q,
                         rsv_ret_q, row_ret_q;

    logic [15:0]         cs_base_q, cs_len_q, rep_base_q, rep_len_q;
    apu_vn_op_t          op_q;
    apu_vn_act_t         act_q;
    logic [31:0]         result_q;
    logic                rep_skip_q;
    logic [15:0]         rep_words_q;
    logic [3:0]          fault_q;

    logic [3:0]          res_i_q;      // resolve / record scan cursor
    logic [3:0]          watch_q;      // q slot whose entry to latch
    logic                pl_sweep_q;   // cmdrec pool-stream in flight —
                                       // gates cr_cpl_ready_o below
    logic [31:0]         hnd_q [8];    // resolved {gen,slot} per q slot
    apu_objtab_entry_t   ent_q;        // watched entry

    apu_objtab_req_t     otr_q;
    apu_cmdrec_req_t     crr_q;
    apu_objpay_req_t     opr_q;
    logic [15:0]         csa_q;
    logic [31:0]         csw_q;

    // §7b payload staging: the decoder's KEEP stream lands in a
    // staging tc_sram; post-decode flows read it back through
    // StStgRd/StStgCap and copy it into ObjPay or the cmdrec arena.
    localparam int unsigned StgBits = $clog2(PayStageWords);
    logic                stg_req, stg_we;
    logic [StgBits-1:0]  stg_addr;
    logic [31:0]         stg_wdata, stg_rdata;
    logic [StgBits:0]    stg_n_q;      // staged word count
    logic                pay_ovf_q;    // KEEP stream > PayStageWords
    logic [StgBits-1:0]  stg_i_q;      // staged read cursor
    logic [31:0]         stg_word_q;   // captured staged word

    logic [31:0]         op_base_q;    // held ObjPay extent {base,words}
    logic [15:0]         op_words_q;
    logic [15:0]         pay_i_q;      // objpay write cursor
    logic [1:0]          prepend_n_q;  // count words prepended to payload
    logic [31:0]         prepend_w_q [2];
    logic [31:0]         hnd_pay_q;    // object {gen,slot} for aux writes
    logic                payf_q;       // retire frees a payload extent
    logic [31:0]         payf_base_q;
    logic [15:0]         payf_words_q;
    logic [31:0]         auxlo_val_q, auxlo_mask_q; // SETAUX operand
    logic [31:0]         stv_val_q, stv_mask_q;     // SETSTATE operand

    // §12.3 F5: descriptor-record aperture port request operand
    logic                ap_we_q;
    logic [31:0]         ap_addr_q;
    logic [63:0]         ap_wdata_q;
    logic [7:0]          ap_wstrb_q;
    logic [63:0]         ap_rd_q;      // read data captured at ap_done_i

    // §12.3 F5: descriptor-pool create (Σ pPoolSizes.descriptorCount)
    logic [15:0]         ds_i_q;       // pPoolSizes element cursor
    logic [63:0]         dsum_q;       // running descriptor count

    // §12.3 F5: descriptor-set-layout row build (§16 record format)
    logic [15:0]         dsl_i_q;      // binding cursor
    logic [2:0]          dsl_h_q;      // five-word binding header cursor
    logic                dsl_k_q;      // row word cursor (2/row)
    logic [15:0]         dsl_b_q;
    logic [7:0]          dsl_t_q;
    logic [15:0]         dsl_c_q;
    // Serial minimum selection avoids a combinational binding sorter.
    logic [15:0]         dsl_scan_q, dsl_last_q, dsl_pick_b_q;
    logic [7:0]          dsl_pick_t_q;
    logic [15:0]         dsl_pick_c_q;
    logic                dsl_pick_v_q;
    logic                dsl_hasimm_q, dsl_imm_q, dsl_pick_imm_q;
    logic [15:0]         dsl_acnt_q, dsl_next_q, dsl_smp_i_q;
    logic [StgBits-1:0]  dsl_pick_smp_q;
    logic [31:0]         dsl_smp_lo_q;
    logic [63:0]         dsl_saux_q;
    logic [19:0]         dsl_off_q;    // running record offset
    logic [15:0]         dsl_dn_q;     // dynamic descriptor count
    logic [15:0]         dsl_recs_q;   // total record count
    // §12.3 F5-d: FNV-1a content hash over the row words (word-step:
    // h = (h ^ w) * 0x01000193 per emitted word, then the final ndyn
    // word) — stored in the DSL entry state[31:0]; dispatch compares
    // content, not object identity
    logic [31:0]         dsl_hash_q;

    // descriptor-set allocation element chain
    logic [31:0]         lay_lo_q;     // staged layout id low word
    logic [15:0]         ent_j_q;      // generic element cursor
    logic [63:0]         ds_layh_q;    // allocated set's layout {gen,slot}
    logic [15:0]         ds_layb_q, ds_layw_q; // layout payload extent
    logic [31:0]         di_base_q;
    logic [15:0]         di_n_q, di_i_q, di_count_q, di_elem_q, di_ptr_q;
    logic [11:0]         di_off_q;
    logic [7:0]          di_type_q;
    logic [1:0]          di_beat_q;
    logic [63:0]         di_sampler_q;
    // D-BIND: full bindrow fields captured during the ObjPay row walk so
    // each row can also be emitted into the set's memory directory
    logic [15:0]         di_bind_q;
    logic                di_dyn_q, di_imm_q;
    logic [3:0]          di_dynbase_q;
    logic [15:0]         ds_sbyt_q;    // layout set-table byte extent
    logic [15:0]         ds_ndyn_q;    // layout dynamic count
    logic [24:0]         ds_sbase_q;   // set-table base (word index)
    logic [15:0]         ds_z_i_q;     // record-zeroing beat cursor
    logic [15:0]         ds_z_n_q;     // record-zeroing beat count
    apu_objtab_entry_t   ds_pent_q;    // pool entry sampled at alloc
    logic                ds_err_q;     // a set element already failed

    // DI-H2 variableDescriptorCount.  vkCreateDescriptorSetLayout can
    // carry a VkDescriptorSetLayoutBindingFlagsCreateInfo pNext that
    // prefixes the staged pay with {bindingCount, pBindingFlags[]};
    // vnfront folds the VARIABLE_DESCRIPTOR_COUNT_BIT (0x8) of each
    // array-ordered flag into dsl_varm_q so the (highest-numbered, last
    // emitted) variable binding is marked on the layout entry's size
    // field.  vkAllocateDescriptorSets can carry a
    // VkDescriptorSetVariableDescriptorCountAllocateInfo pNext prefixing
    // {descriptorSetCount, pDescriptorCounts[]} — one ACTUAL count per
    // set — which shrinks the set's sbyt/ndyn slice and the directory
    // row count.  Absent the alloc struct a variable binding's count is
    // 0 (spec: "variable lengths are considered to be zero").
    logic [APU_DESC_BND-1:0] dsl_varm_q; // bit i = pBindingFlags[i] bit3
    logic [15:0]         dsl_fi_q, dsl_fcnt_q;
    // DI-H2: pay index of the first VkDescriptorSetLayoutBinding record —
    // 0 with no flags prefix, 1+bindingCount with one.  The per-row emit
    // scan re-reads every binding record from this base each pass, so the
    // prefix offset must survive the StDslWrC re-scan stg_i_q reset.
    logic [StgBits-1:0]  dsl_bbase_q;
    logic                dsl_vb_v_q;
    logic [15:0]         dsl_vb_num_q, dsl_vb_max_q;
    logic                dsl_vb_dyn_q;
    logic                ds_vdsc_q;     // alloc pNext has the counts struct
    logic [15:0]         ds_vcnt_q;     // its descriptorSetCount
    logic [StgBits-1:0]  ds_payskip_q;  // pay index of first layout id
    logic [31:0]         ds_vact_q;     // this set's actual var count
    logic                ds_lvb_v_q;    // layout has a variable binding
    logic [15:0]         ds_lvb_num_q;  // variable binding number
    logic [15:0]         ds_lvb_max_q;  // its max descriptorCount
    logic                ds_lvb_dyn_q;  // variable binding is dynamic

    // §12.3 F5: resolve-descriptor-set subroutine (rsv_*) — LOOKUP set,
    // READSLOT pool (epoch), READSLOT layout → rsv_ok/dead/base/nbind
    logic [31:0]         rsv_hnd_q;    // resolved set {gen,slot}
    logic [24:0]         rsv_base_q;   // set_table_base (word index)
    logic [63:0]         rsv_layh_q;   // set's layout {gen,slot}
    logic [31:0]         rsv_phnd_q;   // set's pool {gen,slot}
    logic [15:0]         rsv_ep_q;     // set's pool epoch
    logic [31:0]         rsv_layb_q;   // layout payload base (words)
    logic [15:0]         rsv_nbnd_q;   // layout binding count
    logic                rsv_ok_q, rsv_dead_q;

    // §12.3 F5: binding-row scan subroutine — finds the row whose
    // binding number matches in the layout's objpay table
    logic [15:0]         rw_i_q;       // row cursor
    logic [15:0]         rw_bind_q;    // wanted binding number
    logic                rw_ok_q;
    logic [19:0]         rw_off_q;     // record offset (32B units)
    logic [15:0]         rw_cnt_q;     // array count
    logic [7:0]          rw_typ_q;     // descriptor type
    logic                rw_imm_q, upd_imm_q, cp_imm_q;
    logic                rw_seq_q;     // row scan takes next index (spill)

    // vkUpdateDescriptorSets staged walk
    logic [15:0]         upd_i_q;      // write index
    logic [3:0]          upd_h_q;      // header/info word cursor
    logic [63:0]         upd_dst_q;    // dstSet id
    logic [63:0]         upd_buf_q;    // buffer id
    logic [63:0]         upd_off_q, upd_rng_q;
    logic [31:0]         upd_dstb_q, upd_arr_q, upd_dcnt_q,
                         upd_type_q;
    logic [31:0]         arr_i_q;      // array index within current row
    logic [31:0]         upd_rec_q;    // current record byte address
    logic                upd_bad_q;    // write-level row/type/bounds fail
    logic                upd_pois_q;   // an element needs the poison bit
    logic                upd_elok_q;   // current element resolves clean
    logic                upd_img_q;    // element is an image-family type
    logic [31:0]         upd_eb_q, upd_esz_q; // element {off,size}
    logic [31:0]         upd_mh_q;   // §12.3 3d-d: record mem {gen,slot}
    logic [63:0]         upd_smp_q;    // staged VkSampler id
    logic [63:0]         upd_vw_q;     // image-view aux {hi:lo}
    logic [4:0][31:0]    upd_iw_q;     // record words at +8..+24
    logic [15:0]         ud_mslot_q;   // bound memory slot
    logic [15:0]         ud_mgen_q;    // §12.3 3d-d: bound memory gen
    // §12.3 texel-buffer descriptor element — staged VkBufferView u64
    // handle resolved view->buffer->memory; record carries texdid@+12
    logic [63:0]         upd_texvw_q;  // staged VkBufferView handle
    logic [7:0]          upd_texdid_q; // device format id (record +12)
    logic [31:0]         upd_texoff_q; // view offset  (view.size[31:0])
    logic [31:0]         upd_texrng_q; // view range   (view.size[63:32])
    logic [63:0]         upd_texboff_q;// buffer bind_offset
    logic [63:0]         upd_texbsz_q; // buffer size (bound-extent min)

    // §12.3 texel-buffer view create — captured in StBufVwCk for the
    // bound-extent check in StBufVwMC and the aux/size pack
    logic [15:0]         bvw_mslot_q;  // bound memory slot
    logic [15:0]         bvw_mgen_q;   // bound memory gen at bind time
    logic [63:0]         bvw_boff_q;   // buffer bind_offset
    logic [63:0]         bvw_bsz_q;    // buffer declared size
    logic [31:0]         bvw_buf_q;    // buffer {gen,slot} for aux[31:0]
    logic [7:0]          bvw_did_q;    // device format id (aux[63:32])
    logic [31:0]         bvw_off_q;    // resolved view offset -> size[31:0]
    logic [31:0]         bvw_rng_q;    // resolved view range -> size[63:32]

    // vkUpdateDescriptorSets copies
    logic [15:0]         cp_i_q;       // copy index
    logic [63:0]         cp_src_q, cp_dsid_q; // src/dst set ids
    logic [31:0]         cp_sb_q, cp_sa_q, cp_db_q, cp_da_q, cp_n_q;
    logic [24:0]         cp_sbase_q, cp_dbase_q;  // word indices
    logic [19:0]         cp_soff_q, cp_doff_q;
    logic [15:0]         cp_scnt_q, cp_dcnt2_q;
    logic [3:0]          cp_b_q;       // 8-byte beat cursor
    logic [31:0]         cp_dhnd_q;    // dst set {gen,slot} for poison
    logic                cp_srcbad_q, cp_dead_q;

    // bind-stream producer: {set handle, ndyn} pairs then dyn offsets
    logic [15:0]         pay_pbnd_q;   // 2×bound-set count
    logic [4:0]          pay_ndyn_q;   // ndyn of the set being emitted

    // 3d-b: vkBind{Buffer,Image}Memory2 staged walk — the resource and
    // memory handles live inside the pBindInfos elements (6 staged
    // words each: {res(2), mem(2), off(2)}); imm[0] = bindInfoCount.
    logic [15:0]         b2_i_q;       // element index
    logic [2:0]          b2_h_q;       // staged word cursor
    logic [63:0]         b2_res_q;     // staged resource handle
    logic [63:0]         b2_mem_q;     // staged memory handle
    logic [63:0]         b2_off_q;     // staged memoryOffset
    logic [31:0]         b2_rid_q;     // resolved resource {gen,slot}
    logic [63:0]         b2_rsz_q;     // resource declared size
    // §12.3 3d-d: bind-time backing — memory {gen,slot} for the
    // DEVBACKED/base publish, its size (extent release when the CAS
    // loses to a racing MAP_BLOB), and the array/single flag
    logic [31:0]         bnd_memh_q;
    logic [31:0]         bnd_msz_q;
    logic                bnd_arr_q;

    // cmdrec payload producer
    // The decoder flattens the promoted forms. Keep their command IDs for
    // replay but use the same validation, handle resolution and arena layout.
    logic rec_push, rec_vb;
    assign rec_push = op_q.cmd_type == APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_EXT ||
                      op_q.cmd_type == APU_VN_TYPE_VK_CMD_PUSH_CONSTANTS_2_EXT;
    assign rec_vb = op_q.cmd_type == APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_EXT ||
                    op_q.cmd_type == APU_VN_TYPE_VK_CMD_BIND_VERTEX_BUFFERS_2_EXT;
    logic [15:0]         pay_send_q;   // stream index
    logic [15:0]         pay_send_n_q; // total words
    logic [31:0]         pay_word_q;   // current cr_pay_data_o
    logic [15:0]         pay_nset_q;   // BindDS resolved-handle count
    logic                pay_bind_q;   // stream mode: resolve sets
    logic                pay_vb_q;     // stream mode: BindVB buffers
    // §5a G3b-iii: ExecuteCommands/WaitEvents — the staged u64 object
    // ids resolve into {gen,slot} handles, one payload word each
    logic                pay_hres_q;   // stream mode: resolve ids
    logic [5:0]          pay_hkind_q;  // COMMAND_BUFFER or EVENT

    // §7b/5a-ii + G3b-ii: ShaderCore residency-manager client regs —
    // sm requests carry the full {op,pin,slot,handle,chunk,words}
    // record; the completion's {ok,busy,slot,entry,fault} latches here
    apu_sh_sm_op_e       sm_op_q;
    logic [2:0]          sm_slot_q;
    logic                sm_pin_q;
    logic [31:0]         sm_hnd_q;
    logic [15:0]         sm_chunk_q, sm_words_q;
    logic                sm_ok_q, sm_busy_q;
    logic [2:0]          sm_rslot_q;
    apu_sh_entry_t       sm_entry_q;
    logic [15:0]         shw_i_q;      // pCode stream cursor
    logic [15:0]         shw_n_q;      // pCode word count
    // G3b-ii retire plumbing: module handle being UNPIN'd/INVAL'd and
    // the pipeline's ObjPay block (base + word count)
    logic [31:0]         ret_mh_q, ret_mh1_q;
    logic [31:0]         ret_payb_q;
    // compute pipeline retire: word[2] spec-block key (spec_base|
    // 0x8000_0000, 0 when unspecialized) captured for the extent free
    logic [31:0]         ret_specb_q;
    // G3b-iii: the command pool's {gen,slot} handle, saved when its
    // DESTROY_POOL walk starts — StPoolDes's RETIRE_KIDS needs the
    // parent slot long after the LOOKUP completion has drained
    logic [15:0]         ret_poolh_q;
    logic [15:0]         ret_pw_q;
    state_e              unp_ret_q;
    apu_vgpages_op_e     pg_op_q;
    logic [31:0]         pg_base_q, pg_bytes_q;
    logic                pg_ok_q;
    logic [31:0]         pg_res_q;
    logic [31:0]         rep_null_mask_q; // failed-element null echo
    // vkCreateComputePipelines element state (5-word staged payload)
    logic [63:0]         pl_modid_q, pl_layid_q;
    logic                pl_spec_q;
    logic [5:0]          pl_sn_q, pl_si_q;
    logic [31:0]         pl_sid_q [32];
    logic [31:0]         pl_soff_q [32];
    logic [3:0]          pl_ssz_q [32];
    logic [31:0]         pl_sval_q [32];
    logic [31:0]         pl_sval_hi_q [32];
    logic [31:0]         pl_data_q [16];
    logic [5:0]          pl_dn_q, pl_di_q;
    // spec-blob ObjPay writer: {count, then id/lo/hi per entry};
    // pl_si_q[4:0] is the entry index, pl_spw_q the {id,lo,hi} phase and
    // pl_spo_q the 1-based word offset past the count word
    logic [1:0]          pl_spw_q;
    logic [6:0]          pl_spo_q;
    logic [31:0]         pl_specb_q;   // spec-blob key (bit 31 set)
    logic [31:0]         pl_layh_q;    // layout {gen,slot}
    logic                pl_errv_q;    // first error latched
    // G3b-ii: the pipeline records the module's ObjTab handle and its
    // parked pCode extent {chunk,words} — cmdexec re-FILLs residency
    // from those when the slot was evicted
    logic [31:0]         pl_modh_q, pl_modc_q;
    logic                pl_pin_q;    // module ObjTab pin held
    // G1c: vkCreateGraphicsPipelines element state — the staged keep
    // words parse in vk.xml decode order behind phase counter
    // gp_ph_q; the VS then FS modules go LOOKUP->FILL->ObjTab-PIN
    // (gp_st_q) and the packed 48-word state block lands in ObjPay
    // (layout below at gp_pay_w; w44..47 = per-stage {handle,park}).
    logic                pre_gp_q;    // elements are graphics pipes
    logic [6:0]          gp_ph_q;     // parse phase
    // staged-word cursor — StgBits wide: a 16-viewport + 16-scissor KEEP
    // stream exceeds 255 words and would wrap an 8-bit cursor
    logic [StgBits-1:0]  gp_stg_q;    // staged-word cursor
    logic [63:0]         gp_mod0_q, gp_mod1_q; // VS/FS module ids
    logic                gp_st_q;     // module loop: 0 VS, 1 FS
    logic [1:0]          gp_refs_q;   // ObjTab module pins held
    logic [31:0]         gp_mh0_q, gp_mh1_q;   // module handles
    logic [31:0]         gp_mc0_q, gp_mc1_q;   // module extent parks
    logic [7:0]          gp_fsm_q;    // FS entry.in_mask
    logic                gp_late_q;   // FS entry.fs_late (G3a-i late-Z)
    logic                gp_fdep_q;   // FS entry.fs_fdepth (writes FragDepth)
    logic                gp_bary_q;   // FS entry.fs_bary (BaryCoord payload)
    logic                gp_pcoord_q; // FS entry.fs_pcoord (PointCoord vec2)
    logic [1:0]          gp_scnt_q;   // stageCount: 1 VS-only, 2 VS+FS
    logic                gp_has_vs_q; // a VERTEX stage was captured
    logic                gp_has_fs_q; // a FRAGMENT stage was captured
    logic                gp_cur_fs_q; // stage word being read is FRAGMENT
    logic                gp_vsf_q;    // VS entry.vs_sidefx (TP5 vertex reuse)
    logic                gp_pts_q;    // VS entry.vs_ptsz (lgpt: VS writes gl_PointSize)
    logic [4:0]          gp_nbind_q;
    logic [4:0]          gp_nattr_q;
    logic [4:0]          gp_i_q;      // binding/attr/attach/dyn cursor
    logic [1:0]          gp_sp_q;     // VkGraphicsPipelineCreateInfo.subpass
    logic [7:0]          gp_top_q;    // VkPrimitiveTopology
    logic                gp_re_q;     // primitiveRestartEnable
    logic                gp_dcl_q;    // depthClampEnable
    logic                gp_dcl_z01_q;  // depthClampZeroOne
    logic                gp_dclip_neg1_q; // depthClipControl negativeOneToOne
    logic [1:0]          gp_msaa_q;     // log2(rasterizationSamples): 0=1x, 1=2x, 2=4x
    logic                gp_ssh_q;      // sampleShadingEnable
    logic                gp_a2c_q;      // alphaToCoverageEnable
    logic                gp_a2o_q;      // alphaToOneEnable
    logic [1:0]          gp_poly_q;   // polygonMode, default FILL
    logic                gp_rsd_q;    // rasterizerDiscardEnable
    logic                gp_dbn_q;    // depthBoundsTestEnable
    logic [31:0]         gp_dbmin_q, gp_dbmax_q;
    logic                gp_loe_q;    // logicOpEnable
    logic [3:0]          gp_lop_q;    // VkLogicOp
    logic [2:0]          gp_sff_q, gp_sfp_q, gp_sfd_q, gp_sfc_q;
    logic [7:0]          gp_sfm_q, gp_sfw_q, gp_sfr_q;
    logic [2:0]          gp_sbf_q, gp_sbp_q, gp_sbd_q, gp_sbc_q;
    logic [7:0]          gp_sbm_q, gp_sbw_q, gp_sbr_q;
    logic                gp_dbe_q;    // depthBiasEnable
    logic [31:0]         gp_dbc_q, gp_dbk_q, gp_dbs_q;
    logic [31:0]         gp_lw_q;     // lineWidth f32 bits (static create-info)
    logic [1:0]          gp_cull_q;   // VkCullModeFlags
    logic                gp_ff_q;     // VK_FRONT_FACE_COUNTER_CLOCKWISE
    logic [15:0][21:0]   gp_bnd_q;    // {rate[21], valid[20], binding[19:16], stride[15:0]}
    logic [15:0][31:0]   gp_atr_q;    // {valid[31], loc[27:24], binding[23:20],
                                      //   fmt[19:12], offset[11:0]}
    logic [23:0]         gp_dynmask_q; // Vulkan 1.0/1.3/1.4 per-field dynamic mask
    logic [63:0]         sem_sig_val_q; // vkSignalSemaphore u64 value
    logic [63:0]         sem_sig_id_q;  // vkSignalSemaphore handle id
    logic [1:0]          sem_sig_ph_q;  // staged payload word cursor
    logic [31:0]         bda_boff_q;    // vkGetBufferDeviceAddress bind_off
    // G2a: depth/stencil + per-attachment blend + constants
    logic                gp_dte_q, gp_dwr_q, gp_sten_q;
    logic [2:0]          gp_dcmp_q;
    logic [3:0]          gp_natt_q;   // colorBlend attachmentCount (0..8)
    logic [7:0][31:0]    gp_blend_q;  // apu_rast_blend_t packing
    logic [3:0][31:0]    gp_bconst_q; // static blendConstants f32[4]
    logic                gp_bcdyn_q;  // BLEND_CONSTANTS in pDynamicStates
    logic [7:0]          gp_ndyn_q;   // dynamicStateCount
    // static viewport/scissor: staged pViewportState keep words bake
    // into ObjPay w34..43; the dynamicState ids decide whether the
    // draw assembly takes the record or the streamed shadows
    logic [5:0][31:0]    gp_vp_q;     // VkViewport {x,y,w,h,minz,maxz}
    logic [3:0][31:0]    gp_sc_q;     // VkRect2D {x,y,w,h}
    logic                gp_vpp_q;    // pViewportState present
    logic                gp_vpa_q;    // pViewports element present
    logic                gp_sca_q;    // pScissors element present
    logic                gp_vpdyn_q;  // VIEWPORT in pDynamicStates
    logic                gp_scdyn_q;  // SCISSOR in pDynamicStates
    // static multi-viewport/scissor (multiViewport, maxViewports=16):
    // the staged pViewports/pScissors keep arrays (up to 16 elements each)
    // bake into ObjPay w80..239; w71 carries the static element counts
    // that gate the draw-side fetch.  gp_vp_q/gp_sc_q keep element 0 so
    // the single-viewport w34..43 words stay bit-identical.
    logic [4:0]          gp_vp_cnt_q, gp_sc_cnt_q; // declared viewportCount/scissorCount
    logic [4:0]          gp_vp_n_q,   gp_sc_n_q;   // staged array element counts
    logic [3:0]          gp_vp_i_q,   gp_sc_i_q;   // element cursor while reading StGpRd
    logic [15:0][5:0][31:0] gp_vp_arr_q;            // VkViewport[16] f32[6]
    logic [15:0][3:0][31:0] gp_sc_arr_q;            // VkRect2D[16] i32[4]
    logic [3:0]          gp_pv_q;     // ObjPay viewport stream: element index
    logic [2:0]          gp_ps_q;     // ObjPay viewport stream: field 0..5
    logic                ret_gp_q;    // pipeline retire: aux[6] graphics
    logic [31:0]         auxhi_val_q;  // generic SETAUXHI value

    // §5a G3b-iii: widened to 16 bits for chunked submit lists —
    // blob[].words is 17-bit so words>>1 (u64 elements) fits.
    // The staging SRAM is PayStageWords; a longer KEEP stream
    // faults on the decode path before this cursor is used.
    logic [15:0]         blob_i_q;     // current blob element
    logic                brp_i_q;      // BeginRP handle cursor (0 rp, 1 fb)
    logic [15:0]         blob_n_q;     // element count
    logic                blob_sel_q;
    logic [63:0]         blob_id_q;
    logic [4:0]          are_i_q;      // pool / sub-state cursor
    logic [23:0]         aux_size_q;   // created size blocks for SETAUX
    logic [7:0]          aux_free_q;   // arena idx freed by a CB retire
    logic                aux_free_v_q;

    // §12.3 C/5b: device image-layout mip walk (off(layer,mip) =
    // layer*layer_bytes + Σ pitch_i*h_i, pitch = align(w_m*bpp,64)).
    // Operands come from op_q.imm (create) or ent_q.aux (query).
    logic [4:0]          imw_m_q;      // level cursor
    logic [4:0]          imw_nm_q;     // mipLevels of the operand
    logic [4:0]          imw_tgt_q;    // capture level (5'h1F = none)
    logic [31:0]         imw_acc_q;    // running Σ pitch*h
    logic [15:0]         imw_w_q, imw_h_q;
    logic [7:0]          imw_fmt_q;    // APU_IMG_FMT_* id
    logic [31:0]         imw_lay_q;    // layer_bytes at walk end
    // MSAA: log2(sampleCount) captured at walk seed — from imm[8] for
    // create/device-image ops, from the image entry's state[25:24] for
    // entry-based ops.  imw_lstride_w = imw_lay_q<<imw_smp_q is the true
    // per-array-layer stride (samples*plane); imw_lay_q stays the
    // per-sample plane for mip/slice offsets.
    logic [1:0]          imw_smp_q;
    logic [31:0]         imw_off_q, imw_pit_q;  // off/pitch at tgt
    logic [15:0]         imw_wm_q, imw_hm_q;    // dims at tgt
    state_e              imw_ret_q;
    // vkGetQueryPoolResults (ExecQueryRes): operand + pool fields latched
    // at dispatch; the per-query slot walk reuses opr_q/StOpReq/StOpCpl.
    // Slot word base = {aux[63:48]}<<6; each slot is 16 words with
    // word[0]bit0=avail and words[1..nc] compacted u32 counter deltas.
    logic [31:0]         gq_first_q, gq_count_q, gq_flags_q;
    logic [63:0]         gq_dsize_q, gq_stride_q;
    logic [7:0]          gq_ptype_q;   // pool type aux[7:0]
    logic [31:0]         gq_mask_q;    // stats mask aux[31:8]
    logic [31:0]         gq_pool_q;    // pool capacity entry.size[31:0]
    logic [31:0]         gq_base_q;    // slot extent word base
    logic [31:0]         gq_needed_q;  // count*packed byte count
    logic [31:0]         gq_packed_q;  // bytes per record (stride|rec)
    logic [7:0]          gq_nc_q;      // counters per query (<=4)
    logic [31:0]         gq_qi_q;      // current query index
    logic [4:0]          gq_rd_q;      // slot word read index (0=avail)
    logic                gq_av_q;      // current query availability
    logic [3:0][31:0]    gq_ct_q;      // current query counter deltas
    logic [31:0]         gq_ew_q;      // exec_w_q payload word cursor
    logic                gq_notready_q;// any slot unavailable seen
    // vkCreateImageView: resolved effective range (VK_REMAINING_*)
    logic [3:0]          vw_lvl_q;
    logic [11:0]         vw_lay_q;
    // vkCreateSampler: packed record words (+20..+27 of the descriptor
    // record) parked until the post-alloc aux writes
    logic [31:0]         sam_w0_q, sam_w1_q;
    apu_cmdexec_submit_t sub_q;
    apu_cmdrec_rec_t     rec_q;
    logic [3:0]          rhi_q;
    logic [Fences-1:0]   fmask_q;
    logic                wall_q;
    logic [15:0]         pushed_q;
    // §7b exception contract: set while a QueueSubmit carrying a
    // fence is in flight; cleared when the submit record reaches
    // the executor (the executor then owns the fence's signal) or
    // when the command replies, at which point an armed fence is
    // failed through ex_fence_fail_o.  Covers every failure exit
    // between the two points, present and future.
    logic                sub_armed_q;
    // §7b exception contract: the submission had a rejected element —
    // its resolvable buffers still pushed to the executor (the
    // feedback CB must run) but its fence completes DEVICE_LOST
    logic                sub_lost_q;
    // §5a G3b-iii: chunked submission — a vkQueueSubmit lists up to
    // ~65k command buffers but apu_cmdexec_submit_t carries 4.  The
    // blob walk fills sub_q; accepting an element into an already
    // full chunk first pushes the four (fence masked to FENCE_NONE —
    // only the last chunk carries the fence), marks them PENDING,
    // then resumes at the held element.  sub_pend_* parks the
    // resolved accept until the chunk drains.
    logic                sub_more_q;
    logic [31:0]         sub_pend_crec_q, sub_pend_hndl_q;

    // §5a G3b-iii: command buffers no longer have flop tables —
    // per-buffer state is the ObjPay descriptor block and the pool
    // chain lives in the pool's aux[63:32]; capacity = PayMem.
    logic [31:0]         cbd_q;        // current descriptor word addr
    logic [31:0]         cb_head_q;    // old pool-chain head (link)
    logic [31:0]         cb_poolh_q;   // pool {gen,slot} handle
    logic [4:0]          cbd_wi_q;     // descriptor init write cursor
    logic [31:0]         cb_prv_q, cb_nxt_q;  // unlink {prev,next}
    // §5a G3b-iii: descriptor-pool free list — fl_sig 0 = first-fit
    // scan for fl_len_q, 1 = insert {fl_off_q,fl_len_q} + coalesce
    logic [31:0]         fl_base_q;    // pool's ObjPay block word addr
    logic [7:0]          fl_n_q;       // used slots (block w0)
    logic [7:0]          fl_i_q;       // scan cursor
    logic [7:0]          fl_hit_q;     // alloc hit / first dead slot
    logic [15:0]         fl_off_q, fl_len_q;  // extent in 32 B units
    logic                fl_sig_q;     // 0=alloc scan, 1=free insert
    logic                fl_bump_q;    // set extent came from the list
    logic                fl_live_q;    // scan saw a live extent
    logic [15:0]         ds_olen_q;    // freed set's extent len
    // fence arena: vkCreateFence claims an executor fence index into
    // aux[7:0] (ObjTab slots are global, not per-kind); wait/status/
    // submit resolve the index back out of the entry's aux
    logic [Fences-1:0]   falloc_q;
    logic                aux_fence_q;  // aux_free_q targets falloc_q

    // ---- engines -----------------------------------------------------
    logic        dec_start, dec_re, dec_done, dec_busy;
    logic [15:0] dec_addr;
    apu_vn_op_t  dec_op;
    logic        rep_start, rep_re, rep_done, rep_busy, rep_fault;
    logic [15:0] rep_addr, rep_n;
    logic [APU_VN_EXEC_WORDS*32-1:0] exec_w_q;
    localparam logic [APU_VN_EXEC_WORDS*32-1:0] EXEC_W_ZERO = 32'd0;
    // The first 136 device-profile words packed with word 0 at [31:0]. Loaded
    // as ONE vector — a per-word for/while loop of packed part-select
    // non-blocking writes is not unrolled by older Verilator and
    // silently mis-simulates (exec_w_q keeps stale data; an error-path
    // reply then emits a previous command's exec word).
    localparam logic [APU_VN_EXEC_WORDS*32-1:0] EXEC_W_INIT = {
      APU_VN_PROFILE[135], APU_VN_PROFILE[134], APU_VN_PROFILE[133],
      APU_VN_PROFILE[132], APU_VN_PROFILE[131], APU_VN_PROFILE[130],
      APU_VN_PROFILE[129], APU_VN_PROFILE[128], APU_VN_PROFILE[127],
      APU_VN_PROFILE[126], APU_VN_PROFILE[125], APU_VN_PROFILE[124],
      APU_VN_PROFILE[123], APU_VN_PROFILE[122], APU_VN_PROFILE[121],
      APU_VN_PROFILE[120], APU_VN_PROFILE[119], APU_VN_PROFILE[118],
      APU_VN_PROFILE[117], APU_VN_PROFILE[116], APU_VN_PROFILE[115],
      APU_VN_PROFILE[114], APU_VN_PROFILE[113], APU_VN_PROFILE[112],
      APU_VN_PROFILE[111], APU_VN_PROFILE[110], APU_VN_PROFILE[109],
      APU_VN_PROFILE[108], APU_VN_PROFILE[107], APU_VN_PROFILE[106],
      APU_VN_PROFILE[105], APU_VN_PROFILE[104], APU_VN_PROFILE[103],
      APU_VN_PROFILE[102], APU_VN_PROFILE[101], APU_VN_PROFILE[100],
      APU_VN_PROFILE[99], APU_VN_PROFILE[98], APU_VN_PROFILE[97],
      APU_VN_PROFILE[96], APU_VN_PROFILE[95], APU_VN_PROFILE[94],
      APU_VN_PROFILE[93], APU_VN_PROFILE[92], APU_VN_PROFILE[91],
      APU_VN_PROFILE[90], APU_VN_PROFILE[89], APU_VN_PROFILE[88],
      APU_VN_PROFILE[87], APU_VN_PROFILE[86], APU_VN_PROFILE[85],
      APU_VN_PROFILE[84], APU_VN_PROFILE[83], APU_VN_PROFILE[82],
      APU_VN_PROFILE[81], APU_VN_PROFILE[80], APU_VN_PROFILE[79],
      APU_VN_PROFILE[78], APU_VN_PROFILE[77], APU_VN_PROFILE[76],
      APU_VN_PROFILE[75], APU_VN_PROFILE[74], APU_VN_PROFILE[73],
      APU_VN_PROFILE[72], APU_VN_PROFILE[71], APU_VN_PROFILE[70],
      APU_VN_PROFILE[69], APU_VN_PROFILE[68], APU_VN_PROFILE[67],
      APU_VN_PROFILE[66], APU_VN_PROFILE[65], APU_VN_PROFILE[64],
      APU_VN_PROFILE[63], APU_VN_PROFILE[62], APU_VN_PROFILE[61],
      APU_VN_PROFILE[60], APU_VN_PROFILE[59], APU_VN_PROFILE[58],
      APU_VN_PROFILE[57], APU_VN_PROFILE[56], APU_VN_PROFILE[55],
      APU_VN_PROFILE[54], APU_VN_PROFILE[53], APU_VN_PROFILE[52],
      APU_VN_PROFILE[51], APU_VN_PROFILE[50], APU_VN_PROFILE[49],
      APU_VN_PROFILE[48], APU_VN_PROFILE[47], APU_VN_PROFILE[46],
      APU_VN_PROFILE[45], APU_VN_PROFILE[44], APU_VN_PROFILE[43],
      APU_VN_PROFILE[42], APU_VN_PROFILE[41], APU_VN_PROFILE[40],
      APU_VN_PROFILE[39], APU_VN_PROFILE[38], APU_VN_PROFILE[37],
      APU_VN_PROFILE[36], APU_VN_PROFILE[35], APU_VN_PROFILE[34],
      APU_VN_PROFILE[33], APU_VN_PROFILE[32], APU_VN_PROFILE[31],
      APU_VN_PROFILE[30], APU_VN_PROFILE[29], APU_VN_PROFILE[28],
      APU_VN_PROFILE[27], APU_VN_PROFILE[26], APU_VN_PROFILE[25],
      APU_VN_PROFILE[24], APU_VN_PROFILE[23], APU_VN_PROFILE[22],
      APU_VN_PROFILE[21], APU_VN_PROFILE[20], APU_VN_PROFILE[19],
      APU_VN_PROFILE[18], APU_VN_PROFILE[17], APU_VN_PROFILE[16],
      APU_VN_PROFILE[15], APU_VN_PROFILE[14], APU_VN_PROFILE[13],
      APU_VN_PROFILE[12], APU_VN_PROFILE[11], APU_VN_PROFILE[10],
      APU_VN_PROFILE[9], APU_VN_PROFILE[8], APU_VN_PROFILE[7],
      APU_VN_PROFILE[6], APU_VN_PROFILE[5], APU_VN_PROFILE[4],
      APU_VN_PROFILE[3], APU_VN_PROFILE[2], APU_VN_PROFILE[1],
      APU_VN_PROFILE[0]
    };
    logic [63:0]         pd_id_q;      // last ALLOC'd VkPhysicalDevice id
    logic        front_re;
    logic [15:0] front_addr;
    logic        dec_rdy, rep_cs_rdy, front_rdy;

    logic        dec_pay_v;
    logic [31:0] dec_pay_d;
    g6lc_apu_vndec #(.Enable(1'b1)) i_dec (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .start_i(dec_start), .cs_base_i(cs_base_q), .cs_len_i(cs_len_q),
      .cs_re_o(dec_re), .cs_addr_o(dec_addr), .cs_ready_i(dec_rdy),
      .cs_rvalid_i(cs_rvalid_i), .cs_rdata_i(cs_rdata_i),
      .cs_err_i(cs_err_i),
      .busy_o(dec_busy), .done_o(dec_done), .op_o(dec_op),
      .pay_valid_o(dec_pay_v), .pay_data_o(dec_pay_d));

    // §7b payload staging: KEEP words land here while the decoder
    // runs; post-decode flows read them through StStgRd/StStgCap.
    // TP3a envelope: PayStageWords (default 32768) exceeds the 4096 SRAM
    // depth, so the stage is STG_NT depth tiles of <=4096 x 32 tc_sram.
    // Tile t holds in-bank address stg_addr[STG_LW-1:0] of tile
    // stg_addr[STG_AW-1 -: STG_TW]; the stg_* port interface and the
    // shared write-staging/read-cursor schedule are unchanged
    // (bit-identical).  stg_rdt_q registers the in-flight read's tile
    // (tc_sram rdata_o is registered; stg_addr may already point at the
    // next access at capture time).
    localparam int unsigned STG_AW = StgBits;
    localparam int unsigned STG_LW = (STG_AW > 12) ? 12 : STG_AW;
    localparam int unsigned STG_NT = (STG_AW > STG_LW) ? (1 << (STG_AW - STG_LW)) : 1;
    localparam int unsigned STG_TW = (STG_NT > 1) ? (STG_AW - STG_LW) : 1;
    typedef logic [STG_TW-1:0]              stg_tile_t;
    logic [STG_TW-1:0]                      stg_rdt_q;
    logic [31:0]                            stg_rda [STG_NT];
    wire [STG_TW-1:0]                       stg_tile_w = stg_addr[STG_AW-1 -: STG_TW];
    for (genvar t = 0; t < STG_NT; t++) begin : g_stgt
      tc_sram #(.NumWords(1 << STG_LW), .DataWidth(32), .NumPorts(1),
                .Latency(1), .SimInit("none")) i_pay_stage (
        .clk_i, .rst_ni,
        .req_i(stg_req && ((STG_NT == 1) || (stg_tile_w == stg_tile_t'(t)))),
        .we_i (stg_we  && ((STG_NT == 1) || (stg_tile_w == stg_tile_t'(t)))),
        .addr_i(stg_addr[STG_LW-1:0]),
        .wdata_i(stg_wdata), .be_i('1), .rdata_o(stg_rda[t]));
    end
    assign stg_rdata = stg_rda[stg_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) stg_rdt_q <= '0;
      else if (stg_req && !stg_we) stg_rdt_q <= stg_tile_w;
    end

    g6lc_apu_vnrep #(.Enable(1'b1)) i_rep (
      .clk_i(clk_i), .rst_ni(rst_ni),
      .start_i(rep_start), .op_i(op_q), .result_i(result_q),
      .exec_w_i(exec_w_q), .exec_n_i(16'(APU_VN_EXEC_WORDS)),
      .rep_null_mask_i(rep_null_mask_q),
      .rep_base_i(rep_base_q), .rep_len_i(rep_len_q),
      .cs_base_i(cs_base_q),
      .cs_re_o(rep_re), .cs_addr_o(rep_addr), .cs_ready_i(rep_cs_rdy),
      .cs_rvalid_i(cs_rvalid_i), .cs_rdata_i(cs_rdata_i),
      .cs_err_i(cs_err_i),
      .rep_we_o(rep_we_o), .rep_addr_o(rep_addr_o),
      .rep_wdata_o(rep_wdata_o),
      .rep_ready_i(rep_ready_i), .rep_done_i(rep_done_i),
      .rep_err_i(rep_err_i),
      .busy_o(rep_busy), .done_o(rep_done), .rep_words_o(rep_n),
      .fault_o(rep_fault));

    // CS port arbitration: engines win while running; the front reads
    // blob ids in between.  Requests are held until the shared
    // cs_ready_i; every accepted requester sees exactly one rvalid.
    assign cs_re_o   = dec_re | rep_re | front_re;
    assign cs_addr_o = dec_re ? dec_addr :
                       rep_re ? rep_addr : front_addr;
    assign dec_rdy    = dec_re && cs_ready_i;
    assign rep_cs_rdy = !dec_re && rep_re && cs_ready_i;
    assign front_rdy  = !dec_re && !rep_re && front_re && cs_ready_i;

    assign busy_o      = state_q != StIdle;
    assign done_o      = state_q == StDone;
    assign result_o    = result_q;
    assign rep_words_o = rep_words_q;
    assign fault_o     = fault_q;
    assign ot_cpl_ready_o = 1'b1;
    // interim-completion streams (RESET_POOL/DESTROY_POOL SWEEPs) need
    // a state-gated ready: tied high, each SWEEP/OK is a one-cycle
    // pulse that the ObjTab SETSTATE detour cannot observe — a missed
    // final OK deadlocks the front in StPoolSweep.  With ready low,
    // cmdrec simply holds in StPoolSweep/StCpl until the consumer
    // returns
    assign cr_cpl_ready_o = !pl_sweep_q ||
                            state_q == StPoolSweep || state_q == StPoolDes;

    // ---- helpers (all take the op record explicitly) -----------------
    function automatic logic need_res(input apu_vn_op_t o, input int i);
      return o.qv[i] && o.qkind[i] != 6'd0 && o.q[i] != 64'h0 &&
             (o.qrole[i] == APU_VN_ROLE_LOOKUP ||
              o.qrole[i] == APU_VN_ROLE_OPTIONAL);
    endfunction
    // nth (0-based) resolve-eligible q slot, -1 if absent
    function automatic int lu_slot(input apu_vn_op_t o, input int n);
      int c = 0;
      for (int i = 0; i < 8; i++)
        if (o.qv[i] && o.qkind[i] != 6'd0 &&
            (o.qrole[i] == APU_VN_ROLE_LOOKUP ||
             o.qrole[i] == APU_VN_ROLE_OPTIONAL)) begin
          if (c == n) return i;
          c++;
        end
      return -1;
    endfunction
    function automatic int role_slot(input apu_vn_op_t o,
                                     input logic [2:0] r);
      for (int i = 0; i < 8; i++)
        if (o.qv[i] && o.qrole[i] == r) return i;
      return -1;
    endfunction
    function automatic int data_slot(input apu_vn_op_t o);
      for (int i = 0; i < 8; i++)
        if (o.qv[i] && o.qkind[i] == 6'd0) return i;
      return -1;
    endfunction
    // Low-FO4 constant shift-add FNV-1a: t * 32'h0100_0193 (0 Mul!)
    function automatic logic [31:0] fnv1a_w(input logic [31:0] h,
                                            input logic [31:0] w);
      logic [31:0] t;
      t = h ^ w;
      return ((t << 24) + (t << 8)) + ((t << 7) + (t << 4)) + ((t << 1) + t);
    endfunction
    // §12.3 C/5b: device image-layout helpers — identical formulae to
    // g6lc_apu_xfer (off(layer,mip) = layer*layer_bytes + mip_off)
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
      // NR6/BC: a compressed row is block-columns * block-bytes, so the
      // pitch counts ceil(texels/4) blocks rather than texels.
      if (f_vn_img_is_bc(fmt))
        dw = 16'(({16'h0, dw} + 32'd3) >> 2);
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
    // floor(log2(extent))+1 for extent >= 1.  Caps a mip chain.
    function automatic logic [4:0] f_mipcap(input logic [31:0] ext);
      logic [4:0] n;
      n = 5'd1;
      for (int i = 1; i < 13; i++)
        if ((ext >> i) != 32'h0) n = 5'(i + 1);
      return n;
    endfunction
    // Descriptor dim: 0=2D 1=2D-array 2=1D 3=1D-array 4=3D 5=cube.
    // 7 = unsupported (CUBE_ARRAY and anything else).
    function automatic logic [2:0] f_view_dim(input logic [31:0] vt);
      case (vt)
        32'd0: return 3'd2;
        32'd1: return 3'd0;
        32'd2: return 3'd4;
        32'd3: return 3'd5;
        32'd4: return 3'd3;
        32'd5: return 3'd1;
        default: return 3'd7;
      endcase
    endfunction
    // View type must match the image type.  A cube consumes 6 layers.
    // A 3D view is one subresource layer; the descriptor layer count
    // is the image depth, applied by the caller.
    function automatic logic f_view_compat(
        input logic [1:0]  ity,
        input logic [2:0]  dim,
        input logic [31:0] base,
        input logic [31:0] count,
        input logic [31:0] ilays);
      case (ity)
        2'd0: return dim == 3'd2 || dim == 3'd3;
        2'd1: begin
          if (dim == 3'd0 || dim == 3'd1) return 1'b1;
          if (dim == 3'd5)
            return (count == 32'd6) && ((base + 32'd6) <= ilays);
          return 1'b0;
        end
        2'd2: return (dim == 3'd4) && (base == 32'd0) &&
                     (count == 32'd1);
        default: return 1'b0;
      endcase
    endfunction
    // G1c: vertex-attribute formats the raster engine accepts
    // (R32/R32G32/R32G32B32/R32G32B32A32_SFLOAT + R8G8B8A8_UNORM —
    // mirrors g6lc_apu_rast_pkg APU_RAST_VF_*)
    // Mirrors g6lc_apu_rast f_asz.  A format the gather refuses
    // stays a pipeline-create failure.
    function automatic logic f_vattr_ok(input logic [31:0] f);
      return f == 32'd9  || f == 32'd10 || f == 32'd13 || f == 32'd14 ||
             f == 32'd16 || f == 32'd17 || f == 32'd20 || f == 32'd21 ||
             f == 32'd23 || f == 32'd24 || f == 32'd27 || f == 32'd28 ||
             f == 32'd37 || f == 32'd38 || f == 32'd41 || f == 32'd42 ||
             f == 32'd70 || f == 32'd71 || f == 32'd74 || f == 32'd75 ||
             f == 32'd76 || f == 32'd77 || f == 32'd78 || f == 32'd81 ||
             f == 32'd82 || f == 32'd83 || f == 32'd84 || f == 32'd85 ||
             f == 32'd88 || f == 32'd89 || f == 32'd90 || f == 32'd91 ||
             f == 32'd92 || f == 32'd95 || f == 32'd96 || f == 32'd97 ||
             f == 32'd98 || f == 32'd99 || f == 32'd100 || f == 32'd101 ||
             f == 32'd102 || f == 32'd103 || f == 32'd104 || f == 32'd105 ||
             f == 32'd106 || f == 32'd107 || f == 32'd108 || f == 32'd109;
    endfunction
    // G2a: graphics-pipeline ObjPay state word i (44 words):
    //   w0 = {fs_in_mask[31:24], topology[23:16], nattr[15:12],
    //         nbind[11:7], restart[6], fs_fdepth[5], fs_late[4],
    //         cull[3:2], front_ccw[1], 1'b1}
    //   w1+b = {10'h0, rate[21], valid[20], binding[19:16], stride[15:0]}
    //   w17+a = {valid[31], loc[26:24], binding[23:20], fmt[19:12],
    //            offset[11:0]}
    //   w25 = {14'h0, sc_static[17], vp_static[16], 1'b0,
    //          nattach[14:12], 3'h0[11:9],
    //          stencilTest[8], 1'b0, compareOp[6:4], 1'b0, bc_dyn[2],
    //          depthWrite[1], depthTest[0]}
    //   w26+a = per-attachment VkPipelineColorBlendAttachmentState as
    //           apu_rast_blend_t: {pad[31], mask[30:27], opA[26:24],
    //           dstA[23:19], srcA[18:14], opC[13:11], dstC[10:6],
    //           srcC[5:1], en[0]}
    //   w30+a = static blendConstants f32[4]
    //   w34+a = static VkViewport f32[6] — valid when w25[16]: the
    //           pipeline declared no VK_DYNAMIC_STATE_VIEWPORT and a
    //           non-NULL pViewports, so the draw assembly takes these
    //           instead of the streamed SetViewport shadow
    //   w40+a = static VkRect2D i32[4] — valid when w25[17] (same rule
    //           for VK_DYNAMIC_STATE_SCISSOR)
    //   w44/46 = VS/FS module ObjTab handle {gen,slot} (G3b-ii)
    //   w45/47 = VS/FS module parked pCode extent {chunk[31:16],
    //            words[15:0]} — cmdexec re-FILLs residency from it
    //   w71 = {22'h0, sc_static_n[9:5], vp_static_n[4:0]} — nonzero only
    //         when the matching array was staged AND the field is not
    //         dynamic; >1 gates the w80..239 multi-viewport fetch
    //   w72..79 = pad to the 16-word line boundary at w80
    //   w80..175 = static VkViewport[16] f32[6] (multiViewport)
    //   w176..239 = static VkRect2D[16] i32[4] (multiViewport)
    // static counts are nonzero only when the array was staged AND the
    // field is not dynamic; >1 element marks the multi-viewport ObjPay
    wire [4:0]  gp_vp_sta_n = (gp_vpa_q && !gp_vpdyn_q) ? gp_vp_n_q : 5'd0;
    wire [4:0]  gp_sc_sta_n = (gp_sca_q && !gp_scdyn_q) ? gp_sc_n_q : 5'd0;
    wire        gp_mvp_w    = (gp_vp_sta_n > 5'd1) || (gp_sc_sta_n > 5'd1);
    wire [15:0] gp_pay_words_w = gp_mvp_w ? 16'd240 : 16'd72;
    function automatic logic [31:0] gp_pay_w(input logic [7:0] i);
      if (i == 7'd0)
        return {gp_fsm_q, gp_top_q, gp_nattr_q[3:0], gp_nbind_q,
                gp_re_q, gp_fdep_q, gp_late_q, gp_cull_q, gp_ff_q, 1'b1};
      if (i < 7'd17)
        return {10'h0, gp_bnd_q[4'(i - 7'd1)]};
      if (i < 7'd25)
        return gp_atr_q[3'(i - 7'd17)];
      if (i == 7'd25)
        // [31] = gp_bary_q (FS declares BaryCoord*KHR → rast emits the
        // 24 B barycentric payload at FS-in record +144); [23] = gp_vsf_q
        // (TP5 VS-side-effect flag); [30:24] = Vulkan 1.4
        // depthClampZeroOne, depthClipNegOne, MSAA samples, sampleShading,
        // alphaToCoverage, alphaToOne
        return {gp_bary_q, gp_a2o_q, gp_a2c_q, gp_ssh_q, gp_msaa_q,
                gp_dclip_neg1_q, gp_dcl_z01_q, gp_vsf_q, gp_lop_q, gp_loe_q,
                gp_sca_q && !gp_scdyn_q, gp_vpa_q && !gp_vpdyn_q,
                gp_dcl_q, gp_natt_q[2:0], gp_rsd_q, gp_poly_q, gp_sten_q, gp_dbe_q,
                gp_dcmp_q, gp_dbn_q, gp_bcdyn_q, gp_dwr_q, gp_dte_q};
      if (i < 7'd30)
        return gp_blend_q[2'(i - 7'd26)];
      if (i < 7'd34)
        return gp_bconst_q[2'(i - 7'd30)];
      if (i < 7'd40)
        return gp_vp_q[3'(i - 7'd34)];
      if (i < 7'd44)
        return gp_sc_q[2'(i - 7'd40)];
      // G3b-ii: per-stage module descriptors for cmdexec's residency
      // resolve — {handle}, then the parked pCode {chunk,words}
      if (i == 7'd44) return gp_mh0_q;
      if (i == 7'd45) return gp_mc0_q;
      if (i == 7'd46) return gp_mh1_q;
      if (i == 7'd47) return gp_mc1_q;
      if (i == 7'd48) return gp_dbc_q;
      if (i == 7'd49) return gp_dbk_q;
      if (i == 7'd50) return gp_dbs_q;
      if (i == 7'd51) return {8'h0, gp_sfr_q, gp_sfw_q, gp_sfm_q};
      if (i == 7'd52)
        return {20'h0, gp_sfc_q, gp_sfp_q, gp_sfd_q, gp_sff_q};
      if (i == 7'd53) return {8'h0, gp_sbr_q, gp_sbw_q, gp_sbm_q};
      if (i == 7'd54)
        return {20'h0, gp_sbc_q, gp_sbp_q, gp_sbd_q, gp_sbf_q};
      if (i == 7'd55) return gp_dbmin_q;
      if (i == 7'd56) return gp_dbmax_q;
      // 8-colour-attachment extension: blend states for colour
      // attachments 4..7 ride words w57..60
      if (i >= 7'd57 && i <= 7'd60)
        return gp_blend_q[3'(i - 7'd53)];
      // P4 Vulkan 1.4 draw-state extension: w61 = 24-bit per-field
      // dynamic state mask + lgpt vs_ptsz at [24]; w62..69 = vertex
      // attributes 8..15.
      if (i == 7'd61)
        // [25] = gp_pcoord_q (FS declares PointCoord → rast emits the
        // 8 B {s,t} vec2 at FS-in record +168); [24] = gp_pts_q (VS
        // writes gl_PointSize); [23:0] = per-field dynamic mask
        return {6'h0, gp_pcoord_q, gp_pts_q, gp_dynmask_q};
      if (i >= 7'd62 && i <= 7'd69)
        return gp_atr_q[4'(i - 7'd54)];
      // w70 = static VkPipelineRasterizationStateCreateInfo.lineWidth
      // f32 bits — cmdexec seeds rd_q.line_width from it (dynamic
      // VK_DYNAMIC_STATE_LINE_WIDTH still overrides via dyn_lw_q)
      if (i == 8'd70)
        return gp_lw_q;
      // w71 = {22'h0, sc_static_n[9:5], vp_static_n[4:0]} — the static
      // element counts cmdexec uses to gate the multi-viewport fetch
      if (i == 8'd71)
        return {22'h0, gp_sc_sta_n, gp_vp_sta_n};
      // w72..79 pad to the 16-word ObjPay line boundary at w80
      if (i >= 8'd72 && i < 8'd80)
        return 32'h0;
      // w80..175 = static VkViewport[16] f32[6] — streamed through the
      // {gp_pv_q,gp_ps_q} counters (avoids a combinational /6 %6); the
      // counters step once per written word in StGpPayWd
      if (i >= 8'd80 && i < 8'd176)
        return gp_vp_arr_q[gp_pv_q][gp_ps_q];
      // w176..239 = static VkRect2D[16] i32[4] — pure function of i:
      // element = (i-176)>>2, field = (i-176)[1:0] (shifts, no divide)
      if (i >= 8'd176 && i <= 8'd239)
        return gp_sc_arr_q[4'((i - 8'd176) >> 2)][2'(i - 8'd176)];
      return '0;
    endfunction
    // wire format -> device id, or 8'hFF unsupported
    function automatic logic [7:0] f_img_fmt(input logic [31:0] f);
      return f < 32'd256 ? APU_VN_IMG_FMT[f[7:0]] : 8'hFF;
    endfunction
    // fp32 -> unsigned q4.4 (clamp [0, 15.9375], round-to-nearest) for
    // the sampler record's minLod/maxLod/bias fields
    function automatic logic [7:0] f_f32_q44(input logic [31:0] f);
      logic [31:0] p;
      logic [8:0]  sh;
      logic [31:0] r;
      // q4.4 = mantissa >> (146-e): {1,frac} * 2^(e-150) rounds to
      // value*16; clamp at 0xFF like the model (min(0xFF, ...))
      p  = 32'({1'b1, f[22:0]});
      sh = 9'd146 - {1'b0, f[30:23]};
      if (f[31])              return 8'h00;
      if (f[30:23] >= 8'd131) return 8'hff;    // f >= 16
      r = (p + (32'h1 << (sh - 9'd1))) >> sh;
      return r > 32'd255 ? 8'hff : r[7:0];
    endfunction
    function automatic logic [7:0] fence_free();
      for (int i = 0; i < Fences; i++)
        if (!falloc_q[i]) return 8'(i);
      return 8'hFF;
    endfunction

    localparam int ExecNone = 0, ExecBufReq = 1, ExecImgReq = 2,
                 ExecEnumPd = 3, ExecEnumExt = 4, ExecMres = 5,
                 ExecEnumQf2 = 6, ExecEnumQGrp = 7, ExecExtBuf = 8,
                 ExecExtZero = 9, ExecSparse = 10, ExecFmt = 11,
                 ExecImgFmt = 12, ExecImgSub = 13, ExecQueryRes = 14,
                 ExecBufAddr = 15, ExecSemVal = 16, ExecGran = 17,
                 ExecToolZero = 18, ExecDslSup = 19, ExecPeerMem = 20,
                 ExecDevBufReq = 21, ExecDevImgReq = 22, ExecPrivGet = 23,
                 ExecZeroU64 = 24;
    function automatic int exec_kind(input logic [31:0] t);
      case (t)
        APU_VN_TYPE_VK_GET_BUFFER_MEMORY_REQUIREMENTS_EXT,
        APU_VN_TYPE_VK_GET_BUFFER_MEMORY_REQUIREMENTS_2_EXT:
          return ExecBufReq;
        APU_VN_TYPE_VK_GET_DEVICE_BUFFER_MEMORY_REQUIREMENTS_EXT:
          return ExecDevBufReq;
        APU_VN_TYPE_VK_GET_IMAGE_MEMORY_REQUIREMENTS_EXT,
        APU_VN_TYPE_VK_GET_IMAGE_MEMORY_REQUIREMENTS_2_EXT:
          return ExecImgReq;
        APU_VN_TYPE_VK_GET_DEVICE_IMAGE_MEMORY_REQUIREMENTS_EXT:
          return ExecDevImgReq;
        APU_VN_TYPE_VK_ENUMERATE_PHYSICAL_DEVICES_EXT:
          return ExecEnumPd;
        APU_VN_TYPE_VK_ENUMERATE_DEVICE_EXTENSION_PROPERTIES_EXT:
          return ExecEnumExt;
        APU_VN_TYPE_VK_GET_MEMORY_RESOURCE_PROPERTIES_MESA_EXT:
          return ExecMres;
        // 3d-b stock-stack gates
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_QUEUE_FAMILY_PROPERTIES_2_EXT:
          return ExecEnumQf2;
        APU_VN_TYPE_VK_ENUMERATE_PHYSICAL_DEVICE_GROUPS_EXT:
          return ExecEnumQGrp;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_EXTERNAL_BUFFER_PROPERTIES_EXT:
          return ExecExtBuf;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_EXTERNAL_FENCE_PROPERTIES_EXT,
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_PROPERTIES_EXT:
          return ExecExtZero;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_SPARSE_IMAGE_FORMAT_PROPERTIES_2_EXT:
          return ExecSparse;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_FORMAT_PROPERTIES_EXT,
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_FORMAT_PROPERTIES_2_EXT:
          return ExecFmt;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_IMAGE_FORMAT_PROPERTIES_EXT,
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_IMAGE_FORMAT_PROPERTIES_2_EXT:
          return ExecImgFmt;
        APU_VN_TYPE_VK_GET_IMAGE_SUBRESOURCE_LAYOUT_EXT,
        APU_VN_TYPE_VK_GET_IMAGE_SUBRESOURCE_LAYOUT_2_EXT,
        APU_VN_TYPE_VK_GET_DEVICE_IMAGE_SUBRESOURCE_LAYOUT_EXT:
          return ExecImgSub;
        APU_VN_TYPE_VK_GET_QUERY_POOL_RESULTS_EXT:
          return ExecQueryRes;
        APU_VN_TYPE_VK_GET_BUFFER_DEVICE_ADDRESS_EXT,
        APU_VN_TYPE_VK_GET_BUFFER_OPAQUE_CAPTURE_ADDRESS_EXT,
        APU_VN_TYPE_VK_GET_DEVICE_MEMORY_OPAQUE_CAPTURE_ADDRESS_EXT:
          return ExecBufAddr;
        APU_VN_TYPE_VK_GET_SEMAPHORE_COUNTER_VALUE_EXT:
          return ExecSemVal;
        APU_VN_TYPE_VK_GET_RENDER_AREA_GRANULARITY_EXT,
        APU_VN_TYPE_VK_GET_RENDERING_AREA_GRANULARITY_EXT:
          return ExecGran;
        APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_TOOL_PROPERTIES_EXT:
          return ExecToolZero;
        APU_VN_TYPE_VK_GET_DESCRIPTOR_SET_LAYOUT_SUPPORT_EXT:
          return ExecDslSup;
        APU_VN_TYPE_VK_GET_DEVICE_GROUP_PEER_MEMORY_FEATURES_EXT:
          return ExecPeerMem;
        APU_VN_TYPE_VK_GET_PRIVATE_DATA_EXT:
          return ExecPrivGet;
        APU_VN_TYPE_VK_GET_DEVICE_MEMORY_COMMITMENT_EXT,
        APU_VN_TYPE_VK_GET_PIPELINE_CACHE_DATA_EXT:
          return ExecZeroU64;
        default: return ExecNone;
      endcase
    endfunction

    function automatic logic [31:0] err_of(apu_objtab_status_e s);
      return s == APU_OBJTAB_FULL ? APU_VK_ERROR_OUT_OF_DEVICE_MEMORY
                                  : APU_VK_ERROR_UNKNOWN;
    endfunction

    // §7b: object kinds that carry an ObjPay payload extent in
    // aux[63:32] = {base[15:0], words[15:0]}
    function automatic logic is_pay_kind(input logic [5:0] k);
      // §7b/5a-ii: pipelines no longer park an ObjPay extent — the
      // staged payload is consumed at creation and the object keeps
      // {slot, layout} in aux instead.  §12.3 F5: descriptor sets
      // store their records in aperture memory, not ObjPay — only the
      // layout tables still carry an extent.
      return k == 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT) ||
             k == 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT) ||
             // G1c: render pass / framebuffer park the verbatim keep
             // words (attachments, subpass refs; rp id, view ids, w/h/l)
             k == 6'(APU_VN_KIND_VK_RENDER_PASS) ||
             k == 6'(APU_VN_KIND_VK_FRAMEBUFFER);
    endfunction
    // 5a-ii/§12.3 F5: kinds whose retire needs a pre-LOOKUP (aux
    // carries a ShaderCore slot, a vgpages extent or a payload extent)
    function automatic logic is_auxret_kind(input logic [5:0] k);
      return k == 6'(APU_VN_KIND_VK_SHADER_MODULE) ||
             k == 6'(APU_VN_KIND_VK_PIPELINE) ||
             k == 6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
             k == 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) ||
             // §5a G3b-iii: a command pool's destroy walks the buffer
             // chain (aux[63:32] head) before RETIRE_KIDS
             k == 6'(APU_VN_KIND_VK_COMMAND_POOL) ||
             // query pools park their result-slot extent in aux[63:32]
             // — retire must LOOKUP-read it before freeing
             k == 6'(APU_VN_KIND_VK_QUERY_POOL) ||
             k == 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT);
    endfunction
    // §12.3 F5: descriptor types that carry pBufferInfo staged words
    // (UNIFORM/STORAGE_BUFFER + their *_DYNAMIC forms)
    function automatic logic is_buf_typ(input logic [7:0] t);
      return t == 8'd6 || t == 8'd7 || t == 8'd8 || t == 8'd9;
    endfunction
    // §12.3 C/5b: types that stage VkDescriptorImageInfo {sampler u64,
    // imageView u64, imageLayout u32} — SAMPLER, COMBINED_IMAGE_SAMPLER,
    // SAMPLED_IMAGE, STORAGE_IMAGE
    function automatic logic is_img_typ(input logic [7:0] t);
      return t <= 8'd3;
    endfunction
    // §12.3 texel-buffer types staging pTexelBufferView — a VkBufferView
    // u64 handle (2 staged words), resolved view->buffer->memory
    function automatic logic is_tex_typ(input logic [7:0] t);
      return t == 8'd4 || t == 8'd5;
    endfunction
    // staged words consumed per element of a descriptor write
    function automatic logic [4:0] upd_stride(input logic [7:0] t);
      if (is_buf_typ(t)) return 5'd6;
      if (is_img_typ(t)) return 5'd5;
      if (is_tex_typ(t)) return 5'd2;
      return 5'd0;
    endfunction
    // prepend words ahead of the staged payload copy
    function automatic int prepend_n(input logic [5:0] k);
      if (k == 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT)) return 1;
      if (k == 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT))       return 2;
      return 0;
    endfunction

    // ---- port steering -----------------------------------------------
    always_comb begin
      ot_req_valid_o = 1'b0;    ot_req_o = '0;
      cr_req_valid_o = 1'b0;    cr_req_o = '0;
      op_req_valid_o = 1'b0;    op_req_o = '0;
      cr_pay_valid_o = 1'b0;    cr_pay_data_o = '0;
      ex_submit_valid_o = 1'b0; ex_submit_o = '0;
      sm_req_o = 1'b0;          sm_req_pl_o = '0;
      pg_req_valid_o = 1'b0;    pg_req_o = '0;
      ap_req_o = 1'b0;          ap_we_o = ap_we_q;
      ap_addr_o = ap_addr_q;    ap_wdata_o = ap_wdata_q;
      ap_wstrb_o = ap_wstrb_q;
      front_re = 1'b0;          front_addr = '0;
      dec_start = 1'b0;         rep_start = 1'b0;
      stg_req = 1'b0;           stg_we = 1'b0;
      stg_addr = '0;            stg_wdata = '0;
      // decoder KEEP stream wins the staging port while decoding;
      // StStgRd issues one staged-word read otherwise
      if (dec_pay_v) begin
        stg_req   = stg_n_q < (StgBits+1)'(PayStageWords);
        stg_we    = stg_req;
        stg_addr  = stg_n_q[StgBits-1:0];
        stg_wdata = dec_pay_d;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
        $display("[DBG] paywr n=%0d w=%08x t=%0t", stg_n_q, dec_pay_d, $time);
`endif
// pragma translate_on
      end else if (state_q == StStgRd) begin
        stg_req  = 1'b1;
        stg_addr = stg_i_q;
      end
      case (state_q)
        StOtReq:   begin ot_req_valid_o = 1'b1; ot_req_o = otr_q; end
        StCrReq:   begin cr_req_valid_o = 1'b1; cr_req_o = crr_q; end
        StOpReq:   begin op_req_valid_o = 1'b1; op_req_o = opr_q; end
        StPaySend: begin cr_pay_valid_o = 1'b1;
                         cr_pay_data_o  = pay_word_q;            end
        StCsRd:    begin front_re = 1'b1; front_addr = csa_q;     end
        StSmReq:   begin sm_req_o = 1'b1;
                         sm_req_pl_o = '{op: sm_op_q,
                                        pin: sm_pin_q,
                                        slot: sm_slot_q,
                                        handle: sm_hnd_q,
                                        chunk: sm_chunk_q,
                                        words: sm_words_q,
                                        spec: '0};              end
        StPgReq:   begin pg_req_valid_o = 1'b1;
                         pg_req_o = '{op: pg_op_q,
                                     base: pg_base_q,
                                     // bind-time ALLOC_HI never
                                     // excludes (excl_lo == excl_hi)
                                     excl_hi: '0,
                                     bytes: pg_bytes_q};         end
        StApReq:   ap_req_o = 1'b1;
        StSubPush: begin ex_submit_valid_o = 1'b1;
                         // §5a G3b-iii: mid-walk chunks ride out
                         // fenceless — only the last chunk carries
                         // the armed fence (sub_q.fence_idx)
                         ex_submit_o = sub_q;
                         ex_submit_o.fence_idx =
                             sub_more_q ? FENCE_NONE :
                                          sub_q.fence_idx;
        end
        StDec:     dec_start = 1'b1;
        StRepKick: rep_start = 1'b1;
        default: ;
      endcase
    end

    assign op_cpl_ready_o = 1'b1;
    assign pg_cpl_ready_o = 1'b1;

    // ---- low-FO4 hoisted combinational helpers (zero blocking locals in always_ff) ----
    wire signed [31:0] dec_ls1_w = lu_slot(dec_op, 1);
    wire signed [31:0] op_ls1_w  = lu_slot(op_q, 1);
    wire signed [31:0] op_ls2_w  = lu_slot(op_q, 2);
    wire signed [31:0] op_ds_w   = data_slot(op_q);
    wire signed [31:0] op_ns_w   = role_slot(op_q, APU_VN_ROLE_NEW);
    wire signed [31:0] op_ret_w  = role_slot(op_q, APU_VN_ROLE_RETIRE);
    wire signed [31:0] act_ps_w  = (act_q.parent_qslot != APU_VN_QSLOT_NONE)
                                   ? int'(act_q.parent_qslot) : -1;

    logic signed [31:0] dec_fs_w, op_fs_w;
    always_comb begin
      dec_fs_w = -1;
      op_fs_w  = -1;
      for (int i = 0; i < 8; i++) begin
        if (dec_op.qv[i] && dec_op.qrole[i] == APU_VN_ROLE_OPTIONAL && dec_op.q[i] != 64'h0)
          dec_fs_w = i;
        if (op_q.qv[i] && op_q.qrole[i] == APU_VN_ROLE_OPTIONAL && op_q.q[i] != 64'h0)
          op_fs_w = i;
      end
    end

    // Low-FO4 9-bit layers * layer_bytes shift-add (0 Mul!)
    wire [31:0] img_lb_w   = {7'h0, ent_q.state[18:0], 6'h0};
    // layers[11:0] split across the packed aux (low 9 = aux[53:45]) and the
    // image entry state's spare bits (high 3 = state[23:21]) so the 64-bit
    // aux layout is unchanged — §10.1 maxImageArrayLayers 2048.
    wire [11:0] img_ly_w   = {ent_q.state[23:21], ent_q.aux[53:45]};
    wire [31:0] img_ib_p0 = (img_ly_w[0] ? img_lb_w        : 32'h0) + (img_ly_w[1] ? (img_lb_w << 1) : 32'h0) +
                            (img_ly_w[2] ? (img_lb_w << 2) : 32'h0) + (img_ly_w[3] ? (img_lb_w << 3) : 32'h0);
    wire [31:0] img_ib_p1 = (img_ly_w[4] ? (img_lb_w << 4) : 32'h0) + (img_ly_w[5] ? (img_lb_w << 5) : 32'h0) +
                            (img_ly_w[6] ? (img_lb_w << 6) : 32'h0) + (img_ly_w[7] ? (img_lb_w << 7) : 32'h0) +
                            (img_ly_w[8] ? (img_lb_w << 8) : 32'h0);
    wire [31:0] img_ib_p2 = (img_ly_w[9]  ? (img_lb_w << 9)  : 32'h0) +
                            (img_ly_w[10] ? (img_lb_w << 10) : 32'h0) +
                            (img_ly_w[11] ? (img_lb_w << 11) : 32'h0);
    wire [31:0] img_ib_w  = (img_ib_p0 + img_ib_p1) + img_ib_p2;
    // Resolved create-time layer count: arrayLayers (imm[7]) for 1D/2D,
    // depth (imm[5]) stored in the layer field for 3D.  12 bits so the
    // high 3 can be parked in state[23:21] at create.
    wire [11:0] iml_ly_w  = 12'(op_q.imm[1] == 32'd2 ? op_q.imm[5]
                                                  : op_q.imm[7]);
    wire [31:0] dbuf_rsz_w = (op_q.q[1][31:0] + 32'd255) & ~32'd255;

    wire [31:0] chain_st [8];
    for (genvar i = 0; i < 8; i++) begin : gen_chain_st
      assign chain_st[i] = (32'(op_q.chain[i]) < APU_VN_CHAIN_WORDS)
          ? APU_VN_CHAIN[op_q.chain[i][APU_VN_CHAIN_AW-1:0]][31:0] : 32'h0;
    end

    // Pre-built ExecImgFmtProps reply vector (hoisted out of always_ff)
    logic [APU_VN_EXEC_WORDS*32-1:0] imgfmt_exec_w;
    always_comb begin
      int unsigned wp;
      logic [31:0] mw, mh, md, mm, ml;
      imgfmt_exec_w = exec_w_q;
      wp = 0;
      for (int i = 7; i >= 0; i--) begin
        if (i < int'(op_q.chain_n)) begin
          if (chain_st[i] == APU_VN_STYPE_VK_EXTERNAL_IMAGE_FORMAT_PROPERTIES) begin
            imgfmt_exec_w[wp*32 + 0*32 +: 32] = 32'd3;
            imgfmt_exec_w[wp*32 + 1*32 +: 32] = 32'd1;
            imgfmt_exec_w[wp*32 + 2*32 +: 32] = 32'd1;
            wp = wp + 3;
          end else if (chain_st[i] == APU_VN_STYPE_VK_SAMPLER_YCBCR_CONVERSION_IMAGE_FORMAT_PROPERTIES) begin
            imgfmt_exec_w[wp*32 +: 32] = '0;
            wp = wp + 1;
          end
        end
      end
      mw = 32'd4096; mh = 32'd4096; md = 32'd1; mm = 32'd13; ml = 32'd256;
      if (op_q.imm[1] == 32'd0)      begin mh = 32'd1; md = 32'd1; end
      else if (op_q.imm[1] == 32'd2) begin mw = 32'd256; mh = 32'd256; md = 32'd256; mm = 32'd9; ml = 32'd1; end
      imgfmt_exec_w[(wp + 0)*32 +: 32] = mw;
      imgfmt_exec_w[(wp + 1)*32 +: 32] = mh;
      imgfmt_exec_w[(wp + 2)*32 +: 32] = md;
      imgfmt_exec_w[(wp + 3)*32 +: 32] = mm;
      imgfmt_exec_w[(wp + 4)*32 +: 32] = ml;
      imgfmt_exec_w[(wp + 5)*32 +: 32] = 32'd1;
      imgfmt_exec_w[(wp + 6)*32 +: 32] = 32'h0200_0000;
      imgfmt_exec_w[(wp + 7)*32 +: 32] = 32'h0;
    end

    logic alloc_ext_bad_w, alloc_feat_bad_w;
    always_comb begin
      alloc_ext_bad_w  = 1'b0;
      alloc_feat_bad_w = 1'b0;
      for (int i = 0; i < 8; i++) begin
        if (i < int'(op_q.chain_n)) begin
          if (chain_st[i] == APU_VN_STYPE_VK_IMPORT_MEMORY_RESOURCE_INFO_MESA ||
              chain_st[i] == APU_VN_STYPE_VK_IMPORT_MEMORY_FD_INFO_KHR)
            alloc_ext_bad_w = 1'b1;
        end
      end
      if (op_q.immv[APU_VN_CVAL_VK_EXPORT_MEMORY_ALLOCATE_INFO_HANDLE_TYPES] &&
          (op_q.imm[APU_VN_CVAL_VK_EXPORT_MEMORY_ALLOCATE_INFO_HANDLE_TYPES] & ~32'h1) != 32'h0)
        alloc_ext_bad_w = 1'b1;
      if (op_q.immv[APU_VN_CVAL_VK_MEMORY_ALLOCATE_FLAGS_INFO_FLAGS] &&
          (op_q.imm[APU_VN_CVAL_VK_MEMORY_ALLOCATE_FLAGS_INFO_FLAGS] & ~32'h7) != 32'h0)
        alloc_feat_bad_w = 1'b1;
    end

    // DI-H2: the two variableDescriptorCount chain structs.  The decoder
    // emits their keep-fields as a self-delimiting pay prefix only while
    // the struct rides the command's pNext; chain_st mirrors that.
    logic dsl_bf_w, ds_vd_w;
    always_comb begin
      dsl_bf_w = 1'b0;
      ds_vd_w  = 1'b0;
      for (int i = 0; i < 8; i++) begin
        if (i < int'(op_q.chain_n)) begin
          if (chain_st[i] == APU_VN_STYPE_VK_DESCRIPTOR_SET_LAYOUT_BINDING_FLAGS_CREATE_INFO)
            dsl_bf_w = 1'b1;
          if (chain_st[i] == APU_VN_STYPE_VK_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_ALLOCATE_INFO)
            ds_vd_w = 1'b1;
        end
      end
    end

    wire [$clog2(Fences)-1:0] fenc_fsb_w = ent_q.aux[$clog2(Fences)-1:0];
    wire [15:0] fl_eoff_w  = op_cpl_i.rdata[31:16];
    wire [15:0] fl_elen_w  = op_cpl_i.rdata[15:0];
    // D-BIND: pool record store = dsum*32 record bytes + directory
    // allowance.  Each set's slice heads with ceil(nbind/4)*32 bytes of
    // packed bindrows; spec-legal layouts keep nbind <= element count so
    // total directory bytes stay <= dsum*8, plus <32 B of 32-byte
    // rounding slack per set (maxSets*32 covers it).  Saturates like
    // the old dsum<<5 form.
    wire [63:0] ds_pool_bytes_w = dsum_q*64'd40 +
                                  {32'h0, op_q.imm[1]}*64'd32;
    wire [63:0] bind_moff_w = (op_ds_w < 0) ? 64'h0 : op_q.q[op_ds_w];
    // D-BIND: dsl_off_q already carries the directory prefix, so the
    // bound is on the whole arena slice (directory + records <= 2047
    // words = the 16-bit set_bytes aux field's 64 KiB ceiling).
    wire        dsl_emit_bad_w = !dsl_pick_v_q ||
                                 ((dsl_pick_t_q == 8'd8 || dsl_pick_t_q == 8'd9) &&
                                  20'(dsl_dn_q) + 20'(dsl_pick_c_q) > 20'(APU_DESC_DYN)) ||
                                 (20'(dsl_off_q) + 20'(dsl_pick_c_q) > 20'd2047);
    wire [31:0] upd_left_w = (upd_dcnt_q > {16'h0, ent_j_q}) ? (upd_dcnt_q - {16'h0, ent_j_q}) : 32'h0;
    // Low-FO4 constant stride skip: upd_left/upd_dcnt * {6,5,2,0} (0 Mul!)
    wire [15:0] upd_skip_w = is_buf_typ(upd_type_q[7:0]) ? ({upd_left_w[13:0], 2'b0} + {upd_left_w[14:0], 1'b0})
                           : is_img_typ(upd_type_q[7:0]) ? ({upd_left_w[13:0], 2'b0} + upd_left_w[15:0])
                           : is_tex_typ(upd_type_q[7:0]) ? {upd_left_w[14:0], 1'b0} : 16'h0;
    wire [15:0] upd_full_skip_w = is_buf_typ(upd_type_q[7:0]) ? ({upd_dcnt_q[13:0], 2'b0} + {upd_dcnt_q[14:0], 1'b0})
                                : is_img_typ(upd_type_q[7:0]) ? ({upd_dcnt_q[13:0], 2'b0} + upd_dcnt_q[15:0])
                                : is_tex_typ(upd_type_q[7:0]) ? {upd_dcnt_q[14:0], 1'b0} : 16'h0;
    wire [63:0] upd_rnge_w = (upd_rng_q == 64'hFFFF_FFFF_FFFF_FFFF)
                             ? (64'(upd_esz_q) - upd_off_q) : upd_rng_q;
    wire [9:0]  imgic_usage_w = ot_cpl_i.entry.aux[63:54];
    wire [9:0]  imgic_need_w  = (upd_type_q[7:0] == 8'd3) ? 10'h008 : 10'h004;
    wire [63:0] texmc_msz_w   = ot_cpl_i.entry.size;
    wire [63:0] texmc_sub_w   = (upd_texboff_q <= texmc_msz_w)
                                ? (texmc_msz_w - upd_texboff_q) : 64'hFFFF_FFFF_FFFF_FFFF;
    wire [63:0] texmc_ext_w   = (64'(upd_texbsz_q) < texmc_sub_w) ? 64'(upd_texbsz_q) : texmc_sub_w;
    wire        updcp_bad_w   = cp_srcbad_q || !rw_ok_q ||
                                cp_sa_q + cp_n_q > {16'h0, cp_scnt_q} ||
                                cp_da_q + cp_n_q > {16'h0, rw_cnt_q};

    logic [31:0] pl_sval_next_w [32];
    logic [31:0] pl_sval_hi_next_w [32];
    always_comb begin
      for (int i = 0; i < 32; i++) begin
        automatic logic [6:0]  wi  = {1'b0, pl_soff_q[i][7:2]};
        automatic logic [1:0]  shb = pl_soff_q[i][1:0];
        automatic logic [6:0]  w0i = wi;
        automatic logic [6:0]  w1i = wi + 7'd1;
        automatic logic [6:0]  w2i = wi + 7'd2;
        automatic logic [31:0] w0, w1, w2;
        automatic logic [95:0] sh96;
        automatic logic [63:0] val64;
        // an 8-byte entry reads a 3-word window so an unaligned offset
        // still yields all eight bytes; the in-flight staged word
        // substitutes its slot and out-of-range words read as zero
        w0 = (w0i >= 7'd16) ? 32'h0 :
             (w0i == {1'b0, pl_di_q}) ? stg_word_q : pl_data_q[w0i[3:0]];
        w1 = (w1i >= 7'd16) ? 32'h0 :
             (w1i == {1'b0, pl_di_q}) ? stg_word_q : pl_data_q[w1i[3:0]];
        w2 = (w2i >= 7'd16) ? 32'h0 :
             (w2i == {1'b0, pl_di_q}) ? stg_word_q : pl_data_q[w2i[3:0]];
        sh96  = {w2, w1, w0} >> {shb, 3'b0};
        val64 = sh96[63:0];
        unique case (pl_ssz_q[i])
          4'd1: begin
            pl_sval_next_w[i]    = {24'h0, val64[7:0]};
            pl_sval_hi_next_w[i] = 32'h0;
          end
          4'd2: begin
            pl_sval_next_w[i]    = {16'h0, val64[15:0]};
            pl_sval_hi_next_w[i] = 32'h0;
          end
          4'd4: begin
            pl_sval_next_w[i]    = val64[31:0];
            pl_sval_hi_next_w[i] = 32'h0;
          end
          4'd8: begin
            pl_sval_next_w[i]    = val64[31:0];
            pl_sval_hi_next_w[i] = val64[63:32];
          end
          default: begin
            pl_sval_next_w[i]    = 32'h0;
            pl_sval_hi_next_w[i] = 32'h0;
          end
        endcase
      end
    end
    // spec-blob word count past the count word: 3 per entry
    wire [6:0] pl_spt_w = {1'b0, pl_sn_q} * 7'd3;

    wire [31:0] imgck_em0_w   = (op_q.imm[4] > op_q.imm[3]) ? op_q.imm[4] : op_q.imm[3];
    wire [31:0] imgck_emax_w  = (op_q.imm[5] > imgck_em0_w) ? op_q.imm[5] : imgck_em0_w;
    wire [4:0]  imgck_mcap_w  = f_mipcap(imgck_emax_w);
    // MSAA: imm[8] is the raw VkSampleCountFlagBits {1,2,4,8,...}.  The
    // rasterizer supports 1x/2x/4x -> log2 count {0,1,2}; anything else
    // (8x+, or a non-power-of-two) is rejected.  img_smp_ok_w gates the
    // create; img_smp_w carries log2(samples) into the image record.
    wire [1:0]  img_smp_w     = (op_q.imm[8] == 32'd4) ? 2'd2 :
                                (op_q.imm[8] == 32'd2) ? 2'd1 :
                                (op_q.imm[8] == 32'd1) ? 2'd0 : 2'd3;
    wire        img_smp_ok_w  = (op_q.imm[8] == 32'd1) ||
                                (op_q.imm[8] == 32'd2) ||
                                (op_q.imm[8] == 32'd4);
    // Multisampled images are single-mip (Vulkan: samples>1 => mipLevels
    // must be 1) and cannot be 3D.  img_smp_dimok_w enforces both.
    wire        img_smp_dimok_w = (img_smp_w == 2'd0) ||
        ((op_q.imm[6] == 32'd1) && (op_q.imm[1] != 32'd2));
    wire        imgck_dimok_w =
        (op_q.imm[1] == 32'd0) ? ((op_q.imm[4] == 32'd1) && (op_q.imm[5] == 32'd1) &&
                                  (op_q.imm[3] >= 32'd1) && (op_q.imm[3] <= 32'd4096) &&
                                  (op_q.imm[7] >= 32'd1) && (op_q.imm[7] <= 32'd2048))
      : (op_q.imm[1] == 32'd1) ? ((op_q.imm[5] == 32'd1) &&
                                  (op_q.imm[3] >= 32'd1) && (op_q.imm[3] <= 32'd8192) &&
                                  (op_q.imm[4] >= 32'd1) && (op_q.imm[4] <= 32'd8192) &&
                                  (op_q.imm[7] >= 32'd1) && (op_q.imm[7] <= 32'd2048))
      : (op_q.imm[1] == 32'd2) ? ((op_q.imm[7] == 32'd1) &&
                                  (op_q.imm[3] >= 32'd1) && (op_q.imm[3] <= 32'd256) &&
                                  (op_q.imm[4] >= 32'd1) && (op_q.imm[4] <= 32'd256) &&
                                  (op_q.imm[5] >= 32'd1) && (op_q.imm[5] <= 32'd256)) : 1'b0;

    wire [15:0] imw_wm_w = f_mdim(imw_w_q, imw_m_q);
    wire [15:0] imw_hm_w = f_mdim(imw_h_q, imw_m_q);
    wire [31:0] imw_pt_w = f_mpitch(imw_w_q, imw_fmt_q, imw_m_q);
    // NR6/BC: the plane row-count is block-rows ceil(h/4) (pitch already
    // counts block-columns); texel dims still feed the mip walk below.
    wire [15:0] imw_hb_w = f_vn_img_is_bc(imw_fmt_q)
                         ? 16'(({16'h0, imw_hm_w} + 32'd3) >> 2) : imw_hm_w;
    // Low-FO4 14-bit shift-add plane bytes imw_pt_w * imw_hb_w (0 Mul!)
    wire [31:0] imw_pl0_w = (imw_hb_w[0]  ? imw_pt_w        : 32'h0) + (imw_hb_w[1]  ? (imw_pt_w << 1)  : 32'h0) +
                            (imw_hb_w[2]  ? (imw_pt_w << 2) : 32'h0) + (imw_hb_w[3]  ? (imw_pt_w << 3)  : 32'h0);
    wire [31:0] imw_pl1_w = (imw_hb_w[4]  ? (imw_pt_w << 4) : 32'h0) + (imw_hb_w[5]  ? (imw_pt_w << 5)  : 32'h0) +
                            (imw_hb_w[6]  ? (imw_pt_w << 6) : 32'h0) + (imw_hb_w[7]  ? (imw_pt_w << 7)  : 32'h0);
    wire [31:0] imw_pl2_w = (imw_hb_w[8]  ? (imw_pt_w << 8) : 32'h0) + (imw_hb_w[9]  ? (imw_pt_w << 9)  : 32'h0) +
                            (imw_hb_w[10] ? (imw_pt_w << 10): 32'h0) + (imw_hb_w[11] ? (imw_pt_w << 11) : 32'h0);
    wire [31:0] imw_pl3_w = (imw_hb_w[12] ? (imw_pt_w << 12): 32'h0) + (imw_hb_w[13] ? (imw_pt_w << 13) : 32'h0);
    wire [31:0] imw_plane_w = (imw_pl0_w + imw_pl1_w) + (imw_pl2_w + imw_pl3_w);
    // MSAA per-array-layer stride = samples * plane_bytes.  For
    // samples=1 (imw_smp_q==0) this is identical to imw_lay_q.
    wire [31:0] imw_lstride_w = imw_lay_q << imw_smp_q;

    wire [4:0]  ivw_imips_w = 5'(ent_q.aux[44:40]);
    wire [11:0] ivw_ilays_w = img_ly_w;
    wire [2:0]  ivw_vdim_w  = f_view_dim(op_q.imm[1]);
    wire [31:0] ivw_lc_w    = (op_q.imm[9] == 32'hFFFF_FFFF) ? (32'(ivw_imips_w) - op_q.imm[8]) : op_q.imm[9];
    wire [31:0] ivw_ac_w    = (op_q.imm[11] == 32'hFFFF_FFFF)
                              ? ((ent_q.state[20:19] == 2'd2 ? 32'd1 : 32'(ivw_ilays_w)) - op_q.imm[10])
                              : op_q.imm[11];
    wire        ivw_aspok_w = (ent_q.aux[39:32] == 8'(APU_IMG_FMT_D32_SFLOAT) ||
                               ent_q.aux[39:32] == 8'(APU_IMG_FMT_D16_UNORM) ||
                               ent_q.aux[39:32] == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT))
                              ? (op_q.imm[7] == 32'd2) : (op_q.imm[7] == 32'd1);

    wire [63:0] bvw_msz_w   = ot_cpl_i.entry.size;
    wire        bvw_memok_w = (ot_cpl_i.status == APU_OBJTAB_OK) &&
                              (ot_cpl_i.entry.kind == 6'(APU_VN_KIND_VK_DEVICE_MEMORY)) &&
                              (ot_cpl_i.entry.gen == bvw_mgen_q) &&
                              (bvw_msz_w[63:32] == 32'h0) && (bvw_boff_q <= bvw_msz_w);
    wire [63:0] bvw_ext_w   = bvw_memok_w
                              ? ((bvw_bsz_q < (bvw_msz_w - bvw_boff_q)) ? bvw_bsz_q : (bvw_msz_w - bvw_boff_q))
                              : 64'h0;
    wire [63:0] bvw_off_w   = op_q.q[2];
    wire [63:0] bvw_rng0_w  = op_q.q[3];
    wire [63:0] bvw_rng_w   = (bvw_rng0_w == 64'hFFFF_FFFF_FFFF_FFFF && bvw_off_w <= bvw_ext_w)
                              ? (bvw_ext_w - bvw_off_w) : bvw_rng0_w;
    wire [7:0]  bvw_tbm1_w  = APU_VN_IMG_BPP[bvw_did_q[5:0]] - 8'd1;
    wire        bvw_abad_w  = ((bvw_off_w[3:0] & bvw_tbm1_w[3:0]) != 4'h0) ||
                              ((bvw_rng0_w != 64'hFFFF_FFFF_FFFF_FFFF) &&
                               ((bvw_rng0_w[3:0] & bvw_tbm1_w[3:0]) != 4'h0));

    wire [31:0] gq_ncv_w    = (gq_ptype_q == 8'd1)
                              ? (32'(gq_mask_q[0]) + 32'(gq_mask_q[1]) +
                                 32'(gq_mask_q[2]) + 32'(gq_mask_q[7])) : 32'd1;
    wire [31:0] gq_recb_w   = gq_flags_q[0]
                              ? ({gq_ncv_w[28:0], 3'b0} +
                                 (gq_flags_q[3] ? 32'd8 : 32'd0))
                              : ({gq_ncv_w[29:0], 2'b0} +
                                 (gq_flags_q[3] ? 32'd4 : 32'd0));
    wire [63:0] gq_psz_w    = (gq_stride_q != 64'h0) ? gq_stride_q : {32'h0, gq_recb_w};
    wire [63:0] gq_need_w   = 64'(gq_count_q) * gq_psz_w;
    wire [31:0] gq_recw_w   = (32'(gq_packed_q) + 32'd3) >> 2;
    wire [31:0] dimg_lays_w = (op_q.imm[1] == 32'd2)
                              ? (op_q.imm[5] == 32'd0 ? 32'd1 : op_q.imm[5])
                              : (op_q.imm[7] == 32'd0 ? 32'd1 : op_q.imm[7]);

    // Low-FO4 12-bit shift-add layer multiplier (0 Mul for arrayLayer/layerCount < 4096!)
    function automatic logic [31:0] f_mul12_32(input logic [31:0] a, input logic [11:0] b);
      logic [31:0] p0, p1, p2, p3, p4, p5;
      p0 = (b[0] ? a             : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
      p1 = (b[2] ? {a[29:0], 2'b0} : 32'h0) + (b[3] ? {a[28:0], 3'b0} : 32'h0);
      p2 = (b[4] ? {a[27:0], 4'b0} : 32'h0) + (b[5] ? {a[26:0], 5'b0} : 32'h0);
      p3 = (b[6] ? {a[25:0], 6'b0} : 32'h0) + (b[7] ? {a[24:0], 7'b0} : 32'h0);
      p4 = (b[8] ? {a[23:0], 8'b0} : 32'h0) + (b[9] ? {a[22:0], 9'b0} : 32'h0);
      p5 = (b[10]? {a[21:0], 10'b0}: 32'h0) + (b[11]? {a[20:0], 11'b0}: 32'h0);
      return (((p0 + p1) + (p2 + p3)) + p4) + p5;
    endfunction
    // MSAA: array-layer offsets/sizes stride by samples*plane
    // (imw_lstride_w), not the per-sample plane (imw_lay_q).
    wire [31:0] imw_lay_off_w = f_mul12_32(imw_lstride_w, {1'b0, op_q.imm[2][10:0]});
    wire [31:0] upd_bl_off_w  = f_mul12_32(imw_lstride_w, {1'b0, upd_vw_q[61], upd_vw_q[45:36]});
    wire [31:0] upd_ac_sz_w   = f_mul12_32(imw_lstride_w, {upd_vw_q[63:62], upd_vw_q[55:46]});

    // ---- sequential ---------------------------------------------------
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= StIdle;
        ot_ret_q <= StIdle; cr_ret_q <= StIdle; cs_ret_q <= StIdle;
        blob_ret_q <= StIdle; blob_done_q <= StIdle;
        op_ret_q <= StIdle; stg_ret_q <= StIdle;
        auxhi_ret_q <= StIdle; pro_ret_q <= StIdle;
        pay_done_q <= StIdle;
        cs_base_q <= '0; cs_len_q <= '0;
        rep_base_q <= '0; rep_len_q <= '0;
        op_q <= '{fault: APU_VN_FAULT_NONE, default: '0};
        act_q <= '0; result_q <= '0; rep_skip_q <= 1'b0;
        rep_words_q <= '0; fault_q <= '0;
        res_i_q <= '0; watch_q <= '0; pl_sweep_q <= 1'b0;
        for (int i = 0; i < 8; i++) hnd_q[i] <= '0;
        ent_q <= '0;
        otr_q <= '0; crr_q <= '0; csa_q <= '0; csw_q <= '0;
        opr_q <= '0;
        stg_n_q <= '0; pay_ovf_q <= 1'b0;
        stg_i_q <= '0; stg_word_q <= '0;
        op_base_q <= '0; op_words_q <= '0; pay_i_q <= '0;
        prepend_n_q <= '0;
        for (int i = 0; i < 2; i++) prepend_w_q[i] <= '0;
        hnd_pay_q <= '0; payf_q <= 1'b0;
        payf_base_q <= '0; payf_words_q <= '0;
        auxlo_val_q <= '0; auxlo_mask_q <= '0;
        stv_val_q <= '0; stv_mask_q <= '0;
        ap_we_q <= 1'b0; ap_addr_q <= '0; ap_wdata_q <= '0;
        ap_wstrb_q <= '0; ap_rd_q <= '0;
        ds_i_q <= '0; dsum_q <= '0;
        dsl_i_q <= '0; dsl_h_q <= '0; dsl_k_q <= 1'b0;
        dsl_b_q <= '0; dsl_t_q <= '0; dsl_c_q <= '0;
        dsl_scan_q <= '0; dsl_last_q <= '0; dsl_pick_b_q <= '0;
        dsl_pick_t_q <= '0; dsl_pick_c_q <= '0; dsl_pick_v_q <= 1'b0;
        dsl_hasimm_q <= 1'b0; dsl_imm_q <= 1'b0; dsl_pick_imm_q <= 1'b0;
        dsl_acnt_q <= '0; dsl_next_q <= '0; dsl_smp_i_q <= '0;
        dsl_pick_smp_q <= '0; dsl_smp_lo_q <= '0; dsl_saux_q <= '0;
        dsl_off_q <= '0; dsl_dn_q <= '0; dsl_recs_q <= '0;
        dsl_hash_q <= '0;
        lay_lo_q <= '0;
        ent_j_q <= '0;
        ds_layh_q <= '0; ds_layb_q <= '0; ds_layw_q <= '0;
        di_base_q <= '0; di_n_q <= '0; di_i_q <= '0;
        di_count_q <= '0; di_elem_q <= '0; di_ptr_q <= '0;
        di_off_q <= '0; di_type_q <= '0; di_beat_q <= '0;
        di_sampler_q <= '0;
        di_bind_q <= '0; di_dyn_q <= 1'b0; di_imm_q <= 1'b0;
        di_dynbase_q <= '0;
        ds_sbyt_q <= '0; ds_ndyn_q <= '0; ds_sbase_q <= '0;
        ds_z_i_q <= '0; ds_z_n_q <= '0; ds_pent_q <= '0;
        ds_err_q <= 1'b0;
        // DI-H2
        dsl_varm_q <= '0; dsl_fi_q <= '0; dsl_fcnt_q <= '0;
        dsl_bbase_q <= '0;
        dsl_vb_v_q <= 1'b0; dsl_vb_num_q <= '0;
        dsl_vb_max_q <= '0; dsl_vb_dyn_q <= 1'b0;
        ds_vdsc_q <= 1'b0; ds_vcnt_q <= '0; ds_payskip_q <= '0;
        ds_vact_q <= '0;
        ds_lvb_v_q <= 1'b0; ds_lvb_num_q <= '0;
        ds_lvb_max_q <= '0; ds_lvb_dyn_q <= 1'b0;
        rsv_hnd_q <= '0; rsv_base_q <= '0;
        rsv_layh_q <= '0; rsv_phnd_q <= '0; rsv_ep_q <= '0;
        rsv_layb_q <= '0; rsv_nbnd_q <= '0;
        rsv_ok_q <= 1'b0; rsv_dead_q <= 1'b0;
        rsv_ret_q <= StIdle; row_ret_q <= StIdle;
        rw_i_q <= '0; rw_bind_q <= '0; rw_ok_q <= 1'b0;
        rw_off_q <= '0; rw_cnt_q <= '0; rw_typ_q <= '0;
        rw_imm_q <= 1'b0; upd_imm_q <= 1'b0; cp_imm_q <= 1'b0;
        upd_i_q <= '0; upd_h_q <= '0;
        upd_dst_q <= '0; upd_buf_q <= '0;
        upd_off_q <= '0; upd_rng_q <= '0;
        upd_dstb_q <= '0; upd_arr_q <= '0;
        upd_dcnt_q <= '0; upd_type_q <= '0;
        upd_rec_q <= '0; upd_bad_q <= 1'b0; upd_pois_q <= 1'b0;
        upd_elok_q <= 1'b0; upd_img_q <= 1'b0; upd_eb_q <= '0;
        upd_esz_q <= '0; upd_smp_q <= '0; upd_vw_q <= '0;
        upd_iw_q <= '0; upd_mh_q <= '0;
        arr_i_q <= '0; rw_seq_q <= 1'b0;
        ud_mslot_q <= '0; ud_mgen_q <= '0;
        bvw_mslot_q <= '0; bvw_mgen_q <= '0; bvw_boff_q <= '0;
        bvw_bsz_q <= '0; bvw_buf_q <= '0; bvw_did_q <= '0;
        bvw_off_q <= '0; bvw_rng_q <= '0;
        cp_i_q <= '0; cp_src_q <= '0; cp_dsid_q <= '0;
        cp_sb_q <= '0; cp_sa_q <= '0; cp_db_q <= '0;
        cp_da_q <= '0; cp_n_q <= '0;
        cp_sbase_q <= '0; cp_dbase_q <= '0;
        cp_soff_q <= '0; cp_doff_q <= '0;
        cp_scnt_q <= '0; cp_dcnt2_q <= '0; cp_b_q <= '0;
        cp_dhnd_q <= '0;
        cp_srcbad_q <= 1'b0; cp_dead_q <= 1'b0;
        pay_send_q <= '0; pay_send_n_q <= '0; pay_word_q <= '0;
        pay_nset_q <= '0; pay_bind_q <= 1'b0; pay_vb_q <= 1'b0;
        pay_hres_q <= 1'b0; pay_hkind_q <= '0;
        pay_pbnd_q <= '0; pay_ndyn_q <= '0;
        sm_op_q <= APU_SH_SM_LOOKUP; sm_slot_q <= '0;
        sm_pin_q <= 1'b0; sm_hnd_q <= '0;
        sm_chunk_q <= '0; sm_words_q <= '0;
        sm_ok_q <= 1'b0; sm_busy_q <= 1'b0;
        sm_rslot_q <= '0; sm_entry_q <= '0;
        shw_i_q <= '0; shw_n_q <= '0;
        ret_mh_q <= '0; ret_mh1_q <= '0;
        ret_payb_q <= '0; ret_pw_q <= '0; ret_specb_q <= '0;
        unp_ret_q <= StIdle;
        ret_poolh_q <= '0;
        pg_op_q <= APU_VGPAGES_OP_ALLOC;
        pg_base_q <= '0; pg_bytes_q <= '0;
        imw_m_q <= '0; imw_nm_q <= '0; imw_tgt_q <= '0;
        imw_acc_q <= '0; imw_w_q <= '0; imw_h_q <= '0;
        imw_fmt_q <= '0; imw_lay_q <= '0;
        imw_off_q <= '0; imw_pit_q <= '0;
        imw_wm_q <= '0; imw_hm_q <= '0; imw_smp_q <= '0;
        imw_ret_q <= StIdle;
        gq_first_q <= '0; gq_count_q <= '0; gq_flags_q <= '0;
        gq_dsize_q <= '0; gq_stride_q <= '0;
        gq_ptype_q <= '0; gq_mask_q <= '0; gq_pool_q <= '0;
        gq_base_q <= '0; gq_needed_q <= '0; gq_packed_q <= '0;
        gq_nc_q <= '0; gq_qi_q <= '0; gq_rd_q <= '0;
        gq_av_q <= 1'b0; gq_ct_q <= '0; gq_ew_q <= '0;
        gq_notready_q <= 1'b0;
        vw_lvl_q <= '0; vw_lay_q <= '0;
        sam_w0_q <= '0; sam_w1_q <= '0;
        gp_dynmask_q <= '0;
        sem_sig_val_q <= '0; sem_sig_id_q <= '0; sem_sig_ph_q <= '0;
        bda_boff_q <= '0;
        pg_ok_q <= 1'b0; pg_res_q <= '0;
        rep_null_mask_q <= '0;
        pl_modid_q <= '0; pl_layid_q <= '0; pl_spec_q <= 1'b0;
        pl_layh_q <= '0; pl_errv_q <= 1'b0; auxhi_val_q <= '0;
        pre_gp_q <= 1'b0; gp_ph_q <= '0; gp_stg_q <= '0;
        gp_mod0_q <= '0; gp_mod1_q <= '0;
        gp_st_q <= 1'b0; gp_refs_q <= '0;
        gp_mh0_q <= '0; gp_mh1_q <= '0;
        gp_mc0_q <= '0; gp_mc1_q <= '0; gp_fsm_q <= '0;
        gp_late_q <= 1'b0; gp_fdep_q <= 1'b0; gp_vsf_q <= 1'b0;
        gp_pts_q <= 1'b0; gp_pcoord_q <= 1'b0;
        gp_scnt_q <= 2'd0; gp_has_vs_q <= 1'b0;
        gp_has_fs_q <= 1'b0; gp_cur_fs_q <= 1'b0;
        pl_modh_q <= '0; pl_modc_q <= '0; pl_pin_q <= 1'b0;
        gp_nbind_q <= '0; gp_nattr_q <= '0; gp_i_q <= '0;
        gp_sp_q <= '0;
        gp_top_q <= '0; gp_re_q <= 1'b0; gp_dcl_q <= 1'b0;
        gp_dcl_z01_q <= 1'b0; gp_dclip_neg1_q <= 1'b0;
        gp_msaa_q <= 2'd0; gp_ssh_q <= 1'b0; gp_a2c_q <= 1'b0; gp_a2o_q <= 1'b0;
        gp_poly_q <= 2'd0; gp_rsd_q <= 1'b0;   // VK_POLYGON_MODE_FILL
        gp_dbn_q <= 1'b0; gp_dbmin_q <= '0; gp_dbmax_q <= '0;
        gp_loe_q <= 1'b0; gp_lop_q <= '0;
        gp_dbe_q <= 1'b0;
        gp_dbc_q <= '0; gp_dbk_q <= '0; gp_dbs_q <= '0;
        gp_cull_q <= '0; gp_ff_q <= 1'b0;
        gp_bnd_q <= '0; gp_atr_q <= '0;
        gp_vp_cnt_q <= '0; gp_sc_cnt_q <= '0;
        gp_vp_n_q <= '0; gp_sc_n_q <= '0;
        gp_vp_i_q <= '0; gp_sc_i_q <= '0;
        gp_vp_arr_q <= '0; gp_sc_arr_q <= '0;
        gp_pv_q <= '0; gp_ps_q <= '0;
        ret_gp_q <= 1'b0;
        blob_i_q <= '0; blob_n_q <= '0; blob_sel_q <= 1'b0;
        brp_i_q  <= 1'b0;
        blob_id_q <= '0; pd_id_q <= '0;
        are_i_q <= '0; aux_free_q <= '0; aux_free_v_q <= 1'b0;
        aux_size_q <= '0;
        sub_q <= '0; rec_q <= '0; rhi_q <= '0;
        fmask_q <= '0; wall_q <= 1'b0; pushed_q <= '0;
        falloc_q <= '0; aux_fence_q <= 1'b0;
        cbd_q <= '0; cb_head_q <= '0; cb_poolh_q <= '0;
        cbd_wi_q <= '0; cb_prv_q <= '0; cb_nxt_q <= '0;
        fl_base_q <= '0; fl_n_q <= '0; fl_i_q <= '0;
        fl_hit_q <= '0; fl_off_q <= '0; fl_len_q <= '0;
        fl_sig_q <= 1'b0; ds_olen_q <= '0; fl_live_q <= 1'b0;
        exec_w_q <= EXEC_W_ZERO;
        ex_fence_clr_o <= '0;
        ex_fence_fail_o <= '0;
        sub_armed_q  <= 1'b0;
        sub_lost_q   <= 1'b0;
        sub_more_q   <= 1'b0;
        sub_pend_crec_q <= '0; sub_pend_hndl_q <= '0;
      end else begin
        ex_fence_clr_o <= '0;
        ex_fence_fail_o <= '0;
        // decoder KEEP stream → staging SRAM (any state while the
        // decoder runs); overflow is reported at decode done
        if (dec_pay_v) begin
          if (stg_n_q < (StgBits+1)'(PayStageWords))
            stg_n_q <= stg_n_q + 1'b1;
          else
            pay_ovf_q <= 1'b1;
        end
        case (state_q)
          StIdle: if (start_i) begin
            cs_base_q  <= cs_base_i;
            cs_len_q   <= cs_len_i;
            rep_base_q <= rep_base_i;
            rep_len_q  <= rep_len_i;
            fault_q <= '0; rep_words_q <= '0; rep_skip_q <= 1'b0;
            result_q <= APU_VK_SUCCESS;
            rep_null_mask_q <= '0;
            stg_n_q <= '0; pay_ovf_q <= 1'b0;
            payf_q <= 1'b0;
            for (int i = 0; i < 8; i++) hnd_q[i] <= '0;
            exec_w_q <= EXEC_W_INIT;
            // pipeline-create scratch is per-command: a leftover
            // pl_errv masks the next create's error reply, and a
            // leftover pl_pin/pl_modh unpins a stale module handle
            // in StPipeFail's unwind
            pl_modid_q <= '0; pl_layid_q <= '0; pl_spec_q <= 1'b0;
            pl_modh_q  <= '0; pl_modc_q <= '0;  pl_pin_q  <= 1'b0;
            pl_layh_q  <= '0; pl_errv_q <= 1'b0;
            pre_gp_q   <= 1'b0;
            gp_refs_q  <= '0; gp_mh0_q <= '0;   gp_mh1_q <= '0;
            gp_mc0_q <= '0; gp_mc1_q <= '0; gp_fsm_q <= '0;
            gp_late_q <= 1'b0; gp_fdep_q <= 1'b0;
            gp_bary_q <= 1'b0; gp_pcoord_q <= 1'b0;
            gp_scnt_q <= 2'd0; gp_has_vs_q <= 1'b0;
            gp_has_fs_q <= 1'b0; gp_cur_fs_q <= 1'b0;
            state_q <= StDec;
          end

          StDec: state_q <= StDecWait;
          StDecWait: if (dec_done) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] vnf cmd: ctype=%08x imm0=%08x t=%0t",
                     dec_op.cmd_type, dec_op.imm[0], $time);
`endif
// pragma translate_on
            op_q <= dec_op;
            if (dec_op.fault == APU_VN_FAULT_FLAGS &&
                dec_op.cmd_type ==
                APU_VN_TYPE_VK_CREATE_DEVICE_EXT) begin
              // 3d-b: a feature bit set outside the profile mask is an
              // unimplemented-feature request, not a malformed command —
              // answer VK_ERROR_FEATURE_NOT_PRESENT with a real reply
              // (pDevice = NULL handle) instead of faulting the ring
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              state_q  <= StRep;
            end else if (dec_op.fault != APU_VN_FAULT_NONE) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] vnf fault: ctype=%08x fault=%0d t=%0t",
                       dec_op.cmd_type, dec_op.fault, $time);
`endif
// pragma translate_on
              result_q   <= APU_VK_ERROR_UNKNOWN;
              fault_q    <= dec_op.fault;
              rep_skip_q <= 1'b1;
              state_q    <= StDone;
            end else if (pay_ovf_q) begin
              // §7b: staging overflow is a decode-class fault; the
              // ring goes FATAL like any decode fault
              result_q   <= APU_VK_ERROR_UNKNOWN;
              fault_q    <= APU_VN_FAULT_PAYLOAD;
              rep_skip_q <= 1'b1;
              state_q    <= StDone;
            end else if (dec_op.cmd_type > 32'(APU_VN_DEC_TYPE_MAX) ||
                         APU_VN_ACT[dec_op.cmd_type[
                             $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]]
                             .act_class == APU_VN_ACT_UNSUPPORTED) begin
              result_q   <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              rep_skip_q <= 1'b1;
              state_q    <= StDone;
            end else begin
              act_q   <= APU_VN_ACT[dec_op.cmd_type[
                           $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]];
              res_i_q <= '0;
              if (APU_VN_ACT[dec_op.cmd_type[
                      $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]].act_class
                  inside {APU_VN_ACT_CB_BEGIN, APU_VN_ACT_CB_END,
                          APU_VN_ACT_CB_RESET, APU_VN_ACT_RECORD}) begin
                watch_q <= {1'b0, APU_VN_ACT[dec_op.cmd_type[
                                $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]]
                                .cmdbuf_qslot};
              end else if (exec_kind(dec_op.cmd_type) == ExecBufReq ||
                           exec_kind(dec_op.cmd_type) == ExecImgReq ||
                           exec_kind(dec_op.cmd_type) == ExecQueryRes ||
                           exec_kind(dec_op.cmd_type) == ExecBufAddr ||
                           exec_kind(dec_op.cmd_type) == ExecSemVal ||
                           exec_kind(dec_op.cmd_type) == ExecPrivGet ||
                           dec_op.cmd_type ==
                           APU_VN_TYPE_VK_GET_FENCE_STATUS_EXT) begin
                // watch 2nd LOOKUP object (buffer/image/queryPool/semaphore/
                // privateDataSlot/fence) so ent_q carries its fields
                watch_q <= dec_ls1_w < 0 ? 4'hF : 4'(dec_ls1_w);
              end else if (dec_op.cmd_type ==
                           APU_VN_TYPE_VK_CREATE_IMAGE_VIEW_EXT ||
                           dec_op.cmd_type ==
                           APU_VN_TYPE_VK_CREATE_BUFFER_VIEW_EXT ||
                           dec_op.cmd_type ==
                           APU_VN_TYPE_VK_GET_IMAGE_SUBRESOURCE_LAYOUT_EXT ||
                           dec_op.cmd_type ==
                           APU_VN_TYPE_VK_GET_IMAGE_SUBRESOURCE_LAYOUT_2_EXT
                          ) begin
                watch_q <= dec_ls1_w < 0 ? 4'hF : 4'(dec_ls1_w);
              end else if (APU_VN_ACT[dec_op.cmd_type[
                      $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]].act_class
                           == APU_VN_ACT_BIND) begin
                watch_q <= dec_ls1_w < 0 ? 4'hF : 4'(dec_ls1_w);
              end else if (dec_op.cmd_type ==
                           APU_VN_TYPE_VK_QUEUE_SUBMIT_EXT ||
                           dec_op.cmd_type ==
                           APU_VN_TYPE_VK_QUEUE_SUBMIT_2_EXT) begin
                watch_q <= dec_fs_w < 0 ? 4'hF : 4'(dec_fs_w);
              end else if (APU_VN_ACT[dec_op.cmd_type[
                      $clog2(APU_VN_DEC_TYPE_MAX+1)-1:0]].act_class
                           == APU_VN_ACT_EVENT) begin
                watch_q <= dec_ls1_w < 0 ? 4'hF : 4'(dec_ls1_w);
              end else begin
                watch_q <= 4'hF;
              end
              state_q <= StResolve;
            end
          end

          // ---- resolve LOOKUP/OPTIONAL handles -------------------------
          StResolve: begin
            if (res_i_q == 4'd8) begin
              state_q <= StAct;
            end else if (need_res(op_q, res_i_q)) begin
              otr_q  <= '{op: APU_OBJTAB_OP_LOOKUP,
                          id: APU_VN_ID_TAG | op_q.q[res_i_q[2:0]],
                          kind: op_q.qkind[res_i_q[2:0]], default: '0};
              ot_ret_q <= StResCpl;
              state_q  <= StOtReq;
            end else begin
              res_i_q <= res_i_q + 4'd1;
            end
          end
          StResCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] vnf resfail: ctype=%08x slot=%0d st=%0d hnd=%016x kind=%0d t=%0t",
                       op_q.cmd_type, res_i_q, ot_cpl_i.status,
                       op_q.q[res_i_q[2:0]], op_q.qkind[res_i_q[2:0]], $time);
`endif
// pragma translate_on
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              hnd_q[res_i_q[2:0]] <= ot_cpl_i.handle;
              if (res_i_q == watch_q) ent_q <= ot_cpl_i.entry;
              res_i_q <= res_i_q + 4'd1;
              state_q <= StResolve;
            end
          end

          // ---- class dispatch -------------------------------------------
          StAct: begin
            unique case (act_q.act_class)
              APU_VN_ACT_NOP_OK, APU_VN_ACT_MAP:
                state_q <= StRep;
              APU_VN_ACT_UPDATE: begin
                // §12.3 F5: vkUpdateDescriptorSets walks the staged
                // writes, then the staged copies
                if (op_q.cmd_type ==
                    APU_VN_TYPE_VK_UPDATE_DESCRIPTOR_SETS_EXT &&
                    op_q.imm[0] != 32'h0) begin
                  upd_i_q   <= '0;
                  upd_h_q   <= '0;
                  stg_i_q   <= '0;
                  stg_ret_q <= StUpdHdrC;
                  state_q   <= StStgRd;
                end else if (op_q.cmd_type ==
                             APU_VN_TYPE_VK_UPDATE_DESCRIPTOR_SETS_EXT &&
                             op_q.imm[1] != 32'h0) begin
                  cp_i_q    <= '0;
                  upd_h_q   <= '0;
                  stg_i_q   <= '0;
                  stg_ret_q <= StUpdCpRd;
                  state_q   <= StStgRd;
                end else begin
                  state_q <= StRep;
                end
              end
              APU_VN_ACT_QUERY: begin
                case (exec_kind(op_q.cmd_type))
                  // aux[31:8] holds the created size in 256B blocks
                  // (buffers) or 4KiB blocks (images); ALLOC parked it
                  // there via SETAUX.
                  ExecBufReq: begin
                    exec_w_q[0*32 +: 32] <= {ent_q.aux[31:8], 8'h0};
                    exec_w_q[1*32 +: 32] <= '0;
                    exec_w_q[2*32 +: 32] <= 32'd256;
                    exec_w_q[3*32 +: 32] <= '0;
                    exec_w_q[4*32 +: 32] <= 32'd3;
                    state_q <= StRep;
                  end
                  ExecImgReq: begin
                    // §12.3 C/5b: size = layers * layer_bytes (the
                    // aux[53:45]/state[18:0] fields written at create),
                    // alignment 64, both heaps
                    exec_w_q[0*32 +: 32] <= img_ib_w;
                    exec_w_q[1*32 +: 32] <= '0;
                    exec_w_q[2*32 +: 32] <= 32'd64;
                    exec_w_q[3*32 +: 32] <= '0;
                    exec_w_q[4*32 +: 32] <= 32'd3;
                    state_q <= StRep;
                  end
                  ExecImgSub: begin
                    // §12.3 C/5b: mip walk seeded from the image entry,
                    // capturing level imm[1]; StImgSubRep emits the
                    // VkSubresourceLayout
                    imw_m_q   <= '0;
                    imw_nm_q  <= ent_q.aux[44:40];
                    imw_tgt_q <= 5'(op_q.imm[1]);
                    imw_acc_q <= '0;
                    imw_w_q   <= ent_q.aux[15:0];
                    imw_h_q   <= ent_q.aux[31:16];
                    imw_fmt_q <= ent_q.aux[39:32];
                    imw_smp_q <= ent_q.state[25:24];
                    imw_ret_q <= StImgSubRep;
                    state_q   <= StImgMip;
                  end
                  ExecEnumPd: begin
                    exec_w_q[0*32 +: 32] <= 32'd1;   // one physical device
                    blob_sel_q  <= 1'b0;
                    blob_i_q    <= '0;
                    blob_n_q    <= op_q.imm[0] != 32'h0 &&
                                   op_q.blob[0].words >= 17'd2
                                   ? 16'd1 : 16'd0;
                    blob_ret_q  <= StElemPd;
                    blob_done_q <= StRep;
                    state_q     <= StBlobRd;
                  end
                  ExecEnumExt: begin
                    // RU32 count + REXBUF elements from the generated
                    // [device_extensions] payload (one VkExtension-
                    // Properties each: u64 name-size + 64 name words
                    // + spec version); the element count mirrors the
                    // client's capacity word (imm[0]) like EnumPd
                    exec_w_q[0*32 +: 32] <= 32'(APU_VN_DEV_EXT_COUNT);
                    exec_w_q[1*32 +: 32] <= op_q.imm[0] != 32'h0
                        ? 32'(APU_VN_DEV_EXT_COUNT) : 32'h0;
                    if (APU_VN_EXT_PROPS_WORDS != 0)
                      exec_w_q[2*32 +: $bits(APU_VN_EXT_PROPS)]
                          <= APU_VN_EXT_PROPS;
                    state_q     <= StRep;
                  end
                  ExecEnumQf2: begin
                    // two families on one ring: family 0 is
                    // GRAPHICS|COMPUTE|TRANSFER, family 1 is
                    // COMPUTE|TRANSFER.  RU32 count + REXBUF elements
                    // {sType, u64 pNext, VkQueueFamilyProperties}.
                    exec_w_q[0*32 +: 32] <= 32'd2;
                    exec_w_q[1*32 +: 32] <= op_q.imm[0] != 32'h0
                        ? 32'd2 : 32'h0;
                    exec_w_q[2*32 +: $bits(APU_VN_QF2_ELT)]
                        <= APU_VN_QF2_ELT;
                    state_q     <= StRep;
                  end
                  ExecEnumQGrp: begin
                    // one group holding the registered physical device:
                    // RU32 count + REXBUF element
                    exec_w_q[0*32 +: 32] <= 32'd1;
                    exec_w_q[1*32 +: 32] <= op_q.imm[0] != 32'h0
                        ? 32'd1 : 32'h0;
                    exec_w_q[2*32 +: $bits(APU_VN_PDGRP_ELT)]
                        <= APU_VN_PDGRP_ELT;
                    exec_w_q[APU_VN_PDGRP_PD_LO*32 +: 32]
                        <= pd_id_q[31:0];
                    exec_w_q[APU_VN_PDGRP_PD_HI*32 +: 32]
                        <= pd_id_q[63:32];
                    state_q     <= StRep;
                  end
                  ExecExtBuf: begin
                    // OPAQUE_FD (0x1) buffers are export+import capable
                    // through the aperture blob; anything else -> zero
                    if (op_q.immv[2] && op_q.imm[2] == 32'h1) begin
                      exec_w_q[0*32 +: 32] <= 32'd3;
                      exec_w_q[1*32 +: 32] <= 32'd1;
                      exec_w_q[2*32 +: 32] <= 32'd1;
                    end else begin
                      exec_w_q[0*32 +: 32] <= '0;
                      exec_w_q[1*32 +: 32] <= '0;
                      exec_w_q[2*32 +: 32] <= '0;
                    end
                    state_q     <= StRep;
                  end
                  ExecExtZero: begin
                    // no external sync: three zero property words
                    exec_w_q[0*32 +: 32] <= '0;
                    exec_w_q[1*32 +: 32] <= '0;
                    exec_w_q[2*32 +: 32] <= '0;
                    state_q     <= StRep;
                  end
                  ExecSparse: begin
                    // sparse residency unimplemented: zero elements
                    exec_w_q[0*32 +: 32] <= '0;
                    exec_w_q[1*32 +: 32] <= '0;
                    state_q     <= StRep;
                  end
                  ExecFmt: begin
                    // per-format {linear, optimal, buffer} from the
                    // generated APU_VN_FMT3 table; format = imm[0]
                    exec_w_q[95:0] <= f_vn_fmt_props(op_q.imm[0]);
                    state_q     <= StRep;
                  end
                  ExecImgFmt: begin
                    // chained output REXEC bodies consume exec words in
                    // reverse chain order (vnrep nests reply bodies):
                    // VkExternalImageFormatProperties ->
                    //   VkExternalMemoryProperties {3,1,1},
                    // VkSamplerYcbcrConversionImageFormatProperties ->
                    //   combinedFormatSamplerDescriptorCount = 0;
                    // then the main VkImageFormatProperties body.
                    exec_w_q <= imgfmt_exec_w;
                    // refuse formats outside the profile table, and any
                    // {type, tiling, usage, flags} we do not implement:
                    // type is 1D, 2D, or 3D (§9a), tiling OPTIMAL or
                    // LINEAR, no create flags, usage within the
                    // format's feature-derived mask (APU_VN_FMT_USAGE).
                    if (op_q.imm[1] > 32'd2 ||
                        op_q.imm[4] != 32'h0 ||
                        !f_vn_usage_ok(op_q.imm[0], op_q.imm[2], op_q.imm[3]))
                      result_q <= APU_VK_ERROR_FORMAT_NOT_SUPPORTED;
                    state_q     <= StRep;
                  end
                  ExecMres: begin
                    // vkGetMemoryResourcePropertiesMESA:
                    // memoryTypeBits = 3 (types 0+1 from the profile)
                    exec_w_q[0*32 +: 32] <= 32'd3;
                    state_q     <= StRep;
                  end
                  ExecQueryRes: begin
                    gq_first_q   <= op_q.imm[0];
                    gq_count_q   <= op_q.imm[1];
                    gq_flags_q   <= op_q.imm[2];
                    gq_dsize_q   <= op_q.q[2];
                    gq_stride_q  <= op_q.q[3];
                    gq_ptype_q   <= ent_q.aux[7:0];
                    gq_mask_q    <= ent_q.aux[31:8];
                    gq_pool_q    <= ent_q.size[31:0];
                    gq_base_q    <= {16'h0, ent_q.aux[63:48]} << 6;
                    gq_qi_q      <= '0;
                    gq_rd_q      <= '0;
                    gq_av_q      <= 1'b0;
                    gq_ct_q      <= '0;
                    gq_ew_q      <= '0;
                    gq_notready_q<= 1'b0;
                    state_q      <= StQryGo;
                  end
                  ExecBufAddr: begin
                    // Vulkan 1.2 BDA / opaque capture address: return
                    // 64'h0000_0001_0000_0000 + aperture_base + bind_off
                    if (op_q.cmd_type ==
                        APU_VN_TYPE_VK_GET_DEVICE_MEMORY_OPAQUE_CAPTURE_ADDRESS_EXT) begin
                      exec_w_q[0*32 +: 32] <= ent_q.aux[63:32];
                      exec_w_q[1*32 +: 32] <= 32'h0000_0001;
                      state_q <= StRep;
                    end else if (ent_q.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE) begin
                      exec_w_q[0*32 +: 32] <= 32'h0;
                      exec_w_q[1*32 +: 32] <= 32'h0;
                      state_q <= StRep;
                    end else begin
                      bda_boff_q <= ent_q.bind_offset[31:0];
                      otr_q <= '{op: APU_OBJTAB_OP_READSLOT,
                                 id: {48'h0, ent_q.bind_mem[15:0]},
                                 kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                                 default: '0};
                      ot_ret_q <= StBdaMemC;
                      state_q  <= StOtReq;
                    end
                  end
                  ExecSemVal: begin
                    // Vulkan 1.2 vkGetSemaphoreCounterValue: 64-bit
                    // timeline counter parked in ObjTab entry aux[63:0]
                    exec_w_q[0*32 +: 32] <= ent_q.aux[31:0];
                    exec_w_q[1*32 +: 32] <= ent_q.aux[63:32];
                    state_q <= StRep;
                  end
                  ExecGran: begin
                    // 1x1 pixel render/rendering area granularity
                    exec_w_q[0*32 +: 32] <= 32'd1;
                    exec_w_q[1*32 +: 32] <= 32'd1;
                    state_q <= StRep;
                  end
                  ExecToolZero: begin
                    exec_w_q[0*32 +: 32] <= 32'd0;
                    exec_w_q[1*32 +: 32] <= 32'd0;
                    state_q <= StRep;
                  end
                  ExecDslSup: begin
                    exec_w_q[0*32 +: 32] <= 32'd1;
                    state_q <= StRep;
                  end
                  ExecPeerMem: begin
                    exec_w_q[0*32 +: 32] <= 32'hF;
                    state_q <= StRep;
                  end
                  ExecDevBufReq: begin
                    // Vulkan 1.3 maintenance4: compute requirements
                    // directly from VkBufferCreateInfo.size (q[1])
                    exec_w_q[0*32 +: 32] <= dbuf_rsz_w == 32'h0 ? 32'd256 : dbuf_rsz_w;
                    exec_w_q[1*32 +: 32] <= 32'h0;
                    exec_w_q[2*32 +: 32] <= 32'd256;
                    exec_w_q[3*32 +: 32] <= 32'h0;
                    exec_w_q[4*32 +: 32] <= 32'd3;
                    state_q <= StRep;
                  end
                  ExecDevImgReq: begin
                    // Vulkan 1.3 maintenance4: walk mip chain from
                    // VkImageCreateInfo without creating an image
                    imw_m_q   <= '0;
                    imw_nm_q  <= (op_q.imm[6] == 32'd0) ? 5'd1 : 5'(op_q.imm[6]);
                    imw_tgt_q <= 5'h1F;
                    imw_acc_q <= '0;
                    imw_w_q   <= (op_q.imm[3] == 32'd0) ? 16'd1 : 16'(op_q.imm[3]);
                    imw_h_q   <= (op_q.imm[4] == 32'd0) ? 16'd1 : 16'(op_q.imm[4]);
                    imw_fmt_q <= (f_img_fmt(op_q.imm[2]) == APU_IMG_FMT_NONE)
                                 ? 8'd2 : f_img_fmt(op_q.imm[2]);
                    imw_smp_q <= img_smp_w;
                    imw_ret_q <= StDevImgReqRep;
                    state_q   <= StImgMip;
                  end
                  ExecPrivGet: begin
                    // Vulkan 1.3 privateData: stored u64 in slot aux
                    exec_w_q[0*32 +: 32] <= ent_q.aux[31:0];
                    exec_w_q[1*32 +: 32] <= ent_q.aux[63:32];
                    state_q <= StRep;
                  end
                  ExecZeroU64: begin
                    exec_w_q[0*32 +: 32] <= 32'h0;
                    exec_w_q[1*32 +: 32] <= 32'h0;
                    state_q <= StRep;
                  end
                  default: state_q <= StRep;
                endcase
              end
              APU_VN_ACT_ALLOC: begin
// pragma translate_off
`ifdef VNFRONT_TRACE
                $display("ALLOC kind=%0d new=%0d ct=%0d",
                         act_q.obj_kind, op_ns_w,
                         op_q.cmd_type);
`endif
// pragma translate_on
                if (op_ns_w >= 0) begin
                  // §7b: layout objects park a payload extent first —
                  // an ObjPay FULL means the object is never created
                  if (act_q.obj_kind ==
                      6'(APU_VN_KIND_VK_PIPELINE_LAYOUT)) begin
                    prepend_w_q[0] <= op_q.imm[1];
                    prepend_w_q[1] <= op_q.imm[2];
                    prepend_n_q    <= 2'(prepend_n(act_q.obj_kind));
                    op_words_q     <= 16'(op_q.pay_words) +
                                      16'(prepend_n(act_q.obj_kind));
                    opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                                  words: 32'(op_q.pay_words) +
                                          32'(prepend_n(act_q.obj_kind)),
                                  default: '0};
                    op_ret_q <= StPayAlcCpl;
                    state_q  <= StOpReq;
                  end else if (act_q.obj_kind ==
                      6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT)) begin
                    // §12.3 F5: bindings become two-word {binding,type,
                    // count}/{off,dyn,dynbase} rows behind a header
                    // word; <= APU_DESC_BND bindings is a device limit
                    if (op_q.imm[1] > 32'(APU_DESC_BND)) begin
                      result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
                      state_q  <= StRep;
                    end else begin
                      prepend_n_q <= '0;
                      dsl_next_q <= 16'd1 + 3*16'(op_q.imm[1]);
                      // DI-H2: a BindingFlagsCreateInfo pNext prefixes pay
                      // with {bindingCount,pBindingFlags[]}.  Read that
                      // count now so the ObjPay extent and the immutable-
                      // sampler detect in StDslFszC size the binding
                      // records only — never the prefix words.
                      if (dsl_bf_w) begin
                        stg_i_q   <= '0;
                        stg_ret_q <= StDslFszC;
                        state_q   <= StStgRd;
                      end else begin
                        state_q   <= StDslFszC;
                      end
                    end
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
                    // §12.3 F5: Σ pPoolSizes.descriptorCount ×
                    // APU_DESC_BYTES of aperture record backing,
                    // allocated through vgpages after the staged
                    // {type,count} pairs are summed
                    ds_i_q  <= '0;
                    dsum_q  <= '0;
                    state_q <= StDPoolSum;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_SHADER_MODULE)) begin
                    // G3b-ii: the pCode words park in an ObjPay
                    // extent (chunk-parked in aux[63:32]); the FILL
                    // that follows streams them into a resident slot
                    // and runs the commit scan for validation
                    opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                                  words: 32'(op_q.blob[0].words),
                                  default: '0};
                    op_ret_q <= StShModObj;
                    state_q  <= StOpReq;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_DEVICE_MEMORY)) begin
                    // 3d-b: pNext policy before any allocation —
                    //   VkExportMemoryAllocateInfo     : handleTypes must
                    //     subset VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD
                    //   VkMemoryAllocateFlagsInfo    : flags must be 0
                    //   VkMemoryDedicatedAllocateInfo: hint, ignored
                    //   VkImportMemoryFdInfoKHR /
                    //   VkImportMemoryResourceInfoMESA: refused
                    if (alloc_ext_bad_w) begin
                      result_q <= APU_VK_ERROR_INVALID_EXTERNAL_HANDLE;
                      state_q  <= StRep;
                    end else if (alloc_feat_bad_w) begin
                      result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
                      state_q  <= StRep;
                    end else if (op_q.imm[2] == 32'd1) begin
                      pg_ok_q  <= 1'b1;
                      pg_res_q <= APU_MEM_UNBACKED;
                      state_q  <= StAllocGo;
                    end else begin
                      pg_op_q    <= APU_VGPAGES_OP_ALLOC_PRIV;
                      pg_base_q  <= '0;
                      pg_bytes_q <= op_ds_w < 0 ? 32'h0 : 32'(op_q.q[op_ds_w]);
                      pg_ret_q   <= StAllocGo;
                      state_q    <= StPgReq;
                    end
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_IMAGE)) begin
                    // §12.3 C/5b: validate + mip-walk layer_bytes
                    // before the ALLOC (entry.size = requirement)
                    state_q <= StImgCk;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_IMAGE_VIEW)) begin
                    state_q <= StImgVwCk;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_BUFFER_VIEW)) begin
                    // §12.3 texel-buffer view — bound-extent check needs
                    // the buffer's bound VkDeviceMemory (2nd ObjTab read)
                    state_q <= StBufVwCk;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_SAMPLER)) begin
                    state_q <= StSamCk;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_RENDER_PASS) ||
                               act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_FRAMEBUFFER)) begin
                    // G1c: payload objects — the staged keep words
                    // copy verbatim to ObjPay; the object gets
                    // aux[63:48]=base, aux[47:32]=words (retire frees
                    // the extent through the is_pay_kind path)
                    prepend_n_q <= '0;
                    op_words_q  <= 16'(op_q.pay_words);
                    opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                                  words: 32'(op_q.pay_words),
                                  default: '0};
                    op_ret_q <= StPayAlcCpl;
                    state_q  <= StOpReq;
                  end else if (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_QUERY_POOL)) begin
                    // bounded profile (mirrors vn_golden): imm[0]=0,
                    // imm[1]=queryType in {0,1,2}, imm[2]=queryCount
                    // <=4096, imm[3]=statistics mask subset of 0x87 for
                    // PIPELINE_STATISTICS and 0 otherwise; any violation
                    // refuses before the ObjTab alloc
                    if (op_q.imm[0] != 32'h0 ||
                        !(op_q.imm[1] == 32'd0 || op_q.imm[1] == 32'd1 ||
                          op_q.imm[1] == 32'd2) ||
                        op_q.imm[2] > 32'd4096 ||
                        (op_q.imm[1] == 32'd1
                           ? (op_q.imm[3] & ~32'h87) != 32'h0
                           : op_q.imm[3] != 32'h0)) begin
                      result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
                      state_q  <= StRep;
                    end else if (op_q.imm[2] == 32'd0) begin
                      // empty pool: no result extent
                      op_base_q <= '0;
                      op_words_q <= '0;
                      state_q  <= StAllocGo;
                    end else begin
                      // result store: uniform 16-word (64B) slot record —
                      // word[0] availability, words[1:8] up to 4 x u64
                      // counters, rest reserved; power-of-2 stride keeps
                      // slot addressing a shift.  Base is parked into
                      // aux[63:32] as {chunk,words} at StAllocCpl.
                      // StPayAlcCpl captures op_base_q and falls through
                      // to StAllocGo for this kind.
                      op_words_q <= 16'(op_q.imm[2] << 4);
                      opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                                    words: 32'(op_q.imm[2] << 4),
                                    default: '0};
                      op_ret_q <= StPayAlcCpl;
                      state_q  <= StOpReq;
                    end
                  end else begin
                    state_q <= StAllocGo;
                  end
                end else if (act_q.obj_kind ==
                             6'(APU_VN_KIND_VK_DESCRIPTOR_SET)) begin
                  // §12.3 F5: vkAllocateDescriptorSets elements need
                  // the staged layout ids — descriptor-set chain;
                  // the first failure latches ds_err_q so the
                  // remaining elements echo VK_NULL_HANDLE without
                  // further pool consumption
                  ds_err_q    <= 1'b0;
                  blob_sel_q  <= act_q.flags[1];
                  blob_i_q    <= '0;
                  blob_n_q    <= 16'(op_q.blob[act_q.flags[1]].words
                                    >> 1);
                  blob_ret_q  <= StDSetLayLo;
                  blob_done_q <= StRep;
                  // DI-H2: a VariableDescriptorCountAllocateInfo pNext
                  // prefixes pay with {descriptorSetCount,
                  // pDescriptorCounts[]} — read the count word first so
                  // payskip/cnt can offset the layout-id reads.
                  ds_vact_q   <= '0;
                  if (ds_vd_w) begin
                    ds_vdsc_q    <= 1'b1;
                    ds_vcnt_q    <= '0;
                    ds_payskip_q <= '0;
                    stg_i_q      <= '0;
                    stg_ret_q    <= StDSetVdscC;
                    state_q      <= StStgRd;
                  end else begin
                    ds_vdsc_q    <= 1'b0;
                    ds_vcnt_q    <= '0;
                    ds_payskip_q <= '0;
                    state_q      <= StBlobRd;
                  end
                end else if (act_q.obj_kind ==
                             6'(APU_VN_KIND_VK_PIPELINE) &&
                             op_q.pay_words != 16'h0) begin
                  // §7b/5a-ii: per-element {module id, spec, layout id}
                  // in the staging SRAM; out-ids in the flags[1] blob.
                  // No ObjPay extent — the object keeps {slot,layout}
                  // in aux and failed elements echo VK_NULL_HANDLE.
                  // G1c: graphics elements take the staged keep-word
                  // parse at StGpRd and DO park a 44-word ObjPay state
                  // block ({pay_base,gfx,fs,vs} in aux lo).
                  blob_sel_q  <= act_q.flags[1];
                  blob_i_q    <= '0;
                  blob_n_q    <= 16'(op_q.blob[act_q.flags[1]].words
                                    >> 1);
                  pl_errv_q   <= 1'b0;
                  pre_gp_q    <= op_q.cmd_type ==
                                 APU_VN_TYPE_VK_CREATE_GRAPHICS_PIPELINES_EXT;
                  blob_ret_q  <= StPipeH0;
                  blob_done_q <= StRep;
                  state_q     <= StBlobRd;
                end else begin
                  // act flags[1] names the blob slot holding the
                  // out ids (vkAllocateDescriptorSets emits its
                  // pDescriptorSets in blob 1, behind pSetLayouts).
                  blob_sel_q  <= act_q.flags[1];
                  blob_i_q    <= '0;
                  blob_n_q    <= 16'(op_q.blob[act_q.flags[1]].words
                                    >> 1);
                  blob_ret_q  <= StElemAlloc;
                  blob_done_q <= StRep;
                  state_q     <= StBlobRd;
                end
              end
              APU_VN_ACT_RETIRE: begin
                if (op_ret_w < 0) begin
                  // blob-carried retire (vkFreeCommandBuffers /
                  // vkFreeDescriptorSets): per-id LOOKUP+RETIRE
                  blob_sel_q  <= 1'b0;
                  blob_i_q    <= '0;
                  blob_n_q    <= 16'(op_q.blob[0].words >> 1);
                  blob_ret_q  <= StElemRetL;
                  blob_done_q <= StRep;
                  state_q     <= StBlobRd;
                end else if (act_q.obj_kind ==
                             6'(APU_VN_KIND_VK_COMMAND_BUFFER) ||
                             act_q.obj_kind ==
                             6'(APU_VN_KIND_VK_FENCE) ||
                             is_pay_kind(act_q.obj_kind) ||
                             is_auxret_kind(act_q.obj_kind)) begin
                  // pre-LOOKUP: aux[7:0] frees the arena bit for
                  // CB/FENCE; aux[63:32] frees the ObjPay extent for
                  // payload kinds
                  otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                               id: APU_VN_ID_TAG | op_q.q[
                                   op_ret_w],
                               kind: act_q.obj_kind, default: '0};
                  ot_ret_q <= StRetPre;
                  state_q  <= StOtReq;
                end else begin
                  otr_q    <= '{op: APU_OBJTAB_OP_RETIRE,
                               id: APU_VN_ID_TAG | op_q.q[
                                   op_ret_w],
                               kind: act_q.obj_kind, default: '0};
                  ot_ret_q <= StRetCpl;
                  state_q  <= StOtReq;
                end
              end
              APU_VN_ACT_BIND: begin
                if (op_q.cmd_type ==
                    APU_VN_TYPE_VK_BIND_BUFFER_MEMORY_2_EXT ||
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_BIND_IMAGE_MEMORY_2_EXT) begin
                  // 3d-b: the *Memory2 array elements stage
                  // {res, mem, off} triples — walk them
                  if (op_q.imm[0][15:0] == 16'h0) begin
                    state_q <= StRep;
                  end else begin
                    b2_i_q    <= '0;
                    b2_h_q    <= '0;
                    stg_i_q   <= '0;
                    stg_ret_q <= StBind2Rd;
                    state_q   <= StStgRd;
                  end
                end else begin
                  if (op_ls1_w < 0 || op_ls2_w < 0) begin
                    result_q <= APU_VK_ERROR_UNKNOWN;
                    state_q  <= StRep;
                  end else begin
                    otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                                 id: {32'h0, hnd_q[op_ls2_w]},
                                 kind: op_q.qkind[op_ls2_w], default: '0};
                    ot_ret_q <= StBindMemCk;
                    state_q  <= StOtReq;
                  end
                end
              end
              APU_VN_ACT_CB_BEGIN, APU_VN_ACT_CB_END,
              APU_VN_ACT_CB_RESET, APU_VN_ACT_RECORD:
                state_q <= StCbGo;
              APU_VN_ACT_SUBMIT: begin
                blob_sel_q  <= 1'b1;
                blob_i_q    <= '0;
                blob_n_q    <= 16'(op_q.blob[1].words >> 1);
                sub_more_q  <= 1'b0;
                sub_q       <= '{fence_idx:
                                (op_fs_w >= 0 &&
                                 ent_q.aux[7:0] < 8'(Fences))
                                ? 5'(ent_q.aux[7:0]) : FENCE_NONE,
                                ctx: ctx_i,
                                nbufs: '0, crec: '0, chndl: '0};
                sub_armed_q <= (op_fs_w >= 0 &&
                                ent_q.aux[7:0] < 8'(Fences));
                // §7b exception contract: a rejected element must not
                // lose the whole submission — Mesa appends its
                // feedback command buffer and the guest's fence wait
                // polls the slot that CB fills.  Bad elements are
                // skipped, the resolvable buffers still execute and
                // the fence completes DEVICE_LOST at StDone.
                sub_lost_q  <= 1'b0;
                blob_ret_q  <= StElemSub;
                blob_done_q <= StSubPush;
                state_q     <= StBlobRd;
              end
              APU_VN_ACT_WAIT: begin
                case (op_q.cmd_type)
                  APU_VN_TYPE_VK_DEVICE_WAIT_IDLE_EXT,
                  APU_VN_TYPE_VK_QUEUE_WAIT_IDLE_EXT,
                  APU_VN_TYPE_VK_WAIT_SEMAPHORES_EXT:
                    state_q <= StWaitIdle;
                  APU_VN_TYPE_VK_WAIT_FOR_FENCES_EXT,
                  APU_VN_TYPE_VK_RESET_FENCES_EXT: begin
                    blob_sel_q  <= 1'b0;
                    blob_i_q    <= '0;
                    blob_n_q    <= 16'(op_q.blob[0].words >> 1);
                    fmask_q     <= '0;
                    wall_q      <= op_q.imm[1] != 32'h0;
                    blob_ret_q  <= StElemFenc;
                    blob_done_q <= op_q.cmd_type ==
                                   APU_VN_TYPE_VK_RESET_FENCES_EXT
                                   ? StFencClr : StFencPoll;
                    state_q     <= StBlobRd;
                  end
                  APU_VN_TYPE_VK_GET_FENCE_STATUS_EXT: begin
                    if (op_ls1_w < 0 ||
                        ent_q.aux[7:0] >= 8'(Fences)) begin
                      result_q <= APU_VK_ERROR_UNKNOWN;
                    end else begin
                      result_q <= ex_fence_lost_i[fenc_fsb_w]
                          ? APU_VK_ERROR_DEVICE_LOST
                          : ex_fence_signaled_i[fenc_fsb_w]
                            ? APU_VK_SUCCESS : APU_VK_NOT_READY;
                    end
                    state_q <= StRep;
                  end
                  default: state_q <= StRep;
                endcase
              end
              APU_VN_ACT_POOL_RESET: begin
                if (op_q.cmd_type ==
                    APU_VN_TYPE_VK_RESET_DESCRIPTOR_POOL_EXT) begin
                  // §12.3 F5: bump the pool epoch so sets minted from
                  // it become dead at dispatch; bump/counters clear
                  if (op_ls1_w < 0) begin
                    result_q <= APU_VK_ERROR_UNKNOWN;
                    state_q  <= StRep;
                  end else begin
                    otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                                 id: {32'h0, hnd_q[op_ls1_w]},
                                 kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                                 default: '0};
                    ot_ret_q <= StDPoolRs;
                    state_q  <= StOtReq;
                  end
                end else begin
                  // §5a G3b-iii: command-pool reset — the chain head
                  // is the pool's aux[63:32]; StPoolLoop LOOKUPs it.
                  // A reset with command buffers still in flight would
                  // wipe their streams under the executor — the spec
                  // requires the app to have synchronized; drain first
                  // rather than corrupting the read
                  if (op_ls1_w < 0) begin
                    result_q <= APU_VK_ERROR_UNKNOWN;
                    state_q  <= StRep;
                  end else if (pushed_q != ex_done_seq_i) begin
                    pw_ret_q <= StPoolLoop;
                    state_q  <= StCbPendW;
                  end else
                    state_q <= StPoolLoop;
                end
              end
              APU_VN_ACT_EVENT: begin
                // §5a G3b-iii + Vulkan 1.2/1.3/1.4 host mutations:
                // vkGetEventStatus/vkSetEvent/vkResetEvent,
                // vkResetQueryPool (hostQueryReset),
                // vkSignalSemaphore (timelineSemaphore),
                // vkSetPrivateData (privateData), vkCopyImageToImage.
                if (op_q.cmd_type ==
                    APU_VN_TYPE_VK_RESET_QUERY_POOL_EXT) begin
                  gq_first_q <= op_q.imm[0];
                  gq_count_q <= op_q.imm[1];
                  gq_pool_q  <= ent_q.size[31:0];
                  gq_base_q  <= {16'h0, ent_q.aux[63:48]} << 6;
                  gq_qi_q    <= '0;
                  state_q    <= (op_q.imm[1] == 32'h0 ||
                                 op_q.imm[0] >= ent_q.size[31:0])
                                ? StRep : StQryHostRst;
                end else if (op_q.cmd_type ==
                             APU_VN_TYPE_VK_SIGNAL_SEMAPHORE_EXT) begin
                  sem_sig_ph_q <= '0;
                  stg_i_q      <= '0;
                  stg_ret_q    <= StSigSemRd;
                  state_q      <= StStgRd;
                end else if (op_q.cmd_type ==
                             APU_VN_TYPE_VK_SET_PRIVATE_DATA_EXT) begin
                  if (op_ls1_w < 0) begin
                    result_q <= APU_VK_ERROR_UNKNOWN;
                    state_q  <= StRep;
                  end else begin
                    hnd_pay_q   <= hnd_q[op_ls1_w];
                    auxlo_val_q <= op_q.q[3][31:0];
                    auxhi_val_q <= op_q.q[3][63:32];
                    auxlo_ret_q <= StSigSemAuxH;
                    state_q     <= StAuxLo;
                  end
                end else if (op_q.cmd_type ==
                             APU_VN_TYPE_VK_COPY_IMAGE_TO_IMAGE_EXT) begin
                  state_q <= StRep;
                end else begin
                  if (op_ls1_w < 0) begin
                    result_q <= APU_VK_ERROR_UNKNOWN;
                    state_q  <= StRep;
                  end else if (op_q.cmd_type ==
                               APU_VN_TYPE_VK_GET_EVENT_STATUS_EXT) begin
                    result_q <= ent_q.state[0]
                                ? APU_VK_EVENT_SET : APU_VK_EVENT_RESET;
                    state_q  <= StRep;
                  end else begin
                    hnd_pay_q  <= hnd_q[op_ls1_w];
                    stv_val_q  <= {31'h0, op_q.cmd_type ==
                                   APU_VN_TYPE_VK_SET_EVENT_EXT};
                    stv_mask_q <= 32'h1;
                    stv_ret_q  <= StRep;
                    state_q    <= StStSet;
                  end
                end
              end
              default: begin
                result_q <= APU_VK_ERROR_UNKNOWN;
                state_q  <= StRep;
              end
            endcase
          end

          // ---- generic subroutines --------------------------------------
          StOtReq: if (ot_req_ready_i) state_q <= StOtCpl;
          StOtCpl: if (ot_cpl_valid_i) state_q <= ot_ret_q;
          // RESET_POOL/DESTROY_POOL stream SWEEP interims before the
          // final OK — their consumer states are valid-gated
          // themselves, so route straight there instead of consuming
          // the first interim in StCrCpl
          StCrReq: if (cr_req_ready_i)
            state_q <= crr_q.op == APU_CMDREC_OP_RESET_POOL
                       ? StPoolSweep
                       : crr_q.op == APU_CMDREC_OP_DESTROY_POOL
                         ? StPoolDes
                         : crr_q.pay_n != 16'h0 ? StPaySend : StCrCpl;
          StCrCpl: if (cr_cpl_valid_i) state_q <= cr_ret_q;
          StOpReq: if (op_req_ready_i) state_q <= StOpCpl;
          StOpCpl: if (op_cpl_valid_i) begin
            state_q <= op_ret_q;
            if (op_cpl_i.status != APU_OBJPAY_OK &&
                (op_ret_q == StDiHdrC || op_ret_q == StDiRow0C ||
                 op_ret_q == StDiRow1C || op_ret_q == StDiPtrC ||
                 op_ret_q == StDiSam0C || op_ret_q == StDiSam1C))
              state_q <= StDiFail;
          end
          // one staged payload word -> stg_word_q -> stg_ret_q
          StStgRd:  state_q <= StStgCap;
          StStgCap: begin
            stg_word_q <= stg_rdata;
            state_q    <= stg_ret_q;
          end
          StCsRd:  if (front_rdy) state_q <= StCsCap;
          StCsCap: begin
            if (cs_rvalid_i) begin
              if (cs_err_i) begin
                // CS word outside the window: fail like a decode fault
                fault_q <= APU_VN_FAULT_BOUND;
                state_q <= StDone;
              end else begin
                csw_q   <= cs_rdata_i;
                state_q <= cs_ret_q;
              end
            end
          end

          // ---- blob u64 reader: -> blob_id_q then blob_ret_q ------------
          StBlobRd: begin
            if (blob_i_q >= blob_n_q) begin
              state_q <= blob_done_q;
            end else begin
              csa_q    <= cs_base_q + op_q.blob[blob_sel_q].off +
                          16'(blob_i_q << 1);
              cs_ret_q <= StBlobLo;
              state_q  <= StCsRd;
            end
          end
          StBlobLo: begin
            blob_id_q[31:0] <= csw_q;
            csa_q    <= csa_q + 16'h1;
            cs_ret_q <= StBlobHi;
            state_q  <= StCsRd;
          end
          StBlobHi: begin
            // blob u64s are client object ids: tag them into the
            // client-id namespace so ObjTab resolves them through the
            // directory and never the {gen,slot} handle fast path
            blob_id_q[63:32] <= csw_q | APU_VN_ID_TAG[63:32];
            state_q <= blob_ret_q;
          end

          // ---- ALLOC single NEW-slot ------------------------------------
          StAllocGo: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            if (op_q.cmd_type == 32'd70)
              $display("[DBG] vnf allocgo: kind=%0d ns=%0d q0=%016x t=%0t",
                       act_q.obj_kind, op_ns_w, op_q.q[0], $time);
`endif
// pragma translate_on
            if (op_q.cmd_type == APU_VN_TYPE_VK_CREATE_FENCE_EXT &&
                fence_free() == 8'hFF) begin
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else if ((act_q.obj_kind ==
                          6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
                          act_q.obj_kind ==
                          6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) &&
                         !pg_ok_q) begin
              // §7b/5a-ii: vgpages FULL -> OOM, no object created
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else begin
              // created size -> aux[31:8] blocks (ObjTab.ALLOC ignores
              // req.size); buffers in 256B units — §12.3 5b: images
              // carry {h,w} in aux[31:0] instead and layer_bytes>>6 in
              // state, so no size aux write
              if (op_q.cmd_type == APU_VN_TYPE_VK_CREATE_BUFFER_EXT)
                aux_size_q <= 24'((op_ds_w < 0 ? 64'h0 : op_q.q[op_ds_w]) +
                                  64'd255 >> 8);
              else
                aux_size_q <= '0;
              if (op_q.cmd_type == APU_VN_TYPE_VK_CREATE_FENCE_EXT)
                are_i_q <= 5'(fence_free());
              otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                         id: APU_VN_ID_TAG | op_q.q[op_ns_w],
                         kind: act_q.obj_kind,
                         parent_id: act_ps_w < 0 ? 64'h0
                                                 : {32'h0, hnd_q[act_ps_w]},
                         // §7b/5a-ii: entry.size feeds descriptor
                         // dispatch (buffer size) and the memory FREE;
                         // §12.3 F5: for pools it is the record-store
                         // byte capacity Σcount×APU_DESC_BYTES;
                         // §12.3 5b: for images it is the bound-memory
                         // requirement layers*layer_bytes
                         size: act_q.obj_kind ==
                              6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)
                              // §5a G3b-iii: size[63:32] parks the
                              // free-list ObjPay block {chunk,words}
                              ? {fl_base_q == 32'h0
                                 ? 32'h0
                                 : {16'(fl_base_q >> 6),
                                    16'(DsFreeMax + 1)},
                                 ds_pool_bytes_w > 64'hFFFF_FFFF
                                 ? 32'hFFFF_FFFF
                                 : 32'(ds_pool_bytes_w)}
                              : act_q.obj_kind ==
                                6'(APU_VN_KIND_VK_IMAGE)
                              // 3D stores depth as the layer count
                              // (aux), and one layer_bytes is one
                              // slice.  The bound size has to be
                              // depth*layer_bytes or a full-volume
                              // clear walks off the mapping.  1D/2D
                              // use arrayLayers.
                              ? 64'(op_q.imm[1] == 32'd2
                                    ? op_q.imm[5] : op_q.imm[7]) *
                                // MSAA: imw_lay_q is the per-sample
                                // plane; the bound size is
                                // layers*samples*plane.
                                64'(imw_lay_q << img_smp_w)
                              : act_q.obj_kind ==
                                6'(APU_VN_KIND_VK_QUERY_POOL)
                              // bounded profile: entry.size = queryCount
                              ? {32'h0, op_q.imm[2]}
                              : act_q.obj_kind ==
                                6'(APU_VN_KIND_VK_BUFFER_VIEW)
                              // §12.3 texel-buffer view: entry.size =
                              // {range[63:32], offset[31:0]} resolved in
                              // StBufVwMC (VK_WHOLE_SIZE already applied)
                              ? {bvw_rng_q, bvw_off_q}
                              : act_q.obj_kind ==
                                6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT)
                              // DI-H2: entry.size[33:0] parks the
                              // variable-binding marker
                              // {has,num[15:0],max[15:0],dyn}.  Always
                              // encode (has=0 for plain layouts) so bit0
                              // is a reliable flag; entry.size is never
                              // read for kind-16 objects.
                              ? {30'h0, dsl_vb_dyn_q, dsl_vb_max_q,
                                 dsl_vb_num_q, dsl_vb_v_q}
                              : op_ds_w < 0 ? 64'h0 : op_q.q[op_ds_w],
                         // §12.3 3d-d: a type-1 (lazy host-visible)
                         // entry is born aux[63:32]=UNBACKED — no
                         // SETAUXHI window in which a racing
                         // MAP_BLOB could read aux=0 as base 0
                         offset: act_q.obj_kind ==
                                 6'(APU_VN_KIND_VK_DEVICE_MEMORY) &&
                                 op_q.imm[2] == 32'd1
                                 ? {APU_MEM_UNBACKED, 32'h0} : 64'h0,
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StAllocCpl;
              state_q  <= StOtReq;
            end
          end
          StAllocCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              if (is_pay_kind(act_q.obj_kind)) begin
                // object not created: release the payload extent
                opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                              addr: op_base_q,
                              words: {16'h0, op_words_q},
                              default: '0};
                op_ret_q <= StRep;
                state_q  <= StOpReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_QUERY_POOL) &&
                           op_words_q != 16'h0) begin
                // object not created: release the result extent
                opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                              addr: op_base_q,
                              words: {16'h0, op_words_q},
                              default: '0};
                op_ret_q <= StRep;
                state_q  <= StOpReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_SHADER_MODULE)) begin
                // G3b-ii: object not created — release the parked
                // pCode extent
                opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                              addr: op_base_q,
                              words: {16'h0, op_words_q},
                              default: '0};
                op_ret_q <= StRep;
                state_q  <= StOpReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) &&
                           fl_base_q != 32'h0) begin
                // §5a G3b-iii: release the free-list block first,
                // then the record-store pages
                opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                             addr: fl_base_q,
                             words: 32'(DsFreeMax + 1), default: '0};
                op_ret_q <= StDPoolFlF;
                state_q  <= StOpReq;
              end else if ((act_q.obj_kind ==
                            6'(APU_VN_KIND_VK_DEVICE_MEMORY) &&
                            pg_res_q != APU_MEM_UNBACKED) ||
                           act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
                // release the held aperture pages — §12.3 C: a lazy
                // type-1 allocation holds none
                pg_op_q  <= APU_VGPAGES_OP_FREE;
                pg_ret_q <= StRep;
                state_q  <= StPgReq;
              end else begin
                state_q <= StRep;
              end
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
              // §12.3 F5: aux[31:0] = record-store aperture byte base,
              // aux[63:32] = {nsets[19:0], bump[11:0]},
              // state = {maxSets[15:0], epoch[15:0]}
              hnd_pay_q   <= ot_cpl_i.handle;
              auxlo_val_q <= pg_res_q;
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q <= StDPoolAuxH;
              state_q     <= StAuxLo;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_BUFFER_EXT) begin
              otr_q <= '{op: APU_OBJTAB_OP_SETAUX,
                         id: {32'h0, ot_cpl_i.handle},
                         kind: act_q.obj_kind,
                         mask: 32'hFFFF_FF00,
                         value: {aux_size_q, 8'h0},
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StAllocAux;
              state_q  <= StOtReq;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_IMAGE_EXT) begin
              // §9a image aux: [15:0]=w [31:16]=h [39:32]=fmt
              // [44:40]=mips [53:45]=layers (depth for 3D) [63:54]=usage.
              // state[18:0] = layer_bytes>>6, state[20:19] = VkImageType.
              // MemReq answers layers*layer_bytes exactly.
              hnd_pay_q   <= ot_cpl_i.handle;
              auxlo_val_q <= {op_q.imm[4][15:0], op_q.imm[3][15:0]};
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q <= StImgAuxH;
              state_q     <= StAuxLo;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_IMAGE_VIEW_EXT) begin
              // view aux: [15:0]=image slot, [27:16]=swizzle (4x3b),
              // [31:28]=baseMip, [35:32]=levelCount, [45:36]=baseLayer,
              // [55:46]=layerCount, [58:56]=descriptor dim
              hnd_pay_q   <= ot_cpl_i.handle;
              auxlo_val_q <= {4'(op_q.imm[8]),
                              3'(op_q.imm[6][2:0]),
                              3'(op_q.imm[5][2:0]),
                              3'(op_q.imm[4][2:0]),
                              3'(op_q.imm[3][2:0]),
                              hnd_q[op_ls1_w][15:0]};
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q <= StImgVwAuxH;
              state_q     <= StAuxLo;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_SAMPLER_EXT) begin
              hnd_pay_q    <= ot_cpl_i.handle;
              auxlo_val_q  <= sam_w0_q;
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q  <= StSamAuxH;
              state_q      <= StAuxLo;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_BUFFER_VIEW_EXT) begin
              // §12.3 texel-buffer view: aux[31:0]=buffer {gen,slot},
              // aux[63:32]=device format id (StBufVwAuxH writes hi)
              hnd_pay_q    <= ot_cpl_i.handle;
              auxlo_val_q  <= bvw_buf_q;
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q  <= StBufVwAuxH;
              state_q      <= StAuxLo;
            end else if (op_q.cmd_type ==
                         APU_VN_TYPE_VK_CREATE_FENCE_EXT) begin
              otr_q <= '{op: APU_OBJTAB_OP_SETAUX,
                         id: {32'h0, ot_cpl_i.handle},
                         kind: act_q.obj_kind,
                         mask: 32'hFF,
                         value: {27'h0, are_i_q},
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StAllocAux;
              state_q  <= StOtReq;
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_SHADER_MODULE)) begin
              // G3b-ii: aux[63:32] parks the pCode extent
              // {chunk=base>>6, words}; aux[31:0] owns no slot —
              // residency is ShaderCore's cache, populated by the
              // validating FILL that follows the aux write
              hnd_pay_q   <= ot_cpl_i.handle;
              auxhi_val_q <= {16'(op_base_q >> 6), op_words_q};
              auxhi_ret_q <= StShFill;
              state_q     <= StAuxSet;
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_DEVICE_MEMORY)) begin
              // §7b/5a-ii: aux[63:32] = aperture page base.
              // §12.3 3d-d: a type-1 entry carries its UNBACKED aux
              // from the ALLOC — only the type-0 private-arena base
              // still goes through SETAUXHI.
              hnd_pay_q <= ot_cpl_i.handle;
              if (op_q.imm[2] == 32'd1)
                state_q <= StRep;
              else begin
                auxhi_val_q <= pg_res_q;
                auxhi_ret_q <= StRep;
                state_q     <= StAuxSet;
              end
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_QUERY_POOL)) begin
              // bounded profile: aux[31:0] = queryType |
              // (pipelineStatistics << 8); aux[63:32] parks the
              // result-extent {chunk,words} for the slot store
              hnd_pay_q    <= ot_cpl_i.handle;
              auxlo_val_q  <= (op_q.imm[3] << 8) | op_q.imm[1];
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q  <= StAuxSet;
              auxhi_val_q  <= {16'(op_base_q >> 6), op_words_q};
              auxhi_ret_q  <= StRep;
              state_q      <= StAuxLo;
            end else if (is_pay_kind(act_q.obj_kind)) begin
              // §7b: copy staging -> ObjPay, then SETAUXHI
              // {base>>6,words} — §5a G3b-i: the parked base is a
              // CHUNK index (64-word chunks) so 2^16 chunks reach the
              // full 16 MiB PayMem; unpark sites <<6 back to words;
              // §12.3 F5: the descriptor-set-layout's
              // row table is already written — auxhi, then the
              // {ndyn,set_bytes} aux half
              hnd_pay_q   <= ot_cpl_i.handle;
              auxhi_val_q <= {16'(op_base_q >> 6), op_words_q};
              if (act_q.obj_kind ==
                  6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT)) begin
                auxhi_ret_q <= StDslAuxL;
                state_q     <= StAuxSet;
              end else begin
                pay_i_q     <= '0;
                pay_done_q  <= StAuxSet;
                auxhi_ret_q <= StRep;
                state_q     <= StPayLoop;
              end
            end else begin
              state_q <= StRep;
            end
          end
          StAllocAux: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK)
              result_q <= APU_VK_ERROR_UNKNOWN;
            else if (op_q.cmd_type == APU_VN_TYPE_VK_CREATE_FENCE_EXT) begin
              falloc_q[are_i_q[$clog2(Fences)-1:0]] <= 1'b1;
              // a fresh fence object owns a clean executor slot: drop
              // signaled/lost state a destroyed fence left behind
              // (fence bits survive the object's lifetime otherwise)
              ex_fence_clr_o[are_i_q[$clog2(Fences)-1:0]] <= 1'b1;
            end
            state_q <= StRep;
          end

          // ---- blob element handlers ------------------------------------
          // multi-create ALLOC of blob_id_q
          StElemAlloc: begin
            // §5a G3b-iii: command buffers are parented on the pool
            // (the second LOOKUP handle; device is the refcnt parent)
            // so RETIRE_KIDS on the pool sweeps them at destroy
            otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                       id: blob_id_q,
                       kind: act_q.obj_kind,
                       parent_id: act_q.obj_kind ==
                                  6'(APU_VN_KIND_VK_COMMAND_BUFFER)
                                  ? {32'h0, hnd_q[op_ls1_w]}
                                  : act_q.parent_qslot ==
                                    APU_VN_QSLOT_NONE
                                    ? 64'h0
                                    : {32'h0,
                                       hnd_q[int'(act_q.parent_qslot)]},
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StElemAllocCpl;
            state_q  <= StOtReq;
          end
          StElemAllocCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q <= StRep;
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_COMMAND_BUFFER)) begin
              // §5a G3b-iii: own {gen,slot} parks in the descriptor's
              // w9; the 64-word descriptor block comes next
              hnd_pay_q <= ot_cpl_i.handle;
              opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                           words: {16'h0, 16'(APU_CBD_WORDS)},
                           default: '0};
              op_ret_q <= StCbPayC;
              state_q  <= StOpReq;
            end else begin
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end
          // §5a G3b-iii: descriptor allocated -> chain link context.
          // The pool chain head lives in the pool's aux[63:32]; the
          // pool's {gen,slot} is the second LOOKUP handle.
          StCbPayC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              // PayMem exhausted -> VK_ERROR_OUT_OF_DEVICE_MEMORY;
              // the ObjTab entry must still retire
              result_q  <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              cbd_q     <= '0;
              otr_q     <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                            kind: act_q.obj_kind, default: '0};
              ot_ret_q  <= StCbFailR;
              state_q   <= StOtReq;
            end else begin
              cbd_q     <= op_cpl_i.base;
              cb_poolh_q <= op_ls1_w < 0
                            ? 32'h0 : hnd_q[op_ls1_w];
              otr_q     <= '{op: APU_OBJTAB_OP_LOOKUP,
                            id: {32'h0, hnd_q[op_ls1_w]},
                            kind: 6'(APU_VN_KIND_VK_COMMAND_POOL),
                            ctx: ctx_i, default: '0};
              ot_ret_q  <= StCbPoolC;
              state_q   <= StOtReq;
            end
          end
          StCbPoolC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              // dead pool mid-alloc: free the descriptor, retire the
              // entry, fail the element
              result_q  <= APU_VK_ERROR_UNKNOWN;
              opr_q     <= '{op: APU_OBJPAY_OP_FREE,
                            addr: cbd_q, words: 32'(APU_CBD_WORDS),
                            default: '0};
              op_ret_q  <= StCbFailF;
              state_q   <= StOpReq;
            end else begin
              cb_head_q <= ot_cpl_i.entry.aux[63:32];
              cbd_wi_q  <= '0;
              state_q   <= StCbDescW;
            end
          end
          // write the descriptor block w0..w11: cmdrec owns w0..w7
          // (flags/count/chain cursors), vnfront owns w8..w11 (pool
          // handle, own handle, chain prev/next)
          StCbDescW: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: cbd_q + 32'(cbd_wi_q),
                         wdata: cbd_wi_q == 5'(APU_CBD_W0)
                                ? {29'h0, op_q.imm[0] != 32'h0, 2'b00}
                                : cbd_wi_q == 5'(APU_CBD_POOL)
                                ? cb_poolh_q
                                : cbd_wi_q == 5'(APU_CBD_OWN)
                                ? hnd_pay_q
                                : cbd_wi_q == 5'(APU_CBD_PNEXT)
                                ? cb_head_q
                                : 32'h0,
                         default: '0};
            op_ret_q <= StCbDescC;
            state_q  <= StOpReq;
          end
          StCbDescC: begin
            cbd_wi_q <= cbd_wi_q + 5'd1;
            if (cbd_wi_q == 5'd11) begin
              // descriptor live: splice at the pool head — old head's
              // w10 (prev) points back at the new descriptor
              if (cb_head_q != 32'h0) begin
                opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                             addr: cb_head_q + 32'(APU_CBD_PPREV),
                             wdata: cbd_q, default: '0};
                op_ret_q <= StCbLinkN;
                state_q  <= StOpReq;
              end else begin
                state_q <= StCbLinkN;
              end
            end else begin
              state_q <= StCbDescW;
            end
          end
          // pool's aux[63:32] head := new descriptor (direct SETAUXHI —
          // StAuxSet targets act_q.obj_kind, not the pool)
          StCbLinkN: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI,
                         id: {32'h0, cb_poolh_q},
                         kind: 6'(APU_VN_KIND_VK_COMMAND_POOL),
                         mask: 32'hFFFF_FFFF,
                         value: cbd_q,
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StCbAuxP;
            state_q  <= StOtReq;
          end
          StCbAuxP: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              // finally park the descriptor in the object's own
              // aux[63:32] — submit/BEGIN/END find it there
              auxhi_val_q <= cbd_q;
              auxhi_ret_q <= StCbAuxP2;
              state_q     <= StAuxSet;
            end
          end
          StCbAuxP2: begin
            blob_i_q <= blob_i_q + 16'd1;
            state_q  <= StBlobRd;
          end
          // alloc-failure unwind: FREE the descriptor (once parked),
          // then retire the half-made ObjTab entry
          StCbFailF: begin
            otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                         kind: act_q.obj_kind, default: '0};
            ot_ret_q <= StCbFailR;
            state_q  <= StOtReq;
          end
          StCbFailR: state_q <= StRep;

          // vkEnumeratePhysicalDevices: register the client ids
          StElemPd: begin
            otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                       id: blob_id_q,
                       kind: 6'(APU_VN_KIND_VK_PHYSICAL_DEVICE),
                       parent_id: act_q.parent_qslot ==
                                  APU_VN_QSLOT_NONE ? 64'h0
                                  : {32'h0,
                                     hnd_q[int'(act_q.parent_qslot)]},
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StElemPdCpl;
            state_q  <= StOtReq;
          end
          StElemPdCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              // remember the client id for
              // vkEnumeratePhysicalDeviceGroups' physicalDevices[] —
              // blob_id_q is tagged, strip APU_VN_ID_TAG
              pd_id_q  <= blob_id_q & ~APU_VN_ID_TAG;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end

          // SUBMIT: LOOKUP each CB id -> EXECUTABLE + aux
          StElemSub: begin
            otr_q <= '{op: APU_OBJTAB_OP_LOOKUP,
                       id: blob_id_q,
                       kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StElemSubCpl;
            state_q  <= StOtReq;
          end
          StElemSubCpl: begin
            if (ot_cpl_i.status == APU_OBJTAB_OK &&
                (ot_cpl_i.entry.state & APU_CB_PENDING) != 0 &&
                pushed_q != ex_done_seq_i) begin
              // the element's owner submission is still in flight —
              // wait for the drain, then re-issue the LOOKUP (otr_q is
              // untouched while we wait)
              state_q <= StElemSubW;
            end else if (ot_cpl_i.status != APU_OBJTAB_OK ||
                (ot_cpl_i.entry.state &
                 (APU_CB_EXECUTABLE | APU_CB_PENDING)) == 0 ||
                ot_cpl_i.entry.aux[63:32] == 32'h0) begin
              // §7b exception contract: reject the ELEMENT, not the
              // submission — Mesa's feedback command buffer must still
              // execute or the guest's slot-polling fence wait hangs.
              // The reply reports the rejection and the armed fence
              // completes DEVICE_LOST at StDone.
              sub_lost_q <= 1'b1;
              blob_i_q   <= blob_i_q + 16'd1;
              state_q    <= StBlobRd;
            end else if (sub_q.nbufs == 3'd4) begin
              // §5a G3b-iii chunked submission: the record is full —
              // park this resolved element, push the four fenceless,
              // mark them PENDING, then resume here with a fresh
              // chunk (single-queue in-order makes the split
              // invisible to the guest)
              sub_pend_crec_q <= ot_cpl_i.entry.aux[63:32];
              sub_pend_hndl_q <= ot_cpl_i.handle;
              sub_more_q      <= 1'b1;
              blob_i_q        <= blob_i_q + 16'd1;
              state_q         <= StSubPush;
            end else begin
              sub_q.crec[sub_q.nbufs[1:0]]  <=
                  ot_cpl_i.entry.aux[63:32];
              sub_q.chndl[sub_q.nbufs[1:0]] <= ot_cpl_i.handle;
              sub_q.nbufs <= sub_q.nbufs + 3'd1;
              blob_i_q    <= blob_i_q + 16'd1;
              state_q     <= StBlobRd;
            end
          end
          // the element was PENDING while its owner submission was in
          // flight — the drain has now completed (cmdexec's EXECUTABLE
          // restore lands before the done count); re-issue the LOOKUP
          StElemSubW:
            if (pushed_q == ex_done_seq_i) state_q <= StOtReq;

          // WAIT/RESET fences: LOOKUP each fence id -> mask
          StElemFenc: begin
            otr_q <= '{op: APU_OBJTAB_OP_LOOKUP,
                       id: blob_id_q,
                       kind: 6'(APU_VN_KIND_VK_FENCE), ctx: ctx_i, default: '0};
            ot_ret_q <= StElemFencCpl;
            state_q  <= StOtReq;
          end
          StElemFencCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.aux[7:0] >= 8'(Fences)) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              fmask_q[ot_cpl_i.entry.aux[$clog2(Fences)-1:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end

          // RECORD: first blob-carried handle into the record
          StElemRec: begin
            otr_q <= '{op: APU_OBJTAB_OP_LOOKUP, id: blob_id_q,
                       kind: op_q.cmd_type ==
                             APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT
                             ? 6'(APU_VN_KIND_VK_DESCRIPTOR_SET)
                             : 6'(APU_VN_KIND_VK_BUFFER),
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StElemRecCpl;
            state_q  <= StOtReq;
          end
          StElemRecCpl: begin
            if (ot_cpl_i.status == APU_OBJTAB_OK &&
                rhi_q < 4'd4) begin
              rec_q.handle[rhi_q[1:0]] <= ot_cpl_i.handle;
              rec_q.kind[rhi_q[1:0]]   <= {2'b0,
                                           ot_cpl_i.entry.kind};
              rhi_q <= rhi_q + 4'd1;
            end
            state_q <= StRecApp;
          end
          // G1c: BeginRenderPass — staged {renderPass, framebuffer}
          // ids become record handles 0/1 (the executor re-resolves
          // them at submit); a miss stores a null handle like the
          // record-time element resolves
          StBrpIdLo: begin
            lay_lo_q  <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StBrpIdHi;
            state_q   <= StStgRd;
          end
          StBrpIdHi: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                          id: APU_VN_ID_TAG | {stg_word_q, lay_lo_q},
                          kind: brp_i_q
                                ? 6'(APU_VN_KIND_VK_FRAMEBUFFER)
                                : 6'(APU_VN_KIND_VK_RENDER_PASS),
                          ctx: ctx_i, default: '0};
            ot_ret_q <= StBrpIdCpl;
            state_q  <= StOtReq;
          end
          StBrpIdCpl: begin
            rec_q.handle[brp_i_q] <=
                ot_cpl_i.status == APU_OBJTAB_OK
                ? ot_cpl_i.handle : 32'h0;
            rec_q.kind[brp_i_q]   <=
                {2'b0, brp_i_q ? 6'(APU_VN_KIND_VK_FRAMEBUFFER)
                               : 6'(APU_VN_KIND_VK_RENDER_PASS)};
            if (brp_i_q) begin
              state_q <= StRecApp;
            end else begin
              brp_i_q   <= 1'b1;
              stg_i_q   <= StgBits'(2);
              stg_ret_q <= StBrpIdLo;
              state_q   <= StStgRd;
            end
          end
          StRecApp: begin
            crr_q    <= '{op: APU_CMDREC_OP_APPEND,
                          cbd: ent_q.aux[63:32], idx: '0,
                          pay_n: pay_send_n_q, flags: '0,
                          rec: rec_q};
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] recapp ctype=%0d psn=%0d vb=%0d hres=%0d bind=%0d t=%0t",
                     rec_q.ctype, pay_send_n_q, pay_vb_q, pay_hres_q,
                     pay_bind_q, $time);
`endif
// pragma translate_on
            cr_ret_q <= StAppendCpl;
            if (pay_send_n_q != 16'h0) begin
              // produce the first payload word while the request is
              // presented; streaming starts after the APPEND accept
              pay_send_q <= '0;
              pro_ret_q  <= StCrReq;
              state_q    <= StPayProd;
            end else begin
              state_q <= StCrReq;
            end
          end

          // ---- blob retire (vkFreeCommandBuffers/DescriptorSets) ----------
          StElemRetL: begin
            otr_q <= '{op: APU_OBJTAB_OP_LOOKUP, id: blob_id_q,
                       kind: act_q.obj_kind, ctx: ctx_i, default: '0};
            ot_ret_q <= StElemRetR;
            state_q  <= StOtReq;
          end
          StElemRetR: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_COMMAND_BUFFER)) begin
              // §5a G3b-iii: RESET drops the record/payload chains,
              // then w10/w11 unlink from the pool chain and the
              // descriptor block frees.  aux[63:32] is the descriptor
              // word address.
              cbd_q    <= ot_cpl_i.entry.aux[63:32];
              hnd_pay_q <= ot_cpl_i.handle;
              cb_poolh_q <= op_ls1_w < 0
                            ? 32'h0 : hnd_q[op_ls1_w];
              if (ot_cpl_i.entry.aux[63:32] != 32'h0) begin
                crr_q    <= '{op: APU_CMDREC_OP_RESET,
                             cbd: ot_cpl_i.entry.aux[63:32],
                             idx: '0, rec: '0, pay_n: '0,
                             flags: '0};
                cr_ret_q <= StCbFRd;
                state_q  <= StCrReq;
              end else begin
                state_q  <= StCbFRd;
              end
            end else if (act_q.obj_kind ==
                         6'(APU_VN_KIND_VK_DESCRIPTOR_SET)) begin
              // §5a G3b-iii: the set's record-store extent returns to
              // the minting pool's free list (FREE_DESCRIPTOR_SET
              // pools only).  set aux[24:0] = record word index,
              // size[31:0] = pool handle, aux[63:32] = layout handle.
              rsv_base_q <= ot_cpl_i.entry.aux[24:0];
              rsv_phnd_q <= ot_cpl_i.entry.size[31:0];
              rsv_layh_q <= {32'h0, ot_cpl_i.entry.aux[63:32]};
              hnd_pay_q  <= ot_cpl_i.handle;
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.size[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                           default: '0};
              ot_ret_q <= StDsFPl;
              state_q  <= StOtReq;
            end else begin
              // §7b: payload kinds free their ObjPay extent on retire;
              // a query pool's aux[63:32] parks its result-slot extent
              payf_q       <= is_pay_kind(act_q.obj_kind) ||
                              act_q.obj_kind ==
                              6'(APU_VN_KIND_VK_QUERY_POOL);
              // §5a: parked payload base is a 64-word chunk index
              payf_base_q  <= 32'(ot_cpl_i.entry.aux[63:48]) << 6;
              payf_words_q <= ot_cpl_i.entry.aux[47:32];
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StElemRetCpl;
              state_q  <= StOtReq;
            end
          end
          // §5a G3b-iii: command-buffer retire chain — after RESET the
          // descriptor's w10/w11 hold the pool links; unlink, then
          // FREE the block, then RETIRE the ObjTab entry
          StCbFRd: begin
            if (cbd_q == 32'h0) begin
              // never-parked descriptor: straight to the entry retire
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StElemRetCpl;
              state_q  <= StOtReq;
            end else begin
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: cbd_q + 32'(APU_CBD_PPREV),
                           default: '0};
              op_ret_q <= StCbFU;
              state_q  <= StOpReq;
            end
          end
          StCbFU: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= StCbFD;   // corrupt links: skip the unlink
            end else begin
              cb_prv_q <= op_cpl_i.rdata;
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: cbd_q + 32'(APU_CBD_PNEXT),
                           default: '0};
              op_ret_q <= StCbFF;
              state_q  <= StOpReq;
            end
          end
          StCbFF: begin
            cb_nxt_q <= op_cpl_i.status == APU_OBJPAY_OK
                        ? op_cpl_i.rdata : 32'h0;
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= StCbFD;
            end else if (cb_prv_q != 32'h0) begin
              // interior node: prev.next := next
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                           addr: cb_prv_q + 32'(APU_CBD_PNEXT),
                           wdata: op_cpl_i.rdata, default: '0};
              op_ret_q <= StCbFU2;
              state_q  <= StOpReq;
            end else begin
              // head node: pool's aux[63:32] := next
              otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI,
                           id: {32'h0, cb_poolh_q},
                           kind: 6'(APU_VN_KIND_VK_COMMAND_POOL),
                           mask: 32'hFFFF_FFFF,
                           value: op_cpl_i.rdata,
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StCbFU2;
              state_q  <= StOtReq;
            end
          end
          StCbFU2: begin
            if (cb_nxt_q != 32'h0) begin
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                           addr: cb_nxt_q + 32'(APU_CBD_PPREV),
                           wdata: cb_prv_q, default: '0};
              op_ret_q <= StCbFD;
              state_q  <= StOpReq;
            end else begin
              state_q <= StCbFD;
            end
          end
          StCbFD: begin
            opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                         addr: cbd_q, words: 32'(APU_CBD_WORDS),
                         default: '0};
            op_ret_q <= StCbFRet;
            state_q  <= StOpReq;
          end
          StCbFRet: begin
            otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                         kind: act_q.obj_kind, default: '0};
            ot_ret_q <= StElemRetCpl;
            state_q  <= StOtReq;
          end

          // ---- §5a G3b-iii: descriptor-set free (FREE pools) --------
          // rsv_base_q = set record word index, rsv_phnd_q/rsv_layh_q
          // = minting pool/layout handles — resolve the pool first
          // (gen check proves the set still belongs to it)
          StDsFPl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind !=
                    6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) ||
                ot_cpl_i.handle != rsv_phnd_q ||
                ot_cpl_i.entry.size[63:32] == 32'h0) begin
              // dead pool, or the pool has no free list (no
              // FREE_DESCRIPTOR_SET bit): plain retire, the record
              // space stays claimed
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StElemRetCpl;
              state_q  <= StOtReq;
            end else begin
              ds_pent_q <= ot_cpl_i.entry;
              fl_base_q <= 32'(ot_cpl_i.entry.size[63:48]) << 6;
              // 32B-unit offset of the set inside the record store.
              // The shift is 32-bit: a 25-bit << 2 drops the top two
              // bits of any set whose word index is >= 2^23.
              fl_off_q  <= 16'(((32'(rsv_base_q) << 2) -
                                ot_cpl_i.entry.aux[31:0]) >> 5);
              // the set's byte size is in its layout's aux[15:0]
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, rsv_layh_q[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
                           default: '0};
              ot_ret_q <= StDsFLay;
              state_q  <= StOtReq;
            end
          end
          StDsFLay: begin
            fl_len_q <= ot_cpl_i.status == APU_OBJTAB_OK
                        ? 16'(ot_cpl_i.entry.aux[15:0] >> 5) : 16'h0;
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.handle != rsv_layh_q[31:0] ||
                ot_cpl_i.entry.aux[15:0] == 16'h0) begin
              // dead layout — the extent is unknowable; plain retire
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StElemRetCpl;
              state_q  <= StOtReq;
            end else begin
              // free-list insert+coalesce — w0 = used slots first
              fl_sig_q <= 1'b1;
              fl_i_q   <= '0;
              fl_hit_q <= 8'hFF;
              opr_q    <= '{op: APU_OBJPAY_OP_READ, addr: fl_base_q,
                           default: '0};
              op_ret_q <= StFlRdNC;
              state_q  <= StOpReq;
            end
          end

          // ---- §5a G3b-iii: free-list engine -------------------------
          // Block: w0 = used slots, w1..DsFreeMax = {off,len} extents
          // (32B units, len==0 = dead slot).  fl_sig_q=0 scans first-
          // fit for fl_len_q (hit shrinks the extent in place, a
          // len==0 remainder goes dead); =1 inserts {fl_off_q,
          // fl_len_q} with in-place absorb of either neighbour.
          StFlRdNC: begin
            fl_n_q <= op_cpl_i.status == APU_OBJPAY_OK
                      ? op_cpl_i.rdata[7:0] : 8'h0;
            state_q <= StFlSc;
          end
          StFlSc: begin
            if (fl_i_q >= fl_n_q) begin
              state_q <= fl_sig_q ? StFlIns : StFlMiss;
            end else begin
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: fl_base_q + 32'd1 + 32'(fl_i_q),
                           default: '0};
              op_ret_q <= StFlScC;
              state_q  <= StOpReq;
            end
          end
          StFlScC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= fl_sig_q ? StDsFNs : StFlMiss;
            end else if (!fl_sig_q) begin
              if (fl_elen_w != 16'h0) fl_live_q <= 1'b1;
              if (fl_elen_w != 16'h0 && fl_elen_w >= fl_len_q) begin
                fl_hit_q  <= fl_i_q;
                fl_off_q  <= fl_eoff_w;
                opr_q     <= '{op: APU_OBJPAY_OP_WRITE,
                              addr: fl_base_q + 32'd1 + 32'(fl_i_q),
                              wdata: {16'(fl_eoff_w + fl_len_q),
                                      16'(fl_elen_w - fl_len_q)},
                              default: '0};
                fl_ret_q  <= StFlHit;
                state_q   <= StOpReq;
                op_ret_q  <= StFlWrC;
              end else begin
                fl_i_q  <= fl_i_q + 8'd1;
                state_q <= StFlSc;
              end
            end else begin
              if (fl_elen_w == 16'h0) begin
                if (fl_hit_q == 8'hFF) fl_hit_q <= fl_i_q;
                fl_i_q  <= fl_i_q + 8'd1;
                state_q <= StFlSc;
              end else if ({16'h0, fl_eoff_w} + {16'h0, fl_elen_w} ==
                           {16'h0, fl_off_q} ||
                           {16'h0, fl_off_q} + {16'h0, fl_len_q} ==
                           {16'h0, fl_eoff_w}) begin
                fl_off_q  <= fl_eoff_w < fl_off_q ? fl_eoff_w : fl_off_q;
                fl_len_q  <= fl_len_q + fl_elen_w;
                opr_q     <= '{op: APU_OBJPAY_OP_WRITE,
                              addr: fl_base_q + 32'd1 + 32'(fl_i_q),
                              wdata: 32'h0, default: '0};
                fl_ret_q  <= StFlSc;
                fl_i_q    <= fl_i_q + 8'd1;
                op_ret_q  <= StFlWrC;
                state_q   <= StOpReq;
              end else begin
                fl_i_q  <= fl_i_q + 8'd1;
                state_q <= StFlSc;
              end
            end
          end
          StFlWrC: state_q <= fl_ret_q;
          // insert after a coalesce scan: dead slot first, append
          // second — a saturated list leaks the extent (the space
          // becomes FRAGMENTED_POOL, never a corruption)
          StFlIns: begin
            if (fl_hit_q == 8'hFE) begin
              // extent appended — commit the new used-slot count
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                           addr: fl_base_q,
                           wdata: {24'h0, fl_n_q}, default: '0};
              fl_ret_q <= StDsFNs;
              op_ret_q <= StFlWrC;
              state_q  <= StOpReq;
            end else if (fl_hit_q != 8'hFF) begin
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                           addr: fl_base_q + 32'd1 + 32'(fl_hit_q),
                           wdata: {fl_off_q, fl_len_q}, default: '0};
              fl_ret_q <= StDsFNs;
              op_ret_q <= StFlWrC;
              state_q  <= StOpReq;
            end else if (fl_n_q < 8'(DsFreeMax)) begin
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                           addr: fl_base_q + 32'd1 + 32'(fl_n_q),
                           wdata: {fl_off_q, fl_len_q}, default: '0};
              fl_ret_q <= StFlIns;
              fl_n_q   <= fl_n_q + 8'd1;
              // mark the append done by parking the write on the
              // count word next pass
              fl_hit_q <= 8'hFE;
              op_ret_q <= StFlWrC;
              state_q  <= StOpReq;
            end else begin
              state_q <= StDsFNs;   // list full — extent dropped
            end
          end
          // nsets-- on the pool, then the set's entry retires
          StDsFNs: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI,
                         id: {32'h0, rsv_phnd_q},
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                         mask: 32'hFFFF_FFFF,
                         value: {ds_pent_q.aux[63:44] - 20'd1,
                                 ds_pent_q.aux[43:32]},
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StDsFRet;
            state_q  <= StOtReq;
          end
          StDsFRet: begin
            otr_q    <= '{op: APU_OBJTAB_OP_RETIRE, id: blob_id_q,
                         kind: act_q.obj_kind, default: '0};
            ot_ret_q <= StElemRetCpl;
            state_q  <= StOtReq;
          end
          // alloc-scan hit: the consumed extent's off becomes the set
          // base — the bump pointer is untouched (fl_bump_q)
          StFlHit: begin
            fl_bump_q  <= 1'b1;
            ds_sbase_q <= 25'((ds_pent_q.aux[31:0] +
                               (32'(fl_off_q) << 5)) >> 2);
            state_q    <= StDSetObj;
          end
          // miss: fall back to the bump space; none left although the
          // pool has free extents = VK_ERROR_FRAGMENTED_POOL — with no
          // live extent at all the store is simply exhausted and the
          // correct answer is OUT_OF_POOL_MEMORY
          StFlMiss: begin
            if (64'(ds_pent_q.aux[43:32]) * 64'd32 +
                64'(ds_sbyt_q) > 64'(ds_pent_q.size[31:0])) begin
              result_q <= fl_live_q
                          ? APU_VK_ERROR_FRAGMENTED_POOL
                          : APU_VK_ERROR_OUT_OF_POOL_MEMORY;
              ds_err_q <= 1'b1;
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              ds_sbase_q <= 25'((ds_pent_q.aux[31:0] +
                                 (ds_pent_q.aux[43:32] << 5)) >> 2);
              state_q    <= StDSetObj;
            end
          end
          StElemRetCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else if (payf_q && payf_words_q != 16'h0) begin
              payf_q <= 1'b0;
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                            addr: payf_base_q,
                            words: {16'h0, payf_words_q}, default: '0};
              op_ret_q <= StElemRetPay;
              state_q  <= StOpReq;
            end else begin
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end
          StElemRetPay: begin
            blob_i_q <= blob_i_q + 16'd1;
            state_q  <= StBlobRd;
          end

          // ---- RETIRE ----------------------------------------------------
          StRetPre: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              aux_free_q   <= ot_cpl_i.entry.aux[7:0];
              aux_fence_q  <= act_q.obj_kind ==
                              6'(APU_VN_KIND_VK_FENCE);
              aux_free_v_q <= act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_FENCE) &&
                              ot_cpl_i.entry.aux[7:0] < 8'(Fences);
              // §7b: payload kinds free their ObjPay extent on retire;
              // §5a G3b-iii: a FREE_DESCRIPTOR_SET pool's size[63:32]
              // parks its free-list block; a query pool's aux[63:32]
              // parks its result-slot extent
              payf_q       <= is_pay_kind(act_q.obj_kind) ||
                              (act_q.obj_kind ==
                               6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) &&
                               ot_cpl_i.entry.size[63:32] != 32'h0) ||
                              act_q.obj_kind ==
                              6'(APU_VN_KIND_VK_QUERY_POOL);
              // §5a: parked payload base is a 64-word chunk index
              payf_base_q  <=
                  act_q.obj_kind == 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)
                  ? 32'(ot_cpl_i.entry.size[63:48]) << 6
                  : 32'(ot_cpl_i.entry.aux[63:48]) << 6;
              payf_words_q <=
                  act_q.obj_kind == 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)
                  ? ot_cpl_i.entry.size[47:32]
                  : ot_cpl_i.entry.aux[47:32];
              if (act_q.obj_kind ==
                  6'(APU_VN_KIND_VK_DEVICE_MEMORY)) begin
                // §7b/5a-ii: hold the aperture extent for the
                // post-retire FREE
                pg_base_q  <= ot_cpl_i.entry.aux[63:32];
                pg_bytes_q <= 32'(ot_cpl_i.entry.size);
              end
              if (act_q.obj_kind ==
                  6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
                // §12.3 F5: pool's record store lives at aux[31:0]
                // (aux[63:32] is {nsets,bump}); §12.3 F5-d: retire
                // the pool's live descriptor sets first — they own
                // nothing outside the pool arena and must not hold
                // the table entry past the parent's death
                pg_base_q  <= ot_cpl_i.entry.aux[31:0];
                pg_bytes_q <= 32'(ot_cpl_i.entry.size[31:0]);
              end
              if (act_q.obj_kind ==
                  6'(APU_VN_KIND_VK_SHADER_MODULE)) begin
                // G3b-ii: lazy retire — the directory id dies now;
                // pipelines may hold ObjTab pins, in which case the
                // entry zombies until their last UNPIN (the ZDONE
                // completion frees the extent + INVALs residency).
                // ret_mh_q keeps the {gen,slot} handle for the INVAL
                // when the retire completes immediately (pins==0).
                ret_mh_q  <= ot_cpl_i.handle;
                otr_q    <= '{op: APU_OBJTAB_OP_RETIRE_LAZY,
                             id: APU_VN_ID_TAG | op_q.q[
                                 op_ret_w],
                             kind: act_q.obj_kind, default: '0};
                ot_ret_q <= StRetLazyC;
                state_q  <= StOtReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_PIPELINE)) begin
                // G3b-ii: pipelines carry no shcore refs — their
                // ObjPay block holds the stage module {handle,park}
                // pairs.  Read the first handle before retiring;
                // a graphics pipeline's second handle follows.
                ret_gp_q   <= ot_cpl_i.entry.aux[6];
                ret_payb_q <= 32'(ot_cpl_i.entry.aux[31:16]) << 6;
                // aux[7] = multi-viewport: the ObjPay block is 240 words
                // (w80..239 viewport/scissor arrays) not the 72-word
                // single-viewport layout
                ret_pw_q   <= ot_cpl_i.entry.aux[6]
                              ? (ot_cpl_i.entry.aux[7] ? 16'd240 : 16'd72)
                              : 16'd2;
                opr_q      <= '{op: APU_OBJPAY_OP_READ,
                               addr: (32'(ot_cpl_i.entry.aux[31:16])
                                      << 6) +
                                     (ot_cpl_i.entry.aux[6]
                                      ? 32'd44 : 32'd0),
                               default: '0};
                op_ret_q   <= StRetPBR;
                state_q    <= StOpReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
                // §12.3 F5-d: kill live sets first so the pool's own
                // RETIRE cannot report BUSY_CHILDREN
                otr_q    <= '{op: APU_OBJTAB_OP_RETIRE_KIDS,
                             id: {48'h0, ot_cpl_i.handle[15:0]},
                             default: '0};
                ot_ret_q <= StRetKids;
                state_q  <= StOtReq;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_COMMAND_POOL)) begin
                // §5a G3b-iii: the pool chain head is aux[63:32] —
                // DESTROY_POOL walks it (per-buffer RESET + descriptor
                // FREE, SWEEP interims carry w9 handles we can drop —
                // RETIRE_KIDS kills the entries wholesale), then the
                // buffers' ObjTab entries die so the pool's own
                // RETIRE cannot report BUSY_CHILDREN
                if (ot_cpl_i.entry.aux[63:32] != 32'h0) begin
                  ret_poolh_q <= ot_cpl_i.handle[15:0];
                  crr_q    <= '{op: APU_CMDREC_OP_DESTROY_POOL,
                               cbd: ot_cpl_i.entry.aux[63:32],
                               idx: '0, rec: '0, pay_n: '0,
                               flags: '0};
                  cr_ret_q <= StPoolDes;
                  pl_sweep_q <= 1'b1;
                  state_q  <= StCrReq;
                end else begin
                  otr_q    <= '{op: APU_OBJTAB_OP_RETIRE_KIDS,
                               id: {48'h0, ot_cpl_i.handle[15:0]},
                               default: '0};
                  ot_ret_q <= StRetKids;
                  state_q  <= StOtReq;
                end
              end else begin
                otr_q    <= '{op: APU_OBJTAB_OP_RETIRE,
                             id: APU_VN_ID_TAG | op_q.q[
                                 op_ret_w],
                             kind: act_q.obj_kind, default: '0};
                ot_ret_q <= StRetCpl;
                state_q  <= StOtReq;
              end
            end
          end
          // §12.3 F5-d: descriptor-pool retire tail — sets are dead,
          // the parent's refcnt was zeroed wholesale; now retire the
          // pool itself
          StRetKids: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE,
                           id: APU_VN_ID_TAG | op_q.q[
                               op_ret_w],
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StRetCpl;
              state_q  <= StOtReq;
            end
          end
          StRetCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              if (aux_free_v_q) begin
                // only fences still own a vnfront flop slot
                falloc_q[aux_free_q[$clog2(Fences)-1:0]] <= 1'b0;
                aux_free_v_q <= 1'b0;
              end
              if (payf_q && payf_words_q != 16'h0) begin
                payf_q <= 1'b0;
                opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                              addr: payf_base_q,
                              words: {16'h0, payf_words_q},
                              default: '0};
                op_ret_q <= StRetPgF;
                state_q  <= StOpReq;
              end else begin
                state_q <= StRetPgF;
              end
            end
          end
          // §7b/5a-ii/§12.3 F5: object-retire tail — the aperture
          // free follows any ObjPay extent free so a retired object
          // releases both (a FREE_DESCRIPTOR_SET pool owns a free-
          // list block AND its record-store pages)
          StRetPgF: begin
            if ((act_q.obj_kind ==
                 6'(APU_VN_KIND_VK_DEVICE_MEMORY) &&
                 pg_base_q != APU_MEM_UNBACKED) ||
                act_q.obj_kind ==
                6'(APU_VN_KIND_VK_DESCRIPTOR_POOL)) begin
              // vkFreeMemory/vkDestroyDescriptorPool returns its
              // aperture pages; §12.3 C: an unbacked memory frees
              // nothing
              pg_op_q    <= APU_VGPAGES_OP_FREE;
              pg_ret_q   <= StRep;
              state_q    <= StPgReq;
            end else begin
              state_q <= StRep;
            end
          end
          // §7b: BIND's memory LOOKUP — refuse memoryOffset + resource
          // size past the memory's extent (invalid usage)
          StBindMemCk: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                bind_moff_w > ot_cpl_i.entry.size ||
                ent_q.size > ot_cpl_i.entry.size - bind_moff_w) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (ot_cpl_i.entry.aux[63:32] ==
                         APU_MEM_UNBACKED) begin
              // §12.3 3d-d: a lazy type-1 memory is backed at first
              // bind — ALLOC_HI (top-down in the guest window, no
              // exclusion), publish base + DEVBACKED, then the bind.
              // FULL fails the whole call OOM; nothing is bound.
              if (|ot_cpl_i.entry.size[63:32]) begin
                result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
                state_q  <= StRep;
              end else begin
                hnd_pay_q  <= ot_cpl_i.handle;
                bnd_memh_q <= ot_cpl_i.handle;
                bnd_msz_q  <= ot_cpl_i.entry.size[31:0];
                bnd_arr_q  <= 1'b0;
                pg_op_q    <= APU_VGPAGES_OP_ALLOC_HI;
                pg_base_q  <= '0;
                pg_bytes_q <= ot_cpl_i.entry.size[31:0];
                pg_ret_q   <= StBindDev;
                state_q    <= StPgReq;
              end
            end else begin
              otr_q <= '{op: APU_OBJTAB_OP_SETBIND,
                         id: {32'h0, hnd_q[op_ls1_w]},
                         kind: op_q.qkind[op_ls1_w],
                         mem_id: {32'h0, hnd_q[op_ls2_w]},
                         offset: bind_moff_w,
                         // ent_q = the bound resource (watched
                         // above): keep its declared size as the
                         // bound extent for §7b dispatch
                         size: ent_q.size,
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StRetCpl;   // same status mapping
              state_q  <= StOtReq;
            end
          end

          // ---- 3d-b: vkBind{Buffer,Image}Memory2 staged elements ---------
          // Each pBindInfos element staged {resource(2w), memory(2w),
          // memoryOffset(2w)} — array-element handles cannot ride the
          // fixed q slots, so the front resolves each itself.
          StBind2Rd: begin
            case (b2_h_q)
              3'd0:    b2_res_q[31:0]  <= stg_word_q;
              3'd1:    b2_res_q[63:32] <= stg_word_q;
              3'd2:    b2_mem_q[31:0]  <= stg_word_q;
              3'd3:    b2_mem_q[63:32] <= stg_word_q;
              3'd4:    b2_off_q[31:0]  <= stg_word_q;
              default: b2_off_q[63:32] <= stg_word_q;
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            b2_h_q  <= b2_h_q + 3'd1;
            if (b2_h_q == 3'd5) begin
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | b2_res_q,
                           kind: op_q.cmd_type ==
                                 APU_VN_TYPE_VK_BIND_BUFFER_MEMORY_2_EXT
                                 ? 6'(APU_VN_KIND_VK_BUFFER)
                                 : 6'(APU_VN_KIND_VK_IMAGE),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StBind2ResC;
              state_q  <= StOtReq;
            end else begin
              stg_ret_q <= StBind2Rd;
              state_q   <= StStgRd;
            end
          end
          StBind2ResC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              b2_rid_q <= ot_cpl_i.handle;
              b2_rsz_q <= ot_cpl_i.entry.size;
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | b2_mem_q,
                           kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StBind2MemC;
              state_q  <= StOtReq;
            end
          end
          StBind2MemC: begin
            // same subtractive extent check as the single-bind path
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                b2_off_q > ot_cpl_i.entry.size ||
                b2_rsz_q > ot_cpl_i.entry.size - b2_off_q) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (ot_cpl_i.entry.aux[63:32] ==
                         APU_MEM_UNBACKED) begin
              // §12.3 3d-d: same bind-time backing as the single path;
              // a FULL fails the whole Bind*2 call before any SETBIND
              // of this element commits
              if (|ot_cpl_i.entry.size[63:32]) begin
                result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
                state_q  <= StRep;
              end else begin
                hnd_pay_q  <= ot_cpl_i.handle;
                bnd_memh_q <= ot_cpl_i.handle;
                bnd_msz_q  <= ot_cpl_i.entry.size[31:0];
                bnd_arr_q  <= 1'b1;
                pg_op_q    <= APU_VGPAGES_OP_ALLOC_HI;
                pg_base_q  <= '0;
                pg_bytes_q <= ot_cpl_i.entry.size[31:0];
                pg_ret_q   <= StBindDev;
                state_q    <= StPgReq;
              end
            end else begin
              otr_q <= '{op: APU_OBJTAB_OP_SETBIND,
                         id: {32'h0, b2_rid_q},
                         kind: op_q.cmd_type ==
                               APU_VN_TYPE_VK_BIND_BUFFER_MEMORY_2_EXT
                               ? 6'(APU_VN_KIND_VK_BUFFER)
                               : 6'(APU_VN_KIND_VK_IMAGE),
                         mem_id: {32'h0, ot_cpl_i.handle},
                         offset: b2_off_q,
                         // the resource's declared size is the bound
                         // extent for §7b dispatch
                         size: b2_rsz_q,
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StBind2SetC;
              state_q  <= StOtReq;
            end
          end
          StBind2Set: begin
            // §12.3 3d-d: SETBIND after the DEVBACKED publish — the
            // memory handle was captured before the allocator detour
            otr_q <= '{op: APU_OBJTAB_OP_SETBIND,
                       id: {32'h0, b2_rid_q},
                       kind: op_q.cmd_type ==
                             APU_VN_TYPE_VK_BIND_BUFFER_MEMORY_2_EXT
                             ? 6'(APU_VN_KIND_VK_BUFFER)
                             : 6'(APU_VN_KIND_VK_IMAGE),
                       mem_id: {32'h0, bnd_memh_q},
                       offset: b2_off_q,
                       size: b2_rsz_q,
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StBind2SetC;
            state_q  <= StOtReq;
          end

          // ---- §12.3 3d-d: bind-time device backing publish ---------
          // ALLOC_HI landed a device-chosen extent (pg_res_q): publish
          // {base,DEVBACKED} atomically — a ctrl-queue MAP_BLOB can
          // land between this bind's LOOKUP and the publish (the two
          // queues are unordered); the CAS loses to a base the map
          // already installed and the bind proceeds with it.
          StBindDev: begin
            if (!pg_ok_q) begin
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else begin
              otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI_CAS,
                           id: {32'h0, bnd_memh_q},
                           kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                           offset: {32'h0, APU_MEM_UNBACKED},
                           value: pg_res_q,
                           mask: 32'(APU_MEM_DEVBACKED),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StBindDevCas;
              state_q  <= StOtReq;
            end
          end
          StBindDevCas: begin
            if (ot_cpl_i.status == APU_OBJTAB_CONFLICT) begin
              // the map's kernel offset won: release the extent we
              // allocated — the memory stays where the kernel put it
              pg_op_q    <= APU_VGPAGES_OP_FREE;
              pg_base_q  <= pg_res_q;
              pg_bytes_q <= bnd_msz_q;
              pg_ret_q   <= bnd_arr_q ? StBind2Set : StBindSet;
              state_q    <= StPgReq;
            end else if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              state_q <= bnd_arr_q ? StBind2Set : StBindSet;
            end
          end
          StBindSet: begin
            otr_q <= '{op: APU_OBJTAB_OP_SETBIND,
                       id: {32'h0, hnd_q[op_ls1_w]},
                       kind: op_q.qkind[op_ls1_w],
                       mem_id: {32'h0, hnd_q[op_ls2_w]},
                       offset: bind_moff_w,
                       size: ent_q.size,
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StRetCpl;
            state_q  <= StOtReq;
          end
          StBind2SetC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (b2_i_q + 16'd1 >= op_q.imm[0][15:0]) begin
              state_q <= StRep;
            end else begin
              b2_i_q    <= b2_i_q + 16'd1;
              b2_h_q    <= '0;
              stg_ret_q <= StBind2Rd;
              state_q   <= StStgRd;
            end
          end

          // ---- CB_BEGIN/END/RESET + RECORD dispatch ----------------------
          StCbGo: begin
            if (act_q.act_class == APU_VN_ACT_CB_BEGIN) begin
              if ((ent_q.state &
                   (APU_CB_RECORDING | APU_CB_INVALID)) != 0) begin
                result_q <= APU_VK_ERROR_UNKNOWN;
                state_q  <= StRep;
              end else if ((ent_q.state & APU_CB_PENDING) != 0 &&
                           pushed_q != ex_done_seq_i) begin
                // §6.1: a re-begin raced its owner submission — the
                // fence's feedback slot can wake the guest before
                // cmdexec's EXECUTABLE restore lands; wait out the
                // drain, then the stale PENDING mark is superseded by
                // the implicit reset this begin performs
                pw_ret_q <= StCbGo;
                state_q  <= StCbPendW;
              end else begin
                // implicit reset: an EXECUTABLE (or drained-PENDING)
                // buffer rewinds here — cmdrec BEGIN clears the
                // stream's count/payload-top/seal itself.  §5a
                // G3b-iii: aux[63:32] is the descriptor word address;
                // req.flags carries VkCommandBufferUsageFlags mapped
                // onto {rp_cont(bit5), simult(bit4), one_time(bit3)}
                crr_q    <= '{op: APU_CMDREC_OP_BEGIN,
                              cbd: ent_q.aux[63:32], idx: '0,
                              rec: '0, pay_n: '0,
                              flags: {26'h0, op_q.imm[0][1],
                                      op_q.imm[0][2], op_q.imm[0][0],
                                      3'b0}};
                cr_ret_q <= StCbCrCpl;
                state_q  <= StCrReq;
              end
            end else if (act_q.act_class == APU_VN_ACT_CB_END) begin
              if ((ent_q.state & APU_CB_RECORDING) == 0) begin
                result_q <= APU_VK_ERROR_UNKNOWN;
                state_q  <= StRep;
              end else begin
                crr_q    <= '{op: APU_CMDREC_OP_END,
                              cbd: ent_q.aux[63:32], idx: '0,
                              rec: '0, pay_n: '0, flags: '0};
                cr_ret_q <= StCbCrCpl;
                state_q  <= StCrReq;
              end
            end else if (act_q.act_class == APU_VN_ACT_CB_RESET) begin
              if ((ent_q.state & APU_CB_PENDING) != 0 &&
                  pushed_q != ex_done_seq_i) begin
                // a reset on an in-flight buffer would wipe its
                // stream under the executor — drain first
                pw_ret_q <= StCbGo;
                state_q  <= StCbPendW;
              end else begin
                crr_q    <= '{op: APU_CMDREC_OP_RESET,
                              cbd: ent_q.aux[63:32], idx: '0,
                              rec: '0, pay_n: '0, flags: '0};
                cr_ret_q <= StCbCrCpl;
                state_q  <= StCrReq;
              end
            end else begin
              // RECORD: requires RECORDING, not PENDING/INVALID
              // pragma translate_off
              if ($test$plusargs("VNREC"))
                $display("VNREC ct=%0d ent_st=%08x ent_aux=%08x hnd=%08x act_cq=%0d",
                         op_q.cmd_type, ent_q.state, ent_q.aux,
                         hnd_q[int'(act_q.cmdbuf_qslot)],
                         act_q.cmdbuf_qslot);
              // pragma translate_on
              if ((ent_q.state & APU_CB_RECORDING) == 0 ||
                  (ent_q.state & (APU_CB_INVALID | APU_CB_PENDING)) != 0 ||
                  (rec_push && op_q.imm[2] > 32'd256) ||
                  // G1c: maxVertexInputBindings = 16; a call whose
                  // [firstBinding, firstBinding+bindingCount) range
                  // exceeds the 16-slot binding table cannot be
                  // recorded into the arena stream
                  (rec_vb && {1'b0, op_q.imm[0]} + {1'b0, op_q.imm[1]} > 33'd16)) begin
                // §7b: pValues over 256 B joins the INVALID path
                result_q <= APU_VK_ERROR_UNKNOWN;
                otr_q    <= '{op: APU_OBJTAB_OP_SETSTATE,
                              id: {32'h0,
                                   hnd_q[int'(act_q.cmdbuf_qslot)]},
                              kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                              mask: APU_CB_STATE_MASK,
                              value: APU_CB_INVALID, default: '0};
                ot_ret_q <= StRep;
                state_q  <= StOtReq;
              end else begin
                rec_q <= '{ctype: op_q.cmd_type, flags: op_q.cmd_flags,
                           handle: '0, kind: '0,
                           imm: {op_q.imm[7], op_q.imm[6], op_q.imm[5],
                                 op_q.imm[4], op_q.imm[3], op_q.imm[2],
                                 op_q.imm[1], op_q.imm[0]},
                           spare: '0};
                if (op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_EXT ||
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_EXT ||
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_DISPATCH_INDIRECT_EXT ||
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT ||
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT) begin
                  // §5a G3b-iii: the indirect operand's byte offset
                  // is the command's only u64 top-level arg — the
                  // decode lands it in q[2]; the record carries it in
                  // imm[2:3] for the executor's aperture fetch
                  rec_q.imm[2] <= op_q.q[2][31:0];
                  rec_q.imm[3] <= op_q.q[2][63:32];
                  // Vulkan 1.2 drawIndirectCount: countBufferOffset is
                  // the second u64 arg (q[4]) — carried in imm[4:5] so
                  // the executor can read the draw count
                  if (op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_DRAW_INDIRECT_COUNT_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_DRAW_INDEXED_INDIRECT_COUNT_EXT) begin
                    rec_q.imm[4] <= op_q.q[4][31:0];
                    rec_q.imm[5] <= op_q.q[4][63:32];
                  end
                end
                // §7b/§12.3 F5: payload-arena word counts per record —
                // BindDS emits {set handle, ndyn} pairs (2×sets)
                // ahead of the verbatim dynamic-offset words
                pay_bind_q <= op_q.cmd_type ==
                              APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT;
                // G1c: BindVB streams nbind resolved buffer handles
                // then the verbatim u64 offset words
                pay_vb_q   <= rec_vb;
                // §5a G3b-iii: ExecuteCommands/WaitEvents stream the
                // staged u64 id lists re-resolved to {gen,slot}
                // handles — one word per element
                pay_hres_q  <= op_q.cmd_type ==
                               APU_VN_TYPE_VK_CMD_EXECUTE_COMMANDS_EXT ||
                               op_q.cmd_type ==
                               APU_VN_TYPE_VK_CMD_WAIT_EVENTS_EXT;
                pay_hkind_q <= op_q.cmd_type ==
                               APU_VN_TYPE_VK_CMD_EXECUTE_COMMANDS_EXT
                               ? 6'(APU_VN_KIND_VK_COMMAND_BUFFER)
                               : 6'(APU_VN_KIND_VK_EVENT);
                pay_nset_q <= 16'(rec_vb ? op_q.imm[1] : op_q.imm[2]);
                pay_pbnd_q <=
                    16'(op_q.imm[2] > 32'd4 - op_q.imm[1]
                        ? 32'd4 - op_q.imm[1] : op_q.imm[2]) << 1;
                pay_send_n_q <=
                    op_q.cmd_type ==
                    APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT
                    ? 16'(2*(op_q.imm[2] > 32'd4 - op_q.imm[1]
                             ? 32'd4 - op_q.imm[1] : op_q.imm[2])
                          + (op_q.imm[3] > 32'd64
                             ? 32'd64 : op_q.imm[3]))
                    : rec_vb
                      // resolved handle word + u64 offset per binding
                    ? 16'(op_q.imm[1] * 32'd3)
                    : op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_EXECUTE_COMMANDS_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_WAIT_EVENTS_EXT
                      // §5a G3b-iii: one resolved handle word per
                      // listed element (imm[0] = the element count)
                    ? 16'(op_q.imm[0])
                    : rec_push ||
                      // §12.3 C/5a+5b: Xfer operand payloads (copy
                      // regions, fill/update headers, update data,
                      // image region/range words — VkImageBlit 20w/
                      // region, depth-stencil clear 5w pRanges) stream
                      // verbatim like push constants; the shared
                      // predicate covers the promoted *2 ctypes too
                      apu_cmdexec_is_xfer(op_q.cmd_type) ||
                      // G1c: dynamic-state + render-pass keeps stream
                      // verbatim (viewport 6w/vp, scissor 4w/sc,
                      // BeginRP 9+4w/clearval; BindIndexBuffer's u64
                      // offset is 2 kept words)
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_SET_VIEWPORT_EXT ||
                      op_q.cmd_type == APU_VN_TYPE_VK_CMD_SET_VIEWPORT_WITH_COUNT_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_SET_SCISSOR_EXT ||
                      op_q.cmd_type == APU_VN_TYPE_VK_CMD_SET_SCISSOR_WITH_COUNT_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_2_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_EXT ||
                      op_q.cmd_type == APU_VN_TYPE_VK_CMD_BIND_INDEX_BUFFER_2_EXT ||
                      // G2a: the four float blendConstants words
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_SET_BLEND_CONSTANTS_EXT ||
                      // §23 D-PUSH: the nested VkWriteDescriptorSet
                      // stream (per-write header + union words) rides
                      // the payload chain verbatim like push constants
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_EXT ||
                      op_q.cmd_type ==
                      APU_VN_TYPE_VK_CMD_PUSH_DESCRIPTOR_SET_2_EXT
                      ? 16'(op_q.pay_words) : 16'h0;
                res_i_q <= '0;
                rhi_q   <= '0;
                state_q <= StRecFill;
              end
            end
          end
          StCbCrCpl: begin
            if (cr_cpl_i.status != APU_CMDREC_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              otr_q <= '{op: APU_OBJTAB_OP_SETSTATE,
                         id: {32'h0, hnd_q[int'(act_q.cmdbuf_qslot)]},
                         kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                         mask: APU_CB_STATE_MASK,
                         value: act_q.act_class == APU_VN_ACT_CB_BEGIN
                                ? APU_CB_RECORDING
                                : act_q.act_class == APU_VN_ACT_CB_END
                                  ? APU_CB_EXECUTABLE : 32'h0,
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StCbSetCpl;
              state_q  <= StOtReq;
            end
          end
          StCbSetCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK)
              result_q <= APU_VK_ERROR_UNKNOWN;
            state_q <= StRep;
          end
          // a PENDING buffer's owner submission is still in flight —
          // hold until the executor drains, then resume at pw_ret_q
          StCbPendW:
            if (pushed_q == ex_done_seq_i) state_q <= pw_ret_q;

          // ---- RECORD: fill handle slots, then append -------------------
          StRecFill: begin
            if (rhi_q == 4'd4 || res_i_q == 4'd8) begin
              if ((op_q.cmd_type ==
                   APU_VN_TYPE_VK_CMD_BIND_DESCRIPTOR_SETS_EXT ||
                   rec_vb) &&
                  op_q.blob[0].words >= 17'd2 && rhi_q < 4'd4) begin
                blob_sel_q  <= 1'b0;
                blob_i_q    <= '0;
                blob_n_q    <= 16'd1;
                blob_ret_q  <= StElemRec;
                blob_done_q <= StRep;
                state_q     <= StBlobRd;
              end else if (op_q.cmd_type ==
                           APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_EXT ||
                           op_q.cmd_type ==
                           APU_VN_TYPE_VK_CMD_BEGIN_RENDER_PASS_2_EXT) begin
                // G1c: the staged keeps lead with {renderPass id,
                // framebuffer id} — both resolve into record
                // handles[0..1] so the executor re-checks them at
                // submit like every other operand
                brp_i_q   <= 1'b0;
                stg_i_q   <= '0;
                stg_ret_q <= StBrpIdLo;
                state_q   <= StStgRd;
              end else begin
                state_q <= StRecApp;
              end
            end else if (res_i_q == 4'(act_q.cmdbuf_qslot) ||
                         !need_res(op_q, res_i_q)) begin
              res_i_q <= res_i_q + 4'd1;
            end else begin
              rec_q.handle[rhi_q[1:0]] <= hnd_q[res_i_q[2:0]];
              rec_q.kind[rhi_q[1:0]]   <= {2'b0, op_q.qkind[res_i_q[2:0]]};
              rhi_q   <= rhi_q + 4'd1;
              res_i_q <= res_i_q + 4'd1;
            end
          end
          StAppendCpl: begin
            if (cr_cpl_i.status != APU_CMDREC_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              // §7b: a failed append (arena FULL, payload PAY_FULL)
              // leaves the command buffer INVALID
              otr_q    <= '{op: APU_OBJTAB_OP_SETSTATE,
                            id: {32'h0,
                                 hnd_q[int'(act_q.cmdbuf_qslot)]},
                            kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                            mask: APU_CB_STATE_MASK,
                            value: APU_CB_INVALID, default: '0};
              ot_ret_q <= StRep;
              state_q  <= StOtReq;
            end else begin
              state_q <= StRep;
            end
          end

          // ---- §7b: ObjPay ALLOC completion ---------------------------------
          StPayAlcCpl: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else begin
              op_base_q <= op_cpl_i.base;
              if (act_q.obj_kind == 6'(APU_VN_KIND_VK_PIPELINE)) begin
                // pipeline payload: copy now, attach at first element
                pay_i_q    <= '0;
                pay_done_q <= StBlobRd;
                state_q    <= StPayLoop;
              end else if (act_q.obj_kind ==
                           6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT)) begin
                // §12.3 F5: header {pad,nbind}, then binding rows are
                // built from the staged {bind,type,cnt,flags} words
                opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                              addr: op_cpl_i.base,
                              wdata: {dsl_hasimm_q, 15'h0, 16'(op_q.imm[1])},
                              default: '0};
                op_ret_q <= StDslHdrC;
                state_q  <= StOpReq;
              end else begin
                // PL: ObjTab.ALLOC next, copy in StAllocCpl
                state_q <= StAllocGo;
              end
            end
          end

          // ---- §7b: staging -> ObjPay copy ----------------------------------
          StPayLoop: begin
            if (pay_i_q >= op_words_q) begin
              state_q <= pay_done_q;
            end else if (pay_i_q < {14'h0, prepend_n_q}) begin
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                            addr: op_base_q + 32'(pay_i_q),
                            wdata: prepend_w_q[pay_i_q[0]],
                            default: '0};
              op_ret_q <= StPayNext;
              state_q  <= StOpReq;
            end else begin
              stg_i_q   <= StgBits'(pay_i_q - {14'h0, prepend_n_q});
              stg_ret_q <= StPayWr;
              state_q   <= StStgRd;
            end
          end
          StPayWr: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                          addr: op_base_q + 32'(pay_i_q),
                          wdata: stg_word_q, default: '0};
            op_ret_q <= StPayNext;
            state_q  <= StOpReq;
          end
          StPayNext: begin
            pay_i_q <= pay_i_q + 16'd1;
            state_q <= StPayLoop;
          end

          // ---- §7b: SETAUXHI {base,words} ------------------------------------
          StAuxSet: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI,
                         id: {32'h0, hnd_pay_q},
                         kind: act_q.obj_kind,
                         mask: 32'hFFFF_FFFF,
                         value: auxhi_val_q,
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StAuxHiCpl;
            state_q  <= StOtReq;
          end
          StAuxHiCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              state_q <= auxhi_ret_q;
            end
          end

          // ---- §12.3 F5: generic aux-lo / state writers ----------------
          // SETAUX (aux[31:0]) on hnd_pay_q, then auxlo_ret_q
          StAuxLo: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETAUX,
                         id: {32'h0, hnd_pay_q},
                         kind: act_q.obj_kind,
                         mask: auxlo_mask_q, value: auxlo_val_q,
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StAuxLoCpl;
            state_q  <= StOtReq;
          end
          StAuxLoCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              state_q <= auxlo_ret_q;
            end
          end
          // SETSTATE on hnd_pay_q, then stv_ret_q
          StStSet: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETSTATE,
                         id: {32'h0, hnd_pay_q},
                         kind: act_q.obj_kind,
                         mask: stv_mask_q, value: stv_val_q,
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StStSetCpl;
            state_q  <= StOtReq;
          end
          StStSetCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              state_q <= stv_ret_q;
            end
          end

          // ---- §12.3 F5: descriptor-record aperture port -----------------
          // ap_*_q holds the request; one accepted request = one done
          StApReq: if (ap_ready_i) begin
            // DBG: aperture accesses into the unmodelled guest gap
            if (ap_addr_q >= 32'h0020_0000 && ap_addr_q < 32'h0400_0000)
              $display("APGAP we=%0d addr=%08x ret=%0d sbase=%x sbyt=%0d di_i=%0d di_n=%0d rsv=%x updr=%x",
                       ap_we_q, ap_addr_q, ap_ret_q, ds_sbase_q, ds_sbyt_q,
                       di_i_q, di_n_q, rsv_base_q, upd_rec_q);
            state_q <= StApCpl;
          end
          StApCpl: if (ap_done_i) begin
            ap_rd_q <= ap_rdata_i;
            state_q <= ap_ret_q;
          end

          // ---- §12.3 F5: vkCreateDescriptorPool ----------------------------
          // Σ pPoolSizes[i].descriptorCount (staged {type,count} pairs,
          // count rides the odd word) -> dsum_q records -> vgpages
          StDPoolSum: begin
            if (32'(ds_i_q) >= op_q.imm[2]) begin
              // sum complete: hand the byte count to vgpages; the
              // record store is device-internal so it comes from the
              // private arena — the guest kernel's shm drm_mm can
              // never collide with it at MAP_BLOB
              pg_op_q    <= APU_VGPAGES_OP_ALLOC_PRIV;
              pg_base_q  <= '0;
              pg_bytes_q <= ds_pool_bytes_w > 64'hFFFF_FFFF
                            ? 32'hFFFF_FFFF : 32'(ds_pool_bytes_w);
              pg_ret_q   <= StDPoolPgC;
              state_q    <= StPgReq;
            end else begin
              stg_i_q   <= StgBits'({16'h0, ds_i_q} << 1) + 10'd1;
              stg_ret_q <= StDPoolSumC;
              state_q   <= StStgRd;
            end
          end
          StDPoolSumC: begin
            dsum_q  <= dsum_q + 64'(stg_word_q);
            ds_i_q  <= ds_i_q + 16'd1;
            state_q <= StDPoolSum;
          end
          // vgpages completion rides pg_ok_q/pg_res_q; StAllocGo's
          // pool branch refuses on !pg_ok_q.  §5a G3b-iii: a
          // FREE_DESCRIPTOR_SET pool also claims its ObjPay free-list
          // block (w0 count + DsFreeMax {off,len} extents) before the
          // ObjTab ALLOC so size[63:32] can park it
          StDPoolPgC: begin
            fl_base_q <= '0;
            if (pg_ok_q && op_q.imm[0][0]) begin
              opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                           words: 32'(DsFreeMax + 1), default: '0};
              op_ret_q <= StDPoolFlC;
              state_q  <= StOpReq;
            end else begin
              state_q <= StAllocGo;
            end
          end
          StDPoolFlC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              // no room for the free list — release the pages and
              // fail the create
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              pg_op_q  <= APU_VGPAGES_OP_FREE;
              pg_ret_q <= StRep;
              state_q  <= StPgReq;
            end else begin
              fl_base_q <= op_cpl_i.base;
              state_q   <= StAllocGo;
            end
          end
          // after the object exists: aux[31:0]=page base was written
          // via StAuxLo; auxhi={nsets,bump}=0, then
          // state={maxSets,epoch=0}
          StDPoolAuxH: begin
            auxhi_val_q <= '0;
            auxhi_ret_q <= StDPoolAuxS;
            state_q     <= StAuxSet;
          end
          StDPoolAuxS: begin
            stv_val_q  <= {16'(op_q.imm[1]), 16'h0};
            stv_mask_q <= 32'hFFFF_FFFF;
            // §5a G3b-iii: a FREE pool's list starts empty — w0 = 0
            // before the create completes
            stv_ret_q  <= fl_base_q != 32'h0 ? StDPoolRsF : StRep;
            state_q    <= StStSet;
          end
          // shared flist-count clear (create init + pool reset)
          StDPoolRsF: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE, addr: fl_base_q,
                         wdata: 32'h0, default: '0};
            op_ret_q <= StRep;
            state_q  <= StOpReq;
          end

          // ---- §12.3 F5: vkResetDescriptorPool ----------------------------
          // RETIRE_KIDS kills every set minted from the pool
          // (per-frame-reset leak fix; epoch++ stays as defence in
          // depth), then {nsets,bump} -> 0 reclaims the record store
          StDPoolRs: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              ds_pent_q <= ot_cpl_i.entry;
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE_KIDS,
                           id: {48'h0, ot_cpl_i.handle[15:0]},
                           default: '0};
              ot_ret_q <= StDPoolRsK;
              state_q  <= StOtReq;
            end
          end
          // children dead -> bump the epoch (defence in depth) then
          // {nsets,bump} -> 0 via the auxhi write
          StDPoolRsK: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              hnd_pay_q   <= hnd_q[op_ls1_w];
              stv_val_q   <= {ds_pent_q.state[31:16],
                              ds_pent_q.state[15:0] + 16'd1};
              stv_mask_q  <= 32'hFFFF_FFFF;
              stv_ret_q   <= StDPoolRsHi;
              state_q     <= StStSet;
            end
          end
          StDPoolRsHi: begin
            auxhi_val_q <= '0;
            // §5a G3b-iii: a FREE pool's free list empties too — the
            // block survives (it is part of the pool object)
            fl_base_q   <= 32'(ds_pent_q.size[63:48]) << 6;
            auxhi_ret_q <= ds_pent_q.size[63:32] != 32'h0
                           ? StDPoolRsF : StRep;
            state_q     <= StAuxSet;
          end
          // §5a G3b-iii: free-list block freed on a failed create —
          // the record-store pages follow
          StDPoolFlF: begin
            pg_op_q  <= APU_VGPAGES_OP_FREE;
            pg_ret_q <= StRep;
            state_q  <= StPgReq;
          end

          // ---- §12.3 F5: vkCreateDescriptorSetLayout row build -----------
          // StPayAlcCpl already wrote {pad,nbind}; walk the staged
          // five-word binding headers plus sampler arrays; emit two-word
          // apu_sh_bindrow_t-compatible rows at op_base+1+2j
          StDslHdrC: begin
            // Empty layouts must not inherit the preceding layout's extent,
            // dynamic count or compatibility hash.
            dsl_off_q <= '0;
            dsl_dn_q <= '0;
            dsl_recs_q <= '0;
            dsl_hash_q <= 32'h811C_9DC5;
            // DI-H2: reset the variable-binding capture for every DSL
            // create — including the empty-layout fast path that skips
            // the StDsl* scan — so a stale flag can never leak into
            // entry.size.
            dsl_varm_q   <= '0;
            dsl_fi_q     <= '0;
            dsl_fcnt_q   <= '0;
            dsl_vb_v_q   <= 1'b0;
            dsl_vb_num_q <= '0;
            dsl_vb_max_q <= '0;
            dsl_vb_dyn_q <= 1'b0;
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else if (op_q.imm[1] == 32'h0) begin
              state_q <= StAllocGo;
            end else begin
              // D-BIND: the set's arena slice opens with its binding
              // directory — ceil(nbind/4) 32-byte words of packed
              // bindrows — so every record off32 starts that far in.
              // dsl_off_q doubles as the slice-word high-water mark for
              // the emit bound and the set_bytes aux below.
              dsl_off_q    <= 20'((32'(op_q.imm[1]) + 32'd3) >> 2);
              dsl_i_q      <= '0;
              dsl_scan_q   <= '0;
              dsl_last_q   <= '0;
              dsl_pick_v_q <= 1'b0;
              dsl_h_q      <= '0;
              stg_i_q      <= '0;
              // DI-H2: binding-record base = 0 with no flags prefix; the
              // prefix path overwrites this with 1+bindingCount in
              // StDslVfC once the flag array is consumed.
              dsl_bbase_q  <= '0;
              if (dsl_bf_w) begin
                stg_ret_q <= StDslVfCntC;
              end else begin
                stg_ret_q <= StDslRd;
              end
              state_q      <= StStgRd;
            end
          end
          StDslRd: begin
            case (dsl_h_q)
              3'd0: dsl_b_q <= stg_word_q[15:0];
              3'd1: dsl_t_q <= stg_word_q[7:0];
              3'd2: dsl_c_q <= stg_word_q[15:0];
              3'd4: dsl_acnt_q <= stg_word_q[15:0];
              default: ;                    // stageFlags: unused
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            if (dsl_h_q != 3'd4) begin
              dsl_h_q   <= dsl_h_q + 3'd1;
              stg_ret_q <= StDslRd;
              state_q   <= StStgRd;
            end else begin
              stg_i_q <= stg_i_q + 1'b1 + StgBits'(stg_word_q << 1);
              state_q <= StDslPick;
            end
          end
          StDslPick: begin
            // pBindings order is arbitrary. Emit rows in binding-number
            // order so dynbase and the content hash have canonical meaning.
            // DI-H2: dsl_scan_q is this binding's pBindings[] index; a set
            // pBindingFlags[i] VARIABLE bit marks the variable binding
            // (VUID-03004 makes it the highest-numbered = last emitted).
            if (dsl_scan_q < 16'(APU_DESC_BND) &&
                dsl_varm_q[dsl_scan_q[$clog2(APU_DESC_BND)-1:0]]) begin
              dsl_vb_v_q   <= 1'b1;
              dsl_vb_num_q <= dsl_b_q;
              dsl_vb_max_q <= dsl_c_q;
              dsl_vb_dyn_q <= (dsl_t_q == 8'd8 || dsl_t_q == 8'd9);
            end
            if ((dsl_i_q == 16'h0 || dsl_b_q > dsl_last_q) &&
                (!dsl_pick_v_q || dsl_b_q < dsl_pick_b_q)) begin
              dsl_pick_v_q <= 1'b1;
              dsl_pick_b_q <= dsl_b_q;
              dsl_pick_t_q <= dsl_t_q;
              dsl_pick_c_q <= dsl_c_q;
              dsl_pick_imm_q <= dsl_acnt_q != 16'h0;
              dsl_pick_smp_q <= stg_i_q - StgBits'({dsl_acnt_q, 1'b0});
            end
            if (dsl_scan_q + 16'd1 >= 16'(op_q.imm[1])) begin
              state_q <= StDslEmit;
            end else begin
              dsl_scan_q <= dsl_scan_q + 16'd1;
              dsl_h_q    <= '0;
              stg_ret_q  <= StDslRd;
              state_q    <= StStgRd;
            end
            if (dsl_acnt_q != 16'h0 &&
                (dsl_acnt_q != dsl_c_q ||
                 (dsl_t_q != 8'd0 && dsl_t_q != 8'd1)))
              state_q <= StDslFail;
          end
          // DI-H2: consume the BindingFlagsCreateInfo pay prefix
          // {bindingCount, pBindingFlags[]} before the binding records.
          // StDslVfCntC sees the struct's own bindingCount (the flag-array
          // length, self-delimiting); StDslVfC folds each flag's
          // VARIABLE_DESCRIPTOR_COUNT_BIT into dsl_varm_q by array index.
          StDslVfCntC: begin
            dsl_fcnt_q <= stg_word_q[15:0];
            if (stg_word_q[15:0] == 16'h0) begin
              // no flags: binding records start at pay[1]
              dsl_bbase_q <= StgBits'(1);
              stg_i_q   <= StgBits'(1);
              stg_ret_q <= StDslRd;
            end else begin
              stg_i_q   <= StgBits'(1);
              stg_ret_q <= StDslVfC;
            end
            state_q <= StStgRd;
          end
          StDslVfC: begin
            // stg_word_q = pBindingFlags[dsl_fi_q], stg_i_q = 1+fi
            if (stg_word_q[3] && dsl_fi_q < 16'(APU_DESC_BND))
              dsl_varm_q[dsl_fi_q[$clog2(APU_DESC_BND)-1:0]] <= 1'b1;
            dsl_fi_q <= dsl_fi_q + 16'd1;
            stg_i_q  <= stg_i_q + 1'b1;
            if (dsl_fi_q + 16'd1 >= dsl_fcnt_q) begin
              // all flags consumed; stg_i_q = 1+fcnt = first binding.
              // Park that as the re-scan base so later emit passes skip
              // the prefix instead of re-reading it as a binding record.
              dsl_bbase_q <= stg_i_q + 1'b1;
              stg_ret_q <= StDslRd;
            end else begin
              stg_ret_q <= StDslVfC;
            end
            state_q <= StStgRd;
          end
          // DI-H2: size the ObjPay extent once the flags-prefix length is
          // known.  pay_words counts the {bindingCount,pBindingFlags[]}
          // prefix, which never reaches ObjPay — subtract it so both the
          // immutable-sampler detect and the extent match the binding
          // records alone.  stg_word_q is pay[0]=struct bindingCount on
          // the dsl_bf_w path; the no-prefix entry leaves it unused.
          StDslFszC: begin
            automatic logic [15:0]  fc   = dsl_bf_w ? stg_word_q[15:0]
                                                  : 16'h0;
            automatic logic [31:0]  epay = 32'(op_q.pay_words) -
                                            (dsl_bf_w ? 32'(fc) + 32'd1
                                                     : 32'd0);
            automatic logic        hasimm = epay > 32'(5*op_q.imm[1]);
            dsl_fcnt_q   <= fc;
            dsl_hasimm_q <= hasimm;
            op_words_q   <= hasimm
                ? 16'd1 + 16'(epay) - 2*16'(op_q.imm[1])
                : 16'd1 + 2*16'(op_q.imm[1]);
            opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                          words: hasimm
                              ? 32'd1 + epay - 2*32'(op_q.imm[1])
                              : 32'd1 + 2*32'(op_q.imm[1]),
                          default: '0};
            op_ret_q <= StPayAlcCpl;
            state_q  <= StOpReq;
          end
          StDslEmit: begin
            // Limits apply in emitted order. No next distinct binding
            // also refuses malformed duplicate-binding layouts.
            if (dsl_emit_bad_w) begin
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: op_base_q,
                           words: {16'h0, op_words_q},
                           default: '0};
              op_ret_q <= StRep;
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StOpReq;
            end else begin
              dsl_b_q <= dsl_pick_b_q;
              dsl_t_q <= dsl_pick_t_q;
              dsl_c_q <= dsl_pick_c_q;
              dsl_imm_q <= dsl_pick_imm_q;
              dsl_k_q <= 1'b0;
              state_q <= dsl_hasimm_q ? StDslPtr : StDslWr;
            end
          end
          StDslPtr: begin
            opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                       addr: op_base_q + 32'd1 + 2*op_q.imm[1] + 32'(dsl_i_q),
                       wdata: dsl_imm_q ? {16'h0, dsl_next_q} : 32'h0,
                       default: '0};
            op_ret_q <= StDslPtrC;
            state_q <= StOpReq;
          end
          StDslPtrC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) state_q <= StDslFail;
            else if (!dsl_imm_q) state_q <= StDslWr;
            else begin
              dsl_smp_i_q <= '0;
              stg_i_q <= dsl_pick_smp_q;
              stg_ret_q <= StDslSamLo;
              state_q <= StStgRd;
            end
          end
          StDslSamLo: begin
            dsl_smp_lo_q <= stg_word_q;
            stg_i_q <= stg_i_q + 1'b1;
            stg_ret_q <= StDslSamHi;
            state_q <= StStgRd;
          end
          StDslSamHi: begin
            otr_q <= '{op: APU_OBJTAB_OP_LOOKUP,
                       id: APU_VN_ID_TAG | {stg_word_q, dsl_smp_lo_q},
                       kind: 6'(APU_VN_KIND_VK_SAMPLER), ctx: ctx_i,
                       default: '0};
            ot_ret_q <= StDslSamC;
            state_q <= StOtReq;
          end
          StDslSamC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) state_q <= StDslFail;
            else begin
              dsl_saux_q <= ot_cpl_i.entry.aux;
              opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'(dsl_next_q),
                         wdata: ot_cpl_i.entry.aux[31:0], default: '0};
              op_ret_q <= StDslSamW0C;
              state_q <= StOpReq;
            end
          end
          StDslSamW0C: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) state_q <= StDslFail;
            else begin
              dsl_hash_q <= fnv1a_w(dsl_hash_q, dsl_saux_q[31:0]);
              opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'(dsl_next_q) + 32'd1,
                         wdata: dsl_saux_q[63:32], default: '0};
              op_ret_q <= StDslSamW1C;
              state_q <= StOpReq;
            end
          end
          StDslSamW1C: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) state_q <= StDslFail;
            else begin
              dsl_hash_q <= fnv1a_w(dsl_hash_q, dsl_saux_q[63:32]);
              dsl_next_q <= dsl_next_q + 16'd2;
              if (dsl_smp_i_q + 16'd1 >= dsl_c_q) state_q <= StDslWr;
              else begin
                dsl_smp_i_q <= dsl_smp_i_q + 16'd1;
                stg_i_q <= stg_i_q + 1'b1;
                stg_ret_q <= StDslSamLo;
                state_q <= StStgRd;
              end
            end
          end
          StDslFail: begin
            opr_q <= '{op: APU_OBJPAY_OP_FREE, addr: op_base_q,
                       words: {16'h0, op_words_q}, default: '0};
            op_ret_q <= StRep;
            result_q <= APU_VK_ERROR_UNKNOWN;
            state_q <= StOpReq;
          end
          StDslWr: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'd1 +
                               (32'(dsl_i_q) << 1) + 32'(dsl_k_q),
                         wdata: dsl_k_q == 1'b0
                                ? {dsl_b_q[7:0], dsl_t_q, dsl_c_q}
                                : {dsl_b_q[15:8], dsl_off_q[11:0],
                                   dsl_t_q == 8'd8 || dsl_t_q == 8'd9,
                                   dsl_imm_q, 6'b0, dsl_dn_q[3:0]},
                         default: '0};
            op_ret_q <= StDslWrC;
            state_q  <= StOpReq;
          end
          StDslWrC: begin
            automatic logic dyn = dsl_t_q == 8'd8 || dsl_t_q == 8'd9;
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (dsl_k_q == 1'b0) begin
              dsl_k_q    <= 1'b1;
              dsl_hash_q <= fnv1a_w(dsl_hash_q,
                                    {dsl_b_q[7:0], dsl_t_q, dsl_c_q});
              state_q <= StDslWr;
            end else begin
              dsl_hash_q <= fnv1a_w(
                  dsl_hash_q,
                  {dsl_b_q[15:8], dsl_off_q[11:0],
                   dsl_t_q == 8'd8 || dsl_t_q == 8'd9,
                   dsl_imm_q, 6'b0, dsl_dn_q[3:0]});
              dsl_off_q  <= dsl_off_q + 20'(dsl_c_q);
              dsl_recs_q <= dsl_recs_q + dsl_c_q;
              if (dyn) dsl_dn_q <= dsl_dn_q + dsl_c_q;
              dsl_i_q <= dsl_i_q + 16'd1;
              dsl_last_q <= dsl_b_q;
              dsl_h_q <= '0;
              if (dsl_i_q + 16'd1 >= 16'(op_q.imm[1])) begin
                state_q <= StAllocGo;
              end else begin
                dsl_scan_q <= '0;
                dsl_pick_v_q <= 1'b0;
                // DI-H2: restart the binding scan at the first record,
                // past any flags prefix — pay[0] is the prefix count,
                // not a binding, once BindingFlagsCreateInfo is present.
                stg_i_q   <= dsl_bbase_q;
                stg_ret_q <= StDslRd;
                state_q   <= StStgRd;
              end
            end
          end
          // DSL aux[31:0] = {ndyn[15:0], set_bytes[15:0]} then reply
          StDslAuxL: begin
            auxlo_val_q  <= {dsl_dn_q, 16'(dsl_off_q << 5)};
            auxlo_mask_q <= 32'hFFFF_FFFF;
            auxlo_ret_q  <= StDslHash;
            state_q      <= StAuxLo;
          end
          // §12.3 F5-d: DSL state[31:0] = FNV-1a content hash over the
          // emitted row words plus the final ndyn count — dispatch
          // compatibility is by content, not object identity
          StDslHash: begin
            stv_val_q  <= fnv1a_w(dsl_hash_q, {16'h0, dsl_dn_q});
            stv_mask_q <= 32'hFFFF_FFFF;
            stv_ret_q  <= StRep;
            state_q    <= StStSet;
          end

          // ---- §12.3 F5: vkAllocateDescriptorSets element chain ----------
          // staged layout id for set blob_i_q -> LOOKUP -> READSLOT pool
          // (capacity + epoch) -> ALLOC -> aux -> zero records -> bump
          // DI-H2: the VariableDescriptorCountAllocateInfo pay prefix
          // opens with the struct's descriptorSetCount (= the
          // pDescriptorCounts array length).  Layout ids begin after
          // {count, counts[count]}, so payskip = 1 + count.
          StDSetVdscC: begin
            ds_vcnt_q    <= stg_word_q[15:0];
            ds_payskip_q <= StgBits'(32'(stg_word_q[15:0]) + 32'd1);
            state_q      <= StBlobRd;
          end
          StDSetLayLo: begin
            if (ds_err_q) begin
              // an earlier element failed: null the rest without
              // further pool consumption
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              // DI-H2: ds_payskip_q (0 normally, 1+vcount when a
              // VariableDescriptorCountAllocateInfo pNext prefixes pay
              // with {descriptorSetCount,pDescriptorCounts[]}) offsets
              // the layout-id read past the counts.
              stg_i_q   <= ds_payskip_q + StgBits'({2'b0, blob_i_q} << 1);
              stg_ret_q <= StDSetLayHi;
              state_q   <= StStgRd;
            end
          end
          StDSetLayHi: begin
            lay_lo_q  <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StDSetLayId;
            state_q   <= StStgRd;
          end
          StDSetLayId: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG | {stg_word_q, lay_lo_q},
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StDSetLayCpl;
            state_q  <= StOtReq;
          end
          StDSetLayCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              // dead/foreign layout id: the element fails
              result_q <= APU_VK_ERROR_UNKNOWN;
              ds_err_q <= 1'b1;
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              ds_layh_q <= ot_cpl_i.handle;
              di_base_q <= 32'(ot_cpl_i.entry.aux[63:48]) << 6;
              ds_layw_q <= ot_cpl_i.entry.aux[47:32];
              ds_ndyn_q <= ot_cpl_i.entry.aux[31:16];
              ds_sbyt_q <= ot_cpl_i.entry.aux[15:0];
              // DI-H2: the layout's variable-binding marker is parked in
              // entry.size[33:0] = {has,num[15:0],max[15:0],dyn}.
              ds_lvb_v_q   <= ot_cpl_i.entry.size[0];
              ds_lvb_num_q <= ot_cpl_i.entry.size[16:1];
              ds_lvb_max_q <= ot_cpl_i.entry.size[32:17];
              ds_lvb_dyn_q <= ot_cpl_i.entry.size[33];
              ds_vact_q    <= 32'h0;
              // Read this set's actual count only when the layout is
              // variable AND the alloc pNext supplied a count for this
              // index; otherwise the count is 0 (spec: absent/0 -> 0).
              if (ot_cpl_i.entry.size[0] && ds_vdsc_q &&
                  blob_i_q < ds_vcnt_q) begin
                stg_i_q   <= StgBits'(32'(blob_i_q) + 32'd1);
                stg_ret_q <= StDSetCntC;
                state_q   <= StStgRd;
              end else begin
                state_q <= StDSetSize;
              end
            end
          end
          // DI-H2: this set's actual variable count, staged at
          // pay[1+blob_i_q]; lands in StDSetSize for the shrink.  Clamp
          // to the binding max here (VUID-09380) so the directory
          // bindrow count and the extent shrink both see the clamped
          // value — the model writes min(count, max) into drow['count'].
          StDSetCntC: begin
            ds_vact_q <= (stg_word_q > {16'h0, ds_lvb_max_q})
                         ? {16'h0, ds_lvb_max_q} : stg_word_q;
            state_q   <= StDSetSize;
          end
          // DI-H2: apply the (max - actual) shrink to the set's record
          // extent and dynamic count, then issue the pool READSLOT the
          // capacity/maxSets checks consume.
          StDSetSize: begin
            automatic logic [15:0] vdiff;
            automatic logic [20:0] vbytes;
            automatic logic [31:0] vmin;
            // shrink by (max - actual); ds_vact_q was already clamped to
            // max at StDSetCntC so a VUID-09380 over-count can never grow
            // the extent.  The min() is kept for clarity/safety.
            vmin  = (ds_vact_q > 32'(ds_lvb_max_q))
                    ? 32'(ds_lvb_max_q) : ds_vact_q;
            vdiff = ds_lvb_max_q - 16'(vmin);
            vbytes = 21'(vdiff) << 5;   // APU_DESC_BYTES = 32
            if (ds_lvb_v_q && vdiff != 16'h0) begin
              ds_sbyt_q <= ds_sbyt_q - 16'(vbytes);
              if (ds_lvb_dyn_q)
                ds_ndyn_q <= ds_ndyn_q - vdiff;
            end
            // pool entry for the capacity / maxSets checks
            otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                         id: {48'h0, hnd_q[op_ls1_w][15:0]},
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                         default: '0};
            ot_ret_q <= StDSetPoolC;
            state_q  <= StOtReq;
          end
          StDSetPoolC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind !=
                    6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) ||
                ot_cpl_i.entry.gen != hnd_q[op_ls1_w][31:16] ||
                32'(ot_cpl_i.entry.aux[63:44]) >=
                    ot_cpl_i.entry.state[31:16]) begin
              // dead pool or maxSets reached — Vulkan
              // OUT_OF_POOL_MEMORY; later elements of this call fail
              // the same way
              result_q <= APU_VK_ERROR_OUT_OF_POOL_MEMORY;
              ds_err_q <= 1'b1;
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              ds_pent_q  <= ot_cpl_i.entry;
              fl_bump_q  <= 1'b0;
              if (ot_cpl_i.entry.size[63:32] != 32'h0) begin
                // §5a G3b-iii: FREE_DESCRIPTOR_SET pool — first-fit
                // the free list, then the bump space behind it
                fl_base_q <= 32'(ot_cpl_i.entry.size[63:48]) << 6;
                fl_len_q  <= 16'(ds_sbyt_q >> 5);
                fl_sig_q  <= 1'b0;
                fl_live_q <= 1'b0;
                fl_i_q    <= '0;
                fl_hit_q  <= 8'hFF;
                opr_q     <= '{op: APU_OBJPAY_OP_READ,
                              addr: 32'(ot_cpl_i.entry.size[63:48])
                                    << 6,
                              default: '0};
                op_ret_q  <= StFlRdNC;
                state_q   <= StOpReq;
              end else if (64'(ot_cpl_i.entry.aux[43:32]) * 64'd32 +
                           64'(ds_sbyt_q) >
                           64'(ot_cpl_i.entry.size[31:0])) begin
                // record store exhausted
                result_q <= APU_VK_ERROR_OUT_OF_POOL_MEMORY;
                ds_err_q <= 1'b1;
                rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
                blob_i_q <= blob_i_q + 16'd1;
                state_q  <= StBlobRd;
              end else begin
                ds_sbase_q <=
                    25'((ot_cpl_i.entry.aux[31:0] +
                         (ot_cpl_i.entry.aux[43:32] << 5)) >> 2);
                state_q    <= StDSetObj;
              end
            end
          end
          StDSetObj: begin
            otr_q    <= '{op: APU_OBJTAB_OP_ALLOC,
                         id: blob_id_q,
                         kind: act_q.obj_kind,
                         // §12.3 F5-d: sets are pool children — the
                         // first LOOKUP arg (device) is pq=0, so the
                         // pool is lu_slot 1; RETIRE_KIDS on the pool
                         // sweeps them at reset/destroy
                         parent_id: {32'h0, hnd_q[op_ls1_w]},
                         // entry.size[31:0] = minting pool {gen,slot}
                         size: {32'h0, hnd_q[op_ls1_w]},
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StDSetOCpl;
            state_q  <= StOtReq;
          end
          StDSetOCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              ds_err_q <= 1'b1;
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              // aux[63:32] = layout {gen,slot},
              // aux[31:0]  = {poison=0, ndyn[5:0], set_base_w[24:0]}
              hnd_pay_q    <= ot_cpl_i.handle;
              auxlo_val_q  <= {1'b0, ds_ndyn_q[5:0], ds_sbase_q};
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q  <= StDSetAuxH;
              state_q      <= StAuxLo;
            end
          end
          StDSetAuxH: begin
            auxhi_val_q <= ds_layh_q[31:0];
            auxhi_ret_q <= StDSetEpoch;
            state_q     <= StAuxSet;
          end
          StDSetEpoch: begin
            // state[15:0] = the pool epoch the set was minted under
            stv_val_q  <= {16'h0, ds_pent_q.state[15:0]};
            stv_mask_q <= 32'h0000_FFFF;
            stv_ret_q  <= StDSetZero;
            state_q    <= StStSet;
          end
          // zero the record store: ds_sbyt_q bytes, 8 per beat
          StDSetZero: begin
            ds_z_i_q <= '0;
            ds_z_n_q <= ds_sbyt_q >> 3;
            if (ds_sbyt_q == 16'h0) begin
              state_q <= StDSetBump;
            end else begin
              ap_we_q    <= 1'b1;
              ap_addr_q  <= {5'h0, ds_sbase_q, 2'b00};
              ap_wdata_q <= '0;
              ap_wstrb_q <= 8'hFF;
              ap_ret_q   <= StDSetZeroC;
              state_q    <= StApReq;
            end
          end
          StDSetZeroC: begin
            ds_z_i_q <= ds_z_i_q + 16'd1;
            if (ds_z_i_q + 16'd1 >= ds_z_n_q) begin
              state_q <= StDiHdr;
            end else begin
              ap_addr_q <= ap_addr_q + 32'd8;
              ap_ret_q  <= StDSetZeroC;
              state_q   <= StApReq;
            end
          end
          StDiHdr: begin
            opr_q <= '{op: APU_OBJPAY_OP_READ, addr: di_base_q, default: '0};
            op_ret_q <= StDiHdrC;
            state_q <= StOpReq;
          end
          StDiHdrC: begin
            if (op_cpl_i.rdata[15:0] > 16'(APU_DESC_BND))
              state_q <= StDiFail;
            else begin
              // D-BIND: the row walk now runs for every non-empty
              // layout — it emits the memory binding directory even
              // when no row carries immutable samplers (rdata[31]).
              di_n_q <= op_cpl_i.rdata[15:0];
              di_i_q <= '0;
              state_q <= op_cpl_i.rdata[15:0] == 16'h0
                         ? StDSetBump : StDiRow;
            end
          end
          StDiRow: begin
            if (di_i_q >= di_n_q) state_q <= StDSetBump;
            else begin
              opr_q <= '{op: APU_OBJPAY_OP_READ,
                         addr: di_base_q + 32'd1 + (32'(di_i_q) << 1),
                         default: '0};
              op_ret_q <= StDiRow0C;
              state_q <= StOpReq;
            end
          end
          StDiRow0C: begin
            // DI-H2: the variable binding is the highest-numbered, so it
            // is always the last bindrow (di_i_q == di_n_q-1).  Record
            // this set's ACTUAL count there instead of the layout max so
            // the directory row, the imm-sampler loop bound and the
            // record extent all agree.
            di_count_q <= (ds_lvb_v_q && di_i_q + 16'd1 >= di_n_q)
                          ? ds_vact_q[15:0] : op_cpl_i.rdata[15:0];
            di_type_q <= op_cpl_i.rdata[23:16];
            di_bind_q[7:0] <= op_cpl_i.rdata[31:24];
            opr_q <= '{op: APU_OBJPAY_OP_READ,
                       addr: di_base_q + 32'd2 + (32'(di_i_q) << 1),
                       default: '0};
            op_ret_q <= StDiRow1C;
            state_q <= StOpReq;
          end
          StDiRow1C: begin
            di_off_q <= op_cpl_i.rdata[23:12];
            di_bind_q[15:8] <= op_cpl_i.rdata[31:24];
            di_dyn_q      <= op_cpl_i.rdata[11];
            di_imm_q      <= op_cpl_i.rdata[10];
            di_dynbase_q  <= op_cpl_i.rdata[3:0];
            // D-BIND: every row lands in the set's memory directory at
            // slice_base + row*8 before any immutable-sampler work.
            // wdata is built from the live rdata — the di_* captures
            // above only settle next cycle.
            ap_we_q    <= 1'b1;
            ap_addr_q  <= {5'h0, ds_sbase_q, 2'b00} + (32'(di_i_q) << 3);
            ap_wdata_q <= {7'h0, {op_cpl_i.rdata[31:24], di_bind_q[7:0]},
                           di_count_q, 8'h0, op_cpl_i.rdata[23:12],
                           op_cpl_i.rdata[11], op_cpl_i.rdata[3:0]};
            ap_wstrb_q <= 8'hFF;
            ap_ret_q   <= StDiDirWrC;
            state_q    <= StApReq;
          end
          StDiDirWrC: begin
            if (!di_imm_q || di_count_q == 16'h0) begin
              di_i_q <= di_i_q + 16'd1;
              state_q <= di_i_q + 16'd1 >= di_n_q ? StDSetBump : StDiRow;
            end else begin
              opr_q <= '{op: APU_OBJPAY_OP_READ,
                         addr: di_base_q + 32'd1 + (32'(di_n_q) << 1) +
                               32'(di_i_q), default: '0};
              op_ret_q <= StDiPtrC;
              state_q <= StOpReq;
            end
          end
          StDiPtrC: begin
            di_ptr_q <= op_cpl_i.rdata[15:0];
            di_elem_q <= '0;
            opr_q <= '{op: APU_OBJPAY_OP_READ,
                       addr: di_base_q + op_cpl_i.rdata, default: '0};
            op_ret_q <= StDiSam0C;
            state_q <= StOpReq;
            if (op_cpl_i.rdata < 32'd1 + 3*32'(di_n_q) ||
                op_cpl_i.rdata + 2*32'(di_count_q) > 32'(ds_layw_q))
              state_q <= StDiFail;
          end
          StDiSam0C: begin
            di_sampler_q[31:0] <= op_cpl_i.rdata;
            opr_q <= '{op: APU_OBJPAY_OP_READ,
                       addr: di_base_q + 32'(di_ptr_q) +
                             (32'(di_elem_q) << 1) + 32'd1, default: '0};
            op_ret_q <= StDiSam1C;
            state_q <= StOpReq;
          end
          StDiSam1C: begin
            di_sampler_q[63:32] <= op_cpl_i.rdata;
            di_beat_q <= '0;
            state_q <= StDiWrite;
          end
          StDiWrite: begin
            ap_we_q <= 1'b1;
            ap_addr_q <= {5'h0, ds_sbase_q, 2'b00} +
                         ((32'(di_off_q) + 32'(di_elem_q)) << 5) +
                         (di_beat_q == 2'd0 ? 32'd8 :
                          di_beat_q == 2'd1 ? 32'd16 : 32'd24);
            ap_wdata_q <= di_beat_q == 2'd0
                ? {48'h0, 7'h0, di_type_q == 8'd0, di_type_q}
                : di_beat_q == 2'd1 ? {di_sampler_q[31:0], 32'h0}
                : {32'h0, di_sampler_q[63:32]};
            ap_wstrb_q <= di_beat_q == 2'd0 ? 8'hFF :
                          di_beat_q == 2'd1 ? 8'hF0 : 8'h0F;
            ap_ret_q <= StDiWriteC;
            state_q <= StApReq;
          end
          StDiWriteC: begin
            if (di_beat_q != 2'd2) begin
              di_beat_q <= di_beat_q + 2'd1;
              state_q <= StDiWrite;
            end else if (di_elem_q + 16'd1 >= di_count_q) begin
              di_i_q <= di_i_q + 16'd1;
              state_q <= StDiRow;
            end else begin
              di_elem_q <= di_elem_q + 16'd1;
              opr_q <= '{op: APU_OBJPAY_OP_READ,
                         addr: di_base_q + 32'(di_ptr_q) +
                               ((32'(di_elem_q) + 32'd1) << 1), default: '0};
              op_ret_q <= StDiSam0C;
              state_q <= StOpReq;
            end
          end
          StDiFail: begin
            // Do not publish a partially initialized descriptor set.
            otr_q <= '{op: APU_OBJTAB_OP_RETIRE,
                       id: {32'h0, hnd_pay_q},
                       kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StDiFailC;
            state_q <= StOtReq;
          end
          StDiFailC: begin
            result_q <= APU_VK_ERROR_UNKNOWN;
            ds_err_q <= 1'b1;
            rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
            blob_i_q <= blob_i_q + 16'd1;
            state_q <= StBlobRd;
          end
          // hand {nsets+1, bump+records} to the pool and finish —
          // §5a G3b-iii: a free-list allocation leaves bump parked
          StDSetBump: begin
            otr_q    <= '{op: APU_OBJTAB_OP_SETAUXHI,
                         id: {32'h0, hnd_q[op_ls1_w]},
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                         mask: 32'hFFFF_FFFF,
                         value: {ds_pent_q.aux[63:44] + 20'd1,
                                 fl_bump_q
                                 ? ds_pent_q.aux[43:32]
                                 : ds_pent_q.aux[43:32] +
                                   12'(ds_sbyt_q >> 5)},
                         default: '0};
            ot_ret_q <= StDSetBumpC;
            state_q  <= StOtReq;
          end
          StDSetBumpC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end

          // ---- §12.3 F5: resolve-descriptor-set subroutine -----------------
          // Caller issues the set LOOKUP with ot_ret_q=StRsvLuC and
          // rsv_ret_q=continuation; outputs rsv_ok/dead/base/layb/nbnd
          StRsvLuC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              rsv_ok_q   <= 1'b0;
              rsv_dead_q <= 1'b0;
              state_q    <= rsv_ret_q;
            end else begin
              rsv_ok_q   <= 1'b1;
              rsv_hnd_q  <= ot_cpl_i.handle;
              rsv_base_q <= ot_cpl_i.entry.aux[24:0];
              rsv_layh_q <= ot_cpl_i.entry.aux[63:32];
              rsv_phnd_q <= ot_cpl_i.entry.size[31:0];
              rsv_ep_q   <= ot_cpl_i.entry.state[15:0];
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.size[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                           default: '0};
              ot_ret_q <= StRsvPoolC;
              state_q  <= StOtReq;
            end
          end
          StRsvPoolC: begin
            rsv_dead_q <= !(ot_cpl_i.status == APU_OBJTAB_OK &&
                            ot_cpl_i.entry.kind ==
                            6'(APU_VN_KIND_VK_DESCRIPTOR_POOL) &&
                            ot_cpl_i.handle == rsv_phnd_q &&
                            ot_cpl_i.entry.state[15:0] == rsv_ep_q);
            otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                         id: {48'h0, rsv_layh_q[15:0]},
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
                         default: '0};
            ot_ret_q <= StRsvLayC;
            state_q  <= StOtReq;
          end
          StRsvLayC: begin
            rsv_dead_q <= rsv_dead_q ||
                          !(ot_cpl_i.status == APU_OBJTAB_OK &&
                            ot_cpl_i.entry.kind ==
                            6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT) &&
                            ot_cpl_i.handle == rsv_layh_q);
            rsv_layb_q <= ot_cpl_i.status == APU_OBJTAB_OK
                          ? 32'(ot_cpl_i.entry.aux[63:48]) << 6
                          : 32'h0;
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              rsv_nbnd_q <= '0;
              state_q <= rsv_ret_q;
            end else begin
              opr_q <= '{op: APU_OBJPAY_OP_READ,
                         addr: 32'(ot_cpl_i.entry.aux[63:48]) << 6,
                         default: '0};
              op_ret_q <= StRsvHdrC;
              state_q <= StOpReq;
            end
          end
          StRsvHdrC: begin
            rsv_nbnd_q <= op_cpl_i.status == APU_OBJPAY_OK
                         ? op_cpl_i.rdata[15:0] : 16'h0;
            if (op_cpl_i.status != APU_OBJPAY_OK) rsv_dead_q <= 1'b1;
            state_q <= rsv_ret_q;
          end

          // ---- §12.3 F5: binding-row scan subroutine -----------------------
          // rsv_layb_q/rsv_nbnd_q + rw_bind_q -> rw_ok/off/cnt/typ, then
          // row_ret_q
          StRowSc: begin
            if (rw_i_q >= rsv_nbnd_q) begin
              rw_ok_q <= 1'b0;
              state_q <= row_ret_q;
            end else begin
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: rsv_layb_q + 32'd1 +
                                 (32'(rw_i_q) << 1),
                           default: '0};
              op_ret_q <= StRowW0C;
              state_q  <= StOpReq;
            end
          end
          StRowW0C: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              rw_ok_q <= 1'b0;
              state_q <= row_ret_q;
            end else if (rw_seq_q ||
                         op_cpl_i.rdata[31:24] == rw_bind_q[7:0]) begin
              rw_cnt_q <= op_cpl_i.rdata[15:0];
              rw_typ_q <= op_cpl_i.rdata[23:16];
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: rsv_layb_q + 32'd2 +
                                 (32'(rw_i_q) << 1),
                           default: '0};
              op_ret_q <= StRowW1C;
              state_q  <= StOpReq;
            end else begin
              rw_i_q  <= rw_i_q + 16'd1;
              state_q <= StRowSc;
            end
          end
          StRowW1C: begin
            // w1[31:24] is binding[15:8].  A low-byte hit on a
            // different binding keeps scanning.  off32 is w1[23:12].
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              rw_ok_q <= 1'b0;
              state_q <= row_ret_q;
            end else if (!rw_seq_q &&
                         op_cpl_i.rdata[31:24] != rw_bind_q[15:8]) begin
              rw_i_q  <= rw_i_q + 16'd1;
              state_q <= StRowSc;
            end else begin
              rw_off_q <= {8'h0, op_cpl_i.rdata[23:12]};
              rw_imm_q <= op_cpl_i.rdata[10];
              rw_ok_q  <= 1'b1;
              state_q  <= row_ret_q;
            end
          end

          // ---- §12.3 F5: vkUpdateDescriptorSets staged walk ----------------
          // write header {dstSet(2), dstBinding, dstArrayElement,
          // descriptorCount, descriptorType} then descriptorCount buffer
          // infos {buffer(2), offset(2), range(2)} for buffer types;
          // copies follow the writes: {srcSet(2), srcBinding,
          // srcArrayElement, dstSet(2), dstBinding, dstArrayElement,
          // descriptorCount}
          StUpdHdrC: begin
            case (upd_h_q)
              4'd0: upd_dst_q[31:0]  <= stg_word_q;
              4'd1: upd_dst_q[63:32] <= stg_word_q;
              4'd2: upd_dstb_q       <= stg_word_q;
              4'd3: upd_arr_q        <= stg_word_q;
              4'd4: upd_dcnt_q       <= stg_word_q;
              default: upd_type_q    <= stg_word_q;
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            upd_h_q <= upd_h_q + 4'd1;
            if (upd_h_q == 4'd5) begin
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | upd_dst_q,
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdSetCpl;
              state_q  <= StOtReq;
            end else begin
              stg_ret_q <= StUpdHdrC;
              state_q   <= StStgRd;
            end
          end
          StUpdSetCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              // dst set resolved: enter the shared pool/layout chain
              rsv_ok_q   <= 1'b1;
              rsv_hnd_q  <= ot_cpl_i.handle;
              rsv_base_q <= ot_cpl_i.entry.aux[24:0];
              rsv_layh_q <= ot_cpl_i.entry.aux[63:32];
              rsv_phnd_q <= ot_cpl_i.entry.size[31:0];
              rsv_ep_q   <= ot_cpl_i.entry.state[15:0];
              rsv_ret_q  <= StUpdWBegin;
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.size[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_POOL),
                           default: '0};
              ot_ret_q <= StRsvPoolC;
              state_q  <= StOtReq;
            end
          end
          StUpdWBegin: begin
            upd_pois_q <= 1'b0;
            upd_img_q  <= 1'b0;
            if (rsv_dead_q) begin
              // dead pool or layout: the records are unreachable —
              // consume this write's staged infos and move on
              stg_i_q <= stg_i_q + StgBits'(upd_full_skip_w);
              state_q <= StUpdWNext;
            end else begin
              rw_bind_q <= upd_dstb_q[15:0];
              rw_i_q    <= '0;
              rw_seq_q  <= 1'b0;
              row_ret_q <= StUpdWBad;
              state_q   <= StRowSc;
            end
          end
          StUpdWBad: begin
            upd_imm_q <= rw_imm_q;
            // write-level failures poison the set at WNext.  A
            // descriptorCount that overruns the binding is not an
            // error: Consecutive Binding Updates spill the remainder
            // into subsequent same-type bindings (StUpdInfo/
            // StUpdSpillC).  Fatal here are only a missing or
            // incompatible row, or a dstArrayElement already past the
            // array end.
            upd_bad_q <= !rw_ok_q || rw_typ_q != upd_type_q[7:0];
            if (!rw_ok_q || rw_typ_q != upd_type_q[7:0] ||
                (rw_cnt_q != 16'h0 &&
                 upd_arr_q >= {16'h0, rw_cnt_q}))
              upd_pois_q <= 1'b1;
            if (!rw_ok_q || rw_typ_q != upd_type_q[7:0]) begin
              stg_i_q <= stg_i_q + StgBits'(upd_full_skip_w);
              state_q <= StUpdWNext;
            end else begin
              ent_j_q <= '0;
              arr_i_q <= upd_arr_q;
              state_q <= StUpdInfo;
            end
          end
          StUpdSpillC: begin
            // the spilled-to row resolved: continue only into a
            // type-compatible binding; otherwise poison the set and
            // consume the still-unwritten staged infos
            rw_seq_q  <= 1'b0;
            upd_imm_q <= rw_imm_q;
            if (!rw_ok_q || rw_typ_q != upd_type_q[7:0]) begin
              upd_pois_q <= 1'b1;
              stg_i_q <= stg_i_q + StgBits'(upd_skip_w);
              state_q <= StUpdWNext;
            end else begin
              arr_i_q <= '0;
              state_q <= StUpdInfo;
            end
          end
          StUpdInfo: begin
            if (32'(ent_j_q) >= upd_dcnt_q) begin
              state_q <= StUpdWNext;
            end else if (arr_i_q >= {16'h0, rw_cnt_q}) begin
              // the current binding's array is full but elements
              // remain: Consecutive Binding Updates continue into the
              // next binding-sorted row (a count==0 row is skipped by
              // the same check on the following pass)
              rw_i_q    <= rw_i_q + 16'd1;
              rw_seq_q  <= 1'b1;
              row_ret_q <= StUpdSpillC;
              state_q   <= StRowSc;
            end else if (is_buf_typ(upd_type_q[7:0])) begin
              upd_h_q   <= '0;
              stg_ret_q <= StUpdInfoC;
              state_q   <= StStgRd;
            end else if (is_img_typ(upd_type_q[7:0])) begin
              // §12.3 C/5b: VkDescriptorImageInfo {sampler u64,
              // imageView u64, imageLayout u32} — 5 staged words
              upd_h_q   <= '0;
              stg_ret_q <= StUpdImgRd;
              state_q   <= StStgRd;
            end else if (is_tex_typ(upd_type_q[7:0])) begin
              // §12.3 texel-buffer: pTexelBufferView is a VkBufferView
              // u64 handle — 2 staged words
              upd_h_q   <= '0;
              stg_ret_q <= StUpdTexRd;
              state_q   <= StStgRd;
            end else begin
              // other descriptor kinds: no staged info; write a
              // null record carrying the declared kind (refused
              // downstream — texel buffers land with raster)
              upd_img_q  <= 1'b0;
              upd_elok_q <= 1'b0;
              upd_eb_q   <= '0;
              upd_esz_q  <= '0;
              upd_mh_q   <= '0;
              upd_rec_q  <= {5'h0, rsv_base_q, 2'b00} +
                            ((32'(rw_off_q) + arr_i_q) << 5);
              state_q    <= StUpdWr0;
            end
          end
          StUpdInfoC: begin
            case (upd_h_q)
              4'd0: upd_buf_q[31:0]  <= stg_word_q;
              4'd1: upd_buf_q[63:32] <= stg_word_q;
              4'd2: upd_off_q[31:0]  <= stg_word_q;
              4'd3: upd_off_q[63:32] <= stg_word_q;
              4'd4: upd_rng_q[31:0]  <= stg_word_q;
              default: upd_rng_q[63:32] <= stg_word_q;
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            upd_h_q <= upd_h_q + 4'd1;
            if (upd_h_q == 4'd5) begin
              state_q <= StUpdBufGo;
            end else begin
              stg_ret_q <= StUpdInfoC;
              state_q   <= StStgRd;
            end
          end
          StUpdBufGo: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG | upd_buf_q,
                         kind: 6'(APU_VN_KIND_VK_BUFFER),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StUpdBufCpl;
            state_q  <= StOtReq;
          end
          StUpdBufCpl: begin
            upd_rec_q <= {5'h0, rsv_base_q, 2'b00} +
                         ((32'(rw_off_q) + arr_i_q) << 5);
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE) begin
              upd_elok_q <= 1'b0;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] upd-buffail set=%08x buf=%016x st=%0d bmem=%08x t=%0t",
                       rsv_hnd_q, upd_buf_q, ot_cpl_i.status,
                       ot_cpl_i.entry.bind_mem, $time);
`endif
// pragma translate_on
              state_q    <= StUpdWr0;
            end else begin
              ud_mslot_q <= ot_cpl_i.entry.bind_mem[15:0];
              ud_mgen_q  <= ot_cpl_i.entry.bind_mem[31:16];
              upd_eb_q   <= ot_cpl_i.entry.bind_offset[31:0];
              upd_esz_q  <= ot_cpl_i.entry.size[31:0];
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.bind_mem[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                           default: '0};
              ot_ret_q <= StUpdMemCpl;
              state_q  <= StOtReq;
            end
          end
          StUpdMemCpl: begin
            // buffer {bind_offset,size} in upd_eb/upd_esz, memory in
            // ot_cpl_i: §12.3 3d-d record carries the memory handle +
            // offset, no aperture base — the LSU resolves the current
            // base at record-fetch time.  Visible range = info.range
            // (VK_WHOLE_SIZE -> buf.size - info.offset), bounded by
            // the buffer extent
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind !=
                    6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
                ot_cpl_i.entry.gen != ud_mgen_q ||
                ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED ||
                upd_off_q > 64'(upd_esz_q) ||
                upd_rnge_w > 64'(upd_esz_q) - upd_off_q ||
                64'(upd_eb_q) + upd_off_q + upd_rnge_w >
                    ot_cpl_i.entry.size) begin
              upd_elok_q <= 1'b0;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] upd-memfail set=%08x buf=%016x st=%0d kind=%0d gen=%0d!=%0d unb=%0d maux=%016x eb=%x off=%x rng=%x esz=%x msz=%x t=%0t",
                       rsv_hnd_q, upd_buf_q, ot_cpl_i.status,
                       ot_cpl_i.entry.kind, ot_cpl_i.entry.gen,
                       ud_mgen_q,
                       ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED,
                       ot_cpl_i.entry.aux, upd_eb_q, upd_off_q,
                       upd_rnge_w, upd_esz_q, ot_cpl_i.entry.size, $time);
`endif
// pragma translate_on
            end else begin
              upd_elok_q <= 1'b1;
              // record +0 = mem{gen,slot}, +28 = bind_off + info.off
              upd_mh_q   <= {ud_mgen_q, ud_mslot_q};
              upd_eb_q   <= upd_eb_q + 32'(upd_off_q);
              upd_esz_q  <= upd_rnge_w[31:0];
            end
            state_q <= StUpdWr0;
          end
          // ---- §12.3 C/5b: image-family descriptor elements ----------
          // Staged VkDescriptorImageInfo = {sampler u64, imageView u64,
          // imageLayout u32} — layout is ignored (one device layout).
          StUpdImgRd: begin
            case (upd_h_q)
              4'd0: upd_smp_q[31:0]  <= stg_word_q;
              4'd1: upd_smp_q[63:32] <= stg_word_q;
              4'd2: upd_buf_q[31:0]  <= stg_word_q;
              4'd3: upd_buf_q[63:32] <= stg_word_q;
              default: upd_off_q[31:0] <= stg_word_q;   // layout: unused
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            upd_h_q <= upd_h_q + 4'd1;
            if (upd_h_q == 4'd4) begin
              state_q <= StUpdImgGo;
            end else begin
              stg_ret_q <= StUpdImgRd;
              state_q   <= StStgRd;
            end
          end
          StUpdImgGo: begin
            upd_img_q  <= 1'b1;
            upd_elok_q <= 1'b0;
            upd_eb_q   <= '0;
            upd_esz_q  <= '0;
            upd_iw_q   <= '0;
            upd_mh_q   <= '0;
            upd_rec_q  <= {5'h0, rsv_base_q, 2'b00} +
                          ((32'(rw_off_q) + arr_i_q) << 5);
            if (upd_type_q[7:0] == 8'd0 && upd_imm_q) begin
              // Layout-owned SAMPLER descriptors ignore sampler writes.
              upd_elok_q <= 1'b1;
              state_q <= StUpdElemCk;
            end else if (upd_type_q[7:0] == 8'd0) begin
              // SAMPLER: no image; the record is just the sampler pair
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | upd_smp_q,
                           kind: 6'(APU_VN_KIND_VK_SAMPLER),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdImgSC;
              state_q  <= StOtReq;
            end else begin
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | upd_buf_q,
                           kind: 6'(APU_VN_KIND_VK_IMAGE_VIEW),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdImgVC;
              state_q  <= StOtReq;
            end
          end
          StUpdImgVC: begin
            // view resolved: capture its aux, walk to the image entry
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] imgVC st=%0d kind=%0d vw=%016x t=%0t",
                     ot_cpl_i.status, ot_cpl_i.entry.kind, upd_buf_q, $time);
`endif
// pragma translate_on
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StUpdWr0;
            end else begin
              upd_vw_q <= ot_cpl_i.entry.aux;
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.aux[15:0]},
                           kind: 6'(APU_VN_KIND_VK_IMAGE),
                           default: '0};
              ot_ret_q <= StUpdImgIC;
              state_q  <= StOtReq;
            end
          end
          StUpdImgIC: begin
            // image entry: usage must cover the descriptor type, and a
            // bound memory slot must exist.  Seed the mip walker at the
            // view's base level so StUpdImgMW gets off/pitch/dims.
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind != 6'(APU_VN_KIND_VK_IMAGE) ||
                ot_cpl_i.entry.bind_mem[15:0] ==
                    APU_OBJTAB_SLOT_NONE ||
                (imgic_usage_w & imgic_need_w) != imgic_need_w) begin
              state_q <= StUpdWr0;
            end else begin
              // §12.3 3d-d: keep the bound {slot,gen} for the record's
              // memory handle (checked again at ImgMC after the walk)
              ud_mslot_q <= ot_cpl_i.entry.bind_mem[15:0];
              ud_mgen_q  <= ot_cpl_i.entry.bind_mem[31:16];
              imw_m_q   <= '0;
              imw_nm_q  <= 5'(ot_cpl_i.entry.aux[44:40]);
              imw_tgt_q <= {1'b0, upd_vw_q[31:28]};
              imw_acc_q <= '0;
              imw_w_q   <= ot_cpl_i.entry.aux[15:0];
              imw_h_q   <= ot_cpl_i.entry.aux[31:16];
              imw_fmt_q <= ot_cpl_i.entry.aux[39:32];
              imw_smp_q <= ot_cpl_i.entry.state[25:24];
              // partial base: bind_offset; layer/mip offsets at MW
              upd_eb_q  <= ot_cpl_i.entry.bind_offset[31:0];
              imw_ret_q <= StUpdImgMW;
              state_q   <= StImgMip;
            end
          end
          StUpdImgMW: begin
            // after the walk (no ObjTab op intervened: ot_cpl_i.entry
            // still holds the image entry) — off(bl,bm) = bl*lay+off_m,
            // size = ac*lay - off_m; mip-0 dims in imw_wm_q/imw_hm_q
            upd_eb_q  <= upd_eb_q + upd_bl_off_w + imw_off_q;
            upd_esz_q <= upd_ac_sz_w - imw_off_q;
            otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                         id: {48'h0, ot_cpl_i.entry.bind_mem[15:0]},
                         kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                         default: '0};
            ot_ret_q <= StUpdImgMC;
            state_q  <= StOtReq;
          end
          StUpdImgMC: begin
            // memory entry: unbacked type-1 backing fails the record
            // truthfully (§12.3 C), and the bound generation must still
            // own the slot (3d-d); upd_eb_q stays the resource offset —
            // the record carries the memory handle, not a base
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind !=
                    6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
                ot_cpl_i.entry.gen != ud_mgen_q ||
                ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED) begin
              upd_elok_q <= 1'b0;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] imgMC FAIL st=%0d kind=%0d gen=%0d mgen=%0d unb=%0d t=%0t",
                       ot_cpl_i.status, ot_cpl_i.entry.kind,
                       ot_cpl_i.entry.gen, ud_mgen_q,
                       ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED, $time);
`endif
// pragma translate_on
            end else begin
              upd_elok_q <= 1'b1;
              upd_mh_q   <= {ud_mgen_q, ud_mslot_q};
              // +8 word: {w16, kind8} — flags written from elok at Wr1
              upd_iw_q[0] <= {imw_wm_q, 8'h0, upd_type_q[7:0]};
              // +12 word: {{dim,mips}8, fmt8, h16}
              upd_iw_q[1] <= {{1'b0, upd_vw_q[58:56],
                               upd_vw_q[35:32]},
                              imw_fmt_q, imw_hm_q};
              // +16 word: {4'b0, swz12, layers16} — layers16 now carries the
              // full 12-bit view layerCount (was 10b): {aux[63:62],aux[55:46]}
              upd_iw_q[2] <= {4'h0, upd_vw_q[27:16],
                              16'({upd_vw_q[63:62], upd_vw_q[55:46]})};
            end
            if (upd_type_q[7:0] == 8'd1 && !upd_imm_q) begin
              // COMBINED_IMAGE_SAMPLER still needs the sampler pair
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | upd_smp_q,
                           kind: 6'(APU_VN_KIND_VK_SAMPLER),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdImgSC;
              state_q  <= StOtReq;
            end else begin
              state_q <= StUpdWr0;
            end
          end
          StUpdImgSC: begin
            // sampler resolved: record words +20/+24 = its packed aux
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] imgSC st=%0d kind=%0d smp=%016x t=%0t",
                     ot_cpl_i.status, ot_cpl_i.entry.kind, upd_smp_q, $time);
`endif
// pragma translate_on
            if (ot_cpl_i.status == APU_OBJTAB_OK) begin
              upd_iw_q[3] <= ot_cpl_i.entry.aux[31:0];
              upd_iw_q[4] <= ot_cpl_i.entry.aux[63:32];
              if (upd_type_q[7:0] == 8'd0)
                upd_elok_q <= 1'b1;
            end else begin
              upd_elok_q <= 1'b0;
            end
            state_q <= StUpdWr0;
          end
          // ---- §12.3 texel-buffer descriptor elements ------------------
          // staged pTexelBufferView = VkBufferView u64 handle (2 words);
          // resolve view -> buffer -> bound memory (model _upd_elem).
          StUpdTexRd: begin
            case (upd_h_q)
              4'd0: upd_texvw_q[31:0]  <= stg_word_q;
              default: upd_texvw_q[63:32] <= stg_word_q;
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            upd_h_q <= upd_h_q + 4'd1;
            if (upd_h_q == 4'd1) begin
              state_q <= StUpdTexGo;
            end else begin
              stg_ret_q <= StUpdTexRd;
              state_q   <= StStgRd;
            end
          end
          StUpdTexGo: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] texGo vw=%016x t=%0t", upd_texvw_q, $time);
`endif
// pragma translate_on
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG | upd_texvw_q,
                         kind: 6'(APU_VN_KIND_VK_BUFFER_VIEW),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StUpdTexVC;
            state_q  <= StOtReq;
          end
          StUpdTexVC: begin
            // view resolved: size={view_off,view_rng}, aux={buf hnd,fmt}
            upd_rec_q <= {5'h0, rsv_base_q, 2'b00} +
                         ((32'(rw_off_q) + arr_i_q) << 5);
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] texVC st=%0d kind=%0d gen=%0d aux=%016x sz=%016x t=%0t",
                     ot_cpl_i.status, ot_cpl_i.entry.kind,
                     ot_cpl_i.entry.gen, ot_cpl_i.entry.aux,
                     ot_cpl_i.entry.size, $time);
`endif
// pragma translate_on
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              upd_elok_q <= 1'b0;
              state_q    <= StUpdWr0;
            end else begin
              upd_texoff_q <= ot_cpl_i.entry.size[31:0];
              upd_texrng_q <= ot_cpl_i.entry.size[63:32];
              upd_texdid_q <= ot_cpl_i.entry.aux[39:32];
              // aux[31:0] = underlying buffer {gen,slot} generational
              // handle — id[63:32]==0 selects the direct entry-SRAM
              // decode (no APU_VN_ID_TAG directory probe)
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: {32'h0, ot_cpl_i.entry.aux[31:0]},
                           kind: 6'(APU_VN_KIND_VK_BUFFER),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdTexBC;
              state_q  <= StOtReq;
            end
          end
          StUpdTexBC: begin
            // buffer resolved: capture bind {slot,gen,off} + size, then
            // read the bound VkDeviceMemory for extent/backing
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] texBC st=%0d kind=%0d gen=%0d bindmem=%08x boff=%016x bsz=%016x t=%0t",
                     ot_cpl_i.status, ot_cpl_i.entry.kind,
                     ot_cpl_i.entry.gen, ot_cpl_i.entry.bind_mem,
                     ot_cpl_i.entry.bind_offset, ot_cpl_i.entry.size, $time);
`endif
// pragma translate_on
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.bind_mem[15:0] ==
                    APU_OBJTAB_SLOT_NONE) begin
              upd_elok_q <= 1'b0;
              state_q    <= StUpdWr0;
            end else begin
              ud_mslot_q    <= ot_cpl_i.entry.bind_mem[15:0];
              ud_mgen_q     <= ot_cpl_i.entry.bind_mem[31:16];
              upd_texboff_q <= ot_cpl_i.entry.bind_offset;
              upd_texbsz_q  <= ot_cpl_i.entry.size;
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                           id: {48'h0, ot_cpl_i.entry.bind_mem[15:0]},
                           kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                           default: '0};
              ot_ret_q <= StUpdTexMC;
              state_q  <= StOtReq;
            end
          end
          StUpdTexMC: begin
            // memory entry: §12.3 C unbacked backing fails the record;
            // bound extent = min(buf.size, mem.size - bind_off) with
            // mem.size <= 32 bits and bind_off <= mem.size (model
            // _buf_bound_size + the fetch-time UNBACKED gate).  elok ->
            // record {mh=mem hnd, esz=view_rng, eb=bind_off+view_off,
            // word3=texdid}
            if (ot_cpl_i.status != APU_OBJTAB_OK ||
                ot_cpl_i.entry.kind !=
                    6'(APU_VN_KIND_VK_DEVICE_MEMORY) ||
                ot_cpl_i.entry.gen != ud_mgen_q ||
                ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED ||
                ot_cpl_i.entry.size[63:32] != 32'h0 ||
                upd_texboff_q > texmc_msz_w ||
                64'(upd_texoff_q) + 64'(upd_texrng_q) > texmc_ext_w) begin
              upd_elok_q <= 1'b0;
            end else begin
              upd_elok_q <= 1'b1;
              upd_mh_q   <= {ud_mgen_q, ud_mslot_q};
              upd_esz_q  <= upd_texrng_q;
              upd_eb_q   <= upd_texboff_q[31:0] + upd_texoff_q;
            end
            state_q <= StUpdWr0;
          end
          // record beats: §12.3 3d-d +0 = mem{gen,slot} +4 = size,
          // then {flags,kind} at [15:8]
          StUpdWr0: begin
            ap_we_q    <= 1'b1;
            ap_addr_q  <= upd_rec_q;
            ap_wdata_q <= {upd_elok_q ? upd_esz_q : 32'h0,
                           upd_elok_q ? upd_mh_q : 32'h0};
            ap_wstrb_q <= 8'hFF;
            ap_ret_q   <= StUpdWr1;
            state_q    <= StApReq;
          end
          StUpdWr1: begin
            ap_we_q    <= 1'b1;
            ap_addr_q  <= upd_rec_q + 32'd8;
            // record byte8 = kind, byte9 = flags (LSU W_DS4 parse);
            // image records carry {kind,flags,w,h,fmt,{dim,mips}} here
            if (upd_img_q) begin
              // u32@8 = {w16, flags8, kind8}: kind stays at byte 8,
              // flags byte9 = {7'h0, elok}, w at bytes 10..11
              ap_wdata_q <= {upd_iw_q[1],
                             upd_iw_q[0][31:16], 7'h0, upd_elok_q,
                             upd_iw_q[0][7:0]};
              ap_wstrb_q <= 8'hFF;
              ap_ret_q   <= StUpdWr2;
            end else if (is_tex_typ(upd_type_q[7:0])) begin
              // texel-buffer record: word2={elok,kind}@8 plus
              // word3=device format id @12 (model apw32 +8/+12)
              ap_wdata_q <= {{24'h0, upd_elok_q ? upd_texdid_q : 8'h0},
                             {16'h0, 7'h0, upd_elok_q,
                              upd_type_q[7:0]}};
              ap_wstrb_q <= 8'hFF;
              ap_ret_q   <= StUpdWrO;
            end else begin
              ap_wdata_q <= {32'h0, 16'h0, 7'h0, upd_elok_q,
                             upd_type_q[7:0]};
              ap_wstrb_q <= 8'h03;
              ap_ret_q   <= StUpdWrO;
            end
            state_q    <= StApReq;
          end
          StUpdWrO: begin
            // buffer/other-kind record bytes 24..31: {off[31:0], 0} —
            // the resource offset the LSU adds to the resolved memory
            // base (3d-d); image records fold it into the Wr3 beat
            ap_we_q    <= 1'b1;
            ap_addr_q  <= upd_rec_q + 32'd24;
            ap_wdata_q <= {upd_elok_q ? upd_eb_q : 32'h0, 32'h0};
            ap_wstrb_q <= 8'hFF;
            ap_ret_q   <= StUpdElemCk;
            state_q    <= StApReq;
          end
          StUpdWr2: begin
            // image record bytes 16..23: {swz,layers} + sampler w0
            ap_we_q    <= 1'b1;
            ap_addr_q  <= upd_rec_q + 32'd16;
            ap_wdata_q <= {upd_iw_q[3], upd_iw_q[2]};
            ap_wstrb_q <= upd_imm_q ? 8'h0F : 8'hFF;
            ap_ret_q   <= StUpdWr3;
            state_q    <= StApReq;
          end
          StUpdWr3: begin
            // image record bytes 24..31: sampler w1 + §12.3 3d-d
            // +28 = the view's first-subresource offset in the memory
            ap_we_q    <= 1'b1;
            ap_addr_q  <= upd_rec_q + 32'd24;
            ap_wdata_q <= {upd_elok_q ? upd_eb_q : 32'h0, upd_iw_q[4]};
            ap_wstrb_q <= upd_imm_q ? 8'hF0 : 8'hFF;
            ap_ret_q   <= StUpdElemCk;
            state_q    <= StApReq;
          end
          StUpdElemCk: begin
            // DI-L2 per-record validity: a failed buffer-/image-descriptor
            // element resolve (unbacked memory / bad handle / usage
            // mismatch / destroyed resource) leaves the element's 32-byte
            // record as the all-zero invalid record written above — the
            // record's flags bit0 (elok) is 0, so the LSU treats it as
            // robust-zero / dropped-store on access rather than poisoning
            // the whole set.  Set-level poison is reserved for structural
            // update faults (missing/incompatible binding row, array-
            // element overrun, bad copy) handled in StUpdWBad/StUpdSpillC/
            // StUpdCpGo.  This is what descriptorBindingUpdateAfterBind,
            // descriptorBindingPartiallyBound and nullDescriptor require:
            // an unused invalid element must not DEVICE_LOST the set.
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            if (!upd_elok_q &&
                (is_buf_typ(upd_type_q[7:0]) ||
                 is_img_typ(upd_type_q[7:0]) ||
                 is_tex_typ(upd_type_q[7:0]))) begin
              $display("[DBG] upd-elbad set=%08x el=%0d type=%08x img=%0d t=%0t",
                       rsv_hnd_q, ent_j_q, upd_type_q, upd_img_q, $time);
            end
`endif
// pragma translate_on
            ent_j_q <= ent_j_q + 16'd1;
            arr_i_q <= arr_i_q + 32'd1;
            state_q <= StUpdInfo;
          end
          // write end: apply the poison bit, then advance / copies
          StUpdPoisC: begin
            upd_pois_q <= 1'b0;
            state_q    <= StUpdWNext;
          end
          StUpdWNext: begin
            if (upd_pois_q) begin
              otr_q    <= '{op: APU_OBJTAB_OP_SETAUX,
                           id: {32'h0, rsv_hnd_q},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                           mask: 32'h8000_0000, value: 32'h8000_0000,
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdPoisC;
              state_q  <= StOtReq;
            end else if (32'(upd_i_q) + 32'd1 < op_q.imm[0]) begin
              upd_i_q   <= upd_i_q + 16'd1;
              upd_h_q   <= '0;
              stg_ret_q <= StUpdHdrC;
              state_q   <= StStgRd;
            end else if (op_q.imm[1] != 32'h0) begin
              cp_i_q    <= '0;
              upd_h_q   <= '0;
              stg_ret_q <= StUpdCpRd;
              state_q   <= StStgRd;
            end else begin
              state_q <= StRep;
            end
          end

          // ---- §12.3 F5: vkUpdateDescriptorSets copies ---------------------
          StUpdCpRd: begin
            case (upd_h_q)
              4'd0: cp_src_q[31:0]   <= stg_word_q;
              4'd1: cp_src_q[63:32]  <= stg_word_q;
              4'd2: cp_sb_q          <= stg_word_q;
              4'd3: cp_sa_q          <= stg_word_q;
              4'd4: cp_dsid_q[31:0]  <= stg_word_q;
              4'd5: cp_dsid_q[63:32] <= stg_word_q;
              4'd6: cp_db_q          <= stg_word_q;
              4'd7: cp_da_q          <= stg_word_q;
              default: cp_n_q        <= stg_word_q;
            endcase
            stg_i_q <= stg_i_q + 1'b1;
            upd_h_q <= upd_h_q + 4'd1;
            if (upd_h_q == 4'd8) begin
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | cp_src_q,
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StRsvLuC;
              rsv_ret_q <= StUpdCpS;
              state_q  <= StOtReq;
            end else begin
              stg_ret_q <= StUpdCpRd;
              state_q   <= StStgRd;
            end
          end
          // src set resolved: snapshot and scan its row for srcBinding
          StUpdCpS: begin
            cp_srcbad_q <= !rsv_ok_q || rsv_dead_q;
            cp_sbase_q  <= rsv_base_q;
            rw_bind_q   <= cp_sb_q[15:0];
            rw_i_q      <= '0;
            row_ret_q   <= StUpdCpD;
            state_q     <= StRowSc;
          end
          // src row done: resolve the dst set
          StUpdCpD: begin
            if (!rw_ok_q) begin
              cp_srcbad_q <= 1'b1;
            end else begin
              cp_soff_q <= rw_off_q;
              cp_scnt_q <= rw_cnt_q;
            end
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG | cp_dsid_q,
                         kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StRsvLuC;
            rsv_ret_q <= StUpdCpDSet;
            state_q  <= StOtReq;
          end
          // dst resolved: scan its row for dstBinding
          StUpdCpDSet: begin
            cp_dbase_q <= rsv_base_q;
            cp_dhnd_q  <= rsv_hnd_q;
            cp_dead_q  <= !rsv_ok_q || rsv_dead_q;
            rw_bind_q  <= cp_db_q[15:0];
            rw_i_q     <= '0;
            row_ret_q  <= StUpdCpGo;
            state_q    <= StRowSc;
          end
          // both rows resolved: bounds-check then copy record beats
          StUpdCpGo: begin
            cp_imm_q <= rw_imm_q;
            cp_doff_q  <= rw_off_q;
            cp_dcnt2_q <= rw_cnt_q;
            if (cp_dead_q) begin
              state_q <= StUpdCpNext;
            end else if (updcp_bad_w) begin
              // poison the dst set; the copy writes nothing
              otr_q    <= '{op: APU_OBJTAB_OP_SETAUX,
                           id: {32'h0, rsv_hnd_q},
                           kind: 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                           mask: 32'h8000_0000, value: 32'h8000_0000,
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StUpdCpPC;
              state_q  <= StOtReq;
            end else if (cp_n_q == 32'h0 || (rw_imm_q && rw_typ_q == 8'd0)) begin
              state_q <= StUpdCpNext;
            end else begin
              ent_j_q   <= '0;
              cp_b_q    <= '0;
              ap_we_q   <= 1'b0;
              ap_addr_q <= {5'h0, cp_sbase_q, 2'b00} +
                           ((32'(cp_soff_q) + cp_sa_q) << 5);
              ap_ret_q  <= StUpdCpRC;
              state_q   <= StApReq;
            end
          end
          StUpdCpPC: begin
            state_q <= StUpdCpNext;
          end
          // read beat done -> write it to the dst record
          StUpdCpRC: begin
            ap_we_q    <= 1'b1;
            ap_addr_q  <= {5'h0, cp_dbase_q, 2'b00} +
                          ((32'(cp_doff_q) + cp_da_q +
                            32'(ent_j_q)) << 5) +
                          {28'h0, cp_b_q} * 32'd8;
            ap_wdata_q <= ap_rd_q;
            ap_wstrb_q <= cp_imm_q && cp_b_q == 4'd2 ? 8'h0F :
                          cp_imm_q && cp_b_q == 4'd3 ? 8'hF0 : 8'hFF;
            ap_ret_q   <= StUpdCpBC;
            state_q    <= StApReq;
          end
          StUpdCpBC: begin
            if (cp_b_q == 4'd3) begin
              // element done
              if (32'(ent_j_q) + 32'd1 >= cp_n_q) begin
                state_q <= StUpdCpNext;
              end else begin
                ent_j_q   <= ent_j_q + 16'd1;
                cp_b_q    <= '0;
                ap_we_q   <= 1'b0;
                ap_addr_q <= {5'h0, cp_sbase_q, 2'b00} +
                             ((32'(cp_soff_q) + cp_sa_q +
                               32'(ent_j_q) + 32'd1) << 5);
                ap_ret_q  <= StUpdCpRC;
                state_q   <= StApReq;
              end
            end else begin
              cp_b_q    <= cp_b_q + 4'd1;
              ap_we_q   <= 1'b0;
              ap_addr_q <= {5'h0, cp_sbase_q, 2'b00} +
                           ((32'(cp_soff_q) + cp_sa_q +
                             32'(ent_j_q)) << 5) +
                           {25'h0, (cp_b_q + 4'd1), 3'b000};
              ap_ret_q  <= StUpdCpRC;
              state_q   <= StApReq;
            end
          end
          StUpdCpNext: begin
            if (32'(cp_i_q) + 32'd1 >= op_q.imm[1]) begin
              state_q <= StRep;
            end else begin
              cp_i_q    <= cp_i_q + 16'd1;
              upd_h_q   <= '0;
              stg_ret_q <= StUpdCpRd;
              state_q   <= StStgRd;
            end
          end

          // ---- §7b/§12.3 F5: cmdrec payload producer -------------------------
          // produce stream word pay_send_q into pay_word_q:
          // PushConstants streams staged words verbatim;
          // BindDescriptorSets emits {set handle, ndyn} pairs (the set
          // id resolves through ObjTab, ndyn rides the set's aux) then
          // streams the verbatim dynamic-offset words
          StPayProd: begin
            if (pay_hres_q) begin
              // §5a G3b-iii: every produced word resolves the staged
              // u64 id at 2*send/2*send+1 through ObjTab
              stg_i_q   <= StgBits'(pay_send_q << 1);
              stg_ret_q <= StPayResLo;
              state_q   <= StStgRd;
            end else if (pay_vb_q && pay_send_q < pay_nset_q) begin
              // G1c: buffer-handle word — staged buffer id for
              // binding b sits at words 2b/2b+1
              stg_i_q   <= StgBits'(pay_send_q << 1);
              stg_ret_q <= StPayResLo;
              state_q   <= StStgRd;
            end else if (pay_vb_q) begin
              // u64 offset words follow the staged id block
              stg_i_q   <= StgBits'((pay_nset_q << 1) +
                                    (pay_send_q - pay_nset_q));
              stg_ret_q <= StPayCapW;
              state_q   <= StStgRd;
            end else if (pay_bind_q && pay_send_q < pay_pbnd_q) begin
              if (!pay_send_q[0]) begin
                // even send index = handle word: staged set id for
                // set s sits at words 2s/2s+1 — send == 2s here
                stg_i_q   <= StgBits'(pay_send_q);
                stg_ret_q <= StPayResLo;
                state_q   <= StStgRd;
              end else begin
                // odd send index = the set's dynamic-descriptor count
                pay_word_q <= {27'h0, pay_ndyn_q};
                state_q    <= pro_ret_q;
              end
            end else if (pay_bind_q) begin
              stg_i_q   <= StgBits'((pay_nset_q << 1) +
                                    (pay_send_q - pay_pbnd_q));
              stg_ret_q <= StPayCapW;
              state_q   <= StStgRd;
            end else begin
              stg_i_q   <= StgBits'(pay_send_q);
              stg_ret_q <= StPayCapW;
              state_q   <= StStgRd;
            end
          end
          StPayResLo: begin
            lay_lo_q  <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StPayResHi;
            state_q   <= StStgRd;
          end
          StPayResHi: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG | {stg_word_q, lay_lo_q},
                         kind: pay_hres_q ? pay_hkind_q
                               : pay_vb_q
                               ? 6'(APU_VN_KIND_VK_BUFFER)
                               : 6'(APU_VN_KIND_VK_DESCRIPTOR_SET),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StPayResCpl;
            state_q  <= StOtReq;
          end
          StPayResCpl: begin
            // a set that misses at record time stores a null handle;
            // the dispatch-time re-resolve refuses it.  ndyn comes
            // from aux[30:25] so the executor can group the following
            // dynamic-offset words per set
            pay_word_q <= ot_cpl_i.status == APU_OBJTAB_OK
                          ? ot_cpl_i.handle : 32'h0;
            pay_ndyn_q <= ot_cpl_i.status == APU_OBJTAB_OK
                          ? ot_cpl_i.entry.aux[29:25] : 5'h0;
            state_q    <= pro_ret_q;
          end
          StPayCapW: begin
            pay_word_q <= stg_word_q;
            state_q    <= pro_ret_q;
          end
          StPaySend: begin
            if (cr_pay_ready_i) begin
              if (pay_send_q + 16'd1 >= pay_send_n_q) begin
                state_q <= StCrCpl;
              end else begin
                pay_send_q <= pay_send_q + 16'd1;
                pro_ret_q  <= StPaySend;
                state_q    <= StPayProd;
              end
            end
          end

          // ---- SUBMIT: push, mark PENDING ---------------------------------
          StSubPush: begin
            if (sub_q.nbufs == 3'd0) begin
              // all-rejected (or fenceless empty trailing chunk): no
              // executor record — StDone fails an armed fence via
              // ex_fence_fail_o exactly as before chunking
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (ex_submit_ready_i) begin
              // §7b exception contract: a partially rejected
              // submission still runs its resolvable buffers — Mesa's
              // feedback CB writes the slot the guest polls — but the
              // reply reports the rejection and StDone fails the
              // armed fence (DEVICE_LOST surfaces to the app)
              if (sub_lost_q)
                result_q <= APU_VK_ERROR_UNKNOWN;
              pushed_q <= pushed_q + 16'h1;
              // the armed fence is only handed to the executor by the
              // LAST chunk — mid-walk pushes keep it armed so a fault
              // exit before the last chunk still fails it at StDone
              if (!sub_more_q)
                sub_armed_q <= 1'b0;
              are_i_q  <= '0;
              state_q  <= StSubState;
            end
          end
          StSubState: begin
            if (are_i_q >= {2'b0, sub_q.nbufs}) begin
              if (sub_more_q) begin
                // chunk pushed+marked: start the next chunk with the
                // parked element and resume the blob walk
                sub_q.nbufs   <= 3'd1;
                sub_q.crec[0] <= sub_pend_crec_q;
                sub_q.chndl[0] <= sub_pend_hndl_q;
                sub_more_q    <= 1'b0;
                state_q       <= StBlobRd;
              end else begin
                state_q <= StRep;
              end
            end else begin
              otr_q    <= '{op: APU_OBJTAB_OP_SETSTATE,
                           id: {32'h0, sub_q.chndl[are_i_q[1:0]]},
                           kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                           mask: APU_CB_STATE_MASK,
                           value: APU_CB_PENDING, default: '0};
              ot_ret_q <= StSubStateNext;
              state_q  <= StOtReq;
            end
          end
          StSubStateNext: begin
            are_i_q <= are_i_q + 5'd1;
            state_q <= StSubState;
          end

          // ---- WAIT --------------------------------------------------------
          StWaitIdle: begin
            if (pushed_q == ex_done_seq_i) state_q <= StRep;
          end
          StFencPoll: begin
            if ((ex_fence_lost_i & fmask_q) != '0) begin
              result_q <= APU_VK_ERROR_DEVICE_LOST;
              state_q  <= StRep;
            end else if (wall_q
                         ? (ex_fence_signaled_i & fmask_q) == fmask_q
                         : (ex_fence_signaled_i & fmask_q) != '0) begin
              state_q <= StRep;
            end
          end
          StFencClr: begin
            ex_fence_clr_o <= fmask_q;
            state_q        <= StRep;
          end

          // ---- POOL_RESET ---------------------------------------------------
          // §5a G3b-iii: vkResetCommandPool — the pool entry's
          // aux[63:32] is the chain head; RESET_POOL walks it freeing
          // each buffer's record/payload chains, streaming one SWEEP
          // interim per buffer carrying its w9 handle so the ObjTab
          // lifecycle bit clears here
          StPoolLoop: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: {32'h0, hnd_q[op_ls1_w]},
                         kind: 6'(APU_VN_KIND_VK_COMMAND_POOL),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StPoolSet;
            state_q  <= StOtReq;
          end
          StPoolSet: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (ot_cpl_i.entry.aux[63:32] == 32'h0) begin
              state_q <= StRep;   // empty pool
            end else begin
              crr_q    <= '{op: APU_CMDREC_OP_RESET_POOL,
                           cbd: ot_cpl_i.entry.aux[63:32], idx: '0,
                           rec: '0, pay_n: '0, flags: '0};
              cr_ret_q <= StPoolSweep;
              pl_sweep_q <= 1'b1;
              state_q  <= StCrReq;
            end
          end
          StPoolSweep: begin
            // each iteration consumes exactly one cmdrec completion —
            // cr_cpl_ready_o is state-gated by pl_sweep_q so a SWEEP
            // waits while this state detours through the ObjTab
            // SETSTATE; the interim pdata is only real in a valid
            // cycle
            if (cr_cpl_valid_i) begin
              if (cr_cpl_i.status == APU_CMDREC_SWEEP) begin
                otr_q    <= '{op: APU_OBJTAB_OP_SETSTATE,
                             id: {32'h0, cr_cpl_i.pdata},
                             kind: 6'(APU_VN_KIND_VK_COMMAND_BUFFER),
                             mask: APU_CB_STATE_MASK, value: '0,
                             default: '0};
                ot_ret_q <= StPoolSweep;
                state_q  <= StOtReq;
              end else if (cr_cpl_i.status == APU_CMDREC_OK) begin
                pl_sweep_q <= 1'b0;
                state_q <= StRep;
              end else begin
                pl_sweep_q <= 1'b0;
                result_q <= APU_VK_ERROR_UNKNOWN;
                state_q  <= StRep;
              end
            end
          end
          StPoolSweepS: state_q <= StPoolSweep;
          // DESTROY_POOL stream for vkDestroyCommandPool — interim
          // SWEEPs need no state write (RETIRE_KIDS sweeps the
          // entries); the final OK lands the RETIRE_KIDS
          StPoolDes: begin
            if (cr_cpl_valid_i &&
                cr_cpl_i.status == APU_CMDREC_SWEEP) begin
              state_q <= StPoolDes;
            end else if (cr_cpl_valid_i &&
                         cr_cpl_i.status == APU_CMDREC_OK) begin
              pl_sweep_q <= 1'b0;
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE_KIDS,
                           id: {48'h0, ret_poolh_q},
                           default: '0};
              ot_ret_q <= StRetKids;
              state_q  <= StOtReq;
            end else if (cr_cpl_valid_i) begin
              pl_sweep_q <= 1'b0;
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end
          end

          // ---- §7b/5a-ii + G3b-ii: ShaderCore residency manager ----
          // the request is level-held until the vgtop arbiter's
          // sm_gnt_i marks the accepted cycle (a FILL in flight or a
          // higher-priority requester stalls the grant)
          StSmReq:  if (sm_gnt_i) state_q <= StSmCpl;
          StSmCpl: if (sm_cpl_i) begin
            sm_ok_q    <= sm_cpl_pl_i.ok;
            sm_busy_q  <= sm_cpl_pl_i.busy;
            sm_rslot_q <= sm_cpl_pl_i.slot;
            sm_entry_q <= sm_cpl_pl_i.entry;
            state_q    <= sm_ret_q;
          end

          // ---- §7b/5a-ii: aperture page allocator --------------------
          StPgReq: if (pg_req_ready_i) state_q <= StPgCpl;
          StPgCpl: if (pg_cpl_valid_i) begin
            pg_ok_q  <= pg_cpl_i.status == APU_VGPAGES_OK;
            pg_res_q <= pg_cpl_i.base;
            state_q  <= pg_ret_q;
          end

          // ---- G3b-ii: vkCreateShaderModule ---------------------------
          // ObjPay extent ALLOC completion -> stream blob[0] (pCode)
          // from the CS into the extent one word per op WRITE
          StShModObj: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              result_q <= APU_VK_ERROR_OUT_OF_DEVICE_MEMORY;
              state_q  <= StRep;
            end else begin
              op_base_q  <= op_cpl_i.base;
              op_words_q <= 16'(op_q.blob[0].words);
              shw_i_q    <= '0;
              shw_n_q    <= 16'(op_q.blob[0].words);
              if (op_q.blob[0].words == 17'h0) begin
                state_q <= StShModCpl;
              end else begin
                state_q <= StShRd;
              end
            end
          end
          // stream blob[0] words: CS read (StCsRd->StCsCap->csw_q),
          // then an ObjPay WRITE in StShWr
          StShRd: begin
            csa_q    <= cs_base_q + op_q.blob[0].off + shw_i_q;
            cs_ret_q <= StShWr;
            state_q  <= StCsRd;
          end
          StShWr: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'(shw_i_q),
                         wdata: csw_q, default: '0};
            op_ret_q <= StShWrC;
            state_q  <= StOpReq;
          end
          StShWrC: begin
            shw_i_q <= shw_i_q + 16'd1;
            state_q <= (shw_i_q + 16'd1 >= shw_n_q)
                       ? StShModCpl : StShRd;
          end
          // object + extent parked: FILL the pCode through a resident
          // slot — the commit scan validates it (G3b-ii: scan moved
          // from pipeline create to module create)
          StShFill: begin
            sm_op_q    <= APU_SH_SM_FILL;
            sm_pin_q   <= 1'b0;
            sm_hnd_q   <= hnd_pay_q;
            sm_chunk_q <= 16'(op_base_q >> 6);
            sm_words_q <= op_words_q;
            sm_ret_q   <= StShFillC;
            state_q    <= StSmReq;
          end
          StShFillC: begin
            if (sm_busy_q) begin
              // every slot pinned by in-flight work — retry after the
              // current request drains (pins release at work done)
              state_q <= StSmReq;
            end else if (!sm_ok_q) begin
              // scan fault: create fails — retire the object, then
              // free the extent (StShFillR chains FREE -> StRep)
              result_q <= APU_VK_ERROR_UNKNOWN;
              otr_q    <= '{op: APU_OBJTAB_OP_RETIRE,
                           id: {32'h0, hnd_pay_q},
                           kind: act_q.obj_kind, default: '0};
              ot_ret_q <= StShFillR;
              state_q  <= StOtReq;
            end else begin
              state_q <= StRep;
            end
          end
          StShFillR: begin
            opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                         addr: op_base_q,
                         words: {16'h0, op_words_q}, default: '0};
            op_ret_q <= StRep;
            state_q  <= StOpReq;
          end
          // staging done: ObjTab.ALLOC the module object
          StShModCpl: begin
            otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                       id: APU_VN_ID_TAG | op_q.q[op_ns_w],
                       kind: act_q.obj_kind,
                       parent_id: act_ps_w < 0 ? 64'h0
                                               : {32'h0, hnd_q[act_ps_w]},
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StAllocCpl;
            state_q  <= StOtReq;
          end
          // ---- §7b/5a-ii: vkCreateComputePipelines element -----------
          // staged payload: 5 words per element {module id(2),
          // spec presence(1), layout id(2)} at staging offset 5*i
          StPipeH0: begin
            if (pre_gp_q && blob_i_q != 5'd0) begin
              // G1c v1: graphics elements are variable-length in the
              // staged stream; only element 0 parses — later elements
              // echo VK_NULL_HANDLE with the first error latched
              state_q <= StPipeFail;
            end else if (pre_gp_q) begin
              // G1c: graphics element — the staged keep words parse
              // in vk.xml decode order from offset 0 (the whole
              // staged block is the element's create-info fields;
              // blob_i_q selects only the out id)
              gp_ph_q  <= '0;
              gp_stg_q <= '0;
              gp_refs_q <= '0;
              gp_st_q  <= 1'b0;
              gp_dte_q <= 1'b0; gp_dwr_q <= 1'b0; gp_sten_q <= 1'b0;
              gp_dcmp_q <= '0; gp_natt_q <= '0; gp_bcdyn_q <= 1'b0;
              gp_ndyn_q <= '0;
              gp_vp_q <= '0; gp_sc_q <= '0;
              gp_vpp_q <= 1'b0; gp_vpa_q <= 1'b0; gp_sca_q <= 1'b0;
              gp_vpdyn_q <= 1'b0; gp_scdyn_q <= 1'b0;
              gp_vp_cnt_q <= '0; gp_sc_cnt_q <= '0;
              gp_vp_n_q <= '0; gp_sc_n_q <= '0;
              gp_vp_i_q <= '0; gp_sc_i_q <= '0;
              gp_vp_arr_q <= '0; gp_sc_arr_q <= '0;
              gp_pv_q <= '0; gp_ps_q <= '0;
              gp_dynmask_q <= '0;
              gp_bnd_q <= '0; gp_atr_q <= '0;
              // G2a: absent per-attachment blend state defaults to
              // {en=0, mask=4'hF} — a NULL pColorBlendState still
              // writes every component
              gp_blend_q <= '{8{32'h7800_0000}};
              gp_bconst_q <= '0;
              // fields of the optional pDepthStencilState /
              // pColorBlendState are not staged when the struct is
              // absent: clear them so a pipeline never inherits the
              // previous pipeline's depth-bounds/stencil/logic-op state
              gp_dbn_q <= 1'b0; gp_dbmin_q <= '0; gp_dbmax_q <= '0;
              gp_loe_q <= 1'b0; gp_lop_q <= '0;
              gp_sff_q <= '0; gp_sfp_q <= '0; gp_sfd_q <= '0; gp_sfc_q <= '0;
              gp_sbf_q <= '0; gp_sbp_q <= '0; gp_sbd_q <= '0; gp_sbc_q <= '0;
              gp_sfm_q <= '0; gp_sfw_q <= '0; gp_sfr_q <= '0;
              gp_sbm_q <= '0; gp_sbw_q <= '0; gp_sbr_q <= '0;
              // G-MSAA: fields of the optional pMultisampleState are not
              // staged when the struct is absent — clear them so a
              // pipeline never inherits the previous pipeline's
              // multisample/alpha state
              gp_msaa_q <= 2'd0; gp_ssh_q <= 1'b0;
              gp_a2c_q <= 1'b0; gp_a2o_q <= 1'b0;
              state_q  <= StGpRd;
            end else begin
              stg_i_q   <= StgBits'({2'b0, blob_i_q} * 3'd5);
              stg_ret_q <= StPipeH1;
              state_q   <= StStgRd;
            end
          end
          // ---- vkCreateGraphicsPipelines element ----------------
          // staged words (keep order = vk.xml decode order):
          //   0 stageCount (1 = VS-only, 2 = {VS,FS} in wire order);
          //   per stage {stage, module lo, module hi} — the module id
          //   lands in the VS (mod0) or FS (mod1) slot by stage type,
          //   so [FS,VS] and [VS,FS] produce identical state;
          //   pVertexInputState pres; nbind;
          //   per binding {binding, stride, inputRate};
          //   nattr; per attr {location, binding, format, offset};
          //   pInputAssemblyState pres; topology;
          //   pViewportState pres; viewportCount; pViewports array
          //   count (staged by the ARRAY keep — 0 when the pointer is
          //   NULL, i.e. dynamic viewport); the six VkViewport floats;
          //   scissorCount; pScissors array count; the four VkRect2D
          //   ints;
          //   pRasterizationState pres; cullMode; frontFace;
          //   pMultisampleState pres; when present {rasterizationSamples,
          //   sampleShadingEnable, alphaToCoverageEnable, alphaToOneEnable};
          //   pDepthStencilState pres; {depthTest, depthWrite,
          //   compareOp, stencilTest} when present;
          //   pColorBlendState pres; attachmentCount; the eight
          //   per-attachment fields; blendConstants (4w);
          //   pDynamicState pres; dynamicStateCount; the state ids;
          //   layout id (2w)
          StGpRd: begin
            stg_i_q   <= StgBits'(gp_stg_q);
            stg_ret_q <= StGpCap;
            state_q   <= StStgRd;
          end
          StGpCap: begin
            gp_stg_q <= gp_stg_q + StgBits'(1);
            case (gp_ph_q)
              5'd0: begin  // stageCount: 1 (VS-only) or 2 ({VS,FS} any order)
                if (stg_word_q != 32'd1 && stg_word_q != 32'd2)
                  state_q <= StPipeFail;
                else begin
                  // clear the stage/module state so a VS-only pipeline
                  // never inherits stale FS flags or handles
                  gp_scnt_q    <= stg_word_q[1:0];
                  gp_mh0_q     <= '0; gp_mh1_q <= '0;
                  gp_mc0_q     <= '0; gp_mc1_q <= '0;
                  gp_fsm_q     <= '0; gp_late_q <= 1'b0;
                  gp_fdep_q    <= 1'b0; gp_bary_q <= 1'b0;
                  gp_pcoord_q  <= 1'b0;
                  gp_has_vs_q  <= 1'b0; gp_has_fs_q <= 1'b0;
                  gp_cur_fs_q  <= 1'b0;
                  gp_ph_q      <= 5'd1; state_q <= StGpRd;
                end
              end
              5'd1: begin  // stage0: VERTEX, or FRAGMENT when stageCount==2
                if (stg_word_q == 32'd1) begin
                  gp_has_vs_q <= 1'b1; gp_cur_fs_q <= 1'b0;
                  gp_ph_q <= 5'd2; state_q <= StGpRd;
                end else if ((stg_word_q == 32'h10) &&
                             (gp_scnt_q == 2'd2)) begin
                  gp_has_fs_q <= 1'b1; gp_cur_fs_q <= 1'b1;
                  gp_ph_q <= 5'd2; state_q <= StGpRd;
                end else begin
                  state_q <= StPipeFail;
                end
              end
              5'd2: begin  // stage0.module[31:0] -> VS or FS slot by type
                if (gp_cur_fs_q) gp_mod1_q[31:0] <= stg_word_q;
                else             gp_mod0_q[31:0] <= stg_word_q;
                gp_ph_q <= 5'd3; state_q <= StGpRd;
              end
              5'd3: begin  // stage0.module[63:32]
                if (gp_cur_fs_q) gp_mod1_q[63:32] <= stg_word_q;
                else             gp_mod0_q[63:32] <= stg_word_q;
                gp_ph_q <= (gp_scnt_q == 2'd1) ? 5'd7 : 5'd4;
                state_q <= StGpRd;
              end
              5'd4: begin  // stage1: the stage type not yet seen
                if ((stg_word_q == 32'd1) && !gp_has_vs_q) begin
                  gp_has_vs_q <= 1'b1; gp_cur_fs_q <= 1'b0;
                  gp_ph_q <= 5'd5; state_q <= StGpRd;
                end else if ((stg_word_q == 32'h10) && !gp_has_fs_q) begin
                  gp_has_fs_q <= 1'b1; gp_cur_fs_q <= 1'b1;
                  gp_ph_q <= 5'd5; state_q <= StGpRd;
                end else begin
                  state_q <= StPipeFail;
                end
              end
              5'd5: begin  // stage1.module[31:0] -> VS or FS slot by type
                if (gp_cur_fs_q) gp_mod1_q[31:0] <= stg_word_q;
                else             gp_mod0_q[31:0] <= stg_word_q;
                gp_ph_q <= 5'd6; state_q <= StGpRd;
              end
              5'd6: begin  // stage1.module[63:32]
                if (gp_cur_fs_q) gp_mod1_q[63:32] <= stg_word_q;
                else             gp_mod0_q[63:32] <= stg_word_q;
                gp_ph_q <= 5'd7; state_q <= StGpRd;
              end
              5'd7: begin  // pVertexInputState presence
                if (stg_word_q == 32'h0) state_q <= StPipeFail;
                else begin gp_ph_q <= 5'd8; state_q <= StGpRd; end
              end
              5'd8: begin  // vertexBindingDescriptionCount (0..16)
                // 0 is legal (a gl_VertexIndex-only VS): the ARRAY
                // stages no elements, the next word is the attr count
                if (stg_word_q > 32'd16)
                  state_q <= StPipeFail;
                else begin
                  gp_nbind_q <= 5'(stg_word_q);
                  gp_i_q     <= '0;
                  gp_ph_q    <= (stg_word_q == 32'h0) ? 5'd12 : 5'd9;
                  state_q    <= StGpRd;
                end
              end
              5'd9: begin  // binding index (<16)
                if (stg_word_q > 32'd15) state_q <= StPipeFail;
                else begin
                  gp_bnd_q[gp_i_q[3:0]][20]    <= 1'b1;
                  gp_bnd_q[gp_i_q[3:0]][19:16] <= stg_word_q[3:0];
                  gp_ph_q <= 5'd10; state_q <= StGpRd;
                end
              end
              5'd10: begin // stride
                gp_bnd_q[gp_i_q[3:0]][15:0] <= stg_word_q[15:0];
                gp_ph_q <= 5'd11; state_q <= StGpRd;
              end
              6'd11: begin // inputRate: VERTEX(0)/INSTANCE(1)
                if (stg_word_q > 32'd1) begin
                  state_q <= StPipeFail;
                end else begin
                  gp_bnd_q[gp_i_q[3:0]][21] <= stg_word_q[0];
                  gp_i_q  <= gp_i_q + 5'd1;
                  gp_ph_q <= (gp_i_q + 5'd1 >= gp_nbind_q)
                             ? 6'd12 : 6'd9;
                  state_q <= StGpRd;
                end
              end
              5'd12: begin // vertexAttributeDescriptionCount (0..8)
                // 0 is legal: no attribute gather, the VS sees only
                // builtins (gl_VertexIndex / gl_InstanceIndex)
                if (stg_word_q > 32'd16)
                  state_q <= StPipeFail;
                else begin
                  gp_nattr_q <= stg_word_q[4:0];
                  gp_i_q     <= '0;
                  gp_ph_q    <= (stg_word_q == 32'h0) ? 5'd17 : 5'd13;
                  state_q    <= StGpRd;
                end
              end
              5'd13: begin // location (<16)
                if (stg_word_q > 32'd15) state_q <= StPipeFail;
                else begin
                  gp_atr_q[gp_i_q[3:0]][31]    <= 1'b1;
                  gp_atr_q[gp_i_q[3:0]][27:24] <= stg_word_q[3:0];
                  gp_ph_q <= 5'd14; state_q <= StGpRd;
                end
              end
              5'd14: begin // binding (<16)
                if (stg_word_q > 32'd15) state_q <= StPipeFail;
                else begin
                  gp_atr_q[gp_i_q[3:0]][23:20] <= stg_word_q[3:0];
                  gp_ph_q <= 5'd15; state_q <= StGpRd;
                end
              end
              5'd15: begin // format
                if (!f_vattr_ok(stg_word_q)) state_q <= StPipeFail;
                else begin
                  gp_atr_q[gp_i_q[3:0]][19:12] <= stg_word_q[7:0];
                  gp_ph_q <= 5'd16; state_q <= StGpRd;
                end
              end
              5'd16: begin // offset (<2048)
                if (stg_word_q > 32'd2047) begin
                  state_q <= StPipeFail;
                end else begin
                  gp_atr_q[gp_i_q[3:0]][11:0] <= stg_word_q[11:0];
                  gp_i_q  <= gp_i_q + 5'd1;
                  gp_ph_q <= (gp_i_q + 5'd1 >= gp_nattr_q)
                             ? 5'd17 : 5'd13;
                  state_q <= StGpRd;
                end
              end
              5'd17: begin // pInputAssemblyState presence
                if (stg_word_q == 32'h0) state_q <= StPipeFail;
                else begin gp_ph_q <= 5'd18; state_q <= StGpRd; end
              end
              6'd18: begin // topology: POINT, LINE_LIST/STRIP, TRIANGLE_*
                if (stg_word_q > 32'd5)
                  state_q <= StPipeFail;
                else begin
                  gp_top_q <= stg_word_q[7:0];
                  gp_ph_q  <= 6'd61; state_q <= StGpRd;
                end
              end
              6'd61: begin // primitiveRestartEnable (VkBool32)
                gp_re_q  <= (stg_word_q != 32'h0);
                gp_ph_q  <= 6'd46; state_q <= StGpRd;
              end
              // ---- static viewport/scissor (staged order: state pres,
              // viewportCount, pViewports count, 6 VkViewport words,
              // scissorCount, pScissors count, 4 VkRect2D words).  The
              // array-count keeps are 0 when the pointers are NULL —
              // legal only for the matching dynamic state.
              6'd46: begin // pViewportState presence (optional)
                gp_vpp_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= (stg_word_q == 32'h0) ? 6'd19 : 6'd47;
                state_q  <= StGpRd;
              end
              6'd47: begin // viewportCount (<= maxViewports = 16)
                if (stg_word_q > 32'd16) state_q <= StPipeFail;
                else begin
                  gp_vp_cnt_q <= stg_word_q[4:0];
                  gp_ph_q <= 6'd48; state_q <= StGpRd;
                end
              end
              6'd48: begin // pViewports element count: 0 -> dynamic
                if (stg_word_q == 32'h0) begin
                  gp_vp_n_q <= 5'd0;
                  gp_ph_q  <= 6'd55; state_q <= StGpRd;
                end else if (stg_word_q > 32'd16) begin
                  state_q <= StPipeFail;
                end else begin
                  gp_vpa_q  <= 1'b1;
                  gp_vp_n_q <= stg_word_q[4:0];
                  gp_vp_i_q <= 4'd0;
                  gp_ph_q   <= 6'd49; state_q <= StGpRd;
                end
              end
              // VkViewport[6] per element: gp_vp_i_q walks the array and
              // gp_ph_q-49 the field.  Element 0 also lands in gp_vp_q so
              // the single-viewport w34..39 words stay bit-identical.
              6'd49, 6'd50, 6'd51, 6'd52, 6'd53, 6'd54: begin
                gp_vp_arr_q[gp_vp_i_q][3'(gp_ph_q - 6'd49)] <= stg_word_q;
                if (gp_vp_i_q == 4'd0)
                  gp_vp_q[3'(gp_ph_q - 6'd49)] <= stg_word_q;
                if (gp_ph_q == 6'd54) begin
                  if ({1'b0, gp_vp_i_q} + 5'd1 < gp_vp_n_q) begin
                    gp_vp_i_q <= gp_vp_i_q + 4'd1;
                    gp_ph_q   <= 6'd49;
                  end else begin
                    gp_ph_q <= 6'd55;
                  end
                end else begin
                  gp_ph_q <= gp_ph_q + 6'd1;
                end
                state_q <= StGpRd;
              end
              6'd55: begin // scissorCount (<= maxViewports = 16)
                if (stg_word_q > 32'd16) state_q <= StPipeFail;
                else begin
                  gp_sc_cnt_q <= stg_word_q[4:0];
                  gp_ph_q <= 6'd56; state_q <= StGpRd;
                end
              end
              6'd56: begin // pScissors element count: 0 -> dynamic
                if (stg_word_q == 32'h0) begin
                  gp_sc_n_q <= 5'd0;
                  gp_ph_q  <= 6'd19; state_q <= StGpRd;
                end else if (stg_word_q > 32'd16) begin
                  state_q <= StPipeFail;
                end else begin
                  gp_sca_q  <= 1'b1;
                  gp_sc_n_q <= stg_word_q[4:0];
                  gp_sc_i_q <= 4'd0;
                  gp_ph_q   <= 6'd57; state_q <= StGpRd;
                end
              end
              // VkRect2D[4] per element: gp_sc_i_q walks the array.
              // Element 0 also lands in gp_sc_q for the w40..43 words.
              6'd57, 6'd58, 6'd59, 6'd60: begin
                gp_sc_arr_q[gp_sc_i_q][2'(gp_ph_q - 6'd57)] <= stg_word_q;
                if (gp_sc_i_q == 4'd0)
                  gp_sc_q[2'(gp_ph_q - 6'd57)] <= stg_word_q;
                if (gp_ph_q == 6'd60) begin
                  if ({1'b0, gp_sc_i_q} + 5'd1 < gp_sc_n_q) begin
                    gp_sc_i_q <= gp_sc_i_q + 4'd1;
                    gp_ph_q   <= 6'd57;
                  end else begin
                    gp_ph_q <= 6'd19;
                  end
                end else begin
                  gp_ph_q <= gp_ph_q + 6'd1;
                end
                state_q <= StGpRd;
              end
              5'd19: begin // pRasterizationState presence
                if (stg_word_q == 32'h0) state_q <= StPipeFail;
                else begin gp_ph_q <= 7'd68; state_q <= StGpRd; end
              end
              7'd68: begin // depthClampEnable
                gp_dcl_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd85; state_q <= StGpRd;
              end
              7'd85: begin // rasterizerDiscardEnable
                gp_rsd_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd84; state_q <= StGpRd;
              end
              7'd84: begin // VkPolygonMode: FILL=0 LINE=1 POINT=2 (stored raw)
                if (stg_word_q > 32'd2) state_q <= StPipeFail;
                else begin
                  gp_poly_q <= stg_word_q[1:0];
                  gp_ph_q   <= 5'd20; state_q <= StGpRd;
                end
              end
              5'd20: begin // cullMode (FRONT|BACK bits only)
                if (stg_word_q > 32'd3) state_q <= StPipeFail;
                else begin
                  gp_cull_q <= stg_word_q[1:0];
                  gp_ph_q   <= 5'd21; state_q <= StGpRd;
                end
              end
              6'd21: begin // frontFace (CCW=1)
                if (stg_word_q > 32'd1) state_q <= StPipeFail;
                else begin
                  // VkFrontFace is CCW=0/CW=1; the ObjPay bit is the
                  // semantic front_ccw flag (1 = counter-clockwise)
                  gp_ff_q <= !stg_word_q[0];
                  gp_ph_q <= 7'd64; state_q <= StGpRd;
                end
              end
              7'd64: begin // depthBiasEnable
                gp_dbe_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd65; state_q <= StGpRd;
              end
              7'd65: begin // depthBiasConstantFactor
                gp_dbc_q <= stg_word_q;
                gp_ph_q  <= 7'd66; state_q <= StGpRd;
              end
              7'd66: begin // depthBiasClamp
                gp_dbk_q <= stg_word_q;
                gp_ph_q  <= 7'd67; state_q <= StGpRd;
              end
              7'd67: begin // depthBiasSlopeFactor
                gp_dbs_q <= stg_word_q;
                gp_ph_q  <= 7'd97; state_q <= StGpRd;
              end
              7'd97: begin // lineWidth (last VkPipelineRasterizationStateCreateInfo member)
                gp_lw_q  <= stg_word_q;
                gp_ph_q  <= 7'd92; state_q <= StGpRd;
              end
              7'd92: begin // pMultisampleState presence (optional)
                gp_ph_q <= (stg_word_q == 32'h0) ? 6'd22 : 7'd93;
                state_q <= StGpRd;
              end
              7'd93: begin // rasterizationSamples (VK_SAMPLE_COUNT_*_BIT)
                if (stg_word_q == 32'd1) begin
                  gp_msaa_q <= 2'd0; gp_ph_q <= 7'd94; state_q <= StGpRd;
                end else if (stg_word_q == 32'd2) begin
                  gp_msaa_q <= 2'd1; gp_ph_q <= 7'd94; state_q <= StGpRd;
                end else if (stg_word_q == 32'd4) begin
                  gp_msaa_q <= 2'd2; gp_ph_q <= 7'd94; state_q <= StGpRd;
                end else state_q <= StPipeFail;
              end
              7'd94: begin // sampleShadingEnable
                gp_ssh_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd95; state_q <= StGpRd;
              end
              7'd95: begin // alphaToCoverageEnable
                gp_a2c_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd96; state_q <= StGpRd;
              end
              7'd96: begin // alphaToOneEnable
                gp_a2o_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 6'd22; state_q <= StGpRd;
              end
              6'd22: begin // pDepthStencilState presence (optional)
                gp_ph_q <= (stg_word_q == 32'h0) ? 6'd27 : 6'd23;
                state_q <= StGpRd;
              end
              6'd23: begin // depthTestEnable
                gp_dte_q <= |stg_word_q;
                gp_ph_q  <= 6'd24; state_q <= StGpRd;
              end
              6'd24: begin // depthWriteEnable
                gp_dwr_q <= |stg_word_q;
                gp_ph_q  <= 6'd25; state_q <= StGpRd;
              end
              6'd25: begin // depthCompareOp (NEVER..ALWAYS 0..7)
                if (stg_word_q > 32'd7) state_q <= StPipeFail;
                else begin
                  gp_dcmp_q <= stg_word_q[2:0];
                  gp_ph_q   <= 7'd86; state_q <= StGpRd;
                end
              end
              7'd86: begin // depthBoundsTestEnable
                gp_dbn_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 6'd26; state_q <= StGpRd;
              end
              6'd26: begin // stencilTestEnable
                gp_sten_q <= |stg_word_q;
                gp_ph_q   <= 7'd69; state_q <= StGpRd;
              end
              7'd69, 7'd70, 7'd71, 7'd72, 7'd76, 7'd77, 7'd78, 7'd79: begin
                // stencil ops, front then back: fail, pass, depthFail, compare
                if (stg_word_q > 32'd7) state_q <= StPipeFail;
                else begin
                  if (gp_ph_q == 7'd69) gp_sff_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd70) gp_sfp_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd71) gp_sfd_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd72) gp_sfc_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd76) gp_sbf_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd77) gp_sbp_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd78) gp_sbd_q <= stg_word_q[2:0];
                  if (gp_ph_q == 7'd79) gp_sbc_q <= stg_word_q[2:0];
                  gp_ph_q <= (gp_ph_q == 7'd79) ? 7'd80 : gp_ph_q + 7'd1;
                  state_q <= StGpRd;
                end
              end
              7'd73, 7'd74, 7'd75, 7'd80, 7'd81, 7'd82: begin
                // compareMask, writeMask, reference
                if (gp_ph_q == 7'd73) gp_sfm_q <= stg_word_q[7:0];
                if (gp_ph_q == 7'd74) gp_sfw_q <= stg_word_q[7:0];
                if (gp_ph_q == 7'd75) gp_sfr_q <= stg_word_q[7:0];
                if (gp_ph_q == 7'd80) gp_sbm_q <= stg_word_q[7:0];
                if (gp_ph_q == 7'd81) gp_sbw_q <= stg_word_q[7:0];
                if (gp_ph_q == 7'd82) gp_sbr_q <= stg_word_q[7:0];
                gp_ph_q <= (gp_ph_q == 7'd75) ? 7'd76 :
                           (gp_ph_q == 7'd82) ? 7'd87 : gp_ph_q + 7'd1;
                state_q <= StGpRd;
              end
              7'd87: begin // minDepthBounds
                gp_dbmin_q <= stg_word_q;
                gp_ph_q <= 7'd88; state_q <= StGpRd;
              end
              7'd88: begin // maxDepthBounds
                gp_dbmax_q <= stg_word_q;
                gp_ph_q <= 6'd27; state_q <= StGpRd;
              end
              6'd27: begin // pColorBlendState presence (optional)
                gp_ph_q <= (stg_word_q == 32'h0) ? 6'd41 : 7'd89;
                state_q <= StGpRd;
              end
              7'd89: begin // logicOpEnable
                gp_loe_q <= (stg_word_q != 32'h0);
                gp_ph_q  <= 7'd90; state_q <= StGpRd;
              end
              7'd90: begin // logicOp (CLEAR..SET)
                if (stg_word_q > 32'd15) state_q <= StPipeFail;
                else begin
                  gp_lop_q <= stg_word_q[3:0];
                  gp_ph_q  <= 6'd28; state_q <= StGpRd;
                end
              end
              6'd28: begin // attachmentCount (0..8)
                if (stg_word_q > 32'd8) begin
                  state_q <= StPipeFail;
                end else begin
                  gp_natt_q <= stg_word_q[3:0];
                  gp_i_q    <= '0;
                  gp_ph_q   <= (stg_word_q == 32'h0) ? 6'd37 : 6'd29;
                  state_q   <= StGpRd;
                end
              end
              // per-attachment {en, srcC, dstC, opC, srcA, dstA,
              // opA, mask} -> gp_blend_q packed as apu_rast_blend_t
              6'd29: begin // blendEnable
                gp_blend_q[gp_i_q[2:0]][0] <= |stg_word_q;
                gp_ph_q <= 6'd30; state_q <= StGpRd;
              end
              6'd30: begin // srcColorBlendFactor (0..14)
                if (stg_word_q > 32'd14) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][5:1] <= stg_word_q[4:0];
                  gp_ph_q <= 6'd31; state_q <= StGpRd;
                end
              end
              6'd31: begin // dstColorBlendFactor
                if (stg_word_q > 32'd14) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][10:6] <= stg_word_q[4:0];
                  gp_ph_q <= 6'd32; state_q <= StGpRd;
                end
              end
              6'd32: begin // colorBlendOp (0..4)
                if (stg_word_q > 32'd4) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][13:11] <= stg_word_q[2:0];
                  gp_ph_q <= 6'd33; state_q <= StGpRd;
                end
              end
              6'd33: begin // srcAlphaBlendFactor
                if (stg_word_q > 32'd14) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][18:14] <= stg_word_q[4:0];
                  gp_ph_q <= 6'd34; state_q <= StGpRd;
                end
              end
              6'd34: begin // dstAlphaBlendFactor
                if (stg_word_q > 32'd14) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][23:19] <= stg_word_q[4:0];
                  gp_ph_q <= 6'd35; state_q <= StGpRd;
                end
              end
              6'd35: begin // alphaBlendOp
                if (stg_word_q > 32'd4) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][26:24] <= stg_word_q[2:0];
                  gp_ph_q <= 6'd36; state_q <= StGpRd;
                end
              end
              6'd36: begin // colorWriteMask (RGBA bits)
                if (stg_word_q > 32'd15) state_q <= StPipeFail;
                else begin
                  gp_blend_q[gp_i_q[2:0]][30:27] <= stg_word_q[3:0];
                  gp_i_q  <= gp_i_q + 4'd1;
                  gp_ph_q <= (gp_i_q + 4'd1 >= 4'(gp_natt_q))
                             ? 6'd37 : 6'd29;
                  state_q <= StGpRd;
                end
              end
              6'd37, 6'd38, 6'd39, 6'd40: begin // blendConstants[0..3]
                gp_bconst_q[gp_ph_q - 6'd37] <= stg_word_q;
                gp_ph_q <= gp_ph_q + 6'd1;
                state_q <= StGpRd;
              end
              6'd41: begin // pDynamicState presence (optional)
                gp_ph_q <= (stg_word_q == 32'h0) ? 6'd44 : 6'd42;
                state_q <= StGpRd;
              end
              6'd42: begin // dynamicStateCount
                gp_ndyn_q <= stg_word_q[7:0];
                gp_i_q    <= '0;
                gp_ph_q   <= (stg_word_q == 32'h0) ? 6'd44 : 6'd43;
                state_q   <= StGpRd;
              end
              6'd43: begin // Vulkan 1.0/1.3/1.4 VkDynamicState ids ->
                          // 24-bit per-field mask (gp_dynmask_q) + legacy bits
                case (stg_word_q)
                  32'd0:          begin gp_vpdyn_q <= 1'b1; gp_dynmask_q[0]  <= 1'b1; end
                  32'd1:          begin gp_scdyn_q <= 1'b1; gp_dynmask_q[1]  <= 1'b1; end
                  32'd2:          gp_dynmask_q[2]  <= 1'b1; // LINE_WIDTH
                  32'd3:          gp_dynmask_q[3]  <= 1'b1; // DEPTH_BIAS
                  32'd4:          begin gp_bcdyn_q <= 1'b1; gp_dynmask_q[4]  <= 1'b1; end
                  32'd5:          gp_dynmask_q[5]  <= 1'b1; // DEPTH_BOUNDS
                  32'd6:          gp_dynmask_q[6]  <= 1'b1; // STENCIL_COMPARE_MASK
                  32'd7:          gp_dynmask_q[7]  <= 1'b1; // STENCIL_WRITE_MASK
                  32'd8:          gp_dynmask_q[8]  <= 1'b1; // STENCIL_REFERENCE
                  32'd1000267000: gp_dynmask_q[9]  <= 1'b1; // CULL_MODE
                  32'd1000267001: gp_dynmask_q[10] <= 1'b1; // FRONT_FACE
                  32'd1000267002: gp_dynmask_q[11] <= 1'b1; // PRIMITIVE_TOPOLOGY
                  32'd1000267003: begin gp_vpdyn_q <= 1'b1; gp_dynmask_q[0]  <= 1'b1; end
                  32'd1000267004: begin gp_scdyn_q <= 1'b1; gp_dynmask_q[1]  <= 1'b1; end
                  32'd1000267005: gp_dynmask_q[12] <= 1'b1; // VERTEX_INPUT_BINDING_STRIDE
                  32'd1000267006: gp_dynmask_q[13] <= 1'b1; // DEPTH_TEST_ENABLE
                  32'd1000267007: gp_dynmask_q[14] <= 1'b1; // DEPTH_WRITE_ENABLE
                  32'd1000267008: gp_dynmask_q[15] <= 1'b1; // DEPTH_COMPARE_OP
                  32'd1000267009: gp_dynmask_q[16] <= 1'b1; // DEPTH_BOUNDS_TEST_ENABLE
                  32'd1000267010: gp_dynmask_q[17] <= 1'b1; // STENCIL_TEST_ENABLE
                  32'd1000267011: gp_dynmask_q[18] <= 1'b1; // STENCIL_OP
                  32'd1000377001: gp_dynmask_q[19] <= 1'b1; // RASTERIZER_DISCARD_ENABLE
                  32'd1000377002: gp_dynmask_q[20] <= 1'b1; // DEPTH_BIAS_ENABLE
                  32'd1000377004: gp_dynmask_q[21] <= 1'b1; // PRIMITIVE_RESTART_ENABLE
                  32'd1000259000: gp_dynmask_q[22] <= 1'b1; // LINE_STIPPLE
                  default: ;
                endcase
                gp_i_q  <= gp_i_q + 5'd1;
                gp_ph_q <= ({3'b0, gp_i_q} + 8'd1 >= gp_ndyn_q)
                           ? 6'd44 : 6'd43;
                state_q <= StGpRd;
              end
              6'd44: begin // layout id lo
                pl_layid_q[31:0] <= stg_word_q;
                gp_ph_q <= 6'd45; state_q <= StGpRd;
              end
              default: begin // 6'd45: layout id hi -> subpass keep word
                pl_layid_q[63:32] <= stg_word_q;
                gp_ph_q <= 7'd91; state_q <= StGpRd;
              end
              7'd91: begin // subpass (0..3): parked in aux[9:8], bounds
                          // the declared subpass the draw assembly
                          // matches against snap_q.subpass
                if (stg_word_q > 32'd3) state_q <= StPipeFail;
                else begin
                  gp_sp_q <= stg_word_q[1:0];
                  otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                               id: APU_VN_ID_TAG | gp_mod0_q,
                               kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                               ctx: ctx_i, default: '0};
                  ot_ret_q <= StGpModC;
                  state_q  <= StOtReq;
                end
              end
            endcase
          end
          // module LOOKUP completion -> the module's handle and
          // parked extent {chunk,words} feed a residency FILL, which
          // returns the scanned entry for the stage check
          StGpModL: begin
            otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                         id: APU_VN_ID_TAG |
                             (gp_st_q ? gp_mod1_q : gp_mod0_q),
                         kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                         ctx: ctx_i, default: '0};
            ot_ret_q <= StGpModC;
            state_q  <= StOtReq;
          end
          StGpModC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              $display("[DBG] gpmod st=%0d cid=%016x -> hnd=%08x ext=%08x chk=%04x nwd=%04x t=%0t",
                       gp_st_q, gp_st_q ? gp_mod1_q : gp_mod0_q,
                       ot_cpl_i.handle, ot_cpl_i.entry.aux[63:32],
                       ot_cpl_i.entry.aux[63:48], ot_cpl_i.entry.aux[47:32],
                       $time);
`endif
// pragma translate_on
              if (!gp_st_q) begin
                gp_mh0_q <= ot_cpl_i.handle;
                gp_mc0_q <= ot_cpl_i.entry.aux[63:32];
              end else begin
                gp_mh1_q <= ot_cpl_i.handle;
                gp_mc1_q <= ot_cpl_i.entry.aux[63:32];
              end
              sm_op_q    <= APU_SH_SM_FILL;
              sm_pin_q   <= 1'b0;
              sm_hnd_q   <= ot_cpl_i.handle;
              sm_chunk_q <= ot_cpl_i.entry.aux[63:48];
              sm_words_q <= ot_cpl_i.entry.aux[47:32];
              sm_ret_q   <= StGpFillC;
              state_q    <= StSmReq;
            end
          end
          // FILL cpl: entry.em gates the stage (VS then FS) — the
          // slot itself is just a residency cache line, not kept
          StGpFillC: begin
            if (sm_busy_q) begin
              state_q <= StSmReq;          // all slots pinned — retry
            end else if (!sm_ok_q ||
                         sm_entry_q.em !=
                            (gp_st_q ? 4'(APU_SH_EM_FRAGMENT)
                                     : 4'(APU_SH_EM_VERTEX))) begin
              state_q <= StPipeFail;
            end else begin
              if (gp_st_q) begin
                gp_fsm_q  <= sm_entry_q.in_mask;
                gp_late_q <= sm_entry_q.fs_late;
                gp_fdep_q <= sm_entry_q.fs_fdepth;
                gp_bary_q <= sm_entry_q.fs_bary;
                gp_pcoord_q <= sm_entry_q.fs_pcoord;
              end else begin
                // TP5: VS stage — capture the module's global-side-effect
                // flag; the draw record carries it to the rasteriser's
                // vertex-reuse enable
                gp_vsf_q  <= sm_entry_q.vs_sidefx;
                // lgpt: VS writes gl_PointSize -> VS-out record slot 9 is
                // fresh; the draw record carries it so the rasteriser may
                // size point primitives from it (else falls back to 1 px)
                gp_pts_q  <= sm_entry_q.vs_ptsz;
              end
              // keep the module materialized for the pipeline's
              // lifetime: an ObjTab pin makes a later module destroy
              // a zombie until pipeline retire UNPINs it
              otr_q    <= '{op: APU_OBJTAB_OP_PIN,
                           id: {32'h0, gp_st_q ? gp_mh1_q : gp_mh0_q},
                           kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StGpPinC;
              state_q  <= StOtReq;
            end
          end
          // PIN success -> next stage, then the pipeline-layout lookup
          StGpPinC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              gp_refs_q <= gp_refs_q + 2'd1;
              if (!gp_st_q && gp_has_fs_q) begin
                gp_st_q <= 1'b1;
                state_q <= StGpModL;
              end else begin
                otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                             id: APU_VN_ID_TAG | pl_layid_q,
                             kind: 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT),
                             ctx: ctx_i, default: '0};
                ot_ret_q <= StGpLayC;
                state_q  <= StOtReq;
              end
            end
          end
          StGpLayC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              pl_layh_q <= ot_cpl_i.handle;
              // 61-word ObjPay state block for the draw assembly —
              // w44..47 carry the per-stage module {handle,park},
              // w48..56 depth bias / stencil / depth bounds, and the
              // 8-colour-attachment extension appends blend states
              // for colour attachments 4..7 at w57..60 (w26..29 carry
              // attachments 0..3); w61 = dynamic mask, w62..69 = vertex
              // attributes 8..15, w70 = static lineWidth f32, w71 =
              // static vp/sc counts; a multi-viewport pipeline extends
              // the block to 240 words (w80..239 viewport/scissor arrays)
              opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                           words: {16'h0, gp_pay_words_w}, default: '0};
              op_ret_q <= StGpAlcC;
              state_q  <= StOpReq;
            end
          end
          StGpAlcC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= StPipeFail;
            end else begin
              op_base_q <= op_cpl_i.base;
              pay_i_q   <= '0;
              gp_pv_q   <= '0;
              gp_ps_q   <= '0;
              state_q   <= StGpPayW;
            end
          end
          StGpPayW: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'(pay_i_q),
                         wdata: gp_pay_w(pay_i_q[7:0]), default: '0};
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] vnf gpayw[%0d] @%04x = %08x (fsm=%02x top=%02x na=%0d nb=%0d cull=%0d ff=%0d) t=%0t",
                     pay_i_q, op_base_q + pay_i_q, gp_pay_w(pay_i_q[7:0]),
                     gp_fsm_q, gp_top_q, gp_nattr_q, gp_nbind_q,
                     gp_cull_q, gp_ff_q, $time);
`endif
// pragma translate_on
            op_ret_q <= StGpPayWd;
            state_q  <= StOpReq;
          end
          StGpPayWd: begin
            // step the multi-viewport stream cursor for the word just
            // written (w80..175 = 16 viewports x 6 fields) so the next
            // StGpPayW emits gp_vp_arr_q[gp_pv_q][gp_ps_q]
            if (pay_i_q >= 16'd80 && pay_i_q < 16'd176) begin
              if (gp_ps_q == 3'd5) begin
                gp_ps_q <= 3'd0;
                gp_pv_q <= gp_pv_q + 4'd1;
              end else begin
                gp_ps_q <= gp_ps_q + 3'd1;
              end
            end
            if (pay_i_q + 16'd1 >= gp_pay_words_w) begin
              // ObjTab ALLOC the pipeline object (id = this element's
              // out id); aux writes follow on the completion
              otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                         id: blob_id_q,
                         kind: act_q.obj_kind,
                         parent_id: act_q.parent_qslot ==
                                    APU_VN_QSLOT_NONE
                                    ? 64'h0
                                    : {32'h0,
                                       hnd_q[int'(act_q.parent_qslot)]},
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StGpObjC;
              state_q  <= StOtReq;
            end else begin
              pay_i_q <= pay_i_q + 16'd1;
              state_q <= StGpPayW;
            end
          end
          StGpObjC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              // no object: free the ObjPay extent; the module pins
              // unwind at StGpUnr
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: op_base_q,
                           words: {16'h0, gp_pay_words_w}, default: '0};
              op_ret_q <= StGpUnr;
              state_q  <= StOpReq;
            end else begin
              hnd_pay_q    <= ot_cpl_i.handle;
              // aux[31:0] = {ObjPay block chunk[15:0], 6'h0, subpass[1:0],
              //              mvp[7], gfx=1[6], 6'h0} — aux[7] marks a
              //              multi-viewport block so vkDestroyPipeline
              //              frees all 240 words; the stage module
              // {handle,park} pairs live in block words 44..47
              auxlo_val_q  <= {16'(op_base_q[31:6]), 6'h0, gp_sp_q,
                               gp_mvp_w, 1'b1, 6'h0};
              auxlo_mask_q <= 32'hFFFF_FFFF;
              auxlo_ret_q  <= StGpAuxH;
              state_q      <= StAuxLo;
            end
          end
          StGpAuxH: begin
            // aux[63:32] = pipeline-layout handle {gen,slot} — the
            // compute convention the dispatch chain already reads
            auxhi_val_q <= pl_layh_q;
            auxhi_ret_q <= StPipeAuxHiC;
            state_q     <= StAuxSet;
          end
          // unwind ObjTab module pins taken by this element (the
          // ObjPay extent, if any, was already freed at StGpObjC)
          StGpUnr: begin
            if (gp_refs_q == 2'd0) begin
              if (!pl_errv_q) begin
                pl_errv_q <= 1'b1;
                result_q  <= APU_VK_ERROR_UNKNOWN;
              end
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end else begin
              otr_q    <= '{op: APU_OBJTAB_OP_UNPIN,
                           id: {32'h0, gp_refs_q == 2'd2
                                       ? gp_mh1_q : gp_mh0_q},
                           kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                           ctx: ctx_i, default: '0};
              gp_refs_q <= gp_refs_q - 2'd1;
              ot_ret_q  <= StGpUnr;
              state_q   <= StOtReq;
            end
          end
          StPipeH1: begin
            pl_modid_q[31:0] <= stg_word_q;
            stg_i_q <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeH2;
            state_q   <= StStgRd;
          end
          StPipeH2: begin
            pl_modid_q[63:32] <= stg_word_q;
            stg_i_q <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeH3;
            state_q   <= StStgRd;
          end
          StPipeH3: begin
            pl_spec_q <= stg_word_q != 32'h0;
            stg_i_q <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeH4;
            state_q   <= StStgRd;
          end
          StPipeH4: begin
            // no specialization: this word is the layout id low half.
            // a live pSpecializationInfo starts with mapEntryCount.
            if (!pl_spec_q) begin
              pl_layid_q[31:0] <= stg_word_q;
              pl_sn_q   <= '0;
              pl_specb_q <= '0;
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= StPipeLay0;
              state_q   <= StStgRd;
            end else if (stg_word_q > 32'd32) begin
              state_q <= StPipeFail;
            end else begin
              pl_sn_q   <= stg_word_q[5:0];
              pl_si_q   <= '0;
              pl_specb_q <= '0;
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= stg_word_q == 32'h0 ? StPipeSpDs0
                                               : StPipeSpId;
              state_q   <= StStgRd;
            end
          end
          StPipeSpId: begin
            // pl_si_q < pl_sn_q <= 32 (StPipeH4): a 5-bit index
            pl_sid_q[pl_si_q[4:0]] <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeSpOff;
            state_q   <= StStgRd;
          end
          StPipeSpOff: begin
            pl_soff_q[pl_si_q[4:0]] <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeSpSz0;
            state_q   <= StStgRd;
          end
          StPipeSpSz0: begin
            if (!(stg_word_q inside {32'd1, 32'd2, 32'd4, 32'd8})) begin
              state_q <= StPipeFail;
            end else begin
              pl_ssz_q[pl_si_q[4:0]] <= stg_word_q[3:0];
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= StPipeSpSz1;
              state_q   <= StStgRd;
            end
          end
          StPipeSpSz1: begin
            if (stg_word_q != 32'h0) begin
              state_q <= StPipeFail;
            end else begin
              pl_si_q   <= pl_si_q + 6'd1;
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= (pl_si_q + 6'd1 == pl_sn_q) ? StPipeSpDs0
                                                       : StPipeSpId;
              state_q   <= StStgRd;
            end
          end
          StPipeSpDs0: begin
            if (stg_word_q > 32'd64) begin
              state_q <= StPipeFail;
            end else begin
              pl_dn_q   <= 6'((stg_word_q + 32'd3) >> 2);
              pl_di_q   <= '0;
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= StPipeSpDs1;
              state_q   <= StStgRd;
            end
          end
          StPipeSpDs1: begin
            if (stg_word_q != 32'h0) begin
              state_q <= StPipeFail;
            end else begin
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= pl_dn_q == 6'd0 ? StPipeSpLay : StPipeSpDat;
              state_q   <= StStgRd;
            end
          end
          StPipeSpDat: begin
            // pl_di_q < pl_dn_q <= 16 (dataSize <= 64): a 4-bit index
            pl_data_q[pl_di_q[3:0]] <= stg_word_q;
            if (pl_di_q + 6'd1 == pl_dn_q) begin
              for (int i = 0; i < 32; i++) begin
                if (i < 32'(pl_sn_q)) begin
                  pl_sval_q[i]    <= pl_sval_next_w[i];
                  pl_sval_hi_q[i] <= pl_sval_hi_next_w[i];
                end
              end
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= StPipeSpLay;
              state_q   <= StStgRd;
            end else begin
              pl_di_q   <= pl_di_q + 6'd1;
              stg_i_q   <= stg_i_q + 1'b1;
              stg_ret_q <= StPipeSpDat;
              state_q   <= StStgRd;
            end
          end
          StPipeSpLay: begin
            pl_layid_q[31:0] <= stg_word_q;
            stg_i_q   <= stg_i_q + 1'b1;
            stg_ret_q <= StPipeLay0;
            state_q   <= StStgRd;
          end
          StPipeLay0: begin
            pl_layid_q[63:32] <= stg_word_q;
            begin
              // LOOKUP the shader module -> {gen,slot} handle plus
              // its parked pCode extent {chunk,words} in aux[63:32]
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | pl_modid_q,
                           kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StPipeModCpl;
              state_q  <= StOtReq;
            end
          end
          StPipeModCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              pl_modh_q <= ot_cpl_i.handle;
              pl_modc_q <= ot_cpl_i.entry.aux[63:32];
              // pin the module entry for the pipeline's lifetime —
              // a later vkDestroyShaderModule zombies it until this
              // pin releases at pipeline retire
              otr_q    <= '{op: APU_OBJTAB_OP_PIN,
                           id: {32'h0, ot_cpl_i.handle},
                           kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StPipeModPin;
              state_q  <= StOtReq;
            end
          end
          StPipeModPin: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              pl_pin_q <= 1'b1;
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                           id: APU_VN_ID_TAG | pl_layid_q,
                           kind: 6'(APU_VN_KIND_VK_PIPELINE_LAYOUT),
                           ctx: ctx_i, default: '0};
              ot_ret_q <= StPipeLayCpl;
              state_q  <= StOtReq;
            end
          end
          StPipeLayCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              pl_layh_q <= ot_cpl_i.handle;
              if (pl_sn_q != 6'd0) begin
                // {count, then id/lo/hi per entry}: 1 + 3*count words
                opr_q    <= '{op: APU_OBJPAY_OP_ALLOC,
                             words: 32'd1 + {25'h0, pl_sn_q, 1'b0}
                                    + {26'h0, pl_sn_q},
                             default: '0};
                op_ret_q <= StPipeSpAlc;
                state_q  <= StOpReq;
              end else begin
                // {handle, {chunk,words}, spec-key 0}
                opr_q    <= '{op: APU_OBJPAY_OP_ALLOC, words: 32'd3,
                             default: '0};
                op_ret_q <= StPipeAlcP;
                state_q  <= StOpReq;
              end
            end
          end
          StPipeSpAlc: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= StPipeFail;
            end else begin
              pl_specb_q <= op_cpl_i.base | 32'h8000_0000;
              op_base_q  <= op_cpl_i.base;
              pl_si_q    <= '0;
              opr_q      <= '{op: APU_OBJPAY_OP_WRITE,
                             addr: op_cpl_i.base,
                             wdata: {26'h0, pl_sn_q}, default: '0};
              op_ret_q   <= StPipeSpWn;
              state_q    <= StOpReq;
            end
          end
          StPipeSpWn: begin
            // seed the {id,lo,hi} writer: entry 0, id phase, offset 1
            pl_si_q  <= '0;
            pl_spw_q <= 2'd0;
            pl_spo_q <= 7'd1;
            state_q  <= StPipeSpWp;
          end
          StPipeSpWp: begin
            // one ObjPay word per visit: id / lo / hi of entry pl_si_q
            unique case (pl_spw_q)
              2'd0: opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                               addr: op_base_q + {25'h0, pl_spo_q},
                               wdata: pl_sid_q[pl_si_q[4:0]], default: '0};
              2'd1: opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                               addr: op_base_q + {25'h0, pl_spo_q},
                               wdata: pl_sval_q[pl_si_q[4:0]], default: '0};
              default: opr_q <= '{op: APU_OBJPAY_OP_WRITE,
                                  addr: op_base_q + {25'h0, pl_spo_q},
                                  wdata: pl_sval_hi_q[pl_si_q[4:0]],
                                  default: '0};
            endcase
            if (pl_spo_q == pl_spt_w) begin
              op_ret_q <= StPipeSpEnd;      // wrote hi of the last entry
            end else begin
              pl_spo_q <= pl_spo_q + 7'd1;
              if (pl_spw_q == 2'd2) begin
                pl_si_q  <= pl_si_q + 6'd1;
                pl_spw_q <= 2'd0;
              end else begin
                pl_spw_q <= pl_spw_q + 2'd1;
              end
              op_ret_q <= StPipeSpWp;
            end
            state_q <= StOpReq;
          end
          StPipeSpEnd: begin
            opr_q    <= '{op: APU_OBJPAY_OP_ALLOC, words: 32'd3,
                         default: '0};
            op_ret_q <= StPipeAlcP;
            state_q  <= StOpReq;
          end
          StPipeAlcP: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              state_q <= StPipeFail;
            end else begin
              op_base_q <= op_cpl_i.base;
              opr_q     <= '{op: APU_OBJPAY_OP_WRITE,
                            addr: op_cpl_i.base,
                            wdata: pl_modh_q, default: '0};
              op_ret_q  <= StPipeW1;
              state_q   <= StOpReq;
            end
          end
          StPipeW1: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'd1,
                         wdata: pl_modc_q, default: '0};
            op_ret_q <= StPipeW2;
            state_q  <= StOpReq;
          end
          StPipeW2: begin
            opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                         addr: op_base_q + 32'd2,
                         wdata: pl_specb_q, default: '0};
            op_ret_q <= StPipeAllocC;
            state_q  <= StOpReq;
          end
          // block parked -> ObjTab.ALLOC the pipeline object
          StPipeAllocC: begin
            otr_q <= '{op: APU_OBJTAB_OP_ALLOC,
                       id: blob_id_q,
                       kind: act_q.obj_kind,
                       parent_id: act_q.parent_qslot ==
                                  APU_VN_QSLOT_NONE
                                  ? 64'h0
                                  : {32'h0,
                                     hnd_q[int'(act_q.parent_qslot)]},
                       ctx: ctx_i, default: '0};
            ot_ret_q <= StPipeAuxC;
            state_q  <= StOtReq;
          end
          StPipeAuxC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              // no object: free the block, then StPipeFail unpins
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: op_base_q,
                           words: 32'd3, default: '0};
              op_ret_q <= StPipeFaux;
              state_q  <= StOpReq;
            end else begin
              hnd_pay_q <= ot_cpl_i.handle;
              // aux[31:0] = {ObjPay block chunk[15:0], 9'h0, gfx=0[6],
              //              6'h0}
              otr_q <= '{op: APU_OBJTAB_OP_SETAUX,
                         id: {32'h0, ot_cpl_i.handle},
                         kind: act_q.obj_kind,
                         mask: 32'hFFFF_FFFF,
                         value: {16'(op_base_q >> 6), 16'h0},
                         ctx: ctx_i, default: '0};
              ot_ret_q <= StPipeAuxCpl;
              state_q  <= StOtReq;
            end
          end
          StPipeFaux: state_q <= StPipeFail;   // block freed
          StPipeAuxCpl: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              state_q <= StPipeFail;
            end else begin
              // aux[63:32] = pipeline-layout handle {gen,slot}
              auxhi_val_q <= pl_layh_q;
              auxhi_ret_q <= StPipeAuxHiC;
              state_q     <= StAuxSet;
            end
          end
          StPipeAuxHiC: begin
            // element committed: the module pin(s) now belong to the
            // pipeline entry, not the in-flight create — clear so a
            // later element's StPipeFail cannot unpin them
            pl_pin_q <= 1'b0;
            gp_refs_q <= '0;
            blob_i_q <= blob_i_q + 16'd1;
            state_q  <= StBlobRd;
          end
          // failed element: first error + VK_NULL_HANDLE echo; the
          // ObjTab module pins taken so far unwind first (a compute
          // element holds at most one, a graphics element up to two)
          StPipeFail: begin
`ifdef G6LC_APU_DBG_LOST
// pragma translate_off
            $display("[DBG] pipefail: spec=%0d pin=%0d modh=%08x modid=%016x layid=%016x errv=%0d i=%0d/%0d t=%0t",
                     pl_spec_q, pl_pin_q, pl_modh_q, pl_modid_q,
                     pl_layid_q, pl_errv_q, blob_i_q, blob_n_q, $time);
// pragma translate_on
`endif
            if (!pre_gp_q && pl_pin_q) begin
              otr_q     <= '{op: APU_OBJTAB_OP_UNPIN,
                            id: {32'h0, pl_modh_q},
                            kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                            ctx: ctx_i, default: '0};
              pl_pin_q  <= 1'b0;
              ot_ret_q  <= StPipeFail;
              state_q   <= StOtReq;
            end else if (pre_gp_q && gp_refs_q != 2'd0) begin
              otr_q     <= '{op: APU_OBJTAB_OP_UNPIN,
                            id: {32'h0, gp_refs_q == 2'd2
                                        ? gp_mh1_q : gp_mh0_q},
                            kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                            ctx: ctx_i, default: '0};
              gp_refs_q <= gp_refs_q - 2'd1;
              ot_ret_q  <= StPipeFail;
              state_q   <= StOtReq;
            end else begin
              if (!pl_errv_q) begin
                pl_errv_q <= 1'b1;
                result_q  <= APU_VK_ERROR_UNKNOWN;
              end
              rep_null_mask_q[blob_i_q[4:0]] <= 1'b1;
              blob_i_q <= blob_i_q + 16'd1;
              state_q  <= StBlobRd;
            end
          end

          // ---- G3b-ii: retire continuations ----------------------------
          // vkDestroyShaderModule: RETIRE_LAZY completion — a pinned
          // module zombifies (the reply is already due: the handle is
          // dead, pipelines keep it materialized); an unpinned one
          // retired for real — free the pCode extent and drop shcore
          // residency
          StRetLazyC: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else if (ot_cpl_i.entry.pins != 8'h0) begin
              // zombie: extent + residency release rides the last
              // UNPIN's ZDONE (pipeline retire) or the RESET_CTX sweep
              state_q <= StRep;
            end else begin
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: 32'(ot_cpl_i.entry.aux[63:48]) << 6,
                           words: {16'h0, ot_cpl_i.entry.aux[47:32]},
                           default: '0};
              op_ret_q <= StRetModI;
              state_q  <= StOpReq;
            end
          end
          StRetModI: begin
            sm_op_q   <= APU_SH_SM_INVAL;
            sm_pin_q  <= 1'b0;
            sm_hnd_q  <= ret_mh_q;
            sm_ret_q  <= StRep;
            state_q   <= StSmReq;
          end
          // pipeline retire: block word 44 (gfx) / 0 (compute) carried
          // the first module handle; word 46 the second for graphics
          StRetPBR: begin
            ret_mh_q <= op_cpl_i.rdata;
            if (ret_gp_q) begin
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: ret_payb_q + 32'd46, default: '0};
              op_ret_q <= StRetPBR2;
              state_q  <= StOpReq;
            end else begin
              // compute pipeline: word[2] carries the spec-block key
              // (spec_base|0x8000_0000, 0 when unspecialized); read it
              // so retire can free the separate spec extent
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                           addr: ret_payb_q + 32'd2, default: '0};
              op_ret_q <= StRetPSW;
              state_q  <= StOpReq;
            end
          end
          StRetPBR2: begin
            ret_mh1_q <= op_cpl_i.rdata;
            otr_q     <= '{op: APU_OBJTAB_OP_RETIRE,
                          id: APU_VN_ID_TAG | op_q.q[
                              op_ret_w],
                          kind: act_q.obj_kind, default: '0};
            ot_ret_q  <= StRetPipeC;
            state_q   <= StOtReq;
          end
          // compute pipeline retire: word[2] spec-block key captured
          // (0 = unspecialized); now retire the pipeline object
          StRetPSW: begin
            ret_specb_q <= op_cpl_i.rdata;
            otr_q    <= '{op: APU_OBJTAB_OP_RETIRE,
                         id: APU_VN_ID_TAG | op_q.q[
                             op_ret_w],
                         kind: act_q.obj_kind, default: '0};
            ot_ret_q <= StRetPipeC;
            state_q  <= StOtReq;
          end
          // pipeline object dead: release the module pin(s); a ZDONE
          // cpl means the module was a zombie — free its parked
          // extent and INVAL its residency before continuing
          StRetPipeC: begin
`ifdef G6LC_APU_DBG_LOST
// pragma translate_off
            $display("[DBG] retpipec: st=%0d frm=%0d t=%0t",
                     ot_cpl_i.status, dbg_frm_q, $time);
// pragma translate_on
`endif
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= err_of(ot_cpl_i.status);
              state_q  <= StRep;
            end else begin
              unp_ret_q <= StRetPNext;
              state_q   <= StRetUnp;
            end
          end
          StRetUnp: begin
`ifdef G6LC_APU_DBG_LOST
// pragma translate_off
            $display("[DBG] retunp: mh=%08x uret=%0d frm=%0d t=%0t",
                     ret_mh_q, unp_ret_q, dbg_frm_q, $time);
// pragma translate_on
`endif
            otr_q    <= '{op: APU_OBJTAB_OP_UNPIN,
                         id: {32'h0, ret_mh_q},
                         kind: 6'(APU_VN_KIND_VK_SHADER_MODULE),
                         default: '0};
            ot_ret_q <= StRetUnpC;
            state_q  <= StOtReq;
          end
          StRetUnpC: begin
            if (ot_cpl_i.status == APU_OBJTAB_ZDONE) begin
              // last pin: the zombie module just retired — its cpl
              // entry carries the parked pCode extent
              opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: 32'(ot_cpl_i.entry.aux[63:48]) << 6,
                           words: {16'h0, ot_cpl_i.entry.aux[47:32]},
                           default: '0};
              op_ret_q <= StRetUnpF;
              state_q  <= StOpReq;
            end else begin
              state_q <= unp_ret_q;
            end
          end
          StRetUnpF: begin
            sm_op_q   <= APU_SH_SM_INVAL;
            sm_pin_q  <= 1'b0;
            sm_hnd_q  <= ret_mh_q;
            sm_ret_q  <= StRetUnpI;
            state_q   <= StSmReq;
          end
          StRetUnpI: state_q <= unp_ret_q;
          StRetPNext: begin
`ifdef G6LC_APU_DBG_LOST
// pragma translate_off
            $display("[DBG] retpnext: gp=%0d mh1=%08x frm=%0d t=%0t",
                     ret_gp_q, ret_mh1_q, dbg_frm_q, $time);
// pragma translate_on
`endif
            if (ret_gp_q) begin
              if (ret_mh1_q != 32'h0) begin
                ret_mh_q  <= ret_mh1_q;
                unp_ret_q <= StRetPFree;
                state_q   <= StRetUnp;
              end else begin
                // VS-only pipeline: no fragment module was pinned
                state_q <= StRetPFree;
              end
            end else begin
              state_q <= StRetPSChk;
            end
          end
          // compute pipeline: free the specialization extent before
          // the pipeline block.  word[2] bit31 marks a parked spec
          // block; its word[0] holds the entry count, so the free
          // covers 1+3*count words ({count, id/lo/hi per entry})
          StRetPSChk: begin
            if (ret_specb_q[31]) begin
              opr_q    <= '{op: APU_OBJPAY_OP_READ,
                             addr: ret_specb_q & 32'h7FFF_FFFF,
                             default: '0};
              op_ret_q <= StRetPSRd;
              state_q  <= StOpReq;
            end else begin
              state_q <= StRetPFree;
            end
          end
          StRetPSRd: begin
            opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                           addr: ret_specb_q & 32'h7FFF_FFFF,
                           words: 32'd1 + {25'h0, op_cpl_i.rdata[5:0],
                                          1'b0}
                                  + {26'h0, op_cpl_i.rdata[5:0]},
                           default: '0};
            op_ret_q <= StRetPFree;
            state_q  <= StOpReq;
          end
          // module pins released: free the pipeline's ObjPay block
          StRetPFree: begin
            opr_q    <= '{op: APU_OBJPAY_OP_FREE,
                         addr: ret_payb_q,
                         words: {16'h0, ret_pw_q}, default: '0};
            op_ret_q <= StRep;
            state_q  <= StOpReq;
          end

          // ---- §9a: image create validation + mip walk -------------
          // imm: 1=imageType 2=format 3=w 4=h 5=depth 6=mipLevels
          //      7=arrayLayers 8=samples 9=tiling 10=usage 11=sharing
          // 1D: h=1,d=1,w<=4096.  2D: d=1, w/h<=4096.  3D: arrayLayers=1,
          // w/h/d<=256, depth stored as the layer count.
          StImgCk: begin
            if (f_img_fmt(op_q.imm[2]) == APU_IMG_FMT_NONE) begin
              result_q <= APU_VK_ERROR_FORMAT_NOT_SUPPORTED;
              state_q  <= StRep;
            end else if (!imgck_dimok_w ||
                         !img_smp_ok_w || !img_smp_dimok_w ||
                         op_q.imm[6] < 32'd1 ||
                         op_q.imm[6] > 32'(imgck_mcap_w) ||
                         !f_vn_usage_ok(op_q.imm[2], op_q.imm[9], op_q.imm[10])
                        ) begin
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              state_q  <= StRep;
            end else begin
              // mip-0 levelCount must not exceed the chain implied by
              // the extent (spec VU), and the walk seeds from imm
              imw_m_q   <= '0;
              imw_nm_q  <= 5'(op_q.imm[6]);
              imw_tgt_q <= 5'h1F;
              imw_acc_q <= '0;
              imw_w_q   <= 16'(op_q.imm[3]);
              imw_h_q   <= 16'(op_q.imm[4]);
              imw_fmt_q <= f_img_fmt(op_q.imm[2]);
              imw_smp_q <= img_smp_w;
              imw_ret_q <= StAllocGo;
              state_q   <= StImgMip;
            end
          end
          // one mip level per cycle; captures off/pitch/dims at imw_tgt_q
          StImgMip: begin
            if (imw_m_q == imw_tgt_q) begin
              imw_off_q <= imw_acc_q;
              imw_pit_q <= imw_pt_w;
              imw_wm_q  <= imw_wm_w;
              imw_hm_q  <= imw_hm_w;
            end
            if (imw_m_q + 5'd1 >= imw_nm_q) begin
              imw_lay_q <= imw_acc_q + imw_plane_w;
              state_q   <= imw_ret_q;
            end else begin
              imw_acc_q <= imw_acc_q + imw_plane_w;
              imw_m_q   <= imw_m_q + 5'd1;
            end
          end
          // image post-alloc: aux[63:32] = {usage,layers,mips,fmt}.
          // 3D stores depth in the layer field.  state[20:19] = imageType,
          // state[18:0] = layer_bytes>>6.
          StImgAuxH: begin
            // aux[53:45] keeps layers[8:0]; layers[11:9] moves to
            // state[23:21] in StImgState (12-bit maxImageArrayLayers).
            auxhi_val_q <= {10'(op_q.imm[10]), 9'(iml_ly_w),
                            5'(op_q.imm[6]),
                            f_img_fmt(op_q.imm[2])};
            auxhi_ret_q <= StImgState;
            state_q     <= StAuxSet;
          end
          StImgState: begin
            // state[25:24] = log2(samples); state[18:0] = layer_bytes>>6
            // where layer_bytes = samples * plane_bytes (the true
            // per-array-layer stride).  samples=0 collapses to the
            // single-sample packing.
            stv_val_q  <= {6'h0, img_smp_w, iml_ly_w[11:9],
                           op_q.imm[1][1:0],
                           19'((imw_lay_q << img_smp_w) >> 6)};
            // mask covers state[25:0]: samples[25:24] + layers[23:21]
            // + itype[20:19] + layer_bytes[18:0]; [31:26] stay 0.
            stv_mask_q <= 32'h03FF_FFFF;
            stv_ret_q  <= StRep;
            state_q    <= StStSet;
          end

          // ---- §12.3 C/5b: image-view create validation ----------------
          // ent_q = watched image entry.  imm: 1=viewType 2=format
          // 3..6=swizzle r/g/b/a 7=aspect 8=baseMip 9=levelCount
          // 10=baseLayer 11=layerCount (VK_REMAINING_* = all-ones)
          StImgVwCk: begin
            if (ivw_vdim_w == 3'd7 ||
                !f_view_compat(ent_q.state[20:19], ivw_vdim_w,
                               op_q.imm[10], ivw_ac_w, 32'(ivw_ilays_w)) ||
                !ivw_aspok_w ||
                op_q.imm[3] > 32'd6 || op_q.imm[4] > 32'd6 ||
                op_q.imm[5] > 32'd6 || op_q.imm[6] > 32'd6) begin
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              state_q  <= StRep;
            end else if (f_img_fmt(op_q.imm[2]) == APU_IMG_FMT_NONE ||
                         f_img_fmt(op_q.imm[2]) != ent_q.aux[39:32]) begin
              result_q <= APU_VK_ERROR_FORMAT_NOT_SUPPORTED;
              state_q  <= StRep;
            end else if (op_q.imm[8] >= 32'(ivw_imips_w) || ivw_lc_w == 32'h0 ||
                         op_q.imm[8] + ivw_lc_w > 32'(ivw_imips_w) ||
                         op_q.imm[10] >= 32'(ivw_ilays_w) || ivw_ac_w == 32'h0 ||
                         op_q.imm[10] + ivw_ac_w > 32'(ivw_ilays_w)) begin
              result_q <= APU_VK_ERROR_FORMAT_NOT_SUPPORTED;
              state_q  <= StRep;
            end else begin
              vw_lvl_q <= 4'(ivw_lc_w);
              vw_lay_q <= ivw_vdim_w == 3'd4 ? ivw_ilays_w :
                          ivw_vdim_w == 3'd5 ? 12'd6 : 12'(ivw_ac_w);
              state_q  <= StAllocGo;
            end
          end
          StImgVwAuxH: begin
            // aux[58:56]=dim [55:46]=layerCount[9:0] [45:36]=baseLayer[9:0]
            // [35:32]=levelCount; the high bits ride the former 5'h0 spare:
            // aux[63:62]=layerCount[11:10], aux[61]=baseLayer[10],
            // aux[60:59]=spare — low-field positions unchanged.
            auxhi_val_q <= {vw_lay_q[11:10], op_q.imm[10][10], 2'h0,
                            f_view_dim(op_q.imm[1]),
                            vw_lay_q[9:0], op_q.imm[10][9:0], vw_lvl_q};
            auxhi_ret_q <= StRep;
            state_q     <= StAuxSet;
          end

          // ---- §12.3 C/5b: sampler create --------------------------------
          // imm: 1=mag 2=min 3=mipmap 4..6=addrU/V/W 7=bias(f32)
          // 8=anisoEn 10=cmpEn 11=cmpOp 12=minLod 13=maxLod
          // 14=borderColor 15=unnormCoords
          StSamCk: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] vnf samck: ctype=%08x imm1=%0d imm2=%0d imm4=%0d imm14=%0d imm15=%0d t=%0t",
                     op_q.cmd_type, op_q.imm[1], op_q.imm[2], op_q.imm[4],
                     op_q.imm[14], op_q.imm[15], $time);
`endif
// pragma translate_on
            if (op_q.imm[1] > 32'd1 || op_q.imm[2] > 32'd1 ||
                op_q.imm[3] > 32'd1 || op_q.imm[8] > 32'd1 ||
                op_q.imm[11] > 32'd7 || op_q.imm[14] > 32'd5) begin
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              state_q  <= StRep;
            end else if (op_q.imm[4] > 32'd4 || op_q.imm[5] > 32'd4 ||
                         op_q.imm[6] > 32'd4 ||
                         (op_q.imm[15] != 32'h0 &&
                          (op_q.imm[1] != op_q.imm[2] ||
                           op_q.imm[3] != 32'h0 || op_q.imm[8] != 32'h0 ||
                           op_q.imm[10] != 32'h0 ||
                           (op_q.imm[4] != 32'd2 && op_q.imm[4] != 32'd3) ||
                           (op_q.imm[5] != 32'd2 && op_q.imm[5] != 32'd3)))) begin
              // unnormalized coords need mag==min, NEAREST mipmap, no
              // aniso/compare and CLAMP_TO_EDGE/BORDER U+V (Vulkan 1.0
              // VUIDs); MIRROR_CLAMP_TO_EDGE (4) stays admitted
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              state_q  <= StRep;
            end else begin
              // record +20..+27: word0 {mag[1:0],min[3:2],mm[4],
              // addrU[7:5],addrV[10:8],addrW[13:11],border[16:14],
              // {cmpEn,cmpOp}[20:17],unnorm[21]}; word1 {minLod[7:0](q4.4),
              // maxLod[15:8](q4.4),bias[24:16](sign+4.4)}
              sam_w0_q <= {10'h0, (op_q.imm[15] != 32'h0),
                           4'({op_q.imm[10][0], op_q.imm[11][2:0]}),
                           3'(op_q.imm[14]), 3'(op_q.imm[6]),
                           3'(op_q.imm[5]), 3'(op_q.imm[4]),
                           1'(op_q.imm[3]), 2'(op_q.imm[2]),
                           2'(op_q.imm[1])};
              sam_w1_q <= {7'h0,
                           {op_q.imm[7][31],
                            f_f32_q44({1'b0, op_q.imm[7][30:0]})},
                           f_f32_q44(op_q.imm[13]),
                           f_f32_q44(op_q.imm[12])};
              state_q <= StAllocGo;
            end
          end
          StSamAuxH: begin
            auxhi_val_q <= sam_w1_q;
            auxhi_ret_q <= StRep;
            state_q     <= StAuxSet;
          end

          // ---- §12.3 texel-buffer view create --------------------------
          // ent_q = buffer (2nd LOOKUP); op_q.imm[1]=format, q[2]=offset,
          // q[3]=range.  Mirror vn_golden vkCreateBufferView: the bound
          // extent min(buf.size, mem.size-bind_off) needs the bound
          // VkDeviceMemory, so capture the bind triple and READSLOT it —
          // the same second read StUpdBufCpl/StUpdMemCpl performs.
          StBufVwCk: begin
            if (ent_q.bind_mem[15:0] == APU_OBJTAB_SLOT_NONE) begin
              // unbound buffer -> no bound extent -> UNKNOWN
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              bvw_mslot_q <= ent_q.bind_mem[15:0];
              bvw_mgen_q  <= ent_q.bind_mem[31:16];
              bvw_boff_q  <= ent_q.bind_offset;
              bvw_bsz_q   <= ent_q.size;
              bvw_buf_q   <= hnd_q[op_ls1_w];
              bvw_did_q   <= f_img_fmt(op_q.imm[1]);
              otr_q    <= '{op: APU_OBJTAB_OP_READSLOT,
                            id: {48'h0, ent_q.bind_mem[15:0]},
                            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                            default: '0};
              ot_ret_q <= StBufVwMC;
              state_q  <= StOtReq;
            end
          end
          StBufVwMC: begin
            // ot_cpl_i.entry = bound VkDeviceMemory.  _buf_bound_size:
            // valid iff mem is a DEVICE_MEMORY whose gen still owns the
            // slot, mem.size fits u32 and bind_off <= mem.size — NO
            // UNBACKED gate (lazy type-1 memory is still bound).
            if (!bvw_memok_w) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else if (bvw_did_q == 8'hFF || bvw_off_w > bvw_ext_w ||
                         bvw_rng_w == 64'h0 || bvw_rng_w > (bvw_ext_w - bvw_off_w) || bvw_abad_w) begin
              result_q <= APU_VK_ERROR_FORMAT_NOT_SUPPORTED;
              state_q  <= StRep;
            end else begin
              bvw_off_q <= bvw_off_w[31:0];
              bvw_rng_q <= bvw_rng_w[31:0];
              state_q   <= StAllocGo;
            end
          end
          StBufVwAuxH: begin
            // aux[63:32] = device format id (model setauxhi(h, did))
            auxhi_val_q <= {24'h0, bvw_did_q};
            auxhi_ret_q <= StRep;
            state_q     <= StAuxSet;
          end

          // ---- §12.3 C/5b: vkGetImageSubresourceLayout -------------------
          // ent_q = image; imm: 0=aspect 1=mipLevel 2=arrayLayer.
          // Reply VkSubresourceLayout {offset,size,rowPitch,arrayPitch,
          // depthPitch} = 10 words of exec_w
          StImgSubRep: begin
            exec_w_q <= EXEC_W_ZERO;
            if (op_q.imm[0] != 32'd1 ||
                op_q.imm[1] >= 32'({27'h0, ent_q.aux[44:40]}) ||
                op_q.imm[2] >= 32'(img_ly_w)) begin
              result_q <= APU_VK_SUCCESS;   // out-of-range: zero layout
              state_q  <= StRep;
            end else begin
              exec_w_q[0*32 +: 32] <= imw_lay_off_w + imw_off_q;
              // size = this mip's bytes across all samples
              // (imw_plane_w<<samples); samples=0 -> single-sample.
              exec_w_q[2*32 +: 32] <= imw_plane_w << imw_smp_q;
              exec_w_q[4*32 +: 32] <= imw_pit_q;
              // arrayPitch/depthPitch are per-array-layer strides, so
              // they include the MSAA sample count (imw_lstride_w).
              exec_w_q[6*32 +: 32] <= imw_lstride_w;
              // 3D slices are stored as layers of a full mip chain, so
              // the slice stride is the layer stride.  1D/2D keep the
              // per-sample plane.
              exec_w_q[8*32 +: 32] <= ent_q.state[20:19] == 2'd2
                  ? imw_lstride_w : imw_plane_w;
              result_q <= APU_VK_SUCCESS;
              state_q  <= StRep;
            end
          end

          // ---- vkGetQueryPoolResults (ExecQueryRes) -------------------
          // ent_q is the queryPool (watch_q = 2nd LOOKUP).  StQryGo
          // validates flags/geometry/size and sizes the record; the walk
          // then reads each slot's availability word + counter words
          // with single-word OP_READ fetches (vnfront has no multi-
          // completion consume path, so READN is not used) and formats
          // u64 lo/hi pairs into exec_w_q for the generated REXBUF reply.
          // WAIT re-walks until every slot publishes availability.
          StQryGo: begin
            // counters per query: a statistics pool returns one u64 per
            // enabled statistic in spec order — the four implemented
            // bits {0,1,2,7} that cmdexec's StQryEndD compacts into
            // words[1..nc]; occlusion/timestamp return a single u64.
            gq_nc_q     <= 8'(gq_ncv_w);
            gq_packed_q <= 32'(gq_psz_w[31:0]);
            if ((gq_flags_q & ~32'hF) != 32'h0 ||
                (gq_ptype_q == 8'd2 && gq_flags_q[2])) begin
              result_q <= APU_VK_ERROR_FEATURE_NOT_PRESENT;
              exec_w_q[0*32 +: 32] <= 32'h0;
              state_q  <= StRep;
            end else if (gq_ptype_q > 8'd2 || gq_psz_w < {32'h0, gq_recb_w} ||
                         (gq_count_q > 32'd1 &&
                          (gq_flags_q[0] ? (gq_psz_w[2:0] != 3'h0)
                                         : (gq_psz_w[1:0] != 2'h0))) ||
                         64'({32'h0, gq_first_q}) + 64'(gq_count_q) >
                             64'(gq_pool_q) ||
                         gq_dsize_q < gq_need_w ||
                         gq_need_w > 64'(32'((APU_VN_EXEC_WORDS - 1) * 4))) begin
              result_q <= APU_VK_ERROR_VALIDATION_FAILED;
              exec_w_q[0*32 +: 32] <= 32'h0;
              state_q  <= StRep;
            end else begin
              exec_w_q <= EXEC_W_ZERO;
              exec_w_q[0*32 +: 32] <= gq_need_w[31:0];
              gq_needed_q <= gq_need_w[31:0];
              gq_ew_q     <= 32'd1;
              state_q     <= (gq_count_q == 32'h0) ? StQryEnd : StQryRd;
            end
          end
          // fetch slot word gq_rd_q of query (firstQuery+qi): word0 is
          // availability, words1..nc are the u32 counter deltas
          StQryRd: begin
            opr_q    <= '{op: APU_OBJPAY_OP_READ,
                          addr: gq_base_q +
                                ((gq_first_q + gq_qi_q) << 4) +
                                {27'h0, gq_rd_q},
                          default: '0};
            op_ret_q <= StQryRdC;
            state_q  <= StOpReq;
          end
          StQryRdC: begin
            if (op_cpl_i.status != APU_OBJPAY_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              if (gq_rd_q == 5'd0) begin
                gq_av_q <= op_cpl_i.rdata[0];
                if (op_cpl_i.rdata[0] == 1'b0)
                  gq_notready_q <= 1'b1;
              end else begin
                gq_ct_q[gq_rd_q - 5'd1] <= op_cpl_i.rdata;
              end
              if (32'(gq_rd_q) >= 32'(gq_nc_q)) begin
                state_q <= StQryFmt;
              end else begin
                gq_rd_q <= gq_rd_q + 5'd1;
                state_q <= StQryRd;
              end
            end
          end
          // emit the current query's record at exec_w_q[gq_ew_q..+recw):
          // nc counter values — u64 lo/hi pairs when 64_BIT (flags&1),
          // else u32 — plus the availability word (u64 [avail,0] or u32
          // [avail]) when flags&8, then zero pad to the packed stride.
          // Unavailable slots emit zeros.
          StQryFmt: begin
            if (gq_flags_q[0]) begin
              for (int k = 0; k < 4; k++) begin
                if (k < int'(gq_nc_q)) begin
                  exec_w_q[(gq_ew_q + 32'(2*k))*32 +: 32] <=
                      gq_av_q ? gq_ct_q[k] : 32'h0;
                  exec_w_q[(gq_ew_q + 32'(2*k) + 32'd1)*32 +: 32] <=
                      32'h0;
                end
              end
              if (gq_flags_q[3]) begin
                exec_w_q[(gq_ew_q + 32'(2)*32'(gq_nc_q))*32 +: 32] <=
                    gq_av_q ? 32'd1 : 32'd0;
                exec_w_q[(gq_ew_q + 32'(2)*32'(gq_nc_q) + 32'd1)*32 +: 32]
                    <= 32'h0;
              end
            end else begin
              for (int k = 0; k < 4; k++) begin
                if (k < int'(gq_nc_q)) begin
                  exec_w_q[(gq_ew_q + 32'(k))*32 +: 32] <=
                      gq_av_q ? gq_ct_q[k] : 32'h0;
                end
              end
              if (gq_flags_q[3]) begin
                exec_w_q[(gq_ew_q + 32'(gq_nc_q))*32 +: 32] <=
                    gq_av_q ? 32'd1 : 32'd0;
              end
            end
            // Stride padding needs no writes: StQryGo pre-zeroed the
            // arena, so [dataw,recw) of every record is already 0.
            gq_ew_q <= gq_ew_q + gq_recw_w;
            gq_qi_q <= gq_qi_q + 32'd1;
            gq_rd_q <= '0;
            gq_av_q <= 1'b0;
            gq_ct_q <= '0;
            state_q <= (gq_qi_q + 32'd1 >= gq_count_q)
                        ? StQryEnd : StQryRd;
          end
          // all slots walked: WAIT re-polls while any is unavailable,
          // else report OK / NOT_READY per the availability seen —
          // PARTIAL (flags&4) reports SUCCESS with zeros for the
          // unpublished slots instead of NOT_READY.
          StQryEnd: begin
            if (gq_flags_q[1] && gq_notready_q) begin
              gq_qi_q       <= '0;
              gq_rd_q       <= '0;
              gq_ew_q       <= 32'd1;
              gq_av_q       <= 1'b0;
              gq_ct_q       <= '0;
              gq_notready_q <= 1'b0;
              state_q       <= StQryRd;
            end else begin
              result_q <= (gq_notready_q && !gq_flags_q[2])
                          ? APU_VK_NOT_READY : APU_VK_SUCCESS;
              state_q  <= StRep;
            end
          end

          // ---- Vulkan 1.2/1.3/1.4 host helpers ----------------------
          // vkResetQueryPool (hostQueryReset): zero word0 (availability)
          // of each slot in [firstQuery, firstQuery+queryCount)
          StQryHostRst: begin
            if (gq_qi_q >= gq_count_q ||
                gq_first_q + gq_qi_q >= gq_pool_q) begin
              state_q <= StRep;
            end else begin
              opr_q    <= '{op: APU_OBJPAY_OP_WRITE,
                            addr: gq_base_q + ((gq_first_q + gq_qi_q) << 4),
                            wdata: 32'h0, default: '0};
              op_ret_q <= StQryHostRstC;
              state_q  <= StOpReq;
            end
          end
          StQryHostRstC: begin
            gq_qi_q <= gq_qi_q + 32'd1;
            state_q <= StQryHostRst;
          end
          // vkGetBufferDeviceAddress memory READSLOT completion
          StBdaMemC: begin
            if (ot_cpl_i.status == APU_OBJTAB_OK &&
                ot_cpl_i.entry.aux[63:32] != APU_MEM_UNBACKED) begin
              exec_w_q[0*32 +: 32] <= ot_cpl_i.entry.aux[63:32] + bda_boff_q;
              exec_w_q[1*32 +: 32] <= 32'h0000_0001;
            end else begin
              exec_w_q[0*32 +: 32] <= 32'h0;
              exec_w_q[1*32 +: 32] <= 32'h0;
            end
            state_q <= StRep;
          end
          // vkSignalSemaphore: read staged {sem_lo, sem_hi, val_lo, val_hi}
          StSigSemRd: begin
            case (sem_sig_ph_q)
              2'd0: sem_sig_id_q[31:0]  <= stg_word_q;
              2'd1: sem_sig_id_q[63:32] <= stg_word_q;
              2'd2: sem_sig_val_q[31:0] <= stg_word_q;
              default: sem_sig_val_q[63:32] <= stg_word_q;
            endcase
            if (sem_sig_ph_q == 2'd3) begin
              otr_q    <= '{op: APU_OBJTAB_OP_LOOKUP,
                            id: APU_VN_ID_TAG | sem_sig_id_q,
                            kind: 6'(APU_VN_KIND_VK_SEMAPHORE),
                            ctx: ctx_i, default: '0};
              ot_ret_q <= StSigSemLk;
              state_q  <= StOtReq;
            end else begin
              sem_sig_ph_q <= sem_sig_ph_q + 2'd1;
              stg_i_q      <= stg_i_q + 1'b1;
              stg_ret_q    <= StSigSemRd;
              state_q      <= StStgRd;
            end
          end
          StSigSemHi: state_q <= StRep;
          StSigSemLk: begin
            if (ot_cpl_i.status != APU_OBJTAB_OK) begin
              result_q <= APU_VK_ERROR_UNKNOWN;
              state_q  <= StRep;
            end else begin
              hnd_pay_q   <= ot_cpl_i.handle;
              auxlo_val_q <= sem_sig_val_q[31:0];
              auxhi_val_q <= sem_sig_val_q[63:32];
              auxlo_ret_q <= StSigSemAuxH;
              state_q     <= StAuxLo;
            end
          end
          StSigSemAuxH: begin
            auxhi_ret_q <= StRep;
            state_q     <= StAuxSet;
          end
          // vkGetDeviceImageMemoryRequirements reply after StImgMip
          StDevImgReqRep: begin
            exec_w_q[0*32 +: 32] <= f_mul12_32(imw_lstride_w, dimg_lays_w[11:0]);
            exec_w_q[1*32 +: 32] <= 32'h0;
            exec_w_q[2*32 +: 32] <= 32'd64;
            exec_w_q[3*32 +: 32] <= 32'h0;
            exec_w_q[4*32 +: 32] <= 32'd3;
            state_q <= StRep;
          end

          // ---- reply --------------------------------------------------------
          StRep: begin
            if (rep_skip_q || !op_q.cmd_flags[0] ||
                (act_q.flags & APU_VN_ACT_F_REPLY) == 0) begin
              rep_words_q <= '0;
              state_q <= StDone;
            end else begin
              state_q <= StRepKick;
            end
          end
          StRepKick: state_q <= StRepWait;
          StRepWait: if (rep_done) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] rep ctype=%08x result=%08x imm0=%08x sub={fidx=%0d nb=%0d} t=%0t",
                     op_q.cmd_type, result_q, op_q.imm[0],
                     sub_q.fence_idx, sub_q.nbufs, $time);
`endif
// pragma translate_on
            rep_words_q <= rep_n;
            fault_q     <= {3'b0, rep_fault};
            state_q     <= StDone;
          end

          StDone: begin
            // §7b exception contract: a submit that carried a fence
            // and never reached the executor fails the fence as the
            // command retires — the reply already carries the
            // VkResult; the fence completes DEVICE_LOST so the
            // guest's vkWaitForFences terminates instead of hanging
            if (sub_armed_q ||
                (sub_lost_q && sub_q.fence_idx != FENCE_NONE &&
                 sub_q.fence_idx < 5'(Fences))) begin
              // a rejected submit that still ran its buffers also
              // completes its fence DEVICE_LOST — the guest's wait
              // terminates instead of hanging on the slot
              ex_fence_fail_o[
                sub_q.fence_idx[$clog2(Fences)-1:0]] <= 1'b1;
              sub_armed_q <= 1'b0;
              sub_lost_q  <= 1'b0;
            end
            state_q <= StIdle;
          end
          default: state_q <= StIdle;
        endcase
      end
    end

// pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (state_q == StAllocGo &&
         act_q.obj_kind == 6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT) &&
         op_q.imm[1] == 32'h0)
        |-> (dsl_off_q == '0 && dsl_dn_q == '0 && dsl_recs_q == '0 &&
             dsl_hash_q == 32'h811C_9DC5));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (state_q == StDslWr && !dsl_k_q && dsl_i_q != 16'h0)
        |-> dsl_b_q > dsl_last_q);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        state_q == StDslPick |-> dsl_scan_q < 16'(op_q.imm[1]));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        state_q == StDslSamC && ot_cpl_i.status == APU_OBJTAB_OK
        |-> 32'(dsl_next_q) + 32'd1 < 32'(op_words_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        state_q == StDiWrite
        |-> ((32'(di_off_q) + 32'(di_elem_q)) << 5) < 32'(ds_sbyt_q));
`ifdef G6LC_APU_DBG_LOST
    // lifecycle watcher: mutating ObjTab ops + their completions
    // (LOOKUP/READSLOT are hot and already covered by cmdexec prints;
    //  vnfront is single-flight on the ot port so one shadow op reg
    //  attributes the completion).  frm carries the FSM state that
    //  last ran outside the ot handshake — i.e. the request issuer;
    //  ret is the registered completion target (ot_ret_q).
    apu_objtab_op_e dbg_last_op_q;
    state_e         dbg_frm_q, dbg_sfrm_q, dbg_ofrm_q;
    always_ff @(posedge clk_i) begin
      if (state_q != StOtReq && state_q != StOtCpl)
        dbg_frm_q <= state_q;
      if (state_q != StSmReq && state_q != StSmCpl)
        dbg_sfrm_q <= state_q;
      if (state_q != StOpReq && state_q != StOpCpl)
        dbg_ofrm_q <= state_q;
      if (ot_req_valid_o && ot_req_ready_i) begin
        dbg_last_op_q <= ot_req_o.op;
        if (ot_req_o.op != APU_OBJTAB_OP_LOOKUP &&
            ot_req_o.op != APU_OBJTAB_OP_READSLOT)
          $display("[DBG] vnf ot req: op=%0d id=%016x kind=%0d frm=%0d ret=%0d t=%0t",
                   ot_req_o.op, ot_req_o.id, ot_req_o.kind,
                   dbg_frm_q, ot_ret_q, $time);
      end
      if (sm_req_o && sm_gnt_i)
        $display("[DBG] vnf sm req: op=%0d hnd=%08x frm=%0d ret=%0d t=%0t",
                 sm_op_q, sm_hnd_q, dbg_sfrm_q, sm_ret_q, $time);
      if (op_req_valid_o && op_req_ready_i)
        $display("[DBG] vnf op req: op=%0d addr=%08x frm=%0d ret=%0d t=%0t",
                 op_req_o.op, op_req_o.addr, dbg_ofrm_q, op_ret_q, $time);
      if (ot_cpl_valid_i && ot_cpl_ready_o &&
          dbg_last_op_q != APU_OBJTAB_OP_LOOKUP &&
          dbg_last_op_q != APU_OBJTAB_OP_READSLOT)
        $display("[DBG] vnf ot cpl: op=%0d status=%0d handle=%08x t=%0t",
                 dbg_last_op_q, ot_cpl_i.status, ot_cpl_i.handle, $time);
      // submit-element trace: one line per CB id word-pair the blob
      // walker surfaces — csa_q already holds the element's second
      // word address, blob_id_q the just-assembled client id
      if (state_q == StBlobHi && blob_ret_q == StElemSub)
        $display("[DBG] subblob i=%0d n=%0d sel=%0d off=%04x w=%0d csa=%08x base=%08x id=%016x t=%0t",
                 blob_i_q, blob_n_q, blob_sel_q, op_q.blob[blob_sel_q].off,
                 op_q.blob[blob_sel_q].words, csa_q, cs_base_q,
                 {csw_q | APU_VN_ID_TAG[63:32], blob_id_q[31:0]}, $time);
    end
`endif
// pragma translate_on

    // FP0: per-class busy-cycle counters over the front FSM state
    // (PerfClassEn=0 -> no cells; observe-only, never in the datapath).
    // f_vfcls buckets the ~300-state object-model FSM into operation
    // classes so the pump StFrontWait (pexec) cost attributes to the
    // dominant sub-operation.  Mirrors g6lc_apu_vnpump gen_pcls.
    if (PerfClassEn) begin : gen_pcls
      localparam int unsigned NCLS = 21;
      typedef enum logic [4:0] {
        VF_CORE, VF_SUB, VF_WAIDLE, VF_FENCE, VF_OT, VF_CR, VF_CS,
        VF_ELEM, VF_BIND, VF_POOL, VF_PAY, VF_DSL, VF_DSET, VF_UPD,
        VF_SH, VF_PIPE, VF_RETIRE, VF_GPIPE, VF_IMG, VF_QRY, VF_OTHER
      } vfcls_e;
      function automatic vfcls_e f_vfcls(input state_e s);
        if (s inside {
                      StIdle, StDec, StDecWait, StResolve, StResCpl, StAct,
                      StRep, StRepKick, StRepWait, StDone
                      }) return VF_CORE;
        if (s inside {
                      StSubPush, StSubState, StSubStateNext
                      }) return VF_SUB;
        if (s inside {
                      StWaitIdle
                      }) return VF_WAIDLE;
        if (s inside {
                      StFencPoll, StFencClr
                      }) return VF_FENCE;
        if (s inside {
                      StOtReq, StOtCpl
                      }) return VF_OT;
        if (s inside {
                      StCrReq, StCrCpl, StRecFill, StRecApp, StAppendCpl
                      }) return VF_CR;
        if (s inside {
                      StCsRd, StCsCap, StBlobRd, StBlobLo, StBlobHi
                      }) return VF_CS;
        if (s inside {
                      StElemAlloc, StElemAllocCpl, StElemAuxCpl, StElemPd, StElemPdCpl, StElemSub,
                      StElemSubCpl, StElemSubW, StElemFenc, StElemFencCpl, StElemRec, StElemRecCpl,
                      StElemRetL, StElemRetR, StElemRetCpl, StElemRetPay
                      }) return VF_ELEM;
        if (s inside {
                      StAllocGo, StAllocCpl, StAllocAux, StRetCpl, StRetPre, StRetKids,
                      StRetPgF, StBindMemCk, StBind2Rd, StBind2ResC, StBind2MemC, StBind2SetC,
                      StBindDev, StBindDevCas, StBindSet, StBind2Set, StCbGo, StCbCrCpl,
                      StCbSetCpl, StCbPendW, StCbPayC, StCbPoolC, StCbDescW, StCbDescC,
                      StCbLinkN, StCbAuxP, StCbAuxP2, StCbFailF, StCbFailR, StCbFRd,
                      StCbFU, StCbFF, StCbFU2, StCbFD, StCbFRet
                      }) return VF_BIND;
        if (s inside {
                      StPoolLoop, StPoolSet, StPoolSweep, StPoolSweepS, StPoolDes, StDPoolFlC,
                      StDPoolFlF, StDPoolRsF, StFlRdNC, StFlSc, StFlScC, StFlWrC,
                      StFlHit, StFlMiss, StFlIns, StDsFPl, StDsFLay, StDsFNs,
                      StDsFRet, StDPoolSum, StDPoolSumC, StDPoolPgC, StDPoolAuxH, StDPoolAuxS,
                      StDPoolRs, StDPoolRsK, StDPoolRsHi
                      }) return VF_POOL;
        if (s inside {
                      StOpReq, StOpCpl, StStgRd, StStgCap, StPayAlcCpl, StPayLoop,
                      StPayNext, StPayWr, StAuxSet, StAuxHiCpl, StAuxLo, StAuxLoCpl,
                      StStSet, StStSetCpl, StApReq, StApCpl, StPayProd, StPayResLo,
                      StPayResHi, StPayResCpl, StPayCapW, StPaySend
                      }) return VF_PAY;
        if (s inside {
                      StDslHdrC, StDslRd, StDslPick, StDslVfCntC, StDslVfC,
                      StDslEmit, StDslWr, StDslWrC,
                      StDslAuxL, StDslHash, StDslPtr, StDslPtrC, StDslSamLo, StDslSamHi,
                      StDslSamC, StDslSamW0C, StDslSamW1C, StDslFail
                      }) return VF_DSL;
        if (s inside {
                      StDSetLayLo, StDSetLayHi, StDSetLayId, StDSetLayCpl, StDSetVdscC,
                      StDSetCntC, StDSetSize, StDSetPoolC, StDSetObj,
                      StDSetOCpl, StDSetAuxH, StDSetEpoch, StDSetZero, StDSetZeroC, StDSetBump,
                      StDSetBumpC, StDiHdr, StDiHdrC, StDiRow, StDiRow0C, StDiRow1C,
                      StDiDirWrC, StDiPtrC, StDiSam0C, StDiSam1C, StDiWrite, StDiWriteC,
                      StDiFail, StDiFailC
                      }) return VF_DSET;
        if (s inside {
                      StRsvLuC, StRsvPoolC, StRsvLayC, StRsvHdrC, StRowSc, StRowW0C,
                      StRowW1C, StUpdHdrC, StUpdSetCpl, StUpdWBegin, StUpdWBad, StUpdSpillC,
                      StUpdWNext, StUpdInfo, StUpdInfoC, StUpdBufGo, StUpdBufCpl, StUpdMemCpl,
                      StUpdImgRd, StUpdImgGo, StUpdImgVC, StUpdImgIC, StUpdImgMW, StUpdImgMC,
                      StUpdImgSC, StUpdTexRd, StUpdTexGo, StUpdTexVC, StUpdTexBC, StUpdTexMC,
                      StUpdWr0, StUpdWr1, StUpdWr2, StUpdWr3, StUpdWrO, StUpdElemCk,
                      StUpdPoisC, StUpdCpRd, StUpdCpS, StUpdCpD, StUpdCpDSet, StUpdCpGo,
                      StUpdCpPC, StUpdCpRC, StUpdCpBC, StUpdCpNext
                      }) return VF_UPD;
        if (s inside {
                      StSmReq, StSmCpl, StShRd, StShWr, StShWrC, StShFill,
                      StShFillC, StShFillR, StPgReq, StPgCpl, StShModObj, StShModCpl
                      }) return VF_SH;
        if (s inside {
                      StPipeH0, StPipeH1, StPipeH2, StPipeH3, StPipeH4, StPipeSpId,
                      StPipeSpOff, StPipeSpSz0, StPipeSpSz1, StPipeSpDs0, StPipeSpDs1, StPipeSpDat,
                      StPipeSpLay, StPipeLay0, StPipeModCpl, StPipeModPin, StPipeLayCpl, StPipeSpAlc,
                      StPipeSpWn, StPipeSpWp, StPipeSpEnd, StPipeAlcP, StPipeW1, StPipeW2,
                      StPipeAllocC, StPipeAuxC, StPipeAuxCpl, StPipeAuxHiC, StPipeFail, StPipeFaux
                      }) return VF_PIPE;
        if (s inside {
                      StRetLazyC, StRetModI, StRetPBR, StRetPBR2, StRetPSW, StRetPipeC,
                      StRetUnp, StRetUnpC, StRetUnpF, StRetUnpI, StRetPNext, StRetPSChk,
                      StRetPSRd, StRetPFree
                      }) return VF_RETIRE;
        if (s inside {
                      StGpRd, StGpCap, StGpModL, StGpModC, StGpFillC, StGpPinC,
                      StGpLayC, StGpAlcC, StGpPayW, StGpPayWd, StGpObjC, StGpAuxH,
                      StGpUnr, StBrpIdLo, StBrpIdHi, StBrpIdCpl
                      }) return VF_GPIPE;
        if (s inside {
                      StImgCk, StImgMip, StImgAuxH, StImgState, StImgVwCk, StImgVwAuxH,
                      StSamCk, StSamAuxH, StImgSubRep, StBufVwCk, StBufVwMC, StBufVwAuxH
                      }) return VF_IMG;
        if (s inside {
                      StQryGo, StQryRd, StQryRdC, StQryFmt, StQryWait, StQryEnd,
                      StQryHostRst, StQryHostRstC, StBdaMemC, StSigSemRd,
                      StSigSemHi, StSigSemLk, StSigSemAuxH, StDevImgReqRep
                      }) return VF_QRY;
        return VF_OTHER;
      endfunction
      vfcls_e cls_w;
      logic [NCLS-1:0][31:0] cyc_q;
      logic [31:0]           busy_q;
      assign cls_w = f_vfcls(state_q);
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

// enable-0 fixture for the synthesis screen
module g6lc_apu_vnfront_fixture
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vnfront_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(parameter bit Enable = 1'b0,
  parameter int unsigned Fences = 16,
  parameter int unsigned CbBufs = 16,
  parameter int unsigned PayStageWords = 32768) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic               testmode_i,
  input  logic               start_i,
  input  logic [15:0]        cs_base_i,
  input  logic [15:0]        cs_len_i,
  input  logic [15:0]        rep_base_i,
  input  logic [15:0]        rep_len_i,
  input  logic [7:0]         ctx_i,
  output logic               cs_re_o,
  output logic [15:0]        cs_addr_o,
  input  logic               cs_ready_i,
  input  logic               cs_rvalid_i,
  input  logic [31:0]        cs_rdata_i,
  input  logic               cs_err_i,
  output logic               rep_we_o,
  output logic [15:0]        rep_addr_o,
  output logic [31:0]        rep_wdata_o,
  input  logic               rep_ready_i,
  input  logic               rep_done_i,
  input  logic               rep_err_i,
  output logic               ot_req_valid_o,
  input  logic               ot_req_ready_i,
  output apu_objtab_req_t    ot_req_o,
  input  logic               ot_cpl_valid_i,
  output logic               ot_cpl_ready_o,
  input  apu_objtab_cpl_t    ot_cpl_i,
  output logic               cr_req_valid_o,
  input  logic               cr_req_ready_i,
  output apu_cmdrec_req_t    cr_req_o,
  input  logic               cr_cpl_valid_i,
  output logic               cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t    cr_cpl_i,
  output logic               cr_pay_valid_o,
  output logic [31:0]        cr_pay_data_o,
  input  logic               cr_pay_ready_i,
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
  output logic               pg_req_valid_o,
  input  logic               pg_req_ready_i,
  output apu_vgpages_req_t   pg_req_o,
  input  logic               pg_cpl_valid_i,
  output logic               pg_cpl_ready_o,
  input  apu_vgpages_cpl_t   pg_cpl_i,
  output logic               ap_req_o,
  output logic               ap_we_o,
  output logic [31:0]        ap_addr_o,
  output logic [63:0]        ap_wdata_o,
  output logic [7:0]         ap_wstrb_o,
  input  logic               ap_ready_i,
  input  logic               ap_done_i,
  input  logic [63:0]        ap_rdata_i,
  input  logic               ap_err_i,
  output logic               ex_submit_valid_o,
  input  logic               ex_submit_ready_i,
  output apu_cmdexec_submit_t ex_submit_o,
  input  logic [15:0]        ex_done_seq_i,
  input  logic [Fences-1:0]  ex_fence_signaled_i,
  input  logic [Fences-1:0]  ex_fence_lost_i,
  output logic [Fences-1:0]  ex_fence_clr_o,
  output logic [Fences-1:0]  ex_fence_fail_o,
  output logic               busy_o,
  output logic               done_o,
  output logic [31:0]        result_o,
  output logic [15:0]        rep_words_o,
  output logic [3:0]         fault_o
);
  g6lc_apu_vnfront #(.Enable(Enable), .Fences(Fences),
                     .CbBufs(CbBufs),
                     .PayStageWords(PayStageWords)) i_dut (.*);
endmodule
