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

module uart_receiver(
	input wire		CLK,
	input wire		RST,
	input wire		RXCLK,
	input wire		RXCLEAR,
	input wire	[1:0] 	WLS,
	input wire		STB,
	input wire		PEN,
	input wire		EPS,
	input wire		SP,
	input wire		SIN,
	output logic		PE,
	output logic		FE,
	output logic		BI,
	output logic	[7:0] 	DOUT,
	output logic		RXFINISHED); // 507
/* design uart_receiver */
/* architecture rtl */
typedef enum {FALSE,TRUE} bool_t; // 527
typedef enum logic [2:0] {IDLE,
START,
DATA,
PAR,
STOP,
MWAIT} state_type; // 674
state_type CState, NState; // 908
reg [3:0] iBaudCount; // 605
reg iBaudCountClear; // 612
reg iBaudStep; // 612
reg iBaudStepD; // 612
reg iFilterClear; // 612
reg iFSIN; // 612
reg iFStopBit; // 612
reg iParity; // 612
reg iParityReceived; // 612
reg [3:0] iDataCount; // 900
reg iDataCountInit; // 612
reg iDataCountFinish; // 612
reg iRXFinished; // 612
reg iFE; // 612
reg iBI; // 612
reg iNoStopReceived; // 612
reg [7:0] iDOUT; // 605
slib_counter #(.WIDTH(4)) RX_BRC (
	.CLK(CLK),
	.RST(RST),
	.CLEAR(iBaudCountClear),
	.LOAD( 1'b0),
	.ENABLE(RXCLK),
	.DOWN( 1'b0),
	.D(4'b0000),
	.Q(iBaudCount),
	.OVERFLOW(iBaudStep)); // 879
slib_mv_filter #(.WIDTH(4),.THRESHOLD(10)) RX_MVF (
	.CLK(CLK),
	.RST(RST),
	.SAMPLE(RXCLK),
	.CLEAR(iFilterClear),
	.D(SIN),
	.Q(iFSIN)); // 879
slib_input_filter #(.SIZE(4)) RX_IFSB (
	.CLK(CLK),
	.RST(RST),
	.CE(RXCLK),
	.D(SIN),
	.Q(iFStopBit)); // 879

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) iBaudStepD <= 1'b0;
  else             iBaudStepD <= iBaudStep;
end

assign iFilterClear = iBaudStepD | iBaudCountClear;
assign iParity      = (^iDOUT) ^ (~EPS);

wire step_bit = (iBaudStep == 1'b1) && (iDataCountFinish == 1'b0);
always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) begin
    iDataCount <= '0;
  end else if (iDataCountInit == 1'b1) begin
    iDataCount <= '0;
  end else if (step_bit) begin
    iDataCount <= iDataCount + 4'd1;
  end
end

for (genvar gb = 0; gb < 8; gb++) begin : gen_idout_bits
  always_ff @(posedge CLK or posedge RST) begin
    if (RST == 1'b1)                 iDOUT[gb] <= 1'b0;
    else if (iDataCountInit == 1'b1) iDOUT[gb] <= 1'b0;
    else if (step_bit && (iDataCount == 4'(gb))) iDOUT[gb] <= iFSIN;
  end
end

assign iDataCountFinish =
    ((WLS == 2'b00) && (iDataCount == 4'd5)) |
    ((WLS == 2'b01) && (iDataCount == 4'd6)) |
    ((WLS == 2'b10) && (iDataCount == 4'd7)) |
    ((WLS == 2'b11) && (iDataCount == 4'd8));

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) CState <= IDLE;
  else             CState <= NState;
end

always_comb begin
  NState          = IDLE;
  iBaudCountClear = 1'b0;
  iDataCountInit  = 1'b0;
  iRXFinished     = 1'b0;
  case (CState)
    IDLE: begin
      if (SIN == 1'b0) NState = START;
      iBaudCountClear = 1'b1;
      iDataCountInit  = 1'b1;
    end
    START: begin
      iDataCountInit = 1'b1;
      if (iBaudStep == 1'b1) begin
        if (iFSIN == 1'b0) NState = DATA;
      end else begin
        NState = START;
      end
    end
    DATA: begin
      if (iDataCountFinish == 1'b1) begin
        NState = (PEN == 1'b1) ? PAR : STOP;
      end else begin
        NState = DATA;
      end
    end
    PAR: begin
      NState = (iBaudStep == 1'b1) ? STOP : PAR;
    end
    STOP: begin
      if (iBaudCount[3] == 1'b1) begin
        iRXFinished = 1'b1;
        NState      = (iFStopBit == 1'b0) ? MWAIT : IDLE;
      end else begin
        NState = STOP;
      end
    end
    MWAIT: begin
      if (SIN == 1'b0) NState = MWAIT;
    end
    default: ;
  endcase
end

always_ff @(posedge CLK or posedge RST) begin
  if (RST == 1'b1) begin
    PE              <= 1'b0;
    iParityReceived <= 1'b0;
  end else begin
    if ((CState == PAR) && (iBaudStep == 1'b1)) begin
      iParityReceived <= iFSIN;
    end
    if (PEN == 1'b1) begin
      PE <= (SP == 1'b1) ? ((EPS ^ iParityReceived) == 1'b0) : (iParity != iParityReceived);
    end else begin
      PE              <= 1'b0;
      iParityReceived <= 1'b0;
    end
  end
end

assign /*903*/ iNoStopReceived = iFStopBit ==  1'b0 && (CState == STOP) ?  1'b1 :   1'b0; // 905
assign /*903*/ iBI = (iDOUT == 8'b00000000 && iParityReceived ==  1'b0) && iNoStopReceived ==  1'b1 ?  1'b1 :   1'b0; // 905
assign /*903*/ iFE = iNoStopReceived ==  1'b1 ?  1'b1 :   1'b0; // 905
assign /*432*/ DOUT = iDOUT; // 434
assign /*432*/ BI = iBI; // 434
assign /*432*/ FE = iFE; // 434
assign /*432*/ RXFINISHED = iRXFinished; // 434
endmodule
