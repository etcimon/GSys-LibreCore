// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Florian Zaruba, ETH Zurich
// Date: 19.03.2017
// Description: Test-harness for the core
//              Instantiates an AXI-Bus and memories

`include "axi/assign.svh"
`ifdef G6LC_AI_DRAM_ISLAND_PORT
`include "axi/typedef.svh"
`endif
`include "rvfi_types.svh"
`include "iti_types.svh"

`ifdef VERILATOR
`include "custom_uvm_macros.svh"
`else
`include "uvm_macros.svh"
`endif

module g6lc_testharness #(
  parameter config_pkg::g6lc_cfg_t G6LCCfg = build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg),
  //
  parameter int unsigned AXI_USER_WIDTH    = G6LCCfg.AxiUserWidth,
  parameter int unsigned AXI_USER_EN       = G6LCCfg.AXI_USER_EN,
  parameter int unsigned AXI_ADDRESS_WIDTH = 64,
  parameter int unsigned AXI_DATA_WIDTH    = 64,
  parameter bit          InclSimDTM        = 1'b1,
  parameter int unsigned NUM_WORDS         = 2**25,         // memory size
  parameter bit          StallRandomOutput = 1'b0,
  parameter bit          StallRandomInput  = 1'b0,
  parameter int unsigned DramLatency       = 0,
  // Secondary-core boot-hold length forwarded to g6lc_cluster.BootHoldCyc.
  // Default 200000 preserves release timing; directed benches may override
  // via -G...BootHoldCyc to shorten the held-secondary wait.
  parameter logic [17:0] BootHoldCyc       = 18'd200000,
  // Defaults to the configuration; a lint/validation composition may force
  // the wide network endpoint without creating a separate core package.
  parameter int unsigned NetDataWidth      = G6LCCfg.NetDataWidth,
  // Multi-port validation compositions override the port count and the
  // packed 8x32b per-port speed table here (-GNetNumPorts= / hex literal)
  // instead of forking a core package; defaults inherit the configuration.
  parameter int unsigned NetNumPorts       = G6LCCfg.NetNumPorts,
  parameter [255:0]      NetPortSpeedMbps  = G6LCCfg.NetPortSpeedMbps,
  parameter [63:0]       NetDeviceFeatures = 64'h8000_0101_0001_002b,
  // Validation compositions may disable the device-write invalidation sideband
  // as a negative control; production default remains enabled.
  parameter bit            NetCacheInvalEn   = 1'b1,
  parameter bit            NetXgmiiLoopback  = 1'b0,
  parameter bit            NetPcsLoopback    = 1'b0,
  parameter bit            NetGearboxLoopback = 1'b0,
  parameter bit            NetSerialLoopback  = 1'b0,
  parameter [47:0]       NetMacBase        = 48'h02_00_00_00_00_01
) (
  input  logic                           clk_i,
  input  logic                           rtc_i,
  // Validation-only network physical-layer clocks. The remote C++ harness
  // drives these in a 33:8 block/PMA period ratio for gearbox compositions.
  input  logic                           net_xgmii_clk_i,
  input  logic                           net_pma_clk_i,
  input  logic                           net_serial_clk_i,
  input  logic                           rst_ni,
  output logic [31:0]                    exit_o
);

  // U6.2: physical cores; U6.1 SMT: software harts = cores Ã-- NrHarts
  localparam int unsigned NR_CORES =
      (G6LCCfg.NrCores < 1) ? 1 :
      (G6LCCfg.NrCores > config_pkg::G6LC_MAX_CORES) ? config_pkg::G6LC_MAX_CORES :
      G6LCCfg.NrCores;
  localparam int unsigned NR_HARTS_PER_CORE =
      (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
  // CLINT/PLIC software contexts scale with total harts (Linux DTS cpu@N count)
  localparam int unsigned NR_HARTS = NR_CORES * NR_HARTS_PER_CORE;
  localparam [7:0] hart_id = '0;

  // RVFI
  localparam type rvfi_instr_t = `RVFI_INSTR_T(G6LCCfg);
  localparam type rvfi_csr_elmt_t = `RVFI_CSR_ELMT_T(G6LCCfg);
  localparam type rvfi_csr_t = `RVFI_CSR_T(G6LCCfg, rvfi_csr_elmt_t);
  localparam type rvfi_to_iti_t = `RVFI_TO_ITI_T(G6LCCfg);
  localparam type iti_to_encoder_t = `ITI_TO_ENCODER_T(G6LCCfg);

  // RVFI PROBES
  localparam type rvfi_probes_instr_t = `RVFI_PROBES_INSTR_T(G6LCCfg);
  localparam type rvfi_probes_csr_t = `RVFI_PROBES_CSR_T(G6LCCfg);
  localparam type rvfi_probes_t = struct packed {
    rvfi_probes_csr_t csr;
    rvfi_probes_instr_t instr;
  };

  // disable test-enable
  logic        test_en;
  logic        ndmreset;
  logic        ndmreset_n;
  logic        debug_req_core;
`ifdef G6LC_HAVE_LITEDRAM
  // CLASS1: hold the cluster while C++ drains ELF into LiteDRAM native.
  // Cookie/class-0 does not define G6LC_HAVE_LITEDRAM (SRAM poke stays).
  logic        preload_hold /*verilator public*/ = 1'b1;
`endif

  int          jtag_enable;
  logic        init_done;
  logic [31:0] jtag_exit, dmi_exit;
  logic [31:0] rvfi_exit;
  logic [31:0] tracer_exit;
  logic [NR_CORES-1:0][31:0] core_tracer_exit;
  logic [31:0] tandem_exit;

  logic        jtag_TCK;
  logic        jtag_TMS;
  logic        jtag_TDI;
  logic        jtag_TRSTn;
  logic        jtag_TDO_data;
  logic        jtag_TDO_driven;

  logic        debug_req_valid;
  logic        debug_req_ready;
  logic        debug_resp_valid;
  logic        debug_resp_ready;

  logic        jtag_req_valid;
  logic [6:0]  jtag_req_bits_addr;
  logic [1:0]  jtag_req_bits_op;
  logic [31:0] jtag_req_bits_data;
  logic        jtag_resp_ready;
  logic        jtag_resp_valid;

  logic        dmi_req_valid;
  logic        dmi_resp_ready;
  logic        dmi_resp_valid;

  dm::dmi_req_t  jtag_dmi_req;
  dm::dmi_req_t  dmi_req;

  dm::dmi_req_t  debug_req;
  dm::dmi_resp_t debug_resp;

  assign test_en = 1'b0;
`ifdef G6LC_NET
  localparam bit G6LC_NET_EN = 1'b1;
`else
  localparam bit G6LC_NET_EN = 1'b0;
`endif

  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH       ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH          ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidth ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH          )
  ) slave[g6lc_soc::NrSlaves-1:0]();

  // Port 2: AI island desc-fetch DMA master (NrSlaves=3).
  // Driven from gen_ai_island when MatrixEn; idle otherwise.
  g6lc_axi::req_t  ai_dma_req, ai_dma_sh_req;
  g6lc_axi::resp_t ai_dma_resp, ai_dma_sh_resp;
  logic            storamic_inval_valid, storamic_inval_ready, storamic_inval_done;
  logic [AXI_ADDRESS_WIDTH-1:0] storamic_inval_addr;
  logic            net_inval_valid, net_inval_ready, net_inval_done;
  logic [AXI_ADDRESS_WIDTH-1:0] net_inval_addr;
  logic            dma_inval_valid, dma_inval_ready, dma_inval_done;
  logic [AXI_ADDRESS_WIDTH-1:0] dma_inval_addr;
  g6lc_storamic_pkg::axil_req_t  storamic_ctrl_req, storamic_vctrl_req;
  g6lc_storamic_pkg::axil_resp_t storamic_ctrl_resp, storamic_vctrl_resp;
  logic            storamic_irq, storamic_virtio_irq, dram_service_ready;
  logic            storamic_power_cut, storamic_save, storamic_restore;
  logic            storamic_service_enable, storamic_policy_hold;
  logic            storamic_aw_authorized, storamic_ar_authorized;
  logic            storamic_aw_source_ok, storamic_ar_source_ok;
  logic            ckpt_pause_req, ckpt_policy_ready;
  logic [31:0]     ckpt_policy_epoch;
  logic            ckpt_core_pause, ckpt_core_drained, ckpt_res_clr;
  logic            ckpt_virtio_quiesced, ckpt_virtio_qerr, ckpt_virtio_ctrl_quiesced;
  logic            ckpt_virtio_inflight, ckpt_dma_inflight;
  logic            ckpt_cpu_paused, ckpt_cpu_err, ckpt_cpu_inflight;
  logic            ckpt_dbg_closed, ckpt_dbg_inflight;
  logic            ckpt_cycle_rst;
  logic            storamic_ckpt_boot_ready /*verilator public_flat_rd*/;
`ifdef G6LC_STORAMIC_CKPT
  localparam bit STORAMIC_CKPT = 1'b1;
`ifdef G6LC_STORAMIC_CKPT_WORDS
  localparam int unsigned STORAMIC_CKPT_WORDS = `G6LC_STORAMIC_CKPT_WORDS;
`else
  localparam int unsigned STORAMIC_CKPT_WORDS = 2**15;
`endif
`else
  localparam bit STORAMIC_CKPT = 1'b0;
  assign ckpt_cycle_rst = 1'b0;
  assign ckpt_pause_req = 1'b0;
  assign ckpt_policy_ready = 1'b0;
  assign ckpt_policy_epoch = '0;
  assign ckpt_core_pause = 1'b0;
  assign ckpt_res_clr = 1'b0;
  assign ckpt_cpu_paused = 1'b0;
  assign ckpt_cpu_err = 1'b0;
  assign ckpt_cpu_inflight = 1'b0;
  assign ckpt_dbg_closed = 1'b0;
  assign ckpt_dbg_inflight = 1'b0;
  assign storamic_ckpt_boot_ready = 1'b0;
`endif
`ifdef G6LC_APU
  g6lc_axi::req_t  apu_dma_req;
  g6lc_axi::resp_t apu_dma_rsp;
`ifndef G6LC_AI_DRAM_ISLAND_PORT
  g6lc_axi::req_t  apu_dma_join_req;
  g6lc_axi::resp_t apu_dma_join_rsp;
`endif
`endif
`ifdef G6LC_AI_DRAM_ISLAND_PORT
  // 512-bit island DMA on this define only. ai_dma_req stays the 64-bit
  // type the unset path assigns onto xbar slave[2].
  localparam int unsigned AI_ISLAND_DATA_W = 512;
`endif
  // V1 "wide port" ladder step (scaling-100tops.md s4.2 dual-port front-end):
  // with G6LC_AI_DRAM_WIDE_CH the class-0 DRAM channel itself is 512 bits (64 B
  // per beat, one channel), the island port joins it at full width and the
  // 64-bit cluster port is upsized in g6lc_ai_dram_join. This is the class-2
  // (LPDDR5-class) bytes-per-cycle stand-in for the simulation model; the
  // default channel stays 64 bits. Requires G6LC_AI_DRAM_ISLAND_PORT.
`ifdef G6LC_AI_DRAM_WIDE_CH
  localparam int unsigned AI_DRAM_CH_W = 512;
`else
  localparam int unsigned AI_DRAM_CH_W = AXI_DATA_WIDTH;
`endif
`ifdef G6LC_AI_DRAM_ISLAND_PORT
  typedef logic [AI_ISLAND_DATA_W-1:0]   aiw_data_t;
  typedef logic [AI_ISLAND_DATA_W/8-1:0] aiw_strb_t;
  typedef g6lc_axi::addr_t aiw_addr_t;
  typedef g6lc_axi::id_t   aiw_id_t;
  typedef g6lc_axi::user_t aiw_user_t;
  `AXI_TYPEDEF_ALL(aiw, aiw_addr_t, aiw_id_t, aiw_data_t, aiw_strb_t, aiw_user_t)
  aiw_req_t  ai_dma_wide_req;
  aiw_resp_t ai_dma_wide_resp;
`endif
  logic              dram_init_done;
  logic [g6lc_ai_island_cfg_pkg::AI_DRAM_MAX_CHANNELS-1:0][31:0]
                     dram_ch_r_beats, dram_ch_w_beats;
  // One island cfg for APB *and* the DRAM slave. Channel/class/shift must
  // not drift between gen_ai_island and i_dram_backend.
  // Island geometry: `+define+G6LC_AI_ISLAND_CFG=<g6lc_ai_island_cfg_pkg literal>`
  // names it directly (AiIslandV2ColumnArray, AiIslandReview..., a cluster SKU);
  // otherwise the DRAM-class define chain below keeps its historical selection.
  localparam g6lc_ai_island_cfg_pkg::ai_island_cfg_t AiIslandCfg =
`ifdef G6LC_AI_ISLAND_CFG
      g6lc_ai_island_cfg_pkg::`G6LC_AI_ISLAND_CFG
`elsif G6LC_AI_DRAM_CHANS_8
      g6lc_ai_island_cfg_pkg::AiIslandDdr4x8Bringup
`elsif G6LC_AI_DRAM_CHANS_4
      g6lc_ai_island_cfg_pkg::AiIslandDdr4x4Bringup
`elsif G6LC_AI_DRAM_CHANS_2
      g6lc_ai_island_cfg_pkg::AiIslandDdr4x2Bringup
`elsif G6LC_AI_DRAM_CLASS1
      g6lc_ai_island_cfg_pkg::AiIslandDdr4Bringup
`elsif G6LC_AI_DRAM_SIM_CHANS_8
      g6lc_ai_island_cfg_pkg::AiIslandSimChans8
`elsif G6LC_AI_DRAM_SIM_CHANS_4
      g6lc_ai_island_cfg_pkg::AiIslandSimChans4
`elsif G6LC_AI_DRAM_SIM_CHANS_2
      g6lc_ai_island_cfg_pkg::AiIslandSimChans2
`elsif G6LC_AI_DRAM_TIMING
      g6lc_ai_island_cfg_pkg::AiIslandDdr4TimingSim
`else
      g6lc_ai_island_cfg_pkg::AiIslandLatencyDefault
`endif
      ;
`ifdef G6LC_AI_DRAM_ISLAND_PORT
  g6lc_axi::req_t  p2_up_req;
  g6lc_axi::resp_t p2_up_resp;
`ifdef G6LC_APU
  assign p2_up_req   = apu_dma_req;
  assign apu_dma_rsp = p2_up_resp;
`else
  assign p2_up_req   = '0;
`endif
  `AXI_ASSIGN_FROM_REQ(slave[2], ai_dma_sh_req)
  `AXI_ASSIGN_TO_RESP(ai_dma_sh_resp, slave[2])
`else
`ifdef G6LC_APU
  // Enable=1 so AI DMA still reaches slave[2]. ApuHarness.DmaReadEn=0 keeps
  // the APU side idle. TdmaEn is the private TB grant and stays 0 on every
  // profile. FeatureVirgl stays illegal.
  g6lc_apu_tdma #(
    .Enable(1'b1),
    .axi_req_t(g6lc_axi::req_t),
    .axi_rsp_t(g6lc_axi::resp_t)
  ) i_apu_tdma (
    .clk_i, .rst_ni(ndmreset_n),
    .a_req_i(apu_dma_req), .a_rsp_o(apu_dma_rsp),
    .b_req_i(ai_dma_sh_req), .b_rsp_o(ai_dma_sh_resp),
    .mst_req_o(apu_dma_join_req), .mst_rsp_i(apu_dma_join_rsp)
  );
  `AXI_ASSIGN_FROM_REQ(slave[2], apu_dma_join_req)
  `AXI_ASSIGN_TO_RESP(apu_dma_join_rsp, slave[2])
`else
  `AXI_ASSIGN_FROM_REQ(slave[2], ai_dma_sh_req)
  `AXI_ASSIGN_TO_RESP(ai_dma_sh_resp, slave[2])
`endif
`endif

  // Dedicated crossbar initiator port 3 for the G6LC network DMA master.
  g6lc_axi::req_t  net_xbar_req;
  g6lc_axi::resp_t net_xbar_resp;
  `AXI_ASSIGN_FROM_REQ(slave[3], net_xbar_req)
  g6lc_axi::req_t  usbp_xbar_req;
  g6lc_axi::resp_t usbp_xbar_resp;
  `AXI_ASSIGN_FROM_REQ(slave[4], usbp_xbar_req)
  `AXI_ASSIGN_TO_RESP(usbp_xbar_resp, slave[4])
  `AXI_ASSIGN_TO_RESP(net_xbar_resp, slave[3])

  // Share the cluster's Storamic DMA-invalidation sideband between Storamic
  // and the network DMA writer. Ownership is held until completion because
  // clients may drop valid while waiting for done.
`ifdef G6LC_NET
  g6lc_net_inval_join i_dma_inval_join (
    .clk_i(clk_i), .rst_ni(ndmreset_n),
    .a_valid_i(storamic_inval_valid), .a_addr_i(storamic_inval_addr),
    .a_ready_o(storamic_inval_ready), .a_done_o(storamic_inval_done),
    .b_valid_i(net_inval_valid), .b_addr_i(net_inval_addr),
    .b_ready_o(net_inval_ready), .b_done_o(net_inval_done),
    .c_valid_o(dma_inval_valid), .c_addr_o(dma_inval_addr),
    .c_ready_i(dma_inval_ready), .c_done_i(dma_inval_done)
  );
`else
  assign dma_inval_valid = storamic_inval_valid;
  assign dma_inval_addr = storamic_inval_addr;
  assign storamic_inval_ready = dma_inval_ready;
  assign storamic_inval_done = dma_inval_done;
`endif

`ifdef G6LC_APU
  localparam int unsigned APU_NB_EXTRA = 3;
  localparam int unsigned APU_GUEST_IDX = g6lc_soc::NB_PERIPHERALS;
  localparam int unsigned APU_CTRL_IDX  = g6lc_soc::NB_PERIPHERALS + 1;
  localparam int unsigned APU_RAM_IDX   = g6lc_soc::NB_PERIPHERALS + 2;
  // Second DRAM rule for the firmware-RAM hole (same master idx, extra rule).
  localparam int unsigned APU_NB_RULES_EXTRA = 1;
`else
  localparam int unsigned APU_NB_EXTRA = 0;
  localparam int unsigned APU_NB_RULES_EXTRA = 0;
`endif
  localparam int unsigned STORAMIC_NB_EXTRA = G6LCCfg.StoramicIoEn ? 1 : 0;
  localparam int unsigned STORAMIC_IDX = g6lc_soc::NB_PERIPHERALS + APU_NB_EXTRA;
  localparam int unsigned NB_MST = g6lc_soc::NB_PERIPHERALS + APU_NB_EXTRA + STORAMIC_NB_EXTRA;
  // enum slots HPS(10)/Storamic(11) carry no xbar rules; the testharness
  // places its own storamic port above the base count instead.
  localparam int unsigned NB_RULES = NB_MST - 2 + APU_NB_RULES_EXTRA;

  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) master[NB_MST-1:0]();

  if (G6LCCfg.StoramicIoEn) begin : gen_storamic_ctrl
    g6lc_axi_soc::req_slv_t  storamic_axi_req;
    g6lc_axi_soc::resp_slv_t storamic_axi_resp;
    `AXI_ASSIGN_TO_REQ(storamic_axi_req, master[STORAMIC_IDX])
    `AXI_ASSIGN_FROM_RESP(master[STORAMIC_IDX], storamic_axi_resp)
    localparam bit STORAMIC_ROUTE_ADMIT = STORAMIC_CKPT;
    g6lc_storamic_checkpoint_route #(
      .Enable(STORAMIC_ROUTE_ADMIT),
      .LocalIdWidth(g6lc_axi_soc::IdWidth),
      .NumMasters(g6lc_soc::NrSlaves),
      .TrustedMaster(0),
      .IdWidth(g6lc_axi_soc::IdWidthSlave),
      .Base(g6lc_soc::StoramicBase),
      .CtrlPageEn(G6LCCfg.StoramicEn),
      .req_t(g6lc_axi_soc::req_slv_t),
      .resp_t(g6lc_axi_soc::resp_slv_t)
    ) i_storamic_route (
      .clk_i, .rst_ni(ndmreset_n),
      .req_i(storamic_axi_req), .resp_o(storamic_axi_resp),
      .policy_ready_i(ckpt_policy_ready), .policy_epoch_i(ckpt_policy_epoch),
      .ctrl_req_o(storamic_ctrl_req),
      .ctrl_resp_i(storamic_ctrl_resp),
      .vctrl_req_o(storamic_vctrl_req),
      .vctrl_resp_i(storamic_vctrl_resp),
      .service_enable_o(storamic_service_enable),
      .aw_authorized_o(storamic_aw_authorized),
      .ar_authorized_o(storamic_ar_authorized),
      .policy_hold_o(storamic_policy_hold),
      .aw_source_ok_o(storamic_aw_source_ok),
      .ar_source_ok_o(storamic_ar_source_ok)
    );
    logic        vd_req, vd_gnt, vd_we, vd_rvalid, vd_err;
    logic [63:0] vd_addr, vd_wdata, vd_rdata;
    logic [7:0]  vd_be;
    logic        vs_req, vs_gnt, vs_we, vs_rvalid, vs_err;
    logic [63:0] vs_addr, vs_wdata, vs_rdata;
    logic [7:0]  vs_be;
    logic        vs_flush_req, vs_flush_ack, vs_flush_err;
    logic [3:0]  storamic_power_cut_q;
    logic        storamic_cut_arm_q;
    logic [3:0]  storamic_cut_delay_q;
    logic        storamic_save_q, storamic_restore_q;
    logic [31:0] storamic_unlock_key_q;
    logic        storamic_key_pend_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        storamic_power_cut_q <= '0;
        storamic_cut_arm_q <= 1'b0;
        storamic_cut_delay_q <= '0;
        storamic_save_q <= 1'b0;
        storamic_restore_q <= 1'b0;
        storamic_unlock_key_q <= '0;
        storamic_key_pend_q <= 1'b0;
        storamic_power_cut <= 1'b0;
        storamic_save <= 1'b0;
        storamic_restore <= 1'b0;
      end else begin
        storamic_power_cut <= storamic_power_cut_q != '0;
        storamic_save <= storamic_save_q;
        storamic_restore <= storamic_restore_q;
        storamic_save_q <= storamic_axi_req.aw_valid &&
            storamic_axi_resp.aw_ready &&
            storamic_axi_req.aw.addr == g6lc_soc::StoramicBase + 64'h3010;
        storamic_restore_q <= storamic_axi_req.aw_valid &&
            storamic_axi_resp.aw_ready &&
            storamic_axi_req.aw.addr == g6lc_soc::StoramicBase + 64'h3018;
        if (storamic_axi_req.aw_valid && storamic_axi_resp.aw_ready &&
            storamic_axi_req.aw.addr == g6lc_soc::StoramicBase + 64'h3020)
          storamic_key_pend_q <= 1'b1;
        if (storamic_key_pend_q &&
            storamic_axi_req.w_valid && storamic_axi_resp.w_ready) begin
          storamic_key_pend_q <= 1'b0;
          storamic_unlock_key_q <= storamic_axi_req.w.data[31:0];
        end
        if (storamic_axi_req.aw_valid && storamic_axi_resp.aw_ready &&
            storamic_axi_req.aw.addr == g6lc_soc::StoramicBase + 64'h3000)
          storamic_power_cut_q <= 4'hF;
        else if (storamic_power_cut_q != '0)
          storamic_power_cut_q <= storamic_power_cut_q - 1'b1;
        if (storamic_axi_req.aw_valid && storamic_axi_resp.aw_ready &&
            storamic_axi_req.aw.addr == g6lc_soc::StoramicBase + 64'h3008)
          storamic_cut_arm_q <= 1'b1;
        else if (storamic_cut_arm_q && vs_flush_req &&
                 storamic_cut_delay_q == '0) begin
          storamic_cut_arm_q <= 1'b0;
          storamic_cut_delay_q <= 4'd3;
        end else if (storamic_cut_delay_q != '0) begin
          storamic_cut_delay_q <= storamic_cut_delay_q - 1'b1;
          if (storamic_cut_delay_q == 4'd1) storamic_power_cut_q <= 4'hF;
        end
      end
    end
    logic        stick_present, stick_durable;
    logic [31:0] stick_cut_count, stick_commit_gen;
    logic [31:0] stick_identity;
    logic [63:0] stick_ram_bytes, stick_flash_bytes, stick_flash_sectors;
    logic [159:0] stick_serial;
    localparam bit vd_usable = 1'b1;
    g6lc_storamic_virtio_dev #(.QueueNumMax(128), .MaxSegs(8)) i_storamic_virtio (
      .clk_i, .rst_ni(ndmreset_n),
      .quiesce_i(ckpt_pause_req), .quiesced_o(ckpt_virtio_quiesced),
      .quiesce_error_o(ckpt_virtio_qerr),
      .ctrl_quiesce_i(ckpt_pause_req), .ctrl_quiesced_o(ckpt_virtio_ctrl_quiesced),
      .inflight_o(ckpt_virtio_inflight),
      .ctrl_req_i(storamic_vctrl_req), .ctrl_resp_o(storamic_vctrl_resp),
      .irq_o(storamic_virtio_irq),
      .device_usable_i(vd_usable && stick_present),
      .capacity_i(stick_flash_sectors), .capacity_update_i(1'b0),
      .serial_i(stick_serial),
      .store_ready_i(stick_present),
      .dma_base_i(g6lc_soc::DRAMBase),
`ifdef G6LC_STORAMIC_CKPT
      .dma_size_i(64'(STORAMIC_CKPT_WORDS) * 64'd8),
`else
      .dma_size_i(g6lc_soc::DRAMLength),
`endif
      .dma_req_o(vd_req), .dma_gnt_i(vd_gnt), .dma_we_o(vd_we),
      .dma_addr_o(vd_addr), .dma_wdata_o(vd_wdata), .dma_be_o(vd_be),
      .dma_rvalid_i(vd_rvalid), .dma_rdata_i(vd_rdata), .dma_err_i(vd_err),
      .st_req_o(vs_req), .st_gnt_i(vs_gnt), .st_we_o(vs_we),
      .st_addr_o(vs_addr), .st_wdata_o(vs_wdata), .st_be_o(vs_be),
      .st_rvalid_i(vs_rvalid), .st_rdata_i(vs_rdata), .st_err_i(vs_err),
      .st_durable_i(stick_durable), .st_flush_req_o(vs_flush_req),
      .st_flush_ack_i(vs_flush_ack), .st_flush_err_i(vs_flush_err)
    );
    g6lc_storamic_model_stick #(
      .RamWords(NUM_WORDS * AXI_DATA_WIDTH / AI_DRAM_CH_W), .FlashWords(8192)
    ) i_storamic_stick (
      .clk_i, .rst_ni(ndmreset_n),
      .power_cut_i(storamic_power_cut_q != '0),
      .save_i(storamic_save_q), .save_done_o(),
      .st_req_i(vs_req), .st_gnt_o(vs_gnt), .st_we_i(vs_we),
      .st_addr_i(vs_addr), .st_wdata_i(vs_wdata), .st_be_i(vs_be),
      .st_rvalid_o(vs_rvalid), .st_rdata_o(vs_rdata), .st_err_o(vs_err),
      .st_flush_req_i(vs_flush_req), .st_flush_ack_o(vs_flush_ack),
      .st_flush_err_o(vs_flush_err),
      .unlock_key_i(storamic_unlock_key_q),
      .restore_i(storamic_restore), .restore_done_o(),
      .stick_journal_gen_o(), .stick_journal_id_o(),
      .stick_present_o(stick_present), .stick_identity_o(stick_identity),
      .stick_ram_bytes_o(stick_ram_bytes),
      .stick_flash_bytes_o(stick_flash_bytes),
      .stick_flash_sectors_o(stick_flash_sectors),
      .stick_durable_o(stick_durable),
      .stick_store_idle_o(),
      .stick_cut_count_o(stick_cut_count),
      .stick_commit_gen_o(stick_commit_gen),
      .stick_serial_o(stick_serial)
    );
    g6lc_storamic_dma_axi #(
      .IdWidth(g6lc_axi::IdWidth), .DmaId('0), .InvalEn(1'b1),
      .axi_req_t(g6lc_axi::req_t), .axi_resp_t(g6lc_axi::resp_t)
    ) i_storamic_dma (
      .clk_i, .rst_ni(ndmreset_n),
      .inflight_o(ckpt_dma_inflight),
      .dma_req_i(vd_req), .dma_gnt_o(vd_gnt), .dma_we_i(vd_we),
      .dma_addr_i(vd_addr), .dma_wdata_i(vd_wdata), .dma_be_i(vd_be),
      .dma_rvalid_o(vd_rvalid), .dma_rdata_o(vd_rdata), .dma_err_o(vd_err),
`ifdef G6LC_AI_DRAM_ISLAND_PORT
      .up_req_i(p2_up_req), .up_resp_o(p2_up_resp),
`else
      .up_req_i(ai_dma_req), .up_resp_o(ai_dma_resp),
`endif
      .mst_req_o(ai_dma_sh_req), .mst_resp_i(ai_dma_sh_resp),
      .inval_valid_o(storamic_inval_valid), .inval_addr_o(storamic_inval_addr),
      .inval_ready_i(storamic_inval_ready), .inval_done_i(storamic_inval_done)
    );
  end else begin : gen_no_storamic_ctrl
    assign storamic_ctrl_req = '0;
    assign storamic_power_cut = 1'b0;
    assign storamic_save = 1'b0;
    assign storamic_restore = 1'b0;
`ifdef G6LC_AI_DRAM_ISLAND_PORT
    assign ai_dma_sh_req = p2_up_req;
    assign p2_up_resp = ai_dma_sh_resp;
`else
    assign ai_dma_sh_req = ai_dma_req;
    assign ai_dma_resp = ai_dma_sh_resp;
`endif
    assign storamic_vctrl_req = '0;
    assign storamic_vctrl_resp = '0;
    assign storamic_virtio_irq = 1'b0;
    assign storamic_inval_valid = 1'b0;
    assign storamic_inval_addr = '0;
    assign ckpt_virtio_quiesced = 1'b0;
    assign ckpt_virtio_qerr = 1'b0;
    assign ckpt_virtio_ctrl_quiesced = 1'b0;
    assign ckpt_virtio_inflight = 1'b0;
    assign ckpt_dma_inflight = 1'b0;
    assign storamic_service_enable = 1'b0;
    assign storamic_policy_hold = 1'b0;
    assign storamic_aw_authorized = 1'b0;
    assign storamic_ar_authorized = 1'b0;
    assign storamic_aw_source_ok = 1'b0;
    assign storamic_ar_source_ok = 1'b0;
  end

`ifdef G6LC_APU
  logic apu_ram_fault;
  logic apu_fault_reset;
`else
  wire apu_fault_reset = 1'b0;
`endif
  // apu_fault_reset is requested by a supervisor that is NOT reset by
  // ndmreset_n. Gating it here resets the fabric, including a quarantined
  // RAM master, and the RAM fault clears because of that reset.
  rstgen i_rstgen_main (
    .clk_i        ( clk_i                ),
    .rst_ni       ( rst_ni & (~ndmreset) & ~apu_fault_reset & ~ckpt_cycle_rst ),
    .test_mode_i  ( test_en              ),
    .rst_no       ( ndmreset_n           ),
    .init_no      (                      ) // keep open
  );

  logic [NR_CORES-1:0][G6LCCfg.VLEN-1:0] cluster_boot;
`ifdef G6LC_APU
  logic apu_fw_ready /*verilator public*/;
  axi_pkg::xbar_rule_64_t apu_guest_rule, apu_ctrl_rule, apu_ram_rule;
  axi_pkg::xbar_rule_64_t apu_dram_lo_rule, apu_dram_hi_rule;
`endif
`ifdef G6LC_HAVE_LITEDRAM
  wire core_rst_n = ndmreset_n & ~preload_hold
`ifdef G6LC_APU
      & apu_fw_ready
`endif
      ;
  function void g6lc_tb_preload_hold(input int unsigned on);
    preload_hold = (on != 32'd0);
  endfunction
  export "DPI-C" function g6lc_tb_preload_hold;
`else
  wire core_rst_n = ndmreset_n
`ifdef G6LC_APU
      & apu_fw_ready
`endif
      ;
`endif

  // ---------------
  // Debug
  // ---------------
  assign init_done = rst_ni;

  logic debug_enable;
  initial begin
    if (!$value$plusargs("jtag_rbb_enable=%b", jtag_enable)) jtag_enable = 'h0;
    if ($test$plusargs("debug_disable")) debug_enable = 'h0; else debug_enable = 'h1;
    if (!G6LCCfg.IS_XLEN32 & !G6LCCfg.IS_XLEN64) $error("G6LCCfg.XLEN different from 32 and 64");
  end

  // debug if MUX
  assign debug_req_valid     = (jtag_enable[0]) ? jtag_req_valid     : dmi_req_valid;
  assign debug_resp_ready    = (jtag_enable[0]) ? jtag_resp_ready    : dmi_resp_ready;
  assign debug_req           = (jtag_enable[0]) ? jtag_dmi_req       : dmi_req;
  if (g6lc_core_pkg::RVFI) begin
    assign exit_o              = (jtag_enable[0]) ? jtag_exit          : rvfi_exit;
  end else begin
    assign exit_o              = (jtag_enable[0]) ? jtag_exit          : dmi_exit;
  end
  assign jtag_resp_valid     = (jtag_enable[0]) ? debug_resp_valid   : 1'b0;
  assign dmi_resp_valid      = (jtag_enable[0]) ? 1'b0               : debug_resp_valid;

  // SiFive's SimJTAG Module
  // Converts to DPI calls
  SimJTAG i_SimJTAG (
    .clock                ( clk_i                ),
    .reset                ( ~rst_ni              ),
    .enable               ( jtag_enable[0]       ),
    .init_done            ( init_done            ),
    .jtag_TCK             ( jtag_TCK             ),
    .jtag_TMS             ( jtag_TMS             ),
    .jtag_TDI             ( jtag_TDI             ),
    .jtag_TRSTn           ( jtag_TRSTn           ),
    .jtag_TDO_data        ( jtag_TDO_data        ),
    .jtag_TDO_driven      ( jtag_TDO_driven      ),
    .exit                 ( jtag_exit            )
  );

  dmi_jtag i_dmi_jtag (
    .clk_i            ( clk_i           ),
    .rst_ni           ( rst_ni          ),
    .testmode_i       ( test_en         ),
    .dmi_req_o        ( jtag_dmi_req    ),
    .dmi_req_valid_o  ( jtag_req_valid  ),
    .dmi_req_ready_i  ( debug_req_ready ),
    .dmi_resp_i       ( debug_resp      ),
    .dmi_resp_ready_o ( jtag_resp_ready ),
    .dmi_resp_valid_i ( jtag_resp_valid ),
    .dmi_rst_no       (                 ), // not connected
    .tck_i            ( jtag_TCK        ),
    .tms_i            ( jtag_TMS        ),
    .trst_ni          ( jtag_TRSTn      ),
    .td_i             ( jtag_TDI        ),
    .td_o             ( jtag_TDO_data   ),
    .tdo_oe_o         ( jtag_TDO_driven )
  );

  // SiFive's SimDTM Module
  // Converts to DPI calls
  logic [1:0] debug_req_bits_op;
  assign dmi_req.op = dm::dtm_op_e'(debug_req_bits_op);

  if (InclSimDTM) begin
    SimDTM i_SimDTM (
      .clk                  ( clk_i                 ),
      .reset                ( ~rst_ni               ),
      .debug_req_valid      ( dmi_req_valid         ),
      .debug_req_ready      ( debug_req_ready       ),
      .debug_req_bits_addr  ( dmi_req.addr          ),
      .debug_req_bits_op    ( debug_req_bits_op     ),
      .debug_req_bits_data  ( dmi_req.data          ),
      .debug_resp_valid     ( dmi_resp_valid        ),
      .debug_resp_ready     ( dmi_resp_ready        ),
      .debug_resp_bits_resp ( debug_resp.resp       ),
      .debug_resp_bits_data ( debug_resp.data       ),
      .exit                 ( dmi_exit              )
    );
  end else begin
    assign dmi_req_valid = '0;
    assign debug_req_bits_op = '0;
    assign dmi_exit = 1'b0;
  end

  // this delay window allows the core to read and execute init code
  // from the bootrom before the first debug request can interrupt
  // core. this is needed in cases where an fsbl is involved that
  // expects a0 and a1 to be initialized with the hart id and a
  // pointer to the dev tree, respectively.
  localparam int unsigned DmiDelCycles = 500;

  logic debug_req_core_ungtd;
  int dmi_del_cnt_d, dmi_del_cnt_q;

  assign dmi_del_cnt_d  = (dmi_del_cnt_q) ? dmi_del_cnt_q - 1 : 0;
  assign debug_req_core = (dmi_del_cnt_q) ? 1'b0 :
                          (!debug_enable) ? 1'b0 : debug_req_core_ungtd;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_dmi_del_cnt
    if(!rst_ni) begin
      dmi_del_cnt_q <= DmiDelCycles;
    end else begin
      dmi_del_cnt_q <= dmi_del_cnt_d;
    end
  end

  g6lc_axi::req_t    dm_axi_m_req;
  g6lc_axi::resp_t   dm_axi_m_resp;

  logic                dm_slave_req;
  logic                dm_slave_we;
  logic [64-1:0]       dm_slave_addr;
  logic [64/8-1:0]     dm_slave_be;
  logic [64-1:0]       dm_slave_wdata;
  logic [64-1:0]       dm_slave_rdata;

  logic                dm_master_req;
  logic [64-1:0]       dm_master_add;
  logic                dm_master_we;
  logic [64-1:0]       dm_master_wdata;
  logic [64/8-1:0]     dm_master_be;
  logic                dm_master_gnt;
  logic                dm_master_r_valid;
  logic [64-1:0]       dm_master_r_rdata;

  // debug module
  dm_top #(
    .NrHarts              ( 1                           ),
    .BusWidth             ( AXI_DATA_WIDTH              ),
    .SelectableHarts      ( 1'b1                        )
  ) i_dm_top (
    .clk_i                ( clk_i                       ),
    .rst_ni               ( rst_ni                      ), // PoR
    .testmode_i           ( test_en                     ),
    .ndmreset_o           ( ndmreset                    ),
    .dmactive_o           (                             ), // active debug session
    .debug_req_o          ( debug_req_core_ungtd        ),
    .unavailable_i        ( '0                          ),
    .hartinfo_i           ( {g6lc_core_pkg::DebugHartInfo} ),
    .slave_req_i          ( dm_slave_req                ),
    .slave_we_i           ( dm_slave_we                 ),
    .slave_addr_i         ( dm_slave_addr               ),
    .slave_be_i           ( dm_slave_be                 ),
    .slave_wdata_i        ( dm_slave_wdata              ),
    .slave_rdata_o        ( dm_slave_rdata              ),
    .master_req_o         ( dm_master_req               ),
    .master_add_o         ( dm_master_add               ),
    .master_we_o          ( dm_master_we                ),
    .master_wdata_o       ( dm_master_wdata             ),
    .master_be_o          ( dm_master_be                ),
    .master_gnt_i         ( dm_master_gnt               ),
    .master_r_valid_i     ( dm_master_r_valid           ),
    .master_r_rdata_i     ( dm_master_r_rdata           ),
    .dmi_rst_ni           ( rst_ni                      ),
    .dmi_req_valid_i      ( debug_req_valid             ),
    .dmi_req_ready_o      ( debug_req_ready             ),
    .dmi_req_i            ( debug_req                   ),
    .dmi_resp_valid_o     ( debug_resp_valid            ),
    .dmi_resp_ready_i     ( debug_resp_ready            ),
    .dmi_resp_o           ( debug_resp                  )
  );


  axi2mem #(
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) i_dm_axi2mem (
    .clk_i      ( clk_i                     ),
    .rst_ni     ( rst_ni                    ),
    .slave      ( master[g6lc_soc::Debug] ),
    .req_o      ( dm_slave_req              ),
    .we_o       ( dm_slave_we               ),
    .addr_o     ( dm_slave_addr             ),
    .be_o       ( dm_slave_be               ),
    .user_o     (                           ),
    .data_o     ( dm_slave_wdata            ),
    .user_i     ( '0                        ),
    .data_i     ( dm_slave_rdata            )
  );

`ifdef G6LC_STORAMIC_CKPT
  g6lc_axi::req_t    ckpt_dbg_req;
  g6lc_axi::resp_t   ckpt_dbg_resp;
  g6lc_storamic_axi_gate #(
    .req_t(g6lc_axi::req_t), .resp_t(g6lc_axi::resp_t)
  ) i_ckpt_dbg_gate (
    .clk_i, .rst_ni(ndmreset_n),
    .close_i(ckpt_pause_req), .closed_o(ckpt_dbg_closed),
    .inflight_o(ckpt_dbg_inflight),
    .up_req_i(dm_axi_m_req), .up_resp_o(dm_axi_m_resp),
    .dn_req_o(ckpt_dbg_req), .dn_resp_i(ckpt_dbg_resp)
  );
  `AXI_ASSIGN_FROM_REQ(slave[1], ckpt_dbg_req)
  `AXI_ASSIGN_TO_RESP(ckpt_dbg_resp, slave[1])
`else
  `AXI_ASSIGN_FROM_REQ(slave[1], dm_axi_m_req)
  `AXI_ASSIGN_TO_RESP(dm_axi_m_resp, slave[1])
`endif

  axi_adapter #(
    .G6LCCfg               ( G6LCCfg                   ),
    .DATA_WIDTH            ( AXI_DATA_WIDTH            ),
    .axi_req_t             ( g6lc_axi::req_t         ),
    .axi_rsp_t             ( g6lc_axi::resp_t        )
  ) i_dm_axi_master (
    .clk_i                 ( clk_i                     ),
    .rst_ni                ( rst_ni                    ),
    .req_i                 ( dm_master_req             ),
    .type_i                ( g6lc_core_pkg::SINGLE_REQ    ),
    .amo_i                 ( g6lc_core_pkg::AMO_NONE      ),
    .gnt_o                 ( dm_master_gnt             ),
    .addr_i                ( dm_master_add             ),
    .we_i                  ( dm_master_we              ),
    .wdata_i               ( dm_master_wdata           ),
    .be_i                  ( dm_master_be              ),
    .size_i                ( 2'b11                     ), // always do 64bit here and use byte enables to gate
    .id_i                  ( '0                        ),
    .valid_o               ( dm_master_r_valid         ),
    .rdata_o               ( dm_master_r_rdata         ),
    .id_o                  (                           ),
    .critical_word_o       (                           ),
    .critical_word_valid_o (                           ),
    .axi_req_o             ( dm_axi_m_req              ),
    .axi_resp_i            ( dm_axi_m_resp             )
  );


  // ---------------
  // ROM
  // ---------------
  logic                         rom_req;
  logic [AXI_ADDRESS_WIDTH-1:0] rom_addr;
  logic [AXI_DATA_WIDTH-1:0]    rom_rdata;

  g6lc_axi_soc::req_slv_t  rom_axi_req;
  g6lc_axi_soc::resp_slv_t rom_axi_resp;
  `AXI_ASSIGN_TO_REQ(rom_axi_req, master[g6lc_soc::ROM])
  `AXI_ASSIGN_FROM_RESP(master[g6lc_soc::ROM], rom_axi_resp)

  // The two-register ROM read (addr_q at the request edge, bank_rdata_q one
  // edge later) makes rdata_o valid three edges after the request beat:
  // the adapter pulses req_q at edge0, addr_q lands at edge1, bank data at
  // edge2, and the adapter samples rdata_i at edge RD_LAT counted from
  // edge0 (RD_LAT=1 is its combinational-memory case).
  localparam int unsigned BootromReadLatency = 3;

  g6lc_axi2mem_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH          ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH             ),
    .RD_LAT         ( BootromReadLatency         ),
    .axi_req_t      ( g6lc_axi_soc::req_slv_t    ),
    .axi_resp_t     ( g6lc_axi_soc::resp_slv_t   )
  ) i_axi2rom (
    .clk_i      ( clk_i        ),
    .rst_ni     ( ndmreset_n   ),
    .slv_req_i  ( rom_axi_req  ),
    .slv_resp_o ( rom_axi_resp ),
    .req_o      ( rom_req      ),
    .we_o       (              ),
    .addr_o     ( rom_addr     ),
    .be_o       (              ),
    .wdata_o    (              ),
    .rdata_i    ( rom_rdata    )
  );

  bootrom i_bootrom (
    .clk_i      ( clk_i     ),
    .req_i      ( rom_req   ),
    .addr_i     ( rom_addr  ),
    .rdata_o    ( rom_rdata )
  );

  // ------------------------------
  // GPIO window (0x4000_0000) / AI island MMIO
  // ------------------------------
  // Module-scope sideband between cluster core0 and island (always present;
  // idle when MatrixEn=0).
  logic        ai_sb_enq, ai_sb_enq_ready, ai_isl_attached;
  logic [7:0]  ai_sb_qid;
  logic [31:0] ai_sb_ticket, ai_sb_enq_ticket;
  logic [G6LCCfg.XLEN-1:0] ai_sb_desc_ptr;
  logic [31:0] ai_isl_last_ticket;
  logic [15:0] ai_isl_last_status;
  logic        ai_isl_has_completion;
  logic        ai_isl_retired_valid;
  // island DMA-write invalidations -> cluster CMO engine writer port
  logic        ai_dma_inval_valid, ai_dma_inval_ready, ai_dma_inval_done;
  logic [63:0] ai_dma_inval_addr;
  logic [31:0] ai_isl_retired_ticket;
  logic        ai_irq;
  logic        apu_irq;
`ifndef G6LC_APU
  assign apu_irq = 1'b0;
`endif

`ifdef G6LC_AI_TB_BENCH_SKU
  // Bench SKU island config (module scope: constant functions may not live under
  // a generate). Island-only: VaTurboEn for operand residency, IslandFpEn for
  // 4-byte operand banks. The core-side G6LCCfg.AiCfg is untouched.
  function automatic config_pkg::ai_cfg_t ai_cfg_bench_sku();
    config_pkg::ai_cfg_t c = G6LCCfg.AiCfg;
    c.VaTurboEn  = 1'b1;
    c.IslandFpEn = 1'b1;
    return c;
  endfunction
  localparam config_pkg::ai_cfg_t AiCfgBenchSku = ai_cfg_bench_sku();
`endif
  if (G6LCCfg.AiCfg.MatrixEn) begin : gen_ai_island
    logic         ai_penable, ai_pwrite, ai_psel, ai_pready, ai_pslverr;
    logic [31:0]  ai_paddr, ai_pwdata, ai_prdata;

    axi2apb_64_32 #(
        .AXI4_ADDRESS_WIDTH ( AXI_ADDRESS_WIDTH            ),
        .AXI4_RDATA_WIDTH   ( AXI_DATA_WIDTH               ),
        .AXI4_WDATA_WIDTH   ( AXI_DATA_WIDTH               ),
        .AXI4_ID_WIDTH      ( g6lc_axi_soc::IdWidthSlave ),
        .AXI4_USER_WIDTH    ( AXI_USER_WIDTH               ),
        .BUFF_DEPTH_SLAVE   ( 2                            ),
        .APB_ADDR_WIDTH     ( 32                           )
    ) i_axi2apb_ai_island (
        .ACLK      ( clk_i                          ),
        .ARESETn   ( ndmreset_n                     ),
        .test_en_i ( test_en                        ),
        .AWID_i    ( master[g6lc_soc::GPIO].aw_id     ),
        .AWADDR_i  ( master[g6lc_soc::GPIO].aw_addr   ),
        .AWLEN_i   ( master[g6lc_soc::GPIO].aw_len    ),
        .AWSIZE_i  ( master[g6lc_soc::GPIO].aw_size   ),
        .AWBURST_i ( master[g6lc_soc::GPIO].aw_burst  ),
        .AWLOCK_i  ( master[g6lc_soc::GPIO].aw_lock   ),
        .AWCACHE_i ( master[g6lc_soc::GPIO].aw_cache  ),
        .AWPROT_i  ( master[g6lc_soc::GPIO].aw_prot   ),
        .AWREGION_i( master[g6lc_soc::GPIO].aw_region ),
        .AWUSER_i  ( master[g6lc_soc::GPIO].aw_user   ),
        .AWQOS_i   ( master[g6lc_soc::GPIO].aw_qos    ),
        .AWVALID_i ( master[g6lc_soc::GPIO].aw_valid  ),
        .AWREADY_o ( master[g6lc_soc::GPIO].aw_ready  ),
        .WDATA_i   ( master[g6lc_soc::GPIO].w_data    ),
        .WSTRB_i   ( master[g6lc_soc::GPIO].w_strb    ),
        .WLAST_i   ( master[g6lc_soc::GPIO].w_last    ),
        .WUSER_i   ( master[g6lc_soc::GPIO].w_user    ),
        .WVALID_i  ( master[g6lc_soc::GPIO].w_valid   ),
        .WREADY_o  ( master[g6lc_soc::GPIO].w_ready   ),
        .BID_o     ( master[g6lc_soc::GPIO].b_id      ),
        .BRESP_o   ( master[g6lc_soc::GPIO].b_resp    ),
        .BVALID_o  ( master[g6lc_soc::GPIO].b_valid   ),
        .BUSER_o   ( master[g6lc_soc::GPIO].b_user    ),
        .BREADY_i  ( master[g6lc_soc::GPIO].b_ready   ),
        .ARID_i    ( master[g6lc_soc::GPIO].ar_id     ),
        .ARADDR_i  ( master[g6lc_soc::GPIO].ar_addr   ),
        .ARLEN_i   ( master[g6lc_soc::GPIO].ar_len    ),
        .ARSIZE_i  ( master[g6lc_soc::GPIO].ar_size   ),
        .ARBURST_i ( master[g6lc_soc::GPIO].ar_burst  ),
        .ARLOCK_i  ( master[g6lc_soc::GPIO].ar_lock   ),
        .ARCACHE_i ( master[g6lc_soc::GPIO].ar_cache  ),
        .ARPROT_i  ( master[g6lc_soc::GPIO].ar_prot   ),
        .ARREGION_i( master[g6lc_soc::GPIO].ar_region ),
        .ARUSER_i  ( master[g6lc_soc::GPIO].ar_user   ),
        .ARQOS_i   ( master[g6lc_soc::GPIO].ar_qos    ),
        .ARVALID_i ( master[g6lc_soc::GPIO].ar_valid  ),
        .ARREADY_o ( master[g6lc_soc::GPIO].ar_ready  ),
        .RID_o     ( master[g6lc_soc::GPIO].r_id      ),
        .RDATA_o   ( master[g6lc_soc::GPIO].r_data    ),
        .RRESP_o   ( master[g6lc_soc::GPIO].r_resp    ),
        .RLAST_o   ( master[g6lc_soc::GPIO].r_last    ),
        .RUSER_o   ( master[g6lc_soc::GPIO].r_user    ),
        .RVALID_o  ( master[g6lc_soc::GPIO].r_valid   ),
        .RREADY_i  ( master[g6lc_soc::GPIO].r_ready   ),
        .PENABLE   ( ai_penable ),
        .PWRITE    ( ai_pwrite  ),
        .PADDR     ( ai_paddr   ),
        .PSEL      ( ai_psel    ),
        .PWDATA    ( ai_pwdata  ),
        .PRDATA    ( ai_prdata  ),
        .PREADY    ( ai_pready  ),
        .PSLVERR   ( ai_pslverr )
    );

`ifdef G6LC_AI_DRAM_ISLAND_PORT
    assign ai_dma_req  = '0;
    assign ai_dma_resp = '0;
`endif
    g6lc_ai_island_apb #(
        .IslandCfg      ( AiIslandCfg ),
        .EnableDmaFetch ( 1'b1 ),
        // The cluster arbitrates every core's ai.enq onto this one sideband, so
        // the island owns the ticket stream (a lone core proposes the same values).
        .SbTicketAlloc  ( 1'b1 ),
`ifdef G6LC_AI_DRAM_ISLAND_PORT
        .AxiDataWidth   ( AI_ISLAND_DATA_W ),
        .axi_req_t      ( aiw_req_t ),
        .axi_resp_t     ( aiw_resp_t ),
`else
        .AxiDataWidth   ( AXI_DATA_WIDTH ),
        .axi_req_t      ( g6lc_axi::req_t ),
        .axi_resp_t     ( g6lc_axi::resp_t ),
`endif
        .AxiIdWidth     ( g6lc_axi_soc::IdWidth ),
        // `+define+G6LC_AI_TB_OVERGRANT` advertises BF16 the PE cannot execute, so the
        // grant-subset-of-datapath guard in g6lc_ai_island_top can be shown to FIRE. Kept
        // here rather than as an `ifdef` inside the config package: two conditional
        // declarations of one localparam make the value unreadable to anything that parses
        // the package without evaluating macros, and the emulator's capability ingest is
        // exactly such a reader. The package states one design; the testbench overrides.
`ifdef G6LC_AI_TB_OVERGRANT
        .AiCfg          ( G6LCCfg.AiCfg ),
        .DtypeMask      ( g6lc_ai_island_cfg_pkg::AiIslandDtypeMaskOvergrant )
`elsif G6LC_AI_TB_BENCH_SKU
        // Bench SKU: the island alone gets VaTurboEn (exact operand residency via
        // FLAG_REUSE_A/B) and IslandFpEn (4-byte operand banks) with every executable
        // format granted, so `verif/regress/ai-matrix-veri.sh AI_MATRIX_BENCH=1`
        // can run the [op x format x shape x residency x path] matrix on one model.
        // The core-side ai_cfg (T0 formats, check_cfg) is untouched; this is a
        // testbench parameter like the overgrant control, not a package value.
        .AiCfg          ( AiCfgBenchSku ),
        .DtypeMask      ( g6lc_ai_island_cfg_pkg::AiIslandDtypeMaskBench )
`else
        // The island's plane follows the core package (IslandFpEn selects the
        // 4-byte operand banks and the float dot; VaTurboEn the residency keys).
        // Until 2026-09-30 this port was left at its AiCfgOff default, so a
        // package that enabled IslandFpEn still built the integer strip here.
        .AiCfg          ( G6LCCfg.AiCfg ),
        .DtypeMask      ( g6lc_ai_island_cfg_pkg::AiIslandDtypeMask )
`endif
    ) i_ai_island (
        .clk_i     ( clk_i      ),
        .rst_ni    ( core_rst_n ),
        .testmode_i( test_en    ),
        .psel_i    ( ai_psel    ),
        .penable_i ( ai_penable ),
        .pwrite_i  ( ai_pwrite  ),
        .paddr_i   ( ai_paddr   ),
        .pwdata_i  ( ai_pwdata  ),
        .prdata_o  ( ai_prdata  ),
        .pready_o  ( ai_pready  ),
        .pslverr_o ( ai_pslverr ),
        .irq_o     ( ai_irq     ),
        .sb_enq_valid_i      ( ai_sb_enq              ),
        .sb_enq_ready_o      ( ai_sb_enq_ready        ),
        .sb_qid_i            ( ai_sb_qid              ),
        .sb_ticket_i         ( ai_sb_ticket           ),
        .sb_desc_ptr_i       ( ai_sb_desc_ptr         ),
        .sb_last_ticket_o    ( ai_isl_last_ticket     ),
        .sb_last_status_o    ( ai_isl_last_status     ),
        .sb_has_completion_o ( ai_isl_has_completion  ),
        .sb_retired_valid_o  ( ai_isl_retired_valid   ),
        .sb_retired_ticket_o ( ai_isl_retired_ticket  ),
        .sb_enq_ticket_o     ( ai_sb_enq_ticket       ),
        .dma_inval_valid_o   ( ai_dma_inval_valid     ),
        .dma_inval_addr_o    ( ai_dma_inval_addr      ),
        .dma_inval_ready_i   ( ai_dma_inval_ready     ),
        .dma_inval_done_i    ( ai_dma_inval_done      ),
`ifdef G6LC_AI_DRAM_ISLAND_PORT
        .axi_dma_req_o       ( ai_dma_wide_req        ),
        .axi_dma_resp_i      ( ai_dma_wide_resp       ),
`else
        .axi_dma_req_o       ( ai_dma_req             ),
        .axi_dma_resp_i      ( ai_dma_resp            ),
`endif
        .dram_init_done_i    ( dram_init_done         ),
        .ch_r_beats_i        ( dram_ch_r_beats        ),
        .ch_w_beats_i        ( dram_ch_w_beats        )
    );
    assign ai_isl_attached = 1'b1;
  end else begin : gen_gpio_err
    assign ai_irq = 1'b0;
    assign ai_isl_last_ticket = '0;
    assign ai_isl_last_status = '0;
    assign ai_sb_enq_ready = 1'b1;
    assign ai_isl_attached = 1'b0;
    assign ai_dma_req = '0;
`ifdef G6LC_AI_DRAM_ISLAND_PORT
    assign ai_dma_wide_req = '0;
    assign ai_dma_resp = '0;
`endif
    assign ai_isl_has_completion = 1'b0;
    assign ai_isl_retired_valid  = 1'b0;
    assign ai_isl_retired_ticket = '0;
    assign ai_dma_inval_valid    = 1'b0;
    assign ai_dma_inval_addr     = '0;
    assign ai_sb_enq_ticket      = '0;
    g6lc_axi_soc::req_slv_t  gpio_req;
    g6lc_axi_soc::resp_slv_t gpio_resp;
    `AXI_ASSIGN_TO_REQ(gpio_req, master[g6lc_soc::GPIO])
    `AXI_ASSIGN_FROM_RESP(master[g6lc_soc::GPIO], gpio_resp)
    axi_err_slv #(
      .AxiIdWidth ( g6lc_axi_soc::IdWidthSlave ),
      .req_t      ( g6lc_axi_soc::req_slv_t    ),
      .resp_t     ( g6lc_axi_soc::resp_slv_t   )
    ) i_gpio_err_slv (
      .clk_i      ( clk_i      ),
      .rst_ni     ( ndmreset_n ),
      .test_i     ( test_en    ),
      .slv_req_i  ( gpio_req   ),
      .slv_resp_o ( gpio_resp  )
    );
  end


  // ------------------------------
  // Memory + Exclusive Access
  // ------------------------------
  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) dram();

  // Exclusive-monitor outstanding. Live cookie keeps pulp axi_riscv_atomics_wrap
  // (1 AR + 1 AW). S4/CLASS1/SIM_CHANS uses g6lc_axi_atomics_wrap so HPDCACHE
  // split-ID LDEX/STEX still match (address-only); LR/SC still snoops stores.
  // Instance name stays i_axi_riscv_atomics (TB probes).
  localparam int unsigned DRAM_AW_OUT =
      g6lc_ai_island_cfg_pkg::dram_aw_out(AiIslandCfg);

`ifdef G6LC_AI_DRAM_TIMING
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_CLASS1
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_CHANS_2
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_CHANS_4
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_CHANS_8
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_SIM_CHANS_2
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_SIM_CHANS_4
  `define G6LC_AI_EXCL_MULTI
`endif
`ifdef G6LC_AI_DRAM_SIM_CHANS_8
  `define G6LC_AI_EXCL_MULTI
`endif

  // Exclusive-monitor selection. HPDCACHE issues LR/SC as LDEX/STEX on split
  // AXI IDs (separate read/write id spaces), so the ID-keyed pulp axi_res_tbl
  // cannot correlate a reservation to its SC â a reservation set under the LR's
  // read id is invisible to the SC's write-id check, and coincidental id
  // collisions let SCs succeed on a stale base (lost updates; rfix131a
  // hyp8_smp_lrsc f_lrsc). g6lc_axi_lrsc keys reservations by address and needs
  // no hart id. Use it whenever >1 software hart can hold a reservation
  // concurrently (NR_HARTS>1) or a DRAM-channel config already forces it
  // (G6LC_AI_EXCL_MULTI). Single-hart non-channel configs keep the pulp wrap.
`ifdef G6LC_AI_EXCL_MULTI
  localparam bit EXCL_ADDR_KEYED = 1'b1;
`else
  localparam bit EXCL_ADDR_KEYED = (NR_HARTS > 1) || STORAMIC_CKPT;
`endif
  // SIM_CHANS keeps island MaxAROut=2 so dram_aw_out=1 (cookie identity).
  // g6lc wrap + AMOS deadlock an AMO at 1 write slot; S4/CLASS1 already
  // pass 8. Do not change cookie pulp DRAM_AW_OUT.
  localparam int unsigned DRAM_EXCL_AW =
      (DRAM_AW_OUT < unsigned'(2)) ? unsigned'(8) : DRAM_AW_OUT;

  if (EXCL_ADDR_KEYED) begin : gen_excl_addr
    g6lc_axi_atomics_wrap #(
      .AXI_ADDR_WIDTH     ( AXI_ADDRESS_WIDTH            ),
      .AXI_DATA_WIDTH     ( AXI_DATA_WIDTH               ),
      .AXI_ID_WIDTH       ( g6lc_axi_soc::IdWidthSlave ),
      .AXI_USER_WIDTH     ( AXI_USER_WIDTH               ),
      .AXI_MAX_WRITE_TXNS ( DRAM_EXCL_AW ),
      .RISCV_WORD_WIDTH   ( 64 ),
      // One reservation per software hart. A single global reservation livelocks
      // two harts contending on *different* addresses (g6lc_axi_lrsc header), so
      // this is sized from the SoC's own hart count rather than left at a
      // default. NR_HARTS = NR_CORES x NrHarts.
      //
      // `+define+G6LC_AI_LRSC_SINGLE_RES` forces the pre-fix depth of 1. It
      // exists so the disjoint LR/SC gate can be shown to FAIL on the old
      // behaviour: a test that has never failed is not an oracle, and the
      // same-address snoop gate cannot distinguish the two designs. Keep it --
      // rediscovering this negative costs a full harness rebuild.
`ifdef G6LC_AI_LRSC_SINGLE_RES
      .NRes               ( 1 )
`else
      .NRes               ( (NR_HARTS < 1) ? 1 : NR_HARTS )
`endif
    ) i_axi_riscv_atomics (
      .clk_i,
      .rst_ni    ( ndmreset_n               ),
      .res_clr_i ( ckpt_res_clr             ),
      .slv       ( master[g6lc_soc::DRAM]   ),
      .mst       ( dram                     )
    );
  end else begin : gen_excl_pulp
    axi_riscv_atomics_wrap #(
      .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
      .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
      .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
      .AXI_USER_WIDTH ( AXI_USER_WIDTH               ),
      .AXI_MAX_WRITE_TXNS ( DRAM_AW_OUT ),
      .RISCV_WORD_WIDTH   ( 64 )
    ) i_axi_riscv_atomics (
      .clk_i,
      .rst_ni ( ndmreset_n               ),
      .slv    ( master[g6lc_soc::DRAM] ),
      .mst    ( dram                     )
    );
  end

  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) dram_delayed();

  axi_delayer_intf #(
    .AXI_ID_WIDTH        ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_ADDR_WIDTH      ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH      ( AXI_DATA_WIDTH               ),
    .AXI_USER_WIDTH      ( AXI_USER_WIDTH               ),
    .STALL_RANDOM_INPUT  ( StallRandomInput             ),
    .STALL_RANDOM_OUTPUT ( StallRandomOutput            ),
    .FIXED_DELAY_INPUT   ( 0                            ),
    .FIXED_DELAY_OUTPUT  ( 0                            )
  ) i_axi_delayer (
    .clk_i  ( clk_i        ),
    .rst_ni ( ndmreset_n   ),
    .slv    ( dram         ),
    .mst    ( dram_delayed )
  );

  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) dram_lat();

  // Memory-latency instrument (see module header): the delayer's stream_delay
  // is single-slot per-handshake and its counter truncates at 4 bits, so it
  // could not model access latency. DramLatency==0 is a pure-wire bypass.
  g6lc_tb_dram_latency #(
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               ),
    .Latency        ( DramLatency                  ),
    .Depth          ( 32                           )
  ) i_dram_latency (
    .clk_i  ( clk_i        ),
    .rst_ni ( ndmreset_n   ),
    .slv    ( dram_delayed ),
    .mst    ( dram_lat     )
  );

  // SoC DRAM slave. Class/channels/shift come from AiIslandCfg (same as the
  // island APB). Class 1 is +define+G6LC_AI_DRAM_CLASS1+G6LC_HAVE_LITEDRAM.
  // G6LC_AI_DRAM_ISLAND_PORT peels the island DMA off xbar slave[2] and joins
  // it above this slave. Unset, dram_lat is the only ingress (identity).
`ifdef G6LC_AI_DRAM_ISLAND_PORT
  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) join_cl ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AI_ISLAND_DATA_W             ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH               )
  ) join_is ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH                ),
    .AXI_DATA_WIDTH ( AI_DRAM_CH_W                     ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave + 1 ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH                   )
  ) join_mst ();

  `AXI_ASSIGN(join_cl, dram_lat)

  localparam int unsigned AI_DMA_ID_PAD =
      g6lc_axi_soc::IdWidthSlave - g6lc_axi::IdWidth;
  assign join_is.aw_id     = { {AI_DMA_ID_PAD{1'b0}}, ai_dma_wide_req.aw.id };
  assign join_is.aw_addr   = ai_dma_wide_req.aw.addr;
  assign join_is.aw_len    = ai_dma_wide_req.aw.len;
  assign join_is.aw_size   = ai_dma_wide_req.aw.size;
  assign join_is.aw_burst  = ai_dma_wide_req.aw.burst;
  assign join_is.aw_lock   = ai_dma_wide_req.aw.lock;
  assign join_is.aw_cache  = ai_dma_wide_req.aw.cache;
  assign join_is.aw_prot   = ai_dma_wide_req.aw.prot;
  assign join_is.aw_qos    = ai_dma_wide_req.aw.qos;
  assign join_is.aw_region = ai_dma_wide_req.aw.region;
  assign join_is.aw_atop   = ai_dma_wide_req.aw.atop;
  assign join_is.aw_user   = ai_dma_wide_req.aw.user;
  assign join_is.aw_valid  = ai_dma_wide_req.aw_valid;
  assign join_is.w_data    = ai_dma_wide_req.w.data;
  assign join_is.w_strb    = ai_dma_wide_req.w.strb;
  assign join_is.w_last    = ai_dma_wide_req.w.last;
  assign join_is.w_user    = ai_dma_wide_req.w.user;
  assign join_is.w_valid   = ai_dma_wide_req.w_valid;
  assign join_is.b_ready   = ai_dma_wide_req.b_ready;
  assign join_is.ar_id     = { {AI_DMA_ID_PAD{1'b0}}, ai_dma_wide_req.ar.id };
  assign join_is.ar_addr   = ai_dma_wide_req.ar.addr;
  assign join_is.ar_len    = ai_dma_wide_req.ar.len;
  assign join_is.ar_size   = ai_dma_wide_req.ar.size;
  assign join_is.ar_burst  = ai_dma_wide_req.ar.burst;
  assign join_is.ar_lock   = ai_dma_wide_req.ar.lock;
  assign join_is.ar_cache  = ai_dma_wide_req.ar.cache;
  assign join_is.ar_prot   = ai_dma_wide_req.ar.prot;
  assign join_is.ar_qos    = ai_dma_wide_req.ar.qos;
  assign join_is.ar_region = ai_dma_wide_req.ar.region;
  assign join_is.ar_user   = ai_dma_wide_req.ar.user;
  assign join_is.ar_valid  = ai_dma_wide_req.ar_valid;
  assign join_is.r_ready   = ai_dma_wide_req.r_ready;
  assign ai_dma_wide_resp.aw_ready = join_is.aw_ready;
  assign ai_dma_wide_resp.ar_ready = join_is.ar_ready;
  assign ai_dma_wide_resp.w_ready  = join_is.w_ready;
  assign ai_dma_wide_resp.b_valid  = join_is.b_valid;
  assign ai_dma_wide_resp.b.id     = g6lc_axi::id_t'(join_is.b_id);
  assign ai_dma_wide_resp.b.resp   = join_is.b_resp;
  assign ai_dma_wide_resp.b.user   = join_is.b_user;
  assign ai_dma_wide_resp.r_valid  = join_is.r_valid;
  assign ai_dma_wide_resp.r.id     = g6lc_axi::id_t'(join_is.r_id);
  assign ai_dma_wide_resp.r.data   = join_is.r_data;
  assign ai_dma_wide_resp.r.resp   = join_is.r_resp;
  assign ai_dma_wide_resp.r.last   = join_is.r_last;
  assign ai_dma_wide_resp.r.user   = join_is.r_user;

  g6lc_ai_dram_join #(
      .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
      .AXI_DATA_WIDTH ( AI_DRAM_CH_W                 ),
      .CLUSTER_DATA_WIDTH ( AXI_DATA_WIDTH           ),
      .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
      .AXI_USER_WIDTH ( AXI_USER_WIDTH               ),
      .ISLAND_DATA_WIDTH ( AI_ISLAND_DATA_W          ),
      .MAX_AR_OUT     ( AiIslandCfg.MaxAROut         ),
      .DRAM_BASE      ( g6lc_soc::DRAMBase         ),
      .DRAM_BYTES     ( g6lc_soc::DRAMLength       )
  ) i_dram_join (
      .clk_i       ( clk_i          ),
      .rst_ni      ( ndmreset_n     ),
      .testmode_i  ( test_en        ),
      .init_done_i ( dram_init_done ),
      .cluster     ( join_cl        ),
      .island      ( join_is        ),
      .master      ( join_mst       )
  );
`endif
`ifdef G6LC_STORAMIC_CKPT
  // ==========================================================================
  // Native Storamic Checkpoint Composition (C3-C6 + W0-W2 + hyp8 OoO W4)
  // ==========================================================================
`ifdef G6LC_STORAMIC_CKPT_RSP
  localparam int unsigned STORAMIC_CKPT_RSP = `G6LC_STORAMIC_CKPT_RSP;
`else
  localparam int unsigned STORAMIC_CKPT_RSP = 0;
`endif
  localparam longint unsigned STORAMIC_CKPT_BYTES = 64'(STORAMIC_CKPT_WORDS) * 64'd8;
  localparam longint unsigned STORAMIC_CKPT_FLASH =
      ((64'd2 * STORAMIC_CKPT_BYTES + 64'd128 + 64'd511) / 64'd512) * 64'd512 + 64'd4096;
  // int unsigned cannot represent words*256 for a full 256 MiB boot-memory
  // window. Saturate rather than wrap: the largest representable timeout is
  // still far above the legal 32-cycle/word minimum.
  localparam int unsigned STORAMIC_CKPT_TIMEOUT =
      (64'(STORAMIC_CKPT_WORDS) * 64'd256 > 64'hffff_ffff)
          ? 32'hffff_ffff
          : int'(64'(STORAMIC_CKPT_WORDS) * 64'd256);
`ifdef G6LC_STORAMIC_CKPT_NO_BOOT_CLEAR
  localparam bit STORAMIC_CKPT_BOOT_POWER_CUT = 1'b0;
`else
  localparam bit STORAMIC_CKPT_BOOT_POWER_CUT = 1'b1;
`endif

  g6lc_storamic_soc_cfg_pkg::ckpt_plat_in_t  ckpt_in;
  g6lc_storamic_soc_cfg_pkg::ckpt_plat_out_t ckpt_out;

  localparam int unsigned CkptSwapCycles = 256;
  localparam int unsigned CkptCycleCut = 16;
  localparam int unsigned CkptCycleRst = 16;
  logic [8:0] ckpt_swap_cnt_q;
  logic [5:0] ckpt_cycle_cnt_q;
  logic       ckpt_cycle_cut;
  assign ckpt_cycle_cut = ckpt_cycle_cnt_q > 6'(CkptCycleRst);
  assign ckpt_cycle_rst = ckpt_cycle_cnt_q != '0 && !ckpt_cycle_cut;
  logic ckpt_presence_q, ckpt_pgood_q, ckpt_desc_alt_q, ckpt_fault_clear_q;
  logic ckpt_trig_hit;
  logic [63:0] ckpt_trig_addr;
  assign ckpt_trig_hit = gen_storamic_ctrl.storamic_axi_req.aw_valid &&
                         gen_storamic_ctrl.storamic_axi_resp.aw_ready;
  assign ckpt_trig_addr = gen_storamic_ctrl.storamic_axi_req.aw.addr;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ckpt_presence_q <= 1'b1;
      ckpt_pgood_q <= 1'b1;
      ckpt_desc_alt_q <= 1'b0;
      ckpt_fault_clear_q <= 1'b0;
      ckpt_swap_cnt_q <= '0;
      ckpt_cycle_cnt_q <= '0;
    end else begin
      ckpt_fault_clear_q <= 1'b0;
      if (ckpt_cycle_cnt_q != '0) ckpt_cycle_cnt_q <= ckpt_cycle_cnt_q - 6'd1;
      if (ckpt_swap_cnt_q != '0) begin
        ckpt_swap_cnt_q <= ckpt_swap_cnt_q - 9'd1;
        if (ckpt_swap_cnt_q == 9'(CkptSwapCycles / 2)) ckpt_fault_clear_q <= 1'b1;
        if (ckpt_swap_cnt_q == 9'd1) ckpt_presence_q <= 1'b1;
      end
      if (ckpt_trig_hit) begin
        unique case (ckpt_trig_addr)
          g6lc_soc::StoramicBase + 64'h3040: ckpt_presence_q <= 1'b0;
          g6lc_soc::StoramicBase + 64'h3048: ckpt_presence_q <= 1'b1;
          g6lc_soc::StoramicBase + 64'h3050: ckpt_pgood_q <= 1'b0;
          g6lc_soc::StoramicBase + 64'h3058: ckpt_pgood_q <= 1'b1;
          g6lc_soc::StoramicBase + 64'h3060: ckpt_desc_alt_q <= 1'b1;
          g6lc_soc::StoramicBase + 64'h3068: ckpt_fault_clear_q <= 1'b1;
          g6lc_soc::StoramicBase + 64'h3078:
            ckpt_cycle_cnt_q <= 6'(CkptCycleCut + CkptCycleRst);
          g6lc_soc::StoramicBase + 64'h3070: begin
            ckpt_presence_q <= 1'b0;
            ckpt_desc_alt_q <= 1'b1;
            ckpt_swap_cnt_q <= 9'(CkptSwapCycles);
          end
          default: ;
        endcase
      end
    end
  end

  logic        ckpt_ndm_q;
  logic [31:0] ckpt_reset_generation_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ckpt_ndm_q <= 1'b0;
      ckpt_reset_generation_q <= '0;
    end else begin
      ckpt_ndm_q <= ndmreset_n;
      if (ckpt_ndm_q && !ndmreset_n && ckpt_reset_generation_q != '1)
        ckpt_reset_generation_q <= ckpt_reset_generation_q + 32'd1;
    end
  end

  logic ckpt_virtio_paused, ckpt_any_error, ckpt_res_clr_seen_q;
  assign ckpt_virtio_paused = ckpt_virtio_quiesced && ckpt_virtio_ctrl_quiesced;
  assign ckpt_any_error = ckpt_cpu_err || ckpt_virtio_qerr;
  assign ckpt_res_clr = ckpt_cpu_paused;
  always_ff @(posedge clk_i or negedge ndmreset_n) begin
    if (!ndmreset_n) ckpt_res_clr_seen_q <= 1'b0;
    else ckpt_res_clr_seen_q <= ckpt_cpu_paused;
  end

  logic [4:0]   ckpt_providers;
  logic         ckpt_present, ckpt_identity_valid, ckpt_protection_ok;
  logic [159:0] ckpt_module_id;
  logic [31:0]  ckpt_mapping_generation, ckpt_reset_generation;
  logic         ckpt_update_valid;
  logic [31:0]  ckpt_update_policy;
  g6lc_storamic_native_providers #(
    .ModelBytes(64'(STORAMIC_CKPT_BYTES)),
    .RawFlashBytes(64'(STORAMIC_CKPT_FLASH)),
    .ResyncCapable(1'b1)
  ) i_ckpt_providers (
    .clk_i, .rst_ni(ndmreset_n), .testmode_i(test_en),
    .presence_i(ckpt_presence_q), .power_good_i(ckpt_pgood_q),
    .quiesce_req_i(1'b0),
    .drain_i(ckpt_cpu_paused && ckpt_dbg_closed && ckpt_virtio_paused),
    .fault_clear_i(ckpt_fault_clear_q),
    .desc_alt_i(ckpt_desc_alt_q),
    .reset_generation_i(ckpt_reset_generation_q),
    .txn_policy_ok_i(!ckpt_any_error),
    .pause_error_i(ckpt_any_error),
    .update_ready_i(ckpt_out.update_ready),
    .providers_ready_o(ckpt_providers),
    .present_o(ckpt_present), .identity_valid_o(ckpt_identity_valid),
    .protection_ok_o(ckpt_protection_ok), .module_id_o(ckpt_module_id),
    .mapping_generation_o(ckpt_mapping_generation),
    .reset_generation_o(ckpt_reset_generation),
    .update_valid_o(ckpt_update_valid), .update_policy_o(ckpt_update_policy)
  );

  always_comb begin
    ckpt_in = '0;
    ckpt_in.providers_ready    = ckpt_providers;
    ckpt_in.present            = ckpt_present;
    ckpt_in.identity_valid     = ckpt_identity_valid;
    ckpt_in.protection_ok      = ckpt_protection_ok;
    ckpt_in.power_cut          = storamic_power_cut || ckpt_cycle_cut;
    ckpt_in.module_id          = ckpt_module_id;
    ckpt_in.mapping_generation = ckpt_mapping_generation;
    ckpt_in.reset_generation   = ckpt_reset_generation;
    ckpt_in.update_valid       = ckpt_update_valid;
    ckpt_in.update_policy      = ckpt_update_policy;
    ckpt_in.producer_paused    = {ckpt_virtio_paused, ckpt_dbg_closed, ckpt_cpu_paused};
    ckpt_in.producer_error     = {ckpt_virtio_qerr, 1'b0, ckpt_cpu_err};
    ckpt_in.ingress_hold       = {ckpt_virtio_inflight || ckpt_dma_inflight,
                                  ckpt_dbg_inflight, ckpt_cpu_inflight};
    ckpt_in.route_hold         = storamic_policy_hold;
    ckpt_in.maintenance_hold   = 1'b0;
    ckpt_in.service_enable     = storamic_service_enable;
    ckpt_in.aw_authorized      = storamic_aw_authorized;
    ckpt_in.ar_authorized      = storamic_ar_authorized;
    ckpt_in.restore_resume_safe = ckpt_cpu_paused && ckpt_dbg_closed &&
                                  ckpt_virtio_paused && ckpt_res_clr_seen_q &&
                                  !ckpt_any_error;
  end

  assign ckpt_pause_req = ckpt_out.pause_req;
  assign ckpt_policy_ready = ckpt_out.policy_ready;
  assign ckpt_policy_epoch = ckpt_out.policy_epoch;
  assign storamic_ckpt_boot_ready = ckpt_out.boot_ready;
  assign dram_ch_r_beats = '0;
  assign dram_ch_w_beats = '0;

  g6lc_storamic_attach #(
    .Enable(1'b1), .CheckpointRequested(1'b1), .NativeBound(1'b1),
    .CkptBootRecovery(1'b1),
    .DramClass(AiIslandCfg.DramClass), .NrChannels(AiIslandCfg.DramChannels),
    .IdWidth(g6lc_axi_soc::IdWidthSlave), .AddrWidth(AXI_ADDRESS_WIDTH),
    .DataWidth(AXI_DATA_WIDTH), .UserWidth(AXI_USER_WIDTH),
    .ModelBase(g6lc_soc::DRAMBase), .ModelWords(STORAMIC_CKPT_WORDS),
    .CkptRawFlashBytes(STORAMIC_CKPT_FLASH), .CkptRspCycles(STORAMIC_CKPT_RSP),
    .CkptTimeoutCycles(STORAMIC_CKPT_TIMEOUT),
    .CkptBootPowerCut(STORAMIC_CKPT_BOOT_POWER_CUT)
  ) i_ckpt_attach (
    .clk_i, .rst_ni(ndmreset_n), .testmode_i(test_en),
    .slave(dram_lat),
    .ctrl_req_i(storamic_ctrl_req), .ctrl_resp_o(storamic_ctrl_resp),
    .irq_o(storamic_irq),
    .init_done_o(dram_init_done), .service_ready_o(dram_service_ready),
    .power_cut_i(1'b0), .save_i(1'b0), .restore_i(1'b0),
    .save_busy_o(), .restore_done_o(),
    .ckpt_plat_in_i(ckpt_in), .ckpt_plat_out_o(ckpt_out)
  );

  // Modified 2026 Etienne Cimon: simulation-only Storamic media exchange.
`ifdef G6LC_STORAMIC_MEDIA
  `define G6LC_MEDIA_DUT i_ckpt_attach.gen_native_ckpt.i_native_ckpt.endpoint.gen_model.media
  `include "g6lc_storamic_media.svh"
  `undef G6LC_MEDIA_DUT
`endif
  // pragma translate_off
  int unsigned ckpt_pause_count, ckpt_release_count, ckpt_done_count;
  int unsigned ckpt_error_count, ckpt_refuse_count, ckpt_issue_count;
  logic ckpt_paused_d, ckpt_pause_req_d;
  int unsigned ckpt_vio_busy_pauses;
  logic        ckpt_llc_inval_done, ckpt_llc_idle, ckpt_l2_hit, ckpt_l3_hit;
  int unsigned ckpt_llc_invals, ckpt_l2_hits, ckpt_l3_hits;
  logic [3:0] ckpt_phase_d;
  logic ckpt_locked_d, ckpt_init_d;
  bit ckpt_trace_en;
  initial ckpt_trace_en = $test$plusargs("storamic_ckpt_trace");
  task automatic ckpt_state_line(input string tag);
    $display("STORAMIC_CKPT_STATE %s t=%0t initialized=%0d locked=%0d busy=%0d phase=%0d valid=%0d generation=%0d policy_ready=%0d policy_epoch=%0d providers=%02h present=%0d paused=%03b errors=%03b map_gen=%0d reset_gen=%0d pauses=%0d releases=%0d issue=%0d done=%0d error=%0d refuse=%0d rec_active=%0d rec_failed=%0d vio_busy_pauses=%0d llc_invals=%0d l2_hits=%0d l3_hits=%0d",
             tag, $time, ckpt_out.initialized, ckpt_out.recovery_locked,
             ckpt_out.busy, ckpt_out.phase, ckpt_out.checkpoint_valid,
             ckpt_out.checkpoint_generation, ckpt_out.policy_ready,
             ckpt_out.policy_epoch, ckpt_providers, ckpt_present,
             ckpt_in.producer_paused, ckpt_in.producer_error,
             ckpt_mapping_generation, ckpt_reset_generation,
             ckpt_pause_count, ckpt_release_count, ckpt_issue_count,
             ckpt_done_count, ckpt_error_count, ckpt_refuse_count,
             ckpt_out.recovery_active, ckpt_out.recovery_failed,
             ckpt_vio_busy_pauses, ckpt_llc_invals, ckpt_l2_hits, ckpt_l3_hits);
  endtask
  always_ff @(posedge clk_i) begin
    if (!ndmreset_n) begin
      ckpt_paused_d <= 1'b0;
      ckpt_pause_req_d <= 1'b1;
      ckpt_phase_d <= '0;
      ckpt_locked_d <= 1'b0;
      ckpt_init_d <= 1'b0;
    end else begin
      ckpt_paused_d <= ckpt_cpu_paused;
      ckpt_pause_req_d <= ckpt_pause_req;
      if (ckpt_pause_req && !ckpt_pause_req_d &&
          (ckpt_virtio_inflight || ckpt_dma_inflight))
        ckpt_vio_busy_pauses <= ckpt_vio_busy_pauses + 1;
      if (ckpt_llc_inval_done) ckpt_llc_invals <= ckpt_llc_invals + 1;
      if (ckpt_l2_hit) ckpt_l2_hits <= ckpt_l2_hits + 1;
      if (ckpt_l3_hit) ckpt_l3_hits <= ckpt_l3_hits + 1;
      ckpt_phase_d <= ckpt_out.phase;
      ckpt_locked_d <= ckpt_out.recovery_locked;
      ckpt_init_d <= ckpt_out.initialized;
      if (ckpt_cpu_paused && !ckpt_paused_d) ckpt_pause_count <= ckpt_pause_count + 1;
      if (!ckpt_cpu_paused && ckpt_paused_d) ckpt_release_count <= ckpt_release_count + 1;
      if (ckpt_out.events.issue) ckpt_issue_count <= ckpt_issue_count + 1;
      if (ckpt_out.events.done) ckpt_done_count <= ckpt_done_count + 1;
      if (ckpt_out.events.error) ckpt_error_count <= ckpt_error_count + 1;
      if (ckpt_out.events.refuse) ckpt_refuse_count <= ckpt_refuse_count + 1;
      if (ckpt_trace_en && (ckpt_cpu_paused != ckpt_paused_d ||
                            ckpt_out.phase != ckpt_phase_d ||
                            ckpt_out.recovery_locked != ckpt_locked_d ||
                            ckpt_out.initialized != ckpt_init_d))
        ckpt_state_line("trace");
    end
  end
  // [ckptdbg] producer-paused component watcher: prints on any change of the
  // three producer bits or the pause request, plus a periodic census, so a
  // stuck init_fire input is visible without a full VCD.
  logic ckpt_vq_d, ckpt_cq_d, ckpt_cp_d, ckpt_pr_d;
  int unsigned ckpt_dbg_cnt;
  always_ff @(posedge clk_i) begin
    if (!ndmreset_n) begin
      ckpt_vq_d <= 1'b0; ckpt_cq_d <= 1'b0; ckpt_cp_d <= 1'b0; ckpt_pr_d <= 1'b0;
      ckpt_dbg_cnt <= 0;
    end else begin
      ckpt_vq_d <= ckpt_virtio_quiesced;
      ckpt_cq_d <= ckpt_virtio_ctrl_quiesced;
      ckpt_cp_d <= ckpt_cpu_paused;
      ckpt_pr_d <= ckpt_pause_req;
      ckpt_dbg_cnt <= ckpt_dbg_cnt + 1;
      if (ckpt_trace_en &&
          (ckpt_virtio_quiesced !== ckpt_vq_d ||
           ckpt_virtio_ctrl_quiesced !== ckpt_cq_d ||
           ckpt_cpu_paused !== ckpt_cp_d ||
           ckpt_pause_req !== ckpt_pr_d ||
           (ckpt_dbg_cnt % 50000) == 0)) begin
        $display("[ckptdbg] t=%0t vq=%0d cq=%0d cp=%0d pr=%0d dbg=%0d cclosed=%0d cgate=%0d cdrain=%0d cinf=%0d vinf=%0d dinf=%0d init=%0d locked=%0d valid=%0d meta_ok=%0d boot_rdy=%0d phase=%0d acd=%0d cde=%b cbd=%b hub=%0d l2i=%0d l3i=%0d iinv=%0d lrp=%0d rec=%0d/%0d polrdy=%0d polq=%0d",
                 $time, ckpt_virtio_quiesced, ckpt_virtio_ctrl_quiesced,
                 ckpt_cpu_paused, ckpt_pause_req, ckpt_dbg_closed, ckpt_cpu_closed, ckpt_gate_close, ckpt_core_drained,
                 ckpt_virtio_inflight || ckpt_dma_inflight, ckpt_dbg_inflight,
                 ckpt_cpu_inflight, ckpt_out.initialized,
                 ckpt_out.recovery_locked, ckpt_out.checkpoint_valid,
                 ckpt_out.metadata_ok, ckpt_out.boot_ready, ckpt_out.phase,
                 i_cluster.all_cores_drained, i_cluster.core_sto_drained_eff,
                 i_cluster.core_boot_rel, i_cluster.hub_all_idle,
                 i_cluster.l2_all_idle, i_cluster.l3_all_idle,
                 i_cluster.incl_inv_busy, i_cluster.llc_release_pend,
                 ckpt_out.recovery_active, ckpt_out.recovery_failed,
                 ckpt_out.events.policy_commit, ckpt_out.policy_quiesce);
      end
    end
  end
  final if ($test$plusargs("storamic_ckpt_report")) ckpt_state_line("final");
  // pragma translate_on
`else
  g6lc_ai_dram_backend #(
    .DramClass      ( AiIslandCfg.DramClass            ),
    .StoramicEn     ( G6LCCfg.StoramicEn               ),
    .StoramicCheckpointEn ( G6LCCfg.StoramicCheckpointEn ),
    .StoramicModelBase    ( g6lc_soc::DRAMBase         ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave
`ifdef G6LC_AI_DRAM_ISLAND_PORT
                      + 1
`endif
                    ),
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH                ),
    .AXI_DATA_WIDTH ( AI_DRAM_CH_W                     ),
    .AXI_USER_WIDTH ( AXI_USER_WIDTH                   ),
    .AXI_USER_EN    ( AXI_USER_EN                      ),
    // Same byte capacity at any channel width.
    .NUM_WORDS      ( NUM_WORDS * AXI_DATA_WIDTH / AI_DRAM_CH_W ),
    .NrChannels     ( AiIslandCfg.DramChannels         ),
    .ChanShift      ( AiIslandCfg.DramChanShift        ),
    .MaxAROut       ( AiIslandCfg.MaxAROut             )
  ) i_dram_backend (
    .clk_i      ( clk_i        ),
    .rst_ni     ( ndmreset_n   ),
    .rst_sram_ni( rst_ni       ),
    .testmode_i ( test_en      ),
`ifdef G6LC_AI_DRAM_ISLAND_PORT
    .slave      ( join_mst     ),
`else
    .slave      ( dram_lat     ),
`endif
    .storamic_ctrl_req_i     ( storamic_ctrl_req  ),
    .storamic_ctrl_resp_o    ( storamic_ctrl_resp ),
    .storamic_irq_o          ( storamic_irq       ),
    .init_done_o             ( dram_init_done     ),
    .service_ready_o         ( dram_service_ready ),
    .storamic_power_cut_i    ( storamic_power_cut ),
    .storamic_save_i         ( storamic_save      ),
    .storamic_restore_i      ( storamic_restore   ),
    .storamic_save_busy_o    (                    ),
    .storamic_restore_done_o (                    ),
    .ch_r_beats_o ( dram_ch_r_beats ),
    .ch_w_beats_o ( dram_ch_w_beats )
  );
`endif

  // Remote v5.008 cannot look up G6LCCfg.DcacheLineWidth (struct member
  // missing on the elaborated parameter). Use the target package constants.
  localparam int unsigned L1D_LINE_B = g6lc_config_pkg::G6LCConfigDcacheLineWidth / 8;
  localparam int unsigned L1I_LINE_B = g6lc_config_pkg::G6LCConfigIcacheLineWidth / 8;
  localparam int unsigned L2_LINE_B  = unsigned'(64);

  // pragma translate_off
  // Core pipelines (I$/D$/L2) share this slave. A line fill must not straddle
  // a stripe or axi_demux will park the whole burst on the first channel.
  initial begin
    automatic int unsigned nch, shift, stripe, l2b, l1d, l1i;
    nch   = AiIslandCfg.DramChannels;
    shift = AiIslandCfg.DramChanShift;
    if (nch > 1) begin
      stripe = unsigned'(1) << shift;
      l2b = L2_LINE_B;
      l1d = L1D_LINE_B;
      l1i = L1I_LINE_B;
      if (l2b > stripe)
        $error("g6lc_testharness: L2 line %0d B exceeds DRAM stripe %0d B", l2b, stripe);
      if (l1d > stripe)
        $error("g6lc_testharness: D$ line %0d B exceeds DRAM stripe %0d B", l1d, stripe);
      if (l1i > stripe)
        $error("g6lc_testharness: I$ line %0d B exceeds DRAM stripe %0d B", l1i, stripe);
    end
  end
  // pragma translate_on

  // ---------------
  // AXI Xbar
  // ---------------

  axi_pkg::xbar_rule_64_t [NB_RULES-1:0] addr_map;

`ifdef G6LC_APU
  if (G6LCCfg.StoramicIoEn) begin : gen_storamic_map_apu
    assign addr_map = '{
      '{ idx: g6lc_soc::Debug,    start_addr: g6lc_soc::DebugBase,    end_addr: g6lc_soc::DebugBase + g6lc_soc::DebugLength       },
      '{ idx: g6lc_soc::ROM,      start_addr: g6lc_soc::ROMBase,      end_addr: g6lc_soc::ROMBase + g6lc_soc::ROMLength           },
      '{ idx: g6lc_soc::CLINT,    start_addr: g6lc_soc::CLINTBase,    end_addr: g6lc_soc::CLINTBase + g6lc_soc::CLINTLength       },
      '{ idx: g6lc_soc::PLIC,     start_addr: g6lc_soc::PLICBase,     end_addr: g6lc_soc::PLICBase + g6lc_soc::PLICLength         },
      '{ idx: g6lc_soc::UART,     start_addr: g6lc_soc::UARTBase,     end_addr: g6lc_soc::UARTBase + g6lc_soc::UARTLength         },
      '{ idx: g6lc_soc::Timer,    start_addr: g6lc_soc::TimerBase,    end_addr: g6lc_soc::TimerBase + g6lc_soc::TimerLength       },
      '{ idx: g6lc_soc::SPI,      start_addr: g6lc_soc::SPIBase,      end_addr: g6lc_soc::SPIBase + g6lc_soc::SPILength           },
      '{ idx: g6lc_soc::Ethernet, start_addr: g6lc_soc::EthernetBase, end_addr: g6lc_soc::EthernetBase + g6lc_soc::EthernetLength },
      '{ idx: g6lc_soc::GPIO,     start_addr: g6lc_soc::GPIOBase,     end_addr: g6lc_soc::GPIOBase + g6lc_soc::GPIOLength         },
      '{ idx: g6lc_soc::USB,      start_addr: g6lc_soc::USBBase,      end_addr: g6lc_soc::USBBase + g6lc_soc::USBLength           },
      '{ idx: g6lc_soc::PCIe,     start_addr: g6lc_soc::PCIeBase,     end_addr: g6lc_soc::PCIeBase + g6lc_soc::PCIeLength         },
      '{ idx: STORAMIC_IDX,       start_addr: g6lc_soc::StoramicBase, end_addr: g6lc_soc::StoramicBase + g6lc_soc::StoramicLength },
      apu_dram_lo_rule,
      apu_guest_rule,
      apu_ctrl_rule,
      apu_ram_rule,
      apu_dram_hi_rule
    };
  end else begin : gen_no_storamic_map_apu
    assign addr_map = '{
      '{ idx: g6lc_soc::Debug,    start_addr: g6lc_soc::DebugBase,    end_addr: g6lc_soc::DebugBase + g6lc_soc::DebugLength       },
      '{ idx: g6lc_soc::ROM,      start_addr: g6lc_soc::ROMBase,      end_addr: g6lc_soc::ROMBase + g6lc_soc::ROMLength           },
      '{ idx: g6lc_soc::CLINT,    start_addr: g6lc_soc::CLINTBase,    end_addr: g6lc_soc::CLINTBase + g6lc_soc::CLINTLength       },
      '{ idx: g6lc_soc::PLIC,     start_addr: g6lc_soc::PLICBase,     end_addr: g6lc_soc::PLICBase + g6lc_soc::PLICLength         },
      '{ idx: g6lc_soc::UART,     start_addr: g6lc_soc::UARTBase,     end_addr: g6lc_soc::UARTBase + g6lc_soc::UARTLength         },
      '{ idx: g6lc_soc::Timer,    start_addr: g6lc_soc::TimerBase,    end_addr: g6lc_soc::TimerBase + g6lc_soc::TimerLength       },
      '{ idx: g6lc_soc::SPI,      start_addr: g6lc_soc::SPIBase,      end_addr: g6lc_soc::SPIBase + g6lc_soc::SPILength           },
      '{ idx: g6lc_soc::Ethernet, start_addr: g6lc_soc::EthernetBase, end_addr: g6lc_soc::EthernetBase + g6lc_soc::EthernetLength },
      '{ idx: g6lc_soc::GPIO,     start_addr: g6lc_soc::GPIOBase,     end_addr: g6lc_soc::GPIOBase + g6lc_soc::GPIOLength         },
      '{ idx: g6lc_soc::USB,      start_addr: g6lc_soc::USBBase,      end_addr: g6lc_soc::USBBase + g6lc_soc::USBLength           },
      '{ idx: g6lc_soc::PCIe,     start_addr: g6lc_soc::PCIeBase,     end_addr: g6lc_soc::PCIeBase + g6lc_soc::PCIeLength         },
      apu_dram_lo_rule,
      apu_guest_rule,
      apu_ctrl_rule,
      apu_ram_rule,
      apu_dram_hi_rule
    };
  end
`else
  if (G6LCCfg.StoramicIoEn) begin : gen_storamic_map_noapu
    assign addr_map = '{
      '{ idx: g6lc_soc::Debug,    start_addr: g6lc_soc::DebugBase,    end_addr: g6lc_soc::DebugBase + g6lc_soc::DebugLength       },
      '{ idx: g6lc_soc::ROM,      start_addr: g6lc_soc::ROMBase,      end_addr: g6lc_soc::ROMBase + g6lc_soc::ROMLength           },
      '{ idx: g6lc_soc::CLINT,    start_addr: g6lc_soc::CLINTBase,    end_addr: g6lc_soc::CLINTBase + g6lc_soc::CLINTLength       },
      '{ idx: g6lc_soc::PLIC,     start_addr: g6lc_soc::PLICBase,     end_addr: g6lc_soc::PLICBase + g6lc_soc::PLICLength         },
      '{ idx: g6lc_soc::UART,     start_addr: g6lc_soc::UARTBase,     end_addr: g6lc_soc::UARTBase + g6lc_soc::UARTLength         },
      '{ idx: g6lc_soc::Timer,    start_addr: g6lc_soc::TimerBase,    end_addr: g6lc_soc::TimerBase + g6lc_soc::TimerLength       },
      '{ idx: g6lc_soc::SPI,      start_addr: g6lc_soc::SPIBase,      end_addr: g6lc_soc::SPIBase + g6lc_soc::SPILength           },
      '{ idx: g6lc_soc::Ethernet, start_addr: g6lc_soc::EthernetBase, end_addr: g6lc_soc::EthernetBase + g6lc_soc::EthernetLength },
      '{ idx: g6lc_soc::GPIO,     start_addr: g6lc_soc::GPIOBase,     end_addr: g6lc_soc::GPIOBase + g6lc_soc::GPIOLength         },
      '{ idx: g6lc_soc::USB,      start_addr: g6lc_soc::USBBase,      end_addr: g6lc_soc::USBBase + g6lc_soc::USBLength           },
      '{ idx: g6lc_soc::PCIe,     start_addr: g6lc_soc::PCIeBase,     end_addr: g6lc_soc::PCIeBase + g6lc_soc::PCIeLength         },
      '{ idx: STORAMIC_IDX,       start_addr: g6lc_soc::StoramicBase, end_addr: g6lc_soc::StoramicBase + g6lc_soc::StoramicLength },
      '{ idx: g6lc_soc::DRAM,     start_addr: g6lc_soc::DRAMBase,     end_addr: g6lc_soc::DRAMBase + g6lc_soc::DRAMLength         }
    };
  end else begin : gen_no_storamic_map_noapu
    assign addr_map = '{
      '{ idx: g6lc_soc::Debug,    start_addr: g6lc_soc::DebugBase,    end_addr: g6lc_soc::DebugBase + g6lc_soc::DebugLength       },
      '{ idx: g6lc_soc::ROM,      start_addr: g6lc_soc::ROMBase,      end_addr: g6lc_soc::ROMBase + g6lc_soc::ROMLength           },
      '{ idx: g6lc_soc::CLINT,    start_addr: g6lc_soc::CLINTBase,    end_addr: g6lc_soc::CLINTBase + g6lc_soc::CLINTLength       },
      '{ idx: g6lc_soc::PLIC,     start_addr: g6lc_soc::PLICBase,     end_addr: g6lc_soc::PLICBase + g6lc_soc::PLICLength         },
      '{ idx: g6lc_soc::UART,     start_addr: g6lc_soc::UARTBase,     end_addr: g6lc_soc::UARTBase + g6lc_soc::UARTLength         },
      '{ idx: g6lc_soc::Timer,    start_addr: g6lc_soc::TimerBase,    end_addr: g6lc_soc::TimerBase + g6lc_soc::TimerLength       },
      '{ idx: g6lc_soc::SPI,      start_addr: g6lc_soc::SPIBase,      end_addr: g6lc_soc::SPIBase + g6lc_soc::SPILength           },
      '{ idx: g6lc_soc::Ethernet, start_addr: g6lc_soc::EthernetBase, end_addr: g6lc_soc::EthernetBase + g6lc_soc::EthernetLength },
      '{ idx: g6lc_soc::GPIO,     start_addr: g6lc_soc::GPIOBase,     end_addr: g6lc_soc::GPIOBase + g6lc_soc::GPIOLength         },
      '{ idx: g6lc_soc::USB,      start_addr: g6lc_soc::USBBase,      end_addr: g6lc_soc::USBBase + g6lc_soc::USBLength           },
      '{ idx: g6lc_soc::PCIe,     start_addr: g6lc_soc::PCIeBase,     end_addr: g6lc_soc::PCIeBase + g6lc_soc::PCIeLength         },
      '{ idx: g6lc_soc::DRAM,     start_addr: g6lc_soc::DRAMBase,     end_addr: g6lc_soc::DRAMBase + g6lc_soc::DRAMLength         }
    };
  end
`endif

  // Multi-core + L2 miss-fill needs multi-outstanding on the xbar demux.
  // Max*=1 (legacy single-core) silently stalls AR when an ID is still
  // occupied on another master port or the ID counter is full â seen as L2
  // stuck in S_MISS_AR with axi2mem IDLE and demux ar_valid=0 (OpenSBI hang
  // at 0x80000080). Match hub OT depth (4) with headroom for L2 line fills.
  localparam axi_pkg::xbar_cfg_t AXI_XBAR_CFG = '{
    NoSlvPorts: unsigned'(g6lc_soc::NrSlaves),
    NoMstPorts: unsigned'(NB_MST),
    MaxMstTrans: unsigned'(8),
    MaxSlvTrans: unsigned'(8),
    FallThrough: 1'b0,
    LatencyMode: axi_pkg::NO_LATENCY,
    AxiIdWidthSlvPorts: unsigned'(g6lc_axi_soc::IdWidth),
    AxiIdUsedSlvPorts: unsigned'(g6lc_axi_soc::IdWidth),
    UniqueIds: 1'b0,
    AxiAddrWidth: unsigned'(AXI_ADDRESS_WIDTH),
    AxiDataWidth: unsigned'(AXI_DATA_WIDTH),
    NoAddrRules: unsigned'(NB_RULES)
  };

  axi_xbar_intf #(
    .AXI_USER_WIDTH ( AXI_USER_WIDTH          ),
    .Cfg            ( AXI_XBAR_CFG            ),
    .rule_t         ( axi_pkg::xbar_rule_64_t )
  ) i_axi_xbar (
    .clk_i                 ( clk_i      ),
    .rst_ni                ( ndmreset_n ),
    .test_i                ( test_en    ),
    .slv_ports             ( slave      ),
    .mst_ports             ( master     ),
    .addr_map_i            ( addr_map   ),
    .en_default_mst_port_i ( '0         ),
    .default_mst_port_i    ( '0         )
  );

`ifdef G6LC_APU
  // Opt-in APU load compositor: guest/control + firmware RAM + DRAM hole +
  // hart-1 boot PC. Testharness only stitches xbar masters. DMA stays idle.
  // Hart pins come from the xbar port index in the upper ID bits.
  // Port 0 is the cluster. The per-core guard has already kept every
  // other hart out of these windows, so that port is the firmware hart.
  // Debug and DMA ports are hart 0. The low ID bits are the master's own
  // id, not a hart. AXI PROT is not an input.
  g6lc_axi_soc::req_slv_t  apu_guest_req, apu_ctrl_req, apu_ram_req;
  g6lc_axi_soc::resp_slv_t apu_guest_rsp, apu_ctrl_rsp, apu_ram_rsp;
  logic [g6lc_soc::NumSources-1:0] apu_irq_vec_in, apu_irq_vec_out;
  `AXI_ASSIGN_TO_REQ(apu_guest_req, master[APU_GUEST_IDX])
  `AXI_ASSIGN_FROM_RESP(master[APU_GUEST_IDX], apu_guest_rsp)
  `AXI_ASSIGN_TO_REQ(apu_ctrl_req, master[APU_CTRL_IDX])
  `AXI_ASSIGN_FROM_RESP(master[APU_CTRL_IDX], apu_ctrl_rsp)
  `AXI_ASSIGN_TO_REQ(apu_ram_req, master[APU_RAM_IDX])
  `AXI_ASSIGN_FROM_RESP(master[APU_RAM_IDX], apu_ram_rsp)
  assign apu_irq_vec_in = '0;
  logic [31:0] apu_ram_aw_hart, apu_ram_ar_hart;
  logic [31:0] apu_ctrl_aw_hart, apu_ctrl_ar_hart;
`ifdef G6LC_APU_VENUS
  localparam g6lc_apu_cfg_pkg::apu_cfg_t ThApuCfg = g6lc_apu_cfg_pkg::ApuHyp8Venus;
`else
  localparam g6lc_apu_cfg_pkg::apu_cfg_t ThApuCfg = g6lc_apu_cfg_pkg::ApuHarness;
`endif
`ifdef G6LC_DP
  localparam bit ThDpEn = 1'b1;
`else
  localparam bit ThDpEn = 1'b0;
`endif
  logic        apu_sc_en, apu_sc_flush, apu_dp_event;
  logic [31:0] apu_sc_res_id, apu_sc_stride;
  logic [63:0] apu_sc_base;
  logic [15:0] apu_sc_w, apu_sc_h, apu_sc_seq;
  logic [7:0]  apu_sc_fmt;
  g6lc_axi::req_t  apu_dp_dma_req_unused;
  g6lc_axi::resp_t apu_dp_dma_rsp_tie;
  assign apu_dp_dma_rsp_tie = '0;
  logic [3:0][9:0] apu_dp_lanes_unused;

  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(ThApuCfg.FirmwareHart)),
      .ClusterPort(0)
  ) i_ram_hart (
      .aw_id_i(apu_ram_req.aw.id),
      .ar_id_i(apu_ram_req.ar.id),
      .aw_hart_o(apu_ram_aw_hart),
      .ar_hart_o(apu_ram_ar_hart)
  );
  g6lc_apu_xbar_hart #(
      .IdxW($clog2(g6lc_soc::NrSlaves)),
      .IdW(g6lc_axi_soc::IdWidthSlave),
      .FwHart(32'(ThApuCfg.FirmwareHart)),
      .ClusterPort(0)
  ) i_ctrl_hart (
      .aw_id_i(apu_ctrl_req.aw.id),
      .ar_id_i(apu_ctrl_req.ar.id),
      .aw_hart_o(apu_ctrl_aw_hart),
      .ar_hart_o(apu_ctrl_ar_hart)
  );
  g6lc_apu_th_load #(
    .ApuCfg(ThApuCfg),
    .CoreCfg(G6LCCfg),
    .AppBoot(g6lc_soc::ROMBase),
    .DramBase(g6lc_soc::DRAMBase),
    .DramBytes(g6lc_soc::DRAMLength),
    .GuestIdx(APU_GUEST_IDX),
    .CtrlIdx(APU_CTRL_IDX),
    .RamIdx(APU_RAM_IDX),
    .DramIdx(g6lc_soc::DRAM),
    .NumCores(NR_CORES),
    .Vlen(G6LCCfg.VLEN),
    .HexFile("apu_fw.hex"),
    .NumSources(g6lc_soc::NumSources),
    .axi4_req_t(g6lc_axi_soc::req_slv_t),
    .axi4_rsp_t(g6lc_axi_soc::resp_slv_t),
    .dma_req_t(g6lc_axi::req_t),
    .dma_rsp_t(g6lc_axi::resp_t)
  ) i_apu_load (
    .clk_i, .rst_ni(ndmreset_n), .testmode_i(test_en),
    .guest_req_i(apu_guest_req), .guest_rsp_o(apu_guest_rsp),
    .control_req_i(apu_ctrl_req), .control_rsp_o(apu_ctrl_rsp),
    .ram_req_i(apu_ram_req), .ram_rsp_o(apu_ram_rsp),
    .control_aw_hart_i(apu_ctrl_aw_hart),
    .control_ar_hart_i(apu_ctrl_ar_hart),
    .ram_aw_hart_i(apu_ram_aw_hart),
    .ram_ar_hart_i(apu_ram_ar_hart),
    .irq_sources_i(apu_irq_vec_in), .irq_sources_o(apu_irq_vec_out),
    .plic_irq_o(apu_irq), .fw_ready_o(apu_fw_ready),
    .boot_addr_core_o(cluster_boot),
    .guest_rule_o(apu_guest_rule), .control_rule_o(apu_ctrl_rule),
    .ram_rule_o(apu_ram_rule),
    .dram_lo_rule_o(apu_dram_lo_rule), .dram_hi_rule_o(apu_dram_hi_rule),
    .dma_req_o(apu_dma_req), .dma_rsp_i(apu_dma_rsp),
    .ram_fault_o(apu_ram_fault),
    .scanout_enabled_o(apu_sc_en),
    .scanout_res_id_o(apu_sc_res_id),
    .scanout_base_addr_o(apu_sc_base),
    .scanout_stride_o(apu_sc_stride),
    .scanout_width_o(apu_sc_w),
    .scanout_height_o(apu_sc_h),
    .scanout_format_o(apu_sc_fmt),
    .scanout_flush_seq_o(apu_sc_seq),
    .scanout_flush_o(apu_sc_flush)
  );
  g6lc_apu_dp_attach #(
    .DpEn(ThDpEn),
    .NumLanes(4),
    .dma_req_t(g6lc_axi::req_t),
    .dma_rsp_t(g6lc_axi::resp_t)
  ) i_apu_dp_attach (
    .clk_i(clk_i),
    .rst_ni(ndmreset_n),
    .scanout_enabled_i(apu_sc_en),
    .scanout_res_id_i(apu_sc_res_id),
    .scanout_base_addr_i(apu_sc_base),
    .scanout_stride_i(apu_sc_stride),
    .scanout_width_i(apu_sc_w),
    .scanout_height_i(apu_sc_h),
    .scanout_format_i(apu_sc_fmt),
    .scanout_flush_seq_i(apu_sc_seq),
    .scanout_flush_i(apu_sc_flush),
    .display_event_o(apu_dp_event),
    .dma_req_o(apu_dp_dma_req_unused),
    .dma_rsp_i(apu_dp_dma_rsp_tie),
    .hpd_i(1'b0),
    .aux_tx_valid_o(), .aux_tx_data_o(), .aux_tx_last_o(),
    .aux_tx_ready_i(1'b1),
    .aux_rx_valid_i(1'b0), .aux_rx_data_i(8'h00), .aux_rx_last_i(1'b0),
    .dp_sym_o(apu_dp_lanes_unused),
    .dp_link_up_o(), .dp_hpd_connected_o(),
    .dp_hpd_irq_o(), .dp_msa_sent_o()
  );
  // Pad reset, not ndmreset_n: this output gates ndmreset_n.
  g6lc_apu_fault_sup #(.Enable(1'b1)) i_apu_fault (
      .clk_i(clk_i),
      .rst_ni(rst_ni),
      .fault_i(apu_ram_fault),
      .reset_o(apu_fault_reset)
  );
`endif

  // ---------------
  // CLINT (scaled to total software harts = NR_CORES Ã-- NrHarts)
  // ---------------
  logic [NR_HARTS-1:0] ipi;
  logic [NR_HARTS-1:0] timer_irq;
  logic [63:0] clint_mtime;

  g6lc_axi_soc::req_slv_t  axi_clint_req;
  g6lc_axi_soc::resp_slv_t axi_clint_resp;

  clint #(
    .G6LCCfg        ( G6LCCfg                      ),
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH            ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH               ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .NR_CORES       ( NR_HARTS                     ), // one MSIP/MTIMECMP per mhartid
    .axi_req_t      ( g6lc_axi_soc::req_slv_t    ),
    .axi_resp_t     ( g6lc_axi_soc::resp_slv_t   )
  ) i_clint (
    .clk_i       ( clk_i          ),
    .rst_ni      ( ndmreset_n     ),
    .testmode_i  ( test_en        ),
    .axi_req_i   ( axi_clint_req  ),
    .axi_resp_o  ( axi_clint_resp ),
    .rtc_i       ( rtc_i          ),
    .timer_irq_o ( timer_irq      ),
    .ipi_o       ( ipi            ),
    .mtime_o     ( clint_mtime    )
  );

  `AXI_ASSIGN_TO_REQ(axi_clint_req, master[g6lc_soc::CLINT])
  `AXI_ASSIGN_FROM_RESP(master[g6lc_soc::CLINT], axi_clint_resp)

  // ---------------
  // Peripherals
  // ---------------
  logic tx, rx;
  // Full PLIC target vector (2 Ã-- G6LC_MAX_CORES); fan-out slices NR_CORES below
  logic [g6lc_soc::NumTargets-1:0] irqs;

  // ---------------------------------------------------------------------
  // first-party USB xHCI + PCIe RC attach
  // ---------------------------------------------------------------------
  // USB window at USBBase, PCIe window at PCIeBase (contiguous 256 MiB:
  // ECAM low 16 MiB, aperture above, MSI doorbell top 4 KiB). xhci DMA
  // masters xbar slave port 4. Serial seams are simulation tie-offs: no
  // USB devices, no PCIe endpoint -- the host-visible contract (register
  // file, DMA, interrupts, ECAM decode) is what xhci_hcd /
  // pci-host-ecam-generic exercise first.
  g6lc_axi_soc::req_slv_t  usb_slv_req, pcie_slv_req;
  g6lc_axi_soc::resp_slv_t usb_slv_resp, pcie_slv_resp;
  `AXI_ASSIGN_TO_REQ(usb_slv_req, master[g6lc_soc::USB])
  `AXI_ASSIGN_FROM_RESP(master[g6lc_soc::USB], usb_slv_resp)
  `AXI_ASSIGN_TO_REQ(pcie_slv_req, master[g6lc_soc::PCIe])
  `AXI_ASSIGN_FROM_RESP(master[g6lc_soc::PCIe], pcie_slv_resp)

  logic [3:0] usb_irqs_th;
  logic [7:0] pcie_irqs_th;
  logic        pcie_host_req, pcie_host_we;
  logic [27:0] pcie_host_addr;
  logic [31:0] pcie_host_wdata, pcie_host_rdata;
  logic        pcie_host_rvalid, pcie_host_ready;

  g6lc_pcie_axi_window #(
    .AxiIdWidth(g6lc_axi_soc::IdWidthSlave), .AxiUserWidth(AXI_USER_WIDTH)
  ) i_pcie_window (
    .clk_i(clk_i), .rst_ni(ndmreset_n),
    .aw_id_i   (pcie_slv_req.aw.id),
    .aw_addr_i (pcie_slv_req.aw.addr - g6lc_soc::PCIeBase),
    .aw_len_i  (pcie_slv_req.aw.len),
    .aw_size_i (pcie_slv_req.aw.size),
    .aw_valid_i(pcie_slv_req.aw_valid),
    .aw_ready_o(pcie_slv_resp.aw_ready),
    .w_data_i  (pcie_slv_req.w.data),
    .w_strb_i  (pcie_slv_req.w.strb),
    .w_last_i  (pcie_slv_req.w.last),
    .w_valid_i (pcie_slv_req.w_valid),
    .w_ready_o (pcie_slv_resp.w_ready),
    .b_id_o    (pcie_slv_resp.b.id),
    .b_resp_o  (pcie_slv_resp.b.resp),
    .b_user_o  (pcie_slv_resp.b.user),
    .b_valid_o (pcie_slv_resp.b_valid),
    .b_ready_i (pcie_slv_req.b_ready),
    .ar_id_i   (pcie_slv_req.ar.id),
    .ar_addr_i (pcie_slv_req.ar.addr - g6lc_soc::PCIeBase),
    .ar_len_i  (pcie_slv_req.ar.len),
    .ar_size_i (pcie_slv_req.ar.size),
    .ar_valid_i(pcie_slv_req.ar_valid),
    .ar_ready_o(pcie_slv_resp.ar_ready),
    .r_id_o    (pcie_slv_resp.r.id),
    .r_data_o  (pcie_slv_resp.r.data),
    .r_resp_o  (pcie_slv_resp.r.resp),
    .r_last_o  (pcie_slv_resp.r.last),
    .r_user_o  (pcie_slv_resp.r.user),
    .r_valid_o (pcie_slv_resp.r_valid),
    .r_ready_i (pcie_slv_req.r_ready),
    .host_req_o(pcie_host_req), .host_we_o(pcie_host_we),
    .host_addr_o(pcie_host_addr), .host_wdata_o(pcie_host_wdata),
    .host_ready_i(pcie_host_ready), .host_rdata_i(pcie_host_rdata),
    .host_rvalid_i(pcie_host_rvalid)
  );

  localparam int unsigned ThUsbNumCtrl = 1;
  logic dma_inflight_usbp_th;
  logic [ThUsbNumCtrl*4-1:0] usb_port_reset_th, usb_port_enabled_th;
  g6lc_usb_pcie_attach #(
    .UsbNumCtrl(ThUsbNumCtrl), .UsbMaxSlots(8), .UsbMaxPorts(4),
    .PcieHosts(1), .PcieMsiVectors(8),
    .AxiIdWidth(g6lc_axi_soc::IdWidth),
    .AxiSlvIdWidth(g6lc_axi_soc::IdWidthSlave),
    .AxiUserWidth(AXI_USER_WIDTH),
    .axi_req_t(g6lc_axi::req_t), .axi_resp_t(g6lc_axi::resp_t)
  ) i_usb_pcie_attach (
    .clk_i(clk_i), .rst_ni(ndmreset_n), .test_en_i(1'b0),
    .usb_aw_id_i   (usb_slv_req.aw.id),
    .usb_aw_addr_i (usb_slv_req.aw.addr),
    .usb_aw_len_i  (usb_slv_req.aw.len),
    .usb_aw_size_i (usb_slv_req.aw.size),
    .usb_aw_valid_i(usb_slv_req.aw_valid),
    .usb_aw_ready_o(usb_slv_resp.aw_ready),
    .usb_w_data_i  (usb_slv_req.w.data),
    .usb_w_strb_i  (usb_slv_req.w.strb),
    .usb_w_last_i  (usb_slv_req.w.last),
    .usb_w_valid_i (usb_slv_req.w_valid),
    .usb_w_ready_o (usb_slv_resp.w_ready),
    .usb_b_id_o    (usb_slv_resp.b.id),
    .usb_b_resp_o  (usb_slv_resp.b.resp),
    .usb_b_user_o  (usb_slv_resp.b.user),
    .usb_b_valid_o (usb_slv_resp.b_valid),
    .usb_b_ready_i (usb_slv_req.b_ready),
    .usb_ar_id_i   (usb_slv_req.ar.id),
    .usb_ar_addr_i (usb_slv_req.ar.addr),
    .usb_ar_len_i  (usb_slv_req.ar.len),
    .usb_ar_size_i (usb_slv_req.ar.size),
    .usb_ar_valid_i(usb_slv_req.ar_valid),
    .usb_ar_ready_o(usb_slv_resp.ar_ready),
    .usb_r_id_o    (usb_slv_resp.r.id),
    .usb_r_data_o  (usb_slv_resp.r.data),
    .usb_r_resp_o  (usb_slv_resp.r.resp),
    .usb_r_last_o  (usb_slv_resp.r.last),
    .usb_r_user_o  (usb_slv_resp.r.user),
    .usb_r_valid_o (usb_slv_resp.r_valid),
    .usb_r_ready_i (usb_slv_req.r_ready),
    .usb_irq_o(usb_irqs_th[ThUsbNumCtrl-1:0]),
    .pcie_irq_o(pcie_irqs_th),
    .dma_mst_req_o(usbp_xbar_req), .dma_mst_resp_i(usbp_xbar_resp),
    .dma_inflight_o(dma_inflight_usbp_th),
    .usb_port_connected_i({ThUsbNumCtrl*4{1'b0}}),
    .usb_port_ls_mode_i({ThUsbNumCtrl*4{1'b0}}),
    .usb_port_reset_o(usb_port_reset_th),
    .usb_port_enabled_o(usb_port_enabled_th),
    .pcie_reg_req_i(pcie_host_req), .pcie_reg_we_i(pcie_host_we),
    .pcie_reg_addr_i(pcie_host_addr), .pcie_reg_wdata_i(pcie_host_wdata),
    .pcie_reg_rdata_o(pcie_host_rdata), .pcie_reg_rvalid_o(pcie_host_rvalid),
    .pcie_reg_error_o(), .pcie_reg_ready_o(pcie_host_ready),
    .pcie_tx_data_o(), .pcie_tx_valid_o(), .pcie_tx_sop_o(), .pcie_tx_eop_o(),
    .pcie_rx_data_i(32'd0), .pcie_rx_valid_i(1'b0),
    .pcie_rx_sop_i(1'b0), .pcie_rx_eop_i(1'b0)
  );
  assign usb_irqs_th[3:ThUsbNumCtrl] = '0;

  g6lc_peripherals #(
    .AxiAddrWidth ( AXI_ADDRESS_WIDTH            ),
    .AxiDataWidth ( AXI_DATA_WIDTH               ),
    .AxiIdWidth   ( g6lc_axi_soc::IdWidthSlave ),
    .AxiUserWidth ( AXI_USER_WIDTH               ),
`ifndef VERILATOR
    .InclUART     ( 1'b1                     ),
`else
    .InclUART     ( 1'b0                     ),
`endif
    .InclSPI      ( 1'b0                     ),
    .InclEthernet ( 1'b0                     ),
    .InclG6lcNet  ( G6LC_NET_EN                 ),
    .NetNumPorts  ( NetNumPorts               ),
    .NetSpeedMbps ( G6LCCfg.NetSpeedMbps      ),
    .NetPortSpeedMbps ( NetPortSpeedMbps          ),
    .NetDataWidth ( NetDataWidth               ),
    .NetDeviceFeatures ( NetDeviceFeatures     ),
    .NetCacheInvalEn  ( NetCacheInvalEn      ),
    .NetXgmiiLoopback ( NetXgmiiLoopback     ),
    .NetPcsLoopback   ( NetPcsLoopback       ),
    .NetGearboxLoopback ( NetGearboxLoopback   ),
    .NetSerialLoopback  ( NetSerialLoopback    ),
    .NetMacBase      ( NetMacBase          ),
  ) i_g6lc_peripherals (
    .clk_i     ( clk_i                        ),
    .rst_ni    ( ndmreset_n                   ),
    .net_xgmii_clk_i ( net_xgmii_clk_i         ),
    .net_pma_clk_i   ( net_pma_clk_i           ),
    .net_serial_clk_i( net_serial_clk_i        ),
    .plic      ( master[g6lc_soc::PLIC]     ),
    .uart      ( master[g6lc_soc::UART]     ),
    .spi       ( master[g6lc_soc::SPI]      ),
    .ethernet  ( master[g6lc_soc::Ethernet] ),
    .timer     ( master[g6lc_soc::Timer]    ),
    .irq_o     ( irqs                         ),
    .ai_irq_i           ( ai_irq               ),
    .apu_irq_i          ( apu_irq              ),
    .storamic_irq_i     ( storamic_irq         ),
    .storamic_vio_irq_i ( storamic_virtio_irq  ),
    .usb_irq_i          ( usb_irqs_th           ),
    .pcie_irq_i         ( pcie_irqs_th          ),
    .net_dma_req_o ( net_xbar_req ),
    .net_dma_resp_i ( net_xbar_resp ),
    .net_inval_valid_o ( net_inval_valid ),
    .net_inval_addr_o ( net_inval_addr ),
    .net_inval_ready_i ( net_inval_ready ),
    .net_inval_done_i ( net_inval_done ),
    .rx_i      ( rx                           ),
    .tx_o      ( tx                           ),
    .eth_txck  ( ),
    .eth_rxck  ( ),
    .eth_rxctl ( ),
    .eth_rxd   ( ),
    .eth_rst_n ( ),
    .eth_tx_en ( ),
    .eth_txd   ( ),
    .phy_mdio  ( ),
    .eth_mdc   ( ),
    .mdio      ( ),
    .mdc       ( ),
    .spi_clk_o ( ),
    .spi_mosi  ( ),
    .spi_miso  ( ),
    .spi_ss    ( )
  );

  uart_bus #(.BAUD_RATE(115200), .PARITY_EN(0)) i_uart_bus (.rx(tx), .tx(rx), .rx_en(1'b1));

  // ---------------
  // Core / Cluster (U6.2)
  // ---------------
  // Shared AXI toward the SoC xbar (cluster or single core + optional L2).
  g6lc_axi::req_t    axi_g6lc_req;
  g6lc_axi::resp_t   axi_g6lc_resp;
  rvfi_probes_t rvfi_probes;
  rvfi_csr_t rvfi_csr;
  logic [G6LCCfg.NrCommitPorts-1:0][7:0] rvfi_hart;
  rvfi_instr_t [G6LCCfg.NrCommitPorts-1:0]  rvfi_instr;
  rvfi_to_iti_t rvfi_to_iti;
  iti_to_encoder_t iti_to_encoder;

  // Per-core Ã-- SMT-hart IRQ: PLIC context 2*global_hart + {0=MEIP,1=SEIP}
  // CLINT slots indexed by global mhartid = core*NrHarts + local_hart
  logic [NR_CORES-1:0][NR_HARTS_PER_CORE-1:0][1:0] core_irqs;
  logic [NR_CORES-1:0][NR_HARTS_PER_CORE-1:0]      core_ipi;
  logic [NR_CORES-1:0][NR_HARTS_PER_CORE-1:0]      core_timer_irq;
  logic [NR_CORES-1:0]                             core_debug_req;

  for (genvar c = 0; c < NR_CORES; c++) begin : gen_core_irq
`ifdef SPIKE_TANDEM
    assign core_debug_req[c] = 1'b0;
`else
    assign core_debug_req[c] = (c == 0) ? debug_req_core : 1'b0;
`endif
    for (genvar h = 0; h < NR_HARTS_PER_CORE; h++) begin : gen_hart_irq
      // PLIC targets: need 2 * NR_HARTS contexts (capped by NumTargets=16)
      assign core_irqs[c][h] =
          irqs[2*(c * NR_HARTS_PER_CORE + h) +: 2];
      assign core_ipi[c][h]       = ipi[c * NR_HARTS_PER_CORE + h];
      assign core_timer_irq[c][h] = timer_irq[c * NR_HARTS_PER_CORE + h];
    end
  end

  // Observer taps for the [mc_cache] counters (sim-only use, see below).
  logic mc_l2_miss, mc_l3_hit, mc_l3_miss;

  // Always use the cluster wrapper: N=1 is identity (no hub), N>1 is coherent.
  // L2 is owned by the cluster when L2En (avoids double-instantiation).
`ifndef G6LC_APU
  always_comb begin
    for (int unsigned c = 0; c < NR_CORES; c++)
      cluster_boot[c] = g6lc_soc::ROMBase[G6LCCfg.VLEN-1:0];
  end
`endif
  g6lc_cluster #(
    .G6LCCfg        ( G6LCCfg             ),
    .NR_CORES       ( NR_CORES            ),
    .L2_ENABLE      ( G6LCCfg.L2En        ),
    .IDENTITY_FAST  ( 1'b1                ),
    .BootHoldCyc    ( BootHoldCyc         ),
    // Inclusive L1 (+ L2 when L3En) back-inval on LLC victim â stream plane
    // Ã-- multicore coherence for U6.2 / L3 hierarchy. The TB override is off;
    // policy comes from G6LCCfg.L3InclusiveEn.
    .INCLUSIVE_L3   ( 1'b0                ),
`ifdef G6LC_APU
    .PerCoreBoot     ( 1'b1 ),
    .SrcGuard        ( 1'b1 ),
    .FwHart          ( 32'(ThApuCfg.FirmwareHart) ),
    .GuardRamBase    ( ThApuCfg.FirmwareRamBase ),
    .GuardRamBytes   ( ThApuCfg.FirmwareRamBytes ),
    .GuardCtrlBase   ( ThApuCfg.ControlBase ),
    .GuardCtrlBytes  ( ThApuCfg.ControlLength ),
`endif
    .AXI_ADDR_WIDTH ( g6lc_axi::AddrWidth ),
    .AXI_DATA_WIDTH ( g6lc_axi::DataWidth ),
    .AXI_ID_WIDTH   ( g6lc_axi::IdWidth   ),
    .AXI_USER_WIDTH ( g6lc_axi::UserWidth ),
    .axi_req_t      ( g6lc_axi::req_t   ),
    .axi_resp_t     ( g6lc_axi::resp_t  ),
    .rvfi_probes_t  ( rvfi_probes_t       )
  ) i_cluster (
    .clk_i          ( clk_i               ),
    .rst_ni         ( core_rst_n          ),
    .boot_addr_i      ( g6lc_soc::ROMBase[G6LCCfg.VLEN-1:0] ),
    .boot_addr_core_i ( cluster_boot                         ),
    .irq_i          ( core_irqs           ),
    .ipi_i          ( core_ipi            ),
    .time_irq_i     ( core_timer_irq      ),
    .rtc_time_i     ( clint_mtime         ),
    .debug_req_i    ( core_debug_req      ),
    .mem_req_o      ( axi_g6lc_req      ),
    .mem_resp_i     ( axi_g6lc_resp     ),
    .rvfi_probes_o  ( rvfi_probes         ),
    .l2_miss_o      ( mc_l2_miss          ),
    .l3_hit_o       ( mc_l3_hit           ),
    .l3_miss_o      ( mc_l3_miss          ),
    .pf_issue_o     (                     ),
    .pf_train_o     (                     ),
    .ai_sb_enq_valid_o( ai_sb_enq         ),
    .ai_sb_enq_ticket_i( ai_sb_enq_ticket ),
    .ai_sb_enq_ready_i( ai_sb_enq_ready   ),
    .ai_sb_qid_o      ( ai_sb_qid         ),
    .ai_sb_ticket_o   ( ai_sb_ticket      ),
    .ai_sb_desc_ptr_o ( ai_sb_desc_ptr    ),
    .ai_isl_attached_i( ai_isl_attached   ),
    .ai_isl_has_completion_i( ai_isl_has_completion ),
    .ai_isl_retired_valid_i ( ai_isl_retired_valid  ),
    .ai_dma_inval_valid_i   ( ai_dma_inval_valid    ),
    .ai_dma_inval_addr_i    ( ai_dma_inval_addr     ),
    .ai_dma_inval_ready_o   ( ai_dma_inval_ready    ),
    .ai_dma_inval_done_o    ( ai_dma_inval_done     ),
    .ai_isl_retired_ticket_i( ai_isl_retired_ticket ),
    .ai_isl_last_ticket_i   ( ai_isl_last_ticket    ),
    .ai_isl_last_status_i   ( ai_isl_last_status    ),
    .storamic_dma_inval_valid_i ( dma_inval_valid ),
    .storamic_dma_inval_addr_i  ( dma_inval_addr  ),
    .storamic_dma_inval_ready_o ( dma_inval_ready ),
    .storamic_dma_inval_done_o  ( dma_inval_done  ),
    .storamic_pause_i       ( ckpt_core_pause       ),
    .storamic_drained_o     ( ckpt_core_drained     )
  );

`ifdef G6LC_STORAMIC_CKPT
  // pragma translate_off
  assign ckpt_llc_inval_done = i_cluster.llc_inval_done;
  assign ckpt_llc_idle       = i_cluster.hub_all_idle && i_cluster.l2_all_idle && i_cluster.l3_all_idle;
  if (G6LCCfg.L2En) begin : gen_ckpt_l2_hit
    assign ckpt_l2_hit = i_cluster.gen_l2.i_l2.l2_hit_o;
  end else begin : gen_ckpt_no_l2_hit
    assign ckpt_l2_hit = 1'b0;
  end
  assign ckpt_l3_hit = mc_l3_hit;
  // pragma translate_on
  g6lc_axi::req_t    ckpt_cpu_req;
  g6lc_axi::resp_t   ckpt_cpu_resp;
  logic              ckpt_gate_close, ckpt_cpu_closed;
  g6lc_storamic_cpu_pause i_ckpt_cpu_pause (
    .clk_i, .rst_ni(ndmreset_n),
    .pause_req_i(ckpt_pause_req), .paused_o(ckpt_cpu_paused),
    .error_o(ckpt_cpu_err),
    .core_pause_o(ckpt_core_pause), .core_drained_i(ckpt_core_drained),
    .gate_close_o(ckpt_gate_close), .gate_closed_i(ckpt_cpu_closed),
    .gate_inflight_i(ckpt_cpu_inflight)
  );
  g6lc_storamic_axi_gate #(
    .req_t(g6lc_axi::req_t), .resp_t(g6lc_axi::resp_t)
  ) i_ckpt_cpu_gate (
    .clk_i, .rst_ni(ndmreset_n),
    .close_i(ckpt_gate_close), .closed_o(ckpt_cpu_closed),
    .inflight_o(ckpt_cpu_inflight),
    .up_req_i(axi_g6lc_req), .up_resp_o(axi_g6lc_resp),
    .dn_req_o(ckpt_cpu_req), .dn_resp_i(ckpt_cpu_resp)
  );
  `AXI_ASSIGN_FROM_REQ(slave[0], ckpt_cpu_req)
  `AXI_ASSIGN_TO_RESP(ckpt_cpu_resp, slave[0])
`else
  `AXI_ASSIGN_FROM_REQ(slave[0], axi_g6lc_req)
  `AXI_ASSIGN_TO_RESP(axi_g6lc_resp, slave[0])
`endif

  //pragma translate_off
  // M3 bring-up probe (+soc_trace): hart AR/R at the xbar slave port and the
  // ROM slave request path.
  logic soc_trace;
  int unsigned soc_lo, soc_hi;
  int unsigned soc_cyc = 0;
  initial begin
    soc_trace = $test$plusargs("soc_trace");
    soc_lo = 0;
    soc_hi = 4000;
    void'($value$plusargs("trace_from=%d", soc_lo));
    void'($value$plusargs("trace_to=%d", soc_hi));
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni) begin
      soc_cyc = 0;
    end else begin
      soc_cyc++;
    end
    if (rst_ni && soc_trace && soc_cyc >= soc_lo && soc_cyc <= soc_hi &&
        (axi_g6lc_req.ar_valid || slave[0].ar_valid ||
         master[g6lc_soc::ROM].ar_valid || rom_req ||
         master[g6lc_soc::ROM].r_valid || axi_g6lc_resp.r_valid)) begin
      $display("[soc] t=%0t | hart arv=%b arr=%b araddr=%h arid=%h rv=%b rr=%b rid=%h rlast=%b rdata=%h | slv0 arv=%b arr=%b | rom arv=%b arr=%b addr=%h | romreq=%b romaddr=%h | romrv=%b romrr=%b rdata=%h rlast=%b",
        $time,
        axi_g6lc_req.ar_valid, axi_g6lc_resp.ar_ready, axi_g6lc_req.ar.addr, axi_g6lc_req.ar.id,
        axi_g6lc_resp.r_valid, axi_g6lc_req.r_ready,
        axi_g6lc_resp.r.id, axi_g6lc_resp.r.last, axi_g6lc_resp.r.data,
        slave[0].ar_valid, slave[0].ar_ready,
        master[g6lc_soc::ROM].ar_valid, master[g6lc_soc::ROM].ar_ready, master[g6lc_soc::ROM].ar_addr,
        rom_req, rom_addr,
        master[g6lc_soc::ROM].r_valid, master[g6lc_soc::ROM].r_ready,
        master[g6lc_soc::ROM].r_data, master[g6lc_soc::ROM].r_last);
    end
    // Write-channel tap (boot-wedge investigation): the fence-blocking store
    // never becomes visible; this shows whether the write reached the bus and
    // whether B returned. awaddr/wdata/bresp at the hart xbar slave port.
    if (rst_ni && soc_trace && soc_cyc >= soc_lo && soc_cyc <= soc_hi &&
        (axi_g6lc_req.aw_valid || axi_g6lc_req.w_valid || axi_g6lc_resp.b_valid)) begin
      $display("[socw] t=%0t | awv=%b awr=%b awaddr=%h awid=%h awlen=%h | wv=%b wr=%b wdata=%h wlast=%b | bv=%b br=%b bid=%h bresp=%h",
        $time,
        axi_g6lc_req.aw_valid, axi_g6lc_resp.aw_ready, axi_g6lc_req.aw.addr, axi_g6lc_req.aw.id, axi_g6lc_req.aw.len,
        axi_g6lc_req.w_valid, axi_g6lc_resp.w_ready, axi_g6lc_req.w.data, axi_g6lc_req.w.last,
        axi_g6lc_resp.b_valid, axi_g6lc_req.b_ready, axi_g6lc_resp.b.id, axi_g6lc_resp.b.resp);
    end
  end
  //pragma translate_on

  // -------------
  // Simulation Helper Functions
  // -------------
  // r130: tag each outstanding AR/AW id with its address so an R/B error can
  // name the faulting transaction instead of a bare "Response Errored".
  // Ids are unique per outstanding xbar transaction here, so last-AR/AW wins.
  logic [AXI_ADDRESS_WIDTH-1:0] ar_addr_by_id [0:(1 << g6lc_axi::IdWidth)-1];
  logic [AXI_ADDRESS_WIDTH-1:0] aw_addr_by_id [0:(1 << g6lc_axi::IdWidth)-1];
  always_ff @(posedge clk_i) begin
    if (axi_g6lc_req.ar_valid && axi_g6lc_resp.ar_ready)
      ar_addr_by_id[axi_g6lc_req.ar.id] <= axi_g6lc_req.ar.addr;
    if (axi_g6lc_req.aw_valid && axi_g6lc_resp.aw_ready)
      aw_addr_by_id[axi_g6lc_req.aw.id] <= axi_g6lc_req.aw.addr;
  end
  // check for response errors
  // +quiet_axi skips the $warning flood (soft-ladder nat/peel I/O).
  always_ff @(posedge clk_i) begin : p_assert
    if (!$test$plusargs("quiet_axi")) begin
      if (axi_g6lc_req.r_ready &&
        axi_g6lc_resp.r_valid &&
        axi_g6lc_resp.r.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR}) begin
        $warning("R Response Errored id=%0d addr=%h resp=%0d",
                 axi_g6lc_resp.r.id, ar_addr_by_id[axi_g6lc_resp.r.id],
                 axi_g6lc_resp.r.resp);
      end
      if (axi_g6lc_req.b_ready &&
        axi_g6lc_resp.b_valid &&
        axi_g6lc_resp.b.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR}) begin
        $warning("B Response Errored id=%0d addr=%h resp=%0d",
                 axi_g6lc_resp.b.id, aw_addr_by_id[axi_g6lc_resp.b.id],
                 axi_g6lc_resp.b.resp);
      end
    end
  end

    g6lc_iti #(
        .G6LCCfg   (G6LCCfg),
        .CAUSE_LEN  (iti_pkg::CAUSE_LEN),
        .ITYPE_LEN (iti_pkg::ITYPE_LEN),
        .IRETIRE_LEN (iti_pkg::IRETIRE_LEN),
        .block_mode(0),
        .rvfi_to_iti_t(rvfi_to_iti_t),
        .iti_to_encoder_t(iti_to_encoder_t)
    ) i_g6lc_iti (
        .clk_i  (clk_i),
        .rst_ni (ndmreset_n),
        // inputs from rvfi
        .valid_i(rvfi_to_iti.valid),
        .rvfi_to_iti_i(rvfi_to_iti),
        .valid_o(),
        .iti_to_encoder_o(iti_to_encoder)
    );

    logic                    packet_valid;
    te_pkg::it_packet_type_e [0:0] packet_type;
    logic [te_pkg::P_LEN-1:0] packet_length;
    logic [te_pkg::PAYLOAD_LEN-1:0] packet_payload;

    logic                           encap_valid;
    encap_pkg::encap_fifo_entry_s   encap_fifo_entry_i;
    encap_pkg::encap_fifo_entry_s   encap_fifo_entry_o;
    logic                           encap_fifo_full;
    logic                           encap_fifo_empty;
    logic                           encap_fifo_pop;

    rv_tracer #(
        .N(1),
        .ONLY_BRANCHES(1)
    ) i_encoder(
        .clk_i               (clk_i),
        .rst_ni              (rst_ni),
        .valid_i             (iti_to_encoder.valid),
        .itype_i             (iti_to_encoder.itype),
        .cause_i             (iti_to_encoder.cause),
        .tval_i              (iti_to_encoder.tval),
        .priv_i              (iti_to_encoder.priv),
        .iaddr_i             (iti_to_encoder.iaddr),
        .iretire_i           (iti_to_encoder.iretire),
        .ilastsize_i         (iti_to_encoder.ilastsize),
        .time_i              (iti_to_encoder.cycles),
        .tvec_i              ('0),
        .epc_i               ('0),
        // Backpressure when the TB encapsulator FIFO is full (dense CF streams
        // used to $stop on fifo_v3 full_write with ready hardwired to 1).
        .encapsulator_ready_i(~encap_fifo_full),
        .paddr_i             ('0),
        .pwrite_i            ('0),
        .psel_i              ('0),
        .penable_i           ('0),
        .pwdata_i            ('0),
        .packet_valid_o      (packet_valid),
        .packet_type_o       (packet_type),
        .packet_length_o     (packet_length),
        .packet_payload_o    (packet_payload),
        .stall_o             (),
        .pready_o            (),
        .prdata_o            ()
    );

    encapsulator i_encapsulator (
        .clk_i              (clk_i),
        .valid_i            (packet_valid),
        .packet_length_i    (packet_length),
        .flow_i             ('0),
        .timestamp_present_i('1),
        //.srcid_i(),
        .timestamp_i        (rvfi_to_iti.cycles),
        //.type_i(),
        .trace_payload_i    (packet_payload),
        .valid_o            (encap_valid),
        .encap_fifo_entry_o (encap_fifo_entry_i)
    );

    fifo_v3 # (
        .DEPTH(16),
        .dtype(encap_pkg::encap_fifo_entry_s)
    ) i_fifo_encap (
        .clk_i     (clk_i),
        .rst_ni    (rst_ni),
        .flush_i   ('0),
        .testmode_i('0),
        .full_o    (encap_fifo_full),
        .empty_o   (encap_fifo_empty),
        .usage_o   (),
        .data_i    (encap_fifo_entry_i),
        .push_i    (encap_valid && !encap_fifo_full),
        .data_o    (encap_fifo_entry_o),
        .pop_i     (encap_fifo_pop)
    );
    localparam DATA_LEN = 8;

    logic                           slicer_valid;
    logic [DATA_LEN-1:0]            slice;
    logic [$clog2(DATA_LEN)-4:0]    valid_bytes;

    slicer_DPTI #(
        .SLICE_LEN(DATA_LEN),
        .NO_TIME ('0)
    ) i_slicer (
        .clk_i             (clk_i),
        .rst_ni            (rst_ni),
        .valid_i           (!encap_fifo_empty),
        .encap_fifo_entry_i(encap_fifo_entry_o),
        .fifo_full_i       ('0), // usrFull DPTI in g6lc_xilinx
        .valid_o           (slicer_valid),
        .slice_o           (slice),
        .done_o            (encap_fifo_pop)
    );

  g6lc_rvfi #(
      .G6LCCfg   (G6LCCfg),
      .rvfi_instr_t(rvfi_instr_t),
      .rvfi_csr_t(rvfi_csr_t),
      .rvfi_probes_instr_t(rvfi_probes_instr_t),
      .rvfi_probes_csr_t(rvfi_probes_csr_t),
      .rvfi_probes_t(rvfi_probes_t),
      .rvfi_to_iti_t(rvfi_to_iti_t)
  ) i_g6lc_rvfi (
      .clk_i        (clk_i),
      .rst_ni       (rst_ni),
      .rvfi_probes_i(rvfi_probes),
      .rvfi_instr_o (rvfi_instr),
      .rvfi_to_iti_o   (rvfi_to_iti),
      .rvfi_csr_o   (rvfi_csr),
      .rvfi_hart_o  (rvfi_hart)
  );

  rvfi_tracer  #(
    .G6LCCfg(G6LCCfg),
    .rvfi_instr_t(rvfi_instr_t),
    .rvfi_csr_t(rvfi_csr_t),
    //
    .HART_ID(hart_id),
    .DEBUG_START(0),
    .DEBUG_STOP(0)
  ) i_rvfi_tracer (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .rvfi_i(rvfi_instr),
    .rvfi_csr_i(rvfi_csr),
    .rvfi_hart_i(rvfi_hart),
    .end_of_test_o(core_tracer_exit[0])
  );

`ifdef SPIKE_TANDEM
  assign tracer_exit = core_tracer_exit[0];
`else
  always_comb begin : mc_exit_select
    tracer_exit = '0;
    for (int unsigned c = 0; c < NR_CORES; c++) begin
      if (core_tracer_exit[c][0] &&
          (!tracer_exit[0] || ((|core_tracer_exit[c][31:1]) && !(|tracer_exit[31:1]))))
        tracer_exit = core_tracer_exit[c];
    end
  end
`endif

  //  Secondary-core trace visibility.
  //
  //  `g6lc_cluster` forwards only core 0's probes on its scalar `rvfi_probes_o`
  //  (`assign rvfi_probes_o = core_rvfi[0];`), so every trace-based check above â
  //  including the "Simulation terminated" marker the regression classifier treats
  //  as proof a run really finished â is blind to cores 1..N-1. That is how a
  //  secondary-core problem can hide indefinitely, and it is the observability
  //  requirement in AGENTS.md 0.1(6).
  //
  //  Widening that port is an RTL interface change with a wide blast radius: it is
  //  consumed by g6lc_hart.sv, the Xilinx and Altera tops, g6lc_gate_tb and the APU
  //  benches, and a missing pin is an error here (%Error-PINMISSING), so every
  //  instantiation would have to change. This observer closes the visibility half
  //  with no RTL change at all, by tapping the cluster's per-core probe array
  //  hierarchically from the testbench.
  //
  //  Deliberately NOT wired to end_of_test: core 0's `tracer_exit` drives
  //  `rvfi_exit` and therefore simulation termination, so a secondary core reaching
  //  its own halt must not end the run. These tracers observe; they never terminate.
  //  Multi-core VERDICT, not just visibility.
  //
  //  The pass criterion is core 0's `tracer_exit`, so a run in which a secondary
  //  core never executed a single instruction still reported SUCCESS. That is not a
  //  hypothetical: this review spent a long stretch unable to tell "hart 1 never
  //  ran" from "hart 1 ran but the shared line was stale", precisely because no
  //  verdict covered the secondary cores.
  //
  //  So every instantiated core must retire at least one instruction by the time
  //  core 0 declares the test over. That is deliberately the weakest useful
  //  criterion: a secondary core parked in an idle loop is indistinguishable from a
  //  hung one without test-specific knowledge, so requiring progress at the end
  //  would fail legitimate tests, while requiring "it ran at all" cannot.
  //
  //  It is safe for every configuration here: the bootrom sends ALL harts to
  //  DRAM_BASE with no parking, so even a single-hart test executes the mhartid
  //  check on each core before branching. With NR_CORES == 1 the check is empty.
  //  On multi-core SMT targets the cluster additionally clock-holds secondary
  //  cores until an IPI or a bounded counter releases them; a never-retired
  //  secondary there is an expected hold (exit 125), not a hang.
  logic [NR_CORES-1:0] core_retired;
  logic [NR_CORES-1:0] mc_retire_pulse;
  logic [NR_CORES-1:0] mc_hang_frozen;
  assign mc_hang_frozen[0] = 1'b0;
  logic [NR_CORES-1:0] mc_held;
  assign mc_held[0] = 1'b0;
  if ((NR_CORES > 1) && (G6LCCfg.NrHarts > 1)) begin : gen_hold_probe
    for (genvar c = 1; c < NR_CORES; c++) begin : gen_core_hold
      assign mc_held[c] = !i_cluster.gen_core[c].gen_boot_icg.rel;
    end
  end else begin : gen_no_hold_probe
    for (genvar c = 1; c < NR_CORES; c++) begin : gen_core_free
      assign mc_held[c] = 1'b0;
    end
  end
  logic mc_all_silent_held;
  assign mc_all_silent_held = ((~core_retired & ~mc_held) == '0);

  //  Injected-error control for the verdict itself. A verdict that has never been
  //  observed to fail is indistinguishable from one that cannot fail -- the exact
  //  trap this review keeps finding in its own controls. +mc_verdict_fault makes the
  //  secondary cores appear silent, so a normally-passing test must come out as a
  //  multi-core failure with exit code 127.
  logic mc_fault_inject;
  initial mc_fault_inject = $test$plusargs("mc_verdict_fault");

  //  An explicit reduction loop, not `rvfi_instr[N-1:0].valid`: a range on the
  //  instance part of a dotted reference is illegal SystemVerilog.
  logic core0_any_retire;
  always_comb begin
    core0_any_retire = 1'b0;
    for (int unsigned i = 0; i < G6LCCfg.NrCommitPorts; i++)
      core0_any_retire |= rvfi_instr[i].valid;
  end

  assign mc_retire_pulse[0] = core0_any_retire;

  always_comb begin
    mc_retire_is_wfi[0] = 1'b0;
    for (int unsigned i = 0; i < G6LCCfg.NrCommitPorts; i++)
      if (rvfi_instr[i].valid && rvfi_instr[i].insn == MC_WFI_INSN) mc_retire_is_wfi[0] = 1'b1;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : mc_retire_track
    if (!rst_ni) core_retired[0] <= 1'b0;
    else if (core0_any_retire) core_retired[0] <= 1'b1;
  end

  for (genvar c = 1; c < NR_CORES; c++) begin : gen_secondary_trace
    rvfi_csr_t                                sec_rvfi_csr;
    logic [G6LCCfg.NrCommitPorts-1:0][7:0] sec_rvfi_hart;
    rvfi_instr_t [G6LCCfg.NrCommitPorts-1:0]  sec_rvfi_instr;
    rvfi_to_iti_t                             sec_rvfi_to_iti;

    g6lc_rvfi #(
        .G6LCCfg   (G6LCCfg),
        .rvfi_instr_t(rvfi_instr_t),
        .rvfi_csr_t(rvfi_csr_t),
        .rvfi_probes_instr_t(rvfi_probes_instr_t),
        .rvfi_probes_csr_t(rvfi_probes_csr_t),
        .rvfi_probes_t(rvfi_probes_t),
        .rvfi_to_iti_t(rvfi_to_iti_t)
    ) i_g6lc_rvfi_sec (
        .clk_i        (clk_i),
        .rst_ni       (rst_ni),
        .rvfi_probes_i(i_cluster.core_rvfi[c]),
        .rvfi_instr_o (sec_rvfi_instr),
        .rvfi_to_iti_o(sec_rvfi_to_iti),
        .rvfi_csr_o   (sec_rvfi_csr),
        .rvfi_hart_o  (sec_rvfi_hart)
    );

    rvfi_tracer #(
        .G6LCCfg(G6LCCfg),
        .rvfi_instr_t(rvfi_instr_t),
        .rvfi_csr_t(rvfi_csr_t),
        .HART_ID(8'(c * ((G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts))),
        .DEBUG_START(0),
        .DEBUG_STOP(0)
    ) i_rvfi_tracer_sec (
        .clk_i(clk_i),
        .rst_ni(rst_ni),
        .rvfi_i(sec_rvfi_instr),
        .rvfi_csr_i(sec_rvfi_csr),
        .rvfi_hart_i(sec_rvfi_hart),
        .end_of_test_o(core_tracer_exit[c]  /* observer only: must not terminate the simulation */)
    );

    logic sec_any_retire;
    always_comb begin
      sec_any_retire = 1'b0;
      for (int unsigned i = 0; i < G6LCCfg.NrCommitPorts; i++)
        sec_any_retire |= sec_rvfi_instr[i].valid;
    end

    assign mc_retire_pulse[c] = sec_any_retire;

    always_comb begin
      mc_retire_is_wfi[c] = 1'b0;
      for (int unsigned i = 0; i < G6LCCfg.NrCommitPorts; i++)
        if (sec_rvfi_instr[i].valid && sec_rvfi_instr[i].insn == MC_WFI_INSN)
          mc_retire_is_wfi[c] = 1'b1;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : mc_retire_track_sec
      if (!rst_ni) core_retired[c] <= 1'b0;
      else if (sec_any_retire && !mc_fault_inject) core_retired[c] <= 1'b1;
    end

    //  Freeze this core's observed liveness once it has started, simulating a hang.
    always_ff @(posedge clk_i or negedge rst_ni) begin : mc_hang_fault_track
      if (!rst_ni) mc_hang_frozen[c] <= 1'b0;
      else if (mc_hang_fault_inject && core_retired[c]) mc_hang_frozen[c] <= 1'b1;
    end
  end

  //  Per-core retirement-gap measurement.
  //
  //  The verdict above only asks whether a core EVER retired, so a core that runs
  //  and then hangs still passes. The obvious fix -- require recent retirement --
  //  needs a threshold, and a threshold picked without data is a guess that will
  //  either miss hangs or fail legitimate stalls. So this measures the largest gap
  //  between retirements per core and reports it; the number decides whether a hard
  //  bound is defensible.
  //
  //  An idle park loop KEEPS RETIRING (it retires its own branch every few cycles),
  //  which is what makes a gap bound workable at all: a parked core and a hung core
  //  are distinguishable here, unlike by PC alone.
  //
  //  MEASURED before choosing the bound, across the cross-core tests, the
  //  miss-streaming stress and the single-hart suite: the largest gap anywhere is
  //  **71 cycles**, and cores parked in a loop show 23-30. MC_GAP_LIMIT is set two
  //  orders of magnitude above that, so it cannot fire on a cache miss, a DRAM
  //  stall or a park -- only on a core that has genuinely stopped.
  //
  //  WFI is the one legitimate way to stop retiring. It is excluded by the
  //  INSTRUCTION, read from RVFI, rather than by a hierarchical reference to
  //  `csr_regfile.wfi_q`: the register path runs through `gen_std` or `gen_acc`
  //  depending on configuration, and this review has already been bitten once by a
  //  probe wired to a hierarchy that moved (`i_g6lc_icache`).
  //  WFI = 0x10500073. A core whose LAST retirement was a WFI is asleep by
  //  instruction, not hung, and is exempt from the gap bound.
  localparam logic [31:0] MC_WFI_INSN  = 32'h1050_0073;
  localparam int unsigned MC_GAP_LIMIT = 5000;

  int unsigned mc_gap_cur   [NR_CORES];
  int unsigned mc_gap_max   [NR_CORES];
  logic        mc_last_wfi  [NR_CORES];
  logic [NR_CORES-1:0] mc_retire_is_wfi;
  logic [NR_CORES-1:0] mc_core_wfi;
  for (genvar c = 0; c < NR_CORES; c++) begin : gen_mc_wfi
    assign mc_core_wfi[c] = mc_last_wfi[c] || (!mc_hang_frozen[c] && i_cluster.core_wfi_all[c]);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : mc_gap_track
    if (!rst_ni) begin
      for (int unsigned c = 0; c < NR_CORES; c++) begin
        mc_gap_cur[c]  <= 0;
        mc_gap_max[c]  <= 0;
        mc_last_wfi[c] <= 1'b0;
      end
    end else begin
      for (int unsigned c = 0; c < NR_CORES; c++) begin
        //  Only count once a core has started: the pre-boot gap is not a hang.
        if (core_retired[c]) begin
          if (mc_retire_pulse[c] && !mc_hang_frozen[c]) begin
            if (mc_gap_cur[c] > mc_gap_max[c]) mc_gap_max[c] <= mc_gap_cur[c];
            mc_gap_cur[c]  <= 0;
            mc_last_wfi[c] <= mc_retire_is_wfi[c];
          end else if (!ckpt_core_pause && !mc_core_wfi[c]) begin
            mc_gap_cur[c] <= mc_gap_cur[c] + 1;
          end
        end
      end
    end
  end

  //  A core is hung if it started, has not retired for MC_GAP_LIMIT cycles, and is
  //  not asleep in WFI. +mc_hang_fault freezes the secondaries' retire pulse once
  //  they have started, which is the injected-error control for this check: without
  //  it, a bound that never fires is indistinguishable from one that cannot.
  logic mc_hang_fault_inject;
  initial mc_hang_fault_inject = $test$plusargs("mc_hang_fault");

  logic mc_any_hung;
  always_comb begin
    mc_any_hung = 1'b0;
    for (int unsigned c = 0; c < NR_CORES; c++)
      if (core_retired[c] && !mc_core_wfi[c] && mc_gap_cur[c] >= MC_GAP_LIMIT)
        mc_any_hung = 1'b1;
  end

  //  Observer-only cache counters. l2_hit_o/l2_miss_o/l2_bypass_o are
  //  single-cycle pulses inside g6lc_l2_top; l3_hit_o/l3_miss_o are cluster
  //  outputs. The l2 hit/bypass taps are hierarchical because the cluster does
  //  not forward them; gen_l2 exists iff L2_ENABLE || G6LCCfg.L2En and the TB
  //  passes L2_ENABLE=G6LCCfg.L2En, so the guard mirrors that condition.
  //pragma translate_off
  longint unsigned mc_cnt_l2_hit, mc_cnt_l2_miss, mc_cnt_l2_bypass,
                   mc_cnt_l3_hit, mc_cnt_l3_miss,
                   mc_cnt_l1_acc, mc_cnt_l1_miss,
                   mc_cnt_l2_selfinv, mc_cnt_l3_selfinv,
                   mc_cnt_l2_wupd, mc_cnt_l3_wupd,
                   mc_cnt_l2_wtrk_full, mc_cnt_l2_line_hold,
                   mc_cnt_l2_posted, mc_cnt_l2_rdtrk,
                   mc_cnt_l2_hold_r1, mc_cnt_l2_hold_r1_wu,
                   mc_cnt_l2_hold_r2, mc_cnt_hub_aw_sc, mc_cnt_hub_ar_hold,
                   mc_cnt_hub_aw_hold_slot, mc_cnt_hub_aw_hold_other,
                   mc_cnt_net_inval_req, mc_cnt_net_inval_done;
  // T9h/M5: L2/L3 prefetcher pulses.
  int unsigned mc_cnt_l2_pf_issue, mc_cnt_l2_pf_useful, mc_cnt_l2_pf_drop;
  int unsigned mc_cnt_l2_pf_dtag, mc_cnt_l2_pf_dinflt, mc_cnt_l2_pf_dwtrk,
               mc_cnt_l2_pf_dway, mc_cnt_l2_pf_dmshr;
  int unsigned mc_cnt_l3_pf_issue, mc_cnt_l3_pf_useful, mc_cnt_l3_pf_drop;
  int unsigned mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy, mc_cnt_l3_pf_quietblk;
  int unsigned mc_cnt_l3_pf_usehit, mc_cnt_l3_pf_usemerge;
  int unsigned mc_cnt_l3_pf_dtag, mc_cnt_l3_pf_dinflt, mc_cnt_l3_pf_dwtrk,
               mc_cnt_l3_pf_dway, mc_cnt_l3_pf_dmshr;
  // Level count of cycles the shared L2 MSHR is completely occupied. With
  // MSHR_DEPTH=2 this directly measures lost demand/prefetch memory-level
  // parallelism; it is a level, unlike the fill hit/miss event pulses.
  int unsigned mc_cnt_l2_mshr_full;
  int unsigned mc_cnt_l2_mshr_occ0, mc_cnt_l2_mshr_occ1, mc_cnt_l2_mshr_occ2, mc_cnt_l2_mshr_occ3p;
  // T26: hub_aw_hold_other split by blocker (sim-only hierarchical reads of the
  // hub's gen_cluster state): raw W-owner queue occupancy (wbusy), actual
  // W-owner FIFO full admission backpressure (wqfull), snoop-signature wait,
  // invalidation-retention admission, mem-side !aw_ready, or an RR loss to
  // another core; plus the AW/W fire counts (store-path throughput).
  int unsigned mc_cnt_hub_aw_wbusy, mc_cnt_hub_aw_wqfull, mc_cnt_hub_aw_sigwait,
               mc_cnt_hub_aw_inv, mc_cnt_hub_aw_mem, mc_cnt_hub_aw_rr,
               mc_cnt_hub_aw_fire, mc_cnt_hub_ar_fire;
  logic mc_hub_aw_wbusy_obs, mc_hub_aw_wqfull_obs, mc_hub_aw_sigwait_obs,
        mc_hub_aw_inv_obs, mc_hub_aw_mem_obs, mc_hub_aw_rr_obs,
        mc_hub_aw_fire_obs, mc_hub_ar_fire_obs, mc_hub_aw_anyheld;
  logic mc_l2_pf_issue_obs, mc_l2_pf_useful_obs, mc_l2_pf_drop_obs;
  logic mc_l2_pf_dtag_obs, mc_l2_pf_dinflt_obs, mc_l2_pf_dwtrk_obs,
        mc_l2_pf_dway_obs, mc_l2_pf_dmshr_obs;
  logic mc_l3_pf_issue_obs, mc_l3_pf_useful_obs, mc_l3_pf_drop_obs;
  logic mc_l3_pf_cand_obs, mc_l3_pf_wait_obs, mc_l3_pf_noport_obs, mc_l3_pf_probebusy_obs, mc_l3_pf_quietblk_obs;
  logic mc_l3_pf_dtag_obs, mc_l3_pf_dinflt_obs, mc_l3_pf_dwtrk_obs,
        mc_l3_pf_dway_obs, mc_l3_pf_dmshr_obs;
  logic mc_l2_hit_obs, mc_l2_bypass_obs, mc_l2_selfinv_obs, mc_l3_selfinv_obs,
        mc_l2_mshr_full_obs,
        mc_l2_mshr_occ0_obs, mc_l2_mshr_occ1_obs, mc_l2_mshr_occ2_obs, mc_l2_mshr_occ3p_obs,
        mc_l2_wupd_obs, mc_l3_wupd_obs,
        mc_l2_wtrk_full_obs, mc_l2_line_hold_obs, mc_l2_posted_obs,
        mc_l2_rdtrk_obs,
        mc_l2_hold_r1_obs, mc_l2_hold_r1_wu_obs, mc_l2_hold_r2_obs,
        mc_hub_aw_sc_obs, mc_hub_ar_obs,
        mc_hub_aw_hold_slot_obs, mc_hub_aw_hold_other_obs;
  if (G6LCCfg.L2En) begin : gen_mc_cache_l2
    assign mc_l2_hit_obs    = i_cluster.gen_l2.i_l2.l2_hit_o;
    assign mc_l2_bypass_obs = i_cluster.gen_l2.i_l2.l2_bypass_o;
    assign mc_l2_mshr_full_obs = i_cluster.gen_l2.i_l2.l2_mshr_full_o;
    assign mc_l2_mshr_occ0_obs = (i_cluster.gen_l2.i_l2.gen_l2.fifo_cnt_q == 0);
    assign mc_l2_mshr_occ1_obs = (i_cluster.gen_l2.i_l2.gen_l2.fifo_cnt_q == 1);
    assign mc_l2_mshr_occ2_obs = (i_cluster.gen_l2.i_l2.gen_l2.fifo_cnt_q == 2);
    assign mc_l2_mshr_occ3p_obs = (i_cluster.gen_l2.i_l2.gen_l2.fifo_cnt_q >= 3);
    // l2_selfinv_hit_o: inval-match (WT write self-inval or L3 back-inval)
    // actually cleared a live line â "lines purged by writes".
    assign mc_l2_selfinv_obs = i_cluster.gen_l2.i_l2.l2_selfinv_hit_o;
    // l2_wupdate_o: a forwarded write merged into a resident line
    // (WRITE_UPDATE) instead of purging it.
    assign mc_l2_wupd_obs = i_cluster.gen_l2.i_l2.l2_wupdate_o;
    // T9b posted-write tracker observability; T9c/M1c hold-cycle split.
    assign mc_l2_wtrk_full_obs = i_cluster.gen_l2.i_l2.l2_wtrk_full_o;
    assign mc_l2_line_hold_obs = i_cluster.gen_l2.i_l2.l2_wtrk_line_hold_o;
    assign mc_l2_hold_r1_obs   = i_cluster.gen_l2.i_l2.l2_hold_r1_o;
    assign mc_l2_hold_r1_wu_obs = i_cluster.gen_l2.i_l2.l2_hold_r1_wu_o;
    assign mc_l2_hold_r2_obs   = i_cluster.gen_l2.i_l2.l2_hold_r2_o;
    assign mc_l2_posted_obs    = i_cluster.gen_l2.i_l2.l2_posted_o;
    assign mc_l2_rdtrk_obs     = i_cluster.gen_l2.i_l2.l2_rdtrk_o;
    // T9h/M5 prefetcher pulses (constant 0 when PF_EN=0).
    assign mc_l2_pf_issue_obs  = i_cluster.gen_l2.i_l2.l2_pf_issue_o;
    assign mc_l2_pf_useful_obs = i_cluster.gen_l2.i_l2.l2_pf_useful_o;
    assign mc_l2_pf_drop_obs   = i_cluster.gen_l2.i_l2.l2_pf_drop_o;
    // Same one-hot drop-cause census as the L3 instance. This separates
    // benign demand/in-flight duplication from the capacity/no-way drops
    // expected in the non-PF_EVICT_OK shared L2.
    assign mc_l2_pf_dtag_obs   = mc_l2_pf_drop_obs &&
                                 i_cluster.gen_l2.i_l2.gen_l2.tag_hit;
    assign mc_l2_pf_dinflt_obs = mc_l2_pf_drop_obs &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.tag_hit &&
                                 i_cluster.gen_l2.i_l2.gen_l2.mshr_lookup_hit;
    assign mc_l2_pf_dwtrk_obs  = mc_l2_pf_drop_obs &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.mshr_lookup_hit &&
                                 i_cluster.gen_l2.i_l2.gen_l2.wtrk_line0_match;
    assign mc_l2_pf_dway_obs   = mc_l2_pf_drop_obs &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.wtrk_line0_match &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.pf_way_ok;
    assign mc_l2_pf_dmshr_obs  = mc_l2_pf_drop_obs &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l2.i_l2.gen_l2.wtrk_line0_match &&
                                 i_cluster.gen_l2.i_l2.gen_l2.pf_way_ok;
  end else begin : gen_mc_cache_nol2
    assign mc_l2_hit_obs    = 1'b0;
    assign mc_l2_bypass_obs = 1'b0;
    assign mc_l2_mshr_full_obs = 1'b0;
    assign mc_l2_mshr_occ0_obs = 1'b0;
    assign mc_l2_mshr_occ1_obs = 1'b0;
    assign mc_l2_mshr_occ2_obs = 1'b0;
    assign mc_l2_mshr_occ3p_obs = 1'b0;
    assign mc_l2_selfinv_obs = 1'b0;
    assign mc_l2_wupd_obs = 1'b0;
    assign mc_l2_wtrk_full_obs = 1'b0;
    assign mc_l2_line_hold_obs = 1'b0;
    assign mc_l2_hold_r1_obs = 1'b0;
    assign mc_l2_hold_r1_wu_obs = 1'b0;
    assign mc_l2_hold_r2_obs = 1'b0;
    assign mc_l2_posted_obs = 1'b0;
    assign mc_l2_rdtrk_obs = 1'b0;
    assign mc_l2_pf_issue_obs = 1'b0;
    assign mc_l2_pf_useful_obs = 1'b0;
    assign mc_l2_pf_drop_obs = 1'b0;
    assign mc_l2_pf_dtag_obs = 1'b0;
    assign mc_l2_pf_dinflt_obs = 1'b0;
    assign mc_l2_pf_dwtrk_obs = 1'b0;
    assign mc_l2_pf_dway_obs = 1'b0;
    assign mc_l2_pf_dmshr_obs = 1'b0;
  end
  // R2 same-core share: the L2 sees hub slot ids, so the core attribution
  // lives at the hub (gen_hub exists iff NrCores > 1 â IDENTITY_FAST=1).
  if (G6LCCfg.NrCores > 1) begin : gen_mc_hub_sc
    assign mc_hub_aw_sc_obs = i_cluster.gen_hub.i_hub.hub_aw_sc_collide_o;
    // T9e/M1d: hub-side read-behind-write hold (ar_wr_line_live).
    assign mc_hub_ar_obs   = i_cluster.gen_hub.i_hub.hub_ar_wr_hold_o;
    // T10c/N4: actual AW holds at a core port, split by blocker.
    assign mc_hub_aw_hold_slot_obs  = i_cluster.gen_hub.i_hub.hub_aw_hold_slot_o;
    assign mc_hub_aw_hold_other_obs = i_cluster.gen_hub.i_hub.hub_aw_hold_other_o;
    always_comb begin
      mc_hub_aw_anyheld = 1'b0;
      for (int c = 0; c < G6LCCfg.NrCores; c++)
        if (i_cluster.gen_hub.i_hub.core_req_i[c].aw_valid &&
            !i_cluster.gen_hub.i_hub.core_resp_o[c].aw_ready)
          mc_hub_aw_anyheld = 1'b1;
    end
    // wbusy is only the raw occupancy diagnostic after the W-owner FIFO
    // change; the admission blocker is wq_full. Attribute the remaining
    // no-grant causes in the same order in which they gate aw_grant so the
    // split does not charge every overlapping hold to W occupancy.
    assign mc_hub_aw_wbusy_obs  = mc_hub_aw_anyheld && i_cluster.gen_hub.i_hub.gen_cluster.w_busy_q;
    assign mc_hub_aw_wqfull_obs = mc_hub_aw_anyheld &&
                                  !(i_cluster.gen_hub.i_hub.gen_cluster.aw_ot_full ||
                                    !i_cluster.gen_hub.i_hub.gen_cluster.aw_have_free) &&
                                  i_cluster.gen_hub.i_hub.gen_cluster.wq_full;
    assign mc_hub_aw_inv_obs    = mc_hub_aw_anyheld &&
                                  !(i_cluster.gen_hub.i_hub.gen_cluster.aw_ot_full ||
                                    !i_cluster.gen_hub.i_hub.gen_cluster.aw_have_free) &&
                                  !i_cluster.gen_hub.i_hub.gen_cluster.wq_full &&
                                  i_cluster.gen_hub.i_hub.gen_cluster.aw_may_invalidate &&
                                  i_cluster.gen_hub.i_hub.gen_cluster.inv_pend_valid_q &&
                                  !i_cluster.gen_hub.i_hub.gen_cluster.aw_grant;
    assign mc_hub_aw_sigwait_obs = mc_hub_aw_anyheld &&
                                   !(i_cluster.gen_hub.i_hub.gen_cluster.aw_ot_full ||
                                     !i_cluster.gen_hub.i_hub.gen_cluster.aw_have_free) &&
                                   !i_cluster.gen_hub.i_hub.gen_cluster.wq_full &&
                                   !(i_cluster.gen_hub.i_hub.gen_cluster.aw_may_invalidate &&
                                     i_cluster.gen_hub.i_hub.gen_cluster.inv_pend_valid_q) &&
                                   !(i_cluster.gen_hub.i_hub.gen_cluster.sig_pending_q &&
                                     (i_cluster.gen_hub.i_hub.gen_cluster.sig_done_q ||
                                      i_cluster.gen_hub.i_hub.gen_cluster.sig_result_valid)) &&
                                   !i_cluster.gen_hub.i_hub.gen_cluster.aw_grant;
    assign mc_hub_aw_mem_obs   = mc_hub_aw_anyheld && i_cluster.gen_hub.i_hub.gen_cluster.aw_grant &&
                                 !i_cluster.gen_hub.i_hub.mem_resp_i.aw_ready;
    assign mc_hub_aw_rr_obs    = mc_hub_aw_anyheld && i_cluster.gen_hub.i_hub.gen_cluster.aw_grant &&
                                 i_cluster.gen_hub.i_hub.mem_resp_i.aw_ready;
    assign mc_hub_aw_fire_obs  = i_cluster.gen_hub.i_hub.gen_cluster.aw_fire;
    assign mc_hub_ar_fire_obs  = i_cluster.gen_hub.i_hub.gen_cluster.ar_fire;
  end else begin : gen_mc_hub_nosc
    assign mc_hub_aw_sc_obs = 1'b0;
    assign mc_hub_ar_obs   = 1'b0;
    assign mc_hub_aw_hold_slot_obs  = 1'b0;
    assign mc_hub_aw_hold_other_obs = 1'b0;
    assign mc_hub_aw_anyheld = 1'b0;
    assign mc_hub_aw_wbusy_obs = 1'b0;
    assign mc_hub_aw_wqfull_obs = 1'b0;
    assign mc_hub_aw_sigwait_obs = 1'b0;
    assign mc_hub_aw_inv_obs = 1'b0;
    assign mc_hub_aw_mem_obs = 1'b0;
    assign mc_hub_aw_rr_obs = 1'b0;
    assign mc_hub_aw_fire_obs = 1'b0;
    assign mc_hub_ar_fire_obs = 1'b0;
  end
  if (G6LCCfg.L3En) begin : gen_mc_cache_l3
    assign mc_l3_selfinv_obs = i_cluster.gen_l3.i_l3.l3_selfinv_hit_o;
    assign mc_l3_wupd_obs = i_cluster.gen_l3.i_l3.l3_wupdate_o;
    assign mc_l3_pf_issue_obs  = i_cluster.gen_l3.i_l3.l3_pf_issue_o;
    assign mc_l3_pf_useful_obs = i_cluster.gen_l3.i_l3.l3_pf_useful_o;
    assign mc_l3_pf_drop_obs   = i_cluster.gen_l3.i_l3.l3_pf_drop_o;
    // Prefetch-probe starvation census: candidate-offer cycles, uncaptured
    // offer cycles, offer cycles blocked with no probe already in flight, and
    // offer cycles waiting behind an in-flight probe. These are level counts,
    // unlike issue/useful/drop pulses.
    assign mc_l3_pf_cand_obs      = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld;
    assign mc_l3_pf_wait_obs      = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld &&
                                    !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_capture;
    assign mc_l3_pf_noport_obs    = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld &&
                                    !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_probe_q &&
                                    !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_launch_ok;
    assign mc_l3_pf_probebusy_obs = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld &&
                                    i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_probe_q;
    // Quiet-window suppression is otherwise invisible because cand_valid_o is
    // gated low: count internally armed candidates held solely by the quiet timer.
    assign mc_l3_pf_quietblk_obs  = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.gen_pf.i_pf.cnd_vld_q &&
                                    (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.gen_pf.i_pf.quiet_q != '0);
    // One-hot drop-cause census in the same cycle as l3_pf_drop_o. The first
    // three causes are explicit tag/MSHR/write-tracker probe results. If none
    // of them blocks, pf_way_ok isolates way occupancy from the final MSHR
    // reserve/full threshold without needing hierarchical localparam refs.
    assign mc_l3_pf_dtag_obs   = mc_l3_pf_drop_obs &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit;
    assign mc_l3_pf_dinflt_obs = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit;
    assign mc_l3_pf_dwtrk_obs  = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match;
    assign mc_l3_pf_dway_obs   = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_way_ok;
    assign mc_l3_pf_dmshr_obs  = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_way_ok;
  end else begin : gen_mc_cache_nol3
    assign mc_l3_selfinv_obs = 1'b0;
    assign mc_l3_wupd_obs = 1'b0;
    assign mc_l3_pf_issue_obs = 1'b0;
    assign mc_l3_pf_useful_obs = 1'b0;
    assign mc_l3_pf_drop_obs = 1'b0;
    assign mc_l3_pf_cand_obs = 1'b0;
    assign mc_l3_pf_wait_obs = 1'b0;
    assign mc_l3_pf_noport_obs = 1'b0;
    assign mc_l3_pf_probebusy_obs = 1'b0;
    assign mc_l3_pf_quietblk_obs = 1'b0;
    assign mc_l3_pf_dtag_obs = 1'b0;
    assign mc_l3_pf_dinflt_obs = 1'b0;
    assign mc_l3_pf_dwtrk_obs = 1'b0;
    assign mc_l3_pf_dway_obs = 1'b0;
    assign mc_l3_pf_dmshr_obs = 1'b0;
  end
  // L1 D$ lookup census. Accesses are core-side request grants on the three
  // architectural ports (PTW/load/store as presented by g6lc_core). Misses are
  // per-port miss-interface acceptances inside the WT D$, so a replayed or
  // merged demand miss still counts as a missing lookup rather than only as a
  // newly allocated MSHR entry. This is observability only; the hierarchy tap
  // is compiled out for synthesis by the surrounding translate_off region.
  logic [NR_CORES-1:0][1:0] mc_l1_acc_cnt_obs, mc_l1_miss_cnt_obs;
  int unsigned mc_l1_acc_inc, mc_l1_miss_inc;
  for (genvar c = 0; c < NR_CORES; c++) begin : gen_mc_l1_tap
    if (!G6LCCfg.EnableAccelerator && (G6LCCfg.DCacheType == config_pkg::WT)) begin : gen_wt_tap
      assign mc_l1_acc_cnt_obs[c] =
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_ex_cache[0].data_req &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_cache_ex[0].data_gnt) ? 2'd1 : 2'd0) +
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_ex_cache[1].data_req &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_cache_ex[1].data_gnt) ? 2'd1 : 2'd0) +
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_ex_cache[2].data_req &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.dcache_req_ports_cache_ex[2].data_gnt) ? 2'd1 : 2'd0);
      assign mc_l1_miss_cnt_obs[c] =
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_req[0] &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_ack[0]) ? 2'd1 : 2'd0) +
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_req[1] &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_ack[1]) ? 2'd1 : 2'd0) +
          ((i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_req[3] &&
            i_cluster.gen_core[c].i_g6lc.gen_std.i_g6lc.gen_cache_wt.i_cache_subsystem.i_wt_dcache.miss_ack[3]) ? 2'd1 : 2'd0);
    end else begin : gen_no_wt_tap
      assign mc_l1_acc_cnt_obs[c]  = '0;
      assign mc_l1_miss_cnt_obs[c] = '0;
    end
  end
  always_comb begin
    mc_l1_acc_inc  = 0;
    mc_l1_miss_inc = 0;
    for (int c = 0; c < NR_CORES; c++) begin
      mc_l1_acc_inc  += mc_l1_acc_cnt_obs[c];
      mc_l1_miss_inc += mc_l1_miss_cnt_obs[c];
    end
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin
      mc_cnt_l1_acc    <= mc_cnt_l1_acc    + mc_l1_acc_inc;
      mc_cnt_l1_miss   <= mc_cnt_l1_miss   + mc_l1_miss_inc;
      mc_cnt_net_inval_req  <= mc_cnt_net_inval_req  + ((net_inval_valid && net_inval_ready) ? 1 : 0);
      mc_cnt_net_inval_done <= mc_cnt_net_inval_done + (net_inval_done ? 1 : 0);
      mc_cnt_l2_hit    <= mc_cnt_l2_hit    + mc_l2_hit_obs;
      mc_cnt_l2_miss   <= mc_cnt_l2_miss   + mc_l2_miss;
      mc_cnt_l2_bypass <= mc_cnt_l2_bypass + mc_l2_bypass_obs;
      mc_cnt_l2_mshr_full <= mc_cnt_l2_mshr_full + mc_l2_mshr_full_obs;
      mc_cnt_l2_mshr_occ0 <= mc_cnt_l2_mshr_occ0 + mc_l2_mshr_occ0_obs;
      mc_cnt_l2_mshr_occ1 <= mc_cnt_l2_mshr_occ1 + mc_l2_mshr_occ1_obs;
      mc_cnt_l2_mshr_occ2 <= mc_cnt_l2_mshr_occ2 + mc_l2_mshr_occ2_obs;
      mc_cnt_l2_mshr_occ3p <= mc_cnt_l2_mshr_occ3p + mc_l2_mshr_occ3p_obs;
      mc_cnt_l3_hit    <= mc_cnt_l3_hit    + mc_l3_hit;
      mc_cnt_l3_miss   <= mc_cnt_l3_miss   + mc_l3_miss;
      mc_cnt_l2_selfinv <= mc_cnt_l2_selfinv + mc_l2_selfinv_obs;
      mc_cnt_l3_selfinv <= mc_cnt_l3_selfinv + mc_l3_selfinv_obs;
      mc_cnt_l2_wupd <= mc_cnt_l2_wupd + mc_l2_wupd_obs;
      mc_cnt_l3_wupd <= mc_cnt_l3_wupd + mc_l3_wupd_obs;
      mc_cnt_l2_wtrk_full <= mc_cnt_l2_wtrk_full + mc_l2_wtrk_full_obs;
      mc_cnt_l2_line_hold <= mc_cnt_l2_line_hold + mc_l2_line_hold_obs;
      mc_cnt_l2_hold_r1 <= mc_cnt_l2_hold_r1 + mc_l2_hold_r1_obs;
      mc_cnt_l2_hold_r1_wu <= mc_cnt_l2_hold_r1_wu + mc_l2_hold_r1_wu_obs;
      mc_cnt_l2_hold_r2 <= mc_cnt_l2_hold_r2 + mc_l2_hold_r2_obs;
      mc_cnt_hub_aw_sc <= mc_cnt_hub_aw_sc + mc_hub_aw_sc_obs;
      mc_cnt_hub_ar_hold <= mc_cnt_hub_ar_hold + mc_hub_ar_obs;
      mc_cnt_hub_aw_hold_slot <= mc_cnt_hub_aw_hold_slot + mc_hub_aw_hold_slot_obs;
      mc_cnt_hub_aw_hold_other <= mc_cnt_hub_aw_hold_other + mc_hub_aw_hold_other_obs;
      mc_cnt_hub_aw_wbusy <= mc_cnt_hub_aw_wbusy + mc_hub_aw_wbusy_obs;
      mc_cnt_hub_aw_wqfull <= mc_cnt_hub_aw_wqfull + mc_hub_aw_wqfull_obs;
      mc_cnt_hub_aw_sigwait <= mc_cnt_hub_aw_sigwait + mc_hub_aw_sigwait_obs;
      mc_cnt_hub_aw_inv   <= mc_cnt_hub_aw_inv + mc_hub_aw_inv_obs;
      mc_cnt_hub_aw_mem   <= mc_cnt_hub_aw_mem + mc_hub_aw_mem_obs;
      mc_cnt_hub_aw_rr    <= mc_cnt_hub_aw_rr + mc_hub_aw_rr_obs;
      mc_cnt_hub_aw_fire  <= mc_cnt_hub_aw_fire + mc_hub_aw_fire_obs;
      mc_cnt_hub_ar_fire  <= mc_cnt_hub_ar_fire + mc_hub_ar_fire_obs;
      mc_cnt_l2_posted <= mc_cnt_l2_posted + mc_l2_posted_obs;
      mc_cnt_l2_rdtrk <= mc_cnt_l2_rdtrk + mc_l2_rdtrk_obs;
      mc_cnt_l2_pf_issue <= mc_cnt_l2_pf_issue + mc_l2_pf_issue_obs;
      mc_cnt_l2_pf_useful <= mc_cnt_l2_pf_useful + mc_l2_pf_useful_obs;
      mc_cnt_l2_pf_drop <= mc_cnt_l2_pf_drop + mc_l2_pf_drop_obs;
      mc_cnt_l2_pf_dtag <= mc_cnt_l2_pf_dtag + mc_l2_pf_dtag_obs;
      mc_cnt_l2_pf_dinflt <= mc_cnt_l2_pf_dinflt + mc_l2_pf_dinflt_obs;
      mc_cnt_l2_pf_dwtrk <= mc_cnt_l2_pf_dwtrk + mc_l2_pf_dwtrk_obs;
      mc_cnt_l2_pf_dway <= mc_cnt_l2_pf_dway + mc_l2_pf_dway_obs;
      mc_cnt_l2_pf_dmshr <= mc_cnt_l2_pf_dmshr + mc_l2_pf_dmshr_obs;
      mc_cnt_l3_pf_issue <= mc_cnt_l3_pf_issue + mc_l3_pf_issue_obs;
      mc_cnt_l3_pf_useful <= mc_cnt_l3_pf_useful + mc_l3_pf_useful_obs;
      if (mc_l3_pf_useful_obs && mc_l3_hit)
        mc_cnt_l3_pf_usehit <= mc_cnt_l3_pf_usehit + 1;
      if (mc_l3_pf_useful_obs && !mc_l3_hit)
        mc_cnt_l3_pf_usemerge <= mc_cnt_l3_pf_usemerge + 1;
      mc_cnt_l3_pf_drop <= mc_cnt_l3_pf_drop + mc_l3_pf_drop_obs;
      mc_cnt_l3_pf_cand <= mc_cnt_l3_pf_cand + mc_l3_pf_cand_obs;
      mc_cnt_l3_pf_wait <= mc_cnt_l3_pf_wait + mc_l3_pf_wait_obs;
      mc_cnt_l3_pf_noport <= mc_cnt_l3_pf_noport + mc_l3_pf_noport_obs;
      mc_cnt_l3_pf_probebusy <= mc_cnt_l3_pf_probebusy + mc_l3_pf_probebusy_obs;
      mc_cnt_l3_pf_quietblk <= mc_cnt_l3_pf_quietblk + mc_l3_pf_quietblk_obs;
      mc_cnt_l3_pf_dtag <= mc_cnt_l3_pf_dtag + mc_l3_pf_dtag_obs;
      mc_cnt_l3_pf_dinflt <= mc_cnt_l3_pf_dinflt + mc_l3_pf_dinflt_obs;
      mc_cnt_l3_pf_dwtrk <= mc_cnt_l3_pf_dwtrk + mc_l3_pf_dwtrk_obs;
      mc_cnt_l3_pf_dway <= mc_cnt_l3_pf_dway + mc_l3_pf_dway_obs;
      mc_cnt_l3_pf_dmshr <= mc_cnt_l3_pf_dmshr + mc_l3_pf_dmshr_obs;
    end else begin
      mc_cnt_l1_acc    <= '0;
      mc_cnt_l1_miss   <= '0;
      mc_cnt_net_inval_req  <= '0;
      mc_cnt_net_inval_done <= '0;
      mc_cnt_l2_hit    <= '0;
      mc_cnt_l2_miss   <= '0;
      mc_cnt_l2_bypass <= '0;
      mc_cnt_l2_mshr_full <= '0;
      mc_cnt_l2_mshr_occ0 <= '0;
      mc_cnt_l2_mshr_occ1 <= '0;
      mc_cnt_l2_mshr_occ2 <= '0;
      mc_cnt_l2_mshr_occ3p <= '0;
      mc_cnt_l3_hit    <= '0;
      mc_cnt_l3_miss   <= '0;
      mc_cnt_l2_selfinv <= '0;
      mc_cnt_l3_selfinv <= '0;
      mc_cnt_l2_wupd <= '0;
      mc_cnt_l3_wupd <= '0;
      mc_cnt_l2_wtrk_full <= '0;
      mc_cnt_l2_line_hold <= '0;
      mc_cnt_l2_hold_r1 <= '0;
      mc_cnt_l2_hold_r1_wu <= '0;
      mc_cnt_l2_hold_r2 <= '0;
      mc_cnt_hub_aw_wbusy <= '0; mc_cnt_hub_aw_wqfull <= '0; mc_cnt_hub_aw_sigwait <= '0;
      mc_cnt_hub_aw_inv <= '0; mc_cnt_hub_aw_mem <= '0;
      mc_cnt_hub_aw_rr <= '0; mc_cnt_hub_aw_fire <= '0; mc_cnt_hub_ar_fire <= '0;
      mc_cnt_hub_aw_sc <= '0;
      mc_cnt_hub_ar_hold <= '0;
      mc_cnt_hub_aw_hold_slot <= '0;
      mc_cnt_hub_aw_hold_other <= '0;
      mc_cnt_l2_posted <= '0;
      mc_cnt_l2_rdtrk <= '0;
      mc_cnt_l2_pf_issue <= '0;
      mc_cnt_l2_pf_useful <= '0;
      mc_cnt_l2_pf_drop <= '0;
      mc_cnt_l2_pf_dtag <= '0;
      mc_cnt_l2_pf_dinflt <= '0;
      mc_cnt_l2_pf_dwtrk <= '0;
      mc_cnt_l2_pf_dway <= '0;
      mc_cnt_l2_pf_dmshr <= '0;
      mc_cnt_l3_pf_issue <= '0;
      mc_cnt_l3_pf_useful <= '0;
      mc_cnt_l3_pf_usehit <= '0;
      mc_cnt_l3_pf_usemerge <= '0;
      mc_cnt_l3_pf_drop <= '0;
      mc_cnt_l3_pf_cand <= '0;
      mc_cnt_l3_pf_wait <= '0;
      mc_cnt_l3_pf_noport <= '0;
      mc_cnt_l3_pf_probebusy <= '0;
      mc_cnt_l3_pf_quietblk <= '0;
      mc_cnt_l3_pf_dtag <= '0;
      mc_cnt_l3_pf_dinflt <= '0;
      mc_cnt_l3_pf_dwtrk <= '0;
      mc_cnt_l3_pf_dway <= '0;
      mc_cnt_l3_pf_dmshr <= '0;
    end
  end
  //pragma translate_on

  //  +l2_trace: per-event trace of the L2 (and L3, iff enabled) tag/FSM
  //  interface for cross-model divergence hunting â pure observer, one
  //  $fwrite per event per instance into l2_trace.log (override the path
  //  with +l2_trace_file=<path>). Format "L<2|3> cyc=<n> <ev> ..." with a
  //  free-running cycle counter, so the traces of a flop-tag and an
  //  SRAM-tag build are expected identical up to the first behavioural
  //  divergence. Hierarchical enum-literal reads are not portable, so
  //  L2T_S_* mirror g6lc_l2_top's state_e encoding (S_TAG=1, S_SERVE=4).
  //pragma translate_off
  int l2t_fd = 0;
  longint unsigned l2t_cyc;
  localparam logic [3:0] L2T_S_TAG = 4'd1, L2T_S_SERVE = 4'd4;
  initial begin
    if ($test$plusargs("l2_trace")) begin
      string l2t_path;
      if (!$value$plusargs("l2_trace_file=%s", l2t_path))
        l2t_path = "l2_trace.log";
      l2t_fd = $fopen(l2t_path, "w");
      if (l2t_fd == 0) $fatal(1, "L2_TRACE_OPEN path=%s", l2t_path);
    end
  end
  final begin
    if (l2t_fd != 0) $fclose(l2t_fd);
  end
  always_ff @(posedge clk_i) begin
    if (!rst_ni) l2t_cyc <= '0;
    else         l2t_cyc <= l2t_cyc + 1'b1;
  end
  if (G6LCCfg.L2En) begin : gen_l2t_l2
    always_ff @(posedge clk_i) begin
      if (l2t_fd != 0 && rst_ni) begin
        if (i_cluster.gen_l2.i_l2.slv_req_i.ar_valid &&
            i_cluster.gen_l2.i_l2.slv_resp_o.ar_ready)
          $fwrite(l2t_fd, "L2 cyc=%0d ar addr=%h id=%h cache=%h lock=%b\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.slv_req_i.ar.addr, i_cluster.gen_l2.i_l2.slv_req_i.ar.id,
                  i_cluster.gen_l2.i_l2.slv_req_i.ar.cache, i_cluster.gen_l2.i_l2.slv_req_i.ar.lock);
        if (i_cluster.gen_l2.i_l2.slv_req_i.aw_valid &&
            i_cluster.gen_l2.i_l2.slv_resp_o.aw_ready)
          $fwrite(l2t_fd, "L2 cyc=%0d aw addr=%h id=%h atop=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.slv_req_i.aw.addr, i_cluster.gen_l2.i_l2.slv_req_i.aw.id,
                  i_cluster.gen_l2.i_l2.slv_req_i.aw.atop);
        if (i_cluster.gen_l2.i_l2.l2_hit_o)
          $fwrite(l2t_fd, "L2 cyc=%0d hit addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.addr_q, i_cluster.gen_l2.i_l2.gen_l2.id_q);
        if (i_cluster.gen_l2.i_l2.l2_miss_o)
          $fwrite(l2t_fd, "L2 cyc=%0d miss addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.addr_q, i_cluster.gen_l2.i_l2.gen_l2.id_q);
        if (i_cluster.gen_l2.i_l2.l2_bypass_o)
          $fwrite(l2t_fd, "L2 cyc=%0d bypass addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.slv_req_i.aw_valid ?
                  i_cluster.gen_l2.i_l2.slv_req_i.aw.addr : i_cluster.gen_l2.i_l2.slv_req_i.ar.addr,
                  i_cluster.gen_l2.i_l2.slv_req_i.aw_valid ?
                  i_cluster.gen_l2.i_l2.slv_req_i.aw.id : i_cluster.gen_l2.i_l2.slv_req_i.ar.id);
        if (i_cluster.gen_l2.i_l2.gen_l2.tag_write && i_cluster.gen_l2.i_l2.gen_l2.tag_wvalid)
          $fwrite(l2t_fd, "L2 cyc=%0d install idx=%h way=%h tag=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.tag_windex, i_cluster.gen_l2.i_l2.gen_l2.tag_wway,
                  i_cluster.gen_l2.i_l2.gen_l2.tag_wtag);
        if (i_cluster.gen_l2.i_l2.gen_l2.tag_write && !i_cluster.gen_l2.i_l2.gen_l2.tag_wvalid)
          $fwrite(l2t_fd, "L2 cyc=%0d wclr idx=%h way=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.tag_windex, i_cluster.gen_l2.i_l2.gen_l2.tag_wway);
        if (i_cluster.gen_l2.i_l2.gen_l2.tag_match_inval)
          $fwrite(l2t_fd, "L2 cyc=%0d inv idx=%h tag=%h addr=%h src=%s\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.tag_match_index, i_cluster.gen_l2.i_l2.gen_l2.tag_match_tag,
                  i_cluster.gen_l2.i_l2.l2_back_inval_valid_i ?
                  i_cluster.gen_l2.i_l2.l2_back_inval_addr_i : i_cluster.gen_l2.i_l2.gen_l2.self_inval_addr,
                  i_cluster.gen_l2.i_l2.l2_back_inval_valid_i ? "l3" : "self");
        if (i_cluster.gen_l2.i_l2.gen_l2.state_q == L2T_S_TAG &&
            !i_cluster.gen_l2.i_l2.gen_l2.tag_row_valid)
          $fwrite(l2t_fd, "L2 cyc=%0d steal addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.addr_q, i_cluster.gen_l2.i_l2.gen_l2.id_q);
        if (i_cluster.gen_l2.i_l2.gen_l2.state_q == L2T_S_SERVE &&
            i_cluster.gen_l2.i_l2.gen_l2.serve_beat_q == '0 &&
            i_cluster.gen_l2.i_l2.slv_resp_o.r_valid && i_cluster.gen_l2.i_l2.slv_req_i.r_ready)
          $fwrite(l2t_fd, "L2 cyc=%0d serve addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.gen_l2.serve_addr_q, i_cluster.gen_l2.i_l2.gen_l2.serve_id_q);
        if (i_cluster.gen_l2.i_l2.l2_evict_valid_o && i_cluster.gen_l2.i_l2.l2_evict_ready_i)
          $fwrite(l2t_fd, "L2 cyc=%0d evict addr=%h\n", l2t_cyc,
                  i_cluster.gen_l2.i_l2.l2_evict_addr_o);
      end
    end
  end
  if (G6LCCfg.L3En) begin : gen_l2t_l3
    always_ff @(posedge clk_i) begin
      if (l2t_fd != 0 && rst_ni) begin
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar_valid &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_resp_o.ar_ready)
          $fwrite(l2t_fd, "L3 cyc=%0d ar addr=%h id=%h cache=%h lock=%b\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar.addr,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar.id,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar.cache,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar.lock);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw_valid &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_resp_o.aw_ready)
          $fwrite(l2t_fd, "L3 cyc=%0d aw addr=%h id=%h atop=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw.addr,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw.id,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw.atop);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_hit_o)
          $fwrite(l2t_fd, "L3 cyc=%0d hit addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.addr_q, i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.id_q);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_miss_o)
          $fwrite(l2t_fd, "L3 cyc=%0d miss addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.addr_q, i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.id_q);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_bypass_o)
          $fwrite(l2t_fd, "L3 cyc=%0d bypass addr=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw_valid ?
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.aw.addr :
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.ar.addr);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_write &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_wvalid)
          $fwrite(l2t_fd, "L3 cyc=%0d install idx=%h way=%h tag=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_windex,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_wway,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_wtag);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_write &&
            !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_wvalid)
          $fwrite(l2t_fd, "L3 cyc=%0d wclr idx=%h way=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_windex,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_wway);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_match_inval)
          $fwrite(l2t_fd, "L3 cyc=%0d inv idx=%h tag=%h addr=%h src=%s\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_match_index,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_match_tag,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_back_inval_valid_i ?
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_back_inval_addr_i :
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.self_inval_addr,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_back_inval_valid_i ? "l3" : "self");
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.state_q == L2T_S_TAG &&
            !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_row_valid)
          $fwrite(l2t_fd, "L3 cyc=%0d steal addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.addr_q,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.id_q);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.state_q == L2T_S_SERVE &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.serve_beat_q == '0 &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_resp_o.r_valid &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.slv_req_i.r_ready)
          $fwrite(l2t_fd, "L3 cyc=%0d serve addr=%h id=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.serve_addr_q,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.serve_id_q);
        if (i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_evict_valid_o &&
            i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_evict_ready_i)
          $fwrite(l2t_fd, "L3 cyc=%0d evict addr=%h\n", l2t_cyc,
                  i_cluster.gen_l3.i_l3.i_l3_as_l2.l2_evict_addr_o);
      end
    end
  end
  //pragma translate_on

  //  Report in a `final` block, not from the clocked process. The C++ side leaves
  //  its loop as soon as `exit_o[0]` is set, so a $display issued in that same
  //  cycle never reaches the log -- measured: the run exited 127 with no reason
  //  printed, which is exactly the "verdict with no diagnosis" this review keeps
  //  complaining about elsewhere.
  //pragma translate_off
  final begin
    if (!(&core_retired)) begin
      if (mc_all_silent_held)
        $display("*** [mc_verdict] HELD: core(s) still clock-held at end of test, held_mask=%b retired_mask=%b (exit code 125)",
                 mc_held, core_retired);
      else
        $display("*** [mc_verdict] FAIL: core(s) retired no instruction, retired_mask=%b held_mask=%b (exit code 127)",
                 core_retired, mc_held);
    end else
      $display("*** [mc_verdict] all %0d core(s) retired instructions", NR_CORES);
    $display("*** [mc_verdict] program exit code %0d", tracer_exit[31:1]);
    for (int unsigned c = 0; c < NR_CORES; c++)
      $display("*** [mc_gap] core %0d max retirement gap %0d cycles (limit %0d, wfi=%0b)",
               c, mc_gap_max[c], MC_GAP_LIMIT, mc_core_wfi[c]);
    if (mc_any_hung)
      $display("*** [mc_verdict] FAIL: a core ran and then stopped retiring (exit code 126)");
    $display("*** [mc_cache] l2_hit=%0d l2_miss=%0d l2_bypass=%0d l3_hit=%0d l3_miss=%0d l2_selfinv=%0d l3_selfinv=%0d l2_wupd=%0d l3_wupd=%0d l2_wtrk_full=%0d l2_line_hold=%0d l2_posted=%0d l2_rdtrk=%0d l2_hold_r1=%0d l2_hold_r1_wu=%0d l2_hold_r2=%0d hub_aw_sc_collide=%0d hub_ar_hold=%0d hub_aw_hold_slot=%0d hub_aw_hold_other=%0d dram_latency=%0d l2_pf_issue=%0d l2_pf_useful=%0d l2_pf_drop=%0d l3_pf_issue=%0d l3_pf_useful=%0d l3_pf_drop=%0d l3_pf_cand=%0d l3_pf_wait=%0d l3_pf_noport=%0d l3_pf_probebusy=%0d l3_pf_dtag=%0d l3_pf_dinflt=%0d l3_pf_dwtrk=%0d l3_pf_dway=%0d l3_pf_dmshr=%0d l3_pf_usehit=%0d l3_pf_usemerge=%0d l2_mshr_full=%0d l3_pf_quietblk=%0d l2_pf_dtag=%0d l2_pf_dinflt=%0d l2_pf_dwtrk=%0d l2_pf_dway=%0d l2_pf_dmshr=%0d l1_acc=%0d l1_miss=%0d net_inv_req=%0d net_inv_done=%0d",
             mc_cnt_l2_hit, mc_cnt_l2_miss, mc_cnt_l2_bypass, mc_cnt_l3_hit, mc_cnt_l3_miss,
             mc_cnt_l2_selfinv, mc_cnt_l3_selfinv, mc_cnt_l2_wupd, mc_cnt_l3_wupd,
             mc_cnt_l2_wtrk_full, mc_cnt_l2_line_hold, mc_cnt_l2_posted,
             mc_cnt_l2_rdtrk, mc_cnt_l2_hold_r1, mc_cnt_l2_hold_r1_wu,
             mc_cnt_l2_hold_r2, mc_cnt_hub_aw_sc, mc_cnt_hub_ar_hold,
             mc_cnt_hub_aw_hold_slot, mc_cnt_hub_aw_hold_other, DramLatency,
             mc_cnt_l2_pf_issue, mc_cnt_l2_pf_useful, mc_cnt_l2_pf_drop,
             mc_cnt_l3_pf_issue, mc_cnt_l3_pf_useful, mc_cnt_l3_pf_drop,
             mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy,
             mc_cnt_l3_pf_dtag, mc_cnt_l3_pf_dinflt, mc_cnt_l3_pf_dwtrk,
             mc_cnt_l3_pf_dway, mc_cnt_l3_pf_dmshr,
             mc_cnt_l3_pf_usehit, mc_cnt_l3_pf_usemerge, mc_cnt_l2_mshr_full, mc_cnt_l3_pf_quietblk,
             mc_cnt_l2_pf_dtag, mc_cnt_l2_pf_dinflt, mc_cnt_l2_pf_dwtrk,
             mc_cnt_l2_pf_dway, mc_cnt_l2_pf_dmshr, mc_cnt_l1_acc, mc_cnt_l1_miss,
             mc_cnt_net_inval_req, mc_cnt_net_inval_done);
    $display("*** [mc_l2mshr] occ0=%0d occ1=%0d occ2=%0d occ3p=%0d full=%0d",
             mc_cnt_l2_mshr_occ0, mc_cnt_l2_mshr_occ1, mc_cnt_l2_mshr_occ2,
             mc_cnt_l2_mshr_occ3p, mc_cnt_l2_mshr_full);
    $display("*** [mc_hub] aw_fire=%0d ar_fire=%0d aw_hold_other split: wbusy=%0d wqfull=%0d sigwait=%0d inv_adm=%0d mem_nready=%0d rr_loss=%0d",
             mc_cnt_hub_aw_fire, mc_cnt_hub_ar_fire, mc_cnt_hub_aw_wbusy, mc_cnt_hub_aw_wqfull,
             mc_cnt_hub_aw_sigwait, mc_cnt_hub_aw_inv, mc_cnt_hub_aw_mem, mc_cnt_hub_aw_rr);
  end
  //pragma translate_on

`ifdef SPIKE_TANDEM
    spike #(
        .G6LCCfg ( G6LCCfg ),
        .rvfi_instr_t(rvfi_instr_t),
        .rvfi_csr_t(rvfi_csr_t)
    ) i_spike (
        .clk_i,
        .rst_ni,
        .clint_tick_i   ( rtc_i    ),
        .rvfi_i         ( rvfi_instr ),
        .rvfi_csr_i     ( rvfi_csr ),
        .end_of_test_o  ( tandem_exit )
    );
    initial begin
        $display("Running binary in tandem mode");
    end

    bit tandem_timeout_enable;
    bit [31:0] tandem_timeout;
    localparam TANDEM_TIMEOUT_THRESHOLD = 60;

    // Tandem timeout logic
    always_ff @(posedge clk_i) begin
        if(tandem_timeout > TANDEM_TIMEOUT_THRESHOLD)
            tandem_timeout_enable <= 0;
        else if (tracer_exit)
            tandem_timeout_enable <= 1;

        if (tandem_timeout_enable)
            tandem_timeout <= tandem_timeout + 1;
    end

    always_ff @(posedge clk_i) begin
        if (tandem_exit || (tandem_timeout > TANDEM_TIMEOUT_THRESHOLD)) begin
            rvfi_exit <= tracer_exit;
        end

    end
`else
    //  Fold the multi-core verdict in: keep core 0's done bit, but override the
    //  exit code with a distinctive 127 so a silent secondary core cannot report
    //  SUCCESS. exit_o>>1 is the exit code the C++ side reports.
    //  Exit 126 for a core that ran and then STOPPED, distinct from 127 (a core
    //  that never ran at all) so the log says which failure occurred. When every
    //  still-silent core is held by the cluster's boot clock gate (expected on
    //  multi-core SMT targets) the code is 125 instead of 127.
    assign rvfi_exit = (tracer_exit[0] && !(&core_retired))
                       ? (mc_all_silent_held ? {31'd125, 1'b1} : {31'd127, 1'b1})
                     : (tracer_exit[0] && mc_any_hung)      ? {31'd126, 1'b1}
                                                            : tracer_exit;
`endif

`ifdef VERILATOR
    initial begin
        string verbosity;
        if ($value$plusargs("UVM_VERBOSITY=%s",verbosity)) begin
          uvm_set_verbosity_level(verbosity);
          `uvm_info("g6lc_testharness", $sformatf("Set UVM_VERBOSITY to %s", verbosity), UVM_NONE)
        end
    end
`endif


`ifdef AXI_SVA
  // AXI 4 Assertion IP integration - You will need to get your own copy of this IP if you want
  // to use it
  Axi4PC #(
    .DATA_WIDTH(g6lc_axi_soc::DataWidth),
    .WID_WIDTH(g6lc_axi_soc::IdWidthSlave),
    .RID_WIDTH(g6lc_axi_soc::IdWidthSlave),
    .AWUSER_WIDTH(g6lc_axi_soc::UserWidth),
    .WUSER_WIDTH(g6lc_axi_soc::UserWidth),
    .BUSER_WIDTH(g6lc_axi_soc::UserWidth),
    .ARUSER_WIDTH(g6lc_axi_soc::UserWidth),
    .RUSER_WIDTH(g6lc_axi_soc::UserWidth),
    .ADDR_WIDTH(g6lc_axi_soc::AddrWidth)
  ) i_Axi4PC (
    .ACLK(clk_i),
    .ARESETn(ndmreset_n),
    .AWID(dram.aw_id),
    .AWADDR(dram.aw_addr),
    .AWLEN(dram.aw_len),
    .AWSIZE(dram.aw_size),
    .AWBURST(dram.aw_burst),
    .AWLOCK(dram.aw_lock),
    .AWCACHE(dram.aw_cache),
    .AWPROT(dram.aw_prot),
    .AWQOS(dram.aw_qos),
    .AWREGION(dram.aw_region),
    .AWUSER(dram.aw_user),
    .AWVALID(dram.aw_valid),
    .AWREADY(dram.aw_ready),
    .WLAST(dram.w_last),
    .WDATA(dram.w_data),
    .WSTRB(dram.w_strb),
    .WUSER(dram.w_user),
    .WVALID(dram.w_valid),
    .WREADY(dram.w_ready),
    .BID(dram.b_id),
    .BRESP(dram.b_resp),
    .BUSER(dram.b_user),
    .BVALID(dram.b_valid),
    .BREADY(dram.b_ready),
    .ARID(dram.ar_id),
    .ARADDR(dram.ar_addr),
    .ARLEN(dram.ar_len),
    .ARSIZE(dram.ar_size),
    .ARBURST(dram.ar_burst),
    .ARLOCK(dram.ar_lock),
    .ARCACHE(dram.ar_cache),
    .ARPROT(dram.ar_prot),
    .ARQOS(dram.ar_qos),
    .ARREGION(dram.ar_region),
    .ARUSER(dram.ar_user),
    .ARVALID(dram.ar_valid),
    .ARREADY(dram.ar_ready),
    .RID(dram.r_id),
    .RLAST(dram.r_last),
    .RDATA(dram.r_data),
    .RRESP(dram.r_resp),
    .RUSER(dram.r_user),
    .RVALID(dram.r_valid),
    .RREADY(dram.r_ready),
    .CACTIVE('0),
    .CSYSREQ('0),
    .CSYSACK('0)
  );
`endif

//pragma translate_off
  // F14 (r76): sc.d AXI write-address discriminator, harness side.
  // Points (2)-(4): DRAM slave side of i_axi_riscv_atomics, the atomics
  // mst side, and the latency delayer output. Filtered to lock or the
  // 0x80001 page so the log stays small; +f14_trace enables.
  bit f14_tr, f14_trr;
  initial f14_tr  = $test$plusargs("f14_trace");
  initial f14_trr = $test$plusargs("f14_trace_r");
  always_ff @(posedge clk_i) begin
    if (ndmreset_n && f14_tr) begin
      if (master[g6lc_soc::DRAM].aw_valid && master[g6lc_soc::DRAM].aw_ready &&
          (master[g6lc_soc::DRAM].aw_lock ||
           master[g6lc_soc::DRAM].aw_addr[31:12] == 20'h80001))
        $display("[f14] slv_aw t=%0t addr=%h lock=%b atop=%h id=%h size=%h len=%h",
                 $time, master[g6lc_soc::DRAM].aw_addr,
                 master[g6lc_soc::DRAM].aw_lock, master[g6lc_soc::DRAM].aw_atop,
                 master[g6lc_soc::DRAM].aw_id, master[g6lc_soc::DRAM].aw_size,
                 master[g6lc_soc::DRAM].aw_len);
      if (master[g6lc_soc::DRAM].ar_valid && master[g6lc_soc::DRAM].ar_ready &&
          master[g6lc_soc::DRAM].ar_lock)
        $display("[f14] slv_ar t=%0t addr=%h lock=%b atop=%h id=%h size=%h len=%h",
                 $time, master[g6lc_soc::DRAM].ar_addr,
                 master[g6lc_soc::DRAM].ar_lock, 4'h0,
                 master[g6lc_soc::DRAM].ar_id, master[g6lc_soc::DRAM].ar_size,
                 master[g6lc_soc::DRAM].ar_len);
      if (dram.aw_valid && dram.aw_ready &&
          (dram.aw_lock || dram.aw_addr[31:12] == 20'h80001))
        $display("[f14] mst_aw t=%0t addr=%h lock=%b atop=%h id=%h size=%h len=%h",
                 $time, dram.aw_addr, dram.aw_lock, dram.aw_atop, dram.aw_id,
                 dram.aw_size, dram.aw_len);
      if (dram.ar_valid && dram.ar_ready && dram.ar_lock)
        $display("[f14] mst_ar t=%0t addr=%h lock=%b atop=%h id=%h size=%h len=%h",
                 $time, dram.ar_addr, dram.ar_lock, 4'h0, dram.ar_id,
                 dram.ar_size, dram.ar_len);
      if (dram_lat.aw_valid && dram_lat.aw_ready &&
          (dram_lat.aw_lock || dram_lat.aw_addr[31:12] == 20'h80001))
        $display("[f14] dram_lat_aw t=%0t addr=%h lock=%b atop=%h id=%h size=%h len=%h",
                 $time, dram_lat.aw_addr, dram_lat.aw_lock, dram_lat.aw_atop,
                 dram_lat.aw_id, dram_lat.aw_size, dram_lat.aw_len);
      // F14 (r76b): the debug-module SBA master â tohost is read through
      // i_dm_axi_master (hyp axi_adapter) -> slave[1]. Unfiltered (rare).
      if (dm_master_req && dm_master_gnt)
        $display("[f14] dm_req t=%0t addr=%h we=%b",
                 $time, dm_axi_m_req.ar.addr, 1'b0);
      if (dm_master_r_valid)
        $display("[f14] dm_rsp t=%0t rdata=%h", $time, dm_master_r_rdata);
      if (dm_axi_m_req.ar_valid && dm_axi_m_resp.ar_ready)
        $display("[f14] dm_ar t=%0t addr=%h id=%h size=%h len=%h",
                 $time, dm_axi_m_req.ar.addr, dm_axi_m_req.ar.id,
                 dm_axi_m_req.ar.size, dm_axi_m_req.ar.len);
      if (dm_axi_m_resp.r_valid && dm_axi_m_req.r_ready)
        $display("[f14] dm_r t=%0t data=%h id=%h last=%b resp=%h",
                 $time, dm_axi_m_resp.r.data, dm_axi_m_resp.r.id,
                 dm_axi_m_resp.r.last, dm_axi_m_resp.r.resp);
      if (dm_axi_m_req.aw_valid && dm_axi_m_resp.aw_ready)
        $display("[f14] dm_aw t=%0t addr=%h id=%h size=%h len=%h",
                 $time, dm_axi_m_req.aw.addr, dm_axi_m_req.aw.id,
                 dm_axi_m_req.aw.size, dm_axi_m_req.aw.len);
      if (dm_axi_m_req.w_valid && dm_axi_m_resp.w_ready)
        $display("[f14] dm_w t=%0t data=%h strb=%h last=%b",
                 $time, dm_axi_m_req.w.data, dm_axi_m_req.w.strb,
                 dm_axi_m_req.w.last);
      if (dm_axi_m_resp.b_valid && dm_axi_m_req.b_ready)
        $display("[f14] dm_b t=%0t id=%h resp=%h",
                 $time, dm_axi_m_resp.b.id, dm_axi_m_resp.b.resp);
      // +f14_trace_r: every R beat on the atomics slv and mst sides.
      if (f14_trr) begin
        if (master[g6lc_soc::DRAM].r_valid && master[g6lc_soc::DRAM].r_ready)
          $display("[f14] slv_r t=%0t id=%h data=%h last=%b resp=%h",
                   $time, master[g6lc_soc::DRAM].r_id,
                   master[g6lc_soc::DRAM].r_data,
                   master[g6lc_soc::DRAM].r_last,
                   master[g6lc_soc::DRAM].r_resp);
        if (dram.r_valid && dram.r_ready)
          $display("[f14] mst_r t=%0t id=%h data=%h last=%b resp=%h",
                   $time, dram.r_id, dram.r_data, dram.r_last, dram.r_resp);
      end
    end
  end
//pragma translate_on
endmodule

`include "g6lc_apu_xbar_hart.sv"
`include "../apu/g6lc_apu_fault_sup.sv"
