#!/bin/zsh -f
# SPDX-License-Identifier: GPL-2.0-or-later
set -euo pipefail
umask 077
scripts=${0:A:h}
# TLG_RES=720 runs compare and timeline like the 720p launcher (MetalFX to 1080p), without its FPS cap
# unless TLG_FPS_CAP=30. TLG_WINDOWS=12 plays longer (default 3 windows of 300 frames).
export TLG_RES=${TLG_RES:-1080}
[[ $TLG_RES == (720|1080) ]] || { print -u2 'TLG_RES must be 720 or 1080.'; exit 2; }
# Each run saves a startup frame followed by the two gameplay captures.
compare_frames() {
    local dir=$1 i a b
    local -a previous candidate
    previous=( "$dir"/1/shots/frame_*.png(N) )
    candidate=( "$dir"/2/shots/frame_*.png(N) )
    (( ${#previous} == 3 && ${#candidate} == 3 )) || { print -u2 'Expected two gameplay captures and a startup frame per build.'; return 1; }
    magick "$previous[2]" "$previous[3]" -alpha off -compose difference -composite \
        -format "Within previous build, mean absolute RGB difference %[fx:100*mean]%% (includes motion)\n" info:
    for i in 2 3; do
        a=$previous[i]
        b=$candidate[i]
        [[ $(magick identify -format '%wx%h ' "$a" "$b") == '1920x1080 1920x1080 ' ]] || {
            print -u2 "Unexpected capture dimensions for $a or $b"; return 1
        }
        magick "$a" "$b" -alpha off -compose difference -composite \
            -format "Capture $((i-1)) mean absolute RGB difference %[fx:100*mean]%%\n" -write info: \
            -evaluate multiply 4 "$dir/difference-$((i-1)).png"
    done
    magick montage "$previous[2]" "$candidate[2]" "$dir/difference-1.png" \
        "$previous[3]" "$candidate[3]" "$dir/difference-2.png" \
        -tile 3x2 -geometry 640x360+1+1 -background '#222222' "$dir/comparison.png"
    print "Review $dir/comparison.png before accepting a speedup. Columns show previous, candidate and 4x difference."
}
# Heavy throttling moves timings more than most optimizations, so start without pressure.
cool_down() {
    local level
    while true; do
        level=$(notifyutil -g com.apple.system.thermalpressurelevel | awk '{print $2}')
        [[ $level == <-> ]] || { print -u2 'Cannot read the thermal pressure level.'; return 1; }
        (( level )) || return 0
        print "Thermal pressure level $level. Waiting for it to clear."
        sleep 15
    done
}
if [[ ${1:-} == review ]]; then
    [[ $# == 2 && -d $2 ]] || { print -u2 "Usage: $0 review comparison_directory"; exit 2; }
    run=${2:A}
    {
        "$scripts/tlg-measure.pl" --check "$run/build-1.log" "$run/build-2.log" || exit 1
        compare_frames "$run"
    } | tee "$run/report.txt"
    exit 0
fi
builds=()
if [[ ${1:-} == compare ]]; then
    [[ $# == 3 && -x $2 && -x $3 ]] || { print -u2 "Usage: $0 compare previous_executable candidate_executable"; exit 2; }
    builds=( "${2:A}" "${3:A}" )
elif [[ ${1:-} == timeline ]]; then
    [[ $# == 2 && -x $2 ]] || { print -u2 "Usage: $0 timeline executable"; exit 2; }
    builds=( "${2:A}" )
fi
cd "$scripts/../bin/tlg-profile"
log=1080p/m4-native.log
case ${1:-play} in
    profile|shaders) log=1080p/m4-shaders.log ;;
esac
case ${1:-play} in
    play|profile|resume|compare|timeline)
        if pgrep -x 'm4(_profile)?_app' >/dev/null; then print -u2 'Close the running game first.'; exit 1; fi
        if (( ! ${#builds} )) && [[ -f "$log" ]]; then
            mkdir -p 1080p/history
            cp -p "$log" "1080p/history/$(date +%Y%m%d-%H%M%S)-${log:t}"
        fi
        export HOME="$PWD/home" CFFIXED_USER_HOME="$PWD/home" TMPDIR="$PWD/tmp/" XDG_CACHE_HOME="$PWD/cache"
        export PS4RECOMP_CACHE_DIR="$PWD/cache/PS4Recomp-M4" PS4RECOMP_DATA_DIR="$PWD/data" PS4_SAVEDATA_DIR="$PWD/data/saves"
        export PS4_APP_DIR="${TLG_GAME_DIR:?Set TLG_GAME_DIR to the folder of your own dumped game}"
        export PS4_PRO=${TLG_PRO:-1} PS4_GNM_METAL=4 PS4_GNM_ASYNC_COMPUTE=0 PS4_UPSCALE=off
        # A cold cache can skip one-time shadow draws while pipelines compile.
        export PS4_GNM_SYNC_COMPILE=1
        export PS4_GNM_COMPUTE_AT_SIGNAL=1 # image effects start when the game signals them, not after all shadow maps
        export PS4_GNM_NO_ASYNC_SNAPSHOT=1 # with the snapshots on, the picture goes black at some camera angles
        unset PS4_UPSCALE_FACTOR
        app=1080p/m4_app
        if (( ${#builds} )) || [[ ${1:-play} == resume ]]; then
            unset PS4_PAD_AUTOPRESS PS4_PAD_SCRIPT PS4_GNM_SHADER_TIMES PS4_GNM_ENCODER_TIMES PS4_GNM_LABELS
            run=$(mktemp -d "$PWD/1080p/$1-XXXXXX")
            print "Automatic Continue. Leave the controls neutral until gameplay. Files in $run"
            export PS4_PAD_CTL="$run/pad"
        fi
        if (( ${#builds} )); then
            export PS4_PAD_BACKGROUND=1 PS4_NO_DIALOGS=1 PS4_SCREENSHOT_EVERY=1000000
            unset PS4_SCREENSHOT_EVERY_SEC
            export PS4_FPS_CAP=${TLG_FPS_CAP:-}
            (( TLG_RES == 720 )) && export PS4_UPSCALE=metalfx PS4_UPSCALE_FACTOR=1.5
            for ((i=1; i<=${#builds}; ++i)); do
                dir="$run/$i"
                mkdir -p "$dir/shots"
                cp -c "${builds[i]}" "$dir/m4_app"
                ln -s "$PWD/${TLG_RES}p/guest_image.bin" "$dir/guest_image.bin"
                cp -Rc "$PWD/data" "$dir/data"
                cp -Rc "$PWD/cache/PS4Recomp-M4" "$dir/cache"
                shasum -a 256 "$dir/m4_app" "${builds[i]}" >"$dir/build.sha"
            done
            if [[ $1 == compare ]]; then
                diff -rq "$run/1/data/saves" "$run/2/data/saves"
            else
                export PS4_GNM_TIMELINE="$run/timeline.txt"
            fi
            for ((i=1; i<=${#builds}; ++i)); do
                dir="$run/$i"
                export PS4RECOMP_CACHE_DIR="$dir/cache" PS4RECOMP_DATA_DIR="$dir/data" PS4_SAVEDATA_DIR="$dir/data/saves"
                export PS4_PAD_CTL="$dir/pad" PS4_SCREENSHOT_DIR="$dir/shots"
                log="$run/build-$i.log"
                : > "$log"
                cool_down
                "$dir/m4_app" >"$log" 2>&1 &
                pid=$!
                perl "$scripts/tlg-continue.pl" compare "$pid" "$log" || {
                    kill -TERM "$pid" 2>/dev/null || true
                    wait "$pid" || true
                    exit 1
                }
                wait "$pid"
            done
            if [[ $1 == timeline ]]; then
                "$scripts/tlg-measure.pl" --check "$log"
                perl "$scripts/tlg-timeline.pl" "$run/timeline.txt" "$log" | tee "$run/report.txt"
                exit 0
            fi
            exec "$scripts/tlg-1080p.command" review "$run"
        fi
        if [[ ${1:-play} == profile ]]; then
            app=1080p/m4_profile_app
            unset PS4_GNM_LABELS PS4_GNM_ENCODER_TIMES
            export PS4_GNM_SHADER_TIMES=1
            print 'Profiling GPU dispatches. Timing overhead affects FPS. Run scripts/tlg-1080p.command shaders to see the ranking during play.'
        fi
        print 'Native 1080p, MetalFX off. Close the game window for the performance report.'
        if [[ ${1:-play} == resume ]]; then
            : > "$log"
            "$PWD/$app" >"$log" 2>&1 &
            pid=$!
            perl "$scripts/tlg-continue.pl" resume "$pid" "$log"
            wait "$pid"
        else
            "$PWD/$app" >"$log" 2>&1 || { print -u2 "Game exited with an error. Check $log"; exit 1; }
        fi
        ;;
    report|shaders) ;;
    *) print -u2 "Usage: $0 [play|resume|report|profile|shaders|compare previous candidate|timeline executable|review directory]"; exit 2 ;;
esac
[[ -s "$log" ]] || { print -u2 "No data yet in $log"; exit 1; }
if ! grep -q 'MetalFX upscaling off' "$log" || ! grep -q 'present #.*(1920x1080 ' "$log"; then
    print -u2 'Native 1080p with MetalFX off could not be confirmed in the log.'
    exit 1
fi
if [[ $log == 1080p/m4-shaders.log ]]; then
    awk '
        /^\[gnm-draw\] perf: .*over last 300 presents/ { frames+=300 }
        /^\[gnm-cs\] [0-9]+ presents,/ { header=$0; rows=""; count=0 }
        /^\[gnm-cs\].* us\/call CS / && ++count <= 10 { rows=rows $0 "\n" }
        /compute encoders, [0-9.]+ dispatches,/ && header {
            sub(/^.*compute encoders, /, "")
            if ($1 >= 500 && rows) report="Frames " (frames-299) "-" frames "\n" header "\n" rows
            header=""
        }
        END { if (report) printf "%s", report
              else print "No complete gameplay GPU sample yet. Wait for 300 gameplay frames." }
    ' "$log"
else
    "$scripts/tlg-measure.pl" "$log" | tee 1080p/measurement.txt
fi
