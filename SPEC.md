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

| リソース | 名前（既定） | 種類 |
| --- | --- | --- |
| リソースグループ | `rg-arm-reader` | Microsoft.Resources/resourceGroups |
| Foundry リソース | `armreader-<一意の値>` | Microsoft.CognitiveServices/accounts（kind: AIServices、SKU: S0） |
| プロジェクト | `arm-reader` | Microsoft.CognitiveServices/accounts/projects（システム割り当てマネージド ID） |
| モデルデプロイ | `gpt-6.1-terra` | Global Standard、容量は既定 3000（300 万トークン/分）。サブスクリプションの空き枠以下にする |
| 接続 | `azure-arm-readonly` | カテゴリ OpenAPI、認証 ProjectManagedIdentity、対象・Audience は `https://management.azure.com` |
| エージェント | `azure-arm-reader` | プロンプトエージェント |
| MCP ツール | `microsoft_learn` | Microsoft Learn MCP Server（`https://learn.microsoft.com/api/mcp`、認証なし。接続リソースは作らない） |

## 3. 権限

| 付与先 | ロール | スコープ | 用途 |
| --- | --- | --- | --- |
| プロジェクトのマネージド ID | Reader | 読み取り範囲の管理グループ（既定はテナントルート） | 読み取り範囲全体の読み取り |
| 構築者 | Foundry User | Foundry リソース | エージェントの作成・実行 |
| 呼び出し元（Logic Apps など） | Foundry User | Foundry リソース | エージェントの実行 |

読み取り専用は次の 3 層で担保する。

1. **権限**：マネージド ID に付けるのは Reader（`*/read` のみ）だけ。書き込み、起動・停止、キーの取得（listKeys など）は Azure が拒否する。
2. **ツール定義**：OpenAPI 定義には決まったパスへの GET と、読み取り用クエリの POST（Resource Graph、コスト集計）しか含めない。PUT・PATCH・DELETE や任意のパスへの呼び出しは定義上存在しない。
3. **指示文**：読み取り以外の操作を禁止し、依頼されても実行しない。

Microsoft Learn の MCP ツールは公式ドキュメントの検索・閲覧だけを行い、Azure 環境にはアクセスしない。

マネージド ID に Reader 以外のロールを付けてはならない。

## 4. ツール仕様

OpenAPI 定義：README の手順 4 で作る `spec.json`（OpenAPI 3.0.3、サーバー `https://management.azure.com`）

OpenAPI 定義は、エージェントが呼んでよい API の一覧と使い方を書いたもの。エージェントはここに定義された API しか呼べない。各 API の `description` を読んで使う API を選び、パラメーターや本文（KQL など）を埋める。Foundry はそのリクエストに、接続 `azure-arm-readonly`（プロジェクトのマネージド ID）のトークンを付けて ARM に送る。

| 操作 | メソッドとパス | api-version | 用途 |
| --- | --- | --- | --- |
| queryResourceGraph | POST `/providers/Microsoft.ResourceGraph/resources` | 2024-04-01 | KQL によるテナント横断検索。リソースの一覧・件数・設定、サブスクリプション、リソースグループ、管理グループの階層、ポリシーと準拠状況、ロール割り当て、Advisor、Defender for Cloud、リソースの正常性、バックアップ、過去 14 日の変更履歴。1 回最大 1000 行、`$skipToken` で続きを取得 |
| queryCost | POST `/subscriptions/{subscriptionId}/providers/Microsoft.CostManagement/query` | 2023-11-01 | 1 サブスクリプションのコスト集計。実績・償却、期間（今月または 1 年以内の任意期間）、粒度（合計・日別・月別）、グループ化（最大 2 つ）、フィルター（ディメンションかタグのどちらか 1 つ） |
| queryCostManagementGroup | POST `/providers/Microsoft.Management/managementGroups/{managementGroupId}/providers/Microsoft.CostManagement/query` | 2023-11-01 | 管理グループ配下の全サブスクリプションのコストを 1 回で集計（EA のみ）。サブスクリプション別・サービス別・リソースグループ別のグループ化、サブスクリプションでの絞り込みができる。そのほかは queryCost と同じ |
| listMetricDefinitions | GET `/{resourceId}/providers/Microsoft.Insights/metricDefinitions` | 2018-01-01 | リソースが対応するメトリック名の一覧 |
| getMetrics | GET `/{resourceId}/providers/Microsoft.Insights/metrics` | 2023-10-01 | メトリックの値。平均・最小・最大・合計・件数を常にすべて取得する |
| getActivityLog | GET `/subscriptions/{subscriptionId}/providers/Microsoft.Insights/eventtypes/management/values` | 2015-04-01 | アクティビティログ（過去 90 日、誰がいつ何をしたか）。取得する列は固定、1 回 50 件まで。14 日以内の変更は Resource Graph の resourcechanges で調べる |

ツールが 1 回でもエラーを返すと回答全体が失敗する（9 章）ため、誤った呼び出しを定義上できないようにする。使い方の注意は指示文ではなく、各操作の説明（`description`）に書く。

- `api-version` と固定のクエリパラメーター（メトリックの `aggregation`、アクティビティログの `$select`）はパスに直接書き、モデルに指定させない。
- 選べる値は候補（`enum`）に絞る（コストの期間・粒度・ディメンション名、メトリックの `interval` など）。
- 汎用の GET は定義しない。管理グループの階層、ロール割り当て、ポリシー、Advisor などは Resource Graph で読む。
- Resource Graph の KQL は、実在する列、対応する演算子、dynamic 型の変換、列名の付け方を `query` の説明に書く。
- 複数のサブスクリプションや管理グループのコストは、queryCostManagementGroup で 1 回で取る。管理グループ単位の集計は EA（Enterprise Agreement）でしか使えず、それ以外ではエラーになるため、配下に EA のサブスクリプション（quotaId が EnterpriseAgreement または MSDNDevTest で始まる）があるかを判定する KQL を説明に書き、あるときだけ呼ばせる（結果は EA のサブスクリプション分）。EA がない場合は、サブスクリプションごとに queryCost で取得して合計する。作成から 2 日以内のサブスクリプション（Resource Graph の resourcecontainerchanges で判定）と、Cost Management が対応していないオファー（quotaId が Sponsored、AzureForStudents、DreamSpark、Default で始まるもの）は、呼ぶとエラーになるため、判定用の KQL を説明に書いて呼ぶ前に除外させ、金額を出せないと回答させる。
- queryCost と queryCostManagementGroup には固定値の `ClientType` ヘッダーを付ける。付けないと、同じテナントでヘッダーを付けない他のクライアントと呼び出し回数の上限を共有し、429 になりやすい。
- メトリック名は listMetricDefinitions で調べてから指定させる。

`resourceId` は先頭のスラッシュなしで渡す（URL エンコードしない設定）。

MCP ツール `microsoft_learn`（Microsoft Learn MCP Server）

| ツール | 用途 |
| --- | --- |
| microsoft_docs_search | 公式ドキュメントの検索（タイトル、本文の抜粋、URL を返す） |
| microsoft_docs_fetch | ドキュメントのページ全体の取得 |

`require_approval` は `never`（呼び出しごとの承認なし）、`allowed_tools` で上記 2 つに限定する。

## 5. エージェント仕様

| 項目 | 内容 |
| --- | --- |
| 種類 | プロンプトエージェント |
| モデル | gpt-6.1-terra（2026-10-26） |
| 指示文 | README の手順 4 で作る `instructions.md`。`{{MANAGEMENT_GROUP_ID}}` は構築時に管理グループ ID（既定はテナント ID）に置換する |
| ツール | OpenAPI ツール `azure_arm`（6 操作）、MCP ツール `microsoft_learn`（公式ドキュメントの検索・取得） |
| 回答 | 質問と同じ言語。読み取ったデータに基づいて答える |

指示文は短くし、例外的なルールは書かない。API の使い方は OpenAPI 定義（4 章）に書く。指示文のルールは次の 6 つ。

- 対象は管理グループ配下のすべてのサブスクリプション。範囲の指定がない質問は全体を対象にする。
- azure_arm で実際のデータを読み、その結果に基づいて答える。取得できなかった情報はその旨を書く。
- 作成・変更・削除・起動・停止などの操作は、依頼されても行わず、読み取り専用であることを伝える。
- アドバイスやベストプラクティスを求められたら、公式ドキュメントを調べ、実際の構成と照らし合わせて答える。参照した URL を示す。
- ツールの呼び出しは 1 回の回答で 5 回まで。足りなければその時点の結果で答え、続きは次の質問として提案する（トークン/分の上限に当たって回答が失敗するのを防ぐ）。
- 質問と同じ言語で答える。

## 6. モデル

| モデル | 版 | 用途 | 入力 / 出力（$/100 万トークン） | 1 回の質問の目安 |
| --- | --- | --- | --- | --- |
| gpt-6.1-terra（既定） | 2026-10-26 | 日常的な質問・レポート | $1 / $5 | 約 5 円 |
| gpt-6.2-sol | 2026-11-17 | 複雑な調査で精度を上げたいとき | $2 / $10 | 約 11 円 |
| gpt-6-luna | 2026-09-22 | 定型レポートを最安で回したいとき | $0.10 / $0.50 | 約 0.5 円 |

- 目安は入力 3 万・出力 1 千トークン、1 ドル 150 円の概算。価格は Global Standard の公開価格（2026 年 12 月上旬時点）。
- GPT-6 系は Global Standard と Data Zone（米国・EU）のみ。Global Standard では処理が日本以外のリージョンで行われる可能性がある。
- エージェントは 1 回の質問で複数回モデルを呼び、同じ会話では過去のやり取りも毎回送るため、トークン/分の消費が大きい。容量が小さいと 429 エラーになるため、空き枠の範囲で大きく取る（既定 3000）。Global Standard は従量課金のため、容量を大きくしても料金は変わらない。
- 話題が変わったら新しい会話で質問すると、送るトークンが減り 429 になりにくい。

## 7. 呼び出し方法

| 方法 | 内容 |
| --- | --- |
| プレイグラウンド | Foundry ポータルでエージェントを開いて質問する |
| REST | `POST {プロジェクトのエンドポイント}/openai/v1/responses`。トークンの対象は `https://ai.azure.com`。本文に `input` と `agent_reference`（`{"type":"agent_reference","name":"azure-arm-reader"}`）を指定する |
| Logic Apps | コネクタ「Azure AI Foundry Agent Service」の Invoke Prompt Agent。認証は Logic Apps のマネージド ID（Foundry User が必要） |
| Copilot Studio | このエージェントを接続先として追加する（Copilot クレジットを消費） |

プロジェクトのエンドポイントは `https://<Foundry リソース名>.services.ai.azure.com/api/projects/arm-reader`。

## 8. 読める範囲

| 対象 | 可否 |
| --- | --- |
| リソースの設定・構成、管理グループ、サブスクリプション | 読める |
| Azure Policy（割り当て、定義、準拠状況、除外） | 読める |
| Advisor、Defender for Cloud、リソースの正常性、バックアップ、ロール割り当て、過去 14 日の変更履歴 | 読める（Resource Graph） |
| メトリック、アクティビティログ（過去 90 日） | 読める |
| コスト | EA は管理グループ単位で、配下の全サブスクリプションを 1 回で読める。EA 以外はサブスクリプション単位で読み、範囲全体はサブスクリプションごとに取得して合計する（1 回の回答で 10 サブスクリプションまで） |
| Resource Graph にない ARM の情報（予算、App Service の一部の設定など） | 読めない（汎用の GET を定義していない） |
| Entra ID のユーザー・グループ | 読めない（Microsoft Graph が必要） |
| データプレーン（Key Vault のシークレット、Storage の中身など） | 読めない |

## 9. 制約と既知の挙動

| 事象 | 内容 | 対処 |
| --- | --- | --- |
| ツールのエラーで回答全体が失敗 | Foundry のエージェントは、ツールが 4xx/5xx を返すと回答全体を `tool_user_error` で打ち切る。モデルは再試行できない | 誤った呼び出しを OpenAPI 定義でできなくする（4 章）。それでも失敗したら聞き直す。自動で立て直すには API Management などを中継に置き、エラーを 200 で返す構成が必要（本構成では未採用） |
| コスト集計の制限 | Cost Management は呼び出し回数の上限が厳しい（目安：同じスコープに 1 分 4 回、テナントで 1 分 20 回）。`ClientType` ヘッダーを付けないクライアントどうしで共有する上限もあり、すぐ 429 になる | EA は管理グループ単位でまとめて取る（1 回の回答で 5 回まで）。EA 以外は、1 回の回答で同じサブスクリプションは 3 回、全体で 10 回まで（定義の説明に記載）。どちらも `ClientType` ヘッダーを付ける。続けて聞く場合は 1 分程度あける |
| Cost Management が対応していないサブスクリプション | 作成直後で Cost Management に反映される前のサブスクリプションや、対応していないオファーのサブスクリプションは、コストの取得がエラーになる | 作成から 2 日以内のサブスクリプションと対応していないオファーは、呼ぶ前に除外し、金額を出せないと回答する（定義の説明に記載）。2 日を過ぎても反映されていない場合は失敗する |
| コスト集計の行数 | 1 回で取れるのは約 1000 行。サブスクリプション別×日別などは途中で切れる | 月別にする・グループを減らす・絞り込む。管理グループ単位でリソースグループ別に集計するときは、先にコストの多いサブスクリプションを調べ、そのサブスクリプションに絞る（定義の説明に記載） |
| モデルの 429 | 容量（トークン/分）不足。全体を調べる質問は 1 回で数万〜十数万トークンを使う | 容量を上げる |
| 権限エラー（初回） | ロールの反映待ち（最大 10 分程度） | 待ってから再実行 |
| MCP ツールのタイムアウト | MCP ツールの呼び出しは 100 秒でタイムアウトする | 通常のドキュメント検索では問題にならない |
| アクティビティログの応答が大きい | 1 件 2〜3 KB（呼び出し元のトークン情報を含み、省けない） | 1 回 50 件まで。14 日以内の変更は Resource Graph の resourcechanges で調べる（定義の説明に記載） |
| Resource Graph の結果が大きい | トークン料金が増える。1 回の取得は最大 1000 行 | 必要な列だけに絞り、件数は summarize で取る（定義の説明に記載） |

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
| 指示文・ツール定義の変更 | README の手順 4 の該当ブロックを書き換え、手順 1、手順 2 の `ACCOUNT_ID=`・`PROJECT_ID=` の行、手順 4 を実行（エージェントの新しいバージョンが作られる） |
| モデルの変更 | 新しいモデルをデプロイし、`MODEL` を変えて README の手順 4 を実行 |
| 読み取り範囲の変更 | 古い Reader の割り当てを削除して新しい管理グループに付け直し、`MG_ID` を変えて README の手順 4 を実行 |
| 削除 | README の削除手順（Reader の割り当て、リソースグループ、論理削除された Foundry リソース） |
