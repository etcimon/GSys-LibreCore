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
// Description: Contains SoC information as constants
package ariane_soc;
  // PLIC contexts: 2 per physical hart (M + S). Fixed at 16 to match plic_regmap.sv
  // (gen_plic_addrmap.py -t 16) and CVA6_MAX_CORES=8. Target 2*c=MEIP, 2*c+1=SEIP.
  // If CVA6_MAX_CORES changes, re-run gen_plic_addrmap.py and keep this in lockstep.
  localparam int unsigned NumTargets = 16;
  // Uart, SPI, Ethernet, reserved
  localparam int unsigned NumSources = 30;
  localparam int unsigned MaxPriority = 7;

  // Crossbar initiator ports (Pulp "slave ports"): core/cluster, debug master,
  // and Xg6lcai island desc-fetch DMA (idle when MatrixEn=0), plus a dedicated
  // G6LC network DMA master port.
  localparam NrSlaves = 4; // actually masters, but slaves on the crossbar

  typedef enum int unsigned {
    DRAM     = 0,
    GPIO     = 1,
    Ethernet = 2,
    SPI      = 3,
    Timer    = 4,
    UART     = 5,
    PLIC     = 6,
    CLINT    = 7,
    ROM      = 8,
    Debug    = 9,
    HPS      = 10
  } axi_slaves_t;

  localparam NB_PERIPHERALS = Debug + 1;

  localparam logic[63:0] DebugLength    = 64'h1000;
  localparam logic[63:0] ROMLength      = 64'h10000;
  localparam logic[63:0] CLINTLength    = 64'hC0000;
  localparam logic[63:0] PLICLength     = 64'h3FF_FFFF;
  localparam logic[63:0] UARTLength     = 64'h1000;
  localparam logic[63:0] TimerLength    = 64'h1000;
  localparam logic[63:0] SPILength      = 64'h800000;
  localparam logic[63:0] EthernetLength = 64'h10000;
  // GPIO window is 4 KiB. When CVA6Cfg.AiCfg.MatrixEn the Xg6lcai island MMIO
  // (cap/doorbell/AI-3 regions) is mapped here; otherwise an error slave.
  localparam logic[63:0] GPIOLength     = 64'h1000;
  localparam logic[63:0] AiIslandBase   = 64'h4000_0000; // alias of GPIOBase
  localparam logic[63:0] AiIslandLength = GPIOLength;
  localparam logic[63:0] HPSLength      = 64'h800000;
`ifdef NEXYS_VIDEO
  localparam logic[63:0] DRAMLength     = 64'h20000000; // 512MByte of DDR on Nexys video board
`else
  localparam logic[63:0] DRAMLength     = 64'h40000000; // 1GByte of DDR (split between two chips on Genesys2)
`endif
  localparam logic[63:0] SRAMLength     = 64'h1800000;  // 24 MByte of SRAM
  // Instantiate AXI protocol checkers
  localparam bit GenProtocolChecker = 1'b0;

  typedef enum logic [63:0] {
    DebugBase    = 64'h0000_0000,
    ROMBase      = 64'h0001_0000,
    CLINTBase    = 64'h0200_0000,
    PLICBase     = 64'h0C00_0000,
    UARTBase     = 64'h1000_0000,
    TimerBase    = 64'h1800_0000,
    SPIBase      = 64'h2000_0000,
    EthernetBase = 64'h3000_0000,
    GPIOBase     = 64'h4000_0000,
    DRAMBase     = 64'h8000_0000,
    HPSBase      = 64'hFF80_0000,
    StoramicBase = 64'h5000_0000
  } soc_bus_start_t;

  localparam logic[63:0] StoramicLength    = 64'h10_0000;
  localparam logic[63:0] StoramicCtrlLength = 64'h1000;
  // PLIC source ID; irq_sources index 9 (AI uses 7, APU 8). Virtio-blk
  // apertures claim 11+ later.
  localparam int unsigned StoramicIrqSource = 10;
  // First virtio-blk transport page (StoramicBase + 0x1000) and its PLIC
  // source ID (irq_sources index 10). ST-037B; DeviceID 0 until media exists.
  localparam logic[63:0] StoramicVirtioOffset = 64'h1000;
  localparam int unsigned StoramicVirtioIrqSource = 11;

  localparam NrRegion = 1;
  localparam logic [NrRegion-1:0][NB_PERIPHERALS-1:0] ValidRule = {{NrRegion * NB_PERIPHERALS}{1'b1}};

endpackage
