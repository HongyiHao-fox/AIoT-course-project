"""Press F5 in Thonny to compare two consecutive I2S playbacks with playback after reopening I2S."""

import os
import time

from drivers.speaker import READ_SIZE, _drain_ms, _open_output, read_wav_format


def run(path="/emergency_warning.wav"):
    print(os.uname())
    buffer = memoryview(bytearray(READ_SIZE))
    with open(path, "rb") as wav:
        channels, rate, size = read_wav_format(wav)
        start = wav.tell()
        print(path, rate, "Hz,", channels, "channel(s),", size, "PCM bytes")
        for labels in (("A1", "A2"), ("B1",), ("B2",)):
            print("Open I2S")
            output = _open_output(rate, channels)
            try:
                for label in labels:
                    print(label)
                    wav.seek(start)
                    remaining = size
                    while remaining:
                        block = buffer[:min(remaining, len(buffer))]
                        if wav.readinto(block) != len(block):
                            raise OSError("Incomplete WAV data")
                        if output.write(block) != len(block):
                            raise OSError("Incomplete I2S write")
                        remaining -= len(block)
                    time.sleep_ms(_drain_ms(rate, channels))
                    if label == "A1":
                        time.sleep_ms(1000)
            finally:
                output.deinit()
            time.sleep_ms(1000)


if __name__ == "__main__":
    run()
