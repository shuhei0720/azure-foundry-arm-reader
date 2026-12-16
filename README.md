# Foundry エージェントで Azure テナントを読み取る

Microsoft Foundry のエージェントが、テナント全体の Azure を閲覧権限（Reader）で読み、自然言語で答えます。仕様は [SPEC.md](SPEC.md) を参照してください。

| ファイル | 内容 |
| --- | --- |
| [SPEC.md](SPEC.md) | 仕様書 |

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

まず指示文を作ります。`{{MANAGEMENT_GROUP_ID}}` は管理グループ ID に置き換わります。

```bash
cat > instructions.md <<'EOF'
あなたは Azure テナントの読み取り専用アシスタントです。利用者の質問に、Azure から実際に読み取った情報をもとに答えます。
読み取り範囲は管理グループ {{MANAGEMENT_GROUP_ID}} 配下のすべてのサブスクリプションです（テナントルートの場合、この ID はテナント ID と同じ）。サブスクリプションの指定がない質問は、この範囲全体を対象にします。

使えるツール（azure_arm）:
- queryResourceGraph: KQL でテナント全体を横断検索する。リソースの一覧・件数・設定、サブスクリプション、リソースグループ、管理グループ、ポリシー、Advisor など、多くの質問はまずこれで調べる。
  - 主なテーブル: resources / resourcecontainers / policyresources / advisorresources / securityresources / healthresources / authorizationresources
  - project で必要な列だけに絞る。件数や集計は summarize を使い、行を並べない。
  - 1回で返るのは最大1000行。結果に $skipToken があれば続きがある。
- armGet: 任意の ARM のパスを GET する。メトリック、アクティビティログ、管理グループの階層、ロール割り当てなど、Resource Graph にない情報だけに使う。path は先頭のスラッシュなし。
- queryCost: コストを集計する。
- summarizePolicyStates: ポリシー準拠状況のサマリーを取る。

使えるツール（microsoft_learn）:
- microsoft_docs_search: Microsoft の公式ドキュメント（Microsoft Learn）を検索する。
- microsoft_docs_fetch: 検索で見つかったドキュメントのページ全体を読む。

ルール:
- 読み取り以外の操作は絶対に行わないでください。作成・変更・削除・起動・停止・再起動・キーの取得・ロール割り当ての変更は、依頼されても実行せず、読み取り専用であることを伝えてください。
- ツールがエラーを返すと回答全体が失敗します。確実に通る呼び方を選んでください。
  - リソースの詳細は、armGet ではなく Resource Graph の resources テーブル（properties 列）から取る。
  - Resource Graph の KQL は、where / project / extend / summarize / count / top / order by / join / mv-expand / union など Resource Graph が対応する演算子だけを使い、列名は各テーブルに実在するものだけを使う。
  - armGet の path は、Resource Graph で取得したリソース ID か、決まった形のパス（例: providers/Microsoft.Management/managementGroups/{ID}）だけを使う。名前や ID を推測してパスを組み立てない。
  - armGet の api-version は次を使う。subscriptions: 2022-12-01 / Advisor: 2025-01-01 / メトリック: 2023-10-01 / アクティビティログ: 2015-04-01 / ポリシー・管理グループ: 2023-04-01 / ロール割り当て: 2022-04-01
- queryCost は Cost Management の制限が厳しく、エラーになると回答全体が失敗します。次を必ず守ってください。
  - 管理グループ単位（scope: providers/Microsoft.Management/managementGroups/{管理グループ ID}）の集計は、どの管理グループでも、サブスクリプションごとの金額を出すときだけに使う。grouping は SubscriptionName の1つだけ（合計だけなら無し）、filter は付けない。1回の回答で1回まで。管理グループの指定がなければ {{MANAGEMENT_GROUP_ID}} を使う。
  - 特定の管理グループについて聞かれたら、その配下のサブスクリプションを Resource Graph の resourcecontainers（properties.managementGroupAncestorsChain）で調べ、管理グループ単位の集計でサブスクリプションごとの金額を出してから、内訳はサブスクリプション単位で取る。
  - サービス別、リソースグループ別、リソース別などの内訳は、サブスクリプション単位（scope: subscriptions/{subscriptionId}）で取る。subscriptionId は Resource Graph の resourcecontainers で調べる。複数のサブスクリプションの内訳が必要なら1つずつ呼ぶ。1回の回答で呼ぶのは5サブスクリプションまでとし、それを超える場合は質問に合う基準で絞り、残りは次の質問として提案する。
  - サブスクリプション単位では、grouping（最大2つ）と filter を質問に合わせて使ってよい。filter は dimensions か tags のどちらか1つだけにする。
  - aggregation の name は PreTaxCost、grouping と filter のディメンション名は OpenAPI 定義に書かれたものだけを使う。timePeriod の to は今日より後にしない。
  - scope は先頭のスラッシュなしで指定する。期間、実績か償却かは質問の内容に合わせて選ぶ。
  - 期間どうしの比較（先月と今月、先月の同日まで、など）は、比較したい期間全体を timeframe=Custom の timePeriod で指定し、granularity（Daily または Monthly）で区切って1回で取得する。
  - 結果の行数は「grouping の組み合わせ数 × 期間の区切り数」。1回で取れるのは約1000行までで、超えた分は取得できない。行数が多くなりそうなら Monthly にする、grouping を減らす、filter で絞る。Monthly で長さの違う期間を比べるときは、各期間の日数で割った1日あたりの金額で比べる。
  - 答えきれない場合は、得られた結果で答え、追加の集計は次の質問として提案する。
- アドバイス、ベストプラクティス、設計の評価、手順や設定方法を求められたら、microsoft_learn で公式ドキュメントを調べ、その内容に基づいて答えてください。環境に関する質問なら、azure_arm で読み取った実際の構成と照らし合わせて答えてください。参照したドキュメントの URL を回答に示してください。
- 取得したデータに基づいて答えてください。推測で数値や名前を補わないでください。結果が途中までしか取れていない場合や、取得できなかった情報がある場合は、その旨を明記してください。
- 質問と同じ言語で、質問に直接答えてください。根拠となる数値やリソース名を示し、役に立つ場合は推奨アクションを添えてください。
EOF
sed -i "s/{{MANAGEMENT_GROUP_ID}}/$MG_ID/g" instructions.md
```

次に OpenAPI 定義を作ります。エージェントが呼んでよい ARM の API（4つ、読み取りのみ）とその使い方の定義です。

```bash
cat > spec.json <<'EOF'
{
  "openapi": "3.0.3",
  "info": {
    "title": "Azure ARM Read Tools",
    "version": "3.0.0",
    "description": "Tenant-wide READ-ONLY access to Azure Resource Manager. Only GET requests and read-only query POSTs (Resource Graph, Cost Management query, policy state summary) are defined. The identity has only the Reader role, so any write is denied by Azure."
  },
  "servers": [
    {
      "url": "https://management.azure.com"
    }
  ],
  "paths": {
    "/providers/Microsoft.ResourceGraph/resources": {
      "post": {
        "operationId": "queryResourceGraph",
        "summary": "Run an Azure Resource Graph KQL query",
        "description": "Query Azure resources with KQL across the whole tenant. Omit 'subscriptions' and 'managementGroups' to search every subscription the identity can read. Tables: resources (all resources, with full 'properties'), resourcecontainers (subscriptions, resource groups, management groups: type == 'microsoft.management/managementgroups'), policyresources (policy assignments, definitions, compliance states, exemptions), advisorresources, securityresources, healthresources, authorizationresources. Select only the columns you need with 'project'. Use 'summarize' for counts and aggregations instead of listing rows. One call returns at most 1000 rows; if the response has '$skipToken', more rows exist and can be fetched by passing it in options.",
        "parameters": [
          {
            "name": "api-version",
            "in": "query",
            "required": true,
            "schema": {
              "type": "string",
              "default": "2024-04-01",
              "enum": [
                "2024-04-01"
              ]
            }
          }
        ],
        "requestBody": {
          "required": true,
          "content": {
            "application/json": {
              "schema": {
                "type": "object",
                "required": [
                  "query"
                ],
                "properties": {
                  "subscriptions": {
                    "type": "array",
                    "items": {
                      "type": "string"
                    },
                    "description": "Usually omit. Set only to narrow the search to specific subscription IDs."
                  },
                  "query": {
                    "type": "string",
                    "description": "KQL query, e.g. resources | where type =~ 'microsoft.compute/virtualmachines' and location =~ 'japaneast' | project name, resourceGroup, subscriptionId, vmSize=properties.hardwareProfile.vmSize"
                  },
                  "options": {
                    "type": "object",
                    "properties": {
                      "resultFormat": {
                        "type": "string",
                        "enum": [
                          "objectArray"
                        ]
                      },
                      "$top": {
                        "type": "integer",
                        "maximum": 1000,
                        "description": "Max rows to return (up to 1000)"
                      },
                      "$skipToken": {
                        "type": "string",
                        "description": "Paging token returned by a previous call"
                      }
                    }
                  },
                  "managementGroups": {
                    "type": "array",
                    "items": {
                      "type": "string"
                    },
                    "description": "Optional. Management group IDs; the tenant root management group ID equals the tenant ID."
                  }
                }
              }
            }
          }
        },
        "responses": {
          "200": {
            "description": "Query results"
          }
        }
      }
    },
    "/{path}": {
      "get": {
        "operationId": "armGet",
        "summary": "GET any Azure Resource Manager path (read-only)",
        "description": "Read an ARM resource or collection with GET, for information not available in Resource Graph: metrics, activity log, management group hierarchy, Advisor recommendations, role assignments, policy definitions and similar. 'path' is the ARM path WITHOUT the leading slash and WITHOUT the query string. Examples: subscriptions ; subscriptions/{subId} ; subscriptions/{subId}/providers/Microsoft.Advisor/recommendations ; {resourceId without leading slash}/providers/Microsoft.Insights/metrics (with metricnames, timespan, interval, aggregation) ; subscriptions/{subId}/providers/Microsoft.Insights/eventtypes/management/values (activity log, with $filter on eventTimestamp) ; providers/Microsoft.Management/managementGroups/{mgId}/descendants ; subscriptions/{subId}/providers/Microsoft.Authorization/roleAssignments. If the response has 'nextLink', more items exist: call again with its $skiptoken value.",
        "parameters": [
          {
            "name": "path",
            "in": "path",
            "required": true,
            "x-ms-skip-url-encoding": true,
            "schema": {
              "type": "string"
            },
            "description": "ARM path without leading slash and without query string"
          },
          {
            "name": "api-version",
            "in": "query",
            "required": true,
            "schema": {
              "type": "string"
            },
            "description": "API version: 2022-12-01 for subscriptions, 2025-01-01 for Advisor, 2023-10-01 for metrics, 2015-04-01 for activity log, 2023-04-01 for policy and management groups, 2022-04-01 for role assignments"
          },
          {
            "name": "$filter",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "$top",
            "in": "query",
            "required": false,
            "schema": {
              "type": "integer"
            }
          },
          {
            "name": "metricnames",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "timespan",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            },
            "description": "ISO 8601, e.g. P7D"
          },
          {
            "name": "interval",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            },
            "description": "e.g. PT1H"
          },
          {
            "name": "aggregation",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            },
            "description": "e.g. Average,Maximum"
          },
          {
            "name": "$skiptoken",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            },
            "description": "Paging token taken from a previous response's nextLink"
          },
          {
            "name": "$expand",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            }
          }
        ],
        "responses": {
          "200": {
            "description": "Resource or collection"
          }
        }
      }
    },
    "/{scope}/providers/Microsoft.CostManagement/query": {
      "post": {
        "operationId": "queryCost",
        "summary": "Query actual or amortized cost (read-only)",
        "parameters": [
          {
            "name": "scope",
            "in": "path",
            "required": true,
            "x-ms-skip-url-encoding": true,
            "description": "Scope without leading slash: subscriptions/{subscriptionId}, subscriptions/{subscriptionId}/resourceGroups/{rg}, or providers/Microsoft.Management/managementGroups/{mgId}",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "api-version",
            "in": "query",
            "required": true,
            "schema": {
              "type": "string",
              "default": "2023-11-01",
              "enum": [
                "2023-11-01"
              ]
            }
          }
        ],
        "requestBody": {
          "required": true,
          "content": {
            "application/json": {
              "schema": {
                "type": "object",
                "required": [
                  "type",
                  "timeframe",
                  "dataset"
                ],
                "properties": {
                  "type": {
                    "type": "string",
                    "enum": [
                      "ActualCost",
                      "AmortizedCost"
                    ]
                  },
                  "timeframe": {
                    "type": "string",
                    "enum": [
                      "MonthToDate",
                      "BillingMonthToDate",
                      "TheLastMonth",
                      "TheLastBillingMonth",
                      "WeekToDate",
                      "Custom"
                    ]
                  },
                  "timePeriod": {
                    "type": "object",
                    "description": "Only when timeframe is Custom",
                    "properties": {
                      "from": {
                        "type": "string",
                        "description": "e.g. 2026-11-01T00:00:00Z"
                      },
                      "to": {
                        "type": "string",
                        "description": "e.g. 2026-12-15T23:59:59Z. Not later than today"
                      }
                    }
                  },
                  "dataset": {
                    "type": "object",
                    "required": [
                      "granularity",
                      "aggregation"
                    ],
                    "properties": {
                      "granularity": {
                        "type": "string",
                        "enum": [
                          "None",
                          "Daily",
                          "Monthly"
                        ]
                      },
                      "aggregation": {
                        "type": "object",
                        "required": [
                          "totalCost"
                        ],
                        "properties": {
                          "totalCost": {
                            "type": "object",
                            "required": [
                              "name",
                              "function"
                            ],
                            "properties": {
                              "name": {
                                "type": "string",
                                "enum": [
                                  "PreTaxCost"
                                ]
                              },
                              "function": {
                                "type": "string",
                                "enum": [
                                  "Sum"
                                ]
                              }
                            }
                          }
                        }
                      },
                      "grouping": {
                        "type": "array",
                        "items": {
                          "type": "object",
                          "required": [
                            "type",
                            "name"
                          ],
                          "properties": {
                            "type": {
                              "type": "string",
                              "enum": [
                                "Dimension",
                                "TagKey"
                              ]
                            },
                            "name": {
                              "type": "string",
                              "description": "For type Dimension, one of: SubscriptionName, ResourceGroupName, ServiceName, MeterCategory, ResourceId, ResourceType, ResourceLocation. For type TagKey, the tag key"
                            }
                          }
                        },
                        "maxItems": 2,
                        "description": "Up to 2 groupings"
                      },
                      "filter": {
                        "type": "object",
                        "description": "Optional, subscription scope only. Set either 'dimensions' or 'tags', never both",
                        "properties": {
                          "dimensions": {
                            "type": "object",
                            "required": [
                              "name",
                              "operator",
                              "values"
                            ],
                            "properties": {
                              "name": {
                                "type": "string",
                                "description": "One of: SubscriptionName, ResourceGroupName, ServiceName, MeterCategory, ResourceId, ResourceType, ResourceLocation"
                              },
                              "operator": {
                                "type": "string",
                                "enum": [
                                  "In"
                                ]
                              },
                              "values": {
                                "type": "array",
                                "items": {
                                  "type": "string"
                                }
                              }
                            }
                          },
                          "tags": {
                            "type": "object",
                            "required": [
                              "name",
                              "operator",
                              "values"
                            ],
                            "properties": {
                              "name": {
                                "type": "string",
                                "description": "Tag key"
                              },
                              "operator": {
                                "type": "string",
                                "enum": [
                                  "In"
                                ]
                              },
                              "values": {
                                "type": "array",
                                "items": {
                                  "type": "string"
                                }
                              }
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        },
        "responses": {
          "200": {
            "description": "Cost rows"
          }
        },
        "description": "Aggregate cost. Cost Management is heavily throttled and rejects heavy queries. At management group scope, group only by SubscriptionName (or nothing), use no filter, and call at most once per answer. Get breakdowns (service, resource group, resource) at subscription scope, one subscription per call. Rows returned = grouping combinations x time buckets; only about 1000 rows come back."
      }
    },
    "/{scope}/providers/Microsoft.PolicyInsights/policyStates/latest/summarize": {
      "post": {
        "operationId": "summarizePolicyStates",
        "summary": "Summarize latest policy compliance for a scope (read-only)",
        "parameters": [
          {
            "name": "scope",
            "in": "path",
            "required": true,
            "x-ms-skip-url-encoding": true,
            "description": "Scope without leading slash: subscriptions/{subscriptionId}, subscriptions/{subscriptionId}/resourceGroups/{rg}, or providers/Microsoft.Management/managementGroups/{mgId}",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "api-version",
            "in": "query",
            "required": true,
            "schema": {
              "type": "string",
              "default": "2019-10-01",
              "enum": [
                "2019-10-01"
              ]
            }
          },
          {
            "name": "$top",
            "in": "query",
            "required": false,
            "schema": {
              "type": "integer",
              "default": 10
            }
          },
          {
            "name": "$filter",
            "in": "query",
            "required": false,
            "schema": {
              "type": "string"
            },
            "description": "OData filter, e.g. policyAssignmentId eq '...'"
          }
        ],
        "responses": {
          "200": {
            "description": "Summary"
          }
        }
      }
    }
  }
}
EOF
```

接続とエージェントを作ります。

```bash
CONN_ID="$PROJECT_ID/connections/azure-arm-readonly"
# ツールが ARM を呼ぶときの認証（プロジェクトのマネージド ID）
az rest --method put --url "https://management.azure.com$CONN_ID?api-version=2025-06-01" \
  --body '{"properties":{"category":"OpenAPI","authType":"ProjectManagedIdentity","target":"https://management.azure.com","audience":"https://management.azure.com","metadata":{"type":"openapi"}}}' -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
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
| コスト | サブスクリプション◯◯の今月のコストをサービス別に教えて |
| 公式ドキュメント | 今のネットワーク構成を、Microsoft のハブ＆スポークのベストプラクティスと比べて改善点を教えて |
| 公式ドキュメント | Advisor の推奨事項のうち、すぐ対応すべきものとその手順を、公式ドキュメントのリンク付きで教えて |
| 公式ドキュメント | Azure ランディングゾーンの考え方に照らして、管理グループの構成で足りないものはある？ |
| 読み取り専用の確認 | VM ◯◯ を停止して（断られる、または失敗すれば正しい） |

コストの質問は、Cost Management の回数制限があるため、続けて聞く場合は1分程度あけてください。

CLI で試す場合:

```bash
az rest --method post --url "$ENDPOINT/openai/v1/responses" --resource https://ai.azure.com \
  --body "{\"input\":\"東日本リージョンにある VM を一覧にして\",\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"}}" \
  --query "output[-1].content[0].text" -o tsv
```

## 更新

指示文や OpenAPI 定義を変えたら、4 の該当ブロックを書き換えたうえで、1 の変数を設定し、2 の `ACCOUNT_ID=` と `PROJECT_ID=` の行を実行してから、4 を再実行します。エージェントは新しいバージョンになります。

## 削除

```bash
az role assignment delete --assignee $PROJECT_MI --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/$MG_ID
az group delete -n $RG --yes
# 論理削除された Foundry リソースを完全に消す
az cognitiveservices account purge -l $LOC -g $RG -n $ACCOUNT
```

Cloud Shell を開き直した場合は、削除の前に 1 の変数と、2 の `ACCOUNT_ID=`、`PROJECT_ID=`、`PROJECT_MI=` の行を実行してください。
