"""采集 Freenove ESP32-S3 CAM 的 GC0308 RGB565 画面并上传。"""

import gc
import time

from board_network import connect_wifi, open_connection, read_body, read_headers, send_all

WIDTH = 160
HEIGHT = 120
FRAME_BYTES = WIDTH * HEIGHT * 2


def configure_camera(camera):
    """按 Freenove ESP32-S3 CAM 的引脚初始化 GC0308。"""
    camera.deinit()
    camera.configure(
        pin_pwdn=-1,
        pin_reset=-1,
        pin_xclk=15,
        pin_sscb_sda=4,
        pin_sscb_scl=5,
        pin_d7=16,
        pin_d6=17,
        pin_d5=18,
        pin_d4=12,
        pin_d3=10,
        pin_d2=8,
        pin_d1=9,
        pin_d0=11,
        pin_vsync=6,
        pin_href=7,
        pin_pclk=13,
        xclk_freq_hz=10000000,
        ledc_timer=0,
        ledc_channel=0,
        pixel_format=camera.PIXFORMAT_RGB565,
        frame_size=camera.FRAMESIZE_QQVGA,
        jpeg_quality=25,
        fb_count=1,
        grab_mode=0,
        fb_location=0,
        flash_led=0,
    )
    if not camera.init():
        raise OSError("摄像头初始化失败")


def _read_frame(camera):
    frame = camera.capture()
    if not frame or len(frame) != FRAME_BYTES:
        raise OSError("摄像头未返回完整的 RGB565 帧")
    return frame


def capture_frame():
    """采集一张 160 × 120 RGB565 画面，返回 38,400 字节。"""
    import camera

    try:
        configure_camera(camera)
        return bytes(_read_frame(camera))
    finally:
        camera.deinit()


def upload_frame(connection, frame, host, port, path="/upload", token=""):
    """上传一帧，返回 HTTP 确认耗时、服务端处理耗时及连接是否可复用。"""
    if len(frame) != FRAME_BYTES:
        raise ValueError("RGB565 帧长度应为 {} 字节".format(FRAME_BYTES))
    request = (
        "POST %s HTTP/1.1\r\n"
        "Host: %s:%d\r\n"
        "Content-Type: application/octet-stream\r\n"
        "Content-Length: %d\r\n"
        "X-Frame-Width: %d\r\n"
        "X-Frame-Height: %d\r\n"
        "X-Device-Token: %s\r\n"
        "Connection: keep-alive\r\n\r\n"
    ) % (path, host, port, len(frame), WIDTH, HEIGHT, token)

    started = time.ticks_us()
    send_all(connection, request.encode())
    send_all(connection, frame)
    status, headers = read_headers(connection)
    if status not in (200, 204):
        raise OSError("上传 RGB565 失败，HTTP {}".format(status))

    length = headers.get(b"content-length")
    transferable = b"transfer-encoding" not in headers
    if status == 200 and length is not None and transferable:
        read_body(connection, int(length), discard=True)
    reusable = (
        headers.get(b"connection", b"").lower() != b"close"
        and (status == 204 or (length is not None and transferable))
    )
    return time.ticks_diff(time.ticks_us(), started), headers.get(b"x-frame-processing-us"), reusable


def stream_frames(host, port=80, *, ssid=None, password="", use_tls=False,
                  path="/upload", token="", frame_count=None, interval_ms=100):
    """持续上传，或达到 frame_count 后返回已确认的帧数。"""
    if frame_count is not None and frame_count <= 0:
        raise ValueError("frame_count 必须大于 0")
    if interval_ms < 0:
        raise ValueError("interval_ms 不能为负数")

    import camera

    uploaded = 0
    connection = None
    camera_started = False
    camera_ready = False
    try:
        while frame_count is None or uploaded < frame_count:
            try:
                if connection is None:
                    connect_wifi(ssid, password)
                    if not camera_ready:
                        camera_started = True
                        configure_camera(camera)
                        camera_ready = True
                    connection = open_connection(host, port, timeout=15, use_tls=use_tls)

                frame = _read_frame(camera)
                elapsed, processing, reusable = upload_frame(connection, frame, host, port, path, token)
                del frame
                uploaded += 1
                if uploaded == 1 or uploaded % 10 == 0:
                    print("帧数", uploaded, "确认耗时(ms)", elapsed / 1000,
                          "服务端处理耗时(us)", processing)
                if not reusable:
                    connection.close()
                    connection = None
                time.sleep_ms(interval_ms)
            except OSError as error:
                if frame_count is not None:
                    raise
                if connection is not None:
                    connection.close()
                    connection = None
                gc.collect()
                print("正在重连", error)
                time.sleep(2)
    finally:
        try:
            if connection is not None:
                connection.close()
        finally:
            if camera_started:
                camera.deinit()

    return uploaded
