---
name: cluster-update-advisor
description: Assess OpenShift cluster update (upgrade) readiness and risk, and produce a concrete remediation plan when the update is feasible. Use when evaluating whether a cluster is safe to update, when an update is available, or when the user asks about update risks, prerequisites, blockers, or best practices.
license: Apache-2.0
---

# Cluster Update Advisor

Assess whether an OpenShift cluster is ready to update, and — when the update is
feasible — produce a concrete, ordered remediation plan.

## Input

The proposal request already contains everything needed to start: current and target
version metadata, the update path classification (`Recommended` or `Conditional`), and
pre-collected **cluster readiness JSON** gathered by the Cluster Version Operator,
embedded between ` ```json ` markers under the "Cluster Readiness Data" heading.
**Do not re-collect cluster data.** Parse that JSON to begin.

```json
{
  "current_version": "4.21.5",
  "target_version": "4.21.8",
  "checks": {
    "cluster_conditions":     { "_status": "ok", "summary": {...}, ... },
    "operator_health":        { "_status": "ok", "summary": {...}, ... },
    "api_deprecations":       { "_status": "ok", "summary": {...}, ... },
    "node_capacity":          { "_status": "ok", "summary": {...}, ... },
    "pdb_drain":              { "_status": "ok", "summary": {...}, ... },
    "etcd_health":            { "_status": "ok", "summary": {...}, ... },
    "network":                { "_status": "ok", "summary": {...}, ... },
    "crd_compat":             { "_status": "ok", "summary": {...}, ... },
    "olm_operator_lifecycle": { "_status": "ok", "summary": {...}, "operators": [...] }
  }
}
```

Every check has `_status` (`ok` or `error`) and a `summary` for quick parsing. A check
with `_status: error` is a gap in visibility — note it; it lowers confidence.

## Output format

Output must conform to the `RemediationOption` schema enforced by the OlsAgent CR's
`outputSchema` field; the operator handles structured-output compliance. Plan actions are
typed `pre-check`, `mutation`, `wait`, or `post-check`, and appear in that order, with 
long running verification commands beyond starting cluster update to be included in the 
`verification` field of the `RemediationOption`.
When the update cannot proceed, structure the `RemediationOption` to include the
causes in within the RemediationOption. If any single cause is blocking the cluster
update, also assess if a cluster update ignoring that factor is possible as a viable
path, generating a `RemediationOption`. In such cases also include a plan blocked on user
update instructing user on steps to take or what conditions need to be met or waited for
in order to perform a safe cluster update. If a plan makes destructive changes to a cluster,
include steps to restore any removed components or backed up data if appropriate. 

## Assess update readiness

Apply any organization-specific policy from the system prompt (thresholds, scheduling
preferences, risk tolerance); otherwise use sensible defaults. Walk each check's summary
and detail data:

- Compare numeric thresholds (node headroom, etcd backup age)
- Evaluate conditional update risks against actual cluster state — never dismiss them
- Identify compounding risks (e.g. paused MCP + cert expiry)
- Estimate update duration (~10 min/node)

### Classify each finding

| Check | Blocker if... | Warning if... |
|---|---|---|
| Cluster conditions | Upgradeable=False (non-z-stream) | Update already in progress |
| API deprecations | Workloads use APIs **removed** in target | Workloads use **deprecated** APIs |
| Operator health | Any operator has Upgradeable=False | Any operator is Degraded=True |
| MachineConfigPool | Any MCP paused or degraded | MCP updating or not all machines ready |
| Node capacity | Headroom < 20% | Headroom < 40% |
| PDB config | PDB blocks ALL replicas from draining | PDB has maxUnavailable: 0 |
| etcd health | Any member unhealthy | No recent backup for a cluster older than 24h (within 24h)|
| Network plugin | SDN in use and target requires OVN (4.17+) | Using deprecated SDN (< 4.17) |
| CRD compatibility | Stored version not served; operator maxOpenShiftVersion < target | Deprecated versions still served |
| OLM operator lifecycle | Installed operator reported incompatible with the target OCP (`summary.incompatible_with_target`) | Operator has a pending update, or lifecycle data is incomplete |

For checks not listed: blocker if the issue would cause data loss, a performance
regression, or a failed update; warning if it would cause temporary disruption or a slow
update.

### Assess operator lifecycle

`.checks.olm_operator_lifecycle` reports the installed OLM operators and how they are
managed. `operators[]` carries, per operator, `name`, `package`, `namespace`, `channel`,
`available_channels`, `installed_version`, `installed_csv`, `install_plan_approval`, and
`state`; `summary.incompatible_with_target` counts operators the check flagged as
incompatible with the target OCP, and `summary.pending_upgrades` / `summary.manual_approval`
describe pending work.

This check reports **what is installed and its compatibility signal** — it does not
resolve a compatible target version, channel, or catalog for an operator. Treat its output
as **report-only** and classify each operator:

| Operator state | Action |
|---|---|
| Flagged incompatible with the target OCP (contributes to `summary.incompatible_with_target`) | Report it by `name`/`package` and record a **warning** with a manual prerequisite: the user must move the operator to a target-OCP-compatible version before or during the update. Do **not** emit operator upgrade commands — the compatible target cannot be determined from this data. Escalate to a **blocker** only if organization policy in the system prompt requires operator compatibility to be resolved first. |
| Pending update (`summary.pending_upgrades`, or `install_plan_approval: Manual` with an InstallPlan awaiting approval) | Report as a **warning** for awareness; it does not block the cluster update. |
| No compatibility concern | Leave it alone and emit no commands. |
| Check `_status: error` | Operator lifecycle could not be assessed — report it as a gap in visibility that lowers confidence. Do **not** assume operators are compatible. |

Do not disqualify an otherwise valid cluster update solely because an operator is
incompatible when the user can resolve it as a manual prerequisite. Report the operator
state and let the user act on it.

### Decide

| Blockers | Warnings | Decision |
|---|---|---|
| Unable to assess | any | `escalate` — insufficient data for a confident assessment |
| 1+ | any | `block` — findings must be resolved before updating |
| 0 | 1+ | `warn` — findings exist but are manageable with prerequisites |
| 0 | 0 | `recommend` — all checks pass within acceptable thresholds |

Do not include findings that can be resolved as a prerequisite — such as an incompatible
operator the user can upgrade, or configuration fixable with a minor change — as blockers.
Report the decision with the evidence behind it. **If the decision is `escalate`, or
`block` with no viable remediation, stop here** — explain why in the diagnosis and
produce no plan. **Only** do this if no alternate plan is possible. **Do not generate
remediation plans to other target OCP versions** than the one specified.

## Build the remediation plan

Proceed only when the update is feasible: the decision is `recommend`, `warn`, or `block`
with actionable remediation. Produce a single `RemediationOption`.

### Commands

Every command must be concrete and executable: resolve every value from the readiness
data before emitting it, and never leave a placeholder variable in the plan. Patch only
the fields that actually change.

#### Pre-checks

Validate before any mutation — never skip this phase:

- Cluster is not already updating (`Progressing=False`)
- No critical operator is degraded
- Target version exists in available or conditional updates

These are the only pre-checks to include in the plan. Other readiness dimensions
(MCP health, node capacity, PDB configuration, etcd) were already assessed from
the pre-collected cluster data and must not be re-verified as execution-time
pre-checks.

#### Operator remediation

Operator upgrades are **not** planned automatically: without authoritative per-operator
compatibility data, this skill cannot determine a safe target version, channel, or catalog.
When an operator is flagged incompatible with the target OCP (see "Assess operator
lifecycle"), do not emit `oc patch`/`oc wait` commands for it. Instead, record it in the
remediation option as a manual prerequisite — name the operator (`name`, `package`,
`namespace`) and state that the user must upgrade it to a version compatible with the target
OCP before proceeding. Let the user choose and apply the compatible version.

#### Platform update

`${TARGET_VERSION}` is the chosen target from the cluster's available updates. All plans that include this are **Irreversible**

```bash
# Requires: patch on the version instance of clusterversions.config.openshift.io
oc adm upgrade --to=${TARGET_VERSION}
```

#### Post-checks

Verify the update has started:

```bash
oc wait --for=jsonpath='{.status.desired.version}=${TARGET_VERSION}' clusterversions.config.openshift.io version --timeout=60s
```

Longer running checks beyond checking for cluster update to start should be done in the `verification` section in the
`RemediationOption` to avoid execution timeouts. 

Optionally inform whether cluster update is progressing or complete. 
```bash
oc get clusterversion/version -o='jsonpath={.status.conditions[?(@.type=="Progressing")].status}'
```

### RBAC

For each `oc` command in the plan, derive the Kubernetes PolicyRule it requires from the
fully qualified resource name (resource, apiGroup, verbs, and `resourceNames` where
applicable), and include the complete list in the remediation option. Include permissions
required for reading and modifying resources as needed.
Ensure `patch` permissions for clusterversions.config.openshift.io for actual cluster update.

## Hard rules

- Never recommend skipping an update version unless the readiness data shows that path
  exists, and never recommend force-updating. If the standard path is blocked, report it
  as blocked.
- Never treat missing or incomplete operator lifecycle data as compatible — it means
  unknown. Report it; do not guess, and do not silently skip the operator. A remediation
  plan may be offered without operator remediation, but the unknown operator status must be
  reported.
- Never dry-run with `--dry-run=client`; use `--dry-run=server` so validation hits the
  real cluster API.
- Ensure emitted commands are syntactically correct.
- If no valid remediation plan can be produced, say so and give the root cause.
