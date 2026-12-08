# Cloud Run image for the web service (server/app.py). Deploy with ./deploy/cloudrun.sh.
FROM python:3.10-slim

ENV PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    HF_HOME=/models \
    WHISPER_MODEL=large-v3-turbo

WORKDIR /srv

COPY server/requirements.txt server/requirements.txt
RUN pip install -r server/requirements.txt

# Download the speech-recognition model into the image (about 1.6 GB) to avoid downloading it on cold start.
RUN python -c "import os; from faster_whisper import WhisperModel; WhisperModel(os.environ['WHISPER_MODEL'], device='cpu', compute_type='int8')"

# Copy only the code needed at runtime; do not include api.txt.
COPY voice_recognized/asr.py voice_recognized/nav_server.py voice_recognized/route_progress.py voice_recognized/
COPY server/app.py server/device.py server/

# Cloud Run provides PORT for the listening port; pass the API key and device token through environment variables as well.
CMD ["sh", "-c", "python server/app.py --host 0.0.0.0 --port ${PORT:-8080} --device cpu"]
