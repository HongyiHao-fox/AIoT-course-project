"""Press F5 in Thonny to capture both INMP441 channels and save the raw WAV and per-channel previews."""

import math
import struct
from machine import I2S, Pin

RATE = 16000
QUIET_SECONDS = 2
SPEECH_SECONDS = 3
RAW_PATH = "/inmp441_raw.wav"
LEFT_PATH = "/inmp441_left.wav"
RIGHT_PATH = "/inmp441_right.wav"


def wav_header(channels, bits, data_bytes):
    frame_bytes = channels * bits // 8
    return struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", 36 + data_bytes,
                       b"WAVE", b"fmt ", 16, 1, channels, RATE,
                       RATE * frame_bytes, frame_bytes, bits, b"data", data_bytes)


def read_frames(mic, buffer, frames, wav=None):
    while frames:
        block = buffer[:min(frames * 8, len(buffer))]
        size = mic.readinto(block)
        if not size or size % 8:
            raise OSError("I2S did not return complete stereo frames")
        if wav is not None and wav.write(block[:size]) != size:
            raise OSError("Raw recording was not fully written. Check the free space on the board")
        frames -= size // 8


def capture():
    buffer = memoryview(bytearray(4096))
    with open(RAW_PATH, "wb") as wav:
        wav.write(wav_header(2, 32, 0))
        mic = I2S(0, sck=Pin(14), ws=Pin(21), sd=Pin(1),
                  mode=I2S.RX, bits=32, format=I2S.STEREO, rate=RATE, ibuf=16384)
        try:
            read_frames(mic, buffer, 4096)              # Provide 2**18 SCK clocks after power-on.
            print("Stay quiet for", QUIET_SECONDS, "seconds")
            read_frames(mic, buffer, QUIET_SECONDS * RATE, wav)
            print("Speak now, for example \"one two three four five\", for", SPEECH_SECONDS, "seconds")
            read_frames(mic, buffer, SPEECH_SECONDS * RATE, wav)
        finally:
            mic.deinit()
            data_bytes = wav.tell() - 44
            wav.seek(0)
            wav.write(wav_header(2, 32, data_bytes))


def export_channel(offset, name, path):
    # Calculate volume and create the preview from the same raw file after capture to avoid slowing I2S reads.
    total_frames = (QUIET_SECONDS + SPEECH_SECONDS) * RATE
    total_sum = 0
    minimum = 2147483647
    maximum = -2147483648
    with open(RAW_PATH, "rb") as raw:
        raw.seek(44)
        for phase, seconds in (("quiet", QUIET_SECONDS), ("speech", SPEECH_SECONDS)):
            count = remaining = seconds * RATE
            sample_sum = square_sum = 0
            while remaining:
                frames = min(remaining, 512)
                block = raw.read(frames * 8)
                if len(block) != frames * 8:
                    raise OSError("Incomplete raw recording")
                for i in range(offset, len(block), 8):
                    sample = struct.unpack_from("<i", block, i)[0]
                    minimum = min(minimum, sample)
                    maximum = max(maximum, sample)
                    sample_sum += sample
                    square_sum += sample * sample
                remaining -= frames
            # Remove the DC offset with integer arithmetic, then calculate RMS for 16-bit PCM.
            ac_rms = math.sqrt(count * square_sum - sample_sum * sample_sum) / count / 65536
            print("%s %s RMS %.2f" % (name, phase, ac_rms))
            total_sum += sample_sum

        center = total_sum // total_frames
        peak = max(maximum - center, center - minimum)
        gain = min(16, max(1, (30000 << 16) // peak)) if peak else 1
        print(name, "raw min/max", minimum, maximum, "listening gain", gain)
        raw.seek(44)
        output = bytearray(1024)
        with open(path, "wb") as wav:
            wav.write(wav_header(1, 16, total_frames * 2))
            while True:
                block = raw.read(4096)
                if not block:
                    break
                used = 0
                for i in range(offset, len(block), 8):
                    sample = struct.unpack_from("<i", block, i)[0]
                    pcm = ((sample - center) * gain) >> 16
                    struct.pack_into("<h", output, used, max(-32768, min(32767, pcm)))
                    used += 2
                if wav.write(memoryview(output)[:used]) != used:
                    raise OSError("Listening file was not fully written. Check the free space on the board")


def run():
    capture()
    export_channel(0, "Left channel", LEFT_PATH)
    export_channel(4, "Right channel", RIGHT_PATH)
    print("Test finished. Download and listen to", LEFT_PATH, RIGHT_PATH)
    print("Raw 32-bit stereo:", RAW_PATH)


if __name__ == "__main__":
    run()
