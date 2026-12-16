#!/usr/bin/env bash
# 構築（README の「構築手順」と同じコマンドを順に実行する）
# 使い方: ./deploy.sh -s <サブスクリプション名または ID> [-g リソースグループ] [-l リージョン] [-c 容量] [-m モデル -v 版]
# 同じリソースグループで再実行すると、エージェントの新しいバージョンを作る（指示文・ツール定義の更新）。
set -euo pipefail
cd "$(dirname "$0")"

SUB=""; RG="rg-arm-reader"; LOC="japaneast"; CAPACITY=500
MODEL="gpt-6.1-terra"; MODEL_VERSION="2026-10-26"
PROJECT="arm-reader"; AGENT="azure-arm-reader"
while getopts "s:g:l:c:m:v:" o; do
  case $o in
    s) SUB=$OPTARG ;; g) RG=$OPTARG ;; l) LOC=$OPTARG ;; c) CAPACITY=$OPTARG ;;
    m) MODEL=$OPTARG ;; v) MODEL_VERSION=$OPTARG ;; *) exit 1 ;;
  esac
done
[ -n "$SUB" ] || { echo "使い方: ./deploy.sh -s <サブスクリプション名または ID>"; exit 1; }

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# 1. 変数
step "1/4 準備"
az account set -s "$SUB"
SUB_ID=$(az account show --query id -o tsv)
MG_ID=$(az account show --query tenantId -o tsv)
ACCOUNT=$(az cognitiveservices account list -g "$RG" --query "[?kind=='AIServices'].name | [0]" -o tsv 2>/dev/null || true)
[ -n "$ACCOUNT" ] || ACCOUNT="armreader-$(date +%s)"
echo "Foundry リソース: $ACCOUNT（$RG / $LOC）"

# 2. Foundry リソース・プロジェクト・モデル
step "2/4 Foundry リソース・プロジェクト・モデル"
az group create -n "$RG" -l "$LOC" -o none
az cognitiveservices account show -n "$ACCOUNT" -g "$RG" -o none 2>/dev/null || \
  az cognitiveservices account create -n "$ACCOUNT" -g "$RG" -l "$LOC" \
    --kind AIServices --sku S0 --custom-domain "$ACCOUNT" --allow-project-management --yes -o none
ACCOUNT_ID=$(az cognitiveservices account show -n "$ACCOUNT" -g "$RG" --query id -o tsv)

PROJECT_ID="$ACCOUNT_ID/projects/$PROJECT"
PURL="https://management.azure.com$PROJECT_ID?api-version=2025-06-01"
az rest --method get --url "$PURL" -o none 2>/dev/null || \
  az rest --method put --url "$PURL" \
    --body "{\"location\":\"$LOC\",\"identity\":{\"type\":\"SystemAssigned\"},\"properties\":{}}" -o none
until [ "$(az rest --method get --url "$PURL" --query properties.provisioningState -o tsv)" = "Succeeded" ]; do sleep 10; done
PROJECT_MI=$(az rest --method get --url "$PURL" --query identity.principalId -o tsv)

if ! az cognitiveservices account deployment show -n "$ACCOUNT" -g "$RG" --deployment-name "$MODEL" -o none 2>/dev/null; then
  FREE=$(az cognitiveservices usage list -l "$LOC" \
    --query "[?name.value=='OpenAI.GlobalStandard.$MODEL'] | [0].join(' ', [to_string(limit), to_string(currentValue)])" -o tsv | awk 'NF==2{print int($1-$2)}')
  if [ -n "$FREE" ] && [ "$FREE" -lt "$CAPACITY" ]; then
    echo "空き枠が $FREE しかないため、容量を $FREE にします"; CAPACITY=$FREE
  fi
  az cognitiveservices account deployment create -n "$ACCOUNT" -g "$RG" \
    --deployment-name "$MODEL" --model-name "$MODEL" --model-version "$MODEL_VERSION" --model-format OpenAI \
    --sku-name GlobalStandard --sku-capacity "$CAPACITY" -o none
fi

# 3. 権限（既に付いている場合のエラーは無視する）
step "3/4 権限"
az role assignment create --assignee "$(az ad signed-in-user show --query id -o tsv)" \
  --role "Foundry User" --scope "$ACCOUNT_ID" -o none 2>/dev/null || true
az role assignment create --assignee-object-id "$PROJECT_MI" --assignee-principal-type ServicePrincipal \
  --role "Foundry User" --scope "$ACCOUNT_ID" -o none 2>/dev/null || true
az role assignment create --assignee-object-id "$PROJECT_MI" --assignee-principal-type ServicePrincipal \
  --role "Reader" --scope "/providers/Microsoft.Management/managementGroups/$MG_ID" -o none

cat > arm-reader.env <<EOF
SUBSCRIPTION_ID="$SUB_ID"
RESOURCE_GROUP="$RG"
LOCATION="$LOC"
ACCOUNT_NAME="$ACCOUNT"
PROJECT_PRINCIPAL_ID="$PROJECT_MI"
READER_SCOPE="/providers/Microsoft.Management/managementGroups/$MG_ID"
PROJECT_ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
AGENT_NAME="$AGENT"
EOF

# 4. 接続とエージェント
step "4/4 ARM 用の接続とエージェント"
CONN_ID="$PROJECT_ID/connections/azure-arm-readonly"
az rest --method put --url "https://management.azure.com$CONN_ID?api-version=2025-06-01" \
  --body '{"properties":{"category":"OpenAPI","authType":"ProjectManagedIdentity","target":"https://management.azure.com","audience":"https://management.azure.com","metadata":{"type":"openapi"}}}' -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
TMP=$(mktemp -d)
sed "s/{{MANAGEMENT_GROUP_ID}}/$MG_ID/g" agent-instructions.md > "$TMP/instructions.md"
jq -n --arg model "$MODEL" --arg conn "$CONN_ID" --rawfile ins "$TMP/instructions.md" --slurpfile spec azure-arm-openapi.json '{
  definition: {
    kind: "prompt", model: $model, instructions: $ins,
    tools: [{ type: "openapi", openapi: {
      name: "azure_arm",
      description: "Read-only access to the Azure tenant through Azure Resource Manager",
      auth: { type: "project_connection", security_scheme: { project_connection_id: $conn } },
      spec: $spec[0] } }]
  } }' > "$TMP/agent.json"

for i in 1 2 3 4 5 6; do
  if az rest --method post --url "$ENDPOINT/agents/$AGENT/versions?api-version=v1" \
       --resource https://ai.azure.com --body @"$TMP/agent.json" --query "{name:name,version:version}" -o tsv; then
    rm -rf "$TMP"
    step "完了"
    echo "Foundry ポータル（https://ai.azure.com）のプロジェクト $PROJECT でエージェント $AGENT を開いて試してください。"
    exit 0
  fi
  echo "ロールの反映待ち（$i/6）。30秒後に再試行します"; sleep 30
done
rm -rf "$TMP"
echo "エージェントを作成できませんでした。上のエラーを確認してください。" >&2
exit 1
