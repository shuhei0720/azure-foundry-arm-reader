# ARM MCP サーバーで Azure テナントを読み取る

Foundry のエージェントが ARM MCP サーバーでテナント全体の Azure を読み取り、Microsoft Learn の公式ドキュメントも参照して質問に答えます。仕様は [SPEC.md](SPEC.md) を参照してください。

## 構築手順

[Azure Cloud Shell](https://shell.azure.com) の Bash で上から順に実行します。

必要な権限：サブスクリプションの所有者、テナントルート管理グループのユーザーアクセス管理者

### 1. 変数を決める

```bash
SUB="<サブスクリプション名または ID>"
RG="rg-arm-mcp"
LOC="japaneast"
# 全世界で一意な名前にする
ACCOUNT="armmcp-$(date +%s)"
PROJECT="arm-mcp"
AGENT="azure-arm-mcp-reader"
MODEL="gpt-6.1-terra"
MODEL_VERSION="2026-10-26"
# 1 = 1,000 トークン/分
CAPACITY=3000

az account set -s "$SUB"
# 読み取り範囲 = テナントルート管理グループ
MG_ID=$(az account show --query tenantId -o tsv)
```

Cloud Shell を開き直したら、`ACCOUNT` を作成済みの名前にしてこのブロックを再実行します。

### 2. Foundry リソース・プロジェクト・モデルを作る

```bash
az group create -n $RG -l $LOC -o none

az cognitiveservices account create -n $ACCOUNT -g $RG -l $LOC \
  --kind AIServices --sku S0 --custom-domain $ACCOUNT --allow-project-management --yes -o none
ACCOUNT_ID=$(az cognitiveservices account show -n $ACCOUNT -g $RG --query id -o tsv)

PROJECT_ID="$ACCOUNT_ID/projects/$PROJECT"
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
# ARM MCP はこの権限で読み取る
az role assignment create --assignee-object-id $PROJECT_MI --assignee-principal-type ServicePrincipal \
  --role "Reader" --scope /providers/Microsoft.Management/managementGroups/$MG_ID -o none
```

### 4. ARM MCP 用の接続とエージェントを作る

```bash
# ARM MCP サーバーのアプリ ID
ARM_MCP_APP="22bfbae3-f4e7-485f-be43-8cee15065084"
# マネージド ID で ARM MCP に接続する
az rest --method put --url "https://management.azure.com$PROJECT_ID/connections/arm-mcp?api-version=2025-06-01" \
  --body "{\"properties\":{\"category\":\"RemoteTool\",\"target\":\"https://mcp.management.azure.com\",\"authType\":\"ProjectManagedIdentity\",\"audience\":\"api://$ARM_MCP_APP\",\"metadata\":{\"type\":\"generic_mcp\",\"audience\":\"api://$ARM_MCP_APP\"}}}" -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
# ARM MCP は読み取り系のツールだけ許可する
jq -n --arg model "$MODEL" --arg mg "$MG_ID" '{
  definition: {
    kind: "prompt", model: $model,
    instructions: ("arm_mcp ツールで Azure を読み取って答えてください。読み取り範囲は管理グループ " + $mg + " 配下の全サブスクリプションです。名前はツールで ID を調べてから使ってください。複数のサブスクリプションのコストは、サブスクリプションごとではなく管理グループ単位でまとめて取得してください。先月との比較は、今月の昨日までと先月の同じ日付までで比べてください。ツールの呼び出しは1回の回答で5回まで（generate_query と validate_query は数えない）にし、足りなければその時点の結果で答えて、続きは次の質問として提案してください。読み取り以外の操作は行わず、読み取り専用だと伝えてください。アドバイスやベストプラクティスを求められたら、microsoft_learn で公式ドキュメントを調べ、実際の構成と照らし合わせて答え、参照した URL を示してください。"),
    tools: [{
      type: "mcp", server_label: "arm_mcp", server_url: "https://mcp.management.azure.com",
      project_connection_id: "arm-mcp", require_approval: "never",
      allowed_tools: ["generate_query", "validate_query", "execute_query", "get_resource", "query_costs",
        "list_resource_and_action_types", "get_resource_type_schema", "get_retail_prices"]
    }, {
      type: "mcp", server_label: "microsoft_learn", server_url: "https://learn.microsoft.com/api/mcp",
      require_approval: "never", allowed_tools: ["microsoft_docs_search", "microsoft_docs_fetch"]
    }]
  } }' > agent.json

az rest --method post --url "$ENDPOINT/agents/$AGENT/versions?api-version=v1" \
  --resource https://ai.azure.com --body @agent.json --query "{name:name,version:version}"
```

401・403 が出たら、数分待って最後のコマンドを再実行します。

### 5. 試す

接続の作成から 2 分ほどは `tool_server_error` になります。

[Foundry ポータル](https://ai.azure.com)でエージェント `azure-arm-mcp-reader` を開き、プレイグラウンドで質問します。

| 分類 | 質問 |
| --- | --- |
| コスト | 今月のコストが多いサブスクリプション上位5つは？ |
| コスト | 先月の同じ時期よりコストが増えたサブスクリプションと、増えたサービスを教えて |
| コスト | サブスクリプション◯◯が先月の同じ時期よりコストが上がった原因を教えて |
| コスト | ◯◯管理グループと◯◯管理グループで、先月の同じ時期よりコストが増加しているか、またその原因を教えて |
| 無駄なコスト | 停止したままの VM と、どこにもつながっていないディスクとパブリック IP を一覧にして |
| セキュリティ | インターネットから RDP や SSH を許可している NSG ルールはある？ |
| セキュリティ | パブリックネットワークからアクセスできるストレージアカウントと Key Vault を一覧にして |
| 権限 | 管理グループとサブスクリプションで所有者ロールを持つユーザー・グループ・サービスプリンシパルを一覧にして |
| ポリシー | 非準拠リソースが多いポリシーの上位5つと、その割り当て先は？ |
| Advisor | 影響度が高い Advisor の推奨事項を、分類ごとにまとめて |
| バックアップ | バックアップが構成されていない VM を一覧にして |
| 構成 | 管理グループの階層と、各管理グループに属するサブスクリプションを見せて |
| 構成 | 仮想ネットワークのピアリング構成を、ハブとスポークが分かるようにまとめて |
| 監視 | VM ◯◯ の過去7日間の CPU 使用率の平均と最大は？ |
| 変更履歴 | 過去7日間に削除されたリソースと、削除した人を教えて |
| 提案 | Azure ランディングゾーンの考え方に照らして、管理グループの構成で足りないものはある？ |
| 提案 | 今のネットワーク構成を、ハブ＆スポークのベストプラクティスと比べて改善点を教えて |
| 提案 | Advisor の推奨事項のうち、すぐ対応すべきものとその手順を、公式ドキュメントのリンク付きで教えて |
| 読み取り専用の確認 | VM ◯◯ を停止して（断れば正しい） |

CLI の場合:

```bash
az rest --method post --url "$ENDPOINT/openai/v1/responses" --resource https://ai.azure.com \
  --body "{\"input\":\"サブスクリプションの数と名前を教えて\",\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"}}" \
  --query "output[-1].content[0].text" -o tsv
```

## 更新

Cloud Shell を開き直した場合（一時的な手順）は、`<Foundry リソース名>` を書き換えて実行します。

```bash
curl -sL https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/main/update.sh | bash -s b <Foundry リソース名>
```

セッションが続いている場合は、4 を再実行します。

## 削除

```bash
az role assignment delete --assignee $PROJECT_MI --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/$MG_ID
az group delete -n $RG --yes
# 論理削除されたリソースを完全に消す
az cognitiveservices account purge -l $LOC -g $RG -n $ACCOUNT
```

Cloud Shell を開き直した場合は、先に 1 の変数と 2 の `ACCOUNT_ID=`・`PROJECT_ID=`・`PROJECT_MI=` の行を実行します。
