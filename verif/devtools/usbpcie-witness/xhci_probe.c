// SPDX-License-Identifier: MIT
// Freestanding xHCI witness probe for the hyp8 witness boot - raw Linux
// syscalls only, no libc. Validates the xhci register contract through
// /dev/mem exactly as xhci_hcd would see it, emitting USBWIT_* markers
// on the console. Static riscv64; runs in the OpenWrt initramfs.
//
// build: riscv-none-elf-gcc -O2 -static -nostdlib -o xhci_probe xhci_probe.c

typedef unsigned long u64;
typedef unsigned int u32;
typedef int i32;

#define SYS_openat  56
#define SYS_close   57
#define SYS_read    63
#define SYS_write   64
#define SYS_mmap    222
#define SYS_exit    93

static inline long sc3(long n, long a, long b, long c) {
  register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a7) : "memory");
  return a0;
}
static inline long sc6(long n, long a, long b, long c, long d, long e, long f) {
  register long a0 asm("a0")=a, a1 asm("a1")=b, a2 asm("a2")=c, a3 asm("a3")=d,
                a4 asm("a4")=e, a5 asm("a5")=f, a7 asm("a7")=n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1),"r"(a2),"r"(a3),"r"(a4),"r"(a5),"r"(a7) : "memory");
  return a0;
}

static void puts1(const char *s) {
  long n = 0; while (s[n]) n++;
  sc3(SYS_write, 1, (long)s, n);
}
static void puthex(u64 v) {
  char buf[19]; buf[0]='0'; buf[1]='x';
  for (int i = 0; i < 16; i++) {
    int d = (v >> ((15-i)*4)) & 0xf;
    buf[2+i] = d < 10 ? '0'+d : 'a'+d-10;
  }
  buf[18] = 0;
  puts1(buf);
}
static void report(const char *name, u64 val) {
  puts1(name); puts1(" "); puthex(val); puts1("\n");
}

#define XHCI_BASE 0x60000000UL
#define MAPLEN    0x4000

void _start(void) {
  puts1("USBWIT_BEGIN\n");
  long fd = sc3(SYS_openat, -100, (long)"/dev/mem", 2 /*O_RDWR*/);
  if (fd < 0) { puts1("USBWIT_FAIL open /dev/mem\n"); sc3(SYS_exit, 1, 0, 0); }
  // mmap(NULL, len, PROT_READ|PROT_WRITE=3, MAP_SHARED=1, fd, XHCI_BASE)
  long mem = sc6(SYS_mmap, 0, MAPLEN, 3, 1, fd, XHCI_BASE);
  if (mem < 0 && mem > -4096) {
    puts1("USBWIT_FAIL mmap\n");
    sc3(SYS_exit, 2, 0, 0);
  }
  volatile u32 *r = (volatile u32 *)mem;

  volatile u32 *cap = r;
  volatile u32 *op  = r + (cap[0] & 0xff) / 4;         // CAPLENGTH
  volatile u32 *rt  = r + 0x1000/4;
  volatile u32 *db  = r + 0x2000/4;

  report("USBWIT_CAP", cap[0]);           // expect xx0100xx with caplength 0x20
  report("USBWIT_HCSPARAMS1", cap[1]);    // ports/slots/intrs geometry
  report("USBWIT_HCCPARAMS1", cap[4]);    // bit0 AC64
  report("USBWIT_DBOFF", cap[5]);
  report("USBWIT_RTSOFF", cap[6]);
  report("USBWIT_PAGESIZE", op[2]);       // MUST be nonzero bit0
  report("USBWIT_USBSTS_PRE", op[1]);     // expect bit0 HCH=1

  // HCRST self-clear poll
  op[0] = 0x2;
  int polls = 0;
  while ((op[0] & 0x2) && polls < 100000) polls++;
  report("USBWIT_HCRST_POLLS", (u64)polls);  // small nonzero = self-cleared
  report("USBWIT_USBCMD_POSTRST", op[0]);

  // IMAN spec positions: write bit1 IE, read back bit1 set
  rt[0x20/4] = 0x2;
  report("USBWIT_IMAN", rt[0x20/4]);      // expect bit1 set, bit0 clear

  // run/stop: RUN+EIE, HCH must clear; then halt, HCH must set
  op[0] = 0x5;
  for (polls = 0; polls < 1000; polls++) ;
  report("USBWIT_USBSTS_RUN", op[1]);     // bit0 clear
  op[0] = 0x4;
  for (polls = 0; polls < 1000; polls++) ;
  report("USBWIT_USBSTS_HALT", op[1]);    // bit0 set

  // CRCR 64-bit write/readback (lo/hi pair like linux)
  op[0x18/4] = 0x4001;
  op[0x1c/4] = 0x0;
  report("USBWIT_CRCR_LO", op[0x18/4]);
  report("USBWIT_CRCR_HI", op[0x1c/4]);

  // CONFIG maxslots write/readback
  op[0x38/4] = 0x8;
  report("USBWIT_CONFIG", op[0x38/4]);

  // ---- full ring-DMA validation: command ring -> event ring through the
  // xhci DMA master. Physical addresses via /proc/self/pagemap.
  //   page 0: command ring (16 TRBs)   page 1: ERST table   page 2: event ring
  #define SYS_mlock 228
  long region = sc6(SYS_mmap, 0, 0x10000, 3, 0x22 /*MAP_PRIVATE|ANON*/, -1, 0);
  if (region < 0 && region > -4096) {
    puts1("USBWIT_RING_SKIP nomem\n");
  } else {
    volatile unsigned char *mem8 = (volatile unsigned char *)region;
    for (int i = 0; i < 0x10000; i += 0x1000) mem8[i] = 0;
    sc3(SYS_mlock, region, 0x10000, 0);
    long pfd = sc3(SYS_openat, -100, (long)"/proc/self/pagemap", 0);
    if (pfd < 0) {
      puts1("USBWIT_RING_SKIP nopagemap\n");
    } else {
      u64 phys[3] = {0,0,0};
      int okphys = 1;
      for (int pg = 0; pg < 3 && okphys; pg++) {
        u64 vpn = ((u64)region + pg*0x1000) >> 12;
        u64 entry = 0;
        long rr = sc6(62 /*SYS_pread64*/, pfd, (long)&entry, 8, (long)(vpn*8), 0, 0);
        if (rr != 8 || !(entry & (1UL<<63))) okphys = 0;
        else phys[pg] = (entry & ((1UL<<55)-1)) << 12;
      }
      if (!okphys) {
        // fallback: fixed scratch physical pages at 0x8FFE0000 (top of the
        // 256MB witness RAM, almost certainly unallocated in this minimal
        // boot). /dev/mem maps RAM directly when STRICT_DEVMEM is absent.
        puts1("USBWIT_RING_PHYSFAIL_SCRATCH\n");
      }
      if (!okphys) {
        u64 sb = 0x8FFE0000UL;
        long svirt = sc6(SYS_mmap, 0, 0x4000, 3, 1 /*MAP_SHARED*/, fd, (long)sb);
        if (svirt < 0 && svirt > -4096) {
          puts1("USBWIT_RING_SKIP noscratch\n");
        } else {
          // scratch DRAM is NOT zeroed: clear all three pages first
          volatile unsigned char *clr = (volatile unsigned char *)svirt;
          for (int zi = 0; zi < 0x3000; zi++) clr[zi] = 0;
          report("USBWIT_RING_PHYS", sb);
          volatile u32 *cring = (volatile u32 *)svirt;
          volatile u32 *erst  = (volatile u32 *)(svirt + 0x1000);
          volatile u32 *ering = (volatile u32 *)(svirt + 0x2000);
          erst[0] = (u32)(sb + 0x2000); erst[1] = 0;
          erst[2] = 16; erst[3] = 0;
          cring[0] = 0; cring[1] = 0; cring[2] = 0;
          cring[3] = (23 << 10) | 1;
          rt[0x28/4] = 1;
          rt[0x30/4] = (u32)(sb + 0x1000); rt[0x34/4] = 0;
          op[0x18/4] = ((u32)sb) | 1;
          op[0x1c/4] = 0;
          op[0] = 0x5;
          rt[0x20/4] = 0x2;
          db[0] = 0;
          int epoll2 = 0;
          u32 ev3b = 0;
          while (epoll2 < 200000) {
            ev3b = ering[3];
            if ((ev3b & 1) == 1) break;
            epoll2++;
          }
          report("USBWIT_RING_POLLS", (u64)epoll2);
          report("USBWIT_RING_EVT3", ev3b);
          report("USBWIT_RING_EVT01", ering[0]);
          if ((ev3b & 1) == 1 && ((ev3b >> 10) & 0x3f) == 33)
            puts1("USBWIT_RING_DMA_OK\n");
          else
            puts1("USBWIT_RING_DMA_FAIL\n");
          op[0] = 0x4;
        }
      } else {
        report("USBWIT_RING_PHYS", phys[0]);
        volatile u32 *cring = (volatile u32 *)(mem8);
        volatile u32 *erst  = (volatile u32 *)(mem8 + 0x1000);
        volatile u32 *ering = (volatile u32 *)(mem8 + 0x2000);
        erst[0] = (u32)phys[2]; erst[1] = 0;
        erst[2] = 16; erst[3] = 0;
        cring[0] = 0; cring[1] = 0; cring[2] = 0;
        cring[3] = (23 << 10) | 1;
        rt[0x28/4] = 1;
        rt[0x30/4] = (u32)phys[1]; rt[0x34/4] = 0;
        op[0x18/4] = ((u32)phys[0]) | 1;
        op[0x1c/4] = 0;
        op[0] = 0x5;
        rt[0x20/4] = 0x2;
        db[0] = 0;
        int epoll = 0;
        u32 ev3 = 0;
        while (epoll < 200000) {
          ev3 = ering[3];
          if ((ev3 & 1) == 1) break;
          epoll++;
        }
        report("USBWIT_RING_POLLS", (u64)epoll);
        report("USBWIT_RING_EVT3", ev3);
        report("USBWIT_RING_EVT01", ering[0]);
        if ((ev3 & 1) == 1 && ((ev3 >> 10) & 0x3f) == 33)
          puts1("USBWIT_RING_DMA_OK\n");
        else
          puts1("USBWIT_RING_DMA_FAIL\n");
        op[0] = 0x4;
      }
    }
  }
  // doorbell 0 ring (target 0) - no crash expected
  db[0] = 0x0;
  puts1("USBWIT_REGS_DONE\n");
  sc3(SYS_exit, 0, 0, 0);
}
