#!/usr/bin/env bash
# ==============================================================================
# Write the admin dashboard of the control plane: one static HTML page.
#
#   hack/admin-dashboard.sh [--kubeconfig FILE] [--output FILE] [--namespace NS]...
#
# Admin only, run locally with the plane's admin kubeconfig. It reads the two
# product APIs of the plane (KubernetesCluster and Workload, group
# platform.railway.crossplane.io) and writes one self-contained page: no
# service, no login, nothing deployed, no JavaScript, no external asset. The
# page is grouped by plane namespace (one per user). Inside a namespace: the
# clusters (provider, region, version, nodes, node size, endpoint, readiness,
# age, a link to the DigitalOcean page of the cluster), under each cluster a
# card per Workload (preset, Ready and Synced, endpoint, target namespace,
# publish verdict), and per Workload its pods in the style of k9s (name, ready
# containers, status, restarts, age, node).
#
#   --kubeconfig FILE  the plane's admin kubeconfig (default: $KUBECONFIG, then
#                      kubectl's own default)
#   --output FILE      the page (default: .work/admin-dashboard/index.html under
#                      the repository root; .work is git-ignored)
#   --namespace NS     only this plane namespace; repeatable (default: all that
#                      hold a KubernetesCluster or a Workload)
#   --help             this text
#
# Environment: KUBECTL names the kubectl binary (the harness passes its own);
# ADMIN_DASHBOARD_REQUEST_TIMEOUT is the --request-timeout of every read
# (default 10s).
#
# Where the pods come from: the plane does not know pods. A Workload's
# spec.clusterRef.name names a namespaced ProviderConfig of
# kubernetes.m.crossplane.io in the Workload's namespace, and that
# ProviderConfig's spec.credentials.secretRef names the Secret key that holds
# the target cluster's kubeconfig (attribute.kube_config.0.raw_config for a
# cluster a KubernetesCluster made). The pods are listed in the Workload's
# status.targetNamespace on that cluster. A Workload whose clusterRef matches
# no KubernetesCluster of its namespace is shown under a group of that name,
# marked as not a KubernetesCluster of this plane.
#
# Security. Those kubeconfigs are cluster-admin credentials, and the page lists
# cluster endpoints and pod names:
#   - kubectl needs a kubeconfig as a file. It is written only into a directory
#     made with `mktemp -d` (mode 700; under $XDG_RUNTIME_DIR, else /dev/shm,
#     else $TMPDIR or /tmp), with mode 600, one cluster at a time, and removed
#     as soon as that cluster was read. An EXIT trap (also reached on INT, TERM
#     and HUP) removes the directory; a SIGKILL cannot be trapped and leaves it.
#   - The Secret travels from kubectl to that file through a pipe: it is never
#     echoed, never an argument of a process, never written to the page. What
#     kubectl prints on stderr is never forwarded either; a failure is shown as
#     one of a fixed set of reasons.
#   - A kubeconfig is data from the plane. One that would make kubectl run a
#     command or read a local file (exec, auth-provider, tokenFile,
#     client-certificate or client-key by path) is refused before it is used.
#     Its server address is still contacted: a read of the pod list is sent to
#     whatever host the kubeconfig names.
#   - The target clusters are only read: `kubectl get pods`, with
#     --request-timeout. Nothing is written to the plane or to a cluster.
#   - Every value read from the plane or a cluster is HTML-escaped; an endpoint
#     becomes a link only when it is a plain http(s) URL, the DigitalOcean link
#     only when status.clusterId is a UUID.
#   - The page is created with mode 600, atomically (temporary file, then mv).
#     Its directory is created with mode 700; the default directory is set to
#     700 on every run, a directory given with --output is left as it is.
#
# A cluster that cannot be read (no ProviderConfig, no Secret, no answer) does
# not end the run: its Workloads say "pods unavailable: <reason>" and the run
# goes on. The exit status is 0 then; it is non-zero when the plane itself
# cannot be read, and 2 for a usage error.
#
# Requirements: bash, kubectl and jq (1.6 or later, for @base64d), and the
# coreutils the rest of hack/ uses. No network asset, no interpreter.
#
# Rendering test without a plane: ADMIN_DASHBOARD_FIXTURE_DIR=DIR replaces every
# kubectl read with DIR/kubernetesclusters.json, DIR/workloads.json (the JSON
# of `kubectl get -A -o json`) and DIR/pods.json (an object keyed
# "<namespace>/<clusterRef>/<target namespace>" whose values are a pod list or
# {"error": "<reason>"}). hack/fixtures/admin-dashboard holds one such set.
# ==============================================================================
set -euo pipefail
umask 077

REPO="$(cd "$(dirname "$0")/.." && pwd)"
KUBECTL="${KUBECTL:-kubectl}"
TIMEOUT="${ADMIN_DASHBOARD_REQUEST_TIMEOUT:-10s}"
FIXTURES="${ADMIN_DASHBOARD_FIXTURE_DIR:-}"
DEFAULT_OUTPUT="${REPO}/.work/admin-dashboard/index.html"

usage() {
  cat <<'EOF'
usage: hack/admin-dashboard.sh [--kubeconfig FILE] [--output FILE] [--namespace NS]...

Reads the control plane with its admin kubeconfig and writes the admin
dashboard as one static HTML page (clusters, workloads and their pods, grouped
by plane namespace).

  --kubeconfig FILE  the plane's admin kubeconfig (default: $KUBECONFIG, then
                     kubectl's default)
  --output FILE      the page (default: .work/admin-dashboard/index.html under
                     the repository root), created with mode 600
  --namespace NS     only this plane namespace; repeatable (default: all)
  --help             this text

Environment: KUBECTL (kubectl binary), ADMIN_DASHBOARD_REQUEST_TIMEOUT
(default 10s). Needs kubectl and jq. Target clusters are read with the
kubeconfig Secrets of the plane, which are cluster-admin credentials: see the
security notes at the top of the script.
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
DNS_NAME='^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$'
for n in ${NAMESPACES[@]+"${NAMESPACES[@]}"}; do
  [[ "$n" =~ ${DNS_LABEL} ]] || usage_error "--namespace ${n} is not a namespace name"
done
if [ -n "${PLANE_KUBECONFIG}" ] && [ -z "${FIXTURES}" ] && [ ! -r "${PLANE_KUBECONFIG}" ]; then
  die "cannot read the kubeconfig ${PLANE_KUBECONFIG}; pass the plane's admin kubeconfig with --kubeconfig"
fi

command -v jq >/dev/null 2>&1 || die "jq is not installed; install jq (1.6 or later) and run again"
if [ -z "${FIXTURES}" ]; then
  command -v "${KUBECTL}" >/dev/null 2>&1 || die "kubectl (${KUBECTL}) is not installed or not executable; install kubectl or set KUBECTL"
else
  for f in kubernetesclusters.json workloads.json pods.json; do
    [ -r "${FIXTURES}/${f}" ] || die "ADMIN_DASHBOARD_FIXTURE_DIR is set but ${FIXTURES}/${f} cannot be read"
  done
fi

# The plane is read with this command line; --kubeconfig only when one was given,
# so $KUBECONFIG and kubectl's default keep working.
PLANE=("${KUBECTL}" "--request-timeout=${TIMEOUT}")
[ -z "${PLANE_KUBECONFIG}" ] || PLANE+=(--kubeconfig "${PLANE_KUBECONFIG}")

# The private working directory. It holds the one kubeconfig in use and the
# JSON read so far, so it goes to memory-backed storage when there is some.
# WORK and OUT_TMP are set before the trap so that cleanup can always run.
WORK="" OUT_TMP="" KCFILE="" REASON=""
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
# Data collection
# ------------------------------------------------------------------------------

# collect_plane: the KubernetesClusters and Workloads of every namespace, as
# kubectl lists them, into WORK. The --namespace filter is applied when
# rendering, so one read serves any number of namespaces. A failure here ends
# the run: without the plane there is no page.
collect_plane() {
  local kind file
  for kind in kubernetesclusters workloads; do
    file="${WORK}/${kind}.json"
    if [ -n "${FIXTURES}" ]; then
      cp "${FIXTURES}/${kind}.json" "${file}"
    else
      "${PLANE[@]}" get "${kind}.platform.railway.crossplane.io" --all-namespaces -o json >"${file}" 2>"${WORK}/kubectl.err" </dev/null \
        || die "the plane could not be read (kubectl get ${kind}.platform.railway.crossplane.io failed); check --kubeconfig and that the plane is reachable"
    fi
    jq -e '.items | type == "array"' "${file}" >/dev/null 2>&1 \
      || die "the list of ${kind} read from the plane is not a JSON list"
  done
}

# open_cluster NS CLUSTERREF: put the kubeconfig of that target cluster into
# KCFILE. Returns 1 with REASON set (a fixed text plus object names, never
# anything kubectl printed) when there is no usable kubeconfig.
open_cluster() {
  local ns="$1" cref="$2" pc="${WORK}/providerconfig.json" err="${WORK}/kubectl.err" src sns sname skey
  REASON=""
  [ -z "${FIXTURES}" ] || return 0
  if ! "${PLANE[@]}" get providerconfigs.kubernetes.m.crossplane.io "--namespace=${ns}" "${cref}" -o json >"${pc}" 2>"${err}" </dev/null; then
    if grep -qi 'not found' "${err}"; then REASON="ProviderConfig ${cref} (kubernetes.m.crossplane.io) not found in namespace ${ns}"
    else REASON="ProviderConfig ${cref} could not be read from the plane"; fi
    return 1
  fi
  src="$(jq -r '.spec.credentials.source // ""' "${pc}" 2>/dev/null)" || src=""
  sns="$(jq -r '.spec.credentials.secretRef.namespace // ""' "${pc}" 2>/dev/null)" || sns=""
  sname="$(jq -r '.spec.credentials.secretRef.name // ""' "${pc}" 2>/dev/null)" || sname=""
  skey="$(jq -r '.spec.credentials.secretRef.key // ""' "${pc}" 2>/dev/null)" || skey=""
  if [ "${src}" != "Secret" ]; then
    REASON="ProviderConfig ${cref} does not take its credentials from a Secret"; return 1
  fi
  # The two names become kubectl arguments, so they must look like names.
  if ! [[ "${sns}" =~ ${DNS_LABEL} && "${sname}" =~ ${DNS_NAME} ]] || [ -z "${skey}" ]; then
    REASON="ProviderConfig ${cref} names no valid Secret namespace, name and key"; return 1
  fi
  # Secret -> pipe -> jq -> file. The key is a jq variable; the value never
  # leaves the pipe except into KCFILE (umask 077, so mode 600 from the start).
  rm -f "${KCFILE}"
  if ! "${PLANE[@]}" get secret "--namespace=${sns}" "${sname}" -o json 2>"${err}" </dev/null \
      | jq -j --arg k "${skey}" '(.data[$k] // "") | @base64d' >"${KCFILE}" 2>/dev/null; then
    rm -f "${KCFILE}"
    if grep -qi 'not found' "${err}"; then REASON="kubeconfig Secret ${sns}/${sname} not found"
    else REASON="kubeconfig Secret ${sns}/${sname} could not be read"; fi
    return 1
  fi
  chmod 600 "${KCFILE}"
  if [ ! -s "${KCFILE}" ]; then
    rm -f "${KCFILE}"; REASON="kubeconfig Secret ${sns}/${sname} has no key ${skey}"; return 1
  fi
  # The kubeconfig is data from the plane, and kubectl obeys it. `config view`
  # prints its structure with the credentials redacted; a user entry that would
  # run a command (exec, auth-provider) or read a file of this machine and send
  # it (tokenFile, client-certificate, client-key) is refused.
  if ! "${KUBECTL}" --kubeconfig "${KCFILE}" config view -o json >"${WORK}/kubeconfig-view.json" 2>/dev/null </dev/null \
      || ! jq -e '.clusters | type == "array" and length > 0' "${WORK}/kubeconfig-view.json" >/dev/null 2>&1; then
    rm -f "${KCFILE}"; REASON="the value of Secret ${sns}/${sname} key ${skey} is not a kubeconfig"; return 1
  fi
  if ! jq -e '[.users[]? | (.user // {}) | keys[]
               | select(. == "exec" or . == "auth-provider" or . == "tokenFile" or . == "client-certificate" or . == "client-key")]
              | length == 0' "${WORK}/kubeconfig-view.json" >/dev/null 2>&1; then
    rm -f "${KCFILE}"
    REASON="the kubeconfig in Secret ${sns}/${sname} would run a command or read a local file (exec, auth-provider or a credential by path); refused"
    return 1
  fi
  return 0
}

# close_cluster: the kubeconfig is gone as soon as its cluster was read.
close_cluster() { rm -f "${KCFILE}" "${WORK}/kubeconfig-view.json" "${WORK}/providerconfig.json"; }

# kubectl_failure FILE: one fixed sentence for what kubectl wrote to FILE. The
# text itself is never shown: it can carry server addresses and request details.
kubectl_failure() {
  if   grep -qiE 'unauthorized|must be logged in' "$1"; then printf 'the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)'
  elif grep -qi  'forbidden' "$1"; then printf 'the credentials may not list pods (Forbidden)'
  elif grep -qiE 'x509|certificate' "$1"; then printf 'the TLS certificate of the cluster API was not accepted'
  elif grep -qiE 'timeout|timed out|deadline exceeded' "$1"; then printf 'the cluster API did not answer within %s' "${TIMEOUT}"
  elif grep -qiE 'no such host|connection refused|unable to connect|no route to host|network is unreachable|EOF' "$1"; then printf 'the cluster API could not be reached'
  else printf 'kubectl get pods failed'; fi
}

# list_pods NS CLUSTERREF TARGETNS OUT: the pod list of TARGETNS on the open
# cluster into OUT. Read-only, one request, bounded by TIMEOUT. Returns 1 with
# REASON set otherwise.
list_pods() {
  local ns="$1" cref="$2" tns="$3" out="$4" err="${WORK}/kubectl.err"
  REASON=""
  if [ -n "${FIXTURES}" ]; then
    jq -e --arg k "${ns}/${cref}/${tns}" '.[$k] // {"error": "no fixture for this cluster and namespace"}
      | if has("error") then empty else . end' "${FIXTURES}/pods.json" >"${out}" 2>/dev/null && return 0
    REASON="$(jq -r --arg k "${ns}/${cref}/${tns}" '.[$k].error // "no fixture for this cluster and namespace"' "${FIXTURES}/pods.json")"
    return 1
  fi
  if "${KUBECTL}" --kubeconfig "${KCFILE}" --cache-dir "${WORK}/cache" "--request-timeout=${TIMEOUT}" \
       get pods "--namespace=${tns}" -o json >"${out}" 2>"${err}" </dev/null \
     && jq -e '.items | type == "array"' "${out}" >/dev/null 2>&1; then
    return 0
  fi
  REASON="$(kubectl_failure "${err}")"
  return 1
}

# record_pods KEY FILE / record_error KEY SCOPE REASON: one line per Workload in
# WORK/pods.ndjson. SCOPE cluster means the whole target cluster could not be
# read (counted once per cluster in the totals), workload that only this
# Workload's namespace could not.
record_pods()  { jq -c --arg key "$1" '{key: $key, pods: (.items // [])}' "$2" >>"${WORK}/pods.ndjson"; }
record_error() { jq -cn --arg key "$1" --arg scope "$2" --arg error "$3" '{key: $key, scope: $scope, error: $error}' >>"${WORK}/pods.ndjson"; }

# collect_pods: for every Workload, the pods of its target namespace. The
# Workloads are walked cluster by cluster (namespace, then clusterRef), so one
# kubeconfig exists at a time, and a cluster that failed once is not asked
# again (one timeout per cluster, not one per Workload). Nothing here ends the
# run: every failure becomes that Workload's "pods unavailable" reason.
collect_pods() {
  local ns cref name tns cur="" cur_err="" list="${WORK}/podlist.json" plan="${WORK}/plan.txt"
  : >"${WORK}/pods.ndjson"
  # One line per Workload: namespace, clusterRef, name, target namespace. A
  # clusterRef or target namespace that is not a DNS label is written as "!":
  # it is never passed to kubectl. Both are schema-checked in spec, but
  # status.targetNamespace is whatever was last written to the status.
  jq -r --argjson nss "${NSS_JSON}" '
    def dnslabel: if type == "string" and test("\\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\\z") and length <= 63 then . else "!" end;
    [.items[] | select((.metadata.namespace // "") as $n | ($nss | length == 0) or any($nss[]; . == $n))]
    | sort_by(.metadata.namespace, (.spec.clusterRef.name // ""), .metadata.name)[]
    | "\(.metadata.namespace) \(.spec.clusterRef.name | dnslabel) \(.metadata.name) \((.status.targetNamespace // .spec.targetNamespace // .metadata.name) | dnslabel)"
  ' "${WORK}/workloads.json" >"${plan}"
  while read -r ns cref name tns; do
    if [ "${ns}/${cref}" != "${cur}" ]; then
      close_cluster; cur="${ns}/${cref}"; cur_err=""
      if [ "${cref}" = "!" ]; then cur_err="spec.clusterRef.name is missing or not a valid name"
      elif ! open_cluster "${ns}" "${cref}"; then cur_err="${REASON}"; fi
    fi
    if [ -n "${cur_err}" ]; then
      record_error "${ns}/${name}" cluster "${cur_err}"
    elif [ "${tns}" = "!" ]; then
      record_error "${ns}/${name}" workload "the target namespace is not a valid namespace name"
    elif list_pods "${ns}" "${cref}" "${tns}" "${list}"; then
      record_pods "${ns}/${name}" "${list}"
    else
      cur_err="${REASON}"
      record_error "${ns}/${name}" cluster "${cur_err}"
    fi
  done <"${plan}"
  close_cluster
}

# ------------------------------------------------------------------------------
# Rendering
# ------------------------------------------------------------------------------

# The whole page is one jq program over the three collected files; with
# $mode == "summary" the same program prints the totals line instead, so the
# page and the line cannot disagree. Every value from the plane or a cluster
# goes through h (@html). The regular expressions use \A and \z: jq's regex
# engine treats ^ and $ as line anchors, so "^https?://...$" would accept a
# hostile first line followed by a harmless second one.
read -r -d '' RENDER <<'JQ' || true
def h: tostring | @html;
def dash: "<span class=\"muted\">&ndash;</span>";
def text: if . == null or (tostring == "") then dash else h end;

def is_url: type == "string"
  and test("\\Ahttps?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^\"<>\\s[:cntrl:]]*)?\\z");
def is_uuid: type == "string"
  and test("\\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\\z");
def link: if . == null or . == "" then dash
  elif is_url then "<a href=\"\(h)\" rel=\"noopener noreferrer\">\(h)</a>"
  else "<span class=\"plain\">\(h)</span>" end;

def condition($t): ((.status.conditions // []) | map(select(.type == $t)) | .[0]) // {};
def cstatus($t): condition($t).status as $s | if $s == "True" or $s == "False" then $s else "Unknown" end;
def badge($class; $label): "<span class=\"badge \($class)\">\($label | h)</span>";
def cbadge($t): cstatus($t) as $s
  | badge(if $s == "True" then "ok" elif $s == "False" then "bad" else "unk" end; "\($t) \($s)");

def age: . as $t
  | (try ($t | sub("\\.[0-9]+Z\\z"; "Z") | fromdateiso8601) catch null) as $e
  | if $e == null then dash else
      (($now - $e) | if . < 0 then 0 else floor end) as $s
      | if   $s < 60    then "\($s)s"
        elif $s < 3600  then "\($s / 60 | floor)m"
        elif $s < 86400 then "\($s / 3600 | floor)h" + (($s % 3600 / 60 | floor) as $m | if $m > 0 then "\($m)m" else "" end)
        else "\($s / 86400 | floor)d" + (($s % 86400 / 3600 | floor) as $x | if $x > 0 then "\($x)h" else "" end)
        end
    end;

# kubectl's STATUS column, approximately: the phase (or the pod's reason),
# overridden by the first container that is waiting or terminated, by a failed
# init container, and by Terminating once the pod is being deleted.
def pod_status:
  if .metadata.deletionTimestamp != null then "Terminating" else
    (.status.reason // .status.phase // "Unknown") as $base
    | ([.status.initContainerStatuses[]?
        | (.state.waiting.reason // null) as $w | (.state.terminated // null) as $t
        | if $w != null and $w != "PodInitializing" then "Init:\($w)"
          elif $t != null and (($t.exitCode // 0) != 0) then "Init:\($t.reason // "Error")"
          else empty end] | .[0]) as $init
    | ([.status.containerStatuses[]? | (.state.waiting.reason // .state.terminated.reason // empty)] | .[0]) as $c
    | ([.status.containerStatuses[]? | select(.state.running != null)] | length > 0) as $running
    | if $init != null then $init
      elif $c == null then $base
      elif $c == "Completed" and $running then "Running"
      else $c end
  end;
def pod_ready: "\([.status.containerStatuses[]? | select(.ready == true)] | length)/\((.spec.containers // []) | length)";
def pod_restarts: [.status.containerStatuses[]? | (.restartCount // 0)] | add // 0;
def pod_class: pod_status as $s
  | ([.status.containerStatuses[]? | select(.ready == true)] | length) as $r
  | ((.spec.containers // []) | length) as $n
  | if $s == "Running" then (if $r == $n then "ok" else "warn" end)
    elif $s == "Completed" or $s == "Succeeded" then "ok"
    elif $s == "Pending" or $s == "ContainerCreating" or $s == "PodInitializing" or $s == "Terminating" then "warn"
    else "bad" end;

def in_scope: (.metadata.namespace // "") as $n | ($nss | length == 0) or any($nss[]; . == $n);

(($clusters[0].items // []) | map(select(in_scope))) as $cs
| (($workloads[0].items // []) | map(select(in_scope))) as $ws
| ($recs | map({key: .key, value: .}) | from_entries) as $info
| ([$cs[], $ws[] | .metadata.namespace] | unique) as $namespaces
| ([$ws[] | ($info["\(.metadata.namespace)/\(.metadata.name)"].pods // []) | length] | add // 0) as $npods
| ([$ws[] | select($info["\(.metadata.namespace)/\(.metadata.name)"].scope == "cluster")
     | "\(.metadata.namespace)/\(.spec.clusterRef.name // "")"] | unique | length) as $nunread

| def plural($n; $one; $many): "\($n) \(if $n == 1 then $one else $many end)";
  def totals: "\(plural($namespaces | length; "namespace"; "namespaces")), \(plural($cs | length; "cluster"; "clusters")), "
    + "\(plural($ws | length; "workload"; "workloads")), \(plural($npods; "pod"; "pods")), "
    + "\(plural($nunread; "cluster"; "clusters")) could not be read";

  def pod_row: "<tr><td><code>\(.metadata.name | h)</code></td><td class=\"num\">\(pod_ready | h)</td>"
    + "<td>\(badge(pod_class; pod_status))</td><td class=\"num\">\(pod_restarts | h)</td>"
    + "<td class=\"num\">\(.metadata.creationTimestamp | age)</td><td>\(.spec.nodeName | text)</td></tr>";

  def pods_html($tns): $info["\(.metadata.namespace)/\(.metadata.name)"] as $i
    | if $i == null then "<p class=\"empty\">pods unavailable: not read</p>"
      elif $i.error != null then "<p class=\"unavailable\">pods unavailable: \($i.error | h)</p>"
      elif ($i.pods | length) == 0 then "<p class=\"empty\">No pods in namespace <code>\($tns | h)</code> on this cluster.</p>"
      else "<table class=\"pods\"><thead><tr><th>Pod</th><th class=\"num\">Ready</th><th>Status</th>"
        + "<th class=\"num\">Restarts</th><th class=\"num\">Age</th><th>Node</th></tr></thead><tbody>"
        + ($i.pods | sort_by(.metadata.name) | map(pod_row) | join("")) + "</tbody></table>"
      end;

  def workload_html: (.status.targetNamespace // .spec.targetNamespace // .metadata.name) as $tns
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

  if $mode == "summary" then totals else
    "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
    + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
    + "<meta name=\"color-scheme\" content=\"light dark\">\n<meta name=\"referrer\" content=\"no-referrer\">\n"
    + "<meta name=\"robots\" content=\"noindex\">\n"
    + "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'\">\n"
    + "<title>Control plane admin dashboard</title>\n<style>\n\($css)</style>\n</head>\n<body>\n"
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
main, .top { max-width: 76rem; margin: 0 auto; }
h1 { font-size: 1.4rem; margin: 0 0 .2rem; }
h2 { font-size: 1.15rem; margin: 0 0 .7rem; }
h3 { font-size: 1rem; margin: 1.1rem 0 .5rem; }
h4 { font-size: .95rem; margin: 0; display: inline; }
code { font: 13px/1.4 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
a { color: var(--link); }
.muted { color: var(--muted); }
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
.empty { color: var(--muted); font-style: italic; margin: .4rem 0; }
.unavailable { color: var(--bad-fg); background: var(--bad-bg); border-radius: 4px; padding: .3rem .6rem; margin: .4rem 0; }
CSS

# render MODE: MODE html prints the page, MODE summary the totals line.
render() {
  jq -n -r --arg mode "$1" --arg css "${CSS}" --arg generated "${GENERATED}" --argjson now "${NOW}" \
    --argjson nss "${NSS_JSON}" \
    --slurpfile clusters "${WORK}/kubernetesclusters.json" --slurpfile workloads "${WORK}/workloads.json" \
    --slurpfile recs "${WORK}/pods.ndjson" "${RENDER}"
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
