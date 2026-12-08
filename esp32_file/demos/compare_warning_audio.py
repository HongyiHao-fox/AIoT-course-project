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
                    raise OSError("I2S 测试音写入不完整")
            time.sleep_ms(_drain_ms(rate, 1))
    finally:
        output.deinit()


def run(path=PATH):
    print("板端纯音：先低音 500 Hz，再高音 1000 Hz")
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
        print("文件与电脑上的 8 kHz 对照文件不同，请用 Thonny 的文件面板重新上传。")
        return

    print("A - 本地 WAV 播放")
    play_wav(path)
    time.sleep_ms(1000)
    print("B - 同一段录音，使用 App 语音播放器")
    stream = SpeakerStream()
    speaker = RouteSpeaker()
    try:
        with open(path, "rb") as wav:
            channels, rate, size = read_wav_format(wav)
            stream.incoming.extend(struct.pack("<4sHHI", b"NVSP", 1, rate, size))
            while size:
                chunk = wav.read(min(size, 512))
                if not chunk:
                    raise OSError("WAV 数据不完整")
                stream.incoming.extend(chunk)
                speaker.poll(stream, recording=True)
                size -= len(chunk)
        while speaker.poll(stream, recording=False):
            time.sleep_ms(5)
    finally:
        speaker.close()


if __name__ == "__main__":
    run()
