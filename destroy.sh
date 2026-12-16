#!/usr/bin/env bash
# 削除（deploy.sh が書き出した arm-reader.env を読む）
# 使い方: ./destroy.sh
set -uo pipefail
cd "$(dirname "$0")"
[ -f arm-reader.env ] || { echo "arm-reader.env がありません"; exit 1; }
# shellcheck disable=SC1091
source arm-reader.env

echo "削除: $RESOURCE_GROUP（$ACCOUNT_NAME）と、$READER_SCOPE のロール割り当て"
az account set -s "$SUBSCRIPTION_ID"
az role assignment delete --assignee "$PROJECT_PRINCIPAL_ID" --scope "$READER_SCOPE" -o none 2>/dev/null
az group delete -n "$RESOURCE_GROUP" --yes
az cognitiveservices account purge -l "$LOCATION" -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" -o none 2>/dev/null
rm -f arm-reader.env
echo "削除しました"
