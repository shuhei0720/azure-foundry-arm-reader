# エージェントの更新（一時的なもの）

Cloud Shell を開き直したあとに、エージェントを main の README の内容に更新します。`<Foundry リソース名>` を書き換えて実行します。

## A（ルートの構成）

```bash
curl -sL https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/cb97bea58b31c720d1b8bb72e2a8649734a42172/update.sh | bash -s a <Foundry リソース名>
```

## B（ARM MCP の構成）

```bash
curl -sL https://raw.githubusercontent.com/shuhei0720/azure-foundry-arm-reader/cb97bea58b31c720d1b8bb72e2a8649734a42172/update.sh | bash -s b <Foundry リソース名>
```

プロジェクト名やエージェント名を既定から変えた場合は、`bash -s` の前の `bash` を `PROJECT=<プロジェクト名> AGENT=<エージェント名> bash` にします。
