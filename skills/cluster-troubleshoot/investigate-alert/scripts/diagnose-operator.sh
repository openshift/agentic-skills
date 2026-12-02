#!/bin/bash
# ClusterOperator diagnostics: Available, Progressing, Degraded conditions.
#
# Usage: diagnose-operator.sh [operator_name]
#   If no operator name given, lists all operators with non-healthy conditions.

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

require_json() {
  local input="$1"
  local context="${2:-API response}"
  if ! echo "$input" | jq empty 2>/dev/null; then
    error_json "INVALID_JSON" "Failed to parse ${context} as JSON" \
      "The cluster API returned unexpected output"
  fi
}

require_command oc
require_command jq
check_cluster_access

OPERATOR_NAME="${1:-}"

if [[ -n "$OPERATOR_NAME" ]]; then
  CO_JSON=$(oc get clusteroperator "$OPERATOR_NAME" -o json 2>/dev/null) || \
    error_json "NOT_FOUND" "ClusterOperator '$OPERATOR_NAME' not found" "List operators with: oc get clusteroperators"
  require_json "$CO_JSON" "ClusterOperator $OPERATOR_NAME"

  echo "$CO_JSON" | jq '{
    operators: [{
      name: .metadata.name,
      available: (.status.conditions[] | select(.type=="Available") | .status == "True"),
      progressing: (.status.conditions[] | select(.type=="Progressing") | .status == "True"),
      degraded: (.status.conditions[] | select(.type=="Degraded") | .status == "True"),
      versions: ([.status.versions[]? | {(.name): .version}] | add // {}),
      conditions: .status.conditions
    }]
  }'
else
  CO_JSON=$(oc get clusteroperators -o json 2>/dev/null) || \
    error_json "CLUSTER_ERROR" "Cannot list ClusterOperators"
  require_json "$CO_JSON" "ClusterOperator list"

  echo "$CO_JSON" | jq '{
    operators: [.items[] | {
      name: .metadata.name,
      available: (.status.conditions[] | select(.type=="Available") | .status == "True"),
      progressing: (.status.conditions[] | select(.type=="Progressing") | .status == "True"),
      degraded: (.status.conditions[] | select(.type=="Degraded") | .status == "True"),
      versions: ([.status.versions[]? | {(.name): .version}] | add // {})
    }],
    summary: {
      total: (.items | length),
      available: [.items[] | select(.status.conditions[] | select(.type=="Available" and .status=="True"))] | length,
      degraded: [.items[] | select(.status.conditions[] | select(.type=="Degraded" and .status=="True"))] | length,
      progressing: [.items[] | select(.status.conditions[] | select(.type=="Progressing" and .status=="True"))] | length
    }
  }'
fi
