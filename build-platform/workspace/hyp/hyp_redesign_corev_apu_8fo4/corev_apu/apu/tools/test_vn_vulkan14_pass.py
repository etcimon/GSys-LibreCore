#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Regression checks for the Vulkan 1.4 large-pass grouped simplifications."""
import copy
import sys
import tomllib
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(TOOLS / 'shader'))

import gen_fmt_table  # noqa: E402
import gen_vn_tables as gvt  # noqa: E402
import sh_opcodes  # noqa: E402
import spirv_model  # noqa: E402
import spirv_scan  # noqa: E402
import vn_golden  # noqa: E402


class Vulkan14LargePassTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.profile = tomllib.loads(
            (TOOLS / 'vn_device_profile.toml').read_text(encoding='utf-8'))
        cls.model = gvt.Model(cls.profile)
        cls.names = cls.model.read_command_set(TOOLS / 'vn_command_set.txt')
        cls.unfit = cls.model.run(cls.names)
        cls.asm = cls.model.assemble()

    def test_profile_audit_passes_at_vulkan_1_4(self):
        audit = gvt.audit_profile(self.profile)
        self.assertEqual(audit['apiVersion'], '1.4.0')
        self.assertEqual(audit['status'], 'pass')
        self.assertEqual(audit['findings'], [])
        self.assertGreaterEqual(audit['checkedRules'], 88)

    def test_all_vulkan_1_4_commands_build_cleanly(self):
        self.assertEqual(self.unfit, {})
        self.assertGreaterEqual(len(self.model.cmd_progs), 234)
        for cmd in (
            'vkCmdSetCullMode', 'vkCmdSetFrontFace', 'vkCmdSetPrimitiveTopology',
            'vkCmdSetViewportWithCount', 'vkCmdSetScissorWithCount',
            'vkCmdBindVertexBuffers2', 'vkCmdBindIndexBuffer2',
            'vkCmdSetLineStipple', 'vkCmdBeginRendering', 'vkCmdEndRendering',
            'vkCmdSetRenderingAttachmentLocations',
            'vkCmdPipelineBarrier2', 'vkQueueSubmit2',
            'vkCmdCopyBuffer2', 'vkCmdCopyImage2', 'vkCmdBlitImage2',
            'vkCmdResolveImage2', 'vkResetQueryPool',
            'vkGetSemaphoreCounterValue', 'vkSignalSemaphore', 'vkWaitSemaphores',
            'vkGetBufferDeviceAddress', 'vkCmdDrawIndirectCount',
            'vkCmdDrawIndexedIndirectCount', 'vkCmdPushDescriptorSet',
            'vkCmdPushDescriptorSet2', 'vkCmdPushConstants2',
            'vkCmdBindDescriptorSets2', 'vkGetDeviceBufferMemoryRequirements',
            'vkGetDeviceImageMemoryRequirements', 'vkUnmapMemory2',
            'vkTransitionImageLayout', 'vkCreatePrivateDataSlot',
        ):
            self.assertIn(cmd, self.model.cmd_progs)

    def test_vulkan_1_1_to_1_4_feature_and_property_rollups_non_zero(self):
        for nm in ('VkPhysicalDeviceVulkan11Features',
                   'VkPhysicalDeviceVulkan12Features',
                   'VkPhysicalDeviceVulkan13Features',
                   'VkPhysicalDeviceVulkan14Features',
                   'VkPhysicalDeviceVulkan11Properties',
                   'VkPhysicalDeviceVulkan12Properties',
                   'VkPhysicalDeviceVulkan13Properties',
                   'VkPhysicalDeviceVulkan14Properties'):
            ty = self.model.reg.type_table[nm]
            words = self.model.profile_words(ty)
            self.assertIsNotNone(words, nm)
            self.assertTrue(any(w != 0 for w in words), f'{nm} unexpectedly all-zero')

    def test_format_table_audit_clean(self):
        rows = gen_fmt_table.load()
        self.assertEqual(gen_fmt_table.audit_profile(rows), 0)
        names, _, bpp, attr = self.model.img_fmt_tables()
        self.assertGreaterEqual(len(names), 40)
        self.assertEqual(len(bpp), 64)
        self.assertEqual(len(attr), 64)

    def test_clear_uses_full_device_format_id(self):
        names, _, _, _ = self.model.img_fmt_tables()
        fmt = names.index('R8_UINT')
        self.assertEqual(vn_golden.img_clear_texel(self.model, fmt, [0xa5]), b'\xa5')
        fmt = names.index('R8G8_UINT')
        self.assertEqual(vn_golden.img_clear_texel(self.model, fmt, [1, 255]), b'\x01\xff')

    def test_format_columns_and_image_usage(self):
        # Vulkan registry values, independent of the generator's enum parser.
        props = self.model.fmt3()
        self.assertEqual(len(props), 768)
        self.assertEqual(props[3*37:3*37+3], [0xc000, 0xd183, 0x40])
        optimal, linear = self.model.fmt_usage(0), self.model.fmt_usage(1)
        self.assertEqual(optimal[37], 0x1f)
        self.assertEqual({i: m for i, m in enumerate(linear) if m},
                         {i: 3 for i in (9, 16, 37, 43, 44, 50)})
        self.assertEqual(optimal[126], 0x27)  # D32_SFLOAT
        self.assertEqual(optimal[131], 7)     # BC1_RGB_UNORM_BLOCK
        self.assertFalse(any(self.model.fmt_usage(2)))

    def test_unwired_fragment_interlock_not_admitted(self):
        self.assertNotIn('VK_EXT_fragment_shader_interlock', self.profile['device_extensions'])
        for kind in ('Pixel', 'Sample'):
            self.assertFalse(self.profile['features'][f'fragmentShader{kind}Interlock'])
        self.assertTrue(spirv_scan.CAP_OK.isdisjoint({5363, 5372, 5378}))
        self.assertTrue(spirv_scan.ACCEPT.isdisjoint({5364, 5365}))
        for mode in range(5366, 5372):
            with self.assertRaises(spirv_scan.Fault) as caught:
                spirv_scan.Scanner([]).h_16(16, [4, mode], 5)
            self.assertEqual(caught.exception.code, spirv_scan.FAULT['EXECMODE'])

    def test_ordered_pixel_interlock_leaf_only(self):
        vectors = TOOLS.parents[2] / 'verif/tb/apu/sh_vectors'
        words = [int(x, 16) for x in (vectors / 'fs_interlock_1.hex').read_text().split()]
        self.assertEqual(words[6], 4)  # no force-order bit
        code = words[8:8 + words[0]]
        with self.assertRaises(spirv_scan.Fault) as refused:
            spirv_scan.Scanner(code).scan()
        self.assertEqual(refused.exception.code, spirv_scan.FAULT['CAP'])
        sc = spirv_scan.Scanner(code, ordered_quads=True).scan()
        self.assertTrue(sc.entry_words()[3] & (1 << 25))
        model = spirv_model.Model(words, ordered_quads=True)
        model.run()
        self.assertIsNone(model.fault)
        self.assertTrue(all(s['done'] and not s['locked'] for s in model.ivs))
        oracle = [int(x, 16) for x in (vectors / 'fs_interlock_1.exp').read_text().split()]
        self.assertEqual(model.outputs()[0], oracle[9:9 + 68])
        for before, after in ((5366, 5367), (5366, 5368), (5366, 5370),
                              (0x10000 | 5364, 0x10000), (0x10000 | 5365, 0x10000),
                              (0x10000 | 5365, 0x10000 | 5364),
                              (0x10000 | 5365, 0x10000 | 252)):
            bad = code.copy()
            bad[bad.index(before)] = after
            with self.subTest(before=before, after=after), self.assertRaises(spirv_scan.Fault):
                spirv_scan.Scanner(bad, ordered_quads=True).scan()

    def test_shader_geometry_and_profile_rom(self):
        sv = (TOOLS.parent / 'include/g6lc_apu_vn_pkg.sv').read_text(encoding='utf-8')
        self.assertEqual(gvt.emit_sv(self.model, self.asm, self.profile), sv)
        for lanes, waves, cap, valid in ((4, 8, 32, False), (8, 16, 128, False),
                                         (4, 64, 256, True), (8, 32, 256, True),
                                         (8, 64, 256, True), (16, 32, 256, False)):
            with self.subTest(lanes=lanes, waves=waves):
                p = copy.deepcopy(self.profile)
                gvt.apply_sku_cfg(p, lanes=lanes, waves=waves)
                self.assertEqual(p['memory'], self.profile['memory'])
                self.assertEqual(p['limits']['maxComputeWorkGroupInvocations'], cap)
                self.assertEqual(p['limits']['maxComputeWorkGroupSize'], [cap, cap, min(cap, 64)])
                self.assertEqual(gvt.audit_profile(p, waves=waves)['status'] == 'pass', valid)
        p = copy.deepcopy(self.profile)
        p['limits']['maxComputeWorkGroupInvocations'] = 512
        self.assertEqual(gvt.audit_profile(p, waves=64)['status'], 'fail')

    def test_shader_opcodes_capabilities_and_mirror_clamp_to_edge(self):
        for opc in (113, 114, 117, 120, 333, 339, 345, 349, 4431, 5630, 5631):
            self.assertIn(opc, sh_opcodes.ACCEPT)
        for cap in (22, 39, 53, 61, 67, 4427, 4433, 4448, 5345, 5347, 5629, 6026):
            self.assertIn(cap, spirv_scan.CAP_OK)
        self.assertEqual(spirv_scan.MAX_LOCAL, 256)
        self.assertEqual(spirv_model.twrap(-1, 8, 4), (0, 0))
        self.assertEqual(spirv_model.twrap(-2, 8, 4), (0, 1))
        self.assertEqual(spirv_model.twrap(-99, 8, 4), (0, 7))
        self.assertEqual(spirv_model.twrap(99, 8, 4), (0, 7))
        self.assertEqual(vn_golden.GP_PAY_WORDS, 72)


if __name__ == '__main__':
    unittest.main()
