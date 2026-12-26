// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// hyp8 provenance: REWRITTEN (synthesizable SoC top; structure derived from
// the upstream testbench harness + peripherals â all simulation-only logic
// (DPI, SimJTAG/SimDTM, TB memories, trace hooks) removed)
//
// g6lc_soc_top: LibreCore SoC top (single physical hart, g6lc64_ooo config).
//
//   clk_core_i   g6lc_hart + L1/L2 pipeline clock
//   clk_uncore_i SoC fabric clock (xbar, CLINT/PLIC, debug, APB peripherals)
//
// The hart's AXI master crosses clk_core -> clk_uncore inside g6lc_hart
// (vendor axi_cdc gray FIFOs); in this draft both inputs may be tied to the
// same clock â the CDC seam is real and stays (H13).
//
// Memory map and interrupt IDs are identical to g6lc_soc (pkg) so the
// device tree is unchanged:
//   Debug 0x0000_0000  ROM 0x0001_0000  CLINT 0x0200_0000
//   PLIC  0x0C00_0000  UART 0x1000_0000  Timer 0x1800_0000
//   SPI   0x2000_0000  Eth 0x3000_0000   GPIO  0x4000_0000
//   DRAM  0x8000_0000 (exported as dram_axi_req_o/dram_axi_resp_i)
//
// Timing (8-FO4 budget): the crossbar runs with CUT_ALL_PORTS (vendor
// spill registers on every demux/mux channel â rank-4 request/response
// registering at every SoC port); the ROM and debug slaves sit behind
// registered simple-mem bridges (g6lc_axi2mem_reg / axi2mem); the APB
// peripherals sit behind g6lc_axi2apb_reg (registered request + registered
// response). See notes/decisions.md.

`include "axi/assign.svh"
`include "register_interface/assign.svh"
`include "register_interface/typedef.svh"

module g6lc_soc_top #(
  parameter config_pkg::g6lc_cfg_t G6LCCfg =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg),
  parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_config_pkg::HypCfg,
  parameter int unsigned AXI_ADDRESS_WIDTH = 64,
  parameter int unsigned AXI_DATA_WIDTH    = 64,
  parameter int unsigned AXI_USER_WIDTH    = G6LCCfg.AxiUserWidth,
  // Defaults to the G6LC configuration; kept as a top parameter so FPGA and
  // lint compositions can force the PHY integration without editing the core
  // configuration package.
  parameter int unsigned NetPhyMode        = G6LCCfg.NetPhyMode,
  parameter int unsigned NetDataWidth      = G6LCCfg.NetDataWidth,
  parameter [63:0]       NetDeviceFeatures = 64'h8000_0101_0001_002b,
  parameter bit            NetCacheInvalEn   = 1'b1,
  parameter [47:0]       NetMacBase        = 48'h02_00_00_00_00_01
) (
  input  logic                        clk_core_i,
  input  logic                        clk_uncore_i,
  input  logic                        rst_ni,
  // real-time counter clock for the CLINT (may equal clk_uncore_i)
  input  logic                        rtc_i,
  // static per-boot inputs (as the upstream harness provides)
  input  logic [G6LCCfg.VLEN-1:0]     boot_addr_i,
  input  logic [G6LCCfg.XLEN-1:0]     hart_id_i,
  // DFT/scan enable for the SoC fabric
  input  logic                        test_mode_i,
  // external PLIC interrupt sources [NumSources-1:7]; sources 0..6 are
  // local (UART, SPI(0), Ethernet(0), timer[6:3])
  input  logic [g6lc_soc::NumSources-1:7] ext_irq_i,
  // JTAG debug transport
  input  logic                        jtag_tck_i,
  input  logic                        jtag_tms_i,
  input  logic                        jtag_trst_ni,
  input  logic                        jtag_tdi_i,
  output logic                        jtag_tdo_o,
  output logic                        jtag_tdo_oen_o,
  // UART pins
  input  logic                        uart_rx_i,
  output logic                        uart_tx_o,
  // External network PHY/packet-reactor seam. NetDataWidth=8 carries one
  // Ethernet wire octet per beat; NetDataWidth=64 carries one to eight octets
  // in the low len lanes of each aligned beat. TX includes preamble/FCS; RX is
  // consumed only when the endpoint is built without simulation loopback.
  output logic [G6LCCfg.NetNumPorts-1:0]   net_phy_tx_valid_o,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_phy_tx_ready_i,
  output logic [G6LCCfg.NetNumPorts*NetDataWidth-1:0] net_phy_tx_data_o,
  output logic [G6LCCfg.NetNumPorts*4-1:0]   net_phy_tx_len_o,
  output logic [G6LCCfg.NetNumPorts-1:0]     net_phy_tx_sof_o,
  output logic [G6LCCfg.NetNumPorts-1:0]     net_phy_tx_eof_o,
  input  logic [G6LCCfg.NetNumPorts-1:0]     net_phy_rx_valid_i,
  output logic [G6LCCfg.NetNumPorts-1:0]     net_phy_rx_ready_o,
  input  logic [G6LCCfg.NetNumPorts*NetDataWidth-1:0] net_phy_rx_data_i,
  input  logic [G6LCCfg.NetNumPorts*4-1:0]   net_phy_rx_len_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]     net_phy_rx_sof_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]     net_phy_rx_last_i,
  // Per-port GMII physical interface, enabled when NetPhyMode=1.
  // TX/RX clock inputs are independent so board/PHY clocking remains
  // explicit; TX byte flow is CDC-crossed from the uncore clock domain.
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_tx_clk_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_clk_i,
  output logic [G6LCCfg.NetNumPorts*8-1:0] net_gmii_txd_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_tx_en_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_tx_er_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_tx_underflow_o,
  input  logic [G6LCCfg.NetNumPorts*8-1:0] net_gmii_rxd_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_dv_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_er_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_overflow_o,
  // Per-port lane-zero-aligned XGMII physical interface, enabled only for
  // NetDataWidth=64 with NetPhyMode=2. TX/RX clock inputs are independent so
  // board/PCS clocking remains explicit; both directions are CDC-crossed.
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_clk_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_clk_i,
  output logic [G6LCCfg.NetNumPorts*64-1:0] net_xgmii_txd_o,
  output logic [G6LCCfg.NetNumPorts*8-1:0]  net_xgmii_txc_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_underflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_protocol_error_o,
  input  logic [G6LCCfg.NetNumPorts*64-1:0] net_xgmii_rxd_i,
  input  logic [G6LCCfg.NetNumPorts*8-1:0]  net_xgmii_rxc_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_protocol_error_o,
  // NetPhyMode=3 scrambled block-aligned 64B/66B PCS interface. Payloads
  // are scrambled; synchronization headers bypass the scrambler unchanged.
  output logic [G6LCCfg.NetNumPorts*64-1:0] net_pcs_tx_data_o,
  output logic [G6LCCfg.NetNumPorts*2-1:0]  net_pcs_tx_hdr_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_tx_bad_block_o,
  input  logic [G6LCCfg.NetNumPorts*64-1:0] net_pcs_rx_data_i,
  input  logic [G6LCCfg.NetNumPorts*2-1:0]  net_pcs_rx_hdr_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_bad_block_o,
  // NetPhyMode=4 SerDes-facing 16-bit PMA interface. The digital PCS owns the
  // Clause-49 gearbox; a hardened SerDes replacement owns serialization, CDR,
  // equalization and the high-speed electrical interface. PMA bit 0 is first
  // in serial time. Status outputs are in the corresponding receive block/XGMII
  // clock domain and must be synchronized by a system-management observer.
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_clk_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_clk_i,
  output logic [G6LCCfg.NetNumPorts*16-1:0] net_pma_tx_data_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_valid_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_underflow_o,
  input  logic [G6LCCfg.NetNumPorts*16-1:0] net_pma_rx_data_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_valid_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_bit_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_block_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_block_lock_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_hi_ber_o,
  // exported DRAM AXI slave port (off-chip memory controller attaches)
  output g6lc_axi_soc::req_slv_t      dram_axi_req_o,
  input  g6lc_axi_soc::resp_slv_t     dram_axi_resp_i
);

  localparam int unsigned NH = (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
`ifdef G6LC_NET
  localparam bit G6LC_NET_EN = 1'b1;
`else
  localparam bit G6LC_NET_EN = 1'b0;
`endif
  localparam int unsigned NB_MST = g6lc_soc::NB_PERIPHERALS;

  logic ndmreset;
  logic ndmreset_n;
  logic core_rst_n;
  // dm_top debug_req_o is per-hart; g6lc_hart takes a single request for
  // the physical core â any-hart halt enters debug (upstream wiring had
  // NrHarts==1, so this reduces to a pass-through).
  logic [NH-1:0] debug_req_core;

  // ---------------------------------------------------------------------
  // reset: rstgen per clock domain, gated by the debug module's ndmreset
  // (as in the upstream harness). The uncore side resets the fabric; the
  // core side feeds g6lc_hart.rst_ni.
  // ---------------------------------------------------------------------
  rstgen i_rstgen_uncore (
    .clk_i       ( clk_uncore_i            ),
    .rst_ni      ( rst_ni & (~ndmreset)    ),
    .test_mode_i ( test_mode_i             ),
    .rst_no      ( ndmreset_n              ),
    .init_no     (                         )
  );

  rstgen i_rstgen_core (
    .clk_i       ( clk_core_i              ),
    .rst_ni      ( rst_ni & (~ndmreset)    ),
    .test_mode_i ( test_mode_i             ),
    .rst_no      ( core_rst_n              ),
    .init_no     (                         )
  );

  // ---------------------------------------------------------------------
  // AXI crossbar â vendor axi_xbar with CUT_ALL_PORTS: a spill register on
  // every channel of every port (rank-4 boundary registering).
  // ---------------------------------------------------------------------
  g6lc_axi::req_t        [g6lc_soc::NrSlaves-1:0] slv_req;
  g6lc_axi::resp_t       [g6lc_soc::NrSlaves-1:0] slv_resp;
  g6lc_axi_soc::req_slv_t  [NB_MST-1:0]           mst_req;
  g6lc_axi_soc::resp_slv_t [NB_MST-1:0]           mst_resp;

  // HPS/Storamic carry no address rules in this configuration; the two
  // USB/PCIe windows restore the count to NB_MST.
  localparam int unsigned NB_RULES = NB_MST - 2;

  axi_pkg::xbar_rule_64_t [NB_RULES-1:0] addr_map;
  assign addr_map = '{
    '{ idx: g6lc_soc::Debug,    start_addr: g6lc_soc::DebugBase,
       end_addr: g6lc_soc::DebugBase + g6lc_soc::DebugLength       },
    '{ idx: g6lc_soc::ROM,      start_addr: g6lc_soc::ROMBase,
       end_addr: g6lc_soc::ROMBase + g6lc_soc::ROMLength           },
    '{ idx: g6lc_soc::CLINT,    start_addr: g6lc_soc::CLINTBase,
       end_addr: g6lc_soc::CLINTBase + g6lc_soc::CLINTLength       },
    '{ idx: g6lc_soc::PLIC,     start_addr: g6lc_soc::PLICBase,
       end_addr: g6lc_soc::PLICBase + g6lc_soc::PLICLength         },
    '{ idx: g6lc_soc::UART,     start_addr: g6lc_soc::UARTBase,
       end_addr: g6lc_soc::UARTBase + g6lc_soc::UARTLength         },
    '{ idx: g6lc_soc::Timer,    start_addr: g6lc_soc::TimerBase,
       end_addr: g6lc_soc::TimerBase + g6lc_soc::TimerLength       },
    '{ idx: g6lc_soc::SPI,      start_addr: g6lc_soc::SPIBase,
       end_addr: g6lc_soc::SPIBase + g6lc_soc::SPILength           },
    '{ idx: g6lc_soc::Ethernet, start_addr: g6lc_soc::EthernetBase,
       end_addr: g6lc_soc::EthernetBase + g6lc_soc::EthernetLength },
    '{ idx: g6lc_soc::GPIO,     start_addr: g6lc_soc::GPIOBase,
       end_addr: g6lc_soc::GPIOBase + g6lc_soc::GPIOLength         },
    '{ idx: g6lc_soc::DRAM,     start_addr: g6lc_soc::DRAMBase,
       end_addr: g6lc_soc::DRAMBase + g6lc_soc::DRAMLength         },
    '{ idx: g6lc_soc::USB,      start_addr: g6lc_soc::USBBase,
       end_addr: g6lc_soc::USBBase + g6lc_soc::USBLength           },
    '{ idx: g6lc_soc::PCIe,     start_addr: g6lc_soc::PCIeBase,
       end_addr: g6lc_soc::PCIeBase + g6lc_soc::PCIeLength         }
  };

  localparam axi_pkg::xbar_cfg_t AXI_XBAR_CFG = '{
    NoSlvPorts:  unsigned'(g6lc_soc::NrSlaves),
    NoMstPorts:  unsigned'(NB_MST),
    MaxMstTrans: unsigned'(8),
    MaxSlvTrans: unsigned'(8),
    FallThrough: 1'b0,
    // hyp8: spill registers on every port/channel â the SoC-side rank-4
    // boundary cut (covers axi_demux/axi_mux interior paths).
    LatencyMode: axi_pkg::CUT_ALL_PORTS,
    AxiIdWidthSlvPorts: unsigned'(g6lc_axi_soc::IdWidth),
    AxiIdUsedSlvPorts:  unsigned'(g6lc_axi_soc::IdWidth),
    UniqueIds:   1'b0,
    AxiAddrWidth: unsigned'(AXI_ADDRESS_WIDTH),
    AxiDataWidth: unsigned'(AXI_DATA_WIDTH),
    NoAddrRules:  unsigned'(NB_RULES)
  };

  axi_xbar #(
    .Cfg          ( AXI_XBAR_CFG            ),
    .ATOPs        ( 1'b1                    ),
    .slv_aw_chan_t( g6lc_axi::aw_chan_t     ),
    .mst_aw_chan_t( g6lc_axi_soc::aw_chan_slv_t ),
    .w_chan_t     ( g6lc_axi::w_chan_t      ),
    .slv_b_chan_t ( g6lc_axi::b_chan_t      ),
    .mst_b_chan_t ( g6lc_axi_soc::b_chan_slv_t ),
    .slv_ar_chan_t( g6lc_axi::ar_chan_t     ),
    .mst_ar_chan_t( g6lc_axi_soc::ar_chan_slv_t ),
    .slv_r_chan_t ( g6lc_axi::r_chan_t      ),
    .mst_r_chan_t ( g6lc_axi_soc::r_chan_slv_t ),
    .slv_req_t    ( g6lc_axi::req_t         ),
    .slv_resp_t   ( g6lc_axi::resp_t        ),
    .mst_req_t    ( g6lc_axi_soc::req_slv_t ),
    .mst_resp_t   ( g6lc_axi_soc::resp_slv_t ),
    .rule_t       ( axi_pkg::xbar_rule_64_t )
  ) i_axi_xbar (
    .clk_i                 ( clk_uncore_i       ),
    .rst_ni                ( ndmreset_n         ),
    .test_i                ( test_mode_i        ),
    .slv_ports_req_i       ( slv_req            ),
    .slv_ports_resp_o      ( slv_resp           ),
    .mst_ports_req_o       ( mst_req            ),
    .mst_ports_resp_i      ( mst_resp           ),
    .addr_map_i            ( addr_map           ),
    .en_default_mst_port_i ( '0                 ),
    .default_mst_port_i    ( '0                 )
  );

  // xbar slave port 2 is the USB/PCIe DMA master (upstream reserved it
  // for a second DMA master). Port 3 is the dedicated network DMA master.
  g6lc_axi::req_t  usbp_axi_req;
  g6lc_axi::resp_t usbp_axi_resp;
  assign slv_req[2]  = usbp_axi_req;
  assign usbp_axi_resp = slv_resp[2];
  g6lc_axi::req_t  net_axi_req;
  g6lc_axi::resp_t net_axi_resp;
  assign slv_req[3]  = net_axi_req;
  assign net_axi_resp = slv_resp[3];

  // ---------------------------------------------------------------------
  // DRAM â exported master port
  // ---------------------------------------------------------------------
  assign dram_axi_req_o      = mst_req[g6lc_soc::DRAM];
  assign mst_resp[g6lc_soc::DRAM] = dram_axi_resp_i;

  // ---------------------------------------------------------------------
  // CLINT (one MSIP/MTIMECMP per software hart)
  // ---------------------------------------------------------------------
  logic [NH-1:0] ipi;
  logic [NH-1:0] timer_irq;
  logic [63:0]   clint_mtime;

  g6lc_axi_soc::req_slv_t  axi_clint_req;
  g6lc_axi_soc::resp_slv_t axi_clint_resp;
  assign axi_clint_req            = mst_req[g6lc_soc::CLINT];
  assign mst_resp[g6lc_soc::CLINT] = axi_clint_resp;

  clint #(
    .G6LCCfg        ( G6LCCfg                    ),
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH          ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH             ),
    .AXI_ID_WIDTH   ( g6lc_axi_soc::IdWidthSlave ),
    .NR_CORES       ( NH                         ),
    .axi_req_t      ( g6lc_axi_soc::req_slv_t    ),
    .axi_resp_t     ( g6lc_axi_soc::resp_slv_t   )
  ) i_clint (
    .clk_i       ( clk_uncore_i   ),
    .rst_ni      ( ndmreset_n     ),
    .testmode_i  ( test_mode_i    ),
    .axi_req_i   ( axi_clint_req  ),
    .axi_resp_o  ( axi_clint_resp ),
    .rtc_i       ( rtc_i          ),
    .timer_irq_o ( timer_irq      ),
    .ipi_o       ( ipi            ),
    .mtime_o     ( clint_mtime    )
  );

  // ---------------------------------------------------------------------
  // PLIC â axi2apb (registered) -> apb_to_reg -> REG_BUS -> plic_top
  // ---------------------------------------------------------------------
  logic [g6lc_soc::NumTargets-1:0] irqs;
  logic [g6lc_soc::NumSources-1:0] irq_sources;

  logic         plic_penable;
  logic         plic_pwrite;
  logic [31:0]  plic_paddr;
  logic         plic_psel;
  logic [31:0]  plic_pwdata;
  logic [31:0]  plic_prdata;
  logic         plic_pready;
  logic         plic_pslverr;

  // local PLIC sources: 0 = UART, 1 = SPI (unused), 2 = legacy Ethernet,
  // 6:3 = APB timer, 11..11+NetNumPorts-1 = G6LC virtio-net ports,
  // other 7.. pins external
  // PLIC source allocation: 11..10+NetNumPorts virtio-net, 16..19 xHCI
  // controllers, 20..27 PCIe MSI vectors (matches the DTB generation
  // contract in build_boot_firmware.py).
  logic [3:0]  usb_irqs;
  logic [7:0]  pcie_msi_irqs;
  for (genvar irq_i = 7; irq_i < g6lc_soc::NumSources; irq_i++) begin : gen_ext_irq_sources
    if (!(G6LC_NET_EN && irq_i >= 11 && irq_i < 11 + G6LCCfg.NetNumPorts)
        && !(irq_i >= 16 && irq_i < 28)) begin : gen_ext_irq
      assign irq_sources[irq_i] = ext_irq_i[irq_i];
    end
  end
  for (genvar irq_i = 16; irq_i < 20; irq_i++) begin : gen_usb_irq_sources
    assign irq_sources[irq_i] = usb_irqs[irq_i-16];
  end
  for (genvar irq_i = 20; irq_i < 28; irq_i++) begin : gen_pcie_irq_sources
    assign irq_sources[irq_i] = pcie_msi_irqs[irq_i-20];
  end
  assign irq_sources[1] = 1'b0;
  assign irq_sources[2] = net_legacy_irq;

  g6lc_axi2apb_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH    ),
    .APB_ADDR_WIDTH ( 32                )
  ) i_axi2apb_plic (
    .clk_i     ( clk_uncore_i   ),
    .rst_ni    ( ndmreset_n     ),
    .slv_req_i ( mst_req[g6lc_soc::PLIC]  ),
    .slv_resp_o( mst_resp[g6lc_soc::PLIC] ),
    .psel_o    ( plic_psel      ),
    .penable_o ( plic_penable   ),
    .pwrite_o  ( plic_pwrite    ),
    .paddr_o   ( plic_paddr     ),
    .pwdata_o  ( plic_pwdata    ),
    .prdata_i  ( plic_prdata    ),
    .pready_i  ( plic_pready    ),
    .pslverr_i ( plic_pslverr   )
  );

  REG_BUS #(
    .ADDR_WIDTH ( 32 ),
    .DATA_WIDTH ( 32 )
  ) plic_reg_bus (clk_uncore_i);

  apb_to_reg i_apb_to_reg_plic (
    .clk_i     ( clk_uncore_i ),
    .rst_ni    ( ndmreset_n   ),
    .penable_i ( plic_penable ),
    .pwrite_i  ( plic_pwrite  ),
    .paddr_i   ( plic_paddr   ),
    .psel_i    ( plic_psel    ),
    .pwdata_i  ( plic_pwdata  ),
    .prdata_o  ( plic_prdata  ),
    .pready_o  ( plic_pready  ),
    .pslverr_o ( plic_pslverr ),
    .reg_o     ( plic_reg_bus )
  );

  `REG_BUS_TYPEDEF_ALL(plic, logic[31:0], logic[31:0], logic[3:0])
  plic_req_t plic_req;
  plic_rsp_t plic_rsp;

  `REG_BUS_ASSIGN_TO_REQ(plic_req, plic_reg_bus)
  `REG_BUS_ASSIGN_FROM_RSP(plic_reg_bus, plic_rsp)

  plic_top #(
    .N_SOURCE    ( g6lc_soc::NumSources  ),
    .N_TARGET    ( g6lc_soc::NumTargets  ),
    .MAX_PRIO    ( g6lc_soc::MaxPriority ),
    .reg_req_t   ( plic_req_t            ),
    .reg_rsp_t   ( plic_rsp_t            )
  ) i_plic (
    .clk_i         ( clk_uncore_i ),
    .rst_ni        ( ndmreset_n   ),
    .req_i         ( plic_req     ),
    .resp_o        ( plic_rsp     ),
    .le_i          ( '0           ), // 0:level 1:edge
    .irq_sources_i ( irq_sources  ),
    .eip_targets_o ( irqs         )
  );

  // ---------------------------------------------------------------------
  // UART â axi2apb (registered) -> apb_uart
  // ---------------------------------------------------------------------
  logic         uart_penable;
  logic         uart_pwrite;
  logic [31:0]  uart_paddr;
  logic         uart_psel;
  logic [31:0]  uart_pwdata;
  logic [31:0]  uart_prdata;
  logic         uart_pready;
  logic         uart_pslverr;

  g6lc_axi2apb_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH    ),
    .APB_ADDR_WIDTH ( 32                )
  ) i_axi2apb_uart (
    .clk_i     ( clk_uncore_i   ),
    .rst_ni    ( ndmreset_n     ),
    .slv_req_i ( mst_req[g6lc_soc::UART]  ),
    .slv_resp_o( mst_resp[g6lc_soc::UART] ),
    .psel_o    ( uart_psel      ),
    .penable_o ( uart_penable   ),
    .pwrite_o  ( uart_pwrite    ),
    .paddr_o   ( uart_paddr     ),
    .pwdata_o  ( uart_pwdata    ),
    .prdata_i  ( uart_prdata    ),
    .pready_i  ( uart_pready    ),
    .pslverr_i ( uart_pslverr   )
  );

  apb_uart i_apb_uart (
    .CLK     ( clk_uncore_i      ),
    .RSTN    ( ndmreset_n        ),
    .PSEL    ( uart_psel         ),
    .PENABLE ( uart_penable      ),
    .PWRITE  ( uart_pwrite       ),
    .PADDR   ( uart_paddr[4:2]   ),
    .PWDATA  ( uart_pwdata       ),
    .PRDATA  ( uart_prdata       ),
    .PREADY  ( uart_pready       ),
    .PSLVERR ( uart_pslverr      ),
    .INT     ( irq_sources[0]    ),
    .OUT1N   (                   ),
    .OUT2N   (                   ),
    .RTSN    (                   ),
    .DTRN    (                   ),
    .CTSN    ( 1'b0              ),
    .DSRN    ( 1'b0              ),
    .DCDN    ( 1'b0              ),
    .RIN     ( 1'b0              ),
    .SIN     ( uart_rx_i         ),
    .SOUT    ( uart_tx_o         )
  );

  // ---------------------------------------------------------------------
  // Timer â axi2apb (registered) -> apb_timer (registered response)
  // ---------------------------------------------------------------------
  logic         timer_penable;
  logic         timer_pwrite;
  logic [31:0]  timer_paddr;
  logic         timer_psel;
  logic [31:0]  timer_pwdata;
  logic [31:0]  timer_prdata;
  logic         timer_pready;
  logic         timer_pslverr;

  g6lc_axi2apb_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH    ),
    .APB_ADDR_WIDTH ( 32                )
  ) i_axi2apb_timer (
    .clk_i     ( clk_uncore_i   ),
    .rst_ni    ( ndmreset_n     ),
    .slv_req_i ( mst_req[g6lc_soc::Timer]  ),
    .slv_resp_o( mst_resp[g6lc_soc::Timer] ),
    .psel_o    ( timer_psel     ),
    .penable_o ( timer_penable  ),
    .pwrite_o  ( timer_pwrite   ),
    .paddr_o   ( timer_paddr    ),
    .pwdata_o  ( timer_pwdata   ),
    .prdata_i  ( timer_prdata   ),
    .pready_i  ( timer_pready   ),
    .pslverr_i ( timer_pslverr  )
  );

  apb_timer #(
    .APB_ADDR_WIDTH ( 32 ),
    .TIMER_CNT      ( 2  )
  ) i_timer (
    .HCLK    ( clk_uncore_i      ),
    .HRESETn ( ndmreset_n        ),
    .PSEL    ( timer_psel        ),
    .PENABLE ( timer_penable     ),
    .PWRITE  ( timer_pwrite      ),
    .PADDR   ( timer_paddr       ),
    .PWDATA  ( timer_pwdata      ),
    .PRDATA  ( timer_prdata      ),
    .PREADY  ( timer_pready      ),
    .PSLVERR ( timer_pslverr     ),
    .irq_o   ( irq_sources[6:3]  )
  );

  // ---------------------------------------------------------------------
  // G6LC virtio-net controller at the legacy Ethernet aperture
  // ---------------------------------------------------------------------
  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;
  logic net_legacy_irq;
  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;
  logic [G6LCCfg.NetNumPorts-1:0] net_pcs_hi_ber_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_underflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_bit_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_block_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_cc_underflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_ep_tx_valid, net_ep_tx_ready, net_ep_tx_sof, net_ep_tx_eof;
  logic [G6LCCfg.NetNumPorts*NetDataWidth-1:0] net_ep_tx_data;
  logic [G6LCCfg.NetNumPorts*4-1:0] net_ep_tx_len, net_ep_rx_len;
  logic [G6LCCfg.NetNumPorts-1:0] net_ep_rx_valid, net_ep_rx_ready, net_ep_rx_last, net_ep_rx_sof;
  logic [G6LCCfg.NetNumPorts*NetDataWidth-1:0] net_ep_rx_data;
  logic [G6LCCfg.NetNumPorts-1:0] net_gmii_tx_rst_n, net_gmii_rx_rst_n;
  logic [G6LCCfg.NetNumPorts-1:0] net_xgmii_tx_rst_n, net_xgmii_rx_rst_n;
  logic net_inval_valid_unc, net_inval_ready_unc, net_inval_done_unc;
  logic [63:0] net_inval_addr_unc;
  logic net_l1_inval_valid, net_l1_inval_ready;
  logic [63:0] net_l1_inval_addr;

  if (G6LC_NET_EN) begin : gen_g6lc_net
    if (NetDataWidth == 64) begin : gen_net_wide_ep
      g6lc_net_soc_ep64 #(
        .NumPorts(G6LCCfg.NetNumPorts), .QueueDepth(256),
        .SpeedMbps(G6LCCfg.NetSpeedMbps), .PortSpeedMbps(G6LCCfg.NetPortSpeedMbps), .Mtu(1500),
        .DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .PhyMode(NetPhyMode), .MacBase(NetMacBase), .InvalLineBytes(G6LCCfg.DCACHE_LINE_WIDTH/8)
      ) i_g6lc_net (
        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .pcs_hi_ber_i(net_pcs_hi_ber_unc), .pma_tx_overflow_i(net_pma_tx_overflow_unc),
        .pma_tx_underflow_i(net_pma_tx_underflow_unc), .pma_rx_bit_overflow_i(net_pma_rx_bit_overflow_unc),
        .pma_rx_block_overflow_i(net_pma_rx_block_overflow_unc),
        .pma_rx_cc_underflow_i(net_pma_rx_cc_underflow_unc),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),
        .net_slv_resp_o(mst_resp[g6lc_soc::Ethernet]),
        .dma_req_o(net_axi_req), .dma_resp_i(net_axi_resp),
        .inval_valid_o(net_inval_valid_unc), .inval_addr_o(net_inval_addr_unc),
        .inval_ready_i(net_inval_ready_unc), .inval_done_i(net_inval_done_unc),
        .eth_tx_valid_o(net_ep_tx_valid), .eth_tx_ready_i(net_ep_tx_ready),
        .eth_tx_data_o(net_ep_tx_data), .eth_tx_len_o(net_ep_tx_len),
        .eth_tx_sof_o(net_ep_tx_sof), .eth_tx_eof_o(net_ep_tx_eof),
        .eth_rx_valid_i(net_ep_rx_valid), .eth_rx_ready_o(net_ep_rx_ready),
        .eth_rx_data_i(net_ep_rx_data), .eth_rx_len_i(net_ep_rx_len),
        .eth_rx_sof_i(net_ep_rx_sof), .eth_rx_eof_i(net_ep_rx_last),
        .irqs_o(net_irqs)
      );
      assign net_legacy_irq = 1'b0;
    end else begin : gen_net_byte_ep
      g6lc_net_soc_ep #(
        .NumPorts(G6LCCfg.NetNumPorts), .QueueDepth(256),
        .SpeedMbps(G6LCCfg.NetSpeedMbps), .PortSpeedMbps(G6LCCfg.NetPortSpeedMbps), .Mtu(1500),
        .DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .PhyMode(NetPhyMode), .MacBase(NetMacBase)
      ) i_g6lc_net (
        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .pcs_hi_ber_i(net_pcs_hi_ber_unc), .pma_tx_overflow_i(net_pma_tx_overflow_unc),
        .pma_tx_underflow_i(net_pma_tx_underflow_unc), .pma_rx_bit_overflow_i(net_pma_rx_bit_overflow_unc),
        .pma_rx_block_overflow_i(net_pma_rx_block_overflow_unc),
        .pma_rx_cc_underflow_i(net_pma_rx_cc_underflow_unc),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),
        .net_slv_resp_o(mst_resp[g6lc_soc::Ethernet]),
        .dma_req_o(net_axi_req), .dma_resp_i(net_axi_resp),
        .inval_valid_o(net_inval_valid_unc), .inval_addr_o(net_inval_addr_unc),
        .inval_ready_i(net_inval_ready_unc), .inval_done_i(net_inval_done_unc),
        .eth_tx_valid_o(net_ep_tx_valid), .eth_tx_ready_i(net_ep_tx_ready),
        .eth_tx_data_o(net_ep_tx_data), .eth_tx_sof_o(net_ep_tx_sof),
        .eth_tx_eof_o(net_ep_tx_eof),
        .eth_rx_valid_i(net_ep_rx_valid), .eth_rx_ready_o(net_ep_rx_ready),
        .eth_rx_data_i(net_ep_rx_data), .eth_rx_last_i(net_ep_rx_last),
        .irqs_o(net_irqs), .legacy_irq_o(net_legacy_irq)
      );
      for (genvar byte_port = 0; byte_port < G6LCCfg.NetNumPorts; byte_port++) begin : gen_byte_tx_len
        assign net_ep_tx_len[byte_port*4 +: 4] = 4'd1;
      end
    end

    // The system-clock network stream remains observable in every mode. GMII
    // mode consumes the byte stream internally through the clock-crossed first
    // party PHY adapters; stream mode exports both directions for a packet
    // reactor, PCS shim, or board-level PHY adapter.
    assign net_phy_tx_valid_o = net_ep_tx_valid;
    assign net_phy_tx_data_o  = net_ep_tx_data;
    assign net_phy_tx_len_o   = net_ep_tx_len;
    assign net_phy_tx_sof_o   = net_ep_tx_sof;
    assign net_phy_tx_eof_o   = net_ep_tx_eof;

    if (NetPhyMode == 1) begin : gen_net_gmii_phy
      for (genvar gmii_port = 0; gmii_port < G6LCCfg.NetNumPorts; gmii_port++) begin : gen_gmii_port
        rstgen i_net_gmii_tx_rstgen (
          .clk_i(net_gmii_tx_clk_i[gmii_port]), .rst_ni(rst_ni & (~ndmreset)),
          .test_mode_i(test_mode_i), .rst_no(net_gmii_tx_rst_n[gmii_port]), .init_no()
        );
        rstgen i_net_gmii_rx_rstgen (
          .clk_i(net_gmii_rx_clk_i[gmii_port]), .rst_ni(rst_ni & (~ndmreset)),
          .test_mode_i(test_mode_i), .rst_no(net_gmii_rx_rst_n[gmii_port]), .init_no()
        );

        g6lc_net_gmii_tx #(
          .LogDepth(7), .Watermark(16), .IfgBytes(12)
        ) i_net_gmii_tx (
          .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
          .s_valid_i(net_ep_tx_valid[gmii_port]), .s_ready_o(net_ep_tx_ready[gmii_port]),
          .s_data_i(net_ep_tx_data[gmii_port*8 +: 8]), .s_eof_i(net_ep_tx_eof[gmii_port]),
          .gmii_clk_i(net_gmii_tx_clk_i[gmii_port]), .gmii_rst_ni(net_gmii_tx_rst_n[gmii_port]),
          .gmii_txd_o(net_gmii_txd_o[gmii_port*8 +: 8]),
          .gmii_tx_en_o(net_gmii_tx_en_o[gmii_port]),
          .gmii_tx_er_o(net_gmii_tx_er_o[gmii_port]),
          .underflow_o(net_gmii_tx_underflow_o[gmii_port]), .level_o()
        );

        g6lc_net_gmii_rx #(
          // Hold at least one maximum MTU-class wire frame across CDC/backpressure.
          .LogDepth(11)
        ) i_net_gmii_rx (
          .gmii_clk_i(net_gmii_rx_clk_i[gmii_port]), .gmii_rst_ni(net_gmii_rx_rst_n[gmii_port]),
          .gmii_rxd_i(net_gmii_rxd_i[gmii_port*8 +: 8]),
          .gmii_rx_dv_i(net_gmii_rx_dv_i[gmii_port]),
          .gmii_rx_er_i(net_gmii_rx_er_i[gmii_port]),
          .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
          .m_valid_o(net_ep_rx_valid[gmii_port]), .m_ready_i(net_ep_rx_ready[gmii_port]),
          .m_data_o(net_ep_rx_data[gmii_port*8 +: 8]),
          .m_last_o(net_ep_rx_last[gmii_port]),
          .overflow_o(net_gmii_rx_overflow_o[gmii_port]), .level_o()
        );
      end
      assign net_ep_rx_len = '0;
      assign net_ep_rx_sof = '0;
      assign net_link_up = '1;
      assign net_phy_rx_ready_o = '0;
      assign net_xgmii_txd_o = '0;
      assign net_xgmii_txc_o = '0;
      assign net_xgmii_tx_underflow_o = '0;
      assign net_xgmii_tx_protocol_error_o = '0;
      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
      assign net_pcs_tx_data_o = '0;
      assign net_pcs_tx_hdr_o = '0;
      assign net_pcs_tx_bad_block_o = '0;
      assign net_pcs_rx_bad_block_o = '0;
      assign net_pma_tx_data_o = '0;
      assign net_pma_tx_valid_o = '0;
      assign net_pma_tx_overflow_o = '0;
      assign net_pma_tx_underflow_o = '0;
      assign net_pma_rx_bit_overflow_o = '0;
      assign net_pma_rx_block_overflow_o = '0;
      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
      assign net_pcs_hi_ber_unc = '0;
      assign net_pma_tx_overflow_unc = '0;
      assign net_pma_tx_underflow_unc = '0;
      assign net_pma_rx_bit_overflow_unc = '0;
      assign net_pma_rx_block_overflow_unc = '0;
      assign net_pma_rx_cc_underflow_unc = '0;
    end else if ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4)) begin : gen_net_xgmii_phy
      if (NetDataWidth == 64) begin : gen_xgmii_wide
        logic [G6LCCfg.NetNumPorts*64-1:0] xgmii_txd_int, xgmii_rxd_int;
        logic [G6LCCfg.NetNumPorts*8-1:0]  xgmii_txc_int, xgmii_rxc_int;

        for (genvar xgmii_port = 0; xgmii_port < G6LCCfg.NetNumPorts; xgmii_port++) begin : gen_xgmii_port
          rstgen i_net_xgmii_tx_rstgen (
            .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_tx_rst_n[xgmii_port]), .init_no()
          );
          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          logic pma_tx_overflow_sticky, pma_tx_underflow_sticky;
          logic pma_rx_bit_overflow_sticky, pma_rx_block_overflow_sticky;
          logic pma_rx_cc_underflow, pma_rx_cc_underflow_sticky;
          logic [1:0] pcs_hi_ber_sync_q, pma_tx_overflow_sync_q, pma_tx_underflow_sync_q;
          logic [1:0] pma_rx_bit_overflow_sync_q, pma_rx_block_overflow_sync_q, pma_rx_cc_underflow_sync_q;

          g6lc_net_xgmii_tx #(
            .LogDepth(7), .WatermarkBeats(2)
          ) i_net_xgmii_tx (
            .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
            .s_valid_i(net_ep_tx_valid[xgmii_port]), .s_ready_o(net_ep_tx_ready[xgmii_port]),
            .s_data_i(net_ep_tx_data[xgmii_port*64 +: 64]),
            .s_len_i(net_ep_tx_len[xgmii_port*4 +: 4]),
            .s_sof_i(net_ep_tx_sof[xgmii_port]), .s_eof_i(net_ep_tx_eof[xgmii_port]),
            .xgmii_clk_i(net_xgmii_tx_clk_i[xgmii_port]), .xgmii_rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
            .xgmii_txd_o(xgmii_txd_int[xgmii_port*64 +: 64]),
            .xgmii_txc_o(xgmii_txc_int[xgmii_port*8 +: 8]),
            .underflow_o(net_xgmii_tx_underflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_tx_protocol_error_o[xgmii_port]), .level_o()
          );

          g6lc_net_xgmii_rx #(
            // Hold at least one maximum MTU-class wire frame across CDC/backpressure.
            .LogDepth(9)
          ) i_net_xgmii_rx (
            .xgmii_clk_i(net_xgmii_rx_clk_i[xgmii_port]), .xgmii_rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
            .xgmii_rxd_i(xgmii_rxd_int[xgmii_port*64 +: 64]),
            .xgmii_rxc_i(xgmii_rxc_int[xgmii_port*8 +: 8]),
            .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
            .m_valid_o(net_ep_rx_valid[xgmii_port]), .m_ready_i(net_ep_rx_ready[xgmii_port]),
            .m_data_o(net_ep_rx_data[xgmii_port*64 +: 64]),
            .m_len_o(net_ep_rx_len[xgmii_port*4 +: 4]),
            .m_sof_o(net_ep_rx_sof[xgmii_port]), .m_eof_o(net_ep_rx_last[xgmii_port]),
            .overflow_o(net_xgmii_rx_overflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_rx_protocol_error_o[xgmii_port]), .level_o()
          );

          if (NetPhyMode == 2) begin : gen_xgmii_pins
            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = xgmii_txd_int[xgmii_port*64 +: 64];
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = xgmii_txc_int[xgmii_port*8 +: 8];
            assign xgmii_rxd_int[xgmii_port*64 +: 64] = net_xgmii_rxd_i[xgmii_port*64 +: 64];
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = net_xgmii_rxc_i[xgmii_port*8 +: 8];
            assign net_pcs_tx_data_o[xgmii_port*64 +: 64] = '0;
            assign net_pcs_tx_hdr_o[xgmii_port*2 +: 2] = '0;
            assign net_pcs_tx_bad_block_o[xgmii_port] = 1'b0;
            assign net_pcs_rx_bad_block_o[xgmii_port] = 1'b0;
            assign net_pma_tx_data_o[xgmii_port*16 +: 16] = '0;
            assign net_pma_tx_valid_o[xgmii_port] = 1'b0;
            assign net_pma_tx_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_tx_underflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_bit_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_overflow_o[xgmii_port] = 1'b0;
            assign net_pcs_rx_block_lock_o[xgmii_port] = 1'b0;
            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1'b0;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
            assign pma_rx_cc_underflow = 1'b0;
            assign pma_rx_cc_underflow_sticky = 1'b0;
            assign net_link_up[xgmii_port] = 1'b1;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins
            logic [63:0] pcs_rx_xgmii_data;
            logic [7:0]  pcs_rx_xgmii_ctrl;

            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = '0;
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = '0;
            assign net_pma_tx_data_o[xgmii_port*16 +: 16] = '0;
            assign net_pma_tx_valid_o[xgmii_port] = 1'b0;
            assign net_pma_tx_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_tx_underflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_bit_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_overflow_o[xgmii_port] = 1'b0;

            g6lc_net_pcs64_tx_channel i_net_pcs_tx_channel (
              .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .xgmii_txd_i(xgmii_txd_int[xgmii_port*64 +: 64]),
              .xgmii_txc_i(xgmii_txc_int[xgmii_port*8 +: 8]),
              .tx_data_o(net_pcs_tx_data_o[xgmii_port*64 +: 64]),
              .tx_hdr_o(net_pcs_tx_hdr_o[xgmii_port*2 +: 2]),
              .bad_block_o(net_pcs_tx_bad_block_o[xgmii_port])
            );

            g6lc_net_pcs64_rx_channel i_net_pcs_rx_channel (
              .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .rx_data_i(net_pcs_rx_data_i[xgmii_port*64 +: 64]),
              .rx_hdr_i(net_pcs_rx_hdr_i[xgmii_port*2 +: 2]), .rx_valid_i(1'b1),
              .xgmii_rxd_o(pcs_rx_xgmii_data), .xgmii_rxc_o(pcs_rx_xgmii_ctrl),
              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),
              .block_lock_o(net_pcs_rx_block_lock_o[xgmii_port]), .slip_o(),
              .hi_ber_o(net_pcs_rx_hi_ber_o[xgmii_port]), .invalid_window_count_o()
            );

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
            assign pma_rx_cc_underflow = 1'b0;
            assign pma_rx_cc_underflow_sticky = 1'b0;
          end else begin : gen_pma16_pins
            logic [63:0] pcs_tx_data, pcs_rx_data, pcs_rx_xgmii_data;
            logic [1:0]  pcs_tx_hdr, pcs_rx_hdr;
            logic [7:0]  pcs_rx_xgmii_ctrl;
            logic        pcs_rx_valid;
            logic        pma_tx_rst_n, pma_rx_rst_n;

            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = '0;
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = '0;
            assign net_pcs_tx_data_o[xgmii_port*64 +: 64] = '0;
            assign net_pcs_tx_hdr_o[xgmii_port*2 +: 2] = '0;

            rstgen i_net_pma_tx_rstgen (
              .clk_i(net_pma_tx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
              .test_mode_i(test_mode_i), .rst_no(pma_tx_rst_n), .init_no()
            );
            rstgen i_net_pma_rx_rstgen (
              .clk_i(net_pma_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
              .test_mode_i(test_mode_i), .rst_no(pma_rx_rst_n), .init_no()
            );

            g6lc_net_pcs64_tx_channel i_net_pcs_tx_channel (
              .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .xgmii_txd_i(xgmii_txd_int[xgmii_port*64 +: 64]),
              .xgmii_txc_i(xgmii_txc_int[xgmii_port*8 +: 8]),
              .tx_data_o(pcs_tx_data), .tx_hdr_o(pcs_tx_hdr),
              .bad_block_o(net_pcs_tx_bad_block_o[xgmii_port])
            );

            g6lc_net_pcs64_gearbox_tx i_net_pcs_gbx_tx (
              .blk_clk_i(net_xgmii_tx_clk_i[xgmii_port]), .blk_rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .payload_i(pcs_tx_data), .hdr_i(pcs_tx_hdr), .valid_i(1'b1), .ready_o(),
              .overflow_o(net_pma_tx_overflow_o[xgmii_port]),
              .pma_clk_i(net_pma_tx_clk_i[xgmii_port]), .pma_rst_ni(pma_tx_rst_n),
              .pma_data_o(net_pma_tx_data_o[xgmii_port*16 +: 16]),
              .pma_valid_o(net_pma_tx_valid_o[xgmii_port]),
              .underflow_o(net_pma_tx_underflow_o[xgmii_port])
            );

            g6lc_net_pcs64_gearbox_rx i_net_pcs_gbx_rx (
              .pma_clk_i(net_pma_rx_clk_i[xgmii_port]), .pma_rst_ni(pma_rx_rst_n),
              .pma_data_i(net_pma_rx_data_i[xgmii_port*16 +: 16]),
              .pma_valid_i(net_pma_rx_valid_i[xgmii_port]),
              .bit_overflow_o(net_pma_rx_bit_overflow_o[xgmii_port]),
              .blk_clk_i(net_xgmii_rx_clk_i[xgmii_port]), .blk_rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .block_lock_o(), .payload_o(pcs_rx_data), .hdr_o(pcs_rx_hdr), .valid_o(pcs_rx_valid),
              .ready_i(1'b1), .block_overflow_o(net_pma_rx_block_overflow_o[xgmii_port]), .clockcomp_drop_o(), .clockcomp_insert_o(), .clockcomp_underflow_o(pma_rx_cc_underflow)
            );

            g6lc_net_pcs64_rx_channel #(.InputDescrambled(1'b1)) i_net_pcs_rx_channel (
              .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .rx_data_i(pcs_rx_data), .rx_hdr_i(pcs_rx_hdr), .rx_valid_i(pcs_rx_valid),
              .xgmii_rxd_o(pcs_rx_xgmii_data), .xgmii_rxc_o(pcs_rx_xgmii_ctrl),
              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),
              .block_lock_o(net_pcs_rx_block_lock_o[xgmii_port]), .slip_o(),
              .hi_ber_o(net_pcs_rx_hi_ber_o[xgmii_port]), .invalid_window_count_o()
            );

            always_ff @(posedge net_xgmii_tx_clk_i[xgmii_port] or negedge net_xgmii_tx_rst_n[xgmii_port]) begin
              if (!net_xgmii_tx_rst_n[xgmii_port]) pma_tx_overflow_sticky <= 1'b0;
              else if (net_pma_tx_overflow_o[xgmii_port]) pma_tx_overflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_pma_tx_clk_i[xgmii_port] or negedge pma_tx_rst_n) begin
              if (!pma_tx_rst_n) pma_tx_underflow_sticky <= 1'b0;
              else if (net_pma_tx_underflow_o[xgmii_port]) pma_tx_underflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_pma_rx_clk_i[xgmii_port] or negedge pma_rx_rst_n) begin
              if (!pma_rx_rst_n) pma_rx_bit_overflow_sticky <= 1'b0;
              else if (net_pma_rx_bit_overflow_o[xgmii_port]) pma_rx_bit_overflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_xgmii_rx_clk_i[xgmii_port] or negedge net_xgmii_rx_rst_n[xgmii_port]) begin
              if (!net_xgmii_rx_rst_n[xgmii_port]) begin
                pma_rx_block_overflow_sticky <= 1'b0;
                pma_rx_cc_underflow_sticky <= 1'b0;
              end else begin
                if (net_pma_rx_block_overflow_o[xgmii_port]) pma_rx_block_overflow_sticky <= 1'b1;
                if (pma_rx_cc_underflow) pma_rx_cc_underflow_sticky <= 1'b1;
              end
            end

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end

          // hi-BER is a level with hysteresis. Gearbox overflow/underflow
          // events are sticky-until-reset so a short source-domain pulse cannot
          // be missed by the two-flop uncore synchronizers below.
          always_ff @(posedge clk_uncore_i or negedge ndmreset_n) begin
            if (!ndmreset_n) begin
              pcs_hi_ber_sync_q <= '0;
              pma_tx_overflow_sync_q <= '0;
              pma_tx_underflow_sync_q <= '0;
              pma_rx_bit_overflow_sync_q <= '0;
              pma_rx_block_overflow_sync_q <= '0;
              pma_rx_cc_underflow_sync_q <= '0;
            end else begin
              pcs_hi_ber_sync_q <= {pcs_hi_ber_sync_q[0], net_pcs_rx_hi_ber_o[xgmii_port]};
              pma_tx_overflow_sync_q <= {pma_tx_overflow_sync_q[0], pma_tx_overflow_sticky};
              pma_tx_underflow_sync_q <= {pma_tx_underflow_sync_q[0], pma_tx_underflow_sticky};
              pma_rx_bit_overflow_sync_q <= {pma_rx_bit_overflow_sync_q[0], pma_rx_bit_overflow_sticky};
              pma_rx_block_overflow_sync_q <= {pma_rx_block_overflow_sync_q[0], pma_rx_block_overflow_sticky};
              pma_rx_cc_underflow_sync_q <= {pma_rx_cc_underflow_sync_q[0], pma_rx_cc_underflow_sticky};
            end
          end
          assign net_pcs_hi_ber_unc[xgmii_port] = pcs_hi_ber_sync_q[1];
          assign net_pma_tx_overflow_unc[xgmii_port] = pma_tx_overflow_sync_q[1];
          assign net_pma_tx_underflow_unc[xgmii_port] = pma_tx_underflow_sync_q[1];
          assign net_pma_rx_bit_overflow_unc[xgmii_port] = pma_rx_bit_overflow_sync_q[1];
          assign net_pma_rx_block_overflow_unc[xgmii_port] = pma_rx_block_overflow_sync_q[1];
          assign net_pma_rx_cc_underflow_unc[xgmii_port] = pma_rx_cc_underflow_sync_q[1];

          if (NetPhyMode != 2) begin : gen_pcs_link_sync
            logic [1:0] link_sync_q;
            always_ff @(posedge clk_uncore_i or negedge ndmreset_n) begin
              if (!ndmreset_n) begin
                link_sync_q <= '0;
              end else begin
                link_sync_q <= {link_sync_q[0], net_pcs_rx_block_lock_o[xgmii_port]};
              end
            end
            assign net_link_up[xgmii_port] = link_sync_q[1];
          end
        end
      end else begin : gen_xgmii_width_invalid
        assign net_ep_tx_ready = '0;
        assign net_link_up = '0;
        assign net_ep_rx_valid = '0;
        assign net_ep_rx_data = '0;
        assign net_ep_rx_len = '0;
        assign net_ep_rx_sof = '0;
        assign net_ep_rx_last = '0;
        assign net_xgmii_txd_o = '0;
        assign net_xgmii_txc_o = '0;
        assign net_xgmii_tx_underflow_o = '0;
        assign net_xgmii_tx_protocol_error_o = '0;
        assign net_xgmii_rx_overflow_o = '0;
        assign net_xgmii_rx_protocol_error_o = '0;
        assign net_pcs_tx_data_o = '0;
        assign net_pcs_tx_hdr_o = '0;
        assign net_pcs_tx_bad_block_o = '0;
        assign net_pcs_rx_bad_block_o = '0;
        assign net_pma_tx_data_o = '0;
        assign net_pma_tx_valid_o = '0;
        assign net_pma_tx_overflow_o = '0;
        assign net_pma_tx_underflow_o = '0;
        assign net_pma_rx_bit_overflow_o = '0;
        assign net_pma_rx_block_overflow_o = '0;
        assign net_pcs_rx_block_lock_o = '0;
        assign net_pcs_rx_hi_ber_o = '0;
        assign net_pcs_hi_ber_unc = '0;
        assign net_pma_tx_overflow_unc = '0;
        assign net_pma_tx_underflow_unc = '0;
        assign net_pma_rx_bit_overflow_unc = '0;
        assign net_pma_rx_block_overflow_unc = '0;
      assign net_pma_rx_cc_underflow_unc = '0;
      end
      assign net_phy_rx_ready_o = '0;
      assign net_gmii_txd_o = '0;
      assign net_gmii_tx_en_o = '0;
      assign net_gmii_tx_er_o = '0;
      assign net_gmii_tx_underflow_o = '0;
      assign net_gmii_rx_overflow_o = '0;
    end else begin : gen_net_stream_phy
      assign net_ep_tx_ready = net_phy_tx_ready_i;
      assign net_link_up = '1;
      assign net_ep_rx_valid = net_phy_rx_valid_i;
      assign net_ep_rx_data  = net_phy_rx_data_i;
      assign net_ep_rx_len   = net_phy_rx_len_i;
      assign net_ep_rx_sof   = net_phy_rx_sof_i;
      assign net_ep_rx_last  = net_phy_rx_last_i;
      assign net_phy_rx_ready_o = net_ep_rx_ready;
      assign net_gmii_txd_o = '0;
      assign net_gmii_tx_en_o = '0;
      assign net_gmii_tx_er_o = '0;
      assign net_gmii_tx_underflow_o = '0;
      assign net_gmii_rx_overflow_o = '0;
      assign net_xgmii_txd_o = '0;
      assign net_xgmii_txc_o = '0;
      assign net_xgmii_tx_underflow_o = '0;
      assign net_xgmii_tx_protocol_error_o = '0;
      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
      assign net_pcs_tx_data_o = '0;
      assign net_pcs_tx_hdr_o = '0;
      assign net_pcs_tx_bad_block_o = '0;
      assign net_pcs_rx_bad_block_o = '0;
      assign net_pma_tx_data_o = '0;
      assign net_pma_tx_valid_o = '0;
      assign net_pma_tx_overflow_o = '0;
      assign net_pma_tx_underflow_o = '0;
      assign net_pma_rx_bit_overflow_o = '0;
      assign net_pma_rx_block_overflow_o = '0;
      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
      assign net_pcs_hi_ber_unc = '0;
      assign net_pma_tx_overflow_unc = '0;
      assign net_pma_tx_underflow_unc = '0;
      assign net_pma_rx_bit_overflow_unc = '0;
      assign net_pma_rx_block_overflow_unc = '0;
      assign net_pma_rx_cc_underflow_unc = '0;
    end

    // The endpoint and DMA engine run in the uncore fabric domain, while the
    // hart invalidation input is in the core domain.  Use a toggle handshake;
    // destination acceptance is completion for the WT L1 invalidation input.
    // Configurations with an external inclusive cache hierarchy must instead
    // route this request through the cluster CMO engine, as g6lc_testharness
    // does for hyp8.
    g6lc_net_inval_cdc i_net_inval_cdc (
      .src_clk_i(clk_uncore_i), .src_rst_ni(ndmreset_n),
      .src_valid_i(net_inval_valid_unc), .src_addr_i(net_inval_addr_unc),
      .src_ready_o(net_inval_ready_unc), .src_done_o(net_inval_done_unc),
      .dst_clk_i(clk_core_i), .dst_rst_ni(core_rst_n),
      .dst_valid_o(net_l1_inval_valid), .dst_addr_o(net_l1_inval_addr),
      .dst_ready_i(net_l1_inval_ready)
    );

    for (genvar net_irq = 0; net_irq < G6LCCfg.NetNumPorts; net_irq++) begin : gen_net_irqs
      assign irq_sources[11+net_irq] = net_irqs[net_irq];
    end
  end else begin : gen_no_g6lc_net_dma
    assign net_axi_req = '0;
    assign net_inval_valid_unc = 1'b0;
    assign net_inval_addr_unc = '0;
    assign net_l1_inval_valid = 1'b0;
    assign net_l1_inval_addr = '0;
    assign net_phy_tx_valid_o = '0;
    assign net_phy_tx_data_o = '0;
    assign net_phy_tx_len_o = '0;
    assign net_phy_tx_sof_o = '0;
    assign net_phy_tx_eof_o = '0;
    assign net_phy_rx_ready_o = '0;
    assign net_gmii_txd_o = '0;
    assign net_gmii_tx_en_o = '0;
    assign net_gmii_tx_er_o = '0;
    assign net_gmii_tx_underflow_o = '0;
    assign net_gmii_rx_overflow_o = '0;
    assign net_xgmii_txd_o = '0;
    assign net_xgmii_txc_o = '0;
    assign net_xgmii_tx_underflow_o = '0;
    assign net_xgmii_tx_protocol_error_o = '0;
    assign net_xgmii_rx_overflow_o = '0;
    assign net_xgmii_rx_protocol_error_o = '0;
    assign net_pcs_tx_data_o = '0;
    assign net_pcs_tx_hdr_o = '0;
    assign net_pcs_tx_bad_block_o = '0;
    assign net_pcs_rx_bad_block_o = '0;
    assign net_pma_tx_data_o = '0;
    assign net_pma_tx_valid_o = '0;
    assign net_pma_tx_overflow_o = '0;
    assign net_pma_tx_underflow_o = '0;
    assign net_pma_rx_bit_overflow_o = '0;
    assign net_pma_rx_block_overflow_o = '0;
    assign net_pcs_rx_block_lock_o = '0;
    assign net_pcs_rx_hi_ber_o = '0;
    assign net_irqs = '0;
    assign net_legacy_irq = 1'b0;
    assign net_link_up = '0;
  end

  // ---------------------------------------------------------------------
  // Unused peripheral windows â combinational SLVERR responder on the
  // (already spill-registered) xbar master ports, as upstream.
  // ---------------------------------------------------------------------
  // ---------------------------------------------------------------------
  // USB xHCI + PCIe root-complex attach
  // ---------------------------------------------------------------------
  // USB window at USBBase (16 KiB per-controller stride), PCIe window at
  // PCIeBase (256 MiB contiguous: ECAM low MiB, aperture above, MSI
  // doorbell top 4 KiB). Register-window slaves convert the xbar master
  // ports; the xhci DMA engine masters back into xbar slave port 2.
  // PLIC: usb source 16+i, PCIe MSI vectors sources 20..27 (DTB contract).
  // The serial/PHY seams are simulation tie-offs for now: no USB devices
  // connected, no PCIe endpoint attached -- the host-visible contract
  // (register file, DMA, interrupts, ECAM decode) is what the stock
  // xhci_hcd / pci-host-ecam-generic drivers exercise first.
  localparam int unsigned UsbNumCtrl = 1;

  logic [UsbNumCtrl*4-1:0] usb_port_reset_n_unused;
  logic [UsbNumCtrl*4-1:0] usb_port_enabled_unused;

  // --- PCIe register-window bridge (delayed response: TLP round trips) ---
  logic        pcie_host_req, pcie_host_we;
  logic [27:0] pcie_host_addr;
  logic [31:0] pcie_host_wdata, pcie_host_rdata;
  logic        pcie_host_rvalid, pcie_host_error, pcie_host_ready;

  g6lc_pcie_axi_window #(
    .AxiIdWidth(g6lc_axi_soc::IdWidthSlave), .AxiUserWidth(g6lc_axi_soc::UserWidth)
  ) i_pcie_window (
    .clk_i(clk_uncore_i), .rst_ni(ndmreset_n),
    .aw_id_i   (mst_req[g6lc_soc::PCIe].aw.id),
    // the window bridge truncates to 28 bits, so the window base must be
    // subtracted before truncation: PCIeBase is not 256 MiB aligned and
    // its low 28 bits are nonzero.
    .aw_addr_i (mst_req[g6lc_soc::PCIe].aw.addr - g6lc_soc::PCIeBase),
    .aw_len_i  (mst_req[g6lc_soc::PCIe].aw.len),
    .aw_size_i (mst_req[g6lc_soc::PCIe].aw.size),
    .aw_valid_i(mst_req[g6lc_soc::PCIe].aw_valid),
    .aw_ready_o(mst_resp[g6lc_soc::PCIe].aw_ready),
    .w_data_i  (mst_req[g6lc_soc::PCIe].w.data),
    .w_strb_i  (mst_req[g6lc_soc::PCIe].w.strb),
    .w_last_i  (mst_req[g6lc_soc::PCIe].w.last),
    .w_valid_i (mst_req[g6lc_soc::PCIe].w_valid),
    .w_ready_o (mst_resp[g6lc_soc::PCIe].w_ready),
    .b_id_o    (mst_resp[g6lc_soc::PCIe].b.id),
    .b_resp_o  (mst_resp[g6lc_soc::PCIe].b.resp),
    .b_user_o  (mst_resp[g6lc_soc::PCIe].b.user),
    .b_valid_o (mst_resp[g6lc_soc::PCIe].b_valid),
    .b_ready_i (mst_req[g6lc_soc::PCIe].b_ready),
    .ar_id_i   (mst_req[g6lc_soc::PCIe].ar.id),
    .ar_addr_i (mst_req[g6lc_soc::PCIe].ar.addr - g6lc_soc::PCIeBase),
    .ar_len_i  (mst_req[g6lc_soc::PCIe].ar.len),
    .ar_size_i (mst_req[g6lc_soc::PCIe].ar.size),
    .ar_valid_i(mst_req[g6lc_soc::PCIe].ar_valid),
    .ar_ready_o(mst_resp[g6lc_soc::PCIe].ar_ready),
    .r_id_o    (mst_resp[g6lc_soc::PCIe].r.id),
    .r_data_o  (mst_resp[g6lc_soc::PCIe].r.data),
    .r_resp_o  (mst_resp[g6lc_soc::PCIe].r.resp),
    .r_last_o  (mst_resp[g6lc_soc::PCIe].r.last),
    .r_user_o  (mst_resp[g6lc_soc::PCIe].r.user),
    .r_valid_o (mst_resp[g6lc_soc::PCIe].r_valid),
    .r_ready_i (mst_req[g6lc_soc::PCIe].r_ready),
    .host_req_o(pcie_host_req), .host_we_o(pcie_host_we),
    .host_addr_o(pcie_host_addr), .host_wdata_o(pcie_host_wdata),
    .host_ready_i(pcie_host_ready), .host_rdata_i(pcie_host_rdata),
    .host_rvalid_i(pcie_host_rvalid)
  );

  logic dma_inflight_usbp;
  g6lc_usb_pcie_attach #(
    .UsbNumCtrl(UsbNumCtrl), .UsbMaxSlots(8), .UsbMaxPorts(4),
    .PcieHosts(1), .PcieMsiVectors(8),
    .AxiIdWidth(g6lc_axi::IdWidth),
    .AxiSlvIdWidth(g6lc_axi_soc::IdWidthSlave),
    .AxiUserWidth(g6lc_axi_soc::UserWidth),
    .axi_req_t(g6lc_axi::req_t), .axi_resp_t(g6lc_axi::resp_t)
  ) i_usb_pcie_attach (
    .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .test_en_i(test_mode_i),
    .usb_aw_id_i   (mst_req[g6lc_soc::USB].aw.id),
    .usb_aw_addr_i (mst_req[g6lc_soc::USB].aw.addr),
    .usb_aw_len_i  (mst_req[g6lc_soc::USB].aw.len),
    .usb_aw_size_i (mst_req[g6lc_soc::USB].aw.size),
    .usb_aw_valid_i(mst_req[g6lc_soc::USB].aw_valid),
    .usb_aw_ready_o(mst_resp[g6lc_soc::USB].aw_ready),
    .usb_w_data_i  (mst_req[g6lc_soc::USB].w.data),
    .usb_w_strb_i  (mst_req[g6lc_soc::USB].w.strb),
    .usb_w_last_i  (mst_req[g6lc_soc::USB].w.last),
    .usb_w_valid_i (mst_req[g6lc_soc::USB].w_valid),
    .usb_w_ready_o (mst_resp[g6lc_soc::USB].w_ready),
    .usb_b_id_o    (mst_resp[g6lc_soc::USB].b.id),
    .usb_b_resp_o  (mst_resp[g6lc_soc::USB].b.resp),
    .usb_b_user_o  (mst_resp[g6lc_soc::USB].b.user),
    .usb_b_valid_o (mst_resp[g6lc_soc::USB].b_valid),
    .usb_b_ready_i (mst_req[g6lc_soc::USB].b_ready),
    .usb_ar_id_i   (mst_req[g6lc_soc::USB].ar.id),
    .usb_ar_addr_i (mst_req[g6lc_soc::USB].ar.addr),
    .usb_ar_len_i  (mst_req[g6lc_soc::USB].ar.len),
    .usb_ar_size_i (mst_req[g6lc_soc::USB].ar.size),
    .usb_ar_valid_i(mst_req[g6lc_soc::USB].ar_valid),
    .usb_ar_ready_o(mst_resp[g6lc_soc::USB].ar_ready),
    .usb_r_id_o    (mst_resp[g6lc_soc::USB].r.id),
    .usb_r_data_o  (mst_resp[g6lc_soc::USB].r.data),
    .usb_r_resp_o  (mst_resp[g6lc_soc::USB].r.resp),
    .usb_r_last_o  (mst_resp[g6lc_soc::USB].r.last),
    .usb_r_user_o  (mst_resp[g6lc_soc::USB].r.user),
    .usb_r_valid_o (mst_resp[g6lc_soc::USB].r_valid),
    .usb_r_ready_i (mst_req[g6lc_soc::USB].r_ready),
    .usb_irq_o(usb_irqs[UsbNumCtrl-1:0]),
    .pcie_irq_o(pcie_msi_irqs),
    .dma_mst_req_o(usbp_axi_req), .dma_mst_resp_i(usbp_axi_resp),
    .dma_inflight_o(dma_inflight_usbp),
    .usb_port_connected_i({UsbNumCtrl*4{1'b0}}),
    .usb_port_ls_mode_i({UsbNumCtrl*4{1'b0}}),
    .usb_port_reset_o(usb_port_reset_n_unused),
    .usb_port_enabled_o(usb_port_enabled_unused),
    .pcie_reg_req_i(pcie_host_req), .pcie_reg_we_i(pcie_host_we),
    .pcie_reg_addr_i(pcie_host_addr), .pcie_reg_wdata_i(pcie_host_wdata),
    .pcie_reg_rdata_o(pcie_host_rdata), .pcie_reg_rvalid_o(pcie_host_rvalid),
    .pcie_reg_error_o(pcie_host_error), .pcie_reg_ready_o(pcie_host_ready),
    .pcie_tx_data_o(), .pcie_tx_valid_o(), .pcie_tx_sop_o(), .pcie_tx_eop_o(),
    .pcie_rx_data_i(32'd0), .pcie_rx_valid_i(1'b0),
    .pcie_rx_sop_i(1'b0), .pcie_rx_eop_i(1'b0)
  );

  // unused irq lanes of the parameterized vectors
  assign usb_irqs[3:UsbNumCtrl] = '0;

  for (genvar i = 0; i < NB_MST; i++) begin : gen_err_slave
    if (i == g6lc_soc::GPIO || (i == g6lc_soc::Ethernet && !G6LC_NET_EN)
        || i == g6lc_soc::SPI) begin : gen_slverr
      always_comb begin
        mst_resp[i]          = '0;
        mst_resp[i].aw_ready = 1'b1;
        mst_resp[i].ar_ready = 1'b1;
        mst_resp[i].w_ready  = 1'b1;
        mst_resp[i].b_valid  = mst_req[i].aw_valid;
        mst_resp[i].b.id     = mst_req[i].aw.id;
        mst_resp[i].b.resp   = axi_pkg::RESP_SLVERR;
        mst_resp[i].b.user   = '0;
        mst_resp[i].r_valid  = mst_req[i].ar_valid;
        mst_resp[i].r.id     = mst_req[i].ar.id;
        mst_resp[i].r.resp   = axi_pkg::RESP_SLVERR;
        mst_resp[i].r.data   = 'hdeadbeef;
        mst_resp[i].r.last   = 1'b1;
        mst_resp[i].r.user   = '0;
      end
    end
  end

  // ---------------------------------------------------------------------
  // Boot ROM â registered simple-mem bridge (request + banked read)
  // ---------------------------------------------------------------------
  logic                         rom_req;
  logic                         rom_we;
  logic [AXI_ADDRESS_WIDTH-1:0] rom_addr;
  logic [AXI_DATA_WIDTH/8-1:0]  rom_be;
  logic [AXI_DATA_WIDTH-1:0]    rom_wdata;
  logic [AXI_DATA_WIDTH-1:0]    rom_rdata;

  g6lc_axi2mem_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH    ),
    .RD_LAT         ( 3                 )
  ) i_axi2rom (
    .clk_i     ( clk_uncore_i              ),
    .rst_ni    ( ndmreset_n                ),
    .slv_req_i ( mst_req[g6lc_soc::ROM]    ),
    .slv_resp_o( mst_resp[g6lc_soc::ROM]   ),
    .req_o     ( rom_req                   ),
    .we_o      ( rom_we                    ),
    .addr_o    ( rom_addr                  ),
    .be_o      ( rom_be                    ),
    .wdata_o   ( rom_wdata                 ),
    .rdata_i   ( rom_rdata                 )
  );

  // bootrom (hyp8: banked registered read, +1 over the emit's addr_q stage)
  bootrom i_bootrom (
    .clk_i   ( clk_uncore_i ),
    .req_i   ( rom_req      ),
    .addr_i  ( rom_addr     ),
    .rdata_o ( rom_rdata    )
  );

  // ---------------------------------------------------------------------
  // Debug module â dmi_jtag -> dm_top; slave window via the registered
  // simple-mem bridge (dm_top registers request and response, and dm_mem
  // registers its decode â RD_LAT=4: req -> slave_req_q -> dm_mem req_q ->
  // rdata_q -> slave_rdata_q).
  // ---------------------------------------------------------------------
  dm::dmi_req_t  dmi_req;
  dm::dmi_resp_t dmi_resp;
  logic          dmi_req_valid;
  logic          dmi_req_ready;
  logic          dmi_resp_valid;
  logic          dmi_resp_ready;

  // hyp8: the DTM (dmi_jtag) stays on the raw POR like upstream â it must
  // remain accessible across ndmreset pulses.
  dmi_jtag i_dmi_jtag (
    .clk_i            ( clk_uncore_i   ),
    .rst_ni           ( rst_ni         ),
    .testmode_i       ( test_mode_i    ),
    .dmi_req_o        ( dmi_req        ),
    .dmi_req_valid_o  ( dmi_req_valid  ),
    .dmi_req_ready_i  ( dmi_req_ready  ),
    .dmi_resp_i       ( dmi_resp       ),
    .dmi_resp_ready_o ( dmi_resp_ready ),
    .dmi_resp_valid_i ( dmi_resp_valid ),
    .dmi_rst_no       (                ),
    .tck_i            ( jtag_tck_i     ),
    .tms_i            ( jtag_tms_i     ),
    .trst_ni          ( jtag_trst_ni   ),
    .td_i             ( jtag_tdi_i     ),
    .td_o             ( jtag_tdo_o     ),
    .tdo_oe_o         ( jtag_tdo_oen_o )
  );

  logic                         dm_slave_req;
  logic                         dm_slave_we;
  logic [AXI_ADDRESS_WIDTH-1:0] dm_slave_addr;
  logic [AXI_DATA_WIDTH/8-1:0]  dm_slave_be;
  logic [AXI_DATA_WIDTH-1:0]    dm_slave_wdata;
  logic [AXI_DATA_WIDTH-1:0]    dm_slave_rdata;

  logic                dm_master_req;
  logic [63:0]         dm_master_add;
  logic                dm_master_we;
  logic [63:0]         dm_master_wdata;
  logic [63/8-1:0]     dm_master_be;
  logic                dm_master_gnt;
  logic                dm_master_r_valid;
  logic [63:0]         dm_master_r_rdata;

  g6lc_axi2mem_reg #(
    .AXI_ADDR_WIDTH ( AXI_ADDRESS_WIDTH ),
    .AXI_DATA_WIDTH ( AXI_DATA_WIDTH    ),
    // hyp8: RD_LAT=4 â req_q beat -> dm_top.slave_req_q (+1) -> dm_mem
    // registered request bundle (+1) -> comb decode -> rdata_q (+1) ->
    // dm_top.slave_rdata_q (+1) = 4 cycles, matching the rd_wait counter.
    .RD_LAT         ( 4                 )
  ) i_axi2dm (
    .clk_i     ( clk_uncore_i              ),
    .rst_ni    ( ndmreset_n                ),
    .slv_req_i ( mst_req[g6lc_soc::Debug]  ),
    .slv_resp_o( mst_resp[g6lc_soc::Debug] ),
    .req_o     ( dm_slave_req              ),
    .we_o      ( dm_slave_we               ),
    .addr_o    ( dm_slave_addr             ),
    .be_o      ( dm_slave_be               ),
    .wdata_o   ( dm_slave_wdata            ),
    .rdata_i   ( dm_slave_rdata            )
  );

  dm_top #(
    .NrHarts          ( NH             ),
    .BusWidth         ( AXI_DATA_WIDTH ),
    .SelectableHarts  ( 1'b1           )
  ) i_dm_top (
    .clk_i            ( clk_uncore_i       ),
    .rst_ni           ( ndmreset_n         ),
    .testmode_i       ( test_mode_i        ),
    .ndmreset_o       ( ndmreset           ),
    .dmactive_o       (                    ),
    .debug_req_o      ( debug_req_core     ),
    .unavailable_i    ( '0                 ),
    .hartinfo_i       ( {NH{g6lc_core_pkg::DebugHartInfo}} ),
    .slave_req_i      ( dm_slave_req       ),
    .slave_we_i       ( dm_slave_we        ),
    .slave_addr_i     ( dm_slave_addr      ),
    .slave_be_i       ( dm_slave_be        ),
    .slave_wdata_i    ( dm_slave_wdata     ),
    .slave_rdata_o    ( dm_slave_rdata     ),
    .master_req_o     ( dm_master_req      ),
    .master_add_o     ( dm_master_add      ),
    .master_we_o      ( dm_master_we       ),
    .master_wdata_o   ( dm_master_wdata    ),
    .master_be_o      ( dm_master_be       ),
    .master_gnt_i     ( dm_master_gnt      ),
    .master_r_valid_i ( dm_master_r_valid  ),
    .master_r_rdata_i ( dm_master_r_rdata  ),
    .dmi_rst_ni       ( rst_ni             ),
    .dmi_req_valid_i  ( dmi_req_valid      ),
    .dmi_req_ready_o  ( dmi_req_ready      ),
    .dmi_req_i        ( dmi_req            ),
    .dmi_resp_valid_o ( dmi_resp_valid     ),
    .dmi_resp_ready_i ( dmi_resp_ready     ),
    .dmi_resp_o       ( dmi_resp           )
  );

  // debug module bus master -> xbar slave port 1 (via the adapted
  // axi_adapter â registered request assembly, group-8/9 form)
  g6lc_axi::req_t  dm_axi_m_req;
  g6lc_axi::resp_t dm_axi_m_resp;
  assign slv_req[1]       = dm_axi_m_req;
  assign dm_axi_m_resp    = slv_resp[1];

  axi_adapter #(
    .G6LCCfg    ( G6LCCfg           ),
    .DATA_WIDTH ( AXI_DATA_WIDTH    ),
    .axi_req_t  ( g6lc_axi::req_t   ),
    .axi_rsp_t  ( g6lc_axi::resp_t  )
  ) i_dm_axi_master (
    .clk_i                 ( clk_uncore_i      ),
    .rst_ni                ( ndmreset_n        ),
    .req_i                 ( dm_master_req     ),
    .type_i                ( g6lc_core_pkg::SINGLE_REQ ),
    .amo_i                 ( g6lc_core_pkg::AMO_NONE   ),
    .gnt_o                 ( dm_master_gnt     ),
    .addr_i                ( dm_master_add     ),
    .we_i                  ( dm_master_we      ),
    .wdata_i               ( dm_master_wdata   ),
    .be_i                  ( dm_master_be      ),
    .size_i                ( 2'b11             ),
    .id_i                  ( '0                ),
    .valid_o               ( dm_master_r_valid ),
    .rdata_o               ( dm_master_r_rdata ),
    .id_o                  (                   ),
    .critical_word_o       (                   ),
    .critical_word_valid_o (                   ),
    .axi_req_o             ( dm_axi_m_req      ),
    .axi_resp_i            ( dm_axi_m_resp     )
  );

  // ---------------------------------------------------------------------
  // Hart â g6lc_hart (core clock domain; noc crosses to uncore via the
  // hart's internal axi_cdc; irq/ipi/time_irq/debug_req two-flop sync'd)
  // ---------------------------------------------------------------------
  logic [NH-1:0][1:0] hart_irq;
  for (genvar h = 0; h < NH; h++) begin : gen_hart_irq
    assign hart_irq[h] = irqs[2*h +: 2];
  end

  g6lc_hart #(
    .G6LCCfg ( G6LCCfg ),
    .HypCfg  ( HypCfg  )
  ) i_hart (
    .clk_i               ( clk_core_i    ),
    .clk_uncore_i        ( clk_uncore_i  ),
    .rst_ni              ( core_rst_n    ),
    .boot_addr_i         ( boot_addr_i   ),
    .hart_id_i           ( hart_id_i     ),
    .irq_i               ( hart_irq      ),
    .ipi_i               ( ipi           ),
    .time_irq_i          ( timer_irq     ),
    .rtc_time_i          ( clint_mtime   ),
    .debug_req_i         ( |debug_req_core ),
    .core_wfi_all_o      (               ),
    .core_wake_o         (               ),
    .rvfi_probes_o       (               ),
    .noc_req_o           ( slv_req[0]    ),
    .noc_resp_i          ( slv_resp[0]   ),
    .l1_inval_addr_i     ( net_l1_inval_addr  ),
    .l1_inval_valid_i    ( net_l1_inval_valid ),
    .l1_inval_ready_o    ( net_l1_inval_ready ),
    .cmo_valid_o         (               ),
    .cmo_op_o            (               ),
    .cmo_addr_o          (               ),
    .cmo_ready_i         ( 1'b0          ),
    .cmo_done_i          ( 1'b0          ),
    .l2_miss_i           ( 1'b0          ),
    .l3_hit_i            ( 1'b0          ),
    .l3_miss_i           ( 1'b0          ),
    .pf_issue_i          ( 1'b0          ),
    .pf_train_i          ( 1'b0          ),
    .l2_pwhold_i         ( 1'b0          ),
    .l3_pwhold_i         ( 1'b0          ),
    .l2_pf_issue_i       ( 1'b0          ),
    .l2_pf_useful_i      ( 1'b0          ), .coh_sf_filtered_i      ( 1'b0          ), .coh_sf_broadcast_i      ( 1'b0          ),
    .storamic_pause_i     ( 1'b0          ),
    .storamic_drained_o   (               ),
    .ai_sb_enq_valid_o   (               ),
    .ai_sb_enq_ready_i   ( 1'b0          ),
    .ai_sb_enq_ticket_i  ( '0            ),
    .ai_sb_qid_o         (               ),
    .ai_sb_ticket_o      (               ),
    .ai_sb_desc_ptr_o    (               ),
    .ai_isl_attached_i   ( 1'b0          ),
    .ai_isl_has_completion_i ( 1'b0      ),
    .ai_isl_retired_valid_i  ( 1'b0      ),
    .ai_isl_retired_ticket_i ( '0        ),
    .ai_isl_last_ticket_i    ( '0        ),
    .ai_isl_last_status_i    ( '0        )
  );

  //pragma translate_off
  // M3 bring-up probe (+soc_trace): hart-AR â xbar â ROM slave path.
  logic soc_trace;
  int unsigned soc_lo, soc_hi;
  int unsigned soc_cyc = 0;
  initial begin
    if ((NetDataWidth != 8) && (NetDataWidth != 64)) begin
      $fatal(1, "G6LC_NET_DATA_WIDTH_UNSUPPORTED");
    end
    if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2) && (NetPhyMode != 3) && (NetPhyMode != 4)) begin
      $fatal(1, "G6LC_NET_PHY_MODE_UNSUPPORTED");
    end
    if ((NetDataWidth == 64) && (NetPhyMode == 1)) begin
      $fatal(1, "G6LC_NET_WIDE_GMII_UNSUPPORTED");
    end
    if ((NetDataWidth == 8) && ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4))) begin
      $fatal(1, "G6LC_NET_BYTE_XGMII_UNSUPPORTED");
    end
    soc_trace = $test$plusargs("soc_trace");
    soc_lo = 0;
    soc_hi = 3000;
    void'($value$plusargs("trace_from=%d", soc_lo));
    void'($value$plusargs("trace_to=%d", soc_hi));
  end
  always_ff @(posedge clk_uncore_i) begin
    if (!ndmreset_n) begin
      soc_cyc = 0;
    end else begin
      soc_cyc++;
    end
    if (ndmreset_n && soc_trace && soc_cyc >= soc_lo && soc_cyc <= soc_hi &&
        (slv_req[0].ar_valid || mst_req[g6lc_soc::ROM].ar_valid || rom_req ||
         mst_resp[g6lc_soc::ROM].r_valid || slv_resp[0].r_valid)) begin
      $display("[soc] t=%0t | slv0 arv=%b arr=%b araddr=%h arid=%h rv=%b rr=%b | rom arv=%b arr=%b addr=%h id=%h rv=%b rr=%b rdata=%h rlast=%b | romreq=%b romaddr=%h romrdata=%h",
        $time,
        slv_req[0].ar_valid, slv_resp[0].ar_ready, slv_req[0].ar.addr, slv_req[0].ar.id,
        slv_resp[0].r_valid, slv_req[0].r_ready,
        mst_req[g6lc_soc::ROM].ar_valid, mst_resp[g6lc_soc::ROM].ar_ready,
        mst_req[g6lc_soc::ROM].ar.addr, mst_req[g6lc_soc::ROM].ar.id,
        mst_resp[g6lc_soc::ROM].r_valid, mst_req[g6lc_soc::ROM].r_ready,
        mst_resp[g6lc_soc::ROM].r.data, mst_resp[g6lc_soc::ROM].r.last,
        rom_req, rom_addr, rom_rdata);
    end
  end
  //pragma translate_on

endmodule
