"""录一段 WAV 并检查文件头及样本数据长度。"""

import os
import struct

from drivers.microphone import RATE, record_wav


def run(path="recording.wav", seconds=5, channel="right"):
    print("开始录音，请对着麦克风说话")
    record_wav(path, seconds=seconds, channel=channel)
    with open(path, "rb") as wav:
        header = wav.read(44)
    expected_size = int(RATE * seconds) * 2
    if (len(header) != 44 or header[:4] != b"RIFF"
            or header[8:12] != b"WAVE" or header[36:40] != b"data"
            or struct.unpack_from("<I", header, 40)[0] != expected_size
            or os.stat(path)[6] != expected_size + 44):
        raise OSError("WAV 格式或数据长度不符")
    print("WAV 校验通过", path, "PCM 字节数", expected_size)
    return path
