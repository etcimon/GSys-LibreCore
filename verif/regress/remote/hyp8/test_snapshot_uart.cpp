// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Two-process test of the real Hyp8 mock UART and snapshot hooks.
#include "Vmock_uart.h"
#include "g6lc_snapshot.h"
#include <cassert>
#include <chrono>
#include <thread>

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vmock_uart top;
    uint64_t cycle = 0;
    auto tick = [&]() {
        top.clk_i = 0;
        top.eval();
        const auto value = top.prdata_o;
        top.clk_i = 1;
        top.eval();
        ++cycle;
        return value;
    };
    auto bus = [&](unsigned reg, int data = -1) {
        top.psel_i = top.penable_i = 1;
        top.pwrite_i = data >= 0;
        top.paddr_i = reg * 4;
        top.pwdata_i = data;
        return tick();
    };
    top.rst_ni = 0;
    tick();
    top.rst_ni = 1;
    g6lc_snapshot::begin(top, cycle);
    if (cycle == 1) {
        bus(7, 0xa5);
        bus(1, 1);
        bus(0, '#');
        bus(0, ' ');
        g6lc_snapshot::boundary(top, cycle);
        return 3;
    }
    assert(cycle == 5 && bus(7) == 0xa5 && bus(1) == 1);
    // Leave a bounded window to exercise a separate proxy "send" invocation.
    for (int i = 0; i < 256 * 3000; ++i) {
        if (!(bus(5) & 1)) {
            if (i % 256 == 255) std::this_thread::sleep_for(std::chrono::milliseconds(10));
            continue;
        }
        assert(top.rx_irq_o && (bus(2) & 15) == 4);
        bus(3, 128);
        assert(bus(0) == 0 && top.rx_irq_o);
        bus(3, 0);
        const auto ch = bus(0);
        assert(!top.rx_irq_o);
        bus(0, ch);
        if (ch == '\n') return 0;
    }
    return 4;
}
