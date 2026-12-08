#!/bin/bash
# Run the app's navigation announcements, visual alerts, and speech-queue tests on a Mac (no iPhone or ESP32 required).
# Usage: activate the AIoT conda environment, or set PYTHON to an interpreter with pytest installed.
#   app/Tests/run_tests.sh
#   PYTHON=~/miniconda3/envs/AIoT/bin/python app/Tests/run_tests.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/app/NavAid"
TESTS="$ROOT/app/Tests"
TRACES="$ROOT/esp32_file/tests/traces"
PYTHON="${PYTHON:-python}"
BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT

echo "1/4 生成步行轨迹（假的 Google 地点和路线）"
"$PYTHON" "$TESTS/walk_fixture.py" "$BUILD/walk.json"

echo "2/4 编译 App 的导航、播报代码和测试"
swiftc -swift-version 5 -default-isolation MainActor \
    "$APP/NavigationCore.swift" "$APP/GoogleMaps.swift" "$APP/LocalNavigator.swift" \
    "$APP/RouteAnnouncer.swift" "$APP/SpeechQueue.swift" "$APP/ObstacleAlerter.swift" \
    "$APP/ObstacleDetector.swift" "$APP/BLEProtocol.swift" "$APP/SpeechEngine.swift" \
    "$APP/AudioRecognizer.swift" \
    "$TESTS"/*.swift -o "$BUILD/NavAidTests"

echo "3/4 运行"
mkdir -p "$BUILD/traces"
"$BUILD/NavAidTests" "$BUILD/walk.json" "$BUILD/traces"
grep -q 'testSpeech = "In 20 meters, turn left."' "$APP/TestModeView.swift" \
    && echo "  ✓ 「路线语音」默认试听句是 In 20 meters, turn left." \
    || { echo "  ✗ 「路线语音」默认试听句不对"; exit 1; }

echo "4/4 把模拟的 BLE 轨迹交给 ESP32 固件代码回放（esp32_file/tests）"
mkdir -p "$TRACES"
for trace in "$BUILD/traces"/*.jsonl; do
    gzip -nc "$trace" > "$TRACES/$(basename "$trace").gz"
done
"$PYTHON" -m pytest -q "$ROOT/esp32_file/tests"
