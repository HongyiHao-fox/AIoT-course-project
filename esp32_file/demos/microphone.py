"""Run directly in Thonny to record each channel and inspect the PCM samples."""

import os
import struct

from drivers.microphone import RATE, record_wav


def run(path="recording.wav", seconds=5, channel="right"):
    print("Testing the", channel, "channel. Speak into the microphone for", seconds, "seconds")
    record_wav(path, seconds=seconds, channel=channel)
    expected_size = int(RATE * seconds) * 2
    with open(path, "rb") as wav:
        header = wav.read(44)
        if (len(header) != 44 or header[:4] != b"RIFF"
                or header[8:12] != b"WAVE" or header[36:40] != b"data"
                or struct.unpack_from("<I", header, 40)[0] != expected_size
                or os.stat(path)[6] != expected_size + 44):
            raise OSError("Unexpected WAV format or data length")

        lowest, highest = 32767, -32768
        nonzero = 0
        while True:
            block = wav.read(1024)
            if not block:
                break
            for offset in range(0, len(block), 2):
                sample = struct.unpack_from("<h", block, offset)[0]
                lowest = min(lowest, sample)
                highest = max(highest, sample)
                if sample != 0:
                    nonzero += 1

    print(path, "nonzero samples", nonzero, "/", expected_size // 2,
          "min", lowest, "max", highest)
    if nonzero == 0:
        print(channel, "channel: all samples are 0")
    elif lowest == highest:
        print(channel, "channel: samples never change")
    else:
        print(channel, "channel: the waveform changes. Download the WAV and listen for speech")
    return path


if __name__ == "__main__":
    run("/mic_right.wav", channel="right")
    run("/mic_left.wav", channel="left")
