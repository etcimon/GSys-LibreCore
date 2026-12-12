// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Shared types for the virtio-gpu transport path (§6b of
// architecture/uncore/apu-vulkan-engine.md): the descriptor-chain
// element vgctl consumes, the UAPI opcode/response/blob constants the
// control processor answers with, and the Venus ring status bits the
// pump publishes through the shared-memory window.
//
// The UAPI values come from the pinned Resolute kernel
// include/uapi/linux/virtio_gpu.h; the ring status bits are Mesa's
// vn_ring (VNRING_*), which the driver polls on.

package g6lc_apu_vg_pkg;

  // One virtqueue descriptor element for the control chain: {addr,
  // len, write}.  n_desc <= 4 per chain element.
  typedef struct packed {
    logic [63:0] addr;
    logic [31:0] len;
    logic        write;
    logic [30:0] pad;
  } apu_vg_desc_t;

  localparam int unsigned APU_VG_MAX_DESC = 4;

  // Guest-physical base/extent of the Venus shared-memory window the
  // aperture allocator carves into pages.  Must equal the
  // virtio-mmio ShmEn SHM id 1 (HOST_VISIBLE) window published by
  // g6lc_apu_virtio_mmio (APU_SHM_BASE/APU_SHM_BYTES); kept local so
  // the vg engines do not depend on g6lc_apu_pkg.
  // G3b-i (§5a "Implementation decisions (2026-10-15)"): the aperture
  // grew 32 -> 128 MiB; the vgpages bitmap manages only the first
  // APU_VG_MANAGED_BYTES (guest window + ALLOC_PRIV arena) at
  // 4 KiB page density while the upper region is the static
  // objmem/PayMem carve the bitmap never hands out.
  // §5a revision 2026-10-16 (API-X4): the guest window grew
  // 24 -> 64 MiB and managed 32 -> 72 MiB — five concurrent Venus
  // devices pin ~57 MiB of MAPPABLE blob extents, which a 24 MiB
  // window could not hold (guest drm_mm ENOSPC before any virtio
  // request).  APU_VG_AP_WORD_W widens with the aperture.
  // 2026-11-09 (CTS memory.binding): the ALLOC_PRIV arena grew
  // 8 -> 32 MiB and managed 72 -> 96 MiB — CTS binds 10 device-local
  // VkDeviceMemory of ~1 MiB+1 each (~10.5 MiB) which an 8 MiB arena
  // could not hold (VK_ERROR_OUT_OF_DEVICE_MEMORY).  The growth is
  // taken from the objmem/PayMem static carve's slack (objmem+pay
  // uses ~21 MiB of the former 56 MiB carve); APU_OBJMEM_OFF moves up
  // to the new managed boundary and still fits under APU_VG_SHM_BYTES.
  localparam logic [63:0] APU_VG_SHM_BASE  = 64'h8200_0000;
  localparam logic [63:0] APU_VG_SHM_BYTES = 64'h0800_0000;
  localparam logic [63:0] APU_VG_MANAGED_BYTES = 64'h0600_0000;
  localparam int unsigned APU_VG_PAGES     = 24576;
  localparam int unsigned APU_VG_PAGE_BYTES =
      32'(APU_VG_MANAGED_BYTES / APU_VG_PAGES);
  // §12.3 F5: the guest kernel's shm drm_mm owns MAP_BLOB placement
  // over the whole advertised window and cannot see the device bitmap —
  // a device-internal allocation in the guest range collides at
  // ALLOC_AT (ERR_UNSPEC).  The top of the window is therefore a
  // device-private arena (APU_VGPAGES_OP_ALLOC_PRIV) and SHM_LEN
  // reports only APU_VG_GUEST_BYTES so the kernel's allocator can
  // never select it.  APU_VG_GUEST_BYTES must equal the SHM_LEN VREG
  // published by g6lc_apu_virtio_mmio (APU_SHM_GUEST_BYTES).
  localparam logic [63:0] APU_VG_GUEST_BYTES = 64'h0400_0000;  // 64 MiB
  localparam int unsigned APU_VG_GUEST_PAGES =
      32'(APU_VG_GUEST_BYTES / APU_VG_PAGE_BYTES);
  localparam int unsigned APU_VG_PRIV_PAGES  =
      APU_VG_PAGES - APU_VG_GUEST_PAGES;
  // aperture word-address width (aperture-relative byte offset >> 2)
  localparam int unsigned APU_VG_AP_WORD_W = $clog2(32'(APU_VG_SHM_BYTES / 4));

  // ---- virtio_gpu_ctrl_type / response types (UAPI) ----------------
  // Display / 2D / scanout plane (decoupled from Vulkan/Venus so Linux
  // KMS, fbcon, Wayland/X11 compositors, and GLES windowing operate
  // independently of Vulkan WSI):
  localparam logic [31:0] APU_VG_GET_DISPLAY_INFO  = 32'h0100;
  localparam logic [31:0] APU_VG_RESOURCE_CREATE_2D = 32'h0101;
  localparam logic [31:0] APU_VG_UNREF             = 32'h0102;
  localparam logic [31:0] APU_VG_SET_SCANOUT       = 32'h0103;
  localparam logic [31:0] APU_VG_RESOURCE_FLUSH    = 32'h0104;
  localparam logic [31:0] APU_VG_TRANSFER_2D       = 32'h0105;
  localparam logic [31:0] APU_VG_ATTACH_BACKING    = 32'h0106;
  localparam logic [31:0] APU_VG_DETACH_BACKING    = 32'h0107;
  localparam logic [31:0] APU_VG_GET_CAPSET_INFO   = 32'h0108;
  localparam logic [31:0] APU_VG_GET_CAPSET        = 32'h0109;
  localparam logic [31:0] APU_VG_GET_EDID          = 32'h010A;
  localparam logic [31:0] APU_VG_RESOURCE_UUID     = 32'h010B;
  localparam logic [31:0] APU_VG_CREATE_BLOB       = 32'h010C;
  localparam logic [31:0] APU_VG_SET_SCANOUT_BLOB  = 32'h010D;
  localparam logic [31:0] APU_VG_CTX_CREATE        = 32'h0200;
  localparam logic [31:0] APU_VG_CTX_DESTROY       = 32'h0201;
  localparam logic [31:0] APU_VG_CTX_ATTACH        = 32'h0202;
  localparam logic [31:0] APU_VG_CTX_DETACH        = 32'h0203;
  localparam logic [31:0] APU_VG_RESOURCE_CREATE_3D = 32'h0204;
  localparam logic [31:0] APU_VG_TRANSFER_FROM_3D  = 32'h0205;
  localparam logic [31:0] APU_VG_TRANSFER_TO_3D    = 32'h0206;
  localparam logic [31:0] APU_VG_SUBMIT_3D         = 32'h0207;
  localparam logic [31:0] APU_VG_MAP_BLOB          = 32'h0208;
  localparam logic [31:0] APU_VG_UNMAP_BLOB        = 32'h0209;

  localparam logic [31:0] APU_VG_RESP_NODATA       = 32'h1100;
  localparam logic [31:0] APU_VG_RESP_DISPLAY_INFO = 32'h1101;
  localparam logic [31:0] APU_VG_RESP_CAPSET_INFO  = 32'h1102;
  localparam logic [31:0] APU_VG_RESP_CAPSET       = 32'h1103;
  localparam logic [31:0] APU_VG_RESP_EDID         = 32'h1104;
  localparam logic [31:0] APU_VG_RESP_UUID         = 32'h1105;
  localparam logic [31:0] APU_VG_RESP_MAP_INFO     = 32'h1106;
  localparam logic [31:0] APU_VG_ERR_UNSPEC        = 32'h1200;
  // §12.3 3d-d: MAP_BLOB relocation could not evict every DEVBACKED
  // squatter (the kernel's UAPI code; Mesa reports
  // VK_ERROR_MEMORY_MAP_FAILED)
  localparam logic [31:0] APU_VG_ERR_OUT_OF_MEMORY = 32'h1201;
  localparam logic [31:0] APU_VG_ERR_RID           = 32'h1203;
  localparam logic [31:0] APU_VG_ERR_CID           = 32'h1204;
  localparam logic [31:0] APU_VG_ERR_PARAM         = 32'h1205;

  localparam logic [31:0] APU_VG_FLAG_FENCE        = 32'h01;
  localparam logic [31:0] APU_VG_CAPSET_VIRGL      = 32'd1;
  localparam logic [31:0] APU_VG_CAPSET_VIRGL2     = 32'd2;
  localparam logic [31:0] APU_VG_CAPSET_VENUS      = 32'd4;
  localparam logic [31:0] APU_VG_BLOB_HOST3D       = 32'h0002;
  localparam logic [31:0] APU_VG_BLOB_MAPPABLE     = 32'h0001;
  localparam logic [31:0] APU_VG_MAP_WC            = 32'd3;  // VIRTIO_GPU_MAP_CACHE_WC
  localparam logic [31:0] APU_VG_CTX_INIT_MASK     = 32'h000000ff;

  // virtio_gpu_formats (UAPI)
  localparam logic [7:0] APU_VG_FMT_B8G8R8A8_UNORM = 8'd1;
  localparam logic [7:0] APU_VG_FMT_B8G8R8X8_UNORM = 8'd2;
  localparam logic [7:0] APU_VG_FMT_A8R8G8B8_UNORM = 8'd3;
  localparam logic [7:0] APU_VG_FMT_X8R8G8B8_UNORM = 8'd4;
  localparam logic [7:0] APU_VG_FMT_R8G8B8A8_UNORM = 8'd67;
  localparam logic [7:0] APU_VG_FMT_R8G8B8X8_UNORM = 8'd134;
  localparam logic [7:0] APU_VG_FMT_R5G6B5_UNORM   = 8'd16; // local simplefb tag

  // Display/scanout separation-of-concerns descriptor: bridges virtio-gpu
  // SET_SCANOUT / SET_SCANOUT_BLOB / RESOURCE_FLUSH to the HDMI scanout
  // without coupling display presentation to Vulkan WSI.
  typedef struct packed {
    logic        enabled;
    logic [31:0] res_id;
    logic [63:0] base_addr;
    logic [31:0] stride;
    logic [15:0] width;
    logic [15:0] height;
    logic [15:0] rect_x;
    logic [15:0] rect_y;
    logic [7:0]  format;
    logic [15:0] flush_seq;
  } apu_vg_scanout_t;

  // Compact Virgl v1 GLES 3.0 capset prefix (first 16 dwords of
  // virgl_caps_v1: max_version=1, prim_mask, glsl_level=300, max_tbo, etc.)
  localparam int unsigned APU_VG_VIRGL_CAPSET_WORDS = 16;
  function automatic logic [31:0] apu_vg_virgl_capset_word(input int unsigned idx);
    case (idx)
      0:  return 32'd1;            // max_version = 1 (virgl_caps_v1)
      1:  return 32'h0000_007F;    // prim_mask: points..tri_fan
      2:  return 32'd300;          // glsl_level = GLSL ES 3.00 / GL 3.0
      3:  return 32'd8192;         // max_texture_2d_size
      4:  return 32'd4096;         // max_texture_cube_size
      5:  return 32'd256;          // max_texture_3d_size
      6:  return 32'd2048;         // max_texture_array_layers
      7:  return 32'd8;            // max_render_targets
      8:  return 32'd16;           // max_viewports
      9:  return 32'h0000_0007;    // sample_counts: 1x|2x|4x MSAA
      10: return 32'd16;           // max_vertex_attribs
      11: return 32'd16;           // max_uniform_blocks
      12: return 32'd65536;        // max_tbo_size
      13: return 32'h0000_0001;    // bset: indep_blend
      default: return 32'h0;
    endcase
  endfunction

  // 128-byte VESA EDID 1.4 block for 640x480@60Hz (25.175 MHz pixel clock,
  // matching g6lc_hdmi_scanout VGA timing). Returned in 32-bit LE words.
  function automatic logic [31:0] apu_vg_edid_word(input int unsigned idx);
    case (idx)
      0:  return 32'hFFFF_FF00; // header bytes 0..3
      1:  return 32'h00FF_FFFF; // header bytes 4..7
      2:  return 32'h0001_631E; // mfg "G6L", prod 0x0001
      3:  return 32'h0000_0001; // serial 1
      4:  return 32'h0401_2401; // week 1, year 2026 (36), EDID 1.4
      5:  return 32'h7820_2880; // digital, 40x32cm, gamma 2.2
      6:  return 32'h0000_0006; // RGB color, preferred timing
      8:  return 32'h2000_0000; // established timings: 640x480@60Hz (bit 5 of byte 35)
      13: return 32'h8000_09D5; // DTD0: pixel clock 25.175MHz (2517=0x09D5), Hact=640
      14: return 32'hE020_A080; // Hblank=160, Vact=480
      15: return 32'h212D_1020; // Vblank=45, Hfp=16, Hsw=96, Vfp=10, Vsw=2
      31: return 32'hE800_0000; // ext=0, checksum placeholder (adjusted in byte 127)
      default: return 32'h0;
    endcase
  endfunction

  // ---- Venus ring status bits (vn_ring.h) ---------------------------
  localparam logic [31:0] APU_VNRING_IDLE  = 32'h1;
  localparam logic [31:0] APU_VNRING_FATAL = 32'h2;
  localparam logic [31:0] APU_VNRING_ALIVE = 32'h4;

  // ObjTab id tagging: ObjTab resolves a req.id with a zero high word
  // as a {gen,slot} handle, so transport resource/context ids (small
  // u32s) must be tagged into the directory-id space before lookup.
  localparam logic [63:0] APU_VG_ID_TAG = 64'h0000_0001_0000_0000;
  // Context ids live in their own tag subspace: the guest kernel draws
  // ctx ids and blob resource ids from separate dense allocators, so
  // ctx N aliasing a live blob rid N must not collide in the CLAIM
  // directory (CTS max_concurrent.instance hit DUP -> VG_ERR_CID).
  // (0x0002 is APU_VN_ID_TAG, the Vulkan client-object space.)
  localparam logic [63:0] APU_VG_CTX_TAG = 64'h0000_0003_0000_0000;

endpackage
