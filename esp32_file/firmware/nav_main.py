"""ESP32-S3 startup entry point. Sends images, recordings, and ultrasonic distances over NavAid BLE and polls LD2451."""

import os
import time

from drivers.camera_stream import BLEVideoStream
from drivers.lidar import LidarParser, open_uart, read_reports
from drivers.microphone import RATE, record_wav
from drivers.speaker import RouteSpeaker, wav_playback
from drivers.ultrasonic import MIN_INTERVAL_MS, open_sensors, read_distance_cm
from navaid.ble import CHUNK_DELAY_MS, NavAidBLE
from risk.inference import MAX_AGE_MS, MODEL_WEIGHTS_PATH, load_layers, radar_levels, ultrasonic_level
from risk.rules import classify_scene

LIDAR_RX_PIN = 48
LIDAR_TX_PIN = 2
BUTTON_PIN = 40
BUTTON_DEBOUNCE_MS = 35
RECORD_SECONDS = 5
MIC_CHANNEL = "left"
WAV_PATH = "/recording.wav"
ULTRASONIC_INTERVAL_MS = 500  # BLE continues reporting one sensor every 500 ms, alternating between them.
VIDEO_CHUNKS_PER_LOOP = 2
DISTANCE_TX_GUARD_MS = 30  # Stop submitting video packets before a range update is due so the BLE transmit queue can drain.
EMERGENCY_WAV_PATH = "/emergency_warning.wav"
NEAR_CM = 50
CAUTION_CM = 80


def _measure_distance(sensor_id, pins):
    try:
        distance, _ = read_distance_cm(*pins)
        return distance
    except OSError as error:
        print("Ultrasonic read failed", sensor_id, error)
        return None


def _send_recording(nav, request_id, session, should_stop):
    pcm_bytes = RATE * RECORD_SECONDS * 2
    if os.stat(WAV_PATH)[6] != 44 + pcm_bytes:
        raise OSError("Unexpected recording file length")
    with open(WAV_PATH, "rb") as wav:
        wav.seek(44)          # Fixed PCM WAV header written by record_wav().
        nav.send_json({
            "t": "audio_start", "id": request_id, "rate": RATE, "bits": 16,
            "ch": 1, "bytes": pcm_bytes,
        }, session=session)
        remaining = pcm_bytes
        while remaining and not should_stop():
            chunk = wav.read(min(1024, remaining))
            if not chunk:
                raise OSError("Incomplete recording file")
            nav.send_pcm(chunk, session=session)
            remaining -= len(chunk)
        if not should_stop():
            nav.send_json({"t": "audio_end", "id": request_id}, session=session)
            print("Recording sent to the phone, waiting for the route")


def _record_and_send(nav, request_id, session, source, recording_interrupted, should_stop):
    def on_ready():
        if source == "app":
            nav.send_json({"t": "record", "state": "start", "seconds": RECORD_SECONDS},
                          session=session)
        print("Recording started. Say your destination")

    record_wav(WAV_PATH, seconds=RECORD_SECONDS, channel=MIC_CHANNEL,
               should_stop=recording_interrupted, on_ready=on_ready)
    if not recording_interrupted():
        _send_recording(nav, request_id, session, should_stop)


def _want_recording(nav, pressed, audio_running, emergency_busy):
    """Return the recording trigger source so the app can be notified when warmup finishes."""
    requested = nav.record_pending
    nav.record_pending = False
    # The audio thread owns TX while recording or sending audio, so it cannot reply; the app reports the timeout.
    if not (pressed or requested) or audio_running:
        return False
    if emergency_busy:
        if requested:
            _send_record_state(nav, "busy")
        return False
    if nav.conn is None:
        print("Connect the phone to NavAid first")
        return False
    return "app" if requested else "button"


def _send_record_state(nav, state):
    message = {"t": "record", "state": state}
    try:
        nav.send_json(message, session=nav.session)
        return True
    except OSError as error:
        print("Failed to send the recording reply over BLE", error)
        return False


def _report_to_phone(nav, speaker, emergency_on, reported):
    """Reply to hello and report speech playback and emergency alerts to apps that replied with hello v2."""
    speech = nav.speech
    if nav.conn is None or speech is None:
        return reported
    try:
        if nav.hello_pending:
            nav.send_json({"t": "hello", "v": 2}, session=nav.session)
            nav.hello_pending = False
        if speech.version < 2:
            return reported
        if emergency_on != reported:
            nav.send_json({"t": "emergency", "on": emergency_on}, session=nav.session)
            reported = emergency_on
        if speaker.events:
            clip_id, state = speaker.events.pop(0)
            nav.send_json({"t": "speech", "id": clip_id, "state": state}, session=nav.session)
    except OSError as error:
        print("Failed to send the speech status over BLE", error)
    return reported


def main():
    import _thread
    from machine import Pin

    button = Pin(BUTTON_PIN, Pin.IN, Pin.PULL_UP)
    parser = LidarParser()
    nav = NavAidBLE()
    video = BLEVideoStream(nav)
    speaker = RouteSpeaker()
    uart = None
    emergency_playback = None
    emergency_latched = False
    emergency_reported = False
    reported_session = None
    stopping = False
    audio_running = False
    cancel_recording = False
    ultrasonic_readings = [None, None]
    ultrasonic_received = [None, None]
    radar_level = -1
    radar_received = None

    def should_stop():
        return stopping

    def run_audio(request_id, session, source):
        nonlocal audio_running

        def recording_interrupted():
            return stopping or cancel_recording or nav.conn is None or nav.session != session

        try:
            _record_and_send(nav, request_id, session, source, recording_interrupted, should_stop)
        except Exception as error:
            print("Recording or BLE sending failed", error)
        finally:
            audio_running = False

    try:
        uart = open_uart(rx_pin=LIDAR_RX_PIN, tx_pin=LIDAR_TX_PIN)
        sensors = open_sensors()
        sensor_index = 0
        report_index = 0
        try:
            risk_model = load_layers(MODEL_WEIGHTS_PATH)
            print("Risk model loaded", MODEL_WEIGHTS_PATH)
        except (OSError, ValueError, MemoryError) as error:
            risk_model = None
            print("Failed to load the weights, using the radar physics rules and ultrasonic readings", error)
        print("LD2451 started. Video starts when a phone connects to NavAid; press the button to record")
        raw = stable = button.value()
        changed_at = last_radar_log = time.ticks_ms()
        last_distance = last_sample = changed_at
        request_id = sent_frames = 0
        while True:
            now = time.ticks_ms()
            reports = read_reports(uart, parser)
            if reports:
                # A UART batch may contain multiple frames; any emergency frame preempts speech.
                radar_level = -1
                for report in reports:
                    if risk_model is None:
                        level = classify_scene(report["targets"])
                    else:
                        _, level = radar_levels(risk_model, report["targets"])
                    radar_level = max(radar_level, level)
                    if radar_level == 2:
                        break
                radar_received = time.ticks_ms()
                if time.ticks_diff(now, last_radar_log) >= 1000:
                    print("LD2451 targets", report["target_count"], "approach alarm", report["alarm"])
                    last_radar_log = now

            if time.ticks_diff(now, last_sample) >= MIN_INTERVAL_MS:
                last_sample = time.ticks_ms()
                ultrasonic_readings[sensor_index] = _measure_distance(sensor_index + 1, sensors[sensor_index])
                ultrasonic_received[sensor_index] = time.ticks_ms()
                sensor_index = 1 - sensor_index
            now = time.ticks_ms()
            for i in range(2):
                if ultrasonic_received[i] is not None and time.ticks_diff(now, ultrasonic_received[i]) > MAX_AGE_MS:
                    ultrasonic_readings[i] = None
            if radar_received is not None and time.ticks_diff(now, radar_received) > MAX_AGE_MS:
                radar_level = -1
            ultra_level = ultrasonic_level(ultrasonic_readings, NEAR_CM, CAUTION_CM)
            urgent = max(radar_level, ultra_level) == 2
            if urgent and not emergency_latched and emergency_playback is None:
                cancel_recording = True
                speaker.interrupt()                  # After the hazard clears, replay interrupted route speech from its beginning and discard visual alerts.
                video.close()
                print("Emergency, radar level", radar_level, "ultrasonic cm", ultrasonic_readings)
                emergency_playback = wav_playback(EMERGENCY_WAV_PATH)
            emergency_latched = urgent
            if emergency_playback is not None:
                try:
                    next(emergency_playback)
                except StopIteration:
                    emergency_playback = None
                except (OSError, ValueError, MemoryError) as error:
                    emergency_playback = None
                    print("Failed to play the emergency sound", EMERGENCY_WAV_PATH, error)
            emergency_busy = urgent or emergency_playback is not None

            value = button.value()
            if value != raw:
                raw = value
                changed_at = now
            pressed = False
            if raw != stable and time.ticks_diff(now, changed_at) >= BUTTON_DEBOUNCE_MS:
                stable = raw
                pressed = not stable
            session = nav.session
            source = _want_recording(nav, pressed, audio_running, emergency_busy)
            if source:
                video.close()
                speaker.interrupt()
                request_id += 1
                cancel_recording = False
                audio_running = True
                try:
                    _thread.start_new_thread(run_audio, (request_id, session, source))
                except BaseException as error:
                    audio_running = False
                    if not isinstance(error, Exception):
                        raise
                    print("Could not start recording", error)

            distance_due_in = ULTRASONIC_INTERVAL_MS - time.ticks_diff(now, last_distance)
            if distance_due_in <= 0:
                last_distance = time.ticks_ms()
                if nav.conn is not None and not audio_running:
                    try:
                        nav.send_json({"t": "ultrasonic", "id": report_index + 1,
                                       "cm": ultrasonic_readings[report_index]}, session=nav.session)
                    except OSError as error:
                        print("Failed to send the ultrasonic reading over BLE", report_index + 1, error)
                    report_index = 1 - report_index

            # The first write pauses video; parsing, queueing, and playback of complete clips happen in the main loop.
            if nav.speech is not None and nav.speech.incoming and video.camera is not None:
                video.close()
            speech_busy = speaker.poll(nav.speech, audio_running or emergency_busy)
            if nav.session != reported_session:
                reported_session = nav.session
                emergency_reported = False
            if not audio_running:
                emergency_reported = _report_to_phone(nav, speaker, emergency_busy, emergency_reported)
            if (not emergency_busy and not audio_running and not speech_busy and
                    (nav.conn is None or distance_due_in > DISTANCE_TX_GUARD_MS)):
                for _ in range(VIDEO_CHUNKS_PER_LOOP):
                    if video.poll():
                        sent_frames += 1
                        if sent_frames == 1 or sent_frames % 10 == 0:
                            print("Full video frames submitted to BLE:", sent_frames)
                        break
                    if nav.conn is None or video.retry_at is not None:
                        break
            time.sleep_ms(CHUNK_DELAY_MS)
    except KeyboardInterrupt:
        print("Ctrl+C received, leaving main()")
        raise
    finally:
        stopping = True
        try:
            if emergency_playback is not None:
                emergency_playback.close()
            speaker.close()
            while audio_running:
                time.sleep_ms(20)
            print("Closing the camera")
            video.close()
        finally:
            try:
                if uart is not None:
                    print("Closing the radar UART")
                    uart.deinit()
            finally:
                nav.close()
        print("main() finished cleaning up peripherals")


if __name__ == "__main__":
    main()
