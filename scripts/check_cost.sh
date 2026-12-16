#!/usr/bin/env bash
# 管理グループ単位のコスト集計が通るかを、自分の権限で確認する（読み取りのみ）。
# 使い方: ./scripts/check_cost.sh
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/../arm-reader.env"
MG="${READER_SCOPE##*/}"
URL="https://management.azure.com/providers/Microsoft.Management/managementGroups/$MG/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
for G in SubscriptionName ResourceGroupName; do
  echo "== 管理グループ $MG / $G 別"
  BODY="{\"type\":\"ActualCost\",\"timeframe\":\"MonthToDate\",\"dataset\":{\"granularity\":\"None\",\"aggregation\":{\"totalCost\":{\"name\":\"Cost\",\"function\":\"Sum\"}},\"grouping\":[{\"type\":\"Dimension\",\"name\":\"$G\"}]}}"
  for i in 1 2 3 4 5; do
    START=$(date +%s)
    OUT="$(az rest --method post --url "$URL" --body "$BODY" --query "properties.rows[:3]" -o json 2>&1)"
    echo "  試行 $i（$(( $(date +%s) - START ))秒）: $(echo "$OUT" | tr -d '\n' | cut -c1-200)"
    grep -q "429" <<<"$OUT" || break
    sleep 60
  done
done
