#!/usr/bin/env bash
# Resolve what else a change to an Argo CD object would affect, so a recommendation
# can state its impact instead of only its urgency.
#
#   scripts/blast-radius.sh <kind> <name> [namespace]
#
#   scripts/blast-radius.sh ArgoCD openshift-gitops openshift-gitops
#   scripts/blast-radius.sh AppProject team-a openshift-gitops
#   scripts/blast-radius.sh Application payments openshift-gitops
#
# STRICTLY READ-ONLY: only get/api-resources. It never mutates anything.
#
# Why this exists: a diff answers "what changes on this object". Most Argo CD objects
# are fan-out points, so that is rarely the question that matters. A one-field edit to
# an ArgoCD CR looks trivial and restarts components every Application depends on.
#
# Exit codes: 0 = resolved (or nothing affected), 2 = usage, 3 = no cluster reachable,
#             4 = a lookup failed, so the radius is UNKNOWN rather than zero.
# Never non-zero merely because the blast radius is large — callers display, they do
# not gate on it.
#
# Source of truth: shared/gitops/blast-radius.sh. Each skill that uses it carries an
# identical copy in its own scripts/ so it ships with the skill however it is
# installed. Edit the shared file and run `make sync-shared`; CI fails on drift.
set -uo pipefail

KCTL="$(command -v oc >/dev/null 2>&1 && echo oc || echo kubectl)"
KIND="${1:-}"; NAME="${2:-}"; NS="${3:-}"

# Canonicalise the kind before dispatching. `oc` takes lowercase resource names,
# so someone who has just run `oc get applicationset` naturally types
# `applicationset` here too — and a case-sensitive match sent that to the "no
# fan-out rule for kind" branch, which reads like a finding rather than a typo.
# A blast-radius tool that quietly declines to compute is worse than one that
# errors, because the caller reports "impact not computed" and moves on.
case "$(printf '%s' "$KIND" | tr '[:upper:]' '[:lower:]')" in
  argocd|argocds)                    KIND=ArgoCD ;;
  # Short names included: they are the CRDs' own shortNames, so they are what
  # someone types straight after `oc get appset`.
  appproject|appprojects|appproj|appprojs)          KIND=AppProject ;;
  applicationset|applicationsets|appset|appsets)    KIND=ApplicationSet ;;
  application|applications|app|apps)                KIND=Application ;;
  rolloutmanager|rolloutmanagers)    KIND=RolloutManager ;;
  configmap|configmaps|cm)           KIND=ConfigMap ;;
esac

if [[ -z "$KIND" || -z "$NAME" ]]; then
  cat >&2 <<EOT
usage: $(basename "$0") <kind> <name> [namespace]
  kinds: ArgoCD | AppProject | ApplicationSet | Application | RolloutManager | ConfigMap
EOT
  exit 2
fi

if ! $KCTL api-resources >/dev/null 2>&1; then
  echo "NO CLUSTER REACHABLE — state the impact from the manifests instead, and say it was not verified against a live cluster." >&2
  exit 3
fi

# Full resource names throughout. Short names are ambiguous when ACM/MCE is installed:
# a bare `application` resolves to applications.app.k8s.io and reports NotFound for the
# wrong kind, which reads as "absent" rather than "you asked the wrong API".
APPS=applications.argoproj.io
APPSETS=applicationsets.argoproj.io

# "I could not determine this" must never render as "nothing is affected".
#
# Every count below comes from a `get` that used to be suffixed with 2>/dev/null.
# If the list call fails — RBAC denies it, the CRD is absent, the API times out —
# that produced an empty result, which produced a count of 0, which the caller
# reads as "no fan-out, safe to proceed". That is the same silent-undercount
# failure that made this script report 0 Applications for an ApplicationSet that
# owned two. A tool answering "what else does this touch" has to distinguish
# zero from unknown, and say so loudly when it cannot tell.
# A FILE, not a variable. Most of these lookups run inside $( ), and a variable
# set in a subshell never reaches the parent — so an earlier version printed
# "COULD NOT DETERMINE" to stderr and then cheerfully reported a count of 0 and
# exited 0. That is the exact silent-zero this guard exists to stop, reintroduced
# by the guard itself. The test suite caught it; nothing else would have.
UNKNOWN_FLAG="$(mktemp)"; rm -f "$UNKNOWN_FLAG"
trap 'rm -f "$UNKNOWN_FLAG"' EXIT
unknown_seen() { [[ -e "$UNKNOWN_FLAG" ]]; }
die_unknown() {
  : > "$UNKNOWN_FLAG"
  echo "  !! COULD NOT DETERMINE: $1" >&2
  echo "  !! Treat the blast radius as UNKNOWN, not as zero. Do not proceed on this output." >&2
}

# Run a read and distinguish failure from an empty result.
# Prints output on success; on failure prints nothing and flags UNKNOWN.
#
# stderr is kept OUT of the data. An earlier version captured 2>&1, so a successful
# but empty list ("No resources found", printed on stderr with exit 0) — or a
# deprecation warning, or a client-side throttling line — was counted as a result:
# a cluster with zero Rollouts reported one.
try_get() {
  local what="$1"; shift
  local out rc errf
  errf="$(mktemp)"
  out="$($KCTL "$@" 2>"$errf")"; rc=$?
  if [[ $rc -ne 0 ]]; then
    die_unknown "$what — ${KCTL} exited $rc: $(head -1 "$errf")"
    rm -f "$errf"
    return 1
  fi
  rm -f "$errf"
  printf '%s' "$out"
}

# Does a named object exist? Distinguishes absent from unreadable.
#
# Forbidden is checked FIRST: an RBAC denial can itself contain "not found" —
#   Error from server (Forbidden): ... RBAC: clusterrole.rbac.authorization.k8s.io
#   "admin-ext" not found
# — and matching that as "absent" reported "nothing resolved" with exit 0 for an
# object that exists and that we simply could not read.
exists() {  # exists <resource> <name> [-n ns]
  local out rc
  out="$($KCTL get "$@" -o name 2>&1)"; rc=$?
  [[ $rc -eq 0 ]] && return 0
  if grep -qi 'forbidden' <<<"$out"; then
    die_unknown "could not read $1/$2 — $(printf '%s' "$out" | head -1)"
    return 2
  fi
  if grep -qiE '\(NotFound\)|not found' <<<"$out"; then
    return 1
  fi
  die_unknown "could not read $1/$2 — $(printf '%s' "$out" | head -1)"
  return 2
}

# Filter apps_tsv rows to Applications whose namespace is <home> or matches one of
# the sourceNamespaces <patterns> (newline-separated). Argo CD accepts a glob
# (`team-*`, `?`) or a regex wrapped in slashes (`/^team-(a|b)$/`).
#
# Patterns are matched in awk, never expanded by the shell: an unquoted
# `for w in $patterns` glob-expanded `team-*` against the CURRENT DIRECTORY, and
# used the raw glob as an anchored regex (`^team-*/`), so Applications in team-a and
# team-b were silently left out of the count.
apps_in_namespaces() {  # apps_in_namespaces <home> <patterns>   (reads apps_tsv on stdin)
  awk -F'\t' -v home="$1" -v pats="$2" '
    function glob2re(g,   r) {
      if (g ~ /^\/.+\/$/) return substr(g, 2, length(g) - 2)
      r = g
      gsub(/\./, "[.]", r); gsub(/\*/, ".*", r); gsub(/\?/, ".", r)
      return "^" r "$"
    }
    BEGIN { n = split(pats, P, "\n"); for (i = 1; i <= n; i++) R[i] = glob2re(P[i]) }
    NF >= 2 {
      split($2, a, "/"); ns = a[1]; hit = (ns == home)
      for (i = 1; i <= n && !hit; i++) if (P[i] != "" && ns ~ R[i]) hit = 1
      if (hit) print
    }'
}

# Report "no such object" distinctly from "exists, affects nothing".
absent_note() {
  echo "  No $1 named '$2'${3:+ in namespace $3} — nothing resolved."
  echo "  This is NOT a statement that the change is safe; the object was not found."
}

# project \t namespace/name \t owner-from-ownerReferences \t owner-from-label
#
# Two owner columns on purpose. The ApplicationSet link is taken primarily from
# ownerReferences, NOT from the argocd.argoproj.io/application-set-name label:
# an ApplicationSet template that declares its own metadata.labels REPLACES the
# controller's default labels, so that label is absent on many real generated
# Applications. Keying off it alone made this script report "Applications
# generated by it: 0" for an ApplicationSet that demonstrably owned two.
# Under-reporting fan-out is the dangerous direction here — it tells the caller
# nothing else is affected when things are. The label is kept as a fallback for
# Applications whose ownerReference has been stripped.
apps_tsv() {
  try_get "list of Applications cluster-wide" get "$APPS" -A -o jsonpath='{range .items[*]}{.spec.project}{"\t"}{.metadata.namespace}/{.metadata.name}{"\t"}{.metadata.ownerReferences[?(@.kind=="ApplicationSet")].name}{"\t"}{.metadata.labels.argocd\.argoproj\.io/application-set-name}{"\n"}{end}'
}

echo "BLAST RADIUS: $KIND/${NS:+$NS/}$NAME"
echo

case "$KIND" in

  ArgoCD)
    [[ -z "$NS" ]] && { echo "  (namespace required for ArgoCD)" >&2; exit 2; }
    exists argocd "$NAME" -n "$NS"; rc=$?
    [[ $rc -eq 1 ]] && { absent_note "ArgoCD CR" "$NAME" "$NS"; exit 0; }
    [[ $rc -eq 2 ]] && exit 4
    # An ArgoCD CR governs Applications in its own namespace plus any sourceNamespaces
    # (globs or /regex/). Both reads go through try_get: a failed sourceNamespaces read
    # used to fall back to "own namespace only" and report a smaller impact as fact.
    srcns=$(try_get "sourceNamespaces of ArgoCD $NAME" get argocd "$NAME" -n "$NS" \
              -o jsonpath='{range .spec.sourceNamespaces[*]}{@}{"\n"}{end}')
    governed=$(apps_tsv | apps_in_namespaces "$NS" "$srcns")
    n_app=$(printf '%s\n' "$governed" | grep -c . || true)
    sets=$(try_get "ApplicationSets in $NS" get "$APPSETS" -n "$NS" --no-headers)
    n_set=$(printf '%s\n' "$sets" | grep -c . || true)
    if unknown_seen; then
      echo "  Applications governed : UNKNOWN (a lookup failed above)"
      echo "  ApplicationSets       : UNKNOWN"
      n_app="an UNKNOWN number of"
    else
      printf '%s\n' "$governed" | awk -F'\t' 'NF>=2 {split($2,a,"/"); c[a[1]]++}
        END {for (n in c) printf "  Applications in %s: %d\n", n, c[n]}' | sort
      echo "  Applications governed : $n_app"
      echo "  ApplicationSets       : $n_set"
    fi
    echo
    echo "  Editing this CR makes the operator RESTART the component(s) you changed."
    echo "  Those $n_app Application(s) stop reconciling until the component is back."
    # No ownerReference is normal and prints nothing (jsonpath renders it as "/"). A
    # FAILED read is different: it used to be discarded with 2>/dev/null, so the
    # "edits will be reconciled away" warning silently vanished — the one line that
    # says the change will not stick.
    if owner=$(try_get "owner of ArgoCD $NAME" get argocds.argoproj.io "$NAME" -n "$NS" \
                 -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'); then
      [[ -n "$owner" && "$owner" != "/" ]] && \
        echo "  Owned by $owner — manual edits here may be reconciled away; change the owner instead."
    else
      echo "  Owner: UNKNOWN (the lookup failed above) — if something owns this CR, manual edits"
      echo "  here may be reconciled away. Check before changing it."
    fi
    ;;

  AppProject)
    [[ -z "$NS" ]] && { echo "  (namespace required for AppProject)" >&2; exit 2; }
    exists appprojects.argoproj.io "$NAME" -n "$NS"; rc=$?
    [[ $rc -eq 1 ]] && { absent_note "AppProject" "$NAME" "$NS"; exit 0; }
    [[ $rc -eq 2 ]] && exit 4
    tsv="$(apps_tsv)"
    # Scope to this AppProject's own instance. A project name is only unique within
    # an Argo CD instance: two instances can both define `default`, and matching on
    # name alone silently merges their Applications into one impact figure.
    #
    # Members are Applications naming this project that live in the project's own
    # namespace OR in a namespace the project admits through spec.sourceNamespaces
    # (apps-in-any-namespace). Counting only the project's namespace reported 0 for a
    # project whose 20 Applications all live in a tenant namespace.
    psrc=$(try_get "sourceNamespaces of AppProject $NAME" get appprojects.argoproj.io "$NAME" -n "$NS" \
             -o jsonpath='{range .spec.sourceNamespaces[*]}{@}{"\n"}{end}')
    in_scope=$(printf '%s\n' "$tsv" | awk -F'\t' -v p="$NAME" '$1==p' | apps_in_namespaces "$NS" "$psrc")
    members=$(printf '%s\n' "$in_scope" | awk -F'\t' 'NF>=2 {print "    "$2}')
    cnt=$(printf '%s\n' "$members" | grep -c . || true)
    elsewhere=$(printf '%s\n' "$tsv" | awk -F'\t' -v p="$NAME" '$1==p {print "    "$2}' \
                  | grep -vxF -f <(printf '%s\n' "$members") || true)
    ecnt=$(printf '%s\n' "$elsewhere" | grep -c . || true)
    if unknown_seen; then
      echo "  Applications in this project: UNKNOWN (the lookup failed above)"
    else
      echo "  Applications in this project: $cnt"
      [[ "$cnt" -gt 0 ]] && printf '%s\n' "$members"
    fi
    if [[ "$ecnt" -gt 0 ]]; then
      echo
      echo "  NOTE: $ecnt other Application(s) name a project '$NAME' in a different"
      echo "  namespace. Project names are unique per instance, so these are probably a"
      echo "  DIFFERENT AppProject and are not counted above — confirm before assuming"
      echo "  they are unaffected:"
      printf '%s\n' "$elsewhere"
    fi
    echo
    echo "  Tightening sourceRepos, destinations or the resource whitelists can push these"
    echo "  Applications to InvalidSpecError. They stop syncing with nobody editing them."
    ;;

  ApplicationSet)
    [[ -z "$NS" ]] && { echo "  (namespace required for ApplicationSet)" >&2; exit 2; }
    exists "$APPSETS" "$NAME" -n "$NS"; rc=$?
    [[ $rc -eq 1 ]] && { absent_note "ApplicationSet" "$NAME" "$NS"; exit 0; }
    [[ $rc -eq 2 ]] && exit 4
    # Scoped to the ApplicationSet's namespace: an ownerReference can only point at
    # an owner in the same namespace, and generated Applications are created there.
    # Matching on name alone merged in Applications of a same-named ApplicationSet
    # on another instance.
    gen=$(apps_tsv | awk -F'\t' -v s="$NAME" -v ns="$NS/" \
            'index($2, ns) == 1 && ($3==s || $4==s) {print "    "$2}')
    cnt=$(printf '%s\n' "$gen" | grep -c . || true)
    unknown_seen && { echo "  Applications generated by it: UNKNOWN (the lookup failed above)"; cnt="?"; } \
                 || echo "  Applications generated by it: $cnt"
    [[ "$cnt" -gt 0 ]] && printf '%s\n' "$gen"
    echo
    echo "  A template edit rewrites all $cnt at once. A generator edit can prune some away,"
    echo "  which deletes their workloads unless preserveResourcesOnDeletion is set."
    ;;

  Application)
    [[ -z "$NS" ]] && { echo "  (namespace required for Application)" >&2; exit 2; }
    exists "$APPS" "$NAME" -n "$NS"; rc=$?
    [[ $rc -eq 1 ]] && { absent_note "Application" "$NAME" "$NS"; exit 0; }
    [[ $rc -eq 2 ]] && exit 4
    res=$(try_get "managed resources of $NAME" get "$APPS" "$NAME" -n "$NS" -o jsonpath='{range .status.resources[*]}    {.kind}/{.namespace}/{.name}{"\n"}{end}')
    cnt=$(printf '%s\n' "$res" | grep -c . || true)
    fin=$(try_get "finalizers of $NAME" get "$APPS" "$NAME" -n "$NS" -o jsonpath='{.metadata.finalizers[*]}')
    prune=$(try_get "sync policy of $NAME" get "$APPS" "$NAME" -n "$NS" -o jsonpath='{.spec.syncPolicy.automated.prune}')
    if unknown_seen; then
      # Never print a count or a delete verdict built on a failed read.
      echo "  Managed resources: UNKNOWN (a lookup failed above)"
      echo "  Delete impact    : UNKNOWN — do not tell the user deleting it is safe."
    else
      sync_unknown=""
      if [[ "$cnt" -eq 0 ]]; then
        # status.resources is empty both when an Application manages nothing and when
        # it has NEVER SYNCED — most often because comparison failed. Those are very
        # different impacts and the raw count cannot tell them apart.
        #
        # Sync status is read only here, where it is used: an Application with resources
        # does not need it, so a failure to read it cannot hide that count or the delete
        # verdict. Through try_get: a failed read used to print "sync status: <none>" and
        # then "probably never deployed" — a conclusion drawn from no data.
        echo "  Managed resources: 0"
        if sync=$(try_get "sync status of $NAME" get "$APPS" "$NAME" -n "$NS" -o jsonpath='{.status.sync.status}'); then
          echo "  sync status: ${sync:-<none>}"
          if [[ "$sync" != "Synced" ]]; then
            echo "  This Application has no resources recorded AND is not Synced, so the zero"
            echo "  above probably means it never deployed — not that deleting it is harmless."
          fi
        else
          echo "  sync status: UNKNOWN (the lookup failed above)"
          sync_unknown=1
        fi
      else
        echo "  Managed resources: $cnt"
        printf '%s\n' "$res"
      fi
      echo
      # With zero resources the sync status is what tells "manages nothing" from "never
      # deployed". If it could not be read, a delete verdict over "0 resource(s)" would
      # state a harmless-looking impact that rests on the missing fact — so say UNKNOWN,
      # as the failure path above does.
      if [[ -z ${sync_unknown:-} ]]; then
        # What a DELETE does is decided by the resources finalizer, NOT by
        # automated.prune. An earlier version keyed this off prune and told callers a
        # delete "orphans" the resources for the common finalizer-set, prune-unset case
        # (app-of-apps children) — where the delete actually removes every workload.
        if grep -q 'resources-finalizer.argocd.argoproj.io' <<<"$fin"; then
          echo "  Finalizer resources-finalizer.argocd.argoproj.io is set — DELETING this"
          echo "  Application (kubectl or argocd) deletes all $cnt managed resource(s) above."
        else
          echo "  No resources finalizer: \`kubectl delete\` orphans the $cnt resource(s) — they keep"
          echo "  running, unmanaged. But \`argocd app delete\` cascades by default (it adds the"
          echo "  finalizer) and deletes them all unless run with --cascade=false."
        fi
        if [[ "$prune" == "true" ]]; then
          echo "  automated prune: true — separately, resources removed from Git are deleted"
          echo "  on the next sync."
        fi
      else
        echo "  Delete impact    : UNKNOWN — do not tell the user deleting it is safe."
      fi
    fi
    ;;

  RolloutManager)
    if [[ -n "$NS" ]]; then
      exists rolloutmanagers.argoproj.io "$NAME" -n "$NS"; rc=$?
      [[ $rc -eq 1 ]] && { absent_note "RolloutManager" "$NAME" "$NS"; exit 0; }
      [[ $rc -eq 2 ]] && exit 4
    fi
    cnt=$(try_get "cluster-wide Rollout list" get rollouts.argoproj.io -A --no-headers | grep -c . || true)
    unknown_seen && cnt="UNKNOWN (the lookup failed above)"
    # With a namespace the object was just confirmed to exist, so a failed read is a
    # real failure: flag UNKNOWN rather than print the default, which used to present
    # "watches ALL namespaces" as fact. Without a namespace nothing confirmed the object
    # exists, so it is not read at all — and no default is claimed in its place.
    if [[ -n "$NS" ]]; then
      if scoped=$(try_get "namespaceScoped of RolloutManager $NAME" get rolloutmanagers.argoproj.io "$NAME" -n "$NS" \
                    -o jsonpath='{.spec.namespaceScoped}'); then
        scoped_line="${scoped:-false (default) — controller watches ALL namespaces}"
      else
        scoped_line="UNKNOWN (the lookup failed above)"
      fi
    else
      scoped_line="not checked (no namespace given)"
    fi
    echo "  Rollouts on the cluster: $cnt"
    echo "  namespaceScoped: $scoped_line"
    echo
    echo "  Changing this restarts the rollouts controller; in-flight Rollouts pause until"
    echo "  it is back. Flipping namespaceScoped silently STOPS watching Rollouts outside"
    echo "  its namespace — they sit untouched with no error anywhere."
    ;;

  ConfigMap)
    echo "  Instance-wide: argocd-cm, argocd-rbac-cm and argocd-cmd-params-cm apply to every"
    echo "  Application on the instance."
    if [[ -n "$NS" ]]; then
      n_ns=$(apps_tsv | awk -F'\t' -v ns="$NS/" 'index($2, ns) == 1' | grep -c . || true)
      unknown_seen && n_ns="UNKNOWN (the lookup failed above)"
      echo "  Applications in $NS: $n_ns"
    fi
    echo
    echo "  These are operator-managed on OpenShift GitOps — direct edits are reverted."
    echo "  An argocd-rbac-cm change can lock users out, including whoever makes it."
    ;;

  *)
    echo "  No fan-out rule for kind '$KIND'. State the impact from first principles and say"
    echo "  it was not computed. Known kinds: ArgoCD, AppProject, ApplicationSet, Application,"
    echo "  RolloutManager, ConfigMap."
    ;;
esac

echo
if unknown_seen; then
  echo "  (read-only; nothing was modified — but one or more lookups FAILED above."
  echo "   The numbers here are incomplete. Do not report this as a computed impact.)"
  exit 4
fi
echo "  (read-only; nothing was modified)"
