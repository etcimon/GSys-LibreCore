V=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux
nm -a "$V" 2>/dev/null|grep -E ' (byte_count|this_header|next_header|collected|collect|remains|symlink_buf|name_len|mode|nlink|wfile|wfile_pos|message|ino|major|minor|mtime|uid|gid|rdev|hdr_csum|csum_present|io_csum)$' | sort
