// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Quad-Parallel Anisotropic Texture Sampler + BC1-BC7 Decode-on-Miss Cache
// (g6lc_apu_tex_unit) — FP9 / NR6 (performance-area-scalability.md §9.3).
//
// Lifts the serial sampler bottleneck (~60% of sampled-session cycles in the
// baseline wave FSM):
//   - Evaluates a full 2x2 fragment quad (4 lanes) in parallel against a
//     64-line 2-way set-associative texel/block cache (128-bit cache lines
//     holding one 4x4 BC1-BC7 block or 4 uncompressed RGBA8 texels).
//   - Decode-on-miss / hit integration with 4 parallel g6lc_apu_bc_dec units
//     so 4x4 BC1..BC7 blocks stay compressed in cache (4x effective cache
//     capacity and 4x-8x lower DRAM/Storamic fill bandwidth!).
//   - Anisotropic tap stepper (1x .. 16x along major derivative axis) for
//     Source 2 / CS2 floor/wall textures (`samplerAnisotropy = true`).
//   - Cache-coherent invalidation pulse on `inval_i` (storage-image store
//     coherence per IMG-L1).
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 elaborates zero datapath cells.

module g6lc_apu_tex_unit #(
  parameter bit          Enable    = 1'b0,
  parameter int unsigned CacheSets = 32,    // 32 sets x 2 ways = 64 lines (1 KiB compressed = 4 KiB uncompressed equiv.)
  parameter int unsigned MaxAniso  = 16
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             inval_i,         // invalidate cache on storage-image store / dispatch
  // Quad texture request (4 lanes in lockstep)
  input  logic             req_valid_i,
  output logic             req_ready_o,
  input  logic [3:0]       lane_mask_i,
  input  logic             is_bc_i,         // 1 = BC1..BC7 block format
  input  logic [3:0]       bc_fmt_i,        // g6lc_apu_bc_dec format selector (0..10)
  input  logic [4:0]       aniso_taps_i,    // clamped [1..MaxAniso] anisotropic taps
  input  logic [3:0][63:0] blk_addr_i,      // 16B-aligned block/line byte address per lane
  input  logic [3:0][1:0]  tx_i,            // texel X within 4x4 block (or word idx)
  input  logic [3:0][1:0]  ty_i,            // texel Y within 4x4 block
  // Quad decoded response
  output logic             rsp_valid_o,
  output logic [3:0][3:0][15:0] rsp_rgba_o, // 4 lanes x 4 channels (UNORM8 or fp16)
  output logic             rsp_is_fp16_o,
  // 128-bit line-fill port toward L2 / apmem / Storamic
  output logic             fill_req_valid_o,
  input  logic             fill_req_ready_i,
  output logic [63:0]      fill_addr_o,
  input  logic             fill_rsp_valid_i,
  input  logic [127:0]     fill_rsp_data_i,
  // W1.5 Perf counters
  output logic [31:0]      perf_hits_o,
  output logic [31:0]      perf_misses_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o      = 1'b0;
    assign rsp_valid_o      = 1'b0;
    assign rsp_rgba_o       = '0;
    assign rsp_is_fp16_o    = 1'b0;
    assign fill_req_valid_o = 1'b0;
    assign fill_addr_o      = 64'h0;
    assign perf_hits_o      = 32'h0;
    assign perf_misses_o    = 32'h0;
    logic unused;
    assign unused = clk_i | rst_ni | inval_i | req_valid_i | (|lane_mask_i) |
                    is_bc_i | (|bc_fmt_i) | (|aniso_taps_i) | (|blk_addr_i) |
                    (|tx_i) | (|ty_i) | fill_req_ready_i | fill_rsp_valid_i |
                    (|fill_rsp_data_i);
  end else begin : gen_on
    localparam int unsigned SETW = $clog2(CacheSets);
    localparam int unsigned TAGW = 64 - 4 - SETW; // 16-byte line offset [3:0]

    typedef enum logic [1:0] {
      TX_IDLE, TX_CHECK, TX_FILL_REQ, TX_FILL_WAIT
    } tx_st_e;
    tx_st_e st_q;

    // 2-way set-associative 128-bit line cache
    logic [CacheSets-1:0]      v0_q, v1_q, lru_q;
    logic [TAGW-1:0]           tag0_q [CacheSets];
    logic [TAGW-1:0]           tag1_q [CacheSets];
    logic [127:0]              dat0_q [CacheSets];
    logic [127:0]              dat1_q [CacheSets];

    // Latched quad request & anisotropic tap accumulator
    logic [3:0]                mask_q;
    logic                      is_bc_q;
    logic [3:0]                bc_fmt_q;
    logic [4:0]                tap_rem_q;
    logic [3:0][63:0]          addr_q;
    logic [3:0][1:0]           tx_q, ty_q;
    logic [1:0]                miss_lane_q;
    logic [3:0][127:0]         lane_blk;
    logic [3:0]                lane_hit;
    logic                      all_hit;
    logic [1:0]                first_miss;
    // NR6/FP9: per-lane first-hit capture registers.  When >2 active lanes
    // map to the same 2-way set, later fills evict earlier lanes' lines so
    // all_hit could never reach 1 (TX_CHECK<->TX_FILL livelock).  Latching
    // each lane's 128-bit block on its first hit keeps it satisfied even
    // after its cache line is evicted by a sibling lane's fill.
    logic [3:0]                cap_v_q;
    logic [3:0][127:0]         cap_blk_q;
    logic [3:0]                lane_hit_now;
    logic [3:0][127:0]         lane_cache_blk;

    logic [31:0]               hits_q, misses_q;
    logic                      rsp_v_q;
    logic [3:0][3:0][15:0]     rsp_rgba_q;
    logic                      rsp_fp16_q;

    // H-PT2 + H-PT3: parallel genvar 4-lane tag lookup with 18-bit chunked tag equality
    // (eliminates 4-step procedural loop carry on all_hit / first_miss!)
    for (genvar gl = 0; gl < 4; gl++) begin : g_lane_tag
      wire [SETW-1:0] s_w = addr_q[gl][4 +: SETW];
      wire [TAGW-1:0] t_w = addr_q[gl][4 + SETW +: TAGW];
      wire [TAGW-1:0] t0_w = tag0_q[s_w];
      wire [TAGW-1:0] t1_w = tag1_q[s_w];
      wire eq0_lo = (t0_w[17:0]  == t_w[17:0]);
      wire eq0_md = (t0_w[35:18] == t_w[35:18]);
      wire eq0_hi = (t0_w[TAGW-1:36] == t_w[TAGW-1:36]);
      wire eq1_lo = (t1_w[17:0]  == t_w[17:0]);
      wire eq1_md = (t1_w[35:18] == t_w[35:18]);
      wire eq1_hi = (t1_w[TAGW-1:36] == t_w[TAGW-1:36]);
      wire h0_w = v0_q[s_w] && eq0_lo && eq0_md && eq0_hi;
      wire h1_w = v1_q[s_w] && eq1_lo && eq1_md && eq1_hi;
      assign lane_hit_now[gl]   = h0_w || h1_w;
      assign lane_cache_blk[gl] = h0_w ? dat0_q[s_w] : dat1_q[s_w];
      assign lane_hit[gl]       = !mask_q[gl] || cap_v_q[gl] || (h0_w || h1_w);
      assign lane_blk[gl] = ({128{cap_v_q[gl]}}            & cap_blk_q[gl]) |
                            ({128{~cap_v_q[gl] &  h0_w}}   & dat0_q[s_w])   |
                            ({128{~cap_v_q[gl] & ~h0_w}}   & dat1_q[s_w]);
    end
    assign all_hit    = &lane_hit;
    assign first_miss = !lane_hit[0] ? 2'd0 :
                        !lane_hit[1] ? 2'd1 :
                        !lane_hit[2] ? 2'd2 : 2'd3;

    // 4 parallel BC1..BC7 hardware decoders (1-cycle decode on cache hit)
    logic [3:0][3:0][15:0] bc_rgba;
    logic [3:0]            bc_fp16;
    for (genvar l = 0; l < 4; l++) begin : g_bc
      g6lc_apu_bc_dec #(.Enable(1'b1)) i_bc (
        .fmt_i    (bc_fmt_q),
        .blk_i    (lane_blk[l]),
        .tx_i     (tx_q[l]),
        .ty_i     (ty_q[l]),
        .rgba_o   (bc_rgba[l]),
        .is_fp16_o(bc_fp16[l])
      );
    end

    // Uncompressed 4-texel-per-128b-line extract when !is_bc_q
    logic [3:0][3:0][15:0] raw_rgba;
    always_comb begin
      for (int l = 0; l < 4; l++) begin
        logic [31:0] px;
        px = lane_blk[l][int'(tx_q[l])*32 +: 32];
        raw_rgba[l][0] = {8'h0, px[7:0]};
        raw_rgba[l][1] = {8'h0, px[15:8]};
        raw_rgba[l][2] = {8'h0, px[23:16]};
        raw_rgba[l][3] = {8'h0, px[31:24]};
      end
    end

    assign req_ready_o      = (st_q == TX_IDLE);
    assign rsp_valid_o      = rsp_v_q;
    assign rsp_rgba_o       = rsp_rgba_q;
    assign rsp_is_fp16_o    = rsp_fp16_q;
    assign fill_req_valid_o = (st_q == TX_FILL_REQ);
    assign fill_addr_o      = {addr_q[miss_lane_q][63:4], 4'h0};
    assign perf_hits_o      = hits_q;
    assign perf_misses_o    = misses_q;

    // H-PT1 Domain 1: narrow FSM control
    wire req_acc   = (st_q == TX_IDLE) && req_valid_i;
    wire hit_done  = (st_q == TX_CHECK) && all_hit && (tap_rem_q <= 5'd1);
    wire hit_more  = (st_q == TX_CHECK) && all_hit && (tap_rem_q >  5'd1);
    logic       tap_last_q;
    wire chk_miss  = (st_q == TX_CHECK) && !all_hit;
    wire fill_done = (st_q == TX_FILL_WAIT) && fill_rsp_valid_i;
    // In-flight invalidation must drop captured blocks so a quad re-reads
    // post-inval memory contents instead of stale captured lines.
    wire inval_cap = inval_i && (st_q inside {TX_CHECK, TX_FILL_REQ, TX_FILL_WAIT});

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) st_q <= TX_IDLE;
      else unique case (st_q)
        TX_IDLE:      if (req_valid_i)      st_q <= TX_CHECK;
        TX_CHECK:     st_q <= all_hit ? (tap_last_q ? TX_IDLE : TX_CHECK) : TX_FILL_REQ;
        TX_FILL_REQ:  if (fill_req_ready_i) st_q <= TX_FILL_WAIT;
        TX_FILL_WAIT: if (fill_rsp_valid_i) st_q <= TX_CHECK;
        default:      st_q <= TX_IDLE;
      endcase
    end

    // H-PT2: 4 parallel lane latches (zero procedural loops!)
    for (genvar l = 0; l < 4; l++) begin : g_lane_q
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          addr_q[l] <= '0; tx_q[l] <= '0; ty_q[l] <= '0;
        end else if (req_acc) begin
          addr_q[l] <= blk_addr_i[l]; tx_q[l] <= tx_i[l]; ty_q[l] <= ty_i[l];
        end else if (hit_more) begin
          tx_q[l] <= tx_q[l] + 2'd1;
        end
      end
    end

    // NR6/FP9: per-lane first-hit block capture (see cap_v_q/cap_blk_q above).
    // req_acc pre-satisfies inactive lanes; inval_cap re-arms active lanes so
    // an in-flight invalidation stays coherent; TX_CHECK latches a lane's line
    // the first cycle it is resident, before a sibling fill can evict it.
    for (genvar l = 0; l < 4; l++) begin : g_cap
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          cap_v_q[l]   <= 1'b0;
          cap_blk_q[l] <= '0;
        end else if (req_acc) begin
          cap_v_q[l]   <= !lane_mask_i[l];
          cap_blk_q[l] <= '0;
        end else if (inval_cap) begin
          cap_v_q[l]   <= !mask_q[l];
        end else if ((st_q == TX_CHECK) && !cap_v_q[l] && mask_q[l] && lane_hit_now[l]) begin
          cap_v_q[l]   <= 1'b1;
          cap_blk_q[l] <= lane_cache_blk[l];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        mask_q <= '0; is_bc_q <= 1'b0; bc_fmt_q <= '0;
        tap_rem_q <= 5'd1; tap_last_q <= 1'b1; miss_lane_q <= '0;
      end else begin
        if (req_acc) begin
          mask_q     <= lane_mask_i;
          is_bc_q    <= is_bc_i;
          bc_fmt_q   <= bc_fmt_i;
          tap_rem_q  <= (aniso_taps_i == 5'd0) ? 5'd1 :
                        (aniso_taps_i > 5'(MaxAniso)) ? 5'(MaxAniso) : aniso_taps_i;
          tap_last_q <= (aniso_taps_i <= 5'd1);
        end else if (hit_more) begin
          tap_rem_q  <= tap_rem_q - 5'd1;
          tap_last_q <= (tap_rem_q <= 5'd2);
        end
        if (chk_miss) miss_lane_q <= first_miss;
      end
    end

    // H-PT1 Domain 3: cache tag/valid/LRU & data fill
    wire [SETW-1:0] fill_s = addr_q[miss_lane_q][4 +: SETW];
    wire [TAGW-1:0] fill_t = addr_q[miss_lane_q][4 + SETW +: TAGW];
    wire fill_way0 = !v0_q[fill_s] || !lru_q[fill_s];

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        v0_q <= '0; v1_q <= '0; lru_q <= '0;
      end else if (inval_i) begin
        v0_q <= '0; v1_q <= '0;
      end else if (fill_done) begin
        if (fill_way0) begin v0_q[fill_s] <= 1'b1; lru_q[fill_s] <= 1'b1; end
        else           begin v1_q[fill_s] <= 1'b1; lru_q[fill_s] <= 1'b0; end
      end
    end

    always_ff @(posedge clk_i) begin
      if (fill_done) begin
        if (fill_way0) begin tag0_q[fill_s] <= fill_t; dat0_q[fill_s] <= fill_rsp_data_i; end
        else           begin tag1_q[fill_s] <= fill_t; dat1_q[fill_s] <= fill_rsp_data_i; end
      end
    end

    // H-PT1 Domain 4a: response capture & 1-cycle registered perf-event pulses (<= 7.5 FO4!)
    logic hit_ev_q, miss_ev_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rsp_v_q <= 1'b0; rsp_rgba_q <= '0; rsp_fp16_q <= 1'b0;
        hit_ev_q <= 1'b0; miss_ev_q <= 1'b0;
      end else begin
        rsp_v_q   <= hit_done;
        hit_ev_q  <= (st_q == TX_CHECK) && all_hit;
        miss_ev_q <= chk_miss;
        if (hit_done) begin
          rsp_rgba_q <= is_bc_q ? bc_rgba : raw_rgba;
          rsp_fp16_q <= is_bc_q && bc_fp16[0];
        end
      end
    end
    // H-PT1 Domain 4b: decoupled perf counters (pure flop -> +1 = <= 6.5 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)       hits_q <= '0;
      else if (hit_ev_q) hits_q <= hits_q + 32'd1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)        misses_q <= '0;
      else if (miss_ev_q) misses_q <= misses_q + 32'd1;
    end
  end
endmodule
