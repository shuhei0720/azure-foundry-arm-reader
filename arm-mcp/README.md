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

Foundry ポータル（[ai.azure.com](https://ai.azure.com)）でプロジェクト `arm-mcp` のエージェント `azure-arm-mcp-reader` を開き、プレイグラウンドで質問します。質問の例は「実機で試した質問」を参照してください。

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

## 検証結果

2026-12-17 に実機（テナント testcojp596）で検証した結果。マネージド ID の構成は、新規作成したサブスクリプションで、テナントからテスト用のアプリ登録・サービスプリンシパル（ARM MCP のものも含む）を削除・完全消去した状態から、Azure 側の作業だけで動くことを確認した。上の構築手順は、別のサブスクリプションでコマンドをそのまま実行し、エージェントが答えるところまで確認した。

### 結論

Foundry のエージェントから、**プロジェクトのマネージド ID** で ARM MCP サーバーを使える。Entra 側の作業（アプリ登録、サービスプリンシパルの作成、ロールや同意の付与）は不要で、マネージド ID に Azure の Reader を付けるだけでよい。人のサインインも不要で、Logic Apps などの自動実行や Copilot Studio からも、Foundry のエージェント経由で使える。マネージド ID に Reader だけを付ければ、書き込みは Azure が拒否するので、読み取り専用も保証できる。

| 使い方 | 結果 |
| --- | --- |
| Foundry エージェント → ARM MCP（プロジェクトのマネージド ID） | 動く（推奨） |
| Logic Apps などの自動実行から Foundry エージェントを呼ぶ（検証では呼び出し元の代わりにアプリ登録のクライアント資格情報を使用。ARM MCP 側の認証はマネージド ID） | 動く |
| Foundry エージェント → ARM MCP（自前のアプリ登録で OAuth、利用者ごとにサインイン） | 動く |
| Foundry エージェント → ARM MCP（ユーザー委任 UserEntraToken） | 動かない（ツール一覧の取得で `tool_user_error`） |
| Copilot Studio → ARM MCP（直接、手動 OAuth） | 未検証（画面操作が必要） |

### マネージド ID でつなぐ仕組み

- Foundry は接続の audience（ARM MCP のアプリ ID `22bfbae3-f4e7-485f-be43-8cee15065084`）でマネージド ID のトークンを取り、ARM MCP に渡す。ARM MCP はアプリ用ロールの有無を問わず、このトークンを受け付ける。
- テナントに ARM MCP のサービスプリンシパルがない状態（`az ad sp create` を実行しておらず、削除済みの項目にも残っていない状態）でも、トークンは発行され、ARM MCP も動いた。実行後もサービスプリンシパルは作られない。公式ドキュメントの「サービスプリンシパルを作る」「`MCP.Access` を付ける」手順は、人がサインインするクライアント向けのもので、マネージド ID では不要。
- ARM MCP のアプリには、アプリ用ロール `MCP.Access`（ID `4dcbd7d1-79a8-4c54-bcaf-841e9ba166ca`）も定義されている。割り当てても動作は変わらなかった。
- ARM MCP は受け取った ID の権限（Azure RBAC）で ARM を呼ぶ。マネージド ID が Reader だけなら、書き込み系ツール（`create_or_update_resource_group` など）を呼んでも `AuthorizationFailed` で拒否される（実機で確認）。ARM から見た呼び出し元は「クライアント `22bfbae3-…`（ARM MCP）、オブジェクト ID はマネージド ID」になる。

### 実機で試した質問（マネージド ID・自前 OAuth の両方）

| 質問 | 結果 |
| --- | --- |
| サブスクリプションの数と名前 | 成功 |
| Foundry リソースの詳細（SKU、ネットワーク、ローカル認証） | 成功（get_resource） |
| サブスクリプションの今月のコストをサービス別に | 成功（query_costs） |
| 今月のコストが多いリソースグループ上位5つ（全サブスクリプション） | 成功（サブスクリプションごとに query_costs） |
| 同上（作成直後でコストデータがないサブスクリプションを含む） | 成功。そのサブスクリプションだけ取得できなかったと明記して回答 |
| 非準拠リソースが多いポリシー上位5つと割り当て先 | 成功 |
| Advisor のセキュリティ・信頼性の推奨事項 | 成功 |
| 所有者ロールが付いているユーザー・グループ | 成功 |
| 管理グループの階層と所属サブスクリプション | 成功 |
| リソースのメトリック（過去24時間の呼び出し回数） | 成功（get_resource でメトリックの API を呼ぶ） |
| VM の時間単価（小売価格） | 成功（get_retail_prices） |
| 存在しないリソースの詳細 | 成功（ツールのエラーが回答に含まれ、回答全体は止まらない） |
| タグを付けて（書き込み） | 断る。書き込み系ツールを許可しても Azure が拒否 |
| 過去24時間の削除操作（アクティビティログ） | 失敗（下記） |

1回の質問のトークン数は 5,000〜16,000 程度。

### 分かった挙動・制約

| 事象 | 内容 |
| --- | --- |
| ツールのエラーで回答が止まらない | ARM MCP はエラーをツールの結果（`isError`）として返すため、Foundry の回答全体は失敗しない。OpenAPI ツールは 4xx/5xx で回答全体が `tool_user_error` になるのと対照的（例：作成直後のサブスクリプションへのコスト取得が 404 になっても、ほかのサブスクリプションの結果で答える） |
| 大きな結果 | アクティビティログなど結果が大きい API は、そのままモデルに渡されてトークン/分の上限（429）を超える。`get_resource` の `queryParameters` の `$select` は反映されない（直接 ARM を呼ぶと絞れる） |
| 接続の作成直後 | 約 2 分は `tool_server_error`（424）になる。Foundry が接続情報を 2 分キャッシュするため。待てば直る |
| ユーザー委任（UserEntraToken） | 公式の対応一覧に `https://mcp.management.azure.com` が載っているが、audience・scopes・末尾のスラッシュを変えても、ツール一覧の取得で失敗した。同じ方式で Foundry MCP（`https://mcp.ai.azure.com`）は動いたので、ARM MCP との組み合わせの問題 |
| 自前の OAuth（OAuth2） | 最初の質問で `oauth_consent_request`（同意リンク）が返り、利用者がサインイン・同意すると使える。戻り先 URL は `https://global.consent.azure-apim.net/redirect/...`（接続を作ると発行される）をアプリ登録に追加する。利用者ごとのサインインが必要で、自動実行には使えない |
| ツールの説明 | ARM MCP は `list_skills` を先に呼ぶよう指示を返すが、現在のツール一覧に `list_skills` はない。動作には影響しなかった |
| モデル | gpt-6.2-sol は呼び出しに `safety_identifier` が必要（ない場合 400）。新規サブスクリプションでは GPT-6 系のクォータが 0 だったため gpt-5.4-mini で確認した。gpt-5.4-mini では「サブスクリプション1」のような名前を ID に変換せず聞き返すことがあった |

### Copilot Studio から使う場合

- **推奨**：Copilot Studio のエージェントに、この Foundry エージェントを接続先として追加する。ARM MCP への認証は Foundry のマネージド ID で行うため、Copilot Studio 側で ARM MCP の OAuth を設定しなくてよい。
- **直接つなぐ場合**（未検証）：Copilot Studio の MCP 追加で OAuth 2.0（手動）を選び、上の「自前の OAuth」と同じアプリ登録（`MCP.Access` の委任アクセス許可、シークレット）を使う。Foundry の自前 OAuth と同じく `global.consent.azure-apim.net` の同意基盤を使うため動く見込みはあるが、利用者ごとのサインインになり、読み取り専用は利用者の権限しだいになる。

### 参考

- ARM MCP 概要：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-overview
- 他のクライアントの設定：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-other-clients
- ツール一覧：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-tools
- Foundry の MCP 認証：https://learn.microsoft.com/azure/foundry/agents/how-to/mcp-authentication
- Foundry のユーザー委任の設定：https://learn.microsoft.com/azure/foundry/agents/how-to/configure-user-delegation
- GitHub（README・issue）：https://github.com/Azure/Azure-Resource-Manager-MCP

## 作業時の注意（利用者の好み）

- 利用者は日本語で、Windows の Azure Cloud Shell で作業する。返答は標準語で、普通の口調にする（関西弁にしない）。チャットに貼ったコマンドはコピペできないため、実行してほしいものはリポジトリに push する。
- ドキュメントは Confluence にコピーする。リポジトリのファイルを参照する手順（curl で raw を取るなど）や Mermaid 図は使わない。
- コメントは、コードを見て分からないところだけに付ける。
- 仕様書は仕様だけにする。検証結果や経緯は書かない。
- 余計なファイルは置かない。
- 読み取り以外の操作は絶対にさせない。
