#!/bin/bash
set -eu
export TMPDIR="$PWD/"
sdk=$1
arch=${2:-arm64}
out=$sdk
if [[ $sdk == iphonesimulator ]]; then
    if [[ $# == 1 ]]; then
        for cpu in arm64 x86_64; do
            bash "$0" "$sdk" "$cpu"
        done
        for file in a/libarchive/libarchive.a x/liblzma.a; do
            mkdir -p "$(dirname "$sdk/$file")"
            xcrun lipo -create "$sdk-arm64/$file" "$sdk-x86_64/$file" -output "$sdk/$file"
        done
        exit 0
    fi
    out="$sdk-$arch"
fi
root=$(xcrun --sdk "$sdk" --show-sdk-path)
flags=(-DCMAKE_OSX_SYSROOT="$root" -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_BUILD_TYPE=MinSizeRel -DBUILD_SHARED_LIBS=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local")
if [[ $sdk != macosx ]]; then
    flags+=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0)
else
    flags+=(-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0)
fi
cmake -S xz-5.8.3 -B "$out/x" "${flags[@]}" -DXZ_NLS=OFF -DBUILD_TESTING=OFF
cmake --build "$out/x" --target liblzma -j4
off=()
for opt in TEST TAR CAT CPIO UNZIP LIBXML2 EXPAT LZ4 ZSTD OPENSSL LIBB2 PCREPOSIX PCRE2POSIX ACL XATTR; do
    off+=("-DENABLE_$opt=OFF")
done
cmake -S libarchive-3.8.9 -B "$out/a" "${flags[@]}" "${off[@]}" \
    -DHAVE_FORK=OFF -DHAVE_VFORK=OFF -DHAVE_POSIX_SPAWNP=OFF \
    -DLIBLZMA_INCLUDE_DIR="$PWD/xz-5.8.3/src/liblzma/api" \
    -DLIBLZMA_LIBRARY="$PWD/$out/x/liblzma.a"
cmake --build "$out/a" --target archive_static -j4
