# NavAid: wearable navigation aid for blind users

AIoT course project. The user wears an ESP32, presses a button (or taps **Say Destination** in the app) and says where to go. The system gives spoken walking directions in English and warns about obstacles ahead, such as pedestrians, bicycles and cars.

```
ESP32 ──Bluetooth──▶ iPhone app ──HTTPS──▶ Google Places + Routes
(mic, camera, radar,   (iPhone GPS, speech recognition,
 ultrasonic, speaker)   navigation, YOLO, speech synthesis)
```

- **ESP32**: records the destination, streams 160×120 video, plays the speech the iPhone sends, and gives its own emergency warning when the rear-facing radar detects a dangerous target behind the user or an ultrasonic sensor measures 50 cm or less.
- **iPhone app**: recognizes the recording with Apple's en-US speech recognition, finds the place and a walking route with Google, follows the user's progress with the iPhone GPS, detects obstacles in the ESP32 video with YOLO, and turns directions and obstacle alerts into English speech for the ESP32 speaker. Priority: ESP32 emergency > route > obstacle alerts.

Team 35:

- Hongyi Hao (hh3224): iPhone app and hardware-software integration
- Ruize Zhang (rz2818): neural network training for emergency detection
- Xiyang Ling (xl3691): hardware

Demo video: <https://www.youtube.com/watch?v=8vr1VYLeUBI>. Code: <https://github.com/zrz20040203-droid/AIoT-course-project>.

## Where to find things

- **Report:** open `project_website/index.html` in a browser.
- **Designs:** system architecture in `project_website/images/architecture.png`; risk network in `project_website/images/risk_network.png`; pin-by-pin wiring and the Bluetooth interface in [`esp32_file/README.md`](esp32_file/README.md).
- **Code:** the folders below.

| Folder | Contents |
|---|---|
| `app/` | iPhone app (SwiftUI, iOS 17). Mac tests in `app/Tests/` |
| `esp32_file/` | ESP32 code (MicroPython), see `esp32_file/README.md`. `esp32_file/host/` has the trained radar risk model and the scripts to run it on a computer and compare it with the risk rules; its `model.pth` is in the submission zip but not in git. The board does not need this folder |
| `project_website/` | Final report website |

## Hardware

- Freenove ESP32-S3 WROOM camera board with a GC0308 camera
- INMP441 I2S microphone
- I2S amplifier and speaker
- HLK-LD2451 radar, worn on the back and facing backward
- 2 × HC-SR04 ultrasonic sensors, with a 2.2 kΩ + 3.3 kΩ voltage divider on each ECHO pin and a 10 kΩ pull-down on the second TRIG pin
- Push button
- iPhone with iOS 17 or later, and a Mac with Xcode (we used Xcode 27.3)

## Set up from scratch

1. Wire the parts using the [GPIO wiring table](esp32_file/README.md#gpio-wiring-table).
2. Flash MicroPython and upload our code to the board: [Flash MicroPython](esp32_file/README.md#flash-micropython), then [Deploy to the ESP32-S3](esp32_file/README.md#deploy-to-the-esp32-s3).
3. Install the Python tools and get a Google key (see [Install](#install)).
4. Build the app and enter the key (see [Run the iPhone app](#run-the-iphone-app)).
5. Power the board and open the app. When it has connected, tap **Say Destination**, wait for the recording to start and say, for example, "Take me to Butler Library". Try it outdoors, because the route starts from the iPhone's GPS position.

To check the code without any hardware, go to [Tests](#tests).

## Install

```bash
conda create -n AIoT python=3.10
conda activate AIoT
pip install -r requirements.txt
```

You also need a Google Maps API key from a Google Cloud project with billing turned on and with **Places API (New)** and **Routes API** enabled. Enter it in the app's Settings; it is stored only on the phone. **Never commit it to git**; share it with teammates privately.

## Run the iPhone app

1. Generate the YOLO model. Skip this step if `app/NavAid/yolo26s.mlpackage` is already there: it is in the submission zip, but not in git because it is about 18 MB.
   ```bash
   python app/export_yolo.py
   ```
2. Open `app/NavAid.xcodeproj` in Xcode. Under **Signing & Capabilities**, choose your own team and change the bundle identifier to one of your own. Select your iPhone and press ⌘R. Allow Bluetooth, location and speech recognition when the app asks.
3. In the app, open Settings (top right) and enter the Google API key.
4. The main screen has two large buttons: **Reconnect** (top half) and **Say Destination** (bottom half). It needs a real ESP32 and iPhone; simulated locations are not accepted. Settings (gear icon, top right) also has the location status, **End Navigation**, and the buttons to choose or disconnect the ESP32. The app's log is printed to the Xcode console.

An ESP32 can only connect to one phone at a time. To hand it to a teammate, open Settings and tap **Disconnect (let a teammate use it)**.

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

To reproduce the comparison of the risk network with the risk rules (Table 3 in the report), run this command. It needs `esp32_file/host/model.pth`.

```bash
python esp32_file/host/compare_rules.py
```

## Note

This is a course prototype. Do not rely on it alone to decide when to cross a street.
