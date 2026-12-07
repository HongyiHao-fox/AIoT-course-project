"""ESP32-S3 开机入口。通过 NavAid BLE 发送画面、录音和超声波距离，轮询 LD2451。"""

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
ULTRASONIC_INTERVAL_MS = 500  # BLE 仍每 500 ms 轮流上报一只探头。
VIDEO_CHUNKS_PER_LOOP = 2
DISTANCE_TX_GUARD_MS = 30  # 测距消息到期前，暂停提交视频包，让 BLE 发送队列排空。
EMERGENCY_WAV_PATH = "/emergency_warning.wav"
NEAR_CM = 30
CAUTION_CM = 80


def _measure_distance(sensor_id, pins):
    try:
        distance, _ = read_distance_cm(*pins)
        return distance
    except OSError as error:
        print("超声波读取失败", sensor_id, error)
        return None


def _send_recording(nav, request_id, session, should_stop):
    pcm_bytes = RATE * RECORD_SECONDS * 2
    if os.stat(WAV_PATH)[6] != 44 + pcm_bytes:
        raise OSError("录音文件长度不符")
    with open(WAV_PATH, "rb") as wav:
        wav.seek(44)  # record_wav() 写入的固定 PCM WAV 文件头。
        nav.send_json({
            "t": "audio_start", "id": request_id, "rate": RATE, "bits": 16,
            "ch": 1, "bytes": pcm_bytes,
        }, session=session)
        remaining = pcm_bytes
        while remaining and not should_stop():
            chunk = wav.read(min(1024, remaining))
            if not chunk:
                raise OSError("录音文件不完整")
            nav.send_pcm(chunk, session=session)
            remaining -= len(chunk)
        if not should_stop():
            nav.send_json({"t": "audio_end", "id": request_id}, session=session)
            print("录音已发给手机，等待返回路线")


def _record_and_send(nav, request_id, session, source, recording_interrupted, should_stop):
    def on_ready():
        if source == "app":
            nav.send_json({"t": "record", "state": "start", "seconds": RECORD_SECONDS},
                          session=session)
        print("开始录音，请说出目的地")

    record_wav(WAV_PATH, seconds=RECORD_SECONDS, channel=MIC_CHANNEL,
               should_stop=recording_interrupted, on_ready=on_ready)
    if not recording_interrupted():
        _send_recording(nav, request_id, session, should_stop)


def _want_recording(nav, pressed, audio_running, emergency_busy):
    """允许录音时返回触发来源，供预热结束时回复 App。"""
    requested = nav.record_pending
    nav.record_pending = False
    # 正在录音或发送录音时音频线程占着 TX，不回复；App 等不到回复会自己提示
    if not (pressed or requested) or audio_running:
        return False
    if emergency_busy:
        if requested:
            _send_record_state(nav, "busy")
        return False
    if nav.conn is None:
        print("请先用手机连接 NavAid")
        return False
    return "app" if requested else "button"


def _send_record_state(nav, state, **fields):
    message = {"t": "record", "state": state}
    message.update(fields)
    try:
        nav.send_json(message, session=nav.session)
        return True
    except OSError as error:
        print("录音回复 BLE 发送失败", error)
        return False


def _report_to_phone(nav, speaker, emergency_on, reported):
    """回复 hello，报告语音播放进度和紧急告警（只发给回过 hello v2 的 App）。返回已报告的告警状态。"""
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
        print("语音状态 BLE 发送失败", error)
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
            print("录音或 BLE 发送失败", error)
        finally:
            audio_running = False

    try:
        uart = open_uart(rx_pin=LIDAR_RX_PIN, tx_pin=LIDAR_TX_PIN)
        sensors = open_sensors()
        sensor_index = 0
        report_index = 0
        try:
            risk_model = load_layers(MODEL_WEIGHTS_PATH)
            print("危险等级模型已加载", MODEL_WEIGHTS_PATH)
        except (OSError, ValueError, MemoryError) as error:
            risk_model = None
            print("权重加载失败，使用雷达物理规则和超声波判定", error)
        print("LD2451 已启动，连接 NavAid 后自动发送画面，按键可录音")
        raw = stable = button.value()
        changed_at = last_radar_log = time.ticks_ms()
        last_distance = last_sample = changed_at
        request_id = sent_frames = 0
        while True:
            now = time.ticks_ms()
            reports = read_reports(uart, parser)
            if reports:
                # 一批 UART 数据可包含数帧，任意一帧紧急就抢占语音。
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
                    print("LD2451 目标数", report["target_count"], "靠近报警", report["alarm"])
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
                speaker.interrupt()  # 路线语音解除危险后从被打断的句首重播，视觉提醒丢掉。
                video.close()
                print("紧急危险，雷达等级", radar_level, "超声波 cm", ultrasonic_readings)
                emergency_playback = wav_playback(EMERGENCY_WAV_PATH)
            emergency_latched = urgent
            if emergency_playback is not None:
                try:
                    next(emergency_playback)
                except StopIteration:
                    emergency_playback = None
                except (OSError, ValueError, MemoryError) as error:
                    emergency_playback = None
                    print("危险提示播放失败", EMERGENCY_WAV_PATH, error)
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
                    print("无法启动录音", error)

            distance_due_in = ULTRASONIC_INTERVAL_MS - time.ticks_diff(now, last_distance)
            if distance_due_in <= 0:
                last_distance = time.ticks_ms()
                if nav.conn is not None and not audio_running:
                    try:
                        nav.send_json({"t": "ultrasonic", "id": report_index + 1,
                                       "cm": ultrasonic_readings[report_index]}, session=nav.session)
                    except OSError as error:
                        print("超声波 BLE 发送失败", report_index + 1, error)
                    report_index = 1 - report_index

            # 首次写入即可暂停视频；完整语音的解析、排队和播放均在主循环。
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
                            print("已向 BLE 提交完整视频帧数", sent_frames)
                        break
                    if nav.conn is None or video.retry_at is not None:
                        break
            time.sleep_ms(CHUNK_DELAY_MS)
    except KeyboardInterrupt:
        print("已收到 Ctrl+C，正在退出 main()")
        raise
    finally:
        stopping = True
        try:
            if emergency_playback is not None:
                emergency_playback.close()
            speaker.close()
            while audio_running:
                time.sleep_ms(20)
            print("正在关闭摄像头")
            video.close()
        finally:
            try:
                if uart is not None:
                    print("正在关闭雷达 UART")
                    uart.deinit()
            finally:
                nav.close()
        print("main() 外设清理完成")


if __name__ == "__main__":
    main()
