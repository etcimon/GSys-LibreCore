// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-010C AXI4-to-AXI-Lite bridge for the native Storamic control window.
module g6lc_storamic_ctrl_bridge #(
  parameter int unsigned AddrWidth = 64,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 4,
  parameter int unsigned UserWidth = 1,
  parameter logic [63:0] Base = 64'h5000_0000,
  parameter bit CtrlPageEn = 1'b1,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic
) (
  input logic clk_i,
  input logic rst_ni,
  input axi_req_t axi_req_i,
  output axi_resp_t axi_resp_o,
  output g6lc_storamic_pkg::axil_req_t ctrl_req_o,
  input g6lc_storamic_pkg::axil_resp_t ctrl_resp_i,
  output g6lc_storamic_pkg::axil_req_t vctrl_req_o,
  input g6lc_storamic_pkg::axil_resp_t vctrl_resp_i
);

  if (DataWidth != 64) begin : gen_datawidth_guard
    // pragma translate_off
    initial $fatal(1, "STORAMIC_CTRL_BRIDGE_DATAWIDTH");
    // pragma translate_on
  end else begin : gen_impl

  g6lc_storamic_pkg::axil_req_t lreq;
  g6lc_storamic_pkg::axil_resp_t lresp;

  typedef enum logic [1:0] {WIdle, WBeat, WDrain, WResp} wstate_t;
  typedef enum logic [1:0] {RIdle, RLite, RResp} rstate_t;
  localparam logic [1:0] SlvErr = 2'b10, DecErr = 2'b11;

  wstate_t w_q, w_d;
  logic [IdWidth-1:0] w_id_q;
  logic [11:0] w_off_q;
  logic w_page_q;
  logic [1:0] w_code_q;
  logic w_lite_q, w_lite_d;
  logic w_axi_w_q, w_axi_w_d;
  logic [31:0] w_wdata_q;
  logic [3:0] w_wstrb_q;
  logic lite_aw_q, lite_aw_d;
  logic lite_w_q, lite_w_d;

  localparam bit BaseAligned = (Base[19:0] == 20'h0);

  logic [63:0] aw_addr, aw_off_gen;
  assign aw_addr    = axi_req_i.aw.addr;
  assign aw_off_gen = BaseAligned ? 64'h0 : (aw_addr - Base);
  wire aw_hi_eq = (aw_addr[63:48] == Base[63:48]) &&
                  (aw_addr[47:32] == Base[47:32]) &&
                  (aw_addr[31:20] == Base[31:20]);
  wire [12:0] aw_off13 = BaseAligned ? aw_addr[12:0] : aw_off_gen[12:0];
  wire aw_shape   = (axi_req_i.aw.len == 8'h0) && (axi_req_i.aw.size <= 3'd2) && (axi_req_i.aw.atop == '0);
  wire aw_ctrl    = BaseAligned ? (aw_hi_eq && (aw_addr[19:13] == 7'h0))
                                : ((aw_addr >= Base) && (aw_off_gen < 64'h2000));
  wire aw_page_ok = aw_ctrl && (CtrlPageEn || aw_off13[12]);

  rstate_t r_q, r_d;
  logic [IdWidth-1:0] r_id_q;
  logic [7:0] r_len_q, r_len_d;
  logic [11:0] r_off_q;
  logic r_page_q;
  logic [1:0] r_code_q, r_code_d;
  logic r_lite_q, r_lite_d;
  logic [31:0] r_data_q;
  logic lite_ar_q, lite_ar_d;

  logic [63:0] ar_addr, ar_off_gen;
  assign ar_addr    = axi_req_i.ar.addr;
  assign ar_off_gen = BaseAligned ? 64'h0 : (ar_addr - Base);
  wire ar_hi_eq = (ar_addr[63:48] == Base[63:48]) &&
                  (ar_addr[47:32] == Base[47:32]) &&
                  (ar_addr[31:20] == Base[31:20]);
  wire [12:0] ar_off13 = BaseAligned ? ar_addr[12:0] : ar_off_gen[12:0];
  wire ar_shape   = (axi_req_i.ar.len == 8'h0) && (axi_req_i.ar.size <= 3'd2);
  wire ar_ctrl    = BaseAligned ? (ar_hi_eq && (ar_addr[19:13] == 7'h0))
                                : ((ar_addr >= Base) && (ar_off_gen < 64'h2000));
  wire ar_page_ok = ar_ctrl && (CtrlPageEn || ar_off13[12]);

  // A146 per-byte lresp demux
  assign lresp.aw_ready = w_page_q ? vctrl_resp_i.aw_ready : ctrl_resp_i.aw_ready;
  assign lresp.w_ready  = w_page_q ? vctrl_resp_i.w_ready  : ctrl_resp_i.w_ready;
  assign lresp.b_valid  = w_page_q ? vctrl_resp_i.b_valid  : ctrl_resp_i.b_valid;
  assign lresp.b        = w_page_q ? vctrl_resp_i.b        : ctrl_resp_i.b;
  assign lresp.ar_ready = r_page_q ? vctrl_resp_i.ar_ready : ctrl_resp_i.ar_ready;
  assign lresp.r_valid  = r_page_q ? vctrl_resp_i.r_valid  : ctrl_resp_i.r_valid;
  assign lresp.r.resp   = r_page_q ? vctrl_resp_i.r.resp   : ctrl_resp_i.r.resp;
  for (genvar b = 0; b < 4; b++) begin : gen_lresp_rdata
    logic rp_b;
    assign rp_b = r_page_q;
    assign lresp.r.data[b*8 +: 8] = rp_b ? vctrl_resp_i.r.data[b*8 +: 8]
                                         : ctrl_resp_i.r.data[b*8 +: 8];
  end

  // Pure standalone channel handshakes (decouples outputs from FSM always_comb!).
  wire w_in_beat   = (w_q == WBeat);
  wire w_in_drain  = (w_q == WDrain);
  wire w_in_resp   = (w_q == WResp);
  wire r_in_lite   = (r_q == RLite);
  wire r_in_resp   = (r_q == RResp);

  wire aw_ready_c   = (w_q == WIdle);
  wire w_ready_c    = (w_in_beat && !w_axi_w_q) || w_in_drain;
  wire l_aw_valid_c = w_in_beat && (w_axi_w_q || axi_req_i.w_valid) && !lite_aw_q;
  wire l_w_valid_c  = w_in_beat && (w_axi_w_q || axi_req_i.w_valid) && !lite_w_q;
  wire l_b_ready_c  = w_in_resp && w_lite_q && axi_req_i.b_ready;
  wire b_valid_c    = w_in_resp && (w_lite_q ? lresp.b_valid : 1'b1);
  wire [1:0] b_resp_c = (w_in_resp && w_lite_q && lresp.b_valid) ? lresp.b.resp : w_code_q;

  wire ar_ready_c   = (r_q == RIdle);
  wire l_ar_valid_c = r_in_lite && !lite_ar_q;
  wire l_r_ready_c  = r_in_lite && (lite_ar_q || lresp.ar_ready);
  wire r_valid_c    = r_in_resp;
  wire r_last_c     = r_in_resp && (r_lite_q || (r_len_q == 8'd0));

  // Byte-sliced payload muxes (<=8 loads per select net!)
  logic [31:0] w_lane_data;
  for (genvar b = 0; b < 4; b++) begin : gen_wlane_b
    logic wo2_b, lwv_b, waw_b, rlq_b0, rlq_b1;
    assign wo2_b  = w_off_q[2];
    assign lwv_b  = l_w_valid_c;
    assign waw_b  = w_axi_w_q;
    assign rlq_b0 = r_in_resp && r_lite_q;
    assign rlq_b1 = r_in_resp && r_lite_q;
    assign w_lane_data[b*8 +: 8] = wo2_b ? axi_req_i.w.data[32 + b*8 +: 8]
                                         : axi_req_i.w.data[b*8 +: 8];
    assign lreq.w.data[b*8 +: 8] = lwv_b ? (waw_b ? w_wdata_q[b*8 +: 8] : w_lane_data[b*8 +: 8]) : 8'h00;
    assign axi_resp_o.r.data[b*8 +: 8]      = rlq_b0 ? r_data_q[b*8 +: 8] : 8'h00;
    assign axi_resp_o.r.data[32 + b*8 +: 8] = rlq_b1 ? r_data_q[b*8 +: 8] : 8'h00;
  end
  wire [3:0] w_lane_strb = w_off_q[2] ? axi_req_i.w.strb[7:4] : axi_req_i.w.strb[3:0];

  assign lreq.aw.addr = {52'h0, (l_aw_valid_c ? w_off_q[11:2] : 10'h0), 2'b00};
  assign lreq.aw.prot = '0;
  assign lreq.w.strb  = l_w_valid_c ? (w_axi_w_q ? w_wstrb_q : w_lane_strb) : 4'h0;
  assign lreq.ar.addr = {52'h0, (l_ar_valid_c ? r_off_q[11:2] : 10'h0), 2'b00};
  assign lreq.ar.prot = '0;

  assign axi_resp_o.aw_ready = aw_ready_c;
  assign axi_resp_o.w_ready  = w_ready_c;
  assign axi_resp_o.b_valid  = b_valid_c;
  assign axi_resp_o.b.id     = w_id_q;
  assign axi_resp_o.b.resp   = b_resp_c;
  assign axi_resp_o.b.user   = '0;
  assign axi_resp_o.ar_ready = ar_ready_c;
  assign axi_resp_o.r_valid  = r_valid_c;
  assign axi_resp_o.r.id     = r_id_q;
  assign axi_resp_o.r.resp   = r_code_q;
  assign axi_resp_o.r.last   = r_last_c;
  assign axi_resp_o.r.user   = '0;

  assign lreq.aw_valid = l_aw_valid_c;
  assign lreq.w_valid  = l_w_valid_c;
  assign lreq.b_ready  = l_b_ready_c;
  assign lreq.ar_valid = l_ar_valid_c;
  assign lreq.r_ready  = l_r_ready_c;

  // Page demux (flat continuous assigns)
  assign ctrl_req_o.aw        = lreq.aw;
  assign ctrl_req_o.w         = lreq.w;
  assign ctrl_req_o.ar        = lreq.ar;
  assign ctrl_req_o.aw_valid  = (!w_page_q && CtrlPageEn) ? lreq.aw_valid : 1'b0;
  assign ctrl_req_o.w_valid   = (!w_page_q && CtrlPageEn) ? lreq.w_valid  : 1'b0;
  assign ctrl_req_o.b_ready   = (!w_page_q && CtrlPageEn) ? lreq.b_ready  : 1'b0;
  assign ctrl_req_o.ar_valid  = (!r_page_q && CtrlPageEn) ? lreq.ar_valid : 1'b0;
  assign ctrl_req_o.r_ready   = (!r_page_q && CtrlPageEn) ? lreq.r_ready  : 1'b0;

  assign vctrl_req_o.aw       = lreq.aw;
  assign vctrl_req_o.w        = lreq.w;
  assign vctrl_req_o.ar       = lreq.ar;
  assign vctrl_req_o.aw_valid = w_page_q ? lreq.aw_valid : 1'b0;
  assign vctrl_req_o.w_valid  = w_page_q ? lreq.w_valid  : 1'b0;
  assign vctrl_req_o.b_ready  = w_page_q ? lreq.b_ready  : 1'b0;
  assign vctrl_req_o.ar_valid = r_page_q ? lreq.ar_valid : 1'b0;
  assign vctrl_req_o.r_ready  = r_page_q ? lreq.r_ready  : 1'b0;

  always_comb begin : p_write_fsm
    w_d       = w_q;
    w_lite_d  = w_lite_q;
    w_axi_w_d = w_axi_w_q;
    lite_aw_d = lite_aw_q;
    lite_w_d  = lite_w_q;
    unique case (w_q)
      WIdle: if (axi_req_i.aw_valid) begin
        w_lite_d  = aw_shape && aw_page_ok;
        w_d       = (aw_shape && aw_page_ok) ? WBeat : WDrain;
        lite_aw_d = 1'b0;
        lite_w_d  = 1'b0;
      end
      WBeat: begin
        if (!w_axi_w_q && axi_req_i.w_valid) w_axi_w_d = 1'b1;
        if (w_axi_w_q || axi_req_i.w_valid) begin
          if (!lite_aw_q && lresp.aw_ready) lite_aw_d = 1'b1;
          if (!lite_w_q  && lresp.w_ready)  lite_w_d  = 1'b1;
          if ((lite_aw_q || lresp.aw_ready) && (lite_w_q || lresp.w_ready)) w_d = WResp;
        end
      end
      WDrain: if (axi_req_i.w_valid && axi_req_i.w.last) w_d = WResp;
      WResp: begin
        if (w_lite_q) begin
          if (lresp.b_valid && axi_req_i.b_ready) begin
            w_d = WIdle; w_lite_d = 1'b0; w_axi_w_d = 1'b0;
          end
        end else if (axi_req_i.b_ready) begin
          w_d = WIdle;
        end
      end
      default: w_d = WIdle;
    endcase
  end

  always_comb begin : p_read_fsm
    r_d       = r_q;
    r_len_d   = r_len_q;
    r_code_d  = r_code_q;
    r_lite_d  = r_lite_q;
    lite_ar_d = lite_ar_q;
    unique case (r_q)
      RIdle: if (axi_req_i.ar_valid) begin
        r_len_d   = axi_req_i.ar.len;
        r_lite_d  = ar_shape && ar_page_ok;
        r_code_d  = !ar_page_ok ? DecErr : (!ar_shape ? SlvErr : 2'b00);
        r_d       = (ar_shape && ar_page_ok) ? RLite : RResp;
        lite_ar_d = 1'b0;
      end
      RLite: begin
        if (!lite_ar_q && lresp.ar_ready) lite_ar_d = 1'b1;
        if ((lite_ar_q || lresp.ar_ready) && lresp.r_valid) begin
          r_code_d  = lresp.r.resp;
          r_d       = RResp;
          lite_ar_d = 1'b0;
        end
      end
      RResp: if (axi_req_i.r_ready) begin
        if (r_lite_q || (r_len_q == 8'd0)) begin
          r_d = RIdle; r_lite_d = 1'b0;
        end else r_len_d = r_len_q - 8'd1;
      end
      default: r_d = RIdle;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_fsm_ff
    if (!rst_ni) begin
      w_q <= WIdle; w_lite_q <= 1'b0; w_axi_w_q <= 1'b0;
      lite_aw_q <= 1'b0; lite_w_q <= 1'b0;
    end else begin
      w_q <= w_d; w_lite_q <= w_lite_d; w_axi_w_q <= w_axi_w_d;
      lite_aw_q <= lite_aw_d; lite_w_q <= lite_w_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_meta_ff
    if (!rst_ni) begin
      w_id_q <= '0; w_off_q <= '0; w_page_q <= 1'b0; w_code_q <= '0;
      w_wdata_q <= '0; w_wstrb_q <= '0;
    end else begin
      if ((w_q == WIdle) && axi_req_i.aw_valid) begin
        w_id_q   <= axi_req_i.aw.id;
        w_off_q  <= aw_off13[11:0];
        w_page_q <= aw_off13[12];
        w_code_q <= !aw_page_ok ? DecErr : (!aw_shape ? SlvErr : 2'b00);
      end
      if (w_in_beat && !w_axi_w_q && axi_req_i.w_valid) begin
        w_wdata_q <= w_lane_data;
        w_wstrb_q <= w_lane_strb;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_fsm_ff
    if (!rst_ni) begin
      r_q <= RIdle; r_len_q <= '0; r_code_q <= '0; r_lite_q <= 1'b0; lite_ar_q <= 1'b0;
      r_id_q <= '0; r_off_q <= '0; r_page_q <= 1'b0;
    end else begin
      r_q <= r_d; r_len_q <= r_len_d; r_code_q <= r_code_d;
      r_lite_q <= r_lite_d; lite_ar_q <= lite_ar_d;
      if ((r_q == RIdle) && axi_req_i.ar_valid) begin
        r_id_q   <= axi_req_i.ar.id;
        r_off_q  <= ar_off13[11:0];
        r_page_q <= ar_off13[12];
      end
    end
  end

  for (genvar b = 0; b < 4; b++) begin : gen_rdata_cap
    logic rcap_b;
    assign rcap_b = r_in_lite && (lite_ar_q || lresp.ar_ready) && lresp.r_valid;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)     r_data_q[b*8 +: 8] <= '0;
      else if (rcap_b) r_data_q[b*8 +: 8] <= lresp.r.data[b*8 +: 8];
    end
  end

  end
endmodule
