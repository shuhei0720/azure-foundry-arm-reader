# ARM MCP サーバーで Azure テナントを読み取る

Teams のグループチャットで質問すると、Foundry のエージェントがテナント全体の Azure を読み取って、同じチャットに回答します。エージェントは ARM MCP サーバーで Azure を読み取り、Microsoft Learn の公式ドキュメントも参照します。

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

az account set -s "$SUB"
# 読み取り範囲 = テナントルート管理グループ
MG_ID=$(az account show --query tenantId -o tsv)

RG_ID="/subscriptions/$(az account show --query id -o tsv)/resourceGroups/$RG"
ACCOUNT_ID="$RG_ID/providers/Microsoft.CognitiveServices/accounts/$ACCOUNT"
PROJECT_ID="$ACCOUNT_ID/projects/$PROJECT"
LOGIC_APP_ID="$RG_ID/providers/Microsoft.Logic/workflows/$AGENT"
TEAMS_ID="$RG_ID/providers/Microsoft.Web/connections/teams"
ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
```

Cloud Shell を開き直したら、`ACCOUNT` を作成済みの名前にしてこのブロックを再実行します。

### 2. Foundry リソース・プロジェクト・モデルを作る

```bash
az provider register -n Microsoft.CognitiveServices --wait
az provider register -n Microsoft.Logic --wait
az provider register -n Microsoft.Web --wait
az group create -n $RG -l $LOC -o none

az cognitiveservices account create -n $ACCOUNT -g $RG -l $LOC \
  --kind AIServices --sku S0 --custom-domain $ACCOUNT --allow-project-management --yes -o none

az rest --method put --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" \
  --body "{\"location\":\"$LOC\",\"identity\":{\"type\":\"SystemAssigned\"},\"properties\":{}}" -o none
until [ "$(az rest --method get --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" --query properties.provisioningState -o tsv)" = "Succeeded" ]; do sleep 10; done
PROJECT_MI=$(az rest --method get --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" --query identity.principalId -o tsv)

# トークン/分の空き枠をすべて割り当てる（1 = 1,000 トークン/分）
CAPACITY=$(az cognitiveservices usage list -l $LOC \
  --query "[?name.value=='OpenAI.GlobalStandard.$MODEL'].[limit, currentValue]" -o tsv | awk '{printf "%d", $1 - $2}')
echo "容量: $CAPACITY"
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

# ARM MCP は読み取り系のツールだけ許可する
jq -n --arg model "$MODEL" --arg mg "$MG_ID" '{
  definition: {
    kind: "prompt", model: $model, reasoning: {effort: "medium"},
    instructions: ("arm_mcp ツールで Azure を読み取って答えてください。読み取れる全サブスクリプションが対象です。Resource Graph では管理グループやサブスクリプションで絞らずに検索してください（質問で指定されたときを除く）。名前はツールで ID を調べてから使ってください。サブスクリプションが多いため、Resource Graph では properties を丸ごと取得せず、必要な列だけを project してください。先に件数を確かめ、300件を超えるものは明細を取得せず、種類やサブスクリプションごとに summarize で集計して答えてください。変更や削除の履歴は resourcechanges で調べ、サブスクリプション全体のアクティビティログは取得しないでください。結果が途中で切れていたら続きを取得し、全サブスクリプションを漏れなく調べてください。複数のサブスクリプションのコストは、管理グループ " + $mg + " を scope にしてまとめて取得し、まず SubscriptionName だけで集計して全件を比べてください。サービス別の内訳は、増減の大きい20件だけを調べてください。一覧や該当するものを聞かれたら、上位だけに絞らず全件を答えてください。先月との比較は、今月の昨日までと先月の同じ日付までで比べてください。変更などの操作は行わず、頼まれたら読み取り専用だと伝えてください。アドバイスやベストプラクティスを求められたら、microsoft_learn で公式ドキュメントを調べ、実際の構成と照らし合わせて答え、参照した URL を示してください。"),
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

### 5. Teams のグループチャットにつなぐ

Teams で、質問用のグループチャットを作って名前を付けます。チャットのメンバーは全員、テナントの情報を質問できます。

Teams への接続を作ります。

```bash
az rest --method put --url "https://management.azure.com$TEAMS_ID?api-version=2016-06-01" \
  --body "{\"location\":\"$LOC\",\"properties\":{\"displayName\":\"teams\",\"api\":{\"id\":\"${RG_ID%/resourceGroups/*}/providers/Microsoft.Web/locations/$LOC/managedApis/teams\"}}}" -o none
```

Azure ポータルでリソースグループの `teams` を開き、「API 接続の編集」→「承認する」で、グループチャットのメンバーのアカウントでサインインして「保存」を押します。

`CHAT_NAME` をグループチャットの名前にして実行します。

```bash
CHAT_NAME="<グループチャットの名前>"
CHAT_ID=$(az rest --method post --url "https://management.azure.com$TEAMS_ID/dynamicInvoke?api-version=2016-06-01" \
  --body '{"request":{"method":"get","path":"/flowbot/actions/listchats/chattypes/group/topic/isDefined/expandmembers/false"}}' \
  | jq -r --arg name "$CHAT_NAME" '[.response.body.value[]? | select(.topic == $name) | .id][0] // empty')
echo "チャット ID: ${CHAT_ID:-見つかりません}"
```

チャット ID が表示されたら、Logic App を作ります。

```bash
# グループチャット全体を1つの会話として扱う
CONVERSATION_ID=$(az rest --method post --url "$ENDPOINT/openai/v1/conversations" --resource https://ai.azure.com --body '{}' --query id -o tsv)
AUTH='{"type": "ManagedServiceIdentity", "audience": "https://ai.azure.com"}'
TEAMS_HOST='{"connection": {"name": "@parameters('"'\$connections'"')['"'teams'"']['"'connectionId'"']"}}'
POST_PATH="/beta/teams/conversation/message/poster/Flow%20bot/location/Group%20chat"

cat > logicapp.json <<EOF
{
  "location": "$LOC",
  "identity": {"type": "SystemAssigned"},
  "properties": {
    "parameters": {"\$connections": {"value": {"teams": {
      "connectionId": "$TEAMS_ID", "connectionName": "teams",
      "id": "${RG_ID%/resourceGroups/*}/providers/Microsoft.Web/locations/$LOC/managedApis/teams"
    }}}},
    "definition": {
      "\$schema": "https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#",
      "contentVersion": "1.0.0.0",
      "parameters": {"\$connections": {"type": "Object", "defaultValue": {}}},
      "triggers": {
        "New_message": {
          "type": "ApiConnectionWebhook", "splitOn": "@triggerBody()?['value']",
          "inputs": {
            "host": $TEAMS_HOST, "path": "/beta/subscriptions/newmessagetrigger/threadType/groupchat",
            "body": {"notificationUrl": "@{listCallbackUrl()}", "chats": ["$CHAT_ID"]}
          }
        }
      },
      "actions": {
        "Message": {
          "type": "ApiConnection",
          "inputs": {
            "host": $TEAMS_HOST, "method": "post",
            "path": "/beta/teams/messages/@{encodeURIComponent(triggerBody()?['messageId'])}/messageType/groupchat",
            "body": {"recipient": "$CHAT_ID"}
          }
        },
        "Question": {
          "type": "Compose", "runAfter": {"Message": ["Succeeded"]},
          "inputs": "@trim(coalesce(body('Message')?['body']?['plainTextContent'], body('Message')?['body']?['content'], ''))"
        },
        "If_person": {
          "type": "If", "runAfter": {"Question": ["Succeeded"]},
          "expression": {"and": [
            {"not": {"equals": ["@coalesce(body('Message')?['from']?['user']?['id'], '')", ""]}},
            {"equals": ["@coalesce(body('Message')?['from']?['application']?['id'], '')", ""]},
            {"not": {"equals": ["@outputs('Question')", ""]}}
          ]},
          "actions": {
            "Working": {
              "type": "ApiConnection",
              "inputs": {
                "host": $TEAMS_HOST, "method": "post", "path": "$POST_PATH",
                "body": {"recipient": "$CHAT_ID", "messageBody": "<p>調べています。数分かかることがあります。</p>"}
              }
            },
            "History": {
              "type": "Http", "runAfter": {"Working": ["Succeeded", "Failed", "TimedOut"]},
              "inputs": {"method": "GET", "uri": "$ENDPOINT/openai/v1/conversations/$CONVERSATION_ID/items?limit=20&order=desc", "authentication": $AUTH}
            },
            "Recent": {
              "type": "Select", "runAfter": {"History": ["Succeeded"]},
              "inputs": {"from": "@body('History')?['data']", "select": {"role": "@item()?['role']", "text": "@take(coalesce(item()?['content']?[0]?['text'], ''), 3000)"}}
            },
            "Attempt": {
              "type": "Until", "runAfter": {"Recent": ["Succeeded", "Failed", "Skipped"]},
              "expression": "@equals(body('Get')?['status'], 'completed')",
              "limit": {"count": 3, "timeout": "PT3H"},
              "actions": {
                "Backoff": {
                  "type": "Wait",
                  "inputs": {"interval": {"count": "@if(equals(iterationIndexes('Attempt'), 0), 1, 60)", "unit": "Second"}}
                },
                "Start": {
                  "type": "Http", "runAfter": {"Backoff": ["Succeeded"]},
                  "inputs": {
                    "method": "POST", "uri": "$ENDPOINT/openai/v1/responses", "authentication": $AUTH,
                    "body": {
                      "agent_reference": {"type": "agent_reference", "name": "$AGENT"}, "background": true,
                      "input": "今日：@{convertFromUtc(utcNow(), 'Tokyo Standard Time', 'yyyy-MM-dd')}\n\n直近の会話（新しい順）：@{coalesce(body('Recent'), 'なし')}\n\n質問：@{outputs('Question')}\n\n回答の形式：Teams に投稿する HTML。タグは p、b、br、ul、ol、li、table、tr、th、td、a、code だけを使い、コードブロックで囲まない。長い表も省略せず、50 行ごとに表を分けて、間に <hr> を入れる。"
                    }
                  }
                },
                "Until_done": {
                  "type": "Until", "runAfter": {"Start": ["Succeeded"]},
                  "expression": "@not(contains(createArray('queued', 'in_progress'), body('Get')?['status']))",
                  "limit": {"count": 360, "timeout": "PT1H"},
                  "actions": {
                    "Delay": {"type": "Wait", "inputs": {"interval": {"count": 10, "unit": "Second"}}},
                    "Get": {
                      "type": "Http", "runAfter": {"Delay": ["Succeeded"]},
                      "inputs": {"method": "GET", "uri": "$ENDPOINT/openai/v1/responses/@{body('Start')['id']}", "authentication": $AUTH}
                    }
                  }
                }
              }
            },
            "Answer": {
              "type": "Compose", "runAfter": {"Attempt": ["Succeeded", "Failed", "TimedOut"]},
              "inputs": "@if(equals(body('Get')?['status'], 'completed'), last(body('Get')?['output'])?['content']?[0]?['text'], concat('<p>調べられませんでした。時間をおいて、もう一度質問してください。</p><p>', coalesce(body('Get')?['error']?['message'], body('Start')?['error']?['message'], ''), '</p>'))"
            },
            "Reply": {
              "type": "Foreach", "runAfter": {"Answer": ["Succeeded"]},
              "foreach": "@split(concat('<p><b>', body('Message')?['from']?['user']?['displayName'], ' さんの質問：', replace(replace(outputs('Question'), '&', '&amp;'), '<', '&lt;'), '</b></p>', outputs('Answer')), '<hr>')",
              "runtimeConfiguration": {"concurrency": {"repetitions": 1}},
              "actions": {
                "Post": {
                  "type": "ApiConnection",
                  "inputs": {
                    "host": $TEAMS_HOST, "method": "post", "path": "$POST_PATH",
                    "body": {"recipient": "$CHAT_ID", "messageBody": "@{item()}"}
                  }
                }
              }
            },
            "Reply_failed": {
              "type": "ApiConnection", "runAfter": {"Reply": ["Failed", "TimedOut"]},
              "inputs": {
                "host": $TEAMS_HOST, "method": "post", "path": "$POST_PATH",
                "body": {"recipient": "$CHAT_ID", "messageBody": "<p>回答の一部を投稿できませんでした。範囲を絞って質問してください。</p>"}
              }
            },
            "Save": {
              "type": "Http", "runAfter": {"Answer": ["Succeeded"]},
              "inputs": {
                "method": "POST", "uri": "$ENDPOINT/openai/v1/conversations/$CONVERSATION_ID/items", "authentication": $AUTH,
                "body": {"items": [
                  {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "@{outputs('Question')}"}]},
                  {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "@{outputs('Answer')}"}]}
                ]}
              }
            }
          }
        }
      }
    }
  }
}
EOF
az rest --method put --url "https://management.azure.com$LOGIC_APP_ID?api-version=2019-05-01" --body @logicapp.json -o none

LOGIC_APP_MI=$(az rest --method get --url "https://management.azure.com$LOGIC_APP_ID?api-version=2019-05-01" --query identity.principalId -o tsv)
# エージェントの呼び出しに必要
az role assignment create --assignee-object-id $LOGIC_APP_MI --assignee-principal-type ServicePrincipal \
  --role "Foundry User" --scope $ACCOUNT_ID -o none
```

### 6. 試す

権限が反映されるまで、数分は失敗することがあります。

Teams のグループチャットに質問を投稿すると、同じチャットに回答が投稿されます。続けて質問できます。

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
  --body "{\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"},\"input\":\"サブスクリプションの数と名前を教えて\"}" \
  | jq -r '.output[-1].content[0].text'
```

## 更新

1 を実行し、エージェントは 4、Logic App は 5 の `CHAT_NAME` 以降を書き換えて再実行します。

## 削除

1 を実行してから、次を実行します。

```bash
PROJECT_MI=$(az rest --method get --url "https://management.azure.com$PROJECT_ID?api-version=2025-06-01" --query identity.principalId -o tsv)
az role assignment delete --assignee $PROJECT_MI --role "Reader" --scope /providers/Microsoft.Management/managementGroups/$MG_ID
az group delete -n $RG --yes
# 論理削除されたリソースを完全に消す
az cognitiveservices account purge -l $LOC -g $RG -n $ACCOUNT
```
