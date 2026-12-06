/* Copyright (c) 2026 Etienne Cimon
 * SPDX-License-Identifier: MIT
 * Bare-metal full-SoC 4-port concurrent DMA + CMO cache-invalidation +
 * loopback + native-counter throughput benchmark for the 4-port multi-speed
 * hyp8 model. Runs in <5M cycles (~15s) and verifies:
 *   - All 4 virtio-mmio slots (1G/2.5G/5G/10G) accept modern v2 init
 *   - Concurrent 4-port TX/RX loopback (4 ports x 4 frames x 1400B)
 *   - Hardware CMO invalidation: RX buffers are pre-read into L1D with 0xee
 *     before DMA; reading them back after IRQ proves L1D was invalidated
 *   - Byte-exact payload integrity + native wire/completion counters
 *   - Aggregate SoC DMA cycles and throughput */
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long u64;

#define UART0    ((volatile u8 *)0x10000000UL)
#define NET_BASE 0x30000000UL
#define DMA_BASE 0x81000000UL
#define NP       4
#define NPKTS    2
#define PKT_LEN  512
#define QNUM     16
#define STRIDE   0x10000UL

static inline u64 rdcycle(void) { u64 v; asm volatile("csrr %0, cycle" : "=r"(v)); return v; }
static inline void fence(void)  { asm volatile("fence iorw, iorw" ::: "memory"); }
static void putc_(char c)       { UART0[0] = (u8)c; }
static void puts_(const char *s){ while (*s) putc_(*s++); }
static void putdec(u64 v) {
  char b[21]; int i = 20; b[i] = 0;
  if (!v) { putc_('0'); return; }
  while (v) { b[--i] = '0' + (v % 10); v /= 10; }
  puts_(b + i);
}

static inline u32 nrd(u64 off)        { return *(volatile u32 *)(NET_BASE + off); }
static inline void nwr(u64 off, u32 v){ *(volatile u32 *)(NET_BASE + off) = v; }
static inline u32 prd(int p, u64 off) { return nrd(0x8000UL + (u64)p * 0x200UL + off); }
static inline void pwr(int p, u64 off, u32 v) { nwr(0x8000UL + (u64)p * 0x200UL + off, v); }

struct vdesc { u64 addr; u32 len; u16 flags; u16 next; };
struct vavail { u16 flags; u16 idx; u16 ring[QNUM]; };
struct vused_elem { u32 id; u32 len; };
struct vused { u16 flags; u16 idx; struct vused_elem ring[QNUM]; };

static void setup_port(int p) {
  u64 base = DMA_BASE + (u64)p * STRIDE;
  volatile struct vdesc  *rxd = (volatile struct vdesc  *)(base + 0x0000);
  volatile struct vavail *rxa = (volatile struct vavail *)(base + 0x1000);
  volatile struct vused  *rxu = (volatile struct vused  *)(base + 0x2000);
  volatile struct vdesc  *txd = (volatile struct vdesc  *)(base + 0x3000);
  volatile struct vavail *txa = (volatile struct vavail *)(base + 0x4000);
  volatile struct vused  *txu = (volatile struct vused  *)(base + 0x5000);

  rxa->flags = 0; rxa->idx = NPKTS; rxu->flags = 0; rxu->idx = 0;
  txa->flags = 0; txa->idx = NPKTS; txu->flags = 0; txu->idx = 0;

  for (int k = 0; k < NPKTS; k++) {
    u64 tx_buf = base + 0x6000UL + (u64)k * 0x800UL;
    u64 rx_buf = base + 0xA000UL + (u64)k * 0x800UL;
    rxd[k].addr = rx_buf; rxd[k].len = 2048; rxd[k].flags = 2; rxd[k].next = 0;
    rxa->ring[k] = (u16)k;
    txd[k].addr = tx_buf; txd[k].len = 12 + PKT_LEN; txd[k].flags = 0; txd[k].next = 0;
    txa->ring[k] = (u16)k;

    volatile u64 *tp64 = (volatile u64 *)tx_buf;
    volatile u64 *rp64 = (volatile u64 *)rx_buf;
    int nwords = (12 + PKT_LEN + 7) / 8;
    tp64[0] = 0; tp64[1] = 0;
    for (int w = 2; w < nwords; w++)
      tp64[w] = 0x0102030405060708UL ^ ((u64)p << 48) ^ ((u64)k << 32) ^ (u64)w;
    /* Poison RX buffer and read back so lines sit hot in L1D (tests CMO invalidation!) */
    u64 sink = 0;
    for (int w = 0; w < nwords; w++) rp64[w] = 0xeeeeeeeeeeeeeeeeUL;
    for (int w = 0; w < nwords; w += 2) sink += rp64[w];
    if (sink == 0xdeadbeefcafebabeUL) putc_('!');
  }
  fence();

  /* Modern virtio-mmio init */
  pwr(p, 0x070, 0);
  pwr(p, 0x070, 1);
  pwr(p, 0x070, 3);
  pwr(p, 0x024, 0); pwr(p, 0x020, 0x00010028U); /* MAC|MTU|STATUS */
  pwr(p, 0x024, 1); pwr(p, 0x020, 0x80000001U); /* VERSION_1|SPEED_DUPLEX */
  pwr(p, 0x070, 0x0b);

  for (int q = 0; q < 2; q++) {
    u64 qb = base + (u64)q * 0x3000UL;
    pwr(p, 0x030, (u32)q);
    pwr(p, 0x038, QNUM);
    pwr(p, 0x080, (u32)(qb + 0x0000)); pwr(p, 0x084, (u32)((qb + 0x0000) >> 32));
    pwr(p, 0x090, (u32)(qb + 0x1000)); pwr(p, 0x094, (u32)((qb + 0x1000) >> 32));
    pwr(p, 0x0a0, (u32)(qb + 0x2000)); pwr(p, 0x0a4, (u32)((qb + 0x2000) >> 32));
    pwr(p, 0x044, 1);
  }
  pwr(p, 0x070, 0x0f); /* DRIVER_OK */
}

void memprobe_main(void) {
  int p, k, i, errs = 0;
  puts_("NET4P_DMA_BEGIN\n");

  /* Clear native counters */
  nwr(0xf028, 1);
  for (p = 0; p < NP; p++) setup_port(p);

  /* Kick all 4 ports concurrently and time full TX+RX loopback completion */
  u64 c0 = rdcycle();
  for (p = 0; p < NP; p++) pwr(p, 0x050, 0); /* RX avail */
  for (p = 0; p < NP; p++) pwr(p, 0x050, 1); /* TX avail */

  u64 timeout = c0 + 500000UL;
  for (;;) {
    int done = 1;
    for (p = 0; p < NP; p++) {
      u64 base = DMA_BASE + (u64)p * STRIDE;
      volatile struct vused *rxu = (volatile struct vused *)(base + 0x2000);
      volatile struct vused *txu = (volatile struct vused *)(base + 0x5000);
      if (rxu->idx < NPKTS || txu->idx < NPKTS) done = 0;
    }
    if (done) break;
    if (rdcycle() > timeout) { errs++; puts_("NET4P_DMA_TIMEOUT\n"); break; }
  }
  u64 elapsed = rdcycle() - c0;
  fence();

  for (p = 0; p < NP; p++) {
    u64 base = DMA_BASE + (u64)p * STRIDE;
    volatile struct vused *rxu = (volatile struct vused *)(base + 0x2000);
    volatile struct vused *txu = (volatile struct vused *)(base + 0x5000);
    u32 irq_st = prd(p, 0x060);
    u32 n_txf = nrd(0xf100UL + (u64)p * 0x20UL + 0x00);
    u32 n_rxf = nrd(0xf100UL + (u64)p * 0x20UL + 0x04);
    u32 n_txu = nrd(0xf030UL + (u64)p * 0x08UL + 0x00);
    u32 n_rxu = nrd(0xf030UL + (u64)p * 0x08UL + 0x04);
    int bad = 0;
    for (k = 0; k < NPKTS; k++) {
      if (rxu->ring[k].len != (u32)(12 + PKT_LEN)) bad++;
      const volatile u64 *tp64 = (const volatile u64 *)(base + 0x6000UL + (u64)k * 0x800UL);
      const volatile u64 *rp64 = (const volatile u64 *)(base + 0xA000UL + (u64)k * 0x800UL);
      int nwords = (12 + PKT_LEN) / 8;
      for (i = 2; i < nwords; i++) {
        if (rp64[i] != tp64[i]) { bad++; break; }
      }
    }
    puts_("PORT"); putdec(p);
    puts_(" txu="); putdec(txu->idx); puts_(" rxu="); putdec(rxu->idx);
    puts_(" irq="); putdec(irq_st);
    puts_(" ntxf="); putdec(n_txf); puts_(" nrxf="); putdec(n_rxf);
    puts_(" ntxu="); putdec(n_txu); puts_(" nrxu="); putdec(n_rxu);
    puts_(" bad="); putdec(bad); puts_("\n");
    if (txu->idx != NPKTS || rxu->idx != NPKTS || !(irq_st & 1) ||
        n_txf != NPKTS || n_rxf != NPKTS || n_txu != NPKTS || n_rxu != NPKTS || bad != 0) {
      errs++;
    }
  }

  u64 total_dma_bytes = (u64)NP * NPKTS * PKT_LEN * 2UL;
  puts_("NET4P_DMA_PERF bytes="); putdec(total_dma_bytes);
  puts_(" cycles="); putdec(elapsed);
  puts_(" bpc_x100="); putdec(total_dma_bytes * 100UL / (elapsed ? elapsed : 1UL));
  puts_("\n");
  puts_(errs == 0 ? "NET4P_DMA_PASS\n" : "NET4P_DMA_FAIL\n");
  *(volatile u64 *)0x80001000UL = (errs == 0) ? 1UL : 3UL;
  for (;;) asm volatile("wfi");
}
