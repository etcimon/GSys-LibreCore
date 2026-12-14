// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Boot-skipping Storamic checkpoint recovery firmware (standalone M/S-mode).
//
// Validates the end-to-end fixed-RTL Storamic checkpoint contract:
//   1. First run (cold boot): _start sees !(R_STATUS & ST_CP_VALID), runs
//      cold_boot_only() (placed in .text.coldboot so RVFI traces can prove it
//      never executes on resume), emits "G6LC_BOOT_DONE\n", optionally pauses
//      at "G6LC_SNAP_READY\n" for a live Verilator snapshot (-DCKPT_WAIT_UART_SAVE)
//      and waits for "SAVE\n" on console.in, captures full hart/CSR/FP state
//      into g_resume_ctx, commits Storamic R_SAVE, mutates volatile RAM/code/
//      counters to pattern B, and exits 0 (or triggers 0x3078 under -DCKPT_COLD)
//      so +media_export writes media.hex.
//   2. Resumed run on a rebuilt / fixed-RTL model (+media_import +ckpt_preload_max=0):
//      Hardware BootRecovery restores image A into RAM before releasing harts.
//      _start at 0x80000000 sees (R_STATUS & ST_CP_VALID) && magic, skips
//      cold_boot_only() completely, restores CSRs/FPRs/GPRs/stack, and mrets
//      straight into post_boot_continuation(). Without any software cache
//      flush, the continuation verifies image A data + code, stack canary,
//      saved FPR + CSR values, LR/SC reservation invalidation, and optional
//      post-resume UART command execution (-DCKPT_READ_RESUME_CMD), emits
//      "G6LC_SKIP_BOOT_RESUMED gen=1\n", and exits 0.

#include <stdint.h>
#include "g6lc_ckpt_resume.h"

#define CTRL          0x50000000UL
#define R_SAVE        0x00UL
#define R_RESTORE     0x04UL
#define R_CONSUME     0x08UL
#define R_STATUS      0x10UL
#define R_RES_COOKIE  0x14UL
#define R_RES_CODE    0x18UL
#define R_GEN_LO      0x20UL
#define R_GEN_HI      0x24UL

#define ST_CMD_READY  0x01U
#define ST_RESULT     0x02U
#define ST_BUSY       0x04U
#define ST_LOCKED     0x08U
#define ST_INIT       0x10U
#define ST_META_OK    0x20U
#define ST_PROT_OK    0x40U
#define ST_CP_VALID   0x80U
#define CP_OK         0U

#define UART_BASE     0x10000000UL
#define UART_RBR_THR  0x00UL
#define UART_IER      0x04UL
#define UART_LCR      0x0cUL
#define UART_LSR      0x14UL
#define UART_LSR_DR   0x01U

#define NDATA         64
#define PROBE_WORD(imm) (0x00000513U | ((uint32_t)(imm) << 20))
#define CODE_A        0x11U
#define CODE_B        0x22U

enum {
  FAIL_BOOT_STATUS       = 2,
  FAIL_SAVE_TIMEOUT      = 4,
  FAIL_SAVE_COOKIE       = 5,
  FAIL_SAVE_CODE         = 6,
  FAIL_SAVE_GEN          = 7,
  FAIL_MUTATE_DATA       = 10,
  FAIL_MUTATE_CODE       = 11,
  FAIL_DATA_RESTORED     = 16,
  FAIL_CODE_RESTORED     = 17,
  FAIL_SC_SUCCEEDED      = 18,
  FAIL_GEN_AFTER         = 19,
  FAIL_BOOT_NOT_SKIPPED  = 30,
  FAIL_CLOBBER_SURVIVED  = 31,
  FAIL_STACK_CANARY      = 32,
  FAIL_CSR_RESTORED      = 33,
  FAIL_FPR_RESTORED      = 34,
  FAIL_UART_SAVE_CMD     = 35,
  FAIL_UART_RESUME_CMD   = 36,
};

volatile uint64_t tohost __attribute__((section(".tohost"), aligned(64))) = 0;
volatile uint64_t fromhost __attribute__((section(".tohost"), aligned(64))) = 0;

uint8_t boot_stack[4096] __attribute__((used, section(".data"), aligned(64))) = {1};
uint8_t app_stack[8192] __attribute__((used, section(".data"), aligned(64))) = {1};

// Placed in .data (never zeroed by a CRT) so values reflect the restored RAM image.
g6lc_ckpt_hart_ctx_t g_resume_ctx __attribute__((used, section(".data"), aligned(64))) = {0};
volatile uint64_t g_cold_boot_count __attribute__((section(".data"), aligned(64))) = 0;
volatile uint64_t g_post_save_clobber __attribute__((section(".data"), aligned(64))) = 0;
volatile uint64_t cdata[NDATA] __attribute__((section(".data"), aligned(64))) = {1};
volatile uint64_t rsv_word __attribute__((section(".data"), aligned(64))) = {1};

// Early M-mode reset entry at 0x80000000: if Storamic reports a valid recovered
// checkpoint AND g_resume_ctx.magic matches, jump straight to architectural
// restore without touching cold_boot_only() or boot_stack!
__asm__(".section .text.init\n"
        ".globl _start\n"
        "_start:\n"
        "  la   t0, trap_halt\n"
        "  csrw mtvec, t0\n"
        "  csrr a0, mhartid\n"
        "  bnez a0, _secondary_park\n"
        "  li   t0, 0x50000010\n"
        "  lw   t1, 0(t0)\n"
        "  andi t2, t1, 0xfd\n"
        "  li   t3, 0xf1\n"       /* ST_CP_VALID|ST_PROT_OK|ST_META_OK|ST_INIT|ST_CMD_READY */
        "  bne  t2, t3, _cold_path\n"
        "  la   a0, g_resume_ctx\n"
        "  ld   t4, 0(a0)\n"
        "  li   t5, 0x47364c435f52534d\n"
        "  beq  t4, t5, _fast_resume\n"
        "_cold_path:\n"
        "  la   sp, boot_stack + 4096\n"
        "  j    cold_boot_only\n"
        "_fast_resume:\n"
        "  j    ckpt_arch_restore_entry\n"
        "_secondary_park:\n"
        "  wfi\n"
        "  j    _secondary_park\n"
        ".balign 4\n"
        "trap_halt:\n"
        "  li   t0, 0x7f\n"
        "  la   t1, tohost\n"
        "  sd   t0, 0(t1)\n"
        "1: j   1b\n");

__asm__(".section .text\n"
        ".option push\n"
        ".option norvc\n"
        ".balign 64\n"
        ".globl ckpt_probe\n"
        ".type ckpt_probe, @function\n"
        "ckpt_probe:\n"
        "  addi a0, zero, 0x11\n"
        "  ret\n"
        ".balign 64\n"
        ".option pop\n");

extern unsigned long ckpt_probe(void);

static inline __attribute__((always_inline)) uint32_t rd32(unsigned long off) {
  uint32_t v;
  __asm__ volatile("lw %0, 0(%1)" : "=r"(v) : "r"(CTRL + off));
  return v;
}
static inline __attribute__((always_inline)) void wr32(unsigned long off, uint32_t v) {
  __asm__ volatile("sw %0, 0(%1)" :: "r"(v), "r"(CTRL + off));
}
static inline __attribute__((always_inline)) uint32_t uart_rd(unsigned long off) {
  uint32_t v;
  __asm__ volatile("lw %0, 0(%1)" : "=r"(v) : "r"(UART_BASE + off));
  return v;
}
static inline __attribute__((always_inline)) void uart_wr(unsigned long off, uint32_t v) {
  __asm__ volatile("sw %0, 0(%1)" :: "r"(v), "r"(UART_BASE + off));
}

static void uart_puts(const char *s) {
  uart_wr(UART_LCR, 0x03U);
  while (*s) {
    uart_wr(UART_RBR_THR, (uint8_t)*s++);
  }
}

static __attribute__((unused)) int uart_getline(char *buf, unsigned max_len, unsigned long max_polls) {
  unsigned idx = 0;
  uart_wr(UART_LCR, 0x03U);
  uart_wr(UART_IER, 0x01U);
  for (unsigned long p = 0; p < max_polls; p++) {
    if (uart_rd(UART_LSR) & UART_LSR_DR) {
      uint32_t ch = uart_rd(UART_RBR_THR) & 0xffU;
      if (ch == '\r') continue;
      if (ch == '\n') {
        buf[idx] = '\0';
        return (int)idx;
      }
      if (idx + 1 < max_len) buf[idx++] = (char)ch;
    }
  }
  buf[idx] = '\0';
  return -1;
}

static __attribute__((unused)) int str_eq(const char *a, const char *b) {
  while (*a && *b) {
    if (*a++ != *b++) return 0;
  }
  return *a == *b;
}

static inline __attribute__((always_inline)) uint64_t pat_a(unsigned i) {
  return 0xA5A50000A5A50000ULL ^ ((uint64_t)i * 0x0101010101010101ULL);
}
static inline __attribute__((always_inline)) uint64_t pat_b(unsigned i) {
  return 0x5B5B11115B5B1111ULL ^ ((uint64_t)i * 0x1001100110011001ULL);
}

static inline __attribute__((always_inline)) int wait_result(void) {
  for (unsigned long n = 0; n < 8000000UL; n++)
    if (rd32(R_STATUS) & ST_RESULT) return 1;
  return 0;
}

static __attribute__((noreturn)) void finish(unsigned code) {
  __asm__ volatile("fence rw, rw" ::: "memory");
  tohost = (code == 0) ? 1ULL : (((uint64_t)code << 1) | 1ULL);
  for (;;) { }
}

__attribute__((used, noreturn)) void ckpt_arch_restore_entry(const g6lc_ckpt_hart_ctx_t *ctx) {
  g6lc_ckpt_ctx_restore(ctx);
}

static __attribute__((noinline, noreturn)) void post_boot_continuation(void) {
  volatile uint64_t local_canary = 0xCAFEBABE12345678ULL;
  const uint64_t expected_sscratch = 0x55AA1234DEADBEEFULL;
  const uint64_t expected_fs11_bits = 0x3FF8000000000000ULL; /* 1.5 */

  __asm__ volatile("csrw sscratch, %0" :: "r"(expected_sscratch));
#if defined(__riscv_flen) && (__riscv_flen == 64)
  __asm__ volatile("li t0, 0x6000\n"
                   "csrs mstatus, t0\n"
                   "fmv.d.x fs11, %0\n"
                   :: "r"(expected_fs11_bits) : "t0");
#endif

#ifdef CKPT_WAIT_UART_SAVE
  uart_puts("G6LC_SNAP_READY\n");
  {
    char cmd[64];
    if (uart_getline(cmd, sizeof(cmd), 4000000UL) < 0 || !str_eq(cmd, "SAVE"))
      finish(FAIL_UART_SAVE_CMD);
  }
#endif

  // Arm LR reservation before SAVE so we also verify C5 invalidation on resume.
  {
    uint64_t tmp;
    __asm__ volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(&rsv_word) : "memory");
  }

  if (g6lc_ckpt_ctx_capture(&g_resume_ctx) == 0) {
    // ---- Producer / SAVE leg ------------------------------------------------
    wr32(R_SAVE, 0xC0DE7701U);
    if (!wait_result()) finish(FAIL_SAVE_TIMEOUT);
    if (rd32(R_RES_COOKIE) != 0xC0DE7701U) finish(FAIL_SAVE_COOKIE);
    if (rd32(R_RES_CODE) != CP_OK) finish(FAIL_SAVE_CODE);
    wr32(R_CONSUME, 0xC0DE7701U);
    if (rd32(R_GEN_LO) != 1U || rd32(R_GEN_HI) != 0U) finish(FAIL_SAVE_GEN);

    // Mutate volatile RAM, code, stack canary, and boot counter AFTER SAVE so
    // any failure to restore committed Storamic media or skip cold boot trips.
    for (unsigned i = 0; i < NDATA; i++) cdata[i] = pat_b(i);
    for (unsigned i = 0; i < NDATA; i++)
      if (cdata[i] != pat_b(i)) finish(FAIL_MUTATE_DATA);
    *(volatile uint32_t *)(unsigned long)&ckpt_probe = PROBE_WORD(CODE_B);
    __asm__ volatile(".word 0x0000100f");
    if (ckpt_probe() != CODE_B) finish(FAIL_MUTATE_CODE);
    local_canary = 0xDEADDEADDEADDEADULL;
    g_cold_boot_count = 99ULL;
    g_post_save_clobber = 0xBAD0BAD0ULL;
    __asm__ volatile("fence rw, rw" ::: "memory");

#ifdef CKPT_COLD
    wr32(0x3078UL, 1U);
    for (;;) { }
#else
    uart_puts("G6LC_CKPT_SAVED gen=1\n");
    finish(0);
#endif
  }

  // ---- Consumer / Fixed-RTL Boot-Skipping Resume leg ------------------------
  if (rd32(R_GEN_LO) != 1U || rd32(R_GEN_HI) != 0U) finish(FAIL_GEN_AFTER);
  if (g_cold_boot_count != 1ULL) finish(FAIL_BOOT_NOT_SKIPPED);
  if (g_post_save_clobber != 0ULL) finish(FAIL_CLOBBER_SURVIVED);
  if (local_canary != 0xCAFEBABE12345678ULL) finish(FAIL_STACK_CANARY);

  {
    uint64_t got_sscratch;
    __asm__ volatile("csrr %0, sscratch" : "=r"(got_sscratch));
    if (got_sscratch != expected_sscratch) finish(FAIL_CSR_RESTORED);
  }
#if defined(__riscv_flen) && (__riscv_flen == 64)
  {
    uint64_t got_fs11;
    __asm__ volatile("fmv.x.d %0, fs11" : "=r"(got_fs11));
    if (got_fs11 != expected_fs11_bits) finish(FAIL_FPR_RESTORED);
  }
#endif

  // Pre-SAVE LR reservation must NOT survive checkpoint recovery.
  {
    uint64_t sc_res = 1;
    __asm__ volatile("sc.d %0, %2, (%1)"
                     : "=r"(sc_res)
                     : "r"(&rsv_word), "r"(0x99ULL)
                     : "memory");
    if (sc_res == 0) finish(FAIL_SC_SUCCEEDED);
  }

  for (unsigned i = 0; i < NDATA; i++) {
#ifdef CKPT_ORACLE_EXPECT_B
    if (cdata[i] != pat_b(i)) finish(FAIL_DATA_RESTORED);
#else
    if (cdata[i] != pat_a(i)) finish(FAIL_DATA_RESTORED);
#endif
  }
  if (ckpt_probe() != CODE_A) finish(FAIL_CODE_RESTORED);

  uart_puts("G6LC_SKIP_BOOT_RESUMED gen=1\n");

#ifdef CKPT_READ_RESUME_CMD
  {
    char line[128];
    if (uart_getline(line, sizeof(line), 4000000UL) <= 0)
      finish(FAIL_UART_RESUME_CMD);
    uart_puts("G6LC_RESUME_EXEC:");
    uart_puts(line);
    uart_puts("\n");
#ifdef CKPT_EXPECT_CMD
    if (!str_eq(line, CKPT_EXPECT_CMD)) finish(FAIL_UART_RESUME_CMD);
#endif
  }
#endif

  finish(0);
}

// Isolated in .text.coldboot so symbol/RVFI checks can independently assert
// zero instructions retired in [cold_boot_only, cold_boot_only_end) on resume.
__attribute__((used, noinline, noreturn, section(".text.coldboot")))
void cold_boot_only(void) {
  uint32_t st = rd32(R_STATUS);
  if ((st & (ST_INIT | ST_META_OK | ST_PROT_OK | ST_CMD_READY)) !=
          (ST_INIT | ST_META_OK | ST_PROT_OK | ST_CMD_READY) ||
      (st & (ST_BUSY | ST_LOCKED | ST_RESULT | ST_CP_VALID)))
    finish(FAIL_BOOT_STATUS);

  g_cold_boot_count = g_cold_boot_count + 1ULL;
  g_post_save_clobber = 0ULL;
  for (unsigned i = 0; i < NDATA; i++) cdata[i] = pat_a(i);
  if (ckpt_probe() != CODE_A) finish(FAIL_MUTATE_CODE);

  uart_puts("G6LC_BOOT_DONE\n");

  __asm__ volatile("la sp, app_stack + 8192\n" ::: "memory");
  post_boot_continuation();
}
