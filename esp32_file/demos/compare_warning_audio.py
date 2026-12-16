"""Press F5 in Thonny to hear a board-generated tone, then play the same warning audio twice."""

import binascii
import hashlib
import math
import struct
import time

from drivers.speaker import RouteSpeaker, _drain_ms, _open_output, play_wav, read_wav_format
from navaid.speaker_stream import SpeakerStream

PATH = "/emergency_warning.wav"
EXPECTED_SHA256 = "6d00359cfb07706b8e93144ad6409610891f60048abece8c06416ad665882c5e"


def play_tones():
    rate = 8000
    output = _open_output(rate, 1)
    try:
        for frequency in (500, 1000):
            # 160 samples are 20 ms and an integer number of cycles for both frequencies.
            block = bytearray(320)
            for i in range(160):
                sample = round(4000 * math.sin(2 * math.pi * frequency * i / rate))
                struct.pack_into("<h", block, 2 * i, sample)
            for _ in range(25):
                if output.write(block) != len(block):
                    raise OSError("I2S test tone was not fully written")
            time.sleep_ms(_drain_ms(rate, 1))
    finally:
        output.deinit()


def run(path=PATH):
    print("Board tones: 500 Hz (low) first, then 1000 Hz (high)")
    play_tones()
    time.sleep_ms(500)
    digest = hashlib.sha256()
    with open(path, "rb") as wav:
        while True:
            block = wav.read(1024)
            if not block:
                break
            digest.update(block)
    actual = binascii.hexlify(digest.digest()).decode()
    print("SHA-256:", actual)
    if actual != EXPECTED_SHA256:
        print("This file differs from the 8 kHz reference file on the computer. Upload it again with Thonny's file panel.")
        return

    print("A - Local WAV playback")
    play_wav(path)
    time.sleep_ms(1000)
    print("B - The same recording through the app speech player")
    stream = SpeakerStream()
    speaker = RouteSpeaker()
    try:
        with open(path, "rb") as wav:
            channels, rate, size = read_wav_format(wav)
            stream.incoming.extend(struct.pack("<4sHHI", b"NVSP", 1, rate, size))
            while size:
                chunk = wav.read(min(size, 512))
                if not chunk:
                    raise OSError("Incomplete WAV data")
                stream.incoming.extend(chunk)
                speaker.poll(stream, recording=True)
                size -= len(chunk)
        while speaker.poll(stream, recording=False):
            time.sleep_ms(5)
    finally:
        speaker.close()


if __name__ == "__main__":
    run()
