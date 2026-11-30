import argparse
from pathlib import Path

import numpy as np
from faster_whisper import decode_audio

HERE = Path(__file__).resolve().parent
DEFAULT_AUDIO = HERE.parents[1] / "voice_recognized" / "test.m4a"


def main():
    parser = argparse.ArgumentParser(
        description="把一段录音转成测试固件用的 test_audio.h（16 kHz 单声道 16 位 PCM）"
    )
    parser.add_argument("audio", nargs="?", default=str(DEFAULT_AUDIO), help="录音文件，默认 test.m4a")
    parser.add_argument("-o", "--output", default=str(HERE / "test_audio.h"))
    args = parser.parse_args()

    samples = decode_audio(args.audio, sampling_rate=16000)
    pcm = (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()
    seconds = len(pcm) / 32000

    rows = [
        "  " + ", ".join(f"0x{b:02x}" for b in pcm[i : i + 16]) + ","
        for i in range(0, len(pcm), 16)
    ]
    Path(args.output).write_text(
        "// 由 make_test_audio.py 生成，不要手动修改\n"
        f"// 来源：{Path(args.audio).name}，16 kHz 单声道 16 位小端 PCM，{seconds:.2f} 秒\n"
        "#pragma once\n"
        "#include <stddef.h>\n"
        "#include <stdint.h>\n\n"
        f"const size_t TEST_AUDIO_LEN = {len(pcm)};\n"
        "const uint8_t TEST_AUDIO[] = {\n" + "\n".join(rows) + "\n};\n",
        encoding="utf-8",
    )
    print(f"已生成 {args.output}：{len(pcm)} 字节，{seconds:.2f} 秒")


if __name__ == "__main__":
    main()
