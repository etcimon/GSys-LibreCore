// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// APU memory-port protocol (apu_mp) — §6c Settled bullet 1.
// One shared word port per requester over a single AXI master
// (g6lc_apu_apmem).  dom selects the address domain:
//   0 = absolute guest byte address (virtqueue control queue)
//   1 = aperture-relative byte offset (virtio-gpu resource/shm window)
// Semantics: a requester holds req_valid until req_ready; at most one
// request is outstanding per requester; a request produces a response
// stream closed by a last-flagged rsp_valid pulse (writes included, after
// the AXI B beat).  rsp.err means zero data, no usable beat, and a
// counted fault.
//
// §14.1 bursts: beats==0/1 is a single beat (unchanged).  beats>=2 is a
// burst of 8-byte beats — a read returns beats rsp_valid pulses (last on
// the final beat); a write streams wdata/wstrb per beat through the
// req_valid/req_ready handshake (req_ready is a per-beat accept strobe)
// and returns one rsp_valid pulse after the B beat.
package g6lc_apu_mp_pkg;
  typedef struct packed {
    logic [3:0]  beats;
    logic        dom;
    logic        we;
    logic [63:0] addr;
    logic [63:0] wdata;
    logic [7:0]  wstrb;
  } apu_mp_req_t;

  typedef struct packed {
    logic        last;
    logic [63:0] rdata;
    logic        err;
  } apu_mp_rsp_t;

  // The record SRAM covers only the first 64 KiB of raster scratch.
  // Vertex entries follow the whole allocation, including DRAM-backed rings.
  localparam int unsigned APU_MP_RAST_SCRATCH_BYTES = 128 * 1024;
  function automatic logic [63:0] apu_mp_vtx_base(input logic [31:0] scratch);
    return {32'b0, scratch} + 64'(APU_MP_RAST_SCRATCH_BYTES);
  endfunction

  localparam int unsigned
    APU_MP_PUB  = 0,
    APU_MP_VQ   = 1,
    APU_MP_CTL  = 2,
    APU_MP_OBJ  = 3,
    APU_MP_PUMP = 4,
    APU_MP_SH   = 5,
    APU_MP_RAST = 6,
    // §5a G3b-iii: cmdexec's indirect-command fetches (DrawIndirect/
    // DrawIndexedIndirect/DispatchIndirect operand words out of the
    // bound buffer's aperture extent)
    APU_MP_EXEC = 7,
    APU_MP_N    = 8;
endpackage
