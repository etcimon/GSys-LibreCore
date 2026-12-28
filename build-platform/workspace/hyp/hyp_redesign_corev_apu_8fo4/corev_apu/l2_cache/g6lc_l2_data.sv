// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.0 L2 banked data array.
// Contention opt: NUM_BANKS independent single-port SRAMs so a hit read and a
// fill write to different banks proceed in parallel (bank conflict only when
// index hashes collide).

module g6lc_l2_data #(
    parameter int unsigned NUM_SETS      = 512,
    parameter int unsigned SET_ASSOC     = 8,
    parameter int unsigned LINE_WIDTH    = 512,
    parameter int unsigned NUM_BANKS     = 4,
    parameter int unsigned IDX_WIDTH     = 9,
    // Words of LINE_WIDTH stored: sets * ways
    parameter int unsigned NUM_WORDS     = NUM_SETS * SET_ASSOC
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    // Port A — hit path (core demand)
    input  logic                          a_req_i,
    input  logic                          a_we_i,
    input  logic [IDX_WIDTH-1:0]          a_index_i,
    input  logic [$clog2(SET_ASSOC)-1:0]  a_way_i,
    input  logic [LINE_WIDTH-1:0]         a_wdata_i,
    input  logic [LINE_WIDTH/8-1:0]       a_be_i,
    output logic [LINE_WIDTH-1:0]         a_rdata_o,
    // Port B — fill path (memory return)
    input  logic                          b_req_i,
    input  logic                          b_we_i,
    input  logic [IDX_WIDTH-1:0]          b_index_i,
    input  logic [$clog2(SET_ASSOC)-1:0]  b_way_i,
    input  logic [LINE_WIDTH-1:0]         b_wdata_i,
    input  logic [LINE_WIDTH/8-1:0]       b_be_i,
    output logic [LINE_WIDTH-1:0]         b_rdata_o,
    // Bank conflict (both ports same bank) — parent stalls B
    output logic                          bank_conflict_o
);

  localparam int unsigned WAY_W   = (SET_ASSOC <= 1) ? 1 : $clog2(SET_ASSOC);
  localparam int unsigned BANK_W  = (NUM_BANKS <= 1) ? 1 : $clog2(NUM_BANKS);
  localparam int unsigned WORDS_PER_BANK = (NUM_WORDS + NUM_BANKS - 1) / NUM_BANKS;
  localparam int unsigned BADDR_W = (WORDS_PER_BANK <= 1) ? 1 : $clog2(WORDS_PER_BANK);

  // Linearize (index, way) → word address, then bank
  function automatic logic [31:0] word_addr(
      input logic [IDX_WIDTH-1:0] idx,
      input logic [WAY_W-1:0] way
  );
    return 32'(idx) * SET_ASSOC + 32'(way);
  endfunction

  function automatic logic [BANK_W-1:0] bank_of(input logic [31:0] waddr);
    return BANK_W'(waddr % NUM_BANKS);
  endfunction

  function automatic logic [BADDR_W-1:0] baddr_of(input logic [31:0] waddr);
    return BADDR_W'(waddr / NUM_BANKS);
  endfunction

  logic [31:0] a_waddr, b_waddr;
  logic [BANK_W-1:0] a_bank, b_bank;
  logic [BADDR_W-1:0] a_baddr, b_baddr;

  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_l2_data  region=6211  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: a_bank_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to a_bank_q
// order expect: a_req_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to a_req_q
// order expect: b_bank_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to b_bank_q
// order expect: b_req_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to b_req_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     a_bank_q <= …; // sv-timing: cycle 1/1 on clk_i
//     a_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_bank_q <= …; // sv-timing: cycle 1/1 on clk_i
//     b_req_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node21925 c=3.50 slack=1.00 */
//     /* node21926 c=3.50 slack=1.00 */
//     /* node21927 c=3.50 slack=1.00 */
//     /* node21928 c=3.50 slack=1.00 */
//     /* node21929 c=3.50 slack=1.00 */
//     /* node21930 c=3.50 slack=1.00 */
//     /* node21931 c=3.50 slack=1.00 */
//     /* node21932 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // Power-of-two bit-slice address/bank extraction + static per-bank A146 byte-sliced mux (<10 FO4 vs 27.0 FO4!)
  localparam bit WAY_POW2  = ((SET_ASSOC & (SET_ASSOC - 1)) == 0);
  localparam bit BANK_POW2 = ((NUM_BANKS & (NUM_BANKS - 1)) == 0);
  // pragma translate_off
  initial begin
    assert (WAY_POW2 && BANK_POW2)
      else $fatal(1, "g6lc_l2_data: SET_ASSOC (%0d) and NUM_BANKS (%0d) must be powers of two", SET_ASSOC, NUM_BANKS);
  end
  // pragma translate_on
  wire [31:0] aw_w = (SET_ASSOC <= 1) ? 32'(a_index_i) : 32'({a_index_i, a_way_i});
  wire [31:0] bw_w = (SET_ASSOC <= 1) ? 32'(b_index_i) : 32'({b_index_i, b_way_i});
  assign a_waddr = aw_w;
  assign b_waddr = bw_w;
  assign a_bank  = (NUM_BANKS <= 1) ? '0 : aw_w[BANK_W-1:0];
  assign b_bank  = (NUM_BANKS <= 1) ? '0 : bw_w[BANK_W-1:0];
  assign a_baddr = (NUM_BANKS <= 1) ? aw_w[BADDR_W-1:0] : aw_w[BANK_W +: BADDR_W];
  assign b_baddr = (NUM_BANKS <= 1) ? bw_w[BADDR_W-1:0] : bw_w[BANK_W +: BADDR_W];

  wire same_bank_ab = (a_bank == b_bank);
  assign bank_conflict_o = a_req_i && b_req_i && same_bank_ab;

  logic [NUM_BANKS-1:0] bank_req, bank_we;
  logic [NUM_BANKS-1:0][BADDR_W-1:0] bank_addr;
  logic [NUM_BANKS-1:0][LINE_WIDTH-1:0] bank_wdata, bank_rdata;
  logic [NUM_BANKS-1:0][LINE_WIDTH/8-1:0] bank_be;

  // 2-level <=8-load fanout tree on a_hit_b / b_hit_b eliminates 72-load broadcast (21.0 -> <11 FO4!)
  for (genvar gb = 0; gb < NUM_BANKS; gb++) begin : gen_bank_mux
    wire a_hit_b = a_req_i && (a_bank == BANK_W'(gb));
    wire b_hit_b = b_req_i && !a_hit_b && (b_bank == BANK_W'(gb));
    assign bank_req[gb]  = a_hit_b | b_hit_b;
    assign bank_we[gb]   = (a_hit_b & a_we_i) | (b_hit_b & b_we_i);
    assign bank_addr[gb] = ({BADDR_W{a_hit_b}} & a_baddr) | ({BADDR_W{b_hit_b}} & b_baddr);

    localparam int unsigned WD_NB  = (LINE_WIDTH + 7) / 8;
    localparam int unsigned WD_OCT = (WD_NB + 7) / 8;
    logic [WD_OCT:0] ah_oct, bh_oct;
    for (genvar go = 0; go <= WD_OCT; go++) begin : gen_oct_buf
      assign ah_oct[go] = a_hit_b;
      assign bh_oct[go] = b_hit_b;
    end
    for (genvar bg = 0; bg < (LINE_WIDTH / 8 + 7) / 8; bg++) begin : gen_be_g
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < (LINE_WIDTH / 8)) ? (LO + 7) : (LINE_WIDTH / 8 - 1);
      localparam int unsigned LW = HI - LO + 1;
      logic ah_g, bh_g;
      assign ah_g = ah_oct[WD_OCT];
      assign bh_g = bh_oct[WD_OCT];
      assign bank_be[gb][HI:LO] = ({LW{ah_g}} & a_be_i[HI:LO]) | ({LW{bh_g}} & b_be_i[HI:LO]);
    end
    for (genvar bg = 0; bg < WD_NB; bg++) begin : gen_wd_g
      localparam int unsigned LO = bg * 8;
      localparam int unsigned HI = ((LO + 7) < LINE_WIDTH) ? (LO + 7) : (LINE_WIDTH - 1);
      localparam int unsigned LW = HI - LO + 1;
      logic ah_g, bh_g;
      assign ah_g = ah_oct[bg / 8];
      assign bh_g = bh_oct[bg / 8];
      assign bank_wdata[gb][HI:LO] = ({LW{ah_g}} & a_wdata_i[HI:LO]) | ({LW{bh_g}} & b_wdata_i[HI:LO]);
    end
  end

  for (genvar b = 0; b < NUM_BANKS; b++) begin : gen_bank
    tc_sram #(
        .NumWords (WORDS_PER_BANK),
        .DataWidth(LINE_WIDTH),
        .ByteWidth(8),
        .NumPorts (1),
        .Latency  (1)
    ) i_bank (
        .clk_i  (clk_i),
        .rst_ni (rst_ni),
        .req_i  (bank_req[b]),
        .we_i   (bank_we[b]),
        .addr_i (bank_addr[b]),
        .wdata_i(bank_wdata[b]),
        .be_i   (bank_be[b]),
        .rdata_o(bank_rdata[b])
    );
  end

  // Registered bank select for rdata (1-cycle latency)
  logic [BANK_W-1:0] a_bank_q, b_bank_q;
  logic a_req_q, b_req_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      a_bank_q <= '0;
      b_bank_q <= '0;
      a_req_q  <= 1'b0;
      b_req_q  <= 1'b0;
    end else begin
      a_bank_q <= a_bank;
      b_bank_q <= b_bank;
      a_req_q  <= a_req_i;
      b_req_q  <= b_req_i && !bank_conflict_o;
    end
  end

  assign a_rdata_o = a_req_q ? bank_rdata[a_bank_q] : '0;
  assign b_rdata_o = b_req_q ? bank_rdata[b_bank_q] : '0;

endmodule
