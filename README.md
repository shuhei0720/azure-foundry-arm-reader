# Foundry エージェントで Azure テナントを読み取る

Foundry のエージェントがテナント全体の Azure を読み取り、Microsoft Learn の公式ドキュメントも参照して質問に答えます。仕様は [SPEC.md](SPEC.md) を参照してください。

## 構築手順

[Azure Cloud Shell](https://shell.azure.com) の Bash で上から順に実行します。

必要な権限：サブスクリプションの所有者、テナントルート管理グループのユーザーアクセス管理者

### 1. 変数を決める

```bash
SUB="<サブスクリプション名または ID>"
RG="rg-arm-reader"
LOC="japaneast"
# 全世界で一意な名前にする
ACCOUNT="armreader-$(date +%s)"
PROJECT="arm-reader"
AGENT="azure-arm-reader"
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
# エージェントはこの権限で読み取る
az role assignment create --assignee-object-id $PROJECT_MI --assignee-principal-type ServicePrincipal \
  --role "Reader" --scope /providers/Microsoft.Management/managementGroups/$MG_ID -o none
```

### 4. ARM 用の接続とエージェントを作る

指示文を作ります。

```bash
cat > instructions.md <<'EOF'
あなたは Azure テナントを調べる読み取り専用のアシスタントです。
- 対象は管理グループ {{MANAGEMENT_GROUP_ID}} 配下のすべてのサブスクリプションです。範囲の指定がない質問は全体を対象にします。
- azure_arm で実際のデータを読み、その結果に基づいて答えてください。取得できなかった情報は、その旨を書いてください。
- 作成・変更・削除・起動・停止などの操作は、依頼されても行わず、読み取り専用であることを伝えてください。
- アドバイスやベストプラクティスを求められたら、microsoft_learn で公式ドキュメントを調べ、実際の構成と照らし合わせて答え、参照した URL を示してください。
- ツールの呼び出しは1回の回答で5回までにし、足りなければその時点の結果で答えて、続きは次の質問として提案してください。
- 質問と同じ言語で答えてください。
EOF
sed -i "s/{{MANAGEMENT_GROUP_ID}}/$MG_ID/g" instructions.md
```

OpenAPI 定義を作ります。

```bash
cat > spec.json <<'EOF'
{
  "openapi": "3.0.3",
  "info": {
    "title": "Azure ARM Read Tools",
    "version": "4.0.0",
    "description": "Read-only access to Azure Resource Manager. Only GET requests and read-only query POSTs (Resource Graph, Cost Management query) are defined. The identity has only the Reader role, so any write is denied by Azure."
  },
  "servers": [
    {
      "url": "https://management.azure.com"
    }
  ],
  "paths": {
    "/providers/Microsoft.ResourceGraph/resources?api-version=2024-04-01": {
      "post": {
        "operationId": "queryResourceGraph",
        "summary": "Run an Azure Resource Graph KQL query over every readable subscription",
        "description": "Answers most questions: resources and their settings, subscriptions, resource groups, management groups, policies and compliance, role assignments, Advisor, Defender for Cloud, resource health, and resource changes of the last 14 days. Also gives the current UTC time: resourcecontainers | take 1 | project nowUtc=now()",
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
                  "query": {
                    "type": "string",
                    "description": "KQL. Tables: resources, resourcecontainers (subscriptions, resource groups, management groups), policyresources (policy assignments, definitions, compliance states), authorizationresources (role assignments, role definitions), advisorresources, securityresources, healthresources, recoveryservicesresources (backup protected items), resourcechanges (creates, updates and deletes of the last 14 days; who: properties.changeAttributes.changedBy). Every table has only these columns: id, name, type, kind, location, resourceGroup, subscriptionId, managedBy, sku, plan, properties, tags, identity, zones, tenantId; everything else is inside properties. Supported operators: where, project, extend, summarize, count, distinct, top, take, order by, join, union, mv-expand, parse (no let, lookup, print, range, serialize, evaluate). String comparisons: ==, =~, !=, !~, has, !has, contains, !contains, startswith, endswith, in~, !in~, matches regex; negate anything else with not(...). Wrap properties.* and tags.* values in tostring(), toint(), todouble() or todatetime() when used in summarize by, order by, top, join or distinct. Create new columns only in project, extend or summarize, with two-word camelCase names such as vmCount or recTitle (single words like title, count, kind, to are KQL keywords). distinct, order by and top accept existing column names only: write extend roleName=tostring(properties.roleName) | distinct name, roleName, not distinct name, roleName=tostring(properties.roleName). Project only the columns you need and use summarize for counts. Example: resources | where type =~ 'microsoft.compute/virtualmachines' | project name, resourceGroup, subscriptionId, vmSize=tostring(properties.hardwareProfile.vmSize)"
                  },
                  "options": {
                    "type": "object",
                    "properties": {
                      "$top": {
                        "type": "integer",
                        "maximum": 1000,
                        "description": "Max rows to return (up to 1000)"
                      },
                      "$skipToken": {
                        "type": "string",
                        "description": "The $skipToken of the previous response, to get the next rows"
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
            "description": "Query results"
          }
        }
      }
    },
    "/subscriptions/{subscriptionId}/providers/Microsoft.CostManagement/query?api-version=2023-11-01": {
      "post": {
        "operationId": "queryCost",
        "summary": "Query the cost of one subscription (read-only)",
        "description": "One subscription per call. For several subscriptions or a whole management group, use queryCostManagementGroup instead when the subscriptions are EA (one call covers every subscription). Cost Management fails for subscriptions created in the last 2 days and for unsupported offers, so first list subscriptions with this Resource Graph query, call only those with costReady = true, and say the cost of the others is not available: resourcecontainers | where type =~ 'microsoft.resources/subscriptions' | project subscriptionId, subName=name, quotaId=tostring(properties.subscriptionPolicies.quotaId) | join kind=leftouter (resourcecontainerchanges | where tostring(properties.changeType) == 'Create' and tostring(properties.targetResourceType) == 'microsoft.resources/subscriptions' | project subscriptionId, createdAt=todatetime(properties.changeAttributes.timestamp)) on subscriptionId | extend costReady = (isnull(createdAt) or createdAt < ago(2d)) and not(quotaId matches regex '^(Sponsored|AzureForStudents|DreamSpark|Default)') | project subscriptionId, subName, costReady . Cost Management allows only 4 calls per minute per subscription and about 20 per tenant, so per answer call each subscription at most 3 times and at most 10 times in total. Compare periods in one call: a Custom timePeriod covering all of them with Daily or Monthly granularity. Rows = grouping combinations x time buckets; about 1000 rows come back at most.",
        "parameters": [
          {
            "name": "subscriptionId",
            "in": "path",
            "required": true,
            "description": "Subscription ID (GUID) with costReady = true",
            "schema": {
              "type": "string",
              "format": "uuid"
            }
          },
          {
            "name": "ClientType",
            "in": "header",
            "required": true,
            "description": "Fixed value",
            "schema": {
              "type": "string",
              "enum": [
                "AzureArmReaderAgent"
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
                      "Custom"
                    ]
                  },
                  "timePeriod": {
                    "type": "object",
                    "description": "Required when timeframe is Custom; omit otherwise. At most 1 year long",
                    "required": [
                      "from",
                      "to"
                    ],
                    "properties": {
                      "from": {
                        "type": "string",
                        "description": "e.g. 2026-11-01T00:00:00Z"
                      },
                      "to": {
                        "type": "string",
                        "description": "e.g. 2026-12-15T23:59:59Z"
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
                        "maxItems": 2,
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
                              "description": "For Dimension one of ResourceGroupName, ServiceName, MeterCategory, ResourceId, ResourceType, ResourceLocation. For TagKey the tag key, e.g. env"
                            }
                          }
                        }
                      },
                      "filter": {
                        "type": "object",
                        "description": "Optional. Exactly one of dimensions or tags",
                        "maxProperties": 1,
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
                                "enum": [
                                  "ResourceGroupName",
                                  "ServiceName",
                                  "MeterCategory",
                                  "ResourceId",
                                  "ResourceType",
                                  "ResourceLocation"
                                ]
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
        }
      }
    },
    "/providers/Microsoft.Management/managementGroups/{managementGroupId}/providers/Microsoft.CostManagement/query?api-version=2023-11-01": {
      "post": {
        "operationId": "queryCostManagementGroup",
        "summary": "Query the cost of all subscriptions under a management group in one call (read-only)",
        "description": "Use this for cost across several subscriptions or a management group: one call covers every subscription under it, so do not call queryCost per subscription for that. It works only for Enterprise Agreement (EA) subscriptions (quotaId starting with EnterpriseAgreement or MSDNDevTest); for other agreements it fails. Check first with this Resource Graph query (replace <MG_ID>): resourcecontainers | where type =~ 'microsoft.resources/subscriptions' | mv-expand mg = properties.managementGroupAncestorsChain | where tostring(mg.name) =~ '<MG_ID>' | summarize total = count(), ea = countif(tostring(properties.subscriptionPolicies.quotaId) startswith 'EnterpriseAgreement' or tostring(properties.subscriptionPolicies.quotaId) startswith 'MSDNDevTest') . Call it only when ea > 0; the result covers only the EA subscriptions. When ea == 0, use queryCost per subscription. Group by SubscriptionName for per-subscription amounts, and by ServiceName or ResourceGroupName for breakdowns. To look inside specific subscriptions, filter by SubscriptionId. At most 5 calls per answer. Compare periods in one call: a Custom timePeriod covering all of them with Daily or Monthly granularity. Rows = grouping combinations x time buckets; about 1000 rows come back at most, so with many resource groups first find the top subscriptions and then filter by their SubscriptionId.",
        "parameters": [
          {
            "name": "managementGroupId",
            "in": "path",
            "required": true,
            "description": "Management group ID (the name, not the display name; look it up in Resource Graph: resourcecontainers | where type =~ 'microsoft.management/managementgroups' | project name, displayName=properties.displayName). The default scope is the tenant root, whose ID is the tenant ID",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "ClientType",
            "in": "header",
            "required": true,
            "description": "Fixed value",
            "schema": {
              "type": "string",
              "enum": [
                "AzureArmReaderAgent"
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
                      "Custom"
                    ]
                  },
                  "timePeriod": {
                    "type": "object",
                    "description": "Required when timeframe is Custom; omit otherwise. At most 1 year long",
                    "required": [
                      "from",
                      "to"
                    ],
                    "properties": {
                      "from": {
                        "type": "string",
                        "description": "e.g. 2026-11-01T00:00:00Z"
                      },
                      "to": {
                        "type": "string",
                        "description": "e.g. 2026-12-15T23:59:59Z"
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
                        "maxItems": 2,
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
                              "description": "For Dimension one of SubscriptionName, SubscriptionId, ResourceGroupName, ServiceName, MeterCategory, ResourceType, ResourceLocation. For TagKey the tag key, e.g. env"
                            }
                          }
                        }
                      },
                      "filter": {
                        "type": "object",
                        "description": "Optional. Exactly one of dimensions or tags",
                        "maxProperties": 1,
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
                                "enum": [
                                  "SubscriptionId",
                                  "SubscriptionName",
                                  "ResourceGroupName",
                                  "ServiceName",
                                  "MeterCategory",
                                  "ResourceType",
                                  "ResourceLocation"
                                ]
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
        }
      }
    },
    "/{resourceId}/providers/Microsoft.Insights/metricDefinitions?api-version=2018-01-01": {
      "get": {
        "operationId": "listMetricDefinitions",
        "summary": "List the metric names a resource supports",
        "description": "Call before getMetrics to get valid metric names for the resource.",
        "parameters": [
          {
            "name": "resourceId",
            "in": "path",
            "required": true,
            "x-ms-skip-url-encoding": true,
            "description": "Resource ID from Resource Graph, without the leading slash (subscriptions/...)",
            "schema": {
              "type": "string",
              "pattern": "^subscriptions/"
            }
          }
        ],
        "responses": {
          "200": {
            "description": "Metric definitions"
          }
        }
      }
    },
    "/{resourceId}/providers/Microsoft.Insights/metrics?api-version=2023-10-01&aggregation=Average,Minimum,Maximum,Total,Count": {
      "get": {
        "operationId": "getMetrics",
        "summary": "Get metric values of a resource (Average, Minimum, Maximum, Total, Count)",
        "parameters": [
          {
            "name": "resourceId",
            "in": "path",
            "required": true,
            "x-ms-skip-url-encoding": true,
            "description": "Resource ID from Resource Graph, without the leading slash (subscriptions/...)",
            "schema": {
              "type": "string",
              "pattern": "^subscriptions/"
            }
          },
          {
            "name": "metricnames",
            "in": "query",
            "required": true,
            "description": "Comma-separated metric names exactly as returned by listMetricDefinitions (name.value)",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "timespan",
            "in": "query",
            "required": true,
            "description": "ISO 8601 duration ending now, e.g. PT24H or P7D (up to P30D)",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "interval",
            "in": "query",
            "required": true,
            "description": "FULL returns one value for the whole timespan",
            "schema": {
              "type": "string",
              "enum": [
                "FULL",
                "PT5M",
                "PT1H",
                "P1D"
              ]
            }
          }
        ],
        "responses": {
          "200": {
            "description": "Metric values"
          }
        }
      }
    },
    "/subscriptions/{subscriptionId}/providers/Microsoft.Insights/eventtypes/management/values?api-version=2015-04-01&$select=eventTimestamp,operationName,status,caller,resourceGroupName,resourceId": {
      "get": {
        "operationId": "getActivityLog",
        "summary": "Get the activity log of one subscription (last 90 days, including failed operations). Responses are large: for changes within 14 days use resourcechanges in Resource Graph",
        "parameters": [
          {
            "name": "subscriptionId",
            "in": "path",
            "required": true,
            "description": "Subscription ID (GUID) from resourcecontainers",
            "schema": {
              "type": "string",
              "format": "uuid"
            }
          },
          {
            "name": "$filter",
            "in": "query",
            "required": true,
            "description": "eventTimestamp ge '{start}' and eventTimestamp le '{end}' with start within the last 90 days, optionally followed by and-conditions using eq on resourceGroupName, resourceProvider, status or caller, e.g. ... and status eq 'Failed'. No other conditions are supported.",
            "schema": {
              "type": "string"
            }
          },
          {
            "name": "$top",
            "in": "query",
            "required": true,
            "description": "Max events to return (up to 50)",
            "schema": {
              "type": "integer",
              "maximum": 50
            }
          },
          {
            "name": "$skipToken",
            "in": "query",
            "required": false,
            "description": "The $skipToken value in the previous response's nextLink, to get more events",
            "schema": {
              "type": "string"
            }
          }
        ],
        "responses": {
          "200": {
            "description": "Events"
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
# マネージド ID で ARM に接続する
az rest --method put --url "https://management.azure.com$CONN_ID?api-version=2025-06-01" \
  --body '{"properties":{"category":"OpenAPI","authType":"ProjectManagedIdentity","target":"https://management.azure.com","audience":"https://management.azure.com","metadata":{"type":"openapi"}}}' -o none

ENDPOINT="https://$ACCOUNT.services.ai.azure.com/api/projects/$PROJECT"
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

az rest --method post --url "$ENDPOINT/agents/$AGENT/versions?api-version=v1" \
  --resource https://ai.azure.com --body @agent.json --query "{name:name,version:version}"
```

401・403 が出たら、数分待って最後のコマンドを再実行します。

### 5. 試す

[Foundry ポータル](https://ai.azure.com)でエージェント `azure-arm-reader` を開き、プレイグラウンドで質問します。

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

コストの質問を続けるときは1分ほどあけます。CLI の場合:

```bash
az rest --method post --url "$ENDPOINT/openai/v1/responses" --resource https://ai.azure.com \
  --body "{\"input\":\"今月のコストが多いサブスクリプション上位5つは？\",\"agent_reference\":{\"type\":\"agent_reference\",\"name\":\"$AGENT\"}}" \
  --query "output[-1].content[0].text" -o tsv
```

## 更新

Cloud Shell を開き直した場合（一時的な手順）は、`<Foundry リソース名>` を書き換えて実行します。

```bash
curl -sL https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/main/update.sh | bash -s a <Foundry リソース名>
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
