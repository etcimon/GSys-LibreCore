// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Interplay: ApuMem/UsedQueue --> DmaWrite ==> AXI write beats. See AGENTS-impl-interplays.md.
module g6lc_apu_dma_write
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter type axi_req_t = apu_dma_axi_req_t,
  parameter type axi_rsp_t = apu_dma_axi_resp_t
) (
  input logic clk_i, rst_ni, testmode_i,
  input logic enable_i, cancel_i,
  input logic req_valid_i,
  output logic req_ready_o,
  input apu_dma_write_req_t req_i,
  input apu_dma_mapping_t mapping_i,
  input logic data_valid_i,
  output logic data_ready_o,
  input apu_dma_write_data_t data_i,
  output logic cpl_valid_o,
  input logic cpl_ready_i,
  output apu_dma_write_cpl_t cpl_o,
  output logic idle_o, bus_fault_o,
  output axi_req_t axi_req_o,
  input axi_rsp_t axi_rsp_i
);
  `ifndef SYNTHESIS
  initial begin
    assert (apu_cfg_legal(ApuCfg)) else $fatal(1, "APU DMA write: invalid configuration");
    assert ($bits(axi_req_o.aw.addr) == 64 && $bits(axi_req_o.w.data) == 64)
      else $fatal(1, "APU DMA write: requires 64-bit AXI address and data");
  end
  `endif

  if (!ApuCfg.Enable || !ApuCfg.DmaWriteEn) begin : gen_off
    assign req_ready_o = 1'b0;
    assign data_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign idle_o = 1'b1;
    assign bus_fault_o = 1'b0;
    assign axi_req_o = '0;
  end else begin : gen_on
    typedef enum logic [3:0] {Idle, CheckP, Check, Load, Plan, Issue, Response, Done, Halted} state_e;
    state_e state_q;
    apu_dma_write_req_t req_q;
    apu_dma_mapping_t mapping_q;
    apu_dma_status_e status_q, check_status_s2_w;
    logic [64:0] chk_win_off_q, chk_win_rem_q, chk_req_rem_q;
    logic        chk_bad_res_q, chk_bad_perm_q, chk_stale_q, chk_limit_q, chk_win_zero_q;
    logic [63:0] cursor_q, packet_q, wdata_q;
    logic [31:0] received_q, sent_q;
    logic [3:0] packet_bytes_q, step_q, input_bytes, plan_step;
    logic [2:0] size_q, plan_size;
    logic [7:0] wstrb_q;
    logic aw_pending_q, w_pending_q, fault_q, kill, input_bad;
    logic aw_done, w_done;

    assign kill = cancel_i || !enable_i;
    assign req_ready_o = state_q == Idle && !kill && !axi_rsp_i.b_valid && rst_ni;
    assign idle_o = state_q == Idle && !axi_rsp_i.b_valid;
    assign bus_fault_o = fault_q;
    assign data_ready_o = state_q == Load && !kill && !axi_rsp_i.b_valid;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? apu_dma_write_cpl_t'{status: status_q,
      resource_id: req_q.resource_id, context_id: req_q.context_id, epoch: req_q.epoch,
      bytes: sent_q, tag: req_q.tag} : apu_dma_write_cpl_t'('0);
    // H-RL4(b): Split apu_dma_write_check across existing CheckP -> Check states
    wire chk_bounds_bad_w = chk_win_zero_q || chk_win_off_q[64] || chk_win_rem_q[64] ||
                            (chk_win_off_q[63:0] > chk_win_rem_q[63:0]) ||
                            chk_req_rem_q[64] || (chk_req_rem_q[63:0] == 64'd0) ||
                            ({32'd0, req_q.bytes} > chk_req_rem_q[63:0]);
    assign check_status_s2_w = chk_bad_res_q    ? APU_DMA_BAD_RESOURCE
                             : chk_bad_perm_q   ? APU_DMA_PERMISSION
                             : chk_stale_q      ? APU_DMA_STALE
                             : chk_limit_q      ? APU_DMA_LIMIT
                             : chk_bounds_bad_w ? APU_DMA_BOUNDS
                             : APU_DMA_OK;
    // S-CH (H-PT6): O(1) contiguous low-bit prefix check + constant-shift
    // byte steering (eliminates 4 runtime variable shifters + multiplies!).
    logic keep_ok_w;
    always_comb begin
      unique case (data_i.keep)
        8'h01:   begin keep_ok_w = 1'b1; input_bytes = 4'd1; end
        8'h03:   begin keep_ok_w = 1'b1; input_bytes = 4'd2; end
        8'h07:   begin keep_ok_w = 1'b1; input_bytes = 4'd3; end
        8'h0F:   begin keep_ok_w = 1'b1; input_bytes = 4'd4; end
        8'h1F:   begin keep_ok_w = 1'b1; input_bytes = 4'd5; end
        8'h3F:   begin keep_ok_w = 1'b1; input_bytes = 4'd6; end
        8'h7F:   begin keep_ok_w = 1'b1; input_bytes = 4'd7; end
        8'hFF:   begin keep_ok_w = 1'b1; input_bytes = 4'd8; end
        default: begin keep_ok_w = 1'b0; input_bytes = 4'd0; end
      endcase
    end
    wire [31:0] next_recv_w = received_q + {28'h0, input_bytes};
    assign input_bad = ~keep_ok_w ||
                       (data_i.offset != received_q) ||
                       (next_recv_w > req_q.bytes) ||
                       (data_i.last != (next_recv_w == req_q.bytes));
    assign aw_done = !aw_pending_q || axi_rsp_i.aw_ready;
    assign w_done = !w_pending_q || axi_rsp_i.w_ready;

    logic [63:0] plan_wdata_w;
    logic [7:0]  plan_wstrb_w;
    always_comb begin
      plan_size = 3'd0;
      plan_step = 4'd1;
      if ((cursor_q[2:0] == 3'd0) && (packet_bytes_q >= 4'd8)) begin
        plan_size = 3'd3;
        plan_step = 4'd8;
      end else if ((cursor_q[1:0] == 2'd0) && (packet_bytes_q >= 4'd4)) begin
        plan_size = 3'd2;
        plan_step = 4'd4;
      end else if (!cursor_q[0] && (packet_bytes_q >= 4'd2)) begin
        plan_size = 3'd1;
        plan_step = 4'd2;
      end

      unique case (plan_size)
        3'd3: begin
          plan_wdata_w = packet_q;
          plan_wstrb_w = 8'hFF;
        end
        3'd2: begin
          plan_wdata_w = cursor_q[2] ? {packet_q[31:0], 32'h0} : {32'h0, packet_q[31:0]};
          plan_wstrb_w = cursor_q[2] ? 8'hF0 : 8'h0F;
        end
        3'd1: begin
          unique case (cursor_q[2:1])
            2'd0:    begin plan_wdata_w = {48'h0, packet_q[15:0]};        plan_wstrb_w = 8'h03; end
            2'd1:    begin plan_wdata_w = {32'h0, packet_q[15:0], 16'h0}; plan_wstrb_w = 8'h0C; end
            2'd2:    begin plan_wdata_w = {16'h0, packet_q[15:0], 32'h0}; plan_wstrb_w = 8'h30; end
            default: begin plan_wdata_w = {packet_q[15:0], 48'h0};        plan_wstrb_w = 8'hC0; end
          endcase
        end
        default: begin
          unique case (cursor_q[2:0])
            3'd0:    begin plan_wdata_w = {56'h0, packet_q[7:0]};        plan_wstrb_w = 8'h01; end
            3'd1:    begin plan_wdata_w = {48'h0, packet_q[7:0], 8'h0};  plan_wstrb_w = 8'h02; end
            3'd2:    begin plan_wdata_w = {40'h0, packet_q[7:0], 16'h0}; plan_wstrb_w = 8'h04; end
            3'd3:    begin plan_wdata_w = {32'h0, packet_q[7:0], 24'h0}; plan_wstrb_w = 8'h08; end
            3'd4:    begin plan_wdata_w = {24'h0, packet_q[7:0], 32'h0}; plan_wstrb_w = 8'h10; end
            3'd5:    begin plan_wdata_w = {16'h0, packet_q[7:0], 40'h0}; plan_wstrb_w = 8'h20; end
            3'd6:    begin plan_wdata_w = {8'h0,  packet_q[7:0], 48'h0}; plan_wstrb_w = 8'h40; end
            default: begin plan_wdata_w = {packet_q[7:0], 56'h0};        plan_wstrb_w = 8'h80; end
          endcase
        end
      endcase
    end

    always_comb begin
      axi_req_o = '0;
      if (state_q == Issue) begin
        axi_req_o.aw_valid = aw_pending_q;
        axi_req_o.aw.id = 1;
        axi_req_o.aw.addr = cursor_q;
        axi_req_o.aw.size = size_q;
        axi_req_o.aw.burst = axi_pkg::BURST_INCR;
        axi_req_o.w_valid = w_pending_q;
        axi_req_o.w.data = wdata_q;
        axi_req_o.w.strb = wstrb_q;
        axi_req_o.w.last = 1;
      end
      axi_req_o.b_ready = state_q == Response || (fault_q && state_q != Issue);
    end

    // Constant-shift packet advance (step_q is strictly {1,2,4,8}, 0 variable shifters)
    logic [63:0] pkt_next_w;
    always_comb begin
      unique case (step_q)
        4'd1:    pkt_next_w = {8'h0,  packet_q[63:8]};
        4'd2:    pkt_next_w = {16'h0, packet_q[63:16]};
        4'd4:    pkt_next_w = {32'h0, packet_q[63:32]};
        default: pkt_next_w = 64'h0;
      endcase
    end

    // H-PT1 + H-RL6: Lifecycle-isolated sent_q with 16+16 carry-select (<12 FO4)
    wire [16:0] snt_lo_w = {1'b0, sent_q[15:0]} + {13'h0, step_q};
    wire [15:0] snt_hi_w = sent_q[31:16] + 16'd1;
    wire        snt_en_w = (state_q == Issue) && w_pending_q && axi_rsp_i.w_ready;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) sent_q <= '0;
      else if (snt_en_w)
        sent_q <= {snt_lo_w[16] ? snt_hi_w : sent_q[31:16], snt_lo_w[15:0]};
      else if (req_valid_i && req_ready_o)
        sent_q <= '0;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        req_q <= '0;
        mapping_q <= '0;
        status_q <= APU_DMA_OK;
        chk_win_off_q  <= '0;
        chk_win_rem_q  <= '0;
        chk_req_rem_q  <= '0;
        chk_bad_res_q  <= 1'b0;
        chk_bad_perm_q <= 1'b0;
        chk_stale_q    <= 1'b0;
        chk_limit_q    <= 1'b0;
        chk_win_zero_q <= 1'b0;
        cursor_q <= '0;
        packet_q <= '0;
        wdata_q <= '0;
        wstrb_q <= '0;
        received_q <= '0;
        packet_bytes_q <= '0;
        step_q <= '0;
        size_q <= '0;
        aw_pending_q <= 0;
        w_pending_q <= 0;
        fault_q <= 0;
      end else begin
        if (kill && status_q == APU_DMA_OK && state_q != Idle &&
            state_q != Done && state_q != Halted) status_q <= APU_DMA_CANCELLED;
        unique case (state_q)
          Idle: begin
            if (axi_rsp_i.b_valid) begin
              fault_q <= 1;
              state_q <= Halted;
            end else if (req_valid_i && req_ready_o) begin
              req_q <= req_i;
              mapping_q <= mapping_i;
              received_q <= 0;
              status_q <= APU_DMA_OK;
              state_q <= CheckP;
            end
          end
          CheckP: begin
            chk_bad_res_q  <= !ApuCfg.Enable || !ApuCfg.DmaWriteEn ||
                              !mapping_q.valid || (mapping_q.resource_id == 0) ||
                              (mapping_q.resource_id != req_q.resource_id);
            chk_bad_perm_q <= !mapping_q.permissions[1] || (mapping_q.context_id != req_q.context_id);
            chk_stale_q    <= (mapping_q.epoch != req_q.epoch);
            chk_limit_q    <= (req_q.bytes == 0) || (req_q.bytes > ApuCfg.DmaWriteMaxBytes);
            chk_win_zero_q <= (mapping_q.bytes == 0);
            chk_win_off_q  <= {1'b0, mapping_q.base}       - {1'b0, ApuCfg.DmaWindowBase};
            chk_win_rem_q  <= {1'b0, ApuCfg.DmaWindowBytes} - {1'b0, mapping_q.bytes};
            chk_req_rem_q  <= {1'b0, mapping_q.bytes}      - {1'b0, req_q.offset};
            cursor_q       <= mapping_q.base + req_q.offset;
            state_q        <= kill ? Done : Check;
          end
          Check: begin
            if (kill) state_q <= Done;
            else if (check_status_s2_w != APU_DMA_OK) begin
              status_q <= check_status_s2_w;
              state_q <= Done;
            end else begin
              state_q <= Load;
            end
          end
          Load: begin
            if (kill) state_q <= Done;
            else if (data_valid_i && data_ready_o) begin
              if (input_bad) begin
                status_q <= APU_DMA_STREAM;
                state_q <= Done;
              end else begin
                packet_q <= data_i.data;
                packet_bytes_q <= input_bytes;
                received_q <= received_q + {28'h0, input_bytes};
                state_q <= Plan;
              end
            end
          end
          Plan: begin
            if (kill) state_q <= Done;
            else begin
              step_q <= plan_step;
              size_q <= plan_size;
              wdata_q <= plan_wdata_w;
              wstrb_q <= plan_wstrb_w;
              aw_pending_q <= 1;
              w_pending_q <= 1;
              state_q <= Issue;
            end
          end
          Issue: begin
            if (aw_pending_q && axi_rsp_i.aw_ready) aw_pending_q <= 0;
            if (w_pending_q && axi_rsp_i.w_ready) w_pending_q <= 0;
            if (aw_done && w_done) state_q <= Response;
            if (axi_rsp_i.b_valid) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1;
            end
          end
          Response: if (axi_rsp_i.b_valid) begin
            if (fault_q || axi_rsp_i.b.id != 1) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1;
              state_q <= Done;
            end else if (axi_rsp_i.b.resp != axi_pkg::RESP_OKAY) begin
              status_q <= APU_DMA_BUS_ERROR;
              state_q <= Done;
            end else if (kill || status_q != APU_DMA_OK) state_q <= Done;
            else begin
              cursor_q <= cursor_q + {60'h0, step_q};
              packet_q <= pkt_next_w;
              packet_bytes_q <= packet_bytes_q - step_q;
              if (packet_bytes_q != step_q) state_q <= Plan;
              else if (received_q == req_q.bytes) state_q <= Done;
              else state_q <= Load;
            end
          end
          Done: if (cpl_ready_i) state_q <= fault_q ? Halted : Idle;
          Halted: ;
          default: state_q <= Halted;
        endcase
        if (axi_rsp_i.b_valid && (state_q == CheckP || state_q == Check || state_q == Load || state_q == Plan)) begin
          status_q <= APU_DMA_PROTOCOL;
          fault_q <= 1;
          state_q <= Done;
        end
      end
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == Check |-> check_status_s2_w == apu_dma_write_check(ApuCfg, mapping_q, req_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      axi_req_o.aw_valid && !axi_rsp_i.aw_ready |=> axi_req_o.aw_valid && $stable(axi_req_o.aw));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      axi_req_o.w_valid && !axi_rsp_i.w_ready |=> axi_req_o.w_valid && $stable(axi_req_o.w));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && cpl_o.status == APU_DMA_OK |-> cpl_o.bytes == req_q.bytes && !fault_q);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      fault_q |-> !idle_o && !req_ready_o);
    `endif
  end
  logic unused_testmode;
  assign unused_testmode = testmode_i;
endmodule
