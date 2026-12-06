#!/usr/bin/env bash
# ==============================================================================
# Self-test of hack/admin-dashboard.sh: its failure and refusal paths.
#
#   hack/fixtures/admin-dashboard/selftest.sh
#
# Runs the script once per case against kubectl-stub.sh (canned answers from
# cases/<case>.json; no plane, no cluster, no connection) and checks what the
# page and the summary line say. Prints one line per case, `ok <case>` or
# `not ok <case>: <why>`, then how many cases it ran, and exits non-zero when
# any case failed. The cases are the files of cases/: each needs a function
# t_<case> below and each such function a file, or the self-test fails.
# `hack/native-cluster.sh verify` runs it as one check.
#
# For every case: the script must exit 0 (a cluster that cannot be read never
# ends the run), must leave nothing in the directory it keeps kubeconfigs in
# (XDG_RUNTIME_DIR is pointed at an empty directory to see that), and neither
# the page nor its output may contain FAKE, the marker every credential-shaped
# canned value carries (so also: nothing kubectl "printed" was forwarded), and
# the stub must have seen no request it does not expect (it logs those; a pod
# read in the old form or without the vetted --server is one).
# `get pods` in the expectations is the stub's log line for the raw pod read.
# The per-case expectations are in the functions below.
#
# SELFTEST_KUBECTL=<a real kubectl> makes the stub hand `config view`, which
# only parses a file, to that binary, so the kubeconfig allow-list is tested
# on what kubectl really prints; without it the stub imitates that output.
#
# Needs jq, like the script.
# ==============================================================================
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="${here}/../../admin-dashboard.sh"
stub="${here}/kubectl-stub.sh"

command -v jq >/dev/null 2>&1 || { printf 'selftest: jq is not installed; install jq and run again\n' >&2; exit 1; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/admin-dashboard-selftest.XXXXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

# Set by run_case for the expectations: the page, what the script printed, the
# stub's request log; WHY is the first expectation that failed.
PAGE="" OUT="" LOG="" WHY=""

why() { [ -n "${WHY}" ] || WHY="$*"; }
page_has()   { grep -qF -- "$1" "${PAGE}" || why "the page lacks: $1"; }
page_lacks() { ! grep -qF -- "$1" "${PAGE}" || why "the page holds: $1"; }
out_has()    { grep -qF -- "$1" "${OUT}" || why "the summary line lacks: $1"; }
# requests PATTERN N: exactly N logged requests start with PATTERN.
requests() {
  local n; n="$(grep -c -- "^$1" "${LOG}" || true)"
  [ "${n}" = "$2" ] || why "${n} requests '$1', expected $2"
}
# For a refused or unusable kubeconfig: no request may be made with it.
not_used() { requests 'get pods' 0; out_has '1 cluster could not be read, 0 pod lists could not be read)'; }

run_case() {
  local dir="${tmp}/$1" rc=0
  mkdir -p "${dir}/run"; chmod 700 "${dir}/run"
  PAGE="${dir}/index.html" OUT="${dir}/out.log" LOG="${dir}/requests.log" WHY=""
  : >"${LOG}"
  env -u ADMIN_DASHBOARD_FIXTURE_DIR -u ADMIN_DASHBOARD_REQUEST_TIMEOUT -u KUBECONFIG \
    XDG_RUNTIME_DIR="${dir}/run" KUBECTL="${stub}" \
    ADMIN_DASHBOARD_STUB_CASE="$1" ADMIN_DASHBOARD_STUB_LOG="${LOG}" \
    ADMIN_DASHBOARD_STUB_REAL_KUBECTL="${SELFTEST_KUBECTL:-}" \
    "${script}" --output "${PAGE}" >"${OUT}" 2>&1 || rc=$?
  [ "${rc}" = 0 ] || { why "the script exited ${rc}: $(tail -n 1 "${OUT}" | cut -c1-200)"; return 0; }
  [ -s "${PAGE}" ] || { why "no page was written"; return 0; }
  [ -z "$(ls -A "${dir}/run")" ] || why "a temporary directory was left behind"
  requests 'stub-error' 0
  ! grep -q 'FAKE' "${PAGE}" "${OUT}" || why "a canned credential or kubectl's own words reached the page or the output"
  page_has 'data-workload="fake-one"'
}

t_unauthorized() {
  page_has 'pods unavailable: the cluster refused the credentials (Unauthorized; the kubeconfig may have expired)'
  out_has '1 cluster could not be read, 0 pod lists could not be read)'
}
# Two namespaces on one cluster: the timeout is paid once, both cards say so.
t_timeout() {
  page_has 'pods unavailable: the cluster API did not answer within 10s'
  page_has 'data-workload="fake-two"'
  requests 'get pods' 1
  out_has '1 cluster could not be read, 0 pod lists could not be read)'
}
t_kubeconfig_exec() {
  page_has 'pods unavailable: refused: the kubeconfig has a user field outside the allow-list (token, client-certificate-data, client-key-data)'
  not_used
}
t_kubeconfig_ca_path() {
  page_has 'pods unavailable: refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)'
  not_used
}
t_kubeconfig_proxy_url() {
  page_has 'pods unavailable: refused: the kubeconfig has a cluster field outside the allow-list (server, certificate-authority-data, tls-server-name)'
  not_used
}
t_kubeconfig_http_server() {
  page_has 'pods unavailable: refused: the server of the kubeconfig is not an https:// address'
  not_used
}
# The Secret of another namespace is there and would work: it must not even be asked for.
t_secret_other_namespace() {
  # The reason ends in "Workload's namespace"; how the apostrophe is escaped depends on the jq version.
  page_has 'pods unavailable: refused: the kubeconfig Secret is outside the Workload'
  page_lacks 'fake-pod-of-another-tenant'
  requests 'get secret' 0
  requests 'config view' 0
  not_used
}
t_missing_key() {
  page_has 'pods unavailable: kubeconfig Secret tenant-a/fake-kubeconfig has no key kubeconfig'
  requests 'get secret tenant-a/fake-kubeconfig' 1
  not_used
}
t_oversize() {
  page_has 'pods unavailable: response too large'
  out_has '1 cluster could not be read, 0 pod lists could not be read)'
}
# Items that are no objects are dropped, fields of the wrong type become empty,
# and the page is written all the same; nothing but the shown fields is kept;
# control and format characters are gone from the pod name.
t_malformed_pods() {
  page_has 'data-pod="fake-pod-ok" data-status="Running"'
  page_has 'data-pod="fake-pod-bidi" data-status="Pending"'
  page_lacks 'pods unavailable'
  page_lacks 'must-not-be-kept'
  page_lacks 'fake-string-item'
  ! LC_ALL=C grep -q $'\xe2\x80\xae\|\xe2\x80\x8b\|\x07' "${PAGE}" || why "a control or format character reached the page"
  out_has ', 4 pods, 0 clusters could not be read, 0 pod lists could not be read)'
}
t_forbidden_sibling() {
  page_has 'pods unavailable: the credentials may not list pods (Forbidden)'
  page_has 'data-pod="fake-sibling-pod" data-status="Running"'
  requests 'get pods' 2
  out_has ', 1 pod, 0 clusters could not be read, 1 pod list could not be read)'
}
t_shared_namespace() {
  requests 'get pods' 1
  [ "$(grep -o 'data-pod="fake-shared-pod"' "${PAGE}" | wc -l)" = 2 ] || why "the shared pod is not on both cards"
  page_has 'This target namespace is shared with 1 Workload'
  out_has '2 workloads, 1 pod, 0 clusters could not be read, 0 pod lists could not be read)'
}
t_cluster_not_ready() {
  page_has 'cluster not ready yet'
  page_lacks 'pods unavailable'
  requests 'get secret' 0
  requests 'get pods' 0
  out_has '0 clusters could not be read, 0 pod lists could not be read)'
}

# The current context of the kubeconfig does not lead to one of its clusters
# and one of its users: refused before any request, whichever link is missing.
no_current_context() {
  page_has 'pods unavailable: refused: the kubeconfig has no current context that names one of its clusters and one of its users'
  requests 'config view' 1
  not_used
}
t_kubeconfig_no_current_context()      { no_current_context; }
t_kubeconfig_context_no_cluster()      { no_current_context; }
t_kubeconfig_context_missing_cluster() { no_current_context; }
t_kubeconfig_context_no_user()         { no_current_context; }

# The cases are the files of cases/; the expectations of case <a-b> are the
# function t_<a_b>. A file without a function, or a function without a file,
# fails the self-test: a case can neither be added without expectations nor
# drop out of the run unnoticed.
fails=0 ran=0
shopt -s nullglob
for f in "${here}"/cases/*.json; do
  c="$(basename "${f}" .json)"
  ran=$((ran+1))
  if ! declare -F "t_${c//-/_}" >/dev/null; then
    printf 'not ok %s: cases/%s.json has no expectations (no function t_%s in selftest.sh)\n' "${c}" "${c}" "${c//-/_}"
    fails=$((fails+1)); continue
  fi
  run_case "${c}"
  [ -n "${WHY}" ] || "t_${c//-/_}"
  if [ -z "${WHY}" ]; then printf 'ok %s\n' "${c}"
  else printf 'not ok %s: %s\n' "${c}" "${WHY}"; fails=$((fails+1)); fi
done
for t in $(compgen -A function t_); do
  c="${t#t_}"; c="${c//_/-}"
  [ -r "${here}/cases/${c}.json" ] && continue
  printf 'not ok %s: the function %s has no file cases/%s.json\n' "${c}" "${t}" "${c}"
  fails=$((fails+1))
done
[ "${ran}" -gt 0 ] || { printf 'not ok: no case file in %s/cases\n' "${here}"; fails=$((fails+1)); }
# The trap removes it; said here because "no temporary directory left" is part
# of what this test promises about itself too.
rm -rf "${tmp}"
if [ "${fails}" != 0 ]; then
  printf 'selftest: %s failed (%s cases run)\n' "${fails}" "${ran}" >&2; exit 1
fi
printf 'selftest: %s cases run, all ok\n' "${ran}"
