#!/usr/bin/env bash
# Foundry エージェントで Azure テナントを読み取る仕組みを、引数だけで一括構築する。
# テナントに付ける権限は Reader（*/read のみ）だけ。書き込み系のロールは一切付けない。
#
# 使い方:
#   ./scripts/setup.sh -s <サブスクリプション名または ID> -g <リソースグループ名> [オプション]
#
# 例:
#   ./scripts/setup.sh -s "Production" -g rg-arm-reader
#   ./scripts/setup.sh -s "Production" -g rg-arm-reader -m gpt-6.2-sol --management-group mg-platform
#
# Azure Cloud Shell（Bash）での実行を想定。必要なもの: Azure CLI、Python 3.10 以上。

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<'EOF'
使い方: setup.sh -s <サブスクリプション> -g <リソースグループ> [オプション]

必須:
  -s, --subscription NAME|ID   Foundry を作るサブスクリプション（名前でも ID でも可）
  -g, --resource-group NAME    Foundry を作るリソースグループ（なければ作る）

オプション:
  -l, --location REGION        リージョン（既定: japaneast）
  -n, --account-name NAME      Foundry リソース名（既定: armreader-<自動生成>）
  -p, --project-name NAME      プロジェクト名（既定: arm-reader）
  -m, --model NAME             モデル（既定: gpt-6.1-terra）
                               gpt-6.1-terra / gpt-6.2-sol / gpt-6-luna は版を自動で選ぶ
      --model-version VER      上記以外のモデルを使うときに版を指定
  -c, --capacity N             容量（1 = 1,000 TPM、既定: 500）
      --sku SKU                GlobalStandard（既定）または DataZoneStandard
  -a, --agent-name NAME        エージェント名（既定: azure-arm-reader）
      --management-group ID    Reader を付ける管理グループ（既定: テナントルート管理グループ）
      --skip-tenant-roles      管理グループへのロール付与を行わない（権限がない場合）
  -h, --help                   このヘルプを表示
EOF
}

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[警告] %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31m[エラー] %s\033[0m\n' "$*" >&2; exit 1; }

# ---- 引数 ----
SUBSCRIPTION=""
RESOURCE_GROUP=""
LOCATION="japaneast"
ACCOUNT_NAME=""
PROJECT_NAME="arm-reader"
MODEL="gpt-6.1-terra"
MODEL_VERSION=""
CAPACITY=500
SKU="GlobalStandard"
AGENT_NAME="azure-arm-reader"
MANAGEMENT_GROUP=""
TENANT_ROLES=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    -s|--subscription)     SUBSCRIPTION="$2"; shift 2 ;;
    -g|--resource-group)   RESOURCE_GROUP="$2"; shift 2 ;;
    -l|--location)         LOCATION="$2"; shift 2 ;;
    -n|--account-name)     ACCOUNT_NAME="$2"; shift 2 ;;
    -p|--project-name)     PROJECT_NAME="$2"; shift 2 ;;
    -m|--model)            MODEL="$2"; shift 2 ;;
    --model-version)       MODEL_VERSION="$2"; shift 2 ;;
    -c|--capacity)         CAPACITY="$2"; shift 2 ;;
    --sku)                 SKU="$2"; shift 2 ;;
    -a|--agent-name)       AGENT_NAME="$2"; shift 2 ;;
    --management-group)    MANAGEMENT_GROUP="$2"; shift 2 ;;
    --skip-tenant-roles)   TENANT_ROLES=false; shift ;;
    -h|--help)             usage; exit 0 ;;
    *) usage; die "不明な引数: $1" ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]]   || { usage; die "-s（サブスクリプション）は必須です"; }
[[ -n "$RESOURCE_GROUP" ]] || { usage; die "-g（リソースグループ）は必須です"; }

# モデルの版（2026年12月時点の GA 版）
if [[ -z "$MODEL_VERSION" ]]; then
  case "$MODEL" in
    gpt-6.1-terra) MODEL_VERSION="2026-10-26" ;;
    gpt-6.2-sol)   MODEL_VERSION="2026-11-17" ;;
    gpt-6-luna)    MODEL_VERSION="2026-09-22" ;;
    *) die "モデル $MODEL の版がわかりません。--model-version で指定してください" ;;
  esac
fi

# ---- 前提確認 ----
log "前提を確認しています"
command -v az >/dev/null      || die "Azure CLI（az）が見つかりません"
command -v python3 >/dev/null || die "python3 が見つかりません"
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' \
  || die "Python 3.10 以上が必要です"
az account show -o none 2>/dev/null || die "Azure にサインインしていません。az login を実行してください"

az account set --subscription "$SUBSCRIPTION" || die "サブスクリプション $SUBSCRIPTION に切り替えられません"
SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
SUB_NAME="$(az account show --query name -o tsv)"
echo "サブスクリプション: $SUB_NAME ($SUB_ID)"
echo "テナント: $TENANT_ID"

# 実行者のオブジェクト ID（ユーザーまたはサービスプリンシパル）
USER_TYPE="$(az account show --query user.type -o tsv)"
if [[ "$USER_TYPE" == "servicePrincipal" ]]; then
  DEPLOYER_TYPE="ServicePrincipal"
  DEPLOYER_ID="$(az ad sp show --id "$(az account show --query user.name -o tsv)" --query id -o tsv 2>/dev/null || true)"
else
  DEPLOYER_TYPE="User"
  DEPLOYER_ID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
fi
[[ -n "$DEPLOYER_ID" ]] || warn "実行者のオブジェクト ID を取得できませんでした。エージェント作成で権限エラーになる場合は Foundry User を手動で付けてください"

if [[ -z "$ACCOUNT_NAME" ]]; then
  SUFFIX="$(printf "%s" "$SUB_ID/$RESOURCE_GROUP" | { sha1sum 2>/dev/null || shasum; } | cut -c1-8)"
  ACCOUNT_NAME="armreader-$SUFFIX"
fi

MG_ID="${MANAGEMENT_GROUP:-$TENANT_ID}"
READER_SCOPE="/providers/Microsoft.Management/managementGroups/$MG_ID"

# ---- モデルの枠を確認 ----
QUOTA_FREE="$(az cognitiveservices usage list -l "$LOCATION" -o json 2>/dev/null | python3 -c '
import json, sys
name = sys.argv[1]
try:
    items = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
for u in items:
    if u.get("name", {}).get("value") == name:
        used, limit = float(u.get("currentValue") or 0), float(u.get("limit") or 0)
        print(int(limit - used), int(used), int(limit))
        break
' "OpenAI.$SKU.$MODEL" || true)"
if [[ -n "$QUOTA_FREE" ]]; then
  read -r QUOTA_FREE QUOTA_USED QUOTA_LIMIT <<<"$QUOTA_FREE"
  echo "モデルの枠: 使用中 $QUOTA_USED / 上限 $QUOTA_LIMIT（空き $QUOTA_FREE、1 = 1,000 TPM）"
  # 既存デプロイの容量は「使用中」に含まれるので、更新時はその分を空きに足して判定する
  EXISTING_CAP=0
  if [[ -n "$ACCOUNT_NAME" ]]; then
    EXISTING_CAP="$(az cognitiveservices account deployment show -g "$RESOURCE_GROUP" -n "$ACCOUNT_NAME" \
      --deployment-name "$MODEL" --query sku.capacity -o tsv 2>/dev/null || true)"
    EXISTING_CAP="${EXISTING_CAP:-0}"
  fi
  AVAILABLE=$(( QUOTA_FREE + EXISTING_CAP ))
  if (( AVAILABLE < 1 )); then
    die "$MODEL（$SKU）の空き枠がありません。枠の引き上げを申請するか、-m で別のモデルを指定してください"
  fi
  if (( AVAILABLE < CAPACITY )); then
    warn "容量 $CAPACITY に対して空き枠が $AVAILABLE しかないため、容量を $AVAILABLE に下げてデプロイします"
    CAPACITY=$AVAILABLE
  fi
else
  warn "$MODEL（$SKU）の枠を確認できませんでした。このリージョンで提供されていない可能性があります"
fi

cat <<EOF

構築内容:
  リソースグループ : $RESOURCE_GROUP（$LOCATION）
  Foundry リソース : $ACCOUNT_NAME
  プロジェクト     : $PROJECT_NAME
  モデル           : $MODEL（$MODEL_VERSION / $SKU / 容量 $CAPACITY）
  エージェント     : $AGENT_NAME
  Reader の範囲    : $READER_SCOPE $( $TENANT_ROLES || echo '（付与しない）')
EOF

# ロール定義 ID を名前から引く（Foundry User は旧名 Azure AI User）
role_id() {
  local id=""
  for name in "$@"; do
    id="$(az role definition list --name "$name" --query '[0].name' -o tsv 2>/dev/null || true)"
    [[ -n "$id" ]] && { echo "$id"; return 0; }
  done
  return 1
}
FOUNDRY_USER_ROLE_ID="$(role_id "Foundry User" "Azure AI User")" || die "Foundry User ロールが見つかりません"

# ---- 1. リソース作成 ----
log "1/5 リソースグループと Foundry リソースを作成しています（数分かかります）"
az group create -n "$RESOURCE_GROUP" -l "$LOCATION" -o none

OUTPUTS="$(az deployment group create \
  -g "$RESOURCE_GROUP" \
  -n "arm-reader-$(date +%Y%m%d%H%M%S)" \
  -f "$REPO_DIR/infra/main.bicep" \
  -p accountName="$ACCOUNT_NAME" \
     projectName="$PROJECT_NAME" \
     location="$LOCATION" \
     modelName="$MODEL" \
     modelVersion="$MODEL_VERSION" \
     deploymentSku="$SKU" \
     capacity="$CAPACITY" \
     foundryUserRoleId="$FOUNDRY_USER_ROLE_ID" \
     deployerPrincipalId="$DEPLOYER_ID" \
     deployerPrincipalType="$DEPLOYER_TYPE" \
  --query properties.outputs -o json)"

output() { printf '%s' "$OUTPUTS" | python3 -c "import json,sys; print(json.load(sys.stdin)['$1']['value'])"; }
PROJECT_ID="$(output projectId)"
PROJECT_PRINCIPAL_ID="$(output projectPrincipalId)"
PROJECT_ENDPOINT="$(output projectEndpoint)"
DEPLOYMENT_NAME="$(output deploymentName)"
echo "プロジェクトのエンドポイント: $PROJECT_ENDPOINT"
echo "プロジェクトのマネージド ID: $PROJECT_PRINCIPAL_ID"

# ---- 2. テナント全体の読み取り権限 ----
assign_role() {
  local role="$1"
  for i in 1 2 3 4 5; do
    if az role assignment create \
         --assignee-object-id "$PROJECT_PRINCIPAL_ID" \
         --assignee-principal-type ServicePrincipal \
         --role "$role" \
         --scope "$READER_SCOPE" -o none 2>/tmp/arm-reader-role.err; then
      echo "  $role を付与しました"
      return 0
    fi
    # 作成直後のマネージド ID がまだ見えないことがあるので待って再試行
    grep -qiE 'PrincipalNotFound|does not exist in the directory' /tmp/arm-reader-role.err || break
    echo "  マネージド ID の反映待ち（$i/5）"; sleep 20
  done
  cat /tmp/arm-reader-role.err >&2
  return 1
}

if $TENANT_ROLES; then
  log "2/5 プロジェクトのマネージド ID に $READER_SCOPE の Reader を付けています"
  ROLE_FAILED=false
  assign_role "Reader" || ROLE_FAILED=true
  if $ROLE_FAILED; then
    warn "管理グループへのロール付与に失敗しました。権限のある管理者に次を実行してもらってください:"
    echo "  az role assignment create --assignee-object-id $PROJECT_PRINCIPAL_ID --assignee-principal-type ServicePrincipal --role Reader --scope $READER_SCOPE"
  fi
else
  log "2/5 管理グループへのロール付与をスキップしました（--skip-tenant-roles）"
fi

# ---- 3. OpenAPI 接続 ----
CONNECTION_NAME="azure-arm-readonly"
CONNECTION_ID="$PROJECT_ID/connections/$CONNECTION_NAME"
log "3/5 ARM 用の OpenAPI 接続（マネージド ID 認証）を作成しています"
CONNECTION_BODY="$(mktemp)"
cat > "$CONNECTION_BODY" <<'EOF'
{
  "properties": {
    "category": "OpenAPI",
    "authType": "ProjectManagedIdentity",
    "target": "https://management.azure.com",
    "audience": "https://management.azure.com",
    "metadata": { "type": "openapi" }
  }
}
EOF
az rest --method put \
  --url "https://management.azure.com${CONNECTION_ID}?api-version=2025-06-01" \
  --body @"$CONNECTION_BODY" -o none
rm -f "$CONNECTION_BODY"
echo "  接続: $CONNECTION_NAME"

# ---- 4. Python 環境 ----
log "4/5 Python パッケージを準備しています"
VENV="$REPO_DIR/.venv"
[[ -d "$VENV" ]] || python3 -m venv "$VENV"
"$VENV/bin/pip" install -q --upgrade pip
"$VENV/bin/pip" install -q -r "$REPO_DIR/requirements.txt"

# ---- 5. エージェント ----
log "5/5 エージェントを作成しています"
"$VENV/bin/python" "$SCRIPT_DIR/create_agent.py" \
  --endpoint "$PROJECT_ENDPOINT" \
  --deployment "$DEPLOYMENT_NAME" \
  --agent-name "$AGENT_NAME" \
  --connection-id "$CONNECTION_ID" \
  --spec "$REPO_DIR/azure-arm-openapi.json" \
  --instructions "$REPO_DIR/agent-instructions.md" \
  --management-group-id "$MG_ID"

cat > "$REPO_DIR/arm-reader.env" <<EOF
# setup.sh が書き出した設定（ask.py と cleanup.sh が読む）
SUBSCRIPTION_ID="$SUB_ID"
RESOURCE_GROUP="$RESOURCE_GROUP"
LOCATION="$LOCATION"
ACCOUNT_NAME="$ACCOUNT_NAME"
PROJECT_PRINCIPAL_ID="$PROJECT_PRINCIPAL_ID"
READER_SCOPE="$READER_SCOPE"
PROJECT_ENDPOINT="$PROJECT_ENDPOINT"
AGENT_NAME="$AGENT_NAME"
EOF

log "完了しました"
cat <<EOF
試すには:
  $VENV/bin/python $SCRIPT_DIR/ask.py "管理グループの階層と、各グループに属するサブスクリプションを見せて"

ロールの反映には最大10分ほどかかります。最初の質問で権限エラーが出たら、少し待ってから再実行してください。
Foundry ポータル（https://ai.azure.com）のプロジェクト $PROJECT_NAME でもエージェント $AGENT_NAME を確認できます。
EOF
