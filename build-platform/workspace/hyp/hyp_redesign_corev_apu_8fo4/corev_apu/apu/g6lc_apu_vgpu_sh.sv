// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// The shader create that follows the decoded surface. The command is
// CREATE_OBJECT of a shader: handle, stage, text length, token bound,
// and a zero stream-out count. The TGSI text stays in the execbuffer.
// One dword of that text is recorded so its start is known. This is
// not a draw.

// VertexShaderCreate (sh): The shader create that follows that surface. Default-off. The TGSI text stays in the buffer.
module g6lc_apu_vgpu_sh
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_buf_t buf_i,
  input  apu_vgpu_dec_t dec_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_sh_cpl_t cpl_o,
  output apu_vgpu_sh_t sh_o,
  output logic [APU_VGPU_BUF_ADDRW-1:0] peek_addr_o,
  input  logic [31:0] peek_word_i
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign sh_o = '0;
    assign peek_addr_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|buf_i) |
                        (|dec_i) | (|peek_word_i);
  end else begin : gen_on
    typedef enum logic [2:0] {
      Idle, ReadHdr, Decide, ReadBody, Commit, Done
    } state_e;

    state_e state_q;
    apu_vgpu_sh_cpl_t cpl_q;
    apu_vgpu_sh_t sh_q;
    logic [31:0] hdr_q, body_q [0:4], text_q;
    logic [2:0] idx_q;
    logic [15:0] nbody_q;
    logic [31:0] base_q;
    logic armed_q;
    logic [31:0] byte_at;

    logic [APU_VGPU_BUF_ADDRW-1:0] peek_ptr_q;
    assign byte_at = '0;
    assign peek_addr_o = (state_q == ReadHdr || state_q == ReadBody) ? peek_ptr_q : APU_VGPU_BUF_ADDRW'('0);
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = state_q == Done;
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vgpu_sh_cpl_t'('0);
    assign sh_o = sh_q;

    logic [31:0] c1_need;
    assign c1_need = dec_i.next + 32'd4;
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
    logic [31:0] c3_dwords;
    assign c3_dwords = (body_q[2] + 32'd3) >> 2;
    logic [31:0] c3_words;
    assign c3_words = 32'd5 + c3_dwords;
    logic [31:0] c3_span;
    assign c3_span = (32'(nbody_q) + 32'd1) << 2;

    wire ff_g1_w = (c2_cmd != APU_VIRGL_CREATE_OBJECT || c2_obj != APU_VIRGL_OBJ_SHADER) || (c2_nbody < 16'd6 || (c2_endb < base_q || c2_endb > buf_i.size));
    wire ff_g2_w = (body_q[0] == 32'h0 || (body_q[1] > 32'(APU_VIRGL_SHADER_FRAGMENT) || body_q[2] == 32'h0)) || (body_q[2] > APU_VGPU_SUB_MAX || (body_q[4] != 32'h0 || c3_words != 32'(nbody_q)));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q <= '0;
        sh_q <= '0;
        hdr_q <= '0;
        body_q <= '{default: '0};
        text_q <= '0;
        idx_q <= '0;
        nbody_q <= '0;
        base_q <= '0;
        peek_ptr_q <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          unique casez ({(sh_q.valid), (!buf_i.valid || !dec_i.valid), ((!dec_i.surface || dec_i.next[1:0] != 2'b00) || (c1_need < dec_i.next || c1_need > buf_i.size))})
            3'b1??: begin
            cpl_q.status <= APU_VGPU_SH_FAULT;
            state_q <= Done;
          end
            3'b01?: begin
            cpl_q.status <= APU_VGPU_SH_EMPTY;
            state_q <= Done;
          end
            3'b001: begin
            cpl_q.status <= APU_VGPU_SH_FAULT;
            state_q <= Done;
          end
            default: begin
            base_q <= dec_i.next;
            peek_ptr_q <= APU_VGPU_BUF_ADDRW'(dec_i.next);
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
            cpl_q.status <= APU_VGPU_SH_FAULT;
            state_q <= Done;
          end else begin
            nbody_q <= c2_nbody;
            idx_q <= '0;
            peek_ptr_q <= base_q[APU_VGPU_BUF_ADDRW-1:0] + APU_VGPU_BUF_ADDRW'(4);
            state_q <= ReadBody;
          end
        end
        ReadBody: begin
          if (idx_q < 3'd5) body_q[idx_q] <= peek_word_i;
          else text_q <= peek_word_i;
          if (idx_q == 3'd5) state_q <= Commit;
          else begin idx_q <= idx_q + 3'd1; peek_ptr_q <= peek_ptr_q + APU_VGPU_BUF_ADDRW'(4); end
        end
        Commit: begin
          if (ff_g2_w) begin
            cpl_q.status <= APU_VGPU_SH_FAULT;
          end else begin
            sh_q.valid <= 1'b1;
            sh_q.handle <= body_q[0];
            sh_q.stage <= body_q[1][7:0];
            sh_q.offlen <= body_q[2];
            sh_q.tokens <= body_q[3];
            sh_q.text0 <= text_q;
            sh_q.text_at <= base_q + 32'd24;
            sh_q.next <= base_q + c3_span;
            cpl_q.status <= APU_VGPU_SH_OK;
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
      cpl_valid_o && !cpl_ready_i |=> $stable(sh_o));
    `endif
  end
endmodule

// VertexShaderCreate (sh) enable-0 fixture: The shader create that follows that surface.
module g6lc_apu_vgpu_sh_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_buf_t buf_i,
  input  apu_vgpu_dec_t dec_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_sh_cpl_t cpl_o,
  output apu_vgpu_sh_t sh_o,
  output logic [APU_VGPU_BUF_ADDRW-1:0] peek_addr_o,
  input  logic [31:0] peek_word_i
);
  g6lc_apu_vgpu_sh #(.Enable(Enable)) i_dut (.*);
endmodule
