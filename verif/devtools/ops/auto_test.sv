module auto_test(input logic clk, input logic [3:0] d, output logic [3:0] q);
  always_comb begin
    automatic logic seen = 1'b0;
    for (int unsigned p = 0; p < 4; p++) begin
      if (d[p] && seen) q[p] = 1'b0; else q[p] = d[p];
      if (d[p]) seen = 1'b1;
    end
  end
endmodule
