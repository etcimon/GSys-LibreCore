# APU FPnew latency contract

The FMA and multi-format converter here are from `core/cvfpu` revision
`572af02ec4cd0fe7437f0a95b1221b3b4bc4c4a1`, `src/fpnew_fma.sv` and
`src/fpnew_cast_multi.sv`. Only the module names are prefixed `g6lc_apu_`.
The original SHL-0.51 headers apply. Keep them separate from the CPU
implementations even when compiling both into the same SoC.

The CPU versions insert fixed stages independently of `NumPipeRegs`.
The raster issue schedule consumes zero-register results directly, including
two speculative edge casts. A mixed-latency build passes elaboration but
fails the output-state assertion during raster simulation. Other APU clients
also select their own register counts. The package, classifier, rounding,
non-compute and divide units remain shared Hyp dependencies.

This specialization preserves cycle semantics, not CPU timing closure.
Reassess the operand-to-result combinational paths before physical signoff.
