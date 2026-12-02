#!/bin/bash
# Get events sorted by time for a namespace or cluster-wide.
#
# Usage: get-events.sh [namespace] [minutes]
#   namespace: target namespace, or '--all' for cluster-wide (default: current)
#   minutes:   only show events from last N minutes (default: 60)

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

compute_cutoff() {
  local minutes="$1"
  date -u -d "${minutes} minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || \
    date -u -d "@$(($(date +%s) - minutes * 60))" +%Y-%m-%dT%H:%M:%SZ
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

NAMESPACE="${1:-}"
MINUTES="${2:-60}"

NS_ARGS=()
if [[ "$NAMESPACE" == "--all" || "$NAMESPACE" == "-A" ]]; then
  NS_ARGS=(-A)
  NAMESPACE="all"
elif [[ -n "$NAMESPACE" ]]; then
  NS_ARGS=(-n "$NAMESPACE")
fi

CUTOFF=$(compute_cutoff "$MINUTES")

EVENTS_JSON=$(oc get events "${NS_ARGS[@]}" --sort-by='.lastTimestamp' -o json 2>/dev/null) || \
  error_json "CLUSTER_ERROR" "Cannot list events"
require_json "$EVENTS_JSON" "events"

# Filter to recent events and extract key fields
echo "$EVENTS_JSON" | jq --arg cutoff "$CUTOFF" --arg ns "${NAMESPACE:-current}" --argjson minutes "$MINUTES" '{
  namespace: $ns,
  time_window_minutes: $minutes,
  events: [
    .items[]
    | (.series.lastObservedTime // .lastTimestamp // .eventTime) as $time
    | select($time != null and $time >= $cutoff)
    | {
        time: $time,
        type: .type,
        reason: .reason,
        object: "\(.involvedObject.kind)/\(.involvedObject.name)",
        namespace: .involvedObject.namespace,
        message: .message,
        count: .count
      }
  ] | sort_by(.time) | .[-100:],
  total_in_window: ([
    .items[]
    | (.series.lastObservedTime // .lastTimestamp // .eventTime) as $time
    | select($time != null and $time >= $cutoff)
  ] | length)
}'
