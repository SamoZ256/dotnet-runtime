#!/usr/bin/env bash
# Source only, after scripts/common.sh: the sysroot steps of the step runners.
step_sysroot_armv6() { "$KIT/scripts/fetch-sysroot.sh" armv6; }
step_sysroot_armv7() { "$KIT/scripts/fetch-sysroot.sh" armv7; }
