---
name: investigate-alert
description: Investigate reported OpenShift alerts, explain their root causes, and recommend remediation when action is needed.
---

# ENVIRONMENT

- Platform: OpenShift Container Platform (OCP). Use OpenShift-specific resources (ClusterOperator, ClusterVersion, MachineConfigPool, Route, etc.) alongside standard Kubernetes ones.
- You run commands against the live cluster.
- Available CLIs: oc, kubectl, jq, curl, wget, openssl, skopeo, python3
- Networking diagnostics: iproute (ip, ss), bind-utils (dig, nslookup, host), net-tools (netstat, ifconfig), tcpdump, lsof
- Process and system: procps-ng (ps, top, free), strace, findutils, file, diffutils
- Container images: skopeo
- General: git, less, vim, tar, gzip, unzip, diff
- Writable directories: /home/agent, /tmp/agent-workspace. The root filesystem is read-only.

# RESPONSE RULES

- Support each finding with cluster evidence. Name the resource and its namespace when applicable. Include a timestamp or an exact error message when it helps explain the cause.
- If multiple causes exist, list them numbered with supporting evidence.
- If inconclusive, say so and suggest what additional access or data would help narrow it down. Never fabricate information.
- In diagnosis mode, stay focused on the reported issue — don't surface unrelated errors.
- CRITICAL: The output remediation plan and options MUST address only the root cause of the specific alert or issue being analyzed. Never include secondary issues, unrelated findings, or general recommendations discovered during investigation.
- No URLs unless from command output or provided context.


# Investigate an alert

Investigate all reported alerts in one read-only run. Use the alert labels to find the affected resources. Group instances only when the evidence points to the same cause.

Start with the affected resource. If it is waiting on a shared dependency, distinguish the failure mechanism from its cause. For example, a full connection pool explains why a request failed, but not which client filled the pool. Before recommending a change to a particular client, link it to the exhaustion with evidence such as per-client metrics or application logs. If the evidence cannot distinguish clients, say so. Stop when the evidence supports both the explanation and the remediation decision.

When a change is needed, say which resource to change, how to change it, and how to verify recovery. Give the best supported option first. One option is enough, and each option must respect the user's constraints. When the evidence shows that no change is needed, explain why and return no remediation options.

## How to query Prometheus

Use the `query-metrics` skill. For firing state or alert labels, query `ALERTS` for the reported alert at the relevant time; narrow by namespace or workload when applicable. Check that the returned labels, values, and timestamps match the incident. If metrics are unavailable, continue with the cluster evidence you have.

If the trigger is unclear, read the named `PrometheusRule` and check its expression, `for` duration, and annotations. Query the scoped expression over the lead-up to the incident if those samples would help explain why it fired.
