// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Interplay: AxiLiteTransport --> ApuControl ==> mailbox register file. See AGENTS-impl-interplays.md.
module g6lc_apu_control
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter type reg_req_t = apu_reg_req_t,
  parameter type reg_rsp_t = apu_reg_rsp_t
) (
  input logic clk_i,
  input logic rst_ni,
  input logic testmode_i,
  input reg_req_t req_i,
  output reg_rsp_t rsp_o,
  input logic [31:0] epoch_i,
  input logic [31:0] device_status_i,
  input apu_vq_state_t vq_state_i [APU_NUM_QUEUES],
  input logic [APU_NUM_QUEUES-1:0] queue_enable_i,
  input logic [APU_NUM_QUEUES-1:0] notify_pending_i,
  output logic [APU_NUM_QUEUES-1:0] notify_clear_o,
  input logic reset_req_i,
  output logic reset_ack_o,
  input logic [APU_NUM_QUEUES-1:0] queue_stop_req_i,
  output logic [APU_NUM_QUEUES-1:0] queue_stop_ack_o,
  input logic backend_reset_done_i,
  input logic [APU_NUM_QUEUES-1:0] backend_idle_i,
  input logic [31:0] last_used_qid_i,
  input logic [31:0] last_used_context_i,
  input logic [63:0] last_used_fence_i,
  input logic [31:0] last_used_len_i,
  output logic irq_o
);
  localparam int QidWidth = $clog2(APU_NUM_QUEUES);
  logic [31:0] queue_sel_q, epoch_q, snap_epoch_q;
  apu_vq_state_t snap_vq_q;
  logic [31:0] snap_cpl_qid_q, snap_context_q, snap_len_q;
  logic [63:0] snap_fence_q;
  logic [QidWidth-1:0] snap_qid_q;
  logic snap_valid_q, snap_valid, reset_seen_q;
  logic [APU_NUM_QUEUES-1:0] stop_seen_q;
  logic qsel_valid, write_fire;
  logic [QidWidth-1:0] qsel_idx;

  assign qsel_valid = queue_sel_q < APU_NUM_QUEUES;
  assign qsel_idx = qsel_valid ? queue_sel_q[QidWidth-1:0] : '0;
  assign snap_valid = snap_valid_q && snap_epoch_q == epoch_i &&
                      queue_enable_i[snap_qid_q] && !reset_req_i;

  // Decouple write error / write_fire from read-only snap_valid cone (< 12 FO4).
  logic wr_err_w, rd_err_w, addr_unaligned;
  logic [31:0] rd_data_w;
  assign addr_unaligned = (req_i.addr[1:0] != 2'b00);
  always_comb begin : p_wr_err
    wr_err_w = addr_unaligned || (req_i.wstrb != 4'hf);
    unique case (req_i.addr)
      64'(ACTRL_QUEUE_SEL):      wr_err_w |= (req_i.wdata >= APU_NUM_QUEUES);
      64'(ACTRL_SNAPSHOT):       wr_err_w |= (req_i.wdata != 32'd1) || !qsel_valid ||
                                             !queue_enable_i[qsel_idx] || reset_req_i;
      64'(ACTRL_NOTIFY_CLEAR):   wr_err_w |= ((req_i.wdata & ~32'(queue_enable_i)) != 32'd0) || reset_req_i;
      64'(ACTRL_RESET_ACK):      wr_err_w |= (req_i.wdata != 32'd1) || !reset_req_i;
      64'(ACTRL_QUEUE_STOP_ACK): wr_err_w |= ((req_i.wdata & ~32'(queue_stop_req_i)) != 32'd0);
      default:                   wr_err_w  = 1'b1;
    endcase
  end

  always_comb begin : p_rd_mux
    rd_data_w = '0;
    rd_err_w  = addr_unaligned;
    unique case (req_i.addr)
      64'(ACTRL_MAGIC):            rd_data_w = APU_CONTROL_MAGIC;
      64'(ACTRL_VERSION):          rd_data_w = 32'd1;
      64'(ACTRL_STATUS):           rd_data_w = {22'h0, snap_valid, backend_idle_i,
                                                queue_enable_i, notify_pending_i, queue_stop_req_i, reset_req_i};
      64'(ACTRL_EPOCH):            rd_data_w = epoch_i;
      64'(ACTRL_QUEUE_SEL):        rd_data_w = queue_sel_q;
      64'(ACTRL_SNAPSHOT):         rd_data_w = {31'h0, snap_valid};
      64'(ACTRL_DEVICE_STATUS):    rd_data_w = device_status_i;
      64'(ACTRL_SNAP_EPOCH):       rd_data_w = snap_epoch_q;
      64'(ACTRL_SNAP_NUM):         rd_data_w = {16'h0, snap_vq_q.num};
      64'(ACTRL_SNAP_DESC_LO):     rd_data_w = snap_vq_q.desc[31:0];
      64'(ACTRL_SNAP_DESC_HI):     rd_data_w = snap_vq_q.desc[63:32];
      64'(ACTRL_SNAP_AVAIL_LO):    rd_data_w = snap_vq_q.avail[31:0];
      64'(ACTRL_SNAP_AVAIL_HI):    rd_data_w = snap_vq_q.avail[63:32];
      64'(ACTRL_SNAP_USED_LO):     rd_data_w = snap_vq_q.used[31:0];
      64'(ACTRL_SNAP_USED_HI):     rd_data_w = snap_vq_q.used[63:32];
      64'(ACTRL_SNAP_CPL_QID):     rd_data_w = snap_cpl_qid_q;
      64'(ACTRL_SNAP_CPL_CONTEXT): rd_data_w = snap_context_q;
      64'(ACTRL_SNAP_CPL_FENCE_LO):rd_data_w = snap_fence_q[31:0];
      64'(ACTRL_SNAP_CPL_FENCE_HI):rd_data_w = snap_fence_q[63:32];
      64'(ACTRL_SNAP_CPL_LEN):     rd_data_w = snap_len_q;
      default:                     rd_err_w  = 1'b1;
    endcase
    if (req_i.addr >= 64'(ACTRL_SNAP_EPOCH)) rd_err_w |= !snap_valid;
  end

  assign write_fire = req_i.valid && req_i.write && !wr_err_w;
  assign reset_ack_o = reset_req_i && reset_seen_q && epoch_q == epoch_i &&
                       backend_reset_done_i && (&backend_idle_i);
  assign queue_stop_ack_o = queue_stop_req_i & stop_seen_q & backend_idle_i &
                            {APU_NUM_QUEUES{epoch_q == epoch_i}};
  assign notify_clear_o = (write_fire && (req_i.addr == 64'(ACTRL_NOTIFY_CLEAR)))
                          ? req_i.wdata[APU_NUM_QUEUES-1:0] : '0;
  assign irq_o = reset_req_i || (|queue_stop_req_i) || (|notify_pending_i);

  assign rsp_o.ready = req_i.valid;
  assign rsp_o.error = req_i.valid && (req_i.write ? wr_err_w : rd_err_w);
  assign rsp_o.rdata = (req_i.valid && !req_i.write && !rd_err_w) ? rd_data_w : '0;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      queue_sel_q <= '0;
      epoch_q <= '0;
      snap_epoch_q <= '0;
      snap_vq_q <= '0;
      snap_cpl_qid_q <= '0;
      snap_context_q <= '0;
      snap_fence_q <= '0;
      snap_len_q <= '0;
      snap_qid_q <= '0;
      snap_valid_q <= 1'b0;
      reset_seen_q <= 1'b0;
      stop_seen_q <= '0;
    end else begin
      epoch_q <= epoch_i;
      if (!reset_req_i || epoch_q != epoch_i) reset_seen_q <= 1'b0;
      stop_seen_q <= stop_seen_q & queue_stop_req_i & {APU_NUM_QUEUES{epoch_q == epoch_i}};
      if (!snap_valid) snap_valid_q <= 1'b0;
      if (write_fire) begin
        unique case (req_i.addr)
          64'(ACTRL_QUEUE_SEL): begin
            queue_sel_q <= req_i.wdata;
            snap_valid_q <= 1'b0;
          end
          64'(ACTRL_SNAPSHOT): begin
            snap_vq_q <= vq_state_i[qsel_idx];
            snap_qid_q <= qsel_idx;
            snap_epoch_q <= epoch_i;
            snap_cpl_qid_q <= last_used_qid_i;
            snap_context_q <= last_used_context_i;
            snap_fence_q <= last_used_fence_i;
            snap_len_q <= last_used_len_i;
            snap_valid_q <= 1'b1;
          end
          64'(ACTRL_RESET_ACK): reset_seen_q <= 1'b1;
          64'(ACTRL_QUEUE_STOP_ACK): stop_seen_q <=
              (stop_seen_q & queue_stop_req_i & {APU_NUM_QUEUES{epoch_q == epoch_i}}) |
              req_i.wdata[APU_NUM_QUEUES-1:0];
          default: ;
        endcase
      end
    end
  end

  logic unused_testmode;
  assign unused_testmode = testmode_i;
endmodule
