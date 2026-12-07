"""使用 I2S 麦克风录制单声道 PCM WAV。"""

import struct

RATE = 16000
SECONDS = 5


def record_wav(path="recording.wav", seconds=SECONDS, rate=RATE, channel="right",
               *, i2s_id=0, sck_pin=14, ws_pin=21, data_pin=1, should_stop=None):
    """录制 16 位 PCM WAV，返回文件路径。默认读取立体声 I2S 的右声道。"""
    if channel not in ("left", "right"):
        raise ValueError("channel 必须是 left 或 right")
    if rate <= 0 or seconds <= 0 or int(rate * seconds) == 0:
        raise ValueError("录音时长和采样率必须产生至少一个样本")

    from machine import I2S, Pin

    remaining = int(rate * seconds)
    channel_offset = 4 if channel == "right" else 0
    stereo = bytearray(4096)
    mono = bytearray(len(stereo) // 4)
    mono_view = memoryview(mono)
    mic = I2S(
        i2s_id, sck=Pin(sck_pin), ws=Pin(ws_pin), sd=Pin(data_pin),
        mode=I2S.RX, bits=32, format=I2S.STEREO, rate=rate, ibuf=8192,
    )

    try:
        with open(path, "wb") as wav:
            wav.write(struct.pack(
                "<4sI4s4sIHHIIHH4sI",
                b"RIFF", 36, b"WAVE", b"fmt ", 16,
                1, 1, rate, rate * 2, 2, 16, b"data", 0,
            ))

            data_bytes = 0
            while remaining:
                if should_stop is not None and should_stop():
                    break
                size = mic.readinto(stereo)
                if not size or size % 8:
                    raise OSError("未收到完整的 I2S 音频帧")

                frames = min(size // 8, remaining)
                for frame in range(frames):
                    # 取 32 位小端样本的高 16 位，保留其符号。
                    source = frame * 8 + channel_offset + 2
                    target = frame * 2
                    mono[target] = stereo[source]
                    mono[target + 1] = stereo[source + 1]

                count = frames * 2
                if wav.write(mono_view[:count]) != count:
                    raise OSError("WAV 数据写入不完整")
                data_bytes += count
                remaining -= frames

            wav.seek(4)
            wav.write(struct.pack("<I", 36 + data_bytes))
            wav.seek(40)
            wav.write(struct.pack("<I", data_bytes))
    finally:
        mic.deinit()

    return path
