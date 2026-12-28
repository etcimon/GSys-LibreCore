// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// CAN transmit bit-stream machine (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Replaces content() random bit-indexing (7 subtractors + 64:1 mux) and *8
// multiplier with an MSB-first packed header+data shift register (102b) and
// CRC shift register (15b), zero-adder stuff-run detection, precomputed
// frame-geometry endpoints, and isolated always_ff domains (H-RL1/H-PT1/A134).

module g6lc_can_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        enable_i,
    input  logic        loopback_i,
    input  logic        busoff_i,
    input  logic        slot_valid_i,
    input  logic        slot_bit_i,
    input  logic        rx_idle_i,
    input  logic        teardown_i,
    input  logic        tx_req_i,
    input  logic [28:0] tx_id_i,
    input  logic        tx_ide_i,
    input  logic        tx_rtr_i,
    input  logic [3:0]  tx_dlc_i,
    input  logic [63:0] tx_data_i,
    output logic        busy_o,
    output logic        done_o,
    output logic        nack_o,
    output logic        arb_lost_o,
    output logic        drive_o,
    output logic        err_bit_o
);

  logic         active;
  logic [7:0]   bit_idx;
  logic [7:0]   crc0;
  logic [7:0]   crc_m1_q;      // crc0 - 1
  logic [7:0]   crc_end_q;     // crc0 + 14
  logic [7:0]   eof_start_q;   // crc0 + 18 (eof_end - 7)
  logic [7:0]   eof_last_q;    // crc0 + 24 (eof_end - 1)
  logic [7:0]   arb_end;
  logic [7:0]   ack_idx;
  logic         drv;
  logic         stuffslot;
  logic [2:0]   run;
  logic         lastc;
  logic [101:0] hdr_data_sh_q; // bit_idx 1..crc0-1 MSB-first at [101]
  logic [14:0]  crcval;
  logic [14:0]  crc_sh_q;

  assign busy_o  = active;
  assign drive_o = active && !drv && enable_i;

  // Launch geometry (0 multipliers: dlc_eff << 3)
  wire        launch_now  = enable_i && !active && tx_req_i && !busoff_i &&
                            !teardown_i && rx_idle_i && slot_valid_i && slot_bit_i;
  wire [3:0]  tx_dlc_eff  = (tx_rtr_i || (tx_dlc_i == 4'd0)) ? 4'd0 :
                            (tx_dlc_i[3] ? 4'd8 : tx_dlc_i);
  wire [7:0]  launch_c0   = (tx_ide_i ? 8'd39 : 8'd19) + {1'b0, tx_dlc_eff, 3'b000};
  wire [101:0] launch_sh  = tx_ide_i
      ? {tx_id_i[28:18], 1'b1, 1'b1, tx_id_i[17:0], tx_rtr_i, 2'b00, tx_dlc_i, tx_data_i}
      : {tx_id_i[10:0], tx_rtr_i, 1'b0, 1'b0, tx_dlc_i, tx_data_i, 20'd0};

  // Active slot qualifiers
  wire active_slot = enable_i && active && !teardown_i && slot_valid_i;
  wire abort_td    = enable_i && active && teardown_i;

  // Layer 1: parallel evaluation of the ending bit (no blocking locals)
  wire in_stuff_region = (bit_idx <= crc_end_q);
  wire in_arb_window   = (bit_idx >= 8'd1) && (bit_idx <= arb_end);
  wire at_ack          = (bit_idx == ack_idx);
  wire in_eof_window   = (bit_idx >= eof_start_q);
  wire at_eof_last     = (bit_idx == eof_last_q);
  wire in_body_chk     = !in_arb_window && !at_ack && (bit_idx != 8'd0) && !in_eof_window;

  wire loss_w    = !stuffslot && in_arb_window && drv && !slot_bit_i;
  wire arb_err_w = !stuffslot && in_arb_window && !drv && slot_bit_i;
  wire ack_err_w = !stuffslot && !in_arb_window && at_ack && slot_bit_i && !loopback_i;
  wire bdy_err_w = !stuffslot && in_body_chk && (drv != slot_bit_i);
  wire eof_abt_w = !stuffslot && !in_arb_window && !at_ack && in_eof_window && !slot_bit_i;

  wire is_loss_w = loss_w;
  wire is_err_w  = arb_err_w || ack_err_w || bdy_err_w;
  wire abort_w   = loss_w || is_err_w || eof_abt_w;

  wire done_now     = active_slot && !abort_w && !stuffslot && at_eof_last;
  wire stuff_exit   = active_slot && !abort_w && stuffslot;
  wire normal_step  = active_slot && !abort_w && !stuffslot && !at_eof_last;

  // Inline 1-XOR-level CRC15 step (poly 0x4599)
  wire        crc_fb     = drv ^ crcval[14];
  wire [14:0] crc_step_w = {
    crcval[13] ^ crc_fb, crcval[12], crcval[11], crcval[10],
    crcval[9]  ^ crc_fb, crcval[8],  crcval[7]  ^ crc_fb, crcval[6] ^ crc_fb,
    crcval[5],           crcval[4],  crcval[3]  ^ crc_fb, crcval[2] ^ crc_fb,
    crcval[1],           crcval[0],  crc_fb
  };
  wire        fold_crc    = (bit_idx < crc0);
  wire [14:0] crc_next_w  = fold_crc ? crc_step_w : crcval;

  // Zero-adder stuff trigger: (drv == lastc) && (run == 3'd4) <=> run2 == 5
  wire        same_run    = (drv == lastc);
  wire        insert_stf  = normal_step && in_stuff_region && same_run && (run == 3'd4) && (bit_idx < eof_last_q);
  wire        adv_content = stuff_exit || (normal_step && !insert_stf && (bit_idx < eof_last_q));

  // Next content bit selection (0 subtractors!)
  wire        lt_crc_m1   = (bit_idx < crc_m1_q);
  wire        eq_crc_m1   = (bit_idx == crc_m1_q);
  wire        lt_crc_end  = (bit_idx < crc_end_q);
  wire        next_cbit_w = lt_crc_m1  ? hdr_data_sh_q[101] :
                            eq_crc_m1  ? (stuffslot ? crc_sh_q[14] : crc_next_w[14]) :
                            lt_crc_end ? crc_sh_q[14] : 1'b1;

  // Domain 1: Active state, bit_idx, stuffslot, drv
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      active    <= 1'b0;
      bit_idx   <= 8'd0;
      stuffslot <= 1'b0;
      drv       <= 1'b1;
    end else if (!enable_i) begin
      active <= 1'b0;
      drv    <= 1'b1;
    end else if (launch_now) begin
      active    <= 1'b1;
      bit_idx   <= 8'd0;
      stuffslot <= 1'b0;
      drv       <= 1'b0; // SOF dominant
    end else if (abort_td || (active_slot && abort_w) || done_now) begin
      active <= 1'b0;
      drv    <= 1'b1;
    end else if (insert_stf) begin
      stuffslot <= 1'b1;
      drv       <= ~drv;
    end else if (adv_content) begin
      if (stuff_exit) stuffslot <= 1'b0;
      bit_idx <= bit_idx + 8'd1;
      drv     <= next_cbit_w;
    end
  end

  // Domain 2: Write-once per-frame geometry
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_geom
    if (!rst_ni) begin
      crc0        <= 8'd0;
      crc_m1_q    <= 8'd0;
      crc_end_q   <= 8'd0;
      ack_idx     <= 8'd0;
      eof_start_q <= 8'd0;
      eof_last_q  <= 8'd0;
      arb_end     <= 8'd0;
    end else if (launch_now) begin
      crc0        <= launch_c0;
      crc_m1_q    <= launch_c0 - 8'd1;
      crc_end_q   <= launch_c0 + 8'd14;
      ack_idx     <= launch_c0 + 8'd16;
      eof_start_q <= launch_c0 + 8'd18;
      eof_last_q  <= launch_c0 + 8'd24;
      arb_end     <= tx_ide_i ? 8'd32 : 8'd12;
    end
  end

  // Domain 3: Header+data MSB-first shift register
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hdr_sh
    if (!rst_ni) begin
      hdr_data_sh_q <= 102'd0;
    end else if (launch_now) begin
      hdr_data_sh_q <= launch_sh;
    end else if (adv_content && lt_crc_m1) begin
      hdr_data_sh_q <= {hdr_data_sh_q[100:0], 1'b0};
    end
  end

  // Domain 4a/4b: split `crcval` vs `crc_sh_q` with flat 1-bit strobes (<10.5 FO4!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc_val
    if (!rst_ni)          crcval <= 15'd0;
    else if (launch_now)  crcval <= 15'd0;
    else if (normal_step) crcval <= crc_next_w;
  end

  wire csh_load_stf = !launch_now && insert_stf && eq_crc_m1;
  wire csh_load_sh1 = !launch_now && !csh_load_stf && adv_content && eq_crc_m1 && !stuffslot;
  wire csh_step_sh1 = !launch_now && !csh_load_stf && adv_content &&
                      ((eq_crc_m1 && stuffslot) || (!lt_crc_m1 && lt_crc_end));
  wire csh_any_we   = launch_now || csh_load_stf || csh_load_sh1 || csh_step_sh1;
  wire [14:0] csh_nxt = ({15{csh_load_stf}} & crc_next_w) |
                        ({15{csh_load_sh1}} & {crc_next_w[13:0], 1'b0}) |
                        ({15{csh_step_sh1}} & {crc_sh_q[13:0],   1'b0});

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc_sh
    if (!rst_ni)         crc_sh_q <= 15'd0;
    else if (csh_any_we) crc_sh_q <= csh_nxt;
  end

  // Domain 5: Stuffing run-length tracker
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_run
    if (!rst_ni) begin
      run   <= 3'd0;
      lastc <= 1'b1;
    end else if (launch_now) begin
      run   <= 3'd0;
      lastc <= 1'b1;
    end else if (stuff_exit) begin
      lastc <= drv;
      run   <= 3'd1;
    end else if (normal_step && in_stuff_region) begin
      lastc <= drv;
      run   <= same_run ? (run + 3'd1) : 3'd1;
    end
  end

  // Domain 6: Status pulses
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pulses
    if (!rst_ni) begin
      done_o     <= 1'b0;
      nack_o     <= 1'b0;
      arb_lost_o <= 1'b0;
      err_bit_o  <= 1'b0;
    end else begin
      done_o     <= done_now;
      nack_o     <= abort_td || (active_slot && abort_w);
      arb_lost_o <= active_slot && is_loss_w;
      err_bit_o  <= active_slot && is_err_w;
    end
  end

endmodule
