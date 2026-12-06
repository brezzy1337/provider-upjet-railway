#!/usr/bin/env bash
# ==============================================================================
# A stand-in for kubectl, for hack/fixtures/admin-dashboard/selftest.sh only.
#
#   KUBECTL=hack/fixtures/admin-dashboard/kubectl-stub.sh \
#   ADMIN_DASHBOARD_STUB_CASE=<case> hack/admin-dashboard.sh ...
#
# It answers the reads hack/admin-dashboard.sh makes from one canned file,
# cases/<case>.json beside this script, so the script's failure and refusal
# paths can be run without a plane and without a cluster. It opens no
# connection of any kind: every answer is a file read and a jq expression.
#
# cases/<case>.json holds:
#   kubernetesclusters, workloads  the items of the two plane lists
#   providerconfigs                "<namespace>/<name>" -> the ProviderConfig
#   secrets                        "<namespace>/<name>" -> {"<key>": <kubeconfig
#                                  as a JSON object>}; served as a Secret with
#                                  the value base64-encoded, as the API does
#   pods                           "<server host>/<namespace>" -> a pod list, or
#                                  {"stderr": "<what kubectl would say>"} for a
#                                  failed read, or {"oversize": true} for an
#                                  answer larger than the script accepts
# A name with no entry gets kubectl's NotFound. The canned kubeconfigs are JSON
# (which kubectl reads as well as YAML).
#
# The pod read is the one the script makes: `get --raw
# /api/v1/namespaces/<namespace>/pods` with `--server=<address>`. The target
# cluster is told from that --server, the address the script vetted, and a
# raw read without it is an error here: the script must never leave the
# address to kubectl. The old form `get pods` is an error too. The read is
# logged as `get pods <server host>/<namespace>`.
#
# Environment:
#   ADMIN_DASHBOARD_STUB_CASE          the case (required)
#   ADMIN_DASHBOARD_STUB_LOG           a file that gets one line per request
#                                      (the kind of read and the object's name,
#                                      never a value), so a test can assert
#                                      that a read was not made, or made once
#   ADMIN_DASHBOARD_STUB_REAL_KUBECTL  a real kubectl, used for `config view`
#                                      alone (it only parses the file), so the
#                                      allow-list is tested on what kubectl
#                                      really prints. Without it the stub
#                                      prints the kubeconfig the way kubectl
#                                      1.35 to 1.37 were seen to (2026-12-06).
#
# When the kubectl version moves, re-check the shape of `config view -o json`
# against the imitation below and against KUBECONFIG_VET in the script: the
# top-level keys, the name/cluster, name/user and name/context entries, that an
# absent current-context, context cluster or context user is printed as "",
# and that a file with two entries of one name is still an error. Running
# selftest.sh with SELFTEST_KUBECTL=<the new kubectl> covers all but the last.
#
# Every value in cases/ is fake: hosts end in .invalid, and every
# credential-shaped field holds the literal FAKE. Keep it that way.
# ==============================================================================
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# A request the stub does not expect is a fault of the script or of the case.
# The script shows nothing kubectl prints, so it is also logged: selftest.sh
# fails a case whose log holds a stub-error line.
fail() {
  printf 'kubectl-stub: %s\n' "$*" >&2
  [ -z "${ADMIN_DASHBOARD_STUB_LOG:-}" ] || printf 'stub-error %s\n' "$*" >>"${ADMIN_DASHBOARD_STUB_LOG}"
  exit 64
}

name="${ADMIN_DASHBOARD_STUB_CASE:-}"
[[ "${name}" =~ ^[a-z0-9-]+$ ]] || fail "ADMIN_DASHBOARD_STUB_CASE must name a case of ${here}/cases"
canned="${here}/cases/${name}.json"
[ -r "${canned}" ] || fail "no canned file ${canned}"

log() { [ -z "${ADMIN_DASHBOARD_STUB_LOG:-}" ] || printf '%s\n' "$*" >>"${ADMIN_DASHBOARD_STUB_LOG}"; }

# The flags the script passes; the ones with a separate value are skipped with it.
kubeconfig="" ns="" raw="" server="" words=()
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig)   kubeconfig="${2:-}"; shift 2 ;;
    --raw)          raw="${2:-}"; shift 2 ;;
    -o)             shift 2 ;;
    --namespace=*)  ns="${1#*=}"; shift ;;
    --server=*)     server="${1#*=}"; shift ;;
    -*)             shift ;;
    *)              words+=("$1"); shift ;;
  esac
done

not_found() { printf 'Error from server (NotFound): %s "%s" not found\n' "$1" "$2" >&2; exit 1; }

# The pod read of a target cluster: answered from "<server host>/<namespace>".
if [ -n "${raw}" ]; then
  [ "${words[*]:-}" = get ] || fail "--raw with something other than get: ${words[*]:-}"
  [[ "${raw}" =~ ^/api/v1/namespaces/([a-z0-9-]+)/pods$ ]] || fail "unexpected raw path: ${raw}"
  ns="${BASH_REMATCH[1]}"
  [ -r "${kubeconfig}" ] || fail "get --raw without a readable --kubeconfig"
  [[ "${server}" =~ ^https://([^/:]+)(:[0-9]+)?$ ]] || fail "get --raw without --server=https://<host>: the script must pass the address it vetted"
  key="${BASH_REMATCH[1]}/${ns}"
  log "get pods ${key}"
  case "$(jq -r --arg k "${key}" '(.pods // {})[$k] | if type != "object" then "none" elif has("stderr") then "stderr" elif has("oversize") then "oversize" else "list" end' "${canned}")" in
    list)     jq --arg k "${key}" '.pods[$k]' "${canned}" ;;
    stderr)   jq -r --arg k "${key}" '.pods[$k].stderr' "${canned}" >&2; exit 1 ;;
    # A valid list of about 22 MB: an opening, blanks, a closing.
    oversize) printf '{"apiVersion":"v1","kind":"PodList","items":['; head -c 22000000 /dev/zero | tr '\0' ' '; printf ']}\n' ;;
    *)        fail "case ${name} has no canned pods for ${key}" ;;
  esac
  exit 0
fi

case "${words[0]:-} ${words[1]:-}" in
  "get kubernetesclusters.platform.railway.crossplane.io"|"get workloads.platform.railway.crossplane.io")
    kind="${words[1]%%.*}"
    log "get ${kind}"
    jq --arg k "${kind}" '{apiVersion: "v1", kind: "List", items: (.[$k] // [])}' "${canned}"
    ;;
  "get providerconfigs.kubernetes.m.crossplane.io")
    log "get providerconfig ${ns}/${words[2]:-}"
    jq -e --arg k "${ns}/${words[2]:-}" '(.providerconfigs // {})[$k] // empty' "${canned}" \
      || not_found providerconfigs.kubernetes.m.crossplane.io "${words[2]:-}"
    ;;
  "get secret")
    log "get secret ${ns}/${words[2]:-}"
    jq -e --arg k "${ns}/${words[2]:-}" '(.secrets // {})[$k] // empty
      | {apiVersion: "v1", kind: "Secret", type: "Opaque",
         data: map_values(if type == "string" then . else tojson end | @base64)}' "${canned}" \
      || not_found secrets "${words[2]:-}"
    ;;
  "config view")
    log "config view"
    [ -r "${kubeconfig}" ] || fail "config view without a readable --kubeconfig"
    if [ -n "${ADMIN_DASHBOARD_STUB_REAL_KUBECTL:-}" ]; then
      exec "${ADMIN_DASHBOARD_STUB_REAL_KUBECTL}" --kubeconfig "${kubeconfig}" config view -o json
    fi
    # As kubectl prints it: the structure kept, credentials replaced.
    jq 'def redact($k; $v): if type == "object" and has($k) then .[$k] = $v else . end;
        (.clusters[]?.cluster) |= redact("certificate-authority-data"; "DATA+OMITTED")
        | (.users[]?.user) |= (redact("client-certificate-data"; "DATA+OMITTED") | redact("client-key-data"; "DATA+OMITTED")
                               | redact("token"; "REDACTED") | redact("password"; "REDACTED"))' "${kubeconfig}" 2>/dev/null \
      || { printf 'error: error loading config file: not a kubeconfig\n' >&2; exit 1; }
    ;;
  "get pods")
    fail "the script must read pods with get --raw /api/v1/namespaces/<namespace>/pods, not with get pods"
    ;;
  *)
    fail "unexpected request: ${words[*]:-}"
    ;;
esac
