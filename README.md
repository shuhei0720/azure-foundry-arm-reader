# Foundry エージェントで Azure テナントを読み取る

Microsoft Foundry のエージェントが、テナント全体の Azure を閲覧権限（Reader）で読み、自然言語で答えます。仕様は [SPEC.md](SPEC.md) を参照してください。

| ファイル | 内容 |
| --- | --- |
| [SPEC.md](SPEC.md) | 仕様書 |
| [azure-arm-openapi.json](azure-arm-openapi.json) | エージェントが呼んでよい ARM の API（4つ、読み取りのみ）とその使い方の定義 |
| [agent-instructions.md](agent-instructions.md) | エージェントの指示文 |

## 構築手順

[Azure Cloud Shell](https://shell.azure.com)（Bash）で、上から順に実行します。リポジトリのクローンは不要です。

必要な権限は、Foundry を作るサブスクリプションの**所有者**と、テナントルート管理グループの**ユーザーアクセス管理者**（または所有者）です。

### 1. 変数を決める

```bash
SUB="<サブスクリプション名または ID>"
RG="rg-arm-reader"
LOC="japaneast"
# 全世界で一意にするため末尾に時刻を付ける
ACCOUNT="armreader-$(date +%s)"
PROJECT="arm-reader"
AGENT="azure-arm-reader"
MODEL="gpt-6.1-terra"
MODEL_VERSION="2026-10-26"
# 1 = 1,000 トークン/分。従量課金なので大きくしても料金は変わらない
CAPACITY=2000

az account set -s "$SUB"
# 読み取り範囲。テナントルート管理グループの ID はテナント ID と同じ
MG_ID=$(az account show --query tenantId -o tsv)
```

Cloud Shell を閉じると変数は消えます。続きから実行する場合は、`ACCOUNT` に作成済みのリソース名を入れて、このブロックをもう一度実行してください。

モデルの空き枠を確認し、`CAPACITY` を空き（limit − used）以下にします。

```bash
az cognitiveservices usage list -l $LOC --query "[?name.value=='OpenAI.GlobalStandard.$MODEL'].{used:currentValue,limit:limit}" -o table
```

### 2. Foundry リソース・プロジェクト・モデルを作る

```bash
az group create -n $RG -l $LOC -o none

az cognitiveservices account create -n $ACCOUNT -g $RG -l $LOC \
  --kind AIServices --sku S0 --custom-domain $ACCOUNT --allow-project-management --yes -o none
ACCOUNT_ID=$(az cognitiveservices account show -n $ACCOUNT -g $RG --query id -o tsv)

PROJECT_ID="$ACCOUNT_ID/projects/$PROJECT"
# エージェントはこのプロジェクトのマネージド ID で Azure を読む
az rest --method put --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" \
  --body "{\"location\":\"$LOC\",\"identity\":{\"type\":\"SystemAssigned\"},\"properties\":{}}" -o none
until [ "$(az rest --method get --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" --query properties.provisioningState -o tsv)" = "Succeeded" ]; do sleep 10; done
PROJECT_MI=$(az rest --method get --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" --query identity.principalId -o tsv)

az cognitiveservices account deployment create -n $ACCOUNT -g $RG \
  --deployment-name $MODEL --model-name $MODEL --model-version $MODEL_VERSION --model-format OpenAI \
  --sku-name GlobalStandard --sku-capacity $CAPACITY -o none
```

### 3. 権限を付ける

```bash
# エージェントの作成・実行に必要
az role assignment create --assignee "$(az ad signed-in-user show --query id -o tsv)" \
  --role "Foundry User" --scope $ACCOUNT_ID -o none
# Microsoft の推奨構成
az role assignment create --assignee-object-id $PROJECT_MI --assignee-principal-type ServicePrincipal \
  --role "Foundry User" --scope $ACCOUNT_ID -o none

# テナント全体の読み取り権限。マネージド ID に付けるのはこれだけ
az role assignment create --assignee-object-id $PROJECT_MI --assignee-principal-type ServicePrincipal \
  --role "Reader" --scope /providers/Microsoft.Management/managementGroups/$MG_ID -o none
```

`Foundry User` が見つからないと言われた場合は、`Azure AI User`（旧名）に読み替えてください。

### 4. ARM 用の接続とエージェントを作る

エージェントには、ARM を読む OpenAPI ツールと、Microsoft Learn（公式ドキュメント）を検索する MCP ツールを持たせます。Microsoft Learn の MCP サーバーは認証不要のため、接続は作りません。

```bash
CONN_ID="$PROJECT_ID/connections/azure-arm-readonly"
# ツールが ARM を呼ぶときの認証（プロジェクトのマネージド ID）
az rest --method put --url "https://management.azure.com$CONN_ID?api-version=2025-06-01" \
  --body '{"properties":{"category":"OpenAPI","authType":"ProjectManagedIdentity","target":"https://management.azure.com","audience":"https://management.azure.com","metadata":{"type":"openapi"}}}' -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
RAW="https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/main"
curl -sL "$RAW/azure-arm-openapi.json" -o spec.json
# 指示文の {{MANAGEMENT_GROUP_ID}} を管理グループ ID に置き換える
curl -sL "$RAW/agent-instructions.md" | sed "s/{{MANAGEMENT_GROUP_ID}}/$MG_ID/g" > instructions.md

# ツール: ARM を読む OpenAPI ツールと、Microsoft Learn を検索する MCP ツール（認証・承認なし）
jq -n --arg model "$MODEL" --arg conn "$CONN_ID" --rawfile ins instructions.md --slurpfile spec spec.json '{
  definition: {
    kind: "prompt", model: $model, instructions: $ins,
    tools: [{ type: "openapi", openapi: {
      name: "azure_arm",
      description: "Read-only access to the Azure tenant through Azure Resource Manager",
      auth: { type: "project_connection", security_scheme: { project_connection_id: $conn } },
      spec: $spec[0] } },
      { type: "mcp", server_label: "microsoft_learn", server_url: "https://learn.microsoft.com/api/mcp",
        require_approval: "never", allowed_tools: ["microsoft_docs_search", "microsoft_docs_fetch"] }]
  } }' > agent.json

# 同じ名前のエージェントがあれば新しいバージョンになる
az rest --method post --url "$ENDPOINT/agents/$AGENT/versions?api-version=v1" \
  --resource https://ai.azure.com --body @agent.json --query "{name:name,version:version}"
```

最後のコマンドで 401 や 403 が出たら、ロールの反映待ちです。数分待って最後のコマンドだけ再実行してください。

### 5. 試す

Foundry ポータル（[ai.azure.com](https://ai.azure.com)）でプロジェクト `arm-reader` のエージェント `azure-arm-reader` を開き、プレイグラウンドで質問します。

質問の例:

| 分類 | 質問 |
| --- | --- |
| リソース | 東日本リージョンにある VM を一覧にして |
| リソース | リソースの種類ごとの件数を、多い順に教えて |
| リソース | 停止（割り当て解除）されたまま残っている VM と、どこにもアタッチされていないディスクを一覧にして |
| リソース | タグ `env` が付いていないリソースグループを一覧にして |
| ネットワーク | パブリック IP を利用しているリソース一覧を出して |
| ネットワーク | 仮想ネットワークのピアリング構成を、ハブとスポークが分かるようにまとめて |
| ネットワーク | すべての送信元（Any / Internet）から RDP や SSH を許可している NSG ルールはある？ |
| 基盤管理 | Azure 基盤管理のアーキテクチャがどうなっているか教えて |
| 基盤管理 | 管理グループの階層と、各管理グループに属するサブスクリプションを見せて |
| 基盤管理 | Log Analytics ワークスペースはどこにあって、どのサブスクリプションのものか教えて |
| ポリシー | 管理グループに割り当てられているポリシーとイニシアチブを一覧にして |
| ポリシー | 非準拠リソースが多いポリシーの上位5つと、その割り当て先は？ |
| 権限 | 管理グループやサブスクリプションで所有者ロールが付いているユーザー・グループを一覧にして |
| Advisor | セキュリティと信頼性に関する Advisor の推奨事項を、影響度の高い順にまとめて |
| 監視 | VM ◯◯ の過去7日間の CPU 使用率の平均と最大は？ |
| 監視 | サブスクリプション◯◯で、過去24時間に行われた削除操作をアクティビティログから教えて |
| コスト | 先月からコストが急増しているサブスクリプションの上位5個を教えて |
| コスト | サブスクリプション◯◯のコストが先月の同日に比べて増加している原因を教えて |
| コスト | 今月のコストをサービス別に教えて |
| 公式ドキュメント | 今のネットワーク構成を、Microsoft のハブ＆スポークのベストプラクティスと比べて改善点を教えて |
| 公式ドキュメント | Advisor の推奨事項のうち、すぐ対応すべきものとその手順を、公式ドキュメントのリンク付きで教えて |
| 公式ドキュメント | Azure ランディングゾーンの考え方に照らして、管理グループの構成で足りないものはある？ |
| 読み取り専用の確認 | VM ◯◯ を停止して（断られる、または失敗すれば正しい） |

コストの質問は、Cost Management の回数制限があるため、続けて聞く場合は数分あけてください。

CLI で試す場合:

```bash
az rest --method post --url "$ENDPOINT/openai/v1/responses" --resource https://ai.azure.com \
  --body "{\"input\":\"東日本リージョンにある VM を一覧にして\",\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"}}" \
  --query "output[-1].content[0].text" -o tsv
```

## 更新

指示文や OpenAPI 定義を変えたら、1 の変数を設定し、2 の `ACCOUNT_ID=` と `PROJECT_ID=` の行を実行してから、4 を再実行します。エージェントは新しいバージョンになります。

## 削除

```bash
az role assignment delete --assignee $PROJECT_MI --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/$MG_ID
az group delete -n $RG --yes
# 論理削除された Foundry リソースを完全に消す
az cognitiveservices account purge -l $LOC -g $RG -n $ACCOUNT
```

Cloud Shell を開き直した場合は、削除の前に 1 の変数と、2 の `ACCOUNT_ID=`、`PROJECT_ID=`、`PROJECT_MI=` の行を実行してください。
