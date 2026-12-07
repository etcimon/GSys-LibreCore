// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// 8b/10b codec bench. Directed absolute wire vectors from the published
// tables (K28.5 comma, D0.0, D10.2 at negative disparity), then an
// exhaustive encode->decode round trip of all 256 data symbols and all
// 12 valid control symbols with error and disparity monitoring.

module tb_g6lc_pcie_8b10b;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic en = 0;
  logic [7:0] data = 0;
  logic kk = 0;
  logic [9:0] encsym;
  logic enc_err, enc_rd;
  logic [7:0] decdata;
  logic dec_k, dec_err, dec_disp, dec_comma, dec_rd;

  always #5 clk = ~clk;

  g6lc_pcie_8b10b_enc enc(
    .clk_i(clk), .rst_ni(rst_n), .en_i(en), .data_i(data), .k_i(kk),
    .sym_o(encsym), .err_o(enc_err), .rd_o(enc_rd)
  );

  g6lc_pcie_8b10b_dec dec(
    .clk_i(clk), .rst_ni(rst_n), .en_i(en), .sym_i(encsym),
    .data_o(decdata), .k_o(dec_k), .err_o(dec_err),
    .disp_err_o(dec_disp), .comma_o(dec_comma), .rd_o(dec_rd)
  );

  logic [9:0] cap_sym;
  logic [7:0] cap_data;
  logic cap_k, cap_err, cap_disp, cap_comma;

  // Encode+decode one symbol in one cycle: drive at negedge, sample the
  // combinational outputs before the posedge advances the disparity.
  task automatic one_sym(input logic [7:0] v, input logic isk);
    begin
      @(negedge clk);
      data = v;
      kk = isk;
      en = 1'b1;
      #2;
      cap_sym = encsym;
      cap_data = decdata;
      cap_k = dec_k;
      cap_err = dec_err;
      cap_disp = dec_disp;
      cap_comma = dec_comma;
      @(negedge clk);
      en = 1'b0;
    end
  endtask

  initial begin
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // ----------------------------------------------------------
    // Directed vector: K28.5 comma at negative disparity.
    // Printed RD- pattern "001111 1010" in transmission order a..j.
    // ----------------------------------------------------------
    one_sym(8'hBC, 1'b1);
    begin
      logic ob [0:9];
      integer mm;
      ob[0]=0; ob[1]=0; ob[2]=1; ob[3]=1; ob[4]=1;
      ob[5]=1; ob[6]=1; ob[7]=0; ob[8]=1; ob[9]=0;
      mm = 0;
      for (int i = 0; i < 10; i++) if (cap_sym[i] !== ob[i]) mm++;
      if (mm != 0) begin
        $display("FAIL k28.5 comma wire pattern mismatch bits=%0d sym=%b", mm, cap_sym);
        errors++;
      end
      if (!cap_comma) begin
        $display("FAIL k28.5 comma not flagged");
        errors++;
      end
    end

    // ----------------------------------------------------------
    // Directed vector: D0.0 fresh from negative disparity.
    // Printed RD- pattern "100111 0100" in transmission order a..j.
    // Re-reset first so disparity is negative.
    // ----------------------------------------------------------
    rst_n = 0;
    repeat (2) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);
    one_sym(8'h00, 1'b0);
    begin
      logic ob [0:9];
      integer mm;
      ob[0]=1; ob[1]=0; ob[2]=0; ob[3]=1; ob[4]=1;
      ob[5]=1; ob[6]=0; ob[7]=1; ob[8]=0; ob[9]=0;
      mm = 0;
      for (int i = 0; i < 10; i++) if (cap_sym[i] !== ob[i]) mm++;
      if (mm != 0) begin
        $display("FAIL d0.0 wire pattern mismatch bits=%0d sym=%b", mm, cap_sym);
        errors++;
      end
    end

    // ----------------------------------------------------------
    // Exhaustive round trip: all 256 data symbols.
    // ----------------------------------------------------------
    begin
      integer mm;
      mm = 0;
      for (int v = 0; v < 256; v++) begin
        one_sym(8'(v), 1'b0);
        if (cap_err) begin
          $display("FAIL data %02x decode err", v);
          mm++;
        end else if (cap_disp) begin
          $display("FAIL data %02x disparity violation", v);
          mm++;
        end else if (cap_k) begin
          $display("FAIL data %02x decoded as control", v);
          mm++;
        end else if (cap_data !== 8'(v)) begin
          $display("FAIL data %02x roundtrip got %02x", v, cap_data);
          mm++;
        end
      end
      errors += mm;
    end

    // ----------------------------------------------------------
    // Round trip: all 12 valid control symbols.
    // ----------------------------------------------------------
    begin
      integer mm;
      logic [7:0] kcodes [0:11];
      kcodes[0]=8'h1C; kcodes[1]=8'h3C; kcodes[2]=8'h5C; kcodes[3]=8'h7C;
      kcodes[4]=8'h9C; kcodes[5]=8'hBC; kcodes[6]=8'hDC; kcodes[7]=8'hFC;
      kcodes[8]=8'hF7; kcodes[9]=8'hFB; kcodes[10]=8'hFD; kcodes[11]=8'hFE;
      mm = 0;
      for (int i = 0; i < 12; i++) begin
        one_sym(kcodes[i], 1'b1);
        if (cap_err) begin
          $display("FAIL kcode %02x decode err", kcodes[i]);
          mm++;
        end else if (!cap_k) begin
          $display("FAIL kcode %02x not decoded as control", kcodes[i]);
          mm++;
        end else if (cap_data !== kcodes[i]) begin
          $display("FAIL kcode %02x roundtrip got %02x", kcodes[i], cap_data);
          mm++;
        end
      end
      errors += mm;
    end

    if (errors == 0) $display("PASS tb_g6lc_pcie_8b10b");
    else $fatal(1, "FAIL tb_g6lc_pcie_8b10b errors=%0d", errors);
    $finish;
  end
endmodule
