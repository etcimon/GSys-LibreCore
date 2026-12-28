// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN receive bit-stream machine (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates *8 multipliers, 64-bit dynamic barrel shifter, serial 18-branch
// priority chain, and monolithic always_ff via parallel flat index decodes,
// precomputed frame-geometry endpoints, byte-aligned constant data mux, and
// 7 isolated always_ff domains (H-PT1 / H-RL3 / A134).

module g6lc_can_rx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        enable_i,
    input  logic        listen_only_i,
    input  logic        slot_valid_i,
    input  logic        slot_bit_i,
    input  logic        tx_active_i,
    input  logic        teardown_i,
    output logic        idle_o,
    output logic        ack_pull_o,
    output logic        rx_valid_o,
    output logic [28:0] rx_id_o,
    output logic        rx_ide_o,
    output logic        rx_rtr_o,
    output logic [3:0]  rx_dlc_o,
    output logic [63:0] rx_data_o,
    output logic        err_stuff_o,
    output logic        err_form_o,
    output logic        err_crc_o,
    output logic        inframe_o
);

  typedef enum logic [1:0] {R_IDLE, R_FRAME, R_IFS} rstate_e;

  rstate_e     st;
  logic [7:0]  rx_idx;
  logic [7:0]  crc0;
  logic [7:0]  crc_end_q;    // crc0 + 14
  logic [7:0]  crc_delim_q;  // crc0 + 15
  logic [7:0]  ack_idx;      // crc0 + 16
  logic [7:0]  ack_delim_q;  // crc0 + 17
  logic [7:0]  eof_end;      // crc0 + 25
  logic [7:0]  eof_last_q;   // crc0 + 24
  logic        geom_fixed;
  logic        ide_q, rtr_q, sw_q;
  logic [28:0] id_q;
  logic [3:0]  dlcsh;
  logic [3:0]  dlc_q;
  logic [3:0]  dlc_eff_q;    // 0..8 clamped data byte count (0 if RTR)
  logic [63:0] datash;
  logic [14:0] crcval;
  logic [14:0] crcsh;
  logic [2:0]  run;
  logic        lastb;
  logic        drop;
  logic        ackq;
  logic [1:0]  ifs_cnt;
  logic        crc_ok;

  assign inframe_o  = (st == R_FRAME);
  assign idle_o     = (st == R_IDLE);
  assign ack_pull_o = (st == R_FRAME) && ackq && (rx_idx == ack_idx) && !listen_only_i;

  // Common step qualifiers (flat 1-level)
  wire sof_start   = enable_i && slot_valid_i && ((st == R_IDLE) || (st == R_IFS)) && !slot_bit_i;
  wire frame_slot  = enable_i && !teardown_i && slot_valid_i && (st == R_FRAME);
  wire stuff_slot  = frame_slot && drop;
  wire content_bit = frame_slot && !drop;
  wire dlc_done_ev = content_bit && is_dlc_last;

  // Flat parallel index predicates (mutually exclusive content field windows)
  wire idx_le11     = (rx_idx <= 8'd11);
  wire idx_eq12     = (rx_idx == 8'd12);
  wire idx_eq13     = (rx_idx == 8'd13);
  wire idx_gt13     = (rx_idx > 8'd13);
  wire idx_le31     = (rx_idx <= 8'd31);
  wire idx_eq32     = (rx_idx == 8'd32);
  wire idx_ext_rsv  = (rx_idx == 8'd33) || (rx_idx == 8'd34);
  wire idx_std_rsv  = (rx_idx == 8'd14);
  wire idx_std_dlc  = (rx_idx >= 8'd15) && (rx_idx <= 8'd18);
  wire idx_ext_dlc  = (rx_idx >= 8'd35) && (rx_idx <= 8'd38);

  wire is_id_hi     = idx_le11;
  wire is_sw        = idx_eq12;
  wire is_ide       = idx_eq13;
  wire is_id_lo     = ide_q && idx_gt13 && idx_le31;
  wire is_ext_rtr   = ide_q && idx_eq32;
  wire is_rsv       = (!ide_q && idx_std_rsv) || (ide_q && idx_ext_rsv);
  wire is_dlc       = ide_q ? idx_ext_dlc : idx_std_dlc;
  wire is_dlc_last  = ide_q ? (rx_idx == 8'd38) : (rx_idx == 8'd18);

  wire pre_data_done = ide_q ? (rx_idx > 8'd38) : (rx_idx > 8'd18);
  wire is_data       = geom_fixed && pre_data_done && (rx_idx < crc0);
  wire is_crc        = geom_fixed && (rx_idx >= crc0) && (rx_idx <= crc_end_q);
  wire is_crc_last   = geom_fixed && (rx_idx == crc_end_q);
  wire is_crc_delim  = geom_fixed && (rx_idx == crc_delim_q);
  wire is_ack        = geom_fixed && (rx_idx == ack_idx);
  wire is_ack_delim  = geom_fixed && (rx_idx == ack_delim_q);
  wire is_eof        = geom_fixed && (rx_idx > ack_delim_q) && (rx_idx < eof_end);
  wire is_eof_last   = geom_fixed && (rx_idx == eof_last_q);

  wire in_stuff_region = !geom_fixed || (rx_idx <= crc_end_q);
  wire in_crc_fold     = (rx_idx != 8'd0) && (!geom_fixed || (rx_idx < crc0));

  // Inline 1-XOR-level CRC15 step (poly 0x4599)
  wire        crc_fb     = slot_bit_i ^ crcval[14];
  wire [14:0] crc_step_w = {
    crcval[13] ^ crc_fb, crcval[12], crcval[11], crcval[10],
    crcval[9]  ^ crc_fb, crcval[8],  crcval[7]  ^ crc_fb, crcval[6] ^ crc_fb,
    crcval[5],           crcval[4],  crcval[3]  ^ crc_fb, crcval[2] ^ crc_fb,
    crcval[1],           crcval[0],  crc_fb
  };
  wire [14:0] crcsh_next = {crcsh[13:0], slot_bit_i};
  wire        crc_match  = (crcsh_next == crcval);

  // DLC geometry calculation (0 multipliers, single-stage parallel offsets)
  wire [3:0] dlcv_w    = {dlcsh[2:0], slot_bit_i};
  wire [3:0] dlc_eff_w = (rtr_q || (dlcv_w == 4'd0)) ? 4'd0 :
                         (dlcv_w[3] ? 4'd8 : dlcv_w);
  wire [7:0] nbits8_w  = {1'b0, dlc_eff_w, 3'b000};
  wire [7:0] c0_w      = (ide_q ? 8'd39 : 8'd19) + nbits8_w;
  wire [7:0] c_end_w   = (ide_q ? 8'd53 : 8'd33) + nbits8_w;
  wire [7:0] c_dlm_w   = (ide_q ? 8'd54 : 8'd34) + nbits8_w;
  wire [7:0] c_ack_w   = (ide_q ? 8'd55 : 8'd35) + nbits8_w;
  wire [7:0] c_adlm_w  = (ide_q ? 8'd56 : 8'd36) + nbits8_w;
  wire [7:0] c_eofl_w  = (ide_q ? 8'd63 : 8'd43) + nbits8_w;
  wire [7:0] c_eofe_w  = (ide_q ? 8'd64 : 8'd44) + nbits8_w;
  wire [7:0] rx_idx_p1 = rx_idx + 8'd1;

  // Byte-aligned constant data alignment mux (replaces 64b dynamic barrel shift)
  logic [63:0] aligned_data_w;
  always_comb begin
    unique case (dlc_eff_q)
      4'd0:    aligned_data_w = 64'd0;
      4'd1:    aligned_data_w = {datash[7:0],  56'd0};
      4'd2:    aligned_data_w = {datash[15:0], 48'd0};
      4'd3:    aligned_data_w = {datash[23:0], 40'd0};
      4'd4:    aligned_data_w = {datash[31:0], 32'd0};
      4'd5:    aligned_data_w = {datash[39:0], 24'd0};
      4'd6:    aligned_data_w = {datash[47:0], 16'd0};
      4'd7:    aligned_data_w = {datash[55:0],  8'd0};
      default: aligned_data_w = datash;
    endcase
  end

  // Domain 1a/1b/1c: split narrow `st`/`ifs_cnt` vs `rx_idx` vs `geom_fixed` (<10.5 FO4!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st      <= R_IDLE;
      ifs_cnt <= 2'd0;
    end else if (!enable_i || (teardown_i && (st == R_FRAME))) begin
      st <= R_IDLE;
    end else if (sof_start) begin
      st <= R_FRAME;
    end else if (slot_valid_i && (st == R_IFS)) begin
      if (ifs_cnt == 2'd2) st <= R_IDLE;
      else                 ifs_cnt <= ifs_cnt + 2'd1;
    end else if (content_bit && is_eof_last) begin
      st      <= R_IFS;
      ifs_cnt <= 2'd0;
    end
  end

  wire rx_idx_adv = enable_i && !(teardown_i && (st == R_FRAME)) && !sof_start &&
                    !(slot_valid_i && (st == R_IFS)) && content_bit && !is_eof_last;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_idx
    if (!rst_ni)         rx_idx <= 8'd0;
    else if (sof_start)  rx_idx <= 8'd1;
    else if (rx_idx_adv) rx_idx <= rx_idx_p1;
  end

  wire geom_set_ev = enable_i && !(teardown_i && (st == R_FRAME)) && !sof_start &&
                     !(slot_valid_i && (st == R_IFS)) && content_bit && is_dlc_last;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_geom_fixed
    if (!rst_ni)          geom_fixed <= 1'b0;
    else if (sof_start)   geom_fixed <= 1'b0;
    else if (geom_set_ev) geom_fixed <= 1'b1;
  end

  // Domain 2: Bit-stuffing tracker & stuff error
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_stuff
    if (!rst_ni) begin
      run         <= 3'd0;
      lastb       <= 1'b1;
      drop        <= 1'b0;
      err_stuff_o <= 1'b0;
    end else begin
      err_stuff_o <= 1'b0;
      if (sof_start) begin
        run   <= 3'd1;
        lastb <= 1'b0;
        drop  <= 1'b0;
      end else if (stuff_slot) begin
        drop  <= 1'b0;
        if (slot_bit_i == lastb) err_stuff_o <= 1'b1;
        lastb <= slot_bit_i;
        run   <= 3'd1;
      end else if (content_bit && in_stuff_region) begin
        if (slot_bit_i == lastb) begin
          if (run >= 3'd4) drop <= 1'b1;
          else             run  <= run + 3'd1;
        end else begin
          run <= 3'd1;
        end
        lastb <= slot_bit_i;
      end
    end
  end

  // Domain 3: CRC15 accumulator, CRC shift register, CRC check
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc
    if (!rst_ni) begin
      crcval    <= 15'd0;
      crcsh     <= 15'd0;
      crc_ok    <= 1'b0;
      err_crc_o <= 1'b0;
    end else begin
      err_crc_o <= 1'b0;
      if (sof_start) begin
        // can_crc15_next(15'd0, 1'b0) == 15'd0
        crcval <= 15'd0;
        crcsh  <= 15'd0;
        crc_ok <= 1'b0;
      end else if (content_bit) begin
        if (in_crc_fold) crcval <= crc_step_w;
        if (is_crc) begin
          crcsh <= crcsh_next;
          if (is_crc_last) begin
            if (!crc_match) err_crc_o <= 1'b1;
            else            crc_ok    <= 1'b1;
          end
        end
      end
    end
  end

  // Domain 4: Write-once per-frame geometry endpoints
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_geom
    if (!rst_ni) begin
      dlc_q       <= 4'd0;
      dlc_eff_q   <= 4'd0;
      crc0        <= 8'd0;
      crc_end_q   <= 8'd0;
      crc_delim_q <= 8'd0;
      ack_idx     <= 8'd0;
      ack_delim_q <= 8'd0;
      eof_end     <= 8'd0;
      eof_last_q  <= 8'd0;
    end else if (dlc_done_ev) begin
      dlc_q       <= dlcv_w;
      dlc_eff_q   <= dlc_eff_w;
      crc0        <= c0_w;
      crc_end_q   <= c_end_w;
      crc_delim_q <= c_dlm_w;
      ack_idx     <= c_ack_w;
      ack_delim_q <= c_adlm_w;
      eof_last_q  <= c_eofl_w;
      eof_end     <= c_eofe_w;
    end
  end

  // Domain 5a/5b: split narrow ID/IDE/RTR/DLC shift vs byte-sliced 64-bit `datash`
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fields
    if (!rst_ni) begin
      ide_q <= 1'b0; rtr_q <= 1'b0; sw_q <= 1'b0;
      id_q  <= 29'd0; dlcsh <= 4'd0;
    end else if (sof_start) begin
      id_q  <= 29'd0; dlcsh <= 4'd0;
    end else if (content_bit) begin
      if (is_id_hi || is_id_lo) id_q <= {id_q[27:0], slot_bit_i};
      if (is_sw)                sw_q <= slot_bit_i;
      if (is_ide) begin
        ide_q <= slot_bit_i;
        rtr_q <= slot_bit_i ? 1'b0 : sw_q;
      end
      if (is_ext_rtr)           rtr_q <= slot_bit_i;
      if (is_dlc)               dlcsh <= {dlcsh[2:0], slot_bit_i};
    end
  end

  wire datash_sh_en = !sof_start && content_bit && is_data;
  wire rx_done_ev   = content_bit && is_eof_last && crc_ok;
  for (genvar b = 0; b < 8; b++) begin : gen_can_d64_b
    logic sf_b, ds_b, rd_b;
    assign sf_b = sof_start;
    assign ds_b = datash_sh_en;
    assign rd_b = rx_done_ev;
    wire lsb_in = (b == 0) ? slot_bit_i : datash[b*8 - 1];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ds_b
      if (!rst_ni || sf_b) begin end
      if (!rst_ni)   datash[b*8 +: 8] <= 8'd0;
      else if (sf_b) datash[b*8 +: 8] <= 8'd0;
      else if (ds_b) datash[b*8 +: 8] <= {datash[b*8 +: 7], lsb_in};
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ro_b
      if (!rst_ni)   rx_data_o[b*8 +: 8] <= 8'd0;
      else if (rd_b) rx_data_o[b*8 +: 8] <= aligned_data_w[b*8 +: 8];
    end
  end

  // Domain 6: ACK arming & form-error strobe
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ack_err
    if (!rst_ni) begin
      ackq       <= 1'b0;
      err_form_o <= 1'b0;
    end else begin
      err_form_o <= 1'b0;
      if (enable_i && teardown_i && (st == R_FRAME)) begin
        ackq <= 1'b0;
      end else if (sof_start) begin
        ackq <= 1'b0;
      end else if (content_bit) begin
        if (is_crc_delim) begin
          if (!slot_bit_i) err_form_o <= 1'b1;
          if (crc_ok && !tx_active_i && !listen_only_i) ackq <= 1'b1;
        end else if (is_ack) begin
          ackq <= 1'b0;
        end else if (is_ack_delim || is_eof) begin
          if (!slot_bit_i) err_form_o <= 1'b1;
        end
      end
    end
  end

  // Domain 7: Narrow frame completion metadata (`rx_data_o` handled per-byte above)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out
    if (!rst_ni) begin
      rx_valid_o <= 1'b0;
      rx_id_o    <= 29'd0;
      rx_ide_o   <= 1'b0;
      rx_rtr_o   <= 1'b0;
      rx_dlc_o   <= 4'd0;
    end else begin
      rx_valid_o <= rx_done_ev;
      if (rx_done_ev) begin
        rx_id_o  <= ide_q ? id_q : {18'd0, id_q[10:0]};
        rx_ide_o <= ide_q;
        rx_rtr_o <= rtr_q;
        rx_dlc_o <= dlc_q;
      end
    end
  end

endmodule
