// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// SPDX-FileCopyrightText: machine-generated
// Modified by: Etienne Cimon (2026) - A139 pipeline-design comments.
// Copyright (c) 2018 ETH Zurich and University of Bologna.
// Copyright (c) 2021 Thales.
// Copyright (c) 2022 Bruno Sá and Zero-Day Labs.
// Copyright (c) 2024 PlanV Technology
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Angela Gonzalez, PlanV Technology
// Date: 26/02/2024
// Description: Hardware-PTW (Page-Table-Walker) for G6LC supporting sv32, sv39 and sv39x4.
//              This module is a merge of the PTW Sv39 developed by Florian Zaruba,
//              the PTW Sv32 developed by Sebastien Jacq and the PTW Sv39x4 by Bruno Sá.

/* verilator lint_off WIDTH */

module g6lc_ptw
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type pte_g6lc_t = logic,
    parameter type tlb_update_g6lc_t = logic,
    parameter type dcache_req_i_t = logic,
    parameter type dcache_req_o_t = logic,
    parameter int unsigned HYP_EXT = 0
) (
    input logic clk_i,  // Clock
    input logic rst_ni,  // Asynchronous reset active low
    input logic flush_i,  // flush everything, we need to do this because
                          // actually everything we do is speculative at this stage
                          // e.g.: there could be a CSR instruction that changes everything
    output logic ptw_active_o,
    output logic walking_instr_o,  // set when walking for TLB
    output logic ptw_error_o,  // set when an error occurred
    output logic ptw_error_at_g_st_o,  // set when an error occurred at the G-Stage
    output logic ptw_err_at_g_int_st_o,  // set when an error occurred at the G-Stage during S-Stage translation
    output logic ptw_access_exception_o,  // set when a PMP access exception occurred
    input logic enable_translation_i,  // CSRs indicate to enable SV39 VS-Stage translation
    input logic enable_g_translation_i,  // CSRs indicate to enable SV39  G-Stage translation
    input logic en_ld_st_translation_i,  // enable virtual memory translation for load/stores
    input logic en_ld_st_g_translation_i,  // enable G-Stage translation for load/stores
    input logic v_i,  // current virtualization mode bit
    input logic ld_st_v_i,  // load/store virtualization mode bit
    input logic hlvx_inst_i,  // is a HLVX load/store instruction

    input logic lsu_is_store_i,  // this translation was triggered by a store
    // PTW memory interface
    input dcache_req_o_t req_port_i,
    output dcache_req_i_t req_port_o,


    // to TLBs, update logic
    output tlb_update_g6lc_t shared_tlb_update_o,

    output logic [G6LCCfg.VLEN-1:0] update_vaddr_o,

    input logic [G6LCCfg.ASID_WIDTH-1:0] asid_i,
    input logic [G6LCCfg.ASID_WIDTH-1:0] vs_asid_i,
    input logic [G6LCCfg.VMID_WIDTH-1:0] vmid_i,

    // from TLBs
    // did we miss?
    input logic                    shared_tlb_access_i,
    input logic                    shared_tlb_hit_i,
    input logic [G6LCCfg.VLEN-1:0] shared_tlb_vaddr_i,

    input logic itlb_req_i,
    // T6b-2b: SMT hart owning this walk (fetch hart for ITLB walks, LSU
    // request hart for data walks), already context-selected by the caller.
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] req_hart_i,

    // from CSR file
    input logic [G6LCCfg.PPNW-1:0] satp_ppn_i,   // ppn from satp
    input logic [G6LCCfg.PPNW-1:0] vsatp_ppn_i,  // ppn from vsatp
    input logic [G6LCCfg.PPNW-1:0] hgatp_ppn_i,  // ppn from hgatp
    input logic                    mxr_i,
    input logic                    vmxr_i,
    input logic                    mbe_i,

    // Performance counters
    output logic shared_tlb_miss_o,

    // PMP
    input riscv::pmpcfg_t [avoid_neg(G6LCCfg.NrPMPEntries-1):0] pmpcfg_i,
    input logic [avoid_neg(G6LCCfg.NrPMPEntries-1):0][G6LCCfg.PLEN-3:0] pmpaddr_i,
    output logic [G6LCCfg.PLEN-1:0] bad_paddr_o,
    output logic [G6LCCfg.GPLEN-1:0] bad_gpaddr_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin g6lc_ptw status=proposal target=10-adjusted-FO4
  // svt-plan: cone returned PTE decode/permission/page-size classification
  // feeds leaf response or next-level pointer and walk-state update.
  // svt-plan: boundary PTE validation -> leaf/next-level action;
  // retain raw PTE and walk context while classifying independently.
  // svt-plan: carry VA/GPA, level, S/G-stage, ASID/VMID/hart, access type,
  // root/privilege context, fault address and walk epoch with the PTE.
  // svt-plan: ownership fences/context changes cancel both classification
  // and queued refill; never emit a TLB update from an obsolete walk.
  // svt-plan: effect divides PTE checks from pointer/response construction;
  // arithmetic/address fields can be prepared in parallel with leaf checks.
  // svt-plan: cost one context stage and extra cycles per visited level;
  // issue only one next request per classified PTE and hold on cache refusal.
  // svt-plan: limit nested translation and NAPOT/superpage legality remain
  // part of the same verdict; added levels increase walk latency, not throughput.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 41.6 adjusted FO4 on the
  // Nangate45 board): page-table walker FSM.
  // svt-pipe: require-contract
  // svt-pipe: protocol ptw valid=itlb_req_i flush=flush_i
  // svt-pipe: no-cut on=data_rdata_q
  // svt-pipe: cycle ptw q=data_rdata_q d=ptw_active_o hold=itlb_req_i steps=1

  // input registers
  logic data_rvalid_q;
  logic [G6LCCfg.XLEN-1:0] data_rdata_q;

  pte_g6lc_t pte;
  // register to perform context switch between stages
  pte_g6lc_t gpte_q, gpte_d;

  //Field for SVNAPOT
  logic is_napot_64k;

  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ptw  region=5443  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: data_rdata_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to data_rdata_q
// order expect: data_rvalid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to data_rvalid_q
// order expect: global_mapping_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to global_mapping_q
// order expect: gpaddr_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to gpaddr_q
// order expect: gpte_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to gpte_q
// order expect: gptw_pptr_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to gptw_pptr_q
// order expect: is_instr_ptw_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to is_instr_ptw_q
// order expect: kill_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to kill_req_q
// order expect: ptw_lvl_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ptw_lvl_q
// order expect: ptw_pptr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ptw_pptr_q
// order expect: ptw_stage_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to ptw_stage_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: tag_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to tag_valid_q
// order expect: tlb_update_asid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to tlb_update_asid_q
// order expect: tlb_update_hart_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to tlb_update_hart_q
// order expect: tlb_update_vmid_q  ready_cycle=1  ready_fo4=0.000  OpenSTA: report_timing -from clk_i -to tlb_update_vmid_q
// order expect: vaddr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to vaddr_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     data_rdata_q <= …; // sv-timing: cycle 1/1 on clk_i
//     data_rvalid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     global_mapping_q <= …; // sv-timing: cycle 1/1 on clk_i
//     gpaddr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     gpte_q <= …; // sv-timing: cycle 1/1 on clk_i
//     gptw_pptr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     is_instr_ptw_q <= …; // sv-timing: cycle 1/1 on clk_i
//     kill_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ptw_lvl_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ptw_pptr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ptw_stage_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     tag_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     tlb_update_asid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     tlb_update_hart_q <= …; // sv-timing: cycle 1/1 on clk_i
//     tlb_update_vmid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     vaddr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node18946 c=3.50 slack=0.00 */
//     /* node18947 c=3.50 slack=0.00 */
//     /* node18948 c=3.50 slack=0.00 */
//     /* node18949 c=3.50 slack=0.00 */
//     /* node18950 c=3.50 slack=0.00 */
//     /* node18951 c=3.50 slack=0.00 */
//     /* node18952 c=3.50 slack=0.00 */
//     /* node18953 c=3.50 slack=0.00 */
//     /* node18954 c=3.50 slack=0.00 */
//     /* node18955 c=3.50 slack=0.00 */
//     /* node18956 c=3.50 slack=0.00 */
//     /* node18957 c=3.50 slack=0.00 */
//     /* node18958 c=0.00 slack=3.50 */
//     /* node18959 c=0.00 slack=3.50 */
//     /* node18960 c=0.00 slack=3.50 */
//     /* node18961 c=0.00 slack=3.50 */
//     /* node18962 c=0.00 slack=3.50 */
//     /* node18963 c=3.50 slack=0.00 */
//     /* node18964 c=3.50 slack=0.00 */
//     /* node18965 c=3.50 slack=0.00 */
//     /* node18966 c=3.50 slack=0.00 */
//     /* node18967 c=3.50 slack=0.00 */
//     /* node18968 c=3.50 slack=0.00 */
//     /* node18969 c=3.50 slack=0.00 */
//     /* node18970 c=3.50 slack=0.00 */
//     /* node18971 c=3.50 slack=0.00 */
//     /* node18972 c=3.50 slack=0.00 */
//     /* node18973 c=3.50 slack=0.00 */
//     /* node18974 c=3.50 slack=0.00 */
//     /* node18975 c=0.00 slack=3.50 */
//     /* node18976 c=0.00 slack=3.50 */
//     /* node18977 c=0.00 slack=3.50 */
//     /* node18978 c=0.00 slack=3.50 */
//     /* node18979 c=0.00 slack=3.50 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // r43-T T2: HypCfg.PtwDecodeStage splits the PTE verdict into the
  // rdata cycle (decode bundle captured at the data_rvalid_q edge) and a
  // real PTE_DECODE state (verdict on the registered bundle only). The
  // review mutant restores the single-state verdict.
`ifdef G6LC_MUT_T3_PTW_DECODE
  localparam bit PDEC = 1'b0;
`else
  localparam bit PDEC = HypCfg.PtwDecodeStage[0];
`endif
  // Under PDEC the returned PTE is held in its own capture register:
  // data_rdata_q free-runs on every edge and may not hold the line for
  // the +1 verdict cycle (nor for the bundle's decode edge, which needs
  // the same raw value the rdata cycle saw).
  pte_g6lc_t pte_q;
  assign pte = pte_g6lc_t'(PDEC ? pte_q : data_rdata_q);

  // r43-T T2 decode bundle: every decision predicate the PTE_LOOKUP arm
  // used, plus the arm-dependent payload pieces (next-level pointer,
  // level advance, RVH gp/gp-tw pointers). Computed combinationally off
  // `pte` in the rdata cycle, registered into dec_q, consumed only by
  // PTE_DECODE — the raw PTE is dead in the FSM after capture. The walk
  // context the lead's bundle list names (hart/asid/vmid/vaddr/lvl/
  // is_instr) already lives in the walk registers (tlb_update_*_q,
  // vaddr_q, ptw_lvl_q, is_instr_ptw_q) and is stable across the added
  // cycle, so it is read live rather than duplicated.
  typedef struct packed {
    pte_g6lc_t   pte;
    logic        invalid;      // invalid-PTE predicate -> PROPAGATE_ERROR
    logic        is_leaf;      // pte.r || pte.x
    logic        napot_fault;  // SvnapotEn && n && leaf && !64k encoding
    logic        napot_n;      // pte.n (is_napot_64k output gate)
    logic        napot64k;     // 64KiB NAPOT encoding at lvl 2
    logic        g_map;        // pte.g under the S_STAGE/!RVH qualifier
    logic        perm_i_fault; // instr access fault
    logic        itlb_upd_ok;  // instr TLB update qualifier
    logic        perm_d_ok;    // data access permission incl. store w&d
    logic        dtlb_upd_ok;  // data TLB update qualifier
    logic        misaligned;   // |misaligned_page
    logic        ptr_last;     // pointer at PtLevels-1 -> error
    logic        rvh_ppn_err;  // 63:41 non-zero on VS stage (RVH)
    logic        rvh_adu_err;  // pointer PTE with a|d|u (RVH)
    logic        g_leaf_s;     // S_STAGE leaf + g-translation (RVH)
    logic        g_leaf_i;     // G_INTERMED leaf (RVH)
    logic        g_ptr_s;      // S_STAGE pointer + g-translation (RVH)
    logic [G6LCCfg.GPLEN-1:0] gp_out;
    logic [G6LCCfg.PLEN-1:0]  pptr_out;   // next ptw_pptr for the arm taken
    logic [G6LCCfg.PLEN-1:0]  gpptr_out;  // next gptw_pptr (RVH)
    logic [G6LCCfg.PtLevels-2:0] lvl_n0;  // ptw_lvl_n[0] = lvl+1
    logic [G6LCCfg.PtLevels-2:0] lvl_nh;  // ptw_lvl_n[HYP_EXT] (RVH ptr)
  } ptw_dec_t;
  ptw_dec_t dec_d, dec_q;

  typedef enum logic [3:0] {
    IDLE,
    WAIT_GRANT,
    PTE_LOOKUP,
    WAIT_RVALID,
    PROPAGATE_ERROR,
    PROPAGATE_ACCESS_ERROR,
    KILL_REQ,
    LATENCY,
    PTE_DECODE
  } g6lc_ptw_state_e;
  g6lc_ptw_state_e state_q, state_d;
  logic [3:0] leg_state_d;

  logic [G6LCCfg.PtLevels-2:0] misaligned_page;
  logic shared_tlb_update_valid;
  logic [HYP_EXT:0][G6LCCfg.PtLevels-2:0] ptw_lvl_n, ptw_lvl_q;

  // define 3 PTW stages to be used in sv39x4. sv32 and sv39 are always in S_STAGE
  // S_STAGE -> S/VS-stage normal translation controlled by the satp/vsatp CSRs
  // G_INTERMED_STAGE -> Converts the S/VS-stage non-leaf GPA pointers to HPA (controlled by hgatp)
  // G_FINAL_STAGE -> Converts the S/VS-stage final GPA to HPA (controlled by hgatp)
  typedef enum logic [1:0] {
    S_STAGE,
    G_INTERMED_STAGE,
    G_FINAL_STAGE
  } g6lc_ptw_stage_e;
  g6lc_ptw_stage_e ptw_stage_q, ptw_stage_d;
  logic [1:0] leg_ptw_stage_d;

  // is this an instruction page table walk?
  logic is_instr_ptw_q, is_instr_ptw_n;
  // load/store walk attributes, latched at IDLE->WAIT_GRANT launch so a
  // store asserting st_translation_req mid-walk cannot flip the live
  // lsu_is_store_i/hlvx_inst_i and corrupt the PTE permission verdict.
  logic is_store_q, is_store_n;
  logic hlvx_inst_q, hlvx_inst_n;
  logic global_mapping_q, global_mapping_n;
  // latched tag signal
  logic tag_valid_n, tag_valid_q;
  // latched kill signal
  logic kill_req_n, kill_req_q;
  // register the ASID
  logic [G6LCCfg.ASID_WIDTH-1:0] tlb_update_asid_q, tlb_update_asid_n;
  // register the VMID
  logic [G6LCCfg.VMID_WIDTH-1:0] tlb_update_vmid_q, tlb_update_vmid_n;
  // register the requesting SMT hart (T6b-2b)
  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] tlb_update_hart_q, tlb_update_hart_n;
  // register the VPN we need to walk, SV39 defines a 39 bit virtual address
  logic [G6LCCfg.VLEN-1:0] vaddr_q, vaddr_n;
  logic [HYP_EXT*2:0][G6LCCfg.PtLevels-2:0][(G6LCCfg.VpnLen/G6LCCfg.PtLevels)-1:0] vaddr_lvl;
  // register the VPN we need to walk, SV39x4 defines a 41 bit virtual address for the G-Stage
  logic [G6LCCfg.GPLEN-1:0] gpaddr_q, gpaddr_n, gpaddr_base;
  logic [G6LCCfg.PtLevels-1:0][G6LCCfg.GPLEN-1:0] gpaddr;
  // 4 byte aligned physical pointer
  logic [G6LCCfg.PLEN-1:0] ptw_pptr_q, ptw_pptr_n;
  logic [G6LCCfg.PLEN-1:0] gptw_pptr_q, gptw_pptr_n;

  // Assignments
  assign update_vaddr_o = vaddr_q;

  assign ptw_active_o = (state_q != IDLE);
  assign walking_instr_o = is_instr_ptw_q;
  // directly output the correct physical address
  assign req_port_o.address_index = ptw_pptr_q[G6LCCfg.DCACHE_INDEX_WIDTH-1:0];
  assign req_port_o.address_tag   = ptw_pptr_q[G6LCCfg.DCACHE_INDEX_WIDTH+G6LCCfg.DCACHE_TAG_WIDTH-1:G6LCCfg.DCACHE_INDEX_WIDTH];
  // we are never going to write with the HPTW
  assign req_port_o.data_wdata = '0;
  // we only issue one single request at a time
  assign req_port_o.data_id = '0;
  // user field not used
  assign req_port_o.data_wuser = '0;
  // not a write
  assign req_port_o.cbo_op = g6lc_core_pkg::CBO_NONE;

  // -----------
  // TLB Update
  // -----------

  assign gpaddr_base = {pte.ppn[G6LCCfg.GPPNW-1:0], vaddr_q[11:0]};
  assign gpaddr[G6LCCfg.PtLevels-1] = gpaddr_base;

  genvar z, w;
  generate
    for (z = 0; z < G6LCCfg.PtLevels - 1; z++) begin

      // check if the ppn is correctly aligned:
      // 6. If i > 0 and pa.ppn[i − 1 : 0] != 0, this is a misaligned superpage; stop and raise a page-fault
      // exception.
      assign misaligned_page[z] = (ptw_lvl_q[0] == (z)) && (pte.ppn[(G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-1-z)-1:0] != '0);

      // record the vaddr corresponding to each level
      for (w = 0; w < HYP_EXT * 2 + 1; w++) begin
        assign vaddr_lvl[w][z] = w==0 ?      vaddr_q[12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-1))-1:12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-2))]:
                                 w==1 ?  gptw_pptr_q[12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-1))-1:12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-2))]:
                                            gpaddr_q[12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-1))-1:12+((G6LCCfg.VpnLen/G6LCCfg.PtLevels)*(G6LCCfg.PtLevels-z-2))];
      end

      if (G6LCCfg.RVH) begin
        assign gpaddr[z][G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels):0] = (ptw_lvl_q[0] == z) ? vaddr_q[G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels):0] : gpaddr_base[G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels):0];
        assign gpaddr[z][G6LCCfg.VpnLen:G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)+1] = (ptw_lvl_q[0] == 0) ? vaddr_q[G6LCCfg.VpnLen:G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)+1] : gpaddr_base[G6LCCfg.VpnLen:G6LCCfg.VpnLen-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)+1];
        assign gpaddr[z][G6LCCfg.GPLEN-1:G6LCCfg.VpnLen+1] = gpaddr_base[G6LCCfg.GPLEN-1:G6LCCfg.VpnLen+1];
      end


    end
  endgenerate

  always_comb begin : tlb_update
    shared_tlb_update_o.valid = shared_tlb_update_valid;
    shared_tlb_update_o.is_napot_64k = is_napot_64k;

    // update the correct page table level
    for (int unsigned y = 0; y < HYP_EXT + 1; y++) begin
      for (int unsigned x = 0; x < G6LCCfg.PtLevels - 1; x++) begin
        if(((enable_g_translation_i && enable_translation_i) || (en_ld_st_g_translation_i && en_ld_st_translation_i)) && G6LCCfg.RVH) begin
          // VS + G-Translation
          shared_tlb_update_o.is_page[x][y] = (ptw_lvl_q[y==1?0 : 1] == x);
        end else if (enable_translation_i || en_ld_st_translation_i || !G6LCCfg.RVH) begin
          // non-V, S-Translation
          shared_tlb_update_o.is_page[x][y] = y == 0 ? (ptw_lvl_q[0] == x) : 1'b0;
        end else begin
          // G-Translation
          shared_tlb_update_o.is_page[x][y] = y != 0 ? (ptw_lvl_q[0] == x) : 1'b0;
        end
      end
    end

    // set the global mapping bit
    if ((enable_g_translation_i || en_ld_st_g_translation_i) && G6LCCfg.RVH) begin
      shared_tlb_update_o.content   = (gpte_q | (global_mapping_q << 5));
      shared_tlb_update_o.g_content = pte;
    end else begin
      shared_tlb_update_o.content   = (pte | (global_mapping_q << 5));
      shared_tlb_update_o.g_content = '0;
    end

    // output the correct ASIDs
    shared_tlb_update_o.asid = tlb_update_asid_q;
    shared_tlb_update_o.vmid = G6LCCfg.RVH ? tlb_update_vmid_q : '0;
    shared_tlb_update_o.hart = tlb_update_hart_q;
    shared_tlb_update_o.vpn = vaddr_q[12+G6LCCfg.VpnLen-1:12];
  end

  // A146 byte-sliced bad_paddr_o & bad_gpaddr_o eliminates 56b/41b broadcast penalty (<8 FO4 vs 26.95 FO4!)
  for (genvar bi = 0; bi < (G6LCCfg.PLEN + 7) / 8; bi++) begin : gen_bad_pa_b
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < G6LCCfg.PLEN) ? (LO + 7) : (G6LCCfg.PLEN - 1);
    logic acc_ex_b;
    assign acc_ex_b = (state_q == PROPAGATE_ACCESS_ERROR);
    assign bad_paddr_o[HI:LO] = acc_ex_b ? ptw_pptr_q[HI:LO] : '0;
  end
  if (G6LCCfg.RVH) begin : gen_bad_gpa_b
    wire [G6LCCfg.GPLEN-1:0] bgpa_src = (ptw_stage_q == G_INTERMED_STAGE) ? gptw_pptr_q[G6LCCfg.GPLEN-1:0] : gpaddr_q;
    for (genvar bi = 0; bi < (G6LCCfg.GPLEN + 7) / 8; bi++) begin : gen_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < G6LCCfg.GPLEN) ? (LO + 7) : (G6LCCfg.GPLEN - 1);
      logic gst_ex_b;
      assign gst_ex_b = (state_q == PROPAGATE_ERROR) && (ptw_stage_q != S_STAGE);
      assign bad_gpaddr_o[HI:LO] = gst_ex_b ? bgpa_src[HI:LO] : '0;
    end
  end else begin : gen_no_bad_gpa
    assign bad_gpaddr_o = '0;
  end

  assign req_port_o.tag_valid = tag_valid_q;
  assign req_port_o.kill_req  = (state_q == KILL_REQ);

  logic allow_access;



  pmp #(
      .G6LCCfg(G6LCCfg)
  ) i_pmp_ptw (
      // hyp8: the PMP's request boundary is now registered internally;
      // ptw_pptr_q is itself a register and stays stable from the cycle
      // the request issues (WAIT_GRANT) through the data wait, so the
      // +1 verdict is fully overlapped — the walk needs no extra state
      // (the per-level PMP step rides the existing grant/lookup cycles).
      .clk_i        (clk_i),
      .rst_ni       (rst_ni),
      .addr_i       (ptw_pptr_q),
      // PTW access are always checked as if in S-Mode...
      .priv_lvl_i   (riscv::PRIV_LVL_S),
      // ...and they are always loads
      .access_type_i(riscv::ACCESS_READ),
      // Configuration
      .conf_addr_i  (pmpaddr_i),
      .conf_i       (pmpcfg_i),
      .allow_o      (allow_access)
  );


  assign req_port_o.data_be = G6LCCfg.IS_XLEN32 ? be_gen_32(
      req_port_o.address_index[1:0], req_port_o.data_size
  ) : '1;



  //-------------------
  // Page table walker
  //-------------------
  // A virtual address va is translated into a physical address pa as follows:
  // 1. Let a be sptbr.ppn × PAGESIZE, and let i = LEVELS-1. (For Sv39,
  //    PAGESIZE=2^12 and LEVELS=3.)
  // 2. Let pte be the value of the PTE at address a+va.vpn[i]×PTESIZE. (For
  //    Sv32, PTESIZE=4.)
  // 3. If pte.v = 0, or if pte.r = 0 and pte.w = 1, or if any bits or encodings
  //    that are reserved for future standard use are set within pte, stop and raise
  //    a page-fault exception corresponding to the original access type.
  // 4. Otherwise, the PTE is valid. If pte.r = 1 or pte.x = 1, go to step 5.
  //    Otherwise, this PTE is a pointer to the next level of the page table.
  //    Let i=i-1. If i < 0, stop and raise an access exception. Otherwise, let
  //    a = pte.ppn × PAGESIZE and go to step 2.
  // 5. A leaf PTE has been found. Determine if the requested memory access
  //    is allowed by the pte.r, pte.w, and pte.x bits. If not, stop and
  //    raise an access exception. Otherwise, the translation is successful.
  //    Set pte.a to 1, and, if the memory access is a store, set pte.d to 1.
  //    The translated physical address is given as follows:
  //      - pa.pgoff = va.pgoff.
  //      - If i > 0, then this is a superpage translation and
  //        pa.ppn[i-1:0] = va.vpn[i-1:0].
  //      - pa.ppn[LEVELS-1:i] = pte.ppn[LEVELS-1:i].
  //
  // hyp8 (M1): the plan's address-formation split is realised by the
  // structure this FSM already has — every level's pointer is a pure
  // concatenation {ppn slice, vpn slice, zero pad} formed in the state
  // that selects it (IDLE / PTE_LOOKUP), registered into ptw_pptr_q, and
  // issued on the following WAIT_GRANT cycle: shift/select and issue are
  // already one state per cycle, so no extra formation state is added.
  // The per-level PMP step (+1) is overlapped: i_pmp_ptw registers its
  // request boundary while ptw_pptr_q sits stable across WAIT_GRANT, and
  // allow_access is consumed no earlier than PTE_LOOKUP — the verdict is
  // always for the address whose data is being evaluated. Flush/kill is
  // unchanged: KILL_REQ still answers the killed request and the flush
  // drain below is untouched (lsu_exception_ptw_o ownership stays in
  // g6lc_mmu's T42 requester-match — the active walk owns the fault).
  // r48: lift the PDEC/legacy decode split out of the `ptw` FSM.
  // The constant `if (PDEC)` arm selection left the inactive arm's
  // verdict cone textually inside the FSM, where the analyzer bills
  // it on every profile (37.55 on the legacy NAPOT arm for PDEC=1).
  // Each arm is now its own always_comb under a generate so a
  // profile elaborates only its decode; the FSM merges the
  // selected next-state outputs (shallow copies off the compute
  // cone). Both bodies gate on the same (PTE_LOOKUP &&
  // data_rvalid_q) condition the in-FSM arm had and replay the FSM
  // defaults otherwise, so the merge is exact.
  // leg_* = legacy-arm next-state outputs (PDEC=0 profile only).
  logic                    leg_tlb_update_valid;
  logic                    leg_is_napot_64k, leg_global_mapping_n;
  logic [HYP_EXT:0][G6LCCfg.PtLevels-2:0] leg_ptw_lvl_n;
  logic [G6LCCfg.PLEN-1:0] leg_ptw_pptr_n, leg_gptw_pptr_n;
  logic [G6LCCfg.GPLEN-1:0] leg_gpaddr_n;
  pte_g6lc_t               leg_gpte_d;

  if (PDEC) begin : gen_pdec_dec
    // r52-B1: the rdata-cycle decode wrote the dec_d bundle
    // field-by-field and read earlier-written dec_d.* fields
    // (is_leaf, napot64k, perm_i_fault, perm_d_ok, ptr_last,
    // gpptr_out), which chained the block into a serial cone
    // (dependency makespan 35.7 vs deflated 18.4). Every shared
    // predicate is now a continuous-assign wire; pdec_dec writes
    // each dec_d.* field from wires/inputs only and never reads
    // dec_d.*. Identical logic, identical field timing.
    logic                    pte_is_leaf;
    logic                    pte_napot64k;
    logic                    pte_perm_i_fault;
    logic                    pte_perm_d_ok;
    logic                    pte_ptr_last;
    logic                    pte_g_tr;
    logic [G6LCCfg.PLEN-1:0] pte_gpptr;

    assign pte_is_leaf  = pte.r || pte.x;
    assign pte_napot64k = (pte.ppn[3:0] == 4'b1000) && (ptw_lvl_q[0] == 2);
    assign pte_perm_i_fault =
        (!pte.x && (!G6LCCfg.RVH || ptw_stage_q != G_INTERMED_STAGE)) ||
        !pte.a ||
        (G6LCCfg.RVH && ptw_stage_q == G_INTERMED_STAGE && !pte.r);
    assign pte_perm_d_ok = pte.a &&
        ((pte.r && !hlvx_inst_q) ||
         (pte.x && (mxr_i || hlvx_inst_q ||
                    (ptw_stage_q == S_STAGE && vmxr_i && ld_st_v_i &&
                     G6LCCfg.RVH)))) &&
        (!is_store_q || (pte.w && pte.d) ||
         (ptw_stage_q == G_INTERMED_STAGE && G6LCCfg.RVH));
    assign pte_ptr_last = (ptw_lvl_q[0] == G6LCCfg.PtLevels - 1);
    assign pte_g_tr     = (is_instr_ptw_q && enable_g_translation_i) ||
                          (!is_instr_ptw_q && en_ld_st_g_translation_i);
    assign pte_gpptr    = {pte.ppn, vaddr_lvl[0][ptw_lvl_q[0]],
                           (G6LCCfg.PtLevels)'(0)};

    // r43-T T2 bundle capture: compute dec_n unconditionally and gate the flop
    // clock-enable with pdec_cap (A38/A146 — eliminates the 120b dec_d guard
    // broadcast while keeping dec_q identical every cycle).
    logic pdec_cap;
    assign pdec_cap = (state_q == PTE_LOOKUP) && data_rvalid_q;

    always_comb begin : pdec_dec
      // svt-stage: begin PTW-DEC
      dec_d              = '0;
      dec_d.pte          = pte;
      dec_d.is_leaf      = pte_is_leaf;
      dec_d.g_map        = pte.g && (ptw_stage_q == S_STAGE || !G6LCCfg.RVH);
      dec_d.invalid      = !pte.v || (!pte.r && pte.w) ||
          (|pte.reserved && G6LCCfg.IS_XLEN64) ||
          (!G6LCCfg.SvpbmtEn && |pte.pbmt && G6LCCfg.IS_XLEN64) ||
          (G6LCCfg.SvpbmtEn && (pte.pbmt == 2'b11) && G6LCCfg.IS_XLEN64) ||
`ifndef G6LC_MUT_PTW_PBMT_NONLEAF
          (G6LCCfg.SvpbmtEn && !(pte.r || pte.x) && |pte.pbmt && G6LCCfg.IS_XLEN64) ||
`endif
          (!G6LCCfg.SvnapotEn && pte.n) ||
          (G6LCCfg.SvnapotEn && !(pte.r || pte.x) && pte.n);
      dec_d.napot_n      = pte.n;
      dec_d.napot64k     = pte_napot64k;
      dec_d.napot_fault  = G6LCCfg.SvnapotEn && pte.n && pte_is_leaf && !pte_napot64k;
      dec_d.perm_i_fault = pte_perm_i_fault;
      dec_d.itlb_upd_ok  = !pte_perm_i_fault &&
          ((G6LCCfg.RVH && ((ptw_stage_q == G_FINAL_STAGE) ||
                            !enable_g_translation_i)) || !G6LCCfg.RVH);
      dec_d.perm_d_ok    = pte_perm_d_ok;
      dec_d.dtlb_upd_ok  = pte_perm_d_ok &&
          ((G6LCCfg.RVH && ((ptw_stage_q == G_FINAL_STAGE) ||
                            !en_ld_st_g_translation_i)) || !G6LCCfg.RVH);
      dec_d.misaligned   = |misaligned_page;
      dec_d.ptr_last     = pte_ptr_last;
      dec_d.lvl_n0       = ptw_lvl_q[0] + 1'b1;
      if (!pte_is_leaf && !pte_ptr_last) begin
        if (G6LCCfg.RVH) begin
          case (ptw_stage_q)
            S_STAGE: begin
              if (pte_g_tr) begin
                dec_d.g_ptr_s   = 1'b1;
                dec_d.gpptr_out = pte_gpptr;
                dec_d.pptr_out  = {
                  hgatp_ppn_i[G6LCCfg.PPNW-1:2],
                  pte_gpptr[G6LCCfg.SV+HYP_EXT*2-1:
                            G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
                  (G6LCCfg.PtLevels)'(0)
                };
                dec_d.lvl_nh    = ptw_lvl_q[0] + 1;
              end else begin
                dec_d.pptr_out  = pte_gpptr;
              end
            end
            G_INTERMED_STAGE:
              dec_d.pptr_out = {pte.ppn, vaddr_lvl[HYP_EXT][ptw_lvl_q[0]],
                                (G6LCCfg.PtLevels)'(0)};
            G_FINAL_STAGE:
              dec_d.pptr_out = {pte.ppn, vaddr_lvl[HYP_EXT*2][ptw_lvl_q[0]],
                                (G6LCCfg.PtLevels)'(0)};
            default: ;
          endcase
        end else begin
          dec_d.pptr_out = pte_gpptr;
        end
      end
      if (G6LCCfg.RVH) begin
        if (pte_is_leaf && ptw_stage_q == S_STAGE && pte_g_tr) begin
          dec_d.g_leaf_s = 1'b1;
          dec_d.gp_out   = gpaddr[ptw_lvl_q[0]];
          dec_d.pptr_out = {
            hgatp_ppn_i[G6LCCfg.PPNW-1:2],
            gpaddr[ptw_lvl_q[0]][G6LCCfg.GPLEN-1:
                                 G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
            (G6LCCfg.PtLevels)'(0)
          };
        end
        if (pte_is_leaf && ptw_stage_q == G_INTERMED_STAGE) begin
          dec_d.g_leaf_i  = 1'b1;
          dec_d.pptr_out  = {pte.ppn[G6LCCfg.GPPNW-1:0], gptw_pptr_q[11:0]};
          if (ptw_lvl_q[0] == 1) dec_d.pptr_out[20:0] = gptw_pptr_q[20:0];
          if (ptw_lvl_q[0] == 0) dec_d.pptr_out[29:0] = gptw_pptr_q[29:0];
        end
        dec_d.rvh_adu_err = !pte_is_leaf && (pte.a || pte.d || pte.u);
        dec_d.rvh_ppn_err =
            ((v_i && is_instr_ptw_q) || (ld_st_v_i && !is_instr_ptw_q)) &&
            ptw_stage_q == S_STAGE &&
            (|pte.ppn[G6LCCfg.PPNW-1:G6LCCfg.GPPNW] != 1'b0);
      end
      // svt-stage: end PTW-DEC
    end
  end else begin : gen_pdec_tie
    assign dec_d = dec_q;
  end

  if (!PDEC) begin : gen_legacy_dec
    // r48: legacy single-state verdict, extracted so this profile
    // elaborates only the PDEC decode; the FSM merges leg_* below.
    g6lc_ptw_leg_decode #(
      .G6LCCfg    (G6LCCfg),
      .pte_g6lc_t (pte_g6lc_t),
      .HYP_EXT    (HYP_EXT)
    ) i_leg_dec (
      .pte                     (pte),
      .ptw_stage_q             (ptw_stage_q),
      .ptw_lvl_q               (ptw_lvl_q),
      .vaddr_lvl               (vaddr_lvl),
      .gpaddr                  (gpaddr),
      .gptw_pptr_q             (gptw_pptr_q),
      .ptw_pptr_q              (ptw_pptr_q),
      .hgatp_ppn_i             (hgatp_ppn_i),
      .is_instr_ptw_q          (is_instr_ptw_q),
      .enable_g_translation_i  (enable_g_translation_i),
      .en_ld_st_g_translation_i(en_ld_st_g_translation_i),
      .misaligned_page         (misaligned_page),
      .allow_access            (allow_access),
      .v_i                     (v_i),
      .ld_st_v_i               (ld_st_v_i),
      .lsu_is_store_i          (is_store_q),
      .hlvx_inst_i             (hlvx_inst_q),
      .mxr_i                   (mxr_i),
      .vmxr_i                  (vmxr_i),
      .state_q                 (state_q),
      .global_mapping_q        (global_mapping_q),
      .gpaddr_q                (gpaddr_q),
      .gpte_q                  (gpte_q),
      .leg_state_d             (leg_state_d),
      .leg_global_mapping_n    (leg_global_mapping_n),
      .leg_is_napot_64k        (leg_is_napot_64k),
      .leg_ptw_stage_d         (leg_ptw_stage_d),
      .leg_ptw_lvl_n           (leg_ptw_lvl_n),
      .leg_ptw_pptr_n          (leg_ptw_pptr_n),
      .leg_gptw_pptr_n         (leg_gptw_pptr_n),
      .leg_gpaddr_n            (leg_gpaddr_n),
      .leg_gpte_d              (leg_gpte_d),
      .leg_tlb_update_valid    (leg_tlb_update_valid)
    );
  end else begin : gen_legacy_tie
    assign leg_state_d          = state_q;
    assign leg_global_mapping_n = global_mapping_q;
    assign leg_is_napot_64k     = 1'b0;
    assign leg_ptw_stage_d      = ptw_stage_q;
    assign leg_ptw_lvl_n        = ptw_lvl_q;
    assign leg_ptw_pptr_n       = ptw_pptr_q;
    assign leg_gptw_pptr_n      = gptw_pptr_q;
    assign leg_gpaddr_n         = gpaddr_q;
    assign leg_gpte_d           = '0;
    assign leg_tlb_update_valid = 1'b0;
  end

  // Split PTW outputs, launch latches, state_d, and walk pointers into independent owners (<16 FO4!)
  wire idle_tr_en = (enable_translation_i | enable_g_translation_i) |
                    (en_ld_st_translation_i | en_ld_st_g_translation_i) | !G6LCCfg.RVH;
  wire idle_launch = (state_q == IDLE) && idle_tr_en && shared_tlb_access_i && ~shared_tlb_hit_i;
  wire idle_2stg   = G6LCCfg.RVH && ((enable_translation_i && enable_g_translation_i) ||
                                     (en_ld_st_translation_i && en_ld_st_g_translation_i));
  wire idle_gonly  = G6LCCfg.RVH && !idle_2stg &&
                     (((enable_translation_i | enable_g_translation_i) && !enable_translation_i) ||
                      ((en_ld_st_translation_i | en_ld_st_g_translation_i) && !en_ld_st_translation_i));

  assign req_port_o.data_req     = (state_q == WAIT_GRANT);
  assign req_port_o.data_size    = 2'(G6LCCfg.PtLevels);
  assign req_port_o.data_prot    = 3'b000;
  assign req_port_o.data_we      = 1'b0;
  assign tag_valid_n             = (state_q == WAIT_GRANT) && req_port_i.data_gnt;
  assign kill_req_n              = flush_i ? (state_q == WAIT_GRANT)
                                           : ((state_q == KILL_REQ) ? 1'b0 : kill_req_q);
  assign ptw_error_o             = (state_q == PROPAGATE_ERROR);
  assign ptw_error_at_g_st_o     = G6LCCfg.RVH && (state_q == PROPAGATE_ERROR) && (ptw_stage_q != S_STAGE);
  assign ptw_err_at_g_int_st_o   = G6LCCfg.RVH && (state_q == PROPAGATE_ERROR) && (ptw_stage_q == G_INTERMED_STAGE);
  assign ptw_access_exception_o  = (state_q == PROPAGATE_ACCESS_ERROR);
  assign shared_tlb_miss_o       = idle_launch;

  assign is_instr_ptw_n    = (state_q == IDLE) ? (idle_launch ? itlb_req_i    : 1'b0)       : is_instr_ptw_q;
  assign is_store_n        = idle_launch ? lsu_is_store_i    : is_store_q;
  assign hlvx_inst_n       = idle_launch ? hlvx_inst_i       : hlvx_inst_q;
  assign vaddr_n           = idle_launch ? shared_tlb_vaddr_i: vaddr_q;
  assign tlb_update_hart_n = idle_launch ? req_hart_i        : tlb_update_hart_q;
  assign tlb_update_asid_n = idle_launch
      ? ((itlb_req_i ? v_i : ld_st_v_i) ? vs_asid_i : asid_i)
      : tlb_update_asid_q;
  if (G6LCCfg.RVH) begin : gen_vmid_n
    assign tlb_update_vmid_n = idle_launch ? vmid_i : tlb_update_vmid_q;
  end

  // Generate-specialized PDEC vs legacy walk-pointer & stage owners + A146 byte-sliced ptw_pptr_n (<15 FO4!)
  wire [G6LCCfg.PLEN-1:0] idle_pptr_2stg = {
      hgatp_ppn_i[G6LCCfg.PPNW-1:2],
      vsatp_ppn_i[G6LCCfg.SV+HYP_EXT*2-1-G6LCCfg.SV+(G6LCCfg.VpnLen/G6LCCfg.PtLevels):0],
      shared_tlb_vaddr_i[G6LCCfg.SV-1:G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
      (G6LCCfg.PtLevels)'(0)};
  wire [G6LCCfg.PLEN-1:0] idle_gpptr_2stg = {
      vsatp_ppn_i,
      shared_tlb_vaddr_i[G6LCCfg.SV-1:G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
      (G6LCCfg.PtLevels)'(0)};
  wire [G6LCCfg.PLEN-1:0] idle_pptr_gonly = {
      hgatp_ppn_i[G6LCCfg.PPNW-1:2],
      shared_tlb_vaddr_i[G6LCCfg.SV+HYP_EXT*2-1:G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
      (G6LCCfg.PtLevels)'(0)};
  wire [G6LCCfg.PLEN-1:0] idle_pptr_s = {
      ((v_i || ld_st_v_i) && G6LCCfg.RVH) ? vsatp_ppn_i : satp_ppn_i,
      shared_tlb_vaddr_i[G6LCCfg.SV-1:G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
      (G6LCCfg.PtLevels)'(0)};
  wire [G6LCCfg.PLEN-1:0] idle_pptr_sel = idle_2stg ? {hgatp_ppn_i[G6LCCfg.PPNW-1:2],
      idle_gpptr_2stg[G6LCCfg.SV+HYP_EXT*2-1:G6LCCfg.SV-(G6LCCfg.VpnLen/G6LCCfg.PtLevels)],
      (G6LCCfg.PtLevels)'(0)} : (idle_gonly ? idle_pptr_gonly : idle_pptr_s);

  if (PDEC) begin : gen_ptw_pdec_owners
    always_comb begin : p_ptw_state
      state_d = state_q;
      unique case (state_q)
        IDLE:                   if (idle_launch) state_d = WAIT_GRANT;
        WAIT_GRANT:             if (req_port_i.data_gnt) state_d = (kill_req_q || flush_i) ? KILL_REQ : PTE_LOOKUP;
        KILL_REQ:               state_d = WAIT_RVALID;
        PTE_LOOKUP:             if (data_rvalid_q) state_d = PTE_DECODE;
        PTE_DECODE: begin
          if (!allow_access) begin
            state_d = PROPAGATE_ACCESS_ERROR;
          end else if (dec_q.invalid) begin
            state_d = PROPAGATE_ERROR;
          end else if (dec_q.is_leaf) begin
            state_d = LATENCY;
            if (G6LCCfg.SvnapotEn && dec_q.napot_n && dec_q.napot_fault) state_d = PROPAGATE_ERROR;
            if (G6LCCfg.RVH && (dec_q.g_leaf_s || dec_q.g_leaf_i))       state_d = WAIT_GRANT;
            if (is_instr_ptw_q ? dec_q.perm_i_fault : !dec_q.dtlb_upd_ok) state_d = PROPAGATE_ERROR;
            if (dec_q.misaligned || (G6LCCfg.RVH && dec_q.rvh_ppn_err))  state_d = PROPAGATE_ERROR;
          end else begin
            state_d = dec_q.ptr_last ? PROPAGATE_ERROR : WAIT_GRANT;
            if (G6LCCfg.RVH && (dec_q.rvh_adu_err || dec_q.rvh_ppn_err)) state_d = PROPAGATE_ERROR;
          end
        end
        PROPAGATE_ERROR:        state_d = LATENCY;
        PROPAGATE_ACCESS_ERROR: state_d = LATENCY;
        WAIT_RVALID:            if (data_rvalid_q) state_d = IDLE;
        default:                state_d = IDLE;
      endcase
      if (flush_i) begin
        if ((state_q inside {PTE_LOOKUP, WAIT_RVALID}) && !data_rvalid_q) state_d = WAIT_RVALID;
        else if (state_q != WAIT_GRANT)                                   state_d = LATENCY;
      end
    end

    wire dec_upd_pptr = (state_q == PTE_DECODE) && allow_access && !dec_q.invalid &&
                        (dec_q.is_leaf ? (G6LCCfg.RVH && (dec_q.g_leaf_s || dec_q.g_leaf_i))
                                       : !dec_q.ptr_last);
    for (genvar bi = 0; bi < (G6LCCfg.PLEN + 7) / 8; bi++) begin : gen_pptr_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < G6LCCfg.PLEN) ? (LO + 7) : (G6LCCfg.PLEN - 1);
      logic il_b, du_b;
      assign il_b = idle_launch;
      assign du_b = dec_upd_pptr;
      assign ptw_pptr_n[HI:LO] = il_b ? idle_pptr_sel[HI:LO]
                               : (du_b ? dec_q.pptr_out[HI:LO] : ptw_pptr_q[HI:LO]);
    end

    assign global_mapping_n = (state_q == IDLE)       ? 1'b0 :
                              ((state_q == PTE_DECODE) && dec_q.g_map) ? 1'b1 : global_mapping_q;

    always_comb begin : p_ptw_lvl_stg
      ptw_lvl_n   = ptw_lvl_q;
      ptw_stage_d = ptw_stage_q;
      gpte_d      = G6LCCfg.RVH ? gpte_q : '0;
      if (G6LCCfg.RVH) begin
        gpaddr_n    = gpaddr_q;
        gptw_pptr_n = gptw_pptr_q;
      end
      case (state_q)
        IDLE: begin
          ptw_lvl_n = '0;
          if (G6LCCfg.RVH) begin
            gpte_d   = '0;
            gpaddr_n = '0;
          end
          if (idle_launch) begin
            if (idle_2stg) begin
              ptw_stage_d = G_INTERMED_STAGE;
              gptw_pptr_n = idle_gpptr_2stg;
            end else if (idle_gonly) begin
              ptw_stage_d = G_FINAL_STAGE;
              gpaddr_n    = shared_tlb_vaddr_i[G6LCCfg.SV+HYP_EXT*2-1:0];
            end else begin
              ptw_stage_d = S_STAGE;
            end
          end
        end
        PTE_DECODE: begin
          if (!dec_q.invalid) begin
            if (dec_q.is_leaf) begin
              if (G6LCCfg.RVH) begin
                if (dec_q.g_leaf_s) begin
                  ptw_stage_d        = G_FINAL_STAGE;
                  gpte_d             = dec_q.pte;
                  ptw_lvl_n[HYP_EXT] = ptw_lvl_q[0];
                  gpaddr_n           = dec_q.gp_out;
                  ptw_lvl_n[0]       = '0;
                end
                if (dec_q.g_leaf_i) begin
                  ptw_stage_d  = S_STAGE;
                  ptw_lvl_n[0] = ptw_lvl_q[HYP_EXT];
                end
                if ((is_instr_ptw_q ? dec_q.perm_i_fault : !dec_q.dtlb_upd_ok) || dec_q.misaligned)
                  ptw_stage_d = ptw_stage_q;
                if (dec_q.rvh_ppn_err)
                  ptw_stage_d = G_FINAL_STAGE;
              end
            end else begin
              if (dec_q.ptr_last) begin
                ptw_lvl_n[0] = ptw_lvl_q[0];
                if (G6LCCfg.RVH) ptw_stage_d = ptw_stage_q;
              end else begin
                ptw_lvl_n[0] = dec_q.lvl_n0;
                if (G6LCCfg.RVH && dec_q.g_ptr_s) begin
                  ptw_stage_d        = G_INTERMED_STAGE;
                  ptw_lvl_n[HYP_EXT] = dec_q.lvl_nh;
                  gptw_pptr_n        = dec_q.gpptr_out;
                  ptw_lvl_n[0]       = '0;
                end
              end
              if (G6LCCfg.RVH && dec_q.rvh_adu_err) ptw_stage_d = ptw_stage_q;
              if (G6LCCfg.RVH && dec_q.rvh_ppn_err) ptw_stage_d = G_FINAL_STAGE;
            end
          end
          if (!allow_access && G6LCCfg.RVH) ptw_stage_d = ptw_stage_q;
        end
        default: ;
      endcase
    end
  end else begin : gen_ptw_leg_owners
    always_comb begin : p_ptw_state_leg
      state_d = state_q;
      unique case (state_q)
        IDLE:                   if (idle_launch) state_d = WAIT_GRANT;
        WAIT_GRANT:             if (req_port_i.data_gnt) state_d = (kill_req_q || flush_i) ? KILL_REQ : PTE_LOOKUP;
        KILL_REQ:               state_d = WAIT_RVALID;
        PTE_LOOKUP:             if (data_rvalid_q) state_d = g6lc_ptw_state_e'(leg_state_d);
        PROPAGATE_ERROR:        state_d = LATENCY;
        PROPAGATE_ACCESS_ERROR: state_d = LATENCY;
        WAIT_RVALID:            if (data_rvalid_q) state_d = IDLE;
        default:                state_d = IDLE;
      endcase
      if (flush_i) begin
        if ((state_q inside {PTE_LOOKUP, WAIT_RVALID}) && !data_rvalid_q) state_d = WAIT_RVALID;
        else if (state_q != WAIT_GRANT)                                   state_d = LATENCY;
      end
    end
    wire leg_lk = (state_q == PTE_LOOKUP) && data_rvalid_q;
    assign ptw_lvl_n        = (state_q == IDLE) ? '0   : (leg_lk ? leg_ptw_lvl_n        : ptw_lvl_q);
    assign global_mapping_n = (state_q == IDLE) ? 1'b0 : (leg_lk ? leg_global_mapping_n : global_mapping_q);
    assign ptw_stage_d      = ((state_q == IDLE) && idle_launch)
        ? (idle_2stg ? G_INTERMED_STAGE : (idle_gonly ? G_FINAL_STAGE : S_STAGE))
        : (leg_lk ? g6lc_ptw_stage_e'(leg_ptw_stage_d) : ptw_stage_q);
    for (genvar bi = 0; bi < (G6LCCfg.PLEN + 7) / 8; bi++) begin : gen_leg_pptr_b
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < G6LCCfg.PLEN) ? (LO + 7) : (G6LCCfg.PLEN - 1);
      logic il_b, lk_b;
      assign il_b = (state_q == IDLE) && idle_launch;
      assign lk_b = leg_lk;
      assign ptw_pptr_n[HI:LO] = il_b ? idle_pptr_sel[HI:LO] : (lk_b ? leg_ptw_pptr_n[HI:LO] : ptw_pptr_q[HI:LO]);
    end
    if (G6LCCfg.RVH) begin : gen_leg_rvh_b
      assign gpte_d = (state_q == IDLE) ? '0 : (leg_lk ? leg_gpte_d : gpte_q);
      for (genvar bi = 0; bi < (G6LCCfg.GPLEN + 7) / 8; bi++) begin : gen_gpa_b
        localparam int unsigned LO = bi * 8;
        localparam int unsigned HI = ((LO + 7) < G6LCCfg.GPLEN) ? (LO + 7) : (G6LCCfg.GPLEN - 1);
        logic id_b, ig_b, lk_b;
        assign id_b = (state_q == IDLE);
        assign ig_b = (state_q == IDLE) && idle_launch && idle_gonly;
        assign lk_b = leg_lk;
        wire [G6LCCfg.GPLEN-1:0] v_gpa = shared_tlb_vaddr_i[G6LCCfg.SV+HYP_EXT*2-1:0];
        assign gpaddr_n[HI:LO] = ig_b ? v_gpa[HI:LO] : (id_b ? '0 : (lk_b ? leg_gpaddr_n[HI:LO] : gpaddr_q[HI:LO]));
      end
      for (genvar bi = 0; bi < (G6LCCfg.PLEN + 7) / 8; bi++) begin : gen_gpptr_b
        localparam int unsigned LO = bi * 8;
        localparam int unsigned HI = ((LO + 7) < G6LCCfg.PLEN) ? (LO + 7) : (G6LCCfg.PLEN - 1);
        logic i2_b, lk_b;
        assign i2_b = (state_q == IDLE) && idle_launch && idle_2stg;
        assign lk_b = leg_lk;
        assign gptw_pptr_n[HI:LO] = i2_b ? idle_gpptr_2stg[HI:LO] : (lk_b ? leg_gptw_pptr_n[HI:LO] : gptw_pptr_q[HI:LO]);
      end
    end else begin : gen_leg_norvh_b
      assign gpte_d = '0;
    end
  end

  // Leaf-PTE TLB classification, split from the walker above so
  // shared_tlb_update_valid/is_napot_64k no longer share the process that
  // consumes shared_tlb_hit_i in IDLE. The predicates are the same ones the
  // in-FSM assignments used: the legacy arm merges leg_* at
  // (PTE_LOOKUP && data_rvalid_q); the PDEC arm replays the PTE_DECODE
  // verdict on the registered dec_q bundle, including the misaligned-page
  // and PMP allow_access clears. Values are identical cycle-for-cycle.
  always_comb begin : ptw_leaf_update
    shared_tlb_update_valid = 1'b0;
    is_napot_64k            = 1'b0;
    if (!PDEC) begin
      if (state_q == PTE_LOOKUP && data_rvalid_q) begin
        shared_tlb_update_valid = leg_tlb_update_valid;
        is_napot_64k            = leg_is_napot_64k;
      end
    end else begin
      if (state_q == PTE_DECODE) begin
        if (!dec_q.invalid && dec_q.is_leaf) begin
          if (G6LCCfg.SvnapotEn && dec_q.napot_n)
            is_napot_64k = dec_q.napot64k;
          if (is_instr_ptw_q) begin
            if (!dec_q.perm_i_fault && dec_q.itlb_upd_ok)
              shared_tlb_update_valid = 1'b1;
          end else begin
            if (dec_q.dtlb_upd_ok) shared_tlb_update_valid = 1'b1;
          end
          if (dec_q.misaligned) shared_tlb_update_valid = 1'b0;
`ifndef G6LC_MUT_PTW_NAPOT_POISON
          if (G6LCCfg.SvnapotEn && dec_q.napot_fault) shared_tlb_update_valid = 1'b0;
`endif
        end
        if (!allow_access) shared_tlb_update_valid = 1'b0;
      end
    end
`ifndef G6LC_MUT_PTW_FLUSH_FILL
    if (flush_i) shared_tlb_update_valid = 1'b0;
`endif
  end

  // Big Endian Capability Additions
  // req_port_i.data_rdata is the data coming into the Page Table Walker from Data Memory. If mbe=1 meaning the processor is in Big Endian data mode, then we need to reverse the byte order to correctly view this data.
  // Otherwise, this page table walker would not be able to understand a page table stored in Big Endian byte order.
  logic [G6LCCfg.XLEN-1:0] endian_data;
  logic [G6LCCfg.XLEN-1:0] byteSwapped_data;
  assign byteSwapped_data = {<<8{req_port_i.data_rdata}};
  assign endian_data = mbe_i ? byteSwapped_data : req_port_i.data_rdata;

  //pragma translate_off
  // r43-T T2 equivalence: in PTE_DECODE every registered predicate must
  // equal the same predicate recomputed from the captured PTE at the
  // verdict cycle (plus the verdict-cycle walk context). A capture-edge
  // mistake shows as a dec_q bit diverging from its recompute.
  if (PDEC) begin : gen_pdec_eq
    logic        ref_invalid, ref_leaf, ref_napot_fault, ref_perm_i;
    logic        ref_itlb, ref_perm_d, ref_dtlb, ref_mis, ref_plast;
    always_comb begin
      ref_leaf = dec_q.pte.r || dec_q.pte.x;
      ref_invalid = !dec_q.pte.v || (!dec_q.pte.r && dec_q.pte.w) ||
          (|dec_q.pte.reserved && G6LCCfg.IS_XLEN64) ||
          (!G6LCCfg.SvpbmtEn && |dec_q.pte.pbmt && G6LCCfg.IS_XLEN64) ||
          (G6LCCfg.SvpbmtEn && (dec_q.pte.pbmt == 2'b11) && G6LCCfg.IS_XLEN64) ||
`ifndef G6LC_MUT_PTW_PBMT_NONLEAF
          (G6LCCfg.SvpbmtEn && !(dec_q.pte.r || dec_q.pte.x) && |dec_q.pte.pbmt && G6LCCfg.IS_XLEN64) ||
`endif
          (!G6LCCfg.SvnapotEn && dec_q.pte.n) ||
          (G6LCCfg.SvnapotEn && !(dec_q.pte.r || dec_q.pte.x) && dec_q.pte.n);
      ref_napot_fault = G6LCCfg.SvnapotEn && dec_q.pte.n && ref_leaf &&
          !((dec_q.pte.ppn[3:0] == 4'b1000) && (ptw_lvl_q[0] == 2));
      ref_perm_i = (!dec_q.pte.x && (!G6LCCfg.RVH || ptw_stage_q != G_INTERMED_STAGE)) ||
                   !dec_q.pte.a ||
                   (G6LCCfg.RVH && ptw_stage_q == G_INTERMED_STAGE && !dec_q.pte.r);
      ref_itlb = !ref_perm_i &&
          ((G6LCCfg.RVH && ((ptw_stage_q == G_FINAL_STAGE) ||
                            !enable_g_translation_i)) || !G6LCCfg.RVH);
      ref_perm_d = dec_q.pte.a &&
          ((dec_q.pte.r && !hlvx_inst_q) ||
           (dec_q.pte.x && (mxr_i || hlvx_inst_q ||
                            (ptw_stage_q == S_STAGE && vmxr_i && ld_st_v_i &&
                             G6LCCfg.RVH)))) &&
          (!is_store_q || (dec_q.pte.w && dec_q.pte.d) ||
           (ptw_stage_q == G_INTERMED_STAGE && G6LCCfg.RVH));
      ref_dtlb = ref_perm_d &&
          ((G6LCCfg.RVH && ((ptw_stage_q == G_FINAL_STAGE) ||
                            !en_ld_st_g_translation_i)) || !G6LCCfg.RVH);
      ref_mis   = |misaligned_page;
      ref_plast = (ptw_lvl_q[0] == G6LCCfg.PtLevels - 1);
    end
    int unsigned t3_ptwdec_n = 0;
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        if (state_q == PTE_DECODE) begin
          t3_ptwdec_n <= t3_ptwdec_n + 1;
          g6lc_t3_ptwdec_eq: assert (
              dec_q.invalid === ref_invalid &&
              dec_q.is_leaf === ref_leaf &&
              dec_q.napot_fault === ref_napot_fault &&
              dec_q.perm_i_fault === ref_perm_i &&
              dec_q.itlb_upd_ok === ref_itlb &&
              dec_q.perm_d_ok === ref_perm_d &&
              dec_q.dtlb_upd_ok === ref_dtlb &&
              dec_q.misaligned === ref_mis &&
              dec_q.ptr_last === ref_plast)
            else $error("g6lc_ptw: equiv ptwdec dec=(inv=%b leaf=%b nap=%b pi=%b it=%b pd=%b dt=%b mis=%b pl=%b) ref=(%b %b %b %b %b %b %b %b %b)",
                        dec_q.invalid, dec_q.is_leaf, dec_q.napot_fault,
                        dec_q.perm_i_fault, dec_q.itlb_upd_ok, dec_q.perm_d_ok,
                        dec_q.dtlb_upd_ok, dec_q.misaligned, dec_q.ptr_last,
                        ref_invalid, ref_leaf, ref_napot_fault, ref_perm_i,
                        ref_itlb, ref_perm_d, ref_dtlb, ref_mis, ref_plast);
        end
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] g6lc_ptw ptwdec: checked=%0d", t3_ptwdec_n);
    end
  end
  //pragma translate_on

  //pragma translate_off
  // T6b-4 debug: dump the walk context whenever a PTE lookup propagates an
  // error — identifies wrong-base/wrong-index/stale-response corruption.
  always_ff @(posedge clk_i) begin
    if (rst_ni && state_q != PROPAGATE_ERROR && state_d == PROPAGATE_ERROR) begin
      $display("[ptw-err] t=%0t vaddr=%h lvl=%0d pptr=%h pte=%h (v=%b r=%b w=%b x=%b a=%b d=%b g=%b u=%b) instr=%b hart=%0d req_hart=%0d satp_ppn=%h state=%0d rdata=%h at=%m",
               $time, vaddr_q, ptw_lvl_q[0], ptw_pptr_q, pte,
               pte.v, pte.r, pte.w, pte.x, pte.a, pte.d, pte.g, pte.u,
               is_instr_ptw_q, tlb_update_hart_q, req_hart_i, satp_ppn_i,
               state_q, endian_data);
    end
  end
  //pragma translate_on

  //pragma translate_off
  // +ptw_rd_trace: dump EVERY page-table read's returned PTE (all levels) so a
  // multi-level walk shows which level first returns corrupt data. Simulation
  // only; gated by plusarg, zero cost when off.
  logic ptw_rd_trace_on;
  initial ptw_rd_trace_on = $test$plusargs("ptw_rd_trace");
  always_ff @(posedge clk_i) begin
    if (rst_ni && ptw_rd_trace_on && req_port_i.data_rvalid) begin
      $display("[ptw-rd] t=%0t lvl=%0d pptr=%h pte=%h raw=%h vaddr=%h hart=%0d st=%0d",
               $time, ptw_lvl_q[0], ptw_pptr_q, endian_data,
               req_port_i.data_rdata, vaddr_q, req_hart_i, state_q);
    end
  end
  //pragma translate_on

  // sequential process
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      state_q           <= IDLE;
      is_instr_ptw_q    <= 1'b0;
      is_store_q        <= 1'b0;
      hlvx_inst_q       <= 1'b0;
      ptw_lvl_q         <= '0;
      tag_valid_q       <= 1'b0;
      kill_req_q        <= 1'b0;
      tlb_update_asid_q <= '0;
      tlb_update_hart_q <= '0;
      vaddr_q           <= '0;
      ptw_pptr_q        <= '0;
      global_mapping_q  <= 1'b0;
      data_rdata_q      <= '0;
      data_rvalid_q     <= 1'b0;
      pte_q             <= '0;
      if (G6LCCfg.RVH) begin
        gpaddr_q          <= '0;
        gptw_pptr_q       <= '0;
        ptw_stage_q       <= S_STAGE;
        gpte_q            <= '0;
        tlb_update_vmid_q <= '0;
      end
    end else begin
      state_q           <= state_d;
      ptw_pptr_q        <= ptw_pptr_n;
      is_instr_ptw_q    <= is_instr_ptw_n;
      is_store_q        <= is_store_n;
      hlvx_inst_q       <= hlvx_inst_n;
      ptw_lvl_q         <= ptw_lvl_n;
      tag_valid_q       <= tag_valid_n;
      kill_req_q        <= kill_req_n;
      tlb_update_asid_q <= tlb_update_asid_n;
      tlb_update_hart_q <= tlb_update_hart_n;
      vaddr_q           <= vaddr_n;
      global_mapping_q  <= global_mapping_n;
      //data_rdata_q      <= req_port_i.data_rdata;
      data_rdata_q      <= endian_data;
      data_rvalid_q     <= req_port_i.data_rvalid;
      if (PDEC) begin
        if (req_port_i.data_rvalid && (state_q == PTE_LOOKUP)) pte_q <= endian_data;
      end

      if (G6LCCfg.RVH) begin
        gpaddr_q          <= gpaddr_n;
        gptw_pptr_q       <= gptw_pptr_n;
        ptw_stage_q       <= ptw_stage_d;
        gpte_q            <= gpte_d;
        tlb_update_vmid_q <= tlb_update_vmid_n;
      end
    end
  end

  if (PDEC) begin : gen_dec_q_split
    localparam int unsigned DEC_BITS_P = $bits(dec_q);
    wire [DEC_BITS_P-1:0] dec_d_bits = dec_d;
    logic [DEC_BITS_P-1:0] dec_q_bits;
    for (genvar bg = 0; bg < (DEC_BITS_P + 15) / 16; bg++) begin : gen_dq_grp
      localparam int unsigned LO = bg * 16;
      localparam int unsigned HI = ((LO + 15) < DEC_BITS_P) ? (LO + 15) : (DEC_BITS_P - 1);
      logic cap_g;
      assign cap_g = (state_q == PTE_LOOKUP) && data_rvalid_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_dq_ff
        if (!rst_ni)      dec_q_bits[HI:LO] <= '0;
        else if (flush_i) dec_q_bits[HI:LO] <= '0;
        else if (cap_g)   dec_q_bits[HI:LO] <= dec_d_bits[HI:LO];
      end
    end
    assign dec_q = dec_q_bits;
  end else begin : gen_no_dec_q
    assign dec_q = '0;
  end

endmodule
/* verilator lint_on WIDTH */
