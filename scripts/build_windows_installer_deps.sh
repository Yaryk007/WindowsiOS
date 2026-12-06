#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Build native installer libraries and collect non-Windows resources for the iOS app.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/work/ios_installer_deps"
out="$root/ios/deps"
resources="$out/WindowsInstaller"
mkdir -p "$work" "$out/include" "$out/lib" "$resources/netkvm"
cd "$work"

fetch() {
    local name="$1" url="$2" hash="$3"
    if [[ ! -f "$name" ]] || ! printf '%s  %s\n' "$hash" "$name" | shasum -a 256 -c --status; then
        curl -fL --retry 3 "$url" -o "$name.part"
        printf '%s  %s\n' "$hash" "$name.part" | shasum -a 256 -c
        mv "$name.part" "$name"
    fi
}

sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
clang="$(xcrun --sdk iphoneos --find clang)"
target="-target arm64-apple-ios26.0 -isysroot $sdk"
jobs="$(sysctl -n hw.ncpu)"

fetch wimlib-1.14.4.tar.gz https://wimlib.net/downloads/wimlib-1.14.4.tar.gz \
    3633db2b6c8b255eb86d3bf3df3059796bd1f08e50b8c9728c7eb66662e51300
if [[ ! -s "$out/lib/libwim.a" || ! -s "$out/include/wimlib.h" ]]; then
    tar -xf wimlib-1.14.4.tar.gz
    (
        cd wimlib-1.14.4
        CC="$clang $target" CFLAGS="-O2" \
            ./configure --build="$(build-aux/config.guess)" --host=aarch64-apple-darwin \
            --enable-static --disable-shared --without-fuse --without-ntfs-3g
        make -j"$jobs" libwim.la
        cp .libs/libwim.a "$out/lib/"
        cp include/wimlib.h "$out/include/"
    )
fi
tar -xOf wimlib-1.14.4.tar.gz wimlib-1.14.4/COPYING > "$resources/wimlib-COPYING.txt"

fetch ff16.zip https://elm-chan.org/fsw/ff/arc/ff16.zip \
    99f7dc1f7e095356e4a9e3dbe29959090d8b948afe2bbc5441e52fdf4b85449e
unzip -oq ff16.zip 'source/*' -d fatfs
python3 - fatfs/source/ffconf.h <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
config = path.read_text()
settings = {
    "FF_USE_MKFS": 1,
    "FF_CODE_PAGE": 437,
    "FF_USE_LFN": 2,
    "FF_LFN_UNICODE": 2,
    "FF_MULTI_PARTITION": 1,
    "FF_FS_EXFAT": 1,
    "FF_FS_NORTC": 1,
    "FF_LBA64": 1,
}
for key, value in settings.items():
    config, count = re.subn(rf"(?m)^(#define {key}\s+)\S+", rf"\g<1>{value}", config)
    if count != 1:
        raise SystemExit(f"Could not configure {key}")
path.write_text(config)
PY
mkdir -p "$out/include/fatfs"
for file in ff ffunicode; do
    xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=26.0 -O2 \
        -c "fatfs/source/$file.c" -o "$file.o"
done
xcrun --sdk iphoneos libtool -static -o "$out/lib/libfatfs.a" ff.o ffunicode.o
cp fatfs/source/{ff.h,ffconf.h,diskio.h} "$out/include/fatfs/"
sed -n '1,20p' fatfs/source/ff.c > "$resources/FatFs-LICENSE.txt"

firmware=https://raw.githubusercontent.com/qemu/qemu/v10.2.0/pc-bios
fetch edk2-aarch64-code.fd.bz2 "$firmware/edk2-aarch64-code.fd.bz2" \
    c023444108b7a132fdebf70c4765cd2dd9af2a9ff7d001a743aaabe87c20a458
fetch edk2-arm-vars.fd.bz2 "$firmware/edk2-arm-vars.fd.bz2" \
    0011d83b5e67c691a58e3ae25a2e7fdf1d245a73d1b2b8bccb24af1a8c2e2523
bzip2 -dc edk2-aarch64-code.fd.bz2 > "$resources/code.fd"
bzip2 -dc edk2-arm-vars.fd.bz2 > "$resources/vars.fd"

fetch virtio-win-0.1.302.iso \
    https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso \
    303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d
if command -v 7zz >/dev/null; then
    packer=7zz
else
    packer=7z
fi
"$packer" e -y "-o$resources/netkvm" virtio-win-0.1.302.iso 'NetKVM/w11/ARM64/*'
for file in netkvm.inf netkvm.cat netkvm.sys; do
    test -s "$resources/netkvm/$file"
done

cp "$root/docs/licenses/EDK2.txt" "$resources/EDK2-LICENSE.txt"
python3 - "$root/ios/OnDevice/Installer/Guest" "$resources" <<'PY'
import sys
from pathlib import Path

source, output = map(Path, sys.argv[1:])
for file in source.iterdir():
    (output / file.name).write_bytes(file.read_text().replace("\n", "\r\n").encode("utf-8"))
PY
