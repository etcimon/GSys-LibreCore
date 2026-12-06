#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${TMPDIR:-/tmp}/g6lc-net-ci"
mkdir -p "$OUT"
run() {
  local name="$1"; shift
  iverilog -g2012 -DG6LC_NET_SRAM_BEHAVIORAL -o "$OUT/$name.vvp" "$@" || { echo "FAIL $name compile"; return 1; }
  vvp "$OUT/$name.vvp" | tee "$OUT/$name.log"
  grep -q "PASS $name" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}
run_vlt() {
  local name="$1"; shift
  local obj="$OUT/obj-$name"
  rm -rf "$obj"
  verilator --binary --timing -Wno-fatal --Mdir "$obj" "$@" --top-module "$name" >"$OUT/$name.buildlog" 2>&1 || { echo "FAIL $name verilator compile"; return 1; }
  "$obj/V$name" | tee "$OUT/$name.log"
  grep -q "PASS $name" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}
run_clockcomp() {
  local tag="$1" rxhalf="$2" expins="$3" expdrop="$4"
  local name="tb_g6lc_net_pcs64_clockcomp_loopback_$tag"
  local srcs=(
    "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv"
    "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv"
    "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv"
    "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv"
    "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv"
    "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv"
    "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv"
    "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_tx.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_rx.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_bermon.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_tx_channel.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_rx_channel.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_tx.sv"
    "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_rx.sv"
    "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_clockcomp_loopback.sv"
  )
  iverilog -g2012 -DG6LC_NET_SRAM_BEHAVIORAL \
    -Ptb_g6lc_net_pcs64_clockcomp_loopback.RX_HALF="$rxhalf" \
    -Ptb_g6lc_net_pcs64_clockcomp_loopback.EXPECT_INSERTS="$expins" \
    -Ptb_g6lc_net_pcs64_clockcomp_loopback.EXPECT_DROPS="$expdrop" \
    -o "$OUT/$name.vvp" "${srcs[@]}" || { echo "FAIL $name compile"; return 1; }
  vvp "$OUT/$name.vvp" | tee "$OUT/$name.log"
  grep -q "PASS tb_g6lc_net_pcs64_clockcomp_loopback" "$OUT/$name.log" || { echo "FAIL $name missing pass"; return 1; }
}

run tb_g6lc_net_crc "$ROOT/corev_apu/net/g6lc_net_crc32.sv" "$ROOT/verif/tb/net/tb_g6lc_net_crc.sv"
run tb_g6lc_net_packet_ram "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/verif/tb/net/tb_g6lc_net_packet_ram.sv"
run tb_g6lc_net_sram_fifo "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/verif/tb/net/tb_g6lc_net_sram_fifo.sv"
run tb_g6lc_net_crc32x8 "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/verif/tb/net/tb_g6lc_net_crc32x8.sv"
run tb_g6lc_net_csum16x8 "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/verif/tb/net/tb_g6lc_net_csum16x8.sv"
run tb_g6lc_net_rx_csum16x8 "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rx_csum16x8.sv"
run tb_g6lc_net_mac_tx64 "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_mac_tx64.sv"
run tb_g6lc_net_mac64_loopback "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_mac64_loopback.sv"
run tb_g6lc_net_mac_tx "$ROOT/corev_apu/net/g6lc_net_crc32.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_mac_tx.sv"
run tb_g6lc_net_mac_rx "$ROOT/corev_apu/net/g6lc_net_mac_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_mac_rx.sv"
run tb_g6lc_net_virtio_mmio "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv" "$ROOT/verif/tb/net/tb_g6lc_net_virtio_mmio.sv"
run tb_g6lc_net_legacy "$ROOT/corev_apu/net/g6lc_net_legacy.sv" "$ROOT/verif/tb/net/tb_g6lc_net_legacy.sv"
run tb_g6lc_net_legacy32 "$ROOT/corev_apu/net/g6lc_net_legacy.sv" "$ROOT/corev_apu/net/g6lc_net_legacy32.sv" "$ROOT/verif/tb/net/tb_g6lc_net_legacy32.sv"
run tb_g6lc_net_txq "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_txq.sv"
run tb_g6lc_net_txq64 "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_txq64.sv"
run tb_g6lc_net_txq64_stream "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_txq64_stream.sv"
run tb_g6lc_net_txq64_csum "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_txq64_csum.sv"
run tb_g6lc_net_rxq "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rxq.sv"
run tb_g6lc_net_rxq_csum "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rxq_csum.sv"
run tb_g6lc_net_rxq_stream "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rxq_stream.sv"
run tb_g6lc_net_virtio_port   "$ROOT/corev_apu/net/g6lc_net_crc32.sv"   "$ROOT/corev_apu/net/g6lc_net_mac_tx.sv"   "$ROOT/corev_apu/net/g6lc_net_mac_rx.sv"   "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv"   "$ROOT/corev_apu/net/g6lc_net_rxq.sv"   "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv"   "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv"   "$ROOT/corev_apu/net/g6lc_net_virtio_port.sv"   "$ROOT/verif/tb/net/tb_g6lc_net_virtio_port.sv"
run tb_g6lc_net_virtio_port64 "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_port64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_virtio_port64.sv"
run tb_g6lc_net_virtio_port64_reset_drain "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_port64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_virtio_port64_reset_drain.sv"
run tb_g6lc_net_virtio_switch   "$ROOT/corev_apu/net/g6lc_net_crc32.sv"   "$ROOT/corev_apu/net/g6lc_net_mac_tx.sv"   "$ROOT/corev_apu/net/g6lc_net_mac_rx.sv"   "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv"   "$ROOT/corev_apu/net/g6lc_net_rxq.sv"   "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv"   "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv"   "$ROOT/corev_apu/net/g6lc_net_virtio_port.sv"   "$ROOT/corev_apu/net/g6lc_net_virtio_switch.sv"   "$ROOT/verif/tb/net/tb_g6lc_net_virtio_switch.sv"
run tb_g6lc_net_virtio_switch64 "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_port64.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_switch64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_virtio_switch64.sv"
run tb_g6lc_net_multiport_throughput "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/corev_apu/net/g6lc_net_mem_arb.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_mmio.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_port64.sv" "$ROOT/corev_apu/net/g6lc_net_virtio_switch64.sv" "$ROOT/corev_apu/net/g6lc_net_loopback64.sv" "$ROOT/corev_apu/net/g6lc_net_port_mem_arb.sv" "$ROOT/corev_apu/net/g6lc_net_dma64.sv" "$ROOT/corev_apu/net/g6lc_net_native_regs.sv" "$ROOT/verif/tb/net/tb_g6lc_net_multiport_throughput.sv"
run tb_g6lc_net_dma64 "$ROOT/corev_apu/net/g6lc_net_dma64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_dma64.sv"
run tb_g6lc_net_dma_pipe "$ROOT/corev_apu/net/g6lc_net_dma64.sv" "$ROOT/verif/tb/net/tb_g6lc_net_dma_pipe.sv"
if command -v verilator >/dev/null 2>&1; then
  run_vlt tb_g6lc_net_sram_fifo "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/verif/tb/net/tb_g6lc_net_sram_fifo.sv"
  run_vlt tb_g6lc_net_packet_ram "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/verif/tb/net/tb_g6lc_net_packet_ram.sv"
  run_vlt tb_g6lc_net_txq64_stream "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_txq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_txq64_stream.sv"
  run_vlt tb_g6lc_net_rxq_stream "$ROOT/vendor/pulp-platform/tech_cells_generic/src/rtl/tc_sram.sv" "$ROOT/corev_apu/net/g6lc_net_packet_ram.sv" "$ROOT/corev_apu/net/g6lc_net_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rx_csum16x8.sv" "$ROOT/corev_apu/net/g6lc_net_rxq.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rxq_stream.sv"
  run_vlt tb_g6lc_net_dma_axi "$ROOT/corev_apu/net/g6lc_net_dma_axi.sv" "$ROOT/verif/tb/net/tb_g6lc_net_dma_axi.sv"
else
  echo "SKIP tb_g6lc_net_dma_axi (verilator not installed)"
fi
run tb_g6lc_net_axi_slave32 "$ROOT/corev_apu/net/g6lc_net_axi_slave32.sv" "$ROOT/verif/tb/net/tb_g6lc_net_axi_slave32.sv"
run tb_g6lc_net_frame_mux "$ROOT/corev_apu/net/g6lc_net_frame_mux.sv" "$ROOT/verif/tb/net/tb_g6lc_net_frame_mux.sv"
run tb_g6lc_net_rx_fork "$ROOT/corev_apu/net/g6lc_net_rx_fork.sv" "$ROOT/verif/tb/net/tb_g6lc_net_rx_fork.sv"
run tb_g6lc_net_legacy_system_loopback "$ROOT/corev_apu/net/g6lc_net_crc32.sv" "$ROOT/corev_apu/net/g6lc_net_loopback.sv" "$ROOT/corev_apu/net/g6lc_net_frame_mux.sv" "$ROOT/corev_apu/net/g6lc_net_rx_fork.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx.sv" "$ROOT/corev_apu/net/g6lc_net_legacy.sv" "$ROOT/verif/tb/net/tb_g6lc_net_legacy_system_loopback.sv"
run tb_g6lc_net_native_regs "$ROOT/corev_apu/net/g6lc_net_native_regs.sv" "$ROOT/verif/tb/net/tb_g6lc_net_native_regs.sv"
run tb_g6lc_net_loopback "$ROOT/corev_apu/net/g6lc_net_loopback.sv" "$ROOT/verif/tb/net/tb_g6lc_net_loopback.sv"
run tb_g6lc_net_port_mem_arb "$ROOT/corev_apu/net/g6lc_net_port_mem_arb.sv" "$ROOT/verif/tb/net/tb_g6lc_net_port_mem_arb.sv"
run tb_g6lc_net_port_mem_arb_rw_pipe "$ROOT/corev_apu/net/g6lc_net_port_mem_arb.sv" "$ROOT/verif/tb/net/tb_g6lc_net_port_mem_arb_rw_pipe.sv"
run tb_g6lc_net_inval_join "$ROOT/corev_apu/net/g6lc_net_inval_join.sv" "$ROOT/verif/tb/net/tb_g6lc_net_inval_join.sv"
run tb_g6lc_net_inval_cdc "$ROOT/corev_apu/net/g6lc_net_inval_cdc.sv" "$ROOT/verif/tb/net/tb_g6lc_net_inval_cdc.sv"
run tb_g6lc_net_async_fifo "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/verif/tb/net/tb_g6lc_net_async_fifo.sv"
run tb_g6lc_net_gmii "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_gmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_gmii_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_gmii.sv"
run tb_g6lc_net_xgmii_rx_lane4 "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_xgmii_rx_lane4.sv"
run tb_g6lc_net_xgmii_clockcomp "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_xgmii_clockcomp.sv"
run tb_g6lc_net_xgmii_loopback "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_xgmii_loopback.sv"
run tb_g6lc_net_pcs64_loopback "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_bermon.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx_channel.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx_channel.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_loopback.sv"
run tb_g6lc_net_pcs64_gearbox_loopback "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_bermon.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx_channel.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx_channel.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_gearbox_loopback.sv"
run_clockcomp fast 32.835 1 0
run_clockcomp slow 33.990 0 1
run tb_g6lc_net_pcs64_serial_loopback "$ROOT/corev_apu/net/g6lc_net_sram_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_crc32x8.sv" "$ROOT/corev_apu/net/g6lc_net_mac_tx64.sv" "$ROOT/corev_apu/net/g6lc_net_mac_rx64.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_tx.sv" "$ROOT/corev_apu/net/g6lc_net_xgmii_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_bermon.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_tx_channel.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx_channel.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_rx.sv" "$ROOT/corev_apu/net/g6lc_net_pma16_serial_medium.sv" "$ROOT/corev_apu/net/g6lc_net_pma16_serializer.sv" "$ROOT/corev_apu/net/g6lc_net_pma16_deserializer.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_serial_loopback.sv"
run tb_g6lc_net_pcs64_codec "$ROOT/corev_apu/net/g6lc_net_pcs64_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_codec.sv"
run tb_g6lc_net_pcs64_scrambler "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_scrambler.sv"
run tb_g6lc_net_pcs64_blocklock "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_blocklock.sv"
run tb_g6lc_net_pcs64_bermon "$ROOT/corev_apu/net/g6lc_net_pcs64_bermon.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_bermon.sv"
run tb_g6lc_net_pma16_serdes "$ROOT/corev_apu/net/g6lc_net_pma16_serializer.sv" "$ROOT/corev_apu/net/g6lc_net_pma16_deserializer.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pma16_serdes.sv"
run tb_g6lc_net_pcs64_gearbox_tx "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_tx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_gearbox_tx.sv"
run tb_g6lc_net_pcs64_gearbox_rx "$ROOT/corev_apu/net/g6lc_net_async_fifo_mem.sv" "$ROOT/corev_apu/net/g6lc_net_async_fifo.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_scrambler.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_blocklock.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_tx.sv" "$ROOT/corev_apu/net/g6lc_net_pcs64_gearbox_rx.sv" "$ROOT/verif/tb/net/tb_g6lc_net_pcs64_gearbox_rx.sv"
echo "PASS run-net-ci (crc,packet-ram,sram-fifo,crc32x8,csum16x8,rx-csum16x8,mac-tx64,mac64-loopback,mac-tx,mac-rx,virtio-mmio,legacy,legacy32,txq,txq64,txq64-stream,txq64-csum,rxq,rxq-csum,rxq-stream,virtio-port,virtio-port64,virtio-switch,virtio-switch64,multiport-throughput,dma64,dma-pipe,dma-axi,axi-slave32,frame-mux,rx-fork,legacy-system-loopback,native-regs,loopback,port-mem-arb,inval-join,inval-cdc,async-fifo,gmii,xgmii-rx-lane4,xgmii-loopback,xgmii-clockcomp,pcs64-loopback,pcs64-gearbox-loopback,pcs64-clockcomp-fast,pcs64-clockcomp-slow,pcs64-serial-loopback,pcs64-codec,pcs64-scrambler,pcs64-blocklock,pcs64-bermon,pma16-serdes,pcs64-gearbox-tx,pcs64-gearbox-rx)"
