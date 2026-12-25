#!/usr/bin/env bash
# Links the NativeAOT framework native libraries (NATIVE_DIR, the runtime pack's native
# directory) and the runtime's minipal (AOTSDK_DIR) into the C harness in m1/libs the way
# a NativeAOT app links them, and runs it under QEMU against the shared libraries of the
# sysroot. Prints one PASS or FAIL line per check; output goes to $WORK/libs-native/PROFILE.
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 3 ]] || die "Usage: [ROOTFS_DIR=sysroot] libs-native-harness.sh armv6|armv7 NATIVE_DIR AOTSDK_DIR"
profile="$1" native="$2" sdk="$3"
# The code generation flags of the runtime build for the profile (eng/native, eng/common/cross).
case "$profile" in
  armv6) arch=(-march=armv6zk -mcpu=arm1176jzf-s -mfpu=vfp -mfloat-abi=hard -marm);;
  armv7) arch=(-mthumb -march=armv7-a -mfpu=vfpv3 -mfloat-abi=hard);;
  *) die "Unknown profile: $profile";;
esac
export ROOTFS_DIR="${ROOTFS_DIR:-$WORK/sysroots/$profile}"
check_rootfs "$ROOTFS_DIR" "$profile"
multiarch="$ROOTFS_DIR/usr/lib/arm-linux-gnueabihf"

# The order of Microsoft.NETCore.Native.Unix.targets: the framework libraries, the
# runtime's minipal that System.Native depends on, then the compression libraries.
libs=(
  "$native"/lib{System.Native,System.Globalization.Native,System.IO.Compression.Native}.a
  "$native"/lib{System.Net.Security.Native,System.Security.Cryptography.Native.OpenSsl}.a
  "$sdk/libaotminipal.a"
  "$native"/lib{z,brotlienc,brotlidec,brotlicommon,zstd}.a
)
for f in "${libs[@]}"; do
  [[ -f "$f" ]] || die "Missing $f"
done

out="$WORK/libs-native/$profile"
rm -rf "$out"
mkdir -p "$out/certificate" "$out/gen" "$out/obj" "$out/tmp"

openssl_log="$out/certificate/openssl.log"
run_openssl() { openssl "$@" >> "$openssl_log" 2>&1 || die "openssl $1 failed; see $openssl_log"; }
# A self-signed certificate valid in 2030, so that a libssl with 32-bit time_t can be
# given times before, within and after its validity period.
cat > "$out/certificate/ca.cnf" <<EOF
[ca]
default_ca = harness
[harness]
database = $out/certificate/index.txt
new_certs_dir = $out/certificate
serial = $out/certificate/serial
default_md = sha256
policy = policy
[policy]
commonName = supplied
EOF
: > "$out/certificate/index.txt"
run_openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=libs-native-harness \
  -keyout "$out/certificate/key.pem" -out "$out/certificate/request.pem"
run_openssl ca -batch -config "$out/certificate/ca.cnf" -selfsign -create_serial -notext \
  -keyfile "$out/certificate/key.pem" -in "$out/certificate/request.pem" \
  -startdate 20300101000000Z -enddate 20310101000000Z -out "$out/certificate/certificate.pem"
run_openssl x509 -in "$out/certificate/certificate.pem" -outform DER -out "$out/certificate/certificate.der"
epoch() {
  date -u -d "$(openssl x509 -in "$out/certificate/certificate.pem" -noout "-$1" | cut -d= -f2)" +%s
}
{
  echo "#define CertificateNotBefore $(epoch startdate)LL"
  echo "#define CertificateNotAfter $(epoch enddate)LL"
  echo 'static const uint8_t g_certificate[] = {'
  od -An -v -tx1 "$out/certificate/certificate.der" | sed -E 's/ ([0-9a-f]{2})/0x\1,/g'
  echo '};'
} > "$out/gen/certificate.h"

target=(--target=arm-linux-gnueabihf "${arch[@]}" --sysroot="$ROOTFS_DIR")
for source in "$KIT"/m1/libs/*.c; do
  clang "${target[@]}" -D_FILE_OFFSET_BITS=64 -D_TIME_BITS=64 -std=gnu11 -O2 -g -fPIE -Wall -Wextra -Werror \
    -I"$out/gen" -c "$source" -o "$out/obj/$(basename "$source" .c).o"
done
if [[ "$profile" == armv6 ]]; then
  # lld picks its thunk encodings from the attributes of all inputs, so a single ARMv7
  # member can put ARMv7 code into the executable.
  bad="$(armv6_attribute_violations "$out"/obj/*.o "${libs[@]}" | sort -u)"
  [[ -z "$bad" ]] || die "Link inputs built for a newer architecture than ARMv6:"$'\n'"$bad"
fi
clang "${target[@]}" -fuse-ld=lld "$out"/obj/*.o "${libs[@]}" -Wl,--build-id=sha1 -Wl,--as-needed -pthread \
  -ldl -lrt -lm -pie -Wl,-pie -Wl,-z,relro -Wl,-z,now -Wl,--eh-frame-hdr -Wl,--icf=all -o "$out/libs-native-harness"

# The expectations that depend on the sysroot: the newest ICU, which the globalization
# shim finds first, and whether libcrypto has a 64-bit time_t, in which case its
# OPENSSL_gmtime (the shim's probe) calls the time64 variant of gmtime_r.
icu="$(find "$multiarch" -maxdepth 1 -name 'libicuuc.so.*' | sed -nE 's/.*\.so\.([0-9]+)$/\1/p' | sort -n | tail -1)"
[[ -n "$icu" ]] || die "No ICU in $multiarch"
[[ -f "$multiarch/libcrypto.so.3" ]] || die "No OpenSSL 3 in $multiarch"
imports="$(arm-linux-gnueabihf-nm -D --undefined-only "$multiarch/libcrypto.so.3")"
ssl_time_bits=32
if grep -q ' __gmtime64_r@' <<<"$imports"; then
  ssl_time_bits=64
fi

ARM_PROFILE="$profile" "$KIT/scripts/test-target.sh" "$out/libs-native-harness" "$out/tmp" "$icu" "$ssl_time_bits" \
  | tee "$out/result.txt" || die "libs-native harness failed; see $out/result.txt"
