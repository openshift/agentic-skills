#!/bin/bash
# Detect recent changes that may have caused an issue: rollouts, image pulls,
# and scaling events.
#
# Usage: check-recent-changes.sh [namespace] [minutes]
#   namespace: target namespace (default: current). Cluster-level changes always included.
#   minutes:   time window (default: 60)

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
if [[ -n "$NAMESPACE" ]]; then
  NS_ARGS=(-n "$NAMESPACE")
fi

# Deployment rollout status in namespace
DEPLOYMENTS="[]"
if [[ -n "$NAMESPACE" ]]; then
  DEPLOY_JSON=$(oc get deployments "${NS_ARGS[@]}" -o json 2>/dev/null) || DEPLOY_JSON='{"items":[]}'
  require_json "$DEPLOY_JSON" "deployment list"
  DEPLOYMENTS=$(echo "$DEPLOY_JSON" | jq '[.items[] | select(
      (.status.conditions[]? | select(.type=="Progressing" and .status=="True" and (.reason? == "NewReplicaSetAvailable" or .reason? == "ReplicaSetUpdated")))
      or (.status.unavailableReplicas // 0) > 0
    ) | {
      name: .metadata.name,
      namespace: .metadata.namespace,
      ready: "\(.status.readyReplicas // 0)/\(.spec.replicas // 0)",
      updated: (.status.updatedReplicas // 0),
      unavailable: (.status.unavailableReplicas // 0),
      last_update: (.status.conditions[] | select(.type=="Progressing") | .lastUpdateTime)
    }]' 2>/dev/null || echo "[]")
fi

CUTOFF=$(compute_cutoff "$MINUTES")

# Fetch events once, filter into rollout and image-pull categories
ALL_EVENTS=$(oc get events "${NS_ARGS[@]}" --sort-by='.lastTimestamp' -o json 2>/dev/null) || \
  ALL_EVENTS='{"items":[]}'
require_json "$ALL_EVENTS" "events"

ROLLOUT_EVENTS=$(echo "$ALL_EVENTS" | jq --arg cutoff "$CUTOFF" '[
    .items[]
    | (.series.lastObservedTime // .lastTimestamp // .eventTime) as $time
    | select($time != null and $time >= $cutoff)
    | select(.reason | test("ScalingReplicaSet|DeploymentRollback|Scheduled|Pulled|Created|Started|Killing"; "i"))
    | {
        time: $time,
        reason: .reason,
        object: "\(.involvedObject.kind)/\(.involvedObject.name)",
        namespace: .involvedObject.namespace,
        message: .message
      }
  ]' 2>/dev/null || echo "[]")

IMAGE_EVENTS=$(echo "$ALL_EVENTS" | jq --arg cutoff "$CUTOFF" '[
    .items[]
    | (.series.lastObservedTime // .lastTimestamp // .eventTime) as $time
    | select($time != null and $time >= $cutoff)
    | select(.reason == "Pulled" or .reason == "Pulling")
    | {
        time: $time,
        object: "\(.involvedObject.kind)/\(.involvedObject.name)",
        namespace: .involvedObject.namespace,
        message: .message
      }
  ]' 2>/dev/null || echo "[]")

jq -n \
  --arg ns "${NAMESPACE:-cluster}" \
  --arg minutes "$MINUTES" \
  --argjson rollouts "$ROLLOUT_EVENTS" \
  --argjson images "$IMAGE_EVENTS" \
  --argjson deployments "$DEPLOYMENTS" \
  '{
    namespace: $ns,
    time_window_minutes: ($minutes | tonumber),
    rollout_events: $rollouts,
    image_pull_events: $images,
    active_rollouts: $deployments
  }'
