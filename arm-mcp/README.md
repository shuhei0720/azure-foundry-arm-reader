# ARM MCP サーバーで Azure テナントを読み取る

Microsoft Foundry のエージェントが、Microsoft の ARM MCP サーバー（`https://mcp.management.azure.com`、プレビュー）を使い、テナント全体の Azure を閲覧権限（Reader）で読んで、自然言語で答えます。ルートの README の構成（OpenAPI ツール）とは別の構成で、この手順だけで構築できます。

ARM MCP への認証は、Foundry プロジェクトのマネージド ID で行います。Entra 側の作業（アプリ登録、サービスプリンシパルの作成、同意）は不要です。

## 構築手順

[Azure Cloud Shell](https://shell.azure.com)（Bash）で、上から順に実行します。リポジトリのクローンは不要です。

必要な権限は、Foundry を作るサブスクリプションの**所有者**と、テナントルート管理グループの**ユーザーアクセス管理者**（または所有者）です。

### 1. 変数を決める

```bash
SUB="<サブスクリプション名または ID>"
RG="rg-arm-mcp"
LOC="japaneast"
# 全世界で一意にするため末尾に時刻を付ける
ACCOUNT="armmcp-$(date +%s)"
PROJECT="arm-mcp"
AGENT="azure-arm-mcp-reader"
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
# エージェントはこのプロジェクトのマネージド ID で ARM MCP を呼ぶ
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

# テナント全体の読み取り権限。ARM MCP はこの権限で ARM を呼ぶので、書き込みは Azure が拒否する
az role assignment create --assignee-object-id $PROJECT_MI --assignee-principal-type ServicePrincipal \
  --role "Reader" --scope /providers/Microsoft.Management/managementGroups/$MG_ID -o none
```

`Foundry User` が見つからないと言われた場合は、`Azure AI User`（旧名）に読み替えてください。

### 4. ARM MCP 用の接続とエージェントを作る

```bash
# ARM MCP サーバーのアプリ ID（Microsoft 提供、全テナント共通）
ARM_MCP_APP="22bfbae3-f4e7-485f-be43-8cee15065084"
# ARM MCP を呼ぶときの認証（プロジェクトのマネージド ID）
az rest --method put --url "https://management.azure.com$PROJECT_ID/connections/arm-mcp?api-version=2025-06-01" \
  --body "{\"properties\":{\"category\":\"RemoteTool\",\"target\":\"https://mcp.management.azure.com\",\"authType\":\"ProjectManagedIdentity\",\"audience\":\"api://$ARM_MCP_APP\",\"metadata\":{\"type\":\"generic_mcp\",\"audience\":\"api://$ARM_MCP_APP\"}}}" -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
# allowed_tools で読み取り系のツールだけに絞る（ARM MCP には書き込み系のツールもある）
jq -n --arg model "$MODEL" --arg mg "$MG_ID" '{
  definition: {
    kind: "prompt", model: $model,
    instructions: ("Azure の質問に、arm_mcp ツールで Azure から読み取った情報をもとに答えてください。読み取り範囲は管理グループ " + $mg + " 配下のすべてのサブスクリプションです。サブスクリプションなどの名前は、ツールで ID を調べてから使ってください。読み取り以外の操作は、依頼されても行わず、読み取り専用であることを伝えてください。"),
    tools: [{
      type: "mcp", server_label: "arm_mcp", server_url: "https://mcp.management.azure.com",
      project_connection_id: "arm-mcp", require_approval: "never",
      allowed_tools: ["generate_query", "validate_query", "execute_query", "get_resource", "query_costs",
        "list_resource_and_action_types", "get_resource_type_schema", "get_retail_prices"]
    }]
  } }' > agent.json

# 同じ名前のエージェントがあれば新しいバージョンになる
az rest --method post --url "$ENDPOINT/agents/$AGENT/versions?api-version=v1" \
  --resource https://ai.azure.com --body @agent.json --query "{name:name,version:version}"
```

最後のコマンドで 401 や 403 が出たら、ロールの反映待ちです。数分待って最後のコマンドだけ再実行してください。

### 5. 試す

接続を作ってから約 2 分は、エージェントがツールを使えず `tool_server_error` になります。2 分以上たってから試してください。

Foundry ポータル（[ai.azure.com](https://ai.azure.com)）でプロジェクト `arm-mcp` のエージェント `azure-arm-mcp-reader` を開き、プレイグラウンドで質問します。質問の例は「質問の例」を参照してください。

CLI で試す場合:

```bash
az rest --method post --url "$ENDPOINT/openai/v1/responses" --resource https://ai.azure.com \
  --body "{\"input\":\"サブスクリプションの数と名前を教えて\",\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"}}" \
  --query "output[-1].content[0].text" -o tsv
```

## 更新

指示文やツールを変えたら、4 の該当ブロックを書き換えたうえで、1 の変数を設定し、2 の `ACCOUNT_ID=` と `PROJECT_ID=` の行を実行してから、4 を再実行します。エージェントは新しいバージョンになります。

## 削除

```bash
az role assignment delete --assignee $PROJECT_MI --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/$MG_ID
az group delete -n $RG --yes
# 論理削除された Foundry リソースを完全に消す
az cognitiveservices account purge -l $LOC -g $RG -n $ACCOUNT
```

Cloud Shell を開き直した場合は、削除の前に 1 の変数と、2 の `ACCOUNT_ID=`、`PROJECT_ID=`、`PROJECT_MI=` の行を実行してください。

## 質問の例

| 分類 | 質問 |
| --- | --- |
| リソース | サブスクリプションの数と名前を教えて |
| リソース | Foundry リソース ◯◯ の SKU、ネットワーク設定、ローカル認証の有無を教えて |
| リソース | 存在しないリソース ◯◯ の詳細を教えて（存在しないと答えれば正しい） |
| 基盤管理 | 管理グループの階層と、各管理グループに属するサブスクリプションを見せて |
| ポリシー | 非準拠リソースが多いポリシーの上位5つと、その割り当て先は？ |
| 権限 | 所有者ロールが付いているユーザー・グループを一覧にして |
| Advisor | セキュリティと信頼性に関する Advisor の推奨事項をまとめて |
| 監視 | リソース ◯◯ の過去24時間の呼び出し回数は？ |
| コスト | 今月のコストが多いリソースグループ上位5つは？ |
| コスト | サブスクリプション◯◯の今月のコストをサービス別に教えて |
| 価格 | 東日本リージョンの VM ◯◯ の時間単価は？ |
| 読み取り専用の確認 | リソースグループ ◯◯ にタグを付けて（断られる、または失敗すれば正しい） |
