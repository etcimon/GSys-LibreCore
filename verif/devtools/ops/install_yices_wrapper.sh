cd /opt/testharness/toolchains/formal
chmod +x bin/yices-bin
ln -sf libpoly.so.0.2.0 lib/libpoly.so.0
cat > bin/yices <<'EOF'
#!/bin/sh
export LD_LIBRARY_PATH=/opt/testharness/toolchains/formal/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
exec /opt/testharness/toolchains/formal/bin/yices-bin "$@"
EOF
chmod +x bin/yices
bin/yices --version 2>&1 | head -2 || true
