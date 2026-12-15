#!/usr/bin/env bash
# ==============================================================================
# Nodeless Crossplane control plane supervisor.
#
# Boots, in order, gating every step on the previous one being READY (not merely
# started):
#
#  0a. the plane's own keys        (with CONTROL_PLANE_PKI_KEY: unpacked from
#                                   pki.sealed into the run directory, and
#                                   sealed again when one changed; before etcd)
#   1. etcd                        (then a maintenance pass: defrag, snapshot)
#   2. kube-apiserver              (own end-to-end TLS on $CONTROL_PLANE_APISERVER_PORT)
#  2a. the one door                (applier RBAC and a ValidatingAdmissionPolicy:
#                                   KubernetesClusters and Workloads change only
#                                   through kubeconfig-applier; before any
#                                   controller; a failure warns, never fatal)
#   3. kube-controller-manager     (optional; the node-independent controllers in CONTROL_PLANE_CONTROLLERS)
#   4. CRDs                        (Crossplane core via `crossplane core init`,
#                                   plus the four providers' package/crds, CONTROL_PLANE_CRD_DIRS)
#   5. crossplane core start       (out-of-cluster, package manager set to External)
#   6. composition functions       (one process per CONTROL_PLANE_FUNCTIONS entry on loopback,
#                                   mTLS from Crossplane's root CA, then a paused
#                                   Function + FunctionRevision pointing at it)
#   7. provider-upjet-railway      (out-of-cluster, patched Terraform mirror)
#   8. provider-upjet-digitalocean (DigitalOcean credentials, then the Upjet
#                                   provider in Terraform CLI mode, same mirror)
#   9. provider-kubernetes         (Objects in the clusters the plane provisions)
#  10. provider-helm               (Releases in those clusters)
#  11. compositions                (the plane's own product API: XRDs and
#                                   Compositions from CONTROL_PLANE_COMPOSITIONS_DIR; last of
#                                   the components, and a failure warns instead of
#                                   stopping the boot)
#  12. admin dashboard             (optional: a page regenerated on a timer and a
#                                   web server for it on loopback, plus an
#                                   opt-in public listener with Basic auth;
#                                   neither its absence nor its death stops the
#                                   plane)
#
# There is no kubelet and no scheduler: nothing in this control plane runs Pods.
# Providers and composition functions are supervised processes, not Crossplane
# Packages, precisely because the package manager would create Deployments that
# could never be scheduled.
#
# Secrets are never baked into the image: $RAILWAY_TOKEN and $DIGITALOCEAN_TOKEN
# arrive as environment variables, are read once and removed from the
# environment before any component starts, and are written into a Secret +
# ProviderConfig each at boot. $CONTROL_PLANE_DASHBOARD_PASSWORD, the admin dashboard's
# opt-in public listener, is taken out the same way (main(), before any
# component starts) and moved into a mode 600 file just before the server
# starts (step 12).
#
# The same script drives the container image and the native (Docker-less) proof
# in hack/native-cluster.sh, so the flags proven there are the flags shipped.
# ==============================================================================
# Executed (the image's ENTRYPOINT, hack/native-cluster.sh up) or sourced: the
# harness sources this file in a subshell to call one function, such as
# one_door_apply, against its running plane without a restart. Sourcing only
# defines settings and functions: the shell options and the umask below are
# the executed script's, main runs only when executed (last line), and a bad
# setting returns from the source ($SETTING_ABORT) instead of exiting the
# caller's shell.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  # Everything this script writes is credential material or cluster state.
  umask 077
  SETTING_ABORT=exit
else
  SETTING_ABORT=return
fi

# ------------------------------------------------------------------------------
# Configuration (every value overridable from the environment)
# ------------------------------------------------------------------------------
CONTROL_PLANE_HOME="${CONTROL_PLANE_HOME:-/var/lib/control-plane}"
CONTROL_PLANE_BIN_DIR="${CONTROL_PLANE_BIN_DIR:-/usr/local/bin}"
CONTROL_PLANE_LOG_DIR="${CONTROL_PLANE_LOG_DIR:-${CONTROL_PLANE_HOME}/log}"
CONTROL_PLANE_RUN_DIR="${CONTROL_PLANE_RUN_DIR:-${CONTROL_PLANE_HOME}/run}"

# One state root on one volume. Everything that must survive a redeploy lives
# under it: etcd data AND the PKI (cluster CA, SA signing key, admin
# credentials). Keeping only etcd persistent, as Phase 1 did, meant every
# redeploy minted a new CA against old etcd state and invalidated every
# kubeconfig ever issued. Mount the platform volume here (Railway: set the
# service volume mount path to this directory; Dockerfile VOLUME is ignored).
CONTROL_PLANE_STATE_DIR="${CONTROL_PLANE_STATE_DIR:-${CONTROL_PLANE_HOME}/state}"
CONTROL_PLANE_PKI_DIR="${CONTROL_PLANE_PKI_DIR:-${CONTROL_PLANE_STATE_DIR}/pki}"
CONTROL_PLANE_ETCD_DATA_DIR="${CONTROL_PLANE_ETCD_DATA_DIR:-${CONTROL_PLANE_STATE_DIR}/etcd}"
# Refuse to start an older image on newer stored state (etcd and kube-apiserver
# do not support downgrade). Set to true to override once, knowingly; the stamp
# keeps its high-water mark, so every later boot of the older image needs it too.
CONTROL_PLANE_ALLOW_DOWNGRADE="${CONTROL_PLANE_ALLOW_DOWNGRADE:-false}"
# When true, refuse to boot if the state root is on the same filesystem as
# CONTROL_PLANE_HOME, i.e. no volume is mounted there. The image sets this; the native
# harness, which has no mount, leaves it unset and gets an informational line.
CONTROL_PLANE_REQUIRE_PERSISTENT="${CONTROL_PLANE_REQUIRE_PERSISTENT:-false}"
# The image starts as root so it can take ownership of a platform-mounted,
# root-owned volume, then re-execs itself as this uid:gid via su-exec before
# anything else runs. Nothing below this block ever runs as root unless
# CONTROL_PLANE_STAY_ROOT=true is set deliberately.
CONTROL_PLANE_RUN_UID="${CONTROL_PLANE_RUN_UID:-65532}"
CONTROL_PLANE_RUN_GID="${CONTROL_PLANE_RUN_GID:-${CONTROL_PLANE_RUN_UID}}"
CONTROL_PLANE_STAY_ROOT="${CONTROL_PLANE_STAY_ROOT:-false}"
# Force the recursive chown even when no mismatched file is found.
CONTROL_PLANE_FORCE_CHOWN="${CONTROL_PLANE_FORCE_CHOWN:-false}"

# ---- B3: encryption at rest, audit, credential lifetimes ---------------------
# Rationale and behaviour: docs/architecture/control-plane.md, "Secrets, audit
# and credential lifetimes". Only what each variable does is noted here.
# A traced shell (set -x, bash -x, SHELLOPTS=xtrace) prints every value it
# expands, so with a wrap key (CONTROL_PLANE_PKI_KEY, see below) set it is
# refused here, before the first line that expands any key, the encryption
# keys included, and again in take_pki_keys. pki_key_traced itself expands
# only the word "set", never a key.
pki_key_traced() {
  case "$-" in *x*) ;; *) return 1 ;; esac
  [ -n "${CONTROL_PLANE_PKI_KEY:+set}${CONTROL_PLANE_PKI_KEY_PREVIOUS:+set}" ]
}
if pki_key_traced; then
  printf '%s [control-plane] FATAL: plane keys: refusing to run traced (set -x) with CONTROL_PLANE_PKI_KEY set. Turn tracing off (set +x, bash without -x, no xtrace in SHELLOPTS) and start again\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >&2; "${SETTING_ABORT}" 1
fi
# Secretbox key for everything the API server stores in etcd, every resource
# type (32 random bytes, base64; openssl rand -base64 32). See prepare_encryption.
CONTROL_PLANE_ENCRYPTION_KEY="${CONTROL_PLANE_ENCRYPTION_KEY:-}"
# The key the data is currently under, when rotating to CONTROL_PLANE_ENCRYPTION_KEY.
CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS="${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS:-}"
# true (the image): refuse to boot without CONTROL_PLANE_ENCRYPTION_KEY; false: generate one under pki/.
CONTROL_PLANE_REQUIRE_EXTERNAL_KEY="${CONTROL_PLANE_REQUIRE_EXTERNAL_KEY:-false}"
# The rewrite of every stored object that a boot runs when the state root asks
# for one (finish_encryption). auto (the default): run it, and fail the boot
# when it cannot complete. skip is the recovery switch for a rewrite that keeps
# failing while the key is unchanged: that boot does not rewrite and records
# nothing, so the plane comes up and the cause can be removed; unset it
# afterwards and the next boot runs the rewrite. It is honoured only when the
# recorded key is the current one: refused at boot on a key rotation, ignored
# with a WARNING on a state root that has no key recorded (prepare_encryption).
# Anything else is refused at boot: a typo must not silently skip a rewrite,
# nor silently run one for someone trying to recover.
CONTROL_PLANE_ENCRYPTION_REWRITE="${CONTROL_PLANE_ENCRYPTION_REWRITE:-auto}"
case "${CONTROL_PLANE_ENCRYPTION_REWRITE}" in
  auto|skip) ;;
  *) printf '%s [control-plane] FATAL: CONTROL_PLANE_ENCRYPTION_REWRITE must be auto or skip (got "%s"); skip boots without the rewrite of the stored objects that the state root asks for\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CONTROL_PLANE_ENCRYPTION_REWRITE}" >&2; "${SETTING_ABORT}" 1 ;;
esac
# Wrap key for the plane's own keys (the CAs, the service account signing key,
# the serving and exported client certificates, the bearer token file): same
# format as CONTROL_PLANE_ENCRYPTION_KEY (32 random bytes, base64) and never
# the same value. Set: the keys are kept on the volume as one encrypted and
# authenticated file, pki.sealed, and unpacked under CONTROL_PLANE_RUN_DIR at
# boot. Unset: plain files under CONTROL_PLANE_PKI_DIR. See prepare_pki_store.
CONTROL_PLANE_PKI_KEY="${CONTROL_PLANE_PKI_KEY:-}"
# The key pki.sealed is currently under, when rotating to CONTROL_PLANE_PKI_KEY.
CONTROL_PLANE_PKI_KEY_PREVIOUS="${CONTROL_PLANE_PKI_KEY_PREVIOUS:-}"
# The way back. true, with the key set: pki.sealed is unpacked into
# CONTROL_PLANE_PKI_DIR as plain files and removed with its key record, and the
# plane runs on the plain files while it stays true (an image from before
# pki.sealed existed can then start on this state root). Anything but true or
# false is refused at boot: a typo must not silently unwrap, nor silently keep
# wrapping for someone on the way back.
CONTROL_PLANE_PKI_UNWRAP="${CONTROL_PLANE_PKI_UNWRAP:-false}"
case "${CONTROL_PLANE_PKI_UNWRAP}" in
  true|false) ;;
  *) printf '%s [control-plane] FATAL: CONTROL_PLANE_PKI_UNWRAP must be true or false (got "%s"); true unpacks pki.sealed back into plain files on the volume\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CONTROL_PLANE_PKI_UNWRAP}" >&2; "${SETTING_ABORT}" 1 ;;
esac
CONTROL_PLANE_AUDIT_ENABLED="${CONTROL_PLANE_AUDIT_ENABLED:-true}"
# "-" sends the audit log to the API server's stdout (CONTROL_PLANE_LOG_DIR/kube-apiserver.log).
CONTROL_PLANE_AUDIT_LOG_PATH="${CONTROL_PLANE_AUDIT_LOG_PATH:-${CONTROL_PLANE_LOG_DIR}/audit.log}"
CONTROL_PLANE_AUDIT_LOG_MAXSIZE_MB="${CONTROL_PLANE_AUDIT_LOG_MAXSIZE_MB:-20}"
CONTROL_PLANE_AUDIT_LOG_MAXBACKUP="${CONTROL_PLANE_AUDIT_LOG_MAXBACKUP:-3}"
CONTROL_PLANE_AUDIT_LOG_MAXAGE_DAYS="${CONTROL_PLANE_AUDIT_LOG_MAXAGE_DAYS:-7}"
# Lifetime of the admin certificate in the EXPORTED kubeconfig (renewed at boot past the midpoint).
CONTROL_PLANE_CLIENT_CERT_DAYS="${CONTROL_PLANE_CLIENT_CERT_DAYS:-90}"
# Lifetime of the certificates the in-container clients use; minted fresh every boot, never exported.
CONTROL_PLANE_INTERNAL_CERT_DAYS="${CONTROL_PLANE_INTERNAL_CERT_DAYS:-3650}"
CONTROL_PLANE_SERVING_CERT_DAYS="${CONTROL_PLANE_SERVING_CERT_DAYS:-365}"
# Static admin bearer token; false in the image (client certificates only).
CONTROL_PLANE_ADMIN_TOKEN_ENABLED="${CONTROL_PLANE_ADMIN_TOKEN_ENABLED:-true}"
CONTROL_PLANE_TLS_MIN_VERSION="${CONTROL_PLANE_TLS_MIN_VERSION:-VersionTLS12}"
for _v in CONTROL_PLANE_CLIENT_CERT_DAYS CONTROL_PLANE_INTERNAL_CERT_DAYS CONTROL_PLANE_SERVING_CERT_DAYS CONTROL_PLANE_AUDIT_LOG_MAXSIZE_MB CONTROL_PLANE_AUDIT_LOG_MAXBACKUP CONTROL_PLANE_AUDIT_LOG_MAXAGE_DAYS; do
  [[ "${!_v}" =~ ^[1-9][0-9]*$ ]] || { printf '%s [control-plane] FATAL: %s must be a positive integer (got "%s")\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_v" "${!_v}" >&2; "${SETTING_ABORT}" 1; }
done
unset _v
CONTROL_PLANE_KCM_PORT="${CONTROL_PLANE_KCM_PORT:-10257}"   # kube-controller-manager secure/health port, loopback only
CONTROL_PLANE_ETCD_CLIENT_PORT="${CONTROL_PLANE_ETCD_CLIENT_PORT:-2379}"
CONTROL_PLANE_ETCD_PEER_PORT="${CONTROL_PLANE_ETCD_PEER_PORT:-2380}"

# kube-apiserver serves its own TLS end to end. Railway HTTP domains terminate
# TLS at the edge, so this port is meant to sit behind a Railway *TCP* proxy.
CONTROL_PLANE_APISERVER_BIND_ADDRESS="${CONTROL_PLANE_APISERVER_BIND_ADDRESS:-0.0.0.0}"
CONTROL_PLANE_APISERVER_PORT="${CONTROL_PLANE_APISERVER_PORT:-6443}"
CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS="${CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS:-}"
CONTROL_PLANE_SERVICE_CLUSTER_IP_RANGE="${CONTROL_PLANE_SERVICE_CLUSTER_IP_RANGE:-10.96.0.0/24}"
# Comma-separated extra SANs for the serving cert. On Railway the TCP proxy
# hostname is added automatically (apply_railway_defaults); this is for any
# other name clients will use, e.g. a custom domain in front of the proxy.
CONTROL_PLANE_APISERVER_CERT_SANS="${CONTROL_PLANE_APISERVER_CERT_SANS:-}"
# Public URL clients outside the container should use. Defaults to the first
# extra SAN if one was given, otherwise to the advertise address. On Railway
# both this and the SAN default from the service's own TCP proxy
# (RAILWAY_TCP_PROXY_DOMAIN:RAILWAY_TCP_PROXY_PORT); see apply_railway_defaults.
CONTROL_PLANE_EXTERNAL_URL="${CONTROL_PLANE_EXTERNAL_URL:-}"

CONTROL_PLANE_CROSSPLANE_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system}"
CONTROL_PLANE_CROSSPLANE_METRICS_PORT="${CONTROL_PLANE_CROSSPLANE_METRICS_PORT:-8080}"
CONTROL_PLANE_CROSSPLANE_HEALTH_PORT="${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT:-8081}"
CONTROL_PLANE_CROSSPLANE_WEBHOOK_PORT="${CONTROL_PLANE_CROSSPLANE_WEBHOOK_PORT:-9443}"
# Webhooks are off by default: Crossplane's webhook configurations point at a
# Service, and with no Pods nothing ever populates that Service's EndpointSlice.
# (kube-apiserver resolves webhook Services itself, so a hand-written
# EndpointSlice aimed at this container's own IP would work -- but that is an
# unproven path, so it is opt-in.) Cost of leaving this off: the Usage/
# protection controllers and the Usage admission webhook do not run, so
# deletion-ordering protection is unavailable.
CONTROL_PLANE_ENABLE_WEBHOOKS="${CONTROL_PLANE_ENABLE_WEBHOOKS:-false}"
# The Kubernetes garbage collector is what deletes composed resources when an
# XR goes away. It lives in kube-controller-manager, so we run a stripped-down
# kube-controller-manager with only the node-independent controllers enabled.
CONTROL_PLANE_ENABLE_CONTROLLER_MANAGER="${CONTROL_PLANE_ENABLE_CONTROLLER_MANAGER:-true}"
# The persistentvolumeclaim-protection-controller removes the kubernetes.io/pvc-protection
# finalizer from a PVC that no Pod uses, which is every PVC on a nodeless plane.
# Without it a PVC applied here (the Workload hermes preset targeting the plane
# itself, as the harness does) can never be deleted and its namespace never
# finishes terminating (seen 2026-11-29). Needs no nodes.
CONTROL_PLANE_CONTROLLERS="${CONTROL_PLANE_CONTROLLERS:-garbagecollector,namespace,serviceaccount,serviceaccount-token,resourcequota,ttl-after-finished,persistentvolumeclaim-protection-controller}"

CONTROL_PLANE_PROVIDER_METRICS_PORT="${CONTROL_PLANE_PROVIDER_METRICS_PORT:-8090}"
CONTROL_PLANE_PROVIDER_ARGS="${CONTROL_PLANE_PROVIDER_ARGS:-}"
# The three Phase 3 providers (steps 8-10), loopback only like the functions:
# the only consumer of a metrics or health port is the supervisor's readiness
# probe in this same container.
CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT="${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT:-8091}"
CONTROL_PLANE_PROVIDER_DIGITALOCEAN_ARGS="${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_ARGS:-}"
CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT="${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT:-8092}"
CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT="${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT:-8093}"
CONTROL_PLANE_PROVIDER_KUBERNETES_ARGS="${CONTROL_PLANE_PROVIDER_KUBERNETES_ARGS:-}"
CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT="${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT:-8094}"
CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT="${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT:-8095}"
CONTROL_PLANE_PROVIDER_HELM_ARGS="${CONTROL_PLANE_PROVIDER_HELM_ARGS:-}"
# provider-helm v1.5.0 has no --certs-dir flag and registers its conversion
# webhook unconditionally, so its webhook server must start (see
# start_provider_helm). controller-runtime offers no host option through the
# provider's flags, so this one port binds on all interfaces; nothing routes to
# it (the CRDs' conversion stanza is stripped in apply_crd_dir). Kept off
# Crossplane's 9443 so CONTROL_PLANE_ENABLE_WEBHOOKS=true does not collide.
CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT="${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT:-9444}"

# Composition functions, space separated: each is a binary of that name under
# CONTROL_PLANE_BIN_DIR, started as its own supervised process (step 6) and registered as
# Function/<name> with FunctionRevision/<name>-local, so a Composition's
# pipeline refers to it by this name (functionRef.name). The package manager
# cannot run functions here (no Pods), hence processes, like the provider.
# Set to the empty string to disable functions: nothing is started or
# registered (hence "-" not ":-" below: unset means the default, empty means
# none). A name is a DNS label: it becomes an object name and the certificate CN.
CONTROL_PLANE_FUNCTIONS="${CONTROL_PLANE_FUNCTIONS-function-go-templating function-auto-ready}"
# The first listed function listens on 127.0.0.1:CONTROL_PLANE_FUNCTION_PORT_BASE, the
# next on the port after, in list order (function_port, step 6). Loopback
# only: the caller is Crossplane core in this same container.
CONTROL_PLANE_FUNCTION_PORT_BASE="${CONTROL_PLANE_FUNCTION_PORT_BASE:-9450}"
read -ra FUNCTION_NAMES <<< "${CONTROL_PLANE_FUNCTIONS}"
for _f in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
  [[ "${_f}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { printf '%s [control-plane] FATAL: CONTROL_PLANE_FUNCTIONS entry "%s" is not a DNS label (lower-case letters, digits and dashes)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_f}" >&2; "${SETTING_ABORT}" 1; }
  # The name is also the log file, the supervised-process name and the
  # GOMEMLIMIT component; it must not be one of the eight core processes.
  case "${_f}" in etcd|kube-apiserver|kube-controller-manager|crossplane|provider-upjet-railway|provider-upjet-digitalocean|provider-kubernetes|provider-helm)
    printf '%s [control-plane] FATAL: CONTROL_PLANE_FUNCTIONS entry "%s" is the name of a core component; rename the function binary\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_f}" >&2; "${SETTING_ABORT}" 1 ;;
  esac
done
unset _f
# Ports are positional, so a duplicate name would be two processes under one
# Function object; the second registration would silently win.
_dup="$(printf '%s\n' ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"} | sort | uniq -d | head -1 || true)"
[ -z "${_dup}" ] || { printf '%s [control-plane] FATAL: CONTROL_PLANE_FUNCTIONS lists "%s" more than once (got "%s")\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_dup}" "${CONTROL_PLANE_FUNCTIONS}" >&2; "${SETTING_ABORT}" 1; }
unset _dup
# ---- admin dashboard (step 12) -----------------------------------------------
# One static HTML page of the plane's clusters, workloads and their pods,
# rewritten every CONTROL_PLANE_DASHBOARD_INTERVAL seconds by CONTROL_PLANE_DASHBOARD_SCRIPT
# (hack/admin-dashboard.sh in the repository) and served by CONTROL_PLANE_DASHBOARD_BIN
# (cmd/dashboard) on 127.0.0.1:CONTROL_PLANE_DASHBOARD_PORT. That loopback listener is
# always on and is reached with a port forward into the container: the page has
# no login of its own, so it is never published directly, and the binary
# refuses any --listen address that is not loopback. CONTROL_PLANE_DASHBOARD_PUBLIC opts in
# to a second listener on CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT
# (0.0.0.0 in the image), published through a Railway domain with HTTP Basic auth (user admin, CONTROL_PLANE_DASHBOARD_PASSWORD) and
# TLS terminated at Railway's edge; with it off (the default), the dashboard is
# loopback only, as before. When it is true but the domain or the password is
# missing or wrong, only the public listener is off and the loopback one keeps
# serving (start_dashboard). true turns it on, false off; any other value also
# leaves the public listener off, with a WARNING, and the loopback listener is
# unaffected. It is an extra, not a component: a missing binary, script, jq or
# timeout, a bad value below, or the death of either process leaves the
# control plane running (start_dashboard).
CONTROL_PLANE_DASHBOARD="${CONTROL_PLANE_DASHBOARD:-true}"
CONTROL_PLANE_DASHBOARD_PORT="${CONTROL_PLANE_DASHBOARD_PORT:-8096}"
# true adds the second, public listener above; false (or any other value, said
# so once) leaves it off.
CONTROL_PLANE_DASHBOARD_PUBLIC="${CONTROL_PLANE_DASHBOARD_PUBLIC:-false}"
# The port the public listener binds and the port a Railway domain must
# target (railway domain --port ... --service ...). A port from 1024 to 65535,
# distinct from CONTROL_PLANE_DASHBOARD_PORT, from every PLANE_PORT_VARS entry and from
# the function port range (dashboard_public_problem); a bad one turns off the
# public listener alone, with a WARNING. Unused while
# CONTROL_PLANE_DASHBOARD_PUBLIC is false. No EXPOSE line is needed: a Railway domain
# targets the port inside the container.
CONTROL_PLANE_DASHBOARD_PUBLIC_PORT="${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT:-8097}"
# The address the public listener binds on, 0.0.0.0 or 127.0.0.1: 0.0.0.0 in the
# image, where Railway's edge is the only way in. The native harness sets
# 127.0.0.1 so an ordinary `up` on a shared dev host cannot expose the page to
# the local network; the public listener is still exercised end to end through
# loopback.
CONTROL_PLANE_DASHBOARD_PUBLIC_BIND="${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:-0.0.0.0}"
# The public listener's Basic auth password for user admin: 16 bytes at
# least, no control characters. It has no default here; it comes from
# CONTROL_PLANE_DASHBOARD_PASSWORD in the environment (a Railway service variable). It is
# never logged and never put on a command line: main() takes it out of the
# environment before any component starts, and start_dashboard moves it into a
# mode 600 file under the run dir and passes the server --password-file.
# Seconds between two runs of the script, 10 at least: one run reads the plane
# and every target cluster, each read bounded by the script's own timeout.
CONTROL_PLANE_DASHBOARD_INTERVAL="${CONTROL_PLANE_DASHBOARD_INTERVAL:-60}"
# Seconds one run of the script may take, 30 at least. The per-read timeout
# bounds each kubectl call, not their sum over many clusters, and not a read
# that hangs outside it; a run past this deadline is stopped (TERM, KILL 10 s
# later), the previous page stays and the loop goes on.
CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT="${CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT:-300}"
# Seconds, 1 to 3600: first restart delay of a dashboard process that died;
# doubles while the process keeps dying within ten minutes of its start,
# capped at 3600 (dashboard_revive). The native harness sets it low.
CONTROL_PLANE_DASHBOARD_RESTART_DELAY="${CONTROL_PLANE_DASHBOARD_RESTART_DELAY:-60}"
# Both live beside the other binaries in the image. The native harness points
# CONTROL_PLANE_BIN_DIR at its own directory: it either puts `dashboard` and
# `admin-dashboard.sh` there or sets these two, and without them (or without
# jq or GNU timeout on the host) the plane boots with the dashboard reported
# unavailable.
CONTROL_PLANE_DASHBOARD_BIN="${CONTROL_PLANE_DASHBOARD_BIN:-${CONTROL_PLANE_BIN_DIR}/dashboard}"
CONTROL_PLANE_DASHBOARD_SCRIPT="${CONTROL_PLANE_DASHBOARD_SCRIPT:-${CONTROL_PLANE_BIN_DIR}/admin-dashboard.sh}"
# The Group (certificate O) of the generator's read-only identity: the O of the
# dashboard-reader client certificate and the subject of the ClusterRoleBinding
# (dashboard_rbac_apply). Not a setting, on purpose: the KubernetesCluster
# Composition (cluster/compositions/kubernetescluster/composition-digitalocean.yaml)
# repeats the name literally in its RoleBinding, so a change here must change
# it there too. So does the subject of the ClusterRoleBinding in
# CONTROL_PLANE_MANIFESTS_DIR/dashboard-reader.yaml, which dashboard_rbac_apply
# checks for this name before applying it.
DASHBOARD_READER_GROUP="control-plane:dashboard-readers"
# The Group (certificate O) of the applier identity, the one door for
# KubernetesClusters and Workloads (one_door_apply). Not a setting, for the
# same reason: CONTROL_PLANE_MANIFESTS_DIR/applier.yaml binds it, and
# applier-guard.yaml, applier-publish.yaml and one-door.yaml name it in their
# expressions; one_door_apply checks each file for it before applying it.
APPLIER_GROUP="control-plane:appliers"

# Every port the plane itself listens on, by variable name: what the function
# port range below and the dashboard port (dashboard_config_problem) must stay
# clear of. A new CONTROL_PLANE_*_PORT goes in here.
PLANE_PORT_VARS="CONTROL_PLANE_APISERVER_PORT CONTROL_PLANE_ETCD_CLIENT_PORT CONTROL_PLANE_ETCD_PEER_PORT CONTROL_PLANE_KCM_PORT CONTROL_PLANE_CROSSPLANE_METRICS_PORT CONTROL_PLANE_CROSSPLANE_HEALTH_PORT CONTROL_PLANE_CROSSPLANE_WEBHOOK_PORT CONTROL_PLANE_PROVIDER_METRICS_PORT CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT"

[[ "${CONTROL_PLANE_FUNCTION_PORT_BASE}" =~ ^[1-9][0-9]*$ ]] && [ "${CONTROL_PLANE_FUNCTION_PORT_BASE}" -ge 1024 ] \
  && [ $(( CONTROL_PLANE_FUNCTION_PORT_BASE + ${#FUNCTION_NAMES[@]} )) -le 65536 ] \
  || { printf '%s [control-plane] FATAL: CONTROL_PLANE_FUNCTION_PORT_BASE must be a port from 1024 with room for %s function(s) below 65536 (got "%s")\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${#FUNCTION_NAMES[@]}" "${CONTROL_PLANE_FUNCTION_PORT_BASE}" >&2; "${SETTING_ABORT}" 1; }
# The function range must not include a port the plane itself listens on: a
# function that lost the race for, say, 8080 would die before readiness and
# fail the boot with a less direct message. Every CONTROL_PLANE_*_PORT above is defined
# by this point, which is why this block sits below them. The dashboard port
# is not in this list on purpose: a clash with it costs the dashboard, not the
# boot (dashboard_config_problem checks it against this range and the list).
if [ "${#FUNCTION_NAMES[@]}" -gt 0 ]; then
  _lo="${CONTROL_PLANE_FUNCTION_PORT_BASE}"; _hi=$(( CONTROL_PLANE_FUNCTION_PORT_BASE + ${#FUNCTION_NAMES[@]} - 1 ))
  for _v in ${PLANE_PORT_VARS}; do
    [[ "${!_v}" =~ ^[0-9]+$ ]] || continue   # a non-numeric port fails where it is used
    if [ "${!_v}" -ge "${_lo}" ] && [ "${!_v}" -le "${_hi}" ]; then
      printf '%s [control-plane] FATAL: the function port range 127.0.0.1:%s-%s (CONTROL_PLANE_FUNCTION_PORT_BASE=%s, one port per CONTROL_PLANE_FUNCTIONS entry) overlaps %s=%s; move CONTROL_PLANE_FUNCTION_PORT_BASE\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${_lo}" "${_hi}" "${CONTROL_PLANE_FUNCTION_PORT_BASE}" "${_v}" "${!_v}" >&2; "${SETTING_ABORT}" 1
    fi
  done
  unset _lo _hi _v
fi

# CRD source directories, colon separated: one per supervised provider (steps
# 7-10). The image ships all of them under CONTROL_PLANE_HOME/crds; the native proof
# points these at checkouts. Each dir is required (apply_crd_dir).
CONTROL_PLANE_CRD_DIRS="${CONTROL_PLANE_CRD_DIRS:-${CONTROL_PLANE_HOME}/crds/railway:${CONTROL_PLANE_HOME}/crds/digitalocean:${CONTROL_PLANE_HOME}/crds/kubernetes:${CONTROL_PLANE_HOME}/crds/helm}"
CONTROL_PLANE_CROSSPLANE_CRDS_DIR="${CONTROL_PLANE_CROSSPLANE_CRDS_DIR:-${CONTROL_PLANE_HOME}/crds/crossplane}"
CONTROL_PLANE_WEBHOOK_CONFIGS_DIR="${CONTROL_PLANE_WEBHOOK_CONFIGS_DIR:-${CONTROL_PLANE_HOME}/crds/webhookconfigurations}"
# The plane's own product API (group platform.railway.crossplane.io): XRDs and
# Compositions applied recursively from this dir once every provider is up
# (step 11, the last of the components, before the optional step 12, the admin
# dashboard; a failure there warns and does not stop the boot). Same idiom as CONTROL_PLANE_FUNCTIONS: unset means the default, the empty string
# disables the step.
CONTROL_PLANE_COMPOSITIONS_DIR="${CONTROL_PLANE_COMPOSITIONS_DIR-${CONTROL_PLANE_HOME}/compositions}"
# The supervisor's own manifests (cluster/images/control-plane/manifests in the
# repository): the applier RBAC and the one-door admission policy (step 2a,
# one_door_apply) and the dashboard reader's RBAC (step 12,
# dashboard_rbac_apply). The image copies them here; the native harness points
# this at the repository directory. Not optional, so unset and empty both mean
# the default; a missing file costs the door or the dashboard, with a WARNING,
# never the boot.
CONTROL_PLANE_MANIFESTS_DIR="${CONTROL_PLANE_MANIFESTS_DIR:-${CONTROL_PLANE_HOME}/manifests}"
# The one door (step 2a, one_door_apply): true applies a ValidatingAdmissionPolicy
# that refuses CREATE, UPDATE and DELETE of KubernetesClusters and Workloads
# except from the applier identity (kubeconfig-applier) and the plane's own
# in-container controllers. false is the recovery switch: the supervisor
# deletes the policy and its binding instead and says so in the UP banner.
# Anything else is refused at boot: a typo on a guard must not silently turn
# it off, nor silently leave it on for someone trying to recover.
CONTROL_PLANE_ONE_DOOR="${CONTROL_PLANE_ONE_DOOR:-true}"
case "${CONTROL_PLANE_ONE_DOOR}" in
  true|false) ;;
  *) printf '%s [control-plane] FATAL: CONTROL_PLANE_ONE_DOOR must be true or false (got "%s"); false removes the admission policy that guards KubernetesClusters and Workloads\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CONTROL_PLANE_ONE_DOOR}" >&2; "${SETTING_ABORT}" 1 ;;
esac

# Terraform wiring, mirroring cluster/images/provider-upjet-railway. One
# Terraform binary and one CLI config (the mirror's include = ["*/*"] covers
# both provider namespaces); each Upjet provider gets its own plugin cache and
# TMPDIR so their terraform processes never share a workspace tree.
TERRAFORM_VERSION="${TERRAFORM_VERSION:-1.5.7}"
TERRAFORM_PROVIDER_SOURCE="${TERRAFORM_PROVIDER_SOURCE:-terraform-community-providers/railway}"
TERRAFORM_PROVIDER_VERSION="${TERRAFORM_PROVIDER_VERSION:-0.6.2}"
TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE="${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE:-digitalocean/digitalocean}"
TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION="${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION:-2.79.0}"

# ---- B5: etcd quota, snapshots, memory ---------------------------------------
# Rationale and behaviour: docs/architecture/control-plane.md, "Capacity: etcd
# quota, snapshots and memory". Only what each variable does is noted here.
# etcd backend quota: "auto" (half the state-root filesystem, at most 2 GiB)
# or an integer number of bytes from 100 MiB to 8 GiB that must fit the volume.
CONTROL_PLANE_ETCD_QUOTA_BYTES="${CONTROL_PLANE_ETCD_QUOTA_BYTES:-auto}"
# Seconds between maintenance passes (defrag when fragmented, snapshot,
# prune), rounded up to the 5 s tick; 0 disables the periodic pass. SIGUSR1
# runs one now (at most once a minute). An alarm is polled for every 60 s
# regardless and triggers a recovery pass at most every 10 minutes.
CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL="${CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL:-21600}"
# Snapshots kept under CONTROL_PLANE_STATE_DIR/snapshots, newest first; 0 takes none.
CONTROL_PLANE_ETCD_SNAPSHOT_KEEP="${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP:-2}"
# Container memory limit in bytes from which each Go component's GOMEMLIMIT is
# derived. Empty: read the cgroup (v2 memory.max, then v1); no limit there
# means no GOMEMLIMIT. false in CONTROL_PLANE_GOMEMLIMIT_ENABLED sets none. The share of
# one component is overridden with CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME>, e.g.
# CONTROL_PLANE_GOMEMLIMIT_PCT_KUBE_APISERVER=50 (names upper-cased, dashes to underscores).
CONTROL_PLANE_MEMORY_LIMIT_BYTES="${CONTROL_PLANE_MEMORY_LIMIT_BYTES:-}"
CONTROL_PLANE_GOMEMLIMIT_ENABLED="${CONTROL_PLANE_GOMEMLIMIT_ENABLED:-true}"

CONTROL_PLANE_READY_TIMEOUT="${CONTROL_PLANE_READY_TIMEOUT:-180}"

KUBECONFIG_INTERNAL="${CONTROL_PLANE_HOME}/kubeconfig"
KUBECONFIG_EXTERNAL="${CONTROL_PLANE_HOME}/kubeconfig-external"
KUBECONFIG_EXTERNAL_TOKEN="${CONTROL_PLANE_HOME}/kubeconfig-external-token"
# The applier identity (step 2a): exported like kubeconfig-external, and the
# only external credential the one door lets change KubernetesClusters and
# Workloads.
KUBECONFIG_APPLIER="${CONTROL_PLANE_HOME}/kubeconfig-applier"
# The admin dashboard generator's read-only identity (step 12); never exported.
KUBECONFIG_DASHBOARD="${CONTROL_PLANE_HOME}/kubeconfig-dashboard"

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
log()  { printf '%s [control-plane] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
fail() { log "FATAL: $*"; exit 1; }

PIDS=()
NAMES=()

# Wait until a predicate succeeds, or die. This is the "READY, not merely
# started" gate: every boot step goes through here.
wait_ready() {
  local desc="$1" timeout="$2"; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  log "waiting for ${desc} (timeout ${timeout}s)"
  until "$@" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "---- last 60 lines of ${CONTROL_PLANE_LOG_DIR} ----"
      tail -n 60 "${CONTROL_PLANE_LOG_DIR}"/*.log >&2 2>/dev/null || true
      fail "${desc} did not become ready within ${timeout}s"
    fi
    sleep 1
  done
  log "READY: ${desc}"
}

start_bg() {
  local name="$1"; shift
  log "starting ${name}"
  # Own process group per component so shutdown can signal its children too.
  # Side effect in native mode: Ctrl-C on the terminal no longer reaches the
  # components directly; the supervisor's INT trap stops them. If the
  # supervisor itself is SIGKILLed they survive; `native-cluster.sh down` copes.
  if ! command -v setsid >/dev/null 2>&1 && [ -z "${_CP_WARNED_SETSID:-}" ]; then
    log "WARNING: setsid not found; children of ${name} will not be signalled on shutdown"
    _CP_WARNED_SETSID=1
  fi
  # B5: every component is a Go binary; give each a GOMEMLIMIT that is its
  # share of the container limit (gomemlimit_share), so the garbage collectors
  # back off before the kernel's OOM killer picks a victim.
  local -a prefix=()
  if [ "${CONTROL_PLANE_GOMEMLIMIT_ENABLED}" = "true" ] && [ -n "${MEMORY_LIMIT_BYTES}" ]; then
    local share; share="$(gomemlimit_share "${name}")"
    [ "${share}" -eq 0 ] || prefix=(env "GOMEMLIMIT=$(( MEMORY_LIMIT_BYTES * share / 100 / 1048576 ))MiB")
  fi
  if command -v setsid >/dev/null 2>&1; then
    setsid ${prefix[@]+"${prefix[@]}"} "$@" >>"${CONTROL_PLANE_LOG_DIR}/${name}.log" 2>&1 &
  else
    ${prefix[@]+"${prefix[@]}"} "$@" >>"${CONTROL_PLANE_LOG_DIR}/${name}.log" 2>&1 &
  fi
  local pid=$!
  PIDS+=("$pid")
  NAMES+=("$name")
  log "${name} pid=${pid} log=${CONTROL_PLANE_LOG_DIR}/${name}.log"
}

# Stop in reverse start order, one component at a time: TERM the process group
# (so terraform grandchildren forked by the provider go too), give it
# CONTROL_PLANE_SHUTDOWN_TIMEOUT seconds, then KILL. Observed without this: kube-apiserver
# outlived the supervisor by a quarter of an hour after a failed boot.
# The budget is per component, so the worst case is COMPONENT_COUNT x
# CONTROL_PLANE_SHUTDOWN_TIMEOUT: the eight core processes (etcd, kube-apiserver,
# kube-controller-manager, crossplane and the four providers) plus one per
# composition function in CONTROL_PLANE_FUNCTIONS (10 x 10 s = 100 s with the default
# two). Keep the platform's drain window (Railway:
# RAILWAY_DEPLOYMENT_DRAINING_SECONDS) above that; apply_railway_defaults warns
# when it is not. A clean stop of the original five core processes took 7 s in
# testing; a function stops at once; the three Phase 3 providers are not yet
# measured. The two admin dashboard processes (step 12) are stopped here like
# the rest, first because they started last, but are not in COMPONENT_COUNT:
# a web server with nothing to flush and a bash loop whose TERM trap only
# passes the signal to the run in flight and exits; neither lingers. That
# they stop at once is by construction, not yet measured. What the TERM did
# not reach of either is KILLed right after, without waiting (dashboard_sweep,
# see the loop below). The generator's work
# directory is removed after the last component has stopped
# (dashboard_work_sweep all): one guarded rm -rf whose result is ignored. The
# public listener's password file (step 12) goes in the same place, one guarded
# rm -f, so a shutdown never leaves it behind on the ephemeral run dir.
CONTROL_PLANE_SHUTDOWN_TIMEOUT="${CONTROL_PLANE_SHUTDOWN_TIMEOUT:-10}"
[[ "${CONTROL_PLANE_SHUTDOWN_TIMEOUT}" =~ ^[0-9]+$ ]] || CONTROL_PLANE_SHUTDOWN_TIMEOUT=10
COMPONENT_COUNT=$(( 8 + ${#FUNCTION_NAMES[@]} ))
shutdown() {
  local rc=$?
  trap - EXIT TERM INT
  log "shutting down"
  local i pid t dash
  # A maintenance pass in flight (background subshell plus its etcdctl) goes
  # first; etcd is about to stop under it anyway.
  if [ -n "${MAINT_PID:-}" ] && kill -0 "${MAINT_PID}" 2>/dev/null; then
    pkill -TERM -P "${MAINT_PID}" 2>/dev/null || true
    kill -TERM "${MAINT_PID}" 2>/dev/null || true
  fi
  # A rewrite in flight (finish_encryption): its background jobs are not
  # components, so nothing below would stop them. No waiting, every failure
  # ignored; the function exists only once the script has been read that far.
  if declare -F encryption_jobs_stop >/dev/null 2>&1; then encryption_jobs_stop || true; fi
  for (( i=${#PIDS[@]}-1; i>=0; i-- )); do
    pid="${PIDS[$i]}"
    # A dashboard slot (step 12) gets one more thing than a component: once
    # its process is gone, whatever is left of its group and session is KILLed
    # (dashboard_sweep). The generator's run sits under `timeout`, in a group
    # of its own that the TERM below does not reach when the generator was
    # KILLed (found dead here, before dashboard_revive saw it) or was between
    # starting the run and noting its pid. No waiting is added and every
    # failure is ignored; the functions exist only once the script has been
    # read that far, and an emptied slot is refused by dashboard_sweep itself.
    dash=0
    if declare -F dashboard_kind >/dev/null 2>&1 && declare -F dashboard_sweep >/dev/null 2>&1 \
       && dashboard_kind "$i" >/dev/null 2>&1; then dash=1; fi
    if ! kill -0 "$pid" 2>/dev/null; then
      [ "${dash}" -eq 0 ] || dashboard_sweep "$pid" "${NAMES[$i]:-}" || true
      continue
    fi
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for (( t=0; t<CONTROL_PLANE_SHUTDOWN_TIMEOUT; t++ )); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      log "${NAMES[$i]} (pid $pid) ignored TERM for ${CONTROL_PLANE_SHUTDOWN_TIMEOUT}s -- killing"
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
    [ "${dash}" -eq 0 ] || dashboard_sweep "$pid" "${NAMES[$i]:-}" || true
  done
  # The dashboard generator's work directory (step 12), once nothing of ours
  # runs any more. The function exists only once the script has been read that
  # far, and it checks the path itself; its result is ignored.
  if declare -F dashboard_work_sweep >/dev/null 2>&1; then dashboard_work_sweep all || true; fi
  # The public listener's password file (step 12), if one was written. One
  # guarded rm of a path built from a variable set at startup; it must not fail
  # or delay the shutdown.
  if [ -n "${DASHBOARD_DIR:-}" ]; then rm -f -- "${DASHBOARD_DIR}/dashboard.password" 2>/dev/null || true; fi
  # The working copy of the plane's keys, when they are stored wrapped (step
  # 0a), once nothing reads it any more: pki.sealed on the volume is what the
  # next boot starts from. The function exists only once the script has been
  # read that far, checks each path itself and never fails; a plane on plain
  # files has nothing there to remove.
  if declare -F pki_work_sweep >/dev/null 2>&1; then pki_work_sweep || true; fi
  exit "$rc"
}

kc() { "${CONTROL_PLANE_BIN_DIR}/kubectl" --kubeconfig "${KUBECONFIG_INTERNAL}" "$@"; }

# kc_retry WHAT ARGS...: kc ARGS, tried 3 times 5 s apart with a 30 s request
# timeout each, so an API server that is briefly unready right after the boot
# (an aggregated API still coming up, a transient refusal) does not cost the
# step; a stuck API server holds the caller up by at most about 100 s. Used by
# the steps that apply the supervisor's own manifests (one_door_apply,
# dashboard_rbac_apply). kubectl's diagnostics go to the log; stdout is
# dropped. Returns 1 after the last failure.
kc_retry() {
  local what="$1" attempt attempts=3 delay=5; shift
  for attempt in $(seq 1 "${attempts}"); do
    kc "$@" --request-timeout=30s >/dev/null && return 0
    log "${what} failed (attempt ${attempt} of ${attempts}; kubectl's diagnostics above)"
    [ "${attempt}" -lt "${attempts}" ] && sleep "${delay}"
  done
  return 1
}

# manifest_names_group FILE HOW GROUPVAR WHO: FILE, one of the supervisor's own
# manifests (CONTROL_PLANE_MANIFESTS_DIR), is readable and names the Group held
# in the variable GROUPVAR, the O of the certificate it is meant for. HOW is
# "binds" (a subject line "  name: <group>", in RBAC) or "names" (the quoted
# '<group>' in a policy's CEL expression). "names" reads only the lines that
# are not YAML comments (a line whose first non-blank character is # is
# skipped): every one of these files explains the Group in its header, and a
# header that mentions it must not stand in for an expression that does not.
# The "names" check is lexical, not structural: a trailing comment on an
# expression line, or the quoted group inside a message string, still counts;
# it guards against a mis-edited file, not an attacker.
# The match is a fixed string, never a pattern. Read in the shell rather than
# with grep -v piped into grep -q, whose early exit would fail the pipeline
# under pipefail. A file that does not name the group would bind or admit
# nobody, so the caller refuses to apply it; the WARNING is logged here,
# prefixed with WHO, and the caller keeps its own status.
manifest_names_group() {
  local file="$1" how="$2" var="$3" who="$4" group="${!3}" found=1 line body
  if [ ! -r "${file}" ]; then
    log "WARNING: ${who}: ${file} is missing or unreadable; ship cluster/images/control-plane/manifests in the image or point CONTROL_PLANE_MANIFESTS_DIR at it"
    return 1
  fi
  case "${how}" in
    binds) grep -qxF "  name: ${group}" "${file}" || found=0 ;;
    names)
      found=0
      # The || keeps a last line without a newline.
      while IFS= read -r line || [ -n "${line}" ]; do
        # body is the line without its leading blanks.
        body="${line#"${line%%[![:space:]]*}"}"
        case "${body}" in
          "#"*) continue ;;
          *"'${group}'"*) found=1; break ;;
        esac
      done < "${file}"
      ;;
    *) found=0 ;;
  esac
  [ "${found}" -eq 1 ] && return 0
  log "WARNING: ${who}: ${file} does not ${how%s} Group ${group} (${var}, the O of the certificate it is meant for); make the file and ${var} match"
  return 1
}

# crossplane_namespace_literal WHO WHAT: 0 when CONTROL_PLANE_CROSSPLANE_NAMESPACE is
# crossplane-system. Two guards name that namespace literally, so a plane
# whose namespace was moved would have them protect the wrong one: the
# KubernetesCluster Composition's Secret-grant guard (dashboard_rbac_apply)
# and applier-guard.yaml (one_door_apply). Otherwise a WARNING that names the
# setting, prefixed with WHO and completed by WHAT ("..., not
# crossplane-system, which WHAT"), and 1.
crossplane_namespace_literal() {
  [ "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" = "crossplane-system" ] && return 0
  log "WARNING: $1: CONTROL_PLANE_CROSSPLANE_NAMESPACE is ${CONTROL_PLANE_CROSSPLANE_NAMESPACE}, not crossplane-system, which $2; set it back to crossplane-system (or unset it)"
  return 1
}

# ------------------------------------------------------------------------------
# Step -2: root only long enough to own the volume (B2)
#
# Railway mounts volumes root-owned. A container that starts unprivileged can
# never fix that, so the image starts as root, chowns the state root and the
# ephemeral dirs to CONTROL_PLANE_RUN_UID, and re-execs this same script as that uid with
# the same arguments and environment. The whole control plane then runs
# unprivileged. The chown is recursive only for a tree in which some inode is
# not owned by the target uid:gid (an interim root-run deployment leaves
# root-owned pki/ and etcd/ behind); a healthy tree costs one short find.
# ------------------------------------------------------------------------------
# Layout guard, shared by the root phase (so nothing is chowned recursively on
# a misconfigured path) and prepare_state_dir.
check_layout() {
  case "${CONTROL_PLANE_STATE_DIR%/}" in
    ""|"/") fail "CONTROL_PLANE_STATE_DIR must be a real directory, not '${CONTROL_PLANE_STATE_DIR}'" ;;
    "${CONTROL_PLANE_HOME%/}") fail "CONTROL_PLANE_STATE_DIR must not equal CONTROL_PLANE_HOME (${CONTROL_PLANE_HOME}); mount the volume at a subdirectory such as ${CONTROL_PLANE_HOME}/state" ;;
  esac
  local d
  for d in "${CONTROL_PLANE_LOG_DIR}" "${CONTROL_PLANE_RUN_DIR}" "${CONTROL_PLANE_HOME}/cache"; do
    case "${d%/}/" in "${CONTROL_PLANE_STATE_DIR%/}/"*) fail "CONTROL_PLANE_STATE_DIR (${CONTROL_PLANE_STATE_DIR}) must not contain ephemeral dir ${d}" ;; esac
  done
}

# safe_root_path DIR: refuse to run root-time mkdir/chown on anything that is
# not a plain data directory: /, a system tree, or anything holding CONTROL_PLANE_BIN_DIR.
safe_root_path() {
  local d r b
  d="$1"; r="$(readlink -f "$d" 2>/dev/null || printf '%s' "$d")"; b="$(readlink -f "${CONTROL_PLANE_BIN_DIR}" 2>/dev/null || printf '%s' "${CONTROL_PLANE_BIN_DIR}")"
  case "${r}" in
    ""|/|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/etc|/etc/*|/lib|/lib/*|/lib64|/lib64/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/boot|/boot/*|/root|/root/*)
      fail "refusing to take ownership of ${d} (resolves to '${r}'); CONTROL_PLANE_STATE_DIR/CONTROL_PLANE_HOME/CONTROL_PLANE_LOG_DIR/CONTROL_PLANE_RUN_DIR must be plain data directories" ;;
  esac
  case "${b}/" in "${r%/}/"*) fail "refusing to take ownership of ${d}: it contains CONTROL_PLANE_BIN_DIR (${CONTROL_PLANE_BIN_DIR})" ;; esac
}

# own_tree DIR: chown -R DIR to CONTROL_PLANE_RUN_UID:CONTROL_PLANE_RUN_GID if any inode in it (on
# the same filesystem) has a different owner or group, or if CONTROL_PLANE_FORCE_CHOWN.
# A healthy tree costs one short find; a tree left root-owned by an earlier
# root-run boot gets fixed wholesale. -xdev keeps a chown of CONTROL_PLANE_HOME from
# descending into the state volume mounted under it (that one is done on its own).
own_tree() {
  local d="$1"
  [ -d "$d" ] || return 0
  if [ "${CONTROL_PLANE_FORCE_CHOWN}" = "true" ] \
     || find "$d" -xdev \( ! -user "${CONTROL_PLANE_RUN_UID}" -o ! -group "${CONTROL_PLANE_RUN_GID}" \) -print -quit 2>/dev/null | grep -q .; then
    log "chown -R ${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID} $d"
    chown -hR "${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID}" "$d"   # -h: never follow a symlink operand
  fi
}

drop_privileges_if_root() {
  [ "$(id -u)" = "0" ] || return 0
  if [ "${CONTROL_PLANE_STAY_ROOT}" = "true" ]; then
    log "WARNING: CONTROL_PLANE_STAY_ROOT=true: everything, the internet-facing API server included, runs as root"
    return 0
  fi
  # System tools first while we are root; the harness prepends its own bin dir.
  PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"
  [ -z "${CONTROL_PLANE_PRIVS_DROPPED:-}" ] \
    || fail "still uid 0 after dropping privileges to ${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID}; refusing to loop. Set CONTROL_PLANE_STAY_ROOT=true only if you accept running as root"
  [[ "${CONTROL_PLANE_RUN_UID}" =~ ^[0-9]+$ ]] && [[ "${CONTROL_PLANE_RUN_GID}" =~ ^[0-9]+$ ]] \
    || fail "CONTROL_PLANE_RUN_UID and CONTROL_PLANE_RUN_GID must be numeric (got '${CONTROL_PLANE_RUN_UID}' / '${CONTROL_PLANE_RUN_GID}')"
  { [ "${CONTROL_PLANE_RUN_UID}" != "0" ] && [ "${CONTROL_PLANE_RUN_GID}" != "0" ]; } \
    || fail "CONTROL_PLANE_RUN_UID/CONTROL_PLANE_RUN_GID=0 would keep root privileges; set CONTROL_PLANE_STAY_ROOT=true if that is really what you want"
  command -v su-exec >/dev/null 2>&1 \
    || fail "running as root but su-exec is not installed (apk add su-exec); set CONTROL_PLANE_STAY_ROOT=true only if you accept running everything as root"
  check_layout
  log "started as root: taking ownership for ${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID}, then dropping privileges"
  # Create only what the unprivileged process could not create itself (the
  # mount and its parents); main() makes the ephemeral dirs after the drop.
  local d
  for d in "${CONTROL_PLANE_STATE_DIR}" "${CONTROL_PLANE_HOME}" "${CONTROL_PLANE_LOG_DIR}" "${CONTROL_PLANE_RUN_DIR}"; do
    safe_root_path "$d"
  done
  for d in "${CONTROL_PLANE_STATE_DIR}" "${CONTROL_PLANE_HOME}" "${CONTROL_PLANE_LOG_DIR}" "${CONTROL_PLANE_RUN_DIR}"; do
    mkdir -p "$d"
  done
  own_tree "${CONTROL_PLANE_STATE_DIR}"
  own_tree "${CONTROL_PLANE_HOME}"
  own_tree "${CONTROL_PLANE_LOG_DIR}"
  own_tree "${CONTROL_PLANE_RUN_DIR}"
  local self; self="$(readlink -f "${BASH_SOURCE[0]}")"
  exec su-exec "${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID}" env HOME="${CONTROL_PLANE_HOME}" CONTROL_PLANE_PRIVS_DROPPED=1 "${self}" "$@"
}

# ------------------------------------------------------------------------------
# Step -1a: Railway platform defaults (before the state root is checked)
#
# What the platform tells the service about itself. The TCP proxy in
# front of the API server is known through RAILWAY_TCP_PROXY_DOMAIN and
# RAILWAY_TCP_PROXY_PORT: the proxy hostname is a platform fact, so it always
# joins the serving certificate's SANs, and unless CONTROL_PLANE_EXTERNAL_URL is set the
# exported kubeconfig points at domain:port. A template deploy then needs no
# networking variables at all. The rest are checks against the mistakes a
# deploy can make: the volume somewhere other than the state root (reported
# here with the fix, before prepare_state_dir fails on it), and a drain window
# shorter than the shutdown. Railway-specific on purpose and kept small.
# ------------------------------------------------------------------------------
apply_railway_defaults() {
  [ -n "${RAILWAY_SERVICE_ID:-}" ] || return 0     # not on Railway
  local dom="${RAILWAY_TCP_PROXY_DOMAIN:-}" port="${RAILWAY_TCP_PROXY_PORT:-}"
  # The hostname goes into the certificate's SAN list and the kubeconfig; a
  # value that is not a plain hostname is refused rather than interpolated.
  if [ -n "${dom}" ] && ! [[ "${dom}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]; then
    fail "RAILWAY_TCP_PROXY_DOMAIN is not a hostname: '${dom}'"
  fi
  if [ -n "${dom}" ]; then
    if ! printf ',%s,' "${CONTROL_PLANE_APISERVER_CERT_SANS//[[:space:]]/}" | grep -qF ",${dom},"; then
      CONTROL_PLANE_APISERVER_CERT_SANS="${CONTROL_PLANE_APISERVER_CERT_SANS:+${CONTROL_PLANE_APISERVER_CERT_SANS},}${dom}"
      log "Railway TCP proxy ${dom} added to the serving certificate SANs"
    fi
    if [ -n "${CONTROL_PLANE_EXTERNAL_URL}" ]; then
      :   # an explicit URL wins
    elif [[ "${port}" =~ ^[0-9]+$ ]] && [ "${port}" -ge 1 ] && [ "${port}" -le 65535 ]; then
      CONTROL_PLANE_EXTERNAL_URL="https://${dom}:${port}"
      log "external URL defaults to ${CONTROL_PLANE_EXTERNAL_URL} (Railway TCP proxy)"
    else
      log "WARNING: RAILWAY_TCP_PROXY_PORT is '${port}', not a port; the exported kubeconfig will carry the API server's own port, which is wrong behind the proxy. Set CONTROL_PLANE_EXTERNAL_URL"
    fi
  else
    log "WARNING: this Railway service has no TCP proxy (RAILWAY_TCP_PROXY_DOMAIN unset); the API server is unreachable from outside until one exists on port ${CONTROL_PLANE_APISERVER_PORT}, and the serving certificate is reissued with its hostname on the boot after that"
  fi
  # The state root must be on the volume: equal to the mount path or under it.
  local mp="${RAILWAY_VOLUME_MOUNT_PATH:-}"
  if [ -n "${mp}" ]; then
    case "${CONTROL_PLANE_STATE_DIR%/}/" in
      "${mp%/}/"*) ;;
      *) log "WARNING: the Railway volume is mounted at ${mp} but CONTROL_PLANE_STATE_DIR is ${CONTROL_PLANE_STATE_DIR}; mount the volume at ${CONTROL_PLANE_STATE_DIR} (or set CONTROL_PLANE_STATE_DIR=${mp}). The persistence check below will fail" ;;
    esac
  fi
  local drain="${RAILWAY_DEPLOYMENT_DRAINING_SECONDS:-0}" need=$(( CONTROL_PLANE_SHUTDOWN_TIMEOUT * COMPONENT_COUNT ))
  [[ "${drain}" =~ ^[0-9]+$ ]] || drain=0
  [ "${drain}" -ge "${need}" ] \
    || log "WARNING: RAILWAY_DEPLOYMENT_DRAINING_SECONDS is ${drain} (Railway's default is 0); ${need} is recommended so a redeploy lets every component stop before SIGKILL (a clean stop takes about 10 s, the worst case ${COMPONENT_COUNT} components x CONTROL_PLANE_SHUTDOWN_TIMEOUT ${CONTROL_PLANE_SHUTDOWN_TIMEOUT} s)"
}

# ------------------------------------------------------------------------------
# Step -1: the state root
#
# Create or adopt $CONTROL_PLANE_STATE_DIR, refuse to run if it is not writable, warn if
# the PKI or etcd directories were pointed somewhere else, and keep a VERSION
# stamp so an accidental rollback of the image onto newer stored state fails
# before etcd or the API server get a chance to corrupt it.
# ------------------------------------------------------------------------------
# stamp_read FILE -> contents or ""; stamp_write FILE VALUE: atomic. Used by the
# VERSION, ENCRYPTION, ENCRYPTION_SCOPE and PKI_KEY stamps in the state root.
stamp_read()  { [ -f "$1" ] && cat "$1" || true; }
stamp_write() { printf '%s' "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"; }

component_versions() {
  printf 'etcd=%s\n' "$("${CONTROL_PLANE_BIN_DIR}/etcd" --version 2>/dev/null | awk '/etcd Version/{print $3; exit}')"
  printf 'kubernetes=%s\n' "$("${CONTROL_PLANE_BIN_DIR}/kube-apiserver" --version 2>/dev/null | awk 'NR==1{print $2}')"
}

# kv "<multi-line k=v text>" key  -> value
kv() { printf '%s\n' "$1" | awk -F= -v k="$2" '$1==k{print $2; exit}'; }

# Pre-release suffixes (v1.35.8-rc.1) sort AFTER the release in sort -V, so
# compare the numeric core only; rc -> GA is then not a downgrade.
version_core() { local v="${1%%-*}"; printf '%s' "${v%%+*}"; }
# version_lt A B -> true when A sorts strictly before B
version_lt() {
  local a b; a="$(version_core "$1")"; b="$(version_core "$2")"
  [ "$a" != "$b" ] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -1)" = "$a" ]
}
minor_of() { local v; v="$(version_core "$1")"; v="${v#v}"; printf '%s' "${v#*.}" | cut -d. -f1; }

prepare_state_dir() {
  check_layout
  local d

  mkdir -p "${CONTROL_PLANE_STATE_DIR}" 2>/dev/null || true
  [ -d "${CONTROL_PLANE_STATE_DIR}" ] || fail "state dir ${CONTROL_PLANE_STATE_DIR} does not exist and cannot be created"
  [ -w "${CONTROL_PLANE_STATE_DIR}" ] || fail "state dir ${CONTROL_PLANE_STATE_DIR} is not writable by uid $(id -u) (root-owned mount? see Step -2: start as root and the supervisor chowns it)"
  chmod 700 "${CONTROL_PLANE_STATE_DIR}" 2>/dev/null || true
  [ "$(stat -c %a "${CONTROL_PLANE_STATE_DIR}")" = "700" ] || fail "state dir ${CONTROL_PLANE_STATE_DIR} is mode $(stat -c %a "${CONTROL_PLANE_STATE_DIR}"), not 700, and chmod failed (owner uid $(stat -c %u "${CONTROL_PLANE_STATE_DIR}"), we are $(id -u))"
  mkdir -p "${CONTROL_PLANE_PKI_DIR}" "${CONTROL_PLANE_ETCD_DATA_DIR}"
  for d in "${CONTROL_PLANE_PKI_DIR}" "${CONTROL_PLANE_ETCD_DATA_DIR}"; do
    [ -w "$d" ] || fail "$d is not writable by uid $(id -u)"
  done
  # Re-tighten modes on state created by an earlier boot with a looser umask.
  chmod -R go-rwx "${CONTROL_PLANE_PKI_DIR}" "${CONTROL_PLANE_ETCD_DATA_DIR}" 2>/dev/null || true

  # Is anything actually mounted here? If the state root shares a filesystem
  # with CONTROL_PLANE_HOME it is on the ephemeral layer and B1 is back. The image sets
  # CONTROL_PLANE_REQUIRE_PERSISTENT=true so a forgotten volume fails the boot.
  local dev_state dev_home dev_pki dev_etcd
  dev_state="$(stat -c %d "${CONTROL_PLANE_STATE_DIR}")"; dev_home="$(stat -c %d "${CONTROL_PLANE_HOME}")"
  if [ "${dev_state}" = "${dev_home}" ]; then
    if [ "${CONTROL_PLANE_REQUIRE_PERSISTENT}" = "true" ]; then
      fail "${CONTROL_PLANE_STATE_DIR} is on the same filesystem as ${CONTROL_PLANE_HOME}: no volume is mounted there, so state would not survive a redeploy. Mount the service volume at ${CONTROL_PLANE_STATE_DIR}, or set CONTROL_PLANE_REQUIRE_PERSISTENT=false for a throwaway run"
    fi
    log "note: ${CONTROL_PLANE_STATE_DIR} is on the same filesystem as ${CONTROL_PLANE_HOME} (no volume mounted); fine for a local or throwaway run"
  fi
  dev_pki="$(stat -c %d "${CONTROL_PLANE_PKI_DIR}")"; dev_etcd="$(stat -c %d "${CONTROL_PLANE_ETCD_DATA_DIR}")"
  if [ "${dev_pki}" != "${dev_state}" ] || [ "${dev_etcd}" != "${dev_state}" ]; then
    log "WARNING: CONTROL_PLANE_PKI_DIR (${CONTROL_PLANE_PKI_DIR}) and CONTROL_PLANE_ETCD_DATA_DIR (${CONTROL_PLANE_ETCD_DATA_DIR}) are not on the same filesystem as CONTROL_PLANE_STATE_DIR (${CONTROL_PLANE_STATE_DIR})."
    log "         A redeploy that keeps one but not the other invalidates every issued kubeconfig."
  fi

  # A state root that recorded wrapped keys and has lost pki.sealed, on a boot
  # that would wrap: refused here, in the words that name both ways out,
  # before the more general refusals below and before prepare_pki_store, which
  # makes the same call (step 0a, pki_refuse_missing_sealed).
  pki_refuse_missing_sealed

  # Partially populated root. etcd data without the PKI that signed what is in
  # it is exactly the B1 failure: refuse rather than mint a new CA over it.
  # The PKI is either the plain files (ca.crt among them) or, when the keys
  # are stored wrapped, the one file pki.sealed (prepare_pki_store), so either
  # stands for it here. A state root that recorded a wrap key and has lost
  # pki.sealed is told so in its own words.
  if [ -d "${CONTROL_PLANE_ETCD_DATA_DIR}/member" ] && [ ! -f "${CONTROL_PLANE_PKI_DIR}/ca.crt" ] && [ ! -f "${PKI_SEALED}" ]; then
    if [ -f "${PKI_KEY_STAMP}" ]; then
      fail "etcd data exists under ${CONTROL_PLANE_ETCD_DATA_DIR} but ${PKI_SEALED} is missing (${PKI_KEY_STAMP} records that the plane's keys were stored wrapped) and so is ${CONTROL_PLANE_PKI_DIR}/ca.crt. Restore ${PKI_SEALED} from backup, or move the etcd data away to start a fresh cluster"
    fi
    fail "etcd data exists under ${CONTROL_PLANE_ETCD_DATA_DIR} but ${CONTROL_PLANE_PKI_DIR}/ca.crt is missing. Restore the pki/ directory from backup, or move the etcd data away to start a fresh cluster"
  fi
  if { [ -f "${CONTROL_PLANE_PKI_DIR}/ca.crt" ] || [ -f "${PKI_SEALED}" ]; } && [ ! -d "${CONTROL_PLANE_ETCD_DATA_DIR}/member" ]; then
    log "PKI present but no etcd data: same cluster identity, fresh (empty) etcd"
  fi

  # VERSION stamp: a high-water mark of the etcd and Kubernetes versions that
  # have ever written this state. An image older than the mark is refused.
  local stamp="${CONTROL_PLANE_STATE_DIR}/VERSION" current stored k cur old keep=""
  current="$(component_versions)"
  for k in etcd kubernetes; do
    cur="$(kv "${current}" "$k")"
    [ -n "${cur}" ] || fail "could not determine the ${k} version from its binary; refusing to run with a blind downgrade guard"
  done
  stored="$(stamp_read "${stamp}")"
  for k in etcd kubernetes; do
    cur="$(kv "${current}" "$k")"; old="$(kv "${stored}" "$k")"
    if [ -n "${old}" ] && version_lt "${cur}" "${old}"; then
      if [ "${CONTROL_PLANE_ALLOW_DOWNGRADE}" = "true" ]; then
        log "WARNING: ${k} ${cur} is older than the ${old} that wrote ${stamp}; continuing because CONTROL_PLANE_ALLOW_DOWNGRADE=true (the stamp keeps ${old})"
      else
        fail "${k} ${cur} in this image is older than ${old} recorded in ${stamp}. Downgrades are unsupported; deploy an image >= ${old}, or set CONTROL_PLANE_ALLOW_DOWNGRADE=true if you accept the risk"
      fi
      keep="${keep}${k}=${old}"$'\n'
    else
      [ -n "${old}" ] && version_lt "${old}" "${cur}" && log "state written by ${k} ${old}, now running ${cur} (upgrade)"
      if [ "$k" = "kubernetes" ] && [ -n "${old}" ]; then
        local dm; dm=$(( $(minor_of "${cur}") - $(minor_of "${old}") ))
        [ "${dm}" -le 1 ] || log "WARNING: Kubernetes minor version jumped by ${dm} (${old} -> ${cur}); upstream supports one minor at a time"
      fi
      keep="${keep}${k}=${cur}"$'\n'
    fi
  done
  [ -n "${stored}" ] || log "new state root at ${CONTROL_PLANE_STATE_DIR}"
  stamp_write "${stamp}" "${keep}"
  log "state root ${CONTROL_PLANE_STATE_DIR} ready: $(printf '%s' "${keep}" | tr '\n' ' ')"
}

# ------------------------------------------------------------------------------
# Step 0: PKI + auth material
#
# Written under $CONTROL_PLANE_PKI_DIR in the persistent state root (see CONTROL_PLANE_STATE_DIR).
# Material found there is reused; the serving certificate is regenerated
# whenever the requested SAN set changes (e.g. once the Railway TCP proxy
# hostname is known). With CONTROL_PLANE_PKI_KEY set, $CONTROL_PLANE_PKI_DIR is
# a working directory under the run dir by the time bootstrap_pki runs, and
# the state root holds the same material as pki.sealed (step 0a).
# ------------------------------------------------------------------------------
# All local addresses, one per line. `hostname -I` is GNU; busybox only has -i.
host_addrs() {
  { hostname -I 2>/dev/null || hostname -i 2>/dev/null || true; } | tr ' ' '\n' | sed '/^$/d'
}

# IPv4 literal / IPv6 literal / DNS name -- openssl needs to be told which.
san_family() {
  case "$1" in
    *:*)                      echo IP6 ;;
    [0-9]*.[0-9]*.[0-9]*.[0-9]*)
      case "$1" in *[!0-9.]*) echo DNS ;; *) echo IP4 ;; esac ;;
    *)                        echo DNS ;;
  esac
}

san_entry() {
  case "$(san_family "$1")" in
    DNS) printf 'DNS:%s' "$1" ;;
    *)   printf 'IP:%s'  "$1" ;;
  esac
}

bootstrap_pki() {
  # A file name that is new here goes into PKI_PERSISTENT or PKI_PER_BOOT (step 0a).
  mkdir -p "${CONTROL_PLANE_PKI_DIR}"
  chmod 700 "${CONTROL_PLANE_PKI_DIR}"

  # kube-apiserver refuses to start unless --service-cluster-ip-range is in the
  # same address family as the advertise address. Railway containers are
  # dual-stack and `hostname -i` hands back the IPv6 address first, so prefer a
  # routable IPv4 and only fall back to IPv6 (switching the service CIDR with
  # it). Nothing here ever allocates a ClusterIP -- there are no Pods -- so the
  # range only has to be self-consistent.
  local advertise="${CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS}"
  if [ -z "${advertise}" ]; then
    advertise="$( { ip -4 route get 1.1.1.1 2>/dev/null || true; } \
                  | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}' )"
    [ -n "${advertise}" ] || advertise="$(host_addrs | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)"
    [ -n "${advertise}" ] || advertise="$(host_addrs | grep -E '^[0-9a-fA-F:]+:' | head -1)"
    [ -n "${advertise}" ] || advertise="127.0.0.1"
  fi
  CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS="${advertise}"

  if [ "$(san_family "${advertise}")" = "IP6" ] && \
     [ "${CONTROL_PLANE_SERVICE_CLUSTER_IP_RANGE}" = "10.96.0.0/24" ]; then
    log "advertise address ${advertise} is IPv6; switching service CIDR to fd00:10:96::/112"
    CONTROL_PLANE_SERVICE_CLUSTER_IP_RANGE="fd00:10:96::/112"
  fi

  # ---- CA -------------------------------------------------------------------
  ensure_ca ca control-plane-ca

  # ---- front-proxy CA -------------------------------------------------------
  # Without --requestheader-client-ca-file the API server publishes an
  # incomplete `extension-apiserver-authentication` ConfigMap, and every
  # component that uses delegated authentication (kube-controller-manager here)
  # spams "missing content for CA bundle" forever. A CA of its own rather than
  # the cluster CA: anything signed by the requestheader CA can impersonate any
  # user through the aggregation layer, so it must not be the same trust root
  # that ordinary client certificates come from.
  ensure_ca front-proxy-ca front-proxy-ca
  if ! keypair_ok "${CONTROL_PLANE_PKI_DIR}/front-proxy-client.crt" "${CONTROL_PLANE_PKI_DIR}/front-proxy-client.key"; then
    log "issuing front-proxy client certificate"
    sign_cert front-proxy-client front-proxy-ca "/CN=front-proxy-client" clientAuth "" 3650
  fi

  # ---- service account signing key -----------------------------------------
  if [ ! -f "${CONTROL_PLANE_PKI_DIR}/sa.key" ]; then
    log "generating service account signing key"
    openssl genrsa -out "${CONTROL_PLANE_PKI_DIR}/sa.key" 2048 2>/dev/null
    openssl rsa -in "${CONTROL_PLANE_PKI_DIR}/sa.key" -pubout -out "${CONTROL_PLANE_PKI_DIR}/sa.pub" 2>/dev/null
  fi

  # ---- apiserver serving certificate ---------------------------------------
  local sans="DNS:localhost,DNS:kubernetes,DNS:kubernetes.default,DNS:kubernetes.default.svc,DNS:kubernetes.default.svc.cluster.local,IP:127.0.0.1,IP:::1"
  local h; h="$(hostname 2>/dev/null || echo localhost)"
  sans="${sans},DNS:${h}"
  sans="${sans},$(san_entry "${advertise}")"
  if [ -n "${CONTROL_PLANE_APISERVER_CERT_SANS}" ]; then
    local extra s
    IFS=',' read -ra extra <<< "${CONTROL_PLANE_APISERVER_CERT_SANS}"
    for s in "${extra[@]}"; do
      s="$(echo "$s" | tr -d '[:space:]')"
      [ -n "$s" ] || continue
      sans="${sans},$(san_entry "$s")"
    done
  fi

  if [ ! -f "${CONTROL_PLANE_PKI_DIR}/apiserver.sans" ] || \
     [ "$(cat "${CONTROL_PLANE_PKI_DIR}/apiserver.sans")" != "${sans}" ] || \
     ! cert_within_policy "${CONTROL_PLANE_PKI_DIR}/apiserver.crt" "${CONTROL_PLANE_SERVING_CERT_DAYS}" $(( 30 * 86400 )) || \
     ! keypair_ok "${CONTROL_PLANE_PKI_DIR}/apiserver.crt" "${CONTROL_PLANE_PKI_DIR}/apiserver.key"; then
    log "issuing apiserver serving certificate (${CONTROL_PLANE_SERVING_CERT_DAYS} days) for ${sans}"
    sign_cert apiserver ca "/CN=kube-apiserver" serverAuth "${sans}" "${CONTROL_PLANE_SERVING_CERT_DAYS}"
    printf '%s' "${sans}" > "${CONTROL_PLANE_PKI_DIR}/apiserver.sans"
  fi

  # ---- etcd PKI -------------------------------------------------------------
  # etcd requires a client certificate on both loopback listeners (the B3
  # leftover). A CA of its own: the cluster CA signs Kubernetes identities, and
  # none of those may also open etcd. The server certificate covers loopback
  # only, serves the client and the peer port (hence both EKUs) and follows the
  # serving-cert policy; the two client identities (the API server, the
  # supervisor's etcdctl) are minted every boot like the other in-container
  # identities. Rotation: remove etcd-ca.crt and etcd-ca.key and reboot;
  # everything below is reissued and the data stays readable.
  ensure_ca etcd-ca etcd-ca
  if ! cert_within_policy "${CONTROL_PLANE_PKI_DIR}/etcd-server.crt" "${CONTROL_PLANE_SERVING_CERT_DAYS}" $(( 30 * 86400 )) \
     || ! keypair_ok "${CONTROL_PLANE_PKI_DIR}/etcd-server.crt" "${CONTROL_PLANE_PKI_DIR}/etcd-server.key" \
     || ! openssl verify -CAfile "${CONTROL_PLANE_PKI_DIR}/etcd-ca.crt" "${CONTROL_PLANE_PKI_DIR}/etcd-server.crt" >/dev/null 2>&1; then
    issue_etcd_cert etcd-server etcd-server "serverAuth,clientAuth" "DNS:localhost,IP:127.0.0.1,IP:::1" "${CONTROL_PLANE_SERVING_CERT_DAYS}"
  fi
  issue_etcd_cert etcd-client-apiserver  kube-apiserver           clientAuth "" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}"
  issue_etcd_cert etcd-client-supervisor control-plane-supervisor clientAuth "" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}"

  # ---- client certificates --------------------------------------------------
  # admin: O=system:masters, which RBAC treats as superuser.
  # controller-manager: a distinct identity, also system:masters for simplicity
  #   in a single-tenant control plane.
  # admin: the identity in the EXPORTED kubeconfig; short-lived, renewed past the midpoint.
  # admin-internal / controller-manager: the in-container clients (supervisor,
  # Crossplane, provider, controller manager); minted fresh every boot and never
  # exported, so their lifetime is irrelevant to anything outside the container
  # and a long-running container never loses its own credentials.
  # dashboard-reader: the admin dashboard generator (step 12), the one
  #   in-container client that is NOT system:masters. A bug or an exploited flaw
  #   in the script, kubectl or jq must not be able to change the plane, so its
  #   group is bound to a read-only ClusterRole (start_dashboard) and to one
  #   Role per KubernetesCluster that reads that cluster's kubeconfig Secret by
  #   name (the KubernetesCluster Composition); never to the provider token
  #   Secrets. Minted every boot and never exported, like admin-internal.
  # applier: the owner's identity for declaring platform state, the one door
  #   for KubernetesClusters and Workloads (one_door_apply). Not
  #   system:masters: its group is bound to the control-plane-applier
  #   ClusterRole. EXPORTED (kubeconfig-applier), so it follows the admin's
  #   short lifetime and policy renewal.
  issue_client_cert admin              "control-plane-admin"            "system:masters" "${CONTROL_PLANE_CLIENT_CERT_DAYS}"
  issue_client_cert applier            "control-plane-applier"          "${APPLIER_GROUP}" "${CONTROL_PLANE_CLIENT_CERT_DAYS}"
  issue_client_cert admin-internal     "control-plane-internal"         "system:masters" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}" always
  issue_client_cert controller-manager "system:kube-controller-manager" "system:masters" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}" always
  issue_client_cert dashboard-reader   "control-plane-dashboard-reader" "${DASHBOARD_READER_GROUP}" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}" always

  # ---- static bearer token --------------------------------------------------
  # Convenient for clients that cannot carry a client certificate. NEVER
  # anonymous: --anonymous-auth=false is passed to the apiserver.
  if [ "${CONTROL_PLANE_ADMIN_TOKEN_ENABLED}" != "true" ]; then
    CONTROL_PLANE_ADMIN_TOKEN=""
    rm -f "${CONTROL_PLANE_PKI_DIR}/tokens.csv"   # a disabled credential must not linger on the volume
    return 0
  fi
  # Persisted with the PKI. If CONTROL_PLANE_ADMIN_TOKEN is set in the environment it wins,
  # so changing the platform variable rotates the token on the next boot. Unset,
  # the stored token is reused (or generated on first boot) -- so removing the
  # variable does NOT rotate; set a new value to rotate. The value is never
  # logged (see CONTROL_PLANE_LOG_ADMIN_TOKEN).
  local tok="${CONTROL_PLANE_ADMIN_TOKEN:-}"
  if [ -n "${tok}" ] && ! [[ "${tok}" =~ ^[A-Za-z0-9._-]{32,}$ ]]; then
    fail "CONTROL_PLANE_ADMIN_TOKEN must be at least 32 characters of [A-Za-z0-9._-] (it is a cluster-admin bearer token written into tokens.csv)"
  fi
  if [ -z "${tok}" ] && [ -f "${CONTROL_PLANE_PKI_DIR}/tokens.csv" ]; then
    tok="$(cut -d, -f1 "${CONTROL_PLANE_PKI_DIR}/tokens.csv")"
  fi
  [ -n "${tok}" ] || tok="$(openssl rand -hex 32)"
  if [ ! -f "${CONTROL_PLANE_PKI_DIR}/tokens.csv" ] || [ "$(cut -d, -f1 "${CONTROL_PLANE_PKI_DIR}/tokens.csv")" != "${tok}" ]; then
    [ -f "${CONTROL_PLANE_PKI_DIR}/tokens.csv" ] && log "rotating admin bearer token from CONTROL_PLANE_ADMIN_TOKEN"
    printf '%s,control-plane-admin,control-plane-admin,"system:masters"\n' "${tok}" \
      > "${CONTROL_PLANE_PKI_DIR}/tokens.csv"
    chmod 600 "${CONTROL_PLANE_PKI_DIR}/tokens.csv"
  fi
  CONTROL_PLANE_ADMIN_TOKEN="${tok}"
}

# cert_fresh FILE SECONDS: true when FILE exists and is valid for at least SECONDS more.
cert_fresh() { [ -f "$1" ] && openssl x509 -checkend "$2" -noout -in "$1" >/dev/null 2>&1; }
# cert_within_policy FILE DAYS [MIN_SECONDS]: true when FILE exists, has at least
# MIN_SECONDS left (default half of DAYS), and does not outlive DAYS (so
# lowering the policy shortens an existing cert). The 60 s absorbs issuance skew.
cert_within_policy() {
  local min="${3:-$(( $2 * 86400 / 2 ))}"
  cert_fresh "$1" "${min}" && ! cert_fresh "$1" $(( $2 * 86400 + 60 ))
}

# ensure_ca PREFIX CN: a self-signed CA at PREFIX.key/.crt, generated when
# either file is missing (a crash between the two writes must not leave a
# key without its certificate). Both files land atomically; the key is 0600.
ensure_ca() {
  local prefix="${CONTROL_PLANE_PKI_DIR}/$1" cn="$2"
  [ -f "${prefix}.key" ] && [ -f "${prefix}.crt" ] && return 0
  log "generating ${cn}"
  openssl genrsa -out "${prefix}.key.tmp" 4096 2>/dev/null
  chmod 600 "${prefix}.key.tmp"
  openssl req -x509 -new -nodes -key "${prefix}.key.tmp" -sha256 -days 3650 \
    -subj "/CN=${cn}" -out "${prefix}.crt.tmp" 2>/dev/null
  mv -f "${prefix}.key.tmp" "${prefix}.key"
  mv -f "${prefix}.crt.tmp" "${prefix}.crt"
}

# keypair_ok CRT KEY: both exist and the certificate carries the key's public key.
keypair_ok() {
  [ -f "$1" ] && [ -f "$2" ] \
    && [ "$(openssl x509 -noout -pubkey -in "$1" 2>/dev/null)" = "$(openssl pkey -pubout -in "$2" 2>/dev/null)" ]
}

# sign_cert NAME CA SUBJ EKU SANS DAYS: a key and certificate at NAME.key/.crt
# signed by CA. Both are prefixes under the PKI dir, or absolute prefixes when
# they start with "/" (the composition functions' serving certificates live
# under the ephemeral run dir and are signed by Crossplane's root CA unpacked
# there, not by anything in the PKI dir). Written to temp names and moved into
# place, so a crash leaves either the old pair or the new one.
sign_cert() {
  local name="$1" ca="$2" subj="$3" eku="$4" sans="$5" days="$6"
  [[ "${name}" = /* ]] || name="${CONTROL_PLANE_PKI_DIR}/${name}"
  [[ "${ca}" = /* ]]   || ca="${CONTROL_PLANE_PKI_DIR}/${ca}"
  openssl genrsa -out "${name}.key.tmp" 2048 2>/dev/null
  chmod 600 "${name}.key.tmp"
  openssl req -new -key "${name}.key.tmp" -subj "${subj}" -out "${name}.csr" 2>/dev/null
  openssl x509 -req -in "${name}.csr" -CA "${ca}.crt" -CAkey "${ca}.key" -CAcreateserial \
    -out "${name}.crt.tmp" -days "${days}" -sha256 \
    -extfile <(printf 'extendedKeyUsage=%s\n' "${eku}"; [ -z "${sans}" ] || printf 'subjectAltName=%s\n' "${sans}") 2>/dev/null
  rm -f "${name}.csr"
  mv -f "${name}.key.tmp" "${name}.key"
  mv -f "${name}.crt.tmp" "${name}.crt"
}

# issue_etcd_cert NAME CN EKU SANS DAYS: a certificate from the etcd CA.
issue_etcd_cert() {
  log "issuing etcd certificate $1 (CN=$2, $5 days)"
  sign_cert "$1" etcd-ca "/CN=$2" "$3" "$4" "$5"
}

# issue_client_cert NAME CN ORG DAYS [always]: a Kubernetes client identity
# from the cluster CA; reissued when outside policy, or every boot with "always".
issue_client_cert() {
  local name="$1" cn="$2" org="$3" days="$4" mode="${5:-policy}"
  if [ "${mode}" != "always" ]; then
    cert_within_policy "${CONTROL_PLANE_PKI_DIR}/${name}.crt" "${days}" \
      && keypair_ok "${CONTROL_PLANE_PKI_DIR}/${name}.crt" "${CONTROL_PLANE_PKI_DIR}/${name}.key" && return 0
  fi
  log "issuing client certificate ${name} (CN=${cn}, O=${org}, ${days} days)"
  sign_cert "${name}" ca "/O=${org}/CN=${cn}" clientAuth "" "${days}"
}

write_kubeconfig() {
  local out="$1" server="$2" identity="$3"
  local ca crt key
  ca="$(base64 < "${CONTROL_PLANE_PKI_DIR}/ca.crt" | tr -d '\n')"
  crt="$(base64 < "${CONTROL_PLANE_PKI_DIR}/${identity}.crt" | tr -d '\n')"
  key="$(base64 < "${CONTROL_PLANE_PKI_DIR}/${identity}.key" | tr -d '\n')"
  cat > "${out}" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: control-plane
  cluster:
    server: ${server}
    certificate-authority-data: ${ca}
contexts:
- name: control-plane
  context:
    cluster: control-plane
    user: ${identity}
current-context: control-plane
users:
- name: ${identity}
  user:
    client-certificate-data: ${crt}
    client-key-data: ${key}
EOF
  chmod 600 "${out}"
}

# Bearer-token variant, for clients that would rather carry one string than a
# key pair (CI, `kubectl config set-credentials --token`). Same identity, same
# system:masters group -- it comes from the same static token file.
write_kubeconfig_token() {
  local out="$1" server="$2"
  local ca; ca="$(base64 < "${CONTROL_PLANE_PKI_DIR}/ca.crt" | tr -d '\n')"
  cat > "${out}" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: control-plane
  cluster:
    server: ${server}
    certificate-authority-data: ${ca}
contexts:
- name: control-plane
  context:
    cluster: control-plane
    user: control-plane-admin
current-context: control-plane
users:
- name: control-plane-admin
  user:
    token: ${CONTROL_PLANE_ADMIN_TOKEN}
EOF
  chmod 600 "${out}"
}

# ------------------------------------------------------------------------------
# Step 0a: the plane's keys, stored wrapped (CONTROL_PLANE_PKI_KEY)
#
# With CONTROL_PLANE_PKI_KEY set, the volume holds the plane's keys as one
# encrypted and authenticated file and no plain key file:
#   CONTROL_PLANE_STATE_DIR/pki.sealed   the persistent files of the PKI
#                                        (PKI_PERSISTENT), mode 600;
#   CONTROL_PLANE_STATE_DIR/PKI_KEY      the fingerprint of the wrap key
#                                        pki.sealed was last written under
#                                        (key_fp, the only form ever logged).
# The working copy is CONTROL_PLANE_RUN_DIR/pki (mode 700, on the container's
# ephemeral disk): prepare_pki_store unpacks pki.sealed there and points
# CONTROL_PLANE_PKI_DIR at it for the rest of the boot, so bootstrap_pki and
# every reader work on it unchanged; seal_pki_store writes pki.sealed again
# when bootstrap_pki created or reissued something. A restart therefore keeps
# the same CAs and identities, and every issued kubeconfig stays valid. The
# configured directory on the volume (PKI_VOLUME_DIR) stays, empty of the
# plane's keys; an image from before pki.sealed existed finds etcd data
# without pki/ca.crt there and refuses to boot by its own check, it does not
# mint new CAs. CONTROL_PLANE_PKI_UNWRAP=true is the deliberate way back.
#
# What the wrap is for: a copy of the volume (a backup, a snapshot, the volume
# read from outside the container) does not hold the plane's keys in the
# clear. It is not a defence against writes to the volume, nor against
# anything running in the container, where the working copy and the wrap key
# both are while the plane runs. The format is deliberately temporary, in
# place until a key service holds these keys (Phase 4), and it is versioned
# (pki-seal-v1, the first line of the file) so that a later image can
# recognise it and migrate from it.
#
# Every file in the PKI directory is in one of two lists (below), and
# seal_pki_store stops the boot on a name that is in neither:
#   PKI_PERSISTENT   what must survive a restart: what pki.sealed holds;
#   PKI_PER_BOOT     what every boot makes again, never stored.
# encryption.key is in neither and never in the working directory: it stays
# under PKI_VOLUME_DIR (prepare_encryption).
#
# The file, pki-seal-v1: a version line, a tag line of 64 hex characters, then
# from byte PKI_SEAL_OFFSET the `openssl enc -aes-256-ctr -pbkdf2` ciphertext
# of a tar of the PKI_PERSISTENT files. How the two subkeys and the tag are
# derived from the wrap key, and why SHA3-256 and `openssl dgst`, is in
# docs/architecture/control-plane.md, "Wrapped plane keys"; pki_subkey,
# pki_tag and pki_seal_write are the reference. What must stay true:
#   * encrypt-then-MAC: the tag is checked, on a copy of the file under the
#     run dir, before anything is decrypted; a file whose tag does not match
#     is never unpacked;
#   * a file that verifies is unpacked by name into an empty mode 700
#     directory: only PKI_PERSISTENT names, each once, each a regular file;
#     anything else in it refuses the boot (pki_sealed_extract);
#   * no key, subkey or private key is ever an argument of a process, and
#     none is ever logged (fingerprints only, key_fp). The wrap key and the
#     subkeys live in shell variables and reach openssl on a pipe (stdin for
#     dgst, `-pass fd:3` from a process substitution for enc; builtins write
#     them); a traced shell is refused (pki_key_traced), and main empties the
#     wrap keys as soon as seal_pki_store has returned;
#   * the plain tar only ever crosses a pipe between openssl and tar, and
#     plain key files exist only under the run dir, which must be off the
#     volume (pki_seal_require_tools).
#
# Order, and what a crash leaves (every step before the first component
# starts, so a boot that fails here has started nothing):
#   1. prepare_pki_store, before bootstrap_pki. pki.sealed present: check its
#      tag under CONTROL_PLANE_PKI_KEY, then under
#      CONTROL_PLANE_PKI_KEY_PREVIOUS (a rotation), and unpack. The tag
#      decides which key the file is under; the PKI_KEY record only words the
#      messages, so a crash between step 4 and step 5 costs nothing. Absent,
#      with plain files in PKI_VOLUME_DIR: they are copied to the working
#      directory (a migration; they stay on the volume until step 6). Absent
#      and no plain files: a new plane. Absent although a PKI_KEY record says
#      the keys were wrapped: refused, plain files or not
#      (pki_refuse_missing_sealed), so a lost pki.sealed is never answered
#      with new keys or with whatever plain files happen to be there.
#      What this step writes on the volume, and nothing else: a stale
#      pki.sealed.tmp is removed; plain copies that an interrupted boot left
#      beside pki.sealed are removed (same CA only); a PKI_KEY record without
#      pki.sealed is removed on a boot that runs on plain files; and with
#      CONTROL_PLANE_PKI_UNWRAP=true the plain files are written to
#      PKI_VOLUME_DIR and read back, then the record and pki.sealed are
#      removed, the record first (a crash between the two leaves pki.sealed
#      without a record, which boots; the reverse would leave a record
#      without its file, which is refused).
#   2. bootstrap_pki works on the working directory.
#   3. seal_pki_store: when the persistent files differ from what was
#      unpacked (compared by pki_digest), or the file must be written for
#      another reason (new, migration, rotation), write pki.sealed.tmp on the
#      volume and sync it. A crash here leaves the old pki.sealed, or the
#      plain files of a migration, untouched; the .tmp is removed next boot.
#   4. Read pki.sealed.tmp back: check its tag, unpack it into a scratch
#      directory under the run dir and compare with the working directory.
#      Only then rename it over pki.sealed and sync the directory. The rename
#      is atomic: the next boot finds the old file or the new one, both
#      complete. After a rotation the old one needs
#      CONTROL_PLANE_PKI_KEY_PREVIOUS once more, which is why both keys stay
#      set until a boot has logged the wrapped line under the new key.
#   5. Write the PKI_KEY record.
#   6. Migration only: remove the plain files from PKI_VOLUME_DIR. A crash
#      between 4 and 6 leaves pki.sealed and plain files of the same CA: the
#      next boot unpacks pki.sealed and removes them (step 1 compares the CA
#      certificates first, and stops when they differ instead of choosing).
# A new plane that crashes before step 4 has no etcd data yet and starts over.
#
# Removing a file does not erase it: the plain files of a migrated state root
# can remain in freed blocks of the volume, and they are in every backup or
# snapshot of the volume taken before the migration. Rotating what they held
# is a separate, deliberate step.
#
# The working directory is removed at shutdown and at the start of the next
# boot (pki_work_sweep): in the container the run dir goes with the container
# anyway; on the native harness it outlives the supervisor.
# ------------------------------------------------------------------------------
# The configured PKI directory, on the volume. CONTROL_PLANE_PKI_DIR is the
# same path unless the keys are stored wrapped (pki_use_work_dir).
PKI_VOLUME_DIR="${CONTROL_PLANE_PKI_DIR}"
PKI_SEALED="${CONTROL_PLANE_STATE_DIR}/pki.sealed"
PKI_KEY_STAMP="${CONTROL_PLANE_STATE_DIR}/PKI_KEY"
PKI_WORK_DIR="${CONTROL_PLANE_RUN_DIR}/pki"
# Scratch space of one boot: the copy of pki.sealed that is checked and
# unpacked, the ciphertext before it gets its header, the read-back.
PKI_SCRATCH_DIR="${CONTROL_PLANE_RUN_DIR}/pki-seal"
PKI_SEAL_VERSION="pki-seal-v1"
# The first byte of the ciphertext, counted from 1 as tail -c + counts: after
# the version line and the 64-character tag line.
PKI_SEAL_OFFSET=$(( ${#PKI_SEAL_VERSION} + 1 + 64 + 1 + 1 ))
# Pinned, so reading a file never depends on a default of the openssl at hand.
# The passphrase is a 256-bit subkey, not a password; the count is openssl's
# own default and costs milliseconds.
PKI_SEAL_ITER=10000
# The two lists that classify every file of the PKI directory, space
# separated, names of [A-Za-z0-9._-] only (pki_name_in). A file that
# bootstrap_pki, or anything else, newly writes there must be added to one of
# them: seal_pki_store stops the boot on a name that is in neither, because a
# file in neither would silently be gone at the next boot.
# PKI_PERSISTENT: what must survive a restart, and exactly what pki.sealed
# holds: the three CAs, the service account key pair, the serving certificate
# and its SAN record, the etcd server certificate, the front-proxy client, the
# exported admin and applier identities, and tokens.csv when the bearer token
# is on.
PKI_PERSISTENT="ca.crt ca.key front-proxy-ca.crt front-proxy-ca.key etcd-ca.crt etcd-ca.key sa.key sa.pub apiserver.crt apiserver.key apiserver.sans etcd-server.crt etcd-server.key front-proxy-client.crt front-proxy-client.key admin.crt admin.key applier.crt applier.key tokens.csv"
# PKI_PER_BOOT: what every boot makes again and pki.sealed never holds: the
# identities bootstrap_pki issues with "always" (admin-internal,
# controller-manager, dashboard-reader) and its two etcd clients, and the
# serial file openssl keeps beside each CA (sign_cert, -CAcreateserial:
# <ca>.srl; openssl starts from a random serial when the file is absent, and
# leaving them out means pki.sealed changes only when a persistent file does).
# ca.srl is also the one file written there after seal_pki_store: by
# start_provider_helm, whose webhook certificate is signed by the cluster CA.
# Not listed, because they never outlive the function that writes them:
# sign_cert's <name>.csr (removed before it returns) and the *.tmp names that
# ensure_ca and sign_cert move into place (seal_pki_store ignores *.tmp).
PKI_PER_BOOT="admin-internal.crt admin-internal.key controller-manager.crt controller-manager.key dashboard-reader.crt dashboard-reader.key etcd-client-apiserver.crt etcd-client-apiserver.key etcd-client-supervisor.crt etcd-client-supervisor.key ca.srl front-proxy-ca.srl etcd-ca.srl"
# true once this boot runs on the working directory.
PKI_WRAPPED=false
PKI_WRAP_FP=""
# Why seal_pki_store must write pki.sealed whatever the comparison says: "new"
# (a new plane), "migration" (plain files found on the volume) or "rotation"
# (unpacked with the previous key). Empty: write only when something changed.
PKI_WRAP_CAUSE=""
# pki_digest of the working directory as unpacked.
PKI_UNSEALED_DIGEST=""
PKI_SEAL_ERROR=""

# A sourced copy (the harness calls one function against its running plane)
# never runs prepare_pki_store. When that plane stores its keys wrapped, the
# certificates its functions need (etcdctl, encryption_api, write_kubeconfig)
# are in the working directory, so point a sourced copy there; it reads them
# and writes nothing. Before ETCDCTL_TLS is built, further down.
if [[ "${BASH_SOURCE[0]}" != "$0" ]] && [ "${PKI_WORK_DIR}" != "${PKI_VOLUME_DIR}" ] \
   && [ -f "${PKI_SEALED}" ] && [ -f "${PKI_WORK_DIR}/ca.crt" ]; then
  CONTROL_PLANE_PKI_DIR="${PKI_WORK_DIR}"
fi

# take_pki_keys: move the two wrap keys out of the environment into
# PKI_WRAP_KEY and PKI_WRAP_KEY_PREVIOUS (locals of main, read by
# prepare_pki_store and seal_pki_store through bash's dynamic scope, like
# DASHBOARD_PASSWORD), before any component starts. Whitespace is dropped as
# prepare_encryption does; a value that is not a key is refused without being
# printed. Neither wrap key may equal CONTROL_PLANE_ENCRYPTION_KEY or
# CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, which are both still set at this
# point (prepare_encryption takes them later): two keys with two jobs, so
# that neither stands in for the other, during a rotation of either as well.
# Compared here, in the shell, and no value is printed. A traced shell is
# refused before the first key is expanded (pki_key_traced, settings block).
take_pki_keys() {
  local enc enc_prev
  ! pki_key_traced \
    || fail "plane keys: refusing to run traced (set -x) with CONTROL_PLANE_PKI_KEY set. Turn tracing off (set +x, bash without -x, no xtrace in SHELLOPTS) and start again"
  PKI_WRAP_KEY="$(printf '%s' "${CONTROL_PLANE_PKI_KEY}" | tr -d '[:space:]')"
  PKI_WRAP_KEY_PREVIOUS="$(printf '%s' "${CONTROL_PLANE_PKI_KEY_PREVIOUS}" | tr -d '[:space:]')"
  unset CONTROL_PLANE_PKI_KEY CONTROL_PLANE_PKI_KEY_PREVIOUS
  enc="$(printf '%s' "${CONTROL_PLANE_ENCRYPTION_KEY}" | tr -d '[:space:]')"
  enc_prev="$(printf '%s' "${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS}" | tr -d '[:space:]')"
  [ -z "${PKI_WRAP_KEY}" ] || key_ok "${PKI_WRAP_KEY}" \
    || fail "plane keys: CONTROL_PLANE_PKI_KEY must be exactly the base64 of 32 random bytes (openssl rand -base64 32)"
  [ -z "${PKI_WRAP_KEY_PREVIOUS}" ] || key_ok "${PKI_WRAP_KEY_PREVIOUS}" \
    || fail "plane keys: CONTROL_PLANE_PKI_KEY_PREVIOUS must be exactly the base64 of 32 random bytes"
  pki_keys_differ CONTROL_PLANE_PKI_KEY "${PKI_WRAP_KEY}" CONTROL_PLANE_ENCRYPTION_KEY "${enc}"
  pki_keys_differ CONTROL_PLANE_PKI_KEY "${PKI_WRAP_KEY}" CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS "${enc_prev}"
  pki_keys_differ CONTROL_PLANE_PKI_KEY_PREVIOUS "${PKI_WRAP_KEY_PREVIOUS}" CONTROL_PLANE_ENCRYPTION_KEY "${enc}"
  pki_keys_differ CONTROL_PLANE_PKI_KEY_PREVIOUS "${PKI_WRAP_KEY_PREVIOUS}" CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS "${enc_prev}"
  [ "${PKI_WRAP_KEY_PREVIOUS}" != "${PKI_WRAP_KEY}" ] || PKI_WRAP_KEY_PREVIOUS=""   # same key twice is not a rotation
}

# pki_keys_differ NAME_A VALUE_A NAME_B VALUE_B: refuse two settings that hold
# the same key, naming both and printing neither. An unset one equals nothing.
# The values are arguments of a shell function, not of a process.
pki_keys_differ() {
  [ -z "$2" ] || [ -z "$4" ] || [ "$2" != "$4" ] \
    || fail "plane keys: $1 and $3 hold the same value. They must be two different keys: generate each with its own 'openssl rand -base64 32'"
}

# pki_private_dir DIR: DIR exists and is mode 700 (a default ACL can beat the
# umask). pki_sync PATH: PATH has reached the disk; a sync that cannot take a
# path (busybox) syncs everything instead.
pki_private_dir() { mkdir -p "$1" && chmod 700 "$1"; }
pki_sync() { sync "$1" 2>/dev/null || sync; }

# pki_name_in LIST NAME: NAME is one of the space-separated names of LIST
# (PKI_PERSISTENT, PKI_PER_BOOT). A name with any character outside
# [A-Za-z0-9._-] is in no list, so a blank or a slash can never make one name
# pass for another.
pki_name_in() {
  case "$2" in ""|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case " $1 " in *" $2 "*) return 0 ;; esac
  return 1
}

# pki_work_sweep: remove the working directory and the scratch directory.
# Called at the start of a boot (what an earlier supervisor on this run dir
# left) and from shutdown. Each path is checked by shape, must sit directly
# under CONTROL_PLANE_RUN_DIR and must not be the configured PKI directory: an
# empty or odd value never reaches rm -rf, and a plane configured to keep its
# plain PKI at that very path keeps it. Never fails.
pki_work_sweep() {
  local d
  for d in "${PKI_WORK_DIR:-}" "${PKI_SCRATCH_DIR:-}"; do
    case "${d}" in
      /[!/]*/pki|/[!/]*/pki-seal) ;;
      *) continue ;;
    esac
    [ "${d%/*}" = "${CONTROL_PLANE_RUN_DIR%/}" ] || continue
    [ "${d}" != "${PKI_VOLUME_DIR:-}" ] || continue
    rm -rf -- "${d}" 2>/dev/null || true
  done
  return 0
}

# pki_use_work_dir: from here on CONTROL_PLANE_PKI_DIR is the working
# directory. Everything that reads the variable when it runs follows by
# itself; ETCDCTL_TLS holds paths fixed when it was built, so it is built
# again.
pki_use_work_dir() {
  CONTROL_PLANE_PKI_DIR="${PKI_WORK_DIR}"
  etcdctl_tls_set
}

# pki_seal_require_tools: what storing the keys wrapped needs from the host,
# checked before anything is read or written, each failure naming the fix.
# The SHA3-256 check is a known answer (the digest of the empty string), so an
# openssl that lacks the algorithm, or prints it another way, stops the boot
# here and never produces a tag that would not verify later.
pki_seal_require_tools() {
  [ "$(printf '' | openssl dgst -sha3-256 -r 2>/dev/null | cut -c1-64)" = "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a" ] \
    || fail "plane keys: the openssl on this host cannot compute SHA3-256 (openssl dgst -sha3-256 -r; OpenSSL 1.1.1 or later), which storing the plane's keys wrapped needs. Use an image or host with it, or unset CONTROL_PLANE_PKI_KEY on a state root that has no pki.sealed"
  command -v tar >/dev/null 2>&1 \
    || fail "plane keys: tar is not on PATH, which storing the plane's keys wrapped needs (busybox or GNU tar)"
  case "${PKI_WORK_DIR}" in
    /[!/]*/pki) ;;
    *) fail "plane keys: CONTROL_PLANE_RUN_DIR (${CONTROL_PLANE_RUN_DIR}) must be an absolute path when the plane's keys are stored wrapped; their working directory is ${PKI_WORK_DIR}" ;;
  esac
  [ "${PKI_WORK_DIR}" != "${PKI_VOLUME_DIR}" ] \
    || fail "plane keys: CONTROL_PLANE_PKI_DIR is ${PKI_VOLUME_DIR}, which is the working directory of wrapped keys. Leave CONTROL_PLANE_PKI_DIR at its default (under CONTROL_PLANE_STATE_DIR), or unset CONTROL_PLANE_PKI_KEY"
  # The working copy is plain key files: on the volume it would undo the wrap.
  # check_layout already refuses a run dir whose configured path is under the
  # state root; this follows links (readlink -f) as well. Where a volume is
  # required (the image), the two must also be different filesystems; the
  # native harness has one filesystem for both and is held to the path only.
  local run state dev_run dev_state
  run="$(readlink -f "${CONTROL_PLANE_RUN_DIR}" 2>/dev/null || printf '%s' "${CONTROL_PLANE_RUN_DIR}")"
  state="$(readlink -f "${CONTROL_PLANE_STATE_DIR}" 2>/dev/null || printf '%s' "${CONTROL_PLANE_STATE_DIR}")"
  case "${run%/}/" in
    "${state%/}/"*) fail "plane keys: CONTROL_PLANE_RUN_DIR (${CONTROL_PLANE_RUN_DIR}) is on the volume; wrapped keys need their working copy off it. It resolves to ${run}, under CONTROL_PLANE_STATE_DIR (${state}). Point CONTROL_PLANE_RUN_DIR at a directory outside the state root (its default is under CONTROL_PLANE_HOME)" ;;
  esac
  if [ "${CONTROL_PLANE_REQUIRE_PERSISTENT}" = "true" ]; then
    dev_run="$(stat -c %d "${CONTROL_PLANE_RUN_DIR}" 2>/dev/null || true)"
    dev_state="$(stat -c %d "${CONTROL_PLANE_STATE_DIR}" 2>/dev/null || true)"
    [ -n "${dev_run}" ] && [ -n "${dev_state}" ] \
      || fail "plane keys: could not tell which filesystem CONTROL_PLANE_RUN_DIR (${CONTROL_PLANE_RUN_DIR}) or CONTROL_PLANE_STATE_DIR (${CONTROL_PLANE_STATE_DIR}) is on (stat -c %d), so not unpacking wrapped keys there; check that both exist"
    [ "${dev_run}" != "${dev_state}" ] \
      || fail "plane keys: CONTROL_PLANE_RUN_DIR (${CONTROL_PLANE_RUN_DIR}) is on the volume; wrapped keys need their working copy off it. It is on the same filesystem as CONTROL_PLANE_STATE_DIR (${CONTROL_PLANE_STATE_DIR}), and CONTROL_PLANE_REQUIRE_PERSISTENT=true says that filesystem is the volume. Point CONTROL_PLANE_RUN_DIR at a directory on the container's own disk (its default is under CONTROL_PLANE_HOME)"
  fi
}

# pki_subkey LABEL KEY -> 64 hex characters: one of the two subkeys of wrap key
# KEY (LABEL enc or mac). printf is a builtin and openssl reads stdin. Returns
# 1 unless the result is 64 hex characters, so no caller checks it again.
pki_subkey() {
  local out
  out="$(printf '%s key %s\n%s\n' "${PKI_SEAL_VERSION}" "$1" "$2" | openssl dgst -sha3-256 -r 2>/dev/null | cut -c1-64)" || return 1
  [[ "${out}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${out}"
}

# pki_tag MACKEY < CIPHERTEXT -> 64 hex characters: the tag of a ciphertext.
# Returns 1 unless the result is 64 hex characters, like pki_subkey.
pki_tag() {
  local out
  out="$({ printf '%s tag\n%s\n' "${PKI_SEAL_VERSION}" "$1"; cat; } | openssl dgst -sha3-256 -r 2>/dev/null | cut -c1-64)" || return 1
  [[ "${out}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${out}"
}

# pki_sealed_tag FILE -> the tag FILE carries; returns 1 when FILE does not
# start with the version line and a tag line. Two bounded reads, so a file
# that is something else entirely costs nothing.
pki_sealed_tag() {
  local version="" tag=""
  { IFS= read -r -n 32 version && IFS= read -r -n 80 tag; } 2>/dev/null < "$1" || return 1
  [ "${version}" = "${PKI_SEAL_VERSION}" ] || return 1
  [[ "${tag}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${tag}"
}

# pki_sealed_verifies KEY FILE: FILE is a pki-seal-v1 file whose tag is the
# one KEY gives for its ciphertext. Nothing is decrypted.
pki_sealed_verifies() {
  local mk want got
  want="$(pki_sealed_tag "$2")" || return 1
  mk="$(pki_subkey mac "$1")" || return 1
  got="$(tail -c "+${PKI_SEAL_OFFSET}" "$2" | pki_tag "${mk}")" || return 1
  [ "${got}" = "${want}" ]
}

# pki_sealed_plain ENCKEY FILE -> the plain tar of FILE on stdout, for a pipe
# only. ENCKEY is the enc subkey (pki_subkey); it reaches openssl on file
# descriptor 3, a pipe from a builtin.
pki_sealed_plain() {
  tail -c "+${PKI_SEAL_OFFSET}" "$2" \
    | openssl enc -d -aes-256-ctr -pbkdf2 -md sha256 -iter "${PKI_SEAL_ITER}" -pass fd:3 3< <(printf '%s\n' "$1")
}

# pki_dir_only_persistent DIR: everything in DIR, dot names included, is a
# regular file with one link and a PKI_PERSISTENT name: no link of either
# kind, no directory, no other name.
pki_dir_only_persistent() {
  local p
  for p in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [ -e "${p}" ] || [ -L "${p}" ] || continue   # a pattern that matched nothing
    [ ! -L "${p}" ] && [ -f "${p}" ] && [ "$(stat -c %h "${p}" 2>/dev/null)" = "1" ] \
      && pki_name_in "${PKI_PERSISTENT}" "${p##*/}" || return 1
  done
  return 0
}

# pki_scratch_discard DIR: remove a directory this step made under the run
# dir, after an unpack that is not to be used. Any other path is left alone:
# an empty or odd value never reaches rm -rf. Never fails.
pki_scratch_discard() {
  case "$1" in
    "${CONTROL_PLANE_RUN_DIR%/}"/?*) rm -rf -- "$1" 2>/dev/null || true ;;
  esac
  return 0
}

# pki_sealed_extract KEY FILE DIR: decrypt FILE and unpack it into DIR, which
# must be absent or empty and is made mode 700. Callers check the tag first
# (pki_sealed_verifies). Returns 0 with only PKI_PERSISTENT files in DIR, mode
# 600; 1 when FILE could not be decrypted or unpacked; 2 when it holds an
# entry that does not belong. After 1 or 2 nothing unpacked is left (DIR is
# removed when it is under the run dir, where every caller puts it).
#
# By name, in two passes over the decrypted stream, so the plain tar still
# only ever crosses a pipe:
#   1. list the members. Every one must be a PKI_PERSISTENT name (so no
#      slash, no "..", no directory) and appear once (a second member of the
#      same name could replace a link that the first one made);
#   2. extract exactly those names, under umask 077, and look at the result
#      (pki_dir_only_persistent): a listing does not tell a link from a file.
# A member of pki.sealed that is absent (tokens.csv with the bearer token off,
# applier.* before that identity existed) is simply not named. No
# --no-same-owner or --no-same-permissions: not every busybox tar takes the
# long forms, the plane does not run as root, and the mode is set here.
pki_sealed_extract() {
  local ek listing n seen=" "
  local -a names=()
  ek="$(pki_subkey enc "$1")" || return 1
  # rmdir removes an empty directory and nothing else, never through a link.
  if [ -e "$3" ] || [ -L "$3" ]; then rmdir -- "$3" 2>/dev/null || return 1; fi
  pki_private_dir "$3" || return 1
  listing="$(pki_sealed_plain "${ek}" "$2" | tar -tf -)" || { pki_scratch_discard "$3"; return 1; }
  [ -n "${listing}" ] || { pki_scratch_discard "$3"; return 1; }
  while IFS= read -r n; do
    pki_name_in "${PKI_PERSISTENT}" "${n}" || { pki_scratch_discard "$3"; return 2; }
    case "${seen}" in *" ${n} "*) pki_scratch_discard "$3"; return 2 ;; esac
    seen+="${n} "; names+=("${n}")
  done <<< "${listing}"
  pki_sealed_plain "${ek}" "$2" | ( umask 077; tar -xf - -C "$3" "${names[@]}" ) \
    || { pki_scratch_discard "$3"; return 1; }
  pki_dir_only_persistent "$3" || { pki_scratch_discard "$3"; return 2; }
  for n in "${names[@]}"; do
    chmod 600 "$3/${n}" || { pki_scratch_discard "$3"; return 1; }
  done
  return 0
}

# pki_unpack_or_fail KEY FILE DIR: pki_sealed_extract for the two places that
# unpack pki.sealed itself (FILE is its verified copy), with their refusals.
# The cluster CA pair must be among what was unpacked.
pki_unpack_or_fail() {
  local rc=0
  pki_sealed_extract "$1" "$2" "$3" || rc=$?
  [ "${rc}" -ne 2 ] \
    || fail "plane keys: ${PKI_SEALED} verifies but holds an unexpected entry; nothing was unpacked. This image accepts only the files of PKI_PERSISTENT in it, each once and as a regular file. A file that verifies was written with the wrap key: by an image whose list of persistent files differs from this one's (start that image), or by something else that holds the key (restore ${PKI_SEALED} from a backup of the volume and rotate the wrap key)"
  [ "${rc}" -eq 0 ] && [ -f "$3/ca.crt" ] && [ -f "$3/ca.key" ] \
    || fail "plane keys: ${PKI_SEALED} verified but could not be unpacked into $3 by uid $(id -u) (tar's or openssl's diagnostics above); check CONTROL_PLANE_RUN_DIR. Nothing on the volume was changed"
}

# pki_ca_conflict_fail: pki.sealed and plain files of two different cluster
# CAs are two different clusters' keys. Said the same way wherever it is found.
pki_ca_conflict_fail() {
  fail "plane keys: ${PKI_SEALED} and the plain files under ${PKI_VOLUME_DIR} hold two different cluster CAs, and this boot does not choose between them. Keep one: move the plain files out of ${PKI_VOLUME_DIR} to go on with the wrapped keys, or remove ${PKI_SEALED} and ${PKI_KEY_STAMP} to go on with the plain files"
}

# pki_seal_write KEY DIR OUT: write the persistent files of DIR to OUT as a
# pki-seal-v1 file and sync it. The ciphertext passes through the scratch
# directory, because the tag that goes in front of it is computed over it.
pki_seal_write() {
  local key="$1" src="$2" out="$3" ek mk tag f ct="${PKI_SCRATCH_DIR}/ciphertext"
  local -a files=()
  for f in ${PKI_PERSISTENT}; do
    [ ! -f "${src}/${f}" ] || files+=("${f}")
  done
  [ "${#files[@]}" -gt 0 ] || return 1
  ek="$(pki_subkey enc "${key}")" || return 1
  mk="$(pki_subkey mac "${key}")" || return 1
  tar -cf - -C "${src}" "${files[@]}" \
    | openssl enc -aes-256-ctr -pbkdf2 -md sha256 -iter "${PKI_SEAL_ITER}" -salt -pass fd:3 3< <(printf '%s\n' "${ek}") > "${ct}" \
    || return 1
  tag="$(pki_tag "${mk}" < "${ct}")" || return 1
  { printf '%s\n%s\n' "${PKI_SEAL_VERSION}" "${tag}"; cat "${ct}"; } > "${out}" || return 1
  chmod 600 "${out}" || return 1
  rm -f -- "${ct}"
  pki_sync "${out}"
}

# pki_digest DIR -> one SHA-256 over the persistent files of DIR: which exist
# and what each holds. It tells whether two directories hold the same keys; it
# stays in a shell variable and is never logged.
pki_digest() {
  local dir="$1" f
  for f in ${PKI_PERSISTENT}; do
    if [ -f "${dir}/${f}" ]; then
      printf '%s ' "${f}"
      sha256sum < "${dir}/${f}"
    else
      printf '%s absent\n' "${f}"
    fi
  done | sha256sum | cut -c1-64
}

# pki_plain_present DIR: DIR holds at least one of the persistent files.
pki_plain_present() {
  local f
  for f in ${PKI_PERSISTENT}; do
    [ ! -f "$1/${f}" ] || return 0
  done
  return 1
}

# pki_copy_persistent SRC DST: copy the persistent files that exist in SRC to
# DST, each to a temporary name and then moved into place, modes kept.
pki_copy_persistent() {
  local f
  for f in ${PKI_PERSISTENT}; do
    [ -f "$1/${f}" ] || continue
    cp -p "$1/${f}" "$2/${f}.tmp" || return 1
    mv -f "$2/${f}.tmp" "$2/${f}" || return 1
  done
  return 0
}

# pki_same_ca DIR: the cluster CA certificate under PKI_VOLUME_DIR is the one
# in DIR, or there is none on the volume. pki.sealed and plain files of two
# different CAs are two different clusters' keys; the callers stop there.
pki_same_ca() {
  [ -f "${PKI_VOLUME_DIR}/ca.crt" ] || return 0
  [ -f "$1/ca.crt" ] || return 1
  [ "$(sha256sum < "${PKI_VOLUME_DIR}/ca.crt")" = "$(sha256sum < "$1/ca.crt")" ]
}

# pki_plain_remove: remove the plane's plain key files from PKI_VOLUME_DIR,
# once pki.sealed holds them: everything bootstrap_pki writes there, by the
# shape of its names, the identities minted per boot, the serial files and
# half-written leftovers included. encryption.key stays (prepare_encryption);
# so does anything of another shape, which this script did not write. Returns
# 1 when a persistent file is still there afterwards.
pki_plain_remove() {
  local f
  for f in "${PKI_VOLUME_DIR}"/*; do
    [ -f "${f}" ] || [ -L "${f}" ] || continue
    case "${f##*/}" in
      encryption.key) ;;
      *.key|*.crt|*.srl|*.sans|*.pub|*.csr|*.tmp|tokens.csv) rm -f -- "${f}" || true ;;
    esac
  done
  for f in ${PKI_PERSISTENT}; do
    [ ! -e "${PKI_VOLUME_DIR}/${f}" ] || return 1
  done
  pki_sync "${PKI_VOLUME_DIR}"
  return 0
}

# pki_refuse_missing_sealed: stop a boot that would wrap (a wrap key is set,
# CONTROL_PLANE_PKI_UNWRAP is not true) when the PKI_KEY record holds a
# fingerprint and pki.sealed is not there. The record says this state root's
# keys were wrapped, so the file was lost or removed; adopting the plain files
# that happen to be under pki/, or generating new keys, would answer that with
# keys nobody chose. Whether plain files are present makes no difference. The
# record is written after pki.sealed is in place and, on the way back,
# removed before it (prepare_pki_store, seal_pki_store), so no interrupted
# boot of this script leaves the record without the file. Without a record
# (a first migration, a new plane) and without a wrap key this does nothing.
# Called from prepare_state_dir, so that it comes before that function's more
# general refusals, and from prepare_pki_store. The key is read from main's
# local through the dynamic scope and only tested for being set.
pki_refuse_missing_sealed() {
  local stamp
  [ -n "${PKI_WRAP_KEY:-}" ] && [ "${CONTROL_PLANE_PKI_UNWRAP}" != "true" ] && [ ! -f "${PKI_SEALED}" ] || return 0
  stamp="$(stamp_read "${PKI_KEY_STAMP}")"
  [[ "${stamp}" =~ ^[0-9a-f]{16}$ ]] || return 0
  fail "plane keys: ${PKI_KEY_STAMP} records wrapped keys but ${PKI_SEALED} is missing. The record names key ${stamp}. Restore pki.sealed from a backup of the volume; or, to accept the plain files now under ${PKI_VOLUME_DIR} (or new keys, on an empty state root), remove the PKI_KEY file (${PKI_KEY_STAMP}) and boot again"
}

# prepare_pki_store: step 1 of the order above. After prepare_state_dir (the
# state root is checked and the privileges are dropped), before bootstrap_pki
# and before anything reads a certificate.
prepare_pki_store() {
  local key="${PKI_WRAP_KEY:-}" prev="${PKI_WRAP_KEY_PREVIOUS:-}" fp="" prev_fp="" stamp recorded
  local copy="${PKI_SCRATCH_DIR}/sealed" out="${PKI_SCRATCH_DIR}/out" used f
  [ -z "${key}" ] || fp="$(key_fp "${key}")"
  [ -z "${prev}" ] || prev_fp="$(key_fp "${prev}")"
  PKI_WRAP_FP="${fp}"
  # The record is a file on the volume, not something this boot wrote, so it
  # is printed only when it has the shape of a fingerprint.
  stamp="$(stamp_read "${PKI_KEY_STAMP}")"
  if [[ "${stamp}" =~ ^[0-9a-f]{16}$ ]]; then
    recorded="key ${stamp}"
  else
    stamp=""
    recorded="a key this state root holds no usable record of (${PKI_KEY_STAMP})"
  fi
  # What an earlier supervisor left on this run dir (the native harness; a
  # container starts with an empty one).
  pki_work_sweep

  if [ ! -f "${PKI_SEALED}" ]; then
    if [ -z "${key}" ] || [ "${CONTROL_PLANE_PKI_UNWRAP}" = "true" ]; then
      # Plain files under CONTROL_PLANE_PKI_DIR, as before pki.sealed existed.
      # A key record without its file describes nothing any more.
      [ ! -e "${PKI_KEY_STAMP}" ] || rm -f -- "${PKI_KEY_STAMP}" 2>/dev/null || true
      [ -z "${prev}" ] || [ -n "${key}" ] \
        || log "WARNING: plane keys: CONTROL_PLANE_PKI_KEY_PREVIOUS is set without CONTROL_PLANE_PKI_KEY and is ignored; it only names the old key during a rotation"
      if [ -n "${key}" ]; then
        log "plane keys: stored unwrapped on the volume (CONTROL_PLANE_PKI_UNWRAP=true, nothing to unwrap); unset CONTROL_PLANE_PKI_UNWRAP to wrap them under CONTROL_PLANE_PKI_KEY"
      elif [ "${CONTROL_PLANE_REQUIRE_EXTERNAL_KEY}" = "true" ]; then
        log "WARNING: plane keys: stored unwrapped on the volume; set CONTROL_PLANE_PKI_KEY to wrap them"
      else
        log "plane keys: stored unwrapped on the volume; set CONTROL_PLANE_PKI_KEY to wrap them"
      fi
      return 0
    fi
    # The key is set and pki.sealed is absent. With a record of wrapped keys
    # that is a lost file, refused before anything is adopted or generated.
    pki_refuse_missing_sealed
    # Nothing is wrapped yet: a new plane, or plain files to migrate. Apart
    # from a stale pki.sealed.tmp, the volume is not written before
    # seal_pki_store.
    pki_seal_require_tools
    rm -f -- "${PKI_SEALED}.tmp"
    pki_private_dir "${PKI_WORK_DIR}"
    if pki_plain_present "${PKI_VOLUME_DIR}"; then
      pki_copy_persistent "${PKI_VOLUME_DIR}" "${PKI_WORK_DIR}" \
        || fail "plane keys: could not copy the existing keys from ${PKI_VOLUME_DIR} to ${PKI_WORK_DIR} by uid $(id -u) to wrap them; check CONTROL_PLANE_RUN_DIR. Nothing on the volume was changed"
      PKI_WRAP_CAUSE="migration"
    else
      PKI_WRAP_CAUSE="new"
    fi
    pki_use_work_dir
    PKI_WRAPPED=true
    return 0
  fi

  # pki.sealed exists: nothing below starts a plane without reading it.
  [ -n "${key}" ] \
    || fail "plane keys: stored wrapped under ${recorded}, in ${PKI_SEALED}, but CONTROL_PLANE_PKI_KEY is unset. Set CONTROL_PLANE_PKI_KEY to that key and redeploy"
  pki_seal_require_tools
  rm -f -- "${PKI_SEALED}.tmp"
  pki_private_dir "${PKI_SCRATCH_DIR}"
  # A copy under the run dir, so what is checked is what is unpacked.
  { cp -f "${PKI_SEALED}" "${copy}" && chmod 600 "${copy}"; } \
    || fail "plane keys: could not copy ${PKI_SEALED} to ${copy} by uid $(id -u); check CONTROL_PLANE_RUN_DIR and the mode of ${PKI_SEALED}"
  pki_sealed_tag "${copy}" >/dev/null \
    || fail "plane keys: ${PKI_SEALED} is not a ${PKI_SEAL_VERSION} file (cut short, or written in a format this image does not know). Restore it from a backup of the volume, or start the image that wrote it"
  if pki_sealed_verifies "${key}" "${copy}"; then
    used="${key}"
  elif [ -n "${prev}" ] && pki_sealed_verifies "${prev}" "${copy}"; then
    used="${prev}"
    PKI_WRAP_CAUSE="rotation"
  elif [ -n "${stamp}" ] && [ "${stamp}" != "${fp}" ] && [ "${stamp}" != "${prev_fp}" ]; then
    fail "plane keys: stored wrapped under key ${stamp}, in ${PKI_SEALED}, but CONTROL_PLANE_PKI_KEY has fingerprint ${fp}${prev_fp:+ (and CONTROL_PLANE_PKI_KEY_PREVIOUS ${prev_fp})}. Restore the right key, or pass the old one as CONTROL_PLANE_PKI_KEY_PREVIOUS to rotate"
  else
    fail "plane keys: ${PKI_SEALED} does not verify under CONTROL_PLANE_PKI_KEY (fingerprint ${fp})${prev_fp:+ nor under CONTROL_PLANE_PKI_KEY_PREVIOUS (${prev_fp})}; it is recorded as wrapped under ${recorded}. Either it was wrapped under another key (set that key), or the file was changed after it was written (restore it from a backup of the volume). Nothing was unpacked"
  fi

  if [ "${CONTROL_PLANE_PKI_UNWRAP}" = "true" ]; then
    # The way back: plain files in PKI_VOLUME_DIR first, read back, and only
    # then the record and pki.sealed go, the record first. A crash before the
    # removal leaves both, of the same CA, and the next boot does this again
    # or, with the setting off, keeps pki.sealed and removes the plain files;
    # a crash between the two removals leaves pki.sealed without its record,
    # which either boot handles the same way (the tag decides the key), and
    # never a record without pki.sealed, which a wrapping boot refuses
    # (pki_refuse_missing_sealed).
    pki_unpack_or_fail "${used}" "${copy}" "${out}"
    pki_same_ca "${out}" || pki_ca_conflict_fail
    # pki.sealed is what the plane last ran on: a persistent file it does not
    # hold (tokens.csv with the bearer token off) must not come back from an
    # older plain copy.
    for f in ${PKI_PERSISTENT}; do
      [ -f "${out}/${f}" ] || rm -f -- "${PKI_VOLUME_DIR}/${f}"
    done
    pki_copy_persistent "${out}" "${PKI_VOLUME_DIR}" \
      || fail "plane keys: could not write the unwrapped keys to ${PKI_VOLUME_DIR} by uid $(id -u); ${PKI_SEALED} was left in place"
    pki_sync "${PKI_VOLUME_DIR}"
    [ "$(pki_digest "${PKI_VOLUME_DIR}")" = "$(pki_digest "${out}")" ] \
      || fail "plane keys: the unwrapped keys under ${PKI_VOLUME_DIR} do not read back as written; ${PKI_SEALED} was left in place. Check the volume and redeploy"
    rm -f -- "${PKI_KEY_STAMP}"
    [ ! -e "${PKI_KEY_STAMP}" ] || fail "plane keys: could not remove ${PKI_KEY_STAMP} before removing ${PKI_SEALED}; ${PKI_SEALED} was left in place. Check the ownership and mode of ${CONTROL_PLANE_STATE_DIR}"
    # The record's removal reaches the disk before the sealed file's does: a
    # record without its file is refused (pki_refuse_missing_sealed).
    pki_sync "${CONTROL_PLANE_STATE_DIR}"
    rm -f -- "${PKI_SEALED}"
    [ ! -e "${PKI_SEALED}" ] || fail "plane keys: could not remove ${PKI_SEALED} after unwrapping it"
    pki_sync "${CONTROL_PLANE_STATE_DIR}"
    pki_work_sweep
    PKI_WRAP_CAUSE=""
    log "plane keys: unwrapped (CONTROL_PLANE_PKI_UNWRAP=true); they are plain files under ${PKI_VOLUME_DIR} again, and pki.sealed and its key record were removed. The plane runs unwrapped while the setting stays true; unset it, with CONTROL_PLANE_PKI_KEY set, to wrap them again"
    return 0
  fi

  # The working directory is made by the unpack itself, which wants it absent
  # or empty (pki_work_sweep removed an earlier one above).
  pki_unpack_or_fail "${used}" "${copy}" "${PKI_WORK_DIR}"
  PKI_UNSEALED_DIGEST="$(pki_digest "${PKI_WORK_DIR}")" \
    || fail "plane keys: could not read the unpacked keys under ${PKI_WORK_DIR}"
  rm -f -- "${copy}"
  # Plain files beside pki.sealed: a migration or an unwrap that was
  # interrupted after its copy was complete. Same CA: pki.sealed is the copy
  # that was read back before it was put in place, so the plain ones go.
  if pki_plain_present "${PKI_VOLUME_DIR}"; then
    pki_same_ca "${PKI_WORK_DIR}" || pki_ca_conflict_fail
    pki_plain_remove \
      || fail "plane keys: could not remove the plain copies of the wrapped keys from ${PKI_VOLUME_DIR} by uid $(id -u); check its ownership and mode"
    log "plane keys: removed the plain copies that an interrupted boot left under ${PKI_VOLUME_DIR}; pki.sealed holds the same keys"
  fi
  pki_use_work_dir
  PKI_WRAPPED=true
  [ "${PKI_WRAP_CAUSE}" != "rotation" ] \
    || log "rotating the plane-key wrap (${prev_fp} -> ${fp}); pki.sealed is written again under the new key before anything starts"
}

# pki_seal_commit KEY DIGEST: steps 3 and 4 of the order above. Returns 1 with
# the reason in PKI_SEAL_ERROR, and pki.sealed as it was, on any failure.
pki_seal_commit() {
  local key="$1" want="$2" tmp="${PKI_SEALED}.tmp" back="${PKI_SCRATCH_DIR}/readback"
  PKI_SEAL_ERROR="${PKI_SCRATCH_DIR} could not be prepared by uid $(id -u); check CONTROL_PLANE_RUN_DIR"
  pki_private_dir "${PKI_SCRATCH_DIR}" || return 1
  rm -rf -- "${back}" || return 1
  PKI_SEAL_ERROR="${tmp} could not be written by uid $(id -u) (tar's or openssl's diagnostics above); check the free space under ${CONTROL_PLANE_STATE_DIR}"
  rm -f -- "${tmp}" || return 1
  pki_seal_write "${key}" "${CONTROL_PLANE_PKI_DIR}" "${tmp}" || return 1
  PKI_SEAL_ERROR="${tmp} did not read back as written (its tag, or the files unpacked from it, differ from the working copy); check the volume"
  pki_sealed_verifies "${key}" "${tmp}" || return 1
  pki_sealed_extract "${key}" "${tmp}" "${back}" || return 1
  [ "$(pki_digest "${back}")" = "${want}" ] || return 1
  rm -rf -- "${back}"
  PKI_SEAL_ERROR="${tmp} could not be moved over ${PKI_SEALED} by uid $(id -u)"
  mv -f "${tmp}" "${PKI_SEALED}" || return 1
  pki_sync "${CONTROL_PLANE_STATE_DIR}"
  PKI_SEAL_ERROR=""
  return 0
}

# pki_classify_or_fail DIR: every entry of the working directory, dot names
# included, is named in PKI_PERSISTENT or PKI_PER_BOOT; *.tmp is ignored (a
# name ensure_ca or sign_cert was about to move into place). A file in
# neither list would not be in pki.sealed and would be gone at the next boot
# without a word, so it stops this one, before pki.sealed is written. The name
# is logged with anything outside [A-Za-z0-9._-] shown as "?".
pki_classify_or_fail() {
  local dir="$1" p n
  for p in "${dir}"/* "${dir}"/.[!.]* "${dir}"/..?*; do
    [ -e "${p}" ] || [ -L "${p}" ] || continue   # a pattern that matched nothing
    n="${p##*/}"
    case "${n}" in *.tmp) continue ;; esac
    pki_name_in "${PKI_PERSISTENT}" "${n}" || pki_name_in "${PKI_PER_BOOT}" "${n}" \
      || fail "plane keys: ${n//[!A-Za-z0-9._-]/?} in ${dir} is neither in PKI_PERSISTENT nor PKI_PER_BOOT; add it to one before it is lost at the next boot."
  done
  return 0
}

# seal_pki_store: steps 3 to 6 of the order above, right after bootstrap_pki
# and before anything starts. Does nothing unless this boot runs on the
# working directory. When nothing bootstrap_pki did changed a persistent file,
# the volume is not written at all.
seal_pki_store() {
  [ "${PKI_WRAPPED}" = "true" ] || return 0
  local key="${PKI_WRAP_KEY:-}" now
  [ -n "${key}" ] && [ -n "${PKI_WRAP_FP}" ] \
    || fail "plane keys: the wrap key is not available to write ${PKI_SEALED} (seal_pki_store must be called from main, after prepare_pki_store)"
  pki_classify_or_fail "${CONTROL_PLANE_PKI_DIR}"
  now="$(pki_digest "${CONTROL_PLANE_PKI_DIR}")" \
    || fail "plane keys: could not read the keys under ${CONTROL_PLANE_PKI_DIR} to wrap them"
  if [ -n "${PKI_WRAP_CAUSE}" ] || [ "${now}" != "${PKI_UNSEALED_DIGEST}" ]; then
    if ! pki_seal_commit "${key}" "${now}"; then
      rm -f -- "${PKI_SEALED}.tmp" 2>/dev/null || true
      fail "plane keys: could not write ${PKI_SEALED}: ${PKI_SEAL_ERROR}. What was on the volume before this boot is unchanged, and nothing was started"
    fi
    [ -n "${PKI_WRAP_CAUSE}" ] \
      || log "plane keys: pki.sealed written again (a certificate or the token file changed on this boot)"
  fi
  [ "$(stamp_read "${PKI_KEY_STAMP}")" = "${PKI_WRAP_FP}" ] || stamp_write "${PKI_KEY_STAMP}" "${PKI_WRAP_FP}"
  if [ "${PKI_WRAP_CAUSE}" = "migration" ]; then
    pki_plain_remove \
      || fail "plane keys: ${PKI_SEALED} holds the keys, but their plain copies could not be removed from ${PKI_VOLUME_DIR} by uid $(id -u); check its ownership and mode. The next boot tries again"
    log "plane keys: wrapped the existing keys under key ${PKI_WRAP_FP}; the plain copies were removed from the volume"
  fi
  rm -rf -- "${PKI_SCRATCH_DIR}" 2>/dev/null || true
  log "plane keys: stored wrapped on the volume (pki.sealed), key ${PKI_WRAP_FP}"
  # The other key. Without CONTROL_PLANE_ENCRYPTION_KEY (still in the
  # environment here; prepare_encryption takes it next) and without
  # CONTROL_PLANE_REQUIRE_EXTERNAL_KEY, which would refuse the boot,
  # prepare_encryption keeps or generates encryption.key as a plain file under
  # PKI_VOLUME_DIR: said once, beside the line above. Only tested for being
  # empty, in the shell.
  if [ "${CONTROL_PLANE_REQUIRE_EXTERNAL_KEY}" != "true" ] && [ -z "${CONTROL_PLANE_ENCRYPTION_KEY//[[:space:]]/}" ]; then
    log "plane keys: wrapped, but the encryption key is a plain file on the volume (${PKI_VOLUME_DIR}/encryption.key); supply CONTROL_PLANE_ENCRYPTION_KEY to keep it off."
  fi
}

# ------------------------------------------------------------------------------
# Step 1a: capacity (B5)
#
# etcd's quota must fit the volume; the database is defragmented when it is
# fragmented and snapshotted to the volume by a maintenance pass; a NOSPACE
# alarm is polled for and recovered from; every Go process gets a GOMEMLIMIT.
# After boot the pass runs in the background from the supervise loop, so a
# slow or hung etcd never blocks signal handling or death detection. See
# docs/architecture/control-plane.md, "Capacity: etcd quota, snapshots and
# memory".
# ------------------------------------------------------------------------------
# fs_bytes DIR -> "<total> <available>" bytes of the filesystem holding DIR.
fs_bytes() { df -Pk "$1" | awk 'NR==2{print $2*1024, $4*1024}'; }
mib() { printf '%s' "$(( $1 / 1048576 ))"; }

ETCD_QUOTA_MIN=104857600     # 100 MiB
ETCD_QUOTA_MAX=8589934592    # 8 GiB, etcd's own ceiling
check_capacity() {
  [[ "${CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL}" =~ ^[0-9]+$ ]] && [[ "${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP}" =~ ^[0-9]+$ ]] \
    || fail "CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL and CONTROL_PLANE_ETCD_SNAPSHOT_KEEP must be integers (got '${CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL}' / '${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP}')"
  local total avail how=""
  read -r total avail < <(fs_bytes "${CONTROL_PLANE_STATE_DIR}") && [[ "${total}" =~ ^[0-9]+$ ]] \
    || fail "cannot read the size of the filesystem under ${CONTROL_PLANE_STATE_DIR} (df)"
  # Disk-full under etcd is how databases get corrupted; the quota exists so
  # etcd refuses writes first. The other half of the volume is for the WAL, a
  # defrag copy and the snapshots.
  if [ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" = "auto" ]; then
    CONTROL_PLANE_ETCD_QUOTA_BYTES=$(( total / 2 / 1048576 * 1048576 ))
    [ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" -le 2147483648 ] || CONTROL_PLANE_ETCD_QUOTA_BYTES=2147483648
    [ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" -ge "${ETCD_QUOTA_MIN}" ] \
      || fail "the filesystem under ${CONTROL_PLANE_STATE_DIR} is $(mib "${total}") MiB; half of it is under the 100 MiB minimum etcd quota. Use a larger volume"
    how=" (auto)"
  else
    [[ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" =~ ^[0-9]+$ ]] \
      && [ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" -ge "${ETCD_QUOTA_MIN}" ] && [ "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" -le "${ETCD_QUOTA_MAX}" ] \
      || fail "CONTROL_PLANE_ETCD_QUOTA_BYTES must be 'auto' or an integer between ${ETCD_QUOTA_MIN} (100 MiB) and ${ETCD_QUOTA_MAX} (8 GiB), got '${CONTROL_PLANE_ETCD_QUOTA_BYTES}'"
    [ "${total}" -ge "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" ] \
      || fail "the filesystem under ${CONTROL_PLANE_STATE_DIR} is $(mib "${total}") MiB, smaller than CONTROL_PLANE_ETCD_QUOTA_BYTES ($(mib "${CONTROL_PLANE_ETCD_QUOTA_BYTES}") MiB): etcd would hit disk-full before its quota. Lower the quota, set it to auto, or use a larger volume"
    [ "${total}" -ge $(( CONTROL_PLANE_ETCD_QUOTA_BYTES * 2 )) ] \
      || log "WARNING: the filesystem under ${CONTROL_PLANE_STATE_DIR} ($(mib "${total}") MiB) is under twice the quota; a defrag copy and snapshots of a database at the quota would not fit"
  fi
  [ "${avail}" -ge "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" ] \
    || log "WARNING: only $(mib "${avail}") MiB free under ${CONTROL_PLANE_STATE_DIR}; etcd cannot grow to its quota ($(mib "${CONTROL_PLANE_ETCD_QUOTA_BYTES}") MiB) without filling the volume"
  log "etcd quota $(mib "${CONTROL_PLANE_ETCD_QUOTA_BYTES}") MiB${how} on a $(mib "${total}") MiB filesystem ($(mib "${avail}") MiB free); maintenance every ${CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL}s keeping ${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP} snapshot(s)"
}

# Share of the container memory limit each component gets as GOMEMLIMIT, in
# percent: 88 for the eight core processes plus 3 per composition function (94
# with the default two; four functions reach exactly 100 and a fifth fails the
# total check in detect_memory_limit), the rest for bash, the page cache and
# the terraform processes (which inherit their provider's value). The two
# Upjet providers fork terraform and get 10 each; provider-kubernetes and
# provider-helm hold client caches for the target clusters and get 6 each;
# the original five were lowered to make room (35/15/15/10/10 before). A
# function renders templates for one request at a time and idles at about
# 30 MiB RSS, hence the small share. Membership in CONTROL_PLANE_FUNCTIONS, not a name
# prefix, decides what a function is: a function called anything gets its 3%.
# GOMEMLIMIT is a soft limit: it makes a Go runtime collect harder as it
# approaches, not die. Prints the variable name and returns 1 on a malformed
# CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME> override.
GOMEMLIMIT_COMPONENTS="kube-apiserver etcd provider-upjet-railway kube-controller-manager crossplane provider-upjet-digitalocean provider-kubernetes provider-helm${FUNCTION_NAMES[*]+ ${FUNCTION_NAMES[*]}}"
GOMEMLIMIT_FUNCTION_MIN_BYTES=67108864   # 64 MiB: below it a function's GC never rests
gomemlimit_share() {
  local pct var ov f
  case "$1" in
    kube-apiserver)              pct=28 ;;
    etcd)                        pct=12 ;;
    provider-upjet-railway)      pct=10 ;;
    kube-controller-manager)     pct=7 ;;
    crossplane)                  pct=9 ;;
    provider-upjet-digitalocean) pct=10 ;;
    provider-kubernetes)         pct=6 ;;
    provider-helm)               pct=6 ;;
    *)
      pct=0
      for f in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
        [ "${f}" != "$1" ] || pct=3
      done ;;
  esac
  var="CONTROL_PLANE_GOMEMLIMIT_PCT_$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"
  ov="${!var:-}"
  if [ -n "${ov}" ]; then
    [[ "${ov}" =~ ^[0-9]+$ ]] && [ "${ov}" -le 100 ] || { printf '%s' "${var}"; return 1; }
    pct="${ov}"
  fi
  printf '%s' "${pct}"
}

MEMORY_LIMIT_BYTES=""
detect_memory_limit() {
  local v="${CONTROL_PLANE_MEMORY_LIMIT_BYTES}" src="CONTROL_PLANE_MEMORY_LIMIT_BYTES" n share sum=0 shares=""
  for n in ${GOMEMLIMIT_COMPONENTS}; do
    share="$(gomemlimit_share "${n}")" || fail "${share} must be a percentage (0-100)"
    sum=$(( sum + share )); shares="${shares}${shares:+, }${n} ${share}%"
  done
  # Over 100 the shares promise more than the container has; at the default 3%
  # each, four functions reach exactly 100 and the fifth is where that happens.
  [ "${sum}" -le 100 ] || fail "GOMEMLIMIT shares add up to ${sum}% (${shares}); keep the total at or under 100 (fewer functions in CONTROL_PLANE_FUNCTIONS, or lower CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME> overrides)"
  if [ -n "${v}" ]; then
    [[ "${v}" =~ ^[0-9]+$ ]] || fail "CONTROL_PLANE_MEMORY_LIMIT_BYTES must be an integer number of bytes, got '${v}'"
  else
    if [ -r /sys/fs/cgroup/memory.max ]; then
      v="$(cat /sys/fs/cgroup/memory.max)"; src="cgroup v2 memory.max"
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
      v="$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)"; src="cgroup v1 memory.limit_in_bytes"
    fi
    # "max" (v2) or a value near 2^63 (v1) is "unlimited".
    [[ "${v}" =~ ^[0-9]+$ ]] && [ "${v}" -lt 4611686018427387904 ] || v=""
  fi
  MEMORY_LIMIT_BYTES="${v}"
  if [ "${CONTROL_PLANE_GOMEMLIMIT_ENABLED}" != "true" ]; then
    log "GOMEMLIMIT disabled (CONTROL_PLANE_GOMEMLIMIT_ENABLED=false)"
  elif [ -z "${v}" ]; then
    log "WARNING: no container memory limit found (cgroup unlimited or not visible, CONTROL_PLANE_MEMORY_LIMIT_BYTES unset): GOMEMLIMIT not set. Pass CONTROL_PLANE_MEMORY_LIMIT_BYTES on platforms that do not expose the limit"
  else
    [ "${v}" -ge 1073741824 ] \
      || log "WARNING: memory limit is $(mib "${v}") MiB; the control plane was not tested under 1 GiB"
    # A function idles at about 30 MiB RSS; a GOMEMLIMIT under 64 MiB leaves
    # the GC running continuously against it. Warn rather than fail: the
    # function still works, only slower, and the fix is a bigger container.
    local fn fshare fbytes
    for fn in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
      fshare="$(gomemlimit_share "${fn}")"
      [ "${fshare}" -gt 0 ] || continue   # 0 means no GOMEMLIMIT for it
      fbytes=$(( v * fshare / 100 ))
      [ "${fbytes}" -ge "${GOMEMLIMIT_FUNCTION_MIN_BYTES}" ] \
        || log "WARNING: GOMEMLIMIT for ${fn} would be $(mib "${fbytes}") MiB (${fshare}% of $(mib "${v}") MiB), under the $(mib "${GOMEMLIMIT_FUNCTION_MIN_BYTES}") MiB a function needs to idle (about 30 MiB RSS) without collecting continuously; give the container more memory or raise CONTROL_PLANE_GOMEMLIMIT_PCT_$(printf '%s' "${fn}" | tr 'a-z-' 'A-Z_')"
    done
    log "memory limit $(mib "${v}") MiB (${src}); GOMEMLIMIT shares: ${shares}"
  fi
}

ETCD_SNAPSHOT_DIR="${CONTROL_PLANE_STATE_DIR}/snapshots"
ETCD_ENDPOINT="https://127.0.0.1:${CONTROL_PLANE_ETCD_CLIENT_PORT}"
ETCD_PEER_URL="https://127.0.0.1:${CONTROL_PLANE_ETCD_PEER_PORT}"
# The supervisor's own etcd client identity (minted every boot in bootstrap_pki).
# Set through a function because the paths are fixed when the array is built:
# pki_use_work_dir builds it again once CONTROL_PLANE_PKI_DIR points at the
# working directory of a plane whose keys are stored wrapped.
etcdctl_tls_set() {
  ETCDCTL_TLS=(--cacert="${CONTROL_PLANE_PKI_DIR}/etcd-ca.crt"
               --cert="${CONTROL_PLANE_PKI_DIR}/etcd-client-supervisor.crt" --key="${CONTROL_PLANE_PKI_DIR}/etcd-client-supervisor.key")
}
etcdctl_tls_set
# Long timeouts for the maintenance calls (a defrag or snapshot of a database
# near the quota), short ones for the probes that gate or poll. etcdctl keeps
# retrying a refused connection until the command timeout, so a pass against
# a dead etcd takes up to that long per call; it runs in the background.
etcdctl_maint() { "${CONTROL_PLANE_BIN_DIR}/etcdctl" --endpoints "${ETCD_ENDPOINT}" "${ETCDCTL_TLS[@]}" --dial-timeout 5s --command-timeout 180s "$@"; }
etcdctl_probe() { "${CONTROL_PLANE_BIN_DIR}/etcdctl" --endpoints "${ETCD_ENDPOINT}" "${ETCDCTL_TLS[@]}" --dial-timeout 2s --command-timeout 5s "$@"; }
# etcd wants TLS1.2/TLS1.3 where kube-apiserver wants VersionTLS12/VersionTLS13.
etcd_tls_min_version() { case "${CONTROL_PLANE_TLS_MIN_VERSION}" in VersionTLS13) echo TLS1.3 ;; *) echo TLS1.2 ;; esac; }
# etcd_status_field NAME -> the integer field NAME of `endpoint status`, or
# "" when etcd does not answer. Never fails: callers run under set -e.
etcd_status_field() {
  local v
  v="$(etcdctl_probe endpoint status -w json 2>/dev/null | grep -o "\"$1\":[0-9]*" | head -1 | cut -d: -f2 || true)"
  [[ "${v}" =~ ^[0-9]+$ ]] && printf '%s' "${v}" || true
}
etcd_alarms() { etcdctl_probe alarm list 2>/dev/null || true; }
# True when the alarm list holds nothing but NOSPACE, the one alarm this
# script may clear. CORRUPT and anything else stay raised for a human.
alarms_only_nospace() {
  [ -n "$1" ] && ! printf '%s\n' "$1" | grep 'alarm:' | grep -qv 'alarm:NOSPACE'
}

# The maintenance pass. Compaction is normally the API server's job (every 5
# min); under NOSPACE its compactor cannot write its bookkeeping key, so the
# pass compacts itself when an alarm is active. Defrag is what returns space
# to the filesystem; it stalls etcd and needs a copy's worth of free space,
# so it runs only when fragmented (or alarmed) and when the space is there.
# Then: prune to KEEP-1, snapshot, so the directory never exceeds KEEP. The
# boot pass skips the snapshot when one under an hour old exists, so a crash
# loop cannot rotate every good snapshot away. Every caller invokes this as
# `etcd_maintenance ... || ...`, which also turns errexit off inside it:
# nothing in here may take the supervisor down.
etcd_maintenance() {
  local reason="$1" before inuse frag after alarms avail f rev want n newest
  before="$(etcd_status_field dbSize)"; before="${before:-0}"
  inuse="$(etcd_status_field dbSizeInUse)"; inuse="${inuse:-${before}}"
  frag=$(( before - inuse )); [ "${frag}" -ge 0 ] || frag=0
  alarms="$(etcd_alarms)"
  if [ -n "${alarms}" ]; then
    rev="$(etcd_status_field revision)"
    if [ -n "${rev}" ]; then
      # Kubernetes tolerates a third-party compaction: watchers see one "too
      # old resource version" and re-list; the apiserver's own compactor
      # handles ErrCompacted.
      if etcdctl_maint compact --physical "${rev}" >/dev/null 2>&1; then
        log "etcd alarm active (${alarms}): compacted to revision ${rev} before defrag"
      else
        log "WARNING: etcd compaction to revision ${rev} failed (${reason})"
      fi
    fi
  fi
  read -r _ avail < <(fs_bytes "${CONTROL_PLANE_STATE_DIR}") || avail=0
  if [ -n "${alarms}" ] || [ "${frag}" -ge 104857600 ] || { [ "${before}" -gt 0 ] && [ $(( frag * 4 )) -ge "${before}" ]; }; then
    if [ "${avail}" -ge "${before}" ]; then
      etcdctl_maint defrag >/dev/null 2>&1 || log "WARNING: etcd defrag failed (${reason})"
    else
      log "WARNING: skipping etcd defrag: it needs $(mib "${before}") MiB free under ${CONTROL_PLANE_STATE_DIR} and only $(mib "${avail}") MiB is"
    fi
  fi
  after="$(etcd_status_field dbSize)"; after="${after:-${before}}"
  if [ -n "${alarms}" ]; then
    if ! alarms_only_nospace "${alarms}"; then
      log "WARNING: etcd alarm that is not NOSPACE, leaving it raised: ${alarms}"
    elif [ "${after}" -lt $(( CONTROL_PLANE_ETCD_QUOTA_BYTES * 9 / 10 )) ]; then
      if etcdctl_maint alarm disarm >/dev/null 2>&1; then
        log "etcd alarm cleared after defrag ($(mib "${after}") MiB in use): ${alarms}"
      else
        log "WARNING: could not disarm etcd alarm: ${alarms}"
      fi
    else
      log "WARNING: etcd alarm active with the database at $(mib "${after}") MiB of a $(mib "${CONTROL_PLANE_ETCD_QUOTA_BYTES}") MiB quota: ${alarms}. Writes are refused until space is freed: delete objects (the alarm poll recovers within 10 minutes); if the plane cannot boot, raise CONTROL_PLANE_ETCD_QUOTA_BYTES or restore a snapshot"
    fi
  fi
  mkdir -p "${ETCD_SNAPSHOT_DIR}"; chmod 700 "${ETCD_SNAPSHOT_DIR}"   # a default ACL can beat umask
  local -a snaps=()
  mapfile -t snaps < <(printf '%s\n' "${ETCD_SNAPSHOT_DIR}"/etcd-*.db | sort -r)
  [ -e "${snaps[0]:-}" ] || snaps=()
  if [ "${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP}" -eq 0 ]; then
    [ "${#snaps[@]}" -eq 0 ] || rm -f -- "${snaps[@]}"
    log "etcd maintenance (${reason}): db $(mib "${before}") -> $(mib "${after}") MiB; snapshots disabled (CONTROL_PLANE_ETCD_SNAPSHOT_KEEP=0)"
    return 0
  fi
  newest="${snaps[0]:-}"
  if [ "${reason}" = "boot" ] && [ -n "${newest}" ] \
     && [ $(( $(date +%s) - $(stat -c %Y "${newest}" 2>/dev/null || echo 0) )) -lt 3600 ]; then
    log "etcd maintenance (boot): db $(mib "${before}") -> $(mib "${after}") MiB; keeping $(basename "${newest}") (under an hour old) instead of a new snapshot"
    return 0
  fi
  n=$(( CONTROL_PLANE_ETCD_SNAPSHOT_KEEP - 1 ))
  [ "${#snaps[@]}" -le "${n}" ] || rm -f -- "${snaps[@]:${n}}"
  read -r _ avail < <(fs_bytes "${CONTROL_PLANE_STATE_DIR}") || avail=0
  # Headroom: the snapshot itself plus the database growing meanwhile.
  want=$(( after * 2 + 67108864 ))
  f="${ETCD_SNAPSHOT_DIR}/etcd-$(date -u +%Y%m%dT%H%M%SZ).db"
  if [ "${avail}" -lt "${want}" ]; then
    log "WARNING: skipping the etcd snapshot: $(mib "${avail}") MiB free under ${CONTROL_PLANE_STATE_DIR}, want $(mib "${want}") MiB"
  elif [ -e "${f}" ]; then
    log "etcd maintenance (${reason}): a snapshot was taken this same second, not taking another"
  elif etcdctl_maint snapshot save "${f}" >/dev/null 2>&1; then
    chmod 600 "${f}"
    log "etcd maintenance (${reason}): db $(mib "${before}") -> $(mib "${after}") MiB (fragmentation was $(mib "${frag}") MiB); snapshot $(basename "${f}") ($(mib "$(stat -c %s "${f}" || echo 0)") MiB), keeping ${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP}; $(mib "${avail}") MiB free"
  else
    rm -f -- "${f}" "${f}.part"
    log "WARNING: etcd snapshot save failed (${reason})"
  fi
}

# --initial-* flags are read only when the data directory is created, so a
# state root from before peer TLS still records http:// as the member's peer
# URL. Harmless for a single member, but keep the record true.
etcd_update_peer_url() {
  local line id urls
  line="$(etcdctl_probe member list 2>/dev/null | grep ', control-plane, ' | head -1)" || true
  [ -n "${line}" ] || return 0
  id="$(printf '%s' "${line}" | cut -d, -f1 | tr -d ' ')"
  urls="$(printf '%s' "${line}" | cut -d, -f4 | tr -d ' ')"
  [ "${urls}" != "${ETCD_PEER_URL}" ] || return 0
  if etcdctl_maint member update "${id}" --peer-urls="${ETCD_PEER_URL}" >/dev/null 2>&1; then
    log "etcd member peer URL updated from ${urls} to ${ETCD_PEER_URL}"
  else
    log "WARNING: could not update the etcd member peer URL from ${urls} to ${ETCD_PEER_URL}"
  fi
}

# After boot the pass runs as a background job so the supervise loop keeps
# its cadence; one at a time.
MAINT_PID=""
MAINTENANCE_LAST=0
MAINTENANCE_NOW=0
ALARM_PASS_LAST=0
run_maintenance() {
  local reason="$1"
  if [ -n "${MAINT_PID}" ] && kill -0 "${MAINT_PID}" 2>/dev/null; then
    log "etcd maintenance (${reason}): the previous pass (pid ${MAINT_PID}) is still running, not starting another"
    return 0
  fi
  ( etcd_maintenance "${reason}" || log "WARNING: etcd maintenance (${reason}) did not complete" ) &
  MAINT_PID=$!
  MAINTENANCE_LAST=$(date +%s)
}

# ------------------------------------------------------------------------------
# Step 1: etcd
# ------------------------------------------------------------------------------
start_etcd() {
  # Existence, ownership and mode of ${CONTROL_PLANE_ETCD_DATA_DIR} were checked in
  # prepare_state_dir.
  start_bg etcd "${CONTROL_PLANE_BIN_DIR}/etcd" \
    --name control-plane \
    --data-dir "${CONTROL_PLANE_ETCD_DATA_DIR}" \
    --listen-client-urls "https://127.0.0.1:${CONTROL_PLANE_ETCD_CLIENT_PORT}" \
    --advertise-client-urls "https://127.0.0.1:${CONTROL_PLANE_ETCD_CLIENT_PORT}" \
    --cert-file "${CONTROL_PLANE_PKI_DIR}/etcd-server.crt" \
    --key-file "${CONTROL_PLANE_PKI_DIR}/etcd-server.key" \
    --trusted-ca-file "${CONTROL_PLANE_PKI_DIR}/etcd-ca.crt" \
    --client-cert-auth \
    --listen-peer-urls "${ETCD_PEER_URL}" \
    --initial-advertise-peer-urls "${ETCD_PEER_URL}" \
    --initial-cluster "control-plane=${ETCD_PEER_URL}" \
    --peer-cert-file "${CONTROL_PLANE_PKI_DIR}/etcd-server.crt" \
    --peer-key-file "${CONTROL_PLANE_PKI_DIR}/etcd-server.key" \
    --peer-trusted-ca-file "${CONTROL_PLANE_PKI_DIR}/etcd-ca.crt" \
    --peer-client-cert-auth \
    --tls-min-version "$(etcd_tls_min_version)" \
    --initial-cluster-state new \
    --auto-compaction-retention 1 \
    --quota-backend-bytes "${CONTROL_PLANE_ETCD_QUOTA_BYTES}" \
    --log-level warn

  # Two gates. "serving" is satisfied by an etcd that answers, alarm or not,
  # so the maintenance pass gets a chance to clear a NOSPACE alarm left by
  # the previous run (endpoint health reports an alarmed member unhealthy,
  # which would otherwise wedge the boot). "healthy" then demands the real thing.
  wait_ready "etcd serving" "${CONTROL_PLANE_READY_TIMEOUT}" etcdctl_probe endpoint status
  etcd_update_peer_url
  etcd_maintenance boot || log "WARNING: etcd maintenance (boot) did not complete"
  # Healthy means no alarm. Booting on through a NOSPACE alarm was tried and
  # does not work: crossplane core init needs writes and fails five attempts
  # later with a worse message. So an alarm the pass could not clear (live
  # data above 90% of the quota, or CORRUPT) stops the boot here, with the
  # ways out.
  local t alarms
  for t in $(seq 1 30); do etcdctl_probe endpoint health >/dev/null 2>&1 && break; sleep 1; done
  if etcdctl_probe endpoint health >/dev/null 2>&1; then
    log "READY: etcd healthy (no alarm)"
  else
    alarms="$(etcd_alarms)"
    if alarms_only_nospace "${alarms}"; then
      fail "etcd is still under a NOSPACE alarm after compaction and defrag: live data fills over 90% of the $(mib "${CONTROL_PLANE_ETCD_QUOTA_BYTES}") MiB quota. Raise CONTROL_PLANE_ETCD_QUOTA_BYTES (the volume permitting) and redeploy, then delete objects; or restore an older snapshot from ${ETCD_SNAPSHOT_DIR}"
    fi
    fail "etcd is not healthy after maintenance (${alarms:-no alarm reported}); see ${CONTROL_PLANE_LOG_DIR}/etcd.log"
  fi
}

# ------------------------------------------------------------------------------
# Step 1b: encryption at rest and audit policy (B3)
#
# Files under CONTROL_PLANE_RUN_DIR, written each boot. See docs/architecture/control-plane.md.
#
# Every resource type the API server stores is encrypted at rest with one
# secretbox key: the built-in types and every custom resource, including the
# kinds of a provider or an XRD added later (the wildcard '*.*' in the
# EncryptionConfiguration covers them without a list to keep). The types in
# ENCRYPTION_EXEMPT are the exception: short-lived and rewritten constantly,
# they are stored as they are.
#
# Two stamps in the state root say what the data in etcd is under, and both
# move only after a complete, successful rewrite (finish_encryption):
#   ENCRYPTION        the fingerprint of the key every object was last
#                     rewritten under;
#   ENCRYPTION_SCOPE  the coverage it was last rewritten under
#                     (ENCRYPTION_SCOPE, below).
# A boot rewrites every stored object when either stamp is missing or differs
# from what this boot runs with: a new state root, a key rotation
# (CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS), or a state root last rewritten under
# a narrower coverage. The last case needs nothing from the operator: the key
# is the same, the objects are read as stored and written back encrypted.
#
# A coverage recorded on the volume that this image does not know (neither
# ENCRYPTION_SCOPE nor one of ENCRYPTION_SCOPE_EARLIER) stops the boot before
# etcd starts: it was written by another image, and a rewrite across a
# coverage this script cannot name would be a guess. A missing
# ENCRYPTION_SCOPE file is not that case: it reads as "not recorded yet" and
# the boot rewrites.
#
# CONTROL_PLANE_ENCRYPTION_REWRITE=skip is the recovery switch for a rewrite
# that cannot complete. It is honoured in exactly one case, the key stamp
# equal to the current key and only the coverage to record: nothing is
# rewritten and neither stamp moves, so every later boot asks again until the
# setting is removed. On a key rotation it is refused before etcd starts (the
# stored objects would stay under the previous key; swapping the two keys is
# the way to a boot that is not a rotation). With no key stamp at all it is
# ignored with a WARNING and the rewrite runs: only a completed rewrite writes
# the key stamp, and a state root that runs on without one has nothing for the
# next boot to check its key against.
# ------------------------------------------------------------------------------
key_fp() { printf '%s' "$1" | sha256sum | cut -c1-16; }
# Exactly the base64 of 32 bytes: 43 base64 characters and one '=' pad. Anything
# else (whitespace, extra lines, odd padding) is refused before it can reach the
# YAML below; the decode check is belt and braces.
key_ok() {
  [[ "$1" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
    && [ "$(printf '%s' "$1" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" = "32" ]
}

ENCRYPTION_CONFIG="${CONTROL_PLANE_RUN_DIR}/encryption-config.yaml"
ENCRYPTION_STAMP="${CONTROL_PLANE_STATE_DIR}/ENCRYPTION"
ENCRYPTION_SCOPE_STAMP="${CONTROL_PLANE_STATE_DIR}/ENCRYPTION_SCOPE"
# The name of the coverage this script configures: every resource type but
# ENCRYPTION_EXEMPT. Change the name whenever the coverage changes (a type
# leaves ENCRYPTION_EXEMPT, say), so that the next boot of every existing
# state root rewrites its objects under the new coverage, and add the old name
# to ENCRYPTION_SCOPE_EARLIER in the same change.
ENCRYPTION_SCOPE="all-v1"
# The earlier coverage names, space separated, that this script can rewrite
# from: every object stored under one of them is readable with the
# EncryptionConfiguration written below. None yet: before all-v1 no coverage
# was recorded, and a missing stamp needs no entry here. A recorded name that
# is neither ENCRYPTION_SCOPE nor listed here stops the boot
# (prepare_encryption).
ENCRYPTION_SCOPE_EARLIER=""
# Stored as they are, space separated, in the form the EncryptionConfiguration
# takes (resource, or resource.group): Events and Leases are short-lived and
# rewritten constantly. Events are named once: both API groups that serve them
# store them as the core "events", and kube-apiserver refuses a configuration
# that names the events.k8s.io group.
ENCRYPTION_EXEMPT="events leases.coordination.k8s.io"
# Resource types per kubectl call that names the objects to rewrite
# (encryption_rewrite_batch), and objects rewritten at a time
# (encryption_rewrite_listed): 4 requests at once is a load the API server
# does not notice, and enough to keep the rewrite of a few hundred objects
# well inside a boot.
ENCRYPTION_REWRITE_BATCH=20
ENCRYPTION_REWRITE_PARALLEL=4
ENCRYPTION_REWRAP=false
# true when this boot is a key rotation and nothing else asks for a rewrite:
# the one case in which swapping the two keys back boots without a rewrite
# (finish_encryption says so when the rewrite fails).
ENCRYPTION_SWAP_UNBLOCKS=false
# Why this boot rewrites, set with ENCRYPTION_REWRAP: "new" (no key stamp: a
# new state root, or one from before the stamp existed), "rotation" (the key
# stamp is the previous key) or "coverage" (the key stamp is the current key
# and only the coverage is not recorded). Empty when no rewrite is due.
# finish_encryption picks its advice by it.
ENCRYPTION_CAUSE=""
# true when CONTROL_PLANE_ENCRYPTION_REWRITE=skip is honoured on this boot
# (only ever with ENCRYPTION_CAUSE=coverage): finish_encryption then rewrites
# nothing and moves neither stamp.
ENCRYPTION_SKIP=false
# true when the rewrite will record ENCRYPTION_SCOPE on a state root that
# already holds data and has not recorded it: finish_encryption says once that
# there is no way back from that without a backup.
ENCRYPTION_SCOPE_NEW=false
ENCRYPTION_FP=""
# Counters of one rewrite (finish_encryption and its helpers).
ENCRYPTION_OBJECTS=0
ENCRYPTION_FAILED=0
# The pids of the rewrite jobs in flight (encryption_rewrite_listed), at most
# ENCRYPTION_REWRITE_PARALLEL; empty between two groups and outside a rewrite.
# Read by encryption_jobs_stop, which shutdown calls.
ENCRYPTION_JOBS=()

prepare_encryption() {
  # PKI_VOLUME_DIR, not CONTROL_PLANE_PKI_DIR: the generated key file stays
  # where it has always been, under the configured PKI directory on the volume,
  # also when the plane's own keys are stored wrapped and CONTROL_PLANE_PKI_DIR
  # points at their working directory (prepare_pki_store). It is not one of
  # the plane's identity keys and is not in pki.sealed: where it lives is
  # CONTROL_PLANE_REQUIRE_EXTERNAL_KEY's business. The two paths are the same
  # whenever the keys are stored as plain files.
  local key prev keyfile="${PKI_VOLUME_DIR}/encryption.key"
  key="$(printf '%s' "${CONTROL_PLANE_ENCRYPTION_KEY}" | tr -d '[:space:]')"
  prev="$(printf '%s' "${CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS}" | tr -d '[:space:]')"
  # Never let the key material reach the components' environments.
  unset CONTROL_PLANE_ENCRYPTION_KEY CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS
  if [ -z "${key}" ]; then
    if [ "${CONTROL_PLANE_REQUIRE_EXTERNAL_KEY}" = "true" ]; then
      fail "CONTROL_PLANE_ENCRYPTION_KEY is unset. Generate one with 'openssl rand -base64 32', store it in the platform's secret store (never on the volume), and pass it as CONTROL_PLANE_ENCRYPTION_KEY"
    fi
    if [ -f "${keyfile}" ]; then
      key="$(cat "${keyfile}")"
    else
      key="$(openssl rand -base64 32)"
      printf '%s' "${key}" > "${keyfile}"; chmod 600 "${keyfile}"
      log "generated an encryption key at ${keyfile}"
    fi
    log "WARNING: the encryption key lives at ${keyfile}, on the same volume as the data it protects; pass CONTROL_PLANE_ENCRYPTION_KEY from a secret store for a real deployment"
  fi
  key_ok "${key}" || fail "CONTROL_PLANE_ENCRYPTION_KEY must be exactly the base64 of 32 random bytes (openssl rand -base64 32)"
  [ -z "${prev}" ] || key_ok "${prev}" || fail "CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS must be exactly the base64 of 32 random bytes"
  [ "${prev}" != "${key}" ] || prev=""   # same key twice is not a rotation

  ENCRYPTION_FP="$(key_fp "${key}")"
  local prev_fp=""; [ -z "${prev}" ] || prev_fp="$(key_fp "${prev}")"
  local stored scope shown skip=false
  [ "${CONTROL_PLANE_ENCRYPTION_REWRITE}" != "skip" ] || skip=true
  stored="$(stamp_read "${ENCRYPTION_STAMP}")"
  scope="$(stamp_read "${ENCRYPTION_SCOPE_STAMP}")"
  # A recorded coverage this image does not know: stop before etcd starts.
  # Empty (no file, or an empty one) is "not recorded yet" and goes on to the
  # rewrite below; so does a name in ENCRYPTION_SCOPE_EARLIER. The value is a
  # file on the volume, not something this boot wrote, so it is printed only
  # when it has the shape of a coverage name.
  if [ -n "${scope}" ] && [ "${scope}" != "${ENCRYPTION_SCOPE}" ]; then
    case " ${ENCRYPTION_SCOPE_EARLIER} " in
      *" ${scope} "*) ;;
      *)
        shown="a value that is not a coverage name"
        if [[ "${scope}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ ]]; then shown="${scope}"; fi
        fail "encryption at rest: this state root was written under coverage ${shown} (${ENCRYPTION_SCOPE_STAMP}), which this image does not know; it knows ${ENCRYPTION_SCOPE}. Start the image that wrote it: this image does not rewrite a state root across a coverage it cannot name" ;;
    esac
  fi
  if [ -z "${stored}" ]; then
    ENCRYPTION_REWRAP=true   # first boot with encryption: rewrite whatever is stored
    ENCRYPTION_CAUSE="new"
  elif [ "${stored}" != "${ENCRYPTION_FP}" ]; then
    if [ -n "${prev}" ] && [ "${prev_fp}" = "${stored}" ]; then
      # A rotation is never skipped. With the two keys swapped the boot is no
      # longer one; whether the setting then has something to skip depends on
      # the coverage, so the message says which.
      if [ "${skip}" = "true" ]; then
        if [ "${scope}" = "${ENCRYPTION_SCOPE}" ]; then
          shown="and no rewrite is due on it, so remove CONTROL_PLANE_ENCRYPTION_REWRITE as well"
        else
          shown="and CONTROL_PLANE_ENCRYPTION_REWRITE=skip is honoured on it, because only coverage ${ENCRYPTION_SCOPE} is left to record"
        fi
        fail "CONTROL_PLANE_ENCRYPTION_REWRITE=skip cannot be honoured on this boot: it is a key rotation (${stored} -> ${ENCRYPTION_FP}), and a rotation cannot be skipped because the stored objects would stay under the previous key. Unset CONTROL_PLANE_ENCRYPTION_REWRITE to run the rotation. To boot without a rewrite instead, swap the two keys and redeploy (the old key as CONTROL_PLANE_ENCRYPTION_KEY, the new one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS): that boot is not a rotation, ${shown}"
      fi
      log "rotating the encryption key (${stored} -> ${ENCRYPTION_FP}); every stored object is re-encrypted once the API server is up"
      ENCRYPTION_REWRAP=true
      ENCRYPTION_CAUSE="rotation"
      [ "${scope}" != "${ENCRYPTION_SCOPE}" ] || ENCRYPTION_SWAP_UNBLOCKS=true
    else
      fail "The data in etcd was encrypted with key ${stored}, but CONTROL_PLANE_ENCRYPTION_KEY has fingerprint ${ENCRYPTION_FP}. Restore the right key, or pass the old one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS to rotate"
    fi
  elif [ "${scope}" != "${ENCRYPTION_SCOPE}" ]; then
    # Same key, but the state root was last rewritten under an earlier
    # coverage or before coverage was recorded: one rewrite brings every
    # stored object under this one. The one case the recovery switch is for:
    # with skip, finish_encryption says what was not done, and the line below,
    # which announces a rewrite, is not logged.
    ENCRYPTION_REWRAP=true
    ENCRYPTION_CAUSE="coverage"
    if [ "${skip}" = "true" ]; then
      ENCRYPTION_SKIP=true
    else
      log "encryption at rest: this state root has not been rewritten under coverage ${ENCRYPTION_SCOPE} yet; every stored object is rewritten under key ${ENCRYPTION_FP} once the API server is up"
    fi
  fi
  # The switch where it does not apply: said once, here, before etcd starts.
  if [ "${skip}" = "true" ]; then
    case "${ENCRYPTION_CAUSE}" in
      new) log "WARNING: encryption at rest: CONTROL_PLANE_ENCRYPTION_REWRITE=skip is ignored on this boot and the rewrite runs: this state root has no record of the key its objects are under (${ENCRYPTION_STAMP} is missing), and only a completed rewrite writes one. Remove the setting" ;;
      "")  log "encryption at rest: CONTROL_PLANE_ENCRYPTION_REWRITE=skip has no effect on this boot: no rewrite is due (key ${ENCRYPTION_FP} and coverage ${ENCRYPTION_SCOPE} are both recorded). Remove the setting, so that a later rewrite is not skipped unnoticed" ;;
    esac
  fi
  # Recording a coverage for the first time on a state root that already holds
  # data is one-way (finish_encryption says so before it starts). A state root
  # without etcd data has nothing an earlier image could go back to.
  if [ "${ENCRYPTION_REWRAP}" = "true" ] && [ "${ENCRYPTION_SKIP}" != "true" ] \
     && [ "${scope}" != "${ENCRYPTION_SCOPE}" ] && [ -d "${CONTROL_PLANE_ETCD_DATA_DIR}/member" ]; then
    ENCRYPTION_SCOPE_NEW=true
  fi

  # Two entries, and their order matters: kube-apiserver uses the first entry
  # that names a resource, so the exempt types are listed before the wildcard
  # (a type listed after a wildcard that covers it is refused as masked).
  # Under the wildcard: the current key first (every write uses it), the
  # previous key when rotating (reading only), then identity, so an object
  # that was stored before it was covered stays readable until it is rewritten.
  local exempt
  {
    printf 'apiVersion: apiserver.config.k8s.io/v1\nkind: EncryptionConfiguration\nresources:\n  - resources:\n'
    for exempt in ${ENCRYPTION_EXEMPT}; do printf '      - %s\n' "${exempt}"; done
    printf '    providers:\n      - identity: {}\n'
    printf "  - resources:\n      - '*.*'\n    providers:\n      - secretbox:\n          keys:\n"
    printf '            - name: key-%s\n              secret: %s\n' "${ENCRYPTION_FP}" "${key}"
    [ -z "${prev}" ] || printf '            - name: key-%s\n              secret: %s\n' "${prev_fp}" "${prev}"
    printf '      - identity: {}\n'
  } > "${ENCRYPTION_CONFIG}"
  chmod 600 "${ENCRYPTION_CONFIG}"
  log "encryption at rest: every resource type (all but ${ENCRYPTION_EXEMPT// /, }), secretbox, key ${ENCRYPTION_FP}${prev_fp:+ (+ previous ${prev_fp} for reading)}"
}

# ---- the rewrite (finish_encryption and its helpers) -------------------------
# How one object is rewritten: GET it from the API server and PUT the bytes
# that came back to the same path, one curl piped into the other. Nothing
# stands between the two: no client decodes the object, so no annotation, no
# field and no field ownership is added, changed or removed, and the object
# after the rewrite is the object before it (only its resourceVersion moves
# when the API server stores it again). The PUT carries the resourceVersion
# that was read, so a writer in between gives a 409, and that writer's write
# is already under the current key.
#
# Why an unchanged PUT is enough: kube-apiserver skips the storage write of
# an update whose content is unchanged only when what etcd holds was written
# with the first provider and key of the EncryptionConfiguration. Anything
# else it stores again, with the first provider and key; that is exactly the
# set of objects a rewrite is for, and an object already under the current
# key costs a read and no write.
#
# curl, not kubectl, for the per-object pair: it passes bytes through, it
# reports the HTTP status the decisions below are taken on, and a few hundred
# objects cost a few hundred short processes. It authenticates as the
# supervisor does everywhere else (the admin-internal certificate, by file).
#
# What is never printed, logged, written to a file or put on a command line:
# an object's body (it only ever crosses the pipe), and the API server's
# answer to a refused write (a validation message may quote field values;
# every response body goes to /dev/null). A failure is logged as "type
# namespace/name" and nothing more; with the audit log on, the API server's
# answer to each refused write is in it, at Metadata level, without a body.

# encryption_api CURL-ARGS...: one request to the API server on loopback as
# control-plane-internal. Quiet: curl's own diagnostics are dropped, callers
# decide on the HTTP status (-w) or the exit status (-f). -g: a path is taken
# literally, never as a curl glob. --path-as-is: nor does curl fold a "." or
# ".." segment, so the path requested is exactly the one built from the
# object's namespace and name (encryption_segment), whatever a name holds.
# --noproxy '*': the supervisor can run with proxy variables in its
# environment (HTTPS_PROXY, ALL_PROXY, set on the service or the host), and a
# request to the API server on loopback, with the admin certificate and an
# object in its body, must never be handed to one. (The components' readiness
# probes, such as the /healthz GETs in start_provider_helm, carry neither a
# credential nor a body and are written without it.)
encryption_api() {
  curl -s -g --path-as-is --noproxy '*' --max-time 120 \
    --cacert "${CONTROL_PLANE_PKI_DIR}/ca.crt" \
    --cert "${CONTROL_PLANE_PKI_DIR}/admin-internal.crt" \
    --key "${CONTROL_PLANE_PKI_DIR}/admin-internal.key" \
    "$@" 2>/dev/null
}

# encryption_segment VALUE: VALUE as one URL path segment, left in
# ENCRYPTION_SEGMENT. Nearly every name passes through as it is; any other
# printable ASCII character is percent-encoded. Returns 1 for an empty value
# or one that holds anything else (a control character, a non-ASCII
# character): a path built from a guess could answer 404 for an object that
# exists, and a 404 is read as "gone", so such a name is refused instead.
ENCRYPTION_SEGMENT=""
# Spelled out, not as ranges: a range can take in other letters under some
# locales, and those must reach the check below, not pass as they are.
ENCRYPTION_SEGMENT_PLAIN='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._~:-'
encryption_segment() {
  local s="$1" out="" c v i
  ENCRYPTION_SEGMENT=""
  [ -n "${s}" ] || return 1
  if [[ "${s}" != *[!${ENCRYPTION_SEGMENT_PLAIN}]* ]]; then ENCRYPTION_SEGMENT="${s}"; return 0; fi
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "${c}" in
      [${ENCRYPTION_SEGMENT_PLAIN}]) out+="${c}" ;;
      *)
        printf -v v '%d' "'${c}" 2>/dev/null || return 1
        if [ "${v}" -lt 32 ] || [ "${v}" -gt 126 ]; then return 1; fi
        printf -v c '%%%02X' "${v}"; out+="${c}" ;;
    esac
  done
  ENCRYPTION_SEGMENT="${out}"
}

# encryption_rewrite_object PATH (the object's own API path): 0 when the
# object is stored under the current key or is gone, 1 after 3 attempts.
#   * the PUT answered 2xx: written back;
#   * otherwise the object is read once more, status only. 404: deleted
#     meanwhile, nothing left to rewrite. Still there after a 409: another
#     writer stored it after our read, under the current key, so it is done;
#   * anything else (a refusal, an API server that does not answer, a read
#     that failed, in which case no PUT was sent): the next attempt, 1 s
#     later.
#
# No PUT without a successful GET, and still no body held anywhere: the GET
# runs with -f, so curl writes nothing to the pipe for an error answer, and
# the stage between the two curls starts the PUT only once a first byte has
# arrived and is the "{" every JSON object opens with. That one byte is the
# only thing ever read into a variable; it is compared with the constant and
# the constant is what is written on, followed by the rest of the pipe
# untouched (cat). A GET that failed, was refused or sent nothing therefore
# leaves the PUT unsent and the status empty, and the re-read below decides.
# An error answer cannot be written back: -f keeps it off the pipe, and the
# API server would refuse a Status object PUT to another kind's path anyway.
# (Asking for the status first with a second, status-only GET was the other
# way; it adds a request per object and still cannot vouch for the GET that
# feeds the pipe.)
encryption_rewrite_object() {
  local url="https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}$1" attempt put seen first
  for attempt in 1 2 3; do
    put="$(encryption_api -f "${url}" \
             | { first=""
                 if IFS= read -r -N 1 first && [ "${first}" = "{" ]; then
                   { printf '{'; cat; } \
                     | encryption_api -X PUT -H 'Content-Type: application/json' -H 'Expect:' \
                         --data-binary @- -o /dev/null -w '%{http_code}' "${url}"
                 else
                   cat >/dev/null
                 fi; })" || true
    case "${put}" in 2??) return 0 ;; esac
    seen="$(encryption_api -o /dev/null -w '%{http_code}' "${url}")" || true
    case "${seen}" in
      404) return 0 ;;
      200) [ "${put}" != "409" ] || return 0 ;;
    esac
    if [ "${attempt}" -lt 3 ]; then sleep 1; fi
  done
  return 1
}

# encryption_rewrite_listed LISTING: rewrite every object named in LISTING,
# one "apiVersion kind namespace/name" line each (/name when cluster-scoped),
# as encryption_rewrite_batch reads them. Names only: no body is in it.
#
# BATCH is what the listing was made for, as encryption_rewrite_batch got it.
#
# The path of an object comes from encryption_path, the collection path of
# each enumerated type keyed by the type's own name (the name kubectl lists
# it by, unique per resource), never by what an object says of itself:
#   * BATCH is one type: every object listed is of that type, and its path is
#     that type's. Its apiVersion and kind are not consulted;
#   * BATCH is several types: an object carries no resource name, only
#     apiVersion and kind, so its type is found in encryption_kind_type,
#     which holds a pair only when exactly one enumerated type has it
#     (finish_encryption lists the types that share a pair one by one, so
#     they never reach this branch), and the type found must be one of BATCH.
# Both maps are locals of finish_encryption, read here through bash's dynamic
# scope: they describe one rewrite and are gone with it, and a sourced copy
# of this script (the harness) is left no state. Hence the lower-case names;
# the upper-case ENCRYPTION_* names are the script's globals.
# A line that resolves to no type, or to one outside BATCH, or whose name
# cannot be put in a path (encryption_segment), counts as a failure: an
# object is never skipped quietly, and never looked for under another type's
# path, where a 404 would read as "gone".
#
# Objects are rewritten ENCRYPTION_REWRITE_PARALLEL at a time, as plain
# background jobs of this shell that are all waited for before the next
# group starts, so no more than that many requests are open at once and
# every result is collected by pid. Each job touches one object and nothing
# else; the counters are updated here, in the parent. The pids of the group
# in flight are in ENCRYPTION_JOBS for encryption_jobs_stop.
encryption_rewrite_listed() {
  local batch="$2" line av rest kind ref base tname ns name path i j n
  local -a paths=() labels=() pids=()
  # Read by line, not split on blanks: a name is one line whatever it holds.
  while IFS= read -r line <&3; do
    [ -n "${line}" ] || continue
    av="${line%% *}"; rest="${line#* }"; kind="${rest%% *}"; ref="${rest#* }"
    ns="${ref%%/*}"; name="${ref#*/}"
    case "${batch}" in
      *,*)
        tname="${encryption_kind_type[${av} ${kind}]:-}"
        case ",${batch}," in *",${tname:-,},"*) ;; *) tname="" ;; esac ;;
      *) tname="${batch}" ;;
    esac
    base=""
    [ -z "${tname}" ] || base="${encryption_path[${tname}]:-}"
    if [ -z "${base}" ]; then
      ENCRYPTION_FAILED=$((ENCRYPTION_FAILED+1))
      log "WARNING: encryption at rest: an object was listed that could not be matched to one of the resource types it was listed for; it was not rewritten"
      continue
    fi
    path="${base%/*}"
    if [ -n "${ns}" ]; then
      if ! encryption_segment "${ns}"; then
        ENCRYPTION_FAILED=$((ENCRYPTION_FAILED+1))
        log "WARNING: encryption at rest: an object of ${tname} is in a namespace whose name cannot be put in an API path; it was not rewritten"
        continue
      fi
      path+="/namespaces/${ENCRYPTION_SEGMENT}"
    fi
    if ! encryption_segment "${name}"; then
      ENCRYPTION_FAILED=$((ENCRYPTION_FAILED+1))
      log "WARNING: encryption at rest: an object of ${tname} has a name that cannot be put in an API path (empty, or not printable ASCII); it was not rewritten"
      continue
    fi
    path+="/${base##*/}/${ENCRYPTION_SEGMENT}"
    paths+=("${path}"); labels+=("${tname} ${ref#/}")
  done 3<<< "$1"

  n="${#paths[@]}"; i=0
  while [ "${i}" -lt "${n}" ]; do
    pids=()
    for (( j=i; j<n && j<i+ENCRYPTION_REWRITE_PARALLEL; j++ )); do
      encryption_rewrite_object "${paths[$j]}" &
      pids+=("$!")
      ENCRYPTION_JOBS+=("$!")
    done
    for (( j=0; j<${#pids[@]}; j++ )); do
      if wait "${pids[$j]}"; then
        ENCRYPTION_OBJECTS=$((ENCRYPTION_OBJECTS+1))
      else
        ENCRYPTION_FAILED=$((ENCRYPTION_FAILED+1))
        log "WARNING: encryption at rest: could not rewrite ${labels[$((i+j))]} after 3 attempts"
      fi
    done
    ENCRYPTION_JOBS=()
    i=$((i+ENCRYPTION_REWRITE_PARALLEL))
  done
  return 0
}

# encryption_stop_tree PID: TERM a process and everything below it, each by
# its own pid. The children are read before the parent is signalled (once it
# is gone they belong to init and are no longer found under it), and the
# parent goes first, so it cannot start the next request while its children
# are being stopped. Never fails.
encryption_stop_tree() {
  local pid="$1" children child
  children="$(pgrep -P "${pid}" 2>/dev/null || true)"
  kill -TERM "${pid}" 2>/dev/null || true
  for child in ${children}; do encryption_stop_tree "${child}"; done
  return 0
}

# encryption_jobs_stop: stop the rewrite jobs in flight, for shutdown. A TERM
# or INT that reaches the supervisor during a rewrite interrupts the wait in
# encryption_rewrite_listed and runs shutdown, which knows the components
# (PIDS) and nothing of these jobs: each is a subshell of this script with a
# pipeline of two curls under it, in the supervisor's own process group, with
# no trap of its own. Left alone they would go on after the supervisor is
# gone, until their requests fail against the stopped API server or reach
# --max-time. Only the pids recorded in ENCRYPTION_JOBS and what runs under
# them are signalled; they are this shell's own unwaited children, so a pid
# cannot have been reused. Nothing is waited for, so the shutdown is not
# delayed; whatever a race leaves behind is bounded by curl's --max-time.
encryption_jobs_stop() {
  local pid
  for pid in ${ENCRYPTION_JOBS[@]+"${ENCRYPTION_JOBS[@]}"}; do
    encryption_stop_tree "${pid}"
  done
  ENCRYPTION_JOBS=()
  return 0
}

# encryption_rewrite_batch TYPE[,TYPE...]: rewrite every object of the listed
# types. kubectl is used for the one thing it is good at here, and only that:
# one call names every object of the whole batch (apiVersion, kind, namespace
# and name; kubectl prints nothing else of them), so a plane with a few
# hundred types, most of them empty, costs a call per batch and not per type.
# The objects themselves never pass through kubectl: each is rewritten by
# encryption_rewrite_listed, and counted only on its own result. The batch is
# passed on with the listing: it is what tells which type an object is of.
#
# A list that fails is retried type by type, so one type that cannot be
# listed is named and the others of its batch still go through. A single type
# whose list fails counts as one failure (a wrong key on data no stamp
# describes shows up here, as a decryption error); an empty list is a valid
# result.
encryption_rewrite_batch() {
  local batch="$1" listing type
  if listing="$(kc get "${batch}" -A --request-timeout=120s -o jsonpath='{range .items[*]}{.apiVersion}{" "}{.kind}{" "}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null)"; then
    [ -z "${listing}" ] || encryption_rewrite_listed "${listing}" "${batch}"
    return 0
  fi
  case "${batch}" in
    *,*) for type in ${batch//,/ }; do encryption_rewrite_batch "${type}"; done ;;
    *)
      ENCRYPTION_FAILED=$((ENCRYPTION_FAILED+1))
      log "WARNING: encryption at rest: could not list ${batch} to rewrite its objects" ;;
  esac
  return 0
}

# encryption_types: print, one per line, every resource type whose objects the
# rewrite must cover, Secrets excepted (finish_encryption takes them first),
# as "type apiVersion kind plural": type is the name kubectl takes
# (plural.group, or the bare plural in the core group), apiVersion the
# group's preferred version, the one kubectl lists the type in, and with
# kind what an object's path is found by. Any served version will do for the
# rewrite: whichever version a write arrives in, the API server stores the
# object in the type's storage version.
# The source is the API server's own discovery: the types that can be listed,
# read and updated. That filter drops what is never stored (the review and
# binding kinds take create only, componentstatuses cannot be updated) and
# keeps every stored type, since every stored type is served with all three
# verbs. Subresources are not listed and need no pass: status and scale live
# in their parent object. Left out here: ENCRYPTION_EXEMPT, and
# events.events.k8s.io, the second name of the exempt core events.
#
# Completeness is checked, not assumed: every established CRD must appear in
# that list, or its objects would be skipped and the stamps moved over them.
# Discovery can trail the API server's readiness by a moment, so both reads
# are retried for about 30 s. Returns 1, with a WARNING that says which half
# failed, when the list cannot be trusted; the caller fails the boot.
encryption_types() {
  local listed="" crds="" missing="" attempt type av kind plural
  for attempt in $(seq 1 10); do
    missing=""
    # The table, without its header: NAME [SHORTNAMES] APIVERSION NAMESPACED
    # KIND. SHORTNAMES may be empty, so the columns are taken from the right;
    # a row that does not end "... <apiVersion> true|false <kind>" makes the
    # whole read fail (awk exits 1) instead of dropping a type.
    if listed="$(set -o pipefail
                 kc api-resources --verbs=list,get,update --no-headers --request-timeout=30s 2>/dev/null \
                   | awk 'NF >= 4 && ($(NF-1) == "true" || $(NF-1) == "false") {
                            av = $(NF-2); g = ""
                            if (index(av, "/")) { g = av; sub(/\/.*$/, "", g) }
                            print (g == "" ? $1 : $1 "." g), av, $NF, $1
                            next
                          }
                          { bad = 1 }
                          END { exit bad }')" && [ -n "${listed}" ] \
       && crds="$(kc get crd --request-timeout=60s -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{$n := .metadata.name}}{{range .status.conditions}}{{if and (eq .type "Established") (eq .status "True")}}{{$n}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}' 2>/dev/null)"; then
      missing="$(printf '%s\n' "${crds}" | sed '/^$/d' | grep -vxF -f <(printf '%s\n' "${listed}" | cut -d' ' -f1) | tr '\n' ' ' || true)"
      if [ -z "${missing}" ]; then
        while IFS=' ' read -r type av kind plural <&3; do
          [ -n "${type}" ] || continue
          # These become kubectl arguments, part of a comma list and of a URL
          # path.
          if ! [[ "${type}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
             || ! [[ "${av}" =~ ^([a-z0-9]([a-z0-9.-]*[a-z0-9])?/)?[a-z0-9]+$ ]] \
             || ! [[ "${kind}" =~ ^[A-Za-z][A-Za-z0-9]*$ ]] \
             || ! [[ "${plural}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
            log "WARNING: encryption at rest: the API server lists a resource type whose name, version or kind is not a plain one; not rewriting on a list that cannot be trusted"
            return 1
          fi
          case " ${ENCRYPTION_EXEMPT} events.events.k8s.io secrets " in *" ${type} "*) continue ;; esac
          printf '%s %s %s %s\n' "${type}" "${av}" "${kind}" "${plural}"
        done 3<<< "${listed}"
        return 0
      fi
    else
      listed=""
    fi
    if [ "${attempt}" -lt 10 ]; then sleep 3; fi
  done
  if [ -z "${listed}" ]; then
    log "WARNING: encryption at rest: could not read the API server's resource types (kubectl api-resources) or its CRDs after 10 attempts"
  else
    log "WARNING: encryption at rest: the API server's discovery still does not list these established CRD(s) after 10 attempts: ${missing}"
  fi
  return 1
}

# After the API server is ready, when prepare_encryption asked for it (a new
# state root, a key rotation, or a state root not yet rewritten under this
# coverage): rewrite every stored object of every encrypted type, then move
# both stamps.
#
# Order: Secrets first, alone, so a run that stops half-way has already
# brought the most sensitive type under the current key; and a wrong key on
# data no stamp describes fails here, on the first list, before anything else
# is tried. Then every other type, ENCRYPTION_REWRITE_BATCH at a time.
#
# Why here, before any controller: nothing else is writing, so no 409s; the
# CRDs of an earlier boot are served (the API server reads them from etcd),
# their controllers are not needed for a write that changes nothing; and the
# supervisor's identity (control-plane-internal) is admitted by all three
# admission policies in CONTROL_PLANE_MANIFESTS_DIR (two match the applier
# group only, the one door names this identity). Webhooks are the open case:
# with CONTROL_PLANE_ENABLE_WEBHOOKS=true the configurations of an earlier
# boot are in etcd and nothing serves them yet, which has not been run; a
# WARNING says so before the rewrite starts.
#
# Any failure fails the boot with both stamps where they were, so the next
# boot runs the whole rewrite again; what the failed run already rewrote
# costs the next one a read and no write. The FATAL names the way to a
# running plane meanwhile, by ENCRYPTION_CAUSE; for a rewrite that only has
# the coverage to record it is CONTROL_PLANE_ENCRYPTION_REWRITE=skip, which
# makes this function return before it touches anything.
#
# A TERM or INT during the rewrite: shutdown stops the jobs in flight
# (encryption_jobs_stop) and neither stamp has moved.
#
# What a rewrite does not reach, by design of etcd and of this plane: earlier
# revisions of an object stay in etcd until its next compaction (the API
# server compacts every 5 minutes) and their pages until a defrag; the
# snapshots under CONTROL_PLANE_STATE_DIR/snapshots taken before the rewrite
# hold the data as it was then, until the maintenance pass rotates them out;
# and the API server's own bookkeeping keys that have no REST API (its address
# lease, the allocation maps) are written back by the API server itself, not
# from here.
finish_encryption() {
  [ "${ENCRYPTION_REWRAP}" = "true" ] || return 0
  # The recovery switch, honoured (prepare_encryption allows it only with the
  # key stamp equal to the current key): nothing is rewritten, neither stamp
  # moves, and this one line says what state that leaves.
  if [ "${ENCRYPTION_SKIP}" = "true" ]; then
    log "WARNING: encryption at rest: CONTROL_PLANE_ENCRYPTION_REWRITE=skip, so the stored objects were not rewritten and coverage ${ENCRYPTION_SCOPE} is not recorded; objects written from now on are encrypted, earlier ones stay as they were. Remove the setting once the cause of the failed rewrite is gone: the next boot then runs the rewrite"
    return 0
  fi
  # ntypes starts at 1: Secrets, taken first, are not in encryption_types.
  local started types type av kind plural ntypes=1 retry_note swap_note way key other
  # all: every enumerated type, in order. batch: those listed
  # ENCRYPTION_REWRITE_BATCH at a time. alone: those listed one by one.
  local -a all=() batch=() alone=()
  # Read by encryption_rewrite_listed (same shell, so it sees these locals;
  # the reason for locals and for the names is given there).
  #   encryption_path       type name -> the type's collection path;
  #   encryption_kind_type  "apiVersion kind" -> the one type that has that
  #                         pair, or empty when more than one does;
  #   encryption_alone      the types that share their pair with another
  #                         (a set: type name -> 1).
  local -A encryption_path=() encryption_kind_type=() encryption_alone=()
  started="$(date +%s)"
  ENCRYPTION_OBJECTS=0; ENCRYPTION_FAILED=0
  # The same sentences close every failure below: what state the stamps are
  # in, and the way to a running plane before the cause is removed, which
  # depends on why this boot rewrites (ENCRYPTION_CAUSE):
  #   * a rotation with the coverage recorded: swap the two keys. The stamp
  #     then matches the key again, so that boot asks for no rewrite, writes
  #     under the old key and still reads what this run already stored under
  #     the new one;
  #   * a rotation with the coverage still to record: swap the two keys and
  #     set the recovery switch, since the swapped boot is no longer a
  #     rotation but still asks for the coverage rewrite;
  #   * the key unchanged, the coverage to record: the recovery switch alone;
  #   * no key stamp: none. The switch is not honoured there
  #     (prepare_encryption), so the rewrite has to complete.
  # Staying swapped is not a place to rest, and both swap notes say so.
  retry_note="Neither encryption stamp was moved, so the next boot runs the whole rewrite again."
  swap_note="While the keys are swapped, new writes go under the old key again, so for a rotation made because the old key may be known to someone else, remove the cause and complete the rotation rather than staying swapped."
  case "${ENCRYPTION_CAUSE}" in
    rotation)
      if [ "${ENCRYPTION_SWAP_UNBLOCKS}" = "true" ]; then
        retry_note="${retry_note} To get a running plane before the cause is removed, swap the two keys and redeploy: the old key as CONTROL_PLANE_ENCRYPTION_KEY, the new one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS. That boot does not rewrite and reads objects under either key; remove the cause there, then swap the keys back to finish the rotation. ${swap_note} Keep both keys set until a boot completes it"
      else
        retry_note="${retry_note} To get a running plane before the cause is removed, swap the two keys (the old key as CONTROL_PLANE_ENCRYPTION_KEY, the new one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS), set CONTROL_PLANE_ENCRYPTION_REWRITE=skip and redeploy: with the keys swapped that boot is not a rotation, and the setting leaves out the rewrite that coverage ${ENCRYPTION_SCOPE} still asks for. It reads objects under either key; remove the cause there, then swap the keys back and unset CONTROL_PLANE_ENCRYPTION_REWRITE to finish the rotation. ${swap_note} Keep both keys set until a boot completes it"
      fi
      way="the FATAL of a failed rewrite names the way to a running plane (it starts with swapping the two keys, because this boot is a key rotation)" ;;
    coverage)
      retry_note="${retry_note} To get a running plane before the cause is removed, set CONTROL_PLANE_ENCRYPTION_REWRITE=skip and redeploy: that boot does not rewrite and moves neither stamp, so the cause can be removed there. Unset it afterwards: the next boot then runs the rewrite. Keep CONTROL_PLANE_ENCRYPTION_KEY as it is (and CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, when set)"
      way="CONTROL_PLANE_ENCRYPTION_REWRITE=skip boots the plane without the rewrite, so the webhook can be dealt with there" ;;
    *)
      retry_note="${retry_note} CONTROL_PLANE_ENCRYPTION_REWRITE=skip is not honoured on a state root with no key recorded, so the cause named above has to be removed: the boot completes once the API server lists every type and accepts every object written back unchanged; keep CONTROL_PLANE_ENCRYPTION_KEY as it is (and CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, when set)"
      way="CONTROL_PLANE_ENCRYPTION_REWRITE=skip is not honoured on a state root with no key recorded, so the webhook configuration has to be dealt with before the boot can complete" ;;
  esac

  # Said once, before the first object is touched.
  if [ "${ENCRYPTION_SCOPE_NEW}" = "true" ]; then
    log "encryption at rest: this rewrite records coverage ${ENCRYPTION_SCOPE} on this state root for the first time. Once it completes, an image from before this coverage can no longer read the state root; going back needs a backup taken before this boot"
  fi
  if [ "${CONTROL_PLANE_ENABLE_WEBHOOKS}" = "true" ]; then
    log "WARNING: encryption at rest: CONTROL_PLANE_ENABLE_WEBHOOKS=true and a rewrite of every stored object is about to run. Admission and conversion webhooks are not served yet at this point of the boot (Crossplane starts later), so a webhook that fails closed can refuse the rewrite; this combination has not been run. If it does, ${way}"
  fi

  encryption_path["secrets"]="/api/v1/secrets"; encryption_kind_type["v1 Secret"]="secrets"
  encryption_rewrite_batch secrets
  [ "${ENCRYPTION_FAILED}" -eq 0 ] \
    || fail "encryption at rest: ${ENCRYPTION_FAILED} failure(s) while listing or rewriting Secrets under key ${ENCRYPTION_FP} (each is a WARNING above; ${ENCRYPTION_OBJECTS} rewritten); no other resource type was attempted. If no Secret can be listed, CONTROL_PLANE_ENCRYPTION_KEY is not the key the data in etcd is under: restore the right key. ${retry_note}"

  types="$(encryption_types)" \
    || fail "encryption at rest: could not establish the list of resource types to rewrite (see the WARNING above). ${retry_note}"
  while IFS=' ' read -r type av kind plural <&3; do
    [ -n "${type}" ] || continue
    case "${av}" in
      */*) encryption_path["${type}"]="/apis/${av}/${plural}" ;;
      *)   encryption_path["${type}"]="/api/${av}/${plural}" ;;
    esac
    # Two types with one apiVersion and kind (an aggregated API can serve
    # such a pair) cannot be told apart in a listing of several types: both
    # leave the pair's entry empty and are listed alone, where the type is
    # known from the call itself.
    key="${av} ${kind}"
    if [ -n "${encryption_kind_type[${key}]+set}" ]; then
      other="${encryption_kind_type[${key}]}"
      [ -z "${other}" ] || encryption_alone["${other}"]=1
      encryption_alone["${type}"]=1
      encryption_kind_type["${key}"]=""
    else
      encryption_kind_type["${key}"]="${type}"
    fi
    all+=("${type}"); ntypes=$((ntypes+1))
  done 3<<< "${types}"
  for type in ${all[@]+"${all[@]}"}; do
    if [ -n "${encryption_alone[${type}]:-}" ]; then alone+=("${type}"); else batch+=("${type}"); fi
  done
  # Every path is known before the first batch: a batch lists by type name,
  # and each object it names is matched to one of the batch's types.
  local from=0
  while [ "${from}" -lt "${#batch[@]}" ]; do
    encryption_rewrite_batch "$(IFS=,; printf '%s' "${batch[*]:${from}:${ENCRYPTION_REWRITE_BATCH}}")"
    from=$((from+ENCRYPTION_REWRITE_BATCH))
  done
  if [ "${#alone[@]}" -gt 0 ]; then
    log "encryption at rest: ${#alone[@]} resource type(s) share an apiVersion and kind with another type and are listed one by one"
    for type in "${alone[@]}"; do encryption_rewrite_batch "${type}"; done
  fi

  [ "${ENCRYPTION_FAILED}" -eq 0 ] \
    || fail "encryption at rest: ${ENCRYPTION_FAILED} failure(s) while rewriting the stored objects under key ${ENCRYPTION_FP} (${ENCRYPTION_OBJECTS} object(s) rewritten across ${ntypes} resource type(s) in $(( $(date +%s) - started ))s; each failure is a WARNING above that names the type and the object, and with the audit log on, the API server's answer to each refused write is in ${CONTROL_PLANE_AUDIT_LOG_PATH}). ${retry_note}"
  stamp_write "${ENCRYPTION_STAMP}" "${ENCRYPTION_FP}"
  stamp_write "${ENCRYPTION_SCOPE_STAMP}" "${ENCRYPTION_SCOPE}"
  log "encryption at rest: rewrote ${ENCRYPTION_OBJECTS} object(s) across ${ntypes} resource type(s) under key ${ENCRYPTION_FP} in $(( $(date +%s) - started ))s, 0 failures; coverage ${ENCRYPTION_SCOPE} recorded"
}

AUDIT_POLICY="${CONTROL_PLANE_RUN_DIR}/audit-policy.yaml"
write_audit_policy() {
  cat > "${AUDIT_POLICY}" <<'EOF'
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: ["RequestReceived"]
rules:
  # Health, discovery and metrics: never.
  - level: None
    nonResourceURLs: ["/healthz*", "/readyz*", "/livez*", "/metrics", "/version", "/openapi*", "/api", "/api/*", "/apis", "/apis/*"]
  # The in-container controllers read Secrets on every reconcile; that is
  # machine noise, not evidence. Humans and everything else: logged below.
  - level: None
    users: ["control-plane-internal", "system:kube-controller-manager"]
    verbs: ["get", "list", "watch"]
    resources:
      - group: ""
        resources: ["secrets"]
  # Any other access to Secrets: who, what, when (never the body).
  - level: Metadata
    resources:
      - group: ""
        resources: ["secrets"]
  # Reads of everything else: the controllers watch constantly; not logged.
  - level: None
    verbs: ["get", "list", "watch"]
  # Every write: Metadata.
  - level: Metadata
EOF
  chmod 600 "${AUDIT_POLICY}"
}

apiserver_audit_flags() {
  [ "${CONTROL_PLANE_AUDIT_ENABLED}" = "true" ] || return 0
  printf -- '--audit-policy-file=%s\n--audit-log-path=%s\n--audit-log-format=json\n' "${AUDIT_POLICY}" "${CONTROL_PLANE_AUDIT_LOG_PATH}"
  [ "${CONTROL_PLANE_AUDIT_LOG_PATH}" = "-" ] || printf -- '--audit-log-maxsize=%s\n--audit-log-maxbackup=%s\n--audit-log-maxage=%s\n' \
    "${CONTROL_PLANE_AUDIT_LOG_MAXSIZE_MB}" "${CONTROL_PLANE_AUDIT_LOG_MAXBACKUP}" "${CONTROL_PLANE_AUDIT_LOG_MAXAGE_DAYS}"
}

apiserver_token_flags() {
  [ "${CONTROL_PLANE_ADMIN_TOKEN_ENABLED}" = "true" ] || return 0
  printf -- '--token-auth-file=%s\n' "${CONTROL_PLANE_PKI_DIR}/tokens.csv"
}

# ------------------------------------------------------------------------------
# Step 2: kube-apiserver
#
# Nodeless notes:
#   * --anonymous-auth=false, RBAC + Node authorizers, client-cert and (optional)
#     static token authn. Nothing is reachable unauthenticated.
#   * ServiceAccount admission needs the SA key pair even though nothing here
#     mounts a token into a Pod.
#   * No --enable-aggregator-routing: there is no kube-proxy to route to.
# ------------------------------------------------------------------------------
start_apiserver() {
  # The policy is written here, in the parent shell, so a failure is fatal
  # instead of silently starting the API server without audit.
  if [ "${CONTROL_PLANE_AUDIT_ENABLED}" = "true" ]; then
    write_audit_policy
    [ -s "${AUDIT_POLICY}" ] || fail "audit policy ${AUDIT_POLICY} was not written"
  fi
  local extra=()
  mapfile -t extra < <(apiserver_audit_flags; apiserver_token_flags)
  start_bg kube-apiserver "${CONTROL_PLANE_BIN_DIR}/kube-apiserver" \
    --etcd-servers "https://127.0.0.1:${CONTROL_PLANE_ETCD_CLIENT_PORT}" \
    --etcd-cafile "${CONTROL_PLANE_PKI_DIR}/etcd-ca.crt" \
    --etcd-certfile "${CONTROL_PLANE_PKI_DIR}/etcd-client-apiserver.crt" \
    --etcd-keyfile "${CONTROL_PLANE_PKI_DIR}/etcd-client-apiserver.key" \
    --bind-address "${CONTROL_PLANE_APISERVER_BIND_ADDRESS}" \
    --secure-port "${CONTROL_PLANE_APISERVER_PORT}" \
    --advertise-address "${CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS}" \
    --tls-cert-file "${CONTROL_PLANE_PKI_DIR}/apiserver.crt" \
    --tls-private-key-file "${CONTROL_PLANE_PKI_DIR}/apiserver.key" \
    --client-ca-file "${CONTROL_PLANE_PKI_DIR}/ca.crt" \
    --encryption-provider-config "${ENCRYPTION_CONFIG}" \
    --tls-min-version "${CONTROL_PLANE_TLS_MIN_VERSION}" \
    --service-account-key-file "${CONTROL_PLANE_PKI_DIR}/sa.pub" \
    --service-account-signing-key-file "${CONTROL_PLANE_PKI_DIR}/sa.key" \
    --service-account-issuer "https://kubernetes.default.svc.cluster.local" \
    --api-audiences "https://kubernetes.default.svc.cluster.local" \
    --service-cluster-ip-range "${CONTROL_PLANE_SERVICE_CLUSTER_IP_RANGE}" \
    --requestheader-client-ca-file "${CONTROL_PLANE_PKI_DIR}/front-proxy-ca.crt" \
    --requestheader-allowed-names front-proxy-client \
    --requestheader-username-headers X-Remote-User \
    --requestheader-group-headers X-Remote-Group \
    --requestheader-extra-headers-prefix X-Remote-Extra- \
    --proxy-client-cert-file "${CONTROL_PLANE_PKI_DIR}/front-proxy-client.crt" \
    --proxy-client-key-file "${CONTROL_PLANE_PKI_DIR}/front-proxy-client.key" \
    --authorization-mode Node,RBAC \
    --anonymous-auth=false \
    --allow-privileged=false \
    --profiling=false \
    --enable-priority-and-fairness=true \
    --v=1 \
    "${extra[@]}"

  wait_ready "kube-apiserver /readyz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    kc get --raw=/readyz
  finish_encryption
}

# ------------------------------------------------------------------------------
# Step 2a: the one door
#
# The plane acts like Terraform: KubernetesClusters and Workloads change only
# through declared state. A built-in ValidatingAdmissionPolicy
# (CONTROL_PLANE_MANIFESTS_DIR/one-door.yaml) refuses CREATE, UPDATE and DELETE
# of both kinds unless the request comes from
#   * the applier identity (Group APPLIER_GROUP, kubeconfig-applier, RBAC in
#     applier.yaml): the owner's door, until a plan/apply command exists;
#   * control-plane-internal (admin-internal: this supervisor, Crossplane core
#     and the providers), which writes finalizers and
#     spec.crossplane.resourceRefs through the main resource;
#   * system:kube-controller-manager: the garbage collector and the namespace
#     controller delete XRs whose owner or namespace is gone.
# The exported admin (CN control-plane-admin, certificate or bearer token) is
# refused. Status writes are not matched: the rule names the bare resources,
# and a rule on "workloads" does not match "workloads/status".
#
# Why here, right after the API server is ready and before
# kube-controller-manager, Crossplane or any provider starts: no controller
# writes an XR before the door is in place, and on every boot after the first
# the policy is already in etcd from the boot before, so it holds from the
# moment the API server serves. Policy enforcement follows the API server's
# own informer, about a second after the apply; nothing that could write an
# XR is running in that second. The XRDs are applied much later (step 11); a
# policy on a resource that does not exist yet is accepted and simply matches
# nothing until it does.
#
# What it is not: a defence against the plane's own superuser. The admin
# kubeconfig is system:masters, which RBAC does not stop, so it can delete or
# edit the policy, or impersonate the applier group. The door guards against
# mistakes and stray writes. The supervisor re-asserts both objects on every
# boot (server-side apply, --force-conflicts), so a hand edit lasts until the
# next restart.
#
# Never fatal: a failed apply is a loud WARNING and "one door: NOT ENFORCED"
# in the UP banner, because a plane without the guard is still a working
# plane and the owner must be able to reach it to repair it.
# CONTROL_PLANE_ONE_DOOR=false is the recovery switch: the policy and its
# binding are deleted instead of applied. The applier's guard, publish
# allowlist and RBAC are applied either way, so kubeconfig-applier keeps
# working with the door off.
#
# The applier's guard first, its RBAC second, fail closed: the RBAC
# (applier.yaml) grants Secrets, Namespaces and the product kinds
# cluster-wide, and only the guard (applier-guard.yaml) keeps those writes out
# of the plane's own and the Kubernetes system namespaces. So the RBAC is
# applied only after the guard applied, and when the guard cannot be applied,
# or CONTROL_PLANE_CROSSPLANE_NAMESPACE is not the crossplane-system the guard
# names, the RBAC is withheld and the ClusterRoleBinding an earlier boot left
# is deleted: the applier holds no rights without its guard. The door itself
# is still applied in that case, since it protects nothing namespace-specific.
#
# The publish allowlist (applier-publish.yaml) is a second layer, applied best
# effort: it refuses, at admission, a Workload written by the applier whose
# spec.publish the RailwayPublishTarget it names does not allow for its
# namespace and variable. The Workload Composition makes the same check for
# every writer and is the layer that enforces it, so this policy gates
# nothing (owner decision, 2026-12-10): when it cannot be applied the applier
# keeps its RBAC, the log carries a WARNING and the UP banner says the publish
# allowlist is not enforced at admission.
# ------------------------------------------------------------------------------
ONE_DOOR_STATUS="NOT ENFORCED (see log)"

# one_door_unbind_applier: delete the applier's ClusterRoleBinding, which an
# earlier boot may have left, once its RBAC is withheld (one_door_apply: the
# guard did not apply, or the Crossplane namespace is not the one it names),
# so kubeconfig-applier holds no rights without its guard. Not called for the
# publish allowlist, whose failure withholds nothing. Best effort: a failure
# is a WARNING with the command that finishes the job.
one_door_unbind_applier() {
  if kc_retry "one door: deleting ClusterRoleBinding control-plane-applier" \
       delete clusterrolebinding control-plane-applier --ignore-not-found; then
    log "one door: ClusterRoleBinding control-plane-applier is absent (deleted if an earlier boot left it), so kubeconfig-applier holds no rights"
  else
    log "WARNING: one door: ClusterRoleBinding control-plane-applier could not be deleted after 3 attempts (kubectl's diagnostics above); if an earlier boot left it, kubeconfig-applier still holds its rights without the guard. Delete it with the admin kubeconfig: kubectl delete clusterrolebinding control-plane-applier"
  fi
}

one_door_apply() {
  local guard="${CONTROL_PLANE_MANIFESTS_DIR}/applier-guard.yaml"
  local publish="${CONTROL_PLANE_MANIFESTS_DIR}/applier-publish.yaml"
  local applier="${CONTROL_PLANE_MANIFESTS_DIR}/applier.yaml" door="${CONTROL_PLANE_MANIFESTS_DIR}/one-door.yaml"
  # rbac_note stays empty while the applier RBAC is in place; otherwise it is
  # the banner's account of why it is not. publish_note stays empty while the
  # publish allowlist applied; otherwise it is the banner's account of that.
  # door_status is the door's half. ONE_DOOR_STATUS is the three joined with
  # "; ", the door first.
  local guard_ok=0 publish_ok=0 rbac_note="" publish_note="" door_status=""

  # 1. The applier's guard, in both modes. A file that does not name
  # APPLIER_GROUP would guard nobody, so it is refused before the apply. It is
  # what step 3 waits for.
  if manifest_names_group "${guard}" names APPLIER_GROUP "one door: the applier guard"; then
    if kc_retry "one door: applying ValidatingAdmissionPolicy/Binding control-plane-applier-guard" \
         apply --server-side --force-conflicts -f "${guard}"; then
      guard_ok=1
    else
      log "WARNING: one door: ValidatingAdmissionPolicy/Binding control-plane-applier-guard could not be applied after 3 attempts (kubectl's diagnostics above)"
    fi
  fi

  # 2. The applier's publish allowlist, in both modes, whatever the guard
  # did, best effort: it only narrows the applier, so applying it is never the
  # less safe choice, and the Workload Composition makes the same check for
  # every writer, so not applying it withholds nothing (step 3 does not read
  # publish_ok). Refused before the apply when it does not name APPLIER_GROUP,
  # as the guard is. Its paramKind (RailwayPublishTarget) is created at step
  # 11; the API server accepts the policy before that and resolves it once
  # the CRD exists. When the file is missing, refused or its apply failed,
  # whatever an earlier boot applied is left in place, the choice the door
  # makes (step 4): an older allowlist check is better than none.
  if manifest_names_group "${publish}" names APPLIER_GROUP "one door: the applier publish allowlist"; then
    if kc_retry "one door: applying ValidatingAdmissionPolicy/Binding control-plane-applier-publish" \
         apply --server-side --force-conflicts -f "${publish}"; then
      publish_ok=1
    else
      log "WARNING: one door: ValidatingAdmissionPolicy/Binding control-plane-applier-publish could not be applied after 3 attempts (kubectl's diagnostics above)"
    fi
  fi
  if [ "${publish_ok}" -ne 1 ]; then
    publish_note="the applier publish allowlist is not enforced at admission (the Composition still checks, see log)"
    log "WARNING: one door: the applier's publish allowlist control-plane-applier-publish is not enforced at admission: ${publish} was not applied on this boot (see the WARNING above). A policy applied by an earlier boot, if any, is left in place. The Workload Composition still checks every publish, and the applier keeps its RBAC. Fix the cause and redeploy"
  fi

  # "Applied" means stored: the API server enforces a new policy once its
  # informer syncs, within seconds; at boot that window precedes any controller,
  # and the applier credential is held only by the owner.
  # 3. The applier RBAC, only behind its guard, in both modes: with the door
  # on it must exist before the door shuts, or the owner's own kubeconfig
  # would be refused by RBAC; with the door off it is still the owner's
  # credential.
  if [ "${guard_ok}" -ne 1 ]; then
    rbac_note="the applier RBAC is missing (withheld: its guard did not apply, see log)"
    log "WARNING: one door: the applier RBAC (${applier}) is WITHHELD because its guard control-plane-applier-guard did not apply (see the WARNING above); the applier never holds its rights unguarded, so ${KUBECONFIG_APPLIER} has no permissions until the guard applies. Fix the cause and redeploy"
    one_door_unbind_applier
  elif ! crossplane_namespace_literal "one door" \
         "applier-guard.yaml protects by that literal name, so the applier RBAC (${applier}) is WITHHELD and ${KUBECONFIG_APPLIER} has no permissions"; then
    rbac_note="the applier RBAC is missing (withheld: CONTROL_PLANE_CROSSPLANE_NAMESPACE is not crossplane-system, see log)"
    one_door_unbind_applier
  elif ! manifest_names_group "${applier}" binds APPLIER_GROUP "one door: the applier RBAC"; then
    rbac_note="the applier RBAC is missing (see log)"
  elif ! kc_retry "one door: applying ClusterRole/ClusterRoleBinding control-plane-applier" \
         apply --server-side --force-conflicts -f "${applier}"; then
    log "WARNING: one door: ClusterRole/ClusterRoleBinding control-plane-applier could not be applied after 3 attempts (kubectl's diagnostics above), so kubeconfig-applier may have no permissions"
    rbac_note="the applier RBAC is missing (see log)"
  fi

  # 4. The door. Applied even when the applier RBAC is missing: the door would
  # then shut on everyone but the in-container controllers, and the owner
  # would need the admin kubeconfig to change anything, which the door
  # refuses. Shutting it anyway is the declared-state choice; the banner says
  # the applier is broken.
  if [ "${CONTROL_PLANE_ONE_DOOR}" = "false" ]; then
    # Binding first: without it the policy is inert, so a failure between the
    # two deletes still leaves the door open, which is what was asked for.
    if kc_retry "one door: deleting ValidatingAdmissionPolicyBinding control-plane-one-door" \
         delete validatingadmissionpolicybinding control-plane-one-door --ignore-not-found \
       && kc_retry "one door: deleting ValidatingAdmissionPolicy control-plane-one-door" \
         delete validatingadmissionpolicy control-plane-one-door --ignore-not-found; then
      door_status="off (CONTROL_PLANE_ONE_DOOR=false)"
      log "WARNING: one door OFF (CONTROL_PLANE_ONE_DOOR=false): the admission policy control-plane-one-door was removed, so any admin can change KubernetesClusters and Workloads directly; set CONTROL_PLANE_ONE_DOOR=true (or unset it) and redeploy to restore it"
    else
      door_status="off requested (CONTROL_PLANE_ONE_DOOR=false) but the policy could not be removed, see log"
      log "WARNING: one door: CONTROL_PLANE_ONE_DOOR=false but the policy control-plane-one-door or its binding could not be deleted after 3 attempts (kubectl's diagnostics above); the door may still be enforced. Delete them with the admin kubeconfig: kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy control-plane-one-door"
    fi
  elif ! manifest_names_group "${door}" names APPLIER_GROUP "one door: the admission policy"; then
    # Applying a door that does not admit the applier would lock the owner out.
    if [ -r "${door}" ]; then
      door_status="NOT ENFORCED (one-door.yaml does not name ${APPLIER_GROUP}, see log)"
    else
      door_status="NOT ENFORCED (one-door.yaml missing, see log)"
    fi
    log "WARNING: one door NOT ENFORCED: ${door} was not applied (see the WARNING above). A policy applied by an earlier boot, if any, is still in place"
  elif ! kc_retry "one door: applying ValidatingAdmissionPolicy/Binding control-plane-one-door" \
           apply --server-side --force-conflicts -f "${door}"; then
    door_status="NOT ENFORCED (apply failed, see log)"
    log "WARNING: one door NOT ENFORCED: ValidatingAdmissionPolicy/Binding control-plane-one-door could not be applied after 3 attempts (kubectl's diagnostics above). The plane boots without the guard; a policy applied by an earlier boot, if any, is still in place. Fix the cause and redeploy, or set CONTROL_PLANE_ONE_DOOR=false to run without it knowingly"
  elif [ -z "${rbac_note}" ]; then
    ONE_DOOR_STATUS="enforced${publish_note:+; ${publish_note}}"
    log "one door enforced: KubernetesClusters and Workloads change only through ${KUBECONFIG_APPLIER} (Group ${APPLIER_GROUP})"
    return 0
  else
    ONE_DOOR_STATUS="enforced, but ${rbac_note}${publish_note:+; ${publish_note}}"
    log "WARNING: one door enforced, but the applier RBAC is not in place (see the WARNING above), so no external identity can change KubernetesClusters or Workloads; fix the cause and redeploy, or set CONTROL_PLANE_ONE_DOOR=false"
    return 0
  fi
  ONE_DOOR_STATUS="${door_status}${rbac_note:+; ${rbac_note}}${publish_note:+; ${publish_note}}"
  return 0
}

# ------------------------------------------------------------------------------
# Step 3: kube-controller-manager (garbage collector)
#
# Crossplane deletes composed resources by owner reference, and owner-reference
# cascading deletion is implemented by the garbage collector, which lives in
# kube-controller-manager -- not in the API server. Without it, deleting an XR
# leaves its composed managed resources behind forever. Everything enabled here
# is node-independent; the node/endpoint/deployment controllers stay off.
# ------------------------------------------------------------------------------
start_controller_manager() {
  [ "${CONTROL_PLANE_ENABLE_CONTROLLER_MANAGER}" = "true" ] || { log "kube-controller-manager disabled"; return 0; }

  write_kubeconfig "${CONTROL_PLANE_RUN_DIR}/controller-manager.kubeconfig" \
    "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}" controller-manager

  start_bg kube-controller-manager "${CONTROL_PLANE_BIN_DIR}/kube-controller-manager" \
    --kubeconfig "${CONTROL_PLANE_RUN_DIR}/controller-manager.kubeconfig" \
    --authentication-kubeconfig "${CONTROL_PLANE_RUN_DIR}/controller-manager.kubeconfig" \
    --authorization-kubeconfig "${CONTROL_PLANE_RUN_DIR}/controller-manager.kubeconfig" \
    --controllers "${CONTROL_PLANE_CONTROLLERS}" \
    --leader-elect=false \
    --use-service-account-credentials=false \
    --root-ca-file "${CONTROL_PLANE_PKI_DIR}/ca.crt" \
    --service-account-private-key-file "${CONTROL_PLANE_PKI_DIR}/sa.key" \
    --bind-address 127.0.0.1 \
    --secure-port "${CONTROL_PLANE_KCM_PORT}" \
    --profiling=false \
    --v=1

  # Probe the controller manager itself, not the API server. /healthz is in
  # kube-controller-manager's default --authorization-always-allow-paths, so no
  # credential is needed; -k because it serves a self-signed cert.
  wait_ready "kube-controller-manager /healthz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsSk "https://127.0.0.1:${CONTROL_PLANE_KCM_PORT}/healthz"
}

# ------------------------------------------------------------------------------
# Step 4: CRDs
#
# `crossplane core init` installs Crossplane's own CRDs, creates the Lock
# object, the default DeploymentRuntimeConfig and ManagedResourceActivationPolicy
# and -- crucially for step 5 -- the TLS CA/client Secrets that
# `crossplane core start` refuses to boot without.
#
# It cannot, however, install a CRD and then immediately create an instance of
# it: its REST mapper caches discovery, so on a brand new API server `core init`
# fails with `no matches for kind "Lock" in version "pkg.crossplane.io/v1beta1"`
# the moment after it applied that very CRD. So we apply the CRDs with kubectl
# and wait for them to be Established *first*; `core init` then re-applies
# no-ops and gets on with the rest.
# ------------------------------------------------------------------------------
crd_established() {
  kc get crd "$1" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null \
    | grep -q True
}

# apply_crd_dir DIR [strip]: apply every CRD file in DIR. With "strip", a
# spec.conversion block is removed from each CRD on the way to kubectl (the
# files on disk are untouched). provider-kubernetes ships
# `objects.kubernetes.crossplane.io` with `conversion: {strategy: Webhook,
# webhook: {clientConfig: {service: {path: /convert}}}}` (provider-helm's
# v1.5.0 CRDs carry none, but the same pass covers them should one appear);
# the providers run here with their webhook servers off or unreachable, so a
# CRD applied with that stanza would route every conversion of that kind to a
# Service nothing backs, and the API server would refuse the request.
# Stripping it leaves the default None strategy: the versions differ only in
# field names the providers' own conversion code handles when it reads a
# legacy object. The proof that the strip worked is not a count of files
# here but what the API server holds afterwards: apply_crds reads back the
# conversion strategy of every provider CRD and fails on a Webhook. The
# Crossplane core CRDs go through `crossplane core init` and are not touched.
apply_crd_dir() {
  local d="$1" mode="${2:-}"
  # Every configured CRD dir is required: silently skipping one just moves
  # the failure to a 120s "not Established" timeout with no explanation.
  [ -d "$d" ] || fail "CRD dir $d does not exist (CONTROL_PLANE_CROSSPLANE_CRDS_DIR / CONTROL_PLANE_CRD_DIRS)"
  log "applying CRDs from $d"
  # Server-side apply: several of these CRDs are far too large for the
  # last-applied-configuration annotation that client-side apply writes.
  if [ "${mode}" != "strip" ]; then
    kc apply --server-side --force-conflicts -f "$d" >/dev/null || fail "could not apply the CRDs from $d"
    return 0
  fi
  # The same file set `kubectl apply -f DIR` would take, in a stable order.
  local -a files=()
  mapfile -t files < <(find "$d" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)
  [ "${#files[@]}" -gt 0 ] || fail "CRD dir $d holds no .yaml/.yml/.json file (CONTROL_PLANE_CRD_DIRS)"
  # One stream, one kubectl: the files are joined with document separators (an
  # empty document between two `---` is ignored by kubectl). Lines are dropped
  # from a 2-space `conversion:` key up to, not including, the next line that
  # is indented less than its children (the next key under spec, or column 0:
  # a document separator or the next object), and the state resets per file.
  awk 'FNR==1 { skip=0; if (NR!=1) print "---" }
       /^  conversion:$/ { skip=1; next }
       skip && /^ {0,2}[^ ]/ { skip=0 }
       !skip' "${files[@]}" \
    | kc apply --server-side --force-conflicts -f - >/dev/null \
    || fail "could not apply the CRDs from $d (with the conversion stanza stripped)"
}

# assert_no_conversion_webhooks: read back, from the API server, the conversion
# strategy of every CRD in the provider API groups (the groups of the dirs in
# CONTROL_PLANE_CRD_DIRS: railway, digitalocean, kubernetes and helm, each in its legacy
# and its .m. namespaced form; Crossplane's own groups are not matched) and
# fail if any still routes conversions to a webhook. One kubectl call prints
# "name strategy" per CRD (the supervisor does not depend on jq); a CRD without a conversion
# block reads as None, which is also what the API server defaults it to.
assert_no_conversion_webhooks() {
  local listing checked webhooks n
  listing="$(kc get crd -o go-template='{{range .items}}{{.metadata.name}} {{with .spec.conversion}}{{.strategy}}{{else}}None{{end}}{{"\n"}}{{end}}')" \
    || fail "could not list the installed CRDs to read their conversion strategy"
  checked="$(printf '%s\n' "${listing}" | grep -E '(railway|digitalocean|\.kubernetes|\.helm)\.(m\.)?crossplane\.io ' || true)"
  n="$(printf '%s\n' "${checked}" | grep -c . || true)"
  webhooks="$(printf '%s\n' "${checked}" | awk '$2=="Webhook"{print $1}' | tr '\n' ' ')"
  [ -z "${webhooks}" ] || fail "CRD(s) ${webhooks}still route conversions to a webhook (spec.conversion.strategy Webhook) with CONTROL_PLANE_ENABLE_WEBHOOKS=false: no webhook server answers here, so every request for a non-storage version of that kind would be refused. The strip in apply_crd_dir missed the stanza; check that the file writes it as a 2-space 'conversion:' key under spec, or set CONTROL_PLANE_ENABLE_WEBHOOKS=true and serve the webhook"
  log "conversion strategy checked on ${n} provider CRD(s): none routes conversions to a webhook (CONTROL_PLANE_ENABLE_WEBHOOKS=false; the stanza is stripped on the way in, the files on disk are unchanged)"
}

apply_crds() {
  kc create namespace "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    --dry-run=client -o yaml | kc apply -f - >/dev/null

  apply_crd_dir "${CONTROL_PLANE_CROSSPLANE_CRDS_DIR}"
  # functions/functionrevisions: register_functions writes them before
  # Crossplane starts, so they are gated here rather than assumed.
  wait_ready "crossplane core CRDs established" 120 \
    bash -c "$(declare -f kc crd_established); \
             CONTROL_PLANE_BIN_DIR='${CONTROL_PLANE_BIN_DIR}' KUBECONFIG_INTERNAL='${KUBECONFIG_INTERNAL}'; \
             crd_established locks.pkg.crossplane.io \
             && crd_established compositions.apiextensions.crossplane.io \
             && crd_established deploymentruntimeconfigs.pkg.crossplane.io \
             && crd_established functions.pkg.crossplane.io \
             && crd_established functionrevisions.pkg.crossplane.io"

  # The providers' CRDs. With webhooks off (the default) the conversion stanza
  # is stripped on the way in (apply_crd_dir); with CONTROL_PLANE_ENABLE_WEBHOOKS=true the
  # files go in as shipped, and serving those conversions is the operator's
  # problem, as it is for Crossplane's own.
  local d dirs mode=strip
  [ "${CONTROL_PLANE_ENABLE_WEBHOOKS}" != "true" ] || mode=""
  IFS=':' read -ra dirs <<< "${CONTROL_PLANE_CRD_DIRS}"
  for d in "${dirs[@]}"; do apply_crd_dir "$d" "${mode}"; done
  # What the API server holds is the proof, not what was stripped on the way.
  [ "${mode}" != "strip" ] || assert_no_conversion_webhooks

  # Both API groups: the legacy cluster-scoped railway.crossplane.io and the
  # namespaced railway.m.crossplane.io, whose ClusterProviderConfig
  # write_railway_credentials writes and whose Project the compositions compose.
  wait_ready "railway CRDs established" 120 \
    bash -c "$(declare -f kc crd_established); \
             CONTROL_PLANE_BIN_DIR='${CONTROL_PLANE_BIN_DIR}' KUBECONFIG_INTERNAL='${KUBECONFIG_INTERNAL}'; \
             crd_established projects.railway.crossplane.io \
             && crd_established providerconfigs.railway.crossplane.io \
             && crd_established projects.railway.m.crossplane.io \
             && crd_established clusterproviderconfigs.railway.m.crossplane.io"
  # The Phase 3 groups: the DOKS Cluster the compositions compose and the two
  # DigitalOcean config kinds write_digitalocean_credentials writes; the
  # namespaced Object and Release the compositions compose into the
  # provisioned cluster, and the ClusterProviderConfig kinds those
  # compositions point them at.
  wait_ready "digitalocean, kubernetes and helm CRDs established" 120 \
    bash -c "$(declare -f kc crd_established); \
             CONTROL_PLANE_BIN_DIR='${CONTROL_PLANE_BIN_DIR}' KUBECONFIG_INTERNAL='${KUBECONFIG_INTERNAL}'; \
             crd_established clusters.kubernetes.digitalocean.m.crossplane.io \
             && crd_established providerconfigs.digitalocean.crossplane.io \
             && crd_established clusterproviderconfigs.digitalocean.m.crossplane.io \
             && crd_established objects.kubernetes.m.crossplane.io \
             && crd_established clusterproviderconfigs.kubernetes.m.crossplane.io \
             && crd_established releases.helm.m.crossplane.io \
             && crd_established clusterproviderconfigs.helm.m.crossplane.io"

  local init_args=(
    core init
    --namespace "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}"
    --cr-ds-path "${CONTROL_PLANE_CROSSPLANE_CRDS_DIR}"
    --tlsca-secret-name crossplane-root-ca
    --tls-client-secret-name crossplane-tls-client
  )
  if [ "${CONTROL_PLANE_ENABLE_WEBHOOKS}" = "true" ]; then
    init_args+=(
      --webhook-enabled=true
      --tls-server-secret-name crossplane-tls-server
      --webhook-service-name crossplane-webhooks
      --webhook-service-namespace "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}"
      --webhook-service-port "${CONTROL_PLANE_CROSSPLANE_WEBHOOK_PORT}"
      --webhook-configurations-path "${CONTROL_PLANE_WEBHOOK_CONFIGS_DIR}"
    )
  else
    init_args+=(--webhook-enabled=false)
  fi

  log "running crossplane core init"
  local attempt
  for attempt in 1 2 3 4 5; do
    if KUBECONFIG="${KUBECONFIG_INTERNAL}" \
       POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
       XPKG_CACHE_DIR="${CONTROL_PLANE_HOME}/cache/xpkg" \
       "${CONTROL_PLANE_BIN_DIR}/crossplane" "${init_args[@]}" \
       >>"${CONTROL_PLANE_LOG_DIR}/crossplane-init.log" 2>&1; then
      log "READY: crossplane core init"
      break
    fi
    [ "${attempt}" -lt 5 ] || { tail -n 40 "${CONTROL_PLANE_LOG_DIR}/crossplane-init.log" >&2
                                fail "crossplane core init failed after 5 attempts"; }
    log "crossplane core init attempt ${attempt} failed; retrying"
    sleep 5
  done

  # Anchored on the group suffix: a bare "kubernetes" would also count the
  # DigitalOcean kubernetes.digitalocean.* CRDs.
  local crds
  crds="$(kc get crd -o name)" || fail "could not list the installed CRDs"
  log "CRDs installed: $(printf '%s\n' "${crds}" | wc -l) total, $(printf '%s\n' "${crds}" | grep -c railway) railway, $(printf '%s\n' "${crds}" | grep -cE 'digitalocean\.(m\.)?crossplane\.io$') digitalocean, $(printf '%s\n' "${crds}" | grep -cE '\.kubernetes\.(m\.)?crossplane\.io$') kubernetes, $(printf '%s\n' "${crds}" | grep -cE '\.helm\.(m\.)?crossplane\.io$') helm"
}

# ------------------------------------------------------------------------------
# TLS material shared by steps 5 and 6
#
# `core init` leaves Crossplane's mTLS identities in Secrets; out of cluster
# there is no projected volume, so both Crossplane core (step 5) and the
# functions' readiness probe (step 6) read them from the ephemeral run dir.
# ------------------------------------------------------------------------------
# unpack_tls_secret SECRET DIR [KEY...]: write the named keys of a TLS Secret
# in the Crossplane namespace to DIR, mode 0600 (default keys: tls.crt tls.key
# ca.crt; the root CA Secret has no ca.crt). Base64 is decoded straight into
# the file, so no key material passes through a command line.
unpack_tls_secret() {
  local secret="$1" dir="$2"; shift 2
  local -a keys=("$@")
  [ "${#keys[@]}" -gt 0 ] || keys=(tls.crt tls.key ca.crt)
  mkdir -p "${dir}"
  chmod 700 "${dir}"   # a default ACL can beat umask
  local k
  for k in "${keys[@]}"; do
    # go-template rather than jsonpath: the keys contain dots, and quoting the
    # jsonpath escape through two layers of shell is a reliable way to get
    # silently-empty output.
    kc -n "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" get secret "${secret}" \
      -o "go-template={{index .data \"${k}\"}}" | base64 -d > "${dir}/${k}"
    [ -s "${dir}/${k}" ] || fail "secret ${secret} has no ${k}"
  done
  chmod 600 "${dir}"/*
}

# The client identity Crossplane presents to functions, unpacked to
# CONTROL_PLANE_RUN_DIR/tls/client. Loaded by `crossplane core start` (step 5) and used
# again by the functions' readiness probe (step 6); idempotent.
unpack_crossplane_client_tls() {
  wait_ready "crossplane TLS client secret" 60 \
    kc -n "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" get secret crossplane-tls-client
  unpack_tls_secret crossplane-tls-client "${CONTROL_PLANE_RUN_DIR}/tls/client"
}

# ------------------------------------------------------------------------------
# Step 5: crossplane core
#
# `crossplane core start` unconditionally loads an mTLS client certificate --
# it is the identity it presents to composition Functions over gRPC -- and
# fails to start if the files are missing. `core init` puts them in a Secret;
# out of cluster there is no projected volume, so unpack the Secret to disk.
#
# --package-runtime=External stops the package manager from ever creating a
# Deployment for a Provider or Function package: nothing could schedule it.
# ------------------------------------------------------------------------------
start_crossplane() {
  unpack_crossplane_client_tls

  local args=(
    core start
    --namespace "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}"
    --tls-client-certs-dir "${CONTROL_PLANE_RUN_DIR}/tls/client"
    --package-runtime External
    --leader-election=false
    --metrics-port "${CONTROL_PLANE_CROSSPLANE_METRICS_PORT}"
    --health-probe-port "${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT}"
  )
  if [ "${CONTROL_PLANE_ENABLE_WEBHOOKS}" = "true" ]; then
    unpack_tls_secret crossplane-tls-server "${CONTROL_PLANE_RUN_DIR}/tls/server"
    args+=(
      --webhook-enabled=true
      --tls-server-certs-dir "${CONTROL_PLANE_RUN_DIR}/tls/server"
      --webhook-port "${CONTROL_PLANE_CROSSPLANE_WEBHOOK_PORT}"
    )
  else
    args+=(--webhook-enabled=false)
  fi

  start_bg crossplane env \
    KUBECONFIG="${KUBECONFIG_INTERNAL}" \
    POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    XPKG_CACHE_DIR="${CONTROL_PLANE_HOME}/cache/xpkg" \
    XFN_CACHE_DIR="${CONTROL_PLANE_HOME}/cache/xfn" \
    "${CONTROL_PLANE_BIN_DIR}/crossplane" "${args[@]}"

  wait_ready "crossplane core /readyz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT}/readyz"
}

# ------------------------------------------------------------------------------
# Step 6: composition functions
#
# Crossplane core dials each function with the mTLS client identity `core
# init` wrote to Secret crossplane-tls-client, verifying the function's serving
# certificate against the root CA in Secret crossplane-root-ca with ordinary
# hostname verification. So each function gets, every boot, a serving
# certificate signed by that root CA with an IP SAN for 127.0.0.1, plus a copy
# of the root CA certificate as the ca.crt it verifies Crossplane's client
# certificate against. All of it lives under the ephemeral run dir: the root CA
# key is Crossplane's, and it is only borrowed for the length of the signing;
# start_functions removes it from disk once the last certificate is signed.
#
# Which process answers for a function is decided by the FunctionRevision:
# Crossplane's function runner lists FunctionRevisions labelled
# pkg.crossplane.io/package=<name> with spec.desiredState Active and dials
# status.endpoint, and a Composition pipeline is only valid when every such
# revision reports the "composition" capability. Under the External package
# runtime nothing sets either field (only the Deployment runtime does), so
# register_functions writes them. Both objects carry crossplane.io/paused:
# "true" so the package manager's reconcilers never try to pull the image
# behind the placeholder spec.package/spec.image and never recompute the status
# we set; paused, they only add a ReconcilePaused condition. Both also carry
# the label below, which is how register_functions tells its own objects from
# anyone else's when it removes stale registrations.
#
# Order: AFTER crossplane core start, deliberately. function-sdk-go (v0.7.1)
# starts a Prometheus metrics server on ":8080", all interfaces, with no flag
# or variable to move or disable it, and ignores the bind error. Crossplane
# core's own metrics port is 8080 by default, and Crossplane refuses to start
# when it is taken (seen on the first Railway deploy of this step: "listen tcp
# :8080: bind: address already in use", a crash loop). Starting Crossplane
# first makes it the owner of 8080 and turns every function's metrics server
# into a silent no-op; a dial Crossplane attempts before a function is up is
# an ordinary reconcile error it retries. The functions therefore listen on
# loopback only, which the harness asserts. An SDK that made the metrics bind
# fatal would stop the function before readiness, which the wait_ready gate
# catches, so a function bump that changes this fails the boot rather than
# passing silently.
# ------------------------------------------------------------------------------
# The label on every Function and FunctionRevision this supervisor writes.
SUPERVISOR_LABEL_KEY="app.kubernetes.io/managed-by"
SUPERVISOR_LABEL_VALUE="control-plane-supervisor"

# function_port INDEX -> the port of the INDEX-th (0-based) function in
# CONTROL_PLANE_FUNCTIONS: CONTROL_PLANE_FUNCTION_PORT_BASE + INDEX (validated in the configuration
# block, which needs only the base and the count).
function_port() { printf '%s' $(( CONTROL_PLANE_FUNCTION_PORT_BASE + $1 )); }

# function_tls_ok PORT: the readiness predicate for one function, an mTLS
# handshake made the way Crossplane makes it: its client certificate, the
# root CA as trust anchor, ALPN h2 (the gRPC server refuses anything else).
# "Verify return code: 0 (ok)" alone only proves the serving certificate, since
# under TLS 1.3 a rejected client certificate arrives as an alert after the
# handshake; so a negotiated h2 and the absence of any alert are required too.
function_tls_ok() {
  local out
  out="$(openssl s_client -alpn h2 -connect "127.0.0.1:$1" \
           -CAfile "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.crt" \
           -cert "${CONTROL_PLANE_RUN_DIR}/tls/client/tls.crt" -key "${CONTROL_PLANE_RUN_DIR}/tls/client/tls.key" \
           </dev/null 2>&1)" || true
  printf '%s' "${out}" | grep -q 'Verify return code: 0 (ok)' \
    && printf '%s' "${out}" | grep -q 'ALPN protocol: h2' \
    && ! printf '%s' "${out}" | grep -q 'SSL alert number'
}

start_functions() {
  [ "${#FUNCTION_NAMES[@]}" -gt 0 ] || { log "composition functions disabled (CONTROL_PLANE_FUNCTIONS empty)"; return 0; }
  local i name port dir
  for name in "${FUNCTION_NAMES[@]}"; do
    [ -x "${CONTROL_PLANE_BIN_DIR}/${name}" ] || fail "CONTROL_PLANE_FUNCTIONS names ${name} but ${CONTROL_PLANE_BIN_DIR}/${name} is not an executable; build it into the image (Dockerfile, functions-build) or remove it from CONTROL_PLANE_FUNCTIONS"
  done

  wait_ready "crossplane root CA secret" 60 \
    kc -n "${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" get secret crossplane-root-ca
  unpack_tls_secret crossplane-root-ca "${CONTROL_PLANE_RUN_DIR}/tls/root-ca" tls.crt tls.key
  unpack_crossplane_client_tls

  # Sign every certificate first, then drop the key, then start anything: no
  # function process ever runs while the borrowed key is on disk.
  for name in "${FUNCTION_NAMES[@]}"; do
    dir="${CONTROL_PLANE_RUN_DIR}/tls/functions/${name}"
    mkdir -p "${dir}"
    chmod 700 "${dir}"
    # CN and a DNS SAN of the function's own name, for anything that dials it
    # by name; Crossplane dials 127.0.0.1, which is the SAN that matters.
    log "issuing serving certificate for ${name} (${CONTROL_PLANE_INTERNAL_CERT_DAYS} days, Crossplane root CA)"
    sign_cert "${dir}/tls" "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls" "/CN=${name}" serverAuth \
      "DNS:localhost,DNS:${name},IP:127.0.0.1,IP:::1" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}"
    cp -f "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.crt" "${dir}/ca.crt"
    chmod 600 "${dir}"/*
  done

  # The root CA key is Crossplane's, borrowed only to sign the certificates
  # above, and every process in this container runs as one uid, so a copy left
  # on disk would be readable by all of them. Remove it (and the serial file
  # openssl keeps beside it) before the first function starts. tls.crt stays:
  # function_tls_ok and the per-function ca.crt copies need it. start_functions
  # runs once per boot (main), so nothing signs again until the next boot
  # unpacks the Secret afresh.
  rm -f "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.key" "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.srl"
  [ ! -e "${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.key" ] || fail "could not remove the borrowed root CA key ${CONTROL_PLANE_RUN_DIR}/tls/root-ca/tls.key"
  log "root CA key removed from ${CONTROL_PLANE_RUN_DIR}/tls/root-ca after signing ${#FUNCTION_NAMES[@]} function certificate(s)"

  for i in "${!FUNCTION_NAMES[@]}"; do
    name="${FUNCTION_NAMES[$i]}"; port="$(function_port "$i")"
    dir="${CONTROL_PLANE_RUN_DIR}/tls/functions/${name}"
    # --tls-certs-dir is the flag's real name (kong derives it from the SDK's
    # TLSCertsDir field; the help text's "--tls-server-certs-dir" is only the
    # environment variable TLS_SERVER_CERTS_DIR). No kubeconfig: a function
    # never talks to the API server, only answers Crossplane over gRPC.
    start_bg "${name}" "${CONTROL_PLANE_BIN_DIR}/${name}" \
      --address "127.0.0.1:${port}" \
      --tls-certs-dir "${dir}"
    wait_ready "${name} mTLS on 127.0.0.1:${port}" "${CONTROL_PLANE_READY_TIMEOUT}" function_tls_ok "${port}"
  done
}

# Registers each configured function (Function/<name>, FunctionRevision/
# <name>-local) and removes the registrations of functions that are no longer
# configured. status.endpoint is writable only through the status subresource
# of a cluster-scoped object, i.e. by cluster admins, and Crossplane dials it
# with CA verification against its own root CA; the registration is therefore
# exactly as trusted as the API server's admins, no more and no less.
register_functions() {
  local i name port
  for i in ${FUNCTION_NAMES[@]+"${!FUNCTION_NAMES[@]}"}; do
    name="${FUNCTION_NAMES[$i]}"; port="$(function_port "$i")"
    # Server-side apply so a reboot re-asserts the same objects without a
    # diff fight. spec.package and spec.image are required strings, and the
    # Function CRD's CEL rule demands a registry/repository:tag shape, so the
    # placeholder below looks like an image reference; nothing resolves it,
    # which is fine because the paused reconcilers never fetch it (see the
    # step comment). The same string goes in both objects.
    kc apply --server-side --force-conflicts -f - >/dev/null <<EOF || fail "could not register Function/${name}"
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: ${name}
  labels:
    ${SUPERVISOR_LABEL_KEY}: ${SUPERVISOR_LABEL_VALUE}
  annotations:
    crossplane.io/paused: "true"
spec:
  package: supervised.local/control-plane/${name}:process
---
apiVersion: pkg.crossplane.io/v1
kind: FunctionRevision
metadata:
  name: ${name}-local
  labels:
    pkg.crossplane.io/package: ${name}
    ${SUPERVISOR_LABEL_KEY}: ${SUPERVISOR_LABEL_VALUE}
  annotations:
    crossplane.io/paused: "true"
spec:
  desiredState: Active
  image: supervised.local/control-plane/${name}:process
  revision: 1
EOF
    # The status subresource is what the function runner and the pipeline
    # validator read: the endpoint to dial and the capability that makes a
    # Composition pipeline referring to this function valid.
    kc patch functionrevision "${name}-local" --subresource=status --type=merge \
        -p "{\"status\":{\"endpoint\":\"127.0.0.1:${port}\",\"capabilities\":[\"composition\"]}}" >/dev/null \
      || fail "could not set status.endpoint/status.capabilities on FunctionRevision/${name}-local; without them Crossplane cannot dial ${name} and every pipeline using it stays invalid"
    log "function ${name} registered: port ${port}, FunctionRevision/${name}-local endpoint 127.0.0.1:${port}, capabilities [composition]"
  done

  # Ports are positional, so a name removed from or reordered in CONTROL_PLANE_FUNCTIONS
  # leaves the previous boot's FunctionRevision/<old>-local pointing at a port
  # another function now owns, and Crossplane would route <old>'s pipeline
  # steps to the wrong process. Delete every object carrying this supervisor's
  # label that no configured name accounts for. Unlabelled objects were not
  # written here and are never touched. Runs with CONTROL_PLANE_FUNCTIONS empty too: that
  # is the "every name removed" case.
  local selector="${SUPERVISOR_LABEL_KEY}=${SUPERVISOR_LABEL_VALUE}" listing obj kind oname keep
  listing="$(kc get function.pkg.crossplane.io,functionrevision.pkg.crossplane.io -l "${selector}" -o name)" \
    || fail "could not list the Function/FunctionRevision objects labelled ${selector}; a stale registration from an earlier CONTROL_PLANE_FUNCTIONS could route a pipeline to the wrong port"
  while IFS= read -r obj; do
    [ -n "${obj}" ] || continue
    kind="${obj%%/*}"; oname="${obj#*/}"
    keep=0
    for name in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
      case "${kind}" in
        function.pkg.crossplane.io)         [ "${oname}" != "${name}" ]       || keep=1 ;;
        functionrevision.pkg.crossplane.io) [ "${oname}" != "${name}-local" ] || keep=1 ;;
      esac
    done
    [ "${keep}" -eq 0 ] || continue
    if kc delete "${obj}" --ignore-not-found >/dev/null; then
      log "deleted stale ${obj} (labelled ${selector}, no longer in CONTROL_PLANE_FUNCTIONS)"
    else
      fail "could not delete stale ${obj}; its status.endpoint may point at a port another function now owns"
    fi
  done <<< "${listing}"
}

# ------------------------------------------------------------------------------
# Step 11: compositions
#
# The plane's own product API: the XRDs and Compositions under
# CONTROL_PLANE_COMPOSITIONS_DIR (group platform.railway.crossplane.io). Last, after every
# provider is up: nothing in it needs them, and a product-API typo must not
# take the plane down; the harness's XRD and ValidPipeline checks catch
# regressions. So every failure in here (a missing dir, a rejected apply, an
# XRD not Established within 120 s) is a WARNING that names the fix, the
# function returns 0, and COMPOSITIONS_STATUS carries the outcome to the UP
# banner. Implicit dependency: register_functions has run, so every pipeline
# step already resolves to a FunctionRevision with the composition capability
# (otherwise the CompositionRevision would sit at ValidPipeline=False until
# the next reconcile). Established is when Crossplane has created the
# composite CRD and an XR of that kind can be created at all; the gate is a
# local loop rather than wait_ready, which calls fail on timeout.
# ------------------------------------------------------------------------------
xrd_established() {
  kc get compositeresourcedefinitions.apiextensions.crossplane.io "$1" \
      -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null \
    | grep -q True
}

COMPOSITIONS_STATUS="WARNING: not applied (see log)"
apply_compositions() {
  if [ -z "${CONTROL_PLANE_COMPOSITIONS_DIR}" ]; then
    COMPOSITIONS_STATUS="none (CONTROL_PLANE_COMPOSITIONS_DIR empty)"
    log "compositions disabled (CONTROL_PLANE_COMPOSITIONS_DIR empty)"
    return 0
  fi
  if [ ! -d "${CONTROL_PLANE_COMPOSITIONS_DIR}" ]; then
    log "WARNING: compositions dir ${CONTROL_PLANE_COMPOSITIONS_DIR} does not exist, so the product API is not installed; ship the dir in the image or point CONTROL_PLANE_COMPOSITIONS_DIR at it (or set it to the empty string to run without the product API)"
    return 0
  fi
  log "applying compositions from ${CONTROL_PLANE_COMPOSITIONS_DIR}"
  # Server-side apply so a reboot re-asserts the same objects; -o name gives
  # the applied list, from which the XRDs to gate on are taken. Only stdout is
  # captured: kubectl's diagnostics reach the log, so a bad manifest says
  # which one.
  local applied
  if ! applied="$(kc apply --server-side --force-conflicts -R -f "${CONTROL_PLANE_COMPOSITIONS_DIR}" -o name)"; then
    log "WARNING: could not apply the compositions from ${CONTROL_PLANE_COMPOSITIONS_DIR}, so the product API is missing or stale; kubectl's diagnostics above name the manifest. Fix it and redeploy, or apply the dir by hand with the external kubeconfig"
    return 0
  fi
  if [ -z "${applied}" ]; then
    log "WARNING: no object was applied from ${CONTROL_PLANE_COMPOSITIONS_DIR} (no .yaml/.yml/.json file under it?), so the product API is not installed; add the XRDs and Compositions there, or set CONTROL_PLANE_COMPOSITIONS_DIR to the empty string"
    return 0
  fi
  local -a xrds=()
  mapfile -t xrds < <(printf '%s\n' "${applied}" | awk -F/ '$1=="compositeresourcedefinition.apiextensions.crossplane.io"{print $2}')
  local x t
  for x in ${xrds[@]+"${xrds[@]}"}; do
    log "waiting for XRD ${x} established (timeout 120s)"
    for (( t=0; t<120; t++ )); do
      xrd_established "${x}" && break
      sleep 1
    done
    if ! xrd_established "${x}"; then
      log "WARNING: XRD ${x} did not become Established within 120s, so no XR of that kind can be created yet; see its status.conditions (kubectl describe xrd ${x}) and ${CONTROL_PLANE_LOG_DIR}/crossplane.log. Fix the XRD and redeploy; Crossplane keeps reconciling it meanwhile"
      return 0
    fi
    log "READY: XRD ${x} established"
  done
  COMPOSITIONS_STATUS="applied"
  log "compositions applied ($(printf '%s\n' "${applied}" | wc -l | tr -d ' ') object(s), ${#xrds[@]} XRD(s)): $(printf '%s\n' "${applied}" | tr '\n' ' ')"
}

# ------------------------------------------------------------------------------
# Step 12: admin dashboard
#
# Two supervised processes, started after everything else:
#   dashboard            CONTROL_PLANE_DASHBOARD_BIN, a web server for one file on
#                        127.0.0.1:CONTROL_PLANE_DASHBOARD_PORT (GET / and GET /healthz;
#                        503 until the page exists) and, when
#                        CONTROL_PLANE_DASHBOARD_PUBLIC is on, a second listener on
#                        CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT behind Basic auth
#                        (--public-listen, --public-host, --password-file);
#   dashboard-generator  a bash loop that runs CONTROL_PLANE_DASHBOARD_SCRIPT every
#                        CONTROL_PLANE_DASHBOARD_INTERVAL seconds with the read-only
#                        dashboard-reader kubeconfig (KUBECONFIG_DASHBOARD, below);
#                        the script replaces the page atomically.
# The generator's identity. The script, kubectl and jq parse what users of the
# plane wrote (ProviderConfigs, target kubeconfigs), so they run as
# dashboard-reader (CN control-plane-dashboard-reader, O
# control-plane:dashboard-readers), never as the admin-internal superuser:
#   * ClusterRole and ClusterRoleBinding control-plane-dashboard-reader, applied
#     here before anything starts (dashboard_rbac_apply, from
#     CONTROL_PLANE_MANIFESTS_DIR/dashboard-reader.yaml): get and list on
#     kubernetesclusters and workloads (platform.railway.crossplane.io), get on
#     providerconfigs (kubernetes.m.crossplane.io), nothing on Secrets;
#   * one Role and RoleBinding <xr-name>-dashboard-reader per KubernetesCluster,
#     composed in its namespace by the Composition: get on that cluster's
#     kubeconfig Secret, by name. A cluster-wide read of Secrets would include
#     the Railway and DigitalOcean provider tokens.
# Discovery is allowed to every authenticated user by the default RBAC. If the
# ClusterRole cannot be applied the dashboard is unavailable: it never falls
# back to the admin kubeconfig.
# The page is derived data, so it lives under the ephemeral run dir, never on
# the volume: CONTROL_PLANE_RUN_DIR/dashboard (mode 700), index.html (mode 600, set by the
# script). The page of an earlier boot is removed first, so the server answers
# 503 rather than something stale until the first run has finished.
#
# The dashboard must never take the control plane down, and this is how:
#   * nothing in here calls fail or wait_ready (which calls fail): whatever is
#     missing or wrong is one WARNING that names it, DASHBOARD_STATUS carries
#     the outcome to the UP banner, and main calls this as `start_dashboard ||
#     ...`, which also turns errexit off inside it;
#   * a bad CONTROL_PLANE_DASHBOARD_PORT, CONTROL_PLANE_DASHBOARD_INTERVAL, CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT
#     or CONTROL_PLANE_DASHBOARD_RESTART_DELAY, or a port the plane already uses, is
#     found by dashboard_config_problem and costs the dashboard, not the boot
#     (unlike the function port range, which is fatal because Crossplane needs
#     the functions);
#   * both processes are started through start_bg, so they have their own
#     session and process group, their log under CONTROL_PLANE_LOG_DIR and their place in
#     shutdown, but the supervise loop treats their slots differently
#     (DASHBOARD_SLOTS): where any other component's exit tears the container
#     down, an exit of one of these two is a WARNING and a restart in the same
#     slot (dashboard_revive), CONTROL_PLANE_DASHBOARD_RESTART_DELAY seconds later at
#     first (60), doubling up to an hour while it keeps dying within ten
#     minutes of its start;
#   * one run of the script has a deadline (CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT, GNU
#     timeout), so a read that hangs costs one run, not the page for good.
#
# No credential is on a command line: the generator's arguments are the paths
# of the script, the kubeconfig and the page, the interval, the run timeout
# and the path of the work directory. The dashboard server, when the public
# listener is on, is given --public-listen, --public-host and --password-file,
# the last one the path of a mode 600 file holding the password: the password
# itself is on no command line and in no log, and the file is removed at boot
# and at shutdown. CONTROL_PLANE_DASHBOARD_PASSWORD itself leaves the supervisor's
# environment in main() before any component starts (the same rule as the two
# provider tokens), so no component ever carries it. The generator's
# environment is not the supervisor's:
# it is started with `env -i` and holds exactly PATH, HOME, KUBECTL (the
# plane's kubectl), XDG_RUNTIME_DIR (the work directory, below), GOMEMLIMIT
# when the operator gave dashboard-generator a share (start_bg would set it,
# and env -i would drop it again), and ADMIN_DASHBOARD_REQUEST_TIMEOUT when it
# is set. Nothing else is inherited, because the supervisor's environment can
# hold credentials at this point (CONTROL_PLANE_ADMIN_TOKEN when the bearer token is on,
# and whatever the platform injected) and the script, kubectl and jq need none
# of them: the script reads the plane through the kubeconfig file it is given.
# TZ and LANG are left out too: the script formats its times with `date -u`.
# The loop is a fixed string run by `bash -c` with those six positional
# arguments, with no eval and no interpolation into the program text. It is
# not the supervisor re-invoked with a sub-command, because this script's
# configuration block would run again in the child against whatever part of
# the configuration happens to be exported.
#
# The work directory. Each run of the script makes a private directory,
# admin-dashboard.XXXXXXXX (mode 700), which can hold the kubeconfig of a
# target cluster (mode 600), and removes it in its exit trap. A run that is
# KILLed (10 s after the deadline's TERM, or by dashboard_sweep) runs no trap,
# so that directory must be somewhere the supervisor knows and cleans. The
# script looks in XDG_RUNTIME_DIR first, and the supervisor points that at
# DASHBOARD_WORK, a mode 700 directory it creates in start_dashboard
# (dashboard_work_prepare):
#   /dev/shm/control-plane-dashboard.XXXXXXXX   tmpfs, so nothing reaches a
#                                               disk; the usual case;
#   CONTROL_PLANE_RUN_DIR/dashboard/work                   when /dev/shm is not a writable
#                                               directory: the container's
#                                               ephemeral disk, never the
#                                               volume, said in one log line.
# What is removed when (dashboard_work_sweep and the loop; always
# DASHBOARD_WORK/admin-dashboard.*, never the directory itself while the
# generator may run):
#   * by the loop after every run, whatever its status, next to the page's
#     temporary files;
#   * by dashboard_revive when it finds the generator dead (right after the
#     sweep of its processes) and again just before it starts the next one;
#   * at boot in the fallback directory, which keeps its name across a
#     supervisor restart in the same container;
#   * at shutdown the whole DASHBOARD_WORK, after every component has been
#     stopped and waited for: one rm -rf of a small directory whose result is
#     ignored, so it cannot fail the shutdown. A supervisor that is KILLed
#     leaves it behind: in a container the tmpfs and the run dir die with it;
#     on a host (the native harness) an empty control-plane-dashboard.*
#     directory can stay in /dev/shm, with content only if a run was in
#     flight at that moment.
# ------------------------------------------------------------------------------
DASHBOARD_DIR="${CONTROL_PLANE_RUN_DIR}/dashboard"
DASHBOARD_PAGE="${DASHBOARD_DIR}/index.html"
DASHBOARD_WORK=""
# Extra arguments for the server when the public listener is on (--public-listen
# CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT, --public-host RAILWAY_PUBLIC_DOMAIN,
# --password-file ${DASHBOARD_DIR}/dashboard.password); empty otherwise, so
# dashboard_launch appends nothing. Set by start_dashboard and kept for the
# restarts dashboard_revive does.
DASHBOARD_PUBLIC_SERVER_ARGS=()
DASHBOARD_STATUS="WARNING: not started (see log)"
# Indexed by kind, 0 the server and 1 the generator: the slot in PIDS/NAMES,
# when it was last started, when it was found dead, the current restart delay.
DASHBOARD_SLOTS=()
DASHBOARD_STARTED=()
DASHBOARD_DIED=()
DASHBOARD_DELAY=()
# $1 the script, $2 the plane's read-only kubeconfig (dashboard-reader), $3 the page, $4 the interval, $5
# the deadline of one run, $6 the work directory (also the XDG_RUNTIME_DIR of
# this loop's environment, which is how the script finds it). The script's
# stdout is its one summary line, logged with a timestamp; its stderr goes to
# the log as it is (it never forwards kubectl's). A failed or timed-out run
# leaves the previous page in place, its leftover temporary page
# (.admin-dashboard.*, beside the page) and its leftover work directory
# ($6/admin-dashboard.*, which a KILLed run cannot remove itself) are removed,
# and the loop goes on. The rm -rf runs only for an absolute $6 whose second
# character is not a slash: an empty or mangled argument must never turn the
# glob into /admin-dashboard.*.
#
# GNU timeout puts itself and the script in a process group of their own, so
# that at the deadline it can signal the script and everything the script
# started (kubectl, jq): TERM, then KILL 10 s later. That group is therefore
# not the generator's, and the supervisor's TERM to the generator's group at
# shutdown would not reach it. Hence the shape of the loop: the run and the
# sleep are background jobs the loop waits for (a trap interrupts `wait`, not
# a foreground command), and the trap passes TERM on to the run in flight and
# exits at once, so the generator never makes shutdown wait. A TERM that
# arrives between `... &` and `run=$!` finds no pid noted: the trap then
# signals the loop's own children instead (pkill -P, when pkill exists), and
# timeout passes a TERM it receives on to the script. A generator that
# is KILLed cannot pass anything on; dashboard_revive then kills its whole
# session, and a run it left behind ends at its deadline at the latest. The
# summary line goes through a file because the run is a background job.
# 124 is timeout's status for a run it stopped; 137 is its status when it had
# to KILL, told apart from a run killed by something else by the time it took.
DASHBOARD_GENERATOR_LOOP='
run=""
stop() {
  if [ -n "${run}" ]; then
    kill -TERM -- "-${run}" 2>/dev/null || kill -TERM "${run}" 2>/dev/null
  else
    pkill -TERM -P $$ 2>/dev/null || true
  fi
  exit 143
}
trap stop TERM INT HUP
dir="${3%/*}"
out="${dir}/.admin-dashboard.stdout"
while :; do
  SECONDS=0
  timeout -k 10 "$5" "$1" --kubeconfig "$2" --output "$3" >"${out}" &
  run=$!
  wait "${run}"
  rc=$?
  run=""
  if [ "${rc}" -eq 0 ]; then
    printf "%s %s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(head -c 4096 "${out}")"
  elif [ "${rc}" -eq 124 ] || { [ "${rc}" -eq 137 ] && [ "${SECONDS}" -ge "$5" ]; }; then
    printf "%s WARNING: %s did not finish within %ss (CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT) and was stopped; the page keeps what the last good run wrote (none yet: the server answers 503); next run in %ss\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$5" "$4"
  else
    printf "%s WARNING: %s exited with status %s; the page keeps what the last good run wrote (none yet: the server answers 503); next run in %ss\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${rc}" "$4"
  fi
  rm -f -- "${dir}"/.admin-dashboard.*
  case "${6:-}" in /[!/]*) rm -rf -- "${6%/}"/admin-dashboard.* 2>/dev/null ;; esac
  sleep "$4" &
  run=$!
  wait "${run}" || exit 1
  run=""
done'

# dashboard_config_problem: prints why the dashboard settings cannot be used,
# or nothing. The port must be free of every port the plane listens on
# (PLANE_PORT_VARS) and of the function port range. The public port, when the
# public listener is on, is held to the same rules, plus a clash with the
# loopback port of this dashboard; the password is not checked here, because a
# bad one turns off only the public listener (start_dashboard).
dashboard_config_problem() {
  local v lo hi f
  if ! [[ "${CONTROL_PLANE_DASHBOARD_PORT}" =~ ^[1-9][0-9]{3,4}$ ]] || [ "${CONTROL_PLANE_DASHBOARD_PORT}" -lt 1024 ] || [ "${CONTROL_PLANE_DASHBOARD_PORT}" -gt 65535 ]; then
    printf 'CONTROL_PLANE_DASHBOARD_PORT must be a port from 1024 to 65535 (got "%s")' "${CONTROL_PLANE_DASHBOARD_PORT}"; return 0
  fi
  if ! [[ "${CONTROL_PLANE_DASHBOARD_INTERVAL}" =~ ^[1-9][0-9]{1,8}$ ]]; then
    printf 'CONTROL_PLANE_DASHBOARD_INTERVAL must be an integer number of seconds, 10 or more (got "%s")' "${CONTROL_PLANE_DASHBOARD_INTERVAL}"; return 0
  fi
  if ! [[ "${CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT}" =~ ^[1-9][0-9]{1,8}$ ]] || [ "${CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT}" -lt 30 ]; then
    printf 'CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT must be an integer number of seconds, 30 or more (got "%s")' "${CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT}"; return 0
  fi
  # The upper bound is the cap of the doubling: a larger base would be cut
  # down to it on the second death.
  if ! [[ "${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}" =~ ^[1-9][0-9]{0,3}$ ]] || [ "${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}" -gt 3600 ]; then
    printf 'CONTROL_PLANE_DASHBOARD_RESTART_DELAY must be an integer number of seconds from 1 to 3600 (got "%s")' "${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}"; return 0
  fi
  for v in ${PLANE_PORT_VARS}; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || continue
    if [ "${!v}" -eq "${CONTROL_PLANE_DASHBOARD_PORT}" ]; then
      printf 'CONTROL_PLANE_DASHBOARD_PORT=%s is also %s; move CONTROL_PLANE_DASHBOARD_PORT' "${CONTROL_PLANE_DASHBOARD_PORT}" "${v}"; return 0
    fi
  done
  if [ "${#FUNCTION_NAMES[@]}" -gt 0 ]; then
    lo="${CONTROL_PLANE_FUNCTION_PORT_BASE}"; hi=$(( CONTROL_PLANE_FUNCTION_PORT_BASE + ${#FUNCTION_NAMES[@]} - 1 ))
    if [ "${CONTROL_PLANE_DASHBOARD_PORT}" -ge "${lo}" ] && [ "${CONTROL_PLANE_DASHBOARD_PORT}" -le "${hi}" ]; then
      printf 'CONTROL_PLANE_DASHBOARD_PORT=%s is inside the function port range %s-%s (CONTROL_PLANE_FUNCTION_PORT_BASE); move CONTROL_PLANE_DASHBOARD_PORT' "${CONTROL_PLANE_DASHBOARD_PORT}" "${lo}" "${hi}"; return 0
    fi
  fi
  # The public listener's own settings are checked by dashboard_public_problem
  # in start_dashboard: a bad one costs that listener alone, never the loopback
  # dashboard.
  # The two process names are also their log files; a function of the same
  # name would write into the same file.
  for f in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
    case "${f}" in dashboard|dashboard-generator)
      printf 'CONTROL_PLANE_FUNCTIONS has an entry named "%s", the name of a dashboard process; rename the function binary' "${f}"; return 0 ;;
    esac
  done
  # start_bg reads these overrides; a malformed one would break it mid-start.
  for f in dashboard dashboard-generator; do
    v="$(gomemlimit_share "${f}")" || { printf '%s must be a percentage (0-100)' "${v}"; return 0; }
  done
  return 0
}

# dashboard_public_problem: print why the public listener's port or bind
# address cannot be used, or nothing. Called only with CONTROL_PLANE_DASHBOARD_PUBLIC=true
# and after dashboard_config_problem has accepted the loopback settings.
dashboard_public_problem() {
  local v lo hi
  if ! [[ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" =~ ^[1-9][0-9]{3,4}$ ]] || [ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" -lt 1024 ] || [ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" -gt 65535 ]; then
    printf 'CONTROL_PLANE_DASHBOARD_PUBLIC_PORT must be a port from 1024 to 65535 (got "%s")' "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}"; return 0
  fi
  # All interfaces for Railway's edge, or loopback for the native harness.
  case "${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND}" in
    0.0.0.0|127.0.0.1) ;;
    *) printf 'CONTROL_PLANE_DASHBOARD_PUBLIC_BIND must be 0.0.0.0 or 127.0.0.1 (got "%s")' "${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND}"; return 0 ;;
  esac
  if [ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" -eq "${CONTROL_PLANE_DASHBOARD_PORT}" ]; then
    printf 'CONTROL_PLANE_DASHBOARD_PUBLIC_PORT=%s is also CONTROL_PLANE_DASHBOARD_PORT; move CONTROL_PLANE_DASHBOARD_PUBLIC_PORT' "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}"; return 0
  fi
  for v in ${PLANE_PORT_VARS}; do
    [[ "${!v}" =~ ^[0-9]+$ ]] || continue
    if [ "${!v}" -eq "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" ]; then
      printf 'CONTROL_PLANE_DASHBOARD_PUBLIC_PORT=%s is also %s; move CONTROL_PLANE_DASHBOARD_PUBLIC_PORT' "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" "${v}"; return 0
    fi
  done
  if [ "${#FUNCTION_NAMES[@]}" -gt 0 ]; then
    lo="${CONTROL_PLANE_FUNCTION_PORT_BASE}"; hi=$(( CONTROL_PLANE_FUNCTION_PORT_BASE + ${#FUNCTION_NAMES[@]} - 1 ))
    if [ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" -ge "${lo}" ] && [ "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" -le "${hi}" ]; then
      printf 'CONTROL_PLANE_DASHBOARD_PUBLIC_PORT=%s is inside the function port range %s-%s (CONTROL_PLANE_FUNCTION_PORT_BASE); move CONTROL_PLANE_DASHBOARD_PUBLIC_PORT' "${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" "${lo}" "${hi}"; return 0
    fi
  fi
  return 0
}

# dashboard_launch KIND: start the server (0) or the generator (1) through
# start_bg, which appends it to PIDS/NAMES. The server gets the public listener
# arguments from DASHBOARD_PUBLIC_SERVER_ARGS when start_dashboard armed them
# (empty otherwise, so nothing is appended) and keeps them across a restart.
# The generator gets an environment
# built here from nothing (see the step 12 comment for what and why). start_bg
# puts `env GOMEMLIMIT=...` in front of a component that has a share, which the
# `env -i` after it would drop; the same value is therefore put back in the
# allow-list. dashboard-generator has no share unless
# CONTROL_PLANE_GOMEMLIMIT_PCT_DASHBOARD_GENERATOR gives it one (it is bash; the value
# would reach the kubectl processes of a run).
dashboard_launch() {
  local -a genv=()
  local share
  case "$1" in
    0) start_bg dashboard "${CONTROL_PLANE_DASHBOARD_BIN}" \
         --listen "127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}" \
         --file "${DASHBOARD_PAGE}" \
         ${DASHBOARD_PUBLIC_SERVER_ARGS[@]+"${DASHBOARD_PUBLIC_SERVER_ARGS[@]}"} ;;
    1) genv=("PATH=${PATH}" "HOME=${HOME:-${CONTROL_PLANE_HOME}}" "KUBECTL=${CONTROL_PLANE_BIN_DIR}/kubectl" "XDG_RUNTIME_DIR=${DASHBOARD_WORK}")
       [ -z "${ADMIN_DASHBOARD_REQUEST_TIMEOUT:-}" ] || genv+=("ADMIN_DASHBOARD_REQUEST_TIMEOUT=${ADMIN_DASHBOARD_REQUEST_TIMEOUT}")
       if [ "${CONTROL_PLANE_GOMEMLIMIT_ENABLED}" = "true" ] && [ -n "${MEMORY_LIMIT_BYTES}" ]; then
         share="$(gomemlimit_share dashboard-generator)" || share=0
         [ "${share}" -eq 0 ] || genv+=("GOMEMLIMIT=$(( MEMORY_LIMIT_BYTES * share / 100 / 1048576 ))MiB")
       fi
       start_bg dashboard-generator env -i "${genv[@]}" \
         bash -c "${DASHBOARD_GENERATOR_LOOP}" dashboard-generator \
         "${CONTROL_PLANE_DASHBOARD_SCRIPT}" "${KUBECONFIG_DASHBOARD}" "${DASHBOARD_PAGE}" \
         "${CONTROL_PLANE_DASHBOARD_INTERVAL}" "${CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT}" \
         "${DASHBOARD_WORK}" ;;
  esac
  DASHBOARD_STARTED[$1]="$(date +%s)"
}

# dashboard_work_prepare: create the generator's work directory and set
# DASHBOARD_WORK (see the step 12 comment). tmpfs first, so that a target
# cluster's kubeconfig never reaches a disk; the run dir when /dev/shm is not
# a writable directory or mktemp fails there. mktemp -d creates mode 700; the
# chmod says so again. Returns 1, with DASHBOARD_WORK empty, when neither can
# be made or the run dir is not an absolute path: the caller then reports the dashboard unavailable, because without
# this directory the script would pick a place the supervisor cannot clean.
dashboard_work_prepare() {
  local d=""
  DASHBOARD_WORK=""
  if [ -d /dev/shm ] && [ -w /dev/shm ]; then
    d="$(mktemp -d /dev/shm/control-plane-dashboard.XXXXXXXX 2>/dev/null)" || d=""
    if [ -n "${d}" ] && chmod 700 "${d}" 2>/dev/null; then
      DASHBOARD_WORK="${d}"
      return 0
    fi
    # Created but not usable: do not leave it behind.
    case "${d}" in /dev/shm/control-plane-dashboard.?*) rmdir "${d}" 2>/dev/null || true ;; esac
  fi
  d="${DASHBOARD_DIR}/work"
  # Only a path dashboard_work_sweep accepts, checked before anything is
  # created: a relative CONTROL_PLANE_RUN_DIR would give a directory that is never
  # cleaned, kubeconfigs of KILLed runs included.
  case "${d}" in /[!/]*/dashboard/work) ;; *) return 1 ;; esac
  mkdir -p "${d}" 2>/dev/null && chmod 700 "${d}" 2>/dev/null && [ -w "${d}" ] || return 1
  DASHBOARD_WORK="${d}"
  # This name outlives a supervisor restart in the same container, so what a
  # KILLed run of the previous supervisor left is still here.
  dashboard_work_sweep
  log "admin dashboard: /dev/shm is not a writable directory, so the generator's work directory is ${DASHBOARD_WORK} (mode 700): kubeconfigs of target clusters pass through the container's ephemeral disk there (never the volume) and are removed after every run"
  return 0
}

# dashboard_work_sweep [all]: remove what runs of the script left in the work
# directory (admin-dashboard.*), or with `all` the directory itself (shutdown
# only). Nothing happens unless DASHBOARD_WORK is one of the two paths
# dashboard_work_prepare can have set, checked by shape here rather than
# trusted: an empty or damaged value must never reach rm -rf as
# /admin-dashboard.* or as a directory that is not ours. Never fails.
dashboard_work_sweep() {
  local w="${DASHBOARD_WORK:-}"
  case "${w}" in
    /dev/shm/control-plane-dashboard.?*) ;;
    /[!/]*/dashboard/work) [ "${w}" = "${DASHBOARD_DIR:-}/work" ] || return 0 ;;
    *) return 0 ;;
  esac
  if [ "${1:-}" = "all" ]; then
    rm -rf -- "${w}" 2>/dev/null || true
  else
    rm -rf -- "${w}"/admin-dashboard.* 2>/dev/null || true
  fi
  return 0
}

# dashboard_sweep PID: KILL what a dead dashboard process left behind. start_bg
# gave it a session and a process group of its own (setsid), so its children
# are found by those ids: the group holds the generator's sleep, the session
# also holds a run under timeout (the script, kubectl, jq), which is in a
# group of its own (see the loop's comment). The
# pid is checked first: an empty or non-numeric value must never reach `kill
# -- -...`, and 0 and 1 are refused because -0 would be the supervisor's own
# group and -1 every process this uid may signal. Without setsid there is no
# such group or session and both commands find nothing. The pid of a dead
# process can in principle be given to a new one before this runs (one 5 s
# tick at most); a group id that still has members cannot, so when there is
# something to sweep the id is still theirs. Also called by shutdown for each
# dashboard slot. NAME ($2, optional) is for the one log line, written only
# when there was something to kill: the members are counted first, with pgrep
# when it exists (without it the sweep is silent, not skipped). The count is
# taken a moment before the KILL, so a process that was already on its way
# out can be in it.
dashboard_sweep() {
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] && [ "$1" -gt 1 ] || return 0
  local n=0
  if command -v pgrep >/dev/null 2>&1; then
    n="$( { pgrep -g "$1"; pgrep -s "$1"; true; } 2>/dev/null | sort -u | wc -l )" || n=0
    n="${n//[!0-9]/}"
    [ -n "${n}" ] || n=0
  fi
  kill -KILL -- "-$1" 2>/dev/null || true
  if command -v pkill >/dev/null 2>&1; then pkill -KILL -s "$1" 2>/dev/null || true; fi
  [ "${n}" -eq 0 ] || log "admin dashboard: stopped ${n} leftover process(es) of ${2:-pid $1}" || true
  return 0
}

# dashboard_kind SLOT: prints 0 or 1 when SLOT (an index in PIDS) holds a
# dashboard process, and returns 1 when it holds a real component.
dashboard_kind() {
  local k
  for k in 0 1; do
    if [ "${DASHBOARD_SLOTS[$k]:-}" = "$1" ]; then printf '%s' "${k}"; return 0; fi
  done
  return 1
}

# dashboard_revive SLOT KIND: called from the supervise loop, every tick, for
# a dashboard slot whose process is not running. The first call after the
# death reaps it, kills what it left behind (dashboard_sweep: a killed
# generator's script, kubectl, jq and sleep would otherwise run on beside
# their successors), says so and empties the slot (shutdown skips an empty
# slot, and a recycled pid can then never be signalled in its place); a later
# call, once the delay has passed, starts the process again and moves it from
# the end of PIDS/NAMES, where start_bg put it, back into its slot. The delay
# is CONTROL_PLANE_DASHBOARD_RESTART_DELAY for a first death and for one after ten
# minutes or more of life, and doubles, up to an hour, for each death sooner
# than that. The caller invokes this as `dashboard_revive ... || true`:
# nothing in here may take the supervisor down.
dashboard_revive() {
  local i="$1" k="$2" now rc=0 lived last
  now="$(date +%s)"
  if [ -n "${PIDS[$i]}" ]; then
    wait "${PIDS[$i]}" 2>/dev/null || rc=$?
    dashboard_sweep "${PIDS[$i]}" "${NAMES[$i]:-}" || true
    # The swept run could not remove its work directory (a kubeconfig may be
    # in it); do not let it wait for the restart delay.
    [ "${k}" != 1 ] || dashboard_work_sweep || true
    lived=$(( now - ${DASHBOARD_STARTED[$k]:-0} ))
    if [ "${lived}" -ge 600 ] || [ -z "${DASHBOARD_DELAY[$k]:-}" ]; then
      DASHBOARD_DELAY[$k]="${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}"
    else
      DASHBOARD_DELAY[$k]=$(( DASHBOARD_DELAY[$k] * 2 ))
      [ "${DASHBOARD_DELAY[$k]}" -le 3600 ] || DASHBOARD_DELAY[$k]=3600
    fi
    DASHBOARD_DIED[$k]="${now}"
    log "WARNING: ${NAMES[$i]} (pid ${PIDS[$i]}) exited with status ${rc} after ${lived}s. Only the admin dashboard is affected; the control plane keeps running. Restarting it in ${DASHBOARD_DELAY[$k]}s; the reason is in ${CONTROL_PLANE_LOG_DIR}/${NAMES[$i]}.log (CONTROL_PLANE_DASHBOARD=false turns the dashboard off)"
    PIDS[$i]=""
    return 0
  fi
  [ $(( now - ${DASHBOARD_DIED[$k]:-0} )) -ge "${DASHBOARD_DELAY[$k]:-${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}}" ] || return 0
  # A generator that died mid-run can leave the script's temporary page behind
  # (and the loop's own stdout file); same sweep as at boot, the page stays.
  # The work directory is emptied once more: without pkill a run of the dead
  # generator can have outlived the sweep until its deadline.
  [ "${k}" != 1 ] || rm -f -- "${DASHBOARD_DIR}"/.admin-dashboard.* 2>/dev/null || true
  [ "${k}" != 1 ] || dashboard_work_sweep || true
  last="${#PIDS[@]}"   # where start_bg appends
  dashboard_launch "${k}"
  if [ "${#PIDS[@]}" -le "${last}" ]; then
    # start_bg appended nothing. Count it as a death now, so the next attempt
    # waits the delay, doubled as after a death, instead of coming back on
    # every 5 s tick.
    DASHBOARD_DIED[$k]="$(date +%s)"
    DASHBOARD_DELAY[$k]=$(( ${DASHBOARD_DELAY[$k]:-${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}} * 2 ))
    [ "${DASHBOARD_DELAY[$k]}" -le 3600 ] || DASHBOARD_DELAY[$k]=3600
    log "WARNING: the admin dashboard process of slot ${i} could not be started again; next attempt in ${DASHBOARD_DELAY[$k]:-${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}}s. The control plane keeps running"
    return 0
  fi
  PIDS[$i]="${PIDS[$last]}"
  unset "PIDS[${last}]" "NAMES[${last}]"
}

# dashboard_public_host_valid NAME: true only for a plain DNS name, the shape
# the server accepts for --public-host (labels of letters, digits and inner
# hyphens, 63 bytes each, 253 in all, and not a dotted quad).
dashboard_public_host_valid() {
  local host="$1" label
  local -a labels=()
  [[ "${host}" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  [ "${#host}" -le 253 ] || return 1
  [[ "${host}" != .* && "${host}" != *. && "${host}" != *..* ]] || return 1
  [[ ! "${host}" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
  IFS=. read -r -a labels <<< "${host}"
  [ "${#labels[@]}" -gt 0 ] || return 1
  for label in "${labels[@]}"; do
    [ "${#label}" -le 63 ] || return 1
    [[ "${label}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
  done
  return 0
}

# dashboard_rbac_apply: write the generator's read-only kubeconfig and
# server-side apply the cluster-wide half of its permissions (see the step 12
# comment). Returns 1 on any failure, and the caller reports the dashboard
# unavailable: running the generator as admin-internal instead would undo the
# point of the identity. The manifest is
# CONTROL_PLANE_MANIFESTS_DIR/dashboard-reader.yaml, not under
# CONTROL_PLANE_COMPOSITIONS_DIR, so the dashboard does not depend on that
# directory being set. Its Group subject must be DASHBOARD_READER_GROUP, the O
# of the certificate: a file that does not name it would bind nobody, so it
# is refused before the apply. Applied by the supervisor (admin-internal) on every
# boot with --force-conflicts, so a rule added by hand is overwritten (rules
# is an atomic list) and the role is exactly this one. Nothing here grants
# Secrets: the per-cluster Roles of the KubernetesCluster Composition do that,
# by name. The apply goes through kc_retry (3 attempts, 5 s apart), so an API
# server that is briefly unready right after the boot does not cost the
# dashboard for the container's lifetime, and a stuck one holds up the UP
# banner by at most about 100 s. kubectl's diagnostics go to the log; the
# manifest holds no secret.
dashboard_rbac_apply() {
  local manifest="${CONTROL_PLANE_MANIFESTS_DIR}/dashboard-reader.yaml"
  rm -f -- "${KUBECONFIG_DASHBOARD}" 2>/dev/null || true
  # The KubernetesCluster Composition withholds the per-cluster Secret grant
  # in the literal namespace crossplane-system, where the provider tokens are.
  # Were the plane's namespace moved, that guard would protect the wrong
  # namespace, so the reader identity is not set up at all.
  crossplane_namespace_literal "admin dashboard" \
    "the KubernetesCluster Composition's Secret-grant guard names, so the read-only identity is not set up" \
    || return 1
  # The Group must also match the KubernetesCluster Composition's RoleBinding
  # (see dashboard-reader.yaml); the caller reports the identity not set up.
  manifest_names_group "${manifest}" binds DASHBOARD_READER_GROUP "admin dashboard: the read-only identity" \
    || return 1
  if ! { write_kubeconfig "${KUBECONFIG_DASHBOARD}" "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}" dashboard-reader \
         && [ -s "${KUBECONFIG_DASHBOARD}" ]; } 2>/dev/null; then
    rm -f -- "${KUBECONFIG_DASHBOARD}" 2>/dev/null || true
    log "WARNING: admin dashboard: the read-only kubeconfig ${KUBECONFIG_DASHBOARD} could not be written from ${CONTROL_PLANE_PKI_DIR}/dashboard-reader.{crt,key} by uid $(id -u); check CONTROL_PLANE_HOME and the PKI dir"
    return 1
  fi
  kc_retry "admin dashboard: applying ClusterRole/ClusterRoleBinding control-plane-dashboard-reader" \
    apply --server-side --force-conflicts -f "${manifest}" && return 0
  # No fallback: without its own RBAC the generator does not run at all, never
  # as admin-internal.
  log "WARNING: admin dashboard: ClusterRole/ClusterRoleBinding control-plane-dashboard-reader could not be applied after 3 attempts (kubectl's diagnostics above); the generator never falls back to the admin kubeconfig"
  return 1
}

start_dashboard() {
  # A kubeconfig of an earlier boot must not linger when the dashboard is off
  # or unavailable this time; dashboard_rbac_apply writes it afresh.
  rm -f -- "${KUBECONFIG_DASHBOARD}" 2>/dev/null || true
  # true is on and false is off. Anything else (1, yes, TRUE) is off as well,
  # but said so: an operator who wrote it most likely meant on, and a banner
  # reading CONTROL_PLANE_DASHBOARD=false would send them looking in the wrong place.
  case "${CONTROL_PLANE_DASHBOARD}" in
    true) ;;
    false)
      DASHBOARD_STATUS="off (CONTROL_PLANE_DASHBOARD=false)"
      log "admin dashboard off (CONTROL_PLANE_DASHBOARD=false)"
      return 0 ;;
    *)
      DASHBOARD_STATUS="off (CONTROL_PLANE_DASHBOARD is neither true nor false)"
      log "WARNING: CONTROL_PLANE_DASHBOARD must be true or false (got \"${CONTROL_PLANE_DASHBOARD}\"); the admin dashboard is off"
      return 0 ;;
  esac
  # The public listener is opt-in on the exact value true. Anything else but
  # false (1, yes, TRUE) leaves it off, said once; the loopback listener below
  # is unaffected either way.
  case "${CONTROL_PLANE_DASHBOARD_PUBLIC}" in
    true|false) ;;
    *)
      log "WARNING: CONTROL_PLANE_DASHBOARD_PUBLIC must be true or false (got \"${CONTROL_PLANE_DASHBOARD_PUBLIC}\"); the public admin dashboard listener is off and the loopback listener keeps serving" ;;
  esac
  local missing="" detail="" problem public_problem public_listener=0
  # main() already took CONTROL_PLANE_DASHBOARD_PASSWORD out of the environment before the
  # first component started (see the note there); this is the copy it kept.
  local dashboard_password="${DASHBOARD_PASSWORD:-}"
  # The server counts bytes (len), not characters: count the same way here, so
  # a multibyte password the server would refuse cannot pass this check and
  # then fail the server's startup (wc -c counts bytes, as the server does).
  local dashboard_password_bytes=0
  if [ ! -x "${CONTROL_PLANE_DASHBOARD_BIN}" ]; then
    missing="dashboard binary"; detail="${CONTROL_PLANE_DASHBOARD_BIN} is not an executable (CONTROL_PLANE_DASHBOARD_BIN; the image builds it from cmd/dashboard)"
  fi
  if [ ! -x "${CONTROL_PLANE_DASHBOARD_SCRIPT}" ]; then
    missing="${missing}${missing:+, }admin-dashboard.sh"; detail="${detail}${detail:+; }${CONTROL_PLANE_DASHBOARD_SCRIPT} is not an executable (CONTROL_PLANE_DASHBOARD_SCRIPT; the image copies hack/admin-dashboard.sh there)"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    missing="${missing}${missing:+, }jq"; detail="${detail}${detail:+; }jq is not on PATH (the script needs it; apk add jq in the image, or install it on the host)"
  fi
  if ! command -v timeout >/dev/null 2>&1; then
    missing="${missing}${missing:+, }timeout"; detail="${detail}${detail:+; }timeout is not on PATH (GNU coreutils; it enforces CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT on one run of the script)"
  fi
  if [ -n "${missing}" ]; then
    DASHBOARD_STATUS="unavailable (${missing} missing)"
    log "WARNING: admin dashboard unavailable: ${detail}. The control plane runs without it; set CONTROL_PLANE_DASHBOARD=false to silence this"
    return 0
  fi
  problem="$(dashboard_config_problem)" || problem="its settings could not be checked"
  if [ -n "${problem}" ]; then
    DASHBOARD_STATUS="unavailable (configuration, see log)"
    log "WARNING: admin dashboard unavailable: ${problem}. The control plane runs without it"
    return 0
  fi
  # Before anything starts: without its read-only identity the generator does
  # not run at all (dashboard_rbac_apply).
  dashboard_rbac_apply || {
    DASHBOARD_STATUS="unavailable (no read-only identity for the generator, see log)"
    log "WARNING: admin dashboard unavailable: the generator's read-only identity could not be set up (see the WARNING above). The control plane runs without it"
    return 0
  }
  mkdir -p "${DASHBOARD_DIR}" && chmod 700 "${DASHBOARD_DIR}" \
    && rm -f "${DASHBOARD_PAGE}" "${DASHBOARD_DIR}/dashboard.password" "${DASHBOARD_DIR}"/.admin-dashboard.* \
    && [ -w "${DASHBOARD_DIR}" ] \
    || {
      DASHBOARD_STATUS="unavailable (cannot prepare ${DASHBOARD_DIR})"
      log "WARNING: admin dashboard unavailable: ${DASHBOARD_DIR} could not be created, set to mode 700 and emptied of the previous page by uid $(id -u); check CONTROL_PLANE_RUN_DIR. The control plane runs without it"
      return 0
    }
  dashboard_work_prepare || {
    DASHBOARD_STATUS="unavailable (cannot prepare the generator's work directory)"
    log "WARNING: admin dashboard unavailable: no private work directory for the generator could be created by uid $(id -u), neither under /dev/shm nor as ${DASHBOARD_DIR}/work; check /dev/shm and CONTROL_PLANE_RUN_DIR (which must be an absolute path). The control plane runs without it"
    return 0
  }

  # The public listener, only when asked for. A missing Railway domain or a
  # missing or unusable password turns off this listener alone, with one
  # WARNING that names the fix; the loopback listener below starts regardless.
  if [ "${CONTROL_PLANE_DASHBOARD_PUBLIC}" = "true" ]; then
    DASHBOARD_PUBLIC_HOST="${RAILWAY_PUBLIC_DOMAIN:-}"
    public_problem="$(dashboard_public_problem)" || public_problem="its settings could not be checked"
    if [ -n "${public_problem}" ]; then
      log "WARNING: admin dashboard public URL unavailable: ${public_problem}; the loopback listener keeps serving"
    elif [ -z "${DASHBOARD_PUBLIC_HOST}" ]; then
      log "WARNING: admin dashboard public URL unavailable: RAILWAY_PUBLIC_DOMAIN is not set. Create a domain for port ${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT} (railway domain --port ${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT} --service <service>) and redeploy; the loopback listener keeps serving"
    elif ! dashboard_public_host_valid "${DASHBOARD_PUBLIC_HOST}"; then
      log "WARNING: admin dashboard public URL unavailable: RAILWAY_PUBLIC_DOMAIN is not a valid DNS name; the loopback listener keeps serving"
    else
      # The server strips trailing CR/LF too; doing it here means the length
      # and the control-character check see what the server will use.
      while [ -n "${dashboard_password}" ]; do
        case "${dashboard_password}" in
          *$'\n') dashboard_password="${dashboard_password%$'\n'}" ;;
          *$'\r') dashboard_password="${dashboard_password%$'\r'}" ;;
          *) break ;;
        esac
      done
      # wc -c counts bytes whatever the locale, which is what the server does.
      dashboard_password_bytes="$(printf '%s' "${dashboard_password}" | wc -c | tr -d ' ')"
      if [ -z "${dashboard_password}" ]; then
        log "WARNING: admin dashboard public URL unavailable: CONTROL_PLANE_DASHBOARD_PASSWORD is not set (set it as a service variable, 16 bytes at least); the loopback listener keeps serving"
      elif [ "${dashboard_password_bytes}" -lt 16 ]; then
        log "WARNING: admin dashboard public URL unavailable: CONTROL_PLANE_DASHBOARD_PASSWORD is shorter than 16 bytes (set it as a service variable, 16 bytes at least); the loopback listener keeps serving"
      elif [[ "${dashboard_password}" == *[[:cntrl:]]* ]]; then
        log "WARNING: admin dashboard public URL unavailable: CONTROL_PLANE_DASHBOARD_PASSWORD contains a control character (set it as a service variable, printable characters only); the loopback listener keeps serving"
      elif printf '%s' "${dashboard_password}" > "${DASHBOARD_DIR}/dashboard.password" \
           && chmod 600 "${DASHBOARD_DIR}/dashboard.password"; then
        DASHBOARD_PUBLIC_SERVER_ARGS=( --public-listen "${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND}:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}" --public-host "${DASHBOARD_PUBLIC_HOST}" --password-file "${DASHBOARD_DIR}/dashboard.password" )
        public_listener=1
      else
        # Never leave a file of unknown mode behind, and never start the public
        # listener without its password.
        rm -f -- "${DASHBOARD_DIR}/dashboard.password" 2>/dev/null || true
        log "WARNING: admin dashboard public URL unavailable: ${DASHBOARD_DIR}/dashboard.password could not be written by uid $(id -u); check CONTROL_PLANE_RUN_DIR. The loopback listener keeps serving"
      fi
    fi
  fi

  # A slot is recorded only for a process start_bg really appended: a slot
  # that pointed at a real component would make that component's death
  # non-fatal.
  local slot="${#PIDS[@]}"
  dashboard_launch 0
  if [ "${#PIDS[@]}" -le "${slot}" ]; then
    DASHBOARD_STATUS="unavailable (the server could not be started, see log)"
    log "WARNING: admin dashboard unavailable: the server could not be started. The control plane runs without it"
    return 0
  fi
  DASHBOARD_SLOTS[0]="${slot}"
  # A local loop, not wait_ready: that one calls fail on a timeout. With the
  # public listener on, /healthz must answer on both ports before READY; each
  # is polled in the same 15 s window, and one that stays silent is a WARNING,
  # never fatal. The public listener checks the Host header before /healthz, so
  # that probe sends the domain it was given.
  local t answered=0 public_answered=0 wait_on
  wait_on="127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}"
  [ "${public_listener}" -eq 0 ] || wait_on="${wait_on} and 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}"
  log "waiting for dashboard /healthz on ${wait_on} (timeout 15s)"
  for (( t=0; t<15; t++ )); do
    if [ "${answered}" -eq 0 ] \
       && curl -fsS --max-time 2 "http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}/healthz" >/dev/null 2>&1; then answered=1; fi
    if [ "${public_listener}" -eq 1 ] && [ "${public_answered}" -eq 0 ] \
       && curl -fsS --max-time 2 -H "Host: ${DASHBOARD_PUBLIC_HOST}" "http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}/healthz" >/dev/null 2>&1; then public_answered=1; fi
    if [ "${answered}" -eq 1 ] && { [ "${public_listener}" -eq 0 ] || [ "${public_answered}" -eq 1 ]; }; then break; fi
    sleep 1
  done
  slot="${#PIDS[@]}"
  dashboard_launch 1
  if [ "${#PIDS[@]}" -le "${slot}" ]; then
    DASHBOARD_STATUS="WARNING: 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} serves no page: the generator could not be started (see log)"
    log "WARNING: the dashboard generator could not be started, so 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} keeps answering 503. The control plane runs without it"
    return 0
  fi
  DASHBOARD_SLOTS[1]="${slot}"
  # An answer on the port proves the server only while the server is alive:
  # if it has exited (its port was taken, say), the answer came from something
  # else, or it died just after. Not READY then, and never fatal: the supervise
  # loop finds the dead slot on its first tick and restarts it.
  local server_pid="${PIDS[${DASHBOARD_SLOTS[0]}]:-}"
  if [ -z "${server_pid}" ] || ! kill -0 "${server_pid}" 2>/dev/null; then
    DASHBOARD_STATUS="WARNING: starting: the server on 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} exited during startup and is restarted in ${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}s (page rewritten every ${CONTROL_PLANE_DASHBOARD_INTERVAL}s)"
    log "WARNING: the dashboard server (pid ${server_pid:-unknown}) exited during startup; see ${CONTROL_PLANE_LOG_DIR}/dashboard.log (another process on 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}? move CONTROL_PLANE_DASHBOARD_PORT). The control plane runs without it, and the supervisor restarts the server in about ${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}s"
  elif [ "${answered}" -eq 1 ] && { [ "${public_listener}" -eq 0 ] || [ "${public_answered}" -eq 1 ]; }; then
    log "READY: dashboard /healthz"
    if [ "${public_listener}" -eq 1 ]; then
      DASHBOARD_STATUS="http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} (loopback; port forward) and https://${DASHBOARD_PUBLIC_HOST}/ (password); page rewritten every ${CONTROL_PLANE_DASHBOARD_INTERVAL}s"
    else
      DASHBOARD_STATUS="http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} (loopback only, reach it with a port forward; page rewritten every ${CONTROL_PLANE_DASHBOARD_INTERVAL}s)"
    fi
  elif [ "${answered}" -eq 1 ]; then
    DASHBOARD_STATUS="WARNING: 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} serves the page but the public listener on 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT} did not answer /healthz within 15s (page rewritten every ${CONTROL_PLANE_DASHBOARD_INTERVAL}s)"
    log "WARNING: the dashboard's public listener did not answer /healthz on 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT} within 15s; the loopback listener keeps serving. Check that RAILWAY_PUBLIC_DOMAIN names this service's domain and targets CONTROL_PLANE_DASHBOARD_PUBLIC_PORT; see ${CONTROL_PLANE_LOG_DIR}/dashboard.log"
  else
    DASHBOARD_STATUS="WARNING: 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} did not answer /healthz within 15s (page rewritten every ${CONTROL_PLANE_DASHBOARD_INTERVAL}s)"
    log "WARNING: the dashboard server did not answer /healthz on 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT} within 15s; see ${CONTROL_PLANE_LOG_DIR}/dashboard.log (another process on that port? move CONTROL_PLANE_DASHBOARD_PORT). The control plane runs without it, and the supervisor restarts the server if it has exited"
  fi
  local public_note=""
  [ "${public_listener}" -eq 0 ] || public_note=", public https://${DASHBOARD_PUBLIC_HOST}/ (password)"
  log "admin dashboard: page ${DASHBOARD_PAGE}, logs ${CONTROL_PLANE_LOG_DIR}/dashboard.log and ${CONTROL_PLANE_LOG_DIR}/dashboard-generator.log, generator work directory ${DASHBOARD_WORK}${public_note}"
}

# ------------------------------------------------------------------------------
# Step 7: credentials + provider
#
# $RAILWAY_TOKEN must be a Railway *workspace or account* token. Project tokens
# fail with "Not Authorized" because the Terraform provider only ever sends an
# `Authorization: Bearer` header. $DIGITALOCEAN_TOKEN (step 8) is a
# DigitalOcean personal access token with custom scopes; both follow the same
# path below.
#
# B4: each token is taken out of the environment before any component starts
# (take_railway_token / take_digitalocean_token, called from main()), so no
# component inherits it. Only [A-Za-z0-9._-] is accepted. Two separate
# reasons, kept apart on purpose:
# the invariant is that the set never admits a quote, a backslash, whitespace
# or a control character, which is what keeps the hand-built JSON below safe
# (the supervisor does not depend on jq); the width within that invariant is a matter of what
# the issuer hands out, and it is a character-set check, not a format check,
# so do not narrow it to one token shape (docs/getting-started/authentication.md).
# Two copies remain and are accepted: the short-lived
# root-phase helpers (find, chown, su-exec) run before the drop with it, and
# bash's unset cannot scrub this process's own exec-time environment block, so
# /proc/<supervisor pid>/environ keeps it. Why that is acceptable, and the
# conditions under which it stops being so, are in
# docs/architecture/control-plane.md, "Secrets, audit and credential lifetimes".
# CONTROL_PLANE_DASHBOARD_PASSWORD takes the same early path in main() (step 12), but with
# no character-set rule: the server accepts any printable value of 16 bytes or
# more, so it is only measured and written to its own mode 600 file.
# ------------------------------------------------------------------------------
# take_token ENV VAR EXPECTED: move $ENV into the variable named VAR and unset
# it (same idiom as prepare_encryption). Leading and trailing whitespace is
# dropped; anything else outside the character set, interior whitespace
# included, is refused rather than silently repaired, with EXPECTED naming
# what the variable should hold. Pure builtins, so the value is handed to no
# child process here.
take_token() {
  local _env="$1" _tok="${!1:-}"
  unset "${_env}"
  _tok="${_tok#"${_tok%%[![:space:]]*}"}"
  _tok="${_tok%"${_tok##*[![:space:]]}"}"
  # The value itself is never logged, not even when it is refused.
  [ -z "${_tok}" ] || [[ "${_tok}" =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "${_env} contains characters outside [A-Za-z0-9._-]; expected $3"
  printf -v "$2" '%s' "${_tok}"
}
# take_railway_token VAR / take_digitalocean_token VAR: the two tokens the
# plane takes, each through take_token.
take_railway_token()      { take_token RAILWAY_TOKEN      "$1" "a Railway workspace or account token"; }
take_digitalocean_token() { take_token DIGITALOCEAN_TOKEN "$1" "a DigitalOcean personal access token"; }

# write_token_credentials ENV SECRET TOKEN PC_APIVERSION CPC_APIVERSION: the
# Secret SECRET (key `credentials`, JSON {"token":"<TOKEN>"}) in the Crossplane
# namespace, then ProviderConfig/default of PC_APIVERSION and
# ClusterProviderConfig/default of CPC_APIVERSION pointing at it. Both Upjet
# providers read their credentials in this shape. An empty TOKEN warns, naming
# ENV, and writes nothing, so a ProviderConfig from an earlier boot stays.
write_token_credentials() {
  local env="$1" secret="$2" token="$3" pc_api="$4" cpc_api="$5"
  if [ -z "${token}" ]; then
    log "WARNING: ${env} is unset -- skipping Secret/ProviderConfig."
    log "         The provider will start but every reconcile will fail until"
    log "         a ProviderConfig with valid credentials exists (one written"
    log "         by an earlier boot stays in place)."
    return 0
  fi
  log "writing ${secret} Secret, ProviderConfig/default and ClusterProviderConfig/default"
  # printf is a builtin and kubectl reads the JSON from stdin, so the token is
  # on no command line and in no file. Server-side apply, because client-side
  # apply would store the data a second time in the last-applied-configuration
  # annotation. kubectl's own diagnostics can echo the object it failed on, so
  # they are captured and the token and its base64 form masked before logging.
  local ns="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" err b64
  if ! err="$( { printf '{"token":"%s"}' "${token}" \
        | kc -n "${ns}" create secret generic "${secret}" \
            --from-file=credentials=/dev/stdin --dry-run=client -o yaml \
        | kc apply --server-side --force-conflicts -f - >/dev/null; } 2>&1 )"; then
    b64="$(printf '{"token":"%s"}' "${token}" | base64 | tr -d '\n')"
    err="${err//"${token}"/<redacted>}"; err="${err//"${b64}"/<redacted>}"
    log "kubectl: ${err}"
    fail "could not write the ${secret} Secret"
  fi
  # A Secret written by a boot before B4 still carries the client-side
  # annotation with the data in it; drop it. A no-op once it is gone.
  kc -n "${ns}" annotate secret "${secret}" kubectl.kubernetes.io/last-applied-configuration- >/dev/null \
    || fail "could not remove the last-applied-configuration annotation from ${secret}"
  kc apply -f - >/dev/null <<EOF || fail "could not write ProviderConfig/default (${pc_api})"
apiVersion: ${pc_api}
kind: ProviderConfig
metadata:
  name: default
spec:
  credentials:
    source: Secret
    secretRef:
      namespace: ${CONTROL_PLANE_CROSSPLANE_NAMESPACE}
      name: ${secret}
      key: credentials
EOF
  # The namespaced managed resources (<provider>.m.crossplane.io, what a
  # Composition composes) default their providerConfigRef to
  # kind: ClusterProviderConfig, name: default, a different object from the
  # legacy ProviderConfig above. Same credentials, both kept, so legacy
  # cluster-scoped objects keep working.
  kc apply -f - >/dev/null <<EOF || fail "could not write ClusterProviderConfig/default (${cpc_api})"
apiVersion: ${cpc_api}
kind: ClusterProviderConfig
metadata:
  name: default
spec:
  credentials:
    source: Secret
    secretRef:
      namespace: ${CONTROL_PLANE_CROSSPLANE_NAMESPACE}
      name: ${secret}
      key: credentials
EOF
}

write_railway_credentials() {
  write_token_credentials RAILWAY_TOKEN railway-creds "$1" \
    railway.crossplane.io/v1beta1 railway.m.crossplane.io/v1beta1
}

# Both DigitalOcean config CRDs (provider-upjet-digitalocean v1.0.2) serve a
# single version, v1beta1.
write_digitalocean_credentials() {
  write_token_credentials DIGITALOCEAN_TOKEN digitalocean-creds "$1" \
    digitalocean.crossplane.io/v1beta1 digitalocean.m.crossplane.io/v1beta1
}

start_provider() {
  require_binary provider "provider-upjet-railway (this repository's own provider, cmd/provider)"
  mkdir -p "${CONTROL_PLANE_HOME}/tf" "${CONTROL_PLANE_HOME}/cache/tf-plugins"
  start_bg provider-upjet-railway env \
    KUBECONFIG="${KUBECONFIG_INTERNAL}" \
    POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    TMPDIR="${CONTROL_PLANE_HOME}/tf" \
    TF_CLI_CONFIG_FILE="${TF_CLI_CONFIG_FILE:-/terraform/.terraformrc}" \
    TF_PLUGIN_CACHE_DIR="${CONTROL_PLANE_HOME}/cache/tf-plugins" \
    TERRAFORM_VERSION="${TERRAFORM_VERSION}" \
    TERRAFORM_PROVIDER_SOURCE="${TERRAFORM_PROVIDER_SOURCE}" \
    TERRAFORM_PROVIDER_VERSION="${TERRAFORM_PROVIDER_VERSION}" \
    "${CONTROL_PLANE_BIN_DIR}/provider" \
      --metrics-bind-address ":${CONTROL_PLANE_PROVIDER_METRICS_PORT}" \
      --no-leader-election \
      --certs-dir="" \
      ${CONTROL_PLANE_DEBUG:+--debug} \
      ${CONTROL_PLANE_PROVIDER_ARGS}

  # The provider exposes no health probe endpoint, so readiness has to come off
  # the metrics server (wait_controllers): it only starts serving once
  # mgr.Start() has brought the caches up, and the per-controller worker
  # gauges it then registers are what "the controllers are actually running"
  # looks like from outside. Log-scraping is not an option: without --debug
  # the provider installs a no-op controller-runtime logger and prints nothing
  # at all. (Note the flags: kingpin rejects `--leader-election=false` with
  # "unexpected false" -- the negative form is `--no-leader-election`. And
  # --certs-dir defaults to /tls/server, so it must be blanked explicitly or
  # the provider tries to serve webhooks from a directory that does not exist.)
  wait_controllers provider-upjet-railway "${CONTROL_PLANE_PROVIDER_METRICS_PORT}" railway
}

# ------------------------------------------------------------------------------
# Steps 8-10: the Phase 3 providers
#
# Three more supervised processes, each built into the image under CONTROL_PLANE_BIN_DIR
# (the Dockerfile stages; the harness builds the same tags). All three are
# controller-runtime managers, so readiness is read the way start_provider
# reads it: the metrics server only answers once mgr.Start() has the caches
# up, and a controller's `controller_runtime_active_workers` gauge appears
# once that controller runs (behind the CRD gate, which the CRDs applied in
# step 4 open at once). provider-kubernetes and provider-helm also serve
# /healthz and /readyz, probed first.
#
# None of the three sets ctrl.SetLogger without --debug, so their logs are
# nearly empty by default; CONTROL_PLANE_DEBUG=1 turns them on, like the Railway provider.
# ------------------------------------------------------------------------------
# require_binary NAME WHAT: NAME must be an executable under CONTROL_PLANE_BIN_DIR.
require_binary() {
  [ -x "${CONTROL_PLANE_BIN_DIR}/$1" ] || fail "${CONTROL_PLANE_BIN_DIR}/$1 is not an executable; build $2 into the image (Dockerfile) or point CONTROL_PLANE_BIN_DIR at a directory that has it"
}

# wait_controllers NAME PORT PATTERN: the metrics endpoint on loopback PORT,
# then at least one active_workers gauge whose controller name matches
# PATTERN; logs how many were found.
wait_controllers() {
  local name="$1" port="$2" pattern="$3" n
  wait_ready "${name} metrics endpoint" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${port}/metrics"
  wait_ready "${name} controllers running" 120 bash -c \
    "curl -fsS 'http://127.0.0.1:${port}/metrics' \
       | grep -q '^controller_runtime_active_workers.*${pattern}'"
  n="$(curl -fsS "http://127.0.0.1:${port}/metrics" \
       | grep -c "^controller_runtime_active_workers.*${pattern}" || true)"
  log "${name} controllers registered: ${n}"
}

# Step 8: provider-upjet-digitalocean (crossplane-contrib, v1.0.2). The same
# Upjet Terraform CLI mode as the Railway provider: terraform 1.5.7 from the
# same mirror (TF_CLI_CONFIG_FILE), the digitalocean/digitalocean provider
# 2.79.0 built into it, its own plugin cache and TMPDIR. Flags as in its
# cmd/provider/main.go: --terraform-version, --terraform-provider-source and
# --terraform-provider-version are required and read from the TERRAFORM_*
# variables; --leader-election defaults to false there, so unlike the Railway
# provider no --no-leader-election is needed; --certs-dir defaults to
# /tls/server and is blanked so StartWebhooks is false and no webhook server
# is constructed; --metrics-bind-address defaults to :8080 (all interfaces,
# and Crossplane's port) and is moved to loopback.
start_provider_digitalocean() {
  require_binary provider-upjet-digitalocean "provider-upjet-digitalocean (its Terraform provider, digitalocean/digitalocean ${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}, goes into the mirror)"
  mkdir -p "${CONTROL_PLANE_HOME}/tf-digitalocean" "${CONTROL_PLANE_HOME}/cache/tf-plugins-digitalocean"
  start_bg provider-upjet-digitalocean env \
    KUBECONFIG="${KUBECONFIG_INTERNAL}" \
    POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    TMPDIR="${CONTROL_PLANE_HOME}/tf-digitalocean" \
    TF_CLI_CONFIG_FILE="${TF_CLI_CONFIG_FILE:-/terraform/.terraformrc}" \
    TF_PLUGIN_CACHE_DIR="${CONTROL_PLANE_HOME}/cache/tf-plugins-digitalocean" \
    TERRAFORM_VERSION="${TERRAFORM_VERSION}" \
    TERRAFORM_PROVIDER_SOURCE="${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE}" \
    TERRAFORM_PROVIDER_VERSION="${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" \
    "${CONTROL_PLANE_BIN_DIR}/provider-upjet-digitalocean" \
      --metrics-bind-address "127.0.0.1:${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT}" \
      --certs-dir="" \
      ${CONTROL_PLANE_DEBUG:+--debug} \
      ${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_ARGS}
  wait_controllers provider-upjet-digitalocean "${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT}" digitalocean
}

# Step 9: provider-kubernetes (v1.4.1). Flags as in its cmd/provider/main.go:
# --health-probe-bind-addr (sic) beside --metrics-bind-address, both moved to
# loopback; --certs-dir="" is documented there as the way to disable the
# conversion webhook out of cluster (the webhook server is then never added
# to the manager); --no-enable-watches is kingpin's negation of
# --enable-watches, on by default since v1.4.0 and a per-Object informer in
# the target cluster that this plane does not need and cannot afford in
# memory.
# --sanitize-secrets redacts Secret data from an Object's status.atProvider.manifest
# (an Object that composes a Secret, as the Workload hermes preset does, would
# otherwise mirror the Secret's data into its status and into anything that
# reads Object status). The flag covers the Object's status only: the copied
# values are in the Object's spec (spec.forProvider.manifest.data, base64) and
# so in the plane's etcd, encrypted at rest with every other resource type.
# At startup the provider lists its ProviderConfigs to size the client cache
# and exits if that takes over 300 s, so it starts after apply_crds (a group
# whose CRD is missing counts as zero, not as an error).
start_provider_kubernetes() {
  require_binary provider-kubernetes "provider-kubernetes"
  start_bg provider-kubernetes env \
    KUBECONFIG="${KUBECONFIG_INTERNAL}" \
    POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    "${CONTROL_PLANE_BIN_DIR}/provider-kubernetes" \
      --metrics-bind-address "127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT}" \
      --health-probe-bind-addr "127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}" \
      --certs-dir="" \
      --no-enable-watches \
      --sanitize-secrets \
      ${CONTROL_PLANE_DEBUG:+--debug} \
      ${CONTROL_PLANE_PROVIDER_KUBERNETES_ARGS}
  wait_ready "provider-kubernetes /healthz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}/healthz"
  wait_ready "provider-kubernetes /readyz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}/readyz"
  wait_controllers provider-kubernetes "${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT}" object
}

# Step 10: provider-helm (v1.5.0). Flags as in its cmd/provider/main.go: the
# same --metrics-bind-address and --health-probe-bind-addr, moved to loopback.
# Two things it has that the others do not:
#   * No --certs-dir flag. The webhook serving directory comes from
#     TLS_SERVER_CERTS_DIR (or WEBHOOK_TLS_CERT_DIR, default /tls/server), and
#     main.go registers the Release conversion webhook and a "webhook" readyz
#     check unconditionally, so the manager starts the webhook server and
#     fails without tls.crt/tls.key in that directory. It therefore gets a
#     serving certificate every boot, from the cluster CA with EKU serverAuth
#     only (kube-apiserver demands clientAuth of a client certificate, so this
#     one authenticates nothing), under the ephemeral run dir. Nothing dials
#     it: the conversion stanza is stripped from the CRDs (apply_crd_dir), and
#     no Service points at it. The server binds --webhook-port on all
#     interfaces (controller-runtime's host option is not exposed), which is
#     why CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT is in the port-overlap check and in
#     the UP banner.
#   * A literal /tmp/content-cache (and /tmp/ca-bundles) it creates at startup
#     (pkg/clients/helm, EnsureContentCache): TMPDIR does not move it, so /tmp
#     must be writable, checked here with the fix named. HOME is CONTROL_PLANE_HOME so
#     helm's own cache and config dirs land under the state we own.
start_provider_helm() {
  require_binary provider-helm "provider-helm"
  [ -w /tmp ] || fail "/tmp is not writable by uid $(id -u); provider-helm creates /tmp/content-cache at startup (a literal path, TMPDIR does not move it). Mount a writable tmpfs or fix the permissions of /tmp"
  local dir="${CONTROL_PLANE_RUN_DIR}/tls/provider-helm"
  mkdir -p "${dir}"
  chmod 700 "${dir}"
  log "issuing webhook serving certificate for provider-helm (${CONTROL_PLANE_INTERNAL_CERT_DAYS} days, cluster CA, serverAuth only)"
  sign_cert "${dir}/tls" ca "/CN=provider-helm" serverAuth \
    "DNS:localhost,DNS:provider-helm,IP:127.0.0.1,IP:::1" "${CONTROL_PLANE_INTERNAL_CERT_DAYS}"
  chmod 600 "${dir}"/*
  start_bg provider-helm env \
    KUBECONFIG="${KUBECONFIG_INTERNAL}" \
    POD_NAMESPACE="${CONTROL_PLANE_CROSSPLANE_NAMESPACE}" \
    HOME="${CONTROL_PLANE_HOME}" \
    TLS_SERVER_CERTS_DIR="${dir}" \
    "${CONTROL_PLANE_BIN_DIR}/provider-helm" \
      --metrics-bind-address "127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT}" \
      --health-probe-bind-addr "127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT}" \
      --webhook-port "${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT}" \
      ${CONTROL_PLANE_DEBUG:+--debug} \
      ${CONTROL_PLANE_PROVIDER_HELM_ARGS}
  wait_ready "provider-helm /healthz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT}/healthz"
  # /readyz includes the webhook server's StartedChecker, so this also proves
  # the certificate above was accepted.
  wait_ready "provider-helm /readyz" "${CONTROL_PLANE_READY_TIMEOUT}" \
    curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT}/readyz"
  wait_controllers provider-helm "${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT}" release
}

# ------------------------------------------------------------------------------
# Boot
# ------------------------------------------------------------------------------
main() {
  # Settings were CP_<NAME> until 2026-12-09 and are no longer read under that
  # spelling. The CP_ prefix stays reserved and this guard stays: any CP_<NAME>
  # still set is named, never its value, so a forgotten one is not silent, and
  # unset here, before the root phase's helpers and the su-exec re-exec
  # inherit it: a leftover CP_ENCRYPTION_KEY is still a secret. The re-exec
  # then starts clean, so the line is logged once.
  local _old _n
  _old="$(compgen -e | grep -E '^CP_[A-Z0-9_]+$' | tr '\n' ' ' || true)"
  if [ -n "${_old}" ]; then
    for _n in ${_old}; do unset "${_n}"; done
    log "WARNING: old setting names are no longer read and were removed from the environment; rename each CP_ to CONTROL_PLANE_ (same value): ${_old% }"
  fi
  drop_privileges_if_root "$@"
  # Both provider tokens leave the environment before anything is started
  # (B4). They reached this process by inheritance across the su-exec re-exec
  # above, which passes the whole environment through and adds only HOME and
  # CONTROL_PLANE_PRIVS_DROPPED.
  local railway_token digitalocean_token
  take_railway_token railway_token
  take_digitalocean_token digitalocean_token
  # The admin dashboard's public listener password (a Railway service variable)
  # leaves the environment here, for the same reason: start_bg children inherit
  # the supervisor's environment and the dashboard starts after every
  # component. start_dashboard reads it from this (dynamic-scoped) local and
  # writes it into a mode 600 file just before the server starts. As with
  # take_token, bash's unset cannot scrub this process's own exec-time
  # environment block, so /proc/<supervisor pid>/environ keeps it; no child
  # started from here on has it.
  local DASHBOARD_PASSWORD="${CONTROL_PLANE_DASHBOARD_PASSWORD:-}"
  unset CONTROL_PLANE_DASHBOARD_PASSWORD
  # The wrap keys of the plane's own keys leave the environment here as well
  # (take_pki_keys, which also refuses a wrap key equal to
  # CONTROL_PLANE_ENCRYPTION_KEY while that one is still set). These two
  # locals are what prepare_pki_store and seal_pki_store read.
  local PKI_WRAP_KEY="" PKI_WRAP_KEY_PREVIOUS=""
  take_pki_keys
  mkdir -p "${CONTROL_PLANE_HOME}" "${CONTROL_PLANE_LOG_DIR}" "${CONTROL_PLANE_RUN_DIR}" "${CONTROL_PLANE_HOME}/cache"
  # Separate handlers so a platform stop exits 143/130; the EXIT trap then runs
  # shutdown with that status instead of whatever command happened to be running.
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap shutdown EXIT
  trap 'MAINTENANCE_NOW=1' USR1

  apply_railway_defaults
  prepare_state_dir
  check_capacity
  detect_memory_limit
  # The plane's keys: unpacked from pki.sealed before bootstrap_pki reads or
  # writes one, and wrapped again right after it, before any component starts
  # (step 0a). Without CONTROL_PLANE_PKI_KEY and without a pki.sealed the
  # first logs one line and the second does nothing.
  prepare_pki_store
  bootstrap_pki
  seal_pki_store
  # The wrap keys have done their work: unwrapping, rotating and wrapping all
  # end with seal_pki_store, and nothing after it reads them (the subkeys were
  # locals of the pki_* functions and went with them). Emptied here so the
  # rest of the supervisor's life does not carry them in a shell variable.
  # As with the tokens above, /proc/<supervisor pid>/environ keeps what the
  # process was started with.
  PKI_WRAP_KEY=""
  PKI_WRAP_KEY_PREVIOUS=""

  local external="${CONTROL_PLANE_EXTERNAL_URL}"
  if [ -z "${external}" ]; then
    local first_san="${CONTROL_PLANE_APISERVER_CERT_SANS%%,*}"
    first_san="$(echo "${first_san}" | tr -d '[:space:]')"
    if [ -n "${first_san}" ]; then
      external="https://${first_san}:${CONTROL_PLANE_APISERVER_PORT}"
    else
      external="https://${CONTROL_PLANE_APISERVER_ADVERTISE_ADDRESS}:${CONTROL_PLANE_APISERVER_PORT}"
    fi
  fi

  write_kubeconfig "${KUBECONFIG_INTERNAL}" "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}" admin-internal
  write_kubeconfig "${KUBECONFIG_EXTERNAL}" "${external}" admin
  write_kubeconfig "${KUBECONFIG_APPLIER}" "${external}" applier
  if [ "${CONTROL_PLANE_ADMIN_TOKEN_ENABLED}" = "true" ]; then
    write_kubeconfig_token "${KUBECONFIG_EXTERNAL_TOKEN}" "${external}"
  else
    rm -f "${KUBECONFIG_EXTERNAL_TOKEN}"
  fi
  prepare_encryption

  start_etcd
  start_apiserver
  # Before any controller: see the step 2a comment. Never fatal; the `||`
  # also turns errexit off inside it.
  one_door_apply || log "WARNING: one door: the step failed unexpectedly; see the log above"
  start_controller_manager
  apply_crds
  start_crossplane
  # Functions after Crossplane core: see the step 6 comment (Crossplane must
  # own port 8080 before the functions' SDK tries to squat it). The reverse
  # shutdown order then stops the functions before Crossplane, which only
  # costs Crossplane a few failed dials while it is itself being stopped.
  start_functions
  register_functions
  write_railway_credentials "${railway_token}"
  start_provider
  write_digitalocean_credentials "${digitalocean_token}"
  start_provider_digitalocean
  start_provider_kubernetes
  start_provider_helm
  # The last of the components, and non-fatal: see the step 11 comment. Only
  # the optional step 12 (admin dashboard) follows.
  apply_compositions
  # An extra, never a reason to stop: see the step 12 comment. The `||` also
  # turns errexit off inside the function.
  start_dashboard || log "WARNING: the admin dashboard could not be started; the control plane runs without it"

  log "=============================================================="
  log "control plane UP"
  log "  api server (external): ${external}"
  log "  kubeconfig (external): ${KUBECONFIG_EXTERNAL}      (client cert)"
  log "  kubeconfig (applier):  ${KUBECONFIG_APPLIER}       (client cert; the one identity that may change KubernetesClusters and Workloads)"
  if [ "${CONTROL_PLANE_ADMIN_TOKEN_ENABLED}" = "true" ]; then
    log "  kubeconfig (external): ${KUBECONFIG_EXTERNAL_TOKEN} (bearer token)"
  else
    log "  bearer token:          disabled (CONTROL_PLANE_ADMIN_TOKEN_ENABLED=false)"
  fi
  log "  client cert validity:  ${CONTROL_PLANE_CLIENT_CERT_DAYS} days (renewed on restart past the midpoint)"
  if [ "${#FUNCTION_NAMES[@]}" -gt 0 ]; then
    local fl="" fidx
    for fidx in "${!FUNCTION_NAMES[@]}"; do fl="${fl}${fl:+, }${FUNCTION_NAMES[$fidx]}@127.0.0.1:$(function_port "${fidx}")"; done
    log "  functions:             ${fl}"
  else
    log "  functions:             none (CONTROL_PLANE_FUNCTIONS empty)"
  fi
  log "  providers:             provider-upjet-railway metrics :${CONTROL_PLANE_PROVIDER_METRICS_PORT}; provider-upjet-digitalocean metrics 127.0.0.1:${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT}; provider-kubernetes metrics 127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT} health 127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}; provider-helm metrics 127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT} health 127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT} webhook :${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT} (unused)"
  log "  compositions:          ${COMPOSITIONS_STATUS}"
  log "  dashboard:             ${DASHBOARD_STATUS}"
  # Literal "one door: <status>" (no column padding) so it is greppable as
  # "one door: enforced", "one door: NOT ENFORCED" or "one door: off".
  log "  one door: ${ONE_DOOR_STATUS}"
  # The token is a cluster-admin credential and this log stream is usually the
  # platform's deploy log, so print it only when explicitly asked. It is always
  # in the token kubeconfig above and in ${CONTROL_PLANE_PKI_DIR}/tokens.csv.
  if [ "${CONTROL_PLANE_ADMIN_TOKEN_ENABLED}" = "true" ]; then
    if [ "${CONTROL_PLANE_LOG_ADMIN_TOKEN:-false}" = "true" ]; then
      log "  bearer token:          ${CONTROL_PLANE_ADMIN_TOKEN}"
    else
      log "  bearer token:          <hidden; set CONTROL_PLANE_LOG_ADMIN_TOKEN=true to print>"
    fi
  fi
  log "  logs:                  ${CONTROL_PLANE_LOG_DIR}"
  log "=============================================================="

  # Supervise: if any component dies, take the whole container down so the
  # platform restarts it. Partial control planes are worse than dead ones.
  # The exception is the admin dashboard (step 12): its two processes are not
  # part of the control plane, so one that exited is restarted in place
  # (dashboard_revive) and nothing is torn down. An emptied dashboard slot
  # fails kill -0 like a dead pid, which is what brings the tick back here.
  # Quantised to the 5 s tick, rounded up; 0 disables the periodic run.
  local i dk tick=0 maint_ticks=$(( (CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL + 4) / 5 ))
  while true; do
    for i in "${!PIDS[@]}"; do
      if ! kill -0 "${PIDS[$i]}" 2>/dev/null; then
        if dk="$(dashboard_kind "$i")"; then
          dashboard_revive "$i" "${dk}" || true
          continue
        fi
        log "component ${NAMES[$i]} (pid ${PIDS[$i]}) exited -- tearing down"
        tail -n 40 "${CONTROL_PLANE_LOG_DIR}/${NAMES[$i]}.log" >&2 2>/dev/null || true
        exit 1
      fi
    done
    # Hourly: the in-container identities and the serving cert must stay valid
    # for at least 7 more days; if not, exit so the platform restarts us and the
    # boot path reissues them. A silently expiring plane is worse than a restart.
    tick=$((tick+1))
    if [ "${MAINTENANCE_NOW}" -eq 1 ]; then
      MAINTENANCE_NOW=0
      if [ $(( $(date +%s) - MAINTENANCE_LAST )) -lt 60 ]; then
        log "etcd maintenance (signal): ignored, the last pass started under 60 s ago"
      else
        run_maintenance signal
      fi
    elif [ $((tick % 12)) -eq 0 ] && [ -n "$(etcd_alarms)" ] \
         && [ $(( $(date +%s) - ALARM_PASS_LAST )) -ge 600 ]; then
      # Every 60 s: an alarm gets a recovery pass, at most every 10 minutes.
      ALARM_PASS_LAST=$(date +%s)
      run_maintenance alarm
    elif [ "${maint_ticks}" -gt 0 ] && [ $((tick % maint_ticks)) -eq 0 ]; then
      run_maintenance periodic
    fi
    if [ $((tick % 720)) -eq 0 ]; then
      local c
      for c in admin-internal controller-manager apiserver \
               etcd-server etcd-client-apiserver etcd-client-supervisor; do
        cert_fresh "${CONTROL_PLANE_PKI_DIR}/${c}.crt" $(( 7 * 86400 )) \
          || { log "certificate ${c} expires within 7 days -- restarting to reissue"; exit 1; }
      done
      # The functions' serving certificates are reissued at boot like the rest.
      for c in ${FUNCTION_NAMES[@]+"${FUNCTION_NAMES[@]}"}; do
        cert_fresh "${CONTROL_PLANE_RUN_DIR}/tls/functions/${c}/tls.crt" $(( 7 * 86400 )) \
          || { log "serving certificate of ${c} expires within 7 days -- restarting to reissue"; exit 1; }
      done
    fi
    sleep 5
  done
}

# Only when executed: a sourced copy defines and returns (see the top).
[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
