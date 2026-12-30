// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One RESOURCE_ATTACH_BACKING command and its single memory entry.
// The 48-byte little-endian word is the virtio header, resource id,
// nr_entries, and one virtio_gpu_mem_entry. The entry is stored only
// when that resource already exists, nr_entries is 1, and the length
// is width*height*4. A second attach does not replace it. This is not
// g6lc_apu_attach. It does not read guest memory, walk an avail ring,
// or write a used element.

// ResourceBacking (back): One guest backing entry for an existing resource. Default-off. Not a guest-memory read and not a descriptor chain.
module g6lc_apu_vgpu_back
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_res_t slot0_i,
  input  apu_vgpu_res_t slot1_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [383:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_back_t back0_o,
  output apu_vgpu_back_t back1_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign back0_o = '0;
    assign back1_o = '0;
    logic unused_cmd;
    assign unused_cmd = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|cmd_i) |
                        (|slot0_i) | (|slot1_i);
  end else begin : gen_on
    typedef enum logic [1:0] { Idle, Mul, Check, Done } state_e;
    state_e state_q;
    apu_vgpu_cpl_t cpl_q;
    apu_vgpu_back_t back_q [0:1];
    logic armed_q;

    logic [31:0] cmd_type_q, flags_q, ctx_id_q, rid_q, length_q;
    logic [63:0] fence_id_q, addr_in_q;
    logic hdr_bad_q, hit0_q, hit1_q, addr_ovf_q;
    logic [63:0] mc_a_q;
    logic [31:0] mc_b_q;
    logic [31:0] need_lo_q, need_hi_q;

    assign back0_o     = back_q[0];
    assign back1_o     = back_q[1];
    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done);
    assign cpl_o       = cpl_valid_o ? cpl_q : apu_vgpu_cpl_t'('0);

    wire [31:0] w_rid = cmd_i[223:192];
    wire w_hit0 = slot0_i.valid && (slot0_i.resource_id == w_rid);
    wire w_hit1 = slot1_i.valid && (slot1_i.resource_id == w_rid);
    wire [31:0] w_rw = w_hit0 ? slot0_i.width  : slot1_i.width;
    wire [31:0] w_rh = w_hit0 ? slot0_i.height : slot1_i.height;
    wire [32:0] w_addr_lo_sum = {1'b0, cmd_i[287:256]} + {1'b0, cmd_i[351:320]};
    wire w_addr_ovf = (cmd_i[319:288] == 32'hffff_ffff) && w_addr_lo_sum[32];
    wire w_hdr_bad  = ((cmd_i[31:0] != VGPU_CMD_RESOURCE_ATTACH_BACKING) || (|cmd_i[63:33])) ||
                      ((cmd_i[191:160] != 32'h0) || ((cmd_i[383:352] != 32'h0) || (cmd_i[255:224] != 32'd1)));

    wire [32:0] mul_lo_sum = {1'b0, need_lo_q} + {1'b0, mc_a_q[31:0]};
    wire [31:0] mul_hi_sum = need_hi_q + mc_a_q[63:32] + {31'd0, mul_lo_sum[32]};

    wire already_w = (hit0_q && back_q[0].valid) || (hit1_q && back_q[1].valid);
    wire bad_geom_w = ((addr_in_q[63:32] == 32'h0 && addr_in_q[31:0] == 32'h0) || (addr_in_q[1:0] != 2'b00)) ||
                      ((length_q == 32'h0 || addr_ovf_q) || ((need_hi_q != 32'h0) || (length_q != need_lo_q)));
    wire ok_attach_w = !hdr_bad_q && (hit0_q ^ hit1_q) && !already_w && !bad_geom_w;
    wire [5:0] wr_b0_en, wr_b1_en;
    for (genvar gb = 0; gb < 6; gb++) begin : g_ben
      assign wr_b0_en[gb] = ok_attach_w && !hit1_q;
      assign wr_b1_en[gb] = ok_attach_w && hit1_q;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q    <= Idle;
        cpl_q      <= '0;
        back_q[0]  <= '0;
        back_q[1]  <= '0;
        armed_q    <= 1'b0;
        cmd_type_q <= '0;
        flags_q    <= '0;
        ctx_id_q   <= '0;
        rid_q      <= '0;
        length_q   <= '0;
        fence_id_q <= '0;
        addr_in_q  <= '0;
        hdr_bad_q  <= 1'b0;
        hit0_q     <= 1'b0;
        hit1_q     <= 1'b0;
        addr_ovf_q <= 1'b0;
        mc_a_q     <= '0;
        mc_b_q     <= '0;
        need_lo_q  <= '0;
        need_hi_q  <= '0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          cmd_type_q <= cmd_i[31:0];
          flags_q    <= cmd_i[63:32];
          fence_id_q <= cmd_i[127:64];
          ctx_id_q   <= cmd_i[159:128];
          rid_q      <= w_rid;
          addr_in_q  <= cmd_i[319:256];
          length_q   <= cmd_i[351:320];
          hdr_bad_q  <= w_hdr_bad;
          hit0_q     <= w_hit0;
          hit1_q     <= w_hit1;
          addr_ovf_q <= w_addr_ovf;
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
          cpl_q        <= '0;
          cpl_q.ctx_id <= ctx_id_q;
          if (flags_q[0]) begin
            cpl_q.flags    <= VGPU_FLAG_FENCE;
            cpl_q.fence_id <= fence_id_q;
          end
          if (hdr_bad_q) cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
          else if (!hit0_q && !hit1_q) cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_RESOURCE_ID;
          else if (hit0_q && hit1_q)   cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
          else if (already_w)          cpl_q.resp_type <= VGPU_RESP_ERR_UNSPEC;
          else if (bad_geom_w)         cpl_q.resp_type <= VGPU_RESP_ERR_INVALID_PARAMETER;
          else                         cpl_q.resp_type <= VGPU_RESP_OK_NODATA;

          if (wr_b0_en[0]) begin back_q[0].valid <= 1'b1; back_q[0].resource_id <= rid_q; end
          if (wr_b0_en[1]) back_q[0].addr[31:0]  <= addr_in_q[31:0];
          if (wr_b0_en[2]) back_q[0].addr[63:32] <= addr_in_q[63:32];
          if (wr_b0_en[3]) back_q[0].length      <= length_q;

          if (wr_b1_en[0]) begin back_q[1].valid <= 1'b1; back_q[1].resource_id <= rid_q; end
          if (wr_b1_en[1]) back_q[1].addr[31:0]  <= addr_in_q[31:0];
          if (wr_b1_en[2]) back_q[1].addr[63:32] <= addr_in_q[63:32];
          if (wr_b1_en[3]) back_q[1].length      <= length_q;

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

// ResourceBacking (back) enable-0 fixture: One guest backing entry for an existing resource.
module g6lc_apu_vgpu_back_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  apu_vgpu_res_t slot0_i,
  input  apu_vgpu_res_t slot1_i,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  logic [383:0] cmd_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_cpl_t cpl_o,
  output apu_vgpu_back_t back0_o,
  output apu_vgpu_back_t back1_o
);
  g6lc_apu_vgpu_back #(.Enable(Enable)) i_dut (.*);
endmodule
