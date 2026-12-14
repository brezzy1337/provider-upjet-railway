# syntax=docker/dockerfile:1
# ==============================================================================
# Nodeless Crossplane control plane: etcd + kube-apiserver + Crossplane core +
# composition functions + provider-upjet-railway + provider-upjet-digitalocean +
# provider-kubernetes + provider-helm, supervised in one container, plus the
# admin dashboard (hack/admin-dashboard.sh regenerated on a timer and served by
# cmd/dashboard on the container's loopback, or with Basic auth on the opt-in
# public listener when CONTROL_PLANE_DASHBOARD_PUBLIC is on and a Railway domain targets
# CONTROL_PLANE_DASHBOARD_PUBLIC_PORT).
#
# FULLY SELF-CONTAINED. The build context is nothing but this git tree, and
# every binary is compiled or fetched inside the image, so Railway (or any
# builder) can build straight from the GitHub repo with no `make` step first.
# This is deliberately unlike cluster/images/provider-upjet-railway/Dockerfile,
# which ADDs a binary the Makefile must cross-compile beforehand.
#
# Build from the REPOSITORY ROOT:
#   docker build -f cluster/images/control-plane/Dockerfile -t provider-upjet-railway-control-plane:dev .
#
# No BuildKit cache mounts and no VOLUME instruction: Railway's Dockerfile
# validator rejects both. Why, and what it costs, is in
# docs/architecture/control-plane-image.md.
# ==============================================================================

# 1.27.4: provider-kubernetes declares `go 1.27.1` and provider-helm `go 1.27.2`
# in their go.mod, and GOTOOLCHAIN=local refuses to download a newer toolchain.
# Everything else built here (this repo at go 1.26.7, the functions at 1.26.11,
# provider-upjet-digitalocean at 1.24.7) compiles with 1.27 as well.
ARG GO_VERSION=1.27.4
ARG ALPINE_VERSION=3.23.4

# Pins. Keep in sync with hack/native-cluster.sh and the repo Makefile.
ARG KUBERNETES_VERSION=v1.35.8
ARG ETCD_VERSION=v3.6.14
ARG CROSSPLANE_VERSION=2.2.1
ARG FUNCTION_GO_TEMPLATING_VERSION=0.13.3
ARG FUNCTION_AUTO_READY_VERSION=0.7.4
# The commits the two function tags resolved to on 2026-11-26. A tag is
# mutable, the commit is not: functions-build fails loudly if a tag moves.
# The three provider tags and the DigitalOcean Terraform provider tag below
# carry the same kind of pin (resolved 2026-11-28). crossplane-build and
# tfprovider-build (the Railway Terraform provider) still clone by tag alone;
# that gap is listed as open in the docs.
ARG FUNCTION_GO_TEMPLATING_COMMIT=451e2a21fafc5ae7de2031bc3050cc11e1e51f31
ARG FUNCTION_AUTO_READY_COMMIT=8dc4b24c1e8994560f89119bda550330ed1fb37a
# Providers supervised beside this repo's own (Phase 3 item 2), built from
# source like the functions. The binary names are the supervisor's component
# names.
ARG PROVIDER_UPJET_DIGITALOCEAN_VERSION=1.0.2
ARG PROVIDER_UPJET_DIGITALOCEAN_COMMIT=ff673404848686edc60e45f81c90cd7c09dd08ae
ARG PROVIDER_KUBERNETES_VERSION=1.4.1
ARG PROVIDER_KUBERNETES_COMMIT=9a27a441d3f87c1fc183876c8b40ebfd3a2f027c
ARG PROVIDER_HELM_VERSION=1.5.0
ARG PROVIDER_HELM_COMMIT=3b8e155b2ab0919c6e2210e242e3bc3c71534ce9
# The Terraform provider provider-upjet-digitalocean drives through the
# Terraform CLI, in the same mirror as the Railway one. Unpatched: built from
# the tag as released.
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE=digitalocean/digitalocean
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION=2.79.0
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT=c33ca4f30ae9052d3c89df7aae723004f0464934
ARG TERRAFORM_VERSION=1.5.7
ARG TERRAFORM_PROVIDER_SOURCE=terraform-community-providers/railway
ARG TERRAFORM_PROVIDER_VERSION=0.6.2
ARG TERRAFORM_PROVIDER_REPO=https://github.com/terraform-community-providers/terraform-provider-railway
ARG TERRAFORM_NATIVE_PROVIDER_BINARY=terraform-provider-railway_v0.6.2

# ==============================================================================
# Stage: fetch -- pinned upstream release artifacts
# ==============================================================================
FROM alpine:${ALPINE_VERSION} AS fetch
ARG TARGETOS
ARG TARGETARCH
ARG KUBERNETES_VERSION
ARG ETCD_VERSION
ARG TERRAFORM_VERSION
RUN apk add --no-cache curl tar unzip
WORKDIR /out
RUN set -eux; \
    curl -fsSLo kube-apiserver          "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${TARGETOS}/${TARGETARCH}/kube-apiserver"; \
    curl -fsSLo kube-controller-manager "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${TARGETOS}/${TARGETARCH}/kube-controller-manager"; \
    curl -fsSLo kubectl                 "https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/${TARGETOS}/${TARGETARCH}/kubectl"; \
    curl -fsSL "https://github.com/etcd-io/etcd/releases/download/${ETCD_VERSION}/etcd-${ETCD_VERSION}-${TARGETOS}-${TARGETARCH}.tar.gz" \
      | tar -xz --strip-components=1 \
          "etcd-${ETCD_VERSION}-${TARGETOS}-${TARGETARCH}/etcd" \
          "etcd-${ETCD_VERSION}-${TARGETOS}-${TARGETARCH}/etcdctl" \
          "etcd-${ETCD_VERSION}-${TARGETOS}-${TARGETARCH}/etcdutl"; \
    curl -fsSLo terraform.zip "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_${TARGETOS}_${TARGETARCH}.zip"; \
    unzip -q terraform.zip && rm terraform.zip; \
    chmod +x /out/*

# ==============================================================================
# Stage: provider-build -- this repository's Crossplane provider, and the
# admin dashboard's loopback web server (cmd/dashboard, standard library only)
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS provider-build
ARG TARGETOS
ARG TARGETARCH
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
WORKDIR /src
# Download modules from the manifests alone, so a source edit reuses that layer.
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/provider ./cmd/provider
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/dashboard ./cmd/dashboard

# ==============================================================================
# Stage: crossplane-build -- Crossplane core from source
#
# Crossplane publishes a container image, not a standalone binary, and its core
# CRDs live only in the source tree (cluster/crds). Building from the tag gives
# us both the `crossplane core start` binary and the CRDs to install at boot.
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS crossplane-build
ARG TARGETOS
ARG TARGETARCH
ARG CROSSPLANE_VERSION
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN apk add --no-cache git
RUN git clone --quiet --depth 1 --branch "v${CROSSPLANE_VERSION}" \
      https://github.com/crossplane/crossplane.git /src
WORKDIR /src
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/crossplane ./cmd/crossplane
RUN mkdir -p /out/crds /out/webhookconfigurations \
    && cp -r /src/cluster/crds/. /out/crds/ \
    && cp -r /src/cluster/webhookconfigurations/. /out/webhookconfigurations/

# ==============================================================================
# Stage: functions-build -- composition functions from source
#
# Composition functions are distributed as xpkg images that Crossplane's
# package manager would run as Deployments. This plane has no nodes, so it
# cannot run them that way; like Crossplane core they are built from their
# tags and run as supervised processes (control-plane.sh, start_functions),
# registered by hand with a paused Function + FunctionRevision. Each is a
# plain `go build` at the root of its module.
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS functions-build
ARG TARGETOS
ARG TARGETARCH
ARG FUNCTION_GO_TEMPLATING_VERSION
ARG FUNCTION_AUTO_READY_VERSION
ARG FUNCTION_GO_TEMPLATING_COMMIT
ARG FUNCTION_AUTO_READY_COMMIT
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN apk add --no-cache git
# Clone by tag, then assert the commit: a tag is mutable, the commit is not,
# so a tag that was moved (upstream or by an attacker) fails the build here
# instead of shipping whatever it points at now.
RUN git clone --quiet --depth 1 --branch "v${FUNCTION_GO_TEMPLATING_VERSION}" \
      https://github.com/crossplane-contrib/function-go-templating.git /src/function-go-templating \
    && test "$(git -C /src/function-go-templating rev-parse HEAD)" = "${FUNCTION_GO_TEMPLATING_COMMIT}" \
    && git clone --quiet --depth 1 --branch "v${FUNCTION_AUTO_READY_VERSION}" \
      https://github.com/crossplane-contrib/function-auto-ready.git /src/function-auto-ready \
    && test "$(git -C /src/function-auto-ready rev-parse HEAD)" = "${FUNCTION_AUTO_READY_COMMIT}"
WORKDIR /src/function-go-templating
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/function-go-templating .
WORKDIR /src/function-auto-ready
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/function-auto-ready .

# ==============================================================================
# Stage: providers-build -- the other Crossplane providers, from source
#
# Like the functions, providers are distributed as xpkg images for the package
# manager to run as Deployments, which a nodeless plane cannot do. Each is
# built from its tag (commit asserted) and run as a supervised process; its
# CRDs are taken from package/crds in the same tree, for the supervisor to
# apply at boot beside this repo's own. Each builds with `go build
# ./cmd/provider` at its root, and the output name is the supervisor's
# component name for it.
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS providers-build
ARG TARGETOS
ARG TARGETARCH
ARG PROVIDER_UPJET_DIGITALOCEAN_VERSION
ARG PROVIDER_UPJET_DIGITALOCEAN_COMMIT
ARG PROVIDER_KUBERNETES_VERSION
ARG PROVIDER_KUBERNETES_COMMIT
ARG PROVIDER_HELM_VERSION
ARG PROVIDER_HELM_COMMIT
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN apk add --no-cache git
# Clone by tag, assert the commit (see functions-build for why).
RUN git clone --quiet --depth 1 --branch "v${PROVIDER_UPJET_DIGITALOCEAN_VERSION}" \
      https://github.com/crossplane-contrib/provider-upjet-digitalocean.git /src/provider-upjet-digitalocean \
    && test "$(git -C /src/provider-upjet-digitalocean rev-parse HEAD)" = "${PROVIDER_UPJET_DIGITALOCEAN_COMMIT}" \
    && git clone --quiet --depth 1 --branch "v${PROVIDER_KUBERNETES_VERSION}" \
      https://github.com/crossplane-contrib/provider-kubernetes.git /src/provider-kubernetes \
    && test "$(git -C /src/provider-kubernetes rev-parse HEAD)" = "${PROVIDER_KUBERNETES_COMMIT}" \
    && git clone --quiet --depth 1 --branch "v${PROVIDER_HELM_VERSION}" \
      https://github.com/crossplane-contrib/provider-helm.git /src/provider-helm \
    && test "$(git -C /src/provider-helm rev-parse HEAD)" = "${PROVIDER_HELM_COMMIT}"
WORKDIR /src/provider-upjet-digitalocean
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/bin/provider-upjet-digitalocean ./cmd/provider \
    && mkdir -p /out/crds/digitalocean && cp package/crds/*.yaml /out/crds/digitalocean/
WORKDIR /src/provider-kubernetes
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/bin/provider-kubernetes ./cmd/provider \
    && mkdir -p /out/crds/kubernetes && cp package/crds/*.yaml /out/crds/kubernetes/
WORKDIR /src/provider-helm
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -o /out/bin/provider-helm ./cmd/provider \
    && mkdir -p /out/crds/helm && cp package/crds/*.yaml /out/crds/helm/

# ==============================================================================
# Stage: tfprovider-build -- patched terraform-provider-railway
#
# Upstream PR #93 (remove resources from state on not-found) is still open; the
# v0.6.3 release (2026-10-19) also lacks it, so every published binary breaks
# Upjet's observe on first reconcile and after delete. Build from the tag with our
# patch applied instead of downloading the release.
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS tfprovider-build
ARG TARGETOS
ARG TARGETARCH
ARG TERRAFORM_PROVIDER_REPO
ARG TERRAFORM_PROVIDER_VERSION
ARG TERRAFORM_NATIVE_PROVIDER_BINARY
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN apk add --no-cache git
RUN git clone --quiet --branch "v${TERRAFORM_PROVIDER_VERSION}" \
      "${TERRAFORM_PROVIDER_REPO}" /src
WORKDIR /src
COPY hack/upstream/*.patch /patches/
RUN git -c user.email=build@local -c user.name=build am /patches/*.patch \
    && git --no-pager log --oneline -1 \
    && test -f internal/provider/not_found.go   # fails loudly if the patch stopped applying
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -o "/out/${TERRAFORM_NATIVE_PROVIDER_BINARY}" .
# Assert we shipped the patched build, not the v0.6.2 release: gqlparser is a
# dependency only the patch introduces, and the module version is past the tag.
RUN go version -m "/out/${TERRAFORM_NATIVE_PROVIDER_BINARY}" \
      | tee /dev/stderr | grep -q "github.com/vektah/gqlparser"

# ==============================================================================
# Stage: tfprovider-digitalocean-build -- terraform-provider-digitalocean
#
# The Terraform provider behind provider-upjet-digitalocean. No patch here:
# the release is built from its tag, with the commit asserted. Built rather
# than downloaded so the mirror holds one kind of artifact and the build does
# not depend on a release asset staying published.
# ==============================================================================
FROM golang:${GO_VERSION}-alpine AS tfprovider-digitalocean-build
ARG TARGETOS
ARG TARGETARCH
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN apk add --no-cache git
RUN git clone --quiet --depth 1 --branch "v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" \
      https://github.com/digitalocean/terraform-provider-digitalocean.git /src \
    && test "$(git -C /src rev-parse HEAD)" = "${TERRAFORM_PROVIDER_DIGITALOCEAN_COMMIT}"
WORKDIR /src
RUN GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -o "/out/terraform-provider-digitalocean_v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" .
# Assert positively that the binary is this module (an empty `go version -m`
# cannot pass), mirroring the check on the Railway stage.
RUN go version -m "/out/terraform-provider-digitalocean_v${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}" \
      | tee /dev/stderr | grep -qE "mod[[:space:]]+github.com/digitalocean/terraform-provider-digitalocean"

# ==============================================================================
# Runtime
# ==============================================================================
FROM alpine:${ALPINE_VERSION}
ARG TARGETOS
ARG TARGETARCH
ARG TERRAFORM_VERSION
ARG TERRAFORM_PROVIDER_SOURCE
ARG TERRAFORM_PROVIDER_VERSION
ARG TERRAFORM_NATIVE_PROVIDER_BINARY
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE
ARG TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION

# bash: the supervisor uses arrays and process substitution.
# openssl: PKI bootstrap. curl: readiness probes. iproute2: address discovery.
# coreutils: GNU base64/hostname semantics the supervisor relies on, and GNU
# timeout (-k, own process group) for the deadline on one admin dashboard run
# (CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT).
# su-exec: start as root to own the volume, then drop to CONTROL_PLANE_RUN_UID (see
# control-plane.sh, Step -2).
# jq: the admin dashboard script (admin-dashboard.sh) needs it; the supervisor
# itself does not, and runs without the dashboard when jq is absent. The
# version is whatever the pinned Alpine release ships.
RUN apk add --no-cache bash ca-certificates curl openssl iproute2 coreutils tzdata su-exec jq

ENV USER_ID=65532

# ---- Terraform environment (same layout as the provider image) --------------
ENV PLUGIN_DIR=/terraform/provider-mirror/registry.terraform.io/${TERRAFORM_PROVIDER_SOURCE}/${TERRAFORM_PROVIDER_VERSION}/${TARGETOS}_${TARGETARCH}
ENV TF_CLI_CONFIG_FILE=/terraform/.terraformrc
ENV TF_FORK=0
ENV TERRAFORM_VERSION=${TERRAFORM_VERSION}
ENV TERRAFORM_PROVIDER_SOURCE=${TERRAFORM_PROVIDER_SOURCE}
ENV TERRAFORM_PROVIDER_VERSION=${TERRAFORM_PROVIDER_VERSION}
ENV TERRAFORM_NATIVE_PROVIDER_PATH=${PLUGIN_DIR}/${TERRAFORM_NATIVE_PROVIDER_BINARY}
# The DigitalOcean Terraform provider shares the mirror: terraformrc.hcl
# includes "*/*", so every <namespace>/<type> under the mirror resolves offline.
ENV PLUGIN_DIR_DIGITALOCEAN=/terraform/provider-mirror/registry.terraform.io/${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE}/${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}/${TARGETOS}_${TARGETARCH}
ENV TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE=${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE}
ENV TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION=${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}

COPY cluster/images/provider-upjet-railway/terraformrc.hcl ${TF_CLI_CONFIG_FILE}
COPY --from=tfprovider-build              /out/ ${PLUGIN_DIR}/
COPY --from=tfprovider-digitalocean-build /out/ ${PLUGIN_DIR_DIGITALOCEAN}/

# ---- binaries ---------------------------------------------------------------
# Composition functions land beside the rest as function-go-templating and
# function-auto-ready: the supervisor finds each CONTROL_PLANE_FUNCTIONS entry by name
# under CONTROL_PLANE_BIN_DIR. The other providers land the same way, as
# provider-upjet-digitalocean, provider-kubernetes and provider-helm.
COPY --from=fetch             /out/           /usr/local/bin/
COPY --from=crossplane-build  /out/crossplane /usr/local/bin/crossplane
COPY --from=provider-build    /out/provider   /usr/local/bin/provider
COPY --from=functions-build   /out/           /usr/local/bin/
COPY --from=providers-build   /out/bin/       /usr/local/bin/
COPY cluster/images/control-plane/control-plane.sh /usr/local/bin/control-plane.sh
# The admin dashboard (control-plane.sh, start_dashboard): the web server and
# the script that writes the page it serves. The supervisor finds them as
# CONTROL_PLANE_BIN_DIR/dashboard and CONTROL_PLANE_BIN_DIR/admin-dashboard.sh.
COPY --from=provider-build    /out/dashboard  /usr/local/bin/dashboard
COPY hack/admin-dashboard.sh                  /usr/local/bin/admin-dashboard.sh

# ---- CRDs to install at boot ------------------------------------------------
ENV CONTROL_PLANE_HOME=/var/lib/control-plane
COPY package/crds/                             ${CONTROL_PLANE_HOME}/crds/railway/
COPY --from=crossplane-build /out/crds/                 ${CONTROL_PLANE_HOME}/crds/crossplane/
COPY --from=crossplane-build /out/webhookconfigurations/ ${CONTROL_PLANE_HOME}/crds/webhookconfigurations/
COPY --from=providers-build  /out/crds/digitalocean/    ${CONTROL_PLANE_HOME}/crds/digitalocean/
COPY --from=providers-build  /out/crds/kubernetes/      ${CONTROL_PLANE_HOME}/crds/kubernetes/
COPY --from=providers-build  /out/crds/helm/            ${CONTROL_PLANE_HOME}/crds/helm/

# ---- the plane's own XRDs and Compositions ----------------------------------
# Applied by the supervisor at boot, after the CRDs (CONTROL_PLANE_COMPOSITIONS_DIR).
COPY cluster/compositions/ ${CONTROL_PLANE_HOME}/compositions/

# ---- the supervisor's own manifests -----------------------------------------
# The applier RBAC, its guard and the one-door admission policy (step 2a) and the admin
# dashboard reader's RBAC (step 12), applied by the supervisor at boot
# (CONTROL_PLANE_MANIFESTS_DIR).
COPY cluster/images/control-plane/manifests/ ${CONTROL_PLANE_HOME}/manifests/

# ---- writable state ---------------------------------------------------------
# CONTROL_PLANE_STATE_DIR is the one persistent mount: etcd, the PKI (plain
# files under pki/, or the one file pki.sealed with its PKI_KEY stamp when
# CONTROL_PLANE_PKI_KEY is set), and the VERSION, ENCRYPTION and
# ENCRYPTION_SCOPE stamps. The why and the guards are
# documented at CONTROL_PLANE_STATE_DIR in control-plane.sh. Mount the platform
# volume exactly here. CONTROL_PLANE_REQUIRE_PERSISTENT makes a forgotten mount
# fail the boot. Starts as root by design; see Step -2 in control-plane.sh.
ENV CONTROL_PLANE_STATE_DIR=${CONTROL_PLANE_HOME}/state
ENV CONTROL_PLANE_REQUIRE_PERSISTENT=true
ENV CONTROL_PLANE_RUN_UID=${USER_ID}
# B3: the key that encrypts every resource type at rest must come from the
# platform's secret store, and the static admin bearer token is off; client
# certificates only. CONTROL_PLANE_ENCRYPTION_REWRITE is deliberately not set
# here: its default, auto, is the only value an image should carry, and skip
# is a recovery switch an operator sets on the service for one boot
# (control-plane.sh, prepare_encryption).
# The plane's own keys (the CAs, the service account signing key, the serving
# and exported client certificates) are stored on the volume as one encrypted
# and authenticated file, pki.sealed, when the service sets
# CONTROL_PLANE_PKI_KEY: a second key of the same format (openssl rand -base64
# 32), also from the platform's secret store, and never the same value as
# CONTROL_PLANE_ENCRYPTION_KEY. CONTROL_PLANE_PKI_KEY_PREVIOUS names the old
# key for the one boot that rotates it. Neither has an ENV line here: a secret
# is a service variable, never part of an image. CONTROL_PLANE_PKI_UNWRAP is
# not set here either: its default, false, is the only value an image should
# carry, and true is the way back to plain files that an operator sets on the
# service (control-plane.sh, step 0a, prepare_pki_store). Without
# CONTROL_PLANE_PKI_KEY the keys are plain files under CONTROL_PLANE_PKI_DIR
# and the boot says so in one line.
ENV CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=true
ENV CONTROL_PLANE_ADMIN_TOKEN_ENABLED=false
RUN mkdir -p ${CONTROL_PLANE_HOME}/log ${CONTROL_PLANE_HOME}/run ${CONTROL_PLANE_HOME}/cache ${CONTROL_PLANE_HOME}/tf ${CONTROL_PLANE_STATE_DIR} \
    && chmod +x /usr/local/bin/control-plane.sh /usr/local/bin/admin-dashboard.sh \
    && chmod 700 ${CONTROL_PLANE_STATE_DIR} \
    && chown -R ${USER_ID}:${USER_ID} ${CONTROL_PLANE_HOME} /terraform

# Deliberately no USER: control-plane.sh (Step -2) drops to CONTROL_PLANE_RUN_UID itself
# after taking ownership of the volume.

# 6443 kube-apiserver (put a Railway *TCP* proxy in front: HTTP domains
#      terminate TLS at the edge and this API server serves its own TLS).
# 8080 crossplane core metrics, 8081 crossplane core health, 8090 provider metrics.
# The composition functions (CONTROL_PLANE_FUNCTION_PORT_BASE, 9450 and up) listen on
# loopback only, for Crossplane core in this same container; not exposed.
# Neither are the other providers' metrics and health ports (8091-8095 by
# default: provider-upjet-digitalocean metrics, provider-kubernetes metrics and
# health, provider-helm metrics and health), all bound to loopback. The one
# exception is provider-helm's conversion webhook (CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT,
# 9444), which its v1.5.0 binary binds on all interfaces with no way to turn it
# off; nothing routes to it and it is deliberately not exposed (control-plane.sh,
# start_provider_helm).
# The admin dashboard's loopback listener (CONTROL_PLANE_DASHBOARD_PORT, 8096) is
# deliberately not exposed either: it listens on 127.0.0.1 only and is reached
# through a port forward into the container. Its optional public listener
# (CONTROL_PLANE_DASHBOARD_PUBLIC=true, CONTROL_PLANE_DASHBOARD_PUBLIC_PORT 8097) needs no EXPOSE
# line: a Railway domain targets a port inside the container and terminates
# TLS at its edge, which is why that listener serves plain HTTP behind it.
EXPOSE 6443 8080 8081 8090

ENTRYPOINT ["/usr/local/bin/control-plane.sh"]
