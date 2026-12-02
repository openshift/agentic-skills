#!/bin/bash
# Query Prometheus for firing instances of a specific alert.
# Returns the full label set for each firing instance.
#
# Usage: query-alert.sh <alert_name>

set -euo pipefail

if [[ "${1:-}" == "--" ]]; then
  shift
fi

error_json() {
  local code="$1"
  local message="$2"
  local suggestion="${3:-}"
  if [[ -n "$suggestion" ]]; then
    jq -n --arg c "$code" --arg m "$message" --arg s "$suggestion" \
      '{error:true, code:$c, message:$m, suggestion:$s}'
  else
    jq -n --arg c "$code" --arg m "$message" \
      '{error:true, code:$c, message:$m}'
  fi
  exit 1
}

require_command() {
  local cmd="$1"
  if ! command -v "$cmd" &>/dev/null; then
    error_json "MISSING_TOOL" "$cmd is not available on PATH" "Install $cmd or verify the container image includes it"
  fi
}

require_arg() {
  local value="$1"
  local name="$2"
  local usage="${3:-}"
  if [[ -z "$value" ]]; then
    if [[ -n "$usage" ]]; then
      error_json "MISSING_ARG" "$name is required" "$usage"
    else
      error_json "MISSING_ARG" "$name is required"
    fi
  fi
}

urlencode() {
  printf '%s' "$1" | python3 -c "import sys, urllib.parse; print(urllib.parse.quote(sys.stdin.read()))"
}

prometheus_get() {
  local path="$1"
  if [[ -z "${TOKEN:-}" || -z "${THANOS_URL:-}" ]]; then
    require_command oc
    if ! oc whoami &>/dev/null; then
      error_json "AUTH_FAILED" "Cannot authenticate to cluster" "Run: oc login <cluster-url>"
    fi
    TOKEN=$(oc whoami -t 2>/dev/null) || \
      error_json "AUTH_FAILED" "Cannot get bearer token" "Run: oc login <cluster-url>"
    THANOS_URL=$(oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) || \
      error_json "ROUTE_NOT_FOUND" "thanos-querier route not found in openshift-monitoring" \
        "Verify the openshift-monitoring namespace exists and the route is exposed"
    if [[ -z "$THANOS_URL" ]]; then
      error_json "ROUTE_NOT_FOUND" "thanos-querier route has no host" \
        "Check: oc get route thanos-querier -n openshift-monitoring"
    fi
  fi
  if [[ -z "$TOKEN" ]]; then
    error_json "NOT_CONFIGURED" "TOKEN is not set" "Set TOKEN or log in with oc login <cluster-url>"
  fi

  local http_code
  local tmpfile
  local stderr_file
  tmpfile=$(mktemp)
  stderr_file=$(mktemp)
  trap 'rm -f "$tmpfile" "$stderr_file"' RETURN

  wget -qO "$tmpfile" --no-check-certificate \
    --header="Authorization: Bearer $TOKEN" \
    --server-response \
    "https://${THANOS_URL}${path}" 2>"$stderr_file" || true

  http_code=$(grep "HTTP/" "$stderr_file" 2>/dev/null | tail -1 | awk '{print $2}') || true

  if [[ ! -s "$tmpfile" ]]; then
    error_json "PROMETHEUS_ERROR" "No response from Prometheus at ${THANOS_URL}${path}" \
      "Verify TOKEN and THANOS_URL, or unset both to rediscover cluster credentials"
  fi

  if [[ -n "$http_code" && "$http_code" -ge 400 ]] 2>/dev/null; then
    local body
    body=$(cat "$tmpfile")
    case "$http_code" in
      401) error_json "AUTH_EXPIRED" "Prometheus returned 401 Unauthorized" \
             "Unset TOKEN and THANOS_URL to rediscover cluster credentials" ;;
      403) error_json "FORBIDDEN" "Prometheus returned 403 Forbidden" \
             "ServiceAccount lacks cluster-monitoring-view ClusterRoleBinding" ;;
      *)   error_json "PROMETHEUS_HTTP_${http_code}" "Prometheus returned HTTP ${http_code}" \
             "Response: ${body:0:200}" ;;
    esac
  fi

  cat "$tmpfile"
}

require_command jq
require_command python3
require_arg "${1:-}" "alert name" "Usage: query-alert.sh <alert_name>"

ALERT_NAME="$1"
if [[ ! "$ALERT_NAME" =~ ^[a-zA-Z_:][a-zA-Z0-9_:]*$ ]]; then
  error_json "INVALID_ARG" "Invalid alert name: '$ALERT_NAME'" \
    "Alert names must match ^[a-zA-Z_:][a-zA-Z0-9_:]*$"
fi
PROMQL="ALERTS{alertname=\"${ALERT_NAME}\",alertstate=\"firing\"} == 1"
QUERY=$(urlencode "$PROMQL")

RESPONSE=$(prometheus_get "/api/v1/query?query=${QUERY}")

echo "$RESPONSE" | jq --arg name "$ALERT_NAME" '{
  alert_name: $name,
  firing: (.data.result | length > 0),
  instance_count: (.data.result | length),
  instances: .data.result
}'
