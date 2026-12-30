// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One SUBMIT_3D three-descriptor chain. Descriptor 0 is the 32-byte
// virtio_gpu_cmd_submit header, descriptor 1 names the execbuffer, and
// descriptor 2 is the writable response. The header is read from guest
// memory. This unit does not read the execbuffer or write the response.
// A second submit does not replace the first. This is not a draw.

// Submit3dChain (sub): One SUBMIT_3D three-descriptor chain. Default-off. Reads the 32-byte header only. Not the execbuffer and not a draw.
module g6lc_apu_vgpu_sub
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_vgpu_sub_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_sub_t sub_o,
  output logic rd_valid_o,
  input  logic rd_ready_i,
  output logic [63:0] rd_addr_o,
  output logic [31:0] rd_len_o,
  input  logic rd_rsp_valid_i,
  output logic rd_rsp_ready_o,
  input  logic rd_rsp_ok_i,
  input  logic [63:0] rd_rsp_addr_i,
  input  logic [31:0] rd_rsp_len_i,
  input  logic [APU_VGPU_BEAT_BYTES*8-1:0] rd_rsp_data_i
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign sub_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|req_i) | (|rd_rsp_addr_i) |
                        (|rd_rsp_len_i) | (|rd_rsp_data_i);
  end else begin : gen_on
    typedef enum logic [1:0] { Idle, Issue, WaitRsp, Done } state_e;
    state_e state_q;
    apu_vgpu_cpl_t cpl_q;
    apu_vgpu_sub_t sub_q;
    logic armed_q;
    logic [63:0] addr_q, buf_addr_q, rsp_addr_q;
    logic [31:0] buf_len_q;

    function automatic logic range_ok(input logic [63:0] addr, input logic [31:0] len);
      logic [32:0] lo_sum;
      lo_sum = {1'b0, addr[31:0]} + {1'b0, len};
      range_ok = ((addr[63:32] != 32'h0) || (addr[31:0] != 32'h0)) && (addr[1:0] == 2'b00) &&
                 (len != 32'h0) && !((addr[63:32] == 32'hffff_ffff) && lo_sum[32]);
    endfunction

    assign sub_o          = sub_q;
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_cpl_t'('0);
    assign rd_valid_o     = (state_q == Issue);
    assign rd_addr_o      = addr_q;
    assign rd_len_o       = VGPU_SUBMIT_BYTES;
    assign rd_rsp_ready_o = (state_q == WaitRsp);

    wire r0_ok = range_ok(req_i.d0.addr, req_i.d0.len);
    wire r1_ok = range_ok(req_i.d1.addr, req_i.d1.len);
    wire r2_ok = range_ok(req_i.d2.addr, req_i.d2.len);
    wire shape_ok_w = ((req_i.d0.flags == VIRTQ_DESC_F_NEXT && req_i.d0.next == 16'd1) &&
                       (req_i.d0.len == VGPU_SUBMIT_BYTES && req_i.d1.flags == VIRTQ_DESC_F_NEXT)) &&
                      (((req_i.d1.next == 16'd2 && req_i.d1.len != 32'h0) &&
                        (req_i.d1.len <= APU_VGPU_SUB_MAX && req_i.d2.flags == VIRTQ_DESC_F_WRITE)) &&
                       ((req_i.d2.next == 16'd0 && req_i.d2.len == VGPU_RESP_HDR_BYTES) &&
                        (r0_ok && (r1_ok && r2_ok))));
    wire do_read_w  = shape_ok_w && !sub_q.valid;

    wire bus_bad_w = !rd_rsp_ok_i ||
                     ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                     (rd_rsp_len_i != VGPU_SUBMIT_BYTES);
    wire hdr_ok_w  = ((rd_rsp_data_i[31:0] == VGPU_CMD_SUBMIT_3D) && (rd_rsp_data_i[63:33] == 31'h0)) &&
                     ((rd_rsp_data_i[191:160] == 32'h0) && ((rd_rsp_data_i[255:224] == 32'h0) && (rd_rsp_data_i[223:192] == buf_len_q)));
    wire wait_commit_w = !bus_bad_w && hdr_ok_w;
    wire [7:0] wc_rep_w;
    for (genvar gw = 0; gw < 8; gw++) begin : g_wc
      assign wc_rep_w[gw] = wait_commit_w;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q    <= Idle;
        cpl_q      <= '0;
        sub_q      <= '0;
        armed_q    <= 1'b0;
        addr_q     <= '0;
        buf_addr_q <= '0;
        rsp_addr_q <= '0;
        buf_len_q  <= '0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          if (!do_read_w) begin
            cpl_q           <= '0;
            cpl_q.resp_type <= !shape_ok_w ? VGPU_RESP_ERR_INVALID_PARAMETER : VGPU_RESP_ERR_UNSPEC;
            state_q         <= Done;
          end else begin
            addr_q     <= req_i.d0.addr;
            buf_len_q  <= req_i.d1.len;
            buf_addr_q <= req_i.d1.addr;
            rsp_addr_q <= req_i.d2.addr;
            state_q    <= Issue;
          end
        end
        Issue: if (rd_ready_i) state_q <= WaitRsp;
        WaitRsp: if (rd_rsp_valid_i) begin
          if (bus_bad_w) begin
            cpl_q           <= '0;
            cpl_q.resp_type <= VGPU_RESP_ERR_UNSPEC;
          end else begin
            cpl_q           <= '0;
            cpl_q.ctx_id    <= rd_rsp_data_i[159:128];
            cpl_q.flags     <= rd_rsp_data_i[32] ? VGPU_FLAG_FENCE : 32'h0;
            cpl_q.fence_id  <= rd_rsp_data_i[32] ? rd_rsp_data_i[127:64] : 64'h0;
            cpl_q.resp_type <= hdr_ok_w ? VGPU_RESP_OK_NODATA : VGPU_RESP_ERR_INVALID_PARAMETER;
          end
          if (wc_rep_w[0]) begin
            sub_q.valid    <= 1'b1;
            sub_q.ctx_id   <= rd_rsp_data_i[159:128];
            sub_q.size     <= buf_len_q;
          end
          if (wc_rep_w[1]) sub_q.buf_addr[31:0]  <= buf_addr_q[31:0];
          if (wc_rep_w[2]) sub_q.buf_addr[63:32] <= buf_addr_q[63:32];
          if (wc_rep_w[3]) sub_q.rsp_addr[31:0]  <= rsp_addr_q[31:0];
          if (wc_rep_w[4]) sub_q.rsp_addr[63:32] <= rsp_addr_q[63:32];
          state_q <= Done;
        end
        Done: begin
          if (!armed_q) armed_q <= 1'b1;
          else if (cpl_ready_i) begin
            armed_q <= 1'b0;
            state_q <= Idle;
          end
        end
        default: state_q <= Idle;
      endcase
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o |-> !req_ready_o);
    `endif
  end
endmodule

// Submit3dChain (sub) enable-0 fixture: One SUBMIT_3D three-descriptor chain. Default-off. Reads the.
module g6lc_apu_vgpu_sub_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_vgpu_sub_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_sub_t sub_o,
  output logic rd_valid_o,
  input  logic rd_ready_i,
  output logic [63:0] rd_addr_o,
  output logic [31:0] rd_len_o,
  input  logic rd_rsp_valid_i,
  output logic rd_rsp_ready_o,
  input  logic rd_rsp_ok_i,
  input  logic [63:0] rd_rsp_addr_i,
  input  logic [31:0] rd_rsp_len_i,
  input  logic [APU_VGPU_BEAT_BYTES*8-1:0] rd_rsp_data_i
);
  g6lc_apu_vgpu_sub #(.Enable(Enable)) i_dut (.*);
endmodule
