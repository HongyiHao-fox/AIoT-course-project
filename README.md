# NavAid: wearable navigation aid for blind users

English | [中文](README_CN.md)

AIoT course project. The user wears an ESP32, presses a button and says where to go. The system gives walking directions in Chinese and detects obstacles ahead, such as pedestrians and cars.

```
ESP32 ──Bluetooth──▶ iPhone app ──HTTP──▶ cloud server
(mic, camera,          (relay, phone GPS,     (speech recognition, Google place
 radar, speaker)        YOLO obstacles)        search, walking route, progress)
```

- **ESP32**: only a sensor. It records audio and takes photos, sends them to the iPhone over Bluetooth, and alerts the user when an instruction arrives.
- **iPhone app**: gets the position from the phone's GPS, forwards recordings and positions to the cloud, and sends the directions back to the ESP32. It runs YOLO obstacle detection on the photos itself; photos do not go to the cloud.
- **Cloud**: speech to text → find the destination → plan a walking route → give the next instruction based on the live position.

## Folders

| Folder | Contents |
|---|---|
| `app/` | iPhone app (SwiftUI, iOS 17) with a Real mode and a Test mode |
| `server/` | Cloud server (FastAPI) |
| `voice_recognized/` | Speech recognition (faster-whisper), Google place search and routes, route progress |
| `esp32_file/` | ESP32 code (MicroPython), see `esp32_file/README.md` |
| `docs/ble_protocol.md` | Bluetooth protocol between the ESP32 and the iPhone |
| `deploy/`, `Dockerfile` | Deployment to Google Cloud Run |

## Install

```bash
conda create -n AIoT python=3.10
conda activate AIoT
pip install -r requirements.txt
```

You also need a Google Maps API key with **Places API (New)** and **Routes API** enabled. Put it in `voice_recognized/api.txt`. **Never commit it to git**; share it with teammates privately.

## Run the cloud server

```bash
export GOOGLE_MAPS_API_KEY=$(cat voice_recognized/api.txt)
python server/app.py
```

- Default port: 8000. Open http://127.0.0.1:8000/docs in a browser to try each endpoint.
- To set a destination without a recording: `python server/app.py --text "Butler Library"`
- For English directions, add `--language en-US`.
- To require a device password, run `export NAV_DEVICE_TOKEN=...` first, then enter the same password in the app's settings.

## Run the iPhone app

1. Generate the YOLO model. You only need to do this once. The model is about 18 MB and is not in git.
   ```bash
   python app/export_yolo.py
   ```
2. Open `app/NavAid.xcodeproj` in Xcode, select your iPhone and press ⌘R.
3. In the app, open Settings (top right) and enter the server address:
   - Simulator: `http://127.0.0.1:8000`
   - Real iPhone: the computer's local network IP, for example `http://10.206.13.1:8000`. The phone and the computer must be on the same Wi-Fi.
4. The app needs a real ESP32 and a real iPhone. The old ESP32 simulation is kept in `app/legacy/simulation/` and is no longer built into the app. **测试模式** (Test mode) still lets you type a destination by hand.

An ESP32 can only connect to one phone at a time. To hand it to a teammate, tap **断开（让给队友用）** (disconnect, let a teammate use it) in the app.

## Tests

```bash
pytest
```

The tests use fake Google APIs, so they need no API key and cost nothing.

## Deploy to Google Cloud Run

Install gcloud and log in first, then run:

```bash
./deploy/cloudrun.sh
```

The first run creates `deploy/env.yaml` with the API key and device password. This file is not committed to git.

## Note

This is a course prototype. Do not rely on it alone to decide when to cross a street.
