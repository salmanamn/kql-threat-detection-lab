#!/usr/bin/env bash
# Export Log Analytics tables from the Project 1 platform workspace.
#   schemas/<Table>.kql       (committed)   .create-merge table with LA column names + types
#   data/import/<Table>.csv   (gitignored)  rows, subscription id masked
# Usage: scripts/export-la.sh [days]        default 30
# Env:   LA_RG (rg-slz-platform), LA_WORKSPACE (log-slz-platform)
#
# Each entry is "<Table>|<filter>": the filter (KQL after `| where`, may be empty) keeps the export to the rows the
# detections read. AzureDiagnostics holds every service's diagnostics in Azure-diagnostics mode, so it is kept to Key
# Vault; AKSAuditAdmin's request and response objects are large, so it is kept to RBAC and exec/attach/port-forward
# (Project 7 M8, D16). A table with no rows yet, or not in the workspace, is skipped and keeps its committed schema.
set -euo pipefail
cd "$(dirname "$0")/.."

DAYS="${1:-30}"
RG="${LA_RG:-rg-slz-platform}"
WS="${LA_WORKSPACE:-log-slz-platform}"
TABLES=(
  "AzureActivity|"
  "StorageBlobLogs|"
  "NTANetAnalytics|"
  "ContainerRegistryRepositoryEvents|"
  "AzureDiagnostics|ResourceProvider == 'MICROSOFT.KEYVAULT'"
  "AKSAuditAdmin|tostring(ObjectRef.apiGroup) == 'rbac.authorization.k8s.io' or tostring(ObjectRef.subresource) in ('exec', 'attach', 'portforward')"
)
MASK="00000000-0000-0000-0000-000000000000"

SUB="$(az account show --query id -o tsv)"
WSID="$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query customerId -o tsv)"
mkdir -p schemas data/import
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "workspace $WS ($WSID), last ${DAYS}d"
for entry in "${TABLES[@]}"; do
  T="${entry%%|*}"
  filter="${entry#*|}"
  q="$T | where TimeGenerated > ago(${DAYS}d)"
  [[ -n "$filter" ]] && q="$q | where $filter"
  jq -n --arg q "$q | sort by TimeGenerated asc" '{query: $q}' > "$tmp/body.json"

  if ! az rest --method post --resource https://api.loganalytics.io \
       --url "https://api.loganalytics.io/v1/workspaces/$WSID/query" \
       --body @"$tmp/body.json" -o json > "$tmp/$T.json" 2> "$tmp/$T.err"; then
    printf '%-34s skipped: %s\n' "$T" "$(head -n1 "$tmp/$T.err" | cut -c1-160)"
    continue
  fi
  if [[ "$(jq '.tables[0].rows | length' "$tmp/$T.json")" == "0" && -f "schemas/$T.kql" ]]; then
    printf '%-34s skipped: no rows, schemas/%s.kql kept\n' "$T" "$T"
    : > "data/import/$T.csv"
    continue
  fi

  # Schema: exact LA column names/types, bracket-quoted (handles reserved words)
  jq -r --arg t "$T" '.tables[0].columns
    | map("[\"" + .name + "\"]:" + .type)
    | ".create-merge table " + $t + " (" + join(", ") + ")"' "$tmp/$T.json" > "schemas/$T.kql"

  # Rows: CSV in column order; dynamic -> JSON text; subscription id masked (case-insensitive)
  jq -r --arg sub "$SUB" --arg mask "$MASK" '.tables[0].rows[]
    | map(if type == "string" then gsub($sub; $mask; "i")
          elif type == "object" or type == "array" then (tojson | gsub($sub; $mask; "i"))
          else . end)
    | @csv' "$tmp/$T.json" > "data/import/$T.csv"

  printf '%-34s %6s rows  %3s columns\n' "$T" \
    "$(jq '.tables[0].rows | length' "$tmp/$T.json")" \
    "$(jq '.tables[0].columns | length' "$tmp/$T.json")"
done

# AKSAudit (every verb, get and list included) has AKSAuditAdmin's columns (Microsoft Learn's table references). The
# platform sends kube-audit-admin only, so AKSAudit has no rows to export; its schema is derived so the exec rule's
# `union isfuzzy=true AKSAudit, AKSAuditAdmin` and its fixtures work locally (D16).
if [[ -f schemas/AKSAuditAdmin.kql ]]; then
  sed 's/^\.create-merge table AKSAuditAdmin (/.create-merge table AKSAudit (/' schemas/AKSAuditAdmin.kql > schemas/AKSAudit.kql
  echo "AKSAudit                           schema derived from AKSAuditAdmin"
fi