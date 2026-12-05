module tb;
 logic clk=0,rst_n=0,req=0,we=0,rv,er,irq,resetp,txe,rxe,ce; logic[15:0] addr=0; logic[31:0] wd=0,rd; logic[1:0] usedev=0;
 logic [127:0] vd,va,vu; logic[31:0] vn; logic[1:0] vrdy,qen,np;
 always #5 clk=~clk;
 g6lc_net_virtio_mmio #(.NumQueues(2),.QueueDepth(8)) dut(.clk_i(clk),.rst_ni(rst_n),.testmode_i(0),.link_up_i(1),.req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wd),.wstrb_i(4'hf),.rdata_o(rd),.rvalid_o(rv),.error_o(er),.irq_o(irq),.vq_desc_o(vd),.vq_avail_o(va),.vq_used_o(vu),.vq_num_o(vn),.vq_ready_o(vrdy),.queue_enable_o(qen),.notify_pending_o(np),.notify_clear_i(2'b0),.reset_pulse_o(resetp),.tx_csum_en_o(txe),.rx_csum_en_o(rxe),.used_event_i(usedev),.config_event_i(1'b0),.debug_status_o());
 task wr(input logic[15:0] a,input logic[31:0] d); begin @(negedge clk); addr=a;wd=d;we=1;req=1; @(negedge clk); req=0;we=0; end endtask
 task rr(input logic[15:0] a,output logic[31:0] d); begin @(negedge clk); addr=a;we=0;req=1; #1 d=rd; @(negedge clk); req=0; end endtask
 initial begin logic[31:0] lo,hi,st,erx;
  repeat(3) @(negedge clk); rst_n=1;
  wr(16'h70,0); wr(16'h70,1); wr(16'h70,3);
  wr(16'h14,0); rr(16'h10,lo); wr(16'h24,0); wr(16'h20,lo);
  wr(16'h14,1); rr(16'h10,hi); wr(16'h24,1); wr(16'h20,hi);
  wr(16'h70,8'h0b); rr(16'h70,st);
  $display("lo=%x hi=%x st=%x",lo,hi,st);
  if((st&8)!=0) $display("PASS feature negotiation"); else $display("FAIL feature negotiation");
  $finish;
 end
endmodule
