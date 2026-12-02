#!/bin/zsh
# 把网站部署到 Google Cloud Run（在项目根目录或任意目录运行都可以）：
#   ./deploy/cloudrun.sh
# 第一次运行会生成 deploy/env.yaml（里面是 Google API Key 和设备密码，不会提交到 git）。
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

# 打开需要的 Google 云服务（已经打开的不会重复收费）
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com

# --allow-unauthenticated：iPhone 不能用 Google 账号登录，所以靠设备密码（NAV_DEVICE_TOKEN）保护
# --max-instances 1：目的地和路线保存在内存里，只开一个实例才不会丢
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
