#!/bin/bash
# 一時的なもの。Cloud Shell を開き直したあとに、main の README の手順 4 でエージェントを更新する
# 使い方: bash update.sh a <Foundry リソース名>   … ルートの構成（OpenAPI）
#         bash update.sh b <Foundry リソース名>   … ARM MCP の構成
# プロジェクト名やエージェント名を既定から変えた場合は PROJECT=... AGENT=... を前に付ける
set -eo pipefail
case "$1" in
  a) DOC=README.md ;;
  b) DOC=arm-mcp/README.md ;;
  *) echo "使い方: bash update.sh a|b <Foundry リソース名>"; exit 1 ;;
esac
[ -n "$2" ] || { echo "Foundry リソース名を指定してください"; exit 1; }
ACC="$2"; P_OVR="$PROJECT"; A_OVR="$AGENT"

# Foundry リソースのサブスクリプション・リソースグループ・リージョンを探す
FOUND=$(az rest --method post --url "https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2024-04-01" \
  --body "{\"query\":\"resources | where type =~ 'microsoft.cognitiveservices/accounts' and name =~ '$ACC' | project subscriptionId, resourceGroup, location\"}" \
  --query "data[0]" -o json)
F_SUB=$(echo "$FOUND" | jq -r '.subscriptionId // empty')
F_RG=$(echo "$FOUND" | jq -r '.resourceGroup // empty')
F_LOC=$(echo "$FOUND" | jq -r '.location // empty')
[ -n "$F_RG" ] || { echo "Foundry リソース $ACC が見つかりません"; exit 1; }
echo "対象: $ACC（サブスクリプション $F_SUB、リソースグループ $F_RG）"

WORK=~/arm-reader-update-$1
mkdir -p "$WORK" && cd "$WORK"
curl -sfL "https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/main/$DOC" -o doc.md
# 手順 1 のブロックと、手順 4 のブロックを取り出す
python3 - <<'EOF'
import re
t = open("doc.md", encoding="utf-8").read()
def blocks(start, end):
    sec = t[t.index(start):t.index(end)]
    return re.findall(r"```bash\n(.*?)```", sec, re.S)
open("step1.sh", "w").write(blocks("### 1.", "### 2.")[0])
open("step4.sh", "w").write("\n".join(blocks("### 4.", "### 5.")))
EOF
sed -i -e "s|^SUB=.*|SUB=\"$F_SUB\"|" -e "s|^RG=.*|RG=\"$F_RG\"|" -e "s|^LOC=.*|LOC=\"$F_LOC\"|" -e "s|^ACCOUNT=.*|ACCOUNT=\"$ACC\"|" step1.sh
[ -n "$P_OVR" ] && sed -i "s|^PROJECT=.*|PROJECT=\"$P_OVR\"|" step1.sh
[ -n "$A_OVR" ] && sed -i "s|^AGENT=.*|AGENT=\"$A_OVR\"|" step1.sh

source step1.sh
ACCOUNT_ID=$(az cognitiveservices account show -n $ACCOUNT -g $RG --query id -o tsv)
PROJECT_ID="$ACCOUNT_ID/projects/$PROJECT"
source step4.sh
