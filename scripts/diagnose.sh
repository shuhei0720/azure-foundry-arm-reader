#!/usr/bin/env bash
# setup.sh で作った環境を点検し、結果をまとめて表示する。
# 使い方: ./scripts/diagnose.sh [質問]
#   質問を省略すると「サブスクリプションの一覧を見せて」でエージェントを試す。
# 出力をそのまま貼れば原因を調べられるようにしている。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="$REPO_DIR/arm-reader.env"
QUESTION="${1:-サブスクリプションの一覧を見せて}"

section() { printf '\n\033[1;34m===== %s =====\033[0m\n' "$*"; }
ok()   { printf '  \033[1;32m[OK]\033[0m %s\n' "$*"; }
ng()   { printf '  \033[1;31m[NG]\033[0m %s\n' "$*"; }

[[ -f "$ENV_FILE" ]] || { echo "arm-reader.env がありません。setup.sh を先に実行してください"; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"
az account set --subscription "$SUBSCRIPTION_ID"

PROJECT_ID="$(az resource show -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" \
  --resource-type Microsoft.CognitiveServices/accounts --query id -o tsv)/projects/$(basename "$PROJECT_ENDPOINT")"
ACCOUNT_ID="${PROJECT_ID%/projects/*}"
CONNECTION_ID="$PROJECT_ID/connections/azure-arm-readonly"

section "1. 設定"
echo "  サブスクリプション   : $SUBSCRIPTION_ID"
echo "  Foundry リソース     : $ACCOUNT_NAME"
echo "  プロジェクト         : $PROJECT_ENDPOINT"
echo "  エージェント         : $AGENT_NAME"
echo "  プロジェクト MI      : $PROJECT_PRINCIPAL_ID"
echo "  Reader の範囲        : $READER_SCOPE"

section "2. プロジェクト MI の管理グループのロール"
ROLES="$(az role assignment list --assignee "$PROJECT_PRINCIPAL_ID" --scope "$READER_SCOPE" \
  --query "[].roleDefinitionName" -o tsv 2>&1)"
echo "$ROLES" | sed 's/^/  /'
grep -qx "Reader" <<<"$ROLES" && ok "Reader あり" || ng "Reader がない（setup.sh の 2/5 が失敗している）"
OTHER="$(grep -vx "Reader" <<<"$ROLES" | grep -v "^$" || true)"
[[ -z "$OTHER" ]] && ok "Reader 以外のロールなし（読み取り専用）" || ng "Reader 以外のロールが付いている: $(paste -sd, - <<<"$OTHER")。読み取り専用にするため外してください"

section "3. Foundry リソースのロール（Foundry User）"
for who in "$PROJECT_PRINCIPAL_ID" "$(az ad signed-in-user show --query id -o tsv 2>/dev/null)"; do
  [[ -n "$who" ]] || continue
  R="$(az role assignment list --assignee "$who" --scope "$ACCOUNT_ID" --query "[].roleDefinitionName" -o tsv 2>&1 | paste -sd, -)"
  echo "  $who : ${R:-（なし）}"
done

section "4. OpenAPI 接続"
az rest --method get --url "https://management.azure.com${CONNECTION_ID}?api-version=2025-06-01" \
  --query "properties.{category:category, authType:authType, target:target, audience:audience}" -o json 2>&1 | sed 's/^/  /'

section "5. モデルデプロイ"
az cognitiveservices account deployment list -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" \
  --query "[].{name:name, model:properties.model.name, version:properties.model.version, sku:sku.name, capacity:sku.capacity, state:properties.provisioningState}" -o table 2>&1 | sed 's/^/  /'

section "6. ツールと同じ API を自分の権限で呼べるか（定義の誤りの切り分け）"
BODY="$(mktemp)"
echo '{"query":"resourcecontainers | where type == \"microsoft.resources/subscriptions\" | project name, subscriptionId | limit 5","options":{"resultFormat":"objectArray","$top":5}}' > "$BODY"
if az rest --method post --url "https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2024-04-01" \
     --body @"$BODY" --query "{count:count, data:data}" -o json 2>&1 | sed 's/^/  /'; then
  ok "Resource Graph（queryResourceGraph と同じ呼び方）"
fi
echo '{"requests":[{"httpMethod":"GET","url":"/subscriptions?api-version=2022-12-01"}]}' > "$BODY"
az rest --method post --url "https://management.azure.com/batch?api-version=2020-06-01" \
  --body @"$BODY" --query "responses[].{status:httpStatusCode, count:length(content.value)}" -o json 2>&1 | sed 's/^/  /'
rm -f "$BODY"

section "7. エージェントに質問: $QUESTION"
"$REPO_DIR/.venv/bin/python" "$SCRIPT_DIR/ask.py" "$QUESTION" 2>&1 | sed 's/^/  /'

section "8. ツール定義の切り分け（一時エージェントで A: 最小 GET / B: 最小 POST / C: 本番定義）"
"$REPO_DIR/.venv/bin/python" "$SCRIPT_DIR/diag_tool.py" 2>&1 | sed 's/^/  /'

printf '\n点検が終わりました。この出力をそのまま貼ってください。\n'
