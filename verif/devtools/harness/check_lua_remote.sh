command -v lua5.4 || command -v lua5.3 || command -v lua || true
ls /opt/testharness/toolchains/lua*/bin/lua* 2>/dev/null | head || true
