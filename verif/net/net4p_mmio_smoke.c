/* Copyright (c) 2026 Etienne Cimon
 * SPDX-License-Identifier: MIT
 * Bare-metal M-mode smoke verifying 4-port / multi-speed (1G/2.5G/5G/10G)
 * virtio-mmio slots (0x30008000..0x30008600) and native regs (0x3000f000)
 * on a freshly built hyp8 model in <1M cycles (~5 seconds). */
typedef unsigned int u32;
typedef unsigned long u64;

#define UART0 ((volatile unsigned char *)0x10000000UL)
#define NET_BASE 0x30000000UL

static void putc_(char c) { UART0[0] = (unsigned char)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void putdec(u64 v) {
  char b[21]; int i = 20; b[i] = 0;
  if (!v) { putc_('0'); return; }
  while (v) { b[--i] = '0' + (v % 10); v /= 10; }
  puts_(b + i);
}
static void puthex32(u32 v) {
  char b[9]; int i;
  for (i = 7; i >= 0; i--) { int d = v & 0xf; b[i] = d < 10 ? '0' + d : 'a' + d - 10; v >>= 4; }
  b[8] = 0; puts_(b);
}
static u32 r32(u64 off) { return *(volatile u32 *)(NET_BASE + off); }

void memprobe_main(void) {
  static const u32 exp_speed[4] = {1000, 2500, 5000, 10000};
  int p, errs = 0;

  puts_("NET4P_SMOKE_BEGIN\n");
  u32 nmagic = r32(0xf000);
  u32 ngeom  = r32(0xf004);
  u32 nports = (ngeom >> 8) & 0xff;
  u32 dwidth = (ngeom >> 16) & 0xff;
  puts_("NATIVE magic="); puthex32(nmagic);
  puts_(" ports="); putdec(nports);
  puts_(" width="); putdec(dwidth); puts_("\n");
  if (nmagic != 0x47364e54U || nports != 4 || dwidth != 64) errs++;

  for (p = 0; p < 4; p++) {
    u64 base = 0x8000UL + (u64)p * 0x200UL;
    u32 magic = r32(base + 0x000);
    u32 ver   = r32(base + 0x004);
    u32 devid = r32(base + 0x008);
    u32 maclo = r32(base + 0x100);
    u32 machi = r32(base + 0x104);
    u32 spd   = r32(base + 0x10c);
    u32 dpx   = r32(base + 0x110);
    u32 nspd  = r32(0xf100UL + (u64)p * 0x20UL + 0x1cUL);
    puts_("PORT"); putdec(p);
    puts_(" magic="); puthex32(magic);
    puts_(" ver="); putdec(ver);
    puts_(" dev="); putdec(devid);
    puts_(" mac="); puthex32(maclo); putc_(':'); puthex32(machi & 0xffff);
    puts_(" speed="); putdec(spd);
    puts_(" nspeed="); putdec(nspd);
    puts_(" duplex="); putdec(dpx & 0xff); puts_("\n");
    if (magic != 0x74726976U || ver != 2 || devid != 1 ||
        spd != exp_speed[p] || nspd != exp_speed[p] || (dpx & 0xff) != 1 ||
        ((machi >> 8) & 0xff) != (u32)(1 + p)) {
      errs++;
    }
  }

  puts_(errs == 0 ? "NET4P_SMOKE_PASS\n" : "NET4P_SMOKE_FAIL\n");
  *(volatile u64 *)0x80001000UL = (errs == 0) ? 1UL : 3UL;
  for (;;) asm volatile("wfi");
}
