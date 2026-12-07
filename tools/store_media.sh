#!/bin/bash
# The App Store screenshots and app preview, made from the app (store/metadata.md, "Screenshots and app preview").
#   tools/store_media.sh <simulator udid> <output folder> [--preview-only]
# The simulator should be a 6.9-inch iPhone (1320 x 2868). Writes the candidate screenshots (c-*.png), the captioned ones (1-*.png to 8-*.png) and preview.mp4
# (886 x 1920, 30 fps, H.264, a silent stereo AAC track, 15 to 30 seconds). Every run is the debug demo with sending faked: no broker is contacted.
set -euo pipefail
udid="$1"; out="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
mkdir -p "$out"
cd "$(dirname "$0")/.."
dd=.build/store-dd
xcrun simctl status_bar "$udid" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 --cellularMode active --cellularBars 4 \
  --batteryState charged --batteryLevel 100 --operatorName ''
xcrun simctl ui "$udid" appearance light
run() { TEST_RUNNER_STORE_MEDIA_DIR="$out" xcodebuild test -project OptOutKit.xcodeproj -scheme OptOutKit -destination "id=$udid" -derivedDataPath "$dd" \
  -only-testing:"OptOutKitUITests/StoreMediaUITests/$1" 2>&1 | grep -E 'error:|Executed' | tail -2; }
if [ "${3:-}" != "--preview-only" ]; then
  run testStoreFirstScreen
  run testStoreScreenshots
  # The picked screens, each under its caption (store/metadata.md, "Screenshot captions").
  swift tools/store_frames.swift "$out" "$out"
fi

# The preview: the test waits on the automatic opt-out page (preview-ready) until the recording has started (preview-go), and the recording stops when the
# test marks the end (preview-end), so nothing needs cutting.
rm -f "$out"/preview-ready.txt "$out"/preview-go.txt "$out"/preview-end.txt
raw="$out/preview-raw.mov"
run testStorePreview & test=$!
until [ -f "$out/preview-ready.txt" ]; do sleep 0.2; done
xcrun simctl io "$udid" recordVideo --codec h264 --force "$raw" 2>"$out/recorder.log" & rec=$!
until grep -q 'Recording started' "$out/recorder.log"; do sleep 0.1; done
sleep 0.5; touch "$out/preview-go.txt"
until [ -f "$out/preview-end.txt" ]; do sleep 0.2; done
sleep 0.5; kill -INT $rec; wait $rec || true
wait $test
len=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$raw")
# Longer than 29 seconds: played faster to fit.
speed=$(python3 -c "print(max(1.0, $len / 29.0))")
ffmpeg -loglevel error -y -i "$raw" -f lavfi -i anullsrc=channel_layout=stereo:sample_rate=44100 \
  -filter:v "setpts=PTS/$speed,fps=30,scale=886:-2,crop=886:1920" -map 0:v -map 1:a -shortest \
  -c:v libx264 -profile:v high -level 4.0 -pix_fmt yuv420p -b:v 10M -c:a aac -b:a 256k "$out/preview.mp4"
ffprobe -v error -show_entries stream=codec_name,width,height,r_frame_rate,channels -show_entries format=duration -of compact "$out/preview.mp4"
