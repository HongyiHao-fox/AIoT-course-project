# ESP32-S3 navigation firmware

| Folder | Purpose |
| --- | --- |
| [firmware/](firmware/) | The board's file system. It boots from `main.py`; the main loop for navigation and emergency warnings is in [nav_main.py](firmware/nav_main.py). |
| [firmware/drivers/](firmware/drivers/) | Drivers for the radar, ultrasonic sensors, camera, microphone and speaker. |
| [firmware/navaid/](firmware/navaid/) | NavAid BLE service, route data and speech packet parsing. |
| [firmware/risk/](firmware/risk/) | Feature calculation, risk rules, on-board inference and float32 weights. |
| [demos/](demos/) | Scripts to test single peripherals and the combined risk level on the board. |
| [host/](host/) | PyTorch reference model and local training weights for a computer. Run `python host/dual_radar.py` in `esp32_file/` and enter one JSON frame per line. `python host/compare_rules.py` compares the network with the risk rules and prints the numbers of Table 3 in the report. |

## Flash MicroPython

The board needs a MicroPython build that includes the `camera` module. The code is written for **pycameresp V20** (MicroPython 1.21.0), which reports its machine name as `CAMERA with ESP32S3`. The microphone and speaker drivers check this name, so use the same build. Standard MicroPython has no `camera` module.

1. Download [ESP32_CAMERA_S3-SPIRAM_OCT-firmware.bin](https://github.com/remibert/pycameresp/releases/download/V20/ESP32_CAMERA_S3-SPIRAM_OCT-firmware.bin) from the [V20 release](https://github.com/remibert/pycameresp/releases/tag/V20).
2. Connect the board through its USB-UART port. If flashing does not start, hold BOOT, press RESET and release BOOT.
3. Erase the board and write the firmware at address 0x0. Replace `PORT` with the board's serial port (for example COM3 or /dev/cu.usbserial-10). Erasing deletes all files on the board.

   ```bash
   pip install esptool
   python -m esptool --chip esp32s3 --port PORT erase_flash
   python -m esptool --chip esp32s3 --port PORT write_flash 0x0 ESP32_CAMERA_S3-SPIRAM_OCT-firmware.bin
   ```

4. In the Thonny REPL, `import os; os.uname()` should show release `1.21.0` and machine `CAMERA with ESP32S3`.

## Deploy to the ESP32-S3

1. In Thonny, select MicroPython (ESP32) and the board's serial port (for example COM3), then press Ctrl+C to stop the running program.
2. Open the local `firmware/` folder and upload **the files and folders inside it** to the root of the board. Keep the `drivers/`, `navaid/` and `risk/` structure. The board should have `/main.py`, `/nav_main.py` and `/risk/dual_radar_f32.bin`.
3. Check that the emergency sound `/emergency_warning.wav` is also in the root of the board (see [Emergency sound](#emergency-sound-emergency_warningwav) below). Press Ctrl+D for a soft reboot; the serial port shows whether the model was loaded.
4. To test parts separately, upload the whole `demos/` folder to `/demos/` on the board, stop the navigation program and call the demo from the REPL.

## GPIO wiring table

For the Freenove ESP32-S3 WROOM camera board used in this project. Look up pins by the GPIO number printed on the board. Input and output are from the ESP32's point of view. When you add or move a part, also update the GPIO and signal name in this table and the pin settings in the matching module.

**GPIO40 has a conflict.** Pressing the record button pulls DAT0 of the on-board SD card to ground. The project needs to keep the SD card, so before using the card slot, move the button to another pin and change `BUTTON_PIN` in [nav_main.py](firmware/nav_main.py). The boot program does not mount the SD card at the moment.

| GPIO | Part and signal | Use and on-board sharing |
| --- | --- | --- |
| GPIO0 | On-board BOOT button | Selects download mode; reserved for booting and flashing |
| GPIO1 | I2S microphone SD / DOUT | I2S0 audio data input |
| GPIO2 | LD2451 RX | ESP32 UART1 TX output; the board diagram also marks it as the IO2 LED |
| GPIO3 | HC-SR04 #1 TRIG | Trigger output; also a JTAG strapping pin at reset |
| GPIO4 | GC0308 SIOD | SCCB configuration data |
| GPIO5 | GC0308 SIOC | SCCB configuration clock |
| GPIO6 | GC0308 VSYNC | Frame sync input |
| GPIO7 | GC0308 HREF | Line valid input |
| GPIO8 | GC0308 D2 (Y4 on the board diagram) | Pixel data input |
| GPIO9 | GC0308 D1 (Y3 on the board diagram) | Pixel data input |
| GPIO10 | GC0308 D3 (Y5 on the board diagram) | Pixel data input |
| GPIO11 | GC0308 D0 (Y2 on the board diagram) | Pixel data input |
| GPIO12 | GC0308 D4 (Y6 on the board diagram) | Pixel data input |
| GPIO13 | GC0308 PCLK | Pixel clock input |
| GPIO14 | I2S microphone SCK / BCLK | I2S0 bit clock output |
| GPIO15 | GC0308 XCLK | Camera master clock output |
| GPIO16 | GC0308 D7 (Y9 on the board diagram) | Pixel data input |
| GPIO17 | GC0308 D6 (Y8 on the board diagram) | Pixel data input; the standalone radar demo also uses it as UART1 TX by default |
| GPIO18 | GC0308 D5 (Y7 on the board diagram) | Pixel data input; the standalone radar demo also uses it as UART1 RX by default |
| GPIO19 | HC-SR04 #1 ECHO | Input through a voltage divider; also connected to USB-OTG D−. Debug through the USB-UART port while measuring distance |
| GPIO20 | On-board USB-OTG D+ | Still reads high on this board when unconnected with pull-down enabled; reserved for USB |
| GPIO21 | I2S microphone WS / LRCLK | I2S0 channel select clock output |
| GPIO35, 36, 37 | PSRAM inside the module | Reserved for on-board memory |
| GPIO38 | On-board SD card CMD | SDMMC command line |
| GPIO39 | On-board SD card CLK | SDMMC clock; also MTCK of the external JTAG |
| **GPIO40** | **On-board SD card DAT0 and record button** | **Both share one signal line.** The button is an input with pull-up, low when pressed. Also MTDO of the external JTAG |
| GPIO41 | Speaker amplifier WS / LRCLK | I2S1 channel select clock output; shared with JTAG MTDI on the board diagram |
| GPIO42 | Speaker amplifier BCLK / SCK | I2S1 bit clock output; shared with JTAG MTMS on the board diagram |
| GPIO43 | On-board USB-UART bridge RX | ESP32 UART0 TX, for the serial log and Thonny |
| GPIO44 | On-board USB-UART bridge TX | ESP32 UART0 RX, for flashing and Thonny input |
| GPIO45 | HC-SR04 #2 TRIG | Trigger output; strapping pin at reset. The wiring uses a 10 kΩ pull-down |
| GPIO46 | HC-SR04 #2 ECHO | Input through a voltage divider; must be low when entering download mode |
| GPIO47 | Speaker amplifier DIN | ESP32 I2S1 DOUT, outputs speech samples |
| GPIO48 | LD2451 TX | ESP32 UART1 RX input; also connected to the on-board WS2812 data pin |

The two standard HC-SR04 sensors share 5V and GND. Each ECHO goes to its GPIO through its own voltage divider: ECHO connects through 2.2 kΩ to the divider's midpoint, and the midpoint connects through 3.3 kΩ to GND. NavAid BLE uses the chip's built-in radio and needs no pins. See the wiring in the firmware for the [camera](firmware/drivers/camera_stream.py), [microphone](firmware/drivers/microphone.py) and [ultrasonic sensors](firmware/drivers/ultrasonic.py). To check which pins are shared on the board, see the [Freenove board diagram](https://docs.freenove.com/projects/fnk0085/en/latest/fnk0085/codes/C/Preface.html) and the [notes on the two USB ports](https://docs.freenove.com/projects/fnk0085/en/latest/fnk0085/codes/C/35_USB.html).

## Demos on the board

The radar, ultrasonic, BLE, microphone and camera demos are all imported from the `demos` package. To check the risk level of both sensor types together, run this in the REPL. Press Ctrl+C to stop.

```python
from demos import sensor_risk_test
sensor_risk_test.run()
```

## Video over Bluetooth at boot

The boot program uses LD2451 RX on GPIO48, TX on GPIO2 and the record button on GPIO40. Video only needs a BLE connection.

The board combines the radar risk with both ultrasonic distances. When the level reaches emergency, it stops the speech that is playing, drops queued visual alerts and plays the local `/emergency_warning.wav` first. One continuous danger is announced once. After the danger is over and the warning has finished, route speech still in the queue is replayed from the start of the sentence; expired visual alerts are not replayed. When the current app is connected, the board also reports `{"t":"emergency","on":true/false}` over TX, so speech on the iPhone pauses too.

### Emergency sound emergency_warning.wav

The file is in the repository: [firmware/emergency_warning.wav](firmware/emergency_warning.wav), about 1.7 seconds long. To use a different sound, create a new file that meets these requirements and upload it.

| Item | Requirement |
| --- | --- |
| File name and location | `/emergency_warning.wav` in the root of the board (upload it with Thonny next to `/main.py`) |
| Content | English, for example "Danger. Stop." Do not name a direction: the radar faces backward |
| Format | 16-bit PCM WAV, 16 kHz mono recommended. The firmware accepts 8–96 kHz and 1 or 2 channels (see `read_wav_format` in `drivers/speaker.py`) |
| Length | 1–2 seconds. Route speech is paused while it plays, so a long sound delays it |

Create it on a Mac (`Samantha` is a US English voice; if it is missing, pick another with `say -v '?' | grep en_US`):

```bash
say -v Samantha -o danger.aiff "Danger. Stop."
afconvert -f WAVE -d LEI16@16000 -c 1 danger.aiff emergency_warning.wav
```

If the file is missing, the serial port prints `Failed to play the emergency sound /emergency_warning.wav`. Interrupting, pausing and resuming still work, but there is no sound during the danger. So **the board needs this file for the emergency warning to be heard**. The tests in `esp32_file/tests` create their own fake sound and do not need it.

The serial port prints the number of full frames submitted to BLE at the first frame and then every ten frames. Video pauses when the record button is pressed and continues with a new frame after the recording has been sent. If the connection drops, the unfinished frame is discarded and capture starts again after reconnecting.

## BLE interface for the app

The ESP32 advertises as `NavAid`. The phone scans for service UUID `ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4` and connects. For the UUIDs, directions and data formats of the five GATT characteristics (`VIDEO`, `TX`, `AUDIO`, `RX`, `SPEAKER`), see [BLEProtocol.swift](../app/NavAid/BLEProtocol.swift) in the app and [navaid/ble.py](firmware/navaid/ble.py) in the firmware.

### Route speech playback and delay test

Tap **Say Destination** on the NavAid main screen and say a destination. The app synthesizes the route speech with an en-US voice and sends it to the ESP32. The board pauses video when the clip header arrives and plays each sentence once it is complete. The serial port shows `Received speech #N`, `Playing speech #N` and `Finished speech #N`. Video continues after the last clip. Pressing the record button during playback stops the sound; after recording and upload, the route speech is replayed from the start of the sentence. When the connection drops, speech from the old connection is cleared.

To measure the delay for a sentence of about 6 seconds, time from `Announcing: …` in the Xcode console to the first word you hear. Six seconds of 8000 Hz, 16-bit mono speech is 96,000 bytes. If the app says that the firmware has no speaker characteristic, turn Bluetooth on the iPhone off and on and reconnect. To test the parser on a computer, run `python -c "from navaid import speaker_stream; speaker_stream.verify_parser()"` in `esp32_file/firmware/`.

### Speech priority (protocol v2)

Priority, highest first: emergency warning on the board → route instructions → visual alerts. For the handshake, `speech_cancel`, cut positions and expiry rules in the app, see [SpeechQueue.swift](../app/NavAid/SpeechQueue.swift). In the firmware they are in `navaid/speaker_stream.py`, `drivers/speaker.py`, `_dispatch` in `navaid/ble.py` and `nav_main._report_to_phone`.

Tests on a computer (need pytest):

```bash
python -m pytest -q esp32_file/tests
```

The tests use the real firmware code (`speaker_stream.py`, `drivers/speaker.py`, `navaid/ble.py`, `nav_main._report_to_phone`) and only replace the BLE interrupts, I2S and the clock. `tests/traces/` holds the BLE writes recorded by the app tests (`app/Tests/run_tests.sh`). They are replayed to check which sentences the speaker really plays, and in which order.

A recording is started by the button on the board or by **Say Destination** in the app. For recording number 1, `TX` first sends `{"t":"audio_start","id":1,"rate":16000,"bits":16,"ch":1,"bytes":160000}`, then `AUDIO` sends 5 seconds of PCM, and finally `TX` sends `{"t":"audio_end","id":1}`. LD2451 target reports are only printed on the board's serial port.

### Ultrasonic distance over TX

After connecting, the phone subscribes to `TX`. The board triggers the two HC-SR04 sensors in turn, at least 65 ms apart. About every 500 ms it reports one sensor to the phone, alternating between them, so each sensor is reported about once per second. Distance reports over BLE pause while recording and sending audio; the danger check on the board keeps running. Read bytes up to each LF to get a full JSON line, then use the messages where `t` is `ultrasonic`:

```json
{"t":"ultrasonic","id":1,"cm":23.5}
{"t":"ultrasonic","id":2,"cm":null}
```

`id` is the sensor number: sensor 1 uses TRIG GPIO3 and ECHO GPIO19, sensor 2 uses TRIG GPIO45 and ECHO GPIO46. `cm` is the distance in centimeters with one decimal. It is `null` when there is no valid distance: on a timeout, when ECHO is already high at the start, or outside the 2–400 cm range.

### VIDEO notification format

Each notification starts with a 6-byte header of three little-endian `UInt16` values: the frame id, the offset of this piece in the frame and the total frame length (38400). Pixel data follows. The receiver starts a frame at offset 0 and drops the frame if a packet is missing or out of order; see `VideoFramer` in [BLEProtocol.swift](../app/NavAid/BLEProtocol.swift). A notification is at most `min(MTU - 3, 180)` bytes, and the receiver gets the payload length by subtracting 6 from the actual length. On real hardware, use known red and blue patches to check the pixel byte order.

## I2S microphone

To test the INMP441, press Ctrl+C in Thonny to stop navigation, open [demos/inmp441.py](demos/inmp441.py) and press F5. The board needs about 1 MB of free space. Stay quiet for 2 seconds, then speak for 3 seconds when asked. The script saves both channels from the same capture and prints the RMS of the quiet and speech parts of each channel (DC offset removed, as 16-bit PCM). Download `/inmp441_left.wav` and `/inmp441_right.wav` to listen; the serial port shows the gain used for each. The raw 32-bit stereo recording is saved as `/inmp441_raw.wav`.

The microphone uses I2S0: SCK on GPIO14, WS on GPIO21 and SD on GPIO1. The navigation program records the left channel (`MIC_CHANNEL` in `nav_main.py`). The demo below records the right channel by default. Both write a 16 kHz, 16-bit mono PCM WAV.

```python
from demos import microphone
microphone.run()
```

A single test records 5 seconds of the right channel to `recording.wav`. To compare both channels, stop the navigation program in Thonny, open [demos/microphone.py](demos/microphone.py) and press F5. Speak into the microphone when asked; the right and left channels are each recorded for 5 seconds. The serial port shows the number of nonzero samples and the minimum and maximum of each recording. Download `/mic_right.wav` and `/mic_left.wav` from the board, listen to them, and set `MIC_CHANNEL` in `nav_main.py` to the channel with clear speech.

## LD2451 UART

The radar is worn on the back and faces backward. In this project the radar's TX connects to GPIO48 (board RX) and its RX to GPIO2 (board TX), with a common ground. UART1 runs at 115200 8N1. GPIO18 and 17, the defaults of the standalone demo, are used by the camera, so pass the pins below when running it with the project wiring.

```python
from demos import lidar
lidar.verify_parser()
lidar.run(rx_pin=48, tx_pin=2)
```

The first step checks frame parsing with split bytes and does not need the radar. The second step reads the real serial port: walk past the front of the radar and watch the target's angle, distance, direction, speed and alarm state. Press Ctrl+C to stop and release the UART.

## Receive a route over NavAid BLE

```python
from demos import ble
nav = ble.run()
```

Connect to `NavAid` with a BLE debugging app and write a full navigation JSON message with `status`, `destination` and `route` to the RX characteristic `B1563454-43C7-4E07-AC64-5E5B8706901C`. Example message for testing:

```json
{"status":"ok","destination":{"name":"Library"},"route":{"distance_m":120,"duration":"90s","steps":[{"instruction":"Walk straight along the sidewalk","distance_m":120}]}}
```

Encode the JSON as one line of UTF-8 and add one LF byte, `0A`, at the end. Split it into pieces no longer than the client's write limit and write them to RX in order. One JSON message can be up to 32 KiB by default. When the message is complete, the ESP32 prints the destination, total distance and step-by-step instructions on the serial port. The ESP32 only needs a BLE connection.

To test TX and AUDIO notifications, subscribe to both characteristics in the client and run the commands below on the board. TX receives JSON ending with LF. AUDIO receives 8 bytes of raw PCM: `00 00 00 10 00 00 00 F0`.

```python
ble.send_test_json(nav)
ble.send_test_pcm(nav)
```

Call `nav.close()` when finished.

## GC0308 camera

The wiring and mode follow the Freenove ESP32-S3 CAM. The camera needs the MicroPython build from [Flash MicroPython](#flash-micropython). Capture one frame first; saving it to the board is optional.

```python
from demos import rgb565
rgb565.run("frame.rgb565")
```

The serial port should show 160 × 120 and 38400 bytes. Download the RGB565 file to a computer and view it with that size and pixel format.

You can also press Ctrl+C in the REPL to leave the boot program and test sending video over BLE on its own. Run the commands below, then connect to `NavAid`. It sends 10 frames by default.

```python
from demos import rgb565
rgb565.run_upload(frame_count=10)
```

The serial port prints the number of frames submitted to BLE. Use `frame_count=None` to keep sending, and press Ctrl+C to stop.
