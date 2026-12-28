// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Wave-28 / Cut-2: one g6lc_apu_tex_unit shared by a group of Clients
// shader cores through a transaction-locked round-robin arbiter.  Each
// core presents the g6lc_apu_shwave/shcore tu_* client bundle; the
// arbiter locks the unit to a single core on the req_valid&&req_ready
// accept, holds that ownership through any 128-bit line fill (the fill
// service is routed to the owning core's own memory port), scatters the
// quad response back to the owner only, and ORs every client's cache
// invalidate into inval_i so a storage-image store or dispatch on ANY
// core coheres the shared cache.
//
// Used by g6lc_apu_shcluster when TexUnitEn && EffTexUnits < ShaderCores
// (ApuVenusPerf 4c/2tu, Ultra 8c/4tu, Max 16c/8tu): every shader core
// gets the 4-tap hardware BC1..BC7 + 64-line cache path while the cluster
// keeps only EffTexUnits units (~132k cells each saved per shared unit).
//
// Lock discipline: own_v_q/own_c_q capture the granted core at accept and
// release only when the unit's rsp_valid returns, so a mid-transaction
// fill can never be stolen by a sibling core and no response can
// cross-talk to a non-owner.  When Clients==1 the arbiter degenerates to
// a transparent pass-through.

module g6lc_apu_tex_shared #(
  parameter bit          Enable    = 1'b1,
  parameter int unsigned CacheSets = 32,
  parameter int unsigned MaxAniso  = 16,
  parameter int unsigned Clients   = 2
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  // Per-client request bundle (the shwave/shcore tu_*_o side).
  input  logic [Clients-1:0]                 req_valid_i,
  input  logic [Clients-1:0][3:0]            lane_mask_i,
  input  logic [Clients-1:0]                 is_bc_i,
  input  logic [Clients-1:0][3:0]            bc_fmt_i,
  input  logic [Clients-1:0][4:0]            aniso_taps_i,
  input  logic [Clients-1:0][3:0][63:0]      blk_addr_i,
  input  logic [Clients-1:0][3:0][1:0]       tx_i,
  input  logic [Clients-1:0][3:0][1:0]       ty_i,
  input  logic [Clients-1:0]                 inval_i,
  // Per-client fill-return bundle (the shwave tu_fill_*_o side -> unit).
  input  logic [Clients-1:0]                 fill_rdy_i,
  input  logic [Clients-1:0]                 fill_rsp_valid_i,
  input  logic [Clients-1:0][127:0]          fill_rsp_data_i,
  // Per-client response bundle (unit -> the shwave tu_*_i side).
  output logic [Clients-1:0]                 req_ready_o,
  output logic [Clients-1:0]                 rsp_valid_o,
  output logic [Clients-1:0][3:0][3:0][15:0] rsp_rgba_o,
  output logic [Clients-1:0]                 rsp_is_fp16_o,
  output logic [Clients-1:0]                 fill_req_valid_o,
  output logic [Clients-1:0][63:0]           fill_addr_o,
  output logic [31:0]                        perf_hits_o,
  output logic [31:0]                        perf_misses_o
);

  if (Enable) begin : g_en
    localparam int unsigned CLW = (Clients > 1) ? $clog2(Clients) : 1;

    // H-PT2 + H-RL8 + A146: direct one-hot owner + replicated 16b-slice select
    // flops so no single control flop drives >16 wide-bus mux loads!
    logic                        own_v_q;
    logic [CLW-1:0]              own_c_q, rr_q;
    logic [Clients-1:0]          own_oh_q;
    logic [Clients-1:0][15:0]    own_rgba_oh_q;
    logic [Clients-1:0][3:0]     own_addr_oh_q;
    logic [Clients-1:0][7:0]     own_frsp_oh_q;
    logic                        grant_v;
    logic [CLW-1:0]              grant_k;
    wire  [CLW-1:0]              sel_k = own_v_q ? own_c_q : grant_k;

    // unit port nets
    wire         rdy_u, rsp_v_u, rsp_f16_u, fill_v_u;
    wire [3:0][3:0][15:0] rsp_rgba_u;
    wire [255:0] rsp_rgba_flat_u = rsp_rgba_u;
    wire [63:0]  fill_addr_u;

    always_comb begin
      grant_v = 1'b0;
      grant_k = '0;
      for (int k = 0; k < Clients; k++) begin : g_rr
        if (!grant_v && req_valid_i[(int'(rr_q) + k) % Clients]) begin
          grant_v = 1'b1;
          grant_k = CLW'((int'(rr_q) + k) % Clients);
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        own_v_q  <= 1'b0;
        own_c_q  <= '0;
        own_oh_q <= '0;
        rr_q     <= '0;
      end else if (!own_v_q && grant_v && rdy_u) begin
        own_v_q  <= 1'b1;
        own_c_q  <= grant_k;
        for (int k = 0; k < Clients; k++) own_oh_q[k] <= (grant_k == CLW'(k));
      end else if (own_v_q && rsp_v_u) begin
        own_v_q  <= 1'b0;
        own_oh_q <= '0;
        rr_q     <= CLW'((int'(own_c_q) + 1) % Clients);
      end
    end

    // Replicated 16-bit slice flops registered from own_oh_q (fanout=1 on grant_k,
    // settles in TX_CHECK 1 cycle before earliest TX_FILL_REQ or rsp_v_u!)
    for (genvar gk = 0; gk < Clients; gk++) begin : g_own_rep
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          own_rgba_oh_q[gk] <= '0;
          own_addr_oh_q[gk] <= '0;
          own_frsp_oh_q[gk] <= '0;
        end else if (own_v_q && rsp_v_u) begin
          own_rgba_oh_q[gk] <= '0;
          own_addr_oh_q[gk] <= '0;
          own_frsp_oh_q[gk] <= '0;
        end else begin
          own_rgba_oh_q[gk] <= {16{own_oh_q[gk]}};
          own_addr_oh_q[gk] <= {4{own_oh_q[gk]}};
          own_frsp_oh_q[gk] <= {8{own_oh_q[gk]}};
        end
      end
    end

    wire             tu_req_v = req_valid_i[sel_k];
    wire [3:0]       tu_lmask = lane_mask_i[sel_k];
    wire             tu_isbc  = is_bc_i[sel_k];
    wire [3:0]       tu_bcfmt = bc_fmt_i[sel_k];
    wire [4:0]       tu_aniso = aniso_taps_i[sel_k];
    wire [3:0][63:0] tu_blk   = blk_addr_i[sel_k];
    wire [3:0][1:0]  tu_tx    = tx_i[sel_k];
    wire [3:0][1:0]  tu_ty    = ty_i[sel_k];
    wire             tu_inval = |inval_i;
    wire             tu_frdy  = |(own_oh_q & fill_rdy_i);
    wire             tu_frspv = |(own_oh_q & fill_rsp_valid_i);
    wire [127:0]     tu_frspd;
    for (genvar gs = 0; gs < 8; gs++) begin : g_fd8
      for (genvar gb = 0; gb < 16; gb++) begin : g_b
        wire [Clients-1:0] fd_c;
        for (genvar k = 0; k < Clients; k++) begin : g_c
          assign fd_c[k] = own_frsp_oh_q[k][gs] & fill_rsp_data_i[k][gs*16 + gb];
        end
        assign tu_frspd[gs*16 + gb] = |fd_c;
      end
    end

    g6lc_apu_tex_unit #(
      .Enable(1'b1), .CacheSets(CacheSets), .MaxAniso(MaxAniso)
    ) i_tu (
      .clk_i            (clk_i),
      .rst_ni           (rst_ni),
      .inval_i          (tu_inval),
      .req_valid_i      (tu_req_v),
      .req_ready_o      (rdy_u),
      .lane_mask_i      (tu_lmask),
      .is_bc_i          (tu_isbc),
      .bc_fmt_i         (tu_bcfmt),
      .aniso_taps_i     (tu_aniso),
      .blk_addr_i       (tu_blk),
      .tx_i             (tu_tx),
      .ty_i             (tu_ty),
      .rsp_valid_o      (rsp_v_u),
      .rsp_rgba_o       (rsp_rgba_u),
      .rsp_is_fp16_o    (rsp_f16_u),
      .fill_req_valid_o (fill_v_u),
      .fill_req_ready_i (tu_frdy),
      .fill_addr_o      (fill_addr_u),
      .fill_rsp_valid_i (tu_frspv),
      .fill_rsp_data_i  (tu_frspd),
      .perf_hits_o      (perf_hits_o),
      .perf_misses_o    (perf_misses_o)
    );

    // scatter: replicated 16-bit slice flops cap select load to 16 bits/flop (<10 FO4!)
    for (genvar k = 0; k < Clients; k++) begin : g_sc
      wire [255:0] rgba_k_w;
      for (genvar s = 0; s < 16; s++) begin : g_rgba_s
        assign rgba_k_w[s*16 +: 16] = own_rgba_oh_q[k][s] ? rsp_rgba_flat_u[s*16 +: 16] : 16'h0;
      end
      for (genvar s = 0; s < 4; s++) begin : g_addr_s
        assign fill_addr_o[k][s*16 +: 16] = own_addr_oh_q[k][s] ? fill_addr_u[s*16 +: 16] : 16'h0;
      end
      assign req_ready_o       [k] = (sel_k == CLW'(k)) ? rdy_u : 1'b0;
      assign rsp_valid_o       [k] = own_oh_q[k] & rsp_v_u;
      assign rsp_rgba_o        [k] = rgba_k_w;
      assign rsp_is_fp16_o     [k] = own_oh_q[k] & rsp_f16_u;
      assign fill_req_valid_o  [k] = own_oh_q[k] & fill_v_u;
    end
  end else begin : g_off
    // Enable=0: every client port tied idle, no unit / no arbiter state.
    assign req_ready_o       = '0;
    assign rsp_valid_o       = '0;
    assign rsp_rgba_o        = '0;
    assign rsp_is_fp16_o     = '0;
    assign fill_req_valid_o  = '0;
    assign fill_addr_o       = '0;
    assign perf_hits_o       = '0;
    assign perf_misses_o     = '0;
  end

endmodule
