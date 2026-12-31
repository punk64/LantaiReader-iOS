#!/bin/bash
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$here/../.build/archive"
cd "$here/../.build/archive"
if [[ ! -f a.xz ]]; then
    curl -fsSL https://www.libarchive.org/downloads/libarchive-3.8.9.tar.xz -o a.xz
fi
if [[ ! -f x.gz ]]; then
    curl -fsSL https://github.com/tukaani-project/xz/releases/download/v5.8.3/xz-5.8.3.tar.gz -o x.gz
fi
shasum -a 256 -c "$here/SHA256SUMS"
tar xf a.xz
tar xf x.gz
for sdk in macosx iphoneos iphonesimulator; do
    bash "$here/build.sh" "$sdk"
done
python3 "$here/fixtures.py"
