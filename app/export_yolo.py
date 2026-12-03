import os
import shutil
import tempfile
from pathlib import Path

from ultralytics import YOLO

# 把 YOLO26s 导出成 iPhone 用的 Core ML 模型，放进 App。
# 用法（在 AIoT 环境里，需要 coremltools）：python app/export_yolo.py
# 模型文件约 18 MB，不提交到 git；队友 clone 以后运行一次这个脚本，再在 Xcode 里编译。
MODEL = "yolo26s"
TARGET = Path(__file__).resolve().parent / "NavAid" / f"{MODEL}.mlpackage"


def main():
    with tempfile.TemporaryDirectory() as work:
        os.chdir(work)  # 权重 .pt 下载到临时目录，不弄乱项目
        # nms=True：YOLO26 本身不需要 NMS，输出就是 [1, 300, 6]；half=True：半精度，文件小一半
        exported = Path(YOLO(f"{MODEL}.pt").export(format="coreml", nms=True, imgsz=640, half=True))
        if TARGET.exists():
            shutil.rmtree(TARGET)
        shutil.move(str(exported.resolve()), TARGET)
    print(f"已导出 {TARGET}，在 Xcode 里重新编译 App 即可")


if __name__ == "__main__":
    main()
