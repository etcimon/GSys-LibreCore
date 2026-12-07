// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

// Ring-walker bench: a small host-memory model holds a ring of TRBs.
// The bench produces TRBs with the cycle bit matching initial CCS=1, then
// verifies the walker stops at a cycle-mismatched TRB (producer not posted)
// and follows a link TRB with toggle-cycle back to the base.

module tb_g6lc_xhci_ring_walk;
  logic clk = 0;
  logic rst_n = 0;
  int errors = 0;

  logic start = 0, advance = 0;
  logic [63:0] mem_addr;
  logic mem_req;
  logic [127:0] mem_data;
  logic mem_valid = 0;
  logic trb_valid, trb_cycle, trb_is_link, trb_link_tc, stopped;
  logic [3:0] trb_type;
  logic [127:0] trb_data;
  logic [63:0] dq_ptr;
  logic ccs;

  always #5 clk = ~clk;

  g6lc_xhci_ring_walk #(.TRB_COUNT(4)) dut(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .ring_base_i(64'h1000), .start_i(start), .advance_i(advance),
    .mem_addr_o(mem_addr), .mem_req_o(mem_req), .mem_data_i(mem_data), .mem_valid_i(mem_valid),
    .trb_valid_o(trb_valid), .trb_type_o(trb_type), .trb_cycle_o(trb_cycle),
    .trb_is_link_o(trb_is_link), .trb_link_tc_o(trb_link_tc), .trb_data_o(trb_data),
    .dq_ptr_o(dq_ptr), .ccs_o(ccs), .stopped_o(stopped)
  );

  // memory model: 4 TRB slots at 0x1000..0x103F
  logic [127:0] ring_mem [0:3];

  // one-cycle-latency memory response
  // respond one cycle after the first cycle of a request (edge-detected,
  // since the walker holds mem_req until data arrives)
  logic req_d = 0;
  logic serving = 0;
  logic [63:0] pend_addr;
  always @(posedge clk) begin
    mem_valid <= 1'b0;
    req_d <= mem_req;
    if (mem_req && !req_d && !serving) begin
      serving <= 1'b1;
      pend_addr <= mem_addr;
    end else if (serving) begin
      mem_valid <= 1'b1;
      mem_data <= ring_mem[(pend_addr - 64'h1000) >> 4];
      serving <= 1'b0;
    end
  end

  // helper: dword3 with type and cycle: bits[111:106]=type, bit96=cycle, bit97=tc
  function automatic logic [127:0] mk_trb(input logic [5:0] typ, input logic cyc, input logic tc);
    logic [127:0] t;
    begin
      t = 128'd0;
      t[111:106] = typ;
      t[96] = cyc;
      t[97] = tc;
      return t;
    end
  endfunction

  initial begin
    for (int i = 0; i < 4; i++) ring_mem[i] = 128'd0;
    repeat (4) @(negedge clk);
    rst_n = 1;
    repeat (2) @(negedge clk);

    // TRB0: normal (type 1), cycle 1. TRB1: normal cycle 1.
    // TRB2: cycle 0 -> producer not posted. TRB3: link w/ toggle, cycle 1.
    ring_mem[0] = mk_trb(6'd1, 1'b1, 1'b0);
    ring_mem[1] = mk_trb(6'd1, 1'b1, 1'b0);
    ring_mem[2] = mk_trb(6'd1, 1'b0, 1'b0);
    ring_mem[3] = mk_trb(6'd6, 1'b1, 1'b1);

    start = 1;
    @(negedge clk);
    start = 0;

    // wait for first TRB present
    wait (trb_valid || stopped);
    repeat (1) @(negedge clk);
    if (!trb_valid || trb_type !== 4'h1 || !trb_cycle || dq_ptr !== 64'h1000) begin
      $display("FAIL ring: first trb valid=%0d type=%0d cyc=%0d ptr=%h", trb_valid, trb_type, trb_cycle, dq_ptr);
      errors++;
    end

    // consume TRB0, expect TRB1
    advance = 1;
    @(negedge clk);
    advance = 0;
    wait (trb_valid || stopped);
    repeat (1) @(negedge clk);
    if (!trb_valid || dq_ptr !== 64'h1010) begin
      $display("FAIL ring: second trb valid=%0d ptr=%h", trb_valid, dq_ptr);
      errors++;
    end

    // consume TRB1, expect stop at cycle-mismatched TRB2
    advance = 1;
    @(negedge clk);
    advance = 0;
    wait (trb_valid || stopped);
    repeat (1) @(negedge clk);
    if (!stopped || trb_valid) begin
      $display("FAIL ring: should be stopped at mismatched TRB stopped=%0d valid=%0d", stopped, trb_valid);
      errors++;
    end

    // producer posts TRB2 (flip its cycle bit to 1); walker polls on advance
    ring_mem[2] = mk_trb(6'd1, 1'b1, 1'b0);
    advance = 1;
    @(negedge clk);
    advance = 0;
    wait (trb_valid);
    repeat (1) @(negedge clk);
    if (!trb_valid || dq_ptr !== 64'h1020) begin
      $display("FAIL ring: posted trb valid=%0d ptr=%h", trb_valid, dq_ptr);
      errors++;
    end

    // consume TRB2; next is link TRB at 0x1030 with toggle. Consume it:
    // walker should return to base with ccs flipped.
    advance = 1;
    @(negedge clk);
    advance = 0;
    wait (trb_is_link || trb_valid);
    repeat (1) @(negedge clk);
    advance = 1;
    @(negedge clk);
    advance = 0;
    repeat (6) @(negedge clk);
    if (dq_ptr !== 64'h1000 || ccs !== 1'b0) begin
      $display("FAIL ring: after link ptr=%h ccs=%0d", dq_ptr, ccs);
      errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_xhci_ring_walk");
    else $fatal(1, "FAIL tb_g6lc_xhci_ring_walk errors=%0d", errors);
    $finish;
  end
endmodule
