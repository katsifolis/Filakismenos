#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Lists what is inside the finished app, and fails if it holds anything but our three programs, texts, the
# icon and the profile, or if a program needs a library that is not from the system or a newer macOS than the
# app, if a path of this Mac is in a file, or if a licence text is missing.
# Usage: scripts/check-app.sh <path of Filakismenos.app>

set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$1/Contents"
PROGRAMS="MacOS/Filakismenos Resources/bin/ninja Resources/ps4-recomp"
MACOS="$(plutil -extract LSMinimumSystemVersion raw Info.plist)"
bad=0
problem() { echo "PROBLEM: $*" >&2; bad=1; }

echo "Inside $1:"
while read -r f; do
    f="${f#./}"
    kind="$(file -bh "$f" | head -1)"
    printf '%10d  %s  (%s)\n' "$(stat -f %z "$f")" "$f" "$kind"
    case " $PROGRAMS " in *" $f "*) continue ;; esac
    case "$kind" in
    *executable* | *script*) problem "unexpected program: $f" ;;
    *text* | "Mac OS X icon"* | "LLVM indexed profile data"*) [ ! -x "$f" ] || problem "unexpected program: $f" ;;
    *) problem "unexpected file: $f" ;;
    esac
done < <(find . ! -type d | sort)

for p in $PROGRAMS; do
    [ -x "$p" ] || { problem "missing: $p"; continue; }
    [ "$(lipo -archs "$p")" = arm64 ] || problem "$p is not a program for arm64 only"
    minos="$(vtool -show-build "$p" | awk '$1 == "minos" { print $2 }')"
    [ "$(printf '%s\n' "$minos" "$MACOS" | sort -V | tail -1)" = "$MACOS" ] || problem "$p needs macOS $minos, the app $MACOS"
    libs="$(otool -L "$p" | tail -n +2 | awk '{ print $1 }' | grep -vE '^(/usr/lib|/System/Library)/' || true)"
    [ -z "$libs" ] || problem "$p needs libraries that are not from the system:" $libs
done

paths="$(grep -rlaE -e '/(Users|Volumes)/[A-Za-z0-9]|/var/folders/' . || true; grep -rlaF -e "$REPO" . || true)"
[ -z "$paths" ] || problem "a path of this Mac is in:" $paths

for text in $(grep -oE '`[a-zA-Z0-9_.-]+\.txt`' Resources/THIRD-PARTY.md | tr -d '`'); do
    [ -s "Resources/licenses/$text" ] || problem "the licence text $text is missing"
done
exit $bad
