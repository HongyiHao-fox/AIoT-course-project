"""Record mono PCM WAV audio using an I2S microphone."""

import struct

RATE = 16000
SECONDS = 5
GAIN = 2  # Integer multiplier; 1 is the original volume.


def record_wav(path="recording.wav", seconds=SECONDS, rate=RATE, channel="left",
               *, i2s_id=0, sck_pin=14, ws_pin=21, data_pin=1, should_stop=None,
               gain=GAIN, on_ready=None):
    """Record 16-bit PCM WAV. Call on_ready after warmup and return the file path on completion or cancellation."""
    if channel not in ("left", "right"):
        raise ValueError("channel 必须是 left 或 right")
    if rate <= 0 or seconds <= 0 or int(rate * seconds) == 0:
        raise ValueError("录音时长和采样率必须产生至少一个样本")
    if not isinstance(gain, int) or gain < 1:
        raise ValueError("增益必须是正整数")

    from machine import I2S, Pin

    remaining = int(rate * seconds)
    warmup = rate // 2
    clipped = 0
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

            try:
                while remaining:
                    if should_stop is not None and should_stop():
                        break
                    if warmup <= 0 and on_ready is not None:
                        on_ready()
                        on_ready = None
                    size = mic.readinto(stereo)
                    if not size or size % 8:
                        raise OSError("未收到完整的 I2S 音频帧")
                    if warmup > 0:
                        warmup -= size // 8
                        continue

                    frames = min(size // 8, remaining)
                    for frame in range(frames):
                        # The upper 16 bits of a little-endian 32-bit sample are bytes 2 and 3 from the channel start.
                        sample = struct.unpack_from("<h", stereo, frame * 8 + channel_offset + 2)[0] * gain
                        if sample > 32767:
                            sample = 32767
                            clipped += 1
                        elif sample < -32768:
                            sample = -32768
                            clipped += 1
                        struct.pack_into("<h", mono, frame * 2, sample)

                    count = frames * 2
                    if wav.write(mono_view[:count]) != count:
                        raise OSError("WAV 数据写入不完整")
                    remaining -= frames
            finally:
                data_bytes = wav.tell() - 44
                wav.seek(4)
                wav.write(struct.pack("<I", 36 + data_bytes))
                wav.seek(40)
                wav.write(struct.pack("<I", data_bytes))
    finally:
        mic.deinit()

    print("麦克风", channel, "声道，增益", gain, "倍，削波采样", clipped, "/", data_bytes // 2)
    return path
