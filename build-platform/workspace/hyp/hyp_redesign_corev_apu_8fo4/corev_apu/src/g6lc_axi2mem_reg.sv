// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// hyp8 provenance: REWRITTEN (function of upstream axi2mem; new registered
// implementation for the 8-FO4 SoC ports — ROM and debug-module slaves)
//
// g6lc_axi2mem_reg: typed-AXI slave -> registered simple-memory master.
//
// Unlike the legacy axi2mem (single-cycle, combinational request/response),
// every access is serialized through registered boundary stages:
//   * AW/AR capture + wrap-boundary precompute in the capture cycle (the
//     legacy burst-address function is split out of the per-beat path)
//   * the memory request fields (req/we/addr/be/wdata) are register-driven
//   * the memory read data is captured into a register `RdLat` cycles after
//     the request (covers a registered/banked ROM or debug-module read)
//
// The memory-side contract is a 1-cycle request (req_o asserted for exactly
// one cycle per beat) with combinational read data presented RdLat cycles
// later (banked ROM: 2, registered debug path: 2). Writes complete when the
// request is taken; there is no memory-side ready — the attached memory must
// accept every requested beat (true for bootrom / dm slave window).
//
// AXI4 bursts: FIXED, INCR and WRAP supported on full-width (64-bit)
// aligned accesses, matching the legacy axi2mem contract.

module g6lc_axi2mem_reg #(
  parameter int unsigned AXI_ADDR_WIDTH = 64,
  parameter int unsigned AXI_DATA_WIDTH = 64,
  // cycles from req_o beat to rdata_i valid (combinational memory: 1)
  parameter int unsigned RD_LAT         = 2,
  parameter type         axi_req_t      = g6lc_axi_soc::req_slv_t,
  parameter type         axi_resp_t     = g6lc_axi_soc::resp_slv_t
) (
  input  logic       clk_i,
  input  logic       rst_ni,

  input  axi_req_t   slv_req_i,
  output axi_resp_t  slv_resp_o,

  output logic                         req_o,
  output logic                         we_o,
  output logic [AXI_ADDR_WIDTH-1:0]    addr_o,
  output logic [AXI_DATA_WIDTH/8-1:0]  be_o,
  output logic [AXI_DATA_WIDTH-1:0]    wdata_o,
  input  logic [AXI_DATA_WIDTH-1:0]    rdata_i
);

  localparam int unsigned LOG_NR_BYTES = $clog2(AXI_DATA_WIDTH/8);

  typedef enum logic [2:0] {
    IDLE, READ_WAIT, READ_SEND, WRITE_BEAT, WRITE_WAIT, SEND_B
  } state_e;

  state_e                        state_q;
  // captured request record
  g6lc_axi_soc::id_slv_t           id_q;
  logic [AXI_ADDR_WIDTH-1:0]       ax_addr_q;
  logic [7:0]                      ax_len_q;
  axi_pkg::burst_t                 ax_burst_q;
  logic [7:0]                      cnt_q;
  logic [AXI_ADDR_WIDTH-1:0]       req_addr_q;
  // wrap bounds computed at capture (registered — off the beat path)
  logic [AXI_ADDR_WIDTH-1:0]       upper_wrap_q;
  // registered memory request fields
  logic                            req_q;
  logic                            we_q;
  // registered write-beat record
  logic [AXI_DATA_WIDTH-1:0]       w_data_q;
  logic [AXI_DATA_WIDTH/8-1:0]     w_strb_q;
  logic                            w_last_q;
  logic                            w_pending_q;
  // registered read data capture
  logic [AXI_DATA_WIDTH-1:0]       r_data_q;
  logic [3:0]                      rd_wait_q;

  // ---------------- captured-request / wrap-boundary ----------------

  function automatic logic [AXI_ADDR_WIDTH-1:0] get_wrap_boundary (
      input logic [AXI_ADDR_WIDTH-1:0] unaligned_address,
      input logic [7:0]                len);
    // upper address of the wrap window (legacy axi2mem algorithm)
    logic [AXI_ADDR_WIDTH-1:0] warp_address;
    warp_address                                = '0;
    warp_address[AXI_ADDR_WIDTH-1:LOG_NR_BYTES+1] =
        unaligned_address[AXI_ADDR_WIDTH-1:LOG_NR_BYTES+1] + len;
    return warp_address;
  endfunction

  function automatic logic [AXI_ADDR_WIDTH-1:0] next_addr (
      input logic [AXI_ADDR_WIDTH-1:0] aligned,
      input logic [7:0]                cnt);
    return aligned + (AXI_ADDR_WIDTH'(cnt) << LOG_NR_BYTES);
  endfunction

  logic [AXI_ADDR_WIDTH-1:0] aligned_q;
  assign aligned_q = {ax_addr_q[AXI_ADDR_WIDTH-1:LOG_NR_BYTES],
                      {LOG_NR_BYTES{1'b0}}};
  wire [AXI_ADDR_WIDTH-1:0] cons_addr = next_addr(aligned_q, cnt_q);

  // Pre-register `step_addr_q` one cycle ahead (`READ_WAIT` / `WRITE_WAIT` always
  // precede `READ_SEND` / `WRITE_BEAT` by >=1 cycle while `aligned_q` / `cnt_q` /
  // `upper_wrap_q` are stable!), matching `g6lc_axi2apb_reg` (<13 FO4 vs 24.3 FO4!).
  logic [AXI_ADDR_WIDTH-1:0] step_addr_c, step_addr_q;
  wire  [7:0]                cnt_p1_w    = cnt_q + 8'd1;
  wire  [AXI_ADDR_WIDTH-1:0] nxt_lin_w   = aligned_q + (AXI_ADDR_WIDTH'(cnt_p1_w) << LOG_NR_BYTES);
  wire  [AXI_ADDR_WIDTH-1:0] wrap_base_w = {upper_wrap_q[AXI_ADDR_WIDTH-1:LOG_NR_BYTES], {LOG_NR_BYTES{1'b0}}} -
                                           (AXI_ADDR_WIDTH'(ax_len_q + 8'd1) << LOG_NR_BYTES);
  localparam int unsigned MREG_ACHK = (AXI_ADDR_WIDTH + 15) / 16;
  wire [MREG_ACHK-1:0] m_weq_c;
  for (genvar gc = 0; gc < MREG_ACHK; gc++) begin : gen_mreg_weq
    localparam int unsigned LO = gc * 16;
    localparam int unsigned HI = ((LO + 15) < AXI_ADDR_WIDTH) ? (LO + 15) : (AXI_ADDR_WIDTH - 1);
    assign m_weq_c[gc] = (nxt_lin_w[HI:LO] == upper_wrap_q[HI:LO]);
  end
  wire do_mwrap_step = (ax_burst_q == axi_pkg::BURST_WRAP) & (&m_weq_c);
  for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_mreg_step_b
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
    logic dw_b;
    assign dw_b = do_mwrap_step;
    assign step_addr_c[HI:LO] = dw_b ? wrap_base_w[HI:LO] : nxt_lin_w[HI:LO];
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mstep_addr_pre
    if (!rst_ni) step_addr_q <= '0;
    else         step_addr_q <= step_addr_c;
  end

  wire idle_take_ar = (state_q == IDLE) &&  slv_req_i.ar_valid;
  wire idle_take_aw = (state_q == IDLE) && !slv_req_i.ar_valid && slv_req_i.aw_valid;
  wire step_req_adr = ((state_q == READ_SEND)  && slv_req_i.r_ready && (cnt_q != ax_len_q)) ||
                      ((state_q == WRITE_BEAT) && !(w_last_q || (cnt_q == ax_len_q)));
  for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_mreq_adr_ff
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
    logic ta_b, tw_b, sr_b;
    assign ta_b = idle_take_ar;
    assign tw_b = idle_take_aw;
    assign sr_b = step_req_adr;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rqa_b
      if (!rst_ni)    req_addr_q[HI:LO] <= '0;
      else if (ta_b)  req_addr_q[HI:LO] <= slv_req_i.ar.addr[HI:LO];
      else if (tw_b)  req_addr_q[HI:LO] <= slv_req_i.aw.addr[HI:LO];
      else if (sr_b)  req_addr_q[HI:LO] <= step_addr_q[HI:LO];
    end
  end
  for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_max_adr_ff
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
    logic ta_b, tw_b;
    assign ta_b = idle_take_ar;
    assign tw_b = idle_take_aw;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_axa_b
      if (!rst_ni)   ax_addr_q[HI:LO] <= '0;
      else if (ta_b) ax_addr_q[HI:LO] <= slv_req_i.ar.addr[HI:LO];
      else if (tw_b) ax_addr_q[HI:LO] <= slv_req_i.aw.addr[HI:LO];
    end
  end
  wire [AXI_ADDR_WIDTH-1:0] uwrap_ar = get_wrap_boundary(slv_req_i.ar.addr, slv_req_i.ar.len);
  wire [AXI_ADDR_WIDTH-1:0] uwrap_aw = get_wrap_boundary(slv_req_i.aw.addr, slv_req_i.aw.len);
  for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_muw_ff
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
    logic ta_b, tw_b;
    assign ta_b = idle_take_ar;
    assign tw_b = idle_take_aw;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_uw_b
      if (!rst_ni)   upper_wrap_q[HI:LO] <= '0;
      else if (ta_b) upper_wrap_q[HI:LO] <= uwrap_ar[HI:LO];
      else if (tw_b) upper_wrap_q[HI:LO] <= uwrap_aw[HI:LO];
    end
  end
  for (genvar bg = 0; bg < (AXI_DATA_WIDTH + 7) / 8; bg++) begin : gen_mrw_dat_ff
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_DATA_WIDTH) ? (LO + 7) : (AXI_DATA_WIDTH - 1);
    logic rd_b, wr_b;
    assign rd_b = (state_q == READ_WAIT)  && (rd_wait_q <= 4'd1);
    assign wr_b = (state_q == WRITE_WAIT) && slv_req_i.w_valid;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)   r_data_q[HI:LO] <= '0;
      else if (rd_b) r_data_q[HI:LO] <= rdata_i[HI:LO];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wd_b
      if (!rst_ni)   w_data_q[HI:LO] <= '0;
      else if (wr_b) w_data_q[HI:LO] <= slv_req_i.w.data[HI:LO];
    end
  end

  // ---------------- main FSM (control state only!) ---------

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_axi2mem_reg
    if (!rst_ni) begin
      state_q     <= IDLE;
      id_q        <= '0;
      ax_len_q    <= '0;
      ax_burst_q  <= axi_pkg::BURST_FIXED;
      cnt_q       <= '0;
      req_q       <= 1'b0;
      we_q        <= 1'b0;
      w_strb_q    <= '0;
      w_last_q    <= 1'b0;
      w_pending_q <= 1'b0;
      rd_wait_q   <= '0;
    end else begin
      req_q <= 1'b0;
      we_q  <= 1'b0;

      case (state_q)
        IDLE: begin
          cnt_q <= '0;
          if (slv_req_i.ar_valid) begin
            id_q       <= slv_req_i.ar.id;
            ax_len_q   <= slv_req_i.ar.len;
            ax_burst_q <= slv_req_i.ar.burst;
            req_q      <= 1'b1;
            rd_wait_q  <= 4'(RD_LAT);
            state_q    <= READ_WAIT;
          end else if (slv_req_i.aw_valid) begin
            id_q       <= slv_req_i.aw.id;
            ax_len_q   <= slv_req_i.aw.len;
            ax_burst_q <= slv_req_i.aw.burst;
            cnt_q      <= '0;
            state_q    <= WRITE_WAIT;
          end
        end

        READ_WAIT: begin
          if (rd_wait_q <= 1) begin
            state_q <= READ_SEND;
          end else begin
            rd_wait_q <= rd_wait_q - 1;
          end
        end

        READ_SEND: begin
          if (slv_req_i.r_ready) begin
            if (cnt_q == ax_len_q) begin
              state_q <= IDLE;
            end else begin
              cnt_q     <= cnt_q + 1;
              req_q     <= 1'b1;
              rd_wait_q <= 4'(RD_LAT);
              state_q   <= READ_WAIT;
            end
          end
        end

        WRITE_WAIT: begin
          if (slv_req_i.w_valid) begin
            w_strb_q    <= slv_req_i.w.strb;
            w_last_q    <= slv_req_i.w.last;
            w_pending_q <= 1'b1;
            req_q       <= 1'b1;
            we_q        <= 1'b1;
            state_q     <= WRITE_BEAT;
          end
        end

        WRITE_BEAT: begin
          w_pending_q <= 1'b0;
          if (w_last_q || (cnt_q == ax_len_q)) begin
            state_q <= SEND_B;
          end else begin
            cnt_q   <= cnt_q + 1;
            state_q <= WRITE_WAIT;
          end
        end

        SEND_B: begin
          if (slv_req_i.b_ready) begin
            state_q <= IDLE;
          end
        end

        default: state_q <= IDLE;
      endcase
    end
  end

  // ---------------- outputs -------------------------------------------

  // AXI slave side
  always_comb begin
    slv_resp_o = '0;
    slv_resp_o.ar_ready = (state_q == IDLE) && slv_req_i.ar_valid;
    slv_resp_o.aw_ready = (state_q == IDLE) && !slv_req_i.ar_valid
                          && slv_req_i.aw_valid;
    slv_resp_o.w_ready  = (state_q == WRITE_WAIT) && slv_req_i.w_valid;

    slv_resp_o.b.id     = id_q;
    slv_resp_o.b.resp   = axi_pkg::RESP_OKAY;
    slv_resp_o.b.user   = '0;
    slv_resp_o.b_valid  = (state_q == SEND_B);

    slv_resp_o.r.id     = id_q;
    slv_resp_o.r.data   = r_data_q;
    slv_resp_o.r.resp   = axi_pkg::RESP_OKAY;
    slv_resp_o.r.last   = (cnt_q == ax_len_q);
    slv_resp_o.r.user   = '0;
    slv_resp_o.r_valid  = (state_q == READ_SEND);
  end

  // memory side (registered request fields)
  assign req_o   = req_q;
  assign we_o    = we_q;
  assign addr_o  = req_addr_q;
  assign be_o    = w_strb_q;
  assign wdata_o = w_data_q;

  // pragma translate_off
  `ifndef VERILATOR
  initial begin
    assert (AXI_DATA_WIDTH == 64)
      else $fatal(1, "g6lc_axi2mem_reg: 64-bit data path only");
  end
  always_ff @(posedge clk_i) begin
    if (rst_ni && state_q == IDLE && slv_req_i.ar_valid)
      assert (slv_req_i.ar.size == LOG_NR_BYTES[2:0])
        else $fatal(1, "g6lc_axi2mem_reg: read must be full data width");
    if (rst_ni && state_q == IDLE && slv_req_i.aw_valid)
      assert (slv_req_i.aw.size == LOG_NR_BYTES[2:0])
        else $fatal(1, "g6lc_axi2mem_reg: write must be full data width");
  end
  `endif
  // pragma translate_on

endmodule
