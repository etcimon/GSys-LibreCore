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

module uart_baudgen(
	input wire		CLK,
	input wire		RST,
	input wire		CE,
	input wire		CLEAR,
	input wire	[15:0] 	DIVIDER,
	output logic		BAUDTICK); // 507
/* design uart_baudgen */
/* architecture rtl */
typedef enum {FALSE,TRUE} bool_t; // 527
reg [15:0] iCounter; // 605

wire [15:0] div_m1 = $unsigned(DIVIDER) - 16'd1;
wire [15:0] cnt_m1 = iCounter - 16'd1;
wire        cnt_z  = (iCounter == 16'd0);
logic [15:0] cnt_next;

for (genvar gb = 0; gb < 2; gb++) begin : gen_cnt_next
  logic cz_b, clr_b, ce_b;
  assign cz_b  = cnt_z;
  assign clr_b = (CLEAR == 1'b1);
  assign ce_b  = (CE == 1'b1);
  wire [7:0] active_b = clr_b ? 8'd0 : (ce_b ? cnt_m1[8*gb +: 8] : iCounter[8*gb +: 8]);
  assign cnt_next[8*gb +: 8] = cz_b ? div_m1[8*gb +: 8] : active_b;
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) BAUDTICK <= 1'b0;
  else             BAUDTICK <= cnt_z;
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iCounter <= 16'd0;
  else             iCounter <= cnt_next;
end

endmodule // uart_baudgen
