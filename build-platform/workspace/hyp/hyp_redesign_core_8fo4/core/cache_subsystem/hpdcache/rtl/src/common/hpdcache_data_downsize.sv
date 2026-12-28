// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
/*
 *  Copyright 2023 CEA*
 *  *Commissariat a l'Energie Atomique et aux Energies Alternatives (CEA)
 *
 *  SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
 *
 *  Licensed under the Solderpad Hardware License v 2.1 (the “License”); you
 *  may not use this file except in compliance with the License, or, at your
 *  option, the Apache License version 2.0. You may obtain a copy of the
 *  License at
 *
 *  https://solderpad.org/licenses/SHL-2.1/
 *
 *  Unless required by applicable law or agreed to in writing, any work
 *  distributed under the License is distributed on an “AS IS” BASIS, WITHOUT
 *  WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 *  License for the specific language governing permissions and limitations
 *  under the License.
 */
/*
 *  Authors       : Cesar Fuguet
 *  Creation Date : November 22, 2022
 *  Description   : Refill data downsize
 *  History       :
 */
// Modified by: Etienne Cimon - split pointer/occupancy/word cones and pre-select per-slot rdata (<20 FO4).
module hpdcache_data_downsize
//  {{{
import hpdcache_pkg::*;
//  Parameters
//  {{{
#(
    parameter int WR_WIDTH = 0,
    parameter int RD_WIDTH = 0,
    parameter int DEPTH    = 0,

    localparam type wdata_t = logic [WR_WIDTH-1:0],
    localparam type rdata_t = logic [RD_WIDTH-1:0]
)
//  }}}
//  Ports
//  {{{
(
    input  logic   clk_i,
    input  logic   rst_ni,

    input  logic   w_i,
    output logic   wok_o,
    input  wdata_t wdata_i,

    input  logic   r_i,
    output logic   rok_o,
    output rdata_t rdata_o,
    output logic   rlast_o
);
//  }}}
//  Architecture
//  {{{
    //  Local definitions
    //  {{{
    localparam int RD_WORDS = WR_WIDTH/RD_WIDTH;
    localparam int PTR_WIDTH = $clog2(DEPTH);
    localparam int WORDCNT_WIDTH = $clog2(RD_WORDS);
    typedef logic [PTR_WIDTH-1:0]  bufptr_t;
    typedef logic [WORDCNT_WIDTH-1:0]  wordptr_t;
    typedef logic [PTR_WIDTH:0]  occupancy_t;
    //  }}}

    //  Internal registers and signals
    //  {{{
    rdata_t [DEPTH-1:0][RD_WORDS-1:0] buf_q;
    bufptr_t wrptr_q, wrptr_d;
    bufptr_t rdptr_q, rdptr_d;
    occupancy_t used_q, used_d;
    wordptr_t [DEPTH-1:0] words_q, words_d;
    logic words_set;
    logic  full, empty;
    //  }}}

    //  Control-Path
    //  {{{
    assign full  = (used_q == occupancy_t'(DEPTH));
    assign empty = (used_q == '0);
    assign wok_o = ~full;
    assign rok_o = ~empty;

    wire wr_fire   = w_i & wok_o;
    wire rd_fire   = r_i & rok_o;
    wire rd_wzero  = (words_q[rdptr_q] == '0);
    wire used_inc  = wr_fire;
    wire used_dec  = rd_fire & rd_wzero;
    wire words_dec = rd_fire & ~rd_wzero;
    assign words_set = wr_fire;

    assign wrptr_d = wr_fire  ? ((wrptr_q == bufptr_t'(DEPTH - 1)) ? '0 : (wrptr_q + 1'b1)) : wrptr_q;
    assign rdptr_d = used_dec ? ((rdptr_q == bufptr_t'(DEPTH - 1)) ? '0 : (rdptr_q + 1'b1)) : rdptr_q;
    assign used_d  = (used_inc & ~used_dec) ? (used_q + 1'b1) :
                     (~used_inc & used_dec) ? (used_q - 1'b1) : used_q;

    for (genvar gen_d = 0; gen_d < DEPTH; gen_d++) begin : gen_words_d
        wire hit_dec = words_dec & (rdptr_q == bufptr_t'(gen_d));
        wire hit_set = words_set & (wrptr_q == bufptr_t'(gen_d));
        assign words_d[gen_d] = hit_dec ? (words_q[gen_d] - 1'b1) :
                                (hit_set ? wordptr_t'(RD_WORDS - 1) : words_q[gen_d]);
    end

    assign rlast_o = rok_o & rd_wzero;

    always_ff @(posedge clk_i or negedge rst_ni)
    begin : ctrl_ff
        if (!rst_ni) begin
            rdptr_q <= 0;
            wrptr_q <= 0;
            used_q <= 0;
            words_q <= 0;
        end else begin
            rdptr_q <= rdptr_d;
            wrptr_q <= wrptr_d;
            used_q <= used_d;
            words_q <= words_d;
        end
    end
    //  }}}

    //  Data-Path
    //  {{{
    always_ff @(posedge clk_i or negedge rst_ni)
    begin : buf_ff
        if (!rst_ni) begin
            buf_q <= '0;
        end else begin
            if (words_set) begin
                buf_q[wrptr_q] <= wdata_i;
            end
        end
    end

    rdata_t [DEPTH-1:0] slot_rdata;
    for (genvar gen_r = 0; gen_r < DEPTH; gen_r++) begin : gen_slot_rdata
        wire wordptr_t rd_widx = wordptr_t'(RD_WORDS - 1) - words_q[gen_r];
        assign slot_rdata[gen_r] = buf_q[gen_r][rd_widx];
    end
    assign rdata_o = slot_rdata[rdptr_q];
    //  }}}

    //  Assertions
    //  {{{
`ifndef HPDCACHE_ASSERT_OFF
    if (DEPTH <= 0) begin : gen_depth_assertion
        $fatal(1, "DEPTH must be greater than 0");
    end
    if (WR_WIDTH <= 0) begin : gen_wr_width_assertion
        $fatal(1, "WR_WIDTH must be greater than 0");
    end
    if (RD_WIDTH <= 0) begin : gen_rd_width_assertion
        $fatal(1, "RD_WIDTH must be greater than 0");
    end
    if (RD_WIDTH >= WR_WIDTH) begin : gen_rd_wr_ratio_assertion
        $fatal(1, "RD_WIDTH must be less to WR_WIDTH");
    end
    if ((WR_WIDTH % RD_WIDTH) != 0) begin : gen_wr_multiple_of_rd_assertion
        $fatal(1, "WR_WIDTH must be a multiple of RD_WIDTH");
    end
`endif
    //  }}}
//  }}}
endmodule
//  }}}
