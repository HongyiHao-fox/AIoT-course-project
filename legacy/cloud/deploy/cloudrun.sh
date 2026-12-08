#!/bin/zsh
# Deploy the web service to Google Cloud Run (run from the project root or any directory):
#   ./deploy/cloudrun.sh
# The first run creates deploy/env.yaml with the Google API key and device password; it is not committed to git.
set -e
cd "$(dirname "$0")/.."

SERVICE=${SERVICE:-navaid}
REGION=${REGION:-us-east4}   # 北弗吉尼亚，离纽约最近

ENV_FILE=deploy/env.yaml
if [[ ! -f $ENV_FILE ]]; then
  KEY=$(tr -d '[:space:]' < voice_recognized/api.txt)
  TOKEN=$(openssl rand -hex 16)
  printf 'GOOGLE_MAPS_API_KEY: "%s"\nNAV_DEVICE_TOKEN: "%s"\n' "$KEY" "$TOKEN" > $ENV_FILE
  chmod 600 $ENV_FILE
  echo "已生成 $ENV_FILE"
fi

# Enable the required Google Cloud APIs (already-enabled APIs are not billed again).
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com

# --allow-unauthenticated: the iPhone cannot sign in with a Google account, so protect access with NAV_DEVICE_TOKEN.
# --max-instances 1: destinations and routes are stored in memory, so use one instance to avoid losing state.
gcloud run deploy "$SERVICE" \
  --quiet \
  --source . \
  --region "$REGION" \
  --allow-unauthenticated \
  --env-vars-file "$ENV_FILE" \
  --cpu 4 \
  --memory 8Gi \
  --min-instances 0 \
  --max-instances 1 \
  --concurrency 20 \
  --timeout 120

URL=$(gcloud run services describe "$SERVICE" --region "$REGION" --format 'value(status.url)')
TOKEN=$(sed -n 's/^NAV_DEVICE_TOKEN: "\(.*\)"$/\1/p' $ENV_FILE)
echo
echo "部署完成。在 iPhone App 里填："
echo "  服务器地址：$URL"
echo "  设备密码：  $TOKEN"
