#!/bin/zsh -f
# SPDX-License-Identifier: GPL-2.0-or-later
set -eu
umask 077
scripts=${0:A:h}
export PS4_GNM_NO_ASYNC_SNAPSHOT=1 # with the snapshots on, the picture goes black at some camera angles
cd "$scripts/../bin/tlg-profile"
mode=${1:-}
if [[ -z "$mode" ]]; then
    print '1  Play 720p standard     2  Play 720p async     3  Compare latest logs'
    read 'mode?Choose 1, 2 or 3 (Enter compares): '
fi
case "$mode" in
    1|play) launcher=Play-720p-M4.command; export PS4_GNM_ASYNC_COMPUTE=0; log=720p/m4-play.log ;;
    2|async) launcher=Play-720p-M4-Async.command; log=720p/m4-async.log ;;
    3|report|'') launcher='' ;;
    *) print -u2 "Usage: $0 [play|async|report]"; exit 2 ;;
esac
if [[ -n "$launcher" ]]; then
    if pgrep -x m4_app >/dev/null; then print -u2 'Close the running game first.'; exit 1; fi
    if [[ -f "$log" ]]; then
        mkdir -p 720p/history
        cp -p "$log" "720p/history/$(date +%Y%m%d-%H%M%S)-${log:t}"
    fi
    print 'Play normally. Close the game window to see the report, or choose Compare in a second window.'
    "./$launcher" || print -u2 'Game exited with an error. Check the log.'
fi
logs=(720p/m4-{play,async}.log(N))
(( $#logs )) || { print 'No 720p logs found.'; exit 1; }
"$scripts/tlg-measure.pl" "${logs[@]}" | tee 720p/measurement.txt
