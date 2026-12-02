#!/usr/bin/env bash
# ==============================================================================
# Run the control plane as bare processes, with no container runtime.
#
# This is the Docker-less proof of cluster/images/control-plane: it fetches or
# builds exactly the pinned binaries the image ships, then hands them to the
# *same* supervisor (cluster/images/control-plane/control-plane.sh), so the
# flags proven here are the flags that ship.
#
# Nothing here needs privileges: there is no kubelet and no scheduler, so
# nothing ever tries to run a Pod. That is the whole reason a nodeless control
# plane works where kind or Docker cannot.
#
#   hack/native-cluster.sh build   # fetch/build every pinned binary
#   hack/native-cluster.sh up      # build if needed, then boot (foreground)
#   hack/native-cluster.sh verify  # one-shot assertions against a running plane
#   hack/native-cluster.sh down    # stop everything still holding .work/native
#   hack/native-cluster.sh clean   # down, then remove state (keeps binaries)
#
# Root path (what the image does on Railway): chown .work/native/state to root
# to imitate a platform mount, then
#   sudo -E env PATH="$PATH" hack/native-cluster.sh up
# The supervisor chowns the state root back to the checkout owner (CP_RUN_UID
# defaults to that uid here) and re-execs itself unprivileged; `verify` then
# asserts that no component runs as uid 0.
#
# RAILWAY_TOKEN: pass it to `up` as the image would receive it; a fake value
# (RAILWAY_TOKEN=fake_token-for-b4-test) exercises the handling, the provider
# just fails its reconciles. Pass the same value to `verify` to turn on the
# checks that need it (Secret contents, no trace in ps or logs).
#
# Memory: this host has no cgroup limit, so the harness passes a 4 GiB
# CP_MEMORY_LIMIT_BYTES by default to exercise the GOMEMLIMIT path; set it
# empty (CP_MEMORY_LIMIT_BYTES=) to test cgroup detection itself.
#
# Railway: set RAILWAY_SERVICE_ID=x RAILWAY_TCP_PROXY_DOMAIN=<host>
# RAILWAY_TCP_PROXY_PORT=<port>, all three, for `up` and again for `verify`, to
# exercise the platform defaults (proxy hostname in the serving cert, kubeconfig
# URL). verify then skips the two kubeconfig round trips, since the host does
# not resolve here.
#
# Composition functions (Phase 3): function-go-templating and function-auto-ready
# are built from source into $BIN like crossplane core (tag and commit pinned in
# the Makefile; build refuses a clone whose HEAD is not the pinned commit) and
# supervised as two more processes, listening with mTLS on 127.0.0.1:19450 and
# 127.0.0.1:19451 (CP_FUNCTION_PORT_BASE, one port per name in CP_FUNCTIONS
# order). `verify` checks the processes, their certificate chains, the
# FunctionRevision registrations, and runs a hermetic round trip through
# hack/fixtures/functions-spike (XRD + Composition + XR rendering one core
# ConfigMap, Ready through function-auto-ready, nothing leaves the API server).
# VERIFY_LIVE_RAILWAY=1 adds the second Composition, which renders a Railway
# Project: it creates and deletes a real project with the RAILWAY_TOKEN `up` was
# given (observed to reach Ready even with the fake token), so it is opt-in and
# otherwise one SKIP line. Within it, the Ready step prints SKIP only when the
# provider reports an authorization error on the Project.
#
# Providers (Phase 3 item 2): provider-upjet-digitalocean, provider-kubernetes
# and provider-helm are built from source into $BIN the same way (tag and
# commit pinned in the Makefile, `go build ./cmd/provider` at the tag root) and
# supervised as three more processes on loopback ports 18091-18095
# (CP_PROVIDER_DIGITALOCEAN_METRICS_PORT, CP_PROVIDER_KUBERNETES_METRICS_PORT,
# CP_PROVIDER_KUBERNETES_HEALTH_PORT, CP_PROVIDER_HELM_METRICS_PORT,
# CP_PROVIDER_HELM_HEALTH_PORT; the image defaults are 8091-8095); their CRDs
# are staged beside this repo's own (CP_CRD_DIRS). The DigitalOcean provider
# drives terraform-provider-digitalocean, built from its tag (no patch) into the
# same filesystem mirror as the Railway one, under digitalocean/digitalocean.
# The plane's own XRDs and Compositions come from cluster/compositions
# (CP_COMPOSITIONS_DIR).
#
# DIGITALOCEAN_TOKEN: handled exactly like RAILWAY_TOKEN. Pass it to `up` as the
# image would receive it; the fake value DIGITALOCEAN_TOKEN=fake_do_token-for-item2-test
# exercises the handling (the provider's Terraform runs and the DigitalOcean API
# refuses it). Pass the same value to `verify` to turn on the checks that need
# it: the digitalocean-creds Secret holds exactly {"token":"<value>"}, the
# ProviderConfig and ClusterProviderConfig point at it, the value is on no
# command line and in no log, and the supervisor's documented residual is
# pinned. Without it verify prints one SKIP line for that group; the check that
# no process under the supervisor carries the variable runs regardless. Use
# hack/native-cluster-from-files.sh to hand all three secrets over from files.
#
# provider-helm v1.5.0 has no flag to turn its conversion webhook off, so the
# supervisor gives it a serving certificate and controller-runtime binds the
# webhook on all interfaces at CP_PROVIDER_HELM_WEBHOOK_PORT (19444 here, 9444
# in the image); nothing routes to it, and the provider CRDs go in with their
# conversion stanza stripped. `verify` asserts that this port is the only
# non-loopback listener of the whole plane's new processes.
#
# KubernetesCluster round trip: `verify` applies hack/fixtures/kubernetescluster
# (one XR `probe`, spec.provider digitalocean) against the plane's own XRD and
# Composition from cluster/compositions and checks that the pipeline rendered
# the provider-upjet-digitalocean Cluster with writeConnectionSecretToRef set
# to spec.connectionSecretName, rendered one ProviderConfig each for
# kubernetes.m and helm.m (named after the XR, credentials from that Secret's
# attribute.kube_config.0.raw_config key) and published the names in the XR's
# status.kubeconfigSecretName and status.providerConfig (the provider writes
# the kubeconfig Secret itself; nothing is composed for it), then that the
# Cluster reaches Synced=False with the API's refusal of the fake token (a
# Terraform init or mirror failure is a FAIL). It never expects Ready and never
# creates a cluster; with a real token in `up` it would, so the probe is not
# meant for a plane that holds one.
#
# Workload (Phase 3 item 3): `verify` applies hack/fixtures/workload against
# the plane's own Workload XRD and its Composition workload-presets from
# cluster/compositions. The proof is hermetic: a namespaced ProviderConfig
# `local` in each of kubernetes.m and helm.m points provider-kubernetes and
# provider-helm at the plane itself, so a Workload with clusterRef.name local
# has its Objects applied onto the plane and the chain XRD -> Composition ->
# functions -> providers is proven with no cloud. `local` takes its credential
# from a Secret verify builds from the plane's internal kubeconfig file (by
# path, never on a command line): InjectedIdentity is rest.InClusterConfig()
# in provider-kubernetes v1.4.1, which provider-helm shares, and a supervised
# process has no service-account files. The manifests preset must land its
# ConfigMap in the target namespace and reach Ready; the XRD's CEL rules must
# refuse a cluster-scoped item and a block of the wrong preset (server-side
# dry run) and the template must refuse a hostPath volume; the hermes preset
# must apply Deployment, Service, PVC, Ingress and the copied env Secret (keys
# compared, values never printed) into a namespace labelled for Pod Security
# Admission baseline, with no ServiceAccount token and no privilege escalation,
# publish its plain-HTTP endpoint (host set, no TLS Secret) and stay
# Ready=False on the Deployment, since nothing schedules Pods here; the helm
# preset must render its Release,
# which is installed only with VERIFY_LIVE_HELM=1 (provider-helm pulls the
# chart from the internet); and deleting the XRs must remove Objects, Releases
# and target namespaces by themselves. Harness only: `local` hands the plane's
# admin identity to anyone who can create a Workload in workload-probe.
#
# Workload publish (Phase 3 item 4): `verify` also applies
# hack/fixtures/workload/workload-publish.yaml, a hermes Workload with
# spec.publish.railway holding fake service and environment IDs. The
# Composition renders, in the XR namespace, a core Secret <xr>-endpoint
# (stringData.value = the endpoint) and a namespaced Railway Variable
# <xr>-endpoint-var that reads it through valueSecretRef, once the
# status.endpoint observed on the previous pass is a non-empty https URL. The
# Composition seeds that status from the spec itself, so the endpoint-empty
# state lasts one reconcile and the probe checks the rendered result rather
# than sampling it: the preset's six Objects, status.publishedVariable, the
# Secret's value and the Variable's forProvider fields, after patching
# https://hermes.probe.invalid into the status subresource (what a real cluster
# would report for host+tlsSecretName; nothing here reads the TLS Secret). The
# XRD's CEL rules must refuse publish
# without hermes, host and tlsSecretName and publish with the manifests preset
# (server-side dry run). The Variable then reconciles against the real Railway
# API: with the fake token `up` was given the API refuses it before any write,
# so the probe expects Synced=False with an authorization message and creates
# nothing. It leaves the plane (as the KubernetesCluster probe does against
# DigitalOcean), so it needs the documented fake RAILWAY_TOKEN; with a real
# token the fake IDs would fail differently, and the probe is not meant for a
# plane that holds one. Teardown
# deletes the XR; the Secret goes with it and the Variable's finalizer is
# stripped after 60 s because its provider cannot reach the API.
#
# State lives in .work/native (gitignored). Set NATIVE_WORK to relocate.
# ==============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

NATIVE_WORK="${NATIVE_WORK:-${REPO}/.work/native}"
BIN="${NATIVE_WORK}/bin"
SRC="${NATIVE_WORK}/src"
HOME_DIR="${NATIVE_WORK}/home"

# Pins. Keep in sync with cluster/images/control-plane/Dockerfile.
KUBERNETES_VERSION="${KUBERNETES_VERSION:-v1.35.8}"
ETCD_VERSION="${ETCD_VERSION:-v3.6.14}"
CROSSPLANE_VERSION="${CROSSPLANE_VERSION:-$(awk -F'= ' '/^CROSSPLANE_VERSION/{print $2}' Makefile)}"
FUNCTION_GO_TEMPLATING_VERSION="${FUNCTION_GO_TEMPLATING_VERSION:-$(awk -F'= ' '/^FUNCTION_GO_TEMPLATING_VERSION/{print $2}' Makefile)}"
FUNCTION_AUTO_READY_VERSION="${FUNCTION_AUTO_READY_VERSION:-$(awk -F'= ' '/^FUNCTION_AUTO_READY_VERSION/{print $2}' Makefile)}"
# The commit each function tag resolved to when it was pinned; a tag is mutable,
# the commit is not, so build() checks the clone's HEAD against these.
FUNCTION_GO_TEMPLATING_COMMIT="${FUNCTION_GO_TEMPLATING_COMMIT:-$(awk -F'= ' '/^FUNCTION_GO_TEMPLATING_COMMIT/{print $2}' Makefile)}"
FUNCTION_AUTO_READY_COMMIT="${FUNCTION_AUTO_READY_COMMIT:-$(awk -F'= ' '/^FUNCTION_AUTO_READY_COMMIT/{print $2}' Makefile)}"
# The other providers and the DigitalOcean Terraform provider, pinned the same way.
PROVIDER_UPJET_DIGITALOCEAN_VERSION="${PROVIDER_UPJET_DIGITALOCEAN_VERSION:-$(awk -F'= ' '/^PROVIDER_UPJET_DIGITALOCEAN_VERSION/{print $2}' Makefile)}"
PROVIDER_UPJET_DIGITALOCEAN_COMMIT="${PROVIDER_UPJET_DIGITALOCEAN_COMMIT:-$(awk -F'= ' '/^PROVIDER_UPJET_DIGITALOCEAN_COMMIT/{print $2}' Makefile)}"
PROVIDER_KUBERNETES_VERSION="${PROVIDER_KUBERNETES_VERSION:-$(awk -F'= ' '/^PROVIDER_KUBERNETES_VERSION/{print $2}' Makefile)}"
PROVIDER_KUBERNETES_COMMIT="${PROVIDER_KUBERNETES_COMMIT:-$(awk -F'= ' '/^PROVIDER_KUBERNETES_COMMIT/{print $2}' Makefile)}"
PROVIDER_HELM_VERSION="${PROVIDER_HELM_VERSION:-$(awk -F'= ' '/^PROVIDER_HELM_VERSION/{print $2}' Makefile)}"
PROVIDER_HELM_COMMIT="${PROVIDER_HELM_COMMIT:-$(awk -F'= ' '/^PROVIDER_HELM_COMMIT/{print $2}' Makefile)}"
TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE="${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE:-$(awk -F'= ' '/^TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE/{print $2}' Makefile)}"
TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION="${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION:-$(awk -F'= ' '/^TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION/{print $2}' Makefile)}"
TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT="${TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT:-$(awk -F'= ' '/^TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT/{print $2}' Makefile)}"
TERRAFORM_VERSION="${TERRAFORM_VERSION:-$(awk -F'= ' '/^export TERRAFORM_VERSION/{print $2}' Makefile)}"
TERRAFORM_PROVIDER_VERSION="${TERRAFORM_PROVIDER_VERSION:-$(awk -F'= ' '/^export TERRAFORM_PROVIDER_VERSION/{print $2}' Makefile)}"
TERRAFORM_PROVIDER_REPO="${TERRAFORM_PROVIDER_REPO:-https://github.com/terraform-community-providers/terraform-provider-railway}"

# Most ports are shifted off the defaults so this can coexist with anything else.
export CP_APISERVER_PORT="${CP_APISERVER_PORT:-16443}"
export CP_ETCD_CLIENT_PORT="${CP_ETCD_CLIENT_PORT:-12379}"
export CP_ETCD_PEER_PORT="${CP_ETCD_PEER_PORT:-12380}"
# Not shifted: function-sdk-go squats ":8080" for metrics on every function
# and Crossplane core defaults its metrics to 8080 too, so keeping Crossplane
# on the real port here reproduces the collision the supervisor's start order
# resolves (the first Railway deploy crash-looped on it with the port shifted
# away locally). Needs 8080 free on this host.
export CP_CROSSPLANE_METRICS_PORT="${CP_CROSSPLANE_METRICS_PORT:-8080}"
export CP_CROSSPLANE_HEALTH_PORT="${CP_CROSSPLANE_HEALTH_PORT:-18081}"
export CP_PROVIDER_METRICS_PORT="${CP_PROVIDER_METRICS_PORT:-18090}"
# The other providers (image defaults 8091-8095), all loopback in the supervisor.
export CP_PROVIDER_DIGITALOCEAN_METRICS_PORT="${CP_PROVIDER_DIGITALOCEAN_METRICS_PORT:-18091}"
export CP_PROVIDER_KUBERNETES_METRICS_PORT="${CP_PROVIDER_KUBERNETES_METRICS_PORT:-18092}"
export CP_PROVIDER_KUBERNETES_HEALTH_PORT="${CP_PROVIDER_KUBERNETES_HEALTH_PORT:-18093}"
export CP_PROVIDER_HELM_METRICS_PORT="${CP_PROVIDER_HELM_METRICS_PORT:-18094}"
export CP_PROVIDER_HELM_HEALTH_PORT="${CP_PROVIDER_HELM_HEALTH_PORT:-18095}"
# provider-helm's conversion webhook (image default 9444): bound on all
# interfaces by controller-runtime, the one listener of the plane that is not
# on loopback; shifted like the rest so two planes can coexist.
export CP_PROVIDER_HELM_WEBHOOK_PORT="${CP_PROVIDER_HELM_WEBHOOK_PORT:-19444}"
# Composition functions: the supervisor gives the i-th name in CP_FUNCTIONS the
# port base+i on 127.0.0.1. CP_FUNCTIONS is exported only when the caller set
# it (set-and-empty disables the functions in the supervisor, which reads
# ${CP_FUNCTIONS-default}), so the supervisor's own default list is what is
# under test unless the caller says otherwise.
export CP_FUNCTION_PORT_BASE="${CP_FUNCTION_PORT_BASE:-19450}"
[ -z "${CP_FUNCTIONS+set}" ] || export CP_FUNCTIONS
# Mirror of the supervisor's defaults, for verify: the function list, and the
# port of the function at index i (0-based) in that list.
functions_list() { printf '%s' "${CP_FUNCTIONS-function-go-templating function-auto-ready}"; }
function_port() { printf '%s' "$(( CP_FUNCTION_PORT_BASE + $1 ))"; }

MIRROR="${NATIVE_WORK}/provider-mirror"
PLUGIN_DIR="${MIRROR}/registry.terraform.io/terraform-community-providers/railway/${TERRAFORM_PROVIDER_VERSION}/linux_amd64"
# Same mirror, second namespace; the terraformrc include "*/*" covers both.
PLUGIN_DIR_DIGITALOCEAN="${MIRROR}/registry.terraform.io/digitalocean/digitalocean/${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}/linux_amd64"

say() { printf '\n=== %s\n' "$*" >&2; }
# The supervisor's pid: bash running the script with no arguments, which is
# how both `up` and the image's re-exec leave it. Anchored, so a shell whose
# command line merely mentions the path (such as this probe) does not match.
sup_pid() { pgrep -f '^bash [^ ]*cluster/images/control-plane/control-plane\.sh$' | head -1; }
# etcd requires a client certificate from its own CA; verify borrows the
# supervisor's identity from the state root's PKI.
ectl() {
  "$BIN/etcdctl" --endpoints "https://127.0.0.1:${CP_ETCD_CLIENT_PORT}" \
    --cacert "${CP_STATE_DIR}/pki/etcd-ca.crt" \
    --cert "${CP_STATE_DIR}/pki/etcd-client-supervisor.crt" --key "${CP_STATE_DIR}/pki/etcd-client-supervisor.key" "$@"
}

# The supervisor shells out to these at boot; fail early instead of dying
# mid-PKI with a bare "shutting down".
need_tools() {
  local missing=() t
  for t in openssl curl ip hostname base64 stat git tar unzip; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [ ${#missing[@]} -eq 0 ] || {
    echo "missing on PATH: ${missing[*]} (alpine: apk add openssl curl iproute2 coreutils git tar unzip)" >&2
    exit 1
  }
}

need_go() {
  command -v go >/dev/null 2>&1 || {
    echo "go is not on PATH (need $(awk -F'?= ' '/^GO_REQUIRED_VERSION/{print $2}' Makefile) or newer)" >&2
    exit 1
  }
}

# clone_pinned NAME REPO_URL OUT_BIN: clone REPO_URL at tag v<NAME_VERSION>
# into $SRC/NAME unless already there, then assert the clone's HEAD is
# <NAME_COMMIT>. Both pins come from the Makefile, the variable name derived
# from NAME (function-go-templating -> FUNCTION_GO_TEMPLATING_VERSION/_COMMIT).
# A tag can be moved after the fact; the commit it resolved to when it was
# pinned cannot. Checked on every build, clone fresh or not, so a clone left
# from an earlier pin is caught as well as a moved upstream tag. OUT_BIN is the
# binary built from the clone, named in the error so a deliberate bump knows
# what to remove. On return PINNED_VERSION and PINNED_COMMIT hold the two pins
# the clone was checked against, so the caller's `say` line needs no second
# derivation of the variable names.
PINNED_VERSION="" PINNED_COMMIT=""
clone_pinned() {
  local name="$1" repo="$2" out_bin="$3" var ver_var commit_var ver commit head
  var="${name^^}"; var="${var//-/_}"
  ver_var="${var}_VERSION"; commit_var="${var}_COMMIT"
  ver="${!ver_var}"; commit="${!commit_var}"
  [ -n "$ver" ] && [ -n "$commit" ] || {
    echo "Makefile lacks ${ver_var} or ${commit_var} (both pins are required for ${name})" >&2; exit 1; }
  if [ ! -d "$SRC/$name" ]; then
    say "cloning ${name} v${ver}"
    git clone --quiet --depth 1 --branch "v${ver}" "$repo" "$SRC/$name"
  fi
  head="$(git -C "$SRC/$name" rev-parse HEAD)"
  [ "$head" = "$commit" ] || {
    echo "$SRC/$name is at commit ${head}, but ${commit_var} in the Makefile pins ${commit} (tag v${ver})." >&2
    echo "If the pin was bumped on purpose: rm -rf '$SRC/$name' '$out_bin' and run: $0 build. If not, the upstream tag moved: stop and inspect before trusting it." >&2
    exit 1; }
  PINNED_VERSION="$ver" PINNED_COMMIT="$commit"
}

build() {
  mkdir -p "$BIN" "$SRC" "$PLUGIN_DIR" "$PLUGIN_DIR_DIGITALOCEAN"
  local os=linux arch=amd64

  if [ ! -x "$BIN/kube-apiserver" ]; then
    say "fetching kube-apiserver ${KUBERNETES_VERSION}"
    curl -fsSLo "$BIN/kube-apiserver" \
      "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${os}/${arch}/kube-apiserver"
    chmod +x "$BIN/kube-apiserver"
  fi
  if [ ! -x "$BIN/kube-controller-manager" ]; then
    say "fetching kube-controller-manager ${KUBERNETES_VERSION}"
    curl -fsSLo "$BIN/kube-controller-manager" \
      "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${os}/${arch}/kube-controller-manager"
    chmod +x "$BIN/kube-controller-manager"
  fi
  if [ ! -x "$BIN/kubectl" ]; then
    say "fetching kubectl ${KUBERNETES_VERSION}"
    curl -fsSLo "$BIN/kubectl" \
      "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${os}/${arch}/kubectl"
    chmod +x "$BIN/kubectl"
  fi
  if [ ! -x "$BIN/etcd" ] || [ ! -x "$BIN/etcdutl" ]; then
    say "fetching etcd ${ETCD_VERSION}"
    curl -fsSL "https://github.com/etcd-io/etcd/releases/download/${ETCD_VERSION}/etcd-${ETCD_VERSION}-${os}-${arch}.tar.gz" \
      | tar -xz -C "$BIN" --strip-components=1 \
          "etcd-${ETCD_VERSION}-${os}-${arch}/etcd" "etcd-${ETCD_VERSION}-${os}-${arch}/etcdctl" \
          "etcd-${ETCD_VERSION}-${os}-${arch}/etcdutl"
  fi
  if [ ! -x "$BIN/terraform" ]; then
    say "fetching terraform ${TERRAFORM_VERSION}"
    curl -fsSLo "${NATIVE_WORK}/terraform.zip" \
      "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_${os}_${arch}.zip"
    unzip -oq "${NATIVE_WORK}/terraform.zip" -d "$BIN"
    rm -f "${NATIVE_WORK}/terraform.zip"
    chmod +x "$BIN/terraform"
  fi

  need_go

  if [ ! -x "$BIN/crossplane" ]; then
    say "building crossplane core v${CROSSPLANE_VERSION} from source"
    [ -d "$SRC/crossplane" ] || git clone --quiet --depth 1 \
      --branch "v${CROSSPLANE_VERSION}" https://github.com/crossplane/crossplane.git "$SRC/crossplane"
    ( cd "$SRC/crossplane" && CGO_ENABLED=0 go build -o "$BIN/crossplane" ./cmd/crossplane )
  fi

  # Composition functions and the other providers ship as xpkg images, which a
  # nodeless plane cannot run, so they are built from their tags like
  # crossplane core (crossplane-contrib repositories, pins in the Makefile as
  # <NAME>_VERSION / _COMMIT, see clone_pinned) and supervised as processes.
  # Each entry is name:target, the binary name being the supervisor's
  # component name and the target the package `go build` compiles at the tag
  # root: the functions build with a plain `.`, the providers with
  # `./cmd/provider`. Two providers declare go 1.27 in go.mod, which
  # GOTOOLCHAIN=auto (the default here) fetches by itself when the host Go is
  # older.
  local spec name target
  for spec in function-go-templating:. function-auto-ready:. \
              provider-upjet-digitalocean:./cmd/provider provider-kubernetes:./cmd/provider \
              provider-helm:./cmd/provider; do
    name="${spec%%:*}"; target="${spec#*:}"
    clone_pinned "$name" "https://github.com/crossplane-contrib/${name}.git" "$BIN/$name"
    if [ ! -x "$BIN/$name" ]; then
      say "building ${name} v${PINNED_VERSION} (${PINNED_COMMIT:0:12}) from source"
      ( cd "$SRC/$name" && CGO_ENABLED=0 go build -o "$BIN/$name" "$target" )
    fi
  done

  # The Terraform provider behind provider-upjet-digitalocean: no patch, built
  # from its tag into the same mirror under digitalocean/digitalocean.
  local tfdo="${PLUGIN_DIR_DIGITALOCEAN}/terraform-provider-digitalocean_v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}"
  clone_pinned terraform-provider-digitalocean \
    https://github.com/digitalocean/terraform-provider-digitalocean.git "$tfdo"
  if [ ! -x "$tfdo" ]; then
    say "building terraform-provider-digitalocean v${PINNED_VERSION} (${PINNED_COMMIT:0:12}) from source"
    ( cd "$SRC/terraform-provider-digitalocean" && CGO_ENABLED=0 go build -o "$tfdo" . )
  fi

  # Not clone_pinned: `git am` needs a full clone, not a depth-1 one, and the
  # Railway provider has no commit pin in the Makefile yet (tag only).
  if [ ! -x "${PLUGIN_DIR}/terraform-provider-railway_v${TERRAFORM_PROVIDER_VERSION}" ]; then
    say "building patched terraform-provider-railway v${TERRAFORM_PROVIDER_VERSION}"
    # Upstream PR #93 is still open and no release (0.6.3 included) carries it,
    # so the released binary lacks the not-found fix Upjet's observe depends on.
    rm -rf "$SRC/terraform-provider-railway"
    git clone --quiet --branch "v${TERRAFORM_PROVIDER_VERSION}" \
      "${TERRAFORM_PROVIDER_REPO}" "$SRC/terraform-provider-railway"
    ( cd "$SRC/terraform-provider-railway" \
        && git -c user.email=build@local -c user.name=build am "${REPO}"/hack/upstream/*.patch \
        && CGO_ENABLED=0 go build \
             -o "${PLUGIN_DIR}/terraform-provider-railway_v${TERRAFORM_PROVIDER_VERSION}" . )
  fi

  say "building provider-upjet-railway"
  CGO_ENABLED=0 go build -o "$BIN/provider" ./cmd/provider

  cat > "${NATIVE_WORK}/terraformrc.hcl" <<EOF
provider_installation {
  filesystem_mirror {
    path    = "${MIRROR}"
    include = ["*/*"]
  }
  direct {
    exclude = ["*/*"]
  }
}
EOF

  stage_crds

  say "binaries ready in ${BIN}"
  "$BIN/etcd" --version | head -1
  "$BIN/kube-apiserver" --version
  "$BIN/kubectl" version --client 2>/dev/null | head -1
  "$BIN/terraform" version | head -1
  ls -l "$BIN/function-go-templating" "$BIN/function-auto-ready"
  ls -l "$BIN/provider-upjet-digitalocean" "$BIN/provider-kubernetes" "$BIN/provider-helm"
  ls -l "${PLUGIN_DIR}" "${PLUGIN_DIR_DIGITALOCEAN}"
}

# Copy the CRDs the supervisor applies at boot into $HOME_DIR. Separate from
# build() because `clean` removes $HOME_DIR while keeping the binaries, so `up`
# must be able to restage without a rebuild.
stage_crds() {
  [ -d "$SRC/crossplane/cluster/crds" ] || {
    echo "crossplane source missing at $SRC/crossplane; run: $0 build" >&2; exit 1; }
  mkdir -p "${HOME_DIR}/crds"
  # Crossplane's own CRDs live in its source tree, not in a release artifact.
  rm -rf "${HOME_DIR}/crds/crossplane.new"
  cp -r "$SRC/crossplane/cluster/crds" "${HOME_DIR}/crds/crossplane.new"
  rm -rf "${HOME_DIR}/crds/crossplane"; mv "${HOME_DIR}/crds/crossplane.new" "${HOME_DIR}/crds/crossplane"
  rm -rf "${HOME_DIR}/crds/webhookconfigurations"
  cp -r "$SRC/crossplane/cluster/webhookconfigurations" "${HOME_DIR}/crds/webhookconfigurations"
  # This provider's CRDs, straight from the repo.
  rm -rf "${HOME_DIR}/crds/railway"
  mkdir -p "${HOME_DIR}/crds/railway"
  cp package/crds/*.yaml "${HOME_DIR}/crds/railway/"
  # The other providers' CRDs, from package/crds of each pinned clone
  # (`clean` keeps $SRC, so a restage without a rebuild finds them).
  local p d
  for p in provider-upjet-digitalocean:digitalocean provider-kubernetes:kubernetes provider-helm:helm; do
    d="${p#*:}"; p="${p%%:*}"
    [ -d "$SRC/$p/package/crds" ] || {
      echo "${p} source missing at $SRC/$p (its CRDs come from package/crds there); run: $0 build" >&2; exit 1; }
    rm -rf "${HOME_DIR}/crds/$d"
    mkdir -p "${HOME_DIR}/crds/$d"
    cp "$SRC/$p"/package/crds/*.yaml "${HOME_DIR}/crds/$d/"
  done
  # Under a root run (see header) these files were just written by root; hand
  # them to the uid the supervisor will drop to, so a healthy boot needs no chown.
  if [ "$(id -u)" = "0" ] && [ -n "${CP_RUN_UID:-}" ]; then
    chown -R "${CP_RUN_UID}:${CP_RUN_GID:-${CP_RUN_UID}}" "${HOME_DIR}"
  fi
}

export_env() {
  export CP_HOME="${HOME_DIR}"
  export CP_BIN_DIR="${BIN}"
  # etcd + pki + VERSION under one root, like the image
  export CP_STATE_DIR="${CP_STATE_DIR:-${NATIVE_WORK}/state}"
  # When started as root, drop to the checkout's owner (not 65532, which could
  # not traverse the repository) unless the caller chose otherwise.
  # The gid comes from that user's primary group, not from the directory: a
  # codespace checkout is often user:root, and the supervisor refuses gid 0.
  # Mirror the supervisor's defaults so verify reads the same values it did.
  export CP_LOG_DIR="${CP_LOG_DIR:-${HOME_DIR}/log}"
  export CP_AUDIT_LOG_PATH="${CP_AUDIT_LOG_PATH:-${CP_LOG_DIR}/audit.log}"
  export CP_CLIENT_CERT_DAYS="${CP_CLIENT_CERT_DAYS:-90}"
  export CP_ETCD_QUOTA_BYTES="${CP_ETCD_QUOTA_BYTES:-2147483648}"
  export CP_ETCD_SNAPSHOT_KEEP="${CP_ETCD_SNAPSHOT_KEEP:-2}"
  # Unset: 4 GiB. Empty: let the supervisor read the (absent) cgroup limit.
  export CP_MEMORY_LIMIT_BYTES="${CP_MEMORY_LIMIT_BYTES-4294967296}"
  export CP_RUN_UID="${CP_RUN_UID:-$(stat -c %u "${REPO}")}"
  export CP_RUN_GID="${CP_RUN_GID:-$(id -g "${CP_RUN_UID}" 2>/dev/null || printf '%s' "${CP_RUN_UID}")}"
  export CP_CRD_DIRS="${HOME_DIR}/crds/railway:${HOME_DIR}/crds/digitalocean:${HOME_DIR}/crds/kubernetes:${HOME_DIR}/crds/helm"
  export CP_CROSSPLANE_CRDS_DIR="${HOME_DIR}/crds/crossplane"
  export CP_WEBHOOK_CONFIGS_DIR="${HOME_DIR}/crds/webhookconfigurations"
  # The plane's own XRDs and Compositions, straight from the repo (the image
  # copies the same directory to ${CP_HOME}/compositions).
  export CP_COMPOSITIONS_DIR="${REPO}/cluster/compositions"
  export TF_CLI_CONFIG_FILE="${NATIVE_WORK}/terraformrc.hcl"
  export TERRAFORM_VERSION TERRAFORM_PROVIDER_VERSION
  export TERRAFORM_PROVIDER_SOURCE="${TERRAFORM_PROVIDER_SOURCE:-terraform-community-providers/railway}"
  export TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE="${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE:-digitalocean/digitalocean}"
  export TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION
  export PATH="${BIN}:${PATH}"
}

up() {
  need_tools
  { [ -x "$BIN/provider" ] && [ -x "$BIN/etcdutl" ]; } || build
  export_env
  stage_crds
  say "booting control plane (Ctrl-C to stop)"
  exec cluster/images/control-plane/control-plane.sh
}

# Create a ConfigMap owned by another ConfigMap, delete the owner, and see
# whether the child is collected. Nothing here needs a node.
gc_probe() {
  local k=("$KUBECTL" --kubeconfig "$KC")
  "${k[@]}" create ns gc-probe --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null
  "${k[@]}" -n gc-probe delete configmap gc-owner gc-owned --ignore-not-found >/dev/null 2>&1
  # Setup failures must be failures: without these guards a dead API server
  # made this probe PASS, because "gc-owned not found" was taken as collected.
  "${k[@]}" -n gc-probe create configmap gc-owner --from-literal=a=b >/dev/null || return 1
  local uid; uid="$("${k[@]}" -n gc-probe get configmap gc-owner -o jsonpath='{.metadata.uid}')"
  [ -n "$uid" ] || return 1
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: gc-owned\n  namespace: gc-probe\n  ownerReferences:\n  - apiVersion: v1\n    kind: ConfigMap\n    name: gc-owner\n    uid: %s\ndata:\n  a: b\n' "$uid" \
    | "${k[@]}" apply -f - >/dev/null || return 1
  "${k[@]}" -n gc-probe get configmap gc-owned >/dev/null 2>&1 || return 1
  "${k[@]}" -n gc-probe delete configmap gc-owner >/dev/null || return 1
  local rc=0
  wait_until 30 bash -c '! "$1" --kubeconfig "$2" -n gc-probe get configmap gc-owned >/dev/null 2>&1' _ "$KUBECTL" "$KC" || rc=1
  "${k[@]}" delete ns gc-probe --wait=false >/dev/null 2>&1
  return "$rc"
}

# wait_until SECONDS cmd...: poll once a second, true as soon as cmd succeeds.
wait_until() {
  local n="$1" t; shift
  for t in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}

# mtls_refused HOST:PORT [openssl identity flags...]: a function server refused
# the client by a TLS alert (never a timeout, exit 124). Function servers
# enforce ALPN h2, so the probe offers it. Reads root_ca from the caller
# (verify sets it); exported into bash -c probes with `declare -f`.
mtls_refused() {
  local target="$1"; shift
  local out rc
  out="$(timeout 10 openssl s_client -alpn h2 -connect "$target" -CAfile "${root_ca}" -ign_eof "$@" 2>&1 </dev/null)"; rc=$?
  [ "$rc" -ne 124 ] && printf '%s' "$out" | grep -q 'SSL alert number'
}

# Round trip through hack/fixtures/functions-spike: a Composition whose
# pipeline runs through both supervised functions must render a composed
# resource from an XR, the XR must reach Ready, and deleting the XR must remove
# the composed resource again. The default path composes a core ConfigMap, so
# it needs no provider and nothing leaves the API server; the Railway Project
# path (same XRD, second Composition) creates a real project and runs only with
# VERIFY_LIVE_RAILWAY=1. Runs inside verify (it uses `check` and `fails`).
# Setup failures are failures, as in gc_probe: each step that a dead API server
# could fake is asserted on its own, and a failed setup step ends the probe
# instead of cascading.
functions_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") fx="${REPO}/hack/fixtures/functions-spike"
  local ns=functions-spike xr=spike xr_live=spike-railway
  local comp=xspike-configmap comp_live=xspike-railway-project
  # Fully qualified resource names: the XRD's CRD may be seconds old when the
  # probe runs and short names depend on a discovery cache.
  local xrd=xspikes.harness.railway.crossplane.io xrk=xspikes.harness.railway.crossplane.io
  local c want msg
  checked "functions-spike XRD and both Compositions apply" \
    "${k[@]}" apply -f "$fx/xrd.yaml" -f "$fx/composition.yaml" -f "$fx/composition-railway-project.yaml" || return 0
  checked "XRD ${xrd} is Established" \
    "${k[@]}" wait --for=condition=Established "compositeresourcedefinition.apiextensions.crossplane.io/${xrd}" --timeout=60s || return 0
  # ValidPipeline is set by the revision controller only after every function
  # in the pipeline has an active FunctionRevision advertising the composition
  # capability; it is the proof that the hand-written registrations are read.
  for c in "$comp" "$comp_live"; do
    checked "CompositionRevision of ${c} reports ValidPipeline=True (functions advertise the composition capability)" \
      wait_until 60 bash -c '"$1" --kubeconfig "$2" get compositionrevision -l "crossplane.io/composition-name=$3" \
        -o jsonpath="{range .items[*]}{range .status.conditions[?(@.type==\"ValidPipeline\")]}{.status}{\"\n\"}{end}{end}" | grep -qx True' \
      _ "$BIN/kubectl" "$KC" "$c" || return 0
  done
  "${k[@]}" create ns "$ns" --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null 2>&1
  # A leftover XR from an interrupted run would make "rendered" trivially true.
  for c in "$xr" "$xr_live"; do
    "${k[@]}" -n "$ns" delete "$xrk" "$c" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    wait_until 90 bash -c '! "$1" --kubeconfig "$2" -n "$3" get "$5" "$4" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns" "$c" "$xrk" \
      || { printf 'FAIL  a previous functions-spike XR (%s) could not be removed before the round trip\n' "$c"; fails=$((fails+1)); return 0; }
  done

  # Default path: hermetic. function-auto-ready knows how to judge a ConfigMap,
  # so the XR reaches Ready with no provider in the loop.
  checked "functions-spike XR ${xr} (Composition ${comp}) applies" "${k[@]}" apply -f "$fx/xr.yaml" || return 0
  want="$("${k[@]}" -n "$ns" get "$xrk" "$xr" -o jsonpath='{.spec.name}' 2>/dev/null)"
  [ -n "$want" ] || { printf 'FAIL  XR %s has no spec.name to compare against\n' "$xr"; fails=$((fails+1)); return 0; }
  check "composition pipeline rendered a ConfigMap through function-go-templating (label crossplane.io/composite=${xr}, data.name = spec.name)" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get configmap -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.data.name}{\"\n\"}{end}" | grep -qxF "$5"' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$want"
  check "XR ${xr} Ready=True (function-auto-ready on the composed ConfigMap, no provider involved)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" \
      -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].status}" | grep -qx True' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"
  "${k[@]}" -n "$ns" delete "$xrk" "$xr" --wait=false >/dev/null 2>&1 || true
  check "deleting XR ${xr} removes the composed ConfigMap" \
    wait_until 90 bash -c '[ -z "$("$1" --kubeconfig "$2" -n "$3" get configmap -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ] \
      && ! "$1" --kubeconfig "$2" -n "$3" get "$5" "$4" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"

  # Opt-in path: the same pipeline shape rendering a Railway Project, which the
  # provider reconciles against the real API (a project is created and deleted
  # in the workspace the token belongs to; the fake token has been observed to
  # get a Ready Project too, so this is never run by default).
  if [ "${VERIFY_LIVE_RAILWAY:-}" = "1" ]; then
    xr="$xr_live"
    checked "functions-spike XR ${xr} (Composition ${comp_live}) applies" "${k[@]}" apply -f "$fx/xr-railway-project.yaml" || return 0
    want="$("${k[@]}" -n "$ns" get "$xrk" "$xr" -o jsonpath='{.spec.name}' 2>/dev/null)"
    [ -n "$want" ] || { printf 'FAIL  XR %s has no spec.name to compare against\n' "$xr"; fails=$((fails+1)); return 0; }
    check "composition pipeline rendered the Project through function-go-templating (label crossplane.io/composite=${xr}, spec.forProvider.name = spec.name)" \
      wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get project.railway.m.crossplane.io -l "crossplane.io/composite=$4" \
        -o jsonpath="{range .items[*]}{.spec.forProvider.name}{\"\n\"}{end}" | grep -qxF "$5"' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$want"
    if wait_until 60 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" \
        -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].status}" | grep -qx True' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"; then
      printf 'PASS  XR %s Ready=True (Project reconciled against Railway)\n' "$xr"
    else
      msg="$("${k[@]}" -n "$ns" get project.railway.m.crossplane.io -l "crossplane.io/composite=$xr" \
        -o jsonpath='{.items[0].status.conditions[?(@.type=="Synced")].message}' 2>/dev/null)"
      if printf '%s' "$msg" | grep -qiE 'not authorized|401|authoriz|token'; then
        printf 'SKIP  XR %s Ready=True (the provider reports an authorization error creating the Project with this RAILWAY_TOKEN)\n' "$xr"
      else
        printf 'FAIL  XR %s Ready=True (Project reconciled against Railway)\n' "$xr"; fails=$((fails+1))
        printf 'Project Synced condition: %s\n' "${msg:-<none yet>}" >&2
      fi
    fi
    "${k[@]}" -n "$ns" delete "$xrk" "$xr" --wait=false >/dev/null 2>&1 || true
    check "deleting XR ${xr} removes the composed Project" \
      wait_until 90 bash -c '[ -z "$("$1" --kubeconfig "$2" -n "$3" get project.railway.m.crossplane.io -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ] \
        && ! "$1" --kubeconfig "$2" -n "$3" get "$5" "$4" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"
  else
    printf 'SKIP  functions-spike Railway Project round trip (set VERIFY_LIVE_RAILWAY=1; it creates and deletes a real Railway project)\n'
  fi
  "${k[@]}" delete ns "$ns" --wait=false >/dev/null 2>&1 || true
}

# token_checks ENV SECRET PC_RESOURCE CPC_GROUP NS: the B4 assertions for one
# provider token, shared by RAILWAY_TOKEN and DIGITALOCEAN_TOKEN (the Railway
# check texts are quoted in the docs, so the wording is parameterised, not
# changed). ENV must be in no component's environment, on no command line and
# in no log, and the Secret made from it must hold exactly the JSON the
# provider expects. The value-dependent checks run when verify itself has ENV
# set (to the value `up` was given); the probes read it from the environment
# by name (${!1}) inside single-quoted bash -c scripts, so they never put it
# on a command line either. PC_RESOURCE is the fully qualified ProviderConfig
# resource (providerconfig.railway.crossplane.io), CPC_GROUP the namespaced
# group whose ClusterProviderConfig/default must point at SECRET. Runs inside
# verify (it uses `check` and `fails`).
token_checks() {
  local env="$1" secret="$2" pc_res="$3" cpc_group="$4" ns="$5" v
  # Same trim as the supervisor, so a padded value compares equal; exported so
  # the probes below see it (a plain shell variable would not reach them).
  if [ -n "${!env:-}" ]; then
    v="${!env}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    printf -v "$env" '%s' "$v"
    export "${env?}"
  fi
  # Every process under the supervisor (components and, when present, the
  # terraform processes the providers fork; Go keeps argv[0] as "terraform",
  # so a path match would miss them) must lack ENV. Fail closed: no
  # supervisor, no descendants or an unreadable environ is a FAIL, not a pass.
  check "${env} is in no process under the supervisor (components and their children)" bash -c "$(declare -f sup_pid)"'
    descend() { local c; for c in $(pgrep -P "$1" || true); do echo "$c"; descend "$c"; done; }
    sup=$(sup_pid); [ -n "$sup" ] || { echo "no supervisor" >&2; exit 1; }
    pids=$(descend "$sup"); [ -n "$pids" ] || { echo "no processes under supervisor $sup" >&2; exit 1; }
    for p in $pids; do
      # A pid that vanished between pgrep and this read is one of the
      # short-lived children the supervisor spawns (the once-a-minute etcdctl
      # alarm poll, maintenance, readiness probes): a dead process holds no
      # environment, so it is skipped, not failed. A pid that is alive but
      # unreadable stays a FAIL (fail closed).
      e=$(tr "\0" "\n" < "/proc/$p/environ" 2>/dev/null) || {
        st=$(awk '"'"'{print $3}'"'"' "/proc/$p/stat" 2>/dev/null)
        case "$st" in ""|Z) continue ;; esac
        echo "cannot read environ of live pid $p (state $st)" >&2; exit 1
      }
      if printf "%s\n" "$e" | grep -q "^$1="; then
        echo "pid $p: $(tr "\0" " " < "/proc/$p/cmdline" | cut -c1-80)" >&2; exit 1
      fi
    done' _ "$env"
  if [ -n "${!env:-}" ]; then
    # Positive control for the documented residual: the supervisor's own
    # exec-time environment still holds the token (bash cannot scrub it). If
    # this ever fails, the residual was closed and the architecture page is stale.
    check "supervisor's own environ still holds ${env} (documented residual, pinned)" bash -c "$(declare -f sup_pid)"'
      sup=$(sup_pid); [ -n "$sup" ] || exit 1
      tr "\0" "\n" < "/proc/$sup/environ" | grep -qxF -- "$1=${!1}"' _ "$env"

    check "${secret} Secret holds exactly {\"token\":\"<${env}>\"} (verify needs the same ${env} as up)" bash -c '
      got=$("$1" --kubeconfig "$2" -n "$3" get secret "$4" -o "go-template={{index .data \"credentials\"}}" | base64 -d)
      [ "$got" = "{\"token\":\"${!5}\"}" ]' _ "$BIN/kubectl" "$KC" "$ns" "$secret" "$env"
    check "${secret} carries no last-applied-configuration annotation (server-side apply)" bash -c \
      "! '$BIN/kubectl' --kubeconfig '$KC' -n '$ns' get secret '$secret' -o jsonpath='{.metadata.annotations}' | grep -q last-applied-configuration"
    check "ProviderConfig/default points at ${secret}" bash -c \
      "'$BIN/kubectl' --kubeconfig '$KC' get '$pc_res' default -o jsonpath='{.spec.credentials.secretRef.name}' | grep -qx '$secret'"
    # Namespaced managed resources (the ones a Composition renders) default to
    # ClusterProviderConfig/default in the .m. group; it must exist as well.
    check "ClusterProviderConfig/default (${cpc_group}) points at ${secret}" bash -c \
      "'$BIN/kubectl' --kubeconfig '$KC' get 'clusterproviderconfig.${cpc_group}' default -o jsonpath='{.spec.credentials.secretRef.name}' | grep -qx '$secret'"
    check "${env} value is on no process command line" bash -c '
      t="${!1}"
      for f in /proc/[0-9]*/cmdline; do
        p=${f#/proc/}; p=${p%/cmdline}; [ "$p" = "$$" ] && continue
        c=$(tr "\0" " " < "$f" 2>/dev/null) || continue
        case "$c" in *"${t}"*) echo "pid $p: ${c:0:80}" >&2; exit 1;; esac
      done' _ "$env"
    check "${env} value appears in no log under CP_LOG_DIR (audit log included)" bash -c '
      ! grep -rqF -f <(printf "%s\n" "${!2}") "$1"' _ "${CP_LOG_DIR}" "$env"
  else
    printf 'SKIP  %s Secret, annotation, ProviderConfig, ClusterProviderConfig, command-line, log and residual checks (%s unset for verify)\n' "$secret" "$env"
  fi
}

# product_api_ready XRD COMPOSITION: the two checks every probe of a product
# API (cluster/compositions) opens with. The XRD must be Established and the
# CompositionRevision of COMPOSITION must report ValidPipeline=True, which the
# revision controller sets only after every function in the pipeline has an
# active FunctionRevision advertising the composition capability. Returns 1 as
# soon as one of the two fails, so a caller can end its probe instead of
# cascading. The failure is read off the `fails` counter: `check` itself always
# returns 0 (its else branch ends in an assignment), which keeps bare `check`
# calls alive under set -e. Runs inside verify (it uses `check` and `fails`).
product_api_ready() {
  local xrd="$1" comp="$2" k=("$BIN/kubectl" --kubeconfig "$KC") before="$fails"
  check "XRD ${xrd} is Established" \
    "${k[@]}" wait --for=condition=Established "compositeresourcedefinition.apiextensions.crossplane.io/${xrd}" --timeout=60s
  [ "$fails" = "$before" ] || return 1
  check "CompositionRevision of ${comp} reports ValidPipeline=True" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" get compositionrevision -l "crossplane.io/composition-name=$3" \
      -o jsonpath="{range .items[*]}{range .status.conditions[?(@.type==\"ValidPipeline\")]}{.status}{\"\n\"}{end}{end}" | grep -qx True' \
    _ "$BIN/kubectl" "$KC" "$comp"
  [ "$fails" = "$before" ]
}

# kubernetescluster_teardown NS XR SECRET: delete the probe XR and make sure
# its composed Cluster and its two composed ProviderConfigs (kubernetes.m and
# helm.m, named after the XR) go. A managed resource whose provider cannot
# reach the cloud API (the fake token) keeps its finalizer while the delete
# fails, which would hold the XR forever; after 20 s the Cluster's finalizers
# are removed by hand. Nothing real is leaked by that: with the fake token no
# cluster ever existed. The ProviderConfigs carry no such finalizer (no managed
# resource references them), so they go with the XR unaided. SECRET is the
# kubeconfig Secret the provider writes for the Cluster
# (spec.connectionSecretName); with the fake token it is never written, so it
# is only required to be absent, not to have existed. Returns 0 once the
# Cluster, both ProviderConfigs and the XR are gone and no SECRET remains
# (within 90 s), 1 otherwise.
kubernetescluster_teardown() {
  local ns="$1" xr="$2" secret="$3" k=("$BIN/kubectl" --kubeconfig "$KC")
  local xrk=kubernetesclusters.platform.railway.crossplane.io cl=cluster.kubernetes.digitalocean.m.crossplane.io c
  local pcs=providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io
  "${k[@]}" -n "$ns" delete "$xrk" "$xr" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if ! wait_until 20 bash -c '[ -z "$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ]' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl"; then
    for c in $("${k[@]}" -n "$ns" get "$cl" -l "crossplane.io/composite=$xr" -o name 2>/dev/null); do
      "${k[@]}" -n "$ns" patch "$c" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    done
  fi
  wait_until 90 bash -c '[ -z "$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ] \
      && [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$8" -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ] \
      && ! "$1" --kubeconfig "$2" -n "$3" get "$6" "$4" >/dev/null 2>&1 \
      && ! "$1" --kubeconfig "$2" -n "$3" get secret "$7" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$xrk" "$secret" "$pcs"
}

# Round trip through hack/fixtures/kubernetescluster against the plane's own
# product API (cluster/compositions/kubernetescluster): the XRD must be
# Established and the Composition's pipeline valid, an XR must render a
# provider-upjet-digitalocean Cluster with the spec the Composition promises
# (writeConnectionSecretToRef named by spec.connectionSecretName; the provider
# writes that kubeconfig Secret itself, the Composition composes no copy),
# render one ProviderConfig each for kubernetes.m and helm.m, named after the
# XR and reading their credentials from that Secret's
# attribute.kube_config.0.raw_config key, and publish the names in
# status.kubeconfigSecretName and status.providerConfig; and the Cluster must
# reach Synced=False because the DigitalOcean API refused the fake token,
# which proves the provider ran Terraform through the mirror (an init or
# mirror failure reads differently and is a FAIL). Ready is never expected and
# no cluster is ever created, so the kubeconfig Secret is never written
# either. Runs inside verify (it uses `check` and `fails`); setup failures are
# failures, as in functions_probe.
kubernetescluster_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") fx="${REPO}/hack/fixtures/kubernetescluster"
  local ns=kubernetescluster-probe xr=probe comp=kubernetescluster-digitalocean
  # spec.connectionSecretName in xr.yaml; the Composition hands it to the
  # Cluster's writeConnectionSecretToRef, to both ProviderConfigs'
  # credentials.secretRef and to status.kubeconfigSecretName.
  local secret=probe-kubeconfig key=attribute.kube_config.0.raw_config
  local xrd=kubernetesclusters.platform.railway.crossplane.io xrk=kubernetesclusters.platform.railway.crossplane.io
  local cl=cluster.kubernetes.digitalocean.m.crossplane.io msg
  local pck=providerconfig.kubernetes.m.crossplane.io pch=providerconfig.helm.m.crossplane.io
  # Messages that mean Terraform never reached the API: the mirror or the
  # init failed, or a ProviderConfig was missing so no setup ran at all.
  local init_failed='Failed to query available provider packages|Failed to install provider|could not retrieve the list of available versions|no such file|executable file not found|cannot get referenced ProviderConfig|cannot get terraform setup'
  product_api_ready "$xrd" "$comp" || return 0
  "${k[@]}" create ns "$ns" --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null 2>&1
  # A leftover XR from an interrupted run would make "rendered" trivially true.
  kubernetescluster_teardown "$ns" "$xr" "$secret" \
    || { printf 'FAIL  a previous kubernetescluster XR (%s) could not be removed before the round trip\n' "$xr"; fails=$((fails+1)); return 0; }

  checked "kubernetescluster XR ${xr} (Composition ${comp}) applies" "${k[@]}" apply -f "$fx/xr.yaml" || return 0
  check "composition pipeline rendered a Cluster (${cl}, label crossplane.io/composite=${xr}) with region sfo3, nodePool[0] s-1vcpu-2gb x1, destroyAllAssociatedResources true, writeConnectionSecretToRef ${secret} (spec.connectionSecretName; the provider writes that Secret, nothing is composed for it)" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.spec.forProvider.region} {.spec.forProvider.nodePool[0].size} {.spec.forProvider.nodePool[0].nodeCount} {.spec.forProvider.destroyAllAssociatedResources} {.spec.writeConnectionSecretToRef.name}{\"\n\"}{end}" \
      | grep -qxF "sfo3 s-1vcpu-2gb 1 true $6"' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$secret"
  # Both ProviderConfigs are fetched by name (the XR's), must carry the
  # composite label and must read the kubeconfig the provider will write, from
  # the key upjet derives for kube_config[0].raw_config.
  check "Composition rendered ProviderConfig ${xr} (kubernetes.m.crossplane.io) and ProviderConfig ${xr} (helm.m.crossplane.io) with credentials from Secret ${secret} key ${key}" \
    wait_until 90 bash -c '
      for r in "$5" "$6"; do
        [ "$("$1" --kubeconfig "$2" -n "$3" get "$r" "$4" \
          -o jsonpath="{.metadata.labels.crossplane\.io/composite}|{.spec.credentials.secretRef.name} {.spec.credentials.secretRef.key}" 2>/dev/null)" = "$4|$7 $8" ] || exit 1
      done' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$pck" "$pch" "$secret" "$key"
  # The Composition sets these from the spec on its first pass, before any
  # observed state exists, so they do not depend on the provider's result.
  check "XR ${xr} publishes status.kubeconfigSecretName ${secret} (set by the Composition from spec.connectionSecretName)" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.kubeconfigSecretName}" 2>/dev/null | grep -qxF "$6"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk" "$secret"
  check "XR ${xr} publishes status.providerConfig ${xr}" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.providerConfig}" 2>/dev/null | grep -qxF "$4"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"
  # The provider must have run Terraform (init from the mirror, then a refresh
  # against the API) and been refused: Synced=False with a message that is not
  # one of the init-stage failures. Printed on FAIL so the run says why.
  if wait_until 180 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{.items[0].status.conditions[?(@.type==\"Synced\")].status}" | grep -qx False' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl"; then
    msg="$("${k[@]}" -n "$ns" get "$cl" -l "crossplane.io/composite=$xr" \
      -o jsonpath='{.items[0].status.conditions[?(@.type=="Synced")].message}' 2>/dev/null)"
  else
    msg=""
  fi
  if [ -n "$msg" ] && ! printf '%s' "$msg" | grep -qE "$init_failed"; then
    printf 'PASS  Cluster of XR %s reaches Synced=False with a non-empty message that is not a Terraform init or mirror failure (the DigitalOcean API refused the fake token)\n' "$xr"
  else
    printf 'FAIL  Cluster of XR %s reaches Synced=False with a non-empty message that is not a Terraform init or mirror failure (the DigitalOcean API refused the fake token)\n' "$xr"; fails=$((fails+1))
    printf 'Cluster Synced condition: %s\n' "${msg:-<none within 180 s>}" >&2
  fi
  check "deleting XR ${xr} removes the composed Cluster, both composed ProviderConfigs and the XR, and no Secret ${secret} remains (never written with the fake token, so absent is the expected state)" \
    kubernetescluster_teardown "$ns" "$xr" "$secret"
  "${k[@]}" delete ns "$ns" --wait=false >/dev/null 2>&1 || true
}

# composed_resources KUBECTL KC NS XR RESOURCES: one line
# "<metadata.name> <composition-resource-name>" per resource composed from XR
# among RESOURCES (kubectl resource names, comma-separated). Crossplane labels
# a composed resource crossplane.io/composite=<XR> and ANNOTATES it
# crossplane.io/composition-resource-name (xcrd.AnnotationKeyCompositionResourceName;
# function-go-templating's gotemplating.fn.crossplane.io/composition-resource-name
# is translated into it), so the resource name is read from the annotation,
# never from a label. Exported into bash -c probes with `declare -f`.
composed_resources() {
  "$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.annotations.crossplane\.io/composition-resource-name}{"\n"}{end}' 2>/dev/null
}

# workload_teardown NS TARGET_NAMESPACES XR...: delete the Workload XRs named
# and wait until their composed Objects and Releases, the publish probe's
# endpoint Secret and Railway Variable, the XRs themselves and the target
# namespaces (space-separated) are gone. The providers reach the target here
# (it is the plane itself), so Object and Release finalizers normally clear by
# themselves; after 60 s the finalizers of whatever is left are stripped, and a
# Railway Variable left over by the publish probe gets the same treatment (its
# provider cannot reach the API with the fake token, so a deletion request
# would sit on it forever). The target namespaces are then deleted by hand too,
# since a `namespace` Object whose finalizer was stripped leaves its v1
# Namespace behind. Used for setup and for the publish probe's teardown; the
# end-of-probe check that the other presets cascade on their own runs without
# this fallback (see workload_probe). Returns 0 once everything is gone (within
# 120 s after the fallback), 1 otherwise.
workload_teardown() {
  local ns="$1" tnss="$2" k=("$BIN/kubectl" --kubeconfig "$KC"); shift 2
  local xrk=workloads.platform.railway.crossplane.io res=object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io
  local var=variables.railway.m.crossplane.io
  local sel x c
  sel="crossplane.io/composite in ($(IFS=,; printf '%s' "$*"))"
  for x in "$@"; do
    "${k[@]}" -n "$ns" delete "$xrk" "$x" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  if ! wait_until 60 bash -c '
      [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$4" -l "$5" -o name 2>/dev/null)" ] || exit 1
      [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$6" -l "$5" -o name 2>/dev/null)" ]' \
      _ "$BIN/kubectl" "$KC" "$ns" "$res" "$sel" "$var"; then
    for c in $("${k[@]}" -n "$ns" get "$res,$var" -l "$sel" -o name 2>/dev/null); do
      "${k[@]}" -n "$ns" patch "$c" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    done
  fi
  # shellcheck disable=SC2086
  "${k[@]}" delete ns $tnss --ignore-not-found --wait=false >/dev/null 2>&1 || true
  wait_until 120 bash -c '
    "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1 || exit 1
    [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$4" -l "$5" -o name 2>/dev/null)" ] || exit 1
    [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$9" -l "$5" -o name 2>/dev/null)" ] || exit 1
    for x in $6; do
      ! "$1" --kubeconfig "$2" -n "$3" get "$7" "$x" >/dev/null 2>&1 || exit 1
      ! "$1" --kubeconfig "$2" -n "$3" get secret "$x-endpoint" >/dev/null 2>&1 || exit 1
    done
    for n in $8; do ! "$1" --kubeconfig "$2" get ns "$n" >/dev/null 2>&1 || exit 1; done' \
    _ "$BIN/kubectl" "$KC" "$ns" "$res" "$sel" "$*" "$xrk" "$tnss" "$var"
}

# Round trip through hack/fixtures/workload against the plane's own Workload
# API (cluster/compositions/workload, Phase 3 item 3), hermetic: ProviderConfig
# `local` (kubernetes.m and helm.m, source Secret holding the plane's own
# internal kubeconfig) points provider-kubernetes and provider-helm at the
# plane itself, so a Workload with clusterRef.name local has its Objects
# applied onto the plane and the chain XRD -> Composition -> functions ->
# providers is proven with no cloud. The manifests preset must land its
# ConfigMap in the target namespace and bring the XR to Ready; the XRD's CEL
# rules and the template's guards must refuse a cluster-scoped item, a block
# of the wrong preset and a hostPath volume (the early error; what the plane
# enforces is the PSA baseline label the Composition puts on every target
# namespace); the hermes preset must render and apply all six objects with the
# pinned image, label its namespace for PSA baseline, run the Deployment
# without a ServiceAccount token and with allowPrivilegeEscalation=false, copy
# the env Secret (compared by keys), stay Ready=False on the Deployment (no
# nodes) and publish the plain-HTTP endpoint (host set, no TLS Secret); the
# helm preset must render its Release (installed only with VERIFY_LIVE_HELM=1:
# provider-helm pulls the chart from the internet); deleting the XRs must
# take Objects, Releases and target namespaces with them. Phase 3 item 4 adds
# the publish probe: a hermes Workload with spec.publish.railway renders a core
# Secret and a Railway Variable once it observes a non-empty https
# status.endpoint (the probe patches one in), the Variable's forProvider must
# point at the Secret with the fake IDs from the spec, and its reconcile must
# be refused by the real Railway API (fake token) before any write. Runs inside
# verify (it uses `check` and `fails`); setup failures are failures, as in
# functions_probe.
workload_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") fx="${REPO}/hack/fixtures/workload"
  local ns=workload-probe comp=workload-presets
  local xrd=workloads.platform.railway.crossplane.io xrk=workloads.platform.railway.crossplane.io
  local obj=object.kubernetes.m.crossplane.io rel=release.helm.m.crossplane.io
  local var=variables.railway.m.crossplane.io
  local xr_m=probe-manifests xr_h=probe-hermes xr_helm=probe-helm xr_hp=probe-hostpath xr_p=probe-publish
  local ns_m=workload-target ns_h=workload-hermes ns_helm=workload-helm ns_hp=workload-hostpath ns_p=workload-publish
  local kc_secret=local-kubeconfig env_secret=hermes-probe-env
  local ep_secret=probe-publish-endpoint ep_var=probe-publish-endpoint-var pub_name=PROBE_PUBLISH_ENDPOINT
  local ep=https://hermes.probe.invalid
  # Messages that mean Terraform never reached the API (mirrors
  # kubernetescluster_probe): the mirror or the init failed, or a
  # ProviderConfig was missing so no setup ran at all.
  local init_failed='Failed to query available provider packages|Failed to install provider|could not retrieve the list of available versions|no such file|executable file not found|cannot get referenced ProviderConfig|cannot get terraform setup'
  local image=nousresearch/hermes-agent:v0.23.4 tmp x msg desc
  product_api_ready "$xrd" "$comp" || return 0
  "${k[@]}" create ns "$ns" --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null 2>&1
  # ProviderConfig local needs a kubeconfig Secret: the plane's own internal
  # kubeconfig ($KC, certificates inline), handed over by file path like the
  # supervisor's credential Secrets (the value is never on a command line) and
  # server-side applied so no last-applied-configuration copy is kept.
  check "ProviderConfig local (kubernetes.m and helm.m) applies in ${ns} with the kubeconfig Secret ${kc_secret} built from the plane's internal kubeconfig file, and Secret ${env_secret} applies" bash -c '
    "$1" --kubeconfig "$2" -n "$3" create secret generic "$4" --from-file=kubeconfig="$2" --dry-run=client -o yaml \
      | "$1" --kubeconfig "$2" apply --server-side --force-conflicts -f - >/dev/null || exit 1
    "$1" --kubeconfig "$2" apply -f "$5/providerconfig-local.yaml" -f "$5/secret-hermes-env.yaml" >/dev/null' \
    _ "$BIN/kubectl" "$KC" "$ns" "$kc_secret" "$fx" || return 0
  # Leftovers of an interrupted run would make "rendered" trivially true.
  workload_teardown "$ns" "$ns_m $ns_h $ns_helm $ns_hp $ns_p" "$xr_m" "$xr_h" "$xr_helm" "$xr_hp" "$xr_p" \
    || { printf 'FAIL  a previous workload XR could not be removed before the round trip\n'; fails=$((fails+1)); return 0; }

  # 1. manifests preset, end to end through provider-kubernetes onto the plane.
  checked "workload XR ${xr_m} (preset manifests) applies" "${k[@]}" apply -f "$fx/workload-manifests.yaml" || return 0
  check "Workload ${xr_m} rendered Object namespace and Object manifest-0 (label crossplane.io/composite=${xr_m})" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "manifest-0 namespace " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_m" "$obj"
  check "provider-kubernetes applied ConfigMap probe-cm into namespace ${ns_m} on the plane (the Composition overwrote the item's namespace)" \
    wait_until 120 bash -c '"$1" --kubeconfig "$2" -n "$3" get configmap probe-cm -o jsonpath="{.data.hello}" 2>/dev/null | grep -qx world' \
    _ "$BIN/kubectl" "$KC" "$ns_m"
  check "Workload ${xr_m} Ready=True (manifests preset end to end through provider-kubernetes)" \
    wait_until 120 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" \
      -o jsonpath="{.status.conditions[?(@.type==\"Ready\")].status}" | grep -qx True' _ "$BIN/kubectl" "$KC" "$ns" "$xr_m" "$xrk"
  # status.objects is an integer (the number of composed resources: the
  # namespace plus one per item); targetNamespace and providerConfig are strings.
  check "Workload ${xr_m} status reports targetNamespace ${ns_m}, providerConfig local and objects 2" \
    wait_until 60 bash -c '
      s=$("$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.targetNamespace} {.status.providerConfig} {.status.objects}") || exit 1
      [ "$s" = "$6 local 2" ]' _ "$BIN/kubectl" "$KC" "$ns" "$xr_m" "$xrk" "$ns_m"

  # 2. Admission and template guardrails. The CEL refusals use a server-side
  # dry run: the apply must FAIL (an apply that goes through is the failure),
  # and the cluster-scoped case must name the field that would allow it.
  check "Workload with a cluster-scoped kind in manifests.items is refused by the XRD's CEL rule" bash -c '
    out=$("$1" --kubeconfig "$2" apply --dry-run=server -f "$3" 2>&1) && exit 1
    printf "%s" "$out" | grep -q allowClusterScoped' _ "$BIN/kubectl" "$KC" "$fx/workload-manifests-denied.yaml"
  # Derived from the manifests fixture: the same XR with a hermes block added
  # after its `preset: manifests` line (the fixture's header says to keep it).
  tmp="$(mktemp)"
  sed 's/^  preset: manifests$/&\n  hermes: {secretRef: {name: x}}/' "$fx/workload-manifests.yaml" > "$tmp"
  if grep -q '^  hermes:' "$tmp"; then
    check "Workload with preset manifests and a hermes block is refused" bash -c '
      out=$("$1" --kubeconfig "$2" apply --dry-run=server -f "$3" 2>&1) && exit 1
      printf "%s" "$out" | grep -qiE "preset|hermes"' _ "$BIN/kubectl" "$KC" "$tmp"
  else
    printf 'FAIL  Workload with preset manifests and a hermes block is refused (could not derive the case: no "  preset: manifests" line in workload-manifests.yaml)\n'; fails=$((fails+1))
  fi
  rm -f "$tmp"
  # The schema cannot see inside an opaque item, so the hostPath XR is admitted
  # and the template must refuse it: a fatal result lands in the XR's
  # conditions and no Object other than (at most) the namespace one may exist.
  checked "workload XR ${xr_hp} (preset manifests, hostPath item) is admitted (the schema cannot see inside an item; the template must refuse it)" \
    "${k[@]}" apply -f "$fx/workload-manifests-hostpath.yaml" || return 0
  desc="Workload ${xr_hp}: the Composition refuses a hostPath volume (fatal result in the XR's conditions, nothing applied)"
  if wait_until 120 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" \
      -o jsonpath="{range .status.conditions[*]}{.message}{\"\n\"}{end}" 2>/dev/null | grep -q hostPath' _ "$BIN/kubectl" "$KC" "$ns" "$xr_hp" "$xrk"; then
    check "$desc" bash -c "$(declare -f composed_resources)"'
      [ -z "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | grep -vx namespace)" ]' _ "$BIN/kubectl" "$KC" "$ns" "$xr_hp" "$obj"
  else
    printf 'FAIL  %s\n' "$desc"; fails=$((fails+1))
    msg="$("${k[@]}" -n "$ns" get "$xrk" "$xr_hp" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}; {end}' 2>/dev/null)"
    printf 'Workload %s conditions: %s\n' "$xr_hp" "${msg:-<none within 120 s>}" >&2
  fi
  "${k[@]}" -n "$ns" delete "$xrk" "$xr_hp" --ignore-not-found --wait=false >/dev/null 2>&1 || true

  # 3. hermes preset. The Objects are applied onto the plane; nothing
  # schedules the Pods, so the Deployment never reports Available, its Object
  # stays Ready=False and the XR never reaches Ready here (not expected).
  checked "workload XR ${xr_h} (preset hermes) applies" "${k[@]}" apply -f "$fx/workload-hermes.yaml" || return 0
  check "Workload ${xr_h} rendered Objects namespace, secret, pvc, deployment, service and ingress" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "deployment ingress namespace pvc secret service " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_h" "$obj"
  check "provider-kubernetes applied the Hermes Deployment, Service, PVC and Ingress into namespace ${ns_h} on the plane (image ${image}, container hermes args 'gateway run', env API_SERVER_ENABLED, mount /opt/data)" \
    wait_until 120 bash -c '
      "$1" --kubeconfig "$2" -n "$3" get "deployment/$4" "service/$4" "persistentvolumeclaim/$4-data" "ingress/$4" >/dev/null 2>&1 || exit 1
      c=$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
        -o jsonpath="{range .spec.template.spec.containers[?(@.name==\"hermes\")]}{.image}|{.args[*]}|{.env[*].name}|{.volumeMounts[*].mountPath}{end}") || exit 1
      img=${c%%|*}; r=${c#*|}; args=${r%%|*}; r=${r#*|}; envs=${r%%|*}; mounts=${r#*|}
      [ "$img" = "$5" ] && [ "$args" = "gateway run" ] || exit 1
      case " $envs " in *" API_SERVER_ENABLED "*) ;; *) exit 1 ;; esac
      case " $mounts " in *" /opt/data "*) ;; *) exit 1 ;; esac' _ "$BIN/kubectl" "$KC" "$ns_h" "$xr_h" "$image"
  # The guardrails the target cluster enforces: Pod Security Admission at
  # baseline on the namespace (the template's hostPath `fail` is only the early
  # error), no ServiceAccount token mounted, no privilege escalation.
  check "Namespace ${ns_h} carries pod-security.kubernetes.io/enforce=baseline (written by the Composition)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" get ns "$3" -o jsonpath="{.metadata.labels.pod-security\.kubernetes\.io/enforce}" 2>/dev/null | grep -qx baseline' \
    _ "$BIN/kubectl" "$KC" "$ns_h"
  check "Hermes Deployment runs without a ServiceAccount token and with allowPrivilegeEscalation=false" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{.spec.template.spec.automountServiceAccountToken} {range .spec.template.spec.containers[?(@.name==\"hermes\")]}{.securityContext.allowPrivilegeEscalation}{end}" 2>/dev/null)" = "false false" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_h" "$xr_h"
  # Keys only: a go-template over .data prints the (sorted) key names of each
  # Secret and the two lists must be equal and non-empty. No value is read.
  check "Secret ${env_secret} was copied into ${ns_h} as ${xr_h}-env by provider-kubernetes references (keys match, values never printed)" \
    wait_until 120 bash -c '
      a=$("$1" --kubeconfig "$2" -n "$3" get secret "$4" -o go-template="$7") && [ -n "$a" ] || exit 1
      b=$("$1" --kubeconfig "$2" -n "$5" get secret "$6" -o go-template="$7") || exit 1
      [ "$a" = "$b" ]' _ "$BIN/kubectl" "$KC" "$ns" "$env_secret" "$ns_h" "${xr_h}-env" '{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
  check "Object deployment of ${xr_h} is Synced=True and Ready=False on the nodeless plane (readiness follows the Deployment's Available condition, which cannot be True without nodes)" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      n=$(composed_resources "$1" "$2" "$3" "$4" "$5" | grep " deployment$" | cut -d" " -f1); [ -n "$n" ] || exit 1
      [ "$("$1" --kubeconfig "$2" -n "$3" get "$5" "$n" \
        -o jsonpath="{.status.conditions[?(@.type==\"Synced\")].status} {.status.conditions[?(@.type==\"Ready\")].status}")" = "True False" ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_h" "$obj"
  check "Workload ${xr_h} status.endpoint is http://hermes.probe.invalid (host set, no tlsSecretName, so the Ingress serves plain HTTP)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.endpoint}" | grep -qxF "http://hermes.probe.invalid"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_h" "$xrk"

  # 4. helm preset: the render is checked on the composed Release's spec; the
  # install is opt-in (provider-helm fetches the chart from the internet and
  # installs it onto the plane). The XR goes right after either way; in the
  # default path provider-helm may have begun the install in the meantime,
  # which the delete then uninstalls (checked in the teardown below).
  checked "workload XR ${xr_helm} (preset helm) applies" "${k[@]}" apply -f "$fx/workload-helm.yaml" || return 0
  check "Workload ${xr_helm} rendered a Release with chart ingress-nginx 4.13.0 from https://kubernetes.github.io/ingress-nginx into namespace ${ns_helm}, providerConfigRef local (kind ProviderConfig)" \
    wait_until 120 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.spec.forProvider.chart.name} {.spec.forProvider.chart.version} {.spec.forProvider.chart.repository} {.spec.forProvider.namespace} {.spec.providerConfigRef.kind} {.spec.providerConfigRef.name}{\"\n\"}{end}" \
      | grep -qxF "ingress-nginx 4.13.0 https://kubernetes.github.io/ingress-nginx $6 ProviderConfig local"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_helm" "$rel" "$ns_helm"
  if [ "${VERIFY_LIVE_HELM:-}" = "1" ]; then
    if wait_until 300 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
        -o jsonpath="{.items[0].status.conditions[?(@.type==\"Ready\")].status}" | grep -qx True' _ "$BIN/kubectl" "$KC" "$ns" "$xr_helm" "$rel"; then
      printf 'PASS  Release of %s reaches Ready=True (provider-helm installed the chart onto the plane)\n' "$xr_helm"
    else
      printf 'FAIL  Release of %s reaches Ready=True (provider-helm installed the chart onto the plane)\n' "$xr_helm"; fails=$((fails+1))
      msg="$("${k[@]}" -n "$ns" get "$rel" -l "crossplane.io/composite=$xr_helm" \
        -o jsonpath='{.items[0].status.conditions[?(@.type=="Synced")].message}' 2>/dev/null)"
      printf 'Release Synced condition: %s\n' "${msg:-<none within 300 s>}" >&2
    fi
    "${k[@]}" -n "$ns" delete "$xrk" "$xr_helm" --wait=false >/dev/null 2>&1 || true
    check "deleting Workload ${xr_helm} uninstalls the chart (its Release is gone)" \
      wait_until 180 bash -c '[ -z "$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" -o name 2>/dev/null)" ]' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr_helm" "$rel"
  else
    printf 'SKIP  helm preset install (set VERIFY_LIVE_HELM=1; provider-helm pulls the chart from the internet and installs it onto the plane)\n'
    "${k[@]}" -n "$ns" delete "$xrk" "$xr_helm" --wait=false >/dev/null 2>&1 || true
  fi

  # 5. publish.railway (Phase 3 item 4). The Composition renders a core Secret
  # <xr>-endpoint and a namespaced Railway Variable <xr>-endpoint-var into the
  # XR namespace once the status.endpoint it observed on the previous pass is a
  # non-empty https URL; it seeds that status from the spec itself, so the
  # endpoint-empty state is one reconcile wide and is not sampled here. The
  # probe patches in the endpoint a real cluster would report (host +
  # tlsSecretName -> https), then checks the two resources and the provider's
  # refusal of the fake token. The Variable reconcile reaches the real Railway
  # API; with the documented fake token the API refuses it before any write, so
  # unlike the opt-in Project round trip nothing is created and this runs by
  # default.

  # 5a. CEL guardrails: publish is allowed only with the hermes preset, host
  # and tlsSecretName. Both cases are derived from an admitted fixture and
  # must be refused by a server-side dry run (an admitted apply is the failure).
  tmp="$(mktemp)"
  sed '/^[[:space:]]*tlsSecretName:/d' "$fx/workload-publish.yaml" > "$tmp"
  if grep -q '^[[:space:]]*tlsSecretName:' "$tmp"; then
    printf '%s\n' "FAIL  Workload with preset hermes, host but no tlsSecretName and publish set is refused by the XRD's CEL rule (could not derive the case: no tlsSecretName key line in workload-publish.yaml)"; fails=$((fails+1))
  else
    check "Workload with preset hermes, host but no tlsSecretName and publish set is refused by the XRD's CEL rule" bash -c '
      out=$("$1" --kubeconfig "$2" apply --dry-run=server -f "$3" 2>&1) && exit 1
      printf "%s" "$out" | grep -qiE "publish|tls"' _ "$BIN/kubectl" "$KC" "$tmp"
  fi
  rm -f "$tmp"
  tmp="$(mktemp)"
  { cat "$fx/workload-manifests.yaml"; printf '%s\n' '  publish:' '    railway:' '      serviceId: 00000000-0000-4000-8000-000000000001' '      environmentId: 00000000-0000-4000-8000-000000000002'; } > "$tmp"
  check "Workload with preset manifests and publish set is refused by the XRD's CEL rule" bash -c '
    out=$("$1" --kubeconfig "$2" apply --dry-run=server -f "$3" 2>&1) && exit 1
    printf "%s" "$out" | grep -qiE "publish|hermes|preset|tls"' _ "$BIN/kubectl" "$KC" "$tmp"
  rm -f "$tmp"

  checked "workload XR ${xr_p} (preset hermes, spec.publish.railway) applies" "${k[@]}" apply -f "$fx/workload-publish.yaml" || return 0
  # The Composition renders the publish resources only when the status.endpoint
  # it observed on the previous pass is a non-empty https URL. It also writes
  # status.endpoint from the spec in the pass that renders them, and Crossplane
  # re-reconciles the XR on that status write (the engine watches the XR with no
  # generation predicate), so the endpoint-empty state lasts exactly one
  # reconcile and cannot be sampled from outside: the probe asserts the preset
  # rendered and the two resources' contents; the two-pass gating is proven by
  # the Composition's offline render test (cluster/compositions/workload).
  check "Workload ${xr_p} rendered its hermes Objects (the preset still renders when spec.publish.railway is set)" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "deployment ingress namespace pvc secret service " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_p" "$obj"
  check "XR ${xr_p} publishes status.publishedVariable ${pub_name} before the endpoint exists (the name it will publish)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.publishedVariable}" 2>/dev/null | grep -qxF "$6"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_p" "$xrk" "$pub_name"
  checked "XR ${xr_p} status.endpoint accepts the endpoint a real cluster would report (${ep})" \
    "${k[@]}" -n "$ns" patch "$xrk" "$xr_p" --subresource=status --type=merge \
      -p "{\"status\":{\"endpoint\":\"${ep}\"}}" || return 0
  # The API server stores stringData as data (base64), so data.value is read
  # and decoded; stringData itself is never persisted.
  check "Composition rendered Secret ${ep_secret} with the endpoint value and Variable ${ep_var} pointing at it (variable name ${pub_name}, valueSecretRef name/key, serviceId/environmentId from spec.publish.railway)" \
    wait_until 90 bash -c '
      v=$("$1" --kubeconfig "$2" -n "$3" get secret "$6" -o jsonpath="{.data.value}" 2>/dev/null | base64 -d) || exit 1
      [ "$v" = "$9" ] || exit 1
      s=$("$1" --kubeconfig "$2" -n "$3" get "$7" "$8" \
        -o jsonpath="{.spec.forProvider.name}|{.spec.forProvider.valueSecretRef.name}|{.spec.forProvider.valueSecretRef.key}|{.spec.forProvider.serviceId}|{.spec.forProvider.environmentId}" 2>/dev/null) || exit 1
      [ "$s" = "${10}|${6}|value|00000000-0000-4000-8000-000000000001|00000000-0000-4000-8000-000000000002" ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_p" "$obj" "$ep_secret" "$var" "$ep_var" "$ep" "$pub_name"
  # The provider must have run Terraform (init from the mirror, then the API
  # call) and been refused: Synced=False with an authorization message, never
  # an init or mirror failure (kubernetescluster_probe's list). Printed on FAIL
  # so the run says why.
  if wait_until 180 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" \
      -o jsonpath="{.status.conditions[?(@.type==\"Synced\")].status}" 2>/dev/null | grep -qx False' _ "$BIN/kubectl" "$KC" "$ns" "$ep_var" "$var"; then
    msg="$("${k[@]}" -n "$ns" get "$var" "$ep_var" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}' 2>/dev/null)"
  else
    msg=""
  fi
  if [ -n "$msg" ] && ! printf '%s' "$msg" | grep -qE "$init_failed" \
      && printf '%s' "$msg" | grep -qiE 'not authorized|401|authoriz|token'; then
    printf 'PASS  Variable %s reaches Synced=False with an authorization message (the Railway API refused the fake token)\n' "$ep_var"
  else
    printf 'FAIL  Variable %s reaches Synced=False with an authorization message (the Railway API refused the fake token)\n' "$ep_var"; fails=$((fails+1))
    printf 'Variable Synced condition: %s\n' "${msg:-<none within 180 s>}" >&2
  fi
  check "deleting Workload ${xr_p} removes its endpoint Secret ${ep_secret}, Variable ${ep_var}, composed Objects and target namespace ${ns_p} (the Variable's finalizer is stripped after 60 s: its provider cannot reach the Railway API with the fake token)" \
    workload_teardown "$ns" "$ns_p" "$xr_p"

  # 6. Deletion must cascade on its own: XRs -> Objects and Releases -> the
  # objects they applied, the target namespaces included (the plane's
  # namespace controller runs, so they do go). No finalizer fallback here;
  # workload_teardown's is used for the leftovers of an interrupted run and by
  # the publish probe's own teardown. The probe namespace must still answer, so
  # a dead API server cannot pass this.
  for x in "$xr_m" "$xr_h" "$xr_helm"; do
    "${k[@]}" -n "$ns" delete "$xrk" "$x" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  check "deleting the Workload XRs removes their Objects and Releases and the target namespaces" \
    wait_until 180 bash -c '
      "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1 || exit 1
      [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$4" -l "$5" -o name 2>/dev/null)" ] || exit 1
      for x in $6; do ! "$1" --kubeconfig "$2" -n "$3" get "$7" "$x" >/dev/null 2>&1 || exit 1; done
      for n in $8; do ! "$1" --kubeconfig "$2" get ns "$n" >/dev/null 2>&1 || exit 1; done' \
    _ "$BIN/kubectl" "$KC" "$ns" "$obj,$rel" "crossplane.io/composite in (${xr_m},${xr_h},${xr_helm},${xr_hp})" \
    "$xr_m $xr_h $xr_helm $xr_hp" "$xrk" "$ns_m $ns_h $ns_helm $ns_hp"
  "${k[@]}" delete ns "$ns" --wait=false >/dev/null 2>&1 || true
}

verify() {
  export_env
  local KC="${HOME_DIR}/kubeconfig"
  local k=("$BIN/kubectl" --kubeconfig "$KC")
  local fails=0
  # check always returns 0 so a bare call never trips `set -e`; it records the
  # outcome in _check_ok for checked (below).
  check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then printf 'PASS  %s\n' "$desc"; _check_ok=1
    else printf 'FAIL  %s\n' "$desc"; fails=$((fails+1)); _check_ok=0; fi
    return 0
  }
  # checked: a check whose failure ends the caller's probe (`checked ... || return 0`).
  # Setup steps use it so a dead API server or a bad fixture does not cascade into
  # every later check of the probe. Before 2026-11-29 those early returns were on
  # plain check, which never returned non-zero, so they never fired.
  checked() { check "$@"; [ "${_check_ok}" = 1 ]; }

  say "verifying"
  # B1: the PKI and etcd must share the persistent state root, and the root
  # must carry the VERSION stamp that guards against image rollback.
  check "state root holds pki, etcd and VERSION" bash -c \
    "test -f '${CP_STATE_DIR}/pki/ca.crt' && test -d '${CP_STATE_DIR}/etcd/member' && grep -q '^kubernetes=v' '${CP_STATE_DIR}/VERSION'"
  check "state root is private (0700)" bash -c "test \"\$(stat -c %a '${CP_STATE_DIR}')\" = 700"
  check "VERSION stamp has non-empty etcd= and kubernetes= values" bash -c \
    "grep -qE '^etcd=[0-9]' '${CP_STATE_DIR}/VERSION' && grep -qE '^kubernetes=v[0-9]' '${CP_STATE_DIR}/VERSION'"
  # The property B1 exists for: cluster identity survives down/up. The first
  # verify records it; every later verify against the same state compares.
  local ident_file="${HOME_DIR}/identity.sha256" ident_now
  ident_now="$(cat "${CP_STATE_DIR}/pki/ca.crt" "${CP_STATE_DIR}/pki/tokens.csv" | sha256sum | cut -c1-64)"
  if [ -f "${ident_file}" ]; then
    check "cluster identity (CA + admin token) unchanged since first verify" test "$(cat "${ident_file}")" = "${ident_now}"
  else
    printf '%s\n' "${ident_now}" > "${ident_file}"
    check "cluster identity recorded for later restart comparison" test -s "${ident_file}"
  fi
  # B2: nothing in the control plane may run as root, however it was started.
  check "no control-plane process runs as uid 0" bash -c \
    "pids=\$(pgrep -f '${NATIVE_WORK}/bin/'); [ -n \"\$pids\" ] && ! ps -o uid= -p \$pids | grep -qx ' *0'"
  check "etcd healthy" ectl endpoint health
  check "apiserver /readyz" "${k[@]}" get --raw=/readyz
  check "apiserver rejects anonymous" bash -c \
    "curl -sk https://127.0.0.1:${CP_APISERVER_PORT}/api | grep -q Unauthorized"
  # Every CRD shipped under package/crds must be present, for both the
  # cluster-scoped group and the namespaced (.m.) group; compare against the
  # repo instead of a hard-coded count.
  local want_crds want_mcrds
  want_crds="$(ls package/crds/railway.crossplane.io_*.yaml | wc -l | tr -d ' ')"
  want_mcrds="$(ls package/crds/railway.m.crossplane.io_*.yaml | wc -l | tr -d ' ')"
  check "all ${want_crds} railway.crossplane.io CRDs present" bash -c \
    "'$BIN/kubectl' --kubeconfig '$KC' get crd -o name | grep -c '^customresourcedefinition.apiextensions.k8s.io/[a-z]*\\.railway\\.crossplane\\.io$' | grep -qx ${want_crds}"
  check "all ${want_mcrds} railway.m.crossplane.io CRDs present" bash -c \
    "'$BIN/kubectl' --kubeconfig '$KC' get crd -o name | grep -c '^customresourcedefinition.apiextensions.k8s.io/[a-z]*\\.railway\\.m\\.crossplane\\.io$' | grep -qx ${want_mcrds}"
  # The other providers' CRDs, counted the same way against package/crds of
  # each pinned clone. The CRD name is <plural>.<group>, and a group can carry
  # a subgroup (clusters.kubernetes.digitalocean.crossplane.io), so each regex
  # is anchored on the full group suffix: \.kubernetes\.crossplane\.io$ takes
  # objects.kubernetes.crossplane.io and not the DigitalOcean kubernetes.* group.
  local spec src_dir grp want_g want_m
  for spec in provider-upjet-digitalocean:digitalocean provider-kubernetes:kubernetes provider-helm:helm; do
    src_dir="${SRC}/${spec%%:*}/package/crds"; grp="${spec#*:}"
    # grep -c exits 1 on a zero count and ls fails on a missing clone; neither
    # may end verify under set -e, the check below fails on the 0 instead.
    want_g="$( { ls "${src_dir}"/*.yaml 2>/dev/null || true; } | { grep -cE "(^|/|\\.)${grp}\\.crossplane\\.io_" || true; } | tr -d ' ')"
    want_m="$( { ls "${src_dir}"/*.yaml 2>/dev/null || true; } | { grep -cE "(^|/|\\.)${grp}\\.m\\.crossplane\\.io_" || true; } | tr -d ' ')"
    check "all ${want_g} ${grp}.crossplane.io CRDs present (${spec%%:*} package/crds)" bash -c \
      "[ '${want_g}' -gt 0 ] && '$BIN/kubectl' --kubeconfig '$KC' get crd -o name | grep -c '^customresourcedefinition.apiextensions.k8s.io/[a-z0-9.]*\\.${grp}\\.crossplane\\.io$' | grep -qx ${want_g}"
    check "all ${want_m} ${grp}.m.crossplane.io CRDs present (${spec%%:*} package/crds)" bash -c \
      "[ '${want_m}' -gt 0 ] && '$BIN/kubectl' --kubeconfig '$KC' get crd -o name | grep -c '^customresourcedefinition.apiextensions.k8s.io/[a-z0-9.]*\\.${grp}\\.m\\.crossplane\\.io$' | grep -qx ${want_m}"
  done
  # The supervisor strips spec.conversion from the provider CRDs on the way in
  # (nothing serves the webhook it would point at); of the pinned trees only
  # objects.kubernetes.crossplane.io ships one. Kubernetes defaults the
  # strategy to None when the stanza is absent.
  check "objects.kubernetes.crossplane.io CRD has no webhook conversion (stanza stripped by the supervisor; strategy None or empty)" bash -c '
    s=$("$1" --kubeconfig "$2" get crd objects.kubernetes.crossplane.io -o jsonpath="{.spec.conversion.strategy}") || exit 1
    [ -z "$s" ] || [ "$s" = None ]' _ "$BIN/kubectl" "$KC"
  check "crossplane apiextensions CRDs present" "${k[@]}" get crd \
    compositeresourcedefinitions.apiextensions.crossplane.io \
    compositions.apiextensions.crossplane.io \
    compositionrevisions.apiextensions.crossplane.io
  check "crossplane core /readyz" curl -fsS "http://127.0.0.1:${CP_CROSSPLANE_HEALTH_PORT}/readyz"
  check "crossplane core /healthz" curl -fsS "http://127.0.0.1:${CP_CROSSPLANE_HEALTH_PORT}/healthz"
  # Crossplane, not a function's SDK, must be what answers on the metrics port.
  check "crossplane core owns its metrics port ${CP_CROSSPLANE_METRICS_PORT} (controller-runtime metrics served there)" bash -c \
    "curl -fsS http://127.0.0.1:${CP_CROSSPLANE_METRICS_PORT}/metrics | grep -q '^controller_runtime_'"
  check "provider metrics" curl -fsS "http://127.0.0.1:${CP_PROVIDER_METRICS_PORT}/metrics"
  check "provider controllers running" bash -c \
    "curl -fsS http://127.0.0.1:${CP_PROVIDER_METRICS_PORT}/metrics | grep -q 'controller_runtime_active_workers.*project'"
  # Phase 3 item 2: the three other providers, each a process from $BIN with
  # its metrics (and, where it has one, its health probe) on loopback. The
  # metrics line names a controller of the provider's own kinds, so a wrong
  # binary on the port cannot pass.
  local pspec pname pport ppat
  for pspec in "provider-upjet-digitalocean:${CP_PROVIDER_DIGITALOCEAN_METRICS_PORT}:digitalocean" \
               "provider-kubernetes:${CP_PROVIDER_KUBERNETES_METRICS_PORT}:object" \
               "provider-helm:${CP_PROVIDER_HELM_METRICS_PORT}:release"; do
    pname="${pspec%%:*}"; ppat="${pspec##*:}"; pport="${pspec#*:}"; pport="${pport%%:*}"
    check "${pname} runs from \$BIN" bash -c 'pgrep -f "^$1/bin/$2 " >/dev/null' _ "${NATIVE_WORK}" "$pname"
    check "${pname} metrics on 127.0.0.1:${pport} report its controllers running (active_workers for ${ppat})" bash -c \
      "curl -fsS http://127.0.0.1:${pport}/metrics | grep -q 'controller_runtime_active_workers.*${ppat}'"
  done
  check "provider-kubernetes /readyz on 127.0.0.1:${CP_PROVIDER_KUBERNETES_HEALTH_PORT}" curl -fsS "http://127.0.0.1:${CP_PROVIDER_KUBERNETES_HEALTH_PORT}/readyz"
  check "provider-helm /readyz on 127.0.0.1:${CP_PROVIDER_HELM_HEALTH_PORT} (includes its webhook server's StartedChecker)" curl -fsS "http://127.0.0.1:${CP_PROVIDER_HELM_HEALTH_PORT}/readyz"
  # Listeners, same netstat pattern as the function check: the first two bind
  # nothing outside loopback (their webhook servers are off via --certs-dir="").
  for pname in provider-upjet-digitalocean provider-kubernetes; do
    check "${pname} listens on loopback only" bash -c '
      p=$(pgrep -f "^$1/bin/$2 " | head -1); [ -n "$p" ] || exit 1
      l=$(netstat -ltnp 2>/dev/null | awk -v pid="$p/" "\$NF ~ \"^\" pid {print \$4}"); [ -n "$l" ] || exit 1
      ! printf "%s\n" "$l" | grep -qvE "^(127\.0\.0\.1|::1):"' _ "${NATIVE_WORK}" "$pname"
  done
  # provider-helm v1.5.0 has no flag to turn its conversion webhook off and
  # controller-runtime exposes no host option for it, so the webhook port is
  # bound on all interfaces: required to be listening, and required to be the
  # only non-loopback listener of the pid (metrics and health stay on loopback).
  check "provider-helm listens on loopback except its conversion webhook on port ${CP_PROVIDER_HELM_WEBHOOK_PORT}, its only all-interfaces bind (known limit of provider-helm v1.5.0: no flag turns the webhook off; nothing routes to it)" bash -c '
    p=$(pgrep -f "^$1/bin/provider-helm " | head -1); [ -n "$p" ] || exit 1
    l=$(netstat -ltnp 2>/dev/null | awk -v pid="$p/" "\$NF ~ \"^\" pid {print \$4}"); [ -n "$l" ] || exit 1
    nl=$(printf "%s\n" "$l" | grep -vE "^(127\.0\.0\.1|::1):"); [ -n "$nl" ] || { echo "webhook port $2 not listening" >&2; exit 1; }
    ports=$(printf "%s\n" "$nl" | sed "s/.*://" | sort -u)
    [ "$ports" = "$2" ]' _ "${NATIVE_WORK}" "${CP_PROVIDER_HELM_WEBHOOK_PORT}"
  local railway_sim=""
  [ -n "${RAILWAY_SERVICE_ID:-}" ] && [ -n "${RAILWAY_TCP_PROXY_DOMAIN:-}" ] && [ -n "${RAILWAY_TCP_PROXY_PORT:-}" ] && railway_sim=1
  if [ -z "${railway_sim}" ]; then
    check "external kubeconfig works from a clean environment" bash -c \
      "env -i PATH=/usr/bin:/bin '$BIN/kubectl' --kubeconfig '${HOME_DIR}/kubeconfig-external' get --raw=/version"
    check "bearer-token kubeconfig works" bash -c \
      "env -i PATH=/usr/bin:/bin '$BIN/kubectl' --kubeconfig '${HOME_DIR}/kubeconfig-external-token' get --raw=/version"
  else
    # The exported kubeconfigs point at the simulated proxy, which does not
    # resolve here; the Railway check further down asserts their contents.
    printf 'SKIP  external and bearer-token kubeconfig round trips (they point at the simulated Railway proxy)\n'
  fi

  # The mirror must hold the PATCHED build, not the v0.6.2 release. Two
  # fingerprints only the patched tree produces: a pseudo-version past the tag,
  # and gqlparser, which the patch's not_found.go is the sole reason to depend
  # on.
  local tfp="${PLUGIN_DIR}/terraform-provider-railway_v${TERRAFORM_PROVIDER_VERSION}"
  check "terraform mirror binary present" test -x "$tfp"
  if command -v go >/dev/null 2>&1; then
    check "terraform mirror is the PATCHED build (gqlparser dep)" bash -c \
      "go version -m '$tfp' | grep -q 'dep.*github.com/vektah/gqlparser'"
    # A tree with the patch committed on top of the tag reports either a
    # pseudo-version (vX.Y.Z-0.<timestamp>-<sha>) or "(devel)", never the bare
    # release version. Assert positively so an empty `go version -m` cannot pass.
    check "terraform mirror module version is (devel) or a pseudo-version, not the bare tag" bash -c \
      "go version -m '$tfp' | grep -qE 'mod\\s+github.com/terraform-community-providers/terraform-provider-railway\\s+(\\(devel\\)|v[0-9.]+-0\\.[0-9]{14}-[0-9a-f]+)'"
  fi
  check "terraform resolves the mirror (offline install)" bash -c \
    "d=\$(mktemp -d); printf 'terraform {\n required_providers {\n railway = {\n source = \"terraform-community-providers/railway\"\n version = \"${TERRAFORM_PROVIDER_VERSION}\"\n }\n }\n}\n' > \$d/main.tf; \
     cd \$d && TF_CLI_CONFIG_FILE='${NATIVE_WORK}/terraformrc.hcl' '$BIN/terraform' init -no-color -input=false >/dev/null; rc=\$?; rm -rf \$d; exit \$rc"
  # The DigitalOcean Terraform provider in the same mirror: unpatched, built at
  # its tag, so `go version -m` must report the bare tag as the module version
  # (Go stamps the main module's version from a clean checkout at a tag).
  local tfdo="${PLUGIN_DIR_DIGITALOCEAN}/terraform-provider-digitalocean_v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" tfdo_ver_re
  tfdo_ver_re="$(printf '%s' "${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" | sed 's/\./\\./g')"
  check "terraform mirror holds terraform-provider-digitalocean v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION} (digitalocean/digitalocean)" test -x "$tfdo"
  if command -v go >/dev/null 2>&1; then
    # A build from a clean clone of the tag stamps either the tag itself or
    # "(devel)" (Go stamps a version only when the VCS state is embedded, which
    # a shallow clone under another checkout does not get); both are the tag's
    # tree, the commit having been asserted at clone time. Positive assertion,
    # like the Railway one above: an empty `go version -m` cannot pass.
    check "terraform-provider-digitalocean mirror binary reports mod github.com/digitalocean/terraform-provider-digitalocean at v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION} or (devel)" bash -c \
      "go version -m '$tfdo' | grep -qE 'mod\\s+github.com/digitalocean/terraform-provider-digitalocean\\s+(\\(devel\\)|v${tfdo_ver_re})(\\s|\$)'"
  fi
  check "terraform resolves the digitalocean/digitalocean mirror (offline install)" bash -c \
    "d=\$(mktemp -d); printf 'terraform {\n required_providers {\n digitalocean = {\n source = \"digitalocean/digitalocean\"\n version = \"${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}\"\n }\n }\n}\n' > \$d/main.tf; \
     cd \$d && TF_CLI_CONFIG_FILE='${NATIVE_WORK}/terraformrc.hcl' '$BIN/terraform' init -no-color -input=false >/dev/null; rc=\$?; rm -rf \$d; exit \$rc"

  # B3: Secrets are encrypted at rest, audited, and admin credentials are short.
  local probe=b3-probe
  kp() { "$BIN/kubectl" --kubeconfig "$KC" -n default "$@"; }
  kp delete secret "$probe" --ignore-not-found >/dev/null 2>&1 || true
  check "secrets are encrypted at rest (secretbox) in etcd" bash -c "$(declare -f kp ectl); BIN='$BIN' KC='$KC'
    kp create secret generic '$probe' --from-literal=k=v >/dev/null 2>&1 || exit 1
    v=\$(ectl get /registry/secrets/default/$probe --print-value-only | head -c 24)
    case \"\$v\" in k8s:enc:secretbox:v1:*) exit 0;; *) echo \"stored as: \$v\" >&2; exit 1;; esac"
  check "encryption key fingerprint stamped in the state root" bash -c "grep -qE '^[0-9a-f]{16}\$' '${CP_STATE_DIR}/ENCRYPTION'"
  check "audit log records the secret write at Metadata level without a body" bash -c "
    f='${CP_AUDIT_LOG_PATH}'; test -s \"\$f\" || exit 1
    l=\$(grep '\"name\":\"$probe\"' \"\$f\" | grep '\"verb\":\"create\"'); [ -n \"\$l\" ] || exit 1
    printf '%s' \"\$l\" | grep -q '\"level\":\"Metadata\"' && ! printf '%s' \"\$l\" | grep -q requestObject"
  # The exported admin cert must not outlive the policy (same predicate the supervisor uses).
  check "exported admin certificate does not outlive CP_CLIENT_CERT_DAYS (${CP_CLIENT_CERT_DAYS})" bash -c \
    "! openssl x509 -checkend $(( CP_CLIENT_CERT_DAYS * 86400 + 60 )) -noout -in '${CP_STATE_DIR}/pki/admin.crt'"
  check "in-container identity (control-plane-internal) is separate from the exported admin cert" bash -c \
    "openssl x509 -subject -noout -in '${CP_STATE_DIR}/pki/admin-internal.crt' | grep -q control-plane-internal && openssl x509 -subject -noout -in '${CP_STATE_DIR}/pki/admin.crt' | grep -q control-plane-admin"
  # TLS floor: positive control first (1.2 works), then the refusal.
  check "TLS 1.2 accepted and TLS 1.1 refused by the API server" bash -c \
    "curl -sk --tlsv1.2 --tls-max 1.2 -o /dev/null https://127.0.0.1:${CP_APISERVER_PORT}/ && ! curl -sk --tls-max 1.1 -o /dev/null https://127.0.0.1:${CP_APISERVER_PORT}/"
  kp delete secret "$probe" --ignore-not-found >/dev/null 2>&1 || true

  # B4: each provider token must be in no component's environment, on no
  # command line and in no log, and the Secret made from it must hold exactly
  # the JSON the provider expects (token_checks, top level). RAILWAY_TOKEN
  # first, then DIGITALOCEAN_TOKEN (Phase 3 item 2), both handled by the same
  # supervisor path, so both get the same assertions.
  local ns="${CP_CROSSPLANE_NAMESPACE:-crossplane-system}"
  token_checks RAILWAY_TOKEN railway-creds providerconfig.railway.crossplane.io railway.m.crossplane.io "$ns"
  token_checks DIGITALOCEAN_TOKEN digitalocean-creds providerconfig.digitalocean.crossplane.io digitalocean.m.crossplane.io "$ns"

  # B5: quota on etcd, snapshots on the volume, GOMEMLIMIT on every Go process.
  check "etcd runs with --quota-backend-bytes ${CP_ETCD_QUOTA_BYTES}" bash -c '
    p=$(pgrep -f "^$1/bin/etcd " | head -1); [ -n "$p" ] || exit 1
    tr "\0" "\n" < "/proc/$p/cmdline" | grep -A1 -x -- --quota-backend-bytes | grep -qx "$2"' _ "${NATIVE_WORK}" "${CP_ETCD_QUOTA_BYTES}"
  check "etcd has no alarm raised" bash -c "$(declare -f ectl); BIN='$BIN'"'
    out=$(ectl alarm list) || exit 1; [ -z "$out" ]'
  if [ -n "${CP_MEMORY_LIMIT_BYTES:-}" ]; then
    # Same table as gomemlimit_share in the supervisor (every name in
    # CP_FUNCTIONS gets 3, by membership in the list); the sum must stay under
    # the limit. Names are binaries under $BIN: `provider` is this repo's
    # provider-upjet-railway, the supervisor's component of that name.
    check "GOMEMLIMIT on every Go component is its share of CP_MEMORY_LIMIT_BYTES (sum under the limit)" bash -c '
      limit=$2; sum=0; fns=""
      for n in $3; do fns="$fns $n=3"; done
      for spec in kube-apiserver=28 etcd=12 provider=10 kube-controller-manager=7 crossplane=9 provider-upjet-digitalocean=10 provider-kubernetes=6 provider-helm=6 $fns; do
        n=${spec%=*}; pct=${spec#*=}
        p=$(pgrep -f "^$1/bin/$n " | head -1); [ -n "$p" ] || { echo "no $n" >&2; exit 1; }
        want="GOMEMLIMIT=$(( limit * pct / 100 / 1048576 ))MiB"
        tr "\0" "\n" < "/proc/$p/environ" | grep -qx "$want" || { echo "$n lacks $want" >&2; exit 1; }
        sum=$(( sum + limit * pct / 100 ))
      done
      [ "$sum" -lt "$limit" ]' _ "${NATIVE_WORK}" "${CP_MEMORY_LIMIT_BYTES}" "$(functions_list)"
  else
    printf 'SKIP  GOMEMLIMIT check (CP_MEMORY_LIMIT_BYTES empty: cgroup detection mode)\n'
  fi
  local snapdir="${CP_STATE_DIR}/snapshots"
  check "a snapshot exists under state/snapshots in a 0700 directory, mode 0600" bash -c '
    f=$(ls -1 "$1"/etcd-*.db 2>/dev/null | sort | tail -1); [ -n "$f" ] || exit 1
    [ "$(stat -c %a "$1")" = 700 ] && [ "$(stat -c %a "$f")" = 600 ]' _ "${snapdir}"
  # The pass runs in the background and SIGUSR1 is rate-limited to one a
  # minute, so a verify run straight after a boot or another verify waits.
  check "SIGUSR1 to the supervisor produces a new snapshot that etcdutl can read" bash -c "$(declare -f sup_pid)"'
    sup=$(sup_pid); [ -n "$sup" ] || exit 1
    last=$(ls -1 "$1"/etcd-*.db 2>/dev/null | sort | tail -1)
    for i in $(seq 1 90); do
      kill -USR1 "$sup" || exit 1
      sleep 2
      new=$(ls -1 "$1"/etcd-*.db 2>/dev/null | sort | tail -1)
      [ -n "$new" ] && [ "$new" != "$last" ] && [ ! -e "$new.part" ] && break
    done
    [ -n "$new" ] && [ "$new" != "$last" ] || { echo "no new snapshot" >&2; exit 1; }
    "$2" snapshot status "$new" -w table | grep -q -i revision' _ "${snapdir}" "$BIN/etcdutl"
  check "snapshots are pruned to CP_ETCD_SNAPSHOT_KEEP (${CP_ETCD_SNAPSHOT_KEEP})" bash -c '
    [ "$(ls -1 "$1"/etcd-*.db | wc -l)" -le "$2" ]' _ "${snapdir}" "${CP_ETCD_SNAPSHOT_KEEP}"

  # etcd client authentication (the B3 leftover): both loopback listeners take
  # TLS only, demand a client certificate, and trust only the etcd CA. The
  # refusals are asserted by cause (curl's TLS alert text), never by a timeout,
  # and each port gets a positive control with the supervisor's identity first.
  local pki="${CP_STATE_DIR}/pki"
  tls_refused() {   # tls_refused URL [curl identity flags...]: a TLS-level refusal, not a timeout
    local url="$1"; shift
    local err; err="$(curl -sS --http1.1 --max-time 5 --cacert "${pki}/etcd-ca.crt" "$@" "$url" 2>&1 >/dev/null)" && return 1
    printf '%s' "$err" | grep -qiE 'alert|handshake|certificate' && ! printf '%s' "$err" | grep -qi 'timed out'
  }
  plaintext_dropped() {   # a TLS-only listener closes a plaintext request without any HTTP reply (curl 52/56), never a timeout (28)
    local code rc; code="$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' "$1")"; rc=$?
    [ "$code" = "000" ] && { [ "$rc" -eq 52 ] || [ "$rc" -eq 56 ]; }
  }
  check "etcd client port serves /health to the supervisor's certificate" bash -c "$(declare -f ectl)"'
    curl -fsS --max-time 5 --cacert "$1/etcd-ca.crt" --cert "$1/etcd-client-supervisor.crt" --key "$1/etcd-client-supervisor.key" \
      "https://127.0.0.1:$2/health" | grep -q "\"health\":\"true\""' _ "$pki" "${CP_ETCD_CLIENT_PORT}"
  check "etcd client port drops a plaintext request without an HTTP reply" bash -c "$(declare -f plaintext_dropped)"'
    plaintext_dropped "http://127.0.0.1:$1/health"' _ "${CP_ETCD_CLIENT_PORT}"
  check "etcd client port refuses a TLS client without a certificate (TLS alert)" bash -c "pki='$pki'; $(declare -f tls_refused)"'
    tls_refused "https://127.0.0.1:$1/health"' _ "${CP_ETCD_CLIENT_PORT}"
  check "etcd client port refuses a certificate from the cluster CA, admin-internal (TLS alert)" bash -c "pki='$pki'; $(declare -f tls_refused)"'
    [ -r "$pki/admin-internal.key" ] && tls_refused "https://127.0.0.1:$1/health" --cert "$pki/admin-internal.crt" --key "$pki/admin-internal.key"' _ "${CP_ETCD_CLIENT_PORT}"
  check "etcd peer port serves /members to the etcd-CA identity and refuses plaintext and certificate-less clients" bash -c "pki='$pki'; $(declare -f tls_refused plaintext_dropped)"'
    curl -fsS --http1.1 --max-time 5 --cacert "$pki/etcd-ca.crt" --cert "$pki/etcd-client-supervisor.crt" --key "$pki/etcd-client-supervisor.key" \
      "https://127.0.0.1:$1/members" | grep -q control-plane || { echo "positive control failed" >&2; exit 1; }
    plaintext_dropped "http://127.0.0.1:$1/members" || { echo "plaintext not dropped" >&2; exit 1; }
    tls_refused "https://127.0.0.1:$1/members"' _ "${CP_ETCD_PEER_PORT}"
  check "etcd member record carries the https peer URL" bash -c "$(declare -f ectl); BIN='$BIN'"'
    ectl member list | grep ", control-plane, " | grep -q ", https://127.0.0.1:$1, "' _ "${CP_ETCD_PEER_PORT}"
  check "etcd server certificate is signed by the etcd CA and not by the cluster CA" bash -c \
    'openssl verify -CAfile "$1/etcd-ca.crt" "$1/etcd-server.crt" >/dev/null 2>&1 && ! openssl verify -CAfile "$1/ca.crt" "$1/etcd-server.crt" >/dev/null 2>&1' _ "$pki"
  check "kube-apiserver reaches etcd over https with its own client certificate" bash -c '
    p=$(pgrep -f "^$1/bin/kube-apiserver " | head -1); [ -n "$p" ] || exit 1
    c=$(tr "\0" "\n" < "/proc/$p/cmdline")
    printf "%s\n" "$c" | grep -A1 -x -- --etcd-servers | grep -q "^https://127.0.0.1:" \
      && printf "%s\n" "$c" | grep -A1 -x -- --etcd-certfile | grep -q etcd-client-apiserver.crt' _ "${NATIVE_WORK}"

  # Railway platform defaults: with the proxy variables set for both up and
  # verify, the proxy hostname must be a SAN of the serving certificate and the
  # exported kubeconfig must point at https://domain:port.
  if [ -n "${railway_sim}" ]; then
    check "serving certificate carries the Railway TCP proxy hostname and the exported kubeconfig points at it" bash -c '
      openssl x509 -noout -ext subjectAltName -in "$1/pki/apiserver.crt" | tr "," "\n" | grep -qxF " DNS:$2" \
        && grep -qxF "    server: https://$2:$3" "$4/kubeconfig-external"' _ "${CP_STATE_DIR}" "${RAILWAY_TCP_PROXY_DOMAIN}" "${RAILWAY_TCP_PROXY_PORT:-}" "${HOME_DIR}"
  fi

  # Owner-reference cascading deletion is the garbage collector's job, and the
  # garbage collector lives in kube-controller-manager. Prove it actually runs.
  check "garbage collector collects orphaned children" bash -c "$(declare -f gc_probe wait_until); \
    KUBECTL='$BIN/kubectl' KC='$KC' gc_probe"

  # Phase 3: composition functions as supervised processes. Each function is a
  # gRPC server on loopback behind mTLS: its serving certificate is issued by
  # the supervisor under Crossplane's root CA (never the cluster CA), Crossplane
  # dials it with the client identity from crossplane-tls-client, and a paused
  # FunctionRevision with a hand-written status points the pipeline at the
  # loopback endpoint. Function servers enforce ALPN h2, so every TLS probe
  # offers it (mtls_refused, top level); refusals are asserted by the alert
  # text, never by a timeout.
  local run_dir="${CP_RUN_DIR:-${HOME_DIR}/run}" root_ca="${CP_RUN_DIR:-${HOME_DIR}/run}/tls/root-ca/tls.crt"
  local fn port idx=0
  [ -n "$(functions_list)" ] || printf 'SKIP  composition function checks and the functions-spike round trip (CP_FUNCTIONS set empty: functions disabled)\n'
  # The supervisor signs the function certificates with Crossplane's root CA
  # key and then removes its copy of the key from the run directory; only the
  # certificate (the trust anchor the probes below use) may remain on disk.
  [ -z "$(functions_list)" ] || check "Crossplane root CA private key removed after signing (run/tls/root-ca/tls.key absent, tls.crt present)" bash -c \
    'test ! -e "$1/tls/root-ca/tls.key" && test -s "$1/tls/root-ca/tls.crt"' _ "$run_dir"
  for fn in $(functions_list); do
    port="$(function_port "$idx")"; idx=$((idx+1))
    check "${fn} runs from \$BIN with --address 127.0.0.1:${port}" bash -c '
      p=$(pgrep -f "^$1/bin/$2 " | head -1); [ -n "$p" ] || exit 1
      c=$(tr "\0" "\n" < "/proc/$p/cmdline")
      printf "%s\n" "$c" | grep -qx -- "--address=127.0.0.1:$3" \
        || printf "%s\n" "$c" | grep -A1 -x -- --address | grep -qx "127.0.0.1:$3"' _ "${NATIVE_WORK}" "$fn" "$port"
    check "${fn} serving certificate verifies against Crossplane's root CA, not the cluster CA, and names IP 127.0.0.1" bash -c '
      c="$1/tls/functions/$2/tls.crt"; test -s "$c" || exit 1
      openssl verify -CAfile "$3" "$c" >/dev/null 2>&1 \
        && ! openssl verify -CAfile "$4/ca.crt" "$c" >/dev/null 2>&1 \
        && openssl x509 -noout -ext subjectAltName -in "$c" | grep -q "IP Address:127.0.0.1"' _ "$run_dir" "$fn" "$root_ca" "$pki"
    # TLS 1.3 reports "Verify return code: 0 (ok)" before the server has seen
    # the client certificate, so the chain check alone would pass without one;
    # with -ign_eof the refusal then shows as a post-handshake alert. Required:
    # the chain verifies, ALPN settled on h2, no alert arrived, and the server
    # sent its HTTP/2 SETTINGS frame (type 0x04 on stream 0), which only
    # happens once mTLS completed.
    check "${fn} completes an mTLS handshake (ALPN h2, no alert) with Crossplane's own client identity and answers with an HTTP/2 SETTINGS frame" bash -c '
      f=$(mktemp); timeout 5 openssl s_client -alpn h2 -connect "127.0.0.1:$3" -CAfile "$2" -cert "$1/tls/client/tls.crt" -key "$1/tls/client/tls.key" -ign_eof </dev/null >"$f" 2>&1
      grep -aq "Verify return code: 0 (ok)" "$f" && grep -aq "ALPN protocol: h2" "$f" && ! grep -aq "SSL alert number" "$f" \
        && od -An -tx1 "$f" | tr -d " \n" | grep -qE "0000[0-9a-f]{2}0400000000"; rc=$?
      rm -f "$f"; exit $rc' _ "$run_dir" "$root_ca" "$port"
    check "${fn} refuses a TLS client without a certificate (TLS alert)" bash -c "root_ca='$root_ca'; $(declare -f mtls_refused)"'
      mtls_refused "127.0.0.1:$1"' _ "$port"
    check "${fn} refuses a client certificate from the cluster CA, admin-internal (TLS alert)" bash -c "root_ca='$root_ca'; $(declare -f mtls_refused)"'
      [ -r "$2/admin-internal.key" ] && mtls_refused "127.0.0.1:$1" -cert "$2/admin-internal.crt" -key "$2/admin-internal.key"' _ "$port" "$pki"
    # function-sdk-go starts a metrics server on ":8080", all interfaces, and
    # ignores a failed bind. Crossplane core starts first and owns 8080, so the
    # function must end up listening on its loopback gRPC port and nothing else.
    check "${fn} listens on loopback only (its SDK metrics bind on :8080 lost to Crossplane core)" bash -c '
      p=$(pgrep -f "^$1/bin/$2 " | head -1); [ -n "$p" ] || exit 1
      l=$(netstat -ltnp 2>/dev/null | awk -v pid="$p/" "\$NF ~ \"^\" pid {print \$4}"); [ -n "$l" ] || exit 1
      ! printf "%s\n" "$l" | grep -qvE "^(127\.0\.0\.1|::1):"' _ "${NATIVE_WORK}" "$fn"
    check "Function/${fn} exists" "${k[@]}" get function.pkg.crossplane.io "$fn"
    check "FunctionRevision/${fn}-local is Active, paused, endpoint 127.0.0.1:${port}, capability composition" bash -c '
      set -- $("$1" --kubeconfig "$2" get functionrevision.pkg.crossplane.io "$3-local" \
        -o go-template="{{.spec.desiredState}} {{index .metadata.annotations \"crossplane.io/paused\"}} {{.status.endpoint}} {{range .status.capabilities}}{{.}},{{end}}") "$4" || exit 1
      [ "$1" = Active ] && [ "$2" = true ] && [ "$3" = "127.0.0.1:$5" ] && case ",$4" in *,composition,*) exit 0;; esac; exit 1' \
      _ "$BIN/kubectl" "$KC" "$fn" "$port"
    # Both registration objects are the supervisor's, and say so, so a reader
    # of the cluster can tell them from a package the package manager installed.
    check "Function/${fn} and FunctionRevision/${fn}-local carry app.kubernetes.io/managed-by=control-plane-supervisor" bash -c '
      "$1" --kubeconfig "$2" get "function.pkg.crossplane.io/$3" "functionrevision.pkg.crossplane.io/$3-local" \
        -o go-template="{{range .items}}{{index .metadata.labels \"app.kubernetes.io/managed-by\"}}{{\"\n\"}}{{end}}" \
        | grep -cx control-plane-supervisor | grep -qx 2' _ "$BIN/kubectl" "$KC" "$fn"
  done
  [ -z "$(functions_list)" ] || functions_probe
  # Phase 3 item 2: the plane's own KubernetesCluster API, whose Composition
  # runs through the same two functions, so it is skipped with them.
  if [ -n "$(functions_list)" ]; then
    kubernetescluster_probe
  else
    printf 'SKIP  kubernetescluster round trip (CP_FUNCTIONS set empty: the Composition pipeline needs the functions)\n'
  fi
  # Phase 3 item 3: the plane's own Workload API, proven onto the plane itself
  # through ProviderConfig local; the same pipeline shape, skipped with the
  # functions as well.
  if [ -n "$(functions_list)" ]; then
    workload_probe
  else
    printf 'SKIP  workload round trip (CP_FUNCTIONS set empty: the Composition pipeline needs the functions)\n'
  fi

  say "cluster contents"
  "${k[@]}" get crd -o name | wc -l | xargs printf 'CRDs: %s\n'
  "${k[@]}" get providerconfig.railway.crossplane.io 2>&1 | head -3 || true
  "${k[@]}" get providerconfig.digitalocean.crossplane.io 2>&1 | head -3 || true
  "${k[@]}" get functionrevision.pkg.crossplane.io 2>&1 | head -4 || true
  "${k[@]}" get kubernetesclusters.platform.railway.crossplane.io -A 2>&1 | head -3 || true
  "${k[@]}" get workloads.platform.railway.crossplane.io -A 2>&1 | head -3 || true

  [ "$fails" -eq 0 ] || { echo "$fails check(s) failed" >&2; return 1; }
  say "all checks passed"
}

down() {
  # Kill anything still holding this work directory. A half-dead control plane
  # keeps port 6443/etcd bound and the next `up` fails with "address in use".
  local pids
  pids="$(pgrep -f "${NATIVE_WORK}/bin/" 2>/dev/null | tr '\n' ' ' || true)"
  [ -n "${pids// /}" ] || { say "nothing running"; return 0; }
  say "stopping: ${pids}"
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null || true
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -f "${NATIVE_WORK}/bin/" >/dev/null 2>&1 || break
    sleep 1
  done
  pids="$(pgrep -f "${NATIVE_WORK}/bin/" 2>/dev/null | tr '\n' ' ' || true)"
  # shellcheck disable=SC2086
  [ -z "${pids// /}" ] || kill -KILL $pids 2>/dev/null || true
  say "stopped"
}

clean() {
  down
  rm -rf "${HOME_DIR}" "${NATIVE_WORK}/state" "${NATIVE_WORK}/etcd"
  say "removed ${HOME_DIR} and ${NATIVE_WORK}/state (binaries in ${BIN} kept)"
}

case "${1:-up}" in
  build)  build ;;
  up)     up ;;
  verify) verify ;;
  down)   down ;;
  clean)  clean ;;
  *) echo "usage: $0 {build|up|verify|down|clean}" >&2; exit 1 ;;
esac
