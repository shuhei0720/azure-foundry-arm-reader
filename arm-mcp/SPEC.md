# 仕様書：ARM MCP サーバーで Azure テナントを読み取るエージェント

## 1. 概要

Microsoft Foundry のプロンプトエージェント `azure-arm-mcp-reader` が、Microsoft の ARM MCP サーバーを使って、Azure テナント全体の構成・コスト・ポリシーなどを閲覧権限で読み取り、自然言語で回答する。アドバイスや設計の評価を求められた場合は、Microsoft の公式ドキュメント（Microsoft Learn）を情報源として、実際の構成と照らし合わせて回答する。書き込み操作は一切できない。

| 項目 | 内容 |
| --- | --- |
| 目的 | Azure 環境の状況を自然言語で問い合わせ、要約・推奨アクションを得る |
| 呼び出し元 | Foundry プレイグラウンド、REST API、Logic Apps、Copilot Studio |
| 読み取り範囲 | 管理グループ配下のすべてのサブスクリプション（既定はテナントルート管理グループ＝テナント全体） |
| 権限 | Reader のみ（読み取り専用） |
| 認証 | プロジェクトのマネージド ID。Entra 側の作業（アプリ登録、サービスプリンシパルの作成、同意）は不要 |
| 固定費 | なし（モデルのトークン料金のみ） |

## 2. 構成

| リソース | 名前（既定） | 種類 |
| --- | --- | --- |
| リソースグループ | `rg-arm-mcp` | Microsoft.Resources/resourceGroups |
| Foundry リソース | `armmcp-<一意の値>` | Microsoft.CognitiveServices/accounts（kind: AIServices、SKU: S0） |
| プロジェクト | `arm-mcp` | Microsoft.CognitiveServices/accounts/projects（システム割り当てマネージド ID） |
| モデルデプロイ | `gpt-6.1-terra` | Global Standard、容量は既定 3000（300 万トークン/分）。サブスクリプションの空き枠以下にする |
| 接続 | `arm-mcp` | カテゴリ RemoteTool、認証 ProjectManagedIdentity、対象 `https://mcp.management.azure.com`、Audience `api://22bfbae3-f4e7-485f-be43-8cee15065084` |
| エージェント | `azure-arm-mcp-reader` | プロンプトエージェント |
| MCP ツール | `arm_mcp` | ARM MCP サーバー（`https://mcp.management.azure.com`、接続 `arm-mcp` で認証） |
| MCP ツール | `microsoft_learn` | Microsoft Learn MCP Server（`https://learn.microsoft.com/api/mcp`、認証なし。接続リソースは作らない） |

`22bfbae3-f4e7-485f-be43-8cee15065084` は ARM MCP サーバーのアプリ ID（Microsoft 提供、全テナント共通）。

## 3. 権限

| 付与先 | ロール | スコープ | 用途 |
| --- | --- | --- | --- |
| プロジェクトのマネージド ID | Reader | 読み取り範囲の管理グループ（既定はテナントルート） | 読み取り範囲全体の読み取り |
| 構築者 | Foundry User | Foundry リソース | エージェントの作成・実行 |
| 呼び出し元（Logic Apps など） | Foundry User | Foundry リソース | エージェントの実行 |

Foundry は接続の Audience でマネージド ID のトークンを取り、ARM MCP サーバーに渡す。ARM MCP サーバーは、そのマネージド ID の権限（Azure RBAC）で ARM を呼ぶ。テナントに ARM MCP サーバーのサービスプリンシパルを作る必要はなく、`MCP.Access` の同意やアプリロールの割り当ても不要。

読み取り専用は次の 3 層で担保する。

1. **権限**：マネージド ID に付けるのは Reader（`*/read` のみ）だけ。書き込み系のツールが呼ばれても、Azure が `AuthorizationFailed` で拒否する。
2. **ツールの許可**：`allowed_tools` で読み取り系の 8 ツールだけを許可する。書き込み系のツール（`create_or_update_resource`、`create_or_update_resource_group`、`execute_resource_action`、`create_deployment`、`cancel_deployment`）は許可しない。
3. **指示文**：読み取り以外の操作を禁止し、依頼されても実行しない。

Microsoft Learn の MCP ツールは公式ドキュメントの検索・閲覧だけを行い、Azure 環境にはアクセスしない。

マネージド ID に Reader 以外のロールを付けてはならない。

## 4. ツール仕様

MCP ツール `arm_mcp`（ARM MCP サーバー）

| ツール | 用途 |
| --- | --- |
| generate_query | 自然言語から Resource Graph の KQL を作る |
| validate_query | KQL の構文・プロパティを実行前に検証する |
| execute_query | Resource Graph の KQL を実行する。リソースの一覧・件数・設定、サブスクリプション、管理グループ、ポリシーと準拠状況、ロール割り当て、Advisor、バックアップ、過去 14 日の変更履歴など |
| get_resource | ARM の任意のパスを GET する。リソースの詳細、管理グループの階層、メトリック、アクティビティログなど |
| query_costs | Cost Management のコスト集計 |
| list_resource_and_action_types | リソースの種類、API バージョン、操作の一覧 |
| get_resource_type_schema | リソースの種類のスキーマ（プロパティの定義） |
| get_retail_prices | Azure の小売価格（公開価格） |

`require_approval` は `never`（呼び出しごとの承認なし）。上記以外のツール（書き込み系、デプロイ、価格表のダウンロードなど）は `allowed_tools` で許可しない。

ARM MCP サーバーは、ARM のエラーをツールの結果（`isError`）として返す。Foundry の回答全体は失敗せず、モデルはエラーの内容を見て呼び方を変えたり、取得できなかったことを回答に書いたりできる。

MCP ツール `microsoft_learn`（Microsoft Learn MCP Server）

| ツール | 用途 |
| --- | --- |
| microsoft_docs_search | 公式ドキュメントの検索（タイトル、本文の抜粋、URL を返す） |
| microsoft_docs_fetch | ドキュメントのページ全体の取得 |

`require_approval` は `never`、`allowed_tools` で上記 2 つに限定する。

## 5. エージェント仕様

| 項目 | 内容 |
| --- | --- |
| 種類 | プロンプトエージェント |
| モデル | gpt-6.1-terra（2026-10-26） |
| 指示文 | README の手順 4 でエージェントの定義に直接書く。管理グループ ID（既定はテナント ID）は構築時に埋め込む |
| ツール | MCP ツール `arm_mcp`（8 ツール）、MCP ツール `microsoft_learn`（公式ドキュメントの検索・取得） |
| 回答 | 質問と同じ言語。読み取ったデータに基づいて答える |

指示文は短くし、例外的なルールは書かない。指示文のルールは次の 7 つ。

- arm_mcp で Azure を読み取って答える。対象は管理グループ配下のすべてのサブスクリプション。
- サブスクリプションなどの名前は、ツールで ID を調べてから使う。
- 複数のサブスクリプションのコストは、サブスクリプションごとではなく管理グループ単位でまとめて取得する。
- 先月との比較は、今月の昨日までと、先月の同じ日付までで比べる。
- ツールの呼び出しは 1 回の回答で 5 回まで（generate_query と validate_query は数えない）。足りなければその時点の結果で答え、続きは次の質問として提案する（トークン/分の上限に当たって回答が失敗するのを防ぐ）。
- 読み取り以外の操作は行わず、読み取り専用であることを伝える。
- アドバイスやベストプラクティスを求められたら、microsoft_learn で公式ドキュメントを調べ、実際の構成と照らし合わせて答える。参照した URL を示す。

## 6. モデル

| モデル | 版 | 用途 | 入力 / 出力（$/100 万トークン） | 1 回の質問の目安 |
| --- | --- | --- | --- | --- |
| gpt-6.1-terra（既定） | 2026-10-26 | 日常的な質問・レポート | $1 / $5 | 約 5 円 |
| gpt-6.2-sol | 2026-11-17 | 複雑な調査で精度を上げたいとき | $2 / $10 | 約 11 円 |

- 目安は入力 3 万・出力 1 千トークン、1 ドル 150 円の概算。価格は Global Standard の公開価格（2026 年 12 月上旬時点）。
- gpt-6.2-sol は、呼び出し時に `safety_identifier`（利用者を識別する値）を指定しないとエラーになる。
- GPT-6 系は Global Standard と Data Zone（米国・EU）のみ。Global Standard では処理が日本以外のリージョンで行われる可能性がある。
- 小さいモデル（mini 系など）は、名前から ID を調べずに利用者へ聞き返すなど、回答の質が下がる。
- エージェントは 1 回の質問で複数回モデルを呼び、ツールの結果をそのままモデルに渡すため、トークン/分の消費が大きい。容量が小さいと 429 エラーになるため、空き枠の範囲で大きく取る（既定 3000）。Global Standard は従量課金のため、容量を大きくしても料金は変わらない。
- 話題が変わったら新しい会話で質問すると、送るトークンが減り 429 になりにくい。

## 7. 呼び出し方法

| 方法 | 内容 |
| --- | --- |
| プレイグラウンド | Foundry ポータルでエージェントを開いて質問する |
| REST | `POST {プロジェクトのエンドポイント}/openai/v1/responses`。トークンの対象は `https://ai.azure.com`。本文に `input` と `agent_reference`（`{"type":"agent_reference","name":"azure-arm-mcp-reader"}`）を指定する |
| Logic Apps | コネクタ「Azure AI Foundry Agent Service」の Invoke Prompt Agent。認証は Logic Apps のマネージド ID（Foundry User が必要） |
| Copilot Studio | このエージェントを接続先として追加する（Copilot クレジットを消費）。ARM MCP への認証は Foundry 側のマネージド ID で行うため、Copilot Studio 側で ARM MCP の認証を設定しない |

プロジェクトのエンドポイントは `https://<Foundry リソース名>.services.ai.azure.com/api/projects/arm-mcp`。

## 8. 読める範囲

| 対象 | 可否 |
| --- | --- |
| リソースの設定・構成、管理グループ、サブスクリプション | 読める |
| Azure Policy（割り当て、定義、最新の準拠状況、除外） | 読める。過去の準拠状況との比較はできない |
| Advisor、Defender for Cloud、リソースの正常性、バックアップ、ロール割り当て、過去 14 日の変更履歴 | 読める（Resource Graph） |
| Resource Graph にない ARM の情報（予算、メトリックなど） | 読める（get_resource） |
| アクティビティログ | 読めるが、結果が大きいと 429 になる（9 章） |
| コスト | EA は管理グループ単位で、配下の全サブスクリプションを 1 回で読める。EA 以外はサブスクリプション単位で読み、管理グループ単位はサブスクリプションごとに取得して合計する |
| Azure の小売価格 | 読める |
| Entra ID のユーザー・グループ（割り当て先が削除済みかどうかを含む） | 読めない（Microsoft Graph が必要） |
| データプレーン（Key Vault のシークレット、Storage の中身など） | 読めない |

## 9. 制約と既知の挙動

| 事象 | 内容 | 対処 |
| --- | --- | --- |
| ARM MCP サーバーの提供状況 | プレビュー。ツールの名前や挙動が変わる可能性がある | 変わったら `allowed_tools` と指示文を見直す |
| 接続の作成直後 | 約 2 分は `tool_server_error` になる。Foundry が接続情報を 2 分キャッシュするため | 待ってから質問する |
| 認証方式 | 使えるのはプロジェクトのマネージド ID だけ。ユーザー委任（UserEntraToken）は、ツール一覧の取得で失敗する | マネージド ID を使う |
| 管理グループ単位のコスト | 管理グループのスコープでの集計は EA だけが対象で、EA 以外ではエラーになる | EA 以外では、モデルがサブスクリプション単位に切り替えて集計する（エラーで回答は止まらない）。サブスクリプションが多いと呼び出し回数の上限に当たる |
| Cost Management が対応していないサブスクリプション | 作成直後で Cost Management に反映される前のサブスクリプションや、対応していないオファーのサブスクリプションは、コストの取得がエラーになる | そのサブスクリプションだけ金額を出せないと回答し、ほかのサブスクリプションで答える |
| 当日のコスト | 当日分のコストはまだ反映されていない | 先月との比較は昨日までで行う（指示文） |
| コスト集計の制限 | Cost Management は呼び出し回数の上限が厳しく、すぐ 429 になる | 続けて聞く場合は 1 分程度あける |
| 結果が大きい | ツールの結果はそのままモデルに渡る。アクティビティログなど結果が大きい API は、トークン/分の上限を超えて 429 になる。get_resource では `$select` などで列を絞れない | 14 日以内の変更は Resource Graph の変更履歴で調べる。容量を上げる |
| モデルの 429 | 容量（トークン/分）不足。全体を調べる質問は 1 回で数万〜十数万トークンを使う | 容量を上げる |
| 権限エラー（初回） | ロールの反映待ち（最大 10 分程度） | 待ってから再実行 |
| MCP ツールのタイムアウト | MCP ツールの呼び出しは 100 秒でタイムアウトする | 通常の質問では問題にならない |

## 10. 費用

| 項目 | 費用 |
| --- | --- |
| Foundry リソース・プロジェクト・接続・エージェント | なし |
| モデル | 使用したトークン分のみ（6 章の目安を参照） |
| ARM・Resource Graph・Cost Management の API | なし |
| Microsoft Learn MCP Server | なし |

## 11. 運用

| 作業 | 方法 |
| --- | --- |
| 構築 | README の構築手順 1〜4 |
| 指示文・ツールの変更 | README の手順 4 のブロックを書き換え、手順 1、手順 2 の `ACCOUNT_ID=`・`PROJECT_ID=` の行、手順 4 を実行（エージェントの新しいバージョンが作られる） |
| モデルの変更 | 新しいモデルをデプロイし、`MODEL` を変えて README の手順 4 を実行 |
| 読み取り範囲の変更 | 古い Reader の割り当てを削除して新しい管理グループに付け直し、`MG_ID` を変えて README の手順 4 を実行 |
| 削除 | README の削除手順（Reader の割り当て、リソースグループ、論理削除された Foundry リソース） |
