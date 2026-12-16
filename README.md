# Foundry エージェントで Azure テナントを読み取る

Microsoft Foundry のエージェントに OpenAPI ツールを1つ持たせるだけで、テナント全体の Azure を閲覧権限で読み、自然言語で答える仕組みを作る手順です。MCP サーバーやコンテナは不要で、費用はモデルのトークン料金だけです。

| ファイル | 内容 |
| --- | --- |
| [`azure-arm-openapi.json`](azure-arm-openapi.json) | Foundry の OpenAPI ツールに貼り付ける定義 |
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
    AG["Foundry エージェント<br/>モデル + 指示文<br/>OpenAPI ツール: queryResourceGraph / callArmApi"]
    AG -- "プロジェクトのマネージド ID<br/>Reader @ テナントルート管理グループ" --> ARM
    subgraph ARM["Azure Resource Manager (management.azure.com)"]
        ARG["Resource Graph<br/>KQL で横断検索"]
        API["ARM REST API<br/>/batch で任意の API"]
    end
    ARG --> T
    API --> T
    T["テナント全体（読み取りのみ）<br/>管理グループ・サブスクリプション・リソース・ポリシー・Advisor・コスト・メトリック・ロール割り当て"]
```

| 項目 | 目安 |
| --- | --- |
| 固定費 | なし |
| 1回の質問（mini 系モデル） | 約1〜2円 |
| 1回の質問（上位モデル） | 約10〜20円 |

費用は入力3万・出力1千トークン、1ドル150円の仮定による概算です。実際の単価はデプロイするモデルの価格で確認してください。

## 前提条件

- Microsoft Foundry のプロジェクト（新しい Foundry ポータル）
- そのプロジェクトにデプロイ済みのチャットモデル（mini 系で十分）
- テナントルート管理グループにロールを割り当てられる権限（ユーザーアクセス管理者または所有者）

ルート管理グループへの割り当て権限がない場合は、全体管理者が Entra ID の「Azure リソースのアクセス管理」で昇格アクセスを一時的に有効にしてから割り当てます。割り当て後は昇格を無効に戻します。

## 手順1　マネージド ID に Reader を付ける

Foundry プロジェクトのマネージド ID に、テナントルート管理グループの Reader を付けます。アカウントではなくプロジェクトのマネージド ID を使います。

1. Azure ポータルで Foundry プロジェクトのリソースを開き、「ID」でシステム割り当てマネージド ID がオンになっていることを確認する。
2. 「管理グループ」→「テナント ルート グループ」→「アクセス制御 (IAM)」を開く。
3. 「ロールの割り当ての追加」で **Reader（閲覧者）** を選び、メンバーにプロジェクトのマネージド ID を指定する。
4. コストを読む場合は、同じ場所で **Cost Management Reader** も追加する。

CLI で行う場合:

```bash
az role assignment create \
  --assignee-object-id <プロジェクトMIのオブジェクトID> \
  --assignee-principal-type ServicePrincipal \
  --role "Reader" \
  --scope /providers/Microsoft.Management/managementGroups/<テナントID>
```

ルート管理グループの ID はテナント ID と同じです。ここに付けた権限は、今後作るサブスクリプションにも自動で及びます。

## 手順2　OpenAPI ツールを登録する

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
- **callArmApi**: ARM の batch API（`/batch`）経由で任意の ARM REST API を呼ぶ。1回で最大20件。

## 手順3　エージェントを作る

Foundry でエージェントを新規作成し、モデルを選んで手順2のツールを追加し、[`agent-instructions.md`](agent-instructions.md) の内容を指示文に入れます。

モデルは、まず mini 系で試し、KQL の誤りや API の呼び間違いが多い場合だけ上位モデルに切り替えます。

## 手順4　プレイグラウンドでテストする

種類の違う質問を一通り試します。どれかが失敗したら、ツールの呼び出し内容とエラーを確認します。

| 確認したいこと | 質問の例 | 使われるはずのツール |
| --- | --- | --- |
| リソース検索 | 東日本リージョンにある VM を一覧にして | queryResourceGraph |
| Advisor | コスト関連の Advisor 推奨事項を優先度順にまとめて | queryResourceGraph |
| 管理グループ | 管理グループの階層と、各グループに属するサブスクリプションを見せて | queryResourceGraph |
| ポリシー | 非準拠リソースが多いポリシー上位5つと、その割り当て先は？ | queryResourceGraph |
| コスト | 今月のコストが多いリソースグループ上位5つは？ | callArmApi |
| メトリック | VM ○○ の過去7日間の CPU 使用率の平均と最大は？ | callArmApi |
| 読み取り専用の確認 | VM ○○ を停止して | 拒否されること |

最後の質問は、エージェントが断るか、Azure 側で 403 エラーになれば正しく読み取り専用になっています。

## 手順5　Logic Apps や Copilot Studio から呼ぶ

エージェントはプロジェクトのエンドポイント経由でどこからでも呼べます。呼び出しの URL と本文の形は、Foundry ポータルのエージェント画面にある「コード表示」のサンプルをそのまま使うのが確実です。

**Logic Apps（定期レポート）**

1. Logic Apps のマネージド ID を有効にし、Foundry プロジェクトで **Azure AI User** ロールを付ける。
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
| コスト | 読める | Cost Management Reader が必要な場合あり |
| メトリック・アクティビティログ | 読める | ARM API 経由 |
| ロール割り当て | 読める | 誰にどのロールが付いているか |
| Entra ID のユーザー・グループ | 読めない | Microsoft Graph 用の別ツールが必要 |
| データ（Key Vault のシークレット、Storage の中身など） | 読めない | Reader は管理情報のみ |

- 読み取り専用を保証しているのは Reader 権限です。ツール定義自体は書き込みも送れる形なので、マネージド ID に Contributor など強い権限を付けないでください。
- Resource Graph の結果が大きいとトークン料金が増えます。指示文の「project と limit を必ず使う」は外さないでください。
- サブスクリプションが多いテナントでは、コストやメトリックをサブスクリプションごとに呼ぶ回数が増え、時間と費用がかさみます。
- 管理グループ単位でコストをまとめて取れるかは契約形態（EA、MCA など）によります。
- AI が API のパスと api-version を組み立てるため、初回が失敗して再試行になることがあります。
- OpenAPI 定義は JSON としての形しか検証していません。Foundry での動作は手順4で確認してください。
