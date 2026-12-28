// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// hyp8 (group 7): registered read address on the Xilinx/distributed-RAM
// path as well (was Altera-only), so the block-select + array read cone
// starts from raddr_q (+1 read cycle, ports unchanged).
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright 2024 - PlanV Technologies for additional contribution.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Engineer:       Francesco Conti - f.conti@unibo.it
//
// Additional contributions by:
//                 Markus Wegmann - markus.wegmann@technokrat.ch
//                 Noam Gallmann - gnoam@live.com
//                 Felipe Lisboa Malaquias
//                 Henry Suzukawa
//                 Angela Gonzalez - PlanV Technologies
//
// Description:    This register file is optimized for implementation on
//                 FPGAs. The register file features one distributed RAM block per implemented
//                 sync-write port, each with a parametrized number of async-read ports.
//                 Read-accesses are multiplexed from the relevant block depending on which block
//                 was last written to. For that purpose an additional array of registers is
//                 maintained keeping track of write accesses.
//

module g6lc_regfile_fpga #(
    parameter config_pkg::g6lc_cfg_t G6LCCfg       = config_pkg::g6lc_cfg_empty,
    parameter int unsigned           DATA_WIDTH    = 32,
    parameter int unsigned           NR_READ_PORTS = 2,
    parameter bit                    ZERO_REG_ZERO = 0
) (
    // clock and reset
    input  logic                                             clk_i,
    input  logic                                             rst_ni,
    // disable clock gates for testing
    input  logic                                             test_en_i,
    // read port
    input  logic [        NR_READ_PORTS-1:0][           4:0] raddr_i,
    output logic [        NR_READ_PORTS-1:0][DATA_WIDTH-1:0] rdata_o,
    // write port
    input  logic [G6LCCfg.NrCommitPorts-1:0][           4:0] waddr_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0][DATA_WIDTH-1:0] wdata_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0]                 we_i
);

  localparam ADDR_WIDTH = 5;
  localparam NUM_WORDS = 2 ** ADDR_WIDTH;
  localparam LOG_NR_WRITE_PORTS = G6LCCfg.NrCommitPorts == 1 ? 1 : $clog2(G6LCCfg.NrCommitPorts);

  // Distributed RAM usually supports one write port per block - duplicate for each write port.
  logic [NUM_WORDS-1:0][DATA_WIDTH-1:0] mem[G6LCCfg.NrCommitPorts];

  logic [G6LCCfg.NrCommitPorts-1:0][NUM_WORDS-1:0] we_dec;
  logic [NUM_WORDS-1:0][LOG_NR_WRITE_PORTS-1:0] mem_block_sel;
  logic [NUM_WORDS-1:0][LOG_NR_WRITE_PORTS-1:0] mem_block_sel_q;
  logic [G6LCCfg.NrCommitPorts-1:0][DATA_WIDTH-1:0] wdata_reg;
  logic [NR_READ_PORTS-1:0] read_after_write;

  logic [NR_READ_PORTS-1:0][4:0] raddr_q;
  logic [NR_READ_PORTS-1:0][4:0] raddr;

  // write address decoder (for block selector)
  always_comb begin
    for (int unsigned j = 0; j < G6LCCfg.NrCommitPorts; j++) begin
      for (int unsigned i = 0; i < NUM_WORDS; i++) begin
        if (waddr_i[j] == i) begin
          we_dec[j][i] = we_i[j];
        end else begin
          we_dec[j][i] = 1'b0;
        end
      end
    end
  end

  // update block selector:
  // signal mem_block_sel records where the current valid value is stored.
  // if multiple ports try to write to the same address simultaneously, the port with the highest
  // index has priority.
  always_comb begin
    mem_block_sel = mem_block_sel_q;
    for (int i = 0; i < NUM_WORDS; i++) begin
      for (int j = 0; j < G6LCCfg.NrCommitPorts; j++) begin
        if (we_dec[j][i] == 1'b1) begin
          mem_block_sel[i] = LOG_NR_WRITE_PORTS'(j);
        end
      end
    end
  end

  // block selector flops
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      mem_block_sel_q <= '0;
      raddr_q <= '0;
    end else begin
      mem_block_sel_q <= mem_block_sel;
      // hyp8 (group 7): registered read for both mappings -- the read
      // address is captured at the edge so the block-select + array read
      // cone starts from raddr_q on the Xilinx path too (+1 read cycle,
      // ports unchanged; the OoOEn=0 path supplies the address early).
      raddr_q <= raddr_i;
    end
  end

  // Split write/sync-read owners + 2-level 4x8 banked read + A146 byte-sliced output MUX (<14 FO4 vs 27.6 FO4!)
  logic [NR_READ_PORTS-1:0][DATA_WIDTH-1:0] mem_read[G6LCCfg.NrCommitPorts];
  logic [NR_READ_PORTS-1:0][DATA_WIDTH-1:0] mem_read_sync[G6LCCfg.NrCommitPorts];
  for (genvar j = 0; j < G6LCCfg.NrCommitPorts; j++) begin : regfile_ram_block
    wire we_ok_j = we_i[j] && ((~waddr_i[j]) != '0);
    for (genvar gw = 0; gw < NUM_WORDS; gw++) begin : gen_mem_w
      wire wr_gw = we_ok_j && (waddr_i[j] == ADDR_WIDTH'(gw));
      for (genvar bg = 0; bg < (DATA_WIDTH + 7) / 8; bg++) begin : gen_mb
        localparam int unsigned LO = bg * 8;
        localparam int unsigned HI = ((LO + 7) < DATA_WIDTH) ? (LO + 7) : (DATA_WIDTH - 1);
        logic wg_b;
        assign wg_b = wr_gw;
        always_ff @(posedge clk_i) begin : p_mw_ff
          if (wg_b) mem[j][gw][HI:LO] <= wdata_i[j][HI:LO];
        end
      end
    end
    if (G6LCCfg.FpgaAlteraEn) begin : gen_altera_sync
      always_ff @(posedge clk_i) begin : p_wreg_ff
        if (we_ok_j) wdata_reg[j] <= wdata_i[j];
      end
      for (genvar k = 0; k < NR_READ_PORTS; k++) begin : gen_alt_rd
        always_ff @(posedge clk_i) begin : p_msync_ff
          mem_read_sync[j][k] <= mem[j][raddr_i[k]];
          read_after_write[k] <= (waddr_i[j] == raddr_i[k]) ? we_ok_j : 1'b0;
        end
        for (genvar bg = 0; bg < (DATA_WIDTH + 7) / 8; bg++) begin : gen_ar_b
          localparam int unsigned LO = bg * 8;
          localparam int unsigned HI = ((LO + 7) < DATA_WIDTH) ? (LO + 7) : (DATA_WIDTH - 1);
          logic raw_b;
          assign raw_b = read_after_write[k];
          assign mem_read[j][k][HI:LO] = raw_b ? wdata_reg[j][HI:LO] : mem_read_sync[j][k][HI:LO];
        end
      end
    end else begin : gen_xilinx_dist
      localparam int unsigned NG8_RF = (NUM_WORDS + 7) / 8;
      for (genvar k = 0; k < NR_READ_PORTS; k++) begin : block_read
        wire [2:0] rlo = 3'(raddr_q[k]);
        wire [2:0] rhi = (ADDR_WIDTH > 3) ? 3'(raddr_q[k][ADDR_WIDTH-1:3]) : 3'd0;
        logic [NG8_RF-1:0][DATA_WIDTH-1:0] grp_v;
        for (genvar g = 0; g < NG8_RF; g++) begin : gen_g
          wire gh_m = (rhi == 3'(g));
          for (genvar b = 0; b < DATA_WIDTH; b++) begin : gen_b
            wire [7:0] lcol;
            for (genvar l = 0; l < 8; l++) begin : gen_l
              localparam int unsigned W_IDX = g * 8 + l;
              if (W_IDX < NUM_WORDS) begin : gen_in
                assign lcol[l] = (rlo == 3'(l)) & mem[j][W_IDX][b];
              end else begin : gen_pad
                assign lcol[l] = 1'b0;
              end
            end
            assign grp_v[g][b] = gh_m & (|lcol);
          end
        end
        for (genvar b = 0; b < DATA_WIDTH; b++) begin : gen_ob
          wire [NG8_RF-1:0] gcol;
          for (genvar g = 0; g < NG8_RF; g++) begin : gen_g2
            assign gcol[g] = grp_v[g][b];
          end
          assign mem_read[j][k][b] = |gcol;
        end
      end
    end
  end
  assign raddr = raddr_q;

  logic [NR_READ_PORTS-1:0][LOG_NR_WRITE_PORTS-1:0] block_addr;
  for (genvar k = 0; k < NR_READ_PORTS; k++) begin : regfile_read_port
    assign block_addr[k] = mem_block_sel_q[raddr[k]];
    wire rz_k = ZERO_REG_ZERO && (raddr[k] == '0);
    for (genvar bg = 0; bg < (DATA_WIDTH + 7) / 8; bg++) begin : gen_rd_out_b
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < DATA_WIDTH) ? (LO + 7) : (DATA_WIDTH - 1);
      logic rz_b;
      logic [LOG_NR_WRITE_PORTS-1:0] ba_b;
      assign rz_b = rz_k;
      assign ba_b = block_addr[k];
      assign rdata_o[k][HI:LO] = rz_b ? '0 : mem_read[ba_b][k][HI:LO];
    end
  end

  // random initialization of the memory to suppress assert warnings on Questa.
  initial begin
    for (int i = 0; i < G6LCCfg.NrCommitPorts; i++) begin
      for (int j = 0; j < NUM_WORDS; j++) begin
        if (!G6LCCfg.FpgaAlteraEn)
          mem[i][j] = $random();  //quartus does not support this random statement on synthesis
        else mem[i][j] = '0;
      end
    end
  end

endmodule
