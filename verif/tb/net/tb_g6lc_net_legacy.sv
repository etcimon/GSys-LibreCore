// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT

module tb_g6lc_net_legacy;
  logic clk=0,rst_n=0;
  logic req=0,we=0; logic [15:0] addr=0; logic [63:0] wd=0; logic [7:0] ws=8'hff;
  logic [63:0] rd; logic rv,er,irq;
  logic tv,tr=1,tl; logic [7:0] td;
  logic rxv=0,rxr,rxl=0,rxe=0; logic [7:0] rxd=0; logic [15:0] rxlen=0;
  logic [7:0] frame[0:59]; logic [7:0] txcap[0:63]; int txn=0; int errors=0; int i;
  logic [63:0] tmp,expv;

  always #5 clk=~clk;
  g6lc_net_legacy dut(.clk_i(clk),.rst_ni(rst_n),.req_i(req),.we_i(we),.addr_i(addr),.wdata_i(wd),.wstrb_i(ws),
    .rdata_o(rd),.rvalid_o(rv),.error_o(er),.irq_o(irq),.phy_mdio_i(1'b1),.phy_mdio_o(),.phy_mdio_oe_o(),.phy_mdc_o(),
    .tx_valid_o(tv),.tx_ready_i(tr),.tx_data_o(td),.tx_last_o(tl),
    .rx_valid_i(rxv),.rx_ready_o(rxr),.rx_data_i(rxd),.rx_last_i(rxl),.rx_error_i(rxe),.rx_len_i(rxlen));

  always @(posedge clk) if(tv&&tr) begin txcap[txn]=td; txn++; end

  task automatic wr(input logic [15:0] a,input logic [63:0] d,input logic [7:0] strobe);
    begin @(negedge clk); addr=a; wd=d; ws=strobe; we=1; req=1; @(negedge clk); req=0; we=0; ws=8'hff; end
  endtask
  task automatic rr(input logic [15:0] a,output logic [63:0] d);
    begin @(negedge clk); addr=a; we=0; req=1; #1 d=rd; @(negedge clk); req=0; end
  endtask
  task automatic chk(input logic [63:0] got,input logic [63:0] exp,input string name);
    begin if(got!==exp) begin $display("FAIL %s got %016x exp %016x",name,got,exp); errors++; end end
  endtask
  task automatic rxbyte(input logic [7:0] b,input logic last);
    begin @(negedge clk); rxd=b; rxl=last; rxv=1; @(negedge clk); rxv=0; rxl=0; end
  endtask

  initial begin
    frame[0]=8'hd0; frame[1]=8'hd1; frame[2]=8'hd2; frame[3]=8'hd3; frame[4]=8'hd4; frame[5]=8'hd5;
    frame[6]=8'ha0; frame[7]=8'ha1; frame[8]=8'ha2; frame[9]=8'ha3; frame[10]=8'ha4; frame[11]=8'ha5;
    frame[12]=8'h08; frame[13]=8'h00; for(i=14;i<60;i++) frame[i]=8'h0;
    repeat(4) @(negedge clk); rst_n=1;

    rr(16'h0800,tmp); chk(tmp,{32'h0,32'h00890702},"reset maclo");
    wr(16'h0808,{32'h0,32'h00c02301},8'hff); // preserve high MAC bytes; promiscuous + irq enable

    // Store the 14-byte frame into the legacy TX buffer through the bus.
    tmp=0; for(i=0;i<8;i++) tmp[i*8 +: 8]=frame[i]; wr(16'h1000,tmp,8'hff);
    tmp=0; for(i=0;i<6;i++) tmp[i*8 +: 8]=frame[8+i]; wr(16'h1008,tmp,8'h3f);
    wr(16'h0810,{52'h0,12'd14},8'hff);
    repeat(40) @(negedge clk);
    if(txn!=14) begin $display("FAIL legacy tx bytes %0d exp 14",txn); errors++; end
    for(i=0;i<14 && i<txn;i++) if(txcap[i]!==frame[i]) begin $display("FAIL legacy tx byte %0d got %02x exp %02x",i,txcap[i],frame[i]); errors++; end

    for(i=0;i<60;i++) rxbyte(frame[i],i==59);
    repeat(8) @(negedge clk);
    if(irq!==1'b1) begin $display("FAIL legacy rx irq"); errors++; end
    rr(16'h0830,tmp); chk(tmp,64'h3010,"rsr first packet");
    rr(16'h0840,tmp); chk(tmp,64'd64,"rx packet length includes fcs length");
    rr(16'h4000,tmp);
    expv=0; for(i=0;i<8;i++) expv[i*8 +: 8]=frame[i];
    chk(tmp,expv,"rx memory first bytes");
    wr(16'h0830,64'h1,8'hff);
    repeat(2) @(negedge clk);
    if(irq!==1'b0) begin $display("FAIL legacy irq consume clear"); errors++; end

    // A second packet must use slot 1. This covers the eight-entry ring-wrap
    // discipline rather than only the reset-state first slot.
    for(i=0;i<60;i++) rxbyte(frame[i],i==59);
    repeat(8) @(negedge clk);
    if(irq!==1'b1) begin $display("FAIL legacy second rx irq"); errors++; end
    rr(16'h0830,tmp); chk(tmp,64'h3021,"rsr second packet");
    rr(16'h0848,tmp); chk(tmp,64'd64,"second rx packet length");
    rr(16'h4800,tmp);
    expv=0; for(i=0;i<8;i++) expv[i*8 +: 8]=frame[i];
    chk(tmp,expv,"second rx memory first bytes");
    wr(16'h0830,64'h2,8'hff);
    repeat(2) @(negedge clk);
    if(irq!==1'b0) begin $display("FAIL legacy second irq consume clear"); errors++; end

    if(errors==0) $display("PASS tb_g6lc_net_legacy");
    else $fatal(1,"FAIL tb_g6lc_net_legacy errors=%0d",errors);
    $finish;
  end
endmodule
