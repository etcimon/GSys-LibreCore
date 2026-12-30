// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
/* Copyright 2018 ETH Zurich and University of Bologna.
 * Copyright and related rights are licensed under the Solderpad Hardware
 * License, Version 0.51 (the "License"); you may not use this file except in
 * compliance with the License.  You may obtain a copy of the License at
 * http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
 * or agreed to in writing, software, hardware and materials distributed under
 * this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied. See the License for the
 * specific language governing permissions and limitations under the License.
 *
 * File: $filename.v
 *
 * Description: Auto-generated bootrom
 */

// Auto-generated code
module debug_rom (
  input  logic         clk_i,
  input  logic         req_i,
  input  logic [63:0]  addr_i,
  output logic [63:0]  rdata_o
);

  localparam int unsigned RomSize = 19;

  logic [RomSize-1:0][63:0] mem;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=debug_rom  region=7621  makespan=2.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: addr_q  ready_cycle=1  ready_fo4=2.500  OpenSTA: report_timing -from clk_i -to addr_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i) begin
//     addr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node26742 c=2.50 slack=0.00 */
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign mem = {
    64'h00000000_7b200073,
    64'h7b202473_7b302573,
    64'h10852423_f1402473,
    64'ha85ff06f_7b202473,
    64'h7b302573_10052223,
    64'h00100073_7b202473,
    64'h7b302573_10052623,
    64'h00c51513_00c55513,
    64'h00000517_fd5ff06f,
    64'hfa041ce3_00247413,
    64'h40044403_00a40433,
    64'hf1402473_02041c63,
    64'h00147413_40044403,
    64'h00a40433_10852023,
    64'hf1402473_00c51513,
    64'h00c55513_00000517,
    64'h7b351073_7b241073,
    64'h0ff0000f_04c0006f,
    64'h07c0006f_00c0006f
  };

  logic [$clog2(RomSize)-1:0] addr_q;

  always_ff @(posedge clk_i) begin
    if (req_i) begin
      addr_q <= addr_i[$clog2(RomSize)-1+3:3];
    end
  end

  // Banked 32-entry constant LUT (entries 0..18 match packed [18:0] mem[addr_q];
  // entries 19..31 return 64'h0, eliminating the < 19 comparator + dynamic mux).
  logic [63:0] bank0, bank1, bank2;
  always_comb begin
    unique case (addr_q[2:0])
      3'd0: bank0 = 64'h07c0006f_00c0006f;
      3'd1: bank0 = 64'h0ff0000f_04c0006f;
      3'd2: bank0 = 64'h7b351073_7b241073;
      3'd3: bank0 = 64'h00c55513_00000517;
      3'd4: bank0 = 64'hf1402473_00c51513;
      3'd5: bank0 = 64'h00a40433_10852023;
      3'd6: bank0 = 64'h00147413_40044403;
      default: bank0 = 64'hf1402473_02041c63;
    endcase
  end
  always_comb begin
    unique case (addr_q[2:0])
      3'd0: bank1 = 64'h40044403_00a40433;
      3'd1: bank1 = 64'hfa041ce3_00247413;
      3'd2: bank1 = 64'h00000517_fd5ff06f;
      3'd3: bank1 = 64'h00c51513_00c55513;
      3'd4: bank1 = 64'h7b302573_10052623;
      3'd5: bank1 = 64'h00100073_7b202473;
      3'd6: bank1 = 64'h7b302573_10052223;
      default: bank1 = 64'ha85ff06f_7b202473;
    endcase
  end
  always_comb begin
    unique case (addr_q[2:0])
      3'd0: bank2 = 64'h10852423_f1402473;
      3'd1: bank2 = 64'h7b202473_7b302573;
      3'd2: bank2 = 64'h00000000_7b200073;
      default: bank2 = 64'h0;
    endcase
  end
  for (genvar gb = 0; gb < 8; gb++) begin : gen_rom_out
    always_comb begin
      unique case (addr_q[4:3])
        2'd0:    rdata_o[8*gb +: 8] = bank0[8*gb +: 8];
        2'd1:    rdata_o[8*gb +: 8] = bank1[8*gb +: 8];
        2'd2:    rdata_o[8*gb +: 8] = bank2[8*gb +: 8];
        default: rdata_o[8*gb +: 8] = 8'h0;
      endcase
    end
  end

endmodule
