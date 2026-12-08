"""Validate local capture or send a specified number of RGB565 frames over NavAid BLE."""

import time

from navaid.ble import CHUNK_DELAY_MS, NavAidBLE
from drivers.camera_stream import BLEVideoStream, HEIGHT, WIDTH, capture_frame


def run(path=None):
    frame = capture_frame()
    print("采集通过", WIDTH, "×", HEIGHT, len(frame), "字节")
    if path is not None:
        with open(path, "wb") as output:
            if output.write(frame) != len(frame):
                raise OSError("RGB565 文件写入不完整")
        print("已保存", path)
    return len(frame)


def run_upload(frame_count=10):
    if frame_count is not None and frame_count <= 0:
        raise ValueError("frame_count 必须大于 0")
    nav = NavAidBLE()
    video = BLEVideoStream(nav)
    sent = 0
    try:
        while frame_count is None or sent < frame_count:
            if video.poll():
                sent += 1
                print("已向 BLE 提交完整视频帧数", sent)
            time.sleep_ms(CHUNK_DELAY_MS)
        return sent
    finally:
        try:
            video.close()
        finally:
            nav.close()
