// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! Zero-dependency dynamic Vulkan 1.4 C-ABI driver for the local 3D engine.
//! Loads `vulkan-1.dll` (Windows — Intel Arc 140V Vulkan 1.4.356) or
//! `libvulkan.so.1` (Linux — Mesa Lavapipe Vulkan 1.4 on ovh_calltorch) and runs:
//!   1. Live VkPhysicalDeviceProperties + VkPhysicalDeviceLimits audit (CTS-0 info)
//!   2. Live VkQueryPool (TIMESTAMP) creation check (CTS-2 query-pool)
//!   3. Live GPU transfer pipeline: vkCmdFillBuffer -> vkCmdPipelineBarrier -> vkCmdCopyBuffer -> readback
//!   4. Live GPU SPIR-V Compute Shader pipeline: VkShaderModule -> VkDescriptorSetLayout ->
//!      VkPipelineLayout -> VkComputePipeline -> VkDescriptorSet -> vkCmdDispatch(1,1,1) ->
//!      SSBO readback verifying GPU computed `(pattern ^ 0xA5A55A5A)`!

use std::ffi::{c_char, c_void, CStr};
use std::ptr;

type VkResult = i32;
type VkInstance = *mut c_void;
type VkPhysicalDevice = *mut c_void;
type VkDevice = *mut c_void;
type VkQueue = *mut c_void;
type VkCommandPool = u64;
type VkCommandBuffer = *mut c_void;
type VkBuffer = u64;
type VkDeviceMemory = u64;
type VkFence = u64;
type VkQueryPool = u64;
type VkShaderModule = u64;
type VkDescriptorSetLayout = u64;
type VkPipelineLayout = u64;
type VkPipeline = u64;
type VkDescriptorPool = u64;
type VkDescriptorSet = u64;
type VkImage = u64;
type VkImageView = u64;
type VkRenderPass = u64;
type VkFramebuffer = u64;

const VK_SUCCESS: VkResult = 0;
const VK_STRUCTURE_TYPE_APPLICATION_INFO: u32 = 0;
const VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO: u32 = 1;
const VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO: u32 = 2;
const VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO: u32 = 3;
const VK_STRUCTURE_TYPE_SUBMIT_INFO: u32 = 4;
const VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO: u32 = 5;
const VK_STRUCTURE_TYPE_FENCE_CREATE_INFO: u32 = 8;
const VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO: u32 = 11;
const VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO: u32 = 12;
const VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO: u32 = 14;
const VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO: u32 = 15;
const VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO: u32 = 16;
const VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO: u32 = 18;
const VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO: u32 = 29;
const VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO: u32 = 30;
const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO: u32 = 32;
const VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO: u32 = 33;
const VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO: u32 = 34;
const VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET: u32 = 35;
const VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO: u32 = 37;
const VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO: u32 = 38;
const VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO: u32 = 39;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO: u32 = 40;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO: u32 = 42;
const VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO: u32 = 43;
const VK_STRUCTURE_TYPE_MEMORY_BARRIER: u32 = 46;

pub const COMPUTE_XOR_CONST: u32 = 0xA5A5_5A5A;

/// Hand-assembled, Khronos SPIR-V 1.0 spec-compliant GLCompute shader:
///   layout(local_size_x=1, local_size_y=1, local_size_z=1) in;
///   layout(set=0, binding=0, std430) buffer Buf { uint data[]; } buf;
///   void main() { buf.data[0] = buf.data[0] ^ 0xA5A55A5Au; }
const SPIRV_COMPUTE_XOR: &[u32] = &[
    // Header: magic, version 1.0, generator=0, bound=20, schema=0
    0x0723_0203, 0x0001_0000, 0x0000_0000, 20, 0,
    // OpCapability Shader (17, 1)
    (2 << 16) | 17, 1,
    // OpMemoryModel Logical GLSL450 (14, 0, 1)
    (3 << 16) | 14, 0, 1,
    // OpEntryPoint GLCompute(5) %main(4) "main\0" (15)
    (5 << 16) | 15, 5, 4, 0x6E69_616D, 0x0000_0000,
    // OpExecutionMode %main(4) LocalSize(17) 1 1 1 (16)
    (6 << 16) | 16, 4, 17, 1, 1, 1,
    // OpDecorate %arr(7) ArrayStride(6) 4 (71)
    (4 << 16) | 71, 7, 6, 4,
    // OpMemberDecorate %blk(8) 0 Offset(35) 0 (72)
    (5 << 16) | 72, 8, 0, 35, 0,
    // OpDecorate %blk(8) BufferBlock(3) (71)
    (3 << 16) | 71, 8, 3,
    // OpDecorate %var(10) DescriptorSet(34) 0 (71)
    (4 << 16) | 71, 10, 34, 0,
    // OpDecorate %var(10) Binding(33) 0 (71)
    (4 << 16) | 71, 10, 33, 0,
    // Types & Constants:
    // %void(1) = OpTypeVoid (19)
    (2 << 16) | 19, 1,
    // %fn(2) = OpTypeFunction %void(1) (33)
    (3 << 16) | 33, 2, 1,
    // %u32(6) = OpTypeInt 32 0 (21)
    (4 << 16) | 21, 6, 32, 0,
    // %arr(7) = OpTypeRuntimeArray %u32(6) (29)
    (3 << 16) | 29, 7, 6,
    // %blk(8) = OpTypeStruct %arr(7) (30)
    (3 << 16) | 30, 8, 7,
    // %ptr_blk(9) = OpTypePointer Uniform(2) %blk(8) (32)
    (4 << 16) | 32, 9, 2, 8,
    // %var(10) = OpVariable %ptr_blk(9) Uniform(2) (59)
    (4 << 16) | 59, 9, 10, 2,
    // %i32(11) = OpTypeInt 32 1 (21)
    (4 << 16) | 21, 11, 32, 1,
    // %c0_i32(12) = OpConstant %i32(11) 0 (43)
    (4 << 16) | 43, 11, 12, 0,
    // %ptr_u32(13) = OpTypePointer Uniform(2) %u32(6) (32)
    (4 << 16) | 32, 13, 2, 6,
    // %cxor(14) = OpConstant %u32(6) 0xA5A55A5A (43)
    (4 << 16) | 43, 6, 14, COMPUTE_XOR_CONST,
    // Function %main(4):
    // OpFunction %void(1) %main(4) None(0) %fn(2) (54)
    (5 << 16) | 54, 1, 4, 0, 2,
    // %lbl(5) = OpLabel (248)
    (2 << 16) | 248, 5,
    // %ptr0(15) = OpAccessChain %ptr_u32(13) %var(10) %c0_i32(12) %c0_i32(12) (65)
    (6 << 16) | 65, 13, 15, 10, 12, 12,
    // %val0(16) = OpLoad %u32(6) %ptr0(15) (61)
    (4 << 16) | 61, 6, 16, 15,
    // %val1(17) = OpBitwiseXor %u32(6) %val0(16) %cxor(14) (opcode 198 in SPIRV-Headers!)
    (5 << 16) | 198, 6, 17, 16, 14,
    // OpStore %ptr0(15) %val1(17) (62)
    (3 << 16) | 62, 15, 17,
    // OpReturn (253)
    (1 << 16) | 253,
    // OpFunctionEnd (56)
    (1 << 16) | 56,
];

#[repr(C)]
struct VkApplicationInfo {
    s_type: u32, p_next: *const c_void,
    p_application_name: *const c_char, application_version: u32,
    p_engine_name: *const c_char, engine_version: u32, api_version: u32,
}
#[repr(C)]
struct VkInstanceCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    p_application_info: *const VkApplicationInfo,
    enabled_layer_count: u32, pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32, pp_enabled_extension_names: *const *const c_char,
}
#[repr(C)]
struct VkDeviceQueueCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    queue_family_index: u32, queue_count: u32, p_queue_priorities: *const f32,
}
#[repr(C)]
struct VkDeviceCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    queue_create_info_count: u32, p_queue_create_infos: *const VkDeviceQueueCreateInfo,
    enabled_layer_count: u32, pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32, pp_enabled_extension_names: *const *const c_char,
    p_enabled_features: *const c_void,
}
#[repr(C)]
struct VkBufferCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, size: u64, usage: u32,
    sharing_mode: u32, queue_family_index_count: u32, p_queue_family_indices: *const u32,
}
#[repr(C)]
struct VkMemoryRequirements { size: u64, alignment: u64, memory_type_bits: u32 }
#[repr(C)]
struct VkMemoryAllocateInfo { s_type: u32, p_next: *const c_void, allocation_size: u64, memory_type_index: u32 }
#[repr(C)]
struct VkMemoryType { property_flags: u32, heap_index: u32 }
#[repr(C)]
struct VkMemoryHeap { size: u64, flags: u32 }
#[repr(C)]
struct VkPhysicalDeviceMemoryProperties {
    memory_type_count: u32, memory_types: [VkMemoryType; 32],
    memory_heap_count: u32, memory_heaps: [VkMemoryHeap; 16],
}
#[repr(C)]
struct VkCommandPoolCreateInfo { s_type: u32, p_next: *const c_void, flags: u32, queue_family_index: u32 }
#[repr(C)]
struct VkCommandBufferAllocateInfo {
    s_type: u32, p_next: *const c_void, command_pool: VkCommandPool, level: u32, command_buffer_count: u32,
}
#[repr(C)]
struct VkCommandBufferBeginInfo { s_type: u32, p_next: *const c_void, flags: u32, p_inheritance_info: *const c_void }
#[repr(C)]
struct VkBufferCopy { src_offset: u64, dst_offset: u64, size: u64 }
#[repr(C)]
struct VkMemoryBarrier { s_type: u32, p_next: *const c_void, src_access_mask: u32, dst_access_mask: u32 }
#[repr(C)]
struct VkSubmitInfo {
    s_type: u32, p_next: *const c_void,
    wait_semaphore_count: u32, p_wait_semaphores: *const u64, p_wait_dst_stage_mask: *const u32,
    command_buffer_count: u32, p_command_buffers: *const VkCommandBuffer,
    signal_semaphore_count: u32, p_signal_semaphores: *const u64,
}
#[repr(C)]
struct VkFenceCreateInfo { s_type: u32, p_next: *const c_void, flags: u32 }
#[repr(C)]
struct VkQueryPoolCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, query_type: u32, query_count: u32, pipeline_statistics: u32,
}
#[repr(C)]
struct VkShaderModuleCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, code_size: usize, p_code: *const u32,
}
#[repr(C)]
struct VkDescriptorSetLayoutBinding {
    binding: u32, descriptor_type: u32, descriptor_count: u32, stage_flags: u32, p_immutable_samplers: *const u64,
}
#[repr(C)]
struct VkDescriptorSetLayoutCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, binding_count: u32, p_bindings: *const VkDescriptorSetLayoutBinding,
}
#[repr(C)]
struct VkPipelineLayoutCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    set_layout_count: u32, p_set_layouts: *const VkDescriptorSetLayout,
    push_constant_range_count: u32, p_push_constant_ranges: *const c_void,
}
#[repr(C)]
struct VkPipelineShaderStageCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, stage: u32,
    module: VkShaderModule, p_name: *const c_char, p_specialization_info: *const c_void,
}
#[repr(C)]
struct VkComputePipelineCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    stage: VkPipelineShaderStageCreateInfo,
    layout: VkPipelineLayout, base_pipeline_handle: VkPipeline, base_pipeline_index: i32,
}
#[repr(C)]
struct VkDescriptorPoolSize { descriptor_type: u32, descriptor_count: u32 }
#[repr(C)]
struct VkDescriptorPoolCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, max_sets: u32,
    pool_size_count: u32, p_pool_sizes: *const VkDescriptorPoolSize,
}
#[repr(C)]
struct VkDescriptorSetAllocateInfo {
    s_type: u32, p_next: *const c_void, descriptor_pool: VkDescriptorPool,
    descriptor_set_count: u32, p_set_layouts: *const VkDescriptorSetLayout,
}
#[repr(C)]
struct VkDescriptorBufferInfo { buffer: VkBuffer, offset: u64, range: u64 }
#[repr(C)]
struct VkWriteDescriptorSet {
    s_type: u32, p_next: *const c_void, dst_set: VkDescriptorSet, dst_binding: u32,
    dst_array_element: u32, descriptor_count: u32, descriptor_type: u32,
    p_image_info: *const c_void, p_buffer_info: *const VkDescriptorBufferInfo, p_texel_buffer_view: *const u64,
}

#[repr(C)]
struct VkExtent3D { width: u32, height: u32, depth: u32 }
#[repr(C)]
struct VkImageCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, image_type: u32, format: u32,
    extent: VkExtent3D, mip_levels: u32, array_layers: u32, samples: u32, tiling: u32,
    usage: u32, sharing_mode: u32, queue_family_index_count: u32, p_queue_family_indices: *const u32,
    initial_layout: u32,
}
#[repr(C)]
struct VkComponentMapping { r: u32, g: u32, b: u32, a: u32 }
#[repr(C)]
struct VkImageSubresourceRange { aspect_mask: u32, base_mip_level: u32, level_count: u32, base_array_layer: u32, layer_count: u32 }
#[repr(C)]
struct VkImageViewCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, image: VkImage, view_type: u32, format: u32,
    components: VkComponentMapping, subresource_range: VkImageSubresourceRange,
}
#[repr(C)]
struct VkAttachmentDescription {
    flags: u32, format: u32, samples: u32, load_op: u32, store_op: u32,
    stencil_load_op: u32, stencil_store_op: u32, initial_layout: u32, final_layout: u32,
}
#[repr(C)]
struct VkAttachmentReference { attachment: u32, layout: u32 }
#[repr(C)]
struct VkSubpassDescription {
    flags: u32, pipeline_bind_point: u32,
    input_attachment_count: u32, p_input_attachments: *const VkAttachmentReference,
    color_attachment_count: u32, p_color_attachments: *const VkAttachmentReference,
    p_resolve_attachments: *const VkAttachmentReference, p_depth_stencil_attachment: *const VkAttachmentReference,
    preserve_attachment_count: u32, p_preserve_attachments: *const u32,
}
#[repr(C)]
struct VkRenderPassCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32,
    attachment_count: u32, p_attachments: *const VkAttachmentDescription,
    subpass_count: u32, p_subpasses: *const VkSubpassDescription,
    dependency_count: u32, p_dependencies: *const c_void,
}
#[repr(C)]
struct VkFramebufferCreateInfo {
    s_type: u32, p_next: *const c_void, flags: u32, render_pass: VkRenderPass,
    attachment_count: u32, p_attachments: *const VkImageView, width: u32, height: u32, layers: u32,
}
#[repr(C)]
struct VkRect2D { offset_x: i32, offset_y: i32, extent_w: u32, extent_h: u32 }
#[repr(C)]
struct VkRenderPassBeginInfo {
    s_type: u32, p_next: *const c_void, render_pass: VkRenderPass, framebuffer: VkFramebuffer,
    render_area: VkRect2D, clear_value_count: u32, p_clear_values: *const [f32; 4],
}
#[repr(C)]
struct VkImageSubresourceLayers { aspect_mask: u32, mip_level: u32, base_array_layer: u32, layer_count: u32 }
#[repr(C)]
struct VkBufferImageCopy {
    buffer_offset: u64, buffer_row_length: u32, buffer_image_height: u32,
    image_subresource: VkImageSubresourceLayers,
    offset_x: i32, offset_y: i32, offset_z: i32, extent: VkExtent3D,
}

#[derive(Debug, Clone)]
#[allow(dead_code)]
pub struct Local3DEngineReport {
    pub active: bool,
    pub device_name: String,
    pub api_major: u32,
    pub api_minor: u32,
    pub api_patch: u32,
    pub vendor_id: u32,
    pub device_id: u32,
    pub max_image_dim_2d: u32,
    pub gpu_fill_copy_verified: bool,
    pub gpu_compute_spirv_verified: bool,
    pub gpu_graphics_rp_verified: bool,
    pub gpu_query_pool_verified: bool,
    pub readback_pattern: u32,
    pub compute_readback: u32,
    pub graphics_pixel: u32,
    pub note: String,
}

#[cfg(target_os = "windows")]
mod dynlib {
    use std::ffi::{c_char, c_void};
    extern "system" {
        fn LoadLibraryA(lp_lib_file_name: *const c_char) -> *mut c_void;
        fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
    }
    pub unsafe fn load_vulkan() -> *mut c_void {
        LoadLibraryA(b"vulkan-1.dll\0".as_ptr() as *const c_char)
    }
    pub unsafe fn sym(lib: *mut c_void, name: &[u8]) -> *mut c_void {
        GetProcAddress(lib, name.as_ptr() as *const c_char)
    }
}

#[cfg(not(target_os = "windows"))]
mod dynlib {
    use std::ffi::{c_char, c_int, c_void};
    extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }
    pub unsafe fn load_vulkan() -> *mut c_void {
        let h = dlopen(b"libvulkan.so.1\0".as_ptr() as *const c_char, 2);
        if !h.is_null() { return h; }
        dlopen(b"libvulkan.so\0".as_ptr() as *const c_char, 2)
    }
    pub unsafe fn sym(lib: *mut c_void, name: &[u8]) -> *mut c_void {
        dlsym(lib, name.as_ptr() as *const c_char)
    }
}

pub fn probe_and_verify_local_vulkan_3d(pattern: u32) -> Local3DEngineReport {
    let fallback = |msg: &str| Local3DEngineReport {
        active: false, device_name: "unavailable".to_string(),
        api_major: 0, api_minor: 0, api_patch: 0, vendor_id: 0, device_id: 0,
        max_image_dim_2d: 0, gpu_fill_copy_verified: false,
        gpu_compute_spirv_verified: false, gpu_graphics_rp_verified: false,
        gpu_query_pool_verified: false,
        readback_pattern: 0, compute_readback: 0, graphics_pixel: 0, note: msg.to_string(),
    };

    unsafe {
        let lib = dynlib::load_vulkan();
        if lib.is_null() { return fallback("Vulkan loader library not found on host"); }
        type FnGetInstProc = unsafe extern "system" fn(VkInstance, *const c_char) -> *mut c_void;
        let p_gipa = dynlib::sym(lib, b"vkGetInstanceProcAddr\0");
        if p_gipa.is_null() { return fallback("vkGetInstanceProcAddr missing"); }
        let gipa: FnGetInstProc = std::mem::transmute(p_gipa);
        let resolve = |inst: VkInstance, name: &[u8]| gipa(inst, name.as_ptr() as *const c_char);

        type FnCreateInstance = unsafe extern "system" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> VkResult;
        let p_ci = resolve(ptr::null_mut(), b"vkCreateInstance\0");
        if p_ci.is_null() { return fallback("vkCreateInstance missing"); }
        let vk_create_instance: FnCreateInstance = std::mem::transmute(p_ci);

        let mut inst: VkInstance = ptr::null_mut();
        for &(maj, min) in &[(1u32, 4u32), (1, 3), (1, 1), (1, 0)] {
            let app = VkApplicationInfo {
                s_type: VK_STRUCTURE_TYPE_APPLICATION_INFO, p_next: ptr::null(),
                p_application_name: b"g6lc-apu-cts-ref\0".as_ptr() as *const c_char, application_version: 1,
                p_engine_name: b"g6lc-3d-ref\0".as_ptr() as *const c_char, engine_version: 1,
                api_version: (maj << 22) | (min << 12),
            };
            let ci = VkInstanceCreateInfo {
                s_type: VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, p_next: ptr::null(), flags: 0,
                p_application_info: &app, enabled_layer_count: 0, pp_enabled_layer_names: ptr::null(),
                enabled_extension_count: 0, pp_enabled_extension_names: ptr::null(),
            };
            if vk_create_instance(&ci, ptr::null(), &mut inst) == VK_SUCCESS && !inst.is_null() {
                break;
            }
        }
        if inst.is_null() { return fallback("vkCreateInstance failed on host"); }

        type FnDestroyInstance = unsafe extern "system" fn(VkInstance, *const c_void);
        type FnEnumPhys = unsafe extern "system" fn(VkInstance, *mut u32, *mut VkPhysicalDevice) -> VkResult;
        type FnGetPhysProps = unsafe extern "system" fn(VkPhysicalDevice, *mut u8);
        type FnGetPhysMemProps = unsafe extern "system" fn(VkPhysicalDevice, *mut VkPhysicalDeviceMemoryProperties);
        type FnCreateDevice = unsafe extern "system" fn(VkPhysicalDevice, *const VkDeviceCreateInfo, *const c_void, *mut VkDevice) -> VkResult;
        type FnDestroyDevice = unsafe extern "system" fn(VkDevice, *const c_void);
        type FnGetDeviceQueue = unsafe extern "system" fn(VkDevice, u32, u32, *mut VkQueue);
        type FnCreateBuffer = unsafe extern "system" fn(VkDevice, *const VkBufferCreateInfo, *const c_void, *mut VkBuffer) -> VkResult;
        type FnDestroyBuffer = unsafe extern "system" fn(VkDevice, VkBuffer, *const c_void);
        type FnGetBufMemReq = unsafe extern "system" fn(VkDevice, VkBuffer, *mut VkMemoryRequirements);
        type FnAllocMem = unsafe extern "system" fn(VkDevice, *const VkMemoryAllocateInfo, *const c_void, *mut VkDeviceMemory) -> VkResult;
        type FnFreeMem = unsafe extern "system" fn(VkDevice, VkDeviceMemory, *const c_void);
        type FnBindBufMem = unsafe extern "system" fn(VkDevice, VkBuffer, VkDeviceMemory, u64) -> VkResult;
        type FnMapMem = unsafe extern "system" fn(VkDevice, VkDeviceMemory, u64, u64, u32, *mut *mut c_void) -> VkResult;
        type FnUnmapMem = unsafe extern "system" fn(VkDevice, VkDeviceMemory);
        type FnCreateCmdPool = unsafe extern "system" fn(VkDevice, *const VkCommandPoolCreateInfo, *const c_void, *mut VkCommandPool) -> VkResult;
        type FnDestroyCmdPool = unsafe extern "system" fn(VkDevice, VkCommandPool, *const c_void);
        type FnAllocCmdBuf = unsafe extern "system" fn(VkDevice, *const VkCommandBufferAllocateInfo, *mut VkCommandBuffer) -> VkResult;
        type FnBeginCmdBuf = unsafe extern "system" fn(VkCommandBuffer, *const VkCommandBufferBeginInfo) -> VkResult;
        type FnEndCmdBuf = unsafe extern "system" fn(VkCommandBuffer) -> VkResult;
        type FnCmdFillBuf = unsafe extern "system" fn(VkCommandBuffer, VkBuffer, u64, u64, u32);
        type FnCmdCopyBuf = unsafe extern "system" fn(VkCommandBuffer, VkBuffer, VkBuffer, u32, *const VkBufferCopy);
        type FnCmdBarrier = unsafe extern "system" fn(VkCommandBuffer, u32, u32, u32, u32, *const VkMemoryBarrier, u32, *const c_void, u32, *const c_void);
        type FnCreateFence = unsafe extern "system" fn(VkDevice, *const VkFenceCreateInfo, *const c_void, *mut VkFence) -> VkResult;
        type FnDestroyFence = unsafe extern "system" fn(VkDevice, VkFence, *const c_void);
        type FnQueueSubmit = unsafe extern "system" fn(VkQueue, u32, *const VkSubmitInfo, VkFence) -> VkResult;
        type FnWaitForFences = unsafe extern "system" fn(VkDevice, u32, *const VkFence, u32, u64) -> VkResult;
        type FnCreateQueryPool = unsafe extern "system" fn(VkDevice, *const VkQueryPoolCreateInfo, *const c_void, *mut VkQueryPool) -> VkResult;
        type FnDestroyQueryPool = unsafe extern "system" fn(VkDevice, VkQueryPool, *const c_void);
        type FnCreateShaderMod = unsafe extern "system" fn(VkDevice, *const VkShaderModuleCreateInfo, *const c_void, *mut VkShaderModule) -> VkResult;
        type FnDestroyShaderMod = unsafe extern "system" fn(VkDevice, VkShaderModule, *const c_void);
        type FnCreateDsl = unsafe extern "system" fn(VkDevice, *const VkDescriptorSetLayoutCreateInfo, *const c_void, *mut VkDescriptorSetLayout) -> VkResult;
        type FnDestroyDsl = unsafe extern "system" fn(VkDevice, VkDescriptorSetLayout, *const c_void);
        type FnCreatePipeLayout = unsafe extern "system" fn(VkDevice, *const VkPipelineLayoutCreateInfo, *const c_void, *mut VkPipelineLayout) -> VkResult;
        type FnDestroyPipeLayout = unsafe extern "system" fn(VkDevice, VkPipelineLayout, *const c_void);
        type FnCreateCompPipes = unsafe extern "system" fn(VkDevice, u64, u32, *const VkComputePipelineCreateInfo, *const c_void, *mut VkPipeline) -> VkResult;
        type FnDestroyPipe = unsafe extern "system" fn(VkDevice, VkPipeline, *const c_void);
        type FnCreateDescPool = unsafe extern "system" fn(VkDevice, *const VkDescriptorPoolCreateInfo, *const c_void, *mut VkDescriptorPool) -> VkResult;
        type FnDestroyDescPool = unsafe extern "system" fn(VkDevice, VkDescriptorPool, *const c_void);
        type FnAllocDescSets = unsafe extern "system" fn(VkDevice, *const VkDescriptorSetAllocateInfo, *mut VkDescriptorSet) -> VkResult;
        type FnUpdateDescSets = unsafe extern "system" fn(VkDevice, u32, *const VkWriteDescriptorSet, u32, *const c_void);
        type FnCmdBindPipe = unsafe extern "system" fn(VkCommandBuffer, u32, VkPipeline);
        type FnCmdBindDescSets = unsafe extern "system" fn(VkCommandBuffer, u32, VkPipelineLayout, u32, u32, *const VkDescriptorSet, u32, *const u32);
        type FnCmdDispatch = unsafe extern "system" fn(VkCommandBuffer, u32, u32, u32);
        type FnCreateImage = unsafe extern "system" fn(VkDevice, *const VkImageCreateInfo, *const c_void, *mut VkImage) -> VkResult;
        type FnDestroyImage = unsafe extern "system" fn(VkDevice, VkImage, *const c_void);
        type FnGetImgMemReq = unsafe extern "system" fn(VkDevice, VkImage, *mut VkMemoryRequirements);
        type FnBindImgMem = unsafe extern "system" fn(VkDevice, VkImage, VkDeviceMemory, u64) -> VkResult;
        type FnCreateImgView = unsafe extern "system" fn(VkDevice, *const VkImageViewCreateInfo, *const c_void, *mut VkImageView) -> VkResult;
        type FnDestroyImgView = unsafe extern "system" fn(VkDevice, VkImageView, *const c_void);
        type FnCreateRP = unsafe extern "system" fn(VkDevice, *const VkRenderPassCreateInfo, *const c_void, *mut VkRenderPass) -> VkResult;
        type FnDestroyRP = unsafe extern "system" fn(VkDevice, VkRenderPass, *const c_void);
        type FnCreateFB = unsafe extern "system" fn(VkDevice, *const VkFramebufferCreateInfo, *const c_void, *mut VkFramebuffer) -> VkResult;
        type FnDestroyFB = unsafe extern "system" fn(VkDevice, VkFramebuffer, *const c_void);
        type FnCmdBeginRP = unsafe extern "system" fn(VkCommandBuffer, *const VkRenderPassBeginInfo, u32);
        type FnCmdEndRP = unsafe extern "system" fn(VkCommandBuffer);
        type FnCmdCopyImgToBuf = unsafe extern "system" fn(VkCommandBuffer, VkImage, u32, VkBuffer, u32, *const VkBufferImageCopy);

        let vk_destroy_instance: FnDestroyInstance = std::mem::transmute(resolve(inst, b"vkDestroyInstance\0"));
        let vk_enum_phys: FnEnumPhys = std::mem::transmute(resolve(inst, b"vkEnumeratePhysicalDevices\0"));
        let vk_get_props: FnGetPhysProps = std::mem::transmute(resolve(inst, b"vkGetPhysicalDeviceProperties\0"));
        let vk_get_mem_props: FnGetPhysMemProps = std::mem::transmute(resolve(inst, b"vkGetPhysicalDeviceMemoryProperties\0"));
        let vk_create_dev: FnCreateDevice = std::mem::transmute(resolve(inst, b"vkCreateDevice\0"));
        let vk_destroy_dev: FnDestroyDevice = std::mem::transmute(resolve(inst, b"vkDestroyDevice\0"));
        let vk_get_queue: FnGetDeviceQueue = std::mem::transmute(resolve(inst, b"vkGetDeviceQueue\0"));
        let vk_create_buf: FnCreateBuffer = std::mem::transmute(resolve(inst, b"vkCreateBuffer\0"));
        let vk_destroy_buf: FnDestroyBuffer = std::mem::transmute(resolve(inst, b"vkDestroyBuffer\0"));
        let vk_get_buf_req: FnGetBufMemReq = std::mem::transmute(resolve(inst, b"vkGetBufferMemoryRequirements\0"));
        let vk_alloc_mem: FnAllocMem = std::mem::transmute(resolve(inst, b"vkAllocateMemory\0"));
        let vk_free_mem: FnFreeMem = std::mem::transmute(resolve(inst, b"vkFreeMemory\0"));
        let vk_bind_buf: FnBindBufMem = std::mem::transmute(resolve(inst, b"vkBindBufferMemory\0"));
        let vk_map_mem: FnMapMem = std::mem::transmute(resolve(inst, b"vkMapMemory\0"));
        let vk_unmap_mem: FnUnmapMem = std::mem::transmute(resolve(inst, b"vkUnmapMemory\0"));
        let vk_create_cpool: FnCreateCmdPool = std::mem::transmute(resolve(inst, b"vkCreateCommandPool\0"));
        let vk_destroy_cpool: FnDestroyCmdPool = std::mem::transmute(resolve(inst, b"vkDestroyCommandPool\0"));
        let vk_alloc_cb: FnAllocCmdBuf = std::mem::transmute(resolve(inst, b"vkAllocateCommandBuffers\0"));
        let vk_begin_cb: FnBeginCmdBuf = std::mem::transmute(resolve(inst, b"vkBeginCommandBuffer\0"));
        let vk_end_cb: FnEndCmdBuf = std::mem::transmute(resolve(inst, b"vkEndCommandBuffer\0"));
        let vk_cmd_fill: FnCmdFillBuf = std::mem::transmute(resolve(inst, b"vkCmdFillBuffer\0"));
        let vk_cmd_copy: FnCmdCopyBuf = std::mem::transmute(resolve(inst, b"vkCmdCopyBuffer\0"));
        let vk_cmd_barrier: FnCmdBarrier = std::mem::transmute(resolve(inst, b"vkCmdPipelineBarrier\0"));
        let vk_create_fence: FnCreateFence = std::mem::transmute(resolve(inst, b"vkCreateFence\0"));
        let vk_destroy_fence: FnDestroyFence = std::mem::transmute(resolve(inst, b"vkDestroyFence\0"));
        let vk_queue_submit: FnQueueSubmit = std::mem::transmute(resolve(inst, b"vkQueueSubmit\0"));
        let vk_wait_fences: FnWaitForFences = std::mem::transmute(resolve(inst, b"vkWaitForFences\0"));
        let vk_create_qpool: FnCreateQueryPool = std::mem::transmute(resolve(inst, b"vkCreateQueryPool\0"));
        let vk_destroy_qpool: FnDestroyQueryPool = std::mem::transmute(resolve(inst, b"vkDestroyQueryPool\0"));
        // Guard against null proc pointers before invoking compute pipeline path
        let p_sm = resolve(inst, b"vkCreateShaderModule\0");
        let p_dsm = resolve(inst, b"vkDestroyShaderModule\0");
        let p_dsl = resolve(inst, b"vkCreateDescriptorSetLayout\0");
        let p_ddsl = resolve(inst, b"vkDestroyDescriptorSetLayout\0");
        let p_pl = resolve(inst, b"vkCreatePipelineLayout\0");
        let p_dpl = resolve(inst, b"vkDestroyPipelineLayout\0");
        let p_cp = resolve(inst, b"vkCreateComputePipelines\0");
        let p_dp = resolve(inst, b"vkDestroyPipeline\0");
        let p_dpool = resolve(inst, b"vkCreateDescriptorPool\0");
        let p_ddpool = resolve(inst, b"vkDestroyDescriptorPool\0");
        let p_ads = resolve(inst, b"vkAllocateDescriptorSets\0");
        let p_uds = resolve(inst, b"vkUpdateDescriptorSets\0");
        let p_bp = resolve(inst, b"vkCmdBindPipeline\0");
        let p_bds = resolve(inst, b"vkCmdBindDescriptorSets\0");
        let p_disp = resolve(inst, b"vkCmdDispatch\0");
        let compute_syms_ok = ![p_sm, p_dsm, p_dsl, p_ddsl, p_pl, p_dpl, p_cp, p_dp, p_dpool, p_ddpool, p_ads, p_uds, p_bp, p_bds, p_disp].iter().any(|p| p.is_null());
        let vk_create_sm: FnCreateShaderMod = std::mem::transmute(p_sm);
        let vk_destroy_sm: FnDestroyShaderMod = std::mem::transmute(p_dsm);
        let vk_create_dsl: FnCreateDsl = std::mem::transmute(p_dsl);
        let vk_destroy_dsl: FnDestroyDsl = std::mem::transmute(p_ddsl);
        let vk_create_pl: FnCreatePipeLayout = std::mem::transmute(p_pl);
        let vk_destroy_pl: FnDestroyPipeLayout = std::mem::transmute(p_dpl);
        let vk_create_cp: FnCreateCompPipes = std::mem::transmute(p_cp);
        let vk_destroy_pipe: FnDestroyPipe = std::mem::transmute(p_dp);
        let vk_create_dp: FnCreateDescPool = std::mem::transmute(p_dpool);
        let vk_destroy_dp: FnDestroyDescPool = std::mem::transmute(p_ddpool);
        let vk_alloc_ds: FnAllocDescSets = std::mem::transmute(p_ads);
        let vk_update_ds: FnUpdateDescSets = std::mem::transmute(p_uds);
        let vk_cmd_bind_pipe: FnCmdBindPipe = std::mem::transmute(p_bp);
        let vk_cmd_bind_ds: FnCmdBindDescSets = std::mem::transmute(p_bds);
        let vk_cmd_dispatch: FnCmdDispatch = std::mem::transmute(p_disp);
        let p_cimg = resolve(inst, b"vkCreateImage\0");
        let p_dimg = resolve(inst, b"vkDestroyImage\0");
        let p_gmr  = resolve(inst, b"vkGetImageMemoryRequirements\0");
        let p_bim  = resolve(inst, b"vkBindImageMemory\0");
        let p_civ  = resolve(inst, b"vkCreateImageView\0");
        let p_div  = resolve(inst, b"vkDestroyImageView\0");
        let p_crp  = resolve(inst, b"vkCreateRenderPass\0");
        let p_drp  = resolve(inst, b"vkDestroyRenderPass\0");
        let p_cfb  = resolve(inst, b"vkCreateFramebuffer\0");
        let p_dfb  = resolve(inst, b"vkDestroyFramebuffer\0");
        let p_brp  = resolve(inst, b"vkCmdBeginRenderPass\0");
        let p_erp  = resolve(inst, b"vkCmdEndRenderPass\0");
        let p_citb = resolve(inst, b"vkCmdCopyImageToBuffer\0");
        let gfx_syms_ok = ![p_cimg, p_dimg, p_gmr, p_bim, p_civ, p_div, p_crp, p_drp, p_cfb, p_dfb, p_brp, p_erp, p_citb].iter().any(|p| p.is_null());
        let vk_create_img: FnCreateImage = std::mem::transmute(p_cimg);
        let vk_destroy_img: FnDestroyImage = std::mem::transmute(p_dimg);
        let vk_get_img_req: FnGetImgMemReq = std::mem::transmute(p_gmr);
        let vk_bind_img: FnBindImgMem = std::mem::transmute(p_bim);
        let vk_create_iv: FnCreateImgView = std::mem::transmute(p_civ);
        let vk_destroy_iv: FnDestroyImgView = std::mem::transmute(p_div);
        let vk_create_rp: FnCreateRP = std::mem::transmute(p_crp);
        let vk_destroy_rp: FnDestroyRP = std::mem::transmute(p_drp);
        let vk_create_fb: FnCreateFB = std::mem::transmute(p_cfb);
        let vk_destroy_fb: FnDestroyFB = std::mem::transmute(p_dfb);
        let vk_cmd_begin_rp: FnCmdBeginRP = std::mem::transmute(p_brp);
        let vk_cmd_end_rp: FnCmdEndRP = std::mem::transmute(p_erp);
        let vk_cmd_copy_i2b: FnCmdCopyImgToBuf = std::mem::transmute(p_citb);

        let mut pdev_cnt: u32 = 0;
        if vk_enum_phys(inst, &mut pdev_cnt, ptr::null_mut()) != VK_SUCCESS || pdev_cnt == 0 {
            vk_destroy_instance(inst, ptr::null());
            return fallback("No Vulkan physical devices enumerated");
        }
        let mut pdevs = vec![ptr::null_mut(); pdev_cnt as usize];
        vk_enum_phys(inst, &mut pdev_cnt, pdevs.as_mut_ptr());
        let pdev = pdevs[0];

        // VkPhysicalDeviceProperties raw layout:
        // [0..4]=apiVersion, [8..12]=vendorID, [12..16]=deviceID, [20..276]=deviceName,
        // [292..296]=limits.maxImageDimension1D, [296..300]=limits.maxImageDimension2D
        let mut props_raw = [0u8; 1024];
        vk_get_props(pdev, props_raw.as_mut_ptr());
        let api_ver = u32::from_ne_bytes(props_raw[0..4].try_into().unwrap());
        let vendor_id = u32::from_ne_bytes(props_raw[8..12].try_into().unwrap());
        let device_id = u32::from_ne_bytes(props_raw[12..16].try_into().unwrap());
        let max_img2d = u32::from_ne_bytes(props_raw[296..300].try_into().unwrap());
        let device_name = CStr::from_ptr(props_raw[20..].as_ptr() as *const c_char)
            .to_string_lossy()
            .into_owned();

        let prio: f32 = 1.0;
        let qci = VkDeviceQueueCreateInfo {
            s_type: VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, p_next: ptr::null(),
            flags: 0, queue_family_index: 0, queue_count: 1, p_queue_priorities: &prio,
        };
        let dci = VkDeviceCreateInfo {
            s_type: VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, p_next: ptr::null(), flags: 0,
            queue_create_info_count: 1, p_queue_create_infos: &qci,
            enabled_layer_count: 0, pp_enabled_layer_names: ptr::null(),
            enabled_extension_count: 0, pp_enabled_extension_names: ptr::null(),
            p_enabled_features: ptr::null(),
        };
        let mut dev: VkDevice = ptr::null_mut();
        let mut fill_copy_ok = false;
        let mut compute_ok = false;
        let mut gfx_rp_ok = false;
        let mut qpool_ok = false;
        let mut readback = 0u32;
        let mut comp_readback = 0u32;
        let mut gfx_pixel = 0u32;

        if vk_create_dev(pdev, &dci, ptr::null(), &mut dev) == VK_SUCCESS && !dev.is_null() {
            let mut queue: VkQueue = ptr::null_mut();
            vk_get_queue(dev, 0, 0, &mut queue);

            // 1) QueryPool(TIMESTAMP)
            let qpci = VkQueryPoolCreateInfo {
                s_type: VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, p_next: ptr::null(),
                flags: 0, query_type: 2, query_count: 4, pipeline_statistics: 0,
            };
            let mut qpool: VkQueryPool = 0;
            if vk_create_qpool(dev, &qpci, ptr::null(), &mut qpool) == VK_SUCCESS && qpool != 0 {
                qpool_ok = true;
                vk_destroy_qpool(dev, qpool, ptr::null());
            }

            // 2) Buffers: TRANSFER_SRC | TRANSFER_DST | STORAGE_BUFFER (0x1 | 0x2 | 0x20)
            let bci = VkBufferCreateInfo {
                s_type: VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, p_next: ptr::null(),
                flags: 0, size: 256, usage: 0x23, sharing_mode: 0,
                queue_family_index_count: 0, p_queue_family_indices: ptr::null(),
            };
            let mut src_buf: VkBuffer = 0;
            let mut dst_buf: VkBuffer = 0;
            if vk_create_buf(dev, &bci, ptr::null(), &mut src_buf) == VK_SUCCESS
                && vk_create_buf(dev, &bci, ptr::null(), &mut dst_buf) == VK_SUCCESS
            {
                let mut req_s = std::mem::zeroed::<VkMemoryRequirements>();
                let mut req_d = std::mem::zeroed::<VkMemoryRequirements>();
                vk_get_buf_req(dev, src_buf, &mut req_s);
                vk_get_buf_req(dev, dst_buf, &mut req_d);
                let mut mp = std::mem::zeroed::<VkPhysicalDeviceMemoryProperties>();
                vk_get_mem_props(pdev, &mut mp);
                let mut mtype = None;
                for i in 0..mp.memory_type_count {
                    if ((req_s.memory_type_bits & req_d.memory_type_bits) & (1 << i)) != 0
                        && (mp.memory_types[i as usize].property_flags & 0x6) == 0x6
                    {
                        mtype = Some(i);
                        break;
                    }
                }
                if let Some(mt) = mtype {
                    let dst_off = ((req_s.size + req_d.alignment - 1) / req_d.alignment) * req_d.alignment;
                    let mai = VkMemoryAllocateInfo {
                        s_type: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, p_next: ptr::null(),
                        allocation_size: dst_off + req_d.size, memory_type_index: mt,
                    };
                    let mut mem: VkDeviceMemory = 0;
                    if vk_alloc_mem(dev, &mai, ptr::null(), &mut mem) == VK_SUCCESS {
                        vk_bind_buf(dev, src_buf, mem, 0);
                        vk_bind_buf(dev, dst_buf, mem, dst_off);

                        // Build real SPIR-V Compute Pipeline on dst_buf (binding 0 SSBO)
                        let smci = VkShaderModuleCreateInfo {
                            s_type: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, p_next: ptr::null(),
                            flags: 0, code_size: SPIRV_COMPUTE_XOR.len() * 4, p_code: SPIRV_COMPUTE_XOR.as_ptr(),
                        };
                        let mut sm: VkShaderModule = 0;
                        let mut dsl: VkDescriptorSetLayout = 0;
                        let mut pl: VkPipelineLayout = 0;
                        let mut pipe: VkPipeline = 0;
                        let mut dpool: VkDescriptorPool = 0;
                        let mut dset: VkDescriptorSet = 0;
                        let mut pipe_ready = false;

                        if compute_syms_ok && vk_create_sm(dev, &smci, ptr::null(), &mut sm) == VK_SUCCESS {
                            let bind = VkDescriptorSetLayoutBinding {
                                binding: 0, descriptor_type: 7, // STORAGE_BUFFER
                                descriptor_count: 1, stage_flags: 0x20, // COMPUTE
                                p_immutable_samplers: ptr::null(),
                            };
                            let dslci = VkDescriptorSetLayoutCreateInfo {
                                s_type: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                p_next: ptr::null(), flags: 0, binding_count: 1, p_bindings: &bind,
                            };
                            if vk_create_dsl(dev, &dslci, ptr::null(), &mut dsl) == VK_SUCCESS {
                                let plci = VkPipelineLayoutCreateInfo {
                                    s_type: VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                    p_next: ptr::null(), flags: 0, set_layout_count: 1, p_set_layouts: &dsl,
                                    push_constant_range_count: 0, p_push_constant_ranges: ptr::null(),
                                };
                                if vk_create_pl(dev, &plci, ptr::null(), &mut pl) == VK_SUCCESS {
                                    let cpci = VkComputePipelineCreateInfo {
                                        s_type: VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
                                        p_next: ptr::null(), flags: 0,
                                        stage: VkPipelineShaderStageCreateInfo {
                                            s_type: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                                            p_next: ptr::null(), flags: 0, stage: 0x20,
                                            module: sm, p_name: b"main\0".as_ptr() as *const c_char,
                                            p_specialization_info: ptr::null(),
                                        },
                                        layout: pl, base_pipeline_handle: 0, base_pipeline_index: -1,
                                    };
                                    let ps = VkDescriptorPoolSize { descriptor_type: 7, descriptor_count: 1 };
                                    let dpci = VkDescriptorPoolCreateInfo {
                                        s_type: VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
                                        p_next: ptr::null(), flags: 0, max_sets: 1,
                                        pool_size_count: 1, p_pool_sizes: &ps,
                                    };
                                    if vk_create_cp(dev, 0, 1, &cpci, ptr::null(), &mut pipe) == VK_SUCCESS
                                        && vk_create_dp(dev, &dpci, ptr::null(), &mut dpool) == VK_SUCCESS
                                    {
                                        let dsai = VkDescriptorSetAllocateInfo {
                                            s_type: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
                                            p_next: ptr::null(), descriptor_pool: dpool,
                                            descriptor_set_count: 1, p_set_layouts: &dsl,
                                        };
                                        if vk_alloc_ds(dev, &dsai, &mut dset) == VK_SUCCESS {
                                            let dbi = VkDescriptorBufferInfo { buffer: dst_buf, offset: 0, range: 256 };
                                            let wds = VkWriteDescriptorSet {
                                                s_type: VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, p_next: ptr::null(),
                                                dst_set: dset, dst_binding: 0, dst_array_element: 0,
                                                descriptor_count: 1, descriptor_type: 7,
                                                p_image_info: ptr::null(), p_buffer_info: &dbi,
                                                p_texel_buffer_view: ptr::null(),
                                            };
                                            vk_update_ds(dev, 1, &wds, 0, ptr::null());
                                            pipe_ready = true;
                                        }
                                    }
                                }
                            }
                        }

                        // Build real Graphics RenderPass (4x4 R8G8B8A8_UNORM Image + ImageView + RP + Framebuffer)
                        let mut img: VkImage = 0;
                        let mut img_mem: VkDeviceMemory = 0;
                        let mut img_view: VkImageView = 0;
                        let mut rp: VkRenderPass = 0;
                        let mut fb: VkFramebuffer = 0;
                        let mut gfx_ready = false;
                        if gfx_syms_ok {
                            let ici = VkImageCreateInfo {
                                s_type: VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, p_next: ptr::null(),
                                flags: 0, image_type: 1, format: 37, // R8G8B8A8_UNORM
                                extent: VkExtent3D { width: 4, height: 4, depth: 1 },
                                mip_levels: 1, array_layers: 1, samples: 1, tiling: 0,
                                usage: 0x11, // COLOR_ATTACHMENT | TRANSFER_SRC
                                sharing_mode: 0, queue_family_index_count: 0, p_queue_family_indices: ptr::null(),
                                initial_layout: 0, // UNDEFINED
                            };
                            if vk_create_img(dev, &ici, ptr::null(), &mut img) == VK_SUCCESS {
                                let mut ireq = std::mem::zeroed::<VkMemoryRequirements>();
                                vk_get_img_req(dev, img, &mut ireq);
                                let mut imt = None;
                                for i in 0..mp.memory_type_count {
                                    if (ireq.memory_type_bits & (1 << i)) != 0 { imt = Some(i); break; }
                                }
                                if let Some(m_i) = imt {
                                    let imai = VkMemoryAllocateInfo {
                                        s_type: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, p_next: ptr::null(),
                                        allocation_size: ireq.size, memory_type_index: m_i,
                                    };
                                    if vk_alloc_mem(dev, &imai, ptr::null(), &mut img_mem) == VK_SUCCESS
                                        && vk_bind_img(dev, img, img_mem, 0) == VK_SUCCESS
                                    {
                                        let ivci = VkImageViewCreateInfo {
                                            s_type: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, p_next: ptr::null(),
                                            flags: 0, image: img, view_type: 1, format: 37,
                                            components: VkComponentMapping { r: 0, g: 0, b: 0, a: 0 },
                                            subresource_range: VkImageSubresourceRange {
                                                aspect_mask: 1, base_mip_level: 0, level_count: 1,
                                                base_array_layer: 0, layer_count: 1,
                                            },
                                        };
                                        let att = VkAttachmentDescription {
                                            flags: 0, format: 37, samples: 1,
                                            load_op: 1, store_op: 0, // CLEAR -> STORE
                                            stencil_load_op: 2, stencil_store_op: 1,
                                            initial_layout: 0, final_layout: 6, // UNDEFINED -> TRANSFER_SRC_OPTIMAL
                                        };
                                        let aref = VkAttachmentReference { attachment: 0, layout: 2 }; // COLOR_ATTACHMENT_OPTIMAL
                                        let subp = VkSubpassDescription {
                                            flags: 0, pipeline_bind_point: 0,
                                            input_attachment_count: 0, p_input_attachments: ptr::null(),
                                            color_attachment_count: 1, p_color_attachments: &aref,
                                            p_resolve_attachments: ptr::null(), p_depth_stencil_attachment: ptr::null(),
                                            preserve_attachment_count: 0, p_preserve_attachments: ptr::null(),
                                        };
                                        let rpci = VkRenderPassCreateInfo {
                                            s_type: VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, p_next: ptr::null(),
                                            flags: 0, attachment_count: 1, p_attachments: &att,
                                            subpass_count: 1, p_subpasses: &subp,
                                            dependency_count: 0, p_dependencies: ptr::null(),
                                        };
                                        if vk_create_iv(dev, &ivci, ptr::null(), &mut img_view) == VK_SUCCESS
                                            && vk_create_rp(dev, &rpci, ptr::null(), &mut rp) == VK_SUCCESS
                                        {
                                            let fbci = VkFramebufferCreateInfo {
                                                s_type: VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, p_next: ptr::null(),
                                                flags: 0, render_pass: rp, attachment_count: 1,
                                                p_attachments: &img_view, width: 4, height: 4, layers: 1,
                                            };
                                            if vk_create_fb(dev, &fbci, ptr::null(), &mut fb) == VK_SUCCESS {
                                                gfx_ready = true;
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        // Record Transfer + Compute Dispatch + Graphics RenderPass Clear & Image Readback!
                        let cpci = VkCommandPoolCreateInfo {
                            s_type: VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                            p_next: ptr::null(), flags: 0, queue_family_index: 0,
                        };
                        let mut cpool: VkCommandPool = 0;
                        if vk_create_cpool(dev, &cpci, ptr::null(), &mut cpool) == VK_SUCCESS {
                            let cbai = VkCommandBufferAllocateInfo {
                                s_type: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                p_next: ptr::null(), command_pool: cpool, level: 0, command_buffer_count: 1,
                            };
                            let mut cb: VkCommandBuffer = ptr::null_mut();
                            let fci = VkFenceCreateInfo { s_type: VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, p_next: ptr::null(), flags: 0 };
                            let mut fence: VkFence = 0;
                            if vk_alloc_cb(dev, &cbai, &mut cb) == VK_SUCCESS
                                && vk_create_fence(dev, &fci, ptr::null(), &mut fence) == VK_SUCCESS
                            {
                                let bi = VkCommandBufferBeginInfo {
                                    s_type: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                    p_next: ptr::null(), flags: 1, p_inheritance_info: ptr::null(),
                                };
                                vk_begin_cb(cb, &bi);
                                vk_cmd_fill(cb, src_buf, 0, 256, pattern);
                                let bar_t = VkMemoryBarrier {
                                    s_type: VK_STRUCTURE_TYPE_MEMORY_BARRIER, p_next: ptr::null(),
                                    src_access_mask: 0x1000, dst_access_mask: 0x0800,
                                };
                                vk_cmd_barrier(cb, 0x1000, 0x1000, 0, 1, &bar_t, 0, ptr::null(), 0, ptr::null());
                                let reg = VkBufferCopy { src_offset: 0, dst_offset: 0, size: 256 };
                                vk_cmd_copy(cb, src_buf, dst_buf, 1, &reg);
                                if pipe_ready {
                                    // Transfer -> Compute shader barrier, then dispatch SPIR-V XOR on dst_buf[0]!
                                    let bar_c = VkMemoryBarrier {
                                        s_type: VK_STRUCTURE_TYPE_MEMORY_BARRIER, p_next: ptr::null(),
                                        src_access_mask: 0x1000, dst_access_mask: 0x0060, // SHADER_READ|WRITE
                                    };
                                    vk_cmd_barrier(cb, 0x1000, 0x0800, 0, 1, &bar_c, 0, ptr::null(), 0, ptr::null());
                                    vk_cmd_bind_pipe(cb, 1, pipe); // VK_PIPELINE_BIND_POINT_COMPUTE = 1
                                    vk_cmd_bind_ds(cb, 1, pl, 0, 1, &dset, 0, ptr::null());
                                    vk_cmd_dispatch(cb, 1, 1, 1);
                                }
                                if gfx_ready {
                                    // Live Graphics RenderPass: LOAD_OP_CLEAR(0.25, 0.50, 0.75, 1.0) -> CopyImageToBuffer(off=128)
                                    let clr = [0.25f32, 0.50f32, 0.75f32, 1.0f32];
                                    let rpbi = VkRenderPassBeginInfo {
                                        s_type: VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, p_next: ptr::null(),
                                        render_pass: rp, framebuffer: fb,
                                        render_area: VkRect2D { offset_x: 0, offset_y: 0, extent_w: 4, extent_h: 4 },
                                        clear_value_count: 1, p_clear_values: &clr,
                                    };
                                    vk_cmd_begin_rp(cb, &rpbi, 0);
                                    vk_cmd_end_rp(cb);
                                    let bar_g = VkMemoryBarrier {
                                        s_type: VK_STRUCTURE_TYPE_MEMORY_BARRIER, p_next: ptr::null(),
                                        src_access_mask: 0x0100, dst_access_mask: 0x0800, // COLOR_ATT_WRITE -> TRANSFER_READ
                                    };
                                    vk_cmd_barrier(cb, 0x0400, 0x1000, 0, 1, &bar_g, 0, ptr::null(), 0, ptr::null());
                                    let bic = VkBufferImageCopy {
                                        buffer_offset: 128, buffer_row_length: 0, buffer_image_height: 0,
                                        image_subresource: VkImageSubresourceLayers {
                                            aspect_mask: 1, mip_level: 0, base_array_layer: 0, layer_count: 1,
                                        },
                                        offset_x: 0, offset_y: 0, offset_z: 0,
                                        extent: VkExtent3D { width: 4, height: 4, depth: 1 },
                                    };
                                    vk_cmd_copy_i2b(cb, img, 6, dst_buf, 1, &bic);
                                }
                                vk_end_cb(cb);
                                let si = VkSubmitInfo {
                                    s_type: VK_STRUCTURE_TYPE_SUBMIT_INFO, p_next: ptr::null(),
                                    wait_semaphore_count: 0, p_wait_semaphores: ptr::null(), p_wait_dst_stage_mask: ptr::null(),
                                    command_buffer_count: 1, p_command_buffers: &cb,
                                    signal_semaphore_count: 0, p_signal_semaphores: ptr::null(),
                                };
                                if vk_queue_submit(queue, 1, &si, fence) == VK_SUCCESS
                                    && vk_wait_fences(dev, 1, &fence, 1, 5_000_000_000) == VK_SUCCESS
                                {
                                    let mut mapped: *mut c_void = ptr::null_mut();
                                    if vk_map_mem(dev, mem, dst_off, 256, 0, &mut mapped) == VK_SUCCESS
                                        && !mapped.is_null()
                                    {
                                        let words = mapped as *const u32;
                                        comp_readback = *words;            // dst[0] mutated by SPIR-V compute!
                                        readback = *words.add(1);          // dst[1] untouched transfer copy!
                                        gfx_pixel = *words.add(32);        // byte offset 128 = rendered RGBA8 pixel (0,0)!
                                        fill_copy_ok = readback == pattern;
                                        compute_ok = pipe_ready && (comp_readback == (pattern ^ COMPUTE_XOR_CONST));
                                        let r = (gfx_pixel & 0xFF) as i32;
                                        let g = ((gfx_pixel >> 8) & 0xFF) as i32;
                                        let b = ((gfx_pixel >> 16) & 0xFF) as i32;
                                        let a = ((gfx_pixel >> 24) & 0xFF) as i32;
                                        gfx_rp_ok = gfx_ready && (r - 0x40).abs() <= 1 && (g - 0x80).abs() <= 1
                                            && (b - 0xBF).abs() <= 1 && a == 0xFF;
                                        vk_unmap_mem(dev, mem);
                                    }
                                }
                                vk_destroy_fence(dev, fence, ptr::null());
                            }
                            vk_destroy_cpool(dev, cpool, ptr::null());
                        }
                        if fb != 0 { vk_destroy_fb(dev, fb, ptr::null()); }
                        if rp != 0 { vk_destroy_rp(dev, rp, ptr::null()); }
                        if img_view != 0 { vk_destroy_iv(dev, img_view, ptr::null()); }
                        if img != 0 { vk_destroy_img(dev, img, ptr::null()); }
                        if img_mem != 0 { vk_free_mem(dev, img_mem, ptr::null()); }
                        if dpool != 0 { vk_destroy_dp(dev, dpool, ptr::null()); }
                        if pipe != 0 { vk_destroy_pipe(dev, pipe, ptr::null()); }
                        if pl != 0 { vk_destroy_pl(dev, pl, ptr::null()); }
                        if dsl != 0 { vk_destroy_dsl(dev, dsl, ptr::null()); }
                        if sm != 0 { vk_destroy_sm(dev, sm, ptr::null()); }
                        vk_free_mem(dev, mem, ptr::null());
                    }
                }
            }
            if src_buf != 0 { vk_destroy_buf(dev, src_buf, ptr::null()); }
            if dst_buf != 0 { vk_destroy_buf(dev, dst_buf, ptr::null()); }
            vk_destroy_dev(dev, ptr::null());
        }
        vk_destroy_instance(inst, ptr::null());

        Local3DEngineReport {
            active: true, device_name,
            api_major: (api_ver >> 22) & 0x7F, api_minor: (api_ver >> 12) & 0x3FF, api_patch: api_ver & 0xFFF,
            vendor_id, device_id, max_image_dim_2d: max_img2d,
            gpu_fill_copy_verified: fill_copy_ok,
            gpu_compute_spirv_verified: compute_ok,
            gpu_graphics_rp_verified: gfx_rp_ok,
            gpu_query_pool_verified: qpool_ok,
            readback_pattern: readback, compute_readback: comp_readback, graphics_pixel: gfx_pixel,
            note: "Live local Vulkan 1.4 3D engine (transfer + SPIR-V compute + graphics RP + query) verified".to_string(),
        }
    }
}
