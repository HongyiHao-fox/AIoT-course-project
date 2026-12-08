"""Press F5 in Thonny to record 5 seconds of audio from the INMP441 left channel."""

import struct
from machine import I2S, Pin

RATE = 16000
SECONDS = 5
GAIN = 2  # Integer multiplier; 1 is the original volume.
PATH = "/recording.wav"


def record():
    remaining = RATE * SECONDS
    clipped = 0
    buf = bytearray(4096)
    out = memoryview(bytearray(len(buf) // 4))
    mic = I2S(0, sck=Pin(14), ws=Pin(21), sd=Pin(1), mode=I2S.RX,
              bits=32, format=I2S.STEREO, rate=RATE, ibuf=8192)
    try:
        with open(PATH, "wb") as wav:
            wav.write(struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36, b"WAVE",
                                  b"fmt ", 16, 1, 1, RATE, RATE * 2, 2, 16,
                                  b"data", 0))
            # Discard about half a second of startup data to avoid amplifying the initial transient.
            warmup = RATE // 2
            while warmup > 0:
                size = mic.readinto(buf)
                if not size or size % 8:
                    raise OSError("未收到完整的 I2S 立体声帧")
                warmup -= size // 8
            print("开始录左声道，请说话", SECONDS, "秒")
            try:
                while remaining:
                    size = mic.readinto(buf)
                    if not size or size % 8:
                        raise OSError("未收到完整的 I2S 立体声帧")
                    frames = min(size // 8, remaining)
                    # Each frame is 8 bytes; the first 4 are the left channel. Extract its signed upper 16 bits.
                    for i in range(0, frames * 8, 8):
                        sample = struct.unpack_from("<h", buf, i + 2)[0] * GAIN
                        if sample > 32767:
                            sample = 32767
                            clipped += 1
                        elif sample < -32768:
                            sample = -32768
                            clipped += 1
                        struct.pack_into("<h", out, i // 4, sample)
                    if wav.write(out[:frames * 2]) != frames * 2:
                        raise OSError("录音写入不完整，请检查板上剩余空间")
                    remaining -= frames
            finally:
                data_bytes = wav.tell() - 44
                wav.seek(4)
                wav.write(struct.pack("<I", 36 + data_bytes))
                wav.seek(40)
                wav.write(struct.pack("<I", data_bytes))
    finally:
        mic.deinit()
    print("录音完成", PATH, "增益", GAIN, "倍，削波采样", clipped, "/", RATE * SECONDS)


if __name__ == "__main__":
    record()
