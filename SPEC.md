# 仕様書：Azure テナント読み取りエージェント

## 1. 概要

Microsoft Foundry のプロンプトエージェント `azure-arm-reader` が、Azure テナント全体の構成・コスト・ポリシーなどを閲覧権限で読み取り、自然言語で回答する。アドバイスや設計の評価を求められた場合は、Microsoft の公式ドキュメント（Microsoft Learn）を情報源として、実際の構成と照らし合わせて回答する。書き込み操作は一切できない。

| 項目 | 内容 |
| --- | --- |
| 目的 | Azure 環境の状況を自然言語で問い合わせ、要約・推奨アクションを得る |
| 呼び出し元 | Foundry プレイグラウンド、REST API、Logic Apps、Copilot Studio |
| 読み取り範囲 | 管理グループ配下のすべてのサブスクリプション（既定はテナントルート管理グループ＝テナント全体） |
| 権限 | Reader のみ（読み取り専用） |
| 固定費 | なし（モデルのトークン料金のみ） |

## 2. 構成

```mermaid
flowchart TD
    C["呼び出し元<br/>プレイグラウンド / REST / Logic Apps / Copilot Studio"] --> AG
    AG["Foundry エージェント azure-arm-reader<br/>モデル gpt-6.1-terra + 指示文<br/>OpenAPI ツール + MCP ツール"]
    AG -- "MCP（認証なし）" --> LEARN["Microsoft Learn MCP Server<br/>learn.microsoft.com/api/mcp"]
    AG -- "OpenAPI 接続 azure-arm-readonly<br/>プロジェクトのマネージド ID" --> ARM
    subgraph ARM["Azure Resource Manager（management.azure.com）"]
        ARG["Resource Graph"]
        API["ARM REST API（GET / 読み取り用クエリ）"]
    end
    ARM --> T["テナント全体（Reader の範囲）"]
```

| リソース | 名前（既定） | 種類 |
| --- | --- | --- |
| リソースグループ | `rg-arm-reader` | Microsoft.Resources/resourceGroups |
| Foundry リソース | `armreader-<一意の値>` | Microsoft.CognitiveServices/accounts（kind: AIServices、SKU: S0） |
| プロジェクト | `arm-reader` | Microsoft.CognitiveServices/accounts/projects（システム割り当てマネージド ID） |
| モデルデプロイ | `gpt-6.1-terra` | Global Standard、容量は既定 2000（200 万トークン/分）。サブスクリプションの空き枠以下にする |
| 接続 | `azure-arm-readonly` | カテゴリ OpenAPI、認証 ProjectManagedIdentity、対象・Audience は `https://management.azure.com` |
| エージェント | `azure-arm-reader` | プロンプトエージェント |
| MCP ツール | `microsoft_learn` | Microsoft Learn MCP Server（`https://learn.microsoft.com/api/mcp`、認証なし。接続リソースは作らない） |

## 3. 権限

| 付与先 | ロール | スコープ | 用途 |
| --- | --- | --- | --- |
| プロジェクトのマネージド ID | Reader | 読み取り範囲の管理グループ（既定はテナントルート） | 読み取り範囲全体の読み取り |
| プロジェクトのマネージド ID | Foundry User | Foundry リソース | Microsoft 推奨構成 |
| 構築者 | Foundry User | Foundry リソース | エージェントの作成・実行 |
| 呼び出し元（Logic Apps など） | Foundry User | Foundry リソース | エージェントの実行 |

読み取り専用は次の 3 層で担保する。

1. **権限**：マネージド ID に付けるのは Reader（`*/read` のみ）だけ。書き込み、起動・停止、キーの取得（listKeys など）は Azure が拒否する。
2. **ツール定義**：OpenAPI 定義には GET と、読み取り用クエリの POST（Resource Graph、コスト集計、ポリシーのサマリー）しか含めない。PUT・PATCH・DELETE は定義上存在しない。
3. **指示文**：読み取り以外の操作を禁止し、依頼されても実行しない。

Microsoft Learn の MCP ツールは公式ドキュメントの検索・閲覧だけを行い、Azure 環境にはアクセスしない。

マネージド ID に Reader 以外のロールを付けてはならない。

## 4. ツール仕様

OpenAPI 定義：[azure-arm-openapi.json](azure-arm-openapi.json)（OpenAPI 3.0.3、サーバー `https://management.azure.com`）

OpenAPI 定義は、エージェントが呼んでよい API の一覧と使い方を書いたもの。エージェントはここに定義された API しか呼べない。各 API の `description` を読んで使う API を選び、パラメーターや本文（KQL など）を埋める。Foundry はそのリクエストに、接続 `azure-arm-readonly`（プロジェクトのマネージド ID）のトークンを付けて ARM に送る。

| 操作 | メソッドとパス | api-version | 用途 |
| --- | --- | --- | --- |
| queryResourceGraph | POST `/providers/Microsoft.ResourceGraph/resources` | 2024-04-01 | KQL によるテナント横断検索（リソースの一覧・件数・設定、サブスクリプション、管理グループ、ポリシー、Advisor など）。1 回最大 1000 行、`$skipToken` で続きを取得 |
| armGet | GET `/{path}` | 呼び出し時に指定 | Resource Graph にない情報の読み取り（メトリック、アクティビティログ、管理グループ階層、Advisor、ロール割り当てなど）。`$filter`、`$top`、`$skiptoken`、`$expand` とメトリック用のパラメーターを指定できる |
| queryCost | POST `/{scope}/providers/Microsoft.CostManagement/query` | 2023-11-01 | コスト集計。実績・償却、期間（今月、先月、任意期間など）、粒度（合計・日別・月別）、グループ化（最大 2 つ）、フィルター（ディメンション・タグ）を指定できる |
| summarizePolicyStates | POST `/{scope}/providers/Microsoft.PolicyInsights/policyStates/latest/summarize` | 2019-10-01 | ポリシー準拠状況のサマリー |

`path` と `scope` は先頭のスラッシュなしで渡す（URL エンコードしない設定）。

MCP ツール `microsoft_learn`（Microsoft Learn MCP Server）

| ツール | 用途 |
| --- | --- |
| microsoft_docs_search | 公式ドキュメントの検索（タイトル、本文の抜粋、URL を返す） |
| microsoft_docs_fetch | ドキュメントのページ全体の取得 |

`require_approval` は `never`（呼び出しごとの承認なし）、`allowed_tools` で上記 2 つに限定する。

ARM の `/batch` は使わない。Foundry の OpenAPI ツールでは `tool_user_error` になり動作しないため、任意の GET には `armGet` を使う。

## 5. エージェント仕様

| 項目 | 内容 |
| --- | --- |
| 種類 | プロンプトエージェント |
| モデル | gpt-6.1-terra（2026-10-26） |
| 指示文 | [agent-instructions.md](agent-instructions.md)。`{{MANAGEMENT_GROUP_ID}}` は構築時に管理グループ ID（既定はテナント ID）に置換する |
| ツール | OpenAPI ツール `azure_arm`（4 操作）、MCP ツール `microsoft_learn`（公式ドキュメントの検索・取得） |
| 回答 | 質問と同じ言語。質問に直接答え、根拠となる数値やリソース名を示す。役に立つ場合は推奨アクションを添える |

指示文の主なルールは次のとおり。特定の質問に特化させず、質問の内容に合わせてツールと集計方法を選ばせる。

- 読み取り以外の操作は行わない。
- サブスクリプションの指定がない質問は、読み取り範囲全体を対象にする。
- 多くの質問はまず queryResourceGraph で調べる。必要な列だけに絞り、件数や集計は summarize を使う。リソースの詳細も Resource Graph から取る。
- armGet は Resource Graph にない情報だけに使い、主要な API の api-version は固定で指定する（推測による失敗を防ぐため）。
- コスト集計は 1 回の回答につき 1 回だけ（回数制限対策）。期間・グループ化・フィルターは質問に合わせて選ぶ。期間の比較は、比較したい期間全体を 1 回で取り、日別・月別に区切って比べる。結果は約 1000 行（グループ数 × 期間の区切り数）までしか取れないため、行数が多くなる場合は月別にして 1 日あたりの金額で比べる。
- 取得したデータに基づいて答え、推測で補わない。取得できなかった情報や途中までの結果はその旨を明記する。
- アドバイス、ベストプラクティス、設計の評価、手順を求められたら、公式ドキュメントを調べ、実際の構成と照らし合わせて答える。参照した URL を示す。
- 質問と同じ言語で、質問に直接答える。

## 6. モデル

| モデル | 版 | 用途 | 入力 / 出力（$/100 万トークン） | 1 回の質問の目安 |
| --- | --- | --- | --- | --- |
| gpt-6.1-terra（既定） | 2026-10-26 | 日常的な質問・レポート | $1 / $5 | 約 5 円 |
| gpt-6.2-sol | 2026-11-17 | 複雑な調査で精度を上げたいとき | $2 / $10 | 約 11 円 |
| gpt-6-luna | 2026-09-22 | 定型レポートを最安で回したいとき | $0.10 / $0.50 | 約 0.5 円 |

- 目安は入力 3 万・出力 1 千トークン、1 ドル 150 円の概算。価格は Global Standard の公開価格（2026 年 12 月上旬時点）。
- GPT-6 系は Global Standard と Data Zone（米国・EU）のみ。Global Standard では処理が日本以外のリージョンで行われる可能性がある。
- エージェントは 1 回の質問で複数回モデルを呼び、同じ会話では過去のやり取りも毎回送るため、トークン/分の消費が大きい。容量 500 でも、同じ会話で質問を重ねると 429 エラーになった。容量は空き枠の範囲で大きく取る（既定 2000）。Global Standard は従量課金のため、容量を大きくしても料金は変わらない。
- 話題が変わったら新しい会話で質問すると、送るトークンが減り 429 になりにくい。

## 7. 呼び出し方法

| 方法 | 内容 |
| --- | --- |
| プレイグラウンド | Foundry ポータルでエージェントを開いて質問する |
| REST | `POST {プロジェクトのエンドポイント}/openai/v1/responses`。トークンの対象は `https://ai.azure.com`。本文に `input` と `agent_reference`（`{"type":"agent_reference","name":"azure-arm-reader"}`）を指定する（未検証） |
| Logic Apps | コネクタ「Azure AI Foundry Agent Service」（プレビュー）の Invoke Prompt Agent。認証は Logic Apps のマネージド ID（Foundry User が必要） |
| Copilot Studio | このエージェントを接続先として追加する（Copilot クレジットを消費） |

プロジェクトのエンドポイントは `https://<Foundry リソース名>.services.ai.azure.com/api/projects/arm-reader`。

## 8. 読める範囲

| 対象 | 可否 |
| --- | --- |
| リソースの設定・構成、管理グループ、サブスクリプション | 読める |
| Azure Policy（割り当て、定義、準拠状況、除外） | 読める |
| Advisor、メトリック、アクティビティログ、ロール割り当て | 読める |
| コスト（サブスクリプション単位） | 読める |
| コスト（管理グループ単位） | EA 契約のみ。EA ポータルの「AO view charges」が有効であること |
| Entra ID のユーザー・グループ | 読めない（Microsoft Graph が必要） |
| データプレーン（Key Vault のシークレット、Storage の中身など） | 読めない |

## 9. 制約と既知の挙動

| 事象 | 内容 | 対処 |
| --- | --- | --- |
| ツールのエラーで回答全体が失敗 | Foundry のエージェントは、ツールが 4xx/5xx を返すと回答全体を `tool_user_error` で打ち切る。モデルは再試行できない | 聞き直す。自動で立て直すには API Management などを中継に置き、エラーを 200 で返す構成が必要（本構成では未採用） |
| コスト集計の回数制限 | 管理グループ単位のコスト集計は負荷が大きく、続けて呼ぶと 429 になる | 1 回の回答で 1 回だけ集計する。続けて聞く場合は数分あける |
| コスト集計の行数 | 1 回で取れるのは約 1000 行。サブスクリプション別×日別などは途中で切れる（実機で、12 月 5 日分までしか取れなかった） | 月別にする・グループを減らす・絞り込む（指示に記載） |
| モデルの 429 | 容量（トークン/分）不足 | 容量を上げる |
| 権限エラー（初回） | ロールの反映待ち（最大 10 分程度） | 待ってから再実行 |
| `715-123420` | 新しいサブスクリプションなどで、Microsoft 側が Foundry やモデルの作成を制限 | Microsoft サポートに問い合わせる |
| MCP ツールのタイムアウト | MCP ツールの呼び出しは 100 秒でタイムアウトする | 通常のドキュメント検索では問題にならない |
| Resource Graph の結果が大きい | トークン料金が増える。1 回の取得は最大 1000 行 | 必要な列だけに絞り、件数は summarize で取る（指示文のルール） |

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
| 構築 | [README.md](README.md) の構築手順 1〜4 |
| 指示文・ツール定義の変更 | ファイルを更新し、README の手順 1、手順 2 の `ACCOUNT_ID=`・`PROJECT_ID=` の行、手順 4 を実行（エージェントの新しいバージョンが作られる） |
| モデルの変更 | 新しいモデルをデプロイし、`MODEL` を変えて README の手順 4 を実行 |
| 読み取り範囲の変更 | 古い Reader の割り当てを削除して新しい管理グループに付け直し、`MG_ID` を変えて README の手順 4 を実行 |
| 削除 | README の削除手順（Reader の割り当て、リソースグループ、論理削除された Foundry リソース） |

## 12. 検証結果（2026 年 12 月 16 日）

EA 契約のテナント（japaneast、gpt-6.1-terra）で次を確認した。

| 項目 | 結果 |
| --- | --- |
| queryResourceGraph（VM 一覧、サブスクリプション一覧） | 成功 |
| armGet（サブスクリプション一覧） | 成功 |
| queryCost（サブスクリプション単位、リソースグループ別） | 成功 |
| queryCost 相当の API（管理グループ単位、サブスクリプション別） | 構築者の権限で直接呼んで成功。直後の連続実行は 429。エージェント経由では、連続して質問した際に 429 による失敗を確認 |
| summarizePolicyStates | 成功 |
| ARM の `/batch` 経由の呼び出し | 失敗（`tool_user_error`）のため不採用 |

次は 2026 年 12 月 16 日時点で未検証。

- README の構築手順（以前はスクリプトで構築して検証した）
- queryCost の filter、armGet の `$skiptoken`・`$expand`、queryResourceGraph の `$skipToken`（ツール定義に追加したパラメーター）
- REST での呼び出し（`agent_reference`）
- Microsoft Learn の MCP ツール（2026 年 12 月 16 日に追加）
