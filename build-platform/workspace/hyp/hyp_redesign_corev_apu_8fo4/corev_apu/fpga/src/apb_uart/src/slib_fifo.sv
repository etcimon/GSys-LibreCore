// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
//
// UART 16750
//
// Converted to System Verilog by Jonathan Kimmitt
// This version has been partially checked with formality but some bugs remain
// Original Author:   Sebastian Witt
// Date:     14.03.2019
// Version:  1.6
//
// History:  1.0 - Initial version
//           1.1 - THR empty interrupt register connected to RST
//           1.2 - Registered outputs
//           1.3 - Automatic flow control
//           1.4 - De-assert IIR FIFO64 when FIFO is disabled
//           1.5 - Inverted low active outputs when RST is active
//           1.6 - Converted to System Verilog
//
//
// This code is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; either
// version 2.1 of the License, or (at your option) any later version.
//
// This code is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// You should have received a copy of the GNU Lesser General Public
// License along with this library; if not, write to the
// Free Software  Foundation, Inc., 59 Temple Place, Suite 330,
// Boston, MA  02111-1307  USA
//

module slib_fifo # (parameter WIDTH = 8, parameter SIZE_E=6) (
	input wire		CLK,
	input wire		RST,
	input wire		CLEAR,
	input wire		WRITE,
	input wire		READ,
	input wire	[WIDTH - 1:0] 	D,
	output logic	[WIDTH - 1:0] 	Q,
	output logic		EMPTY,
	output logic		FULL,
	output logic	[SIZE_E - 1:0] 	USAGE); // 507
/* design slib_fifo */
/* architecture rtl */
typedef enum {FALSE,TRUE} bool_t; // 527
reg iEMPTY; // 612
reg iFULL; // 612
reg [SIZE_E:0] iWRAddr; // 605
reg [SIZE_E:0] iRDAddr; // 605
reg [SIZE_E:0] init; // 605
reg [SIZE_E - 1:0] iUSAGE; // 605
reg [WIDTH-1:0] iFIFOMem [0:2**SIZE_E-1];
   
localparam int unsigned DEPTH = 1 << SIZE_E;
assign iFULL = (iRDAddr[SIZE_E - 1:0] == iWRAddr[SIZE_E - 1:0]) &&
               (iRDAddr[SIZE_E] != iWRAddr[SIZE_E]);

wire do_wr = (WRITE == 1'b1) && !iFULL;
wire do_rd = (READ  == 1'b1) && !iEMPTY;
wire [SIZE_E:0] wr_next = (CLEAR == 1'b1) ? '0 : (do_wr ? (iWRAddr + 1'b1) : iWRAddr);
wire [SIZE_E:0] rd_next = (CLEAR == 1'b1) ? '0 : (do_rd ? (iRDAddr + 1'b1) : iRDAddr);

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iWRAddr <= '0;
  else             iWRAddr <= wr_next;
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iRDAddr <= '0;
  else             iRDAddr <= rd_next;
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iEMPTY <= 1'b1;
  else             iEMPTY <= (iRDAddr == iWRAddr);
end

for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_fifo_mem
  wire slot_we = do_wr && (iWRAddr[SIZE_E-1:0] == SIZE_E'(gi));
  always_ff @(posedge CLK or posedge RST) begin
    if (RST == 1'b1)    iFIFOMem[gi] <= '0;
    else if (slot_we)   iFIFOMem[gi] <= D;
  end
end

// 2-level read mux keeps 64-entry read cone < 10 FO4 (unpacked 1D array for Yosys/Verilog compatibility).
logic [WIDTH-1:0] rd_mux_q;
if (DEPTH == 64) begin : gen_rd_mux64
  logic [WIDTH-1:0] grp_q [0:7];
  for (genvar gg = 0; gg < 8; gg++) begin : gen_g
    always_comb begin
      unique case (iRDAddr[2:0])
        3'd0: grp_q[gg] = iFIFOMem[gg*8 + 0];
        3'd1: grp_q[gg] = iFIFOMem[gg*8 + 1];
        3'd2: grp_q[gg] = iFIFOMem[gg*8 + 2];
        3'd3: grp_q[gg] = iFIFOMem[gg*8 + 3];
        3'd4: grp_q[gg] = iFIFOMem[gg*8 + 4];
        3'd5: grp_q[gg] = iFIFOMem[gg*8 + 5];
        3'd6: grp_q[gg] = iFIFOMem[gg*8 + 6];
        default: grp_q[gg] = iFIFOMem[gg*8 + 7];
      endcase
    end
  end
  always_comb begin
    unique case (iRDAddr[5:3])
      3'd0: rd_mux_q = grp_q[0];
      3'd1: rd_mux_q = grp_q[1];
      3'd2: rd_mux_q = grp_q[2];
      3'd3: rd_mux_q = grp_q[3];
      3'd4: rd_mux_q = grp_q[4];
      3'd5: rd_mux_q = grp_q[5];
      3'd6: rd_mux_q = grp_q[6];
      default: rd_mux_q = grp_q[7];
    endcase
  end
end else begin : gen_rd_mux_gen
  assign rd_mux_q = iFIFOMem[iRDAddr[SIZE_E - 1:0]];
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) Q <= '0;
  else             Q <= rd_mux_q;
end

wire usage_inc = (READ == 1'b0) && do_wr;
wire usage_dec = (WRITE == 1'b0) && do_rd;
wire [SIZE_E-1:0] usage_p1 = iUSAGE + 1'b1;
wire [SIZE_E-1:0] usage_m1 = iUSAGE - 1'b1;
wire [SIZE_E-1:0] usage_delta = usage_inc ? usage_p1 : (usage_dec ? usage_m1 : iUSAGE);
wire [SIZE_E-1:0] usage_next  = (CLEAR == 1'b1) ? '0 : usage_delta;

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iUSAGE <= '0;
  else             iUSAGE <= usage_next;
end

assign /*432*/ EMPTY = iEMPTY; // 434
assign /*432*/ FULL = iFULL; // 434
assign /*432*/ USAGE = iUSAGE; // 434

endmodule // slib_fifo
