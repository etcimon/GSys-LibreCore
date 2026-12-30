// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// The vertex-elements bind that follows the fragment-shader bind. The
// body names elements handle 4. This does not draw.

// VertexElementsBind (veb): The vertex-elements bind that follows the fragment-shader bind.
module g6lc_apu_vgpu_veb
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_buf_t buf_i,
  input  apu_vgpu_fsb_t fsb_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_veb_cpl_t cpl_o,
  output apu_vgpu_veb_t veb_o,
  output logic [APU_VGPU_BUF_ADDRW-1:0] peek_addr_o,
  input  logic [31:0] peek_word_i
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign veb_o = '0;
    assign peek_addr_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|buf_i) |
                        (|fsb_i) | (|peek_word_i);
  end else begin : gen_on
    typedef enum logic [2:0] {
      Idle, ReadHdr, Decide, ReadBody, Commit, Done
    } state_e;

    state_e state_q;
    apu_vgpu_veb_cpl_t cpl_q;
    apu_vgpu_veb_t veb_q;
    logic [31:0] hdr_q, body_q;
    logic [31:0] base_q, commit_next_q;
    logic armed_q;
    logic [31:0] byte_at;

    assign byte_at = base_q + 32'd4;
    assign peek_addr_o = state_q == ReadHdr ? base_q[APU_VGPU_BUF_ADDRW-1:0] :
                         state_q == ReadBody ? byte_at[APU_VGPU_BUF_ADDRW-1:0] :
                         APU_VGPU_BUF_ADDRW'('0);
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vgpu_veb_cpl_t'('0);
    assign veb_o = veb_q;

    logic [31:0] c1_need;
    assign c1_need = fsb_i.next + 32'd4;
    logic [7:0] c2_cmd;
    assign c2_cmd = hdr_q[7:0];
    logic [7:0] c2_obj;
    assign c2_obj = hdr_q[15:8];
    logic [15:0] c2_nbody;
    assign c2_nbody = hdr_q[31:16];
    logic [31:0] c2_span;
    assign c2_span = (32'(c2_nbody) + 32'd1) << 2;
    logic [31:0] c2_endb;
    assign c2_endb = base_q + c2_span;

    wire ff_g1_w = (c2_cmd != APU_VIRGL_BIND_OBJECT || c2_obj != APU_VIRGL_OBJ_VERTEX_ELEMENTS) || (c2_nbody != 16'd1 || (c2_endb < base_q || c2_endb > buf_i.size));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q <= '0;
        veb_q <= '0;
        hdr_q <= '0;
        body_q <= '0;
        base_q <= '0;
        commit_next_q <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({(veb_q.valid), (!buf_i.valid || !fsb_i.valid), (fsb_i.next[1:0] != 2'b00 || (c1_need < fsb_i.next || c1_need > buf_i.size))})
            3'b1??: begin
            cpl_q.status <= APU_VGPU_VEB_FAULT;
            state_q <= Done;
          end
            3'b01?: begin
            cpl_q.status <= APU_VGPU_VEB_EMPTY;
            state_q <= Done;
          end
            3'b001: begin
            cpl_q.status <= APU_VGPU_VEB_FAULT;
            state_q <= Done;
          end
            default: begin
            base_q <= fsb_i.next;
            state_q <= ReadHdr;
          end
          endcase
        end
        ReadHdr: begin
          hdr_q <= peek_word_i;
          state_q <= Decide;
        end
        Decide: begin
          if (ff_g1_w) begin
            cpl_q.status <= APU_VGPU_VEB_FAULT;
            state_q <= Done;
          end else state_q <= ReadBody;
        end
        ReadBody: begin
          body_q <= peek_word_i;
          begin commit_next_q <= base_q + 32'd8; state_q <= Commit; end
        end
        Commit: begin
          if (body_q != APU_VIRGL_VE_HANDLE) begin
            cpl_q.status <= APU_VGPU_VEB_FAULT;
          end else begin
            veb_q.valid <= 1'b1;
            veb_q.handle <= body_q;
            veb_q.next <= commit_next_q;
            cpl_q.status <= APU_VGPU_VEB_OK;
          end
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
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> $stable(veb_o));
    `endif
  end
endmodule

// VertexElementsBind (veb) enable-0 fixture: The vertex-elements bind that follows the fragment-shader bind.
module g6lc_apu_vgpu_veb_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_buf_t buf_i,
  input  apu_vgpu_fsb_t fsb_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_veb_cpl_t cpl_o,
  output apu_vgpu_veb_t veb_o,
  output logic [APU_VGPU_BUF_ADDRW-1:0] peek_addr_o,
  input  logic [31:0] peek_word_i
);
  g6lc_apu_vgpu_veb #(.Enable(Enable)) i_dut (.*);
endmodule
