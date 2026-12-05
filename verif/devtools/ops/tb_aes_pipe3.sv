// r127 AesPipe3 miter: aes(AesPipe3=0) vs aes(AesPipe3=1) must produce the
// SAME result one cycle later (3-stage = 2-stage + 1). Drives every XLEN64
// AES/SHA result-mux arm with random operands + orig_instr, plus directed
// all-ops sweep. Prints mismatches; exits nonzero on any.
`timescale 1ns/1ps
module tb_aes_pipe3;
  import config_pkg::*;
  import g6lc_core_pkg::*;

  // Minimal fu_data_t covering every field aes.sv reads.
  typedef struct packed {
    fu_op    operation;
    logic [63:0] operand_a;
    logic [63:0] operand_b;
  } my_fu_data_t;

  localparam config_pkg::g6lc_cfg_t Cfg =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);

  logic        clk = 1'b0;
  logic        rst_n = 1'b0;
  my_fu_data_t fd;
  logic [5:0]  orig;
  logic [Cfg.XLEN-1:0] r0, r3, r0_d;

  aes #(.G6LCCfg(Cfg), .fu_data_t(my_fu_data_t), .AesPipe3(1'b0)) u0 (
      .clk_i(clk), .rst_ni(rst_n), .fu_data_i(fd),
      .orig_instr_aes(orig), .result_o(r0));
  aes #(.G6LCCfg(Cfg), .fu_data_t(my_fu_data_t), .AesPipe3(1'b1)) u3 (
      .clk_i(clk), .rst_ni(rst_n), .fu_data_i(fd),
      .orig_instr_aes(orig), .result_o(r3));

  // 3-stage result must equal 2-stage result delayed by exactly one cycle.
  always_ff @(posedge clk) r0_d <= r0;

  int unsigned cyc = 0, checked = 0, bad = 0;
  logic [63:0] lfsr = 64'h243F6A8885A308D3;
  function automatic logic [63:0] rnd;
    lfsr = {lfsr[62:0], lfsr[63] ^ lfsr[61] ^ lfsr[60] ^ lfsr[56]};
    return lfsr;
  endfunction

  // XLEN64 result-mux arms (fu_op enum members).
  fu_op ops[$] = '{
    AES64ES, AES64ESM, AES64DS, AES64DSM, AES64IM, AES64KS1I, AES64KS2,
    SHA256SIG0, SHA256SIG1, SHA256SUM0, SHA256SUM1,
    SHA512SIG0, SHA512SIG1, SHA512SUM0, SHA512SUM1,
    AES32ESI, AES32DSI, SHA512SIG0H, SHA512SUM1R   // non-XLEN64 -> default arm
  };

  always #5 clk = ~clk;

  initial begin
    fd = '0; orig = '0;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    // Directed: every op, a few operand/orig combos.
    for (int i = 0; i < ops.size(); i++) begin
      for (int k = 0; k < 3; k++) begin
        fd.operation = ops[i];
        fd.operand_a = 64'hFEDCBA9876543210 ^ (64'(i) << 32) ^ 64'(k);
        fd.operand_b = 64'h0123456789ABCDEF ^ (64'(k) << 40);
        orig        = 6'(i * 7 + k * 3);
        @(posedge clk); #1;
      end
    end
    // Random storm.
    for (int i = 0; i < 20000; i++) begin
      fd.operation = ops[i % ops.size()];
      fd.operand_a = rnd();
      fd.operand_b = rnd();
      orig        = 6'(rnd());
      @(posedge clk); #1;
    end

    repeat (8) @(posedge clk);
    $display("TB_AES_PIPE3 checked=%0d bad=%0d", checked, bad);
    if (bad != 0) $fatal(1, "aes AesPipe3 mismatch");
    $finish;
  end

  // Sample on negedge (after comb settles) once both pipelines are live.
  always @(negedge clk) begin
    if (rst_n && cyc > 6) begin
      checked <= checked + 1;
      if (r3 !== r0_d) begin
        bad <= bad + 1;
        if (bad < 20)
          $display("MISMATCH cyc=%0d r3=%016h r0_d=%016h", cyc, r3, r0_d);
      end
    end
    cyc <= cyc + 1;
  end
endmodule
