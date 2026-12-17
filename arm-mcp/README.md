# ARM MCP サーバーの検証結果

2026-12-17 に実機（テナント testcojp596）で検証した結果。マネージド ID の構成は、新規作成したサブスクリプションで、テナントからテスト用のアプリ登録・サービスプリンシパル（ARM MCP のものも含む）を削除・完全消去した状態から、Azure 側の作業だけで動くことを確認した。

## 結論

Foundry のエージェントから、**プロジェクトのマネージド ID** で ARM MCP サーバーを使える。Entra 側の作業（アプリ登録、サービスプリンシパルの作成、ロールや同意の付与）は不要で、マネージド ID に Azure の Reader を付けるだけでよい。人のサインインも不要で、Logic Apps などの自動実行や Copilot Studio からも、Foundry のエージェント経由で使える。マネージド ID に Reader だけを付ければ、書き込みは Azure が拒否するので、読み取り専用も保証できる。

| 使い方 | 結果 |
| --- | --- |
| Foundry エージェント → ARM MCP（プロジェクトのマネージド ID） | 動く（推奨） |
| Logic Apps などの自動実行から Foundry エージェントを呼ぶ（検証では呼び出し元の代わりにアプリ登録のクライアント資格情報を使用。ARM MCP 側の認証はマネージド ID） | 動く |
| Foundry エージェント → ARM MCP（自前のアプリ登録で OAuth、利用者ごとにサインイン） | 動く |
| Foundry エージェント → ARM MCP（ユーザー委任 UserEntraToken） | 動かない（ツール一覧の取得で `tool_user_error`） |
| Copilot Studio → ARM MCP（直接、手動 OAuth） | 未検証（画面操作が必要） |

## マネージド ID でつなぐ仕組み

- Foundry は接続の audience（ARM MCP のアプリ ID `22bfbae3-f4e7-485f-be43-8cee15065084`）でマネージド ID のトークンを取り、ARM MCP に渡す。ARM MCP はアプリ用ロールの有無を問わず、このトークンを受け付ける。
- テナントに ARM MCP のサービスプリンシパルがない状態（`az ad sp create` を実行しておらず、削除済みの項目にも残っていない状態）でも、トークンは発行され、ARM MCP も動いた。実行後もサービスプリンシパルは作られない。公式ドキュメントの「サービスプリンシパルを作る」「`MCP.Access` を付ける」手順は、人がサインインするクライアント向けのもので、マネージド ID では不要。
- ARM MCP のアプリには、アプリ用ロール `MCP.Access`（ID `4dcbd7d1-79a8-4c54-bcaf-841e9ba166ca`）も定義されている。割り当てても動作は変わらなかった。
- ARM MCP は受け取った ID の権限（Azure RBAC）で ARM を呼ぶ。マネージド ID が Reader だけなら、書き込み系ツール（`create_or_update_resource_group` など）を呼んでも `AuthorizationFailed` で拒否される（実機で確認）。ARM から見た呼び出し元は「クライアント `22bfbae3-…`（ARM MCP）、オブジェクト ID はマネージド ID」になる。

## 構築手順（ルートの README の構築手順 1〜3 のあと）

ルートの README の手順 1〜3（Foundry リソース・プロジェクト・モデル、マネージド ID への Reader）を実行し、変数が設定された状態で続ける。Entra 側の作業はない。

```bash
ARM_MCP_APP="22bfbae3-f4e7-485f-be43-8cee15065084"
# ARM MCP 用の接続（プロジェクトのマネージド ID で認証）
az rest --method put --url "https://management.azure.com$PROJECT_ID/connections/arm-mcp?api-version=2025-06-01" \
  --body "{\"properties\":{\"category\":\"RemoteTool\",\"target\":\"https://mcp.management.azure.com\",\"authType\":\"ProjectManagedIdentity\",\"audience\":\"api://$ARM_MCP_APP\",\"metadata\":{\"type\":\"generic_mcp\",\"audience\":\"api://$ARM_MCP_APP\"}}}" -o none
```

エージェントには次のツールを持たせる。`allowed_tools` で読み取り系のツールだけに絞る（Reader だけでも書き込みは拒否されるが、呼ばせないようにする）。

```json
{
  "type": "mcp",
  "server_label": "arm_mcp",
  "server_url": "https://mcp.management.azure.com",
  "project_connection_id": "arm-mcp",
  "require_approval": "never",
  "allowed_tools": ["generate_query", "validate_query", "execute_query", "get_resource", "query_costs", "list_resource_and_action_types", "get_resource_type_schema", "get_retail_prices"]
}
```

## 実機で試した質問（マネージド ID・自前 OAuth の両方）

| 質問 | 結果 |
| --- | --- |
| サブスクリプションの数と名前 | 成功 |
| Foundry リソースの詳細（SKU、ネットワーク、ローカル認証） | 成功（get_resource） |
| サブスクリプションの今月のコストをサービス別に | 成功（query_costs） |
| 今月のコストが多いリソースグループ上位5つ（全サブスクリプション） | 成功（サブスクリプションごとに query_costs） |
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

## 分かった挙動・制約

| 事象 | 内容 |
| --- | --- |
| ツールのエラーで回答が止まらない | ARM MCP はエラーをツールの結果（`isError`）として返すため、Foundry の回答全体は失敗しない。OpenAPI ツールは 4xx/5xx で回答全体が `tool_user_error` になるのと対照的 |
| 大きな結果 | アクティビティログなど結果が大きい API は、そのままモデルに渡されてトークン/分の上限（429）を超える。`get_resource` の `queryParameters` の `$select` は反映されない（直接 ARM を呼ぶと絞れる） |
| 接続の作成直後 | 約 2 分は `tool_server_error`（424）になる。Foundry が接続情報を 2 分キャッシュするため。待てば直る |
| ユーザー委任（UserEntraToken） | 公式の対応一覧に `https://mcp.management.azure.com` が載っているが、audience・scopes・末尾のスラッシュを変えても、ツール一覧の取得で失敗した。同じ方式で Foundry MCP（`https://mcp.ai.azure.com`）は動いたので、ARM MCP との組み合わせの問題 |
| 自前の OAuth（OAuth2） | 最初の質問で `oauth_consent_request`（同意リンク）が返り、利用者がサインイン・同意すると使える。戻り先 URL は `https://global.consent.azure-apim.net/redirect/...`（接続を作ると発行される）をアプリ登録に追加する。利用者ごとのサインインが必要で、自動実行には使えない |
| ツールの説明 | ARM MCP は `list_skills` を先に呼ぶよう指示を返すが、現在のツール一覧に `list_skills` はない。動作には影響しなかった |
| モデル | gpt-6.2-sol は呼び出しに `safety_identifier` が必要（ない場合 400）。新規サブスクリプションでは GPT-6 系のクォータが 0 だったため gpt-5.4-mini で確認した。gpt-5.4-mini では「サブスクリプション1」のような名前を ID に変換せず聞き返すことがあった |

## Copilot Studio から使う場合

- **推奨**：Copilot Studio のエージェントに、この Foundry エージェントを接続先として追加する。ARM MCP への認証は Foundry のマネージド ID で行うため、Copilot Studio 側で ARM MCP の OAuth を設定しなくてよい。
- **直接つなぐ場合**（未検証）：Copilot Studio の MCP 追加で OAuth 2.0（手動）を選び、上の「自前の OAuth」と同じアプリ登録（`MCP.Access` の委任アクセス許可、シークレット）を使う。Foundry の自前 OAuth と同じく `global.consent.azure-apim.net` の同意基盤を使うため動く見込みはあるが、利用者ごとのサインインになり、読み取り専用は利用者の権限しだいになる。

## 利用者の好み（作業時の注意）

- 利用者は日本語で、Windows の Azure Cloud Shell で作業する。返答は標準語で、普通の口調にする（関西弁にしない）。チャットに貼ったコマンドはコピペできないため、実行してほしいものはリポジトリに push する。
- ドキュメントは Confluence にコピーする。リポジトリのファイルを参照する手順（curl で raw を取るなど）や Mermaid 図は使わない。
- コメントは、コードを見て分からないところだけに付ける。
- 仕様書は仕様だけにする。検証結果や経緯は書かない。
- 余計なファイルは置かない。
- 読み取り以外の操作は絶対にさせない。

## 参考

- ARM MCP 概要：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-overview
- 他のクライアントの設定：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-other-clients
- ツール一覧：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-tools
- Foundry の MCP 認証：https://learn.microsoft.com/azure/foundry/agents/how-to/mcp-authentication
- Foundry のユーザー委任の設定：https://learn.microsoft.com/azure/foundry/agents/how-to/configure-user-delegation
- GitHub（README・issue）：https://github.com/Azure/Azure-Resource-Manager-MCP
