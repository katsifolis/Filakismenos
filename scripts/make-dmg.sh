#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Builds dist/Filakismenos.app (signed ad hoc) and dist/Filakismenos-<version>.dmg from the sources.
# Usage: scripts/make-dmg.sh    NCPU=4 limits the parallel compilers.

set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
VERSION="$(plutil -extract CFBundleShortVersionString raw app/Info.plist)"
grep -q "FILAKISMENOS_VERSION \"$VERSION\"" pkg/runtime/modules/libSceVideoOut/ps4_title_label.h || { echo "The title screen shows another version than app/Info.plist." >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || echo "Warning: there are uncommitted changes, the published source would differ." >&2

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK/"
# For every macOS the app runs on, and without the paths of this Mac. No dates in the libraries: the
# player's shader cache is valid for one libspirv-cross.a only (gcn_build_id.cmake).
export MACOSX_DEPLOYMENT_TARGET=26.0 CXXFLAGS="-ffile-prefix-map=$REPO=." ZERO_AR_DATE=1
git submodule update --init --recursive
# Libraries of an earlier build may be for a newer macOS.
make -C 3rdparty/spirv-cross clean >/dev/null
make -C 3rdparty/libatrac9/C clean >/dev/null
rm -f 3rdparty/libatrac9/libatrac9.a
scripts/build.sh

APP="$REPO/dist/Filakismenos.app"
RES="$APP/Contents/Resources"
rm -rf "$REPO/dist"
mkdir -p "$APP/Contents/MacOS" "$RES/licenses"
swiftc -parse-as-library -O -target arm64-apple-macos26.0 -file-prefix-map "$REPO=." app/Filakismenos.swift -o "$APP/Contents/MacOS/Filakismenos"
strip -x "$APP/Contents/MacOS/Filakismenos"
swift app/icon.swift "$WORK/Filakismenos.iconset"
iconutil -c icns "$WORK/Filakismenos.iconset" -o "$RES/Filakismenos.icns"
cp app/Info.plist "$APP/Contents/"
cp bin/ps4-recomp patches/CUSA03627-01.00.xml app/render.profdata LICENSE THIRD-PARTY.md "$RES/"
# ninja runs the compilers on the player's Mac. It is built from a copy, with the tools of the system: with
# re2c on the PATH, configure.py would write new files into its sources.
mkdir "$RES/bin" "$WORK/ninja"
git -C 3rdparty/ninja archive HEAD | tar -x -C "$WORK/ninja"
(cd "$WORK/ninja" && PATH=/usr/bin:/bin python3 configure.py --bootstrap)
strip -S -x "$WORK/ninja/ninja"
cp "$WORK/ninja/ninja" "$RES/bin/"
cp app/licenses/*.txt "$RES/licenses/"
EXT=3rdparty/gcn-recompiler/externals
cp $EXT/sirit/LICENSE.txt "$RES/licenses/sirit.txt"
cp $EXT/sirit/externals/SPIRV-Headers/LICENSE "$RES/licenses/spirv-headers.txt"
cp $EXT/fmt/LICENSE "$RES/licenses/fmt.txt"
cp $EXT/magic_enum/LICENSE "$RES/licenses/magic_enum.txt"
cp $EXT/boost/LICENSE_1_0.txt "$RES/licenses/boost.txt"
cp 3rdparty/libatrac9/LICENSE "$RES/licenses/libatrac9.txt"
cp 3rdparty/minimp3/LICENSE "$RES/licenses/minimp3.txt"
cp vendor/golang.org/x/arch/LICENSE "$RES/licenses/x-arch.txt"
cp 3rdparty/ninja/COPYING "$RES/licenses/ninja.txt"
sed -n '/^#pragma once/q;s|^// \{0,1\}||p' 3rdparty/ninja/src/third_party/emhash/hash_table8.hpp > "$RES/licenses/emhash.txt"
sed -n '/^ \*\/$/q;s|^ \* \{0,1\}||p' 3rdparty/ninja/src/third_party/rapidhash/rapidhash.h > "$RES/licenses/rapidhash.txt"
sed -n '/The MIT License (MIT)/,/^$/s,^// *,,p' pkg/runtime/modules/libSceGnmDriver/ps4_gnm_tessellator.mm > "$RES/licenses/tessellator.txt"
cat > "$RES/SOURCE.txt" <<END
Filakismenos $VERSION
Source: https://github.com/katsifolis/Filakismenos, tag v$VERSION, commit $(git rev-parse HEAD)
with its submodules (git clone --recursive), built by scripts/make-dmg.sh.
END
chmod -R u=rwX,go=rX "$APP"
codesign --force --sign - "$RES/bin/ninja"
codesign --force --sign - "$RES/ps4-recomp"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "ninja $("$RES/bin/ninja" --version)"
scripts/check-app.sh "$APP"

mkdir "$WORK/dmg"
cp -R "$APP" "$WORK/dmg/"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "Filakismenos $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$REPO/dist/Filakismenos-$VERSION.dmg"
shasum -a 256 "$REPO/dist/Filakismenos-$VERSION.dmg"
