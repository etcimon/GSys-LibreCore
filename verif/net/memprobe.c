/* Copyright (c) 2026 Etienne Cimon
 * SPDX-License-Identifier: MIT
 * Bare-metal memory-system probe for the hyp8 testbench. Runs in M-mode as
 * the preloaded payload at 0x80000000 (no OpenSBI, no Linux). Measures:
 *   - sequential store bandwidth over an 8 MiB region
 *   - sequential load bandwidth over the same region
 *   - memcpy-style copy bandwidth
 *   - dependent-load (pointer chase) latency in L1-sized vs DRAM-sized regions
 * Results print as MEMPROBE lines over the MMIO UART at 0x10000000, which the
 * testbench snoops at the APB THR write. Cycles come from the cycle CSR. */

typedef unsigned long u64;
typedef unsigned int u32;

#define UART0 ((volatile unsigned char *)0x10000000)
#define MEM_BASE ((volatile u64 *)0x81000000UL)
#define REGION_BYTES (8UL << 20)
#define REGION_WORDS (REGION_BYTES / 8)

static inline u64 rdcycle(void)
{
    u64 v;
    asm volatile("csrr %0, cycle" : "=r"(v));
    return v;
}

static inline u64 rdtime(void)
{
    u64 v;
    asm volatile("csrr %0, time" : "=r"(v));
    return v;
}

static void putc_(char c)
{
    UART0[0] = (unsigned char)c;
}

static void puts_(const char *s)
{
    while (*s)
        putc_(*s++);
}

static void puthex(u64 v)
{
    char buf[17];
    int i;
    for (i = 15; i >= 0; i--) {
        int d = v & 0xf;
        buf[i] = d < 10 ? '0' + d : 'a' + d - 10;
        v >>= 4;
    }
    buf[16] = 0;
    puts_(buf);
}

static void putdec(u64 v)
{
    char buf[21];
    int i = 20;
    buf[i] = 0;
    if (!v) {
        putc_('0');
        return;
    }
    while (v) {
        buf[--i] = '0' + (v % 10);
        v /= 10;
    }
    puts_(buf + i);
}

static void report(const char *name, u64 cycles, u64 bytes)
{
    /* millibytes-per-cycle scaled: bytes*1000/cycles */
    puts_("MEMPROBE ");
    puts_(name);
    puts_(" cycles=");
    putdec(cycles);
    puts_(" bytes=");
    putdec(bytes);
    puts_(" bpc_x1000=");
    putdec(bytes * 1000 / (cycles ? cycles : 1));
    puts_("\n");
}

static void report_lat(const char *name, u64 cycles, u64 hops)
{
    puts_("MEMPROBE ");
    puts_(name);
    puts_(" cycles=");
    putdec(cycles);
    puts_(" hops=");
    putdec(hops);
    puts_(" cyc_per_hop_x100=");
    putdec(cycles * 100 / (hops ? hops : 1));
    puts_("\n");
}

void memprobe_main(void)
{
    u64 t0, t1;
    u64 i;
    volatile u64 *mem = MEM_BASE;
    u64 words = REGION_WORDS;

    puts_("MEMPROBE begin\n");

    /* warmup + fill (also the store-bandwidth measurement) */
    t0 = rdcycle();
    for (i = 0; i < words; i++)
        mem[i] = i * 0x9e3779b97f4a7c15UL;
    t1 = rdcycle();
    report("store_seq_8mib", t1 - t0, REGION_BYTES);

    /* load bandwidth */
    {
        u64 sum = 0;
        t0 = rdcycle();
        for (i = 0; i < words; i++)
            sum += mem[i];
        t1 = rdcycle();
        report("load_seq_8mib", t1 - t0, REGION_BYTES);
        if (sum == 42)
            puts_("MEMPROBE impossible\n");
    }

    /* copy bandwidth: first half -> second half of a disjoint window */
    {
        volatile u64 *dst = mem + (16UL << 20) / 8;
        u64 cpw = (4UL << 20) / 8;
        t0 = rdcycle();
        for (i = 0; i < cpw; i++)
            dst[i] = mem[i];
        t1 = rdcycle();
        report("copy_4mib", t1 - t0, (4UL << 20) * 2);
    }

    /* dependent-load latency, stride 64 (cache line), region small (32KiB,
     * fits L1) vs large (16MiB, exceeds L2): measure cycles per hop. */
    {
        u64 idx, hops;
        u64 small_lines = (32UL << 10) / 64;
        u64 large_lines = (16UL << 20) / 64;

        for (i = 0; i < small_lines; i++)
            mem[i * 8] = ((i + 1) % small_lines) * 8;
        /* prime the cache */
        idx = 0;
        for (hops = 0; hops < small_lines * 2; hops++)
            idx = mem[idx];
        t0 = rdcycle();
        idx = 0;
        for (hops = 0; hops < 20000; hops++)
            idx = mem[idx];
        t1 = rdcycle();
        report_lat("chase_l1_32kib", t1 - t0, 20000);
        if (idx == 42)
            puts_("MEMPROBE impossible\n");

        for (i = 0; i < large_lines; i++)
            mem[i * 8] = ((i + 1) % large_lines) * 8;
        t0 = rdcycle();
        idx = 0;
        for (hops = 0; hops < 20000; hops++)
            idx = mem[idx];
        t1 = rdcycle();
        report_lat("chase_dram_16mib", t1 - t0, 20000);
        if (idx == 42)
            puts_("MEMPROBE impossible\n");
    }

    /* timebase cross-check: wall cycles vs time CSR ticks over a fixed spin */
    {
        u64 c0 = rdcycle();
        u64 tt0 = rdtime();
        u64 tt1;
        do {
            tt1 = rdtime();
        } while (tt1 - tt0 < 125000); /* 10ms at 12.5MHz */
        report("timebase_10ms", rdcycle() - c0, (tt1 - tt0) * 4);
    }

    puts_("MEMPROBE done\n");

    /* signal completion through tohost so the harness can stop */
    {
        volatile u64 *tohost = (volatile u64 *)0x80001000UL;
        *tohost = 1;
    }
    for (;;)
        asm volatile("wfi");
}
