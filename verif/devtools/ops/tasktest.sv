module tasktest;
logic [63:0] d; logic [3:0] c; logic s; logic [1:0] pc; logic [69:0] p0,p1;
task automatic append_byte(
 input logic [7:0] bytev,
 inout logic [63:0] asm_data,
 inout logic [3:0] asm_count,
 inout logic asm_sof,
 inout logic [1:0] prod_count,
 inout logic [69:0] prod0,
 inout logic [69:0] prod1
);
begin
 if (asm_count == 4'd8) begin
  if (prod_count == 2'd0) prod0 = {1'b0, asm_sof, 4'd8, asm_data};
  else prod1 = {1'b0, asm_sof, 4'd8, asm_data};
  prod_count = prod_count + 2'd1;
  asm_count = 4'd0;
  asm_sof = 1'b0;
  asm_data = 64'h0;
 end
 asm_data[asm_count*8 +: 8] = bytev;
 asm_count = asm_count + 4'd1;
end
endtask
initial begin d=0;c=8;s=1;pc=0;p0=0;p1=0; append_byte(8'h55,d,c,s,pc,p0,p1); $display("c=%0d pc=%0d p0=%h",c,pc,p0); end
endmodule
