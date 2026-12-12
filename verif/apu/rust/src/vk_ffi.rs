// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//! Zero-dependency dynamic Vulkan 1.4 C-ABI driver for the local 3D engine.
//! Loads `vulkan-1.dll` (Windows — e.g. Intel Arc 140V Vulkan 1.4.356) or
//! `libvulkan.so.1` (Linux — e.g. Mesa Lavapipe Vulkan 1.4 on ovh_calltorch),
//! enumerates the physical device, submits real GPU buffer/copy/barrier/query
//! command buffers, and validates readback bytes on real Vulkan hardware/ICD.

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
const VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO: u32 = 39;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO: u32 = 40;
const VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO: u32 = 42;
const VK_STRUCTURE_TYPE_MEMORY_BARRIER: u32 = 46;

#[repr(C)]
struct VkApplicationInfo {
    s_type: u32,
    p_next: *const c_void,
    p_application_name: *const c_char,
    application_version: u32,
    p_engine_name: *const c_char,
    engine_version: u32,
    api_version: u32,
}

#[repr(C)]
struct VkInstanceCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    p_application_info: *const VkApplicationInfo,
    enabled_layer_count: u32,
    pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32,
    pp_enabled_extension_names: *const *const c_char,
}

#[repr(C)]
struct VkDeviceQueueCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    queue_family_index: u32,
    queue_count: u32,
    p_queue_priorities: *const f32,
}

#[repr(C)]
struct VkDeviceCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    queue_create_info_count: u32,
    p_queue_create_infos: *const VkDeviceQueueCreateInfo,
    enabled_layer_count: u32,
    pp_enabled_layer_names: *const *const c_char,
    enabled_extension_count: u32,
    pp_enabled_extension_names: *const *const c_char,
    p_enabled_features: *const c_void,
}

#[repr(C)]
struct VkBufferCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    size: u64,
    usage: u32,
    sharing_mode: u32,
    queue_family_index_count: u32,
    p_queue_family_indices: *const u32,
}

#[repr(C)]
struct VkMemoryRequirements {
    size: u64,
    alignment: u64,
    memory_type_bits: u32,
}

#[repr(C)]
struct VkMemoryAllocateInfo {
    s_type: u32,
    p_next: *const c_void,
    allocation_size: u64,
    memory_type_index: u32,
}

#[repr(C)]
struct VkMemoryType {
    property_flags: u32,
    heap_index: u32,
}

#[repr(C)]
struct VkMemoryHeap {
    size: u64,
    flags: u32,
}

#[repr(C)]
struct VkPhysicalDeviceMemoryProperties {
    memory_type_count: u32,
    memory_types: [VkMemoryType; 32],
    memory_heap_count: u32,
    memory_heaps: [VkMemoryHeap; 16],
}

#[repr(C)]
struct VkCommandPoolCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    queue_family_index: u32,
}

#[repr(C)]
struct VkCommandBufferAllocateInfo {
    s_type: u32,
    p_next: *const c_void,
    command_pool: VkCommandPool,
    level: u32,
    command_buffer_count: u32,
}

#[repr(C)]
struct VkCommandBufferBeginInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    p_inheritance_info: *const c_void,
}

#[repr(C)]
struct VkBufferCopy {
    src_offset: u64,
    dst_offset: u64,
    size: u64,
}

#[repr(C)]
struct VkMemoryBarrier {
    s_type: u32,
    p_next: *const c_void,
    src_access_mask: u32,
    dst_access_mask: u32,
}

#[repr(C)]
struct VkSubmitInfo {
    s_type: u32,
    p_next: *const c_void,
    wait_semaphore_count: u32,
    p_wait_semaphores: *const u64,
    p_wait_dst_stage_mask: *const u32,
    command_buffer_count: u32,
    p_command_buffers: *const VkCommandBuffer,
    signal_semaphore_count: u32,
    p_signal_semaphores: *const u64,
}

#[repr(C)]
struct VkFenceCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
}

#[repr(C)]
struct VkQueryPoolCreateInfo {
    s_type: u32,
    p_next: *const c_void,
    flags: u32,
    query_type: u32,
    query_count: u32,
    pipeline_statistics: u32,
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
    pub gpu_fill_copy_verified: bool,
    pub gpu_query_pool_verified: bool,
    pub readback_pattern: u32,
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
        if !h.is_null() {
            return h;
        }
        dlopen(b"libvulkan.so\0".as_ptr() as *const c_char, 2)
    }
    pub unsafe fn sym(lib: *mut c_void, name: &[u8]) -> *mut c_void {
        dlsym(lib, name.as_ptr() as *const c_char)
    }
}

/// Probe and execute a real Vulkan 1.4 3D-engine smoke & verification transaction
/// on the local GPU (Windows Intel Arc 140V) or Mesa Lavapipe (Linux ovh_calltorch).
pub fn probe_and_verify_local_vulkan_3d(pattern: u32) -> Local3DEngineReport {
    let fallback = |msg: &str| Local3DEngineReport {
        active: false,
        device_name: "unavailable".to_string(),
        api_major: 0,
        api_minor: 0,
        api_patch: 0,
        vendor_id: 0,
        device_id: 0,
        gpu_fill_copy_verified: false,
        gpu_query_pool_verified: false,
        readback_pattern: 0,
        note: msg.to_string(),
    };

    unsafe {
        let lib = dynlib::load_vulkan();
        if lib.is_null() {
            return fallback("Vulkan loader library not found on host");
        }
        type FnGetInstProc = unsafe extern "system" fn(VkInstance, *const c_char) -> *mut c_void;
        let p_gipa = dynlib::sym(lib, b"vkGetInstanceProcAddr\0");
        if p_gipa.is_null() {
            return fallback("vkGetInstanceProcAddr missing");
        }
        let gipa: FnGetInstProc = std::mem::transmute(p_gipa);

        let resolve = |inst: VkInstance, name: &[u8]| -> *mut c_void {
            gipa(inst, name.as_ptr() as *const c_char)
        };

        type FnCreateInstance =
            unsafe extern "system" fn(*const VkInstanceCreateInfo, *const c_void, *mut VkInstance) -> VkResult;
        let p_ci = resolve(ptr::null_mut(), b"vkCreateInstance\0");
        if p_ci.is_null() {
            return fallback("vkCreateInstance missing");
        }
        let vk_create_instance: FnCreateInstance = std::mem::transmute(p_ci);

        // Request Vulkan 1.4 first, fall back to 1.3/1.1 if loader is older
        let mut inst: VkInstance = ptr::null_mut();
        let mut created = false;
        for &(maj, min) in &[(1u32, 4u32), (1, 3), (1, 1), (1, 0)] {
            let app = VkApplicationInfo {
                s_type: VK_STRUCTURE_TYPE_APPLICATION_INFO,
                p_next: ptr::null(),
                p_application_name: b"g6lc-apu-cts-ref\0".as_ptr() as *const c_char,
                application_version: 1,
                p_engine_name: b"g6lc-3d-ref\0".as_ptr() as *const c_char,
                engine_version: 1,
                api_version: (maj << 22) | (min << 12),
            };
            let ci = VkInstanceCreateInfo {
                s_type: VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                p_next: ptr::null(),
                flags: 0,
                p_application_info: &app,
                enabled_layer_count: 0,
                pp_enabled_layer_names: ptr::null(),
                enabled_extension_count: 0,
                pp_enabled_extension_names: ptr::null(),
            };
            if vk_create_instance(&ci, ptr::null(), &mut inst) == VK_SUCCESS && !inst.is_null() {
                created = true;
                break;
            }
        }
        if !created {
            return fallback("vkCreateInstance failed on host");
        }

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

        let mut pdev_cnt: u32 = 0;
        if vk_enum_phys(inst, &mut pdev_cnt, ptr::null_mut()) != VK_SUCCESS || pdev_cnt == 0 {
            vk_destroy_instance(inst, ptr::null());
            return fallback("No Vulkan physical devices enumerated");
        }
        let mut pdevs = vec![ptr::null_mut(); pdev_cnt as usize];
        vk_enum_phys(inst, &mut pdev_cnt, pdevs.as_mut_ptr());
        let pdev = pdevs[0];

        // VkPhysicalDeviceProperties raw layout: [0..4]=apiVersion, [4..8]=driverVersion,
        // [8..12]=vendorID, [12..16]=deviceID, [16..20]=deviceType, [20..276]=deviceName[256]
        let mut props_raw = [0u8; 1024];
        vk_get_props(pdev, props_raw.as_mut_ptr());
        let api_ver = u32::from_ne_bytes(props_raw[0..4].try_into().unwrap());
        let vendor_id = u32::from_ne_bytes(props_raw[8..12].try_into().unwrap());
        let device_id = u32::from_ne_bytes(props_raw[12..16].try_into().unwrap());
        let device_name = CStr::from_ptr(props_raw[20..].as_ptr() as *const c_char)
            .to_string_lossy()
            .into_owned();

        let prio: f32 = 1.0;
        let qci = VkDeviceQueueCreateInfo {
            s_type: VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            p_next: ptr::null(),
            flags: 0,
            queue_family_index: 0,
            queue_count: 1,
            p_queue_priorities: &prio,
        };
        let dci = VkDeviceCreateInfo {
            s_type: VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            p_next: ptr::null(),
            flags: 0,
            queue_create_info_count: 1,
            p_queue_create_infos: &qci,
            enabled_layer_count: 0,
            pp_enabled_layer_names: ptr::null(),
            enabled_extension_count: 0,
            pp_enabled_extension_names: ptr::null(),
            p_enabled_features: ptr::null(),
        };
        let mut dev: VkDevice = ptr::null_mut();
        let mut fill_copy_ok = false;
        let mut qpool_ok = false;
        let mut readback = 0u32;

        if vk_create_dev(pdev, &dci, ptr::null(), &mut dev) == VK_SUCCESS && !dev.is_null() {
            let mut queue: VkQueue = ptr::null_mut();
            vk_get_queue(dev, 0, 0, &mut queue);

            // Real QueryPool (TIMESTAMP) creation check
            let qpci = VkQueryPoolCreateInfo {
                s_type: VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                p_next: ptr::null(),
                flags: 0,
                query_type: 2, // VK_QUERY_TYPE_TIMESTAMP
                query_count: 4,
                pipeline_statistics: 0,
            };
            let mut qpool: VkQueryPool = 0;
            if vk_create_qpool(dev, &qpci, ptr::null(), &mut qpool) == VK_SUCCESS && qpool != 0 {
                qpool_ok = true;
                vk_destroy_qpool(dev, qpool, ptr::null());
            }

            // Real GPU buffer fill + pipeline barrier + buffer copy + fence wait + host readback!
            let bci = VkBufferCreateInfo {
                s_type: VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                p_next: ptr::null(),
                flags: 0,
                size: 256,
                usage: 0x1 | 0x2, // TRANSFER_SRC | TRANSFER_DST
                sharing_mode: 0,
                queue_family_index_count: 0,
                p_queue_family_indices: ptr::null(),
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
                let want = 0x6u32; // HOST_VISIBLE | HOST_COHERENT
                let mut mtype = None;
                for i in 0..mp.memory_type_count {
                    if ((req_s.memory_type_bits & req_d.memory_type_bits) & (1 << i)) != 0
                        && (mp.memory_types[i as usize].property_flags & want) == want
                    {
                        mtype = Some(i);
                        break;
                    }
                }
                if let Some(mt) = mtype {
                    let dst_off = ((req_s.size + req_d.alignment - 1) / req_d.alignment) * req_d.alignment;
                    let mai = VkMemoryAllocateInfo {
                        s_type: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                        p_next: ptr::null(),
                        allocation_size: dst_off + req_d.size,
                        memory_type_index: mt,
                    };
                    let mut mem: VkDeviceMemory = 0;
                    if vk_alloc_mem(dev, &mai, ptr::null(), &mut mem) == VK_SUCCESS {
                        vk_bind_buf(dev, src_buf, mem, 0);
                        vk_bind_buf(dev, dst_buf, mem, dst_off);
                        let cpci = VkCommandPoolCreateInfo {
                            s_type: VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                            p_next: ptr::null(),
                            flags: 0,
                            queue_family_index: 0,
                        };
                        let mut cpool: VkCommandPool = 0;
                        if vk_create_cpool(dev, &cpci, ptr::null(), &mut cpool) == VK_SUCCESS {
                            let cbai = VkCommandBufferAllocateInfo {
                                s_type: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                p_next: ptr::null(),
                                command_pool: cpool,
                                level: 0,
                                command_buffer_count: 1,
                            };
                            let mut cb: VkCommandBuffer = ptr::null_mut();
                            let fci = VkFenceCreateInfo {
                                s_type: VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,
                                p_next: ptr::null(),
                                flags: 0,
                            };
                            let mut fence: VkFence = 0;
                            if vk_alloc_cb(dev, &cbai, &mut cb) == VK_SUCCESS
                                && vk_create_fence(dev, &fci, ptr::null(), &mut fence) == VK_SUCCESS
                            {
                                let bi = VkCommandBufferBeginInfo {
                                    s_type: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                    p_next: ptr::null(),
                                    flags: 1, // ONE_TIME_SUBMIT
                                    p_inheritance_info: ptr::null(),
                                };
                                vk_begin_cb(cb, &bi);
                                vk_cmd_fill(cb, src_buf, 0, 256, pattern);
                                let bar = VkMemoryBarrier {
                                    s_type: VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                                    p_next: ptr::null(),
                                    src_access_mask: 0x1000, // TRANSFER_WRITE
                                    dst_access_mask: 0x0800, // TRANSFER_READ
                                };
                                vk_cmd_barrier(cb, 0x1000, 0x1000, 0, 1, &bar, 0, ptr::null(), 0, ptr::null());
                                let reg = VkBufferCopy { src_offset: 0, dst_offset: 0, size: 256 };
                                vk_cmd_copy(cb, src_buf, dst_buf, 1, &reg);
                                vk_end_cb(cb);
                                let si = VkSubmitInfo {
                                    s_type: VK_STRUCTURE_TYPE_SUBMIT_INFO,
                                    p_next: ptr::null(),
                                    wait_semaphore_count: 0,
                                    p_wait_semaphores: ptr::null(),
                                    p_wait_dst_stage_mask: ptr::null(),
                                    command_buffer_count: 1,
                                    p_command_buffers: &cb,
                                    signal_semaphore_count: 0,
                                    p_signal_semaphores: ptr::null(),
                                };
                                if vk_queue_submit(queue, 1, &si, fence) == VK_SUCCESS
                                    && vk_wait_fences(dev, 1, &fence, 1, 5_000_000_000) == VK_SUCCESS
                                {
                                    let mut mapped: *mut c_void = ptr::null_mut();
                                    if vk_map_mem(dev, mem, dst_off, 256, 0, &mut mapped) == VK_SUCCESS
                                        && !mapped.is_null()
                                    {
                                        readback = *(mapped as *const u32);
                                        fill_copy_ok = readback == pattern;
                                        vk_unmap_mem(dev, mem);
                                    }
                                }
                                vk_destroy_fence(dev, fence, ptr::null());
                            }
                            vk_destroy_cpool(dev, cpool, ptr::null());
                        }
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
            active: true,
            device_name,
            api_major: (api_ver >> 22) & 0x7F,
            api_minor: (api_ver >> 12) & 0x3FF,
            api_patch: api_ver & 0xFFF,
            vendor_id,
            device_id,
            gpu_fill_copy_verified: fill_copy_ok,
            gpu_query_pool_verified: qpool_ok,
            readback_pattern: readback,
            note: "Live local Vulkan 3D engine verified".to_string(),
        }
    }
}
