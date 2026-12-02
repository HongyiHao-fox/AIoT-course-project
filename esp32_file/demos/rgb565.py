"""验证本地采集，或向接收端上传指定数量的 RGB565 帧。"""

from esp32_rgb565_stream import HEIGHT, WIDTH, capture_frame, stream_frames


def run(path=None):
    frame = capture_frame()
    print("采集通过", WIDTH, "×", HEIGHT, len(frame), "字节")
    if path is not None:
        with open(path, "wb") as output:
            if output.write(frame) != len(frame):
                raise OSError("RGB565 文件写入不完整")
        print("已保存", path)
    return len(frame)


def run_upload(host, port=80, *, ssid=None, password="", token="", path="/upload",
               use_tls=False, frame_count=10):
    count = stream_frames(
        host, port, ssid=ssid, password=password, token=token, path=path,
        use_tls=use_tls, frame_count=frame_count,
    )
    print("接收端已确认", count, "帧")
    return count
