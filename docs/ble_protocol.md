# NavAid Bluetooth protocol (ESP32 ⇄ iPhone)

```
ESP32 ──Bluetooth LE──▶ iPhone app ──HTTP──▶ cloud (server/app.py)
  ▲                        │                      │
  └──── short replies ◀────┴────── replies ◀──────┘
```

- **ESP32**: a sensor. It sends microphone recordings (and optionally GPS), receives short replies, and does simple things with them (beep, play a sound).
- **iPhone app** (`app/`): a relay. It forwards every ESP32 message to the cloud and sends the cloud's replies back unchanged. It does no processing. **By default it uses the iPhone's own GPS for the position**, like Apple Maps, because a phone is much more accurate in the city than a small GPS module.
- **Cloud**: does all the work (speech recognition, place search, walking route).

## Bluetooth setup

The ESP32 is the BLE **peripheral** (GATT server). The iPhone connects to it.

| Item | UUID | Direction | Properties |
|---|---|---|---|
| Service | `ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4` | | |
| TX: JSON messages | `81E9E9B4-88EE-46F0-BB3F-BB276BBB7939` | ESP32 → iPhone | notify |
| AUDIO: recording data | `72AF6DDF-3A78-489A-8D63-D5432587E214` | ESP32 → iPhone | notify |
| VIDEO: camera frames (RGB565) | `67B1D4F3-E28C-48B6-9C13-4D96B137F470` | ESP32 → iPhone | notify |
| RX: JSON messages | `B1563454-43C7-4E07-AC64-5E5B8706901C` | iPhone → ESP32 | write, write without response |
| SPEAKER: route speech (PCM) | `1314016D-65DB-4D72-929F-119DEE8B1BEA` | iPhone → ESP32 | write without response |

- Give **each board its own name**, for example `NavAid-` plus the last 4 hex digits of the chip's MAC address (`NavAid-3F2A`). Several teammates may test near each other. Each person picks their own board once in the app ("选择设备", choose device), and from then on their iPhone only connects to that board.
- Put the **service UUID in the advertising packet**, not only in the scan response. The iPhone app can only find the device in the background by this UUID. With the Arduino BLE library, `addServiceUUID()` + `setScanResponse(true)` does this (the name then moves to the scan response).

## Message format

- Messages are **UTF-8 JSON, one message per line, ending with `\n`**.
- One BLE packet holds about 180 bytes, so a message can arrive in several pieces. **Both sides keep adding bytes until they see `\n`**, then parse the line.
- When sending, use pieces of **at most 180 bytes**, with a short pause (about 5–10 ms) between notifications. Sending faster can lose data.
- Every message has a `"t"` field (its type). **Ignore fields and types you don't know**: we will add more later.

## ESP32 → iPhone

### GPS (TX, optional)

```json
{"t":"gps","lat":40.807500,"lng":-73.962600}
```

The app only uses these messages when its 位置来源 (location source) setting is **ESP32 GPS**. With the default setting, **iPhone GPS**, it ignores them and sends the phone's position in the same format instead. The firmware can still send GPS; it does no harm.

- Send every 1–2 seconds while the GPS has a fix. The app uploads at most one position every 2 seconds.
- Use 6 decimal places. With Arduino `String(lat, 6)` or `snprintf("%.6f")`. Plain `String(lat)` keeps only 2 decimals (about 1 km error).
- **Don't send when there is no fix.** Many GPS libraries report `0,0` before they have a fix, and the cloud rejects `0,0`.

### Recording a destination (TX + AUDIO)

When the user presses the button and says where to go:

1. TX: `{"t":"audio_start","rate":16000,"bits":16,"ch":1,"bytes":146090}`
2. AUDIO: the raw recording, in pieces of up to 180 bytes, about 10 ms apart.
3. TX: `{"t":"audio_end"}`

Recording format:

- 16-bit signed little-endian PCM, mono, **16 kHz** (8 kHz also works and halves the transfer time). No WAV header: the app adds it.
- `bytes` is the total length of the recording. The app uses it to detect lost data.
- At about 15 KB/s, a 5-second recording at 16 kHz takes about 10 seconds to send. Maximum leng### Camera video (VIDEO)

The ESP32 starts streaming as soon as the iPhone connects; no start command is needed. The **iPhone** runs obstacle detection (YOLO) on each frame. This does not go through the cloud.

- Each frame is **160 × 120 RGB565, 38,400 bytes**, split over many notifications.
- Every notification starts with a **6-byte header**, three little-endian `UInt16`s: `frame_id` (wraps after 65535), `offset` of this piece inside the frame, `total` (always 38400). The rest is pixel data. Example first packet: `01 00 00 00 00 96`; the next one `01 00 AE 00 00 96` (174 bytes of pixels per 180-byte notification).
- The app starts a frame at `offset == 0` and only accepts the same `frame_id` at exactly the expected offset. A missing, repeated or out-of-order piece drops the half frame; the app waits for the next `offset == 0`.
- Pixel bytes keep the camera driver's order. The app assumes **high byte first**; if colours are swapped on a real board, turn on 设置 > 交换颜色字节 (swap colour bytes).
- While the button recording is being sent, the ESP32 pauses video and resumes with a new frame afterwards.
- If the iPhone is still running YOLO on the previous frame, it skips the new one.

The old JPEG channel (IMAGE characteristic `D76F0B2A-…` with `img_start` / `img_end`) is no longer used; the app code for it is in `app/legacy/`.

ost data.

### Other sensors (TX)

Any other message with a `"t"` field, for example `{"t":"lidar","m":3.4}`, is forwarded to the cloud. The cloud ignores these for now.

## iPhone → ESP32 (RX)

| Message | Meaning |
|---|---|
| `{"t":"heard","text":"Take me to the Butler Library"}` | What speech recognition heard |
| `{"t":"dest","status":"ok","name":"Butler Library"}` | The destination that was found |
| `{"t":"nav","status":"ok","now":"向西北方向出发","in_m":29,"left_m":242,"maneuver":"TURN_LEFT","next":"向左转，朝 W 114th St 方向","next_note":"走楼梯"}` | The next instruction |
| `{"t":"error","msg":"cloud"}` | The iPhone could not reach the cloud. It can repeat every few seconds, so don't beep for every one. |
| `{"t":"obstacles","items":[{"name":"行人","label":"person","pos":"left","area":11,"conf":94}]}` | Obstacles in the last video frame (sent after every analysed frame) |

`obstacles` fields:

- `items`: at most 3 objects, **largest first**. A larger box usually means a nearer object. An empty list means nothing was found.
- `name`: Chinese name (行人 pedestrian, 汽车 car, 公交车 bus, 自行车 bicycle, 红绿灯 traffic light, 长椅 bench …).
- `label`: English COCO class name (`person`, `car`, `bus`, `bicycle`, `traffic light`, `bench` …).
- `pos`: `left`, `center` or `right`: where the object is in the frame.
- `area`: how much of the frame the box covers, in percent (0–100).
- `conf`: how sure the detector is, in percent (0–100).

`dest` status values:

| Status | Meaning |
|---|---|
| `ok` | Destination found (`name`) |
| `waiting_for_gps` | Destination heard; the search starts when a GPS position arrives |
| `place_not_found` | No place matched (`query` = what was searched) |
| `not_understood` | No destination in the recording. Ask the user to try again. |

`nav` status values:

| Status | Meaning |
|---|---|
| `ok` | Walk `now`. In `in_m` meters, do `maneuver` / `next` |
| `arrived` | Within 15 m of the destination (`name`) |
| `no_destination` | No destination set yet |
| `waiting_for_gps` | Destination set, no GPS position yet |
| `place_not_found`, `route_not_found` | Navigation not possible |

`nav` fields:

- `now`: the step the user is on right now. The cloud tracks progress along the route, so this changes right after each turn.
- `in_m`: meters **along the route** to the next maneuver.
- `left_m`: meters left to the destination.
- `note` (optional): a warning for the current step, for example `走楼梯` (take the stairs).
- `next_note` (optional): a warning for the next step. Announce it before the turn, so the user is ready for stairs.
- `maneuver`: Google's maneuver name: `DEPART`, `STRAIGHT`, `TURN_LEFT`, `TURN_RIGHT`, `TURN_SLIGHT_LEFT`, `TURN_SLIGHT_RIGHT`, `TURN_SHARP_LEFT`, `TURN_SHARP_RIGHT`, `UTURN_LEFT`, `UTURN_RIGHT`, `RAMP_LEFT`, `RAMP_RIGHT`, `MERGE`, `FORK_LEFT`, `FORK_RIGHT`, `FERRY`, `ROUNDABOUT_LEFT`, `ROUNDABOUT_RIGHT`, `NAME_CHANGE`. We add `ARRIVE` when the next stop is the destination. Treat unknown values like `STRAIGHT`.
- `now`, `next`, `note` and `next_note` are **Chinese** text by default, at most 120 characters. The cloud can switch to English with `python server/app.py --language en-US`. In UTF-8, Chinese characters take 3 bytes each, so a message can be a few hundred bytes. Keep the receive buffer at least 1 KB.
- A new route is only computed when the user is off the route (more than 25 m away, or more for poor GPS, two readings in a row). `nav` messages continue as normal after that.

## iPhone → ESP32 (SPEAKER): route speech

The app turns route instructions into speech (iOS text-to-speech, Chinese voice) and sends the audio to the ESP32 speaker. The app decides **what** to say; the ESP32 only plays it:

- Destination found: an overview, e.g. "已找到Butler Library，全程约240米，步行约3分钟", then the first step.
- Each new step, e.g. "向西北方向出发。29米后，向左转，朝 W 114th St 方向".
- One reminder about 20 m before each turn, e.g. "前方18米，向左转，朝 W 114th St 方向".
- "已到达Butler Library" on arrival. Problems such as "没听清，请再说一次" (didn't catch that, please say it again) are spoken too.

The SPEAKER characteristic is **optional**: if the firmware doesn't have it, the app still connects and only speaks on the iPhone.

**Format.** Each phrase is one clip: a 12-byte header followed by raw PCM. All numbers are little-endian.

| Bytes | Field | Value |
|---|---|---|
| 0–3 | magic | ASCII `NVSP` |
| 4–5 | `id` | UInt16 clip number, +1 for every clip |
| 6–7 | `rate` | UInt16 sample rate, `8000` |
| 8–11 | `bytes` | UInt32 PCM length (at most 192,000 = 12 s) |
| 12… | PCM | 16-bit signed little-endian, mono |

Example header: `4E 56 53 50 07 00 40 1F 00 7D 00 00` = clip 7, 8000 Hz, 32,000 bytes (2 s).

The app writes the clip in pieces of the negotiated size (about 182 bytes) with **write without response**, in order. **Piece boundaries mean nothing**: the ESP32 should append every write to one byte buffer and parse it as a stream:

1. Look for `NVSP` (drop any bytes before it), read the 12-byte header.
2. Collect `bytes` more bytes of PCM.
3. Play them, e.g. with the I2S setup in `esp32_speaker_test.py` (`I2S(1, sck=42, ws=41, sd=47, mode=I2S.TX, bits=16, format=I2S.MONO, rate=rate)`), then go back to step 1. The next clip may already be arriving.

Firmware tips:

- Use `gatts_set_buffer(speaker_handle, 1024, True)` (append mode), as for RX, and copy the bytes out in the IRQ handler; do the parsing and playing in the main loop.
- **Pause video** from the first header byte until playback ends, like during recording. Speech and video share the same Bluetooth link.
- A 2-second clip is 32 KB, a 6-second clip 96 KB. The ESP32-S3's PSRAM holds this easily.
- At 8 kHz, 16-bit, the audio is 16 KB per second of speech, so a sentence takes roughly as long to send as to play. The ESP32 starts playing when the whole clip has arrived.

## A typical session

```
ESP32                         iPhone                        cloud
  │ gps ───────────────────────▶ │ ── /api/device/message ──▶ │
  │ ◀──────────── nav: no_destination ◀──────────────────────── │
  │ audio_start, PCM…, audio_end ▶ │ ── /api/device/audio (WAV) ▶│ speech → place → route
  │ ◀── heard, dest: ok, nav: ok ◀──────────────────────────────│
  │ gps (every 1–2 s) ─────────▶ │ ─────────────────────────▶ │ new route after moving 30 m
  │ ◀──────────── nav: ok / arrived ◀───────────────────────────│
```

## Testing without the real firmware

Open the iPhone app's **测试模式** (Test mode) and turn on **模拟 ESP32 按键和录音** (simulate ESP32 button and recording). The app then pretends to be the ESP32: it sends a test recording and a test video frame through the same code path as real Bluetooth, so you can check the whole flow without any hardware.

The ESP32 firmware itself is in `esp32_file/`.
