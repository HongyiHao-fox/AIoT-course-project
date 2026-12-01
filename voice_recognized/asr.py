import argparse
from pathlib import Path

SOURCE_DIR = Path(__file__).parent
import json
import os
import time
import warnings

warnings.filterwarnings("ignore", category=RuntimeWarning)

from faster_whisper import WhisperModel

# 可以用环境变量换模型，例如 WHISPER_MODEL=small（更快，但地名识别差一些）
MODEL_NAME = os.environ.get("WHISPER_MODEL", "large-v3-turbo")


def has_mps():
    """这台电脑能不能用苹果芯片的 GPU（MPS）"""
    import ctranslate2

    try:
        return bool(ctranslate2.get_supported_compute_types("mps"))
    except Exception:
        return False


def pick_device():
    """自动选设备：NVIDIA 显卡（cuda）→ 苹果芯片（mps）→ CPU"""
    import ctranslate2

    if ctranslate2.get_cuda_device_count() > 0:
        return "cuda"
    if has_mps():
        return "mps"
    return "cpu"


def load_model(device="auto"):
    if device == "auto":
        device = pick_device()
        if device == "cpu":
            print("[asr] 这台电脑没有可用的 GPU（NVIDIA 显卡或苹果芯片），用 CPU 识别语音，会慢一些，但结果一样")
    compute_type = "int8" if device == "cpu" else "float16"
    try:
        return WhisperModel(MODEL_NAME, device=device, compute_type=compute_type), device
    except Exception as e:
        if device == "cpu":
            raise
        print(f"[asr] {device} 用不了，改用 CPU（会慢一些，但结果一样）：{e}")
        return WhisperModel(MODEL_NAME, device="cpu", compute_type="int8"), "cpu"


def transcribe(model, audio_path, language=None):
    """语音 -> 文字。language=None 表示自动检测（中英混说都可以）。"""
    t0 = time.time()
    segments, info = model.transcribe(
        audio_path,
        beam_size=5,
        language=language,
        vad_filter=True,  # 去掉开头结尾的静音
        initial_prompt="Columbia University, Butler Library",  # 帮助识别地名
    )
    text = "".join(s.text for s in segments).strip()
    return {
        "text": text,
        "language": info.language,
        "language_prob": round(info.language_probability, 3),
        "audio_duration_s": round(info.duration, 2),
        "asr_time_s": round(time.time() - t0, 2),
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("audio", nargs="?", default=str(SOURCE_DIR / "test.m4a"), help="音频文件路径（默认 test.m4a）")
    parser.add_argument("--device", default="auto", choices=["auto", "mps", "cpu", "cuda"])
    parser.add_argument("--language", default=None, help="例如 en 或 zh；不填则自动检测")
    args = parser.parse_args()

    t0 = time.time()
    model, used_device = load_model(args.device)
    load_time = round(time.time() - t0, 2)

    result = transcribe(model, args.audio, args.language)
    result.update({"device": used_device, "model_load_time_s": load_time})
    print(json.dumps(result, ensure_ascii=False, indent=2))