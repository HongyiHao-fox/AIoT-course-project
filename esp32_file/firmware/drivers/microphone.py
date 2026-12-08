"""使用 I2S 麦克风录制单声道 PCM WAV。"""

import os
import struct
import sys
import time

RATE = 16000
SECONDS = 5
GAIN = 2  # 整数倍数，1 为原音量

_S3_CAMERA = (sys.platform == "esp32" and os.uname().machine == "CAMERA with ESP32S3")
# ESP32-S3 的 I2S_RX_CONF_REG(0)。与 speaker.py 中 I2S1 的 TX 配置独立。
_S3_I2S0_RX_CONF = 0x6000F020
_RX_BIG_ENDIAN = 1 << 7
_RX_UPDATE = 1 << 8
_RX_LEFT_ALIGN = 1 << 15
_RX_LSB_FIRST = 1 << 18


def _configure_s3_rx():
    from machine import mem32

    conf = mem32[_S3_I2S0_RX_CONF]
    desired = (conf & ~(_RX_BIG_ENDIAN | _RX_LSB_FIRST)) | _RX_LEFT_ALIGN
    print("I2S0 RX 初始化 0x{:08x}".format(conf),
          "大端" if conf & _RX_BIG_ENDIAN else "小端",
          "LSB先" if conf & _RX_LSB_FIRST else "MSB先",
          "左对齐" if conf & _RX_LEFT_ALIGN else "右对齐")
    if desired == conf:
        return

    mem32[_S3_I2S0_RX_CONF] = desired | _RX_UPDATE
    started = time.ticks_ms()
    while mem32[_S3_I2S0_RX_CONF] & _RX_UPDATE:
        if time.ticks_diff(time.ticks_ms(), started) >= 20:
            raise OSError("I2S0 RX 格式更新超时")

    conf = mem32[_S3_I2S0_RX_CONF]
    if conf & (_RX_BIG_ENDIAN | _RX_LSB_FIRST) or not conf & _RX_LEFT_ALIGN:
        raise OSError("I2S0 RX 格式未切换为小端、MSB 先、左对齐")
    print("I2S0 RX 已校正 0x{:08x}".format(conf))


def record_wav(path="recording.wav", seconds=SECONDS, rate=RATE, channel="left",
               *, i2s_id=0, sck_pin=14, ws_pin=21, data_pin=1, should_stop=None,
               gain=GAIN, on_ready=None):
    """录制 16 位 PCM WAV。预热后通知 on_ready，正常完成或取消后返回文件路径。"""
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
        if _S3_CAMERA and i2s_id == 0:
            _configure_s3_rx()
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
                        # 小端 32 位样本的高 16 位位于声道起点后的第 2、3 字节。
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