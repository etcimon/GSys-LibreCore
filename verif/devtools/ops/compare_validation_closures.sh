echo local-manifests
for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do echo ===$t; ls /opt/testharness/runs/$t/output/*.manifest* /opt/testharness/runs/$t/output/*manifest* 2>/dev/null | head -5; done
echo src-hashes
for t in hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do echo -n "$t zic="; sha256sum /opt/testharness/runs/$t/output/source/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_zicclsm.sv 2>/dev/null|cut -c1-16; echo -n " stb="; sha256sum /opt/testharness/runs/$t/output/source/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/store_buffer.sv 2>/dev/null|cut -c1-16; done
