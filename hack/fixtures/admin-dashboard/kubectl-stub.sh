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
# A name with no entry gets kubectl's NotFound. The target cluster of a
# `get pods` is told from the server of the kubeconfig the script passes, so
# the canned kubeconfigs are JSON (which kubectl reads as well as YAML).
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
# Every value in cases/ is fake: hosts end in .invalid, and every
# credential-shaped field holds the literal FAKE. Keep it that way.
# ==============================================================================
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fail() { printf 'kubectl-stub: %s\n' "$*" >&2; exit 64; }

name="${ADMIN_DASHBOARD_STUB_CASE:-}"
[[ "${name}" =~ ^[a-z0-9-]+$ ]] || fail "ADMIN_DASHBOARD_STUB_CASE must name a case of ${here}/cases"
canned="${here}/cases/${name}.json"
[ -r "${canned}" ] || fail "no canned file ${canned}"

log() { [ -z "${ADMIN_DASHBOARD_STUB_LOG:-}" ] || printf '%s\n' "$*" >>"${ADMIN_DASHBOARD_STUB_LOG}"; }

# The flags the script passes; the ones with a separate value are skipped with it.
kubeconfig="" ns="" words=()
while [ $# -gt 0 ]; do
  case "$1" in
    --kubeconfig)   kubeconfig="${2:-}"; shift 2 ;;
    --cache-dir|-o) shift 2 ;;
    --namespace=*)  ns="${1#*=}"; shift ;;
    -*)             shift ;;
    *)              words+=("$1"); shift ;;
  esac
done

not_found() { printf 'Error from server (NotFound): %s "%s" not found\n' "$1" "$2" >&2; exit 1; }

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
    [ -r "${kubeconfig}" ] || fail "get pods without a readable --kubeconfig"
    host="$(jq -r '.clusters[0].cluster.server | sub("\\A[a-z]+://"; "") | sub(":[0-9]+\\z"; "")' "${kubeconfig}" 2>/dev/null)" \
      || fail "get pods with a kubeconfig that names no server"
    log "get pods ${host}/${ns}"
    key="${host}/${ns}"
    case "$(jq -r --arg k "${key}" '(.pods // {})[$k] | if type != "object" then "none" elif has("stderr") then "stderr" elif has("oversize") then "oversize" else "list" end' "${canned}")" in
      list)     jq --arg k "${key}" '.pods[$k]' "${canned}" ;;
      stderr)   jq -r --arg k "${key}" '.pods[$k].stderr' "${canned}" >&2; exit 1 ;;
      # A valid list of about 22 MB: an opening, blanks, a closing.
      oversize) printf '{"apiVersion":"v1","kind":"List","items":['; head -c 22000000 /dev/zero | tr '\0' ' '; printf ']}\n' ;;
      *)        fail "case ${name} has no canned pods for ${key}" ;;
    esac
    ;;
  *)
    fail "unexpected request: ${words[*]:-}"
    ;;
esac
