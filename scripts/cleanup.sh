#!/usr/bin/env bash
# setup.sh で作ったものをすべて削除する。
#   - 管理グループに付けた Reader / Cost Management Reader
#   - リソースグループ（Foundry リソース、プロジェクト、エージェント、モデルデプロイ）
#   - 論理削除された Foundry リソースの完全削除（同じ名前で作り直せるようにする）
#
# 使い方: ./scripts/cleanup.sh [--yes]
# setup.sh が書き出した arm-reader.env を読む。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/../arm-reader.env"
[[ -f "$ENV_FILE" ]] || { echo "arm-reader.env が見つかりません。setup.sh を実行したフォルダで実行してください" >&2; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"

cat <<EOF
次を削除します:
  サブスクリプション : $SUBSCRIPTION_ID
  リソースグループ   : $RESOURCE_GROUP（中身すべて）
  ロール割り当て     : $READER_SCOPE のプロジェクト マネージド ID 分
EOF

if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "本当に削除しますか？ (yes/no): " ANSWER
  [[ "$ANSWER" == "yes" ]] || { echo "中止しました"; exit 0; }
fi

az account set --subscription "$SUBSCRIPTION_ID"

echo "ロール割り当てを削除しています"
for role in "Reader" "Cost Management Reader"; do
  az role assignment delete --assignee "$PROJECT_PRINCIPAL_ID" --role "$role" --scope "$READER_SCOPE" -o none 2>/dev/null || true
done

echo "リソースグループを削除しています（数分かかります）"
az group delete -n "$RESOURCE_GROUP" --yes -o none

echo "論理削除された Foundry リソースを完全削除しています"
az cognitiveservices account purge -l "$LOCATION" -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" -o none 2>/dev/null || true

rm -f "$ENV_FILE"
echo "削除しました"
