// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Private word sequencer for the checkpoint engine's existing RAM/store seams.
// Offers and accepted responses retain ownership through abort at the caller.
module g6lc_storamic_checkpoint_io #(
  parameter logic [7:0] Source = 8'hFE,
  parameter int unsigned SeqWidth = 32,
  parameter int unsigned EpochWidth = 8
) (
  input logic clk_i,
  input logic rst_ni,
  input logic [31:0] reset_generation_i,
  input logic command_i,
  output logic ready_o,
  input logic ram_i,
  input logic flush_i,
  input logic write_i,
  input logic [63:0] addr_i, data_i,
  output logic response_o,
  input logic response_ready_i,
  output logic [63:0] data_o,
  output logic error_o,
  output logic exhausted_o,
  output logic stale_event_o,
  output logic mem_req_o,
  input logic mem_gnt_i,
  output logic mem_we_o,
  output logic [63:0] mem_addr_o, mem_wdata_o,
  output logic [7:0] mem_be_o,
  output g6lc_storamic_pkg::txn_id_t mem_tag_o,
  input logic mem_rvalid_i,
  input logic [63:0] mem_rdata_i,
  input logic mem_error_i,
  input g6lc_storamic_pkg::txn_id_t mem_tag_i,
  output logic st_req_o,
  input logic st_gnt_i,
  output logic st_we_o,
  output logic [63:0] st_addr_o, st_wdata_o,
  output logic [7:0] st_be_o,
  input logic st_rvalid_i,
  input logic [63:0] st_rdata_i,
  input logic st_error_i,
  output logic st_flush_req_o,
  input logic st_flush_ack_i, st_flush_error_i
);
  import g6lc_storamic_pkg::*;
  localparam int unsigned CW = SeqWidth + EpochWidth;
  typedef enum logic [2:0] {IIdle, IRamOffer, IRamWait, IStoreOffer, IStoreWait,
                            IFlush, IResponse} state_e;
  state_e state_q;
  logic write_q, error_q, exhausted_q;
  logic [63:0] addr_q, data_q, response_q;
  logic [31:0] namespace_q;
  logic [CW-1:0] count_q;
  txn_id_t tag_q;
  logic renew, bad_namespace;

  // 16-bit chunked magnitude compare on 32-bit reset_generation_i vs namespace_q (<6 FO4).
  wire ns_hi_gt = (reset_generation_i[31:16] >  namespace_q[31:16]);
  wire ns_hi_lt = (reset_generation_i[31:16] <  namespace_q[31:16]);
  wire ns_hi_eq = (reset_generation_i[31:16] == namespace_q[31:16]);
  wire ns_lo_gt = (reset_generation_i[15:0]  >  namespace_q[15:0]);
  wire ns_lo_lt = (reset_generation_i[15:0]  <  namespace_q[15:0]);
  assign renew         = ns_hi_gt || (ns_hi_eq && ns_lo_gt);
  assign bad_namespace = ns_hi_lt || (ns_hi_eq && ns_lo_lt);

  assign ready_o        = (state_q == IIdle);
  assign response_o     = (state_q == IResponse);
  assign data_o         = response_q;
  assign error_o        = error_q;
  assign exhausted_o    = bad_namespace || (exhausted_q && !renew);
  assign mem_req_o      = (state_q == IRamOffer);
  assign mem_we_o       = write_q;
  assign mem_addr_o     = addr_q;
  assign mem_wdata_o    = data_q;
  assign mem_be_o       = '1;
  assign mem_tag_o      = tag_q;
  assign st_req_o       = (state_q == IStoreOffer);
  assign st_we_o        = write_q;
  assign st_addr_o     = addr_q;
  assign st_wdata_o    = data_q;
  assign st_be_o       = '1;
  assign st_flush_req_o = (state_q == IFlush);

  // pragma translate_off
  initial begin
    if (SeqWidth == 0 || SeqWidth > 32 || EpochWidth == 0 || EpochWidth > 8)
      $fatal(1, "STORAMIC_CHECKPOINT_IO_PARAM");
  end
  // pragma translate_on

  // Byte-segmented count increment with 16-bit chunked carry (<8 FO4 even at CW=40).
  localparam int unsigned CNT_LO_W = (CW > 20) ? 20 : CW;
  wire [CNT_LO_W:0] cnt_lo_sum = {1'b0, count_q[CNT_LO_W-1:0]} + 1'b1;
  logic [CW-1:0] count_inc_w;
  if (CW > 20) begin : gen_cnt_hi
    assign count_inc_w = {count_q[CW-1:20] + (CW-20)'(cnt_lo_sum[20]), cnt_lo_sum[19:0]};
  end else begin : gen_cnt_lo_only
    assign count_inc_w = cnt_lo_sum[CW-1:0];
  end

  wire count_max_w  = &count_q;
  wire idle_cmd_w   = (state_q == IIdle) && command_i;
  wire ram_cmd_ok_w = idle_cmd_w && ram_i && !flush_i && !(bad_namespace || (exhausted_q && !renew));

  wire tag_rg_eq = (mem_tag_i.reset_generation[15:0]  == tag_q.reset_generation[15:0]) &&
                   (mem_tag_i.reset_generation[31:16] == tag_q.reset_generation[31:16]);
  wire tag_sq_eq = (mem_tag_i.seq[15:0]  == tag_q.seq[15:0]) &&
                   (mem_tag_i.seq[31:16] == tag_q.seq[31:16]);
  wire tag_id_eq = (mem_tag_i.axi_id == tag_q.axi_id);
  wire tag_lo_eq = ({mem_tag_i.epoch, mem_tag_i.source, mem_tag_i.beat} ==
                    {tag_q.epoch, tag_q.source, tag_q.beat});
  wire tag_match_w = tag_rg_eq && tag_sq_eq && tag_id_eq && tag_lo_eq;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_io_ns
    if (!rst_ni)                          namespace_q <= '0;
    else if ((state_q == IIdle) && renew) namespace_q <= reset_generation_i;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_io_cnt
    if (!rst_ni) begin
      count_q     <= '0;
      exhausted_q <= 1'b0;
    end else if (state_q == IIdle) begin
      if (renew) begin
        count_q     <= ram_cmd_ok_w ? CW'(1) : '0;
        exhausted_q <= 1'b0;
      end else if (ram_cmd_ok_w) begin
        if (count_max_w) exhausted_q <= 1'b1;
        else             count_q     <= count_inc_w;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_io_tag
    if (!rst_ni) begin
      tag_q <= '0;
    end else if (ram_cmd_ok_w) begin
      tag_q                  <= '0;
      tag_q.reset_generation <= reset_generation_i;
      tag_q.source           <= Source;
      tag_q.axi_id           <= 16'hFFFF;
      tag_q.seq              <= renew ? '0 : 32'(count_q[SeqWidth-1:0]);
      tag_q.epoch            <= renew ? '0 : 8'(count_q[CW-1:SeqWidth]);
    end
  end

  // H-PT1 + A146: isolate 64-bit addr_q, data_q, response_q into byte-sliced flops.
  wire rsp_clr_w = idle_cmd_w ||
                   ((state_q == IRamWait)   && mem_rvalid_i && tag_match_w && mem_error_i) ||
                   ((state_q == IStoreWait) && st_rvalid_i  && st_error_i);
  wire rsp_mem_w = (state_q == IRamWait)   && mem_rvalid_i && tag_match_w && !mem_error_i;
  wire rsp_st_w  = (state_q == IStoreWait) && st_rvalid_i  && !st_error_i;

  for (genvar b = 0; b < 8; b++) begin : gen_io_bytes
    logic ic_b, rc_b, rm_b, rs_b;
    assign ic_b = idle_cmd_w;
    assign rc_b = rsp_clr_w;
    assign rm_b = rsp_mem_w;
    assign rs_b = rsp_st_w;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ad_b
      if (!rst_ni) begin
        addr_q[b*8 +: 8] <= '0;
        data_q[b*8 +: 8] <= '0;
      end else if (ic_b) begin
        addr_q[b*8 +: 8] <= addr_i[b*8 +: 8];
        data_q[b*8 +: 8] <= data_i[b*8 +: 8];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_b
      if (!rst_ni)   response_q[b*8 +: 8] <= '0;
      else if (rc_b) response_q[b*8 +: 8] <= '0;
      else if (rm_b) response_q[b*8 +: 8] <= mem_rdata_i[b*8 +: 8];
      else if (rs_b) response_q[b*8 +: 8] <= st_rdata_i[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_io_fsm
    if (!rst_ni) begin
      state_q       <= IIdle;
      write_q       <= 1'b0;
      error_q       <= 1'b0;
      stale_event_o <= 1'b0;
    end else begin
      stale_event_o <= 1'b0;
      unique case (state_q)
        IIdle: if (command_i) begin
          write_q <= write_i;
          error_q <= 1'b0;
          if ((ram_i && flush_i) ||
              (ram_i && (bad_namespace || (exhausted_q && !renew)))) begin
            error_q <= 1'b1; state_q <= IResponse;
          end else if (ram_i) begin
            state_q <= IRamOffer;
          end else state_q <= flush_i ? IFlush : IStoreOffer;
        end
        IRamOffer: if (mem_gnt_i) state_q <= IRamWait;
        IRamWait: if (mem_rvalid_i) begin
          if (tag_match_w) begin
            error_q <= mem_error_i; state_q <= IResponse;
          end else stale_event_o <= 1'b1;
        end
        IStoreOffer: if (st_gnt_i) state_q <= IStoreWait;
        IStoreWait: if (st_rvalid_i) begin
          error_q <= st_error_i; state_q <= IResponse;
        end
        IFlush: if (st_flush_ack_i) begin
          error_q <= st_flush_error_i; state_q <= IResponse;
        end
        IResponse: if (response_ready_i) state_q <= IIdle;
        default: begin error_q <= 1'b1; state_q <= IResponse; end
      endcase
    end
  end
endmodule
