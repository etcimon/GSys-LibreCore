// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Modified by: Etienne Cimon (parameterized SIMT indexing and whole-workgroup admission).
// Timing: constant lane stride; full-width entry capacity compare replaces wave-count saturation. No added stage, RAM or reset domain.
//
// ShaderCore wave engine (g6lc_apu_shwave) — §7a/§7c of
// architecture/uncore/apu-vulkan-engine.md.  Executes the committed
// SPIR-V subset of a module over ShaderLanes × ShaderVec SIMT lanes,
// one wave at a time and one instruction at a time (fetch → decode →
// operand read → execute → writeback; no overlap, no bypass).
// Register file, scratch and Workgroup slab are tc_sram; storage
// buffers live behind one 64-bit word memory port with
// robustBufferAccess semantics (out-of-range load → 0, store →
// dropped, counted in done_pl_o.robust).
//
// §7c: per-wave control state (pc, lane mask, prev_blk, pending
// targets) and a CfDepth reconvergence stack implement structured
// control flow under the pending-lane rule; a per-workgroup scheduler
// runs the waves round-robin at instruction granularity so
// OpControlBarrier is a rendezvous (finished waves count arrived).
// OpPhi reads a per-phi {parent,value} table written by shmod.
// Matrix ops are lane micro-sequences over the OpDot fold; the §8
// cooperative-matrix MAC tile (g6lc_apu_mathelper) is instantiated below
// under MatHelperEn but stays dormant until a cooperative path drives it.
//
// FP32 arithmetic uses the proven IEEE units: fpnew_fma ×32
// (lane × component), fpnew_divsqrt_multi ×8 iterated per component,
// fpnew_cast_multi ×8, fpnew_noncomp ×8.  Integer ops are plain logic
// with a shared restoring divider per lane.  Every unit/memory wait
// is bounded by WaitBound and ShaderBudget caps instructions per
// wave; both end the dispatch with a fault instead of hanging.
//
// Pointer values travel as vec4 rows: comp0 = byte offset inside the
// storage space, comp1 = tag {flags[3:0], binding[7:0], set[7:0],
// builtin[7:0], storage[3:0]}, comps 2-3 = 0.  Enable=0 ties every
// output off with no datapath.
//
// Determinant/MatrixInverse run a stored-program micro-sequence read
// from DM_PROG in include/g6lc_apu_dmprog.svh — a generated file
// (tools/shader/gen_dmprog.py; `gen_dmprog.py --check` is the
// run-apu-regress.sh `dmprog` freshness suite).
//
// SP1 decoded-row cache (RowCacheEntries): the decode walk between
// W_F1 and W_PRE re-derives, for a given program counter of a
// committed module, facts that never change until the module store
// does — the result-type shape, each operand's regmap tag/index/aux
// and const/reg id, and the result register row.  The first
// execution of an instruction walks the long path unchanged and
// stores those facts in a tc_sram row at W_RW1 (only when f_rowok
// proves every operand id lands inside the streamed words and
// nva <= 3); a later execution of the same {slot, pc} hits at W_F1,
// restores the decode state, and reads operand values while the
// operand words stream through W_LD0/W_LD1, then enters W_PRE.
// Rows are tagged {slot, pc[15:IDXW]} and flash-invalidated by
// rc_inval_i on any module-store mutation; RowCacheEntries=0
// elaborates no cache cells and keeps the long path bit-for-bit.
// Timing impact: W_F1 adds row-SRAM-out -> tag compare -> restore
// enables; operand reads are flop -> SRAM address (no SRAM-to-SRAM
// path).  Review checklist: tc_sram arrays only (<=128-bit banks),
// valid bits in flops, RowCacheEntries=0 elaborates no cells, no
// latches, execution from W_PRE onward untouched.
//
// SP2 sequencing merges: W_NEXT absorbs the scheduler pick (the
// usual W_NEXT -> W_SCHED cycle is gone), a skipped load/store word
// advances the (lane,comp) cursor straight from W_LS0 instead of
// detouring through W_LSA, and a non-atomic scratch/slab word
// issues its SRAM access on the sb_*/sc_* ports in the W_LS0 decode
// cycle itself — the comb block drives them from ls_o32_w/ls_tg_w
// while W_SSB1 still captures bounds and data one cycle later.
// W_SSB/W_LSA stay for the atomic and residual paths; no enum,
// state-number or wait-set change.
// Timing impact: the W_LS0 issue puts va_q operand mux -> 32-bit
// add (ls_o32_w) -> SRAM address/bounds compare -> SRAM write
// enable in one cycle; with SCW and LAN powers of two the scratch
// address is a concatenation, so the address path is one adder
// deep, while the write-enable path adds one comparator — flagged
// for the timing program rather than pipelined now.  Review
// checklist: tc_sram ports only, ls_fast_w is the exact W_LS0
// priority chain (sequential and combinational views cannot
// disagree), W_SSB1/W_LSC/W_LS1/W_LS2/atomics/aggregate walk/row
// cache untouched, no latches.
//
// SP3 lane-parallel scratch: the single flat Function/Private
// scratch SRAM (MaxWaves*LAN*SCW words, addressed
// (wave*LAN+lane)*SCW+word) becomes LAN banks of MaxWaves*SCW
// words — bank l owns lane l at in-bank address wave*SCW+word, same
// total bits.  W_SC0's clear now writes word ls_comp_q of every
// bank in one cycle (the per-lane serial sweep is gone).  A plain
// load/store word whose active lanes all carry the same
// Function/Private tag takes the vector pass: W_LS0 issues every
// active lane's access on its own bank in one cycle (ls_o32_l/
// ls_wd_l per lane, bounds per lane), latches the offsets in
// ls_offv_q, and W_SSB1 captures all lanes' data/robust accounting
// in one cycle.  Every other access — atomics, aggregates,
// matrices, workgroup slab, non-uniform tags, dropped/record/
// descriptor paths — keeps the serial sc_* view, which the port
// block maps onto bank ls_lane_q unchanged.
// Timing impact: W_LS0's vector arm replicates the SP2 decode
// eight times — eight 32-bit adds (ls_o32_l) and eight bounds
// compares (ls_inb_l), each feeding only its own bank's address
// and write-enable, so the cone depth is the SP2 depth, not
// 8x; the tag-uniformity AND tree (ls_tgu_w) and the lane-0
// ls_vec_w condition feed the next-state select.  Area: eight
// tc_sram instances of MaxWaves*SCW words replace one of
// MaxWaves*LAN*SCW — identical total bits, one-eighth the depth
// per bank, which moves scratch toward the SRAM macro's efficient
// envelope.  Review checklist: banks via tc_sram only, serial
// port view preserved bit-for-bit for every non-vector user,
// ls_vec_w is a pure function of stable per-instruction state so
// a word cannot be half vector/half serial, inactive lanes issue
// nothing and count nothing, W_SSB1 is the only ls_vec_q reader,
// no latches, no enum change.
//
// SP4 beat pairing: on the device-memory path (W_LSC -> W_LS1 ->
// W_LS2), a plain-mode word that is the low half of an 8-byte beat
// and has a next component in the same lane issues ONE 64-bit
// request carrying both words — the port already moves beats, and
// the serial path's second word was either a second half-beat
// write or a guaranteed beat-reuse hit.  ls_pair_w requires plain
// mode (no aggregate/matrix/strided/atomic), a record/Uniform/SBUF
// tag, valid binding, beat alignment, a next component, and the
// +8-byte bound that proves the pair's second word in bounds;
// ls_pair_q is registered in W_LSC and read only by the W_LS1 port
// drive (full-beat wdata/strobe) and W_LS2 (both wb halves, double
// robust count on error, advance by two components with ls_adv's
// own lane/instruction tail spelled out).
// Timing impact: W_LS1's write-data mux gains one more 32-bit
// select (ls_wd_p = the comp+1 store word); W_LS2 writes two wb_q
// words in one cycle; no new path into the port address — the
// beat base is the same ls_addr_q the serial first word used.
// Review checklist: pairing is a pure function of per-access
// state (tag/base/bound/descriptor key cannot differ between two
// components of one plain access), mem_we_o/mem_re_o conditions
// unchanged, W_LS1's masked-store skip and W_LSC's bounds/reuse
// exits clear ls_pair_q, atomics/aggregates/matrices/images/
// scratch untouched, no enum change, no latches.
//
// SP5 classify-time issue: the device-memory request used to be
// presented to the port only in W_LS1, one full state after W_LSC
// had already resolved binding, bounds, beat-reuse and pairing.
// W_LSC's else-branch now drives mem_re_o/mem_we_o with the
// combinational access (ls_iss_w = the else-branch predicate
// restricted to non-atomics; lb_addr is the same sum W_LSC
// registers into ls_addr_q, ls_pair_w the same flag it registers
// into ls_pair_q), and a same-cycle mem_ready_i accept goes
// straight to W_LS2.  An unaccepted or masked request still
// lands in W_LS1, which re-issues the identical beat from the
// now-registered ls_addr_q/ls_pair_q — the port sees one
// continuous request either way, so the response count and the
// W_LS2 capture are unchanged.
// Timing impact: the port request-valid cone now includes the
// W_LSC else-branch predicate (already computed for next-state)
// and a 64-bit address mux (lb_addr vs ls_addr_q) one state
// earlier; W_LS1's cone is unchanged.  The beat payload muxes
// (wdata/wstrb half-select, pair select) gain a same-shaped
// combinational arm.  Area: five small comb muxes/wires, no new
// state, no new flops.
// Review checklist: ls_iss_w is literally the W_LSC else-branch
// condition (bounds pass, no beat-reuse hit) AND !ls_atom_q, so
// it cannot fire on the bounds/reuse exits or on atomics; the
// registered captures still happen every issue so W_LS1 re-issue
// and W_LS2 bookkeeping are bit-identical; masked stores keep
// req_o low (act/dead/record terms unchanged) and still detour
// W_LS1 -> W_LSA; descriptor/image/record returns share the same
// W_LSC funnel and are covered uniformly; the wait_q watchdog
// only ever sees fewer wait states; no enum change, no latches.

module g6lc_apu_shwave
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable        = 1'b0,
  parameter int unsigned ShaderLanes   = 8,
  parameter int unsigned ShaderVec     = 4,
  parameter int unsigned ShaderRegs    = 1024,
  // 32 waves x 8 lanes = 256 resident invocations — the Vulkan 1.4
  // required maxComputeWorkGroupInvocations (device_properties
  // validateLimits14); 16 waves silently dropped invocations 128..255.
  parameter int unsigned MaxWaves      = 32,
  parameter int unsigned ShaderIds     = 1024,
  parameter int unsigned ShaderSlots   = 8,
  parameter int unsigned ShaderWords   = 8192,
  parameter int unsigned ShaderInit    = 256,
  parameter int unsigned ShaderMembers = 256,
  // Function/Private scratch.  single_struct_array's un-inlined
  // mat3 compare temps declare 1360 bytes; 1024 dropped them.
  parameter int unsigned ScratchBytes  = 4096,
  parameter int unsigned SlabBytes     = 16384,
  // 16M instructions for the whole dispatch.  ubo.*compute is
  // 100x100 invocations of local size 1; 1M left the tail unwritten.
  parameter int unsigned ShaderBudget  = 32'h0100_0000,
  parameter int unsigned WaitBound     = 32'd4096,
  parameter int unsigned CfDepth       = 8,
  parameter int unsigned CallDepth     = 8,     // G3a-i call-stack bound
  parameter bit          MatHelperEn   = 1'b0,  // §8 cooperative-matrix MAC tile
  // W1.5 counters: where the dispatch spent its cycles.  0 = no cells.
  parameter bit          PerfCountersEn = 1'b0,
  // SP1 decoded-row cache: pcs of a committed module resolve their
  // operand regmap/const ids, result type and result row once; later
  // executions of the same pc restore them at W_F1 and stream operand
  // values during W_LD0/W_LD1.  0 = no cache cells, long decode only.
  parameter int unsigned RowCacheEntries = 1024,
  // TP3a-3d front-end cutover: when the lookahead shadow fully resolves
  // N+1 (row-cache hit, all operand values prefetched, complete word
  // capture, verified wave identity, no same-wave RAW), commit the *_l
  // shadow at W_F0 and skip W_F1/W_LD0/W_LD1, landing at W_PRE.  Verified
  // cycle-exact-correct on the full shwave suite (~1.3% cycle reduction).
  // 0 = observational only (serial front-end always).
  parameter bit          LaCutEn        = 1'b1,
  parameter bit          OrderedQuadsEn = 1'b0,
  // CS-4: quad-parallel decode-on-miss texture unit (g6lc_apu_tex_unit).
  // When set, supported BC / RGBA8_UNORM texel fetches bypass the
  // W_TXP/W_TXF*/W_TXT*/W_TXD SRAM+decode path and are served by the
  // tex_unit's own line cache + shared g6lc_apu_bc_dec. 0 = legacy.
  parameter bit          TexUnitEn      = 1'b0,
  // Wave-28 / Cut-2: cluster-shared texture unit.  When set together
  // with TexUnitEn, no local g6lc_apu_tex_unit is instantiated — the
  // W_TUQ/W_TUW/W_TUF0/W_TUF1 texture path drives the tu_* client port
  // bundle for a cluster arbiter + shared unit.  0 = local unit.
  parameter bit          ExtTexUnit     = 1'b0,
  // CS-5: wave-pipe IPC.  Fuses the W_WB->W_NEXT retire bubble into W_WB
  // (W_WB->W_F0 when the scheduler pick is known) and forwards the W_WB
  // single-write result into the la_fire lookahead operand window
  // (same-wave RAW bypass). 0 = legacy W_WB->W_NEXT->W_F0 + serial
  // same-wave front-end.
  parameter bit          WavePipeEn     = 1'b0
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         testmode_i,
  // SP1: pulse/level from the module-store owner — any staging write,
  // commit, retire or commit completion invalidates every cached row.
  input  logic         rc_inval_i,
  // dispatch (single-cycle strobe; only while !busy_o)
  input  logic         disp_i,
  input  apu_sh_dispatch_t disp_pl_i,
  input  apu_sh_desc_t desc_i,         // §12.3 F5 descriptor sideband
  // §23 D-PUSH: cmdexec-streamed push-descriptor operand writes + the
  // CB-begin clear; the wave engine keeps a CB-local store and
  // last-match consults it at W_DS0 ahead of the bound-set directory.
  input  apu_sh_pdsc_wr_t pdsc_wr_i,
  input  logic         pdsc_clr_i,
  input  logic [6:0]   push_n_i,       // valid push words (0..64)
  input  logic [2047:0] push_i,        // push-constant block (256 B)
  output logic         busy_o,
  output logic         done_o,
  output apu_sh_done_t done_pl_o,
  // Watchdog-fault drain: a returned completion may precede the last
  // accepted memory response; consumers that retire work must wait here.
  output logic         mem_drain_o,
  // shmod read ports (rd_slot_o selects the slot; 1-cycle latency)
  output logic [2:0]   rd_slot_o,
  output logic [15:0]  prog_addr_o,
  // TP3a-3f: dedicated lookahead word address for shmod port 1.  = la_addr
  // during the front-end operand-load window (W_LD0/W_LD1) so port 1
  // prefetches N+1 while port 0 streams N's operands; = la_addr+1 during
  // la_ok (the execute pair's word B).  Never consumed by the live path.
  output logic [15:0]  prog_addr2_o,
  input  logic [31:0]  prog_data_i,
  // TP3a-3e: second program word at prog_addr2_o (shmod port 1), used only
  // by the lookahead's operand capture; never consumed by the live
  // front-end.
  input  logic [31:0]  prog_data2_i,
  output logic [9:0]   type_id_o,
  input  logic [95:0]  type_data_i,
  output logic [9:0]   const_id_o,
  input  logic [511:0] const_data_i,
  output logic [9:0]   memb_id_o,
  input  logic [63:0]  memb_data_i,
  output logic [9:0]   rm_id_o,
  input  logic [31:0]  rm_data_i,
  output logic [9:0]   init_id_o,
  input  logic [79:0]  init_data_i,
  output logic [9:0]   blk_id_o,
  input  logic [31:0]  blk_data_i,
  output logic [9:0]   phi_id_o,
  input  logic [159:0] phi_data_i,
  // G3a-i: function table row per OpFunction id {nparams[31:28],
  // param-table base [27:16], OpFunction word offset [15:0]}; the
  // param table holds {4'h0, value-rows[11:8], rf row[7:0]} per param
  output logic [9:0]   func_id_o,
  input  logic [31:0]  func_data_i,
  output logic [9:0]   parm_id_o,
  input  logic [15:0]  parm_data_i,
  input  logic [127:0] entry_data_i,
  // guest memory word port (64-bit): request held until mem_ready_i,
  // exactly one mem_rvalid_i response per request (writes included,
  // after the write completes); mem_err_i returns zero data
  output logic         mem_re_o,
  output logic         mem_we_o,
  output logic [63:0]  mem_addr_o,
  output logic [63:0]  mem_wdata_o,
  output logic [7:0]   mem_wstrb_o,
  input  logic         mem_ready_i,
  input  logic         mem_rvalid_i,
  input  logic [63:0]  mem_rdata_i,
  input  logic         mem_err_i,
  // §12.3 3d-d: descriptor records carry a memory handle {gen,slot},
  // not an absolute base — on a record-cache miss the LSU resolves the
  // memory's CURRENT base through a direct-slot ObjTab read (vgtop's
  // 5th, lowest-priority requester).  A dead, generation-mismatched,
  // or unbacked memory resolves to the null record, so relocation and
  // memory free/reuse can never strand a record.
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  // CS-4 / Wave-28: g6lc_apu_tex_unit client bundle.  With ExtTexUnit=1
  // (and TexUnitEn) the W_TUQ/W_TUW/W_TUF0/W_TUF1 path drives these to a
  // cluster-shared unit + arbiter; with ExtTexUnit=0 they are unused and
  // the local i_tex_unit serves the request instead.
  output logic            tu_inval_o,
  output logic            tu_req_valid_o,
  output logic [3:0]      tu_lane_mask_o,
  output logic            tu_is_bc_o,
  output logic [3:0]      tu_bc_fmt_o,
  output logic [4:0]      tu_aniso_taps_o,
  output logic [3:0][63:0] tu_blk_addr_o,
  output logic [3:0][1:0]  tu_tx_o,
  output logic [3:0][1:0]  tu_ty_o,
  output logic            tu_fill_req_ready_o,
  output logic            tu_fill_rsp_valid_o,
  output logic [127:0]    tu_fill_rsp_data_o,
  input  logic            tu_req_ready_i,
  input  logic            tu_rsp_valid_i,
  input  logic [3:0][3:0][15:0] tu_rsp_rgba_i,
  input  logic            tu_rsp_is_fp16_i,
  input  logic            tu_fill_req_valid_i,
  input  logic [63:0]     tu_fill_addr_i,
  // PerfCountersEn: {rhit, tex, fpu, lsu, mem requests, instructions,
  // busy} cycle / event counts of the current or last dispatch
  output logic [7*32-1:0] perf_o
);
  if (!Enable) begin : gen_off
    assign perf_o = '0;
    assign busy_o = 1'b0;   assign done_o = 1'b0;
    assign done_pl_o = '0;  assign mem_drain_o = 1'b0;
    assign rd_slot_o = '0;  assign prog_addr_o = '0;  assign prog_addr2_o = '0;
    assign type_id_o = '0;  assign const_id_o = '0;
    assign memb_id_o = '0;  assign rm_id_o = '0;
    assign init_id_o = '0;  assign blk_id_o = '0;
    assign phi_id_o = '0;
    assign func_id_o = '0;  assign parm_id_o = '0;
    assign mem_re_o = 1'b0; assign mem_we_o = 1'b0;
    assign mem_addr_o = '0; assign mem_wdata_o = '0;
    assign mem_wstrb_o = '0;
    assign ot_req_valid_o = 1'b0; assign ot_req_o = '0;
    assign ot_cpl_ready_o = 1'b0;
    assign tu_inval_o = 1'b0; assign tu_req_valid_o = 1'b0;
    assign tu_lane_mask_o = '0; assign tu_is_bc_o = 1'b0;
    assign tu_bc_fmt_o = '0; assign tu_aniso_taps_o = '0;
    assign tu_blk_addr_o = '0; assign tu_tx_o = '0; assign tu_ty_o = '0;
    assign tu_fill_req_ready_o = 1'b0;
    assign tu_fill_rsp_valid_o = 1'b0; assign tu_fill_rsp_data_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | disp_i |
                    (|disp_pl_i) | (|desc_i) | (|push_n_i) |
                    (|push_i) | (|prog_data_i) | (|type_data_i) |
                    (|const_data_i) | (|memb_data_i) | (|rm_data_i) |
                    (|init_data_i) | (|blk_data_i) | (|phi_data_i) |
                    (|func_data_i) | (|parm_data_i) |
                    (|entry_data_i) | (|mem_rdata_i) | mem_ready_i |
                    mem_rvalid_i | mem_err_i | rc_inval_i |
                    ot_req_ready_i | ot_cpl_valid_i | (|ot_cpl_i) |
                    tu_req_ready_i | tu_rsp_valid_i | (|tu_rsp_rgba_i) |
                    tu_rsp_is_fp16_i | tu_fill_req_valid_i |
                    (|tu_fill_addr_i) | MatHelperEn;
  end else begin : gen_on
    localparam int unsigned LAN  = ShaderLanes;
    localparam int unsigned LANW = $clog2(LAN);
    localparam int unsigned ResidentInvocations = LAN * MaxWaves;
    localparam logic [7:0] SubgroupMask = 8'({LAN{1'b1}});
    localparam int unsigned VEC  = ShaderVec;
    localparam int unsigned RL   = (MaxWaves > 1) ? $clog2(MaxWaves) : 1;
    localparam int unsigned RI   = $clog2(ShaderRegs);
    localparam int unsigned SCW  = (ScratchBytes > 0) ? ScratchBytes / 4 : 1;
    // SP3: scratch is LAN per-lane banks of MaxWaves*SCW words each —
    // bank l holds lane l at in-bank address wave*SCW + word.
    localparam int unsigned SCBN = MaxWaves * SCW;
    localparam int unsigned SBA  = (SCBN > 1) ? $clog2(SCBN) : 1;
    localparam int unsigned SLW  = (SlabBytes > 0) ? SlabBytes / 4 : 1;
    localparam int unsigned SLWA = (SLW > 1) ? $clog2(SLW) : 1;
    localparam int unsigned OPB  = 32;          // operand words/instr
    localparam int unsigned CFD  = (CfDepth > 0) ? CfDepth : 1;

`ifndef SYNTHESIS
    initial begin
      assert (RowCacheEntries == 0 ||
              (RowCacheEntries <= 4096 &&
               (RowCacheEntries & (RowCacheEntries - 1)) == 0))
        else $fatal(1, "g6lc_apu_shwave: RowCacheEntries must be 0 or a power of two <= 4096");
    end
`endif

    typedef logic [LAN-1:0][VEC-1:0][31:0] vt_t;

    // ---- SRAMs -------------------------------------------------------------
    logic                  rf_req, rf_we;
    logic [RL+RI-1:0]      rf_addr;
    logic [LAN*VEC*32-1:0] rf_wdata, rf_rdata;
    logic [LAN*VEC*4-1:0]  rf_be;
    // TP3a-3c: RF port-1 operand-prefetch channel (NumPorts(2) bank macros;
    // port 0 carries the live rf_* access unchanged).  rf1_* is driven by the
    // lookahead operand prefetch; read data returns on rf1_rdata one cycle
    // after rf1_req (tc_sram registered rdata), tile-tracked by rf1_rdt_q.
    logic                  rf1_req, rf1_we;
    logic [RL+RI-1:0]      rf1_addr;
    logic [LAN*VEC*32-1:0] rf1_rdata;
    logic                  sc_req, sc_we;
    logic [SBA-1:0]        sc_addr;
    logic [31:0]           sc_wdata, sc_rdata;
    logic [3:0]            sc_be;
    // SP3: per-lane scratch banks — the serial sc_* view above maps
    // onto bank ls_lane_q; W_SC0 broadcasts and the W_LS0 vector arm
    // drive the banks directly.
    logic [LAN-1:0]        scb_req, scb_we;
    logic [SBA-1:0]        scb_addr [LAN];
    logic [31:0]           scb_wdata [LAN];
    logic [31:0]           scb_rdata [LAN];
    logic                  sb_req, sb_we;
    logic [SLWA-1:0]       sb_addr;
    logic [31:0]           sb_wdata, sb_rdata;
    logic [3:0]            sb_be;
    // active-lane mask of the selected wave (§7c): the wave scheduler
    // chooses wave_q; every per-lane loop gates on act_w.
    wire [LAN-1:0] act_w;

    // ---- SP1 decoded-row cache ---------------------------------------------
    // One row per committed-module pc holds every decode fact that is a
    // pure function of (slot, pc): result-type shape, per-operand regmap
    // results and ids, and the result register row.  va_q/ocst_q stay
    // value reads (RF/const ports) and are refetched every execution.
    localparam int unsigned RCIDXW = (RowCacheEntries > 1)
                                    ? $clog2(RowCacheEntries) : 0;
    localparam int unsigned RCIWA  = (RCIDXW > 0) ? RCIDXW : 1;
    typedef struct packed {
      logic [18-RCIDXW:0]  tag;      // {slot_q, pc[15:RCIDXW]}
      logic               has_rty;
      logic [3:0]         rkind;
      logic               rsign;     // type-row sign bit (narrow sext)
      logic [2:0]         rcomps;
      logic [2:0]         rcols;
      logic [9:0]         relem;
      logic [15:0]        rsz;
      logic [15:0]        rlw;
      logic [9:0]         rty_id;
      logic [2:0]         nva;       // 0..6 (TP3a-3g: was 0..3)
      logic [59:0]        vty;       // {s5..s0} x 10b
      logic [11:0]        otag;      // {s5..s0} x 2b
      logic [6*RI-1:0]    oidx;      // {s5..s0} x RI
      logic [23:0]        oaux;      // {s5..s0} x 4b
      logic [59:0]        oid;       // {s5..s0} x 10b
      logic [RI-1:0]      wreg;
    } rc_row_t;
    localparam int unsigned RCW = $bits(rc_row_t);
    // registered at W_F0 from the flop valid bits; the row data itself
    // arrives from the SRAM array with the same 1-cycle latency as
    // prog_data_i, so W_F1 sees {valid, tag, fields} together.
    logic                rc_vq;
    logic                fast_q;    // this instruction took a row hit
    logic [3:0]          oaux_q [6]; // rm_aux per operand slot (row write)
    logic [9:0]          oid_q  [6]; // operand regmap/const id per slot
    rc_row_t             rc_row;    // row read this W_F0 (hit view)
    wire                 rc_hit_w;  // rc_vq && tag match && !rc_inval_i
    wire                 rc_f1_fault;   // W_F1 bounds/word-count fault
    wire                 rc_f1_taken;   // hit branch actually executed
    wire [RCIWA-1:0]     rc_idx;    // pc & (RowCacheEntries-1)
    wire                 rc_vld_w;  // rcv_q[rc_idx] (gen_rc only)
    // hit view of the row's operand part, formed inside the generate
    // arm so the RowCacheEntries=0 arm carries no constant select:
    // rc_kv[k] = operand slot k is in the row (k < nva); rc_l_* = the
    // last operand's slot, id, RF row and aux (meaningful for nva != 0)
    wire [5:0]           rc_kv;
    wire [2:0]           rc_l_slot;
    wire [9:0]           rc_l_oid;
    wire [RI-1:0]        rc_l_oidx;
    wire [3:0]           rc_l_oaux;

    // ---- states --------------------------------------------------------------
    typedef enum logic [8:0] {
      W_IDLE, W_ENT0, W_ENT1, W_IW0, W_IW1,
      W_F0, W_F1, W_LD0, W_LD1,
      W_TY0, W_TY1, W_OT0, W_OT1,
      W_RMI, W_RMC, W_CV0, W_CV1, W_RV0, W_RV1,
      W_CC0, W_CC1, W_PRE, W_TY0A,
      W_EX,
      W_FU0, W_FU1, W_DQ0, W_DQ1, W_CVT0, W_CVT1, W_NC0, W_NC1,
      W_IDIV, W_BIDIV,
      W_IR0, W_IR1, W_IR2, W_IR3,
      W_RW0, W_RW1,
      W_CHT0, W_CHT1, W_CHM0, W_CHM1, W_CHE0, W_CHE1, W_CHX,
      W_AL0, W_AL0W, W_AL1, W_AL2, W_AL3, W_AL4, W_AL5, W_AL6, W_AL7,
      W_LS0, W_LS1, W_LS2, W_SSB, W_SSB1, W_LSA, W_CHFIN,
      W_XCNT, W_XG,
      W_WB, W_NEXT, W_EOW, W_DONE,
      // §7c
      W_SCHED,                          // round-robin wave pick
      W_WG0, W_SCLR,                    // workgroup start / slab clear
      W_SC0,                            // per-lane scratch clear
      W_CF0, W_CF1,                     // control-flow engine/jump
      W_PH0, W_PH1, W_PH2, W_PH3,       // OpPhi operand select
      W_MS0, W_MS1, W_MS2, W_MSQ,       // matrix micro-seq driver
      W_MRD0, W_MRD1,                   // matrix operand column fetch
      W_MWB,                            // matrix result column write
      W_CM0, W_CM1, W_CM2, W_CM3, W_CM4, W_CM5, W_CMW, W_CMF,
      W_MLF, W_MLA,                     // MAT result column flush (load)
      W_SMR0, W_SMR1,                   // MAT store operand column fetch
      W_XC0, W_XC1,                     // MAT composite-extract column read
      // §12.3 F5: memory-resident descriptor resolve (binding-row
      // cache -> directory walk on miss -> record cache -> four-beat
      // aperture fetch) shared by the LSU and OpArrayLength, plus the
      // post-resolve bounds-check point
      W_DS0, W_DS1, W_DS2, W_DS3, W_DS4, W_DS5, W_DS6, W_DS7, W_DS8,
      // §12.3 3d-d: record memory-handle resolution — ObjTab READSLOT
      // request (W_DS9) and completion/resolve (W_DSA)
      W_DS9, W_DSA,
      // D-BIND: binding-row cache miss walks the set's memory-resident
      // directory — W_DR1 holds the row-beat request, W_DR2 captures
      // and compares; both return to W_DS0 with the row cache filled
      W_DR1, W_DR2,
      W_LSC,
      // §12.3 C/5b texture path: image ops serialize lanes through a
      // record fetch (DS path), a per-mip layout walk, then a texel
      // loop over the dispatch-scoped texture cache (W_TXF* fill).
      W_TX0, W_TX1, W_TX2, W_TX3, W_TX4,
      W_TXM,                           // mip-layout walk iterator
      // G2b implicit-LOD: quad-lane derivative chain producing λ
      W_TXL0, W_TXL1, W_TXL2, W_TXL3, W_TXL4, W_TXL5, W_TXL6, W_TXL7,
      W_TXL8, W_TXL9, W_TXLA, W_TXLB, W_TXLC,
      W_TXC0, W_TXC0A, W_TXC1, W_TXC1B, W_TXC2, W_TXC3,
                                                 // sampled-coord compute
      W_TXC4, W_TXC5, W_TXC6,
      // G3a-ii texture completion: projected-sample divide (wave-wide
      // preamble), dref clamp/quantize, gather u16->fp result jobs,
      // QueryLod result jobs
      W_TXJ0, W_TXJ1, W_TXS0, W_TXS1, W_TXS2,
      W_TXG0, W_TXG1,
      W_TXQ0, W_TXQ1,
      W_TXB,                           // fetch/read/write bounds+addr
      W_TXT0, W_TXP, W_TXT1, W_TXT2,   // texel fetch: addr/probe/words
      W_TXF0, W_TXF1,                  // 64B cache line fill
      // CS-4: tex_unit fast path — request hold, response/fill wait,
      // and the 2-beat 128-bit line fill onto the shared mem port
      W_TUQ, W_TUP, W_TUW, W_TUF0, W_TUF1,
      W_TXD,                           // decode texel -> channels
      W_TXA, W_TXA2, W_TXA3, W_TXA4,   // accumulate filtered weight
      W_TXR0, W_TXR1,                  // finalize lane result
      W_TXN,                           // next lane / wave done
      W_TXW0, W_TXW1,                  // image store beats
      W_TXE0, W_TXE1, W_TXE2,          // store encode + sRGB search
      W_TXQ,                           // query results
      // G3a-i: OpFunctionCall — func row fetch, param copy loop,
      // frame push
      W_FN0, W_FN1, W_FN2, W_FN3, W_FN4, W_FN5, W_FN6,
      // OpReturnValue value copy + commit; kill/demote frame drain pop
      W_FR0, W_FR1, W_FRC, W_FRP,
      // FS-out record slot 8 tail write (flags/SampleMask words)
      W_F8A, W_F8B,
      // atomic RMW (sbuf: W_LSC -> W_ATR -> W_ATC -> W_ATW; WG:
      // W_ATS0 -> [W_ATS0H] -> W_ATS1 -> [W_ATSW0 -> W_ATSW1]);
      // both resume at W_LSA
      W_ATR, W_ATC, W_ATW, W_ATS0, W_ATS1, W_ATS0H, W_ATSW0, W_ATSW1,
      W_WB2,                           // second result row (149-152)
      // Determinant/MatrixInverse micro-program (DM_PROG): operand
      // column staging, step issue, step retire, result-row flush
      W_DM0, W_DM1, W_DMS, W_DMN, W_DMF,
      // whole-aggregate OpLoad / OpStore: memory leaf walk (type row,
      // array element size, member row, next leaf, leaf out), operand
      // row stage, result row flush, row retire
      W_AG0, W_AG1, W_AGE0, W_AGE1, W_AGM0, W_AGM1, W_AGN, W_AGL,
      W_AGS0, W_AGS1, W_AGF, W_AGR,
      // whole-aggregate OpCopyObject / OpCopyLogical: row read, row write
      W_AC0, W_AC1,
      // aggregate word mover; literal walk (type row, member row, array
      // element row); construct loop (regmap row, type + const, next)
      W_MV0, W_MV1, W_MV2,
      W_AW0, W_AW1, W_AWM0, W_AWM1, W_AWE0, W_AWE1,
      W_AK0, W_AK1, W_AK2, W_AK3, W_AKN,
      // aggregate OpPhi row write; aggregate OpSelect (two row reads,
      // merge, row write)
      W_PHW, W_SL0, W_SL1, W_SL2, W_SLW,
      W_COPY_STORE, W_OPERAND_FAULT,
      // scalar-64 ALU (g6lc_apu_alu64): lane-serial issue/collect pair —
      // W_A640 presents valid_i for the active lane, W_A641 collects
      W_A640, W_A641,
      W_LSPC, W_LSBI, W_LSR0, W_LSR, W_AWE1B, W_AWE2, W_ATS1C, W_TXWP, W_CHX1, W_CHX1B, W_CHX1C, W_CHX2, W_BF0, W_BF0B, W_BF1, W_DOT0, W_DOT0B, W_DOT0C, W_DOT0D, W_DOT1, W_FCV0, W_FCV0B, W_FCV0C, W_FCV0D, W_FCV1, W_IALU0, W_IALU1, W_IALU, W_TUP0, W_TUP0B, W_TUP0C, W_TXA1A, W_TXA1B, W_DS0B, W_SCHED2, W_SGR, W_SGRF
    } st_e;
    st_e st_q, ret_q;

    // dispatch latches
    logic [2:0]   slot_q;
    logic [15:0]  gx_q, gy_q, gz_q;
    // TP7 multi-core: true global NumWorkgroups.x (0 => report gx_q);
    // latched from disp_pl_i.nwgx at dispatch accept
    logic [15:0]  nwgx_q;
    logic [31:0]  wid_q;
    // graphics wave work (G1a): WORK_VS/FS arrive as dispatches whose
    // work_id is the pseudo-ctype and whose imm words carry the record
    // batch; lane l of wave w is record index w*LAN + l
    logic [1:0]   gfx_q;              // APU_SH_GFX_*
    logic [31:0]  gcnt_q;             // imm[0]: record count
    logic [3:0]   quads_left_q;
    logic         ordered_bad_q, pixel_ordered_q, interlock_held_q;
    wire ordered_fs = disp_pl_i.work_id == APU_SH_WORK_FS &&
                      disp_pl_i.imm[APU_SH_FS_ORDERED_BIT];
    wire ordered_bad = !OrderedQuadsEn || disp_pl_i.imm[31:0] == 0 ||
                       disp_pl_i.imm[31:0] > 64 || |disp_pl_i.imm[1:0] ||
                       // input batch extent: FS-in records are 176 B
                       // (barycentric payload + PointCoord vec2), VS-in
                       // stays ATTR 144 B
                       disp_pl_i.imm[63:32] > 32'hffff_ffff -
                         (64*(disp_pl_i.work_id == APU_SH_WORK_FS
                               ? APU_SH_FSIN_STRIDE : APU_SH_ATTR_STRIDE)-1) ||
                       // output batch extent: VS-out records grew to
                       // VARY_STRIDE 160 B (largePoints slot 9), FS-out
                       // stays ATTR 144 B
                       disp_pl_i.imm[95:64] > 32'hffff_ffff -
                         (64*(disp_pl_i.work_id == APU_SH_WORK_VS
                               ? APU_SH_VARY_STRIDE : APU_SH_ATTR_STRIDE)-1);
    logic [31:0]  in_base_q;          // imm[1]: input-record base (aperture byte addr)
    logic [31:0]  out_base_q;         // imm[2]: output-record base
    logic [31:0]  vbase_q;            // imm[3]: first vertex index
    logic [31:0]  inst_q;             // imm[4]: instance index
    logic [15:0]  view_idx_q;         // Vulkan 1.1+ multiview gl_ViewIndex
    logic [15:0]  draw_idx_q;         // Vulkan 1.1+ shaderDrawParameters gl_DrawID
    logic [31:0]  base_vtx_q;         // Vulkan 1.1+ BaseVertex
    logic [31:0]  base_inst_q;        // Vulkan 1.1+ BaseInstance
    // G2b: FS waves carry the primitive's front-facing bit in
    // imm[3].0 (vbase is a VS-only field); FrontFacing reads it
    logic         frontf_q;
    // G2b: quad-lane derivative remap state — dla/dlb select the
    // source lanes for the minuend/subtrahend of a derivative job,
    // dva_q picks which operand slot they read (0 for OpDPdx-family,
    // 1 for the texcoord operand of implicit-LOD)
    logic [2:0]   dla_q, dlb_q;
    logic [1:0]   dva_q;
    wire  [31:0]  gfx_istr = (gfx_q == APU_SH_GFX_VS)
                           ? 32'(APU_SH_ATTR_STRIDE)
                           : (gfx_q == APU_SH_GFX_FS)
                           ? 32'(APU_SH_FSIN_STRIDE) : 32'(APU_SH_VARY_STRIDE);
    wire  [31:0]  gfx_ostr = (gfx_q == APU_SH_GFX_VS)
                           ? 32'(APU_SH_VARY_STRIDE) : 32'(APU_SH_ATTR_STRIDE);
    // Low-FO4 exact 144B stride helper (APU_SH_ATTR_STRIDE = 144 = 128 + 16; 0 Mul!)
    // Used for the attribute-stride records: VS-in, FS-out, and the VS-in
    // builtin slot-8 read.  (VS-out grew to VARY_STRIDE=160 — see f_mul_ostr.)
    function automatic logic [31:0] f_mul_gstr(input logic [31:0] x);
      return (x << 7) + (x << 4);
    endfunction
    // Output-record stride select: VS-out records are VARY_STRIDE = 160 B
    // (128 + 32, the largePoints PointSize slot 9), every other output is
    // ATTR_STRIDE = 144 B.  Exact shift-add, 0 Mul!
    function automatic logic [31:0] f_mul_ostr(input logic [31:0] x);
      return (gfx_q == APU_SH_GFX_VS) ? ((x << 7) + (x << 5))
                                      : ((x << 7) + (x << 4));
    endfunction
    // Record-classify stride select: FS-in records are 176 B
    // (144 B + 24 B barycentric payload + 8 B PointCoord vec2, exact
    // shift-add 0 Mul!), VS-in stays ATTR 144 B; the non-FS/non-VS
    // VARY branch is dead (only VS/FS gfx stages exist).
    function automatic logic [31:0] f_mul_rstr(input logic [31:0] x,
                                             input logic is_in,
                                             input logic is_fs);
      return (is_in && is_fs) ? ((x << 7) + (x << 5) + (x << 4))
                              : ((x << 7) + (x << 4));
    endfunction
    // F5: desc_i is NOT latched — cmdexec holds desc_o stable from
    // dispatch until work_done (StDsDone blocks on work_done_i), so a
    // second ~5.3 kbit copy here would be dead area
    logic [31:0]  push_q [64];
    logic [6:0]   push_n_q;
    // F5 descriptor-record fetch: the LSU (W_LS0) and OpArrayLength
    // (W_AL0) enter W_DS0 with the key latched here; the subroutine
    // returns to dret_q with ls_bind/ls_bsz/ls_bok filled.
    st_e          dret_q;
    logic [7:0]   dsc_set_q;
    logic [15:0]  dsc_bd_q;
    logic [15:0]  dsc_idx_q;
    apu_sh_bindrow_t dsc_row_q;    // resolved binding row
    logic [63:0]  dsc_addr_q;      // current record beat address
    logic         dsc_err_q;
    // F5 descriptor cache: key {idx,binding,set}, value {kind,flags,
    // base,size}; invalidated on every dispatch
    logic [APU_DESC_CACHE-1:0]        dc_v_q;
    logic [APU_DESC_CACHE-1:0][34:0]  dc_key_q;
    // 5b: cache value = the full 32-byte record (buffers use w0/w1;
    // image records carry geometry/swizzle/sampler in w2..w6)
    logic [APU_DESC_CACHE-1:0][255:0] dc_val_q;
    logic [2:0]                       dc_vic_q;
    logic [255:0] dsc_rec_q;         // record beats assembled on fill
    // D-BIND binding-row cache: {set,binding} -> bindrow, filled by the
    // directory walk; dispatch-scoped like dc_* (absent rows cache as
    // count==0 so a miss never re-walks)
    logic [APU_DESC_RC-1:0]          rc_v_q;
    logic [APU_DESC_RC-1:0][18:0]    rc_key_q;   // {binding,set}
    logic [APU_DESC_RC-1:0][56:0]    rc_row_q;   // packed bindrow
    logic [4:0]                      rc_vic_q;
    logic [15:0]                     dr_i_q;     // directory row cursor
    // §23 D-PUSH: CB-local push-descriptor operand store.  cmdexec
    // streams each resolved element (pdsc_wr_i.we) into the append slot
    // pdsc_wr_i.idx and pulses pdsc_clr_i at primary-command-buffer
    // begin; W_DS0 last-match consults it ahead of the bound-set
    // directory walk.  Entries are append-ordered — a higher idx is a
    // later push and wins (model "later writes win" parity).
    apu_sh_pdsc_ent_t                pdsc_q [APU_PUSHDESC_N];
    logic [5:0]                      pdsc_n_q;    // valid entries (cap 32)

    // ---- §12.3 C/5b texture path -----------------------------------
    // Dispatch-scoped texel cache: TexCacheLines x 64B lines in tc_sram,
    // tags in flops; invalidated on every dispatch.  Mip offsets come
    // from a <=13-step walk (pitch = align(w_m*bpp,64)).
    localparam int TexCacheLines = 16;
    logic [255:0]  tx_rec_q;          // current lane's image record
    logic [63:0]   tx_smp_q;          // {smpw1,smpw0} for this access
    logic          tx_smpok_q;        // sampler half resolved
    logic          tx_full_q;         // DS fill also lands in tx_rec_q
    // mip walk
    logic [4:0]    tx_mcur_q;         // walk cursor
    logic [4:0]    tx_lvl_q;          // view level count
    logic [4:0]    tx_mt_q, tx_mt1_q; // walk targets (lod, lod+1)
    logic [31:0]   tx_macc_q;         // byte accumulator
    logic [31:0]   tx_pit_q;          // pitch at cursor level
    logic [15:0]   tx_wm_q, tx_hm_q;  // dims at cursor level
    logic [31:0]   tx_laysz_q;        // bytes per array layer
    logic [31:0]   tx_mof0_q, tx_mof1_q; // mip offsets for m0/m1
    logic [31:0]   tx_pit0_q, tx_pit1_q;
    logic [15:0]   tx_w0_q, tx_h0_q, tx_w1_q, tx_h1_q;
    // current-lane integer coords / lod bookkeeping
    logic signed [31:0] tx_iu_q, tx_iv_q;
    logic [15:0]  tx_ly_q;            // array layer
    logic [4:0]   tx_ld_q;            // lod (fetch/query)
    logic [8:0]   tx_fw_q;            // trilinear frac weight 0..256
    // sampled-coordinate intermediates (8.8 fixed per lane)
    logic signed [31:0] tx_su_q [2], tx_sv_q [2];  // per mip m0/m1
    // gather list: up to 8 sample points {mip, border, iu, iv}
    logic [3:0]   tx_gn_q;
    logic [3:0]   tx_gi_q;
    logic signed [31:0] tx_gu_q [8], tx_gv_q [8];
    logic [4:0]   tx_gm_q [8];
    logic [16:0]  tx_gw_q [8];        // weight 0..65536
    logic         tx_gb_q [8];        // border-colour flag
    // per-lane filter accumulator
    logic [39:0]  tx_acc_q [4];       // fixed-point (u16 path)
    logic [39:0]  tx_acc1_q [4];      // second mip level
    logic signed [8:0] tx_lode_q;     // effective lod q4.4 clamped
    logic         tx_lin_q;           // linear filtering selected
    // staging for unit jobs feeding texture operands (single lane —
    // tx_1lane_q restricts unit issue to ls_lane_q)
    logic [31:0]  txfa_q [VEC];
    logic         tx_1lane_q;         // fma/cvt issue only tx_lane
    // OpSampledImage packs the separate-sampler descriptor key into the
    // result's comp0.  The texture LOD path reuses va_q[0][*][0] as SFU
    // scratch (W_TXL8), which would clobber that key before later lanes
    // reach their sampler-record fetch — stash it per lane at W_TX0.
    logic [31:0]  tx_smpk_q [LAN];
    // texel datapath
    logic [31:0]  tx_ta_q;            // texel byte address
    logic [4:0]   tx_bpp_q;           // bytes per texel
    logic [3:0]   tx_tw_q;            // words consumed in decode
    logic [63:0]  tx_td_q [2];        // raw texel beats (<=16B)
    logic [15:0]  tx_ch_q [4];        // decoded u16 linear channels
    logic [31:0]  tx_fc_q [4];        // decoded fp32 channels
    logic         tx_brd_q;           // current point is border
    logic [3:0]   tx_bcol_q;          // border colour sel (rec w5[16:14])
    logic         tx_bad_q;           // robust-failed (OOB) this op
    // store path
    logic [127:0] tx_stb_q;           // encoded store bytes
    logic [7:0]   tx_se_i_q [4];      // encode: u8 per channel
    logic [15:0]  tx_se_l_q [4];      // encode: lin16 per channel
    logic [2:0]   tx_se_c_q;          // channel cursor
    logic [7:0]   tx_se_lo_q, tx_se_hi_q; // binary search bounds
    // texture cache
    logic [TexCacheLines-1:0]        txc_v_q;
    logic [TexCacheLines-1:0][25:0]  txc_tag_q;   // addr[31:6]
    logic [3:0]                      txc_vic_q;
    logic [3:0]                      txc_hit_q;    // combinational line
    logic                            txc_hit_w;
    logic [2:0]                      txc_fi_q;     // fill beat counter
    logic [3:0]                      txc_ln_q;     // victim line
    logic [31:0]                     txc_addr_q;   // fill beat addr
    logic [7:0]                      txc_aw;       // sram port addr
    logic                            txc_re, txc_we;
    logic [63:0]                     txc_wd;
    logic [7:0]                      txc_be;
    logic [63:0]                     txc_rd;
    // CS-4 tex_unit fast path: latched quad request (lane0 only) + the
    // 2-beat 128-bit fill service onto the shared 64-bit mem port
    logic                            tu_req_v_q;    // request pending
    logic                            tu_isbc_q;     // is_bc for the request
    logic [3:0]                      tu_bcfmt_q;    // g6lc_apu_bc_dec codec
    logic [3:0][63:0]                tu_blk_q;      // 16B line/block addr
    logic [3:0][1:0]                 tu_tx_q;       // in-block texel X
    logic [3:0][1:0]                 tu_ty_q;       // in-block texel Y
    // Seam-2 quad batch: the tex_unit decodes all 4 lanes in parallel;
    // latch every lane's result + which group taps they cover so taps
    // 1..3 of a 4-tap group skip the serial fetch/decode entirely.
    logic [3:0]                      tu_qmask_q;    // lane_mask for in-flight req
    logic [3:0][3:0][15:0]           tu_qres_q;     // stashed per-lane rgba
    logic                            tu_qf16_q;     // stashed rsp_is_fp16
    logic [3:0]                      tu_qv_q;       // valid bypass lanes
    logic [63:0]                     tuf_addr_q;    // fill line base
    logic                            tuf_cnt_q;     // fill beat (0/1)
    logic [63:0]                     tuf_data_q [2];// captured beats
    logic                            tuf_frsp_v_q;  // fill_rsp_valid pulse
    logic [7:0]                      tx_wbe_q;     // store byte strobe
    // misc
    logic [3:0]   tx_gi2_q;           // second half cursor
    st_e          tx_mret_q;          // mip-walk return state
    logic         tx_samp_q;          // op needs sampler maths
    logic         tx_isflt_q;         // result channels are fp32
    logic         tx_isint_q;         // raw integer result
    logic         tx_issr_q;          // sRGB format
    logic         tx_isf16_q;         // fp16 channels
    logic [4:0]   tx_nch_q;           // channel count (1/2/4)
    // G3a-ii: dref/proj/gather/qlod sub-op flags + operands
    logic         tx_dref_q;          // compare sample/gather
    logic         tx_gath_q;          // 4-texel footprint, no filter
    logic         tx_qlod_q;          // OpImageQueryLod
    logic         tx_cen_q;           // sampler compareEnable
    logic [2:0]   tx_cmp_q;           // sampler compareOp
    logic [7:0]   tx_msk_q;           // image-operands mask word
    logic         tx_rdy_q;           // dref quantize done this lane
    logic [2:0]   tx_osl_q;           // ConstOffset operand slot (0=none)
    logic [2:0]   tx_bsl_q;           // Bias operand slot (0=none)
    logic [15:0]  tx_r16_q;           // Dref quantized to u16 (UNORM)
    logic [31:0]  tx_qraw_q;          // unclamped λ (QueryLod)
    // entry record
    logic [15:0]  eoff_q, escratch_q, eslab_q;
    // lx/ly reach 256 (Vulkan 1.4 workgroup limits); entry bytes carry
    // value-1 so the 8-bit fields still fit — decoded +1 at latch.
    logic [8:0]   lx_q, ly_q, lz_q;
    logic [7:0]   ninit_q;
    // workgroup/wave iteration
    logic [15:0]  wgx_q, wgy_q, wgz_q;
    // The carry bit matters at the maximum coordinate: wrapping to zero
    // must not make the final workgroup look like another active group.
    wire [16:0] next_wgx_w, next_wgy_w, next_wgz_w;
    assign next_wgx_w = {1'b0, wgx_q} + 17'd1;
    assign next_wgy_w = {1'b0, wgy_q} + 17'd1;
    assign next_wgz_w = {1'b0, wgz_q} + 17'd1;
    wire more_x_w, more_y_w, more_z_w;
    assign more_x_w = next_wgx_w < {1'b0, gx_q};
    assign more_y_w = next_wgy_w < {1'b0, gy_q};
    assign more_z_w = next_wgz_w < {1'b0, gz_q};
    // §5a G3b-iii: vkCmdDispatchBase base group — WorkgroupId =
    // wave coordinate + base
    logic [15:0]  wbx_q, wby_q, wbz_q;
    logic [RL-1:0] wave_q;
    // One origin for record addresses, helpers and both builtin-ID paths.
    // A constant shift is wiring for the legal four/eight lane geometries.
    wire [31:0] wave_base_w = 32'(wave_q) << LANW;
    logic [7:0]   nwaves_q;
    logic [31:0]  tot_q;              // local invocations lx*ly*lz
    // §7c per-wave control state (indexed by wave_q when running)
    logic [15:0]  pc_q    [MaxWaves];
    logic [LAN-1:0] cmask_q [MaxWaves];    // act mask
    // A134 active-wave mask mirror: eliminates dynamic cmask_q[wave_q] array-index
    // load on all 200+ act_w sinks (0.00 FO4 on act_w, SVA-proven bit-identical!).
    logic [LAN-1:0] act_cur_q;
    assign act_w = act_cur_q;
    logic [9:0]   cprev_q [MaxWaves][LAN]; // prev block label per lane
    logic [9:0]   ctgt_q  [MaxWaves][LAN]; // pending-group target label
    logic [9:0]   clbl_q  [MaxWaves];      // current block label
    logic [3:0]   cfn_q   [MaxWaves];      // reconvergence stack depth
    logic [1:0]   cfk_q   [MaxWaves][CFD]; // 0 = SEL, 1 = LOOP
    logic [9:0]   cfm_q   [MaxWaves][CFD]; // merge label
    logic [9:0]   cfc_q   [MaxWaves][CFD]; // loop continue label
    logic [LAN-1:0] cfr_q [MaxWaves][CFD]; // resume mask
    logic [LAN-1:0] cfp_q [MaxWaves][CFD]; // pending mask
    logic [LAN-1:0] cfx_q [MaxWaves][CFD]; // loop cont_mask
    // per-wave bookkeeping
    logic [MaxWaves-1:0] wfin_q;      // wave finished
    logic [MaxWaves-1:0] wbar_q;      // wave waiting at OpControlBarrier
    logic [MaxWaves-1:0] wsel_q;      // armed OpSelectionMerge
    logic [9:0]   wselm_q [MaxWaves]; // armed merge label
    logic [15:0]  wsw_q;              // scheduler wave switches
    logic [15:0]  nbar_q;             // OpControlBarrier executions
    logic [15:0]  nmem_q;             // OpMemoryBarrier executions
    // ---- G3a-i: call stack, dead lanes, atomics, det/inv ----------
    // Per-wave call frame stack (parameter CallDepth).  A frame says
    // which lanes are still inside the callee (cfln) and which have
    // already returned or been killed out of it (cfdn) — a lane in
    // cfdn resumes at cfret once cfln drains.  Divergent calls run the
    // callee with the caller's lane mask; lanes parked on the merge
    // label stay in the cf entries (same rule as a divergent branch).
    localparam int unsigned CLD = (CallDepth > 0) ? CallDepth : 1;
    logic [15:0]  cfret_q [MaxWaves][CLD];   // return word offset
    logic [RI-1:0] cres_q [MaxWaves][CLD];   // result RF row base
    logic [3:0]   cresn_q [MaxWaves][CLD];   // result row count
    logic [9:0]   cclbl_q [MaxWaves][CLD];   // caller block label
    logic [LAN-1:0] cfln_q [MaxWaves][CLD];  // lanes inside callee
    logic [LAN-1:0] cfdn_q [MaxWaves][CLD];  // lanes done with callee
    logic [3:0]   ccfn_q  [MaxWaves][CLD];   // cf depth at push: the
                                           // unwind scan never descends
                                           // below the top frame's mark
    logic [4:0]   csp_q   [MaxWaves];        // call-stack depth
    // dead lanes: killed/demoted — registers keep feeding quad
    // derivatives, but stores/image-writes/atomics/record writes are
    // suppressed; a killed lane also leaves the active mask (it joins
    // the top frame's cfdn when inside a callee, else exits the wave)
    logic [LAN-1:0] dead_q  [MaxWaves];
    // FS helper-lane mask from the dispatch record (imm[5],imm[6]):
    // record r of the batch is a helper iff ghelp_q[r]
    logic [63:0]  ghelp_q;
    wire  [LAN-1:0] hlp_w;             // helper bit per current lane
    // the 64-bit mask covers records 0..63 only; at LAN=8 that is waves
    // 0..7 — waves past that (reachable now that MaxWaves=32 admits
    // 256-invocation workgroups) must read as non-helpers, not X
    assign hlp_w = (wave_base_w < 64)
                   ? ghelp_q[wave_base_w[5:0] +: LAN] : {LAN{1'b0}};
    // OpFunctionCall cursor state
    logic [31:0]  frow_q;              // latched func table row
    logic [3:0]   fpk_q;               // param cursor
    logic [3:0]   fkr_q;               // param row copy cursor
    logic [15:0]  fpr_q;               // latched param table row
    logic [RI-1:0] faidx_q;            // arg rf row base
    logic [1:0]   fatag_q;             // arg tag (const/reg)
    // atomic op bookkeeping
    logic         ls_atom_q;           // in-flight LSU pass is an atomic
    logic         ls_dyn_q;            // reserved: dynamic-indexed store
    logic         ls_ps_q;             // pointer rides va1 (not va0):
                                       // ext ops that store via a ptr
    logic         ls_tsrc_q;           // store data = t1 (Modf/Frexp)
    logic         ls_wbb_q;            // store tail still commits wb
    logic [15:0]  at_op_q;             // opcode of in-flight atomic
    logic [31:0]  at_old_q;            // fetched old word
    logic [31:0]  at_new_q;            // RMW result being written back
    // Same-address forwarding for back-to-back device RMWs.  The
    // eight lanes of one imageAtomicAdd hit one texel; the next lane's
    // read can otherwise observe the pre-instruction word.
    logic         at_fwd_v_q;
    logic [61:0]  at_fwd_a_q;
    logic [63:0]  at_fwd_d_q;
    // 64-bit (i64/u64) atomic RMW: a parallel old/new/forward datapath so
    // the 32-bit atomic_alu is untouched.  at_64_q latches the access
    // width at W_EX — the result-type size for result atomics, the
    // value-operand type size for AtomicStore (which has no result).
    logic         at_64_q;
    logic [63:0]  at_old64_q;
    logic [63:0]  at_new64_q;
    logic         at_fwd_64_q;
    // call result shape (latched at W_TY1 — the frame records it so
    // OpReturnValue copies the right row count into the caller's reg)
    logic [15:0]  rsz_q;               // result type byte size
    logic [3:0]   resn_q;              // result RF row count
    // DM (Determinant/MatrixInverse) micro-program: DM_PROG steps are
    // {fop[1:0], sa{mode,sel}, ca, sb{mode,sel}, cb, dst} executed as
    // scalar fp jobs (comp 0 of every lane); matrix operand columns
    // stage in t0/t1/t2/ma, temps in dtm, inverse elements in dres.
    vt_t          dtm_q [4];           // 16 temps, comp k&3 of dtm[k>>2]
    vt_t          dres_q[4];           // inverse result columns
    logic [8:0]   dmp_q;               // program counter
    logic [2:0]   dmcol_q;             // column fetch/flush cursor
    logic         jneg_q;              // negate fma operand a this job
    logic [1:0]   jca_q, jcb_q, jcc_q; // per-slot comp for cmode==3
    logic [3:0]   jdtx_q;              // dtm/dres index for jdst 4/5
    // FS slot-8 tail write lane/word cursors + data
    logic [3:0]   f8l_q;
    logic [4:0]   f8b_q;               // byte offset within slot 8
    logic [31:0]  f8d_q;               // word being written
    logic         fslate_q;            // entry fs_late (gates the F8 tail)
    // second result row flag (struct {lo,hi} results + ext ops that
    // split their answer across two RF rows)
    logic         wb2_q;
    logic         dmph_q;              // DM phase: 0 stage, 1 flush
    // instruction state
    logic [15:0]  opc_q, wc_q;
    logic [31:0]  ops_q [OPB];
    logic [3:0]   rkind_q;
    logic         rsign_q;             // result/operand type sign bit (narrow sext)
    logic [1:0]   reky_q;              // result type leaf element class (EC_*)
    logic [1:0]   oteky_q;             // operand type leaf element class
    logic [2:0]   rcomps_q;
    logic [2:0]   rcols_q;
    logic [9:0]   relem_q;
    logic [4:0]   ncomp_q;
    logic [2:0]   ot_comps_q;
    logic [3:0]   ot_kind_q;
    logic [2:0]   ot_cols_q;
    // operand values / types — G3a-ii: 6 slots (OpImageDrefGather
    // with Lod+ConstOffset carries six operand ids)
    vt_t          va_q [6];
    logic [9:0]   vty_q [6];
    logic [1:0]   otag_q [6];         // operand regmap tag (const/reg)
    logic [RI-1:0] oidx_q [6];        // operand RF row base
    logic [511:0] ocst_q [6];         // operand constant row
    logic [2:0]   nva_q;
    logic [5:0]   vk_q;
    logic [9:0]   res_id_q;
    logic [2:0]   res_slot_q;
    logic [RI-1:0] ridx_q;            // reg idx captured at W_RMC (operand)
    logic [3:0]   raux_q;             // rm_aux captured at W_RMC
    logic [RI-1:0] ir_idx_q;          // same for chain-index resolve
    logic [3:0]   ir_aux_q;
    logic [1:0]   ir_tag_q;
    vt_t          vix_q;          // resolved chain index operand
    // composite construct
    logic [2:0]   ccp_q;          // accumulated comp position
    // §7c OpPhi operand-select walk
    logic [159:0] phr_q;          // latched phi table row
    logic [2:0]   pi_q;           // pair index
    logic [LAN-1:0] phhit_q;      // lanes already resolved
    logic [LAN-1:0] phm_q;        // lanes taking the current pair
    logic [1:0]   phtag_q;
    logic [RI-1:0] phidx_q;
    logic [3:0]   phaux_q;
    // §7c matrix micro-sequence state
    vt_t          ma_q, mb_q;     // operand column staging
    logic [2:0]   mi_q, mk_q, mph_q;
    logic [2:0]   mrr_q;          // result column comps
    logic [2:0]   mrc_q;          // result cols
    logic [2:0]   mkd_q;          // inner (fold) dimension
    logic [2:0]   mac_q, macl_q;  // operand0 col comps / col count
    logic [2:0]   mbc_q, mbcl_q;  // operand1 col comps / col count
    logic [RI-1:0] mrd_q;         // current operand row address
    logic [1:0]   mrds_q;         // operand slot being fetched
    logic         mdst_q;         // fetch dest: 0 ma, 1 mb
    st_e          mret_q;         // seq return state
    // composite-construct flat stream (MAT result)
    logic [2:0]   ccr_q;          // result column cursor
    logic [2:0]   cmj_q, cmc_q;   // operand col / comp cursors
    logic [5:0]   cmoff_q;        // cmj*moc word base (registered, no Mul)
    logic [2:0]   moc_q, mocl_q;  // operand col comps / cols
    // chain walk
    logic [9:0]   cty_q;
    vt_t          poff_q;
    logic [31:0]  ctag_q;
    logic [3:0]   ck_q;
    logic [15:0]  cmstride_q;
    // writeback
    vt_t          wb_q;
    logic [3:0]   wbm_q;
    logic [RI-1:0] wreg_q;
    // micro-op sequencing (unit jobs + ext steps)
    logic [5:0]   xq_q;
    logic [4:0]   xop_q;          // ext inst number / job op
    logic [1:0]   jmode_q;        // 0 fma-vec, 1 dsq, 2 cvt, 3 nc
    logic [6:0]   ja_q, jb_q, jc_q; // {cmode[1:0], src[4:0]}
    logic [2:0]   jdst_q;         // 0 wb, 1 t0, 2 t1, 3 t2, 4 dtm, 5 dres
    vt_t          t0_q, t1_q, t2_q;
    // Subgroup float reduce: fold one active lane per FMA/MINMAX step.
    // sg_lane_q counts 0..LAN; sg_src_q is the lane whose t0 the unit reads.
    logic          sg_fold_q;
    logic [3:0]    sg_lane_q;
    logic [2:0]    sg_src_q;
    logic [2:0]   tc_q;           // iterating comp for serial units
    logic         jdot_q;         // fma dot-product mode
    logic         jrev_q;         // dot fold reads comp ncomp-1-tc
    logic         jucc_q;         // store to comp ccc_q (swizzled ops)
    // lane/comp masks latched at issue time so the result-wait states can
    // tell a pending unit apart from an idle one (iv deasserts after issue)
    logic [LAN-1:0][3:0] fuact_q;
    logic [LAN-1:0]      dqact_q, cvact_q, ncact_q;
    // per-element accept/done/result latches: the FPnew units have
    // zero output pipe regs (PipeConfig BEFORE), so out_valid is a
    // single-cycle pulse and lanes complete at different times
    // (e.g. NaN early-out vs full iteration in divsqrt).
    logic [LAN-1:0][3:0]       fu_got_q, fu_dn_q;
    logic [LAN-1:0][3:0][31:0] fu_rc_q;
    logic [LAN-1:0]            dq_got_q, dq_dn_q;
    logic [LAN-1:0][31:0]      dq_rc_q;
    logic [LAN-1:0]            cv_got_q, cv_dn_q;
    logic [LAN-1:0][31:0]      cv_rc_q;
    logic [LAN-1:0]            nc_got_q, nc_dn_q;
    logic [LAN-1:0][31:0]      nc_rc_q;
    // LSU
    logic [3:0]   ls_lane_q;
    // Word cursor for the scratch clear, and the low bits are the
    // vector component during loads.  Width is clog2(SCW): a 9-bit
    // cursor wrapped a 3344-byte frame and the clear never finished.
    logic [((SCW > 1) ? $clog2(SCW) : 1)-1:0] ls_comp_q;
    logic [2:0]   lcc_q;              // comp within column (MAT)
    logic [2:0]   lrc_q;              // column cursor (MAT)
    logic         ls_mat_q;           // matrix-typed access
    logic [15:0]  ls_mstr_q;          // MatrixStride bytes, 0 = tight
    // row-major (member flag bit 4 = 1 << (RowMajor % 8)), mirrored from
    // spirv_model: pointer word3 bit16 = row-major matrix, bit17 = column
    // vector of one (components MatrixStride apart).  crm/cvs track the
    // access-chain walk; ls_rm/ls_vs select the LSU addressing.
    logic         crm_q, cvs_q;
    logic         ls_rm_q, ls_vs_q;
    logic [31:0]  ls_off_q;
    logic [3:0]   ls_sc_q;
    logic [7:0]   ls_bi_q;
    logic         ls_store_q;
    logic [63:0]  ls_bind_q;
    logic [31:0]  ls_bsz_q;
    logic         ls_bok_q;
    logic         ls_rec_q;           // graphics record access (no DS resolve)
    // SP3: vector scratch pass — one W_LS0/W_SSB1 pair covers every
    // active lane's word; ls_offv_q holds each lane's registered
    // byte offset for the W_SSB1 bounds/data capture.
    logic         ls_vec_q;
    logic [31:0]  ls_offv_q [LAN];
    // SP4: beat pairing — W_LSC registers that this word's request
    // carries the next component too; only W_LS1's port drive and
    // W_LS2 read it.
    logic         ls_pair_q;
    logic [63:0]  ls_addr_q;
    // counters / faults
    logic [31:0]  insns_q, robust_q;
    // Compare before increment, preserving the 32-bit counter wrap case.
    wire budget_exceeded_w = (insns_q >= ShaderBudget) && !(&insns_q);
    logic [15:0]  wait_q;
    // Register the timeout alongside the counter. Saturation cannot trip
    // a bound of 65535, and an accepted F8 response restarts the timer.
    logic wait_expired_q;
    wire wait_active_w, wait_restart_w;
    assign wait_active_w = st_q == W_FU0 || st_q == W_FU1 || st_q == W_DQ0 ||
                         st_q == W_DQ1 || st_q == W_CVT0 || st_q == W_CVT1 ||
                         st_q == W_NC0 || st_q == W_NC1 || st_q == W_LS1 ||
                         st_q == W_LS2 || st_q == W_SSB1 || st_q == W_F8A ||
                         st_q == W_F8B || st_q == W_A640 || st_q == W_A641;
    assign wait_restart_w = st_q == W_F8B && mem_rvalid_i && !wait_expired_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        wait_q <= '0;
        wait_expired_q <= 1'b0;
      end else if (!wait_active_w || wait_restart_w) begin
        wait_q <= '0;
        wait_expired_q <= 1'b0;
      end else begin
        if (!(&wait_q)) wait_q <= wait_q + 16'd1;
        wait_expired_q <= (16'(WaitBound) != 16'hFFFF) && (wait_q >= 16'(WaitBound));
      end
    end
    // A further scratch word exists iff its first byte lies in the
    // declared footprint and its index fits the physical lane.
    wire [15:0] scratch_last_byte_w = escratch_q - 16'd1;
    wire scratch_more_w = (|escratch_q) && (ls_comp_q < scratch_last_byte_w[15:2]) &&
                          (32'(ls_comp_q) < (SCW == 0 ? 0 : SCW - 1));
    logic [7:0]   done_code_q;
    logic [15:0]  fl_pc_q, fl_wave_q;
    logic [15:0]  init_i_q;
    logic [9:0]   oty_id_q, cmb_q;
    logic [15:0]  al_sz_q, al_off_q, al_st_q;
    logic [6:0]   xnum_q;
    // §7d SFU micro-sequence state: xsub_q selects a shared core
    // (1=exp2, 2=log2, 3=atan, 4=trig; 63=the per-xnum epilogue);
    // xcall_q + xret_q/xret_st_q implement call/return for the
    // Pow/Sinh/Cosh/Tanh wrappers and the implicit-LOD λ call from
    // W_TXL8.  Cleared per instruction at W_NEXT.
    logic [5:0]   xsub_q;
    logic [4:0]   xret_q;
    st_e          xret_st_q;
    logic         xcall_q;
    logic [1:0]   ccc_q;
    // int divider (per lane)
    logic [31:0]  dv_d_q [LAN], dv_q_q [LAN], dv_r_q [LAN];
    logic         dv_as_q [LAN], dv_bs_q [LAN];
    logic [5:0]   dv_i_q;
    logic         dv_sg_q, dv_sr_q, dv_md_q, dv_sm_q, dv_init_q;
    logic [9:0]   ot_elem_q, al_ty_q;
    // ---- whole-aggregate values (struct / array by value) -----------------
    // A value is the logical word image, 4 words per RF row.  Memory
    // layout (Offset, ArrayStride, MatrixStride, row-major) is applied
    // by a leaf walk over the type tree that yields one byte offset per
    // word; the LSU then serves one RF row (up to 4 words) at a time.
    localparam int unsigned AGD = 8;     // type nesting depth of the walk
    logic         ls_agg_q;              // LSU is serving an aggregate row
    logic         cder_q;                // chain base is a derived pointer
    logic [15:0]  rlw_q, ot_lw_q, ot_sz_q; // logical words & operand byte size
    logic [15:0]  ag_lw_q, ag_w_q;       // words in the value / walked so far
    logic [13:0]  ag_row_q;              // RF row cursor
    logic [2:0]   ag_k_q;                // words gathered for this row
    logic [31:0]  ag_o_q [4];            // leaf byte offsets of this row
    logic [31:0]  ag_lf_q;               // leaf byte offset just produced
    logic [3:0]   ag_sp_q;               // walk stack depth
    logic [3:0]   ag_sc_q;               // storage class of the pointer
    // walk frame: kind 0 struct, 1 array, 2 matrix, 3 vector
    logic [1:0]   agf_k_q [AGD];
    logic [15:0]  agf_i_q [AGD];         // child cursor
    logic [15:0]  agf_n_q [AGD];         // child count
    logic [31:0]  agf_c_q [AGD];         // byte offset of the next child
    logic [15:0]  agf_s_q [AGD];         // child stride (bytes)
    logic [15:0]  agf_a_q [AGD];         // struct: member base; array:
                                         // element type; matrix: comps
    logic [15:0]  agf_m_q [AGD];         // MatrixStride handed to children
                                         // (matrix: component step)
    logic         agf_r_q [AGD];         // row-major handed to children
    // child about to be opened by W_AG0 / W_AG1
    logic [9:0]   ag_ct_q;
    logic [31:0]  ag_cb_q;
    logic [15:0]  ag_cm_q;
    logic         ag_cr_q;
    // ---- aggregate word mover (CompositeExtract / Insert / Construct) ------
    // Moves mv_n_q words between two values.  Each side has a row base,
    // a (row, word) cursor and a wrap: 4 for a flat image, comps for a
    // matrix id (one column per row).  A constant source is its flat
    // 16-word image.  One word per three cycles: read, hold, write.
    logic [15:0]  mv_n_q;
    logic         mv_sc_q;               // source is a constant
    logic [511:0] mv_cst_q;
    logic [15:0]  mv_ci_q;               // constant word index
    logic [RI-1:0] mv_sb_q, mv_db_q;     // row bases
    logic [13:0]  mv_sr_q, mv_dr_q;      // row cursors
    logic [2:0]   mv_sp_q, mv_dp_q;      // word-in-row cursors
    logic [2:0]   mv_sw_q, mv_dw_q;      // wraps (1..4)
    logic [LAN-1:0][31:0] mv_w_q;        // the word in flight, per lane
    st_e          mv_ret_q;
    // ---- scalar-64 ALU handshake (g6lc_apu_alu64) -------------------------
    // Module-level so the a64_go task and the W_EX/W_A640/W_A641 arms can
    // reach them.  is_a64_val keys on the RESULT type (rsz/ncomp/rkind)
    // for the value ops 126-133/194-200; is_a64_cmp keys on operand-0's
    // type (ot_sz/ot_comps/ot_kind — resolved by the W_OT0 walk W_PRE
    // runs for 170..191) for the compares.  Both require a scalar
    // (ncomp/ot_comps == 1) 8-byte INT/FLOAT — vectors keep their path.
    logic        a64_iv, a64_ir, a64_ov;
    logic [63:0] a64_a, a64_b, a64_res;
    logic [2:0]  a64_lane_q;
    wire is_a64_val = (rsz_q == 16'd8) && (ncomp_q == 5'd1) &&
                      (rkind_q == APU_SH_TK_INT ||
                       rkind_q == APU_SH_TK_FLOAT);
    wire is_a64_cmp = (ot_sz_q == 16'd8) && (ot_comps_q == 3'd1) &&
                      (ot_kind_q == APU_SH_TK_INT ||
                       ot_kind_q == APU_SH_TK_FLOAT);
    // scalar-64 float<->int convert: scalar result AND scalar operand-0,
    // with at least one side 8 bytes (the other may be 4).  rsz_q is the
    // result element size, ot_sz_q operand-0's — for FToU/FToS operand-0
    // is the float source, for SToF/UToF it is the int source.
    wire is_a64_cvt = (ncomp_q == 5'd1) && (ot_comps_q == 3'd1) &&
                      ((rsz_q == 16'd8) || (ot_sz_q == 16'd8));
    // format select into u_alu64.c_i for the cast_multi instance:
    // c_i[0] = float side is FP64, c_i[1] = int side is INT64.  For the
    // float->int ops (109/110) the float is operand-0 (ot_sz_q) and the
    // int is the result (rsz_q); for int->float (111/112) it is swapped.
    wire cvt_f2i = (opc_q == 16'd109 || opc_q == 16'd110);
    wire [63:0] a64_c = ((opc_q >= 16'd109 && opc_q <= 16'd112)) ?
                        {62'h0,
                         cvt_f2i ? (rsz_q == 16'd8)  : (ot_sz_q == 16'd8),
                         cvt_f2i ? (ot_sz_q == 16'd8) : (rsz_q == 16'd8)}
                        : 64'h0;
    assign a64_iv = (st_q == W_A640) && act_w[a64_lane_q];
    assign a64_a  = {va_q[0][a64_lane_q][1], va_q[0][a64_lane_q][0]};
    assign a64_b  = {va_q[1][a64_lane_q][1], va_q[1][a64_lane_q][0]};
    // literal walk over a value's type: flat word offset of the part
    logic [9:0]   aw_ty_q;
    logic [15:0]  aw_off_q;
    logic [5:0]   aw_k_q;                // operand index of the next literal
    logic         aw_ins_q;              // 1 = CompositeInsert, 0 = Extract
    // construct: constituent cursor and its regmap row
    logic [5:0]   ak_k_q;
    logic [1:0]   ak_tag_q;
    logic [RI-1:0] ak_idx_q;
    logic [9:0]   ak_ty_q;
    // N-row copy source slot and return state (Insert copies slot 1)
    logic         ac_s_q;
    st_e          ac_ret_q;
    // OpPhi / OpSelect of a struct or array value: RF row cursor.  The
    // words of the current row replace the vector component count.
    logic [13:0]  ph_row_q;
    // descriptor resolved for the previous word of this instruction:
    // a repeat of the same {set, binding, element} skips W_DS0
    logic         ds_v_q;
    logic [39:0]  ds_key_q;
    // last 64-bit beat read by a load of this instruction: the other
    // 32-bit word of the same beat is served from it (no second request).
    // Dropped by any write and at the end of the instruction.
    // result type row held from the previous instruction: the same
    // type id skips the type-table read (W_TY0/W_TY1)
    logic         rty_v_q;
    logic [9:0]   rty_id_q;
    logic         lb_v_q;
    logic [60:0]  lb_a_q;
    logic [63:0]  lb_d_q;
    wire  [63:0]  lb_addr = ls_bind_q + {32'h0, ls_off_q};
    // Result RF-row word count for int_alu writebacks: a 64-bit scalar
    // (f64/i64/u64) result occupies words 0-1 of its row — the component
    // count alone would drop the high word, so floor at rsz_q/4 flat
    // words.  Declared above ph_nc: scalar-64 OpPhi masks need it too
    // (read_slang requires declaration before use).
    // (vecN<f64> still exceeds the 4-word row and is unsupported
    // end-to-end.)
    logic [3:0] wbm_res;
    always_comb
      wbm_res = (rsz_q[15:2] > {9'h0, ncomp_q}) ? 4'(rsz_q >> 2)
                                                : 4'(ncomp_q);
    wire  [15:0]  ph_rem = rlw_q - {ph_row_q, 2'b00};
    wire  [3:0]   ph_nc  = !f_isagg(rkind_q) ? wbm_res
                         : (ph_rem >= 16'd4) ? 4'd4 : ph_rem[3:0];

    // The watchdog reports a fault promptly, but an accepted memory
    // transaction still owns the untagged response port until it drains.
    logic drain_rsp_q;
    assign busy_o = st_q != W_IDLE || drain_rsp_q;
    assign mem_drain_o = drain_rsp_q;
    // ---- W1.5 performance counters ------------------------------------------
    // Cleared when a dispatch is accepted.  Classes are by engine state:
    // lsu = load/store unit incl. descriptor resolve and the aggregate
    // walk; fpu = arithmetic unit waits; tex = texture pipe.
    if (PerfCountersEn) begin : gen_perf
      logic [31:0] pc_busy_q, pc_lsu_q, pc_fpu_q, pc_tex_q, pc_mem_q,
                   pc_rhit_q;
      logic s_lsu, s_fpu, s_tex;
      always_comb begin
        s_lsu = st_q inside {W_LS0, W_LS1, W_LS2, W_LSC, W_LSA, W_LSPC, W_LSBI, W_LSR, W_SSB,
                             W_SSB1, W_DS0, W_DS1, W_DS2, W_DS3, W_DS4,
                             W_DS5, W_DS6, W_DS7, W_DS8, W_DS9, W_DSA, W_DS0B,
                             W_DR1, W_DR2, W_MLF,
                             W_SMR0, W_SMR1, W_AG0, W_AG1, W_AGE0, W_AGE1,
                             W_AGM0, W_AGM1, W_AGN, W_AGL, W_AGS0, W_AGS1,
                             W_AGF, W_AGR, W_ATR, W_ATC, W_ATW, W_ATS0,
                             W_ATS1, W_ATS0H, W_ATSW0, W_ATSW1};
        s_fpu = st_q inside {W_FU0, W_FU1, W_DQ0, W_DQ1, W_CVT0, W_CVT1,
                             W_NC0, W_NC1, W_IDIV, W_A640, W_A641, W_FCV0, W_FCV0B, W_FCV0C, W_FCV0D, W_FCV1, W_IALU0, W_IALU1, W_IALU};
        s_tex = st_q inside {W_TX0, W_TX1, W_TX2, W_TX3, W_TX4, W_TXM,
                             W_TXL0, W_TXL1, W_TXL2, W_TXL3, W_TXL4,
                             W_TXL5, W_TXL6, W_TXL7, W_TXL8, W_TXL9,
                             W_TXLA, W_TXLB, W_TXLC,
                             W_TXC0, W_TXC0A, W_TXC1, W_TXC1B, W_TXC2,
                             W_TXC3, W_TXC4, W_TXC5, W_TXC6,
                             W_TXJ0, W_TXJ1, W_TXS0, W_TXS1, W_TXS2,
                             W_TXG0, W_TXG1, W_TXQ0, W_TXQ1,
                             W_TXB, W_TXT0, W_TXP, W_TXT1, W_TXT2,
                             W_TXF0, W_TXF1, W_TUQ, W_TUP0, W_TUP0B, W_TUP0C, W_TUP, W_TUW, W_TUF0, W_TUF1,
                             W_TXD,
                             W_TXA, W_TXA1A, W_TXA1B, W_TXA2, W_TXA3, W_TXA4, W_TXR0,
                             W_TXR1, W_TXN, W_TXE0, W_TXE1, W_TXE2,
                             W_TXWP, W_TXW0, W_TXW1, W_TXQ};
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          pc_busy_q <= '0; pc_lsu_q <= '0; pc_fpu_q <= '0;
          pc_tex_q <= '0; pc_mem_q <= '0; pc_rhit_q <= '0;
        end else if (st_q == W_IDLE) begin
          if (disp_i) begin
            pc_busy_q <= '0; pc_lsu_q <= '0; pc_fpu_q <= '0;
            pc_tex_q <= '0; pc_mem_q <= '0; pc_rhit_q <= '0;
          end
        end else begin
          pc_busy_q <= pc_busy_q + 32'd1;
          if (s_lsu) pc_lsu_q <= pc_lsu_q + 32'd1;
          if (s_fpu) pc_fpu_q <= pc_fpu_q + 32'd1;
          if (s_tex) pc_tex_q <= pc_tex_q + 32'd1;
          if ((mem_re_o || mem_we_o) && mem_ready_i)
            pc_mem_q <= pc_mem_q + 32'd1;
          if (rc_f1_taken) pc_rhit_q <= pc_rhit_q + 32'd1;
        end
      end
      assign perf_o = {pc_rhit_q, pc_tex_q, pc_fpu_q, pc_lsu_q, pc_mem_q,
                       insns_q, pc_busy_q};
    end else begin : gen_noperf
      assign perf_o = '0;
    end
    assign done_pl_o = '{code: done_code_q, wave: fl_wave_q,
                        pc: fl_pc_q, robust: robust_q, work_id: wid_q};

    // ---- table read decodes -------------------------------------------------
    wire [3:0]  ty_kind   = type_data_i[3:0];
    wire [1:0]  ty_ecls   = type_data_i[31:30];   // leaf element class
    wire [2:0]  ty_comps  = type_data_i[7:5];
    wire [2:0]  ty_cols   = type_data_i[10:8];
    wire [9:0]  ty_elem   = type_data_i[24:15];
    wire [15:0] ty_mbase  = type_data_i[47:32];
    wire [15:0] ty_size   = type_data_i[79:64];
    wire [15:0] ty_stride = type_data_i[95:80];
    wire [15:0] ty_len    = type_data_i[63:48];   // array length
    wire [3:0]  ty_nmemb  = type_data_i[28:25];
    // logical words of a value of this type: struct rows carry it in the
    // length slot, array rows in the member-base slot (g6lc_apu_shmod).
    // A vector's register footprint is one 32-bit word per component for
    // <=32-bit elements (narrow i8/i16/f16 still occupy a full sign/zero-
    // extended slot) and two per component for 64-bit elements — packed
    // ty_size (= comps*elem_bytes) only exceeds 4*comps in the 64-bit
    // case, so it cannot be used directly as the word count.
    wire [15:0] ty_lw     = (ty_kind == APU_SH_TK_STRUCT) ? type_data_i[63:48]
                          : (ty_kind == APU_SH_TK_ARRAY)  ? type_data_i[47:32]
                          : (ty_kind == APU_SH_TK_VEC)
                            ? 16'(ty_comps) *
                              ((ty_size > 16'(ty_comps) * 16'd4) ? 16'd2
                                                                   : 16'd1)
                          : ((ty_kind == APU_SH_TK_INT ||
                              ty_kind == APU_SH_TK_FLOAT) &&
                             ty_size < 16'd4)
                            ? 16'd1
                          : 16'(ty_size >> 2);
    function automatic logic f_isagg(input logic [3:0] k);
      return k == APU_SH_TK_STRUCT || k == APU_SH_TK_ARRAY;
    endfunction
    // TP2: extract esz (1 or 2) bytes at byte-lane `lane` (0..7) inside a
    // 64-bit memory beat, sign/zero-extended into the 32-bit slot.  A
    // narrow element never straddles a beat (natural alignment keeps it
    // inside one 8-byte beat and one 32-bit word), so one variable shift
    // plus a byte mask suffices.  Only called under ls_narrow (esz<4).
    function automatic logic [31:0] f_nx(
        input logic [63:0] beat, input logic [2:0] lane,
        input logic [2:0] esz,   input logic sext);
      unique case ({esz == 3'd1, sext, lane})
        5'b10_000: return {24'h0, beat[7:0]};    5'b10_001: return {24'h0, beat[15:8]};
        5'b10_010: return {24'h0, beat[23:16]};  5'b10_011: return {24'h0, beat[31:24]};
        5'b10_100: return {24'h0, beat[39:32]};  5'b10_101: return {24'h0, beat[47:40]};
        5'b10_110: return {24'h0, beat[55:48]};  5'b10_111: return {24'h0, beat[63:56]};
        5'b11_000: return {{24{beat[7]}},  beat[7:0]};   5'b11_001: return {{24{beat[15]}}, beat[15:8]};
        5'b11_010: return {{24{beat[23]}}, beat[23:16]}; 5'b11_011: return {{24{beat[31]}}, beat[31:24]};
        5'b11_100: return {{24{beat[39]}}, beat[39:32]}; 5'b11_101: return {{24{beat[47]}}, beat[47:40]};
        5'b11_110: return {{24{beat[55]}}, beat[55:48]}; 5'b11_111: return {{24{beat[63]}}, beat[63:56]};
        5'b00_000: return {16'h0, beat[15:0]};   5'b00_001: return {16'h0, beat[23:8]};
        5'b00_010: return {16'h0, beat[31:16]};  5'b00_011: return {16'h0, beat[39:24]};
        5'b00_100: return {16'h0, beat[47:32]};  5'b00_101: return {16'h0, beat[55:40]};
        5'b00_110: return {16'h0, beat[63:48]};  5'b00_111: return {24'h0, beat[63:56]};
        5'b01_000: return {{16{beat[15]}}, beat[15:0]};  5'b01_001: return {{16{beat[23]}}, beat[23:8]};
        5'b01_010: return {{16{beat[31]}}, beat[31:16]}; 5'b01_011: return {{16{beat[39]}}, beat[39:24]};
        5'b01_100: return {{16{beat[47]}}, beat[47:32]}; 5'b01_101: return {{16{beat[55]}}, beat[55:40]};
        5'b01_110: return {{16{beat[63]}}, beat[63:48]}; default:   return {24'h0, beat[63:56]};
      endcase
    endfunction
    function automatic logic [31:0] f_nx32(
        input logic [31:0] w, input logic [1:0] lane,
        input logic [2:0] esz, input logic sext, input logic nr);
      unique casez ({nr, esz == 3'd1, sext, lane})
        5'b0????: return w;
        5'b110_00: return {24'h0, w[7:0]};    5'b110_01: return {24'h0, w[15:8]};
        5'b110_10: return {24'h0, w[23:16]};  5'b110_11: return {24'h0, w[31:24]};
        5'b111_00: return {{24{w[7]}},  w[7:0]};   5'b111_01: return {{24{w[15]}}, w[15:8]};
        5'b111_10: return {{24{w[23]}}, w[23:16]}; 5'b111_11: return {{24{w[31]}}, w[31:24]};
        5'b100_00: return {16'h0, w[15:0]};   5'b100_01: return {16'h0, w[23:8]};
        5'b100_10: return {16'h0, w[31:16]};  5'b100_11: return {24'h0, w[31:24]};
        5'b101_00: return {{16{w[15]}}, w[15:0]};  5'b101_01: return {{16{w[23]}}, w[23:8]};
        5'b101_10: return {{16{w[31]}}, w[31:16]}; default:   return {24'h0, w[31:24]};
      endcase
    endfunction
    // LSU load-result resolver: picks the record f16 lane conversion
    // (iof), the record narrow-int extension (ioi), the packed-buffer
    // narrow extract (nr) or the plain 32-bit word, in that priority.
    // iof/ioi are storageInputOutput16 record accesses (word-aligned,
    // one f32 lane per component); ioi reuses f_nx at the word's byte
    // lane {alane[2],2'b00} so esz/sign match the buffer path.
    function automatic logic [31:0] f_lres(
        input logic [63:0] beat, input logic [2:0] alane,
        input logic nr, input logic iof, input logic ioi,
        input logic [2:0] esz, input logic sx, input logic sn,
        input logic err = 1'b0);
      unique casez ({err, iof, ioi, nr})
        4'b1???: return 32'h0;
        4'b01??: return {16'h0, f_f32_f16(alane[2] ? beat[63:32] : beat[31:0])};
        4'b001?: return f_nx(beat, {alane[2], 2'b00}, esz, sn);
        4'b0001: return f_nx(beat, alane, esz, sx);
        default: return alane[2] ? beat[63:32] : beat[31:0];
      endcase
    endfunction
    // top walk frame (valid while ag_sp_q != 0)
    wire [2:0]  ag_top    = 3'(ag_sp_q - 4'd1);
    // words left in the value at the current RF row (row write enable)
    wire [15:0] ag_rem    = ag_lw_q - {ag_row_q, 2'b00};
    // W_AG1, matrix row in hand: byte step between columns
    // (column-major) or between a column's components (row-major)
    wire [15:0] ag_ms     = (ag_cm_q != 16'h0) ? ag_cm_q
                          : (ag_sc_q == APU_SH_SC_UNIFORM) ? 16'd16
                          : {11'h0, f_nc(ty_comps), 2'b00};
    wire [1:0]  rm_tag    = rm_data_i[31:30];
    wire [3:0]  rm_aux    = rm_data_i[29:26];
    wire [9:0]  rm_tid    = rm_data_i[25:16];
    wire [15:0] rm_idx    = rm_data_i[15:0];
    wire [15:0] iw_idx    = init_data_i[15:0];
    wire [3:0]  iw_sc     = init_data_i[19:16];
    wire [7:0]  iw_bi     = init_data_i[27:20];
    wire [3:0]  iw_fl     = init_data_i[31:28];   // APU_SH_VF_*
    wire [7:0]  iw_set    = init_data_i[39:32];
    wire [15:0] iw_bd     = {init_data_i[79:72], init_data_i[47:40]};
    wire [15:0] iw_off    = init_data_i[63:48];
    wire [15:0] mb_off    = memb_data_i[15:0];
    wire [15:0] mb_mst    = memb_data_i[31:16];
    // member row: {14'h0, ty[9:0], flags[7:0], mstride[15:0], off[15:0]}
    wire [9:0]  mb_ty     = memb_data_i[49:40];
    wire [7:0]  mb_fl     = memb_data_i[39:32];   // APU_SH_MF_*
    // member's word offset inside a value of its struct (logical image)
    wire [13:0] mb_woff   = memb_data_i[63:50];
    wire [14:0] blk_pc    = blk_data_i[14:0];
    wire        blk_ok    = blk_data_i[15];

    function automatic logic f_nan(input logic [31:0] w);
      f_nan = (w[30:23] == 8'hFF) && (w[22:0] != 0);
    endfunction
    function automatic logic f_inf(input logic [31:0] w);
      f_inf = (w[30:23] == 8'hFF) && (w[22:0] == 0);
    endfunction
    // §7d SFU coefficient block base for the current context: a running
    // core (xsub 1..4) uses its own block; wrapper steps and the
    // xnum-keyed epilogue (xsub 0/63) use the op's xnum block.
    function automatic int unsigned f_sfu_base();
      unique case (xsub_q)
        6'd1:  f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_EXP2_BASE;
        6'd2:  f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_LOG2_BASE;
        6'd3:  f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ATAN_BASE;
        6'd4:  f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_TRIG_BASE;
        default: unique case (xnum_q)
          7'd17: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ACOS_BASE;
          7'd19: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_SINH_BASE;
          7'd20: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_COSH_BASE;
          7'd21: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_TANH_BASE;
          7'd22: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ASINH_BASE;
          7'd23: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ACOSH_BASE;
          7'd24: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ATANH_BASE;
          7'd25: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_ATAN2_BASE;
          7'd27: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_EXP_BASE;
          7'd28: f_sfu_base = g6lc_apu_sfu_pkg::APU_SFU_LOG_BASE;
          default: f_sfu_base = 0;
        endcase
      endcase
    endfunction
    function automatic logic [2:0] f_nc(input logic [2:0] c);
      f_nc = (c == 0) ? 3'd1 : c;
    endfunction
    function automatic logic f_has_rty(input logic [15:0] o);
      unique case (o)
        // Opcode labels are generated from tools/shader/sh_opcodes.py
        // (gen_sh_opcodes.py); edit the table, not this list.
        // GEN-BEGIN sh_opcodes:result
        1,12,57,60,61,65,66,68,77,78,79,80,81,82,83,84,86,87,88,89,90,91,92,
        93,94,95,96,97,98,100,103,104,105,106,107,109,110,111,112,113,114,
        115,116,117,120,124,126,127,128,129,130,131,132,133,134,135,136,137,
        138,139,140,141,142,143,144,145,146,147,148,149,150,151,152,154,155,
        156,157,164,165,166,167,168,169,170,171,172,173,174,175,176,177,178,
        179,180,181,182,183,184,185,186,187,188,189,190,191,194,195,196,197,
        198,199,200,201,202,203,204,205,207,208,209,210,211,212,213,214,215,
        227,229,230,232,233,234,235,236,237,238,239,240,241,242,245,16'd333,
        16'd334,16'd335,16'd336,16'd337,16'd338,16'd339,16'd340,16'd341,
        16'd342,16'd343,16'd344,16'd345,16'd346,16'd347,16'd348,16'd349,
        16'd350,16'd351,16'd352,16'd353,16'd354,16'd355,16'd356,16'd357,
        16'd358,16'd359,16'd360,16'd361,16'd362,16'd363,16'd364,16'd365,
        16'd366,16'd400,16'd401,16'd402,16'd4431,16'd4450,16'd4451,16'd4452,
        16'd4453,16'd4454,16'd4455,16'd5110,16'd5111,16'd5381,16'd5631:
        // GEN-END
          f_has_rty = 1'b1;
        default: f_has_rty = 1'b0;
      endcase
    endfunction
    function automatic logic [2:0] f_nva(input logic [15:0] o);
      unique case (o)
        5364,5365: f_nva = 3'd0;
        // GEN-BEGIN sh_opcodes:nva0
        0,1,54,56,57,59,218,219,220,221,224,225,245,246,247,248,249,252,253,
        254,255,16'd333,16'd4416,16'd5380,16'd5381,16'd5630:
        // GEN-END
                 f_nva = 3'd0;
        // GEN-BEGIN sh_opcodes:nva1
        61,65,66,68,81,83,84,109,110,111,112,113,114,115,116,117,120,124,
        126,127,154,155,156,157,168,200,204,205,207,208,209,210,211,212,213,
        214,215,227,232,233,250,251,16'd334,16'd335,16'd336,16'd338,16'd339,
        16'd340,16'd342,16'd343,16'd344,16'd349,16'd350,16'd351,16'd352,
        16'd353,16'd354,16'd355,16'd356,16'd357,16'd358,16'd359,16'd360,
        16'd361,16'd362,16'd363,16'd364,16'd400,16'd5110,16'd5111:
        // GEN-END
                 f_nva = 3'd1;
        // GEN-BEGIN sh_opcodes:nva3
        60,78,88,99,169,202,203,230,16'd4453,16'd4454,16'd4455:
        // GEN-END
                 f_nva = 3'd3;
        // GEN-BEGIN sh_opcodes:nva4
        201:
        // GEN-END
                 f_nva = 3'd4;
        default: f_nva = 3'd2;
      endcase
    endfunction
    // Decode image masks in parallel with the fixed operand table. Only
    // words 4 and 5 can change the count, including gather's ConstOffset.
    wire [1:0] mask4 = {1'b0, ops_q[4][3]} + {1'b0, ops_q[4][0]};
    wire [1:0] mask5 = {1'b0, ops_q[5][3]} + {1'b0, ops_q[5][0]};
    wire [1:0] gather_mask = mask5 + {1'b0, ops_q[5][1]};
    wire wc_large = |wc_q[15:4];
    wire wc_gt5 = wc_large || wc_q[3] || (&wc_q[2:1]);
    wire wc_gt6 = wc_large || wc_q[3] || (&wc_q[2:0]);
    wire wc_gt7 = wc_large || wc_q[3];
    wire wc_gt8 = wc_large || (wc_q[3] && (|wc_q[2:0]));
    wire wc_eq7 = wc_gt6 && !wc_gt7;
    wire [2:0] construct_count = wc_q[2:0] - 3'd3;
    wire [2:0] ext_count = wc_q[2:0] - 3'd5;
    wire clustered_w = opc_q >= 16'd349 && opc_q <= 16'd364 && wc_eq7;
    logic [2:0] operand_count_w;
    st_e operand_next_w;
    always_comb begin
      unique case (opc_q)
        80: operand_count_w = wc_gt7 ? 3'd4 : construct_count;
        12: operand_count_w = wc_gt8 ? 3'd3 : wc_gt5 ? ext_count : 3'd0;
        95: operand_count_w = wc_gt6 ? 3'd3 : 3'd2;
        87,91: operand_count_w = wc_gt5 ? 3'd2 + {1'b0, mask4} : 3'd2;
        89,93: operand_count_w = wc_gt6 ? 3'd3 + {1'b0, mask5} : 3'd3;
        90,94: operand_count_w = wc_gt8 && ops_q[5][3] ? 3'd5 : 3'd4;
        92: operand_count_w = wc_gt6 && ops_q[4][3] ? 3'd4 : 3'd3;
        96,97: operand_count_w = wc_gt6 ? 3'd3 + {1'b0, gather_mask} : 3'd3;
        4431: operand_count_w = wc_eq7 ? 3'd3 : 3'd2;
        default: operand_count_w = clustered_w ? 3'd2 : f_nva(opc_q);
      endcase
    end
    assign operand_next_w = (operand_count_w != 0) ? W_RMI : W_RW0;

    // Decode the allowed image operands independently of the fault mux.
    // Explicit forms require Lod; 90/92/94 also allow ConstOffset.
    logic image_mask_fault;
    always_comb begin
      unique case (opc_q)
        87,91: image_mask_fault = wc_gt5 && (|ops_q[4][31:1]);
        89,93: image_mask_fault = wc_gt6 && (|ops_q[5][31:1]);
        88:    image_mask_fault = !wc_gt6 || ops_q[4] != 32'h2;
        90,94: image_mask_fault = !wc_gt7 || (ops_q[5] & ~32'h8) != 32'h2;
        92:    image_mask_fault = !wc_gt6 || (ops_q[4] & ~32'h8) != 32'h2;
        95:    image_mask_fault = wc_gt6 && (|(ops_q[4] & ~32'h2));
        96,97: image_mask_fault = wc_gt6 && (|(ops_q[5] & ~32'hB));
        98,105: image_mask_fault = wc_gt5 && (|ops_q[4]);
        99:    image_mask_fault = wc_q > 16'd4 && (|ops_q[3]);
        default: image_mask_fault = 1'b0;
      endcase
    end
    // TP3a-3b pick_nq: combinational replica of t_sched's round-robin wave
    // pick, evaluated on the CURRENT wfin_q/wbar_q (i.e. before the
    // instruction being decoded at W_F1 takes effect).  Returns the next
    // eligible wave index, or -1 when every live wave is finished/parked
    // (workgroup ending).  Used only to aim the observational lookahead
    // la_base_q at the predicted-next instruction; it does NOT steer the
    // live scheduler.
    // A136 flat split priority select for round-robin next wave (zero '%' modulo,
    // zero serial 16-iter loop -> drops 2,235 FO4 down to <= 8 FO4!)
    // A119 parallel Rank-0 / Rank-1 post-next wave picker (proven across all
    // 1,048,576 (elig, wave_q) pairs; eliminates serial f_pick_nq(f_pick_nq(wv)) = 42.8 -> <25 FO4!)
    logic [MaxWaves-1:0] nw_mask_q, p2_elig_q, p2_el2_q, p2_hiv_q, p2_hi2_q;
    int                  p2_pick_q;
    logic [15:0]         p2_pc_q;
    wire  [MaxWaves-1:0] p2_elig_w = nw_mask_q & ~wfin_q & ~wbar_q;
    logic [MaxWaves-1:0] p2_hiv_w;
    always_comb begin
      for (int w = 0; w < MaxWaves; w++)
        p2_hiv_w[w] = p2_elig_w[w] && (RL'(w) > wave_q);
    end
    function automatic int f_pick2_comb();
      logic          h1, h2, e1, e2;
      logic [RL-1:0] hi1, lo0, lo1;
      h1  = |p2_hiv_q;  h2 = |p2_hi2_q;
      e1  = |p2_elig_q; e2 = |p2_el2_q;
      hi1 = '0; lo0 = '0; lo1 = '0;
      for (int w = MaxWaves - 1; w >= 0; w--) begin
        if (p2_hi2_q[w])  hi1 = RL'(w);
        if (p2_elig_q[w]) lo0 = RL'(w);
        if (p2_el2_q[w])  lo1 = RL'(w);
      end
      if (!e1)     return -1;
      else if (h2) return int'(hi1);
      else if (h1) return int'(lo0);
      else if (e2) return int'(lo1);
      else         return int'(lo0);
    endfunction
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        nw_mask_q <= '0;
        p2_elig_q <= '0; p2_el2_q <= '0; p2_hiv_q <= '0; p2_hi2_q <= '0;
        p2_pick_q <= -1; p2_pc_q <= '0;
      end else begin
        for (int w = 0; w < MaxWaves; w++)
          nw_mask_q[w] <= (w < 32'(nwaves_q));
        p2_elig_q <= p2_elig_w;
        p2_el2_q  <= p2_elig_w & (p2_elig_w - {{(MaxWaves-1){1'b0}}, 1'b1});
        p2_hiv_q  <= p2_hiv_w;
        p2_hi2_q  <= p2_hiv_w  & (p2_hiv_w  - {{(MaxWaves-1){1'b0}}, 1'b1});
        p2_pick_q <= f_pick2_comb();
        p2_pc_q   <= pc_q[RL'(f_pick2_comb())];
      end
    end
    function automatic int f_pick2_nq(input logic [RL-1:0] wv);
      logic unused_wv;
      unused_wv = ^wv;
      return p2_pick_q;
    endfunction

    function automatic int f_pick_nq(input logic [RL-1:0] wv);
      logic [MaxWaves-1:0] elig, hi_v;
      logic                any_hi, any_lo;
      logic [RL-1:0]       sel_hi, sel_lo;
      any_hi = 1'b0; any_lo = 1'b0;
      sel_hi = '0;   sel_lo = '0;
      elig   = nw_mask_q & ~wfin_q & ~wbar_q;
      for (int w = 0; w < MaxWaves; w++)
        hi_v[w] = elig[w] && (RL'(w) > wv);
      for (int w = MaxWaves - 1; w >= 0; w--) begin
        if (hi_v[w]) begin sel_hi = RL'(w); any_hi = 1'b1; end
        if (elig[w]) begin sel_lo = RL'(w); any_lo = 1'b1; end
      end
      if (any_hi)      return int'(sel_hi);
      else if (any_lo) return int'(sel_lo);
      else             return -1;
    endfunction
    // Wave-40 Cut-2A: W_PRE is a pure 1-cycle bubble (its default arm is
    // only `st_q <= W_EX`) for every opcode NOT named by the explicit
    // W_PRE case below.  Those named opcodes do real pre-exec work —
    // operand-type lookups (W_OT0), operand-fault checks, ExtInst xnum
    // setup, and the composite movers (W_AK0/W_CM0/W_CC0/W_SL0/W_AL0/
    // W_NEXT).  f_pre_bypass returns 1 only for the bubble opcodes, so a
    // WavePipeEn=1 entry site can land straight at W_EX with identical
    // live state (W_PRE's default writes no register).
    function automatic logic f_pre_bypass(input logic [15:0] opc);
      case (opc)
        12, 61, 62, 63, 65, 66, 68, 80, 81, 82,
        91, 92, 93, 94,
        109, 110, 111, 112,
        113, 114, 115,
        142, 148,
        154, 155, 156, 157,
        169,
        170, 171, 172, 173, 174, 175, 176, 177, 178, 179,
        180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191,
        228,
        333, 336, 338, 342,
        349, 350, 351, 352, 353, 354, 355, 356, 357, 358, 359, 360, 361, 362, 363, 364,
        16'd4431, 16'd5110, 16'd5111:
          return 1'b0;
        default:
          return 1'b1;
      endcase
    endfunction
    // ops_q index that f_opid(o,k,·) reads — mirrors f_opid's layout
    // table exactly; the row cache is only written when every
    // decode-time operand-id read lands inside the streamed words, so
    // a stale ops_q tail can never resolve differently on a later hit.
    function automatic logic [3:0] f_opidx(input logic [15:0] o,
                                           input logic [2:0] k);
      unique case (o)
        16'd62, 16'd63, 16'd99, 16'd250, 16'd251:
          return {1'b0, k};
        16'd88, 16'd95:
          return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd3 : 4'd5;
        16'd89, 16'd90, 16'd93, 16'd94, 16'd96, 16'd97:
          return (k < 3'd3) ? ({1'b0, k} + 4'd2) : ({1'b0, k} + 4'd3);
        16'd87, 16'd91, 16'd92:
          return (k < 3'd2) ? ({1'b0, k} + 4'd2) : ({1'b0, k} + 4'd3);
        16'd105:
          return {1'b0, k} + 4'd2;
        16'd342:
          return 4'd4;
        16'd334, 16'd335, 16'd336, 16'd337, 16'd338, 16'd339, 16'd340,
        16'd341, 16'd343, 16'd344, 16'd345, 16'd346, 16'd347, 16'd348,
        16'd365, 16'd366, 16'd4431:
          return {1'b0, k} + 4'd3;
        16'd12,
        16'd349, 16'd350, 16'd351, 16'd352, 16'd353, 16'd354, 16'd355, 16'd356,
        16'd357, 16'd358, 16'd359, 16'd360, 16'd361, 16'd362, 16'd363, 16'd364:
          return {1'b0, k} + 4'd4;
        16'd228:
          return (k == 3'd0) ? 4'd0 : 4'd3;
        16'd230:
          return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd6 : 4'd7;
        16'd227, 16'd229, 16'd231, 16'd232, 16'd233, 16'd234, 16'd235,
        16'd236, 16'd237, 16'd238, 16'd239, 16'd240, 16'd241, 16'd242:
          return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd5 : 4'd6;
        default:
          return {1'b0, k} + 4'd2;
      endcase
    endfunction
    function automatic logic [31:0] f_opid(input logic [15:0] o,
                                           input logic [2:0] k,
                                           input logic [31:0] oq [OPB]);
      unique case (f_opidx(o, k))
        4'd0:  return oq[0];   4'd1:  return oq[1];
        4'd2:  return oq[2];   4'd3:  return oq[3];
        4'd4:  return oq[4];   4'd5:  return oq[5];
        4'd6:  return oq[6];   4'd7:  return oq[7];
        4'd8:  return oq[8];   4'd9:  return oq[9];
        4'd10: return oq[10];  default: return oq[11];
      endcase
    endfunction
    function automatic logic [9:0] f_opid10(input logic [15:0] o,
                                            input logic [5:0] k,
                                            input logic [31:0] oq [OPB]);
      f_opid10 = 10'(f_opid(o, k[2:0], oq));
    endfunction
    // row-write eligibility: the row has room for three operand slots
    // (nva <= 3), the result-id word ops_q[1] must be streamed (wc >= 3)
    // and every operand-id index f_opid can touch for k < nva must be
    // < wc-1.  Anything else keeps the long decode path forever.
    function automatic logic f_rowok(input logic [15:0] o,
                                     input logic [15:0] wc,
                                     input logic [2:0] nv);
      logic [3:0] m;
      m = 4'd0;
      if (nv > 3'd0) m = f_opidx(o, 3'd0);
      if (nv > 3'd1 && f_opidx(o, 3'd1) > m) m = f_opidx(o, 3'd1);
      if (nv > 3'd2 && f_opidx(o, 3'd2) > m) m = f_opidx(o, 3'd2);
      if (nv > 3'd3 && f_opidx(o, 3'd3) > m) m = f_opidx(o, 3'd3);
      if (nv > 3'd4 && f_opidx(o, 3'd4) > m) m = f_opidx(o, 3'd4);
      if (nv > 3'd5 && f_opidx(o, 3'd5) > m) m = f_opidx(o, 3'd5);
      f_rowok = (nv <= 3'd6) && (wc >= 16'd3) &&
                (16'(m) < wc - 16'd1);
    endfunction
    // Low-FO4 16-bit shift-add mip plane bytes: txm_pit_w * txm_hd_w (0 32x32 Mul!)
    function automatic logic [31:0] f_mul16_32_sa(input logic [31:0] a, input logic [15:0] b);
      logic [31:0] p0, p1, p2, p3, p4, p5, p6, p7;
      p0 = (b[0]  ? a               : 32'h0) + (b[1]  ? {a[30:0], 1'b0}  : 32'h0);
      p1 = (b[2]  ? {a[29:0], 2'b0} : 32'h0) + (b[3]  ? {a[28:0], 3'b0}  : 32'h0);
      p2 = (b[4]  ? {a[27:0], 4'b0} : 32'h0) + (b[5]  ? {a[26:0], 5'b0}  : 32'h0);
      p3 = (b[6]  ? {a[25:0], 6'b0} : 32'h0) + (b[7]  ? {a[24:0], 7'b0}  : 32'h0);
      p4 = (b[8]  ? {a[23:0], 8'b0} : 32'h0) + (b[9]  ? {a[22:0], 9'b0}  : 32'h0);
      p5 = (b[10] ? {a[21:0], 10'b0}: 32'h0) + (b[11] ? {a[20:0], 11'b0} : 32'h0);
      p6 = (b[12] ? {a[19:0], 12'b0}: 32'h0) + (b[13] ? {a[18:0], 13'b0} : 32'h0);
      p7 = (b[14] ? {a[17:0], 14'b0}: 32'h0) + (b[15] ? {a[16:0], 15'b0} : 32'h0);
      return ((p0 + p1) + (p2 + p3)) + ((p4 + p5) + (p6 + p7));
    endfunction
    // H-PT6 5-step constant-shift prefix mask (1<<w)-1 for w in 0..31:
    // zero case table, zero variable shifters, zero subtractors!
    function automatic logic [31:0] f_bf_mask32(input logic [4:0] w);
      logic [31:0] m;
      m = (w == 5'd0) ? 32'h0000_0000 : 32'h7FFF_FFFF;
      if (!w[4]) m = {16'h0, m[31:16]};
      if (!w[3]) m = {8'h0,  m[31:8]};
      if (!w[2]) m = {4'h0,  m[31:4]};
      if (!w[1]) m = {2'h0,  m[31:2]};
      if (!w[0]) m = {1'b0,  m[31:1]};
      return m;
    endfunction

    // H-PT6 width-matched 8-bit & 4-bit helpers (for 8-lane subgroup ops!)
    function automatic logic [2:0] f_ctz8(input logic [7:0] v);
      logic [3:0] s4; logic [1:0] s2; logic [2:0] r;
      r[2] = ~|v[3:0];  s4 = r[2] ? v[7:4] : v[3:0];
      r[1] = ~|s4[1:0]; s2 = r[1] ? s4[3:2] : s4[1:0];
      r[0] = ~s2[0];
      return r;
    endfunction

    function automatic logic [2:0] f_msb8(input logic [7:0] v);
      logic [3:0] s4; logic [1:0] s2; logic [2:0] r;
      r[2] = |v[7:4];  s4 = r[2] ? v[7:4] : v[3:0];
      r[1] = |s4[3:2]; s2 = r[1] ? s4[3:2] : s4[1:0];
      r[0] = s2[1];
      return r;
    endfunction

    function automatic logic [2:0] f_pop4(input logic [3:0] v);
      unique case (v)
        4'h0: return 3'd0;
        4'h1, 4'h2, 4'h4, 4'h8: return 3'd1;
        4'h3, 4'h5, 4'h6, 4'h9, 4'hA, 4'hC: return 3'd2;
        4'h7, 4'hB, 4'hD, 4'hE: return 3'd3;
        default: return 3'd4;
      endcase
    endfunction

    function automatic logic [3:0] f_pop8(input logic [7:0] v);
      return {1'b0, f_pop4(v[3:0])} + {1'b0, f_pop4(v[7:4])};
    endfunction

    // H-PT6 width-matched O(log2 32) binary trees for FindILsb / FindUMsb / FindSMsb
    function automatic logic [4:0] f_ctz32(input logic [31:0] v);
      logic [15:0] s16;
      logic [7:0]  s8;
      logic [3:0]  s4;
      logic [1:0]  s2;
      logic [4:0]  r;
      r[4] = ~|v[15:0];  s16 = r[4] ? v[31:16] : v[15:0];
      r[3] = ~|s16[7:0]; s8  = r[3] ? s16[15:8] : s16[7:0];
      r[2] = ~|s8[3:0];  s4  = r[2] ? s8[7:4]   : s8[3:0];
      r[1] = ~|s4[1:0];  s2  = r[1] ? s4[3:2]   : s4[1:0];
      r[0] = ~s2[0];
      return r;
    endfunction

    function automatic logic [4:0] f_msb32(input logic [31:0] v);
      logic [15:0] s16;
      logic [7:0]  s8;
      logic [3:0]  s4;
      logic [1:0]  s2;
      logic [4:0]  r;
      r[4] = |v[31:16];  s16 = r[4] ? v[31:16] : v[15:0];
      r[3] = |s16[15:8]; s8  = r[3] ? s16[15:8] : s16[7:0];
      r[2] = |s8[7:4];   s4  = r[2] ? s8[7:4]   : s8[3:0];
      r[1] = |s4[3:2];   s2  = r[1] ? s4[3:2]   : s4[1:0];
      r[0] = s2[1];
      return r;
    endfunction

    function automatic logic [31:0] f_u_bpp(input logic [15:0] u, input logic [4:0] bpp);
      unique case (bpp)
        5'd1:    return {16'h0, u};
        5'd2:    return {15'h0, u, 1'b0};
        5'd4:    return {14'h0, u, 2'b0};
        5'd8:    return {13'h0, u, 3'b0};
        5'd12:   return {13'h0, u, 3'b0} + {14'h0, u, 2'b0};
        5'd16:   return {12'h0, u, 4'b0};
        default: return {14'h0, u, 2'b0};
      endcase
    endfunction
    wire st_e ls_ret_w;

    // Low-FO4 17x9 shift-add trilinear weight multiply (eliminates 26x26 Mul in W_TXA1!)
    wire [16:0] txa_gw_w  = tx_gw_q[tx_gi_q[2:0]];
    wire [8:0]  txa_mw_w  = (tx_gm_q[tx_gi_q[2:0]] == 5'd1) ? {1'b0, tx_fw_q} : (9'd256 - {1'b0, tx_fw_q});
    wire [25:0] txa_mw_p0 = (txa_mw_w[0] ? {9'h0, txa_gw_w}       : 26'h0) + (txa_mw_w[1] ? {8'h0, txa_gw_w, 1'b0} : 26'h0);
    wire [25:0] txa_mw_p1 = (txa_mw_w[2] ? {7'h0, txa_gw_w, 2'b0} : 26'h0) + (txa_mw_w[3] ? {6'h0, txa_gw_w, 3'b0} : 26'h0);
    wire [25:0] txa_mw_p2 = (txa_mw_w[4] ? {5'h0, txa_gw_w, 4'b0} : 26'h0) + (txa_mw_w[5] ? {4'h0, txa_gw_w, 5'b0} : 26'h0);
    wire [25:0] txa_mw_p3 = (txa_mw_w[6] ? {3'h0, txa_gw_w, 6'b0} : 26'h0) + (txa_mw_w[7] ? {2'h0, txa_gw_w, 7'b0} : 26'h0);
    wire [25:0] txa_fw_prod_w = ((txa_mw_p0 + txa_mw_p1) + (txa_mw_p2 + txa_mw_p3)) +
                                (txa_mw_w[8] ? {1'h0, txa_gw_w, 8'b0} : 26'h0);

    // Low-FO4 17x16 shift-add bilinear weight multiply (eliminates 33x33 Mul in W_TXA1!)
    function automatic logic [32:0] f_mul17x16_sa(input logic [16:0] w, input logic [15:0] ch);
      logic [32:0] p0, p1, p2, p3, p4, p5, p6, p7;
      p0 = (ch[0]  ? {16'h0, w}        : 33'h0) + (ch[1]  ? {15'h0, w, 1'b0}  : 33'h0);
      p1 = (ch[2]  ? {14'h0, w, 2'b0}  : 33'h0) + (ch[3]  ? {13'h0, w, 3'b0}  : 33'h0);
      p2 = (ch[4]  ? {12'h0, w, 4'b0}  : 33'h0) + (ch[5]  ? {11'h0, w, 5'b0}  : 33'h0);
      p3 = (ch[6]  ? {10'h0, w, 6'b0}  : 33'h0) + (ch[7]  ? {9'h0,  w, 7'b0}  : 33'h0);
      p4 = (ch[8]  ? {8'h0,  w, 8'b0}  : 33'h0) + (ch[9]  ? {7'h0,  w, 9'b0}  : 33'h0);
      p5 = (ch[10] ? {6'h0,  w, 10'b0} : 33'h0) + (ch[11] ? {5'h0,  w, 11'b0} : 33'h0);
      p6 = (ch[12] ? {4'h0,  w, 12'b0} : 33'h0) + (ch[13] ? {3'h0,  w, 13'b0} : 33'h0);
      p7 = (ch[14] ? {2'h0,  w, 14'b0} : 33'h0) + (ch[15] ? {1'h0,  w, 15'b0} : 33'h0);
      return ((p0 + p1) + (p2 + p3)) + ((p4 + p5) + (p6 + p7));
    endfunction
    // 2-stage 17x8 shift-add helpers (< 16 FO4 per stage!)
    function automatic logic [24:0] f_mul17x8_sa(input logic [16:0] w, input logic [7:0] c8);
      logic [24:0] p0, p1, p2, p3;
      p0 = (c8[0] ? {8'h0, w}       : 25'h0) + (c8[1] ? {7'h0, w, 1'b0} : 25'h0);
      p1 = (c8[2] ? {6'h0, w, 2'b0} : 25'h0) + (c8[3] ? {5'h0, w, 3'b0} : 25'h0);
      p2 = (c8[4] ? {4'h0, w, 4'b0} : 25'h0) + (c8[5] ? {3'h0, w, 5'b0} : 25'h0);
      p3 = (c8[6] ? {2'h0, w, 6'b0} : 25'h0) + (c8[7] ? {1'h0, w, 7'b0} : 25'h0);
      return (p0 + p1) + (p2 + p3);
    endfunction
    function automatic logic [31:0] f_mul8_32_sa(input logic [31:0] a, input logic [7:0] b);
      logic [31:0] p0, p1, p2, p3;
      p0 = (b[0] ? a               : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
      p1 = (b[2] ? {a[29:0], 2'b0} : 32'h0) + (b[3] ? {a[28:0], 3'b0} : 32'h0);
      p2 = (b[4] ? {a[27:0], 4'b0} : 32'h0) + (b[5] ? {a[26:0], 5'b0} : 32'h0);
      p3 = (b[6] ? {a[25:0], 6'b0} : 32'h0) + (b[7] ? {a[24:0], 7'b0} : 32'h0);
      return (p0 + p1) + (p2 + p3);
    endfunction
    function automatic logic [31:0] f_mul2_32_sa(input logic [31:0] a, input logic [1:0] b);
      return (b[0] ? a : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
    endfunction
    function automatic logic [31:0] f_mul4_32_sa(input logic [31:0] a, input logic [3:0] b);
      logic [31:0] p0, p1;
      p0 = (b[0] ? a               : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
      p1 = (b[2] ? {a[29:0], 2'b0} : 32'h0) + (b[3] ? {a[28:0], 3'b0} : 32'h0);
      return p0 + p1;
    endfunction
    logic [24:0] txa_lo_q   [4];
    logic [24:0] txa_hi_q   [4];
    logic [32:0] txa_prod_q [4];

    // Capture halves in W_TXA and combine in W_TXA1A before W_TXA1B consumes them.
    wire [16:0] txa_gw_sel_w = txa_gw_w;
    wire        in_txa1_w    = (st_q == W_TXA) && !tx_gath_q && !tx_isint_q &&
                               !tx_isflt_q && !tx_dref_q;
    wire        in_txa1a_w   = (st_q == W_TXA1A);
    for (genvar gtc = 0; gtc < 4; gtc++) begin : gen_txa_pipe
      wire [7:0] cl = tx_ch_q[gtc][7:0];
      wire [7:0] ch = tx_ch_q[gtc][15:8];
      wire [24:0] lo_s0 = (cl[0] ? {8'h0, txa_gw_sel_w} : 25'h0) + (cl[1] ? {7'h0, txa_gw_sel_w, 1'b0} : 25'h0);
      wire [24:0] lo_s1 = (cl[2] ? {6'h0, txa_gw_sel_w, 2'b0} : 25'h0) + (cl[3] ? {5'h0, txa_gw_sel_w, 3'b0} : 25'h0);
      wire [24:0] lo_s2 = (cl[4] ? {4'h0, txa_gw_sel_w, 4'b0} : 25'h0) + (cl[5] ? {3'h0, txa_gw_sel_w, 5'b0} : 25'h0);
      wire [24:0] lo_s3 = (cl[6] ? {2'h0, txa_gw_sel_w, 6'b0} : 25'h0) + (cl[7] ? {1'h0, txa_gw_sel_w, 7'b0} : 25'h0);
      wire [24:0] lo_nx = (lo_s0 + lo_s1) + (lo_s2 + lo_s3);

      wire [24:0] hi_s0 = (ch[0] ? {8'h0, txa_gw_sel_w} : 25'h0) + (ch[1] ? {7'h0, txa_gw_sel_w, 1'b0} : 25'h0);
      wire [24:0] hi_s1 = (ch[2] ? {6'h0, txa_gw_sel_w, 2'b0} : 25'h0) + (ch[3] ? {5'h0, txa_gw_sel_w, 3'b0} : 25'h0);
      wire [24:0] hi_s2 = (ch[4] ? {4'h0, txa_gw_sel_w, 4'b0} : 25'h0) + (ch[5] ? {3'h0, txa_gw_sel_w, 5'b0} : 25'h0);
      wire [24:0] hi_s3 = (ch[6] ? {2'h0, txa_gw_sel_w, 6'b0} : 25'h0) + (ch[7] ? {1'h0, txa_gw_sel_w, 7'b0} : 25'h0);
      wire [24:0] hi_nx = (hi_s0 + hi_s1) + (hi_s2 + hi_s3);

      wire [32:0] pr_nx = {8'h0, txa_lo_q[gtc]} + {txa_hi_q[gtc], 8'h0};

      //pragma translate_off
      `ifndef SYNTHESIS
      assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_TXA1B |-> txa_prod_q[gtc] == 33'(txa_gw_w) * 33'(tx_ch_q[gtc]));
      `endif
      //pragma translate_on

      for (genvar gs = 0; gs < 3; gs++) begin : g_lh_s
        localparam int unsigned Lo = gs * 9;
        localparam int unsigned W  = (gs == 2) ? 7 : 9;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            txa_lo_q[gtc][Lo +: W] <= '0;
            txa_hi_q[gtc][Lo +: W] <= '0;
          end else if (in_txa1_w) begin
            txa_lo_q[gtc][Lo +: W] <= lo_nx[Lo +: W];
            txa_hi_q[gtc][Lo +: W] <= hi_nx[Lo +: W];
          end
        end
      end
      for (genvar gp = 0; gp < 4; gp++) begin : g_pr_s
        localparam int unsigned Lo = gp * 9;
        localparam int unsigned W  = (gp == 3) ? 6 : 9;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        txa_prod_q[gtc][Lo +: W] <= '0;
          else if (in_txa1a_w) txa_prod_q[gtc][Lo +: W] <= pr_nx[Lo +: W];
        end
      end
    end

    // Low-FO4 8-bit shift-add multiply: a * b[7:0] (0 Mul!)
    // 9-bit multiplicand: workgroup local size reaches 256
    function automatic logic [31:0] f_mul9_32(input logic [31:0] a, input logic [8:0] b);
      logic [31:0] s0, s1, s2, s3, s4;
      s0 = (b[0] ? a : 32'h0) + (b[1] ? {a[30:0], 1'b0} : 32'h0);
      s1 = (b[2] ? {a[29:0], 2'b0} : 32'h0) + (b[3] ? {a[28:0], 3'b0} : 32'h0);
      s2 = (b[4] ? {a[27:0], 4'b0} : 32'h0) + (b[5] ? {a[26:0], 5'b0} : 32'h0);
      s3 = (b[6] ? {a[25:0], 6'b0} : 32'h0) + (b[7] ? {a[24:0], 7'b0} : 32'h0);
      s4 = (b[8] ? {a[23:0], 8'b0} : 32'h0);
      return ((s0 + s1) + (s2 + s3)) + s4;
    endfunction

    // Sequential restoring divider state for rare non-power-of-two workgroup LocalSize
    logic [10:0] bid_q_q, bid_r_q;
    logic [8:0]  bid_d_q;              // divisor: local size reaches 256
    logic [3:0]  bid_i_q;
    logic        bid_ph_q;     // 0=div by lx_q, 1=div by ly_q
    logic [10:0] bid_lix_q, bid_liy_q, bid_liz_q;
    logic        bid_rdy_q;
    wire         bi_lx_p2_w = (lx_q != 9'd0) && ((lx_q & (lx_q - 9'd1)) == 9'd0);
    wire         bi_ly_p2_w = (ly_q != 9'd0) && ((ly_q & (ly_q - 9'd1)) == 9'd0);
    wire         bi_p2_w    = bi_lx_p2_w && bi_ly_p2_w;
    wire [6:0]   bi_lx_ctz_w = g6lc_apu_bitops_pkg::f_ctz64({55'h0, lx_q});
    wire [6:0]   bi_ly_ctz_w = g6lc_apu_bitops_pkg::f_ctz64({55'h0, ly_q});
    // ctz reaches 8 for local size 256 — needs bit 3, not just [2:0]
    wire [3:0]   bi_lx_sh_w  = bi_lx_ctz_w[3:0];
    wire [3:0]   bi_ly_sh_w  = bi_ly_ctz_w[3:0];

    // A134 + Tree 5 distributive record-stride bases + 8-lane constant LUTs
    // (eliminates 53.30 FO4 stride*inv + ls_o32_w chain in W_LS0!)
    function automatic logic [10:0] f_lane_str(input logic [1:0] kind, input logic [2:0] l);
      // kind: 0 = 144B, 1 = 160B, 2 = 176B
      unique case ({kind, l})
        {2'd0, 3'd0}: return 11'd0;    {2'd0, 3'd1}: return 11'd144;
        {2'd0, 3'd2}: return 11'd288;  {2'd0, 3'd3}: return 11'd432;
        {2'd0, 3'd4}: return 11'd576;  {2'd0, 3'd5}: return 11'd720;
        {2'd0, 3'd6}: return 11'd864;  {2'd0, 3'd7}: return 11'd1008;
        {2'd1, 3'd0}: return 11'd0;    {2'd1, 3'd1}: return 11'd160;
        {2'd1, 3'd2}: return 11'd320;  {2'd1, 3'd3}: return 11'd480;
        {2'd1, 3'd4}: return 11'd640;  {2'd1, 3'd5}: return 11'd800;
        {2'd1, 3'd6}: return 11'd960;  {2'd1, 3'd7}: return 11'd1120;
        {2'd2, 3'd0}: return 11'd0;    {2'd2, 3'd1}: return 11'd176;
        {2'd2, 3'd2}: return 11'd352;  {2'd2, 3'd3}: return 11'd528;
        {2'd2, 3'd4}: return 11'd704;  {2'd2, 3'd5}: return 11'd880;
        {2'd2, 3'd6}: return 11'd1056; default:      return 11'd1232;
      endcase
    endfunction

    logic [31:0] ls_wb_in_q, ls_wb_out_q, ls_wb_g_q;
    logic [31:0] ls_bsz_in_q, ls_bsz_out_q, ls_bsz_g_q;
    logic [31:0] ls_ro32_q;
    logic [10:0] ls_lstr_q;
    logic [15:0] aw_idx_q, aw_lw_q, aw_prod_q, aw_phi_q;
    // AWE2 shifts the upper byte product left by eight; only its low
    // eight bits contribute to the 16-bit aggregate offset.
    logic [15:0] aw_partial [2];
    for (genvar half = 0; half < 2; half++) begin : gen_aw_partial
      localparam int W = half == 0 ? 16 : 8;
      wire [7:0] a = aw_idx_q[8*half +: 8];
      wire [W-1:0] b = aw_lw_q[W-1:0];
      wire [W-1:0] pair_sum [4];
      for (genvar k = 0; k < 4; k++) begin : gen_pair
        assign pair_sum[k] = (a[2*k] ? b << (2*k) : '0) +
                             (a[2*k+1] ? b << (2*k+1) : '0);
      end
      wire [W-1:0] total = (pair_sum[0] + pair_sum[1]) + (pair_sum[2] + pair_sum[3]);
      assign aw_partial[half] = 16'(total);
    end
    logic [63:0] at_b64_q, at_c64_q;
    logic [VEC-1:0] fract_pass_q [LAN];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int l = 0; l < LAN; l++) fract_pass_q[l] <= '0;
      end else begin
        for (int l = 0; l < LAN; l++)
          for (int c = 0; c < VEC; c++)
            fract_pass_q[l][c] <= f_nan(va_q[0][l][c]) || (va_q[0][l][c][30:23] >= 8'd158);
      end
    end
    logic        tx_imp_lod_q, tx_lod2_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        tx_imp_lod_q <= 1'b0;
        tx_lod2_q    <= 1'b0;
      end else begin
        tx_imp_lod_q <= (opc_q == 16'd87 || opc_q == 16'd89 || opc_q == 16'd91 ||
                         opc_q == 16'd93 || opc_q == 16'd105 ||
                         (tx_bsl_q != 3'd0) ||
                         ((opc_q == 16'd96 || opc_q == 16'd97) && !tx_msk_q[1]));
        tx_lod2_q    <= (opc_q == 16'd88 || opc_q == 16'd92);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ls_wb_in_q   <= '0; ls_wb_out_q  <= '0; ls_wb_g_q   <= '0;
        ls_bsz_in_q  <= '0; ls_bsz_out_q <= '0; ls_bsz_g_q  <= '0;
      end else begin
        ls_wb_in_q   <= f_mul_rstr(wave_base_w, 1'b1, (gfx_q == APU_SH_GFX_FS));
        ls_wb_out_q  <= f_mul_ostr(wave_base_w);
        ls_wb_g_q    <= f_mul_gstr(wave_base_w);
        ls_bsz_in_q  <= f_mul_rstr(gcnt_q, 1'b1, (gfx_q == APU_SH_GFX_FS));
        ls_bsz_out_q <= f_mul_ostr(gcnt_q);
        ls_bsz_g_q   <= f_mul_gstr(gcnt_q);
      end
    end
    // Capture the invocation index with the local coordinates so the
    // vertex builtin doesn't cascade two adders in W_LSBI.
    logic [31:0] ls_inv_q;
    logic [7:0] ls_ge_q, ls_gt_q;
    logic ls_helper_q;
    logic        bi_p2_q;
    logic [3:0]  bi_lx_sh_q, bi_ly_sh_q;
    logic [8:0]  bi_lx_m1_q, bi_ly_m1_q;
    logic [16:0] bi_wg_x_q,  bi_wg_y_q,  bi_wg_z_q;
    logic [31:0] bi_gbase_x_q, bi_gbase_y_q, bi_gbase_z_q;
    logic [7:0]  ls_bi_id_q;
    logic [31:0] ls_lix_q, ls_liy_q, ls_liz_q;
    logic [31:0] ls_gid_x_q, ls_gid_y_q, ls_gid_z_q, ls_vidx_q;
    logic [31:0] bi_gbx_p_q [5], bi_gby_p_q [5], bi_gbz_p_q [5];
    logic [31:0] bi_gbx_q0_q, bi_gbx_q1_q, bi_gbx_q2_q, bi_gbx_s01_q, bi_gbx_s2_q;
    logic [31:0] bi_gby_q0_q, bi_gby_q1_q, bi_gby_q2_q, bi_gby_s01_q, bi_gby_s2_q;
    logic [31:0] bi_gbz_q0_q, bi_gbz_q1_q, bi_gbz_q2_q, bi_gbz_s01_q, bi_gbz_s2_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        bi_p2_q <= 1'b0; bi_lx_sh_q <= '0; bi_ly_sh_q <= '0;
        bi_lx_m1_q <= '0; bi_ly_m1_q <= '0;
        bi_wg_x_q <= '0; bi_wg_y_q <= '0; bi_wg_z_q <= '0;
        for (int i = 0; i < 5; i++) begin
          bi_gbx_p_q[i] <= '0; bi_gby_p_q[i] <= '0; bi_gbz_p_q[i] <= '0;
        end
        bi_gbx_q0_q <= '0; bi_gbx_q1_q <= '0; bi_gbx_q2_q <= '0; bi_gbx_s01_q <= '0; bi_gbx_s2_q <= '0;
        bi_gby_q0_q <= '0; bi_gby_q1_q <= '0; bi_gby_q2_q <= '0; bi_gby_s01_q <= '0; bi_gby_s2_q <= '0;
        bi_gbz_q0_q <= '0; bi_gbz_q1_q <= '0; bi_gbz_q2_q <= '0; bi_gbz_s01_q <= '0; bi_gbz_s2_q <= '0;
        bi_gbase_x_q <= '0; bi_gbase_y_q <= '0; bi_gbase_z_q <= '0;
        ls_gid_x_q <= '0; ls_gid_y_q <= '0; ls_gid_z_q <= '0; ls_vidx_q <= '0;
      end else begin
        if (st_q == W_LS0) begin
          ls_gid_x_q <= bi_gbase_x_q + bi_lix_cur_w;
          ls_gid_y_q <= bi_gbase_y_q + bi_liy_cur_w;
          ls_gid_z_q <= bi_gbase_z_q + bi_liz_cur_w;
          ls_vidx_q  <= vbase_q + bi_inv_cur_w;
        end
        bi_p2_q       <= bi_p2_w;
        bi_lx_sh_q    <= bi_lx_sh_w;
        bi_ly_sh_q    <= bi_ly_sh_w;
        bi_lx_m1_q    <= lx_q - 9'd1;
        bi_ly_m1_q    <= ly_q - 9'd1;
        bi_wg_x_q     <= {1'b0, wgx_q} + {1'b0, wbx_q};
        bi_wg_y_q     <= {1'b0, wgy_q} + {1'b0, wby_q};
        bi_wg_z_q     <= {1'b0, wgz_q} + {1'b0, wbz_q};
        bi_gbx_p_q[0] <= f_mul2_32_sa({15'h0, bi_wg_x_q},       lx_q[1:0]);
        bi_gbx_p_q[1] <= f_mul2_32_sa({13'h0, bi_wg_x_q, 2'h0}, lx_q[3:2]);
        bi_gbx_p_q[2] <= f_mul2_32_sa({11'h0, bi_wg_x_q, 4'h0}, lx_q[5:4]);
        bi_gbx_p_q[3] <= f_mul2_32_sa({ 9'h0, bi_wg_x_q, 6'h0}, lx_q[7:6]);
        bi_gbx_p_q[4] <= lx_q[8] ? {7'h0, bi_wg_x_q, 8'h0} : 32'h0;
        bi_gby_p_q[0] <= f_mul2_32_sa({15'h0, bi_wg_y_q},       ly_q[1:0]);
        bi_gby_p_q[1] <= f_mul2_32_sa({13'h0, bi_wg_y_q, 2'h0}, ly_q[3:2]);
        bi_gby_p_q[2] <= f_mul2_32_sa({11'h0, bi_wg_y_q, 4'h0}, ly_q[5:4]);
        bi_gby_p_q[3] <= f_mul2_32_sa({ 9'h0, bi_wg_y_q, 6'h0}, ly_q[7:6]);
        bi_gby_p_q[4] <= ly_q[8] ? {7'h0, bi_wg_y_q, 8'h0} : 32'h0;
        bi_gbz_p_q[0] <= f_mul2_32_sa({15'h0, bi_wg_z_q},       lz_q[1:0]);
        bi_gbz_p_q[1] <= f_mul2_32_sa({13'h0, bi_wg_z_q, 2'h0}, lz_q[3:2]);
        bi_gbz_p_q[2] <= f_mul2_32_sa({11'h0, bi_wg_z_q, 4'h0}, lz_q[5:4]);
        bi_gbz_p_q[3] <= f_mul2_32_sa({ 9'h0, bi_wg_z_q, 6'h0}, lz_q[7:6]);
        bi_gbz_p_q[4] <= lz_q[8] ? {7'h0, bi_wg_z_q, 8'h0} : 32'h0;
        bi_gbx_q0_q   <= bi_gbx_p_q[0] + bi_gbx_p_q[1]; bi_gbx_q1_q <= bi_gbx_p_q[2] + bi_gbx_p_q[3]; bi_gbx_q2_q <= bi_gbx_p_q[4];
        bi_gby_q0_q   <= bi_gby_p_q[0] + bi_gby_p_q[1]; bi_gby_q1_q <= bi_gby_p_q[2] + bi_gby_p_q[3]; bi_gby_q2_q <= bi_gby_p_q[4];
        bi_gbz_q0_q   <= bi_gbz_p_q[0] + bi_gbz_p_q[1]; bi_gbz_q1_q <= bi_gbz_p_q[2] + bi_gbz_p_q[3]; bi_gbz_q2_q <= bi_gbz_p_q[4];
        bi_gbx_s01_q  <= bi_gbx_q0_q + bi_gbx_q1_q; bi_gbx_s2_q <= bi_gbx_q2_q;
        bi_gby_s01_q  <= bi_gby_q0_q + bi_gby_q1_q; bi_gby_s2_q <= bi_gby_q2_q;
        bi_gbz_s01_q  <= bi_gbz_q0_q + bi_gbz_q1_q; bi_gbz_s2_q <= bi_gbz_q2_q;
        bi_gbase_x_q  <= bi_gbx_s01_q + bi_gbx_s2_q;
        bi_gbase_y_q  <= bi_gby_s01_q + bi_gby_s2_q;
        bi_gbase_z_q  <= bi_gbz_s01_q + bi_gbz_s2_q;
      end
    end

    wire [31:0] bi_inv_cur_w = wave_base_w + {28'h0, ls_lane_q};
    wire [31:0] bi_q0_cur_w  = bi_inv_cur_w >> bi_lx_sh_q;
    wire [31:0] bi_lix_cur_w = bi_p2_q ? (bi_inv_cur_w & {23'h0, bi_lx_m1_q}) : {21'h0, bid_lix_q};
    wire [31:0] bi_liy_cur_w = bi_p2_q ? (bi_q0_cur_w  & {23'h0, bi_ly_m1_q}) : {21'h0, bid_liy_q};
    wire [31:0] bi_liz_cur_w = bi_p2_q ? (bi_q0_cur_w  >> bi_ly_sh_q)         : {21'h0, bid_liz_q};

    // Constant 8-lane subgroup mask LUT (eliminates 4 variable shifters + 2 32b subtractors!)
    function automatic logic [7:0] f_sg_mask_lut(input logic [1:0] kind, input logic [2:0] l);
      unique case ({kind, l})
        {2'd0, 3'd0}: return 8'h01; {2'd0, 3'd1}: return 8'h02; {2'd0, 3'd2}: return 8'h04; {2'd0, 3'd3}: return 8'h08;
        {2'd0, 3'd4}: return 8'h10; {2'd0, 3'd5}: return 8'h20; {2'd0, 3'd6}: return 8'h40; {2'd0, 3'd7}: return 8'h80;
        {2'd1, 3'd0}: return 8'hFF; {2'd1, 3'd1}: return 8'hFE; {2'd1, 3'd2}: return 8'hFC; {2'd1, 3'd3}: return 8'hF8;
        {2'd1, 3'd4}: return 8'hF0; {2'd1, 3'd5}: return 8'hE0; {2'd1, 3'd6}: return 8'hC0; {2'd1, 3'd7}: return 8'h80;
        {2'd2, 3'd0}: return 8'hFE; {2'd2, 3'd1}: return 8'hFC; {2'd2, 3'd2}: return 8'hF8; {2'd2, 3'd3}: return 8'hF0;
        {2'd2, 3'd4}: return 8'hE0; {2'd2, 3'd5}: return 8'hC0; {2'd2, 3'd6}: return 8'h80; {2'd2, 3'd7}: return 8'h00;
        {2'd3, 3'd0}: return 8'h01; {2'd3, 3'd1}: return 8'h03; {2'd3, 3'd2}: return 8'h07; {2'd3, 3'd3}: return 8'h0F;
        {2'd3, 3'd4}: return 8'h1F; {2'd3, 3'd5}: return 8'h3F; {2'd3, 3'd6}: return 8'h7F; default:      return 8'hFF;
      endcase
    endfunction

    // Divider-free & multiplier-free builtin evaluator reading registered workgroup bases!
    function automatic logic [31:0] f_bi(
        input logic [7:0] bi, input logic [3:0] l, input logic [2:0] c);
      begin
        unique case (bi)
          APU_SH_BI_GID: unique case (c)
            0: f_bi = ls_gid_x_q;
            1: f_bi = ls_gid_y_q;
            2: f_bi = ls_gid_z_q;
            default: f_bi = 0; endcase
          APU_SH_BI_LID: unique case (c)
            0: f_bi = ls_lix_q; 1: f_bi = ls_liy_q; 2: f_bi = ls_liz_q;
            default: f_bi = 0; endcase
          APU_SH_BI_WGID: unique case (c)
            0: f_bi = {16'h0, bi_wg_x_q[15:0]};
            1: f_bi = {16'h0, bi_wg_y_q[15:0]};
            2: f_bi = {16'h0, bi_wg_z_q[15:0]};
            default: f_bi = 0; endcase
          APU_SH_BI_NUMWG: unique case (c)
            0: f_bi = {16'h0, nwgx_q}; 1: f_bi = {16'h0, gy_q};
            2: f_bi = {16'h0, gz_q}; default: f_bi = 0; endcase
          APU_SH_BI_WGSIZE: unique case (c)
            0: f_bi = {23'h0, lx_q}; 1: f_bi = {23'h0, ly_q};
            2: f_bi = {23'h0, lz_q}; default: f_bi = 0; endcase
          APU_SH_BI_LINDEX:        f_bi = (c == 0) ? ls_inv_q : 0;
          APU_SH_BI_VERTEXINDEX:   f_bi = (c == 0) ? ls_vidx_q : 0;
          APU_SH_BI_INSTANCEINDEX: f_bi = (c == 0) ? inst_q : 0;
          APU_SH_BI_FRONTFACING:   f_bi = (c == 0) ? {31'h0, frontf_q} : 0;
          APU_SH_BI_HELPER:        f_bi = (c == 0) ? {31'h0, ls_helper_q} : 0;
          APU_SH_BI_SUBGROUPSIZE:  f_bi = (c == 0) ? 32'(LAN) : 0;
          APU_SH_BI_NUMSUBGROUPS:  f_bi = (c == 0) ? 32'(nwaves_q) : 0;
          APU_SH_BI_SUBGROUPID:    f_bi = (c == 0) ? 32'(wave_q) : 0;
          APU_SH_BI_SUBGROUPLID:   f_bi = (c == 0) ? 32'(l) : 0;
          APU_SH_BI_SGEQMASK:      f_bi = (c == 0) ? {24'h0, ls_ge_q ^ ls_gt_q} : 0;
          APU_SH_BI_SGGEMASK:      f_bi = (c == 0) ? {24'h0, SubgroupMask & ls_ge_q} : 0;
          APU_SH_BI_SGGTMASK:      f_bi = (c == 0) ? {24'h0, SubgroupMask & ls_gt_q} : 0;
          APU_SH_BI_SGLEMASK:      f_bi = (c == 0) ? {24'h0, ~ls_gt_q} : 0;
          APU_SH_BI_SGLTMASK:      f_bi = (c == 0) ? {24'h0, ~ls_ge_q} : 0;
          APU_SH_BI_BASEVERTEX:    f_bi = (c == 0) ? base_vtx_q : 0;
          APU_SH_BI_BASEINSTANCE:  f_bi = (c == 0) ? base_inst_q : 0;
          APU_SH_BI_DRAWINDEX:     f_bi = (c == 0) ? {16'h0, draw_idx_q} : 0;
          APU_SH_BI_VIEWINDEX:     f_bi = (c == 0) ? {16'h0, view_idx_q} : 0;
          // Vulkan 1.4 Layer/ViewportIndex/Barycentric/MSAA/Tess/GS builtins
          APU_SH_BI_PRIMITIVEID:   f_bi = (c == 0) ? {16'h0, draw_idx_q} : 0;
          APU_SH_BI_INVOCATIONID:  f_bi = (c == 0) ? 32'(l) : 0;
          APU_SH_BI_LAYER:         f_bi = (c == 0) ? {16'h0, view_idx_q} : 0;
          APU_SH_BI_VIEWPORTINDEX: f_bi = 32'd0;
          APU_SH_BI_PATCHVERTICES: f_bi = (c == 0) ? 32'd3 : 0;
          APU_SH_BI_SAMPLEID:      f_bi = 32'd0;
          APU_SH_BI_SAMPLEPOS:     f_bi = (c < 2) ? 32'h3F000000 : 0; // (0.5, 0.5)
          APU_SH_BI_SAMPLEMASK:    f_bi = (c == 0) ? 32'h1 : 0;
          APU_SH_BI_BARYCOORD,
          APU_SH_BI_BARYCOORDNP:   f_bi = (c == 0) ? 32'h3F800000 : 0; // default (1,0,0) when no sideband
          default: f_bi = 0;
        endcase
      end
    endfunction
    // ---- §12.3 F5 descriptor resolution helpers ---------------------
    // D-BIND binding-row cache: {set,binding} -> {hit, row}; absent
    // bindings cache as count==0 rows so the directory walk runs once
    // per distinct key per dispatch
    function automatic logic [$bits(apu_sh_bindrow_t):0]
        f_rc(input logic [2:0] s, input logic [15:0] bd);
      f_rc = '0;
      for (int c = 0; c < APU_DESC_RC; c++)
        if (rc_v_q[c] && rc_key_q[c] == {bd, s})
          f_rc = {1'b1, rc_row_q[c]};
    endfunction
    // record cache: {set[2:0],binding,idx} -> {hit, record[255:0]};
    // invalidated at dispatch
    function automatic logic [256:0] f_dhit(input logic [2:0] s,
                                            input logic [15:0] bd,
                                            input logic [15:0] i);
      f_dhit = '0;
      for (int c = 0; c < APU_DESC_CACHE; c++)
        if (dc_v_q[c] &&
            dc_key_q[c] == {i, bd, s})
          f_dhit = {1'b1, dc_val_q[c]};
    endfunction
    // dynamic-offset table index: row.dynbase + element index,
    // saturating at the APU_DESC_DYN window
    function automatic logic [31:0] f_doff(input logic [2:0] s,
                                           input apu_sh_bindrow_t r,
                                           input logic [15:0] i);
      logic [31:0] di;
      begin
        di = 32'(r.dynbase) + 32'(i);
        f_doff = !r.dyn ? 32'h0 :
                 desc_i.dyn_off[s][di >= 32'(APU_DESC_DYN)
                                  ? 4'(APU_DESC_DYN-1) : di[3:0]];
      end
    endfunction
    // buffer descriptor kinds the LSU may execute (image/sampler
    // kinds write records but stay refused)
    function automatic logic f_buf_kind(input logic [7:0] k);
      f_buf_kind = k == 8'd6 || k == 8'd7 || k == 8'd8 || k == 8'd9;
    endfunction
    // ---- §12.3 C/5b texture helpers ----------------------------------
    // descriptor kind legality per opcode: 0 sampler, 1 combined,
    // 2 sampled, 3 storage
    function automatic logic f_tx_kind(input logic [15:0] o,
                                       input logic [7:0] k);
      unique case (o)
        // §12.3 texel-buffer: OpImageFetch reads UNIFORM_TEXEL_BUFFER(4)
        // (samplerBuffer/textureBuffer), OpImageRead reads
        // STORAGE_TEXEL_BUFFER(5) (imageBuffer) — folded into the image
        // record shape by f_bufview_rec before the shared fetch path
        16'd95:               f_tx_kind = k == 8'd1 || k == 8'd2 ||
                                     k == 8'd4;
        // G3a-ii: sampled/dref/proj/gather/query-lod all need a
        // combined or sampled-with-sampler record
        16'd87, 16'd88, 16'd89, 16'd90, 16'd91, 16'd92, 16'd93,
        16'd94, 16'd96, 16'd97, 16'd105:
                              f_tx_kind = k == 8'd1 || k == 8'd2;
        16'd98:               f_tx_kind = k == 8'd2 || k == 8'd3 ||
                                     k == 8'd5;
        // §12.3 texel-buffer: OpImageWrite stores to STORAGE_TEXEL_BUFFER(5)
        // (imageBuffer/iimageBuffer/uimageBuffer); uniform texel(4) is
        // read-only and stays rejected.  kind5 reaches here already folded
        // to a Wx1 image by f_bufview_rec, so the shared encode+store-beat
        // path writes base + index*bpp.
        16'd99:               f_tx_kind = k == 8'd3 || k == 8'd5;
        // OpImageTexelPointer: storage image(3) or storage texel buffer(5)
        // — the kind5 record is already folded to a Wx1 image by
        // f_bufview_rec so the pointer's absolute texel address is
        // base + index*bpp; uniform texel(4) stays rejected (read-only)
        16'd60:               f_tx_kind = k == 8'd3 || k == 8'd5;
        // §12.3 texel-buffer: OpImageQuerySize/Levels/SizeLod are valid on
        // every image kind incl. texel buffers (4/5).  f_bufview_rec has
        // already folded a kind4/5 record to a Wx1 image, so QuerySize
        // emits {texcount,1} — the scalar Dim=Buffer result type keeps
        // ncomp_q=1 and wbm_q commits texcount only; QueryLevels returns
        // the folded mips=1.  Kinds 6+ are non-image and stay refused.
        16'd103, 16'd104, 16'd106:
                              f_tx_kind = k <= 8'd5;
        default:              f_tx_kind = 1'b0;
      endcase
    endfunction
    // ops that consume the sampler record (filters, bias, lod clamps,
    // address modes, compareEnable/Op — G3a-ii added the dref, proj,
    // gather and query-lod forms)
    function automatic logic f_tx_smp(input logic [15:0] o);
      f_tx_smp = (o == 16'd87 || o == 16'd88 ||
                  (o >= 16'd89 && o <= 16'd94) ||
                  o == 16'd96 || o == 16'd97 || o == 16'd105);
    endfunction
    // §12.3 texel-buffer fetch: fold a UNIFORM/STORAGE_TEXEL_BUFFER record
    // {mh, esz=view_rng, kind|elok, texdid, …, eb} into the image-view
    // half the shared fetch path reads — a texel_count x 1 image whose
    // fmt is the buffer's device format id, one mip level, no array
    // layer.  The single gather point then lands at
    // base + index*bpp(texdid) with the byte-extent bound intact; the
    // sampler/swizzle words stay zero (fetch/read never sample).
    // width saturates at 16'hFFFF — the coord datapath is 16-bit, so a
    // larger view reports robust-zero past that index exactly like an
    // over-wide image does.
    function automatic logic [255:0] f_bufview_rec(
        input logic [255:0] r);
      logic [7:0]  did, bpp;
      logic [4:0]  sh;
      logic [31:0] tc;
      logic [15:0] w16;
      did = r[103:96];                 // word3 = device format id
      bpp = g6lc_apu_vn_pkg::APU_VN_IMG_BPP[did];
      unique case (bpp)
        8'd1:    sh = 5'd0;
        8'd2:    sh = 5'd1;
        8'd4:    sh = 5'd2;
        8'd8:    sh = 5'd3;
        default: sh = 5'd4;            // 16 (and any odd bpp -> /16)
      endcase
      tc  = r[63:32] >> sh;            // view_rng / bpp = texel count
      w16 = (tc > 32'd65535) ? 16'hFFFF : tc[15:0];
      f_bufview_rec = {r[255:224],               // eb byte offset
                       32'h0,                    // sampler w1 (unused)
                       32'h0,                    // sampler w0 (unused)
                       16'h0, 16'd1,             // swizzle, layers = 1
                       8'h01,                    // byte15: dims=0,mips=1
                       did,                      // byte14: fmt = texdid
                       16'd1,                    // bytes12-13: height = 1
                       w16,                      // bytes10-11: width
                       r[79:72], r[71:64],        // flags, kind @8-9
                       r[63:32],                 // extent = view_rng
                       r[31:0]};                 // base/mh
    endfunction
    // address-mode wrap: returns {border, coord[15:0]}; REPEAT=0,
    // MIRRORED_REPEAT=1, CLAMP_TO_EDGE=2, CLAMP_TO_BORDER=3
    function automatic logic [16:0] f_twrap(input logic signed [31:0] i,
                                            input logic [15:0] n,
                                            input logic [2:0] m);
      logic signed [31:0] mm, r;
      begin
        unique case (m)
          3'd0: begin                       // REPEAT
            r = i % $signed({16'h0, n});
            if (r < 0) r = r + $signed({16'h0, n});
            f_twrap = {1'b0, 16'(r)};
          end
          3'd1: begin                       // MIRRORED_REPEAT
            mm = i >= 0 ? i : -i - 32'sd1;
            r  = mm % $signed({17'h0, n, 1'b0});
            if (r >= $signed({16'h0, n})) r = 2 * $signed({16'h0, n})
                                              - 32'sd1 - r;
            f_twrap = {1'b0, 16'(r)};
          end
          3'd2: begin                       // CLAMP_TO_EDGE
            f_twrap = {1'b0, i < 0 ? 16'h0
                       : i >= $signed({16'h0, n})
                         ? n - 16'd1 : 16'(i)};
          end
          3'd4: begin                       // MIRROR_CLAMP_TO_EDGE (Vulkan 1.2/1.4)
            mm = (i < 0) ? -i - 32'sd1 : i;
            f_twrap = {1'b0, mm >= $signed({16'h0, n})
                       ? n - 16'd1 : 16'(mm)};
          end
          default: begin                    // CLAMP_TO_BORDER
            f_twrap = (i < 0 || i >= $signed({16'h0, n}))
                      ? {1'b1, 16'h0} : {1'b0, 16'(i)};
          end
        endcase
      end
    endfunction
    // VkCompareOp on two integer depths (ref vs texel): 0 NEVER,
    // 1 LESS, 2 EQUAL, 3 LESS_OR_EQUAL, 4 GREATER, 5 NOT_EQUAL,
    // 6 GREATER_OR_EQUAL, 7 ALWAYS — the comparison is ref OP texel
    function automatic logic f_dcmp(input logic [15:0] r,
                                    input logic [15:0] t,
                                    input logic [2:0] op);
      unique case (op)
        3'd0:    f_dcmp = 1'b0;
        3'd1:    f_dcmp = r <  t;
        3'd2:    f_dcmp = r == t;
        3'd3:    f_dcmp = r <= t;
        3'd4:    f_dcmp = r >  t;
        3'd5:    f_dcmp = r != t;
        3'd6:    f_dcmp = r >= t;
        default: f_dcmp = 1'b1;
      endcase
    endfunction
    // fp32 compare of the same predicate set (ref vs texel); NaN is
    // unordered — ordered predicates fail, NE succeeds (the fpnew CMP
    // NaN convention used by the 180..191 family)
    function automatic logic f_fcmp32(input logic [31:0] r,
                                      input logic [31:0] t,
                                      input logic [2:0] op);
      logic unr, eq, lt;
      begin
        unr = f_nan(r) || f_nan(t);
        eq  = ~unr & ((r == t) | ((r[30:0] == 0) & (t[30:0] == 0)));
        lt  = ~unr & ~eq &
              (r[31] != t[31] ? r[31]
                              : ((r[30:0] < t[30:0]) ^ r[31]));
        unique case (op)
          3'd0:    f_fcmp32 = 1'b0;
          3'd1:    f_fcmp32 = lt;
          3'd2:    f_fcmp32 = eq;
          3'd3:    f_fcmp32 = lt | eq;
          3'd4:    f_fcmp32 = ~unr & ~lt & ~eq;
          3'd5:    f_fcmp32 = ~eq;
          3'd6:    f_fcmp32 = ~unr & ~lt;
          default: f_fcmp32 = 1'b1;
        endcase
      end
    endfunction
    // exact IEEE-754 fp32 -> fp64 widening (OpFConvert 32->64)
    function automatic logic [63:0] f_f32_f64(input logic [31:0] f);
      logic        s;
      logic [7:0]  e;
      logic [22:0] m;
      logic [10:0] de;
      logic [51:0] dm;
      logic [4:0]  lz;
      s = f[31]; e = f[30:23]; m = f[22:0];
      if (e == 8'hFF) begin
        // Inf or quiet NaN preserving payload
        return {s, 11'h7FF, (m != 23'h0) ? {1'b1, m[21:0], 29'h0} : 52'h0};
      end else if (e == 8'h00) begin
        if (m == 23'h0) return {s, 63'h0};
        // Subnormal f32 -> normal f64
        lz = 5'd0;
        for (int k = 22; k >= 0; k--)
          if (m[k] && lz == 5'd0) lz = 5'(22 - k);
        de = 11'd896 - {6'h0, lz};
        dm = {m << (lz + 5'd1), 29'h0};
        return {s, de, dm};
      end else begin
        return {s, {3'h0, e} + 11'd896, m, 29'h0};
      end
    endfunction

    // exact IEEE-754 fp64 -> fp32 narrowing with round-to-nearest-even (OpFConvert 64->32)
    function automatic logic [31:0] f_f64_f32(input logic [63:0] d);
      logic        s, g, r, st, inc;
      logic [10:0] e;
      logic [51:0] m;
      logic signed [12:0] ue;
      logic [24:0] fm;
      logic [22:0] rm;
      logic [7:0]  fe;
      s = d[63]; e = d[62:52]; m = d[51:0];
      if (e == 11'h7FF) begin
        return {s, 8'hFF, (m != 52'h0) ? {1'b1, m[50:29]} : 23'h0};
      end else if (e == 11'h000) begin
        return {s, 31'h0};
      end
      ue = $signed({2'b0, e}) - 13'sd896;
      if (ue >= 13'sd255) begin
        return {s, 8'hFF, 23'h0}; // overflow -> Inf
      end else if (ue <= 13'sd0) begin
        // Subnormal / underflow to zero
        if (ue < -13'sd24) return {s, 31'h0};
        begin
          logic [4:0] sh;
          logic [53:0] full_m;
          sh     = 5'(1 - ue);
          full_m = {1'b1, m, 1'b0} >> sh;
          rm     = full_m[52:30];
          g      = full_m[29];
          st     = (|full_m[28:0]);
          inc    = g && (st || rm[0]);
          fm     = {2'b0, rm} + {24'h0, inc};
          return fm[23] ? {s, 8'h01, 23'h0} : {s, 8'h00, fm[22:0]};
        end
      end else begin
        rm  = m[51:29];
        g   = m[28];
        r   = m[27];
        st  = (|m[26:0]);
        inc = g && (r || st || rm[0]);
        fm  = {2'b0, rm} + {24'h0, inc};
        fe  = ue[7:0] + {7'h0, fm[23]};
        return (fe == 8'hFF) ? {s, 8'hFF, 23'h0} : {s, fe, fm[22:0]};
      end
    endfunction

    // exact fp16 -> fp32 widening (every fp16 is fp32-representable)
    function automatic logic [31:0] f_f16_f32(input logic [15:0] h);
      logic [4:0]  e;
      logic [9:0]  m;
      logic [7:0]  ae;
      logic [4:0]  sh;
      logic        found;
      begin
        e = h[14:10]; m = h[9:0];
        if (e == 5'h1F)
          f_f16_f32 = {h[15], 8'hFF, 10'(m), 13'h0};
        else if (e == 0) begin
          if (m == 0) f_f16_f32 = {h[15], 31'h0};
          else begin
            // subnormal: normalize into fp32 (exact)
            ae = 8'd112;                    // 127 - 15 bias walk (m[9]=1 -> 2^-15 -> exp=112)
            sh = 0;
            found = 1'b0;
            for (int i = 9; i >= 0; i--)
              if (m[i] && !found) begin sh = 5'(9 - i); found = 1'b1; end
            ae = ae - {3'h0, sh};
            f_f16_f32 = {h[15], ae, 10'(m << (sh + 1)), 13'h0};
          end
        end else
          f_f16_f32 = {h[15], 8'(e + 8'd112), m, 13'h0};
      end
    endfunction
    // fp32 -> fp16 round-nearest-even (storage write path); overflow
    // saturates to inf, nan/inf preserved
    function automatic logic [15:0] f_f32_f16(input logic [31:0] f);
      logic [7:0]   fe;
      logic [23:0]  mn;
      logic [63:0]  fmn, rem;
      logic [5:0]   sh;
      logic [63:0]  r;
      logic         up;
      logic [15:0]  rn;
      begin
        fe = f[30:23];
        mn = {1'b1, f[22:0]};
        if (fe == 8'hFF)
          f_f32_f16 = {f[31], 5'h1F,
                       f[22:0] != 0 ? 10'h200 : 10'h0};
        else if (fe == 8'h00)
          f_f32_f16 = {f[31], 15'h0};   // fp32 subnormal < fp16 min
        else if (fe >= 8'd143)          // e16 >= 31 -> inf
          f_f32_f16 = {f[31], 5'h1F, 10'h0};
        else if (fe >= 8'd113) begin    // fp16 normal: e16 = fe-112
          rn = {f[31], 5'(fe - 8'd112), f[22:13]};
          up = f[12] && (|f[11:0] || f[13]);
          f_f32_f16 = up ? rn + 16'd1 : rn;
        end else begin                 // fp16 subnormal (or underflow)
          sh  = 6'(8'd126 - fe);        // 14..125; >30 always 0
          if (sh > 6'd30) begin
            f_f32_f16 = {f[31], 15'h0};
          end else begin
            fmn = {40'h0, mn};
            r   = fmn >> sh;
            rem = fmn & ((64'h1 << sh) - 64'h1);
            up  = rem > (64'h1 << (sh - 1)) ||
                  (rem == (64'h1 << (sh - 1)) && r[0]);
            if (up) r = r + 64'd1;
            // r now holds the fp16 significand bits; a carry to bit10
            // lands on the smallest normal which is also correct
            f_f32_f16 = {f[31], 15'(r)};
          end
        end
      end
    endfunction
    // border colour — the sampler record carries the raw VkBorderColor
    // enum: FLOAT_TRANSPARENT_BLACK(0), INT_TRANSPARENT_BLACK(1),
    // FLOAT_OPAQUE_BLACK(2), INT_OPAQUE_BLACK(3), FLOAT_OPAQUE_WHITE(4),
    // INT_OPAQUE_WHITE(5), UINT_* (6..8, out of the 3-bit field's reach on
    // the float path).  FLOAT_* and INT_* share the same numerals once
    // normalised, so one table serves both on UNORM/float.
    function automatic logic [15:0] f_bord16(input logic [2:0] b,
                                             input logic [2:0] c);
      f_bord16 = (b == 3'd4 || b == 3'd5) ? 16'hFFFF   // opaque white
               : (b == 3'd2 || b == 3'd3) ? (c == 3 ? 16'hFFFF : 16'h0)
               : 16'h0;                               // transparent
    endfunction
    function automatic logic [31:0] f_bord32(input logic [2:0] b,
                                             input logic [2:0] c);
      f_bord32 = (b == 3'd4 || b == 3'd5) ? 32'h3F80_0000
               : (b == 3'd2 || b == 3'd3) ? (c == 3 ? 32'h3F80_0000
                                                  : 32'h0)
               : 32'h0;
    endfunction
    // clamp fp32 to [0,1] for UNORM/sRGB store encode (NaN -> 0)
    function automatic logic [31:0] f_f01(input logic [31:0] f);
      f_f01 = (f[31] || ((&f[30:23]) && (|f[22:0])))
              ? 32'h0
              : (f[30] || (&f[29:23])) ? 32'h3F80_0000 : f;
    endfunction
    // VkComponentSwizzle select: 0 identity, 1 zero, 2 one, 3..6 RGBA
    function automatic logic [2:0] f_swz(input logic [11:0] s,
                                         input logic [1:0] c);
      logic [2:0] w;
      begin
        w = 3'(s >> (3 * c));
        f_swz = (w == 3'd0) ? 3'(3 + c) : w;
      end
    endfunction
    // VkComponentMapping applies ONLY to sampled images —
    // COMBINED_IMAGE_SAMPLER(1)/SAMPLED_IMAGE(2).  Storage images (3)
    // and texel buffers (4/5) take no automatic swizzle: the record may
    // carry a non-identity swz word yet the access must ignore it
    // (Vulkan spec + lavapipe; imgcopy_swz divergence probe).  Gating
    // the field to zero makes f_swz return the identity select.
    wire [11:0] tx_swz_eff = (tx_rec_q[71:64] == 8'd1 ||
                             tx_rec_q[71:64] == 8'd2)
                            ? tx_rec_q[155:144] : 12'h0;
    // unit operand source: {cmode[1:0], src[4:0]} → 32-bit operand
    localparam logic [4:0] S_V0 = 0, S_V1 = 1, S_V2 = 2, S_V3 = 3,
                         S_T0 = 4, S_T1 = 5, S_T2 = 6,
                         S_ONE = 7, S_TWO = 8, S_THREE = 9,
                         S_NEG2 = 10, S_ZERO = 11, S_HALF = 12,
                         S_MA = 13, S_MB = 14,         // §7c mat cols
                         S_TX = 15,                    // 5b tex staging
                         S_VDA = 16, S_VDB = 17,       // G2b quad-lane
                         S_AT0 = 18, S_AT1 = 19,       // |t0|,|t1|
                         S_N127 = 20,                  // -127.0f
                         S_DT0 = 21, S_DT1 = 22,       // G3a-i det temps
                         S_DT2 = 23, S_DT3 = 24,
                         S_DR0 = 25, S_DR1 = 26,       // G3a-i inv cols
                         S_DR2 = 27, S_DR3 = 28,
                         S_XK = 29,                    // xk_q literal
                         S_NEG1 = 30,                  // -1.0f
                         S_SFC = 31;                   // §7d SFU coef[base+dx]
    // xk_q: per-extinst literal operand (pack scale factors, etc.),
    // latched at dispatch before the microsequence runs
    logic [31:0]  xk_q;
    // quad-lane remap for derivative ops (G2b): quads are lanes
    // {4k..4k+3} of a wave; sel = 0 self, 1 l|1, 2 l&~1, 3 l|2,
    // 4 l&~2, 5 quad base, 6 base+1, 7 base+2
    function automatic logic [3:0] f_dl(input logic [3:0] l,
                                        input logic [2:0] s);
      logic [3:0] q;
      begin
        q = l & 4'hC;
        unique case (s)
          3'd1:    f_dl = l | 4'd1;
          3'd2:    f_dl = l & 4'hE;
          3'd3:    f_dl = l | 4'd2;
          3'd4:    f_dl = l & 4'hD;
          3'd5:    f_dl = q;
          3'd6:    f_dl = q | 4'd1;
          default: f_dl = q | 4'd2;
        endcase
      end
    endfunction
    function automatic logic [31:0] f_src(input logic [6:0] s,
                                          input logic [3:0] l,
                                          input logic [2:0] c,
                                          input logic [1:0] ci = 0);
      logic [2:0] cc;
      begin
        unique case (s[6:5])
          2'd1: cc = 3'd0;                    // broadcast comp0
          2'd2: cc = jrev_q ? 3'(ncomp_q - 3'd1 - {2'b0, tc_q})
                            : {2'b0, tc_q};   // iterate comp (rev for dot)
          2'd3: cc = {1'b0, ci};              // G3a-i: per-slot comp
          default: cc = c;                    // per-unit comp
        endcase
        unique case (s[4:0])
          S_V0:    f_src = va_q[0][l][cc];
          S_V1:    f_src = va_q[1][l][cc];
          S_V2:    f_src = va_q[2][l][cc];
          S_V3:    f_src = va_q[3][l][cc];
          // Broadcast the source, retaining a separate prefix per destination.
          S_T0:    f_src = sg_fold_q ? t0_q[sg_src_q][cc] : t0_q[l][cc];
          S_T1:    f_src = t1_q[l][cc];
          S_T2:    f_src = t2_q[l][cc];
          S_MA:    f_src = ma_q[l][cc];
          S_MB:    f_src = mb_q[l][cc];
          S_DT0:   f_src = dtm_q[0][l][cc];
          S_DT1:   f_src = dtm_q[1][l][cc];
          S_DT2:   f_src = dtm_q[2][l][cc];
          S_DT3:   f_src = dtm_q[3][l][cc];
          S_DR0:   f_src = dres_q[0][l][cc];
          S_DR1:   f_src = dres_q[1][l][cc];
          S_DR2:   f_src = dres_q[2][l][cc];
          S_DR3:   f_src = dres_q[3][l][cc];
          S_TX:    f_src = txfa_q[cc];
          // G2b: quad-lane derivative operands read the remapped lane
          // of operand slot dva_q; an inactive source lane reads 0
          S_VDA:   f_src = act_w[f_dl(l, dla_q)]
                           ? va_q[dva_q][f_dl(l, dla_q)][cc] : 32'h0;
          S_VDB:   f_src = act_w[f_dl(l, dlb_q)]
                           ? va_q[dva_q][f_dl(l, dlb_q)][cc] : 32'h0;
          S_AT0:   f_src = {1'b0, t0_q[l][cc][30:0]};
          S_AT1:   f_src = {1'b0, t1_q[l][cc][30:0]};
          S_N127:  f_src = 32'hC2FE_0000;
          S_ONE:   f_src = 32'h3F80_0000;
          S_TWO:   f_src = 32'h4000_0000;
          S_THREE: f_src = 32'h4040_0000;
          S_NEG2:  f_src = 32'hC000_0000;
          S_HALF:  f_src = 32'h3F00_0000;
          S_NEG1:  f_src = 32'hBF80_0000;
          S_XK:    f_src = xk_q;
          // §7d: SFU coefficient ROM (generated g6lc_apu_sfu_pkg); the
          // block base comes from the running core (xsub 1..4) or, in
          // wrapper/epilogue context, from the op's own xnum block.
          S_SFC:   f_src = g6lc_apu_sfu_pkg::APU_SFU_COEF
                           [f_sfu_base() + 9'(jdtx_q)];
          default: f_src = 32'h0;
        endcase
      end
    endfunction
    // matrix-access column/comps bounds — nets declared ahead of ls_adv
    // (slang requires declaration-before-use; the continuous assigns
    //  stay with the matrix-address block below)
    wire [2:0]  ls_ccn;
    wire [2:0]  ls_ccl;
    // plain-mode word bound: a >32-bit scalar (f64/i64/u64) occupies two
    // register/scratch words though ncomp_q==1 — the component*4 stride
    // would drop the high word.  Restricted to OpLoad/OpStore scalar
    // results so OpCopyMemory/atomics/ExtInst (which share ls_adv but
    // carry no fresh 64-bit type) keep ncomp_q.  Mirrors the model's
    // lsu_nw and wbm_res's rsz/4 floor; equals ncomp_q otherwise.
    // assign stays with the ls_ccn block below.
    wire [4:0]  ls_mw;
    // unit job descriptor: jmode 0=fma-vec,1=dsq,2=cvt,3=nc;
    // ac/bc/cc2 = per-slot comp for cmode==3 operands (G3a-i)
    // Load/store cursor advance: next word, next lane, or the exit of
    // the access.  Called from W_LSA and, to save a cycle per word,
    // directly from the states that complete an access.
    task automatic ls_adv();
            if (ls_agg_q) begin
              // aggregate row — (lane, word) order over the ag_k_q
              // words of this RF row; then flush (load) or retire
              if (lcc_q + 1 < ag_k_q) begin
                lcc_q <= lcc_q + 1; st_q <= W_LS0;
              end else if (ls_lane_q + 1 < LAN) begin
                lcc_q <= '0; ls_lane_q <= ls_lane_q + 1;
                st_q <= W_LS0;
              end else begin
                lcc_q <= '0; ls_lane_q <= '0;
                st_q <= ls_store_q ? W_AGR : W_AGF;
              end
            end else if (!ls_mat_q) begin
              if (ls_comp_q + 1 < ls_mw) begin
                ls_comp_q <= ls_comp_q + 1; st_q <= W_LS0;
              end else if (ls_lane_q + 1 < LAN) begin
                ls_comp_q <= '0; ls_lane_q <= ls_lane_q + 1;
                st_q <= W_LS0;
              end else begin
                ls_comp_q <= '0; ls_lane_q <= '0;
                st_q <= ls_ret_w;
              end
            end else begin
              // matrix access — (column, lane, comp) order: the RF row
              // for a column is complete when the last lane's last comp
              // of that column retires, and is flushed (load) or the
              // next column staged (store) at that boundary.
              ls_comp_q <= ls_comp_q + 1;
              if (lcc_q + 1 < ls_ccn) begin
                lcc_q <= lcc_q + 1; st_q <= W_LS0;
              end else if (ls_lane_q + 1 < LAN) begin
                lcc_q <= '0; ls_lane_q <= ls_lane_q + 1;
                st_q <= W_LS0;
              end else if (!ls_store_q) begin
                st_q <= W_MLF;          // flush column lrc_q row
              end else if (lrc_q + 1 >= ls_ccl) begin
                lcc_q <= '0; ls_lane_q <= '0; ls_comp_q <= '0;
                st_q <= W_NEXT;
              end else begin
                lcc_q <= '0; ls_lane_q <= '0; lrc_q <= lrc_q + 1;
                st_q <= (otag_q[1] == APU_SH_RT_CONST)
                        ? W_LS0 : W_SMR0;
              end
            end
    endtask
    // SP2: the scheduler pick, shared by W_SCHED (every other entry
    // into it) and W_NEXT's non-budget branch — W_NEXT absorbs the
    // pick so the usual W_NEXT -> W_SCHED cycle disappears.
    task automatic t_sched();
      int pick, first, w;
      logic any_live;
      // A store between two atomic instructions must be visible.
      at_fwd_v_q <= 1'b0;
      pick = -1; first = -1; any_live = 1'b0;
      for (int i = 1; i <= MaxWaves; i++) begin
        w = (32'(wave_q) + i) % MaxWaves;
        if (pick < 0 && w < 32'(nwaves_q) &&
            !wfin_q[w] && !wbar_q[w])
          pick = w;
      end
      for (w = 0; w < MaxWaves; w++)
        if (w < 32'(nwaves_q) && !wfin_q[w]) begin
          any_live = 1'b1;
          if (first < 0) first = w;
        end
      if (pick >= 0) begin
        if (pick != 32'(wave_q)) wsw_q <= wsw_q + 1;
        wave_q <= RL'(pick); st_q <= W_F0;
      end else if (!any_live) begin
        st_q <= W_EOW;
      end else begin
        // every live wave is parked at the barrier → release
        // them together; the lowest lane continues first.
        wbar_q <= '0;
        if (first != 32'(wave_q)) wsw_q <= wsw_q + 1;
        wave_q <= RL'(first); st_q <= W_F0;
      end
    endtask
    task automatic jset(input logic [1:0] jm, input logic [4:0] xo,
                        input logic [6:0] a, b, c,
                        input logic [2:0] dst, input logic dot,
                        input st_e ret, input logic uccc = 1'b0,
                        input logic rev = 1'b0,
                        input logic [1:0] ac = 0, bc = 0, cc2 = 0,
                        input logic neg = 1'b0, input logic [3:0] dx = 0);
      jmode_q <= jm; xop_q <= xo; ja_q <= a; jb_q <= b; jc_q <= c;
      jdst_q <= dst; jdot_q <= dot; tc_q <= '0; ret_q <= ret;
      jucc_q <= uccc; jrev_q <= rev;
      jca_q <= ac; jcb_q <= bc; jcc_q <= cc2; jneg_q <= neg;
      jdtx_q <= dx;
      fu_got_q <= '0; fu_dn_q <= '0;
      dq_got_q <= '0; dq_dn_q <= '0;
      cv_got_q <= '0; cv_dn_q <= '0;
      nc_got_q <= '0; nc_dn_q <= '0;
      st_q <= (jm == 0) ? W_FU0 : (jm == 1) ? W_DQ0
              : (jm == 2) ? W_CVT0 : W_NC0;
    endtask

    // scalar-64 ALU dispatch (g6lc_apu_alu64): wb_q is cleared — the
    // lane-serial W_A640/W_A641 pair fills words 0-1 per active lane;
    // `mask` is 4'b0011 for value ops (i64/u64/f64) and 4'b0001 for the
    // bool-result compares.  wb2_q is cleared: the result is one row.
    task automatic a64_go(input logic [3:0] mask);
      wb_q <= '0;
      wbm_q <= mask;
      wb2_q <= 1'b0;
      a64_lane_q <= 3'd0;
      st_q <= W_A640;
    endtask

    wire [2:0] sg_mask_w = va_q[1][0][0][2:0] - 3'd1;
    function automatic logic sg_accept(input logic [2:0] lane);
      case (ops_q[3][1:0])
        2'd1: return sg_src_q <= lane;
        2'd2: return sg_src_q < lane;
        2'd3: return ((sg_src_q ^ lane) & ~sg_mask_w) == 0;
        default: return 1'b1;
      endcase
    endfunction

    // write unit result into dst register for lane l comp c;
    // G3a-i dsts 4/5 write the DM temp/result banks at jdtx_q
    // ({reg[3:2],comp[1:0]}) — the comp arg is ignored for those
    task automatic jstore(input logic [2:0] dst, input logic [3:0] l,
                          input logic [2:0] c, input logic [31:0] v);
      unique case (dst)
        3'd0: wb_q[l][c] <= v;
        3'd1: t0_q[l][c] <= v;
        3'd2: if (!sg_fold_q || sg_accept(l[2:0])) t1_q[l][c] <= v;
        3'd3: t2_q[l][c] <= v;
        3'd4: dtm_q[jdtx_q[3:2]][l][jdtx_q[1:0]] <= v;
        default: dres_q[jdtx_q[3:2]][l][jdtx_q[1:0]] <= v;
      endcase
    endtask

    // ---------------------------------------------------------------
    // §7d SFU micro-sequences (GLSL.std.450 13..30 + implicit-LOD λ).
    // Four shared cores run over the existing FMA/DIV-SQRT/CAST/NC
    // units with t0..t2 scratch; dres banks carry context words:
    //   xsub 1  exp2:  va0=x  → t0 = 2^x      (clamp [-150,128],
    //                  denormal result via two-step 2^n scale)
    //   xsub 2  log2:  va0=x  → t0 = log2(x)  (dres1=override or the
    //                  all-ones sentinel, dres2[0]=denormal flag,
    //                  dres3=unbiased exponent int)
    //   xsub 3  atan:  va0=z  → t0 = atan(z) signed (dres3[0]=|z|>1)
    //   xsub 4  trig:  va0=x  → t0=sin, t1=cos, quadrant-folded
    //                  (dres0=k int, dres1[0]=nan|inf, va1=r²)
    //   xsub 63: epilogue keyed on xnum_q (tan div, acos/atan2 quadrant
    //            repair, pow special rules, ln2 scale …)
    // A core must preserve va1 when xcall_q (Pow keeps y live); va2/va3
    // are free scratch.  xcall_q=1 returns to the wrapper's step xret_q
    // in state xret_st_q; =0 tail-chains into the epilogue.
    // Coefficients: APU_SFU_COEF via S_SFC — generated by
    // tools/shader/gen_sfu_tables.py, mirrored op-for-op by
    // tools/shader/sfu_tables.py (Gate-1 model).
    task automatic sfu_exit();
      if (xcall_q) begin
        xsub_q  <= 6'd0; xcall_q <= 1'b0;
        xq_q    <= {1'b0, xret_q}; st_q <= xret_st_q;
      end else begin
        xsub_q <= 6'd63; xq_q <= '0; st_q <= W_EX;
      end
    endtask

    task automatic sfu_step();
      if (xsub_q == 6'd63) begin
        // ---------------- per-op epilogues (xnum-keyed) --------------
        unique case (xnum_q)
          7'd14: begin wb_q <= t1_q; st_q <= W_WB; end      // Cos
          7'd15: jset(1, 5'd0, {2'd0, S_T0}, {2'd0, S_T1}, 7'h0, 0,
                      0, W_WB);                           // Tan
          7'd17: unique case (xq_q)                       // Acos +π|x<0
            0: begin
              for (int l = 0; l < LAN; l++)
                for (int c = 0; c < VEC; c++)
                  t1_q[l][c] <= dres_q[0][l][c][31] ? 32'h4049_0FDB
                                                     : 32'h0;
              st_q <= W_XCNT;
            end
            default:
              jset(0, 5'd0, 7'h0, {2'd0, S_T0}, {2'd0, S_T1}, 0, 0,
                   W_WB);
          endcase
          7'd25: unique case (xq_q)                       // Atan2 quad
            0: begin
              for (int l = 0; l < LAN; l++)
                for (int c = 0; c < VEC; c++) begin
                  t1_q[l][c] <= va_q[1][l][c][31]
                                ? (dres_q[0][l][c][31]
                                   ? 32'hC049_0FDB : 32'h4049_0FDB)
                                : 32'h0;
                  dres_q[1][l][c] <= t0_q[l][c];
                  dres_q[2][l][c] <= {31'h0, f_nan(t0_q[l][c])};
                end
              st_q <= W_XCNT;
            end
            1: jset(0, 5'd0, 7'h0, {2'd0, S_T0}, {2'd0, S_T1}, 1, 0,
                    W_XCNT);                             // r += off
            default: begin
              // x >= 0: the model selects r unchanged (an fadd
              // would map -0 + +0 -> +0); x < 0: r +- pi.
              for (int l = 0; l < LAN; l++)
                for (int c = 0; c < VEC; c++)
                  wb_q[l][c] <= dres_q[2][l][c][0]
                                ? ((f_nan(dres_q[0][l][c]) ||
                                    f_nan(va_q[1][l][c]))
                                   ? 32'h7FC0_0000 : 32'h0)
                                : (va_q[1][l][c][31]
                                   ? t0_q[l][c] : dres_q[1][l][c]);
              st_q <= W_WB;
            end
          endcase
          7'd26: begin                                    // Pow rules
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                logic [31:0] xv, yv, r;
                xv = dres_q[0][l][c]; yv = va_q[1][l][c];
                r = t0_q[l][c];
                if (xv[30:0] == 31'h0)
                  r = (yv[30:0] == 31'h0) ? 32'h3F80_0000
                      : yv[31]            ? 32'h7F80_0000
                                          : 32'h0;
                if (xv == 32'h3F80_0000) r = 32'h3F80_0000;
                if (xv[31] && (xv[30:0] != 31'h0)) r = 32'h7FC0_0000;
                if (f_nan(xv) || f_nan(yv))      r = 32'h7FC0_0000;
                wb_q[l][c] <= r;
              end
            st_q <= W_WB;
          end
          // Log/Asinh/Acosh scale by ln2, Atanh by ½ln2 (SFC slot 0)
          7'd28, 7'd22, 7'd23, 7'd24:
            jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_SFC}, 7'h0, 0, 0,
                 W_WB, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0, 4'd0);
          default: begin wb_q <= t0_q; st_q <= W_WB; end
        endcase
      end else unique case (xsub_q)
        // -------------------- exp2 core (xsub 1) ---------------------
        6'd1: unique case (xq_q)
          0: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                  {2'd0, S_V0}, {2'd0, S_SFC}, 7'h0, 1, 0, W_XCNT,
                  1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0, 4'd7);  // min 128
          1: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                  {2'd0, S_T0}, {2'd0, S_SFC}, 7'h0, 1, 0, W_XCNT,
                  1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0, 4'd8);  // max −150
          2: jset(2, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                  {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);  // n=floor
          3: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                  {2'd0, S_T1}, 7'h0, 7'h0, 3, 0, W_XCNT);  // nf=i2f
          4: jset(0, 5'd1, 7'h0, {2'd0, S_T0}, {2'd0, S_T2}, 1, 0,
                  W_XCNT);                                  // f=x−nf
          5: jset(0, 5'd2, {2'd0, S_SFC}, {2'd0, S_ONE}, 7'h0, 3, 0,
                  W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                  4'd0);                                    // p = c6
          6,7,8,9,10,11:
            jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_T0}, {2'd0, S_SFC},
                 3, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                 4'(xq_q - 6'd5));                          // p·f + ck
          12: begin                       // ldexp: 2^n = 2^a·2^b split
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                logic signed [31:0] ni, na, nb;
                ni = $signed(t1_q[l][c]);
                na = (ni < -32'sd126) ? -32'sd126 : ni;
                nb = ni - na;
                t0_q[l][c] <= 32'((na + 32'sd127)) << 23;
                t1_q[l][c] <= 32'((nb + 32'sd127)) << 23;
              end
            st_q <= W_XCNT;
          end
          13: jset(0, 5'd2, {2'd0, S_T2}, {2'd0, S_T0}, 7'h0, 3, 0,
                   W_XCNT);                                 // p·2^a
          14: jset(0, 5'd2, {2'd0, S_T2}, {2'd0, S_T1}, 7'h0, 1, 0,
                   W_XCNT);                                 // ·2^b → t0
          default: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                t0_q[l][c] <= f_nan(va_q[0][l][c])
                              ? 32'h7FC0_0000 : t0_q[l][c];
            sfu_exit();
          end
        endcase
        // -------------------- log2 core (xsub 2) ---------------------
        6'd2: unique case (xq_q)
          0: begin                        // classify + denorm scale
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                logic [31:0] xv;
                logic        dn;
                xv = va_q[0][l][c];
                dn = (xv[30:23] == 8'h0) && (xv[22:0] != 23'h0);
                dres_q[2][l][c] <= {31'h0, dn};
                dres_q[1][l][c] <=
                    f_nan(xv)              ? 32'h7FC0_0000
                  : (xv[30:0] == 31'h0)    ? 32'hFF80_0000   // ±0 → −inf
                  : xv[31]                 ? 32'h7FC0_0000   // x<0 → NaN
                  : (xv[30:23] == 8'hFF)   ? 32'h7F80_0000   // +inf
                                           : 32'hFFFF_FFFF;  // sentinel
                t2_q[l][c] <= dn ? 32'h4B80_0000 : 32'h3F80_0000;
              end
            st_q <= W_XCNT;
          end
          1: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_T2}, 7'h0, 1, 0,
                  W_XCNT);                                  // y=x·2^24?
          2: begin                        // exponent / mantissa split
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                logic [31:0] mm;
                logic        ge;
                mm = {1'b0, 8'd127, t0_q[l][c][22:0]};
                ge = (mm > 32'h3FB5_04F3);                  // > sqrt(2)
                t0_q[l][c] <= mm - (ge ? 32'h0080_0000 : 32'h0);
                dres_q[3][l][c] <=
                  32'($signed({2'b00, t0_q[l][c][30:23]})
                      - 10'sd127
                      - (dres_q[2][l][c][0] ? 10'sd24 : 10'sd0)
                      + (ge ? 10'sd1 : 10'sd0));
              end
            st_q <= W_XCNT;
          end
          3: jset(0, 5'd1, 7'h0, {2'd0, S_T0}, {2'd0, S_ONE}, 3, 0,
                  W_XCNT);                                  // m−1 → t2
          4: jset(0, 5'd0, 7'h0, {2'd0, S_T0}, {2'd0, S_ONE}, 1, 0,
                  W_XCNT);                                  // m+1 → t0
          5: jset(1, 5'd0, {2'd0, S_T2}, {2'd0, S_T0}, 7'h0, 3, 0,
                  W_XCNT);                                  // t → t2
          6: jset(0, 5'd2, {2'd0, S_T2}, {2'd0, S_T2}, 7'h0, 1, 0,
                  W_XCNT);                                  // t² → t0
          7: jset(0, 5'd2, {2'd0, S_SFC}, {2'd0, S_ONE}, 7'h0, 2, 0,
                  W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                  4'd0);                                    // h = c9
          8,9,10,11:
            jset(0, 5'd3, {2'd0, S_T1}, {2'd0, S_T0}, {2'd0, S_SFC},
                 2, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                 4'(xq_q - 6'd7));                          // h·t² + ck
          12: jset(0, 5'd2, {2'd0, S_T1}, {2'd0, S_T2}, 7'h0, 3, 0,
                   W_XCNT);                                 // p = h·t
          13: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                   {2'd0, S_DR3}, 7'h0, 7'h0, 2, 0, W_XCNT); // ef → t1
          14: jset(0, 5'd0, 7'h0, {2'd0, S_T2}, {2'd0, S_T1}, 1, 0,
                   W_XCNT);                                 // p+ef → t0
          default: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (dres_q[1][l][c] != 32'hFFFF_FFFF)
                  t0_q[l][c] <= dres_q[1][l][c];
            sfu_exit();
          end
        endcase
        // -------------------- atan core (xsub 3) ---------------------
        6'd3: unique case (xq_q)
          0: begin                        // a=|z|, flag=|z|>1
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                t0_q[l][c]    <= {1'b0, va_q[0][l][c][30:0]};
                dres_q[3][l][c] <=
                  {31'h0, (va_q[0][l][c][30:0] > 31'h3F80_0000)};
              end
            st_q <= W_XCNT;
          end
          1: jset(1, 5'd0, {2'd0, S_ONE}, {2'd0, S_T0}, 7'h0, 2, 0,
                  W_XCNT);                                  // 1/a → t1
          2: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (dres_q[3][l][c][0]) t0_q[l][c] <= t1_q[l][c];
            st_q <= W_XCNT;
          end
          3: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T0}, 7'h0, 3, 0,
                  W_XCNT);                                  // t²
          4: jset(0, 5'd2, {2'd0, S_SFC}, {2'd0, S_ONE}, 7'h0, 2, 0,
                  W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                  4'd0);                                    // h = h11
          5,6,7,8,9:
            jset(0, 5'd3, {2'd0, S_T1}, {2'd0, S_T2}, {2'd0, S_SFC},
                 2, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                 4'(xq_q - 6'd4));                          // h·t² + ck
          10: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T1}, 7'h0, 1, 0,
                   W_XCNT);                                 // p = a·h
          11: jset(0, 5'd3, {2'd0, S_T0}, {2'd0, S_ONE},
                   {2'd0, S_SFC}, 3, 0, W_XCNT,
                   1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b1,
                   4'd6);                                   // π/2 − p
          default: begin                    // range select + sign
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                t0_q[l][c] <=
                  (dres_q[3][l][c][0] ? t2_q[l][c] : t0_q[l][c])
                  ^ {va_q[0][l][c][31], 31'b0};
            sfu_exit();
          end
        endcase
        // -------------------- trig core (xsub 4) ---------------------
        // sin and cos of va0 land in t0/t1; Cody–Waite k·π/2 reduction
        // (CW1..CW3) then two deg-4-in-r² polynomials and a k&3
        // quadrant select.  va1 carries kf then r²; va0 is untouched.
        6'd4: unique case (xq_q)
          0: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_SFC}, 7'h0, 1, 0,
                  W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                  4'd13);                                   // x·2/π
          1: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                  {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);  // k
          2: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                  {2'd0, S_T1}, 7'h0, 7'h0, 3, 0, W_XCNT);  // kf
          3: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                dres_q[0][l][c] <= t1_q[l][c];              // k
                va_q[1][l][c]   <= t2_q[l][c];              // kf
                dres_q[1][l][c] <= {31'h0, f_nan(va_q[0][l][c])
                                          | f_inf(va_q[0][l][c])};
              end
            st_q <= W_XCNT;
          end
          // Cody–Waite r = ((x − kf·C1) − kf·C2) − kf·C3, each a fused
          // negate-multiply-add (model fman — single rounding)
          4: jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_SFC}, {2'd0, S_V0},
                  1, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b1,
                  4'd10);                                   // x−kf·C1
          5: jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_SFC}, {2'd0, S_T0},
                  1, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b1,
                  4'd11);                                   // −kf·C2
          6: jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_SFC}, {2'd0, S_T0},
                  1, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b1,
                  4'd12);                                   // −kf·C3
          7: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T0}, 7'h0, 3, 0,
                  W_XCNT);                                  // r²
          8: begin
            va_q[1] <= t2_q;                                // r² stash
            st_q <= W_XCNT;
          end
          9: jset(0, 5'd2, {2'd0, S_SFC}, {2'd0, S_ONE}, 7'h0, 2, 0,
                  W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                  4'd0);                                    // S = s4
          10,11,12,13:
            jset(0, 5'd3, {2'd0, S_T1}, {2'd0, S_T2}, {2'd0, S_SFC},
                 2, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                 4'(xq_q - 6'd9));                          // S·r² + ck
          14: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T2}, 7'h0, 3, 0,
                   W_XCNT);                                 // r³
          15: jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_T1}, {2'd0, S_T0},
                   2, 0, W_XCNT);                           // sin_r
          16: jset(0, 5'd2, {2'd0, S_SFC}, {2'd0, S_ONE}, 7'h0, 3, 0,
                   W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                   4'd5);                                   // C = c4
          17,18,19,20:
            jset(0, 5'd3, {2'd0, S_T2}, {2'd0, S_V1}, {2'd0, S_SFC},
                 3, 0, W_XCNT, 1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                 4'(xq_q - 6'd11));                         // C·r² + ck
          21: jset(0, 5'd3, {2'd0, S_V1}, {2'd0, S_T2},
                   {2'd0, S_ONE}, 3, 0, W_XCNT);            // cos_r
          default: begin                    // k&3 quadrant select
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                logic [1:0]  qq;
                logic [31:0] so, co;
                qq = dres_q[0][l][c][1:0];
                unique case (qq)
                  2'd0:    begin so = t1_q[l][c];
                                 co = t2_q[l][c]; end
                  2'd1:    begin so = t2_q[l][c];
                                 co = t1_q[l][c] ^ 32'h8000_0000; end
                  2'd2:    begin so = t1_q[l][c] ^ 32'h8000_0000;
                                 co = t2_q[l][c] ^ 32'h8000_0000; end
                  default: begin so = t2_q[l][c] ^ 32'h8000_0000;
                                 co = t1_q[l][c]; end
                endcase
                t0_q[l][c] <= dres_q[1][l][c][0] ? 32'h7FC0_0000 : so;
                t1_q[l][c] <= dres_q[1][l][c][0] ? 32'h7FC0_0000 : co;
              end
            sfu_exit();
          end
        endcase
        default: sfu_exit();
      endcase
    endtask

    // matrix operand column fetch: stage column `col` of operand slot
    // `s` into ma_q (d=0) or mb_q (d=1); ret is the resume state.
    // For const operands mrd_q carries the flat word base instead.
    task automatic mfetch(input logic [1:0] s, input logic [2:0] col,
                          input logic d, input logic [2:0] cpc,
                          input st_e ret);
      mrds_q <= s; mdst_q <= d; mret_q <= ret;
      mrd_q <= (otag_q[s] == APU_SH_RT_CONST)
               ? RI'(col * cpc)
               : oidx_q[s] + RI'(col);
      st_q <= W_MRD0;
    endtask

    // ---- FPnew units -------------------------------------------------------
    logic [LAN-1:0][VEC-1:0][2:0][31:0] fma_ops;
    fpnew_pkg::operation_e              fma_op;
    logic                               fma_mod;
    logic [LAN-1:0][VEC-1:0]            fma_iv, fma_ir, fma_ov;
    logic [LAN-1:0][VEC-1:0][31:0]      fma_res;
    logic [LAN-1:0][1:0][31:0]          dq_ops;
    fpnew_pkg::operation_e              dq_op;
    logic [LAN-1:0]                     dq_iv, dq_ir, dq_ov;
    logic [LAN-1:0][31:0]               dq_res;
    logic [LAN-1:0][31:0]               cv_ops;
    fpnew_pkg::operation_e              cv_op;
    fpnew_pkg::roundmode_e              cv_rnd;
    logic                               cv_mod;
    logic [LAN-1:0]                     cv_iv, cv_ir, cv_ov;
    logic [LAN-1:0][31:0]               cv_res;
    logic [LAN-1:0][1:0][31:0]          nc_ops;
    fpnew_pkg::operation_e              nc_op;
    fpnew_pkg::roundmode_e              nc_rnd;
    logic                               nc_mod;
    logic [LAN-1:0]                     nc_iv, nc_ir, nc_ov;
    logic [LAN-1:0][31:0]               nc_res;

    // unit operand drive (combinational from job fields)
    always_comb begin
      fma_ops = '0; fma_op = fpnew_pkg::FMADD; fma_mod = 1'b0;
      fma_iv = '0;
      dq_ops = '0; dq_op = fpnew_pkg::DIV; dq_iv = '0;
      cv_ops = '0; cv_op = fpnew_pkg::F2I; cv_rnd = fpnew_pkg::RNE;
      cv_mod = 1'b0; cv_iv = '0;
      nc_ops = '0; nc_op = fpnew_pkg::CMP; nc_rnd = fpnew_pkg::RNE;
      nc_mod = 1'b0; nc_iv = '0;
      unique case (jmode_q)
        2'd0: begin                              // fma vector op
          unique case (xop_q)
            0: fma_op = fpnew_pkg::ADD;
            1: begin fma_op = fpnew_pkg::ADD; fma_mod = 1'b1; end
            2: fma_op = fpnew_pkg::MUL;
            default: fma_op = fpnew_pkg::FMADD;
          endcase
          if (jdot_q)
            fma_op = (tc_q == 0) ? fpnew_pkg::MUL : fpnew_pkg::FMADD;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++) begin
              if (c < ncomp_q) begin
                fma_ops[l][c][0] = f_src(ja_q, 4'(l), 3'(c), jca_q)
                                   ^ {jneg_q, 31'h0};
                fma_ops[l][c][1] = f_src(jb_q, 4'(l), 3'(c), jcb_q);
                fma_ops[l][c][2] = f_src(jc_q, 4'(l), 3'(c), jcc_q);
                fma_iv[l][c] = (st_q == W_FU0) && (act_fpu_q[l]) &&
                               !fu_got_q[l][c] &&
                               (jdot_q ? (c == 0) : 1'b1) &&
                               (!tx_1lane_q ||
                                4'(l) == {1'b0, ls_lane_q[2:0]});
              end
            end
        end
        2'd1: begin
          dq_op = xop_q[0] ? fpnew_pkg::SQRT : fpnew_pkg::DIV;
          for (int l = 0; l < LAN; l++) begin
            dq_ops[l][0] = f_src(ja_q, 4'(l), tc_q, jca_q);
            dq_ops[l][1] = f_src(jb_q, 4'(l), tc_q, jcb_q);
            dq_iv[l] = (st_q == W_DQ0) && (act_fpu_q[l]) && !dq_got_q[l] &&
                       (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]});
          end
        end
        2'd2: begin
          cv_op = xop_q[0] ? fpnew_pkg::I2F : fpnew_pkg::F2I;
          cv_rnd = fpnew_pkg::roundmode_e'(xop_q[3:1]);
          cv_mod = xop_q[4];
          for (int l = 0; l < LAN; l++) begin
            cv_ops[l] = f_src(ja_q, 4'(l), tc_q, jca_q);
            cv_iv[l] = (st_q == W_CVT0) && (act_fpu_q[l]) && !cv_got_q[l] &&
                       (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]});
          end
        end
        default: begin
          nc_op = xop_q[0] ? fpnew_pkg::MINMAX : fpnew_pkg::CMP;
          nc_rnd = fpnew_pkg::roundmode_e'(xop_q[3:1]);
          nc_mod = xop_q[4];
          for (int l = 0; l < LAN; l++) begin
            nc_ops[l][0] = f_src(ja_q, 4'(l), tc_q, jca_q);
            nc_ops[l][1] = f_src(jb_q, 4'(l), tc_q, jcb_q);
            nc_iv[l] = (st_q == W_NC0) && (act_fpu_q[l]) && !nc_got_q[l] &&
                       (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]});
          end
        end
      endcase
    end

    for (genvar l = 0; l < LAN; l++) begin : g_lane
      for (genvar c = 0; c < VEC; c++) begin : g_comp
        g6lc_apu_fpnew_fma #(
          .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(1),
          .PipeConfig(fpnew_pkg::BEFORE),
          .TagType(logic), .AuxType(logic)
        ) i_fma (
          .clk_i, .rst_ni,
          .operands_i(fma_ops[l][c]), .is_boxed_i(3'b111),
          .rnd_mode_i(fpnew_pkg::RNE), .op_i(fma_op),
          .op_mod_i(fma_mod), .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
          .in_valid_i(fma_iv[l][c]), .in_ready_o(fma_ir[l][c]),
          .flush_i(1'b0),
          .result_o(fma_res[l][c]), .status_o(),
          .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
          .out_valid_o(fma_ov[l][c]), .out_ready_i(1'b1),
          .busy_o(), .reg_ena_i('0), .early_out_valid_o()
        );
      end
      // E906 fdsu: correctly-rounding SRT div/sqrt (§7a requires
      // bit-exact FDiv; the PULP mvp unit is ~1ulp off on some quotients)
      fpnew_divsqrt_th_32 #(
        .NumPipeRegs(1), .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_dsq (
        .clk_i, .rst_ni,
        .operands_i(dq_ops[l]),
        .is_boxed_i({fpnew_pkg::NUM_FP_FORMATS{2'b11}}),
        .rnd_mode_i(fpnew_pkg::RNE), .op_i(dq_op),
        .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(dq_iv[l]), .in_ready_o(dq_ir[l]),
        .flush_i(1'b0),
        .result_o(dq_res[l]), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(dq_ov[l]), .out_ready_i(1'b1),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
      g6lc_apu_fpnew_cast_multi #(
        // fmt_logic_t is [0:4]: index 0 (FP32) is the MSB;
        // ifmt_logic_t is [0:3]: index 2 (INT32)
        .FpFmtConfig(5'b10000), .IntFmtConfig(4'b0010),
        .NumPipeRegs(1), .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_cvt (
        .clk_i, .rst_ni,
        .operands_i(cv_ops[l]), .is_boxed_i(1'b1),
        .rnd_mode_i(cv_rnd), .op_i(cv_op), .op_mod_i(cv_mod),
        .src_fmt_i(fpnew_pkg::FP32), .dst_fmt_i(fpnew_pkg::FP32),
        .int_fmt_i(fpnew_pkg::INT32),
        .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(cv_iv[l]), .in_ready_o(cv_ir[l]), .flush_i(1'b0),
        .result_o(cv_res[l]), .status_o(),
        .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(cv_ov[l]), .out_ready_i(1'b1),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
      fpnew_noncomp #(
        .FpFormat(fpnew_pkg::FP32), .NumPipeRegs(1),
        .PipeConfig(fpnew_pkg::BEFORE),
        .TagType(logic), .AuxType(logic)
      ) i_nc (
        .clk_i, .rst_ni,
        .operands_i(nc_ops[l]), .is_boxed_i(2'b11),
        .rnd_mode_i(nc_rnd), .op_i(nc_op), .op_mod_i(nc_mod),
        .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
        .in_valid_i(nc_iv[l]), .in_ready_o(nc_ir[l]), .flush_i(1'b0),
        .result_o(nc_res[l]), .status_o(),
        .extension_bit_o(), .class_mask_o(), .is_class_o(),
        .tag_o(), .mask_o(), .aux_o(),
        .out_valid_o(nc_ov[l]), .out_ready_i(1'b1),
        .busy_o(), .reg_ena_i('0), .early_out_valid_o()
      );
    end

    // ---- scalar-64 ALU (g6lc_apu_alu64) ------------------------------------
    // One shared unit walks the active lanes serially (W_A640 issues,
    // W_A641 collects) — 8x FP64-FMA + imul64 area saved vs per-lane
    // instances while staying 8-FO4 clean.  Operands are the packed
    // {hi,lo} word pair of va_q slots 0/1 for the current lane; the
    // a64_* nets and the is_a64_* detects are module-level (the a64_go
    // task and W_EX live outside this generate scope's naming reach).
    g6lc_apu_alu64 #(.Enable(1'b1)) u_alu64 (
      .clk_i, .rst_ni,
      .valid_i(a64_iv), .opc_i(opc_q),
      .a_i(a64_a), .b_i(a64_b), .c_i(a64_c),
      .ready_o(a64_ir), .out_valid_o(a64_ov), .res_o(a64_res)
    );

    // TP3a: register file re-banked into the SRAM macro envelope.  The
    // flat MaxWaves*ShaderRegs x (LAN*VEC*32) file (32,768 x 1,024 =
    // 4 MiB across two 512-bit tc_sram) exceeds the envelope
    // (depth <= 4096, width <= 128).  It is now LAN per-lane banks of
    // VEC*32 = 128 bits — lane l's vec slice, the same bank-l-owns-
    // lane-l split SP3 used for scratch — by RF_NT depth tiles of
    // <= 4096 words.  Bank l/tile t holds lane l at in-bank address
    // rf_addr[RF_LW-1:0] of tile rf_addr[RF_AW-1 -: RF_TW]; the logical
    // {wave,reg} row access and the rf_* port interface are unchanged
    // (bit-identical), so the operand-fetch/writeback schedule is
    // untouched.  rf_rdt_q registers the tile of the in-flight read:
    // tc_sram rdata_o is registered and rf_addr may already point at
    // the next access when the data is captured, so the gather selects
    // the tile the access used rather than the live address field.
    localparam int unsigned RF_AW = RL + RI;
    localparam int unsigned RF_LW = (RF_AW > 12) ? 12 : RF_AW;
    localparam int unsigned RF_NT = (RF_AW > RF_LW) ? (1 << (RF_AW - RF_LW)) : 1;
    localparam int unsigned RF_TW = (RF_NT > 1) ? (RF_AW - RF_LW) : 1;
    typedef logic [RF_TW-1:0]              rf_tile_t;
    logic [RF_TW-1:0]                      rf_rdt_q;
    logic [VEC*32-1:0]                     rf_rda [LAN*RF_NT];
    wire [RF_TW-1:0]                       rf_tile_w = rf_addr[RF_AW-1 -: RF_TW];
    // TP3a-3c port-1 mirror of the port-0 tile/rdt/gather plumbing: port 1
    // has its own in-flight tile tracker (rf1_rdt_q) because its address
    // field is independent of port 0's rf_addr.
    wire [RF_TW-1:0]                       rf1_tile_w = rf1_addr[RF_AW-1 -: RF_TW];
    logic [RF_TW-1:0]                      rf1_rdt_q;
    logic [VEC*32-1:0]                     rf1_rda [LAN*RF_NT];
    // TP3a-2: every bank macro is now NumPorts(2).  Port 0 carries the
    // existing single rf_* access unchanged; port 1 is the dedicated
    // operand-prefetch port driven by the lookahead (TP3a-3c), so this is
    // a bit-identical refactor for port 0 (the RF is the envelope-sanctioned
    // dual-port exception).  req_i/we_i are the
    // packed port vectors; addr_i/wdata_i/be_i/rdata_o are the
    // per-port element arrays (same shape as g6lc_ai_cmd_fifo).
    for (genvar l = 0; l < LAN; l++) begin : g_rfl
      for (genvar t = 0; t < RF_NT; t++) begin : g_rft
        logic [1:0]            q_req, q_we;
        logic [1:0][RF_LW-1:0]  q_addr;
        logic [1:0][VEC*32-1:0] q_wdata, q_rdata;
        logic [1:0][VEC*4-1:0]  q_be;
        assign q_req   = {rf1_req && ((RF_NT == 1) || (rf1_tile_w == rf_tile_t'(t))),
                          rf_req && ((RF_NT == 1) || (rf_tile_w == rf_tile_t'(t)))};
        assign q_we    = {rf1_we  && ((RF_NT == 1) || (rf1_tile_w == rf_tile_t'(t))),
                          rf_we  && ((RF_NT == 1) || (rf_tile_w == rf_tile_t'(t)))};
        assign q_addr[0]   = rf_addr[RF_LW-1:0];
        assign q_addr[1]   = rf1_addr[RF_LW-1:0];
        assign q_wdata[0]  = rf_wdata[l*(VEC*32) +: (VEC*32)];
        assign q_wdata[1]  = '0;
        assign q_be[0]     = rf_be[l*(VEC*4) +: (VEC*4)];
        assign q_be[1]     = '0;
        tc_sram #(.NumWords(1 << RF_LW), .DataWidth(VEC*32), .NumPorts(2),
                  .SimInit("none")) i_rf (
          .clk_i, .rst_ni,
          .req_i(q_req), .we_i(q_we), .addr_i(q_addr),
          .wdata_i(q_wdata), .be_i(q_be), .rdata_o(q_rdata));
        assign rf_rda[l*RF_NT + t]  = q_rdata[0];
        assign rf1_rda[l*RF_NT + t] = q_rdata[1];
      end
    end
    always_comb begin
      for (int l = 0; l < LAN; l++) begin
        rf_rdata[l*(VEC*32) +: (VEC*32)]  = rf_rda[l*RF_NT + rf_rdt_q];
        rf1_rdata[l*(VEC*32) +: (VEC*32)] = rf1_rda[l*RF_NT + rf1_rdt_q];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rf_rdt_q  <= '0;
        rf1_rdt_q <= '0;
      end else begin
        if (rf_req && !rf_we)  rf_rdt_q  <= rf_tile_w;
        if (rf1_req && !rf1_we) rf1_rdt_q <= rf1_tile_w;
      end
    end
    // SP3: one 32-bit bank per lane — bank l holds lane l's scratch
    // at in-bank address wave*SCW + word.  TP3a: each lane bank is now
    // depth-tiled into <=4096-word macros (SC_NT tiles) to satisfy the
    // SRAM envelope — SCBN reaches MaxWaves*SCW = 32768 at the shipping
    // 32-wave/4KiB-scratch geometry.  scb_rdt_q[l] registers the
    // in-flight read's tile because tc_sram rdata_o is registered and
    // scb_addr may advance before the data is gathered.  The serial
    // sc_* view and the W_SC0/W_LS0-vector drives are unchanged.
    localparam int unsigned SC_LW = (SBA > 12) ? 12 : SBA;
    localparam int unsigned SC_NT = (SBA > SC_LW) ? (1 << (SBA - SC_LW)) : 1;
    localparam int unsigned SC_TW = (SC_NT > 1) ? (SBA - SC_LW) : 1;
    typedef logic [SC_TW-1:0] sc_tile_t;
    logic [SC_TW-1:0]         scb_rdt_q [LAN];
    logic [31:0]              scb_rda [LAN][SC_NT];
    for (genvar l = 0; l < LAN; l++) begin : g_scb
      wire [SC_TW-1:0] scb_tile_w = scb_addr[l][SBA-1 -: SC_TW];
      for (genvar t = 0; t < SC_NT; t++) begin : g_scbt
        tc_sram #(.NumWords(1 << SC_LW), .DataWidth(32), .NumPorts(1),
                  .SimInit("none")) i_scratch (
          .clk_i, .rst_ni,
          .req_i(scb_req[l] && ((SC_NT == 1) || (scb_tile_w == sc_tile_t'(t)))),
          .we_i (scb_we[l]  && ((SC_NT == 1) || (scb_tile_w == sc_tile_t'(t)))),
          .addr_i(scb_addr[l][SC_LW-1:0]),
          .wdata_i(scb_wdata[l]), .be_i(4'hF), .rdata_o(scb_rda[l][t]));
      end
      assign scb_rdata[l] = scb_rda[l][scb_rdt_q[l]];
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) scb_rdt_q[l] <= '0;
        else if (scb_req[l] && !scb_we[l] && (SC_NT > 1))
          scb_rdt_q[l] <= scb_tile_w;
      end
    end
    tc_sram #(.NumWords(SLW), .DataWidth(32), .NumPorts(1),
              .SimInit("none")) i_slab (
      .clk_i, .rst_ni, .req_i(sb_req), .we_i(sb_we),
      .addr_i(sb_addr), .wdata_i(sb_wdata), .be_i(sb_be),
      .rdata_o(sb_rdata));
    // §12.3 C/5b texture cache: TexCacheLines x 64B lines, tags in
    // flops (txc_tag_q); data in one 64b-wide tc_sram so a fill beat
    // lands in one write and a <=8B texel reads one word.
    tc_sram #(.NumWords(TexCacheLines * 8), .DataWidth(64),
              .NumPorts(1), .SimInit("none")) i_texcache (
      .clk_i, .rst_ni, .req_i(txc_re || txc_we), .we_i(txc_we),
      .addr_i(8'(txc_aw)), .wdata_i(txc_wd), .be_i(txc_be),
      .rdata_o(txc_rd));
    // tag probe: which resident line covers tx_ta_q[31:6]
    always_comb begin
      txc_hit_w = 1'b0; txc_hit_q = '0;
      for (int c = 0; c < TexCacheLines; c++)
        if (txc_v_q[c] && txc_tag_q[c] == tx_ta_q[31:6]) begin
          txc_hit_w = 1'b1; txc_hit_q = 4'(c);
        end
    end
    // SRAM port: texel word reads (hit in W_TXT0, second word for 16B
    // texels in W_TXT1) and line-fill writes (one 8B beat per accepted
    // memory response in W_TXF1).  Words are {line, word} addressed.
    always_comb begin
      txc_re = 1'b0; txc_we = 1'b0;
      txc_aw = '0;   txc_wd = mem_rdata_i; txc_be = 8'hFF;
      if (st_q == W_TXP && txc_hit_w) begin
        txc_re = 1'b1;
        txc_aw = {1'b0, txc_hit_q, tx_ta_q[5:3]};
      end else if (st_q == W_TXT1 && tx_bpp_q > 5'd8) begin
        txc_re = 1'b1;
        txc_aw = {1'b0, txc_hit_q, tx_ta_q[5:3] + 3'd1};
      end else if (st_q == W_TXF1 && mem_rvalid_i) begin
        txc_we = 1'b1;
        txc_aw = {1'b0, txc_ln_q, txc_fi_q};
      end
    end

    // fast-path operand stream indices: operand k's value read is
    // issued during stream index k (W_LD0 = 0, W_LD1 vk=j = j+1) and
    // captured one cycle later; saturated so array indexing stays
    // in bounds — the *_v qualifiers gate every use.  (Placed after
    // the state/register declarations: slang requires decl-before-
    // use; Verilator tolerated the earlier position.)
    wire [5:0] rc_is_k = (st_q == W_LD0) ? 6'd0 : vk_q + 6'd1;
    wire       rc_is_v = fast_q && (st_q == W_LD0 || st_q == W_LD1) &&
                         (rc_is_k < 6'(nva_q));
    wire [2:0] rc_ik   = (rc_is_k < 6'd6) ? 3'(rc_is_k) : 3'd0;
    wire       rc_cap_v = (st_q == W_LD1) && fast_q &&
                          (vk_q < 6'(nva_q));
    wire [2:0] rc_jk   = (vk_q < 6'd6) ? 3'(vk_q) : 3'd0;
    // TP3a-3b lookahead rc-port borrow signals — declared here (before the
    // rc_idx mux) because slang requires declaration-before-use; driven by
    // assigns in the la_ block below.
    logic             la_rc_ok;
    logic [RCIWA-1:0] la_rc_idx;
    logic             la_rc_req;
    // TP3a-3b: while la_rc_req is high (a disjoint-state lookahead read
    // window), the single rc port fetches N+1's row at la_base_q instead of
    // the live wave's pc; otherwise it serves the live W_F0/W_RW1 path.
    logic [15:0]      pc_cur_q;
    assign rc_idx     = la_rc_req ? la_rc_idx
                                 : RCIWA'(pc_cur_q & 16'(RowCacheEntries - 1));
    assign rc_f1_fault = (prog_data_i[31:16] == 0) ||
                         (prog_data_i[31:16] > 16'(OPB) + 1) ||
                         (32'(pc_q[wave_q]) + prog_data_i[31:16] >
                          32'(ShaderWords));
    assign rc_f1_taken = (st_q == W_F1) && rc_hit_w && !rc_f1_fault;

    // ---- SP1 row-cache SRAM --------------------------------------------------
    // Rows live in tc_sram banks of <=128 bits (AGENTS-configuration
    // envelope); valid bits are flops so invalidation is a clean reset.
    // Read every W_F0 (pc index), write at W_RW1 when f_rowok passes.
    if (RowCacheEntries != 0) begin : gen_rc
      localparam int unsigned RCB = (RCW + 127) / 128;
      logic rc_req, rc_we;
      logic [RCW-1:0] row_w_flat;
      rc_row_t row_w;
      logic [RCW-1:0] rc_flat_r;
      logic [RowCacheEntries-1:0] rcv_q;

      assign rc_vld_w = rcv_q[rc_idx];

      always_comb begin
        // TP3a-3b: la_rc_req borrows the port in states disjoint from the
        // live readers (W_F0/W_RW1) to prefetch N+1's decoded row.
        rc_req = (st_q == W_F0) ||
                 ((st_q == W_RW1) && f_rowok(opc_q, wc_q, nva_q)) ||
                 la_rc_req;
        rc_we  = (st_q == W_RW1) && f_rowok(opc_q, wc_q, nva_q);
        // the row is exactly what the long decode walk leaves behind
        row_w.tag     = {slot_q, pc_q[wave_q][15:RCIDXW]};
        row_w.has_rty = f_has_rty(opc_q);
        row_w.rkind   = rkind_q;
        row_w.rsign   = rsign_q;
        row_w.rcomps  = rcomps_q;
        row_w.rcols   = rcols_q;
        row_w.relem   = relem_q;
        row_w.rsz     = rsz_q;
        row_w.rlw     = rlw_q;
        row_w.rty_id  = ops_q[0][9:0];
        row_w.nva     = nva_q[2:0];
        row_w.vty     = {vty_q[5], vty_q[4], vty_q[3],
                         vty_q[2], vty_q[1], vty_q[0]};
        row_w.otag    = {otag_q[5], otag_q[4], otag_q[3],
                         otag_q[2], otag_q[1], otag_q[0]};
        row_w.oidx    = {oidx_q[5], oidx_q[4], oidx_q[3],
                         oidx_q[2], oidx_q[1], oidx_q[0]};
        row_w.oaux    = {oaux_q[5], oaux_q[4], oaux_q[3],
                         oaux_q[2], oaux_q[1], oaux_q[0]};
        row_w.oid     = {oid_q[5],  oid_q[4],  oid_q[3],
                         oid_q[2],  oid_q[1],  oid_q[0]};
        row_w.wreg    = rm_idx[RI-1:0];   // value latched into wreg_q now
        row_w_flat    = row_w;
      end

      for (genvar b = 0; b < RCB; b++) begin : gen_rcb
        localparam int raw = (b == RCB - 1) ? int'(RCW) - 128*b : 128;
        localparam int WB  = ((raw + 7) / 8) * 8;   // whole bytes for be_i
        logic [WB-1:0] rdata_b;
        logic [WB-1:0] wdata_b;
        assign wdata_b = {{(WB - raw){1'b0}}, row_w_flat[128*b +: raw]};
        assign rc_flat_r[128*b +: raw] = rdata_b[raw-1:0];
        tc_sram #(.NumWords(RowCacheEntries), .DataWidth(WB),
                  .NumPorts(1), .SimInit("none")) i_rc (
          .clk_i, .rst_ni,
          .req_i(rc_req), .we_i(rc_we), .addr_i(rc_idx),
          .wdata_i(wdata_b), .be_i('1), .rdata_o(rdata_b));
      end
      assign rc_row  = rc_row_t'(rc_flat_r);
      assign rc_kv     = {rc_row.nva > 3'd5, rc_row.nva > 3'd4,
                          rc_row.nva > 3'd3, rc_row.nva > 3'd2,
                          rc_row.nva > 3'd1, rc_row.nva > 3'd0};
      assign rc_l_slot = (rc_row.nva == 3'd0) ? 3'd0 : rc_row.nva - 3'd1;
      assign rc_l_oid  = rc_row.oid[rc_l_slot*10 +: 10];
      assign rc_l_oidx = rc_row.oidx[rc_l_slot*RI +: RI];
      assign rc_l_oaux = rc_row.oaux[rc_l_slot*4 +: 4];
      assign rc_hit_w = rc_vq &&
          (rc_row.tag == {slot_q, pc_q[wave_q][15:RCIDXW]}) &&
          !rc_inval_i;

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          rcv_q <= '0;
        end else if (rc_inval_i) begin
          rcv_q <= '0;                 // invalidation wins over a set
        end else if (rc_we) begin
          rcv_q[rc_idx] <= 1'b1;
        end
      end
    end else begin : gen_norc
      assign rc_vld_w = 1'b0;
      assign rc_row   = '0;
      assign rc_kv     = '0;
      assign rc_l_slot = '0;
      assign rc_l_oid  = '0;
      assign rc_l_oidx = '0;
      assign rc_l_oaux = '0;
      assign rc_hit_w = 1'b0;
    end

    // ---- TP3a-3a observational lookahead fetch --------------------------
    // prog_data_i is captured only in W_F1/W_LD1, and those states are
    // reachable only from the addr-present states {W_F0,W_LD0,W_LD1};
    // every other state's prog_addr_o is don't-care for the live fetch.
    // We borrow the port in those windows to prefetch the predicted next
    // instruction's words into a FIFO.  Observational: the FIFO fills but
    // decode still runs the serial path, so the suite stays cycle-exact;
    // it becomes the 3b/3c/3d prefetch buffer.  la_base_q is the same-wave
    // successor pc_q[wave_q]+wc_q loaded at W_F1 (the pick_nq wave-
    // interleave refinement lands in 3b/3d).
    // TP3a-3a2: deepen the FIFO to hold a COMPLETE next instruction —
    // instr word + up to OPB=32 operand words contiguous at la_base+0..wc-1
    // needs LA_DEPTH>=33, LA_SPAN>=6.  LA_DEPTH=64 (pow2 so la_wp_q wraps
    // cleanly) gives margin; still observational — decode does not consume
    // it yet.  The parse stage (la_ncap_q/la_wc_l/la_opc_l/la_full_w)
    // validates that a whole instruction is actually captured per window,
    // which is the fetch-side precondition 3b/3c need.
    localparam int unsigned LA_DEPTH = 64;
    localparam int unsigned LA_SPAN  = 6;    // la_idx_q: 0..63 word offset
    logic             la_ok;
    // TP3a-3f front-end lookahead: W_LD0/W_LD1 are the only la_ok=0 states
    // inside the lookahead window (post-W_F1, pre-execute); port 1 is free
    // there (port 0 streams N's operands), so it prefetches N+1 at 1 word/
    // cycle.  la_fe_v_q is la_fe_ok delayed one cycle (SRAM read latency),
    // gating the single-word prog_data2_i capture exactly like la_v_q does
    // for the execute pair.
    logic             la_fe_ok;
    logic             la_fe_v_q;
    logic [15:0]      la_base_q;
    logic [LA_SPAN-1:0] la_idx_q;
    logic [15:0]      la_addr;
    logic             la_v_q;               // la_addr was driven last cycle
    logic [31:0]      la_fifo [LA_DEPTH];
    logic [$clog2(LA_DEPTH)-1:0] la_wp_q;
    logic [15:0]      la_fill_q;            // saturating captured-word count
    // observational instruction parse: la_ncap_q counts words pushed since
    // the last W_F1; the FIRST push is the instruction word (la_base+0), so
    // its [31:16]/[15:0] give wc/opc; la_full_w = captured >= wc words.
    logic [6:0]       la_ncap_q;
    logic [15:0]      la_wc_l, la_wc_obs_l, la_opc_l;
    logic [15:0]      la_addr_q, la_addr_p1_q;
    logic [LA_SPAN-1:0] la_idx_p1_q;
    logic             la_can2_q, la_can1_q;
    logic [6:0]       la_ncap_g_q    [8];
    logic [6:0]       la_ncap_m1_g_q [8];
    logic             la_ncap_z_q;
    logic             la_cst_ok_q, ld1_cst_v_q;
    logic [9:0]       la_cst_oid_q, phv_id_q, ld1_cst_oid_q;
    logic             la_full_p_q;         // la_full_w delayed (edge detect)
    logic [15:0]      la_fc_q;             // complete-instruction captures
    logic [15:0]      la_mxwc_q;           // deepest valid wc seen
    wire              la_full_w;
    logic [15:0]      pa_ld_q;
    logic [LAN-1:0]   act_alu_q, act_mem_q, act_fpu_q, act_sgr_q;
    logic [LAN-1:0]   bf_go_q, fcv_go_q, dot_go_q, ialu_go_q;
    logic [2:0]       act_ctz_q;
    logic             act_nz_q;
    assign la_ok    = (st_q != W_F0) && (st_q != W_F1) &&
                      (st_q != W_LD0) && (st_q != W_LD1);
    assign la_fe_ok = (st_q == W_LD0) || (st_q == W_LD1);
    assign la_addr  = la_addr_q;
    assign la_full_w = (la_wc_obs_l >= 16'd1) && (la_wc_obs_l <= 16'(OPB) + 16'd1) &&
                       (16'(la_ncap_q) >= la_wc_obs_l);

    // ---- TP3a-3b shadow decode (row-cache-hit lookahead, observational) --
    // Decode N+1's row-cache row into a *_l shadow set while N executes, so
    // 3d can later cut over at W_NEXT.  OBSERVATIONAL this pass: *_l is
    // populated and checked but decode still runs the serial *_q path, so
    // the suite stays cycle-exact; +la_dbg reports hit/miss + a live-vs-
    // shadow agreement check.  Same-wave targets only (la_base_q is the
    // same-wave successor), so the tag compare reuses slot_q; wave-
    // interleave pick_nq is deferred to 3d.
    //
    // rc-port borrow: the row-cache SRAM has ONE read port shared with the
    // live path (rc_req fires only at W_F0 and W_RW1).  la_rc_ok is the
    // complement {W_F0,W_F1,W_RW1}-free window — W_LD0/W_LD1 are INCLUDED
    // here (unlike la_ok) because the rc port is idle while operands
    // stream.  la_rc_req and live rc_req are therefore disjoint-state and
    // can never collide; rc_idx muxes to la_base_q&mask only while
    // la_rc_req is high, and rc_row/rc_vld_w then reflect N+1's row, which
    // we capture one cycle later into rc_row_l/rc_vld_l (registered SRAM
    // output stays stable across the address mux moving on).
    localparam int unsigned LA_D_IDLE = 2'd0;
    localparam int unsigned LA_D_REQ  = 2'd1;
    localparam int unsigned LA_D_CAP  = 2'd2;
    localparam int unsigned LA_D_EVAL = 2'd3;
    logic [1:0]       la_d_q;
    logic             la_rc_v_q;             // la_rc_req was high last cycle
    rc_row_t          rc_row_l;              // captured N+1 row (hit view)
    logic             rc_vld_l;              // captured N+1 valid bit
    // *_l shadow decode state — mirrors exactly what the W_F1 row-cache
    // hit restore writes into *_q (operand VALUES va/ocst/ops are 3c).
    logic             fast_l;
    logic [2:0]       nva_l;
    logic [RI-1:0]    wreg_l;
    logic [3:0]       rkind_l;
    logic             rsign_l;
    logic [2:0]       rcomps_l, rcols_l;
    logic [9:0]       relem_l, rty_id_l;
    logic [15:0]      rsz_l, rlw_l;
    logic             rty_v_l;
    logic [4:0]       ncomp_l;
    logic [9:0]       vty_l  [3];
    logic [1:0]       otag_l [3];
    logic [RI-1:0]    oidx_l [3];
    logic [3:0]       oaux_l [3];
    logic [9:0]       oid_l  [3];
    logic [9:0]       res_id_l;
    logic [2:0]       res_slot_l;
    logic [RI-1:0]    ridx_l;
    logic [3:0]       raux_l;
    // ops_l: shadow of ops_q operand words.  The instruction word is
    // la_fifo/la_ncap_q==0; operand word k (= ops_q[k]) is the push at
    // la_ncap_q==k+1, i.e. prog word la_base+k+1.  Populated as the
    // lookahead stream delivers each operand; validity for cutover is
    // gated later on la_ncap_q covering la_wc_l (all wc words pushed).
    logic [31:0]      ops_l [OPB];
    // Shared word enables for the two lookahead commit sites.
    wire [OPB-1:0] la_word_valid_w;
    for (genvar k = 0; k < OPB; k++) begin : gen_la_word_valid
      assign la_word_valid_w[k] = 16'(k + 1) < la_wc_l;
    end
    // va_l/va_l_v: shadow of va_q operand VALUES for the 3 fast-path
    // operand slots, filled by RF port-1 reads issued while la_l_vld.
    // Only register operands (otag_l!=APU_SH_RT_CONST) are fetched here;
    // constant operands need the shmod const port → ocst_l (deferred).
    // la_rf_k scans operands 0..2, la_rf_p is the in-flight operand index
    // (issued last cycle, data on rf1_rdata now), la_rf_pv marks that a
    // port-1 read was issued last cycle.
    vt_t             va_l [3];
    logic            va_l_v [3];
    logic [2:0]      la_rf_k, la_rf_p;
    logic            la_rf_pv;
    logic [15:0]     la_vc_q;              // operand-value captures (obs)
    logic [RL-1:0]   la_wave;               // wave that will run N+1
    // ocst_l: shadow of ocst_q constant operand rows for the 3 fast-path
    // slots.  const operands can't use RF port-1 — they need the shmod
    // const port (const_id_o→const_data_i).  Three consecutive const-free
    // states {W_NEXT,W_F0,W_F1} give one safe const_id_o injection each
    // (const_data_i lands in W_F0/W_F1/W_LD0 — none capture const_data_i),
    // covering up to 3 const operands.  la_cst_k scans operand slots
    // 0..2 across those windows; la_cst_p is the in-flight operand index.
    logic [511:0]    ocst_l [3];
    logic            ocst_l_v [3];
    logic [2:0]      la_cst_k, la_cst_p;
    logic            la_cst_pv;
    logic [15:0]     la_cc_q;              // const captures (obs)
    logic             la_l_vld;              // *_l holds a valid N+1 decode
    logic             la_l_hit;              // last eval was a row-cache hit
    wire              la_hit_w;              // comb hit predicate on rc_row_l
    // observational coverage for the shadow decode: la_hc_q counts EVALs
    // that resolved to a row-cache hit; la_agree_q counts W_F1s where the
    // lookahead target (la_base_q, still the pre-update value) equals the
    // pc now being decoded AND *_l was valid — i.e. the shadow decode
    // actually described this live instruction.
    logic [15:0]      la_hc_q, la_agree_q;
    logic [15:0]      la_dc_q;              // total shadow EVALs (obs)
    logic [15:0]      la_co_q;              // cutover-ready hits @W_F0 (obs)
    logic [15:0]      la_fw_q;              // actual cutovers fired (obs)
    // pragma translate_off
    // la_blk_*: which la_fire safety gate blocked a la_cut_ok candidate at
    // W_F0 (diagnostic — tells us the dominant limiter on fw/co).
    logic [15:0]      la_blk_full_q, la_blk_same_q, la_blk_wave_q, la_blk_pc_q;
    // `same` sub-causes (diagnostic): swn = N wrote >2 distinct dests
    // (la_wn_q saturated 3 → la_sw_safe count fail); sov = a register
    // operand of N+1 overlaps a tracked N write-dest (genuine RAW).
    logic [15:0]      la_blk_swn_q, la_blk_sov_q;
    // pragma translate_on
    logic [RL-1:0]    la_execw_q;           // wave that ran instr N (RAW gate)
    logic [RL-1:0]    la_waveq_q;           // la_wave used for va_l reads
    // TP3a-3d same-wave RAW closure: la_wd0/la_wd1 hold the DISTINCT RF
    // register indices the just-executed instruction N wrote (captured from
    // the actual rf_addr[RI-1:0] on each rf_we commit); la_wn_q counts them
    // (3 = >2 distinct → can't verify all → block same-wave).  Reset at each
    // W_F1 (and at a cutover, which skips W_F1) so it always describes the
    // single most-recent instruction.  At a same-wave N+1 W_F0 the cutover
    // is allowed iff no register operand oidx_l[k] equals a captured dest —
    // an exact overlap check, no derived-index computation needed because
    // hit-path operands use base oidx (va_l already proved that).
    logic [RI-1:0]    la_wd0_q, la_wd1_q;
    logic [1:0]       la_wn_q;
    // CS-5 5B: wb_fwd_v_q tags that the single la_wn_q==1 write dest was
    // committed by a W_WB single-row writeback (st_q==W_WB && !wb2_q at the
    // rf_we edge), so wb_q/act_w/wbm_q/wreg_q still describe its data/mask
    // at the following W_F0 cutover.  Re-captured on every rf_we commit and
    // only consulted when la_wn_q==1, so it can never forward a stale or
    // multi-row/phi/scatter write.
    logic             wb_fwd_v_q;
    // pick_nq: predicted next wave (f_pick_nq replica of t_sched); -1 when
    // no wave is eligible.  Drives la_base_q's wave-interleave target.
    int               pick_nq;
    // la_rc_ok: the row-cache read port is live only at W_F0 (issue) and
    // W_RW1 (read+write); W_F1 consumes the already-returned row.  Every
    // other state — including W_LD0/W_LD1 where prog is busy but rc is
    // idle — is safe to borrow for the N+1 row read.
    assign la_rc_ok  = (st_q != W_F0) && (st_q != W_F1) && (st_q != W_RW1);
    assign la_rc_idx = RCIWA'(la_base_q & 32'(RowCacheEntries - 1));
    assign la_rc_req = (RowCacheEntries != 0) && (la_d_q == LA_D_REQ) &&
                       la_rc_ok;
    // same-wave N+1 hit predicate on the captured row: tag is {slot_q, pc
    // [15:RCIDXW]} and slot_q is correct because la_base_q is same-wave.
    assign la_hit_w  = rc_vld_l &&
                       (rc_row_l.tag == {slot_q, la_base_q[15:RCIDXW]}) &&
                       !rc_inval_i;
    // hit-view of the captured N+1 row — mirrors rc_kv/rc_l_* but sourced
    // from rc_row_l so the *_l restore sees the lookahead row, not live.
    wire [5:0]           rc_kv_l;
    wire [2:0]           rc_l_slot_l;
    wire [9:0]           rc_l_oid_l;
    wire [RI-1:0]        rc_l_oidx_l;
    wire [3:0]           rc_l_oaux_l;
    assign rc_kv_l     = {rc_row_l.nva > 3'd5, rc_row_l.nva > 3'd4,
                          rc_row_l.nva > 3'd3, rc_row_l.nva > 3'd2,
                          rc_row_l.nva > 3'd1, rc_row_l.nva > 3'd0};
    assign rc_l_slot_l = (rc_row_l.nva == 3'd0) ? 3'd0 : rc_row_l.nva - 3'd1;
    assign rc_l_oid_l  = rc_row_l.oid[rc_l_slot_l*10 +: 10];
    assign rc_l_oidx_l = rc_row_l.oidx[rc_l_slot_l*RI +: RI];
    assign rc_l_oaux_l = rc_row_l.oaux[rc_l_slot_l*4 +: 4];
    // pick_nq is a pure combinational replica of the live scheduler pick —
    // it steers ONLY the observational la_base_q target, never wave_q/st_q.
    always_comb pick_nq = f_pick_nq(wave_q);
    // TP3a-3c: la_wave = the wave that will execute N+1 — pick_nq's wave for
    // a different-wave pick, else the same-wave fallback wave_q.  RF port-1
    // issues a read for operand la_rf_k this cycle when it is a register
    // operand within nva_l; rf1_rdata returns it next cycle for the
    // va_l[la_rf_p] capture.  rf1_we stays 0 — prefetch is read-only.
    // la_rf_ik saturates the array index (otag_l/oidx_l are [3]) exactly
    // like the live rc_ik guard.
    wire [2:0] la_rf_ik = (la_rf_k < 3'd3) ? la_rf_k : 3'd0;
    assign la_wave  = (pick_nq >= 0) ? pick_nq[RL-1:0] : wave_q;
    assign rf1_req  = la_l_vld && (la_rf_k < 3'd3) &&
                      (la_rf_k < 3'(nva_l)) &&
                      (otag_l[la_rf_ik] != APU_SH_RT_CONST);
    // rf1_addr uses la_waveq_q — the FROZEN wave latched at LA_D_EVAL — not
    // comb la_wave.  pick_nq can move mid-execute on terminator/barrier N
    // (wfin/wbar update), which would make successive operand reads hit
    // different waves' RF rows; freezing gives one verifiable wave that
    // la_fire checks == wave_q before committing va_l.
    assign rf1_addr = {la_waveq_q, oidx_l[la_rf_ik]};
    assign rf1_we   = 1'b0;

    // ---- ocst_l const-operand prefetch (shmod const port borrow) -----------
    // const operands can't use RF port-1 — they need const_id_o→const_data_i.
    // Three consecutive const-free states {W_NEXT,W_F0,W_F1} each give one
    // safe const_id_o injection: const_data_i returns the following cycle
    // into W_F0/W_F1/W_LD0/W_PRE/W_TY0A/W_EOW — none capture const_data_i —
    // so live's res_id_q const read (don't-care in those windows) is not
    // disturbed and ocst_l captures the lookahead const row.  la_cst_k scans
    // operand slots 0..2 across the windows (one per cycle); register slots
    // simply consume a window without issuing.
    // W_WB/W_WB2/W_NEXT are the execute-tail writeback states: fixed
    // const-free successors (W_WB2/W_NEXT/W_F0/W_EOW), const_id_o is the
    // don't-care res_id_q default, and const_data_i lands in non-capture
    // states — so they are safe borrow windows too.  Including them lets
    // const operands prefetch during N's execute TAIL (la_l_vld already
    // describes N+1), ready before N+1's front-end — which is what a
    // front-end-skipping cutover needs.  la_cst_k still caps at 3 slots.
    wire la_cst_win   = (st_q == W_WB) || (st_q == W_WB2) ||
                        (st_q == W_NEXT) || (st_q == W_F0) ||
                        (st_q == W_F1);
    wire la_cst_issue = la_cst_ok_q && la_cst_win;

    // ---- 3d cutover-ready detector (OBSERVATIONAL) -------------------------
    // Measures how often a front-end-skipping cutover COULD fire at W_F0:
    // shadow describes the instr being fetched (la_base_q==pc_q[wave_q]),
    // it's a row-cache hit, and every operand value is prefetched
    // (va_l_v for register slots, ocst_l_v for const slots).  RAW/WAW and
    // terminator/fault gating are NOT modeled here — this is the raw
    // operand-readiness ceiling; la_co_q counts the firings.
    wire la_op0 = (0 < 32'(nva_l)) ?
                  ((otag_l[0] == APU_SH_RT_CONST) ? ocst_l_v[0] : va_l_v[0])
                  : 1'b1;
    wire la_op1 = (1 < 32'(nva_l)) ?
                  ((otag_l[1] == APU_SH_RT_CONST) ? ocst_l_v[1] : va_l_v[1])
                  : 1'b1;
    wire la_op2 = (2 < 32'(nva_l)) ?
                  ((otag_l[2] == APU_SH_RT_CONST) ? ocst_l_v[2] : va_l_v[2])
                  : 1'b1;
    wire la_ops_rdy = la_op0 & la_op1 & la_op2;
    // TP3a-3g: nva_l<=3 gate — the lookahead operand model (va_l/ocst_l)
    // is still [3]-bounded, so a widened row-cache hit with nva>3 must not
    // cut over (its operands 3-5 values were never prefetched).  Live
    // path handles all 6; only the cutover is gated.
    wire la_cut_ok  = la_l_vld && la_l_hit && la_ops_rdy &&
                      (nva_l <= 3'd3) &&
                      (la_base_q == pc_q[wave_q]);
    // la_fire: the ACTUAL cutover predicate, evaluated at W_F0.  Adds two
    // safety conditions to the raw la_cut_ok ceiling:
    //  (a) la_full_w — every instruction word incl. all operand words was
    //      pushed into la_fifo, so ops_l[0..wc-2] is complete (otherwise
    //      ops_q would commit stale words).
    //  (b) wave_q != la_execw_q — N+1 runs a DIFFERENT wave than the
    //      instruction N that just wrote back.  va_l was read via RF
    //      port-1 DURING N's execute, i.e. before N's writeback committed;
    //      for a same-wave N+1 that reads a register N wrote, va_l would be
    //      stale (RAW).  Diff-wave N+1 reads a different RF row → va_l is
    //      exact.  Same-wave cutover is deferred (needs operand-overlap
    //      forwarding); it simply falls back to the serial front-end.
    //  (c) pc bound — replicate rc_f1_fault's third clause with la_wc_l so
    //      a cutover can't skip a program-memory-overflow fault.  The wc
    //      range clauses (==0, >OPB+1) are already covered by la_full_w.
    //  (d) wave match — la_waveq_q is the wave va_l actually read (latched
    //      at W_NEXT).  la_base_q==pc_q[wave_q] can't distinguish waves
    //      running the same program at the same pc, so a stale pick_nq on
    //      terminator/barrier N would pass (c) yet commit another wave's
    //      operand values.  Require the read wave to equal the wave that
    //      will actually execute N+1.
    // TP3a-3d same-wave RAW closure: a same-wave N+1 (wave_q==la_execw_q)
    // may still cut over when N's write set is fully known and disjoint
    // from every register operand N+1 reads.  la_wd*/la_wn_q captured N's
    // distinct write dests during its execute; la_sw_safe is the exact
    // no-overlap predicate over the va_l-covered register operands
    // (k<nva_l, otag!=CONST → operand addr is base oidx_l[k]).  la_wn_q==3
    // (>2 distinct dests) or any oidx_l[k] match → unsafe → serial path.
    // nva_l==0 / all-const operands have no register reads → trivially safe.
    wire la_reg0 = (0 < 32'(nva_l)) && (otag_l[0] != APU_SH_RT_CONST);
    wire la_reg1 = (1 < 32'(nva_l)) && (otag_l[1] != APU_SH_RT_CONST);
    wire la_reg2 = (2 < 32'(nva_l)) && (otag_l[2] != APU_SH_RT_CONST);
    wire la_ov0 = la_reg0 &&
                  (((la_wn_q >= 2'd1) && (oidx_l[0] == la_wd0_q)) ||
                   ((la_wn_q >= 2'd2) && (oidx_l[0] == la_wd1_q)));
    wire la_ov1 = la_reg1 &&
                  (((la_wn_q >= 2'd1) && (oidx_l[1] == la_wd0_q)) ||
                   ((la_wn_q >= 2'd2) && (oidx_l[1] == la_wd1_q)));
    wire la_ov2 = la_reg2 &&
                  (((la_wn_q >= 2'd1) && (oidx_l[2] == la_wd0_q)) ||
                   ((la_wn_q >= 2'd2) && (oidx_l[2] == la_wd1_q)));
    wire la_sw_safe = (la_wn_q <= 2'd2) && !la_ov0 && !la_ov1 && !la_ov2;
    // CS-5 5B: same-wave RAW bypass.  When N's ENTIRE write set is the
    // single W_WB row (la_wn_q==1, la_wd0_q==wreg_q, wb_fwd_v_q) and N+1
    // runs the SAME wave (wave_q==la_execw_q), the overlap la_ov* is not a
    // hazard: wb_q still holds N's result and the cutover merges it over
    // the act_w/wbm_q write mask into va_q[k].  Restricting to la_wn_q==1
    // guarantees every overlap is with la_wd0_q==wreg_q (la_wd1_q is
    // stale), and wave_q==la_execw_q guarantees act_w=cmask_q[N's wave]
    // and the same RF row — so a wave-switch can never mis-forward.
    wire wb_fwd_safe = WavePipeEn && wb_fwd_v_q && (la_wn_q == 2'd1) &&
                       (la_wd0_q == wreg_q) && (wave_q == la_execw_q);
    wire la_sw_safe_eff = la_sw_safe || wb_fwd_safe;
    // TP3a-3d cutover gate: LaCutEn is a module parameter (default 1 —
    // verified correct on the full suite).  -GLaCutEn=0 restores pure
    // observational behaviour for A/B cycle measurement.  The same-wave
    // RAW gate is relaxed to (diff-wave) OR (same-wave with proven
    // disjoint write/read sets via la_sw_safe, or a single forwardable
    // W_WB write via wb_fwd_safe).
    wire la_fire = LaCutEn && la_cut_ok && la_full_w &&
                   ((wave_q != la_execw_q) || la_sw_safe_eff) &&
                   (la_waveq_q == wave_q) &&
                   (32'(pc_q[wave_q]) + 32'(la_wc_l) <= 32'(ShaderWords));

    // ---- CS-5b W_WB-time cutover ---------------------------------------
    // The same la_fire commit evaluated one state earlier, while N's
    // writeback (rf_we -> {wave_q,wreg_q}/wb_q) is still in flight.  N+1's
    // wave is the fused path's pick_nq and its pc is wb_npc_w; pick2_w is
    // the post-N+1 pick (f_pick_nq re-evaluated in N+1's wave context —
    // wfin_q/wbar_q are stable across a non-terminator N/N+1 pair, so it
    // equals the pick_nq the W_F0/W_F1 paths would see one cycle later)
    // and re-arms la_base_q for N+2 exactly as the W_F0 cutover does.
    int pick2_w;
    always_comb pick2_w = f_pick2_nq(wave_q);
    // N+1 continues N's wave iff the retire pick is wave_q itself.
    wire wb_same_w = (pick_nq == int'(wave_q));
    // N+1's pc: same-wave successor pc_q[wave_q]+wc_q, else the picked
    // wave's pending pc — identical to la_base_q's W_F1 formula.
    wire [15:0] wb_npc_w =
        ((pick_nq >= 0) && !wb_same_w) ? pc_q[pick_nq[RL-1:0]]
                                       : (pc_cur_q + wc_q);
    // Same-wave RAW: N's ENTIRE write set must be the single W_WB row —
    // la_wn_q/la_wd* describe N's commits BEFORE this W_WB edge, so
    // la_wn_q==0 means wreg_q is the only dest; la_wn_q==1&&la_wd0_q==
    // wreg_q means an earlier commit already named the same dest (the
    // W_WB write is still the last/only distinct target).  Anything
    // else (>1 distinct dest, or one different dest plus wreg_q) blocks.
    // Diff-wave N+1 reads another wave's RF row -> va_l is exact.
    wire wb_raw_ok = !wb_same_w ||
                     (la_wn_q == 2'd0) ||
                     ((la_wn_q == 2'd1) && (la_wd0_q == wreg_q));
    // st_q==W_WB is part of the predicate: the la always_ff consults this
    // on every rf_we commit, and only the W_WB writeback may reset
    // la_wn_q for the committed N+1.
    wire wb_can_fold_w;
    assign wb_can_fold_w = WavePipeEn && !wb2_q && (pick_nq >= 0) && !budget_exceeded_w;
    wire wb_la_fire_w = wb_can_fold_w && LaCutEn && (st_q == W_WB) &&
                        la_l_vld && la_l_hit && la_ops_rdy &&
                        (nva_l <= 3'd3) && la_full_w &&
                        (la_base_q == wb_npc_w) &&
                        (la_waveq_q == pick_nq[RL-1:0]) &&
                        (32'(wb_npc_w) + 32'(la_wc_l) <= 32'(ShaderWords)) &&
                        wb_raw_ok;

    // Both lookahead paths present the same operand bank. The serial
    // stream updates just its addressed word, never the unused tail.
    wire ops_shadow_w, ops_serial_w;
    assign ops_shadow_w = !wait_expired_q && ((st_q == W_F0 && la_fire) || wb_la_fire_w);
    assign ops_serial_w = !wait_expired_q && st_q == W_LD1;
    for (genvar k = 0; k < OPB; k++) begin : gen_operand_bank
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) ops_q[k] <= '0;
        else if (ops_shadow_w && la_word_valid_w[k]) ops_q[k] <= ops_l[k];
        else if (ops_serial_w && vk_q[4:0] == 5'(k)) ops_q[k] <= prog_data_i;
      end
    end

    // ---- shmod read port addresses ------------------------------------------
    logic [15:0] pa_w;
    logic [9:0]  ty_w, rm_w, mb_w, fn_w, pt_w;
    logic [9:0]  cty2_q, al_ty2_q;
    // OpPhi pair decode (combinational; used by W_PH1 and the rm port)
    wire [4:0]   ph_npi = phr_q[4:0];
    wire [15:0]  phv_c  = (pi_q < ph_npi[2:0]) ? phr_q[32*pi_q + 32 +: 16]
                                               : phr_q[47:32];
    wire [15:0]  php_c  = phr_q[32*pi_q + 48 +: 16];
    always_comb pa_w = (st_q == W_LD0 || st_q == W_LD1) ? pa_ld_q : pc_cur_q;
    always_comb begin
      ty_w = '0;
      unique case (st_q)
        W_TY0:  ty_w = ops_q[0][9:0];
        W_OT0:  ty_w = oty_id_q;
        W_CC0:  ty_w = vty_q[vk_q[1:0]];
        W_CM0:  ty_w = vty_q[vk_q[1:0]];
        W_MS0:  ty_w = vty_q[0];
        W_MS1:  ty_w = vty_q[1];
        W_CHT0: ty_w = cty_q;
        W_CHE0: ty_w = cty2_q;
        W_AL0:  ty_w = vty_q[0];
        W_AL2:  ty_w = al_ty_q;
        W_AL6:  ty_w = al_ty2_q;
        W_AG0:  ty_w = ag_ct_q;
        W_AGE0: ty_w = agf_a_q[ag_top][9:0];
        W_AW0:  ty_w = aw_ty_q;
        W_AWE0: ty_w = aw_ty_q;
        W_AK2:  ty_w = ak_ty_q;
        default: ;
      endcase
    end
    always_comb begin
      rm_w = '0;
      unique case (st_q)
        W_FN0:  rm_w = ops_q[1][9:0];
        W_FN2:  rm_w = (3 + 32'(fpk_q) < OPB) ? ops_q[3 + fpk_q][9:0] : '0;
        W_FR0:  rm_w = ops_q[0][9:0];
        W_RMI:  rm_w = (vk_q >= 6'(nva_q)) ? ops_q[1][9:0] : f_opid10(opc_q, vk_q, ops_q);
        W_CV1, W_RV1: rm_w = f_opid10(opc_q, vk_q + 16'd1, ops_q);
        W_IR0:  rm_w = res_id_q;
        W_RW0:  rm_w = ops_q[1][9:0];
        W_PH0:  rm_w = ops_q[1][9:0];
        W_PH1:  rm_w = phv_c[9:0];
        W_AK0:  rm_w = ops_q[ak_k_q[4:0] + 5'd2][9:0];
        default: ;
      endcase
    end
    always_comb begin
      mb_w = '0; fn_w = '0; pt_w = '0;
      unique case (st_q)
        W_FN0:  fn_w = ops_q[2][9:0];
        W_FN2:  pt_w = 10'(frow_q[27:16] + 12'(fpk_q));
        W_CHM0, W_AL4, W_AWM0: mb_w = cmb_q;
        W_AGM0: mb_w = 10'(agf_a_q[ag_top] + agf_i_q[ag_top]);
        default: ;
      endcase
    end
    logic [9:0]     cf_jmp;   // declared early: blk_id_o needs it
    logic           cf_jok, cf_done_w, cf_run_q;
    assign rd_slot_o   = slot_q;
    // TP3a-3a: borrow the instruction port for lookahead prefetch outside
    // the live fetch/stream states {W_F0,W_F1,W_LD0,W_LD1}; la_ok is the
    // exact complement, so prog_data_i can never return a needed live word
    // while la_addr is driven (see the la_ok note above).
    assign prog_addr_o = la_ok ? la_addr : pa_w;
    // TP3a-3f: port 1's dedicated lookahead address.  During la_ok it is the
    // pair's word B (la_addr+1); during the W_LD0/W_LD1 operand-load window
    // (la_ok=0, la_fe_ok=1) it is la_addr itself so port 1 streams N+1's
    // words at 1/cycle while port 0 streams N's operands.  Outside both
    // windows it holds la_addr (stale but never captured — la_fe_v_q and
    // la_v_q are both 0 there).
    wire ld0_cst_v_w = fast_q && (st_q == W_LD0) && (nva_q != 3'd0) && (otag_q[0] == APU_SH_RT_CONST);
    wire ld1_cst_v_w = (st_q == W_LD1) && ld1_cst_v_q;
    assign prog_addr2_o = la_fe_ok ? la_addr_q : la_addr_p1_q;
    assign type_id_o    = ty_w;
    assign const_id_o   = la_cst_issue    ? la_cst_oid_q
                        : (st_q == W_PH2) ? phv_id_q
                        : ld0_cst_v_w     ? oid_q[0]
                        : ld1_cst_v_w     ? ld1_cst_oid_q
                        : res_id_q;
    assign memb_id_o   = mb_w;
    assign rm_id_o     = rm_w;
    assign func_id_o   = fn_w;
    assign parm_id_o   = pt_w;
    assign init_id_o   = init_i_q[9:0];
    assign blk_id_o    = (st_q == W_CF0 && cf_done_w && cf_jok) ? cf_jmp
                                                                : ops_q[0][9:0];
    assign phi_id_o    = ops_q[1][9:0];

    // Low-FO4 8-bit shift-add helpers (eliminates 34b & 25b Muls in int_alu & txr0!)
    function automatic logic signed [17:0] f_dot_mul9(
        input logic signed [8:0] a, input logic signed [8:0] b);
      logic signed [17:0] ax, s0, s1;
      ax = {{9{a[8]}}, a};
      s0 = (b[0] ? ax        : 18'sd0) + (b[1] ? (ax <<< 1) : 18'sd0) +
           (b[2] ? (ax <<< 2) : 18'sd0) + (b[3] ? (ax <<< 3) : 18'sd0);
      s1 = (b[4] ? (ax <<< 4) : 18'sd0) + (b[5] ? (ax <<< 5) : 18'sd0) +
           (b[6] ? (ax <<< 6) : 18'sd0) + (b[7] ? (ax <<< 7) : 18'sd0) -
           (b[8] ? (ax <<< 8) : 18'sd0);
      return s0 + s1;
    endfunction
    function automatic logic [24:0] f_mul16x8_sa(
        input logic [15:0] a, input logic [7:0] b);
      logic [24:0] ax, s0, s1;
      ax = {9'h0, a};
      s0 = (b[0] ? ax        : 25'h0) + (b[1] ? (ax << 1) : 25'h0) +
           (b[2] ? (ax << 2) : 25'h0) + (b[3] ? (ax << 3) : 25'h0);
      s1 = (b[4] ? (ax << 4) : 25'h0) + (b[5] ? (ax << 5) : 25'h0) +
           (b[6] ? (ax << 6) : 25'h0) + (b[7] ? (ax << 7) : 25'h0);
      return s0 + s1;
    endfunction

    // ---- integer combinational ALU ------------------------------------------
    vt_t int_alu;
    vt_t int_alu2;                   // G3a-i: second result row
    // wbm_res (the int_alu writeback word count) is declared above
    // ph_nc — scalar-64 OpPhi masks share it.
    always_comb begin
      int_alu = '0;
      unique case (opc_q)
        126: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = ~va_q[0][l][c] + 1;
        127: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {~va_q[0][l][c][31], va_q[0][l][c][30:0]};
        128: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] + va_q[1][l][c];
        130: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] - va_q[1][l][c];
        132: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] * va_q[1][l][c];
        194: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] >> va_q[1][l][c][4:0];
        195: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = $signed(va_q[0][l][c]) >>>
                               va_q[1][l][c][4:0];
        196: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] << va_q[1][l][c][4:0];
        197: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] | va_q[1][l][c];
        198: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] ^ va_q[1][l][c];
        199: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = va_q[0][l][c] & va_q[1][l][c];
        200: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = ~va_q[0][l][c];
        107: // OpImageQuerySamples (MSAA sample count)
          for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
            int_alu[l][c] = (c == 0) ? 32'd1 : 32'd0;
        // 113,114,115,116 execute via 2-stage W_IALU / W_FCV0 -> W_WB!
        117,120,124,16'd5631:
          for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
            int_alu[l][c] = va_q[0][l][c];
        16'd401: // OpPtrEqual
          for (int l = 0; l < LAN; l++)
            int_alu[l][0] = {31'h0, (va_q[0][l][0] == va_q[1][l][0]) &&
                                    (va_q[0][l][1] == va_q[1][l][1])};
        16'd402: // OpPtrNotEqual
          for (int l = 0; l < LAN; l++)
            int_alu[l][0] = {31'h0, (va_q[0][l][0] != va_q[1][l][0]) ||
                                    (va_q[0][l][1] != va_q[1][l][1])};
        // OpSDot/UDot/SUDot/*AccSat (4450..4455) execute via 2-stage W_DOT0 -> W_WB!
        // Vulkan 1.1-1.4 Subgroup + Clustered + RotateKHR (8-lane wave, H-PT6 O(log2 8) trees!)
        // 333,336,338,342,4431,5110,5111 execute via W_IALU0 -> W_IALU -> W_WB!
        16'd334: begin // OpGroupNonUniformAll
          logic [LAN-1:0] l_ok;
          for (int l = 0; l < LAN; l++) l_ok[l] = !act_alu_q[l] || (|va_q[0][l][0]);
          for (int l = 0; l < LAN; l++) int_alu[l][0] = {31'h0, &l_ok};
        end
        16'd335: begin // OpGroupNonUniformAny
          logic [LAN-1:0] l_nz;
          for (int l = 0; l < LAN; l++) l_nz[l] = act_alu_q[l] && (|va_q[0][l][0]);
          for (int l = 0; l < LAN; l++) int_alu[l][0] = {31'h0, |l_nz};
        end
        16'd337: begin // OpGroupNonUniformBroadcast
          logic [2:0] src; src = va_q[1][0][0][2:0];
          for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
            int_alu[l][c] = va_q[0][src][c];
        end
        16'd339: begin // OpGroupNonUniformBallot
          logic [7:0] bm8;
          bm8 = '0;
          for (int l = 0; l < LAN; l++) bm8[l] = act_alu_q[l] && (|va_q[0][l][0]);
          for (int l = 0; l < LAN; l++) begin
            int_alu[l][0] = {24'h0, bm8}; int_alu[l][1] = 32'h0;
            int_alu[l][2] = 32'h0;        int_alu[l][3] = 32'h0;
          end
        end
        16'd340: for (int l = 0; l < LAN; l++)
          int_alu[l][0] = {31'h0, va_q[0][l][0][l]};
        16'd341: for (int l = 0; l < LAN; l++)
          int_alu[l][0] = {31'h0, va_q[0][l][va_q[1][l][0][6:5]][va_q[1][l][0][4:0]]};
        16'd343: for (int l = 0; l < LAN; l++)
          int_alu[l][0] = (|(va_q[0][l][0][7:0] & SubgroupMask)) ? {29'h0, f_ctz8(va_q[0][l][0][7:0] & SubgroupMask)} : 32'h0;
        16'd344: for (int l = 0; l < LAN; l++)
          int_alu[l][0] = (|(va_q[0][l][0][7:0] & SubgroupMask)) ? {29'h0, f_msb8(va_q[0][l][0][7:0] & SubgroupMask)} : 32'h0;
        16'd345: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
          int_alu[l][c] = va_q[0][va_q[1][l][0][2:0]][c];
        16'd346: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
          int_alu[l][c] = va_q[0][3'(l) ^ va_q[1][l][0][2:0]][c];
        16'd347: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
          int_alu[l][c] = va_q[0][(l >= int'(va_q[1][l][0][2:0]))
                                  ? 3'(l - int'(va_q[1][l][0][2:0])) : 3'(l)][c];
        16'd348: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
          int_alu[l][c] = va_q[0][(l + int'(va_q[1][l][0][2:0]) < LAN)
                                  ? 3'(l + int'(va_q[1][l][0][2:0])) : 3'(l)][c];
        16'd365: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
          int_alu[l][c] = va_q[0][{l[2], va_q[1][l][0][1:0]}][c];
        16'd366: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++) begin
          logic [1:0] qoff;
          qoff = (va_q[1][l][0][1:0] == 2'd0) ? (l[1:0] ^ 2'd1) :
                 (va_q[1][l][0][1:0] == 2'd1) ? (l[1:0] ^ 2'd2) : (l[1:0] ^ 2'd3);
          int_alu[l][c] = va_q[0][{l[2], qoff}][c];
        end
        // Subgroup scan/reduce (349..364) executes via per-lane W_SGR -> W_SGRF -> W_WB!
        // SPIR-V numbering (grammar): 172/173 u>/s>, 174/175 u>=/s>=,
        // 176/177 u</s<, 178/179 u<=/s<=
        170: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] == va_q[1][l][c]};
        171: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] != va_q[1][l][c]};
        172: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] > va_q[1][l][c]};
        173: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                $signed(va_q[0][l][c]) >
                                $signed(va_q[1][l][c])};
        174: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] >= va_q[1][l][c]};
        175: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                $signed(va_q[0][l][c]) >=
                                $signed(va_q[1][l][c])};
        176: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] < va_q[1][l][c]};
        177: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                $signed(va_q[0][l][c]) <
                                $signed(va_q[1][l][c])};
        178: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, va_q[0][l][c] <= va_q[1][l][c]};
        179: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                $signed(va_q[0][l][c]) <=
                                $signed(va_q[1][l][c])};
        164: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                (|va_q[0][l][c]) == (|va_q[1][l][c])};
        165: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                (|va_q[0][l][c]) != (|va_q[1][l][c])};
        166: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                (|va_q[0][l][c]) | (|va_q[1][l][c])};
        167: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0,
                                (|va_q[0][l][c]) & (|va_q[1][l][c])};
        168: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
               int_alu[l][c] = {31'h0, ~(|va_q[0][l][c])};
        // 169 executes via W_IALU0 -> W_IALU -> W_WB!
        // ---- G3a-i scalar/vector misc --------------------------------
        1,83,400: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                 int_alu[l][c] = (opc_q == 1) ? 32'h0 : va_q[0][l][c];
        // OpVectorExtractDynamic: comp index = va1[l][0] (&3 wrap)
        77:    for (int l = 0; l < LAN; l++)
                 int_alu[l][0] = va_q[0][l][va_q[1][l][0][1:0]];
        // OpVectorInsertDynamic: index = va2[l][0] (&3), value = va1
        78:    for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                 int_alu[l][c] = (c[1:0] == va_q[2][l][0][1:0])
                               ? va_q[1][l][0] : va_q[0][l][c];
        // OpIAddCarry / OpISubBorrow / Op{U,S}MulExtended: struct
        // result = flat interleaved {lo,hi} word pairs per input comp
        // (model order) — comps 0/1 → row 0 via int_alu, comps 2/3 →
        // row 1 via int_alu2 (W_WB2 writes it)
        149: // OpIAddCarry
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [32:0] s33;
            s33 = {1'b0, va_q[0][l][p]} + {1'b0, va_q[1][l][p]};
            int_alu[l][2*p]     = s33[31:0];
            int_alu[l][2*p + 1] = {31'h0, s33[32]};
          end
        150: // OpISubBorrow
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            int_alu[l][2*p]     = va_q[0][l][p] - va_q[1][l][p];
            int_alu[l][2*p + 1] = {31'h0, (va_q[0][l][p] < va_q[1][l][p])};
          end
        151: // OpUMulExtended
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [63:0] pr;
            pr = {32'h0, va_q[0][l][p]} * {32'h0, va_q[1][l][p]};
            int_alu[l][2*p]     = pr[31:0];
            int_alu[l][2*p + 1] = pr[63:32];
          end
        152: // OpSMulExtended
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [63:0] pr;
            pr = 64'($signed(va_q[0][l][p]) * $signed(va_q[1][l][p]));
            int_alu[l][2*p]     = pr[31:0];
            int_alu[l][2*p + 1] = pr[63:32];
          end
        // 154,155,156,157,201,202,203 execute via W_IALU0 / W_BF0 -> W_WB!
        204:   for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                 for (int b = 0; b < 32; b++)           // BitReverse
                   int_alu[l][c][b] = va_q[0][l][c][31 - b];
        205:   for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                 int_alu[l][c] = 32'($countones(va_q[0][l][c]));
        // GLSL.std.450 logic-only ops (xnum_q = extinst number)
        12: unique case (xnum_q)
          4:  for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = {1'b0, va_q[0][l][c][30:0]};       // FAbs
          5:  for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = va_q[0][l][c][31]
                                ? ~va_q[0][l][c] + 1 : va_q[0][l][c];
          6:  for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] =
                  f_nan(va_q[0][l][c]) ? va_q[0][l][c] :
                  (va_q[0][l][c][30:0] == 0) ? 32'h0 :
                  va_q[0][l][c][31] ? 32'hBF80_0000 : 32'h3F80_0000;
          7:  for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = (va_q[0][l][c] == 0) ? 0 :
                  va_q[0][l][c][31] ? 32'hFFFF_FFFF : 32'd1;     // SSign
          38: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = (va_q[0][l][c] < va_q[1][l][c])
                                ? va_q[0][l][c] : va_q[1][l][c]; // UMin
          39: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = ($signed(va_q[0][l][c]) <
                                 $signed(va_q[1][l][c]))
                                ? va_q[0][l][c] : va_q[1][l][c]; // SMin
          41: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = (va_q[0][l][c] > va_q[1][l][c])
                                ? va_q[0][l][c] : va_q[1][l][c]; // UMax
          42: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = ($signed(va_q[0][l][c]) >
                                 $signed(va_q[1][l][c]))
                                ? va_q[0][l][c] : va_q[1][l][c]; // SMax
          44: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = (va_q[0][l][c] < va_q[1][l][c])
                                ? va_q[1][l][c]
                                : (va_q[0][l][c] > va_q[2][l][c]
                                   ? va_q[2][l][c] : va_q[0][l][c]);
          45: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = ($signed(va_q[0][l][c]) <
                                 $signed(va_q[1][l][c]))
                                ? va_q[1][l][c]
                                : ($signed(va_q[0][l][c]) >
                                   $signed(va_q[2][l][c])
                                   ? va_q[2][l][c] : va_q[0][l][c]);
          48: for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                int_alu[l][c] = t0_q[l][c] ? 32'h0 : 32'h3F80_0000;
          // 73,74,75 execute via W_IALU0 -> W_IALU -> W_WB!
          default: ;
        endcase
        default: ;
      endcase
    end

    // Per-lane 1-bit go_q driven IALU pipeline (0 st_q fanout, < 15 FO4!)
    vt_t ialu_res_q, ialu_bs_q;
    logic [31:0] ialu_msb_v_q   [LAN][VEC];
    logic [7:0]  ialu_pop_bv_q  [LAN];
    logic [2:0]  ialu_rot_src_q [LAN];
    logic [31:0] ialu_ref_q     [VEC];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int c = 0; c < VEC; c++) ialu_ref_q[c] <= '0;
      end else begin
        for (int c = 0; c < VEC; c++) ialu_ref_q[c] <= va_q[0][act_ctz_q][c];
      end
    end
    for (genvar gil = 0; gil < LAN; gil++) begin : g_ialu_pipe
      logic        eq336_q, go1_q;
      logic [1:0]  fcls_fmt_q;
      logic        fcls_nan64_q [2], fcls_inf64_q [2];
      logic        fcls_nan32_q [VEC], fcls_inf32_q [VEC], fcls_nan16_q [VEC], fcls_inf16_q [VEC];
      wire [7:0] m8_w = (ops_q[3] == 32'd1) ? 8'(8'hff >> (7 - gil))
                      : (ops_q[3] == 32'd2) ? 8'(8'hff >> (8 - gil))
                                            : 8'hff;
      wire [2:0] rmask_w = (wc_q == 16'd7) ? (va_q[2][0][0][2:0] - 3'd1) : 3'(LAN - 1);
      wire [VEC-1:0] eqc_w;
      for (genvar gc = 0; gc < VEC; gc++) begin : g_eqc
        assign eqc_w[gc] = (gc >= ot_comps_q) ||
                           ((va_q[0][gil][gc][15:0]  == ialu_ref_q[gc][15:0]) &&
                            (va_q[0][gil][gc][31:16] == ialu_ref_q[gc][31:16]));
      end
      localparam int QBASE = (gil / 4) * 4;
      wire [3:0] qvotes_w = {|va_q[0][QBASE+3][0], |va_q[0][QBASE+2][0],
                             |va_q[0][QBASE+1][0], |va_q[0][QBASE+0][0]};
      // Unconditional Stage 0 (zero ialu_go_q enable fanout -> saves -14.5 FO4!)
      logic is_smsb_q;
      logic       ialu_bs_nz_q [VEC];
      logic [1:0] ialu_bs_bi_q [VEC];
      logic [7:0] ialu_bs_b_q  [VEC];
      wire        is_ctz_w = (xnum_q == 7'd73);
      for (genvar gc = 0; gc < VEC; gc++) begin : g_bs0
        wire [31:0] v_w = (is_smsb_q && va_q[0][gil][gc][31]) ? ~va_q[0][gil][gc] : va_q[0][gil][gc];
        wire nz0 = |v_w[7:0], nz1 = |v_w[15:8], nz2 = |v_w[23:16], nz3 = |v_w[31:24];
        wire [1:0] ctz_bi = nz0 ? 2'd0 : (nz1 ? 2'd1 : (nz2 ? 2'd2 : 2'd3));
        wire [1:0] msb_bi = nz3 ? 2'd3 : (nz2 ? 2'd2 : (nz1 ? 2'd1 : 2'd0));
        wire [1:0] bi_w   = is_ctz_w ? ctz_bi : msb_bi;
        logic [7:0] bsel_w;
        always_comb begin
          unique case (bi_w)
            2'd0: bsel_w = v_w[7:0];
            2'd1: bsel_w = v_w[15:8];
            2'd2: bsel_w = v_w[23:16];
            default: bsel_w = v_w[31:24];
          endcase
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            ialu_bs_nz_q[gc] <= 1'b0;
            ialu_bs_bi_q[gc] <= 2'd0;
            ialu_bs_b_q[gc]  <= 8'h0;
          end else begin
            ialu_bs_nz_q[gc] <= (nz0 | nz1) | (nz2 | nz3);
            ialu_bs_bi_q[gc] <= bi_w;
            ialu_bs_b_q[gc]  <= bsel_w;
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          for (int c = 0; c < VEC; c++) begin
            ialu_msb_v_q[gil][c] <= '0;
            fcls_nan32_q[c] <= 1'b0; fcls_inf32_q[c] <= 1'b0;
            fcls_nan16_q[c] <= 1'b0; fcls_inf16_q[c] <= 1'b0;
          end
          fcls_nan64_q[0] <= 1'b0; fcls_nan64_q[1] <= 1'b0;
          fcls_inf64_q[0] <= 1'b0; fcls_inf64_q[1] <= 1'b0;
          fcls_fmt_q <= '0; is_smsb_q <= 1'b0;
          ialu_pop_bv_q[gil]  <= '0;
          ialu_rot_src_q[gil] <= '0;
          eq336_q             <= 1'b0;
          go1_q               <= 1'b0;
        end else begin
          go1_q     <= ialu_go_q[gil];
          is_smsb_q <= (xnum_q == 7'd74);
          for (int c = 0; c < VEC; c++) begin
            ialu_msb_v_q[gil][c] <= (is_smsb_q && va_q[0][gil][c][31]) ? ~va_q[0][gil][c] : va_q[0][gil][c];
            fcls_nan32_q[c] <= f_nan(va_q[0][gil][c]);
            fcls_inf32_q[c] <= (va_q[0][gil][c][30:23] == 8'hFF) && (va_q[0][gil][c][22:0] == 23'h0);
            fcls_nan16_q[c] <= (va_q[0][gil][c][14:10] == 5'h1F) && (va_q[0][gil][c][9:0] != 10'h0);
            fcls_inf16_q[c] <= (va_q[0][gil][c][14:10] == 5'h1F) && (va_q[0][gil][c][9:0] == 10'h0);
          end
          for (int r = 0; r < 2; r++) begin
            fcls_nan64_q[r] <= (va_q[0][gil][2*r+1][30:20] == 11'h7FF) &&
                               ((|va_q[0][gil][2*r+1][19:0]) || (|va_q[0][gil][2*r]));
            fcls_inf64_q[r] <= (va_q[0][gil][2*r+1][30:20] == 11'h7FF) &&
                               (va_q[0][gil][2*r+1][19:0] == 20'h0) && (va_q[0][gil][2*r] == 32'h0);
          end
          fcls_fmt_q          <= (ot_sz_q[15:3] == {10'h0, ot_comps_q}) ? 2'd2
                               : (ot_sz_q[15:1] == {12'h0, ot_comps_q}) ? 2'd1 : 2'd0;
          ialu_pop_bv_q[gil]  <= va_q[0][gil][0][7:0] & m8_w & SubgroupMask;
          ialu_rot_src_q[gil] <= (3'(gil) & ~rmask_w) | ((3'(gil) + va_q[1][gil][0][2:0]) & rmask_w);
          eq336_q             <= !act_alu_q[gil] || (&eqc_w);
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          for (int c = 0; c < VEC; c++) ialu_bs_q[gil][c] <= '0;
        end else if (go1_q) begin
          for (int c = 0; c < VEC; c++) begin
            ialu_bs_q[gil][c] <= !ialu_bs_nz_q[c]
                               ? 32'hFFFF_FFFF
                               : {27'h0, ialu_bs_bi_q[c],
                                  is_ctz_w ? f_ctz8(ialu_bs_b_q[c]) : f_msb8(ialu_bs_b_q[c])};
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= '0;
        end else if (go1_q) begin
          unique case (opc_q)
            16'd113: begin
              if ((rsz_q == 16'd8) && (ot_sz_q <= 16'd4)) begin
                ialu_res_q[gil][0] <= (ot_sz_q == 16'd1) ? {24'h0, va_q[0][gil][0][7:0]}
                                    : (ot_sz_q == 16'd2) ? {16'h0, va_q[0][gil][0][15:0]}
                                                         : va_q[0][gil][0];
                ialu_res_q[gil][1] <= 32'h0;
                ialu_res_q[gil][2] <= 32'h0;
                ialu_res_q[gil][3] <= 32'h0;
              end else begin
                for (int c = 0; c < VEC; c++)
                  ialu_res_q[gil][c] <= ((rsz_q == 16'd1) || (ot_sz_q == 16'd1)) ? {24'h0, va_q[0][gil][c][7:0]}
                                      : ((rsz_q == 16'd2) || (ot_sz_q == 16'd2)) ? {16'h0, va_q[0][gil][c][15:0]}
                                                                                 : va_q[0][gil][c];
              end
            end
            16'd114: begin
              if ((rsz_q == 16'd8) && (ot_sz_q <= 16'd4)) begin
                ialu_res_q[gil][0] <= (ot_sz_q == 16'd1) ? {{24{va_q[0][gil][0][7]}},  va_q[0][gil][0][7:0]}
                                    : (ot_sz_q == 16'd2) ? {{16{va_q[0][gil][0][15]}}, va_q[0][gil][0][15:0]}
                                                         : va_q[0][gil][0];
                ialu_res_q[gil][1] <= (ot_sz_q == 16'd1) ? {32{va_q[0][gil][0][7]}}
                                    : (ot_sz_q == 16'd2) ? {32{va_q[0][gil][0][15]}}
                                                         : {32{va_q[0][gil][0][31]}};
                ialu_res_q[gil][2] <= 32'h0;
                ialu_res_q[gil][3] <= 32'h0;
              end else begin
                for (int c = 0; c < VEC; c++)
                  ialu_res_q[gil][c] <= ((rsz_q == 16'd1) || (ot_sz_q == 16'd1)) ? {{24{va_q[0][gil][c][7]}},  va_q[0][gil][c][7:0]}
                                      : ((rsz_q == 16'd2) || (ot_sz_q == 16'd2)) ? {{16{va_q[0][gil][c][15]}}, va_q[0][gil][c][15:0]}
                                                                                 : va_q[0][gil][c];
              end
            end
            16'd154: begin
              ialu_res_q[gil]    <= '0;
              ialu_res_q[gil][0] <= {31'h0,
                (|va_q[0][gil][0]) | (ot_comps_q > 3'd1 && (|va_q[0][gil][1])) |
                (ot_comps_q > 3'd2 && (|va_q[0][gil][2])) |
                (ot_comps_q > 3'd3 && (|va_q[0][gil][3]))};
            end
            16'd155: begin
              ialu_res_q[gil]    <= '0;
              ialu_res_q[gil][0] <= {31'h0,
                (|va_q[0][gil][0]) & (ot_comps_q < 3'd2 || (|va_q[0][gil][1])) &
                (ot_comps_q < 3'd3 || (|va_q[0][gil][2])) &
                (ot_comps_q < 3'd4 || (|va_q[0][gil][3]))};
            end
            16'd156: begin
              unique case (fcls_fmt_q)
                2'd2: begin
                  ialu_res_q[gil][0] <= (ot_comps_q > 3'd0) ? {31'h0, fcls_nan64_q[0]} : 32'h0;
                  ialu_res_q[gil][1] <= (ot_comps_q > 3'd1) ? {31'h0, fcls_nan64_q[1]} : 32'h0;
                  ialu_res_q[gil][2] <= 32'h0;
                  ialu_res_q[gil][3] <= 32'h0;
                end
                2'd1: for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= {31'h0, fcls_nan16_q[c]};
                default: for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= {31'h0, fcls_nan32_q[c]};
              endcase
            end
            16'd157: begin
              unique case (fcls_fmt_q)
                2'd2: begin
                  ialu_res_q[gil][0] <= (ot_comps_q > 3'd0) ? {31'h0, fcls_inf64_q[0]} : 32'h0;
                  ialu_res_q[gil][1] <= (ot_comps_q > 3'd1) ? {31'h0, fcls_inf64_q[1]} : 32'h0;
                  ialu_res_q[gil][2] <= 32'h0;
                  ialu_res_q[gil][3] <= 32'h0;
                end
                2'd1: for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= {31'h0, fcls_inf16_q[c]};
                default: for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= {31'h0, fcls_inf32_q[c]};
              endcase
            end
            16'd169: begin
              for (int c = 0; c < VEC; c++)
                ialu_res_q[gil][c] <= (|va_q[0][gil][(ot_comps_q > 3'd1) ? c[1:0] : 2'd0])
                                      ? va_q[1][gil][c] : va_q[2][gil][c];
            end
            16'd333: begin
              ialu_res_q[gil]    <= '0;
              ialu_res_q[gil][0] <= {31'h0, act_nz_q && (3'(gil) == act_ctz_q)};
            end
            16'd338: begin
              for (int c = 0; c < VEC; c++) ialu_res_q[gil][c] <= ialu_ref_q[c];
            end
            16'd5110, 16'd5111: begin
              ialu_res_q[gil]    <= '0;
              ialu_res_q[gil][0] <= {31'h0, (opc_q == 16'd5110) ? &(qvotes_w | ~act_alu_q[QBASE +: 4])
                                                                : |(qvotes_w &  act_alu_q[QBASE +: 4])};
            end
            default: ialu_res_q[gil] <= '0;
          endcase
        end
      end
    end
    wire [LAN-1:0] eq336_all_w;
    for (genvar geq = 0; geq < LAN; geq++) begin : g_eq336_w
      assign eq336_all_w[geq] = g_ialu_pipe[geq].eq336_q;
    end
    // integer extended results (OpIAddCarry carry, OpISubBorrow borrow,
    // OpUMulExtended hi, OpSMulExtended hi).
    always_comb begin
      int_alu2 = '0;
      unique case (opc_q)
        // 149-152 row 1 = interleaved {lo,hi} pairs for source comps
        // 2 and 3 (model order, see the int_alu arm)
        149: // OpIAddCarry row 1
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [32:0] s33;
            s33 = {1'b0, va_q[0][l][p + 2]} + {1'b0, va_q[1][l][p + 2]};
            int_alu2[l][2*p]     = s33[31:0];
            int_alu2[l][2*p + 1] = {31'h0, s33[32]};
          end
        150: // OpISubBorrow row 1
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            int_alu2[l][2*p]     = va_q[0][l][p + 2] - va_q[1][l][p + 2];
            int_alu2[l][2*p + 1] = {31'h0, (va_q[0][l][p + 2] < va_q[1][l][p + 2])};
          end
        151: // OpUMulExtended row 1
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [63:0] pr;
            pr = {32'h0, va_q[0][l][p + 2]} * {32'h0, va_q[1][l][p + 2]};
            int_alu2[l][2*p]     = pr[31:0];
            int_alu2[l][2*p + 1] = pr[63:32];
          end
        152: // OpSMulExtended row 1
          for (int l = 0; l < LAN; l++) for (int p = 0; p < 2; p++) begin
            logic [63:0] pr;
            pr = 64'($signed(va_q[0][l][p + 2]) * $signed(va_q[1][l][p + 2]));
            int_alu2[l][2*p]     = pr[31:0];
            int_alu2[l][2*p + 1] = pr[63:32];
          end
        // ExtInst struct results (ModfStruct/FrexpStruct): row 1 holds
        // the ipart/exp member, staged in t2 during the microsequence;
        // member1 starts at flat word m0 = member0's comp count, so a
        // straddling member (m0 < 4, rsz > 16) enters row 1 shifted.
        12: for (int l = 0; l < LAN; l++)
              for (int c = 0; c < 4; c++)
                int_alu2[l][c] =
                  (c + 4 - 4'(f_nc(ot_comps_q)) < 4)
                    ? t2_q[l][c + 4 - 4'(f_nc(ot_comps_q))] : 32'h0;
        default: for (int l = 0; l < LAN; l++)
                   int_alu2[l] = wb_q[l];
      endcase
    end

    // G3a-i: 32-bit integer atomic combinational ALU.  a = old memory
    // word (sb_rdata on the workgroup path, mem_rdata_i slice on the
    // SSBO path), b = operand word (va_q[1][lane][0]), c = CAS
    // comparator (va_q[2][lane][0]).  Atomicity is structural: one LSU,
    // one outstanding access, and wave_q changes only in W_SCHED —
    // i.e. between instructions — so the W_AT*/W_LS1 sequence can
    // never be split by a wave switch.
    function automatic logic [31:0] f_atomic(
        input logic [15:0] op, input logic [31:0] a,
        input logic [31:0] b, input logic [31:0] c);
      unique case (op)
        16'd227: f_atomic = a;                        // Load
        16'd228: f_atomic = b;                        // Store
        16'd229: f_atomic = b;                        // Exchange
        16'd230: f_atomic = (a == c) ? b : a;         // CompareExchange
        16'd232: f_atomic = a + 32'd1;                // IIncrement
        16'd233: f_atomic = a - 32'd1;                // IDecrement
        16'd234: f_atomic = a + b;                    // IAdd
        16'd235: f_atomic = a - b;                    // ISub
        16'd236: f_atomic = ($signed(a) < $signed(b)) ? a : b;
        16'd237: f_atomic = (a < b) ? a : b;
        16'd238: f_atomic = ($signed(a) < $signed(b)) ? b : a;
        16'd239: f_atomic = (a < b) ? b : a;
        16'd240: f_atomic = a & b;
        16'd241: f_atomic = a | b;
        16'd242: f_atomic = a ^ b;
        default: f_atomic = a;
      endcase
    endfunction
    // 64-bit (i64/u64) atomic RMW — the Int64Atomics counterpart of
    // f_atomic.  Operands a=old, b=value, c=comparator; min/max signed
    // compares use $signed so INT64_MIN/MAX/-1 discriminate correctly.
    function automatic logic [63:0] f_atomic64(
        input logic [15:0] op, input logic [63:0] a,
        input logic [63:0] b, input logic [63:0] c);
      unique case (op)
        16'd227: f_atomic64 = a;                      // Load
        16'd228: f_atomic64 = b;                      // Store
        16'd229: f_atomic64 = b;                      // Exchange
        16'd230: f_atomic64 = (a == c) ? b : a;       // CompareExchange
        16'd232: f_atomic64 = a + 64'd1;              // IIncrement
        16'd233: f_atomic64 = a - 64'd1;              // IDecrement
        16'd234: f_atomic64 = a + b;                  // IAdd
        16'd235: f_atomic64 = a - b;                  // ISub
        16'd236: f_atomic64 = ($signed(a) < $signed(b)) ? a : b;
        16'd237: f_atomic64 = (a < b) ? a : b;
        16'd238: f_atomic64 = ($signed(a) < $signed(b)) ? b : a;
        16'd239: f_atomic64 = (a < b) ? b : a;
        16'd240: f_atomic64 = a & b;
        16'd241: f_atomic64 = a | b;
        16'd242: f_atomic64 = a ^ b;
        default: f_atomic64 = a;
      endcase
    endfunction
    wire [31:0] atb_w = va_q[1][ls_lane_q[2:0]][0];
    wire [31:0] atc_w = va_q[2][ls_lane_q[2:0]][0];
    // 64-bit atomic operands: the value (slot 1) and comparator (slot 2)
    // RF rows carry the i64/u64 as {hi32,lo32} in words [1:0].
    wire [63:0] atb64_w = {va_q[1][ls_lane_q[2:0]][1],
                           va_q[1][ls_lane_q[2:0]][0]};
    wire [63:0] atc64_w = {va_q[2][ls_lane_q[2:0]][1],
                           va_q[2][ls_lane_q[2:0]][0]};
    wire [31:0] atomic_alu = (st_q == W_ATC)
        ? f_atomic(at_op_q,
                   mem_rdata_i[32'(ls_addr_q[2]) * 32 +: 32],
                   atb_w, atc_w)
        : f_atomic(at_op_q,
                   (ls_sc_q == APU_SH_SC_WORKGROUP) ? sb_rdata
                                                    : sc_rdata,
                   atb_w, atc_w);

    // ---- G3a-i f32<->f16 and ldexp (bit-exact ports of the model) ----
    function automatic logic [31:0] f_ldexp(input logic [31:0] w,
                                            input logic [31:0] e);
      logic        s;
      logic [7:0]  ex;
      logic [22:0] m;
      logic signed [31:0] ne;
      logic [23:0] fmn;
      logic [31:0] r, rem, half;
      logic [5:0]  sh;
      logic [4:0]  clz;
      begin
        s = w[31]; ex = w[30:23]; m = w[22:0];
        if (ex == 8'hFF || (ex == 0 && m == 0))
          f_ldexp = w;                          // inf/nan/zero pass
        else begin
          if (ex == 0) begin                    // denormal: normalize
            clz = 5'd0;
            for (int i = 22; i >= 0; i--)
              if (!m[i] && clz == 5'(22 - i)) clz = clz + 1;
            m  = (m << (clz + 1)) & 23'h7FFFFF;
            ne = 32'sd1 - $signed({27'h0, clz}) + $signed(e);
          end else
            ne = $signed({24'h0, ex}) + $signed(e);
          if (ne >= 255)
            f_ldexp = {s, 8'hFF, 23'h0};
          else if (ne <= 0) begin               // underflow: denorm RNE
            fmn = {1'b1, m};
            sh  = 6'(1 - ne);
            if (sh >= 25) f_ldexp = {s, 31'h0};
            else begin
              r    = {8'h0, fmn} >> sh;
              rem  = {8'h0, fmn} & ((32'h1 << sh) - 1);
              half = 32'h1 << (sh - 1);
              if (rem > half || (rem == half && r[0])) r = r + 1;
              f_ldexp = {s, r[30:0]};           // carry folds into exp
            end
          end else
            f_ldexp = {s, ne[7:0], m};
        end
      end
    endfunction

    // ---- G3a-i DM micro-program (Determinant / MatrixInverse) --------
    // DM_PROG is generated by tools/shader/gen_dmprog.py and mirrors
    // spirv_model.py's detn()/matinv() cofactor expansion op-for-op.
    // The operand matrix is staged column-by-column into dtm_q
    // (element m[c][r] = flat id c*4+r) before the program runs.
`include "g6lc_apu_dmprog.svh"
    wire [29:0] dmi = DM_PROG[dmp_q[8:0]];
    wire [4:0]  dm_op  = dmi[29:25];
    wire [6:0]  dm_dd  = dmi[24:18];
    wire [5:0]  dm_sa  = dmi[17:12], dm_sb = dmi[11:6],
                dm_sc  = dmi[5:0];
    // source id → unit operand spec {cmode=3 (per-slot comp), sel}
    function automatic logic [6:0] dm_ssel(input logic [5:0] id);
      if (id < 6'd16)       dm_ssel = {2'd3, 5'(S_DT0) + 5'(id[3:2])};
      else if (id < 6'd28)  dm_ssel = {2'd3, 5'(S_T0) + 5'((id-6'd16)>>2)};
      else if (id < 6'd44)  dm_ssel = {2'd3, 5'(S_DR0) + 5'((id-6'd28)>>2)};
      else if (id == 6'd60) dm_ssel = {2'd3, S_ONE};
      else                  dm_ssel = {2'd3, S_ZERO};
    endfunction
    // source comp index (per-slot comp arg) — flat id bits [1:0]
    function automatic logic [1:0] dm_ci(input logic [5:0] id);
      dm_ci = (id < 6'd44) ? id[1:0] : 2'd0;
    endfunction
    // destination id → {jdst, jdtx/ccc}
    wire [2:0] dm_jdst = (dm_dd < 7'd16) ? 3'd4 :
                         (dm_dd < 7'd28) ? 3'(3'd1 + 3'((dm_dd - 7'd16) >> 2)) :
                         (dm_dd < 7'd44) ? 3'd5 : 3'd0;
    wire [3:0] dm_jdtx = (dm_dd < 7'd16) ? dm_dd[3:0] :
                         (dm_dd < 7'd44) ? 4'(dm_dd - 7'd28) : 4'h0;
    // DM op → unit job: MUL/MULN/FMA/FMAN on the fma unit, DIV on the
    // divsqrt unit; MOV lowers to ADD(a, 0.0); ADD/SUB use b±c
    wire [4:0]  dm_xo  = (dm_op == 5'd1 || dm_op == 5'd2) ? 5'd2 :
                         (dm_op == 5'd3 || dm_op == 5'd8 ||
                          dm_op == 5'd7) ? 5'd0 :         // DIV: xop[0]=0
                         (dm_op == 5'd4) ? 5'd1 : 5'd3;
    wire        dm_neg = (dm_op == 5'd2) || (dm_op == 5'd6);
    wire [6:0]  dm_sa_w = dm_ssel(dm_sa);
    wire [6:0]  dm_sb_w = (dm_op == 5'd8) ? dm_ssel(dm_sa)
                                        : dm_ssel(dm_sb);
    wire [6:0]  dm_sc_w = (dm_op == 5'd8) ? {2'd3, S_ZERO}
                                        : dm_ssel(dm_sc);

    // stored/loaded word for the current (lane,word) cursor: matrix
    // operands read/write column rows (rf or the latched const row)
    wire [2:0]  ls_wc = (ls_mat_q || ls_agg_q) ? lcc_q
                                               : {1'b0, ls_comp_q[1:0]};
    // matrix access shape: comps per column / column count, keyed on
    // whether the operand (store) or the result (load) is the matrix
    // (nets declared above, before ls_adv)
    assign ls_ccn = ls_store_q ? ot_comps_q : 3'(f_nc(rcomps_q));
    assign ls_ccl = ls_store_q ? ot_cols_q  : rcols_q;
    // rcols*rcomps as a 5-bit shift-add: identical mod-32 result to '*'
    // without an atomic Mul node on the load/store decode path.
    wire [4:0] lsm_colsxcomps_w =
          (rcomps_q[0] ? 5'(rcols_q) : 5'd0) +
          (rcomps_q[1] ? (5'(rcols_q) << 1) : 5'd0) +
          (rcomps_q[2] ? (5'(rcols_q) << 2) : 5'd0);
    // OpLoad/OpStore scalar-64 word count: 2 when the accessed type is a
    // >32-bit scalar, else ncomp_q.  The size is the load result (rsz_q)
    // or the stored value (ot_sz_q); both are fresh for opcodes 61/62.
    // ncomp_q==1 gates out vectors/matrices (wide-element vectors are
    // outside the word-per-component model) and every other LSU opcode.
    // Store-ness uses (opc_q==62) not ls_store_q: ls_store_q is only
    // registered at W_EX (nonblocking), so a combinational read here in
    // the same W_EX that latches wbm_q would see the PREVIOUS op's flag
    // — an OpLoad right after an OpStore would take the store branch and
    // drop the high word of a 64-bit result.  opc_q is stable through the
    // whole instruction, so it is correct in every ls_mw consumer.
    logic        ls_is_61_62_q, ls_is_62_q;
    logic [4:0]  ls_mw_rsz_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ls_is_61_62_q <= 1'b0;
        ls_is_62_q    <= 1'b0;
        ls_mw_rsz_q   <= 5'd1;
      end else begin
        ls_is_61_62_q <= (opc_q == 16'd61 || opc_q == 16'd62) && (ncomp_q == 5'd1);
        ls_is_62_q    <= (opc_q == 16'd62);
        ls_mw_rsz_q   <= ((|rsz_q[15:3]) || (rsz_q[2] && (|rsz_q[1:0]))) ? 5'(rsz_q >> 2) : 5'd1;
      end
    end
    assign ls_mw = !ls_is_61_62_q ? ncomp_q
                 : !ls_is_62_q    ? ls_mw_rsz_q
                 : ((|ot_sz_q[15:3]) ? 5'(ot_sz_q >> 2) : 5'd1);
    // TP2 narrow storage: per-component element byte width for the plain
    // LSU access.  tsz is the accessed type's packed byte size (rsz_q for
    // a load result, ot_sz_q for a stored value) and tnc its component
    // count, so tsz==tnc*K means K bytes per element.  Only K in {1,2}
    // is narrow; everything else (incl. >32-bit scalars at K>=4) stays
    // word-granular.  Compared rather than divided — esz is a tiny exact
    // set, and ncomp_q==0 (void/degenerate) safely yields 4.
    // Restricted to OpLoad(61)/OpStore(62): bulk/untyped memory ops that
    // share the LSU — OpCopyMemory(63), OpCopyLogical, atomics, ExtInst —
    // resolve an operand type for sizing but iterate word-granular, so a
    // coincidentally narrow tsz/tnc must not pack their accesses.
    wire        ls_etyp = (opc_q == 16'd61 || opc_q == 16'd62);
    wire [15:0] ls_tsz = ls_store_q ? ot_sz_q : rsz_q;
    wire [4:0]  ls_tnc = ncomp_q;
    wire [15:0] ls_e1  = {14'h0, ls_tnc};
    wire [15:0] ls_e2  = {13'h0, ls_tnc, 1'b0};
    wire [2:0]  ls_esz = !ls_etyp ? 3'd4
                      : (ls_tnc != 5'd0 && ls_tsz == ls_e1) ? 3'd1
                      : (ls_tnc != 5'd0 && ls_tsz == ls_e2) ? 3'd2
                      : 3'd4;
    // flat word index inside one lane's matrix extent (column-major)
    // = column * comps-per-column + comp-in-column.  Used for a
    // tightly packed constant matrix.  A memory matrix uses
    // MatrixStride (bytes) from the pointer when the block member
    // carried one: std140 columns are 16 bytes apart, not tightly
    // packed.  ls_comp_q free-runs and must not be used for addressing.
    wire [8:0]  ls_flw = {4'h0, lrc_q} * {6'h0, ls_ccn} + {6'h0, lcc_q};
    wire [8:0]  ls_msw = (ls_mstr_q != 16'h0) ? {1'b0, ls_mstr_q[15:2]}
                                              : {6'h0, ls_ccn};
    wire [8:0]  ls_mad = ls_rm_q
                       // row-major: element (col, row) at row*stride + col
                       ? {6'h0, lcc_q} * ls_msw + {6'h0, lrc_q}
                       : {4'h0, lrc_q} * ls_msw + {6'h0, lcc_q};
    // strided column vector of a row-major matrix: comp c at c*stride
    wire [8:0]  ls_vsi = 9'(ls_comp_q) * {1'b0, ls_mstr_q[15:2]};
    wire [31:0] ls_wd = ls_agg_q
                      // aggregate store: word lcc of the staged RF row,
                      // or of the constant's flat image (16 words)
                      ? ((otag_q[1] == APU_SH_RT_CONST)
                         ? ocst_q[1][32*{ag_row_q[1:0], lcc_q[1:0]} +: 32]
                         : ma_q[ls_lane_q[2:0]][lcc_q[1:0]])
                      : !ls_mat_q
                      ? (ls_tsrc_q
                         ? t1_q[ls_lane_q[2:0]][ls_comp_q[1:0]]
                         : va_q[1][ls_lane_q[2:0]][ls_comp_q[1:0]])
                      : (otag_q[1] == APU_SH_RT_CONST)
                        ? ocst_q[1][32*({23'h0, ls_flw}) +: 32]
                        : ma_q[ls_lane_q[2:0]][lcc_q];

    wire [31:0] ls_tg_w  = va_q[ls_ps_q][ls_lane_q[2:0]][1];
    // TP2 narrow packed-element access: elements sit esz bytes apart only
    // for a plain scalar/vector in a buffer storage class (Uniform /
    // StorageBuffer / PushConstant).  Aggregates, matrices, strided
    // vectors, atomics and every record/scratch class stay word-granular.
    wire        ls_narrow = (ls_esz < 3'd4) && !ls_agg_q && !ls_mat_q &&
                            !ls_vs_q && !ls_atom_q &&
                            (ls_tg_w[3:0] == APU_SH_SC_UNIFORM ||
                             ls_tg_w[3:0] == APU_SH_SC_SBUF ||
                             ls_tg_w[3:0] == APU_SH_SC_PUSHCONST);
    // SP2: W_LS0's decode of the current (lane,comp) access word,
    // visible to both the sequential body and the port comb block so
    // a non-atomic scratch/slab access can issue in the decode cycle
    // itself (ls_ps_q puts the pointer word in operand slot 1).
    wire [31:0] ls_o32_w = va_q[ls_ps_q][ls_lane_q[2:0]][0] +
                  (ls_agg_q ? ag_o_q[lcc_q[1:0]] :
                   ls_narrow ? (32'(ls_comp_q) * 32'(ls_esz)) :
                   {21'h0, (ls_mat_q ? ls_mad :
                            ls_vs_q ? ls_vsi : 9'(ls_comp_q)), 2'b00});
    // byte width of one access for the bounds check: esz when narrow,
    // else a full word — except an indivisible 64-bit atomic RMW, which
    // spans two words in a single access.
    wire [31:0] ls_asz   = (ls_atom_q && at_64_q) ? 32'd8 :
                           ls_narrow ? {29'h0, ls_esz} : 32'd4;
    // narrow signed-INT loads sign-extend into the 32-bit slot; the type
    // row's sign bit is only set for signed integers (floats and unsigned
    // stay 0 -> zero-extend).  Stores take the low esz bytes regardless.
    wire        ls_sext  = ls_narrow && !ls_store_q && rsign_q;
    // storageInputOutput16: a graphics record lane always carries one
    // f32 word per component, but a 16/8-bit interface element packs to
    // esz<4 — convert at the lane edge instead of the buffer's byte
    // lanes.  ls_ek is the accessed type's leaf element class: FLOAT
    // selects f32<->fp16, INT selects truncate+sign/zero-extend.  Only
    // OpLoad/OpStore reach here (ls_etyp), records are never
    // aggregate/matrix/strided, and esz<4 excludes the i32 builtins.
    wire [1:0]  ls_ek    = ls_store_q ? oteky_q : reky_q;
    wire        ls_io16  = ls_rec_q && !ls_agg_q && !ls_mat_q && !ls_vs_q &&
                           (ls_ek != APU_SH_EC_NONE) &&
                           (ls_esz == 3'd1 || ls_esz == 3'd2);
    wire        ls_iof   = ls_io16 && (ls_ek == APU_SH_EC_FLOAT);
    wire        ls_ioi   = ls_io16 && (ls_ek == APU_SH_EC_INT);
    // f16 record store: the register holds fp16 bits in [15:0]; widen
    // to the f32 lane the record/rasterizer expects.  Narrow-int stores
    // can't occur (interface outputs are float-only) and keep ls_wd.
    wire [31:0] ls_wd_c  = (ls_iof && ls_store_q)
                         ? f_f16_f32(ls_wd[15:0]) : ls_wd;
    // ls_fast_w is the exact W_LS0 else-if priority chain reduced to
    // "the scratch/slab non-atomic branch is taken": the sequential
    // body and the comb port arm share this one wire so they cannot
    // disagree.
    wire ls_suppressed_w, ls_skip_store_w, ls_input_w, ls_instance_w;
    wire ls_record_w, ls_vs_index_w, ls_fast_w;
    assign ls_suppressed_w = dead_q[wave_q][ls_lane_q[2:0]] || hlp_w[ls_lane_q[2:0]];
    assign ls_skip_store_w = ls_suppressed_w && ls_store_q &&
                             (ls_tg_w[3:0] == APU_SH_SC_UNIFORM ||
                              ls_tg_w[3:0] == APU_SH_SC_SBUF ||
                              ls_tg_w[3:0] == APU_SH_SC_WORKGROUP);
    assign ls_input_w = ls_tg_w[3:0] == APU_SH_SC_INPUT;
    assign ls_instance_w = ls_tg_w[11:4] == 8'(APU_SH_BI_INSTANCEINDEX);
    assign ls_record_w = gfx_q != APU_SH_GFX_NONE && ls_tg_w[31:28] == APU_SH_VF_REC &&
                         (ls_input_w || ls_tg_w[3:0] == APU_SH_SC_OUTPUT);
    assign ls_vs_index_w = ls_input_w && gfx_q == APU_SH_GFX_VS &&
                           (ls_instance_w || ls_tg_w[11:4] == 8'(APU_SH_BI_VERTEXINDEX));
    // These three storage classes exclude graphics, push, image and buffer
    // accesses. The DROP flag still overrides the storage class.
    assign ls_fast_w = act_w[ls_lane_q[2:0]] && !ls_atom_q && !ls_skip_store_w &&
                       ls_tg_w[31:28] != APU_SH_VF_DROP &&
                       (ls_tg_w[3:0] == APU_SH_SC_WORKGROUP ||
                        ls_tg_w[3:0] == APU_SH_SC_FUNCTION ||
                        ls_tg_w[3:0] == APU_SH_SC_PRIVATE);

    // SP3 vector scratch: per-lane decode of the plain-mode access —
    // lane l's byte offset, tag, store data and in-bounds result.
    // Plain mode only: aggregate/matrix/strided offsets and the
    // lane-serial modes never reach here (ls_vec_w excludes them).
    logic [31:0] ls_o32_l [LAN];
    logic [31:0] ls_tg_l  [LAN];
    logic [31:0] ls_wd_l  [LAN];
    logic        ls_inb_l [LAN];
    always_comb begin
      for (int l = 0; l < LAN; l++) begin
        ls_o32_l[l] = va_q[ls_ps_q][l][0] +
                      {21'h0, 9'(ls_comp_q), 2'b00};
        ls_tg_l[l]  = va_q[ls_ps_q][l][1];
        ls_wd_l[l]  = ls_tsrc_q ? t1_q[l][ls_comp_q[1:0]]
                                : va_q[1][l][ls_comp_q[1:0]];
        ls_inb_l[l] = ((ls_o32_l[l] >> 2) < SCW) &&
                      (ls_o32_l[l] < {16'h0, escratch_q});
      end
    end
    // tgv = tag of the lowest active lane; ls_tgu_w = every active
    // lane carries that same tag (the vector path needs tag
    // uniformity so one storage-class decision covers all lanes).
    logic [31:0] tgv;
    logic        ls_tgu_w;
    always_comb begin
      int l0;
      tgv = '0; ls_tgu_w = 1'b1; l0 = -1;
      for (int l = 0; l < LAN; l++)
        if (act_w[l] && l0 < 0) l0 = l;
      if (l0 >= 0) begin
        tgv = ls_tg_l[l0];
        for (int l = 0; l < LAN; l++)
          if (act_w[l] && ls_tg_l[l] != tgv) ls_tgu_w = 1'b0;
      end
    end
    // ls_vec_w: exactly when W_LS0's else-if chain would take the
    // plain Function/Private scratch branch for EVERY active lane —
    // lane cursor at 0 (the vector pass owns the whole lane sweep for
    // this comp), non-atomic, non-aggregate/matrix/strided, uniform
    // Function/Private tag, not a dropped variable.
    wire ls_vec_w = (ls_lane_q == '0) && !ls_atom_q && !ls_agg_q &&
                    !ls_mat_q && !ls_vs_q && (|act_w) && ls_tgu_w &&
                    (tgv[3:0] == APU_SH_SC_FUNCTION ||
                     tgv[3:0] == APU_SH_SC_PRIVATE) &&
                    (tgv[31:28] != APU_SH_VF_DROP);

    // SP4 beat pairing: the next component of this lane's plain-mode
    // device-memory access is offset +4 in the same descriptor — it
    // pairs when this word is the low half of an 8-byte beat, a next
    // component exists, and that word passes the same bounds check.
    // Plain mode only: aggregate/matrix/strided offsets, atomics and
    // the image-texel path never pair; scratch/workgroup/slab never
    // reach W_LSC's request path with these tags anyway.
    wire ls_pair_w = !ls_atom_q && !ls_agg_q && !ls_mat_q && !ls_vs_q &&
                     (ls_rec_q || ls_sc_q == APU_SH_SC_UNIFORM ||
                      ls_sc_q == APU_SH_SC_SBUF) &&
                     (ls_esz == 3'd4) &&   // TP2: narrow packs sub-word
                     ls_bok_q && (lb_addr[2:0] == 3'b000) &&
                     ({1'b0, ls_comp_q} + 1 < ls_mw) &&
                     ({32'h0, ls_off_q} + 8 <= {32'h0, ls_bsz_q});
    // store data of the paired (next) component, same lane — the
    // plain-mode half of ls_wd with comp+1
    wire [31:0] ls_wd_p = ls_tsrc_q
                        ? t1_q[ls_lane_q[2:0]][ls_comp_q[1:0] + 2'd1]
                        : va_q[1][ls_lane_q[2:0]][ls_comp_q[1:0] + 2'd1];

    // Serial, paired and banked accesses all finish through this edge.
    // CopyMemory has no result register: hold the wave until stores retire.
    assign ls_ret_w = (ls_store_q && !ls_wbb_q) ? W_NEXT :
                         (opc_q == 16'd63) ? W_COPY_STORE : W_WB;

    // WG/scratch atomic out-of-bounds: a 64-bit RMW spans two words, so
    // both halves must fit the declared slab/scratch footprint.
    wire ats_oob_w =
        (ls_sc_q == APU_SH_SC_WORKGROUP)
            ? (at_64_q
                ? (ls_off_q >= 32'(SlabBytes) ||
                   (ls_off_q + 32'd4) >= 32'(SlabBytes) ||
                   (ls_off_q + 32'd4) >= {16'h0, eslab_q})
                : (ls_off_q >= 32'(SlabBytes) ||
                   ls_off_q >= {16'h0, eslab_q}))
            : (at_64_q
                ? ((ls_off_q >> 2) >= SCW ||
                   ((ls_off_q >> 2) + 32'd1) >= SCW ||
                   (ls_off_q + 32'd4) >= {16'h0, escratch_q})
                : ((ls_off_q >> 2) >= SCW ||
                   ls_off_q >= {16'h0, escratch_q}));

    // ---- SRAM port drive ------------------------------------------------------
    always_comb begin
      rf_req = 1'b0; rf_we = 1'b0; rf_addr = '0; rf_wdata = '0;
      rf_be = '0;
      sc_req = 1'b0; sc_we = 1'b0; sc_addr = '0; sc_wdata = '0;
      sc_be = '0;
      for (int l = 0; l < LAN; l++) begin
        scb_req[l] = 1'b0; scb_we[l] = 1'b0;
        scb_addr[l] = '0; scb_wdata[l] = '0;
      end
      sb_req = 1'b0; sb_we = 1'b0; sb_addr = '0; sb_wdata = '0;
      sb_be = '0;
      unique case (st_q)
        W_IW1: begin
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, iw_idx[RI-1:0]};
          for (int l = 0; l < LAN; l++) begin
            rf_wdata[l*128 +: 32]      = {16'h0, iw_off};
            rf_wdata[l*128 + 32 +: 32] = {iw_fl, iw_bd[7:0], iw_set,
                                          iw_bi, iw_sc};
            rf_wdata[l*128 + 64 +: 32] = '0;
            // binding[15:8]; MatrixStride later uses [15:0] and
            // must keep this byte
            rf_wdata[l*128 + 96 +: 32] = {iw_bd[15:8], 24'h0};
          end
          rf_be = '1;
        end
        W_SC0: begin                       // per-lane scratch clear
          // SP3: word ls_comp_q of EVERY lane's bank in one cycle —
          // the serial view is bypassed (sc_req stays 0).
          for (int l = 0; l < LAN; l++) begin
            scb_req[l]  = 1'b1; scb_we[l] = 1'b1;
            scb_addr[l] = SBA'(32'(wave_q) * SCW + ls_comp_q);
            scb_wdata[l]= '0;
          end
        end
        W_SCLR: begin                      // per-workgroup slab clear
          sb_req = 1'b1; sb_we = 1'b1;
          sb_addr = SLWA'(ls_off_q >> 2);
          sb_wdata = '0; sb_be = 4'hF;
        end
        W_RV0: begin
          rf_req = 1'b1;
          rf_addr = {wave_q, ridx_q};
        end
        W_LD0, W_LD1: begin
          // SP1 fast stream: operand rc_ik's register-file row read,
          // issued one stream cycle before its W_LD1 capture — the
          // same flop -> SRAM address -> registered data timing the
          // long path uses across W_RV0 -> W_RV1.
          if (rc_is_v && otag_q[rc_ik] != APU_SH_RT_CONST) begin
            rf_req = 1'b1;
            rf_addr = {wave_q, oidx_q[rc_ik]};
          end
        end
        W_IR2: begin
          rf_req = 1'b1;
          rf_addr = {wave_q, ir_idx_q};
        end
        W_PH2: begin
          rf_req = 1'b1;
          rf_addr = {wave_q, rm_idx[RI-1:0] + RI'(ph_row_q)};
        end
        W_PHW, W_SLW: begin                // aggregate phi / select row
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(ph_row_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && 4'(c) < ph_nc)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_SL0: begin
          rf_addr = {wave_q, oidx_q[1] + RI'(ph_row_q)};
          if (otag_q[1] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_SL1: begin
          rf_addr = {wave_q, oidx_q[2] + RI'(ph_row_q)};
          if (otag_q[2] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_MRD0: begin
          rf_addr = {wave_q, mrd_q};
          if (otag_q[mrds_q] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_XC0: begin
          rf_addr = {wave_q, oidx_q[0] + RI'(ops_q[3][1:0])};
          if (otag_q[0] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_MWB: begin                       // matrix result column
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(mi_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && c < mrr_q) rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_CMW: begin                       // construct: full column row
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(ccr_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && c < rcomps_q)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_CMF: begin                       // construct: partial last row
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(ccr_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && c < ccp_q) rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_CM5: begin
          rf_addr = {wave_q, oidx_q[vk_q[1:0]] + RI'(cmj_q)};
          if (otag_q[vk_q[1:0]] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_SMR0: begin                      // store: matrix column fetch
          rf_req = 1'b1;
          rf_addr = {wave_q, oidx_q[1] + RI'(lrc_q)};
        end
        W_MLF: begin                       // load: result column flush
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(lrc_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && 4'(c) < {1'b0, lcc_q} + 4'd1)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_AGS0: begin                      // aggregate store: value row
          rf_req = 1'b1;
          rf_addr = {wave_q, oidx_q[1] + RI'(ag_row_q)};
        end
        W_AGF: begin                       // aggregate load: row flush
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(ag_row_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && c < ag_k_q)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_AC0: begin
          rf_addr = {wave_q, oidx_q[ac_s_q] + RI'(ag_row_q)};
          if (otag_q[ac_s_q] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_MV0: begin
          rf_addr = {wave_q, mv_sb_q + RI'(mv_sr_q)};
          if (!mv_sc_q) rf_req = 1'b1;
        end
        W_MV2: begin                       // mover: one word out
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, mv_db_q + RI'(mv_dr_q)};
          for (int l = 0; l < LAN; l++) begin
            rf_wdata[l*128 + 32*mv_dp_q[1:0] +: 32] = mv_w_q[l];
            if (act_w[l]) rf_be[l*16 + 4*mv_dp_q[1:0] +: 4] = 4'hF;
          end
        end
        W_AC1: begin                       // aggregate copy: result row
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(ag_row_q)};
          // W_AC0's read lands this cycle; a constant is its flat
          // 16-word image, the same row for every lane
          if (otag_q[ac_s_q] == APU_SH_RT_CONST) begin
            for (int l = 0; l < LAN; l++)
              rf_wdata[l*128 +: 128] =
                ocst_q[ac_s_q][128*ag_row_q[1:0] +: 128];
          end else
            rf_wdata = rf_rdata;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && 16'(c) < ag_rem)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_WB: begin
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && wbm_q[c]) rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_WB2: begin                       // struct result: second row
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(1)};
          rf_wdata = int_alu2;
          for (int l = 0; l < LAN; l++)
            if (act_w[l]) rf_be[l*16 +: 4] = 4'hF;
        end
        W_FN4: begin
          rf_addr = {wave_q, faidx_q + RI'(fkr_q)};
          if (fatag_q != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_FN5: begin                       // call: param row write
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, fpr_q[RI-1:0] + RI'(fkr_q)};
          // W_FN4's rf read lands this cycle; a const arg was fetched
          // via const_id_o (= res_id_q) through the same window
          rf_wdata = fatag_q == APU_SH_RT_CONST ? const_data_i[127:0]
                                                : rf_rdata;
          for (int l = 0; l < LAN; l++)
            if (act_w[l]) rf_be[l*16 +: 16] = '1;
        end
        W_FR1: begin
          rf_addr = {wave_q, (fkr_q == 0) ? rm_idx[RI-1:0] : (faidx_q + RI'(fkr_q))};
          if (((fkr_q == 0) ? rm_tag : fatag_q) != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_FRC: begin                       // return-value row write
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, fpr_q[RI-1:0] + RI'(fkr_q)};
          rf_wdata = fatag_q == APU_SH_RT_CONST ? const_data_i[127:0]
                                                : rf_rdata;
          for (int l = 0; l < LAN; l++)
            if (act_w[l]) rf_be[l*16 +: 16] = '1;
        end
        W_ATS0: begin                      // WG/scratch atomic read (lo)
          if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
            if (!ats_oob_w) sb_req = 1'b1;
            sb_addr = SLWA'(ls_off_q >> 2);
          end else begin
            if (!ats_oob_w) sc_req = 1'b1;
            sc_addr = SBA'(32'(wave_q) * SCW +
                           (ls_off_q >> 2));
          end
        end
        W_ATS0H: begin                     // WG/scratch atomic read (hi)
          if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
            if (!ats_oob_w) sb_req = 1'b1;
            sb_addr = SLWA'((ls_off_q + 32'd4) >> 2);
          end else begin
            if (!ats_oob_w) sc_req = 1'b1;
            sc_addr = SBA'(32'(wave_q) * SCW +
                           ((ls_off_q + 32'd4) >> 2));
          end
        end
        W_ATS1: begin                      // WG/scratch atomic write
          // 64-bit RMW issues no SRAM request here — W_ATSW0/W_ATSW1
          // commit the two words on separate cycles (8-FO4: never a
          // SRAM-to-SRAM same-cycle read+write).
          if (!at_64_q) begin
            if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
              if (!ats_oob_w) begin
                sb_req = 1'b1;
                sb_we  = (at_op_q != 16'd227);   // AtomicLoad: no write
              end
              sb_addr = SLWA'(ls_off_q >> 2);
              sb_wdata = atomic_alu; sb_be = 4'hF;
            end else begin
              if (!ats_oob_w) begin
                sc_req = 1'b1;
                sc_we  = (at_op_q != 16'd227);
              end
              sc_addr = SBA'(32'(wave_q) * SCW +
                             (ls_off_q >> 2));
              sc_wdata = atomic_alu; sc_be = 4'hF;
            end
          end
        end
        W_ATSW0: begin                     // WG/scratch atomic write lo
          if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
            if (!ats_oob_w) begin
              sb_req = 1'b1; sb_we = 1'b1;
            end
            sb_addr = SLWA'(ls_off_q >> 2);
            sb_wdata = at_new64_q[31:0]; sb_be = 4'hF;
          end else begin
            if (!ats_oob_w) begin
              sc_req = 1'b1; sc_we = 1'b1;
            end
            sc_addr = SBA'(32'(wave_q) * SCW +
                           (ls_off_q >> 2));
            sc_wdata = at_new64_q[31:0]; sc_be = 4'hF;
          end
        end
        W_ATSW1: begin                     // WG/scratch atomic write hi
          if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
            if (!ats_oob_w) begin
              sb_req = 1'b1; sb_we = 1'b1;
            end
            sb_addr = SLWA'((ls_off_q + 32'd4) >> 2);
            sb_wdata = at_new64_q[63:32]; sb_be = 4'hF;
          end else begin
            if (!ats_oob_w) begin
              sc_req = 1'b1; sc_we = 1'b1;
            end
            sc_addr = SBA'(32'(wave_q) * SCW +
                           ((ls_off_q + 32'd4) >> 2));
            sc_wdata = at_new64_q[63:32]; sc_be = 4'hF;
          end
        end
        W_DM0: begin
          rf_addr = {wave_q, oidx_q[0] + RI'(dmcol_q)};
          if (!dmph_q && otag_q[0] != APU_SH_RT_CONST) rf_req = 1'b1;
        end
        W_DMF: begin                       // DM: flush result column
          rf_req = 1'b1; rf_we = 1'b1;
          rf_addr = {wave_q, wreg_q + RI'(dmcol_q)};
          rf_wdata = wb_q;
          for (int l = 0; l < LAN; l++)
            for (int c = 0; c < VEC; c++)
              if (act_w[l] && c < rcomps_q)
                rf_be[l*16 + c*4 +: 4] = 4'hF;
        end
        W_LS0: begin
          // SP2 fast path: the same scratch/slab access W_SSB would
          // issue next cycle, driven from this cycle's decoded
          // ls_o32_w/ls_tg_w — active only when the always_ff W_LS0
          // body takes the non-atomic scratch/slab branch (ls_fast_w
          // is that exact condition).  W_SSB1 captures next cycle.
          // SP3: the vector pass issues every active lane's plain
          // Function/Private word on its own bank in this same cycle;
          // ls_vec_w is mutually exclusive with ls_fast_w (ls_lane_q
          // is 0 here, ls_tg_w is lane 0's tag, and the uniformity
          // check covers the other lanes).
          if (ls_vec_w) begin
            for (int l = 0; l < LAN; l++) begin
              scb_req[l]  = act_w[l];
              // stores write only in-bounds lanes; loads always read
              // (the out-of-bounds data is discarded at capture)
              scb_we[l]   = ls_store_q && act_w[l] && ls_inb_l[l];
              scb_addr[l] = SBA'(32'(wave_q) * SCW + (ls_o32_l[l] >> 2));
              scb_wdata[l]= ls_wd_l[l];
            end
          end else if (ls_fast_w) begin
            if (ls_tg_w[3:0] == APU_SH_SC_WORKGROUP) begin
              sb_req = 1'b1;
              sb_we = ls_store_q && act_w[ls_lane_q[2:0]] &&
                      !dead_q[wave_q][ls_lane_q[2:0]] &&
                      !hlp_w[ls_lane_q[2:0]] &&
                      ((ls_o32_w >> 2) < SLW) &&
                      (ls_o32_w < {16'h0, eslab_q});
              sb_addr = SLWA'(ls_o32_w >> 2);
              sb_wdata = ls_wd;
              sb_be = 4'hF;
            end else begin
              sc_req = 1'b1;
              // Function/Private stores are never suppressed — dead
              // lanes that still execute are demoted helpers, and
              // Vulkan keeps their private state (and Output records)
              // live for quad derivatives; killed lanes left act_w at
              // the kill site.
              sc_we = ls_store_q && act_w[ls_lane_q[2:0]] &&
                      ((ls_o32_w >> 2) < SCW) &&
                      (ls_o32_w < {16'h0, escratch_q});
              sc_addr = SBA'(32'(wave_q) * SCW +
                             (ls_o32_w >> 2));
              sc_wdata = ls_wd;
              sc_be = 4'hF;
            end
          end
        end
        W_SSB: begin
          if (ls_sc_q == APU_SH_SC_WORKGROUP) begin
            sb_req = 1'b1;
            sb_we = ls_store_q && act_w[ls_lane_q[2:0]] &&
                    !dead_q[wave_q][ls_lane_q[2:0]] &&
                    !hlp_w[ls_lane_q[2:0]] &&
                    ((ls_off_q >> 2) < SLW) &&
                    (ls_off_q < {16'h0, eslab_q});
            sb_addr = SLWA'(ls_off_q >> 2);
            sb_wdata = ls_wd;
            sb_be = 4'hF;
          end else begin
            sc_req = 1'b1;
            // Function/Private stores are never suppressed — dead lanes
            // that still execute are demoted helpers, and Vulkan keeps
            // their private state (and Output records) live for quad
            // derivatives; killed lanes left act_w at the kill site.
            sc_we = ls_store_q && act_w[ls_lane_q[2:0]] &&
                    ((ls_off_q >> 2) < SCW) &&
                    (ls_off_q < {16'h0, escratch_q});
            sc_addr = SBA'(32'(wave_q) * SCW +
                           (ls_off_q >> 2));
            sc_wdata = ls_wd;
            sc_be = 4'hF;
          end
        end
        default: ;
      endcase
      // SP3: the serial scratch view lands on bank ls_lane_q — every
      // sc_* request above (W_ATS0/W_ATS1 atomics, W_SSB fallback, the
      // W_LS0 serial arm) reaches exactly one bank.  W_SC0 and the
      // W_LS0 vector arm drive the banks directly and leave sc_req 0.
      // The read data is the selected bank's, valid one cycle after
      // the request exactly as the flat array was.
      for (int l = 0; l < LAN; l++)
        if (sc_req && l == ls_lane_q[2:0]) begin
          scb_req[l]  = sc_req;
          scb_we[l]   = sc_we;
          scb_addr[l] = sc_addr;
          scb_wdata[l]= sc_wdata;
        end
      sc_rdata = scb_rdata[ls_lane_q[2:0]];
    end

    wire ls_mem = (ls_sc_q == APU_SH_SC_UNIFORM) ||
                  (ls_sc_q == APU_SH_SC_SBUF) || ls_rec_q;
    // F5: W_DS1/3/5/7 issue the four descriptor-record beats; W_DR1
    // holds the D-BIND directory-row beat the same way
    wire dsc_mem = (st_q == W_DS1) || (st_q == W_DS3) ||
                   (st_q == W_DS5) || (st_q == W_DS7) ||
                   (st_q == W_DR1);
    // §12.3 3d-d: record memory-handle resolve — the READSLOT request
    // is built from the just-fetched record (dsc_rec_q) and held until
    // the arbitrated ObjTab accepts; the completion is consumed in
    // W_DSA only
    assign ot_req_valid_o = st_q == W_DS9;
    assign ot_req_o = '{op: APU_OBJTAB_OP_READSLOT,
                       id: {48'h0, dsc_rec_q[15:0]},
                       kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                       default: '0};
    assign ot_cpl_ready_o = st_q == W_DSA;
    // 5b: W_TXF0 streams a texture-cache line fill; W_TXW0/W_TXW1 are
    // the image-store beats (wstrb narrows sub-8B texels)
    wire txr_mem = (st_q == W_TXF0);
    wire txw_mem = (st_q == W_TXW0);
    // CS-4: tex_unit line fill — two 64-bit beats of the 128-bit line
    wire tuf_mem = (st_q == W_TUF0);
    // G3a-i: SSBO atomic read-modify-write and the FS-out slot-8 tail beats
    wire atr_mem = (st_q == W_ATR) || (st_q == W_ATW);
    wire f8_mem  = st_q == W_F8A;
    // SP5: W_LSC issues the plain device-memory request in the
    // classify cycle itself, one state earlier than the old
    // W_LSC -> W_LS1 -> (ready) -> W_LS2 walk.  ls_iss_w is exactly
    // the W_LSC else-branch (bounds passed, no beat-reuse hit)
    // restricted to non-atomics; the registered ls_addr_q/ls_pair_q
    // still capture the same values so W_LS1 can re-issue an
    // unaccepted request and W_LS2 keeps its bookkeeping.
    // Offset is 32 bits and access size is at most eight. Keep the carry
    // and share the exact same bounds predicate with the fault path.
    wire [32:0] ls_end_w = {1'b0, ls_off_q} + {29'b0, ls_asz[3:0]};
    wire ls_in_bounds_w = ls_bok_q && ls_end_w <= {1'b0, ls_bsz_q};
    wire        ls_iss_w = (st_q == W_LSC) && ls_in_bounds_w &&
                           !(!ls_store_q && lb_v_q &&
                             lb_a_q == lb_addr[63:3]) && !ls_atom_q;
    wire [63:0] ls_addr_d = ls_iss_w ? lb_addr : ls_addr_q;
    wire        ls_addr2  = ls_iss_w ? lb_addr[2] : ls_addr_q[2];
    // TP2 narrow packed-element store: the low esz bytes of ls_wd are
    // placed at the byte lane inside the 64-bit beat and only those esz
    // byte-strobes are enabled.  ls_addr_d[2:0] is the lane (mem_addr_o
    // clears the low three bits).  Higher ls_wd bytes shift past the
    // strobed lanes and are ignored by the memory.
    wire        ls_nst    = ls_narrow && ls_store_q && ls_mem;
    wire [63:0] ls_nd     = {32'h0, ls_wd} << {ls_addr_d[2:0], 3'b000};
    wire [7:0]  ls_ns     = ((ls_esz == 3'd1) ? 8'h01 : 8'h03)
                            << ls_addr_d[2:0];
    wire        ls_pair_d = ls_iss_w ? ls_pair_w : ls_pair_q;
    // request-valid for the issue cycle, mirroring the mem_re_o /
    // mem_we_o LSU terms so the FSM can take W_LS2 on a same-cycle
    // accept without reading the port outputs back
    wire        ls_req_v  = ls_iss_w && ls_mem &&
                           (!ls_store_q ||
                            (act_w[ls_lane_q[2:0]] &&
                             (!(dead_q[wave_q][ls_lane_q[2:0]] ||
                                hlp_w[ls_lane_q[2:0]]) || ls_rec_q)));
    assign mem_re_o    = (((st_q == W_LS1) || ls_iss_w) && ls_mem &&
                          !ls_store_q && ls_bok_q) || (st_q == W_ATR) ||
                         dsc_mem || txr_mem || tuf_mem;
    // dead/helper lanes lose device-memory stores but keep Output
    // record stores (per-invocation stream; rast drops them via the
    // slot-8 discard flag for demoted, helpers are never drawn)
    assign mem_we_o    = (((st_q == W_LS1) || ls_iss_w) && ls_mem &&
                          ls_store_q && ls_bok_q &&
                          act_mem_q[ls_lane_q[2:0]] &&
                          (!(dead_q[wave_q][ls_lane_q[2:0]] ||
                             hlp_w[ls_lane_q[2:0]]) || ls_rec_q)) ||
                         (st_q == W_ATW) || f8_mem || txw_mem;
    wire [63:0] f8a_w  = ls_addr_q + {59'h0, f8b_q};
    assign mem_addr_o  = dsc_mem ? dsc_addr_q :
                         txr_mem ? txc_addr_q :
                         tuf_mem ? (tuf_addr_q + (tuf_cnt_q ? 64'd8 : 64'd0)) :
                         f8_mem  ? (f8a_w & ~64'h7) :
                         txw_mem ? ({32'h0, tx_ta_q} & ~64'h7) :
                                   (ls_addr_d & ~64'h7);
    logic [63:0] tx_wdat_q;
    // A104 mutually-exclusive one-hot OR for mem_wdata_o + pre-shifted tx_wdat_q
    // (cuts regtoout 40.50 -> <30.00 FO4!)
    wire mw_m_f8  = f8_mem;
    wire mw_m_txw = !f8_mem && txw_mem;
    wire mw_m_atw = !f8_mem && !txw_mem && (st_q == W_ATW);
    wire mw_m_pr  = !f8_mem && !txw_mem && (st_q != W_ATW) && ((st_q == W_LS1) || ls_iss_w) && ls_pair_d;
    wire mw_m_nst = !f8_mem && !txw_mem && (st_q != W_ATW) && ((st_q == W_LS1) || ls_iss_w) && !ls_pair_d && ls_nst;
    wire mw_m_def = !f8_mem && !txw_mem && (st_q != W_ATW) && !(((st_q == W_LS1) || ls_iss_w) && (ls_pair_d || ls_nst));
    wire [63:0] mw_f8_d  = f8a_w[2] ? {f8d_q, 32'h0} : {32'h0, f8d_q};
    wire [63:0] mw_atw_d = at_64_q ? at_new64_q : (ls_addr_q[2] ? {at_new_q, 32'h0} : {32'h0, at_new_q});
    wire [63:0] mw_def_d = ls_addr2 ? {ls_wd_c, 32'h0} : {32'h0, ls_wd_c};
    assign mem_wdata_o = ({64{mw_m_f8}}  & mw_f8_d)        |
                         ({64{mw_m_txw}} & tx_wdat_q)      |
                         ({64{mw_m_atw}} & mw_atw_d)       |
                         ({64{mw_m_pr}}  & {ls_wd_p, ls_wd}) |
                         ({64{mw_m_nst}} & ls_nd)          |
                         ({64{mw_m_def}} & mw_def_d);
    assign mem_wstrb_o = f8_mem ? (f8a_w[2] ? 8'hF0 : 8'h0F) :
                         txw_mem ? tx_wbe_q :
                         (((st_q == W_LS1) || ls_iss_w) && ls_pair_d)
                           ? 8'hFF :
                         (((st_q == W_LS1) || ls_iss_w) && ls_nst)
                           ? ls_ns :
                         (st_q == W_ATW && at_64_q) ? 8'hFF :
                         ls_addr2 ? 8'hF0 : 8'h0F;

    // =========================================================================
    // §7c control-flow engine — pipelined sub-module (g6lc_apu_shwave_cf)
    // Extracted via H-PT1/H-RL4: breaks the monolithic 260-FO4 reconvergence
    // cone into calibrated pipeline stages with registered outputs.
    // =========================================================================
    logic [LAN-1:0] cf_nact;
    logic [3:0]     cf_nn;
    logic [1:0]     cf_nk [CFD];
    logic [9:0]     cf_nm [CFD];
    logic [9:0]     cf_nc [CFD];
    logic [LAN-1:0] cf_nr [CFD];
    logic [LAN-1:0] cf_np [CFD];
    logic [LAN-1:0] cf_nx [CFD];
    logic           cf_adv, cf_fin, cf_flt, cf_ret;
    wire  [3:0]     cf_floor = (csp_q[wave_q] == 0) ? 4'h0
                             : ccfn_q[wave_q][csp_q[wave_q] - 5'd1];
    logic [9:0]     ctg_w [LAN];
    logic [31:0]    cf_va0_w [LAN];
    always_comb begin
      for (int l = 0; l < LAN; l++) cf_va0_w[l] = va_q[0][l][0];
    end
    wire cf_start_w = (st_q == W_CF0) && !cf_run_q && !cf_done_w;

    g6lc_apu_shwave_cf #(
      .LAN(LAN), .CFD(CFD)
    ) i_cf (
      .clk_i      (clk_i),
      .rst_ni     (rst_ni),
      .start_i    (cf_start_w),
      .opc_i      (opc_q),
      .wc_i       (wc_q),
      .ops_i      (ops_q),
      .va0_i      (cf_va0_w),
      .act_i      (act_w),
      .ctgt_i     (ctgt_q[wave_q]),
      .cf_n_i     (cfn_q[wave_q]),
      .cf_k_i     (cfk_q[wave_q]),
      .cf_m_i     (cfm_q[wave_q]),
      .cf_c_i     (cfc_q[wave_q]),
      .cf_r_i     (cfr_q[wave_q]),
      .cf_p_i     (cfp_q[wave_q]),
      .cf_x_i     (cfx_q[wave_q]),
      .wsel_i     (wsel_q[wave_q]),
      .wselm_i    (wselm_q[wave_q]),
      .csp_nz_i   (csp_q[wave_q] != 5'd0),
      .cf_floor_i (cf_floor),
      .done_o     (cf_done_w),
      .ctg_o      (ctg_w),
      .nact_o     (cf_nact),
      .nn_o       (cf_nn),
      .nk_o       (cf_nk),
      .nm_o       (cf_nm),
      .nc_o       (cf_nc),
      .nr_o       (cf_nr),
      .np_o       (cf_np),
      .nx_o       (cf_nx),
      .jmp_o      (cf_jmp),
      .jok_o      (cf_jok),
      .adv_o      (cf_adv),
      .fin_o      (cf_fin),
      .flt_o      (cf_flt),
      .ret_o      (cf_ret)
    );

    // Low-FO4 shift-add local-size product + power-of-two >> $clog2(LAN)
    // (eliminates 4x 32x32 '*' and '/ LAN' dividers in W_ENT1!)
    // entry local-size bytes store value-1 (256 fits); decode +1 here
    // too — the combinational product must see true values in W_ENT1.
    wire [8:0]  ent_lx_w = {1'b0, entry_data_i[39:32]} + 9'd1;
    wire [8:0]  ent_ly_w = {1'b0, entry_data_i[47:40]} + 9'd1;
    wire [8:0]  ent_lz_w = {1'b0, entry_data_i[55:48]} + 9'd1;
    // ent_lx_w/ly_w are 9 bits (local size reaches 256); ly bit 8 is
    // the lx<<8 term — required for local_size_y=256 (lx=lz=1 forced
    // by the <=256 total).  ent_xy_w widened to 17 bits for that term.
    wire [16:0] ent_xy_w =
        (ent_ly_w[0] ? {8'h0, ent_lx_w}       : 17'h0) +
        (ent_ly_w[1] ? {7'h0, ent_lx_w, 1'b0} : 17'h0) +
        (ent_ly_w[2] ? {6'h0, ent_lx_w, 2'b0} : 17'h0) +
        (ent_ly_w[3] ? {5'h0, ent_lx_w, 3'b0} : 17'h0) +
        (ent_ly_w[4] ? {4'h0, ent_lx_w, 4'b0} : 17'h0) +
        (ent_ly_w[5] ? {3'h0, ent_lx_w, 5'b0} : 17'h0) +
        (ent_ly_w[6] ? {2'h0, ent_lx_w, 6'b0} : 17'h0) +
        (ent_ly_w[7] ? {1'h0, ent_lx_w, 7'b0} : 17'h0) +
        (ent_ly_w[8] ? {ent_lx_w, 8'b0}       : 17'h0);
    wire [23:0] ent_xyz_w =
        (ent_lz_w[0] ? {7'h0, ent_xy_w}       : 24'h0) +
        (ent_lz_w[1] ? {6'h0, ent_xy_w, 1'b0} : 24'h0) +
        (ent_lz_w[2] ? {5'h0, ent_xy_w, 2'b0} : 24'h0) +
        (ent_lz_w[3] ? {4'h0, ent_xy_w, 3'b0} : 24'h0) +
        (ent_lz_w[4] ? {3'h0, ent_xy_w, 4'b0} : 24'h0) +
        (ent_lz_w[5] ? {2'h0, ent_xy_w, 5'b0} : 24'h0) +
        (ent_lz_w[6] ? {1'h0, ent_xy_w, 6'b0} : 24'h0) +
        (ent_lz_w[7] ? {ent_xy_w, 7'b0}       : 24'h0);
    wire [31:0] ent_tot_w = (gfx_q != APU_SH_GFX_NONE) ? gcnt_q : {8'h0, ent_xyz_w};
    // Check the full count before rounding/narrowing (large graphics
    // counts can wrap). The ordered path below only needs one quad.
    wire ent_fits_w = ent_tot_w != 0 && ent_tot_w <= ResidentInvocations;
    wire [7:0] ent_nwaves_w = 8'((ent_tot_w + 32'(LAN - 1)) >> LANW);

    // ---- low-FO4 hoisted combinational helpers (zero blocking locals in always_ff, zero loop carry) ----
    logic [31:0] pk_fold_w [LAN];
    logic [31:0] unpk_t0_w [LAN][VEC];
    wire pk_is8_w  = (xnum_q < 7'd56);
    wire upk_16_w  = (xnum_q == 7'd60) || (xnum_q == 7'd61);
    wire upk_s16_w = (xnum_q == 7'd60);
    wire upk_s8_w  = (xnum_q == 7'd63);
    wire pk_c1_w   = (ncomp_q > 4'd1);
    wire pk_c2_w   = (ncomp_q > 4'd2);
    wire pk_c3_w   = (ncomp_q > 4'd3);
    wire pk_c0_w   = (ncomp_q > 4'd0);
    for (genvar glp = 0; glp < LAN; glp++) begin : g_pk_unpk
      wire [31:0] pk8_w  = { pk_c3_w ? t0_q[glp][3][7:0]  : 8'h00,
                             pk_c2_w ? t0_q[glp][2][7:0]  : 8'h00,
                             pk_c1_w ? t0_q[glp][1][7:0]  : 8'h00,
                             pk_c0_w ? t0_q[glp][0][7:0]  : 8'h00 };
      wire [31:0] pk16_w = { pk_c1_w ? t0_q[glp][1][15:0] : 16'h0000,
                             pk_c0_w ? t0_q[glp][0][15:0] : 16'h0000 };
      assign pk_fold_w[glp] = pk_is8_w ? pk8_w : pk16_w;
      for (genvar gcp = 0; gcp < VEC; gcp++) begin : g_unpk_c
        wire [15:0] u16_w = gcp[0] ? va_q[0][glp][0][31:16] : va_q[0][glp][0][15:0];
        wire [7:0]  u8_w  = va_q[0][glp][0][8*gcp +: 8];
        assign unpk_t0_w[glp][gcp] = upk_16_w
            ? { {16{upk_s16_w && u16_w[15]}}, u16_w }
            : { {24{upk_s8_w  && u8_w[7]}},   u8_w  };
      end
    end

    // H-PT2 parallel lane-ready & divider fixup + A104 push-descriptor masked-OR
    wire [LAN-1:0] dq_lok_w, cv_lok_w, nc_lok_w, fu_lok_w;
    logic [31:0]   dv_step_r_w [LAN], dv_step_q_w [LAN], dv_fin_res_w [LAN];
    for (genvar gdl = 0; gdl < LAN; gdl++) begin : g_dv_fu
      wire lan_en_w = act_w[gdl] && (!tx_1lane_q || (4'(gdl) == {1'b0, ls_lane_q[2:0]}));
      assign dq_lok_w[gdl] = !lan_en_w || dq_got_q[gdl] || (dq_iv[gdl] && dq_ir[gdl]);
      assign cv_lok_w[gdl] = !lan_en_w || cv_got_q[gdl] || (cv_iv[gdl] && cv_ir[gdl]);
      assign nc_lok_w[gdl] = !lan_en_w || nc_got_q[gdl] || (nc_iv[gdl] && nc_ir[gdl]);
      wire [VEC-1:0] fu_cok_w;
      for (genvar gdc = 0; gdc < VEC; gdc++) begin : g_fu_c
        assign fu_cok_w[gdc] = !(fu_got_q[gdl][gdc] || fma_iv[gdl][gdc]) ||
                               (fu_got_q[gdl][gdc] || (fma_iv[gdl][gdc] && fma_ir[gdl][gdc]));
      end
      assign fu_lok_w[gdl] = &fu_cok_w;

      wire [63:0] sh_w    = {dv_r_q[gdl], dv_q_q[gdl]} << 1;
      wire [32:0] dif_w   = {1'b0, sh_w[63:32]} - {1'b0, dv_d_q[gdl]};
      assign dv_step_r_w[gdl] = !dif_w[32] ? dif_w[31:0] : sh_w[63:32];
      assign dv_step_q_w[gdl] = !dif_w[32] ? (sh_w[31:0] | 32'd1) : sh_w[31:0];

      wire        dz_w    = (dv_d_q[gdl] == 32'h0);
      wire [31:0] q_raw_w = dz_w ? 32'h0 : dv_q_q[gdl];
      wire [31:0] r_raw_w = dz_w ? 32'h0 : dv_r_q[gdl];
      wire [31:0] q_neg_w = -q_raw_w;
      wire [31:0] r_neg_w = -r_raw_w;
      // Algebraic identity: -(d - r) === r - d (eliminates 2nd serial 32-bit CPA!)
      wire [31:0] d_sub_r = dv_d_q[gdl] - r_raw_w;
      wire [31:0] r_sub_d = r_raw_w - dv_d_q[gdl];
      wire [31:0] sm_res  = (r_raw_w == 32'h0) ? 32'h0
                          : (dv_as_q[gdl] == dv_bs_q[gdl]) ? (dv_bs_q[gdl] ? r_neg_w : r_raw_w)
                          : (dv_bs_q[gdl] ? r_sub_d : d_sub_r);
      wire [31:0] dv_q_s  = (dv_sg_q && (dv_as_q[gdl] != dv_bs_q[gdl])) ? q_neg_w : q_raw_w;
      wire [31:0] dv_r_s  = (dv_sg_q && dv_as_q[gdl])                   ? r_neg_w : r_raw_w;
      assign dv_fin_res_w[gdl] = dv_sm_q ? sm_res : (dv_md_q ? dv_r_s : dv_q_s);
    end
    wire fu_allgot_w = &fu_lok_w;
    wire dq_allgot_w = &dq_lok_w;
    wire cv_allgot_w = &cv_lok_w;
    wire nc_allgot_w = &nc_lok_w;

    wire [$bits(apu_sh_bindrow_t):0] ds0_rc_w  = f_rc(dsc_set_q[2:0], dsc_bd_q);
    wire [256:0]                     ds0_hit_w = f_dhit(dsc_set_q[2:0], dsc_bd_q, dsc_idx_q);
    // The row cache and index are stable through DS0/DS0B. Carry the
    // 20+16 bit record index sum across their existing stage boundary.
    logic [20:0] ds0_record_q;
    logic [31:0] ds0_set_base_q, ds0_doff_q;
    logic        ds0_dir_empty_q, ds0_oob_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ds0_record_q    <= '0;
        ds0_set_base_q  <= '0;
        ds0_doff_q      <= '0;
        ds0_dir_empty_q <= 1'b0;
        ds0_oob_q       <= 1'b0;
      end else if (st_q == W_DS0) begin
        ds0_record_q    <= {1'b0, ds0_rc_w[24:5]} + {5'b0, dsc_idx_q};
        ds0_set_base_q  <= desc_i.set_base[dsc_set_q[2:0]];
        ds0_dir_empty_q <= (desc_i.dir_cnt[dsc_set_q[2:0]] == 16'h0);
        ds0_oob_q       <= (dsc_idx_q >= ds0_rc_w[40:25]);
        ds0_doff_q      <= f_doff(dsc_set_q[2:0], apu_sh_bindrow_t'(ds0_rc_w[56:0]), dsc_idx_q);
      end
    end
    // H-PT2 + A104: parallel push-descriptor match + highest-index one-hot masked-OR
    wire [APU_PUSHDESC_N-1:0] pdsc_m_w;
    wire [APU_PUSHDESC_N-1:0] pdsc_win_w;
    wire [255:0]              pdsc_term_w [APU_PUSHDESC_N];
    logic [APU_PUSHDESC_N-1:0] pdsc_v_q, pdsc_m_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pdsc_v_q <= '0;
        pdsc_m_q <= '0;
      end else begin
        for (int i = 0; i < APU_PUSHDESC_N; i++)
          pdsc_v_q[i] <= (i < int'(pdsc_n_q));
        pdsc_m_q <= pdsc_m_w;
      end
    end
    for (genvar gpd = 0; gpd < APU_PUSHDESC_N; gpd++) begin : g_pdsc_m
      assign pdsc_m_w[gpd] = pdsc_v_q[gpd] &&
                             (pdsc_q[gpd].dstset == dsc_set_q[2:0]) &&
                             (pdsc_q[gpd].binding == dsc_bd_q) &&
                             (pdsc_q[gpd].el == dsc_idx_q);
      if (gpd == APU_PUSHDESC_N - 1) begin : g_top
        assign pdsc_win_w[gpd] = pdsc_m_q[gpd];
      end else begin : g_sub
        assign pdsc_win_w[gpd] = pdsc_m_q[gpd] && ~(|pdsc_m_q[APU_PUSHDESC_N-1 : gpd+1]);
      end
      assign pdsc_term_w[gpd] = pdsc_win_w[gpd]
                              ? {pdsc_q[gpd].eb, pdsc_q[gpd].mid, pdsc_q[gpd].es, pdsc_q[gpd].mh}
                              : 256'h0;
    end
    wire         pdsc_hit_w = |pdsc_m_q;
    logic [255:0] pdsc_rec_w;
    always_comb begin
      logic [255:0] g0, g1, g2, g3;
      g0 = '0; g1 = '0; g2 = '0; g3 = '0;
      for (int k = 0;  k < 8  && k < APU_PUSHDESC_N; k++) g0 |= pdsc_term_w[k];
      for (int k = 8;  k < 16 && k < APU_PUSHDESC_N; k++) g1 |= pdsc_term_w[k];
      for (int k = 16; k < 24 && k < APU_PUSHDESC_N; k++) g2 |= pdsc_term_w[k];
      for (int k = 24; k < APU_PUSHDESC_N;           k++) g3 |= pdsc_term_w[k];
      pdsc_rec_w = (g0 | g1) | (g2 | g3);
    end
    // D-BIND directory walk: the beat under W_DR2, its binding compare,
    // and the row-cursor bound against the set's dir_cnt
    wire [63:0] dr_dw_w   = mem_err_i ? 64'h0 : mem_rdata_i;
    wire        dr_match_w = !mem_err_i && dr_dw_w[56:41] == dsc_bd_q;
    wire        dr_more_w  = (dr_i_q + 16'd1) <
                             desc_i.dir_cnt[dsc_set_q[2:0]];
    wire [255:0] ds8_raw_w = {mem_err_i ? 64'h0 : mem_rdata_i, dsc_rec_q[191:0]};
    wire         ds8_null_w = dsc_err_q || mem_err_i ||
                              (ds8_raw_w[72] && ds8_raw_w[71:64] != 8'd0 && ds8_raw_w[31:0] == 32'h0);
    wire [255:0] ds8_val_w = {ds8_raw_w[255:80], ds8_null_w ? 8'h0 : ds8_raw_w[79:72], ds8_raw_w[71:0]};

    wire [63:0]  dsa_msz_w  = ot_cpl_i.entry.size;
    wire [63:0]  dsa_moff_w = 64'(dsc_rec_q[255:224]);
    wire         dsa_ok_w   = ot_cpl_i.status == APU_OBJTAB_OK &&
                              ot_cpl_i.entry.gen == dsc_rec_q[31:16] &&
                              ot_cpl_i.entry.aux[63:32] != APU_MEM_UNBACKED &&
                              dsa_moff_w <= dsa_msz_w &&
                              64'(dsc_rec_q[63:32]) <= dsa_msz_w - dsa_moff_w;
    wire [255:0] dsa_val_w  = {dsc_rec_q[255:80],
                               dsa_ok_w ? dsc_rec_q[79:72] : 8'h0,
                               dsc_rec_q[71:32],
                               dsa_ok_w ? (ot_cpl_i.entry.aux[63:32] + dsc_rec_q[255:224]) : dsc_rec_q[31:0]};

    wire [2:0]  ls_l_w   = ls_lane_q[2:0];
    wire [31:0] tx1_tg_w = va_q[0][ls_l_w][1];
    wire [7:0]  tx4_at_w = g6lc_apu_vn_pkg::APU_VN_IMG_ATTR[tx_rec_q[119:112]];
    wire [4:0]  tx4_bpp_w = 5'(g6lc_apu_vn_pkg::APU_VN_IMG_BPP[tx_rec_q[119:112]]);
    wire [4:0]  tx4_qlod_w = va_q[1][ls_l_w][0][4:0];
    wire [4:0]  tx4_flod_w = (opc_q == 16'd95 && wc_q > 16'd6) ? va_q[2][ls_l_w][0][4:0] : 5'h0;

    // NR6/BC: block-compressed formats lay texels out on a 4x4-block grid —
    // mip pitch counts block-columns * block-bytes and the plane counts
    // block-rows, while tx_w0_q/tx_h0_q keep the texel dims for UV/bounds.
    wire        txd_isbc_w = f_vn_img_is_bc(tx_rec_q[119:112]);
    wire        txd_srgb_w = f_vn_img_is_srgb(tx_rec_q[119:112]);
    wire [15:0] txm_wd_w  = (tx_wm_q == 16'd0) ? 16'd1 : tx_wm_q;
    wire [15:0] txm_hd_w  = (tx_hm_q == 16'd0) ? 16'd1 : tx_hm_q;
    wire [15:0] txm_bw_w  = txd_isbc_w ? 16'(({16'h0, txm_wd_w} + 32'd3) >> 2) : txm_wd_w;
    wire [15:0] txm_bh_w  = txd_isbc_w ? 16'(({16'h0, txm_hd_w} + 32'd3) >> 2) : txm_hd_w;
    wire [31:0] txm_pit_w = (f_u_bpp(txm_bw_w, tx_bpp_q) + 32'd63) & ~32'd63;
    wire [31:0] txm_plane_w = f_mul16_32_sa(txm_pit_w, txm_bh_w);
    wire [31:0] txm_next_w  = tx_macc_q + txm_plane_w;

    // Parallel LOD bias + clamp (min_lod/max_lod are unsigned 8-bit >= 0,
    // eliminating the 4-step serial le0 overwrite chain!)
    wire signed [11:0] txc2_bs_w  = tx_smp_q[56] ? -12'({4'h0, tx_smp_q[55:48]})
                                                  :  12'({4'h0, tx_smp_q[55:48]});
    wire signed [11:0] txc2_min_w = $signed({4'h0, tx_smp_q[39:32]});
    wire signed [11:0] txc2_max_w = $signed({4'h0, tx_smp_q[47:40]});
    wire signed [11:0] txc2_sum_w = 12'($signed(t2_q[ls_l_w][0])) + txc2_bs_w;
    wire               txc2_lt_w  = (txc2_sum_w < txc2_min_w);
    wire               txc2_gt_w  = (txc2_sum_w > txc2_max_w);
    // Note: original sequential clamp ran (< min) THEN (> max) THEN (< 0);
    // since max >= 0 always, (> max) wins whenever max < min, and (< 0) is dead.
    wire signed [11:0] txc2_le_w  = txc2_gt_w ? txc2_max_w
                                  : (txc2_lt_w ? ((txc2_min_w > txc2_max_w) ? txc2_max_w : txc2_min_w)
                                               : txc2_sum_w);
    wire [4:0] txc2_lvl_m1_w = tx_lvl_q - 5'd1;
    wire [4:0] txc2_flr_w    = 5'(txc2_le_w >> 4);
    wire [4:0] txc2_rnd_w    = 5'((txc2_le_w + 12'sd8) >> 4);
    wire [4:0] txc2_m0_raw_w = (tx_smp_q[4] || tx_gath_q) ? txc2_flr_w : txc2_rnd_w;
    wire [4:0] txc2_m1_raw_w = (tx_smp_q[4] && !tx_gath_q) ? (txc2_flr_w + 5'd1) : txc2_m0_raw_w;
    wire [4:0] txc2_m0_w     = (txc2_m0_raw_w >= tx_lvl_q) ? txc2_lvl_m1_w : txc2_m0_raw_w;
    wire [4:0] txc2_m1_w     = (txc2_m1_raw_w >= tx_lvl_q) ? txc2_lvl_m1_w : txc2_m1_raw_w;

    wire signed [31:0] txc6_su0_w = t2_q[ls_l_w][0] +
        ((tx_osl_q != 3'd0) ? ($signed(va_q[tx_osl_q][ls_l_w][0]) <<< 8) : 32'sd0);
    wire signed [31:0] txc6_sv0_w = t2_q[ls_l_w][1] +
        ((tx_osl_q != 3'd0) ? ($signed(va_q[tx_osl_q][ls_l_w][1]) <<< 8) : 32'sd0);
    wire signed [31:0] txc6_su1_w = t2_q[ls_l_w][2];
    wire signed [31:0] txc6_sv1_w = t2_q[ls_l_w][3];
    wire [16:0] txc6_cu0_lin_w = f_twrap(txc6_su0_w >>> 8,       tx_w0_q, tx_smp_q[7:5]);
    wire [16:0] txc6_cu1_lin_w = f_twrap((txc6_su0_w >>> 8) + 1, tx_w0_q, tx_smp_q[7:5]);
    wire [16:0] txc6_cv0_lin_w = f_twrap(txc6_sv0_w >>> 8,       tx_h0_q, tx_smp_q[10:8]);
    wire [16:0] txc6_cv1_lin_w = f_twrap((txc6_sv0_w >>> 8) + 1, tx_h0_q, tx_smp_q[10:8]);
    wire [16:0] txc6_du0_lin_w = f_twrap(txc6_su1_w >>> 8,       tx_w1_q, tx_smp_q[7:5]);
    wire [16:0] txc6_du1_lin_w = f_twrap((txc6_su1_w >>> 8) + 1, tx_w1_q, tx_smp_q[7:5]);
    wire [16:0] txc6_dv0_lin_w = f_twrap(txc6_sv1_w >>> 8,       tx_h1_q, tx_smp_q[10:8]);
    wire [16:0] txc6_dv1_lin_w = f_twrap((txc6_sv1_w >>> 8) + 1, tx_h1_q, tx_smp_q[10:8]);
    wire [16:0] txc6_cu0_nr_w  = f_twrap(txc6_su0_w, tx_w0_q, tx_smp_q[7:5]);
    wire [16:0] txc6_cv0_nr_w  = f_twrap(txc6_sv0_w, tx_h0_q, tx_smp_q[10:8]);
    wire [16:0] txc6_du0_nr_w  = f_twrap(txc6_su1_w, tx_w1_q, tx_smp_q[7:5]);
    wire [16:0] txc6_dv0_nr_w  = f_twrap(txc6_sv1_w, tx_h1_q, tx_smp_q[10:8]);
    // One uv product per mip suffices for all four bilinear weights.
    // TXC6 captures the fractions before t2 is cleared. TXT0 commits
    // the weights before even the prefetched path can enter TXA.
    logic tx_weights_pending_q;
    wire capture_weights_w;
    assign capture_weights_w = st_q == W_TXC6 && tx_lin_q && !tx_gath_q;
    logic [16:0] tx_weight_w [8];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) tx_weights_pending_q <= 1'b0;
      else tx_weights_pending_q <= capture_weights_w;
    end
    for (genvar mip = 0; mip < 2; mip++) begin : gen_weights
      wire [7:0] u = mip == 0 ? txc6_su0_w[7:0] : txc6_su1_w[7:0];
      wire [7:0] v = mip == 0 ? txc6_sv0_w[7:0] : txc6_sv1_w[7:0];
      logic [7:0] u_q, v_q;
      logic [15:0] uv_q;
      wire [15:0] pair_sum [4];
      for (genvar k = 0; k < 4; k++) begin : gen_pair
        assign pair_sum[k] = (u[2*k] ? {8'b0,v} << (2*k) : 16'b0) +
                             (u[2*k+1] ? {8'b0,v} << (2*k+1) : 16'b0);
      end
      wire [15:0] uv_lo = pair_sum[0] + pair_sum[1];
      wire [15:0] uv_hi = pair_sum[2] + pair_sum[3];
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          u_q <= '0; v_q <= '0; uv_q <= '0;
        end else if (capture_weights_w) begin
          u_q <= u; v_q <= v; uv_q <= uv_lo + uv_hi;
        end
      end
      wire [16:0] uv = {1'b0, uv_q};
      wire [16:0] u256 = {1'b0, u_q, 8'b0};
      wire [16:0] v256 = {1'b0, v_q, 8'b0};
      assign tx_weight_w[4*mip]   = {1'b1, uv_q} - (u256 + v256);
      assign tx_weight_w[4*mip+1] = u256 - uv;
      assign tx_weight_w[4*mip+2] = v256 - uv;
      assign tx_weight_w[4*mip+3] = uv;
    end

    // BC samples address the 4x4 block grid: row = v>>2, col = u>>2; the
    // in-block texel (u[1:0],v[1:0]) is decoded by u_bc_dec, not the address.
    wire [31:0] tu_ly_base_w = tx_rec_q[31:0] + f_mul16_32_sa(tx_laysz_q, tx_ly_q);
    wire [15:0] txb_ueff_w   = txd_isbc_w ? {2'b00, tx_iu_q[15:2]} : tx_iu_q[15:0];
    wire [15:0] txb_veff_w   = txd_isbc_w ? {2'b00, tx_iv_q[15:2]} : tx_iv_q[15:0];
    wire [31:0] txb_ta_w     = tu_ly_base_w + tx_mof0_q +
                               f_mul16_32_sa(tx_pit0_q, txb_veff_w) +
                               f_u_bpp(txb_ueff_w, tx_bpp_q);
    wire [31:0] txt0_mof_w   = (tx_gm_q[tx_gi_q[2:0]] == 5'd1) ? tx_mof1_q : tx_mof0_q;
    wire [31:0] txt0_pit_w   = (tx_gm_q[tx_gi_q[2:0]] == 5'd1) ? tx_pit1_q : tx_pit0_q;
    wire [15:0] txt0_ueff_w  = txd_isbc_w ? {2'b00, tx_gu_q[tx_gi_q[2:0]][15:2]}
                                          : tx_gu_q[tx_gi_q[2:0]][15:0];
    wire [15:0] txt0_veff_w  = txd_isbc_w ? {2'b00, tx_gv_q[tx_gi_q[2:0]][15:2]}
                                          : tx_gv_q[tx_gi_q[2:0]][15:0];
    wire [31:0] txt0_ta_w    = tu_ly_base_w + txt0_mof_w +
                               f_mul16_32_sa(txt0_pit_w, txt0_veff_w) +
                               f_u_bpp(txt0_ueff_w, tx_bpp_q);

    // Keep both additions modulo 2^32, including wrapped view endpoints.
    wire [31:0] tap_end_w, view_end_w;
    assign tap_end_w = txt0_ta_w + {27'b0, tx_bpp_q};
    assign view_end_w = tx_rec_q[31:0] + tx_rec_q[63:32];
    wire [15:0] matrix_stride_w;
    assign matrix_stride_w = (|va_q[0][0][3][15:0]) ? va_q[0][0][3][15:0] :
                                  va_q[0][0][1][3:0] == APU_SH_SC_UNIFORM ? 16'd16 : 16'd0;
    wire tx_buffer_view_w, tx_merged_w, tx_bad_view_w;
    assign tx_buffer_view_w = tx_rec_q[71:65] == 7'd2;
    assign tx_merged_w = tx_samp_q && tx1_tg_w[31];
    assign tx_bad_view_w = (tx_samp_q && tx_rec_q[71:64] != 8'd1) || (|tx_rec_q[126:125]);
    wire [7:0]   txd_fmt_w = tx_rec_q[119:112];
    wire         txd_bgr_w = g6lc_apu_vn_pkg::APU_VN_IMG_ATTR[txd_fmt_w][6];
    wire [127:0] txd_tdw_w = {tx_td_q[1], tx_td_q[0]} >> {25'h0, tx_ta_q[2:0], 3'b000};
    wire         txd_cmp_w = !tx_cen_q ? 1'b1
                           : tx_isflt_q ? f_fcmp32(va_q[2][ls_l_w][0],
                                          tx_brd_q ? f_bord32(tx_bcol_q[2:0], 3'd0) : txd_tdw_w[31:0], tx_cmp_q)
                           : !tx_isint_q ? f_dcmp(tx_r16_q,
                                           tx_brd_q ? f_bord16(tx_bcol_q[2:0], 3'd0) : txd_tdw_w[15:0], tx_cmp_q)
                           : 1'b1;

    // NR6/BC: one shared 4x4-block decoder — blk_i is the fetched 16B block
    // (tx_ta_q[2:0]==0 on the block grid), and the in-block texel rides the
    // gather-point index (coord[1:0] = u,v mod 4).  W_TXD turns rgba_o into
    // the linear u16 or fp32 channels exactly like the uncompressed path.
    wire [3:0][15:0] tx_bc_rgba_w;
    wire             tx_bc_fp16_w;
    g6lc_apu_bc_dec #(.Enable(1'b1)) u_bc_dec (
      .fmt_i     (g6lc_apu_vn_pkg::APU_VN_IMG_BC_CODEC[txd_fmt_w[5:0]]),
      .blk_i     (txd_tdw_w),
      .tx_i      (tx_gu_q[tx_gi_q[2:0]][1:0]),
      .ty_i      (tx_gv_q[tx_gi_q[2:0]][1:0]),
      .rgba_o    (tx_bc_rgba_w),
      .is_fp16_o (tx_bc_fp16_w)
    );

    // =========================================================================
    // CS-4: g6lc_apu_tex_unit fast path.  Only formats the unit decodes
    // bit-identically to W_TXD are intercepted; everything else falls
    // through to the legacy W_TXP/W_TXF*/W_TXT*/W_TXD path.
    //   - BC: any non-sRGB block format whose block base is 16B-aligned.
    //     txt0_ta_w[3:0]==0 keeps the block in lane_blk[63:0] for the
    //     8-byte BC1/BC4 families (offset-8 blocks stay on the legacy path)
    //     and fills the line for the 16-byte BC2/3/5/6H/7 families.  The
    //     shared g6lc_apu_bc_dec gives bit-identical texels; sRGB is
    //     excluded because W_TXD applies APU_SRGB_TO_LIN which the unit
    //     does not.
    //   - Uncompressed: only R8G8B8A8_UNORM (fmt 2, bpp 4) — the sole 32bpp
    //     UNORM case the unit's raw_rgba extracts.  Its {8'h0,u8} output is
    //     re-replicated to the u16 {u8,u8} W_TXD produces below.
    // =========================================================================
    wire        tu_bc_ok  = txd_isbc_w && !txd_srgb_w && (txt0_ta_w[3:0] == 4'h0);
    wire        tu_raw_ok = !txd_isbc_w && (tx_bpp_q == 5'd4) && (txd_fmt_w == 8'd2);
    // tx_dref_q compare ops read the raw texel (txd_tdw_w) which the unit
    // does not supply; tx_isint_q routes W_TXA through tx_fc_q which the
    // UNORM expansion leaves zero — both stay on the legacy path.
    wire        tu_fast_w = TexUnitEn && !tx_dref_q && !tx_isint_q &&
                            (tu_bc_ok || tu_raw_ok);
    // request fields for the CURRENT gather point: txt0_ta_w / tx_gu_q /
    // tx_gv_q are stable from W_TXT0 through W_TUQ/W_TUW
    wire [63:0] tu_blk_w   = ({32'h0, txt0_ta_w} & ~64'hF);
    wire [1:0]  tu_txi_w   = txd_isbc_w ? tx_gu_q[tx_gi_q[2:0]][1:0]
                                      : txt0_ta_w[3:2];
    wire [1:0]  tu_tyi_w   = txd_isbc_w ? tx_gv_q[tx_gi_q[2:0]][1:0] : 2'b00;
    wire [3:0]  tu_bcfmt_w = g6lc_apu_vn_pkg::APU_VN_IMG_BC_CODEC[txd_fmt_w[5:0]];
    // ---- 3-stage BitField + 2-stage DotProduct/FConvert + Per-Lane Subgroup Scan ----
    // H-PT4: pure genvar wires feed separate cold always_ff domains -> < 28 FO4!
    logic [31:0] bf_sh_q   [LAN][VEC];
    logic [31:0] bf_bmsk_q [LAN];
    logic [31:0] bf_msk_q  [LAN];
    logic [4:0]  bf_rsh_q  [LAN];
    logic [1:0]  bf_mode_q [LAN];
    for (genvar gbl = 0; gbl < LAN; gbl++) begin : g_bf_pipe
      logic [4:0]  bf_msh_q, bf_lsh_q, bf_rsh202_q;
      logic [1:0]  bf_sh_sel_q;
      logic        bf_go1_q;
      wire [5:0]  end6_w  = {1'b0, va_q[1][gbl][0][4:0]} + {1'b0, va_q[2][gbl][0][4:0]};
      wire [4:0]  lsh5_w  = 5'(6'd32 - end6_w);
      wire [4:0]  rsh5_w  = 5'(6'd32 - {1'b0, va_q[2][gbl][0][4:0]});
      wire [31:0] m201_w  = (va_q[3][gbl][0] >= 32'd32) ? 32'hFFFF_FFFF : f_bf_mask32(va_q[3][gbl][0][4:0]);
      wire [31:0] m203_w  = (va_q[2][gbl][0] >= 32'd32) ? 32'hFFFF_FFFF : f_bf_mask32(va_q[2][gbl][0][4:0]);
      wire [1:0]  md202_w = (va_q[2][gbl][0] == 32'd0) ? 2'd0 :
                            (va_q[1][gbl][0] >= 32'd32) ? 2'd1 :
                            ((va_q[2][gbl][0] >= 32'd32) || (end6_w > 6'd32)) ? 2'd2 : 2'd3;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          bf_bmsk_q[gbl] <= '0; bf_rsh_q[gbl] <= '0; bf_mode_q[gbl] <= '0;
          bf_msh_q <= '0; bf_lsh_q <= '0; bf_rsh202_q <= '0; bf_sh_sel_q <= '0; bf_go1_q <= 1'b0;
        end else begin
          bf_go1_q <= bf_go_q[gbl];
          if (bf_go_q[gbl]) begin
            bf_msh_q    <= (opc_q == 16'd201) ? va_q[2][gbl][0][4:0] : 5'd0;
            bf_lsh_q    <= (opc_q == 16'd201) ? va_q[2][gbl][0][4:0] : lsh5_w;
            bf_rsh202_q <= va_q[1][gbl][0][4:0];
            unique case (opc_q[1:0])
              2'd1: begin
                bf_mode_q[gbl] <= (va_q[3][gbl][0] == 32'd0 || va_q[2][gbl][0] >= 32'd32) ? 2'd0 : 2'd2;
                bf_bmsk_q[gbl] <= m201_w;
                bf_rsh_q[gbl]  <= '0;
                bf_sh_sel_q    <= 2'd0;
              end
              2'd3: begin
                bf_mode_q[gbl] <= (va_q[2][gbl][0] == 32'd0 || va_q[1][gbl][0] >= 32'd32) ? 2'd0 : 2'd2;
                bf_bmsk_q[gbl] <= m203_w;
                bf_rsh_q[gbl]  <= '0;
                bf_sh_sel_q    <= 2'd2;
              end
              default: begin
                bf_mode_q[gbl] <= md202_w;
                bf_bmsk_q[gbl] <= 32'hFFFF_FFFF;
                bf_rsh_q[gbl]  <= rsh5_w;
                bf_sh_sel_q    <= (md202_w == 2'd1) ? 2'd1 : (md202_w == 2'd2) ? 2'd2 : 2'd3;
              end
            endcase
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          bf_msk_q[gbl] <= '0;
          for (int c = 0; c < VEC; c++) bf_sh_q[gbl][c] <= '0;
        end else if (bf_go1_q) begin
          bf_msk_q[gbl] <= bf_bmsk_q[gbl] << bf_msh_q;
          for (int c = 0; c < VEC; c++) begin
            unique case (bf_sh_sel_q)
              2'd0:    bf_sh_q[gbl][c] <= va_q[1][gbl][c] << bf_lsh_q;
              2'd1:    bf_sh_q[gbl][c] <= {32{va_q[0][gbl][c][31]}};
              2'd2:    bf_sh_q[gbl][c] <= va_q[0][gbl][c] >> bf_rsh202_q;
              default: bf_sh_q[gbl][c] <= va_q[0][gbl][c] << bf_lsh_q;
            endcase
          end
        end
      end
    end

    // Per-lane go_q driven Integer Dot Product (4450..4455): 1 adder per stage (< 14 FO4!)
    logic signed [18:0] dot_s01_s_q [LAN], dot_s23_s_q [LAN];
    logic        [18:0] dot_s01_u_q [LAN], dot_s23_u_q [LAN];
    wire  [31:0]        dot_res_w   [LAN];
    for (genvar gdt = 0; gdt < LAN; gdt++) begin : g_dot_pipe
      wire [31:0] a_w = va_q[0][gdt][0];
      wire [31:0] b_w = va_q[1][gdt][0];
      logic signed [17:0] pr_q [4];
      logic               dot_go1_q, dot_go2_q, dot_go3_q;
      for (genvar gk = 0; gk < 4; gk++) begin : g_dk
        wire signed [8:0]  aa_w = (opc_q == 16'd4451 || opc_q == 16'd4454)
                                ? {1'b0, a_w[gk*8 +: 8]} : {a_w[gk*8+7], a_w[gk*8 +: 8]};
        wire signed [8:0]  bb_w = (opc_q == 16'd4450 || opc_q == 16'd4453)
                                ? {b_w[gk*8+7], b_w[gk*8 +: 8]} : {1'b0, b_w[gk*8 +: 8]};
        wire signed [17:0] ax_w = {{9{aa_w[8]}}, aa_w};
        logic signed [17:0] p01_q, p23_q, p45_q, p67_q, p8_q, pab_q, pcd_q;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            p01_q <= '0; p23_q <= '0; p45_q <= '0; p67_q <= '0; p8_q <= '0;
          end else if (dot_go_q[gdt]) begin
            p01_q <= (bb_w[0] ? ax_w              : 18'sd0) + (bb_w[1] ? {ax_w[16:0], 1'b0} : 18'sd0);
            p23_q <= (bb_w[2] ? {ax_w[15:0], 2'b0}: 18'sd0) + (bb_w[3] ? {ax_w[14:0], 3'b0} : 18'sd0);
            p45_q <= (bb_w[4] ? {ax_w[13:0], 4'b0}: 18'sd0) + (bb_w[5] ? {ax_w[12:0], 5'b0} : 18'sd0);
            p67_q <= (bb_w[6] ? {ax_w[11:0], 6'b0}: 18'sd0) + (bb_w[7] ? {ax_w[10:0], 7'b0} : 18'sd0);
            p8_q  <= (bb_w[8] ? {ax_w[9:0],  8'b0}: 18'sd0);
          end
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            pab_q <= '0; pcd_q <= '0; pr_q[gk] <= '0;
          end else begin
            if (dot_go1_q) begin
              pab_q <= p01_q + p23_q;
              pcd_q <= (p45_q + p67_q);
            end
            if (dot_go2_q) begin
              pr_q[gk] <= (pab_q + pcd_q) - p8_q;
            end
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          dot_go1_q <= 1'b0; dot_go2_q <= 1'b0; dot_go3_q <= 1'b0;
          dot_s01_s_q[gdt] <= '0; dot_s23_s_q[gdt] <= '0;
          dot_s01_u_q[gdt] <= '0; dot_s23_u_q[gdt] <= '0;
        end else begin
          dot_go1_q <= dot_go_q[gdt];
          dot_go2_q <= dot_go1_q;
          dot_go3_q <= dot_go2_q;
          if (dot_go3_q) begin
            dot_s01_s_q[gdt] <= 19'(pr_q[0]) + 19'(pr_q[1]);
            dot_s23_s_q[gdt] <= 19'(pr_q[2]) + 19'(pr_q[3]);
            dot_s01_u_q[gdt] <= {1'b0, 18'(pr_q[0])} + {1'b0, 18'(pr_q[1])};
            dot_s23_u_q[gdt] <= {1'b0, 18'(pr_q[2])} + {1'b0, 18'(pr_q[3])};
          end
        end
      end
      wire signed [19:0] sum4_s_w = 20'(dot_s01_s_q[gdt]) + 20'(dot_s23_s_q[gdt]);
      wire        [19:0] sum4_u_w = {1'b0, dot_s01_u_q[gdt]} + {1'b0, dot_s23_u_q[gdt]};
      wire        [32:0] sat_u_w  = {13'h0, sum4_u_w} + {1'b0, va_q[2][gdt][0]};
      wire signed [32:0] sat_s_w  = {{13{sum4_s_w[19]}}, sum4_s_w} + {va_q[2][gdt][0][31], va_q[2][gdt][0]};
      wire               ovhi_s_w = !sat_s_w[32] &&  sat_s_w[31];
      wire               ovlo_s_w =  sat_s_w[32] && !sat_s_w[31];
      assign dot_res_w[gdt] =
          (opc_q == 16'd4451) ? {12'h0, sum4_u_w} :
          (opc_q == 16'd4454) ? (sat_u_w[32] ? 32'hFFFF_FFFF : sat_u_w[31:0]) :
          (opc_q == 16'd4453 || opc_q == 16'd4455)
            ? (ovhi_s_w ? 32'h7FFF_FFFF : ovlo_s_w ? 32'h8000_0000 : sat_s_w[31:0])
            : {{12{sum4_s_w[19]}}, sum4_s_w};
    end

    // Per-lane go_q driven OpFConvert(115) & OpQuantizeToF16(116): separate Stage 0/1/2 always_ff (< 14 FO4!)
    logic [31:0] fcv_mid_q [LAN][VEC];
    wire         fcv_dst_h_w = (rsz_q == 16'd2) || ((ncomp_q > 4'd1) && ((rsz_q >> 1) == {12'h0, ncomp_q}));
    wire         fcv_src_h_w = (ot_sz_q == 16'd2) || ((ot_comps_q > 3'd1) && ((ot_sz_q >> 1) == {13'h0, ot_comps_q}));
    for (genvar gfl = 0; gfl < LAN; gfl++) begin : g_fcv_pipe
      logic               d_sgn_q, d_inf_q, d_zero_q, d_nan_q, d_st_n_q, d_sub_st_q, fcv_use_w_q;
      logic               fcv_go1_q, fcv_go2_q, fcv_go3_q;
      logic [1:0]         d_cls_q, fcv_sel_q;
      logic signed [12:0] d_ue_q;
      logic [51:0]        d_m_q;
      logic [23:0]        d_sub_hi_q;
      logic [31:0]        d_nrm_r_q, d_f64_r_q;
      logic [31:0]        f16_w_q  [VEC];
      logic [15:0]        f16_q_q  [VEC];
      wire [63:0]         d_in_w   = {va_q[0][gfl][1], va_q[0][gfl][0]};
      wire [53:0]         sub_sh_w = {1'b1, d_m_q, 1'b0} >> 5'(1 - d_ue_q);
      wire                inc_s_w  = d_sub_hi_q[0] && (d_sub_st_q || d_sub_hi_q[1]);
      wire [24:0]         fm_s_w   = {2'b0, d_sub_hi_q[23:1]} + {24'h0, inc_s_w};
      wire [31:0]         sub_r_w  = fm_s_w[23] ? {d_sgn_q, 8'h01, 23'h0} : {d_sgn_q, 8'h00, fm_s_w[22:0]};
      wire                inc_n_w  = d_m_q[28] && (d_m_q[27] || d_st_n_q || d_m_q[29]);
      wire [24:0]         fm_n_w   = {2'b0, d_m_q[51:29]} + {24'h0, inc_n_w};
      wire [7:0]          fe_n_w   = d_ue_q[7:0] + {7'h0, fm_n_w[23]};
      wire [31:0]         nrm_r_w  = (fe_n_w == 8'hFF) ? {d_sgn_q, 8'hFF, 23'h0} : {d_sgn_q, fe_n_w, fm_n_w[22:0]};
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          d_sgn_q <= 1'b0; d_inf_q <= 1'b0; d_zero_q <= 1'b0; d_nan_q <= 1'b0; d_st_n_q <= 1'b0;
          fcv_go1_q <= 1'b0; fcv_go2_q <= 1'b0; fcv_go3_q <= 1'b0;
          d_ue_q <= '0; d_m_q <= '0;
          for (int c = 0; c < VEC; c++) begin f16_w_q[c] <= '0; f16_q_q[c] <= '0; end
        end else begin
          fcv_go1_q <= fcv_go_q[gfl];
          fcv_go2_q <= fcv_go1_q;
          fcv_go3_q <= fcv_go2_q;
          d_sgn_q   <= d_in_w[63];
          d_inf_q   <= (d_in_w[62:52] == 11'h7FF);
          d_zero_q  <= (d_in_w[62:52] == 11'h000);
          d_nan_q   <= (d_in_w[51:0] != 52'h0);
          d_ue_q    <= $signed({2'b0, d_in_w[62:52]}) - 13'sd896;
          d_m_q     <= d_in_w[51:0];
          d_st_n_q  <= |d_in_w[26:0];
          for (int c = 0; c < VEC; c++) begin
            f16_w_q[c] <= f_f16_f32(va_q[0][gfl][c][15:0]);
            f16_q_q[c] <= f_f32_f16(va_q[0][gfl][c]);
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          d_sub_hi_q <= '0; d_sub_st_q <= 1'b0; d_cls_q <= '0; d_nrm_r_q <= '0;
          fcv_sel_q  <= '0; fcv_use_w_q <= 1'b0; d_f64_r_q <= '0;
        end else begin
          if (fcv_go1_q) begin
            d_sub_hi_q  <= sub_sh_w[52:29];
            d_sub_st_q  <= |sub_sh_w[28:0];
            d_nrm_r_q   <= nrm_r_w;
            fcv_use_w_q <= fcv_src_h_w && !fcv_dst_h_w;
            fcv_sel_q   <= (opc_q == 16'd116)                                    ? 2'd0
                         : ((rsz_q == 16'd4 || rsz_q == 16'd2) && ot_sz_q == 16'd8) ? 2'd1
                         : (rsz_q == 16'd8 && ot_sz_q == 16'd2)                  ? 2'd2 : 2'd3;
            d_cls_q     <= d_inf_q                          ? 2'd0
                         : (d_zero_q || (d_ue_q < -13'sd24))? 2'd1
                         : (d_ue_q >= 13'sd255)             ? 2'd0
                         : (d_ue_q <= 13'sd0)               ? 2'd2 : 2'd3;
          end
          if (fcv_go2_q) begin
            unique case (d_cls_q)
              2'd0:    d_f64_r_q <= {d_sgn_q, 8'hFF, (d_inf_q && d_nan_q) ? {1'b1, d_m_q[50:29]} : 23'h0};
              2'd1:    d_f64_r_q <= {d_sgn_q, 31'h0};
              2'd2:    d_f64_r_q <= sub_r_w;
              default: d_f64_r_q <= d_nrm_r_q;
            endcase
          end
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          for (int c = 0; c < VEC; c++) fcv_mid_q[gfl][c] <= '0;
        end else if (fcv_go3_q) begin
          unique case (fcv_sel_q)
            2'd0: for (int c = 0; c < VEC; c++) fcv_mid_q[gfl][c] <= {16'h0, f16_q_q[c]};
            2'd1: begin
              fcv_mid_q[gfl][0] <= d_f64_r_q;
              for (int c = 1; c < VEC; c++) fcv_mid_q[gfl][c] <= '0;
            end
            2'd2: begin
              fcv_mid_q[gfl][0] <= f16_w_q[0];
              for (int c = 1; c < VEC; c++) fcv_mid_q[gfl][c] <= '0;
            end
            default: begin
              for (int c = 0; c < VEC; c++)
                fcv_mid_q[gfl][c] <= fcv_use_w_q ? f16_w_q[c] : va_q[0][gfl][c];
            end
          endcase
        end
      end
    end

    // Per-lane sequential Subgroup Scan/Reduce (349..364): 1 lane/cycle (0 8x32x32 Mul chain!)
    logic [2:0]  sgr_l_q;
    logic [31:0] sgr_acc_q  [VEC];
    logic [31:0] sgr_pref_q [LAN][VEC];
    wire  [31:0] sgr_ident_w =
        (opc_q == 16'd351 || opc_q == 16'd362) ? 32'd1 :
        (opc_q == 16'd353) ? 32'h7FFF_FFFF :
        (opc_q == 16'd354 || opc_q == 16'd359) ? 32'hFFFF_FFFF :
        (opc_q == 16'd356) ? 32'h8000_0000 : 32'h0;
    wire  [31:0] sgr_nxt_w [VEC];
    for (genvar gsc = 0; gsc < VEC; gsc++) begin : g_sgr_step
      wire [31:0] base_acc_w = ((ops_q[3] == 32'd3) && ((sgr_l_q & sg_mask_w) == 3'd0))
                             ? sgr_ident_w : sgr_acc_q[gsc];
      wire [31:0] v_w        = va_q[0][sgr_l_q][gsc];
      logic [31:0] comb_w;
      always_comb begin
        unique case (opc_q)
          16'd349: comb_w = base_acc_w + v_w;
          16'd351: comb_w = base_acc_w * v_w;
          16'd353: comb_w = ($signed(v_w) < $signed(base_acc_w)) ? v_w : base_acc_w;
          16'd354: comb_w = (v_w < base_acc_w) ? v_w : base_acc_w;
          16'd356: comb_w = ($signed(v_w) > $signed(base_acc_w)) ? v_w : base_acc_w;
          16'd357: comb_w = (v_w > base_acc_w) ? v_w : base_acc_w;
          16'd359: comb_w = base_acc_w & v_w;
          16'd360: comb_w = base_acc_w | v_w;
          16'd361: comb_w = base_acc_w ^ v_w;
          16'd362: comb_w = {31'h0, (|base_acc_w) & (|v_w)};
          16'd363: comb_w = {31'h0, (|base_acc_w) | (|v_w)};
          default: comb_w = {31'h0, (|base_acc_w) ^ (|v_w)};
        endcase
      end
      assign sgr_nxt_w[gsc] = act_sgr_q[sgr_l_q] ? comb_w : base_acc_w;
    end

    // Pre-slice matrix constant column during idle W_MRD0 cycle via constant-arm
    // unique case (eliminates 512b dynamic bit-index across 1,024 bits = 62.0 -> <18 FO4!)
    logic [3:0][31:0] mrd_cst_q;
    logic             mrd_iscst_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mrd_cst_q   <= '0;
        mrd_iscst_q <= 1'b0;
      end else if (st_q == W_MRD0 || st_q == W_XC0) begin
        automatic logic [1:0] cs_sl = (st_q == W_XC0) ? 2'd0 : mrds_q;
        mrd_iscst_q <= (otag_q[cs_sl] == APU_SH_RT_CONST);
        for (int c = 0; c < 4; c++) begin
          logic [3:0] widx;
          widx = mrd_q[3:0] + 4'(c);
          unique case (widx)
            4'd0:  mrd_cst_q[c] <= ocst_q[cs_sl][  0 +: 32];
            4'd1:  mrd_cst_q[c] <= ocst_q[cs_sl][ 32 +: 32];
            4'd2:  mrd_cst_q[c] <= ocst_q[cs_sl][ 64 +: 32];
            4'd3:  mrd_cst_q[c] <= ocst_q[cs_sl][ 96 +: 32];
            4'd4:  mrd_cst_q[c] <= ocst_q[cs_sl][128 +: 32];
            4'd5:  mrd_cst_q[c] <= ocst_q[cs_sl][160 +: 32];
            4'd6:  mrd_cst_q[c] <= ocst_q[cs_sl][192 +: 32];
            4'd7:  mrd_cst_q[c] <= ocst_q[cs_sl][224 +: 32];
            4'd8:  mrd_cst_q[c] <= ocst_q[cs_sl][256 +: 32];
            4'd9:  mrd_cst_q[c] <= ocst_q[cs_sl][288 +: 32];
            4'd10: mrd_cst_q[c] <= ocst_q[cs_sl][320 +: 32];
            4'd11: mrd_cst_q[c] <= ocst_q[cs_sl][352 +: 32];
            4'd12: mrd_cst_q[c] <= ocst_q[cs_sl][384 +: 32];
            4'd13: mrd_cst_q[c] <= ocst_q[cs_sl][416 +: 32];
            4'd14: mrd_cst_q[c] <= ocst_q[cs_sl][448 +: 32];
            default: mrd_cst_q[c] <= ocst_q[cs_sl][480 +: 32];
          endcase
        end
      end
    end
    logic [31:0] chx_p_q    [LAN][8];
    logic [31:0] chx_n0_q   [LAN];
    logic [31:0] chx_n1_q   [LAN];
    logic [31:0] chx_n2_q   [LAN];
    logic [31:0] chx_n3_q   [LAN];
    logic [31:0] chx_lo_q   [LAN];
    logic [31:0] chx_hi_q   [LAN];
    logic [31:0] chx_prod_q [LAN];
    wire  [31:0] chx_p_w    [LAN][8];
    for (genvar gcx = 0; gcx < LAN; gcx++) begin : g_chx_prod
      assign chx_p_w[gcx][0] = f_mul2_32_sa(vix_q[gcx][0],                al_st_q[1:0]);
      assign chx_p_w[gcx][1] = f_mul2_32_sa({vix_q[gcx][0][29:0],  2'h0}, al_st_q[3:2]);
      assign chx_p_w[gcx][2] = f_mul2_32_sa({vix_q[gcx][0][27:0],  4'h0}, al_st_q[5:4]);
      assign chx_p_w[gcx][3] = f_mul2_32_sa({vix_q[gcx][0][25:0],  6'h0}, al_st_q[7:6]);
      assign chx_p_w[gcx][4] = f_mul2_32_sa({vix_q[gcx][0][23:0],  8'h0}, al_st_q[9:8]);
      assign chx_p_w[gcx][5] = f_mul2_32_sa({vix_q[gcx][0][21:0], 10'h0}, al_st_q[11:10]);
      assign chx_p_w[gcx][6] = f_mul2_32_sa({vix_q[gcx][0][19:0], 12'h0}, al_st_q[13:12]);
      assign chx_p_w[gcx][7] = f_mul2_32_sa({vix_q[gcx][0][17:0], 14'h0}, al_st_q[15:14]);
    end
    logic [31:0] tx_base0_q, tx_base1_q, tx_end_mbpp_q;
    logic [31:0] tu_pp_q    [4][8];
    logic [31:0] tu_pn0_q   [4];
    logic [31:0] tu_pn1_q   [4];
    logic [31:0] tu_pn2_q   [4];
    logic [31:0] tu_pn3_q   [4];
    logic [31:0] tu_plo_q   [4];
    logic [31:0] tu_phi_q   [4];
    logic [31:0] tu_prod_q  [4];
    logic [31:0] tu_ubase_q [4];
    wire  [31:0] tu_pp_w    [4][8];
    wire  [31:0] tu_ubase_w [4];
    logic [31:0] tu_qta     [4];
    logic [1:0]  tu_qtxi    [4];
    logic [1:0]  tu_qtyi    [4];
    logic [3:0]  tu_qmask_w;
    for (genvar gq = 0; gq < 4; gq++) begin : g_tu_qprep
      wire [2:0]  gi_w    = {tx_gi_q[2], gq[1:0]};
      wire [31:0] bm_w    = (tx_gm_q[gi_w] == 5'd1) ? tx_base1_q : tx_base0_q;
      wire [31:0] pit_w   = (tx_gm_q[gi_w] == 5'd1) ? tx_pit1_q  : tx_pit0_q;
      wire [15:0] u_eff_w = txd_isbc_w ? {2'b00, tx_gu_q[gi_w][15:2]} : tx_gu_q[gi_w][15:0];
      wire [15:0] v_eff_w = txd_isbc_w ? {2'b00, tx_gv_q[gi_w][15:2]} : tx_gv_q[gi_w][15:0];
      wire [31:0] ub_w    = txd_isbc_w
                              ? ((tx_bpp_q == 5'd8) ? {13'h0, u_eff_w, 3'b000}
                                                    : {12'h0, u_eff_w, 4'b0000})
                              : {14'h0, u_eff_w, 2'b00};
      assign tu_pp_w[gq][0] = f_mul2_32_sa(pit_w,                v_eff_w[1:0]);
      assign tu_pp_w[gq][1] = f_mul2_32_sa({pit_w[29:0],  2'h0}, v_eff_w[3:2]);
      assign tu_pp_w[gq][2] = f_mul2_32_sa({pit_w[27:0],  4'h0}, v_eff_w[5:4]);
      assign tu_pp_w[gq][3] = f_mul2_32_sa({pit_w[25:0],  6'h0}, v_eff_w[7:6]);
      assign tu_pp_w[gq][4] = f_mul2_32_sa({pit_w[23:0],  8'h0}, v_eff_w[9:8]);
      assign tu_pp_w[gq][5] = f_mul2_32_sa({pit_w[21:0], 10'h0}, v_eff_w[11:10]);
      assign tu_pp_w[gq][6] = f_mul2_32_sa({pit_w[19:0], 12'h0}, v_eff_w[13:12]);
      assign tu_pp_w[gq][7] = f_mul2_32_sa({pit_w[17:0], 14'h0}, v_eff_w[15:14]);
      assign tu_ubase_w[gq] = bm_w + ub_w;
      wire [31:0] ta_w      = tu_prod_q[gq] + tu_ubase_q[gq];
      assign tu_qta[gq]     = ta_w;
      assign tu_qtxi[gq]    = txd_isbc_w ? tx_gu_q[gi_w][1:0] : ta_w[3:2];
      assign tu_qtyi[gq]    = txd_isbc_w ? tx_gv_q[gi_w][1:0] : 2'b00;
      assign tu_qmask_w[gq] = (tx_gi_q + 4'(gq) < tx_gn_q) &&
                              !tx_gb_q[gi_w] &&
                              !(ta_w > tx_end_mbpp_q) &&
                              !tx_dref_q && !tx_isint_q &&
                              ((txd_isbc_w && !txd_srgb_w && (ta_w[3:0] == 4'h0)) ||
                               (!txd_isbc_w && (tx_bpp_q == 5'd4) && (txd_fmt_w == 8'd2)));
    end
    wire        tu_inval_w = disp_i || (st_q == W_TXW0);
    wire        tu_fready  = (st_q == W_TUW);
    wire [127:0] tu_frsp_d = {tuf_data_q[1], tuf_data_q[0]};

    // H-PT1 + A134: active-wave cmask mirror (act_cur_q === cmask_q[wave_q]),
    // removing dynamic cmask_q[wave_q] indexing from all 200+ act_w sinks!
    logic                act_any_live_w;
    logic [RL-1:0]       act_first_live_w;
    always_comb begin
      act_any_live_w   = 1'b0;
      act_first_live_w = '0;
      for (int w = MaxWaves - 1; w >= 0; w--) begin
        if (nw_mask_q[w] && !wfin_q[w]) begin
          act_any_live_w   = 1'b1;
          act_first_live_w = RL'(w);
        end
      end
    end
    logic                pick_pos_q, pick_diff_q, any_live_q;
    logic [15:0]         pick_pc_q, first_pc_q;
    logic [LAN-1:0]      pick_act_q, first_act_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pick_pos_q  <= 1'b0; pick_diff_q <= 1'b0; any_live_q <= 1'b0;
        pick_pc_q   <= '0;   first_pc_q  <= '0;
        pick_act_q  <= '0;   first_act_q <= '0;
      end else begin
        pick_pos_q  <= (pick_nq >= 0);
        pick_diff_q <= (pick_nq >= 0) && (pick_nq != int'(wave_q));
        any_live_q  <= act_any_live_w;
        pick_pc_q   <= pc_q[RL'(pick_nq)];
        first_pc_q  <= pc_q[act_first_live_w];
        pick_act_q  <= cmask_q[RL'(pick_nq)];
        first_act_q <= cmask_q[act_first_live_w];
      end
    end
    wire bgt_ok_w    = (insns_q < ShaderBudget);
    wire act_sched_w = (st_q == W_SCHED2) || ((st_q == W_NEXT) && bgt_ok_w);
    wire act_wbfus_w = WavePipeEn && pick_pos_q && bgt_ok_w &&
                       ((st_q == W_WB2) || ((st_q == W_WB) && !wb2_q));
    wire [LAN-1:0] act_cf_ret_w = cfln_q[wave_q][csp_q[wave_q] - 5'd1] & ~dead_q[wave_q];
    wire cf_branch_w;
    assign cf_branch_w = opc_q == 16'd249 || opc_q == 16'd250 || opc_q == 16'd251;
    // Branches update active lanes; an unwind restores the caller label
    // only for surviving lanes. A return wins if both enables are set.
    wire labels_clear_w, labels_branch_w, labels_return_w;
    assign labels_clear_w = !wait_expired_q && st_q == W_SC0 && !scratch_more_w;
    assign labels_branch_w = !wait_expired_q && st_q == W_CF0 && cf_done_w && cf_branch_w;
    assign labels_return_w = !wait_expired_q && st_q == W_CF0 && cf_done_w && !cf_flt && cf_ret;
    wire [9:0] caller_label_w;
    assign caller_label_w = cclbl_q[wave_q][csp_q[wave_q] - 5'd1];
    for (genvar l = 0; l < LAN; l++) begin : gen_lane_labels
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          for (int w = 0; w < MaxWaves; w++) begin
            cprev_q[w][l] <= '0;
            ctgt_q[w][l] <= '0;
          end
        end else if (labels_clear_w) begin
          cprev_q[wave_q][l] <= '0;
          ctgt_q[wave_q][l] <= '0;
        end else begin
          if (labels_branch_w && act_w[l]) begin
            cprev_q[wave_q][l] <= clbl_q[wave_q];
            ctgt_q[wave_q][l] <= ctg_w[l];
          end
          if (labels_return_w && act_cf_ret_w[l])
            cprev_q[wave_q][l] <= caller_label_w;
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        pc_cur_q <= '0;
      end else if (st_q == W_SCHED2) begin
        if (pick_pos_q)       pc_cur_q <= pick_pc_q;
        else if (any_live_q)  pc_cur_q <= first_pc_q;
      end else if (((st_q == W_NEXT) && bgt_ok_w) || act_wbfus_w) begin
        pc_cur_q <= pick_diff_q ? pick_pc_q : (pc_cur_q + wc_q);
      end
    end
    wire [1:0] act_upd_sel_w = ((st_q == W_CF0) && cf_done_w && !cf_flt) ? 2'd0
                             : (act_sched_w || act_wbfus_w)              ? 2'd1
                             : (st_q == W_SCLR)                          ? 2'd2 : 2'd3;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        act_cur_q <= '0; act_alu_q <= '0; act_mem_q <= '0; act_fpu_q <= '0; act_sgr_q <= '0;
        act_ctz_q <= '0; act_nz_q  <= 1'b0;
      end else begin
        act_ctz_q <= (|act_cur_q) ? f_ctz8(act_cur_q) : 3'd0;
        act_nz_q  <= |act_cur_q;
        unique case (act_upd_sel_w)
          2'd0: begin
            act_cur_q <= cf_ret ? act_cf_ret_w : cf_nact;
            act_alu_q <= cf_ret ? act_cf_ret_w : cf_nact;
            act_mem_q <= cf_ret ? act_cf_ret_w : cf_nact;
            act_fpu_q <= cf_ret ? act_cf_ret_w : cf_nact;
            act_sgr_q <= cf_ret ? act_cf_ret_w : cf_nact;
          end
          2'd1: begin
            if (pick_pos_q) begin
              act_cur_q <= pick_act_q; act_alu_q <= pick_act_q;
              act_mem_q <= pick_act_q; act_fpu_q <= pick_act_q; act_sgr_q <= pick_act_q;
            end else if (any_live_q) begin
              act_cur_q <= first_act_q; act_alu_q <= first_act_q;
              act_mem_q <= first_act_q; act_fpu_q <= first_act_q; act_sgr_q <= first_act_q;
            end
          end
          2'd2: begin
            act_cur_q <= cmask_q[0];
            act_alu_q <= cmask_q[0];
            act_mem_q <= cmask_q[0];
            act_fpu_q <= cmask_q[0];
            act_sgr_q <= cmask_q[0];
          end
          default: ;
        endcase
      end
    end
// pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      (st_q inside {W_F0, W_F1, W_LD0, W_LD1, W_RW1}) |->
        (pc_cur_q === pc_q[wave_q]))
      else $fatal(1, "pc_cur_q mismatch: st=%0d wave=%0d pc_cur=%x ref=%x",
                  st_q, wave_q, pc_cur_q, pc_q[wave_q]);
// pragma translate_on
// pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      (st_q inside {W_F0, W_F1, W_PRE, W_EX, W_LS0, W_WB, W_WB2, W_CF0}) |->
        (act_w === cmask_q[wave_q]))
      else $fatal(1, "act_cur_q mismatch: st=%0d wave=%0d act=%b ref=%b",
                  st_q, wave_q, act_w, cmask_q[wave_q]);
// pragma translate_on

    wire             tu_req_rdy;
    wire             tu_rsp_v;
    wire [3:0][3:0][15:0] tu_rsp_rgba;
    wire             tu_rsp_f16;
    wire             tu_freq_v;
    wire [63:0]      tu_faddr;

    // CS-4 / Wave-28: local quad texture unit only when TexUnitEn and not
    // shared.  With ExtTexUnit the tu_* client ports below connect to the
    // cluster arbiter + shared unit; the response side then selects the
    // external tu_*_i inputs (TexUnitEn) or idles (!TexUnitEn).
    if (TexUnitEn && !ExtTexUnit) begin : g_tu_local
      g6lc_apu_tex_unit #(.Enable(1'b1)) i_tex_unit (
        .clk_i            (clk_i),
        .rst_ni           (rst_ni),
        .inval_i          (tu_inval_w),
        .req_valid_i      (tu_req_v_q),
        .req_ready_o      (tu_req_rdy),
        .lane_mask_i      (tu_qmask_q),
        .is_bc_i          (tu_isbc_q),
        .bc_fmt_i         (tu_bcfmt_q),
        .aniso_taps_i     (5'd1),
        .blk_addr_i       (tu_blk_q),
        .tx_i             (tu_tx_q),
        .ty_i             (tu_ty_q),
        .rsp_valid_o      (tu_rsp_v),
        .rsp_rgba_o       (tu_rsp_rgba),
        .rsp_is_fp16_o    (tu_rsp_f16),
        .fill_req_valid_o (tu_freq_v),
        .fill_req_ready_i (tu_fready),
        .fill_addr_o      (tu_faddr),
        .fill_rsp_valid_i (tuf_frsp_v_q),
        .fill_rsp_data_i  (tu_frsp_d),
        .perf_hits_o      (),
        .perf_misses_o    ()
      );
    end else begin : g_tu_ext
      assign tu_req_rdy  = TexUnitEn ? tu_req_ready_i      : 1'b0;
      assign tu_rsp_v    = TexUnitEn ? tu_rsp_valid_i      : 1'b0;
      assign tu_rsp_rgba = TexUnitEn ? tu_rsp_rgba_i       : '0;
      assign tu_rsp_f16  = TexUnitEn ? tu_rsp_is_fp16_i    : 1'b0;
      assign tu_freq_v   = TexUnitEn ? tu_fill_req_valid_i : 1'b0;
      assign tu_faddr    = TexUnitEn ? tu_fill_addr_i      : '0;
    end

    // CS-4 client bundle outputs — the request side is the wave engine's
    // registered request (held 0 unless the fast path is armed), the fill
    // side is the W_TUF* 128-bit line service.  Driven for every config;
    // the parent only consumes them when this core is ExtTexUnit.
    assign tu_inval_o          = tu_inval_w;
    assign tu_req_valid_o      = tu_req_v_q;
    assign tu_lane_mask_o      = tu_qmask_q;
    assign tu_is_bc_o          = tu_isbc_q;
    assign tu_bc_fmt_o         = tu_bcfmt_q;
    assign tu_aniso_taps_o     = 5'd1;
    assign tu_blk_addr_o       = tu_blk_q;
    assign tu_tx_o             = tu_tx_q;
    assign tu_ty_o             = tu_ty_q;
    assign tu_fill_req_ready_o = tu_fready;
    assign tu_fill_rsp_valid_o = tuf_frsp_v_q;
    assign tu_fill_rsp_data_o  = tu_frsp_d;

    // fill_rsp_valid_i: one-cycle pulse the cycle after the second 128-bit
    // fill beat is captured (tex_unit sits in TX_FILL_WAIT until then)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) tuf_frsp_v_q <= 1'b0;
      else         tuf_frsp_v_q <= (st_q == W_TUF1) && mem_rvalid_i && (tuf_cnt_q == 1'b1);
    end

    wire [3:0][2:0] txa_s_w = {f_swz(tx_swz_eff, 2'd3), f_swz(tx_swz_eff, 2'd2),
                               f_swz(tx_swz_eff, 2'd1), f_swz(tx_swz_eff, 2'd0)};
    logic [2:0] txa_s_q [4];
    wire [2:0]  txa_gs_w  = txa_s_q[va_q[2][ls_l_w][0][1:0]];
    function automatic logic [31:0] f_swz_f32(input logic [2:0] s, input logic [VEC-1:0][31:0] row);
      unique case (s)
        3'd1: return 32'h0;
        3'd2: return 32'h3F80_0000;
        3'd3: return row[0];
        3'd4: return row[1];
        3'd5: return row[2];
        default: return row[3];
      endcase
    endfunction
    function automatic logic [31:0] f_swz_u32(input logic [2:0] s, input logic [31:0] row [4], input logic [31:0] one_v);
      unique case (s)
        3'd1: return 32'h0;
        3'd2: return one_v;
        3'd3: return row[0];
        3'd4: return row[1];
        3'd5: return row[2];
        default: return row[3];
      endcase
    endfunction
    function automatic logic [31:0] f_swz_u16(input logic [2:0] s, input logic [15:0] row [4]);
      unique case (s)
        3'd1: return 32'h0;
        3'd2: return 32'd65535;
        3'd3: return {16'h0, row[0]};
        3'd4: return {16'h0, row[1]};
        3'd5: return {16'h0, row[2]};
        default: return {16'h0, row[3]};
      endcase
    endfunction
    logic [15:0] txr0_rrm_w [4];
    logic [31:0] border_word_w [4];
    logic [15:0] swizzled_w [4];
    wire  [8:0]  txr0_ifw_w = 9'd256 - {1'b0, tx_fw_q};
    for (genvar grc = 0; grc < 4; grc++) begin : g_txr0_rrm
      wire int_one = tx_bcol_q[2] || ((grc == 3) && tx_bcol_q[2:0] == 3'd3);
      assign border_word_w[grc] = tx_isint_q ? {31'b0, int_one} :
                                  f_bord32(tx_bcol_q[2:0], 3'(grc));
      wire [2:0] swz = txa_s_q[grc];
      logic [15:0] selected_channel;
      always_comb begin
        unique case (swz)
          3'd1: selected_channel = 16'h0;
          3'd2: selected_channel = 16'hFFFF;
          3'd3: selected_channel = txr0_rrm_w[0];
          3'd4: selected_channel = txr0_rrm_w[1];
          3'd5: selected_channel = txr0_rrm_w[2];
          default: selected_channel = txr0_rrm_w[3];
        endcase
      end
      assign swizzled_w[grc] = selected_channel;
      // 25-bit upper increment (low 15 bits of tx_acc_q do not carry into +16'h8000!)
      // + OR-overflow detect (Tree 5: |rnd[25:17] replaces 40-bit >= comparator!)
      wire [25:0] rnd0_w = {1'b0, tx_acc_q[grc][39:15]}  + 26'd1;
      wire [25:0] rnd1_w = {1'b0, tx_acc1_q[grc][39:15]} + 26'd1;
      wire [15:0] r0_w   = (|rnd0_w[25:17]) ? 16'hFFFF : rnd0_w[16:1];
      wire [15:0] r1_w   = (|rnd1_w[25:17]) ? 16'hFFFF : rnd1_w[16:1];
      wire [24:0] p0_w   = (txr0_ifw_w[8] ? {1'b0, r0_w, 8'h0} : 25'h0) +
                           f_mul16x8_sa(r0_w, txr0_ifw_w[7:0]);
      wire [24:0] blend_w = p0_w + f_mul16x8_sa(r1_w, tx_fw_q) + 25'd128;
      assign txr0_rrm_w[grc] = (tx_mt1_q != 5'h1F) ? blend_w[23:8] : r0_w;
    end

    wire [31:0] txe2_xv_w   = t1_q[ls_l_w][tx_se_c_q];
    wire [15:0] txe2_x16_w  = txe2_xv_w[31] ? 16'h0 : (txe2_xv_w > 32'd65535 ? 16'hFFFF : txe2_xv_w[15:0]);
    wire        txe2_last_w = (tx_se_c_q + 3'd1 == 3'(tx_nch_q));
    wire [7:0] txe2_u8v_w;
    wire txe_search_w, txe_byte_w, txe_raw_w;
    assign txe_search_w = tx_issr_q && tx_se_c_q < 3'd3 && tx_se_lo_q < tx_se_hi_q;
    assign txe_byte_w = tx_isint_q && tx_bpp_q == 5'd4 && tx_nch_q == 4'd4;
    assign txe_raw_w = tx_isint_q || (tx_isflt_q && !tx_isf16_q);
    // BGR swaps R and B only. Keep each destination byte static and
    // apply the channel enable to the source, including partial formats.
    wire [3:0] txe_valid_w, txe_store_w;
    wire [7:0] txe_value_w [4], txe_byte_data_w [4];
    for (genvar c = 0; c < 4; c++) begin : gen_txe_byte
      assign txe_valid_w[c] = 4'(c) < tx_nch_q;
      assign txe_value_w[c] = 3'(c) == tx_se_c_q ? txe2_u8v_w : tx_se_i_q[c];
      if (c == 0 || c == 2) begin : gen_swapped
        assign txe_store_w[c] = txd_bgr_w ? txe_valid_w[2-c] : txe_valid_w[c];
        assign txe_byte_data_w[c] = txd_bgr_w ? txe_value_w[2-c] : txe_value_w[c];
      end else begin : gen_direct
        assign txe_store_w[c] = txe_valid_w[c];
        assign txe_byte_data_w[c] = txe_value_w[c];
      end
    end
    wire copy_vec_w, copy_word_w;
    wire ls_aggregate_w, ls_matrix_load_w, ls_matrix_store_w, ls_descriptor_w;
    assign ls_aggregate_w = (opc_q == 16'd61 && f_isagg(rkind_q)) ||
                            (opc_q == 16'd62 && f_isagg(ot_kind_q));
    assign ls_matrix_load_w = opc_q == 16'd61 && rkind_q == APU_SH_TK_MAT;
    assign ls_matrix_store_w = opc_q == 16'd62 && ot_kind_q == APU_SH_TK_MAT;
    assign ls_descriptor_w = opc_q == 16'd61 && (rkind_q == APU_SH_TK_IMG ||
                             rkind_q == APU_SH_TK_SAMP || rkind_q == APU_SH_TK_SIMG);
    wire [15:0] aw_index_w;
    wire [9:0] next_index_id_w;
    assign next_index_id_w = ops_q[{1'b0, ck_q} + 5'd4][9:0];
    // The old unsigned wc_q - 4 underflows for malformed short words.
    // Retain its false result instead of treating them as a final index.
    wire last_index_w;
    assign last_index_w = !(|wc_q[15:5]) && wc_q[4:0] >= 5'd4 &&
                          ({1'b0, ck_q} + 5'd5 >= wc_q[4:0]);
    wire [13:0] ph_next_w;
    wire ph_last_w;
    assign ph_next_w = ph_row_q + 14'd1;
    assign ph_last_w = {ph_next_w, 2'b00} >= rlw_q;
    wire skip_image_lane_w, f8_last_lane_w;
    assign skip_image_lane_w = !act_w[ls_l_w] || (opc_q == 16'd99 && ls_suppressed_w);
    assign f8_last_lane_w = wave_base_w + {28'h0, f8l_q} + 32'd1 >= tot_q || f8l_q[2:0] == 3'(LAN - 1) || f8l_q[3];
    wire array_underflow_w, bid_subtract_w;
    assign array_underflow_w = !(|ls_bsz_q[31:16]) && ls_bsz_q[15:0] < al_off_q;
    assign bid_subtract_w = (|bid_r_q[9:8]) || {bid_r_q[7:0], bid_q_q[10]} >= bid_d_q;
    wire copy_ptr_bad_w, copy_ptr_readonly_w, copy_ptr_common_w, copy_op_w;
    assign copy_op_w = opc_q == 16'd63;
    logic [31:0] push_grp_w [8];
    logic [31:0] push_sel_w;
    for (genvar gpg = 0; gpg < 8; gpg++) begin : g_push_mux
      always_comb begin
        unique case (ls_off_q[4:2])
          3'd0: push_grp_w[gpg] = push_q[gpg*8 + 0];
          3'd1: push_grp_w[gpg] = push_q[gpg*8 + 1];
          3'd2: push_grp_w[gpg] = push_q[gpg*8 + 2];
          3'd3: push_grp_w[gpg] = push_q[gpg*8 + 3];
          3'd4: push_grp_w[gpg] = push_q[gpg*8 + 4];
          3'd5: push_grp_w[gpg] = push_q[gpg*8 + 5];
          3'd6: push_grp_w[gpg] = push_q[gpg*8 + 6];
          default: push_grp_w[gpg] = push_q[gpg*8 + 7];
        endcase
      end
    end
    always_comb begin
      unique case (ls_off_q[7:5])
        3'd0: push_sel_w = push_grp_w[0];
        3'd1: push_sel_w = push_grp_w[1];
        3'd2: push_sel_w = push_grp_w[2];
        3'd3: push_sel_w = push_grp_w[3];
        3'd4: push_sel_w = push_grp_w[4];
        3'd5: push_sel_w = push_grp_w[5];
        3'd6: push_sel_w = push_grp_w[6];
        default: push_sel_w = push_grp_w[7];
      endcase
    end
    logic [31:0] ph_agg_word_w [4];
    for (genvar gpc = 0; gpc < 4; gpc++) begin : g_ph_agg_mux
      always_comb begin
        unique case (ph_row_q[1:0])
          2'd0: ph_agg_word_w[gpc] = const_data_i[(0  + gpc)*32 +: 32];
          2'd1: ph_agg_word_w[gpc] = const_data_i[(4  + gpc)*32 +: 32];
          2'd2: ph_agg_word_w[gpc] = const_data_i[(8  + gpc)*32 +: 32];
          default: ph_agg_word_w[gpc] = const_data_i[(12 + gpc)*32 +: 32];
        endcase
      end
    end
    function automatic logic [3:0] f_opid_grp(input logic [15:0] o);
      unique case (o)
        16'd62, 16'd63, 16'd99, 16'd250, 16'd251: return 4'd0;
        16'd88, 16'd95:                           return 4'd1;
        16'd89, 16'd90, 16'd93, 16'd94, 16'd96, 16'd97: return 4'd2;
        16'd87, 16'd91, 16'd92:                   return 4'd3;
        16'd342:                                  return 4'd4;
        16'd334, 16'd335, 16'd336, 16'd337, 16'd338, 16'd339, 16'd340,
        16'd341, 16'd343, 16'd344, 16'd345, 16'd346, 16'd347, 16'd348,
        16'd365, 16'd366, 16'd4431:               return 4'd5;
        16'd12,
        16'd349, 16'd350, 16'd351, 16'd352, 16'd353, 16'd354, 16'd355, 16'd356,
        16'd357, 16'd358, 16'd359, 16'd360, 16'd361, 16'd362, 16'd363, 16'd364: return 4'd6;
        16'd228:                                  return 4'd7;
        16'd230:                                  return 4'd8;
        16'd227, 16'd229, 16'd231, 16'd232, 16'd233, 16'd234, 16'd235,
        16'd236, 16'd237, 16'd238, 16'd239, 16'd240, 16'd241, 16'd242: return 4'd9;
        default:                                  return 4'd10;
      endcase
    endfunction
    function automatic logic [3:0] f_opid_grp_idx(input logic [3:0] g, input logic [2:0] k);
      unique case (g)
        4'd0: return {1'b0, k};
        4'd1: return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd3 : 4'd5;
        4'd2: return (k < 3'd3) ? ({1'b0, k} + 4'd2) : ({1'b0, k} + 4'd3);
        4'd3: return (k < 3'd2) ? ({1'b0, k} + 4'd2) : ({1'b0, k} + 4'd3);
        4'd4: return 4'd4;
        4'd5: return {1'b0, k} + 4'd3;
        4'd6: return {1'b0, k} + 4'd4;
        4'd7: return (k == 3'd0) ? 4'd0 : 4'd3;
        4'd8: return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd6 : 4'd7;
        4'd9: return (k == 3'd0) ? 4'd2 : (k == 3'd1) ? 4'd5 : 4'd6;
        default: return {1'b0, k} + 4'd2;
      endcase
    endfunction
    function automatic logic [9:0] f_opid_by_idx(input logic [3:0] idx, input logic [31:0] oq [OPB]);
      unique case (idx)
        4'd0:  return oq[0][9:0];  4'd1:  return oq[1][9:0];  4'd2:  return oq[2][9:0];  4'd3:  return oq[3][9:0];
        4'd4:  return oq[4][9:0];  4'd5:  return oq[5][9:0];  4'd6:  return oq[6][9:0];  4'd7:  return oq[7][9:0];
        4'd8:  return oq[8][9:0];  4'd9:  return oq[9][9:0];  4'd10: return oq[10][9:0]; default: return oq[11][9:0];
      endcase
    endfunction
    function automatic logic f_is_a64_op(input logic [15:0] o, input logic v64, input logic c64);
      unique case (o)
        16'd126, 16'd127, 16'd128, 16'd130, 16'd132,
        16'd194, 16'd195, 16'd196, 16'd197, 16'd198, 16'd199, 16'd200:
          return v64;
        16'd170, 16'd171, 16'd172, 16'd173, 16'd174,
        16'd175, 16'd176, 16'd177, 16'd178, 16'd179:
          return c64;
        default:
          return 1'b0;
      endcase
    endfunction
    function automatic logic f_vec4_sign(input logic [VEC-1:0][31:0] row, input logic [1:0] idx);
      unique case (idx)
        2'd0: return row[0][31];
        2'd1: return row[1][31];
        2'd2: return row[2][31];
        default: return row[3][31];
      endcase
    endfunction
    function automatic logic [31:0] f_div_abs(input logic [VEC-1:0][31:0] row, input logic [1:0] idx, input logic sg);
      unique case (idx)
        2'd0: return (sg && row[0][31]) ? (~row[0] + 32'd1) : row[0];
        2'd1: return (sg && row[1][31]) ? (~row[1] + 32'd1) : row[1];
        2'd2: return (sg && row[2][31]) ? (~row[2] + 32'd1) : row[2];
        default: return (sg && row[3][31]) ? (~row[3] + 32'd1) : row[3];
      endcase
    endfunction
    function automatic logic [31:0] f_rf128_sel(input logic [127:0] row, input logic [1:0] idx);
      unique case (idx)
        2'd0: return row[31:0];
        2'd1: return row[63:32];
        2'd2: return row[95:64];
        default: return row[127:96];
      endcase
    endfunction
    logic [31:0] mv_cgrp_w [4];
    logic [31:0] mv_csel_w;
    for (genvar gmg = 0; gmg < 4; gmg++) begin : g_mv_cmux
      always_comb begin
        unique case (mv_ci_q[1:0])
          2'd0: mv_cgrp_w[gmg] = mv_cst_q[(gmg*4 + 0)*32 +: 32];
          2'd1: mv_cgrp_w[gmg] = mv_cst_q[(gmg*4 + 1)*32 +: 32];
          2'd2: mv_cgrp_w[gmg] = mv_cst_q[(gmg*4 + 2)*32 +: 32];
          default: mv_cgrp_w[gmg] = mv_cst_q[(gmg*4 + 3)*32 +: 32];
        endcase
      end
    end
    always_comb begin
      unique case (mv_ci_q[3:2])
        2'd0: mv_csel_w = mv_cgrp_w[0];
        2'd1: mv_csel_w = mv_cgrp_w[1];
        2'd2: mv_csel_w = mv_cgrp_w[2];
        default: mv_csel_w = mv_cgrp_w[3];
      endcase
    end
    logic ph_is_cst_q, ph_cst_agg_q;
    logic [3:0] ph_c_lt_aux_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mv_cword_q    <= '0;
        ph_is_cst_q   <= 1'b0;
        ph_cst_agg_q  <= 1'b0;
        ph_c_lt_aux_q <= '0;
      end else begin
        mv_cword_q <= (|mv_ci_q[15:4]) ? 32'h0 : mv_csel_w;
        if (st_q == W_PH2) begin
          ph_is_cst_q  <= (rm_tag == APU_SH_RT_CONST);
          ph_cst_agg_q <= f_isagg(rkind_q);
          for (int c = 0; c < 4; c++)
            ph_c_lt_aux_q[c] <= (c != 0) && (4'(c) < rm_aux);
        end
      end
    end
    logic fn_csp_ovf_q, sc0_more_waves_q, txb_bad_hi_q, bid_run_q, bid_step_q;
    logic [2:0] fcv_mode_q, vk_next3_q;
    logic [3:0] opid_grp_q;
    logic [LAN-1:0] wb0_nz_q;
    logic [31:0] mv_cword_q;
    logic [15:0] txe_f16_q [4];
    logic [9:0]  opid0_q, next_opid_q;
    wire [31:0] lb_word_w  = lb_addr[2]   ? lb_d_q[63:32]      : lb_d_q[31:0];
    wire [31:0] mem_word_w = ls_addr_q[2] ? mem_rdata_i[63:32] : mem_rdata_i[31:0];
    logic [31:0] lb_res_w, mem_res_w;
    always_comb begin
      unique casez ({ls_iof, ls_ioi, ls_narrow})
        3'b1??: lb_res_w = {16'h0, f_f32_f16(lb_word_w)};
        3'b01?: lb_res_w = f_nx(lb_d_q, {lb_addr[2], 2'b00}, ls_esz, rsign_q);
        3'b001: lb_res_w = f_nx(lb_d_q, lb_addr[2:0], ls_esz, ls_sext);
        default: lb_res_w = lb_word_w;
      endcase
    end
    always_comb begin
      unique casez ({mem_err_i, ls_iof, ls_ioi, ls_narrow})
        4'b1???: mem_res_w = 32'h0;
        4'b01??: mem_res_w = {16'h0, f_f32_f16(mem_word_w)};
        4'b001?: mem_res_w = f_nx(mem_rdata_i, {ls_addr_q[2], 2'b00}, ls_esz, rsign_q);
        4'b0001: mem_res_w = f_nx(mem_rdata_i, ls_addr_q[2:0], ls_esz, ls_sext);
        default: mem_res_w = mem_word_w;
      endcase
    end
    wire ls_load_plain_w = !ls_store_q && !ls_atom_q;
    wire ls_comp_pair_more_w;
    if ($bits(ls_comp_q) > 5) begin : g_lscp_wide
      assign ls_comp_pair_more_w = !(|ls_comp_q[$bits(ls_comp_q)-1:5]) &&
                                   ({1'b0, ls_comp_q[4:0]} + 6'd2 < {1'b0, ls_mw});
    end else begin : g_lscp_narrow
      assign ls_comp_pair_more_w = (6'(ls_comp_q) + 6'd2 < {1'b0, ls_mw});
    end
    wire [3:0] ls_wc_oh_w = {!ls_wc[2] && ls_wc[1:0] == 2'd3,
                             !ls_wc[2] && ls_wc[1:0] == 2'd2,
                             !ls_wc[2] && ls_wc[1:0] == 2'd1,
                             !ls_wc[2] && ls_wc[1:0] == 2'd0};
    wire [LAN-1:0][VEC-1:0] ls_lane_wc_oh_w;
    for (genvar glw = 0; glw < LAN; glw++) begin : g_lwc_oh
      for (genvar gcw = 0; gcw < VEC; gcw++) begin : g_c
        assign ls_lane_wc_oh_w[glw][gcw] = (ls_lane_q[2:0] == 3'(glw)) && ls_wc_oh_w[gcw];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        fn_csp_ovf_q     <= 1'b0;
        sc0_more_waves_q <= 1'b0;
        txb_bad_hi_q     <= 1'b0;
        fcv_mode_q       <= '0;
        vk_next3_q       <= '0;
        opid_grp_q       <= '0;
        wb0_nz_q         <= '0;
        mv_cword_q       <= '0;
        opid0_q          <= '0;
        next_opid_q      <= '0;
        for (int c = 0; c < 4; c++) txe_f16_q[c] <= '0;
      end else begin
        opid_grp_q <= f_opid_grp(opc_q);
        vk_next3_q <= vk_q[2:0] + 3'd1;
        if (st_q == W_FN0) fn_csp_ovf_q <= (csp_q[wave_q] >= 5'(CLD));
        if (st_q == W_IW0) sc0_more_waves_q <= ((8'(wave_q) + 8'd1) < nwaves_q);
        if (st_q == W_TXM) txb_bad_hi_q <= (tx_ly_q >= tx_rec_q[143:128]) ||
                                           (|tx_iu_q[31:16]) || (|tx_iv_q[31:16]);
        if (st_q == W_FCV0D) begin
          fcv_mode_q <= (opc_q == 16'd116) ? 3'd0
                      : (rsz_q == 16'd8 && (ot_sz_q == 16'd4 || ot_sz_q == 16'd2)) ? 3'd1
                      : (rsz_q == 16'd4 && ot_sz_q == 16'd8) ? 3'd2
                      : (rsz_q == 16'd2 && ot_sz_q == 16'd8) ? 3'd3
                      : (fcv_dst_h_w && !fcv_src_h_w) ? 3'd4 : 3'd5;
        end
        if (st_q == W_XCNT) begin
          for (int l = 0; l < LAN; l++) wb0_nz_q[l] <= (wb_q[l][0] != 32'h0);
        end
        if (st_q == W_TXB && opc_q == 16'd99) begin
          for (int c = 0; c < 4; c++) txe_f16_q[c] <= f_f32_f16(va_q[2][ls_lane_q[2:0]][c]);
        end
        if (st_q == W_TY0A) opid0_q <= f_opid_by_idx(f_opid_grp_idx(opid_grp_q, 3'd0), ops_q);
        if (st_q == W_CV0 || st_q == W_RV0) next_opid_q <= f_opid_by_idx(f_opid_grp_idx(opid_grp_q, vk_next3_q), ops_q);
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        for (int c = 0; c < 4; c++) txa_s_q[c] <= '0;
      end else if (!wait_expired_q && st_q == W_TX4) begin
        for (int c = 0; c < 4; c++) txa_s_q[c] <= txa_s_w[c];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mv_w_q <= '0;
      end else if (!wait_expired_q && st_q == W_MV1) begin
        for (int l = 0; l < LAN; l++)
          mv_w_q[l] <= mv_sc_q ? mv_cword_q : f_rf128_sel(rf_rdata[l*128 +: 128], mv_sp_q[1:0]);
      end
    end
    wire ls0_bid_branch_w = (st_q == W_LS0) && !ls_vec_w && act_w[ls_lane_q[2:0]] &&
                            !(ls_atom_q && ls_suppressed_w) && !ls_skip_store_w &&
                            (ls_tg_w[31:28] != APU_SH_VF_DROP) && !ls_record_w &&
                            !ls_vs_index_w && ls_input_w;
    wire ls0_bid_need_w = !bi_p2_w && !bid_rdy_q &&
                          (ls_tg_w[11:4] == 8'(APU_SH_BI_GID) || ls_tg_w[11:4] == 8'(APU_SH_BI_LID));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        bid_q_q <= '0; bid_r_q <= '0; bid_d_q <= '0; bid_i_q <= '0;
        bid_ph_q <= 1'b0; bid_lix_q <= '0; bid_liy_q <= '0; bid_liz_q <= '0;
        bid_rdy_q <= 1'b0; bid_run_q <= 1'b0; bid_step_q <= 1'b0;
      end else if (wait_expired_q) begin
        bid_run_q <= 1'b0; bid_step_q <= 1'b0;
      end else if (bid_step_q) begin
        bid_r_q    <= bid_subtract_w ? ({bid_r_q[9:0], bid_q_q[10]} - {2'b0, bid_d_q})
                                     : {bid_r_q[9:0], bid_q_q[10]};
        bid_q_q    <= {bid_q_q[9:0], bid_subtract_w};
        bid_i_q    <= bid_i_q + 4'd1;
        bid_step_q <= (bid_i_q != 4'd10);
      end else if (bid_run_q) begin
        if (!bid_ph_q) begin
          bid_lix_q <= bid_r_q;
          if (ly_q == 9'd0) begin
            bid_liy_q <= '0; bid_liz_q <= '0; bid_rdy_q <= 1'b1; bid_run_q <= 1'b0;
          end else begin
            bid_ph_q <= 1'b1; bid_r_q <= '0; bid_d_q <= ly_q; bid_i_q <= 4'd0; bid_step_q <= 1'b1;
          end
        end else begin
          bid_liy_q <= bid_r_q;
          bid_liz_q <= bid_q_q;
          bid_rdy_q <= 1'b1;
          bid_run_q <= 1'b0;
        end
      end else if (ls0_bid_branch_w) begin
        if (ls0_bid_need_w) begin
          if (lx_q == 9'd0) begin
            bid_lix_q <= '0; bid_liy_q <= '0; bid_liz_q <= '0; bid_rdy_q <= 1'b1;
          end else begin
            bid_q_q <= bi_inv_cur_w[10:0];
            bid_r_q <= '0;
            bid_d_q <= lx_q;
            bid_i_q <= 4'd0;
            bid_ph_q <= 1'b0;
            bid_run_q <= 1'b1;
            bid_step_q <= 1'b1;
          end
        end else begin
          bid_rdy_q <= 1'b0;
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        ridx_q <= '0; raux_q <= '0; res_slot_q <= '0; res_id_q <= '0;
      end else if (!wait_expired_q) begin
        if ((ops_shadow_w) && (nva_l != 3'd0)) begin
          res_id_q   <= res_id_l;
          res_slot_q <= res_slot_l;
          ridx_q     <= ridx_l;
          raux_q     <= raux_l;
        end else unique case (st_q)
          W_F1: if (!rc_f1_fault && rc_hit_w && (rc_row.nva != 3'd0)) begin
            res_id_q   <= rc_l_oid;
            res_slot_q <= rc_l_slot;
            ridx_q     <= rc_l_oidx;
            raux_q     <= rc_l_oaux;
          end
          W_RMI: if (vk_q < {3'b0, nva_q}) begin
            res_id_q   <= opid0_q;
            res_slot_q <= vk_q[2:0];
          end
          W_RMC: begin
            ridx_q <= rm_idx[RI-1:0];
            raux_q <= rm_aux;
          end
          W_CV1, W_RV1: if ((vk_q + 6'd1) < {3'b0, nva_q}) begin
            res_id_q   <= next_opid_q;
            res_slot_q <= vk_q[2:0] + 3'd1;
          end
          W_EX: if (xsub_q == 6'd0 && (opc_q == 16'd65 || opc_q == 16'd66) && (wc_q > 16'd4)) begin
            res_id_q <= ops_q[3][9:0];
          end
          W_CHT1: if ((ty_kind == 4'd7 || ty_kind == 4'd8) && ck_q == 4'd0 && !cder_q &&
                      (ctag_q[3:0] == APU_SH_SC_UNIFORM ||
                       ctag_q[3:0] == APU_SH_SC_UNIFORMCONST ||
                       ctag_q[3:0] == APU_SH_SC_SBUF) && !last_index_w) begin
            res_id_q <= next_index_id_w;
          end
          W_CHM1, W_CHX2: if (!last_index_w) begin
            res_id_q <= next_index_id_w;
          end
          W_AK0: res_id_q <= ops_q[ak_k_q[4:0] + 5'd2][9:0];
          W_FN2: res_id_q <= ops_q[5'd3 + fpk_q][9:0];
          W_FR0: res_id_q <= ops_q[0][9:0];
          default: ;
        endcase
      end
    end
    assign copy_ptr_readonly_w = type_data_i[14:11] == APU_SH_SC_UNIFORM ||
                                 type_data_i[14:11] == APU_SH_SC_PUSHCONST;
    assign copy_ptr_common_w = type_data_i[14:11] == APU_SH_SC_FUNCTION ||
                               type_data_i[14:11] == APU_SH_SC_PRIVATE ||
                               type_data_i[14:11] == APU_SH_SC_WORKGROUP ||
                               type_data_i[14:11] == APU_SH_SC_SBUF;
    assign copy_ptr_bad_w = ty_kind != APU_SH_TK_PTR ||
                            !(copy_ptr_common_w || (vk_q == 1 && copy_ptr_readonly_w)) ||
                            (vk_q == 1 && ty_elem != ot_elem_q);
    assign aw_index_w = ops_q[aw_k_q[4:0]][15:0];
    logic [15:0] aw_column_w;
    always_comb begin
      unique case (ty_comps)
        3'd2: aw_column_w = aw_index_w << 1;
        3'd3: aw_column_w = (aw_index_w << 1) + aw_index_w;
        3'd4: aw_column_w = aw_index_w << 2;
        default: aw_column_w = aw_index_w;
      endcase
    end
    assign copy_vec_w = vk_q == 2 && ty_kind == APU_SH_TK_VEC &&
                        ty_comps >= 1 && ty_comps <= 4;
    assign copy_word_w = (ty_kind == APU_SH_TK_INT || ty_kind == APU_SH_TK_FLOAT) &&
                         ty_size == 16'd4;
    logic txa_mip1_q;
    // pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_TXA1B |-> txa_mip1_q == (tx_gm_q[tx_gi_q[2:0]] == 5'd1));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        wait_expired_q == (wait_q > 16'(WaitBound)));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_LSBI |-> ls_inv_q == bi_inv_cur_w);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_TX2 |-> tx_samp_q == f_tx_smp(opc_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        (st_q == W_TXA || st_q == W_TXR0) |->
          (txa_s_q[0] == txa_s_w[0] && txa_s_q[1] == txa_s_w[1] &&
           txa_s_q[2] == txa_s_w[2] && txa_s_q[3] == txa_s_w[3]));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_DS0B |->
          (ds0_set_base_q == desc_i.set_base[dsc_set_q[2:0]] &&
           ds0_dir_empty_q == (desc_i.dir_cnt[dsc_set_q[2:0]] == 16'h0) &&
           ds0_oob_q == (dsc_idx_q >= ds0_rc_w[40:25])));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_FN1 |-> fn_csp_ovf_q == (csp_q[wave_q] >= 5'(CLD)));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_SC0 |-> sc0_more_waves_q == ((8'(wave_q) + 8'd1) < nwaves_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_LSBI |-> (ls_gid_x_q == bi_gbase_x_q + ls_lix_q &&
                            ls_gid_y_q == bi_gbase_y_q + ls_liy_q &&
                            ls_gid_z_q == bi_gbase_z_q + ls_liz_q &&
                            ls_vidx_q  == vbase_q + ls_inv_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        st_q == W_PH3 |-> (ph_is_cst_q == (phtag_q == APU_SH_RT_CONST) &&
                           ph_cst_agg_q == f_isagg(rkind_q)));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        bid_run_q == (st_q == W_BIDIV));
    always @(posedge clk_i) begin
      if (rst_ni) begin
        if (st_q == W_RMI && vk_q < {3'b0, nva_q})
          assert (opid0_q == f_opid10(opc_q, vk_q, ops_q));
        if ((st_q == W_CV1 || st_q == W_RV1) && (vk_q + 6'd1) < {3'b0, nva_q})
          assert (next_opid_q == f_opid10(opc_q, vk_q + 6'd1, ops_q));
      end
    end
    // pragma translate_on
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) txa_mip1_q <= 1'b0;
      else if (in_txa1a_w) txa_mip1_q <= tx_gm_q[tx_gi_q[2:0]] == 5'd1;
    end
    wire [7:0]  txe2_mid_w  = 8'((9'(tx_se_lo_q) + 9'(tx_se_hi_q) + 9'd1) >> 1);
    wire        txe2_sr_up  = (tx_se_lo_q < 8'd255) &&
                              ({1'b0, g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[tx_se_lo_q + 8'd1]} - {1'b0, txe2_x16_w} <=
                               {1'b0, txe2_x16_w} - {1'b0, g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[tx_se_lo_q]});
    assign txe2_u8v_w = (tx_issr_q && tx_se_c_q < 3)
                              ? (txe2_sr_up ? (tx_se_lo_q + 8'd1) : tx_se_lo_q)
                              : (txe2_xv_w[31] ? 8'h0 : (txe2_xv_w > 32'd255 ? 8'hFF : txe2_xv_w[7:0]));
    wire signed [11:0] txq0_cap_w = {2'b0, (tx_lvl_q - 5'd1), 4'b0};
    wire signed [11:0] txq0_lec_w = ($signed({3'b0, tx_lode_q}) > txq0_cap_w) ? txq0_cap_w : $signed({3'b0, tx_lode_q});

    // Low-FO4 3-level binary popcount tree for vrob_cnt_w (eliminates 8-stage serial chain!)
    wire [LAN-1:0] vrob_bits_w;
    for (genvar l = 0; l < LAN; l++) begin : g_vrob_b
      assign vrob_bits_w[l] = act_w[l] && ((ls_offv_q[l] >> 2) >= SCW || ls_offv_q[l] >= {16'h0, escratch_q});
    end
    // The tree is fixed eight-wide; zero-extend so four-lane builds tie off
    // the unused upper pairs instead of indexing past the vector.
    wire [7:0] vrob_bits8_w = 8'(vrob_bits_w);
    wire [1:0] vr_p0 = {1'b0, vrob_bits8_w[0]} + {1'b0, vrob_bits8_w[1]};
    wire [1:0] vr_p1 = {1'b0, vrob_bits8_w[2]} + {1'b0, vrob_bits8_w[3]};
    wire [1:0] vr_p2 = {1'b0, vrob_bits8_w[4]} + {1'b0, vrob_bits8_w[5]};
    wire [1:0] vr_p3 = {1'b0, vrob_bits8_w[6]} + {1'b0, vrob_bits8_w[7]};
    wire [3:0] vrob_cnt_w = ({2'b0, vr_p0} + {2'b0, vr_p1}) + ({2'b0, vr_p2} + {2'b0, vr_p3});

    // Low-FO4 matrix column offset: dmcol_q[1:0] * ot_comps_q[2:0] (0 Mul!)
    wire [3:0] dm_col_base_w = (ot_comps_q == 3'd2) ? {1'b0, dmcol_q[1:0], 1'b0}
                             : (ot_comps_q == 3'd3) ? ({1'b0, dmcol_q[1:0], 1'b0} + {2'b0, dmcol_q[1:0]})
                             : {dmcol_q[1:0], 2'b0};

    // SSBO atomic old-value selects.  at_oldw_w is the 32-bit view; a
    // same-address 64-bit forward still supplies one half (picked by the
    // access's word lane), and a 32-bit forward never matches a 64-bit
    // block tag.  at_old64_w is the 64-bit view; a 32-bit forward that
    // landed inside the 8-byte window splices its word against the live
    // memory read.
    wire [31:0] at_oldw_w =
        (at_fwd_v_q && !at_fwd_64_q && at_fwd_a_q == ls_addr_q[63:2])
            ? at_fwd_d_q[31:0]
        : (at_fwd_v_q && at_fwd_64_q && at_fwd_a_q[61:1] == ls_addr_q[63:3])
            ? (ls_addr_q[2] ? at_fwd_d_q[63:32] : at_fwd_d_q[31:0])
        : mem_rdata_i[32'(ls_addr_q[2]) * 32 +: 32];
    wire [63:0] at_old64_w =
        (at_fwd_v_q && at_fwd_64_q && at_fwd_a_q[61:1] == ls_addr_q[63:3])
            ? at_fwd_d_q
        : (at_fwd_v_q && !at_fwd_64_q && at_fwd_a_q[61:1] == ls_addr_q[63:3])
            ? (at_fwd_a_q[0] ? {at_fwd_d_q[31:0], mem_rdata_i[31:0]}
                             : {mem_rdata_i[63:32], at_fwd_d_q[31:0]})
        : mem_rdata_i;

    // =========================================================================
    // main FSM
    // =========================================================================
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        la_co_q <= '0;
        // pragma translate_off
        la_blk_full_q <= '0; la_blk_same_q <= '0;
        la_blk_wave_q <= '0; la_blk_pc_q <= '0;
        la_blk_swn_q <= '0; la_blk_sov_q <= '0;
        // pragma translate_on
        la_execw_q <= '0; la_fw_q <= '0;
        st_q <= W_IDLE; ret_q <= W_EX; cf_run_q <= 1'b0;
        drain_rsp_q <= 1'b0;
        slot_q <= '0; gx_q <= '0; gy_q <= '0; gz_q <= '0; wid_q <= '0;
        nwgx_q <= '0;
        gfx_q <= APU_SH_GFX_NONE; gcnt_q <= '0; quads_left_q <= '0;
        ordered_bad_q <= 1'b0; pixel_ordered_q <= 1'b0; interlock_held_q <= 1'b0;
        in_base_q <= '0; out_base_q <= '0;
        vbase_q <= '0; inst_q <= '0;
        view_idx_q <= '0; draw_idx_q <= '0;
        base_vtx_q <= '0; base_inst_q <= '0;
        frontf_q <= 1'b0; dla_q <= '0; dlb_q <= '0; dva_q <= '0;
        push_n_q <= '0;
        dc_v_q <= '0; dc_vic_q <= '0;
        rc_v_q <= '0; rc_vic_q <= '0; dr_i_q <= '0;
        dsc_set_q <= '0; dsc_bd_q <= '0; dsc_idx_q <= '0;
        dsc_row_q <= '0; dsc_addr_q <= '0; dsc_rec_q <= '0;
        pdsc_n_q  <= '0;
        for (int i = 0; i < APU_PUSHDESC_N; i++) pdsc_q[i] <= '0;
        dsc_err_q <= '0; dret_q <= W_IDLE;
        tx_rec_q <= '0; tx_smp_q <= '0; tx_smpok_q <= '0;
        tx_full_q <= '0; tx_mcur_q <= '0; tx_lvl_q <= '0;
        tx_mt_q <= '0; tx_mt1_q <= '0; tx_macc_q <= '0;
        tx_pit_q <= '0; tx_wm_q <= '0; tx_hm_q <= '0;
        tx_laysz_q <= '0; tx_mof0_q <= '0; tx_mof1_q <= '0;
        tx_pit0_q <= '0; tx_pit1_q <= '0;
        tx_w0_q <= '0; tx_h0_q <= '0; tx_w1_q <= '0; tx_h1_q <= '0;
        tx_iu_q <= '0; tx_iv_q <= '0; tx_ly_q <= '0; tx_ld_q <= '0;
        tx_fw_q <= '0;
        for (int i = 0; i < 2; i++) begin
          tx_su_q[i] <= '0; tx_sv_q[i] <= '0; tx_td_q[i] <= '0;
        end
        tx_gn_q <= '0; tx_gi_q <= '0; tx_gi2_q <= '0;
        for (int i = 0; i < 8; i++) begin
          tx_gu_q[i] <= '0; tx_gv_q[i] <= '0; tx_gm_q[i] <= '0;
          tx_gw_q[i] <= '0; tx_gb_q[i] <= '0;
        end
        for (int i = 0; i < 4; i++) begin
          tx_acc_q[i] <= '0; tx_acc1_q[i] <= '0; tx_ch_q[i] <= '0;
          tx_fc_q[i] <= '0;
          tx_se_i_q[i] <= '0; tx_se_l_q[i] <= '0;
        end
        tx_lode_q <= '0; tx_lin_q <= '0;
        for (int c = 0; c < VEC; c++) txfa_q[c] <= '0;
        tx_1lane_q <= '0;
        tx_ta_q <= '0; tx_bpp_q <= '0; tx_tw_q <= '0;
        tx_brd_q <= '0; tx_bcol_q <= '0; tx_bad_q <= '0;
        tx_stb_q <= '0; tx_se_c_q <= '0;
        tx_se_lo_q <= '0; tx_se_hi_q <= '0;
        txc_v_q <= '0; txc_tag_q <= '0; txc_vic_q <= '0;
        txc_fi_q <= '0; txc_ln_q <= '0; txc_addr_q <= '0;
        tx_wbe_q <= '0;
        // CS-4 tex_unit request/fill registers
        tu_req_v_q <= 1'b0; tu_isbc_q <= 1'b0; tu_bcfmt_q <= '0;
        tx_base0_q <= '0; tx_base1_q <= '0; tx_end_mbpp_q <= '0;
        ls_ro32_q <= '0; ls_lstr_q <= '0; aw_idx_q <= '0; aw_lw_q <= '0; aw_prod_q <= '0; aw_phi_q <= '0;
        at_b64_q <= '0; at_c64_q <= '0; tx_wdat_q <= '0;
        ls_inv_q <= '0; ls_ge_q <= '0; ls_gt_q <= '0; ls_helper_q <= '0;
        ls_bi_id_q <= '0; ls_lix_q <= '0; ls_liy_q <= '0; ls_liz_q <= '0;
        sgr_l_q <= '0;
        for (int c = 0; c < VEC; c++) sgr_acc_q[c] <= '0;
        for (int i = 0; i < LAN; i++) begin
          chx_prod_q[i] <= '0;
          for (int c = 0; c < VEC; c++) sgr_pref_q[i][c] <= '0;
        end
        for (int i = 0; i < 4; i++) begin
          tu_prod_q[i] <= '0; tu_ubase_q[i] <= '0;
          tu_blk_q[i] <= '0; tu_tx_q[i] <= '0; tu_ty_q[i] <= '0;
        end
        tu_qmask_q <= '0; tu_qf16_q <= 1'b0; tu_qv_q <= '0;
        for (int i = 0; i < 4; i++) tu_qres_q[i] <= '0;
        tuf_addr_q <= '0; tuf_cnt_q <= 1'b0; tuf_frsp_v_q <= 1'b0;
        tuf_data_q[0] <= '0; tuf_data_q[1] <= '0;
        tx_samp_q <= '0; tx_isflt_q <= '0; tx_isint_q <= '0;
        tx_issr_q <= '0; tx_isf16_q <= '0; tx_nch_q <= '0;
        for (int i = 0; i < 64; i++) push_q[i] <= '0;
        eoff_q <= '0; escratch_q <= '0; eslab_q <= '0;
        lx_q <= '0; ly_q <= '0; lz_q <= '0; ninit_q <= '0;
        wgx_q <= '0; wgy_q <= '0; wgz_q <= '0;
        wbx_q <= '0; wby_q <= '0; wbz_q <= '0;
        wave_q <= '0; nwaves_q <= '0; tot_q <= '0; pa_ld_q <= '0; phv_id_q <= '0;
        ld1_cst_v_q <= 1'b0; ld1_cst_oid_q <= '0;
        bf_go_q <= '0; fcv_go_q <= '0; dot_go_q <= '0; ialu_go_q <= '0;
        for (int c = 0; c < 4; c++) begin
          for (int k = 0; k < 8; k++) tu_pp_q[c][k] <= '0;
          tu_pn0_q[c] <= '0; tu_pn1_q[c] <= '0; tu_pn2_q[c] <= '0; tu_pn3_q[c] <= '0;
          tu_plo_q[c] <= '0; tu_phi_q[c] <= '0;
        end
        for (int l = 0; l < LAN; l++) begin
          for (int k = 0; k < 8; k++) chx_p_q[l][k] <= '0;
          chx_n0_q[l] <= '0; chx_n1_q[l] <= '0; chx_n2_q[l] <= '0; chx_n3_q[l] <= '0;
          chx_lo_q[l] <= '0; chx_hi_q[l] <= '0;
        end
        pc_q    <= '{default: '0};
        cmask_q <= '{default: '0};
        clbl_q  <= '{default: '0};
        cfn_q   <= '{default: '0};
        wselm_q <= '{default: '0};
        cfk_q <= '{default: '{default: '0}};
        cfm_q <= '{default: '{default: '0}};
        cfc_q <= '{default: '{default: '0}};
        cfr_q <= '{default: '{default: '0}};
        cfp_q <= '{default: '{default: '0}};
        cfx_q <= '{default: '{default: '0}};
        wfin_q <= '0; wbar_q <= '0; wsel_q <= '0;
        wsw_q <= '0; nbar_q <= '0; nmem_q <= '0;
        opc_q <= '0; wc_q <= '0;
        rkind_q <= '0; rsign_q <= 1'b0; reky_q <= '0; oteky_q <= '0;
        rcomps_q <= '0; rcols_q <= '0; relem_q <= '0;
        ncomp_q <= '0; ot_comps_q <= '0; ot_kind_q <= '0;
        ot_cols_q <= '0;
        for (int i = 0; i < 4; i++) begin
          va_q[i] <= '0; vty_q[i] <= '0; otag_q[i] <= '0;
          oidx_q[i] <= '0; ocst_q[i] <= '0;
        end
        phr_q <= '0; pi_q <= '0; phhit_q <= '0; phm_q <= '0;
        phtag_q <= '0; phidx_q <= '0; phaux_q <= '0;
        ma_q <= '0; mb_q <= '0;
        mi_q <= '0; mk_q <= '0; mph_q <= '0;
        mrr_q <= '0; mrc_q <= '0; mkd_q <= '0;
        mac_q <= '0; macl_q <= '0; mbc_q <= '0; mbcl_q <= '0;
        mrd_q <= '0; mrds_q <= '0; mdst_q <= '0; mret_q <= W_EX;
        ccr_q <= '0; cmj_q <= '0; cmc_q <= '0; cmoff_q <= '0;
        moc_q <= '0; mocl_q <= '0;
        nva_q <= '0; vk_q <= '0;
        rc_vq <= 1'b0; fast_q <= 1'b0;
        for (int k = 0; k < 6; k++) begin
          oaux_q[k] <= '0; oid_q[k] <= '0;
        end
        vix_q <= '0; ccp_q <= '0;
        cty_q <= '0; poff_q <= '0; ctag_q <= '0; ck_q <= '0;
        cmstride_q <= '0; cty2_q <= '0;
        wb_q <= '0; wbm_q <= '0; wreg_q <= '0;
        a64_lane_q <= '0;
        xq_q <= '0; xop_q <= '0; jmode_q <= '0;
        sg_fold_q <= 1'b0; sg_lane_q <= '0; sg_src_q <= '0;
        xsub_q <= '0; xcall_q <= '0; xret_q <= '0; xret_st_q <= W_EX;
        ja_q <= '0; jb_q <= '0; jc_q <= '0; jdst_q <= '0;
        t0_q <= '0; t1_q <= '0; t2_q <= '0; tc_q <= '0; jdot_q <= '0;
        jrev_q <= '0;
        ls_lane_q <= '0; ls_comp_q <= '0; ls_off_q <= '0;
        ls_sc_q <= '0; ls_bi_q <= '0; ls_store_q <= '0;
        ls_bind_q <= '0; ls_bsz_q <= '0; ls_bok_q <= '0;
        ls_rec_q <= 1'b0; ls_vec_q <= 1'b0; ls_pair_q <= 1'b0;
        ls_addr_q <= '0;
        insns_q <= '0; robust_q <= '0;
        done_code_q <= '0; fl_pc_q <= '0; fl_wave_q <= '0;
        init_i_q <= '0; oty_id_q <= '0; cmb_q <= '0;
        al_ty_q <= '0; al_ty2_q <= '0;
        al_sz_q <= '0; al_off_q <= '0; al_st_q <= '0;
        for (int l = 0; l < LAN; l++) begin
          dv_d_q[l] <= '0; dv_q_q[l] <= '0; dv_r_q[l] <= '0;
          dv_as_q[l] <= '0; dv_bs_q[l] <= '0;
        end
        dv_i_q <= '0; dv_sg_q <= '0; dv_sr_q <= '0;
        dv_md_q <= '0; dv_sm_q <= '0; dv_init_q <= '0;
        fu_got_q <= '0; fu_dn_q <= '0;
        dq_got_q <= '0; dq_dn_q <= '0;
        cv_got_q <= '0; cv_dn_q <= '0;
        nc_got_q <= '0; nc_dn_q <= '0;
        fuact_q <= '0; dqact_q <= '0; cvact_q <= '0; ncact_q <= '0;
        ot_elem_q <= '0; al_ty_q <= '0;
        // G3a-i: call stack / dead lanes / FS tail / DM microprogram
        csp_q   <= '{default: '0};
        dead_q  <= '{default: '0};
        cfret_q <= '{default: '{default: '0}};
        cres_q  <= '{default: '{default: '0}};
        cresn_q <= '{default: '{default: '0}};
        cclbl_q <= '{default: '{default: '0}};
        cfln_q  <= '{default: '{default: '0}};
        cfdn_q  <= '{default: '{default: '0}};
        ccfn_q  <= '{default: '{default: '0}};
        ghelp_q <= '0; frow_q <= '0; fpk_q <= '0; fkr_q <= '0;
        fpr_q <= '0; fatag_q <= '0; faidx_q <= '0;
        resn_q <= '0; rsz_q <= '0;
        f8l_q <= '0; f8b_q <= '0; f8d_q <= '0; fslate_q <= 1'b0;
        at_old_q <= '0; at_new_q <= '0; at_op_q <= '0;
        at_fwd_v_q <= 1'b0; at_fwd_a_q <= '0; at_fwd_d_q <= '0;
        at_64_q <= 1'b0; at_old64_q <= '0; at_new64_q <= '0;
        at_fwd_64_q <= 1'b0;
        dmph_q <= '0; dmcol_q <= '0; dmp_q <= '0;
        for (int k = 0; k < 4; k++) begin
          dtm_q[k] <= '0; dres_q[k] <= '0;
        end
        for (int l = 0; l < LAN; l++) tx_smpk_q[l] <= '0;
        ls_ps_q <= '0; ls_tsrc_q <= '0; ls_wbb_q <= '0;
        ls_atom_q <= '0; ls_mat_q <= '0; ls_mstr_q <= '0;
        ls_agg_q <= 1'b0; cder_q <= 1'b0;
        mv_n_q <= '0; mv_sc_q <= 1'b0; mv_cst_q <= '0; mv_ci_q <= '0;
        mv_sb_q <= '0; mv_db_q <= '0; mv_sr_q <= '0; mv_dr_q <= '0;
        mv_sp_q <= '0; mv_dp_q <= '0; mv_sw_q <= '0; mv_dw_q <= '0;
        mv_ret_q <= W_NEXT;
        aw_ty_q <= '0; aw_off_q <= '0; aw_k_q <= '0; aw_ins_q <= 1'b0;
        ak_k_q <= '0; ak_tag_q <= '0; ak_idx_q <= '0; ak_ty_q <= '0;
        ac_s_q <= 1'b0; ac_ret_q <= W_NEXT; ph_row_q <= '0;
        ds_v_q <= 1'b0; ds_key_q <= '0;
        lb_v_q <= 1'b0; lb_a_q <= '0; lb_d_q <= '0;
        rty_v_q <= 1'b0; rty_id_q <= '0;
        rlw_q <= '0; ot_lw_q <= '0; ot_sz_q <= '0; ag_lw_q <= '0; ag_w_q <= '0;
        ag_row_q <= '0; ag_k_q <= '0; ag_lf_q <= '0; ag_sp_q <= '0;
        ag_sc_q <= '0; ag_ct_q <= '0; ag_cb_q <= '0; ag_cm_q <= '0;
        ag_cr_q <= 1'b0;
        for (int i = 0; i < 4; i++) ag_o_q[i] <= '0;
        for (int i = 0; i < AGD; i++) begin
          agf_k_q[i] <= '0; agf_i_q[i] <= '0; agf_n_q[i] <= '0;
          agf_c_q[i] <= '0; agf_s_q[i] <= '0; agf_a_q[i] <= '0;
          agf_m_q[i] <= '0; agf_r_q[i] <= 1'b0;
        end
        ls_rm_q <= 1'b0; ls_vs_q <= 1'b0; crm_q <= 1'b0; cvs_q <= 1'b0;
        ls_dyn_q <= '0;
        wb2_q <= '0; xk_q <= '0;
        done_o <= 1'b0;
      end else begin
        // §23 D-PUSH: sideband store write — cmdexec streams one resolved
        // push element per we pulse into its append slot; the CB-begin
        // clear drops the count so stale entries stay unreachable (they
        // are not individually cleared — pdsc_n_q bounds the scan).
        if (pdsc_clr_i) begin
          pdsc_n_q <= '0;
        end else if (pdsc_wr_i.we) begin
          pdsc_q[pdsc_wr_i.idx] <= '{dstset: pdsc_wr_i.dstset,
                                    binding: pdsc_wr_i.binding,
                                    el: pdsc_wr_i.el,
                                    ty: pdsc_wr_i.ty,
                                    mh: pdsc_wr_i.mh,
                                    eb: pdsc_wr_i.eb,
                                    es: pdsc_wr_i.es,
                                    mid: pdsc_wr_i.mid,
                                    ok: pdsc_wr_i.ok};
          pdsc_n_q <= pdsc_wr_i.idx + 6'd1;
        end
        done_o <= 1'b0;
        bf_go_q <= '0; fcv_go_q <= '0; dot_go_q <= '0; ialu_go_q <= '0;
        if (mem_rvalid_i) drain_rsp_q <= 1'b0;
        if (wait_expired_q) begin
          if (st_q == W_LS2 || st_q == W_F8B)
            drain_rsp_q <= !mem_rvalid_i;
          else if (st_q == W_LS1 || st_q == W_F8A)
            drain_rsp_q <= (mem_re_o || mem_we_o) && mem_ready_i;
          done_code_q <= APU_SH_DONE_FAULT;
          fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
          st_q <= W_DONE;
        end else unique case (st_q)
          // -------------------------------------------------- dispatch --
          W_IDLE: if (disp_i && !drain_rsp_q) begin
            slot_q <= disp_pl_i.slot;
            gx_q <= disp_pl_i.gx; gy_q <= disp_pl_i.gy;
            gz_q <= disp_pl_i.gz; wid_q <= disp_pl_i.work_id;
            // TP7: striped multi-core reports the global NumWorkgroups.x;
            // 0 falls back to the per-core gx_q slice
            nwgx_q <= (disp_pl_i.nwgx != 16'd0) ? disp_pl_i.nwgx
                                                : disp_pl_i.gx;
            // graphics wave work: the pseudo-ctype rides in work_id
            gfx_q <= (disp_pl_i.work_id == APU_SH_WORK_VS) ? APU_SH_GFX_VS
                   : (disp_pl_i.work_id == APU_SH_WORK_FS) ? APU_SH_GFX_FS
                                                         : APU_SH_GFX_NONE;
            gcnt_q <= disp_pl_i.imm[31:0];
            ordered_bad_q <= ordered_bad;
            pixel_ordered_q <= ordered_fs;
            interlock_held_q <= 1'b0;
            quads_left_q <= '0;
            in_base_q  <= disp_pl_i.imm[63:32];
            out_base_q <= disp_pl_i.imm[95:64];
            vbase_q    <= disp_pl_i.imm[127:96];
            inst_q     <= disp_pl_i.imm[159:128];
            frontf_q   <= disp_pl_i.imm[96];   // imm[3].0 (FS)
            ghelp_q    <= disp_pl_i.imm[223:160];  // imm[5:6] helper mask
            view_idx_q <= (disp_pl_i.work_id == APU_SH_WORK_FS)
                          ? disp_pl_i.imm[143:128] : disp_pl_i.imm[175:160];
            draw_idx_q <= (disp_pl_i.work_id == APU_SH_WORK_FS)
                          ? disp_pl_i.imm[159:144] : disp_pl_i.imm[191:176];
            base_vtx_q <= disp_pl_i.imm[223:192];
            base_inst_q <= disp_pl_i.imm[255:224];
            push_n_q <= push_n_i;
            // F5: desc_i stays live (cmdexec holds it through
            // work_done); the record cache is dispatch-scoped, and
            // so is the 5b texture cache
            dc_v_q  <= '0;
            dc_vic_q <= '0;
            rc_v_q  <= '0;
            rc_vic_q <= '0;
            dr_i_q  <= '0;
            txc_v_q <= '0;
            txc_vic_q <= '0;
            for (int i = 0; i < 64; i++)
              push_q[i] <= push_i[i*32 +: 32];
            wgx_q <= '0; wgy_q <= '0; wgz_q <= '0;
            wbx_q <= disp_pl_i.gbx; wby_q <= disp_pl_i.gby;
            wbz_q <= disp_pl_i.gbz;
            wave_q <= '0; insns_q <= '0; robust_q <= '0;
            tot_q <= '0; nwaves_q <= '0;
            done_code_q <= '0;
            wsw_q <= '0; nbar_q <= '0; nmem_q <= '0;
            // C1 (cts empty_workgroup_*): a zero-dimension compute
            // dispatch issues no workgroups at all — retire OK
            // without fetching the entry; gfx batches ride gcnt
            // and always run their single iteration
            if (ordered_fs && ordered_bad) begin
              done_code_q <= APU_SH_DONE_UNSUPPORTED;
              fl_pc_q <= '0; fl_wave_q <= '0;
              st_q <= W_DONE;
            end else st_q <= (disp_pl_i.work_id != APU_SH_WORK_VS &&
                     disp_pl_i.work_id != APU_SH_WORK_FS &&
                     (disp_pl_i.gx == 0 || disp_pl_i.gy == 0 ||
                      disp_pl_i.gz == 0)) ? W_DONE : W_ENT0;
          end
          W_ENT0: st_q <= W_ENT1;       // entry read issued
          W_ENT1: begin
            eoff_q <= entry_data_i[15:0];
            // local-size bytes store value-1: +1 restores the true
            // 1..256 range (graphics stages store 0 -> decode 1)
            lx_q <= {1'b0, entry_data_i[39:32]} + 9'd1;
            ly_q <= {1'b0, entry_data_i[47:40]} + 9'd1;
            lz_q <= {1'b0, entry_data_i[55:48]} + 9'd1;
            ninit_q <= entry_data_i[63:56];
            escratch_q <= entry_data_i[79:64];
            eslab_q   <= entry_data_i[111:96];
            fslate_q  <= entry_data_i[123];
            wfin_q <= '0; wbar_q <= '0; wave_q <= '0;
            init_i_q <= '0;
            if (OrderedQuadsEn && (pixel_ordered_q || entry_data_i[121])) begin
              if (ordered_bad_q || gfx_q != APU_SH_GFX_FS) begin
                done_code_q <= APU_SH_DONE_UNSUPPORTED;
                fl_pc_q <= '0; fl_wave_q <= '0;
                st_q <= W_DONE;
              end else begin
                pixel_ordered_q <= 1'b1;
                quads_left_q <= 4'(gcnt_q[6:2] - 5'd1);
                gcnt_q <= 32'd4; tot_q <= 32'd4; nwaves_q <= 8'd1;
                st_q <= W_IW0;
              end
            end else if (!ent_fits_w) begin
              // A partial workgroup would break barriers and silently drop
              // shader side effects. Reject before init or any memory issue.
              done_code_q <= APU_SH_DONE_UNSUPPORTED;
              fl_pc_q <= '0; fl_wave_q <= '0;
              st_q <= W_DONE;
            end else begin
              tot_q <= ent_tot_w;
              nwaves_q <= ent_nwaves_w;
              st_q <= W_IW0;
            end
          end
          // ------------------------------------------- wave reg init --
          // Per wave of the workgroup: walk the init rows (pointer regs),
          // clear that wave's lane scratch, then seed its control state.
          W_IW0: begin
            if (init_i_q >= 16'(ninit_q)) begin
              init_i_q <= '0; ls_lane_q <= '0; ls_comp_q <= '0;
              st_q <= W_SC0;
            end else st_q <= W_IW1;
          end
          W_IW1: begin                  // init row arrived; RF write
            init_i_q <= init_i_q + 1;
            st_q <= W_IW0;
          end
          // per-lane scratch words cleared (sc write in the port comb)
          W_SC0: begin
            // bound capped at the per-lane scratch depth: an entry
            // claiming more must never wrap into another lane's space
            if (scratch_more_w) begin
              ls_comp_q <= ls_comp_q + 1;
            end else begin
              // wave control state (§7c): full or partial lane mask,
              // empty reconvergence stack, pc at the entry label.
              for (int l = 0; l < LAN; l++) begin
                cmask_q[wave_q][l] <=
                  (wave_base_w + l) < tot_q;
              end
              // call stack + dead-lane state are per-dispatch too: a
              // faulted previous wave (DONE_FAULT leaves csp mid-push)
              // must not leak into this one
              csp_q[wave_q]   <= '0;
              dead_q[wave_q]  <= '0;
              clbl_q[wave_q]  <= '0;
              cfn_q[wave_q]   <= '0;
              wsel_q[wave_q]  <= 1'b0;
              wselm_q[wave_q] <= '0;
              pc_q[wave_q]    <= eoff_q;
              ls_lane_q <= '0; ls_comp_q <= '0;
              if (sc0_more_waves_q) begin
                wave_q <= wave_q + 1; st_q <= W_IW0;
              end else begin
                wave_q <= '0; ls_off_q <= '0; st_q <= W_SCLR;
              end
            end
          end
          // per-workgroup shared slab zero (sb write in the port comb)
          // — bounded by the module's declared Workgroup footprint
          // (entry w3[15:0]), not the whole slab: a 4096-workgroup
          // dispatch of a no-shared shader must not burn SlabBytes/4
          // cycles per group
          W_SCLR: begin
            if (!(|ls_off_q[31:16]) && (ls_off_q[15:0] < eslab_q)) begin
              ls_off_q <= ls_off_q + 4;
            end else begin
              ls_off_q <= '0; st_q <= W_SCHED;
            end
          end
          // ---------------------------------------------------- fetch --
          W_F0: begin
            if (la_cut_ok) la_co_q <= la_co_q + 16'd1;
            // pragma translate_off
            // attribute a blocked cutover to its first failing safety gate
            // (diagnostic only; la_fire already implies la_cut_ok).
            if (LaCutEn && la_cut_ok && !la_fire) begin
              if (!la_full_w) begin
                if (la_blk_full_q != 16'hffff) la_blk_full_q <= la_blk_full_q + 16'd1;
              end else if (wave_q == la_execw_q) begin
                if (la_blk_same_q != 16'hffff) la_blk_same_q <= la_blk_same_q + 16'd1;
                // sub-cause split of la_sw_safe failure (diagnostic only):
                // la_wn_q==3 = N wrote >2 distinct dests (count fail);
                // else a register operand overlaps a tracked N dest (RAW).
                if (la_wn_q == 2'd3) begin
                  if (la_blk_swn_q != 16'hffff) la_blk_swn_q <= la_blk_swn_q + 16'd1;
                end else if (la_ov0 || la_ov1 || la_ov2) begin
                  if (la_blk_sov_q != 16'hffff) la_blk_sov_q <= la_blk_sov_q + 16'd1;
                end
              end else if (la_waveq_q != wave_q) begin
                if (la_blk_wave_q != 16'hffff) la_blk_wave_q <= la_blk_wave_q + 16'd1;
              end else if (32'(pc_q[wave_q]) + 32'(la_wc_l) > 32'(ShaderWords)) begin
                if (la_blk_pc_q != 16'hffff) la_blk_pc_q <= la_blk_pc_q + 16'd1;
              end
            end
            // pragma translate_on
            if (la_fire) begin
              // ---- TP3a-3d cutover: commit the N+1 shadow and skip the
              // front-end (W_F1 decode-restore + W_LD0/W_LD1 operand
              // stream), landing at W_PRE with identical live state.
              // la_fire guarantees: row-cache hit, correct prediction
              // (la_base_q==pc_q[wave_q]), all nva_l operand values
              // prefetched (va_l_v/ocst_l_v), complete word capture
              // (la_full_w), and diff-wave N+1 (no same-wave RAW).
              if (la_fw_q != 16'hffff) la_fw_q <= la_fw_q + 16'd1;
              wc_q  <= la_wc_l;  opc_q <= la_opc_l;
              fast_q <= 1'b1;    nva_q <= nva_l;   wreg_q <= wreg_l;
              vk_q  <= '0;
              // mirror W_F1's hit-restore, sourced from *_l.  The
              // has_rty/rc_kv_l guards reproduce W_F1's conditional writes
              // exactly so untouched slots keep live's stale values.
              if (rc_row_l.has_rty) begin
                rkind_q <= rkind_l; rcomps_q <= rcomps_l;
                rcols_q <= rcols_l; relem_q <= relem_l;
                rsz_q   <= rsz_l;   rlw_q   <= rlw_l;
                rsign_q <= rsign_l;
                rty_v_q <= 1'b1;    rty_id_q <= rty_id_l;
                ncomp_q <= ncomp_l;
              end else begin
                ncomp_q <= 4'd1;
              end
              for (int k = 0; k < 3; k++) begin
                if (rc_kv_l[k]) begin
                  vty_q[k]  <= vty_l[k];  otag_q[k] <= otag_l[k];
                  oidx_q[k] <= oidx_l[k];  oaux_q[k] <= oaux_l[k];
                  oid_q[k]  <= oid_l[k];
                end
              end
              // operand words: ops_q[k]=prog word k+1 for k<wc-1; ops_l[k]
              // captured the same pushes.  Slots >=wc-1 stay stale (live
              // leaves them too).
              // operand values: register→va_q (RF port-1 read, exact for
              // diff-wave), const→ocst_q row + va_q component splat —
              // identical to W_LD1's rc_cap_v captures.
              for (int k = 0; k < 3; k++) begin
                if (k < 32'(nva_l)) begin
                  if (otag_l[k] == APU_SH_RT_CONST) begin
                    ocst_q[k] <= ocst_l[k];
                    for (int l = 0; l < LAN; l++)
                      for (int c = 0; c < VEC; c++)
                        va_q[k][l][c] <= (c == 0 || !(4'(c) < oaux_l[k]))
                                       ? ocst_l[k][31:0]
                                       : ocst_l[k][32 * c +: 32];
                  end else if (wb_fwd_safe && (oidx_l[k] == la_wd0_q)) begin
                    // CS-5 5B same-wave RAW: operand k reads the register
                    // N's W_WB just wrote (la_wd0_q==wreg_q).  va_l[k] is
                    // the pre-writeback value; merge wb_q over the
                    // act_w[l]&&wbm_q[c] write mask so covered
                    // (lane,comp) take N's result and uncovered keep
                    // va_l[k]'s untouched pre-write value — bit-identical
                    // to a serial post-writeback RF re-read.
                    for (int l = 0; l < LAN; l++)
                      for (int c = 0; c < VEC; c++)
                        va_q[k][l][c] <= (act_w[l] && wbm_q[c]) ?
                                          wb_q[l][c] : va_l[k][l][c];
                  end else begin
                    va_q[k] <= va_l[k];
                  end
                end
              end
              // Wave-40: skip the W_PRE bubble for bubble-only opcodes.
              st_q <= (WavePipeEn && f_pre_bypass(la_opc_l)) ? W_EX : W_PRE;
            end else begin
              // SP1: the row read for this pc was issued this cycle; its
              // valid bit is registered alongside (invalidation wins).
              rc_vq <= rc_vld_w && !rc_inval_i;
              st_q  <= W_F1;
            end
          end
          W_F1: begin
            wc_q <= prog_data_i[31:16];
            opc_q <= prog_data_i[15:0];
            if (rc_f1_fault) begin
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else begin
              vk_q    <= '0;
              pa_ld_q <= pc_q[wave_q] + 16'd1;
              if (rc_hit_w) begin
                // SP1 hit: restore every fact the long decode walk
                // would leave; operand values stream in W_LD0/W_LD1.
                fast_q <= 1'b1;
                nva_q  <= rc_row.nva;
                wreg_q <= rc_row.wreg;
                if (rc_row.has_rty) begin
                  rkind_q <= rc_row.rkind; rcomps_q <= rc_row.rcomps;
                  rcols_q <= rc_row.rcols;
                  relem_q <= rc_row.relem; rsz_q <= rc_row.rsz;
                  rlw_q   <= rc_row.rlw;
                  rsign_q <= rc_row.rsign;
                  rty_v_q <= 1'b1; rty_id_q <= rc_row.rty_id;
                  ncomp_q <= 4'(f_nc(rc_row.rcomps));
                end else begin
                  ncomp_q <= 4'd1;
                end
                for (int k = 0; k < 6; k++) begin
                  if (rc_kv[k]) begin
                    vty_q[k]  <= rc_row.vty[k*10 +: 10];
                    otag_q[k] <= rc_row.otag[k*2 +: 2];
                    oidx_q[k] <= rc_row.oidx[k*RI +: RI];
                    oaux_q[k] <= rc_row.oaux[k*4 +: 4];
                    oid_q[k]  <= rc_row.oid[k*10 +: 10];
                  end
                end
                // Wave-40: prog_data_i[15:0] is the opcode opc_q is being
                // latched with this cycle (opc_q itself is still stale).
                st_q <= (prog_data_i[31:16] > 1) ? W_LD0 :
                        ((WavePipeEn && f_pre_bypass(prog_data_i[15:0]))
                         ? W_EX : W_PRE);
              end else begin
                fast_q <= 1'b0;
                st_q   <= (prog_data_i[31:16] > 1) ? W_LD0 : W_TY0A;
              end
            end
          end
          W_LD0: begin
            pa_ld_q       <= pa_ld_q + 16'd1;
            ld1_cst_v_q   <= fast_q && (6'd1 < 6'(nva_q)) && (otag_q[1] == APU_SH_RT_CONST);
            ld1_cst_oid_q <= oid_q[1];
            st_q          <= W_LD1;
          end
          W_LD1: begin
            pa_ld_q          <= pa_ld_q + 16'd1;
            ld1_cst_v_q      <= fast_q && ((vk_q + 6'd2) < 6'(nva_q)) &&
                                (otag_q[((vk_q + 6'd2) < 6'd6) ? 3'(vk_q + 6'd2) : 3'd0] == APU_SH_RT_CONST);
            ld1_cst_oid_q    <= oid_q[((vk_q + 6'd2) < 6'd6) ? 3'(vk_q + 6'd2) : 3'd0];
            if (rc_cap_v) begin
              // SP1: operand vk_q's value read was issued one stream
              // cycle earlier; rf_rdata/const_data_i answer it now.
              if (otag_q[rc_jk] == APU_SH_RT_CONST) begin
                ocst_q[rc_jk] <= const_data_i;
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++)
                    va_q[rc_jk][l][c] <= (c == 0 || !(4'(c) < oaux_q[rc_jk]))
                                       ? const_data_i[31:0]
                                       : const_data_i[32 * c +: 32];
              end else begin
                va_q[rc_jk] <= rf_rdata;
              end
            end
            if (vk_q + 1 >= 16'(wc_q) - 1) begin
              vk_q <= '0;
              st_q <= fast_q ?
                      ((WavePipeEn && f_pre_bypass(opc_q)) ? W_EX : W_PRE)
                      : W_TY0A;
            end else begin
              vk_q <= vk_q + 1; st_q <= W_LD1;
            end
          end
          // ------------------------------ result-type / operand resolve
          W_TY0A: begin
            nva_q <= operand_count_w;
            if (f_has_rty(opc_q) && rty_v_q &&
                rty_id_q == ops_q[0][9:0]) begin
              // r* already describe this type; only ncomp is scratch
              ncomp_q <= 4'(f_nc(rcomps_q));
              vk_q <= '0;
              st_q <= operand_next_w;
            end else if (f_has_rty(opc_q)) st_q <= W_TY0;
            else begin
              ncomp_q <= 4'd1;
              // nva==0 result ops (OpUndef) still need the W_RW0
              // result-row lookup — skipping it leaves wreg_q stale
              // and W_WB clobbers the previous instruction's row.
              st_q <= operand_next_w;
            end
          end
          W_TY0: st_q <= W_TY1;
          W_TY1: begin
            rkind_q <= ty_kind; rcomps_q <= ty_comps;
            rcols_q <= ty_cols;
            relem_q <= ty_elem;
            rsz_q   <= ty_size;
            rlw_q   <= ty_lw;
            rsign_q <= type_data_i[4];
            reky_q  <= ty_ecls;
            rty_v_q <= 1'b1; rty_id_q <= ops_q[0][9:0];
            ncomp_q <= 4'(f_nc(ty_comps));
            vk_q <= '0;
            st_q <= (nva_q != 0) ? W_RMI : W_RW0;
          end
          W_OT0: st_q <= W_OT1;
          W_OT1: begin
            ot_comps_q <= f_nc(ty_comps);
            ot_kind_q  <= ty_kind;
            ot_cols_q  <= ty_cols;
            ot_elem_q <= ty_elem;
            ot_lw_q   <= ty_lw;
            ot_sz_q   <= ty_size;
            oteky_q   <= ty_ecls;
            if (opc_q == 62) begin
              unique case (ty_cols[1:0])
                2'd2:    ncomp_q <= (ty_kind == APU_SH_TK_MAT) ? {1'b0, f_nc(ty_comps), 1'b0} : 5'(f_nc(ty_comps));
                2'd3:    ncomp_q <= (ty_kind == APU_SH_TK_MAT) ? ({1'b0, f_nc(ty_comps), 1'b0} + {2'b0, f_nc(ty_comps)}) : 5'(f_nc(ty_comps));
                2'd0:    ncomp_q <= (ty_kind == APU_SH_TK_MAT) ? {f_nc(ty_comps), 2'b00}      : 5'(f_nc(ty_comps));
                default: ncomp_q <= 5'(f_nc(ty_comps));
              endcase
            end
            if (copy_op_w) begin
              // Reuse the operand type port for destination, source, common
              // pointee and (for vectors) the scalar element, in that order.
              unique case (vk_q)
                0, 1: begin
                  if (copy_ptr_bad_w) st_q <= W_OPERAND_FAULT;
                  else begin
                    oty_id_q <= vk_q[0] ? ty_elem : vty_q[1];
                    vk_q <= vk_q + 1;
                    st_q <= W_OT0;
                  end
                end
                default: begin
                  if (copy_vec_w) begin
                    ncomp_q <= 5'(ty_comps);
                    oty_id_q <= ty_elem;
                    vk_q <= 3;
                    st_q <= W_OT0;
                  end else if (copy_word_w) begin
                    if (vk_q == 2) ncomp_q <= 5'd1;
                    vk_q <= '0;
                    st_q <= W_EX;
                  end else st_q <= W_OPERAND_FAULT;
                end
              endcase
            end else st_q <= W_EX;
          end
          W_RMI: begin
            if (vk_q >= {3'b0, nva_q}) begin
              vk_q <= '0; st_q <= W_RW1;
            end else begin
              st_q <= W_RMC;
            end
          end
          // result-id regmap lookup: the RF index for ops_q[1]
          W_RW0: st_q <= W_RW1;
          W_RW1: begin
            wreg_q <= rm_idx[RI-1:0];
            st_q <= (WavePipeEn && f_pre_bypass(opc_q)) ? W_EX : W_PRE;
          end
          W_RMC: begin
            vty_q[res_slot_q] <= rm_tid;
            otag_q[res_slot_q] <= rm_tag;
            oidx_q[res_slot_q] <= rm_idx[RI-1:0];
            // SP1: row-write operands — id is res_id_q (the f_opid10
            // result for this slot), aux is this operand's rm_aux.
            if (res_slot_q < 3'd6) begin
              oaux_q[res_slot_q] <= rm_aux;
              oid_q[res_slot_q]  <= res_id_q;
            end
            st_q <= (rm_tag == APU_SH_RT_CONST) ? W_CV0 : W_RV0;
          end
          W_CV0: st_q <= W_CV1;
          W_CV1: begin
            ocst_q[res_slot_q] <= const_data_i;
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                va_q[res_slot_q][l][c] <= (c == 0 || !(4'(c) < raux_q))
                                        ? const_data_i[31:0]
                                        : const_data_i[32 * c +: 32];
            vk_q <= vk_q + 1;
            st_q <= ((vk_q + 6'd1) >= {3'b0, nva_q}) ? W_RMI : W_RMC;
          end
          W_RV0: st_q <= W_RV1;
          W_RV1: begin
            va_q[res_slot_q] <= rf_rdata;
            vk_q <= vk_q + 1;
            st_q <= ((vk_q + 6'd1) >= {3'b0, nva_q}) ? W_RMI : W_RMC;
          end
          // composite construct: merge each resolved constituent
          W_CC0: st_q <= W_CC1;
          W_CC1: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (c < f_nc(ty_comps))
                  wb_q[l][ccp_q + c] <= va_q[vk_q[2:0]][l][c];
            ccp_q <= ccp_q + f_nc(ty_comps);
            vk_q <= vk_q + 1;
            st_q <= (vk_q + 1 >= nva_q) ? W_WB : W_CC0;
          end
          // ------------------ pre-exec: extra operand type reads ------
          W_PRE: begin
            unique case (opc_q)
              62:  begin oty_id_q <= vty_q[1]; st_q <= W_OT0; end
              63: begin
                vk_q <= '0;
                oty_id_q <= vty_q[0];
                st_q <= (wc_q == 3 && ops_q[0] != 0 && ops_q[1] != 0 &&
                         ops_q[0] < ShaderIds && ops_q[1] < ShaderIds)
                        ? W_OT0 : W_OPERAND_FAULT;
              end
              81:  begin oty_id_q <= vty_q[0]; st_q <= W_OT0; end
              169: if (f_isagg(rkind_q)) begin
                     // struct / array select: one condition per lane
                     // picks whole rows of object 1 or object 2
                     ph_row_q <= '0;
                     st_q <= (rlw_q == 16'h0) ? W_NEXT : W_SL0;
                   end else begin
                     oty_id_q <= vty_q[0]; st_q <= W_OT0;
                   end
              16'd342: st_q <= (ops_q[3] <= 2) ? W_EX : W_OPERAND_FAULT;
              16'd4431:
                st_q <= (wc_q == 6 || (wc_q == 7 && otag_q[2] == APU_SH_RT_CONST &&
                         va_q[2][0][0] inside {32'd1,32'd2,32'd4,32'd8}))
                        ? W_EX : W_OPERAND_FAULT;
              349,350,351,352,353,354,355,356,357,358,359,360,361,362,363,364:
                st_q <= ((wc_q == 6 && ops_q[3] < 3) ||
                         (wc_q == 7 && ops_q[3] == 3 && otag_q[1] == APU_SH_RT_CONST &&
                          va_q[1][0][0] inside {32'd1,32'd2,32'd4,32'd8}))
                        ? W_EX : W_OPERAND_FAULT;
              16'd336,113,114,115,
              142,148:
                   begin oty_id_q <= vty_q[0]; st_q <= W_OT0; end
              // OpIsNan/OpIsInf dispatch on the operand's element width
              // (f16 in va[c][15:0], f64 as a {lo,hi} word pair, else
              // f32) — resolve operand-0's type so ot_sz_q/ot_comps_q
              // are live rather than stale from a prior instruction.
              156,157:
                   begin oty_id_q <= vty_q[0]; st_q <= W_OT0; end
              // int + fp compares (170..179, 180..191): resolve
              // operand-0's type so ot_sz_q/ot_comps_q/ot_kind_q feed
              // is_a64_cmp — the scalar-64 detect for the W_EX alu64
              // dispatch (32-bit compares take the unchanged path).
              170,171,172,173,174,175,176,177,178,179,
              180,181,182,183,184,185,186,187,188,189,190,191:
                   begin oty_id_q <= vty_q[0]; st_q <= W_OT0; end
              // 64-bit float<->int converts (109..112): resolve operand-0's
              // type so ot_sz_q/ot_comps_q feed is_a64_cvt — the scalar-64
              // detect for the W_EX alu64 cvt dispatch (32-bit converts
              // keep the unchanged fpnew_cast path).
              109,110,111,112:
                   begin oty_id_q <= vty_q[0]; st_q <= W_OT0; end
              // G3a-ii: proj-sample ops need the coordinate operand's
              // vector width — the divisor is its last component
              91,92,93,94:
                   begin oty_id_q <= vty_q[1]; st_q <= W_OT0; end
              65,66: begin
                // chain: pointer's pointee type = elem of its PTR type
                oty_id_q <= vty_q[0]; st_q <= W_OT0;
              end
              68:  st_q <= W_AL0;
              // CompositeInsert into a struct / array: the object's type
              // shape (words, matrix or flat) is needed for the mover
              82:  begin
                if (f_isagg(rkind_q)) begin
                  oty_id_q <= vty_q[0]; st_q <= W_OT0;
                end else st_q <= W_EX;
              end
              80:  begin vk_q <= '0; ccp_q <= '0;
                         if (f_isagg(rkind_q)) begin
                           // struct / array: constituents are moved in
                           // one at a time, each at its own word count
                           ak_k_q <= '0;
                           mv_db_q <= wreg_q; mv_dr_q <= '0;
                           mv_dp_q <= '0; mv_dw_q <= 3'd4;
                           st_q <= (wc_q > 16'd3) ? W_AK0 : W_NEXT;
                         end else if (rkind_q == APU_SH_TK_MAT) begin
                           ccr_q <= '0; st_q <= W_CM0;
                         end else begin
                           wbm_q <= 4'b1111; st_q <= W_CC0;
                         end
                   end
              12:  begin
                xnum_q <= ops_q[3][6:0];
                // operand-0 shape needed: matrix ops (33/34) and the
                // vector-geometry family (66,67,69,70,71,72)
                if (ops_q[3][6:0] == 66 || ops_q[3][6:0] == 67 ||
                    ops_q[3][6:0] == 69 || ops_q[3][6:0] == 70 ||
                    ops_q[3][6:0] == 71 || ops_q[3][6:0] == 72 ||
                    ops_q[3][6:0] == 33 || ops_q[3][6:0] == 34) begin
                  oty_id_q <= vty_q[0]; st_q <= W_OT0;
                end else st_q <= W_EX;
              end
              // OpAtomicStore has no result type — resolve the stored
              // value operand's type so ot_sz_q feeds the W_EX 64-bit
              // detect (rsz_q is meaningless for a store).
              16'd228: begin oty_id_q <= vty_q[1]; st_q <= W_OT0; end
              default: st_q <= W_EX;
            endcase
          end
          // -------------------------------------------------- execute --
          W_EX: begin
            // wb mask = result comps; ExtInst micro-steps re-enter W_EX
            // via W_XCNT with ncomp_q repurposed for the step's element
            // count, so only latch it on the first entry (xq==0) —
            // and never on an xcall re-entry (the texture λ path calls
            // the SFU log2 core through W_EX with xq=0/ncomp=1, which
            // would otherwise collapse the sample result's wbm to
            // comp0 and drop comps 1-3 of the written-back vec4)
            if (xq_q == 0 && !xcall_q)
              wbm_q <= 4'((4'b1 << ncomp_q) - 1);
            // §7d: while an SFU micro-sequence core or epilogue owns
            // the wave, sfu_step() takes precedence over the opcode
            // dispatch (it is re-entered from W_XCNT between unit jobs
            // exactly like the extinst step arms).
            if (xsub_q != 6'd0) sfu_step();
            else
            unique case (opc_q)
              // Subgroup float fold. sg_accept gates each destination.
              // A float16 result (type size 2) widens each lane's low
              // half, folds in fp32, and commits the narrowed half.
              16'd350, 16'd352, 16'd355, 16'd358: begin
                if (xq_q == 0) begin
                  for (int l = 0; l < LAN; l++)
                    for (int c = 0; c < VEC; c++) begin
                      if (rkind_q == APU_SH_TK_FLOAT && rsz_q == 16'd2)
                        t0_q[l][c] <= f_f16_f32(va_q[0][l][c][15:0]);
                      else
                        t0_q[l][c] <= va_q[0][l][c];
                      t1_q[l][c] <= (opc_q == 16'd352) ? 32'h3F80_0000 :
                                    (opc_q == 16'd355) ? 32'h7F80_0000 :
                                    (opc_q == 16'd358) ? 32'hFF80_0000 :
                                    32'h0;
                    end
                  sg_lane_q <= '0;
                  sg_fold_q <= 1'b0;
                  st_q <= W_XCNT;
                end else if (sg_lane_q < 4'(LAN)) begin
                  if (act_w[sg_lane_q[2:0]]) begin
                    sg_src_q <= sg_lane_q[2:0];
                    sg_fold_q <= 1'b1;
                    sg_lane_q <= sg_lane_q + 4'd1;
                    if (opc_q == 16'd350)
                      jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_T1},
                           {2'd0, S_T0}, 3'd2, 0, W_XCNT);
                    else if (opc_q == 16'd352)
                      jset(0, 5'd2, {2'd0, S_T1}, {2'd0, S_T0},
                           {2'd0, S_ZERO}, 3'd2, 0, W_XCNT);
                    else if (opc_q == 16'd355)
                      jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                           {2'd0, S_T1}, {2'd0, S_T0}, 7'h0,
                           3'd2, 0, W_XCNT);
                    else
                      jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                           {2'd0, S_T1}, {2'd0, S_T0}, 7'h0,
                           3'd2, 0, W_XCNT);
                  end else
                    sg_lane_q <= sg_lane_q + 4'd1;
                end else begin
                  sg_fold_q <= 1'b0;
                  for (int l = 0; l < LAN; l++)
                    for (int c = 0; c < VEC; c++)
                      if (rkind_q == APU_SH_TK_FLOAT && rsz_q == 16'd2)
                        wb_q[l][c] <= {16'h0, f_f32_f16(t1_q[l][c])};
                      else
                        wb_q[l][c] <= t1_q[l][c];
                  st_q <= W_WB;
                end
              end
              16'd115, 16'd116: begin
                fcv_go_q <= '1;
                wbm_q    <= 4'((4'b1 << wbm_res) - 1);
                st_q     <= W_FCV0;
              end
              16'd4450, 16'd4451, 16'd4452, 16'd4453, 16'd4454, 16'd4455: begin
                dot_go_q <= '1;
                wbm_q    <= 4'((4'b1 << wbm_res) - 1);
                st_q     <= W_DOT0;
              end
              16'd349,16'd351,16'd353,16'd354,16'd356,16'd357,
              16'd359,16'd360,16'd361,16'd362,16'd363,16'd364: begin
                sgr_l_q <= '0;
                for (int c = 0; c < VEC; c++) sgr_acc_q[c] <= sgr_ident_w;
                wbm_q <= 4'((4'b1 << wbm_res) - 1);
                st_q  <= W_SGR;
              end
              113,114,154,155,156,157,169,16'd333,16'd336,16'd338,16'd342,16'd4431,16'd5110,16'd5111: begin
                ialu_go_q <= '1;
                wbm_q     <= 4'((4'b1 << wbm_res) - 1);
                st_q      <= W_IALU0;
              end
              107,117,120,124,126,127,128,130,132,164,165,166,167,168,170,171,
              172,173,174,175,176,177,178,179,194,195,196,197,198,199,200,
              16'd334,16'd335,16'd337,16'd339,16'd340,
              16'd341,16'd343,16'd344,16'd345,16'd346,16'd347,16'd348,
              16'd365,16'd366,
              16'd401,16'd402,
              16'd5631: begin
                // scalar-64 int/bool ops (i64/u64 compares + arith +
                // shifts + bitwise) take the shared g6lc_apu_alu64;
                // everything else keeps the 32-bit int_alu path.
                if (f_is_a64_op(opc_q, is_a64_val, is_a64_cmp))
                  a64_go((opc_q >= 16'd170 && opc_q <= 16'd179)
                         ? 4'b0001 : 4'b0011);
                else begin
                  wb_q <= int_alu;
                  wbm_q <= 4'((4'b1 << wbm_res) - 1);
                  st_q <= W_WB;
                end
              end
              // Geometry shader emission + AssumeTrueKHR
              16'd218, 16'd219, 16'd220, 16'd221, 16'd5630: st_q <= W_NEXT;
              16'd63: begin
                ls_store_q <= 1'b0; ls_ps_q <= 1'b1;
                ls_atom_q <= 1'b0; ls_vec_q <= 1'b0; ls_mat_q <= 1'b0;
                ls_tsrc_q <= 1'b0; ls_wbb_q <= 1'b0;
                ls_lane_q <= '0; ls_comp_q <= '0;
                ls_vs_q <= va_q[1][0][3][17] && |va_q[1][0][3][15:0];
                ls_mstr_q <= va_q[1][0][3][15:0];
                st_q <= W_LS0;
              end
              // fpnew fma ops
              // fpnew_fma ADD = ops[1]+ops[2], SUB = ops[1]-ops[2]
              // (operand A is forced to +1.0 internally)
              129: begin
                if (is_a64_val) a64_go(4'b0011);         // FAdd f64
                else jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_V0},
                          {2'd0, S_V1}, 0, 0, W_WB);      // FAdd
              end
              131: begin
                if (is_a64_val) a64_go(4'b0011);         // FSub f64
                else jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                          {2'd0, S_V1}, 0, 0, W_WB);      // FSub
              end
              133: begin
                if (is_a64_val) a64_go(4'b0011);         // FMul f64
                else jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V1},
                          {2'd0, S_ZERO}, 0, 0, W_WB);    // FMul
              end
              142: jset(0, 5'd2, {2'd0, S_V0}, {2'd1, S_V1},
                        {2'd0, S_ZERO}, 0, 0, W_WB);        // Vec*Scalar
              148: unique case (xq_q)                          // OpDot
                // lavapipe (Mesa 25.2.8, ffma lowered to mul+add):
                // fdot3 = (m2+m1)+m0 — products first, then a
                // right-leaning fadd tree.  Reproduce it as a MUL
                // sweep into t1 followed by a reverse-order fadd
                // fold (tc0: m_{n-1}*1.0; tc>0: m_c*1.0 + acc —
                // FMADD with b=1.0 is exactly round(m_c + acc)).
                0: begin
                  ncomp_q <= 4'(ot_comps_q);
                  jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V1},
                       {2'd0, S_ZERO}, 2, 0, W_XCNT);    // m_c → t1
                end
                default:
                  jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                       {2'd0, S_T0}, 0, 1, W_WB, 1'b0, 1'b1);
              endcase
              136: begin
                if (is_a64_val) a64_go(4'b0011);         // FDiv f64
                else jset(1, 5'd0, {2'd0, S_V0}, {2'd0, S_V1}, 7'h0,
                          0, 0, W_WB);                    // FDiv
              end
              // converts: {mod,rnd,i2f}; F2I uses RTZ, I2F RNE,
              // mod=1 selects the UNSIGNED int side (fpnew_cast
              // convention: int_sign = msb & ~op_mod)
              109: begin
                if (is_a64_cvt) a64_go((rsz_q == 16'd8) ? 4'b0011 : 4'b0001);
                else jset(2, {1'b1, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V0}, 7'h0, 7'h0, 0, 0, W_WB);  // FToU
              end
              110: begin
                if (is_a64_cvt) a64_go((rsz_q == 16'd8) ? 4'b0011 : 4'b0001);
                else jset(2, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V0}, 7'h0, 7'h0, 0, 0, W_WB);  // FToS
              end
              111: begin
                if (is_a64_cvt) a64_go((rsz_q == 16'd8) ? 4'b0011 : 4'b0001);
                else jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                          {2'd0, S_V0}, 7'h0, 7'h0, 0, 0, W_WB);  // SToF
              end
              112: begin
                if (is_a64_cvt) a64_go((rsz_q == 16'd8) ? 4'b0011 : 4'b0001);
                else jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},
                          {2'd0, S_V0}, 7'h0, 7'h0, 0, 0, W_WB);  // UToF
              end
              // fp compares via noncomp CMP (180..191);
              // rnd selects predicate (RNE=LE, RTZ=LT, RDN=EQ),
              // mod inverts; FUnord* map to the same predicates
              // (EQ's NaN→mod rule gives FUNE's NaN→true for free)
              180: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FOE f64
                else jset(3, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FOE
              end
              181: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FUE f64
                else jset(3, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FUE
              end
              182: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FONE f64
                else jset(3, {1'b1, fpnew_pkg::RDN[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FONE
              end
              183: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FUNE f64
                else jset(3, {1'b1, fpnew_pkg::RDN[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FUNE
              end
              184: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FOLT f64
                else jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FOLT
              end
              185: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FULT f64
                else jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FULT
              end
              186: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FOGT f64
                else jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V1}, {2'd0, S_V0}, 7'h0, 0, 0,
                          W_WB);                        // FOGT
              end
              187: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FUGT f64
                else jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                          {2'd0, S_V1}, {2'd0, S_V0}, 7'h0, 0, 0,
                          W_WB);                        // FUGT
              end
              188: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FOLE f64
                else jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FOLE
              end
              189: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FULE f64
                else jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                          {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                          W_WB);                        // FULE
              end
              190: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FOGE f64
                else jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                          {2'd0, S_V1}, {2'd0, S_V0}, 7'h0, 0, 0,
                          W_WB);                        // FOGE
              end
              191: begin
                if (is_a64_cmp) a64_go(4'b0001);        // FUGE f64
                else jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                          {2'd0, S_V1}, {2'd0, S_V0}, 7'h0, 0, 0,
                          W_WB);                        // FUGE
              end
              // integer div/rem/mod (shared per-lane divider)
              134,135,137,138,139: begin
                // scalar-64 int div/rem/mod take the shared g6lc_apu_alu64
                // restoring divider; narrower operands keep W_IDIV.
                if (is_a64_val) a64_go(4'b0011);
                else begin
                  dv_i_q <= '0; dv_init_q <= 1'b1;
                  dv_sg_q <= (opc_q == 135 || opc_q == 138 ||
                              opc_q == 139);
                  dv_md_q <= (opc_q != 134 && opc_q != 135);
                  dv_sm_q <= (opc_q == 139);
                  tc_q <= '0; ret_q <= W_WB; st_q <= W_IDIV;
                end
              end
              // §12.3 C/5b: image/sampler ops — SampledImage (86),
              // SampleImplicitLod (87, G2b), SampleExplicitLod (88),
              // ImageFetch (95), ImageRead (98), ImageWrite (99),
              // OpImage (100), QuerySizeLod (103), QuerySize (104),
              // QueryLevels (106)
              // G3a-ii: projected forms divide the coord first
              91,92,93,94: st_q <= W_TXJ0;
              60,86,87,88,89,90,95,96,97,98,99,100,103,104,105,106:
                           st_q <= W_TX0;
              // G2b derivative ops: quad = lanes {4k..4k+3}.
              // Fine: dPdx(l)=v[l|1]-v[l&~1], dPdy(l)=v[l|2]-v[l&~2];
              // coarse and the non-suffixed forms broadcast the
              // lane-0-based pair (q+1-q / q+2-q).  dla/dlb pick the
              // remap, dva=0 reads the single operand slot.
              207,213: begin                    // DPdx / DPdxCoarse
                dva_q <= '0; dla_q <= 3'd6; dlb_q <= 3'd5;
                jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                     {2'd0, S_VDB}, 0, 0, W_WB);
              end
              210: begin                        // DPdxFine
                dva_q <= '0; dla_q <= 3'd1; dlb_q <= 3'd2;
                jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                     {2'd0, S_VDB}, 0, 0, W_WB);
              end
              208,214: begin                    // DPdy / DPdyCoarse
                dva_q <= '0; dla_q <= 3'd7; dlb_q <= 3'd5;
                jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                     {2'd0, S_VDB}, 0, 0, W_WB);
              end
              211: begin                        // DPdyFine
                dva_q <= '0; dla_q <= 3'd3; dlb_q <= 3'd4;
                jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                     {2'd0, S_VDB}, 0, 0, W_WB);
              end
              // Fwidth = |dPdx| + |dPdy|: dx into t0, dy into t1,
              // then the |a|+|b| add (209 nonsuffix = coarse)
              209,212,215: unique case (xq_q)
                0: begin
                  dva_q <= '0;
                  {dla_q, dlb_q} <= (opc_q == 16'd212)
                                    ? {3'd1, 3'd2} : {3'd6, 3'd5};
                  jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                       {2'd0, S_VDB}, 1, 0, W_XCNT);
                end
                1: begin
                  {dla_q, dlb_q} <= (opc_q == 16'd212)
                                    ? {3'd3, 3'd4} : {3'd7, 3'd5};
                  jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                       {2'd0, S_VDB}, 2, 0, W_XCNT);
                end
                default:
                  jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_AT0},
                       {2'd0, S_AT1}, 0, 0, W_WB);
              endcase
              // memory / pointer ops
              61,62: begin
                ls_store_q <= (opc_q == 62);
                ls_atom_q <= 1'b0; ls_vec_q <= 1'b0; ls_ps_q <= 1'b0;
                ls_tsrc_q <= 1'b0; ls_wbb_q <= 1'b0;
                ls_lane_q <= '0; ls_comp_q <= '0;
                lcc_q <= '0; lrc_q <= '0;
                // matrix results/operands walk columns as RF rows
                // (§7c): flat word stream over cols*comps on the bus
                // side, per-column rows on the RF side.
                ls_rm_q <= va_q[0][0][3][16];
                ls_vs_q <= 1'b0;
                if (ls_aggregate_w) begin
                  // whole struct / array: the leaf walk opens the
                  // pointee type at the pointer's own offset
                  ls_mat_q <= 1'b0; ls_agg_q <= 1'b1;
                  ag_lw_q  <= (opc_q == 61) ? rlw_q : ot_lw_q;
                  ag_w_q <= '0; ag_row_q <= '0; ag_k_q <= '0;
                  ag_sp_q <= '0;
                  ag_ct_q  <= (opc_q == 61) ? ops_q[0][9:0] : vty_q[1];
                  ag_cb_q  <= '0;
                  ag_cm_q  <= va_q[0][0][3][15:0];
                  ag_cr_q  <= va_q[0][0][3][16];
                  ag_sc_q  <= va_q[0][0][1][3:0];
                end else if (ls_matrix_load_w) begin
                  ls_mat_q <= 1'b1;
                  // pointer word 3 is the member MatrixStride.  A
                  // std140 uniform block column is 16 bytes apart
                  // even when that decoration did not stick.
                  ls_mstr_q <= matrix_stride_w;
                  ncomp_q <= lsm_colsxcomps_w;
                end else if (ls_descriptor_w) begin
                  // §12.3 C/5b: an image/sampler "load" yields the
                  // descriptor reference — the pointer record passes
                  // through verbatim ({off, tag, elem idx}).
                  ls_mat_q <= 1'b0;
                  wb_q <= va_q[0];
                  wbm_q <= 4'b1111;
                  st_q <= W_WB;
                end else if (ls_matrix_store_w) begin
                  ls_mat_q <= 1'b1;
                  ls_mstr_q <= matrix_stride_w;
                end else begin
                  ls_mat_q <= 1'b0;
                  // a row-major column vector spaces its components by
                  // the MatrixStride the pointer carries
                  ls_vs_q  <= va_q[0][0][3][17] && va_q[0][0][3][15:0] != 0;
                  ls_mstr_q <= va_q[0][0][3][17] ? va_q[0][0][3][15:0] : '0;
                  // scalar-64 loads return two register words — commit the
                  // same word count the LSU cursor reads (ls_mw) so the
                  // high word lands and vectors/<=32-bit scalars keep the
                  // ncomp mask (stores have no result row and ignore wbm_q).
                  if (opc_q == 61) begin
                    wbm_q <= 4'((4'b1 << ls_mw) - 1);
                  end
                end
                if (ls_aggregate_w)
                  st_q <= (((opc_q == 61) ? rlw_q : ot_lw_q) == 16'h0)
                          ? W_NEXT : W_AG0;
                else if (!ls_descriptor_w)
                  st_q <= (ls_matrix_store_w && otag_q[1] != APU_SH_RT_CONST)
                          ? W_SMR0 : W_LS0;
              end
              65,66: begin
                // walk starts at the pointer's pointee type
                cty_q <= ot_elem_q;
                ck_q <= '0;
                for (int l = 0; l < LAN; l++) begin
                  poff_q[l][0] <= va_q[0][l][0];
                  poff_q[l][1] <= va_q[0][l][1];
                  // F5: an already-indexed pointer keeps its
                  // descriptor element through a re-chain
                  poff_q[l][2] <= va_q[0][l][2];
                  poff_q[l][3] <= va_q[0][l][3];
                end
                ctag_q <= va_q[0][0][1];
                // a pointer an earlier chain produced (word3 bit18) is
                // already inside one block: an array there is data
                cder_q <= va_q[0][0][3][18];
                // re-chaining a row-major matrix / column pointer keeps
                // its layout state and stride
                crm_q <= va_q[0][0][3][16];
                cvs_q <= va_q[0][0][3][17];
                cmstride_q <= (va_q[0][0][3][16] || va_q[0][0][3][17])
                              ? va_q[0][0][3][15:0] : '0;
                if (wc_q > 16'd4) begin
                  st_q <= W_IR0;
                end else begin
                  wb_q <= va_q[0]; st_q <= W_WB;
                end
              end
              68: st_q <= W_AL0;
              // composites
              79: begin                            // VectorShuffle
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++) begin
                    wb_q[l][c] <=
                      (c >= ncomp_q || ops_q[4 + c] == 32'hFFFF_FFFF)
                      ? 32'h0
                      : (ops_q[4 + c][2] ? va_q[1][l][ops_q[4+c][1:0]]
                                         : va_q[0][l][ops_q[4+c][1:0]]);
                  end
                st_q <= W_WB;
              end
              81: begin                            // CompositeExtract
                unique case (ot_kind_q)
                  APU_SH_TK_STRUCT, APU_SH_TK_ARRAY: begin
                    aw_ty_q <= vty_q[0]; aw_off_q <= '0;
                    aw_k_q <= 6'd3; aw_ins_q <= 1'b0;
                    st_q <= W_AW0;
                  end
                  APU_SH_TK_MAT: begin
                    unique case ({ops_q[3][1:0], ot_comps_q})
                      {2'd0, 3'd0}, {2'd0, 3'd1}, {2'd0, 3'd2}, {2'd0, 3'd3},
                      {2'd0, 3'd4}, {2'd0, 3'd5}, {2'd0, 3'd6}, {2'd0, 3'd7},
                      {2'd1, 3'd0}, {2'd2, 3'd0}, {2'd3, 3'd0}: mrd_q <= '0;
                      {2'd1, 3'd1}: mrd_q <= RI'(4'd1);
                      {2'd1, 3'd2}, {2'd2, 3'd1}: mrd_q <= RI'(4'd2);
                      {2'd1, 3'd3}, {2'd3, 3'd1}: mrd_q <= RI'(4'd3);
                      {2'd1, 3'd4}, {2'd2, 3'd2}: mrd_q <= RI'(4'd4);
                      {2'd1, 3'd5}: mrd_q <= RI'(4'd5);
                      {2'd1, 3'd6}, {2'd2, 3'd3}, {2'd3, 3'd2}: mrd_q <= RI'(4'd6);
                      {2'd1, 3'd7}: mrd_q <= RI'(4'd7);
                      {2'd2, 3'd4}: mrd_q <= RI'(4'd8);
                      {2'd3, 3'd3}: mrd_q <= RI'(4'd9);
                      {2'd2, 3'd5}: mrd_q <= RI'(4'd10);
                      {2'd2, 3'd6}, {2'd3, 3'd4}: mrd_q <= RI'(4'd12);
                      {2'd2, 3'd7}: mrd_q <= RI'(4'd14);
                      {2'd3, 3'd5}: mrd_q <= RI'(4'd15);
                      {2'd3, 3'd6}: mrd_q <= RI'(5'd18);
                      default:      mrd_q <= RI'(5'd21);
                    endcase
                    st_q <= W_XC0;
                  end
                  default: begin
                    for (int l = 0; l < LAN; l++) begin
                      unique case (ops_q[3][1:0])
                        2'd0: wb_q[l][0] <= va_q[0][l][0];
                        2'd1: wb_q[l][0] <= va_q[0][l][1];
                        2'd2: wb_q[l][0] <= va_q[0][l][2];
                        default: wb_q[l][0] <= va_q[0][l][3];
                      endcase
                    end
                    st_q <= W_WB;
                  end
                endcase
              end
              82: if (f_isagg(rkind_q)) begin      // CompositeInsert
                // copy the whole composite (slot 1), then walk the
                // literals and move the object (slot 0) in
                ag_lw_q <= rlw_q; ag_row_q <= '0;
                ac_s_q <= 1'b1; ac_ret_q <= W_AW0;
                aw_ty_q <= ops_q[0][9:0]; aw_off_q <= '0;
                aw_k_q <= 6'd4; aw_ins_q <= 1'b1;
                st_q <= (rlw_q == 16'h0) ? W_NEXT : W_AC0;
              end else begin
                wb_q <= va_q[1];
                for (int l = 0; l < LAN; l++)
                  wb_q[l][ops_q[4][1:0]] <= va_q[0][l][0];
                st_q <= W_WB;
              end
              // -------------------- G3a-i ---------------------------
              1:   begin wb_q <= '0;      st_q <= W_WB; end  // Undef
              // CopyObject / CopyLogical.  A struct / array value is its
              // logical word image, 4 words per RF row, and two layouts
              // of one logical type share that image — so both opcodes
              // copy every row (W_AC0/W_AC1).
              83,400: begin
                if (f_isagg(rkind_q)) begin
                  ag_lw_q <= rlw_q; ag_row_q <= '0;
                  ac_s_q <= 1'b0; ac_ret_q <= W_NEXT; ph_row_q <= '0;
                  st_q <= (rlw_q == 16'h0) ? W_NEXT : W_AC0;
                end else begin
                  wb_q <= va_q[0]; st_q <= W_WB;
                end
              end
              // Any/All/IsNan/IsInf + BitReverse/BitCount — int_alu
              204,205:
                   begin wb_q <= int_alu;
                          wbm_q <= 4'((4'b1 << wbm_res) - 1);
                          st_q <= W_WB; end
              201,202,203: begin
                bf_go_q <= '1;
                wbm_q   <= 4'((4'b1 << wbm_res) - 1);
                st_q    <= W_BF0;
              end
              // {lo,hi} struct results pack flat-interleaved word
              // pairs (4/row): a 2-word scalar result needs comps 0-1
              // of row 0 — wbm must cover rsz/4 flat words, and the
              // second row (comps 2/3 pairs in int_alu2) is written
              // only when the result image actually spans two rows.
              149,150,151,152: begin
                wb_q <= int_alu;
                wb2_q <= (rsz_q > 16'd16);
                wbm_q <= (rsz_q > 16'd16) ? 4'hF
                       : 4'((4'b1 << (rsz_q >> 2)) - 1);
                st_q <= W_WB;
              end
              77:  begin                       // VectorExtractDynamic
                for (int l = 0; l < LAN; l++)
                  wb_q[l][0] <= va_q[0][l][va_q[1][l][0][1:0]];
                st_q <= W_WB;
              end
              78:  begin                       // VectorInsertDynamic
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++)
                    wb_q[l][c] <=
                      (c == 32'(va_q[2][l][0][1:0])) ? va_q[1][l][0]
                                                     : va_q[0][l][c];
                st_q <= W_WB;
              end
              // FRem/FMod: q = a/b (div), q' = i2f(f2i(q, RTZ|RDN)),
              // r = a - q'*b — mirrors the model's fdiv→int→fsub order
              140,141: unique case (xq_q)
                0: jset(1, 5'd0, {2'd0, S_V0}, {2'd0, S_V1}, 7'h0,
                        1, 0, W_XCNT);
                1: jset(2, {1'b0, (opc_q == 16'd140)
                             ? fpnew_pkg::RTZ[2:0]
                             : fpnew_pkg::RDN[2:0], 1'b0},
                        {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);
                2: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                        {2'd0, S_T1}, 7'h0, 7'h0, 2, 0, W_XCNT);
                3: jset(0, 5'd2, {2'd0, S_V1}, {2'd0, S_T1},
                        {2'd0, S_ZERO}, 2, 0, W_XCNT);
                default:
                  jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                       {2'd0, S_T1}, 0, 0, W_WB);
              endcase
              // ---- G3a-i atomics: lane-serial RMW through the LSU ---
              // W_LS0 resolves the pointer word's storage class;
              // SSBO goes through the descriptor path + W_ATx RMW,
              // Workgroup through W_ATSx on the slab port.
              227,228,229,230,232,233,234,235,236,237,238,239,240,
              241,242: begin
                at_op_q <= opc_q;
                ls_store_q <= (opc_q == 16'd228);   // AtomicStore only
                ls_atom_q <= 1'b1;
                ls_ps_q <= 1'b0; ls_tsrc_q <= 1'b0; ls_wbb_q <= 1'b0;
                ls_mat_q <= 1'b0; ls_dyn_q <= 1'b0;
                lcc_q <= '0; lrc_q <= '0;
                // 64-bit detect: result-type size for result atomics,
                // stored-value type size for AtomicStore (no result).
                at_64_q <= (opc_q == 16'd228) ? (ot_sz_q == 16'd8)
                                            : (rsz_q == 16'd8);
                // a 64-bit result commits two RF words; ncomp stays 1 so
                // each lane runs one indivisible RMW pass.
                if (opc_q != 16'd228 && rsz_q == 16'd8)
                  wbm_q <= 4'b0011;
                ncomp_q <= 5'd1;                    // one word/lane
                ls_comp_q <= '0; ls_lane_q <= '0;
                st_q <= W_LS0;
              end
              // Whole-quad serialization spans both boundaries. No other
              // primitive in this work record may issue until W_EOW.
              5364,5365: begin
                if (!OrderedQuadsEn || !pixel_ordered_q || wc_q != 1 ||
                    interlock_held_q != (opc_q == 5365)) begin
                  st_q <= W_OPERAND_FAULT;
                end else begin
                  interlock_held_q <= opc_q == 5364;
                  lb_v_q <= 1'b0;
                  txc_v_q <= '0;
                  st_q <= W_NEXT;
                end
              end
              // DemoteToHelper: dead lane — keeps executing (registers
              // feed quad derivatives), side effects suppressed
              5380: begin
                dead_q[wave_q] <= dead_q[wave_q] | act_w;
                st_q <= W_NEXT;
              end
              5381: begin                          // IsHelperInvocation
                for (int l = 0; l < LAN; l++)
                  wb_q[l][0] <= {31'h0, hlp_w[l] | dead_q[wave_q][l]};
                st_q <= W_WB;
              end
              57:  st_q <= W_FN0;                  // OpFunctionCall
              254: st_q <= W_FR0;                  // OpReturnValue
              // §7c flow — evaluated by the reconvergence engine
              246,247,248,249,250,251,253,56,255,252,4416:
                   st_q <= W_CF0;
              224: begin                           // OpControlBarrier:
                wbar_q[wave_q] <= 1'b1;            // wave parks; the
                nbar_q <= nbar_q + 1;              // scheduler releases
                pc_q[wave_q] <= pc_q[wave_q] + wc_q; // when all arrive
                insns_q <= insns_q + 1;
                if (budget_exceeded_w) begin
                  done_code_q <= APU_SH_DONE_BUDGET;
                  fl_pc_q <= pc_q[wave_q];
                  fl_wave_q <= {8'h0, wave_q};
                  st_q <= W_DONE;
                end else st_q <= W_SCHED;
              end
              225: begin                           // OpMemoryBarrier:
                nmem_q <= nmem_q + 1;              // no-op, recorded
                st_q <= W_NEXT;
              end
              245: st_q <= W_PH0;                  // OpPhi
              // matrix ops — lane micro-sequences over the OpDot fold
              84,143,144,145,146,147: begin
                mi_q <= '0; mph_q <= '0; st_q <= W_MS0;
              end
              // Function/Parameter/Nop/Variable — the W_IW init walk
              // already wrote every variable's pointer register, so
              // OpVariable in the body only advances the program
              // counter; the callee's OpFunction preamble and its
              // parameter records are just pc advances.
              54,55,59,0: st_q <= W_NEXT;
              // GLSL.std.450 — xnum_q = ext inst, xq_q = step
              12: begin
                unique case (xnum_q)
                  4,5,6,7,38,39,41,42,44,45: begin
                    wb_q <= int_alu; st_q <= W_WB;
                  end
                  // floor/round family: F2I(rnd)→t0, I2F→t1, guard→wb
                  8,9,3,1,2: unique case (xq_q)
                    0: begin
                      ret_q <= W_XCNT;
                      // F2I/I2F intermediate is signed (mod=0):
                      // negative inputs must survive to the guard
                      unique case (xnum_q)
                        8: jset(2, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                                {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                        9: jset(2, {1'b0, fpnew_pkg::RUP[2:0], 1'b0},
                                {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                        3: jset(2, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                                {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                        1: jset(2, {1'b0, fpnew_pkg::RMM[2:0], 1'b0},
                                {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                        default:
                          jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                               {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                      endcase
                    end
                    1: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);
                    default: begin
                      // |x| >= 2^31 (exp >= 158) or NaN → integral
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          wb_q[l][c] <= fract_pass_q[l][c] ? va_q[0][l][c] : t1_q[l][c];
                      st_q <= W_WB;
                    end
                  endcase
                  10: unique case (xq_q)           // Fract = x - floor(x)
                    0: jset(2, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                            {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                    1: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);
                    2: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          t1_q[l][c] <= fract_pass_q[l][c] ? va_q[0][l][c] : t1_q[l][c];
                      st_q <= W_XCNT;
                    end
                    default:
                      jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                           {2'd0, S_T1}, 0, 0, W_WB);
                  endcase
                  31: jset(1, 5'd1, {2'd0, S_V0}, 7'h0, 7'h0, 0, 0,
                           W_WB);                               // Sqrt
                  32: unique case (xq_q)                         // IvtSqrt
                    0: jset(1, 5'd1, {2'd0, S_V0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);
                    default:
                      jset(1, 5'd0, {2'd0, S_ONE}, {2'd0, S_T0}, 7'h0,
                           0, 0, W_WB);
                  endcase
                  // fpnew_noncomp MINMAX: rnd RNE=MIN, RTZ=MAX
                  37: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                           {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                           W_WB);                                // FMin
                  40: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                           {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 0, 0,
                           W_WB);                                // FMax
                  43: unique case (xq_q)                         // FClamp
                    0: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},  // max
                            {2'd0, S_V0}, {2'd0, S_V1}, 7'h0, 1, 0,
                            W_XCNT);
                    default:
                      jset(3, {1'b0, 3'b000, 1'b1},                // min
                           {2'd0, S_T0}, {2'd0, S_V2}, 7'h0, 0, 0,
                           W_WB);
                  endcase
                  46: unique case (xq_q)                         // FMix
                    // lavapipe nir_lower_flrp strict form:
                    // x*(1-t) + y*t (mul,mul,add — ffma is lowered)
                    0: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_ONE},
                            {2'd0, S_V2}, 1, 0, W_XCNT);         // 1-t → t0
                    1: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_T0},
                            {2'd0, S_ZERO}, 2, 0, W_XCNT);       // x(1-t) → t1
                    2: jset(0, 5'd2, {2'd0, S_V1}, {2'd0, S_V2},
                            {2'd0, S_ZERO}, 3, 0, W_XCNT);       // yt → t2
                    default:
                      jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_T1},
                           {2'd0, S_T2}, 0, 0, W_WB);            // t1+t2
                  endcase
                  48: unique case (xq_q)                         // Step
                    0: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                            {2'd0, S_V1}, {2'd0, S_V0}, 7'h0, 1, 0,
                            W_XCNT);                             // x<edge
                    default: begin
                      wb_q <= int_alu; st_q <= W_WB;             // 0/1.0
                    end
                  endcase
                  49: unique case (xq_q)                         // SmoothSt
                    // lavapipe nir_smoothstep (ffma lowered):
                    // t = fsat((x-e0)/(e1-e0));
                    // r = t * (t * fadd(fmul(-2,t), 3))
                    0: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V2},
                            {2'd0, S_V0}, 1, 0, W_XCNT);         // x-e0 → t0
                    1: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V1},
                            {2'd0, S_V0}, 2, 0, W_XCNT);         // e1-e0 → t1
                    2: jset(1, 5'd0, {2'd0, S_T0}, {2'd0, S_T1}, 7'h0,
                            1, 0, W_XCNT);                       // t → t0
                    3: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                            {2'd0, S_T0}, {2'd0, S_ZERO}, 7'h0, 2, 0,
                            W_XCNT);                             // max(t,0) → t1
                    4: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T1}, {2'd0, S_ONE}, 7'h0, 2, 0,
                            W_XCNT);                             // min(t,1) → t1
                    5: jset(0, 5'd2, {2'd0, S_NEG2}, {2'd0, S_T1},
                            {2'd0, S_ZERO}, 3, 0, W_XCNT);       // -2t → t2
                    6: jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_THREE},
                            {2'd0, S_T2}, 1, 0, W_XCNT);         // 3-2t → t0
                    7: jset(0, 5'd2, {2'd0, S_T1}, {2'd0, S_T0},
                            {2'd0, S_ZERO}, 3, 0, W_XCNT);       // t(3-2t) → t2
                    default:
                      jset(0, 5'd2, {2'd0, S_T1}, {2'd0, S_T2},
                           {2'd0, S_ZERO}, 0, 0, W_WB);          // t·(t(3-2t))
                  endcase
                  50: unique case (xq_q)                         // Fma
                    // lavapipe lowers ffma to fmul+fadd
                    0: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V1},
                            {2'd0, S_ZERO}, 1, 0, W_XCNT);       // a*b → t0
                    default:
                      jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_T0},
                           {2'd0, S_V2}, 0, 0, W_WB);            // t0+c
                  endcase
                  66: unique case (xq_q)                         // Length
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V0},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);   // m_c → t1
                    end
                    1: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    default:
                      jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 0, 0,
                           W_WB);
                  endcase
                  67: unique case (xq_q)                         // Distance
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                           {2'd0, S_V1}, 1, 0, W_XCNT);          // a-b → t0
                    end
                    1: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T0},
                            {2'd0, S_ZERO}, 2, 0, W_XCNT);   // m_c → t1
                    2: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    default:
                      jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 0, 0,
                           W_WB);
                  endcase
                  68: unique case (xq_q)                         // Cross
                    // t0 = {a1b2, a2b0, a0b1}; t1 = {a2b1, a0b2, a1b0}
                    0: begin ccc_q <= 0;
                      ncomp_q <= 4'd1;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 1, 0, W_XCNT, 1'b1, 1'b0,
                           2'd1, 2'd2); end
                    1: begin ccc_q <= 1;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 1, 0, W_XCNT, 1'b1, 1'b0,
                           2'd2, 2'd0); end
                    2: begin ccc_q <= 2;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 1, 0, W_XCNT, 1'b1, 1'b0,
                           2'd0, 2'd1); end
                    3: begin ccc_q <= 0;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT, 1'b1, 1'b0,
                           2'd2, 2'd1); end
                    4: begin ccc_q <= 1;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT, 1'b1, 1'b0,
                           2'd0, 2'd2); end
                    5: begin ccc_q <= 2;
                      jset(0, 5'd2, {2'd3, S_V0}, {2'd3, S_V1},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT, 1'b1, 1'b0,
                           2'd1, 2'd0); end
                    default: begin
                      ncomp_q <= 4'd3;
                      jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_T0},
                           {2'd0, S_T1}, 0, 0, W_WB);
                    end
                  endcase
                  69: unique case (xq_q)                         // Normalize
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V0},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);   // m_c → t1
                    end
                    1: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    2: jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);                             // √dot
                    3: jset(1, 5'd0, {2'd0, S_ONE}, {2'd0, S_T0},
                            7'h0, 1, 0, W_XCNT);                 // 1/√dot
                    default: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V0}, {2'd1, S_T0},
                           {2'd0, S_ZERO}, 0, 0, W_WB);
                    end
                  endcase
                  // ---- G3a-i --------------------------------------
                  // Determinant / MatrixInverse: operand matrix staged
                  // into dtm_q (W_DM0/1), then the generated cofactor
                  // micro-program DM_PROG runs on the scalar units;
                  // inverse columns flush from dres_q via W_DMF.
                  33, 34: begin
                    dmph_q <= 1'b0; dmcol_q <= '0;
                    unique case (ot_cols_q)
                      3'd1: begin
                        if (xnum_q[0]) begin           // 33: mat1 det = m00
                          for (int l = 0; l < LAN; l++)
                            wb_q[l][0] <= va_q[0][l][0];
                          st_q <= W_WB;
                        end else begin                 // 34: inv = 1/m00
                          ncomp_q <= 5'd1;
                          jset(1, 5'd0, {2'd1, S_ONE}, {2'd1, S_V0},
                               7'h0, 0, 0, W_WB);
                        end
                      end
                      3'd2: begin
                        dmp_q <= xnum_q[0] ? 9'(DM_DET2) : 9'(DM_INV2);
                        st_q  <= W_DM0;
                      end
                      3'd3: begin
                        dmp_q <= xnum_q[0] ? 9'(DM_DET3) : 9'(DM_INV3);
                        st_q  <= W_DM0;
                      end
                      3'd4: begin
                        dmp_q <= xnum_q[0] ? 9'(DM_DET4) : 9'(DM_INV4);
                        st_q  <= W_DM0;
                      end
                      default: begin
                        done_code_q <= APU_SH_DONE_FAULT;
                        fl_pc_q <= pc_q[wave_q];
                        fl_wave_q <= {8'h0, wave_q};
                        st_q <= W_DONE;
                      end
                    endcase
                  end
                  // Modf: frac → wb result, ipart → *va1 (LSU, t1)
                  35: unique case (xq_q)
                    0: jset(2, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                            {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                    1: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);
                    2: begin                      // ip → t1
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          t1_q[l][c] <= fract_pass_q[l][c] ? va_q[0][l][c] : t1_q[l][c];
                      st_q <= W_XCNT;
                    end
                    3: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                            {2'd0, S_T1}, 0, 0, W_XCNT);   // fr → wb
                    default: begin                 // store ip = t1
                      ls_store_q <= 1'b1; ls_ps_q <= 1'b1;
                      ls_tsrc_q <= 1'b1; ls_wbb_q <= 1'b1;
                      ls_atom_q <= 1'b0; ls_mat_q <= 1'b0;
                      ls_vec_q <= 1'b0;
                      ls_dyn_q <= 1'b0;
                      ls_lane_q <= '0; ls_comp_q <= '0;
                      st_q <= W_LS0;
                    end
                  endcase
                  // ModfStruct: flat {frac(nc), ipart(nc)} rows
                  36: unique case (xq_q)
                    0: jset(2, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                            {2'd0, S_V0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                    1: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_XCNT);
                    2: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++) begin
                          t1_q[l][c] <= fract_pass_q[l][c] ? va_q[0][l][c] : t1_q[l][c];
                          t2_q[l][c] <= t1_q[l][c];
                        end
                      st_q <= W_XCNT;
                    end
                    3: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          t2_q[l][c] <= fract_pass_q[l][c] ? va_q[0][l][c] : t1_q[l][c];
                      jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_V0},
                           {2'd0, S_T1}, 0, 0, W_XCNT);    // fr → wb
                    end
                    // member1 packs flat at word offset m0 = member0's
                    // comp count; when the struct image fits one row
                    // it merges into wb_q here, else row+1 via wb2.
                    default: begin
                      if (rsz_q <= 16'd16)
                        for (int l = 0; l < LAN; l++)
                          for (int c = 0; c < VEC; c++)
                            if (5'(f_nc(ot_comps_q)) + 5'(c) < 5'd4)
                              wb_q[l][f_nc(ot_comps_q) + c] <=
                                t2_q[l][c];
                      wb2_q <= (rsz_q > 16'd16);
                      wbm_q <= (rsz_q > 16'd16) ? 4'hF
                             : 4'((4'b1 << (rsz_q >> 2)) - 1);
                      st_q <= W_WB;
                    end
                  endcase
                  // Frexp: frac → wb, exp → *va1 (int bits, LSU t1)
                  51: unique case (xq_q)
                    0: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++) begin
                          t0_q[l][c] <= (va_q[0][l][c][30:23] == 8'h0 || va_q[0][l][c][30:23] == 8'hFF)
                            ? va_q[0][l][c]
                            : ((va_q[0][l][c] & 32'h807F_FFFF) | 32'h3F00_0000);
                          t1_q[l][c] <= (va_q[0][l][c][30:23] == 8'h0 || va_q[0][l][c][30:23] == 8'hFF)
                            ? 32'h0 : ({24'h0, va_q[0][l][c][30:23]} - 32'd126);
                        end
                      st_q <= W_XCNT;
                    end
                    1: begin                      // frac → wb
                      wb_q <= t0_q;
                      ls_store_q <= 1'b1; ls_ps_q <= 1'b1;
                      ls_tsrc_q <= 1'b1; ls_wbb_q <= 1'b1;
                      ls_atom_q <= 1'b0; ls_mat_q <= 1'b0;
                      ls_vec_q <= 1'b0;
                      ls_dyn_q <= 1'b0;
                      ls_lane_q <= '0; ls_comp_q <= '0;
                      st_q <= W_LS0;
                    end
                    default: st_q <= W_LS0;       // unreachable
                  endcase
                  // FrexpStruct: flat {frac(nc), exp(nc)} rows
                  52: unique case (xq_q)
                    0: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++) begin
                          wb_q[l][c] <= (va_q[0][l][c][30:23] == 8'h0 || va_q[0][l][c][30:23] == 8'hFF)
                            ? va_q[0][l][c]
                            : ((va_q[0][l][c] & 32'h807F_FFFF) | 32'h3F00_0000);
                          t2_q[l][c] <= (va_q[0][l][c][30:23] == 8'h0 || va_q[0][l][c][30:23] == 8'hFF)
                            ? 32'h0 : ({24'h0, va_q[0][l][c][30:23]} - 32'd126);
                        end
                      st_q <= W_XCNT;
                    end
                    // member1 packs flat at word offset m0 = member0's
                    // comp count; when the struct image fits one row
                    // it merges into wb_q here, else row+1 via wb2.
                    default: begin
                      if (rsz_q <= 16'd16)
                        for (int l = 0; l < LAN; l++)
                          for (int c = 0; c < VEC; c++)
                            if (5'(f_nc(ot_comps_q)) + 5'(c) < 5'd4)
                              wb_q[l][f_nc(ot_comps_q) + c] <=
                                t2_q[l][c];
                      wb2_q <= (rsz_q > 16'd16);
                      wbm_q <= (rsz_q > 16'd16) ? 4'hF
                             : 4'((4'b1 << (rsz_q >> 2)) - 1);
                      st_q <= W_WB;
                    end
                  endcase
                  53: begin                        // Ldexp (comb)
                    for (int l = 0; l < LAN; l++)
                      for (int c = 0; c < VEC; c++)
                        wb_q[l][c] <= f_ldexp(va_q[0][l][c],
                                              va_q[1][l][c]);
                    st_q <= W_WB;
                  end
                  // Pack{S,U}norm{4x8,2x16} / PackHalf2x16:
                  // clamp → *scale → f2i(RNE) → field fold
                  54, 55, 56, 57: unique case (xq_q)
                    0: begin
                      ncomp_q <= (xnum_q < 7'd56) ? 5'd4 : 5'd2;
                      unique case (xnum_q[1:0])
                        2'd2: xk_q <= 32'h42FE_0000; // 54
                        2'd3: xk_q <= 32'h437F_0000; // 55
                        2'd0: xk_q <= 32'h46FF_FE00; // 56
                        default: xk_q <= 32'h477F_FF00; // 57
                      endcase
                      jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                           {2'd0, S_V0},
                           !xnum_q[0] ? {2'd0, S_NEG1} : {2'd0, S_ZERO},
                           7'h0, 1, 0, W_XCNT);         // max(x,lo)
                    end
                    1: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, {2'd0, S_ONE}, 7'h0,
                            1, 0, W_XCNT);              // min(t,1)
                    2: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_XK},
                            {2'd0, S_ZERO}, 1, 0, W_XCNT); // *scale
                    3: jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                            {2'd0, S_T0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                    default: begin                   // fold fields
                      for (int l = 0; l < LAN; l++) wb_q[l][0] <= pk_fold_w[l];
                      st_q <= W_WB;
                    end
                  endcase
                  58: begin                        // PackHalf2x16
                    for (int l = 0; l < LAN; l++)
                      wb_q[l][0] <= {16'(f_f32_f16(va_q[0][l][1])), f_f32_f16(va_q[0][l][0])};
                    st_q <= W_WB;
                  end
                  // UnpackSnorm/Unorm2x16,4x8 / UnpackHalf2x16
                  62: begin
                    for (int l = 0; l < LAN; l++) begin
                      wb_q[l][0] <= f_f16_f32(va_q[0][l][0][15:0]);
                      wb_q[l][1] <= f_f16_f32(va_q[0][l][0][31:16]);
                    end
                    st_q <= W_WB;
                  end
                  60, 61, 63, 64: unique case (xq_q)
                    0: begin                       // extract + sext
                      ncomp_q <= (xnum_q[6:1] == 6'd30) ? 5'd2 : 5'd4;
                      unique case (xnum_q[2:0])
                        3'd4: xk_q <= 32'h46FF_FE00; // 60
                        3'd5: xk_q <= 32'h477F_FF00; // 61
                        3'd7: xk_q <= 32'h42FE_0000; // 63
                        default: xk_q <= 32'h437F_0000; // 64
                      endcase
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++) t0_q[l][c] <= unpk_t0_w[l][c];
                      st_q <= W_XCNT;
                    end
                    1: jset(2, {(xnum_q == 7'd61 || xnum_q == 7'd64),
                               fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, 7'h0, 7'h0, 1, 0, W_XCNT);
                    2: jset(1, 5'd0, {2'd0, S_T0}, {2'd0, S_XK},
                            7'h0, 1, 0, W_XCNT);      // /scale → t0
                    3: begin
                      if (xnum_q == 7'd60 || xnum_q == 7'd63)
                        jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                             {2'd0, S_T0}, {2'd0, S_NEG1}, 7'h0,
                             1, 0, W_XCNT);           // max(t,-1)
                      else begin
                        wb_q <= t0_q; st_q <= W_WB;
                      end
                    end
                    4: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, {2'd0, S_ONE}, 7'h0,
                            1, 0, W_XCNT);              // min(t,1)
                    default: begin wb_q <= t0_q; st_q <= W_WB; end
                  endcase
                  // FaceForward(N,I,Nref) = (dot(Nref,I) < 0) ? N : -N
                  70: unique case (xq_q)
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V1}, {2'd0, S_V2},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);  // m_c → t1
                    end
                    1: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    2: begin
                      ncomp_q <= 5'd1;
                      jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                           {2'd0, S_T0}, {2'd0, S_ZERO}, 7'h0,
                           0, 0, W_XCNT);          // d<0 → wb[0]
                    end
                    default: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          wb_q[l][c] <= wb0_nz_q[l]
                                        ? va_q[0][l][c]
                                        : va_q[0][l][c] ^ 32'h8000_0000;
                      st_q <= W_WB;
                    end
                  endcase
                  // Reflect(I,N) = I - 2*dot(I,N)*N
                  71: unique case (xq_q)
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V1},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);  // m_c → t1
                    end
                    1: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    2: begin
                      ncomp_q <= 5'd1;
                      jset(0, 5'd2, {2'd1, S_TWO}, {2'd1, S_T0},
                           {2'd1, S_ZERO}, 3, 0, W_XCNT);  // 2d → t2
                    end
                    default: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd3, {2'd0, S_V1}, {2'd1, S_T2},
                           {2'd0, S_V0}, 0, 0, W_WB, 1'b0, 1'b0,
                           2'd0, 2'd0, 2'd0, 1'b1);   // I - N*2d
                    end
                  endcase
                  // Refract(I,N,eta): k = 1 - e²(1-d²); k<0 → 0;
                  // r = e·I - (e·d + √k)·N
                  72: unique case (xq_q)
                    0: begin
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_V1},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);  // m_c → t1
                    end
                    1: jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                            {2'd0, S_T0}, 1, 1, W_XCNT, 1'b0, 1'b1);
                    2: begin                            // d² → t1
                      ncomp_q <= 5'd1;
                      jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T0},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);
                    end
                    3: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_ONE},
                            {2'd0, S_T1}, 3, 0, W_XCNT);  // 1-d² → t2
                    4: jset(0, 5'd2, {2'd1, S_V2}, {2'd1, S_V2},
                            {2'd1, S_ZERO}, 2, 0, W_XCNT);  // e² → t1
                    5: jset(0, 5'd3, {2'd0, S_T1}, {2'd0, S_T2},
                            {2'd0, S_ONE}, 3, 0, W_XCNT,
                            1'b0, 1'b0, 2'd0, 2'd0, 2'd0, 1'b1);
                                                        // k=1-e²t2 → t2
                    6: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b0},
                            {2'd0, S_T2}, {2'd0, S_ZERO}, 7'h0,
                            0, 0, W_XCNT);          // k<0 → wb[0]
                    7: jset(1, 5'd1, {2'd0, S_T2}, 7'h0, 7'h0,
                            2, 0, W_XCNT);              // √k → t1
                    8: jset(0, 5'd2, {2'd1, S_V2}, {2'd1, S_T0},
                            {2'd1, S_ZERO}, 3, 0, W_XCNT);  // e·d → t2
                    9: jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_T2},
                            {2'd0, S_T1}, 3, 0, W_XCNT);   // co → t2
                    10: begin                         // e·I → t1
                      ncomp_q <= 4'(ot_comps_q);
                      jset(0, 5'd2, {2'd1, S_V2}, {2'd0, S_V0},
                           {2'd0, S_ZERO}, 2, 0, W_XCNT);
                    end
                    11: jset(0, 5'd2, {2'd1, S_T2}, {2'd0, S_V1},
                             {2'd0, S_ZERO}, 1, 0, W_XCNT); // co·N → t0
                    12: jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_T1},
                             {2'd0, S_T0}, 3, 0, W_XCNT);  // r → t2
                    default: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          wb_q[l][c] <= wb0_nz_q[l]
                                        ? 32'h0 : t2_q[l][c];
                      st_q <= W_WB;
                    end
                  endcase
                  73, 74, 75: begin
                    ialu_go_q <= '1;
                    wbm_q     <= 4'((4'b1 << wbm_res) - 1);
                    st_q      <= W_IALU0;
                  end
                  // NMin / NMax: fpnew MINMAX is already NaN-
                  // suppressing (single NaN → the other operand; both
                  // NaN → canonical qNaN) — exactly the GLSL.std.450
                  // "N" contract; take the unit result as-is
                  79, 80: unique case (xq_q)
                    0: jset(3, {1'b0, (xnum_q == 7'd80)
                                 ? fpnew_pkg::RTZ[2:0]
                                 : fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_V0}, {2'd0, S_V1}, 7'h0,
                            1, 0, W_XCNT);
                    default: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          wb_q[l][c] <= t0_q[l][c];
                      st_q <= W_WB;
                    end
                  endcase
                  // NClamp = NMin(NMax(x,lo),hi) — the same NaN-
                  // suppressing chain lands through t0/t1 verbatim
                  81: unique case (xq_q)
                    0: jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                            {2'd0, S_V0}, {2'd0, S_V1}, 7'h0,
                            1, 0, W_XCNT);               // max → t0
                    1: jset(3, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                            {2'd0, S_T0}, {2'd0, S_V2}, 7'h0,
                            2, 0, W_XCNT);               // min → t1
                    default: begin
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          wb_q[l][c] <= t1_q[l][c];
                      st_q <= W_WB;
                    end
                  endcase
                  // ---- §7d SFU extinst (GLSL.std.450 13..30) --------
                  // Wrappers stage their argument in va0 then tail-
                  // chain into a shared core (xsub 1..4) or call it
                  // (xcall/xret); the xsub=63 epilogue applies the
                  // per-op fixup.  Coefs via S_SFC/dx.
                  13, 14, 15: begin                        // Sin/Cos/Tan
                    xsub_q <= 6'd4; xq_q <= '0; st_q <= W_EX;
                  end
                  18: begin                                // Atan
                    xsub_q <= 6'd3; xq_q <= '0; st_q <= W_EX;
                  end
                  29: begin                                // Exp2
                    xsub_q <= 6'd1; xq_q <= '0; st_q <= W_EX;
                  end
                  30, 28: begin                            // Log2/Log
                    xsub_q <= 6'd2; xq_q <= '0; st_q <= W_EX;
                  end
                  27: unique case (xq_q)                   // Exp
                    0: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_SFC},
                            7'h0, 1, 0, W_XCNT,
                            1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                            4'd0);                         // x·log2e
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd1; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  16: unique case (xq_q)                   // Asin
                    0: jset(0, 5'd3, {2'd0, S_V0}, {2'd0, S_V0},
                            {2'd0, S_ONE}, 1, 0, W_XCNT,
                            1'b0, 1'b0, 2'b0, 2'b0, 2'b0,
                            1'b1, 4'd0);                     // 1−x²
                    1: jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);                         // sqrt
                    2: jset(1, 5'd0, {2'd0, S_V0}, {2'd0, S_T0},
                            7'h0, 1, 0, W_XCNT);             // x/s
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd3; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  17: unique case (xq_q)                   // Acos
                    0: begin
                      dres_q[0] <= va_q[0];                  // stash x
                      st_q <= W_XCNT;
                    end
                    1: jset(0, 5'd3, {2'd0, S_V0}, {2'd0, S_V0},
                            {2'd0, S_ONE}, 1, 0, W_XCNT,
                            1'b0, 1'b0, 2'b0, 2'b0, 2'b0,
                            1'b1, 4'd0);                     // 1−x²
                    2: jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);                         // sqrt
                    3: jset(1, 5'd0, {2'd0, S_T0}, {2'd0, S_V0},
                            7'h0, 1, 0, W_XCNT);             // s/x
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd3; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  25: unique case (xq_q)                   // Atan2
                    0: jset(1, 5'd0, {2'd0, S_V0}, {2'd0, S_V1},
                            7'h0, 1, 0, W_XCNT);             // y/x
                    default: begin
                      dres_q[0] <= va_q[0];                  // stash y
                      va_q[0] <= t0_q;                       // va0 = z
                      xsub_q <= 6'd3; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  26: unique case (xq_q)                   // Pow
                    0: begin
                      dres_q[0] <= va_q[0];                  // stash x
                      xsub_q <= 6'd2; xcall_q <= 1'b1;
                      xret_q <= 5'd1; xret_st_q <= W_EX;
                      xq_q <= '0; st_q <= W_EX;
                    end
                    1: jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_V1},
                            7'h0, 1, 0, W_XCNT);             // y·log2x
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd1; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  19, 20: unique case (xq_q)               // Sinh/Cosh
                    0: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_SFC},
                           7'h0, 1, 0, W_XCNT,
                           1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                           4'd0);                            // x·log2e
                    1: begin
                      va_q[0] <= t0_q;
                      dres_q[0] <= t0_q;                 // stash x·log2e
                      xsub_q <= 6'd1; xcall_q <= 1'b1;
                      xret_q <= 5'd2; xret_st_q <= W_EX;
                      xq_q <= '0; st_q <= W_EX;
                    end
                    2: begin
                      va_q[1] <= t0_q;                       // e^x
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          va_q[0][l][c] <=
                            dres_q[0][l][c] ^ 32'h8000_0000; // −x·log2e
                      xsub_q <= 6'd1; xcall_q <= 1'b1;
                      xret_q <= 5'd3; xret_st_q <= W_EX;
                      xq_q <= '0; st_q <= W_EX;
                    end
                    // e1 − e2 (sinh) / e1 + e2 (cosh) → t2
                    3: jset(0, (xnum_q == 7'd19) ? 5'd1 : 5'd0,
                            7'h0, {2'd0, S_V1}, {2'd0, S_T0}, 3, 0,
                            W_XCNT);
                    default:
                      jset(0, 5'd2, {2'd0, S_T2}, {2'd0, S_HALF},
                           7'h0, 0, 0, W_WB);                // ·½ → wb
                  endcase
                  21: unique case (xq_q)                   // Tanh
                    0: jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_SFC},
                            7'h0, 1, 0, W_XCNT,
                            1'b0, 1'b0, 2'b0, 2'b0, 2'b0, 1'b0,
                            4'd0);                           // 2x·log2e
                    1: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd1; xcall_q <= 1'b1;
                      xret_q <= 5'd2; xret_st_q <= W_EX;
                      xq_q <= '0; st_q <= W_EX;
                    end
                    2: jset(0, 5'd1, 7'h0, {2'd0, S_T0},
                            {2'd0, S_ONE}, 2, 0, W_XCNT);    // u−1 → t1
                    3: jset(0, 5'd0, 7'h0, {2'd0, S_T0},
                            {2'd0, S_ONE}, 3, 0, W_XCNT);    // u+1 → t2
                    default:
                      jset(1, 5'd0, {2'd0, S_T1}, {2'd0, S_T2},
                           7'h0, 0, 0, W_WB);                // n/d → wb
                  endcase
                  22: unique case (xq_q)                   // Asinh
                    0: jset(0, 5'd3, {2'd0, S_V0}, {2'd0, S_V0},
                            {2'd0, S_ONE}, 1, 0, W_XCNT);    // x²+1
                    1: jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);                         // sqrt
                    2: jset(0, 5'd0, 7'h0, {2'd0, S_T0},
                            {2'd0, S_V0}, 1, 0, W_XCNT);     // s+x
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd2; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  23: unique case (xq_q)                   // Acosh
                    0: jset(0, 5'd3, {2'd0, S_V0}, {2'd0, S_V0},
                            {2'd0, S_NEG1}, 1, 0, W_XCNT);   // x²−1
                    1: jset(1, 5'd1, {2'd0, S_T0}, 7'h0, 7'h0, 1, 0,
                            W_XCNT);                         // sqrt
                    2: jset(0, 5'd0, 7'h0, {2'd0, S_T0},
                            {2'd0, S_V0}, 1, 0, W_XCNT);     // s+x
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd2; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  24: unique case (xq_q)                   // Atanh
                    0: jset(0, 5'd0, 7'h0, {2'd0, S_ONE},
                            {2'd0, S_V0}, 2, 0, W_XCNT);     // 1+x → t1
                    1: jset(0, 5'd1, 7'h0, {2'd0, S_ONE},
                            {2'd0, S_V0}, 3, 0, W_XCNT);     // 1−x → t2
                    2: jset(1, 5'd0, {2'd0, S_T1}, {2'd0, S_T2},
                            7'h0, 1, 0, W_XCNT);             // t1/t2
                    default: begin
                      va_q[0] <= t0_q;
                      xsub_q <= 6'd2; xq_q <= '0; st_q <= W_EX;
                    end
                  endcase
                  default: begin
                    done_code_q <= APU_SH_DONE_FAULT;
                    fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
                    st_q <= W_DONE;
                  end
                endcase
              end
              default: begin
                done_code_q <= APU_SH_DONE_FAULT;
                fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
                st_q <= W_DONE;
              end
            endcase
          end
          // ------------------------------------------- unit handshakes
          // in_valid is held per element until its own accept
          // (ir/rdy handshake); out_valid pulses are latched per
          // element with their result, then the wait exits once every
          // issued element has produced one.
          W_FU0: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (fma_iv[l][c] && fma_ir[l][c]) fu_got_q[l][c] <= 1'b1;
            if (fu_allgot_w) begin fuact_q <= fma_iv | fu_got_q; st_q <= W_FU1; end
          end
          W_FU1: begin                          // fma result wait
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (fma_ov[l][c] && fuact_q[l][c]) begin
                  fu_dn_q[l][c]  <= 1'b1;
                  fu_rc_q[l][c]  <= fma_res[l][c];
                end
            if (&((fu_dn_q | fma_ov) | ~fuact_q)) begin
              if (jdot_q) begin
                for (int l = 0; l < LAN; l++)
                  if (act_w[l] &&
                      (!tx_1lane_q ||
                       4'(l) == {1'b0, ls_lane_q[2:0]}))
                    t0_q[l][0] <= fma_ov[l][0] ? fma_res[l][0]
                                               : fu_rc_q[l][0];
                if (tc_q + 1 >= ncomp_q) begin
                  for (int l = 0; l < LAN; l++)
                    if (act_w[l] &&
                        (!tx_1lane_q ||
                         4'(l) == {1'b0, ls_lane_q[2:0]}))
                      jstore(jdst_q, 4'(l), 3'd0,
                             fma_ov[l][0] ? fma_res[l][0]
                                          : fu_rc_q[l][0]);
                  st_q <= ret_q;
                end else begin
                  tc_q <= tc_q + 1;
                  fu_got_q <= '0; fu_dn_q <= '0;
                  st_q <= W_FU0;
                end
              end else begin
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++)
                    if (act_w[l] && c < ncomp_q &&
                        (!tx_1lane_q ||
                         4'(l) == {1'b0, ls_lane_q[2:0]})) begin
                      jstore(jdst_q, 4'(l),
                             3'(jucc_q ? {1'b0, ccc_q} : 3'(c)),
                             fma_ov[l][c] ? fma_res[l][c]
                                          : fu_rc_q[l][c]);
                    end
                st_q <= ret_q;
              end
            end
          end
          W_DQ0: begin
            // in_ready_o already encodes the unit's IDLE accept gate;
            // holding in_valid until each lane's own accept prevents
            // re-issue while waiting on a slower lane.
            for (int l = 0; l < LAN; l++)
              if (dq_iv[l] && dq_ir[l]) dq_got_q[l] <= 1'b1;
            if (dq_allgot_w) begin dqact_q <= dq_iv | dq_got_q; st_q <= W_DQ1; end
          end
          W_DQ1: begin
            for (int l = 0; l < LAN; l++)
              if (dq_ov[l] && dqact_q[l]) begin
                dq_dn_q[l] <= 1'b1;
                dq_rc_q[l] <= dq_res[l];
              end
            if (&((dq_dn_q | dq_ov) | ~dqact_q)) begin
              for (int l = 0; l < LAN; l++)
                if (act_w[l] &&
                    (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]}))
                  jstore(jdst_q, 4'(l),
                             3'(jucc_q ? {1'b0, ccc_q} : 3'(tc_q)),
                         dq_ov[l] ? dq_res[l] : dq_rc_q[l]);
              if (tc_q + 1 >= ncomp_q) st_q <= ret_q;
              else begin
                tc_q <= tc_q + 1;
                dq_got_q <= '0; dq_dn_q <= '0;
                st_q <= W_DQ0;
              end
            end
          end
          W_CVT0: begin
            for (int l = 0; l < LAN; l++)
              if (cv_iv[l] && cv_ir[l]) cv_got_q[l] <= 1'b1;
            if (cv_allgot_w) begin cvact_q <= cv_iv | cv_got_q; st_q <= W_CVT1; end
          end
          W_CVT1: begin
            for (int l = 0; l < LAN; l++)
              if (cv_ov[l] && cvact_q[l]) begin
                cv_dn_q[l] <= 1'b1;
                cv_rc_q[l] <= cv_res[l];
              end
            if (&((cv_dn_q | cv_ov) | ~cvact_q)) begin
              for (int l = 0; l < LAN; l++)
                if (act_w[l] &&
                    (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]}))
                  jstore(jdst_q, 4'(l),
                             3'(jucc_q ? {1'b0, ccc_q} : 3'(tc_q)),
                         cv_ov[l] ? cv_res[l] : cv_rc_q[l]);
              if (tc_q + 1 >= ncomp_q) st_q <= ret_q;
              else begin
                tc_q <= tc_q + 1;
                cv_got_q <= '0; cv_dn_q <= '0;
                st_q <= W_CVT0;
              end
            end
          end
          W_NC0: begin
            for (int l = 0; l < LAN; l++)
              if (nc_iv[l] && nc_ir[l]) nc_got_q[l] <= 1'b1;
            if (nc_allgot_w) begin ncact_q <= nc_iv | nc_got_q; st_q <= W_NC1; end
          end
          W_NC1: begin
            for (int l = 0; l < LAN; l++)
              if (nc_ov[l] && ncact_q[l]) begin
                nc_dn_q[l] <= 1'b1;
                nc_rc_q[l] <= nc_res[l];
              end
            if (&((nc_dn_q | nc_ov) | ~ncact_q)) begin
              for (int l = 0; l < LAN; l++)
                if (act_w[l] &&
                    (!tx_1lane_q || 4'(l) == {1'b0, ls_lane_q[2:0]})) begin
                  jstore(jdst_q, 4'(l),
                             3'(jucc_q ? {1'b0, ccc_q} : 3'(tc_q)),
                         xop_q[0]
                           ? (nc_ov[l] ? nc_res[l] : nc_rc_q[l])
                           : {31'h0, (nc_ov[l] ? nc_res[l][0]
                                              : nc_rc_q[l][0])});
                end
              if (tc_q + 1 >= ncomp_q) st_q <= ret_q;
              else begin
                tc_q <= tc_q + 1;
                nc_got_q <= '0; nc_dn_q <= '0;
                st_q <= W_NC0;
              end
            end
          end
          // scalar-64 ALU (g6lc_apu_alu64): lane-serial — one shared
          // unit walks active lanes 0..LAN-1.  W_A640 issues
          // (valid_i = state && act_w[lane]); W_A641 collects res_o
          // into the lane's {hi,lo} word pair once out_valid_o fires.
          W_A640: begin
            if (!act_w[a64_lane_q]) begin
              if (a64_lane_q == 3'(LAN - 1)) st_q <= W_WB;
              else a64_lane_q <= a64_lane_q + 3'd1;
            end else if (a64_ir) st_q <= W_A641;
          end
          W_A641: begin
            if (a64_ov) begin
              wb_q[a64_lane_q][0] <= a64_res[31:0];
              wb_q[a64_lane_q][1] <= a64_res[63:32];
              if (a64_lane_q == 3'(LAN - 1)) st_q <= W_WB;
              else begin
                a64_lane_q <= a64_lane_q + 3'd1;
                st_q <= W_A640;
              end
            end
          end
          // int divider: |a|/|b| restoring, dividend held in dv_q
          // (the {r,q} pair shifts left; q accumulates the quotient)
          W_IDIV: begin
            if (dv_init_q) begin
              for (int l = 0; l < LAN; l++) begin
                dv_q_q[l]  <= f_div_abs(va_q[0][l], tc_q[1:0], dv_sg_q);
                dv_d_q[l]  <= f_div_abs(va_q[1][l], tc_q[1:0], dv_sg_q);
                dv_r_q[l]  <= '0;
                dv_as_q[l] <= f_vec4_sign(va_q[0][l], tc_q[1:0]);
                dv_bs_q[l] <= f_vec4_sign(va_q[1][l], tc_q[1:0]);
              end
              dv_init_q <= 1'b0; dv_i_q <= '0;
            end else if (dv_i_q < 32) begin
              for (int l = 0; l < LAN; l++) begin
                dv_r_q[l] <= dv_step_r_w[l];
                dv_q_q[l] <= dv_step_q_w[l];
              end
              dv_i_q <= dv_i_q + 1;
            end else begin
              for (int l = 0; l < LAN; l++) wb_q[l][tc_q] <= dv_fin_res_w[l];
              if (tc_q + 1 >= ncomp_q) st_q <= ret_q;
              else begin
                tc_q <= tc_q + 1; dv_init_q <= 1'b1;
                st_q <= W_IDIV;
              end
            end
          end
          // 11-bit sequential restoring divider for rare non-pow2 workgroup LocalSize
          W_BIDIV: begin
            if (!(bid_i_q < 4'd11) && (bid_ph_q || ly_q == 9'd0))
              st_q <= W_LS0;
          end
          W_XCNT: begin xq_q <= xq_q + 1; st_q <= W_EX; end
          W_XG: begin
            wb_q <= int_alu; st_q <= W_WB;
          end
          // chain index operand resolve (ops_q[3+ck_q])
          W_IR0: st_q <= W_IR1;
          W_IR1: begin
            ir_idx_q <= rm_idx[RI-1:0];
            ir_tag_q <= rm_tag;
            ir_aux_q <= rm_aux;
            st_q <= W_IR2;
          end
          W_IR2: st_q <= W_IR3;
          W_IR3: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                vix_q[l][c] <=
                  (ir_tag_q == APU_SH_RT_CONST)
                  ? ((c == 0 || !(4'(c) < ir_aux_q)) ? const_data_i[31:0] : const_data_i[32 * c +: 32])
                  : rf_rdata[l * 128 +: 32];
            st_q <= W_CHT0;
          end
          W_CHT0: st_q <= W_CHT1;
          W_CHT1: begin
            unique case (ty_kind)
              4'd9: begin                        // struct → member read
                cmb_q <= ty_mbase + 10'(vix_q[0][0]);
                st_q <= W_CHM0;
              end
              4'd7, 4'd8: begin                  // array / runtime array
                unique casez ({ck_q == 4'd0 && !cder_q &&
                               (ctag_q[3:0] == APU_SH_SC_UNIFORM ||
                                ctag_q[3:0] == APU_SH_SC_UNIFORMCONST ||
                                ctag_q[3:0] == APU_SH_SC_SBUF),
                               |ty_stride})
                  2'b1?: begin
                    // §12.3 F5: first index into an array of descriptor
                    // records — selects the record, not a byte offset
                    for (int l = 0; l < LAN; l++)
                      poff_q[l][2] <= vix_q[l][0];
                    cty_q <= ty_elem;
                    if (last_index_w) st_q <= W_CHFIN;
                    else begin
                      ck_q <= ck_q + 1;
                      st_q <= W_IR0;
                    end
                  end
                  2'b01: begin
                    al_st_q <= ty_stride;
                    cty2_q <= ty_elem; st_q <= W_CHX;
                  end
                  default: begin
                    cty2_q <= ty_elem; st_q <= W_CHE0;
                  end
                endcase
              end
              4'd6: begin                        // matrix
                if (crm_q) begin
                  // row-major: column c starts c*4 into each row; the
                  // selected column's components are stride apart
                  al_st_q <= 16'd4;
                  crm_q <= 1'b0; cvs_q <= 1'b1;
                end else
                  // std140 uniform columns are 16 bytes apart
                  al_st_q <= (cmstride_q != 16'h0) ? cmstride_q :
                             (ctag_q[3:0] == APU_SH_SC_UNIFORM) ? 16'd16 :
                             16'(f_nc(ty_comps)) * 4;
                cty2_q <= ty_elem; st_q <= W_CHX;
              end
              4'd5: begin                        // vector
                al_st_q <= (cvs_q && cmstride_q != 16'h0) ? cmstride_q
                                                          : 16'd4;
                cvs_q <= 1'b0;
                cty2_q <= ty_elem; st_q <= W_CHX;
              end
              default: begin                     // scalar/end of chain
                al_st_q <= 16'd4; cty2_q <= cty_q; st_q <= W_CHX;
                crm_q <= 1'b0; cvs_q <= 1'b0;
              end
            endcase
          end
          W_CHM0: st_q <= W_CHM1;
          W_CHM1: begin
            for (int l = 0; l < LAN; l++) begin
              poff_q[l][0] <= poff_q[l][0] + {16'h0, mb_off};
              // dropped member (PointSize/Clip/CullDistance): the
              // chained pointer carries the drop flag; the LSU ignores
              // its stores and reads it back as zero
              if (mb_fl[6])      // APU_SH_MF_DROP bit of the member fl
                poff_q[l][1][31:28] <= APU_SH_VF_DROP;
            end
            cmstride_q <= mb_mst;
            crm_q <= mb_fl[4];                 // RowMajor member
            cvs_q <= 1'b0;
            cty_q <= mb_ty;
            if (last_index_w) st_q <= W_CHFIN;
            else begin ck_q <= ck_q + 1;
              st_q <= W_IR0; end
          end
          W_CHE0: st_q <= W_CHE1;
          W_CHE1: begin                          // elem type → natural size
            al_st_q <= (ty_size != 0) ? ty_size : 16'd4;
            st_q <= W_CHX;
          end
          W_CHX: begin
            for (int l = 0; l < LAN; l++)
              for (int k = 0; k < 8; k++) chx_p_q[l][k] <= chx_p_w[l][k];
            st_q <= W_CHX1;
          end
          W_CHX1: begin
            for (int l = 0; l < LAN; l++) begin
              chx_n0_q[l] <= chx_p_q[l][0] + chx_p_q[l][1];
              chx_n1_q[l] <= chx_p_q[l][2] + chx_p_q[l][3];
              chx_n2_q[l] <= chx_p_q[l][4] + chx_p_q[l][5];
              chx_n3_q[l] <= chx_p_q[l][6] + chx_p_q[l][7];
            end
            st_q <= W_CHX1B;
          end
          W_CHX1B: begin
            for (int l = 0; l < LAN; l++) begin
              chx_lo_q[l] <= chx_n0_q[l] + chx_n1_q[l];
              chx_hi_q[l] <= chx_n2_q[l] + chx_n3_q[l];
            end
            st_q <= W_CHX1C;
          end
          W_CHX1C: begin
            for (int l = 0; l < LAN; l++)
              chx_prod_q[l] <= chx_lo_q[l] + chx_hi_q[l];
            st_q <= W_CHX2;
          end
          W_CHX2: begin
            for (int l = 0; l < LAN; l++)
              poff_q[l][0] <= poff_q[l][0] + chx_prod_q[l];
            cty_q <= cty2_q;
            if (last_index_w) st_q <= W_CHFIN;
            else begin ck_q <= ck_q + 1;
              st_q <= W_IR0; end
          end
          W_CHFIN: begin
            for (int l = 0; l < LAN; l++) begin
              wb_q[l][0] <= poff_q[l][0];
              wb_q[l][1] <= poff_q[l][1];
              // F5: comp2 carries the descriptor element index
              wb_q[l][2] <= poff_q[l][2];
              // word 3 carries MatrixStride so the later OpLoad
              // (a new instruction, cmstride cleared) still spaces
              // columns.  Zero when the member has no MatrixStride.
              // [31:24] binding hi, [18] derived pointer (set by every
              // chain), [17] row-major column vector, [16] row-major
              // matrix, [15:0] MatrixStride
              wb_q[l][3] <= {poff_q[l][3][31:24], 5'h0, 1'b1, cvs_q, crm_q,
                             cmstride_q};
            end
            wbm_q <= 4'b1111;
            st_q <= W_WB;
          end
          // OpArrayLength: ptr → struct → member(off, mtype) → stride;
          // F5: the buffer extent comes from the memory-resident
          // record selected by the pointer's descriptor index
          W_AL0: begin
            // type query for the pointer's element type is issued
            // here; W_AL0W samples it on the next cycle
            st_q <= W_AL0W;
          end
          W_AL0W: begin
// pragma translate_off
`ifndef SYNTHESIS
            if ($test$plusargs("dbg_al"))
              $display("[DBG] al0w set=%0d bd=%04x idx=%0d c1=%08x c2=%08x c3=%08x",
                       va_q[0][0][1][19:12],
                       {va_q[0][0][3][31:24], va_q[0][0][1][27:20]},
                       va_q[0][0][2][15:0], va_q[0][0][1], va_q[0][0][2],
                       va_q[0][0][3]);
`endif
// pragma translate_on
            // sample ty_elem NOW — the W_DS* record fetch parks
            // type_id_o on row 0, so the table data is gone by the
            // time the detour returns
            al_ty_q   <= ty_elem;
            dsc_set_q <= va_q[0][0][1][19:12];
            dsc_bd_q  <= {va_q[0][0][3][31:24], va_q[0][0][1][27:20]};
            dsc_idx_q <= va_q[0][0][2][15:0];
            dret_q    <= W_AL2;
            st_q      <= W_DS0;
          end
          W_AL2: st_q <= W_AL3;
          W_AL3: begin
            cmb_q <= ty_mbase + 10'(ops_q[3]);
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] al3 al_ty=%0d ty_mbase=%0d cmb=%0d",
                     al_ty_q, ty_mbase, ty_mbase + 10'(ops_q[3]));
`endif
// pragma translate_on
            st_q <= W_AL4;
          end
          W_AL4: st_q <= W_AL5;
          W_AL5: begin
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] al5 cmb=%0d mb_off=%0d mb_ty=%0d raw=%016x",
                     cmb_q, mb_off, mb_ty, memb_data_i);
`endif
// pragma translate_on
            al_off_q <= mb_off; al_ty2_q <= mb_ty; st_q <= W_AL6;
          end
          W_AL6: st_q <= W_AL7;
          W_AL7: begin
            al_st_q <= (ty_stride != 0) ? ty_stride : 16'd4;
// pragma translate_off
`ifdef G6LC_APU_DBG_LOST
            $display("[DBG] arrlen bsz=%08x off=%0d stride=%0d lit=%0d t=%0t",
                     ls_bsz_q, al_off_q,
                     (ty_stride != 0) ? ty_stride : 16'd4,
                     ops_q[3], $time);
`endif
// pragma translate_on
            // unsigned divide (size-off)/stride via divider path
            for (int l = 0; l < LAN; l++) begin
              dv_q_q[l] <= array_underflow_w ? 32'h0 : ls_bsz_q - {16'h0, al_off_q};
              dv_d_q[l] <= (ty_stride != 0) ? {16'h0, ty_stride}
                                            : 32'd4;
              dv_r_q[l] <= '0;
              dv_as_q[l] <= 1'b0; dv_bs_q[l] <= 1'b0;
            end
            dv_sg_q <= 1'b0; dv_md_q <= 1'b0; dv_sm_q <= 1'b0;
            // dv_q/dv_d/dv_r already seeded above — skip operand init
            dv_init_q <= 1'b0; dv_i_q <= '0; tc_q <= '0;
            ncomp_q <= 4'd1; ret_q <= W_WB; st_q <= W_IDIV;
          end
          // ------------------------------------------------------- LSU
          // W_LS0 decodes the current (lane,comp) access with fresh
          // operand values — and for a non-atomic scratch/slab word
          // issues the SRAM access in the same cycle (W_SSB1 captures
          // it next); W_LS1 issues the memory port; W_LS2
          // captures; W_SSB/W_SSB1 do the same for the residual
          // scratch/slab paths; W_LSA advances the (lane,comp)
          // cursor for accesses that still detour through it.
          W_OPERAND_FAULT: begin
            done_code_q <= APU_SH_DONE_FAULT;
            fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
            st_q <= W_DONE;
          end
          W_COPY_STORE: begin
            va_q[1] <= wb_q;
            ls_ps_q <= 1'b0; ls_store_q <= 1'b1;
            ls_vs_q <= va_q[0][0][3][17] && |va_q[0][0][3][15:0];
            ls_mstr_q <= va_q[0][0][3][15:0];
            ds_v_q <= 1'b0; lb_v_q <= 1'b0;
            st_q <= W_LS0;
          end
          W_LS0: begin
            // SP2: ls_o32_w/ls_tg_w are the module-scope decode of this
            // word (shared with the port comb block); skipped words
            // advance the cursor via ls_adv() in place, and a
            // non-atomic scratch/slab word issues its SRAM access in
            // this same cycle and lands in W_SSB1 to capture.
            ls_off_q <= ls_o32_w;
            ls_sc_q  <= ls_tg_w[3:0];
            ls_bi_q  <= ls_tg_w[11:4];
            ls_rec_q <= 1'b0;
            // SP3: the vector pass — one W_LS0 cycle issues every
            // active lane's plain Function/Private scratch word on its
            // own bank; W_SSB1 captures all of them next cycle.  The
            // serial lane sweep below is skipped entirely.
            if (ls_vec_w) begin
              ls_vec_q <= 1'b1;
              for (int l = 0; l < LAN; l++) ls_offv_q[l] <= ls_o32_l[l];
              st_q <= W_SSB1;
            end else begin
              ls_vec_q <= 1'b0;
              unique casez ({!act_w[ls_lane_q[2:0]],
                             ls_atom_q && ls_suppressed_w,
                             ls_skip_store_w,
                             ls_tg_w[31:28] == APU_SH_VF_DROP,
                             ls_record_w,
                             ls_vs_index_w,
                             ls_input_w})
                7'b1??????: ls_adv();
                7'b01?????: begin
                  if (!ls_store_q) begin
                    wb_q[ls_lane_q[2:0]][0] <= '0;
                    if (at_64_q) wb_q[ls_lane_q[2:0]][1] <= '0;
                  end
                  ls_adv();
                end
                7'b001????: ls_adv();
                7'b0001???: begin
                  if (!ls_store_q)
                    for (int c = 0; c < VEC; c++)
                      if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                  ls_adv();
                end
                7'b00001??: begin
                  ls_rec_q <= 1'b1;
                  ls_bok_q <= 1'b1;
                  ds_v_q <= 1'b0;
                  ls_ro32_q <= ls_o32_w;
                  if (ls_input_w) begin
                    ls_bind_q <= {32'h0, in_base_q};
                    ls_off_q  <= ls_wb_in_q;
                    ls_lstr_q <= f_lane_str((gfx_q == APU_SH_GFX_FS) ? 2'd2 : 2'd0, ls_lane_q[2:0]);
                    ls_bsz_q  <= ls_bsz_in_q;
                  end else begin
                    ls_bind_q <= {32'h0, out_base_q};
                    ls_off_q  <= ls_wb_out_q;
                    ls_lstr_q <= f_lane_str((gfx_q == APU_SH_GFX_VS) ? 2'd1 : 2'd0, ls_lane_q[2:0]);
                    ls_bsz_q  <= ls_bsz_out_q;
                  end
                  st_q <= W_LSR0;
                end
                7'b000001?: begin
                  ls_rec_q <= 1'b1;
                  ls_bok_q <= 1'b1;
                  ds_v_q <= 1'b0;
                  ls_bind_q <= {32'h0, in_base_q};
                  ls_off_q  <= ls_wb_g_q;
                  ls_lstr_q <= f_lane_str(2'd0, ls_lane_q[2:0]);
                  ls_ro32_q <= {29'd16, ls_instance_w, 2'b00};
                  ls_bsz_q  <= ls_bsz_g_q;
                  st_q <= W_LSR0;
                end
                7'b0000001: begin
                  if (ls0_bid_need_w) begin
                    if (lx_q != 9'd0) st_q <= W_BIDIV;
                  end else if (!ls_store_q) begin
                    ls_off_q    <= ls_o32_w;
                    ls_bi_id_q  <= ls_tg_w[11:4];
                    ls_inv_q    <= bi_inv_cur_w;
                    ls_ge_q     <= f_sg_mask_lut(2'd1, ls_l_w);
                    ls_gt_q     <= f_sg_mask_lut(2'd2, ls_l_w);
                    ls_helper_q <= ls_suppressed_w;
                    ls_lix_q    <= bi_lix_cur_w;
                    ls_liy_q    <= bi_liy_cur_w;
                    ls_liz_q    <= bi_liz_cur_w;
                    st_q        <= W_LSBI;
                  end else begin
                    ls_adv();
                  end
                end
                default: unique case (ls_tg_w[3:0])
                  APU_SH_SC_PUSHCONST: begin
                    if ((|ls_o32_w[31:9]) || (ls_o32_w[8:2] >= push_n_q)) begin
                      robust_q <= robust_q + 1;
                      if (!ls_store_q)
                        for (int c = 0; c < VEC; c++)
                          if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                      ls_adv();
                    end else if (!ls_store_q) begin
                      ls_off_q <= ls_o32_w;
                      st_q     <= W_LSPC;
                    end else begin
                      ls_adv();
                    end
                  end
                  APU_SH_SC_IMAGE: begin
                    ls_bok_q  <= 1'b1;
                    ls_bind_q <= '0;
                    ds_v_q <= 1'b0;
                    ls_off_q  <= ls_o32_w;
                    ls_bsz_q  <= 32'hFFFF_FFFF;
                    st_q <= W_LSC;
                  end
                  APU_SH_SC_UNIFORM, APU_SH_SC_SBUF: begin
                    dsc_set_q <= ls_tg_w[19:12];
                    dsc_bd_q  <= {va_q[ls_ps_q][ls_lane_q[2:0]][3][31:24],
                                  ls_tg_w[27:20]};
                    dsc_idx_q <= va_q[ls_ps_q][ls_lane_q[2:0]][2][15:0];
                    dret_q    <= W_LSC;
                    ds_key_q  <= {ls_tg_w[19:12],
                                  va_q[ls_ps_q][ls_lane_q[2:0]][3][31:24],
                                  ls_tg_w[27:20],
                                  va_q[ls_ps_q][ls_lane_q[2:0]][2][15:0]};
                    ds_v_q    <= 1'b1;
                    st_q      <= (ds_v_q &&
                                  ds_key_q[39:24] == {ls_tg_w[19:12], va_q[ls_ps_q][ls_lane_q[2:0]][3][31:24]} &&
                                  ds_key_q[23:0]  == {ls_tg_w[27:20], va_q[ls_ps_q][ls_lane_q[2:0]][2][15:0]})
                                 ? W_LSC : W_DS0;
                  end
                  APU_SH_SC_WORKGROUP, APU_SH_SC_FUNCTION, APU_SH_SC_PRIVATE: begin
                    if (ls_fast_w) st_q <= W_SSB1;
                    else           st_q <= ls_atom_q ? W_ATS0 : W_SSB;
                  end
                  default: begin
                    robust_q <= robust_q + 1;
                    if (!ls_store_q)
                      for (int c = 0; c < VEC; c++)
                        if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                    ls_adv();
                  end
                endcase
              endcase
            end
          end
          W_LSPC: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (ls_lane_wc_oh_w[l][c])
                  wb_q[l][c] <= f_nx32(push_sel_w, ls_off_q[1:0], ls_esz, ls_sext, ls_narrow);
            ls_adv();
          end
          W_LSR0: begin
            ls_off_q <= ls_off_q + {21'h0, ls_lstr_q};
            st_q     <= W_LSR;
          end
          W_LSR: begin
            ls_off_q <= ls_off_q + ls_ro32_q;
            st_q     <= W_LSC;
          end
          W_LSBI: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                if (ls_lane_wc_oh_w[l][c])
                  wb_q[l][c] <= f_bi(ls_bi_id_q, ls_lane_q, ls_off_q[4:2]);
            ls_adv();
          end
          W_BF0:  st_q <= W_BF0B;
          W_BF0B: st_q <= W_BF1;
          W_BF1: begin
            for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++) begin
              unique case (bf_mode_q[l])
                2'd0: wb_q[l][c] <= (opc_q == 16'd201) ? va_q[0][l][c] : 32'h0;
                2'd1: wb_q[l][c] <= bf_sh_q[l][c];
                2'd2: wb_q[l][c] <= ((opc_q == 16'd201) ? (va_q[0][l][c] & ~bf_msk_q[l]) : 32'h0) |
                                    (bf_sh_q[l][c] & bf_msk_q[l]);
                default: wb_q[l][c] <= $unsigned($signed(bf_sh_q[l][c]) >>> bf_rsh_q[l]);
              endcase
            end
            st_q <= W_WB;
          end
          W_DOT0:  st_q <= W_DOT0B;
          W_DOT0B: st_q <= W_DOT0C;
          W_DOT0C: st_q <= W_DOT0D;
          W_DOT0D: st_q <= W_DOT1;
          W_DOT1: begin
            for (int l = 0; l < LAN; l++) begin
              wb_q[l][0] <= dot_res_w[l];
              wb_q[l][1] <= '0; wb_q[l][2] <= '0; wb_q[l][3] <= '0;
            end
            st_q <= W_WB;
          end
          W_FCV0:  st_q <= W_FCV0B;
          W_FCV0B: st_q <= W_FCV0C;
          W_FCV0C: st_q <= W_FCV0D;
          W_FCV0D: st_q <= W_FCV1;
          W_FCV1: begin
            for (int l = 0; l < LAN; l++) begin
              unique case (fcv_mode_q)
                3'd0: for (int c = 0; c < VEC; c++) wb_q[l][c] <= f_f16_f32(fcv_mid_q[l][c][15:0]);
                3'd1: begin
                  {wb_q[l][1], wb_q[l][0]} <= f_f32_f64(fcv_mid_q[l][0]);
                  wb_q[l][2] <= '0; wb_q[l][3] <= '0;
                end
                3'd2: begin
                  wb_q[l][0] <= fcv_mid_q[l][0];
                  wb_q[l][1] <= '0; wb_q[l][2] <= '0; wb_q[l][3] <= '0;
                end
                3'd3: begin
                  wb_q[l][0] <= {16'h0, f_f32_f16(fcv_mid_q[l][0])};
                  wb_q[l][1] <= '0; wb_q[l][2] <= '0; wb_q[l][3] <= '0;
                end
                3'd4: for (int c = 0; c < VEC; c++) wb_q[l][c] <= {16'h0, f_f32_f16(fcv_mid_q[l][c])};
                default: for (int c = 0; c < VEC; c++) wb_q[l][c] <= fcv_mid_q[l][c];
              endcase
            end
            st_q <= W_WB;
          end
          W_IALU0: st_q <= W_IALU1;
          W_IALU1: st_q <= W_IALU;
          W_IALU: begin
            for (int l = 0; l < LAN; l++) begin
              unique case (opc_q)
                16'd336: begin
                  wb_q[l][0] <= {31'h0, &eq336_all_w};
                  wb_q[l][1] <= '0; wb_q[l][2] <= '0; wb_q[l][3] <= '0;
                end
                16'd342: begin
                  wb_q[l][0] <= {28'h0, f_pop8(ialu_pop_bv_q[l])};
                  wb_q[l][1] <= '0; wb_q[l][2] <= '0; wb_q[l][3] <= '0;
                end
                16'd4431: begin
                  for (int c = 0; c < VEC; c++)
                    wb_q[l][c] <= va_q[0][ialu_rot_src_q[l]][c];
                end
                16'd12: begin
                  wb_q[l] <= ialu_bs_q[l];
                end
                default: begin
                  wb_q[l] <= ialu_res_q[l];
                end
              endcase
            end
            st_q <= W_WB;
          end
          W_SGR: begin
            for (int c = 0; c < VEC; c++) begin
              if (ops_q[3][1:0] == 2'd2)
                wb_q[sgr_l_q][c] <= ((ops_q[3] == 32'd3) && ((sgr_l_q & sg_mask_w) == 3'd0))
                                  ? sgr_ident_w : sgr_acc_q[c];
              else if (ops_q[3][1:0] == 2'd1)
                wb_q[sgr_l_q][c] <= sgr_nxt_w[c];
              sgr_acc_q[c]             <= sgr_nxt_w[c];
              sgr_pref_q[sgr_l_q][c]   <= sgr_nxt_w[c];
            end
            if (sgr_l_q == 3'(LAN - 1)) st_q <= W_SGRF;
            else                 sgr_l_q <= sgr_l_q + 3'd1;
          end
          W_SGRF: begin
            if (ops_q[3] == 32'd3) begin
              for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                wb_q[l][c] <= sgr_pref_q[3'(l) | sg_mask_w][c];
            end else if (ops_q[3] == 32'd0) begin
              for (int l = 0; l < LAN; l++) for (int c = 0; c < VEC; c++)
                wb_q[l][c] <= sgr_acc_q[c];
            end
            st_q <= W_WB;
          end
          // ---- §12.3 F5: descriptor record resolve ------------------
          // dsc_set/bd/idx + dret are latched by the caller (W_LS0,
          // W_AL0).  W_DS0 runs the binding-row cache; a miss walks
          // the set's memory directory (W_DR1/W_DR2) and returns here
          // with the row cache filled.  A hit fetches the record's
          // four 64-bit beats on a record-cache miss.  All exits write
          // ls_bind/ls_bsz/ls_bok and jump to dret_q.
          W_DS0: st_q <= W_DS0B;
          W_DS0B: begin
            unique casez ({pdsc_hit_w,
                           !ds0_rc_w[$bits(apu_sh_bindrow_t)],
                           ds0_oob_q,
                           ds0_hit_w[256]})
              4'b1???: begin
                dsc_rec_q <= pdsc_rec_w;
                dsc_row_q <= '0;
                st_q      <= W_DS9;
              end
              4'b01??: begin
                if (ds0_dir_empty_q) begin
                  rc_v_q[rc_vic_q]   <= 1'b1;
                  rc_key_q[rc_vic_q] <= {dsc_bd_q, dsc_set_q[2:0]};
                  rc_row_q[rc_vic_q] <= '0;
                  rc_vic_q <= rc_vic_q == 5'(APU_DESC_RC-1)
                              ? 5'h0 : rc_vic_q + 5'h1;
                  st_q <= W_DS0;
                end else begin
                  dr_i_q     <= '0;
                  dsc_addr_q <= {32'h0, ds0_set_base_q};
                  st_q <= W_DR1;
                end
              end
              4'b001?: begin
                ls_bind_q <= '0; ls_bsz_q <= '0; ls_bok_q <= 1'b0;
                dsc_rec_q <= '0;
                if (tx_full_q) tx_rec_q <= '0;
                st_q <= dret_q;
              end
              4'b0001: begin
                dsc_row_q <= ds0_rc_w[56:0];
                dsc_rec_q <= ds0_hit_w[255:0];
                if (tx_full_q) tx_rec_q <= ds0_hit_w[255:0];
                ls_bind_q <= ds0_hit_w[31:0] + ds0_doff_q;
                ls_bsz_q  <= ds0_hit_w[63:32];
                ls_bok_q  <= ds0_hit_w[72] && f_buf_kind(ds0_hit_w[71:64]);
                st_q <= dret_q;
              end
              default: begin
                dsc_row_q  <= ds0_rc_w[56:0];
                dsc_err_q  <= 1'b0;
                dsc_addr_q <= {31'b0, ({1'b0, ds0_set_base_q} + {7'b0, ds0_record_q, 5'b0})};
                st_q <= W_DS1;
              end
            endcase
          end
          // D-BIND directory walk: W_DR1 holds the 8-byte row request
          // until the port accepts (dsc_mem); W_DR2 compares the
          // binding field, advances or fills the row cache and
          // returns to W_DS0 — a match caches the row, exhaustion
          // caches the absence (count==0)
          W_DR1: begin
            if (mem_ready_i) st_q <= W_DR2;
          end
          W_DR2: begin
            if (mem_rvalid_i) begin
              if (dr_match_w || !dr_more_w) begin
                rc_v_q[rc_vic_q]   <= 1'b1;
                rc_key_q[rc_vic_q] <= {dsc_bd_q, dsc_set_q[2:0]};
                rc_row_q[rc_vic_q] <= dr_match_w ? dr_dw_w[56:0] : '0;
                rc_vic_q <= rc_vic_q == 5'(APU_DESC_RC-1)
                            ? 5'h0 : rc_vic_q + 5'h1;
                st_q <= W_DS0;
              end else begin
                dr_i_q     <= dr_i_q + 16'd1;
                dsc_addr_q <= dsc_addr_q + 64'd8;
                st_q <= W_DR1;
              end
            end
          end
          W_DS1: begin
            // mem_re_o high (desc beat); hold until accepted
            if (mem_ready_i) st_q <= W_DS2;
          end
          W_DS2: begin
            if (mem_rvalid_i) begin
              dsc_rec_q[63:0] <= mem_err_i ? 64'h0 : mem_rdata_i;
              dsc_err_q  <= mem_err_i;
              dsc_addr_q <= dsc_addr_q + 64'd8;
              st_q <= W_DS3;
            end
          end
          W_DS3: begin
            if (mem_ready_i) st_q <= W_DS4;
          end
          W_DS4: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) dsc_err_q <= 1'b1;
              dsc_rec_q[127:64] <= mem_err_i ? 64'h0 : mem_rdata_i;
              dsc_addr_q <= dsc_addr_q + 64'd8;
              st_q <= W_DS5;
            end
          end
          // 5b: image/sampler halves — record bytes 16..31
          W_DS5: begin
            if (mem_ready_i) st_q <= W_DS6;
          end
          W_DS6: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) dsc_err_q <= 1'b1;
              dsc_rec_q[191:128] <= mem_err_i ? 64'h0 : mem_rdata_i;
              dsc_addr_q <= dsc_addr_q + 64'd8;
              st_q <= W_DS7;
            end
          end
          W_DS7: begin
            if (mem_ready_i) st_q <= W_DS8;
          end
          W_DS8: begin
            if (mem_rvalid_i) begin
              if (!dsc_err_q && !mem_err_i && ds8_raw_w[72] &&
                  ds8_raw_w[71:64] != 8'd0 && ds8_raw_w[31:0] != 32'h0) begin
                dsc_rec_q <= ds8_raw_w;
                if (tx_full_q) tx_rec_q <= ds8_raw_w;
                st_q <= W_DS9;
              end else begin
                dc_v_q[dc_vic_q]   <= 1'b1;
                dc_key_q[dc_vic_q] <= {dsc_idx_q, dsc_bd_q, dsc_set_q[2:0]};
                dc_val_q[dc_vic_q] <= ds8_val_w;
                dc_vic_q           <= dc_vic_q == 3'(APU_DESC_CACHE-1) ? 3'h0 : dc_vic_q + 3'h1;
                dsc_rec_q <= ds8_val_w;
                if (tx_full_q) tx_rec_q <= ds8_val_w;
                ls_bind_q <= ds8_val_w[31:0] + f_doff(dsc_set_q[2:0], dsc_row_q, dsc_idx_q);
                ls_bsz_q  <= ds8_raw_w[63:32];
                ls_bok_q  <= ds8_val_w[72] && f_buf_kind(ds8_raw_w[71:64]);
                st_q <= dret_q;
              end
            end
          end
          // READSLOT for the record's memory handle (combinational
          // request above); held until the arbitrated port accepts
          W_DS9: if (ot_req_ready_i) st_q <= W_DSA;
          W_DSA: begin
            if (ot_cpl_valid_i) begin
              dc_v_q[dc_vic_q]   <= 1'b1;
              dc_key_q[dc_vic_q] <= {dsc_idx_q, dsc_bd_q, dsc_set_q[2:0]};
              dc_val_q[dc_vic_q] <= dsa_val_w;
              dc_vic_q           <= dc_vic_q == 3'(APU_DESC_CACHE-1) ? 3'h0 : dc_vic_q + 3'h1;
              dsc_rec_q <= dsa_val_w;
              if (tx_full_q) tx_rec_q <= dsa_val_w;
              ls_bind_q <= dsa_val_w[31:0] + f_doff(dsc_set_q[2:0], dsc_row_q, dsc_idx_q);
              ls_bsz_q  <= dsa_val_w[63:32];
              ls_bok_q  <= dsa_val_w[72] && f_buf_kind(dsa_val_w[71:64]);
              st_q <= dret_q;
            end
          end
          // ================= §12.3 C/5b texture path ==================
          // W_TX0: OpSampledImage/OpImage are pure register merges;
          // fetch/read/write/sample/query serialize lanes through the
          // record fetch (tx_full_q routes the DS fill into tx_rec_q)
          // then the mip walk and the texel loop.
          W_TX0: begin
            unique case (opc_q)
              16'd86: begin              // OpSampledImage: merge ptrs
                // result comp0 = packed sampler key
                //   {bd[31:24], set[23:16], idx[15:0]}, comp1 tag gets
                //   bit31 = "separate sampler record"
                for (int l = 0; l < LAN; l++) begin
                  wb_q[l][0] <= {va_q[1][l][1][27:20],
                                 va_q[1][l][1][19:12],
                                 va_q[1][l][2][15:0]};
                  wb_q[l][1] <= va_q[0][l][1] | 32'h8000_0000;
                  wb_q[l][2] <= va_q[0][l][2];
                  wb_q[l][3] <= '0;
                end
                wbm_q <= 4'b1111; st_q <= W_WB;
              end
              16'd100: begin             // OpImage: strip sampler key
                for (int l = 0; l < LAN; l++) begin
                  wb_q[l][0] <= '0;
                  wb_q[l][1] <= va_q[0][l][1] & ~32'h8000_0000;
                  wb_q[l][2] <= va_q[0][l][2];
                  wb_q[l][3] <= '0;
                end
                wbm_q <= 4'b1111; st_q <= W_WB;
              end
              default: begin
                ls_lane_q <= '0; tx_full_q <= 1'b1;
                tx_1lane_q <= 1'b1;     // unit jobs for ls_lane only
                wbm_q <= 4'b1111;
                // stash each lane's OpSampledImage sampler key (comp0)
                // before the LOD path reuses va_q[0][*][0] as scratch
                for (int l = 0; l < LAN; l++)
                  tx_smpk_q[l] <= va_q[0][l][0];
                tx_dref_q <= (opc_q == 16'd89 || opc_q == 16'd90 ||
                              opc_q == 16'd93 || opc_q == 16'd94 ||
                              opc_q == 16'd97);
                tx_gath_q <= (opc_q == 16'd96 || opc_q == 16'd97);
                tx_samp_q <= f_tx_smp(opc_q);
                tx_qlod_q <= (opc_q == 16'd105);
                // image-operands mask position varies by operand count
                tx_msk_q  <=
                  8'((((opc_q == 16'd89 || opc_q == 16'd90 ||
                        opc_q == 16'd93 || opc_q == 16'd94 ||
                        opc_q == 16'd96 || opc_q == 16'd97) &&
                       wc_q > 16'd6) ? ops_q[5] :
                      ((opc_q == 16'd87 || opc_q == 16'd91 ||
                        opc_q == 16'd92) &&
                       wc_q > 16'd5) ? ops_q[4] : 32'h0) & 32'hFF);
                // ConstOffset operand slot: gathers fetch the trailing
                // ids positionally (Bias, then Lod, then ConstOffset —
                // all after the mask word); 0 marks "no offset operand"
                tx_osl_q <=
                  ((opc_q == 16'd96 || opc_q == 16'd97) &&
                   wc_q > 16'd6 && (ops_q[5] & 32'h8) != 0)
                      ? (3'd3 + {2'b0, ops_q[5][1]} +
                         {2'b0, ops_q[5][0]}) : 3'd0;
                // Bias operand slot (mask bit 0): k=2 for 87/91
                // (img,coord), k=3 for 89/93 (…,dref) and the gathers
                // (…,comp|dref); 0 marks "no Bias operand"
                tx_bsl_q <=
                  ((opc_q == 16'd87 || opc_q == 16'd91) &&
                   wc_q > 16'd5 && (ops_q[4] & 32'h1) != 0) ? 3'd2 :
                  ((opc_q == 16'd89 || opc_q == 16'd93 ||
                    opc_q == 16'd96 || opc_q == 16'd97) &&
                   wc_q > 16'd6 && (ops_q[5] & 32'h1) != 0) ? 3'd3 :
                  3'd0;
                // operand-mask legality: Lod (0x2) decoded on the
                // explicit forms, Bias (0x1) on the implicit forms and
                // gathers, ConstOffset (0x8) on the fetch/gather forms;
                // every other image operand faults (Offset/ConstOffsets/
                // Sample/MinLod are not decoded in v1)
                if (image_mask_fault) begin
                  done_code_q <= APU_SH_DONE_FAULT;
                  fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
                  st_q <= W_DONE;
                end else
                  st_q <= W_TX1;
              end
            endcase
          end
          W_TX1: begin
            if (skip_image_lane_w) begin
              // !act: zero the lane result; dead and helper lanes
              // additionally drop image writes (side-effect suppress)
              for (int c = 0; c < VEC; c++)
                wb_q[ls_lane_q[2:0]][c] <= '0;
              if (ls_lane_q + 1 < LAN) begin
                ls_lane_q <= ls_lane_q + 1;
              end else begin
                ls_lane_q <= '0;
                tx_1lane_q <= 1'b0;
                st_q <= (opc_q == 16'd99) ? W_NEXT : W_WB;
              end
            end else begin
              dsc_set_q <= tx1_tg_w[19:12];
              dsc_bd_q  <= {va_q[0][ls_lane_q[2:0]][3][31:24], tx1_tg_w[27:20]};
              dsc_idx_q <= va_q[0][ls_lane_q[2:0]][2][15:0];
              dret_q    <= W_TX2;
              st_q      <= W_DS0;
            end
          end
          W_TX2: begin
            // image record in tx_rec_q; kind vs op legality:
            //   invalid record   -> robust zero / dropped store
            //   kind mismatch    -> truthful device-lost
            if (!tx_rec_q[72]) begin
              robust_q <= robust_q + 1;
              tx_smpok_q <= 1'b0;
              st_q <= W_TX4;
            end else if (!f_tx_kind(opc_q, tx_rec_q[71:64])) begin
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else if (tx_merged_w) begin
              // OpSampledImage-merged: fetch the sampler record too.
              // comp0 (the packed sampler key) was stashed per lane at
              // W_TX0 — va_q[0][*][0] is scratch by now (W_TXL8).
              tx_full_q <= 1'b0;      // keep the image record
              dsc_set_q <= tx_smpk_q[ls_lane_q[2:0]][23:16];
              dsc_bd_q  <= tx_smpk_q[ls_lane_q[2:0]][31:24];
              dsc_idx_q <= tx_smpk_q[ls_lane_q[2:0]][15:0];
              dret_q    <= W_TX3;
              st_q      <= W_DS0;
            end else if (tx_bad_view_w) begin
              // Missing sampler or unsupported image dimension.
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else begin
              // §12.3 texel-buffer: kinds 4/5 carry no image view — fold
              // the record into a texel_count x 1 image so the shared
              // fetch path computes base + index*bpp linearly
              if (tx_buffer_view_w) begin
                tx_smp_q   <= 64'h0;
                tx_rec_q   <= f_bufview_rec(tx_rec_q);
              end else begin
                tx_smp_q   <= tx_rec_q[223:160];
              end
              tx_smpok_q <= tx_rec_q[71:64] == 8'd1;
              st_q       <= W_TX4;
            end
          end
          W_TX3: begin
            // dsc_rec_q = separate sampler record (kind must be 0)
            if (!dsc_rec_q[72] || dsc_rec_q[71:64] != 8'd0) begin
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else begin
              tx_smp_q   <= dsc_rec_q[223:160];
              tx_smpok_q <= 1'b1;
              st_q       <= W_TX4;
            end
          end
          // ---- G3a-ii: projected-sample preamble ---------------------
          // OpImageSampleProj*: the coordinate's last component divides
          // comps 0..1 (u,v) before any sampling maths — wave-wide, once
          // per instruction, before the per-lane record loop.  The
          // divisor index is the coord's vector width minus one
          // (ot_comps_q, read through W_OT0/W_OT1 from operand 1's
          // type row).
          W_TXJ0: begin
            ncomp_q <= 4'd2;
            jset(1, 5'd0, {2'd0, S_V1},
                 {2'd3, S_V1}, 7'h0, 1, 0, W_TXJ1,
                 1'b0, 1'b0, 2'b0, 2'(ot_comps_q - 3'd1));
          end
          W_TXJ1: begin                  // fold the quotient back
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < 2; c++)
                va_q[1][l][c] <= t0_q[l][c];
            st_q <= W_TX0;
          end
          // ---- G3a-ii: dref compare-operand quantize -------------------
          // The UNORM compare runs in the integer domain: ref16 =
          // RNE(clamp01(Dref) * 65535) — one pair of unit jobs per lane,
          // before the lod path.  D32_SFLOAT compares in fp directly.
          W_TXS0: begin
            txfa_q[0] <= f_f01(va_q[2][ls_lane_q[2:0]][0]);
            txfa_q[1] <= 32'h477F_FF00;   // 65535.0f
            ncomp_q   <= 4'd1;
            jset(0, 5'd2, {2'd0, S_TX}, {2'd3, S_TX},
                 {2'd0, S_ZERO}, 1, 0, W_TXS1,
                 1'b0, 1'b0, 2'b0, 2'd1);
          end
          W_TXS1:                        // ref16 = f2i(t0)
            jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                 {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_TXS2);
          W_TXS2: begin
            tx_r16_q <= t1_q[ls_lane_q[2:0]][0][15:0];
            // continue: explicit-lod forms straight into the coordinate
            // compute; implicit (and gather without a Lod operand)
            // derive λ first; a Bias operand detours through W_TXC0A
            st_q <= ((opc_q == 16'd90 || opc_q == 16'd94) ||
                     (opc_q == 16'd97 && tx_msk_q[1]))
                      ? ((tx_bsl_q != 3'd0) ? W_TXC0A : W_TXC0)
                      : W_TXL0;
          end
          // ---- format decode + mip/lod setup -------------------------
          // walk targets: tx_mt_q = primary level, tx_mt1_q = second
          // (trilinear); 5'h1F marks an unused target.  The walk seeds
          // here and iterates in W_TXM to tx_mret_q.
          W_TX4: begin
            tx_bad_q   <= 1'b0;
            tx_bpp_q   <= tx4_bpp_w;
            tx_nch_q   <= {1'b0, tx4_at_w[2:0]} + 4'd1;
            tx_isflt_q <= tx4_at_w[4] || tx4_at_w[5];
            tx_isf16_q <= tx4_at_w[5];
            tx_isint_q <= tx4_at_w[3];
            tx_issr_q  <= tx4_at_w[7];
            tx_lvl_q   <= tx_rec_q[123:120];
            tx_ly_q    <= (tx_rec_q[126:124] == 3'd1)
                          ? 16'(va_q[1][ls_lane_q[2:0]][2]) : 16'h0;
            tx_bcol_q  <= {1'b0, tx_smp_q[16:14]};
            tx_cen_q   <= tx_smp_q[20];           // compareEnable
            tx_cmp_q   <= tx_smp_q[19:17];        // compareOp
            // fetch/read/write fold the mip weight to 1.0 — W_TXC2
            // sets a real fraction only for OpImageSampleExplicitLod
            tx_fw_q    <= '0;
            if (!tx_rec_q[72]) begin
              // invalid record: no geometry — result is zero / the
              // store is dropped; W_TXR0 emits accordingly
              st_q <= W_TXR0;
            end else begin
              // seed the mip-layout walk
              tx_mcur_q <= '0; tx_macc_q <= '0;
              tx_wm_q   <= tx_rec_q[95:80];
              tx_hm_q   <= tx_rec_q[111:96];
              tx_mt1_q  <= 5'h1F;
              unique case (opc_q)
                16'd104, 16'd106:
                  st_q <= W_TXQ;           // no walk needed
                16'd103: begin
                  tx_mt_q   <= (tx4_qlod_w >= tx_rec_q[123:120])
                               ? (tx_rec_q[123:120] - 5'd1) : tx4_qlod_w;
                  tx_mret_q <= W_TXQ;
                  st_q      <= W_TXM;
                end
                // G3a-ii: dref ops quantize the compare reference once
                // per lane (W_TXS0..S2) then continue into the lod path
                16'd89, 16'd90, 16'd93, 16'd94, 16'd97:
                  st_q <= W_TXS0;
                // explicit-lod forms + gather-with-Lod take the direct
                // coordinate compute; the other implicit forms derive
                // λ from the quad-lane derivatives first
                16'd88, 16'd92, 16'd96:
                  st_q <= (opc_q == 16'd96 && !tx_msk_q[1])
                          ? W_TXL0
                          : ((tx_bsl_q != 3'd0) ? W_TXC0A : W_TXC0);
                16'd60, 16'd95, 16'd98, 16'd99: begin
                  unique casez ({opc_q == 16'd60 && !(tx4_at_w[3] && tx4_bpp_w == 5'd4),
                                 tx4_flod_w >= tx_rec_q[123:120]})
                    2'b1?: begin
                      done_code_q <= APU_SH_DONE_FAULT;
                      fl_pc_q <= pc_q[wave_q];
                      fl_wave_q <= {8'h0, wave_q};
                      st_q <= W_DONE;
                    end
                    2'b01: begin
                      robust_q <= robust_q + 1;
                      st_q <= W_TXR0;
                    end
                    default: begin
                      tx_iu_q <= 32'(va_q[1][ls_lane_q[2:0]][0]);
                      tx_iv_q <= tx_buffer_view_w
                                 ? 32'sd0 : 32'(va_q[1][ls_lane_q[2:0]][1]);
                      tx_ld_q <= tx4_flod_w;
                      tx_mt_q <= tx4_flod_w;
                      tx_mret_q <= W_TXB;    // bounds + gather build
                      st_q      <= W_TXM;
                    end
                  endcase
                end
                default:                   // 87/91/105 implicit λ
                  st_q <= W_TXL0;
              endcase
            end
          end
          // mip-layout walk: pitch_m = align(w_m*bpp,64);
          // mip_bytes_m = pitch*h_m; layer_bytes = Σ all levels.
          // Captures {offset,pitch,dims} for tx_mt_q and tx_mt1_q.
          W_TXM: begin
            if (tx_mcur_q == tx_mt_q) begin
              tx_mof0_q <= tx_macc_q; tx_pit0_q <= txm_pit_w;
              tx_w0_q   <= txm_wd_w;  tx_h0_q   <= txm_hd_w;
            end
            if (tx_mcur_q == tx_mt1_q) begin
              tx_mof1_q <= tx_macc_q; tx_pit1_q <= txm_pit_w;
              tx_w1_q   <= txm_wd_w;  tx_h1_q   <= txm_hd_w;
            end
            tx_macc_q <= txm_next_w;
            tx_wm_q   <= txm_wd_w >> 1; tx_hm_q <= txm_hd_w >> 1;
            tx_mcur_q <= tx_mcur_q + 5'd1;
            if (tx_mcur_q + 5'd1 >= tx_lvl_q) begin
              tx_laysz_q <= txm_next_w;
              st_q <= tx_mret_q;
            end
          end
          // ---- implicit-LOD λ (op87, G2b) --------------------------
          // Per quad-lane derivatives of the texcoords, scaled by the
          // mip-0 dims: ρ² = max((du·w)²+(dv·h)² over x, same over y),
          // λ = ½·log2(ρ²).  G3a-ii: log2 is the §7d SFU log2 core
          // (deg-9 minimax in (m−1)/(m+1), 1-ulp class) — the earlier
          // linear-mantissa approximation (max error ~0.086) is gone;
          // the bias and min/max-lod clamps happen on the shared
          // W_TXC path.
          W_TXL0: begin                  // {w,h} -> f32 in t2
            txfa_q[0] <= {16'h0, tx_rec_q[95:80]};
            txfa_q[1] <= {16'h0, tx_rec_q[111:96]};
            ncomp_q <= 4'd2;
            jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},
                 {2'd0, S_TX}, 7'h0, 7'h0, 3, 0, W_TXL1);
          end
          W_TXL1: begin                  // t0 = {du/dx, dv/dx}
            dva_q <= 2'd1; dla_q <= 3'd1; dlb_q <= 3'd2;
            ncomp_q <= 4'd2;
            jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                 {2'd0, S_VDB}, 1, 0, W_TXL2);
          end
          W_TXL2: begin                  // t1 = {du/dy, dv/dy}
            dla_q <= 3'd3; dlb_q <= 3'd4;
            ncomp_q <= 4'd2;
            jset(0, 5'd1, {2'd0, S_ZERO}, {2'd0, S_VDA},
                 {2'd0, S_VDB}, 2, 0, W_TXL3);
          end
          W_TXL3:                        // t0 *= {w,h}
            jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_T2},
                 {2'd0, S_ZERO}, 1, 0, W_TXL4);
          W_TXL4:                        // t1 *= {w,h}
            jset(0, 5'd2, {2'd0, S_T1}, {2'd0, S_T2},
                 {2'd0, S_ZERO}, 2, 0, W_TXL5);
          W_TXL5:                        // t2[0] = dx² (dot t0·t0)
            jset(0, 5'd3, {2'd2, S_T0}, {2'd2, S_T0},
                 {2'd0, S_T0}, 3, 1, W_TXL6);
          W_TXL6:                        // t1[0] = dy² (dot t1·t1)
            jset(0, 5'd3, {2'd2, S_T1}, {2'd2, S_T1},
                 {2'd0, S_T0}, 2, 1, W_TXL7);
          W_TXL7: begin                  // t0[0] = max(dx²,dy²) = ρ²
            ncomp_q <= 4'd1;
            jset(3, {1'b0, fpnew_pkg::RTZ[2:0], 1'b1},
                 {2'd0, S_T2}, {2'd0, S_T1}, 7'h0, 1, 0, W_TXL8);
          end
          // §7d/TEX-H1: λ = ½·log2(ρ²) now uses the SFU log2 core
          // (replaces the linear-mantissa approximation whose max error
          // was ~0.086 λ); ρ² in t0[.][0] moves to va0, the core returns
          // log2(ρ²) in t0[.][0] through xret_st_q and W_TXLC halves it.
          W_TXL8: begin                  // call SFU log2(ρ²)
            for (int l = 0; l < LAN; l++)
              va_q[0][l][0] <= t0_q[l][0];
            ncomp_q <= 4'd1;
            xsub_q <= 6'd2; xcall_q <= 1'b1;
            xret_q <= '0; xret_st_q <= W_TXLC;
            xq_q <= '0; st_q <= W_EX;
          end
          W_TXL9, W_TXLA, W_TXLB:        // (retired linear-mantissa λ)
            st_q <= W_TXLC;
          W_TXLC:                        // t0 = log2(ρ²) * 0.5 = λ
            jset(0, 5'd2, {2'd0, S_T0}, {2'd0, S_HALF},
                 {2'd0, S_ZERO}, 1, 0,
                 (tx_bsl_q != 3'd0) ? W_TXC0A : W_TXC0);
          // ---- sampled-coordinate compute (op88) ---------------------
          // lod*16 (fp job) -> F2I -> +bias, clamp [minLod,maxLod] and
          // mip range -> {m0,m1,fw}; dims -> fp scale; coords -> 8.8
          // fixed per mip; then the gather build wraps indices per
          // address mode.
          W_TXC0: begin
            if (tx_qlod_q) tx_qraw_q <= t0_q[ls_lane_q[2:0]][0];
            txfa_q[0] <= tx_imp_lod_q
                ? t0_q[ls_lane_q[2:0]][0]
                : (tx_lod2_q ? va_q[2][ls_lane_q[2:0]][0]
                             : va_q[3][ls_lane_q[2:0]][0]);
            t0_q[ls_lane_q[2:0]][0] <= 32'h4180_0000;  // 16.0f
            // t1 comp1 stages the fp32 array coordinate; W_TXC1's F2I
            // converts both comps (lod*16 -> int, coord.z -> layer)
            t1_q[ls_lane_q[2:0]][1] <= va_q[1][ls_lane_q[2:0]][2];
            tx_1lane_q <= 1'b1;
            ncomp_q    <= 4'd1;
            jset(0, 5'd3, {2'd1, S_TX}, {2'd1, S_T0},
                 {2'd0, S_ZERO}, 2, 0, W_TXC1);
          end
          // W_TXC0A: SPIR-V Bias image operand (mask bit 0) — λ += bias
          // in fp32 BEFORE the ·16 quantize (spec: λ_base + bias +
          // mipLodBias).  The merged value lands in t0 so the re-entered
          // W_TXC0 consumes it like an implicit λ.  The λ source: t0 for
          // the implicit forms, the shifted lod operand slot (3+bit0)
          // for a Lod+bias gather.
          W_TXC0A: begin
            txfa_q[0] <= (tx_gath_q && tx_msk_q[1])
                           ? (tx_msk_q[0] ? va_q[4][ls_l_w][0] : va_q[3][ls_l_w][0])
                           : t0_q[ls_lane_q[2:0]][0];
            txfa_q[1] <= va_q[tx_bsl_q][ls_lane_q[2:0]][0];
            tx_1lane_q <= 1'b1;
            ncomp_q    <= 4'd1;
            // ADD adds operands b+c in this unit (a is unused on the
            // add/sub ops): stage λ/bias in txfa[0]/txfa[1] and read
            // them via the b/c slots
            jset(0, 5'd0, {2'd0, S_ZERO}, {2'd3, S_TX}, {2'd3, S_TX},
                 3'd1, 1'b0, W_TXC0, 1'b0, 1'b0, 2'd0, 2'd0, 2'd1);
          end
          W_TXC1: begin
            ncomp_q <= 4'd2;
            jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                 {2'd0, S_T1}, 7'h0, 7'h0, 3, 0, W_TXC1B);
          end
          W_TXC1B: begin
            // lod comp wants floor, not RNE: W_TXC2's own +0.5 round
            // is the mip-nearest decision, so the RNE above
            // double-rounds and tips boundary lods one mip early
            // (vkcmp tex_mip_nearest).  The array layer in comp1
            // keeps its RNE result from W_TXC1.
            ncomp_q <= 4'd1;
            jset(2, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                 {2'd0, S_T1}, 7'h0, 7'h0, 3, 0, W_TXC2);
          end
          W_TXC2: begin
            if (tx_rec_q[126:124] == 3'd1) tx_ly_q <= 16'(t2_q[ls_lane_q[2:0]][1]);
            tx_lode_q <= txc2_le_w[8:0];
            if (tx_qlod_q) begin
              st_q <= W_TXQ0;
            end else begin
            tx_lin_q <= tx_gath_q ? 1'b1 :
                        tx_smp_q[21] ? (tx_smp_q[1:0] != 2'd0)
                        : (txc2_le_w > 12'sd0) ? (tx_smp_q[3:2] != 2'd0) : (tx_smp_q[1:0] != 2'd0);
            tx_fw_q  <= tx_smp_q[21] ? '0
                        : (tx_smp_q[4] && !tx_gath_q) ? {1'b0, txc2_le_w[3:0], 4'h0} : '0;
            tx_mt_q  <= tx_smp_q[21] ? 5'd0 : txc2_m0_w;
            tx_mt1_q <= tx_smp_q[21] ? 5'h1F
                        : (txc2_m1_w == txc2_m0_w) ? 5'h1F : txc2_m1_w;
            tx_mcur_q <= '0; tx_macc_q <= '0;
            tx_wm_q <= tx_rec_q[95:80];
            tx_hm_q <= tx_rec_q[111:96];
            tx_mret_q <= W_TXC3;
            st_q <= W_TXM;
            end
          end
          W_TXC3: begin
            // dims -> fp scale: LINEAR uses 8.8 fixed (w<<8),
            // NEAREST keeps plain pixel scale
            txfa_q[0] <= (tx_smp_q[21] ? 32'd1 : {16'h0, tx_w0_q}) << (tx_lin_q ? 8 : 0);
            txfa_q[1] <= (tx_smp_q[21] ? 32'd1 : {16'h0, tx_h0_q}) << (tx_lin_q ? 8 : 0);
            txfa_q[2] <= (tx_smp_q[21] ? 32'd1 : {16'h0, tx_w1_q}) << (tx_lin_q ? 8 : 0);
            txfa_q[3] <= (tx_smp_q[21] ? 32'd1 : {16'h0, tx_h1_q}) << (tx_lin_q ? 8 : 0);
            for (int c = 0; c < VEC; c++)
              t2_q[ls_lane_q[2:0]][c] <= tx_lin_q ? 32'hC300_0000
                                                  : 32'h0; // -128|0
            ncomp_q <= 4'd4;
            jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},   // I2F (unsigned)
                 {2'd0, S_TX}, 7'h0, 7'h0, 1, 0, W_TXC4);
          end
          W_TXC4: begin
            // q = u*w - 0.5 (linear) / u*w (nearest), per mip pair
            txfa_q[0] <= va_q[1][ls_lane_q[2:0]][0];
            txfa_q[1] <= va_q[1][ls_lane_q[2:0]][1];
            txfa_q[2] <= va_q[1][ls_lane_q[2:0]][0];
            txfa_q[3] <= va_q[1][ls_lane_q[2:0]][1];
            ncomp_q <= 4'd4;
            jset(0, 5'd3, {2'd0, S_TX}, {2'd0, S_T0},
                 {2'd0, S_T2}, 2, 0, W_TXC5);
          end
          W_TXC5: begin
            jset(2, {1'b0, fpnew_pkg::RDN[2:0], 1'b0},
                 {2'd0, S_T1}, 7'h0, 7'h0, 3, 0, W_TXC6);
          end
          W_TXC6: begin
            // build the gather list.  linear: t2 = {su0,sv0,su1,sv1}
            // s8.8; nearest: plain integer pixel indices.
            tx_gn_q <= '0; tx_gi_q <= '0;
            for (int c = 0; c < 4; c++) begin
              tx_acc_q[c] <= '0; tx_acc1_q[c] <= '0;
              t2_q[ls_lane_q[2:0]][c] <= '0;
            end
            if (tx_gath_q) begin
              tx_gn_q <= 4'd4;
              tx_gu_q[0] <= 32'(txc6_cu0_lin_w[15:0]); tx_gv_q[0] <= 32'(txc6_cv1_lin_w[15:0]);
              tx_gb_q[0] <= txc6_cu0_lin_w[16] || txc6_cv1_lin_w[16]; tx_gw_q[0] <= 17'd65536; tx_gm_q[0] <= '0;
              tx_gu_q[1] <= 32'(txc6_cu1_lin_w[15:0]); tx_gv_q[1] <= 32'(txc6_cv1_lin_w[15:0]);
              tx_gb_q[1] <= txc6_cu1_lin_w[16] || txc6_cv1_lin_w[16]; tx_gw_q[1] <= 17'd65536; tx_gm_q[1] <= '0;
              tx_gu_q[2] <= 32'(txc6_cu1_lin_w[15:0]); tx_gv_q[2] <= 32'(txc6_cv0_lin_w[15:0]);
              tx_gb_q[2] <= txc6_cu1_lin_w[16] || txc6_cv0_lin_w[16]; tx_gw_q[2] <= 17'd65536; tx_gm_q[2] <= '0;
              tx_gu_q[3] <= 32'(txc6_cu0_lin_w[15:0]); tx_gv_q[3] <= 32'(txc6_cv0_lin_w[15:0]);
              tx_gb_q[3] <= txc6_cu0_lin_w[16] || txc6_cv0_lin_w[16]; tx_gw_q[3] <= 17'd65536; tx_gm_q[3] <= '0;
            end else if (tx_lin_q) begin
              tx_gn_q <= 4'd4 + ((tx_mt1_q != 5'h1F) ? 4'd4 : 4'd0);
              tx_gu_q[0] <= 32'(txc6_cu0_lin_w[15:0]); tx_gv_q[0] <= 32'(txc6_cv0_lin_w[15:0]);
              tx_gb_q[0] <= txc6_cu0_lin_w[16] || txc6_cv0_lin_w[16]; tx_gm_q[0] <= '0;
              tx_gu_q[1] <= 32'(txc6_cu1_lin_w[15:0]); tx_gv_q[1] <= 32'(txc6_cv0_lin_w[15:0]);
              tx_gb_q[1] <= txc6_cu1_lin_w[16] || txc6_cv0_lin_w[16]; tx_gm_q[1] <= '0;
              tx_gu_q[2] <= 32'(txc6_cu0_lin_w[15:0]); tx_gv_q[2] <= 32'(txc6_cv1_lin_w[15:0]);
              tx_gb_q[2] <= txc6_cu0_lin_w[16] || txc6_cv1_lin_w[16]; tx_gm_q[2] <= '0;
              tx_gu_q[3] <= 32'(txc6_cu1_lin_w[15:0]); tx_gv_q[3] <= 32'(txc6_cv1_lin_w[15:0]);
              tx_gb_q[3] <= txc6_cu1_lin_w[16] || txc6_cv1_lin_w[16]; tx_gm_q[3] <= '0;
              if (tx_mt1_q != 5'h1F) begin
                tx_gu_q[4] <= 32'(txc6_du0_lin_w[15:0]); tx_gv_q[4] <= 32'(txc6_dv0_lin_w[15:0]);
                tx_gb_q[4] <= txc6_du0_lin_w[16] || txc6_dv0_lin_w[16]; tx_gm_q[4] <= 5'd1;
                tx_gu_q[5] <= 32'(txc6_du1_lin_w[15:0]); tx_gv_q[5] <= 32'(txc6_dv0_lin_w[15:0]);
                tx_gb_q[5] <= txc6_du1_lin_w[16] || txc6_dv0_lin_w[16]; tx_gm_q[5] <= 5'd1;
                tx_gu_q[6] <= 32'(txc6_du0_lin_w[15:0]); tx_gv_q[6] <= 32'(txc6_dv1_lin_w[15:0]);
                tx_gb_q[6] <= txc6_du0_lin_w[16] || txc6_dv1_lin_w[16]; tx_gm_q[6] <= 5'd1;
                tx_gu_q[7] <= 32'(txc6_du1_lin_w[15:0]); tx_gv_q[7] <= 32'(txc6_dv1_lin_w[15:0]);
                tx_gb_q[7] <= txc6_du1_lin_w[16] || txc6_dv1_lin_w[16]; tx_gm_q[7] <= 5'd1;
              end
            end else begin
              tx_gn_q <= (tx_mt1_q != 5'h1F) ? 4'd2 : 4'd1;
              tx_gu_q[0] <= 32'(txc6_cu0_nr_w[15:0]); tx_gv_q[0] <= 32'(txc6_cv0_nr_w[15:0]);
              tx_gb_q[0] <= txc6_cu0_nr_w[16] || txc6_cv0_nr_w[16]; tx_gw_q[0] <= 17'd65536; tx_gm_q[0] <= '0;
              if (tx_mt1_q != 5'h1F) begin
                tx_gu_q[1] <= 32'(txc6_du0_nr_w[15:0]); tx_gv_q[1] <= 32'(txc6_dv0_nr_w[15:0]);
                tx_gb_q[1] <= txc6_du0_nr_w[16] || txc6_dv0_nr_w[16]; tx_gw_q[1] <= 17'd65536; tx_gm_q[1] <= 5'd1;
              end
            end
            tx_base0_q    <= tu_ly_base_w + tx_mof0_q;
            tx_base1_q    <= tu_ly_base_w + tx_mof1_q;
            tx_end_mbpp_q <= tx_rec_q[31:0] + tx_rec_q[63:32] - {27'h0, tx_bpp_q};
            st_q <= W_TXT0;
          end
          // ---- integer-coordinate ops: bounds + single point ---------
          W_TXB: begin
            // lod/dims ready (w0/h0/pit0/mof0); bounds-check then one
            // gather point (fetch/read) or the store path (write)
            unique casez ({txb_bad_hi_q, tx_iu_q[15:0] >= tx_w0_q, tx_iv_q[15:0] >= tx_h0_q})
              3'b000: begin
                tx_ta_q <= txb_ta_w;
                if (opc_q == 16'd60) begin
                  wb_q[ls_lane_q[2:0]][0] <= txb_ta_w;
                  wb_q[ls_lane_q[2:0]][1] <= {28'h0, APU_SH_SC_IMAGE};
                  wb_q[ls_lane_q[2:0]][2] <= '0;
                  wb_q[ls_lane_q[2:0]][3] <= '0;
                  st_q <= W_TXN;
                end else if (opc_q == 16'd99) begin
                  tx_gb_q[0] <= 1'b0;
                  st_q <= W_TXE0;        // encode then write
                end else begin
                  tx_gn_q <= 4'd1; tx_gi_q <= '0;
                  tx_gu_q[0] <= tx_iu_q; tx_gv_q[0] <= tx_iv_q;
                  tx_gm_q[0] <= '0; tx_gb_q[0] <= 1'b0;
                  tx_gw_q[0] <= 17'd65536;
                  for (int c = 0; c < 4; c++) begin
                    tx_acc_q[c]  <= '0;
                    tx_acc1_q[c] <= '0;
                    t2_q[ls_lane_q[2:0]][c] <= '0;
                  end
                  tx_base0_q    <= tu_ly_base_w + tx_mof0_q;
                  tx_base1_q    <= tu_ly_base_w + tx_mof1_q;
                  tx_end_mbpp_q <= tx_rec_q[31:0] + tx_rec_q[63:32] - {27'h0, tx_bpp_q};
                  st_q <= W_TXT0;
                end
              end
              default: begin
                robust_q <= robust_q + 1;
                tx_bad_q <= 1'b1;
                st_q <= W_TXR0;          // zeros / dropped store
              end
            endcase
          end
          // ---- texel fetch loop --------------------------------------
          // W_TXT0 computes the byte address of gather point tx_gi_q,
          // probes the texture cache, and either reads the SRAM word
          // (hit) or walks an 8-beat line fill (miss).  Border points
          // skip memory entirely.
          W_TXT0: begin
            if (tx_weights_pending_q) begin
              for (int tap = 0; tap < 4; tap++) begin
                tx_gw_q[tap] <= tx_weight_w[tap];
                if (tx_mt1_q != 5'h1F) tx_gw_q[4+tap] <= tx_weight_w[4+tap];
              end
            end
            tx_ta_q  <= txt0_ta_w;
            tx_brd_q <= tx_gb_q[tx_gi_q[2:0]];
            // Seam-2: a tap whose quad lane was prefetched skips the whole
            // fetch/decode — decode the stashed texel and go straight to W_TXA.
            if (TexUnitEn && (tx_gi_q[1:0] != 2'd0) && tu_qv_q[tx_gi_q[1:0]]) begin
              for (int c = 0; c < 4; c++) begin tx_ch_q[c] <= '0; tx_fc_q[c] <= '0; end
              if (tu_qf16_q) begin
                for (int c = 0; c < 4; c++)
                  tx_fc_q[c] <= f_f16_f32(tu_qres_q[tx_gi_q[1:0]][c]);
              end else begin
                for (int c = 0; c < 4; c++)
                  tx_ch_q[c] <= {tu_qres_q[tx_gi_q[1:0]][c][7:0],
                                 tu_qres_q[tx_gi_q[1:0]][c][7:0]};
              end
              tu_qv_q[tx_gi_q[1:0]] <= 1'b0;
              st_q <= W_TXA;
            end else begin
              // new 4-tap group: drop any stale prefetch tags (a quad
              // request re-arms them at W_TUW; taps 1..3 consume per-lane)
              if (tx_gi_q[1:0] == 2'd0) tu_qv_q <= 4'b0000;
              unique casez ({tx_gb_q[tx_gi_q[2:0]], tap_end_w > view_end_w, tu_fast_w})
                3'b1??: st_q <= W_TXD;
                3'b01?: begin
                  robust_q <= robust_q + 1;
                  tx_brd_q <= 1'b1;
                  st_q <= W_TXD;
                end
                3'b001: begin
                  tu_isbc_q  <= txd_isbc_w;
                  tu_bcfmt_q <= tu_bcfmt_w;
                  if (tx_gi_q[1:0] == 2'd0) begin
                    for (int g = 0; g < 4; g++) begin
                      for (int k = 0; k < 8; k++) tu_pp_q[g][k] <= tu_pp_w[g][k];
                      tu_ubase_q[g] <= tu_ubase_w[g];
                    end
                    tu_req_v_q <= 1'b0;
                    st_q <= W_TUP0;
                  end else begin
                    tu_blk_q    <= {64'h0, 64'h0, 64'h0, tu_blk_w};
                    tu_tx_q     <= {2'b00, 2'b00, 2'b00, tu_txi_w};
                    tu_ty_q     <= {2'b00, 2'b00, 2'b00, tu_tyi_w};
                    tu_qmask_q  <= 4'b0001;
                    tu_req_v_q  <= 1'b1;
                    st_q <= W_TUQ;
                  end
                end
                default: st_q <= W_TXP;
              endcase
            end
          end
          W_TUP0: begin
            for (int g = 0; g < 4; g++) begin
              tu_pn0_q[g] <= tu_pp_q[g][0] + tu_pp_q[g][1];
              tu_pn1_q[g] <= tu_pp_q[g][2] + tu_pp_q[g][3];
              tu_pn2_q[g] <= tu_pp_q[g][4] + tu_pp_q[g][5];
              tu_pn3_q[g] <= tu_pp_q[g][6] + tu_pp_q[g][7];
            end
            st_q <= W_TUP0B;
          end
          W_TUP0B: begin
            for (int g = 0; g < 4; g++) begin
              tu_plo_q[g] <= tu_pn0_q[g] + tu_pn1_q[g];
              tu_phi_q[g] <= tu_pn2_q[g] + tu_pn3_q[g];
            end
            st_q <= W_TUP0C;
          end
          W_TUP0C: begin
            for (int g = 0; g < 4; g++)
              tu_prod_q[g] <= tu_plo_q[g] + tu_phi_q[g];
            st_q <= W_TUP;
          end
          W_TUP: begin
            for (int g = 0; g < 4; g++) begin
              tu_blk_q[g] <= ({32'h0, tu_qta[g]} & ~64'hF);
              tu_tx_q[g]  <= tu_qtxi[g];
              tu_ty_q[g]  <= tu_qtyi[g];
            end
            tu_qmask_q <= tu_qmask_w;
            tu_req_v_q <= 1'b1;
            st_q       <= W_TUQ;
          end
          // W_TUQ holds the request until the unit is idle, then streams
          // the response / fill service through W_TUW -> W_TXA
          W_TUQ: begin
            if (tu_req_rdy) begin
              tu_req_v_q <= 1'b0;
              st_q <= W_TUW;
            end
          end
          W_TUW: begin
            if (tu_rsp_v) begin
              // decode response -> channels, exactly as W_TXD's isbc /
              // RGBA8-UNORM arms: fp16 -> fp32, else u8 -> replicated u16
              for (int c = 0; c < 4; c++) begin tx_ch_q[c] <= '0; tx_fc_q[c] <= '0; end
              if (tu_rsp_f16) begin
                for (int c = 0; c < 4; c++) tx_fc_q[c] <= f_f16_f32(tu_rsp_rgba[0][c]);
              end else begin
                for (int c = 0; c < 4; c++)
                  tx_ch_q[c] <= {tu_rsp_rgba[0][c][7:0], tu_rsp_rgba[0][c][7:0]};
              end
              // Seam-2: stash every lane's result; taps 1..3 of the group
              // bypass the fetch/decode and consume tu_qres_q via tu_qv_q.
              // (single-lane requests leave tu_qmask_q==4'b0001 -> only the
              // unused lane-0 tag is set, so no tap is ever bypassed.)
              tu_qres_q[0] <= tu_rsp_rgba[0];
              tu_qres_q[1] <= tu_rsp_rgba[1];
              tu_qres_q[2] <= tu_rsp_rgba[2];
              tu_qres_q[3] <= tu_rsp_rgba[3];
              tu_qf16_q    <= tu_rsp_f16;
              tu_qv_q      <= tu_qmask_q;
              st_q <= W_TXA;
            end else if (tu_freq_v) begin
              // unit wants its 128-bit line: latch base, run 2 mem beats
              tuf_addr_q <= tu_faddr;
              tuf_cnt_q  <= 1'b0;
              st_q <= W_TUF0;
            end
          end
          W_TUF0: begin
            if (mem_ready_i) st_q <= W_TUF1;
          end
          W_TUF1: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) robust_q <= robust_q + 1;
              tuf_data_q[tuf_cnt_q] <= mem_rdata_i;
              if (tuf_cnt_q == 1'b0) begin
                tuf_cnt_q <= 1'b1;
                st_q <= W_TUF0;
              end else begin
                st_q <= W_TUW;             // fill_rsp_valid pulses next cycle
              end
            end
          end
          // W_TXP probes the cache tag against the LATCHED tx_ta_q —
          // doing it in W_TXT0 would compare the previous gather
          // point's address (false hits on stale tags/word indices)
          W_TXP: begin
            if (txc_hit_w) begin
              st_q <= W_TXT1;                // SRAM read in port comb
            end else begin
              txc_ln_q    <= txc_vic_q;
              txc_addr_q  <= {tx_ta_q[31:6], 6'b0};
              txc_fi_q    <= '0;
              st_q <= W_TXF0;
            end
          end
          W_TXT1: begin
            // first 8B word captured; a 16B texel needs word+1
            // (second SRAM read issued combinationally below)
            tx_td_q[0] <= txc_rd;
            st_q <= (tx_bpp_q > 5'd8) ? W_TXT2 : W_TXD;
          end
          W_TXT2: begin
            tx_td_q[1] <= txc_rd;
            st_q <= W_TXD;
          end
          // line fill: 8 x 8B beats into the victim line, then retry
          W_TXF0: begin
            if (mem_ready_i) st_q <= W_TXF1;
          end
          W_TXF1: begin
            if (mem_rvalid_i) begin
              // sram write of the beat is driven in the port comb
              if (mem_err_i) robust_q <= robust_q + 1;
              txc_fi_q   <= txc_fi_q + 3'd1;
              txc_addr_q <= txc_addr_q + 32'd8;
              if (txc_fi_q == 3'd7) begin
                txc_v_q[txc_ln_q]   <= 1'b1;
                txc_tag_q[txc_ln_q] <= tx_ta_q[31:6];
                txc_vic_q <= txc_vic_q == 4'(TexCacheLines - 1)
                             ? 4'h0 : txc_vic_q + 4'd1;
                st_q <= W_TXP;             // re-probe filled line
              end else st_q <= W_TXF0;
            end
          end
          // ---- texel decode -------------------------------------------
          // Border points or robust misses decode to the border/zero
          // colour; otherwise the raw bytes expand to either the u16
          // linear channels (UNORM/sRGB), fp32 channels (SFLOAT), or
          // raw ints (UINT) — missing channels are {0,0,0,max}.
          W_TXD: begin
            for (int c = 0; c < 4; c++) begin tx_ch_q[c] <= '0; tx_fc_q[c] <= '0; end
            if (tx_brd_q) begin
              for (int c = 0; c < 4; c++) begin
                tx_ch_q[c] <= f_bord16(tx_bcol_q[2:0], 3'(c));
                tx_fc_q[c] <= border_word_w[c];
              end
            end else if (txd_isbc_w) begin
              // NR6/BC: u_bc_dec already selected the texel inside the 4x4
              // block; expand its u8/fp16 channels like the uncompressed
              // UNORM/sRGB/SFLOAT paths (alpha stays linear under sRGB).
              if (tx_bc_fp16_w) begin
                for (int c = 0; c < 4; c++) tx_fc_q[c] <= f_f16_f32(tx_bc_rgba_w[c]);
              end else if (txd_srgb_w) begin
                tx_ch_q[0] <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[tx_bc_rgba_w[0][7:0]];
                tx_ch_q[1] <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[tx_bc_rgba_w[1][7:0]];
                tx_ch_q[2] <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[tx_bc_rgba_w[2][7:0]];
                tx_ch_q[3] <= {tx_bc_rgba_w[3][7:0], tx_bc_rgba_w[3][7:0]};
              end else begin
                for (int c = 0; c < 4; c++)
                  tx_ch_q[c] <= {tx_bc_rgba_w[c][7:0], tx_bc_rgba_w[c][7:0]};
              end
            end else unique case (txd_fmt_w)
              8'd0: begin tx_ch_q[0] <= {txd_tdw_w[7:0], txd_tdw_w[7:0]}; tx_ch_q[3] <= 16'hFFFF; end
              8'd1: begin tx_ch_q[0] <= {txd_tdw_w[7:0], txd_tdw_w[7:0]}; tx_ch_q[1] <= {txd_tdw_w[15:8], txd_tdw_w[15:8]}; tx_ch_q[3] <= 16'hFFFF; end
              8'd2, 8'd4: begin
                tx_ch_q[txd_bgr_w ? 2 : 0] <= {txd_tdw_w[7:0], txd_tdw_w[7:0]};
                tx_ch_q[1]                 <= {txd_tdw_w[15:8], txd_tdw_w[15:8]};
                tx_ch_q[txd_bgr_w ? 0 : 2] <= {txd_tdw_w[23:16], txd_tdw_w[23:16]};
                tx_ch_q[3]                 <= {txd_tdw_w[31:24], txd_tdw_w[31:24]};
              end
              8'd3, 8'd5: begin
                tx_ch_q[txd_bgr_w ? 2 : 0] <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[txd_tdw_w[7:0]];
                tx_ch_q[1]                 <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[txd_tdw_w[15:8]];
                tx_ch_q[txd_bgr_w ? 0 : 2] <= g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[txd_tdw_w[23:16]];
                tx_ch_q[3]                 <= {txd_tdw_w[31:24], txd_tdw_w[31:24]};
              end
              8'd6: for (int c = 0; c < 4; c++) tx_fc_q[c] <= f_f16_f32(txd_tdw_w[{c[1:0], 4'b0} +: 16]);
              8'd7: begin tx_fc_q[0] <= txd_tdw_w[31:0]; tx_fc_q[3] <= 32'h3F80_0000; end
              8'd8: begin tx_fc_q[0] <= txd_tdw_w[31:0]; tx_fc_q[1] <= txd_tdw_w[63:32]; tx_fc_q[3] <= 32'h3F80_0000; end
              8'd9: for (int c = 0; c < 4; c++) tx_fc_q[c] <= txd_tdw_w[{c[1:0], 5'b0} +: 32];
              8'd10: begin tx_fc_q[0] <= txd_tdw_w[31:0]; tx_fc_q[3] <= 32'd1; end
              8'd15: for (int c = 0; c < 4; c++) tx_fc_q[c] <= {24'h0, txd_tdw_w[{c[1:0], 3'b0} +: 8]};
              default: for (int c = 0; c < 4; c++) tx_fc_q[c] <= txd_tdw_w[{c[1:0], 5'b0} +: 32];
            endcase
            if (tx_dref_q) begin
              tx_fc_q[0] <= txd_cmp_w ? 32'h3F80_0000 : 32'h0;
              tx_fc_q[1] <= 32'h0; tx_fc_q[2] <= 32'h0; tx_fc_q[3] <= 32'h0;
            end
            st_q <= W_TXA;
          end
          // ---- accumulate ----------------------------------------------
          W_TXA: begin
            if (tx_gath_q) begin
              // G3a-ii gather: point gi feeds result component gi
              // (the spec-order footprint was built in W_TXC6); the
              // component operand picks the texel channel through the
              // view swizzle
              if (tx_dref_q) begin
                wb_q[ls_lane_q[2:0]][tx_gi_q[1:0]] <= tx_fc_q[0];
                tx_gi_q <= tx_gi_q + 4'd1;
                st_q <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXN : W_TXT0;
              end else if (tx_isint_q) begin
                wb_q[ls_lane_q[2:0]][tx_gi_q[1:0]] <=
                  txa_gs_w == 3'd1 ? 32'h0 : txa_gs_w == 3'd2 ? 32'd1 : tx_fc_q[txa_gs_w - 3'd3];
                tx_gi_q <= tx_gi_q + 4'd1;
                st_q <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXN : W_TXT0;
              end else if (tx_isflt_q) begin
                for (int c = 0; c < VEC; c++)
                  if (tx_gi_q[1:0] == 2'(c))
                    wb_q[ls_lane_q[2:0]][c] <= f_swz_u32(txa_gs_w, tx_fc_q, 32'h3F80_0000);
                tx_gi_q <= tx_gi_q + 4'd1;
                st_q <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXN : W_TXT0;
              end else begin
                txfa_q[0] <= f_swz_u16(txa_gs_w, tx_ch_q);
                ncomp_q <= 4'd1;
                jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},
                     {2'd0, S_TX}, 7'h0, 7'h0, 1, 0, W_TXG0);
              end
            end else if (tx_isint_q) begin
              // single-point raw result: swizzle into wb directly
              for (int c = 0; c < VEC; c++)
                wb_q[ls_lane_q[2:0]][c] <= f_swz_u32(txa_s_q[c], tx_fc_q, 32'd1);
              st_q <= W_TXR0;
            end else if (tx_isflt_q || tx_dref_q) begin
              // fp32 accumulate: stage texel into t1 row, then
              // i2f(W)*2^-24 -> FMADD into the t2 row accumulator;
              // dref ops ride this path with fc[0] = compare result
              for (int c = 0; c < VEC; c++)
                t1_q[ls_lane_q[2:0]][c] <= tx_fc_q[c];
              txfa_q[0] <= {6'h0, txa_fw_prod_w};
              ncomp_q <= 4'd1;
              jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},
                   {2'd1, S_TX}, 7'h0, 7'h0, 1, 0, W_TXA2);
            end else begin
              st_q <= W_TXA1A;
            end
          end
          W_TXA1A: begin
            st_q <= W_TXA1B;
          end
          W_TXA1B: begin
            for (int c = 0; c < 4; c++) begin
              if (txa_mip1_q)
                tx_acc1_q[c] <= tx_acc1_q[c] + {7'h0, txa_prod_q[c]};
              else
                tx_acc_q[c]  <= tx_acc_q[c]  + {7'h0, txa_prod_q[c]};
            end
            tx_gi_q <= tx_gi_q + 4'd1;
            st_q    <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXR0 : W_TXT0;
          end
          W_TXA2: begin                        // w_f = i2f(W) * 2^-24
            txfa_q[0] <= 32'h3380_0000;   // 2^-24 (gw<=2^16, mf<=2^8)
            ncomp_q <= 4'd1;
            jset(0, 5'd2, {2'd1, S_T0}, {2'd1, S_TX},
                 {2'd0, S_ZERO}, 1, 0, W_TXA3);
          end
          W_TXA3: begin                        // acc[c] += w * t[c]
            ncomp_q <= 4'd4;                   // all channels, not
            jset(0, 5'd3, {2'd1, S_T0}, {2'd0, S_T1},   // just comp0
                 {2'd0, S_T2}, 3, 0, W_TXA4);
          end
          W_TXA4: begin
            tx_gi_q <= tx_gi_q + 4'd1;
            st_q <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXR0 : W_TXT0;
          end
          // ---- per-lane result ---------------------------------------
          W_TXR0: begin
            unique casez ({!tx_rec_q[72] || tx_bad_q, tx_dref_q, tx_isint_q, tx_isflt_q})
              4'b1???: begin
                if (opc_q != 16'd99)
                  for (int l = 0; l < LAN; l++)
                    if (ls_lane_q[2:0] == 3'(l))
                      for (int c = 0; c < VEC; c++) wb_q[l][c] <= '0;
                st_q <= W_TXN;
              end
              4'b01??: begin
                for (int l = 0; l < LAN; l++)
                  if (ls_lane_q[2:0] == 3'(l)) begin
                    wb_q[l][0] <= t2_q[l][0];
                    wb_q[l][1] <= 32'h0;
                    wb_q[l][2] <= 32'h0;
                    wb_q[l][3] <= 32'h0;
                  end
                st_q <= W_TXN;
              end
              4'b001?: st_q <= W_TXN;
              4'b0001: begin
                for (int l = 0; l < LAN; l++)
                  if (ls_lane_q[2:0] == 3'(l))
                    for (int c = 0; c < VEC; c++)
                      wb_q[l][c] <= f_swz_f32(txa_s_q[c], t2_q[l]);
                st_q <= W_TXN;
              end
              default: begin
                for (int c = 0; c < 4; c++)
                  txfa_q[c] <= {16'h0, swizzled_w[c]};
                ncomp_q <= 4'd4;
                jset(2, {1'b1, fpnew_pkg::RNE[2:0], 1'b1},
                     {2'd0, S_TX}, 7'h0, 7'h0, 1, 0, W_TXR1);
              end
            endcase
          end
          W_TXR1: begin
            txfa_q[0] <= 32'h3780_0080;   // 1/65535
            ncomp_q <= 4'd4;
            jset(0, 5'd2, {2'd0, S_T0}, {2'd1, S_TX},
                 {2'd0, S_ZERO}, 0, 0, W_TXN);
          end
          W_TXN: begin
            if (ls_lane_q + 4'd1 < LAN) begin
              ls_lane_q <= ls_lane_q + 4'd1;
              st_q <= W_TX1;
            end else begin
              ls_lane_q <= '0;
              tx_1lane_q <= 1'b0;
              st_q <= (opc_q == 16'd99) ? W_NEXT : W_WB;
            end
          end
          // ---- store encode (op99): value channels -> texel bytes ----
          W_TXE0: begin
            txc_fi_q <= '0;
            tx_wbe_q <= (tx_bpp_q < 5'd8)
                        ? ((8'hFF >> (4'd8 - {1'b0, tx_bpp_q[2:0]})) <<
                           tx_ta_q[2:0])
                        : 8'hFF;
            unique casez ({txe_byte_w, txe_raw_w, tx_isf16_q})
              3'b1??: begin
                tx_stb_q <= {96'h0,
                             va_q[2][ls_lane_q[2:0]][3][7:0],
                             va_q[2][ls_lane_q[2:0]][2][7:0],
                             va_q[2][ls_lane_q[2:0]][1][7:0],
                             va_q[2][ls_lane_q[2:0]][0][7:0]};
                st_q <= W_TXWP;
              end
              3'b01?: begin
                for (int c = 0; c < 4; c++)
                  tx_stb_q[32 * c +: 32] <= (4'(c) < tx_nch_q) ? va_q[2][ls_lane_q[2:0]][c] : 32'h0;
                st_q <= W_TXWP;
              end
              3'b001: begin
                tx_stb_q[127:64] <= 64'h0;
                for (int c = 0; c < 4; c++)
                  tx_stb_q[16 * c +: 16] <= (4'(c) < tx_nch_q) ? txe_f16_q[c] : 16'h0;
                st_q <= W_TXWP;
              end
              default: begin
                tx_stb_q <= '0;
                for (int c = 0; c < 4; c++)
                  txfa_q[c] <= f_f01(va_q[2][ls_lane_q[2:0]][c]);
                for (int c = 0; c < 4; c++)
                  t0_q[ls_lane_q[2:0]][c] <=
                    (tx_issr_q && c < 3) ? 32'h477F_FF00   // 65535.0f
                                         : 32'h437F_0000;  // 255.0f
                ncomp_q <= 4'd4;
                jset(0, 5'd2, {2'd0, S_TX}, {2'd0, S_T0},
                     {2'd0, S_ZERO}, 1, 0, W_TXE1);
              end
            endcase
          end
          W_TXE1: begin
            tx_se_c_q  <= '0;
            tx_se_lo_q <= '0;
            tx_se_hi_q <= 8'd255;
            jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b0},
                 {2'd0, S_T0}, 7'h0, 7'h0, 2, 0, W_TXE2);
          end
          W_TXE2: begin
            if (txe_search_w) begin
              if (g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[txe2_mid_w] <= txe2_x16_w)
                tx_se_lo_q <= txe2_mid_w;
              else
                tx_se_hi_q <= txe2_mid_w - 8'd1;
            end else begin
              tx_se_i_q[tx_se_c_q] <= txe2_u8v_w;
              tx_se_c_q  <= tx_se_c_q + 3'd1;
              tx_se_lo_q <= '0;
              tx_se_hi_q <= 8'd255;
              if (txe2_last_w) begin
                for (int c = 0; c < 4; c++)
                  if (txe_store_w[c])
                    tx_stb_q[8*c +: 8] <= txe_byte_data_w[c];
                st_q <= W_TXWP;
              end
            end
          end
          // ---- store beats --------------------------------------------
          W_TXWP: begin
            tx_wdat_q <= tx_stb_q[63:0] << {tx_ta_q[2:0], 3'b000};
            st_q      <= W_TXW0;
          end
          W_TXW0: begin
            if (txc_fi_q == 3'd0)
              for (int c = 0; c < TexCacheLines; c++)
                if (txc_v_q[c] && txc_tag_q[c] == tx_ta_q[31:6])
                  txc_v_q[c] <= 1'b0;
            if (mem_ready_i) st_q <= W_TXW1;
          end
          W_TXW1: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) robust_q <= robust_q + 1;
              if (tx_bpp_q > 5'd8 && txc_fi_q == 3'd0) begin
                tx_ta_q  <= tx_ta_q + 32'd8;
                tx_stb_q <= {64'h0, tx_stb_q[127:64]};
                txc_fi_q <= 3'd1;
                st_q <= W_TXWP;
              end else st_q <= W_TXN;
            end
          end
          // ---- query results -------------------------------------------
          W_TXQ: begin
            unique case (opc_q)
              16'd106:                      // OpImageQueryLevels
                wb_q[ls_lane_q[2:0]][0] <= {27'h0, tx_lvl_q};
              16'd103: begin                // OpImageQuerySizeLod
                wb_q[ls_lane_q[2:0]][0] <= {16'h0, tx_w0_q};
                wb_q[ls_lane_q[2:0]][1] <= {16'h0, tx_h0_q};
                if (tx_rec_q[126:124] == 3'd1)
                  wb_q[ls_lane_q[2:0]][2] <=
                    {16'h0, tx_rec_q[143:128]};
              end
              default: begin                // OpImageQuerySize
                wb_q[ls_lane_q[2:0]][0] <= tx_rec_q[95:80];
                wb_q[ls_lane_q[2:0]][1] <= tx_rec_q[111:96];
                if (tx_rec_q[126:124] == 3'd1)
                  wb_q[ls_lane_q[2:0]][2] <=
                    {16'h0, tx_rec_q[143:128]};
              end
            endcase
            st_q <= W_TXN;
          end
          // ---- G3a-ii tails ------------------------------------------
          // W_TXG0/G1: gather UNORM channel normalize — t0 = i2f(ch16)
          // already landed; scale by 1/65535 then write result comp
          W_TXG0: begin
            txfa_q[0] <= 32'h3780_0080;   // 1/65535
            ncomp_q <= 4'd1;
            jset(0, 5'd2, {2'd0, S_T0}, {2'd1, S_TX},
                 {2'd0, S_ZERO}, 2, 0, W_TXG1);
          end
          W_TXG1: begin
            wb_q[ls_lane_q[2:0]][tx_gi_q[1:0]] <=
              t1_q[ls_lane_q[2:0]][0];
            tx_gi_q <= tx_gi_q + 4'd1;
            st_q <= (tx_gi_q + 4'd1 >= tx_gn_q) ? W_TXN : W_TXT0;
          end
          // W_TXQ0/Q1: OpImageQueryLod — comp0 = clamped λ (the q4.4
          // `le` of W_TXC2 additionally clamped to the mip range),
          // comp1 = the raw λ stashed in tx_qraw_q
          W_TXQ0: begin
            txfa_q[0] <= 32'(txq0_lec_w);
            ncomp_q <= 4'd1;
            jset(2, {1'b0, fpnew_pkg::RNE[2:0], 1'b1},
                 {2'd0, S_TX}, 7'h0, 7'h0, 1, 0, W_TXQ1);
          end
          W_TXQ1: begin                  // λ_clamped = le * 2^-4
            txfa_q[0] <= 32'h3D80_0000;   // 0.0625f
            wb_q[ls_lane_q[2:0]][1] <= tx_qraw_q;
            wb_q[ls_lane_q[2:0]][2] <= 32'h0;
            wb_q[ls_lane_q[2:0]][3] <= 32'h0;
            ncomp_q <= 4'd1;
            jset(0, 5'd2, {2'd0, S_T0}, {2'd1, S_TX},
                 {2'd0, S_ZERO}, 0, 0, W_TXN);   // -> wb[0]
          end
          // post-resolve bounds check for the resource access
          W_LSC: begin
            unique casez ({!ls_in_bounds_w,
                           !ls_store_q && !ls_atom_q && lb_v_q && (lb_a_q == lb_addr[63:3])})
              2'b1?: begin
                // pragma translate_off
`ifndef SYNTHESIS
                if ($test$plusargs("dbg_rob"))
                  $display("[rob] LSC lane=%0d bok=%b off=%0h bsz=%0h st=%b",
                           ls_lane_q, ls_bok_q, ls_off_q, ls_bsz_q, ls_store_q);
`endif
                // pragma translate_on
                robust_q <= robust_q + 1;
                if (!ls_store_q) begin
                  for (int c = 0; c < VEC; c++)
                    if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                  if (at_64_q) wb_q[ls_lane_q[2:0]][1] <= '0;
                end
                ls_pair_q <= 1'b0;
                st_q <= W_LSA;
              end
              2'b01: begin
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++)
                    if (ls_lane_wc_oh_w[l][c])
                      wb_q[l][c] <= lb_res_w;
                ls_pair_q <= 1'b0;
                ls_adv();
              end
              default: begin
                ls_addr_q <= ls_bind_q + {32'h0, ls_off_q};
                ls_pair_q <= ls_pair_w;
                st_q <= ls_atom_q ? W_ATR
                                  : (ls_req_v && mem_ready_i ? W_LS2 : W_LS1);
              end
            endcase
          end
          // mem_re_o/mem_we_o hold until mem_ready_i; a masked-out
          // store lane issues nothing and skips the wait
          W_LS1: begin
            if (mem_re_o || mem_we_o) begin
              if (mem_ready_i) st_q <= W_LS2;
            end else st_q <= W_LSA;
          end
          // waits the one response (write B included); err returns
          // zero and counts as an out-of-range robust access
          W_LS2: begin
            if (mem_rvalid_i) begin
              unique casez ({ls_pair_q, ls_load_plain_w})
                2'b1?: begin
                  if (mem_err_i) robust_q <= robust_q + 2;
                  if (ls_load_plain_w) begin
                    if (!mem_err_i) begin
                      lb_v_q <= 1'b1; lb_a_q <= ls_addr_q[63:3];
                      lb_d_q <= mem_rdata_i;
                    end
                    wb_q[ls_lane_q[2:0]][ls_wc] <=
                      mem_err_i ? 32'h0 : mem_rdata_i[31:0];
                    wb_q[ls_lane_q[2:0]][ls_wc + 1] <=
                      mem_err_i ? 32'h0 : mem_rdata_i[63:32];
                  end
                  unique casez ({ls_comp_pair_more_w,
                                 ls_lane_q[2:0] != 3'(LAN - 1) && !ls_lane_q[3]})
                    2'b1?: begin ls_comp_q <= ls_comp_q + 2; st_q <= W_LS0; end
                    2'b01: begin ls_comp_q <= '0; ls_lane_q <= ls_lane_q + 1; st_q <= W_LS0; end
                    default: begin ls_comp_q <= '0; ls_lane_q <= '0; st_q <= ls_ret_w; end
                  endcase
                end
                2'b01: begin
                  if (mem_err_i) robust_q <= robust_q + 1;
                  if (!mem_err_i) begin
                    lb_v_q <= 1'b1; lb_a_q <= ls_addr_q[63:3];
                    lb_d_q <= mem_rdata_i;
                  end
                  for (int l = 0; l < LAN; l++)
                    for (int c = 0; c < VEC; c++)
                      if (ls_lane_wc_oh_w[l][c])
                        wb_q[l][c] <= mem_res_w;
                  ls_adv();
                end
                default: begin
                  if (mem_err_i) robust_q <= robust_q + 1;
                  ls_adv();
                end
              endcase
            end
          end
          W_SSB: st_q <= W_SSB1;              // sb/sc issued
          W_SSB1: begin
            unique casez ({ls_vec_q, ls_sc_q == APU_SH_SC_WORKGROUP})
              2'b1?: begin
                for (int l = 0; l < LAN; l++) begin
                  if (act_w[l] && !ls_store_q) begin
                    if ((ls_offv_q[l] >> 2) >= SCW || ls_offv_q[l] >= {16'h0, escratch_q})
                      wb_q[l][ls_wc] <= '0;
                    else
                      wb_q[l][ls_wc] <= scb_rdata[l];
                  end
                end
                robust_q <= robust_q + {28'h0, vrob_cnt_w};
                if (ls_comp_q + 1 < ls_mw) begin
                  ls_comp_q <= ls_comp_q + 1;
                  st_q <= W_LS0;
                end else begin
                  ls_comp_q <= '0; ls_lane_q <= '0;
                  st_q <= ls_ret_w;
                end
              end
              2'b01: begin
                if ((|ls_off_q[31:16]) || (ls_off_q[15:2] >= 14'(SLW)) ||
                    (ls_off_q[15:0] >= eslab_q)) begin
                  robust_q <= robust_q + 1;
                  if (!ls_store_q)
                    for (int c = 0; c < VEC; c++)
                      if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                end else if (!ls_store_q) begin
                  for (int c = 0; c < VEC; c++)
                    if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= sb_rdata;
                end
                ls_adv();
              end
              default: begin
                if ((|ls_off_q[31:16]) || (ls_off_q[15:2] >= 14'(SCW)) ||
                    (ls_off_q[15:0] >= escratch_q)) begin
                  // pragma translate_off
`ifndef SYNTHESIS
                  if ($test$plusargs("dbg_rob"))
                    $display("[rob] SSB lane=%0d sc=%0d off=%0h escr=%0h st=%b",
                             ls_lane_q, ls_sc_q, ls_off_q, escratch_q,
                             ls_store_q);
`endif
                  // pragma translate_on
                  robust_q <= robust_q + 1;
                  if (!ls_store_q)
                    for (int c = 0; c < VEC; c++)
                      if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= '0;
                end else if (!ls_store_q) begin
                  for (int c = 0; c < VEC; c++)
                    if (!ls_wc[2] && ls_wc[1:0] == 2'(c)) wb_q[ls_lane_q[2:0]][c] <= sc_rdata;
                end
                ls_adv();
              end
            endcase
          end
          W_LSA: ls_adv();
          // load matrix: flush the assembled column row into the RF
          W_MLF: begin
            lcc_q <= '0; ls_lane_q <= '0;
            if (lrc_q + 1 < ls_ccl) begin
              lrc_q <= lrc_q + 1; st_q <= W_LS0;
            end else begin
              lrc_q <= '0; ls_comp_q <= '0; st_q <= W_NEXT;
            end
          end
          // ---------------- whole-aggregate OpLoad / OpStore -----------
          // The walk keeps a stack of open composite types.  Each frame
          // holds the byte offset of its next child and the stride to
          // the one after, so no multiplier is needed.  W_AGN picks the
          // next child of the top frame: a vector component is a leaf;
          // a matrix column opens a vector frame; an array element or
          // struct member opens its type through W_AG0/W_AG1.
          W_AG0: st_q <= W_AG1;                  // type row read issued
          W_AG1: begin
            if (ty_kind != APU_SH_TK_VEC && ty_kind != APU_SH_TK_MAT &&
                !f_isagg(ty_kind)) begin
              // scalar: one word at the child's own offset
              ag_lf_q <= ag_cb_q; st_q <= W_AGL;
            end else if (ag_sp_q >= 4'(AGD)) begin
              // nesting deeper than the walk stack: truthful fault
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              ls_agg_q <= 1'b0;
              st_q <= W_DONE;
            end else begin
              agf_i_q[ag_sp_q[2:0]] <= '0;
              agf_c_q[ag_sp_q[2:0]] <= ag_cb_q;
              agf_m_q[ag_sp_q[2:0]] <= ag_cm_q;
              agf_r_q[ag_sp_q[2:0]] <= ag_cr_q;
              ag_sp_q <= ag_sp_q + 4'd1;
              st_q <= W_AGN;
              unique case (ty_kind)
                APU_SH_TK_VEC: begin
                  agf_k_q[ag_sp_q[2:0]] <= 2'd3;
                  agf_n_q[ag_sp_q[2:0]] <= 16'(f_nc(ty_comps));
                  agf_s_q[ag_sp_q[2:0]] <= 16'd4;
                end
                APU_SH_TK_MAT: begin
                  // column-major: columns MatrixStride apart, components
                  // 4 apart.  Row-major: the two steps swap.  An
                  // undecorated uniform matrix is 16 bytes per column.
                  agf_k_q[ag_sp_q[2:0]] <= 2'd2;
                  agf_n_q[ag_sp_q[2:0]] <= 16'(ty_cols);
                  agf_a_q[ag_sp_q[2:0]] <= 16'(f_nc(ty_comps));
                  agf_s_q[ag_sp_q[2:0]] <= ag_cr_q ? 16'd4 : ag_ms;
                  agf_m_q[ag_sp_q[2:0]] <= ag_cr_q ? ag_ms : 16'd4;
                end
                APU_SH_TK_ARRAY: begin
                  agf_k_q[ag_sp_q[2:0]] <= 2'd1;
                  agf_n_q[ag_sp_q[2:0]] <= ty_len;
                  agf_a_q[ag_sp_q[2:0]] <= 16'(ty_elem);
                  agf_s_q[ag_sp_q[2:0]] <= ty_stride;
                  // no ArrayStride: the element's natural size
                  if (ty_stride == 16'h0) st_q <= W_AGE0;
                end
                default: begin                   // struct
                  agf_k_q[ag_sp_q[2:0]] <= 2'd0;
                  agf_n_q[ag_sp_q[2:0]] <= 16'(ty_nmemb);
                  agf_a_q[ag_sp_q[2:0]] <= ty_mbase;
                  agf_s_q[ag_sp_q[2:0]] <= '0;
                end
              endcase
            end
          end
          W_AGE0: st_q <= W_AGE1;                // element type row read
          W_AGE1: begin
            agf_s_q[ag_top] <= (ty_size != 16'h0) ? ty_size : 16'd4;
            st_q <= W_AGN;
          end
          W_AGN: begin
            if (ag_sp_q == 4'h0) begin
              // walk ran out before the word count: nothing more to do
              ls_agg_q <= 1'b0; ls_comp_q <= '0; st_q <= W_NEXT;
            end else if (agf_i_q[ag_top] >= agf_n_q[ag_top]) begin
              ag_sp_q <= ag_sp_q - 4'd1;         // frame done
            end else begin
              agf_i_q[ag_top] <= agf_i_q[ag_top] + 16'd1;
              agf_c_q[ag_top] <= agf_c_q[ag_top] + {16'h0, agf_s_q[ag_top]};
              unique case (agf_k_q[ag_top])
                2'd3: begin                      // vector component
                  ag_lf_q <= agf_c_q[ag_top]; st_q <= W_AGL;
                end
                2'd2: begin                      // matrix column
                  if (ag_sp_q >= 4'(AGD)) begin
                    done_code_q <= APU_SH_DONE_FAULT;
                    fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
                    ls_agg_q <= 1'b0;
                    st_q <= W_DONE;
                  end else begin
                    agf_k_q[ag_sp_q[2:0]] <= 2'd3;
                    agf_i_q[ag_sp_q[2:0]] <= '0;
                    agf_n_q[ag_sp_q[2:0]] <= agf_a_q[ag_top];
                    agf_c_q[ag_sp_q[2:0]] <= agf_c_q[ag_top];
                    agf_s_q[ag_sp_q[2:0]] <= agf_m_q[ag_top];
                    ag_sp_q <= ag_sp_q + 4'd1;
                  end
                end
                2'd1: begin                      // array element
                  ag_ct_q <= agf_a_q[ag_top][9:0];
                  ag_cb_q <= agf_c_q[ag_top];
                  ag_cm_q <= agf_m_q[ag_top];
                  ag_cr_q <= agf_r_q[ag_top];
                  st_q <= W_AG0;
                end
                // struct member: the frame's stride is 0, so its
                // offset stays the struct base; the member row adds
                // Offset.  W_AGM0 reads row (member base + cursor), so
                // the cursor moves in W_AGM1 instead.
                default: begin
                  agf_i_q[ag_top] <= agf_i_q[ag_top];
                  st_q <= W_AGM0;
                end
              endcase
            end
          end
          W_AGM0: st_q <= W_AGM1;                // member row read issued
          W_AGM1: begin
            ag_ct_q <= mb_ty;
            ag_cb_q <= agf_c_q[ag_top] + {16'h0, mb_off};
            ag_cm_q <= mb_mst;
            ag_cr_q <= mb_fl[4];                 // RowMajor member
            agf_i_q[ag_top] <= agf_i_q[ag_top] + 16'd1;
            st_q <= W_AG0;
          end
          W_AGL: begin                           // one leaf offset out
            ag_o_q[ag_k_q[1:0]] <= ag_lf_q;
            ag_k_q <= ag_k_q + 3'd1;
            ag_w_q <= ag_w_q + 16'd1;
            if (ag_k_q == 3'd3 || ag_w_q + 16'd1 >= ag_lw_q)
              // row gathered: stage the value row (store) and serve it
              st_q <= (ls_store_q && otag_q[1] != APU_SH_RT_CONST)
                      ? W_AGS0 : W_LS0;
            else
              st_q <= W_AGN;
          end
          W_AGS0: st_q <= W_AGS1;                // value row read issued
          W_AGS1: begin
            ma_q <= rf_rdata;
            st_q <= W_LS0;
          end
          W_AGF: st_q <= W_AGR;                  // result row written
          W_AGR: begin
            ag_row_q <= ag_row_q + 14'd1;
            ag_k_q <= '0;
            if (ag_w_q >= ag_lw_q) begin
              ls_agg_q <= 1'b0; ls_comp_q <= '0; st_q <= W_NEXT;
            end else
              st_q <= W_AGN;
          end
          // ---------------- whole-aggregate copy (83 / 400) -------------
          W_AC0: st_q <= W_AC1;                  // source row read issued
          W_AC1: begin                           // result row written
            if ({ag_row_q, 2'b00} + 16'd4 >= ag_lw_q)
              st_q <= ac_ret_q;
            else begin
              ag_row_q <= ag_row_q + 14'd1; st_q <= W_AC0;
            end
          end
          // ---------------- aggregate word mover ------------------------
          W_MV0: st_q <= W_MV1;                  // source row read issued
          W_MV1: begin                           // hold the word per lane
            st_q <= W_MV2;
          end
          W_MV2: begin                           // word written (port)
            mv_ci_q <= mv_ci_q + 16'd1;
            if (mv_sp_q + 3'd1 >= mv_sw_q) begin
              mv_sp_q <= '0; mv_sr_q <= mv_sr_q + 14'd1;
            end else mv_sp_q <= mv_sp_q + 3'd1;
            if (mv_dp_q + 3'd1 >= mv_dw_q) begin
              mv_dp_q <= '0; mv_dr_q <= mv_dr_q + 14'd1;
            end else mv_dp_q <= mv_dp_q + 3'd1;
            mv_n_q <= mv_n_q - 16'd1;
            st_q <= (mv_n_q <= 16'd1) ? mv_ret_q : W_MV0;
          end
          // ---------------- literal walk over a value's type ------------
          // CompositeExtract / Insert indices are literals in ops_q;
          // each step adds the selected part's flat word offset.
          W_AW0: st_q <= W_AW1;                  // type row read issued
          W_AW1: begin
            if (16'(aw_k_q) + 16'd1 >= wc_q) begin
              // no literal left: aw_off_q is the part's word offset
              mv_n_q <= aw_ins_q ? ot_lw_q : rlw_q;
              mv_sc_q  <= (otag_q[0] == APU_SH_RT_CONST);
              mv_cst_q <= ocst_q[0];
              mv_sb_q  <= oidx_q[0];
              mv_db_q  <= wreg_q;
              mv_ret_q <= W_NEXT;
              if (aw_ins_q) begin
                // object (slot 0, whole) -> result at the offset
                mv_sr_q <= '0; mv_sp_q <= '0; mv_ci_q <= '0;
                mv_sw_q <= (ot_kind_q == APU_SH_TK_MAT) ? ot_comps_q : 3'd4;
                mv_dr_q <= aw_off_q[15:2]; mv_dp_q <= {1'b0, aw_off_q[1:0]};
                mv_dw_q <= 3'd4;
                st_q <= (ot_lw_q == 16'h0) ? W_NEXT : W_MV0;
              end else begin
                // composite (slot 0) at the offset -> result (whole)
                mv_sr_q <= aw_off_q[15:2]; mv_sp_q <= {1'b0, aw_off_q[1:0]};
                mv_ci_q <= aw_off_q; mv_sw_q <= 3'd4;
                mv_dr_q <= '0; mv_dp_q <= '0;
                mv_dw_q <= (rkind_q == APU_SH_TK_MAT) ? 3'(f_nc(rcomps_q))
                                                      : 3'd4;
                st_q <= (rlw_q == 16'h0) ? W_NEXT : W_MV0;
              end
            end else begin
              unique case (ty_kind)
                APU_SH_TK_STRUCT: begin
                  cmb_q <= 10'(ty_mbase + ops_q[aw_k_q[4:0]][15:0]);
                  st_q <= W_AWM0;
                end
                APU_SH_TK_ARRAY: begin
                  aw_ty_q <= ty_elem; st_q <= W_AWE0;
                end
                APU_SH_TK_MAT: begin               // column inside a value -> W_AWE2
                  aw_prod_q <= aw_column_w;
                  aw_phi_q  <= 16'h0;
                  aw_ty_q   <= ty_elem;
                  st_q      <= W_AWE2;
                end
                default: begin                     // vector component
                  aw_off_q <= aw_off_q + ops_q[aw_k_q[4:0]][15:0];
                  aw_ty_q <= ty_elem; aw_k_q <= aw_k_q + 6'd1;
                  st_q <= W_AW0;
                end
              endcase
            end
          end
          W_AWM0: st_q <= W_AWM1;                // member row read issued
          W_AWM1: begin
            aw_off_q <= aw_off_q + {2'b00, mb_woff};
            aw_ty_q <= mb_ty; aw_k_q <= aw_k_q + 6'd1;
            st_q <= W_AW0;
          end
          W_AWE0: begin
            aw_idx_q <= ops_q[aw_k_q[4:0]][15:0];
            st_q     <= W_AWE1;
          end
          W_AWE1: begin
            aw_lw_q <= ty_lw;
            st_q    <= W_AWE1B;
          end
          W_AWE1B: begin
            aw_prod_q <= aw_partial[0];
            aw_phi_q  <= aw_partial[1];
            st_q      <= W_AWE2;
          end
          W_AWE2: begin
            aw_off_q <= aw_off_q + (aw_prod_q + {aw_phi_q[7:0], 8'h00});
            aw_k_q   <= aw_k_q + 6'd1;
            st_q     <= W_AW0;
          end
          // ---------------- struct / array CompositeConstruct -----------
          // constituent k is ops_q[2+k]; the destination cursor runs on
          W_AK0: begin                           // regmap row read issued
            st_q <= W_AK1;
          end
          W_AK1: begin
            ak_tag_q <= rm_tag; ak_idx_q <= rm_idx[RI-1:0];
            ak_ty_q <= rm_tid;
            st_q <= W_AK2;
          end
          W_AK2: st_q <= W_AK3;                  // type row read issued
          W_AK3: begin
            mv_n_q   <= ty_lw;
            mv_sc_q  <= (ak_tag_q == APU_SH_RT_CONST);
            mv_cst_q <= const_data_i;
            mv_ci_q  <= '0;
            mv_sb_q  <= ak_idx_q;
            mv_sr_q  <= '0; mv_sp_q <= '0;
            mv_sw_q  <= (ty_kind == APU_SH_TK_MAT) ? 3'(f_nc(ty_comps))
                                                   : 3'd4;
            mv_ret_q <= W_AKN;
            st_q <= (ty_lw == 16'h0) ? W_AKN : W_MV0;
          end
          W_AKN: begin
            ak_k_q <= ak_k_q + 6'd1;
            st_q <= (16'(ak_k_q) + 16'd4 >= wc_q) ? W_NEXT : W_AK0;
          end
          // store matrix: stage operand column lrc_q into ma_q
          W_SMR0: st_q <= W_SMR1;       // rf read issued in port comb
          W_SMR1: begin
            ma_q <= rf_rdata;
            st_q <= W_LS0;
          end
          // ---------------- G3a-i: OpFunctionCall ---------------------
          // The func row packs {nparams[31:28], param-table base
          // [27:16], first-block word offset [15:0]}; param row p at
          // parm row is {value-rows[RI+3:RI], rf index[RI-1:0]}.
          // Arg rows are copied into the param's registers; pointer
          // params copy verbatim (the pointer word is just data).
          W_FN0: begin                          // func row read issued
            fpk_q <= '0; st_q <= W_FN1;
          end
          W_FN1: begin
            frow_q <= func_data_i;
            wreg_q <= rm_idx[RI-1:0];           // call result RF row
            // result RF row count for the frame (mat=cols, struct=
            // ceil(size/16), else 1)
            resn_q <= (rkind_q == APU_SH_TK_MAT) ? 4'(rcols_q)
                    : f_isagg(rkind_q)
                      ? 4'((32'(rlw_q) + 3) >> 2) : 4'd1;
            if (func_data_i == 32'h0 || fn_csp_ovf_q) begin
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else st_q <= W_FN2;
          end
          // param loop: parm row + the argument's regmap row are read
          // together (W_FN2 drives parm_id_o and rm_id_o)
          W_FN2: begin
            fkr_q <= '0;
            st_q <= (fpk_q >= frow_q[31:28]) ? W_FN6 : W_FN3;
          end
          W_FN3: begin                    // parm row + arg rm arrived
            fpr_q   <= parm_data_i;
            fatag_q <= rm_tag;
            faidx_q <= rm_idx[RI-1:0];
            st_q <= W_FN4;
          end
          W_FN4: st_q <= W_FN5;           // arg row read issued (port)
          W_FN5: begin                    // param row written (port)
            fkr_q <= fkr_q + 1;
            if ({1'b0, fkr_q} + 1 < {1'b0, fpr_q[RI+3:RI]})
              st_q <= W_FN4;
            else begin
              fpk_q <= fpk_q + 1; st_q <= W_FN2;
            end
          end
          // push the frame: return pc, result reg, caller label, the
          // lanes entering (cfln) and the done-with-callee mask (cfdn)
          W_FN6: begin
            cfret_q[wave_q][csp_q[wave_q][4:0]] <=
              pc_q[wave_q] + {6'h0, wc_q};
            cres_q[wave_q][csp_q[wave_q][4:0]]  <= wreg_q;
            cresn_q[wave_q][csp_q[wave_q][4:0]] <= resn_q;
            cclbl_q[wave_q][csp_q[wave_q][4:0]] <= clbl_q[wave_q];
            cfln_q[wave_q][csp_q[wave_q][4:0]]  <= act_w;
            cfdn_q[wave_q][csp_q[wave_q][4:0]]  <= '0;
            ccfn_q[wave_q][csp_q[wave_q][4:0]]  <= cfn_q[wave_q];
            csp_q[wave_q]  <= csp_q[wave_q] + 1;
            pc_q[wave_q]   <= frow_q[15:0];
            insns_q <= insns_q + 1;
            if (budget_exceeded_w) begin
              done_code_q <= APU_SH_DONE_BUDGET;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else st_q <= W_SCHED;
          end
          // ---------------- G3a-i: OpReturnValue ---------------------
          // value-id rm row read (W_FR0), then per-row copy into the
          // frame's result register; W_FRC retires into the cf engine
          // which scrubs the returning lanes like a plain OpReturn
          W_FR0: begin
            fkr_q    <= '0;
            fpr_q    <= 16'(cres_q[wave_q][csp_q[wave_q] - 5'd1]);
            st_q <= W_FR1;
          end
          W_FR1: begin                    // value rm row arrived
            if (fkr_q == 0) begin
              fatag_q <= rm_tag;
              faidx_q <= rm_idx[RI-1:0];
            end
            st_q <= W_FRC;                // source read issued (port)
          end
          W_FRC: begin                    // result row written (port)
            fkr_q <= fkr_q + 1;
            if ({1'b0, fkr_q} + 1 <
                {1'b0, cresn_q[wave_q][csp_q[wave_q] - 5'd1]})
              st_q <= W_FR1;
            else st_q <= W_CF0;           // return bookkeeping path
          end
          // ----------------- G3a-i: SSBO atomic RMW -------------------
          // One lane's RMW at a time; the FSM cannot switch waves
          // outside W_SCHED so the read->write window is indivisible.
          W_ATR: begin                    // read issued (port)
            if (mem_ready_i) st_q <= W_ATC;
          end
          W_ATC: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) begin
                robust_q <= robust_q + 1;
                if (!ls_store_q) begin
                  wb_q[ls_lane_q[2:0]][0] <= '0;
                  if (at_64_q) wb_q[ls_lane_q[2:0]][1] <= '0;
                end
                st_q <= W_LSA;
              end else if (at_64_q) begin
                // 64-bit RMW: at_old64_w is the forwarded/live 8-byte
                // old value; the result commits words 0+1 via wbm 0011.
                at_new64_q <= f_atomic64(at_op_q, at_old64_w,
                                         atb64_w, atc64_w);
                if (!ls_store_q) begin
                  wb_q[ls_lane_q[2:0]][0] <= at_old64_w[31:0];
                  wb_q[ls_lane_q[2:0]][1] <= at_old64_w[63:32];
                end
                // AtomicLoad is read-only — skip the RMW write
                st_q <= (at_op_q == 16'd227) ? W_LSA : W_ATW;
              end else begin
                at_old_q <= at_oldw_w;
                at_new_q <= f_atomic(at_op_q, at_oldw_w, atb_w, atc_w);
                if (!ls_store_q) wb_q[ls_lane_q[2:0]][0] <= at_oldw_w;
                // AtomicLoad is read-only — skip the RMW write
                st_q <= (at_op_q == 16'd227) ? W_LSA : W_ATW;
              end
            end
          end
          W_ATW: begin                    // RMW write issued (port)
            if (mem_ready_i) begin
              at_fwd_v_q  <= 1'b1;
              at_fwd_64_q <= at_64_q;
              at_fwd_a_q <= at_64_q ? {ls_addr_q[63:3], 1'b0}
                                    : ls_addr_q[63:2];
              at_fwd_d_q <= at_64_q ? at_new64_q : {32'h0, at_new_q};
              st_q <= W_LS2;                     // write response wait
            end
          end
          // workgroup/scratch atomic: slab reads in W_ATS0 (lo) and
          // W_ATS0H (hi, 64-bit only); the RMW + old-word capture lands
          // in W_ATS1, which for 64-bit computes at_new64_q and defers
          // the two word writes to W_ATSW0/W_ATSW1 (no response
          // handshake on the slab port).
          W_ATS0: st_q <= at_64_q ? W_ATS0H : W_ATS1;
          W_ATS0H: begin
            // W_ATS0's read data is on the slab port now; issue the hi
            // read and hold the lo word for the W_ATS1 combine.
            at_old64_q[31:0] <=
              (ls_sc_q == APU_SH_SC_WORKGROUP) ? sb_rdata : sc_rdata;
            st_q <= W_ATS1;
          end
          W_ATS1: begin
            if (ats_oob_w) begin
              robust_q <= robust_q + 1;
              if (!ls_store_q) begin
                wb_q[ls_lane_q[2:0]][0] <= '0;
                if (at_64_q) wb_q[ls_lane_q[2:0]][1] <= '0;
              end
              st_q <= W_LSA;
            end else if (!at_64_q) begin
              if (!ls_store_q)
                wb_q[ls_lane_q[2:0]][0] <=
                  (ls_sc_q == APU_SH_SC_WORKGROUP) ? sb_rdata : sc_rdata;
              st_q <= W_LSA;
            end else begin
              // 2-stage 64-bit workgroup/scratch atomic RMW (W_ATS1 -> W_ATS1C -> W_ATSW0):
              // Stage 0 latches SRAM hi word + 64b operands; Stage 1 evaluates f_atomic64!
              at_old64_q[63:32] <= (ls_sc_q == APU_SH_SC_WORKGROUP) ? sb_rdata : sc_rdata;
              at_b64_q          <= atb64_w;
              at_c64_q          <= atc64_w;
              if (!ls_store_q) begin
                wb_q[ls_lane_q[2:0]][0] <= at_old64_q[31:0];
                wb_q[ls_lane_q[2:0]][1] <=
                  (ls_sc_q == APU_SH_SC_WORKGROUP) ? sb_rdata : sc_rdata;
              end
              st_q <= (at_op_q == 16'd227) ? W_LSA : W_ATS1C;
            end
          end
          W_ATS1C: begin
            at_new64_q <= f_atomic64(at_op_q, at_old64_q, at_b64_q, at_c64_q);
            st_q       <= W_ATSW0;
          end
          W_ATSW0: st_q <= W_ATSW1;
          W_ATSW1: st_q <= W_LSA;
          // ----------------- G3a-i: FS-out slot 8 tail ----------------
          // Every started lane writes flags/SampleMask/zero words of
          // the builtin-output slot (word0 FragDepth is written by the
          // shader's own record store).  f8d/f8b carry the pending
          // word. Wait for each write response before changing the
          // record cursor or retiring the wave.
          W_F8A: if (mem_ready_i) st_q <= W_F8B;
          W_F8B: begin
            if (mem_rvalid_i) begin
              if (mem_err_i) robust_q <= robust_q + 1;
              st_q <= W_F8A;
              // write order word2 → word3 → word1: the flags word is
              // staged (below) at least one cycle after wave finish so
              // a kill that retires the wave's last lane in the same
              // edge still lands in dead_q before it is sampled.
              if (f8b_q == 5'd8) begin
                f8b_q <= 5'd12; f8d_q <= '0;
              end else if (f8b_q == 5'd12) begin
                f8b_q <= 5'd4;
                f8d_q <= {31'h0, dead_q[wave_q][f8l_q]};
              end else if (f8_last_lane_w) begin
                // word1 done and no more lanes → the wave retires
                wfin_q[wave_q] <= 1'b1;
                st_q <= W_SCHED;
              end else begin
                // word1 done — advance to next lane's slot-8 via running stride add (0 Mul!)
                f8l_q     <= f8l_q + 1;
                ls_addr_q <= ls_addr_q + 64'(gfx_ostr);
                f8b_q     <= 5'd8;
                f8d_q     <= 32'hFFFF_FFFF;
              end
            end
          end
          // ---------------- G3a-i: Determinant/MatrixInverse ---------
          // Operand matrix columns stage into dtm_q (flat element id
          // c*4+r — column-major matches the RF row-per-column layout
          // and the const flat layout), then DM_PROG runs as scalar
          // per-lane fp jobs through the shared units.
          W_DM0: begin
            if (dmph_q) begin                // flush: dres col → wb
              wb_q <= dres_q[dmcol_q];
              st_q <= W_DMF;
            end else st_q <= W_DM1;          // operand col read issued
          end
          W_DM1: begin                       // stage column dmcol
            for (int l = 0; l < LAN; l++)
              for (int r = 0; r < 4; r++)
                if (r < ot_comps_q)
                  dtm_q[dmcol_q[1:0]][l][r[1:0]] <=
                    (otag_q[0] == APU_SH_RT_CONST)
                      ? ocst_q[0][{(dm_col_base_w + 4'(r)), 5'b0} +: 32]
                      : rf_rdata[l*128 + r*32 +: 32];
            if (dmcol_q + 1 < ot_cols_q) begin
              dmcol_q <= dmcol_q + 1; st_q <= W_DM0;
            end else begin
              dmcol_q <= '0; st_q <= W_DMS;
            end
          end
          // micro-program step issue; HALT retires (det → wb via the
          // program's MOV; inverse → flush phase)
          W_DMS: begin
            if (dm_op == 5'd0) begin         // HALT
              dmph_q <= 1'b1;
              if (xnum_q == 33) st_q <= W_WB;
              else begin dmcol_q <= '0; st_q <= W_DM0; end
            end else begin
              ncomp_q <= 5'd1;               // scalar jobs, comp 0
              // temps/elems carry their bank comp in the dest id —
              // jstore's comp arg would be the scalar-loop tc_q (0),
              // so route it through the jucc/ccc override.
              ccc_q <= dm_dd[1:0];
              jset((dm_op == 5'd7) ? 2'd1 : 2'd0,
                   dm_xo,
                   dm_sa_w, dm_sb_w, dm_sc_w,
                   dm_jdst, 1'b0, W_DMN, 1'b1, 1'b0,
                   dm_ci(dm_sa),
                   dm_ci((dm_op == 5'd8) ? dm_sa : dm_sb),
                   dm_ci(dm_sc),
                   dm_neg, dm_jdtx);
            end
          end
          W_DMN: begin
            dmp_q <= dmp_q + 1; st_q <= W_DMS;
          end
          W_DMF: begin                       // result column written
            if (dmcol_q + 1 < rcols_q) begin
              dmcol_q <= dmcol_q + 1; st_q <= W_DM0;
            end else st_q <= W_NEXT;
          end
          W_WB2: begin
            // Wave-40 Cut-2A: fold W_NEXT's retire/advance + the
            // pick>=0 scheduler pick straight to W_F0 on the 2-row
            // (struct) writeback too — the row-1 rf_we already committed
            // during this W_WB2 cycle, so only the retire moves one
            // cycle earlier.  Same block as the W_WB single-row fold,
            // minus the wb_la_fire_w cutover (N+1's shadow is re-tested
            // at W_F0).  pick<0 / budget-overflow keep the W_NEXT path.
            if (WavePipeEn && (pick_nq >= 0) &&
                !budget_exceeded_w) begin
              pc_q[wave_q] <= pc_q[wave_q] + wc_q;
              insns_q      <= insns_q + 1;
              la_execw_q   <= wave_q;
              xq_q         <= '0;
              sg_fold_q    <= 1'b0; sg_lane_q <= 1'b0;
              xsub_q       <= '0; xcall_q    <= '0;
              ls_agg_q     <= 1'b0;
              ds_v_q       <= 1'b0;
              lb_v_q       <= 1'b0;
              at_fwd_v_q   <= 1'b0;
              if (pick_nq != int'(wave_q)) wsw_q <= wsw_q + 1'b1;
              wave_q       <= RL'(pick_nq);
              st_q         <= W_F0;
            end else begin
              st_q <= W_NEXT;
            end
          end
          W_WB: begin
            // CS-5 5A: fold W_NEXT's retire/advance plus the t_sched
            // pick>=0 branch into this cycle and go straight to W_F0,
            // removing the W_NEXT bubble on every single-row writeback.
            // pick_nq is the comb replica of t_sched's pick evaluated on
            // the SAME (post-N, unchanged across W_WB->W_NEXT) wfin_q /
            // wbar_q / wave_q, so it equals the pick t_sched would compute
            // one cycle later.  Only the pick>=0 case fuses: wb2_q (struct
            // second row), budget overflow (->W_DONE) and no-pick
            // (W_EOW / barrier release) all keep the exact W_NEXT path.
            // Skipping W_NEXT drops one la_ok lookahead-fetch window —
            // perf only (la_fire may fire less often); the live pa_w
            // fetch and the serial W_F0..W_WB correctness path are
            // untouched.
            if (wb_can_fold_w) begin
              pc_q[wave_q] <= pc_q[wave_q] + wc_q;
              insns_q      <= insns_q + 1;
              la_execw_q   <= wave_q;   // N's wave for the RAW gate —
                                        // wave_q is still N's here; the
                                        // wave_q<=pick_nq below lands at
                                        // W_F0/W_PRE, matching W_NEXT+t_sched.
              xq_q         <= '0;
              sg_fold_q    <= 1'b0; sg_lane_q <= 1'b0;
              xsub_q       <= '0; xcall_q    <= '0;
              ls_agg_q     <= 1'b0;
              ds_v_q       <= 1'b0;
              lb_v_q       <= 1'b0;
              at_fwd_v_q   <= 1'b0;      // t_sched's per-pick clear
              if (pick_nq != int'(wave_q)) wsw_q <= wsw_q + 1'b1;
              wave_q       <= RL'(pick_nq);
              if (wb_la_fire_w) begin
                // ---- CS-5b W_WB->W_PRE cutover: commit the N+1 shadow
                // and skip W_F0 as well (W_WB->W_PRE->...->W_WB = 3
                // cy/inst on cutover chains).  The *_q commit mirrors
                // W_F0's la_fire block exactly; wb_same_w selects the
                // same-wave wb_q/va_l operand merge in place of
                // wb_fwd_safe (la_wd0_q has not yet captured wreg_q —
                // that rf_we commits at this same edge).
                if (la_fw_q != 16'hffff) la_fw_q <= la_fw_q + 16'd1;
                wc_q  <= la_wc_l;  opc_q <= la_opc_l;
                fast_q <= 1'b1;    nva_q <= nva_l;   wreg_q <= wreg_l;
                vk_q  <= '0;
                if (rc_row_l.has_rty) begin
                  rkind_q <= rkind_l; rcomps_q <= rcomps_l;
                  rcols_q <= rcols_l; relem_q <= relem_l;
                  rsz_q   <= rsz_l;   rlw_q   <= rlw_l;
                  rsign_q <= rsign_l;
                  rty_v_q <= 1'b1;    rty_id_q <= rty_id_l;
                  ncomp_q <= ncomp_l;
                end else begin
                  ncomp_q <= 4'd1;
                end
                for (int k = 0; k < 3; k++) begin
                  if (rc_kv_l[k]) begin
                    vty_q[k]  <= vty_l[k];  otag_q[k] <= otag_l[k];
                    oidx_q[k] <= oidx_l[k];  oaux_q[k] <= oaux_l[k];
                    oid_q[k]  <= oid_l[k];
                  end
                end
                for (int k = 0; k < 3; k++) begin
                  if (k < 32'(nva_l)) begin
                    if (otag_l[k] == APU_SH_RT_CONST) begin
                      ocst_q[k] <= ocst_l[k];
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          va_q[k][l][c] <= (c == 0 || !(4'(c) < oaux_l[k]))
                                         ? ocst_l[k][31:0]
                                         : ocst_l[k][32 * c +: 32];
                    end else if (wb_same_w && (oidx_l[k] == wreg_q)) begin
                      // same-wave RAW: operand k reads the register this
                      // W_WB writes — merge wb_q over the act_w/wbm_q mask
                      // onto the pre-writeback va_l[k] (same merge as the
                      // W_F0 wb_fwd_safe path).
                      for (int l = 0; l < LAN; l++)
                        for (int c = 0; c < VEC; c++)
                          va_q[k][l][c] <= (act_w[l] && wbm_q[c]) ?
                                            wb_q[l][c] : va_l[k][l][c];
                    end else begin
                      va_q[k] <= va_l[k];
                    end
                  end
                end
                // Wave-40: wb_la_fire_w already implies WavePipeEn; skip
                // the W_PRE bubble for bubble-only opcodes.
                st_q <= f_pre_bypass(la_opc_l) ? W_EX : W_PRE;
              end else begin
                st_q <= W_F0;
              end
            end else begin
              st_q <= wb2_q ? W_WB2 : W_NEXT;
            end
          end
          // ---------------------------------------------------- φ ----
          // OpPhi: pick the pair whose parent == cprev (§7c).  The phi
          // table row is {count, {parent,value}*} packed by shmod.
          W_PH0: begin
            phr_q <= phi_data_i;                 // row for ops_q[1]
            pi_q <= '0; phhit_q <= '0;
            wb_q <= '0;
            wbm_q <= 4'((4'b1 << wbm_res) - 1);
            ph_row_q <= '0;
            st_q <= W_PH1;                       // result rm read issued
          end
          W_PH1: begin
            phv_id_q <= phv_c[9:0];
            if (pi_q == 0 && ph_row_q == 0) wreg_q <= rm_idx[RI-1:0];
            if (pi_q >= ph_npi[2:0]) begin
              // no parent matched → the first pair's value is the
              // model's fallback (t2 stashed at pair 0)
              for (int l = 0; l < LAN; l++)
                for (int c = 0; c < VEC; c++)
                  if (act_w[l] && !phhit_q[l] && 4'(c) < ph_nc)
                    wb_q[l][c] <= t2_q[l][c];
              st_q <= f_isagg(rkind_q) ? W_PHW : W_WB;
            end else st_q <= W_PH2;              // pair rm read issued
          end
          W_PH2: begin                           // pair rm row arrived
            phtag_q <= rm_tag;
            phidx_q <= rm_idx[RI-1:0];
            phaux_q <= rm_aux;
            phm_q <= '0;
            for (int l = 0; l < LAN; l++)
              if (act_w[l] && !phhit_q[l] &&
                  cprev_q[wave_q][l] == php_c[9:0])
                phm_q[l] <= 1'b1;
            st_q <= W_PH3;                       // rf/const read issued
          end
          W_PH3: begin
            for (int l = 0; l < LAN; l++) begin
              for (int c = 0; c < VEC; c++) begin
                if (phm_q[l] && 4'(c) < ph_nc)
                  wb_q[l][c] <= ph_is_cst_q
                    ? (ph_cst_agg_q ? ph_agg_word_w[c]
                                    : (ph_c_lt_aux_q[c] ? const_data_i[32*c +: 32] : const_data_i[31:0]))
                    : rf_rdata[l*128 + c*32 +: 32];
                // pair 0's value is the no-match fallback
                if (pi_q == 0 && act_w[l])
                  t2_q[l][c] <= ph_is_cst_q
                    ? (ph_cst_agg_q ? ph_agg_word_w[c]
                                    : (ph_c_lt_aux_q[c] ? const_data_i[32*c +: 32] : const_data_i[31:0]))
                    : rf_rdata[l*128 + c*32 +: 32];
              end
              if (phm_q[l]) phhit_q[l] <= 1'b1;
            end
            pi_q <= pi_q + 1;
            st_q <= W_PH1;
          end
          W_PHW: begin                           // aggregate phi row
            if (ph_last_w) st_q <= W_NEXT;
            else begin
              ph_row_q <= ph_next_w;
              pi_q <= '0; phhit_q <= '0; wb_q <= '0;
              st_q <= W_PH1;
            end
          end
          // ---------------- aggregate OpSelect --------------------------
          W_SL0: st_q <= W_SL1;                  // object 1 row read
          W_SL1: begin                           // hold it; object 2 read
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                ma_q[l][c] <= (otag_q[1] == APU_SH_RT_CONST)
                  ? ocst_q[1][32 * {ph_row_q[1:0], c[1:0]} +: 32]
                  : rf_rdata[l*128 + c*32 +: 32];
            st_q <= W_SL2;
          end
          W_SL2: begin                           // merge per lane
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                wb_q[l][c] <= (va_q[0][l][0] != 32'h0) ? ma_q[l][c]
                  : (otag_q[2] == APU_SH_RT_CONST)
                    ? ocst_q[2][32 * {ph_row_q[1:0], c[1:0]} +: 32]
                    : rf_rdata[l*128 + c*32 +: 32];
            st_q <= W_SLW;
          end
          W_SLW: begin                           // row written (port)
            if (ph_last_w) st_q <= W_NEXT;
            else begin
              ph_row_q <= ph_next_w; st_q <= W_SL0;
            end
          end
          // ---------------------------------------------------- CF ----
          // control-flow retire: commit the engine's next-state; the
          // block table read for a taken jump is issued combinationally
          // (blk_id_o = cf_jmp) and lands here next cycle.
          W_CF0: begin
            if (!cf_done_w) begin
              cf_run_q <= 1'b1;
            end else begin
            cf_run_q <= 1'b0;
            cmask_q[wave_q] <= cf_nact;
            cfn_q[wave_q]   <= cf_nn;
            for (int e = 0; e < CFD; e++) begin
              cfk_q[wave_q][e] <= cf_nk[e];
              cfm_q[wave_q][e] <= cf_nm[e];
              cfc_q[wave_q][e] <= cf_nc[e];
              cfr_q[wave_q][e] <= cf_nr[e];
              cfp_q[wave_q][e] <= cf_np[e];
              cfx_q[wave_q][e] <= cf_nx[e];
            end
            if (opc_q == 16'd247) begin          // arm the merge
              wsel_q[wave_q]  <= 1'b1;
              wselm_q[wave_q] <= ops_q[0][9:0];
            end
            if (opc_q == 16'd248)                // block label arrives
              clbl_q[wave_q] <= ops_q[0][9:0];
            if (opc_q == 16'd252 || opc_q == 16'd4416)
              // Kill / TerminateInvocation: the leaving lanes are dead —
              // registers still feed quad derivatives, all side
              // effects suppressed (stores, atomics, image writes,
              // FS-out colour/depth — via the slot-8 discard flag)
              dead_q[wave_q] <= dead_q[wave_q] | act_w;
            if (cf_branch_w) wsel_q[wave_q] <= 1'b0;
            unique casez ({cf_flt, cf_ret, cf_fin, cf_jok})
              4'b1???: begin
                done_code_q <= APU_SH_DONE_FAULT;
                fl_pc_q <= pc_q[wave_q];
                fl_wave_q <= {8'h0, wave_q};
                st_q <= W_DONE;
              end
              4'b01??: begin
                insns_q <= insns_q + 1;
                csp_q[wave_q]  <= csp_q[wave_q] - 5'd1;
                cmask_q[wave_q] <= act_cf_ret_w;
                pc_q[wave_q]   <= cfret_q[wave_q][csp_q[wave_q] - 5'd1];
                clbl_q[wave_q] <= caller_label_w;
                unique casez ({act_cf_ret_w == '0, budget_exceeded_w})
                  2'b1?: st_q <= W_CF0;
                  2'b01: begin
                    done_code_q <= APU_SH_DONE_BUDGET;
                    fl_pc_q <= pc_q[wave_q];
                    fl_wave_q <= {8'h0, wave_q};
                    st_q <= W_DONE;
                  end
                  default: st_q <= W_SCHED;
                endcase
              end
              4'b001?: begin
                insns_q <= insns_q + 1;
                if (gfx_q == APU_SH_GFX_FS && fslate_q &&
                    wave_base_w < tot_q) begin
                  f8l_q <= '0;
                  ls_addr_q <= out_base_q + ls_wb_g_q +
                    32'(APU_SH_FSOUT_BI * 16);
                  f8b_q <= 5'd8;
                  f8d_q <= 32'hFFFF_FFFF;
                  st_q <= W_F8A;
                end else begin
                  wfin_q[wave_q] <= 1'b1;
                  st_q <= W_SCHED;
                end
              end
              4'b0001: begin
                insns_q <= insns_q + 1;
                st_q <= W_CF1;
              end
              default: begin                       // cf_adv: retire
                insns_q <= insns_q + 1;
                pc_q[wave_q] <= pc_q[wave_q] + wc_q;
                if (budget_exceeded_w) begin
                  done_code_q <= APU_SH_DONE_BUDGET;
                  fl_pc_q <= pc_q[wave_q];
                  fl_wave_q <= {8'h0, wave_q};
                  st_q <= W_DONE;
                end else st_q <= W_SCHED;
              end
            endcase
            end
          end
          W_CF1: begin                           // jump target resolved
            if (!blk_ok) begin
              done_code_q <= APU_SH_DONE_FAULT;
              fl_pc_q <= pc_q[wave_q];
              fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else begin
              pc_q[wave_q] <= {1'b0, blk_pc};
              st_q <= W_SCHED;
            end
          end
          // ------------------------------------------- matrix ops ----
          // operand shape reads: W_MS0 issues the operand-0 type read,
          // W_MS1 latches it and issues operand-1's; W_MS2 dispatches
          // the per-column micro-sequence; W_MSQ is the step/join state.
          W_MS0: st_q <= W_MS1;
          W_MS1: begin
            // operand0 shape: cols / comps-per-column
            mac_q  <= (ty_kind == APU_SH_TK_MAT ||
                       ty_kind == APU_SH_TK_VEC) ? f_nc(ty_comps)
                                                : 3'd1;
            macl_q <= (ty_kind == APU_SH_TK_MAT) ? ty_cols : 3'd1;
            st_q <= W_MS2;
          end
          W_MS2: begin
            // operand1 shape (row in hand only when nva>1).  ty_* only
            // carries operand1's type on the FIRST visit (issued by
            // W_MS1); on W_MWB re-entries ty_w is '0 so ty_* decodes
            // row 0 — gate every ty-derived latch on mi_q==0.
            if (mi_q == 3'd0) begin
              mbc_q  <= (nva_q > 1 && (ty_kind == APU_SH_TK_MAT ||
                         ty_kind == APU_SH_TK_VEC)) ? f_nc(ty_comps)
                                                   : 3'd1;
              mbcl_q <= (nva_q > 1 && ty_kind == APU_SH_TK_MAT)
                        ? ty_cols : 3'd1;
            end
            unique case (opc_q)
              84: begin                          // Transpose
                mrr_q <= macl_q;                 // result col comps
                mrc_q <= mac_q;                  // result columns
                mk_q  <= '0;
                mfetch(0, 3'd0, 1'b0, mac_q, W_MSQ);
                mph_q <= 1;
              end
              143: begin                         // MatrixTimesScalar
                mrr_q <= mac_q; mrc_q <= macl_q;
                mfetch(0, mi_q, 1'b0, mac_q, W_MSQ);
                mph_q <= 1;
              end
              144: begin                         // VectorTimesMatrix
                mkd_q <= (nva_q > 1 &&
                          ty_kind == APU_SH_TK_MAT) ? f_nc(ty_comps)
                                                  : 3'd1;
                mrc_q <= (nva_q > 1 &&
                          ty_kind == APU_SH_TK_MAT) ? ty_cols : 3'd1;
                mfetch(1, mi_q, 1'b1, 3'(f_nc(ty_comps)), W_MSQ);
                mph_q <= 1;
              end
              145: begin                         // MatrixTimesVector
                mrr_q <= mac_q; mkd_q <= macl_q;
                mk_q  <= macl_q - 3'd1;
                mfetch(0, macl_q - 3'd1, 1'b0, mac_q, W_MSQ);
                mph_q <= 1;
              end
              146: begin                         // MatrixTimesMatrix
                mrr_q <= mac_q;
                if (mi_q == 3'd0) begin
                  mrc_q <= (ty_kind == APU_SH_TK_MAT) ? ty_cols : 3'd1;
                  mkd_q <= macl_q;
                end
                // B column length == K == A's column count (macl_q),
                // which is what a const operand's flat base strides by
                mfetch(1, mi_q, 1'b1, macl_q, W_MSQ);
                mph_q <= 5;
              end
              default: begin                     // 147 OuterProduct
                mrr_q <= mac_q;
                if (mi_q == 3'd0)
                  mrc_q <= (nva_q > 1 &&
                            (ty_kind == APU_SH_TK_MAT ||
                             ty_kind == APU_SH_TK_VEC))
                           ? f_nc(ty_comps) : 3'd1;
                ncomp_q <= 5'(mac_q);
                jset(0, 5'd2, {2'd0, S_V0}, {2'd3, S_V1},
                     {2'd0, S_ZERO}, 0, 0, W_MWB, 1'b0, 1'b0,
                     2'd0, mi_q[1:0]);
              end
            endcase
          end
          W_MSQ: begin
            unique case (opc_q)
              84: begin                          // wb[k] = col_k[mi]
                for (int l = 0; l < LAN; l++)
                  for (int c = 0; c < VEC; c++)
                    if (act_w[l] && mk_q == 3'(c)) wb_q[l][c] <= ma_q[l][mi_q];
                if (mk_q + 1 < macl_q) begin
                  mk_q <= mk_q + 1;
                  mfetch(0, mk_q + 3'd1, 1'b0, mac_q, W_MSQ);
                end else st_q <= W_MWB;
              end
              143: begin                         // wb = col * scalar
                ncomp_q <= 5'(mrr_q);
                jset(0, 5'd2, {2'd0, S_MA}, {2'd1, S_V1},
                     {2'd0, S_ZERO}, 0, 0, W_MWB);
              end
              144: unique case (mph_q)           // dot(v, col_mi)
                1: begin
                  ncomp_q <= 5'(mkd_q); mph_q <= 2;
                  jset(0, 5'd2, {2'd0, S_V0}, {2'd0, S_MB},
                       {2'd0, S_ZERO}, 2, 0, W_MSQ);
                end
                2: begin
                  ncomp_q <= 5'(mkd_q); mph_q <= 3;
                  jset(0, 5'd3, {2'd2, S_T1}, {2'd0, S_ONE},
                       {2'd0, S_T0}, 1, 1, W_MSQ, 1'b0, 1'b1);
                end
                default: begin
                  for (int l = 0; l < LAN; l++)
                    if (act_w[l]) wb_q[l][mi_q] <= t0_q[l][0];
                  if (mi_q + 1 < mrc_q) begin
                    mi_q <= mi_q + 1; mph_q <= 1;
                    mfetch(1, mi_q + 3'd1, 1'b1, mbc_q, W_MSQ);
                  end else st_q <= W_WB;
                end
              endcase
              145,146: unique case (mph_q)
                5: begin                         // B col staged
                  mk_q <= mkd_q - 3'd1;
                  mfetch(0, mkd_q - 3'd1, 1'b0, mac_q, W_MSQ);
                  mph_q <= 1;
                end
                1: begin                         // product col_k * s_k
                  ncomp_q <= 5'(mrr_q);
                  mph_q <= (mk_q == mkd_q - 3'd1) ? 3'd2 : 3'd3;
                  jset(0, 5'd2, {2'd0, S_MA},
                       {2'd3, (opc_q == 146) ? S_MB : S_V1},
                       {2'd0, S_ZERO},
                       (mk_q == mkd_q - 3'd1) ? 3'd1 : 3'd2,
                       0, W_MSQ, 1'b0, 1'b0, 2'd0, mk_q[1:0]);
                end
                2, 4: begin                      // acc updated / seeded
                  if (mk_q == 0) begin
                    for (int l = 0; l < LAN; l++)
                      for (int c = 0; c < VEC; c++)
                        if (act_w[l]) wb_q[l][c] <= t0_q[l][c];
                    st_q <= (opc_q == 146) ? W_MWB : W_WB;
                  end else begin
                    mk_q <= mk_q - 3'd1;
                    mfetch(0, mk_q - 3'd1, 1'b0, mac_q, W_MSQ);
                    mph_q <= 1;
                  end
                end
                default: begin                   // acc += product
                  mph_q <= 4;
                  jset(0, 5'd0, {2'd0, S_ZERO}, {2'd0, S_T1},
                       {2'd0, S_T0}, 1, 0, W_MSQ);
                end
              endcase
              default: st_q <= W_NEXT;
            endcase
          end
          // matrix operand column fetch: W_MRD0 issues the RF read for
          // register operands; W_MRD1 stages the column into ma/mb
          // (constants slice the latched const row — mrd_q is then the
          // flat word base).
          W_MRD0: st_q <= W_MRD1;
          W_MRD1: begin
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++) begin
                if (!mdst_q)
                  ma_q[l][c] <= mrd_iscst_q ? mrd_cst_q[c]
                                            : rf_rdata[l*128 + c*32 +: 32];
                else
                  mb_q[l][c] <= mrd_iscst_q ? mrd_cst_q[c]
                                            : rf_rdata[l*128 + c*32 +: 32];
              end
            st_q <= mret_q;
          end
          // matrix composite-extract: W_XC0 read the operand's column
          // row; latch the element ([col][comp]) or the whole column
          W_XC0: st_q <= W_XC1;
          W_XC1: begin
            if (wc_q > 4) begin
              for (int l = 0; l < LAN; l++)
                wb_q[l][0] <= mrd_iscst_q
                  ? mrd_cst_q[ops_q[4][1:0]]
                  : rf_rdata[l*128 + ops_q[4][1:0]*32 +: 32];
            end else if (mrd_iscst_q) begin
              for (int l = 0; l < LAN; l++)
                for (int c = 0; c < VEC; c++)
                  wb_q[l][c] <= mrd_cst_q[c];
            end else begin
              wb_q <= rf_rdata;
            end
            st_q <= W_WB;
          end
          // matrix result column writeback (rf write in the port comb)
          W_MWB: begin
            if (mi_q + 1 < mrc_q) begin
              mi_q <= mi_q + 1; st_q <= W_MS2;
            end else st_q <= W_NEXT;
          end
          // ---- composite construct of a MAT result: flat cols-major
          // stream of the constituents into per-column RF rows --------
          W_CM0: begin
            if (vk_q >= {3'b0, nva_q}) begin
              st_q <= (ccp_q != 0) ? W_CMF : W_NEXT;
            end else st_q <= W_CM1;              // operand ty read out
          end
          W_CM1: begin
            moc_q  <= f_nc(ty_comps);            // operand col comps
            mocl_q <= (ty_kind == APU_SH_TK_MAT) ? ty_cols : 3'd1;
            cmj_q <= '0; cmc_q <= '0; cmoff_q <= '0;
            st_q <= W_CM5;
          end
          W_CM5: st_q <= W_CM2;                  // col rf read issued
          W_CM2: begin                           // stage operand column
            for (int l = 0; l < LAN; l++)
              for (int c = 0; c < VEC; c++)
                ma_q[l][c] <=
                  (otag_q[vk_q[1:0]] == APU_SH_RT_CONST)
                  ? ocst_q[vk_q[1:0]]
                        [32 * (cmoff_q + c) +: 32]
                  : rf_rdata[l*128 + c*32 +: 32];
            st_q <= W_CM3;
          end
          W_CM3: begin                           // emit one flat word
            for (int l = 0; l < LAN; l++)
              wb_q[l][ccp_q[1:0]] <= ma_q[l][cmc_q];
            if (ccp_q + 1 >= 3'(f_nc(rcomps_q))) st_q <= W_CMW;
            else begin ccp_q <= ccp_q + 1; st_q <= W_CM4; end
          end
          W_CMW: begin                           // full column flushed
            ccr_q <= ccr_q + 1; ccp_q <= '0; st_q <= W_CM4;
          end
          W_CM4: begin                           // advance source word
            if (cmc_q + 1 < moc_q) begin
              cmc_q <= cmc_q + 1; st_q <= W_CM3;
            end else begin
              cmc_q <= '0;
              if (cmj_q + 1 < mocl_q) begin
                cmj_q <= cmj_q + 1; cmoff_q <= cmoff_q + moc_q; st_q <= W_CM5;
              end else begin
                vk_q <= vk_q + 1; st_q <= W_CM0;
              end
            end
          end
          W_CMF: st_q <= W_NEXT;                 // partial col flushed
          // ------------------------------------------- scheduler -----
          // §7c round-robin at instruction granularity: the next
          // runnable wave after wave_q wins; a wave parked at
          // OpControlBarrier is skipped until every live wave of the
          // workgroup has arrived (finished waves count as arrived).
          W_SCHED:  st_q <= W_SCHED2;
          W_SCHED2: t_sched();
          W_WG0: begin                           // workgroup start
            wfin_q <= '0; wbar_q <= '0;
            wave_q <= '0; init_i_q <= '0;
            st_q <= W_IW0;
          end
          W_NEXT: begin
            pc_q[wave_q] <= pc_q[wave_q] + wc_q;
            insns_q <= insns_q + 1;
            la_execw_q <= wave_q;   // TP3a-3d: N's wave for the RAW gate —
                                    // wave_q is still N's here; t_sched's
                                    // wave_q<=pick lands next cycle (W_F0).
                                    // (la_waveq_q is frozen earlier at
                                    //  LA_D_EVAL — the wave va_l reads use.)
            xq_q <= '0;      // ExtInst step counter is per instruction
            sg_fold_q <= 1'b0; sg_lane_q <= '0;
            xsub_q <= '0; xcall_q <= '0;   // §7d SFU seq is per instr
            ls_agg_q <= 1'b0;              // aggregate LSU mode is too
            ds_v_q <= 1'b0;
            lb_v_q <= 1'b0;
            if (budget_exceeded_w) begin
              done_code_q <= APU_SH_DONE_BUDGET;
              fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
              st_q <= W_DONE;
            end else t_sched();      // SP2: absorb the scheduler pick
          end
          W_EOW: begin
            // all waves of the workgroup finished → next workgroup
            unique casez ({OrderedQuadsEn && interlock_held_q,
                           OrderedQuadsEn && (quads_left_q != 4'd0),
                           more_x_w, more_y_w, more_z_w})
              5'b1????: st_q <= W_OPERAND_FAULT;
              5'b01???: begin
                quads_left_q <= quads_left_q - 4'd1;
                in_base_q <= in_base_q +
                  (gfx_q == APU_SH_GFX_FS ? 32'(4*APU_SH_FSIN_STRIDE)
                                          : 32'(4*APU_SH_VARY_STRIDE));
                out_base_q <= out_base_q + 4*APU_SH_ATTR_STRIDE;
                ghelp_q <= ghelp_q >> 4;
                lb_v_q <= 1'b0;
                txc_v_q <= '0;
                st_q <= W_WG0;
              end
              5'b001??: begin wgx_q <= next_wgx_w[15:0]; st_q <= W_WG0; end
              5'b0001?: begin wgx_q <= '0; wgy_q <= next_wgy_w[15:0]; st_q <= W_WG0; end
              5'b00001: begin wgx_q <= '0; wgy_q <= '0; wgz_q <= next_wgz_w[15:0]; st_q <= W_WG0; end
              default: begin
                done_code_q <= APU_SH_DONE_OK;
                fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
                st_q <= W_DONE;
              end
            endcase
          end
          W_DONE: begin
            interlock_held_q <= 1'b0;
            done_o <= 1'b1;
            tx_1lane_q <= 1'b0;
            rty_v_q <= 1'b0;        // the next dispatch may use another slot
            st_q <= W_IDLE;
          end
          default: begin
            done_code_q <= APU_SH_DONE_FAULT;
            fl_pc_q <= pc_q[wave_q]; fl_wave_q <= {8'h0, wave_q};
            st_q <= W_DONE;
          end
        endcase
        // any accepted device-memory write drops the held read beat
        if (mem_we_o && mem_ready_i) lb_v_q <= 1'b0;
      end
    end

    // ---- TP3a-3a lookahead fetch/walk (observational) --------------------
    // Only this controller writes the shadow window. Cutover consumes the
    // old window at the edge; discard both returning and in-flight words.
    wire la_f0_commit = (st_q == W_F0) && la_fire;
    wire la_restart = (st_q == W_F1) || la_f0_commit || wb_la_fire_w;
    wire [15:0] la_base_nxt_w = wb_la_fire_w
        ? ((pick2_w < 0 || pick2_w == pick_nq) ? (wb_npc_w + la_wc_l)
           : (pick2_w == int'(wave_q))         ? (pc_cur_q + wc_q)
                                               : p2_pc_q)
        : (((pick_nq >= 0) && (pick_nq != int'(wave_q)))
           ? pc_q[pick_nq[RL-1:0]]
           : (pc_cur_q + (la_f0_commit ? la_wc_l : prog_data_i[31:16])));
    wire la_step_ok_w = (st_q != W_F0) && (st_q != W_F1) &&
                        (st_q != W_LD0) && (st_q != W_LD1);
    wire [1:0] la_step_sel_w = {la_restart, 1'b0} != 2'b00 ? 2'd0
                             : (la_step_ok_w && la_can2_q) ? 2'd1
                             : (la_fe_ok     && la_can1_q) ? 2'd2 : 2'd3;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        la_base_q <= '0; la_addr_q <= '0; la_addr_p1_q <= 16'd1;
        la_idx_q  <= '0; la_idx_p1_q <= 6'd1; la_can2_q <= 1'b1; la_can1_q <= 1'b1;
        la_v_q <= 1'b0; la_fe_v_q <= 1'b0;
        la_wp_q   <= '0; la_fill_q <= '0;
        la_ncap_q <= '0; la_ncap_z_q <= 1'b1;
        for (int g = 0; g < 8; g++) begin la_ncap_g_q[g] <= '0; la_ncap_m1_g_q[g] <= 7'h7f; end
        la_wc_l <= '0; la_wc_obs_l <= '0; la_opc_l <= '0;
        la_cst_ok_q <= 1'b0; la_cst_oid_q <= '0;
        la_hc_q <= '0; la_agree_q <= '0; la_vc_q <= '0; la_dc_q <= '0;
        // TP3a-3b shadow decode reset
        la_d_q <= LA_D_IDLE; la_rc_v_q <= 1'b0;
        rc_row_l <= '0; rc_vld_l <= 1'b0;
        la_l_vld <= 1'b0; la_l_hit <= 1'b0;
        la_waveq_q <= '0;
        la_wn_q <= 2'd0; la_wd0_q <= '0; la_wd1_q <= '0;
        wb_fwd_v_q <= 1'b0;
        fast_l <= 1'b0; nva_l <= '0; wreg_l <= '0;
        rkind_l <= '0; rsign_l <= 1'b0; rcomps_l <= '0; rcols_l <= '0;
        relem_l <= '0; rsz_l <= '0; rlw_l <= '0;
        rty_v_l <= 1'b0; rty_id_l <= '0; ncomp_l <= '0;
        for (int k = 0; k < 3; k++) begin
          vty_l[k] <= '0; otag_l[k] <= '0; oidx_l[k] <= '0;
          oaux_l[k] <= '0; oid_l[k]  <= '0;
        end
        res_id_l <= '0; res_slot_l <= '0; ridx_l <= '0; raux_l <= '0;
        la_rf_k <= '0; la_rf_p <= '0; la_rf_pv <= 1'b0;
        for (int k = 0; k < 3; k++) va_l_v[k] <= 1'b0;
        for (int k = 0; k < 3; k++) va_l[k] <= '0;
        la_cst_k <= '0; la_cst_p <= '0; la_cst_pv <= 1'b0;
        for (int k = 0; k < 3; k++) ocst_l_v[k] <= 1'b0;
        for (int k = 0; k < 3; k++) ocst_l[k] <= '0;
        la_cc_q <= '0;
      end else begin
        la_v_q   <= la_ok && !la_restart;
        la_fe_v_q <= la_fe_ok && !la_restart;
        // TP3a-3c operand prefetch: rf1_req/rf1_addr are COMBINATIONAL
        // (driven below) so the issue is stable during the cycle, matching
        // the live rc_is_v path; va_l capture is registered one cycle later.
        // Scan operands 0..2 while la_l_vld; skip APU_SH_RT_CONST (those go
        // to ocst_l via the shmod const port — deferred).  la_rf_p tracks
        // the operand whose read was issued last cycle; la_rf_pv marks that
        // rf1_rdata now carries its value.
        if (la_rf_pv) begin
          va_l[la_rf_p]   <= rf1_rdata;
          va_l_v[la_rf_p] <= 1'b1;
          if (la_vc_q != 16'hffff) la_vc_q <= la_vc_q + 1'b1;
        end
        la_rf_pv <= 1'b0;
        if (la_l_vld && (la_rf_k < 3'd3)) begin
          // advance the scan; issue a port-1 read when this operand is a
          // register operand within nva_l.  rf1_req/rf1_addr (comb, below)
          // reflect la_rf_k THIS cycle; the capture lands next cycle via
          // la_rf_p/la_rf_pv.
          if ((la_rf_k < 3'(nva_l)) &&
              (otag_l[la_rf_k] != APU_SH_RT_CONST)) begin
            la_rf_p  <= la_rf_k;
            la_rf_pv <= 1'b1;
          end
          la_rf_k <= la_rf_k + 3'd1;
        end else if (!la_l_vld) begin
          la_rf_k <= '0; la_rf_p <= '0; la_rf_pv <= 1'b0;
          for (int k = 0; k < 3; k++) va_l_v[k] <= 1'b0;
        end
        // TP3a-3c ocst_l const prefetch: la_cst_issue (comb) presents
        // oid_l[la_cst_k] on const_id_o this cycle; const_data_i returns the
        // lookahead const row next cycle, captured into ocst_l[la_cst_p].
        // la_cst_k advances once per safe window {W_NEXT,W_F0,W_F1} so operand
        // slot k is examined at window k; register slots consume a window
        // without issuing.  The capture is NOT gated by la_l_vld — it can
        // drop at W_F1 between issue and capture.
        if (la_cst_pv) begin
          ocst_l[la_cst_p]   <= const_data_i;
          ocst_l_v[la_cst_p] <= 1'b1;
          if (la_cc_q != 16'hffff) la_cc_q <= la_cc_q + 1'b1;
        end
        la_cst_pv <= la_cst_issue;
        if (la_cst_issue) la_cst_p <= la_cst_k;
        if (!la_l_vld) begin
          la_cst_k     <= '0;
          la_cst_p     <= '0;
          la_cst_ok_q  <= (!la_restart) && (la_d_q == LA_D_EVAL) && la_hit_w &&
                          (rc_row_l.nva != 3'd0) && (rc_row_l.otag[1:0] == APU_SH_RT_CONST);
          la_cst_oid_q <= rc_row_l.oid[9:0];
          for (int k = 0; k < 3; k++) ocst_l_v[k] <= 1'b0;
        end else if (la_cst_win && (la_cst_k < 3'd3)) begin
          la_cst_k     <= la_cst_k + 3'd1;
          la_cst_ok_q  <= !la_restart && ((la_cst_k + 3'd1) < 3'd3) &&
                          ((la_cst_k + 3'd1) < nva_l) &&
                          (otag_l[(la_cst_k < 3'd2) ? (la_cst_k + 3'd1) : 3'd0] == APU_SH_RT_CONST);
          la_cst_oid_q <= oid_l[(la_cst_k < 3'd2) ? (la_cst_k + 3'd1) : 3'd0];
        end else if (la_restart) begin
          la_cst_ok_q <= 1'b0;
        end
        la_rc_v_q <= la_rc_req;
        // TP3a-3d same-wave RAW closure: capture the ACTUAL RF write
        // destination (rf_addr[RI-1:0], the register index — wave bits are
        // irrelevant since same-wave operands share the wave) on every
        // rf_we commit.  rf_we is only asserted in execute write states
        // (front-end decode holds it 0), and la_wn_q resets at W_F1 /
        // cutover, so this set always describes the single instruction in
        // execute.  Distinct-dest counting: a repeated write to an
        // already-seen index (multi-tile / RMW) does not inflate the count;
        // la_wn_q==3 latches ">2 distinct" so the same-wave check stays
        // conservative rather than tracking an unbounded write set.
        if (rf_req && rf_we) begin
          // CS-5 5B: tag whether THIS write commit is a W_WB single-row
          // writeback (the only kind whose wb_q/act_w/wbm_q/wreg_q the
          // cutover can safely forward).  Any other write state — W_WB2
          // second row, phi/scatter/arg/const writes — clears it.
          wb_fwd_v_q <= (st_q == W_WB) && !wb2_q;
          if (wb_la_fire_w) begin
            // CS-5b: the W_WB cutover commits N+1 — la_wd*/la_wn_q must
            // describe only the instruction now entering execute (the
            // same per-instruction reset the W_F0 cutover performs).
            la_wn_q <= 2'd0;
          end else begin
            if (la_wn_q == 2'd0) begin
              la_wd0_q <= rf_addr[RI-1:0]; la_wn_q <= 2'd1;
            end else if (la_wn_q == 2'd1) begin
              if (rf_addr[RI-1:0] != la_wd0_q) begin
                la_wd1_q <= rf_addr[RI-1:0]; la_wn_q <= 2'd2;
              end
            end else if (la_wn_q == 2'd2) begin
              if ((rf_addr[RI-1:0] != la_wd0_q) &&
                  (rf_addr[RI-1:0] != la_wd1_q))
                la_wn_q <= 2'd3;
            end
          end
        end
        unique case (la_step_sel_w)
          2'd0: begin
            la_base_q    <= la_base_nxt_w;
            la_addr_q    <= la_base_nxt_w;
            la_addr_p1_q <= la_base_nxt_w + 16'd1;
            la_idx_q     <= '0;
            la_idx_p1_q  <= 6'd1;
            la_can2_q    <= 1'b1;
            la_can1_q    <= 1'b1;
            la_ncap_q    <= '0; la_ncap_z_q <= 1'b1;
            for (int g = 0; g < 8; g++) begin la_ncap_g_q[g] <= '0; la_ncap_m1_g_q[g] <= 7'h7f; end
            la_wc_l <= '0; la_wc_obs_l <= '0; la_opc_l <= '0;
            if (!wb_la_fire_w && la_l_vld && (la_base_q == pc_cur_q) &&
                (la_agree_q != 16'hffff))
              la_agree_q <= la_agree_q + 1'b1;
            la_d_q     <= LA_D_REQ;
            la_l_vld   <= 1'b0;
            la_wn_q    <= 2'd0;
            wb_fwd_v_q <= 1'b0;
          end
          2'd1: begin
            la_idx_q     <= la_idx_q + 6'd2;
            la_idx_p1_q  <= la_idx_q + 6'd3;
            la_can2_q    <= (la_idx_q < 6'((1 << LA_SPAN) - 4));
            la_can1_q    <= (la_idx_q < 6'((1 << LA_SPAN) - 3));
            la_addr_q    <= la_addr_q    + 16'd2;
            la_addr_p1_q <= la_addr_p1_q + 16'd2;
          end
          2'd2: begin
            la_idx_q     <= la_idx_q + 6'd1;
            la_idx_p1_q  <= la_idx_q + 6'd2;
            la_can2_q    <= (la_idx_q < 6'((1 << LA_SPAN) - 3));
            la_can1_q    <= (la_idx_q < 6'((1 << LA_SPAN) - 2));
            la_addr_q    <= la_addr_q    + 16'd1;
            la_addr_p1_q <= la_addr_p1_q + 16'd1;
          end
          default: ;
        endcase
        // TP3a-3b shadow decode: capture N+1's row+valid then eval hit.
        // Asymmetric capture — rc_vld_w is COMBINATIONAL rcv_q[rc_idx], so
        // it is only N+1's while la_rc_req holds rc_idx=la_base (REQ); the
        // row data is registered SRAM output, correct one cycle later
        // (CAP, la_rc_v_q) after rc_idx has already muxed back to live.
        if (la_rc_req) rc_vld_l <= rc_vld_w;
        if (la_rc_v_q) rc_row_l <= rc_row;
        if (!la_restart) unique case (la_d_q)
          LA_D_IDLE: ;
          LA_D_REQ:  if (la_rc_req) la_d_q <= LA_D_CAP;
          LA_D_CAP:  la_d_q <= LA_D_EVAL;
          LA_D_EVAL: begin
            la_d_q   <= LA_D_IDLE;
            la_l_hit <= la_hit_w;
            la_l_vld <= la_hit_w;
            // freeze the operand-read wave for this shadow window: rf1_addr
            // uses la_waveq_q so every va_l read hits ONE wave's RF row.
            // la_fire later requires la_waveq_q==wave_q (the wave that will
            // actually run N+1), closing the stale-pick_nq hole.
            la_waveq_q <= la_wave;
            if (la_dc_q != 16'hffff) la_dc_q <= la_dc_q + 1'b1;
            if (la_hit_w && (la_hc_q != 16'hffff))
              la_hc_q <= la_hc_q + 1'b1;
            if (la_hit_w) begin
              // mirror the W_F1 row-cache-hit restore into *_l exactly.
              fast_l <= 1'b1;
              nva_l  <= rc_row_l.nva;
              wreg_l <= rc_row_l.wreg;
              if (rc_row_l.has_rty) begin
                rkind_l <= rc_row_l.rkind; rcomps_l <= rc_row_l.rcomps;
                rcols_l <= rc_row_l.rcols;
                relem_l <= rc_row_l.relem; rsz_l <= rc_row_l.rsz;
                rlw_l   <= rc_row_l.rlw;
                rsign_l <= rc_row_l.rsign;
                rty_v_l <= 1'b1; rty_id_l <= rc_row_l.rty_id;
                ncomp_l <= 4'(f_nc(rc_row_l.rcomps));
              end else begin
                ncomp_l <= 4'd1;
              end
              for (int k = 0; k < 3; k++) begin
                if (rc_kv_l[k]) begin
                  vty_l[k]  <= rc_row_l.vty[k*10 +: 10];
                  otag_l[k] <= rc_row_l.otag[k*2 +: 2];
                  oidx_l[k] <= rc_row_l.oidx[k*RI +: RI];
                  oaux_l[k] <= rc_row_l.oaux[k*4 +: 4];
                  oid_l[k]  <= rc_row_l.oid[k*10 +: 10];
                end
              end
              if (rc_row_l.nva != 3'd0) begin
                res_id_l   <= rc_l_oid_l;
                res_slot_l <= rc_l_slot_l;
                ridx_l     <= rc_l_oidx_l;
                raux_l     <= rc_l_oaux_l;
              end
            end
          end
        endcase
        if (la_restart) begin
          // Ignore the last response from the previous PC window.
        end else if (la_v_q) begin
          la_fifo[la_wp_q]        <= prog_data_i;
          la_fifo[la_wp_q + 6'd1] <= prog_data2_i;
          la_wp_q     <= la_wp_q + 6'd2;
          la_fill_q   <= (la_fill_q > 16'hfffd) ? 16'hffff : la_fill_q + 16'd2;
          la_ncap_z_q <= 1'b0;
          if (la_ncap_z_q) begin
            la_wc_l     <= prog_data_i[31:16];
            la_wc_obs_l <= prog_data_i[31:16];
            la_opc_l    <= prog_data_i[15:0];
          end
          if (la_ncap_q <= 7'h7d) begin
            la_ncap_q <= la_ncap_q + 7'd2;
            for (int g = 0; g < 8; g++) begin
              la_ncap_g_q[g]    <= la_ncap_q + 7'd2;
              la_ncap_m1_g_q[g] <= la_ncap_q + 7'd1;
            end
          end else begin
            la_ncap_q <= 7'h7f;
            for (int g = 0; g < 8; g++) begin
              la_ncap_g_q[g]    <= 7'h7f;
              la_ncap_m1_g_q[g] <= 7'h7e;
            end
          end
        end else if (la_fe_v_q) begin
          la_fifo[la_wp_q] <= prog_data2_i;
          la_wp_q     <= la_wp_q + 6'd1;
          la_fill_q   <= (la_fill_q > 16'hfffe) ? 16'hffff : la_fill_q + 16'd1;
          la_ncap_z_q <= 1'b0;
          if (la_ncap_z_q) begin
            la_wc_l     <= prog_data2_i[31:16];
            la_wc_obs_l <= prog_data2_i[31:16];
            la_opc_l    <= prog_data2_i[15:0];
          end
          if (la_ncap_q != 7'h7f) begin
            la_ncap_q <= la_ncap_q + 7'd1;
            for (int g = 0; g < 8; g++) begin
              la_ncap_g_q[g]    <= la_ncap_q + 7'd1;
              la_ncap_m1_g_q[g] <= la_ncap_q;
            end
          end
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        la_full_p_q <= 1'b0; la_fc_q <= '0; la_mxwc_q <= '0;
      end else begin
        la_full_p_q <= la_full_w;
        if (la_full_w && !la_full_p_q && la_fc_q != 16'hffff)
          la_fc_q <= la_fc_q + 1'b1;
        if ((la_wc_obs_l >= 16'd1) && (la_wc_obs_l <= 16'(OPB) + 16'd1) &&
            (la_wc_obs_l > la_mxwc_q))
          la_mxwc_q <= la_wc_obs_l;
      end
    end
    for (genvar gol = 0; gol < OPB; gol++) begin : g_ops_l_slot
      localparam int GGRP = gol / 8;
      wire hit_p1_w = !la_restart && la_v_q && (la_ncap_m1_g_q[GGRP] == 7'(gol));
      wire hit_p2_w = !la_restart && ((la_v_q && (la_ncap_g_q[GGRP] == 7'(gol))) ||
                                      (la_fe_v_q && (la_ncap_m1_g_q[GGRP] == 7'(gol))));
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ops_l[gol] <= '0;
        end else if (hit_p1_w || hit_p2_w) begin
          ops_l[gol] <= hit_p1_w ? prog_data_i : prog_data2_i;
        end
      end
    end

    // pragma translate_off
    // TP3a-3a observability: +la_dbg dumps the lookahead fill/walk state at
    // each workgroup end so the prefetch window's coverage is measurable.
    // Sim-only; synthesised away.
    logic la_dbg_on;
    initial la_dbg_on = $test$plusargs("la_dbg");
    always @(posedge clk_i) begin
      if (la_dbg_on && st_q == W_DONE)
        $display("LA_DBG fill=%0d wp=%0d base=%04x idx=%0d ncap=%0d wc=%0d la_opc=%04x full=%0d fc=%0d mxwc=%0d | d=%0d l_vld=%0d l_hit=%0d rtag=%x rnva=%0d hc=%0d agree=%0d dc=%0d co=%0d fw=%0d ops0=%08x ops1=%08x | rfk=%0d vav=%b vc=%0d va00=%08x va01=%08x | cstk=%0d ccv=%b cc=%0d oc00=%08x oc01=%08x",
                 la_fill_q, la_wp_q, la_base_q, la_idx_q, la_ncap_q,
                 la_wc_l, la_opc_l, la_full_w, la_fc_q, la_mxwc_q,
                 la_d_q, la_l_vld, la_l_hit, rc_row_l.tag, rc_row_l.nva,
                 la_hc_q, la_agree_q, la_dc_q, la_co_q, la_fw_q, ops_l[0], ops_l[1],
                 la_rf_k, {va_l_v[2], va_l_v[1], va_l_v[0]}, la_vc_q,
                 va_l[0][0][0], va_l[0][0][1],
                 la_cst_k, {ocst_l_v[2], ocst_l_v[1], ocst_l_v[0]}, la_cc_q,
                 ocst_l[0][0], ocst_l[1][0]);
      if (la_dbg_on && st_q == W_DONE)
        $display("LA_BLK full=%0d same=%0d wave=%0d pc=%0d (co=%0d fw=%0d) same_swn=%0d same_sov=%0d",
                 la_blk_full_q, la_blk_same_q, la_blk_wave_q, la_blk_pc_q,
                 la_co_q, la_fw_q, la_blk_swn_q, la_blk_sov_q);
    end

    // TP3a-LSU observability: +lsu_dbg dumps the W_LS0 access-class cycle
    // split at each workgroup end.  W_LS0 is the per-(lane,comp) access
    // decode; SP3 vectorized only plain Function/Private scratch
    // (ls_vec_w), so this split shows how much decode is still lane-serial
    // device-mem / record / atomic / aggregate.  Diagnostic-only; the
    // counters are plain flops under translate_off and never touch the
    // functional path.
    logic lsu_dbg_on;
    initial lsu_dbg_on = $test$plusargs("lsu_dbg");
    logic [31:0] lsu_vec_q, lsu_atom_q, lsu_aggm_q, lsu_rec_q;
    logic [31:0] lsu_wg_q,   lsu_dev_q,  lsu_scr_q,  lsu_oth_q;
    logic [31:0] lsu_tot_q;
    always @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        lsu_vec_q <= '0; lsu_atom_q <= '0; lsu_aggm_q <= '0;
        lsu_rec_q <= '0; lsu_wg_q <= '0;   lsu_dev_q <= '0;
        lsu_scr_q <= '0; lsu_oth_q <= '0;  lsu_tot_q <= '0;
      end else if (st_q == W_LS0) begin
        lsu_tot_q <= lsu_tot_q + 32'd1;
        if (lsu_tot_q != 32'hffff_ffff) begin
          if      (ls_vec_w)                      lsu_vec_q  <= lsu_vec_q  + 32'd1;
          else if (ls_atom_q)                     lsu_atom_q <= lsu_atom_q + 32'd1;
          else if (ls_agg_q || ls_mat_q)          lsu_aggm_q <= lsu_aggm_q + 32'd1;
          else if (ls_rec_q)                      lsu_rec_q  <= lsu_rec_q  + 32'd1;
          else if (ls_tg_w[3:0] == APU_SH_SC_WORKGROUP) lsu_wg_q <= lsu_wg_q + 32'd1;
          else if (ls_tg_w[3:0] == APU_SH_SC_UNIFORM  ||
                   ls_tg_w[3:0] == APU_SH_SC_SBUF)     lsu_dev_q <= lsu_dev_q + 32'd1;
          else if (ls_tg_w[3:0] == APU_SH_SC_FUNCTION ||
                   ls_tg_w[3:0] == APU_SH_SC_PRIVATE)  lsu_scr_q <= lsu_scr_q + 32'd1;
          else                                      lsu_oth_q <= lsu_oth_q + 32'd1;
        end
      end
      if (lsu_dbg_on && st_q == W_DONE)
        $display("LSU_DBG tot=%0d vec=%0d atom=%0d aggm=%0d rec=%0d wg=%0d dev=%0d scr=%0d oth=%0d",
                 lsu_tot_q, lsu_vec_q, lsu_atom_q, lsu_aggm_q, lsu_rec_q,
                 lsu_wg_q, lsu_dev_q, lsu_scr_q, lsu_oth_q);
    end
    // pragma translate_on
    // §8 VK_KHR_cooperative_matrix MatHelper MAC tile unit (W6).  Streams
    // A[m,k]*B[k,n]+C[m,n] over its element read port; dormant until a
    // cooperative-matrix shader path drives start_i.  Enable=MatHelperEn
    // keeps the MatHelperEn=0 arm bit-identical (all outputs tied 0).
    g6lc_apu_mathelper #(.Enable(MatHelperEn), .MatM(8), .MatN(8), .MatK(8))
    u_mathelper (
      .clk_i      (clk_i),
      .rst_ni     (rst_ni),
      .start_i    (1'b0),
      .mode_i     (3'd0),
      .sat_i      (1'b0),
      .a_data_i   (32'h0),
      .b_data_i   (32'h0),
      .c_data_i   (32'h0),
      // read/result/status outputs have no consumer until a cooperative-
      // matrix shader path drives start_i; explicitly left open.
      .rd_en_o    (),
      .rd_m_o     (),
      .rd_n_o     (),
      .rd_k_o     (),
      .out_valid_o(),
      .out_m_o    (),
      .out_n_o    (),
      .out_data_o (),
      .busy_o     (),
      .done_o     (),
      .perf_ops_o ()
    );
  end
endmodule

// Thin fixture for the yosys Enable=0/1 screens (generic flow).
module g6lc_apu_shwave_fixture
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable        = 1'b0,
  parameter int unsigned ShaderLanes   = 8,
  parameter int unsigned ShaderVec     = 4,
  parameter int unsigned ShaderRegs    = 1024,
  parameter int unsigned MaxWaves      = 32,
  parameter int unsigned ShaderIds     = 1024,
  parameter int unsigned ShaderSlots   = 8,
  parameter int unsigned ShaderWords   = 8192,
  parameter int unsigned ShaderInit    = 256,
  parameter int unsigned ShaderMembers = 256,
  parameter int unsigned ScratchBytes  = 4096,
  parameter int unsigned SlabBytes     = 16384,
  // 16M instructions for the whole dispatch.  ubo.*compute is
  // 100x100 invocations of local size 1; 1M left the tail unwritten.
  parameter int unsigned ShaderBudget  = 32'h0100_0000,
  parameter int unsigned WaitBound     = 32'd4096,
  parameter int unsigned CallDepth     = 8,
  parameter bit          MatHelperEn   = 1'b0,
  parameter bit          PerfCountersEn = 1'b0,
  parameter int unsigned RowCacheEntries = 1024
) (
  input  logic         clk_i,
  input  logic         rst_ni,
  input  logic         testmode_i,
  input  logic         disp_i,
  input  apu_sh_dispatch_t disp_pl_i,
  input  apu_sh_desc_t desc_i,
  input  apu_sh_pdsc_wr_t pdsc_wr_i,
  input  logic         pdsc_clr_i,
  input  logic [6:0]   push_n_i,
  input  logic [2047:0] push_i,
  output logic         busy_o,
  output logic         done_o,
  output apu_sh_done_t done_pl_o,
  output logic         mem_drain_o,
  output logic [2:0]   rd_slot_o,
  output logic [15:0]  prog_addr_o,
  // TP3a-3f: dedicated lookahead word address for shmod port 1.  = la_addr
  // during the front-end operand-load window (W_LD0/W_LD1) so port 1
  // prefetches N+1 while port 0 streams N's operands; = la_addr+1 during
  // la_ok (the execute pair's word B).  Never consumed by the live path.
  output logic [15:0]  prog_addr2_o,
  input  logic [31:0]  prog_data_i,
  // TP3a-3e: second program word at prog_addr2_o (shmod port 1), used only
  // by the lookahead's operand capture; never consumed by the live
  // front-end.
  input  logic [31:0]  prog_data2_i,
  output logic [9:0]   type_id_o,
  input  logic [95:0]  type_data_i,
  output logic [9:0]   const_id_o,
  input  logic [511:0] const_data_i,
  output logic [9:0]   memb_id_o,
  input  logic [63:0]  memb_data_i,
  output logic [9:0]   rm_id_o,
  input  logic [31:0]  rm_data_i,
  output logic [9:0]   init_id_o,
  input  logic [79:0]  init_data_i,
  output logic [9:0]   blk_id_o,
  input  logic [31:0]  blk_data_i,
  output logic [9:0]   phi_id_o,
  input  logic [159:0] phi_data_i,
  output logic [9:0]   func_id_o,
  input  logic [31:0]  func_data_i,
  output logic [9:0]   parm_id_o,
  input  logic [15:0]  parm_data_i,
  input  logic [127:0] entry_data_i,
  output logic         mem_re_o,
  output logic         mem_we_o,
  output logic [63:0]  mem_addr_o,
  output logic [63:0]  mem_wdata_o,
  output logic [7:0]   mem_wstrb_o,
  input  logic         mem_ready_i,
  input  logic         mem_rvalid_i,
  input  logic [63:0]  mem_rdata_i,
  input  logic         mem_err_i,
  output logic            ot_req_valid_o,
  input  logic            ot_req_ready_i,
  output apu_objtab_req_t ot_req_o,
  input  logic            ot_cpl_valid_i,
  output logic            ot_cpl_ready_o,
  input  apu_objtab_cpl_t ot_cpl_i,
  input  logic            rc_inval_i,
  output logic            tu_inval_o,
  output logic            tu_req_valid_o,
  output logic [3:0]      tu_lane_mask_o,
  output logic            tu_is_bc_o,
  output logic [3:0]      tu_bc_fmt_o,
  output logic [4:0]      tu_aniso_taps_o,
  output logic [3:0][63:0] tu_blk_addr_o,
  output logic [3:0][1:0]  tu_tx_o,
  output logic [3:0][1:0]  tu_ty_o,
  output logic            tu_fill_req_ready_o,
  output logic            tu_fill_rsp_valid_o,
  output logic [127:0]    tu_fill_rsp_data_o,
  input  logic            tu_req_ready_i,
  input  logic            tu_rsp_valid_i,
  input  logic [3:0][3:0][15:0] tu_rsp_rgba_i,
  input  logic            tu_rsp_is_fp16_i,
  input  logic            tu_fill_req_valid_i,
  input  logic [63:0]     tu_fill_addr_i,
  output logic [7*32-1:0] perf_o
);
  g6lc_apu_shwave #(.Enable(Enable), .ShaderLanes(ShaderLanes),
      .ShaderVec(ShaderVec), .ShaderRegs(ShaderRegs),
      .MaxWaves(MaxWaves), .ShaderIds(ShaderIds),
      .ShaderSlots(ShaderSlots), .ShaderWords(ShaderWords),
      .ShaderInit(ShaderInit), .ShaderMembers(ShaderMembers),
      .ScratchBytes(ScratchBytes), .SlabBytes(SlabBytes),
      .ShaderBudget(ShaderBudget), .WaitBound(WaitBound),
      .CallDepth(CallDepth), .MatHelperEn(MatHelperEn),
      .PerfCountersEn(PerfCountersEn),
      .RowCacheEntries(RowCacheEntries)
    ) i_dut (.*);
endmodule
