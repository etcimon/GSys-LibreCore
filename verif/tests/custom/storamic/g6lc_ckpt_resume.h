// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Architectural hart/CSR resume record for Storamic checkpoint boot-skipping
// recovery across Verilator rebuilds and fixed-RTL updates.
//
// Storamic committed media restores protected RAM, invalidates caches, and
// clears LR/SC reservations before releasing harts from reset, but does not
// serialize internal CPU register files or CSRs. Saving a g6lc_ckpt_hart_ctx_t
// into protected RAM immediately before issuing R_SAVE lets the reset entry
// stub detect (R_STATUS & ST_CP_VALID) + G6LC_CKPT_RESUME_MAGIC and mret
// straight back into the post-boot continuation without replaying cold boot.

#ifndef G6LC_CKPT_RESUME_H
#define G6LC_CKPT_RESUME_H

#include <stdint.h>

#define G6LC_CKPT_RESUME_MAGIC   0x47364c435f52534dULL /* "G6LC_RSM" */
#define G6LC_CKPT_RESUME_VERSION 1U

typedef struct __attribute__((aligned(64))) g6lc_ckpt_hart_ctx {
  uint64_t magic;       //   0
  uint32_t version;     //   8
  uint32_t hart_id;     //  12
  uint64_t resume_pc;   //  16
  uint64_t ra;          //  24
  uint64_t sp;          //  32
  uint64_t gp;          //  40
  uint64_t tp;          //  48
  uint64_t s[12];       //  56 .. 144 (s0..s11)
  uint64_t f[32];       // 152 .. 400 (f0..f31)
  uint64_t fcsr;        // 408
  uint64_t mstatus;     // 416
  uint64_t mtvec;       // 424
  uint64_t mscratch;    // 432
  uint64_t mie;         // 440
  uint64_t medeleg;     // 448
  uint64_t mideleg;     // 456
  uint64_t mcounteren;  // 464
  uint64_t stvec;       // 472
  uint64_t sscratch;    // 480
  uint64_t sie;         // 488
  uint64_t scounteren;  // 496
  uint64_t satp;        // 504
} g6lc_ckpt_hart_ctx_t;

// Capture architectural M/S-mode state into *ctx, arm ctx->magic, and return 0.
// When g6lc_ckpt_ctx_restore(ctx) later mrets to resume_pc, execution resumes
// at label 1f inside this function and returns 1 to the caller.
static __attribute__((noinline, unused)) int
g6lc_ckpt_ctx_capture(g6lc_ckpt_hart_ctx_t *ctx) {
  int ret;
  __asm__ volatile(
      ".option push\n"
      ".option norvc\n"
      "sd ra,  24(%[c])\n"
      "sd sp,  32(%[c])\n"
      "sd gp,  40(%[c])\n"
      "sd tp,  48(%[c])\n"
      "sd s0,  56(%[c])\n"
      "sd s1,  64(%[c])\n"
      "sd s2,  72(%[c])\n"
      "sd s3,  80(%[c])\n"
      "sd s4,  88(%[c])\n"
      "sd s5,  96(%[c])\n"
      "sd s6, 104(%[c])\n"
      "sd s7, 112(%[c])\n"
      "sd s8, 120(%[c])\n"
      "sd s9, 128(%[c])\n"
      "sd s10,136(%[c])\n"
      "sd s11,144(%[c])\n"
#if defined(__riscv_flen) && (__riscv_flen == 64)
      "csrr t0, mstatus\n"
      "li   t1, 0x6000\n"
      "or   t0, t0, t1\n"
      "csrw mstatus, t0\n"
      "fsd f0,  152(%[c])\n"
      "fsd f1,  160(%[c])\n"
      "fsd f2,  168(%[c])\n"
      "fsd f3,  176(%[c])\n"
      "fsd f4,  184(%[c])\n"
      "fsd f5,  192(%[c])\n"
      "fsd f6,  200(%[c])\n"
      "fsd f7,  208(%[c])\n"
      "fsd f8,  216(%[c])\n"
      "fsd f9,  224(%[c])\n"
      "fsd f10, 232(%[c])\n"
      "fsd f11, 240(%[c])\n"
      "fsd f12, 248(%[c])\n"
      "fsd f13, 256(%[c])\n"
      "fsd f14, 264(%[c])\n"
      "fsd f15, 272(%[c])\n"
      "fsd f16, 280(%[c])\n"
      "fsd f17, 288(%[c])\n"
      "fsd f18, 296(%[c])\n"
      "fsd f19, 304(%[c])\n"
      "fsd f20, 312(%[c])\n"
      "fsd f21, 320(%[c])\n"
      "fsd f22, 328(%[c])\n"
      "fsd f23, 336(%[c])\n"
      "fsd f24, 344(%[c])\n"
      "fsd f25, 352(%[c])\n"
      "fsd f26, 360(%[c])\n"
      "fsd f27, 368(%[c])\n"
      "fsd f28, 376(%[c])\n"
      "fsd f29, 384(%[c])\n"
      "fsd f30, 392(%[c])\n"
      "fsd f31, 400(%[c])\n"
      "frcsr t0\n"
      "sd t0, 408(%[c])\n"
#endif
      "csrr t0, mstatus\n"
      "li   t1, 0x1800\n"       /* MPP = M-mode (3) for mret to 1f */
      "or   t0, t0, t1\n"
      "sd   t0, 416(%[c])\n"
      "csrr t0, mtvec\n"
      "sd   t0, 424(%[c])\n"
      "csrr t0, mscratch\n"
      "sd   t0, 432(%[c])\n"
      "csrr t0, mie\n"
      "sd   t0, 440(%[c])\n"
      "csrr t0, medeleg\n"
      "sd   t0, 448(%[c])\n"
      "csrr t0, mideleg\n"
      "sd   t0, 456(%[c])\n"
      "csrr t0, mcounteren\n"
      "sd   t0, 464(%[c])\n"
      "csrr t0, stvec\n"
      "sd   t0, 472(%[c])\n"
      "csrr t0, sscratch\n"
      "sd   t0, 480(%[c])\n"
      "csrr t0, sie\n"
      "sd   t0, 488(%[c])\n"
      "csrr t0, scounteren\n"
      "sd   t0, 496(%[c])\n"
      "csrr t0, satp\n"
      "sd   t0, 504(%[c])\n"
      "csrr t0, mhartid\n"
      "sw   t0,  12(%[c])\n"
      "li   t0, %[ver]\n"
      "sw   t0,   8(%[c])\n"
      "la   t0, 1f\n"
      "sd   t0,  16(%[c])\n"
      "fence rw, w\n"
      "sd   %[mag], 0(%[c])\n"
      "fence rw, rw\n"
      "li   %[r], 0\n"
      "j    2f\n"
      ".balign 4\n"
      "1:\n"
      "li   %[r], 1\n"
      "2:\n"
      ".option pop\n"
      : [r] "=r"(ret)
      : [c] "r"(ctx), [mag] "r"((uint64_t)G6LC_CKPT_RESUME_MAGIC),
        [ver] "i"(G6LC_CKPT_RESUME_VERSION)
      : "t0", "t1", "memory");
  return ret;
}

// Restore CSRs, FPRs, and GPRs from *ctx and mret directly to ctx->resume_pc.
static inline __attribute__((noreturn)) void
g6lc_ckpt_ctx_restore(const g6lc_ckpt_hart_ctx_t *ctx) {
  __asm__ volatile(
      ".option push\n"
      ".option norvc\n"
      "mv   a0, %[c]\n"
      "ld   t0, 448(a0)\n"
      "csrw medeleg, t0\n"
      "ld   t0, 456(a0)\n"
      "csrw mideleg, t0\n"
      "ld   t0, 424(a0)\n"
      "csrw mtvec, t0\n"
      "ld   t0, 432(a0)\n"
      "csrw mscratch, t0\n"
      "ld   t0, 440(a0)\n"
      "csrw mie, t0\n"
      "ld   t0, 464(a0)\n"
      "csrw mcounteren, t0\n"
      "ld   t0, 472(a0)\n"
      "csrw stvec, t0\n"
      "ld   t0, 480(a0)\n"
      "csrw sscratch, t0\n"
      "ld   t0, 488(a0)\n"
      "csrw sie, t0\n"
      "ld   t0, 496(a0)\n"
      "csrw scounteren, t0\n"
      "ld   t0, 504(a0)\n"
      "csrw satp, t0\n"
      "sfence.vma\n"
#if defined(__riscv_flen) && (__riscv_flen == 64)
      "li   t0, 0x6000\n"
      "csrs mstatus, t0\n"
      "fld  f0,  152(a0)\n"
      "fld  f1,  160(a0)\n"
      "fld  f2,  168(a0)\n"
      "fld  f3,  176(a0)\n"
      "fld  f4,  184(a0)\n"
      "fld  f5,  192(a0)\n"
      "fld  f6,  200(a0)\n"
      "fld  f7,  208(a0)\n"
      "fld  f8,  216(a0)\n"
      "fld  f9,  224(a0)\n"
      "fld  f10, 232(a0)\n"
      "fld  f11, 240(a0)\n"
      "fld  f12, 248(a0)\n"
      "fld  f13, 256(a0)\n"
      "fld  f14, 264(a0)\n"
      "fld  f15, 272(a0)\n"
      "fld  f16, 280(a0)\n"
      "fld  f17, 288(a0)\n"
      "fld  f18, 296(a0)\n"
      "fld  f19, 304(a0)\n"
      "fld  f20, 312(a0)\n"
      "fld  f21, 320(a0)\n"
      "fld  f22, 328(a0)\n"
      "fld  f23, 336(a0)\n"
      "fld  f24, 344(a0)\n"
      "fld  f25, 352(a0)\n"
      "fld  f26, 360(a0)\n"
      "fld  f27, 368(a0)\n"
      "fld  f28, 376(a0)\n"
      "fld  f29, 384(a0)\n"
      "fld  f30, 392(a0)\n"
      "fld  f31, 400(a0)\n"
      "ld   t0, 408(a0)\n"
      "fscsr t0\n"
#endif
      "ld   t0, 416(a0)\n"
      "csrw mstatus, t0\n"
      "ld   t0,  16(a0)\n"
      "csrw mepc, t0\n"
      "ld   ra,  24(a0)\n"
      "ld   sp,  32(a0)\n"
      "ld   gp,  40(a0)\n"
      "ld   tp,  48(a0)\n"
      "ld   s0,  56(a0)\n"
      "ld   s1,  64(a0)\n"
      "ld   s2,  72(a0)\n"
      "ld   s3,  80(a0)\n"
      "ld   s4,  88(a0)\n"
      "ld   s5,  96(a0)\n"
      "ld   s6, 104(a0)\n"
      "ld   s7, 112(a0)\n"
      "ld   s8, 120(a0)\n"
      "ld   s9, 128(a0)\n"
      "ld   s10,136(a0)\n"
      "ld   s11,144(a0)\n"
      ".word 0x0000100f\n"      /* fence.i */
      "mret\n"
      ".option pop\n"
      :
      : [c] "r"(ctx)
      : "memory");
  __builtin_unreachable();
}

#endif /* G6LC_CKPT_RESUME_H */
