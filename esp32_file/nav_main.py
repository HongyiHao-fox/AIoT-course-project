"""ESP32-S3 开机入口。通过 NavAid BLE 发送画面、录音和超声波距离，轮询 LD2451。"""

import time

from ble_test import CHUNK_DELAY_MS, NavAidBLE
from esp32_rgb565_stream import BLEVideoStream
from esp32_speaker_test import RouteSpeaker
from lidar import LidarParser, open_uart, read_reports
from microphone import RATE, record_wav
from ultrasonic_sensor import open_sensors, read_distance_cm

LIDAR_RX_PIN = 48
LIDAR_TX_PIN = 2
BUTTON_PIN = 40
BUTTON_DEBOUNCE_MS = 35
RECORD_SECONDS = 5
MIC_CHANNEL = "right"
WAV_PATH = "/recording.wav"
ULTRASONIC_INTERVAL_MS = 500  # 两个探头轮流测量，各约每秒一次。
VIDEO_CHUNKS_PER_LOOP = 2
DISTANCE_TX_GUARD_MS = 30  # 测距消息到期前，暂停提交视频包，让 BLE 发送队列排空。


def _report_distance(nav, sensor_id, pins):
    session = nav.session
    try:
        distance, _ = read_distance_cm(*pins)
    except OSError as error:
        print("超声波读取失败", sensor_id, error)
        distance = None
    try:
        nav.send_json({"t": "ultrasonic", "id": sensor_id, "cm": distance}, session=session)
    except OSError as error:
        print("超声波 BLE 发送失败", sensor_id, error)


def _send_recording(nav, request_id, session, should_stop):
    pcm_bytes = RATE * RECORD_SECONDS * 2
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


def main():
    import _thread
    from machine import Pin

    button = Pin(BUTTON_PIN, Pin.IN, Pin.PULL_UP)
    parser = LidarParser()
    nav = NavAidBLE()
    video = BLEVideoStream(nav)
    speaker = RouteSpeaker()
    uart = None
    stopping = False
    audio_running = False

    def should_stop():
        return stopping

    def run_audio(request_id, session):
        nonlocal audio_running
        try:
            print("开始录音，请说出目的地")
            record_wav(WAV_PATH, seconds=RECORD_SECONDS, channel=MIC_CHANNEL)
            if not stopping:
                _send_recording(nav, request_id, session, should_stop)
        except Exception as error:
            print("录音或 BLE 发送失败", error)
        finally:
            audio_running = False

    try:
        uart = open_uart(rx_pin=LIDAR_RX_PIN, tx_pin=LIDAR_TX_PIN)
        sensors = open_sensors()
        sensor_index = 0
        print("LD2451 已启动，连接 NavAid 后自动发送画面，按键可录音")
        raw = stable = button.value()
        changed_at = last_radar_log = time.ticks_ms()
        last_distance = changed_at
        request_id = sent_frames = 0
        while True:
            now = time.ticks_ms()
            reports = read_reports(uart, parser)
            if reports and time.ticks_diff(now, last_radar_log) >= 1000:
                report = reports[-1]
                print("LD2451 目标数", report["target_count"], "靠近报警", report["alarm"])
                last_radar_log = now

            value = button.value()
            if value != raw:
                raw = value
                changed_at = now
            if raw != stable and time.ticks_diff(now, changed_at) >= BUTTON_DEBOUNCE_MS:
                stable = raw
                if not stable and not audio_running:
                    if nav.conn is None:
                        print("请先用手机连接 NavAid")
                    else:
                        video.close()
                        speaker.pause()
                        request_id += 1
                        audio_running = True
                        try:
                            _thread.start_new_thread(run_audio, (request_id, nav.session))
                        except BaseException as error:
                            audio_running = False
                            if not isinstance(error, Exception):
                                raise
                            print("无法启动录音", error)

            distance_due_in = ULTRASONIC_INTERVAL_MS - time.ticks_diff(now, last_distance)
            if distance_due_in <= 0:
                last_distance = time.ticks_ms()
                if nav.conn is not None and not audio_running:
                    _report_distance(nav, sensor_index + 1, sensors[sensor_index])
                    sensor_index = (sensor_index + 1) % len(sensors)

            # 首次写入即可暂停视频；完整语音的解析、排队和播放均在主循环。
            if nav.speech is not None and nav.speech.incoming and video.camera is not None:
                video.close()
            speech_busy = speaker.poll(nav.speech, audio_running)
            if not audio_running and not speech_busy and (nav.conn is None or distance_due_in > DISTANCE_TX_GUARD_MS):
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
