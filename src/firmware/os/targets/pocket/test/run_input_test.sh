#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Builds input.c for the host: the interrupt switches are left out, the registers are plain memory. Optional: another input.c.
set -e
here=$(cd "$(dirname "$0")" && pwd); os=$here/../../..; tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
sed -z -e 's/__asm__ volatile([^;]*;/;/g' "${1:-$here/../input.c}" > "$tmp/input.c"
${CC:-cc} -O1 -Wall -Wno-unused -Wno-uninitialized -Wno-maybe-uninitialized -Wno-int-to-pointer-cast -Wno-pointer-to-int-cast -o "$tmp/t" -I"$here/.." -I"$os/hal" -I"$os/../api" "$here/input_test.c" "$tmp/input.c" "$os/hal/hid_mouse.c"
"$tmp/t"
