#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
#
# Minimal rsync shim for testharness_proxy on hosts without rsync.
# Handles the proxy's call shapes:
#   push_tree: rsync -az --files-from=LIST [-e "ssh ..."] SRC/ HOST:DST_DIR/
#   push file: rsync -az [-r] [-e "ssh ..."] LOCAL_FILE HOST:REMOTE_FILE
#   push dir : rsync -az -r [-e "ssh ..."] LOCAL_DIR/ HOST:REMOTE_DIR/
# Implemented as tar-over-ssh (or cat-over-ssh for single files), preserving
# paths relative to SRC. Ignores --copy-dest and other rsync-only flags.
set -euo pipefail

files_from=""
remote_shell="ssh"
compress=0
srcs=()
dst=""
while [ $# -gt 0 ]; do
  case "$1" in
    --files-from=*) files_from="${1#--files-from=}"; shift ;;
    --files-from) files_from="$2"; shift 2 ;;
    -e) remote_shell="$2"; shift 2 ;;
    -z) compress=1; shift ;;
    -a|-v|-r|-l|-p|-t|-g|-o|-D|-A|-X|-H|-c) shift ;;
    --*) shift ;;            # --copy-dest=..., --delete, etc: ignore
    -*) shift ;;             # bundled short flags
    *) srcs+=("$1"); shift ;;
  esac
done

[ "${#srcs[@]}" -ge 1 ] || { echo "rsync-shim: no source" >&2; exit 2; }
src="${srcs[0]}"
if [ "${#srcs[@]}" -ge 2 ]; then dst="${srcs[1]}"; fi
[ -n "$dst" ] || { echo "rsync-shim: no destination" >&2; exit 2; }

host="${dst%%:*}"
rpath="${dst#*:}"
[ "$host" = "$rpath" ] && { echo "rsync-shim: bad dst $dst" >&2; exit 2; }

eval "set -- $remote_shell"
SSH_ARGV=()
while [ $# -gt 0 ]; do
  case "$1" in
    -o)
      case "$2" in
        *ControlPath*|*ControlMaster*|*ControlPersist*|*Control*) shift 2 ;;
        *) SSH_ARGV+=("$1" "$2"); shift 2 ;;
      esac ;;
    *) SSH_ARGV+=("$1"); shift ;;
  esac
done

rsh() { "${SSH_ARGV[@]}" "$host" "$1"; }

if [ -n "$files_from" ]; then
  rdir="${rpath%/}"; [ -n "$rdir" ] || rdir="."
  rsh "mkdir -p '$rdir'" </dev/null
  clean="$(mktemp)"
  tr -d '\r' < "$files_from" > "$clean"
  tmpd="$(mktemp -d)"
  split -l 400 "$clean" "$tmpd/part."
  for part in "$tmpd"/part.*; do
    ok=0
    for try in 1 2 3; do
      if [ "$compress" = 1 ]; then
        tar -C "$src" -T "$part" -czf - 2>/dev/null | \
          rsh "tar -C '$rdir' -xzf -" && { ok=1; break; }
      else
        tar -C "$src" -T "$part" -cf - 2>/dev/null | \
          rsh "tar -C '$rdir' -xf -" && { ok=1; break; }
      fi
      echo "rsync-shim: chunk retry $try for $part" >&2
      sleep 1
    done
    [ "$ok" = 1 ] || { echo "rsync-shim: chunk $part failed after 3 tries" >&2; rm -rf "$tmpd" "$clean"; exit 1; }
  done
  rm -rf "$tmpd" "$clean"
elif [ -f "$src" ]; then
  rdir="$(dirname "$rpath")"
  rsh "mkdir -p '$rdir'" </dev/null
  cat "$src" | rsh "cat > '$rpath'"
elif [ -d "$src" ]; then
  rdir="${rpath%/}"; [ -n "$rdir" ] || rdir="."
  rsh "mkdir -p '$rdir'" </dev/null
  if [ "$compress" = 1 ]; then
    tar -C "$src" -czf - . | rsh "tar -C '$rdir' -xzf -"
  else
    tar -C "$src" -cf - . | rsh "tar -C '$rdir' -xf -"
  fi
else
  echo "rsync-shim: source $src missing" >&2; exit 2
fi
