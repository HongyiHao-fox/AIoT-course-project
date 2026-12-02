# 网站（server/app.py）的 Cloud Run 镜像。部署：./deploy/cloudrun.sh
FROM python:3.10-slim

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    HF_HOME=/models \
    WHISPER_MODEL=large-v3-turbo

WORKDIR /srv

COPY server/requirements.txt server/requirements.txt
RUN pip install -r server/requirements.txt

# 把语音识别模型提前下载进镜像（约 1.6 GB），冷启动时不用再下载
RUN python -c "import os; from faster_whisper import WhisperModel; WhisperModel(os.environ['WHISPER_MODEL'], device='cpu', compute_type='int8')"

# 只复制运行需要的代码（不含 api.txt）
COPY voice_recognized/asr.py voice_recognized/nav_server.py voice_recognized/route_progress.py voice_recognized/
COPY server/app.py server/device.py server/

# Cloud Run 用环境变量 PORT 告诉程序监听哪个端口；API Key 和设备密码也用环境变量传入
CMD ["sh", "-c", "python server/app.py --host 0.0.0.0 --port ${PORT:-8080} --device cpu"]
