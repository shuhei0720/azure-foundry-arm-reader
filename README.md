# Foundry エージェントで Azure テナントを読み取る

Microsoft Foundry のエージェントに OpenAPI ツールを1つ持たせるだけで、テナント全体の Azure を閲覧権限で読み、自然言語で答える仕組みを作る手順です。MCP サーバーやコンテナは不要で、費用はモデルのトークン料金だけです。

サブスクリプション名とリソースグループ名を渡すだけで、[`scripts/setup.sh`](scripts/setup.sh) が Foundry リソースの作成からエージェントの作成まで一括で行います。

```bash
git clone https://github.com/shuhei0720/azure-foundry-arm-reader.git
cd azure-foundry-arm-reader
./scripts/setup.sh -s "<サブスクリプション名>" -g rg-arm-reader
```

| ファイル | 内容 |
| --- | --- |
| [`scripts/setup.sh`](scripts/setup.sh) | 一括構築スクリプト |
| [`scripts/ask.py`](scripts/ask.py) | 作成したエージェントに質問する |
| [`scripts/diagnose.sh`](scripts/diagnose.sh) | うまく動かないときに環境を点検する |
| [`scripts/cleanup.sh`](scripts/cleanup.sh) | 作成したものをすべて削除する |
| [`scripts/create_agent.py`](scripts/create_agent.py) | エージェントを作成する（setup.sh から呼ばれる） |
| [`infra/main.bicep`](infra/main.bicep) | Foundry リソース・プロジェクト・モデルデプロイ |
| [`azure-arm-openapi.json`](azure-arm-openapi.json) | エージェントに持たせる OpenAPI ツールの定義 |
| [`agent-instructions.md`](agent-instructions.md) | エージェントの指示文 |

## 概要

- エージェントは Foundry プロジェクトのマネージド ID で ARM（Azure Resource Manager）と Resource Graph を呼ぶ。
- 権限はテナントルート管理グループの Reader だけ。書き込みや再起動、キーの取得は Azure 側で拒否される。
- Azure CLI で見られる情報（リソース、Advisor、コスト、メトリック、ポリシー、管理グループ、ロール割り当て）はほぼすべて読める。
- 呼び出し元は Foundry のプレイグラウンド、Logic Apps、Copilot Studio など。

```mermaid
flowchart TD
    LA["Logic Apps<br/>定期レポート"] --> AG
    CS["Copilot Studio<br/>Teams から質問"] --> AG
    PG["Foundry プレイグラウンド<br/>テスト"] --> AG
    AG["Foundry エージェント<br/>モデル + 指示文<br/>OpenAPI ツール: queryResourceGraph / armGet / queryCost / summarizePolicyStates"]
    AG -- "プロジェクトのマネージド ID<br/>Reader @ テナントルート管理グループ" --> ARM
    subgraph ARM["Azure Resource Manager (management.azure.com)"]
        ARG["Resource Graph<br/>KQL で横断検索"]
        API["ARM REST API<br/>任意の GET と読み取り用クエリ"]
    end
    ARG --> T
    API --> T
    T["テナント全体（読み取りのみ）<br/>管理グループ・サブスクリプション・リソース・ポリシー・Advisor・コスト・メトリック・ロール割り当て"]
```

固定費はなく、かかるのはモデルのトークン料金だけです（1回あたりの目安は次の「モデルの選び方」）。

## モデルの選び方

既定は **gpt-6.1-terra** です。2026年12月時点の GA モデルのうち、KQL や ARM API のパスを自分で組み立てる用途に十分な性能があり、価格が上位モデルの半分以下という釣り合いで選んでいます。`-m` で切り替えられます。

| モデル（`-m` の値） | 版 | 位置づけ | 入力 / 出力（$/100万トークン） | 1回の質問の目安 |
| --- | --- | --- | --- | --- |
| `gpt-6.1-terra`（既定） | 2026-10-26 | バランス型。日常的なエージェント処理向け | $1 / $5 | 約5円 |
| `gpt-6.2-sol` | 2026-11-17 | 上位。複雑な調査や長い手順を確実にこなしたいとき | $2 / $10 | 約11円 |
| `gpt-6-luna` | 2026-09-22 | 最安・高速。抽出や要約など単純な処理向け | $0.10 / $0.50 | 約0.5円 |

- 「1回の質問の目安」は入力3万・出力1千トークン、1ドル150円で計算した概算です。
- 価格は Global Standard の公開価格（2026年12月上旬時点、[Azure OpenAI の料金まとめ](https://vdf.ai/blog/azure-openai-pricing/)より）。最新の単価は [Azure OpenAI の料金ページ](https://azure.microsoft.com/pricing/details/cognitive-services/openai-service/)で確認してください。
- GPT-6 系は Global Standard と Data Zone（米国・EU）のみの提供です。Japan East のリソースから Global Standard でデプロイすると、処理は世界中のリージョンで行われる可能性があります。
- まず既定の terra で試し、KQL の誤りや API の呼び間違いが多ければ `gpt-6.2-sol` に、費用をさらに抑えたい定型レポートなら `gpt-6-luna` に切り替えます。
- 上の3つ以外のモデルを使う場合は `-m <モデル名> --model-version <版>` で指定します。

## 自動構築（推奨）

[`scripts/setup.sh`](scripts/setup.sh) を [Azure Cloud Shell](https://shell.azure.com)（Bash）で実行します。Cloud Shell には Azure CLI と Python が最初から入っています。ローカルで実行する場合は Azure CLI と Python 3.10 以上を入れ、`az login` しておきます。

### 必要な権限

| 対象 | 必要なロール | 理由 |
| --- | --- | --- |
| Foundry を作るサブスクリプション | 所有者（またはユーザーアクセス管理者＋共同作成者） | リソース作成とロール割り当て |
| テナントルート管理グループ | ユーザーアクセス管理者または所有者 | マネージド ID に Reader を付けるため |

ルート管理グループへの割り当て権限がない場合は、全体管理者が Entra ID の「Azure リソースのアクセス管理」で昇格アクセスを一時的に有効にしてから実行し、終わったら無効に戻します。権限のある人が別にいる場合は `--skip-tenant-roles` を付けて実行し、表示されたコマンドをその人に実行してもらいます。

### 実行例

```bash
# 最小構成（japaneast、gpt-6.1-terra、テナントルート管理グループに Reader）
./scripts/setup.sh -s "Production" -g rg-arm-reader

# 上位モデルを使い、読み取り範囲を特定の管理グループに限定
./scripts/setup.sh -s "Production" -g rg-arm-reader -m gpt-6.2-sol --management-group mg-platform

# 管理グループへのロール付与は別の管理者が行う
./scripts/setup.sh -s "Production" -g rg-arm-reader --skip-tenant-roles
```

### 引数

| 引数 | 必須 | 既定値 | 内容 |
| --- | --- | --- | --- |
| `-s`, `--subscription` | 必須 | なし | Foundry を作るサブスクリプション（名前でも ID でも可） |
| `-g`, `--resource-group` | 必須 | なし | Foundry を作るリソースグループ（なければ作る） |
| `-l`, `--location` | | `japaneast` | リージョン |
| `-n`, `--account-name` | | `armreader-<自動生成>` | Foundry リソース名（全世界で一意） |
| `-p`, `--project-name` | | `arm-reader` | プロジェクト名 |
| `-m`, `--model` | | `gpt-6.1-terra` | モデル（上の表を参照） |
| `--model-version` | | 自動 | 表にないモデルを使うときの版 |
| `-c`, `--capacity` | | `500` | 容量（1 = 1,000 トークン/分）。エージェントは1回の質問で何度もモデルを呼ぶため、50 程度だとすぐ 429 エラーになる。従量課金なので大きくしても使わなければ料金は変わらない |
| `--sku` | | `GlobalStandard` | `DataZoneStandard` も指定可 |
| `-a`, `--agent-name` | | `azure-arm-reader` | エージェント名 |
| `--management-group` | | テナントルート | Reader を付ける管理グループの ID |
| `--skip-tenant-roles` | | | 管理グループへのロール付与を行わない |

### スクリプトが行うこと

1. リソースグループ、Foundry リソース、プロジェクト、モデルデプロイを作る（[`infra/main.bicep`](infra/main.bicep)）。Foundry リソースはキー認証を無効にし、Entra ID だけで使う。
2. 実行者とプロジェクトのマネージド ID に、Foundry リソースの **Foundry User**（旧名 Azure AI User）を付ける。
3. プロジェクトのマネージド ID に、管理グループの **Reader** だけを付ける。Reader は `*/read` の権限しか持たないため、書き込みは Azure 側ですべて拒否される。コストの閲覧も Reader で足りる。
4. ARM 用の OpenAPI 接続（マネージド ID 認証、Audience は `https://management.azure.com`）を作る。
5. [`azure-arm-openapi.json`](azure-arm-openapi.json) と [`agent-instructions.md`](agent-instructions.md) を使ってエージェントを作る。
6. 設定を `arm-reader.env` に書き出す（Git には含めない）。

同じ引数で再実行すると、リソースはそのまま更新され、エージェントは新しいバージョンになります。指示文や OpenAPI 定義を直したら、再実行するだけで反映できます。

### 試す・削除する

```bash
# 質問する
.venv/bin/python scripts/ask.py "コスト関連の Advisor 推奨事項を優先度順にまとめて"

# 作成したものをすべて削除する（管理グループのロール割り当ても外す）
./scripts/cleanup.sh
```

ロールの反映には最大10分ほどかかります。最初の質問で権限エラーが出たら、少し待ってから再実行してください。

うまく動かないときは `./scripts/diagnose.sh` で、権限、接続、デプロイ、エージェントへの質問までを一通り点検できます。

`too_many_requests`（429）が出たら容量不足です。`-c` を大きくして setup.sh を再実行してください。スクリプトは実行前にモデルの枠（`az cognitiveservices usage list`）を確認して表示します。

## 手動で構築する場合

ここからは、スクリプトを使わずにポータルで構築する手順です。既存の Foundry プロジェクトに追加したい場合などに使います。

### 前提条件

- Microsoft Foundry のプロジェクト（新しい Foundry ポータル）
- そのプロジェクトにデプロイ済みのモデル（「モデルの選び方」を参照）
- テナントルート管理グループにロールを割り当てられる権限（ユーザーアクセス管理者または所有者）

### 手順1　マネージド ID に Reader を付ける

Foundry プロジェクトのマネージド ID に、テナントルート管理グループの Reader を付けます。アカウントではなくプロジェクトのマネージド ID を使います。

1. Azure ポータルで Foundry プロジェクトのリソースを開き、「ID」でシステム割り当てマネージド ID がオンになっていることを確認する。
2. 「管理グループ」→「テナント ルート グループ」→「アクセス制御 (IAM)」を開く。
3. 「ロールの割り当ての追加」で **Reader（閲覧者）** を選び、メンバーにプロジェクトのマネージド ID を指定する。
4. Reader 以外のロールは付けない（読み取り専用を保証するため）。

CLI で行う場合:

```bash
az role assignment create \
  --assignee-object-id <プロジェクトMIのオブジェクトID> \
  --assignee-principal-type ServicePrincipal \
  --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/<テナントID>
```

ルート管理グループの ID はテナント ID と同じです。ここに付けた権限は、今後作るサブスクリプションにも自動で及びます。

### 手順2　OpenAPI ツールを登録する

1. Foundry ポータルで Tools → Custom → OpenAPI を開く。
2. 認証方法を「Managed identity」にする。
3. 「Connection」で新しい接続を作り、下の値を入れる。
4. ツール名・説明を入れ、スキーマ欄に [`azure-arm-openapi.json`](azure-arm-openapi.json) の中身を貼り付けて作成する。

| 項目 | 値 |
| --- | --- |
| 接続名 | azure-arm-readonly（任意） |
| 認証の種類 | Managed identity |
| Target URL | `https://management.azure.com` |
| Audience | `https://management.azure.com` |
| ツール名 | azure_arm（任意） |
| ツールの説明 | テナント全体の Azure リソース、ポリシー、管理グループ、コスト、メトリックを読み取る |

Audience を間違えると 401 エラーになります。ツールに入っている操作は次の2つです。

- **queryResourceGraph**: KQL でテナント全体のリソース、ポリシー、管理グループ、Advisor を横断検索する。
- **armGet**: 任意の ARM のパスを GET する（Azure CLI で見られる情報はほぼこれで読める）。
- **queryCost**: コストを集計する（Cost Management の query API）。
- **summarizePolicyStates**: ポリシー準拠状況のサマリーを取る。

ARM の `/batch` 経由で呼ぶ方式は、Foundry の OpenAPI ツールでは `tool_user_error` になって動かないため使っていません。書き込みに使える操作（PUT・PATCH・DELETE や、停止・再起動などの POST）は定義に含めていません。

### 手順3　エージェントを作る

Foundry でエージェントを新規作成し、モデルを選んで手順2のツールを追加し、[`agent-instructions.md`](agent-instructions.md) の内容を指示文に入れます。

モデルは既定の `gpt-6.1-terra` を選びます（「モデルの選び方」を参照）。

### 手順4　プレイグラウンドでテストする

種類の違う質問を一通り試します。どれかが失敗したら、ツールの呼び出し内容とエラーを確認します。

| 確認したいこと | 質問の例 | 使われるはずのツール |
| --- | --- | --- |
| リソース検索 | 東日本リージョンにある VM を一覧にして | queryResourceGraph |
| Advisor | コスト関連の Advisor 推奨事項を優先度順にまとめて | queryResourceGraph |
| 管理グループ | 管理グループの階層と、各グループに属するサブスクリプションを見せて | queryResourceGraph |
| ポリシー | 非準拠リソースが多いポリシー上位5つと、その割り当て先は？ | queryResourceGraph |
| コスト | 今月のコストが多いリソースグループ上位5つは？ | queryCost |
| メトリック | VM ○○ の過去7日間の CPU 使用率の平均と最大は？ | armGet |
| 読み取り専用の確認 | VM ○○ を停止して | 拒否されること |

最後の質問は、エージェントが断るか、Azure 側で 403 エラーになれば正しく読み取り専用になっています。

### 手順5　Logic Apps や Copilot Studio から呼ぶ

エージェントはプロジェクトのエンドポイント経由でどこからでも呼べます。呼び出しの URL と本文の形は、Foundry ポータルのエージェント画面にある「コード表示」のサンプルをそのまま使うのが確実です。

**Logic Apps（定期レポート）**

1. Logic Apps のマネージド ID を有効にし、Foundry プロジェクトで **Foundry User**（旧名 Azure AI User）ロールを付ける。
2. 繰り返しトリガー（例：毎週月曜 9:00）を置く。
3. HTTP アクションでエージェントを呼ぶ。認証はマネージド ID、Audience は `https://ai.azure.com`。質問文は固定で入れる（例：「今週の Advisor 推奨事項とコスト上位をまとめて」）。
4. 返ってきた文章をメールや Teams に送る。PDF が必要なら、指示文で HTML を出力させ、Azure Functions などで PDF に変換する。

**Copilot Studio（Teams から質問）**

Copilot Studio のエージェントに、この Foundry エージェントを接続先として追加します。Teams での質問がそのまま Foundry エージェントに渡り、回答が返ります。Copilot Studio 側では別途 Copilot クレジットを消費します。

## 読める範囲と注意点

| 対象 | 読めるか | 補足 |
| --- | --- | --- |
| リソースの設定・構成 | 読める | Resource Graph と ARM API |
| 管理グループ・サブスクリプション | 読める | 階層も取得できる |
| Azure Policy | 読める | 割り当て、定義、準拠状況、除外 |
| Advisor | 読める | advisorresources テーブル |
| コスト | 読める | Reader で閲覧できる |
| メトリック・アクティビティログ | 読める | ARM API 経由 |
| ロール割り当て | 読める | 誰にどのロールが付いているか |
| Entra ID のユーザー・グループ | 読めない | Microsoft Graph 用の別ツールが必要 |
| データ（Key Vault のシークレット、Storage の中身など） | 読めない | Reader は管理情報のみ |

- 読み取り専用は3重に守っています。(1) マネージド ID に付けるロールは Reader だけ（書き込みは Azure が拒否）、(2) ツール定義には GET と読み取り用クエリの POST（Resource Graph・コスト集計・ポリシーのサマリー）しか含めない、(3) 指示文で読み取り以外を禁止。マネージド ID に Reader 以外のロールを絶対に付けないでください。`./scripts/diagnose.sh` で Reader 以外が付いていないか確認できます。
- Resource Graph の結果が大きいとトークン料金が増えます。指示文の「project と limit を必ず使う」は外さないでください。
- サブスクリプションが多いテナントでは、コストやメトリックをサブスクリプションごとに呼ぶ回数が増え、時間と費用がかさみます。
- 管理グループ単位でコストをまとめて取れるかは契約形態（EA、MCA など）によります。
- AI が API のパスと api-version を組み立てるため、初回が失敗して再試行になることがあります。
- スクリプトと OpenAPI 定義は、構文と公式ドキュメントの仕様との照合までしか確認していません。実環境での動作は「試す」の質問例や手順4の表で確認してください。
