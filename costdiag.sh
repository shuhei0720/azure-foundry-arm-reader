#!/bin/bash
# 管理グループ単位のコスト取得で、どの集計が通るかを調べる（読み取りのみ）
# 使い方: bash costdiag.sh [管理グループ ID]（省略時はテナントルート）
MG="${1:-$(az account show --query tenantId -o tsv)}"
URL="https://management.azure.com/providers/Microsoft.Management/managementGroups/$MG/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
FROM=$(date -u +%Y-%m-01)
TO=$(date -u -d yesterday +%Y-%m-%d)
PFROM=$(date -u -d "$FROM -1 month" +%Y-%m-01)
PTO=$(date -u -d "$PFROM +$(( $(date -u -d yesterday +%-d) - 1 )) days" +%Y-%m-%d)
SUM='"aggregation":{"c":{"name":"PreTaxCost","function":"Sum"}}'
SUB1=$(az account list --query "[0].id" -o tsv)
echo "管理グループ: $MG / 今月: $FROM〜$TO / 先月: $PFROM〜$PTO"

run() {
  local s out rc t
  s=$(date +%s)
  out=$(az rest --method post --url "$URL" --headers "ClientType=arm-reader-diag" --body "$2" -o json 2>&1)
  rc=$?
  t=$(( $(date +%s) - s ))
  if [ $rc -eq 0 ]; then
    echo "$1: OK ${t}秒 行数=$(echo "$out" | jq '.properties.rows | length') 続きあり=$(echo "$out" | jq '.properties.nextLink != null')"
  else
    echo "$1: NG ${t}秒 $(echo "$out" | grep -m1 -E 'ERROR|Code|Message' | cut -c1-250)"
  fi
  sleep 20
}

run "01 今月の合計" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM}}"
run "02 サブスクリプション別" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"SubscriptionName\"}]}}"
run "03 サービス別" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"ServiceName\"}]}}"
run "04 リソースグループ別" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"ResourceGroupName\"}]}}"
run "05 サブスクリプション×サービス" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"SubscriptionName\"},{\"type\":\"Dimension\",\"name\":\"ServiceName\"}]}}"
run "06 先月同期間・サブスクリプション別" "{\"type\":\"ActualCost\",\"timeframe\":\"Custom\",\"timePeriod\":{\"from\":\"${PFROM}T00:00:00Z\",\"to\":\"${PTO}T23:59:59Z\"},\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"SubscriptionName\"}]}}"
run "07 先月〜今月・月別・サブスクリプション別" "{\"type\":\"ActualCost\",\"timeframe\":\"Custom\",\"timePeriod\":{\"from\":\"${PFROM}T00:00:00Z\",\"to\":\"${TO}T23:59:59Z\"},\"dataset\":{\"granularity\":\"Monthly\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"SubscriptionName\"}]}}"
run "08 1サブスクリプションに絞ってサービス別" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"ServiceName\"}],\"filter\":{\"dimensions\":{\"name\":\"SubscriptionId\",\"operator\":\"In\",\"values\":[\"$SUB1\"]}}}}"
run "09 日別・合計" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"Daily\",$SUM}}"
run "10 償却・サブスクリプション別" "{\"type\":\"AmortizedCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"Dimension\",\"name\":\"SubscriptionName\"}]}}"
run "11 タグ別" "{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",$SUM,\"grouping\":[{\"type\":\"TagKey\",\"name\":\"env\"}]}}"
