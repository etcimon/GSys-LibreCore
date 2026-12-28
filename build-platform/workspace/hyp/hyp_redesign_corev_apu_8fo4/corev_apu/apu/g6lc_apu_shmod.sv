// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// ShaderCore commit scanner (§7a of
// architecture/uncore/apu-vulkan-engine.md).  `wr_*` stages module
// words into the slot's program SRAM; `commit_i` zero-fills the
// slot's tables, walks the module once enforcing the 4a subset
// (mirroring tools/shader/spirv_scan.py word-for-word), fills the
// tc_sram tables and reports {ok | fault{code,opcode,word}}.
// `retire_i` marks the slot dead.
//
// Table geometry (per slot, all tc_sram): program 1 w/word,
// type 3 w/id, const 16 w/id, member 2 w/entry, decor 2 w/id,
// var 2 w/id, regmap 1 w/id, init 2 w/entry, block 1 w/label,
// phi 5 w/result-id, entry 4 w.  regmap = {tag[31:30] (0 reg/1 const),
// aux[29:26] (const word count), type_id[25:16], idx[15:0]}.
// var word0 = {flags[3:0][31:28], builtin[7:0], binding[7:0],
// set[7:0], storage[3:0]}; phi row (§7c, one per OpPhi result id,
// keyed by that id): word0 = parent/value pair count (1..4), word k
// (1..4) = {parent label id[31:16], value id[15:0]}, in operand
// order — spirv_scan.py phi_words() emits the same layout.
// OpMemberDecorate targets are staged in a MDN-entry flop window
// (they precede the OpTypeStruct they annotate); <=16 OpBranch
// targets are queued and re-checked forward-only after the walk.
// An id operand >= ShaderIds faults FWDREF on table reads (a Python
// dict miss) or BOUND on table writes/results.
//
// Timing impact: one SRAM access per phase, ~2-5 phases per module
// word plus a ShaderIds-cycle table clear at commit start.  The
// wave/TB read ports are owned by the scanner while busy_o (shcore
// serializes commit and dispatch in 4a).
//
// Review checklist: async active-low reset; single always_ff;
// all tables tc_sram; Enable=0 ties outputs off, no datapath.
// Array ports are packed (Verilator-5.008 lesson).

module g6lc_apu_shmod
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable        = 1'b0,
  parameter int unsigned ShaderSlots   = 8,
  parameter int unsigned ShaderIds     = 1024,
  parameter int unsigned ShaderRegs    = 1024,
  // A std140 single_struct_array compute shader is about 2200
  // SPIR-V words, which wrapped a 2048-word slot.
  parameter int unsigned ShaderWords   = 8192,
  parameter int unsigned ShaderMembers = 256,
  parameter int unsigned ShaderInit    = 256,
  // G3a-i: function table bound (OpFunction bodies beyond the entry)
  // and the param-index table bound per function
  parameter int unsigned MaxFuncs      = 16,
  parameter int unsigned MaxParams     = 8,
  parameter bit          OrderedQuadsEn = 1'b0
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         testmode_i,
  // module word staging (slot program SRAM)
  input  logic         wr_en_i,
  input  logic [2:0]   wr_slot_i,
  input  logic [15:0]  wr_addr_i,
  input  logic [31:0]  wr_data_i,
  // commit / retire
  input  logic         commit_i,
  input  apu_sh_commit_t commit_pl_i,
  output logic         busy_o,
  output logic         done_o,
  output apu_sh_cpl_t  done_pl_o,
  input  logic         retire_i,
  input  logic [2:0]   retire_slot_i,
  // COMPUTE-H1: specialization pairs for this FILL.  spec_n_i == 0
  // keeps the SPIR-V default literals.
  input  logic [5:0]    spec_n_i,
  input  logic [1023:0] spec_id_i,
  input  logic [1023:0] spec_val_i,
  input  logic [1023:0] spec_val_hi_i,
  // wave/TB read ports (1-cycle SRAM latency; !busy_o only)
  input  logic [2:0]   rd_slot_i,
  input  logic [15:0]  prog_addr_i,
  // TP3a-3f: dedicated lookahead word address for port 1.  During la_ok it
  // is prog_addr_i+1 (the execute pair's word B); during the W_LD0/W_LD1
  // operand-load window it is the front-end lookahead address so port 1
  // streams N+1 at 1 word/cycle while port 0 streams N's operands.
  input  logic [15:0]  prog_addr2_i,
  output logic [31:0]  prog_data_o,
  // TP3a-3e: second program word at prog_addr2_i, read-only.  Feeds the
  // shwave lookahead's operand-word capture (la_full_w).
  output logic [31:0]  prog_data2_o,
  input  logic [9:0]   type_id_i,
  output logic [95:0]  type_data_o,
  input  logic [9:0]   const_id_i,
  output logic [511:0] const_data_o,
  input  logic [9:0]   memb_id_i,
  output logic [63:0]  memb_data_o,
  input  logic [9:0]   decor_id_i,
  output logic [63:0]  decor_data_o,
  input  logic [9:0]   var_id_i,
  output logic [63:0]  var_data_o,
  input  logic [9:0]   rm_id_i,
  output logic [31:0]  rm_data_o,
  input  logic [9:0]   init_id_i,
  output logic [79:0]  init_data_o,
  input  logic [9:0]   blk_id_i,
  output logic [31:0]  blk_data_o,
  input  logic [9:0]   phi_id_i,
  output logic [159:0] phi_data_o,
  // G3a-i: func row {npar[31:28], pbase[27:16], off[15:0]} keyed by
  // function id; param row {rows[11:8], rf[7:0]} keyed by the
  // function's param base + ordinal
  input  logic [9:0]   func_id_i,
  output logic [31:0]  func_data_o,
  input  logic [9:0]   parm_id_i,
  output logic [15:0]  parm_data_o,
  output logic [127:0] entry_data_o
);
  if (!Enable) begin : gen_off
    assign busy_o = 1'b0;      assign done_o = 1'b0;
    assign done_pl_o = '0;
    assign prog_data_o = '0;   assign prog_data2_o = '0;
    assign type_data_o = '0;
    assign const_data_o = '0;  assign memb_data_o = '0;
    assign decor_data_o = '0;  assign var_data_o = '0;
    assign rm_data_o = '0;     assign init_data_o = '0;
    assign blk_data_o = '0;    assign phi_data_o = '0;
    assign func_data_o = '0;   assign parm_data_o = '0;
    assign entry_data_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | wr_en_i |
                    (|wr_slot_i) | (|wr_addr_i) | (|wr_data_i) |
                    commit_i | (|commit_pl_i) | retire_i |
                    (|retire_slot_i) | (|rd_slot_i) |
                    (|prog_addr_i) | (|type_id_i) | (|const_id_i) |
                    (|memb_id_i) | (|decor_id_i) | (|var_id_i) |
                    (|rm_id_i) | (|init_id_i) | (|blk_id_i) |
                    (|phi_id_i) | (|func_id_i) | (|parm_id_i);
  end else begin : gen_on
    localparam int unsigned SW  = $clog2(ShaderSlots);
    localparam int unsigned PW  = $clog2(ShaderSlots * ShaderWords);
    localparam int unsigned LSW = $clog2(ShaderWords);
    localparam int unsigned IW  = $clog2(ShaderIds);
    localparam int unsigned MW  = $clog2(ShaderMembers);
    localparam int unsigned INW = $clog2(ShaderInit);
    localparam int unsigned OPB = 32;   // operand staging words
    localparam int unsigned MDN = 64;   // pending member-decor window
    localparam int unsigned PTSN = 8;   // lgpt PointSize access-chain CAM
    localparam int unsigned BRN = 128;  // queued branch targets
    localparam int unsigned CFD = 8;    // commit loop-nesting bound (CfDepth)
    localparam int unsigned PTW = $clog2(MaxFuncs * MaxParams);
    localparam int unsigned CLN = BRN;  // queued call targets

    // ---- table SRAM port signals ---------------------------------------
    logic                  pr_req, pr_we;
    logic [PW-1:0]         pr_addr;
    logic [31:0]           pr_wdata, pr_rdata, pr2_rdata;
    logic                  ty_req, ty_we;
    logic [IW+SW-1:0]      ty_addr;
    logic [95:0]           ty_wdata, ty_rdata;
    logic                  co_req, co_we;
    logic [IW+SW-1:0]      co_addr;
    logic [511:0]          co_wdata, co_rdata;
    logic                  de_req, de_we;
    logic [IW+SW-1:0]      de_addr;
    logic [63:0]           de_wdata, de_rdata;
    logic                  va_req, va_we;
    logic [IW+SW-1:0]      va_addr;
    logic [63:0]           va_wdata, va_rdata;
    logic                  rm_req, rm_we;
    logic [IW+SW-1:0]      rm_addr;
    logic [31:0]           rm_wdata, rm_rdata;
    logic                  bk_req, bk_we;
    logic [IW+SW-1:0]      bk_addr;
    logic [31:0]           bk_wdata, bk_rdata;
    logic                  mb_req, mb_we;
    logic [MW+SW-1:0]      mb_addr;
    logic [63:0]           mb_wdata, mb_rdata;
    logic                  in_req, in_we;
    logic [INW+SW-1:0]     in_addr;
    logic [79:0]           in_wdata, in_rdata;
    logic                  en_req, en_we;
    logic [SW-1:0]         en_addr;
    logic [127:0]          en_wdata, en_rdata;
    logic                  ph_req, ph_we;
    logic [IW+SW-1:0]      ph_addr;
    logic [159:0]          ph_wdata, ph_rdata;
    // G3a-i: function table (per id) + param RF-index table
    logic                  fu_req, fu_we;
    logic [IW+SW-1:0]      fu_addr;
    logic [31:0]           fu_wdata, fu_rdata;
    logic                  pt_req, pt_we;
    logic [SW+PTW-1:0]     pt_addr;
    logic [15:0]           pt_wdata, pt_rdata;

    // ---- FSM state ------------------------------------------------------
    typedef enum logic [4:0] {
      S_IDLE, S_CLR, S_HDR, S_IW, S_IW_END, S_W0, S_W0D, S_LD, S_DEC, S_OP,
      S_DRC, S_MDC, S_TYC, S_TYC_K, S_CON, S_CCAT, S_WGS0, S_WGS, S_M16_WG, S_VRB, S_VRB2,
      S_RES, S_RES_GO, S_BRC, S_ENT, S_DONE, S_PTS, S_BRP, S_MDF0, S_MDF
    } st_e;
    st_e st_q, st_io_q;
    logic [2:0]  slot_q, slot_a_q, slot_b_q, slot_c_q, slot_d_q, slot_e_q;
    logic [15:0] nw_q, at_q, i_q, nl_q;
    logic [31:0] w0_q;
    logic [31:0] ops_q [OPB];
    logic [15:0] opc_q, wc_q;
    logic [7:0]  ph_q;
    logic [IW-1:0] clr_q;
    logic [15:0] n_regs_q, n_init_q, n_memb_q, scratch_q, slab_q;
    // 9 bits: maxComputeWorkGroupSize.x/y reach 256 (Vulkan 1.4
    // maxComputeWorkGroupInvocations); z stays <=64 but shares the width.
    logic [8:0]  lx_q, ly_q, lz_q;
    logic [15:0] moff_end_q;
    logic [15:0] entry_off_q;
    logic [9:0]  glsl_id_q, elem_q;
    logic        entry_seen_q, in_func_q;
    // G3a-i multi-function scan state: entry function id, running
    // function {id, offset, param count, param-table base}, fn_head
    // marks the OpFunctionParameter window (before the first label),
    // is_par marks an OpFunctionParameter ride through S_RES
    logic [15:0] ent_fn_q, fn_at_q, fn_id_q;
    logic [4:0]  fn_cnt_q, fn_par_q;
    logic [PTW-1:0] fn_pb_q;
    logic        fn_head_q, is_par_q;
    // G3a-i: FS late-Z flags for the entry record
    logic        fs_late_q, fs_fdepth_q;
    // fragmentShaderBarycentric: FS declares BaryCoordKHR /
    // BaryCoordNoPerspKHR → entry.word3[24] tells the rasterizer to
    // emit the 24 B barycentric payload at FS-in record +144
    logic        fs_bary_q;
    // largePoints PointCoord: FS declares the PointCoord builtin →
    // entry.fs_pcoord tells the rasterizer to emit the 8 B {s,t} vec2
    // at FS-in record +168 for point-primitive fragments
    logic        fs_pcoord_q;
    logic        fs_coord_q;
    typedef enum logic [3:0] { IlOff, IlCap, IlExt, IlMode, IlBody,
                               IlHeld, IlReleased, IlReturn, IlDone } il_e;
    il_e il_q, il_d;
    logic il_bad;
    // TP5: VS vertex-cache purity — a module is reuse-unsafe when it can
    // produce a global memory side-effect a cache hit would skip.  An
    // OpImageWrite (99) or any atomic (227..242; a VS has no workgroup
    // shared memory so every VS atomic is global) is unconditionally
    // unsafe; an OpStore (62) is unsafe only when it can reach an SSBO,
    // i.e. the module also declares an SBUF storage-class variable.
    logic        vs_sidefx_q, vs_store_q, vs_sbuf_q;
    // lgpt largePoints: detect whether this module's VS writes
    // gl_PointSize (VS-out record slot 9 fresh).  ptsz_base_q is the
    // gl_PerVertex OUTPUT block variable id; ptsz_midx_q is the member
    // ordinal whose BuiltIn is PointSize; ptsz_ptr_q[] is a small CAM of
    // OpAccessChain result-ids proven to address that member, checked
    // against each OpStore pointer.  vs_ptsz_q latches on the first hit.
    logic        vs_ptsz_q;
    logic [9:0]  ptsz_base_q;
    logic        ptsz_base_v_q;
    logic [4:0]  ptsz_midx_q;
    logic        ptsz_midx_v_q;
    logic [9:0]  ptsz_ptr_q [PTSN];
    logic [3:0]  ptsz_np_q;
    // pending single access-chain->const-index check (compile-time only):
    // the result-id to record and the index const-id to read back.
    logic [9:0]  ptsi_res_q, ptsi_cid_q;
    // queued OpFunctionCall targets — existence-checked at S_BRC
    // (a call's target may be defined later in the module)
    logic [15:0] cl_at_q [CLN];
    logic [9:0]  cl_id_q [CLN];
    logic [7:0]  cl_n_q;
    logic [15:0] esize_q, stride_q, sz_q, voff_q, nat_off_q;
    // logical word count of the struct / array type being committed
    // (lwe_q: one array element).  A value of such a type lives in the
    // register file as its logical image, 4 words per row.
    logic [15:0] lw_q, lwe_q;
    logic [511:0] crow_q;
    logic [4:0]   cn_q, cn_i_q;
    // member-decor window
    logic [9:0]  md_id_q  [MDN];
    logic [4:0]  md_m_q   [MDN];
    logic [15:0] md_off_q [MDN];
    logic [15:0] md_ms_q  [MDN];
    logic [7:0]  md_fl_q  [MDN];
    logic [6:0]  md_bi_q  [MDN];   // member BuiltIn id (7'h7F = none)
    logic        sbi_q;            // struct member0 carries a builtin
    // graphics stages: execution model, Location masks, interface-var
    // flags nibble for the row currently being committed
    logic [3:0]  em_q;
    logic [7:0]  in_mask_q, out_mask_q;
    logic [3:0]  vfl_q;
    logic [6:0]  md_n_q;
    // forward-branch & call check queues (H-PT1 + H-PT2: 1-cycle deferred dw_br_q / dw_cl_q!)
    logic [15:0] br_at_q [BRN];
    logic [9:0]  br_tg_q [BRN];
    logic [7:0]  br_n_q;
    logic [4:0]  br_k_q, br_kn_q;
    st_e         br_ret_q;
    logic        br_adv_at_q;
    logic        dw_br_q, dw_cl_q;
    logic [6:0]  dw_br_idx_q, dw_cl_idx_q;
    logic [15:0] dw_br_at_q, dw_cl_at_q;
    logic [9:0]  dw_br_tg_q, dw_cl_id_q;
    for (genvar gb = 0; gb < BRN; gb++) begin : g_br_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          br_at_q[gb] <= '0;
          br_tg_q[gb] <= '0;
        end else if (dw_br_q && (dw_br_idx_q == 7'(gb))) begin
          br_at_q[gb] <= dw_br_at_q;
          br_tg_q[gb] <= dw_br_tg_q;
        end
      end
    end
    for (genvar gc = 0; gc < CLN; gc++) begin : g_cl_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          cl_at_q[gc] <= '0;
          cl_id_q[gc] <= '0;
        end else if (dw_cl_q && (dw_cl_idx_q == 7'(gc))) begin
          cl_at_q[gc] <= dw_cl_at_q;
          cl_id_q[gc] <= dw_cl_id_q;
        end
      end
    end
    // structured-flow commit state (4b): mp_q = previous instruction was
    // OpLoopMerge/OpSelectionMerge; lp_* = open loop {merge,continue} stack
    logic        mp_q;
    logic [9:0]  lp_m_q [CFD];
    logic [9:0]  lp_c_q [CFD];
    logic [3:0]  lp_n_q;
    // deferred single-row writes from S_OP (land next cycle)
    logic        dw_rm_q, dw_bk_q, dw_ph_q;
    logic [9:0]  dw_rm_id_q, dw_bk_id_q, dw_ph_id_q;
    logic [31:0] dw_rm_w_q, dw_bk_w_q;
    logic [159:0] dw_ph_w_q;
    // G3a-i: deferred function-row and param-row writes
    logic        dw_fn_q, dw_pt_q;
    logic [9:0]  dw_fn_id_q;
    logic [31:0] dw_fn_w_q;
    logic [PTW-1:0] dw_pt_id_q;
    logic [15:0]    dw_pt_w_q;
    // fault
    logic [7:0]  fl_code_q;
    logic [15:0] fl_opc_q, fl_word_q;
    logic        fail_q;
    logic [ShaderSlots-1:0] live_q;
    logic        busy_q;
    assign busy_o = busy_q;

    // type row fields (w0..w2 packed in one 96-bit row)
    wire [3:0]  ty_kind    = ty_rdata[3:0];
    wire [2:0]  ty_comps   = ty_rdata[7:5];
    wire [2:0]  ty_cols    = ty_rdata[10:8];
    wire [3:0]  ty_storage = ty_rdata[14:11];
    wire [9:0]  ty_elem    = ty_rdata[24:15];
    wire [15:0] ty_size    = ty_rdata[79:64];
    // logical words of a value of the type row in hand.  Struct rows
    // carry it in the length slot [63:48], array rows in the member-base
    // slot [47:32] (each unused by that kind); every other kind is
    // size/4.
    wire [15:0] ty_lw      = (ty_kind == APU_SH_TK_STRUCT) ? ty_rdata[63:48]
                           : (ty_kind == APU_SH_TK_ARRAY)  ? ty_rdata[47:32]
                           : (ty_kind == APU_SH_TK_VEC)
                             ? 16'(ty_comps) *
                               ((ty_size > 16'(ty_comps) * 16'd4) ? 16'd2
                                                                    : 16'd1)
                           : ((ty_kind == APU_SH_TK_INT ||
                               ty_kind == APU_SH_TK_FLOAT) &&
                              ty_size < 16'd4)
                             ? 16'd1
                           : 16'(ty_size >> 2);

    // ---- mdecor window lookups (combinational) ------------------------
    // H-PT2 parallel genvar member-decoration CAM + binary-tree f_msb64 (0 64-iter serial loop!)
    logic [63:0] md_d_mask_w, md_s_mask_w;
    for (genvar t = 0; t < 64; t++) begin : g_md_cam
      if (t < MDN) begin : g_live
        wire en = (7'(t) < md_n_q) && (md_id_q[t] == ops_q[0][9:0]);
        assign md_d_mask_w[t] = en && (md_m_q[t] == ops_q[1][4:0]);
        assign md_s_mask_w[t] = en && (md_m_q[t] == 5'(ph_q >> 1));
      end else begin : g_pad
        assign md_d_mask_w[t] = 1'b0;
        assign md_s_mask_w[t] = 1'b0;
      end
    end
    wire        md_found_d = |md_d_mask_w;
    wire        md_found_s = |md_s_mask_w;
    wire [6:0]  md_hit_d   = md_found_d ? {1'b0, g6lc_apu_bitops_pkg::f_msb64(md_d_mask_w)} : md_n_q;
    wire [6:0]  md_hit_s   = md_found_s ? {1'b0, g6lc_apu_bitops_pkg::f_msb64(md_s_mask_w)} : md_n_q;
    wire [15:0] mdv_off    = md_found_s ? md_off_q[md_hit_s[5:0]] : 16'h0;
    wire [15:0] mdv_ms     = md_found_s ? md_ms_q[md_hit_s[5:0]]  : 16'h0;
    wire [7:0]  mdv_fl     = md_found_s ? md_fl_q[md_hit_s[5:0]]  : 8'h0;
    wire [6:0]  mdv_bi     = md_found_s ? md_bi_q[md_hit_s[5:0]]  : 7'h7F;

    // G3a-i: members without an Offset decoration take the natural
    // packed layout — a running total of the preceding members' sizes
    // (carry/borrow structs carry no decorations).
    wire [15:0] moff_w = md_found_s ? mdv_off : nat_off_q;
    // largePoints: a gl_PerVertex builtin member lands on its VS-out
    // RECORD slot, not the packed member offset — Position->0,
    // PointSize->APU_SH_VARY_PTSZ (slot 9).  Clip/CullDistance keep
    // moff_w (still VF_DROP via MF_DROP); non-builtin members (mdv_bi
    // == 7'h7F) keep moff_w.  Only gl_PerVertex may carry builtin
    // members (S_TY validation), so this cannot fire on a plain struct.
    wire [15:0] memb_rec_off =
        (mdv_bi == APU_SH_BI_POSITION)  ? 16'd0 :
        (mdv_bi == APU_SH_BI_POINTSIZE) ? 16'(APU_SH_VARY_PTSZ) :
        moff_w;

    // ---- opcode predicates -------------------------------------------
    function automatic logic is_accepted(input logic [15:0] o);
      unique case (o)
        // Opcode labels are generated from tools/shader/sh_opcodes.py
        // (gen_sh_opcodes.py); edit the table, not this list.
        // GEN-BEGIN sh_opcodes:accept
        0,1,3,4,5,6,7,8,10,11,12,14,15,16,17,19,20,21,22,23,24,25,26,27,28,
        29,30,32,33,41,42,43,44,46,48,49,50,51,52,54,55,56,57,59,60,61,62,
        63,65,66,68,71,72,77,78,79,80,81,82,83,84,86,87,88,89,90,91,92,93,
        94,95,96,97,98,99,100,103,104,105,106,107,109,110,111,112,113,114,
        115,116,117,120,124,126,127,128,129,130,131,132,133,134,135,136,137,
        138,139,140,141,142,143,144,145,146,147,148,149,150,151,152,154,155,
        156,157,164,165,166,167,168,169,170,171,172,173,174,175,176,177,178,
        179,180,181,182,183,184,185,186,187,188,189,190,191,194,195,196,197,
        198,199,200,201,202,203,204,205,207,208,209,210,211,212,213,214,215,
        218,219,220,221,224,225,227,228,229,230,232,233,234,235,236,237,238,
        239,240,241,242,245,246,247,248,249,250,251,252,253,254,255,16'd333,
        16'd334,16'd335,16'd336,16'd337,16'd338,16'd339,16'd340,16'd341,
        16'd342,16'd343,16'd344,16'd345,16'd346,16'd347,16'd348,16'd349,
        16'd350,16'd351,16'd352,16'd353,16'd354,16'd355,16'd356,16'd357,
        16'd358,16'd359,16'd360,16'd361,16'd362,16'd363,16'd364,16'd365,
        16'd366,16'd400,16'd401,16'd402,16'd4416,16'd4431,16'd4450,16'd4451,
        16'd4452,16'd4453,16'd4454,16'd4455,16'd5110,16'd5111,16'd5380,
        16'd5381,16'd5630,16'd5631:
        // GEN-END
          is_accepted = 1'b1;
        default: is_accepted = 1'b0;
      endcase
    endfunction
    function automatic logic has_result(input logic [15:0] o);
      unique case (o)
        // Opcode labels are generated from tools/shader/sh_opcodes.py
        // (gen_sh_opcodes.py); edit the table, not this list.
        // GEN-BEGIN sh_opcodes:result_shmod
        1,60,61,65,66,68,77,78,79,80,81,82,83,84,86,87,88,89,90,91,92,93,94,
        95,96,97,98,100,103,104,105,106,107,109,110,111,112,113,114,115,116,
        117,120,124,126,127,128,129,130,131,132,133,134,135,136,137,138,139,
        140,141,142,143,144,145,146,147,148,149,150,151,152,154,155,156,157,
        164,165,166,167,168,169,170,171,172,173,174,175,176,177,178,179,180,
        181,182,183,184,185,186,187,188,189,190,191,194,195,196,197,198,199,
        200,201,202,203,204,205,207,208,209,210,211,212,213,214,215,227,229,
        230,232,233,234,235,236,237,238,239,240,241,242,245,16'd333,16'd334,
        16'd335,16'd336,16'd337,16'd338,16'd339,16'd340,16'd341,16'd342,
        16'd343,16'd344,16'd345,16'd346,16'd347,16'd348,16'd349,16'd350,
        16'd351,16'd352,16'd353,16'd354,16'd355,16'd356,16'd357,16'd358,
        16'd359,16'd360,16'd361,16'd362,16'd363,16'd364,16'd365,16'd366,
        16'd400,16'd401,16'd402,16'd4431,16'd4450,16'd4451,16'd4452,
        16'd4453,16'd4454,16'd4455,16'd5110,16'd5111,16'd5631:
        // GEN-END
          has_result = 1'b1;
        default: has_result = 1'b0;
      endcase
    endfunction
    // result-bearing opcodes that carry a struct / array value through
    // every register row; any other opcode with such a result type is
    // refused at commit (accepted means executed)
    function automatic logic agg_ok(input logic [15:0] o);
      unique case (o)
        // GEN-BEGIN sh_opcodes:agg_result
        1,12,57,61,80,81,82,83,149,150,151,152,169,245,16'd400:
        // GEN-END
          agg_ok = 1'b1;
        default: agg_ok = 1'b0;
      endcase
    endfunction
    function automatic logic is_type_op(input logic [15:0] o);
      unique case (o)
        19,20,21,22,23,24,25,26,27,28,29,30,32,33: is_type_op = 1'b1;
        default: is_type_op = 1'b0;
      endcase
    endfunction
    // Last matching SpecId wins.  A miss keeps the SPIR-V literal.
    function automatic logic [31:0] f_spec(
        input logic [31:0] id, input logic [31:0] dflt, input logic hit);
      f_spec = dflt;
      if (hit) begin
        for (int i = 0; i < 32; i++) begin
          if (i < 32'(spec_n_i) &&
              spec_id_i[32*i +: 32] == id)
            f_spec = spec_val_i[32*i +: 32];
        end
      end
    endfunction
    // 64-bit specialization: the high word of the same {id,lo,hi} entry.
    function automatic logic [31:0] f_spec_hi(
        input logic [31:0] id, input logic [31:0] dflt, input logic hit);
      f_spec_hi = dflt;
      if (hit) begin
        for (int i = 0; i < 32; i++) begin
          if (i < 32'(spec_n_i) &&
              spec_id_i[32*i +: 32] == id)
            f_spec_hi = spec_val_hi_i[32*i +: 32];
        end
      end
    endfunction
    function automatic logic is_const_op(input logic [15:0] o);
      unique case (o)
        41,42,43,44,46,48,49,50,51: is_const_op = 1'b1;
        default: is_const_op = 1'b0;
      endcase
    endfunction
    function automatic logic is_ext450(input logic [15:0] n);
      unique case (n)
        1,2,3,4,5,6,7,8,9,10,
        // G3a-ii: §7d SFU transcendentals and hyperbolics
        // (Sin..Atanh + Atan2, Pow, Exp, Log, Exp2, Log2)
        13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,
        // G3a-i: determinant/inverse, modf/frexp/ldexp, the pack and
        // unpack family, faceforward/reflect/refract, the integer
        // find-msb/lsb ops, and the N-prefixed min/max/clamp
        31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,48,
        49,50,51,52,53,54,55,56,57,58,60,61,62,63,64,
        66,67,68,69,70,71,72,73,74,75,79,80,81: is_ext450 = 1'b1;
        default: is_ext450 = 1'b0;
      endcase
    endfunction
    function automatic logic is_dec_id(input logic [15:0] d);
      // 21 Volatile / 23 Coherent are inert; add NoPerspective(13), Flat(14),
      // Patch(15), Centroid(16), Sample(17), Stream(29), PerVertexKHR(5285),
      // NonUniform(5300) for Vulkan 1.4 barycentric / descriptorIndexing / tess / GS
      unique case (d)
        0,1,2,3,6,11,13,14,15,16,17,19,20,21,23,24,25,26,29,30,33,34,42,
        16'd5285,16'd5300: is_dec_id = 1'b1;
        default: is_dec_id = 1'b0;
      endcase
    endfunction
    function automatic logic is_dec_mbr(input logic [15:0] d);
      unique case (d)
        0,1,4,5,7,11,13,14,21,23,24,25,29,35,42,16'd5285: is_dec_mbr = 1'b1;
        default: is_dec_mbr = 1'b0;
      endcase
    endfunction
    function automatic logic is_sc_ok(input logic [3:0] s);
      unique case (s)
        APU_SH_SC_UNIFORMCONST, APU_SH_SC_INPUT, APU_SH_SC_OUTPUT,
        APU_SH_SC_UNIFORM,
        APU_SH_SC_WORKGROUP, APU_SH_SC_PRIVATE, APU_SH_SC_FUNCTION,
        APU_SH_SC_PUSHCONST, APU_SH_SC_IMAGE, APU_SH_SC_SBUF:
          is_sc_ok = 1'b1;
        default: is_sc_ok = 1'b0;
      endcase
    endfunction
    // id-level builtins accepted by OpDecorate; stage legality is
    // checked per variable in S_VRB (compute keeps 24..29 only)
    function automatic logic is_bi_ok(input logic [15:0] b);
      unique case (b)
        0,1,3,4,7,8,9,10,11,12,13,14,15,16,17,18,19,20,22,23,
        24,25,26,27,28,29,
        36,38,40,41,42,43,
        16'd4416,16'd4417,16'd4418,16'd4419,16'd4420,
        16'd4424,16'd4425,16'd4426,16'd4432,16'd4440,16'd4444,
        16'd5286,16'd5287: is_bi_ok = 1'b1;
        default: is_bi_ok = 1'b0;
      endcase
    endfunction
    function automatic logic [7:0] f_bi_pack(input logic [15:0] b);
      unique case (b)
        16'd4416: f_bi_pack = 8'd64;
        16'd4417: f_bi_pack = 8'd65;
        16'd4418: f_bi_pack = 8'd66;
        16'd4419: f_bi_pack = 8'd67;
        16'd4420: f_bi_pack = 8'd68;
        16'd4424: f_bi_pack = 8'd69;
        16'd4425: f_bi_pack = 8'd70;
        16'd4426: f_bi_pack = 8'd71;
        16'd4440: f_bi_pack = 8'd72;
        16'd5286: f_bi_pack = 8'd73;
        16'd5287: f_bi_pack = 8'd74;
        16'd4432: f_bi_pack = 8'd75;
        16'd4444: f_bi_pack = 8'd76;
        default:  f_bi_pack = b[7:0];
      endcase
    endfunction
    // gl_PerVertex member builtins (member-level OpMemberDecorate)
    function automatic logic is_mbi_ok(input logic [15:0] b);
      unique case (b)
        0,1,3,4,9,10: is_mbi_ok = 1'b1;
        default: is_mbi_ok = 1'b0;
      endcase
    endfunction
    // largePoints: PointSize (1) is a real VS-out record member now
    // (slot 9); only ClipDistance (3) / CullDistance (4) stay dropped.
    function automatic logic is_mbi_drop(input logic [15:0] b);
      unique case (b)
        3,4: is_mbi_drop = 1'b1;
        default: is_mbi_drop = 1'b0;
      endcase
    endfunction
    function automatic logic [15:0] ops_need(input logic [15:0] o,
                                             input logic [15:0] n);
      unique case (o)
        0,3,5,6,7,8:        ops_need = 0;
        15:                 ops_need = 2;
        17,248,249:         ops_need = 1;
        14:                 ops_need = 2;
        16:                 ops_need = (n < 5) ? n : 5;
        11:                 ops_need = (n < 5) ? n : 5;
        12:                 ops_need = 4;
        71:                 ops_need = 3;
        72:                 ops_need = 4;
        54:                 ops_need = 2;
        59:                 ops_need = (n < 4) ? n : 4;
        default:            ops_need = n;
      endcase
    endfunction
    // {st, sz, ln, mb, ec, 0, nmemb, elem, sc, cols, comps, sign, kind}
    // ec[1:0] -> row bits [31:30]: leaf element class (APU_SH_EC_*) so
    // the LSU can select the 16/8-bit record conversion without a second
    // type-table read; bit29 stays clear here (STRUCT ORs the
    // gl_PerVertex flag in separately).
    function automatic logic [95:0] mk_type(
      input logic [3:0] kind, input logic sgn, input logic [2:0] comps,
      input logic [2:0] cols, input logic [3:0] sc, input logic [9:0] el,
      input logic [3:0] nm, input logic [15:0] mb, input logic [15:0] ln,
      input logic [15:0] sz, input logic [15:0] st, input logic [1:0] ec);
      mk_type = {st, sz, ln, mb, ec, 1'b0, nm, el, sc, cols, comps, sgn,
                 kind};
    endfunction
    // target == innermost open loop merge or continue label (the
    // merge-free conditional / switch escape hatch of the commit rule)
    function automatic logic tg_is_lc(input logic [9:0] tg);
      return (lp_n_q != 0) &&
             (tg == lp_m_q[lp_n_q-4'd1] || tg == lp_c_q[lp_n_q-4'd1]);
    endfunction
    function automatic logic sw_merge_free();
      logic mf;
      mf = mp_q | tg_is_lc(ops_q[1][9:0]);
      for (int k = 0; k < 15; k++)
        if (k < (wc_q - 3) >> 1 && tg_is_lc(ops_q[3+2*k][9:0]))
          mf = 1'b1;
      return mf;
    endfunction
    // register rows a result of the type row in hand occupies: matrix
    // → one row per column, otherwise ceil(size/16) (clamped ≥1 so a
    // degenerate VOID/0-size type still owns a slot)
    function automatic logic [15:0] res_rows();
      logic [15:0] r;
      r = (ty_kind == APU_SH_TK_MAT) ? 16'(ty_cols)
        : (ty_kind == APU_SH_TK_STRUCT || ty_kind == APU_SH_TK_ARRAY)
          ? 16'((32'(ty_lw) + 3) >> 2)
          : 16'((32'(ty_size) + 15) >> 4);
      return (r == 0) ? 16'd1 : r;
    endfunction
    // OpPhi table row: word0 = pair count, word(1+k) = {parent, value}
    function automatic logic [159:0] phi_pack();
      logic [159:0] r;
      r = '0;
      r[15:0] = (wc_q - 3) >> 1;
      for (int k = 0; k < 4; k++)
        if (k < (wc_q - 3) >> 1)
          r[32*(k+1) +: 32] = {ops_q[3+2*k][15:0], ops_q[2+2*k][15:0]};
      return r;
    endfunction

    wire id_ok0 = ops_q[0] < 32'(ShaderIds);
    wire id_ok1 = ops_q[1] < 32'(ShaderIds);
    wire [15:0] ld_sum = at_q + i_q + 16'd1;

    // graphics interface-var decode at S_VRB ph2 (decor row fields:
    // [29] builtin valid, [23:16] builtin id, [30] Location valid,
    // [63:32] Location value; ty_rdata holds the pointee's type row —
    // bit29 marks a builtin-membered struct, i.e. gl_PerVertex)
    wire        vrb_has_bi  = de_rdata[29];
    wire [6:0]  vrb_bi      = de_rdata[22:16];
    wire        vrb_has_loc = de_rdata[30];
    wire [31:0] vrb_loc     = de_rdata[63:32];
    wire        vrb_pvx     = (ty_kind == APU_SH_TK_STRUCT) &&
                              ty_rdata[29];
    // graphics interface variable: the var row's flags nibble carries
    // the VF_* record flags exclusively (decor flags do not merge in)
    wire        vrb_gio     = (em_q != APU_SH_EM_GLCOMPUTE) &&
                              (ops_q[2][3:0] == APU_SH_SC_INPUT ||
                               ops_q[2][3:0] == APU_SH_SC_OUTPUT);

    // entry record local size: graphics stages carry (1,1,1).  The
    // entry bytes store value-1 so a legal 256 still fits 8 bits
    // (stored 0..255 <-> true 1..256); shwave decodes +1.
    wire [7:0]  ent_lx = (em_q != APU_SH_EM_GLCOMPUTE) ? 8'd0 : 8'(lx_q - 9'd1);
    wire [7:0]  ent_ly = (em_q != APU_SH_EM_GLCOMPUTE) ? 8'd0 : 8'(ly_q - 9'd1);
    wire [7:0]  ent_lz = (em_q != APU_SH_EM_GLCOMPUTE) ? 8'd0 : 8'(lz_q - 9'd1);

    // var/init row assembly (from the ph2 captures)
    logic [31:0] var_w0, var_w1, init_w0, init_w1;
    logic [7:0]  drc_nb;
    always_comb begin
      // builtin ids carry a validity marker at flag bit5 (id 0 =
      // Position is legal, so the field alone cannot double as the
      // "none" sentinel); undecorated ids default to 8'hFF
      var_w0 = {vrb_gio ? vfl_q : de_rdata[27:24],
                de_rdata[29] ? de_rdata[23:16] : 8'hFF,
                de_rdata[15:8], de_rdata[7:0], ops_q[2][3:0]};
      var_w1 = {6'h0, elem_q, voff_q};
      init_w0 = {vfl_q,
                 de_rdata[29] ? de_rdata[23:16] : 8'hFF,
                 ops_q[2][3:0], n_regs_q};
      init_w1 = {voff_q, de_rdata[15:8], de_rdata[7:0]};
    end

    // ---- SRAM port drives (combinational) -----------------------------
    always_comb begin
      pr_req = 1'b0; pr_we = 1'b0; pr_addr = '0; pr_wdata = '0;
      ty_req = 1'b0; ty_we = 1'b0; ty_addr = '0; ty_wdata = '0;
      co_req = 1'b0; co_we = 1'b0; co_addr = '0; co_wdata = '0;
      de_req = 1'b0; de_we = 1'b0; de_addr = '0; de_wdata = '0;
      va_req = 1'b0; va_we = 1'b0; va_addr = '0; va_wdata = '0;
      rm_req = 1'b0; rm_we = 1'b0; rm_addr = '0; rm_wdata = '0;
      bk_req = 1'b0; bk_we = 1'b0; bk_addr = '0; bk_wdata = '0;
      mb_req = 1'b0; mb_we = 1'b0; mb_addr = '0; mb_wdata = '0;
      in_req = 1'b0; in_we = 1'b0; in_addr = '0; in_wdata = '0;
      en_req = 1'b0; en_we = 1'b0; en_addr = '0; en_wdata = '0;
      ph_req = 1'b0; ph_we = 1'b0; ph_addr = '0; ph_wdata = '0;
      fu_req = 1'b0; fu_we = 1'b0; fu_addr = '0; fu_wdata = '0;
      pt_req = 1'b0; pt_we = 1'b0; pt_addr = '0; pt_wdata = '0;
      if (!busy_q) begin
        if (wr_en_i) begin
          pr_req = 1'b1; pr_we = 1'b1;
          pr_addr = {wr_slot_i, wr_addr_i[LSW-1:0]};
          pr_wdata = wr_data_i;
        end else begin
          pr_req = 1'b1;
          pr_addr = {rd_slot_i, prog_addr_i[LSW-1:0]};
        end
        ty_req = 1'b1; ty_addr = {rd_slot_i, type_id_i};
        co_req = 1'b1; co_addr = {rd_slot_i, const_id_i};
        de_req = 1'b1; de_addr = {rd_slot_i, decor_id_i};
        va_req = 1'b1; va_addr = {rd_slot_i, var_id_i};
        rm_req = 1'b1; rm_addr = {rd_slot_i, rm_id_i};
        bk_req = 1'b1; bk_addr = {rd_slot_i, blk_id_i};
        mb_req = 1'b1; mb_addr = {rd_slot_i, memb_id_i[MW-1:0]};
        in_req = 1'b1; in_addr = {rd_slot_i, init_id_i[INW-1:0]};
        en_req = 1'b1; en_addr = rd_slot_i;
        ph_req = 1'b1; ph_addr = {rd_slot_i, phi_id_i};
        fu_req = 1'b1; fu_addr = {rd_slot_i, func_id_i};
        pt_req = 1'b1; pt_addr = {rd_slot_i, parm_id_i[PTW-1:0]};
      end else begin
        if (dw_rm_q) begin
          rm_req = 1'b1; rm_we = 1'b1;
          rm_addr = {slot_c_q, dw_rm_id_q}; rm_wdata = dw_rm_w_q;
        end
        if (dw_bk_q) begin
          bk_req = 1'b1; bk_we = 1'b1;
          bk_addr = {slot_c_q, dw_bk_id_q}; bk_wdata = dw_bk_w_q;
        end
        if (dw_ph_q) begin
          ph_req = 1'b1; ph_we = 1'b1;
          ph_addr = {slot_d_q, dw_ph_id_q}; ph_wdata = dw_ph_w_q;
        end
        if (dw_fn_q) begin
          fu_req = 1'b1; fu_we = 1'b1;
          fu_addr = {slot_e_q, dw_fn_id_q}; fu_wdata = dw_fn_w_q;
        end
        if (dw_pt_q) begin
          pt_req = 1'b1; pt_we = 1'b1;
          pt_addr = {slot_e_q, dw_pt_id_q}; pt_wdata = dw_pt_w_q;
        end
        unique case (st_io_q)
          S_CLR: begin
            ty_req = 1'b1; ty_we = 1'b1; ty_addr = {slot_a_q, clr_q};
            co_req = 1'b1; co_we = 1'b1; co_addr = {slot_a_q, clr_q};
            de_req = 1'b1; de_we = 1'b1; de_addr = {slot_b_q, clr_q};
            va_req = 1'b1; va_we = 1'b1; va_addr = {slot_b_q, clr_q};
            rm_req = 1'b1; rm_we = 1'b1; rm_addr = {slot_c_q, clr_q};
            bk_req = 1'b1; bk_we = 1'b1; bk_addr = {slot_c_q, clr_q};
            if (clr_q < 10'(ShaderMembers)) begin
              mb_req = 1'b1; mb_we = 1'b1;
              mb_addr = {slot_d_q, clr_q[MW-1:0]};
            end
            if (clr_q < 10'(ShaderInit)) begin
              in_req = 1'b1; in_we = 1'b1;
              in_addr = {slot_d_q, clr_q[INW-1:0]};
            end
            ph_req = 1'b1; ph_we = 1'b1; ph_addr = {slot_d_q, clr_q};
            fu_req = 1'b1; fu_we = 1'b1; fu_addr = {slot_e_q, clr_q};
            if (clr_q < 10'(MaxFuncs * MaxParams)) begin
              pt_req = 1'b1; pt_we = 1'b1;
              pt_addr = {slot_e_q, PTW'(clr_q)};
            end
          end
          S_HDR: begin
            pr_req = (i_q < 5); pr_addr = {slot_e_q, PW'(i_q)};
          end
          S_IW: begin
            pr_req = 1'b1; pr_addr = {slot_e_q, at_q[LSW-1:0]};
          end
          S_LD: begin
            pr_req = (i_q < nl_q);
            pr_addr = {slot_e_q, ld_sum[LSW-1:0]};
          end
          S_DRC: begin
            de_req = 1'b1; de_addr = {slot_b_q, ops_q[0][9:0]};
            if (ph_q == 1) begin
              de_we = 1'b1;
              // builtin field defaults to 8'hFF (Python
              // decor.get('builtin', 0xFF)); a written row with the
              // field still zero means "not yet decorated".
              // builtin validity rides flag bit5 — id 0 (Position)
              // is a legal builtin, so the field cannot double as the
              // "none" sentinel
              drc_nb = de_rdata[29] ? de_rdata[23:16] : 8'hFF;
              unique case (ops_q[1][15:0])
                // SpecId: the numeric id rides the high word (a spec
                // constant is not an array, so it does not share that
                // slot with ArrayStride).  Flag bit 1 marks it present.
                1:  de_wdata = {ops_q[2],
                                de_rdata[31:24] | 8'h02,
                                drc_nb, de_rdata[15:0]};
                // Binding is 16 bits.  The low byte stays at [15:8];
                // the high byte rides [47:40], which Set preserves.
                33: de_wdata = {de_rdata[63:48], ops_q[2][15:8],
                                de_rdata[39:32], de_rdata[31:24],
                                drc_nb, ops_q[2][7:0],
                                de_rdata[7:0]};
                34: de_wdata = {de_rdata[63:32], de_rdata[31:24],
                                drc_nb, de_rdata[15:8],
                                ops_q[2][7:0]};
                11: de_wdata = {de_rdata[63:32],
                                de_rdata[31:24] | APU_SH_DF_BI,
                                f_bi_pack(ops_q[2][15:0]), de_rdata[15:0]};
                6:  de_wdata = {ops_q[2], de_rdata[31:24], drc_nb,
                                de_rdata[15:0]};
                // Location: value rides word1 (shares the ArrayStride
                // slot — a var never carries both), marker at bit6
                30: de_wdata = {ops_q[2],
                                de_rdata[31:24] | APU_SH_DF_LOC,
                                drc_nb, de_rdata[15:0]};
                default: de_wdata = {de_rdata[63:32],
                      de_rdata[31:24] | 8'(8'h1 << ops_q[1][2:0]),
                      drc_nb, de_rdata[15:0]};
              endcase
            end
          end
          S_TYC: begin
            unique case (opc_q)
              // §12.3 C/5b: TypeImage / TypeSampledImage read the
              // operand type row at ph0, write their row at ph2
              25,27: begin
                if (ph_q == 0) begin
                  ty_req = 1'b1;
                  ty_addr = {slot_a_q, ops_q[1][9:0]};
                end else if (ph_q == 2) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  // IMG row: sign = depth, comps[0] = arrayed,
                  // cols[1:0] = sampled (1 sampled / 2 storage),
                  // nm = dim (nmemb unused for images; ty_nmemb[28:25])
                  ty_wdata = (opc_q == 25)
                      ? mk_type(APU_SH_TK_IMG, ops_q[3][0],
                                {2'b0, ops_q[4][0]}, ops_q[6][2:0],
                                4'h0, ops_q[1][9:0], ops_q[2][3:0], 16'h0,
                                16'h0, 16'd4, 16'h0, APU_SH_EC_NONE)
                      : mk_type(APU_SH_TK_SIMG, 1'b0, 3'h0, 3'h0,
                                4'h0, ops_q[1][9:0], 4'h0, 16'h0,
                                16'h0, 16'd4, 16'h0, APU_SH_EC_NONE);
                end
              end
              26: begin
                if (ph_q == 1) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  ty_wdata = mk_type(APU_SH_TK_SAMP, 1'b0, 3'h0, 3'h0,
                                     4'h0, 10'h0, 4'h0, 16'h0, 16'h0,
                                     16'd4, 16'h0, APU_SH_EC_NONE);
                end
              end
              23,24,32: begin
                if (ph_q == 0) begin
                  ty_req = 1'b1;
                  ty_addr = {slot_a_q,
                             ops_q[(opc_q == 32) ? 2 : 1][9:0]};
                end else if (ph_q == 2) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  unique case (opc_q)
                    23: begin
                      // element-packed byte size + sign: narrow
                      // (i8/i16/f16) elements report their true external
                      // size and carry the element's sign so the LSU can
                      // sign-extend signed-INT narrow loads.  >=4-byte
                      // elements keep the historical word-granular size
                      // and a clear sign — identical rows for every
                      // existing vector (none use narrow/64-bit elems).
                      ty_wdata = mk_type(APU_SH_TK_VEC,
                        (ty_rdata[79:64] < 16'd4) ? ty_rdata[4] : 1'b0,
                        ops_q[2][2:0], 0, 0, ops_q[1][9:0],
                        0, 0, 0,
                        16'(32'(ops_q[2][2:0]) * 32'(ty_rdata[79:64])), 0,
                        ty_rdata[31:30]);
                    end
                    24: ty_wdata = mk_type(APU_SH_TK_MAT, 0, ty_comps,
                                   ops_q[2][2:0], 0, ops_q[1][9:0],
                                   0, 0, 0,
                                   16'(ops_q[2] * 4 * 32'(ty_comps)),
                                   0, ty_rdata[31:30]);
                    default: ty_wdata = mk_type(APU_SH_TK_PTR, 0, 0, 0,
                                   ops_q[1][3:0], ops_q[2][9:0],
                                   0, 0, 0, 16, 0, APU_SH_EC_NONE);
                  endcase
                end
              end
              28: begin
                unique case (ph_q)
                  0: begin ty_req = 1'b1;
                       ty_addr = {slot_a_q, ops_q[1][9:0]}; end
                  2: begin rm_req = 1'b1;
                       rm_addr = {slot_c_q, ops_q[2][9:0]}; end
                  3: begin co_req = 1'b1;
                       co_addr = {slot_a_q, ops_q[2][9:0]}; end
                  4: begin de_req = 1'b1;
                       de_addr = {slot_b_q, ops_q[0][9:0]}; end
                  6: begin ty_req = 1'b1; ty_we = 1'b1;
                       ty_addr = {slot_a_q, ops_q[0][9:0]};
                       ty_wdata = mk_type(APU_SH_TK_ARRAY, 0, 0, 0, 0,
                                   ops_q[1][9:0], 0, lw_q, sz_q,
                                   esize_q, stride_q, APU_SH_EC_NONE); end
                  default: ;
                endcase
              end
              29: begin
                unique case (ph_q)
                  0: begin ty_req = 1'b1;
                       ty_addr = {slot_a_q, ops_q[1][9:0]}; end
                  2: begin de_req = 1'b1;
                       de_addr = {slot_b_q, ops_q[0][9:0]}; end
                  4: begin ty_req = 1'b1; ty_we = 1'b1;
                       ty_addr = {slot_a_q, ops_q[0][9:0]};
                       ty_wdata = mk_type(APU_SH_TK_RARRAY, 0, 0, 0, 0,
                                   ops_q[1][9:0], 0, 0, 0, 0,
                                   stride_q, APU_SH_EC_NONE); end
                  default: ;
                endcase
              end
              30: begin
                if (!ph_q[0] && (ph_q >> 1) < 6'(wc_q - 2)) begin
                  ty_req = 1'b1;
                  ty_addr = {slot_a_q, ops_q[1 + (ph_q >> 1)][9:0]};
                end
                if (ph_q[0] && (ph_q >> 1) < 6'(wc_q - 2)) begin
                  mb_req = 1'b1; mb_we = 1'b1;
                  mb_addr = {slot_d_q, MW'(n_memb_q + (ph_q >> 1))};
                  // [63:50]: the member's word offset inside a VALUE of
                  // the struct (logical image) — lw_q before this member.
                  // [15:0] off = memb_rec_off: builtin members carry their
                  // record slot (Position 0 / PointSize APU_SH_VARY_PTSZ),
                  // plain members the packed offset moff_w.
                  mb_wdata = {lw_q[13:0], ops_q[1 + (ph_q >> 1)][9:0],
                              mdv_fl, mdv_ms, memb_rec_off};
                end
                if (ph_q == 6'(2 * (wc_q - 2))) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  // spare bit29: struct carries builtin members
                  // (gl_PerVertex) — lets S_VRB distinguish it from a
                  // Location-less plain struct
                  ty_wdata = mk_type(APU_SH_TK_STRUCT, 0, 0, 0, 0, 0,
                                     4'(wc_q - 2), n_memb_q, lw_q,
                                     sz_q, 0, APU_SH_EC_NONE) |
                             (sbi_q ? (96'h1 << 29) : 96'h0);
                end
              end
              33: begin
                // G3a-i: OpTypeFunction %id %ret %param... — every
                // operand is a type id; the row is TK_FUNC and the
                // operand types are checked declared (kind != NONE),
                // not restricted to a void return.
                if (!ph_q[0] && (ph_q >> 1) < 6'(wc_q - 2)) begin
                  ty_req = 1'b1;
                  ty_addr = {slot_a_q, ops_q[1 + (ph_q >> 1)][9:0]};
                end else if (ph_q == 6'(2 * (wc_q - 2))) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  ty_wdata = mk_type(APU_SH_TK_FUNC, 0, 0, 0, 0, 0,
                                     0, 0, 0, 0, 0, APU_SH_EC_NONE);
                end
              end
              default: begin
                if (ph_q == 1) begin
                  ty_req = 1'b1; ty_we = 1'b1;
                  ty_addr = {slot_a_q, ops_q[0][9:0]};
                  unique case (opc_q)
                    19: ty_wdata = mk_type(APU_SH_TK_VOID, 0, 0, 0, 0,
                                           0, 0, 0, 0, 0, 0, APU_SH_EC_NONE);
                    20: ty_wdata = mk_type(APU_SH_TK_BOOL, 0, 1, 0, 0,
                                           0, 0, 0, 0, 4, 0, APU_SH_EC_NONE);
                    21: begin
                      // OpTypeInt: 8/16/32/64-bit integer (64-bit records size 8)
                      ty_wdata = mk_type(APU_SH_TK_INT, ops_q[2][0], 1, 0, 0,
                                         0, 0, 0, 0,
                                         (ops_q[1] == 32'd64) ? 16'd8 :
                                         (ops_q[1] == 32'd16) ? 16'd2 :
                                         (ops_q[1] == 32'd8)  ? 16'd1 : 16'd4,
                                         0, APU_SH_EC_INT);
                    end
                    22: begin
                      // OpTypeFloat: 16/32/64-bit IEEE float (size 2/4/8)
                      if (ops_q[1] == 32'd16)
                        ty_wdata = mk_type(APU_SH_TK_FLOAT, 0, 1,
                                           0, 0, 0, 0, 0, 0, 16'd2, 0,
                                           APU_SH_EC_FLOAT);
                      else if (ops_q[1] == 32'd32)
                        ty_wdata = mk_type(APU_SH_TK_FLOAT, 0, 1,
                                           0, 0, 0, 0, 0, 0, 16'd4, 0,
                                           APU_SH_EC_FLOAT);
                      else if (ops_q[1] == 32'd64)
                        ty_wdata = mk_type(APU_SH_TK_FLOAT, 0, 1,
                                           0, 0, 0, 0, 0, 0, 16'd8, 0,
                                           APU_SH_EC_FLOAT);
                      else ty_we = 1'b0;
                    end
                    default: ty_wdata = mk_type(APU_SH_TK_FLOAT, 0, 1,
                                           0, 0, 0, 0, 0, 0, 4, 0,
                                           APU_SH_EC_FLOAT);
                  endcase
                end
              end
            endcase
          end
          S_CON: begin
            unique case (opc_q)
              46: begin
                unique case (ph_q)
                  0: begin ty_req = 1'b1;
                       ty_addr = {slot_a_q, ops_q[0][9:0]}; end
                  2: begin co_req = 1'b1; co_we = 1'b1;
                       co_addr = {slot_a_q, ops_q[1][9:0]};
                       co_wdata = crow_q; end
                  3: begin rm_req = 1'b1; rm_we = 1'b1;
                       rm_addr = {slot_c_q, ops_q[1][9:0]};
                       rm_wdata = {2'b01, cn_q[3:0], ops_q[0][9:0],
                                   ops_q[1][15:0]}; end
                  default: ;
                endcase
              end
              44,51: begin
                if (cph_q == 3'd0) begin
                  rm_req = 1'b1;
                  rm_addr = {slot_c_q, ops_q[2 + cidx_q][9:0]};
                end else if (cph_q == 3'd1) begin
                  co_req = 1'b1;
                  co_addr = {slot_a_q, ops_q[2 + cidx_q][9:0]};
                end else if (cph_q == 3'd3) begin
                  co_req = 1'b1; co_we = 1'b1;
                  co_addr = {slot_a_q, ops_q[1][9:0]};
                  co_wdata = crow_q;
                  if (opc_q == 16'd51) begin
                    de_req = 1'b1;
                    de_addr = {slot_b_q, ops_q[1][9:0]};
                  end
                end else if (cph_q == 3'd4 && ph_q != 8'd0) begin
                  rm_req = 1'b1; rm_we = 1'b1;
                  rm_addr = {slot_c_q, ops_q[1][9:0]};
                  rm_wdata = {2'b01, cn_q[3:0], ops_q[0][9:0],
                              ops_q[1][15:0]};
                end
              end
              default: begin
                unique case (ph_q)
                  3: if (opc_q == 16'd50) begin
                       // OpSpecConstant: decor arrives next cycle (ph_q==1)
                       de_req = 1'b1;
                       de_addr = {slot_b_q, ops_q[1][9:0]};
                     end
                  1: begin co_req = 1'b1; co_we = 1'b1;
                       co_addr = {slot_a_q, ops_q[1][9:0]};
                       // cn_q==2 is a 64-bit constant: both the low and
                       // high literal words take the specialization
                       co_wdata = {crow_q[511:64],
                                   (cn_q == 5'd2)
                                     ? f_spec_hi(de_rdata[63:32],
                                                 crow_q[63:32],
                                                 opc_q == 16'd50 &&
                                                 de_rdata[25])
                                     : crow_q[63:32],
                                   f_spec(de_rdata[63:32], crow_q[31:0],
                                          opc_q == 16'd50 &&
                                          de_rdata[25])}; end
                  2: begin rm_req = 1'b1; rm_we = 1'b1;
                       rm_addr = {slot_c_q, ops_q[1][9:0]};
                       rm_wdata = {2'b01, cn_q[3:0], ops_q[0][9:0],
                                   ops_q[1][15:0]}; end
                  default: ;
                endcase
              end
            endcase
          end
          S_VRB: begin
            unique case (ph_q)
              0: begin ty_req = 1'b1;
                   ty_addr = {slot_a_q, ops_q[0][9:0]}; end
              1: begin
                   ty_req = 1'b1; ty_addr = {slot_a_q, ty_elem};
                   de_req = 1'b1; de_addr = {slot_b_q, ops_q[1][9:0]};
                   // initializer operand present → fetch its const row
                   // so ph2 can check it reads all-zero
                   if (wc_q == 5) begin
                     co_req = 1'b1; co_addr = {slot_a_q, ops_q[3][9:0]};
                   end
                end
              2: begin
                   // §12.3 descriptor array: a UniformConstant pointee
                   // that is itself an ARRAY/RARRAY defers its element
                   // kind check to ph_q=4 — fetch that element's type
                   // row now (ty_elem = the array row's elem id) so it
                   // is in hand one phase later.  Other storage classes
                   // and non-array pointees issue no read here.
                   if (ops_q[2][3:0] == APU_SH_SC_UNIFORMCONST &&
                       (ty_kind_k == APU_SH_TK_ARRAY ||
                        ty_kind_k == APU_SH_TK_RARRAY)) begin
                     ty_req = 1'b1; ty_addr = {slot_a_q, ty_elem};
                   end
                end
              3: begin
                   va_req = 1'b1; va_we = 1'b1;
                   va_addr = {slot_b_q, ops_q[1][9:0]};
                   va_wdata = {var_w1, var_w0};
                   in_req = 1'b1; in_we = 1'b1;
                   in_addr = {slot_d_q, n_init_q[INW-1:0]};
                   // [79:72] is binding[15:8]; the low byte stays in init_w1
                   in_wdata = {de_rdata[47:40], 8'h0, init_w1, init_w0};
                   rm_req = 1'b1; rm_we = 1'b1;
                   rm_addr = {slot_c_q, ops_q[1][9:0]};
                   rm_wdata = {2'b00, 4'h0, ops_q[0][9:0], n_regs_q};
                end
              default: ;
            endcase
          end
          S_BRC: begin
            if (ph_q < 8'(br_n_q)) begin
              bk_req = 1'b1;
              bk_addr = {slot_c_q, br_tg_q[ph_q]};
            end else if (ph_q < 8'(br_n_q) + 8'(cl_n_q)) begin
              fu_req = 1'b1;
              fu_addr = {slot_e_q, cl_id_q[ph_q - 8'(br_n_q)]};
            end
          end
          S_RES: begin
            // read the result type row: matrix results occupy one regmap
            // slot per column (ty_cols)
            ty_req = (ph_q == 0); ty_addr = {slot_a_q, ops_q[0][9:0]};
          end
          S_ENT: begin
            en_req = 1'b1; en_we = 1'b1; en_addr = slot_q;
            // graphics stages carry lx=ly=lz=1 plus the execution
            // model and Location masks in the record's spare halves
            // word3 pad carries the G3a-i FS flags: [27] fs_late
            // (FragDepth write or kill/demote → rast runs late-Z),
            // [26] fs_fdepth (builtin 22 declared → slot-8 word0 live),
            // [24] fs_bary (BaryCoordKHR/NoPerspKHR declared → rast emits
            // the 24 B barycentric payload at FS-in record +144)
            en_wdata = {em_q, fs_late_q, fs_fdepth_q, il_q == IlDone,
                        fs_bary_q, 8'h0, slab_q,
                        out_mask_q, in_mask_q, scratch_q,
                        8'(n_init_q), ent_lz, ent_ly, ent_lx,
                        n_regs_q, entry_off_q};
          end
          S_PTS: begin
            // lgpt: read the access-chain member-index const (scalar int
            // literal lands at co_rdata[31:0]); one-cycle registered read
            if (ph_q == 0) begin
              co_req = 1'b1; co_addr = {slot_a_q, ptsi_cid_q};
            end
          end
          default: ;
        endcase
      end
    end

    // TP3a: program store re-banked into the SRAM macro envelope.  The
    // flat ShaderSlots*ShaderWords x 32 program table (8*8192 = 65,536
    // words) exceeds the envelope depth (<= 4096).  It is now PR_NT
    // depth tiles of <= 4096 x 32 tc_sram; tile t holds in-bank address
    // pr_addr[PR_LW-1:0] of tile pr_addr[PR_AW-1 -: PR_TW].  The {slot,
    // word} row access and the pr_* port interface are unchanged
    // (bit-identical), so the commit/fetch schedule is untouched.
    // pr_rdt_q registers the tile of the in-flight read: tc_sram
    // rdata_o is registered and pr_addr may already point at the next
    // access when the data is captured, so the gather selects the tile
    // the access used rather than the live address field.
    localparam int unsigned PR_AW = PW;
    localparam int unsigned PR_LW = (PR_AW > 12) ? 12 : PR_AW;
    localparam int unsigned PR_NT = (PR_AW > PR_LW) ? (1 << (PR_AW - PR_LW)) : 1;
    localparam int unsigned PR_TW = (PR_NT > 1) ? (PR_AW - PR_LW) : 1;
    typedef logic [PR_TW-1:0]              pr_tile_t;
    logic [PR_TW-1:0]                      pr_rdt_q, pr2_rdt_q;
    logic [31:0]                           pr_rda [PR_NT], pr2_rda [PR_NT];
    wire [PR_TW-1:0]                       pr_tile_w  = pr_addr[PR_AW-1 -: PR_TW];
    // TP3a-3e/3f: read-only second program word for the shwave lookahead's
    // operand capture (la_full_w).  Port 1 is forced read-only (we2=0) and
    // shares port 0's read condition, so it can never disturb the live
    // fetch/commit schedule; port 0 is bit-identical to the previous
    // NumPorts(1) connection.  TP3a-3f gives port 1 a dedicated address
    // prog_addr2_i (same slot via rd_slot_i) instead of pr_addr+1: during
    // la_ok it carries prog_addr_i+1 (the execute pair's word B), and during
    // the W_LD0/W_LD1 operand-load window it carries the front-end
    // lookahead address so port 1 streams N+1 at 1 word/cycle while port 0
    // streams N's operands.  pr2_* decodes its own tile independently —
    // prog_addr2_i may address a different tile than pr_addr.
    wire [PW-1:0]                          pr2_addr   = {rd_slot_i, prog_addr2_i[LSW-1:0]};
    wire [PR_TW-1:0]                       pr2_tile_w = pr2_addr[PR_AW-1 -: PR_TW];
    wire                                    pr2_req    = pr_req && !pr_we;
    for (genvar t = 0; t < PR_NT; t++) begin : g_prt
      logic [1:0]            q_req, q_we;
      logic [1:0][PR_LW-1:0] q_addr;
      logic [1:0][31:0]      q_wdata, q_rdata;
      logic [1:0][3:0]       q_be;
      assign q_req = {pr2_req && ((PR_NT == 1) || (pr2_tile_w == pr_tile_t'(t))),
                      pr_req  && ((PR_NT == 1) || (pr_tile_w  == pr_tile_t'(t)))};
      assign q_we  = {1'b0,
                      pr_we   && ((PR_NT == 1) || (pr_tile_w  == pr_tile_t'(t)))};
      assign q_addr[0]  = pr_addr[PR_LW-1:0];
      assign q_addr[1]  = pr2_addr[PR_LW-1:0];
      assign q_wdata[0] = pr_wdata;  assign q_wdata[1] = '0;
      assign q_be[0]    = 4'hF;      assign q_be[1]    = '0;
      tc_sram #(.NumWords(1 << PR_LW), .DataWidth(32), .NumPorts(2),
                .SimInit("none")) i_prog (
        .clk_i, .rst_ni,
        .req_i(q_req), .we_i(q_we), .addr_i(q_addr),
        .wdata_i(q_wdata), .be_i(q_be), .rdata_o(q_rdata));
      assign pr_rda[t]  = q_rdata[0];
      assign pr2_rda[t] = q_rdata[1];
    end
    assign pr_rdata  = pr_rda[pr_rdt_q];
    assign pr2_rdata = pr2_rda[pr2_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pr_rdt_q  <= '0;
        pr2_rdt_q <= '0;
      end else if (pr_req && !pr_we) begin
        pr_rdt_q  <= pr_tile_w;
        pr2_rdt_q <= pr2_tile_w;
      end
    end
    // TP3a: the ShaderIds-indexed decode tables are 8192 rows deep,
    // over the 4096 SRAM envelope.  Each is re-banked as ID_NT depth
    // tiles of <=4096 x DataWidth tc_sram; tile t holds in-bank address
    // <t>_addr[ID_LW-1:0] of tile <t>_addr[ID_AW-1 -: ID_TW].  The
    // {slot,id} row access and each table's req/we/addr/wdata/be/rdata
    // interface are unchanged (bit-identical), so the commit/decode
    // schedule is untouched.  <t>_rdt_q registers the in-flight read's
    // tile for the gather (tc_sram rdata_o is registered; the address
    // may already point at the next access at capture time).
    localparam int unsigned ID_AW = IW + SW;
    localparam int unsigned ID_LW = (ID_AW > 12) ? 12 : ID_AW;
    localparam int unsigned ID_NT = (ID_AW > ID_LW) ? (1 << (ID_AW - ID_LW)) : 1;
    localparam int unsigned ID_TW = (ID_NT > 1) ? (ID_AW - ID_LW) : 1;
    typedef logic [ID_TW-1:0]              id_tile_t;
    logic [ID_TW-1:0]                      ty_rdt_q, ty_rdt_k_q;
    logic [95:0]                           ty_rda [ID_NT];
    wire [ID_TW-1:0]                       ty_tile_w = ty_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_tyt
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(96), .NumPorts(1),
                .SimInit("none")) i_type (
        .clk_i, .rst_ni,
        .req_i(ty_req && ((ID_NT == 1) || (ty_tile_w == id_tile_t'(t)))),
        .we_i (ty_we  && ((ID_NT == 1) || (ty_tile_w == id_tile_t'(t)))),
        .addr_i(ty_addr[ID_LW-1:0]),
        .wdata_i(ty_wdata), .be_i(12'hFFF), .rdata_o(ty_rda[t]));
    end
    assign ty_rdata = ty_rda[ty_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ty_rdt_q   <= '0;
        ty_rdt_k_q <= '0;
      end else if (ty_req && !ty_we) begin
        ty_rdt_q   <= ty_tile_w;
        ty_rdt_k_q <= ty_tile_w;
      end
    end
    // i_const: 8192 x 512 -> CO_NW=4 width banks x ID_NT depth tiles of
    // <=4096 x 128 tc_sram (width+depth envelope).  co_rda[t][w] is the
    // depth-tile-t, width-bank-w slice; the gather below rebuilds the
    // 512-bit row and co_rdt_q registers the in-flight read's tile
    // (tc_sram rdata_o latency).  co_* interface unchanged.
    localparam int unsigned CO_NW = 4;
    logic [ID_TW-1:0]                       co_rdt_q;
    logic [127:0]                           co_rda [ID_NT][CO_NW];
    wire [ID_TW-1:0]                        co_tile_w = co_addr[ID_AW-1 -: ID_TW];
    for (genvar w = 0; w < CO_NW; w++) begin : g_cow
      for (genvar t = 0; t < ID_NT; t++) begin : g_cot
        tc_sram #(.NumWords(1 << ID_LW), .DataWidth(128), .NumPorts(1),
                  .SimInit("none")) i_const (
          .clk_i, .rst_ni,
          .req_i(co_req && ((ID_NT == 1) || (co_tile_w == id_tile_t'(t)))),
          .we_i (co_we  && ((ID_NT == 1) || (co_tile_w == id_tile_t'(t)))),
          .addr_i(co_addr[ID_LW-1:0]),
          .wdata_i(co_wdata[w*128 +: 128]), .be_i(16'hFFFF),
          .rdata_o(co_rda[t][w]));
      end
    end
    assign co_rdata = {co_rda[co_rdt_q][3], co_rda[co_rdt_q][2],
                       co_rda[co_rdt_q][1], co_rda[co_rdt_q][0]};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) co_rdt_q <= '0;
      else if (co_req && !co_we) co_rdt_q <= co_tile_w;
    end
    logic [ID_TW-1:0]                       de_rdt_q, de_rdt_k_q;
    logic [63:0]                            de_rda [ID_NT];
    wire [ID_TW-1:0]                        de_tile_w = de_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_det
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(64), .NumPorts(1),
                .SimInit("none")) i_decor (
        .clk_i, .rst_ni,
        .req_i(de_req && ((ID_NT == 1) || (de_tile_w == id_tile_t'(t)))),
        .we_i (de_we  && ((ID_NT == 1) || (de_tile_w == id_tile_t'(t)))),
        .addr_i(de_addr[ID_LW-1:0]),
        .wdata_i(de_wdata), .be_i(8'hFF), .rdata_o(de_rda[t]));
    end
    assign de_rdata = de_rda[de_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        de_rdt_q   <= '0;
        de_rdt_k_q <= '0;
      end else if (de_req && !de_we) begin
        de_rdt_q   <= de_tile_w;
        de_rdt_k_q <= de_tile_w;
      end
    end
    logic [ID_TW-1:0]                       va_rdt_q;
    logic [63:0]                            va_rda [ID_NT];
    wire [ID_TW-1:0]                        va_tile_w = va_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_vat
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(64), .NumPorts(1),
                .SimInit("none")) i_var (
        .clk_i, .rst_ni,
        .req_i(va_req && ((ID_NT == 1) || (va_tile_w == id_tile_t'(t)))),
        .we_i (va_we  && ((ID_NT == 1) || (va_tile_w == id_tile_t'(t)))),
        .addr_i(va_addr[ID_LW-1:0]),
        .wdata_i(va_wdata), .be_i(8'hFF), .rdata_o(va_rda[t]));
    end
    assign va_rdata = va_rda[va_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) va_rdt_q <= '0;
      else if (va_req && !va_we) va_rdt_q <= va_tile_w;
    end
    logic [ID_TW-1:0]                       rm_rdt_q;
    logic [31:0]                            rm_rda [ID_NT];
    wire [ID_TW-1:0]                        rm_tile_w = rm_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_rmt
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(32), .NumPorts(1),
                .SimInit("none")) i_rm (
        .clk_i, .rst_ni,
        .req_i(rm_req && ((ID_NT == 1) || (rm_tile_w == id_tile_t'(t)))),
        .we_i (rm_we  && ((ID_NT == 1) || (rm_tile_w == id_tile_t'(t)))),
        .addr_i(rm_addr[ID_LW-1:0]),
        .wdata_i(rm_wdata), .be_i(4'hF), .rdata_o(rm_rda[t]));
    end
    assign rm_rdata = rm_rda[rm_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rm_rdt_q <= '0;
      else if (rm_req && !rm_we) rm_rdt_q <= rm_tile_w;
    end
    logic [ID_TW-1:0]                       bk_rdt_q;
    logic [31:0]                            bk_rda [ID_NT];
    wire [ID_TW-1:0]                        bk_tile_w = bk_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_bkt
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(32), .NumPorts(1),
                .SimInit("none")) i_blk (
        .clk_i, .rst_ni,
        .req_i(bk_req && ((ID_NT == 1) || (bk_tile_w == id_tile_t'(t)))),
        .we_i (bk_we  && ((ID_NT == 1) || (bk_tile_w == id_tile_t'(t)))),
        .addr_i(bk_addr[ID_LW-1:0]),
        .wdata_i(bk_wdata), .be_i(4'hF), .rdata_o(bk_rda[t]));
    end
    assign bk_rdata = bk_rda[bk_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) bk_rdt_q <= '0;
      else if (bk_req && !bk_we) bk_rdt_q <= bk_tile_w;
    end
    tc_sram #(.NumWords(ShaderSlots*ShaderMembers), .DataWidth(64),
              .NumPorts(1)) i_memb (
      .clk_i, .rst_ni, .req_i(mb_req), .we_i(mb_we), .addr_i(mb_addr),
      .wdata_i(mb_wdata), .be_i(8'hFF), .rdata_o(mb_rdata));
    tc_sram #(.NumWords(ShaderSlots*ShaderInit), .DataWidth(80),
              .NumPorts(1)) i_init (
      .clk_i, .rst_ni, .req_i(in_req), .we_i(in_we), .addr_i(in_addr),
      .wdata_i(in_wdata), .be_i(10'h3FF), .rdata_o(in_rdata));
    // i_phi: 8192 x 160 -> PH_NW=2 width banks of 80 bits x ID_NT depth
    // tiles of <=4096 x 80 tc_sram (width+depth envelope).  ph_rda[t][w]
    // is the depth-tile-t, width-bank-w slice; the gather rebuilds the
    // 160-bit row and ph_rdt_q registers the in-flight read's tile.
    // ph_* interface unchanged.
    localparam int unsigned PH_NW = 2;
    localparam int unsigned PH_W  = 80;
    logic [ID_TW-1:0]                       ph_rdt_q;
    logic [PH_W-1:0]                        ph_rda [ID_NT][PH_NW];
    wire [ID_TW-1:0]                        ph_tile_w = ph_addr[ID_AW-1 -: ID_TW];
    for (genvar w = 0; w < PH_NW; w++) begin : g_phw
      for (genvar t = 0; t < ID_NT; t++) begin : g_pht
        tc_sram #(.NumWords(1 << ID_LW), .DataWidth(PH_W), .NumPorts(1),
                  .SimInit("none")) i_phi (
          .clk_i, .rst_ni,
          .req_i(ph_req && ((ID_NT == 1) || (ph_tile_w == id_tile_t'(t)))),
          .we_i (ph_we  && ((ID_NT == 1) || (ph_tile_w == id_tile_t'(t)))),
          .addr_i(ph_addr[ID_LW-1:0]),
          .wdata_i(ph_wdata[w*PH_W +: PH_W]), .be_i(10'h3FF),
          .rdata_o(ph_rda[t][w]));
      end
    end
    assign ph_rdata = {ph_rda[ph_rdt_q][1], ph_rda[ph_rdt_q][0]};
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) ph_rdt_q <= '0;
      else if (ph_req && !ph_we) ph_rdt_q <= ph_tile_w;
    end
    logic [ID_TW-1:0]                       fu_rdt_q;
    logic [31:0]                            fu_rda [ID_NT];
    wire [ID_TW-1:0]                        fu_tile_w = fu_addr[ID_AW-1 -: ID_TW];
    for (genvar t = 0; t < ID_NT; t++) begin : g_fut
      tc_sram #(.NumWords(1 << ID_LW), .DataWidth(32), .NumPorts(1),
                .SimInit("none")) i_func (
        .clk_i, .rst_ni,
        .req_i(fu_req && ((ID_NT == 1) || (fu_tile_w == id_tile_t'(t)))),
        .we_i (fu_we  && ((ID_NT == 1) || (fu_tile_w == id_tile_t'(t)))),
        .addr_i(fu_addr[ID_LW-1:0]),
        .wdata_i(fu_wdata), .be_i(4'hF), .rdata_o(fu_rda[t]));
    end
    assign fu_rdata = fu_rda[fu_rdt_q];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) fu_rdt_q <= '0;
      else if (fu_req && !fu_we) fu_rdt_q <= fu_tile_w;
    end
    tc_sram #(.NumWords(ShaderSlots*MaxFuncs*MaxParams),
              .DataWidth(16), .NumPorts(1)) i_parm (
      .clk_i, .rst_ni, .req_i(pt_req), .we_i(pt_we), .addr_i(pt_addr),
      .wdata_i(pt_wdata), .be_i(2'h3), .rdata_o(pt_rdata));
    tc_sram #(.NumWords(ShaderSlots), .DataWidth(128), .NumPorts(1))
      i_entry (
      .clk_i, .rst_ni, .req_i(en_req), .we_i(en_we), .addr_i(en_addr),
      .wdata_i(en_wdata), .be_i('1), .rdata_o(en_rdata));

    assign prog_data_o  = pr_rdata;
    assign prog_data2_o = pr2_rdata;
    assign type_data_o  = ty_rdata;
    assign const_data_o = co_rdata;
    assign memb_data_o  = mb_rdata;
    assign decor_data_o = de_rdata;
    assign var_data_o   = va_rdata;
    assign rm_data_o    = rm_rdata;
    assign init_data_o  = in_rdata;
    assign blk_data_o   = bk_rdata;
    assign phi_data_o   = ph_rdata;
    assign func_data_o  = fu_rdata;
    assign parm_data_o  = pt_rdata;
    assign entry_data_o = en_rdata;

    // Low-FO4 bounded WorkgroupSize spec-composite check (0 32x32 Mul inside always_ff!)
    wire wg_xy_gt256_w = (|crow_q[31:9]) || (|crow_q[63:41]) || (|crow_q[95:71]) ||
                         (crow_q[31:0] == 32'h0) || (crow_q[63:32] == 32'h0) ||
                         (crow_q[95:64] == 32'h0) ||
                         (crow_q[8:0] > 9'd256) || (crow_q[40:32] > 9'd256) ||
                         (crow_q[70:64] > 7'd64);
    wire [17:0] wg_xy_prod_w =
        (crow_q[32] ? {9'h0, crow_q[8:0]}       : 18'h0) +
        (crow_q[33] ? {8'h0, crow_q[8:0], 1'b0} : 18'h0) +
        (crow_q[34] ? {7'h0, crow_q[8:0], 2'b0} : 18'h0) +
        (crow_q[35] ? {6'h0, crow_q[8:0], 3'b0} : 18'h0) +
        (crow_q[36] ? {5'h0, crow_q[8:0], 4'b0} : 18'h0) +
        (crow_q[37] ? {4'h0, crow_q[8:0], 5'b0} : 18'h0) +
        (crow_q[38] ? {3'h0, crow_q[8:0], 6'b0} : 18'h0) +
        (crow_q[39] ? {2'h0, crow_q[8:0], 7'b0} : 18'h0) +
        (crow_q[40] ? {1'h0, crow_q[8:0], 8'b0} : 18'h0);
    wire [17:0] wg_xyz_prod_w =
        (crow_q[64] ? {9'h0, wg_xy_prod_w[8:0]}       : 18'h0) +
        (crow_q[65] ? {8'h0, wg_xy_prod_w[8:0], 1'b0} : 18'h0) +
        (crow_q[66] ? {7'h0, wg_xy_prod_w[8:0], 2'b0} : 18'h0) +
        (crow_q[67] ? {6'h0, wg_xy_prod_w[8:0], 3'b0} : 18'h0) +
        (crow_q[68] ? {5'h0, wg_xy_prod_w[8:0], 4'b0} : 18'h0) +
        (crow_q[69] ? {4'h0, wg_xy_prod_w[8:0], 5'b0} : 18'h0) +
        (crow_q[70] ? {3'h0, wg_xy_prod_w[8:0], 6'b0} : 18'h0);
    // Low-FO4 shift-add LocalSize & Array-length helpers (zero 32x32 Mul in always_ff!)
    wire ops_wg_ovf_w = (|ops_q[2][31:9]) || (|ops_q[3][31:9]) || (|ops_q[4][31:7]) ||
                        (ops_q[2] == 32'h0) || (ops_q[3] == 32'h0) || (ops_q[4] == 32'h0) ||
                        (ops_q[2][8:0] > 9'd256) || (ops_q[3][8:0] > 9'd256) ||
                        (ops_q[4][6:0] > 7'd64);
    wire [17:0] ops_xy_w =
        (ops_q[3][0] ? {9'h0, ops_q[2][8:0]}       : 18'h0) +
        (ops_q[3][1] ? {8'h0, ops_q[2][8:0], 1'b0} : 18'h0) +
        (ops_q[3][2] ? {7'h0, ops_q[2][8:0], 2'b0} : 18'h0) +
        (ops_q[3][3] ? {6'h0, ops_q[2][8:0], 3'b0} : 18'h0) +
        (ops_q[3][4] ? {5'h0, ops_q[2][8:0], 4'b0} : 18'h0) +
        (ops_q[3][5] ? {4'h0, ops_q[2][8:0], 5'b0} : 18'h0) +
        (ops_q[3][6] ? {3'h0, ops_q[2][8:0], 6'b0} : 18'h0) +
        (ops_q[3][7] ? {2'h0, ops_q[2][8:0], 7'b0} : 18'h0) +
        (ops_q[3][8] ? {1'h0, ops_q[2][8:0], 8'b0} : 18'h0);
    wire [17:0] ops_xyz_w =
        (ops_q[4][0] ? {9'h0, ops_xy_w[8:0]}       : 18'h0) +
        (ops_q[4][1] ? {8'h0, ops_xy_w[8:0], 1'b0} : 18'h0) +
        (ops_q[4][2] ? {7'h0, ops_xy_w[8:0], 2'b0} : 18'h0) +
        (ops_q[4][3] ? {6'h0, ops_xy_w[8:0], 3'b0} : 18'h0) +
        (ops_q[4][4] ? {5'h0, ops_xy_w[8:0], 4'b0} : 18'h0) +
        (ops_q[4][5] ? {4'h0, ops_xy_w[8:0], 5'b0} : 18'h0) +
        (ops_q[4][6] ? {3'h0, ops_xy_w[8:0], 6'b0} : 18'h0);
    wire ops_wg_bad_w = ops_wg_ovf_w || (ops_xy_w > 18'd256) || (ops_xyz_w > 18'd256);

    function automatic logic [15:0] f_mul16_sa(input logic [15:0] a, input logic [15:0] b);
      logic [15:0] s0, s1, s2, s3;
      s0 = (b[0]  ? a        : 16'h0) + (b[1]  ? (a << 1)  : 16'h0) +
           (b[2]  ? (a << 2) : 16'h0) + (b[3]  ? (a << 3)  : 16'h0);
      s1 = (b[4]  ? (a << 4) : 16'h0) + (b[5]  ? (a << 5)  : 16'h0) +
           (b[6]  ? (a << 6) : 16'h0) + (b[7]  ? (a << 7)  : 16'h0);
      s2 = (b[8]  ? (a << 8) : 16'h0) + (b[9]  ? (a << 9)  : 16'h0) +
           (b[10] ? (a << 10): 16'h0) + (b[11] ? (a << 11) : 16'h0);
      s3 = (b[12] ? (a << 12): 16'h0) + (b[13] ? (a << 13) : 16'h0) +
           (b[14] ? (a << 14): 16'h0) + (b[15] ? (a << 15) : 16'h0);
      return (s0 + s1) + (s2 + s3);
    endfunction
    wire [15:0] arr_esize_w = f_mul16_sa(esize_q, co_rdata[15:0]);
    wire [15:0] arr_lw_w    = f_mul16_sa(lwe_q,   co_rdata[15:0]);

    wire wg_spec_bad_w = wg_xy_gt256_w || (wg_xy_prod_w > 18'd256) || (wg_xyz_prod_w > 18'd256);

    wire cap_ok_w = g6lc_apu_sh_op_lut_pkg::f_sh_lut_cap_ok(ops_q[0]);
    // Only a single, straight-line entry block can be serialized without
    // requiring dynamic region matching or changing subgroup participation.
    wire il_ext = wc_q == 10 && {ops_q[8], ops_q[7], ops_q[6], ops_q[5],
                  ops_q[4], ops_q[3], ops_q[2], ops_q[1], ops_q[0]} ==
                  288'h0000006b_636f6c72_65746e69_5f726564_6168735f_746e656d_67617266_5f545845_5f565053;
    always_comb begin
      il_d = il_q;
      il_bad = 1'b0;
      if (OrderedQuadsEn && il_q != IlOff) begin
        il_bad = (il_q == IlDone) || (il_q == IlReturn && opc_q != 56) ||
                 (opc_q >= 333 && opc_q <= 366);
        case (opc_q)
          10: if (il_ext) begin
            il_bad |= il_q != IlCap;
            il_d = IlExt;
          end
          54: il_bad |= il_q != IlMode || fn_cnt_q != 0 ||
                       ops_q[1] != {16'h0, ent_fn_q};
          248: begin
            il_bad |= il_q != IlMode || !in_func_q || wc_q != 2;
            il_d = IlBody;
          end
          5364: begin
            il_bad |= il_q != IlBody || wc_q != 1;
            il_d = IlHeld;
          end
          5365: begin
            il_bad |= il_q != IlHeld || wc_q != 1;
            il_d = IlReleased;
          end
          253: begin
            il_bad |= il_q != IlReleased || wc_q != 1;
            il_d = IlReturn;
          end
          56: begin
            il_bad |= il_q != IlReturn || wc_q != 1;
            il_d = IlDone;
          end
          57,224,246,247,249,250,251,252,254,255,4416,4431,5110,5111: il_bad = 1'b1;
          default: ;
        endcase
      end
    end

    // H-PT2: row-local 16x32b crow_w_q + 1-word/cycle S_CCAT (eliminates 512b dynamic shifters!)
    logic [31:0]  crow_w_q [16];
    logic         crow_clr_q, crow_b0_q, crow_b0_v_q, crow_lit_q;
    logic [4:0]   crow_lit_n_q, ccat_k_q;
    logic [31:0]  ccat_word_w;
    always_comb begin
      unique case (ccat_k_q[3:0])
        4'd0:  ccat_word_w = co_rdata[0*32  +: 32];
        4'd1:  ccat_word_w = co_rdata[1*32  +: 32];
        4'd2:  ccat_word_w = co_rdata[2*32  +: 32];
        4'd3:  ccat_word_w = co_rdata[3*32  +: 32];
        4'd4:  ccat_word_w = co_rdata[4*32  +: 32];
        4'd5:  ccat_word_w = co_rdata[5*32  +: 32];
        4'd6:  ccat_word_w = co_rdata[6*32  +: 32];
        4'd7:  ccat_word_w = co_rdata[7*32  +: 32];
        4'd8:  ccat_word_w = co_rdata[8*32  +: 32];
        4'd9:  ccat_word_w = co_rdata[9*32  +: 32];
        4'd10: ccat_word_w = co_rdata[10*32 +: 32];
        4'd11: ccat_word_w = co_rdata[11*32 +: 32];
        4'd12: ccat_word_w = co_rdata[12*32 +: 32];
        4'd13: ccat_word_w = co_rdata[13*32 +: 32];
        4'd14: ccat_word_w = co_rdata[14*32 +: 32];
        default: ccat_word_w = co_rdata[15*32 +: 32];
      endcase
    end
    for (genvar gr = 0; gr < 16; gr++) begin : g_crow_w
      assign crow_q[gr*32 +: 32] = crow_w_q[gr];
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) crow_w_q[gr] <= '0;
        else if (crow_clr_q) crow_w_q[gr] <= '0;
        else if (crow_b0_q)  crow_w_q[gr] <= (gr == 0) ? {31'h0, crow_b0_v_q} : 32'h0;
        else if (crow_lit_q) crow_w_q[gr] <= (5'(gr) < crow_lit_n_q) ? ops_q[2 + gr] : 32'h0;
        else if ((st_io_q == S_CCAT) && (cn_q[3:0] == 4'(gr))) crow_w_q[gr] <= ccat_word_w;
      end
    end

    // H-PT2: row-local md_*_q[0..MDN-1] (unique case eliminates 3-deep else-if!)
    wire md_mbi_drop_w = is_mbi_drop(ops_q[3][15:0]);
    for (genvar gm = 0; gm < MDN; gm++) begin : g_md_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          md_id_q[gm]  <= '0; md_m_q[gm]  <= '0; md_off_q[gm] <= '0;
          md_ms_q[gm]  <= '0; md_fl_q[gm] <= '0; md_bi_q[gm]  <= '0;
        end else if ((st_io_q == S_MDC) && (md_hit_d == $clog2(MDN)'(gm))) begin
          if (md_found_d) begin
            unique case (ops_q[2])
              32'd35: md_off_q[gm] <= ops_q[3][15:0];
              32'd7:  md_ms_q[gm]  <= ops_q[3][15:0];
              32'd11: begin
                md_bi_q[gm] <= ops_q[3][6:0];
                md_fl_q[gm] <= md_fl_q[gm] | (md_mbi_drop_w ? APU_SH_MF_DROP : 8'h0);
              end
              default: md_fl_q[gm] <= md_fl_q[gm] | 8'(8'h1 << ops_q[2][2:0]);
            endcase
          end else begin
            md_id_q[gm] <= ops_q[0][9:0];
            md_m_q[gm]  <= ops_q[1][4:0];
            unique case (ops_q[2])
              32'd35: begin
                md_off_q[gm] <= ops_q[3][15:0]; md_ms_q[gm] <= '0;
                md_fl_q[gm]  <= 8'h0;           md_bi_q[gm] <= 7'h7F;
              end
              32'd7: begin
                md_off_q[gm] <= '0;             md_ms_q[gm] <= ops_q[3][15:0];
                md_fl_q[gm]  <= 8'h0;           md_bi_q[gm] <= 7'h7F;
              end
              32'd11: begin
                md_off_q[gm] <= '0;             md_ms_q[gm] <= '0;
                md_fl_q[gm]  <= md_mbi_drop_w ? APU_SH_MF_DROP : 8'h0;
                md_bi_q[gm]  <= ops_q[3][6:0];
              end
              default: begin
                md_off_q[gm] <= '0;             md_ms_q[gm] <= '0;
                md_fl_q[gm]  <= 8'(8'h1 << ops_q[2][2:0]);
                md_bi_q[gm]  <= 7'h7F;
              end
            endcase
          end
        end
      end
    end

    // H-PT4: hoist all pure combinational functions out of always_ff (calls=0!)
    wire        w0_acc_w     = is_accepted(w0_q[15:0]);
    wire [15:0] w0_need_w    = ops_need(w0_q[15:0], w0_q[31:16] - 16'd1);
    wire        opc_ty_w     = is_type_op(opc_q);
    wire        opc_con_w    = is_const_op(opc_q);
    wire        opc_hres_w   = has_result(opc_q);
    wire        opc_agg_w    = agg_ok(opc_q);
    wire        ext450_ok_w  = is_ext450(ops_q[3][15:0]);
    wire        dec_id_ok_w  = is_dec_id(ops_q[1][15:0]);
    wire        bi_ok_w      = is_bi_ok(ops_q[2][15:0]);
    wire        dec_mbr_ok_w = is_dec_mbr(ops_q[2][15:0]);
    wire        mbi_ok_w     = is_mbi_ok(ops_q[3][15:0]);
    wire        sc_op2_ok_w  = is_sc_ok(ops_q[2][3:0]);
    wire        sc_op1_ok_w  = is_sc_ok(ops_q[1][3:0]);
    wire        tg_lc1_w     = tg_is_lc(ops_q[1][9:0]);
    wire        tg_lc2_w     = tg_is_lc(ops_q[2][9:0]);
    wire        sw_free_w    = sw_merge_free();
    wire [15:0] res_rows_w   = res_rows();
    wire [159:0] phi_pack_w  = phi_pack();
    logic [PTSN-1:0] ptsz_hit_v;
    for (genvar gp = 0; gp < PTSN; gp++) begin : g_ptsz_hit
      assign ptsz_hit_v[gp] = (4'(gp) < ptsz_np_q) && (ops_q[0][9:0] == ptsz_ptr_q[gp]);
    end

    // Dedicated 4-bit ty_kind_k_fast_w driven by ty_rdt_k_q (4 loads vs 96 loads -> 0 launch FO4!)
    wire [3:0]  ty_kind_k  = ty_rda[ty_rdt_k_q][3:0];
    wire        de_has_bi_k = de_rda[de_rdt_k_q][29];
    wire        de_has_loc_k = de_rda[de_rdt_k_q][30];
    wire [31:0] de_loc_k   = de_rda[de_rdt_k_q][63:32];

    // Pre-decoded registers latched in S_W0 / S_DEC / S_RES / S_BRC
    logic        w0_bad_w_q, w0_bad_op_q, w0_bad_nl_q;
    logic [15:0] w0_nl_q, res_rows_q, brc_at_q, brc_br_at_q, brc_cl_at_q;
    logic        brc_is_br_q, res_void_q, res_bad_agg_q, res_ovf_q;
    logic        d_sw_ok_q, d_lc_ok_q, d_br1_ovf_q, d_br2_ovf_q, d_brsw_ovf_q, d_brphi_ovf_q;
    logic        d_m16_il_q, d_m16_ok_q, d_m15_bad_q, d_m14_bad_q, d_m11_bad_q, d_m12_bad_q;
    logic        d_m71_bad_q, d_m72_bad_q, d_m59_bad_q, d_m59_sc_q, d_ptsz_hit_q;
    logic        d_il_bad_q, d_m17_il_q, d_m17_ok_q, d_m57_bad_q, d_ops_ovf_q;
    logic        d_ty23_bad_q, d_ty25_bad_q, rm_const_ok_q, wgs_ovf_q, d_is_fs_q, ccat_ovf_q;
    logic        vrb_vin_bi_ok_q, ty_k_none_q, wgs_bad_final_q, d_m250_bad_q;
    logic [6:0]  brc_cl_idx_q;
    il_e         d_il_d_q;
    logic [4:0]  d_phi_cnt_q;
    logic [17:0] d_ops_xy_q, wgs_xy_q;
    logic [31:0] ph_op_id_q;
    logic        mdf_bad0_q, mdf_bad1_q, mdf_bad2_q, vrb2_bi_bad_q, vrb2_vin_bad_q, vrb_loc_bad_q, vrb_has_bi_q;
    logic [2:0]  cph_q;
    logic [4:0]  cidx_q, cmax_q;
    logic [7:0]  wc_m2_x2_q;
    logic        wgs_ov_q;

    wire [17:0] ops_xyz_q_w =
        (ops_q[4][0] ? {9'h0, d_ops_xy_q[8:0]}       : 18'h0) +
        (ops_q[4][1] ? {8'h0, d_ops_xy_q[8:0], 1'b0} : 18'h0) +
        (ops_q[4][2] ? {7'h0, d_ops_xy_q[8:0], 2'b0} : 18'h0) +
        (ops_q[4][3] ? {6'h0, d_ops_xy_q[8:0], 3'b0} : 18'h0) +
        (ops_q[4][4] ? {5'h0, d_ops_xy_q[8:0], 4'b0} : 18'h0) +
        (ops_q[4][5] ? {4'h0, d_ops_xy_q[8:0], 5'b0} : 18'h0) +
        (ops_q[4][6] ? {3'h0, d_ops_xy_q[8:0], 6'b0} : 18'h0);
    wire [17:0] wgs_xyz_q_w =
        (crow_w_q[2][0] ? {9'h0, wgs_xy_q[8:0]}       : 18'h0) +
        (crow_w_q[2][1] ? {8'h0, wgs_xy_q[8:0], 1'b0} : 18'h0) +
        (crow_w_q[2][2] ? {7'h0, wgs_xy_q[8:0], 2'b0} : 18'h0) +
        (crow_w_q[2][3] ? {6'h0, wgs_xy_q[8:0], 3'b0} : 18'h0) +
        (crow_w_q[2][4] ? {5'h0, wgs_xy_q[8:0], 4'b0} : 18'h0) +
        (crow_w_q[2][5] ? {4'h0, wgs_xy_q[8:0], 5'b0} : 18'h0) +
        (crow_w_q[2][6] ? {3'h0, wgs_xy_q[8:0], 6'b0} : 18'h0);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        begin st_q <= S_IDLE; st_io_q <= S_IDLE; end busy_q <= 1'b0; done_o <= 1'b0;
        done_pl_o <= '0; fail_q <= 1'b0; fl_code_q <= '0;
        fl_opc_q <= '0; fl_word_q <= '0; live_q <= '0;
        at_q <= '0; i_q <= '0; nl_q <= '0; w0_q <= '0; opc_q <= '0;
        wc_q <= '0; ph_q <= '0;
        slot_q <= '0; slot_a_q <= '0; slot_b_q <= '0;
        slot_c_q <= '0; slot_d_q <= '0; slot_e_q <= '0;
        nw_q <= '0;
        clr_q <= '0; n_regs_q <= '0; n_init_q <= '0; n_memb_q <= '0;
        scratch_q <= '0; slab_q <= '0; lx_q <= '0; ly_q <= '0;
        lz_q <= '0; entry_off_q <= '0; glsl_id_q <= '0; elem_q <= '0;
        entry_seen_q <= 1'b0; in_func_q <= 1'b0;
        esize_q <= '0; stride_q <= '0; sz_q <= '0; voff_q <= '0;
        lw_q <= '0; lwe_q <= '0;
        nat_off_q <= '0; moff_end_q <= '0;
        cn_q <= '0; cn_i_q <= '0;
        crow_clr_q <= 1'b0; crow_b0_q <= 1'b0; crow_b0_v_q <= 1'b0; crow_lit_q <= 1'b0;
        crow_lit_n_q <= '0; ccat_k_q <= '0;
        dw_br_q <= 1'b0; dw_cl_q <= 1'b0;
        dw_br_idx_q <= '0; dw_cl_idx_q <= '0;
        dw_br_at_q <= '0; dw_cl_at_q <= '0;
        dw_br_tg_q <= '0; dw_cl_id_q <= '0;
        w0_bad_w_q <= 1'b0; w0_bad_op_q <= 1'b0; w0_bad_nl_q <= 1'b0;
        w0_nl_q <= '0; res_rows_q <= '0; brc_at_q <= '0;
        brc_br_at_q <= '0; brc_cl_at_q <= '0;
        brc_is_br_q <= 1'b0; res_void_q <= 1'b0; res_bad_agg_q <= 1'b0; res_ovf_q <= 1'b0;
        d_sw_ok_q <= 1'b0; d_lc_ok_q <= 1'b0;
        d_br1_ovf_q <= 1'b0; d_br2_ovf_q <= 1'b0; d_brsw_ovf_q <= 1'b0; d_brphi_ovf_q <= 1'b0;
        d_m16_il_q <= 1'b0; d_m16_ok_q <= 1'b0; d_m15_bad_q <= 1'b0; d_m14_bad_q <= 1'b0;
        d_m11_bad_q <= 1'b0; d_m12_bad_q <= 1'b0; d_m71_bad_q <= 1'b0; d_m72_bad_q <= 1'b0;
        d_m59_bad_q <= 1'b0; d_m59_sc_q <= 1'b0; d_ptsz_hit_q <= 1'b0;
        d_il_bad_q <= 1'b0; d_il_d_q <= IlOff;
        d_m17_il_q <= 1'b0; d_m17_ok_q <= 1'b0; d_m57_bad_q <= 1'b0; d_ops_ovf_q <= 1'b0;
        d_ty23_bad_q <= 1'b0; d_ty25_bad_q <= 1'b0; rm_const_ok_q <= 1'b0; wgs_ovf_q <= 1'b0;
        d_is_fs_q <= 1'b0; ccat_ovf_q <= 1'b0; vrb_vin_bi_ok_q <= 1'b0; brc_cl_idx_q <= '0;
        ty_k_none_q <= 1'b0; wgs_bad_final_q <= 1'b0; d_m250_bad_q <= 1'b0;
        d_phi_cnt_q <= '0; d_ops_xy_q <= '0; wgs_xy_q <= '0; ph_op_id_q <= '0;
        mdf_bad0_q <= 1'b0; mdf_bad1_q <= 1'b0; mdf_bad2_q <= 1'b0;
        vrb2_bi_bad_q <= 1'b0; vrb2_vin_bad_q <= 1'b0; vrb_loc_bad_q <= 1'b0; vrb_has_bi_q <= 1'b0;
        cph_q <= 3'd4; cidx_q <= '0; cmax_q <= '0; wc_m2_x2_q <= '0; wgs_ov_q <= 1'b0;
        dw_rm_q <= 1'b0; dw_bk_q <= 1'b0; dw_ph_q <= 1'b0;
        dw_rm_id_q <= '0; dw_bk_id_q <= '0; dw_ph_id_q <= '0;
        dw_rm_w_q <= '0; dw_bk_w_q <= '0; dw_ph_w_q <= '0;
        dw_fn_q <= 1'b0; dw_pt_q <= 1'b0;
        dw_fn_id_q <= '0; dw_fn_w_q <= '0;
        dw_pt_id_q <= '0; dw_pt_w_q <= '0;
        ent_fn_q <= '0; fn_at_q <= '0; fn_id_q <= '0;
        fn_cnt_q <= '0; fn_par_q <= '0; fn_pb_q <= '0;
        fn_head_q <= 1'b0; is_par_q <= 1'b0;
        fs_late_q <= 1'b0; fs_fdepth_q <= 1'b0; fs_bary_q <= 1'b0; fs_pcoord_q <= 1'b0; il_q <= IlOff;
        fs_coord_q <= 1'b0;
        vs_sidefx_q <= 1'b0; vs_store_q <= 1'b0; vs_sbuf_q <= 1'b0;
        vs_ptsz_q <= 1'b0; ptsz_base_v_q <= 1'b0; ptsz_midx_v_q <= 1'b0;
        ptsz_np_q <= '0;
        cl_n_q <= '0;
        md_n_q <= '0; br_n_q <= '0; mp_q <= 1'b0; lp_n_q <= '0;
        for (int t = 0; t < OPB; t++) ops_q[t] <= '0;
        em_q <= APU_SH_EM_GLCOMPUTE; sbi_q <= 1'b0;
        in_mask_q <= '0; out_mask_q <= '0; vfl_q <= '0;
        br_k_q <= '0; br_kn_q <= '0; br_ret_q <= S_IDLE; br_adv_at_q <= 1'b0;
      end else begin
        done_o <= 1'b0;
        dw_rm_q <= 1'b0; dw_bk_q <= 1'b0; dw_ph_q <= 1'b0;
        dw_fn_q <= 1'b0; dw_pt_q <= 1'b0;
        dw_br_q <= 1'b0; dw_cl_q <= 1'b0;
        crow_clr_q <= 1'b0; crow_b0_q <= 1'b0; crow_lit_q <= 1'b0;
        if ((st_q == S_MDC) && !md_found_d) md_n_q <= md_n_q + 7'd1;
        unique case (st_q)
          S_IDLE: begin
            busy_q <= 1'b0;
            if (retire_i) live_q[retire_slot_i] <= 1'b0;
            if (commit_i && !busy_q) begin
              busy_q <= 1'b1;
              slot_q   <= commit_pl_i.slot; slot_a_q <= commit_pl_i.slot;
              slot_b_q <= commit_pl_i.slot; slot_c_q <= commit_pl_i.slot;
              slot_d_q <= commit_pl_i.slot; slot_e_q <= commit_pl_i.slot;
              nw_q <= commit_pl_i.nwords;
              fail_q <= 1'b0; fl_code_q <= '0; fl_opc_q <= '0;
              fl_word_q <= '0; n_regs_q <= '0; n_init_q <= '0;
              n_memb_q <= '0; scratch_q <= '0; slab_q <= '0;
              lx_q <= '0; ly_q <= '0; lz_q <= '0; entry_off_q <= '0;
              glsl_id_q <= '0; entry_seen_q <= 1'b0;
              in_func_q <= 1'b0; md_n_q <= '0; br_n_q <= '0;
              mp_q <= 1'b0; lp_n_q <= '0;
              sz_q <= '0; cn_q <= '0;
              em_q <= APU_SH_EM_GLCOMPUTE;
              ent_fn_q <= '0; fn_cnt_q <= '0; fn_par_q <= '0;
              fn_pb_q <= '0; fn_head_q <= 1'b0; is_par_q <= 1'b0;
              fs_late_q <= 1'b0; fs_fdepth_q <= 1'b0; fs_bary_q <= 1'b0; fs_pcoord_q <= 1'b0; il_q <= IlOff;
              fs_coord_q <= 1'b0;
              vs_sidefx_q <= 1'b0; vs_store_q <= 1'b0; vs_sbuf_q <= 1'b0;
              vs_ptsz_q <= 1'b0; ptsz_base_v_q <= 1'b0; ptsz_midx_v_q <= 1'b0;
              ptsz_np_q <= '0;
              cl_n_q <= '0;
              in_mask_q <= '0; out_mask_q <= '0; sbi_q <= 1'b0;
              live_q[commit_pl_i.slot] <= 1'b0;
              if (commit_pl_i.nwords < 5) begin
                fl_code_q <= APU_SH_FAULT_MAGIC; fail_q <= 1'b1;
                begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end else begin
                clr_q <= '0; begin st_q <= S_CLR; st_io_q <= S_CLR; end
              end
            end
          end
          S_CLR: begin
            if (clr_q == IW'(ShaderIds - 1)) begin
              i_q <= '0; at_q <= '0; begin st_q <= S_HDR; st_io_q <= S_HDR; end
            end else clr_q <= clr_q + 1;
          end
          // ---- header: issue words 0..4, check on arrival ------------
          S_HDR: begin
            unique case (i_q[2:0])
              3'd1: begin
                if (pr_rdata != 32'h0723_0203) begin
                  fl_code_q <= APU_SH_FAULT_MAGIC; fl_word_q <= '0;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else i_q <= i_q + 16'd1;
              end
              3'd2: begin
                if (pr_rdata[23:16] > 8'd6) begin
                  fl_code_q <= APU_SH_FAULT_VERSION; fl_word_q <= 16'd1;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else i_q <= i_q + 16'd1;
              end
              3'd4: begin
                if (pr_rdata > 32'(ShaderIds)) begin
                  fl_code_q <= APU_SH_FAULT_BOUND; fl_word_q <= 16'd3;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else i_q <= i_q + 16'd1;
              end
              3'd5: begin
                at_q <= 16'd5; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
              default: i_q <= i_q + 16'd1;
            endcase
          end
          S_IW: begin
            if (at_q >= nw_q) begin st_q <= S_IW_END; st_io_q <= S_IW_END; end
            else              begin st_q <= S_W0;     st_io_q <= S_W0;     end
          end
          S_IW_END: begin
            unique casez ({!entry_seen_q, in_func_q, (il_q != IlOff && il_q != IlDone), (br_n_q != 8'd0)})
              4'b1zzz: begin
                fl_code_q <= APU_SH_FAULT_ENTRY; fail_q <= 1'b1;
                begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              4'b01zz: begin
                fl_code_q <= APU_SH_FAULT_WORDS;
                fl_word_q <= nw_q - 16'd1; fail_q <= 1'b1;
                begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              4'b001z: begin
                fl_code_q <= APU_SH_FAULT_EXECMODE; fl_opc_q <= 16'd16;
                fl_word_q <= at_q; fail_q <= 1'b1;
                begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              4'b0001: begin
                ph_q         <= '0;
                brc_br_at_q  <= br_at_q[0];
                brc_cl_at_q  <= cl_at_q[0];
                brc_cl_idx_q <= (br_n_q == 8'd1) ? 7'd1 : 7'd0;
                begin st_q <= S_BRC; st_io_q <= S_BRC; end
              end
              default: begin st_q <= S_ENT; st_io_q <= S_ENT; end
            endcase
          end
          S_W0: begin
            w0_q        <= pr_rdata;
            opc_q       <= pr_rdata[15:0];
            wc_q        <= pr_rdata[31:16];
            mp_q        <= (opc_q == 16'd246 || opc_q == 16'd247);
            w0_bad_w_q  <= (pr_rdata[31:16] == 16'd0) ||
                           (({1'b0, at_q} + {1'b0, pr_rdata[31:16]}) > {1'b0, nw_q});
            fl_opc_q    <= pr_rdata[15:0];
            fl_word_q   <= at_q;
            begin st_q <= S_W0D; st_io_q <= S_W0D; end
          end
          S_W0D: begin
            unique casez ({w0_bad_w_q,
                           (!w0_acc_w && !(OrderedQuadsEn && il_q != IlOff &&
                                           (opc_q == 16'd5364 || opc_q == 16'd5365))),
                           (w0_need_w > 16'(OPB))})
              3'b1zz: begin
                fl_code_q <= APU_SH_FAULT_WORDS;
                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              3'b01z: begin
                fl_code_q <= APU_SH_FAULT_OPCODE;
                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              3'b001: begin
                fl_code_q <= APU_SH_FAULT_WORDS;
                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              default: begin
                nl_q <= w0_need_w;
                i_q  <= '0; begin st_q <= S_LD; st_io_q <= S_LD; end
                if (opc_q == 16'd99 || (opc_q >= 16'd227 && opc_q <= 16'd242))
                  vs_sidefx_q <= 1'b1;
                else if (opc_q == 16'd62)
                  vs_store_q <= 1'b1;
              end
            endcase
          end
          S_LD: begin
            if (i_q != 0) ops_q[i_q - 1] <= pr_rdata;
            if (i_q == nl_q) begin
              ph_q <= '0; begin st_q <= S_DEC; st_io_q <= S_DEC; end
            end else i_q <= i_q + 1;
          end
          S_DEC: begin
            d_il_bad_q    <= il_bad;
            d_il_d_q      <= il_d;
            d_sw_ok_q     <= sw_free_w;
            d_lc_ok_q     <= mp_q || tg_lc1_w || tg_lc2_w;
            d_m250_bad_q  <= !(mp_q || tg_lc1_w || tg_lc2_w) || (br_n_q + 8'd2 > 8'(BRN));
            d_br1_ovf_q   <= (br_n_q >= 8'(BRN));
            d_br2_ovf_q   <= (br_n_q + 8'd2 > 8'(BRN));
            d_brsw_ovf_q  <= (wc_q < 16'd3) || (wc_q > 16'd257) ||
                             (({1'b0, br_n_q} + {2'b0, (wc_q[7:1] - 7'd1)}) > 9'(BRN));
            d_brphi_ovf_q <= (wc_q < 16'd5) || !wc_q[0] || (wc_q > 16'd11) ||
                             ((br_n_q + 8'((wc_q[4:0] - 5'd3) >> 1)) > 8'(BRN));
            d_phi_cnt_q   <= 5'((wc_q[5:0] - 6'd3) >> 1);
            d_m17_il_q    <= OrderedQuadsEn && (ops_q[0] == 32'd5378) && (wc_q == 16'd2) &&
                             !entry_seen_q && (il_q == IlOff);
            d_m17_ok_q    <= cap_ok_w;
            d_m16_il_q    <= OrderedQuadsEn && (il_q == IlExt) && (em_q == APU_SH_EM_FRAGMENT) &&
                             (wc_q == 16'd3) && (ops_q[0] == {16'h0, ent_fn_q}) && (ops_q[1] == 32'd5366);
            d_m16_ok_q    <= (ops_q[1] <= 32'd5) || (ops_q[1] == 32'd7) || (ops_q[1] == 32'd10) ||
                             (ops_q[1] == 32'd12) || (ops_q[1] == 32'd14) || (ops_q[1] == 32'd15) ||
                             (ops_q[1] == 32'd16) || (ops_q[1] >= 32'd19 && ops_q[1] <= 32'd29) ||
                             (ops_q[1] == 32'd4421) || (ops_q[1] == 32'd5088) ||
                             (ops_q[1] == 32'd5089) || (ops_q[1] == 32'd5289) || (ops_q[1] == 32'd6023);
            d_ops_xy_q    <= ops_xy_w;
            d_ops_ovf_q   <= ops_wg_ovf_w || (ops_xy_w > 18'd256);
            d_m15_bad_q   <= (ops_q[0] != APU_SH_EM_VERTEX) && (ops_q[0] != APU_SH_EM_TESS_CTRL) &&
                             (ops_q[0] != APU_SH_EM_TESS_EVAL) && (ops_q[0] != APU_SH_EM_GEOMETRY) &&
                             (ops_q[0] != APU_SH_EM_FRAGMENT) && (ops_q[0] != APU_SH_EM_GLCOMPUTE);
            d_m14_bad_q   <= !((ops_q[0] == 32'd0 || ops_q[0] == 32'd5348) &&
                               (ops_q[1] == 32'd1 || ops_q[1] == 32'd3));
            d_m11_bad_q   <= (nl_q < 16'd5) || (ops_q[1] != 32'h4C53_4C47) ||
                             (ops_q[2] != 32'h6474_732E) || (ops_q[3] != 32'h3035_342E) || (ops_q[4] != 32'd0);
            d_m12_bad_q   <= (ops_q[2][9:0] != glsl_id_q) || !ext450_ok_w;
            d_m71_bad_q   <= !dec_id_ok_w || (ops_q[1] == 32'd11 && !bi_ok_w);
            d_m72_bad_q   <= !dec_mbr_ok_w || (ops_q[2] == 32'd11 && !mbi_ok_w);
            d_m57_bad_q   <= !id_ok1 || (ops_q[2] >= 32'(ShaderIds));
            d_m59_bad_q   <= (wc_q > 16'd5) ||
                             (wc_q == 16'd5 && ops_q[2][3:0] != APU_SH_SC_WORKGROUP &&
                              ops_q[2][3:0] != APU_SH_SC_PRIVATE && ops_q[2][3:0] != APU_SH_SC_FUNCTION) ||
                             (wc_q == 16'd5 && ops_q[2][3:0] == APU_SH_SC_FUNCTION && fn_id_q != ent_fn_q);
            d_m59_sc_q    <= sc_op2_ok_w;
            d_ptsz_hit_q  <= |ptsz_hit_v;
            d_ty23_bad_q  <= (ops_q[2] == 32'd0) || (ops_q[2] > 32'd4);
            d_ty25_bad_q  <= (ops_q[1] >= 32'(ShaderIds)) ||
                             !(ops_q[2] <= 32'd3 ||
                               ((ops_q[2] == 32'd5 || ops_q[2] == 32'd6) &&
                                ops_q[3] == 32'd0 && ops_q[4] == 32'd0)) ||
                             (ops_q[3] > 32'd1) || (ops_q[4] > 32'd1) || (ops_q[5] != 32'd0) ||
                             (ops_q[6] != 32'd1 && ops_q[6] != 32'd2) || (ops_q[7] > 32'd41);
            d_is_fs_q     <= (em_q == APU_SH_EM_FRAGMENT);
            cph_q         <= 3'd5;
            cidx_q        <= '0;
            cmax_q        <= 5'(wc_q - 16'd3);
            wc_m2_x2_q    <= {wc_q[6:0] - 7'd2, 1'b0};
            ph_op_id_q    <= ops_q[1];
            il_q          <= il_d;
            if (il_bad) begin
              fl_code_q <= APU_SH_FAULT_EXECMODE;
              fail_q    <= 1'b1;
              begin st_q <= S_DONE; st_io_q <= S_DONE; end
            end else begin
              begin st_q <= S_OP; st_io_q <= S_OP; end
            end
          end
          S_OP: begin
            unique case (opc_q)
              0,3,5,6,7,8: begin
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
              17: begin
                if (d_m17_il_q) begin
                  il_q <= IlCap;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end else if (!d_m17_ok_q) begin
                  fl_code_q <= APU_SH_FAULT_CAP; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              14: begin
                if (d_m14_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_MEMMODEL;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              15: begin
                if (d_m15_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_ENTRY;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (entry_seen_q) begin
                  fl_code_q <= APU_SH_FAULT_TWO_ENTRY;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  entry_seen_q <= 1'b1;
                  em_q <= ops_q[0][3:0];
                  ent_fn_q <= ops_q[1][15:0];
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              16: begin
                unique casez ({d_m16_il_q, d_m16_ok_q, (ops_q[1] != 32'd17)})
                  3'b1zz: begin
                    il_q <= IlMode;
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                  3'b01z: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                  3'b001: begin
                    fl_code_q <= APU_SH_FAULT_EXECMODE;
                    fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                  end
                  default: begin
                    d_ops_ovf_q <= d_ops_ovf_q || (ops_xyz_q_w > 18'd256);
                    begin st_q <= S_M16_WG; st_io_q <= S_M16_WG; end
                  end
                endcase
              end
              11: begin
                if (d_m11_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  glsl_id_q <= ops_q[0][9:0];
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              12: begin
                if (d_m12_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE;
                  fl_opc_q  <= ops_q[3][15:0];
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (n_regs_q >= 16'(ShaderRegs)) begin
                  fl_code_q <= APU_SH_FAULT_REGS;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_rm_q <= 1'b1; dw_rm_id_q <= ops_q[1][9:0];
                  dw_rm_w_q <= {2'b00, 4'h0, ops_q[0][9:0], n_regs_q};
                  n_regs_q <= n_regs_q + 1;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              71: begin
                if (d_m71_bad_q) begin
                  fl_code_q <= (ops_q[1] == 11 && ops_q[2][15:0] == 16'd22)
                               ? APU_SH_FAULT_VAR : APU_SH_FAULT_DECOR;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok0) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  ph_q <= '0; begin st_q <= S_DRC; st_io_q <= S_DRC; end
                end
              end
              72: begin
                if (d_m72_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_DECOR;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!md_found_d && md_n_q >= 7'(MDN)) begin
                  fl_code_q <= APU_SH_FAULT_DECOR;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  begin st_q <= S_MDC; st_io_q <= S_MDC; end
                end
              end
              245: begin
                if (d_brphi_ovf_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (d_phi_cnt_q == 5'd0) begin
                  ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[3][9:0];
                  br_n_q      <= br_n_q + 8'd1;
                  ph_q        <= '0;
                  if (d_phi_cnt_q == 5'd1) begin
                    begin st_q <= S_RES; st_io_q <= S_RES; end
                  end else begin
                    br_k_q      <= 5'd1;
                    br_kn_q     <= d_phi_cnt_q;
                    br_ret_q    <= S_RES;
                    br_adv_at_q <= 1'b0;
                    begin st_q <= S_BRP; st_io_q <= S_BRP; end
                  end
                end
              end
              246: begin
                if (lp_n_q >= 4'(CFD) || d_br2_ovf_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[0][9:0];
                  br_n_q      <= br_n_q + 8'd1;
                  br_k_q      <= 5'd0;
                  br_kn_q     <= 5'd1;
                  br_ret_q    <= S_IW;
                  br_adv_at_q <= 1'b1;
                  lp_m_q[lp_n_q] <= ops_q[0][9:0];
                  lp_c_q[lp_n_q] <= ops_q[1][9:0];
                  lp_n_q <= lp_n_q + 1;
                  begin st_q <= S_BRP; st_io_q <= S_BRP; end
                end
              end
              247: begin
                if (d_br1_ovf_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[0][9:0];
                  br_n_q <= br_n_q + 8'd1;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              248: begin
                if (!id_ok0) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_bk_q <= 1'b1; dw_bk_id_q <= ops_q[0][9:0];
                  dw_bk_w_q <= {16'h0, 1'b1, at_q[14:0]};
                  fn_head_q <= 1'b0;
                  if (lp_n_q != 0 && lp_m_q[lp_n_q-4'd1] == ops_q[0][9:0])
                    lp_n_q <= lp_n_q - 4'd1;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              249: begin
                if (d_br1_ovf_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok0) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[0][9:0];
                  br_n_q <= br_n_q + 8'd1;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              250: begin
                if (d_m250_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[1][9:0];
                  br_n_q      <= br_n_q + 8'd1;
                  br_k_q      <= 5'd0;
                  br_kn_q     <= 5'd1;
                  br_ret_q    <= S_IW;
                  br_adv_at_q <= 1'b1;
                  begin st_q <= S_BRP; st_io_q <= S_BRP; end
                end
              end
              251: begin
                if (!d_sw_ok_q || d_brsw_ovf_q) begin
                  fl_code_q <= APU_SH_FAULT_BRANCH;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  dw_br_q     <= 1'b1;
                  dw_br_idx_q <= br_n_q[6:0];
                  dw_br_at_q  <= at_q;
                  dw_br_tg_q  <= ops_q[1][9:0];
                  br_n_q      <= br_n_q + 8'd1;
                  if (((wc_q - 16'd3) >> 1) == 0) begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end else begin
                    br_k_q      <= 5'd0;
                    br_kn_q     <= 5'((wc_q - 16'd3) >> 1);
                    br_ret_q    <= S_IW;
                    br_adv_at_q <= 1'b1;
                    begin st_q <= S_BRP; st_io_q <= S_BRP; end
                  end
                end
              end
              52: begin
                fl_code_q <= APU_SH_FAULT_SPEC; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              54: begin
                // G3a-i: multiple OpFunction bodies — each occupies a
                // function-table row {npar, pbase, off}; entry_off is
                // the row whose id the OpEntryPoint named
                if (in_func_q) begin
                  fl_code_q <= APU_SH_FAULT_WORDS; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (fn_cnt_q >= 5'(MaxFuncs)) begin
                  fl_code_q <= APU_SH_FAULT_FUNC; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  in_func_q <= 1'b1; fn_head_q <= 1'b1;
                  fn_par_q <= '0;
                  fn_at_q  <= at_q; fn_id_q <= ops_q[1][15:0];
                  fn_pb_q  <= PTW'(fn_cnt_q) << $clog2(MaxParams);
                  fn_cnt_q <= fn_cnt_q + 5'd1;
                  if (ops_q[1][15:0] == ent_fn_q)
                    entry_off_q <= at_q;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              55: begin
                // OpFunctionParameter — only inside the function head
                // (before its first label); the result register rides
                // S_RES and the param table records its RF row so the
                // wave can copy arguments in
                if (!in_func_q || !fn_head_q ||
                    fn_par_q >= 5'(MaxParams)) begin
                  fl_code_q <= APU_SH_FAULT_FUNC; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok0 || !id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  is_par_q <= 1'b1;
                  ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                end
              end
              56: begin
                // OpFunctionEnd — publishes the function row
                if (!in_func_q) begin
                  fl_code_q <= APU_SH_FAULT_WORDS; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  in_func_q <= 1'b0;
                  dw_fn_q <= 1'b1; dw_fn_id_q <= fn_id_q[9:0];
                  dw_fn_w_q <= {fn_par_q[3:0], 12'(fn_pb_q),
                                fn_at_q[15:0]};
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              57: begin
                unique casez ({!in_func_q, (cl_n_q >= 8'(CLN)), d_m57_bad_q})
                  3'b1zz: begin fl_code_q <= APU_SH_FAULT_OPCODE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
                  3'b01z: begin fl_code_q <= APU_SH_FAULT_FUNC;   fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
                  3'b001: begin fl_code_q <= APU_SH_FAULT_BOUND;  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
                  default: begin
                    dw_cl_q     <= 1'b1;
                    dw_cl_idx_q <= cl_n_q[6:0];
                    dw_cl_at_q  <= at_q;
                    dw_cl_id_q  <= ops_q[2][9:0];
                    cl_n_q      <= cl_n_q + 8'd1;
                    ph_q        <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                  end
                endcase
              end
              254: begin
                if (!in_func_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              252, 4416, 5380: begin
                if (!d_is_fs_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  fs_late_q <= 1'b1;
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              5381: begin
                if (!d_is_fs_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                end
              end
              59: begin
                if (d_m59_bad_q) begin
                  fl_code_q <= APU_SH_FAULT_VAR;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!d_m59_sc_q) begin
                  fl_code_q <= APU_SH_FAULT_STORAGE;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (n_regs_q >= 16'(ShaderRegs) ||
                             n_init_q >= 16'(ShaderInit)) begin
                  fl_code_q <= APU_SH_FAULT_REGS;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok0 || !id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  if (ops_q[2][3:0] == APU_SH_SC_SBUF) vs_sbuf_q <= 1'b1;
                  ph_q <= '0; begin st_q <= S_VRB; st_io_q <= S_VRB; end
                end
              end
              87,89,91,93,105,207,208,209,210,211,212,213,214,215: begin
                if (!d_is_fs_q) begin
                  fl_code_q <= APU_SH_FAULT_OPCODE;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (!id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                end
              end
              62: begin
                if (d_ptsz_hit_q) vs_ptsz_q <= 1'b1;
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
              65,66: begin
                if (!id_ok1) begin
                  fl_code_q <= APU_SH_FAULT_BOUND;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (ptsz_base_v_q && ptsz_midx_v_q &&
                             (ops_q[2][9:0] == ptsz_base_q) && (wc_q == 16'd5)) begin
                  ptsi_res_q <= ops_q[1][9:0];
                  ptsi_cid_q <= ops_q[3][9:0];
                  ph_q <= '0; begin st_q <= S_PTS; st_io_q <= S_PTS; end
                end else begin
                  ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                end
              end
              default: begin
                unique casez ({opc_ty_w, opc_con_w, opc_hres_w})
                  3'b1zz: begin
                    if (!id_ok0) begin
                      fl_code_q <= APU_SH_FAULT_BOUND;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      ph_q <= '0; begin st_q <= S_TYC; st_io_q <= S_TYC; end
                    end
                  end
                  3'b01z: begin
                    if (!id_ok1) begin
                      fl_code_q <= APU_SH_FAULT_BOUND;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      ph_q <= '0; begin st_q <= S_CON; st_io_q <= S_CON; end
                    end
                  end
                  3'b001: begin
                    if (!id_ok1) begin
                      fl_code_q <= APU_SH_FAULT_BOUND;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
                    end
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
            endcase
          end
          // ---- OpDecorate RMW -----------------------------------------
          S_DRC: begin
            if (ph_q == 0) ph_q <= 1;
            else begin
              at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
            end
          end
          // ---- OpMemberDecorate window append -------------------------
          S_MDC: begin
            at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
          end
          // ---- type ops ----------------------------------------------
          S_TYC: begin
            unique case (opc_q)
              // ---- §12.3 C/5b: image-family types -------------------
              25: begin
                unique case (ph_q)
                  0: begin
                    if (d_ty25_bad_q) begin
                      fl_code_q <= APU_SH_FAULT_TYPE;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 1;
                  end
                  1: begin
                    if (ty_kind_k != APU_SH_TK_INT &&
                        ty_kind_k != APU_SH_TK_FLOAT) begin
                      fl_code_q <= APU_SH_FAULT_TYPE;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 2;
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              26: begin
                if (wc_q != 2) begin          // OpTypeSampler %id
                  fl_code_q <= APU_SH_FAULT_TYPE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else if (ph_q == 0) ph_q <= 1;
                else begin
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              27: begin
                unique case (ph_q)
                  0: begin
                    if (ops_q[1] >= 32'(ShaderIds)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 1;
                  end
                  1: begin
                    // the sampled-image's element must be a sampled
                    // (cols==1) image type
                    if (ty_kind_k != APU_SH_TK_IMG ||
                        ty_rdata[10:8] != 3'd1) begin
                      fl_code_q <= APU_SH_FAULT_TYPE;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 2;
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              19,20,21,22: begin
                if (ph_q == 0) begin
                  if ((opc_q == 21 && !(ops_q[1] == 32'd8 || ops_q[1] == 32'd16 ||
                                        ops_q[1] == 32'd32 || ops_q[1] == 32'd64)) ||
                      (opc_q == 22 && !(ops_q[1] == 32'd16 || ops_q[1] == 32'd32 ||
                                        ops_q[1] == 32'd64))) begin
                    fl_code_q <= APU_SH_FAULT_TYPE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                  end else ph_q <= 1;
                end else begin
                  at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                end
              end
              23,24: begin
                unique case (ph_q)
                  0: begin
                    unique casez ({(ops_q[1] >= 32'(ShaderIds)), d_ty23_bad_q})
                      2'b1z: begin
                        fl_code_q <= APU_SH_FAULT_FWDREF;
                        fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                      end
                      2'b01: begin
                        fl_code_q <= APU_SH_FAULT_TYPE;
                        fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                      end
                      default: ph_q <= 8'd1;
                    endcase
                  end
                  1: begin
                    ty_k_none_q <= (ty_kind_k == APU_SH_TK_NONE);
                    begin st_q <= S_TYC_K; st_io_q <= S_TYC_K; end
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              28: begin
                unique case (ph_q)
                  0: begin
                    if (ops_q[1] >= 32'(ShaderIds) ||
                        ops_q[2] >= 32'(ShaderIds)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 1;
                  end
                  1: begin
                    ty_k_none_q <= (ty_kind_k == APU_SH_TK_NONE);
                    esize_q     <= ty_size;
                    lwe_q       <= ty_lw;
                    begin st_q <= S_TYC_K; st_io_q <= S_TYC_K; end
                  end
                  2: ph_q <= 3;
                  3: begin
                    // length operand must be a registered constant
                    if (rm_rdata[31:30] != 2'b01) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 4;
                  end
                  4: begin
                    esize_q <= arr_esize_w;
                    lw_q    <= arr_lw_w;
                    sz_q    <= co_rdata[15:0];
                    ph_q    <= 5;
                  end
                  5: begin
                    stride_q <= de_rdata[63:32]; ph_q <= 6;
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              29: begin
                unique case (ph_q)
                  0: begin
                    if (ops_q[1] >= 32'(ShaderIds)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 1;
                  end
                  1: begin
                    ty_k_none_q <= (ty_kind_k == APU_SH_TK_NONE);
                    begin st_q <= S_TYC_K; st_io_q <= S_TYC_K; end
                  end
                  2: ph_q <= 3;
                  3: begin
                    stride_q <= de_rdata[63:32]; ph_q <= 4;
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              30: begin
                unique casez ({(ph_q == 8'd0),
                               (ph_q < wc_m2_x2_q),
                               ph_q[0],
                               (ph_q == wc_m2_x2_q)})
                  4'b1zzz: begin
                    sz_q <= '0; sbi_q <= 1'b0; nat_off_q <= '0; lw_q <= '0;
                    ph_op_id_q <= ops_q[1];
                    ph_q       <= (wc_m2_x2_q == 8'd0) ? 8'd1 : 8'd1;
                  end
                  4'b010z: begin
                    ph_op_id_q <= ops_q[1 + (ph_q >> 1)];
                    ph_q       <= ph_q + 8'd1;
                  end
                  4'b011z: begin
                    mdf_bad0_q <= (ty_kind_k == APU_SH_TK_NONE) ||
                                  (ph_op_id_q >= 32'(ShaderIds));
                    mdf_bad1_q <= ((n_memb_q + (ph_q >> 1)) >= 16'(ShaderMembers));
                    mdf_bad2_q <= (((ph_q >> 1) == 0) && (mdv_bi != 7'h7F) && (mdv_bi != 7'(APU_SH_BI_POSITION))) ||
                                  (((ph_q >> 1) != 0) && sbi_q &&
                                   (mdv_bi != 7'(APU_SH_BI_POINTSIZE)) &&
                                   (mdv_bi != 7'(APU_SH_BI_CLIPDIST))  &&
                                   (mdv_bi != 7'(APU_SH_BI_CULLDIST))) ||
                                  (((ph_q >> 1) != 0) && !sbi_q && (mdv_bi != 7'h7F));
                    moff_end_q <= moff_w + ty_size;
                    nat_off_q  <= moff_w + ty_size;
                    lw_q       <= lw_q + ty_lw;
                    if ((ph_q >> 1) == 0) sbi_q <= (mdv_bi != 7'h7F);
                    if (mdv_bi == 7'(APU_SH_BI_POINTSIZE)) begin
                      ptsz_midx_q   <= ph_q[5:1];
                      ptsz_midx_v_q <= 1'b1;
                    end
                    begin st_q <= S_MDF0; st_io_q <= S_MDF0; end
                  end
                  4'b00z1: begin
                    n_memb_q <= n_memb_q + (wc_q - 16'd2);
                    ph_q     <= ph_q + 8'd1;
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              32: begin
                unique case (ph_q)
                  0: begin
                    if (!sc_op1_ok_w) begin
                      fl_code_q <= APU_SH_FAULT_STORAGE;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else if (ops_q[2] >= 32'(ShaderIds)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= 1;
                  end
                  1: begin
                    ty_k_none_q <= (ty_kind_k == APU_SH_TK_NONE);
                    begin st_q <= S_TYC_K; st_io_q <= S_TYC_K; end
                  end
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              33: begin
                unique casez ({(ph_q < wc_m2_x2_q), ph_q[0], (ph_q == (wc_m2_x2_q + 8'd1))})
                  3'b10z: begin
                    ph_op_id_q <= ops_q[1 + (ph_q >> 1)];
                    ph_q       <= ph_q + 8'd1;
                  end
                  3'b11z: begin
                    if ((ph_op_id_q >= 32'(ShaderIds)) || (ty_kind_k == APU_SH_TK_NONE)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else ph_q <= ph_q + 8'd1;
                  end
                  3'b0z1: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                  default: ph_q <= ph_q + 8'd1;
                endcase
              end
              default: begin
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
            endcase
          end
          // ---- constant ops ------------------------------------------
          S_CON: begin
            unique case (opc_q)
              41,42,48,49: begin
                unique case (ph_q)
                  0: begin
                    crow_b0_q   <= 1'b1;
                    crow_b0_v_q <= (opc_q == 16'd41 || opc_q == 16'd48);
                    cn_q <= 5'd1; ph_q <= 8'd3;
                  end
                  3: ph_q <= 8'd1;
                  1: ph_q <= 8'd2;
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              43,50: begin
                unique case (ph_q)
                  0: begin
                    if (wc_q > 16'd19) begin
                      fl_code_q <= APU_SH_FAULT_CONST;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      crow_lit_q   <= 1'b1;
                      crow_lit_n_q <= 5'(wc_q - 16'd3);
                      cn_q         <= 5'(wc_q - 16'd3);
                      ph_q         <= 8'd3;
                    end
                  end
                  3: ph_q <= 8'd1;
                  1: ph_q <= 8'd2;
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              46: begin
                unique case (ph_q)
                  0: begin
                    if (ops_q[0] >= 32'(ShaderIds)) begin
                      fl_code_q <= APU_SH_FAULT_FWDREF;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      crow_clr_q <= 1'b1;
                      ph_q       <= 8'd1;
                    end
                  end
                  1: begin
                    cn_q <= (ty_size == 16'd0) ? 5'd1 : 5'((32'(ty_size) + 32'd3) >> 2);
                    ph_q <= 8'd2;
                  end
                  2: ph_q <= 8'd3;
                  default: begin
                    at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
                  end
                endcase
              end
              44,51: begin
                unique case (cph_q)
                  3'd5: begin
                    crow_clr_q <= 1'b1;
                    cn_q       <= '0;
                    cidx_q     <= '0;
                    cph_q      <= (cmax_q == 5'd0) ? 3'd3 : 3'd0;
                    ph_q       <= 8'd1;
                  end
                  3'd0: cph_q <= 3'd1;
                  3'd1: begin
                    automatic logic [4:0] cni_w = (rm_rdata[29:26] == 0) ? 5'd1 : {1'b0, rm_rdata[29:26]};
                    cn_i_q     <= cni_w;
                    ccat_ovf_q <= (rm_rdata[31:30] != 2'b01) || ((cn_q + cni_w) > 5'd16);
                    cph_q      <= 3'd2;
                  end
                  3'd2: begin
                    if (ccat_ovf_q) begin
                      fl_code_q <= APU_SH_FAULT_CONST;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else begin
                      ccat_k_q <= '0;
                      begin st_q <= S_CCAT; st_io_q <= S_CCAT; end
                    end
                  end
                  3'd3: cph_q <= 3'd4;
                  default: begin
                    wgs_ov_q  <= (opc_q == 16'd51) && de_has_bi_k &&
                                 (de_rdata[23:16] == 8'(APU_SH_BI_WGSIZE)) &&
                                 (cn_q == 5'd3);
                    wgs_xy_q  <= wg_xy_prod_w;
                    wgs_ovf_q <= wg_xy_gt256_w || (wg_xy_prod_w > 18'd256);
                    begin st_q <= S_WGS0; st_io_q <= S_WGS0; end
                  end
                endcase
              end
              default: begin
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
            endcase
          end
          // ---- variable ----------------------------------------------
          S_VRB: begin
            unique case (ph_q)
              0: begin vfl_q <= '0; voff_q <= '0; ph_q <= 1; end
              1: begin
                if (ty_kind_k != APU_SH_TK_PTR) begin
                  fl_code_q <= APU_SH_FAULT_TYPE; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  elem_q <= ty_elem; begin st_q <= S_VRB2; st_io_q <= S_VRB2; end
                end
              end
              2: begin
                unique case (ops_q[2][3:0])
                  APU_SH_SC_WORKGROUP: begin
                    voff_q <= slab_q;
                    slab_q <= slab_q +
                              16'((32'(ty_size) + 15) & 32'hFFFF_FFF0);
                    if (vrb_has_bi_q &&
                        (em_q != APU_SH_EM_GLCOMPUTE ||
                         !(vrb_bi >= 7'd24 && vrb_bi <= 7'd29))) begin
                      // builtins are interface-only under graphics;
                      // compute accepts only its own 24..29 set
                      fl_code_q <= APU_SH_FAULT_VAR; fail_q <= 1'b1;
                      begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end
                  end
                  APU_SH_SC_FUNCTION, APU_SH_SC_PRIVATE: begin
                    voff_q <= scratch_q;
                    scratch_q <= scratch_q +
                                 16'((32'(ty_size) + 15) &
                                     32'hFFFF_FFF0);
                    if (vrb_has_bi_q &&
                        (em_q != APU_SH_EM_GLCOMPUTE ||
                         !(vrb_bi >= 7'd24 && vrb_bi <= 7'd29))) begin
                      fl_code_q <= APU_SH_FAULT_VAR; fail_q <= 1'b1;
                      begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end
                  end
                  APU_SH_SC_UNIFORMCONST: begin
                    // §12.3 C/5b: image/sampler/sampled-image pointee
                    // only — the variable is a descriptor slot, not
                    // scratch storage (ty_rdata = the elem type row).
                    // An ARRAY/RARRAY pointee is a descriptor array:
                    // its base element kind is verified one phase later
                    // at ph_q=4 once that element's type row is read.
                    if (ty_kind_k != APU_SH_TK_IMG &&
                        ty_kind_k != APU_SH_TK_SAMP &&
                        ty_kind_k != APU_SH_TK_SIMG &&
                        ty_kind_k != APU_SH_TK_ARRAY &&
                        ty_kind_k != APU_SH_TK_RARRAY) begin
                      fl_code_q <= APU_SH_FAULT_STORAGE;
                      fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end else if (vrb_has_bi_q &&
                                 (em_q != APU_SH_EM_GLCOMPUTE ||
                                  !(vrb_bi >= 7'd24 &&
                                    vrb_bi <= 7'd29))) begin
                      fl_code_q <= APU_SH_FAULT_VAR; fail_q <= 1'b1;
                      begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end
                    voff_q <= '0;
                  end
                  APU_SH_SC_INPUT, APU_SH_SC_OUTPUT: begin
                    if (em_q == APU_SH_EM_GLCOMPUTE) begin
                      // compute: builtin decors are checked at S_DRC;
                      // interface vars stay voff 0
                      voff_q <= '0;
                      if (vrb_has_bi_q &&
                          !(vrb_bi >= 7'd24 && vrb_bi <= 7'd29)) begin
                        fl_code_q <= APU_SH_FAULT_VAR;
                        fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                      end
                    end else begin
                      // graphics interface variable — aperture record
                      // layout (see the APU_SH_*_STRIDE records);
                      // vfl_q gets {2'b0, DROP, REC}
                      unique case ({em_q == APU_SH_EM_FRAGMENT,
                                   ops_q[2][3:0]})
                        // Vertex/TCS/TES/GS Input
                        {1'b0, APU_SH_SC_INPUT}: begin
                          if (vrb_has_bi_q) begin
                            if (!vrb_vin_bi_ok_q) begin
                              fl_code_q <= APU_SH_FAULT_VAR;
                              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                            end
                          end else if (vrb_loc_bad_q) begin
                            fl_code_q <= APU_SH_FAULT_VAR;
                            fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                          end else begin
                            voff_q <= 16'(vrb_loc << 4);
                            vfl_q  <= APU_SH_VF_REC;
                            in_mask_q[vrb_loc[2:0]] <= 1'b1;
                          end
                        end
                        // Vertex/TCS/TES/GS Output: Position/Layer/ViewportIndex/TessLevel
                        {1'b0, APU_SH_SC_OUTPUT}: begin
                          if (vrb_has_bi_q) begin
                            unique case (vrb_bi)
                              7'(APU_SH_BI_POSITION),
                              7'(APU_SH_BI_LAYER),
                              7'(APU_SH_BI_VIEWPORTINDEX),
                              7'(APU_SH_BI_TESSLEVELOUTER),
                              7'(APU_SH_BI_TESSLEVELINNER): vfl_q <= APU_SH_VF_REC;
                              7'(APU_SH_BI_POINTSIZE): begin
                                voff_q <= 16'(APU_SH_VARY_PTSZ);
                                vfl_q  <= APU_SH_VF_REC;
                              end
                              7'(APU_SH_BI_CLIPDIST),
                              7'(APU_SH_BI_CULLDIST): vfl_q <= APU_SH_VF_DROP;
                              default: begin
                                fl_code_q <= APU_SH_FAULT_VAR;
                                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                              end
                            endcase
                          end else if (de_has_loc_k) begin
                            if (vrb_loc > 7) begin
                              fl_code_q <= APU_SH_FAULT_VAR;
                              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                            end else begin
                              voff_q <= 16'((vrb_loc + 1) << 4);
                              vfl_q  <= APU_SH_VF_REC;
                              out_mask_q[vrb_loc[2:0]] <= 1'b1;
                            end
                          end else if (vrb_pvx) begin
                            vfl_q <= APU_SH_VF_REC;
                            // lgpt: this is the gl_PerVertex OUTPUT block —
                            // remember its variable id so a later
                            // OpAccessChain into it can be matched against
                            // the PointSize member ordinal.
                            ptsz_base_q  <= ops_q[1][9:0];
                            ptsz_base_v_q <= 1'b1;
                          end else begin
                            fl_code_q <= APU_SH_FAULT_VAR;
                            fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                          end
                        end
                        // Fragment Input: FragCoord -> slot 0; FrontFacing/Helper/
                        // Layer/ViewportIndex/PrimitiveId/Sample* keep f_bi;
                        // BaryCoord/BaryCoordNP -> the +144/+156 payload
                        {1'b1, APU_SH_SC_INPUT}: begin
                          if (vrb_has_bi_q) begin
                            unique case (vrb_bi)
                              7'(APU_SH_BI_FRAGCOORD): begin
                                vfl_q <= APU_SH_VF_REC; fs_coord_q <= 1'b1;
                              end
                              7'(APU_SH_BI_BARYCOORD): begin
                                voff_q <= 16'(APU_SH_FSIN_BARY);
                                vfl_q  <= APU_SH_VF_REC; fs_bary_q <= 1'b1;
                              end
                              7'(APU_SH_BI_BARYCOORDNP): begin
                                voff_q <= 16'(APU_SH_FSIN_BARYNP);
                                vfl_q  <= APU_SH_VF_REC; fs_bary_q <= 1'b1;
                              end
                              7'(APU_SH_BI_POINTCOORD): begin
                                voff_q <= 16'(APU_SH_FSIN_POINTCOORD);
                                vfl_q  <= APU_SH_VF_REC; fs_pcoord_q <= 1'b1;
                              end
                              7'(APU_SH_BI_FRONTFACING),
                              7'(APU_SH_BI_HELPER),
                              7'(APU_SH_BI_PRIMITIVEID),
                              7'(APU_SH_BI_LAYER),
                              7'(APU_SH_BI_VIEWPORTINDEX),
                              7'(APU_SH_BI_SAMPLEID),
                              7'(APU_SH_BI_SAMPLEPOS),
                              7'(APU_SH_BI_SAMPLEMASK),
                              7'(APU_SH_BI_VIEWINDEX): ;
                              default: begin
                                fl_code_q <= APU_SH_FAULT_VAR;
                                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                              end
                            endcase
                          end else if (vrb_loc_bad_q) begin
                            fl_code_q <= APU_SH_FAULT_VAR;
                            fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                          end else begin
                            voff_q <= 16'((vrb_loc + 1) << 4);
                            vfl_q  <= APU_SH_VF_REC;
                            in_mask_q[vrb_loc[2:0]] <= 1'b1;
                          end
                        end
                        // Fragment Output: Location l -> 16*l; FragDepth -> slot 8 w0;
                        // SampleMask -> slot 8 w2
                        default: begin
                          if (vrb_has_bi_q) begin
                            if (vrb_bi == APU_SH_BI_FRAGDEPTH) begin
                              voff_q <= 16'(APU_SH_FSOUT_BI * 16);
                              vfl_q  <= APU_SH_VF_REC;
                              fs_fdepth_q <= 1'b1;
                            end else if (vrb_bi == APU_SH_BI_SAMPLEMASK) begin
                              voff_q <= 16'(APU_SH_FSOUT_BI * 16 + 8);
                              vfl_q  <= APU_SH_VF_REC;
                              fs_late_q   <= 1'b1;
                            end else begin
                              fl_code_q <= APU_SH_FAULT_VAR;
                              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                            end
                          end else if (vrb_loc_bad_q) begin
                            fl_code_q <= APU_SH_FAULT_VAR;
                            fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                          end else begin
                            voff_q <= 16'(vrb_loc << 4);
                            vfl_q  <= APU_SH_VF_REC;
                            out_mask_q[vrb_loc[2:0]] <= 1'b1;
                          end
                        end
                      endcase
                    end
                  end
                  default: begin
                    voff_q <= '0;
                    if (vrb_has_bi_q &&
                        (em_q != APU_SH_EM_GLCOMPUTE ||
                         !(vrb_bi >= 7'd24 && vrb_bi <= 7'd29))) begin
                      fl_code_q <= APU_SH_FAULT_VAR; fail_q <= 1'b1;
                      begin st_q <= S_DONE; st_io_q <= S_DONE; end
                    end
                  end
                endcase
                // OpVariable initializer: accepted only when the
                // const row is all-zero — a zero init is a no-op on
                // pre-zeroed storage.  Valid SPIR-V always uses a
                // constant instruction here; an unwritten/stale row
                // only matters for ill-formed modules.
                if (wc_q == 5 && |co_rdata) begin
                  fl_code_q <= APU_SH_FAULT_VAR; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end
                // descriptor array: detour through ph_q=4 to verify the
                // element kind before the ph_q=3 variable write
                ph_q <= (ops_q[2][3:0] == APU_SH_SC_UNIFORMCONST &&
                         (ty_kind_k == APU_SH_TK_ARRAY ||
                          ty_kind_k == APU_SH_TK_RARRAY))
                        ? 8'd4 : 8'd3;
              end
              4: begin
                // §12.3 descriptor array element row (ty_rdata): the
                // base kind must be image/sampler/sampled-image — a
                // nested or non-image element faults truthfully
                if (ty_kind_k != APU_SH_TK_IMG &&
                    ty_kind_k != APU_SH_TK_SAMP &&
                    ty_kind_k != APU_SH_TK_SIMG) begin
                  fl_code_q <= APU_SH_FAULT_STORAGE;
                  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
                end else begin
                  ph_q <= 3;
                end
              end
              default: begin
                n_regs_q <= n_regs_q + 1;
                n_init_q <= n_init_q + 1;
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
            endcase
          end
          // ---- result-id register allocation --------------------------
          // one extra state so the result type row is in hand: matrix
          // results reserve one regmap slot per column, struct results
          // ceil(size/16) rows (G3a-i generalized the row count to
          // cover call/parameter struct values)
          S_VRB2: begin
            vrb_has_bi_q  <= de_has_bi_k;
            vrb_loc_bad_q <= !de_has_loc_k || (de_loc_k > 32'd7);
            unique case (de_rda[de_rdt_k_q][22:16])
              7'(APU_SH_BI_VERTEXINDEX),
              7'(APU_SH_BI_INSTANCEINDEX),
              7'(APU_SH_BI_PRIMITIVEID),
              7'(APU_SH_BI_INVOCATIONID),
              7'(APU_SH_BI_PATCHVERTICES),
              7'(APU_SH_BI_TESSCOORD),
              7'(APU_SH_BI_TESSLEVELOUTER),
              7'(APU_SH_BI_TESSLEVELINNER),
              7'(APU_SH_BI_POSITION),
              7'(APU_SH_BI_POINTSIZE),
              7'(APU_SH_BI_CLIPDIST),
              7'(APU_SH_BI_CULLDIST),
              7'(APU_SH_BI_LAYER),
              7'(APU_SH_BI_VIEWPORTINDEX),
              7'(APU_SH_BI_BASEVERTEX),
              7'(APU_SH_BI_BASEINSTANCE),
              7'(APU_SH_BI_DRAWINDEX),
              7'(APU_SH_BI_VIEWINDEX): vrb_vin_bi_ok_q <= 1'b1;
              default:                 vrb_vin_bi_ok_q <= 1'b0;
            endcase
            ph_q <= 8'd2;
            begin st_q <= S_VRB; st_io_q <= S_VRB; end
          end

          S_M16_WG: begin
            if (d_ops_ovf_q) begin
              fl_code_q <= APU_SH_FAULT_LOCALSIZE;
              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
            end else begin
              lx_q <= ops_q[2][8:0]; ly_q <= ops_q[3][8:0];
              lz_q <= ops_q[4][8:0];
              at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
            end
          end

          S_TYC_K: begin
            if (ty_k_none_q) begin
              fl_code_q <= APU_SH_FAULT_FWDREF;
              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
            end else begin
              ph_q <= 8'd2;
              begin st_q <= S_TYC; st_io_q <= S_TYC; end
            end
          end

          S_WGS0: begin
            wgs_bad_final_q <= wgs_ov_q && (wgs_ovf_q || (wgs_xyz_q_w > 18'd256));
            begin st_q <= S_WGS; st_io_q <= S_WGS; end
          end

          S_WGS: begin
            if (wgs_bad_final_q) begin
              fl_code_q <= APU_SH_FAULT_LOCALSIZE;
              fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
            end else begin
              if (wgs_ov_q) begin
                lx_q <= crow_w_q[0][8:0];
                ly_q <= crow_w_q[1][8:0];
                lz_q <= crow_w_q[2][8:0];
              end
              at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
            end
          end

          S_CCAT: begin
            cn_q <= cn_q + 5'd1;
            if (ccat_k_q + 5'd1 >= cn_i_q) begin
              if (cidx_q + 5'd1 >= cmax_q) begin
                cph_q <= 3'd3;
              end else begin
                cidx_q <= cidx_q + 5'd1;
                cph_q  <= 3'd0;
              end
              begin st_q <= S_CON; st_io_q <= S_CON; end
            end else begin
              ccat_k_q <= ccat_k_q + 5'd1;
            end
          end

          S_RES: begin
            if (ph_q == 0) begin
              ph_q <= 8'd1;
            end else begin
              res_rows_q    <= res_rows_w;
              res_void_q    <= (opc_q == 16'd57) && (ty_kind_k == APU_SH_TK_VOID);
              res_bad_agg_q <= !is_par_q && !opc_agg_w &&
                               (ty_kind_k == APU_SH_TK_STRUCT || ty_kind_k == APU_SH_TK_ARRAY);
              res_ovf_q     <= ((n_regs_q + res_rows_w) > 16'(ShaderRegs));
              begin st_q <= S_RES_GO; st_io_q <= S_RES_GO; end
            end
          end

          S_RES_GO: begin
            unique casez ({res_void_q, res_bad_agg_q, res_ovf_q})
              3'b1zz: begin
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
              3'b01z: begin
                fl_code_q <= APU_SH_FAULT_TYPE;
                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              3'b001: begin
                fl_code_q <= is_par_q ? APU_SH_FAULT_FUNC : APU_SH_FAULT_REGS;
                fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end
              end
              default: begin
                dw_rm_q    <= 1'b1;
                dw_rm_id_q <= ops_q[1][9:0];
                dw_rm_w_q  <= {2'b00, 4'h0, ops_q[0][9:0], n_regs_q};
                if (is_par_q) begin
                  dw_pt_q    <= 1'b1;
                  dw_pt_id_q <= fn_pb_q + PTW'(fn_par_q);
                  dw_pt_w_q  <= {res_rows_q[3:0], $clog2(ShaderRegs)'(n_regs_q)};
                  fn_par_q   <= fn_par_q + 5'd1;
                  is_par_q   <= 1'b0;
                end
                n_regs_q <= n_regs_q + res_rows_q;
                if (opc_q == 16'd245) begin
                  dw_ph_q    <= 1'b1;
                  dw_ph_id_q <= ops_q[1][9:0];
                  dw_ph_w_q  <= phi_pack_w;
                end
                at_q <= at_q + wc_q; begin st_q <= S_IW; st_io_q <= S_IW; end
              end
            endcase
          end

          S_PTS: begin
            if (ph_q == 0) begin
              ph_q <= 1;
            end else begin
              if (co_rdata[31:0] == 32'(ptsz_midx_q) && ptsz_np_q < 4'(PTSN)) begin
                ptsz_ptr_q[ptsz_np_q] <= ptsi_res_q;
                ptsz_np_q <= ptsz_np_q + 1;
              end
              ph_q <= '0; begin st_q <= S_RES; st_io_q <= S_RES; end
            end
          end

          S_BRP: begin
            dw_br_q     <= 1'b1;
            dw_br_idx_q <= br_n_q[6:0];
            dw_br_at_q  <= at_q;
            unique case (opc_q)
              16'd246: dw_br_tg_q <= ops_q[1][9:0];
              16'd250: dw_br_tg_q <= ops_q[2][9:0];
              default: dw_br_tg_q <= ops_q[3 + {br_k_q[3:0], 1'b0}][9:0];
            endcase
            br_n_q      <= br_n_q + 8'd1;
            if (br_k_q + 5'd1 >= br_kn_q) begin
              if (br_adv_at_q) at_q <= at_q + wc_q;
              begin st_q <= br_ret_q; st_io_q <= br_ret_q; end
            end else begin
              br_k_q <= br_k_q + 5'd1;
            end
          end

          S_MDF0: begin
            unique casez ({mdf_bad0_q, mdf_bad1_q, mdf_bad2_q})
              3'b1zz: begin fl_code_q <= APU_SH_FAULT_FWDREF; fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
              3'b01z: begin fl_code_q <= APU_SH_FAULT_WORDS;  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
              3'b001: begin fl_code_q <= APU_SH_FAULT_DECOR;  fail_q <= 1'b1; begin st_q <= S_DONE; st_io_q <= S_DONE; end end
              default: begin st_q <= S_MDF; st_io_q <= S_MDF; end
            endcase
          end

          S_MDF: begin
            if (moff_end_q > sz_q) sz_q <= moff_end_q;
            ph_q <= ph_q + 8'd1;
            begin st_q <= S_TYC; st_io_q <= S_TYC; end
          end

          S_BRC: begin
            brc_is_br_q <= (ph_q < 8'(br_n_q));
            brc_at_q    <= (ph_q < 8'(br_n_q)) ? brc_br_at_q : brc_cl_at_q;
            brc_br_at_q <= br_at_q[7'(ph_q + 8'd1)];
            brc_cl_at_q <= cl_at_q[brc_cl_idx_q];
            fl_opc_q    <= brc_is_br_q ? 16'd249 : 16'd57;
            fl_word_q   <= brc_at_q;
            if ((ph_q + 8'd1) >= 8'(br_n_q))
              brc_cl_idx_q <= brc_cl_idx_q + 7'd1;
            if (ph_q != 0 &&
                ((brc_is_br_q && !bk_rdata[15]) ||
                 (!brc_is_br_q && fu_rdata[15:0] == 16'h0))) begin
              fl_code_q <= brc_is_br_q ? APU_SH_FAULT_BRANCH : APU_SH_FAULT_FUNC;
              fail_q    <= 1'b1;
              begin st_q <= S_DONE; st_io_q <= S_DONE; end
            end else if (ph_q == 8'(br_n_q) + 8'(cl_n_q)) begin
              begin st_q <= S_ENT; st_io_q <= S_ENT; end
            end else begin
              ph_q <= ph_q + 1;
            end
          end
          S_ENT: begin st_q <= S_DONE; st_io_q <= S_DONE; end
          S_DONE: begin
            busy_q <= 1'b0;
            done_o <= 1'b1;
            if (!fail_q) live_q[slot_q] <= 1'b1;
            done_pl_o.ok <= !fail_q;
            done_pl_o.fault.code <= fl_code_q;
            done_pl_o.fault.opcode <= fl_opc_q;
            done_pl_o.fault.word <= fl_word_q;
            done_pl_o.entry.entry_off <= entry_off_q;
            done_pl_o.entry.lx <= ent_lx;
            done_pl_o.entry.ly <= ent_ly;
            done_pl_o.entry.lz <= ent_lz;
            done_pl_o.entry.scratch <= scratch_q;
            done_pl_o.entry.slab <= slab_q;
            done_pl_o.entry.em <= em_q;
            done_pl_o.entry.in_mask <= in_mask_q;
            done_pl_o.entry.out_mask <= out_mask_q;
            done_pl_o.entry.fs_late <= fs_late_q;
            done_pl_o.entry.fs_fdepth <= fs_fdepth_q;
            done_pl_o.entry.fs_ordered <= il_q == IlDone;
            // A declaration is enough to retain slot zero, even if unused.
            done_pl_o.entry.fs_skip_coord <= !fail_q && em_q == APU_SH_EM_FRAGMENT && !fs_coord_q;
            done_pl_o.entry.fs_bary <= fs_bary_q;
            // largePoints PointCoord: the FS declared the PointCoord
            // builtin — the rasterizer emits the {s,t} vec2 at FS-in
            // record +168 for point-primitive fragments.
            done_pl_o.entry.fs_pcoord <= fs_pcoord_q;
            // TP5: reuse-unsafe iff an unconditional side-effect opcode
            // was seen, or both an OpStore and an SBUF variable exist
            done_pl_o.entry.vs_sidefx <=
                vs_sidefx_q | (vs_store_q & vs_sbuf_q);
            // lgpt largePoints: the VS wrote gl_PointSize through a
            // gl_PerVertex OUTPUT access chain — slot 9 of its out record
            // is fresh, so the rasterizer may honour pointSize>1.
            done_pl_o.entry.vs_ptsz <= vs_ptsz_q;
            done_pl_o.n_regs <= n_regs_q;
            done_pl_o.n_vars <= n_init_q;
            begin st_q <= S_IDLE; st_io_q <= S_IDLE; end
          end
          default: begin st_q <= S_IDLE; st_io_q <= S_IDLE; end
        endcase
      end
    end

    logic unused_tm;
    assign unused_tm = testmode_i | (|live_q) | (|w0_q) |
                       (|mb_rdata) | (|in_rdata) | (|va_rdata) |
                       (|fu_rdata) | (|pt_rdata) |
                       (|ty_storage);
  end
endmodule

// Fixture wrapper for the *_SYNTH=1 screens: identical port list so
// read_slang can sweep -GEnable.
module g6lc_apu_shmod_fixture
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable        = 1'b0,
  parameter int unsigned ShaderSlots   = 8,
  parameter int unsigned ShaderIds     = 1024,
  parameter int unsigned ShaderRegs    = 1024,
  parameter int unsigned ShaderWords   = 8192,
  parameter int unsigned ShaderMembers = 256,
  parameter int unsigned ShaderInit    = 256,
  // G3a-i: function table bound (OpFunction bodies beyond the entry)
  // and the param-index table bound per function
  parameter int unsigned MaxFuncs      = 16,
  parameter int unsigned MaxParams     = 8
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         testmode_i,
  input  logic         wr_en_i,
  input  logic [2:0]   wr_slot_i,
  input  logic [15:0]  wr_addr_i,
  input  logic [31:0]  wr_data_i,
  input  logic         commit_i,
  input  apu_sh_commit_t commit_pl_i,
  output logic         busy_o,
  output logic         done_o,
  output apu_sh_cpl_t  done_pl_o,
  input  logic         retire_i,
  input  logic [2:0]   retire_slot_i,
  input  logic [2:0]   rd_slot_i,
  input  logic [15:0]  prog_addr_i,
  // TP3a-3f: dedicated lookahead word address for port 1.  During la_ok it
  // is prog_addr_i+1 (the execute pair's word B); during the W_LD0/W_LD1
  // operand-load window it is the front-end lookahead address so port 1
  // streams N+1 at 1 word/cycle while port 0 streams N's operands.
  input  logic [15:0]  prog_addr2_i,
  output logic [31:0]  prog_data_o,
  // TP3a-3e: second program word at prog_addr2_i, read-only.  Feeds the
  // shwave lookahead's operand-word capture (la_full_w).
  output logic [31:0]  prog_data2_o,
  input  logic [9:0]   type_id_i,
  output logic [95:0]  type_data_o,
  input  logic [9:0]   const_id_i,
  output logic [511:0] const_data_o,
  input  logic [9:0]   memb_id_i,
  output logic [63:0]  memb_data_o,
  input  logic [9:0]   decor_id_i,
  output logic [63:0]  decor_data_o,
  input  logic [9:0]   var_id_i,
  output logic [63:0]  var_data_o,
  input  logic [9:0]   rm_id_i,
  output logic [31:0]  rm_data_o,
  input  logic [9:0]   init_id_i,
  output logic [79:0]  init_data_o,
  input  logic [9:0]   blk_id_i,
  output logic [31:0]  blk_data_o,
  input  logic [9:0]   phi_id_i,
  output logic [159:0] phi_data_o,
  // G3a-i: func row {npar[31:28], pbase[27:16], off[15:0]} keyed by
  // function id; param row {rows[11:8], rf[7:0]} keyed by the
  // function's param base + ordinal
  input  logic [9:0]   func_id_i,
  output logic [31:0]  func_data_o,
  input  logic [9:0]   parm_id_i,
  output logic [15:0]  parm_data_o,
  output logic [127:0] entry_data_o
);
  g6lc_apu_shmod #(.Enable(Enable), .ShaderSlots(ShaderSlots),
                   .ShaderIds(ShaderIds), .ShaderRegs(ShaderRegs),
                   .ShaderWords(ShaderWords),
                   .ShaderMembers(ShaderMembers),
                   .ShaderInit(ShaderInit)) i_dut (
    .spec_n_i('0), .spec_id_i('0), .spec_val_i('0),
    .spec_val_hi_i('0),
    .*);
endmodule
