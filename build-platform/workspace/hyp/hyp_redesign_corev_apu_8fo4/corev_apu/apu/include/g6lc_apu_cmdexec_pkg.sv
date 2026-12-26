// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Submit-time executor types (hand-written; §6 of
// architecture/uncore/apu-vulkan-engine.md).
//
// A submit entry names up to four command buffers by their cmdrec
// arena index and their ObjTab generational handle {gen,slot} (the
// executor PINs/UNPINs the handle around execution).  Records are
// pulled from cmdrec, every stored handle re-resolved through ObjTab
// (a stale generation loses the submission), and work records are
// issued on the work port with a snapshot of the executor's state
// registers.
package g6lc_apu_cmdexec_pkg;

  import g6lc_apu_cmdrec_pkg::apu_cmdrec_rec_t;

  typedef enum logic [1:0] {
    APU_CMDEXEC_CLS_NOP      = 2'd0,
    APU_CMDEXEC_CLS_STATE    = 2'd1,
    APU_CMDEXEC_CLS_WORK     = 2'd2,
    APU_CMDEXEC_CLS_BARRIER  = 2'd3
  } apu_cmdexec_cls_e;

  typedef struct packed {
    logic [4:0]      fence_idx;         // fence slot, 31 = none
    logic [2:0]      nbufs;             // buffers in this submit (1..4)
    logic [7:0]      ctx;               // ObjTab ctx tag of the
                                        // submitting stream (vnfront's
                                        // ctx_i) — keys the per-context
                                        // sticky fault register and the
                                        // watchdog device-loss pulse
    logic [3:0][31:0] crec;             // §5a G3b-iii: cmdrec
                                        // descriptor word addrs (cbd)
    logic [3:0][31:0] chndl;            // objtab {gen,slot} handles
  } apu_cmdexec_submit_t;

  // §7b exception contract (2026-10-16): execution-time faults are
  // recorded per context in a sticky register word:
  //   {count[15:0], work_id[7:0], code[7:0], pc[15:0], wave[15:0]}
  // count saturates at 0xFFFF; work_id[7:0] is the engine/class tag
  // (APU_SH_WORK_VS/FS low byte for graphics waves, the record ctype
  // low byte otherwise).
  localparam int unsigned APU_CMDEXEC_FAULT_W = 64;

  // executor state registers, snapshotted into every work record
  typedef struct packed {
    logic [31:0]        pipeline;       // bound pipeline {gen,slot}
    logic [7:0][31:0]   dset;           // §7b + Vulkan 1.4: 8 bound descriptor sets
    logic [31:0]        ibo;            // bound index buffer
    logic [31:0]        vtx;            // first bound vertex buffer
    logic [31:0]        vp;             // first viewport imm word
    logic [31:0]        sc;             // first scissor imm word
    logic [15:0]        push;           // push-constant stageFlags word
    logic [31:0]        push_base;      // §7b: PayMem word address of
                                        // the last vkCmdPushConstants payload
    logic [15:0]        push_len;       // §7b: its byte size
    logic               rp_active;
    logic [3:0]         subpass;
    // §12.3 F5: per-set dynamic-offset shadow — 8 sets x 16 dynamic slots
    logic [7:0][15:0][31:0] dyn;
  } apu_cmdexec_state_t;

  typedef struct packed {
    logic [31:0]        ctype;
    apu_cmdexec_state_t snap;
    apu_cmdrec_rec_t    rec;
  } apu_cmdexec_work_t;

  // §12.3 C/5a: Xfer operand descriptor, resolved by the executor's
  // XFER sub-assembly (buffer LOOKUP + bound-memory READSLOT) and valid
  // alongside work_o while the work record is a CopyBuffer/FillBuffer/
  // UpdateBuffer.  All bases are aperture-relative byte offsets; sizes
  // are the operand's effective extent (min(buffer.size, mem.size-off)).
  // The U64 operands (copy regions, dstOffset/size, update data) ride
  // the cmdrec payload arena; the engine replays them via PAYREAD.
  typedef enum logic [3:0] {
    APU_XFER_OP_COPY    = 4'd0,
    APU_XFER_OP_FILL    = 4'd1,
    APU_XFER_OP_UPDATE  = 4'd2,
    // §12.3 C/5b: image-class records — BufferToImage, ImageToBuffer,
    // CopyImage (two image operands), ClearColorImage
    APU_XFER_OP_B2I     = 4'd3,
    APU_XFER_OP_I2B     = 4'd4,
    APU_XFER_OP_I2I     = 4'd5,
    APU_XFER_OP_CLEARI  = 4'd6,
    // T1: vkCmdBlitImage — 20-word VkImageBlit regions; an unscaled,
    // unflipped region runs as I2I, anything else is refused
    APU_XFER_OP_BLIT    = 4'd7,
    // MSAA resolve (vkCmdResolveImage / vkCmdResolveImage2): 17-word
    // VkImageResolve regions — box-averages samples into 1x dst
    APU_XFER_OP_RESOLVE = 4'd8
  } apu_xfer_op_e;

  // §12.3 C/5b: resolved image operand — the image object's layout
  // summary (g6lc_apu_vnfront packs aux={usage,layers,mips,fmt,h,w} and
  // state=layer_bytes>>6 at vkCreateImage) plus its bound aperture
  // base/extent.  All image addressing is aperture-relative bytes.
  typedef struct packed {
    logic [31:0] base;         // aperture byte offset of bound base
    logic [31:0] size;         // bound extent (bytes)
    logic [15:0] w, h;         // mip-0 extent
    logic [7:0]  fmt;          // APU_IMG_FMT_* device format id
    logic [4:0]  mips;         // mipLevels
    logic [11:0] layers;       // arrayLayers, or depth for a 3D image
    logic [1:0]  itype;        // VkImageType: 0=1D 1=2D 2=3D
    // MSAA: log2(sampleCount) {0=1x,1=2x,2=4x}.  layer_bytes is the
    // true per-ARRAY-LAYER stride = samples * plane_bytes, where
    // plane_bytes = Σ_m pitch_m*h_m (pitch=align(w*bpp,64), unchanged).
    // So layer*layer_bytes and layers*layer_bytes stay correct, and the
    // per-sample plane stride is recovered as layer_bytes>>samples.
    // samples=0 makes every addressing expression collapse to the
    // single-sample form.
    logic [1:0]  samples;
    logic [31:0] layer_bytes;  // samples * Σ_m pitch_m*h_m per array layer
  } apu_xfer_img_t;

  // CLEARI doubles as vkCmdClearDepthStencilImage: dst_size[0]=1 marks
  // a depth-stencil clear, src_base carries the depth (fp32 bits) and
  // src_size the stencil; the payload then holds only the 5-word
  // ranges.  A colour clear drives dst_size=0 and keeps its 4 colour
  // words ahead of the ranges.
  typedef struct packed {
    apu_xfer_op_e    op;
    logic [31:0]     pay_base;  // PayMem word address (rec.imm[7])
    logic [15:0]     regions;   // COPY: regionCount (rec.imm[0])
    logic [31:0]     src_base;  // COPY: src buffer aperture offset
    logic [31:0]     src_size;  // COPY: src operand extent (bytes)
    logic [31:0]     dst_base;  // dst buffer aperture offset
    logic [31:0]     dst_size;  // dst operand extent (bytes)
    apu_xfer_img_t   img0;      // B2I dst / I2B+I2I src / CLEAR dst
    apu_xfer_img_t   img1;      // I2I dst
  } apu_xfer_desc_t;

  // per-fence completion status for the WAIT class
  typedef enum logic [1:0] {
    APU_CMDEXEC_FENCE_PENDING     = 2'd0,
    APU_CMDEXEC_FENCE_OK          = 2'd1,
    APU_CMDEXEC_FENCE_DEVICE_LOST = 2'd2
  } apu_cmdexec_fence_e;

  // XFER-class record types: shared by cmdexec operand resolution and
  // vgtop routing.  ResolveImage(_2) is Xfer-routed (3f161b20c) — the
  // xfer engine's RESOLVE op performs the multisample average.
  function automatic logic apu_cmdexec_is_xfer(input logic [31:0] ctype);
    case (ctype)
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_BUFFER_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_FILL_BUFFER_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_UPDATE_BUFFER_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_BUFFER_TO_IMAGE_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_IMAGE_TO_BUFFER_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_IMAGE_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_COPY_IMAGE_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_RESOLVE_IMAGE_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_BLIT_IMAGE_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_BLIT_IMAGE_2_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_CLEAR_COLOR_IMAGE_EXT),
      32'(g6lc_apu_vn_pkg::APU_VN_TYPE_VK_CMD_CLEAR_DEPTH_STENCIL_IMAGE_EXT):
        return 1'b1;
      default:
        return 1'b0;
    endcase
  endfunction

endpackage
