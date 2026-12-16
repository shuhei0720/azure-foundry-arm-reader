# Foundry エージェントで Azure テナントを読み取る

Microsoft Foundry のエージェントに OpenAPI ツールを1つ持たせ、テナント全体の Azure を閲覧権限（Reader）で読み、自然言語で答える仕組みです。MCP サーバーやコンテナは不要で、費用はモデルのトークン料金だけです。

```bash
git clone https://github.com/shuhei0720/azure-foundry-arm-reader.git
cd azure-foundry-arm-reader
./scripts/setup.sh -s "<サブスクリプション名>" -g rg-arm-reader
.venv/bin/python scripts/ask.py "東日本リージョンにある VM を一覧にして"
```

| ファイル | 内容 |
| --- | --- |
| [`scripts/setup.sh`](scripts/setup.sh) | 一括構築スクリプト |
| [`scripts/ask.py`](scripts/ask.py) | エージェントに質問する |
| [`scripts/cleanup.sh`](scripts/cleanup.sh) | 作成したものをすべて削除する |
| [`scripts/create_agent.py`](scripts/create_agent.py) | エージェントを作成する（setup.sh から呼ばれる） |
| [`infra/main.bicep`](infra/main.bicep) | Foundry リソース・プロジェクト・モデルデプロイ |
| [`azure-arm-openapi.json`](azure-arm-openapi.json) | エージェントに持たせる OpenAPI ツールの定義 |
| [`agent-instructions.md`](agent-instructions.md) | エージェントの指示文 |

## 構成

```mermaid
flowchart TD
    LA["Logic Apps<br/>定期レポート"] --> AG
    CS["Copilot Studio<br/>Teams から質問"] --> AG
    PG["Foundry プレイグラウンド / ask.py"] --> AG
    AG["Foundry エージェント<br/>モデル + 指示文 + OpenAPI ツール"]
    AG -- "プロジェクトのマネージド ID<br/>Reader @ テナントルート管理グループ" --> ARM
    subgraph ARM["Azure Resource Manager (management.azure.com)"]
        ARG["Resource Graph<br/>KQL で横断検索"]
        API["ARM REST API<br/>GET と読み取り用クエリのみ"]
    end
    ARG --> T
    API --> T
    T["テナント全体（読み取りのみ）"]
```

ツールの操作は次の4つです。

| 操作 | 内容 |
| --- | --- |
| queryResourceGraph | KQL でテナント全体のリソース、サブスクリプション、管理グループ、ポリシー、Advisor を横断検索 |
| armGet | 任意の ARM のパスを GET（リソースの詳細、メトリック、アクティビティログ、ロール割り当てなど） |
| queryCost | コストを集計（Cost Management の query API） |
| summarizePolicyStates | ポリシー準拠状況のサマリー |

## 読み取り専用の保証

次の3つで、読み取り以外ができないようにしています。

1. プロジェクトのマネージド ID に付けるロールは **Reader だけ**（`*/read` のみ）。書き込み、起動・停止、キーの取得は Azure 側で拒否されます。
2. ツール定義には GET と読み取り用クエリの POST（Resource Graph、コスト集計、ポリシーのサマリー）しか含めていません。PUT・PATCH・DELETE などの操作は存在しません。
3. 指示文で、読み取り以外の操作を禁止しています。

マネージド ID に Reader 以外のロールを付けないでください。

## モデル

既定は **gpt-6.1-terra** です。KQL や ARM API のパスを自分で組み立てるのに十分な性能があり、上位モデルの半分以下の価格です。`-m` で切り替えられます。

| モデル（`-m` の値） | 版 | 向いている用途 | 入力 / 出力（$/100万トークン） | 1回の質問の目安 |
| --- | --- | --- | --- | --- |
| `gpt-6.1-terra`（既定） | 2026-10-26 | 日常的な質問・レポート | $1 / $5 | 約5円 |
| `gpt-6.2-sol` | 2026-11-17 | 複雑な調査で精度を上げたいとき | $2 / $10 | 約11円 |
| `gpt-6-luna` | 2026-09-22 | 定型レポートを最安で回したいとき | $0.10 / $0.50 | 約0.5円 |

- 目安は入力3万・出力1千トークン、1ドル150円の概算です。価格は Global Standard の公開価格（2026年12月上旬時点、[参考](https://vdf.ai/blog/azure-openai-pricing/)）。最新は [Azure OpenAI の料金ページ](https://azure.microsoft.com/pricing/details/cognitive-services/openai-service/)で確認してください。
- GPT-6 系は Global Standard と Data Zone（米国・EU）のみの提供です。Global Standard では、処理が日本以外のリージョンで行われる可能性があります。
- 表にないモデルは `-m <モデル名> --model-version <版>` で指定します。

## セットアップ

[Azure Cloud Shell](https://shell.azure.com)（Bash）で実行します。ローカルの場合は Azure CLI と Python 3.10 以上を入れ、`az login` しておきます。

### 必要な権限

| 対象 | 必要なロール |
| --- | --- |
| Foundry を作るサブスクリプション | 所有者（またはユーザーアクセス管理者＋共同作成者） |
| テナントルート管理グループ | ユーザーアクセス管理者または所有者 |

ルート管理グループに割り当てる権限がない場合は、`--skip-tenant-roles` を付けて実行し、表示されたコマンドを権限のある管理者に実行してもらいます。

### 引数

| 引数 | 既定値 | 内容 |
| --- | --- | --- |
| `-s`, `--subscription` | （必須） | Foundry を作るサブスクリプション（名前でも ID でも可） |
| `-g`, `--resource-group` | （必須） | Foundry を作るリソースグループ（なければ作る） |
| `-l`, `--location` | `japaneast` | リージョン |
| `-n`, `--account-name` | `armreader-<自動生成>` | Foundry リソース名（全世界で一意） |
| `-p`, `--project-name` | `arm-reader` | プロジェクト名 |
| `-m`, `--model` | `gpt-6.1-terra` | モデル |
| `--model-version` | 自動 | 表にないモデルの版 |
| `-c`, `--capacity` | `500` | 容量（1 = 1,000 トークン/分）。空き枠が足りなければ自動で下げる |
| `--sku` | `GlobalStandard` | `DataZoneStandard` も可 |
| `-a`, `--agent-name` | `azure-arm-reader` | エージェント名 |
| `--management-group` | テナントルート | Reader を付ける管理グループの ID（読み取り範囲を絞るとき） |
| `--skip-tenant-roles` | | 管理グループへのロール付与を行わない |

### スクリプトが行うこと

1. リソースグループ、Foundry リソース（キー認証は無効）、プロジェクト、モデルデプロイを作る。
2. 実行者とプロジェクトのマネージド ID に、Foundry リソースの Foundry User を付ける。
3. プロジェクトのマネージド ID に、管理グループの Reader を付ける。
4. ARM 用の OpenAPI 接続（マネージド ID 認証、Audience は `https://management.azure.com`）を作る。
5. OpenAPI 定義と指示文からエージェントを作る。指示文の `{{MANAGEMENT_GROUP_ID}}` には、Reader を付けた管理グループの ID が入る（テナント全体のコストを1回で集計するため）。
6. 設定を `arm-reader.env` に書き出す（Git には含めない）。

同じ引数で再実行すると、リソースは更新され、エージェントは新しいバージョンになります。指示文や OpenAPI 定義を変えたら、再実行するだけで反映できます。

### 削除

```bash
./scripts/cleanup.sh
```

管理グループの Reader の割り当て、リソースグループ、論理削除された Foundry リソースをすべて削除します。

## Logic Apps や Copilot Studio から呼ぶ

呼び出しの URL と本文の形は、Foundry ポータルのエージェント画面にある「コード表示」のサンプルを使うのが確実です。

- **Logic Apps（定期レポート）**：Logic Apps のマネージド ID に Foundry プロジェクトの Foundry User を付け、繰り返しトリガーと HTTP アクション（マネージド ID 認証、Audience は `https://ai.azure.com`）でエージェントを呼びます。PDF が必要なら、指示文で HTML を出力させて Azure Functions などで変換します。
- **Copilot Studio（Teams から質問）**：Copilot Studio のエージェントに、この Foundry エージェントを接続先として追加します。Copilot Studio 側で Copilot クレジットを消費します。

## 読める範囲

| 対象 | 読めるか |
| --- | --- |
| リソースの設定・構成、管理グループ、サブスクリプション | 読める |
| Azure Policy（割り当て、定義、準拠状況） | 読める |
| Advisor、コスト、メトリック、アクティビティログ、ロール割り当て | 読める |
| Entra ID のユーザー・グループ | 読めない（Microsoft Graph が必要） |
| データ（Key Vault のシークレット、Storage の中身など） | 読めない |

## トラブルシューティング

| 症状 | 対処 |
| --- | --- |
| `too_many_requests`（429） | 容量不足。`-c` を大きくして setup.sh を再実行 |
| 最初の質問で権限エラー | ロールの反映待ち（最大10分ほど）。少し待って再実行 |
| Foundry やモデルの作成で `715-123420` | Microsoft 側の制限（新しいサブスクリプションで起きやすい）。サポートに問い合わせる |
| コストの質問で `tool_user_error` | Cost Management の回数制限（429）。管理グループ単位の集計は重く、数分に1回程度しか通らない。数分おいて聞き直す |
| テナント全体のコストが取れない | 管理グループ単位のコスト集計は EA 契約が前提。EA でも、EA ポータルの「AO view charges（アカウント所有者による料金の表示）」が無効だと取れない |
| Resource Graph の結果が大きく料金がかさむ | 指示文の「project と limit を必ず使う」を外さない |
