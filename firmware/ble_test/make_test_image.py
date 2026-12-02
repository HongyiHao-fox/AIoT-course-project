import argparse
import io
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
DEFAULT_IMAGE = HERE.parents[1] / "app" / "MyApp" / "test_image.jpg"


def main():
    parser = argparse.ArgumentParser(description="把一张照片转成测试固件用的 test_image.h（JPEG）")
    parser.add_argument("image", nargs="?", default=str(DEFAULT_IMAGE), help="照片，默认 App 里的测试街景")
    parser.add_argument("--width", type=int, default=320, help="缩小到多宽（像素），默认 320，和 ESP32 摄像头差不多")
    parser.add_argument("--quality", type=int, default=60, help="JPEG 质量，默认 60")
    parser.add_argument("-o", "--output", default=str(HERE / "test_image.h"))
    args = parser.parse_args()

    image = Image.open(args.image).convert("RGB")
    image.thumbnail((args.width, args.width * 4))
    buffer = io.BytesIO()
    image.save(buffer, format="JPEG", quality=args.quality)
    jpeg = buffer.getvalue()

    rows = [
        "  " + ", ".join(f"0x{b:02x}" for b in jpeg[i : i + 16]) + ","
        for i in range(0, len(jpeg), 16)
    ]
    Path(args.output).write_text(
        "// 由 make_test_image.py 生成，不要手动修改\n"
        f"// 来源：{Path(args.image).name}，{image.width}×{image.height} JPEG\n"
        "#pragma once\n"
        "#include <stddef.h>\n"
        "#include <stdint.h>\n\n"
        f"const size_t TEST_IMAGE_LEN = {len(jpeg)};\n"
        "const uint8_t TEST_IMAGE[] = {\n" + "\n".join(rows) + "\n};\n",
        encoding="utf-8",
    )
    print(f"已生成 {args.output}：{image.width}×{image.height}，{len(jpeg) / 1024:.1f} KB")


if __name__ == "__main__":
    main()
