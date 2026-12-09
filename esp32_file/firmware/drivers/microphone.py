"""Record mono PCM WAV audio using an I2S microphone."""

import os
import struct
import sys
import time

RATE = 16000
SECONDS = 5
GAIN = 2  # Integer multiplier; 1 is the original volume.

_S3_CAMERA = (sys.platform == "esp32" and os.uname().machine == "CAMERA with ESP32S3")
# ESP32-S3 I2S_RX_CONF_REG(0); independent of the I2S1 TX configuration in speaker.py.
_S3_I2S0_RX_CONF = 0x6000F020
_RX_BIG_ENDIAN = 1 << 7
_RX_UPDATE = 1 << 8
_RX_LEFT_ALIGN = 1 << 15
_RX_LSB_FIRST = 1 << 18


def _configure_s3_rx():
    from machine import mem32

    conf = mem32[_S3_I2S0_RX_CONF]
    desired = (conf & ~(_RX_BIG_ENDIAN | _RX_LSB_FIRST)) | _RX_LEFT_ALIGN
    print("I2S0 RX initial config 0x{:08x}".format(conf),
          "big-endian" if conf & _RX_BIG_ENDIAN else "little-endian",
          "LSB first" if conf & _RX_LSB_FIRST else "MSB first",
          "left-aligned" if conf & _RX_LEFT_ALIGN else "right-aligned")
    if desired == conf:
        return

    mem32[_S3_I2S0_RX_CONF] = desired | _RX_UPDATE
    started = time.ticks_ms()
    while mem32[_S3_I2S0_RX_CONF] & _RX_UPDATE:
        if time.ticks_diff(time.ticks_ms(), started) >= 20:
            raise OSError("I2S0 RX format update timed out")

    conf = mem32[_S3_I2S0_RX_CONF]
    if conf & (_RX_BIG_ENDIAN | _RX_LSB_FIRST) or not conf & _RX_LEFT_ALIGN:
        raise OSError("I2S0 RX format is not little-endian, MSB-first, and left-aligned")
    print("I2S0 RX corrected config 0x{:08x}".format(conf))


def record_wav(path="recording.wav", seconds=SECONDS, rate=RATE, channel="left",
               *, i2s_id=0, sck_pin=14, ws_pin=21, data_pin=1, should_stop=None,
               gain=GAIN, on_ready=None):
    """Record 16-bit PCM WAV, call on_ready after warmup, and return the file path on completion or cancellation."""
    if channel not in ("left", "right"):
        raise ValueError("channel must be 'left' or 'right'")
    if rate <= 0 or seconds <= 0 or int(rate * seconds) == 0:
        raise ValueError("duration and sample rate must produce at least one sample")
    if not isinstance(gain, int) or gain < 1:
        raise ValueError("gain must be a positive integer")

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
                        raise OSError("Received an incomplete I2S audio frame")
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
                        raise OSError("Incomplete WAV data write")
                    remaining -= frames
            finally:
                data_bytes = wav.tell() - 44
                wav.seek(4)
                wav.write(struct.pack("<I", 36 + data_bytes))
                wav.seek(40)
                wav.write(struct.pack("<I", data_bytes))
    finally:
        mic.deinit()

    print("Microphone", channel, "channel, gain", gain, "x, clipped samples", clipped, "/", data_bytes // 2)
    return path