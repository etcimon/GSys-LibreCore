// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-wide Ethernet transmit framer. Input is a gapless frame from
// destination MAC through payload, without preamble/SFD/FCS. Production
// queues must supply a contiguous frame; this block pads to 60 octets,
// inserts FCS and enforces the 12-octet inter-frame gap.

module g6lc_net_mac_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        s_valid_i,
    output logic        s_ready_o,
    input  logic [7:0]  s_data_i,
    input  logic        s_last_i,
    output logic        m_valid_o,
    input  logic        m_ready_i,
    output logic [7:0]  m_data_o,
    output logic        m_sof_o,
    output logic        m_eof_o,
    output logic        crc_start_o,
    output logic        crc_valid_o,
    output logic [7:0]  crc_data_o,
    input  logic [31:0] crc_fcs_i
);

  typedef enum logic [2:0] {ST_IDLE, ST_PREAMBLE, ST_DATA, ST_PAD, ST_FCS, ST_IFG} state_e;

  state_e      state_q;
  logic [2:0]  pre_cnt_q;
  logic [1:0]  fcs_cnt_q;
  logic [3:0]  ifg_cnt_q;
  logic [15:0] len_q;

  wire out_fire = m_valid_o && m_ready_i;
  wire in_fire  = s_valid_i && s_ready_o;

  assign crc_start_o = (state_q == ST_IDLE) && s_valid_i;

  always_comb begin
    logic m_valid, m_sof, m_eof, s_ready, crc_valid;
    logic [7:0] m_data, crc_data;

    m_valid   = 1'b0;
    m_data    = 8'h00;
    m_sof     = 1'b0;
    m_eof     = 1'b0;
    s_ready   = 1'b0;
    crc_valid = 1'b0;
    crc_data  = 8'h00;

    unique case (state_q)
      ST_PREAMBLE: begin
        m_valid = 1'b1;
        m_sof   = (pre_cnt_q == 3'd0);
        m_data  = (pre_cnt_q == 3'd7) ? 8'hD5 : 8'h55;
      end
      ST_DATA: begin
        if (s_valid_i) begin
          m_valid   = 1'b1;
          m_data    = s_data_i;
          crc_valid = m_ready_i;
          crc_data  = s_data_i;
        end
        s_ready = m_ready_i;
      end
      ST_PAD: begin
        m_valid   = 1'b1;
        m_data    = 8'h00;
        crc_valid = m_ready_i;
        crc_data  = 8'h00;
      end
      ST_FCS: begin
        m_valid = 1'b1;
        m_eof   = (fcs_cnt_q == 2'd3);
        unique case (fcs_cnt_q)
          2'd0: m_data = crc_fcs_i[7:0];
          2'd1: m_data = crc_fcs_i[15:8];
          2'd2: m_data = crc_fcs_i[23:16];
          default: m_data = crc_fcs_i[31:24];
        endcase
      end
      default: ;
    endcase

    m_valid_o   = m_valid;
    m_data_o    = m_data;
    m_sof_o     = m_sof;
    m_eof_o     = m_eof;
    s_ready_o   = s_ready;
    crc_valid_o = crc_valid;
    crc_data_o  = crc_data;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q   <= ST_IDLE;
      pre_cnt_q <= '0;
      fcs_cnt_q <= '0;
      ifg_cnt_q <= '0;
      len_q     <= '0;
    end else begin
      unique case (state_q)
        ST_IDLE: begin
          if (s_valid_i) begin
            state_q   <= ST_PREAMBLE;
            pre_cnt_q <= '0;
            len_q     <= '0;
          end
        end
        ST_PREAMBLE: begin
          if (out_fire) begin
            if (pre_cnt_q == 3'd7) state_q <= ST_DATA;
            pre_cnt_q <= pre_cnt_q + 3'd1;
          end
        end
        ST_DATA: begin
          if (in_fire) begin
            len_q <= len_q + 16'd1;
            if (s_last_i) begin
              state_q   <= ((len_q + 16'd1) >= 16'd60) ? ST_FCS : ST_PAD;
              fcs_cnt_q <= '0;
            end
          end
        end
        ST_PAD: begin
          if (out_fire) begin
            len_q <= len_q + 16'd1;
            if (len_q == 16'd59) begin
              state_q   <= ST_FCS;
              fcs_cnt_q <= '0;
            end
          end
        end
        ST_FCS: begin
          if (out_fire) begin
            if (fcs_cnt_q == 2'd3) begin
              state_q   <= ST_IFG;
              ifg_cnt_q <= '0;
            end
            fcs_cnt_q <= fcs_cnt_q + 2'd1;
          end
        end
        ST_IFG: begin
          if (ifg_cnt_q == 4'd11) state_q <= ST_IDLE;
          else ifg_cnt_q <= ifg_cnt_q + 4'd1;
        end
        default: state_q <= ST_IDLE;
      endcase
    end
  end

endmodule
