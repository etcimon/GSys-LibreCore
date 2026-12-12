// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_apu_tile_buf;
  logic clk, rst_n, acquire, release_lock, discard;
  logic [3:0] op;
  logic [7:0] p;
  logic [2:0] mrt;
  logic [1:0] rate;
  logic [31:0] data, expected, zmin;
  wire [31:0] pixel, rgba;
  wire valid, resolved, reject_z, granted, dirty;
  int errors, reads, resolves;

  g6lc_apu_tile_buf #(.Enable(1'b1), .TileMrts(8)) dut (
    .clk_i(clk), .rst_ni(rst_n), .tile_clear_i(op == 0),
    .clear_color_i(data), .clear_depth_i(32'h3f800000), .dont_care_wr_i(discard),
    .px_valid_i(op == 1 || op == 2 || op == 4), .px_we_i(op != 2),
    .px_mrt_i(mrt), .px_is_depth_i(op == 4), .px_x_i(p[3:0]), .px_y_i(p[7:4]),
    .vrs_rate_i(rate), .px_wdata_i(data), .px_rdata_o(pixel), .px_rvalid_o(valid),
    .hiz_quad_i({p[7:6],p[3:2]}), .hiz_z_min_i(zmin), .hiz_reject_o(reject_z),
    .fsi_acq_i(acquire), .fsi_rel_i(release_lock), .fsi_px_i(p), .fsi_granted_o(granted),
    .res_en_i(op == 3), .res_mrt_i(mrt), .res_qx_i(p[3:1]), .res_qy_i(p[7:5]),
    .res_valid_o(resolved), .res_rgba_o(rgba), .tile_dirty_o(dirty)
  );

  task automatic tick;
    #1 clk = 1;
    #1 clk = 0;
    #1;
  endtask

  task automatic check(input logic ok, input string label);
    if (ok !== 1'b1) begin
      if (errors < 8) $display("FAIL %s mrt=%0d pixel=%h", label, mrt, p);
      errors++;
    end
  endtask

  initial begin
    int fd;
    clk = 0; rst_n = 0; op = 5; p = 0; mrt = 0; rate = 0;
    acquire = 0; release_lock = 0; discard = 0;
    data = 32'h3e800000; zmin = 32'h3f000000;
    tick();
    rst_n = 1;
    op = 4;
    tick();
    check(!reject_z, "partial quad after reset");
    op = 0;
    tick();
    op = 4;
    for (int i = 0; i < 16; i++) begin
      p = {2'b0,i[3:2],2'b0,i[1:0]};
      tick();
      check(reject_z == (i == 15), "quad coverage");
    end
    op = 5; zmin = data;
    tick();
    check(!reject_z, "LEQUAL equality");
    zmin = 32'h7fc00000;
    tick();
    check(!reject_z, "unordered depth");
    op = 4; data = 32'h3f400000; zmin = 32'h3f000000;
    tick();
    check(!reject_z, "farther overwrite");
    op = 5; acquire = 1;
    tick();
    check(!granted, "interlock contention");
    acquire = 0; release_lock = 1; discard = 1;
    tick();
    check(granted && !dirty, "release and discard");
    release_lock = 0; discard = 0;
    fd = $fopen("tile.vec", "r");
    if (fd == 0) $fatal(1, "missing Rust vectors");
    while ($fscanf(fd, "%h %h %h %h %h %h", op, p, mrt, rate, data, expected) == 6) begin
      tick();
      check(dirty && !valid && resolved == (op == 3), "response timing");
      if (op == 2) begin
        op = 5;
        tick();
        check(valid && pixel == expected, "read");
        reads++;
      end else if (op == 3) begin
        check(rgba == expected, "RGBA8 average");
        resolves++;
      end
    end
    $fclose(fd);
    if (errors != 0 || reads != 2048 || resolves != 512)
      $fatal(1, "errors=%0d reads=%0d resolves=%0d", errors, reads, resolves);
    $display("PASS tile reads=%0d resolves=%0d", reads, resolves);
    $finish;
  end
endmodule
