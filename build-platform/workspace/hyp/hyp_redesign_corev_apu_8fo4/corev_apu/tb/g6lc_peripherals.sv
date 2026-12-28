// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
// Modified 2026 Etienne Cimon: opt-in Hyp8 snapshot console.

`include "axi/assign.svh"
`include "register_interface/assign.svh"
`include "register_interface/typedef.svh"

// Xilinx Peripherals
module g6lc_peripherals #(
    parameter int AxiAddrWidth = -1,
    parameter int AxiDataWidth = -1,
    parameter int AxiIdWidth   = -1,
    parameter int AxiUserWidth = 1,
    parameter bit InclUART     = 1,
    parameter bit InclSPI      = 0,
    parameter bit InclEthernet = 0,
    parameter bit InclG6lcNet  = 0,
    parameter int unsigned NetNumPorts = 1,
    parameter int unsigned NetSpeedMbps = 1000,
    parameter [255:0] NetPortSpeedMbps = 256'h0,
    parameter int unsigned NetDataWidth = 8,
    parameter bit NetXgmiiLoopback = 1'b0,
    parameter bit NetPcsLoopback = 1'b0,
    parameter bit NetGearboxLoopback = 1'b0,
    parameter bit NetSerialLoopback = 1'b0,
    parameter [63:0] NetDeviceFeatures = 64'h8000_0101_0001_002b,
    parameter bit NetCacheInvalEn = 1'b1,
    parameter [47:0] NetMacBase = 48'h02_00_00_00_00_01,
    parameter bit InclGPIO     = 0,
    parameter bit InclTimer    = 1
) (
    input  logic       clk_i           , // Clock
    input  logic       rst_ni          , // Asynchronous reset active low
    // Validation-only network XGMII/block and PMA clocks for gearbox loopback.
    input  logic       net_xgmii_clk_i ,
    input  logic       net_pma_clk_i   ,
    input  logic       net_serial_clk_i,
    AXI_BUS.Slave      plic            ,
    AXI_BUS.Slave      uart            ,
    AXI_BUS.Slave      spi             ,
    AXI_BUS.Slave      ethernet        ,
    AXI_BUS.Slave      timer           ,
    // Multi-context PLIC: one MEIP/SEIP pair per core (see g6lc_soc::NumTargets)
    output logic [g6lc_soc::NumTargets-1:0] irq_o,
    // Xg6lcai island completion IRQ → PLIC source 8 / irq_sources[7]
    input  logic       ai_irq_i        ,
    // LibreCore APU guest virtio IRQ → PLIC source 9 / irq_sources[8]
    // (tie 0 until testharness instantiates g6lc_apu_th)
    input  logic       apu_irq_i       ,
    // Storamic control IRQ -> PLIC source 10 / irq_sources[9], VirtIO-blk -> source 11 / [10]
    input  logic       storamic_irq_i  ,
    input  logic       storamic_vio_irq_i,
    // first-party xHCI controller irqs -> irq_sources[16..19] (PLIC <17..20>)
    // and PCIe MSI vectors -> irq_sources[20..27] (PLIC <21..28>)
    input  logic [3:0] usb_irq_i       ,
    input  logic [7:0] pcie_irq_i      ,
    // Dedicated network DMA master port
    output g6lc_axi::req_t  net_dma_req_o,
    input  g6lc_axi::resp_t net_dma_resp_i,
    output logic            net_inval_valid_o,
    output logic [63:0]     net_inval_addr_o,
    input  logic            net_inval_ready_i,
    input  logic            net_inval_done_i,
    // UART
    input  logic       rx_i            ,
    output logic       tx_o            ,
    // Ethernet
    input  wire        eth_txck        ,
    input  wire        eth_rxck        ,
    input  wire        eth_rxctl       ,
    input  wire [3:0]  eth_rxd         ,
    output wire        eth_rst_n       ,
    output wire        eth_tx_en       ,
    output wire [3:0]  eth_txd         ,
    inout  wire        phy_mdio        ,
    output logic       eth_mdc         ,
    // MDIO Interface
    inout              mdio            ,
    output             mdc             ,
    // SPI
    output logic       spi_clk_o       ,
    output logic       spi_mosi        ,
    input  logic       spi_miso        ,
    output logic       spi_ss
);

    // ---------------
    // 1. PLIC
    // ---------------
    logic [g6lc_soc::NumSources-1:0] irq_sources;

    // Source 8: Xg6lcai island. Source 9: APU guest virtio. Rest unused.
    assign irq_sources[7] = ai_irq_i;
    assign irq_sources[8] = apu_irq_i;
    assign irq_sources[9] = storamic_irq_i;
    assign irq_sources[10] = storamic_vio_irq_i;
    // Multi-port net occupies sources 11..10+NetNumPorts (PLIC 12..11+NetNumPorts);
    // the blanket tie-off must start above the driven range. Without the
    // endpoint the full range above 11 is unused.
    // xHCI at 16..19, PCIe MSI at 20..27 per the DTB contract
    for (genvar ui = 0; ui < 4; ui++) begin : gen_usb_src
      assign irq_sources[16+ui] = usb_irq_i[ui];
    end
    for (genvar pi = 0; pi < 8; pi++) begin : gen_pcie_src
      assign irq_sources[20+pi] = pcie_irq_i[pi];
    end
    if (InclG6lcNet) begin : gen_irq_tieoff_net
      if (g6lc_soc::NumSources > 28)
        assign irq_sources[g6lc_soc::NumSources-1:28] = '0;
      if (11+NetNumPorts < 16)
        assign irq_sources[15:11+NetNumPorts] = '0;
    end else begin : gen_irq_tieoff_nonet
      if (g6lc_soc::NumSources > 28)
        assign irq_sources[g6lc_soc::NumSources-1:28] = '0;
      assign irq_sources[15:11] = '0;
    end

    REG_BUS #(
        .ADDR_WIDTH ( 32 ),
        .DATA_WIDTH ( 32 )
    ) reg_bus (clk_i);

    logic         plic_penable;
    logic         plic_pwrite;
    logic [31:0]  plic_paddr;
    logic         plic_psel;
    logic [31:0]  plic_pwdata;
    logic [31:0]  plic_prdata;
    logic         plic_pready;
    logic         plic_pslverr;

    axi2apb_64_32 #(
        .AXI4_ADDRESS_WIDTH ( AxiAddrWidth  ),
        .AXI4_RDATA_WIDTH   ( AxiDataWidth  ),
        .AXI4_WDATA_WIDTH   ( AxiDataWidth  ),
        .AXI4_ID_WIDTH      ( AxiIdWidth    ),
        .AXI4_USER_WIDTH    ( AxiUserWidth  ),
        .BUFF_DEPTH_SLAVE   ( 2             ),
        .APB_ADDR_WIDTH     ( 32            )
    ) i_axi2apb_64_32_plic (
        .ACLK      ( clk_i          ),
        .ARESETn   ( rst_ni         ),
        .test_en_i ( 1'b0           ),
        .AWID_i    ( plic.aw_id     ),
        .AWADDR_i  ( plic.aw_addr   ),
        .AWLEN_i   ( plic.aw_len    ),
        .AWSIZE_i  ( plic.aw_size   ),
        .AWBURST_i ( plic.aw_burst  ),
        .AWLOCK_i  ( plic.aw_lock   ),
        .AWCACHE_i ( plic.aw_cache  ),
        .AWPROT_i  ( plic.aw_prot   ),
        .AWREGION_i( plic.aw_region ),
        .AWUSER_i  ( plic.aw_user   ),
        .AWQOS_i   ( plic.aw_qos    ),
        .AWVALID_i ( plic.aw_valid  ),
        .AWREADY_o ( plic.aw_ready  ),
        .WDATA_i   ( plic.w_data    ),
        .WSTRB_i   ( plic.w_strb    ),
        .WLAST_i   ( plic.w_last    ),
        .WUSER_i   ( plic.w_user    ),
        .WVALID_i  ( plic.w_valid   ),
        .WREADY_o  ( plic.w_ready   ),
        .BID_o     ( plic.b_id      ),
        .BRESP_o   ( plic.b_resp    ),
        .BVALID_o  ( plic.b_valid   ),
        .BUSER_o   ( plic.b_user    ),
        .BREADY_i  ( plic.b_ready   ),
        .ARID_i    ( plic.ar_id     ),
        .ARADDR_i  ( plic.ar_addr   ),
        .ARLEN_i   ( plic.ar_len    ),
        .ARSIZE_i  ( plic.ar_size   ),
        .ARBURST_i ( plic.ar_burst  ),
        .ARLOCK_i  ( plic.ar_lock   ),
        .ARCACHE_i ( plic.ar_cache  ),
        .ARPROT_i  ( plic.ar_prot   ),
        .ARREGION_i( plic.ar_region ),
        .ARUSER_i  ( plic.ar_user   ),
        .ARQOS_i   ( plic.ar_qos    ),
        .ARVALID_i ( plic.ar_valid  ),
        .ARREADY_o ( plic.ar_ready  ),
        .RID_o     ( plic.r_id      ),
        .RDATA_o   ( plic.r_data    ),
        .RRESP_o   ( plic.r_resp    ),
        .RLAST_o   ( plic.r_last    ),
        .RUSER_o   ( plic.r_user    ),
        .RVALID_o  ( plic.r_valid   ),
        .RREADY_i  ( plic.r_ready   ),
        .PENABLE   ( plic_penable   ),
        .PWRITE    ( plic_pwrite    ),
        .PADDR     ( plic_paddr     ),
        .PSEL      ( plic_psel      ),
        .PWDATA    ( plic_pwdata    ),
        .PRDATA    ( plic_prdata    ),
        .PREADY    ( plic_pready    ),
        .PSLVERR   ( plic_pslverr   )
    );

    apb_to_reg i_apb_to_reg (
        .clk_i     ( clk_i        ),
        .rst_ni    ( rst_ni       ),
        .penable_i ( plic_penable ),
        .pwrite_i  ( plic_pwrite  ),
        .paddr_i   ( plic_paddr   ),
        .psel_i    ( plic_psel    ),
        .pwdata_i  ( plic_pwdata  ),
        .prdata_o  ( plic_prdata  ),
        .pready_o  ( plic_pready  ),
        .pslverr_o ( plic_pslverr ),
        .reg_o     ( reg_bus      )
    );

    // define reg type according to REG_BUS above
    `REG_BUS_TYPEDEF_ALL(plic, logic[31:0], logic[31:0], logic[3:0])
    plic_req_t plic_req;
    plic_rsp_t plic_rsp;

    // assign REG_BUS.out to (req_t, rsp_t) pair
    `REG_BUS_ASSIGN_TO_REQ(plic_req, reg_bus)
    `REG_BUS_ASSIGN_FROM_RSP(reg_bus, plic_rsp)

    plic_top #(
      .N_SOURCE    ( g6lc_soc::NumSources  ),
      .N_TARGET    ( g6lc_soc::NumTargets  ),
      .MAX_PRIO    ( g6lc_soc::MaxPriority ),
      .reg_req_t   ( plic_req_t              ),
      .reg_rsp_t   ( plic_rsp_t              )
    ) i_plic (
      .clk_i,
      .rst_ni,
      .req_i         ( plic_req    ),
      .resp_o        ( plic_rsp    ),
      .le_i          ( '0          ), // 0:level 1:edge
      .irq_sources_i ( irq_sources ),
      .eip_targets_o ( irq_o       )
    );

    // ---------------
    // 2. UART
    // ---------------
    logic         uart_penable;
    logic         uart_pwrite;
    logic [31:0]  uart_paddr;
    logic         uart_psel;
    logic [31:0]  uart_pwdata;
    logic [31:0]  uart_prdata;
    logic         uart_pready;
    logic         uart_pslverr;

    axi2apb_64_32 #(
        .AXI4_ADDRESS_WIDTH ( AxiAddrWidth ),
        .AXI4_RDATA_WIDTH   ( AxiDataWidth ),
        .AXI4_WDATA_WIDTH   ( AxiDataWidth ),
        .AXI4_ID_WIDTH      ( AxiIdWidth   ),
        .AXI4_USER_WIDTH    ( AxiUserWidth ),
        .BUFF_DEPTH_SLAVE   ( 2            ),
        .APB_ADDR_WIDTH     ( 32           )
    ) i_axi2apb_64_32_uart (
        .ACLK      ( clk_i          ),
        .ARESETn   ( rst_ni         ),
        .test_en_i ( 1'b0           ),
        .AWID_i    ( uart.aw_id     ),
        .AWADDR_i  ( uart.aw_addr   ),
        .AWLEN_i   ( uart.aw_len    ),
        .AWSIZE_i  ( uart.aw_size   ),
        .AWBURST_i ( uart.aw_burst  ),
        .AWLOCK_i  ( uart.aw_lock   ),
        .AWCACHE_i ( uart.aw_cache  ),
        .AWPROT_i  ( uart.aw_prot   ),
        .AWREGION_i( uart.aw_region ),
        .AWUSER_i  ( uart.aw_user   ),
        .AWQOS_i   ( uart.aw_qos    ),
        .AWVALID_i ( uart.aw_valid  ),
        .AWREADY_o ( uart.aw_ready  ),
        .WDATA_i   ( uart.w_data    ),
        .WSTRB_i   ( uart.w_strb    ),
        .WLAST_i   ( uart.w_last    ),
        .WUSER_i   ( uart.w_user    ),
        .WVALID_i  ( uart.w_valid   ),
        .WREADY_o  ( uart.w_ready   ),
        .BID_o     ( uart.b_id      ),
        .BRESP_o   ( uart.b_resp    ),
        .BVALID_o  ( uart.b_valid   ),
        .BUSER_o   ( uart.b_user    ),
        .BREADY_i  ( uart.b_ready   ),
        .ARID_i    ( uart.ar_id     ),
        .ARADDR_i  ( uart.ar_addr   ),
        .ARLEN_i   ( uart.ar_len    ),
        .ARSIZE_i  ( uart.ar_size   ),
        .ARBURST_i ( uart.ar_burst  ),
        .ARLOCK_i  ( uart.ar_lock   ),
        .ARCACHE_i ( uart.ar_cache  ),
        .ARPROT_i  ( uart.ar_prot   ),
        .ARREGION_i( uart.ar_region ),
        .ARUSER_i  ( uart.ar_user   ),
        .ARQOS_i   ( uart.ar_qos    ),
        .ARVALID_i ( uart.ar_valid  ),
        .ARREADY_o ( uart.ar_ready  ),
        .RID_o     ( uart.r_id      ),
        .RDATA_o   ( uart.r_data    ),
        .RRESP_o   ( uart.r_resp    ),
        .RLAST_o   ( uart.r_last    ),
        .RUSER_o   ( uart.r_user    ),
        .RVALID_o  ( uart.r_valid   ),
        .RREADY_i  ( uart.r_ready   ),
        .PENABLE   ( uart_penable   ),
        .PWRITE    ( uart_pwrite    ),
        .PADDR     ( uart_paddr     ),
        .PSEL      ( uart_psel      ),
        .PWDATA    ( uart_pwdata    ),
        .PRDATA    ( uart_prdata    ),
        .PREADY    ( uart_pready    ),
        .PSLVERR   ( uart_pslverr   )
    );

    if (InclUART) begin : gen_uart
        apb_uart i_apb_uart (
            .CLK     ( clk_i           ),
            .RSTN    ( rst_ni          ),
            .PSEL    ( uart_psel       ),
            .PENABLE ( uart_penable    ),
            .PWRITE  ( uart_pwrite     ),
            .PADDR   ( uart_paddr[4:2] ),
            .PWDATA  ( uart_pwdata     ),
            .PRDATA  ( uart_prdata     ),
            .PREADY  ( uart_pready     ),
            .PSLVERR ( uart_pslverr    ),
            .INT     ( irq_sources[0]  ),
            .OUT1N   (                 ), // keep open
            .OUT2N   (                 ), // keep open
            .RTSN    (                 ), // no flow control
            .DTRN    (                 ), // no flow control
            .CTSN    ( 1'b0            ),
            .DSRN    ( 1'b0            ),
            .DCDN    ( 1'b0            ),
            .RIN     ( 1'b0            ),
            .SIN     ( rx_i            ),
            .SOUT    ( tx_o            )
        );
    end else begin
        // Sim TB uses InclUART=0 + mock_uart. Keep mock_uart out of
        // the simulation-only region so Verilator elaborates it (otherwise APB
        // UART is undriven and OpenSBI console polls hang — R3a RTL hang).
`ifndef G6LC_SIM_SNAPSHOT
        assign irq_sources[0] = 1'b0;
`endif
        mock_uart i_mock_uart (
`ifdef G6LC_SIM_SNAPSHOT
            .rx_irq_o  ( irq_sources[0] ),
`endif
            .clk_i     ( clk_i        ),
            .rst_ni    ( rst_ni       ),
            .penable_i ( uart_penable ),
            .pwrite_i  ( uart_pwrite  ),
            .paddr_i   ( uart_paddr   ),
            .psel_i    ( uart_psel    ),
            .pwdata_i  ( uart_pwdata  ),
            .prdata_o  ( uart_prdata  ),
            .pready_o  ( uart_pready  ),
            .pslverr_o ( uart_pslverr )
        );
    end

    //pragma translate_off
    // r56: UART TX observability at the APB boundary — fires for both
    // the apb_uart and mock_uart arms. Logs every write to the THR
    // register (offset 0 at reg-shift 2) as [uart] <char>, dumps raw
    // bytes to uart.txt in the run dir, and prints a uart_bytes count.
    integer uart_fd = -1;
    int unsigned uart_bytes = 0;
    always_ff @(posedge clk_i) begin
      if (rst_ni && uart_psel && uart_penable && uart_pwrite &&
          (((uart_paddr >> 2) & 3'h7) == 3'd0)) begin
`ifndef G6LC_SIM_SNAPSHOT
        if (uart_fd == -1) uart_fd = $fopen("uart.txt", "w");
        $display("[uart] %c", byte'(uart_pwdata[7:0]));
        if (uart_fd != 0) begin
          $fwrite(uart_fd, "%c", byte'(uart_pwdata[7:0]));
          $fflush(uart_fd);
        end
`endif
        uart_bytes <= uart_bytes + 1;
      end
      // r57: read-side probe — LSR reads during the putc poll are the
      // discriminator for a THRE-spin (prdata==0 forever) vs a real
      // write path. Cap at first 200 reads, then a per-offset histogram.
      if (rst_ni && uart_psel && uart_penable && !uart_pwrite) begin
        int off; off = (uart_paddr >> 2) & 3'h7;
        if (uart_rd_n < 200) begin
          $display("[uart-rd] off=%0d data=%02x", off, uart_prdata[7:0]);
        end
        uart_rd_n <= uart_rd_n + 1;
        uart_rd_hist[off] <= uart_rd_hist[off] + 1;
      end
    end
    // r57: AXI-side discriminator — log AR/R handshake on the UART
    // slave port so "read never arrives at the APB bridge" vs "bridge
    // returns 0" is decidable. Capped like the APB probe.
    int unsigned uart_axi_rd_n = 0;
    always_ff @(posedge clk_i) begin
      if (rst_ni && uart.ar_valid && uart.ar_ready) begin
        if (uart_axi_rd_n < 200)
          $display("[uart-axi-ar] addr=%08x", uart.ar_addr);
        uart_axi_rd_n <= uart_axi_rd_n + 1;
      end
      if (rst_ni && uart.r_valid && uart.r_ready) begin
        if (uart_axi_rd_n < 400)
          $display("[uart-axi-r] data=%016x resp=%0d", uart.r_data, uart.r_resp);
      end
    end
    int unsigned uart_rd_n = 0;
    int unsigned uart_rd_hist [8] = '{default: 0};
    final begin
      $display("[uart] uart_bytes=%0d uart_reads=%0d", uart_bytes, uart_rd_n);
      for (int i = 0; i < 8; i++)
        if (uart_rd_hist[i]) $display("[uart-rd] off=%0d count=%0d", i, uart_rd_hist[i]);
    end
    //pragma translate_on

    // ---------------
    // 3. SPI
    // ---------------
    if (InclSPI) begin : gen_spi
        logic [31:0] s_axi_spi_awaddr;
        logic [7:0]  s_axi_spi_awlen;
        logic [2:0]  s_axi_spi_awsize;
        logic [1:0]  s_axi_spi_awburst;
        logic [0:0]  s_axi_spi_awlock;
        logic [3:0]  s_axi_spi_awcache;
        logic [2:0]  s_axi_spi_awprot;
        logic [3:0]  s_axi_spi_awregion;
        logic [3:0]  s_axi_spi_awqos;
        logic        s_axi_spi_awvalid;
        logic        s_axi_spi_awready;
        logic [31:0] s_axi_spi_wdata;
        logic [3:0]  s_axi_spi_wstrb;
        logic        s_axi_spi_wlast;
        logic        s_axi_spi_wvalid;
        logic        s_axi_spi_wready;
        logic [1:0]  s_axi_spi_bresp;
        logic        s_axi_spi_bvalid;
        logic        s_axi_spi_bready;
        logic [31:0] s_axi_spi_araddr;
        logic [7:0]  s_axi_spi_arlen;
        logic [2:0]  s_axi_spi_arsize;
        logic [1:0]  s_axi_spi_arburst;
        logic [0:0]  s_axi_spi_arlock;
        logic [3:0]  s_axi_spi_arcache;
        logic [2:0]  s_axi_spi_arprot;
        logic [3:0]  s_axi_spi_arregion;
        logic [3:0]  s_axi_spi_arqos;
        logic        s_axi_spi_arvalid;
        logic        s_axi_spi_arready;
        logic [31:0] s_axi_spi_rdata;
        logic [1:0]  s_axi_spi_rresp;
        logic        s_axi_spi_rlast;
        logic        s_axi_spi_rvalid;
        logic        s_axi_spi_rready;

        xlnx_axi_clock_converter i_xlnx_axi_clock_converter_spi (
            .s_axi_aclk     ( clk_i              ),
            .s_axi_aresetn  ( rst_ni             ),

            .s_axi_awid     ( spi.aw_id          ),
            .s_axi_awaddr   ( spi.aw_addr[31:0]  ),
            .s_axi_awlen    ( spi.aw_len         ),
            .s_axi_awsize   ( spi.aw_size        ),
            .s_axi_awburst  ( spi.aw_burst       ),
            .s_axi_awlock   ( spi.aw_lock        ),
            .s_axi_awcache  ( spi.aw_cache       ),
            .s_axi_awprot   ( spi.aw_prot        ),
            .s_axi_awregion ( spi.aw_region      ),
            .s_axi_awqos    ( spi.aw_qos         ),
            .s_axi_awvalid  ( spi.aw_valid       ),
            .s_axi_awready  ( spi.aw_ready       ),
            .s_axi_wdata    ( spi.w_data         ),
            .s_axi_wstrb    ( spi.w_strb         ),
            .s_axi_wlast    ( spi.w_last         ),
            .s_axi_wvalid   ( spi.w_valid        ),
            .s_axi_wready   ( spi.w_ready        ),
            .s_axi_bid      ( spi.b_id           ),
            .s_axi_bresp    ( spi.b_resp         ),
            .s_axi_bvalid   ( spi.b_valid        ),
            .s_axi_bready   ( spi.b_ready        ),
            .s_axi_arid     ( spi.ar_id          ),
            .s_axi_araddr   ( spi.ar_addr[31:0]  ),
            .s_axi_arlen    ( spi.ar_len         ),
            .s_axi_arsize   ( spi.ar_size        ),
            .s_axi_arburst  ( spi.ar_burst       ),
            .s_axi_arlock   ( spi.ar_lock        ),
            .s_axi_arcache  ( spi.ar_cache       ),
            .s_axi_arprot   ( spi.ar_prot        ),
            .s_axi_arregion ( spi.ar_region      ),
            .s_axi_arqos    ( spi.ar_qos         ),
            .s_axi_arvalid  ( spi.ar_valid       ),
            .s_axi_arready  ( spi.ar_ready       ),
            .s_axi_rid      ( spi.r_id           ),
            .s_axi_rdata    ( spi.r_data         ),
            .s_axi_rresp    ( spi.r_resp         ),
            .s_axi_rlast    ( spi.r_last         ),
            .s_axi_rvalid   ( spi.r_valid        ),
            .s_axi_rready   ( spi.r_ready        ),

            .m_axi_awaddr   ( s_axi_spi_awaddr   ),
            .m_axi_awlen    ( s_axi_spi_awlen    ),
            .m_axi_awsize   ( s_axi_spi_awsize   ),
            .m_axi_awburst  ( s_axi_spi_awburst  ),
            .m_axi_awlock   ( s_axi_spi_awlock   ),
            .m_axi_awcache  ( s_axi_spi_awcache  ),
            .m_axi_awprot   ( s_axi_spi_awprot   ),
            .m_axi_awregion ( s_axi_spi_awregion ),
            .m_axi_awqos    ( s_axi_spi_awqos    ),
            .m_axi_awvalid  ( s_axi_spi_awvalid  ),
            .m_axi_awready  ( s_axi_spi_awready  ),
            .m_axi_wdata    ( s_axi_spi_wdata    ),
            .m_axi_wstrb    ( s_axi_spi_wstrb    ),
            .m_axi_wlast    ( s_axi_spi_wlast    ),
            .m_axi_wvalid   ( s_axi_spi_wvalid   ),
            .m_axi_wready   ( s_axi_spi_wready   ),
            .m_axi_bresp    ( s_axi_spi_bresp    ),
            .m_axi_bvalid   ( s_axi_spi_bvalid   ),
            .m_axi_bready   ( s_axi_spi_bready   ),
            .m_axi_araddr   ( s_axi_spi_araddr   ),
            .m_axi_arlen    ( s_axi_spi_arlen    ),
            .m_axi_arsize   ( s_axi_spi_arsize   ),
            .m_axi_arburst  ( s_axi_spi_arburst  ),
            .m_axi_arlock   ( s_axi_spi_arlock   ),
            .m_axi_arcache  ( s_axi_spi_arcache  ),
            .m_axi_arprot   ( s_axi_spi_arprot   ),
            .m_axi_arregion ( s_axi_spi_arregion ),
            .m_axi_arqos    ( s_axi_spi_arqos    ),
            .m_axi_arvalid  ( s_axi_spi_arvalid  ),
            .m_axi_arready  ( s_axi_spi_arready  ),
            .m_axi_rdata    ( s_axi_spi_rdata    ),
            .m_axi_rresp    ( s_axi_spi_rresp    ),
            .m_axi_rlast    ( s_axi_spi_rlast    ),
            .m_axi_rvalid   ( s_axi_spi_rvalid   ),
            .m_axi_rready   ( s_axi_spi_rready   )
        );

        xlnx_axi_quad_spi i_xlnx_axi_quad_spi (
            .ext_spi_clk    ( clk_i                  ),
            .s_axi4_aclk    ( clk_i                  ),
            .s_axi4_aresetn ( rst_ni                 ),
            .s_axi4_awaddr  ( s_axi_spi_awaddr[23:0] ),
            .s_axi4_awlen   ( s_axi_spi_awlen        ),
            .s_axi4_awsize  ( s_axi_spi_awsize       ),
            .s_axi4_awburst ( s_axi_spi_awburst      ),
            .s_axi4_awlock  ( s_axi_spi_awlock       ),
            .s_axi4_awcache ( s_axi_spi_awcache      ),
            .s_axi4_awprot  ( s_axi_spi_awprot       ),
            .s_axi4_awvalid ( s_axi_spi_awvalid      ),
            .s_axi4_awready ( s_axi_spi_awready      ),
            .s_axi4_wdata   ( s_axi_spi_wdata        ),
            .s_axi4_wstrb   ( s_axi_spi_wstrb        ),
            .s_axi4_wlast   ( s_axi_spi_wlast        ),
            .s_axi4_wvalid  ( s_axi_spi_wvalid       ),
            .s_axi4_wready  ( s_axi_spi_wready       ),
            .s_axi4_bresp   ( s_axi_spi_bresp        ),
            .s_axi4_bvalid  ( s_axi_spi_bvalid       ),
            .s_axi4_bready  ( s_axi_spi_bready       ),
            .s_axi4_araddr  ( s_axi_spi_araddr[23:0] ),
            .s_axi4_arlen   ( s_axi_spi_arlen        ),
            .s_axi4_arsize  ( s_axi_spi_arsize       ),
            .s_axi4_arburst ( s_axi_spi_arburst      ),
            .s_axi4_arlock  ( s_axi_spi_arlock       ),
            .s_axi4_arcache ( s_axi_spi_arcache      ),
            .s_axi4_arprot  ( s_axi_spi_arprot       ),
            .s_axi4_arvalid ( s_axi_spi_arvalid      ),
            .s_axi4_arready ( s_axi_spi_arready      ),
            .s_axi4_rdata   ( s_axi_spi_rdata        ),
            .s_axi4_rresp   ( s_axi_spi_rresp        ),
            .s_axi4_rlast   ( s_axi_spi_rlast        ),
            .s_axi4_rvalid  ( s_axi_spi_rvalid       ),
            .s_axi4_rready  ( s_axi_spi_rready       ),

            .io0_i          ( '0                     ),
            .io0_o          ( spi_mosi               ),
            .io0_t          ( '0                     ),
            .io1_i          ( spi_miso               ),
            .io1_o          (                        ),
            .io1_t          ( '0                     ),
            .ss_i           ( '0                     ),
            .ss_o           ( spi_ss                 ),
            .ss_t           ( '0                     ),
            .sck_o          ( spi_clk_o              ),
            .sck_i          ( '0                     ),
            .sck_t          (                        ),
            .ip2intc_irpt   ( irq_sources[1]         )
            // .ip2intc_irpt   ( irq_sources[1]         )
        );
        // assign irq_sources [1] = 1'b0;
    end else begin
        assign spi_clk_o = 1'b0;
        assign spi_mosi = 1'b0;
        assign spi_ss = 1'b0;

        assign irq_sources [1] = 1'b0;
        assign spi.aw_ready = 1'b1;
        assign spi.ar_ready = 1'b1;
        assign spi.w_ready = 1'b1;

        assign spi.b_valid = spi.aw_valid;
        assign spi.b_id = spi.aw_id;
        assign spi.b_resp = axi_pkg::RESP_SLVERR;
        assign spi.b_user = '0;

        assign spi.r_valid = spi.ar_valid;
        assign spi.r_resp = axi_pkg::RESP_SLVERR;
        assign spi.r_data = 'hdeadbeef;
        assign spi.r_last = 1'b1;
    end


    // Validation serial-reference clock derivation. net_serial_clk_i is the
    // serial bit clock. The PMA16 unit clock is sixteen bit periods and the
    // XGMII/block clock is sixty-six bit periods, preserving the required
    // 33:8 XGMII/PMA period ratio while allowing the harness time step to
    // represent the serial bit clock exactly.
    logic       serial_pma_clk;
    logic       serial_xgmii_clk;
    logic [2:0] serial_pma_div_q;
    logic [5:0] serial_xgmii_div_q;
    always_ff @(posedge net_serial_clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        serial_pma_div_q <= '0;
        serial_xgmii_div_q <= '0;
        serial_pma_clk <= 1'b0;
        serial_xgmii_clk <= 1'b0;
      end else begin
        if (serial_pma_div_q == 3'd7) begin
          serial_pma_div_q <= '0;
          serial_pma_clk <= !serial_pma_clk;
        end else begin
          serial_pma_div_q <= serial_pma_div_q + 3'd1;
        end
        if (serial_xgmii_div_q == 6'd32) begin
          serial_xgmii_div_q <= '0;
          serial_xgmii_clk <= !serial_xgmii_clk;
        end else begin
          serial_xgmii_div_q <= serial_xgmii_div_q + 6'd1;
        end
      end
    end

    // ---------------
    // 4. Ethernet / G6LC virtio-net
    // ---------------
    if (InclG6lcNet) begin : gen_g6lc_net
      g6lc_axi_soc::req_slv_t  net_slv_req;
      g6lc_axi_soc::resp_slv_t net_slv_resp;
      logic [NetNumPorts-1:0] net_irqs;
      logic net_legacy_irq;

      `AXI_ASSIGN_TO_REQ(net_slv_req, ethernet)
      `AXI_ASSIGN_FROM_RESP(ethernet, net_slv_resp)

      if (NetDataWidth == 64) begin : gen_wide_net_endpoint
        localparam int unsigned EpPhyMode =
            (NetSerialLoopback || NetGearboxLoopback) ? 4 :
            (NetPcsLoopback ? 3 : (NetXgmiiLoopback ? 2 : 0));
        logic [NetNumPorts-1:0] ep_tx_valid, ep_tx_ready, ep_tx_sof, ep_tx_eof;
        logic [NetNumPorts-1:0] ep_rx_valid, ep_rx_ready, ep_rx_sof, ep_rx_eof;
        logic [NetNumPorts*64-1:0] ep_tx_data, ep_rx_data;
        logic [NetNumPorts*4-1:0] ep_tx_len, ep_rx_len;
        logic [NetNumPorts-1:0] ep_link_up;
        logic [NetNumPorts-1:0] ep_pcs_hi_ber, ep_pma_tx_ovf, ep_pma_tx_udf;
        logic [NetNumPorts-1:0] ep_pma_rx_bit_ovf, ep_pma_rx_blk_ovf, ep_pma_rx_cc_udf;

        g6lc_net_soc_ep64 #(
          .NumPorts(NetNumPorts), .QueueDepth(256), .SpeedMbps(NetSpeedMbps), .PortSpeedMbps(NetPortSpeedMbps), .Mtu(1500),
          .PhyMode(EpPhyMode),
          .LoopbackEn(!(NetXgmiiLoopback || NetPcsLoopback || NetGearboxLoopback || NetSerialLoopback)),
          .DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .MacBase(NetMacBase), .InvalLineBytes(16)
        ) i_g6lc_net (
          .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(1'b0), .link_up_i(ep_link_up),
          .pcs_hi_ber_i(ep_pcs_hi_ber), .pma_tx_overflow_i(ep_pma_tx_ovf), .pma_tx_underflow_i(ep_pma_tx_udf),
          .pma_rx_bit_overflow_i(ep_pma_rx_bit_ovf), .pma_rx_block_overflow_i(ep_pma_rx_blk_ovf), .pma_rx_cc_underflow_i(ep_pma_rx_cc_udf),
          .net_slv_req_i(net_slv_req), .net_slv_resp_o(net_slv_resp),
          .dma_req_o(net_dma_req_o), .dma_resp_i(net_dma_resp_i),
          .inval_valid_o(net_inval_valid_o), .inval_addr_o(net_inval_addr_o),
          .inval_ready_i(net_inval_ready_i), .inval_done_i(net_inval_done_i),
          .eth_tx_valid_o(ep_tx_valid), .eth_tx_ready_i(ep_tx_ready), .eth_tx_data_o(ep_tx_data),
          .eth_tx_len_o(ep_tx_len), .eth_tx_sof_o(ep_tx_sof), .eth_tx_eof_o(ep_tx_eof),
          .eth_rx_valid_i(ep_rx_valid), .eth_rx_ready_o(ep_rx_ready), .eth_rx_data_i(ep_rx_data),
          .eth_rx_len_i(ep_rx_len), .eth_rx_sof_i(ep_rx_sof), .eth_rx_eof_i(ep_rx_eof),
          .irqs_o(net_irqs)
        );

        assign net_legacy_irq = 1'b0;

        if (NetXgmiiLoopback || NetPcsLoopback || NetGearboxLoopback || NetSerialLoopback) begin : gen_xgmii_loopback
          for (genvar net_xg_port = 0; net_xg_port < NetNumPorts; net_xg_port++) begin : gen_port_xgmii
            logic [63:0] xgmii_wire_d;
            logic [7:0]  xgmii_wire_c;
            logic [63:0] xgmii_rx_wire_d;
            logic [7:0]  xgmii_rx_wire_c;
            logic        phy_clk;
            logic        xgmii_link_up_phy;
            logic        xgmii_link_up;
            logic [1:0]  xgmii_link_sync_q;
            logic        xgmii_tx_ready_raw;
            logic        ep_tx_valid_link;

            // Gearbox validation uses the remote-driven 33:8 XGMII/PMA clock
            // pair. Legacy direct compositions retain the original clk_i seam.
            assign phy_clk = (NetSerialLoopback != 0) ? serial_xgmii_clk :
                             ((NetGearboxLoopback != 0) ? net_xgmii_clk_i : clk_i);

            // Hold packet input while the validation PHY performs block-lock
            // training. Idle PCS blocks still flow continuously, so the link
            // can lock without depending on the first data frame as training
            // traffic; unlike the ungated seam, the one-shot bare-metal
            // witnesses cannot lose their only frame to pre-lock startup.
            // Link training status originates in the receive block-clock
            // domain. Synchronize the slow level before using it in the
            // system-side XGMII adapter handshake.
            always_ff @(posedge clk_i or negedge rst_ni) begin
              if (!rst_ni) begin
                xgmii_link_sync_q <= '0;
              end else begin
                xgmii_link_sync_q <= {xgmii_link_sync_q[0], xgmii_link_up_phy};
              end
            end
            assign xgmii_link_up = xgmii_link_sync_q[1];
            assign ep_link_up[net_xg_port] = xgmii_link_up;

            assign ep_tx_valid_link = ep_tx_valid[net_xg_port] && xgmii_link_up;
            assign ep_tx_ready[net_xg_port] = xgmii_tx_ready_raw && xgmii_link_up;

            g6lc_net_xgmii_tx i_xgmii_tx (
              .sys_clk_i(clk_i), .sys_rst_ni(rst_ni),
              .s_valid_i(ep_tx_valid_link), .s_ready_o(xgmii_tx_ready_raw),
              .s_data_i(ep_tx_data[net_xg_port*64 +: 64]), .s_len_i(ep_tx_len[net_xg_port*4 +: 4]),
              .s_sof_i(ep_tx_sof[net_xg_port]), .s_eof_i(ep_tx_eof[net_xg_port]),
              .xgmii_clk_i(phy_clk), .xgmii_rst_ni(rst_ni),
              .xgmii_txd_o(xgmii_wire_d), .xgmii_txc_o(xgmii_wire_c),
              .underflow_o(), .protocol_error_o(), .level_o()
            );

            if (NetPcsLoopback || NetGearboxLoopback || NetSerialLoopback) begin : gen_pcs_loop
              logic [63:0] pcs_scr_data;
              logic [1:0]  pcs_scr_hdr;

              g6lc_net_pcs64_tx_channel i_pcs_tx_channel (
                .clk_i(phy_clk), .rst_ni(rst_ni),
                .xgmii_txd_i(xgmii_wire_d), .xgmii_txc_i(xgmii_wire_c),
                .tx_data_o(pcs_scr_data), .tx_hdr_o(pcs_scr_hdr),
                .bad_block_o()
              );

              if (NetGearboxLoopback || NetSerialLoopback) begin : gen_gearbox_loop
                logic [15:0] gbx_tx_pma_data;
                logic        gbx_tx_pma_valid;
                logic [15:0] gbx_rx_pma_data;
                logic        gbx_rx_pma_valid;
                logic [63:0] gbx_rx_data;
                logic [1:0]  gbx_rx_hdr;
                logic        gbx_rx_valid;
                logic        gbx_block_lock;
                logic        pcs_rx_block_lock;
                logic        pcs_hi_ber_phy;
                logic        pma_tx_ovf_phy, pma_tx_udf_phy;
                logic        pma_rx_bit_ovf_phy, pma_rx_blk_ovf_phy, pma_rx_cc_udf_phy;
                logic [1:0]  pcs_hi_ber_sync_q;
                wire         gbx_pma_clk = NetSerialLoopback ? serial_pma_clk : net_pma_clk_i;

                // The packet gate follows the receive PCS channel lock, not
                // merely gearbox extraction lock. The channel monitor needs
                // its own consecutive-valid-block history before decode leaves
                // the idle-gated state.
                assign xgmii_link_up_phy = gbx_block_lock && pcs_rx_block_lock;

                always_ff @(posedge clk_i or negedge rst_ni) begin
                  if (!rst_ni) pcs_hi_ber_sync_q <= '0;
                  else pcs_hi_ber_sync_q <= {pcs_hi_ber_sync_q[0], pcs_hi_ber_phy};
                end
                assign ep_pcs_hi_ber[net_xg_port] = pcs_hi_ber_sync_q[1];
                assign ep_pma_tx_ovf[net_xg_port] = pma_tx_ovf_phy;
                assign ep_pma_tx_udf[net_xg_port] = pma_tx_udf_phy;
                assign ep_pma_rx_bit_ovf[net_xg_port] = pma_rx_bit_ovf_phy;
                assign ep_pma_rx_blk_ovf[net_xg_port] = pma_rx_blk_ovf_phy;
                assign ep_pma_rx_cc_udf[net_xg_port] = pma_rx_cc_udf_phy;

                g6lc_net_pcs64_gearbox_tx i_pcs_gbx_tx (
                  .blk_clk_i(phy_clk), .blk_rst_ni(rst_ni),
                  .payload_i(pcs_scr_data), .hdr_i(pcs_scr_hdr),
                  .valid_i(1'b1), .ready_o(), .overflow_o(pma_tx_ovf_phy),
                  .pma_clk_i(gbx_pma_clk), .pma_rst_ni(rst_ni),
                  .pma_data_o(gbx_tx_pma_data), .pma_valid_o(gbx_tx_pma_valid), .underflow_o(pma_tx_udf_phy)
                );

                if (NetSerialLoopback) begin : gen_serial_medium
                  g6lc_net_pma16_serial_medium i_serial_medium (
                    .pma_clk_i(gbx_pma_clk), .bit_clk_i(net_serial_clk_i), .rst_ni(rst_ni),
                    .tx_data_i(gbx_tx_pma_data), .tx_valid_i(gbx_tx_pma_valid),
                    .rx_data_o(gbx_rx_pma_data), .rx_valid_o(gbx_rx_pma_valid),
                    .tx_fifo_overrun_o(), .serializer_overrun_o(), .rx_fifo_overrun_o()
                  );
                end else begin : gen_parallel_pma_loop
                  assign gbx_rx_pma_data = gbx_tx_pma_data;
                  assign gbx_rx_pma_valid = gbx_tx_pma_valid;
                end

                g6lc_net_pcs64_gearbox_rx i_pcs_gbx_rx (
                  .pma_clk_i(gbx_pma_clk), .pma_rst_ni(rst_ni),
                  .pma_data_i(gbx_rx_pma_data), .pma_valid_i(gbx_rx_pma_valid),
                  .bit_overflow_o(pma_rx_bit_ovf_phy),
                  .blk_clk_i(phy_clk), .blk_rst_ni(rst_ni),
                  .block_lock_o(gbx_block_lock), .payload_o(gbx_rx_data), .hdr_o(gbx_rx_hdr),
                  .valid_o(gbx_rx_valid), .ready_i(1'b1), .block_overflow_o(pma_rx_blk_ovf_phy), .clockcomp_drop_o(), .clockcomp_insert_o(), .clockcomp_underflow_o(pma_rx_cc_udf_phy)
                );

                g6lc_net_pcs64_rx_channel #(.InputDescrambled(1'b1)) i_pcs_rx_channel (
                  .clk_i(phy_clk), .rst_ni(rst_ni),
                  .rx_data_i(gbx_rx_data), .rx_hdr_i(gbx_rx_hdr), .rx_valid_i(gbx_rx_valid),
                  .xgmii_rxd_o(xgmii_rx_wire_d), .xgmii_rxc_o(xgmii_rx_wire_c),
                  .bad_block_o(), .block_lock_o(pcs_rx_block_lock), .slip_o(), .hi_ber_o(pcs_hi_ber_phy), .invalid_window_count_o()
                );
              end else begin : gen_pcs_direct_loop
                assign xgmii_link_up_phy = 1'b1;
                assign ep_pma_tx_ovf[net_xg_port] = 1'b0;
                assign ep_pma_tx_udf[net_xg_port] = 1'b0;
                assign ep_pma_rx_bit_ovf[net_xg_port] = 1'b0;
                assign ep_pma_rx_blk_ovf[net_xg_port] = 1'b0;
                assign ep_pma_rx_cc_udf[net_xg_port] = 1'b0;

                g6lc_net_pcs64_rx_channel i_pcs_rx_channel (
                  .clk_i(phy_clk), .rst_ni(rst_ni),
                  .rx_data_i(pcs_scr_data), .rx_hdr_i(pcs_scr_hdr), .rx_valid_i(1'b1),
                  .xgmii_rxd_o(xgmii_rx_wire_d), .xgmii_rxc_o(xgmii_rx_wire_c),
                  .bad_block_o(), .block_lock_o(), .slip_o(), .hi_ber_o(ep_pcs_hi_ber[net_xg_port]), .invalid_window_count_o()
                );
              end
            end else begin : gen_xgmii_direct_loop
              assign xgmii_link_up_phy = 1'b1;
              assign xgmii_rx_wire_d = xgmii_wire_d;
              assign xgmii_rx_wire_c = xgmii_wire_c;
              assign ep_pcs_hi_ber[net_xg_port] = 1'b0;
              assign ep_pma_tx_ovf[net_xg_port] = 1'b0;
              assign ep_pma_tx_udf[net_xg_port] = 1'b0;
              assign ep_pma_rx_bit_ovf[net_xg_port] = 1'b0;
              assign ep_pma_rx_blk_ovf[net_xg_port] = 1'b0;
              assign ep_pma_rx_cc_udf[net_xg_port] = 1'b0;
            end

            g6lc_net_xgmii_rx i_xgmii_rx (
              .xgmii_clk_i(phy_clk), .xgmii_rst_ni(rst_ni),
              .xgmii_rxd_i(xgmii_rx_wire_d), .xgmii_rxc_i(xgmii_rx_wire_c),
              .sys_clk_i(clk_i), .sys_rst_ni(rst_ni),
              .m_valid_o(ep_rx_valid[net_xg_port]), .m_ready_i(ep_rx_ready[net_xg_port]),
              .m_data_o(ep_rx_data[net_xg_port*64 +: 64]), .m_len_o(ep_rx_len[net_xg_port*4 +: 4]),
              .m_sof_o(ep_rx_sof[net_xg_port]), .m_eof_o(ep_rx_eof[net_xg_port]),
              .overflow_o(), .protocol_error_o(), .level_o()
            );
          end
        end else begin : gen_stream_loopback_ties
          assign ep_link_up = '1;
          assign ep_pcs_hi_ber = '0;
          assign ep_pma_tx_ovf = '0;
          assign ep_pma_tx_udf = '0;
          assign ep_pma_rx_bit_ovf = '0;
          assign ep_pma_rx_blk_ovf = '0;
          assign ep_pma_rx_cc_udf = '0;
          assign ep_tx_ready = '0;
          assign ep_rx_valid = '0;
          assign ep_rx_data = '0;
          assign ep_rx_len = '0;
          assign ep_rx_sof = '0;
          assign ep_rx_eof = '0;
        end
      end else begin : gen_byte_net_endpoint
        g6lc_net_soc_ep #(
          // The simulation harness enables the byte-stream reactor explicitly;
          // the endpoint default remains no-loopback for silicon compositions.
          .NumPorts(NetNumPorts), .QueueDepth(256), .SpeedMbps(NetSpeedMbps), .PortSpeedMbps(NetPortSpeedMbps), .Mtu(1500), .LoopbackEn(1'b1),
          .DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .MacBase(NetMacBase)
        ) i_g6lc_net (
          .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(1'b0), .link_up_i('1),
          .pcs_hi_ber_i('0), .pma_tx_overflow_i('0), .pma_tx_underflow_i('0),
          .pma_rx_bit_overflow_i('0), .pma_rx_block_overflow_i('0), .pma_rx_cc_underflow_i('0),
          .net_slv_req_i(net_slv_req), .net_slv_resp_o(net_slv_resp),
          .dma_req_o(net_dma_req_o), .dma_resp_i(net_dma_resp_i),
          .inval_valid_o(net_inval_valid_o), .inval_addr_o(net_inval_addr_o),
          .inval_ready_i(net_inval_ready_i), .inval_done_i(net_inval_done_i),
          .eth_tx_valid_o(), .eth_tx_ready_i('0), .eth_tx_data_o(),
          .eth_tx_sof_o(), .eth_tx_eof_o(),
          .eth_rx_valid_i('0), .eth_rx_ready_o(), .eth_rx_data_i('0), .eth_rx_last_i('0),
          .irqs_o(net_irqs), .legacy_irq_o(net_legacy_irq)
        );
      end

      for (genvar net_irq_port = 0; net_irq_port < NetNumPorts; net_irq_port++) begin : gen_net_irqs
        // PLIC sources 12..19 correspond to irq_sources[11..18].
        assign irq_sources[11+net_irq_port] = net_irqs[net_irq_port];
      end

      assign irq_sources[2] = net_legacy_irq;
      assign eth_rst_n = 1'b0;
      assign eth_tx_en = 1'b0;
      assign eth_txd = 4'h0;
      assign eth_mdc = 1'b0;
    end else begin : gen_no_g6lc_net
      assign irq_sources[2] = 1'b0;
      assign irq_sources[11] = 1'b0;
      assign net_dma_req_o = '0;
      assign ethernet.aw_ready = 1'b1;
      assign ethernet.ar_ready = 1'b1;
      assign ethernet.w_ready = 1'b1;

      assign ethernet.b_valid = ethernet.aw_valid;
      assign ethernet.b_id = ethernet.aw_id;
      assign ethernet.b_resp = axi_pkg::RESP_SLVERR;
      assign ethernet.b_user = '0;

      assign ethernet.r_valid = ethernet.ar_valid;
      assign ethernet.r_resp = axi_pkg::RESP_SLVERR;
      assign ethernet.r_data = 'hdeadbeef;
      assign ethernet.r_last = 1'b1;

      assign eth_rst_n = 1'b0;
      assign eth_tx_en = 1'b0;
      assign eth_txd = 4'h0;
      assign eth_mdc = 1'b0;
    end

    // ---------------
    // 5. Timer
    // ---------------
    if (InclTimer) begin : gen_timer
        logic         timer_penable;
        logic         timer_pwrite;
        logic [31:0]  timer_paddr;
        logic         timer_psel;
        logic [31:0]  timer_pwdata;
        logic [31:0]  timer_prdata;
        logic         timer_pready;
        logic         timer_pslverr;

        axi2apb_64_32 #(
            .AXI4_ADDRESS_WIDTH ( AxiAddrWidth ),
            .AXI4_RDATA_WIDTH   ( AxiDataWidth ),
            .AXI4_WDATA_WIDTH   ( AxiDataWidth ),
            .AXI4_ID_WIDTH      ( AxiIdWidth   ),
            .AXI4_USER_WIDTH    ( AxiUserWidth ),
            .BUFF_DEPTH_SLAVE   ( 2            ),
            .APB_ADDR_WIDTH     ( 32           )
        ) i_axi2apb_64_32_timer (
            .ACLK      ( clk_i           ),
            .ARESETn   ( rst_ni          ),
            .test_en_i ( 1'b0            ),
            .AWID_i    ( timer.aw_id     ),
            .AWADDR_i  ( timer.aw_addr   ),
            .AWLEN_i   ( timer.aw_len    ),
            .AWSIZE_i  ( timer.aw_size   ),
            .AWBURST_i ( timer.aw_burst  ),
            .AWLOCK_i  ( timer.aw_lock   ),
            .AWCACHE_i ( timer.aw_cache  ),
            .AWPROT_i  ( timer.aw_prot   ),
            .AWREGION_i( timer.aw_region ),
            .AWUSER_i  ( timer.aw_user   ),
            .AWQOS_i   ( timer.aw_qos    ),
            .AWVALID_i ( timer.aw_valid  ),
            .AWREADY_o ( timer.aw_ready  ),
            .WDATA_i   ( timer.w_data    ),
            .WSTRB_i   ( timer.w_strb    ),
            .WLAST_i   ( timer.w_last    ),
            .WUSER_i   ( timer.w_user    ),
            .WVALID_i  ( timer.w_valid   ),
            .WREADY_o  ( timer.w_ready   ),
            .BID_o     ( timer.b_id      ),
            .BRESP_o   ( timer.b_resp    ),
            .BVALID_o  ( timer.b_valid   ),
            .BUSER_o   ( timer.b_user    ),
            .BREADY_i  ( timer.b_ready   ),
            .ARID_i    ( timer.ar_id     ),
            .ARADDR_i  ( timer.ar_addr   ),
            .ARLEN_i   ( timer.ar_len    ),
            .ARSIZE_i  ( timer.ar_size   ),
            .ARBURST_i ( timer.ar_burst  ),
            .ARLOCK_i  ( timer.ar_lock   ),
            .ARCACHE_i ( timer.ar_cache  ),
            .ARPROT_i  ( timer.ar_prot   ),
            .ARREGION_i( timer.ar_region ),
            .ARUSER_i  ( timer.ar_user   ),
            .ARQOS_i   ( timer.ar_qos    ),
            .ARVALID_i ( timer.ar_valid  ),
            .ARREADY_o ( timer.ar_ready  ),
            .RID_o     ( timer.r_id      ),
            .RDATA_o   ( timer.r_data    ),
            .RRESP_o   ( timer.r_resp    ),
            .RLAST_o   ( timer.r_last    ),
            .RUSER_o   ( timer.r_user    ),
            .RVALID_o  ( timer.r_valid   ),
            .RREADY_i  ( timer.r_ready   ),
            .PENABLE   ( timer_penable   ),
            .PWRITE    ( timer_pwrite    ),
            .PADDR     ( timer_paddr     ),
            .PSEL      ( timer_psel      ),
            .PWDATA    ( timer_pwdata    ),
            .PRDATA    ( timer_prdata    ),
            .PREADY    ( timer_pready    ),
            .PSLVERR   ( timer_pslverr   )
        );

        apb_timer #(
                .APB_ADDR_WIDTH ( 32 ),
                .TIMER_CNT      ( 2  )
        ) i_timer (
            .HCLK    ( clk_i            ),
            .HRESETn ( rst_ni           ),
            .PSEL    ( timer_psel       ),
            .PENABLE ( timer_penable    ),
            .PWRITE  ( timer_pwrite     ),
            .PADDR   ( timer_paddr      ),
            .PWDATA  ( timer_pwdata     ),
            .PRDATA  ( timer_prdata     ),
            .PREADY  ( timer_pready     ),
            .PSLVERR ( timer_pslverr    ),
            .irq_o   ( irq_sources[6:3] )
        );
    end
  //pragma translate_off
  initial begin
    if (NetGearboxLoopback && NetDataWidth != 64) begin
      $fatal(1, "NetGearboxLoopback requires NetDataWidth=64");
    end
    if (NetSerialLoopback && NetDataWidth != 64) begin
      $fatal(1, "NetSerialLoopback requires NetDataWidth=64");
    end
  end
  //pragma translate_on

endmodule
