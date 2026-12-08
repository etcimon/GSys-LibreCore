// Baremetal PCIe witness for the g6lc hyp8 testbench: runs as an OpenSBI
// fw_payload at 0x80200000 in S-mode bare memory. Validates the PCIe root
// complex in-system: ECAM decode of the root port config header, config
// write/read round-trip, nonexistent-device completion timeout behavior
// (must not hang the host bus), and the MSI doorbell window. Prints PCIWIT_*
// markers directly on the 8250 UART. No OS, no libc.
// SPDX-License-Identifier: MIT

typedef unsigned long u64;
typedef unsigned int u32;
typedef unsigned char u8;

#define UART_BASE 0x10000000UL
#define PCIE_ECAM 0x61000000UL
#define PCIE_MSI  0x70FFF000UL
#define PCIE_APER 0x61100000UL

static volatile u32 *const uart = (volatile u32 *)UART_BASE;

static void putc1(char c) {
  while (!(uart[5] & 0x20)) { }  // LSR THRE (mmio32 stride: reg*4)
  uart[0] = (u32)c;
}
static void puts1(const char *s) { while (*s) putc1(*s++); }
static void puthex(u64 v) {
  for (int i = 60; i >= 0; i -= 4) putc1("0123456789abcdef"[(v >> i) & 0xf]);
}
static void report(const char *tag, u64 v) {
  puts1(tag); puts1(" 0x"); puthex(v); puts1("\n");
}

void bm_main(void);

// in-image stack: copied by opensbi along with the payload, so provably
// s-mode accessible (the opensbi handoff sp is pmp-restricted m-mode scratch
// in this witness environment - proven by rvfi-trace diagnosis).
static unsigned char bm_stack[4096] __attribute__((aligned(16), used));

__attribute__((naked, section(".text.entry")))
void _start(void) {
  __asm__ volatile("la sp, bm_stack\nli t0, 4096\nadd sp, sp, t0\nj bm_main");
}

// ecam address of a config dword: bus/dev/fn fold per the leaf translation
static volatile u32 *ecam(u32 bus, u32 dev, u32 fn, u32 dword) {
  return (volatile u32 *)(PCIE_ECAM + (bus << 20) + (dev << 15) + (fn << 12) + dword * 4);
}

__attribute__((used))
void bm_main(void) {
  puts1("PCIWIT_BM_BEGIN\n");

  // root port config header at bus0/dev0/fn0: vendor/device leaf constant
  u32 id = *ecam(0, 0, 0, 0);
  report("PCIWIT_RP_ID", id);
  if (id == 0x60161E57) puts1("PCIWIT_RP_ID_OK\n");
  else if (id == 0 || id == 0xFFFFFFFF) puts1("PCIWIT_RP_ID_ABSENT\n");

  // class code dword (dword 2): root port class expected nonzero
  report("PCIWIT_RP_CLASS", *ecam(0, 0, 0, 2));

  // writable config store round-trip at dword4: write pattern, read back
  *ecam(0, 0, 0, 4) = 0xAAAA0000;
  u32 rt1 = *ecam(0, 0, 0, 4);
  report("PCIWIT_CFG_RT1", rt1);
  if (rt1 == 0xAAAA0000) puts1("PCIWIT_CFG_ROUNDTRIP_OK\n");

  // nonexistent device scan: bus0/dev1/fn0 must complete (not hang the host
  // bus); the completion-timeout path decides the value. scan a few slots.
  u32 scan_bad = 0, scan_ff = 0, scan_zero = 0, scan_other = 0;
  for (u32 d = 1; d < 8; d++) {
    u32 v = *ecam(0, d, 0, 0);
    if (v == 0xFFFFFFFF) scan_ff++;
    else if (v == 0) scan_zero++;
    else scan_other++;
    if (d == 1) report("PCIWIT_SCAN_DEV1", v);
  }
  report("PCIWIT_SCAN_FF", scan_ff);
  report("PCIWIT_SCAN_ZERO", scan_zero);
  report("PCIWIT_SCAN_OTHER", scan_other);
  puts1("PCIWIT_SCAN_SURVIVED\n");  // reaching here proves no host-bus hang

  // bus1 scan (different bus number path through the ecam folding)
  report("PCIWIT_SCAN_B1D0", *ecam(1, 0, 0, 0));
  puts1("PCIWIT_SCAN2_SURVIVED\n");

  // MSI doorbell window: write a vector then read back the window state.
  // vector 3 is the bench-validated reference point.
  volatile u32 *msi = (volatile u32 *)PCIE_MSI;
  *msi = 3;
  u32 mv = *msi;
  report("PCIWIT_MSI_READBACK", mv);
  if (mv & 0x8) puts1("PCIWIT_MSI_VEC3_OK\n");

  // PLIC delivery: msi vector 3 fans into irq_sources[23] = PLIC source 24.
  // bit 24 of the pending array must read set after the doorbell write -
  // proof the message-signaled irq reaches the interrupt controller.
  u32 plicpend = *(volatile u32 *)0x0C001000UL;
  report("PCIWIT_PLIC_PEND", plicpend);
  if (plicpend & (1u << 24)) puts1("PCIWIT_PLIC_MSI3_OK\n");
  else puts1("PCIWIT_PLIC_MSI3_MISSING\n");

  puts1("PCIWIT_BM_DONE\n");
  for (;;) { }
}
