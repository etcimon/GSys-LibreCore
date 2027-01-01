// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2023 Commissariat a l'Energie Atomique et aux Energies
//                Alternatives (CEA)
//
// Licensed under the Solderpad Hardware License, Version 2.1 (the “License”);
// you may not use this file except in compliance with the License.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
// You may obtain a copy of the License at https://solderpad.org/licenses/
//
// Authors: Cesar Fuguet
// Modified by: Etienne Cimon (width casts; I$ miss resp comb defaults)
// Date: February, 2023
// Description: AXI arbiter for the G6LC cache subsystem integrating standard
//              G6LC's instruction cache and the Core-V High-Performance
//              L1 Dcache (CV-HPDcache).

module g6lc_hpdcache_subsystem_axi_arbiter
//  Parameters
//  {{{
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type hpdcache_mem_id_t = logic,
    parameter type hpdcache_mem_req_t = logic,
    parameter type hpdcache_mem_req_w_t = logic,
    parameter type hpdcache_mem_resp_r_t = logic,
    parameter type hpdcache_mem_resp_w_t = logic,
    parameter type icache_req_t = logic,
    parameter type icache_rtrn_t = logic,

    parameter int unsigned AxiAddrWidth = 1,
    parameter int unsigned AxiDataWidth = 1,
    parameter int unsigned AxiIdWidth = 1,
    parameter int unsigned AxiUserWidth = 1,
    parameter type axi_ar_chan_t = logic,
    parameter type axi_aw_chan_t = logic,
    parameter type axi_w_chan_t = logic,
    parameter type axi_b_chan_t = logic,
    parameter type axi_r_chan_t = logic,
    parameter type axi_req_t = logic,
    parameter type axi_rsp_t = logic
)
//  }}}

//  Ports
//  {{{
(
    input logic clk_i,
    input logic rst_ni,

    //  Interfaces from/to I$
    //  {{{
    input  logic             icache_miss_valid_i,
    output logic             icache_miss_ready_o,
    input  icache_req_t      icache_miss_i,
    input  hpdcache_mem_id_t icache_miss_id_i,

    output logic         icache_miss_resp_valid_o,
    output icache_rtrn_t icache_miss_resp_o,
    //  }}}

    //  Interfaces from/to D$
    //  {{{
    //      Read interface
    output logic              dcache_read_ready_o,
    input  logic              dcache_read_valid_i,
    input  hpdcache_mem_req_t dcache_read_i,

    input  logic                 dcache_read_resp_ready_i,
    output logic                 dcache_read_resp_valid_o,
    output hpdcache_mem_resp_r_t dcache_read_resp_o,

    //      Write interface
    output logic              dcache_write_ready_o,
    input  logic              dcache_write_valid_i,
    input  hpdcache_mem_req_t dcache_write_i,

    output logic                dcache_write_data_ready_o,
    input  logic                dcache_write_data_valid_i,
    input  hpdcache_mem_req_w_t dcache_write_data_i,

    input  logic                 dcache_write_resp_ready_i,
    output logic                 dcache_write_resp_valid_o,
    output hpdcache_mem_resp_w_t dcache_write_resp_o,
    //  }}}

    //  AXI port to upstream memory/peripherals
    //  {{{
    output axi_req_t axi_req_o,
    input  axi_rsp_t axi_resp_i
    //  }}}
);
  //  }}}

  //  Internal type definitions
  //  {{{

  localparam int MEM_RESP_RT_DEPTH = (1 << G6LCCfg.MEM_TID_WIDTH);
  typedef hpdcache_mem_id_t [MEM_RESP_RT_DEPTH-1:0] mem_resp_rt_t;
  typedef logic [G6LCCfg.ICACHE_LINE_WIDTH-1:0] icache_resp_data_t;
  //  }}}

  //  Adapt the I$ interface to the HPDcache memory interface
  //  {{{
  localparam int ICACHE_UC_WORD_INDEX = G6LCCfg.AxiDataWidth > 64 ? $clog2(
      G6LCCfg.AxiDataWidth / 64
  ) : 1;
  localparam int ICACHE_CL_SIZE = $clog2(G6LCCfg.ICACHE_LINE_WIDTH / 8);
  localparam int ICACHE_WORD_SIZE = 3;
  localparam int ICACHE_MEM_REQ_CL_LEN =
    (G6LCCfg.ICACHE_LINE_WIDTH + G6LCCfg.AxiDataWidth - 1)/G6LCCfg.AxiDataWidth;
  localparam int ICACHE_MEM_REQ_CL_SIZE =
    (G6LCCfg.AxiDataWidth <= G6LCCfg.ICACHE_LINE_WIDTH) ?
      $clog2(
      G6LCCfg.AxiDataWidth / 8
  ) : ICACHE_CL_SIZE;

  //    I$ request
  hpdcache_mem_req_t icache_miss_req_wdata;
  logic icache_miss_req_w, icache_miss_req_wok;

  hpdcache_mem_req_t icache_miss_req_rdata;
  logic icache_miss_req_r, icache_miss_req_rok;

  logic icache_miss_pending_q;

  //  This FIFO has two functionalities:
  //  -  Stabilize the ready-valid protocol. The ICACHE can abort a valid
  //     transaction without receiving the corresponding ready signal. This
  //     behavior is not supported by AXI.
  //  -  Cut a possible long timing path.
  hpdcache_fifo_reg #(
      .FIFO_DEPTH (1),
      .fifo_data_t(hpdcache_mem_req_t)
  ) i_icache_miss_req_fifo (
      .clk_i,
      .rst_ni,

      .w_i    (icache_miss_req_w),
      .wok_o  (icache_miss_req_wok),
      .wdata_i(icache_miss_req_wdata),

      .r_i    (icache_miss_req_r),
      .rok_o  (icache_miss_req_rok),
      .rdata_o(icache_miss_req_rdata)
  );

  assign icache_miss_req_w = icache_miss_valid_i, icache_miss_ready_o = icache_miss_req_wok;

  assign icache_miss_req_wdata.mem_req_addr = AxiAddrWidth'(icache_miss_i.paddr);
  assign icache_miss_req_wdata.mem_req_len = hpdcache_pkg::hpdcache_mem_len_t'(
      icache_miss_i.nc ? 0 : ICACHE_MEM_REQ_CL_LEN - 1);
  assign icache_miss_req_wdata.mem_req_size = hpdcache_pkg::hpdcache_mem_size_t'(
      icache_miss_i.nc ? ICACHE_WORD_SIZE : ICACHE_MEM_REQ_CL_SIZE);
  assign icache_miss_req_wdata.mem_req_id = icache_miss_i.tid;
  assign icache_miss_req_wdata.mem_req_command = hpdcache_pkg::HPDCACHE_MEM_READ;
  assign icache_miss_req_wdata.mem_req_atomic = hpdcache_pkg::hpdcache_mem_atomic_e'(0);
  assign icache_miss_req_wdata.mem_req_cacheable = ~icache_miss_i.nc;
  assign icache_miss_req_wdata.mem_req_prot = 3'b000;


  //    I$ response
  logic icache_miss_resp_w, icache_miss_resp_wok;
  hpdcache_mem_resp_r_t icache_miss_resp_wdata;

  logic icache_miss_resp_data_w, icache_miss_resp_data_wok;
  logic icache_miss_resp_data_r, icache_miss_resp_data_rok;
  icache_resp_data_t icache_miss_resp_data_rdata;

  logic icache_miss_resp_meta_w, icache_miss_resp_meta_wok;
  logic icache_miss_resp_meta_r, icache_miss_resp_meta_rok;
  hpdcache_mem_id_t  icache_miss_resp_meta_id;

  icache_resp_data_t icache_miss_rdata;

  generate
    if (G6LCCfg.AxiDataWidth < G6LCCfg.ICACHE_LINE_WIDTH) begin
      hpdcache_fifo_reg #(
          .FIFO_DEPTH (1),
          .fifo_data_t(hpdcache_mem_id_t)
      ) i_icache_refill_meta_fifo (
          .clk_i,
          .rst_ni,

          .w_i    (icache_miss_resp_meta_w),
          .wok_o  (icache_miss_resp_meta_wok),
          .wdata_i(icache_miss_resp_wdata.mem_resp_r_id),

          .r_i    (icache_miss_resp_meta_r),
          .rok_o  (icache_miss_resp_meta_rok),
          .rdata_o(icache_miss_resp_meta_id)
      );

      hpdcache_data_upsize #(
          .WR_WIDTH(G6LCCfg.AxiDataWidth),
          .RD_WIDTH(G6LCCfg.ICACHE_LINE_WIDTH),
          .DEPTH   (1)
      ) i_icache_hpdcache_data_upsize (
          .clk_i,
          .rst_ni,

          .w_i    (icache_miss_resp_data_w),
          .wlast_i(icache_miss_resp_wdata.mem_resp_r_last),
          .wok_o  (icache_miss_resp_data_wok),
          .wdata_i(icache_miss_resp_wdata.mem_resp_r_data),

          .r_i    (icache_miss_resp_data_r),
          .rok_o  (icache_miss_resp_data_rok),
          .rdata_o(icache_miss_resp_data_rdata)
      );

      assign icache_miss_resp_meta_r = 1'b1, icache_miss_resp_data_r = 1'b1;

      assign icache_miss_resp_meta_w = icache_miss_resp_w & icache_miss_resp_wdata.mem_resp_r_last;

      assign icache_miss_resp_data_w = icache_miss_resp_w;

      assign icache_miss_resp_wok = icache_miss_resp_data_wok & (
               icache_miss_resp_meta_wok | ~icache_miss_resp_wdata.mem_resp_r_last);

    end else begin
      assign icache_miss_resp_data_rok = icache_miss_resp_w;
      assign icache_miss_resp_meta_rok = icache_miss_resp_w;
      assign icache_miss_resp_wok = 1'b1;
      assign icache_miss_resp_meta_id = icache_miss_resp_wdata.mem_resp_r_id;
      assign icache_miss_resp_data_rdata = icache_miss_resp_wdata.mem_resp_r_data;
    end
  endgenerate

  //  In the case of uncacheable accesses, the Icache expects the data to be right-aligned
  always_comb begin : icache_miss_resp_data_comb
    automatic logic [ICACHE_UC_WORD_INDEX-1:0] icache_miss_word_index;
    automatic logic [63:0] icache_miss_word;
    icache_miss_word_index = '0;
    icache_miss_word = '0;
    icache_miss_rdata = icache_miss_resp_data_rdata;
    if (!icache_miss_req_rdata.mem_req_cacheable) begin
      icache_miss_word_index = (G6LCCfg.AxiDataWidth > 64) ?
          icache_miss_req_rdata.mem_req_addr[3+:ICACHE_UC_WORD_INDEX] : '0;
      icache_miss_word  = icache_miss_resp_data_rdata[icache_miss_word_index*64+:64];
      icache_miss_rdata = {{G6LCCfg.ICACHE_LINE_WIDTH - 64{1'b0}}, icache_miss_word};
    end
  end

  assign icache_miss_resp_valid_o = icache_miss_resp_meta_rok;
  assign icache_miss_resp_o.rtype = wt_cache_pkg::ICACHE_IFILL_ACK;
  assign icache_miss_resp_o.user = '0;
  assign icache_miss_resp_o.inv = '0;
  assign icache_miss_resp_o.tid = icache_miss_resp_meta_id;
  assign icache_miss_resp_o.data = icache_miss_rdata;

  //  consume the Icache miss on the arrival of the response. The request
  //  metadata is decoded to forward the correct word in case of uncacheable
  //  Icache access
  assign icache_miss_req_r = icache_miss_resp_meta_rok;
  //  }}}

  //  Read request arbiter
  //  {{{
  //  Port 2 is the speculative I-side prefetch channel (IFetchPfEn): it issues
  //  droppable reads that warm L2/L3 so I$ demand misses hit L2 instead of
  //  DRAM. It is the lowest-priority read source and never faults.
  logic              [2:0] mem_req_read_ready;
  logic              [2:0] mem_req_read_valid;
  hpdcache_mem_req_t [2:0] mem_req_read;

  logic                    mem_req_read_ready_arb;
  logic                    mem_req_read_valid_arb;
  hpdcache_mem_req_t       mem_req_read_arb;

  assign mem_req_read_valid[0] = icache_miss_req_rok & ~icache_miss_pending_q;
  assign mem_req_read[0] = icache_miss_req_rdata;

  assign dcache_read_ready_o = mem_req_read_ready[1];
  assign mem_req_read_valid[1] = dcache_read_valid_i;
  assign mem_req_read[1] = dcache_read_i;

  assign mem_req_read_valid[2] = ipf_req_valid_q;
  assign mem_req_read[2] = ipf_req_wdata;

  hpdcache_mem_req_read_arbiter #(
      .N                 (3),
      .hpdcache_mem_req_t(hpdcache_mem_req_t)
  ) i_mem_req_read_arbiter (
      .clk_i,
      .rst_ni,

      .mem_req_read_ready_o(mem_req_read_ready),
      .mem_req_read_valid_i(mem_req_read_valid),
      .mem_req_read_i      (mem_req_read),

      .mem_req_read_ready_i(mem_req_read_ready_arb),
      .mem_req_read_valid_o(mem_req_read_valid_arb),
      .mem_req_read_o      (mem_req_read_arb),

      .gnt_index_o(  /*open*/)
  );
  //  }}}

  //  Read response demultiplexor
  //  {{{
  logic                 mem_resp_read_ready;
  logic                 mem_resp_read_valid;
  hpdcache_mem_resp_r_t mem_resp_read;

  logic                 mem_resp_read_ready_arb[2:0];
  logic                 mem_resp_read_valid_arb[2:0];
  hpdcache_mem_resp_r_t mem_resp_read_arb      [2:0];

  mem_resp_rt_t         mem_resp_read_rt;

  //  IPF_RDTXID is chosen in the provably-unused read-id slot: it has the MSB
  //  set (above every D$ MSHR id, which the subsystem guard bounds below the
  //  MSB) but is neither ICACHE_RDTXID (MSB only) nor the all-ones uncached id.
  //  It is only routed when IFetchPfEn; otherwise the table is exactly the
  //  original 2-way split so disabled configs are bit-identical.
  localparam hpdcache_mem_id_t IPF_RDTXID =
      {1'b1, {G6LCCfg.MEM_TID_WIDTH-2{1'b0}}, 1'b1};

  always_comb begin
    for (int i = 0; i < MEM_RESP_RT_DEPTH; i++) begin
      mem_resp_read_rt[i] = (i == int'(icache_miss_id_i)) ? 0 :
                            (G6LCCfg.IFetchPfEn && (i == int'(IPF_RDTXID))) ? 2 : 1;
    end
  end

  hpdcache_mem_resp_demux #(
      .N        (3),
      .resp_t   (hpdcache_mem_resp_r_t),
      .resp_id_t(hpdcache_mem_id_t)
  ) i_mem_resp_read_demux (
      .clk_i,
      .rst_ni,

      .mem_resp_ready_o(mem_resp_read_ready),
      .mem_resp_valid_i(mem_resp_read_valid),
      .mem_resp_id_i   (mem_resp_read.mem_resp_r_id),
      .mem_resp_i      (mem_resp_read),

      .mem_resp_ready_i(mem_resp_read_ready_arb),
      .mem_resp_valid_o(mem_resp_read_valid_arb),
      .mem_resp_o      (mem_resp_read_arb),

      .mem_resp_rt_i(mem_resp_read_rt)
  );

  assign icache_miss_resp_w = mem_resp_read_valid_arb[0];
  assign icache_miss_resp_wdata = mem_resp_read_arb[0];
  assign mem_resp_read_ready_arb[0] = icache_miss_resp_wok;

  assign dcache_read_resp_valid_o = mem_resp_read_valid_arb[1];
  assign dcache_read_resp_o = mem_resp_read_arb[1];
  assign mem_resp_read_ready_arb[1] = dcache_read_resp_ready_i;

  //  Port 2 (I-prefetch) responses are drained and discarded: the L2/L3 fill
  //  is the benefit, the returned data is not needed by the core. Always-ready
  //  lets the r-channel complete every prefetch beat without backpressure.
  assign mem_resp_read_ready_arb[2] = 1'b1;
  //  }}}

  //  I-side prefetch channel (IFetchPfEn)
  //  {{{
  //  Train the stream/stride learner on every cacheable L1I$ miss (physical
  //  line address). nc misses (MMIO instruction fetch) never train and are
  //  never prefetched.
  logic                        ipf_train;
  logic [AxiAddrWidth-1:0]     ipf_train_line;
  assign ipf_train      = icache_miss_valid_i & icache_miss_ready_o & ~icache_miss_i.nc;
  assign ipf_train_line = AxiAddrWidth'(icache_miss_i.paddr);

  logic                        ipf_cand_vld;
  logic                        ipf_cand_take;
  logic [AxiAddrWidth-1:0]     ipf_cand_line;
  logic                        ipf_pma_ok;
  hpdcache_mem_req_t           ipf_req_wdata;

  //  Outstanding-read throttle: count issued-minus-returned prefetch reads so
  //  the channel cannot monopolise the shared L2 MSHR / read port.
  logic [4:0]                  ipf_out_q;
  logic                        ipf_req_fire;   // request accepted by arbiter
  logic                        ipf_resp_fire;  // last beat of a pf response

  //  One-deep skid: capture a PMA-legal candidate, then present it as a stable
  //  registered request until the read arbiter grants port 2.
  logic                        ipf_req_valid_q;
  logic [AxiAddrWidth-1:0]     ipf_req_addr_q;

  assign ipf_req_fire   = ipf_req_valid_q & mem_req_read_ready[2];
  assign ipf_resp_fire  = mem_resp_read_valid_arb[2] &
                          mem_resp_read_arb[2].mem_resp_r_last;

  //  PMA gate on the physical candidate address (zero-extended to 64b). A
  //  prefetch may only target execute+cacheable+idempotent space — never MMIO.
  logic [63:0] ipf_cand_addr64;
  assign ipf_cand_addr64 = ipf_cand_line;
  assign ipf_pma_ok = config_pkg::is_inside_execute_regions(G6LCCfg, ipf_cand_addr64) &&
                      config_pkg::is_inside_cacheable_regions(G6LCCfg, ipf_cand_addr64) &&
                      !config_pkg::is_inside_nonidempotent_regions(G6LCCfg, ipf_cand_addr64);

  //  Take the candidate the moment it is legal and we have skid+outstanding
  //  headroom. A PMA-illegal candidate is taken-and-dropped (advance the
  //  learner); a headroom stall holds the candidate (no take) for later.
  wire ipf_take_now = G6LCCfg.IFetchPfEn && ipf_cand_vld &&
                      (!ipf_pma_ok || (!ipf_req_valid_q && (32'(ipf_out_q) < G6LCCfg.IFetchPfMaxOut)));
  assign ipf_cand_take = ipf_take_now;

  always_ff @(posedge clk_i or negedge rst_ni) begin : ipf_skid_ff
    if (!rst_ni) begin
      ipf_req_valid_q <= 1'b0;
      ipf_req_addr_q  <= '0;
    end else begin
      if (ipf_req_fire) begin
        ipf_req_valid_q <= 1'b0;
      end else if (ipf_take_now && ipf_pma_ok) begin
        ipf_req_valid_q <= 1'b1;
        ipf_req_addr_q  <= ipf_cand_line;
      end
    end
  end

  //  Outstanding counter: +1 on arbiter accept, -1 on response last-beat.
  always_ff @(posedge clk_i or negedge rst_ni) begin : ipf_out_ff
    if (!rst_ni) begin
      ipf_out_q <= '0;
    end else begin
      unique case ({ipf_req_fire, ipf_resp_fire})
        2'b10:   ipf_out_q <= ipf_out_q + 5'd1;
        2'b01:   ipf_out_q <= (ipf_out_q != '0) ? (ipf_out_q - 5'd1) : '0;
        default: ipf_out_q <= ipf_out_q;
      endcase
    end
  end

  //  Format the registered candidate as a one-L2-line cacheable read.
  localparam int unsigned IPF_LINE_BYTES = G6LCCfg.L2LineWidth / 8;
  localparam int unsigned IPF_BEATS      = IPF_LINE_BYTES / (G6LCCfg.AxiDataWidth / 8);
  localparam int unsigned IPF_SIZE       = $clog2(G6LCCfg.AxiDataWidth / 8);
  always_comb begin : ipf_req_comb
    ipf_req_wdata = '0;
    if (ipf_req_valid_q) begin
      ipf_req_wdata.mem_req_addr     = ipf_req_addr_q;
      ipf_req_wdata.mem_req_len      = hpdcache_pkg::hpdcache_mem_len_t'(IPF_BEATS - 1);
      ipf_req_wdata.mem_req_size     = hpdcache_pkg::hpdcache_mem_size_t'(IPF_SIZE);
      ipf_req_wdata.mem_req_id       = IPF_RDTXID;
      ipf_req_wdata.mem_req_command  = hpdcache_pkg::HPDCACHE_MEM_READ;
      ipf_req_wdata.mem_req_atomic   = hpdcache_pkg::hpdcache_mem_atomic_e'(0);
      ipf_req_wdata.mem_req_cacheable = 1'b1;
      ipf_req_wdata.mem_req_prot     = 3'b000;
    end
  end

  generate
    if (G6LCCfg.IFetchPfEn) begin : gen_ifetch_pf
      g6lc_ifetch_pf #(
          .NR_STREAMS     (G6LCCfg.IFetchPfStreams),
          .PF_DISTANCE    (G6LCCfg.IFetchPfDistance),
          .STRIDE_EN      (1'b1),
          // Arm at full distance; the ipf_out_q throttle (IFetchPfMaxOut)
          // bounds how many reads are actually in flight, so the learner
          // never starves the skid of candidates.
          .MAX_OUT        (G6LCCfg.IFetchPfDistance),
          .QUIET          (0),
          .LINE_BYTES     (IPF_LINE_BYTES),
          .AXI_ADDR_WIDTH (AxiAddrWidth)
      ) i_ifetch_pf (
          .clk_i,
          .rst_ni,
          .train_i      (ipf_train),
          .train_miss_i (ipf_train),
          .train_line_i (ipf_train_line),
          .cand_valid_o (ipf_cand_vld),
          .cand_line_o  (ipf_cand_line),
          .cand_take_i  (ipf_cand_take)
      );
    end else begin : gen_no_ifetch_pf
      assign ipf_cand_vld  = 1'b0;
      assign ipf_cand_line = '0;
    end
  endgenerate
  //  }}}

  //  I$ miss pending
  //  {{{
  always_ff @(posedge clk_i or negedge rst_ni) begin : icache_miss_pending_ff
    if (!rst_ni) begin
      icache_miss_pending_q <= 1'b0;
    end else begin
      icache_miss_pending_q <= ( (icache_miss_req_rok & mem_req_read_ready[0]) & ~icache_miss_pending_q) |
                               (~(icache_miss_req_r   & icache_miss_req_rok)   &  icache_miss_pending_q);
    end
  end
  // }}}

  //  AXI adapters
  //  {{{

  hpdcache_mem_to_axi_write #(
      .hpdcache_mem_req_t   (hpdcache_mem_req_t),
      .hpdcache_mem_req_w_t (hpdcache_mem_req_w_t),
      .hpdcache_mem_resp_w_t(hpdcache_mem_resp_w_t),
      .aw_chan_t            (axi_aw_chan_t),
      .w_chan_t             (axi_w_chan_t),
      .b_chan_t             (axi_b_chan_t)
  ) i_hpdcache_mem_to_axi_write (
      .req_ready_o(dcache_write_ready_o),
      .req_valid_i(dcache_write_valid_i),
      .req_i      (dcache_write_i),

      .req_data_ready_o(dcache_write_data_ready_o),
      .req_data_valid_i(dcache_write_data_valid_i),
      .req_data_i      (dcache_write_data_i),

      .resp_ready_i(dcache_write_resp_ready_i),
      .resp_valid_o(dcache_write_resp_valid_o),
      .resp_o      (dcache_write_resp_o),

      .axi_aw_valid_o(axi_req_o.aw_valid),
      .axi_aw_o      (axi_req_o.aw),
      .axi_aw_ready_i(axi_resp_i.aw_ready),

      .axi_w_valid_o(axi_req_o.w_valid),
      .axi_w_o      (axi_req_o.w),
      .axi_w_ready_i(axi_resp_i.w_ready),

      .axi_b_valid_i(axi_resp_i.b_valid),
      .axi_b_i      (axi_resp_i.b),
      .axi_b_ready_o(axi_req_o.b_ready)
  );

  hpdcache_mem_to_axi_read #(
      .hpdcache_mem_req_t   (hpdcache_mem_req_t),
      .hpdcache_mem_resp_r_t(hpdcache_mem_resp_r_t),
      .ar_chan_t            (axi_ar_chan_t),
      .r_chan_t             (axi_r_chan_t)
  ) i_hpdcache_mem_to_axi_read (
      .req_ready_o(mem_req_read_ready_arb),
      .req_valid_i(mem_req_read_valid_arb),
      .req_i      (mem_req_read_arb),

      .resp_ready_i(mem_resp_read_ready),
      .resp_valid_o(mem_resp_read_valid),
      .resp_o      (mem_resp_read),

      .axi_ar_valid_o(axi_req_o.ar_valid),
      .axi_ar_o      (axi_req_o.ar),
      .axi_ar_ready_i(axi_resp_i.ar_ready),

      .axi_r_valid_i(axi_resp_i.r_valid),
      .axi_r_i      (axi_resp_i.r),
      .axi_r_ready_o(axi_req_o.r_ready)
  );

  //  }}}

  //  Assertions
  //  {{{
  //  pragma translate_off
  initial
    assert (G6LCCfg.MEM_TID_WIDTH <= AxiIdWidth)
    else $fatal(1, "MEM_TID_WIDTH shall be less or equal to AxiIdWidth");
  initial
    assert (G6LCCfg.AxiDataWidth <= G6LCCfg.ICACHE_LINE_WIDTH)
    else $fatal(1, "AxiDataWidth shall be less or equal to the width of a Icache line");
  initial
    assert (G6LCCfg.AxiDataWidth <= G6LCCfg.DCACHE_LINE_WIDTH)
    else $fatal(1, "AxiDataWidth shall be less or equal to the width of a Dcache line");
  //  pragma translate_on
  //  }}}

endmodule : g6lc_hpdcache_subsystem_axi_arbiter
