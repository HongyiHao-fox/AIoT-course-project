"""Validate local capture or send a specified number of RGB565 frames over NavAid BLE."""

import time

from navaid.ble import CHUNK_DELAY_MS, NavAidBLE
from drivers.camera_stream import BLEVideoStream, HEIGHT, WIDTH, capture_frame


def run(path=None):
    frame = capture_frame()
    print("Capture passed", WIDTH, "×", HEIGHT, len(frame), "bytes")
    if path is not None:
        with open(path, "wb") as output:
            if output.write(frame) != len(frame):
                raise OSError("RGB565 file was not fully written")
        print("Saved", path)
    return len(frame)


def run_upload(frame_count=10):
    if frame_count is not None and frame_count <= 0:
        raise ValueError("frame_count must be greater than 0")
    nav = NavAidBLE()
    video = BLEVideoStream(nav)
    sent = 0
    try:
        while frame_count is None or sent < frame_count:
            if video.poll():
                sent += 1
                print("Full video frames submitted to BLE:", sent)
            time.sleep_ms(CHUNK_DELAY_MS)
        return sent
    finally:
        try:
            video.close()
        finally:
            nav.close()
