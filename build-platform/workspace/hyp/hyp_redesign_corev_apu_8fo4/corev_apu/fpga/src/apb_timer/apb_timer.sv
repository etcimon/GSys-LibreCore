// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2015 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the “License”); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

`define REGS_MAX_ADR             2'd2

module apb_timer
#(
    parameter APB_ADDR_WIDTH = 12,  //APB slaves are 4KB by default
    parameter TIMER_CNT = 2 // how many timers should be instantiated
)
(
    input  logic                      HCLK,
    input  logic                      HRESETn,
    input  logic [APB_ADDR_WIDTH-1:0] PADDR,
    input  logic               [31:0] PWDATA,
    input  logic                      PWRITE,
    input  logic                      PSEL,
    input  logic                      PENABLE,
    output logic               [31:0] PRDATA,
    output logic                      PREADY,
    output logic                      PSLVERR,

    output logic [(TIMER_CNT * 2) - 1:0] irq_o // overflow and cmp interrupt
);

    logic [TIMER_CNT-1:0] psel_int, pready, pslverr;
    logic [$clog2(TIMER_CNT) - 1:0] slave_address_int;
    logic [TIMER_CNT-1:0] [31:0] prdata;

    assign slave_address_int = PADDR[$clog2(TIMER_CNT)+ `REGS_MAX_ADR + 1:`REGS_MAX_ADR + 2];

    logic [TIMER_CNT-1:0] addr_oh;
    for (genvar gk = 0; gk < TIMER_CNT; gk++) begin : gen_psel
        assign addr_oh[gk]  = (slave_address_int == $clog2(TIMER_CNT)'(gk));
        assign psel_int[gk] = PSEL & addr_oh[gk];
    end

    // Parallel one-hot gather ahead of PSEL gating (PushSelect A122 / H-PT2).
    wire psel_any = PSEL & (|addr_oh);
    logic [31:0] prdata_sel, prdata_mux;
    logic        pready_sel, pslverr_sel, pready_mux, pslverr_mux;
    for (genvar gb = 0; gb < 32; gb++) begin : gen_prd
        logic [TIMER_CNT-1:0] term;
        for (genvar gk = 0; gk < TIMER_CNT; gk++) begin : gen_k
            assign term[gk] = addr_oh[gk] & prdata[gk][gb];
        end
        assign prdata_sel[gb] = |term;
        assign prdata_mux[gb] = psel_any & prdata_sel[gb];
    end
    assign pready_sel  = |(addr_oh & pready);
    assign pslverr_sel = |(addr_oh & pslverr);
    assign pready_mux  = psel_any ? pready_sel  : 1'b1;
    assign pslverr_mux = psel_any ? pslverr_sel : 1'b0;

    // hyp8: registered response + one APB wait state — splits the
    // paddr->prdata mux cone at the port boundary. Timer registers are
    // idempotent, so re-presenting the write for the second access cycle
    // is side-effect free.
    logic wait_q;
    wire apb_acc = PSEL & PENABLE;
    always_ff @(posedge HCLK or negedge HRESETn) begin
        if (~HRESETn) wait_q <= 1'b0;
        else          wait_q <= apb_acc;
    end
    always_ff @(posedge HCLK or negedge HRESETn) begin
        if (~HRESETn) PSLVERR <= 1'b0;
        else if (apb_acc) PSLVERR <= pslverr_mux;
    end
    for (genvar gb = 0; gb < 4; gb++) begin : gen_prdata_ff
        logic en_b;
        assign en_b = apb_acc;
        always_ff @(posedge HCLK or negedge HRESETn) begin
            if (~HRESETn)   PRDATA[8*gb +: 8] <= '0;
            else if (en_b)  PRDATA[8*gb +: 8] <= prdata_mux[8*gb +: 8];
        end
    end

    // the transfer completes on the second access cycle
    assign PREADY = wait_q & pready_mux;


    genvar k;

    generate
    for(k = 0; k < TIMER_CNT; k++)
    begin : TIMER_GEN
      timer #(
          .APB_ADDR_WIDTH ( APB_ADDR_WIDTH )
      ) timer_i (
          .HCLK       ( HCLK          ),
          .HRESETn    ( HRESETn       ),

          .PADDR      ( PADDR        ),
          .PWDATA     ( PWDATA       ),
          .PWRITE     ( PWRITE       ),
          .PSEL       ( psel_int[k]  ),
          .PENABLE    ( PENABLE      ),
          .PRDATA     ( prdata[k]    ),
          .PREADY     ( pready[k]    ),
          .PSLVERR    ( pslverr[k]   ),

          .irq_o      ( irq_o[2*k+1 : 2*k] )
      );
    end
endgenerate
endmodule
