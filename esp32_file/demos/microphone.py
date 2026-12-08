"""Run directly in Thonny to record each channel and inspect the PCM samples."""

import os
import struct

from drivers.microphone import RATE, record_wav


def run(path="recording.wav", seconds=5, channel="right"):
    print("开始测试", channel, "声道，请对着麦克风说话", seconds, "秒")
    record_wav(path, seconds=seconds, channel=channel)
    expected_size = int(RATE * seconds) * 2
    with open(path, "rb") as wav:
        header = wav.read(44)
        if (len(header) != 44 or header[:4] != b"RIFF"
                or header[8:12] != b"WAVE" or header[36:40] != b"data"
                or struct.unpack_from("<I", header, 40)[0] != expected_size
                or os.stat(path)[6] != expected_size + 44):
            raise OSError("WAV 格式或数据长度不符")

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

    print(path, "非零采样", nonzero, "/", expected_size // 2,
          "最小值", lowest, "最大值", highest)
    if nonzero == 0:
        print(channel, "声道的采样全为 0")
    elif lowest == highest:
        print(channel, "声道的采样固定不变")
    else:
        print(channel, "声道有波形变化，请下载 WAV 试听说话声")
    return path


if __name__ == "__main__":
    run("/mic_right.wav", channel="right")
    run("/mic_left.wav", channel="left")
