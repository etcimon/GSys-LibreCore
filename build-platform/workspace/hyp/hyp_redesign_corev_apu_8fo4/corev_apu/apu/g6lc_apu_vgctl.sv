// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// virtio-gpu control-queue processor (§6b of
// architecture/uncore/apu-vulkan-engine.md).  Consumes one descriptor
// chain (<= 4 descriptors; READ descriptors carry the request, the
// first WRITE descriptor receives the response), executes the UAPI
// control command, writes the response header + body, and reports the
// truthful used length.  `SUBMIT_3D` is handed to the Venus ring pump
// (`xs_*`); every other command is answered locally.
//
// Supported commands (UAPI values in g6lc_apu_vg_pkg): GET_CAPSET_INFO
// (index 0 -> Venus capset, generated APU_VN_CAPSET words),
// GET_CAPSET, CTX_CREATE (context_init & 0xff must be 4), CTX_DESTROY,
// CTX_ATTACH/DETACH_RESOURCE, RESOURCE_CREATE_BLOB (HOST3D|MAPPABLE;
// blob_id 0 -> 4 KiB-page aperture allocation + ObjTab BLOB entry
// with bind_offset/size; blob_id != 0 resolves a VkDeviceMemory
// object of that driver id and maps the resource onto the memory's
// aperture extent, aux[0]=1 marking it memory-backed so UNREF does
// not free the pages — the memory object owns them),
// RESOURCE_MAP_BLOB (RESP_OK_MAP_INFO, VIRTIO_GPU_MAP_CACHE_WC, the
// window-relative offset), RESOURCE_UNMAP_BLOB, RESOURCE_UNREF,
// SUBMIT_3D (execbuffer handoff; `size` beyond the chain payload is
// RESP_ERR_UNSPEC).  Unknown type -> RESP_ERR_UNSPEC; a chain too
// short for the declared request gets a header-only response and a
// truthful used length.  flags&FENCE echoes fence_id in the response
// and pulses fence_done_o after the command completes (after the pump
// finishes for SUBMIT_3D).
//
// Aperture pages come from the shared g6lc_apu_vgpages allocator
// (pg_* port, grant-arbitrated in vgtop with the vnfront
// vkAllocateMemory path).  ObjTab kind APU_VN_KIND_APU_BLOB_SHMEM
// entries carry bind_offset = APU_VG_SHM_BASE + window offset and
// size.
//
// Timing impact: one guest-mem word or one ObjTab transaction per
// micro-step; the page scan is a single 256-entry first-fit cone.
// The 64-word request and 48-word response staging buffers are flops.
//
// Review checklist: async active-low reset; no latches; single
// always_ff for state; Enable=0 elaborates no datapath.

module g6lc_apu_vgctl
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable      = 1'b0,
  parameter int unsigned NumCapsets  = 1,
  parameter int unsigned NumScanouts = 0,
  // Advertised panel mode for GET_DISPLAY_INFO / GET_EDID.  640x480 is
  // the legacy default; ApuVenusDisplay presets override via ApuCfg.
  parameter int unsigned DispWidth   = 640,
  parameter int unsigned DispHeight  = 480
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  // one descriptor chain (avail element -> <=4 descriptors)
  input  logic            chain_valid_i,
  output logic            chain_ready_o,
  input  logic [3:0]      chain_n_i,
  input  apu_vg_desc_t [APU_VG_MAX_DESC-1:0] chain_desc_i,
  // guest memory word port (§6c handshake form): mem_req_o held until
  // mem_ready_i, one mem_rvalid_i per request (writes included);
  // mem_err_i returns zero data — a read err truncates the chain like
  // a short chain, a write err sets mem_fault_o and finishes
  output logic            mem_req_o,
  output logic            mem_we_o,
  output logic            mem_dom_o,   // 1 = aperture-relative (mover)
  output logic [63:0]     mem_addr_o,
  output logic [63:0]     mem_wdata_o,
  output logic [7:0]      mem_wstrb_o,
  input  logic            mem_ready_i,
  input  logic            mem_rvalid_i,
  input  logic [63:0]     mem_rdata_i,
  input  logic            mem_err_i,
  output logic            mem_fault_o,   // sticky write fault
  // ObjTab port
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  // aperture page allocator port (§7b/5a-ii, arbitrated in vgtop)
  output logic             pg_req_valid_o,
  input  logic             pg_req_ready_i,
  output apu_vgpages_req_t pg_req_o,
  input  logic             pg_cpl_valid_i,
  output logic             pg_cpl_ready_o,
  input  apu_vgpages_cpl_t pg_cpl_i,
  // ObjPay + ShaderCore-slot ports for the RESET_CTX reap: the sweep
  // reports each tombstoned entry (APU_OBJTAB_SWEEP) and vgctl frees
  // the resource it owned — layout payload extents here, module/
  // pipeline slot refs on the sm port (level-held request; sm_gnt_i
  // marks the cycle the arbiter accepted it)
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  output logic            op_cpl_ready_o,
  input  apu_objpay_cpl_t op_cpl_i,
  // cmdrec port (§5a G3b-iii, third arbiter client in vgtop): a
  // tombstoned command buffer's descriptor goes through a cmdrec
  // RESET so both chunk chains free and any CbOpen-cached descriptor
  // flushes/evicts before the block itself returns to ObjPay
  output logic            cr_req_valid_o,
  input  logic            cr_req_ready_i,
  output apu_cmdrec_req_t cr_req_o,
  input  logic            cr_cpl_valid_i,
  output logic            cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t cr_cpl_i,
  output logic            sm_req_o,
  output apu_sh_sm_req_t  sm_req_pl_o,
  input  logic            sm_gnt_i,
  input  logic            sm_cpl_i,
  input  apu_sh_sm_cpl_t  sm_cpl_pl_i,
  // pump handoff: SUBMIT_3D execbuffer stream (guest memory)
  output logic            xs_valid_o,
  input  logic            xs_ready_i,
  output apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_desc_o,
  output logic [3:0]      xs_ndesc_o,      // READ descriptors
  output logic [31:0]     xs_off_o,        // payload byte off in read space
  output logic [31:0]     xs_bytes_o,
  output logic [7:0]      xs_ctx_o,
  input  logic            xs_done_i,
  input  logic            xs_fault_i,
  // context kill: one registered pulse per CTX_DESTROY so the ring
  // pump can retire that context's rings deterministically (they
  // would otherwise linger as defence-in-depth ring_overlap only)
  output logic            ctx_kill_valid_o,
  output logic [7:0]      ctx_kill_id_o,
  // §12.3 3d-d: DEVBACKED MAP_BLOB relocation — hold_o blocks new
  // cmdexec submissions for the whole move; drain_idle_i
  // (cmdexec+xfer+shcore all at rest, aggregated in vgtop) gates the
  // first word move.  The kernel waits on the map fence, so stalling
  // the control queue here is legal.
  output logic            hold_o,
  input  logic            drain_idle_i,
  // completion
  output logic            busy_o,
  output logic            done_o,          // pulse: resp+used published
  output logic [31:0]     used_len_o,
  output logic            fence_done_o,    // pulse {fence_id, ring_idx}
  output logic [63:0]     fence_id_o,
  output logic [7:0]      fence_ring_o,
  // Display / scanout separation-of-concerns output (2D / GLES / Venus)
  output apu_vg_scanout_t scanout_o,
  output logic            scanout_flush_o
);
  localparam int unsigned REQW   = 64;    // request staging words
  localparam int unsigned RESPW  = 112;   // response staging words (fits 102w DISPLAY_INFO)
  localparam int unsigned RespIdxBits = $clog2(RESPW);
  // request sizes in 32-bit words (UAPI struct = 6-word hdr + body)
  function automatic logic [8:0] req_words(input logic [31:0] ty);
    case (ty)
      APU_VG_GET_DISPLAY_INFO:  return 9'd6;
      APU_VG_RESOURCE_CREATE_2D:return 9'd10;
      APU_VG_SET_SCANOUT:       return 9'd12;
      APU_VG_RESOURCE_FLUSH:    return 9'd12;
      APU_VG_TRANSFER_2D:       return 9'd14;
      APU_VG_ATTACH_BACKING:    return 9'd12; // 8w hdr + first 4w mem_entry
      APU_VG_DETACH_BACKING:    return 9'd8;
      APU_VG_GET_CAPSET_INFO:   return 9'd8;
      APU_VG_GET_CAPSET:        return 9'd8;
      APU_VG_GET_EDID:          return 9'd8;
      APU_VG_RESOURCE_UUID:     return 9'd8;
      APU_VG_CREATE_BLOB:       return 9'd14;
      APU_VG_SET_SCANOUT_BLOB:  return 9'd24;
      APU_VG_CTX_CREATE:        return 9'd24;
      APU_VG_CTX_DESTROY:       return 9'd6;
      APU_VG_CTX_ATTACH:        return 9'd8;
      APU_VG_CTX_DETACH:        return 9'd8;
      APU_VG_RESOURCE_CREATE_3D:return 9'd18;
      APU_VG_TRANSFER_FROM_3D:  return 9'd18;
      APU_VG_TRANSFER_TO_3D:    return 9'd18;
      APU_VG_SUBMIT_3D:         return 9'd8;
      APU_VG_MAP_BLOB:          return 9'd10;
      APU_VG_UNMAP_BLOB:        return 9'd8;
      APU_VG_UNREF:             return 9'd8;
      default:                  return 9'd0;   // unknown: stage all reads
    endcase
  endfunction

  if (!Enable) begin : gen_off
    assign scanout_o = '0;
    assign scanout_flush_o = 1'b0;
    assign chain_ready_o = 1'b0;
    assign mem_req_o = 1'b0;     assign mem_we_o = 1'b0;
    assign mem_dom_o = 1'b0;
    assign mem_addr_o = '0;      assign mem_wdata_o = '0;
    assign mem_wstrb_o = '0;     assign mem_fault_o = 1'b0;
    assign ot_req_valid_o = 1'b0; assign ot_req_o = '0;
    assign ot_cpl_ready_o = 1'b0;
    assign pg_req_valid_o = 1'b0; assign pg_req_o = '0;
    assign pg_cpl_ready_o = 1'b0;
    assign op_req_valid_o = 1'b0; assign op_req_o = '0;
    assign op_cpl_ready_o = 1'b0;
    assign cr_req_valid_o = 1'b0; assign cr_req_o = '0;
    assign cr_cpl_ready_o = 1'b0;
    assign sm_req_o = 1'b0;       assign sm_req_pl_o = '0;
    assign xs_valid_o = 1'b0;    assign xs_desc_o = '{default: '0};
    assign xs_ndesc_o = '0;      assign xs_off_o = '0;
    assign xs_bytes_o = '0;      assign xs_ctx_o = '0;
    assign ctx_kill_valid_o = 1'b0; assign ctx_kill_id_o = '0;
    assign hold_o = 1'b0;
    assign busy_o = 1'b0;        assign done_o = 1'b0;
    assign used_len_o = '0;
    assign fence_done_o = 1'b0;  assign fence_id_o = '0;
    assign fence_ring_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | chain_valid_i |
                    (|chain_n_i) | (|chain_desc_i[0]) | (|mem_rdata_i) |
                    mem_ready_i | mem_rvalid_i | mem_err_i |
                    ot_req_ready_i | ot_cpl_valid_i | (|ot_cpl_i) |
                    pg_req_ready_i | pg_cpl_valid_i | (|pg_cpl_i) |
                    op_req_ready_i | op_cpl_valid_i | (|op_cpl_i) |
                    cr_req_ready_i | cr_cpl_valid_i | (|cr_cpl_i) |
                    sm_gnt_i | sm_cpl_i | (|sm_cpl_pl_i) |
                    xs_ready_i | xs_done_i | xs_fault_i |
                    drain_idle_i |
                    (|chain_desc_i[1]) | (|chain_desc_i[2]) |
                    (|chain_desc_i[3]);
  end else begin : gen_on
    typedef enum logic [6:0] {
      StIdle, StRdDesc, StRdFire, StRdCap, StHdr, StBody,
      StDispatch, StOtReq, StOtCpl, StMapBlobChk, StBindReq, StBindCpl,
      StMemReq, StMemCpl, StMemChk, StAuxReq, StAuxCpl, StAuxHiReq, StAuxHiCpl,
      StPgReq, StPgCpl, StXsFire, StXsWait,
      StMapAllocAt, StMapBind, StMapMemReq, StMapMemCpl, StMapMemDec,
      StMapAuxReq, StMapAuxCpl, StUnmapPriv, StUnmapFree,
      StAliasScan, StAliasScanC,
      StMapDrain, StMapScan, StMapScanC,
      StMapEvMvP, StMapEvMv, StMapEvFree, StMapEvPub, StMapEvPubC,
      StMapMvP, StMapMv, StMapMvF, StMapDevAux, StMapDevAuxC, StMapMvFail,
      StMvRd, StMvRdC, StMvWr, StMvWrC,
      StReapDec, StReapOpReq, StReapOpCpl, StReapSmReq, StReapSmCpl,
      StReapCrReq, StReapCrCpl, StReapDsFl,
      StWrPrep, StWrFind, StWrFire, StWrCap, StDone, StFence
    } state_e;
    state_e state_q;

    apu_vg_desc_t [APU_VG_MAX_DESC-1:0] desc_q;
    logic [3:0]   ndesc_q;
    logic [2:0]   rd_d_q;        // current read-desc index
    logic [2:0]   wr_d_q;        // first write-desc index
    logic [31:0]  rd_off_q;      // byte offset into current read desc
    logic [31:0]  read_len_q;    // total READ bytes staged so far
    logic [8:0]   stage_q;       // words staged into req_ram
    logic [31:0]  req_ram [REQW];
    logic [31:0]  resp_ram [RESPW];
    logic [8:0]   resp_n_q;      // response words
    logic [8:0]   wr_w_q;        // response write cursor (words)
    logic [63:0]  resp_addr_q;   // current write-desc byte addr
    logic [31:0]  resp_left_q;   // bytes left in write desc
    logic [31:0]  used_q;
    logic [8:0]   need_q;        // request size in words
    logic [31:0]  rtype_q, rflags_q, rctx_q, rring_q;
    logic [63:0]  rfence_q;
    logic         trunc_q;       // chain short of the declared request
    logic [31:0]  payload_b_q;   // SUBMIT_3D payload bytes handed off
    logic [63:0]  blob_addr_q, blob_size_q;
    // §7b: blob_id != 0 maps a DEVICE_MEMORY object; aux[0] marks the
    // blob memory-backed so UNREF leaves the pages to the memory.
    logic         blob_mem_q;
    // MAP_BLOB relocation state: the guest kernel dictates the SHM
    // offset, so a map onto a different extent frees/reallocates pages
    logic [63:0]  map_size_q, map_bind_q, map_aux_q, blob_aln_q, map_ovl_end_q;
    logic [23:0]  surf_px_q;
    logic [31:0]  rq6_q, rq7_q, rq8_q, rq9_q, rq10_q, rq11_q, rq12_q, rq13_q, rq14_q;
    logic [31:0]  resp_w0_q, resp_wnxt_q, used_nowr_q, rq8_rem_q, map_boff32_q;
    logic         is_565_q, bad_2d_q, bad_3d_q, oldb_unb_q;
    logic         cap_vn_q, cap_vg_q, rq6_z_q, rq6_1_q, ctx_ok_q;
    logic         blob_bad_q, blob_id_nz_q, sub_bad_q, rq8_oob_q;
    logic         ot_err_rid_q, rq89_eq_oldb_q, map_bhi_ok_q, map_bnz_q;
    logic         wr_dinfo_q, wr_edid_q, wr_cvn_q, wr_cvg_q, map_cas_q;
    logic         map_memb_q;    // memory-backed blob (aux[0])
    logic [31:0]  map_memh_q;    // {gen,slot} of the DEVICE_MEMORY
    // §12.3 C alias probe walk state (backed UNMAP_BLOB)
    logic [7:0]   alias_ctx_q;   // ctx list currently scanned (0, then rctx)
    logic         alias_next_q;  // request-ctx pass still pending
    logic [31:0]  unmap_self_q;  // {gen,slot} of the unmapping blob
    logic [31:0]  auxv_q;        // SETAUXHI value (map offset / priv base)
    logic         map_unmap_q;   // StMapMem* serving UNMAP_BLOB
    logic         mem_fault_q;   // sticky write fault (§6c)
    // §12.3 3d-d: DEVBACKED relocation bookkeeping
    logic         map_hold_q;    // cmdexec submission hold (hold_o)
    logic         map_dev_q;     // M was DEVBACKED — clear at publish
    logic         map_unb_q;     // M was UNBACKED — publish via CAS
    logic [31:0]  map_oldb_q;    // M's device-chosen base B
    logic [31:0]  ovl_h_q;       // squatter {gen,slot}
    logic [31:0]  ovl_base_q;    // squatter extent base
    logic [63:0]  ovl_size_q;    // squatter extent size
    logic [31:0]  ovl_newb_q;    // squatter's evicted base (ALLOC_HI)
    // word mover: aperture-relative src/dst + byte cursors, one
    // 64-bit read then write per beat (≤1 outstanding — a rare path;
    // an xfer-DMA variant is a documented follow-up).  mv_rev_q walks
    // the copy backwards when dst > src so an overlapping move cannot
    // read what it already rewrote (the evicted extent's new base can
    // sit above the kernel range and still touch the old extent)
    logic [31:0]  mv_src_q, mv_dst_q, mv_len_q, mv_i_q;
    // Display/scanout plane state (decoupled from Vulkan/Venus)
    apu_vg_scanout_t scanout_q;
    logic            scanout_flush_q;
    logic [31:0]     disp_rid_q;    // resource_id for 2D/3D/scanout ObjTab ops
    logic [31:0]     disp_aux_q;    // packed {fmt[7:0], h[11:0], w[11:0]}
    assign scanout_o       = scanout_q;
    assign scanout_flush_o = scanout_flush_q;
    logic         mv_rev_q;
    logic [63:0]  mv_word_q;
    state_e       mv_ret_q;
    // relocation cost observability: cumulative cycles under the
    // submission hold (drain + evictions + move + publish), read out
    // through the bridge debug taps / unit TBs
    logic [31:0]  reloc_cyc_q;
    // page-allocator in-flight op
    apu_vgpages_op_e pg_op_q;
    logic [31:0]  pg_base_q, pg_bytes_q;
    logic [31:0]  pg_exclh_q;    // ALLOC_HI exclusion high
    state_e       pg_ret_q;
    // RESET_CTX reap: tombstoned entry fields reported by the sweep's
    // interim SWEEP completions (§6c teardown order — the kernel unmaps
    // the resources after CTX_DESTROY, so the extents must already be
    // back in the allocator)
    logic [5:0]   reap_kind_q;
    logic [63:0]  reap_aux_q, reap_size_q;
    // G3b-ii: the swept entry's {gen,slot} (module INVAL needs the
    // handle form) plus reap-path selectors — a module sweeps its
    // pCode extent AND its residency line; a pipeline sweeps its
    // module-descriptor/state block at aux[31:16] (aux[6] = graphics)
    logic [15:0]  reap_gen_q, reap_slot_q;
    logic         reap_inval_q, reap_ppipe_q;
    // §5a G3b-iii: op_req_o payload select — 0 = the aux/ppipe extent
    // forms above, 1 = the raw command-buffer descriptor block at
    // reap_cbd_q (aux[63:32] parks a word address, not {chunk,words}),
    // 2 = the descriptor-pool free-list block in size[63:32] =
    // {chunk[15:0], words[15:0]}
    logic [1:0]   reap_opsel_q;
    logic [31:0]  reap_cbd_q;

    // bytes remaining in current read desc
    logic [31:0] rd_rem;
    assign rd_rem = desc_q[rd_d_q[1:0]].len - rd_off_q;
    // request words needed: unknown type -> stage everything readable
    logic [8:0] stage_goal;
    assign stage_goal = (need_q == 9'd0) ? 9'(REQW) : need_q;

    // H-PT6 + H-RL7: constant bit-tables collapse 35+ state_q== comparators into 1-LUT bit reads!
    localparam logic [127:0] MASK_IDLE   = (128'd1 << StIdle);
    localparam logic [127:0] MASK_DONE   = (128'd1 << StDone);
    localparam logic [127:0] MASK_FENCE  = (128'd1 << StFence);
    localparam logic [127:0] MASK_MEM_RQ = (128'd1 << StRdFire) | (128'd1 << StWrFire) |
                                           (128'd1 << StMvRd)   | (128'd1 << StMvWr);
    localparam logic [127:0] MASK_MEM_WE = (128'd1 << StWrFire) | (128'd1 << StMvWr);
    localparam logic [127:0] MASK_MEM_DM = (128'd1 << StMvRd)   | (128'd1 << StMvWr);
    localparam logic [127:0] MASK_OT_REQ = (128'd1 << StOtReq)     | (128'd1 << StBindReq)   |
                                           (128'd1 << StMemReq)    | (128'd1 << StAuxReq)    |
                                           (128'd1 << StAuxHiReq)  | (128'd1 << StMapMemReq) |
                                           (128'd1 << StMapAuxReq) | (128'd1 << StMapScan)   |
                                           (128'd1 << StMapEvPub)  | (128'd1 << StMapDevAux) |
                                           (128'd1 << StAliasScan);
    localparam logic [127:0] MASK_OT_CPL = (128'd1 << StOtCpl)      | (128'd1 << StBindCpl)    |
                                           (128'd1 << StMemCpl)     | (128'd1 << StAuxCpl)     |
                                           (128'd1 << StAuxHiCpl)   | (128'd1 << StMapMemCpl)  |
                                           (128'd1 << StMapAuxCpl)  | (128'd1 << StMapScanC)   |
                                           (128'd1 << StMapEvPubC)  | (128'd1 << StMapDevAuxC) |
                                           (128'd1 << StAliasScanC);

    wire [31:0] edid_rom_w [32];
    for (genvar ge = 0; ge < 32; ge++) begin : g_edid_rom
      assign edid_rom_w[ge] = apu_vg_edid_word_mode(ge, DispWidth, DispHeight);
    end
    wire [31:0] vcap_rom_w [APU_VG_VIRGL_CAPSET_WORDS];
    for (genvar gc = 0; gc < APU_VG_VIRGL_CAPSET_WORDS; gc++) begin : g_vcap_rom
      assign vcap_rom_w[gc] = apu_vg_virgl_capset_word(gc);
    end

    assign chain_ready_o = MASK_IDLE[state_q] && rst_ni;
    assign busy_o        = ~MASK_IDLE[state_q];
    assign hold_o        = map_hold_q;
    assign done_o        = MASK_DONE[state_q];
    assign used_len_o    = used_q;
    assign fence_done_o  = MASK_FENCE[state_q];
    assign fence_id_o    = rfence_q;
    assign fence_ring_o  = 8'(rring_q);

    logic [63:0] mem_addr_q;
    logic [63:0] mem_wdata_q;
    logic [7:0]  mem_wstrb_q;

    wire [31:0] computed_rd_used_w = (rtype_q == APU_VG_SUBMIT_3D)
                                   ? (32'd32 + payload_b_q)
                                   : ((need_q == 9'd0) || trunc_q || (read_len_q < {21'h0, need_q, 2'b00}))
                                     ? read_len_q : {21'h0, need_q, 2'b00};
    wire [31:0] computed_used_w    = computed_rd_used_w + {21'h0, resp_n_q, 2'b00};
    wire [8:0] req_words_w = req_words(req_ram[0]);
    // Low-FO4 shared 12x12 shift-add display surface pixel count (0 Mul!)
    wire [11:0] surf_w_w = (rtype_q == APU_VG_RESOURCE_CREATE_3D) ? rq10_q[11:0] : rq8_q[11:0];
    wire [11:0] surf_h_w = (rtype_q == APU_VG_RESOURCE_CREATE_3D) ? rq11_q[11:0] : rq9_q[11:0];
    wire [23:0] surf_p0_w = (surf_h_w[0] ? {12'h0, surf_w_w}       : 24'h0) +
                            (surf_h_w[1] ? {11'h0, surf_w_w, 1'b0} : 24'h0) +
                            (surf_h_w[2] ? {10'h0, surf_w_w, 2'b0} : 24'h0) +
                            (surf_h_w[3] ? {9'h0,  surf_w_w, 3'b0} : 24'h0);
    wire [23:0] surf_p1_w = (surf_h_w[4] ? {8'h0,  surf_w_w, 4'b0} : 24'h0) +
                            (surf_h_w[5] ? {7'h0,  surf_w_w, 5'b0} : 24'h0) +
                            (surf_h_w[6] ? {6'h0,  surf_w_w, 6'b0} : 24'h0) +
                            (surf_h_w[7] ? {5'h0,  surf_w_w, 7'b0} : 24'h0);
    wire [23:0] surf_p2_w = (surf_h_w[8] ? {4'h0,  surf_w_w, 8'b0} : 24'h0) +
                            (surf_h_w[9] ? {3'h0,  surf_w_w, 9'b0} : 24'h0) +
                            (surf_h_w[10]? {2'h0,  surf_w_w, 10'b0}: 24'h0) +
                            (surf_h_w[11]? {1'h0,  surf_w_w, 11'b0}: 24'h0);
    wire [23:0] surf_px_w = (surf_p0_w + surf_p1_w) + surf_p2_w;

    assign mem_req_o   = MASK_MEM_RQ[state_q];
    assign mem_we_o    = MASK_MEM_WE[state_q];
    assign mem_dom_o   = MASK_MEM_DM[state_q];
    assign mem_addr_o  = mem_addr_q;
    assign mem_wdata_o = mem_wdata_q;
    assign mem_wstrb_o = mem_wstrb_q;
    assign mem_fault_o = mem_fault_q;
    logic rd_hi;
    assign rd_hi = desc_q[rd_d_q[1:0]].addr[2] ^ rd_off_q[2];

    // ---- ObjTab port -------------------------------------------------------
    logic ot_fire;
    assign ot_fire        = MASK_OT_REQ[state_q];
    assign ot_req_valid_o = ot_fire;
    assign ot_cpl_ready_o = MASK_OT_CPL[state_q];
    always_comb begin
      ot_req_o = apu_objtab_req_t'('0);
      unique case (state_q)
        StMemReq: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
            id: APU_VN_ID_TAG | {rq11_q, rq10_q},
            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY), default: '0};
        StAuxReq: ot_req_o = '{op: APU_OBJTAB_OP_SETAUX,
            id: APU_VG_ID_TAG | {32'h0, rq6_q},
            kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
            mask: (rtype_q == APU_VG_RESOURCE_CREATE_2D ||
                   rtype_q == APU_VG_RESOURCE_CREATE_3D)
                  ? 32'hFF_FF_FF_FF : 32'hFF_FF_FF_01,
            value: (rtype_q == APU_VG_RESOURCE_CREATE_2D ||
                    rtype_q == APU_VG_RESOURCE_CREATE_3D)
                   ? disp_aux_q : {rq10_q[23:0], 8'h1},
            default: '0};
        StAuxHiReq: ot_req_o = '{op: APU_OBJTAB_OP_SETAUXHI,
            id: APU_VG_ID_TAG | {32'h0, rq6_q},
            kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
            // aux[63:32] = {gen,slot} of the backing VkDeviceMemory
            mask: 32'hFF_FF_FF_FF, value: map_memh_q, default: '0};
        StMapMemReq: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
            // map_memh_q is the VkDeviceMemory {gen,slot} handle
            // recorded in the blob's aux[63:32] at create — handle
            // form survives 64-bit client ids (aux[31:8] truncates)
            id: {32'h0, map_memh_q},
            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY), default: '0};
        StMapAuxReq: begin
          if (map_cas_q) begin
            ot_req_o = '{op: APU_OBJTAB_OP_SETAUXHI_CAS,
                id: {32'h0, map_memh_q},
                kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                offset: {32'h0, APU_MEM_UNBACKED},
                mask: 32'h0, value: auxv_q, default: '0};
          end else begin
            ot_req_o = '{op: APU_OBJTAB_OP_SETAUXHI,
                id: {32'h0, map_memh_q},
                kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                mask: 32'hFF_FF_FF_FF, value: auxv_q, default: '0};
          end
        end
        StMapScan: ot_req_o = '{op: APU_OBJTAB_OP_SCAN_OVL,
            id: {48'h0, map_memh_q[15:0]},
            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
            offset: 64'({rq9_q, rq8_q}),
            size: map_ovl_end_q,
            default: '0};
        StMapEvPub: ot_req_o = '{op: APU_OBJTAB_OP_SETAUXHI,
            id: {32'h0, ovl_h_q},
            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
            // the squatter's evicted base; it stays DEVBACKED — a later
            // kernel map of it relocates it the same way
            mask: 32'hFF_FF_FF_FF, value: ovl_newb_q, default: '0};
        StMapDevAux: ot_req_o = '{op: APU_OBJTAB_OP_SETAUX,
            id: {32'h0, map_memh_q},
            kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
            // relocation done: M now sits at the kernel's offset and is
            // no longer device-relocatable
            mask: 32'h0000_0001, value: 32'h0, default: '0};
        StAliasScan: ot_req_o = '{op: APU_OBJTAB_OP_SCAN_BIND,
            // §12.3 C: first live APU_BLOB_SHMEM of alias_ctx_q's
            // list still mapped onto the memory's {gen,slot},
            // excluding this unmap's own blob handle
            id: {32'h0, unmap_self_q},
            kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
            ctx: alias_ctx_q,
            offset: {32'h0, map_memh_q},
            default: '0};
        StOtReq: begin
          unique case (rtype_q)
            APU_VG_CTX_CREATE: ot_req_o = '{op: APU_OBJTAB_OP_ALLOC,
                id: APU_VG_CTX_TAG | {32'h0, rctx_q},
                kind: 6'(APU_VN_KIND_APU_VIRTIO_CTX),
                ctx: 8'(rctx_q), default: '0};
            APU_VG_CTX_DESTROY: ot_req_o = '{op: APU_OBJTAB_OP_RESET_CTX,
                ctx: 8'(rctx_q), default: '0};
            APU_VG_CREATE_BLOB,
            APU_VG_RESOURCE_CREATE_2D,
            APU_VG_RESOURCE_CREATE_3D: ot_req_o = '{op: APU_OBJTAB_OP_ALLOC,
                id: APU_VG_ID_TAG | {32'h0, rq6_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
                ctx: 8'h0, default: '0};
            APU_VG_UNREF: ot_req_o = '{op: APU_OBJTAB_OP_RETIRE,
                id: APU_VG_ID_TAG | {32'h0, rq6_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
            APU_VG_SET_SCANOUT,
            APU_VG_SET_SCANOUT_BLOB: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
                id: APU_VG_ID_TAG | {32'h0, rq11_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
            APU_VG_RESOURCE_FLUSH: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
                id: APU_VG_ID_TAG | {32'h0, rq10_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
            APU_VG_TRANSFER_2D: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
                id: APU_VG_ID_TAG | {32'h0, rq12_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
            APU_VG_TRANSFER_FROM_3D,
            APU_VG_TRANSFER_TO_3D: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
                id: APU_VG_ID_TAG | {32'h0, rq14_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
            default: ot_req_o = '{op: APU_OBJTAB_OP_LOOKUP,
                id: APU_VG_ID_TAG | {32'h0, rq6_q},
                kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM), default: '0};
          endcase
        end
        default: ot_req_o = '{op: APU_OBJTAB_OP_SETBIND,
            id: APU_VG_ID_TAG | {32'h0, disp_rid_q},
            kind: 6'(APU_VN_KIND_APU_BLOB_SHMEM),
            mem_id: APU_VG_ID_TAG | {32'h0, disp_rid_q},
            offset: blob_addr_q, size: blob_size_q, default: '0};
      endcase
    end

    localparam logic [127:0] MASK_PG_RQ  = (128'd1 << StPgReq);
    localparam logic [127:0] MASK_PG_CP  = (128'd1 << StPgCpl);
    localparam logic [127:0] MASK_OP_RQ  = (128'd1 << StReapOpReq);
    localparam logic [127:0] MASK_OP_CP  = (128'd1 << StReapOpCpl);
    localparam logic [127:0] MASK_CR_RQ  = (128'd1 << StReapCrReq);
    localparam logic [127:0] MASK_CR_CP  = (128'd1 << StReapCrCpl);
    localparam logic [127:0] MASK_SM_RQ  = (128'd1 << StReapSmReq);
    // ---- page-allocator port ----------------------------------------------
    assign pg_req_valid_o = MASK_PG_RQ[state_q];
    assign pg_cpl_ready_o = MASK_PG_CP[state_q];
    assign pg_req_o = '{op: pg_op_q, base: pg_base_q,
                       excl_hi: pg_exclh_q,
                       bytes: pg_bytes_q};

    // ---- ObjPay / ShaderCore-slot reap ports ------------------------------
    assign op_req_valid_o = MASK_OP_RQ[state_q];
    assign op_cpl_ready_o = MASK_OP_CP[state_q];
    // aux[63:32] = {base>>6[15:0], words[15:0]} — vnfront parks the
    // ObjPay extent's chunk index; the FREE port takes the word
    // address back, so the packed base unparks with <<6.  G3b-ii: a
    // pipeline parks its block in aux[31:16] instead (state block +
    // module descriptors) — aux[6] (graphics) picks the word count
    assign op_req_o = '{op: APU_OBJPAY_OP_FREE,
                       addr: reap_opsel_q == 2'd1
                             ? reap_cbd_q
                             : reap_opsel_q == 2'd2
                               ? ({16'h0, reap_size_q[63:48]} << 6)
                               : reap_ppipe_q
                                 ? ({16'h0, reap_aux_q[31:16]} << 6)
                                 : ({16'h0, reap_aux_q[63:48]} << 6),
                       words: reap_opsel_q == 2'd1
                              ? 32'(APU_CBD_WORDS)
                              : reap_opsel_q == 2'd2
                                ? {16'h0, reap_size_q[47:32]}
                                : reap_ppipe_q
                                  ? (reap_aux_q[6] ? 32'd57 : 32'd2)
                                  : {16'h0, reap_aux_q[47:32]},
                       default: '0};
    // §5a G3b-iii: cmdrec RESET on the tombstoned buffer's descriptor —
    // walks and frees both 1024-word chunk chains and evicts any
    // CbOpen-cached descriptor copy before the block free
    assign cr_req_valid_o = MASK_CR_RQ[state_q];
    assign cr_cpl_ready_o = MASK_CR_CP[state_q];
    assign cr_req_o = '{op: APU_CMDREC_OP_RESET,
                       cbd: reap_cbd_q, default: '0};
    assign sm_req_o    = MASK_SM_RQ[state_q];
    // G3b-ii: a swept module's residency line is invalidated by its
    // {gen,slot} handle — the entry is already tombstoned, so no
    // ObjTab walk is needed for the tag
    assign sm_req_pl_o = '{op: APU_SH_SM_INVAL,
                          handle: {reap_gen_q, reap_slot_q},
                          default: '0};

    // H-PT1: cold display/scanout plane isolated from the 84-LHS control FSM!
    localparam logic [127:0] MASK_DISP_ST  = (128'd1 << StDispatch);
    localparam logic [127:0] MASK_OTCPL_ST = (128'd1 << StOtCpl);
    wire sc_is_blob_w  = (rtype_q == APU_VG_SET_SCANOUT_BLOB);
    wire sc_clr_fire_w = MASK_DISP_ST[state_q] &&
                         ((rtype_q == APU_VG_SET_SCANOUT) || sc_is_blob_w) &&
                         (NumScanouts != 0) && (rq10_q == 32'd0) &&
                         (rq11_q == 32'd0);
    wire sc_set_fire_w = MASK_OTCPL_ST[state_q] && ot_cpl_valid_i &&
                         ((rtype_q == APU_VG_SET_SCANOUT) || sc_is_blob_w) &&
                         (ot_cpl_i.status == APU_OBJTAB_OK);
    wire sc_fls_fire_w = MASK_OTCPL_ST[state_q] && ot_cpl_valid_i &&
                         (rtype_q == APU_VG_RESOURCE_FLUSH) &&
                         (ot_cpl_i.status == APU_OBJTAB_OK) &&
                         scanout_q.enabled && (scanout_q.res_id == rq10_q);
    logic        sc_base_add_q;
    logic [31:0] sc_blob_off_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        scanout_q       <= '0;
        scanout_flush_q <= 1'b0;
        sc_base_add_q   <= 1'b0;
        sc_blob_off_q   <= '0;
      end else begin
        if (state_q == StDispatch) scanout_flush_q <= 1'b0;
        sc_base_add_q <= 1'b0;
        if (sc_clr_fire_w) begin
          scanout_q.enabled <= 1'b0;
          scanout_q.res_id  <= 32'd0;
        end else if (sc_set_fire_w) begin
          scanout_q.enabled   <= 1'b1;
          scanout_q.res_id    <= rq11_q;
          scanout_q.base_addr <= ot_cpl_i.entry.bind_offset;
          sc_base_add_q       <= sc_is_blob_w;
          sc_blob_off_q       <= req_ram[20];
          scanout_q.rect_x    <= rq6_q[15:0];
          scanout_q.rect_y    <= rq7_q[15:0];
          scanout_q.width     <= sc_is_blob_w ? rq12_q[15:0] : rq8_q[15:0];
          scanout_q.height    <= sc_is_blob_w ? rq13_q[15:0] : rq9_q[15:0];
          scanout_q.format    <= sc_is_blob_w ? rq14_q[7:0]  : ot_cpl_i.entry.aux[31:24];
          scanout_q.stride    <= sc_is_blob_w ? req_ram[16]
                                              : ((ot_cpl_i.entry.aux[31:24] == APU_VG_FMT_R5G6B5_UNORM)
                                                 ? {15'h0, rq8_q[15:0], 1'b0}
                                                 : {14'h0, rq8_q[15:0], 2'b0});
        end else if (sc_base_add_q) begin
          // StWrPrep runs >= 2 cycles after StOtCpl before guest reply completes!
          scanout_q.base_addr <= scanout_q.base_addr + {32'h0, sc_blob_off_q};
        end else if (sc_fls_fire_w) begin
          scanout_q.flush_seq <= scanout_q.flush_seq + 16'd1;
          scanout_flush_q     <= 1'b1;
        end
      end
    end

    // H-PT1: isolate bulk constant payload words resp_ram[10..RESPW-1] from main FSM!
    // Replicate 1-bit strobes per 16-word group so fanout stays <= 5 FO4!
    logic [6:0] wr_dinfo_gq, wr_edid_gq, wr_cvn_gq, wr_cvg_gq;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wr_dinfo_gq <= '0; wr_edid_gq <= '0; wr_cvn_gq <= '0; wr_cvg_gq <= '0;
      end else begin
        wr_dinfo_gq <= {7{wr_dinfo_q}};
        wr_edid_gq  <= {7{wr_edid_q}};
        wr_cvn_gq   <= {7{wr_cvn_q}};
        wr_cvg_gq   <= {7{wr_cvg_q}};
      end
    end
    for (genvar gr = 10; gr < RESPW; gr++) begin : g_resp_hi
      localparam int unsigned GI = (gr - 10) / 16;
      wire [31:0] dinfo_w = (gr == 10 && NumScanouts != 0) ? 32'd1 : 32'd0;
      wire [31:0] edid_w  = (gr < 40) ? edid_rom_w[gr - 8] : 32'd0;
      wire [31:0] cvn_w   = ((gr - 6) < APU_VN_CAPSET_WORDS)    ? APU_VN_CAPSET[gr - 6] : 32'h0;
      wire [31:0] cvg_w   = ((gr - 6) < APU_VG_VIRGL_CAPSET_WORDS) ? vcap_rom_w[gr - 6] : 32'h0;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          resp_ram[gr] <= '0;
        end else begin
          unique case ({wr_dinfo_gq[GI], wr_edid_gq[GI], wr_cvn_gq[GI], wr_cvg_gq[GI]})
            4'b1000: if (gr < 102) resp_ram[gr] <= dinfo_w;
            4'b0100: if (gr < 40)  resp_ram[gr] <= edid_w;
            4'b0010: if ((gr - 6) < APU_VN_CAPSET_WORDS)       resp_ram[gr] <= cvn_w;
            4'b0001: if ((gr - 6) < APU_VG_VIRGL_CAPSET_WORDS) resp_ram[gr] <= cvg_w;
            default: ;
          endcase
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= StIdle;
        mem_addr_q <= '0;
        mem_wdata_q <= '0;
        mem_wstrb_q <= '0;
        desc_q <= '{default: '0};
        ndesc_q <= '0; rd_d_q <= '0; wr_d_q <= '0;
        rd_off_q <= '0; read_len_q <= '0; stage_q <= '0;
        resp_n_q <= '0; wr_w_q <= '0; resp_addr_q <= '0;
        resp_left_q <= '0; used_q <= '0; need_q <= '0;
        rtype_q <= '0; rflags_q <= '0; rctx_q <= '0; rring_q <= '0;
        rfence_q <= '0; trunc_q <= 1'b0; payload_b_q <= '0;
        disp_rid_q <= '0; disp_aux_q <= '0;
        blob_addr_q <= '0; blob_size_q <= '0; blob_mem_q <= 1'b0;
        map_size_q <= '0; map_bind_q <= '0; map_aux_q <= '0; blob_aln_q <= '0;
        map_ovl_end_q <= '0; map_cas_q <= 1'b0;
        surf_px_q <= '0; map_memb_q <= 1'b0;
        rq6_q <= '0; rq7_q <= '0; rq8_q <= '0; rq9_q <= '0; rq10_q <= '0;
        rq11_q <= '0; rq12_q <= '0; rq13_q <= '0; rq14_q <= '0;
        resp_w0_q <= '0; resp_wnxt_q <= '0; used_nowr_q <= '0;
        rq8_rem_q <= '0; map_boff32_q <= '0;
        is_565_q <= 1'b0; bad_2d_q <= 1'b0; bad_3d_q <= 1'b0; oldb_unb_q <= 1'b0;
        cap_vn_q <= 1'b0; cap_vg_q <= 1'b0; rq6_z_q <= 1'b0; rq6_1_q <= 1'b0;
        ctx_ok_q <= 1'b0; blob_bad_q <= 1'b0; blob_id_nz_q <= 1'b0;
        sub_bad_q <= 1'b0; rq8_oob_q <= 1'b0; ot_err_rid_q <= 1'b0;
        rq89_eq_oldb_q <= 1'b0; map_bhi_ok_q <= 1'b0; map_bnz_q <= 1'b0;
        wr_dinfo_q <= 1'b0; wr_edid_q <= 1'b0; wr_cvn_q <= 1'b0; wr_cvg_q <= 1'b0;
        map_memh_q <= '0;
        alias_ctx_q <= '0; alias_next_q <= 1'b0;
        unmap_self_q <= '0;
        auxv_q <= '0; map_unmap_q <= 1'b0;
        mem_fault_q <= 1'b0;
        map_hold_q <= 1'b0; map_dev_q <= 1'b0; map_unb_q <= 1'b0;
        map_oldb_q <= '0;
        ovl_h_q <= '0; ovl_base_q <= '0; ovl_size_q <= '0;
        ovl_newb_q <= '0;
        mv_src_q <= '0; mv_dst_q <= '0; mv_len_q <= '0;
        mv_i_q <= '0; mv_rev_q <= 1'b0; mv_word_q <= '0;
        mv_ret_q <= StIdle;
        reloc_cyc_q <= '0;
        pg_op_q <= APU_VGPAGES_OP_ALLOC; pg_base_q <= '0;
        pg_exclh_q <= '0;
        pg_bytes_q <= '0; pg_ret_q <= StIdle;
        reap_kind_q <= '0; reap_aux_q <= '0; reap_size_q <= '0;
        reap_gen_q <= '0; reap_slot_q <= '0;
        reap_inval_q <= 1'b0; reap_ppipe_q <= 1'b0;
        reap_opsel_q <= '0;  reap_cbd_q <= '0;
        ctx_kill_valid_o <= 1'b0; ctx_kill_id_o <= '0;
        for (int i = 0; i < REQW; i++) req_ram[i] = '0;
        for (int i = 0; i < 10; i++)   resp_ram[i] <= '0;
      end else begin
        ctx_kill_valid_o <= 1'b0;
        wr_dinfo_q       <= 1'b0;
        wr_edid_q        <= 1'b0;
        wr_cvn_q         <= 1'b0;
        wr_cvg_q         <= 1'b0;
        if (map_hold_q) reloc_cyc_q <= reloc_cyc_q + 1;
        unique case (state_q)
          // ----------------------------------------------------------
          StIdle: begin
            if (chain_valid_i) begin
              desc_q <= chain_desc_i;
              ndesc_q <= chain_n_i;
              rd_d_q <= '0; rd_off_q <= '0; read_len_q <= '0;
              stage_q <= '0; wr_w_q <= '0; resp_n_q <= '0;
              used_q <= '0; need_q <= '0; trunc_q <= 1'b0;
              map_dev_q <= 1'b0;
              // mem_fault_q is NOT cleared here: it is sticky across
              // chains and resets only with rst_ni (the §6c engine
              // reset — vgtop's mem_fault_o feeds vgsys bus_fault_o)
              payload_b_q <= '0;
              state_q <= StRdDesc;
            end
          end

          // ---- stage request words across all READ descriptors --------
          StRdDesc: begin
            if (4'(rd_d_q) >= 4'(ndesc_q) || (|stage_q[8:6])) begin
              state_q <= StHdr;
            end else if (desc_q[rd_d_q[1:0]].write) begin
              rd_d_q <= rd_d_q + 2'd1;   // skip WRITE descriptors
            end else if (rd_off_q == desc_q[rd_d_q[1:0]].len) begin
              rd_d_q <= rd_d_q + 2'd1;
              rd_off_q <= '0;
            end else begin
              mem_addr_q <= desc_q[rd_d_q[1:0]].addr + 64'(rd_off_q);
              state_q <= StRdFire;
            end
          end
          StRdFire: if (mem_ready_i) state_q <= StRdCap;
          StRdCap: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) begin
                // out-of-window chain buffer: answer like a truncated
                // chain (header-only response, truthful used length)
                trunc_q <= 1'b1;
                state_q <= StHdr;
              end else begin
                req_ram[stage_q[5:0]] <=
                  rd_hi ? mem_rdata_i[63:32] : mem_rdata_i[31:0];
                stage_q <= stage_q + 9'd1;
                rd_off_q <= rd_off_q + 32'd4;
                read_len_q <= read_len_q + 32'd4;
                state_q <= StRdDesc;
              end
            end
          end

          // ---- header parse --------------------------------------------
          StHdr: begin
            if (stage_q < 9'd6) begin
              trunc_q <= 1'b1;
              rtype_q <= '0;
              state_q <= StDispatch;
            end else begin
              rtype_q  <= req_ram[0];
              rflags_q <= req_ram[1];
              rfence_q <= {req_ram[3], req_ram[2]};
              rctx_q   <= req_ram[4];
              rring_q  <= req_ram[5];
              rq6_q    <= req_ram[6];
              rq7_q    <= req_ram[7];
              rq8_q    <= req_ram[8];
              rq9_q    <= req_ram[9];
              rq10_q   <= req_ram[10];
              rq11_q   <= req_ram[11];
              rq12_q   <= req_ram[12];
              rq13_q   <= req_ram[13];
              rq14_q   <= req_ram[14];
              need_q   <= req_words_w;
              state_q  <= StBody;
            end
          end
          StBody: begin
            if (stage_q < need_q) trunc_q <= 1'b1;
            surf_px_q    <= surf_px_w;
            is_565_q     <= (rq7_q[7:0] == APU_VG_FMT_R5G6B5_UNORM);
            bad_2d_q     <= (rq6_q == 32'h0) || (rq8_q == 32'h0) || (rq9_q == 32'h0);
            bad_3d_q     <= (rq6_q == 32'h0) || (rq10_q == 32'h0) || (rq11_q == 32'h0);
            rq6_z_q      <= (rq6_q == 32'd0);
            rq6_1_q      <= (NumCapsets >= 2) && (rq6_q == 32'd1);
            cap_vn_q     <= (rq6_q == APU_VG_CAPSET_VENUS);
            cap_vg_q     <= (NumCapsets >= 2) && (rq6_q == APU_VG_CAPSET_VIRGL);
            ctx_ok_q     <= ((rq7_q & APU_VG_CTX_INIT_MASK) == APU_VG_CAPSET_VENUS) ||
                            (NumCapsets >= 2 &&
                             (((rq7_q & APU_VG_CTX_INIT_MASK) == APU_VG_CAPSET_VIRGL) ||
                              ((rq7_q & APU_VG_CTX_INIT_MASK) == 32'd0)));
            blob_bad_q   <= (rq7_q != APU_VG_BLOB_HOST3D) ||
                            ((rq8_q & APU_VG_BLOB_MAPPABLE) == 32'h0) ||
                            ({rq13_q, rq12_q} == 64'h0);
            blob_id_nz_q <= ({rq11_q, rq10_q} != 64'h0);
            sub_bad_q    <= ({1'b0, rq6_q} + 33'd32 > {1'b0, read_len_q});
            rq8_oob_q    <= (rq9_q != 32'h0) || (rq8_q > 32'(APU_VG_GUEST_BYTES));
            rq8_rem_q    <= 32'(APU_VG_GUEST_BYTES) - rq8_q;
            ot_err_rid_q <= (rtype_q == APU_VG_MAP_BLOB) ||
                            (rtype_q == APU_VG_CTX_ATTACH) ||
                            (rtype_q == APU_VG_CTX_DETACH);
            if (!trunc_q && !(stage_q < need_q)) begin
              wr_dinfo_q <= (rtype_q == APU_VG_GET_DISPLAY_INFO);
              wr_edid_q  <= (rtype_q == APU_VG_GET_EDID) && (NumScanouts != 0) && (rq6_q == 32'd0);
              wr_cvn_q   <= (rtype_q == APU_VG_GET_CAPSET) && (rq6_q == APU_VG_CAPSET_VENUS);
              wr_cvg_q   <= (rtype_q == APU_VG_GET_CAPSET) && (NumCapsets >= 2) && (rq6_q == APU_VG_CAPSET_VIRGL);
            end
            state_q      <= StDispatch;
          end

          // ---- dispatch --------------------------------------------------
          StDispatch: begin
            disp_rid_q  <= rq6_q;
            resp_ram[0] <= APU_VG_RESP_NODATA;
            resp_ram[1] <= (rflags_q & APU_VG_FLAG_FENCE) != 0
                           ? APU_VG_FLAG_FENCE : 32'h0;
            resp_ram[2] <= rfence_q[31:0];
            resp_ram[3] <= rfence_q[63:32];
            resp_ram[4] <= rctx_q;
            resp_ram[5] <= rring_q;
            resp_n_q <= 9'd6;
            if (trunc_q) begin
              resp_ram[0] <= APU_VG_ERR_PARAM;
              state_q <= StWrPrep;
            end else begin
              unique case (rtype_q)
                APU_VG_GET_DISPLAY_INFO: begin
                  resp_ram[0] <= APU_VG_RESP_DISPLAY_INFO;
                  if (NumScanouts != 0) begin
                    resp_ram[6] <= 32'd0;
                    resp_ram[7] <= 32'd0;
                    resp_ram[8] <= 32'(DispWidth);
                    resp_ram[9] <= 32'(DispHeight);
                  end else begin
                    resp_ram[6:9] <= '{default: '0};
                  end
                  resp_n_q <= 9'd102;
                  state_q  <= StWrPrep;
                end
                APU_VG_GET_EDID: begin
                  if (NumScanouts != 0 && rq6_z_q) begin
                    resp_ram[0] <= APU_VG_RESP_EDID;
                    resp_ram[6] <= 32'd128;
                    resp_ram[7] <= 32'd0;
                    resp_ram[8] <= edid_rom_w[0];
                    resp_ram[9] <= edid_rom_w[1];
                    resp_n_q    <= 9'd40;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                  end
                  state_q <= StWrPrep;
                end
                APU_VG_GET_CAPSET_INFO: begin
                  if (rq6_z_q) begin
                    resp_ram[0] <= APU_VG_RESP_CAPSET_INFO;
                    resp_ram[6] <= APU_VG_CAPSET_VENUS;
                    resp_ram[7] <= 32'd1;
                    resp_ram[8] <= 32'(APU_VN_CAPSET_WORDS * 4);
                    resp_ram[9] <= 32'd0;
                    resp_n_q <= 9'd10;
                  end else if (rq6_1_q) begin
                    resp_ram[0] <= APU_VG_RESP_CAPSET_INFO;
                    resp_ram[6] <= APU_VG_CAPSET_VIRGL;
                    resp_ram[7] <= 32'd1;
                    resp_ram[8] <= 32'(APU_VG_VIRGL_CAPSET_WORDS * 4);
                    resp_ram[9] <= 32'd0;
                    resp_n_q <= 9'd10;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                  end
                  state_q <= StWrPrep;
                end
                APU_VG_GET_CAPSET: begin
                  unique case ({cap_vn_q, cap_vg_q})
                    2'b10: begin
                      resp_ram[0] <= APU_VG_RESP_CAPSET;
                      resp_ram[6] <= APU_VN_CAPSET[0];
                      resp_ram[7] <= APU_VN_CAPSET[1];
                      resp_ram[8] <= APU_VN_CAPSET[2];
                      resp_ram[9] <= APU_VN_CAPSET[3];
                      resp_n_q    <= 9'(6 + APU_VN_CAPSET_WORDS);
                    end
                    2'b01: begin
                      resp_ram[0] <= APU_VG_RESP_CAPSET;
                      resp_ram[6] <= vcap_rom_w[0];
                      resp_ram[7] <= vcap_rom_w[1];
                      resp_ram[8] <= vcap_rom_w[2];
                      resp_ram[9] <= vcap_rom_w[3];
                      resp_n_q    <= 9'(6 + APU_VG_VIRGL_CAPSET_WORDS);
                    end
                    default: resp_ram[0] <= APU_VG_ERR_PARAM;
                  endcase
                  state_q <= StWrPrep;
                end
                APU_VG_CTX_CREATE: begin
                  if (ctx_ok_q) begin
                    state_q <= StOtReq;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end
                end
                APU_VG_RESOURCE_CREATE_2D: begin
                  if (bad_2d_q) begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end else begin
                    blob_mem_q        <= 1'b0;
                    blob_addr_q       <= '0;
                    blob_size_q[63:32]<= '0;
                    blob_size_q[31:0] <= is_565_q ? {7'h0, surf_px_q, 1'b0}
                                                  : {6'h0, surf_px_q, 2'b0};
                    disp_aux_q        <= {rq7_q[7:0], rq9_q[11:0], rq8_q[11:0]};
                    state_q           <= StOtReq;
                  end
                end
                APU_VG_RESOURCE_CREATE_3D: begin
                  if (bad_3d_q) begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end else begin
                    blob_mem_q        <= 1'b0;
                    blob_addr_q       <= '0;
                    blob_size_q[63:32]<= '0;
                    blob_size_q[31:0] <= {6'h0, surf_px_q, 2'b0};
                    disp_aux_q        <= {rq8_q[7:0], rq11_q[11:0], rq10_q[11:0]};
                    state_q           <= StOtReq;
                  end
                end
                APU_VG_ATTACH_BACKING: begin
                  if (rq7_q == 32'h0) begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end else begin
                    blob_addr_q <= {rq9_q, rq8_q};
                    blob_size_q <= {32'h0, rq10_q};
                    state_q     <= StBindReq;
                  end
                end
                APU_VG_DETACH_BACKING: begin
                  blob_addr_q <= '0;
                  blob_size_q <= '0;
                  state_q     <= StBindReq;
                end
                APU_VG_SET_SCANOUT, APU_VG_SET_SCANOUT_BLOB: begin
                  if (NumScanouts == 0 || rq10_q != 32'd0) begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end else if (rq11_q == 32'd0) begin
                    state_q           <= StWrPrep;
                  end else begin
                    state_q <= StOtReq;
                  end
                end
                APU_VG_RESOURCE_UUID,
                APU_VG_RESOURCE_FLUSH,
                APU_VG_TRANSFER_2D,
                APU_VG_TRANSFER_FROM_3D,
                APU_VG_TRANSFER_TO_3D: begin
                  state_q <= StOtReq;
                end
                APU_VG_CTX_DESTROY: begin
                  ctx_kill_valid_o <= 1'b1;
                  ctx_kill_id_o    <= 8'(rctx_q);
                  state_q          <= StOtReq;
                end
                APU_VG_CTX_ATTACH, APU_VG_CTX_DETACH: begin
                  state_q <= StOtReq;
                end
                APU_VG_CREATE_BLOB: begin
                  if (blob_bad_q) begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q <= StWrPrep;
                  end else if (blob_id_nz_q) begin
                    blob_mem_q <= 1'b1;
                    state_q    <= StMemReq;
                  end else begin
                    blob_mem_q  <= 1'b0;
                    blob_addr_q <= '0;
                    blob_size_q <= {rq13_q, rq12_q};
                    state_q     <= StOtReq;
                  end
                end
                APU_VG_MAP_BLOB, APU_VG_UNMAP_BLOB, APU_VG_UNREF: begin
                  state_q <= StOtReq;
                end
                APU_VG_SUBMIT_3D: begin
                  if (rq6_z_q) begin
                    state_q <= StWrPrep;
                  end else if (sub_bad_q) begin
                    resp_ram[0] <= APU_VG_ERR_UNSPEC;
                    state_q <= StWrPrep;
                  end else begin
                    state_q <= StXsFire;
                  end
                end
                default: begin
                  resp_ram[0] <= APU_VG_ERR_UNSPEC;
                  state_q <= StWrPrep;
                end
              endcase
            end
          end

          // ---- aperture page allocator (§7b) -------------------------
          StPgReq: if (pg_req_ready_i) state_q <= StPgCpl;
          StPgCpl: begin
            if (pg_cpl_valid_i) begin
              unique case (pg_op_q)
                APU_VGPAGES_OP_ALLOC, APU_VGPAGES_OP_ALLOC_PRIV: begin
                  if (pg_cpl_i.status == APU_VGPAGES_OK) begin
                    blob_addr_q[63:32] <= APU_VG_SHM_BASE[63:32];
                    blob_addr_q[31:0]  <= pg_cpl_i.base;
                    auxv_q             <= pg_cpl_i.base;
                    state_q            <= pg_ret_q;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_PARAM;
                    state_q     <= StWrPrep;
                  end
                end
                APU_VGPAGES_OP_ALLOC_AT: begin
                  if (pg_cpl_i.status == APU_VGPAGES_OK)
                    state_q <= pg_ret_q;
                  else begin
                    resp_ram[0] <= APU_VG_ERR_UNSPEC;
                    state_q     <= StWrPrep;
                  end
                end
                APU_VGPAGES_OP_ALLOC_HI: begin
                  if (pg_cpl_i.status == APU_VGPAGES_OK) begin
                    ovl_newb_q <= pg_cpl_i.base;
                    state_q    <= pg_ret_q;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_OUT_OF_MEMORY;
                    state_q     <= StWrPrep;
                  end
                end
                default: state_q <= pg_ret_q;
              endcase
            end
          end

          // ---- MAP_BLOB relocation (kernel-chosen SHM offset) --------
          // blob-owned: free ran first; reserve the requested extent.
          // A DEVBACKED memory (map_dev_q) resumes at the word mover —
          // its contents follow it to the kernel's offset.
          StMapAllocAt: begin
            pg_op_q    <= APU_VGPAGES_OP_ALLOC_AT;
            pg_base_q  <= rq8_q;
            pg_bytes_q <= map_size_q[31:0];
            pg_ret_q   <= map_dev_q ? StMapMvP : StMapBind;
            state_q    <= StPgReq;
          end

          // ---- §12.3 3d-d: DEVBACKED relocation ---------------------
          // hold_o is already up: block new submissions until the
          // engines drain (the kernel waits on the map fence).  The
          // retained-unmap owner-hold shares the drain: a backed
          // UNMAP_BLOB frees its extent only after quiescence and
          // skips the squatter scan/word-move (no relocation target).
          StMapDrain: begin
            map_ovl_end_q <= {rq9_q, rq8_q} + map_size_q;
            if (drain_idle_i)
              state_q <= map_unmap_q ? StUnmapFree : StMapScan;
          end
          // squatter sweep: first DEVBACKED DEVICE_MEMORY ≠ M whose
          // extent overlaps the kernel's [K, K+S)
          StMapScan:  if (ot_req_ready_i) state_q <= StMapScanC;
          StMapScanC: begin
            if (ot_cpl_valid_i) begin
              unique case (ot_cpl_i.status)
                APU_OBJTAB_MISS: state_q <= StMapAllocAt;
                APU_OBJTAB_OK: begin
                  if (~(|ot_cpl_i.entry.size[63:32])) begin
                    ovl_h_q    <= ot_cpl_i.handle;
                    ovl_base_q <= ot_cpl_i.entry.aux[63:32];
                    ovl_size_q <= ot_cpl_i.entry.size;
                    pg_op_q    <= APU_VGPAGES_OP_ALLOC_HI;
                    pg_base_q  <= rq8_q;
                    pg_exclh_q <= rq8_q + map_size_q[31:0];
                    pg_bytes_q <= ot_cpl_i.entry.size[31:0];
                    pg_ret_q   <= StMapEvMvP;
                    state_q    <= StPgReq;
                  end else begin
                    resp_ram[0] <= APU_VG_ERR_OUT_OF_MEMORY;
                    state_q     <= StWrPrep;
                  end
                end
                default: begin
                  resp_ram[0] <= APU_VG_ERR_UNSPEC;
                  state_q     <= StWrPrep;
                end
              endcase
            end
          end
          // 2-stage evicted extent mover init (42.00 -> 24.65 FO4!)
          StMapEvMvP: begin
            mv_src_q   <= ovl_base_q;
            mv_dst_q   <= ovl_newb_q;
            mv_len_q   <= ovl_size_q[31:0];
            mv_rev_q   <= (ovl_newb_q > ovl_base_q);
            mv_i_q     <= (ovl_newb_q > ovl_base_q) ? (ovl_size_q[31:0] - 32'd8) : '0;
            mv_ret_q   <= StMapEvFree;
            state_q    <= StMapEvMv;
          end
          StMapEvMv: begin
            mem_addr_q <= {32'h0, mv_src_q} + {32'h0, mv_i_q};
            state_q    <= StMvRd;
          end
          // copy done: release X's old extent, then publish the new base
          StMapEvFree: begin
            pg_op_q    <= APU_VGPAGES_OP_FREE;
            pg_base_q  <= ovl_base_q;
            pg_bytes_q <= ovl_size_q[31:0];
            pg_ret_q   <= StMapEvPub;
            state_q    <= StPgReq;
          end
          StMapEvPub:  if (ot_req_ready_i) state_q <= StMapEvPubC;
          // X published at its new base (still DEVBACKED): rescan —
          // another squatter may overlap the kernel's range
          StMapEvPubC: if (ot_cpl_valid_i) state_q <= StMapScan;
          // kernel extent reserved: move M's contents B -> K
          StMapMvP: begin
            mv_src_q   <= map_oldb_q;
            mv_dst_q   <= rq8_q;
            mv_len_q   <= map_size_q[31:0];
            mv_rev_q   <= (rq8_q > map_oldb_q);
            mv_i_q     <= (rq8_q > map_oldb_q) ? (map_size_q[31:0] - 32'd8) : '0;
            mv_ret_q   <= StMapMvF;
            state_q    <= StMapMv;
          end
          StMapMv: begin
            mem_addr_q <= {32'h0, mv_src_q} + {32'h0, mv_i_q};
            state_q    <= StMvRd;
          end
          // M's contents are at K: release the device-chosen extent
          StMapMvF: begin
            pg_op_q    <= APU_VGPAGES_OP_FREE;
            pg_base_q  <= map_oldb_q;
            pg_bytes_q <= map_size_q[31:0];
            pg_ret_q   <= StMapBind;
            state_q    <= StPgReq;
          end
          // kernel base published (StMapAux*): clear DEVBACKED — M's
          // extent is kernel-chosen now
          StMapDevAux:  if (ot_req_ready_i) state_q <= StMapDevAuxC;
          StMapDevAuxC: if (ot_cpl_valid_i) state_q <= StWrPrep;
          StMapMvFail: begin
            // mover fault (read/write err): refuse the map truthfully;
            // extents moved so far stay live at their new bases
            resp_ram[0] <= APU_VG_ERR_UNSPEC;
            state_q     <= StWrPrep;
          end

          // ---- word mover: one 64-bit read then write per beat ------
          StMvRd:  if (mem_ready_i)  state_q <= StMvRdC;
          StMvRdC: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) begin
                state_q <= StMapMvFail;
              end else begin
                mv_word_q   <= mem_rdata_i;
                mem_addr_q  <= 64'(mv_dst_q) + 64'(mv_i_q);
                mem_wdata_q <= mem_rdata_i;
                mem_wstrb_q <= 8'hFF;
                state_q     <= StMvWr;
              end
            end
          end
          StMvWr:  if (mem_ready_i)  state_q <= StMvWrC;
          StMvWrC: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) begin
                mem_fault_q <= 1'b1;
                state_q     <= StMapMvFail;
              end else if (mv_rev_q ? mv_i_q == 32'h0
                                   : mv_i_q + 32'd8 >= mv_len_q) begin
                state_q <= mv_ret_q;
              end else begin
                automatic logic [31:0] mv_nxt_w = mv_rev_q ? (mv_i_q - 32'd8) : (mv_i_q + 32'd8);
                mv_i_q            <= mv_nxt_w;
                mem_addr_q[63:32] <= 32'h0;
                mem_addr_q[31:0]  <= mv_src_q + mv_nxt_w;
                state_q           <= StMvRd;
              end
            end
          end
          StMapMemReq: if (ot_req_ready_i) state_q <= StMapMemCpl;
          StMapMemCpl: begin
            if (ot_cpl_valid_i) begin
              if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                if (map_unmap_q) begin
                  state_q <= StBindReq;
                end else begin
                  resp_ram[0] <= APU_VG_ERR_RID;
                  state_q <= StWrPrep;
                end
              end else begin
                map_memh_q <= ot_cpl_i.handle;
                map_aux_q  <= ot_cpl_i.entry.aux;
                map_oldb_q <= ot_cpl_i.entry.aux[63:32];
                map_unb_q  <= (ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED);
                state_q    <= StMapMemDec;
              end
            end
          end
          StMapMemDec: begin
            if (!map_unmap_q && (map_aux_q[0]) && !map_unb_q) begin
              map_hold_q <= 1'b1;
              map_dev_q  <= 1'b1;
              state_q    <= StMapDrain;
            end else if (!map_unb_q) begin
              alias_ctx_q  <= 8'h0;
              alias_next_q <= (8'(rctx_q) != 8'h0);
              state_q      <= StAliasScan;
            end else begin
              pg_op_q    <= APU_VGPAGES_OP_FREE;
              pg_base_q  <= map_oldb_q;
              pg_bytes_q <= map_size_q[31:0];
              pg_ret_q   <= map_unmap_q ? StUnmapPriv : StMapAllocAt;
              state_q    <= StPgReq;
            end
          end
          StMapBind: begin
            blob_addr_q <= APU_VG_SHM_BASE + {32'h0, rq8_q};
            auxv_q      <= rq8_q;
            blob_size_q <= map_size_q;
            resp_ram[0] <= APU_VG_RESP_MAP_INFO;
            resp_ram[6] <= APU_VG_MAP_WC;
            resp_ram[7] <= rq8_q;
            resp_n_q    <= 9'd8;
            state_q     <= StBindReq;
          end
          // memory-backed tail: publish the new page base on the memory
          // object so engine-side addressing follows the guest's map
          StMapAuxReq: if (ot_req_ready_i) state_q <= StMapAuxCpl;
          // unmap path: rebind the blob to 0 (lazy) after the memory's
          // base was re-privatized; a relocated memory still owes the
          // DEVBACKED clear; otherwise the map path is done — unless
          // the plain-path CAS lost to a racing bind, in which case
          // release the kernel extent and re-resolve (the fresh lookup
          // sees DEVBACKED and takes the relocation path)
          StMapAuxCpl: if (ot_cpl_valid_i) begin
            if (!map_unmap_q && !map_dev_q && map_unb_q &&
                ot_cpl_i.status == APU_OBJTAB_CONFLICT) begin
              pg_op_q    <= APU_VGPAGES_OP_FREE;
              pg_base_q  <= auxv_q;
              pg_bytes_q <= map_size_q[31:0];
              pg_ret_q   <= StMapMemReq;
              state_q    <= StPgReq;
            end else begin
              state_q <= map_unmap_q ? StBindReq :
                         map_dev_q   ? StMapDevAux : StWrPrep;
            end
          end

          // ---- RESET_CTX reap -------------------------------------------
          // One tombstoned entry per SWEEP completion: release the
          // resource it owned — vnfront's retire path does the same per
          // kind (vn_golden parity).  Command-buffer/fence arena slots
          // are vnfront-internal and are never held by entries a live
          // guest context can lose this way (CTX_DESTROY follows idle
          // — an in-flight buffer tombstone leaks only its arena slot,
          // documented §12.3).
          StReapDec: begin
            reap_opsel_q <= 2'd0;
            unique case (reap_kind_q)
              6'(APU_VN_KIND_VK_DEVICE_MEMORY): begin
                // aperture extent at aux[63:32] (private base, or the
                // guest-window offset a MAP_BLOB moved it to)
                pg_op_q    <= APU_VGPAGES_OP_FREE;
                pg_base_q  <= reap_aux_q[63:32];
                pg_bytes_q <= reap_size_q[31:0];
                pg_ret_q   <= StOtCpl;
                state_q    <= StPgReq;
              end
              6'(APU_VN_KIND_VK_DESCRIPTOR_POOL): begin
                // F5: descriptor record store at aux[31:0]; §5a
                // G3b-iii: a FREE_DESCRIPTOR_SET pool also owns the
                // ObjPay free-list block in size[63:32], freed after
                // the page store returns
                pg_op_q    <= APU_VGPAGES_OP_FREE;
                pg_base_q  <= reap_aux_q[31:0];
                pg_bytes_q <= reap_size_q[31:0];
                pg_ret_q   <= StReapDsFl;
                state_q    <= StPgReq;
              end
              6'(APU_VN_KIND_VK_COMMAND_BUFFER): begin
                // §5a G3b-iii: cmdrec RESET frees the buffer's record
                // and payload chunk chains through cmdrec (CbOpen
                // cache flush included); the 64-word descriptor block
                // follows on the op port.  Every context-owned buffer
                // tombstones its own descriptor, so the pool chain
                // needs no walk here.  aux[63:32]==0 = descriptor
                // alloc failed at vkAllocateCommandBuffers — nothing
                // to reclaim
                reap_cbd_q   <= reap_aux_q[63:32];
                reap_opsel_q <= 2'd1;
                state_q      <= reap_aux_q[63:32] != 32'h0
                                ? StReapCrReq : StOtCpl;
              end
              6'(APU_VN_KIND_VK_DESCRIPTOR_SET_LAYOUT),
              6'(APU_VN_KIND_VK_PIPELINE_LAYOUT): begin
                // ObjPay extent {base[15:0], words[15:0]} at aux[63:32]
                reap_ppipe_q <= 1'b0;
                reap_inval_q <= 1'b0;
                state_q      <= StReapOpReq;
              end
              6'(APU_VN_KIND_VK_SHADER_MODULE): begin
                // G3b-ii: pCode extent at aux[63:32], then invalidate
                // the module's residency line by {gen,slot}
                reap_ppipe_q <= 1'b0;
                reap_inval_q <= 1'b1;
                state_q      <= StReapOpReq;
              end
              6'(APU_VN_KIND_VK_PIPELINE): begin
                // G3b-ii: module-descriptor/state block at aux[31:16]
                // (aux[6] = graphics -> 48 words; compute -> 2).  The
                // pipeline's module pins die with the context's
                // ObjTab entries — no per-module UNPIN needed here
                reap_ppipe_q <= 1'b1;
                reap_inval_q <= 1'b0;
                state_q      <= StReapOpReq;
              end
              default: state_q <= StOtCpl;   // stateless kind
            endcase
          end
          StReapOpReq: if (op_req_ready_i) state_q <= StReapOpCpl;
          // reclaim status is advisory — the object is already dead;
          // a module chains its residency INVAL after the extent free
          StReapOpCpl: if (op_cpl_valid_i) begin
            reap_inval_q <= 1'b0;
            state_q      <= reap_inval_q ? StReapSmReq : StOtCpl;
          end
          StReapSmReq: if (sm_gnt_i)       state_q <= StReapSmCpl;
          StReapSmCpl: if (sm_cpl_i)       state_q <= StOtCpl;
          // §5a G3b-iii: command-buffer reap — cmdrec RESET walks and
          // frees both chunk chains (CbOpen flush included), then the
          // descriptor block goes back through the op port
          StReapCrReq: if (cr_req_ready_i) state_q <= StReapCrCpl;
          StReapCrCpl: if (cr_cpl_valid_i) state_q <= StReapOpReq;
          // descriptor-pool reap tail: the record store is freed;
          // a FREE_DESCRIPTOR_SET pool also returns its ObjPay
          // free-list block (size[63:32] = {chunk,words})
          StReapDsFl: begin
            if (reap_size_q[63:32] != 32'h0) begin
              reap_opsel_q <= 2'd2;
              state_q      <= StReapOpReq;
            end else begin
              state_q <= StOtCpl;
            end
          end

          // ---- UNMAP_BLOB: memory returns to unbacked ---------------
          // §12.3 C: the guest extent is freed; a type-1 memory has no
          // private extent to return to — publish APU_MEM_UNBACKED so
          // engine uses fail truthfully until the next MAP_BLOB
          StUnmapPriv: begin
            auxv_q  <= APU_MEM_UNBACKED;
            state_q <= map_memb_q ? StMapAuxReq : StBindReq;
          end

          // ---- UNMAP_BLOB owner-hold: free the drained extent -------
          // reached only from StMapDrain with map_unmap_q: engines are
          // idle and submissions held, so the extent latched in
          // map_oldb_q at StMapMemCpl can return to vgpages before
          // StUnmapPriv publishes the UNBACKED sentinel
          StUnmapFree: begin
            pg_op_q    <= APU_VGPAGES_OP_FREE;
            pg_base_q  <= map_oldb_q;
            pg_bytes_q <= map_size_q[31:0];
            pg_ret_q   <= StUnmapPriv;
            state_q    <= StPgReq;
          end

          // ---- blob alias probe (UNMAP_BLOB + MAP_BLOB) -------------
          // SCAN_BIND reports whether another live mapped blob still
          // shares this memory's extent.  map_unmap_q discriminates:
          //   UNMAP hit     -> keep the extent; this blob alone
          //                   rebinds to 0 (vn_memory_blobs parity)
          //   MAP hit       -> aliases share one guest base: a matching
          //                   base binds without touching the extent
          //                   (StMapBind), a different base refuses —
          //                   it would strand the mapped aliases'
          //                   windows (vn_memory_blobs.map ValueError)
          //   double MISS   -> UNMAP: last mapped alias, resume the
          //                   retained-unmap owner-hold; MAP: no
          //                   surviving aliases, owner.relocate — free
          //                   the old extent and ALLOC_AT the request
          StAliasScan: begin
            rq89_eq_oldb_q <= (rq9_q == 32'h0) && (rq8_q == map_oldb_q);
            if (ot_req_ready_i) state_q <= StAliasScanC;
          end
          StAliasScanC: if (ot_cpl_valid_i) begin
            unique case ({ot_cpl_i.status == APU_OBJTAB_OK, map_unmap_q})
              2'b11: state_q <= StBindReq;
              2'b10: begin
                if (rq89_eq_oldb_q) state_q <= StMapBind;
                else begin
                  resp_ram[0] <= APU_VG_ERR_PARAM;
                  state_q     <= StWrPrep;
                end
              end
              2'b01: begin
                if (alias_next_q) begin
                  alias_ctx_q  <= 8'(rctx_q);
                  alias_next_q <= 1'b0;
                  state_q      <= StAliasScan;
                end else begin
                  map_hold_q <= 1'b1;
                  state_q    <= StMapDrain;
                end
              end
              default: begin
                if (alias_next_q) begin
                  alias_ctx_q  <= 8'(rctx_q);
                  alias_next_q <= 1'b0;
                  state_q      <= StAliasScan;
                end else begin
                  pg_op_q    <= APU_VGPAGES_OP_FREE;
                  pg_base_q  <= map_oldb_q;
                  pg_bytes_q <= map_size_q[31:0];
                  pg_ret_q   <= StMapAllocAt;
                  state_q    <= StPgReq;
                end
              end
            endcase
          end

          // ---- blob_id != 0: 2-stage memory-object resolve (42.10 -> 24.65 FO4!) ----
          StMemReq: if (ot_req_ready_i) state_q <= StMemCpl;
          StMemCpl: begin
            if (ot_cpl_valid_i) begin
              if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                resp_ram[0] <= APU_VG_ERR_RID;   // unknown memory id
                state_q <= StWrPrep;
              end else begin
                blob_size_q <= ot_cpl_i.entry.size;
                blob_aln_q  <= (ot_cpl_i.entry.size + 64'(APU_VG_PAGE_BYTES - 1)) &
                               ~64'(APU_VG_PAGE_BYTES - 1);
                map_oldb_q  <= ot_cpl_i.entry.aux[63:32];
                oldb_unb_q  <= (ot_cpl_i.entry.aux[63:32] == APU_MEM_UNBACKED);
                map_memh_q  <= ot_cpl_i.handle;
                state_q     <= StMemChk;
              end
            end
          end
          StMemChk: begin
            blob_addr_q[63:32] <= oldb_unb_q ? 32'h0 : APU_VG_SHM_BASE[63:32];
            blob_addr_q[31:0]  <= oldb_unb_q ? 32'h0 : map_oldb_q;
            if ({rq13_q, rq12_q} > blob_aln_q) begin
              resp_ram[0] <= APU_VG_ERR_PARAM; // blob larger than mem
              state_q     <= StWrPrep;
            end else begin
              state_q <= StOtReq;              // ALLOC the blob entry
            end
          end

          // mark the blob memory-backed so UNREF skips the page free
          StAuxReq: if (ot_req_ready_i) state_q <= StAuxCpl;
          StAuxCpl: if (ot_cpl_valid_i) begin
            // a second aux word records the memory's {gen,slot} handle
            state_q <= (rtype_q == APU_VG_CREATE_BLOB && blob_mem_q)
                       ? StAuxHiReq : StWrPrep;
          end
          StAuxHiReq: if (ot_req_ready_i) state_q <= StAuxHiCpl;
          StAuxHiCpl: if (ot_cpl_valid_i) state_q <= StWrPrep;

          // ---- ObjTab transactions ------------------------------------------
          // the request holds valid until the table is ready: the
          // shared/arbitrated ObjTab may not accept on the first cycle
          StOtReq:  if (ot_req_ready_i) state_q <= StOtCpl;
          StOtCpl: begin
            if (ot_cpl_valid_i) begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
              if (ot_cpl_i.status != APU_OBJTAB_OK)
                $display("[DBG] ot-fail rtype=%02x st=%0d id=%016x ctx=%x t=%0t",
                         rtype_q, ot_cpl_i.status,
                         64'h0, rctx_q, $time);
`endif
// pragma translate_on
              unique case (rtype_q)
                APU_VG_CTX_CREATE,
                APU_VG_MAP_BLOB,
                APU_VG_CTX_ATTACH, APU_VG_CTX_DETACH: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= ot_err_rid_q ? APU_VG_ERR_RID : APU_VG_ERR_CID;
                    state_q <= StWrPrep;
                  end else if (rtype_q == APU_VG_MAP_BLOB) begin
                    map_size_q   <= ot_cpl_i.entry.size;
                    map_bind_q   <= ot_cpl_i.entry.bind_offset;
                    map_boff32_q <= ot_cpl_i.entry.bind_offset[31:0] - APU_VG_SHM_BASE[31:0];
                    map_bhi_ok_q <= (ot_cpl_i.entry.bind_offset[63:32] == APU_VG_SHM_BASE[63:32]);
                    map_bnz_q    <= (ot_cpl_i.entry.bind_offset != 64'h0);
                    map_memb_q   <= ot_cpl_i.entry.aux[0];
                    map_memh_q   <= ot_cpl_i.entry.aux[63:32];
                    map_unmap_q  <= 1'b0;
                    unmap_self_q <= ot_cpl_i.handle;
                    state_q      <= StMapBlobChk;
                  end else begin
                    state_q <= StWrPrep;
                  end
                end
                APU_VG_UNMAP_BLOB: begin
                  if (ot_cpl_i.status == APU_OBJTAB_OK &&
                      ot_cpl_i.entry.bind_offset != 64'h0) begin
                    // kernel released its SHM slot: free the guest
                    // extent and drop the blob back to unmapped
                    // (bind_offset 0 — a later MAP re-allocates at the
                    // new offset).  Memory-backed blobs also re-base
                    // the VkDeviceMemory onto a fresh private extent.
                    map_size_q  <= ot_cpl_i.entry.size;
                    map_memb_q  <= ot_cpl_i.entry.aux[0];
                    blob_addr_q <= '0;
                    blob_size_q <= ot_cpl_i.entry.size;
                    if (ot_cpl_i.entry.aux[0]) begin
                      map_memh_q   <= ot_cpl_i.entry.aux[63:32];
                      map_unmap_q  <= 1'b1;
                      // §12.3 C: this blob's own {gen,slot} — the
                      // alias probe must not count it as "another"
                      // mapped alias of the shared extent
                      unmap_self_q <= ot_cpl_i.handle;
                      state_q      <= StMapMemReq;
                    end else begin
                      pg_op_q     <= APU_VGPAGES_OP_FREE;
                      pg_base_q   <= 32'(ot_cpl_i.entry.bind_offset -
                                         APU_VG_SHM_BASE);
                      pg_bytes_q  <= ot_cpl_i.entry.size[31:0];
                      pg_ret_q    <= StBindReq;
                      state_q     <= StPgReq;
                    end
                  end else begin
                    state_q <= StWrPrep;
                  end
                end
                APU_VG_CREATE_BLOB,
                APU_VG_RESOURCE_CREATE_2D,
                APU_VG_RESOURCE_CREATE_3D: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= APU_VG_ERR_RID;
                    state_q <= StWrPrep;
                  end else begin
                    state_q <= StBindReq;   // SETBIND offset/size
                  end
                end
                APU_VG_SET_SCANOUT, APU_VG_SET_SCANOUT_BLOB: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= APU_VG_ERR_RID;
                  end
                  state_q <= StWrPrep;
                end
                APU_VG_RESOURCE_UUID: begin
                  // X11 / DRI3 / Wayland cross-process dma-buf identity (W9.4)
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= APU_VG_ERR_RID;
                  end else begin
                    resp_ram[0] <= APU_VG_RESP_UUID;
                    resp_ram[6] <= 32'h4736_4C43; // "G6LC"
                    resp_ram[7] <= 32'h4056_4750; // version 4 UUID marker + "VGP"
                    resp_ram[8] <= {16'h8000 | rctx_q[15:0], 16'h0001};
                    resp_ram[9] <= rq6_q;
                    resp_n_q    <= 9'd10;
                  end
                  state_q <= StWrPrep;
                end
                APU_VG_RESOURCE_FLUSH: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= APU_VG_ERR_RID;
                  end
                  state_q <= StWrPrep;
                end
                APU_VG_TRANSFER_2D,
                APU_VG_TRANSFER_FROM_3D,
                APU_VG_TRANSFER_TO_3D: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK)
                    resp_ram[0] <= APU_VG_ERR_RID;
                  state_q <= StWrPrep;
                end
                APU_VG_UNREF: begin
                  if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                    resp_ram[0] <= APU_VG_ERR_RID;
                    state_q <= StWrPrep;
                  end else if (ot_cpl_i.entry.aux[0]) begin
                    // memory-backed blob: the pages belong to the
                    // DEVICE_MEMORY object (freed at vkFreeMemory)
                    state_q <= StWrPrep;
                  end else if (ot_cpl_i.entry.bind_offset != 64'h0) begin
                    // blob-owned mapped pages: return them to the
                    // allocator (bind_offset 0 = lazy create, nothing
                    // was ever allocated)
                    pg_op_q    <= APU_VGPAGES_OP_FREE;
                    pg_base_q  <= 32'(ot_cpl_i.entry.bind_offset -
                                      APU_VG_SHM_BASE);
                    pg_bytes_q <= ot_cpl_i.entry.size[31:0];
                    pg_ret_q   <= StWrPrep;
                    state_q    <= StPgReq;
                  end else begin
                    state_q <= StWrPrep;
                  end
                end
                // CTX_DESTROY (RESET_CTX): the sweep streams one SWEEP
                // completion per tombstoned entry — reap the resource
                // each owned — then a final OK carries the pinned count
                default: if (ot_cpl_i.status == APU_OBJTAB_SWEEP) begin
                  reap_kind_q <= ot_cpl_i.entry.kind;
                  reap_aux_q  <= ot_cpl_i.entry.aux;
                  reap_size_q <= ot_cpl_i.entry.size;
                  reap_gen_q  <= ot_cpl_i.entry.gen;
                  reap_slot_q <= ot_cpl_i.handle[15:0];
                  state_q     <= StReapDec;
                end else begin
                  state_q <= StWrPrep;
                end
              endcase
            end
          end
          StMapBlobChk: begin
            if (rq8_oob_q || (|map_size_q[63:32]) || (map_size_q[31:0] > rq8_rem_q)) begin
              resp_ram[0] <= APU_VG_ERR_PARAM;
              state_q     <= StWrPrep;
            end else if (map_bhi_ok_q && (rq8_q == map_boff32_q)) begin
              resp_ram[0] <= APU_VG_RESP_MAP_INFO;
              resp_ram[6] <= APU_VG_MAP_WC;
              resp_ram[7] <= rq8_q;
              resp_n_q    <= 9'd8;
              state_q     <= StWrPrep;
            end else if (map_memb_q) begin
              state_q <= StMapMemReq;
            end else begin
              pg_op_q    <= APU_VGPAGES_OP_FREE;
              pg_base_q  <= map_boff32_q;
              pg_bytes_q <= map_size_q[31:0];
              pg_ret_q   <= StMapAllocAt;
              state_q    <= map_bnz_q ? StPgReq : StMapAllocAt;
            end
          end
          StBindReq: if (ot_req_ready_i) state_q <= StBindCpl;
          StBindCpl: begin
            if (ot_cpl_valid_i) begin
              if (ot_cpl_i.status != APU_OBJTAB_OK) begin
                resp_ram[0] <= APU_VG_ERR_RID;
                state_q <= StWrPrep;
              end else if ((rtype_q == APU_VG_CREATE_BLOB && blob_mem_q) ||
                           rtype_q == APU_VG_RESOURCE_CREATE_2D ||
                           rtype_q == APU_VG_RESOURCE_CREATE_3D) begin
                state_q <= StAuxReq;   // record aux metadata (memory-backed or 2D/3D dims+fmt)
              end else if (rtype_q == APU_VG_MAP_BLOB && map_memb_q) begin
                map_cas_q <= !map_unmap_q && !map_dev_q && map_unb_q;
                state_q   <= StMapAuxReq;
              end else begin
                state_q <= StWrPrep;
              end
            end
          end

          // ---- SUBMIT_3D pump handoff -------------------------------------
          StXsFire: begin
            if (xs_ready_i) begin
              payload_b_q <= rq6_q;
              state_q <= StXsWait;
            end
          end
          StXsWait: begin
            if (xs_done_i) begin
              if (xs_fault_i) resp_ram[0] <= APU_VG_ERR_UNSPEC;
              state_q <= StWrPrep;
            end
          end

          // ---- response write into the first WRITE descriptor --------------
          StWrPrep: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            if (map_hold_q)
              $display("[DBG] reloc done rtype=%02x t=%0t", rtype_q, $time);
            if (resp_ram[0] >= APU_VG_ERR_UNSPEC)
              $display("[DBG] vgerr rtype=%02x resp=%08x trunc=%0d stage=%0d nd=%0d len=%x r7=%08x r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x r13=%08x ctx=%x t=%0t",
                       rtype_q, resp_ram[0], trunc_q, stage_q, ndesc_q,
                       read_len_q, req_ram[7], req_ram[8], req_ram[9],
                       req_ram[10], req_ram[11], req_ram[12], req_ram[13],
                       rctx_q, $time);
`endif
// pragma translate_on
            // §12.3 3d-d: relocation over (success or refusal) —
            // release the submission hold
            map_hold_q  <= 1'b0;
            wr_d_q      <= '0;
            wr_w_q      <= '0;
            resp_w0_q   <= resp_ram[0];
            if (desc_q[2'd0].write) begin
              resp_addr_q <= desc_q[2'd0].addr;
              resp_left_q <= desc_q[2'd0].len;
            end else begin
              resp_addr_q <= '0; resp_left_q <= '0;
            end
            used_q      <= computed_used_w;
            used_nowr_q <= computed_used_w - 32'({resp_n_q, 2'b00});
            state_q     <= StWrFind;
          end
          StWrFind: begin
            if (4'(wr_d_q) >= 4'(ndesc_q) ||
                desc_q[wr_d_q[1:0]].write) begin
              if (4'(wr_d_q) < 4'(ndesc_q)) begin
                resp_addr_q       <= desc_q[wr_d_q[1:0]].addr;
                mem_addr_q        <= desc_q[wr_d_q[1:0]].addr;
                mem_wdata_q[63:32]<= desc_q[wr_d_q[1:0]].addr[2] ? resp_w0_q : 32'h0;
                mem_wdata_q[31:0] <= desc_q[wr_d_q[1:0]].addr[2] ? 32'h0     : resp_w0_q;
                mem_wstrb_q       <= desc_q[wr_d_q[1:0]].addr[2] ? 8'hF0 : 8'h0F;
                resp_left_q       <= desc_q[wr_d_q[1:0]].len;
                state_q           <= StWrFire;
              end else begin
                used_q  <= used_nowr_q;
                state_q <= StDone;
              end
            end else begin
              wr_d_q <= wr_d_q + 2'd1;
            end
          end
          StWrFire: begin
            resp_wnxt_q <= resp_ram[RespIdxBits'(wr_w_q + 9'd1)];
            if (mem_ready_i) state_q <= StWrCap;
          end
          StWrCap: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) begin
                mem_fault_q <= 1'b1;
                used_q <= used_q - 32'd4;
              end
              wr_w_q      <= wr_w_q + 9'd1;
              resp_addr_q <= resp_addr_q + 64'd4;
              mem_addr_q  <= resp_addr_q + 64'd4;
              mem_wstrb_q <= !(resp_addr_q[2]) ? 8'hF0 : 8'h0F;
              resp_left_q <= resp_left_q - 32'd4;
              if (wr_w_q + 9'd1 >= resp_n_q || resp_left_q <= 32'd4)
                state_q <= StDone;
              else begin
                mem_wdata_q[63:32] <= !resp_addr_q[2] ? resp_wnxt_q : 32'h0;
                mem_wdata_q[31:0]  <= !resp_addr_q[2] ? 32'h0       : resp_wnxt_q;
                state_q <= StWrFire;
              end
            end
          end

          // ---- completion ----------------------------------------------------
          StDone: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] vgdone rtype=%02x flags=%08x used=%0d fid=%016x ring=%0d t=%0t",
                     rtype_q, rflags_q, used_q, rfence_q, rring_q, $time);
`endif
// pragma translate_on
            if ((rflags_q & APU_VG_FLAG_FENCE) != 32'h0)
              state_q <= StFence;
            else                            state_q <= StIdle;
          end
          StFence: state_q <= StIdle;
          default: state_q <= StIdle;
        endcase
      end
    end

    function automatic logic [63:0] compute_used();
      logic [31:0] rd_used;
      if (rtype_q == APU_VG_SUBMIT_3D)
        rd_used = 32'd32 + payload_b_q;
      else if (need_q == 9'd0)
        rd_used = read_len_q;                   // unknown: all staged
      else if (read_len_q < 32'(need_q) * 32'd4)
        rd_used = read_len_q;                   // truncated
      else
        rd_used = 32'(need_q) * 32'd4;
      return 64'(rd_used) + 64'(resp_n_q) * 64'd4;
    endfunction

    // SUBMIT_3D handoff fields
    logic unused;
    assign unused = testmode_i | ot_req_ready_i | (|ot_cpl_i) |
                    (|op_cpl_i) | (|cr_cpl_i) | (|sm_cpl_pl_i);
    localparam logic [127:0] MASK_XS_FIRE = (128'd1 << StXsFire);
    assign xs_ndesc_o = ndesc_q;
    assign xs_off_o   = 32'd32;
    assign xs_bytes_o = rq6_q;
    assign xs_ctx_o   = 8'(rctx_q);
    assign xs_valid_o = MASK_XS_FIRE[state_q];
    assign xs_desc_o  = desc_q;
  end
endmodule

// Fixture wrapper for the *_SYNTH=1 screens: identical port list so
// read_slang can sweep -GEnable.
module g6lc_apu_vgctl_fixture
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_vg_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable      = 1'b0,
  parameter int unsigned NumCapsets  = 1,
  parameter int unsigned NumScanouts = 0,
  parameter int unsigned DispWidth   = 640,
  parameter int unsigned DispHeight  = 480
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  input  logic            testmode_i,
  input  logic            chain_valid_i,
  output logic            chain_ready_o,
  input  logic [3:0]      chain_n_i,
  input  apu_vg_desc_t [APU_VG_MAX_DESC-1:0] chain_desc_i,
  output logic            mem_req_o,
  output logic            mem_we_o,
  output logic            mem_dom_o,
  output logic [63:0]     mem_addr_o,
  output logic [63:0]     mem_wdata_o,
  output logic [7:0]      mem_wstrb_o,
  input  logic            mem_ready_i,
  input  logic            mem_rvalid_i,
  input  logic [63:0]     mem_rdata_i,
  input  logic            mem_err_i,
  output logic            mem_fault_o,
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  output logic             pg_req_valid_o,
  input  logic             pg_req_ready_i,
  output apu_vgpages_req_t pg_req_o,
  input  logic             pg_cpl_valid_i,
  output logic             pg_cpl_ready_o,
  input  apu_vgpages_cpl_t pg_cpl_i,
  output logic            op_req_valid_o,
  input  logic            op_req_ready_i,
  output apu_objpay_req_t op_req_o,
  input  logic            op_cpl_valid_i,
  output logic            op_cpl_ready_o,
  input  apu_objpay_cpl_t op_cpl_i,
  output logic            cr_req_valid_o,
  input  logic            cr_req_ready_i,
  output apu_cmdrec_req_t cr_req_o,
  input  logic            cr_cpl_valid_i,
  output logic            cr_cpl_ready_o,
  input  apu_cmdrec_cpl_t cr_cpl_i,
  output logic            sm_req_o,
  output apu_sh_sm_req_t  sm_req_pl_o,
  input  logic            sm_gnt_i,
  input  logic            sm_cpl_i,
  input  apu_sh_sm_cpl_t  sm_cpl_pl_i,
  output logic            xs_valid_o,
  input  logic            xs_ready_i,
  output apu_vg_desc_t [APU_VG_MAX_DESC-1:0] xs_desc_o,
  output logic [3:0]      xs_ndesc_o,
  output logic [31:0]     xs_off_o,
  output logic [31:0]     xs_bytes_o,
  output logic [7:0]      xs_ctx_o,
  input  logic            xs_done_i,
  input  logic            xs_fault_i,
  output logic            ctx_kill_valid_o,
  output logic [7:0]      ctx_kill_id_o,
  output logic            hold_o,
  input  logic            drain_idle_i,
  output logic            busy_o,
  output logic            done_o,
  output logic [31:0]     used_len_o,
  output logic            fence_done_o,
  output logic [63:0]     fence_id_o,
  output logic [7:0]      fence_ring_o,
  output apu_vg_scanout_t scanout_o,
  output logic            scanout_flush_o
);
  g6lc_apu_vgctl #(
    .Enable(Enable), .NumCapsets(NumCapsets),
    .NumScanouts(NumScanouts),
    .DispWidth(DispWidth), .DispHeight(DispHeight)) i_dut (.*);
endmodule
