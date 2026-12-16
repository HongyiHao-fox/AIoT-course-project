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

echo "1/4 Generate the walk (fake Google place and route)"
"$PYTHON" "$TESTS/walk_fixture.py" "$BUILD/walk.json"

echo "2/4 Compile the app's navigation and speech code with the tests"
swiftc -swift-version 5 -default-isolation MainActor \
    "$APP/NavigationCore.swift" "$APP/GoogleMaps.swift" "$APP/LocalNavigator.swift" \
    "$APP/RouteAnnouncer.swift" "$APP/SpeechQueue.swift" "$APP/ObstacleAlerter.swift" \
    "$APP/ObstacleDetector.swift" "$APP/BLEProtocol.swift" "$APP/SpeechEngine.swift" \
    "$APP/AudioRecognizer.swift" \
    "$TESTS"/*.swift -o "$BUILD/NavAidTests"

echo "3/4 Run"
mkdir -p "$BUILD/traces"
"$BUILD/NavAidTests" "$BUILD/walk.json" "$BUILD/traces"

echo "4/4 Replay the simulated BLE traces through the ESP32 firmware code (esp32_file/tests)"
mkdir -p "$TRACES"
for trace in "$BUILD/traces"/*.jsonl; do
    gzip -nc "$trace" > "$TRACES/$(basename "$trace").gz"
done
"$PYTHON" -m pytest -q "$ROOT/esp32_file/tests"
