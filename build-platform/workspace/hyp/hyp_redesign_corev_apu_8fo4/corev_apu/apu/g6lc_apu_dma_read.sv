// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Interplay: ScatterGather/ApuMem --> DmaRead ==> AXI read beats. See AGENTS-impl-interplays.md.
module g6lc_apu_dma_read
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter type axi_req_t = apu_dma_axi_req_t,
  parameter type axi_rsp_t = apu_dma_axi_resp_t
) (
  input logic clk_i,
  input logic rst_ni,
  input logic testmode_i,
  input logic enable_i,
  input logic cancel_i,
  input logic req_valid_i,
  output logic req_ready_o,
  input apu_dma_read_req_t req_i,
  input apu_dma_mapping_t mapping_i,
  output logic data_valid_o,
  input logic data_ready_i,
  output apu_dma_read_data_t data_o,
  output logic cpl_valid_o,
  input logic cpl_ready_i,
  output apu_dma_read_cpl_t cpl_o,
  output logic idle_o,
  output logic bus_fault_o,
  output axi_req_t axi_req_o,
  input axi_rsp_t axi_rsp_i
);
  `ifndef SYNTHESIS
  initial begin
    assert (apu_cfg_legal(ApuCfg)) else $fatal(1, "APU DMA: invalid configuration");
    assert ($bits(axi_req_o.ar.addr) == 64 && $bits(axi_rsp_i.r.data) == 64)
      else $fatal(1, "APU DMA: requires 64-bit AXI address and data");
  end
  `endif

  if (!ApuCfg.Enable || !ApuCfg.DmaReadEn) begin : gen_off
    assign req_ready_o = 1'b0;
    assign data_valid_o = 1'b0;
    assign data_o = '0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign idle_o = 1'b1;
    assign bus_fault_o = 1'b0;
    assign axi_req_o = '0;
  end else begin : gen_on
    typedef enum logic [3:0] {Idle, CheckP, Check, Plan, Address, Read, Finish, Done, Halted} state_e;
    state_e state_q;
    apu_dma_read_req_t req_q;
    apu_dma_mapping_t mapping_q;
    apu_dma_status_e status_q, check_status, check_status_q;
    logic [63:0] cursor_q;
    logic [31:0] remaining_q, delivered_q;
    logic [8:0] beats_q;
    logic [7:0] ar_len_q;
    logic [2:0] ar_size_q;
    logic [3:0] step_q;
    logic data_valid_q, fault_q, kill;
    logic [3:0] data_bytes_q;
    apu_dma_read_data_t data_q;
    logic [31:0] plan_beats;
    logic [2:0] plan_size;
    logic [3:0] plan_step;
    logic [12:0] page_bytes;
    logic r_fire, r_bad_frame, r_bad_resp;

    assign kill = cancel_i || !enable_i;
    assign req_ready_o = state_q == Idle && !kill && !axi_rsp_i.r_valid && rst_ni;
    assign idle_o = state_q == Idle && !axi_rsp_i.r_valid;
    assign bus_fault_o = fault_q;
    assign data_valid_o = data_valid_q;
    assign data_o = data_valid_q ? data_q : apu_dma_read_data_t'('0);
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? apu_dma_read_cpl_t'{status: status_q,
      resource_id: req_q.resource_id, context_id: req_q.context_id, epoch: req_q.epoch,
      bytes: delivered_q, tag: req_q.tag} : apu_dma_read_cpl_t'('0);
    assign check_status = apu_dma_read_check(ApuCfg, mapping_q, req_q);
    assign page_bytes = 13'd4096 - {1'b0, cursor_q[11:0]};
    assign r_fire = axi_rsp_i.r_valid && axi_req_o.r_ready && state_q == Read;
    assign r_bad_frame = axi_rsp_i.r.id != 0 || axi_rsp_i.r.last != (beats_q == 1);
    assign r_bad_resp = axi_rsp_i.r.resp != axi_pkg::RESP_OKAY;

    // S-CH (H-RL3): Saturate burst-beat planning to 10-bit page-beat envelope
    // (page <= 512 beats) and evaluate min(rem, cfg, page) in parallel!
    localparam logic [9:0] CFG_MAX_B = (ApuCfg.DmaReadBurstBeats > 512)
                                       ? 10'd512 : 10'(ApuCfg.DmaReadBurstBeats);
    wire [9:0] pg_beats_w  = 10'd512 - {1'b0, cursor_q[11:3]};
    wire [9:0] rem_beats_w = (|remaining_q[31:13]) ? 10'd512 : remaining_q[12:3];
    wire [9:0] cap_beats_w = (CFG_MAX_B < pg_beats_w) ? CFG_MAX_B : pg_beats_w;
    wire [9:0] min_beats_w = (rem_beats_w < cap_beats_w) ? rem_beats_w : cap_beats_w;
    wire       rem_ge8_w   = (|remaining_q[31:3]);
    wire       rem_ge4_w   = (|remaining_q[31:2]);
    wire       rem_ge2_w   = (|remaining_q[31:1]);

    always_comb begin
      plan_beats = 32'd1;
      plan_size  = 3'd0;
      plan_step  = 4'd1;
      if ((cursor_q[2:0] == 3'd0) && rem_ge8_w) begin
        plan_size  = 3'd3;
        plan_step  = 4'd8;
        plan_beats = {22'd0, min_beats_w};
      end else if ((cursor_q[1:0] == 2'd0) && rem_ge4_w) begin
        plan_size  = 3'd2;
        plan_step  = 4'd4;
      end else if (!cursor_q[0] && rem_ge2_w) begin
        plan_size  = 3'd1;
        plan_step  = 4'd2;
      end
    end

    always_comb begin
      axi_req_o = '0;
      if (state_q == Address) begin
        axi_req_o.ar_valid = 1'b1;
        axi_req_o.ar.addr = cursor_q;
        axi_req_o.ar.len = ar_len_q;
        axi_req_o.ar.size = ar_size_q;
        axi_req_o.ar.burst = axi_pkg::BURST_INCR;
      end
      if (state_q == Read)
        axi_req_o.r_ready = status_q != APU_DMA_OK || kill || !data_valid_q || data_ready_i;
      if (fault_q) axi_req_o.r_ready = 1'b1;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        req_q <= '0;
        mapping_q <= '0;
        status_q <= APU_DMA_OK;
        check_status_q <= APU_DMA_OK;
        cursor_q <= '0;
        remaining_q <= '0;
        delivered_q <= '0;
        beats_q <= '0;
        ar_len_q <= '0;
        ar_size_q <= '0;
        step_q <= '0;
        data_valid_q <= 1'b0;
        data_q <= '0;
        data_bytes_q <= '0;
        fault_q <= 1'b0;
      end else begin
        if (data_valid_q && data_ready_i) begin
          data_valid_q <= 1'b0;
          delivered_q <= delivered_q + 32'(data_bytes_q);
        end
        if (kill && status_q == APU_DMA_OK && state_q != Idle &&
            state_q != Done && state_q != Halted) status_q <= APU_DMA_CANCELLED;
        unique case (state_q)
          Idle: begin
            if (axi_rsp_i.r_valid) begin
              fault_q <= 1'b1;
              state_q <= Halted;
            end else if (req_valid_i && req_ready_o) begin
              req_q <= req_i;
              mapping_q <= mapping_i;
              delivered_q <= '0;
              status_q <= APU_DMA_OK;
              state_q <= CheckP;
            end
          end
          CheckP: begin
            check_status_q <= check_status;
            cursor_q       <= mapping_q.base + req_q.offset;
            remaining_q    <= req_q.bytes;
            state_q        <= kill ? Finish : Check;
            if (axi_rsp_i.r_valid) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q  <= 1'b1;
              state_q  <= Finish;
            end
          end
          Check: begin
            if (kill) state_q <= Finish;
            else if (check_status_q != APU_DMA_OK) begin
              status_q <= check_status_q;
              state_q <= Finish;
            end else begin
              state_q <= Plan;
            end
            if (axi_rsp_i.r_valid) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1'b1;
              state_q <= Finish;
            end
          end
          Plan: begin
            if (kill || status_q != APU_DMA_OK) state_q <= Finish;
            else begin
              ar_len_q <= 8'(plan_beats - 1);
              ar_size_q <= plan_size;
              step_q <= plan_step;
              beats_q <= 9'(plan_beats);
              state_q <= Address;
            end
            if (axi_rsp_i.r_valid) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1'b1;
              state_q <= Finish;
            end
          end
          Address: begin
            if (axi_rsp_i.ar_ready) state_q <= Read;
            if (axi_rsp_i.r_valid && !axi_rsp_i.ar_ready) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1'b1;
            end
          end
          Read: if (r_fire) begin
            if (r_bad_frame) begin
              status_q <= APU_DMA_PROTOCOL;
              fault_q <= 1'b1;
              state_q <= Finish;
            end else begin
              cursor_q <= cursor_q + 64'(step_q);
              remaining_q <= remaining_q - 32'(step_q);
              beats_q <= beats_q - 9'd1;
              if (r_bad_resp && status_q == APU_DMA_OK) status_q <= APU_DMA_BUS_ERROR;
              if (!kill && status_q == APU_DMA_OK && !r_bad_resp) begin
                data_q.data <= (axi_rsp_i.r.data >> (32'(cursor_q[2:0]) * 8)) &
                               (64'hffff_ffff_ffff_ffff >> ((8 - 32'(step_q)) * 8));
                data_q.keep <= 8'hff >> (8 - 32'(step_q));
                data_q.offset <= req_q.bytes - remaining_q;
                data_q.last <= remaining_q == 32'(step_q);
                data_bytes_q <= step_q;
                data_valid_q <= 1'b1;
              end
              if (beats_q == 1) begin
                if (kill || status_q != APU_DMA_OK || r_bad_resp || remaining_q == 32'(step_q))
                  state_q <= Finish;
                else state_q <= Plan;
              end
            end
          end
          Finish: if (!data_valid_q || data_ready_i) state_q <= Done;
          Done: if (cpl_ready_i) state_q <= fault_q ? Halted : Idle;
          Halted: ;
          default: state_q <= Halted;
        endcase
      end
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      axi_req_o.ar_valid && !axi_rsp_i.ar_ready |=> axi_req_o.ar_valid && $stable(axi_req_o.ar));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      data_valid_o && !data_ready_i |=> data_valid_o && $stable(data_o));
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
