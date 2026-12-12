// Directed testbench for g6lc_pcie_axi_window AR/AW arbitration deadlock fix.
// Reproduces the PCIe ECAM hang: simultaneous AR + AW(+W) valid in W_IDLE must
// NOT wedge — round-robin grants one, then the other; both must complete.
// Conservative constructs: all state module-level (Icarus-friendly).
`timescale 1ns/1ps

module tb_pcie_axi_window;
  localparam integer IDW = 4;
  reg clk = 1'b0;
  reg rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT AXI slave ports ----
  reg  [IDW-1:0] aw_id, ar_id, b_id, r_id;
  reg  [63:0]    aw_addr, ar_addr, w_data, r_data;
  reg  [7:0]     aw_len, ar_len, w_strb;
  reg  [2:0]     aw_size, ar_size;
  reg            aw_valid, w_valid, w_last, ar_valid;
  reg            b_ready, r_ready;
  wire           aw_ready, w_ready, ar_ready, b_valid, r_valid, r_last;
  wire [1:0]     b_resp, r_resp;
  wire [0:0]     b_user, r_user;

  // ---- DUT host port ----
  wire           host_req, host_we, host_ready, host_rvalid;
  wire [27:0]    host_addr;
  wire [31:0]    host_wdata, host_rdata;

  g6lc_pcie_axi_window #(.AxiIdWidth(IDW), .AxiUserWidth(1)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .aw_id_i(aw_id), .aw_addr_i(aw_addr), .aw_len_i(aw_len), .aw_size_i(aw_size),
    .aw_valid_i(aw_valid), .aw_ready_o(aw_ready),
    .w_data_i(w_data), .w_strb_i(w_strb), .w_last_i(w_last),
    .w_valid_i(w_valid), .w_ready_o(w_ready),
    .b_id_o(b_id), .b_resp_o(b_resp), .b_user_o(b_user),
    .b_valid_o(b_valid), .b_ready_i(b_ready),
    .ar_id_i(ar_id), .ar_addr_i(ar_addr), .ar_len_i(ar_len), .ar_size_i(ar_size),
    .ar_valid_i(ar_valid), .ar_ready_o(ar_ready),
    .r_id_o(r_id), .r_data_o(r_data), .r_resp_o(r_resp), .r_last_o(r_last),
    .r_user_o(r_user), .r_valid_o(r_valid), .r_ready_i(r_ready),
    .host_req_o(host_req), .host_we_o(host_we), .host_addr_o(host_addr),
    .host_wdata_o(host_wdata), .host_ready_i(host_ready),
    .host_rdata_i(host_rdata), .host_rvalid_i(host_rvalid)
  );

  // ---- host model ----
  localparam integer HOST_LATENCY = 4;
  integer host_lat;
  reg host_pend;
  reg host_rvalid_r;
  reg [31:0] host_rdata_r;
  assign host_rvalid = host_rvalid_r;
  assign host_rdata  = host_rdata_r;
  assign host_ready  = 1'b1;

  always @(posedge clk) begin
    if (!rst_n) begin
      host_rvalid_r <= 1'b0;
      host_rdata_r  <= 32'hdead_beef;
      host_pend     <= 1'b0;
      host_lat      <= 0;
    end else begin
      host_rvalid_r <= host_pend && (host_lat == HOST_LATENCY);
      if (host_pend) host_lat <= host_lat + 1;
      if (host_req && host_ready && !host_pend) begin
        host_pend <= 1'b1;
        host_lat  <= 0;
      end else if (host_pend && host_lat == HOST_LATENCY) begin
        host_pend <= 1'b0;
        host_lat  <= 0;
      end
    end
  end

  // ---- response-ready drivers ----
  always @(posedge clk) begin
    if (!rst_n) begin b_ready <= 1'b0; r_ready <= 1'b0; end
    else begin b_ready <= 1'b1; r_ready <= 1'b1; end
  end

  // ---- scoreboard / working vars (module level for Icarus) ----
  integer rd_done, wr_done, err_cnt;
  integer t_before, t_i, t_rd0, t_wr0, t_it, t_loop;
  reg saw_ar, saw_aw;
  always @(posedge clk) begin
    if (rst_n) begin
      if (r_valid && r_ready) rd_done <= rd_done + 1;
      if (b_valid && b_ready) wr_done <= wr_done + 1;
    end
  end

  task do_read(input [IDW-1:0] id, input [63:0] addr);
    @(negedge clk);
    ar_id <= id; ar_addr <= addr; ar_len <= 8'd0; ar_size <= 3'd2;
    ar_valid <= 1'b1;
    t_i = 0;
    while (ar_ready !== 1'b1 && t_i < 500) begin @(posedge clk); t_i = t_i + 1; end
    if (ar_ready !== 1'b1) begin
      @(negedge clk); ar_valid <= 1'b0;
      err_cnt = err_cnt + 1; $display("FAIL: ar_ready never (read id=%0d)", id);
    end else begin
      @(negedge clk); ar_valid <= 1'b0;
      t_before = rd_done; t_i = 0;
      while (rd_done <= t_before && t_i < 2000) begin @(posedge clk); t_i = t_i + 1; end
      if (rd_done <= t_before) begin
        err_cnt = err_cnt + 1; $display("FAIL: r handshake timeout (read id=%0d)", id);
      end
    end
  endtask

  task do_write(input [IDW-1:0] id, input [63:0] addr, input [63:0] data);
    @(negedge clk);
    aw_id <= id; aw_addr <= addr; aw_len <= 8'd0; aw_size <= 3'd2;
    w_data <= data; w_strb <= 8'hff; w_last <= 1'b1;
    aw_valid <= 1'b1; w_valid <= 1'b1;
    t_i = 0;
    while (!((aw_ready === 1'b1) && (w_ready === 1'b1)) && t_i < 500) begin
      @(posedge clk); t_i = t_i + 1;
    end
    if (!((aw_ready === 1'b1) && (w_ready === 1'b1))) begin
      @(negedge clk); aw_valid <= 1'b0; w_valid <= 1'b0;
      err_cnt = err_cnt + 1; $display("FAIL: aw/w_ready never (write id=%0d)", id);
    end else begin
      @(negedge clk); aw_valid <= 1'b0; w_valid <= 1'b0;
      t_before = wr_done; t_i = 0;
      while (wr_done <= t_before && t_i < 2000) begin @(posedge clk); t_i = t_i + 1; end
      if (wr_done <= t_before) begin
        err_cnt = err_cnt + 1; $display("FAIL: b handshake timeout (write id=%0d)", id);
      end
    end
  endtask

  initial begin
    aw_id='0; aw_addr='0; aw_len='0; aw_size='0; aw_valid=0;
    w_data='0; w_strb='0; w_last=0; w_valid=0;
    ar_id='0; ar_addr='0; ar_len='0; ar_size='0; ar_valid=0;
    b_ready=0; r_ready=0;
    rd_done=0; wr_done=0; err_cnt=0;
    repeat (6) @(posedge clk);
    rst_n = 1'b1;
    repeat (6) @(posedge clk);

    $display("=== TEST 1: single read ===");
    do_read(4'd1, 64'h6100_0100);
    $display("  rd_done=%0d err=%0d", rd_done, err_cnt);

    $display("=== TEST 2: single write ===");
    do_write(4'd2, 64'h6100_0200, 64'h1234_5678);
    $display("  wr_done=%0d err=%0d", wr_done, err_cnt);

    $display("=== TEST 3: AR+AW simultaneous (deadlock repro) ===");
    saw_ar = 0; saw_aw = 0;
    t_before = rd_done; t_rd0 = wr_done;   // reuse: t_before=rd, t_rd0=wr snapshot
    @(negedge clk);
    ar_id<=4'd3; ar_addr<=64'h6100_0300; ar_len<=8'd0; ar_size<=3'd2; ar_valid<=1'b1;
    aw_id<=4'd4; aw_addr<=64'h6100_0400; aw_len<=8'd0; aw_size<=3'd2;
    w_data<=64'hdead_c0de; w_strb<=8'hff; w_last<=1'b1;
    aw_valid<=1'b1; w_valid<=1'b1;
    t_it = 0;
    while (t_it < 600) begin
      @(posedge clk);
      if (ar_valid && ar_ready) saw_ar <= 1'b1;
      if (aw_valid && aw_ready && w_ready) saw_aw <= 1'b1;
      t_it = t_it + 1;
      if (saw_ar && saw_aw) t_it = 600;
    end
    @(negedge clk); ar_valid<=0; aw_valid<=0; w_valid<=0;
    if (!(saw_ar && saw_aw)) begin
      err_cnt = err_cnt + 1;
      $display("FAIL T3: not both accepted (saw_ar=%0b saw_aw=%0b)", saw_ar, saw_aw);
    end else begin
      $display("  both AR+AW accepted (round-robin) OK");
    end
    t_it = 0;
    while (!((rd_done > t_before) && (wr_done > t_rd0)) && t_it < 3000) begin
      @(posedge clk); t_it = t_it + 1;
    end
    if (!((rd_done > t_before) && (wr_done > t_rd0))) begin
      err_cnt = err_cnt + 1;
      $display("FAIL T3: completions timeout rd=%0d wr=%0d", rd_done, wr_done);
    end else begin
      $display("  both completed rd_done=%0d wr_done=%0d", rd_done, wr_done);
    end

    $display("=== TEST 4: sustained AR+AW stream (no starvation) ===");
    t_rd0 = rd_done; t_wr0 = wr_done;
    for (t_loop = 0; t_loop < 16; t_loop = t_loop + 1) begin
      do_read (4'd8, 64'h6100_1000 + t_loop*64'h100);
      do_write(4'd9, 64'h6100_2000 + t_loop*64'h100, 64'h1000+t_loop);
    end
    t_it = 0;
    while (!((rd_done >= t_rd0+16) && (wr_done >= t_wr0+16)) && t_it < 30000) begin
      @(posedge clk); t_it = t_it + 1;
    end
    if (!((rd_done >= t_rd0+16) && (wr_done >= t_wr0+16))) begin
      err_cnt = err_cnt + 1;
      $display("FAIL T4: stream incomplete rd+%0d wr+%0d", rd_done-t_rd0, wr_done-t_wr0);
    end else $display("  stream 16x(rd+wr) complete");

    $display("===================================");
    $display("RESULT: errors=%0d  rd_done=%0d  wr_done=%0d", err_cnt, rd_done, wr_done);
    if (err_cnt==0) $display("*** ALL TESTS PASSED ***");
    else           $display("*** FAILURES: %0d ***", err_cnt);
    $finish;
  end

  initial begin #3_000_000; $display("GLOBAL TIMEOUT"); $finish; end
endmodule
