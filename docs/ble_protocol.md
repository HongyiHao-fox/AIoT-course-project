# NavAid Bluetooth protocol (ESP32 ⇄ iPhone)

```
ESP32 ──Bluetooth LE──▶ iPhone app ──HTTP──▶ cloud (server/app.py)
  ▲                        │                      │
  └──── short replies ◀────┴────── replies ◀──────┘
```

- **ESP32**: a sensor. It sends microphone recordings (and optionally GPS), receives short replies, and does simple things with them (beep, play a sound).
- **iPhone app** (`app/`): either navigates by itself with Google Maps (本机导航, local mode) or relays every ESP32 message to the cloud (云端导航, cloud mode). Both modes produce the same `dest` / `nav` messages. The app also runs obstacle detection (YOLO) on the video and turns route instructions and obstacle alerts into **English (en-US) speech** for the ESP32 speaker. **By default it uses the iPhone's own GPS for the position**, like Apple Maps, because a phone is much more accurate in the city than a small GPS module.
- **Cloud** (cloud mode only): speech recognition, place search, walking route.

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

When the user presses the button on the ESP32, or **Say Destination** in the app, and says where to go:

1. TX: `{"t":"audio_start","rate":16000,"bits":16,"ch":1,"bytes":146090}`
2. AUDIO: the raw recording, in pieces of up to 180 bytes, about 10 ms apart.
3. TX: `{"t":"audio_end"}`

Recording format:

- 16-bit signed little-endian PCM, mono, **16 kHz** (8 kHz also works and halves the transfer time). No WAV header: the app adds it.
- `bytes` is the total length of the recording. The app uses it to detect lost data.
- At about 15 KB/s, a 5-second recording at 16 kHz takes about 10 seconds to send. Maximum length: 2 MB.

When the app asked for the recording with `{"t":"record"}` (see [iPhone → ESP32](#iphone--esp32-rx)), the board answers first:

| Message | Meaning |
|---|---|
| `{"t":"record","state":"start","seconds":5}` | Recording started, exactly as if the button was pressed. `audio_start` follows when it is done |
| `{"t":"record","state":"busy"}` | Not recording: an emergency warning is playing |

If the board is already recording or sending a recording, it ignores the request without a reply (the recording thread owns TX). Old firmware also never replies. The app gives up after 3 seconds and enables the button again.

### Camera video (VIDEO)

The ESP32 starts streaming as soon as the iPhone connects; no start command is needed. The **iPhone** runs obstacle detection (YOLO) on each frame. This does not go through the cloud.

- Each frame is **160 × 120 RGB565, 38,400 bytes**, split over many notifications.
- Every notification starts with a **6-byte header**, three little-endian `UInt16`s: `frame_id` (wraps after 65535), `offset` of this piece inside the frame, `total` (always 38400). The rest is pixel data. Example first packet: `01 00 00 00 00 96`; the next one `01 00 AE 00 00 96` (174 bytes of pixels per 180-byte notification).
- The app starts a frame at `offset == 0` and only accepts the same `frame_id` at exactly the expected offset. A missing, repeated or out-of-order piece drops the half frame; the app waits for the next `offset == 0`.
- Pixel bytes keep the camera driver's order. The app assumes **high byte first**; if colours are swapped on a real board, turn on Settings > Swap color bytes (swap colour bytes).
- While the button recording is being sent, the ESP32 pauses video and resumes with a new frame afterwards.
- If the iPhone is still running YOLO on the previous frame, it skips the new one.

The old JPEG channel (IMAGE characteristic `D76F0B2A-…` with `img_start` / `img_end`) is no longer used; the app code for it is in `app/legacy/`.

### Other sensors (TX)

Any other message with a `"t"` field, for example `{"t":"lidar","m":3.4}`, is forwarded to the cloud. The cloud ignores these for now.

### Speech control replies (TX, protocol v2)

Only sent after the app has said `{"t":"hello","v":2}` (see [Speech priority and cancelling](#speech-priority-and-cancelling-protocol-v2)).

| Message | Meaning |
|---|---|
| `{"t":"hello","v":2}` | Reply to the app's hello: this firmware understands `speech_cancel` and the clip kind bits |
| `{"t":"speech","id":16388,"state":"play"}` | The board started playing clip `id` |
| `{"t":"speech","id":16388,"state":"done"}` | Clip `id` finished playing |
| `{"t":"speech","id":16388,"state":"drop"}` | Clip `id` was thrown away (cancelled, interrupted visual alert, or waited too long) |
| `{"t":"emergency","on":true}` | Local emergency warning started (radar / ultrasonic). Sent again with `false` when the danger is over and `/emergency_warning.wav` has finished |

## iPhone → ESP32 (RX)

| Message | Meaning |
|---|---|
| `{"t":"heard","text":"Take me to the Butler Library"}` | What speech recognition heard |
| `{"t":"dest","status":"ok","name":"Butler Library","trip":"L1"}` | The destination that was found |
| `{"t":"nav","status":"ok","trip":"L1","route":1,"step":0,"now":"Head northwest on Broadway","in_m":29,"left_m":242,"maneuver":"TURN_LEFT","next":"Turn left onto W 114th St","next_note":"Take the stairs"}` | The next instruction |
| `{"t":"nav","status":"ended","trip":"L1"}` | The user ended navigation in the app (结束导航) |
| `{"t":"hello","v":2}` | Sent once after every connection: the app speaks speech protocol v2 |
| `{"t":"record"}` | Start a destination recording, like pressing the button (app button Say Destination). Answered with `record` start / busy, see [Recording a destination](#recording-a-destination-tx--audio) |
| `{"t":"speech_cancel","ids":[3,16388]}` | Don't play these clips (already fully sent); stop them if one is playing |
| `{"t":"speech_cancel","id":16389,"sent":5642}` | The app stopped sending clip `id` after `sent` bytes (header included). The next SPEAKER byte after that belongs to the next clip |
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
| `arrived` | Within 15 m of the destination (`name`). The trip is over: no more steps or reroutes |
| `ended` | The user ended navigation |
| `no_destination` | No destination set yet |
| `waiting_for_gps` | Destination set, no GPS position yet |
| `place_not_found`, `route_not_found` | Navigation not possible |

`nav` fields:

- `trip`: one id per destination (`L1`, `L2` … in local mode, `<boot id>-<n>` from the cloud). A new destination gets a new id, so old instructions can be recognised and dropped.
- `route`: +1 every time a new route is computed for the same trip (rerouting after leaving the route).
- `step`: index of the current step in that route. `trip` + `route` + `step` identify an instruction, so the app announces each step once, even when GPS jitters around a corner, and two different left turns in a row are both announced. Older messages without these fields still work (the app then compares the text).
- `now`: the step the user is on right now. The cloud tracks progress along the route, so this changes right after each turn.
- `in_m`: meters **along the route** to the next maneuver.
- `left_m`: meters left to the destination.
- `note` (optional): a warning for the current step, for example `Take the stairs`.
- `next_note` (optional): a warning for the next step. Announce it before the turn, so the user is ready for stairs.
- `maneuver`: Google's maneuver name: `DEPART`, `STRAIGHT`, `TURN_LEFT`, `TURN_RIGHT`, `TURN_SLIGHT_LEFT`, `TURN_SLIGHT_RIGHT`, `TURN_SHARP_LEFT`, `TURN_SHARP_RIGHT`, `UTURN_LEFT`, `UTURN_RIGHT`, `RAMP_LEFT`, `RAMP_RIGHT`, `MERGE`, `FORK_LEFT`, `FORK_RIGHT`, `FERRY`, `ROUNDABOUT_LEFT`, `ROUNDABOUT_RIGHT`, `NAME_CHANGE`. We add `ARRIVE` when the next stop is the destination. Treat unknown values like `STRAIGHT`.
- `now`, `next`, `note` and `next_note` are **English (en-US)** text from Google Maps, at most 120 characters. Street and place names keep their official spelling. Keep the receive buffer at least 1 KB.
- A new route is only computed when the user is off the route (more than 25 m away, or more for poor GPS, two readings in a row). `nav` messages continue as normal after that.

## iPhone → ESP32 (SPEAKER): route speech

The app turns route instructions and obstacle alerts into speech (iOS text-to-speech, **en-US voice**) and sends the audio to the ESP32 speaker. The app decides **what** to say; the ESP32 only plays it. The same sentences are spoken on the iPhone when 也在 iPhone 上播放 is on.

- Destination found: an overview, e.g. "Route to Butler Library: 240 meters, about 3 minutes.", then the current step, e.g. "Head north on Broadway."
- One reminder about 20 m before each turn, e.g. "In 20 meters, turn left onto Broadway."
- On entering the next step, e.g. "Turn left onto Broadway." After a reroute: "Route updated. Head west on W 120th St."
- "You’ve arrived at Butler Library." once on arrival.
- Problems: "Got it. Waiting for GPS.", "Sorry, I didn’t catch that. Please say it again.", "Sorry, I couldn’t find that place. Please try again.", "Sorry, no walking route was found.", "Navigation ended."
- Obstacle alerts while navigating (YOLO on the iPhone): "Pedestrian ahead.", "Bicycle ahead.", "Car ahead." Only what the camera shows: no distance or collision claims.

The SPEAKER characteristic is **optional**: if the firmware doesn't have it, the app still connects and only speaks on the iPhone.

**Format.** Each phrase is one clip: a 12-byte header followed by raw PCM. All numbers are little-endian.

| Bytes | Field | Value |
|---|---|---|
| 0–3 | magic | ASCII `NVSP` |
| 4–5 | `id` | UInt16 clip number. Protocol v2: the high 2 bits are the kind (`0` route, `1` visual alert), the low 14 bits count up |
| 6–7 | `rate` | UInt16 sample rate, `8000` |
| 8–11 | `bytes` | UInt32 PCM length (at most 192,000 = 12 s) |
| 12… | PCM | 16-bit signed little-endian, mono |

Example header: `4E 56 53 50 07 00 40 1F 00 7D 00 00` = clip 7 (route), 8000 Hz, 32,000 bytes (2 s). Clip `0x4004` = 16388 is visual alert number 4.

The app writes the clip in pieces of the negotiated size (about 182 bytes) with **write without response**, in order. **Piece boundaries mean nothing**: the ESP32 should append every write to one byte buffer and parse it as a stream:

1. Look for `NVSP` (drop any bytes before it), read the 12-byte header.
2. Collect `bytes` more bytes of PCM.
3. Play them, e.g. with the I2S setup in `esp32_speaker_test.py` (`I2S(1, sck=42, ws=41, sd=47, mode=I2S.TX, bits=16, format=I2S.MONO, rate=rate)`), then go back to step 1. The next clip may already be arriving.

Firmware tips:

- Use `gatts_set_buffer(speaker_handle, 1024, True)` (append mode), as for RX, and copy the bytes out in the IRQ handler; do the parsing and playing in the main loop.
- **Pause video** from the first header byte until playback ends, like during recording. Speech and video share the same Bluetooth link.
- A 2-second clip is 32 KB, a 6-second clip 96 KB. The ESP32-S3's PSRAM holds this easily.
- At 8 kHz, 16-bit, the audio is 16 KB per second of speech, so a sentence takes roughly as long to send as to play. The ESP32 starts playing when the whole clip has arrived.

## Speech priority and cancelling (protocol v2)

Priority, highest first: **ESP32 local emergency warning** (`/emergency_warning.wav`) → **route instructions** → **visual alerts**.

How the two ends work together (`app/NavAid/SpeechQueue.swift`, `esp32_file/firmware/navaid/speaker_stream.py`, `drivers/speaker.py`, `nav_main.py`):

1. After connecting, the app sends `{"t":"hello","v":2}`; the firmware answers with the same message. Until that answer arrives, the app uses the old behaviour (see below).
2. **App queue.** One sentence is rendered and sent at a time. Route sentences go before visual alerts. A route sentence stops a visual alert that is being rendered or sent; the alert is sent again later if it is still valid. Every sentence knows which trip / route / step it belongs to; when that changes (new step, reroute, new destination, arrival, 结束导航) the app drops it from its queue, stops sending it, or cancels it on the board.
3. **Stopping in the middle of a clip.** The app sends `{"t":"speech_cancel","id":X,"sent":N}` on RX (write with response) and **holds back further SPEAKER writes until that RX write is acknowledged**. So the board always knows where clip X ends before bytes of the next clip arrive. The parser stops clip X at byte N and parses the next header normally.
4. **Visual alerts are only valid for 3 s after the video frame was received.** Before writing the last packet of a clip, the app checks again; an alert that expired is cut there (step 3), so the board never gets a complete clip and never plays half a word. Once a clip is complete on the board, expiry no longer cancels it; only a change of trip / route / step does.
5. **Board queue.** A route clip is queued before any visual clip that has not started. A visual clip that waits more than 2.5 s is dropped. A cancelled clip is dropped, and stopped if it is playing.
6. **Emergency.** The board stops the current clip, drops queued visual clips, keeps route clips and plays the warning. When the danger is over, route clips play again from the start (the app may have cancelled some of them meanwhile). The board reports `emergency` on/off; the iPhone voice pauses the same way.
7. **Disconnect.** The board drops everything it received on that connection. After reconnecting, the app resends route sentences that were still being sent or had not been reported `done`/`drop`, if they still apply.

**Compatibility.**

- New app, old firmware (no hello answer): the app never stops a clip in the middle and sends no `speech_cancel`. Sentences that became stale while queued on the phone are still dropped, but a clip that is already being sent is finished and played. All clips are played in arrival order.
- Old app, new firmware (no hello): the firmware treats every clip as a route clip, ignores the kind bits, plays in arrival order and sends no `speech` / `emergency` messages: the old behaviour.

## A typical session

```
ESP32                         iPhone                        cloud
  │ gps ───────────────────────▶ │ ── /api/device/message ──▶ │
  │ ◀──────────── nav: no_destination ◀──────────────────────── │
  │ audio_start, PCM…, audio_end ▶ │ ── /api/device/audio (WAV) ▶│ speech → place → route
  │ ◀── heard, dest: ok, nav: ok ◀──────────────────────────────│
  │ gps (every 1–2 s) ─────────▶ │ ─────────────────────────▶ │ new route after moving 30 m
  │ ◀──────────── nav: ok / arrived ◀───────────────────────────│
  │ ◀── SPEAKER: "Turn left onto Broadway." (en-US PCM)          │
  │                               │ 结束导航 ── nav_end ───────▶ │
  │ ◀──────────── nav: ended ◀──────────────────────────────────│
```

## Testing

Test with the real ESP32 and a real iPhone. The old simulated ESP32 (test recording and test video frame) is kept in `app/legacy/simulation/` and is no longer built into the app.

Without hardware, `app/Tests/run_tests.sh` checks the speech logic on a Mac: a GPS walk (local and cloud), YOLO alerts, priorities, cancelling and reconnecting. It records the BLE traffic and replays it through the real firmware code (`esp32_file/tests/`), which checks what the speaker would play.

The ESP32 firmware itself is in `esp32_file/`.
