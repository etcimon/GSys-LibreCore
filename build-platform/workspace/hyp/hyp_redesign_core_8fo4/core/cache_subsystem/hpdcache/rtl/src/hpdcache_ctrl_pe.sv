// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
/*
 *  Copyright 2023,2024 Commissariat a l'Energie Atomique et aux Energies Alternatives (CEA)
 *  Copyright 2025 Univ. Grenoble Alpes, Inria, TIMA Laboratory
 *
 *  SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 */
/*
 *  Authors       : Cesar Fuguet
 *  Creation Date : April, 2021
 *  Description   : HPDcache Control Protocol Engine
 *  History       :
 */
// Modified by: Etienne Cimon - decompose PE into flat parallel wire cones (<20 FO4).
module hpdcache_ctrl_pe
    // Package imports
    // {{{
import hpdcache_pkg::*;
    // }}}
    // Parameters
    // {{{
#(
    parameter hpdcache_cfg_t HPDcacheCfg = '0
)
    // }}}
    // Ports
    // {{{
(
    //   Requests
    //   {{{
    input  logic                   core_req_valid_i,
    output logic                   core_req_ready_o,

    input  logic                   scrub_req_valid_i,
    output logic                   scrub_req_ready_o,

    input  logic                   rtab_req_valid_i,
    output logic                   rtab_req_ready_o,

    input  logic                   refill_req_valid_i,
    output logic                   refill_req_ready_o,
    //   }}}

    //   Pipeline stage 0
    //   {{{
    input  logic                   st0_req_is_error_i,
    input  logic                   st0_req_is_uncacheable_i,
    input  logic                   st0_req_need_rsp_i,
    input  logic                   st0_req_is_load_i,
    input  logic                   st0_req_is_scrub_i,
    input  logic                   st0_req_is_store_i,
    input  logic                   st0_req_is_amo_i,
    input  logic                   st0_req_is_cmo_fence_i,
    input  logic                   st0_req_is_cmo_inval_i,
    input  logic                   st0_req_is_cmo_prefetch_i,
    input  logic                   st0_req_is_partial_i,
    output logic                   st0_req_mshr_check_o,
    output logic                   st0_req_cachedir_read_o,
    //   }}}

    //   Pipeline stage 1
    //   {{{
    input  logic                   st1_req_valid_i,
    input  logic                   st1_req_abort_i,
    input  logic                   st1_req_rtab_i,
    input  logic                   st1_req_is_error_i,
    input  logic                   st1_req_is_uncacheable_i,
    input  logic                   st1_req_need_rsp_i,
    input  logic                   st1_req_is_load_i,
    input  logic                   st1_req_is_store_i,
    input  logic                   st1_req_is_amo_i,
    input  logic                   st1_req_is_cmo_inval_i,
    input  logic                   st1_req_is_cmo_flush_i,
    input  logic                   st1_req_is_cmo_fence_i,
    input  logic                   st1_req_is_cmo_prefetch_i,
    input  logic                   st1_req_is_partial_i,
    input  logic                   st1_req_wr_wt_i,
    input  logic                   st1_req_wr_wb_i,
    input  logic                   st1_req_wr_auto_i,
    input  logic                   st1_dir_hit_wback_i,
    input  logic                   st1_dir_hit_dirty_i,
    input  logic                   st1_dir_hit_fetch_i,
    input  logic                   st1_dir_victim_unavailable_i,
    input  logic                   st1_dir_victim_valid_i,
    input  logic                   st1_dir_victim_wback_i,
    input  logic                   st1_dir_victim_dirty_i,
    input  logic                   st1_dir_err_cor_i,
    input  logic                   st1_dir_err_unc_i,
    input  logic                   st1_dat_err_cor_i,
    input  logic                   st1_dat_err_unc_i,
    input  logic                   st1_dat_err_unc_dirty_i,
    output logic                   st1_err_o,
    input  logic                   err_busy_i,
    input  logic                   err_wait_i,
    output logic                   st1_req_valid_o,
    output logic                   st1_rsp_valid_o,
    output logic                   st1_rsp_error_o,
    output logic                   st1_rsp_aborted_o,
    output logic                   st1_req_cachedir_sel_victim_o,
    output logic                   st1_req_cachedir_updt_sel_victim_o,
    output logic                   st1_req_cachedata_write_o,
    output logic                   st1_req_cachedata_write_enable_o,
    output logic                   st1_req_cachedata_write_merge_o,
    input  logic                   st1_mshr_alloc_ready_i,
    input  logic                   st1_mshr_hit_i,
    input  logic                   st1_mshr_full_i,
    input  logic                   st1_mshr_cbuf_full_i,
    input  logic                   st1_no_pend_trans_i,
    //   }}}

    //   Pipeline stage 2
    //   {{{
    input  logic                   st2_mshr_alloc_i,
    input  logic                   st2_mshr_alloc_is_prefetch_i,
    input  logic                   st2_mshr_alloc_wback_i,
    input  logic                   st2_mshr_alloc_dirty_i,
    output logic                   st2_mshr_alloc_o,
    output logic                   st2_mshr_alloc_cs_o,
    output logic                   st2_mshr_alloc_need_rsp_o,
    output logic                   st2_mshr_alloc_wback_o,
    output logic                   st2_mshr_alloc_dirty_o,

    input  logic                   st2_dir_updt_i,
    input  logic                   st2_dir_updt_valid_i,
    input  logic                   st2_dir_updt_wback_i,
    input  logic                   st2_dir_updt_dirty_i,
    input  logic                   st2_dir_updt_fetch_i,
    output logic                   st2_dir_updt_o,
    output logic                   st2_dir_updt_valid_o,
    output logic                   st2_dir_updt_wback_o,
    output logic                   st2_dir_updt_dirty_o,
    output logic                   st2_dir_updt_fetch_o,
    //   }}}

    //   Cache data
    //   {{{
    output logic                   req_cachedata_read_o,
    input  logic                   rd_wr_conflict_i,
    //   }}}

    //   Replay
    //   {{{
    input  logic                   rtab_full_i,
    input  logic                   rtab_fence_i,
    output logic                   rtab_check_o,
    input  logic                   rtab_check_hit_i,
    output logic                   st1_rtab_alloc_o,
    output logic                   st1_rtab_alloc_and_link_o,
    output logic                   st1_rtab_commit_o,
    output logic                   st1_rtab_rback_o,
    output logic                   st1_rtab_mshr_hit_o,
    output logic                   st1_rtab_mshr_full_o,
    output logic                   st1_rtab_mshr_ready_o,
    output logic                   st1_rtab_write_miss_o,
    output logic                   st1_rtab_wbuf_hit_o,
    output logic                   st1_rtab_wbuf_not_ready_o,
    output logic                   st1_rtab_dir_unavailable_o,
    output logic                   st1_rtab_dir_fetch_o,
    output logic                   st1_rtab_flush_hit_o,
    output logic                   st1_rtab_flush_not_ready_o,
    output logic                   st1_rtab_pend_trans_o,
    //   }}}

    //   Cache directory
    //   {{{
    input  logic                   cachedir_hit_i,
    input  logic                   cachedir_init_ready_i,
    //   }}}

    //   Refill interface
    //   {{{
    input  logic                   refill_busy_i,
    input  logic                   refill_core_rsp_valid_i,
    //   }}}

    //   Write buffer
    //   {{{
    input  logic                   wbuf_write_ready_i,
    input  logic                   wbuf_read_hit_i,
    output logic                   wbuf_write_valid_o,
    output logic                   wbuf_write_uncacheable_o,
    output logic                   wbuf_read_flush_hit_o,
    //   }}}

    //   Flush controller
    input  logic                   flush_busy_i,
    input  logic                   st1_flush_check_hit_i,
    input  logic                   st1_flush_alloc_ready_i,
    input  logic                   st2_flush_alloc_i,
    output logic                   st2_flush_alloc_o,

    //   Uncacheable request handler
    //   {{{
    input  logic                   uc_busy_i,
    output logic                   uc_req_valid_o,
    output logic                   uc_core_rsp_ready_o,
    //   }}}

    //   Cache Management Operation (CMO)
    //   {{{
    input  logic                   cmo_busy_i,
    input  logic                   cmo_wait_i,
    output logic                   cmo_req_valid_o,
    output logic                   cmo_core_rsp_ready_o,
    //   }}}

    //   Configuration
    //   {{{
    input  logic                   cfg_prefetch_updt_plru_i,
    input  logic                   cfg_default_wb_i,
    //   }}}

    //   Performance events
    //   {{{
    output logic                   evt_cache_write_miss_o,
    output logic                   evt_cache_read_miss_o,
    output logic                   evt_cache_dir_unc_err_o,
    output logic                   evt_cache_dir_cor_err_o,
    output logic                   evt_cache_dat_unc_err_o,
    output logic                   evt_cache_dat_cor_err_o,
    output logic                   evt_uncached_req_o,
    output logic                   evt_cmo_req_o,
    output logic                   evt_write_req_o,
    output logic                   evt_read_req_o,
    output logic                   evt_prefetch_req_o,
    output logic                   evt_req_on_hold_o,
    output logic                   evt_rtab_rollback_o,
    output logic                   evt_stall_refill_o,
    output logic                   evt_stall_o
    //   }}}
);
    // }}}

    //  Definition of internal signals
    //  {{{
    logic  st1_fence;
    logic  st1_rtab_alloc, st1_rtab_alloc_and_link;
    logic  st0_req_cachedata_read, st1_req_cachedata_read;
    //  }}}

    //  Global control signals
    //  {{{

    //      Determine if the new request is a "fence". Here, fence instructions are considered those
    //      that need to be executed in program order (irrespectively of addresses). This means that
    //      all memory operations arrived before the "fence" instruction need to be finished, and
    //      only then the "fence" instruction is executed. In the same manner, all instructions
    //      following the "fence" need to wait the completion of this last before being executed.
    assign st1_fence = st1_req_is_amo_i         |
                       st1_req_is_uncacheable_i |
                       st1_req_is_cmo_fence_i   |
                       st1_req_is_cmo_inval_i   |
                       st1_req_is_cmo_flush_i;

    //      When allocating an entry in the RTAB for fence-like operations, make sure that it cannot
    //      be replayed until all pending operations are completed
    assign st1_rtab_pend_trans_o = st1_fence;

    //      Trigger an event signal when a new request cannot consumed
    assign evt_stall_o = core_req_valid_i & ~core_req_ready_o;
    //  }}}

    //  Arbitration of responses to the core
    //  {{{
    assign uc_core_rsp_ready_o  = ~refill_core_rsp_valid_i;
    assign cmo_core_rsp_ready_o = ~refill_core_rsp_valid_i;
    //  }}}

    //  Replay logic
    //  {{{
    //      Replay table allocation
    assign st1_rtab_alloc_o          = st1_rtab_alloc          & ~st1_req_rtab_i,
           st1_rtab_alloc_and_link_o = st1_rtab_alloc_and_link,
           st1_rtab_rback_o          = st1_rtab_alloc          &  st1_req_rtab_i;

    //      Performance event
    assign evt_req_on_hold_o   = st1_rtab_alloc | st1_rtab_alloc_and_link,
           evt_rtab_rollback_o = st1_rtab_rback_o;
    //  }}}

    //  Cachedata read enable
    //  {{{
    assign req_cachedata_read_o = st0_req_cachedata_read | st1_req_cachedata_read;
    //  }}}


    //  Data-cache control lines (flat wire-cone decomposition — zero struct/blocking chains)
    //  {{{
    wire pipe_norm = cachedir_init_ready_i & ~refill_busy_i & ~flush_busy_i;
    wire st1_v     = pipe_norm & st1_req_valid_i;

    wire st1_abort_raw = st1_req_abort_i & ~st1_req_rtab_i;
    wire rtab_chk_raw  = ~st1_req_rtab_i & ~st1_fence;
    wire st1_link_raw  = rtab_chk_raw & rtab_check_hit_i;
    wire st1_cmo_raw   = st1_req_is_cmo_inval_i | st1_req_is_cmo_flush_i | st1_req_is_cmo_fence_i;

    wire st1_no_early  = st1_v & ~st1_abort_raw & ~st1_req_is_error_i & ~st1_link_raw;
    wire st1_do_abort  = st1_v & st1_abort_raw;
    wire st1_do_err_in = st1_v & ~st1_abort_raw & st1_req_is_error_i;
    wire st1_do_link   = st1_v & ~st1_abort_raw & ~st1_req_is_error_i & st1_link_raw;
    wire st1_do_cmo    = st1_no_early & st1_cmo_raw;
    wire st1_do_uc     = st1_no_early & ~st1_cmo_raw & st1_req_is_uncacheable_i;
    wire st1_do_cach   = st1_no_early & ~st1_cmo_raw & ~st1_req_is_uncacheable_i;

    wire ecc_unc_raw   = HPDcacheCfg.u.eccEn ? (st1_dir_err_unc_i | st1_dat_err_unc_dirty_i) : 1'b0;
    wire ecc_cor_raw   = HPDcacheCfg.u.eccEn ? (~ecc_unc_raw & (st1_dir_err_cor_i | st1_dat_err_cor_i | st1_dat_err_unc_i)) : 1'b0;
    wire st1_do_ecc_u  = st1_do_cach & ecc_unc_raw;
    wire st1_do_ecc_c  = st1_do_cach & ecc_cor_raw;
    wire st1_cach_ok   = st1_do_cach & ~(ecc_unc_raw | ecc_cor_raw);

    wire st1_do_amo    = st1_cach_ok & st1_req_is_amo_i;
    wire st1_do_ld     = st1_cach_ok & (st1_req_is_load_i | st1_req_is_cmo_prefetch_i);
    wire st1_do_st     = st1_cach_ok & st1_req_is_store_i;

    wire st0_is_pstore = st0_req_is_store_i & st0_req_is_partial_i;
    wire st0_is_pamo   = st0_req_is_amo_i   & st0_req_is_partial_i;

    // Uncacheable Stage-1 predicates (flat wires)
    wire uc_pend_hold      = ~st1_no_pend_trans_i & ~st1_req_rtab_i;
    wire uc_go             = ~uc_pend_hold;
    wire uc_miss           = uc_go & ~cachedir_hit_i;
    wire uc_hit_dirty      = uc_go &  cachedir_hit_i &  st1_dir_hit_dirty_i;
    wire uc_hit_fetch      = uc_go &  cachedir_hit_i & ~st1_dir_hit_dirty_i &  st1_dir_hit_fetch_i;
    wire uc_hit_clean      = uc_go &  cachedir_hit_i & ~st1_dir_hit_dirty_i & ~st1_dir_hit_fetch_i;
    wire uc_issue          = uc_miss | uc_hit_clean;
    wire uc_rtab_alloc     = uc_pend_hold | uc_hit_dirty | uc_hit_fetch;
    wire uc_flush_not_rdy  = uc_hit_dirty & ~st1_flush_alloc_ready_i;
    wire uc_do_flush_inval = uc_hit_dirty &  st1_flush_alloc_ready_i;
    wire uc_dir_set        = uc_do_flush_inval | uc_hit_clean;

    // Cacheable AMO Stage-1 predicates (flat wires)
    wire amo_pend_hold = ~st1_no_pend_trans_i & ~st1_req_rtab_i;
    wire amo_go        = ~amo_pend_hold;
    wire amo_hit       = amo_go & cachedir_hit_i;
    wire amo_issue     = amo_go & (~cachedir_hit_i | ~st1_dir_hit_dirty_i);
    wire amo_rtab_alloc = amo_pend_hold | (amo_hit & st1_dir_hit_dirty_i);

    // Cacheable Load Stage-1 predicates (flat balanced priority wires)
    wire ld_miss           = ~cachedir_hit_i;
    wire ld_h0_mshr_hit    = ld_miss & st1_mshr_hit_i;
    wire ld_h1_mshr_full   = ld_miss & ~st1_mshr_hit_i & st1_mshr_full_i;
    wire ld_no_mshr_blk    = ld_miss & ~st1_mshr_hit_i & ~st1_mshr_full_i;
    wire ld_h2_vic_unavail = ld_no_mshr_blk & st1_dir_victim_unavailable_i;
    wire ld_h3_wbuf_hit    = ld_no_mshr_blk & ~st1_dir_victim_unavailable_i & wbuf_read_hit_i;
    wire ld_no_vic_wbuf    = ld_no_mshr_blk & ~st1_dir_victim_unavailable_i & ~wbuf_read_hit_i;
    wire ld_h4_mshr_nrdy   = ld_no_vic_wbuf & ~st1_mshr_alloc_ready_i;
    wire ld_h5_fl_hit      = ld_no_vic_wbuf &  st1_mshr_alloc_ready_i & st1_flush_check_hit_i;
    wire ld_h6_fl_nrdy     = ld_no_vic_wbuf &  st1_mshr_alloc_ready_i & ~st1_flush_check_hit_i &
                             st1_dir_victim_dirty_i & ~st1_flush_alloc_ready_i;
    wire ld_miss_go        = ld_no_vic_wbuf &  st1_mshr_alloc_ready_i & ~st1_flush_check_hit_i &
                             (~st1_dir_victim_dirty_i | st1_flush_alloc_ready_i);
    wire ld_miss_hold      = ld_miss & ~ld_miss_go;

    wire ld_hit_fl_nrdy    = cachedir_hit_i & st1_req_wr_wt_i & st1_dir_hit_wback_i &
                             st1_dir_hit_dirty_i & ~st1_flush_alloc_ready_i;
    wire ld_hit_go         = cachedir_hit_i & ~ld_hit_fl_nrdy;
    wire ld_hit_to_wt      = ld_hit_go & ~st1_dir_hit_fetch_i & st1_req_wr_wt_i &  st1_dir_hit_wback_i;
    wire ld_hit_to_wb      = ld_hit_go & ~st1_dir_hit_fetch_i & st1_req_wr_wb_i & ~st1_dir_hit_wback_i;
    wire ld_nop            = ld_miss | ld_hit_fl_nrdy | (st1_req_rtab_i & ~rtab_req_valid_i) |
                             ld_hit_to_wt | ld_hit_to_wb;
    wire ld_rtab_alloc     = ld_miss_hold | ld_hit_fl_nrdy;
    wire ld_rtab_commit    = st1_req_rtab_i & (ld_miss_go | ld_hit_go);
    wire ld_fl_set         = ld_miss_go | ld_hit_to_wt;
    wire ld_fl_val         = (ld_miss_go & st1_dir_victim_dirty_i) | (ld_hit_to_wt & st1_dir_hit_dirty_i);
    wire ld_dir_set        = ld_miss_go | ld_hit_to_wt | ld_hit_to_wb;
    wire ld_dir_valid      = ld_miss_go ? st1_dir_victim_valid_i : 1'b1;
    wire ld_dir_wback      = ld_miss_go ? st1_dir_victim_wback_i : ld_hit_to_wb;
    wire ld_dir_fetch      = ld_miss_go;

    // Cacheable Store Stage-1 predicates (flat balanced priority wires)
    wire st_ecc_rdwr = HPDcacheCfg.u.eccEn
        ? (st0_is_pstore | st0_is_pamo | (HPDcacheCfg.u.eccScrubberEn ? st0_req_is_scrub_i : 1'b0))
        : 1'b0;
    wire st_base_nop = (st1_req_rtab_i & ~rtab_req_valid_i) |
                       (HPDcacheCfg.u.lowLatency ? (rd_wr_conflict_i & (st0_req_is_load_i | st_ecc_rdwr)) : 1'b0);

    wire st_h_mshr   = st1_mshr_hit_i;
    wire st_h_flchk  = ~st1_mshr_hit_i & st1_flush_check_hit_i;
    wire st_no_line_blk = ~st1_mshr_hit_i & ~st1_flush_check_hit_i;

    wire st_miss     = st_no_line_blk & ~cachedir_hit_i;
    wire st_miss_wb_pol = st1_req_wr_wb_i | (st1_req_wr_auto_i & cfg_default_wb_i);
    wire st_miss_wb  = st_miss &  st_miss_wb_pol;
    wire st_miss_wt  = st_miss & ~st_miss_wb_pol;

    wire st_mwb_h0_nrdy = st_miss_wb & ~st1_mshr_alloc_ready_i;
    wire st_mwb_h1_full = st_miss_wb &  st1_mshr_alloc_ready_i & st1_mshr_full_i;
    wire st_mwb_ok01    = st_miss_wb &  st1_mshr_alloc_ready_i & ~st1_mshr_full_i;
    wire st_mwb_h2_wbuf = st_mwb_ok01 & wbuf_read_hit_i;
    wire st_mwb_h3_vic  = st_mwb_ok01 & ~wbuf_read_hit_i & st1_dir_victim_unavailable_i;
    wire st_mwb_ok23    = st_mwb_ok01 & ~wbuf_read_hit_i & ~st1_dir_victim_unavailable_i;
    wire st_mwb_h4_flnr = st_mwb_ok23 &  st1_dir_victim_dirty_i & ~st1_flush_alloc_ready_i;
    wire st_mwb_go      = st_mwb_ok23 & (~st1_dir_victim_dirty_i | st1_flush_alloc_ready_i);
    wire st_mwb_hold    = st_miss_wb & ~st_mwb_go;

    wire st_mwt_hold    = st_miss_wt & ~wbuf_write_ready_i;
    wire st_mwt_go      = st_miss_wt &  wbuf_write_ready_i;

    wire st_hit         = st_no_line_blk & cachedir_hit_i;
    wire st_hit_fetch   = st_hit & st1_dir_hit_fetch_i;
    wire st_hit_nofetch = st_hit & ~st1_dir_hit_fetch_i;
    wire st_hit_wb_pol  = st1_req_wr_wb_i | (st1_req_wr_auto_i & st1_dir_hit_wback_i);
    wire st_hit_wb      = st_hit_nofetch &  st_hit_wb_pol;
    wire st_hit_wt      = st_hit_nofetch & ~st_hit_wb_pol;

    wire st_hwb_hold    = st_hit_wb &  wbuf_read_hit_i;
    wire st_hwb_go      = st_hit_wb & ~wbuf_read_hit_i;
    wire st_hwb_dir_set = st_hwb_go & (~st1_dir_hit_wback_i | ~st1_dir_hit_dirty_i);

    wire st_hwt_fl_nrdy = st_hit_wt &  st1_dir_hit_dirty_i & ~st1_flush_alloc_ready_i;
    wire st_hwt_fl_go   = st_hit_wt &  st1_dir_hit_dirty_i &  st1_flush_alloc_ready_i;
    wire st_hwt_clean   = st_hit_wt & ~st1_dir_hit_dirty_i;
    wire st_hwt_wb_nrdy = st_hwt_clean & ~wbuf_write_ready_i;
    wire st_hwt_go      = st_hwt_clean &  wbuf_write_ready_i;

    wire st_nop_force = st_h_mshr | st_h_flchk | st_miss_wb | st_mwt_hold |
                        st_hit_fetch | st_hwb_hold | st_hwb_dir_set |
                        st_hwt_fl_nrdy | st_hwt_fl_go | st_hwt_wb_nrdy;
    wire st_nop       = st_base_nop | st_nop_force;

    wire st_rtab_alloc = st_h_mshr | st_h_flchk | st_mwb_hold |
                         (st_mwb_go & st1_mshr_cbuf_full_i) | st_mwt_hold |
                         st_hit_fetch | st_hwb_hold |
                         st_hwt_fl_nrdy | st_hwt_fl_go | st_hwt_wb_nrdy;
    wire st_rtab_commit = st1_req_rtab_i &
                          ((st_mwb_go & ~st1_mshr_cbuf_full_i) | st_mwt_go | st_hwb_go | st_hwt_go);
    wire st_rsp_valid   = st1_req_need_rsp_i & (st_mwt_go | st_hwb_go | st_hwt_go);
    wire st_fl_set      = st_mwb_go | st_hwt_fl_go;
    wire st_fl_val      = (st_mwb_go & st1_dir_victim_dirty_i) | st_hwt_fl_go;
    wire st_dir_set     = st_mwb_go | st_hwb_dir_set | st_hwt_fl_go;
    wire st_dir_valid   = st_mwb_go ? st1_dir_victim_valid_i : 1'b1;
    wire st_dir_wback   = st_mwb_go ? st1_dir_victim_wback_i : st_hwb_dir_set;
    wire st_dir_dirty   = st_hwb_dir_set;
    wire st_dir_fetch   = st_mwb_go;

    // Combine NOP with exact sequential priority (st > ld > amo)
    wire cach_nop = st1_do_st ? st_nop : (st1_do_ld ? ld_nop : st1_do_amo);
    wire st1_nop  = st1_do_link | st1_do_cmo | st1_do_uc | st1_do_ecc_u | st1_do_ecc_c | cach_nop;
    wire st2_nop  = pipe_norm & (st2_mshr_alloc_i | st2_flush_alloc_i | st2_dir_updt_i);
    wire nop      = st1_nop | st2_nop;

    // Stage-1 & Stage-2 direct output owners
    assign wbuf_write_uncacheable_o   = 1'b0;
    assign evt_stall_refill_o         = cachedir_init_ready_i & refill_busy_i & core_req_valid_i;
    assign rtab_check_o               = st1_v & rtab_chk_raw;
    assign st1_rtab_alloc_and_link    = st1_do_link;
    assign cmo_req_valid_o            = st1_do_cmo;
    assign evt_cmo_req_o              = st1_do_cmo;
    assign st1_err_o                  = st1_do_ecc_u | st1_do_ecc_c;
    assign st1_rsp_aborted_o          = st1_do_abort;
    assign st1_rsp_error_o            = st1_req_need_rsp_i &
                                        (st1_do_err_in | (HPDcacheCfg.u.wbEn ? st1_do_ecc_u : 1'b0));
    assign st1_rsp_valid_o            = (st1_req_need_rsp_i &
                                         (st1_do_abort | st1_do_err_in |
                                          (HPDcacheCfg.u.wbEn ? st1_do_ecc_u : 1'b0) |
                                          (st1_do_ld & ld_hit_go))) |
                                        (st1_do_st & st_rsp_valid);

    assign uc_req_valid_o             = (st1_do_uc & uc_issue) | (st1_do_amo & amo_issue);
    assign evt_uncached_req_o         = (st1_do_uc & uc_issue) | (st1_do_amo & amo_issue);

    assign st1_rtab_alloc             = (st1_do_uc    & uc_rtab_alloc) |
                                        (HPDcacheCfg.u.wbEn ? 1'b0 : st1_do_ecc_u) |
                                        st1_do_ecc_c |
                                        (st1_do_amo   & amo_rtab_alloc) |
                                        (st1_do_ld    & ld_rtab_alloc) |
                                        (st1_do_st    & st_rtab_alloc);
    assign st1_rtab_commit_o          = (st1_req_rtab_i &
                                         (st1_do_err_in | (st1_do_uc & uc_issue) | (st1_do_amo & amo_issue))) |
                                        (st1_do_ld & ld_rtab_commit) |
                                        (st1_do_st & st_rtab_commit);

    assign st1_rtab_mshr_hit_o        = (st1_do_ld & ld_h0_mshr_hit)    | (st1_do_st & st_h_mshr);
    assign st1_rtab_mshr_full_o       = (st1_do_ld & ld_h1_mshr_full)   | (st1_do_st & st_mwb_h1_full);
    assign st1_rtab_mshr_ready_o      = (st1_do_ld & ld_h4_mshr_nrdy)   | (st1_do_st & st_mwb_h0_nrdy);
    assign st1_rtab_write_miss_o      =  st1_do_st & st_mwb_go & st1_mshr_cbuf_full_i;
    assign st1_rtab_wbuf_hit_o        = (st1_do_ld & ld_h3_wbuf_hit)    | (st1_do_st & (st_mwb_h2_wbuf | st_hwb_hold));
    assign st1_rtab_wbuf_not_ready_o  =  st1_do_st & (st_mwt_hold | st_hwt_wb_nrdy);
    assign st1_rtab_dir_unavailable_o = (st1_do_ld & ld_h2_vic_unavail) | (st1_do_st & st_mwb_h3_vic);
    assign st1_rtab_dir_fetch_o       = (st1_do_uc & uc_hit_fetch)      | (st1_do_st & st_hit_fetch);
    assign st1_rtab_flush_hit_o       = (st1_do_ld & ld_h5_fl_hit)      | (st1_do_st & (st_h_flchk | st_hwt_fl_go));
    assign st1_rtab_flush_not_ready_o = (st1_do_uc & uc_flush_not_rdy)  |
                                        (st1_do_ld & (ld_h6_fl_nrdy | ld_hit_fl_nrdy)) |
                                        (st1_do_st & (st_mwb_h4_flnr | st_hwt_fl_nrdy));

    assign st1_req_cachedir_sel_victim_o      = (st1_do_ld & ld_miss) | (st1_do_st & st_miss_wb);
    assign st1_req_cachedir_updt_sel_victim_o = (st1_do_st & (st_hwb_go | st_hwt_go)) |
                                                ((st1_do_ld & ld_hit_go)
                                                    ? (~st1_req_is_cmo_prefetch_i | cfg_prefetch_updt_plru_i)
                                                    : (st1_do_amo & amo_hit));
    assign st1_req_cachedata_read             =  HPDcacheCfg.u.lowLatency ? 1'b0 : (st1_do_ld & ld_hit_go);
    assign st1_req_cachedata_write_o          =  st1_do_st;
    assign st1_req_cachedata_write_enable_o   =  st1_do_st & (st_hwb_go | st_hwt_go);
    assign st1_req_cachedata_write_merge_o    =  HPDcacheCfg.u.eccEn ? (st1_do_st & st1_req_is_partial_i) : 1'b0;
    assign wbuf_write_valid_o                 =  st1_do_st & (st_miss_wt | st_hwt_clean);
    assign wbuf_read_flush_hit_o              = (st1_do_ld & ld_miss) | (st1_do_st & (st_miss_wb | st_hit_wb));

    // Stage-2 outputs
    wire st1_mshr_st = st1_do_st & st_mwb_go;
    wire st1_mshr_ld = st1_do_ld & ld_miss_go;
    assign st2_mshr_alloc_cs_o       = pipe_norm & st2_mshr_alloc_i;
    assign st2_mshr_alloc_o          = !pipe_norm ? st2_mshr_alloc_i : (st1_mshr_st | st1_mshr_ld);
    assign st2_mshr_alloc_need_rsp_o = st1_mshr_st ? (~st1_mshr_cbuf_full_i & st1_req_need_rsp_i) :
                                       (st1_mshr_ld ? st1_req_need_rsp_i : 1'b0);
    assign st2_mshr_alloc_wback_o    = st1_mshr_st ? 1'b1 :
                                       (st1_mshr_ld ? ((st1_req_wr_auto_i & cfg_default_wb_i) | st1_req_wr_wb_i)
                                                    : st2_mshr_alloc_wback_i);
    assign st2_mshr_alloc_dirty_o    = st1_mshr_st ? ~st1_mshr_cbuf_full_i :
                                       (st1_mshr_ld ? 1'b0 : st2_mshr_alloc_dirty_i);

    wire st1_fl_st  = st1_do_st  & st_fl_set;
    wire st1_fl_ld  = st1_do_ld  & ld_fl_set;
    wire st1_fl_amo = st1_do_amo & amo_hit;
    wire st1_fl_uc  = st1_do_uc  & uc_do_flush_inval;
    assign st2_flush_alloc_o = !pipe_norm ? st2_flush_alloc_i :
                               (st1_fl_st  ? st_fl_val :
                                st1_fl_ld  ? ld_fl_val :
                                st1_fl_amo ? st1_dir_hit_dirty_i :
                                st1_fl_uc  ? 1'b1 : 1'b0);

    wire st1_du_st  = st1_do_st  & st_dir_set;
    wire st1_du_ld  = st1_do_ld  & ld_dir_set;
    wire st1_du_amo = st1_do_amo & amo_hit;
    wire st1_du_uc  = st1_do_uc  & uc_dir_set;
    assign st2_dir_updt_o       = !pipe_norm ? st2_dir_updt_i : (st1_du_st | st1_du_ld | st1_du_amo | st1_du_uc);
    assign st2_dir_updt_valid_o = st1_du_st  ? st_dir_valid :
                                  st1_du_ld  ? ld_dir_valid :
                                  st1_du_amo ? 1'b1 :
                                  st1_du_uc  ? 1'b0 : st2_dir_updt_valid_i;
    assign st2_dir_updt_wback_o = st1_du_st  ? st_dir_wback :
                                  st1_du_ld  ? ld_dir_wback :
                                  st1_du_amo ? st1_dir_hit_wback_i :
                                  st1_du_uc  ? 1'b0 : st2_dir_updt_wback_i;
    assign st2_dir_updt_dirty_o = st1_du_st  ? st_dir_dirty :
                                  st1_du_ld  ? 1'b0 :
                                  st1_du_amo ? 1'b0 :
                                  st1_du_uc  ? 1'b0 : st2_dir_updt_dirty_i;
    assign st2_dir_updt_fetch_o = st1_du_st  ? st_dir_fetch :
                                  st1_du_ld  ? ld_dir_fetch :
                                  st1_du_amo ? st1_dir_hit_fetch_i :
                                  st1_du_uc  ? 1'b0 : st2_dir_updt_fetch_i;

    // Performance events
    assign evt_cache_read_miss_o  = pipe_norm & st2_mshr_alloc_i & ~st2_mshr_alloc_is_prefetch_i;
    assign evt_read_req_o         = (st1_do_ld & ld_hit_go) ? ~st1_req_is_cmo_prefetch_i :
                                    (pipe_norm & st2_mshr_alloc_i & ~st2_mshr_alloc_is_prefetch_i);
    assign evt_prefetch_req_o     = (st1_do_ld & ld_hit_go) ?  st1_req_is_cmo_prefetch_i :
                                    (pipe_norm & st2_mshr_alloc_i &  st2_mshr_alloc_is_prefetch_i);
    assign evt_cache_write_miss_o = st1_do_st & (st_mwb_go | st_mwt_go);
    assign evt_write_req_o        = (st1_do_err_in & st1_req_is_store_i) |
                                    (st1_do_st & ((st_mwb_go & ~st1_mshr_cbuf_full_i) | st_mwt_go | st_hwb_go | st_hwt_go));
    assign evt_cache_dir_unc_err_o = HPDcacheCfg.u.wbEn ? (st1_do_ecc_u & st1_dir_err_unc_i) : 1'b0;
    assign evt_cache_dat_unc_err_o = HPDcacheCfg.u.wbEn ? (st1_do_ecc_u & st1_dat_err_unc_i) : 1'b0;
    assign evt_cache_dir_cor_err_o = (HPDcacheCfg.u.wbEn ? 1'b0 : (st1_do_ecc_u & st1_dir_err_unc_i)) |
                                     (st1_do_ecc_c & st1_dir_err_cor_i);
    assign evt_cache_dat_cor_err_o = (HPDcacheCfg.u.wbEn ? 1'b0 : (st1_do_ecc_u & st1_dat_err_unc_i)) |
                                     (st1_do_ecc_c & (st1_dat_err_cor_i | st1_dat_err_unc_i));

    // Stage-0 grants & SRAM enables
    wire st0_core_scrub_gate = pipe_norm & ~rtab_req_valid_i & ~refill_req_valid_i &
                               ~rtab_full_i & ~cmo_busy_i & ~uc_busy_i & ~err_busy_i & ~rtab_fence_i;
    wire st0_rtab_gate       = pipe_norm & rtab_req_valid_i & ~refill_req_valid_i &
                               (~cmo_busy_i | cmo_wait_i) & ~err_busy_i;

    assign core_req_ready_o   = core_req_valid_i & ~scrub_req_valid_i & st0_core_scrub_gate & ~nop;
    assign scrub_req_ready_o  = scrub_req_valid_i & st0_core_scrub_gate & ~nop;
    assign rtab_req_ready_o   = st0_rtab_gate & ~nop;
    assign refill_req_ready_o = pipe_norm & refill_req_valid_i & (~cmo_busy_i | cmo_wait_i) &
                                (~err_busy_i | err_wait_i) & ~st1_req_valid_i &
                                ~(st2_mshr_alloc_i | st2_dir_updt_i);

    assign st1_req_valid_o = !pipe_norm ? st1_req_valid_i :
                             (((core_req_valid_i & ~scrub_req_valid_i & st0_core_scrub_gate) |
                               st0_rtab_gate) & ~nop);

    wire st0_any_grant = (((core_req_valid_i | scrub_req_valid_i) & st0_core_scrub_gate) |
                          st0_rtab_gate) & ~nop & ~st0_req_is_error_i;
    wire st0_cdata_want = HPDcacheCfg.u.lowLatency & ~st0_req_is_uncacheable_i &
                          (st0_req_is_load_i |
                           (HPDcacheCfg.u.eccEn ? (st0_is_pstore | st0_is_pamo |
                                                   (HPDcacheCfg.u.eccScrubberEn ? st0_req_is_scrub_i : 1'b0))
                                                : 1'b0));
    wire st0_cdir_op    = st0_req_is_load_i | st0_req_is_cmo_prefetch_i |
                          st0_req_is_store_i | st0_req_is_amo_i;
    wire st0_scrub_op   = (HPDcacheCfg.u.eccEn && HPDcacheCfg.u.eccScrubberEn) ? st0_req_is_scrub_i : 1'b0;

    assign st0_req_cachedata_read  = st0_any_grant & st0_cdata_want;
    assign st0_req_mshr_check_o    = st0_any_grant & st0_cdir_op & ~st0_req_is_uncacheable_i;
    assign st0_req_cachedir_read_o = st0_any_grant & (st0_cdir_op | st0_scrub_op);
    //  }}}
endmodule
