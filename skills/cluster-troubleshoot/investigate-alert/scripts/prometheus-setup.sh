#!/bin/bash
# Establish Prometheus access credentials for the session.
# Prints export commands to stdout for eval.
#
# Usage: eval $(bash scripts/prometheus-setup.sh)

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

check_cluster_access() {
  if ! oc whoami &>/dev/null; then
    error_json "AUTH_FAILED" "Cannot authenticate to cluster" "Run: oc login <cluster-url>"
  fi
}

require_command oc
require_command jq
check_cluster_access

TOKEN=$(oc whoami -t 2>/dev/null) || \
  error_json "AUTH_FAILED" "Cannot get bearer token" "Run: oc login <cluster-url>"

THANOS_URL=$(oc get route thanos-querier -n openshift-monitoring -o jsonpath='{.spec.host}' 2>/dev/null) || \
  error_json "ROUTE_NOT_FOUND" "thanos-querier route not found in openshift-monitoring" \
    "Verify the openshift-monitoring namespace exists and the route is exposed"

if [[ -z "$THANOS_URL" ]]; then
  error_json "ROUTE_NOT_FOUND" "thanos-querier route has no host" \
    "Check: oc get route thanos-querier -n openshift-monitoring"
fi

printf 'export TOKEN=%q\n' "$TOKEN"
printf 'export THANOS_URL=%q\n' "$THANOS_URL"
