// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One TRANSFER_TO_HOST_2D of a stored backing entry. The 56-byte
// little-endian word names the whole resource: x, y, and offset are 0
// and the rectangle matches the resource. The read uses the stored
// address and length. One response stores one 32-byte beat in that
// resource and nowhere else.
// A mismatched response does not commit. This does not write guest
// memory, attach a second entry, or follow a descriptor chain.

// BackingIntoResource (xfer): One read of that stored entry into the resource. Default-off. Not a guest write and not a descriptor chain.
module g6lc_apu_vgpu_xfer
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_res_t slot0_i,
  input  apu_vgpu_res_t slot1_i,
  input  apu_vgpu_back_t back0_i,
  input  apu_vgpu_back_t back1_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [447:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_img_t img0_o,
  output apu_vgpu_img_t img1_o,
  input  logic peek_slot_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] peek_addr_i,
  output logic [31:0] peek_word_o,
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
    assign img0_o = '0;
    assign img1_o = '0;
    assign peek_word_o = '0;
    assign rd_valid_o = 1'b0;
    assign rd_addr_o = '0;
    assign rd_len_o = '0;
    assign rd_rsp_ready_o = 1'b0;
    logic unused_cmd;
    assign unused_cmd = clk_i | rst_ni | req_valid_i | cpl_ready_i | rd_ready_i |
                        rd_rsp_valid_i | rd_rsp_ok_i | (|cmd_i) | (|slot0_i) |
                        (|slot1_i) | (|back0_i) | (|back1_i) | (|rd_rsp_addr_i) |
                        (|rd_rsp_len_i) | (|rd_rsp_data_i) | peek_slot_i |
                        (|peek_addr_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Mul, Check, Issue, WaitRsp, Done } state_e;
    state_e state_q;
    apu_vgpu_cpl_t cpl_q, hold_q;
    apu_vgpu_img_t img_q [0:1];
    logic [7:0] mem0_q [0:APU_VGPU_BEAT_BYTES-1];
    logic [7:0] mem1_q [0:APU_VGPU_BEAT_BYTES-1];
    logic armed_q, which_q;
    logic [31:0] rid_q, len_q;
    logic [63:0] addr_q;

    logic [31:0] flags_q, ctx_id_q, width_q, height_q, rw_q, rh_q, blen_q, b_rid_q;
    logic [63:0] fence_id_q, baddr_q, mc_a_q;
    logic [31:0] mc_b_q, need_lo_q, need_hi_q;
    logic hdr_bad_q, hit0_q, hit1_q, bvalid_q;

    assign img0_o         = img_q[0];
    assign img1_o         = img_q[1];
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_cpl_t'('0);
    assign rd_valid_o     = (state_q == Issue);
    assign rd_addr_o      = addr_q;
    assign rd_len_o       = len_q;
    assign rd_rsp_ready_o = (state_q == WaitRsp);

    // `mem0`/`mem1` are only ever written at indices 0..31 (`APU_VGPU_BEAT_BYTES-1`);
    // indices >= 32 are identically 8'h00!
    for (genvar gp = 0; gp < 4; gp++) begin : g_peek
      wire [APU_FRAG_ADDR_BITS-1:0] pa = peek_addr_i + APU_FRAG_ADDR_BITS'(gp);
      wire in32 = (pa[APU_FRAG_ADDR_BITS-1:5] == '0);
      logic [7:0] b0, b1;
      always_comb begin
        unique case (pa[4:0])
          5'd0: begin b0 = mem0_q[0]; b1 = mem1_q[0]; end
          5'd1: begin b0 = mem0_q[1]; b1 = mem1_q[1]; end
          5'd2: begin b0 = mem0_q[2]; b1 = mem1_q[2]; end
          5'd3: begin b0 = mem0_q[3]; b1 = mem1_q[3]; end
          5'd4: begin b0 = mem0_q[4]; b1 = mem1_q[4]; end
          5'd5: begin b0 = mem0_q[5]; b1 = mem1_q[5]; end
          5'd6: begin b0 = mem0_q[6]; b1 = mem1_q[6]; end
          5'd7: begin b0 = mem0_q[7]; b1 = mem1_q[7]; end
          5'd8: begin b0 = mem0_q[8]; b1 = mem1_q[8]; end
          5'd9: begin b0 = mem0_q[9]; b1 = mem1_q[9]; end
          5'd10: begin b0 = mem0_q[10]; b1 = mem1_q[10]; end
          5'd11: begin b0 = mem0_q[11]; b1 = mem1_q[11]; end
          5'd12: begin b0 = mem0_q[12]; b1 = mem1_q[12]; end
          5'd13: begin b0 = mem0_q[13]; b1 = mem1_q[13]; end
          5'd14: begin b0 = mem0_q[14]; b1 = mem1_q[14]; end
          5'd15: begin b0 = mem0_q[15]; b1 = mem1_q[15]; end
          5'd16: begin b0 = mem0_q[16]; b1 = mem1_q[16]; end
          5'd17: begin b0 = mem0_q[17]; b1 = mem1_q[17]; end
          5'd18: begin b0 = mem0_q[18]; b1 = mem1_q[18]; end
          5'd19: begin b0 = mem0_q[19]; b1 = mem1_q[19]; end
          5'd20: begin b0 = mem0_q[20]; b1 = mem1_q[20]; end
          5'd21: begin b0 = mem0_q[21]; b1 = mem1_q[21]; end
          5'd22: begin b0 = mem0_q[22]; b1 = mem1_q[22]; end
          5'd23: begin b0 = mem0_q[23]; b1 = mem1_q[23]; end
          5'd24: begin b0 = mem0_q[24]; b1 = mem1_q[24]; end
          5'd25: begin b0 = mem0_q[25]; b1 = mem1_q[25]; end
          5'd26: begin b0 = mem0_q[26]; b1 = mem1_q[26]; end
          5'd27: begin b0 = mem0_q[27]; b1 = mem1_q[27]; end
          5'd28: begin b0 = mem0_q[28]; b1 = mem1_q[28]; end
          5'd29: begin b0 = mem0_q[29]; b1 = mem1_q[29]; end
          5'd30: begin b0 = mem0_q[30]; b1 = mem1_q[30]; end
          default: begin b0 = mem0_q[31]; b1 = mem1_q[31]; end
        endcase
      end
      assign peek_word_o[gp*8 +: 8] = in32 ? (peek_slot_i ? b1 : b0) : 8'h00;
    end

    wire [31:0] w_rid = cmd_i[415:384];
    wire w_hit0 = slot0_i.valid && (slot0_i.resource_id == w_rid);
    wire w_hit1 = slot1_i.valid && (slot1_i.resource_id == w_rid);
    wire [31:0] w_rw = w_hit0 ? slot0_i.width  : slot1_i.width;
    wire [31:0] w_rh = w_hit0 ? slot0_i.height : slot1_i.height;
    wire w_hdr_bad = ((cmd_i[31:0] != VGPU_CMD_TRANSFER_TO_HOST_2D) || (|cmd_i[63:33])) ||
                     (((cmd_i[191:160] != 32'h0) || (cmd_i[447:416] != 32'h0)) ||
                      ((cmd_i[223:192] != 32'h0) || (cmd_i[255:224] != 32'h0) ||
                       (cmd_i[383:352] != 32'h0) || (cmd_i[351:320] != 32'h0)));

    wire [32:0] mul_lo_sum = {1'b0, need_lo_q} + {1'b0, mc_a_q[31:0]};
    wire [31:0] mul_hi_sum = need_hi_q + mc_a_q[63:32] + {31'd0, mul_lo_sum[32]};

    wire bad_geom_w = ((width_q != rw_q) || (height_q != rh_q) || !bvalid_q) ||
                      ((b_rid_q != rid_q) || (need_hi_q != 32'h0) || (blen_q != need_lo_q) ||
                       (need_lo_q == 32'h0) || (need_lo_q > APU_VGPU_IMG_BYTES));
    wire ok_read_w  = !hdr_bad_q && (hit0_q ^ hit1_q) && !bad_geom_w;

    wire rsp_bad_w  = !rd_rsp_ok_i ||
                      ((rd_rsp_addr_i[63:32] != addr_q[63:32]) || (rd_rsp_addr_i[31:0] != addr_q[31:0])) ||
                      (rd_rsp_len_i != len_q);
    wire rsp_ok_fire_w = (state_q == WaitRsp) && rd_rsp_valid_i && !rsp_bad_w;

    for (genvar gi = 0; gi < APU_VGPU_BEAT_BYTES; gi++) begin : g_mem
      logic wr_i;
      if (gi == 31) begin : g_w31
        assign wr_i = rsp_ok_fire_w && (len_q[31:5] != 27'd0);
      end else begin : g_wlt
        assign wr_i = rsp_ok_fire_w && ((len_q[31:5] != 27'd0) || (5'(gi) < len_q[4:0]));
      end
      wire wr_m0  = wr_i && !which_q;
      wire wr_m1  = wr_i && which_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          mem0_q[gi] <= '0;
          mem1_q[gi] <= '0;
        end else begin
          if (wr_m0) mem0_q[gi] <= rd_rsp_data_i[gi*8 +: 8];
          if (wr_m1) mem1_q[gi] <= rd_rsp_data_i[gi*8 +: 8];
        end
      end
    end

    wire [3:0] img0_en, img1_en;
    for (genvar ge = 0; ge < 4; ge++) begin : g_ien
      assign img0_en[ge] = !rsp_bad_w && !which_q;
      assign img1_en[ge] = !rsp_bad_w && which_q;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q    <= Idle;
        cpl_q      <= '0;
        hold_q     <= '0;
        img_q[0]   <= '0;
        img_q[1]   <= '0;
        armed_q    <= 1'b0;
        which_q    <= 1'b0;
        rid_q      <= '0;
        len_q      <= '0;
        addr_q     <= '0;
        flags_q    <= '0;
        ctx_id_q   <= '0;
        width_q    <= '0;
        height_q   <= '0;
        rw_q       <= '0;
        rh_q       <= '0;
        blen_q     <= '0;
        b_rid_q    <= '0;
        fence_id_q <= '0;
        baddr_q    <= '0;
        mc_a_q     <= '0;
        mc_b_q     <= '0;
        need_lo_q  <= '0;
        need_hi_q  <= '0;
        hdr_bad_q  <= 1'b0;
        hit0_q     <= 1'b0;
        hit1_q     <= 1'b0;
        bvalid_q   <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          flags_q    <= cmd_i[63:32];
          fence_id_q <= cmd_i[127:64];
          ctx_id_q   <= cmd_i[159:128];
          width_q    <= cmd_i[287:256];
          height_q   <= cmd_i[319:288];
          rid_q      <= w_rid;
          hdr_bad_q  <= w_hdr_bad;
          hit0_q     <= w_hit0;
          hit1_q     <= w_hit1;
          rw_q       <= w_rw;
          rh_q       <= w_rh;
          bvalid_q   <= w_hit0 ? back0_i.valid       : back1_i.valid;
          baddr_q    <= w_hit0 ? back0_i.addr        : back1_i.addr;
          blen_q     <= w_hit0 ? back0_i.length      : back1_i.length;
          b_rid_q    <= w_hit0 ? back0_i.resource_id : back1_i.resource_id;
          mc_a_q     <= {30'd0, w_rw, 2'b00};
          mc_b_q     <= w_rh;
          need_lo_q  <= 32'd0;
          need_hi_q  <= 32'd0;
          state_q    <= Mul;
        end
        Mul: begin
          if (mc_b_q == 32'd0) begin
            state_q <= Check;
          end else begin
            if (mc_b_q[0]) begin
              need_lo_q <= mul_lo_sum[31:0];
              need_hi_q <= mul_hi_sum;
            end
            mc_a_q <= {mc_a_q[62:0], 1'b0};
            mc_b_q <= {1'b0, mc_b_q[31:1]};
          end
        end
        Check: begin
          if (!ok_read_w) begin
            cpl_q          <= '0;
            cpl_q.ctx_id   <= ctx_id_q;
            cpl_q.flags    <= flags_q[0] ? VGPU_FLAG_FENCE : 32'h0;
            cpl_q.fence_id <= flags_q[0] ? fence_id_q : 64'h0;
            if (hdr_bad_q)               cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
            else if (!hit0_q && !hit1_q) cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_RESOURCE_ID;
            else                         cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
            state_q <= Done;
          end else begin
            hold_q           <= '0;
            hold_q.ctx_id    <= ctx_id_q;
            hold_q.flags     <= flags_q[0] ? VGPU_FLAG_FENCE : 32'h0;
            hold_q.fence_id  <= flags_q[0] ? fence_id_q : 64'h0;
            hold_q.resp_type <= VGPU_RESP_OK_NODATA;
            addr_q           <= baddr_q;
            len_q            <= blen_q;
            which_q          <= hit1_q;
            state_q          <= Issue;
          end
        end
        Issue: if (rd_ready_i) state_q <= WaitRsp;
        WaitRsp: if (rd_rsp_valid_i) begin
          cpl_q           <= hold_q;
          cpl_q.resp_type <= rsp_bad_w ? VGPU_RESP_ERR_UNSPEC : VGPU_RESP_OK_NODATA;
          if (img0_en[0]) img_q[0].valid       <= 1'b1;
          if (img0_en[1]) img_q[0].resource_id <= rid_q;
          if (img0_en[2]) img_q[0].length      <= len_q;
          if (img1_en[0]) img_q[1].valid       <= 1'b1;
          if (img1_en[1]) img_q[1].resource_id <= rid_q;
          if (img1_en[2]) img_q[1].length      <= len_q;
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
      cpl_valid_o |-> cpl_o.resource_id == 32'h0 && cpl_o.format == 32'h0 &&
                      cpl_o.width == 32'h0 && cpl_o.height == 32'h0);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      rd_valid_o && !rd_ready_i |=> rd_valid_o && $stable(rd_addr_o) &&
                     $stable(rd_len_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> $stable(img0_o) && $stable(img1_o));
    `endif
  end
endmodule

// BackingIntoResource (xfer) enable-0 fixture: One read of that stored entry into the resource.
module g6lc_apu_vgpu_xfer_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_res_t slot0_i,
  input  apu_vgpu_res_t slot1_i,
  input  apu_vgpu_back_t back0_i,
  input  apu_vgpu_back_t back1_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [447:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_img_t img0_o,
  output apu_vgpu_img_t img1_o,
  input  logic peek_slot_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] peek_addr_i,
  output logic [31:0] peek_word_o,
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
  g6lc_apu_vgpu_xfer #(.Enable(Enable)) i_dut (.*);
endmodule
