# ARM MCP サーバー調査の引き継ぎ

2026-12-17 時点の調査結果。Claude Code での作業に引き継ぐためのメモ。

## 背景

- このリポジトリの本体（ルートの README.md・SPEC.md）は、Foundry のプロンプトエージェント＋OpenAPI ツール＋プロジェクトのマネージド ID（Reader のみ）で、テナント全体の Azure を読み取り専用で読む構成。
- 利用者の要件
  - 読み取り以外の操作は絶対にさせない。
  - Copilot Studio のエージェントや Logic Apps から呼びたい。
- 利用者からの依頼：「ARM MCP サーバーを Copilot Studio のエージェントなどから使えるはず。ちゃんと調べて結論を出して欲しい」

## 結論

人が対話で使う場合は、Copilot Studio や Foundry のエージェントから ARM MCP サーバーにつなげられる見込みがある。ただし、Logic Apps などの自動実行（マネージド ID・アプリ専用トークン）からは使えない。また、読み取り専用を保証できない。

| 使い方 | ARM MCP | 本体の構成（OpenAPI ツール） |
| --- | --- | --- |
| 人がチャットで聞く（Copilot Studio・Foundry） | できる見込み。サインインした本人の権限で動く | できる |
| Logic Apps などの自動実行 | できない | できる |
| 読み取り専用の保証 | 使う人の権限しだい（読み取り専用モードなし） | Reader のみで保証 |

実機ではまだ試していない。資料の上で設定項目が合う、というところまでの確認。

## 根拠

### ARM MCP サーバー本体

- エンドポイントは `https://mcp.management.azure.com`。Microsoft がホストするリモートサーバーで、プレビュー。
- 認証はユーザー委任のみ。ツールの呼び出しは、サインインしたユーザーの代理として行われ、その人の Azure RBAC で判定される（governance のページ）。
- VS Code の GitHub Copilot と GitHub Copilot CLI 以外のクライアント向けに、公式の設定ガイドがある（other-clients のページ）。手順は次のとおり。
  1. クライアント用のアプリを Entra に登録する。
  2. 委任のアクセス許可 `MCP.Access` を、マニフェストの requiredResourceAccess に追加する。
  3. リダイレクト URI に、クライアントのコールバック URL を登録する。
  4. `az ad sp create --id <ARM MCP のリソースアプリ ID>` で、自テナントにサービスプリンシパルを作る。
  5. 機密クライアントなら、クライアントシークレットを作る。
  6. クライアントにエンドポイント、クライアント ID、シークレットを設定し、サインインする。
- Learn のページの GUID は架空の例。本物の値は GitHub リポジトリで確認するよう書かれている。GitHub の docs/OtherClientSupport.md（Claude 向けの例）にある値は次のとおり（要再確認）。
  - リソースアプリ ID：`22bfbae3-f4e7-485f-be43-8cee15065084`
  - `MCP.Access` のスコープ ID：`601b3b64-a3c4-4faa-ab9c-8f97ba332aa3`
- Entra ID は MCP の動的クライアント登録に対応していないため、アプリ登録は手動で行う（Qiita の記事）。
- GitHub の README では、プレビュー中に使えるクライアントは「VS Code の GitHub Copilot Chat と GitHub Copilot CLI」のまま。Copilot Studio と Foundry は、どの公式ページにも明記されていない。
- Ignite 2026 で、書き込み系のツールが追加された。`create_or_update_resource`、`create_or_update_resource_group`、`execute_resource_action`（再起動・キー取得など）、デプロイ系。
- 読み取り専用モードはない。権限は RBAC で最小限にする、Azure Policy で ARM MCP のアプリ ID を条件に deny できる、という案内だけ。

### Copilot Studio

- MCP の追加ウィザードで、OAuth 2.0 の「手動」を選ぶと、クライアント ID、クライアントシークレット、認可 URL、トークン URL、更新 URL、スコープを入力できる。作成後にコールバック URL が表示されるので、アプリ登録のリダイレクト URI に追加する。
- 上の ARM MCP のアプリ登録の値をそのまま入れられる形になっている。
- 既知の問題（Q&A）：手動 OAuth では、アクセストークンの期限が切れるたびに再接続を求められることがある。

### Foundry

- MCP の認証方式のうち「Microsoft Entra client user delegation（UserEntraToken）」に対応するエンドポイント一覧に、`https://mcp.management.azure.com` が載っている。
- 呼び出し元がアプリ専用トークンやマネージド ID だと、ユーザーの文脈がないためツールの検出に失敗する（トラブルシューティングの表）。プレイグラウンドなど、サインインしたユーザーからの呼び出しが前提。
- user delegation の設定ページのスコープ表には、ARM MCP は載っていない。audience とスコープは自分で指定する必要がある。
- GitHub issue #26（2026-10-09）で、Foundry 対応と読み取り専用の構成が要望されている。11-11 にコラボレーターが「Foundry はリモート MCP クライアントに対応しているはず。何が起きたか教えて」とコメント。それ以降の回答はない。

### うまくいかない報告

- GitHub issue #35（2026-12-15）：公式手順どおりに設定した他社クライアント（Amazon Quick）で、サインインとツール一覧までは通り、その後で失敗した。Microsoft の回答はまだない。

## 未確認・次にやること

1. Copilot Studio のエージェントから ARM MCP につなぐ手順を作り、実機で試す。
   - アプリ登録（Web、シークレットあり、`MCP.Access` の委任アクセス許可）
   - 認可 URL：`https://login.microsoftonline.com/<テナント ID>/oauth2/v2.0/authorize`
   - トークン URL・更新 URL：`https://login.microsoftonline.com/<テナント ID>/oauth2/v2.0/token`
   - スコープ：`api://<リソースアプリ ID>/MCP.Access offline_access`（スコープの正確な形は要確認）
   - 試すのは、サインインできるか、ツール一覧が出るか、ツール呼び出しが通るか。
2. Foundry のプロンプトエージェントで、UserEntraToken の接続（target `https://mcp.management.azure.com`、audience は ARM MCP のリソースアプリ ID）が通るか試す。
3. リソースアプリ ID と `MCP.Access` のスコープ ID の最新値を、GitHub リポジトリで確認する。
4. 読み取り専用の担保をどうするか決める。
   - 使う人に Reader だけを付ける
   - Azure Policy で ARM MCP のアプリ ID からの書き込みを deny する（ただし、デプロイ以外の操作まで全部止まるわけではないと書かれている）

## 利用者の好み（作業時の注意）

- 利用者は日本語（関西弁）で、Windows の Azure Cloud Shell で作業する。チャットに貼ったコマンドはコピペできないため、実行してほしいものはリポジトリに push する。
- ドキュメントは Confluence にコピーする。リポジトリのファイルを参照する手順（curl で raw を取るなど）や Mermaid 図は使わない。
- コメントは、コードを見て分からないところだけに付ける。
- 仕様書は仕様だけにする。検証結果や経緯は書かない。
- 余計なファイルは置かない。
- 読み取り以外の操作は絶対にさせない。

## 参考

- ARM MCP 概要：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-overview
- 他のクライアントの設定：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-other-clients
- セキュリティとガバナンス：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-governance
- ツール一覧：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-tools
- トラブルシューティング：https://learn.microsoft.com/azure/azure-resource-manager/management/azure-resource-manager-mcp-troubleshoot
- GitHub（README・issue）：https://github.com/Azure/Azure-Resource-Manager-MCP
- GitHub の他クライアント手順（実際の ID 入り）：https://github.com/Azure/Azure-Resource-Manager-MCP/blob/main/docs/OtherClientSupport.md
- Ignite 2026 の発表：https://techcommunity.microsoft.com/blog/azuregovernanceandmanagementblog/what%E2%80%99s-new-in-the-azure-resource-manager-mcp-server-at-ignite-2026/4571824
- Copilot Studio で MCP サーバーをつなぐ：https://learn.microsoft.com/microsoft-copilot-studio/mcp-add-existing-server-to-agent
- Foundry の MCP 認証：https://learn.microsoft.com/azure/foundry/agents/how-to/mcp-authentication
- Foundry のユーザー委任の設定：https://learn.microsoft.com/azure/foundry/agents/how-to/configure-user-delegation
- Qiita（Claude Code から ARM MCP を使う例）：https://qiita.com/biri/items/16184f34a69e21c87e93
