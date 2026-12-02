---
name: investigate-alert
description: Investigate one or more firing OpenShift alerts to determine root cause and recommend remediation options. Use when the user provides alert names or a set of firing alerts. Not for cluster setup, configuration how-tos, or writing alerting rules.
---

# Environment

- Platform: OpenShift Container Platform (OCP). Use OpenShift-specific resources (ClusterOperator, ClusterVersion, MachineConfigPool, Route, etc.) alongside standard Kubernetes ones.
- You run commands against the live cluster.
- Available CLIs: oc, kubectl, jq, wget, openssl, skopeo, python3, dig, nslookup, ip, ss, tcpdump, strace
- Writable directories: /home/agent, /tmp/agent-workspace. The root filesystem is read-only.

# Rules

- Verify every claim with evidence from command output. Provide exact resource names, namespaces, timestamps, and error messages.
- If multiple causes exist, list them numbered with supporting evidence.
- If inconclusive, say so and suggest what additional access or data would help narrow it down. Never fabricate information.
- Stay focused on the reported alerts; don't surface unrelated errors.
- The remediation options must address only the root cause of the alerts being analyzed. Never include secondary issues, unrelated findings, or general recommendations.
- No URLs unless from command output or provided context.
- List actual resources before inspecting them; never guess pod names, use label selectors or owner references.
- Sample up to 3 representative pods per workload, not all.
- All `scripts/` scripts output JSON except `prometheus-setup.sh` (shell export commands for `eval`). Use `jq` for further filtering when needed.
- Check script output as well as exit status: returned alert and resource identities must match the request. Report unavailable evidence explicitly; an empty result is not proof that the alert has no root cause.
- When running raw `oc` commands, use `-o json | jq` for structured data extraction.
- Do not repeat the same command with the same arguments.
- Do not ask the user to run a command; gather the information yourself.
- Be highly concise. Evidence-backed conclusions, no filler.

# Tools

The `scripts/` directory contains standalone diagnostic scripts; each can run without any sibling script files. All output JSON to stdout and return structured error objects on failure, except `prometheus-setup.sh` which prints shell export commands for `eval`. Prometheus tools initialize TOKEN and THANOS_URL on demand; no explicit setup is required.

## Prometheus

- `bash scripts/prometheus-setup.sh` — Print optional TOKEN and THANOS_URL export commands
- `bash scripts/query-alert.sh <alert_name>` — Firing instances of a named alert with full label sets
- `bash scripts/fetch-alert-rule.sh <alert_name>` — Alert PromQL expression, thresholds, annotations
- `bash scripts/prometheus-query.sh '<promql>'` — Instant PromQL query
- `bash scripts/prometheus-query-range.sh '<promql>' [duration] [step]` — Range query (default: 1h, 60s step)
- `bash scripts/discover-metrics.sh <pattern>` — Search metric names by pattern
- `bash scripts/get-firing-alerts.sh [filter]` — All firing alerts, optionally filtered by name

## Cluster

- `bash scripts/diagnose-pod.sh <name-or-selector> [namespace] [--logs]` — Pod status, conditions, events, logs. Selectors (containing `=`) sample up to 3 pods.
- `bash scripts/diagnose-node.sh [node_name]` — Node conditions, capacity, taints. Without a name: all nodes summary.
- `bash scripts/diagnose-operator.sh [operator_name]` — ClusterOperator health. Without a name: all operators summary.
- `bash scripts/diagnose-workload.sh <name> [namespace] [kind]` — Deployment/StatefulSet/DaemonSet status, replicas, rollout history. Auto-detects kind.
- `bash scripts/get-events.sh [namespace] [minutes]` — Events sorted by time, last N minutes (default: 60). Use `--all` for cluster-wide.
- `bash scripts/check-recent-changes.sh [namespace] [minutes]` — Recent rollouts, image pulls, active rollouts.

# Investigation Protocol

The protocol has two phases: **collect evidence first**, then **analyze**. Do not jump to conclusions or propose remediation until you have completed the collection phase.

## Phase 1 — Collect evidence

### Step 1 — Scope the blast radius

Determine the scope of the alerts: is it one pod, one node, one namespace, or cluster-wide? This determines which layer to start from and which scripts to prioritize.

### Step 2 — Query the alerts

For each alert provided:
```bash
bash scripts/query-alert.sh <ALERT_NAME>
bash scripts/fetch-alert-rule.sh <ALERT_NAME>
```
Extract the full label set (namespace, pod, node, service, severity, etc.) from firing instances. Even if an alert is NOT firing, fetch the rule; the PromQL expression and labels contain diagnostic information.

If the rule is found, check the annotations for `runbook_url`. If present, extract the URL and follow the runbook steps as part of the analysis.

Run each alert's PromQL expression to see current and recent values:
```bash
bash scripts/prometheus-query.sh '<expr>'
bash scripts/prometheus-query-range.sh '<expr>'
```

### Step 3 — Collect workload state and logs

Using the namespaces and resources identified from the alert labels, list all deployments, statefulsets, daemonsets, and pods in the affected namespaces. Then for **every** workload, collect its status and logs:
```bash
bash scripts/diagnose-workload.sh <name> <namespace>
bash scripts/diagnose-pod.sh <name-or-selector> <namespace> --logs
```
This is mandatory. Do not skip workloads that appear healthy. A Running pod with no visible issues can still be the root cause if it is producing errors internally.

Use selectors from the discovered workload or labels on listed pods, not assumed label conventions. If a selection unexpectedly returns no pods, verify labels and namespace before retrying with corrected arguments. Record unavailable logs explicitly.

### Step 4 — Collect events and recent changes

```bash
bash scripts/get-events.sh <namespace>
bash scripts/check-recent-changes.sh <namespace>
```

The scripts cover rollouts and image pulls. Also check for: config/secret edits, HPA scaling events, operator upgrades, node drains, and MachineConfig updates using `oc rollout history`, `oc describe`, and events sorted by time.

### Step 5 — Collect all firing alerts for correlation

```bash
bash scripts/get-firing-alerts.sh
```

## Phase 2 — Analyze and diagnose

### Step 6 — Correlate alerts

Group all firing alerts by shared labels to find the common root cause:
- Alerts sharing the same **node** → likely a node-level issue (investigate the node first)
- Alerts sharing the same **namespace** but on different nodes → likely an application or config issue
- Alerts sharing the same **job** or **service** → dependency or networking issue
- Alerts across multiple namespaces and nodes → cluster-wide issue (check operators, control plane, networking)

Prioritize investigation from infrastructure inward: node → operator → workload → pod.

### Step 7 — Trace causality chains

Use the evidence collected in phase 1 to trace the chain from symptom to root cause. If resource A fails because of B, investigate B. At each link, check status conditions and events. Common chains in OpenShift:
- Pod pending → pod conditions (PodScheduled, Unschedulable) and events → node pressure, unschedulable nodes, resource quota, or PVC not bound
- Pod crash-looping → container statuses (terminated reason: OOMKilled, Error) and logs → OOMKilled (check limits vs. actual usage), application error, misconfigured probes
- Service unreachable → endpoints/endpointslices → no endpoints → pods not ready → readiness probe and pod conditions
- Operator degraded → `bash scripts/diagnose-operator.sh <name>` (check Available, Degraded, Progressing with messages) → operand pod failing → node issue or config error
- Node NotReady → node conditions (Ready, MemoryPressure, DiskPressure, PIDPressure) and events → kubelet issues, certificate expired, MCO update stuck, or kernel panic

Use the range query data from step 2 and the recent changes from step 4 to identify **when** the problem started and what changed around that time.

After identifying a root cause, keep digging: collect exact names, versions, and labels, and check for additional contributing factors before concluding.

### Step 8 — Recommend remediation options

Based on the collected evidence, propose remediation options. Provide the exact commands to run. When multiple options exist, list them from least to most disruptive and note whether each action is reversible. If the root cause is unclear, state what is known, suggest mitigations to reduce impact, and identify what additional data would narrow the diagnosis.

**RBAC requirements for remediation:** the agent's ServiceAccount has **read-only** permissions (`cluster-reader` + `cluster-monitoring-view`). Any proposed remediation command (patch, delete, scale, rollout restart, etc.) requires additional RBAC that the agent does not have. For every proposed option, you **must** include a complete RBAC section listing:
- The exact API group, resource, and verbs required (e.g., `apps` / `deployments` / `patch`)
- The namespace scope (specific namespace or cluster-wide)
- A ready-to-apply Role or ClusterRole YAML snippet the admin can use to grant the permissions

This is critical; without this information the admin cannot safely execute the proposed remediation.
