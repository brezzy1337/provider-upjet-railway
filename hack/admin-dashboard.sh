#!/usr/bin/env bash
# ==============================================================================
# Write the admin dashboard of the control plane: one static HTML page.
#
#   hack/admin-dashboard.sh [--kubeconfig FILE] [--output FILE] [--namespace NS]...
#
# Admin only. In the plane the supervisor runs it as the read-only identity
# control-plane:dashboard-readers (get and list on the two product APIs, get
# on ProviderConfigs, and get on each KubernetesCluster's kubeconfig Secret by
# name); from a laptop it takes any kubeconfig that can read those objects.
# It reads the two product APIs of the plane (KubernetesCluster and Workload, group
# platform.railway.crossplane.io) and writes one self-contained page: no
# service, no login, nothing deployed, no JavaScript, no external asset. The
# page is grouped by plane namespace (one per user): the clusters, under each
# cluster a card per Workload, and per Workload the pods of its target
# namespace. `--help` (usage below) is the runtime reference for the flags, the
# environment and the limits.
#
# Where the pods come from, in short: Workload spec.clusterRef.name names a
# ProviderConfig (kubernetes.m.crossplane.io) in the Workload's namespace; its
# secretRef names the Secret key that holds the target cluster's kubeconfig;
# the pods are listed with it in the Workload's target namespace. Each
# (cluster, target namespace) is read once per run. Full statement:
# docs/platform/admin-dashboard.md, "How the pods are found".
#
# Security, in short. Users of the plane write Workloads, ProviderConfigs and
# Secrets in their namespace and control their target cluster, so a kubeconfig
# and everything a target cluster answers are untrusted input here:
#   - a kubeconfig lives only in a mode-600 file of a private `mktemp -d`
#     directory, one cluster at a time, removed after the cluster and on exit;
#     it is never echoed, never a process argument, never on the page;
#   - a kubeconfig is used only when `kubectl config view` shows nothing
#     outside a short allow-list and a current context that names one of its
#     clusters and one of its users (KUBECONFIG_VET below), and only when its
#     Secret is in the Workload's own namespace; the request then goes to the
#     https:// server that was vetted, passed to kubectl explicitly;
#   - a pod list is one raw read of one API path (no discovery, nothing
#     cached), capped in size, reduced to the typed fields the page shows, and
#     capped in number; kubectl's stderr is never forwarded, a failure is one
#     of a fixed set of reasons;
#   - every value on the page is stripped of control and format characters and
#     HTML-escaped; target clusters are only read (one GET of the pod list).
# Full statement and residual risks: docs/platform/admin-dashboard.md,
# "Security notes".
#
# A cluster that cannot be read does not end the run: its cards say "pods
# unavailable: <reason>". The exit status is 0 then; it is non-zero when the
# plane itself cannot be read, and 2 for a usage error.
#
# Requirements: bash, kubectl, jq and the coreutils the rest of hack/ uses.
# jq 1.6 or later is believed to work; tested with 1.8.2.
#
# Tests without a plane: hack/fixtures/admin-dashboard (README.md there). The
# rendering from canned JSON (ADMIN_DASHBOARD_FIXTURE_DIR) and selftest.sh,
# which runs the failure and refusal paths against a stub kubectl.
# ==============================================================================
set -euo pipefail
umask 077

REPO="$(cd "$(dirname "$0")/.." && pwd)"
KUBECTL="${KUBECTL:-kubectl}"
TIMEOUT="${ADMIN_DASHBOARD_REQUEST_TIMEOUT:-10s}"
FIXTURES="${ADMIN_DASHBOARD_FIXTURE_DIR:-}"
DEFAULT_OUTPUT="${REPO}/.work/admin-dashboard/index.html"

# What one target cluster can make this script hold or show. The values are
# repeated in usage() and in docs/platform/admin-dashboard.md.
POD_LIST_MAX_BYTES=$((20 * 1024 * 1024))   # one pod list, as kubectl prints it
KUBECTL_ERR_MAX_BYTES=65536                # what kubectl says on stderr for it
PODS_MAX_PER_NAMESPACE=500                 # pods kept (and shown) per target namespace
CONTAINERS_MAX_PER_POD=64                  # container statuses kept per pod
POD_STRING_MAX=253                         # characters kept of any pod string

usage() {
  cat <<'EOF'
usage: hack/admin-dashboard.sh [--kubeconfig FILE] [--output FILE] [--namespace NS]...

Reads the control plane and writes the admin dashboard as one static HTML
page (clusters, workloads and their pods, grouped by plane namespace). In the
plane it runs as the read-only control-plane:dashboard-readers identity; from
a laptop any kubeconfig that can read those objects will do.

  --kubeconfig FILE  a kubeconfig of the plane that can list KubernetesClusters
                     and Workloads, get ProviderConfigs and get the kubeconfig
                     Secrets they name (default: $KUBECONFIG, then kubectl's
                     default)
  --output FILE      the page (default: .work/admin-dashboard/index.html under
                     the repository root; .work is git-ignored), created with
                     mode 600
  --namespace NS     only this plane namespace; repeatable (default: all that
                     hold a KubernetesCluster or a Workload)
  --help             this text

Environment:
  KUBECTL                          the kubectl binary (default: kubectl)
  ADMIN_DASHBOARD_REQUEST_TIMEOUT  --request-timeout of every read (default 10s)
  ADMIN_DASHBOARD_FIXTURE_DIR      rendering test: read canned JSON from this
                                   directory instead of a plane. The page and
                                   the summary line then say "FIXTURE DATA, NOT
                                   THE PLANE".

Pods are read from each target cluster with the kubeconfig Secret that the
Workload's ProviderConfig names. Those are cluster-admin credentials written
by the users of the plane, so:
  - the Secret must be in the Workload's own namespace;
  - the kubeconfig may hold only: per user, token, client-certificate-data and
    client-key-data; per cluster, server (https://), certificate-authority-data
    and tls-server-name; per context, cluster, user and namespace. Anything
    else is refused and never used;
  - its current-context must name one of its contexts, and that context one
    of its clusters and one of its users; the pods are read from that
    cluster's server and from nowhere else;
  - a pod list larger than 20 MiB is not read ("response too large"), and at
    most 500 pods per target namespace are shown.
A cluster or namespace that cannot be read shows "pods unavailable: <reason>"
on its cards and does not end the run; a cluster that is still being
provisioned shows "cluster not ready yet". Each (cluster, target namespace) is
read once; Workloads that share a target namespace show the same pods. The
summary line ends with the number of clusters and of pod lists (one target
namespace of a cluster that did answer) that could not be read.

Exit status: 0 when the page was written, 1 when the plane could not be read,
2 for a usage error. Needs kubectl and jq (1.6 or later is believed to work;
tested with 1.8.2). More: docs/platform/admin-dashboard.md.
EOF
}

die() { printf 'admin-dashboard: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'admin-dashboard: %s\n' "$*" >&2; usage >&2; exit 2; }

PLANE_KUBECONFIG="" OUTPUT="${DEFAULT_OUTPUT}"
NAMESPACES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig)   [ $# -ge 2 ] || usage_error "--kubeconfig needs a file";  PLANE_KUBECONFIG="$2"; shift 2 ;;
    --kubeconfig=*) PLANE_KUBECONFIG="${1#*=}"; shift ;;
    --output)       [ $# -ge 2 ] || usage_error "--output needs a file";      OUTPUT="$2"; shift 2 ;;
    --output=*)     OUTPUT="${1#*=}"; shift ;;
    --namespace|-n) [ $# -ge 2 ] || usage_error "--namespace needs a name";   NAMESPACES+=("$2"); shift 2 ;;
    --namespace=*)  NAMESPACES+=("${1#*=}"); shift ;;
    --help|-h)      usage; exit 0 ;;
    *)              usage_error "unknown argument: $1" ;;
  esac
done
[ -n "${OUTPUT}" ] || usage_error "--output needs a file"
# A namespace is a DNS-1123 label; anything else can only be a typing mistake.
DNS_LABEL='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
for n in ${NAMESPACES[@]+"${NAMESPACES[@]}"}; do
  [[ "$n" =~ ${DNS_LABEL} ]] || usage_error "--namespace ${n} is not a namespace name"
done
if [ -n "${PLANE_KUBECONFIG}" ] && [ -z "${FIXTURES}" ] && [ ! -r "${PLANE_KUBECONFIG}" ]; then
  die "cannot read the kubeconfig ${PLANE_KUBECONFIG}; pass a kubeconfig of the plane that can read its KubernetesClusters, Workloads, ProviderConfigs and their kubeconfig Secrets with --kubeconfig"
fi

command -v jq >/dev/null 2>&1 || die "jq is not installed; install jq (1.6 or later) and run again"
if [ -z "${FIXTURES}" ]; then
  command -v "${KUBECTL}" >/dev/null 2>&1 || die "kubectl (${KUBECTL}) is not installed or not executable; install kubectl or set KUBECTL"
else
  for f in kubernetesclusters.json workloads.json pods.json; do
    [ -r "${FIXTURES}/${f}" ] || die "ADMIN_DASHBOARD_FIXTURE_DIR is set but ${FIXTURES}/${f} cannot be read"
  done
  # A page made from canned data must never pass for the plane: said here, in
  # the summary line and in a banner on the page.
  printf 'admin-dashboard: WARNING: ADMIN_DASHBOARD_FIXTURE_DIR is set; the page shows FIXTURE DATA, NOT THE PLANE (%s)\n' "${FIXTURES}" >&2
fi

# The plane is read with this command line; --kubeconfig only when one was given,
# so $KUBECONFIG and kubectl's default keep working.
PLANE=("${KUBECTL}" "--request-timeout=${TIMEOUT}")
[ -z "${PLANE_KUBECONFIG}" ] || PLANE+=(--kubeconfig "${PLANE_KUBECONFIG}")

# The private working directory. It holds the one kubeconfig in use and the
# JSON read so far, so it goes to memory-backed storage when there is some.
# WORK and OUT_TMP are set before the trap so that cleanup can always run.
# REASON and REASON_CLASS are how open_cluster and list_pods say why they
# returned 1. TARGET_SERVER is the vetted server of the open cluster.
WORK="" OUT_TMP="" KCFILE="" REASON="" REASON_CLASS="" TARGET_SERVER=""
cleanup() {
  [ -z "${WORK}" ]    || rm -rf "${WORK}"
  [ -z "${OUT_TMP}" ] || rm -f "${OUT_TMP}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
for base in "${XDG_RUNTIME_DIR:-}" /dev/shm "${TMPDIR:-/tmp}"; do
  [ -n "${base}" ] && [ -d "${base}" ] && [ -w "${base}" ] || continue
  WORK="$(mktemp -d "${base}/admin-dashboard.XXXXXXXX" 2>/dev/null)" && break
  WORK=""
done
[ -n "${WORK}" ] || die "could not create a private temporary directory (tried \$XDG_RUNTIME_DIR, /dev/shm and \${TMPDIR:-/tmp})"
chmod 700 "${WORK}"
KCFILE="${WORK}/target.kubeconfig"

# ------------------------------------------------------------------------------
# jq programs shared by the collection and the rendering
# ------------------------------------------------------------------------------

# JQ_COMMON is prepended to the plan (collect_pods) and to the page (RENDER), so
# both derive a Workload's cluster and target namespace the same way: the
# namespace a card names is always the one that was read. Needs $nss.
#   target_namespace  status.targetNamespace, then spec.targetNamespace, then
#                     metadata.name. Defined here and nowhere else.
#   dnslabel          a value that is not a DNS-1123 label becomes "!", which
#                     is never passed to kubectl (spec is schema-checked, the
#                     status is whatever was last written to it).
#   cluster_key       "<namespace>/<clusterRef>": one target cluster.
#   list_key          "<namespace>/<clusterRef>/<target namespace>": one pod
#                     list; Workloads with the same key share one read.
read -r -d '' JQ_COMMON <<'JQ' || true
def dnslabel: if type == "string" and length <= 63 and test("\\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\\z") then . else "!" end;
def target_namespace: .status.targetNamespace // .spec.targetNamespace // .metadata.name;
def cluster_key: "\(.metadata.namespace | dnslabel)/\(.spec.clusterRef.name | dnslabel)";
def list_key: "\(cluster_key)/\(target_namespace | dnslabel)";
def in_scope: (.metadata.namespace // "") as $n | ($nss | length == 0) or any($nss[]; . == $n);
def condition($t): (.status.conditions | map(select(.type == $t)) | .[0]) // {};
def cstatus($t): condition($t).status as $s | if $s == "True" or $s == "False" then $s else "Unknown" end;
JQ

# PLANE_ITEMS: the list of one kind as the rest of this script may assume it.
# The API server's schemas already give this shape; it is enforced anyway so
# that no later jq program can fail on a value of the wrong type.
read -r -d '' PLANE_ITEMS <<'JQ' || true
def obj: if type == "object" then . else {} end;
{items: [.items[] | select(type == "object")
  | .metadata |= obj | .spec |= obj | .status |= obj
  | .spec.clusterRef |= obj
  | .status.conditions |= (if type == "array" then map(select(type == "object")) else [] end)]}
JQ

# KUBECONFIG_VET: the allow-list, applied to what `kubectl config view -o json`
# prints for a kubeconfig (its structure, credentials redacted). kubectl obeys
# a kubeconfig: some fields make it run a program, read a local file, send
# requests through another host or skip verifying the server. A deny-list would
# have to know every such field of every kubectl version, so only the fields
# needed to reach a cluster with inline credentials are accepted and anything
# else is refused.
#
# The allow-list covers every entry; which entry kubectl uses is settled here
# too, because a kubeconfig that selects none leaves the address to kubectl's
# defaults. So current-context must name exactly one context, that context
# exactly one cluster and exactly one user (a context without a user is refused
# as well: one shape, and no question of what kubectl sends in its place). An
# address is https:// followed by printable ASCII without a blank, so that it
# is also safe as one argument.
#
# Prints the word ok and, on a second line, the server of the current
# context's cluster (open_cluster passes it to kubectl explicitly); or the one
# word of the category that failed (toplevel, cluster, server, user, context,
# current); or nothing for a value that is no kubeconfig. A DigitalOcean
# kubeconfig (token; server and CA data) and the plane's own (inline client
# certificate and key; server and CA data) pass: each has one cluster, one
# user, one context and current-context set.
read -r -d '' KUBECONFIG_VET <<'JQ' || true
def within($allowed): type == "object" and ((keys - $allowed) | length == 0);
def list($k): (.[$k] // []) | if type == "array" then . else [null] end;
def name: type == "string" and . != "";
def named($k; $n): [list($k)[] | select(.name == $n)];
if type != "object" or (.clusters | type != "array" or length == 0) then empty
elif (within(["apiVersion", "kind", "preferences", "clusters", "users", "contexts", "current-context"]) | not)
  or ((.preferences // {}) != {}) then "toplevel"
elif any(list("clusters")[]; (within(["name", "cluster"]) | not)
       or (.cluster | within(["server", "certificate-authority-data", "tls-server-name"]) | not)) then "cluster"
elif any(.clusters[]; .cluster.server | (type == "string" and test("\\Ahttps://[!-~]+\\z")) | not) then "server"
elif any(list("users")[]; (within(["name", "user"]) | not)
       or ((.user // {}) | within(["token", "client-certificate-data", "client-key-data"]) | not)) then "user"
elif any(list("contexts")[]; (within(["name", "context"]) | not)
       or ((.context // {}) | within(["cluster", "user", "namespace"]) | not)) then "context"
else
  ."current-context" as $cc
  | (if ($cc | name) then named("contexts"; $cc) else [] end) as $ctx
  | (if ($ctx | length) == 1 then ($ctx[0].context // {}) else {} end) as $c
  | (if ($c.cluster | name) then named("clusters"; $c.cluster) else [] end) as $cl
  | (if ($c.user | name) then named("users"; $c.user) else [] end) as $u
  | if ($cl | length) == 1 and ($u | length) == 1 then "ok", $cl[0].cluster.server else "current" end
end
JQ

# POD_RECORD: what is kept of a pod list, and the only thing of it that is
# written to the working directory besides the capped list itself. A target
# cluster can answer anything, so: only items that are objects, at most $cap of
# them (the rest is counted in "more"), each reduced to the fields the page
# shows, every field forced to its type (anything else becomes "", 0 or false)
# and every string cut to $max characters. RENDER relies on exactly this shape.
read -r -d '' POD_RECORD <<'JQ' || true
def o: if type == "object" then . else {} end;
def a: if type == "array" then . else [] end;
def s: if type == "string" then .[0:$max] else "" end;
def n: if type == "number" and . >= 0 and . <= 1000000000 then floor else 0 end;
(.items | a | map(select(type == "object"))) as $all
| {key: $key, scope: "list", more: ([($all | length) - $cap, 0] | max),
   pods: [$all[0:$cap][] | (.metadata | o) as $m | (.spec | o) as $sp | (.status | o) as $st
     | {name: ($m.name | s), created: ($m.creationTimestamp | s), deleting: (($m.deletionTimestamp | s) != ""),
        node: ($sp.nodeName | s), phase: ($st.phase | s), reason: ($st.reason | s),
        containers: ($sp.containers | a | length),
        init: [($st.initContainerStatuses | a)[0:$cmax][] | o | (.state | o) as $x
          | {waiting: ($x.waiting | o | .reason | s), terminated: ($x.terminated | o | .reason | s),
             failed: ($x.terminated | o | .exitCode | (type == "number" and . != 0))}],
        statuses: [($st.containerStatuses | a)[0:$cmax][] | o | (.state | o) as $x
          | {ready: (.ready == true), restarts: (.restartCount | n),
             waiting: ($x.waiting | o | .reason | s), terminated: ($x.terminated | o | .reason | s),
             running: ($x.running | type == "object")}]}]}
JQ

# ------------------------------------------------------------------------------
# Data collection
# ------------------------------------------------------------------------------

# collect_plane: the KubernetesClusters and Workloads of every namespace, as
# kubectl lists them, into WORK. The --namespace filter is applied when
# rendering, so one read serves any number of namespaces. A failure here ends
# the run: without the plane there is no page.
collect_plane() {
  local kind raw="${WORK}/plane.raw.json"
  for kind in kubernetesclusters workloads; do
    if [ -n "${FIXTURES}" ]; then
      cp "${FIXTURES}/${kind}.json" "${raw}"
    else
      "${PLANE[@]}" get "${kind}.platform.railway.crossplane.io" --all-namespaces -o json >"${raw}" 2>"${WORK}/kubectl.err" </dev/null \
        || die "the plane could not be read (kubectl get ${kind}.platform.railway.crossplane.io failed); check --kubeconfig and that the plane is reachable"
    fi
    jq -e '.items | type == "array"' "${raw}" >/dev/null 2>&1 \
      || die "the list of ${kind} read from the plane is not a JSON list"
    jq -c "${PLANE_ITEMS}" "${raw}" >"${WORK}/${kind}.json" \
      || die "the list of ${kind} read from the plane could not be processed (jq)"
    rm -f "${raw}"
  done
}

# close_cluster: the kubeconfig is gone as soon as its cluster was read, and
# with it the address that was vetted for it. (kubectl caches nothing about a
# target cluster: the one read of it is a raw path, which needs no discovery.)
close_cluster() {
  rm -f "${KCFILE}" "${WORK}/kubeconfig-view.json" "${WORK}/providerconfig.json"
  TARGET_SERVER=""
}

# refuse TEXT [CLASS]: the one way open_cluster gives up. The kubeconfig file
# is removed first, so a refused kubeconfig cannot be used by a later step.
# CLASS absent means "the object is not there (yet)", which is no fault for a
# cluster that is still being provisioned.
refuse() { close_cluster; REASON="$1"; REASON_CLASS="${2:-refused}"; }

# open_cluster NS CLUSTERREF: put the kubeconfig of that target cluster into
# KCFILE. Returns 1 with REASON set (a fixed text plus object names that were
# checked to be names; never anything kubectl printed, never a value of the
# kubeconfig) when there is no usable kubeconfig.
open_cluster() {
  local ns="$1" cref="$2" pc="${WORK}/providerconfig.json" err="${WORK}/kubectl.err" pcv=() vet=() sns sname skey
  REASON="" REASON_CLASS="" TARGET_SERVER=""
  [ -z "${FIXTURES}" ] || return 0
  # "Absent" is the API server's own NotFound and nothing else: any other
  # failure of a plane read is a failed read.
  if ! "${PLANE[@]}" get providerconfigs.kubernetes.m.crossplane.io "--namespace=${ns}" "${cref}" -o json >"${pc}" 2>"${err}" </dev/null; then
    if grep -qF '(NotFound)' "${err}"; then refuse "ProviderConfig ${cref} (kubernetes.m.crossplane.io) not found in namespace ${ns}" absent
    else refuse "ProviderConfig ${cref} could not be read from the plane"; fi
    return 1
  fi
  # One line "ok" and then the Secret's namespace, name and key, each checked to
  # be a name (two become kubectl arguments); or one word that says what is wrong.
  mapfile -t pcv < <(jq -r '
    def o: if type == "object" then . else {} end;
    def s: if type == "string" then . else "" end;
    (.spec | o | .credentials | o) as $c | ($c.secretRef | o) as $r
    | if ($c.source | s) != "Secret" then "nosecret"
      elif ($r.namespace | s | test("\\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\\z"))
        and ($r.name | s | test("\\A[a-z0-9]([-a-z0-9.]*[a-z0-9])?\\z"))
        and ($r.key | s | test("\\A[-._a-zA-Z0-9]+\\z"))
      then "ok", $r.namespace, $r.name, $r.key
      else "invalid" end' "${pc}" 2>/dev/null || true)
  case "${pcv[0]:-}" in
    ok)       sns="${pcv[1]:-}" sname="${pcv[2]:-}" skey="${pcv[3]:-}" ;;
    nosecret) refuse "ProviderConfig ${cref} does not take its credentials from a Secret"; return 1 ;;
    *)        refuse "ProviderConfig ${cref} names no valid Secret namespace, name and key"; return 1 ;;
  esac
  # A ProviderConfig is written by the user of its namespace. It may only name
  # a Secret of that namespace: the admin's read must not reach a Secret the
  # user could not read. Checked before any Secret is requested.
  if [ "${sns}" != "${ns}" ]; then
    refuse "refused: the kubeconfig Secret is outside the Workload's namespace"; return 1
  fi
  # Secret -> pipe -> jq -> file. The key is a jq variable; the value never
  # leaves the pipe except into KCFILE (umask 077, so mode 600 from the start).
  rm -f "${KCFILE}"
  if ! "${PLANE[@]}" get secret "--namespace=${sns}" "${sname}" -o json 2>"${err}" </dev/null \
      | jq -j --arg k "${skey}" '(.data[$k] // "") | @base64d' >"${KCFILE}" 2>/dev/null; then
    if grep -qF '(NotFound)' "${err}"; then refuse "kubeconfig Secret ${sns}/${sname} not found" absent
    else refuse "kubeconfig Secret ${sns}/${sname} could not be read"; fi
    return 1
  fi
  chmod 600 "${KCFILE}"
  if [ ! -s "${KCFILE}" ]; then
    refuse "kubeconfig Secret ${sns}/${sname} has no key ${skey}" absent; return 1
  fi
  # The kubeconfig is untrusted and kubectl obeys it: vet its structure against
  # the allow-list before any request is made with it (KUBECONFIG_VET above).
  # `config view` only parses the file; it contacts nothing. The verdict comes
  # with the server of the cluster the current context names. list_pods passes
  # that address to kubectl itself, so the request goes there whatever kubectl
  # would resolve; it is checked once more here because it becomes an argument.
  if "${KUBECTL}" --kubeconfig "${KCFILE}" config view -o json >"${WORK}/kubeconfig-view.json" 2>/dev/null </dev/null; then
    mapfile -t vet < <(jq -r "${KUBECONFIG_VET}" "${WORK}/kubeconfig-view.json" 2>/dev/null || true)
  fi
  if [ "${vet[0]:-}" = ok ]; then
    case "${vet[1]:-}" in
      *[[:space:][:cntrl:]]*) vet=(server) ;;
      https://?*)             [ "${#vet[@]}" = 2 ] || vet=(server) ;;
      *)                      vet=(server) ;;
    esac
  fi
  case "${vet[0]:-}" in
    ok)       TARGET_SERVER="${vet[1]}"; return 0 ;;
    current)  refuse "refused: the kubeconfig has no current context that names one of its clusters and one of its users" ;;
    cluster)  refuse "refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)" ;;
    server)   refuse "refused: the server of the kubeconfig is not an https:// address" ;;
    user)     refuse "refused: the kubeconfig has a user field outside the allow-list (token, client-certificate-data, client-key-data)" ;;
    context)  refuse "refused: the kubeconfig has a context field outside the allow-list (cluster, user, namespace)" ;;
    toplevel) refuse "refused: the kubeconfig has a top-level field outside the allow-list (preferences or extensions content)" ;;
    *)        refuse "the value of Secret ${sns}/${sname} key ${skey} is not a kubeconfig" ;;
  esac
  return 1
}

# kubectl_failure FILE: one fixed sentence (REASON) for what kubectl wrote to
# FILE. The text itself is never shown: it can carry server addresses and
# request details, and a target cluster chooses part of it. REASON_CLASS says
# how far the failure reaches: cluster for the connection-class ones (the next
# namespace of that cluster would fail the same way, and a timeout is paid only
# once), workload for the rest (another namespace may well answer).
kubectl_failure() {
  REASON_CLASS=cluster
  if   grep -qiE 'unauthorized|must be logged in' "$1"; then REASON="the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)"
  elif grep -qi  'forbidden' "$1"; then REASON="the credentials may not list pods (Forbidden)"; REASON_CLASS=workload
  elif grep -qiE 'x509|certificate|tls:' "$1"; then REASON="the TLS certificate of the cluster API was not accepted"
  elif grep -qiE 'timeout|timed out|deadline exceeded' "$1"; then REASON="the cluster API did not answer within ${TIMEOUT}"
  # EOF as a whole word, in capitals: that is how Go reports a closed
  # connection. Without the case, any word that contains "eof" would match.
  elif grep -qiE 'no such host|connection refused|unable to connect|no route to host|network is unreachable' "$1" \
    || grep -qw 'EOF' "$1"; then REASON="the cluster API could not be reached"
  else REASON="kubectl get pods failed"; REASON_CLASS=workload; fi
}

# list_pods KEY TARGETNS OUT: the pod list of TARGETNS on the open cluster into
# OUT (KEY is the list key, which names the list in fixture mode). Read-only
# and one request: a raw GET of the namespace's pod list (a PodList, .items),
# so kubectl asks the cluster nothing else (no discovery) and writes no cache.
# TARGETNS is a DNS label (collect_pods passes nothing else), so the path is
# fixed text around it. The request goes to TARGET_SERVER, the address
# open_cluster vetted, not to whatever kubectl would resolve. It is bounded in
# time by TIMEOUT and in size by POD_LIST_MAX_BYTES: compression is off, so
# the bytes counted are the bytes received, and the output goes through
# `head -c`, so at most the cap plus one byte is ever written, and a list that
# reached the cap is deleted, never parsed. kubectl's stderr is capped the
# same way. Returns 1 with REASON and REASON_CLASS set.
list_pods() {
  local key="$1" tns="$2" out="$3" err="${WORK}/kubectl.err" rc=0
  REASON="" REASON_CLASS=""
  if [ -n "${FIXTURES}" ]; then
    jq -e --arg k "${key}" '.[$k] | select(type == "object" and (has("error") | not))' "${FIXTURES}/pods.json" >"${out}" 2>/dev/null && return 0
    REASON="$(jq -r --arg k "${key}" '(.[$k] | if type == "object" then .error else null end) // "no fixture for this cluster and namespace" | tostring' "${FIXTURES}/pods.json" 2>/dev/null)" \
      || REASON="no fixture for this cluster and namespace"
    REASON_CLASS=cluster
    return 1
  fi
  if [ -z "${TARGET_SERVER}" ]; then
    REASON="the cluster has no vetted address"; REASON_CLASS=cluster; return 1
  fi
  { "${KUBECTL}" --kubeconfig "${KCFILE}" "--server=${TARGET_SERVER}" "--request-timeout=${TIMEOUT}" --disable-compression \
      get --raw "/api/v1/namespaces/${tns}/pods" 2>&3 </dev/null \
      | head -c "$((POD_LIST_MAX_BYTES + 1))" >"${out}"; } 3>&1 | head -c "${KUBECTL_ERR_MAX_BYTES}" >"${err}" || rc=1
  # A whole-cluster failure on purpose: a cluster that answers one namespace
  # with more than the cap is not asked again in this run, so the cap is not
  # downloaded once per namespace from a cluster that misbehaves.
  if [ "$(wc -c <"${out}")" -gt "${POD_LIST_MAX_BYTES}" ]; then
    rm -f "${out}"; REASON="response too large"; REASON_CLASS=cluster; return 1
  fi
  if [ "${rc}" != 0 ]; then
    rm -f "${out}"; kubectl_failure "${err}"; return 1
  fi
  if ! jq -e '.items | type == "array"' "${out}" >/dev/null 2>&1; then
    rm -f "${out}"; REASON="the answer was not a pod list"; REASON_CLASS=workload; return 1
  fi
  return 0
}

# The records of WORK/pods.ndjson, one JSON object per line:
#   record_cluster KEY STATE TEXT  the whole cluster (cluster_key) was not read.
#                                  STATE error is counted in the totals as a
#                                  cluster that could not be read; STATE pending
#                                  is a cluster still being provisioned, no fault.
#   record_list_error KEY TEXT     this pod list (list_key) alone was not read.
#   record_pods KEY FILE           the pods of this list, reduced by POD_RECORD.
record_cluster()    { jq -cn --arg key "$1" --arg state "$2" --arg error "$3" '{key: $key, scope: "cluster", state: $state, error: $error}' >>"${WORK}/pods.ndjson"; }
record_list_error() { jq -cn --arg key "$1" --arg error "$2" '{key: $key, scope: "list", error: $error}' >>"${WORK}/pods.ndjson"; }
record_pods() {
  jq -c --arg key "$1" --argjson cap "${PODS_MAX_PER_NAMESPACE}" --argjson cmax "${CONTAINERS_MAX_PER_POD}" \
    --argjson max "${POD_STRING_MAX}" "${POD_RECORD}" "$2" >>"${WORK}/pods.ndjson" 2>/dev/null
}

# collect_pods: the pods of every (cluster, target namespace) that a Workload
# in scope names, each read once however many Workloads share it. The plan is
# walked cluster by cluster, so one kubeconfig exists at a time, and a cluster
# that failed as a whole is not asked again (one timeout per cluster, not one
# per namespace). Nothing here ends the run: every failure becomes a record.
collect_pods() {
  local ns cref tns pending ck cur="" down=0 list="${WORK}/podlist.json" plan="${WORK}/plan.txt"
  : >"${WORK}/pods.ndjson"
  # One line per pod list: namespace, clusterRef, target namespace, and 1 when
  # the clusterRef is a KubernetesCluster of that namespace that is not Ready.
  jq -r --argjson nss "${NSS_JSON}" --slurpfile clusters "${WORK}/kubernetesclusters.json" "${JQ_COMMON}"'
    ([$clusters[0].items[] | select(cstatus("Ready") != "True") | "\(.metadata.namespace)/\(.metadata.name)"]) as $pending
    | [.items[] | select(in_scope)
       | "\(.metadata.namespace)/\(.spec.clusterRef.name)" as $c
       | {ns: (.metadata.namespace | dnslabel), cref: (.spec.clusterRef.name | dnslabel), tns: (target_namespace | dnslabel),
          pending: (if any($pending[]; . == $c) then 1 else 0 end)}]
    | unique_by([.ns, .cref, .tns])[] | "\(.ns) \(.cref) \(.tns) \(.pending)"
  ' "${WORK}/workloads.json" >"${plan}"
  while read -r ns cref tns pending; do
    ck="${ns}/${cref}"
    if [ "${ck}" != "${cur}" ]; then
      close_cluster; cur="${ck}"; down=0
      if [ "${ns}" = "!" ] || [ "${cref}" = "!" ]; then
        record_cluster "${ck}" error "spec.clusterRef.name is missing or not a valid name"; down=1
      elif ! open_cluster "${ns}" "${cref}"; then
        # No ProviderConfig, Secret or key yet for a cluster of this plane that
        # is not Ready: it is being provisioned, which is not a failed read.
        if [ "${pending}" = 1 ] && [ "${REASON_CLASS}" = absent ]; then record_cluster "${ck}" pending "cluster not ready yet"
        else record_cluster "${ck}" error "${REASON}"; fi
        down=1
      fi
    fi
    [ "${down}" = 0 ] || continue
    if [ "${tns}" = "!" ]; then
      record_list_error "${ck}/${tns}" "the target namespace is not a valid namespace name"
    elif list_pods "${ck}/${tns}" "${tns}" "${list}"; then
      record_pods "${ck}/${tns}" "${list}" || record_list_error "${ck}/${tns}" "the answer was not a pod list"
    elif [ "${REASON_CLASS}" = cluster ]; then
      record_cluster "${ck}" error "${REASON}"; down=1
    else
      record_list_error "${ck}/${tns}" "${REASON}"
    fi
    rm -f "${list}"
  done <"${plan}"
  close_cluster
}

# ------------------------------------------------------------------------------
# Rendering
# ------------------------------------------------------------------------------

# The whole page is one jq program (JQ_COMMON, then this) over the three
# collected files; with $mode == "summary" the same program prints the totals
# line instead, so the page and the line cannot disagree. Every value from the
# plane or a cluster goes through h: control and format characters (Unicode Cc
# and Cf, which include the bidirectional overrides that can reorder what a
# reader sees) are removed, then @html. The regular expressions use \A and \z:
# jq's regex engine treats ^ and $ as line anchors, so "^https?://...$" would
# accept a hostile first line followed by a harmless second one.
#
# The data-* attributes are a contract: hack/native-cluster.sh (verify) and
# hack/fixtures/admin-dashboard/selftest.sh assert on them, and on nothing else
# of the markup. Tags and classes may change freely; these may not, without
# changing both:
#   data-fixture="true"                        the banner of a fixture page
#   data-namespace="<plane namespace>"         one per namespace section
#   data-cluster="<clusterRef>"                one per cluster group
#   data-workload="<name>" data-preset="<p>"   one per card, in this order
#   data-pod="<name>" data-status="<status>"   one per pod row, in this order
read -r -d '' RENDER <<'JQ' || true
def clean: gsub("[\\p{Cc}\\p{Cf}]"; "");
def h: tostring | clean | @html;
def dash: "<span class=\"muted\">&ndash;</span>";
def text: if . == null or (tostring | clean) == "" then dash else h end;

# A link only for a plain http(s) URL from which clean removes nothing.
def is_url: type == "string" and . == clean
  and test("\\Ahttps?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^\"<>\\s[:cntrl:]]*)?\\z");
def is_uuid: type == "string"
  and test("\\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\z");
def link: if . == null or . == "" then dash
  elif is_url then "<a href=\"\(h)\" rel=\"noopener noreferrer\">\(h)</a>"
  else "<span class=\"plain\">\(h)</span>" end;

def badge($class; $label): "<span class=\"badge \($class)\">\($label | h)</span>";
def cbadge($t): cstatus($t) as $s
  | badge(if $s == "True" then "ok" elif $s == "False" then "bad" else "unk" end; "\($t) \($s)");

def age: . as $t
  | (try ($t | sub("\\.[0-9]+Z\\z"; "Z") | fromdateiso8601) catch null) as $e
  | if ($e | type) != "number" then dash else
      (($now - $e) | if . < 0 then 0 else floor end) as $s
      | if   $s < 60    then "\($s)s"
        elif $s < 3600  then "\($s / 60 | floor)m"
        elif $s < 86400 then "\($s / 3600 | floor)h" + (($s % 3600 / 60 | floor) as $m | if $m > 0 then "\($m)m" else "" end)
        else "\($s / 86400 | floor)d" + (($s % 86400 / 3600 | floor) as $x | if $x > 0 then "\($x)h" else "" end)
        end
    end;

# The pod functions take one pod as POD_RECORD wrote it (typed fields only).
# pod_status is kubectl's STATUS column, approximately: the phase (or the pod's
# reason), overridden by the first container that is waiting or terminated, by
# a failed init container, and by Terminating once the pod is being deleted.
def pod_status:
  if .deleting then "Terminating" else
    (if .reason != "" then .reason elif .phase != "" then .phase else "Unknown" end) as $base
    | ([.init[] | if .waiting != "" and .waiting != "PodInitializing" then "Init:\(.waiting)"
                  elif .failed then "Init:\(if .terminated != "" then .terminated else "Error" end)"
                  else empty end] | .[0]) as $init
    | ([.statuses[] | if .waiting != "" then .waiting elif .terminated != "" then .terminated else empty end] | .[0]) as $c
    | any(.statuses[]; .running) as $running
    | if $init != null then $init
      elif $c == null then $base
      elif $c == "Completed" and $running then "Running"
      else $c end
  end;
def pod_ready_count: [.statuses[] | select(.ready)] | length;
def pod_restarts: [.statuses[] | .restarts] | add // 0;
def pod_class: pod_status as $s
  | if $s == "Running" then (if pod_ready_count == .containers then "ok" else "warn" end)
    elif $s == "Completed" or $s == "Succeeded" then "ok"
    elif $s == "Pending" or $s == "ContainerCreating" or $s == "PodInitializing" or $s == "Terminating" then "warn"
    else "bad" end;

($clusters[0].items | map(select(in_scope))) as $cs
| ($workloads[0].items | map(select(in_scope))) as $ws
| ($recs | map(select(.scope == "cluster") | {key: .key, value: .}) | from_entries) as $cluster_recs
| ($recs | map(select(.scope == "list") | {key: .key, value: .}) | from_entries) as $list_recs
| ([$cs[], $ws[] | .metadata.namespace] | unique) as $namespaces
# Pods, unread clusters and unread pod lists are counted over what was read,
# once each, not per card: Workloads that share a target namespace share its
# pods. An unread pod list is one target namespace of a cluster that did
# answer (Forbidden there, say); it is counted so that "0 clusters could not
# be read" alone never passes for "everything was read".
| ([$recs[] | select(.scope == "list" and .pods != null) | (.pods | length) + .more] | add // 0) as $npods
| ([$recs[] | select(.scope == "cluster" and .state == "error")] | length) as $nunread
| ([$recs[] | select(.scope == "list" and .pods == null)] | length) as $nlists

| def plural($n; $one; $many): "\($n) \(if $n == 1 then $one else $many end)";
  def totals: "\(plural($namespaces | length; "namespace"; "namespaces")), \(plural($cs | length; "cluster"; "clusters")), "
    + "\(plural($ws | length; "workload"; "workloads")), \(plural($npods; "pod"; "pods")), "
    + "\(plural($nunread; "cluster"; "clusters")) could not be read, "
    + "\(plural($nlists; "pod list"; "pod lists")) could not be read";
  def fixture_mark: "FIXTURE DATA, NOT THE PLANE";

  def pod_row: pod_status as $s
    | "<tr data-pod=\"\(.name | h)\" data-status=\"\($s | h)\"><td><code>\(.name | text)</code></td>"
    + "<td class=\"num\">\(pod_ready_count)/\(.containers)</td>"
    + "<td>\(badge(pod_class; $s))</td><td class=\"num\">\(pod_restarts)</td>"
    + "<td class=\"num\">\(.created | age)</td><td>\(.node | text)</td></tr>";

  # The other Workloads in scope whose pods are this same list.
  def sharers: . as $w | list_key as $k
    | [$ws[] | select(list_key == $k and .metadata.name != $w.metadata.name) | .metadata.name] | sort;
  def shared_note: sharers as $o
    | if ($o | length) == 0 then ""
      else "<p class=\"note\">This target namespace is shared with \(plural($o | length; "Workload"; "Workloads")) "
        + ($o | map("<code>\(h)</code>") | join(", ")) + ": the pods are those of the namespace, not of this Workload alone.</p>" end;

  # A list record wins over a cluster record: a cluster that failed part-way
  # keeps the lists that were read before it failed.
  def pods_html($tns): ($list_recs[list_key] // $cluster_recs[cluster_key]) as $i
    | if $i == null then "<p class=\"empty\">pods unavailable: not read</p>"
      elif $i.scope == "cluster" and $i.state == "pending" then "<p class=\"pending\">\($i.error | h)</p>"
      elif $i.pods == null then "<p class=\"unavailable\">pods unavailable: \($i.error | h)</p>"
      elif ($i.pods | length) == 0 then "<p class=\"empty\">No pods in namespace <code>\($tns | h)</code> on this cluster.</p>" + shared_note
      else shared_note
        + "<table class=\"pods\"><thead><tr><th>Pod</th><th class=\"num\">Ready</th><th>Status</th>"
        + "<th class=\"num\">Restarts</th><th class=\"num\">Age</th><th>Node</th></tr></thead><tbody>"
        + ($i.pods | sort_by(.name) | map(pod_row) | join("")) + "</tbody></table>"
        + (if $i.more > 0
           then "<p class=\"note\">\(plural($i.more; "more pod"; "more pods")) in this namespace not shown (the page shows at most \($podcap) per target namespace).</p>"
           else "" end)
      end;

  def workload_html: target_namespace as $tns
    | "<article class=\"workload\" data-workload=\"\(.metadata.name | h)\" data-preset=\"\(.spec.preset // "" | h)\">"
    + "<header><h4><code>\(.metadata.name | h)</code></h4>\(badge("preset"; .spec.preset // "unknown"))"
    + cbadge("Ready") + cbadge("Synced") + "<span class=\"muted\">age \(.metadata.creationTimestamp | age)</span></header>"
    + "<dl><dt>Endpoint</dt><dd>\(.status.endpoint | link)</dd>"
    + "<dt>Target namespace</dt><dd><code>\($tns | h)</code></dd>"
    + "<dt>Publish</dt><dd>\(.status.publish | text)</dd>"
    + (if cstatus("Ready") != "True" and ((condition("Ready").message // "") != "")
       then "<dt>Ready message</dt><dd>\(condition("Ready").message | h)</dd>" else "" end)
    + "</dl>" + pods_html($tns) + "</article>";

  def workloads_html: if length == 0 then "<p class=\"empty\">No workloads on this cluster.</p>"
    else (sort_by(.metadata.name) | map(workload_html) | join("")) end;

  def cluster_row: "<tr><td><code>\(.metadata.name | h)</code></td><td>\(.spec.provider | text)</td>"
    + "<td>\(.spec.region | text)</td><td>\(.status.version | text)</td><td class=\"num\">\(.spec.nodeCount | text)</td>"
    + "<td>\(.spec.nodeSize | text)</td><td>\(.status.endpoint | link)</td>"
    + "<td>\(cbadge("Ready"))\(cbadge("Synced"))</td><td class=\"num\">\(.metadata.creationTimestamp | age)</td>"
    + "<td>" + (if (.status.clusterId | is_uuid)
        then "<a href=\"https://cloud.digitalocean.com/kubernetes/clusters/\(.status.clusterId | h)\" rel=\"noopener noreferrer\">DigitalOcean</a>"
        else dash end) + "</td></tr>";

  def namespace_html($n):
    ($cs | map(select(.metadata.namespace == $n)) | sort_by(.metadata.name)) as $c
    | ($ws | map(select(.metadata.namespace == $n))) as $w
    | ($c | map(.metadata.name)) as $names
    | ([$w[] | (.spec.clusterRef.name // "")] | unique | map(select(. as $x | $names | any(.[]; . == $x) | not))) as $foreign
    | "<section class=\"ns\" data-namespace=\"\($n | h)\"><h2>Namespace <code>\($n | h)</code></h2>"
    + (if ($c | length) == 0 then "<p class=\"empty\">No KubernetesCluster in this namespace.</p>"
       else "<table class=\"clusters\"><thead><tr><th>Cluster</th><th>Provider</th><th>Region</th><th>Version</th>"
         + "<th class=\"num\">Nodes</th><th>Node size</th><th>Endpoint</th><th>Readiness</th><th class=\"num\">Age</th>"
         + "<th>Console</th></tr></thead><tbody>" + ($c | map(cluster_row) | join("")) + "</tbody></table>" end)
    + (if ($w | length) == 0 then "<p class=\"empty\">No workloads in this namespace.</p>" else "" end)
    + ([$c[] | . as $k
        | "<section class=\"cluster\" data-cluster=\"\($k.metadata.name | h)\"><h3>Cluster <code>\($k.metadata.name | h)</code>"
        + " <span class=\"muted\">\($k.spec.provider | text) &middot; region \($k.spec.region | text)</span></h3>"
        + ($w | map(select((.spec.clusterRef.name // "") == $k.metadata.name)) | workloads_html) + "</section>"
        | select(($w | length) > 0)] | join(""))
    + ([$foreign[] | . as $f
        | "<section class=\"cluster foreign\" data-cluster=\"\($f | h)\"><h3>Cluster <code>\($f | h)</code> "
        + badge("unk"; "not a KubernetesCluster of this plane") + "</h3>"
        + ($w | map(select((.spec.clusterRef.name // "") == $f)) | workloads_html) + "</section>"] | join(""))
    + "</section>";

  if $mode == "summary" then (if $fixture then fixture_mark + "; " else "" end) + totals else
    "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
    + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
    + "<meta name=\"color-scheme\" content=\"light dark\">\n<meta name=\"referrer\" content=\"no-referrer\">\n"
    + "<meta name=\"robots\" content=\"noindex\">\n"
    + "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'\">\n"
    + "<title>\(if $fixture then fixture_mark + " - " else "" end)Control plane admin dashboard</title>\n<style>\n\($css)</style>\n</head>\n<body>\n"
    + (if $fixture
       then "<p class=\"fixture\" data-fixture=\"true\">\(fixture_mark). This page was made from canned test files, not read from a control plane.</p>\n"
       else "" end)
    + "<header class=\"top\"><h1>Control plane admin dashboard</h1>"
    + "<p class=\"muted\">Generated <time datetime=\"\($generated | h)\">\($generated | h)</time> (UTC) &middot; \(totals | h)</p></header>\n<main>\n"
    + (if ($namespaces | length) == 0
       then "<p class=\"empty\">No KubernetesCluster and no Workload on this plane"
         + (if ($nss | length) > 0 then " in the selected namespaces (\($nss | join(", ") | h))" else "" end) + ".</p>\n"
       else ($namespaces | map(namespace_html(.)) | join("\n")) + "\n" end)
    + "</main>\n</body>\n</html>"
  end
JQ

# Inline CSS only: system fonts, tables, small badges, light and dark from the
# reader's own setting. No url(), no @import.
read -r -d '' CSS <<'CSS' || true
:root { --bg: #ffffff; --fg: #1b1f24; --muted: #5c6670; --line: #d5dae0; --card: #f6f8fa;
  --ok-bg: #dcf5e3; --ok-fg: #17602c; --warn-bg: #fdf0c8; --warn-fg: #6f5200;
  --bad-bg: #fbdcdc; --bad-fg: #8e1b1b; --unk-bg: #e6e9ed; --unk-fg: #434b54; --link: #0b5fc4; }
@media (prefers-color-scheme: dark) {
  :root { --bg: #14171a; --fg: #e3e7eb; --muted: #98a2ad; --line: #343b43; --card: #1c2126;
    --ok-bg: #153d22; --ok-fg: #8fe0a6; --warn-bg: #45370a; --warn-fg: #f1d681;
    --bad-bg: #4d1a1a; --bad-fg: #f5a7a7; --unk-bg: #2b3138; --unk-fg: #c2cad3; --link: #7ab4ff; } }
* { box-sizing: border-box; }
body { margin: 0; padding: 1.5rem; background: var(--bg); color: var(--fg);
  font: 14px/1.45 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
main, .top, .fixture { max-width: 76rem; margin: 0 auto; }
h1 { font-size: 1.4rem; margin: 0 0 .2rem; }
h2 { font-size: 1.15rem; margin: 0 0 .7rem; }
h3 { font-size: 1rem; margin: 1.1rem 0 .5rem; }
h4 { font-size: .95rem; margin: 0; display: inline; }
code { font: 13px/1.4 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
a { color: var(--link); }
.muted { color: var(--muted); }
.fixture { background: var(--bad-fg); color: var(--bg); font-size: 1.15rem; font-weight: 700; text-align: center;
  padding: .8rem 1rem; border-radius: 6px; margin-bottom: 1rem; }
.ns { border: 1px solid var(--line); border-radius: 8px; padding: 1rem; margin: 1.2rem 0; overflow-x: auto; }
table { border-collapse: collapse; width: 100%; margin: .3rem 0 .6rem; }
th, td { text-align: left; padding: .3rem .6rem; border-bottom: 1px solid var(--line); vertical-align: top; }
th { color: var(--muted); font-weight: 600; font-size: .8rem; text-transform: uppercase; letter-spacing: .03em; }
.num { text-align: right; white-space: nowrap; }
.workload { background: var(--card); border: 1px solid var(--line); border-radius: 6px; padding: .7rem .9rem; margin: .6rem 0; }
.workload header { display: flex; flex-wrap: wrap; gap: .4rem; align-items: center; }
dl { display: grid; grid-template-columns: max-content 1fr; gap: .15rem .9rem; margin: .5rem 0; }
dt { color: var(--muted); }
dd { margin: 0; overflow-wrap: anywhere; }
.badge { display: inline-block; padding: 0 .45rem; border-radius: 999px; font-size: .78rem; line-height: 1.5;
  white-space: nowrap; margin-right: .25rem; background: var(--unk-bg); color: var(--unk-fg); }
.badge.ok { background: var(--ok-bg); color: var(--ok-fg); }
.badge.warn { background: var(--warn-bg); color: var(--warn-fg); }
.badge.bad { background: var(--bad-bg); color: var(--bad-fg); }
.empty, .pending, .note { color: var(--muted); font-style: italic; margin: .4rem 0; }
.unavailable { color: var(--bad-fg); background: var(--bad-bg); border-radius: 4px; padding: .3rem .6rem; margin: .4rem 0; }
CSS

# render MODE: MODE html prints the page, MODE summary the totals line.
render() {
  local fixture=false
  [ -z "${FIXTURES}" ] || fixture=true
  jq -n -r --arg mode "$1" --arg css "${CSS}" --arg generated "${GENERATED}" --argjson now "${NOW}" \
    --argjson nss "${NSS_JSON}" --argjson fixture "${fixture}" --argjson podcap "${PODS_MAX_PER_NAMESPACE}" \
    --slurpfile clusters "${WORK}/kubernetesclusters.json" --slurpfile workloads "${WORK}/workloads.json" \
    --slurpfile recs "${WORK}/pods.ndjson" "${JQ_COMMON}${RENDER}"
}

# write_page: the page appears under its name complete or not at all, and is
# never readable by anyone else: mktemp creates the temporary file with mode
# 600 in the same directory, and mv keeps that mode.
write_page() {
  local dir; dir="$(dirname "${OUTPUT}")"
  if [ ! -d "${dir}" ]; then
    mkdir -p "${dir}" || die "cannot create the output directory ${dir}"
    chmod 700 "${dir}"
  elif [ "${OUTPUT}" = "${DEFAULT_OUTPUT}" ]; then
    chmod 700 "${dir}"
  fi
  OUT_TMP="$(mktemp "${dir}/.admin-dashboard.XXXXXXXX")" || die "cannot write into ${dir}"
  render html >"${OUT_TMP}" || die "rendering the page failed (jq); nothing was written to ${OUTPUT}"
  chmod 600 "${OUT_TMP}"
  mv -f "${OUT_TMP}" "${OUTPUT}"
  OUT_TMP=""
}

NOW="$(date -u +%s)"
GENERATED="$(date -u -d "@${NOW}" +%Y-%m-%dT%H:%M:%SZ)"
NSS_JSON="$(printf '%s\n' ${NAMESPACES[@]+"${NAMESPACES[@]}"} | jq -R -s -c 'split("\n") | map(select(. != ""))')"

collect_plane
collect_pods
write_page
printf 'admin dashboard: %s (%s)\n' "${OUTPUT}" "$(render summary)"
