#!/usr/bin/env bash
# Source only, after scripts/common.sh. Locations shared by the M3 scripts.
M3="$WORK/m3"
M3_LINKER="$M3/linker"
M3_STUBS="$M3/stubs"

# The linker that armv6-cc runs with -fuse-ld=lld or -fuse-ld=bfd.
armv6_linker() {
  "$KIT/scripts/armv6-cc" -### -fuse-ld="$1" -pie -o /dev/null -x assembler /dev/null 2>&1 |
    sed -nE '$s/^ "([^"]+)".*/\1/p'
}
