// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Simulation only. G6LC_MEDIA_DUT names the checkpoint model, not the live RAM.
// Keep the flash words in increasing address order, including both commit records.
// pragma translate_off
initial begin : media_import
  longint unsigned image_bytes, flash_bytes;
  if ($test$plusargs("media_import")) begin
    if ($test$plusargs("media_export") ||
        !$value$plusargs("media_image_bytes=%d", image_bytes) ||
        !$value$plusargs("media_flash_bytes=%d", flash_bytes) ||
        image_bytes != 64'(`G6LC_MEDIA_DUT.ModelBytes) ||
        flash_bytes != 64'(`G6LC_MEDIA_DUT.RawFlashBytes))
      $fatal(1, "STORAMIC_MEDIA_GEOMETRY");
    $readmemh("media.hex", `G6LC_MEDIA_DUT.i_flash.i_sram.sram);
    $display("STORAMIC_MEDIA_IMPORT v1 image=%0d flash=%0d", image_bytes, flash_bytes);
  end
end
final begin : media_export
  if ($test$plusargs("media_export") &&
      `G6LC_MEDIA_DUT.initialized_o && `G6LC_MEDIA_DUT.checkpoint_valid_o &&
      `G6LC_MEDIA_DUT.metadata_ok_o && !`G6LC_MEDIA_DUT.recovery_locked_o &&
      !`G6LC_MEDIA_DUT.busy_o && !`G6LC_MEDIA_DUT.media_hold_o &&
      `G6LC_MEDIA_DUT.flash_drained && !`G6LC_MEDIA_DUT.degraded_o) begin
    $writememh("media.part", `G6LC_MEDIA_DUT.i_flash.i_sram.sram);
    $display("STORAMIC_MEDIA_EXPORT v1 image=%0d flash=%0d generation=%0d",
             `G6LC_MEDIA_DUT.ModelBytes, `G6LC_MEDIA_DUT.RawFlashBytes,
             `G6LC_MEDIA_DUT.checkpoint_generation_o);
  end
end
// pragma translate_on
