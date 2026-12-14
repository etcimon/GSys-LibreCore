// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Scratch replay only. The embedded bitcode is compiled from the audited SV model body.
#include "kernel_bc.h"
#include <llvm-c/BitReader.h>
#include <llvm-c/Core.h>
#include <llvm-c/LLJIT.h>
#include <llvm-c/Target.h>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#ifdef G6LC_EXPR
#include "expr.h"
#endif

#ifdef G6LC_FMA
using Kernel = void (*)(const void*, void*);
#else
using Kernel = unsigned (*)(unsigned long long);
#endif
Kernel g6lc_eval = nullptr;
uint64_t g6lc_calls = 0;
uint64_t g6lc_hits = 0;

static void check(LLVMErrorRef error) {
    if (!error) return;
    std::fprintf(stderr, "ORC: %s\n", LLVMGetErrorMessage(error));
    std::abort();
}

struct Engine {
    LLVMOrcLLJITRef jit = nullptr;
    Engine() {
        const auto start = std::chrono::steady_clock::now();
        if (LLVMInitializeNativeTarget() || LLVMInitializeNativeAsmPrinter()) std::abort();
        check(LLVMOrcCreateLLJIT(&jit, nullptr));
        auto ctx = LLVMOrcCreateNewThreadSafeContext();
        auto buf = LLVMCreateMemoryBufferWithMemoryRangeCopy(
            reinterpret_cast<const char*>(kernel_bc), sizeof(kernel_bc), "lzc");
        LLVMModuleRef mod = nullptr;
        if (LLVMParseBitcodeInContext2(LLVMOrcThreadSafeContextGetContext(ctx), buf, &mod))
            std::abort();
        LLVMDisposeMemoryBuffer(buf);
        auto module = LLVMOrcCreateNewThreadSafeModule(mod, ctx);
        LLVMOrcDisposeThreadSafeContext(ctx);
        check(LLVMOrcLLJITAddLLVMIRModule(jit, LLVMOrcLLJITGetMainJITDylib(jit), module));
        LLVMOrcExecutorAddress addr = 0;
        check(LLVMOrcLLJITLookup(jit, &addr, "g6lc_kernel"));
        g6lc_eval = reinterpret_cast<Kernel>(addr);
#ifdef G6LC_EXPR
        bind_expressions(jit);
#endif
        const auto elapsed = std::chrono::steady_clock::now() - start;
        std::fprintf(stderr, "ORC init+compile_ns=%lld\n",
                     static_cast<long long>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                                elapsed).count()));
#if defined(G6LC_SHADOW) && !defined(G6LC_FMA)
        for (unsigned i = 0; i < 52; ++i) {
            const auto key = i ? 1ULL << (i - 1) : 0;
            if (g6lc_eval(key) != (i ? 51 - i : 64)) std::abort();
        }
#endif
    }
    ~Engine() {
#ifdef G6LC_SHADOW
        std::fprintf(stderr, "ORC calls=%llu hits=%llu\n",
                     static_cast<unsigned long long>(g6lc_calls),
                     static_cast<unsigned long long>(g6lc_hits));
#endif
        check(LLVMOrcDisposeLLJIT(jit));
    }
};
static Engine engine;
