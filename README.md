# NavAid: wearable navigation aid for blind users

English | [中文](README_CN.md)

AIoT course project. The user wears an ESP32, presses a button (or taps **Say Destination** in the app) and says where to go. The system gives spoken walking directions in English and warns about obstacles ahead, such as pedestrians, bicycles and cars.

```
ESP32 ──Bluetooth──▶ iPhone app ──HTTPS──▶ Google Places + Routes
(mic, camera, radar,   (iPhone GPS, speech recognition,
 ultrasonic, speaker)   navigation, YOLO, speech synthesis)
```

- **ESP32**: records the destination, streams 160×120 video, plays the speech the iPhone sends, and gives its own emergency warning when the radar or ultrasonic sensors see something very close.
- **iPhone app**: recognizes the recording on the phone (Apple Speech, en-US), finds the place and a walking route with Google, follows the user's progress with the iPhone GPS, detects obstacles in the ESP32 video with YOLO, and turns directions and obstacle alerts into English speech for the ESP32 speaker. Priority: ESP32 emergency > route > obstacle alerts.

## Folders

| Folder | Contents |
|---|---|
| `app/` | iPhone app (SwiftUI, iOS 17) with a Real Mode and a Test Mode; Mac tests in `app/Tests/` |
| `esp32_file/` | ESP32 code (MicroPython), see `esp32_file/README.md` |
| `docs/ble_protocol.md` | Bluetooth protocol between the ESP32 and the iPhone |
| `docs/WORKLOG.md` | Work log, test results and to-do list |
| `rader_data/` | Radar risk model script and weights (run on a computer) |
| `legacy/cloud/` | The old cloud server (FastAPI, faster-whisper, Cloud Run). No longer used |

## Install

```bash
conda create -n AIoT python=3.10
conda activate AIoT
pip install -r requirements.txt
```

You also need a Google Maps API key with **Places API (New)** and **Routes API** enabled. Enter it in the app's Settings; it is stored only on the phone. **Never commit it to git**; share it with teammates privately.

## Run the iPhone app

1. Generate the YOLO model. You only need to do this once. The model is about 18 MB and is not in git.
   ```bash
   python app/export_yolo.py
   ```
2. Open `app/NavAid.xcodeproj` in Xcode, select your iPhone and press ⌘R.
3. In the app, open Settings (top right) and enter the Google API key.
4. The app needs a real ESP32 and a real iPhone. The old ESP32 simulation is kept in `app/legacy/simulation/` and is no longer built into the app. **Test Mode** also lets you type a destination by hand.

An ESP32 can only connect to one phone at a time. To hand it to a teammate, tap **Disconnect (let a teammate use it)** in the app.

## Tests

```bash
PYTHON=$(which python) app/Tests/run_tests.sh
```

This runs the app's navigation, speech and obstacle-alert tests on a Mac, then replays the recorded Bluetooth traffic through the real firmware code (`esp32_file/tests/`). The tests use fake Google data, so they need no API key, no iPhone and no ESP32.

## Note

This is a course prototype. Do not rely on it alone to decide when to cross a street.
