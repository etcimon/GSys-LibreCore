// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
#pragma once

#include "verilated_save.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>

// One model per process. DPI runs inside eval; the driver checks the marker
// only after both clock edges and the RTC update have completed.
namespace g6lc_snapshot {
static FILE* input = nullptr;
static FILE* output = nullptr;
static std::string marker, tail;
static bool matched = false;
static uint64_t checkpoint_cycle = 0;

[[noreturn]] static void fail(const char* message) {
    std::fprintf(stderr, "[snapshot] error: %s\n", message);
    std::exit(74);
}

template <typename Model>
void begin(Model& model, uint64_t& cycle) {
    begin(model, cycle, [](Model&) {});
}

// post_restore runs after the model state has been replaced, before the first
// resumed eval. Drivers use it to quiesce state a fresh process cannot
// reconstruct — e.g. an in-flight DMI transaction whose response would
// otherwise reach a newly constructed dtm_t as an orphan.
template <typename Model, typename PostRestore>
void begin(Model& model, uint64_t& cycle, PostRestore&& post_restore) {
    const char* restore = std::getenv("G6LC_RESTORE");
    const char* at = std::getenv("G6LC_SAVE_CYCLE");
    const char* until = std::getenv("G6LC_SAVE_UART");
    const char* console = std::getenv("G6LC_CONSOLE_IN");
    if (!restore && !at && !until) {
        if (console && console[0] && console[0] != '0') {
            input = std::fopen("console.in", "rb");
            if (!input) fail("cannot open console.in");
        }
        return;
    }
    if (!!restore + !!at + !!until != 1) fail("choose one mode");
    if (until) {
        marker = until;
        if (marker.empty()) fail("empty UART marker");
    }
    if (at) {
        char* end = nullptr;
        checkpoint_cycle = std::strtoull(at, &end, 10);
        if (*end || checkpoint_cycle <= cycle) fail("invalid checkpoint cycle");
    }
    if (restore) {
        VerilatedRestore stream;
        stream.open(restore);
        if (!stream.isOpen()) fail("cannot open snapshot");
        uint64_t saved;
        stream >> saved;
        if (std::to_string(saved) != std::string(std::getenv("G6LC_EXPECT_CYCLE")
                ? std::getenv("G6LC_EXPECT_CYCLE") : "")) fail("cycle mismatch");
        stream >> model;
        stream.close();
        cycle = saved;
        post_restore(model);
        input = std::fopen("console.in", "rb");
        if (!input) fail("cannot open console.in");
        std::fprintf(stderr, "[snapshot] restored cycle=%llu\n", (unsigned long long)cycle);
    }
}

template <typename Model>
void boundary(Model& model, uint64_t cycle) {
    if (!matched && cycle != checkpoint_cycle) return;
    VerilatedSave stream;
    stream.open("snapshot.part");
    if (!stream.isOpen()) fail("cannot create snapshot");
    stream << cycle << model;
    stream.close();
    std::fprintf(stderr, "[snapshot] saved cycle=%llu\n", (unsigned long long)cycle);
    std::fflush(nullptr);
    std::_Exit(75);  // Not a guest exit. Only the runner publishes a complete image.
}
}  // namespace g6lc_snapshot

extern "C" int g6lc_console_read() {
    using namespace g6lc_snapshot;
    if (!input) return -1;
    std::clearerr(input);
    const int c = std::fgetc(input);
    if (std::ferror(input)) fail("UART input failed");
    return c;
}

extern "C" void g6lc_console_write(char ch) {
    using namespace g6lc_snapshot;
    if (!output) output = std::fopen("uart.txt", "wb");
    if (!output || std::fputc(static_cast<unsigned char>(ch), output) == EOF ||
        std::fflush(output)) fail("UART output failed");
    if (!marker.empty() && !matched) {
        tail += ch;
        if (tail.size() > marker.size()) tail.erase(0, 1);
        matched = tail == marker;
    }
}
