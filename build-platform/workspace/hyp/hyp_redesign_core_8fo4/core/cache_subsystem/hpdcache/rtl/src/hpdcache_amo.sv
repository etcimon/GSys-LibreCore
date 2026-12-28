// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
/*
 *  Copyright 2023 CEA*
 *  *Commissariat a l'Energie Atomique et aux Energies Alternatives (CEA)
 *  Copyright 2025 Inria, Universite Grenoble-Alpes, TIMA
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
 *  Creation Date : May, 2021
 *  Description   : HPDcache AMO computing unit
 *  Modified by   : Etienne Cimon
 *  History       :
 */
module hpdcache_amo
import hpdcache_pkg::*;
//  Ports
//  {{{
(
    input  logic [63:0]           ld_data_i,
    input  logic [63:0]           st_data_i,
    input  hpdcache_uc_op_t       op_i,
    output logic [63:0]           result_o
);
//  }}}

    logic signed [63:0] ld_data;
    logic signed [63:0] st_data;
    logic signed [63:0] sum;
    logic               ugt, sgt;

    logic [31:0] cas_cmp_w, cas_swap_w;
    logic [63:0] cas_result;

    assign ld_data = ld_data_i,
           st_data = st_data_i;

    assign ugt = (ld_data_i > st_data_i),
           sgt = (ld_data   > st_data),
           sum =  ld_data   + st_data;

    // Zacas AMOCAS.W pack from g6lc_hpdcache_if_adapter / hpdcache_uncached:
    //   st_data = {cmp[31:0], swap[31:0]}
    // Word path prepares ld into [31:0] (see prepare_amo_data_operand); BE
    // selects the addressed half on store. Dword CAS uses adapter CASD FSM
    // (expected in operand_c) — not this unit's pure-swap heuristic.
    // This compare is a second copy of `assign cas_match` in
    // hpdcache_uncached; both must agree. This one only produces result_o.
    assign cas_cmp_w  = st_data_i[63:32];
    assign cas_swap_w = st_data_i[31:0];
    wire cas_w_eq = (ld_data_i[15:0]  == cas_cmp_w[15:0]) &
                    (ld_data_i[31:16] == cas_cmp_w[31:16]);
    assign cas_result = cas_w_eq ? {cas_swap_w, cas_swap_w} : ld_data_i;

    wire [63:0] res_minmax = op_i.is_amo_max  ? (sgt ? ld_data_i : st_data_i) :
                             op_i.is_amo_maxu ? (ugt ? ld_data_i : st_data_i) :
                             op_i.is_amo_min  ? (sgt ? st_data_i : ld_data_i) :
                                                (ugt ? st_data_i : ld_data_i);
    wire [63:0] res_bit    = op_i.is_amo_and  ? (ld_data_i & st_data_i) :
                             op_i.is_amo_or   ? (ld_data_i | st_data_i) :
                                                (ld_data_i ^ st_data_i);
    wire [63:0] res_mov    = op_i.is_amo_lr   ? ld_data_i :
                             (op_i.is_amo_sc | op_i.is_amo_swap) ? st_data_i : sum;
    wire sel_mov    = op_i.is_amo_lr | op_i.is_amo_sc | op_i.is_amo_swap | op_i.is_amo_add;
    wire sel_bit    = op_i.is_amo_and | op_i.is_amo_or | op_i.is_amo_xor;
    wire sel_minmax = op_i.is_amo_max | op_i.is_amo_maxu | op_i.is_amo_min | op_i.is_amo_minu;

    assign result_o = sel_mov    ? res_mov :
                      sel_bit    ? res_bit :
                      sel_minmax ? res_minmax :
                      op_i.is_amo_cas ? cas_result : '0;
endmodule
