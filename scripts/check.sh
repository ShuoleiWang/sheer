#!/bin/bash
# Checks the engine against clips generated on the spot: does each format open, keep time, land exactly
# where a seek asked, and step one frame at a time? Prints a table and fails if anything is off.
#
#   ./scripts/check.sh              generate what is missing, build, check (about a minute; silent)
#   ./scripts/check.sh file…        check your own files instead
set -uo pipefail
cd "$(dirname "$0")/.."
command -v ffmpeg >/dev/null || { echo "ffmpeg is missing: brew install ffmpeg"; exit 1; }

echo "Building…"
swift build 2>&1 | grep -E "error:|Build complete" || { echo "build failed"; exit 1; }
if [ $# -eq 0 ]; then ./scripts/check_strings.py || exit 1; fi
if [ $# -gt 0 ]; then exec .build/debug/sheercli check "$@"; fi

M=.build/check
mkdir -p "$M"
video() { echo "testsrc2=size=$1:rate=$2:duration=${3:-6}"; }
make() { # make <name> <ffmpeg arguments…>
    local out="$M/$1"; shift
    [ -f "$out" ] && return
    ffmpeg -hide_banner -loglevel error -y "$@" "$M/tmp-$$-${out##*/}" </dev/null >/dev/null 2>&1 \
        && mv "$M/tmp-$$-${out##*/}" "$out" || echo "could not generate ${out##*/} (codec missing from this ffmpeg?)"
}
TONE=(-f lavfi -i "sine=frequency=440:sample_rate=48000:duration=6")
X264=(-c:v libx264 -preset veryfast -g 48)
PQ=(-vf "format=p010le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv")
SURROUND="[1:a]pan=5.1|c0=c0|c1=c0|c2=c0|c3=c0|c4=c0|c5=c0[a]"

echo "Generating test clips in $M…"
make h264-1080p24.mp4   -f lavfi -i "$(video 1920x1080 24)" "${TONE[@]}" "${X264[@]}" -pix_fmt yuv420p -c:a aac &
make h264-10bit.mkv     -f lavfi -i "$(video 1920x1080 24000/1001)" "${TONE[@]}" "${X264[@]}" -pix_fmt yuv420p10le -c:a libopus &
make h264-444.mkv       -f lavfi -i "$(video 1280x720 30)" "${X264[@]}" -pix_fmt yuv444p &
make hevc-4k60-hdr.mkv  -f lavfi -i "$(video 3840x2160 60)" "${TONE[@]}" -c:v hevc_videotoolbox -profile:v main10 -b:v 30M -g 120 "${PQ[@]}" -c:a aac &
wait
make av1-1080p30.mkv    -f lavfi -i "$(video 1920x1080 30)" "${TONE[@]}" -c:v libsvtav1 -preset 10 -pix_fmt yuv420p -c:a libopus &
make vp9-1080p30.webm   -f lavfi -i "$(video 1920x1080 30)" "${TONE[@]}" -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -b:v 3M -pix_fmt yuv420p -c:a libopus &
make mpeg2-576i.ts      -f lavfi -i "$(video 720x576 50)" "${TONE[@]}" -vf "interlace,setsar=16/11" -c:v mpeg2video -flags +ilme+ildct -b:v 5M -c:a mp2 &
make mpeg4.avi          -f lavfi -i "$(video 640x480 25)" "${TONE[@]}" -c:v mpeg4 -q:v 4 -c:a libmp3lame &
make prores-422.mov     -f lavfi -i "$(video 1920x1080 30)" -c:v prores_ks -profile:v 2 -pix_fmt yuv422p10le &
make ac3-5.1.mkv        -f lavfi -i "$(video 1280x720 30)" "${TONE[@]}" -filter_complex "$SURROUND" -map 0:v -map "[a]" "${X264[@]}" -pix_fmt yuv420p -c:a ac3 &
make eac3-5.1.mp4       -f lavfi -i "$(video 1280x720 30)" "${TONE[@]}" -filter_complex "$SURROUND" -map 0:v -map "[a]" "${X264[@]}" -pix_fmt yuv420p -c:a eac3 &
make audio-only.flac    "${TONE[@]}" -c:a flac &
wait
if [ ! -f "$M/dolby-vision-8.4.mov" ]; then
    clang -fobjc-arc -framework AVFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
          -framework Foundation scripts/make_dolby_vision_test.m -o .build/make_dv 2>/dev/null \
        && .build/make_dv "$M/dolby-vision-8.4.mov" 6 2>/dev/null
fi
exec .build/debug/sheercli check "$M"/*.*
