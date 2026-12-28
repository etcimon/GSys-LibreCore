// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Native checkpoint platform providers (native-composition.md §4). One
// discovery slot reads the stick's synthetic v1 ("STRM") descriptor through
// the descriptor bus; a model descriptor responder answers it combinationally
// from the bound stick's published geometry. The five provider facts feed
// plat_in.providers_ready; present/identity_valid/protection_ok/module_id and
// the mapping/reset generations are the live platform views consumed by the
// endpoint. Policy update is issued once per mapping generation after all
// providers are ready and held until the policy's update_ready acknowledges.
//
// Init/drain ownership (documented hypothesis resolution): discovery's
// init_done is bound to an independent model-stick init that completes
// immediately — it must NOT depend on the endpoint's initialized_o or a
// deadlock results (endpoint waits on providers_ready which waits on init).
// drain_i is supplied by the harness producer-drain observation.
module g6lc_storamic_native_providers #(
  parameter int unsigned DebounceCycles = 4,
  parameter int unsigned PowerTimeout = 64,
  parameter int unsigned DescTimeout = 64,
  parameter int unsigned InitTimeout = 256,
  parameter int unsigned DescMaxWords = 32,
  parameter logic [63:0] MaxRamBytes = 64'hFFFF_FFFF_FFFF_FFFF,
  parameter logic [63:0] MaxFlashBytes = 64'hFFFF_FFFF_FFFF_FFFF,
  // Bound-stick geometry the descriptor advertises and the binding check uses.
  parameter logic [63:0] ModelBytes = 64'h4_0000,     // 256 KiB default window
  parameter logic [63:0] RawFlashBytes = 64'h1000,    // checkpoint raw flash
  parameter logic [31:0] EraseBytes = 32'd4096,
  parameter logic [31:0] Identity = 32'h5354_4D31,    // "STM1"
  // Alternate stick presented when desc_alt_i is set (bench hot-swap): a
  // different identity with the same geometry.
  parameter logic [31:0] AltIdentity = 32'h5354_4D32, // "STM2"
  // Provider fact 5 statics: the bounded hart is resync-capable by construction.
  parameter bit ResyncCapable = 1'b1,
  parameter logic [3:0] SupportedProfile = 4'h1
) (
  input logic clk_i, rst_ni, testmode_i,
  // Slot pads/trigger page (presence, power-good; profile strap is tied to the
  // model profile inside — there is no real strap pin on the model stick).
  input logic presence_i,
  input logic power_good_i,
  // Lifecycle controls from the harness (checkpoint quiesce drain, fault clear).
  input logic quiesce_req_i, drain_i, fault_clear_i,
  // Selects which stick answers the descriptor bus (sampled by discovery on
  // its next descriptor read, i.e. effective at the next insertion).
  input logic desc_alt_i,
  // Reset generation: owned by the platform power/reset controller (POR-only
  // counter), presented here unchanged.
  input logic [31:0] reset_generation_i,
  // Provider fact 0 live term: the transaction-policy path (origin transport,
  // route) is intact. Provider fact 4 live term: no pause/gate error latched.
  input logic txn_policy_ok_i,
  input logic pause_error_i,
  // Policy update_ready loopback (plat_out.update_ready) for the hold-until-
  // accepted handshake.
  input logic update_ready_i,
  // Provider-side plat_in fields.
  output logic [4:0] providers_ready_o,
  output logic present_o,
  output logic identity_valid_o,
  output logic protection_ok_o,
  output logic [159:0] module_id_o,
  output logic [31:0] mapping_generation_o,
  output logic [31:0] reset_generation_o,
  output logic update_valid_o,
  output logic [31:0] update_policy_o
);
  import g6lc_storamic_discovery_pkg::*;
  import g6lc_storamic_region_pkg::*;

  // ---- model descriptor (static: every field is a parameter) ----
  // Word layout per discovery_pkg: 0 magic,1 ver|len,2 ident,3 flags,
  // 4/5 ram lo/hi,6/7 reserved,8/9 flash lo/hi,10 erase,11 checksum(0-sum).
  localparam int unsigned DescLen = 12;
  localparam logic [31:0] DescFlags =
      32'h7 | (32'(SupportedProfile) << 8);   // RAM|flash|persist | profile
  localparam logic [31:0] DescWord1 = (32'(DescVersion) << 16) | 32'(DescLen);
  localparam logic [31:0] DescBaseSum =
      DescMagic + DescWord1 + DescFlags +
      ModelBytes[31:0] + ModelBytes[63:32] +
      RawFlashBytes[31:0] + RawFlashBytes[63:32] + EraseBytes;
  localparam logic [31:0] DescCsum0 = 32'd0 - (DescBaseSum + Identity);
  localparam logic [31:0] DescCsum1 = 32'd0 - (DescBaseSum + AltIdentity);

  // ---- descriptor responder: H-RL7 precomputed constant LUT (zero runtime adders)
  logic desc_req, desc_valid;
  logic [7:0] desc_addr;
  logic [31:0] desc_data;
  logic desc_error;
  assign desc_valid = desc_req;         // static descriptor: always available
  assign desc_error = 1'b0;
  always_comb begin : p_desc_lut
    desc_data = '0;
    if (desc_addr[7:4] == 4'h0) begin
      unique case (desc_addr[3:0])
        4'd0:  desc_data = DescMagic;
        4'd1:  desc_data = DescWord1;
        4'd2:  desc_data = desc_alt_i ? AltIdentity : Identity;
        4'd3:  desc_data = DescFlags;
        4'd4:  desc_data = ModelBytes[31:0];
        4'd5:  desc_data = ModelBytes[63:32];
        4'd8:  desc_data = RawFlashBytes[31:0];
        4'd9:  desc_data = RawFlashBytes[63:32];
        4'd10: desc_data = EraseBytes;
        4'd11: desc_data = desc_alt_i ? DescCsum1 : DescCsum0;
        default: desc_data = '0;
      endcase
    end
  end

  // ---- init: independent model-stick init, completes one cycle after req ----
  logic init_req, init_done, init_error;
  logic init_done_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) init_done_q <= 1'b0;
    else init_done_q <= init_req;
  end
  assign init_done = init_done_q;
  assign init_error = 1'b0;

  // ---- power_good synchronizer for the live protection fact ----
  logic pg_sync;
  g6lc_storamic_sync #(.Width(1)) i_pg (
    .clk_i, .rst_ni, .testmode_i, .in_i(power_good_i), .out_o(pg_sync)
  );

  // ---- discovery slot ----
  state_t state;
  fault_t fault;
  slot_desc_t slot_desc;
  logic ram_ready, flash_ready, persist_cap, fault_event, ready_event;
  logic [63:0] flash_bytes, erase_bytes;
  logic power_en;
  g6lc_storamic_discovery #(
    .DebounceCycles(DebounceCycles), .PowerTimeout(PowerTimeout),
    .DescTimeout(DescTimeout), .InitTimeout(InitTimeout),
    .DescMaxWords(DescMaxWords), .MaxRamBytes(MaxRamBytes),
    .MaxFlashBytes(MaxFlashBytes), .SupportedProfile(SupportedProfile)
  ) i_disc (
    .clk_i, .rst_ni, .testmode_i,
    .presence_i(presence_i), .profile_strap_i(SupportedProfile),
    .power_good_i(power_good_i), .power_en_o(power_en),
    .desc_req_o(desc_req), .desc_addr_o(desc_addr),
    .desc_valid_i(desc_valid), .desc_data_i(desc_data), .desc_error_i(desc_error),
    .init_req_o(init_req), .init_done_i(init_done), .init_error_i(init_error),
    .quiesce_req_i(quiesce_req_i), .drain_i(drain_i), .fault_clear_i(fault_clear_i),
    .state_o(state), .fault_o(fault), .slot_desc_o(slot_desc),
    .ram_ready_o(ram_ready), .flash_ready_o(flash_ready),
    .persist_ready_o(), .persist_cap_o(persist_cap),
    .flash_bytes_o(flash_bytes), .erase_bytes_o(erase_bytes),
    .fault_event_o(fault_event), .ready_event_o(ready_event)
  );

  // ---- provider facts (H-PT3 16-bit chunked compares + A134 companion flag) ----
  logic persist_ready;
  logic protection;
  logic binding;
  logic resume;
  wire ram_eq_w = (slot_desc.ram_bytes[15:0]  == ModelBytes[15:0])  &&
                  (slot_desc.ram_bytes[31:16] == ModelBytes[31:16]) &&
                  (slot_desc.ram_bytes[47:32] == ModelBytes[47:32]) &&
                  (slot_desc.ram_bytes[63:48] == ModelBytes[63:48]);
  localparam bit FlashPow2 = (RawFlashBytes != 64'd0) &&
                             ((RawFlashBytes & (RawFlashBytes - 64'd1)) == 64'd0);
  localparam int unsigned FlashSh = (RawFlashBytes > 64'd1) ? $clog2(RawFlashBytes) : 0;
  logic flash_ge_w;
  if (FlashPow2 && (FlashSh < 64)) begin : gen_fl_pow2
    assign flash_ge_w = |flash_bytes[63:FlashSh];
  end else begin : gen_fl_gen
    assign flash_ge_w = (flash_bytes >= RawFlashBytes);
  end

  assign persist_ready = persist_cap;
  assign protection = persist_ready && pg_sync;
  assign binding = slot_desc.present && ram_eq_w && flash_ge_w;
  assign resume = ResyncCapable && !pause_error_i;

  // Mapping generation: 16-bit carry-segmented incrementer + A134 `mgen_unsent_q`
  // companion flag (eliminates 32-bit `mapping_generation_q != sent_gen_q` compare!).
  logic [31:0] mapping_generation_q;
  logic        mgen_unsent_q;
  wire [16:0]  mgen_lo_inc = {1'b0, mapping_generation_q[15:0]} + 17'd1;
  wire [15:0]  mgen_hi_inc = mapping_generation_q[31:16] + 16'(mgen_lo_inc[16]);
  wire         mgen_all1   = (&mapping_generation_q[15:0]) && (&mapping_generation_q[31:16]);
  wire         mgen_adv    = ready_event && !mgen_all1;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mgen
    if (!rst_ni) begin
      mapping_generation_q <= '0;
    end else if (mgen_adv) begin
      mapping_generation_q <= {mgen_hi_inc, mgen_lo_inc[15:0]};
    end
  end

  assign present_o = (state != Absent) && (state != Fault);
  wire id_nz_w = (|slot_desc.identity[15:0]) || (|slot_desc.identity[31:16]);
  assign identity_valid_o = slot_desc.present && id_nz_w;
  assign protection_ok_o = protection;
  assign module_id_o = {slot_desc.identity, slot_desc.ram_bytes, flash_bytes};
  assign mapping_generation_o = mapping_generation_q;
  assign reset_generation_o = reset_generation_i;

  assign providers_ready_o = {
    resume,
    binding,
    protection,
    slot_desc.present && id_nz_w,
    slot_desc.present && txn_policy_ok_i
  };

  // ---- policy update: once per mapping generation, held until accepted ----
  logic [31:0] sent_gen_q;
  logic providers_all;
  assign providers_all  = &providers_ready_o;
  assign update_valid_o = providers_all && mgen_unsent_q;
  assign update_policy_o = mapping_generation_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_sent_gen
    if (!rst_ni) begin
      sent_gen_q    <= '0;
      mgen_unsent_q <= 1'b0;
    end else begin
      if (mgen_adv)                      mgen_unsent_q <= 1'b1;
      else if (update_valid_o && update_ready_i) begin
        sent_gen_q    <= mapping_generation_q;
        mgen_unsent_q <= 1'b0;
      end
    end
  end

  // pragma translate_off
  initial begin
    if (SupportedProfile > 4'h7)
      $fatal(1, "STORAMIC_NATIVE_PROVIDERS_PROFILE");  // bit[11] must stay 0
    if (ModelBytes == 0 || RawFlashBytes == 0 || EraseBytes == 0 ||
        (EraseBytes & (EraseBytes - 1)) != 0)
      $fatal(1, "STORAMIC_NATIVE_PROVIDERS_GEOMETRY");
  end
  // pragma translate_on
endmodule
