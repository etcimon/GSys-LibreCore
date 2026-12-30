// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One TRANSFER_FROM_HOST_3D of a fragment surface. The 72-byte
// little-endian word is virtio_gpu_transfer_host_3d: header, box,
// offset, resource, level, stride, layer stride. The box is the
// whole resource, the offset and level are 0, and the stride is
// tight. Bytes come from the image memory and land at the stored
// backing address, 32 bytes per beat. wrote rises after the last
// good beat. A second readback of that resource does not replace
// them. This does not draw, follow a descriptor chain, or sample.

// FragReadback (rdb): One guest readback of the fragment surface. Default-off. Not a draw, not a descriptor chain, and not the HDMI buffer.
module g6lc_apu_vgpu_rdb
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
  input  apu_vgpu_img_t surf_i,
  input  logic img_we_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] img_wa_i,
  input  logic [31:0] img_wd_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [575:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output logic [1:0] wrote_o,
  output logic wr_valid_o,
  input  logic wr_ready_i,
  output logic [63:0] wr_addr_o,
  output logic [31:0] wr_len_o,
  output logic [APU_VGPU_BEAT_BYTES*8-1:0] wr_data_o,
  input  logic wr_rsp_valid_i,
  output logic wr_rsp_ready_o,
  input  logic wr_rsp_ok_i,
  input  logic [63:0] wr_rsp_addr_i,
  input  logic [31:0] wr_rsp_len_i
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign wrote_o = '0;
    assign wr_valid_o = 1'b0;
    assign wr_addr_o = '0;
    assign wr_len_o = '0;
    assign wr_data_o = '0;
    assign wr_rsp_ready_o = 1'b0;
    logic unused_cmd;
    assign unused_cmd = clk_i | rst_ni | req_valid_i | cpl_ready_i | wr_ready_i |
                        wr_rsp_valid_i | wr_rsp_ok_i | (|cmd_i) | (|slot0_i) |
                        (|slot1_i) | (|back0_i) | (|back1_i) | (|surf_i) |
                        img_we_i | (|img_wa_i) | (|img_wd_i) |
                        (|wr_rsp_addr_i) | (|wr_rsp_len_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Mul, Check, PrepBeat, Issue, WaitRsp, Done } state_e;
    state_e state_q;
    apu_vgpu_cpl_t cpl_q, hold_q;
    logic [1:0] wrote_q;
    // Split `img_mem` (`APU_VGPU_IMG_BYTES = 16384`) into 4 byte-lane banks (`4096 x 8b` each)
    // so the 32-byte beat read only puts 8 reads on each bank (`launch_fo4 = 1.40 FO4` vs `9.80 FO4`)!
    localparam int unsigned BANK_DEPTH = APU_VGPU_IMG_BYTES / 4;
    localparam int unsigned BANK_AW    = APU_FRAG_ADDR_BITS - 2;
    logic [7:0] img_b0 [0:BANK_DEPTH-1];
    logic [7:0] img_b1 [0:BANK_DEPTH-1];
    logic [7:0] img_b2 [0:BANK_DEPTH-1];
    logic [7:0] img_b3 [0:BANK_DEPTH-1];

    logic armed_q, which_q;
    logic [63:0] addr_q;
    logic [31:0] len_q, rem_q;
    logic [APU_FRAG_ADDR_BITS-1:0] rd_ptr_q;
    logic [APU_VGPU_BEAT_BYTES*8-1:0] data_q;

    logic [31:0] flags_q, ctx_id_q, width_q, height_q, rid_q, stride_q, lstride_q;
    logic [31:0] rw_q, rh_q, blen_q, b_rid_q;
    logic [63:0] fence_id_q, baddr_q, mc_a_q;
    logic [31:0] mc_b_q, need_lo_q, need_hi_q;
    logic hdr_bad_q, hit0_q, hit1_q, bvalid_q, baddr_ovf_q;

    assign wrote_o        = wrote_q;
    assign req_ready_o    = (state_q == Idle) && rst_ni;
    assign cpl_valid_o    = (state_q == Done);
    assign cpl_o          = cpl_valid_o ? cpl_q : apu_vgpu_cpl_t'('0);
    assign wr_valid_o     = (state_q == Issue);
    assign wr_addr_o      = addr_q;
    assign wr_len_o       = len_q;
    assign wr_data_o      = data_q;
    assign wr_rsp_ready_o = (state_q == WaitRsp);

    // 4-bank byte-addressable write (`img_wa_i + 0..3` handles arbitrary byte alignment!)
    wire [APU_FRAG_ADDR_BITS-1:0] wa0 = img_wa_i;
    wire [APU_FRAG_ADDR_BITS-1:0] wa1 = img_wa_i + APU_FRAG_ADDR_BITS'(1);
    wire [APU_FRAG_ADDR_BITS-1:0] wa2 = img_wa_i + APU_FRAG_ADDR_BITS'(2);
    wire [APU_FRAG_ADDR_BITS-1:0] wa3 = img_wa_i + APU_FRAG_ADDR_BITS'(3);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        img_b0 <= '{default: '0};
        img_b1 <= '{default: '0};
        img_b2 <= '{default: '0};
        img_b3 <= '{default: '0};
      end else if (img_we_i) begin
        unique case (wa0[1:0])
          2'd0: begin img_b0[wa0[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[7:0];   img_b1[wa1[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[15:8];  img_b2[wa2[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[23:16]; img_b3[wa3[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[31:24]; end
          2'd1: begin img_b1[wa0[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[7:0];   img_b2[wa1[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[15:8];  img_b3[wa2[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[23:16]; img_b0[wa3[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[31:24]; end
          2'd2: begin img_b2[wa0[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[7:0];   img_b3[wa1[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[15:8];  img_b0[wa2[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[23:16]; img_b1[wa3[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[31:24]; end
          default: begin img_b3[wa0[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[7:0]; img_b0[wa1[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[15:8]; img_b1[wa2[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[23:16]; img_b2[wa3[APU_FRAG_ADDR_BITS-1:2]] <= img_wd_i[31:24]; end
        endcase
      end
    end

    // Note `rd_ptr_q` starts at 0 and advances by +32 (`rd_ptr_q[4:0] == 5'd0` ALWAYS!!),
    // so byte `gk` (`0..31`) is ALWAYS at bank `gk % 4`, word `{rd_ptr_q[13:5], 3'(gk/4)}` (ZERO adder!!)!
    wire [APU_VGPU_BEAT_BYTES*8-1:0] beat_raw_w;
    for (genvar gk = 0; gk < APU_VGPU_BEAT_BYTES; gk++) begin : g_brd
      wire [BANK_AW-1:0] b_idx = {rd_ptr_q[APU_FRAG_ADDR_BITS-1:5], 3'(gk / 4)};
      wire [7:0] raw_b = ((gk % 4) == 0) ? img_b0[b_idx] :
                         (((gk % 4) == 1) ? img_b1[b_idx] :
                          (((gk % 4) == 2) ? img_b2[b_idx] : img_b3[b_idx]));
      logic valid_b;
      if (gk == 31) begin : g_v31
        assign valid_b = len_q[5];
      end else begin : g_vlt
        assign valid_b = len_q[5] || (5'(gk) < len_q[4:0]);
      end
      assign beat_raw_w[gk*8 +: 8] = valid_b ? raw_b : 8'h00;
    end

    wire [31:0] w_rid = cmd_i[479:448];
    wire w_hit0 = slot0_i.valid && (slot0_i.resource_id == w_rid);
    wire w_hit1 = slot1_i.valid && (slot1_i.resource_id == w_rid);
    wire [31:0] w_rw    = w_hit0 ? slot0_i.width  : slot1_i.width;
    wire [31:0] w_rh    = w_hit0 ? slot0_i.height : slot1_i.height;
    wire [63:0] w_baddr = w_hit0 ? back0_i.addr   : back1_i.addr;
    wire [31:0] w_blen  = w_hit0 ? back0_i.length : back1_i.length;
    wire [32:0] w_ba_lo = {1'b0, w_baddr[31:0]} + {1'b0, w_blen};
    wire w_baddr_ovf    = (w_baddr[63:32] == 32'hffff_ffff) && w_ba_lo[32];
    wire w_hdr_bad = ((cmd_i[31:0] != VGPU_CMD_TRANSFER_FROM_HOST_3D) || (|cmd_i[63:33])) ||
                     (((cmd_i[191:160] != 32'h0) || (cmd_i[223:192] != 32'h0) || (cmd_i[255:224] != 32'h0)) ||
                      ((cmd_i[287:256] != 32'h0) || (cmd_i[383:352] != 32'h1) ||
                       (cmd_i[447:416] != 32'h0) || (cmd_i[415:384] != 32'h0) || (cmd_i[511:480] != 32'h0)));

    wire [32:0] mul_lo_sum = {1'b0, need_lo_q} + {1'b0, mc_a_q[31:0]};
    wire [31:0] mul_hi_sum = need_hi_q + mc_a_q[63:32] + {31'd0, mul_lo_sum[32]};

    wire [31:0] row_b_w  = {rw_q[29:0], 2'b00};
    wire tight_ok_w      = (stride_q == 32'h0) || (stride_q == row_b_w);
    // Whenever `need_hi_q == 0 && need_lo_q <= 16384 && need_lo_q != 0`, `rw_q <= 4096` so `rw_q[31:30] == 2'b00`
    // and `row_b * rh_q == need_lo_q` identically!
    wire layer_ok_w      = (lstride_q == 32'h0) || (lstride_q == need_lo_q);
    wire already_w       = hit1_q ? wrote_q[1] : wrote_q[0];
    wire bad_geom_w      = (((width_q != rw_q) || (height_q != rh_q) || !tight_ok_w || !layer_ok_w) ||
                            (!bvalid_q || (b_rid_q != rid_q) || (need_hi_q != 32'h0) || (blen_q != need_lo_q))) ||
                           (((need_lo_q == 32'h0) || (need_lo_q > APU_VGPU_IMG_BYTES) || !surf_i.valid || (surf_i.resource_id != rid_q)) ||
                            ((surf_i.length != need_lo_q) || ((baddr_q[63:32] == 32'h0) && (baddr_q[31:0] == 32'h0)) ||
                             (baddr_q[1:0] != 2'b00) || baddr_ovf_q));
    wire ok_write_w      = !hdr_bad_q && (hit0_q ^ hit1_q) && !bad_geom_w && !already_w;

    wire rsp_bad_w       = !wr_rsp_ok_i ||
                           ((wr_rsp_addr_i[63:32] != addr_q[63:32]) || (wr_rsp_addr_i[31:0] != addr_q[31:0])) ||
                           (wr_rsp_len_i != len_q);
    wire rem_gt32_w      = (|rem_q[14:6]) || (rem_q[5] && (|rem_q[4:0]));
    wire [31:0] rem_sub_w = {17'd0, rem_q[14:5] - 10'd1, rem_q[4:0]};
    wire init_gt32_w     = (|blen_q[14:6]) || (blen_q[5] && (|blen_q[4:0]));
    wire [31:0] init_rem_w = {17'd0, blen_q[14:5] - 10'd1, blen_q[4:0]};

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q     <= Idle;
        cpl_q       <= '0;
        hold_q      <= '0;
        wrote_q     <= '0;
        armed_q     <= 1'b0;
        which_q     <= 1'b0;
        addr_q      <= '0;
        len_q       <= '0;
        rem_q       <= '0;
        rd_ptr_q    <= '0;
        data_q      <= '0;
        flags_q     <= '0;
        ctx_id_q    <= '0;
        width_q     <= '0;
        height_q    <= '0;
        rid_q       <= '0;
        stride_q    <= '0;
        lstride_q   <= '0;
        rw_q        <= '0;
        rh_q        <= '0;
        blen_q      <= '0;
        b_rid_q     <= '0;
        fence_id_q  <= '0;
        baddr_q     <= '0;
        mc_a_q      <= '0;
        mc_b_q      <= '0;
        need_lo_q   <= '0;
        need_hi_q   <= '0;
        hdr_bad_q   <= 1'b0;
        hit0_q      <= 1'b0;
        hit1_q      <= 1'b0;
        bvalid_q    <= 1'b0;
        baddr_ovf_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          flags_q     <= cmd_i[63:32];
          fence_id_q  <= cmd_i[127:64];
          ctx_id_q    <= cmd_i[159:128];
          width_q     <= cmd_i[319:288];
          height_q    <= cmd_i[351:320];
          rid_q       <= w_rid;
          stride_q    <= cmd_i[543:512];
          lstride_q   <= cmd_i[575:544];
          hdr_bad_q   <= w_hdr_bad;
          hit0_q      <= w_hit0;
          hit1_q      <= w_hit1;
          rw_q        <= w_rw;
          rh_q        <= w_rh;
          bvalid_q    <= w_hit0 ? back0_i.valid       : back1_i.valid;
          baddr_q     <= w_baddr;
          blen_q      <= w_blen;
          b_rid_q     <= w_hit0 ? back0_i.resource_id : back1_i.resource_id;
          baddr_ovf_q <= w_baddr_ovf;
          mc_a_q      <= {30'd0, w_rw, 2'b00};
          mc_b_q      <= w_rh;
          need_lo_q   <= 32'd0;
          need_hi_q   <= 32'd0;
          state_q     <= Mul;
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
          if (!ok_write_w) begin
            cpl_q          <= '0;
            cpl_q.ctx_id   <= ctx_id_q;
            cpl_q.flags    <= flags_q[0] ? VGPU_FLAG_FENCE : 32'h0;
            cpl_q.fence_id <= flags_q[0] ? fence_id_q : 64'h0;
            if (hdr_bad_q)               cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
            else if (!hit0_q && !hit1_q) cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_RESOURCE_ID;
            else if (hit0_q && hit1_q)   cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
            else if (bad_geom_w)         cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
            else                         cpl_q.resp_type <= VGPU_RESP_ERR_UNSPEC;
            state_q <= Done;
          end else begin
            hold_q           <= '0;
            hold_q.ctx_id    <= ctx_id_q;
            hold_q.flags     <= flags_q[0] ? VGPU_FLAG_FENCE : 32'h0;
            hold_q.fence_id  <= flags_q[0] ? fence_id_q : 64'h0;
            hold_q.resp_type <= VGPU_RESP_OK_NODATA;
            addr_q           <= baddr_q;
            rd_ptr_q         <= '0;
            len_q            <= init_gt32_w ? 32'd32 : blen_q;
            rem_q            <= init_gt32_w ? init_rem_w : 32'd0;
            which_q          <= hit1_q;
            state_q          <= PrepBeat;
          end
        end
        PrepBeat: begin
          data_q  <= beat_raw_w;
          state_q <= Issue;
        end
        Issue: if (wr_ready_i) state_q <= WaitRsp;
        WaitRsp: if (wr_rsp_valid_i) begin
          if (rsp_bad_w) begin
            cpl_q           <= hold_q;
            cpl_q.resp_type <= VGPU_RESP_ERR_UNSPEC;
            state_q         <= Done;
          end else if (rem_q == 32'd0) begin
            cpl_q           <= hold_q;
            cpl_q.resp_type <= VGPU_RESP_OK_NODATA;
            if (!which_q) wrote_q[0] <= 1'b1;
            else          wrote_q[1] <= 1'b1;
            state_q         <= Done;
          end else begin
            addr_q   <= addr_q + 64'd32;
            rd_ptr_q <= rd_ptr_q + APU_FRAG_ADDR_BITS'(32);
            len_q    <= rem_gt32_w ? 32'd32 : rem_q;
            rem_q    <= rem_gt32_w ? rem_sub_w : 32'd0;
            state_q  <= PrepBeat;
          end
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
      wr_valid_o && !wr_ready_i |=> wr_valid_o && $stable(wr_addr_o) &&
                     $stable(wr_len_o) && $stable(wr_data_o));
    `endif
  end
endmodule

// FragReadback (rdb) enable-0 fixture: One guest readback of the fragment surface.
module g6lc_apu_vgpu_rdb_fixture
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
  input  apu_vgpu_img_t surf_i,
  input  logic img_we_i,
  input  logic [APU_FRAG_ADDR_BITS-1:0] img_wa_i,
  input  logic [31:0] img_wd_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [575:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output logic [1:0] wrote_o,
  output logic wr_valid_o,
  input  logic wr_ready_i,
  output logic [63:0] wr_addr_o,
  output logic [31:0] wr_len_o,
  output logic [APU_VGPU_BEAT_BYTES*8-1:0] wr_data_o,
  input  logic wr_rsp_valid_i,
  output logic wr_rsp_ready_o,
  input  logic wr_rsp_ok_i,
  input  logic [63:0] wr_rsp_addr_i,
  input  logic [31:0] wr_rsp_len_i
);
  g6lc_apu_vgpu_rdb #(.Enable(Enable)) i_dut (.*);
endmodule
