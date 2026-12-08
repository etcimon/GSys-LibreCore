// Baremetal xHCI witness for the g6lc hyp8 testbench: runs as an OpenSBI
// fw_payload at 0x80200000 in S-mode bare memory. Validates the xhci register
// contract and full ring-DMA operation (ERST fetch + command walk + event
// post + honest TRB pointers) through the real testharness xbar, printing
// USBWIT_* markers directly on the 8250 UART. No OS, no libc.
// SPDX-License-Identifier: MIT

typedef unsigned long u64;
typedef unsigned int u32;
typedef unsigned short u16;
typedef unsigned char u8;

#define UART_BASE 0x10000000UL
#define XHCI_BASE 0x60000000UL
#define SCRATCH   0x81000000UL

static volatile u32 *const uart = (volatile u32 *)UART_BASE;
static volatile u32 *const cap  = (volatile u32 *)(XHCI_BASE + 0x0);
static volatile u32 *const op   = (volatile u32 *)(XHCI_BASE + 0x20);
static volatile u32 *const rt   = (volatile u32 *)(XHCI_BASE + 0x1000);
static volatile u32 *const db   = (volatile u32 *)(XHCI_BASE + 0x2000);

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
// s-mode accessible - unlike the handoff sp (m-mode scratch, pmp-restricted:
// the original payload faulted permanently on its first frame store).
static unsigned char bm_stack[4096] __attribute__((aligned(16), used));

// naked entry: establish our own stack before any c code runs - never rely
// on the handoff sp (if it is invalid the first frame store faults before
// any output can appear). stack at 0x81F00000: high ram, clear of opensbi,
// the payload, and the ring scratch area.
__attribute__((naked, section(".text.entry")))
void _start(void) {
  __asm__ volatile("la sp, bm_stack\nli t0, 4096\nadd sp, sp, t0\nj bm_main");
}

__attribute__((used))
void bm_main(void) {
  puts1("USBWIT_BM_BEGIN\n");

  u32 caplen_ver = cap[0];
  report("USBWIT_CAPLENVER", caplen_ver);
  report("USBWIT_HCSPARAMS1", cap[1]);
  report("USBWIT_HCCPARAMS1", cap[4]);
  report("USBWIT_DBOFF", cap[5]);
  report("USBWIT_RTSOFF", cap[6]);

  // controller reset (HCRST) must self-clear
  op[0] = 0x2;
  int polls = 0;
  while (op[0] & 0x2) {
    polls++;
    if (polls > 100000) break;
  }
  report("USBWIT_HCRST_POLLS", (u64)polls);
  if (polls > 100000) puts1("USBWIT_FAIL hcrst stuck\n");

  report("USBWIT_PAGESIZE", op[0x8/4]);

  // extended capability chain, walked exactly like xhci_setup_port_arrays:
  // xECP in HCCPARAMS1 bits[31:16] (dword units from capbase), cap id 2,
  // next pointer in bits[15:8] of dword0. missing chain = probe -ENODEV.
  u32 hcc1 = cap[0x10/4];
  report("USBWIT_HCCPARAMS1_XECP", hcc1);
  volatile u32 *xecp = (volatile u32 *)(XHCI_BASE + ((hcc1 >> 16) << 2));
  report("USBWIT_EXTCAP_DW0", xecp[0]);
  report("USBWIT_EXTCAP_DW2", xecp[2]);
  if ((hcc1 >> 16) == 0xC00 && (xecp[0] & 0xff) == 2 && (xecp[2] & 0xff) == 1 && ((xecp[0] >> 24) & 0xff) == 2)
    puts1("USBWIT_EXTCAP_OK\n");
  else
    puts1("USBWIT_EXTCAP_MISSING\n");

  // ---- ring-DMA validation at fixed physical scratch ----
  volatile u32 *cring = (volatile u32 *)(SCRATCH);
  volatile u32 *erst  = (volatile u32 *)(SCRATCH + 0x1000);
  volatile u32 *ering = (volatile u32 *)(SCRATCH + 0x2000);
  volatile u8 *clr = (volatile u8 *)SCRATCH;
  // zero only the producer regions; the event ring must stay untouched by the
  // cpu so the first read of it cannot hit a cacheline pre-poisoned with zeros
  // (testbench dram boots zeroed, so no clearing is needed at all there).
  for (int i = 0; i < 0x2000; i++) clr[i] = 0;

  erst[0] = (u32)(SCRATCH + 0x2000); erst[1] = 0;  // entry0: event ring base
  erst[2] = 16; erst[3] = 0;                        // size 16
  cring[0] = 0x11112222; cring[1] = 0; cring[2] = 0; // payload cookie dword0
  cring[3] = (23 << 10) | 1;                         // no-op cmd, cycle 1

  rt[0x28/4] = 1;                       // ERSTSZ
  rt[0x30/4] = (u32)(SCRATCH + 0x1000); // ERSTBA lo -> triggers table fetch
  rt[0x34/4] = 0;                       // ERSTBA hi
  op[0x18/4] = ((u32)SCRATCH) | 1;      // CRCR lo + RCS
  op[0x1c/4] = 0;                       // CRCR hi
  op[0] = 0x5;                          // RUN+INTE
  rt[0x20/4] = 0x2;                     // IMAN.IE
  db[0] = 0;                            // ring the command-ring doorbell

  // long delay without touching the event ring, so the dma write lands before
  // the first cpu read of those lines: a single late read then returns dram
  // truth regardless of cache coherence, separating write-path failures from
  // read-side staleness.
  // register-only delay: memory-hitting loop counters are pathologically slow
  // in this memory system (~17+ cycles/iter); this runs entirely in registers.
  u64 dcnt = 300000;
  __asm__ volatile("1: addi %0, %0, -1\n  bnez %0, 1b" : "+r"(dcnt));

  report("USBWIT_LATE_EVT3", ering[3]);
  report("USBWIT_LATE_EVT0", ering[0]);
  report("USBWIT_LATE_EVT1", ering[1]);

  int epoll = 0;
  u32 ev3 = 0;
  while (epoll < 50000) {
    ev3 = ering[3];
    if ((ev3 & 1) == 1) break;
    epoll++;
  }
  report("USBWIT_RING_POLLS", (u64)epoll);
  report("USBWIT_RING_EVT3", ev3);
  report("USBWIT_RING_EVT01", ering[0]);   // cmd TRB phys ptr lo (honesty)
  report("USBWIT_RING_EVT23", ering[1]);   // cmd TRB phys ptr hi dword... layout check
  if ((ev3 & 1) == 1 && ((ev3 >> 10) & 0x3f) == 33)
    puts1("USBWIT_RING_DMA_OK\n");
  else
    puts1("USBWIT_RING_DMA_FAIL\n");

  // honest pointer check: event parameter should be SCRATCH (cmd trb0 phys)
  if (ering[0] == (u32)SCRATCH && ering[1] == 0)
    puts1("USBWIT_EVTTRB_HONEST\n");
  else
    puts1("USBWIT_EVTTRB_WRONG\n");

  // interrupt pending must be visible: USBSTS.EINT bit3, IMAN.IP bit0
  report("USBWIT_USBSTS", op[0x4/4]);
  report("USBWIT_IMAN", rt[0x20/4]);
  if (op[0x4/4] & 0x8) puts1("USBWIT_EINT_SET\n");
  if (rt[0x20/4] & 0x1) puts1("USBWIT_IMAN_IP_SET\n");

  // PLIC delivery: the xhci interrupt line fans into irq_sources[16] =
  // PLIC source 17 (dtb contract: usb@60000000 interrupts = <17>). The
  // pending array at plic+0x1000 reflects unclaimed level sources, so bit
  // 17 must read set while IMAN.IP is asserted - proof the irq wire reaches
  // the cpu's interrupt controller, not just the register file.
  u32 plicpend = *(volatile u32 *)0x0C001000UL;
  report("USBWIT_PLIC_PEND", plicpend);
  if (plicpend & (1u << 17)) puts1("USBWIT_PLIC_IRQ17_OK\n");
  else puts1("USBWIT_PLIC_IRQ17_MISSING\n");

  // RW1C the pending bit, verify IMAN clear semantics hold (v4 fix)
  rt[0x20/4] = 0x1;
  u32 iman2 = rt[0x20/4] & 0x1;
  report("USBWIT_IMAN_AFTER_W1C", rt[0x20/4]);
  if (iman2 == 0) puts1("USBWIT_IMAN_CLEAR_OK\n");
  else puts1("USBWIT_IMAN_CLEAR_FAIL\n");

  op[0] = 0x4;  // halt
  puts1("USBWIT_BM_DONE\n");
  for (;;) { }
}
