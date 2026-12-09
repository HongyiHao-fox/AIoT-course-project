# NavAid: wearable navigation aid for blind users

English | [中文](README_CN.md)

AIoT course project. The user wears an ESP32, presses a button (or taps **Say Destination** in the app) and says where to go. The system gives spoken walking directions in English and warns about obstacles ahead, such as pedestrians, bicycles and cars.

```
ESP32 ──Bluetooth──▶ iPhone app ──HTTPS──▶ Google Places + Routes
(mic, camera, radar,   (iPhone GPS, speech recognition,
 ultrasonic, speaker)   navigation, YOLO, speech synthesis)
```

- **ESP32**: records the destination, streams 160×120 video, plays the speech the iPhone sends, and gives its own emergency warning when the radar or ultrasonic sensors see something very close.
- **iPhone app**: recognizes the recording with Apple's en-US speech recognition, finds the place and a walking route with Google, follows the user's progress with the iPhone GPS, detects obstacles in the ESP32 video with YOLO, and turns directions and obstacle alerts into English speech for the ESP32 speaker. Priority: ESP32 emergency > route > obstacle alerts.

## Folders

| Folder | Contents |
|---|---|
| `app/` | iPhone app (SwiftUI, iOS 17). It opens straight into Real Mode; Test Mode is under Settings. Mac tests in `app/Tests/` |
| `esp32_file/` | ESP32 code (MicroPython), see `esp32_file/README.md`. `esp32_file/host/` has the radar risk model script to run on a computer; put its `model.pth` there (not in git) |
| `docs/ble_protocol.md` | Bluetooth protocol between the ESP32 and the iPhone |
| `docs/WORKLOG.md` | Work log, test results and to-do list |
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
4. The app opens straight into Real Mode, which needs a real ESP32 and iPhone. **Test Mode** is hidden under Settings (gear icon, top right) → Test Mode. There you can type a destination by hand, use Xcode's simulated location, choose or disconnect the ESP32 and read the log. The app goes back to Real Mode when you leave it. The old ESP32 simulation is archived in `legacy/app/simulation/` and is no longer built into the app.

An ESP32 can only connect to one phone at a time. To hand it to a teammate, open Settings → Test Mode and tap **Disconnect (let a teammate use it)**.

## Microphone

The ESP32 microphone driver records mono, 16-bit PCM WAV audio. Its defaults are 16 kHz, 5 seconds, the left channel, and 2× gain. The channel and gain can be changed when calling `record_wav()` in `esp32_file/firmware/drivers/microphone.py`. See [`esp32_file/README.md`](esp32_file/README.md) for the board wiring and firmware setup.

## Tests

```bash
# Activate the AIoT environment first
app/Tests/run_tests.sh

# Or specify a Python interpreter with pytest installed
PYTHON=/path/to/python app/Tests/run_tests.sh
```

Run on a Mac with Xcode command-line tools and Python with pytest installed. The script tests the app's navigation, speech, and obstacle-alert code, generates Bluetooth traces, and replays them through the firmware code in `esp32_file/tests/`. It writes the generated traces to `esp32_file/tests/traces/`, replacing files with matching names. Tests use mock Google data, so they need no API key, iPhone, or ESP32.

## Note

This is a course prototype. Do not rely on it alone to decide when to cross a street.
