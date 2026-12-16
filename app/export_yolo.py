import os
import shutil
import tempfile
from pathlib import Path

from ultralytics import YOLO

# Export YOLO26s as a Core ML model for the iPhone app.
# Usage (in the AIoT environment with coremltools installed): python app/export_yolo.py
# The model is about 18 MB and is not committed; run this script after cloning, then build in Xcode.
MODEL = "yolo26s"
TARGET = Path(__file__).resolve().parent / "NavAid" / f"{MODEL}.mlpackage"


def main():
    with tempfile.TemporaryDirectory() as work:
        os.chdir(work)          # Download the .pt weights to a temporary directory to keep the project clean.
        # YOLO26 does not need NMS and outputs [1, 300, 6]; half=True uses half precision and halves the file size.
        exported = Path(YOLO(f"{MODEL}.pt").export(format="coreml", nms=True, imgsz=640, half=True))
        if TARGET.exists():
            shutil.rmtree(TARGET)
        shutil.move(str(exported.resolve()), TARGET)
    print(f"Exported {TARGET}. Rebuild the app in Xcode to use it")


if __name__ == "__main__":
    main()
