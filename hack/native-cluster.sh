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
#   hack/native-cluster.sh selftest # hack/pki-seal-selftest.sh: the pki.sealed
#                                   # format against the supervisor's own
#                                   # functions; no plane, no binaries
#
# Root path (what the image does on Railway): chown .work/native/state to root
# to imitate a platform mount, then
#   sudo -E env PATH="$PATH" hack/native-cluster.sh up
# The supervisor chowns the state root back to the checkout owner (CONTROL_PLANE_RUN_UID
# defaults to that uid here) and re-execs itself unprivileged; `verify` then
# asserts that no component runs as uid 0.
#
# RAILWAY_TOKEN: pass it to `up` as the image would receive it; a fake value
# (RAILWAY_TOKEN=fake_token-for-b4-test) exercises the handling, the provider
# just fails its reconciles. Pass the same value to `verify` to turn on the
# checks that need it (Secret contents, no trace in ps or logs, and the
# Workload publish round trip, which runs with the fake value only).
#
# Memory: this host has no cgroup limit, so the harness passes a 4 GiB
# CONTROL_PLANE_MEMORY_LIMIT_BYTES by default to exercise the GOMEMLIMIT path; set it
# empty (CONTROL_PLANE_MEMORY_LIMIT_BYTES=) to test cgroup detection itself.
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
# 127.0.0.1:19451 (CONTROL_PLANE_FUNCTION_PORT_BASE, one port per name in CONTROL_PLANE_FUNCTIONS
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
# (CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT, CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT,
# CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT, CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT,
# CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT; the image defaults are 8091-8095); their CRDs
# are staged beside this repo's own (CONTROL_PLANE_CRD_DIRS). The DigitalOcean provider
# drives terraform-provider-digitalocean, built from its tag (no patch) into the
# same filesystem mirror as the Railway one, under digitalocean/digitalocean.
# The plane's own XRDs and Compositions come from cluster/compositions
# (CONTROL_PLANE_COMPOSITIONS_DIR), and the supervisor's own manifests (the
# applier RBAC and its guard, the one-door admission policy, the dashboard
# reader's RBAC) from cluster/images/control-plane/manifests
# (CONTROL_PLANE_MANIFESTS_DIR), both straight from the repo.
#
# One door: `verify` checks that KubernetesClusters and Workloads change only
# through the applier identity (one_door_probe, after the Workload probe): the
# exported admin kubeconfigs (certificate and token) are refused, the applier
# creates, patches and deletes a Workload, its Secrets are write-only and
# guarded out of the system namespaces, its KubernetesClusters and Workloads
# are guarded out of them too, and the internal identity the controllers use
# still writes. The door's documented limit (an admin impersonating the
# applier's Group passes) is pinned by a check named as such. The applier's
# publish allowlist (applier-publish.yaml) is one_door_publish_probe's: with
# its own namespaces and fake-ID RailwayPublishTargets, publishing Workloads
# sent as server-side dry runs (and one real Workload aimed at a missing
# ProviderConfig), nothing reaching Railway; its documented gap (a target
# name that matches none, or any name while no target exists, is admitted and
# falls to the Composition) is pinned by checks named as such, and with no
# target a plain Workload write is admitted (parameterNotFoundAction Allow;
# Deny refused every Workload write). The recovery
# switch CONTROL_PLANE_ONE_DOOR=false and the degraded states (door manifest
# missing or naming another Group, the applier RBAC withheld for a missing
# guard or a moved Crossplane namespace, and the publish allowlist not
# enforced at admission, its manifest missing or naming the Group in a
# comment only, which withholds nothing: the applier keeps its RBAC) are
# exercised by
# one_door_states_probe, which sources control-plane.sh in a subshell and
# calls its one_door_apply against the running plane, then restores and
# asserts the normal state. A real supervisor restart in those states is
# still not exercised (verify restarts no supervisor), so the boot path and
# the UP banner line for them are unproven by the harness.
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
# webhook on all interfaces at CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT (19444 here, 9444
# in the image); nothing routes to it, and the provider CRDs go in with their
# conversion stanza stripped. `verify` asserts that this port is the only
# non-loopback listener of the whole plane's new processes. The dashboard's
# public listener, which the harness turns on deliberately, is not one either:
# the harness binds it on loopback (CONTROL_PLANE_DASHBOARD_PUBLIC=true,
# 127.0.0.1:18097, behind a random per-run password).
#
# KubernetesCluster round trip: `verify` applies hack/fixtures/kubernetescluster
# (one XR `probe`, spec.provider digitalocean) against the plane's own XRD and
# Composition from cluster/compositions and checks that the pipeline rendered
# the provider-upjet-digitalocean Cluster with writeConnectionSecretToRef set
# to spec.connectionSecretName, forProvider.version latest (no version is
# observed here) and no initProvider, rendered one ProviderConfig each for
# kubernetes.m and helm.m (named after the XR, credentials from that Secret's
# attribute.kube_config.0.raw_config key) and published the names in the XR's
# status.kubeconfigSecretName and status.providerConfig (the provider writes
# the kubeconfig Secret itself; nothing is composed for it), then that the
# Cluster reaches Synced=False with the API's refusal of the fake token (a
# Terraform init or mirror failure is a FAIL), then that a fake observed
# version patched into the Cluster's status.atProvider is followed by
# forProvider.version (the branch a real cluster takes once the cloud reports
# its version), still with no initProvider, and is published in the XR's
# status.version. The printer columns are checked too: the generated CRD must
# list the XRD's columns followed by the five Crossplane appends (SYNCED,
# READY, COMPOSITION, the wide-only COMPOSITIONREVISION, AGE), and `kubectl
# get` on the XR must print PROVIDER, REGION, VERSION and ENDPOINT (the
# Workload probe does the same for PRESET, CLUSTER and ENDPOINT on its
# manifests XR). It never expects Ready and never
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
# Admission baseline, with no ServiceAccount token, no privilege escalation and
# capabilities dropped to ALL plus the five the image's start-up needs,
# publish its plain-HTTP endpoint (host set, no TLS Secret) and stay
# Ready=False on the Deployment, since nothing schedules Pods here; its agent
# container must request resources.cpu and be limited to resources.cpuLimit
# when the Workload sets one, and to resources.cpu when it does not; what
# spec.hermes.contextBundle must do is listed at workload_context_bundle_probe
# (VERIFY_SLOW_CONTEXT_BUNDLE=1 adds its one slow run), the script's refusal
# to start the agent on an HTTP 403 of the bundle's server, and after any
# failed fetch that follows one in the same pod, among it; what spec.access,
# the OpenID Connect sign-in proxy in the agent's pod, must render, refuse and
# take away again is listed at workload_access_probe (section 3a2), with the
# runs of its two init containers' scripts on the host, where a stand-in takes
# the place of the image's hermes program. The openclaw preset
# must pass its admission cases, refuse a host or a trustedProxies list changed
# after creation, and apply its seven objects with a host (section 3b of
# workload_probe, whose comments own the list of cases); without a host it must
# apply six, with no Ingress, no allowed origin and no trusted proxy (section
# 3c); the helm preset must render its Release,
# which is installed only with VERIFY_LIVE_HELM=1 (provider-helm pulls the
# chart from the internet); and deleting the XRs must remove Objects, Releases
# and target namespaces by themselves. Harness only: `local` hands the plane's
# admin identity to anyone who can create a Workload in workload-probe.
#
# Workload publish (Phase 3 item 4): a Workload with spec.publish.railway names
# a RailwayPublishTarget (targetRef.name), the cluster-scoped, operator-owned
# allowlist from cluster/compositions/railwaypublishtarget that holds the
# Railway service and environment IDs, the variable names that may be written
# and the namespaces that may write them. `verify` proves it in two parts, from
# hack/fixtures/workload (workload-publish.yaml, a hermes Workload
# `probe-publish` with host and tlsSecretName, and two targets with fake IDs).
#
# Admission, on any plane (server-side dry runs, nothing is created): the API
# server must refuse each of ten malformed Workloads and targets (the CEL rules
# of spec.publish.railway, of metadata.name and of the target's variableNames).
#
# The round trip, only with the documented fake RAILWAY_TOKEN: the composed
# Railway Variable is reconciled against the real Railway API (it leaves the
# plane, as the KubernetesCluster probe does against DigitalOcean), so the
# probe runs only when `verify` was given RAILWAY_TOKEN=fake_token-for-b4-test
# and the plane's railway-creds Secret holds that same value, both compared
# inside the shell; without the variable, or with any other token, it is one
# SKIP line. It takes one Workload through refusal, publish (a Secret and a
# Variable, both named railway-publish-<target>-<variable>-<8 hex>), the
# provider's refusal by the Railway API, the freeze after a revoked grant, the
# re-grant, a second writer and the removal of spec.publish, then deletes the
# XRs and the cluster-scoped targets on every path out. The ordered list of
# cases and steps, with what each one asserts, is in
# hack/fixtures/workload/README.md ("What `verify` does with it", steps 6 and
# 7); it is not repeated here.
#
# Admin dashboard: before the Workload probe tears down, `verify` runs
# hack/admin-dashboard.sh against the plane for namespace workload-probe, as
# the read-only identity the supervisor runs its generator as
# (kubeconfig-dashboard, Group control-plane:dashboard-readers), and the
# script's own self-test (six checks, or one SKIP line without jq on the
# host). What each one asserts is in hack/fixtures/workload/README.md ("What
# `verify` does with it", step 8); it is not repeated here. After the endpoint
# checks below, dashboard_reader_probe checks that identity itself: the
# ClusterRole and binding, the certificate, what `kubectl auth can-i` answers
# with that kubeconfig, a refused write and the generator's arguments (step
# 10 of the same README). The KubernetesCluster probe checks the Role and
# RoleBinding its Composition composes for the same identity.
#
# Admin dashboard endpoint: `build` compiles ./cmd/dashboard into $BIN and the
# supervisor serves the page on 127.0.0.1:18096 (CONTROL_PLANE_DASHBOARD_PORT), rewritten
# every 10 s here (CONTROL_PLANE_DASHBOARD_INTERVAL) by hack/admin-dashboard.sh from the
# repo (CONTROL_PLANE_DASHBOARD_SCRIPT). It also starts the opt-in public listener the
# harness turns on: 127.0.0.1:18097 (CONTROL_PLANE_DASHBOARD_PUBLIC_BIND and
# CONTROL_PLANE_DASHBOARD_PUBLIC_PORT; the image binds 0.0.0.0) behind HTTP Basic auth for
# user admin, Host-checked against RAILWAY_PUBLIC_DOMAIN (control-plane.test
# here) and passworded with a random per-run CONTROL_PLANE_DASHBOARD_PASSWORD.
# `verify` checks both endpoints right after the script
# (dashboard_endpoint_probe; twenty-one checks, plus four on the supervisor's
# own log lines when `up` was started with stderr in a file, as in
# `hack/native-cluster.sh up >FILE 2>&1`); step 9 of the same README says what
# each asserts. The last ones kill the server twice and the generator once and
# require the supervisor to bring each back: 2 s later at first here
# (CONTROL_PLANE_DASHBOARD_RESTART_DELAY; the image default is 60), doubling each time one
# dies again within ten minutes of its start. The dashboard needs jq, GNU
# timeout and pkill on the host (procps; verify uses pgrep everywhere anyway).
#
# Encryption at rest: the supervisor stores every resource type encrypted
# (secretbox, one key), all but Events and Leases, and records the key's
# fingerprint and the coverage in two stamps in the state root (ENCRYPTION and
# ENCRYPTION_SCOPE). `verify` proves it on the running plane (encryption_probe,
# whose comment owns the list): a Secret it creates is stored with the
# secretbox header, both stamps are there, one read of the whole etcd keyspace
# finds every key under /registry stored under the stamped key except the
# keys of the two exempt types and of the API server's own bookkeeping
# (/registry/events/, /registry/leases/, /registry/masterleases/,
# /registry/ranges/), named samples (a ConfigMap, a CustomResourceDefinition,
# a custom resource; a Lease stored as it is) say so one by one, and, when
# `up` was started with stderr in a file, the supervisor's coverage line and
# the line of its completed rewrite are in its log. Only key paths and the
# fixed value header are ever read into a variable or printed, never a value.
# The rewrite of an installed state root (a coverage upgrade) and the key
# rotation happen at boot, and verify restarts no supervisor, so they are not
# driven from here: when the last boot in the log was one of them its checks
# run (the log lines, no value left under the old key, a supervisor-applied
# object's last-applied-configuration unchanged against the hash an earlier
# verify recorded), and otherwise each is one SKIP line that names the manual
# steps (`down`, remove ENCRYPTION_SCOPE or boot with a new key and the old
# one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, `up >FILE 2>&1`, `verify`).
# A rewrite skipped on request (CONTROL_PLANE_ENCRYPTION_REWRITE=skip on a boot
# where one was due, the key unchanged) is recognised from the log as well:
# when the last boot logged the supervisor's WARNING for it, one check
# requires that WARNING, an ENCRYPTION_SCOPE stamp that did not move and the UP
# banner, and the checks that assert a recorded coverage (the coverage stamp,
# the whole-keyspace read, the samples of objects written before that boot,
# the completed rewrite, the upgrade) are SKIP lines that say the rewrite was
# skipped on request; the Secret and the ConfigMap verify writes itself are
# still required to be stored encrypted. Without that WARNING in the last
# boot's lines, or with a log that cannot be read, nothing is skipped.
#
# Plane keys: with CONTROL_PLANE_PKI_KEY set (its own 32 random bytes in
# base64, never the encryption key) the supervisor keeps the plane's own keys
# (the CAs, the service account key, the serving and the exported client
# certificates, the bearer token file) on the volume as one encrypted and
# authenticated file, pki.sealed, with the wrap key's fingerprint in the stamp
# PKI_KEY, and works on a copy under its run directory for the life of the
# boot; without it they are plain files under the state root's pki/, as
# before. The harness runs in both modes: every check that reads a certificate
# or a key reads it from the directory the plane runs on (plane_pki_dir).
# `verify` proves the mode it finds (plane_keys_probe, whose comment owns the
# list). On plain files: the supervisor's own line saying so, one SKIP line
# that names the wrapped run, and the continuity line. On wrapped keys:
# pki.sealed has mode 600, its version line and a 64-hex tag line, and no PEM
# marker; the stamp is a fingerprint and, when verify was given the key, the
# key's; the key is on no process command line; no file but an optional
# encryption.key is left under the volume's pki/; the working directory has
# mode 700 and every name in it is in one of the supervisor's two lists
# (PKI_PERSISTENT, what pki.sealed holds, or PKI_PER_BOOT; read by sourcing
# control-plane.sh); the exported kubeconfig's CA is the working one; the
# supervisor logged the wrapped line with the stamped fingerprint; and, when
# verify was given the encryption key the state is under, that boot did not
# log that the encryption key is a plain file on the volume. Continuity
# is one line in both modes: the sha256 of the CA certificate and of the
# exported admin key (client-key-data of kubeconfig-external; the hash only)
# are kept in the harness home and compared with the previous verify's, so a
# restart, a migration and a rotation are each shown to keep the cluster's
# identity. Only modes, header lines, counts, names, hashes and log lines are
# read: no key and no file content is printed or put on a command line. The
# migration and the rotation happen at boot, so like the encryption ones they
# are recognised from the log and are one SKIP line each otherwise. The
# command lines, the plane stopped (`down`) between two boots, WRAPFILE
# holding the wrap key (a path, so it may be on the command line; the value
# reaches the supervisor from the file):
#   wrapped run:  CONTROL_PLANE_PKI_KEY_FILE=WRAPFILE \
#                   hack/native-cluster-from-files.sh KEYFILE RAILWAY_TOKENFILE \
#                   DIGITALOCEAN_TOKENFILE up >FILE 2>&1
#                 and the same command line with `verify` in place of
#                 `up >FILE 2>&1` (without the variable verify still runs and
#                 prints one SKIP line for the two checks that need the key);
#   migration:    boot and verify a plane without the variable (plain files;
#                 the verify records the hashes), `down`, then the wrapped
#                 run's `up` and `verify` on the same state root;
#   rotation:     CONTROL_PLANE_PKI_KEY_FILE=NEWWRAPFILE \
#                   CONTROL_PLANE_PKI_KEY_PREVIOUS_FILE=WRAPFILE \
#                   hack/native-cluster-from-files.sh KEYFILE RAILWAY_TOKENFILE \
#                   DIGITALOCEAN_TOKENFILE up >FILE 2>&1
#                 then verify with CONTROL_PLANE_PKI_KEY_FILE=NEWWRAPFILE;
#                 pki.sealed is under the new key from then on.
# The way back (CONTROL_PLANE_PKI_UNWRAP=true, with the key) is not driven
# from here; a plane that came back that way is verified as one on plain
# files, its line being the one the unwrapping boot logs.
# The file format itself (an altered, truncated or extended pki.sealed, another
# key, an entry that does not belong, the refusals that stop a boot) cannot be
# shown on a running plane; `selftest` (hack/pki-seal-selftest.sh) proves it
# against the supervisor's functions with throwaway keys and dummy files.
# `verify` does not run it.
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
export CONTROL_PLANE_APISERVER_PORT="${CONTROL_PLANE_APISERVER_PORT:-16443}"
export CONTROL_PLANE_ETCD_CLIENT_PORT="${CONTROL_PLANE_ETCD_CLIENT_PORT:-12379}"
export CONTROL_PLANE_ETCD_PEER_PORT="${CONTROL_PLANE_ETCD_PEER_PORT:-12380}"
# Not shifted: function-sdk-go squats ":8080" for metrics on every function
# and Crossplane core defaults its metrics to 8080 too, so keeping Crossplane
# on the real port here reproduces the collision the supervisor's start order
# resolves (the first Railway deploy crash-looped on it with the port shifted
# away locally). Needs 8080 free on this host.
export CONTROL_PLANE_CROSSPLANE_METRICS_PORT="${CONTROL_PLANE_CROSSPLANE_METRICS_PORT:-8080}"
export CONTROL_PLANE_CROSSPLANE_HEALTH_PORT="${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT:-18081}"
export CONTROL_PLANE_PROVIDER_METRICS_PORT="${CONTROL_PLANE_PROVIDER_METRICS_PORT:-18090}"
# The other providers (image defaults 8091-8095), all loopback in the supervisor.
export CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT="${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT:-18091}"
export CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT="${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT:-18092}"
export CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT="${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT:-18093}"
export CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT="${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT:-18094}"
export CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT="${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT:-18095}"
# provider-helm's conversion webhook (image default 9444): bound on all
# interfaces by controller-runtime, the one listener of the plane that is not
# on loopback; shifted like the rest so two planes can coexist.
export CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT="${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT:-19444}"
# Composition functions: the supervisor gives the i-th name in CONTROL_PLANE_FUNCTIONS the
# port base+i on 127.0.0.1. CONTROL_PLANE_FUNCTIONS is exported only when the caller set
# it (set-and-empty disables the functions in the supervisor, which reads
# ${CONTROL_PLANE_FUNCTIONS-default}), so the supervisor's own default list is what is
# under test unless the caller says otherwise.
export CONTROL_PLANE_FUNCTION_PORT_BASE="${CONTROL_PLANE_FUNCTION_PORT_BASE:-19450}"
[ -z "${CONTROL_PLANE_FUNCTIONS+set}" ] || export CONTROL_PLANE_FUNCTIONS
# The admin dashboard (image default 8096): the loopback listener serves the
# page; the opt-in public listener (CONTROL_PLANE_DASHBOARD_PUBLIC, off in the image by
# default, on in the harness) is the page behind Basic auth. The script is the
# repo's own, not a copy in $BIN, so an edit to it is what the next generator
# run executes; the server binary is $BIN/dashboard (build), which is the
# supervisor's default under CONTROL_PLANE_BIN_DIR.
# The interval is the supervisor's minimum, so verify waits seconds, not a
# minute, for a page that shows what the probes just created. The restart
# delay is 2 s (the supervisor's default is 60): verify kills the server and
# the generator and waits for the supervisor to bring them back, and the delay
# doubles for every death within ten minutes of a start, so a second verify
# soon after the first waits 8 s and 16 s where the default would make it wait
# four and eight minutes. CONTROL_PLANE_DASHBOARD is exported only when the caller set it
# (anything but `true` turns the dashboard off in the supervisor, which
# documents `false`; give verify the same value and it prints one SKIP line).
export CONTROL_PLANE_DASHBOARD_PORT="${CONTROL_PLANE_DASHBOARD_PORT:-18096}"
export CONTROL_PLANE_DASHBOARD_INTERVAL="${CONTROL_PLANE_DASHBOARD_INTERVAL:-10}"
export CONTROL_PLANE_DASHBOARD_RESTART_DELAY="${CONTROL_PLANE_DASHBOARD_RESTART_DELAY:-2}"
export CONTROL_PLANE_DASHBOARD_SCRIPT="${CONTROL_PLANE_DASHBOARD_SCRIPT:-${REPO}/hack/admin-dashboard.sh}"
# One setting under the old spelling (CP_, before 2026-12-09), which the
# supervisor no longer reads: verify asserts that it is named in a WARNING and
# reaches no component, as a leftover CP_ENCRYPTION_KEY must not.
export CP_HARNESS_OLD_NAME=unused
[ -z "${CONTROL_PLANE_DASHBOARD+set}" ] || export CONTROL_PLANE_DASHBOARD
# The public listener is on in the harness, so the standard boot proves it:
# 18097 bound on loopback only (CONTROL_PLANE_DASHBOARD_PUBLIC_BIND; the image binds
# 0.0.0.0 for Railway's edge), so an `up` on a shared host never shows the page
# to the local network, and the Host allow-list a plain DNS test name. The
# password is random per `up` (harness_dashboard_password), never a value in
# the repo. The supervisor takes CONTROL_PLANE_DASHBOARD_PASSWORD out of the environment
# before any component starts and moves it into a mode 600 file; no check ever
# puts it on a command line (the password is read from a file under $dash, and
# curl takes its credentials on stdin).
export CONTROL_PLANE_DASHBOARD_PUBLIC="${CONTROL_PLANE_DASHBOARD_PUBLIC:-true}"
export CONTROL_PLANE_DASHBOARD_PUBLIC_PORT="${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT:-18097}"
export CONTROL_PLANE_DASHBOARD_PUBLIC_BIND="${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:-127.0.0.1}"
export RAILWAY_PUBLIC_DOMAIN="${RAILWAY_PUBLIC_DOMAIN:-control-plane.test}"
# Not a port of the plane: `verify` itself listens here, on loopback, for the
# seconds it runs the hermes context-bundle script against its HTTPS stub
# (workload_context_bundle_runs). Beside the plane's shifted ports and past
# 18098, which the dashboard checks name without binding; set it to move the
# stub off a port something else on this host holds. Not exported: nothing the
# supervisor starts reads it.
VERIFY_CONTEXT_BUNDLE_PORT="${VERIFY_CONTEXT_BUNDLE_PORT:-18099}"
# up and verify are separate processes, so the per-run password lives in a mode
# 600 file under $HOME_DIR: `up` writes a fresh one, `verify` reads it, `down`
# removes it. A CONTROL_PLANE_DASHBOARD_PASSWORD the caller exported wins and no file is
# written.
HARNESS_DASHBOARD_PASSWORD_FILE="${HOME_DIR}/dashboard-harness.password"
# harness_dashboard_password MODE: new (up) or read (verify).
harness_dashboard_password() {
  [ -z "${CONTROL_PLANE_DASHBOARD_PASSWORD:-}" ] || { export CONTROL_PLANE_DASHBOARD_PASSWORD; return 0; }
  [ "${CONTROL_PLANE_DASHBOARD_PUBLIC}" = true ] || return 0
  if [ "$1" = new ]; then
    mkdir -p "${HOME_DIR}"
    # The file is made mode 600 while still empty, before the value goes in
    # (an explicit chmod, not only umask). 96 random bytes in base64 hold far
    # more than 32 alphanumerics, and head reads a finite input, so nothing in
    # the pipe dies of SIGPIPE under pipefail.
    ( umask 077; rm -f -- "${HARNESS_DASHBOARD_PASSWORD_FILE}"
      : > "${HARNESS_DASHBOARD_PASSWORD_FILE}" && chmod 600 "${HARNESS_DASHBOARD_PASSWORD_FILE}"
      head -c 96 /dev/urandom | base64 -w0 | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-32 | tr -d '\n' >> "${HARNESS_DASHBOARD_PASSWORD_FILE}" )
    [ "$(wc -c < "${HARNESS_DASHBOARD_PASSWORD_FILE}")" -eq 32 ] || { echo "could not generate the dashboard harness password" >&2; return 1; }
  fi
  [ -s "${HARNESS_DASHBOARD_PASSWORD_FILE}" ] || return 0
  CONTROL_PLANE_DASHBOARD_PASSWORD="$(cat "${HARNESS_DASHBOARD_PASSWORD_FILE}")"
  export CONTROL_PLANE_DASHBOARD_PASSWORD
}
# Mirror of the supervisor's defaults, for verify: the function list, and the
# port of the function at index i (0-based) in that list.
functions_list() { printf '%s' "${CONTROL_PLANE_FUNCTIONS-function-go-templating function-auto-ready}"; }
function_port() { printf '%s' "$(( CONTROL_PLANE_FUNCTION_PORT_BASE + $1 ))"; }

MIRROR="${NATIVE_WORK}/provider-mirror"
PLUGIN_DIR="${MIRROR}/registry.terraform.io/terraform-community-providers/railway/${TERRAFORM_PROVIDER_VERSION}/linux_amd64"
# Same mirror, second namespace; the terraformrc include "*/*" covers both.
PLUGIN_DIR_DIGITALOCEAN="${MIRROR}/registry.terraform.io/digitalocean/digitalocean/${TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION}/linux_amd64"

say() { printf '\n=== %s\n' "$*" >&2; }
# The supervisor's pid: bash running the script with no arguments, which is
# how both `up` and the image's re-exec leave it. Anchored, so a shell whose
# command line merely mentions the path (such as this probe) does not match.
sup_pid() { pgrep -f '^bash [^ ]*cluster/images/control-plane/control-plane\.sh$' | head -1; }
# The pids of this work directory's dashboard generator loops, one per line.
# The generator is `bash -c <loop> dashboard-generator <script> <kubeconfig>
# <page> <interval> <run timeout> <work directory>` (control-plane.sh,
# dashboard_launch): no path under $BIN is on its command line, so the pattern
# `down` finds everything else by does not find it. Matched on its exact
# arguments, never by a pattern: the name in the fourth and this plane's
# read-only dashboard-reader kubeconfig (kubeconfig-dashboard, never the
# internal admin one) in the sixth, which also keeps the generator of a plane
# in another NATIVE_WORK out; whatever follows the sixth is not looked at, so
# an argument the supervisor adds at the end changes nothing here. A command
# line that cannot be read (the process is gone, or is not ours) is skipped.
# The loop's own short-lived subshells (a command substitution, a background
# job before it execs) carry the same command line and are listed too: `down`
# wants them, and verify takes the one whose parent is the supervisor
# (dashboard_generator_pid).
# With the argument `any` (what `down` passes) the sixth argument may also be
# the internal admin kubeconfig (${HOME_DIR}/kubeconfig): an older supervisor
# started the generator with that one, and `down` must stop such a leftover
# too, or it goes on running against a plane that is gone and `clean` removes
# state under it. Without the argument only the read-only kubeconfig matches,
# so verify never takes an admin-kubeconfig generator for the supervisor's
# (dashboard_generator_identity_ok fails on one by its own scan).
dashboard_generator_pids() {
  local f p kc
  local -a a
  for f in /proc/[0-9]*/cmdline; do
    a=()
    mapfile -d '' -t a 2>/dev/null <"$f" || continue
    [ "${a[3]:-}" = dashboard-generator ] || continue
    kc="${a[5]:-}"
    if [ "$kc" != "${HOME_DIR}/kubeconfig-dashboard" ]; then
      [ "${1:-}" = any ] && [ "$kc" = "${HOME_DIR}/kubeconfig" ] || continue
    fi
    p="${f#/proc/}"; printf '%s\n' "${p%/cmdline}"
  done
}
# dashboard_generator_pid SUP: the generator the supervisor SUP started, or
# nothing. The parent is what tells it from its own subshells and from a
# generator orphaned by an earlier, killed supervisor.
dashboard_generator_pid() {
  local p pp
  [ -n "${1:-}" ] || return 0
  for p in $(dashboard_generator_pids); do
    pp="$(awk '/^PPid:/{print $2}' "/proc/${p}/status" 2>/dev/null || true)"
    if [ "$pp" = "$1" ]; then printf '%s\n' "$p"; return 0; fi
  done
}
# dashboard_generator_workdir PID: the generator's work directory, its tenth
# argument (the script's private directories, admin-dashboard.*, are made
# there); nothing when the supervisor gave it none or it is not an absolute
# path.
dashboard_generator_workdir() {
  local -a a=()
  mapfile -d '' -t a 2>/dev/null <"/proc/${1:-0}/cmdline" || return 0
  case "${a[9]:-}" in /[!/]*) printf '%s\n' "${a[9]%/}" ;; esac
}
# The pids of the runs of the dashboard script for this plane's served page,
# one per line: GNU timeout and, under it, the script, each with `--kubeconfig
# <this plane's read-only kubeconfig-dashboard>` and `--output <the served
# page>` on its command
# line. timeout puts the run in a process group of its own, so neither the
# generator's group nor the $BIN pattern reaches these two (the script's
# kubectl children are under $BIN, its jq is not); `down` needs them when the
# generator died without passing its TERM on. Exact arguments again; the run
# verify makes by hand writes another --output and is not matched. With the
# argument `any` (from `down`) a run with `--kubeconfig ${HOME_DIR}/kubeconfig`
# matches too: that is how the generator of an older supervisor ran it
# (dashboard_generator_pids says why `down` wants those).
dashboard_run_pids() {
  local f p i kc out v
  local -a a
  local page="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}/dashboard/index.html"
  for f in /proc/[0-9]*/cmdline; do
    a=()
    mapfile -d '' -t a 2>/dev/null <"$f" || continue
    kc=0; out=0
    for i in "${!a[@]}"; do
      if [ "${a[$i]}" = --kubeconfig ]; then
        v="${a[$((i+1))]:-}"
        if [ "$v" = "${HOME_DIR}/kubeconfig-dashboard" ]; then kc=1; fi
        if [ "${1:-}" = any ] && [ "$v" = "${HOME_DIR}/kubeconfig" ]; then kc=1; fi
      fi
      if [ "${a[$i]}" = --output ] && [ "${a[$((i+1))]:-}" = "$page" ]; then out=1; fi
    done
    [ "$kc" = 1 ] && [ "$out" = 1 ] || continue
    p="${f#/proc/}"; printf '%s\n' "${p%/cmdline}"
  done
}
# dashboard_server_pid SUP: the supervisor's child running $BIN/dashboard, or
# nothing. Never fails (pgrep's "no match" would trip errexit in a caller).
dashboard_server_pid() { pgrep -P "${1:-0}" -f "^${NATIVE_WORK}/bin/dashboard " 2>/dev/null | head -1 || true; }
# dashboard_server_back SUP OLDPID PORT: the supervisor has a dashboard server
# again, another process than OLDPID, and /healthz answers 200 'ok'.
dashboard_server_back() {
  local p
  p="$(dashboard_server_pid "$1")"
  [ -n "$2" ] && [ -n "$p" ] && [ "$p" != "$2" ] || return 1
  [ "$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$3/healthz")" = 200 ] || return 1
  [ "$(curl -sS --max-time 5 "http://127.0.0.1:$3/healthz")" = ok ]
}
# dashboard_restart_delay SUPLOG NAME PID: the restart delay, in seconds, the
# supervisor logged for the death of NAME (pid PID), or nothing. The last such
# line: a log appended to across boots can hold the same pid twice.
dashboard_restart_delay() {
  [ -n "${1:-}" ] && [ -n "${3:-}" ] || return 0
  grep -aE "WARNING: $2 \(pid $3\) exited with status [0-9]+ after [0-9]+s\. .* Restarting it in [0-9]+s; " "$1" 2>/dev/null \
    | tail -n 1 | sed -E 's/.* Restarting it in ([0-9]+)s; .*/\1/' || true
}
# dashboard_restart_budget SUPLOG NAME PID: how many seconds verify waits for
# the supervisor to restart NAME after PID was killed. 40 s covers the 5 s
# supervise tick twice (one to find the death, one to act on the delay) and a
# delay of up to 16 s, which is the second kill of a second verify. The delay
# doubles with every death within ten minutes of a start, so later runs
# outgrow that; when the supervisor's log can be read (SUPLOG not empty) the
# delay it announced is awaited instead, plus 20 s, 300 s at most. The line is
# written at the first tick after the death, hence the 12 s it is awaited.
dashboard_restart_budget() {
  local d="" t
  if [ -n "${1:-}" ]; then
    for t in 1 2 3 4 5 6 7 8 9 10 11 12; do
      d="$(dashboard_restart_delay "$1" "$2" "$3")"
      [ -z "$d" ] || break
      sleep 1
    done
  fi
  [[ "$d" =~ ^[0-9]+$ ]] || d=0
  d=$(( d + 20 )); [ "$d" -ge 40 ] || d=40; [ "$d" -le 300 ] || d=300
  printf '%s' "$d"
}
# dashboard_server_killed_again SUP PID PORT SUPLOG KUBECTL KUBECONFIG: KILL
# the server PID (the supervisor's child, by pid), wait for the supervisor to
# start another one that answers /healthz, and require the supervisor to be
# the same process and the API server to answer after that.
dashboard_server_killed_again() {
  local budget
  [ -n "$1" ] && [ -n "$2" ] && [ "$(sup_pid)" = "$1" ] && [ "$(dashboard_server_pid "$1")" = "$2" ] || return 1
  kill -KILL "$2" || return 1
  budget="$(dashboard_restart_budget "$4" dashboard "$2")"
  wait_until "$budget" dashboard_server_back "$1" "$2" "$3" || return 1
  [ "$(sup_pid)" = "$1" ] || return 1
  "$5" --kubeconfig "$6" get --raw=/readyz >/dev/null
}
# dashboard_generator_child PID: `<pid>:<name>` of the generator PID's child
# that is its run (GNU timeout) or its pause (sleep), or nothing. The loop has
# one of the two nearly all the time; its other children (date, head, rm, a
# job that has not exec'd yet) live for milliseconds and are not what a killed
# generator leaves behind, so they are skipped by name. Never fails.
dashboard_generator_child() {
  local c n
  for c in $(pgrep -P "${1:-0}" 2>/dev/null || true); do
    n="$(cat "/proc/${c}/comm" 2>/dev/null || true)"
    case "$n" in timeout|sleep) printf '%s:%s\n' "$c" "$n"; return 0 ;; esac
  done
  return 0
}
# What dashboard_generator_killed found, for the caller's messages and for the
# log check after it (check runs it in this shell): the name of the child the
# generator had when it was killed (timeout or sleep), 1 when that child had
# just been started, and the pids found in the killed generator's session when
# the replacement was first seen.
_dash_gen_child="" _dash_gen_fresh=0 _dash_gen_left=""
# dashboard_generator_killed SUP PID SUPLOG INTERVAL: KILL the generator PID
# (bash, by pid: no trap runs, so its sleep or its run in flight is orphaned),
# wait for the supervisor to start another, and look ONCE, at the moment the
# other one is first seen, for anything left in PID's session (the supervisor
# started it with setsid, so the session is the generator, its sleep and a run
# in flight under timeout: the script, kubectl, jq). Once and not polled: the
# supervisor sweeps the session at the first tick after the death and starts
# the next generator at a later one (dashboard_revive), so a member that is
# there with the successor was not swept; polling on would only wait for the
# orphan to end by itself and prove nothing.
#
# For the same reason the kill is timed, so that there is something to sweep:
# it comes right after the generator started a new child, a run under timeout
# or the sleep after it. A fresh sleep lasts INTERVAL (10 s at least), twice
# the 5 s supervise tick, so it is still there when the supervisor finds the
# death; a fresh run is in a process group of its own (timeout's), which is
# the case the session kill exists for, though a short run can end by itself
# before the tick. Which of the two is caught is not asserted (it depends on
# where in its interval the loop is). The new child is awaited for INTERVAL +
# 15 s, polled five times a second; after that (a run longer than that) the
# child the generator has is taken as it is, and a generator with no child at
# all fails the check, since nothing could tell a sweep from none.
dashboard_generator_killed() {
  local budget first c="" p t n
  _dash_gen_child=""; _dash_gen_fresh=0; _dash_gen_left=""
  [ -n "$1" ] && [ -n "$2" ] && [ "$(dashboard_generator_pid "$1")" = "$2" ] || return 1
  n="${4:-10}"; [[ "$n" =~ ^[0-9]+$ ]] || n=10
  first="$(dashboard_generator_child "$2")"
  for t in $(seq 1 $(( (n + 15) * 5 ))); do
    c="$(dashboard_generator_child "$2")"
    if [ -n "$c" ] && [ "$c" != "$first" ]; then _dash_gen_fresh=1; break; fi
    kill -0 "$2" 2>/dev/null || return 1
    sleep 0.2
  done
  [ -n "$c" ] || return 1
  kill -KILL "$2" || return 1
  _dash_gen_child="${c#*:}"
  budget="$(dashboard_restart_budget "$3" dashboard-generator "$2")"
  for t in $(seq 1 $(( budget * 5 ))); do
    p="$(dashboard_generator_pid "$1")"
    if [ -n "$p" ] && [ "$p" != "$2" ]; then
      _dash_gen_left="$(pgrep -s "$2" 2>/dev/null | tr '\n' ' ' || true)"
      [ -z "${_dash_gen_left}" ]; return
    fi
    sleep 0.2
  done
  return 1
}
# dashboard_sweep_lines SUPLOG: how many lines of the supervisor's log say
# that a sweep stopped something a dead dashboard process had left. Matched
# loosely (the count and the words "leftover process"), not on the sentence.
dashboard_sweep_lines() {
  local n
  n="$(grep -caE 'stopped [0-9]+ leftover process' "${1:-/dev/null}" 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s' "$n"
}
# dashboard_generator_logged SUPLOG PID BEFORE NEED: the supervisor's WARNING
# for the killed generator PID is in its log and, when NEED is 1, so is a
# sweep line that was not there before the kill (BEFORE is
# dashboard_sweep_lines then; the log can hold such lines of earlier runs).
dashboard_generator_logged() {
  grep -qaE "WARNING: dashboard-generator \(pid $2\) exited with status [0-9]+ after [0-9]+s\. Only the admin dashboard is affected; the control plane keeps running\. Restarting it in [0-9]+s; .*\(CONTROL_PLANE_DASHBOARD=false turns the dashboard off\)" "$1" || return 1
  [ "${4:-0}" = 1 ] || return 0
  [ "$(dashboard_sweep_lines "$1")" -gt "${3:-0}" ]
}
# dashboard_no_leftovers PAGEDIR [WORKDIR]: no temporary page or loop output
# (.admin-dashboard.*) beside the page and, when the generator has a work
# directory, no private directory of a run (admin-dashboard.*) in it. True
# between two runs; during one both exist, so callers poll.
dashboard_no_leftovers() {
  local f
  [ -d "$1" ] || return 1
  for f in "$1"/.admin-dashboard.*; do [ ! -e "$f" ] || return 1; done
  [ -n "${2:-}" ] || return 0
  for f in "$2"/admin-dashboard.*; do [ ! -e "$f" ] || return 1; done
}
# dashboard_env_names PID: the names, one per line and never the values, of
# the environment PID was exec'd with. /proc/<pid>/environ is that block as
# exec left it; what bash exports to its own children later is not in it.
dashboard_env_names() {
  local e
  while IFS= read -r -d '' e; do printf '%s\n' "${e%%=*}"; done 2>/dev/null <"/proc/${1:-0}/environ" || true
}
# What dashboard_launch may put in the generator's environment (env -i).
DASHBOARD_ENV_ALLOWED='PATH|HOME|KUBECTL|ADMIN_DASHBOARD_REQUEST_TIMEOUT|GOMEMLIMIT|XDG_RUNTIME_DIR'
# dashboard_env_ok NAMES: PATH, HOME and KUBECTL are there (so an environment
# that could not be read does not pass) and no name is outside the allow-list.
dashboard_env_ok() {
  local n
  for n in PATH HOME KUBECTL; do grep -qx "$n" <<<"$1" || return 1; done
  ! grep -qvxE "${DASHBOARD_ENV_ALLOWED}" <<<"$1"
}
# dashboard_off_reason: why the supervisor starts no dashboard for this verify
# (and so writes no read-only kubeconfig and applies no ClusterRole), or
# nothing when it does. The same three conditions dashboard_endpoint_probe
# skips on; never fails.
dashboard_off_reason() {
  if [ "${CONTROL_PLANE_DASHBOARD:-true}" != true ]; then
    printf 'CONTROL_PLANE_DASHBOARD is not true for verify: the dashboard is turned off'
  elif ! command -v jq >/dev/null 2>&1; then
    printf 'jq is not installed on this host; the supervisor starts no dashboard without it'
  elif ! command -v timeout >/dev/null 2>&1; then
    printf 'timeout is not installed on this host, GNU coreutils; the supervisor starts no dashboard without it'
  fi
  return 0
}
# reader_can_i WANT KUBECTL KUBECONFIG ARGS...: `kubectl auth can-i ARGS`
# asked as the identity of KUBECONFIG answers WANT (yes or no). The answer is
# read from stdout as well as the exit status: can-i exits 1 for a "no" and
# for an error alike, so an unreachable API server, a bad flag or a kubeconfig
# that cannot be read never passes as a "no". A "no" may carry the
# authorizer's reason after " - ".
reader_can_i() {
  local want="$1" out rc=0
  shift
  out="$("$1" --kubeconfig "$2" auth can-i "${@:3}" 2>/dev/null)" || rc=$?
  case "$want" in
    yes) [ "$rc" = 0 ] && [ "$out" = yes ] ;;
    no)  [ "$rc" = 1 ] && case "$out" in no|"no - "*) true ;; *) false ;; esac ;;
    *)   return 1 ;;
  esac
}
# reader_write_refused KUBECTL READER ADMIN NS RESOURCE NAME: a real write as
# the identity of READER, an annotate of NAME, is refused by the API server
# with Forbidden (kubectl's "(Forbidden)", not any other failure), and the
# annotation is not on the object afterwards, read with ADMIN (an object that
# cannot be read fails, so a missing object cannot pass). The refusal test is
# one_door_refused's (defined with the one-door probe below).
reader_write_refused() {
  local got
  one_door_refused '(Forbidden)' "$1" --kubeconfig "$2" -n "$4" annotate "$5" "$6" control-plane-dashboard-reader-probe=written --overwrite || return 1
  got="$("$1" --kubeconfig "$3" -n "$4" get "$5" "$6" -o jsonpath='{.metadata.annotations.control-plane-dashboard-reader-probe}')" || return 1
  [ -z "$got" ]
}
# dashboard_generator_identity_ok SUP: the dashboard generator the supervisor
# SUP started carries this plane's read-only kubeconfig (kubeconfig-dashboard)
# as its sixth argument and the internal admin kubeconfig as none of its
# arguments, and no process of this plane is a generator or a run of the
# script (`--output <the served page>`) with `--kubeconfig` the internal admin
# kubeconfig. dashboard_generator_pid matches the read-only kubeconfig only,
# so the scan is what finds a generator still started with the admin one.
dashboard_generator_identity_ok() {
  local p f x i admin="${HOME_DIR}/kubeconfig" page="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}/dashboard/index.html"
  local -a a=()
  p="$(dashboard_generator_pid "${1:-}")"; [ -n "$p" ] || return 1
  mapfile -d '' -t a 2>/dev/null <"/proc/${p}/cmdline" || return 1
  [ "${a[5]:-}" = "${HOME_DIR}/kubeconfig-dashboard" ] || return 1
  for x in "${a[@]}"; do [ "$x" != "$admin" ] || return 1; done
  for f in /proc/[0-9]*/cmdline; do
    a=()
    mapfile -d '' -t a 2>/dev/null <"$f" || continue
    [ "${a[3]:-}" = dashboard-generator ] && [ "${a[5]:-}" = "$admin" ] && return 1
    for i in "${!a[@]}"; do
      if [ "${a[$i]}" = --kubeconfig ] && [ "${a[$((i+1))]:-}" = "$admin" ]; then
        for x in "${a[@]}"; do [ "$x" != "$page" ] || return 1; done
      fi
    done
  done
  return 0
}
# plane_pki_dir: the directory the running plane reads its keys and
# certificates from. The volume's pki/ when they are stored as plain files;
# when they are stored wrapped (the state root holds pki.sealed, see "Plane
# keys" in the header) the supervisor's working copy under its run directory,
# which is where it points CONTROL_PLANE_PKI_DIR for the life of the boot. The
# one place the harness decides this: every reader of a certificate or a key
# goes through it (ectl, verify's `pki`), so no check reads a path the plane
# does not use. Reads exported settings only (export_env; the run directory
# defaults as in the supervisor), so it also works inside the bash -c probes
# it is handed to with `declare -f`. Never fails.
plane_pki_dir() {
  if [ -f "${CONTROL_PLANE_STATE_DIR}/pki.sealed" ]; then
    printf '%s' "${CONTROL_PLANE_RUN_DIR:-${CONTROL_PLANE_HOME}/run}/pki"
  else
    printf '%s' "${CONTROL_PLANE_STATE_DIR}/pki"
  fi
}
# etcd requires a client certificate from its own CA; verify borrows the
# supervisor's identity from the plane's PKI (plane_pki_dir; a bash -c probe
# that takes ectl with `declare -f` takes plane_pki_dir with it).
ectl() {
  local pki; pki="$(plane_pki_dir)"
  "$BIN/etcdctl" --endpoints "https://127.0.0.1:${CONTROL_PLANE_ETCD_CLIENT_PORT}" \
    --cacert "${pki}/etcd-ca.crt" \
    --cert "${pki}/etcd-client-supervisor.crt" --key "${pki}/etcd-client-supervisor.key" "$@"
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
  # The admin dashboard's loopback web server, from this repo like the provider
  # and rebuilt on every `build` like it (the image builds both in one stage).
  say "building the admin dashboard server (cmd/dashboard)"
  CGO_ENABLED=0 go build -o "$BIN/dashboard" ./cmd/dashboard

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
  ls -l "$BIN/dashboard"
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
  if [ "$(id -u)" = "0" ] && [ -n "${CONTROL_PLANE_RUN_UID:-}" ]; then
    chown -R "${CONTROL_PLANE_RUN_UID}:${CONTROL_PLANE_RUN_GID:-${CONTROL_PLANE_RUN_UID}}" "${HOME_DIR}"
  fi
}

export_env() {
  export CONTROL_PLANE_HOME="${HOME_DIR}"
  export CONTROL_PLANE_BIN_DIR="${BIN}"
  # etcd + pki + VERSION under one root, like the image
  export CONTROL_PLANE_STATE_DIR="${CONTROL_PLANE_STATE_DIR:-${NATIVE_WORK}/state}"
  # When started as root, drop to the checkout's owner (not 65532, which could
  # not traverse the repository) unless the caller chose otherwise.
  # The gid comes from that user's primary group, not from the directory: a
  # codespace checkout is often user:root, and the supervisor refuses gid 0.
  # Mirror the supervisor's defaults so verify reads the same values it did.
  export CONTROL_PLANE_LOG_DIR="${CONTROL_PLANE_LOG_DIR:-${HOME_DIR}/log}"
  export CONTROL_PLANE_AUDIT_LOG_PATH="${CONTROL_PLANE_AUDIT_LOG_PATH:-${CONTROL_PLANE_LOG_DIR}/audit.log}"
  export CONTROL_PLANE_CLIENT_CERT_DAYS="${CONTROL_PLANE_CLIENT_CERT_DAYS:-90}"
  export CONTROL_PLANE_ETCD_QUOTA_BYTES="${CONTROL_PLANE_ETCD_QUOTA_BYTES:-2147483648}"
  export CONTROL_PLANE_ETCD_SNAPSHOT_KEEP="${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP:-2}"
  # Unset: 4 GiB. Empty: let the supervisor read the (absent) cgroup limit.
  export CONTROL_PLANE_MEMORY_LIMIT_BYTES="${CONTROL_PLANE_MEMORY_LIMIT_BYTES-4294967296}"
  export CONTROL_PLANE_RUN_UID="${CONTROL_PLANE_RUN_UID:-$(stat -c %u "${REPO}")}"
  export CONTROL_PLANE_RUN_GID="${CONTROL_PLANE_RUN_GID:-$(id -g "${CONTROL_PLANE_RUN_UID}" 2>/dev/null || printf '%s' "${CONTROL_PLANE_RUN_UID}")}"
  export CONTROL_PLANE_CRD_DIRS="${HOME_DIR}/crds/railway:${HOME_DIR}/crds/digitalocean:${HOME_DIR}/crds/kubernetes:${HOME_DIR}/crds/helm"
  export CONTROL_PLANE_CROSSPLANE_CRDS_DIR="${HOME_DIR}/crds/crossplane"
  export CONTROL_PLANE_WEBHOOK_CONFIGS_DIR="${HOME_DIR}/crds/webhookconfigurations"
  # The plane's own XRDs and Compositions, straight from the repo (the image
  # copies the same directory to ${CONTROL_PLANE_HOME}/compositions).
  export CONTROL_PLANE_COMPOSITIONS_DIR="${REPO}/cluster/compositions"
  # The supervisor's own manifests (applier.yaml, one-door.yaml,
  # dashboard-reader.yaml), also from the repo; the image copies the same
  # directory to ${CONTROL_PLANE_HOME}/manifests, which the harness's home
  # does not have, so without this the door and the reader would not apply.
  export CONTROL_PLANE_MANIFESTS_DIR="${REPO}/cluster/images/control-plane/manifests"
  export TF_CLI_CONFIG_FILE="${NATIVE_WORK}/terraformrc.hcl"
  export TERRAFORM_VERSION TERRAFORM_PROVIDER_VERSION
  export TERRAFORM_PROVIDER_SOURCE="${TERRAFORM_PROVIDER_SOURCE:-terraform-community-providers/railway}"
  export TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE="${TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE:-digitalocean/digitalocean}"
  export TERRAFORM_PROVIDER_DIGITALOCEAN_VERSION
  export PATH="${BIN}:${PATH}"
}

up() {
  need_tools
  # $BIN/dashboard is in the list so that a work directory built before the
  # dashboard existed gets it; without the binary the plane boots, with the
  # dashboard reported unavailable, and verify fails its dashboard checks.
  { [ -x "$BIN/provider" ] && [ -x "$BIN/etcdutl" ] && [ -x "$BIN/dashboard" ]; } || build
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

# tf_init_failed MSG: MSG is one of the messages that mean Terraform never
# reached the cloud API: the mirror or the init failed, or a ProviderConfig
# was missing so no setup ran at all. One list for every probe that expects an
# API refusal, so a new init-stage message is added in one place.
tf_init_failed() {
  printf '%s' "$1" | grep -qE 'Failed to query available provider packages|Failed to install provider|could not retrieve the list of available versions|no such file|executable file not found|cannot get referenced ProviderConfig|cannot get terraform setup'
}

# auth_refused MSG: MSG reads like the API refusing the token.
auth_refused() { printf '%s' "$1" | grep -qiE 'not authorized|401|authoriz|token'; }

# synced_message NS RESOURCE SELECTOR: the Synced condition's message of the
# first RESOURCE matching the label SELECTOR in NS, empty when there is none.
# Never fails, so it is safe in a bare assignment under set -e. Runs inside
# verify (it reads KC).
synced_message() {
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" get "$2" -l "$3" \
    -o jsonpath='{.items[0].status.conditions[?(@.type=="Synced")].message}' 2>/dev/null || true
}

# refused_by_api DESC LABEL SECONDS NS RESOURCE SELECTOR [auth]: the check that
# a managed resource was refused by its cloud API, which is how the probes
# prove that a provider ran Terraform through the mirror with the fake token.
# PASS when the first RESOURCE matching SELECTOR reaches Synced=False within
# SECONDS with a non-empty message that is not an init-stage failure
# (tf_init_failed) and, with `auth`, that reads like an authorization refusal
# (auth_refused). On FAIL the message is printed, under LABEL, so the run says
# why. Runs inside verify (it uses `fails`).
refused_by_api() {
  local desc="$1" label="$2" secs="$3" ns="$4" res="$5" sel="$6" auth="${7:-}" msg=""
  if wait_until "$secs" bash -c '"$1" --kubeconfig "$2" -n "$3" get "$4" -l "$5" \
      -o jsonpath="{.items[0].status.conditions[?(@.type==\"Synced\")].status}" | grep -qx False' _ "$BIN/kubectl" "$KC" "$ns" "$res" "$sel"; then
    msg="$(synced_message "$ns" "$res" "$sel")"
  fi
  if [ -n "$msg" ] && ! tf_init_failed "$msg" && { [ -z "$auth" ] || auth_refused "$msg"; }; then
    printf 'PASS  %s\n' "$desc"
  else
    printf 'FAIL  %s\n' "$desc"; fails=$((fails+1))
    printf '%s Synced condition: %s\n' "$label" "${msg:-<none within ${secs} s>}" >&2
  fi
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
      msg="$(synced_message "$ns" project.railway.m.crossplane.io "crossplane.io/composite=$xr")"
      if auth_refused "$msg"; then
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

# value_on_no_command_line ENV: the value of the exported variable ENV is on
# the command line of no process of this host. Shared by the provider tokens
# (token_checks) and the wrap key of the plane's keys (plane_keys_probe); run
# in a bash -c of its own (`declare -f`), which reads the value from its
# environment by name, so the check never puts it on a command line itself,
# and whose own pid ($$) is left out.
# A failed read is skipped only when the process is gone (it exited after the
# glob); a command line that cannot be read while /proc/<pid> is still there
# fails the check. An empty one is normal here (kernel threads, zombies) and
# holds no value. Group redirection, so a failed open is silenced too: on the
# command itself, "< file 2>/dev/null" opens the file before stderr is
# redirected.
value_on_no_command_line() {
  local t="${!1}" f p c
  for f in /proc/[0-9]*/cmdline; do
    p=${f#/proc/}; p=${p%/cmdline}; [ "$p" = "$$" ] && continue
    c=$({ tr '\0' ' ' < "$f"; } 2>/dev/null) || {
      sleep 0.2
      [ -d "/proc/$p" ] || continue
      c=$({ tr '\0' ' ' < "$f"; } 2>/dev/null) || { echo "cannot read the command line of live pid $p" >&2; return 1; }
    }
    # Only the pid and the kernel's name for the process: no part of the
    # command line is printed, since the value is somewhere in it.
    case "$c" in *"${t}"*) echo "pid $p ($(cat "/proc/$p/comm" 2>/dev/null || echo 'name unreadable'))" >&2; return 1;; esac
  done
  return 0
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
      # A pid is skipped in two cases only: /proc/<pid> is gone, or the process
      # is a zombie. Both are the short-lived children the supervisor spawns
      # (the once-a-minute etcdctl alarm poll, maintenance, readiness probes)
      # caught on their way out, and a dead process holds no environment.
      # Everything else fails closed: an environ that cannot be read, or that
      # reads empty, while /proc/<pid> is still there must not pass as "no
      # token" (every process under the supervisor inherits at least PATH). A
      # process is briefly neither readable nor a zombie while it exits, so the
      # read is retried twice before the FAIL. The group redirection silences a
      # failed open as well: on the command itself, "< file 2>/dev/null" opens
      # the file before stderr is redirected.
      seen=""
      for try in 1 2 3; do
        if e=$({ tr "\0" "\n" < "/proc/$p/environ"; } 2>/dev/null) && [ -n "$e" ]; then seen=read; break; fi
        [ -d "/proc/$p" ] || { seen=gone; break; }
        st=$({ sed -e "s/^.*) //" -e "s/ .*//" "/proc/$p/stat"; } 2>/dev/null) || st=""
        [ "$st" = Z ] && { seen=gone; break; }
        sleep 0.2
      done
      case "$seen" in
        gone) continue ;;
        read) ;;
        *) echo "environ of live pid $p is unreadable or empty (state ${st:-unknown})" >&2; exit 1 ;;
      esac
      if printf "%s\n" "$e" | grep -q "^$1="; then
        echo "pid $p ($({ cat "/proc/$p/comm"; } 2>/dev/null))" >&2; exit 1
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
    check "${env} value is on no process command line" bash -c "$(declare -f value_on_no_command_line)"'
      value_on_no_command_line "$1"' _ "$env"
    check "${env} value appears in no log under CONTROL_PLANE_LOG_DIR (audit log included)" bash -c '
      ! grep -rqF -f <(printf "%s\n" "${!2}") "$1"' _ "${CONTROL_PLANE_LOG_DIR}" "$env"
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
# is only required to be absent, not to have existed. The composed Role and
# RoleBinding <XR>-dashboard-reader (the admin dashboard's read of SECRET) go
# with the XR as well, by name, so a leftover grant cannot outlive its
# cluster. Returns 0 once the Cluster, both ProviderConfigs, the Role, the
# RoleBinding and the XR are gone and no SECRET remains (within 90 s), 1
# otherwise.
kubernetescluster_teardown() {
  local ns="$1" xr="$2" secret="$3" k=("$BIN/kubectl" --kubeconfig "$KC")
  local xrk=kubernetesclusters.platform.railway.crossplane.io cl=cluster.kubernetes.digitalocean.m.crossplane.io c
  local pcs=providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io
  local rbac="role.rbac.authorization.k8s.io/${xr}-dashboard-reader rolebinding.rbac.authorization.k8s.io/${xr}-dashboard-reader"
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
      && ! "$1" --kubeconfig "$2" -n "$3" get secret "$7" >/dev/null 2>&1 \
      && for r in $9; do ! "$1" --kubeconfig "$2" -n "$3" get "$r" >/dev/null 2>&1 || exit 1; done' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$xrk" "$secret" "$pcs" "$rbac"
}

# Round trip through hack/fixtures/kubernetescluster against the plane's own
# product API (cluster/compositions/kubernetescluster): the XRD must be
# Established and the Composition's pipeline valid, an XR must render a
# provider-upjet-digitalocean Cluster with the spec the Composition promises
# (writeConnectionSecretToRef named by spec.connectionSecretName; the provider
# writes that kubeconfig Secret itself, the Composition composes no copy),
# with forProvider.version latest and no initProvider (the Composition renders
# the version the cloud reports once there is one, which never happens here),
# render one ProviderConfig each for kubernetes.m and helm.m, named after the
# XR and reading their credentials from that Secret's
# attribute.kube_config.0.raw_config key, and publish the names in
# status.kubeconfigSecretName and status.providerConfig; and the Cluster must
# reach Synced=False because the DigitalOcean API refused the fake token,
# which proves the provider ran Terraform through the mirror (an init or
# mirror failure reads differently and is a FAIL). After that refusal the probe
# patches a fake observed version into the Cluster's status.atProvider and
# requires forProvider.version to follow it, still with no initProvider (the
# observed-version branch of the Composition; it assumes the refused provider
# does not rewrite atProvider), and the XR's status.version to publish it. The
# printer columns are proven twice: the generated CRD must list the XRD's
# columns followed by Crossplane's own five, and `kubectl get` on the XR must
# print them. Ready is never expected and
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
  local cl=cluster.kubernetes.digitalocean.m.crossplane.io
  local pck=providerconfig.kubernetes.m.crossplane.io pch=providerconfig.helm.m.crossplane.io
  # Not a pin: a fake DOKS slug the probe writes into the Cluster's status to
  # exercise the Composition's observed-version branch (see below).
  local obsver=1.99.9-do.0
  # The Role and RoleBinding the Composition composes for the admin dashboard
  # (named after the XR), the dashboard's read-only kubeconfig, and why the
  # supervisor wrote none (empty when it did).
  local rb="${xr}-dashboard-reader" rkc="${KC_READER}" off
  off="$(dashboard_off_reason)"
  product_api_ready "$xrd" "$comp" || return 0
  # The XRD declares the first seven; Crossplane copies them into the CRD it
  # generates (internal/xcrd/crd.go in v2.2.1) and appends its own five, the
  # list of CompositeResourcePrinterColumns in internal/xcrd/schemas.go:
  # SYNCED, READY, COMPOSITION, COMPOSITIONREVISION (priority 1, so shown with
  # -o wide only) and AGE. The whole list
  # is compared, in order, so a column declared twice or dropped is a FAIL.
  # Waited for: Established can still be True from before an XRD change while
  # the CRD has yet to be rewritten.
  # The full-list comparison is deliberately tied to the Crossplane pin
  # (CROSSPLANE_VERSION in the Makefile, 2.2.1): a Crossplane bump that adds,
  # removes or reorders its own appended columns must update the expected
  # lists in both probes (here and in workload_probe). It is kept exact
  # because the exact comparison is also what catches a column declared twice.
  check "CRD ${xrd} v1alpha1 serves the printer columns PROVIDER REGION VERSION ENDPOINT NODE-SIZE NODES CLUSTER-ID (from the XRD) followed by SYNCED READY COMPOSITION COMPOSITIONREVISION AGE (appended by Crossplane), in that order" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" get "customresourcedefinition.apiextensions.k8s.io/$3" \
      -o jsonpath="{.spec.versions[?(@.name==\"v1alpha1\")].additionalPrinterColumns[*].name}" 2>/dev/null)" = "$4" ]' \
    _ "$BIN/kubectl" "$KC" "$xrd" "PROVIDER REGION VERSION ENDPOINT NODE-SIZE NODES CLUSTER-ID SYNCED READY COMPOSITION COMPOSITIONREVISION AGE"
  # Remembered for the table check below, which runs only when this passed.
  local cols_ok="${_check_ok}"
  "${k[@]}" create ns "$ns" --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null 2>&1
  # A leftover XR from an interrupted run would make "rendered" trivially true.
  kubernetescluster_teardown "$ns" "$xr" "$secret" \
    || { printf 'FAIL  a previous kubernetescluster XR (%s) could not be removed before the round trip\n' "$xr"; fails=$((fails+1)); return 0; }

  checked "kubernetescluster XR ${xr} (Composition ${comp}) applies" "${k[@]}" apply -f "$fx/xr.yaml" || return 0
  check "composition pipeline rendered a Cluster (${cl}, label crossplane.io/composite=${xr}) with region sfo3, nodePool[0] s-1vcpu-2gb x1, destroyAllAssociatedResources true, writeConnectionSecretToRef ${secret} (spec.connectionSecretName; the provider writes that Secret, nothing is composed for it)" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.spec.forProvider.region} {.spec.forProvider.nodePool[0].size} {.spec.forProvider.nodePool[0].nodeCount} {.spec.forProvider.destroyAllAssociatedResources} {.spec.writeConnectionSecretToRef.name}{\"\n\"}{end}" \
      | grep -qxF "sfo3 s-1vcpu-2gb 1 true $6"' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$secret"
  # The live run of 2026-12-05 found both wrong shapes: `latest` kept after
  # create is sent to the upgrade endpoint and refused, and a version under
  # initProvider fails the provider's refresh. With the fake token the Cluster
  # never has status.atProvider, so the template must still say `latest`. A
  # missing initProvider prints nothing; the provider's own writes may leave an
  # empty `{}` behind (the Go field is a struct), which is just as empty.
  check "composed Cluster of XR ${xr} has forProvider.version latest (kept until the cloud reports a version, which the fake token never allows) and no initProvider (a version there fails the provider's refresh)" \
    wait_until 90 bash -c 'out=$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.spec.forProvider.version}|{.spec.initProvider}{\"\n\"}{end}" 2>/dev/null) \
      && { [ "$out" = "latest|" ] || [ "$out" = "latest|{}" ]; }' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl"
  # Both ProviderConfigs are fetched by name (the XR's), must carry the
  # composite label and must read the kubeconfig the provider will write, from
  # the key upjet derives for kube_config[0].raw_config.
  check "Composition rendered ProviderConfig ${xr} (kubernetes.m.crossplane.io) and ProviderConfig ${xr} (helm.m.crossplane.io) with credentials from Secret ${secret} key ${key}" \
    wait_until 90 bash -c '
      for r in "$5" "$6"; do
        [ "$("$1" --kubeconfig "$2" -n "$3" get "$r" "$4" \
          -o jsonpath="{.metadata.labels.crossplane\.io/composite}|{.spec.credentials.secretRef.name} {.spec.credentials.secretRef.key}" 2>/dev/null)" = "$4|$7 $8" ] || exit 1
      done' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$pck" "$pch" "$secret" "$key"
  # The admin dashboard's read of this cluster's kubeconfig. Its generator runs
  # as the read-only group control-plane:dashboard-readers, which has no
  # Secret access of its own; the Composition composes a Role that grants get
  # on the kubeconfig Secret alone, by name, and a RoleBinding that gives it to
  # that group. Each rule is printed field by field ({range} over every list),
  # so a second rule, a second verb or a second Secret name is a FAIL. Neither
  # object reports a condition; they are ready when they exist.
  check "Composition rendered Role ${rb} in ${ns} (one rule: apiGroups [\"\"], resources [secrets], verbs [get], resourceNames [${secret}]) and RoleBinding ${rb} (roleRef Role ${rb}, one subject: Group control-plane:dashboard-readers), both labelled crossplane.io/composite=${xr}" \
    wait_until 90 bash -c '
      [ "$("$1" --kubeconfig "$2" -n "$3" get role.rbac.authorization.k8s.io "$5" \
        -o jsonpath="{.metadata.labels.crossplane\.io/composite}|{range .rules[*]}{range .apiGroups[*]}g={@},{end}{range .resources[*]}r={@},{end}{range .verbs[*]}v={@},{end}{range .resourceNames[*]}n={@},{end};{end}" 2>/dev/null)" \
        = "$4|g=,r=secrets,v=get,n=$6,;" ] || exit 1
      [ "$("$1" --kubeconfig "$2" -n "$3" get rolebinding.rbac.authorization.k8s.io "$5" \
        -o jsonpath="{.metadata.labels.crossplane\.io/composite}|{.roleRef.apiGroup}/{.roleRef.kind}/{.roleRef.name}|{range .subjects[*]}{.kind}/{.name};{end}" 2>/dev/null)" \
        = "$4|rbac.authorization.k8s.io/Role/$5|Group/control-plane:dashboard-readers;" ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$rb" "$secret"
  # The same grant as the API server decides it, asked with the dashboard's
  # own kubeconfig, so the certificate and its group are what is exercised.
  # can-i answers from RBAC alone: the Secret need not exist (with the fake
  # token it never does). The supervisor writes that kubeconfig only when it
  # starts the dashboard, hence the SKIP.
  if [ -z "$off" ]; then
    check "the dashboard's read-only kubeconfig (kubeconfig-dashboard, Group control-plane:dashboard-readers) may get Secret ${secret} in ${ns}: kubectl auth can-i get secret/${secret} answers yes (the composed Role ${rb})" \
      wait_until 30 reader_can_i yes "$BIN/kubectl" "$rkc" get "secret/${secret}" -n "$ns"
    check "the dashboard's read-only kubeconfig may not get Secret some-other-name in ${ns}: kubectl auth can-i get secret/some-other-name answers no (the Role names one Secret)" \
      reader_can_i no "$BIN/kubectl" "$rkc" get secret/some-other-name -n "$ns"
  else
    printf 'SKIP  the dashboard read-only identity'"'"'s can-i on Secret %s (yes) and on some-other-name (no) in %s (%s)\n' "$secret" "$ns" "$off"
  fi
  # The Composition sets these from the spec on its first pass, before any
  # observed state exists, so they do not depend on the provider's result.
  check "XR ${xr} publishes status.kubeconfigSecretName ${secret} (set by the Composition from spec.connectionSecretName)" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.kubeconfigSecretName}" 2>/dev/null | grep -qxF "$6"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk" "$secret"
  check "XR ${xr} publishes status.providerConfig ${xr}" \
    wait_until 90 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.providerConfig}" 2>/dev/null | grep -qxF "$4"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"
  # The CRD listing the columns is not yet the API server printing them: this
  # reads the table kubectl gets for the namespaced XR (default output, so the
  # priority 1 columns are absent). awk splits on runs of blanks, so column
  # widths do not matter. The header has no empty cell and is compared over its
  # first five names; of the row only NAME, PROVIDER and REGION are compared,
  # because VERSION and ENDPOINT are empty here (no cloud reports them) and an
  # empty cell would shift every field after it. The check relies on the
  # single-object form `kubectl get <kind> <name> -n <ns>`; with `-A` a
  # NAMESPACE column would come first and shift every field.
  # Run only when the CRD column-list check above passed: a wrong list would
  # fail here too, from the same cause. When it is skipped nothing is printed
  # (no SKIP line) and nothing is counted; the CRD FAIL already reports it.
  if [ "${cols_ok}" = 1 ]; then
    check "kubectl get of XR ${xr} prints a table whose header starts NAME PROVIDER REGION VERSION ENDPOINT and whose row starts ${xr} digitalocean sfo3 (the API server serves the XRD's printer columns)" \
      bash -c 'out=$("$1" --kubeconfig "$2" -n "$3" get "$5" "$4" 2>/dev/null) || exit 1
        [ "$(printf "%s\n" "$out" | awk "NR==1{print \$1,\$2,\$3,\$4,\$5}")" = "NAME PROVIDER REGION VERSION ENDPOINT" ] || exit 1
        [ "$(printf "%s\n" "$out" | awk "NR==2{print \$1,\$2,\$3}")" = "$4 digitalocean sfo3" ]' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk"
  fi
  # The provider must have run Terraform (init from the mirror, then a refresh
  # against the API) and been refused: Synced=False with a message that is not
  # one of the init-stage failures (refused_by_api, top level).
  refused_by_api "Cluster of XR ${xr} reaches Synced=False with a non-empty message that is not a Terraform init or mirror failure (the DigitalOcean API refused the fake token)" \
    Cluster 180 "$ns" "$cl" "crossplane.io/composite=$xr"
  # The branch the live run of 2026-12-05 was fixed with: once the Cluster has
  # an observed status.atProvider.version, the Composition must render that
  # slug into forProvider.version instead of `latest`. No cloud reports one
  # here, so the harness writes one itself through the status subresource;
  # ${obsver} is a deliberately fake slug that no DOKS release carries, so it
  # can only have come from this patch. Placed after refused_by_api so the
  # provider has already reconciled and written its conditions.
  # Assumption: the provider, refused by the API, does not rewrite the patched
  # status.atProvider. It held on the harness run of 2026-12-05 (the patched
  # value survived; the reason, an observe that fails before it writes status,
  # is presumed). Should it stop holding, the follow check fails and the line
  # printed under it shows status.atProvider.version no longer holding the
  # fake slug.
  if checked "composed Cluster of XR ${xr} accepts a status patch setting status.atProvider.version to the fake slug ${obsver} (harness stand-in for the version the cloud would report)" \
      bash -c 'name=$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" -o name) && [ -n "$name" ] \
        && "$1" --kubeconfig "$2" -n "$3" patch "$name" --subresource=status --type=merge \
          -p "{\"status\":{\"atProvider\":{\"version\":\"$6\"}}}"' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$obsver"; then
    # The composite reconciles on a change of its composed resources and on
    # its poll interval, hence the longer wait.
    check "composed Cluster of XR ${xr} follows the observed version: forProvider.version becomes ${obsver} (from the patched status.atProvider.version, replacing latest) and initProvider stays empty" \
      wait_until 120 bash -c 'out=$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
        -o jsonpath="{range .items[*]}{.spec.forProvider.version}|{.spec.initProvider}{\"\n\"}{end}" 2>/dev/null) \
        && { [ "$out" = "$6|" ] || [ "$out" = "$6|{}" ]; }' _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$cl" "$obsver"
    # Tell a Composition that did not follow from a provider that rewrote the
    # patched status (the assumption above).
    [ "${_check_ok}" = 1 ] || printf 'Cluster after the status patch (status.atProvider.version|spec.forProvider.version|spec.initProvider): %s\n' \
      "$("${k[@]}" -n "$ns" get "$cl" -l "crossplane.io/composite=$xr" \
        -o jsonpath='{range .items[*]}{.status.atProvider.version}|{.spec.forProvider.version}|{.spec.initProvider}{"\n"}{end}' 2>/dev/null || true)" >&2
    # The same observed slug must reach the XR's own status: status.version is
    # what the VERSION column of `kubectl get kubernetesclusters` prints.
    check "XR ${xr} publishes status.version ${obsver} (the Composition copies the Cluster's observed status.atProvider.version; it feeds the VERSION column)" \
      wait_until 120 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.version}" 2>/dev/null | grep -qxF "$6"' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk" "$obsver"
  fi
  check "deleting XR ${xr} removes the composed Cluster, both composed ProviderConfigs, the composed Role and RoleBinding ${rb} and the XR, and no Secret ${secret} remains (never written with the fake token, so absent is the expected state)" \
    kubernetescluster_teardown "$ns" "$xr" "$secret"
  "${k[@]}" delete ns "$ns" --wait=false >/dev/null 2>&1 || true
  kubernetescluster_ns_guard_probe
}

# The Composition's guard on the dashboard grant: a KubernetesCluster in the
# plane's own namespace gets no <XR>-dashboard-reader Role or RoleBinding.
# That namespace holds the provider token Secrets and Crossplane's own, and the
# tenant chooses spec.connectionSecretName, so a grant there could name one of
# them for the dashboard's read-only group. A second, minimal XR is applied in
# ${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system} (the Composition
# compares the literal crossplane-system, the supervisor's default) with a
# harmless connection Secret name. Absence alone proves nothing until the
# Composition has run, so the probe first waits until the XR has composed the
# rest: both ProviderConfigs exist and the XR's spec.crossplane.resourceRefs
# (where Crossplane v2 records the composed resources of a modern XR, after it
# has applied them; crossplane-runtime composite.go) lists the Cluster and both
# ProviderConfigs. Then neither object may exist by name and resourceRefs may
# list no Role or RoleBinding. The fake token means the Cluster is refused and
# never created; the teardown strips its finalizer like the main probe's.
# Runs inside verify (it uses `check` and `fails`).
kubernetescluster_ns_guard_probe() {
  local ns=crossplane-system xr=probe-ns-guard secret=probe-ns-guard-kubeconfig
  local xrk=kubernetesclusters.platform.railway.crossplane.io
  local pcs=providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io
  local rb="${xr}-dashboard-reader"
  kubernetescluster_teardown "$ns" "$xr" "$secret" \
    || { printf 'FAIL  a previous kubernetescluster XR %s in %s could not be removed before the namespace guard check\n' "$xr" "$ns"; fails=$((fails+1)); return 0; }
  # The same shape as hack/fixtures/kubernetescluster/xr.yaml, in the plane's
  # namespace; built here because the fixture's namespace is fixed.
  checked "kubernetescluster XR ${xr} in ${ns} (connectionSecretName ${secret}) applies" \
    bash -c 'printf "apiVersion: platform.railway.crossplane.io/v1alpha1\nkind: KubernetesCluster\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  provider: digitalocean\n  region: sfo3\n  nodeSize: s-1vcpu-2gb\n  nodeCount: 1\n  connectionSecretName: %s\n" "$3" "$4" "$5" \
      | "$1" --kubeconfig "$2" apply -f -' _ "$BIN/kubectl" "$KC" "$xr" "$ns" "$secret" || return 0
  check "XR ${xr} in ${ns} has composed its other resources: both ProviderConfigs ${xr} exist and spec.crossplane.resourceRefs lists the Cluster and both ProviderConfigs (awaited up to 90 s)" \
    wait_until 90 bash -c '
      [ "$("$1" --kubeconfig "$2" -n "$3" get "$6" -l "crossplane.io/composite=$4" -o name 2>/dev/null | wc -l)" -eq 2 ] || exit 1
      refs=$("$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{range .spec.crossplane.resourceRefs[*]}{.kind}{\"\n\"}{end}" 2>/dev/null) || exit 1
      [ "$(printf "%s\n" "$refs" | grep -cx ProviderConfig)" -eq 2 ] && printf "%s\n" "$refs" | grep -qx Cluster' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk" "$pcs"
  # Asserted only once the XR has composed: before that, absence is trivially
  # true. When the wait failed it is already counted as a FAIL above, so the
  # assertion is left out rather than counted twice.
  if [ "${_check_ok}" = 1 ]; then
    check "a KubernetesCluster in the plane's own namespace (${ns}) gets no dashboard-reader Role or RoleBinding, so a tenant-chosen connection Secret name cannot grant the reader a Secret there: no Role or RoleBinding ${rb} in ${ns}, and XR ${xr}'s resourceRefs list neither kind" \
      bash -c '
        ! "$1" --kubeconfig "$2" -n "$3" get role.rbac.authorization.k8s.io "$6" >/dev/null 2>&1 || exit 1
        ! "$1" --kubeconfig "$2" -n "$3" get rolebinding.rbac.authorization.k8s.io "$6" >/dev/null 2>&1 || exit 1
        refs=$("$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{range .spec.crossplane.resourceRefs[*]}{.kind}{\"\n\"}{end}") || exit 1
        ! printf "%s\n" "$refs" | grep -qxE "Role|RoleBinding"' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr" "$xrk" "$rb"
  fi
  check "deleting XR ${xr} in ${ns} removes its composed Cluster, both composed ProviderConfigs and the XR, no Role or RoleBinding ${rb} is left, and no Secret ${secret} remains (never written with the fake token)" \
    kubernetescluster_teardown "$ns" "$xr" "$secret"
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
# composed Secret and Railway Variable (found, like the rest, by the label
# crossplane.io/composite, since they are named after the target and the
# variable, not after the XR), the XRs themselves and the target namespaces
# (space-separated) are gone. The providers reach the target here (it is the
# plane itself), so Object and Release finalizers normally clear by themselves;
# after 60 s the finalizers of whatever is left are stripped, and a Railway
# Variable left over by the publish probe gets the same treatment (should its
# provider need the API to finish a delete, the fake token would leave the
# deletion request sitting on it forever). The target namespaces are then
# deleted by hand too, since a `namespace` Object whose finalizer was stripped
# leaves its v1 Namespace behind. Used for setup and for the publish probe's
# teardown; the end-of-probe check that the other presets cascade on their own
# runs without this fallback (see workload_probe). The cluster-scoped
# RailwayPublishTargets of the publish probe are not this function's:
# workload_publish_targets_delete removes them. Returns 0 once everything is gone
# (within 120 s after the fallback), 1 otherwise.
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
    [ -z "$("$1" --kubeconfig "$2" -n "$3" get secret -l "$5" -o name 2>/dev/null)" ] || exit 1
    for x in $6; do
      ! "$1" --kubeconfig "$2" -n "$3" get "$7" "$x" >/dev/null 2>&1 || exit 1
    done
    for n in $8; do ! "$1" --kubeconfig "$2" get ns "$n" >/dev/null 2>&1 || exit 1; done' \
    _ "$BIN/kubectl" "$KC" "$ns" "$res" "$sel" "$*" "$xrk" "$tnss" "$var"
}

# workload_ns_unstick NS: finish the deletion of a probe namespace that is
# stuck Terminating. Whatever is left in it is held by a finalizer nobody can
# honour any more (composed Objects, Releases and Variables whose
# ProviderConfig went with the namespace, the env Secret provider-kubernetes
# put a finalizer on, the ProviderConfigs themselves), so the finalizers are
# stripped from everything of those kinds in NS, whatever composite it came
# from. Harness only, on a namespace that is already being deleted: nothing
# real is behind these objects (the targets are the plane itself and the fake
# tokens). Returns 0 once NS is gone (within 120 s), 1 otherwise.
workload_ns_unstick() {
  local ns="$1" k=("$BIN/kubectl" --kubeconfig "$KC") c
  local kinds=workloads.platform.railway.crossplane.io,object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io,variables.railway.m.crossplane.io,providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io,secret
  for c in $("${k[@]}" -n "$ns" get "$kinds" -o name 2>/dev/null); do
    "${k[@]}" -n "$ns" patch "$c" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  wait_until 120 bash -c '! "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns"
}

# workload_openclaw_gateway NS CONFIGMAP: print, as one line
# "<bind>|<port>|<auth.mode>|<controlUi.allowedOrigins>|<trustedProxies>", the
# gateway settings of the openclaw.json the openclaw preset seeds through
# CONFIGMAP (a field that is absent prints as the empty string). The value
# is JSON inside a ConfigMap string, and the harness has no JSON tool of its
# own (no jq, no interpreter is required), so kubectl is the parser: the text
# is placed as the field `parsed` of a throwaway v1 ConfigMap document and
# read back with jsonpath through a client-side dry run, which sends nothing
# to the API server and fails on text that is not JSON. allowedOrigins and
# trustedProxies come out as kubectl prints a list, ["<item>",...]. Returns 1
# when the ConfigMap or the key is missing or the text does not parse.
# openclaw.json holds no secret (the gateway token is in the env Secret,
# never here).
workload_openclaw_gateway() {
  local j
  j="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get configmap "$2" -o 'jsonpath={.data.openclaw\.json}' 2>/dev/null)" || return 1
  [ -n "$j" ] || return 1
  printf '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"openclaw-json-probe"},"parsed":%s}' "$j" \
    | "$BIN/kubectl" --kubeconfig "$KC" create --dry-run=client --validate=false -f - \
        -o 'jsonpath={.parsed.gateway.bind}|{.parsed.gateway.port}|{.parsed.gateway.auth.mode}|{.parsed.gateway.controlUi.allowedOrigins}|{.parsed.gateway.trustedProxies}' 2>/dev/null
}

# workload_openclaw_gateway_is NS CONFIGMAP WANT: that line equals WANT.
workload_openclaw_gateway_is() { [ "$(workload_openclaw_gateway "$1" "$2")" = "$3" ]; }

# ------------------------------------------------------------------------------
# Helpers of the publish probe (workload_probe, section 5), all prefixed
# workload_ like the other helpers of that probe: workload_publish_* for what
# is about publishing, workload_derive_case and workload_admission_* for the
# fixture-derived admission cases. All of them run inside verify (they read BIN
# and KC), and those marked "caller's locals" read the locals workload_probe
# declares for the publish probe (k, fx, ns, xrk, obj, var, tgtk, tgt,
# tgt_closed, tgt_missing, pub, pub_name, pub_host, pub_host2, xr_p, xr_p2,
# ns_p2), the way mtls_refused reads root_ca.
# ------------------------------------------------------------------------------

# workload_publish_gate: true only when the publish round trip may run, that is
# when the plane's Railway token is the documented fake one. Two conditions,
# both needed: verify was given RAILWAY_TOKEN and it is the fake value
# (token_checks has trimmed it by now), and the plane's railway-creds Secret,
# which is what the provider really uses, holds exactly that value (verify could
# be handed the fake token on a plane booted with a real one). Compared here with
# shell builtins only: the value is never an argument of a command, so it
# cannot show up on a process command line. On refusal
# WORKLOAD_PUBLISH_GATE_REASON says which condition failed, without any token
# value.
WORKLOAD_PUBLISH_GATE_REASON=""
workload_publish_gate() {
  local fake=fake_token-for-b4-test cns="${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system}" got
  WORKLOAD_PUBLISH_GATE_REASON=""
  [ -n "${RAILWAY_TOKEN:-}" ] || { WORKLOAD_PUBLISH_GATE_REASON="RAILWAY_TOKEN unset for verify"; return 1; }
  [ "${RAILWAY_TOKEN}" = "$fake" ] || { WORKLOAD_PUBLISH_GATE_REASON="the RAILWAY_TOKEN given to verify is not the documented fake token"; return 1; }
  got="$("$BIN/kubectl" --kubeconfig "$KC" -n "$cns" get secret railway-creds -o 'go-template={{index .data "credentials"}}' 2>/dev/null | base64 -d 2>/dev/null)" || got=""
  [ "$got" = "{\"token\":\"${fake}\"}" ] || { WORKLOAD_PUBLISH_GATE_REASON="the plane's railway-creds Secret does not hold the documented fake token"; return 1; }
}

# workload_derive_case SRC OUT PROOF SED_ARGS...: write SRC, changed by sed
# SED_ARGS, to OUT; true only if OUT then has a line matching PROOF (extended
# regex). The probe derives its negative cases from the admitted fixtures this
# way, so a fixture and its variants cannot drift apart; PROOF catches a
# fixture whose layout changed under the sed expression.
workload_derive_case() {
  local src="$1" out="$2" proof="$3"; shift 3
  sed "$@" "$src" > "$out" && grep -qE "$proof" "$out"
}

# workload_admission_refuses FILE REGEX: a server-side dry run of FILE is
# refused and the refusal matches REGEX (the rule's own message or the field it
# names). An admitted apply is the failure.
workload_admission_refuses() {
  local out
  out="$("$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$1" 2>&1)" && return 1
  printf '%s' "$out" | grep -qE "$2"
}

# workload_admission_answer FILE: what the API server says to a server-side dry
# run of FILE, on one line, for the message after a FAIL. Never fails.
workload_admission_answer() {
  "$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$1" 2>&1 | tr '\n' ' ' || true
}

# workload_admission_case DESC REGEX SRC PROOF SED_ARGS...: one admission
# check. Derives the case from fixture SRC (workload_derive_case) and requires
# the API server to refuse it with REGEX (workload_admission_refuses). A case
# that cannot be derived is a FAIL that says so. After a FAIL the dry run is
# made once more and the API server's answer is printed on one line, so the
# line says whether the case was admitted or refused for another reason (the
# answer quotes the rule and the fixture's fake values, never a credential).
# Uses `check` and `fails`.
workload_admission_case() {
  local desc="$1" re="$2" src="$3" proof="$4" tmp msg; shift 4
  tmp="$(mktemp)"
  if workload_derive_case "$src" "$tmp" "$proof" "$@"; then
    check "$desc" workload_admission_refuses "$tmp" "$re"
    if [ "${_check_ok}" != 1 ]; then
      msg="$(workload_admission_answer "$tmp")"
      printf 'the API server answered: %s (wanted a refusal matching: %s)\n' "${msg:-<nothing>}" "$re" >&2
    fi
  else
    printf 'FAIL  %s (could not derive the case from %s: its layout changed)\n' "$desc" "${src##*/}"; fails=$((fails+1))
  fi
  rm -f "$tmp"
}

# workload_publish_admission_checks (caller's locals): what the API server must
# refuse before any Composition runs, ten cases. Each is the admitted publish
# fixture (or the manifests one, or the target) with one thing wrong, so the
# refusal is about that thing. Nothing is created: every apply is a
# server-side dry run.
workload_publish_admission_checks() {
  local wl="$fx/workload-publish.yaml" t="$fx/railwaypublishtarget.yaml"
  workload_admission_case "Workload with preset hermes, host but no tlsSecretName and publish set is refused by the XRD's CEL rule" \
    'spec\.publish requires the hermes preset' "$wl" '^      targetRef:' -e '/^[[:space:]]*tlsSecretName:/d'
  workload_admission_case "Workload with preset manifests and publish set (targetRef ${tgt}) is refused by the XRD's CEL rule" \
    'spec\.publish requires the hermes preset' "$fx/workload-manifests.yaml" '^      targetRef:' \
    -e "\$s/\$/\\n  publish:\\n    railway:\\n      targetRef: {name: ${tgt}}/"
  workload_admission_case "Workload with spec.hermes.host u:p@evil.example is refused (host must be a DNS-1123 subdomain: the published URL is built from it)" \
    'spec\.hermes\.host' "$wl" '^    host: "u:p@evil\.example"$' -e 's/^    host: .*$/    host: "u:p@evil.example"/'
  # The reserved-name list exists twice (the XRD's variableName rule and the
  # target CRD's variableNames rule, to be kept in sync by hand), so each copy
  # gets its own cases: DATABASE_URL (first of the list) on both, POSTGRES_URL
  # (last) on the Workload, the RAILWAY_ prefix on the target.
  workload_admission_case "Workload with publish variableName DATABASE_URL is refused (reserved name, CEL rule)" \
    'reserved variable name' "$wl" '^      variableName: DATABASE_URL$' -e 's/^      targetRef: .*$/&\n      variableName: DATABASE_URL/'
  workload_admission_case "Workload with publish variableName POSTGRES_URL is refused (reserved name, CEL rule; the last name of the XRD's list)" \
    'reserved variable name' "$wl" '^      variableName: POSTGRES_URL$' -e 's/^      targetRef: .*$/&\n      variableName: POSTGRES_URL/'
  workload_admission_case "Workload with publish variableName PROBE_PUBLISH is refused (no _ENDPOINT or _URL suffix)" \
    'spec\.publish\.railway\.variableName' "$wl" '^      variableName: PROBE_PUBLISH$' -e 's/^      targetRef: .*$/&\n      variableName: PROBE_PUBLISH/'
  # The two root rules: without variableName the variable name is derived from
  # metadata.name, which must then be a valid name and not a reserved one.
  workload_admission_case "Workload named 9${xr_p} with publish and no variableName is refused (the default variable name is derived from metadata.name; first root CEL rule)" \
    'metadata\.name must start with a lower-case letter' "$wl" "^  name: 9${xr_p}\$" -e "s/^  name: ${xr_p}\$/  name: 9${xr_p}/"
  workload_admission_case "Workload named railway-${xr_p} with publish and no variableName is refused (the default variable name would start with RAILWAY_, a reserved prefix; second root CEL rule)" \
    'names starting with RAILWAY_ are reserved' "$wl" "^  name: railway-${xr_p}\$" -e "s/^  name: ${xr_p}\$/  name: railway-${xr_p}/"
  workload_admission_case "RailwayPublishTarget listing variable RAILWAY_X_URL is refused (reserved prefix, CEL rule)" \
    'reserved variable name' "$t" '^  variableNames: \[RAILWAY_X_URL\]$' -e "s/${pub_name}/RAILWAY_X_URL/"
  workload_admission_case "RailwayPublishTarget listing variable DATABASE_URL is refused (reserved name, CEL rule; the CRD's own copy of the list)" \
    'reserved variable name' "$t" '^  variableNames: \[DATABASE_URL\]$' -e "s/${pub_name}/DATABASE_URL/"
}

# workload_publish_name TARGET VARIABLE: the name the Composition gives both
# the composed Secret and the composed Variable, derived here the way its
# template does: railway-publish-<readable>-<hash>. <readable> is
# <TARGET>-<VARIABLE lower-cased, _ to ->, cut to its first 228 characters and
# then stripped of any - or . at either end; <hash> is the first 8 hex
# characters of the sha256 of "<TARGET>/<VARIABLE>" (VARIABLE as written, no
# newline). The hash is what tells pairs apart, the readable part is for
# people. Fails, printing nothing, if no 8-character hash came out.
workload_publish_name() {
  local readable hash
  readable="$1-$(printf '%s' "$2" | tr 'A-Z_' 'a-z-')"
  readable="${readable:0:228}"
  while :; do
    case "$readable" in
      [-.]*) readable="${readable#?}" ;;
      *[-.]) readable="${readable%?}" ;;
      *) break ;;
    esac
  done
  hash="$(printf '%s' "$1/$2" | sha256sum | cut -c1-8)"
  printf '%s' "$hash" | grep -qE '^[0-9a-f]{8}$' || return 1
  printf 'railway-publish-%s-%s' "$readable" "$hash"
}

# workload_publish_value NS NAME: the endpoint a publish Secret holds. The
# Composition writes it as data.value (base64) on every path, so that key is
# read and decoded. Empty when the Secret or the key is missing.
workload_publish_value() {
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" get secret "$2" -o jsonpath='{.data.value}' 2>/dev/null | base64 -d 2>/dev/null
}

# workload_publish_value_is NS NAME VALUE: publish Secret NAME holds VALUE.
workload_publish_value_is() { [ "$(workload_publish_value "$1" "$2")" = "$3" ]; }

# workload_resource_jsonpath_is RESOURCE NS NAME JSONPATH WANT: one jsonpath
# read of a namespaced object, compared exactly. A failed read is false, never
# an empty match.
workload_resource_jsonpath_is() {
  local got
  got="$("$BIN/kubectl" --kubeconfig "$KC" -n "$2" get "$1" "$3" -o "jsonpath=$4" 2>/dev/null)" || return 1
  [ "$got" = "$5" ]
}

# workload_jsonpath_is NS XR JSONPATH WANT: one field of a Workload.
workload_jsonpath_is() { workload_resource_jsonpath_is workloads.platform.railway.crossplane.io "$@"; }

# workload_secret_keys NS NAME: the key names of a Secret's data, one per line
# and sorted (a go-template over the map prints the names). No value is read.
workload_secret_keys() {
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" get secret "$2" \
    -o 'go-template={{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null
}

# workload_secret_keys_match SRC_NS SRC DST_NS DST [WANT]: Secret DST holds the
# keys of Secret SRC and no other: both lists read, the source's not empty,
# the two equal. With WANT, the list must also be exactly WANT (the names
# joined by one space). A failed read is false. Keys only, never a value.
workload_secret_keys_match() {
  local a b
  a="$(workload_secret_keys "$1" "$2")" && [ -n "$a" ] || return 1
  b="$(workload_secret_keys "$3" "$4")" || return 1
  [ "$a" = "$b" ] || return 1
  [ "$#" -lt 5 ] || [ "$(printf '%s' "$b" | tr '\n' ' ')" = "$5" ]
}

# workload_publish_status_is NS XR WANT: the whole publish verdict of a
# Workload in one comparison. WANT is "<status.publish>|<status.publishedVariable>|<status
# of condition Published>|<its reason>", each compared exactly (a Workload
# that never had spec.publish reads "|||"). status.publishedValue is not part
# of it: the checks that care read it on its own.
workload_publish_status_is() {
  workload_jsonpath_is "$1" "$2" \
    '{.status.publish}|{.status.publishedVariable}|{.status.conditions[?(@.type=="Published")].status}|{.status.conditions[?(@.type=="Published")].reason}' "$3"
}

# workload_publish_nothing_composed NS XR: no Secret and no Railway Variable
# composed from XR exists in NS (by the label Crossplane puts on everything it
# composes; a hermes Workload composes no Secret of its own there, its env
# Secret travels inside an Object). A failed list is false, not "none".
workload_publish_nothing_composed() {
  local out
  out="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get secret,variables.railway.m.crossplane.io -l "crossplane.io/composite=$2" -o name 2>/dev/null)" || return 1
  [ -z "$out" ]
}

# workload_publish_refused NS XR VERDICT: XR reports exactly VERDICT in
# status.publish, no status.publishedVariable, Published=False with reason
# Refused, and nothing was composed for the publish.
workload_publish_refused() {
  workload_publish_status_is "$1" "$2" "$3||False|Refused" && workload_publish_nothing_composed "$1" "$2"
}

# workload_publish_removed NS XR: what is left after the owner dropped
# spec.publish: empty status.publish, status.publishedVariable and
# status.publishedValue (nothing is published, so nothing is remembered),
# Published=False with reason NotRequested (so a stale Published=True does not
# outlive the variable), and no composed Secret or Variable.
workload_publish_removed() {
  workload_publish_status_is "$1" "$2" "||False|NotRequested" \
    && workload_jsonpath_is "$1" "$2" '{.status.publishedValue}' "" \
    && workload_publish_nothing_composed "$1" "$2"
}

# workload_publish_pair_is NS NAME VALUE VARIABLE TARGET: the composed pair as
# the Composition promises it. Secret NAME holds VALUE; Variable NAME has
# forProvider.name VARIABLE, reads the Secret through valueSecretRef {NAME,
# value}, and carries the serviceId and environmentId of RailwayPublishTarget
# TARGET, read from the target itself (never from the Workload, which has no
# such fields any more).
workload_publish_pair_is() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") ids s
  [ "$(workload_publish_value "$1" "$2")" = "$3" ] || return 1
  ids="$("${k[@]}" get railwaypublishtargets.platform.railway.crossplane.io "$5" -o jsonpath='{.spec.serviceId}|{.spec.environmentId}' 2>/dev/null)" || return 1
  [ -n "${ids%%|*}" ] && [ -n "${ids#*|}" ] || return 1
  s="$("${k[@]}" -n "$1" get variables.railway.m.crossplane.io "$2" \
    -o jsonpath='{.spec.forProvider.name}|{.spec.forProvider.valueSecretRef.name}|{.spec.forProvider.valueSecretRef.key}|{.spec.forProvider.serviceId}|{.spec.forProvider.environmentId}' 2>/dev/null)" || return 1
  [ "$s" = "$4|$2|value|$ids" ]
}

# workload_publish_retained_is NS XR VERDICT NAME VALUE VARIABLE TARGET: the
# frozen state in one comparison. XR reports VERDICT (a refusal followed by the
# retained suffix) with status.publishedVariable VARIABLE and Published=False
# with reason Retained, and the pair NAME is still what was published
# (workload_publish_pair_is).
workload_publish_retained_is() {
  workload_publish_status_is "$1" "$2" "$3|$6|False|Retained" && workload_publish_pair_is "$1" "$4" "$5" "$6" "$7"
}

# workload_publish_pair_names NS XR NAME: XR composed exactly one Secret and
# one Variable, both named NAME (workload_publish_name), under the
# composition-resource-names publish-secret-<suffix> and
# publish-variable-<suffix>, where <suffix> is NAME without railway-publish-,
# that is <readable>-<hash>. Names that come from the target and the variable,
# not from the Workload, are what makes a second writer collide.
workload_publish_pair_names() {
  local sfx="${3#railway-publish-}" got
  got="$(composed_resources "$BIN/kubectl" "$KC" "$1" "$2" secret,variables.railway.m.crossplane.io | sort)" || return 1
  [ "$got" = "$(printf '%s publish-secret-%s\n%s publish-variable-%s' "$3" "$sfx" "$3" "$sfx")" ]
}

# workload_publish_value_unchanged_until SECONDS NS NAME VALUE cmd...: sample
# publish Secret NAME once a second and fail at once if it ever holds anything
# but VALUE; succeed as soon as cmd does (with the Secret still at VALUE), fail
# after SECONDS. For the checks whose point is that a write did NOT happen: cmd
# is the evidence that the reconcile which could have written has run, and the
# sampling catches a value that changed and was put back in between.
workload_publish_value_unchanged_until() {
  local n="$1" ns="$2" name="$3" want="$4" t; shift 4
  for t in $(seq 1 "$n"); do
    [ "$(workload_publish_value "$ns" "$name")" = "$want" ] || return 1
    if "$@" >/dev/null 2>&1; then
      [ "$(workload_publish_value "$ns" "$name")" = "$want" ]; return
    fi
    sleep 1
  done
  return 1
}

# workload_publish_one_writer_refused NS SECOND FIRST NAME: the second Workload
# publishing the same variable to the same target got as far as rendering the
# pair (its Ingress Object is Ready, which is what the Composition waits for)
# and Crossplane refused the reconcile (Synced=False on SECOND), while Secret
# and Variable NAME still belong to FIRST (label crossplane.io/composite).
workload_publish_one_writer_refused() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") r
  [ "$("${k[@]}" -n "$1" get object.kubernetes.m.crossplane.io "$2-ingress" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] || return 1
  workload_jsonpath_is "$1" "$2" '{.status.conditions[?(@.type=="Synced")].status}' False || return 1
  for r in secret variables.railway.m.crossplane.io; do
    [ "$("${k[@]}" -n "$1" get "$r" "$4" -o jsonpath='{.metadata.labels.crossplane\.io/composite}' 2>/dev/null)" = "$3" ] || return 1
  done
}

# workload_publish_refusal_case DESC VERDICT PROOF SED_ARGS... (caller's
# locals): apply the publish fixture changed by sed SED_ARGS (same XR, so each
# case is an edit of the Workload and reconciles at once) and require the exact
# refusal VERDICT with nothing composed (workload_publish_refused). Uses
# `check` and `fails`.
workload_publish_refusal_case() {
  local desc="$1" want="$2" proof="$3" tmp; shift 3
  tmp="$(mktemp)"
  if workload_derive_case "$fx/workload-publish.yaml" "$tmp" "$proof" "$@" && "${k[@]}" apply -f "$tmp" >/dev/null 2>&1; then
    check "$desc" wait_until 120 workload_publish_refused "$ns" "$xr_p" "$want"
  else
    printf 'FAIL  %s (could not derive the case from workload-publish.yaml, or the API server refused it)\n' "$desc"; fails=$((fails+1))
  fi
  rm -f "$tmp"
}

# workload_publish_targets_delete NAME...: delete the named
# RailwayPublishTargets and make sure none is left. They are cluster-scoped and
# nothing owns them, so neither deleting the probe namespace nor deleting a
# Workload removes one; a leftover would change what the next run's first
# checks see.
workload_publish_targets_delete() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") kind=railwaypublishtargets.platform.railway.crossplane.io t
  "${k[@]}" delete "$kind" "$@" --ignore-not-found --timeout=60s >/dev/null 2>&1 || return 1
  for t in "$@"; do ! "${k[@]}" get "$kind" "$t" >/dev/null 2>&1 || return 1; done
}

# workload_publish_probe (caller's locals): the publish round trip against the
# plane's own Workload API and RailwayPublishTarget CRD, on a plane holding
# the fake RAILWAY_TOKEN (workload_probe gates the call). In order: the three
# refusals that compose nothing; the allowed publish (Secret, Variable,
# status with status.publishedValue, condition); the provider's refusal by the
# Railway API; a tampered status.endpoint that must not reach the Secret; the
# freeze after a revoke (a hand edit of the frozen Secret is put back from
# status.publishedValue, a host change does not reach it) and the resumption
# after a re-grant; a second writer of the same variable; and the removal of
# spec.publish. A failed setup step returns early; the caller tears down
# either way.
workload_publish_probe() {
  local ep="https://${pub_host}" ep2="https://${pub_host2}" tampered=https://tampered.probe.invalid
  local edited=https://edited.probe.invalid edited_b64
  local retained="refused: namespace ${ns} may not use target ${tgt}; existing variable retained, no further updates"
  local published="published|${pub_name}|True|Published" tmp

  checked "RailwayPublishTarget ${tgt} (variable ${pub_name}, namespace ${ns}) and RailwayPublishTarget ${tgt_closed} (same variable, another namespace) apply" \
    "${k[@]}" apply -f "$fx/railwaypublishtarget.yaml" -f "$fx/railwaypublishtarget-closed.yaml" || return 0

  # Refusals. The Composition checks target, namespace and variable in that
  # order, before it looks at the Ingress, so each verdict is final as soon as
  # the reconcile ran; the hermes Objects render regardless. The first case
  # creates the XR, the next two edit it.
  workload_publish_refusal_case "Workload ${xr_p} naming a RailwayPublishTarget that does not exist (${tgt_missing}) is refused: status.publish 'refused: no RailwayPublishTarget named ${tgt_missing}', Published=False/Refused, no Secret and no Variable composed" \
    "refused: no RailwayPublishTarget named ${tgt_missing}" "^      targetRef: \{name: ${tgt_missing}\}\$" \
    -e "s/^      targetRef: .*\$/      targetRef: {name: ${tgt_missing}}/"
  workload_publish_refusal_case "Workload ${xr_p} naming target ${tgt_closed}, which does not list namespace ${ns}, is refused: status.publish 'refused: namespace ${ns} may not use target ${tgt_closed}', Published=False/Refused, no Secret and no Variable composed" \
    "refused: namespace ${ns} may not use target ${tgt_closed}" "^      targetRef: \{name: ${tgt_closed}\}\$" \
    -e "s/^      targetRef: .*\$/      targetRef: {name: ${tgt_closed}}/"
  workload_publish_refusal_case "Workload ${xr_p} publishing PROBE_OTHER_ENDPOINT, which target ${tgt} does not list, is refused: status.publish 'refused: variable PROBE_OTHER_ENDPOINT is not permitted on target ${tgt}', Published=False/Refused, no Secret and no Variable composed" \
    "refused: variable PROBE_OTHER_ENDPOINT is not permitted on target ${tgt}" '^      variableName: PROBE_OTHER_ENDPOINT$' \
    -e 's/^      targetRef: .*$/&\n      variableName: PROBE_OTHER_ENDPOINT/'

  # Allowed: the fixture as it is. The pair appears once the composed Ingress
  # Object is Ready (SuccessfulCreate: the plane has the Ingress API and needs
  # no controller for that), and the value comes from spec.hermes.host.
  checked "workload XR ${xr_p} (preset hermes, spec.publish.railway.targetRef ${tgt}) applies" "${k[@]}" apply -f "$fx/workload-publish.yaml" || return 0
  check "Workload ${xr_p} rendered its hermes Objects (the preset renders whatever the publish verdict is)" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "deployment ingress namespace pvc secret service " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_p" "$obj"
  check "Composition published: Secret ${pub} holds ${ep} (https://<spec.hermes.host>) and Variable ${pub} points at it (variable name ${pub_name}, valueSecretRef ${pub}/value, serviceId and environmentId equal to those of target ${tgt})" \
    wait_until 180 workload_publish_pair_is "$ns" "$pub" "$ep" "$pub_name" "$tgt"
  check "the pair is composed from ${xr_p} as publish-secret-${pub#railway-publish-} and publish-variable-${pub#railway-publish-} (named after target and variable plus 8 hex characters of the sha256 of ${tgt}/${pub_name}, not after the Workload), and nothing else of those kinds" \
    wait_until 60 workload_publish_pair_names "$ns" "$xr_p" "$pub"
  check "Workload ${xr_p} reports status.publish published, status.publishedVariable ${pub_name} and condition Published=True (reason Published)" \
    wait_until 60 workload_publish_status_is "$ns" "$xr_p" "$published"
  check "Workload ${xr_p} remembers what it published: status.publishedValue is ${ep}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_p" '{.status.publishedValue}' "$ep"

  # The provider must have run Terraform (init from the mirror, then the API
  # call) and been refused: Synced=False with an authorization message, never
  # an init or mirror failure (refused_by_api, top level).
  refused_by_api "Variable ${pub} reaches Synced=False with an authorization message (the Railway API refused the fake token)" \
    Variable 180 "$ns" "$var" "crossplane.io/composite=$xr_p" auth

  # status.endpoint is an output, not an input: the published value is derived
  # from the spec in the same pass. The status write below triggers a
  # reconcile; its evidence is that Crossplane put the derived endpoint back,
  # and the Secret must not have held the tampered URL at any sample.
  checked "XR ${xr_p} status.endpoint can be overwritten through the status subresource (${tampered})" \
    "${k[@]}" -n "$ns" patch "$xrk" "$xr_p" --subresource=status --type=merge \
      -p "{\"status\":{\"endpoint\":\"${tampered}\"}}" || return 0
  check "tampering with status.endpoint does not reach the Secret: ${pub} stays at ${ep} while the reconcile restores status.endpoint from the spec" \
    workload_publish_value_unchanged_until 120 "$ns" "$pub" "$ep" workload_jsonpath_is "$ns" "$xr_p" '{.status.endpoint}' "$ep"

  # Freeze. A revoked grant must neither delete nor update what was published.
  # A target edit reaches the Workload on its next reconcile poll (about a
  # minute, seen on the native harness), hence 120 s. The reason is Retained
  # because the verdict is a refusal (a pending verdict over a retained pair
  # keeps Pending, which this probe cannot hold still to assert).
  checked "RailwayPublishTarget ${tgt} revokes the grant (allowedNamespaces emptied)" \
    "${k[@]}" patch "$tgtk" "$tgt" --type=merge -p '{"spec":{"allowedNamespaces":[]}}' || return 0
  check "after the revoke Workload ${xr_p} reports '${retained}', still names status.publishedVariable ${pub_name}, condition Published=False (reason Retained), and Secret ${pub} never changed on the way" \
    workload_publish_value_unchanged_until 120 "$ns" "$pub" "$ep" workload_publish_status_is "$ns" "$xr_p" "${retained}|${pub_name}|False|Retained"
  check "revoked: Secret ${pub} and Variable ${pub} still exist with the same value, variable name, valueSecretRef and IDs" \
    workload_publish_pair_is "$ns" "$pub" "$ep" "$pub_name" "$tgt"
  check "revoked: status.publishedValue still is ${ep}" \
    workload_jsonpath_is "$ns" "$xr_p" '{.status.publishedValue}' "$ep"
  # The frozen Secret is rendered from status.publishedValue, not from the
  # Secret in the namespace, so a hand edit (anyone with Secret write access
  # there can make one) must be put back and must never become the remembered
  # value. The edit is a URL, not a secret; base64 because it goes into
  # data.value. The patch succeeding is the evidence that the Secret did hold
  # the edited value; the restore comes with the next reconcile (the poll is
  # about a minute), hence 120 s.
  edited_b64="$(printf '%s' "$edited" | base64 | tr -d '\n')"
  checked "revoked: Secret ${pub} can be edited by hand (data.value set to ${edited})" \
    "${k[@]}" -n "$ns" patch secret "$pub" --type=merge -p "{\"data\":{\"value\":\"${edited_b64}\"}}" || return 0
  check "revoked: the hand-edited Secret ${pub} is put back to ${ep} (restored from status.publishedValue, not from the Secret)" \
    wait_until 120 workload_publish_value_is "$ns" "$pub" "$ep"
  check "revoked: the hand edit did not become the remembered value: status.publishedValue still is ${ep}" \
    workload_jsonpath_is "$ns" "$xr_p" '{.status.publishedValue}' "$ep"
  check "revoked: after the edit and the restore Workload ${xr_p} still reports the retained verdict (reason Retained) and the pair ${pub} is as it was" \
    workload_publish_retained_is "$ns" "$xr_p" "$retained" "$pub" "$ep" "$pub_name" "$tgt"
  tmp="$(mktemp)"
  if workload_derive_case "$fx/workload-publish.yaml" "$tmp" "^    host: ${pub_host2//./\\.}\$" -e "s/^    host: .*\$/    host: ${pub_host2}/"; then
    checked "workload XR ${xr_p} changes spec.hermes.host to ${pub_host2} while the grant is revoked" "${k[@]}" apply -f "$tmp" || { rm -f "$tmp"; return 0; }
  else
    printf 'FAIL  workload XR %s changes spec.hermes.host to %s while the grant is revoked (could not derive the case from workload-publish.yaml: its layout changed)\n' "$xr_p" "$pub_host2"; fails=$((fails+1))
    rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"
  check "revoked: the host change reaches status.endpoint (${ep2}) and not the Secret, which stays at ${ep} (no further updates)" \
    workload_publish_value_unchanged_until 120 "$ns" "$pub" "$ep" workload_jsonpath_is "$ns" "$xr_p" '{.status.endpoint}' "$ep2"
  check "revoked: Workload ${xr_p} still reports the retained verdict and Published=False (reason Retained) after the host change" \
    workload_publish_status_is "$ns" "$xr_p" "${retained}|${pub_name}|False|Retained"
  check "revoked: status.publishedValue still is ${ep} after the host change (it is what the variable holds, not what the spec says)" \
    workload_jsonpath_is "$ns" "$xr_p" '{.status.publishedValue}' "$ep"
  checked "RailwayPublishTarget ${tgt} grants ${ns} again" \
    "${k[@]}" patch "$tgtk" "$tgt" --type=merge -p "{\"spec\":{\"allowedNamespaces\":[\"${ns}\"]}}" || return 0
  check "after the re-grant the current value is published: Secret ${pub} holds ${ep2}, the Variable is unchanged otherwise" \
    wait_until 180 workload_publish_pair_is "$ns" "$pub" "$ep2" "$pub_name" "$tgt"
  check "after the re-grant Workload ${xr_p} reports status.publish published and Published=True again" \
    wait_until 60 workload_publish_status_is "$ns" "$xr_p" "$published"
  check "after the re-grant status.publishedValue follows the fresh publish: ${ep2}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_p" '{.status.publishedValue}' "$ep2"

  # One writer per variable. The second Workload differs in name, target
  # namespace and host, and sets variableName to the first one's variable, so
  # it renders the same two resource names; its host is another one so that a
  # takeover would show in the Secret. It collides only once its own Ingress
  # Object is Ready (until then its verdict is pending and it is Synced), which
  # is why workload_publish_one_writer_refused asks for that first.
  tmp="$(mktemp)"
  if workload_derive_case "$fx/workload-publish.yaml" "$tmp" "^      variableName: ${pub_name}\$" \
      -e "s/^  name: ${xr_p}\$/  name: ${xr_p2}/" -e "s/^  targetNamespace: .*\$/  targetNamespace: ${ns_p2}/" \
      -e 's/^    host: .*$/    host: second.probe.invalid/' -e "s/^      targetRef: .*\$/&\\n      variableName: ${pub_name}/" \
      && grep -qx "  name: ${xr_p2}" "$tmp"; then
    checked "workload XR ${xr_p2} (same namespace, same target ${tgt}, explicit variableName ${pub_name}, host second.probe.invalid) applies" \
      "${k[@]}" apply -f "$tmp" || { rm -f "$tmp"; return 0; }
  else
    printf 'FAIL  workload XR %s applies (could not derive the case from workload-publish.yaml: its layout changed)\n' "$xr_p2"; fails=$((fails+1))
    rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"
  check "one writer: Workload ${xr_p2} is refused by Crossplane once it renders the same pair (its Ingress Object Ready, Synced=False), Secret and Variable ${pub} still belong to ${xr_p}, and the Secret never left ${ep2}" \
    workload_publish_value_unchanged_until 180 "$ns" "$pub" "$ep2" workload_publish_one_writer_refused "$ns" "$xr_p2" "$xr_p" "$pub"
  check "deleting Workload ${xr_p2} removes its Objects and target namespace ${ns_p2}" \
    workload_teardown "$ns" "$ns_p2" "$xr_p2"
  check "after the second Workload is gone, Secret ${pub} and Variable ${pub} of ${xr_p} are as they were (${ep2})" \
    workload_publish_pair_is "$ns" "$pub" "$ep2" "$pub_name" "$tgt"

  # Removal: the owner drops spec.publish (the fixture without its publish
  # block, which is its last one), and only then are the two resources
  # deleted. The Variable never existed in Railway (the fake token), so its
  # provider has nothing to delete there.
  tmp="$(mktemp)"
  if workload_derive_case "$fx/workload-publish.yaml" "$tmp" '^    tlsSecretName:' -e '/^  publish:$/,$d' && ! grep -q '^  publish:' "$tmp"; then
    checked "workload XR ${xr_p} drops spec.publish" "${k[@]}" apply -f "$tmp" || { rm -f "$tmp"; return 0; }
  else
    printf 'FAIL  workload XR %s drops spec.publish (could not derive the case from workload-publish.yaml: its layout changed)\n' "$xr_p"; fails=$((fails+1))
    rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"
  check "removing spec.publish deletes Secret ${pub} and Variable ${pub}; status.publish, status.publishedVariable and status.publishedValue are empty and condition Published=False (reason NotRequested)" \
    wait_until 120 workload_publish_removed "$ns" "$xr_p"
}

# ------------------------------------------------------------------------------
# Helpers of the context-bundle checks (workload_probe, section 3a;
# workload_context_bundle_probe at their end). workload_context_* like the
# publish helpers above; they run inside verify (they read BIN and KC), except
# the ones that only read the files of one script run, which take the work
# directory as their first argument.
# ------------------------------------------------------------------------------

# The path the stub serves the bundle under: the path of the fixture's URL,
# which workload_context_bundle_probe derives from the url it reads there
# (workload_context_path), so it is written in the fixture alone. And the four
# files the init container's script fetches, in its order: the harness's own
# list, which one check compares with the script's FILES tuple.
WORKLOAD_CONTEXT_PATH=""
WORKLOAD_CONTEXT_FILES="SOUL.md soul.md system_prompt.md doctrine.md"
# What the runs append to the bundle's URL to get "another bundle URL": a path
# the stub does not serve, so every request there answers 404.
WORKLOAD_CONTEXT_MOVED=-moved

# workload_context_path URL: print the path of an https:// URL without a
# trailing slash (what the script requests under); false when it has none.
workload_context_path() {
  local rest="${1#https://}"
  case "$rest" in */?*) ;; *) return 1 ;; esac
  rest="/${rest#*/}"
  printf '%s' "${rest%/}"
}

# workload_context_origin URL: print the origin of an https:// URL (scheme,
# host and the port when one is written, no path), which is what the
# Composition must give the identity token as its audience. Derived here from
# the fixture's url, so it is compared with a value the harness worked out.
workload_context_origin() {
  local rest="${1#https://}"
  printf 'https://%s' "${rest%%/*}"
}

# workload_context_deployment_is NS DEPLOYMENT JSONPATH WANT: one field of a
# Deployment.
workload_context_deployment_is() { workload_resource_jsonpath_is deployment "$@"; }

# workload_context_env_keys NS ENV_SECRET TARGET_NS COPY: the agent's env
# Secret COPY holds the keys of ENV_SECRET and nothing else, and no key of it
# names the bundle (keys only, workload_secret_keys_match).
workload_context_env_keys() {
  local b
  workload_secret_keys_match "$1" "$2" "$3" "$4" || return 1
  b="$(workload_secret_keys "$3" "$4")" || return 1
  case "$b" in *HERMES_CONTEXT_BUNDLE*) return 1 ;; esac
  return 0
}

# workload_context_object_is NS XR TARGET_NS: the Object <XR>-serviceaccount
# as the Composition renders it: composed from XR under the name
# serviceaccount, its manifest a v1 ServiceAccount named XR in TARGET_NS with
# automountServiceAccountToken false, nothing copied into it (no patchesFrom)
# and one dependsOn, on <XR>-namespace. The reference fields are read with
# [*], which prints only the entries that have them.
workload_context_object_is() {
  workload_resource_jsonpath_is object.kubernetes.m.crossplane.io "$1" "$2-serviceaccount" \
    '{.metadata.labels.crossplane\.io/composite}|{.metadata.annotations.crossplane\.io/composition-resource-name}|{.spec.forProvider.manifest.apiVersion}/{.spec.forProvider.manifest.kind}|{.spec.forProvider.manifest.metadata.name}|{.spec.forProvider.manifest.metadata.namespace}|{.spec.forProvider.manifest.automountServiceAccountToken}|{.spec.references[*].patchesFrom.name}|{.spec.references[*].dependsOn.name}' \
    "$2|serviceaccount|v1/ServiceAccount|$2|$3|false||$2-namespace"
}

# workload_context_deployment_waits NS XR: the Object that carries XR's
# Deployment (found by its composition-resource-name) lists <XR>-serviceaccount
# among its dependsOn references: on deletion the ServiceAccount then outlives
# the Deployment whose pod runs as it.
workload_context_deployment_waits() {
  local n refs
  n="$(composed_resources "$BIN/kubectl" "$KC" "$1" "$2" object.kubernetes.m.crossplane.io | grep ' deployment$' | cut -d' ' -f1)" || return 1
  [ -n "$n" ] || return 1
  refs="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io "$n" \
    -o 'jsonpath={.spec.references[*].dependsOn.name}' 2>/dev/null)" || return 1
  case " $refs " in *" $2-serviceaccount "*) return 0 ;; esac
  return 1
}

# workload_context_init_env NS DEPLOYMENT URL: the environment of the init
# container (initContainers[0]) as the Composition promises it: exactly four
# variables, in this order, each a plain value: HERMES_HOME /opt/data,
# HERMES_CONTEXT_BUNDLE_URL the value URL (the Workload's
# spec.hermes.contextBundle.url), HERMES_CONTEXT_BUNDLE_IDENTITY_FILE the
# path of the projected token (the path, never the token) and
# HERMES_CONTEXT_BUNDLE_STATE_DIR the mount path of the volume context-state;
# no valueFrom and no envFrom at all, so no Secret or ConfigMap reaches the
# container's environment. Field by field, not one joined string: a URL may
# hold the separator.
workload_context_init_env() {
  local c='{.spec.template.spec.initContainers[0]'
  workload_context_deployment_is "$1" "$2" "${c}.env[*].name}" \
    "HERMES_HOME HERMES_CONTEXT_BUNDLE_URL HERMES_CONTEXT_BUNDLE_IDENTITY_FILE HERMES_CONTEXT_BUNDLE_STATE_DIR" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.env[0].value}" "/opt/data" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.env[1].value}" "$3" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.env[2].value}" "/var/run/secrets/context-bundle/token" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.env[3].value}" "/var/run/context-bundle-state" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.env[*].valueFrom}" "" || return 1
  workload_context_deployment_is "$1" "$2" "${c}.envFrom}" ""
}

# workload_context_volume NS DEPLOYMENT AUDIENCE: the pod's volume
# context-identity is projected from exactly one source, a ServiceAccount
# token with the path token, the audience AUDIENCE and 600 s of life. The
# whole list of sources is compared as the JSON kubectl prints for it (keys
# sorted), so a second source, or a second field of this one, is a mismatch.
workload_context_volume() {
  workload_context_deployment_is "$1" "$2" '{.spec.template.spec.volumes[?(@.name=="context-identity")].projected.sources}' \
    "[{\"serviceAccountToken\":{\"audience\":\"$3\",\"expirationSeconds\":600,\"path\":\"token\"}}]"
}

# workload_context_mounts NS DEPLOYMENT: the pod's volumes are exactly data,
# context-identity and context-state, the last an emptyDir without a field
# (the pod's own directory, where the script remembers a refusal; compared as
# the JSON kubectl prints for it). The init container mounts exactly data at
# /opt/data, context-identity at /var/run/secrets/context-bundle, read-only,
# and context-state at /var/run/context-bundle-state, which it writes to; and
# the agent container (the pod's only other one, by
# workload_context_agent_clean) mounts data and nothing else, so neither the
# token nor the record of a refusal is within its reach.
workload_context_mounts() {
  local m='{.spec.template.spec.initContainers[0].volumeMounts'
  workload_context_deployment_is "$1" "$2" '{.spec.template.spec.volumes[*].name}' "data context-identity context-state" || return 1
  workload_context_deployment_is "$1" "$2" '{.spec.template.spec.volumes[?(@.name=="context-state")].emptyDir}' "{}" || return 1
  workload_context_deployment_is "$1" "$2" "${m}[*].name}" "data context-identity context-state" || return 1
  workload_context_deployment_is "$1" "$2" "${m}[*].mountPath}" "/opt/data /var/run/secrets/context-bundle /var/run/context-bundle-state" || return 1
  workload_context_deployment_is "$1" "$2" "${m}[?(@.name==\"context-identity\")].readOnly}" "true" || return 1
  workload_context_deployment_is "$1" "$2" "${m}[?(@.name==\"context-state\")].readOnly}" "" || return 1
  workload_context_deployment_is "$1" "$2" '{.spec.template.spec.containers[*].volumeMounts[*].name}' "data"
}

# workload_context_no_bundle_secret NS XR TARGET_NS: nothing holds a bundle
# token. Of the Objects composed from XR exactly one carries a Secret, the env
# Secret's <XR>-secret; XR composed no Secret of its own in NS; TARGET_NS holds
# exactly one Secret, <XR>-env; and no Secret in either namespace has a key
# that names the bundle (key names only, no value is read). Every read must
# succeed, and the key lists must not be empty (both namespaces hold a Secret
# by then), so a dead API server cannot pass as "none".
workload_context_no_bundle_secret() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") out n
  out="$("${k[@]}" -n "$1" get object.kubernetes.m.crossplane.io -l "crossplane.io/composite=$2" \
    -o 'jsonpath={range .items[?(@.spec.forProvider.manifest.kind=="Secret")]}{.metadata.name}{"\n"}{end}' 2>/dev/null)" || return 1
  [ "$out" = "$2-secret" ] || return 1
  workload_publish_nothing_composed "$1" "$2" || return 1
  out="$("${k[@]}" -n "$3" get secret -o name 2>/dev/null)" || return 1
  [ "$out" = "secret/$2-env" ] || return 1
  for n in "$1" "$3"; do
    out="$("${k[@]}" -n "$n" get secret \
      -o 'go-template={{range .items}}{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}{{end}}' 2>/dev/null)" || return 1
    [ -n "$out" ] || return 1
    case "$out" in *HERMES_CONTEXT_BUNDLE*) return 1 ;; esac
  done
  return 0
}

# The values of an env Secret's fixture and their base64 forms (what a
# Secret's data holds), set by workload_context_env_values for the helpers
# below. Fake values, and still never printed and never an argument of a
# process.
_workload_context_plain=() _workload_context_b64=()
# workload_context_env_values SECRET_FIXTURE: read every value under the
# fixture's stringData (the file's last block, one "  KEY: value" line each) by
# sed into _workload_context_plain and the base64 forms into
# _workload_context_b64, in the same order (base64 reads the value on stdin,
# from a builtin). A fixture without such a line is false, so no caller
# compares with nothing.
workload_context_env_values() {
  local v b
  _workload_context_plain=(); _workload_context_b64=()
  while IFS= read -r v; do
    [ -n "$v" ] || return 1
    b="$(printf '%s' "$v" | base64 | tr -d '\n')" || return 1
    [ -n "$b" ] || return 1
    _workload_context_plain+=("$v"); _workload_context_b64+=("$b")
  done < <(sed -n '/^stringData:$/,$s/^  [A-Z][A-Z_]*: //p' "$1")
  [ "${#_workload_context_plain[@]}" -ge 1 ]
}

# workload_context_has_any TEXT FORM: TEXT holds at least one of those values,
# in the FORM plain, b64 or either. Compared with builtins. Call it only after
# workload_context_env_values returned 0 (without values the answer is "no").
workload_context_has_any() {
  local v
  if [ "$2" != b64 ]; then
    for v in "${_workload_context_plain[@]}"; do case "$1" in *"$v"*) return 0 ;; esac; done
  fi
  if [ "$2" != plain ]; then
    for v in "${_workload_context_b64[@]}"; do case "$1" in *"$v"*) return 0 ;; esac; done
  fi
  return 1
}

# workload_context_spec_scoped NS XR SECRET_FIXTURE: where the env Secret's
# values are among the Objects composed from XR. provider-kubernetes writes
# what it copies by patchesFrom into the copying Object's own
# spec.forProvider.manifest.data, base64, so they cannot be absent from every
# spec; what is asserted is their scope. Each composed Object (names from
# composed_resources) is read on its own, its spec in one piece as kubectl
# prints it:
#   - <XR>-secret holds the base64 form of every value (it is the one copy on
#     the plane outside the two Secrets);
#   - no other Object (the Deployment's manifest, the ServiceAccount, the
#     namespace, the pvc, the service) holds the base64 form of any;
#   - no Object at all holds a plain form;
#   - the Deployment's Object names <XR>-env (the Secret its agent takes its
#     environment from), so an empty or cut-off read does not pass.
# A failed or empty read of any Object, or a list without the env Secret's or
# the Deployment's, is false. The values are compared with builtins
# (workload_context_env_values), never printed.
workload_context_spec_scoped() {
  local list name crn spec v holder=0 dep=0
  workload_context_env_values "$3" || return 1
  list="$(composed_resources "$BIN/kubectl" "$KC" "$1" "$2" object.kubernetes.m.crossplane.io)" || return 1
  [ -n "$list" ] || return 1
  while read -r name crn; do
    [ -n "$name" ] || continue
    spec="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io "$name" -o 'jsonpath={.spec}' 2>/dev/null)" || return 1
    [ -n "$spec" ] || return 1
    if [ "$name" = "$2-secret" ]; then
      ! workload_context_has_any "$spec" plain || return 1
      for v in "${_workload_context_b64[@]}"; do case "$spec" in *"$v"*) ;; *) return 1 ;; esac; done
      holder=1
    else
      ! workload_context_has_any "$spec" either || return 1
    fi
    if [ "$crn" = deployment ]; then
      case "$spec" in *"\"$2-env\""*) dep=1 ;; *) return 1 ;; esac
    fi
  done <<<"$list"
  [ "$holder" = 1 ] && [ "$dep" = 1 ]
}

# What workload_context_object_encrypted read, for the caller's message after
# a FAIL (check silences the helper): the first 24 bytes of the stored value,
# unprintable bytes shown as '?', or nothing when the key could not be read.
# The stated exception to "values are never printed": those bytes are where
# the encryption header belongs, of a value that just failed the check, as the
# "secrets are encrypted at rest" check prints them for its Secret.
_workload_context_stored=""
# workload_context_object_encrypted NS XR SECRET_FIXTURE: the Object
# <XR>-secret, whose spec holds the env Secret's values, is encrypted at rest.
# Its etcd key, /registry/kubernetes.m.crossplane.io/objects/NS/<XR>-secret
# (group, plural, namespace, name: the layout of every namespaced custom
# resource), is read once with ectl; the stored value must start with
# k8s:enc:secretbox:v1: and hold none of them, plain or base64.
# It is binary and a shell variable cannot hold it, so the one read is
# kept as base64 (never written to a file): 21 bytes are seven groups of three,
# so a value starts with the header exactly when its base64 starts with the
# header's base64, and the search for the two forms is made on the decoded
# bytes, the patterns handed to grep through a file descriptor from a builtin.
# grep -c, not -q: it reads its whole input, so no pipe is closed early under
# pipefail. A key that is missing or cannot be read is false.
workload_context_object_encrypted() {
  local key="/registry/kubernetes.m.crossplane.io/objects/$1/$2-secret" val pre n
  _workload_context_stored=""
  workload_context_env_values "$3" || return 1
  val="$(ectl get "$key" --print-value-only 2>/dev/null | base64 | tr -d '\n')" || return 1
  [ -n "$val" ] || return 1
  _workload_context_stored="$(printf '%s' "${val:0:32}" | base64 -d 2>/dev/null | LC_ALL=C tr -c '[:print:]' '?')" || _workload_context_stored=""
  pre="$(printf 'k8s:enc:secretbox:v1:' | base64 | tr -d '\n')" || return 1
  case "$val" in "$pre"*) ;; *) return 1 ;; esac
  n="$(printf '%s' "$val" | base64 -d 2>/dev/null \
    | LC_ALL=C grep -caF -f <(printf '%s\n' "${_workload_context_plain[@]}" "${_workload_context_b64[@]}"))" || true
  [ "$n" = 0 ]
}

# workload_context_status_clean NS XR SECRET_FIXTURE: what the Object
# <XR>-secret reports of the target's copy. status.atProvider.manifest
# must be there and be a Secret (an Object that has no observation yet, or a
# failed read, is false: the caller waits), and, read in one piece, must hold
# none of the env Secret's values, plain or base64: the supervisor starts
# provider-kubernetes with --sanitize-secrets, which is expected to redact the
# data of an observed Secret in the status (and does nothing for the spec, see
# workload_context_spec_scoped). Compared with builtins, never printed.
workload_context_status_clean() {
  local kind st
  workload_context_env_values "$3" || return 1
  kind="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io "$2-secret" \
    -o 'jsonpath={.status.atProvider.manifest.kind}' 2>/dev/null)" || return 1
  [ "$kind" = Secret ] || return 1
  st="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io "$2-secret" \
    -o 'jsonpath={.status.atProvider.manifest}' 2>/dev/null)" || return 1
  [ -n "$st" ] || return 1
  ! workload_context_has_any "$st" either
}

# workload_context_objects_unreadable KUBECONFIG NS [KUBECTL ARGS...]: the
# identity of KUBECONFIG may neither get nor list provider-kubernetes Objects
# in NS, asked with its own credentials (reader_can_i: a "no" is read from the
# answer, so an unreachable API server or an unreadable kubeconfig is false).
# The Object <xr>-secret holds the env Secret's values in its spec, so this
# is what keeps them from an identity that cannot read Secrets either.
workload_context_objects_unreadable() {
  local kc="$1" ns="$2"; shift 2
  reader_can_i no "$BIN/kubectl" "$kc" "$@" get objects.kubernetes.m.crossplane.io -n "$ns" \
    && reader_can_i no "$BIN/kubectl" "$kc" "$@" list objects.kubernetes.m.crossplane.io -n "$ns"
}

# workload_context_agent_clean NS DEPLOYMENT ENV_SECRET: the identity token
# stays out of the agent. The Deployment's only container is hermes, its
# envFrom names ENV_SECRET alone (no second Secret, no ConfigMap), and nothing
# in the whole container, read as kubectl prints the object, mentions the
# volume context-identity, a path under /var/run/secrets, the volume
# context-state or its path, or a variable of the init container. A read that
# fails or comes back empty is false.
workload_context_agent_clean() {
  local c
  workload_context_deployment_is "$1" "$2" \
    '{.spec.template.spec.containers[*].name}|{.spec.template.spec.containers[0].envFrom[*].secretRef.name}|{.spec.template.spec.containers[0].envFrom[*].configMapRef.name}' \
    "hermes|$3|" || return 1
  c="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" -o 'jsonpath={.spec.template.spec.containers[0]}' 2>/dev/null)" || return 1
  [ -n "$c" ] || return 1
  case "$c" in *context-identity*|*/var/run/secrets*|*context-state*|*/var/run/context-bundle-state*|*HERMES_CONTEXT_BUNDLE*) return 1 ;; esac
  return 0
}

# workload_context_absent NS XR TARGET_NS: a hermes Workload without
# spec.hermes.contextBundle got nothing of it: its Deployment has no
# initContainers, names no service account (so the pod is the namespace's
# default one) and has the one volume data, there is no Object
# <XR>-serviceaccount and no ServiceAccount XR, and its Objects are the six of
# the preset with a host. Every read must succeed (--ignore-not-found turns
# "absent" into an empty answer), so a dead API server cannot pass as "none".
workload_context_absent() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") out
  out="$("${k[@]}" -n "$3" get deployment "$2" \
    -o 'jsonpath={.spec.template.spec.initContainers}|{.spec.template.spec.serviceAccountName}|{.spec.template.spec.volumes[*].name}' 2>/dev/null)" || return 1
  [ "$out" = "||data" ] || return 1
  out="$("${k[@]}" -n "$1" get object.kubernetes.m.crossplane.io "$2-serviceaccount" --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ] || return 1
  out="$("${k[@]}" -n "$3" get serviceaccount "$2" --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ] || return 1
  out="$(composed_resources "$BIN/kubectl" "$KC" "$1" "$2" object.kubernetes.m.crossplane.io | cut -d' ' -f2 | sort | tr '\n' ' ')" || return 1
  [ "$out" = "deployment ingress namespace pvc secret service " ]
}

# workload_context_tree DIR: print what DIR holds, for a before-and-after
# comparison: one line per entry below it, sorted by path: a symbolic link
# with its target (listed, never followed), a regular file with its mode and
# sha256, a directory with its mode. Paths are relative to DIR, so two copies
# of one tree print the same. Only find options every find has (the one on
# this host has no -printf), with stat and readlink for the rest.
#
# All or nothing: the listing is built in a variable and printed only once it
# is whole, so no caller compares a partial one. False, with nothing on stdout
# and the reason (a path, never a content) on stderr, when DIR cannot be
# entered; when find or sort fails (their output is collected and their status
# read before the loop: a pipeline into the loop would report the loop's
# status and hide theirs); when readlink, stat or sha256sum fails or answers
# something that is not a target, a mode or a digest; or when an entry is gone
# by the time it is looked at. An empty DIR is an empty listing and true: the
# callers are the ones that refuse an empty .before.
workload_context_tree() {
  ( bad() { printf 'workload_context_tree: %s\n' "$*" >&2; exit 1; }
    cd "$1" || exit 1
    found="$(find . -mindepth 1)" || bad "find failed in $1"
    [ -n "$found" ] || exit 0
    sorted="$(LC_ALL=C sort <<< "$found")" || bad "sort failed on the entries of $1"
    [ -n "$sorted" ] || bad "sort printed nothing for the entries of $1"
    out=""
    while IFS= read -r p; do
      if [ -L "$p" ]; then
        t="$(readlink "$p")" || bad "readlink failed on $1/$p"
        [ -n "$t" ] || bad "readlink printed no target for $1/$p"
        out+="l $p -> $t"$'\n'
      elif [ -f "$p" ]; then
        h="$(sha256sum < "$p")" || bad "sha256sum failed on $1/$p"
        h="${h%% *}"
        [[ "$h" =~ ^[0-9a-f]{64}$ ]] || bad "sha256sum printed no digest for $1/$p"
        m="$(stat -c %a "$p")" || bad "stat failed on $1/$p"
        [[ "$m" =~ ^[0-7]+$ ]] || bad "stat printed no mode for $1/$p"
        out+="f $m $p $h"$'\n'
      elif [ -d "$p" ]; then
        m="$(stat -c %a "$p")" || bad "stat failed on $1/$p"
        [[ "$m" =~ ^[0-7]+$ ]] || bad "stat printed no mode for $1/$p"
        out+="d $m $p"$'\n'
      elif [ -e "$p" ]; then
        out+="o $p"$'\n'
      else
        bad "$1/$p was listed by find and is gone"
      fi
    done <<< "$sorted"
    printf '%s' "$out" )
}

# workload_context_keys_public KC CTX CHECKER: hack/cluster-identity-keys.sh,
# run with the kubeconfig KC, exits 0 and leaves in CTX/plane.keys an issuer
# and at least one key with public members only (CHECKER, context-identity-check.py,
# refuses any other file with "refused: keys"; it is given an empty token
# here, so "refused: malformed" is the answer to a good file). Run through
# bash, so it does not depend on the file's mode. What it said on stderr is in
# CTX/plane.keys.err.
workload_context_keys_public() {
  : > "$2/empty.token" || return 1
  KUBECTL="$BIN/kubectl" bash "${REPO}/hack/cluster-identity-keys.sh" --kubeconfig "$1" \
    > "$2/plane.keys" 2> "$2/plane.keys.err" || return 1
  [ -s "$2/plane.keys" ] || return 1
  [ "$(python3 -I "$3" "$2/empty.token" "$2/plane.keys" - - 0 2>/dev/null)" = "refused: malformed" ]
}

# workload_context_keys_refuse KC CTX: the same script against a stand-in for
# kubectl that prints canned documents, so that what a healthy cluster never
# answers can be shown: an RSA key with its private member d, a symmetric key,
# an empty key list and a key set that cannot be read must each end in exit 1
# with nothing on stdout and without the made-up private value on stderr. The
# same key without d must pass, so the refusals are about what was changed.
workload_context_keys_refuse() {
  local d="$2/keys-stub" c rc pub='"use":"sig","kty":"RSA","kid":"probe","alg":"RS256","n":"AQAB","e":"AQAB"'
  mkdir "$d" || return 1
  # The last argument is the path asked for. No jwks file: cat fails, and so
  # does the read.
  printf '%s\n' '#!/usr/bin/env bash' 'case "${!#}" in' \
    '  */openid-configuration) printf "%s" "{\"issuer\":\"https://issuer.probe.invalid\"}" ;;' \
    '  *) cat "${0%/*}/jwks" ;;' 'esac' > "$d/kubectl" && chmod 700 "$d/kubectl" || return 1
  for c in good private symmetric empty unreadable; do
    case "$c" in
      good)       printf '{"keys":[{%s}]}' "$pub" > "$d/jwks" ;;
      private)    printf '{"keys":[{%s,"d":"probe-private-value"}]}' "$pub" > "$d/jwks" ;;
      symmetric)  printf '{"keys":[{"kty":"oct","kid":"probe","k":"probe-private-value"}]}' > "$d/jwks" ;;
      empty)      printf '{"keys":[]}' > "$d/jwks" ;;
      unreadable) rm "$d/jwks" ;;
    esac || return 1
    rc=0
    KUBECTL="$d/kubectl" bash "${REPO}/hack/cluster-identity-keys.sh" --kubeconfig "$1" > "$d/out" 2> "$d/err" || rc=$?
    if [ "$c" = good ]; then
      [ "$rc" = 0 ] && [ -s "$d/out" ] || return 1
    else
      [ "$rc" = 1 ] && [ ! -s "$d/out" ] && [ -s "$d/err" ] || return 1
    fi
    case "$(cat "$d/out" "$d/err")" in *probe-private-value*) return 1 ;; esac
  done
  return 0
}

# workload_context_mint NS SERVICEACCOUNT AUDIENCE OUT: ask the plane for a
# token of SERVICEACCOUNT for AUDIENCE, 600 s of life, as the kubelet would for
# the projected volume (the same TokenRequest API, without a pod to bind it
# to). It goes to the file OUT and nowhere else; kubectl's complaint, if any,
# to OUT.err.
workload_context_mint() {
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" create token "$2" --audience "$3" --duration 600s > "$4" 2> "$4.err" && [ -s "$4" ]
}

# workload_context_identity_is WANT NAME NS SERVICEACCOUNT AUDIENCE CTX CHECKER:
# CHECKER's verdict on the token in CTX/NAME.token is the line WANT, when the
# token is judged against CTX/plane.keys as a server for AUDIENCE that expects
# the subject system:serviceaccount:NS:SERVICEACCOUNT and 600 s of life. The
# verdict (a word or two, nothing of the token) is kept in CTX/NAME.verdict.
workload_context_identity_is() {
  python3 -I "$7" "$6/$2.token" "$6/plane.keys" "$5" "system:serviceaccount:$3:$4" 600 > "$6/$2.verdict" 2>/dev/null || true
  [ "$(cat "$6/$2.verdict" 2>/dev/null)" = "$1" ]
}

# workload_context_identity_good NS SERVICEACCOUNT AUDIENCE CTX CHECKER: a
# token minted on the plane for AUDIENCE passes that server's checks.
workload_context_identity_good() {
  workload_context_mint "$1" "$2" "$3" "$4/plane.token" || return 1
  workload_context_identity_is ok plane "$1" "$2" "$3" "$4" "$5"
}

# workload_context_identity_refused NS SERVICEACCOUNT AUDIENCE CTX CHECKER: a
# token of the same ServiceAccount minted for another audience is refused for
# its audience (so after its signature and issuer passed), and the good token
# with that other token's signature is refused for its signature (so the
# signature is what the first check rests on). Pieces joined by builtins.
workload_context_identity_refused() {
  local a b
  workload_context_mint "$1" "$2" https://other.probe.invalid "$4/other.token" || return 1
  workload_context_identity_is "refused: audience" other "$1" "$2" "$3" "$4" "$5" || return 1
  a="$(<"$4/plane.token")" && b="$(<"$4/other.token")" || return 1
  printf '%s.%s' "${a%.*}" "${b##*.}" > "$4/spliced.token" || return 1
  workload_context_identity_is "refused: signature" spliced "$1" "$2" "$3" "$4" "$5"
}

# workload_context_bundle_runs CTX PORT STUB [SLOW]: start the
# HTTPS stub (STUB, hack/fixtures/workload/context-bundle-stub.py) on
# 127.0.0.1:PORT and run the init container's script, CTX/context-bundle.py as
# extracted from the rendered Deployment, twenty-two times against it with the
# host's python3 (twenty-three when SLOW is 1), each time as the pod starts
# it: python3 -I -c with the script as the argument (it is no secret). It
# asserts nothing about the runs: each leaves CTX/<run>.out (stdout and
# stderr), CTX/<run>.rc (exit status) and CTX/<run>.requests (what the stub
# saw during it) for the checks to read once the stub is gone; CTX/url holds
# the bundle URL the runs used (not a secret) and CTX/<dir>.before what
# workload_context_tree printed for <dir> before the run that must leave it
# alone. home-t and state-t are used by three runs in a row, so their listings
# are also taken after each of them (CTX/home-t.after-t and .after-u,
# CTX/state-t.after-t, .after-u and .after-v). Returns 1, with the reason in
# CTX/setup.err, when the certificate, the stub or a home directory could not
# be made, or the stub died on the way.
#
# The runs, in order (the five that fail on a 404 or a 302 cost about 4 s
# each: three attempts, 2 s apart). "outside-<x>" is a directory beside the
# homes, never under one:
#   run-a  the stub serves "bundle-one"; empty home-a (kept as home-a.after-a)
#   run-b  system_prompt.md answers 404; empty home-b
#   run-c  the stub serves "bundle-two", the script has the wrong token; home-a
#          again (kept as home-a.after-c)
#   run-d  every file answers 302 to a path that would answer 200; empty home-d
#   run-e  the URL is http://; empty home-e
#   run-f  the URL is another one (the bundle's with -moved appended, where the
#          stub answers 404); home-f, a copy of home-a.after-a
#   run-g  the stub serves "bundle-two"; home-a again
#   run-h  the stub serves "bundle-two"; home-h, whose context is a symbolic
#          link to outside-h, a copy of the context directory run-a wrote (so
#          a marker of this very URL can be reached through the link)
#   run-i  the stub serves "bundle-two"; home-i, a copy of home-a.after-a whose
#          SOUL.md is a symbolic link to the file outside-i/target
#   run-j  the stub serves "bundle-two"; home-j, empty but for
#          .SOUL.md.bundle-tmp (the script's temporary name for SOUL.md), a
#          symbolic link to the file outside-j/target
#   run-k  HERMES_CONTEXT_BUNDLE_IDENTITY_FILE is not set; empty home-k
#   run-l  it names a file that is not there; home-l, a copy of home-a.after-a
#   run-m  it names an empty file; empty home-m
#   run-n  the token in the file has a line break inside; empty home-n
#   run-o  the token in the file is longer than 16 KiB, of allowed characters
#          only; empty home-o
#   run-p  the file holds the wrong token, and the stub (mode rotate) puts the
#          right one in its place while it refuses the first request; empty
#          home-p. The stub answers 200 to the right token in all of k to p, so
#          only the script stands between a bad file and a request.
#   run-q  the stub (mode refuse) answers 403 to the right token; home-q, a
#          copy of home-a.after-a, so the marker records this very URL and
#          any other failure would keep the files and exit 0
#   run-r  the same 403; empty home-r. Neither run is tried again by the
#          script, so both cost no pause.
#   run-s  SLOW only: the stub sends the headers of SOUL.md and then one byte
#          every 2 s for 45 s, past the script's 30 s deadline; empty home-s.
#          Three attempts, so about 100 s.
#   run-t  the 403 of run-q again, on home-t, another copy of home-a.after-a,
#          and now with HERMES_CONTEXT_BUNDLE_STATE_DIR at the empty directory
#          state-t, as the pod's volume context-state gives the script one.
#          No run before this one has the variable.
#   run-u  the same home and the same state directory, as when the kubelet
#          starts the container again in the same pod; the stub (mode missing)
#          answers 404 for SOUL.md to the right token, a failure that keeps
#          the files and exits 0 where no refusal went before (as the 404 of
#          run-c does)
#   run-v  the same two again; the stub serves "bundle-two"
#   run-w  the stub (mode refuse with a file name) answers 200 for SOUL.md and
#          soul.md and 403 for system_prompt.md; home-w, a copy of
#          home-a.after-a; no state directory
#
# The body is a subshell, so the stub's lifetime is this function's: the EXIT
# trap stops it, by its own pid and nothing else, on every way out (a failed
# step, the end, a signal to verify), and the stub ends by itself once this
# shell is gone, should the shell be KILLed. The subshell also drops the
# harness's secrets and any proxy setting from the environment the stub and
# the script inherit, and makes its files with umask 077.
#
# The tokens are fake literals (the one the stub expects only has the shape of
# a JWT, three parts of allowed characters), and still never an argument of a
# process: builtins write them into files, the stub opens its own and the
# script is told a file's path, as in the pod. CTX/token.patterns holds one
# telling piece of each, for workload_context_no_token.
# SSL_CERT_FILE makes the stub's self-signed certificate the only trust root
# of the script's TLS verification, which stays on.
workload_context_bundle_runs() (
  ctx="$1"; port="$2"; stub="$3"; slow="${4:-}"
  url="https://127.0.0.1:${port}${WORKLOAD_CONTEXT_PATH}"
  stub_pid=""
  fail() { printf '%s\n' "$*" > "$ctx/setup.err"; exit 1; }
  # What a preparation step printed last (cp, ln, find: paths, never a value).
  why() { tail -n 1 "$ctx/prep.err" 2>/dev/null | cut -c1-200; }
  stop_stub() {
    [ -n "$stub_pid" ] || return 0
    kill "$stub_pid" 2>/dev/null || true
    wait "$stub_pid" 2>/dev/null || true
    stub_pid=""
  }
  trap stop_stub EXIT
  trap 'exit 130' INT TERM HUP
  umask 077
  unset RAILWAY_TOKEN DIGITALOCEAN_TOKEN CONTROL_PLANE_ENCRYPTION_KEY CONTROL_PLANE_DASHBOARD_PASSWORD \
    http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY SSL_CERT_DIR HERMES_CONTEXT_BUNDLE_IDENTITY_FILE \
    HERMES_CONTEXT_BUNDLE_STATE_DIR
  export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1

  [ -n "${WORKLOAD_CONTEXT_PATH}" ] || fail "the bundle's path is not set (workload_context_bundle_probe derives it from the fixture's url)"
  mkdir "$ctx/stub" "$ctx/home-a" "$ctx/home-b" "$ctx/home-d" "$ctx/home-e" "$ctx/home-h" "$ctx/home-j" \
    "$ctx/home-k" "$ctx/home-m" "$ctx/home-n" "$ctx/home-o" "$ctx/home-p" "$ctx/home-r" "$ctx/outside-i" "$ctx/outside-j" \
    "$ctx/state-t" \
    || fail "could not make the stub's state directory and the script's home and state directories under ${ctx}"
  # The script as one string, the argument of python3 -I -c in every run, as in
  # the pod. It is the Composition's text, not a secret, and far below the
  # size one argument may have.
  script="$(cat "$ctx/context-bundle.py" 2>/dev/null)" && [ -n "$script" ] \
    || fail "the extracted script ${ctx}/context-bundle.py could not be read"
  printf '%s' "$url" > "$ctx/url"
  # stub/identity is the file run-p reads and the stub replaces; large.token is
  # 18 bytes a thousand times, past the script's 16384.
  { printf '%s' fake-header.fake-context-bundle-token-for-harness.fake-signature > "$ctx/stub/token" \
    && printf '%s' probe-wrong-token > "$ctx/wrong.token" \
    && cp "$ctx/wrong.token" "$ctx/stub/identity" \
    && : > "$ctx/empty.token" \
    && printf 'probe-broken-token.first\nsecond.part' > "$ctx/broken.token" \
    && printf 'probe-large-token.%.0s' {1..1000} > "$ctx/large.token" \
    && printf '%s\n' fake-context-bundle-token-for-harness probe-wrong-token probe-broken-token probe-large-token > "$ctx/token.patterns"; } 2>"$ctx/prep.err" \
    || fail "the token files could not be written under ${ctx}: $(why)"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$ctx/stub.key" -out "$ctx/stub.crt" -days 2 \
    -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 >"$ctx/openssl.log" 2>&1 \
    || fail "openssl could not make the stub's self-signed certificate (req -x509 -addext needs OpenSSL 1.1.1 or later): $(tail -n 1 "$ctx/openssl.log" 2>/dev/null | cut -c1-200)"

  python3 "$stub" "$ctx/stub" "$port" "$ctx/stub.crt" "$ctx/stub.key" "${WORKLOAD_CONTEXT_PATH}" >"$ctx/stub.log" 2>&1 &
  stub_pid=$!
  printf '%s\n' "$stub_pid" > "$ctx/stub.pid"
  i=0
  while [ ! -f "$ctx/stub/ready" ]; do
    kill -0 "$stub_pid" 2>/dev/null \
      || fail "the stub exited before it listened on 127.0.0.1:${port} (if the port is taken, set VERIFY_CONTEXT_BUNDLE_PORT to a free one): $(tail -n 1 "$ctx/stub.log" 2>/dev/null | cut -c1-200)"
    i=$((i+1))
    [ "$i" -le 50 ] || fail "the stub was not listening on 127.0.0.1:${port} after 10 s"
    sleep 0.2
  done

  # run NAME HOME URL IDENTITY_FILE MODE [STATE_DIR]: one run of the script
  # with the stub in MODE; IDENTITY_FILE is the path the script is told, or
  # "-" to leave the variable unset; STATE_DIR is what
  # HERMES_CONTEXT_BUNDLE_STATE_DIR is set to, and without it the variable
  # stays unset (so the script has nowhere to remember a refusal). The log is
  # emptied first, so NAME.requests is this run's alone. python3 -I -c is the
  # init container's command: isolated mode takes no PYTHON* variable and no
  # directory of the user or the working directory into the import path;
  # SSL_CERT_FILE is OpenSSL's variable and still read.
  run() {
    local rc=0
    printf '%s\n' "$5" > "$ctx/stub/mode"
    : > "$ctx/stub/requests.log"
    ( [ "$4" = - ] || export HERMES_CONTEXT_BUNDLE_IDENTITY_FILE="$4"
      [ -z "${6:-}" ] || export HERMES_CONTEXT_BUNDLE_STATE_DIR="$6"
      export HERMES_HOME="$2" HERMES_CONTEXT_BUNDLE_URL="$3" SSL_CERT_FILE="$ctx/stub.crt"
      exec python3 -I -c "$script" ) >"$ctx/$1.out" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$ctx/$1.rc"
    cp "$ctx/stub/requests.log" "$ctx/$1.requests"
  }
  run run-a "$ctx/home-a" "$url" "$ctx/stub/token" "serve bundle-one"
  # -p: the copies keep the modes the script gave its files, which the checks
  # read off them (home-a itself is written again by run-g).
  cp -Rp "$ctx/home-a" "$ctx/home-a.after-a" || fail "could not copy home-a after run-a"
  run run-b "$ctx/home-b" "$url" "$ctx/stub/token" "missing bundle-one system_prompt.md"
  run run-c "$ctx/home-a" "$url" "$ctx/wrong.token" "serve bundle-two"
  cp -Rp "$ctx/home-a" "$ctx/home-a.after-c" || fail "could not copy home-a after run-c"
  run run-d "$ctx/home-d" "$url" "$ctx/stub/token" "redirect bundle-one"
  run run-e "$ctx/home-e" "http://127.0.0.1:${port}${WORKLOAD_CONTEXT_PATH}" "$ctx/stub/token" "serve bundle-one"
  # The URL changed: the files and the marker of run-a, a URL the stub does
  # not serve (404, whatever the mode), the right token.
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-f" && workload_context_tree "$ctx/home-f" > "$ctx/home-f.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-f (a copy of home-a after run-a): $(why)"
  run run-f "$ctx/home-f" "${url}${WORKLOAD_CONTEXT_MOVED}" "$ctx/stub/token" "serve bundle-two"
  run run-g "$ctx/home-a" "$url" "$ctx/stub/token" "serve bundle-two"
  # Symbolic links in the script's way, as an agent that owns the volume
  # between two boots could leave them. The stub answers 200 to all three
  # runs, so only the script stands between the download and the link. The
  # links are absolute, and each outside directory is listed before its run.
  { cp -Rp "$ctx/home-a.after-a/context" "$ctx/outside-h" && ln -s "$ctx/outside-h" "$ctx/home-h/context" \
    && workload_context_tree "$ctx/outside-h" > "$ctx/outside-h.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-h (context a symbolic link to outside-h): $(why)"
  run run-h "$ctx/home-h" "$url" "$ctx/stub/token" "serve bundle-two"
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-i" && rm "$ctx/home-i/SOUL.md" \
    && printf '%s\n' "outside-i target" > "$ctx/outside-i/target" && ln -s "$ctx/outside-i/target" "$ctx/home-i/SOUL.md" \
    && workload_context_tree "$ctx/outside-i" > "$ctx/outside-i.before" \
    && workload_context_tree "$ctx/home-i" > "$ctx/home-i.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-i (SOUL.md a symbolic link to outside-i/target): $(why)"
  run run-i "$ctx/home-i" "$url" "$ctx/stub/token" "serve bundle-two"
  { printf '%s\n' "outside-j target" > "$ctx/outside-j/target" && ln -s "$ctx/outside-j/target" "$ctx/home-j/.SOUL.md.bundle-tmp" \
    && workload_context_tree "$ctx/outside-j" > "$ctx/outside-j.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-j (.SOUL.md.bundle-tmp a symbolic link to outside-j/target): $(why)"
  run run-j "$ctx/home-j" "$url" "$ctx/stub/token" "serve bundle-two"
  # Identity files the script must not send: no request in any of the five.
  # run-l on the files of a first boot, so the marker's answer is seen too.
  run run-k "$ctx/home-k" "$url" - "serve bundle-two"
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-l" && workload_context_tree "$ctx/home-l" > "$ctx/home-l.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-l (a copy of home-a after run-a): $(why)"
  [ ! -e "$ctx/none.token" ] || fail "${ctx}/none.token exists, and run-l needs a path that does not"
  run run-l "$ctx/home-l" "$url" "$ctx/none.token" "serve bundle-two"
  run run-m "$ctx/home-m" "$url" "$ctx/empty.token" "serve bundle-two"
  run run-n "$ctx/home-n" "$url" "$ctx/broken.token" "serve bundle-two"
  run run-o "$ctx/home-o" "$url" "$ctx/large.token" "serve bundle-two"
  # The token is replaced between two attempts, by the stub, so there is no
  # race to win: the new file is in place before the first answer is sent.
  run run-p "$ctx/home-p" "$url" "$ctx/stub/identity" "rotate bundle-two"
  # The server's refusal: 403 to the right token, first on the files and the
  # marker of run-a (the same URL, so only the 403 stands between this run and
  # the kept-files exit of run-c), then on an empty home.
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-q" && workload_context_tree "$ctx/home-q" > "$ctx/home-q.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-q (a copy of home-a after run-a): $(why)"
  run run-q "$ctx/home-q" "$url" "$ctx/stub/token" "refuse bundle-two"
  run run-r "$ctx/home-r" "$url" "$ctx/stub/token" "refuse bundle-two"
  if [ "$slow" = 1 ]; then
    mkdir "$ctx/home-s" || fail "could not make home-s under ${ctx}"
    run run-s "$ctx/home-s" "$url" "$ctx/stub/token" "drip bundle-one"
  fi
  # The refusal remembered: three runs on one home and one state directory,
  # which stands for the pod's volume context-state (it outlives a restart of
  # the init container, and the script is told its path). A 403, then a 404
  # that would keep the files and exit 0 had no refusal gone before, then a
  # fetch that succeeds. The home and the state directory are listed after
  # each, since the next run uses them again.
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-t" && workload_context_tree "$ctx/home-t" > "$ctx/home-t.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-t (a copy of home-a after run-a): $(why)"
  run run-t "$ctx/home-t" "$url" "$ctx/stub/token" "refuse bundle-two" "$ctx/state-t"
  { workload_context_tree "$ctx/home-t" > "$ctx/home-t.after-t" && workload_context_tree "$ctx/state-t" > "$ctx/state-t.after-t"; } 2>"$ctx/prep.err" \
    || fail "could not list home-t and state-t after run-t: $(why)"
  run run-u "$ctx/home-t" "$url" "$ctx/stub/token" "missing bundle-two SOUL.md" "$ctx/state-t"
  { workload_context_tree "$ctx/home-t" > "$ctx/home-t.after-u" && workload_context_tree "$ctx/state-t" > "$ctx/state-t.after-u"; } 2>"$ctx/prep.err" \
    || fail "could not list home-t and state-t after run-u: $(why)"
  run run-v "$ctx/home-t" "$url" "$ctx/stub/token" "serve bundle-two" "$ctx/state-t"
  workload_context_tree "$ctx/state-t" > "$ctx/state-t.after-v" 2>"$ctx/prep.err" \
    || fail "could not list state-t after run-v: $(why)"
  # A 403 for a later file: two files are downloaded before the server
  # refuses the third, and the refusal must weigh the same.
  { cp -Rp "$ctx/home-a.after-a" "$ctx/home-w" && workload_context_tree "$ctx/home-w" > "$ctx/home-w.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-w (a copy of home-a after run-a): $(why)"
  run run-w "$ctx/home-w" "$url" "$ctx/stub/token" "refuse bundle-two system_prompt.md"

  # A stub that died on the way would make "no request seen" trivially true.
  kill -0 "$stub_pid" 2>/dev/null || fail "the stub died during the runs: $(tail -n 1 "$ctx/stub.log" 2>/dev/null | cut -c1-200)"
  stop_stub
  exit 0
)

# workload_context_exit CTX RUN STATUS LAST: RUN ended with exit status STATUS
# and the last line it printed is "context-bundle: LAST".
workload_context_exit() {
  [ "$(cat "$1/$2.rc" 2>/dev/null)" = "$3" ] && [ "$(tail -n 1 "$1/$2.out" 2>/dev/null)" = "context-bundle: $4" ]
}

# workload_context_requests_at CTX RUN PATH ENTRY...: the stub's log of RUN
# holds exactly the ENTRYs, in order, and nothing else. An ENTRY is "<file>
# auth=<ok|bad|none> <status>" for a GET of PATH/<file>; with no ENTRY the log
# must be there and empty.
workload_context_requests_at() {
  local ctx="$1" run="$2" path="$3" want="" e
  shift 3
  for e in "$@"; do want="${want}GET ${path}/${e}"$'\n'; done
  [ -f "$ctx/$run.requests" ] && [ "$(cat "$ctx/$run.requests")" = "${want%$'\n'}" ]
}

# workload_context_requests CTX RUN ENTRY...: the same for the bundle's own
# path, where every run but run-f asks.
workload_context_requests() {
  local ctx="$1" run="$2"
  shift 2
  workload_context_requests_at "$ctx" "$run" "${WORKLOAD_CONTEXT_PATH}" "$@"
}

# workload_context_requests_all CTX RUN: the stub answered 200 to all four
# files of RUN, once each, in the script's order, each with the bearer token.
workload_context_requests_all() {
  workload_context_requests "$1" "$2" "SOUL.md auth=ok 200" "soul.md auth=ok 200" "system_prompt.md auth=ok 200" "doctrine.md auth=ok 200"
}

# workload_context_url_digest URL: print the sha256 of URL as the script
# records it in the marker (64 lower-case hex over the URL's bytes, fed to
# sha256sum on stdin from a builtin). False when no such digest comes back.
workload_context_url_digest() {
  local d
  d="$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)" || return 1
  [[ "$d" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$d"
}

# workload_context_marker HOME URL: the marker HOME/context/.bundle-fetched is
# a regular file of mode 644 with exactly two lines and nothing else (98
# bytes): a UTC timestamp as %Y-%m-%dT%H:%M:%SZ, then "url-sha256: " and the
# digest of URL, computed here (workload_context_url_digest).
workload_context_marker() {
  local f="$1/context/.bundle-fetched" want l1="" l2=""
  [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %a "$f")" = 644 ] || return 1
  want="$(workload_context_url_digest "$2")" || return 1
  [ "$(wc -l < "$f")" -eq 2 ] && [ "$(wc -c < "$f")" -eq 98 ] || return 1
  { IFS= read -r l1 && IFS= read -r l2; } < "$f" || return 1
  [[ "$l1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  [ "$l2" = "url-sha256: ${want}" ]
}

# workload_context_written HOME LABEL URL: HOME is what one successful run
# from URL leaves: SOUL.md, and soul.md, system_prompt.md and doctrine.md
# under context/, each a regular file of mode 644 holding the line the stub
# serves for LABEL; the marker as workload_context_marker says; and nothing
# else under HOME (six entries with the directory), so no .bundle-tmp name
# either.
workload_context_written() {
  local home="$1" label="$2" n f
  for n in ${WORKLOAD_CONTEXT_FILES}; do
    f="$home/context/$n"; [ "$n" != SOUL.md ] || f="$home/SOUL.md"
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$(cat "$f")" = "$label $n" ] && [ "$(stat -c %a "$f")" = 644 ] || return 1
  done
  workload_context_marker "$home" "$3" || return 1
  [ -z "$(find "$home" -name '*.bundle-tmp')" ] || return 1
  [ "$(find "$home" -mindepth 1 | wc -l)" -eq 6 ]
}

# workload_context_untouched HOME: the script wrote nothing at all into HOME.
workload_context_untouched() { [ -d "$1" ] && [ -z "$(ls -A "$1")" ]; }

# workload_context_tree_same CTX DIR: CTX/DIR is what it was when the runs
# listed it into CTX/DIR.before (workload_context_tree: every entry with its
# type, mode and link target, every file's sha256), so nothing in it was
# changed, added or removed. A listing that is missing or empty, on either
# side, or that could not be made or read in full, is false.
workload_context_tree_same() {
  local now before
  [ -s "$1/$2.before" ] || return 1
  before="$(cat "$1/$2.before" 2>/dev/null)" || return 1
  now="$(workload_context_tree "$1/$2" 2>/dev/null)" || return 1
  [ -n "$before" ] && [ -n "$now" ] && [ "$now" = "$before" ]
}

# workload_context_outside_intact CTX DIR: the directory CTX/DIR, which is
# under no home, is unchanged and gained no entry (workload_context_tree_same)
# and holds nothing of what the stub served in the symbolic-link runs (the
# label bundle-two, in any file below it). grep must answer 1, "read it all,
# no match": a 2 (a file it could not read) is false, not "no match".
workload_context_outside_intact() {
  local rc=0
  workload_context_tree_same "$1" "$2" || return 1
  grep -rqF bundle-two "$1/$2" 2>/dev/null || rc=$?
  [ "$rc" = 1 ]
}

# The verdicts on the runs of workload_context_bundle_runs, one per check of
# workload_context_bundle_probe; CTX is their only argument. The URL the runs
# used is read from CTX/url.

# run-a: exit 0, four files fetched at the first attempt, written as
# workload_context_written says (the marker's two lines and its digest of the
# run's URL included), and the stub saw the four paths once each, in the
# script's order, each with the expected bearer header.
workload_context_first_fetch() {
  workload_context_exit "$1" run-a 0 "fetched and wrote 4 files" || return 1
  [ "$(grep -cE '^context-bundle: [A-Za-z_.]+: HTTP 200, [0-9]+ bytes \(attempt 1 of 3\)$' "$1/run-a.out")" = 4 ] || return 1
  [ -s "$1/url" ] || return 1
  workload_context_written "$1/home-a.after-a" bundle-one "$(cat "$1/url")" || return 1
  workload_context_requests_all "$1" run-a
}

# run-b: the third file answered 404 three times, the fourth was not asked
# for, the two that had been downloaded were not written, exit 1.
workload_context_first_failure() {
  workload_context_exit "$1" run-b 1 "first fetch failed and there is nothing to keep" || return 1
  grep -qxF "context-bundle: system_prompt.md: failed: HTTP 404 (3 attempts)" "$1/run-b.out" || return 1
  grep -qxF "context-bundle: doctrine.md: not fetched (an earlier file failed)" "$1/run-b.out" || return 1
  workload_context_untouched "$1/home-b" || return 1
  workload_context_requests "$1" run-b "SOUL.md auth=ok 200" "soul.md auth=ok 200" \
    "system_prompt.md auth=ok 404" "system_prompt.md auth=ok 404" "system_prompt.md auth=ok 404"
}

# run-c: the stub refused the wrong token (404) three times on the first file;
# the home of run-a has the marker and the marker records this same URL, so
# exit 0, and every file in it, the marker included, is byte for byte what
# run-a left (still "bundle-one", though the stub would have served
# "bundle-two" to the right token).
workload_context_kept() {
  workload_context_exit "$1" run-c 0 "fetch failed; the files already on the volume are kept" || return 1
  grep -qxF "context-bundle: SOUL.md: failed: HTTP 404 (3 attempts)" "$1/run-c.out" || return 1
  diff -r "$1/home-a.after-a" "$1/home-a.after-c" >/dev/null 2>&1 || return 1
  workload_context_written "$1/home-a.after-c" bundle-one "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_requests "$1" run-c "SOUL.md auth=bad 404" "SOUL.md auth=bad 404" "SOUL.md auth=bad 404"
}

# run-f: the same files and marker, but the URL is another one and the fetch
# from it fails (404 three times on the first file, with the right token): the
# marker's digest is not this URL's, so the files are not kept as this
# bundle's (the one line, exit 1), and nothing is deleted or changed: home-f
# is entry for entry and hash for hash what it was, still the four files of
# "bundle-one" and the marker of the first URL.
workload_context_url_changed() {
  local p="${WORKLOAD_CONTEXT_PATH}${WORKLOAD_CONTEXT_MOVED}"
  workload_context_exit "$1" run-f 1 "fetch failed and the files on the volume are from another bundle URL; nothing is kept" || return 1
  grep -qxF "context-bundle: SOUL.md: failed: HTTP 404 (3 attempts)" "$1/run-f.out" || return 1
  workload_context_tree_same "$1" home-f || return 1
  workload_context_written "$1/home-f" bundle-one "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_requests_at "$1" run-f "$p" "SOUL.md auth=ok 404" "SOUL.md auth=ok 404" "SOUL.md auth=ok 404"
}

# run-d: three 302 answers, none followed: the log is those three requests and
# holds no request for the redirect's target (which would have answered 200),
# nothing was written, exit 1.
workload_context_redirect() {
  workload_context_exit "$1" run-d 1 "first fetch failed and there is nothing to keep" || return 1
  grep -qxF "context-bundle: SOUL.md: failed: HTTP 302 (3 attempts)" "$1/run-d.out" || return 1
  workload_context_untouched "$1/home-d" || return 1
  workload_context_requests "$1" run-d "SOUL.md auth=ok 302" "SOUL.md auth=ok 302" "SOUL.md auth=ok 302" || return 1
  ! grep -q redirect-target "$1/run-d.requests"
}

# run-e: an http:// URL is refused by the script itself: its message, exit 1
# on the empty home, nothing written, and the stub (alive: run-g follows) saw
# no request at all.
workload_context_http() {
  workload_context_exit "$1" run-e 1 "first fetch failed and there is nothing to keep" || return 1
  grep -qxF "context-bundle: HERMES_CONTEXT_BUNDLE_URL does not start with https://" "$1/run-e.out" || return 1
  workload_context_untouched "$1/home-e" || return 1
  workload_context_requests "$1" run-e
}

# run-g: a second successful fetch replaces what the first wrote: home-a now
# holds "bundle-two" in all four files, a marker, and nothing else.
workload_context_replaced() {
  workload_context_exit "$1" run-g 0 "fetched and wrote 4 files" || return 1
  workload_context_written "$1/home-a" bundle-two "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_requests_all "$1" run-g
}

# The three symbolic-link runs. In each the stub answered 200 to all four
# files (asserted from its log), so the download succeeded and the script
# alone decided what was written. What each must show is what the script
# defines for it, read from the script, and in every case that the directory
# outside the home is untouched (workload_context_outside_intact).

# run-h: context is a symbolic link to a directory outside the home that
# holds a marker of this very URL. The script refuses to write ("context is a
# symbolic link"), does not read the marker through the link either, and so
# keeps nothing: the "another bundle URL" line, exit 1. The home still holds
# the link and nothing else.
workload_context_link_context() {
  workload_context_exit "$1" run-h 1 "fetch failed and the files on the volume are from another bundle URL; nothing is kept" || return 1
  grep -qxF "context-bundle: refused to write: context is a symbolic link" "$1/run-h.out" || return 1
  workload_context_outside_intact "$1" outside-h || return 1
  [ -L "$1/home-h/context" ] && [ "$(find "$1/home-h" -mindepth 1 | wc -l)" -eq 1 ] || return 1
  workload_context_requests_all "$1" run-h
}

# run-i: SOUL.md is a symbolic link to a file outside the home, on a volume
# that otherwise holds the files and the marker of run-a. The script refuses
# to write ("SOUL.md is a symbolic link"); the marker is a regular file that
# records this URL, so it then takes the kept-files exit (0). Nothing in the
# home changed either: the link is still a link, the three context files and
# the marker are what run-a left.
workload_context_link_file() {
  workload_context_exit "$1" run-i 0 "fetch failed; the files already on the volume are kept" || return 1
  grep -qxF "context-bundle: refused to write: SOUL.md is a symbolic link" "$1/run-i.out" || return 1
  workload_context_outside_intact "$1" outside-i || return 1
  [ -L "$1/home-i/SOUL.md" ] && workload_context_tree_same "$1" home-i || return 1
  workload_context_requests_all "$1" run-i
}

# run-j: the script's temporary name for SOUL.md is a symbolic link to a file
# outside the home. By design the script unlinks whatever has that name and
# creates its own file there (O_EXCL and O_NOFOLLOW), so the run succeeds:
# exit 0, the four files and the marker as after any fetch, the planted name
# gone, and the file the link pointed at untouched.
workload_context_link_tmp() {
  workload_context_exit "$1" run-j 0 "fetched and wrote 4 files" || return 1
  workload_context_outside_intact "$1" outside-j || return 1
  workload_context_written "$1/home-j" bundle-two "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_requests_all "$1" run-j
}

# workload_context_not_sent CTX RUN REASON: the script had no token to use: it
# printed the line REASON, and the stub, which would have served all four
# files to the right token and was alive until the last run, saw no request at
# all. What the script did next is the marker's business, the caller's to ask.
workload_context_not_sent() {
  grep -qxF "context-bundle: $3" "$1/$2.out" || return 1
  workload_context_requests "$1" "$2"
}

# workload_context_no_identity CTX RUN HOME REASON: that, on an empty home:
# exit 1 with nothing to keep, and nothing written. run-k (the variable is not
# set), run-m (an empty file), run-n (a line break inside the token, which
# would otherwise reach a header) and run-o (a file over 16 KiB).
workload_context_no_identity() {
  workload_context_exit "$1" "$2" 1 "first fetch failed and there is nothing to keep" || return 1
  workload_context_untouched "$1/$3" || return 1
  workload_context_not_sent "$1" "$2" "$4"
}

# run-l: the file is not there, on the files and the marker of a first boot
# from this very URL: no request either, and the marker decides as after any
# failed fetch: exit 0, the files kept, home-l entry for entry and hash for
# hash what it was.
workload_context_no_identity_kept() {
  workload_context_exit "$1" run-l 0 "fetch failed; the files already on the volume are kept" || return 1
  workload_context_tree_same "$1" home-l || return 1
  workload_context_not_sent "$1" run-l "the identity token could not be read"
}

# run-p: the first request carried the wrong token (404), the stub replaced
# the file before it answered, and the second attempt at the same file carried
# the right one, as did the three files after it: the script reads the file
# again for every attempt, so a token the kubelet replaces is picked up.
workload_context_reread() {
  workload_context_exit "$1" run-p 0 "fetched and wrote 4 files" || return 1
  grep -qxE 'context-bundle: SOUL\.md: HTTP 200, [0-9]+ bytes \(attempt 2 of 3\)' "$1/run-p.out" || return 1
  workload_context_written "$1/home-p" bundle-two "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_requests "$1" run-p "SOUL.md auth=bad 404" "SOUL.md auth=ok 200" \
    "soul.md auth=ok 200" "system_prompt.md auth=ok 200" "doctrine.md auth=ok 200"
}

# workload_context_refusal CTX RUN [FILE]: the server refused RUN at FILE
# (the first file, SOUL.md, when none is named): one request for each file
# before it, answered 200, then one for FILE, with the right token, answered
# 403 and not tried again, and none after it (no second attempt, no later
# file); the script's line for it, then the refusal line as the last one and
# exit 1. The marker's two verdicts on a failed fetch are not given: neither
# "kept" (which would be exit 0) nor "nothing to keep". A FILE that is not one
# of the four is false.
workload_context_refusal() {
  local at="${3:-SOUL.md}" n seen=() hit=0
  workload_context_exit "$1" "$2" 1 "refused by the server (HTTP 403); the agent is not started and the files on the volume are left as they are" || return 1
  grep -qxF "context-bundle: ${at}: failed: HTTP 403 (attempt 1 of 3, not tried again)" "$1/$2.out" || return 1
  ! grep -qF -e "the files already on the volume are kept" -e "first fetch failed and there is nothing to keep" "$1/$2.out" || return 1
  for n in ${WORKLOAD_CONTEXT_FILES}; do
    if [ "$n" = "$at" ]; then seen+=("$n auth=ok 403"); hit=1; break; fi
    seen+=("$n auth=ok 200")
  done
  [ "$hit" = 1 ] || return 1
  workload_context_requests "$1" "$2" "${seen[@]}"
}

# run-q: that, on the files and the marker of a first boot from this very URL,
# where any other failure keeps the files and exits 0 (run-c, run-l): the
# refusal comes before the marker. Nothing on the volume changed: home-q is
# entry for entry and hash for hash what it was (the four files and the
# marker, modes included), still the "bundle-one" of run-a.
workload_context_refused_kept() {
  workload_context_refusal "$1" run-q || return 1
  workload_context_tree_same "$1" home-q || return 1
  workload_context_written "$1/home-q" bundle-one "$(cat "$1/url" 2>/dev/null)"
}

# run-r: the same refusal on an empty home: exit 1 with the refusal line, not
# the first boot's "nothing to keep", and nothing written.
workload_context_refused_first() {
  workload_context_refusal "$1" run-r || return 1
  workload_context_untouched "$1/home-r"
}

# workload_context_tree_was CTX DIR RUN: the listing the runs took of CTX/DIR
# right after RUN (CTX/DIR.after-RUN) equals the one taken before the first
# run on it (CTX/DIR.before): for a directory a later run writes again, where
# workload_context_tree_same would read the wrong moment. A listing that is
# missing or empty, on either side, is false.
workload_context_tree_was() {
  local before after
  [ -s "$1/$2.before" ] && [ -s "$1/$2.after-$3" ] || return 1
  before="$(cat "$1/$2.before" 2>/dev/null)" || return 1
  after="$(cat "$1/$2.after-$3" 2>/dev/null)" || return 1
  [ -n "$before" ] && [ "$after" = "$before" ]
}

# workload_context_flag CTX RUN WANT: what the state directory of run-t, run-u
# and run-v held right after RUN, by the listing the runs took of it
# (CTX/state-t.after-RUN, workload_context_tree). WANT set: exactly one entry,
# the regular file refused-by-server, mode 600 and empty (its sha256 is that
# of no bytes, worked out here): the record says that there was a refusal and
# nothing else. WANT gone: the listing is there and empty. The name is the
# script's REFUSED_FLAG, and a script that names the file otherwise fails
# here.
workload_context_flag() {
  local f="$1/state-t.after-$2" none
  [ -f "$f" ] || return 1
  if [ "$3" = gone ]; then
    [ ! -s "$f" ] && return 0
    return 1
  fi
  none="$(sha256sum < /dev/null)" || return 1
  none="${none%% *}"
  [[ "$none" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "$(cat "$f")" = "f 600 ./refused-by-server ${none}" ]
}

# run-t: the refusal of run-q, with a state directory: the same verdict and
# the same untouched volume (the files and the marker of run-a, read from the
# listing taken right after the run), and the script left its record in the
# state directory, not on the volume.
workload_context_refused_recorded() {
  workload_context_refusal "$1" run-t || return 1
  workload_context_tree_was "$1" home-t t || return 1
  workload_context_flag "$1" t set
}

# run-u: the next try in that pod, and the server no longer answers 403 but
# fails: 404 three times for the first file, with the right token. On this
# very volume, whose marker records this URL, that failure alone keeps the
# files and exits 0 (run-c); after the refusal it must not: exit 1 with the
# "refused earlier" line as the last one, no "kept" line, the volume still
# what it was before run-t and the record still there.
workload_context_refused_held() {
  workload_context_exit "$1" run-u 1 "refused earlier in this pod (HTTP 403) and this fetch failed; the agent is not started and the files on the volume are left as they are" || return 1
  grep -qxF "context-bundle: SOUL.md: failed: HTTP 404 (3 attempts)" "$1/run-u.out" || return 1
  ! grep -qF -e "the files already on the volume are kept" -e "first fetch failed and there is nothing to keep" "$1/run-u.out" || return 1
  workload_context_tree_was "$1" home-t u || return 1
  workload_context_flag "$1" u set || return 1
  workload_context_requests "$1" run-u "SOUL.md auth=ok 404" "SOUL.md auth=ok 404" "SOUL.md auth=ok 404"
}

# run-v: the try after that succeeds: exit 0, the four files of "bundle-two"
# and a marker in the home as after any fetch, and the record is gone, so the
# refusal ends with the first fetch the server answers in full.
workload_context_refused_over() {
  workload_context_exit "$1" run-v 0 "fetched and wrote 4 files" || return 1
  workload_context_written "$1/home-t" bundle-two "$(cat "$1/url" 2>/dev/null)" || return 1
  workload_context_flag "$1" v gone || return 1
  workload_context_requests_all "$1" run-v
}

# run-w: the 403 comes for the third file, after two were downloaded: the
# same refusal, no request for the fourth, and nothing on the volume changed
# (neither downloaded file was written): home-w is entry for entry and hash
# for hash what it was, still the "bundle-one" of run-a.
workload_context_refused_later() {
  workload_context_refusal "$1" run-w system_prompt.md || return 1
  workload_context_tree_same "$1" home-w || return 1
  workload_context_written "$1/home-w" bundle-one "$(cat "$1/url" 2>/dev/null)"
}

# run-s (VERIFY_SLOW_CONTEXT_BUNDLE=1 only): the stub answered 200 and then
# dripped the body past the script's 30 s deadline, three times; the script
# gave each attempt up by the clock, wrote nothing, exit 1.
workload_context_deadline() {
  workload_context_exit "$1" run-s 1 "first fetch failed and there is nothing to keep" || return 1
  grep -qxF "context-bundle: SOUL.md: failed: deadline (3 attempts)" "$1/run-s.out" || return 1
  workload_context_untouched "$1/home-s" || return 1
  workload_context_requests "$1" run-s "SOUL.md auth=ok 200" "SOUL.md auth=ok 200" "SOUL.md auth=ok 200"
}

# workload_context_files_listed SCRIPT: the FILES tuple of the extracted
# script names exactly the harness's four files (WORKLOAD_CONTEXT_FILES), in
# the same order, so the list the verdicts are written against cannot drift
# from the one the script fetches. A script without one such line is false.
workload_context_files_listed() {
  local got
  got="$(sed -n 's/^FILES = (\(.*\))$/\1/p' "$1" | tr -d '",')" || return 1
  [ -n "$got" ] && [ "$got" = "${WORKLOAD_CONTEXT_FILES}" ]
}

# workload_context_tokenless CTX RUN: RUN printed something and no piece of a
# token value is in it: CTX/token.patterns holds one line for each of the four
# the runs use (the stub's, the wrong one, the one with a line break, the
# oversized one), grep's pattern file and never an argument. An empty pattern
# file would match nothing and pass, so it must hold its four lines; and grep
# must answer 1, "read it all, no match", not 2.
workload_context_tokenless() {
  local rc=0
  [ "$(wc -l < "$1/token.patterns" 2>/dev/null)" = 4 ] && [ -s "$1/$2.out" ] || return 1
  grep -qF -f "$1/token.patterns" "$1/$2.out" 2>/dev/null || rc=$?
  [ "$rc" = 1 ]
}

# workload_context_no_token CTX: that of every run; run-s when it was made.
workload_context_no_token() {
  local r runs="run-a run-b run-c run-d run-e run-f run-g run-h run-i run-j run-k run-l run-m run-n run-o run-p run-q run-r run-t run-u run-v run-w"
  [ ! -e "$1/run-s.rc" ] || runs="$runs run-s"
  for r in $runs; do workload_context_tokenless "$1" "$r" || return 1; done
}

# workload_context_stub_stopped CTX: the stub's pid was recorded and no
# process has it any more.
workload_context_stub_stopped() {
  local p
  p="$(cat "$1/stub.pid" 2>/dev/null)" || return 1
  [[ "$p" =~ ^[0-9]+$ ]] || return 1
  ! kill -0 "$p" 2>/dev/null
}

# workload_context_show CTX RUN: after a FAIL, what RUN did, on stderr in one
# line: its exit status, what the script printed and what the stub saw. The
# output is withheld if it holds a token value (it never should: that is a
# check of its own), if it is empty or if there is nothing to compare it with.
workload_context_show() {
  local ctx="$1" run="$2" out
  if workload_context_tokenless "$ctx" "$run"; then
    out="$(tr '\n' ';' < "$ctx/$run.out" 2>/dev/null | cut -c1-700)" || out=""
  else
    out="<withheld, or empty>"
  fi
  printf '%s: exit status %s; the script printed: %s; the stub saw: %s\n' "$run" \
    "$(cat "$ctx/$run.rc" 2>/dev/null || true)" "${out:-<nothing>}" \
    "$({ tr '\n' ';' < "$ctx/$run.requests" | cut -c1-700; } 2>/dev/null || true)" >&2
}

# What the admission helpers below saw when they failed, one line for the
# caller's message after the FAIL (check runs them in this shell and silences
# them), and which layer refused the Workload named default. Neither can hold a
# credential: the API server's answers quote rules and the fixture.
_workload_context_case="" _workload_context_default=""

# workload_context_urls WANT SRC URL...: one server-side dry run of the fixture
# SRC per URL, put in place of its contextBundle.url. WANT is the word
# accepted, or a regex each refusal must match on its own
# (workload_admission_refuses). Stops at the first URL that does otherwise,
# which _workload_context_case then names with the API server's answer.
workload_context_urls() {
  local want="$1" src="$2" tmp u rc=0; shift 2
  _workload_context_case=""
  [ "$#" -ge 1 ] && tmp="$(mktemp)" || return 1
  for u in "$@"; do
    if ! workload_derive_case "$src" "$tmp" "^      url: \"${u//./\\.}\"\$" -e "s|^      url: .*\$|      url: \"${u}\"|"; then
      _workload_context_case="${u}: the case could not be derived from ${src##*/} (its layout changed)"; rc=1
    elif [ "$want" = accepted ]; then
      "$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$tmp" >/dev/null 2>&1 || rc=1
    else
      workload_admission_refuses "$tmp" "$want" || rc=1
    fi
    [ "$rc" = 1 ] || continue
    [ -n "${_workload_context_case}" ] || _workload_context_case="${u}: the API server answered: $(workload_admission_answer "$tmp") (wanted: ${want})"
    break
  done
  rm -f "$tmp"
  return "$rc"
}

# workload_context_system_namespace SRC: the fixture SRC with targetNamespace
# kube-system is refused with the rule's message while it has its
# contextBundle, and accepted once the block is taken out (dry runs), so the
# rule is about the block and not about the namespace alone.
workload_context_system_namespace() {
  local tmp rc=0 ns_line='s/^  targetNamespace: .*$/  targetNamespace: kube-system/'
  _workload_context_case=""
  tmp="$(mktemp)" || return 1
  if ! workload_derive_case "$1" "$tmp" '^  targetNamespace: kube-system$' -e "$ns_line" || ! grep -q '^    contextBundle:$' "$tmp"; then
    _workload_context_case="the case could not be derived from ${1##*/} (its layout changed)"; rc=1
  elif ! workload_admission_refuses "$tmp" 'targetNamespace must not be a system namespace'; then
    _workload_context_case="with contextBundle the API server answered: $(workload_admission_answer "$tmp") (wanted a refusal)"; rc=1
  elif ! workload_derive_case "$1" "$tmp" '^  targetNamespace: kube-system$' -e "$ns_line" -e '/^    contextBundle:$/d' -e '/^      url: /d' \
      || grep -qE 'contextBundle:|url:' <(grep -v '^#' "$tmp"); then
    _workload_context_case="the case without contextBundle could not be derived from ${1##*/} (its layout changed)"; rc=1
  elif ! "$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$tmp" >/dev/null 2>&1; then
    _workload_context_case="without contextBundle the API server answered: $(workload_admission_answer "$tmp") (wanted it accepted)"; rc=1
  fi
  rm -f "$tmp"
  return "$rc"
}

# workload_context_reports NS XR TEXT: a condition of Workload XR, or an event
# about this very object (by uid: an event outlives the object it is about, so
# one of an earlier run must not count), holds TEXT. A failed read is false.
workload_context_reports() {
  local uid out
  uid="$(workload_field "$1" "$2" '{.metadata.uid}')" && [ -n "$uid" ] || return 1
  out="$(workload_field "$1" "$2" '{range .status.conditions[*]}{.message}{"\n"}{end}')" || return 1
  case "$out" in *"$3"*) return 0 ;; esac
  out="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get events --field-selector "involvedObject.uid=${uid}" \
    -o 'jsonpath={range .items[*]}{.message}{"\n"}{end}' 2>/dev/null)" || return 1
  case "$out" in *"$3"*) return 0 ;; esac
  return 1
}

# workload_field NS XR JSONPATH: print one field of a Workload, what JSONPATH
# reads from XR in NS. False when the read fails. Shared by the context-bundle
# checks and the sign-in proxy checks.
workload_field() {
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" get workloads.platform.railway.crossplane.io "$2" -o "jsonpath=$3" 2>/dev/null
}

# workload_init_script NS DEPLOYMENT NAME OUT: write the script of the init
# container NAME of DEPLOYMENT in NS to the file OUT, as the API server stored
# it. The container is found by its name, so its place among the init
# containers does not matter; it must be started as /usr/bin/python3 -I -c
# with the script as command[3], the whole program, which jsonpath prints as
# the string it is. The script's last line closes it, so a cut-off read does
# not pass. Shared by the three init containers whose script verify runs on
# the host: context-bundle, access-setup and access-secrets.
workload_init_script() {
  local c="{.spec.template.spec.initContainers[?(@.name==\"$3\")]"
  [ "$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" \
    -o "jsonpath=${c}.name}|${c}.command[0]} ${c}.command[1]} ${c}.command[2]}" 2>/dev/null)" = "$3|/usr/bin/python3 -I -c" ] || return 1
  "$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" -o "jsonpath=${c}.command[3]}" > "$4" 2>/dev/null || return 1
  [ "$(tail -n 1 "$4")" = "sys.exit(main())" ]
}

# workload_context_default_refused SRC (caller's locals ns, xr_hd, ns_hd): the
# fixture SRC, renamed default and given the target namespace ns_hd, is
# refused with "must not be named default". The rule reads metadata.name, so it
# sits at the root of the XRD's schema and works at admission only if Crossplane
# carries it into the CRD; behind it the template fails. Either will do, and
# _workload_context_default says which it was. A refusal of the dry run for any
# other reason is false. When the dry run is admitted the Workload is created
# for real, and must report the text within 120 s, in a condition or an event,
# and compose no ServiceAccount Object; it is then deleted and must be gone,
# whatever was seen (workload_teardown). workload_probe's setup removes one an
# interrupted run left.
workload_context_default_refused() {
  local want='must not be named default' tmp out rc=0
  _workload_context_default="" _workload_context_case=""
  tmp="$(mktemp)" || return 1
  if ! workload_derive_case "$1" "$tmp" "^  name: ${xr_hd}\$" -e "s/^  name: .*\$/  name: ${xr_hd}/" -e "s/^  targetNamespace: .*\$/  targetNamespace: ${ns_hd}/" \
      || ! grep -qx "  targetNamespace: ${ns_hd}" "$tmp" || ! grep -qx '    contextBundle:' "$tmp"; then
    _workload_context_case="the case could not be derived from ${1##*/} (its layout changed)"
    rm -f "$tmp"; return 1
  fi
  if ! out="$("$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$tmp" 2>&1)"; then
    rm -f "$tmp"
    case "$out" in *"$want"*) _workload_context_default="refused at admission (the XRD's rule, server-side dry run)"; return 0 ;; esac
    _workload_context_default="refused at admission for another reason"
    _workload_context_case="the API server answered: ${out//$'\n'/ }"
    return 1
  fi
  _workload_context_default="admitted, and not refused by the Composition's template either"
  if ! "$BIN/kubectl" --kubeconfig "$KC" apply -f "$tmp" >/dev/null 2>&1; then
    _workload_context_case="the dry run was admitted and the create failed"; rc=1
  elif ! wait_until 120 workload_context_reports "$ns" "$xr_hd" "$want"; then
    out="$(workload_field "$ns" "$xr_hd" '{range .status.conditions[*]}{.type}={.status} {.message}; {end}')" || out=""
    _workload_context_case="no condition or event of Workload ${xr_hd} said so within 120 s; its conditions: ${out:-<none>}"; rc=1
  elif ! out="$(composed_resources "$BIN/kubectl" "$KC" "$ns" "$xr_hd" object.kubernetes.m.crossplane.io)" || grep -q ' serviceaccount$' <<<"$out"; then
    _workload_context_default="admitted and reported by the Composition's template, which composed a ServiceAccount Object all the same"
    _workload_context_case="Objects composed from Workload ${xr_hd} (name, resource name): ${out//$'\n'/; }"; rc=1
  else
    _workload_context_default="admitted, then refused by the Composition's template (reported by the Workload, no ServiceAccount Object composed)"
  fi
  rm -f "$tmp"
  if ! workload_teardown "$ns" "$ns_hd" "$xr_hd"; then
    _workload_context_case="${_workload_context_case:+${_workload_context_case}; }Workload ${xr_hd} or what it composed could not be removed again"; rc=1
  fi
  return "$rc"
}

# The scratch directory of the identity checks and the script runs, which holds
# real tokens for a few seconds, and the traps that were set when it was made.
# The pattern of encryption_probe: workload_context_work_open DIR arms an EXIT
# trap that removes DIR, so an aborted or interrupted verify leaves no token
# file; workload_context_work_close removes it on the normal ways out and puts
# the earlier traps back (none, where verify calls the probe today). The stub's
# own traps are set in a subshell (workload_context_bundle_runs), which neither
# inherits nor changes these. A verify that is KILLed still leaves DIR.
WORKLOAD_CONTEXT_WORK="" WORKLOAD_CONTEXT_TRAPS=""
workload_context_work_remove() {
  [ -z "${WORKLOAD_CONTEXT_WORK}" ] || rm -rf -- "${WORKLOAD_CONTEXT_WORK}" 2>/dev/null || true
  WORKLOAD_CONTEXT_WORK=""
}
workload_context_work_open() {
  WORKLOAD_CONTEXT_TRAPS="$(trap -p EXIT INT TERM)"
  WORKLOAD_CONTEXT_WORK="$1"
  trap workload_context_work_remove EXIT
  trap 'exit 130' INT TERM
}
workload_context_work_close() {
  workload_context_work_remove
  trap - EXIT INT TERM
  [ -z "${WORKLOAD_CONTEXT_TRAPS}" ] || eval "${WORKLOAD_CONTEXT_TRAPS}"
  WORKLOAD_CONTEXT_TRAPS=""
}

# workload_context_bundle_probe (caller's locals: k, fx, ns, xrk, obj, image,
# env_secret, xr_h, ns_h, xr_hb, ns_hb, xr_hd, ns_hd): the hermes preset with
# spec.hermes.contextBundle (section 3a of workload_probe). This comment is the
# one list of what it asserts in this file; the fixtures README describes the
# lines one by one. Four parts.
#
# Admission, cases derived from the fixture like the other ones, server-side
# dry runs. Refused: a contextBundle with a secretRef (the bundle takes no
# Secret and the field does not exist; the refusal is strict field validation,
# which kubectl asks for by default, while for a client that does not ask the
# API server drops the field); one without its url; a url that is http://,
# carries a query string or carries user info (the schema's pattern; the script
# would append the file names to a query string, and user info is a credential
# in a plain field); a url whose host is no public DNS name, six hosts, since
# its origin is the token's audience and must not be one the cluster's API
# accepts; targetNamespace kube-system, which is accepted without the block;
# and a Workload named default, at admission or else by the template
# (workload_context_default_refused, the one case that may create something).
# Accepted: a url with a port, and the fixture's own.
#
# Rendering, on the plane itself as for probe-hermes: six Objects without a
# host; the ServiceAccount named like the XR, as rendered and as applied; the
# Deployment's Object depending on it; the pod running as it with the
# automatic token off; the projected volume context-identity with exactly one
# source, a token for the origin of the fixture's url; the init container
# context-bundle as the Composition promises it (python3 -I -c and the
# script), its environment four plain values and no envFrom, and alone in
# mounting that volume and the emptyDir context-state, where the script
# remembers a refusal; a hermes container that knows nothing of the bundle
# and, the fixture setting no resources, has its CPU limit equal to its
# request (no cpuLimit; section 3 of workload_probe has the case with one); no
# Secret for a bundle token anywhere; status.objects 6; and probe-hermes,
# which has no contextBundle, with none of it. The env Secret is the one
# Secret left that is copied, so what protects a copy is asserted on its
# Object: its values in that one Object's spec and in no other composed
# Object's, the Object encrypted at rest in etcd, its
# status.atProvider.manifest without them, and Objects readable by neither the
# applier nor the dashboard's read-only identity (one SKIP line for the latter
# when the supervisor starts no dashboard). No Pod runs on the plane, so none
# of this shows the init container running in the image.
#
# The identity: the plane is the target cluster of ProviderConfig local, so
# its own API server mints a token for that ServiceAccount, with the audience
# and lifetime of the projected volume, and the token is checked as a bundle's
# server would, against what hack/cluster-identity-keys.sh prints (which is
# also shown to refuse a key set with a private member). The kubelet's part,
# the projection into a pod, is not exercised.
#
# The script: taken out of the rendered Deployment (command[3], what the
# kubelet would hand to python3 -I -c) and run the same way, by
# workload_context_bundle_runs, against a local stub on
# 127.0.0.1:VERIFY_CONTEXT_BUNDLE_PORT, then judged from the files the runs
# left; the runs are listed there. Two of them are the server's refusal, HTTP
# 403 to the right token: the script must exit 1 with its refusal line after
# one request, without a second attempt, on a volume whose marker records this
# very URL (where a 404 keeps the files and exits 0, as the wrong-token run
# shows) with nothing on it changed, and on an empty home without the first
# boot's "nothing to keep" line. Three more, on one home and one state
# directory, are the refusal remembered: a 403 must leave an empty file
# refused-by-server in the directory HERMES_CONTEXT_BUNDLE_STATE_DIR names, a
# failure that is not a 403 must then exit 1 with the "refused earlier" line
# on the very volume where it would otherwise keep the files and exit 0, and a
# fetch that succeeds must remove the file. One has the 403 at the third file,
# after two answers of 200: the same refusal, the volume unchanged. One run, a
# body that drips past the script's deadline, takes about 100 s and is made
# only with VERIFY_SLOW_CONTEXT_BUNDLE=1 (one SKIP line otherwise). The host's
# python3 stands in for the image's, as the current user and not as root in a
# container (so the chown to uid 10000 is not exercised unless verify runs as
# root), and nothing is pinned for it: without python3 or openssl on the host
# this part and the identity's are one SKIP line. A stub that cannot start is
# one FAIL that says why, and the verdicts on the runs are then left out (one
# cause, one FAIL).
#
# A failed setup step ends this probe only (workload_probe goes on); the XR,
# its target namespace and the source Secret are left to section 7.
workload_context_bundle_probe() {
  local hb_env="${xr_hb}-env" port="${VERIFY_CONTEXT_BUNDLE_PORT}"
  local wl="$fx/workload-hermes-bundle.yaml" src="$fx/secret-hermes-env.yaml" stub="$fx/context-bundle-stub.py"
  local checker="$fx/context-identity-check.py" hb_origin
  local ctx="" missing="" what hb_url slow="" n_runs=22

  # The fixture's url, the value the init container's environment is compared
  # with: a fake URL, not a secret, read here so it is written in the fixture
  # alone. Without it nothing below could be judged.
  hb_url="$(sed -n 's/^      url: //p' "$wl" 2>/dev/null)" || hb_url=""
  case "$hb_url" in
    *$'\n'*) hb_url="" ;;
    https://*) ;;
    *) hb_url="" ;;
  esac
  if [ -z "$hb_url" ]; then
    printf 'FAIL  the context-bundle checks could not start: %s does not have exactly one "      url: https://..." line under contextBundle (its layout changed)\n' "${wl##*/}"; fails=$((fails+1))
    return 0
  fi
  # The stub serves the bundle under the path of that URL, on loopback.
  WORKLOAD_CONTEXT_PATH="$(workload_context_path "$hb_url")" || WORKLOAD_CONTEXT_PATH=""
  if [ -z "${WORKLOAD_CONTEXT_PATH}" ]; then
    printf 'FAIL  the context-bundle checks could not start: the url in %s has no path for the local stub to serve the bundle under (give it one, as in https://host/path)\n' "${wl##*/}"; fails=$((fails+1))
    return 0
  fi

  # And that URL's origin is the audience the Composition must ask for.
  hb_origin="$(workload_context_origin "$hb_url")"

  # The fixture with a secretRef in the block, as a manifest written for a
  # bundle behind a static token would have it. Made while no
  # probe-hermes-bundle exists, so it is a create, like the cases after it.
  # kubectl asks for strict field validation, so the unknown field is an
  # error; a client that does not ask has it dropped, not honoured.
  workload_admission_case "Workload with spec.hermes.contextBundle.secretRef is refused as an unknown field (strict field validation, kubectl's default: the bundle takes no Secret)" \
    'unknown field "spec\.hermes\.contextBundle\.secretRef"' "$wl" "^      secretRef: \\{name: ${env_secret}\\}\$" \
    -e "s/^      url: .*\$/&\\n      secretRef: {name: ${env_secret}}/"
  # The url: required in the block, and held to the schema's pattern. Each
  # refusal must name the field, as the host cases do. Without a url the block
  # is written {}: left with nothing under it, it would be null, which is
  # refused for its type and not for the missing url. The three bad values are
  # quoted, so YAML reads each as one string.
  workload_admission_case "Workload with an empty spec.hermes.contextBundle (no url) is refused by the schema (url is required)" \
    'spec\.hermes\.contextBundle\.url' "$wl" '^    contextBundle: \{\}$' \
    -e 's|^    contextBundle:$|    contextBundle: {}|' -e 's|^      url: .*$|      # url removed|'
  workload_admission_case "Workload with spec.hermes.contextBundle.url http://bundle.probe.invalid/x is refused (https:// only: the bearer token travels to that address)" \
    'spec\.hermes\.contextBundle\.url' "$wl" '^      url: "http://bundle\.probe\.invalid/x"$' \
    -e 's|^      url: .*$|      url: "http://bundle.probe.invalid/x"|'
  workload_admission_case "Workload with spec.hermes.contextBundle.url https://bundle.probe.invalid/x?a=1 is refused (no query string: the url is a base the file names are appended to)" \
    'spec\.hermes\.contextBundle\.url' "$wl" '^      url: "https://bundle\.probe\.invalid/x\?a=1"$' \
    -e 's|^      url: .*$|      url: "https://bundle.probe.invalid/x?a=1"|'
  workload_admission_case "Workload with spec.hermes.contextBundle.url https://u:p@bundle.probe.invalid/x is refused (no user info: a credential does not belong in a plain field)" \
    'spec\.hermes\.contextBundle\.url' "$wl" '^      url: "https://u:p@bundle\.probe\.invalid/x"$' \
    -e 's|^      url: .*$|      url: "https://u:p@bundle.probe.invalid/x"|'
  # The host: the url's origin becomes the token's audience, so a name the
  # cluster's own API may answer to is refused (a CEL rule on the url). Six
  # hosts in one line, each required to be refused with the rule's message; the
  # next line shows that the rule takes no offence at a port or at the fixture.
  check "Workload with spec.hermes.contextBundle.url at a host that is no public DNS name is refused, each with 'must be a public DNS name' (the token's audience must not be one the cluster's own API accepts): kubernetes.default.svc.cluster.local, kubernetes.default.svc, the same with port 443, kubernetes.default, localhost and 10.0.0.1" \
    workload_context_urls 'must be a public DNS name' "$wl" https://kubernetes.default.svc.cluster.local/x https://kubernetes.default.svc/x \
      https://kubernetes.default.svc:443/x https://kubernetes.default/x https://localhost/x https://10.0.0.1/x
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_context_case:-no case was tried}" >&2
  check "Workload with spec.hermes.contextBundle.url https://bundle.example.com:8443/x is accepted (a public DNS name with a port), and so is ${hb_url} (the fixture's own)" \
    workload_context_urls accepted "$wl" https://bundle.example.com:8443/x "$hb_url"
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_context_case:-no case was tried}" >&2
  check "Workload with a contextBundle and targetNamespace kube-system is refused ('targetNamespace must not be a system namespace': the namespace is half of the subject the bundle's server authorises); the same Workload without the contextBundle is accepted" \
    workload_context_system_namespace "$wl"
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_context_case:-no case was tried}" >&2
  # The name. Run before its check line, so the line can say which layer
  # refused it: the XRD's rule at the root of the CRD, or the template.
  local def_ok=0
  if workload_context_default_refused "$wl"; then def_ok=1; fi
  check "Workload named ${xr_hd} with a contextBundle is refused with 'must not be named default' (its ServiceAccount would be the one every pod of the namespace gets); seen: ${_workload_context_default:-nothing}" \
    test "$def_ok" = 1
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_context_case:-no reason recorded}" >&2

  checked "workload XR ${xr_hb} (preset hermes, contextBundle.url ${hb_url} and no other field, no host) applies" "${k[@]}" apply -f "$wl" || return 0
  check "Workload ${xr_hb} rendered Objects namespace, secret, serviceaccount, pvc, deployment and service (one more than without contextBundle; no host, so no ingress)" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "deployment namespace pvc secret service serviceaccount " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_hb" "$obj"
  check "Object ${xr_hb}-serviceaccount carries a v1 ServiceAccount ${xr_hb} for namespace ${ns_hb} with automountServiceAccountToken false, copies nothing (no patchesFrom) and depends on ${xr_hb}-namespace" \
    wait_until 60 workload_context_object_is "$ns" "$xr_hb" "$ns_hb"
  check "provider-kubernetes applied ServiceAccount ${xr_hb} into ${ns_hb}, with automountServiceAccountToken false and no Secret listed (secrets, imagePullSecrets)" \
    wait_until 120 workload_resource_jsonpath_is serviceaccount "$ns_hb" "$xr_hb" '{.automountServiceAccountToken}|{.secrets}|{.imagePullSecrets}' "false||"
  # Nothing of the bundle in the agent's env Secret: it is the copy of
  # hermes-probe-env and nothing more. Keys only, no value is read.
  check "Secret ${hb_env} in ${ns_hb} holds the keys of ${env_secret} and nothing else (no HERMES_CONTEXT_BUNDLE key is in the agent's env Secret)" \
    wait_until 120 workload_context_env_keys "$ns" "$env_secret" "$ns_hb" "$hb_env"
  check "the Deployment Object of ${xr_hb} depends on ${xr_hb}-serviceaccount (the ServiceAccount is not deleted before the Deployment whose pod runs as it)" \
    wait_until 60 workload_context_deployment_waits "$ns" "$xr_hb"
  # Rendered fields only: the init container has not run here (no Pod does).
  # Both images are compared with the pinned one the hermes check uses, so
  # "the same image" cannot pass on two equal wrong values.
  check "Hermes Deployment ${xr_hb} in ${ns_hb} has exactly one init container, context-bundle, at the image of its only container hermes (${image}), with command /usr/bin/python3 -I -c <script> (a full path, isolated mode)" \
    wait_until 120 workload_context_deployment_is "$ns_hb" "$xr_hb" \
      '{.spec.template.spec.initContainers[*].name}|{.spec.template.spec.initContainers[0].image}|{.spec.template.spec.containers[*].name}|{.spec.template.spec.containers[0].image}|{.spec.template.spec.initContainers[0].command[0]} {.spec.template.spec.initContainers[0].command[1]} {.spec.template.spec.initContainers[0].command[2]}' \
      "context-bundle|${image}|hermes|${image}|/usr/bin/python3 -I -c"
  # The environment has a check of its own: four plain values, the fixture's
  # URL (read above), the path of the token file and the path of the state
  # directory among them, and neither a valueFrom nor an envFrom, so no Secret
  # reaches the container that way.
  check "init container context-bundle has exactly the env HERMES_HOME=/opt/data, HERMES_CONTEXT_BUNDLE_URL=${hb_url} (the Workload's contextBundle.url), HERMES_CONTEXT_BUNDLE_IDENTITY_FILE=/var/run/secrets/context-bundle/token and HERMES_CONTEXT_BUNDLE_STATE_DIR=/var/run/context-bundle-state, in that order, all plain values, and no envFrom" \
    wait_until 60 workload_context_init_env "$ns_hb" "$xr_hb" "$hb_url"
  # The pod's identity, and who holds it. The audience is the origin of the
  # fixture's url, worked out above and not read from the Deployment.
  check "the pod of ${xr_hb} runs as ServiceAccount ${xr_hb} with automountServiceAccountToken false (no container gets a token for the cluster's own API)" \
    wait_until 60 workload_context_deployment_is "$ns_hb" "$xr_hb" \
      '{.spec.template.spec.serviceAccountName}|{.spec.template.spec.automountServiceAccountToken}' "${xr_hb}|false"
  check "the pod's volume context-identity is projected from exactly one source, a ServiceAccount token with path token, audience ${hb_origin} (the origin of contextBundle.url, without its path) and expirationSeconds 600" \
    wait_until 60 workload_context_volume "$ns_hb" "$xr_hb" "$hb_origin"
  check "the pod's volumes are exactly data, context-identity and context-state (an emptyDir, where the script remembers a refusal); init container context-bundle mounts exactly data at /opt/data, context-identity at /var/run/secrets/context-bundle, read-only, and context-state at /var/run/context-bundle-state; the hermes container mounts data and nothing else (neither context-identity nor context-state)" \
    wait_until 60 workload_context_mounts "$ns_hb" "$xr_hb"
  check "no Secret holds a bundle token: the only Object of ${xr_hb} that carries a Secret is ${xr_hb}-secret, ${xr_hb} composed no Secret in ${ns}, the only Secret in ${ns_hb} is ${hb_env}, and no Secret in either namespace has a HERMES_CONTEXT_BUNDLE key (key names only)" \
    wait_until 60 workload_context_no_bundle_secret "$ns" "$xr_hb" "$ns_hb"
  # The one copied Secret left is the env Secret. Where its values are on the
  # plane besides the two Secrets: in the spec of the one Object that copies
  # them (provider-kubernetes writes them there, base64), and they must be in
  # no other. Awaited for the presence in that one Object only: waiting cannot
  # make a value go away from another.
  check "the env Secret's values are in the spec of exactly one Object composed from ${xr_hb}: ${xr_hb}-secret holds their base64 forms (the copy provider-kubernetes writes by patchesFrom), no other composed Object's spec holds one plain or base64 (the rendered Deployment manifest names the Secret only), and no spec holds a plain form (each Object read on its own; the fixture's values are compared, never printed)" \
    wait_until 60 workload_context_spec_scoped "$ns" "$xr_hb" "$src"
  # That one Object is therefore as sensitive as the Secret it copies. Three
  # things protect it: it is stored encrypted like every resource type (its
  # own key read here; encryption_probe scans the whole keyspace), its status
  # does not repeat the values, and the two non-admin identities of the plane
  # cannot read Objects.
  check "Object ${xr_hb}-secret is encrypted at rest: the value of its etcd key /registry/kubernetes.m.crossplane.io/objects/${ns}/${xr_hb}-secret starts with k8s:enc:secretbox:v1: and holds none of the env Secret's values, plain or base64 (one read, never printed)" \
    workload_context_object_encrypted "$ns" "$xr_hb" "$src"
  [ "${_check_ok}" = 1 ] || printf 'stored as (first 24 bytes): %s\n' "${_workload_context_stored:-<the key could not be read, or holds no value>}" >&2
  check "Object ${xr_hb}-secret reports the target's copy in status.atProvider.manifest (kind Secret) without the env Secret's values, plain or base64 (provider-kubernetes runs with --sanitize-secrets; the fixture's values are compared, never printed)" \
    wait_until 60 workload_context_status_clean "$ns" "$xr_hb" "$src"
  # Asked with each identity's own kubeconfig, as dashboard_reader_probe and
  # one_door_probe do. The applier has no off switch (one_door_probe runs on
  # every plane), so a missing kubeconfig-applier is a FAIL; the dashboard's
  # identity exists only when the supervisor starts a dashboard. With the
  # Railway proxy simulated the applier kubeconfig points at a hostname that
  # does not resolve here, so its question goes to the loopback API server.
  local ctx_srv=() ctx_off
  if [ -n "${railway_sim:-}" ]; then ctx_srv=(--server "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}"); fi
  check "the applier (kubeconfig-applier) may neither get nor list Objects (objects.kubernetes.m.crossplane.io) in ${ns}, where ${xr_hb}-secret holds the env Secret's values: kubectl auth can-i answers no to both" \
    workload_context_objects_unreadable "${HOME_DIR}/kubeconfig-applier" "$ns" ${ctx_srv[@]+"${ctx_srv[@]}"}
  ctx_off="$(dashboard_off_reason)"
  if [ -n "$ctx_off" ]; then
    printf 'SKIP  the dashboard'"'"'s read-only kubeconfig (kubeconfig-dashboard) may neither get nor list Objects (objects.kubernetes.m.crossplane.io) in %s (%s)\n' "$ns" "$ctx_off"
  else
    check "the dashboard's read-only kubeconfig (kubeconfig-dashboard) may neither get nor list Objects (objects.kubernetes.m.crossplane.io) in ${ns}, where ${xr_hb}-secret holds the env Secret's values: kubectl auth can-i answers no to both" \
      workload_context_objects_unreadable "${KC_READER}" "$ns"
  fi
  check "init container context-bundle has allowPrivilegeEscalation=false, drops ALL capabilities and adds exactly CHOWN and DAC_OVERRIDE (to write into a volume uid 10000 owns and hand the files over), with seccomp RuntimeDefault" \
    wait_until 60 workload_context_deployment_is "$ns_hb" "$xr_hb" \
      '{.spec.template.spec.initContainers[0].securityContext.allowPrivilegeEscalation}|{.spec.template.spec.initContainers[0].securityContext.capabilities.drop[*]}|{.spec.template.spec.initContainers[0].securityContext.capabilities.add[*]}|{.spec.template.spec.initContainers[0].securityContext.seccompProfile.type}' \
      "false|ALL|CHOWN DAC_OVERRIDE|RuntimeDefault"
  check "init container context-bundle requests 50m CPU and 64Mi memory and is limited to 250m and 128Mi" \
    wait_until 60 workload_context_deployment_is "$ns_hb" "$xr_hb" \
      '{.spec.template.spec.initContainers[0].resources.requests.cpu}|{.spec.template.spec.initContainers[0].resources.requests.memory}|{.spec.template.spec.initContainers[0].resources.limits.cpu}|{.spec.template.spec.initContainers[0].resources.limits.memory}' \
      "50m|64Mi|250m|128Mi"
  # The other half of the cpuLimit check of section 3: this fixture sets no
  # resources, so the limit must fall back to cpu, here the XRD's default.
  check "the hermes container of ${xr_hb}, whose Workload sets no resources, requests 2 CPU and is limited to 2 (no resources.cpuLimit, so the limit equals resources.cpu, the XRD's default), with memory request and limit 4Gi" \
    wait_until 60 workload_context_deployment_is "$ns_hb" "$xr_hb" \
      '{.spec.template.spec.containers[0].resources.requests.cpu}|{.spec.template.spec.containers[0].resources.limits.cpu}|{.spec.template.spec.containers[0].resources.requests.memory}|{.spec.template.spec.containers[0].resources.limits.memory}' \
      "2|2|4Gi|4Gi"
  check "the hermes container of ${xr_hb} takes its environment from Secret ${hb_env} alone (envFrom) and nothing in it mentions context-identity, /var/run/secrets, context-state, /var/run/context-bundle-state or a HERMES_CONTEXT_BUNDLE variable (the token and the record of a refusal reach the init container only)" \
    wait_until 60 workload_context_agent_clean "$ns_hb" "$xr_hb" "$hb_env"
  check "Workload ${xr_hb} status reports objects 6 (the five of the preset without a host, plus the ServiceAccount) and targetNamespace ${ns_hb}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_hb" '{.status.objects}|{.status.targetNamespace}' "6|${ns_hb}"
  # The block is optional and must cost nothing when unset: probe-hermes of
  # section 3 still stands, with a host and without contextBundle.
  check "Workload ${xr_h}, which sets no contextBundle, got none of it: its Deployment in ${ns_h} has no initContainers, no serviceAccountName and no volume but data (so neither context-identity nor context-state), there is no Object ${xr_h}-serviceaccount and no ServiceAccount ${xr_h}, and its Objects are still namespace, secret, pvc, deployment, service and ingress" \
    workload_context_absent "$ns" "$xr_h" "$ns_h"

  # The identity and the script itself.
  what="a token minted on the plane for ServiceAccount ${xr_hb} checked against the plane's public keys (hack/cluster-identity-keys.sh), and the context-bundle init container's script run with the host's python3 against a local HTTPS stub on 127.0.0.1:${port}: its FILES list, a first fetch that writes the four files and the marker, a 404 on a first boot, a wrong token over kept files, a 302 that is not followed, an http:// URL refused before any request, a changed URL over files that are not kept, a second fetch that replaces the files, three symbolic links that take no write outside the home, five identity files it does not send, a token replaced between two attempts, a 403 that stops the start over kept files and on a first boot, a 403 remembered over a later failure until a fetch succeeds, a 403 for a later file, and no token value in any output"
  command -v python3 >/dev/null 2>&1 || missing="python3 is"
  if ! command -v openssl >/dev/null 2>&1; then
    if [ -n "$missing" ]; then missing="python3 and openssl are"; else missing="openssl is"; fi
  fi
  if [ -n "$missing" ]; then
    printf 'SKIP  %s (%s not installed on this host; nothing is pinned for these runs, the token check and the stub are Python and the stub'"'"'s certificate is made with openssl)\n' "$what" "$missing"
    return 0
  fi
  ctx="$(mktemp -d "${NATIVE_WORK}/context-bundle.XXXXXX")" || ctx=""
  if [ -z "$ctx" ]; then
    printf 'FAIL  the context-bundle script could not be run: no scratch directory could be made under %s\n' "$NATIVE_WORK"; fails=$((fails+1))
    return 0
  fi
  # From here on the directory goes on every way out, an interrupt included.
  workload_context_work_open "$ctx"
  # What a bundle's server would do with the pod's token, with a real one. The
  # ServiceAccount is on the plane (ProviderConfig local), whose API server
  # signs; the tokens are real credentials for ten minutes, if only for the
  # fake audiences, so they live in files of the scratch directory (mode 700)
  # and are removed right after their checks. Only the checker's verdict is
  # ever printed.
  check "hack/cluster-identity-keys.sh refuses a key set with a private member (an RSA key's d, a symmetric key), an empty one and one that cannot be read: exit 1, nothing on stdout, the private value not printed; the same key without d passes (a stand-in for kubectl answers; the plane is not asked)" \
    workload_context_keys_refuse "$KC" "$ctx"
  check "hack/cluster-identity-keys.sh prints the plane's issuer and its ServiceAccount signing keys, public members only" \
    workload_context_keys_public "$KC" "$ctx" "$checker"
  if [ "${_check_ok}" = 1 ]; then
    check "a token minted on the plane for ServiceAccount ${xr_hb} in ${ns_hb} with audience ${hb_origin} and 600 s of life verifies against those keys (RS256 signature, issuer), with aud exactly that origin, sub system:serviceaccount:${ns_hb}:${xr_hb} and exp 600 s after iat" \
      workload_context_identity_good "$ns_hb" "$xr_hb" "$hb_origin" "$ctx" "$checker"
    if [ "${_check_ok}" != 1 ]; then
      printf 'the token check said: %s; kubectl create token said: %s\n' "$(cat "$ctx/plane.verdict" 2>/dev/null)" "$(head -n 1 "$ctx/plane.token.err" 2>/dev/null | cut -c1-300)" >&2
    fi
    check "the same check refuses a token of that ServiceAccount minted for another audience (for its audience, its signature being good), and a token whose signature is another token's (for its signature)" \
      workload_context_identity_refused "$ns_hb" "$xr_hb" "$hb_origin" "$ctx" "$checker"
    if [ "${_check_ok}" != 1 ]; then
      printf 'the token check said: %s (other audience), %s (other signature); kubectl create token said: %s\n' "$(cat "$ctx/other.verdict" 2>/dev/null)" \
        "$(cat "$ctx/spliced.verdict" 2>/dev/null)" "$(head -n 1 "$ctx/other.token.err" 2>/dev/null | cut -c1-300)" >&2
    fi
  else
    # One cause, one FAIL: without the keys there is nothing to check against.
    printf 'cluster-identity-keys.sh said: %s\n' "$(tail -n 1 "$ctx/plane.keys.err" 2>/dev/null | cut -c1-300)" >&2
  fi
  rm -f "$ctx/plane.token" "$ctx/other.token" "$ctx/spliced.token"
  # The whole program is command[3] of the init container, found by its name
  # (workload_init_script).
  checked "the context-bundle script is read out of the rendered Deployment ${xr_hb} (the init container named context-bundle: command /usr/bin/python3 -I -c, command[3] written to a file in the harness's work directory, ending in sys.exit(main()))" \
    workload_init_script "$ns_hb" "$xr_hb" context-bundle "$ctx/context-bundle.py" || { workload_context_work_close; return 0; }
  # The verdicts below are written against the harness's own list of the four
  # names; this keeps it equal to the script's.
  check "the context-bundle script's FILES tuple names exactly SOUL.md, soul.md, system_prompt.md and doctrine.md, in that order (the harness's own list of the four files, so the two cannot drift)" \
    workload_context_files_listed "$ctx/context-bundle.py"
  # The deadline run costs three attempts of 30 s, so it is opt-in.
  if [ "${VERIFY_SLOW_CONTEXT_BUNDLE:-}" = "1" ]; then slow=1; n_runs=23; fi
  check "a local HTTPS stub of the bundle starts on 127.0.0.1:${port} (hack/fixtures/workload/context-bundle-stub.py, a self-signed certificate for IP 127.0.0.1 made with openssl), the extracted script is run against it ${n_runs} times with the host's python3 (python3 -I -c, as the init container starts it), and the stub is alive until the last run" \
    workload_context_bundle_runs "$ctx" "$port" "$stub" "$slow"
  if [ "${_check_ok}" != 1 ]; then
    # One cause, one FAIL: without the runs there is nothing to judge.
    printf 'the context-bundle script runs were not made: %s\n' "$(head -n 1 "$ctx/setup.err" 2>/dev/null | cut -c1-500)" >&2
    workload_context_work_close
    return 0
  fi
  check "the stub is stopped again (the pid verify started it with is gone)" \
    workload_context_stub_stopped "$ctx"
  check "context-bundle script, first boot: exit 0 and 'fetched and wrote 4 files'; SOUL.md and context/soul.md, system_prompt.md and doctrine.md hold what the stub served, with the marker context/.bundle-fetched (exactly two lines: a UTC timestamp, then 'url-sha256: ' and the sha256 of the bundle URL the run used, computed by the harness), all mode 644, no .bundle-tmp file left; the stub saw exactly the four paths, in that order, each with the bearer token" \
    workload_context_first_fetch "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-a
  check "context-bundle script, one file answering 404 on an empty home: exit 1 and 'first fetch failed and there is nothing to keep' after three attempts on system_prompt.md; doctrine.md is not requested and nothing is written (no SOUL.md, no marker), though two files had been downloaded" \
    workload_context_first_failure "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-b
  check "context-bundle script, wrong token (the stub answers 404) on the home of the first boot: exit 0 and 'fetch failed; the files already on the volume are kept'; SOUL.md, the three context files and the marker are unchanged" \
    workload_context_kept "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-c
  check "context-bundle script, a 302 answer is not followed: exit 1 on an empty home, nothing written, and the stub saw three requests for SOUL.md and none for the redirect's target (which would have answered 200)" \
    workload_context_redirect "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-d
  check "context-bundle script, an http:// URL: admission refuses it first (the XRD's pattern, above) and the script is the second layer, refusing it by itself ('HERMES_CONTEXT_BUNDLE_URL does not start with https://', exit 1 on an empty home) with no request reaching the stub" \
    workload_context_http "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-e
  check "context-bundle script, the bundle URL changed and the fetch from the new one fails (404) on the home of a first boot: exit 1 and 'fetch failed and the files on the volume are from another bundle URL; nothing is kept' (the marker records another URL's sha256); nothing is deleted or changed: SOUL.md, the three context files and the marker have the content hashes they had before the run" \
    workload_context_url_changed "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-f
  check "context-bundle script, a second successful fetch with other content replaces SOUL.md and the three context files (exit 0, all mode 644, a marker, no .bundle-tmp file left)" \
    workload_context_replaced "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-g
  # A root init container on a volume the agent owns: what the agent can put
  # in the script's way must never turn a download into a write outside the
  # home. The stub answers 200 in all three, so nothing but the script decides.
  check "context-bundle script, context is a symbolic link to a directory outside the home (which holds a marker of the same URL), the stub answering 200: 'refused to write: context is a symbolic link', then exit 1 and 'fetch failed and the files on the volume are from another bundle URL; nothing is kept' (the marker is not read through the link); the outside directory is unchanged, gained no entry and holds nothing of the fetched bundle" \
    workload_context_link_context "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-h
  check "context-bundle script, SOUL.md is a symbolic link to a file outside the home on a volume with the files and the marker of a first boot, the stub answering 200: 'refused to write: SOUL.md is a symbolic link', then exit 0 and 'fetch failed; the files already on the volume are kept' (the marker records this URL); the outside file is unchanged, its directory gained no entry, and nothing in the home changed" \
    workload_context_link_file "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-i
  check "context-bundle script, its temporary name .SOUL.md.bundle-tmp is a symbolic link to a file outside the home, the stub answering 200: the script unlinks the planted name and writes its own file (exit 0, 'fetched and wrote 4 files', the four files and the marker in the home, no .bundle-tmp name left); the outside file is unchanged and its directory gained no entry" \
    workload_context_link_tmp "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-j
  # The identity file. In the first five the stub would answer 200 to the
  # right token, so "no request" is the script's own doing.
  check "context-bundle script, HERMES_CONTEXT_BUNDLE_IDENTITY_FILE not set on an empty home: 'HERMES_CONTEXT_BUNDLE_IDENTITY_FILE is missing or empty', exit 1 and 'first fetch failed and there is nothing to keep', nothing written, no request reaching the stub" \
    workload_context_no_identity "$ctx" run-k home-k "HERMES_CONTEXT_BUNDLE_IDENTITY_FILE is missing or empty"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-k
  check "context-bundle script, the identity file does not exist, on a volume with the files and the marker of a first boot: 'the identity token could not be read', no request reaching the stub, then exit 0 and 'fetch failed; the files already on the volume are kept', nothing in the home changed" \
    workload_context_no_identity_kept "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-l
  check "context-bundle script, an empty identity file on an empty home: 'the identity token could not be read', exit 1, nothing written, no request reaching the stub" \
    workload_context_no_identity "$ctx" run-m home-m "the identity token could not be read"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-m
  check "context-bundle script, an identity file with a line break inside the token on an empty home: 'the identity token could not be read' (it never reaches a header), exit 1, nothing written, no request reaching the stub" \
    workload_context_no_identity "$ctx" run-n home-n "the identity token could not be read"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-n
  check "context-bundle script, an identity file over 16 KiB (of allowed characters only) on an empty home: 'the identity token could not be read', exit 1, nothing written, no request reaching the stub" \
    workload_context_no_identity "$ctx" run-o home-o "the identity token could not be read"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-o
  check "context-bundle script, the identity file replaced between two attempts (the stub refuses the first token and puts the right one in the file before it answers): the second attempt at SOUL.md carries the new token and succeeds, exit 0 and 'fetched and wrote 4 files'; the file is read again for every attempt" \
    workload_context_reread "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-p
  # The off switch: 403 is the server's refusal, not an outage, so the marker
  # that keeps the files after any other failure does not let the agent start.
  check "context-bundle script, the server answers 403 (the stub's mode refuse, the right token) on the home of a first boot from the same URL: exit 1 and 'refused by the server (HTTP 403); the agent is not started and the files on the volume are left as they are', though the marker records this URL (a 404 there keeps the files and exits 0); SOUL.md, the three context files and the marker are unchanged, and the stub saw exactly one request, SOUL.md answered 403 (no second attempt, no later file)" \
    workload_context_refused_kept "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-q
  check "context-bundle script, the server answers 403 on an empty home: exit 1 and 'refused by the server (HTTP 403); the agent is not started and the files on the volume are left as they are', not 'first fetch failed and there is nothing to keep'; nothing written, one request for SOUL.md and no second attempt" \
    workload_context_refused_first "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-r
  if [ "$slow" = 1 ]; then
    check "context-bundle script, a body that drips past the 30 s deadline (the stub answers 200 and then sends one byte every 2 s) on an empty home: 'SOUL.md: failed: deadline (3 attempts)', exit 1 and 'first fetch failed and there is nothing to keep', nothing written, three requests for SOUL.md" \
      workload_context_deadline "$ctx"
    [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-s
  else
    printf 'SKIP  context-bundle script, a body that drips past the 30 s deadline: SOUL.md fails with "deadline (3 attempts)" and exit 1 (set VERIFY_SLOW_CONTEXT_BUNDLE=1; the three attempts of 30 s take about 100 s)\n'
  fi
  # The refusal remembered. The kubelet starts a failed init container again
  # in the same pod, and the off switch must hold when the server then fails
  # in another way: three runs on one home and one state directory, the
  # stand-in for the pod's emptyDir context-state.
  check "context-bundle script, the server answers 403 with HERMES_CONTEXT_BUNDLE_STATE_DIR at an empty directory, on the home of a first boot from the same URL: exit 1 and 'refused by the server (HTTP 403); the agent is not started and the files on the volume are left as they are' after one request; the home is unchanged, and the state directory holds exactly the empty file refused-by-server (mode 600)" \
    workload_context_refused_recorded "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-t
  check "context-bundle script, the next run on that home and that state directory, the server now answering 404 for SOUL.md (the right token): exit 1 and 'refused earlier in this pod (HTTP 403) and this fetch failed; the agent is not started and the files on the volume are left as they are', not exit 0 and 'the files already on the volume are kept', though the marker records this URL; the home is unchanged, refused-by-server is still there, three requests for SOUL.md" \
    workload_context_refused_held "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-u
  check "context-bundle script, the run after that, the server answering 200 for all four files: exit 0 and 'fetched and wrote 4 files', the home holds the new files and a marker, and refused-by-server is gone from the state directory (a fetch that succeeds ends the refusal)" \
    workload_context_refused_over "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-v
  check "context-bundle script, the server answers 403 for a later file only (the stub's mode refuse with a file name: SOUL.md and soul.md answer 200, system_prompt.md 403) on the home of a first boot from the same URL: exit 1 and 'refused by the server (HTTP 403); the agent is not started and the files on the volume are left as they are'; the home is unchanged (the two downloaded files are not written), and the stub saw exactly three requests, none for doctrine.md and no second attempt" \
    workload_context_refused_later "$ctx"
  [ "${_check_ok}" = 1 ] || workload_context_show "$ctx" run-w
  check "context-bundle script: nothing it printed in the ${n_runs} runs holds a piece of a token value (the stub's, the wrong one, the one with a line break, the oversized one)" \
    workload_context_no_token "$ctx"
  workload_context_work_close
}

# ------------------------------------------------------------------------------
# Helpers of the sign-in proxy checks (workload_probe, section 3a2;
# workload_access_probe at their end). workload_access_* like the helpers
# above; they run inside verify (they read BIN and KC), except the ones that
# only read the files of one script run, which take the work directory as
# their first argument.
# ------------------------------------------------------------------------------

# What a helper below read when it failed, on one line, for the caller's
# message after the FAIL (check runs the helpers in this shell and silences
# them). Rendered fields and configuration only: the block holds no secret,
# and no helper puts a generated value here.
_workload_access_seen=""

# workload_access_rendered NS XR URL OBJECTS WANT: Workload XR composed the
# Objects WANT (workload_access_composed) and is Synced=True with
# status.access.url URL and status.objects OBJECTS.
workload_access_rendered() {
  workload_access_composed "$1" "$2" "$5" || return 1
  [ "$(workload_field "$1" "$2" '{.status.conditions[?(@.type=="Synced")].status}|{.status.access.url}|{.status.objects}')" = "True|$3|$4" ]
}

# workload_access_crd_is XRD PATH WANT: one field of the v1alpha1 schema of the
# CRD Crossplane generated from XRD; PATH starts below the schema's top
# properties (.spec.properties.access..., .status.properties.access...). A
# list or a map prints as kubectl prints one, ["a","b"] or {"a":"b"} with its
# keys sorted; a field that is not there prints as the empty string. A failed
# read is false.
workload_access_crd_is() {
  local got
  got="$("$BIN/kubectl" --kubeconfig "$KC" get "customresourcedefinition.apiextensions.k8s.io/$1" \
    -o "jsonpath={.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties$2}" 2>/dev/null)" || return 1
  [ "$got" = "$3" ]
}

# workload_access_crd_rules XRD PATH: print how many CEL rules
# (x-kubernetes-validations entries with a rule text) the v1alpha1 schema of
# that CRD has at PATH, 0 when it has none. A failed read is false.
workload_access_crd_rules() {
  local out
  out="$("$BIN/kubectl" --kubeconfig "$KC" get "customresourcedefinition.apiextensions.k8s.io/$1" \
    -o "jsonpath={range .spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties$2.x-kubernetes-validations[*]}{.rule}{\"\\n\"}{end}" 2>/dev/null)" || return 1
  grep -c . <<<"$out" || true
}

# workload_access_crd_current XRD: the CRD the API server holds is the one the
# XRD of this tree renders, told by three things an older CRD does not have:
# spec.access.oidc.allowAnyAccount of type boolean, two CEL rules on
# spec.access.session and four on the items of spec.access.publicPaths. Read
# from the CRD, never from the XRD: when the API server refuses the CRD
# Crossplane renders from an XRD (seen here on 2026-12-29, for a default of
# session that failed its own CEL rule), the XRD still reports Established and
# the plane keeps the old CRD without a word. What was read is left in
# _workload_access_seen.
workload_access_crd_current() {
  local a=.spec.properties.access.properties t s p
  _workload_access_seen=""
  t="$("$BIN/kubectl" --kubeconfig "$KC" get "customresourcedefinition.apiextensions.k8s.io/$1" \
    -o "jsonpath={.spec.versions[?(@.name==\"v1alpha1\")].schema.openAPIV3Schema.properties$a.oidc.properties.allowAnyAccount.type}" 2>/dev/null)" || return 1
  s="$(workload_access_crd_rules "$1" "$a.session")" || return 1
  p="$(workload_access_crd_rules "$1" "$a.publicPaths.items")" || return 1
  _workload_access_seen="spec.access.oidc.allowAnyAccount has the type '${t}', spec.access.session ${s} CEL rule(s) and the items of spec.access.publicPaths ${p}"
  [ "$t" = boolean ] && [ "$s" = 2 ] && [ "$p" = 4 ]
}

# workload_access_crd_ready XRD: the generated CRD has the block as the XRD
# declares it: spec.access requires host and oidc, oidc requires issuer and
# clientId, the schema defaults the minimal fixture is compared with are there
# (scopes [openid], session {refreshInterval 2m, maxLifetime 12h} and the same
# two on the fields themselves), status.access.url is a string, and neither
# port (an integer) nor proxyImage (a string) has a default: the Composition
# fills those two in, so the pinned proxy tag is written there alone.
workload_access_crd_ready() {
  local a=.spec.properties.access.properties
  workload_access_crd_is "$1" .spec.properties.access.required '["host","oidc"]' || return 1
  workload_access_crd_is "$1" "$a.oidc.required" '["issuer","clientId"]' || return 1
  # The type first: an empty default must be read off a field that is there.
  workload_access_crd_is "$1" "$a.proxyImage.type" string || return 1
  workload_access_crd_is "$1" "$a.proxyImage.default" "" || return 1
  workload_access_crd_is "$1" "$a.port.type" integer || return 1
  workload_access_crd_is "$1" "$a.port.default" "" || return 1
  workload_access_crd_is "$1" "$a.oidc.properties.scopes.default" '["openid"]' || return 1
  workload_access_crd_is "$1" "$a.session.default" '{"maxLifetime":"12h","refreshInterval":"2m"}' || return 1
  workload_access_crd_is "$1" "$a.session.properties.refreshInterval.default" 2m || return 1
  workload_access_crd_is "$1" "$a.session.properties.maxLifetime.default" 12h || return 1
  workload_access_crd_is "$1" .status.properties.access.properties.url.type string
}

# The image of the container access-proxy as workload_access_pin last read it
# (an image name, no secret).
_workload_access_image=""

# workload_access_pin NS DEPLOYMENT XRD: read the image of the container
# access-proxy of DEPLOYMENT, whose Workload sets no spec.access.proxyImage,
# into _workload_access_image: the Composition's default, the one place the
# pin is written. True when it is pinned (its last path component carries a
# tag other than latest, or a digest) and the CRD of XRD has no default for
# spec.access.proxyImage, so that the Composition's is the only one.
workload_access_pin() {
  local i
  i="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" \
    -o 'jsonpath={.spec.template.spec.containers[?(@.name=="access-proxy")].image}' 2>/dev/null)" || return 1
  _workload_access_image="$i"
  case "${i##*/}" in ""|*:latest) return 1 ;; *:*) ;; *) return 1 ;; esac
  workload_access_crd_is "$3" .spec.properties.access.properties.proxyImage.default ""
}

# workload_access_objects NS XR TARGET_NS: the two Objects of the block as the
# Composition renders them: <XR>-accessconfig, composed from XR under the name
# accessconfig, carrying a v1 ConfigMap <XR>-access-proxy for TARGET_NS, and
# <XR>-accessingress, under the name accessingress, carrying a
# networking.k8s.io/v1 Ingress <XR>-access; each with one dependsOn, on
# <XR>-namespace. The Objects' names have no dash in their last part; the
# names inside the target cluster are what they were.
workload_access_objects() {
  local p='{.metadata.labels.crossplane\.io/composite}|{.metadata.annotations.crossplane\.io/composition-resource-name}|{.spec.forProvider.manifest.apiVersion}/{.spec.forProvider.manifest.kind}|{.spec.forProvider.manifest.metadata.name}|{.spec.forProvider.manifest.metadata.namespace}|{.spec.references[*].dependsOn.name}'
  workload_resource_jsonpath_is object.kubernetes.m.crossplane.io "$1" "$2-accessconfig" "$p" \
    "$2|accessconfig|v1/ConfigMap|$2-access-proxy|$3|$2-namespace" || return 1
  workload_resource_jsonpath_is object.kubernetes.m.crossplane.io "$1" "$2-accessingress" "$p" \
    "$2|accessingress|networking.k8s.io/v1/Ingress|$2-access|$3|$2-namespace"
}

# workload_access_objects_synced NS XR WANT: every Object composed from XR
# with its Synced and Ready status, as "<resource name>=<Synced>/<Ready>"
# sorted and joined by one space (a trailing one included), equals WANT.
workload_access_objects_synced() {
  local got
  got="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io -l "crossplane.io/composite=$2" \
    -o 'jsonpath={range .items[*]}{.metadata.annotations.crossplane\.io/composition-resource-name}={.status.conditions[?(@.type=="Synced")].status}/{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null \
    | sort | tr '\n' ' ')" || return 1
  _workload_access_seen="$got"
  [ "$got" = "$3" ]
}

# workload_access_composed NS XR WANT: the composition-resource-names of the
# Objects composed from XR, sorted and joined by one space (a trailing one
# included), equal WANT.
workload_access_composed() {
  local got
  got="$(composed_resources "$BIN/kubectl" "$KC" "$1" "$2" object.kubernetes.m.crossplane.io | cut -d' ' -f2 | sort | tr '\n' ' ')" || return 1
  _workload_access_seen="$got"
  [ "$got" = "$3" ]
}

# workload_access_proxy_yaml NS CONFIGMAP: print the text of the key
# oauth2-proxy.yaml of CONFIGMAP, the sign-in proxy's configuration (no
# secret: the issuer, the client id and the claim). False when the ConfigMap
# or the key is missing or the text is empty.
workload_access_proxy_yaml() {
  local y
  y="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get configmap "$2" -o 'go-template={{index .data "oauth2-proxy.yaml"}}' 2>/dev/null)" || return 1
  case "$y" in ""|"<no value>") return 1 ;; esac
  printf '%s' "$y"
}

# workload_access_configmap NS CONFIGMAP: CONFIGMAP holds exactly the keys
# client-secret and oauth2-proxy.yaml, and client-secret is there and empty
# (the file a public client's secret is read from). len fails on a key that is
# missing, so an absent key is not taken for an empty one.
workload_access_configmap() {
  local keys n
  keys="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get configmap "$2" \
    -o 'go-template={{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null)" || return 1
  [ "$(printf '%s' "$keys" | tr '\n' ' ')" = "client-secret oauth2-proxy.yaml" ] || return 1
  n="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get configmap "$2" -o 'go-template={{len (index .data "client-secret")}}' 2>/dev/null)" || return 1
  [ "$n" = 0 ]
}

# workload_access_proxy_config NS CONFIGMAP: print the settings of the proxy's
# configuration on one line, in this order and joined by "|": the server's
# bind address; the upstream's id, path and uri; the injected header's name and
# the file its value is read from; the provider's id, type, clientID,
# clientSecretFile, code_challenge_method and scope; oidcConfig's issuerURL,
# userIDClaim, emailClaim, insecureAllowUnverifiedEmail, audienceClaims and
# groupsClaim; and the provider's allowedGroups (a field that is absent prints
# as the empty string, a list as kubectl prints one). The text is YAML inside
# a ConfigMap string and the harness has no YAML tool of its own, so kubectl
# is the parser, as for openclaw.json (workload_openclaw_gateway): the text is
# placed, indented, under the key `parsed` of a throwaway v1 ConfigMap
# document and read back with jsonpath through a client-side dry run, which
# sends nothing to the API server and fails on text that is not YAML.
workload_access_proxy_config() {
  local y pr='{.parsed.providers[*]' oc='{.parsed.providers[*].oidcConfig'
  y="$(workload_access_proxy_yaml "$1" "$2")" || return 1
  { printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: access-proxy-probe\nparsed:\n'
    printf '%s\n' "$y" | sed 's/^/  /'; } \
    | "$BIN/kubectl" --kubeconfig "$KC" create --dry-run=client --validate=false -f - \
        -o "jsonpath={.parsed.server.bindAddress}|{.parsed.upstreamConfig.upstreams[*].id}|{.parsed.upstreamConfig.upstreams[*].path}|{.parsed.upstreamConfig.upstreams[*].uri}|{.parsed.injectRequestHeaders[*].name}|{.parsed.injectRequestHeaders[*].values[*].secretSource.fromFile}|${pr}.id}|${pr}.provider}|${pr}.clientID}|${pr}.clientSecretFile}|${pr}.code_challenge_method}|${pr}.scope}|${oc}.issuerURL}|${oc}.userIDClaim}|${oc}.emailClaim}|${oc}.insecureAllowUnverifiedEmail}|${oc}.audienceClaims}|${oc}.groupsClaim}|${pr}.allowedGroups}" 2>/dev/null
}

# workload_access_proxy_config_is NS CONFIGMAP WANT: that line equals WANT.
workload_access_proxy_config_is() {
  _workload_access_seen="$(workload_access_proxy_config "$1" "$2")" || { _workload_access_seen=""; return 1; }
  [ "${_workload_access_seen}" = "$3" ]
}

# workload_access_checksum NS DEPLOYMENT CONFIGMAP: the pod template's
# annotation checksum/access-config is the sha256 of the configuration text as
# the ConfigMap holds it, without the line break that ends it (worked out
# here, with sha256sum fed from a builtin), so a changed configuration is a
# changed pod template.
workload_access_checksum() {
  local y want
  y="$(workload_access_proxy_yaml "$1" "$3")" || return 1
  want="$(printf '%s' "$y" | sha256sum | cut -d' ' -f1)" || return 1
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || return 1
  _workload_access_seen="the harness computed ${want}"
  workload_resource_jsonpath_is deployment "$1" "$2" '{.spec.template.metadata.annotations.checksum/access-config}' "$want"
}

# workload_access_init NS DEPLOYMENT INDEX IMAGE URL NAMES: the pod's init
# containers are exactly NAMES, in that order, and the one at INDEX is
# access-setup as the Composition promises it: the agent's image IMAGE,
# command /usr/bin/python3 -I -c and the script, exactly five variables in
# this order and all plain values (HERMES_HOME /opt/data,
# HERMES_ACCESS_PUBLIC_URL the value URL, HERMES_ACCESS_IMAGE the value IMAGE,
# HERMES_ACCESS_HERMES_BIN and HERMES_ACCESS_CONFIG_EXAMPLE the image's two
# paths, fixed text), no valueFrom on any of them, and no envFrom on the
# container (read on its own: the field must be absent), so no Secret reaches
# it and the env list is all of its environment. Neither directory of the
# secrets is among its variables any more.
workload_access_init() {
  local c="{.spec.template.spec.initContainers[$3]"
  workload_resource_jsonpath_is deployment "$1" "$2" '{.spec.template.spec.initContainers[*].name}' "$6" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.image}|${c}.command[0]} ${c}.command[1]} ${c}.command[2]}" \
    "access-setup|$4|/usr/bin/python3 -I -c" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.env[*].name}" \
    "HERMES_HOME HERMES_ACCESS_PUBLIC_URL HERMES_ACCESS_IMAGE HERMES_ACCESS_HERMES_BIN HERMES_ACCESS_CONFIG_EXAMPLE" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.env[0].value}|${c}.env[1].value}|${c}.env[2].value}|${c}.env[3].value}|${c}.env[4].value}" \
    "/opt/data|$5|$4|/opt/hermes/bin/hermes|/opt/hermes/cli-config.yaml.example" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.env[*].valueFrom}" "access-setup|" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.envFrom}" "access-setup|"
}

# workload_access_init_guard NS DEPLOYMENT INDEX CPU MEMORY: that init
# container's security context, resources and mounts: no privilege escalation,
# ALL capabilities dropped and exactly CHOWN, DAC_OVERRIDE, SETUID and SETGID
# added, seccomp RuntimeDefault; requests 50m and 64Mi under the limits CPU and
# MEMORY (the agent's own); and its whole mount list is data at /opt/data, not
# read-only. So neither access-token nor access-cookie is mounted in the
# container that runs Hermes's own command, which may load code from the data
# volume.
workload_access_init_guard() {
  local c="{.spec.template.spec.initContainers[$3]"
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.name}|${c}.securityContext.allowPrivilegeEscalation}|${c}.securityContext.capabilities.drop[*]}|${c}.securityContext.capabilities.add[*]}|${c}.securityContext.seccompProfile.type}" \
    "access-setup|false|ALL|CHOWN DAC_OVERRIDE SETUID SETGID|RuntimeDefault" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.resources.requests.cpu}|${c}.resources.requests.memory}|${c}.resources.limits.cpu}|${c}.resources.limits.memory}" \
    "50m|64Mi|$4|$5" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.volumeMounts[*].name}|${c}.volumeMounts[*].mountPath}|${c}.volumeMounts[*].readOnly}" \
    "data|/opt/data|"
}

# workload_access_secrets_init NS DEPLOYMENT INDEX IMAGE: the init container
# at INDEX is access-secrets as the Composition promises it: the agent's image
# IMAGE, command /usr/bin/python3 -I -c and the script, exactly the two
# variables HERMES_ACCESS_TOKEN_DIR=/var/lib/access/token and
# HERMES_ACCESS_COOKIE_DIR=/var/lib/access/cookie, plain values (no
# valueFrom), and no envFrom on the container, so those two are all of its
# environment.
workload_access_secrets_init() {
  local c="{.spec.template.spec.initContainers[$3]"
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.image}|${c}.command[0]} ${c}.command[1]} ${c}.command[2]}" \
    "access-secrets|$4|/usr/bin/python3 -I -c" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.env[*].name}|${c}.env[0].value}|${c}.env[1].value}" \
    "HERMES_ACCESS_TOKEN_DIR HERMES_ACCESS_COOKIE_DIR|/var/lib/access/token|/var/lib/access/cookie" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.env[*].valueFrom}" "access-secrets|" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.envFrom}" "access-secrets|"
}

# workload_access_secrets_guard NS DEPLOYMENT INDEX: that init container's
# security context, resources and mounts. The security context whole, as the
# JSON kubectl prints for it (keys sorted), so a field more is a mismatch:
# runAsUser 0 and runAsGroup 0, no privilege escalation, a read-only root
# filesystem, ALL capabilities dropped and none added (no add key), seccomp
# RuntimeDefault. Requests 20m and 32Mi under the fixed limits 250m and 64Mi.
# And its whole mount list is access-token at /var/lib/access/token and
# access-cookie at /var/lib/access/cookie, neither read-only: it does not
# mount data, the volume the agent can write.
workload_access_secrets_guard() {
  local c="{.spec.template.spec.initContainers[$3]"
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.name}|${c}.securityContext}" \
    'access-secrets|{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true,"runAsGroup":0,"runAsUser":0,"seccompProfile":{"type":"RuntimeDefault"}}' || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.resources.requests.cpu}|${c}.resources.requests.memory}|${c}.resources.limits.cpu}|${c}.resources.limits.memory}" \
    "20m|32Mi|250m|64Mi" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.volumeMounts[*].name}|${c}.volumeMounts[*].mountPath}|${c}.volumeMounts[*].readOnly}" \
    "access-token access-cookie|/var/lib/access/token /var/lib/access/cookie|"
}

# workload_access_inits_with_bundle NS DEPLOYMENT IMAGE URL XR_NS: with a
# contextBundle beside the block, the init containers are context-bundle,
# access-setup and access-secrets, in that order, the last two as without the
# bundle (workload_access_init at index 1 and its mounts,
# workload_access_secrets_init and its mounts at index 2), and the Workload
# DEPLOYMENT in XR_NS reports status.objects 8.
workload_access_inits_with_bundle() {
  workload_access_init "$1" "$2" 1 "$3" "$4" "context-bundle access-setup access-secrets" || return 1
  workload_access_init_guard "$1" "$2" 1 2 4Gi || return 1
  workload_access_secrets_init "$1" "$2" 2 "$3" || return 1
  workload_access_secrets_guard "$1" "$2" 2 || return 1
  workload_jsonpath_is "$5" "$2" '{.status.objects}' 8
}

# workload_access_agent NS DEPLOYMENT: what the block adds to the agent's own
# container and nothing more. The pod's containers are hermes and access-proxy,
# in that order; hermes has its four variables and then
# HERMES_DASHBOARD_SESSION_TOKEN, a plain value that is the path of the token
# file (file:/var/lib/access/token/session-token, never the token); its one
# port is still api 8642; it mounts data and, read-only, access-token; and
# nothing in the container, read whole as kubectl prints it, mentions 9120
# (the Webapp's port is not exposed), the volume access-cookie (with the
# cookie secret a session could be forged), access-config or /etc/access-proxy.
workload_access_agent() {
  local c='{.spec.template.spec.containers[0]' whole
  workload_resource_jsonpath_is deployment "$1" "$2" '{.spec.template.spec.containers[*].name}' "hermes access-proxy" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.env[*].name}" \
    "API_SERVER_ENABLED API_SERVER_HOST API_SERVER_PORT HERMES_HOME HERMES_DASHBOARD_SESSION_TOKEN" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.env[4].value}|${c}.env[4].valueFrom}" \
    "file:/var/lib/access/token/session-token|" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.ports[*].name}|${c}.ports[*].containerPort}" "api|8642" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.volumeMounts[*].name}|${c}.volumeMounts[*].mountPath}|${c}.volumeMounts[?(@.name==\"access-token\")].readOnly}" \
    "data access-token|/opt/data /var/lib/access/token|true" || return 1
  whole="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" -o 'jsonpath={.spec.template.spec.containers[0]}' 2>/dev/null)" || return 1
  [ -n "$whole" ] || return 1
  case "$whole" in *9120*|*access-cookie*|*access-config*|*/etc/access-proxy*) return 1 ;; esac
  return 0
}

# workload_access_want_args HOST REFRESH EXPIRE [ROUTE...]: print the
# arguments the Composition promises for the proxy, one per line and in its
# order: the ten fixed ones, with the redirect address of HOST, the two cookie
# flags (SameSite lax, the __Host- name) and the two durations, then one
# --skip-auth-route per ROUTE (a regex, as the Composition derives it from a
# public path: the path anchored at both ends, its dots escaped).
workload_access_want_args() {
  local host="$1" refresh="$2" expire="$3" r
  shift 3
  printf '%s\n' "--alpha-config=/etc/access-proxy/oauth2-proxy.yaml" "--email-domain=*" \
    "--redirect-url=https://${host}/oauth2/callback" "--skip-provider-button=true" "--cookie-secure=true" \
    "--cookie-samesite=lax" "--cookie-name=__Host-oauth2_proxy" \
    "--cookie-refresh=${refresh}" "--cookie-expire=${expire}" "--cookie-secret-file=/var/lib/access/cookie/cookie-secret"
  for r in "$@"; do printf '%s\n' "--skip-auth-route=${r}"; done
}

# workload_access_proxy_is NS DEPLOYMENT IMAGE WANT_ARGS: the second container
# is access-proxy at IMAGE, with no command of its own (the image's entry
# point) and exactly the arguments WANT_ARGS (workload_access_want_args: one
# per line, compared whole, so one more, one fewer or two swapped is a
# mismatch).
workload_access_proxy_is() {
  local got
  workload_resource_jsonpath_is deployment "$1" "$2" \
    '{.spec.template.spec.containers[1].name}|{.spec.template.spec.containers[1].image}|{.spec.template.spec.containers[1].command}' \
    "access-proxy|$3|" || return 1
  got="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get deployment "$2" \
    -o 'jsonpath={range .spec.template.spec.containers[1].args[*]}{@}{"\n"}{end}' 2>/dev/null)" || return 1
  _workload_access_seen="${got//$'\n'/ }"
  [ "$got" = "$4" ]
}

# workload_access_proxy_runtime NS DEPLOYMENT: how that container runs: its one
# port access 4180, readiness and liveness probes on /ping at that port; not
# root, no privilege escalation, a read-only root filesystem, ALL capabilities
# dropped and none added, seccomp RuntimeDefault; requests 20m and 64Mi, a
# memory limit of 128Mi and no CPU limit; no environment at all; and its three
# mounts, access-config at /etc/access-proxy, access-token and access-cookie
# at their paths, each read-only.
workload_access_proxy_runtime() {
  local c='{.spec.template.spec.containers[1]'
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.ports[*].name}|${c}.ports[*].containerPort}|${c}.readinessProbe.httpGet.path}|${c}.readinessProbe.httpGet.port}|${c}.livenessProbe.httpGet.path}|${c}.livenessProbe.httpGet.port}" \
    "access|4180|/ping|access|/ping|access" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.securityContext.runAsNonRoot}|${c}.securityContext.allowPrivilegeEscalation}|${c}.securityContext.readOnlyRootFilesystem}|${c}.securityContext.capabilities.drop[*]}|${c}.securityContext.capabilities.add[*]}|${c}.securityContext.seccompProfile.type}" \
    "true|false|true|ALL||RuntimeDefault" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" \
    "${c}.resources.requests.cpu}|${c}.resources.requests.memory}|${c}.resources.limits.cpu}|${c}.resources.limits.memory}" \
    "20m|64Mi||128Mi" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.env}|${c}.envFrom}" "|" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${c}.volumeMounts[*].name}|${c}.volumeMounts[*].mountPath}|${c}.volumeMounts[*].readOnly}" \
    "access-config access-token access-cookie|/etc/access-proxy /var/lib/access/token /var/lib/access/cookie|true true true"
}

# workload_access_volumes NS DEPLOYMENT XR: the pod's volumes are exactly data,
# access-config, access-token and access-cookie: access-config is the
# ConfigMap <XR>-access-proxy, and the other two are each an emptyDir in
# memory with a size limit of 1Mi (compared as the JSON kubectl prints, so a
# third field is a mismatch).
workload_access_volumes() {
  local v='{.spec.template.spec.volumes' mem='{"medium":"Memory","sizeLimit":"1Mi"}'
  workload_resource_jsonpath_is deployment "$1" "$2" "${v}[*].name}" "data access-config access-token access-cookie" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${v}[?(@.name==\"access-config\")].configMap.name}" "$3-access-proxy" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${v}[?(@.name==\"access-token\")].emptyDir}" "$mem" || return 1
  workload_resource_jsonpath_is deployment "$1" "$2" "${v}[?(@.name==\"access-cookie\")].emptyDir}" "$mem"
}

# workload_access_deployment_free NS XR: the Object that carries XR's
# Deployment has dependsOn references (the read succeeded and is not empty)
# and <XR>-accessconfig is not among them. provider-kubernetes keeps its
# referred-by finalizer on a referenced Object after the reference is dropped,
# so with that reference the removal of spec.access left the config Object
# (then named <XR>-access-config) in deletion for good (seen here on
# 2026-12-29).
workload_access_deployment_free() {
  local refs
  refs="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get object.kubernetes.m.crossplane.io "$2-deployment" \
    -o 'jsonpath={.spec.references[*].dependsOn.name}' 2>/dev/null)" || return 1
  [ -n "$refs" ] || return 1
  case " $refs " in *" $2-accessconfig "*) return 1 ;; esac
  return 0
}

# workload_access_ingress NS XR HOST SECRET: the Ingress <XR>-access in NS, in
# one comparison: ingressClassName nginx, one rule for HOST with path / of
# type Prefix to Service XR port 4180, and one spec.tls entry that lists HOST
# with the secretName SECRET (the empty string: no secretName at all, so the
# ingress controller's default certificate serves the host).
workload_access_ingress() {
  workload_resource_jsonpath_is ingress "$1" "$2-access" \
    '{.spec.ingressClassName}|{.spec.rules[*].host}|{.spec.tls[*].hosts[*]}|{.spec.tls[*].secretName}|{.spec.rules[*].http.paths[*].path}|{.spec.rules[*].http.paths[*].pathType}|{.spec.rules[*].http.paths[*].backend.service.name}|{.spec.rules[*].http.paths[*].backend.service.port.number}' \
    "nginx|$3|$3|$4|/|Prefix|$2|4180"
}

# workload_access_condition NS XR URL: Workload XR has the condition
# AccessConfigured=True with reason Rendered and a message that names URL.
workload_access_condition() {
  local m
  workload_jsonpath_is "$1" "$2" \
    '{.status.conditions[?(@.type=="AccessConfigured")].status}|{.status.conditions[?(@.type=="AccessConfigured")].reason}' "True|Rendered" || return 1
  m="$(workload_field "$1" "$2" '{.status.conditions[?(@.type=="AccessConfigured")].message}')" || return 1
  case "$m" in *"$3"*) return 0 ;; esac
  return 1
}

# workload_access_conditions NS XR: print the conditions of Workload XR on one
# line, for the message after a FAIL. Never fails.
workload_access_conditions() {
  workload_field "$1" "$2" '{range .status.conditions[*]}{.type}={.status} ({.reason}) {.message}; {end}' || true
}

# workload_access_column NS XR URL: the table kubectl prints for the
# namespaced XR. With -o wide the header has ACCESS right after PUBLISH and
# the row has URL as one of its cells (its position is not compared: PUBLISH
# is empty for this Workload and an empty cell shifts every field after it);
# in the default output neither is there, since the column has priority 1.
workload_access_column() {
  local out hdr row
  out="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get workloads.platform.railway.crossplane.io "$2" -o wide 2>/dev/null)" || return 1
  hdr="$(printf '%s\n' "$out" | awk 'NR==1{$1=$1; print}')"; row="$(printf '%s\n' "$out" | awk 'NR==2{$1=$1; print}')"
  case " $hdr " in *" PUBLISH ACCESS "*) ;; *) return 1 ;; esac
  case " $row " in "$2 "*" $3 "*|" $2 "*" $3 "*) ;; *) return 1 ;; esac
  out="$("$BIN/kubectl" --kubeconfig "$KC" -n "$1" get workloads.platform.railway.crossplane.io "$2" 2>/dev/null)" || return 1
  hdr="$(printf '%s\n' "$out" | awk 'NR==1{$1=$1; print}')"; row="$(printf '%s\n' "$out" | awk 'NR==2{$1=$1; print}')"
  [ -n "$hdr" ] && [ -n "$row" ] || return 1
  case " $hdr " in *" ACCESS "*) return 1 ;; esac
  case " $row " in *" $3 "*) return 1 ;; esac
  return 0
}

# workload_access_plain NS XR TARGET_NS: what a hermes Deployment and Service
# without the block look like, shared by workload_access_absent and
# workload_access_removed: the pod's only container is hermes with its four
# variables, its one port 8642 and the one mount data; there is no init
# container, no volume but data and no annotation on the pod template; the
# Service has the one port api 8642; and neither the two Objects of the block
# nor the ConfigMap <XR>-access-proxy nor the Ingress <XR>-access exist. Every
# read must succeed (--ignore-not-found turns "absent" into an empty answer),
# so a dead API server cannot pass as "none".
workload_access_plain() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") out c='{.spec.template.spec.containers[0]' n
  workload_resource_jsonpath_is deployment "$3" "$2" \
    "{.spec.template.spec.containers[*].name}|{.spec.template.spec.initContainers}|{.spec.template.spec.volumes[*].name}|{.spec.template.metadata.annotations}|${c}.env[*].name}|${c}.ports[*].containerPort}|${c}.volumeMounts[*].name}" \
    "hermes||data||API_SERVER_ENABLED API_SERVER_HOST API_SERVER_PORT HERMES_HOME|8642|data" || return 1
  workload_resource_jsonpath_is service "$3" "$2" '{.spec.ports[*].name}|{.spec.ports[*].port}|{.spec.ports[*].targetPort}' "api|8642|8642" || return 1
  for n in "$2-accessconfig" "$2-accessingress"; do
    out="$("${k[@]}" -n "$1" get object.kubernetes.m.crossplane.io "$n" --ignore-not-found -o name 2>/dev/null)" || return 1
    [ -z "$out" ] || return 1
  done
  out="$("${k[@]}" -n "$3" get configmap "$2-access-proxy" --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ] || return 1
  out="$("${k[@]}" -n "$3" get ingress "$2-access" --ignore-not-found -o name 2>/dev/null)" || return 1
  [ -z "$out" ]
}

# workload_access_absent NS XR TARGET_NS: a hermes Workload that never had
# spec.access got nothing of it: workload_access_plain, its Objects the six of
# the preset with a host, no status.access and no AccessConfigured condition.
workload_access_absent() {
  workload_access_plain "$1" "$2" "$3" || return 1
  workload_access_composed "$1" "$2" "deployment ingress namespace pvc secret service " || return 1
  workload_jsonpath_is "$1" "$2" '{.status.access}|{.status.conditions[?(@.type=="AccessConfigured")].type}' "|"
}

# workload_access_removed NS XR TARGET_NS: what is left after the owner
# dropped spec.access: workload_access_plain again (the proxy container, the
# two init containers, the three volumes, the annotation, the Service port,
# the two Objects and what they applied are gone), the five Objects of the preset
# without a host, status.objects 5, an empty status.access.url, and
# AccessConfigured=False with reason NotRequested (so a stale True does not
# outlive the proxy). Whether status.access is then absent or an object with
# an empty url is not asserted: _workload_access_seen says which it was.
workload_access_removed() {
  local a
  _workload_access_seen=""
  workload_access_plain "$1" "$2" "$3" || return 1
  workload_access_composed "$1" "$2" "deployment namespace pvc secret service " || return 1
  workload_jsonpath_is "$1" "$2" \
    '{.status.access.url}|{.status.objects}|{.status.conditions[?(@.type=="AccessConfigured")].status}|{.status.conditions[?(@.type=="AccessConfigured")].reason}' \
    "|5|False|NotRequested" || return 1
  a="$(workload_field "$1" "$2" '{.status.access}')" || return 1
  if [ -z "$a" ]; then _workload_access_seen="status.access is absent"; else _workload_access_seen="status.access is ${a}"; fi
  return 0
}

# workload_access_claim_refused NS XR: Workload XR is Synced=False and the
# condition's message holds the text of the Composition's refusal of a claim
# name (the template's fail; admission cannot check a map's keys).
workload_access_claim_refused() {
  local s
  s="$(workload_field "$1" "$2" '{.status.conditions[?(@.type=="Synced")].status}|{.status.conditions[?(@.type=="Synced")].message}')" || return 1
  [ "${s%%|*}" = False ] || return 1
  case "${s#*|}" in *"is not allowed; use 1 to 64 letters"*) return 0 ;; esac
  return 1
}

# workload_access_durations WANT SRC VALUE...: one server-side dry run of the
# fixture SRC per VALUE, put, quoted, in place of its
# spec.access.session.refreshInterval. WANT is the word accepted, or a regex
# each refusal must match on its own (workload_admission_refuses). Stops at
# the first VALUE that does otherwise, which _workload_access_seen then names
# with the API server's answer (it quotes the rule and the fixture, nothing
# secret). The shape of workload_context_urls.
workload_access_durations() {
  local want="$1" src="$2" tmp v rc=0; shift 2
  _workload_access_seen=""
  [ "$#" -ge 1 ] && tmp="$(mktemp)" || return 1
  for v in "$@"; do
    if ! workload_derive_case "$src" "$tmp" "^      refreshInterval: \"${v}\"\$" -e "s|^      refreshInterval: .*\$|      refreshInterval: \"${v}\"|"; then
      _workload_access_seen="${v}: the case could not be derived from ${src##*/} (its layout changed)"; rc=1
    elif [ "$want" = accepted ]; then
      "$BIN/kubectl" --kubeconfig "$KC" apply --dry-run=server -f "$tmp" >/dev/null 2>&1 || rc=1
    else
      workload_admission_refuses "$tmp" "$want" || rc=1
    fi
    [ "$rc" = 1 ] || continue
    [ -n "${_workload_access_seen}" ] || _workload_access_seen="refreshInterval ${v}: the API server answered: $(workload_admission_answer "$tmp") (wanted: ${want})"
    break
  done
  rm -f "$tmp"
  return "$rc"
}

# The second public address and the second image of the script runs: other
# ones than the fixture's, so that what the marker records for them has
# another digest. The image is a name that is only hashed: nothing pulls it
# and nothing runs it.
WORKLOAD_ACCESS_OTHER_URL=https://other.example.com
WORKLOAD_ACCESS_OTHER_IMAGE=registry.example.com/hermes-agent:other

# The one line the access-secrets script prints when it has written its files.
WORKLOAD_ACCESS_SECRETS_DONE="wrote a new session token and a new cookie secret for this start of the pod"

# workload_access_settings_digest IMAGE URL: print the digest the access-setup
# script records in its marker for the agent's image IMAGE and the three
# settings it wants with the public address URL, the sha256 of
# "image=IMAGE\nwebapp.enabled=true\nwebapp.host=127.0.0.1\nwebapp.public_url=URL\n",
# worked out here (sha256sum fed from a builtin). False when no digest comes
# back.
workload_access_settings_digest() {
  local d
  d="$(printf 'image=%s\nwebapp.enabled=true\nwebapp.host=127.0.0.1\nwebapp.public_url=%s\n' "$1" "$2" | sha256sum | cut -d' ' -f1)" || return 1
  [[ "$d" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$d"
}

# workload_access_setup_runs CTX URL IMAGE: run the two init containers'
# scripts, CTX/access-setup.py and CTX/access-secrets.py as extracted from the
# rendered Deployment, with the host's python3, each time as the pod starts
# it: python3 -I -c with the script as the argument (neither is a secret).
# access-setup is run seventeen times (eleven when the harness runs as root,
# see below) and access-secrets four times. It asserts nothing about the
# runs: each leaves CTX/<run>.out (stdout and stderr) and CTX/<run>.rc (exit
# status) for the checks to read; CTX/<dir>.before is what
# workload_context_tree printed for <dir> before the run that must leave it
# alone. Returns 1, with the reason in CTX/setup.err, when a directory could
# not be prepared.
#
# What the host stands in for, access-setup. The script takes everything from
# its environment: the data volume, the public address (URL, the fixture's,
# or WORKLOAD_ACCESS_OTHER_URL), the agent's image, which it only hashes into
# its marker (IMAGE, the fixture's, or WORKLOAD_ACCESS_OTHER_IMAGE), and the
# paths of the two files of the image it uses,
# HERMES_ACCESS_HERMES_BIN (the hermes program, which it runs to set the
# Webapp's three settings) and HERMES_ACCESS_CONFIG_EXAMPLE (the example it
# copies when config.yaml is missing). The Composition sets the last two to
# the image's paths; here they name stand-ins under CTX (stand_in): a small
# example file, and a /bin/sh program that appends one line per call to the
# file `calls` beside it ("<number of arguments>|<HERMES_HOME>|<HOME>|<a
# letter for each HERMES_ACCESS_* variable it was given, so nothing when the
# script passed none on>|<argument>|...") and exits 0, or with a chosen code
# when its third argument is a chosen key. It prints nothing and changes
# nothing else: config.yaml is never edited by it. No run of this script is
# given a directory for the secrets: it has no variable for one any more.
#
# Not root. The script, when it is not root, changes no owner and starts
# hermes as the caller, so the stand-in runs as the harness's user. As root it
# would start hermes as uid and gid 10000, which cannot reach a program under
# CTX (mode 700, the harness's): the six runs that start one, or try to
# (run-c, run-i to run-l and run-q), are then not made, CTX/root-host is left
# and the caller prints one SKIP line for them.
#   run-a  a data volume as a second boot finds it: a config.yaml, and the
#          marker .access-config recording the digest for IMAGE and URL, which
#          the harness works out itself (workload_access_settings_digest) and
#          writes; the stand-in stand-in-a. The script must take the marker
#          for its own and call nothing.
#   run-b  the same volume and stand-in again, as when the kubelet starts the
#          container again in the same pod.
#   run-c  home-c, the same volume, but the public address is another one
#          (WORKLOAD_ACCESS_OTHER_URL), so the marker records another digest
#          and the script has to call hermes, and HERMES_ACCESS_HERMES_BIN
#          names CTX/absent/hermes, which does not exist.
#   run-d  home-d, an empty volume, so the script has to copy the example, and
#          HERMES_ACCESS_CONFIG_EXAMPLE names CTX/absent/cli-config.yaml.example,
#          which does not exist.
#   run-e  home-e as home-a, the address written with http://.
#   run-f  HERMES_HOME not set (no volume is named at all).
#   run-g  home-g, whose config.yaml is a symbolic link to the file
#          outside-g/target (never under a home).
#   run-h  home-h, an empty volume, HERMES_ACCESS_IMAGE not set.
#   run-i  a first boot: home-i, an empty volume, and the stand-in stand-in-i.
#          Afterwards home-i is copied to home-i.after-i, the stand-in's calls
#          to calls.after-i, and home-i is listed into home-i.tree-i.
#   run-j  the same volume and stand-in again: the marker run-i wrote is the
#          script's own now. The calls are copied to calls.after-j and home-i
#          is listed into home-i.tree-j.
#   run-k  the same once more with the other public address. The marker is
#          copied to home-i.marker-k and the calls to calls.after-k.
#   run-q  the same once more, still with the other public address, and the
#          other image (WORKLOAD_ACCESS_OTHER_IMAGE): the run after run-k,
#          named out of order so that the other runs keep their letters.
#   run-l  home-l as home-a, the other public address (so hermes is called),
#          and the stand-in stand-in-l, which exits 7 when asked to set
#          webapp.host, the second of the three.
#   run-m  home-m, an empty volume, with neither HERMES_ACCESS_HERMES_BIN nor
#          HERMES_ACCESS_CONFIG_EXAMPLE set (the script must name the first).
#   run-n  home-n, likewise, HERMES_ACCESS_CONFIG_EXAMPLE alone not set.
#   run-o  home-o, likewise, both set to a relative path.
#   run-p  home-p, likewise, HERMES_ACCESS_CONFIG_EXAMPLE alone relative.
# The runs that name no stand-in of their own (e to h, and the program of n
# and p) name the one in CTX/stand-in; none of them gets as far as starting it.
#
# access-secrets takes the two directories of the secrets from its
# environment and nothing else; it starts no program, so its four runs are
# made as root too:
#   sec-a  empty token-a and cookie-a, which are copied to .after-a.
#   sec-b  the same two directories again, as at the next start of the pod's
#          init containers.
#   sec-c  HERMES_ACCESS_TOKEN_DIR not set; an empty cookie-c.
#   sec-d  an empty token-d, and a cookie directory that does not exist.
# At the end CTX/value.patterns holds the generated values, one per line, for
# workload_access_setup_valueless: the session token and the cookie secret of
# sec-a and of sec-b (four lines). They are written by cat from the files,
# never an argument and never printed. A file that is missing or empty leaves
# a line that starts with "<no value" instead, which is no value and matches
# no output.
#
# The body is a subshell: it drops the harness's secrets from the environment
# the scripts inherit and makes its files with umask 077.
workload_access_setup_runs() (
  ctx="$1"; url="$2"; image="$3"; other="${WORKLOAD_ACCESS_OTHER_URL}"; other_image="${WORKLOAD_ACCESS_OTHER_IMAGE}"
  fail() { printf '%s\n' "$*" > "$ctx/setup.err"; exit 1; }
  why() { tail -n 1 "$ctx/prep.err" 2>/dev/null | cut -c1-200; }
  trap 'exit 130' INT TERM HUP
  umask 077
  unset RAILWAY_TOKEN DIGITALOCEAN_TOKEN CONTROL_PLANE_ENCRYPTION_KEY CONTROL_PLANE_DASHBOARD_PASSWORD CONTROL_PLANE_PKI_KEY \
    HERMES_HOME HERMES_ACCESS_PUBLIC_URL HERMES_ACCESS_IMAGE HERMES_ACCESS_TOKEN_DIR HERMES_ACCESS_COOKIE_DIR \
    HERMES_DASHBOARD_SESSION_TOKEN HERMES_ACCESS_HERMES_BIN HERMES_ACCESS_CONFIG_EXAMPLE

  script="$(cat "$ctx/access-setup.py" 2>/dev/null)" && [ -n "$script" ] \
    || fail "the extracted script ${ctx}/access-setup.py could not be read"
  secrets_script="$(cat "$ctx/access-secrets.py" 2>/dev/null)" && [ -n "$secrets_script" ] \
    || fail "the extracted script ${ctx}/access-secrets.py could not be read"
  [ -n "$image" ] || fail "no agent image was given for HERMES_ACCESS_IMAGE"
  digest="$(workload_access_settings_digest "$image" "$url")" || fail "sha256sum gave no digest for the image and the three wanted settings"

  # home NAME: a data volume whose settings a first boot has set: a
  # config.yaml (its content is the harness's; the script only asks whether it
  # is a regular file) and the marker for URL.
  home() {
    mkdir "$ctx/$1" && printf 'probe: a config.yaml written by the harness\n' > "$ctx/$1/config.yaml" \
      && printf 'settings-sha256: %s\n' "$digest" > "$ctx/$1/.access-config"
  }
  # stand_in DIR [KEY CODE]: the two files of the image, under CTX/DIR: the
  # example of config.yaml, and the program `hermes`, which records each call
  # in CTX/DIR/calls (the line is described above) and exits 0, or CODE when
  # its third argument, the setting's name, is KEY. Shell builtins only, so
  # the PATH the script gives it does not matter. A call it cannot record
  # exits 97, which no run here expects.
  stand_in() {
    mkdir "$ctx/$1" && printf 'probe: the example of config.yaml, a stand-in written by the harness\n' > "$ctx/$1/cli-config.yaml.example" \
      && printf '%s\n' "${2:-}" > "$ctx/$1/fail-key" && printf '%s\n' "${3:-0}" > "$ctx/$1/exit-code" \
      && cat > "$ctx/$1/hermes" <<'STAND_IN' && chmod 700 "$ctx/$1/hermes"
#!/bin/sh
d="${0%/*}"
{ printf '%s|%s|%s|' "$#" "${HERMES_HOME-<unset>}" "${HOME-<unset>}"
  printf '%s' "${HERMES_ACCESS_PUBLIC_URL+U}${HERMES_ACCESS_IMAGE+I}${HERMES_ACCESS_TOKEN_DIR+T}${HERMES_ACCESS_COOKIE_DIR+C}${HERMES_ACCESS_HERMES_BIN+B}${HERMES_ACCESS_CONFIG_EXAMPLE+E}"
  for a in "$@"; do printf '|%s' "$a"; done
  printf '\n'; } >> "$d/calls" || exit 97
key=""; code=0
read -r key < "$d/fail-key" || key=""
read -r code < "$d/exit-code" || code=97
if [ -n "$key" ] && [ "${3-}" = "$key" ]; then exit "$code"; fi
exit 0
STAND_IN
  }
  # run NAME HOME URL IMAGE [HERMES [EXAMPLE]]: one run of the access-setup
  # script; "-" leaves that variable unset, and HERMES and EXAMPLE, when not
  # given, are the two files of CTX/stand-in. python3 -I -c is the init
  # container's command.
  run() {
    local rc=0 bin="${5:-$ctx/stand-in/hermes}" example="${6:-$ctx/stand-in/cli-config.yaml.example}"
    ( [ "$2" = - ] || export HERMES_HOME="$2"
      [ "$3" = - ] || export HERMES_ACCESS_PUBLIC_URL="$3"
      [ "$4" = - ] || export HERMES_ACCESS_IMAGE="$4"
      [ "$bin" = - ] || export HERMES_ACCESS_HERMES_BIN="$bin"
      [ "$example" = - ] || export HERMES_ACCESS_CONFIG_EXAMPLE="$example"
      exec python3 -I -c "$script" ) >"$ctx/$1.out" 2>&1 </dev/null || rc=$?
    printf '%s\n' "$rc" > "$ctx/$1.rc"
  }
  # secrets_run NAME TOKEN_DIR COOKIE_DIR: one run of the access-secrets
  # script, the same way; "-" leaves that variable unset. The two directories
  # are all it is given, as in the pod.
  secrets_run() {
    local rc=0
    ( [ "$2" = - ] || export HERMES_ACCESS_TOKEN_DIR="$2"
      [ "$3" = - ] || export HERMES_ACCESS_COOKIE_DIR="$3"
      exec python3 -I -c "$secrets_script" ) >"$ctx/$1.out" 2>&1 </dev/null || rc=$?
    printf '%s\n' "$rc" > "$ctx/$1.rc"
  }

  { stand_in stand-in && stand_in stand-in-a; } 2>"$ctx/prep.err" \
    || fail "could not write the stand-ins for hermes and the example file under ${ctx}: $(why)"
  [ ! -e "$ctx/absent" ] || fail "${ctx}/absent exists, and run-c and run-d need a path that does not"
  { home home-a && workload_context_tree "$ctx/home-a" > "$ctx/home-a.before"; } 2>"$ctx/prep.err" \
    || fail "could not prepare home-a under ${ctx}: $(why)"
  run run-a "$ctx/home-a" "$url" "$image" "$ctx/stand-in-a/hermes" "$ctx/stand-in-a/cli-config.yaml.example"
  run run-b "$ctx/home-a" "$url" "$image" "$ctx/stand-in-a/hermes" "$ctx/stand-in-a/cli-config.yaml.example"

  mkdir "$ctx/home-d" 2>"$ctx/prep.err" || fail "could not prepare the directory of run-d under ${ctx}: $(why)"
  run run-d "$ctx/home-d" "$url" "$image" "$ctx/stand-in/hermes" "$ctx/absent/cli-config.yaml.example"

  # The runs that start a program under CTX, or try to: not as root (see the
  # comment above). The copies and listings between them are not allowed to
  # end the runs: a run that left nothing to copy is a FAIL of its own check.
  # -p: the copies keep the modes the script gave its files, which the checks
  # read off them.
  if [ "$(id -u 2>/dev/null)" = 0 ]; then
    : > "$ctx/root-host" || fail "could not write under ${ctx}"
  else
    { home home-c && stand_in stand-in-i && mkdir "$ctx/home-i" \
      && stand_in stand-in-l webapp.host 7 && home home-l; } 2>"$ctx/prep.err" \
      || fail "could not prepare the directories and stand-ins of run-c, run-i to run-l and run-q under ${ctx}: $(why)"
    run run-c "$ctx/home-c" "$other" "$image" "$ctx/absent/hermes"
    run run-i "$ctx/home-i" "$url" "$image" "$ctx/stand-in-i/hermes" "$ctx/stand-in-i/cli-config.yaml.example"
    { cp -Rp "$ctx/home-i" "$ctx/home-i.after-i"
      cp -p "$ctx/stand-in-i/calls" "$ctx/stand-in-i/calls.after-i"; workload_context_tree "$ctx/home-i" > "$ctx/home-i.tree-i"; } 2>/dev/null || true
    run run-j "$ctx/home-i" "$url" "$image" "$ctx/stand-in-i/hermes" "$ctx/stand-in-i/cli-config.yaml.example"
    { cp -p "$ctx/stand-in-i/calls" "$ctx/stand-in-i/calls.after-j"; workload_context_tree "$ctx/home-i" > "$ctx/home-i.tree-j"; } 2>/dev/null || true
    run run-k "$ctx/home-i" "$other" "$image" "$ctx/stand-in-i/hermes" "$ctx/stand-in-i/cli-config.yaml.example"
    { cp -p "$ctx/home-i/.access-config" "$ctx/home-i.marker-k"; cp -p "$ctx/stand-in-i/calls" "$ctx/stand-in-i/calls.after-k"; } 2>/dev/null || true
    run run-q "$ctx/home-i" "$other" "$other_image" "$ctx/stand-in-i/hermes" "$ctx/stand-in-i/cli-config.yaml.example"
    run run-l "$ctx/home-l" "$other" "$image" "$ctx/stand-in-l/hermes" "$ctx/stand-in-l/cli-config.yaml.example"
  fi

  { home home-e && workload_context_tree "$ctx/home-e" > "$ctx/home-e.before" \
    && mkdir "$ctx/home-g" "$ctx/outside-g" \
    && printf '%s\n' "outside-g target" > "$ctx/outside-g/target" && ln -s "$ctx/outside-g/target" "$ctx/home-g/config.yaml" \
    && printf 'settings-sha256: %s\n' "$digest" > "$ctx/home-g/.access-config" \
    && workload_context_tree "$ctx/outside-g" > "$ctx/outside-g.before" && workload_context_tree "$ctx/home-g" > "$ctx/home-g.before" \
    && mkdir "$ctx/home-h"; } 2>"$ctx/prep.err" \
    || fail "could not prepare the directories of run-e, run-g and run-h under ${ctx}: $(why)"
  run run-e "$ctx/home-e" "http://${url#https://}" "$image"
  run run-f - "$url" "$image"
  run run-g "$ctx/home-g" "$url" "$image"
  run run-h "$ctx/home-h" "$url" -

  # The four refusals of the two paths of the image, each on an empty volume:
  # a script that went on would copy the example into it.
  mkdir "$ctx"/home-{m,n,o,p} 2>"$ctx/prep.err" \
    || fail "could not prepare the directories of run-m to run-p under ${ctx}: $(why)"
  run run-m "$ctx/home-m" "$url" "$image" - -
  run run-n "$ctx/home-n" "$url" "$image" "$ctx/stand-in/hermes" -
  run run-o "$ctx/home-o" "$url" "$image" stand-in/hermes stand-in/cli-config.yaml.example
  run run-p "$ctx/home-p" "$url" "$image" "$ctx/stand-in/hermes" stand-in/cli-config.yaml.example

  # The four runs of the access-secrets script. The copies after sec-a keep
  # the modes the script gave its files (-p), since sec-b writes the same two
  # directories again.
  mkdir "$ctx/token-a" "$ctx/cookie-a" "$ctx/cookie-c" "$ctx/token-d" 2>"$ctx/prep.err" \
    || fail "could not prepare the directories of sec-a to sec-d under ${ctx}: $(why)"
  [ ! -e "$ctx/cookie-d" ] || fail "${ctx}/cookie-d exists, and sec-d needs a path that does not"
  secrets_run sec-a "$ctx/token-a" "$ctx/cookie-a"
  { cp -Rp "$ctx/token-a" "$ctx/token-a.after-a" && cp -Rp "$ctx/cookie-a" "$ctx/cookie-a.after-a"; } 2>"$ctx/prep.err" \
    || fail "could not copy token-a and cookie-a after sec-a: $(why)"
  secrets_run sec-b "$ctx/token-a" "$ctx/cookie-a"
  secrets_run sec-c - "$ctx/cookie-c"
  secrets_run sec-d "$ctx/token-d" "$ctx/cookie-d"

  # The generated values, for the check that no run printed one. A file that
  # is missing or empty leaves a "<no value" line: it matches no output, so
  # the outputs can still be shown after a FAIL, and
  # workload_access_setup_no_value fails on it instead of passing on nothing.
  set -- "$ctx/token-a.after-a/session-token" "$ctx/cookie-a.after-a/cookie-secret" "$ctx/token-a/session-token" "$ctx/cookie-a/cookie-secret"
  for f in "$@"; do
    if [ -s "$f" ] && cat "$f" 2>/dev/null; then printf '\n'; else printf '<no value: no run left a readable %s>\n' "${f#"$ctx"/}"; fi
  done > "$ctx/value.patterns"
  exit 0
)

# workload_access_setup_exit CTX RUN STATUS LAST: RUN ended with exit status
# STATUS and the last line it printed is "access-setup: LAST".
workload_access_setup_exit() {
  [ "$(cat "$1/$2.rc" 2>/dev/null)" = "$3" ] && [ "$(tail -n 1 "$1/$2.out" 2>/dev/null)" = "access-setup: $4" ]
}

# workload_access_setup_failed CTX RUN REASON: RUN ended with exit status 1
# and its last line is the script's one line for a failure, "access-setup:
# failed: REASON".
workload_access_setup_failed() { workload_access_setup_exit "$1" "$2" 1 "failed: $3"; }

# workload_access_secrets_said CTX RUN STATUS LINE: a run of the
# access-secrets script ended with exit status STATUS and printed exactly one
# line, "access-secrets: LINE", and nothing else.
workload_access_secrets_said() {
  [ "$(cat "$1/$2.rc" 2>/dev/null)" = "$3" ] && [ -f "$1/$2.out" ] && [ "$(cat "$1/$2.out")" = "access-secrets: $4" ]
}

# workload_access_secrets TOKEN_DIR COOKIE_DIR: the three files one run of
# the access-secrets script leaves. session-token and bearer in TOKEN_DIR and cookie-secret in
# COOKIE_DIR, each a regular file of mode 444, and nothing else in either
# directory (so no temporary name); the token is 64 characters of the URL-safe
# base64 alphabet and nothing more (64 bytes, so no line break), bearer is
# "Bearer " and that very token (71 bytes), and the cookie secret is exactly
# 32 such characters, the length the proxy takes. The values are read into
# shell variables and compared with builtins: never printed, never an
# argument of a process.
workload_access_secrets() {
  local t="$1/session-token" b="$1/bearer" c="$2/cookie-secret" f tv bv cv
  for f in "$t" "$b" "$c"; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %a "$f")" = 444 ] || return 1
  done
  [ "$(wc -c < "$t")" -eq 64 ] && [ "$(wc -c < "$b")" -eq 71 ] && [ "$(wc -c < "$c")" -eq 32 ] || return 1
  tv="$(<"$t")" && bv="$(<"$b")" && cv="$(<"$c")" || return 1
  [[ "$tv" =~ ^[A-Za-z0-9_-]{64}$ ]] && [[ "$cv" =~ ^[A-Za-z0-9_-]{32}$ ]] && [ "$bv" = "Bearer ${tv}" ] || return 1
  [ "$(find "$1" -mindepth 1 | wc -l)" -eq 2 ] && [ "$(find "$2" -mindepth 1 | wc -l)" -eq 1 ]
}

# workload_access_setup_skipped CTX RUN: RUN ended with exit status 0 and the
# script took the marker for its own: its last line is the one that it skips
# hermes config set, no line says that it sets anything, and none speaks of a
# secret (the script writes none any more). Not compared whole: as root the
# script first prints that it gave the volume's top directory away.
workload_access_setup_skipped() {
  workload_access_setup_exit "$1" "$2" 0 "the Webapp settings are recorded as set; hermes config set is skipped" || return 1
  ! grep -qF -e "access-setup: setting " -e "session token" -e "cookie secret" "$1/$2.out"
}

# run-a: that, on a volume whose marker the harness wrote.
workload_access_setup_first() { workload_access_setup_skipped "$1" run-a; }

# sec-a: exit 0 and the one line of the secrets; the three files are as
# workload_access_secrets says, read from the copies made right after the run.
workload_access_secrets_first() {
  workload_access_secrets_said "$1" sec-a 0 "${WORKLOAD_ACCESS_SECRETS_DONE}" || return 1
  workload_access_secrets "$1/token-a.after-a" "$1/cookie-a.after-a"
}

# sec-b: the same again on the same two directories: exit 0 and the one line,
# the three files as before in shape, and every one of them with another
# content than sec-a left.
workload_access_secrets_again() {
  workload_access_secrets_said "$1" sec-b 0 "${WORKLOAD_ACCESS_SECRETS_DONE}" || return 1
  workload_access_secrets "$1/token-a" "$1/cookie-a" || return 1
  workload_access_secrets_differ "$1/token-a" "$1/cookie-a" "$1/token-a.after-a" "$1/cookie-a.after-a"
}

# sec-c: a directory variable that is not set: exit 1 with the script's one
# line for a failure, and the cookie directory, which was named, got no file.
workload_access_secrets_unnamed() {
  workload_access_secrets_said "$1" sec-c 1 "failed: HERMES_ACCESS_TOKEN_DIR or HERMES_ACCESS_COOKIE_DIR is missing or empty" || return 1
  workload_context_untouched "$1/cookie-c"
}

# sec-d: the cookie directory is missing: exit 1 with that reason, and the
# token directory, which is there, got no file either (both directories are
# looked at before the first write).
workload_access_secrets_nodir() {
  workload_access_secrets_said "$1" sec-d 1 "failed: a directory for the secrets is missing" || return 1
  workload_context_untouched "$1/token-d" && [ ! -e "$1/cookie-d" ]
}

# workload_access_scripts_apart CTX: the two extracted scripts keep to their
# halves. The import lines of access-secrets.py are exactly os, secrets and
# sys, so it has no module to start a program or open a socket with; and
# access-setup.py, the one that runs Hermes's command, does not import
# secrets and names neither variable of the two directories nor a path under
# /var/lib/access, where the pod mounts them.
workload_access_scripts_apart() {
  local got
  got="$(grep -E '^[[:space:]]*(import|from)[[:space:]]' "$1/access-secrets.py" | LC_ALL=C sort | tr '\n' ' ')" || return 1
  [ "$got" = "import os import secrets import sys " ] || return 1
  [ -s "$1/access-setup.py" ] || return 1
  ! grep -qE '^[[:space:]]*(import|from)[[:space:]]+secrets|HERMES_ACCESS_TOKEN_DIR|HERMES_ACCESS_COOKIE_DIR|/var/lib/access' "$1/access-setup.py"
}

# workload_access_secrets_differ TOKEN_DIR COOKIE_DIR TOKEN_DIR2 COOKIE_DIR2:
# each of the three files of one run has another content than the same file
# of the other run (cmp answers 1, "they differ"; a 2, a file it could not
# read, is false). cmp reads the files itself: no value is an argument.
workload_access_secrets_differ() {
  local rc pair
  for pair in "$1/session-token|$3/session-token" "$1/bearer|$3/bearer" "$2/cookie-secret|$4/cookie-secret"; do
    rc=0
    cmp -s "${pair%%|*}" "${pair#*|}" || rc=$?
    [ "$rc" = 1 ] || return 1
  done
}

# workload_access_setup_printed CTX RUN LINE...: RUN printed exactly the
# LINEs, each after "access-setup: ", in this order, and nothing else (the
# stand-in for hermes prints nothing), so a line too many, such as a setting
# set twice, is a mismatch.
workload_access_setup_printed() {
  local f="$1/$2.out" want="" l
  shift 2
  for l in "$@"; do want="${want}access-setup: ${l}"$'\n'; done
  [ -f "$f" ] && [ "$(cat "$f")" = "${want%$'\n'}" ]
}

# workload_access_setup_calls FILE HOME SETTING...: FILE, the record a
# stand-in for hermes keeps, holds exactly one line per SETTING ("<key>
# <value>"), in order, and nothing else: each call had the four arguments
# config set <key> <value>, HERMES_HOME and HOME were HOME, and none of the
# script's own HERMES_ACCESS_* variables was passed on (the empty field).
workload_access_setup_calls() {
  local f="$1" home="$2" want="" s
  shift 2
  for s in "$@"; do want="${want}4|${home}|${home}||config|set|${s%% *}|${s#* }"$'\n'; done
  [ -f "$f" ] && [ -n "$want" ] && [ "$(cat "$f")" = "${want%$'\n'}" ]
}

# workload_access_setup_marker FILE IMAGE URL: the marker FILE (a volume's
# .access-config, or a copy of one) is a regular file of mode 644 whose whole
# content is the line "settings-sha256: " and the digest for the agent's image
# IMAGE and the three settings wanted for URL, computed here.
workload_access_setup_marker() {
  local f="$1" want
  [ -f "$f" ] && [ ! -L "$f" ] && [ "$(stat -c %a "$f")" = 644 ] || return 1
  want="$(workload_access_settings_digest "$2" "$3")" || return 1
  [ "$(wc -l < "$f")" -eq 1 ] && [ "$(cat "$f")" = "settings-sha256: ${want}" ]
}

# run-b: the same again on the same volume: exit 0 and the marker taken for
# set once more; the data volume, config.yaml and the marker included, is what
# it was before run-a; and the stand-in for hermes that both runs named was
# never started (it has no record of a call).
workload_access_setup_again() {
  workload_access_setup_skipped "$1" run-b || return 1
  [ -x "$1/stand-in-a/hermes" ] && [ ! -e "$1/stand-in-a/calls" ] || return 1
  workload_context_tree_same "$1" home-a
}

# run-c: the marker records other settings, so the script removes it and
# starts the first hermes config set, and the path it was given for hermes
# names nothing: exit 1 with the script's one line for a failure, after the
# line that it sets webapp.enabled; the marker is gone (a set-up that stopped
# midway must not be recorded as done) and config.yaml is still there.
workload_access_setup_unset() {
  workload_access_setup_failed "$1" run-c "setting webapp.enabled could not be started: FileNotFoundError" || return 1
  workload_access_setup_printed "$1" run-c "setting webapp.enabled (each call can take a minute or more)" \
    "failed: setting webapp.enabled could not be started: FileNotFoundError" || return 1
  [ -f "$1/home-c/config.yaml" ] && [ ! -e "$1/home-c/.access-config" ] && [ ! -L "$1/home-c/.access-config" ]
}

# run-d: an empty volume and no example file at the path the script was given:
# exit 1 with that reason (the script names the path, which is the harness's
# own) and nothing written on the volume.
workload_access_setup_unseeded() {
  workload_access_setup_failed "$1" run-d "the image has no readable $1/absent/cli-config.yaml.example" || return 1
  [ ! -e "$1/absent" ] || return 1
  workload_context_untouched "$1/home-d"
}

# The five runs with a stand-in for hermes that is started. URL and IMAGE are
# the fixture's public address and agent image, the other two
# WORKLOAD_ACCESS_OTHER_URL and WORKLOAD_ACCESS_OTHER_IMAGE.

# run-i CTX URL IMAGE: a first boot on an empty volume. Exit 0 and exactly the
# five lines of a full set-up, none of them about a secret; config.yaml is the
# example, byte for byte, a regular file of mode 644; hermes was called three
# times, config set webapp.enabled true, webapp.host 127.0.0.1 and
# webapp.public_url URL, in that order and each once, with HERMES_HOME and
# HOME the volume; the marker records the digest for IMAGE and those three;
# and nothing else is on the volume (two entries, so no temporary name). Read
# from the copies made right after the run.
workload_access_setup_seeded() {
  local h="$1/home-i.after-i"
  workload_access_setup_exit "$1" run-i 0 "the Webapp settings are set and recorded" || return 1
  workload_access_setup_printed "$1" run-i "config.yaml was missing; copied from the image's example" \
    "setting webapp.enabled (each call can take a minute or more)" "setting webapp.host (each call can take a minute or more)" \
    "setting webapp.public_url (each call can take a minute or more)" "the Webapp settings are set and recorded" || return 1
  [ -f "$h/config.yaml" ] && [ ! -L "$h/config.yaml" ] && [ "$(stat -c %a "$h/config.yaml")" = 644 ] || return 1
  cmp -s "$h/config.yaml" "$1/stand-in-i/cli-config.yaml.example" || return 1
  workload_access_setup_calls "$1/stand-in-i/calls.after-i" "$1/home-i" "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url $2" || return 1
  workload_access_setup_marker "$h/.access-config" "$3" "$2" || return 1
  [ "$(find "$h" -mindepth 1 | wc -l)" -eq 2 ]
}

# run-j CTX URL: the second run on that volume. Exit 0 and exactly one line:
# the settings are recorded as set (by the marker the script wrote itself in
# run-i); the stand-in was not called (its record is the three calls of
# run-i, unchanged); and the volume is entry for entry and hash for hash what
# run-i left.
workload_access_setup_recorded() {
  workload_access_setup_skipped "$1" run-j || return 1
  workload_access_setup_printed "$1" run-j "the Webapp settings are recorded as set; hermes config set is skipped" || return 1
  workload_access_setup_calls "$1/stand-in-i/calls.after-j" "$1/home-i" "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url $2" || return 1
  [ -s "$1/home-i.tree-i" ] && [ -s "$1/home-i.tree-j" ] && cmp -s "$1/home-i.tree-i" "$1/home-i.tree-j"
}

# workload_access_setup_reset CTX RUN: RUN ended with exit status 0 and
# printed exactly the four lines of a set-up without the copy (config.yaml is
# there): the three settings, then that they are set and recorded.
workload_access_setup_reset() {
  workload_access_setup_exit "$1" "$2" 0 "the Webapp settings are set and recorded" || return 1
  workload_access_setup_printed "$1" "$2" \
    "setting webapp.enabled (each call can take a minute or more)" "setting webapp.host (each call can take a minute or more)" \
    "setting webapp.public_url (each call can take a minute or more)" "the Webapp settings are set and recorded"
}

# run-k CTX URL IMAGE: the public address changed. The four lines of
# workload_access_setup_reset; hermes was called three more times, the third
# with the other address (the record right after the run is the three calls
# of run-i and these three); and the marker, as copied right after the run,
# records the digest for IMAGE and the other address, so it is another one
# than run-i left.
workload_access_setup_readdressed() {
  local rc=0
  workload_access_setup_reset "$1" run-k || return 1
  workload_access_setup_calls "$1/stand-in-i/calls.after-k" "$1/home-i" "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url $2" \
    "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url ${WORKLOAD_ACCESS_OTHER_URL}" || return 1
  workload_access_setup_marker "$1/home-i.marker-k" "$3" "${WORKLOAD_ACCESS_OTHER_URL}" || return 1
  cmp -s "$1/home-i.marker-k" "$1/home-i.after-i/.access-config" || rc=$?
  [ "$rc" = 1 ]
}

# run-q CTX URL: the image changed and nothing else (the address is still the
# other one). The four lines again; hermes was called three more times with
# the same three values as in run-k (the record is now nine calls); the
# marker records the digest for the other image and the other address, so it
# is another one than run-k left; config.yaml is still the example (the
# stand-in edits nothing) and the volume holds nothing else.
workload_access_setup_reimaged() {
  local rc=0
  workload_access_setup_reset "$1" run-q || return 1
  workload_access_setup_calls "$1/stand-in-i/calls" "$1/home-i" "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url $2" \
    "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url ${WORKLOAD_ACCESS_OTHER_URL}" \
    "webapp.enabled true" "webapp.host 127.0.0.1" "webapp.public_url ${WORKLOAD_ACCESS_OTHER_URL}" || return 1
  workload_access_setup_marker "$1/home-i/.access-config" "${WORKLOAD_ACCESS_OTHER_IMAGE}" "${WORKLOAD_ACCESS_OTHER_URL}" || return 1
  cmp -s "$1/home-i/.access-config" "$1/home-i.marker-k" || rc=$?
  [ "$rc" = 1 ] || return 1
  cmp -s "$1/home-i/config.yaml" "$1/stand-in-i/cli-config.yaml.example" && [ "$(find "$1/home-i" -mindepth 1 | wc -l)" -eq 2 ]
}

# run-l: a hermes that fails. The volume has a marker for the fixture's
# address and the run asks for the other one; the stand-in exits 7 on
# webapp.host. Exit 1 and exactly three lines, the last the script's one line
# for a failure with the exit code; hermes was called twice and not a third
# time; the marker is gone and none is written (the next start sets
# everything again), and config.yaml is kept. In the pod that exit keeps
# access-secrets from running, which no host run can show.
workload_access_setup_failing() {
  workload_access_setup_failed "$1" run-l "setting webapp.host failed with exit code 7" || return 1
  workload_access_setup_printed "$1" run-l "setting webapp.enabled (each call can take a minute or more)" \
    "setting webapp.host (each call can take a minute or more)" "failed: setting webapp.host failed with exit code 7" || return 1
  workload_access_setup_calls "$1/stand-in-l/calls" "$1/home-l" "webapp.enabled true" "webapp.host 127.0.0.1" || return 1
  [ -f "$1/home-l/config.yaml" ] && [ ! -e "$1/home-l/.access-config" ] && [ ! -L "$1/home-l/.access-config" ] || return 1
  [ "$(find "$1/home-l" -mindepth 1 | wc -l)" -eq 1 ]
}

# workload_access_setup_pathless CTX LETTER REASON: run-<LETTER>, a refusal
# that comes before the script looks at the volume (h, the image not given,
# and m to p, the four of the two paths of the image): exit 1, the one line
# "access-setup: failed: REASON" and no other, and nothing written: the empty
# volume is still empty (no config.yaml copied).
workload_access_setup_pathless() {
  workload_access_setup_failed "$1" "run-$2" "$3" || return 1
  workload_access_setup_printed "$1" "run-$2" "failed: $3" || return 1
  workload_context_untouched "$1/home-$2"
}

# run-e: an http:// address is refused before anything is touched: exit 1,
# that one line alone, the volume unchanged.
workload_access_setup_http() {
  workload_access_setup_failed "$1" run-e "HERMES_ACCESS_PUBLIC_URL is not https:// and a DNS name" || return 1
  workload_access_setup_printed "$1" run-e "failed: HERMES_ACCESS_PUBLIC_URL is not https:// and a DNS name" || return 1
  workload_context_tree_same "$1" home-e
}

# run-f: HERMES_HOME is not set: exit 1 and that one line alone (the message
# names the one variable; the two directories of the secrets are not this
# script's any more).
workload_access_setup_unnamed() {
  workload_access_setup_failed "$1" run-f "HERMES_HOME is missing or empty" || return 1
  workload_access_setup_printed "$1" run-f "failed: HERMES_HOME is missing or empty"
}

# run-g: config.yaml is a symbolic link to a file outside the volume: refused,
# the link still a link, the volume and the outside directory unchanged.
workload_access_setup_link() {
  workload_access_setup_failed "$1" run-g "config.yaml is a symbolic link" || return 1
  [ -L "$1/home-g/config.yaml" ] && workload_context_tree_same "$1" home-g && workload_context_tree_same "$1" outside-g
}

# workload_access_setup_valueless CTX RUN: RUN printed something and none of
# the generated values is in it (CTX/value.patterns, grep's pattern file and
# never an argument, must hold its four lines and no empty one, which would
# match everything; grep must answer 1, "read it all, no match", not 2).
workload_access_setup_valueless() {
  local rc=0 n=4
  [ "$(wc -l < "$1/value.patterns" 2>/dev/null)" = "$n" ] && [ -s "$1/$2.out" ] || return 1
  grep -qx '' "$1/value.patterns" 2>/dev/null || rc=$?
  [ "$rc" = 1 ] || return 1
  rc=0
  grep -qF -f "$1/value.patterns" "$1/$2.out" 2>/dev/null || rc=$?
  [ "$rc" = 1 ]
}

# workload_access_setup_no_value CTX: that of every run that was made, of
# either script (as root, not run-c, run-i to run-l and run-q), and every line
# of the pattern file is a value a run generated: none is the "<no value" line
# a missing file leaves, so the check never passes on fewer values than it
# names.
workload_access_setup_no_value() {
  local r rc=0
  grep -q '^<no value' "$1/value.patterns" 2>/dev/null || rc=$?
  [ "$rc" = 1 ] || return 1
  for r in run-a run-b run-c run-d run-e run-f run-g run-h run-i run-j run-k run-l run-m run-n run-o run-p run-q sec-a sec-b sec-c sec-d; do
    [ -e "$1/$r.rc" ] || { [ -e "$1/root-host" ] && case "$r" in run-c|run-i|run-j|run-k|run-l|run-q) continue ;; esac; return 1; }
    workload_access_setup_valueless "$1" "$r" || return 1
  done
}

# workload_access_setup_show CTX RUN [CALLS]: after a FAIL, what RUN (of
# either script) did, on stderr in one line: its exit status and what the
# script printed, and, with CALLS (a file under CTX), what the stand-in for
# hermes recorded up to then (argument counts, the volume's path and the
# arguments of hermes config set: no generated value is within reach of the
# script that calls hermes, and none is passed to it).
# The output is withheld if it holds a generated value (it never should: that
# is a check of its own), if it is empty or if there is nothing to compare it
# with.
workload_access_setup_show() {
  local out calls=""
  if workload_access_setup_valueless "$1" "$2"; then
    out="$(tr '\n' ';' < "$1/$2.out" 2>/dev/null | cut -c1-700)" || out=""
  else
    out="<withheld, or empty>"
  fi
  if [ -n "${3:-}" ]; then
    calls="$({ tr '\n' ';' < "$1/$3" | cut -c1-900; } 2>/dev/null || true)"
    calls="; the stand-in for hermes recorded: ${calls:-<no call>}"
  fi
  printf '%s: exit status %s; the script printed: %s%s\n' "$2" "$(cat "$1/$2.rc" 2>/dev/null || true)" "${out:-<nothing>}" "$calls" >&2
}

# workload_access_probe (caller's locals: k, fx, ns, xrd, xrk, obj, image,
# xr_h, ns_h, cols_ok, xr_a, ns_a, xr_am, ns_am, xr_ac, ns_ac): the hermes
# preset with spec.access, the OpenID Connect sign-in proxy in the agent's pod
# (section 3a2 of workload_probe). This comment is the one list of what it
# asserts in this file; the fixtures README describes the lines one by one.
# Six parts.
#
# The CRD and admission. First the applied CRD, not the XRD, must be the one
# this tree's XRD renders (workload_access_crd_current: an XRD stays
# Established over a CRD the API server refused, and the plane then keeps the
# old one silently); then it must carry the block with its required fields
# and schema defaults, and none for port or proxyImage, which the Composition
# fills in. Twenty-six lines of server-side dry runs, each an admitted fixture
# with one thing changed. Seventeen must answer with the message of a CEL
# rule: the block with another preset; a port other than 9120; the host of
# spec.hermes.host; scopes without openid; six public paths (/ and /hooks/,
# which end with /; /api and /api/health; /x/../y and /x//y) and one under
# /oauth2/; an oidc with neither requiredClaims nor allowAnyAccount, one with
# an empty requiredClaims, and one with both; a refreshInterval of 0s, one of
# 12h beside the default maxLifetime, and one equal to maxLifetime. Eight are
# schema refusals that must name their field: an http:// issuer, a client id
# with a space, two required claims, a claim value with a quote and one with
# a dollar sign, a public path without its leading /, a duration that is
# none, and three durations the stricter pattern refuses (30m1h, 1m1m, 5d, in
# one line). One line is admitted: the duration 1h30m.
#
# Rendering, on the plane itself as for probe-hermes. workload-hermes-access.yaml
# must compose seven Objects; the two new ones, accessconfig and
# accessingress, the ConfigMap and the Ingress they apply, the proxy's
# configuration field by field (parsed, not grepped), the checksum on the pod
# template, the two init containers access-setup and access-secrets with
# their environments, security contexts, resources and mounts (the first
# mounts the data volume alone, the second the two secret volumes alone),
# what the hermes container gains and what it does not (no port 9120, no
# cookie secret), the proxy container with its arguments in order (the three
# public paths as their regexes), its security context, probes, resources and
# mounts, the pod's volumes, the Service's second port, status.access.url
# with status.objects 7, the AccessConfigured condition, the ACCESS column of
# `kubectl get -o wide`, and every Object Synced. No Pod runs on the plane, so
# none of this shows the proxy, a sign-in or an init container running.
#
# The defaults: workload-hermes-access-min.yaml (host, issuer, clientId and
# allowAnyAccount: true) is applied before the lines on the full fixture,
# because the proxy's pinned image is read off its Deployment: the
# Composition's default, a tag other than latest, which the CRD must not
# repeat. Its spec must get the schema's defaults and no port or proxyImage;
# it must render scope openid, no claim (neither groupsClaim nor
# allowedGroups), the two default durations and no --skip-auth-route; an
# update that adds a tlsSecretName and a contextBundle must put the
# secretName on the Ingress and render the init containers context-bundle,
# access-setup and access-secrets, in that order.
#
# The claim name: a Workload whose required claim has a dot in its name is
# admitted (a map's keys are not checked at admission) and must be
# Synced=False with the template's message.
#
# Unset and removed: probe-hermes, which never had the block, has none of it;
# probe-access with the block taken out loses the two Objects, the proxy and
# the two init containers, the volumes, the annotation and the Service port,
# and reports AccessConfigured=False (NotRequested) with no URL.
#
# The scripts: command[3] of access-setup and of access-secrets, as the API
# server stored them (workload_init_script), run with the host's python3 by
# workload_access_setup_runs, which lists the twenty-one runs and the
# stand-ins they name: access-setup reads the paths of the image's hermes
# program and of its example of config.yaml from HERMES_ACCESS_HERMES_BIN and
# HERMES_ACCESS_CONFIG_EXAMPLE, so a small program that records its calls and
# a small file take their place. Shown, of access-setup: a marker taken for
# set; a first boot on an empty volume (config.yaml copied from the example,
# the three hermes config set calls once and in order, the marker written,
# its digest covering the agent's image), a second run that calls nothing, a
# changed address and then a changed image that each call all three again and
# change the marker, and a failing hermes (exit 1, no marker); a set-up that
# cannot start hermes or read the example; eight refusals (an http://
# address, HERMES_HOME or HERMES_ACCESS_IMAGE not set, a linked config.yaml,
# and the four of the two paths, unset or relative). Of access-secrets: the
# three files of the two secrets (their relation, sizes and modes), new
# values at a second run, and its two refusals. And of both: that the scripts
# keep to their halves (the imports of access-secrets; no secret directory in
# access-setup) and that no output holds a generated value. As root the six
# runs that start a program under the scratch directory are one SKIP line
# (the script would start it as uid 10000, which cannot reach it). Without
# python3 on the host the whole part is one SKIP line.
#
# A failed setup step ends this probe only (workload_probe goes on and deletes
# the three XRs either way).
workload_access_probe() {
  local wl="$fx/workload-hermes-access.yaml" wlm="$fx/workload-hermes-access-min.yaml"
  local a_host am_host a_url am_url ac_image="" a_cm="${xr_a}-access-proxy" am_cm="${xr_am}-access-proxy"
  local issuer=https://issuer.example.com bundle_url=https://bundle.probe.invalid/api/deploy/hermes-context-bundle
  # The three public paths of the fixture as the regexes the Composition must
  # make of them: each one exact path, anchored at both ends, its dots escaped.
  local r1='^/healthz$' r2='^/hooks/ping$' r3='^/v1\.0/ping$'
  local cfg_head="0.0.0.0:4180|app|/|http://127.0.0.1:9120|Authorization|/var/lib/access/token/bearer|oidc|oidc"
  local cfg_tail='sub|sub|true|["aud"]'
  local tmp want msg ctx="" what removed_ok=0 a_ok=0 am_ok=0 pin_ok=0

  # The two hosts, read here so each is written in its fixture alone.
  a_host="$(sed -n 's/^    host: //p' "$wl" 2>/dev/null)" || a_host=""
  am_host="$(sed -n 's/^    host: //p' "$wlm" 2>/dev/null)" || am_host=""
  case "$a_host" in *$'\n'*|*[!a-z0-9.-]*) a_host="" ;; esac
  case "$am_host" in *$'\n'*|*[!a-z0-9.-]*) am_host="" ;; esac
  if [ -z "$a_host" ] || [ -z "$am_host" ] || [ "$a_host" = "$am_host" ]; then
    printf 'FAIL  the sign-in proxy checks could not start: %s and %s do not each have exactly one "    host: <dns name>" line, or name the same host (their layout changed)\n' "${wl##*/}" "${wlm##*/}"; fails=$((fails+1))
    return 0
  fi
  a_url="https://${a_host}"; am_url="https://${am_host}"

  # The CRD, the applied one. Waited for, as the column list is: Established
  # can still be True from before an XRD change while the CRD has yet to be
  # rewritten. And it can stay True for good over a CRD the API server
  # refused: then the plane keeps the old CRD and says nothing, so the first
  # line asks the CRD itself for three things only this XRD's has, and a stale
  # one fails here, by name, and not in thirty lines further down.
  check "the applied CRD ${xrd} is the one this tree's XRD renders, not a stale one (an XRD stays Established when the API server refuses its CRD): spec.access.oidc.allowAnyAccount is there with type boolean, spec.access.session has two CEL rules and the items of spec.access.publicPaths have four" \
    wait_until 60 workload_access_crd_current "$xrd"
  [ "${_check_ok}" = 1 ] || printf 'the applied CRD reads: %s (wanted boolean, 2 and 4); if the XRD was changed, look for the refused CRD in the conditions and events of the XRD and in the Crossplane log\n' \
    "${_workload_access_seen:-<the CRD could not be read>}" >&2
  check "the applied Workload CRD carries spec.access (host and oidc required; oidc requires issuer and clientId; defaults scopes [\"openid\"] and session {refreshInterval 2m, maxLifetime 12h}, the same two on the fields) and status.access.url, and has no default for spec.access.port or spec.access.proxyImage (the Composition fills those in)" \
    wait_until 60 workload_access_crd_ready "$xrd"

  # Admission: the CEL rules, each asked for its own message. Made while no
  # probe-access exists, so each is a create, except the first, which is the
  # standing probe-manifests with the block appended (with allowAnyAccount, so
  # that the preset is the one thing wrong with it).
  workload_admission_case "Workload with preset manifests and spec.access is refused by the XRD's CEL rule (spec.access requires the hermes preset)" \
    'spec\.access requires the hermes preset' "$fx/workload-manifests.yaml" '^      allowAnyAccount: true$' \
    -e "\$s|\$|\\n  access:\\n    host: ${a_host}\\n    oidc:\\n      issuer: ${issuer}\\n      clientId: agent-1\\n      allowAnyAccount: true|"
  workload_admission_case "Workload with spec.access.port 8080 is refused by the XRD's CEL rule (with the hermes preset spec.access.port must be 9120, where the Hermes Webapp listens)" \
    'with the hermes preset spec\.access\.port must be 9120' "$wl" '^    port: 8080$' -e 's/^    host: .*$/&\n    port: 8080/'
  workload_admission_case "Workload with spec.hermes.host equal to spec.access.host (${a_host}) is refused by the XRD's CEL rule (spec.access.host must differ from spec.hermes.host: each host has its own Ingress)" \
    'spec\.access\.host must differ from spec\.hermes\.host' "$wl" "^    host: ${a_host//./\\.}\$" \
    -e "s/^      name: hermes-probe-env\$/&\\n    host: ${a_host}/"
  workload_admission_case "Workload with spec.access.oidc.scopes [offline_access] is refused by the XRD's CEL rule (spec.access.oidc.scopes must contain openid)" \
    'spec\.access\.oidc\.scopes must contain openid' "$wl" '^      scopes: \[offline_access\]$' -e 's/^      scopes: .*$/      scopes: [offline_access]/'
  # Public paths are exact paths. Two that end with / (the prefix form is
  # gone, and / alone would be the prefix of everything), two of the Webapp's
  # API, two whose plain form is another path, and one of the proxy's own.
  workload_admission_case "Workload with spec.access.publicPaths [\"/\"] is refused by the XRD's CEL rule (spec.access.publicPaths entries are exact paths and must not end with /: it would open every path without a sign-in)" \
    'spec\.access\.publicPaths entries are exact paths and must not end with /' "$wl" '^    publicPaths: \["/"\]$' -e 's|^    publicPaths: .*$|    publicPaths: ["/"]|'
  workload_admission_case "Workload with spec.access.publicPaths [/hooks/] is refused by the same rule (an entry that ends with / was a prefix; there is no prefix form any more)" \
    'spec\.access\.publicPaths entries are exact paths and must not end with /' "$wl" '^    publicPaths: \[/hooks/\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/hooks/]|'
  workload_admission_case "Workload with spec.access.publicPaths [/api] is refused by the XRD's CEL rule (spec.access.publicPaths must not contain /api or a path under /api/: a public path reaches the Webapp with the deployment's token)" \
    'spec\.access\.publicPaths must not contain /api or a path under /api/' "$wl" '^    publicPaths: \[/api\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/api]|'
  workload_admission_case "Workload with spec.access.publicPaths [/api/health] is refused by the same rule (a path under /api/)" \
    'spec\.access\.publicPaths must not contain /api or a path under /api/' "$wl" '^    publicPaths: \[/api/health\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/api/health]|'
  workload_admission_case "Workload with spec.access.publicPaths [/x/../y] is refused by the XRD's CEL rule (spec.access.publicPaths entries must not contain .. or //: its plain form is another path)" \
    'spec\.access\.publicPaths entries must not contain \.\. or //' "$wl" '^    publicPaths: \[/x/\.\./y\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/x/../y]|'
  workload_admission_case "Workload with spec.access.publicPaths [/x//y] is refused by the same rule (a doubled /)" \
    'spec\.access\.publicPaths entries must not contain \.\. or //' "$wl" '^    publicPaths: \[/x//y\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/x//y]|'
  workload_admission_case "Workload with spec.access.publicPaths [/oauth2/sign_in] is refused by the XRD's CEL rule (spec.access.publicPaths must not contain a path under /oauth2/, the proxy's own)" \
    'spec\.access\.publicPaths must not contain a path under /oauth2/' "$wl" '^    publicPaths: \[/oauth2/sign_in\]$' -e 's|^    publicPaths: .*$|    publicPaths: [/oauth2/sign_in]|'
  # Who is let in has to be said: one required claim, or allowAnyAccount: true,
  # never neither and never both. The line that is taken away is replaced by a
  # comment, so the derivation can be checked on the result.
  workload_admission_case "Workload whose spec.access.oidc has neither requiredClaims nor allowAnyAccount is refused by the XRD's CEL rule (spec.access.oidc requires requiredClaims, or allowAnyAccount: true: an agent is never open to every account of the issuer by omission)" \
    'spec\.access\.oidc requires requiredClaims, or allowAnyAccount: true' "$wl" '^      # requiredClaims removed$' \
    -e 's/^      requiredClaims:$/      # requiredClaims removed/' -e '/^        agent_owner: /d'
  workload_admission_case "Workload with an empty spec.access.oidc.requiredClaims ({}) and no allowAnyAccount is refused by the same rule (an empty map counts as unset)" \
    'spec\.access\.oidc requires requiredClaims, or allowAnyAccount: true' "$wl" '^      requiredClaims: \{\}$' \
    -e 's/^      requiredClaims:$/      requiredClaims: {}/' -e '/^        agent_owner: /d'
  workload_admission_case "Workload with both spec.access.oidc.requiredClaims and allowAnyAccount: true is refused by the XRD's CEL rule (they cannot be set together: one admits only accounts with the claim, the other every account)" \
    'spec\.access\.oidc\.requiredClaims and spec\.access\.oidc\.allowAnyAccount: true cannot be set together' "$wl" '^      allowAnyAccount: true$' \
    -e 's/^        agent_owner: .*$/&\n      allowAnyAccount: true/'
  # The two durations are compared at admission, after the defaults are in.
  workload_admission_case "Workload with spec.access.session.refreshInterval 0s is refused by the XRD's CEL rule (spec.access.session.refreshInterval must be longer than zero)" \
    'spec\.access\.session\.refreshInterval must be longer than zero' "$wl" '^      refreshInterval: 0s$' -e 's/^      refreshInterval: .*$/      refreshInterval: 0s/'
  workload_admission_case "Workload with spec.access.session.refreshInterval 12h and no maxLifetime (so the default, 12h) is refused by the XRD's CEL rule (spec.access.session.refreshInterval must be shorter than spec.access.session.maxLifetime; the rule sees the default)" \
    'spec\.access\.session\.refreshInterval must be shorter than spec\.access\.session\.maxLifetime' "$wl" '^      refreshInterval: 12h$' -e 's/^      refreshInterval: .*$/      refreshInterval: 12h/'
  workload_admission_case "Workload with spec.access.session.refreshInterval 1h and maxLifetime 1h is refused by the same rule (equal is not shorter)" \
    'spec\.access\.session\.refreshInterval must be shorter than spec\.access\.session\.maxLifetime' "$wl" '^      maxLifetime: 1h$' \
    -e 's/^      refreshInterval: .*$/      refreshInterval: 1h\n      maxLifetime: 1h/'
  # The schema: each refusal must name the field. The bad values are quoted
  # where YAML would otherwise read something else.
  workload_admission_case "Workload with spec.access.oidc.issuer http://issuer.example.com is refused by the schema (https:// only)" \
    'spec\.access\.oidc\.issuer' "$wl" '^      issuer: "http://issuer\.example\.com"$' -e 's|^      issuer: .*$|      issuer: "http://issuer.example.com"|'
  workload_admission_case "Workload with spec.access.oidc.clientId \"agent 1\" is refused by the schema (letters, digits and . _ - : only; no space)" \
    'spec\.access\.oidc\.clientId' "$wl" '^      clientId: "agent 1"$' -e 's/^      clientId: .*$/      clientId: "agent 1"/'
  workload_admission_case "Workload with two entries in spec.access.oidc.requiredClaims is refused by the schema (maxProperties 1: the proxy can require one claim)" \
    'spec\.access\.oidc\.requiredClaims' "$wl" '^        second_claim: soul-2$' -e 's/^        agent_owner: .*$/&\n        second_claim: soul-2/'
  workload_admission_case "Workload with a double quote in the value of its required claim is refused by the schema (no quotes, backslashes, commas, dollar signs or control characters)" \
    'spec\.access\.oidc\.requiredClaims' "$wl" "^        agent_owner: 'soul\"1'\$" -e "s/^        agent_owner: .*\$/        agent_owner: 'soul\"1'/"
  workload_admission_case "Workload with a dollar sign in the value of its required claim (soul\$1) is refused by the schema (the proxy may read \$ in its configuration file as a reference to its environment)" \
    'spec\.access\.oidc\.requiredClaims' "$wl" "^        agent_owner: 'soul[\$]1'\$" -e "s/^        agent_owner: .*\$/        agent_owner: 'soul\$1'/"
  workload_admission_case "Workload with spec.access.publicPaths [healthz] is refused by the schema (an entry starts with /)" \
    'spec\.access\.publicPaths' "$wl" '^    publicPaths: \[healthz\]$' -e 's|^    publicPaths: .*$|    publicPaths: [healthz]|'
  workload_admission_case "Workload with spec.access.session.refreshInterval \"1 minute\" is refused by the schema (a duration of hours, minutes and seconds such as 2m or 1h30m)" \
    'spec\.access\.session\.refreshInterval' "$wl" '^      refreshInterval: "1 minute"$' -e 's/^      refreshInterval: .*$/      refreshInterval: "1 minute"/'
  # The pattern takes each unit at most once and in the order h, m, s. Go's
  # duration syntax, which the CEL rules parse with, takes more than that
  # (30m1h, 1m1m), so the refusal must be the pattern's.
  check "Workload with spec.access.session.refreshInterval 30m1h, 1m1m or 5d is refused by the schema's pattern, each with 'refreshInterval in body should match' (hours, minutes and seconds, each at most once and in that order; no days)" \
    workload_access_durations 'spec\.access\.session\.refreshInterval in body should match' "$wl" 30m1h 1m1m 5d
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_access_seen:-no case was tried}" >&2
  check "Workload with spec.access.session.refreshInterval 1h30m is accepted (two units in order; shorter than the default maxLifetime)" \
    workload_access_durations accepted "$wl" 1h30m
  [ "${_check_ok}" = 1 ] || printf '%s\n' "${_workload_access_seen:-no case was tried}" >&2

  # Rendering, the full fixture.
  checked "workload XR ${xr_a} (preset hermes, spec.access: host ${a_host}, issuer ${issuer}, clientId agent-1, scopes openid and offline_access, required claim agent_owner=soul-1, refreshInterval 1m, three public paths, no tlsSecretName; no spec.hermes.host) applies" \
    "${k[@]}" apply -f "$wl" || return 0
  check "Workload ${xr_a} rendered Objects namespace, secret, pvc, accessconfig, deployment, service and accessingress (the five of the preset without a host, plus the two of spec.access)" \
    wait_until 120 workload_access_composed "$ns" "$xr_a" "accessconfig accessingress deployment namespace pvc secret service "
  # One cause, one FAIL: when the seven Objects are not there (a template that
  # does not render says why in the Workload's conditions, printed here), the
  # lines on what they carry, the scripts and the removal are not run (no SKIP
  # line, nothing counted); the minimal fixture, the claim name and the
  # Workload without the block are still tried.
  a_ok="${_check_ok}"
  [ "$a_ok" = 1 ] || printf 'Objects composed from Workload %s: %s; its conditions: %s\n' "$xr_a" "${_workload_access_seen:-<none>}" "$(workload_access_conditions "$ns" "$xr_a")" >&2

  # The minimal fixture, by the same rule. It is applied here, before the
  # lines on what the full fixture carries, because the proxy's image is read
  # off its Deployment: the Composition's default, which neither fixture sets
  # and the CRD no longer holds. Read before its check line, so the line can
  # name the image; the lines that compare a proxy container with it are left
  # out when it could not be read (no SKIP line, nothing counted).
  if checked "workload XR ${xr_am} (preset hermes, spec.access with host ${am_host}, issuer ${issuer}, clientId agent-min and allowAnyAccount: true and nothing else) applies" \
      "${k[@]}" apply -f "$wlm"; then
    check "Workload ${xr_am} rendered the same seven Objects and is Synced=True with status.access.url ${am_url} and status.objects 7" \
      wait_until 120 workload_access_rendered "$ns" "$xr_am" "$am_url" 7 "accessconfig accessingress deployment namespace pvc secret service "
    am_ok="${_check_ok}"
    if [ "$am_ok" != 1 ]; then
      printf 'Objects composed from Workload %s: %s; its conditions: %s\n' "$xr_am" "${_workload_access_seen:-<none>}" "$(workload_access_conditions "$ns" "$xr_am")" >&2
    else
      _workload_access_image=""
      if wait_until 120 workload_access_pin "$ns_am" "$xr_am" "$xrd"; then pin_ok=1; fi
      ac_image="${_workload_access_image}"
      check "container access-proxy of Deployment ${xr_am}, whose Workload sets no spec.access.proxyImage, runs the Composition's default image, a pinned one (${ac_image:-<no image could be read>}; not empty, not untagged, not :latest), and the applied CRD has no default for spec.access.proxyImage, so the pin is written in the Composition alone" \
        test "$pin_ok" = 1
    fi
  else
    printf 'the API server answered: %s\n' "$(workload_admission_answer "$wlm")" >&2
  fi
  [ "$a_ok" != 1 ] || workload_access_full_checks
  [ "$am_ok" != 1 ] || workload_access_min_checks

  # The claim name. Admission cannot check a map's keys, so a name with a dot
  # (which the proxy would read as a path into the token) is admitted and the
  # template must refuse it. A third XR, so the two above stay as they are.
  tmp="$(mktemp)"
  if workload_derive_case "$wl" "$tmp" '^        agent\.owner: soul-1$' -e "s/^  name: ${xr_a}\$/  name: ${xr_ac}/" \
      -e "s/^  targetNamespace: .*\$/  targetNamespace: ${ns_ac}/" -e 's/^        agent_owner: .*$/        agent.owner: soul-1/' \
      && grep -qx "  name: ${xr_ac}" "$tmp" && grep -qx "  targetNamespace: ${ns_ac}" "$tmp"; then
    if checked "workload XR ${xr_ac} (the fixture with the required claim named agent.owner) is admitted (admission does not check the keys of spec.access.oidc.requiredClaims; the template must refuse the name)" \
        "${k[@]}" apply -f "$tmp"; then
      check "Workload ${xr_ac} is Synced=False with a message that says the claim name 'is not allowed; use 1 to 64 letters' (the Composition's fail)" \
        wait_until 120 workload_access_claim_refused "$ns" "$xr_ac"
      [ "${_check_ok}" = 1 ] || printf 'conditions of Workload %s: %s\n' "$xr_ac" "$(workload_access_conditions "$ns" "$xr_ac")" >&2
    else
      printf 'the API server answered: %s\n' "$(workload_admission_answer "$tmp")" >&2
    fi
  else
    printf 'FAIL  workload XR %s with the required claim named agent.owner is admitted (could not derive the case from %s: its layout changed)\n' "$xr_ac" "${wl##*/}"; fails=$((fails+1))
  fi
  rm -f "$tmp"

  # The block is optional and must cost nothing when unset: probe-hermes of
  # section 3 still stands, with a host and without spec.access.
  check "Workload ${xr_h}, which sets no spec.access, got none of it: its Deployment in ${ns_h} has the one container hermes (its four env variables, port 8642, mount data), no init container, no volume but data and no pod-template annotation; its Service has the one port api 8642; there is no Object ${xr_h}-accessconfig or ${xr_h}-accessingress, no ConfigMap ${xr_h}-access-proxy and no Ingress ${xr_h}-access; its Objects are still namespace, secret, pvc, deployment, service and ingress; and it has no status.access and no AccessConfigured condition" \
    workload_access_absent "$ns" "$xr_h" "$ns_h"

  [ "$a_ok" = 1 ] || return 0

  # The two init containers' scripts, before the block is taken out of
  # probe-access.
  what="the scripts of the init containers access-setup and access-secrets run with the host's python3, the first with stand-ins for the image's hermes and example file: the marker of the settings taken for set, a first boot that copies config.yaml and makes the three hermes config set calls, a second run that makes none, a changed address, a changed image, a failing hermes, a set-up that cannot start hermes or read the example, and eight refusals; of access-secrets the session token, the bearer file and the cookie secret (relation, sizes, modes), new values at a second run and two refusals; and no generated value in any output"
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'SKIP  %s (python3 is not installed on this host; nothing is pinned for these runs)\n' "$what"
  else
    ctx="$(mktemp -d "${NATIVE_WORK}/access-setup.XXXXXX")" || ctx=""
    if [ -z "$ctx" ]; then
      printf 'FAIL  the access-setup and access-secrets scripts could not be run: no scratch directory could be made under %s\n' "$NATIVE_WORK"; fails=$((fails+1))
    else
      # The directory holds the generated secrets of the runs (they open
      # nothing: no Webapp and no proxy runs); it goes on every way out.
      workload_context_work_open "$ctx"
      workload_access_script_checks "$ctx" "$a_url" "$image"
      workload_context_work_close
    fi
  fi

  # Removal: the owner drops spec.access (the fixture without its access
  # block, which is its last one).
  tmp="$(mktemp)"
  if workload_derive_case "$wl" "$tmp" '^      name: hermes-probe-env$' -e '/^  access:$/,$d' && ! grep -q '^  access:' "$tmp"; then
    checked "workload XR ${xr_a} drops spec.access" "${k[@]}" apply -f "$tmp" || { rm -f "$tmp"; return 0; }
  else
    printf 'FAIL  workload XR %s drops spec.access (could not derive the case from %s: its layout changed)\n' "$xr_a" "${wl##*/}"; fails=$((fails+1))
    rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"
  # Run before its check line, so the line can say what status.access was.
  if wait_until 180 workload_access_removed "$ns" "$xr_a" "$ns_a"; then removed_ok=1; fi
  check "removing spec.access from ${xr_a} removes Objects ${xr_a}-accessconfig and ${xr_a}-accessingress with the ConfigMap and the Ingress they applied, the container access-proxy and the init containers access-setup and access-secrets, the three access volumes, the checksum annotation and the Service port access; the five Objects of the preset remain, status.objects is 5, status.access.url is empty and the condition is AccessConfigured=False (reason NotRequested); seen: ${_workload_access_seen:-not reached within 180 s}" \
    test "$removed_ok" = 1
  if [ "${_check_ok}" != 1 ]; then
    msg="$("${k[@]}" -n "$ns_a" get deployment "$xr_a" -o 'jsonpath={.spec.template.spec.containers[*].name}|{.spec.template.spec.initContainers[*].name}|{.spec.template.spec.volumes[*].name}' 2>/dev/null || true)"
    printf 'after the removal: containers|init containers|volumes of Deployment %s: %s; Service ports: %s; Objects: %s; status.access: %s; conditions: %s\n' "$xr_a" "${msg:-<unread>}" \
      "$("${k[@]}" -n "$ns_a" get service "$xr_a" -o 'jsonpath={.spec.ports[*].name}' 2>/dev/null || true)" \
      "$(composed_resources "$BIN/kubectl" "$KC" "$ns" "$xr_a" "$obj" | cut -d' ' -f2 | sort | tr '\n' ' ' || true)" \
      "$(workload_field "$ns" "$xr_a" '{.status.access}' || true)" "$(workload_access_conditions "$ns" "$xr_a")" >&2
  fi
}

# workload_access_full_checks (the locals of workload_access_probe and of its
# caller): what the seven Objects of workload-hermes-access.yaml carry, once
# they are there.
workload_access_full_checks() {
  check "Object ${xr_a}-accessconfig carries a v1 ConfigMap ${a_cm} and Object ${xr_a}-accessingress a networking.k8s.io/v1 Ingress ${xr_a}-access, both for namespace ${ns_a}, composed from ${xr_a} as accessconfig and accessingress (no dash in the Objects' own names; the names in the target cluster are unchanged), each depending on ${xr_a}-namespace" \
    wait_until 60 workload_access_objects "$ns" "$xr_a" "$ns_a"
  check "provider-kubernetes applied ConfigMap ${a_cm} into ${ns_a} with exactly the keys client-secret and oauth2-proxy.yaml, and client-secret is empty (the secret file of a public client; no secret is in the ConfigMap)" \
    wait_until 120 workload_access_configmap "$ns_a" "$a_cm"
  want="${cfg_head}|agent-1|/etc/access-proxy/client-secret|S256|openid offline_access|${issuer}|${cfg_tail}|agent_owner|[\"soul-1\"]"
  check "oauth2-proxy.yaml in ConfigMap ${a_cm} parses as YAML with server.bindAddress 0.0.0.0:4180, one upstream app at / to http://127.0.0.1:9120, the request header Authorization read from the file /var/lib/access/token/bearer, and one provider oidc: clientID agent-1, clientSecretFile /etc/access-proxy/client-secret, code_challenge_method S256, scope 'openid offline_access', oidcConfig.issuerURL ${issuer}, userIDClaim sub, emailClaim sub, insecureAllowUnverifiedEmail true, audienceClaims [\"aud\"], and the required claim as oidcConfig.groupsClaim agent_owner with allowedGroups [\"soul-1\"]" \
    wait_until 60 workload_access_proxy_config_is "$ns_a" "$a_cm" "$want"
  [ "${_check_ok}" = 1 ] || printf 'the proxy configuration read as: %s (wanted %s)\n' "${_workload_access_seen:-<missing, or not YAML>}" "$want" >&2
  check "the pod template of Deployment ${xr_a} carries the annotation checksum/access-config, the sha256 of the oauth2-proxy.yaml text in ConfigMap ${a_cm} (computed by the harness), so a changed configuration replaces the pod" \
    wait_until 120 workload_access_checksum "$ns_a" "$xr_a" "$a_cm"
  [ "${_check_ok}" = 1 ] || printf '%s; the annotation reads: %s\n' "${_workload_access_seen:-the configuration could not be read}" \
    "$("${k[@]}" -n "$ns_a" get deployment "$xr_a" -o 'jsonpath={.spec.template.metadata.annotations}' 2>/dev/null || true)" >&2
  # The fixture has no contextBundle, so the two are the pod's only init
  # containers, at indexes 0 and 1.
  check "Deployment ${xr_a} has exactly the init containers access-setup and access-secrets, in that order; access-setup is at the agent's image (${image}) with command /usr/bin/python3 -I -c <script>; its env is exactly HERMES_HOME=/opt/data, HERMES_ACCESS_PUBLIC_URL=${a_url}, HERMES_ACCESS_IMAGE=${image} (the agent's image, hashed into the marker), HERMES_ACCESS_HERMES_BIN=/opt/hermes/bin/hermes and HERMES_ACCESS_CONFIG_EXAMPLE=/opt/hermes/cli-config.yaml.example, in that order, all plain values (no valueFrom), and the container has no envFrom, so that list is all of its environment (neither directory of the secrets is in it)" \
    wait_until 60 workload_access_init "$ns_a" "$xr_a" 0 "$image" "$a_url" "access-setup access-secrets"
  check "init container access-setup has allowPrivilegeEscalation=false, drops ALL capabilities and adds exactly CHOWN, DAC_OVERRIDE, SETUID and SETGID, with seccomp RuntimeDefault; requests 50m CPU and 64Mi memory under the agent's own limits (2 and 4Gi: the fixture sets no resources); and its only mount is data at /opt/data, not read-only: it mounts neither access-token nor access-cookie (the container that runs Hermes's own command never has the secrets within reach)" \
    wait_until 60 workload_access_init_guard "$ns_a" "$xr_a" 0 2 4Gi
  check "init container access-secrets, the second, is at the agent's image (${image}) with command /usr/bin/python3 -I -c <script>; its env is exactly HERMES_ACCESS_TOKEN_DIR=/var/lib/access/token and HERMES_ACCESS_COOKIE_DIR=/var/lib/access/cookie, plain values (no valueFrom), and the container has no envFrom" \
    wait_until 60 workload_access_secrets_init "$ns_a" "$xr_a" 1 "$image"
  check "init container access-secrets has exactly the securityContext runAsUser 0, runAsGroup 0, allowPrivilegeEscalation=false, readOnlyRootFilesystem=true, capabilities drop ALL and none added, seccomp RuntimeDefault (compared whole); requests 20m CPU and 32Mi memory under the fixed limits 250m and 64Mi; and mounts exactly access-token at /var/lib/access/token and access-cookie at /var/lib/access/cookie, neither read-only: it does not mount data, the volume the agent can write" \
    wait_until 60 workload_access_secrets_guard "$ns_a" "$xr_a" 1
  [ "${_check_ok}" = 1 ] || printf 'the securityContext of initContainers[1] reads: %s\n' \
    "$("${k[@]}" -n "$ns_a" get deployment "$xr_a" -o 'jsonpath={.spec.template.spec.initContainers[1].securityContext}' 2>/dev/null || true)" >&2
  check "the pod's containers are hermes and access-proxy; hermes gains the env HERMES_DASHBOARD_SESSION_TOKEN=file:/var/lib/access/token/session-token (a plain value: the path, not the token) and a read-only mount of access-token, keeps its one port api 8642, and nothing in it mentions 9120, access-cookie, access-config or /etc/access-proxy (the Webapp's port is not exposed and the agent cannot read the cookie secret)" \
    wait_until 60 workload_access_agent "$ns_a" "$xr_a"
  # Compared with the image read off the minimal fixture's Deployment (the
  # Composition's default; neither fixture sets one). When that could not be
  # read its own line has failed, and this one is left out.
  if [ -n "$ac_image" ]; then
    want="$(workload_access_want_args "$a_host" 1m 12h "$r1" "$r2" "$r3")"
    check "container access-proxy runs ${ac_image} (the Composition's default, as read off ${xr_am}) with no command and exactly these arguments, in this order: --alpha-config=/etc/access-proxy/oauth2-proxy.yaml --email-domain=* --redirect-url=${a_url}/oauth2/callback --skip-provider-button=true --cookie-secure=true --cookie-samesite=lax --cookie-name=__Host-oauth2_proxy --cookie-refresh=1m (the fixture's refreshInterval) --cookie-expire=12h (the default maxLifetime) --cookie-secret-file=/var/lib/access/cookie/cookie-secret, then one exact path each, anchored at both ends: --skip-auth-route=${r1} (/healthz), --skip-auth-route=${r2} (/hooks/ping) and --skip-auth-route=${r3} (/v1.0/ping, its dots escaped)" \
      wait_until 60 workload_access_proxy_is "$ns_a" "$xr_a" "$ac_image" "$want"
    [ "${_check_ok}" = 1 ] || printf 'the arguments of access-proxy read as: %s\n' "${_workload_access_seen:-<none>}" >&2
  fi
  check "container access-proxy has the one port access 4180 and readiness and liveness probes on /ping at it; runAsNonRoot=true, allowPrivilegeEscalation=false, readOnlyRootFilesystem=true, capabilities drop exactly ALL and no add, seccomp RuntimeDefault; requests 20m CPU and 64Mi memory, a 128Mi memory limit and no CPU limit; no env and no envFrom; and mounts access-config at /etc/access-proxy, access-token at /var/lib/access/token and access-cookie at /var/lib/access/cookie, all read-only" \
    wait_until 60 workload_access_proxy_runtime "$ns_a" "$xr_a"
  check "the pod's volumes are exactly data, access-config (ConfigMap ${a_cm}), access-token and access-cookie (each an emptyDir with medium Memory and sizeLimit 1Mi)" \
    wait_until 60 workload_access_volumes "$ns_a" "$xr_a" "$xr_a"
  check "the Deployment Object of ${xr_a} has no dependsOn on ${xr_a}-accessconfig (provider-kubernetes would keep its finalizer on that Object after spec.access is removed)" \
    wait_until 60 workload_access_deployment_free "$ns" "$xr_a"
  check "Service ${xr_a} in ${ns_a} has the ports api 8642 and access 4180, each to the same targetPort (9120 is not exposed)" \
    wait_until 60 workload_resource_jsonpath_is service "$ns_a" "$xr_a" '{.spec.ports[*].name}|{.spec.ports[*].port}|{.spec.ports[*].targetPort}' "api access|8642 4180|8642 4180"
  check "Ingress ${xr_a}-access in ${ns_a} (ingressClassName nginx) routes host ${a_host}, path / Prefix, to Service ${xr_a} port 4180 and lists the host under spec.tls without a secretName (no tlsSecretName in the fixture); it is the only Ingress there (no spec.hermes.host)" \
    wait_until 120 bash -c "$(declare -f workload_resource_jsonpath_is workload_access_ingress)"'
      BIN="$1" KC="$2"
      workload_access_ingress "$3" "$4" "$5" "" || exit 1
      i=$("$BIN/kubectl" --kubeconfig "$KC" -n "$3" get ingress -o name 2>/dev/null) || exit 1
      [ "$i" = "ingress.networking.k8s.io/$4-access" ]' _ "$BIN" "$KC" "$ns_a" "$xr_a" "$a_host"
  check "Workload ${xr_a} is Synced=True and reports status.access.url ${a_url}, status.objects 7 and status.targetNamespace ${ns_a}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_a" \
      '{.status.conditions[?(@.type=="Synced")].status}|{.status.access.url}|{.status.objects}|{.status.targetNamespace}' "True|${a_url}|7|${ns_a}"
  check "Workload ${xr_a} has the condition AccessConfigured=True with reason Rendered and a message that names ${a_url}" \
    wait_until 60 workload_access_condition "$ns" "$xr_a" "$a_url"
  [ "${_check_ok}" = 1 ] || printf 'conditions of Workload %s: %s\n' "$xr_a" "$(workload_access_conditions "$ns" "$xr_a")" >&2
  # Run only when the CRD column-list check of workload_probe passed, like the
  # table check of the manifests preset (otherwise silent and uncounted).
  if [ "${cols_ok}" = 1 ]; then
    check "kubectl get -o wide of Workload ${xr_a} prints a table whose header has ACCESS right after PUBLISH and whose row has ${a_url}; the default output has neither (the column has priority 1)" \
      workload_access_column "$ns" "$xr_a" "$a_url"
  fi
  check "Objects of ${xr_a} are all Synced=True; deployment stays Ready=False on the nodeless plane, the other six, accessconfig and accessingress among them, are Ready=True" \
    wait_until 120 workload_access_objects_synced "$ns" "$xr_a" \
      "accessconfig=True/True accessingress=True/True deployment=True/False namespace=True/True pvc=True/True secret=True/True service=True/True "
  [ "${_check_ok}" = 1 ] || printf 'Objects of %s read as (resource name=Synced/Ready): %s\n' "$xr_a" "${_workload_access_seen:-<none>}" >&2
}

# workload_access_min_checks (the locals of workload_access_probe and of its
# caller): the defaults workload-hermes-access-min.yaml must get, once its
# seven Objects are there, and the one update of it.
workload_access_min_checks() {
  check "the API server filled the schema's defaults into spec.access of ${xr_am}, and only those: ingressClassName nginx, oidc.scopes [\"openid\"], session.refreshInterval 2m, session.maxLifetime 12h and publicPaths []; oidc.allowAnyAccount is the fixture's true; port and proxyImage are not in the stored Workload (the schema has no default for them)" \
    workload_jsonpath_is "$ns" "$xr_am" \
      '{.spec.access.port}|{.spec.access.proxyImage}|{.spec.access.ingressClassName}|{.spec.access.oidc.scopes}|{.spec.access.oidc.allowAnyAccount}|{.spec.access.session.refreshInterval}|{.spec.access.session.maxLifetime}|{.spec.access.publicPaths}' \
      "||nginx|[\"openid\"]|true|2m|12h|[]"
  [ "${_check_ok}" = 1 ] || printf 'spec.access of %s reads: %s\n' "$xr_am" "$(workload_field "$ns" "$xr_am" '{.spec.access}' || true)" >&2
  want="${cfg_head}|agent-min|/etc/access-proxy/client-secret|S256|openid|${issuer}|${cfg_tail}||"
  check "oauth2-proxy.yaml in ConfigMap ${am_cm} parses with clientID agent-min, scope 'openid' (the default), the same server, upstream, header and oidcConfig, and neither oidcConfig.groupsClaim nor allowedGroups (allowAnyAccount: true and no required claim: every account the issuer admits for the client is let in)" \
    wait_until 120 workload_access_proxy_config_is "$ns_am" "$am_cm" "$want"
  [ "${_check_ok}" = 1 ] || printf 'the proxy configuration read as: %s (wanted %s)\n' "${_workload_access_seen:-<missing, or not YAML>}" "$want" >&2
  # Left out when the image could not be read: its own line has failed then.
  if [ -n "$ac_image" ]; then
    want="$(workload_access_want_args "$am_host" 2m 12h)"
    check "container access-proxy of ${xr_am} has exactly the ten fixed arguments, with --redirect-url=${am_url}/oauth2/callback, --cookie-samesite=lax, --cookie-name=__Host-oauth2_proxy, --cookie-refresh=2m and --cookie-expire=12h (the defaults) and no --skip-auth-route (no public path)" \
      wait_until 120 workload_access_proxy_is "$ns_am" "$xr_am" "$ac_image" "$want"
    [ "${_check_ok}" = 1 ] || printf 'the arguments of access-proxy read as: %s\n' "${_workload_access_seen:-<none>}" >&2
  fi
  check "Ingress ${xr_am}-access in ${ns_am} routes host ${am_host} to Service ${xr_am} port 4180 and lists the host under spec.tls without a secretName" \
    wait_until 120 workload_access_ingress "$ns_am" "$xr_am" "$am_host" ""
  # One update of that Workload shows two things the fixtures do not have: a
  # tlsSecretName on the block, and a contextBundle beside it.
  tmp="$(mktemp)"
  if workload_derive_case "$wlm" "$tmp" '^    tlsSecretName: probe-tls$' \
      -e "s|^      name: hermes-probe-env\$|&\\n    contextBundle:\\n      url: ${bundle_url}|" -e 's/^    host: .*$/&\n    tlsSecretName: probe-tls/' \
      && grep -qx '    contextBundle:' "$tmp" && grep -qxF "      url: ${bundle_url}" "$tmp"; then
    checked "workload XR ${xr_am} is updated with spec.access.tlsSecretName probe-tls and spec.hermes.contextBundle.url ${bundle_url}" \
      "${k[@]}" apply -f "$tmp" || { rm -f "$tmp"; return 0; }
  else
    printf 'FAIL  workload XR %s is updated with spec.access.tlsSecretName and spec.hermes.contextBundle (could not derive the case from %s: its layout changed)\n' "$xr_am" "${wlm##*/}"; fails=$((fails+1))
    rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"
  check "with tlsSecretName probe-tls the Ingress ${xr_am}-access carries secretName probe-tls on its spec.tls entry for ${am_host}" \
    wait_until 120 workload_access_ingress "$ns_am" "$xr_am" "$am_host" probe-tls
  check "with both spec.hermes.contextBundle and spec.access, Deployment ${xr_am} has the init containers context-bundle, access-setup and access-secrets, in that order (an agent the bundle's server refused gets no token either), access-setup and access-secrets with the environment, security context, resources and mounts they have without the bundle, and Workload ${xr_am} reports status.objects 8 (one more, the ServiceAccount)" \
    wait_until 120 workload_access_inits_with_bundle "$ns_am" "$xr_am" "$image" "$am_url" "$ns"
  [ "${_check_ok}" = 1 ] || printf 'init containers of Deployment %s: %s; conditions of the Workload: %s\n' "$xr_am" \
    "$("${k[@]}" -n "$ns_am" get deployment "$xr_am" -o 'jsonpath={.spec.template.spec.initContainers[*].name}' 2>/dev/null || true)" "$(workload_access_conditions "$ns" "$xr_am")" >&2
}

# workload_access_script_checks CTX URL IMAGE (caller's locals: k, ns_a,
# xr_a): the part of workload_access_probe that runs the access-setup and the
# access-secrets script on the host; CTX is its scratch directory, which the
# caller makes and removes, URL the public address of the fixture and IMAGE
# its agent image, which access-setup hashes into its marker. The runs are
# listed at workload_access_setup_runs.
workload_access_script_checks() {
  local ctx="$1" url="$2" image="$3"
  # Each is command[3] of its init container, found by name (workload_init_script).
  checked "the access-setup script is read out of the rendered Deployment ${xr_a} (the init container named access-setup: command /usr/bin/python3 -I -c, command[3] written to a file in the harness's work directory, ending in sys.exit(main()))" \
    workload_init_script "$ns_a" "$xr_a" access-setup "$ctx/access-setup.py" || return 0
  checked "the access-secrets script is read out of the rendered Deployment ${xr_a} the same way (the init container named access-secrets)" \
    workload_init_script "$ns_a" "$xr_a" access-secrets "$ctx/access-secrets.py" || return 0
  check "the two scripts keep to their halves: the import lines of the access-secrets script are exactly os, secrets and sys (no module to start a program with), and the access-setup script does not import secrets and names neither HERMES_ACCESS_TOKEN_DIR, HERMES_ACCESS_COOKIE_DIR nor a path under /var/lib/access" \
    workload_access_scripts_apart "$ctx"
  check "the two extracted scripts are run on the host with python3 -I -c, as the init containers start them, against directories of the harness's work area: access-setup with HERMES_ACCESS_HERMES_BIN and HERMES_ACCESS_CONFIG_EXAMPLE naming stand-ins there and HERMES_ACCESS_IMAGE the agent's image (seventeen runs; eleven when the harness is root), access-secrets with the two directories of the secrets and nothing else (four runs)" \
    workload_access_setup_runs "$ctx" "$url" "$image"
  if [ "${_check_ok}" != 1 ]; then
    # One cause, one FAIL: without the runs there is nothing to judge.
    printf 'the access-setup and access-secrets script runs were not made: %s\n' "$(head -n 1 "$ctx/setup.err" 2>/dev/null | cut -c1-500)" >&2
    return 0
  fi
  check "access-setup script, a volume whose settings are recorded as set (config.yaml and the marker .access-config with the sha256 of the agent's image and the three wanted settings, computed by the harness): exit 0 and 'the Webapp settings are recorded as set; hermes config set is skipped'; it sets nothing and says nothing of a secret (it writes none any more)" \
    workload_access_setup_first "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-a
  check "access-setup script, a second run on the same volume (the kubelet starting the container again in the same pod): exit 0 and the same line; config.yaml and the marker are unchanged, and the stand-in for hermes that the two runs named was never started" \
    workload_access_setup_again "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-b
  if [ -e "$ctx/root-host" ]; then
    # The one thing a root host cannot stand in for: see "Not root" at
    # workload_access_setup_runs.
    printf 'SKIP  access-setup script, the six runs that start a stand-in for hermes or try to (a path for hermes that names nothing; a first boot on an empty volume with its three hermes config set calls; a second run that makes none; a changed public address; a changed image; a hermes that fails): the harness runs as root, and as root the script starts hermes as uid and gid 10000, which cannot reach a program under the scratch directory %s (mode 700, owned by root); run verify as another user to make them\n' "$ctx"
  else
    check "access-setup script, the marker records other settings (another public address) and HERMES_ACCESS_HERMES_BIN names a file that does not exist: exactly 'setting webapp.enabled (each call can take a minute or more)', then exit 1 and 'access-setup: failed: setting webapp.enabled could not be started: FileNotFoundError'; the marker is removed before the call (a set-up that stopped midway is not recorded as done) and config.yaml is kept" \
      workload_access_setup_unset "$ctx"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-c
    check "access-setup script with a stand-in for hermes, a first boot on an empty volume: exit 0 and exactly five lines, none about a secret; config.yaml is copied from the example named by HERMES_ACCESS_CONFIG_EXAMPLE (byte for byte, mode 644); hermes is called three times, once each and in this order, as 'config set webapp.enabled true', 'config set webapp.host 127.0.0.1' and 'config set webapp.public_url ${url}', with HERMES_HOME and HOME the volume and none of the script's own HERMES_ACCESS_* variables; the marker .access-config (mode 644) records the sha256 of 'image=${image}' and those three settings, computed by the harness; and nothing else is on the volume" \
      workload_access_setup_seeded "$ctx" "$url" "$image"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-i stand-in-i/calls.after-i
    check "access-setup script with a stand-in for hermes, a second run on that volume: exit 0 and exactly 'the Webapp settings are recorded as set; hermes config set is skipped'; the marker the script wrote itself is taken for set, so hermes is not called (the stand-in's record is still the three calls of the first run), and the volume is unchanged" \
      workload_access_setup_recorded "$ctx" "$url"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-j stand-in-i/calls.after-j
    check "access-setup script with a stand-in for hermes, the same volume and the public address changed to ${WORKLOAD_ACCESS_OTHER_URL}: exit 0 and exactly four lines (no copy of config.yaml); hermes is called three more times, the third as 'config set webapp.public_url ${WORKLOAD_ACCESS_OTHER_URL}'; and the marker changes to the sha256 for that address" \
      workload_access_setup_readdressed "$ctx" "$url" "$image"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-k stand-in-i/calls.after-k
    check "access-setup script with a stand-in for hermes, the same volume and address and HERMES_ACCESS_IMAGE changed to ${WORKLOAD_ACCESS_OTHER_IMAGE} (a new agent image): exit 0 and exactly four lines; hermes is called three more times with the same three values (nine calls in all); the marker changes to the sha256 for that image; config.yaml is still the example and nothing else is on the volume" \
      workload_access_setup_reimaged "$ctx" "$url"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-q stand-in-i/calls
    check "access-setup script with a stand-in for hermes that exits 7 when asked to set webapp.host, on a volume whose marker records other settings: exit 1 and exactly 'setting webapp.enabled ...', 'setting webapp.host ...' and 'access-setup: failed: setting webapp.host failed with exit code 7'; hermes is called twice and not a third time; the marker is removed and none is written, and config.yaml is kept (in the pod that exit keeps access-secrets from running, which no host run shows)" \
      workload_access_setup_failing "$ctx"
    [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-l stand-in-l/calls
  fi
  check "access-setup script, an empty volume and HERMES_ACCESS_CONFIG_EXAMPLE naming a file that does not exist: exit 1 and 'access-setup: failed: the image has no readable <that path>'; nothing is written on the volume" \
    workload_access_setup_unseeded "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-d
  check "access-setup script, HERMES_ACCESS_PUBLIC_URL written with http://: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_PUBLIC_URL is not https:// and a DNS name'; the volume is unchanged" \
    workload_access_setup_http "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-e
  check "access-setup script, HERMES_HOME not set: exit 1 and the one line 'access-setup: failed: HERMES_HOME is missing or empty' (the message names that one variable; the two directories of the secrets are no longer this script's)" \
    workload_access_setup_unnamed "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-f
  check "access-setup script, config.yaml is a symbolic link to a file outside the volume: exit 1 and 'access-setup: failed: config.yaml is a symbolic link'; the link is still a link, and the volume and the outside directory are unchanged" \
    workload_access_setup_link "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-g
  check "access-setup script, HERMES_ACCESS_IMAGE not set: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_IMAGE is missing or empty' (asked for after the address and before the two paths); the empty volume stays empty" \
    workload_access_setup_pathless "$ctx" h "HERMES_ACCESS_IMAGE is missing or empty"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-h
  # The two paths of the image, which the script takes from its environment
  # and has no default for. Each run is on an empty volume: the refusal comes
  # before the script looks at it.
  check "access-setup script, neither HERMES_ACCESS_HERMES_BIN nor HERMES_ACCESS_CONFIG_EXAMPLE set: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_HERMES_BIN is missing or empty' (it is the first of the two the script asks for; there is no default); the empty volume stays empty" \
    workload_access_setup_pathless "$ctx" m "HERMES_ACCESS_HERMES_BIN is missing or empty"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-m
  check "access-setup script, HERMES_ACCESS_CONFIG_EXAMPLE not set: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_CONFIG_EXAMPLE is missing or empty'; the empty volume stays empty" \
    workload_access_setup_pathless "$ctx" n "HERMES_ACCESS_CONFIG_EXAMPLE is missing or empty"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-n
  check "access-setup script, HERMES_ACCESS_HERMES_BIN and HERMES_ACCESS_CONFIG_EXAMPLE both relative paths: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_HERMES_BIN is not an absolute path'; the empty volume stays empty" \
    workload_access_setup_pathless "$ctx" o "HERMES_ACCESS_HERMES_BIN is not an absolute path"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-o
  check "access-setup script, HERMES_ACCESS_CONFIG_EXAMPLE a relative path: exit 1 and the one line 'access-setup: failed: HERMES_ACCESS_CONFIG_EXAMPLE is not an absolute path'; the empty volume stays empty" \
    workload_access_setup_pathless "$ctx" p "HERMES_ACCESS_CONFIG_EXAMPLE is not an absolute path"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" run-p
  # The second script, which is given the two directories and nothing else.
  check "access-secrets script, two empty directories: exit 0 and the one line 'access-secrets: ${WORKLOAD_ACCESS_SECRETS_DONE}'; session-token is 64 URL-safe characters with no line break, bearer is 'Bearer ' and that very token (71 bytes), cookie-secret is exactly 32 characters, all three mode 444 and nothing else in the two directories" \
    workload_access_secrets_first "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" sec-a
  check "access-secrets script, a second run on the same two directories (the next start of the pod's init containers): exit 0 and the same line, the three files replaced with the same shape and modes and each with another content than the first run left" \
    workload_access_secrets_again "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" sec-b
  check "access-secrets script, HERMES_ACCESS_TOKEN_DIR not set: exit 1 and the one line 'access-secrets: failed: HERMES_ACCESS_TOKEN_DIR or HERMES_ACCESS_COOKIE_DIR is missing or empty'; the cookie directory, which was named, gets no file" \
    workload_access_secrets_unnamed "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" sec-c
  check "access-secrets script, the cookie directory missing: exit 1 and the one line 'access-secrets: failed: a directory for the secrets is missing'; the token directory, which is there, gets no file either" \
    workload_access_secrets_nodir "$ctx"
  [ "${_check_ok}" = 1 ] || workload_access_setup_show "$ctx" sec-d
  check "access-setup and access-secrets scripts: nothing either printed in any run holds one of the generated values (the session token and the cookie secret of the two access-secrets runs that wrote them, four values), and each of those values was there to compare with" \
    workload_access_setup_no_value "$ctx"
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
# without a ServiceAccount token, with allowPrivilegeEscalation=false and with
# capabilities drop ALL plus the five the image's start-up needs, copy
# the env Secret (compared by keys), give the agent container the fixture's
# resources.cpu as its CPU request and its resources.cpuLimit as its CPU limit
# (section 3a has the Workload without one, where the limit equals cpu), stay
# Ready=False on the Deployment (no
# nodes) and publish the plain-HTTP endpoint (host set, no TLS Secret); what
# spec.hermes.contextBundle must do (section 3a) is listed at
# workload_context_bundle_probe; the openclaw preset (sections 3b and 3c) must
# pass its own admission cases, refuse a host or a trustedProxies list changed
# after creation, and render and apply its seven objects with a host and its
# six without one, as the comments there say; the
# helm preset must render its Release (installed only with VERIFY_LIVE_HELM=1:
# provider-helm pulls the chart from the internet); deleting the XRs must
# take Objects, Releases and target namespaces with them. Phase 3 item 4 adds
# the publish checks (section 5): the admission rules of spec.publish.railway
# and of RailwayPublishTarget by server-side dry run, always; and, only on a
# plane that holds the documented fake RAILWAY_TOKEN (workload_publish_gate), the
# round trip of workload_publish_probe. Before the teardown (section 6) the
# admin dashboard script is run against the Workloads still standing, as the
# read-only dashboard identity: it must write a page that shows them and one
# pod, and must leak nothing of the kubeconfig Secret it reads the pods with;
# its self-test is run there too (one SKIP line for all of it without jq).
# Section 6b checks the supervisor's dashboard and 6c the read-only identity
# itself (dashboard_reader_probe). Runs inside verify (it
# uses `check` and `fails`); setup failures are failures, as in functions_probe.
workload_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") fx="${REPO}/hack/fixtures/workload"
  local ns=workload-probe comp=workload-presets
  local xrd=workloads.platform.railway.crossplane.io xrk=workloads.platform.railway.crossplane.io
  local obj=object.kubernetes.m.crossplane.io rel=release.helm.m.crossplane.io
  local var=variables.railway.m.crossplane.io
  local xr_m=probe-manifests xr_h=probe-hermes xr_helm=probe-helm xr_hp=probe-hostpath xr_p=probe-publish
  local ns_m=workload-target ns_h=workload-hermes ns_helm=workload-helm ns_hp=workload-hostpath ns_p=workload-publish
  local kc_secret=local-kubeconfig env_secret=hermes-probe-env
  # The hermes preset with a context bundle (section 3a;
  # workload_context_bundle_probe reads these): its XR and its target
  # namespace (the bundle's url is a field of the fixture, read there).
  local xr_hb=probe-hermes-bundle ns_hb=workload-hermes-bundle
  # The Workload that must be refused for its name, default, and the target
  # namespace it would get were it not (section 3a deletes both again).
  local xr_hd=default ns_hd=workload-hermes-default
  # The hermes preset with spec.access (section 3a2; workload_access_probe
  # reads these): the full fixture, the minimal one, and the Workload derived
  # from the full one whose claim name the Composition refuses. Section 3a2
  # deletes all three again.
  local xr_a=probe-access ns_a=workload-access xr_am=probe-access-min ns_am=workload-access-min
  local xr_ac=probe-access-claim ns_ac=workload-access-claim
  # The openclaw preset (section 3b). oc_host is the fixture's host; oc_image
  # is read from the applied CRD's default in 3b, so the pinned tag lives in
  # the XRD alone and a bump needs no edit here.
  local xr_o=probe-openclaw ns_o=workload-openclaw env_secret_o=openclaw-probe-env
  local oc_host=openclaw.probe.invalid oc_image="" oc_want
  # oc_proxies is the fixture's trustedProxies as kubectl prints a list.
  local oc_proxies='["10.244.0.0/16"]'
  # Its minimal variant (section 3c): no host, so no Ingress, and memory set.
  # oc_fixed and oc_proxies_fixed are the starts of the XRD's messages for a
  # host and a trustedProxies list changed on update.
  local xr_om=probe-openclaw-min ns_om=workload-openclaw-min
  local oc_fixed='spec\.openclaw\.host cannot be changed after creation'
  local oc_proxies_fixed='spec\.openclaw\.trustedProxies cannot be changed after creation'
  # The publish probe (section 5; workload_publish_probe and its helpers read
  # these). tgt is the RailwayPublishTarget that grants workload-probe the
  # variable pub_name, tgt_closed one that lists another namespace, tgt_missing
  # a name nothing carries. pub is the name the Composition gives both the
  # composed Secret and the composed Variable; it follows from tgt and
  # pub_name (workload_publish_name: railway-publish-probe-website-probe-publish-endpoint-<8
  # hex of the sha256 of probe-website/PROBE_PUBLISH_ENDPOINT>) and is computed
  # in section 5b, before the round trip that reads it. xr_p2 is the second
  # writer of the one-writer check.
  local tgtk=railwaypublishtargets.platform.railway.crossplane.io
  local tgt=probe-website tgt_closed=probe-closed tgt_missing=probe-missing
  local pub_name=PROBE_PUBLISH_ENDPOINT pub=""
  local pub_host=hermes.probe.invalid pub_host2=hermes2.probe.invalid
  local xr_p2=probe-publish-second ns_p2=workload-publish-second
  local image=nousresearch/hermes-agent:v0.23.4 tmp x msg desc
  # The admin dashboard (section 6): dash is its scratch directory under the
  # harness's work area, dash_ok whether the script ran (the checks on its page
  # run only then). dash_pod is the bare Pod put into the manifests Workload's
  # target namespace so that the page has a pod row to assert. dash_marks is
  # what kubeconfig material looks like, for the check that none of it reaches
  # the page or the output and for the guard on printing that output.
  local dash="" dash_ok=0 dash_pod=probe-dashboard-pod
  local dash_marks='client-key-data|client-certificate-data|BEGIN |token:'
  local dash_selftest="${REPO}/hack/fixtures/admin-dashboard/selftest.sh"
  product_api_ready "$xrd" "$comp" || return 0
  # As in kubernetescluster_probe: the XRD's seven columns, then the five
  # Crossplane appends to the CRD it generates (COMPOSITIONREVISION among
  # them, wide-only), the whole list in order. The exact list is tied to the
  # Crossplane pin; see the comment there before changing it.
  check "CRD ${xrd} v1alpha1 serves the printer columns PRESET CLUSTER ENDPOINT TARGET-NAMESPACE OBJECTS PUBLISH ACCESS (from the XRD) followed by SYNCED READY COMPOSITION COMPOSITIONREVISION AGE (appended by Crossplane), in that order" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" get "customresourcedefinition.apiextensions.k8s.io/$3" \
      -o jsonpath="{.spec.versions[?(@.name==\"v1alpha1\")].additionalPrinterColumns[*].name}" 2>/dev/null)" = "$4" ]' \
    _ "$BIN/kubectl" "$KC" "$xrd" "PRESET CLUSTER ENDPOINT TARGET-NAMESPACE OBJECTS PUBLISH ACCESS SYNCED READY COMPOSITION COMPOSITIONREVISION AGE"
  # Remembered for the table check below, which runs only when this passed.
  local cols_ok="${_check_ok}"
  # A probe namespace still Terminating from an earlier run cannot take new
  # objects, and it never finishes when that run's cascade was slower than its
  # wait: the namespace deletion then removed ProviderConfig local and its
  # kubeconfig Secret under the Objects, whose finalizers nothing can clear
  # any more (seen once on 2026-12-04: a run failed at the next check right
  # after a run whose cascade check had timed out).
  if [ -n "$("${k[@]}" get ns "$ns" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null)" ]; then
    workload_ns_unstick "$ns" \
      || { printf 'FAIL  namespace %s, left Terminating by an earlier run, could not be cleared before the round trip\n' "$ns"; fails=$((fails+1)); return 0; }
  fi
  "${k[@]}" create ns "$ns" --dry-run=client -o yaml | "${k[@]}" apply -f - >/dev/null 2>&1
  # ProviderConfig local needs a kubeconfig Secret: the plane's own internal
  # kubeconfig ($KC, certificates inline), handed over by file path like the
  # supervisor's credential Secrets (the value is never on a command line) and
  # server-side applied so no last-applied-configuration copy is kept.
  check "ProviderConfig local (kubernetes.m and helm.m) applies in ${ns} with the kubeconfig Secret ${kc_secret} built from the plane's internal kubeconfig file, and Secrets ${env_secret} and ${env_secret_o} apply" bash -c '
    "$1" --kubeconfig "$2" -n "$3" create secret generic "$4" --from-file=kubeconfig="$2" --dry-run=client -o yaml \
      | "$1" --kubeconfig "$2" apply --server-side --force-conflicts -f - >/dev/null || exit 1
    "$1" --kubeconfig "$2" apply -f "$5/providerconfig-local.yaml" -f "$5/secret-hermes-env.yaml" -f "$5/secret-openclaw-env.yaml" >/dev/null' \
    _ "$BIN/kubectl" "$KC" "$ns" "$kc_secret" "$fx"
  # Not `check ... || return 0`: check always returns 0, so that never fired
  # and a failed setup cascaded into the next check.
  [ "${_check_ok}" = 1 ] || return 0
  # Leftovers of an interrupted run would make "rendered" trivially true.
  workload_teardown "$ns" "$ns_m $ns_h $ns_hb $ns_hd $ns_a $ns_am $ns_ac $ns_o $ns_om $ns_helm $ns_hp $ns_p $ns_p2" "$xr_m" "$xr_h" "$xr_hb" "$xr_hd" "$xr_a" "$xr_am" "$xr_ac" "$xr_o" "$xr_om" "$xr_helm" "$xr_hp" "$xr_p" "$xr_p2" \
    || { printf 'FAIL  a previous workload XR could not be removed before the round trip\n'; fails=$((fails+1)); return 0; }
  # The publish probe's targets are cluster-scoped: nothing above removes one
  # an interrupted run left behind (possibly with its grant revoked).
  workload_publish_targets_delete "$tgt" "$tgt_closed" || true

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
  # The table the API server prints for the namespaced XR (default output, as
  # in kubernetescluster_probe). The header has no empty cell; of the row only
  # NAME, PRESET and CLUSTER are compared, because ENDPOINT is empty for the
  # manifests preset and an empty cell would shift every field after it. As
  # there, it relies on the single-object form of `kubectl get` and runs only
  # when the CRD column-list check passed (otherwise silent and uncounted).
  if [ "${cols_ok}" = 1 ]; then
    check "kubectl get of Workload ${xr_m} prints a table whose header starts NAME PRESET CLUSTER ENDPOINT and whose row starts ${xr_m} manifests local (the API server serves the XRD's printer columns)" \
      bash -c 'out=$("$1" --kubeconfig "$2" -n "$3" get "$5" "$4" 2>/dev/null) || exit 1
        [ "$(printf "%s\n" "$out" | awk "NR==1{print \$1,\$2,\$3,\$4}")" = "NAME PRESET CLUSTER ENDPOINT" ] || exit 1
        [ "$(printf "%s\n" "$out" | awk "NR==2{print \$1,\$2,\$3}")" = "$4 manifests local" ]' \
      _ "$BIN/kubectl" "$KC" "$ns" "$xr_m" "$xrk"
  fi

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
  # The image starts as root and drops to uid 10000 through s6-overlay; on the
  # live cluster of 2026-12-05 drop ALL alone crash-looped. No Pod runs here,
  # so only the rendered lists are compared, in the template's order.
  check "Hermes container drops ALL capabilities and adds exactly CHOWN SETUID SETGID DAC_OVERRIDE FOWNER (what the image's root start-up needs before it drops to uid 10000)" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{range .spec.template.spec.containers[?(@.name==\"hermes\")]}{.securityContext.capabilities.drop[*]}|{.securityContext.capabilities.add[*]}{end}" 2>/dev/null)" = "ALL|CHOWN SETUID SETGID DAC_OVERRIDE FOWNER" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_h" "$xr_h"
  # The fixture sets resources.cpu and a different resources.cpuLimit: the
  # request must be the first and the limit the second (memory is the XRD's
  # default, request and limit alike). Section 3a reads the same four fields
  # of probe-hermes-bundle, which sets neither: there the limit equals cpu.
  check "Hermes container of ${xr_h} requests 500m CPU (the fixture's resources.cpu) and is limited to 1500m (its resources.cpuLimit), with memory request and limit 4Gi (the default)" \
    wait_until 60 workload_resource_jsonpath_is deployment "$ns_h" "$xr_h" \
      '{.spec.template.spec.containers[0].resources.requests.cpu}|{.spec.template.spec.containers[0].resources.limits.cpu}|{.spec.template.spec.containers[0].resources.requests.memory}|{.spec.template.spec.containers[0].resources.limits.memory}' \
      "500m|1500m|4Gi|4Gi"
  # Keys only: a go-template over .data prints the (sorted) key names of each
  # Secret and the two lists must be equal and non-empty. No value is read.
  check "Secret ${env_secret} was copied into ${ns_h} as ${xr_h}-env by provider-kubernetes references (keys match, values never printed)" \
    wait_until 120 workload_secret_keys_match "$ns" "$env_secret" "$ns_h" "${xr_h}-env"
  check "Object deployment of ${xr_h} is Synced=True and Ready=False on the nodeless plane (readiness follows the Deployment's Available condition, which cannot be True without nodes)" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      n=$(composed_resources "$1" "$2" "$3" "$4" "$5" | grep " deployment$" | cut -d" " -f1); [ -n "$n" ] || exit 1
      [ "$("$1" --kubeconfig "$2" -n "$3" get "$5" "$n" \
        -o jsonpath="{.status.conditions[?(@.type==\"Synced\")].status} {.status.conditions[?(@.type==\"Ready\")].status}")" = "True False" ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_h" "$obj"
  check "Workload ${xr_h} status.endpoint is http://hermes.probe.invalid (host set, no tlsSecretName, so the Ingress serves plain HTTP)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" -n "$3" get "$5" "$4" -o jsonpath="{.status.endpoint}" | grep -qxF "http://hermes.probe.invalid"' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_h" "$xrk"

  # 3a. hermes preset with spec.hermes.contextBundle: a second XR, without a
  # host, beside probe-hermes, which it is compared with. Admission, the
  # rendering on the plane, then a token minted for its ServiceAccount and the
  # init container's script run by hand against a local HTTPS stub (one SKIP
  # line for both without python3 or openssl on the host). Its XR stands until
  # section 7, like the others.
  workload_context_bundle_probe

  # 3a2. hermes preset with spec.access, the sign-in proxy in the agent's pod:
  # the CRD and admission, the rendering of the full and the minimal fixture,
  # a claim name the template refuses, probe-hermes without any of it, the two
  # init containers' scripts run on the host, the first with stand-ins for the
  # two files of the image it uses (one SKIP line for part of it when the
  # harness is root, or for all of it without python3), and the block taken
  # out again. Its three XRs
  # are deleted here, whatever the probe reached, so the sections after it,
  # the dashboard's page among them, see the Workloads they saw before.
  workload_access_probe
  check "deleting Workloads ${xr_a}, ${xr_am} and ${xr_ac} removes their Objects and the target namespaces ${ns_a}, ${ns_am} and ${ns_ac}" \
    workload_teardown "$ns" "$ns_a $ns_am $ns_ac" "$xr_a" "$xr_am" "$xr_ac"

  # 3b. openclaw preset. Admission first, by server-side dry run while no
  # probe-openclaw exists (each case is a create): the admitted fixture with
  # one thing wrong, so the refusal is about that thing. Without its block and
  # with a hermes block in its place the two pairing rules answer (each case
  # asks for the message of the rule it is about); spec.publish is for hermes
  # only; the host must be a bare DNS name, since the endpoint and the
  # Control UI's allowed origin are built from it; a host needs a
  # tlsSecretName, since the Control UI asks for the gateway token on that
  # endpoint, and it needs trustedProxies, since the Gateway refuses requests
  # through an ingress controller it does not trust; and an image, when set,
  # is not empty (the schema's minLength, not a CEL rule). Seven cases. (The
  # two transition rules, host and trustedProxies fixed at creation, compare
  # with the stored object, so they are tried on the applied XR further down.)
  workload_admission_case "Workload with preset openclaw and no openclaw block is refused by the XRD's CEL rule (spec.openclaw is required when preset is openclaw and not allowed otherwise)" \
    'spec\.openclaw is required when preset is openclaw and not allowed otherwise' "$fx/workload-openclaw.yaml" '^  preset: openclaw$' \
    -e '/^  openclaw:$/,$d'
  # The renamed block loses its trustedProxies line: hermes has no such field,
  # and with it the API server answers `strict decoding error: unknown field
  # "spec.hermes.trustedProxies"` before any rule runs (tried on 2026-12-05).
  workload_admission_case "Workload with preset openclaw and a hermes block in place of the openclaw one is refused by the XRD's CEL rule (spec.hermes is required when preset is hermes and not allowed otherwise)" \
    'spec\.hermes is required when preset is hermes and not allowed otherwise' "$fx/workload-openclaw.yaml" '^  hermes:$' \
    -e 's/^  openclaw:$/  hermes:/' -e '/^    trustedProxies: /d'
  workload_admission_case "Workload with preset openclaw and publish set (targetRef ${tgt}) is refused by the XRD's CEL rule (an openclaw endpoint is not published)" \
    'spec\.publish requires the hermes preset' "$fx/workload-openclaw.yaml" '^      targetRef:' \
    -e "\$s/\$/\\n  publish:\\n    railway:\\n      targetRef: {name: ${tgt}}/"
  workload_admission_case "Workload with spec.openclaw.host u:p@evil.example is refused (host must be a DNS-1123 subdomain: the endpoint and the Control UI's allowed origin are built from it)" \
    'spec\.openclaw\.host' "$fx/workload-openclaw.yaml" '^    host: "u:p@evil\.example"$' -e 's/^    host: .*$/    host: "u:p@evil.example"/'
  # The tlsSecretName line is turned into a comment, not deleted, so the
  # derivation has a line to prove itself with. trustedProxies stays, so the
  # other host rule has nothing to say; the next case is the mirror image.
  workload_admission_case "Workload with spec.openclaw.host ${oc_host} and no tlsSecretName (trustedProxies kept) is refused by the XRD's CEL rule (spec.openclaw.host requires spec.openclaw.tlsSecretName: without TLS the gateway token and the Control UI would travel over plain HTTP)" \
    'spec\.openclaw\.host requires spec\.openclaw\.tlsSecretName' "$fx/workload-openclaw.yaml" '^    # tlsSecretName removed$' \
    -e 's/^    tlsSecretName: .*$/    # tlsSecretName removed/'
  workload_admission_case "Workload with spec.openclaw.host ${oc_host} and no trustedProxies (tlsSecretName kept) is refused by the XRD's CEL rule (spec.openclaw.host requires spec.openclaw.trustedProxies: the Gateway refuses requests through an ingress controller it does not trust)" \
    'spec\.openclaw\.host requires spec\.openclaw\.trustedProxies' "$fx/workload-openclaw.yaml" '^    # trustedProxies removed$' \
    -e 's/^    trustedProxies: .*$/    # trustedProxies removed/'
  # An image that is set must not be empty: the default only fills in an
  # absent field, so "" would reach the template. The schema's minLength
  # refuses it and the API server names the field and the length.
  workload_admission_case "Workload with spec.openclaw.image \"\" is refused by the schema (minLength 1: the default fills in an absent image, not an empty one)" \
    'spec\.openclaw\.image.*at least 1 chars long' "$fx/workload-openclaw.yaml" '^    image: ""$' \
    -e 's/^  openclaw:$/&\n    image: ""/'
  # The pinned Gateway image is the XRD's default for spec.openclaw.image. It
  # is read here from the CRD Crossplane generated from the applied XRD and
  # compared with the Deployment below, so the tag is written in the XRD only.
  # The fixture sets no image, so the API server's defaulting is what puts it
  # into the XR; the Composition has no copy of the tag and takes the field.
  oc_image="$("${k[@]}" get "customresourcedefinition.apiextensions.k8s.io/${xrd}" \
    -o 'jsonpath={.spec.versions[?(@.name=="v1alpha1")].schema.openAPIV3Schema.properties.spec.properties.openclaw.properties.image.default}' 2>/dev/null)" || oc_image=""
  check "the applied Workload CRD defaults spec.openclaw.image to a pinned tag (${oc_image:-<no default could be read>}; not empty, not untagged, not :latest)" \
    bash -c 'case "$1" in ""|*:latest) exit 1 ;; *:*) exit 0 ;; *) exit 1 ;; esac' _ "$oc_image"
  # The round trip, as for hermes: the Objects are applied onto the plane,
  # nothing schedules the Pod, so the Deployment's Object stays Ready=False and
  # the XR never reaches Ready here (not expected). What is asserted is the
  # rendering as the API server stored it in the target namespace.
  checked "workload XR ${xr_o} (preset openclaw, host ${oc_host}, tlsSecretName probe-tls) applies" "${k[@]}" apply -f "$fx/workload-openclaw.yaml" || return 0
  check "Workload ${xr_o} rendered Objects namespace, secret, config, pvc, deployment, service and ingress" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "config deployment ingress namespace pvc secret service " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_o" "$obj"
  check "Workload ${xr_o} is Synced=True" \
    wait_until 120 workload_jsonpath_is "$ns" "$xr_o" '{.status.conditions[?(@.type=="Synced")].status}' True
  check "Workload ${xr_o} status reports objects 7, endpoint https://${oc_host} (host and tlsSecretName set) and targetNamespace ${ns_o}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_o" '{.status.objects}|{.status.endpoint}|{.status.targetNamespace}' "7|https://${oc_host}|${ns_o}"
  check "Namespace ${ns_o} carries pod-security.kubernetes.io/enforce=baseline (written by the Composition)" \
    wait_until 60 bash -c '"$1" --kubeconfig "$2" get ns "$3" -o jsonpath="{.metadata.labels.pod-security\.kubernetes\.io/enforce}" 2>/dev/null | grep -qx baseline' \
    _ "$BIN/kubectl" "$KC" "$ns_o"
  # Keys only, as for hermes: the two key lists must be equal, and the copy
  # must hold exactly the fixture's two keys. No value is read.
  check "Secret ${env_secret_o} was copied into ${ns_o} as ${xr_o}-env by provider-kubernetes references (exactly the keys ANTHROPIC_API_KEY and OPENCLAW_GATEWAY_TOKEN, as in the source; values never printed)" \
    wait_until 120 workload_secret_keys_match "$ns" "$env_secret_o" "$ns_o" "${xr_o}-env" "ANTHROPIC_API_KEY OPENCLAW_GATEWAY_TOKEN"
  check "ConfigMap ${xr_o}-config in ${ns_o} holds exactly the keys AGENTS.md and openclaw.json" \
    wait_until 120 bash -c '
      c=$("$1" --kubeconfig "$2" -n "$3" get configmap "$4" -o go-template="$5") || exit 1
      [ "$(printf "%s" "$c" | tr "\n" " ")" = "AGENTS.md openclaw.json" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "${xr_o}-config" '{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}'
  # openclaw.json is parsed, not grepped (workload_openclaw_gateway). On a
  # FAIL the line that was read is printed: it is configuration, not a secret.
  # trustedProxies is the fixture's list (oc_proxies), written because a host
  # is set: the ingress controller the Gateway is asked to trust.
  oc_want="lan|18789|token|[\"https://${oc_host}\"]|${oc_proxies}"
  check "openclaw.json in ConfigMap ${xr_o}-config parses as JSON with gateway.bind lan, gateway.port 18789, gateway.auth.mode token, gateway.controlUi.allowedOrigins [\"https://${oc_host}\"] (the endpoint, the one origin the Control UI is allowed from) and gateway.trustedProxies ${oc_proxies} (spec.openclaw.trustedProxies, written because host is set)" \
    wait_until 60 workload_openclaw_gateway_is "$ns_o" "${xr_o}-config" "$oc_want"
  if [ "${_check_ok}" != 1 ]; then
    msg="$(workload_openclaw_gateway "$ns_o" "${xr_o}-config")" || msg=""
    printf 'openclaw.json gateway settings read as bind|port|auth.mode|allowedOrigins|trustedProxies: %s (wanted %s)\n' "${msg:-<missing, or not JSON>}" "$oc_want" >&2
  fi
  check "provider-kubernetes applied the OpenClaw Deployment, Service, PVC, ConfigMap and Ingress into namespace ${ns_o} on the plane (replicas 1, strategy Recreate, pod fsGroup 1000, only init container init-config at busybox:1.38, only container gateway at the CRD's default image)" \
    wait_until 120 bash -c '
      "$1" --kubeconfig "$2" -n "$3" get "deployment/$4" "service/$4" "persistentvolumeclaim/$4-data" "configmap/$4-config" "ingress/$4" >/dev/null 2>&1 || exit 1
      d=$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
        -o jsonpath="{.spec.replicas}|{.spec.strategy.type}|{.spec.template.spec.securityContext.fsGroup}|{.spec.template.spec.initContainers[*].name}|{.spec.template.spec.initContainers[*].image}|{.spec.template.spec.containers[*].name}|{.spec.template.spec.containers[*].image}") || exit 1
      [ -n "$5" ] && [ "$d" = "1|Recreate|1000|init-config|busybox:1.38|gateway|$5" ]' _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o" "$oc_image"
  # The Gateway calls no Kubernetes API and its image runs as uid 1000: unlike
  # hermes, nothing is added back after drop ALL (an absent add list reads as
  # the empty string after the last separator).
  check "OpenClaw Deployment runs without a ServiceAccount token; container gateway has runAsNonRoot=true, runAsUser=1000, readOnlyRootFilesystem=true, allowPrivilegeEscalation=false, capabilities drop exactly ALL and no add" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{.spec.template.spec.automountServiceAccountToken}|{range .spec.template.spec.containers[?(@.name==\"gateway\")]}{.securityContext.runAsNonRoot}|{.securityContext.runAsUser}|{.securityContext.readOnlyRootFilesystem}|{.securityContext.allowPrivilegeEscalation}|{.securityContext.capabilities.drop[*]}|{.securityContext.capabilities.add[*]}{end}" 2>/dev/null)" = "false|true|1000|true|false|ALL|" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  # The init container only copies the seed files onto the two volumes, so it
  # gets the same context as the gateway plus the group. Rendered fields only:
  # busybox has not been run under it here (no Pod runs on the plane).
  check "OpenClaw init container init-config has runAsNonRoot=true, runAsUser=1000, runAsGroup=1000, allowPrivilegeEscalation=false, readOnlyRootFilesystem=true, capabilities drop exactly ALL and no add" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{range .spec.template.spec.initContainers[?(@.name==\"init-config\")]}{.securityContext.runAsNonRoot}|{.securityContext.runAsUser}|{.securityContext.runAsGroup}|{.securityContext.allowPrivilegeEscalation}|{.securityContext.readOnlyRootFilesystem}|{.securityContext.capabilities.drop[*]}|{.securityContext.capabilities.add[*]}{end}" 2>/dev/null)" = "true|1000|1000|false|true|ALL|" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  # The state volume: the Gateway gets a child directory of it, not its root.
  # With fsGroup the root of a block volume is group-writable and the Gateway
  # refuses to start under it (seen on DOKS on 2026-12-05), so init-config
  # mounts the whole volume, makes home in it with mode 0700 and seeds the two
  # files there, and gateway mounts that child alone. The earlier checks hold
  # each to one container, hence index 0; an absent subPath reads as the empty
  # string. Rendered fields only: neither container has run here.
  check "OpenClaw volume openclaw-home is mounted whole at /state-volume in init container init-config and with subPath home at /home/node/.openclaw in container gateway, which still mounts tmp-volume at /tmp with subPath gateway-tmp" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{.spec.template.spec.initContainers[0].volumeMounts[?(@.name==\"openclaw-home\")].mountPath}|{.spec.template.spec.initContainers[0].volumeMounts[?(@.name==\"openclaw-home\")].subPath}|{.spec.template.spec.containers[0].volumeMounts[?(@.name==\"openclaw-home\")].mountPath}|{.spec.template.spec.containers[0].volumeMounts[?(@.name==\"openclaw-home\")].subPath}|{.spec.template.spec.containers[0].volumeMounts[?(@.name==\"tmp-volume\")].mountPath}|{.spec.template.spec.containers[0].volumeMounts[?(@.name==\"tmp-volume\")].subPath}" 2>/dev/null)" = "/state-volume||/home/node/.openclaw|home|/tmp|gateway-tmp" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  # Fixed strings of the script, one grep each: the directory and its mode,
  # and the two seed-if-missing copies into it.
  check "OpenClaw init container init-config prepares /state-volume/home with mode 0700 and seeds openclaw.json and workspace/AGENTS.md inside it, each only if missing (fixed strings of its script)" \
    wait_until 60 bash -c '
      c=$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" -o jsonpath="{.spec.template.spec.initContainers[0].command[*]}" 2>/dev/null) || exit 1
      printf "%s" "$c" | grep -qF "mkdir -p /state-volume/home && chmod 0700 /state-volume/home" || exit 1
      printf "%s" "$c" | grep -qF "[ -f /state-volume/home/openclaw.json ] || cp /config/openclaw.json /state-volume/home/openclaw.json" || exit 1
      printf "%s" "$c" | grep -qF "[ -f /state-volume/home/workspace/AGENTS.md ] || cp /config/AGENTS.md /state-volume/home/workspace/AGENTS.md"' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  check "OpenClaw container gateway takes its environment from Secret ${xr_o}-env alone (envFrom) and has the preset's default resources: requests 250m CPU and 512Mi memory, limits 1 CPU and 2Gi memory" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{range .spec.template.spec.containers[?(@.name==\"gateway\")]}{.envFrom[*].secretRef.name}|{.envFrom[*].configMapRef.name}|{.resources.requests.cpu}|{.resources.requests.memory}|{.resources.limits.cpu}|{.resources.limits.memory}{end}" 2>/dev/null)" = "$4-env||250m|512Mi|1|2Gi" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  check "OpenClaw Service ${xr_o} in ${ns_o} exposes port 18789 to targetPort 18789" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get service "$4" \
      -o jsonpath="{.spec.ports[*].port}|{.spec.ports[*].targetPort}" 2>/dev/null)" = "18789|18789" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o"
  check "OpenClaw Ingress ${xr_o} in ${ns_o} routes host ${oc_host} to Service ${xr_o} port 18789 with TLS Secret probe-tls for that host, and carries nginx proxy-read-timeout and proxy-send-timeout \"3600\"" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get ingress "$4" \
      -o jsonpath="{.spec.rules[*].host}|{.spec.tls[*].hosts[*]}|{.spec.tls[*].secretName}|{.spec.rules[*].http.paths[*].backend.service.name}|{.spec.rules[*].http.paths[*].backend.service.port.number}|{.metadata.annotations.nginx\.ingress\.kubernetes\.io/proxy-read-timeout}|{.metadata.annotations.nginx\.ingress\.kubernetes\.io/proxy-send-timeout}" 2>/dev/null)" = "$5|$5|probe-tls|$4|18789|3600|3600" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_o" "$xr_o" "$oc_host"
  check "Objects of ${xr_o} are all Synced=True; deployment stays Ready=False on the nodeless plane, the other six are Ready=True" \
    wait_until 120 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get "$5" -l "crossplane.io/composite=$4" \
      -o jsonpath="{range .items[*]}{.metadata.annotations.crossplane\.io/composition-resource-name}={.status.conditions[?(@.type==\"Synced\")].status}/{.status.conditions[?(@.type==\"Ready\")].status}{\"\n\"}{end}" 2>/dev/null \
      | sort | tr "\n" " ")" = "config=True/True deployment=True/False ingress=True/True namespace=True/True pvc=True/True secret=True/True service=True/True " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_o" "$obj"
  # host is fixed at creation: openclaw.json, which holds the Control UI's
  # allowed origin, reaches the state volume on first boot only. The XRD's
  # rule compares with the stored object, so it can only be shown on an update
  # of an XR that exists: the same server-side dry run as the admission cases,
  # which is now an update of probe-openclaw and stores nothing. Both host
  # cases keep tlsSecretName and trustedProxies, so the two host-requires
  # rules have nothing to say (either field without host is allowed) and the
  # refusal is this rule's.
  workload_admission_case "an update of Workload ${xr_o} that changes spec.openclaw.host to openclaw2.probe.invalid is refused by the XRD's CEL transition rule (spec.openclaw.host cannot be changed after creation)" \
    "$oc_fixed" "$fx/workload-openclaw.yaml" '^    host: openclaw2\.probe\.invalid$' -e 's/^    host: .*$/    host: openclaw2.probe.invalid/'
  workload_admission_case "an update of Workload ${xr_o} that removes spec.openclaw.host (tlsSecretName and trustedProxies kept) is refused by the XRD's CEL transition rule (spec.openclaw.host cannot be changed after creation)" \
    "$oc_fixed" "$fx/workload-openclaw.yaml" '^    # host removed$' -e 's/^    host: .*$/    # host removed/'
  # trustedProxies is fixed for the same reason: the list is seeded with the
  # same file. Another range in its place, everything else as applied.
  workload_admission_case "an update of Workload ${xr_o} that changes spec.openclaw.trustedProxies to [10.245.0.0/16] is refused by the XRD's CEL transition rule (spec.openclaw.trustedProxies cannot be changed after creation)" \
    "$oc_proxies_fixed" "$fx/workload-openclaw.yaml" '^    trustedProxies: \[10\.245\.0\.0/16\]$' -e 's|^    trustedProxies: .*$|    trustedProxies: [10.245.0.0/16]|'
  check "Workload ${xr_o} still has spec.openclaw.host ${oc_host} and spec.openclaw.trustedProxies ${oc_proxies} after the three refused updates" \
    workload_jsonpath_is "$ns" "$xr_o" '{.spec.openclaw.host}|{.spec.openclaw.trustedProxies}' "${oc_host}|${oc_proxies}"

  # 3c. openclaw preset without a host, the smallest Workload the preset
  # admits: no Ingress, so six Objects, the in-cluster Service URL as the
  # endpoint and no origin allowed in openclaw.json. Its fixture sets
  # resources.memory alone: a value set is both request and limit, the unset
  # CPU keeps the preset's request under its limit.
  checked "workload XR ${xr_om} (preset openclaw, no host, resources.memory 768Mi) applies" "${k[@]}" apply -f "$fx/workload-openclaw-min.yaml" || return 0
  check "Workload ${xr_om} rendered Objects namespace, secret, config, pvc, deployment and service, and no Object ingress" \
    wait_until 120 bash -c "$(declare -f composed_resources)"'
      [ "$(composed_resources "$1" "$2" "$3" "$4" "$5" | cut -d" " -f2 | sort | tr "\n" " ")" = "config deployment namespace pvc secret service " ]' \
    _ "$BIN/kubectl" "$KC" "$ns" "$xr_om" "$obj"
  check "Workload ${xr_om} is Synced=True" \
    wait_until 120 workload_jsonpath_is "$ns" "$xr_om" '{.status.conditions[?(@.type=="Synced")].status}' True
  check "Workload ${xr_om} status reports objects 6, endpoint http://${xr_om}.${ns_om}.svc:18789 (no host: the in-cluster Service URL) and targetNamespace ${ns_om}" \
    wait_until 60 workload_jsonpath_is "$ns" "$xr_om" '{.status.objects}|{.status.endpoint}|{.status.targetNamespace}' "6|http://${xr_om}.${ns_om}.svc:18789|${ns_om}"
  # The Deployment and the Service must be there first, so "no Ingress" is not
  # read off a namespace nothing was applied into yet; the list must succeed
  # and come back empty.
  check "provider-kubernetes applied the OpenClaw Deployment and Service of ${xr_om} into namespace ${ns_om}, and no Ingress exists there" \
    wait_until 120 bash -c '
      "$1" --kubeconfig "$2" -n "$3" get "deployment/$4" "service/$4" >/dev/null 2>&1 || exit 1
      i=$("$1" --kubeconfig "$2" -n "$3" get ingress -o name 2>/dev/null) || exit 1
      [ -z "$i" ]' _ "$BIN/kubectl" "$KC" "$ns_om" "$xr_om"
  # An absent allowedOrigins and an absent trustedProxies each read as the
  # empty string after their separator (workload_openclaw_gateway).
  oc_want="lan|18789|token||"
  check "openclaw.json in ConfigMap ${xr_om}-config parses as JSON with gateway.bind lan, gateway.port 18789, gateway.auth.mode token, no gateway.controlUi.allowedOrigins (no host, so no origin to allow) and no gateway.trustedProxies (no Ingress, so no proxy to trust)" \
    wait_until 60 workload_openclaw_gateway_is "$ns_om" "${xr_om}-config" "$oc_want"
  if [ "${_check_ok}" != 1 ]; then
    msg="$(workload_openclaw_gateway "$ns_om" "${xr_om}-config")" || msg=""
    printf 'openclaw.json gateway settings read as bind|port|auth.mode|allowedOrigins|trustedProxies: %s (wanted %s)\n' "${msg:-<missing, or not JSON>}" "$oc_want" >&2
  fi
  check "OpenClaw container gateway of ${xr_om} has memory request and limit 768Mi (spec.openclaw.resources.memory, used as both) and the preset's default CPU, request 250m under limit 1" \
    wait_until 60 bash -c '[ "$("$1" --kubeconfig "$2" -n "$3" get deployment "$4" \
      -o jsonpath="{range .spec.template.spec.containers[?(@.name==\"gateway\")]}{.resources.requests.cpu}|{.resources.requests.memory}|{.resources.limits.cpu}|{.resources.limits.memory}{end}" 2>/dev/null)" = "250m|768Mi|1|768Mi" ]' \
    _ "$BIN/kubectl" "$KC" "$ns_om" "$xr_om"
  # The third way to change a host: setting one on a Workload created without.
  # With tlsSecretName and trustedProxies, so neither host-requires rule can
  # refuse it. The API server answers with both transition messages here (the
  # list is new too, read on 2026-12-05) and the case asks for the host one;
  # no added host is refused by that rule alone, since without the list the
  # host-requires-trustedProxies rule answers as well.
  workload_admission_case "an update of Workload ${xr_om} that adds spec.openclaw.host added.probe.invalid with tlsSecretName probe-tls and trustedProxies ${oc_proxies} is refused by the XRD's CEL transition rule (spec.openclaw.host cannot be changed after creation)" \
    "$oc_fixed" "$fx/workload-openclaw-min.yaml" '^    host: added\.probe\.invalid$' \
    -e 's/^  openclaw:$/&\n    host: added.probe.invalid\n    tlsSecretName: probe-tls\n    trustedProxies: [10.244.0.0\/16]/'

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
      msg="$(synced_message "$ns" "$rel" "crossplane.io/composite=$xr_helm")"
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

  # 5. publish.railway (Phase 3 item 4). A Workload names a
  # RailwayPublishTarget, the operator-owned allowlist that holds the Railway
  # service and environment IDs, and the Composition writes https://<host> to
  # that service as a Variable only when the target lists the Workload's
  # namespace and the variable name.

  # 5a. Admission, by server-side dry run: hermetic, so it runs on any plane.
  check "CRD ${tgtk} is Established (applied by the supervisor from cluster/compositions/railwaypublishtarget)" \
    "${k[@]}" wait --for=condition=Established "customresourcedefinition.apiextensions.k8s.io/${tgtk}" --timeout=60s
  workload_publish_admission_checks

  # 5b. The round trip. Its composed Variable is reconciled by this repo's
  # provider against the real Railway API. With the documented fake token the
  # API refuses the call before any write, which is also what the probe
  # asserts; with any other token the same fixture would be a write attempt
  # against a real account. So it runs only when verify was given the fake
  # token and the plane's own credential Secret holds it (workload_publish_gate),
  # and is one SKIP line otherwise. The teardown runs whatever the probe
  # returned, early returns included: the targets are cluster-scoped, so
  # deleting the probe namespace does not take them. The pair's name is
  # derived first, on any plane, and printed in the SKIP line too, so a run
  # without the token still shows what the round trip would look for.
  pub="$(workload_publish_name "$tgt" "$pub_name")" || pub=""
  if [ -z "$pub" ]; then
    printf 'FAIL  the name of the publish pair could not be derived for target %s and variable %s (sha256sum gave no 8-character hash); the publish.railway round trip was not run\n' "$tgt" "$pub_name"; fails=$((fails+1))
  elif workload_publish_gate; then
    workload_publish_probe
    check "deleting Workloads ${xr_p} and ${xr_p2} removes what they composed (Objects, publish Secret and Variable) and the target namespaces ${ns_p} and ${ns_p2} (finalizers stripped after 60 s if a provider cannot finish)" \
      workload_teardown "$ns" "$ns_p $ns_p2" "$xr_p" "$xr_p2"
    check "RailwayPublishTargets ${tgt} and ${tgt_closed} are deleted (cluster-scoped: nothing else removes them)" \
      workload_publish_targets_delete "$tgt" "$tgt_closed"
  else
    printf 'SKIP  publish.railway round trip: refusals, publish of Secret and Variable %s, status.endpoint tampering, freeze with a hand-edited Secret, one writer, removal (%s; its Variable is reconciled against the real Railway API, so it runs only on a plane booted with the documented fake RAILWAY_TOKEN, with the same value given to verify)\n' "$pub" "$WORKLOAD_PUBLISH_GATE_REASON"
  fi

  # 6. The admin dashboard (hack/admin-dashboard.sh), against the Workloads
  # still standing: probe-manifests, probe-hermes, probe-hermes-bundle and the
  # two openclaw ones, all on clusterRef local, which is no KubernetesCluster.
  # Reading "the target cluster" here is the script's whole credential path:
  # ProviderConfig local
  # -> Secret local-kubeconfig, key kubeconfig -> a private temporary file ->
  # one raw read of the pod list (`kubectl get --raw`, at the server the
  # script vetted) in each target namespace of the plane itself. The plane
  # composes no Pod (no Deployment controller runs), so one bare Pod is put
  # into the manifests Workload's target namespace first: with no scheduler it
  # stays Pending, and the page must show its row. Creating it is not a check
  # of its own; if it fails, the page check fails on the missing row and the
  # cause is printed. XDG_RUNTIME_DIR is pointed at an empty directory of the
  # scratch area, the first place the script puts its kubeconfig directory, so
  # "nothing left behind" can be read off that directory afterwards. The
  # script needs jq, which nothing else in verify does: one SKIP line without
  # it. The three page checks run only when the script ran (one cause, one
  # FAIL).
  #
  # The script runs with the read-only kubeconfig the supervisor writes for
  # its own generator (kubeconfig-dashboard, Group
  # control-plane:dashboard-readers), not the admin one, so a passing page
  # proves it renders under those rights. That group may read no Secret except
  # by name, through the Role and RoleBinding the KubernetesCluster
  # Composition composes per cluster. ProviderConfig local is no
  # KubernetesCluster, so the harness applies the same pair for it, by hand:
  # get on Secret local-kubeconfig alone, in this namespace (it goes with the
  # namespace in section 7). The supervisor writes that kubeconfig only when
  # it starts the dashboard; otherwise the run is one SKIP line and the
  # self-test still runs.
  if command -v jq >/dev/null 2>&1; then
    dash="$(mktemp -d "${NATIVE_WORK}/admin-dashboard.XXXXXX")" && mkdir -m 700 "$dash/run" || dash=""
    if [ -z "$dash" ]; then
      printf 'FAIL  hack/admin-dashboard.sh could not be run: no scratch directory could be made under %s\n' "$NATIVE_WORK"; fails=$((fails+1))
    elif [ -n "$(dashboard_off_reason)" ]; then
      printf 'SKIP  hack/admin-dashboard.sh run as the read-only dashboard identity for namespace %s: the Role for Secret %s, the run, the page content with a pod row, no kubeconfig material, mode 600 (%s; the supervisor then writes no read-only kubeconfig)\n' \
        "$ns" "$kc_secret" "$(dashboard_off_reason)"
    else
      check "Role and RoleBinding local-dashboard-reader apply in ${ns}: get on Secret ${kc_secret} alone (resourceNames), for Group control-plane:dashboard-readers (the harness's stand-in for the pair the KubernetesCluster Composition composes; ProviderConfig local is no KubernetesCluster)" \
        bash -c 'printf "%s\n" \
          "apiVersion: rbac.authorization.k8s.io/v1" "kind: Role" "metadata:" "  name: local-dashboard-reader" "  namespace: $3" \
          "rules:" "- apiGroups: [\"\"]" "  resources: [\"secrets\"]" "  resourceNames: [\"$4\"]" "  verbs: [\"get\"]" "---" \
          "apiVersion: rbac.authorization.k8s.io/v1" "kind: RoleBinding" "metadata:" "  name: local-dashboard-reader" "  namespace: $3" \
          "roleRef:" "  apiGroup: rbac.authorization.k8s.io" "  kind: Role" "  name: local-dashboard-reader" \
          "subjects:" "- apiGroup: rbac.authorization.k8s.io" "  kind: Group" "  name: control-plane:dashboard-readers" \
            | "$1" --kubeconfig "$2" apply --server-side --force-conflicts -f - >/dev/null' \
        _ "$BIN/kubectl" "$KC" "$ns" "$kc_secret"
      "${k[@]}" -n "$ns_m" apply -f "$fx/probe-dashboard-pod.yaml" >/dev/null 2>"$dash/pod.err" \
        || printf 'Pod %s could not be created in namespace %s (%s); the dashboard page check will miss its row\n' \
             "$dash_pod" "$ns_m" "$(head -n 1 "$dash/pod.err" 2>/dev/null | cut -c1-300)" >&2
      check "hack/admin-dashboard.sh runs against the plane (KUBECTL from the harness, --kubeconfig the read-only kubeconfig-dashboard of Group control-plane:dashboard-readers, --namespace ${ns}) and exits 0" \
        bash -c 'XDG_RUNTIME_DIR="$5" KUBECTL="$1" "$3" --kubeconfig "$2" --namespace "$4" --output "$6" >"$7" 2>&1' \
        _ "$BIN/kubectl" "$KC_READER" "${REPO}/hack/admin-dashboard.sh" "$ns" "$dash/run" "$dash/index.html" "$dash/out.log"
      dash_ok="${_check_ok}"
      if [ "${dash_ok}" = 1 ]; then
        # Only the data-* attributes (the contract stated in the script's
        # render program) and plain text are asserted, never a tag or a class.
        check "the dashboard page shows namespace ${ns}, Workloads ${xr_m} (manifests), ${xr_h} (hermes) and ${xr_o} (openclaw) under the cluster group local, marked as not a KubernetesCluster of this plane, read the pods of every card through ProviderConfig local (no 'pods unavailable', 0 clusters and 0 pod lists unread) and shows Pod ${dash_pod} as Pending (at least 1 pod in the totals)" \
          bash -c '
            grep -qF "data-namespace=\"$3\"" "$1" || exit 1
            grep -qF "data-workload=\"$4\" data-preset=\"manifests\"" "$1" || exit 1
            grep -qF "data-workload=\"$5\" data-preset=\"hermes\"" "$1" || exit 1
            grep -qF "data-workload=\"$6\" data-preset=\"openclaw\"" "$1" || exit 1
            grep -qF "data-cluster=\"local\"" "$1" || exit 1
            grep -qF "not a KubernetesCluster of this plane" "$1" || exit 1
            ! grep -qF "pods unavailable" "$1" || exit 1
            grep -qF "data-pod=\"$7\" data-status=\"Pending\"" "$1" || exit 1
            grep -qE ", [1-9][0-9]* pods?, 0 clusters could not be read, 0 pod lists could not be read\)\$" "$2"' \
          _ "$dash/index.html" "$dash/out.log" "$ns" "$xr_m" "$xr_h" "$xr_o" "$dash_pod"
        # The Secret the script read holds the plane's internal admin
        # kubeconfig (the target cluster of ProviderConfig local). None of
        # its material, nor of the read-only kubeconfig the script ran with,
        # may reach the page or the script's output, and the directory the
        # kubeconfig file was written in must be gone.
        check "the dashboard page and the script's output hold no kubeconfig material (client-key-data, client-certificate-data, 'BEGIN ', 'token:') and the script left no temporary kubeconfig directory behind" \
          bash -c '! grep -qE "$4" "$1" "$2" && [ -z "$(ls -A "$3")" ]' \
          _ "$dash/index.html" "$dash/out.log" "$dash/run" "$dash_marks"
        check "the dashboard page is created with mode 600 (it lists cluster endpoints and pod names)" \
          bash -c '[ "$(stat -c %a "$1")" = 600 ]' _ "$dash/index.html"
      elif ! grep -qE "$dash_marks" "$dash/out.log" 2>/dev/null; then
        # What the script said, unless it looks like credentials (it never
        # should: the script forwards nothing kubectl prints).
        printf 'hack/admin-dashboard.sh output: %s\n' "$(tail -n 5 "$dash/out.log" 2>/dev/null | tr '\n' ' ')" >&2
      fi
      # The Pod has no finalizer and no node, so the namespace cascade of
      # section 7 would take it at once; it is deleted here anyway, so that
      # section still proves what the Workloads' own deletion removes.
      "${k[@]}" -n "$ns_m" delete pod "$dash_pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    fi
    if [ -n "$dash" ]; then
      # The script's failure and refusal paths (an unreadable cluster, a
      # kubeconfig outside the allow-list or without a usable current context,
      # a Secret of another namespace, an oversized or malformed pod list, ...)
      # cannot be produced on this plane.
      # Its self-test runs them against a stub kubectl; it needs no plane and
      # is run here so that it is counted. The harness's kubectl is handed to
      # it for `config view` alone (a file parse), so the allow-list is tested
      # on what this kubectl version prints. Its cases use canned fake data.
      check "hack/fixtures/admin-dashboard/selftest.sh passes: the dashboard's failure and refusal paths against a stub kubectl (every case 'ok'; kubeconfig allow-list read from the harness kubectl's config view)" \
        bash -c 'SELFTEST_KUBECTL="$1" TMPDIR="$3" "$2" >"$3/selftest.log" 2>&1' _ "$BIN/kubectl" "$dash_selftest" "$dash"
      [ "${_check_ok}" = 1 ] || grep -E '^(not ok|selftest:)' "$dash/selftest.log" >&2 || true
      rm -rf "$dash"
    fi
  else
    printf 'SKIP  admin dashboard page of namespace %s: run, content with a pod row, no kubeconfig material, mode 600, and the self-test of its failure paths (jq is not installed on this host; hack/admin-dashboard.sh needs it)\n' "$ns"
  fi

  # 6b. The same script as the supervisor runs it: the page it rewrites on a
  # timer, served on loopback by cmd/dashboard. Here and not in a section of
  # verify's own because the served page is asserted on a namespace the plane
  # holds Workloads in, and this is the last point at which it does (section 7
  # deletes them). It kills the dashboard server and the generator and waits
  # for the supervisor to restart them; only 6c reads the restarted generator
  # (its arguments).
  dashboard_endpoint_probe "$ns" "$dash_marks"

  # 6c. The identity the supervisor runs the generator as: its ClusterRole
  # and binding, its certificate, what it may and may not do (asked with its
  # own kubeconfig), one real write refused, and the running generator (the
  # one 6b restarted) carrying that kubeconfig. After 6b so that the
  # replacement generator is the one checked; a Workload still stands for the
  # write attempt.
  dashboard_reader_probe "$ns" "$xr_m" "$xrk"

  # 7. Deletion must cascade on its own: XRs -> Objects and Releases -> the
  # objects they applied, the target namespaces included (the plane's
  # namespace controller runs, so they do go). No finalizer fallback here;
  # workload_teardown's is used for the leftovers of an interrupted run and by
  # the publish probe's own teardown. The probe namespace must still answer, so
  # a dead API server cannot pass this.
  for x in "$xr_m" "$xr_h" "$xr_hb" "$xr_o" "$xr_om" "$xr_helm"; do
    "${k[@]}" -n "$ns" delete "$xrk" "$x" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  # 300 s: when the publish round trip is skipped, nothing stands between the
  # helm XR's deletion and this wait any more, and 180 s was once too short
  # then (2026-12-04, second of two back-to-back runs without tokens).
  check "deleting the Workload XRs removes their Objects and Releases and the target namespaces" \
    wait_until 300 bash -c '
      "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1 || exit 1
      [ -z "$("$1" --kubeconfig "$2" -n "$3" get "$4" -l "$5" -o name 2>/dev/null)" ] || exit 1
      for x in $6; do ! "$1" --kubeconfig "$2" -n "$3" get "$7" "$x" >/dev/null 2>&1 || exit 1; done
      for n in $8; do ! "$1" --kubeconfig "$2" get ns "$n" >/dev/null 2>&1 || exit 1; done' \
    _ "$BIN/kubectl" "$KC" "$ns" "$obj,$rel" "crossplane.io/composite in (${xr_m},${xr_h},${xr_hb},${xr_o},${xr_om},${xr_helm},${xr_hp})" \
    "$xr_m $xr_h $xr_hb $xr_o $xr_om $xr_helm $xr_hp" "$xrk" "$ns_m $ns_h $ns_hb $ns_o $ns_om $ns_helm $ns_hp"
  # The check above is the verdict; this is only cleanup. If the cascade was
  # too slow, finish it with the finalizer fallback before the probe namespace
  # goes: deleting the namespace under composed resources that are still there
  # takes ProviderConfig local away from them and leaves the namespace
  # Terminating for good, which fails the next run at its first step.
  [ "${_check_ok}" = 1 ] || workload_teardown "$ns" "$ns_m $ns_h $ns_hb $ns_o $ns_om $ns_helm $ns_hp" "$xr_m" "$xr_h" "$xr_hb" "$xr_o" "$xr_om" "$xr_helm" "$xr_hp" || true
  "${k[@]}" delete ns "$ns" --wait=false >/dev/null 2>&1 || true
}

# dashboard_reader_probe NS XR XRK: the read-only identity the supervisor runs
# the admin dashboard generator as (dashboard_rbac_apply in control-plane.sh):
# the client certificate dashboard-reader (CN control-plane-dashboard-reader,
# O control-plane:dashboard-readers) in HOME_DIR/kubeconfig-dashboard, bound
# to the ClusterRole control-plane-dashboard-reader. NS is a namespace with
# ProviderConfig local and the Workload XR (resource XRK) standing; the write
# attempt is made on that XR. The permissions are asked with the reader's own
# kubeconfig (`kubectl auth can-i`, a SelfSubjectAccessReview), not by
# impersonation from the admin kubeconfig, so the certificate and the group
# it carries are what is exercised. Seventeen checks (the ClusterRole and its
# binding, the kubeconfig and whoami, three can-i yes, ten can-i no, the
# refused write, the generator's arguments), or one SKIP line when the
# supervisor starts no dashboard (dashboard_off_reason). The provider token Secrets are asked for in the
# namespace the supervisor writes them to, CONTROL_PLANE_CROSSPLANE_NAMESPACE
# (crossplane-system by default; write_token_credentials and token_checks).
# Runs inside verify (it uses `check`, `fails`, KC and KC_READER).
dashboard_reader_probe() {
  local ns="$1" xr="$2" xrk="$3" rkc="${KC_READER}" sup q off
  local cns="${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system}" wl=workloads.platform.railway.crossplane.io
  local kcl=kubernetesclusters.platform.railway.crossplane.io pck=providerconfigs.kubernetes.m.crossplane.io
  local -a qa
  off="$(dashboard_off_reason)"
  if [ -n "$off" ]; then
    printf 'SKIP  the admin dashboard read-only identity: ClusterRole and ClusterRoleBinding control-plane-dashboard-reader, the kubeconfig-dashboard certificate, its can-i answers, a refused write and the generator'"'"'s kubeconfig (%s)\n' "$off"
    return 0
  fi
  check "ClusterRole control-plane-dashboard-reader exists with exactly two rules, get and list on kubernetesclusters and workloads (platform.railway.crossplane.io) and get on providerconfigs (kubernetes.m.crossplane.io), and ClusterRoleBinding control-plane-dashboard-reader gives it to one subject, Group control-plane:dashboard-readers" bash -c '
    [ "$("$1" --kubeconfig "$2" get clusterrole.rbac.authorization.k8s.io control-plane-dashboard-reader \
      -o jsonpath="{range .rules[*]}{range .apiGroups[*]}g={@},{end}{range .resources[*]}r={@},{end}{range .verbs[*]}v={@},{end}{range .resourceNames[*]}n={@},{end}{range .nonResourceURLs[*]}u={@},{end};{end}" 2>/dev/null)" \
      = "g=platform.railway.crossplane.io,r=kubernetesclusters,r=workloads,v=get,v=list,;g=kubernetes.m.crossplane.io,r=providerconfigs,v=get,;" ] || exit 1
    [ "$("$1" --kubeconfig "$2" get clusterrolebinding.rbac.authorization.k8s.io control-plane-dashboard-reader \
      -o jsonpath="{.roleRef.apiGroup}/{.roleRef.kind}/{.roleRef.name}|{range .subjects[*]}{.kind}/{.name};{end}" 2>/dev/null)" \
      = "rbac.authorization.k8s.io/ClusterRole/control-plane-dashboard-reader|Group/control-plane:dashboard-readers;" ]' \
    _ "$BIN/kubectl" "$KC"
  # auth whoami is a SelfSubjectReview: the API server says who the
  # certificate authenticates as. It needs kubectl 1.28 or later (the
  # SelfSubjectReview API went GA in 1.28); the harness runs its own pinned
  # kubectl ($BIN/kubectl, KUBERNETES_VERSION above), never one from PATH, so
  # the check does not depend on the host's. The kubeconfig's server is read with
  # `config view`, which redacts the credentials.
  check "the read-only kubeconfig kubeconfig-dashboard has mode 600, points at https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}, and authenticates (kubectl auth whoami) as user control-plane-dashboard-reader in Group control-plane:dashboard-readers and not in system:masters" bash -c '
    [ "$(stat -c %a "$2")" = 600 ] || exit 1
    [ "$("$1" --kubeconfig "$2" config view -o jsonpath="{.clusters[0].cluster.server}")" = "https://127.0.0.1:$3" ] || exit 1
    w=$("$1" --kubeconfig "$2" auth whoami -o jsonpath="{.status.userInfo.username}|,{range .status.userInfo.groups[*]}{@},{end}") || exit 1
    [ "${w%%|*}" = control-plane-dashboard-reader ] || exit 1
    case "${w#*|}" in *,control-plane:dashboard-readers,*) ;; *) exit 1 ;; esac
    case "${w#*|}" in *,system:masters,*) exit 1 ;; esac' \
    _ "$BIN/kubectl" "$rkc" "${CONTROL_PLANE_APISERVER_PORT}"
  [ "${_check_ok}" = 1 ] || printf 'the read-only kubeconfig %s is missing or does not authenticate as the dashboard reader; see the "dashboard:" line of the supervisor'"'"'s UP banner and its WARNING lines about the read-only identity\n' "$rkc" >&2
  # What the page needs, one question each.
  for q in "list ${kcl} -A" "list ${wl} -A" "get ${pck} -n ${ns}"; do
    read -ra qa <<<"$q"
    check "the dashboard's read-only kubeconfig may ${q}: kubectl auth can-i answers yes" \
      reader_can_i yes "$BIN/kubectl" "$rkc" "${qa[@]}"
  done
  # What it must not do: change the product APIs, read Secrets by type or the
  # provider token Secrets by name (the Railway and DigitalOcean tokens, in
  # ${cns}), read a Secret of NS other than the one the harness's Role names
  # (section 6), or grant itself more.
  for q in "create ${wl} -n ${ns}" "delete ${wl} -n ${ns}" "patch ${wl} -n ${ns}" "create ${kcl} -n ${ns}" \
           "list secrets -A" "get secrets -n ${cns}" "get secret/railway-creds -n ${cns}" \
           "get secret/digitalocean-creds -n ${cns}" "get secret/hermes-probe-env -n ${ns}" "create clusterrolebindings"; do
    read -ra qa <<<"$q"
    check "the dashboard's read-only kubeconfig may not ${q}: kubectl auth can-i answers no" \
      reader_can_i no "$BIN/kubectl" "$rkc" "${qa[@]}"
  done
  check "a real write with the read-only kubeconfig is refused: kubectl annotate of Workload ${xr} in ${ns} fails with Forbidden and the annotation is not on the XR afterwards (read with the admin kubeconfig)" \
    reader_write_refused "$BIN/kubectl" "$rkc" "$KC" "$ns" "$xrk" "$xr"
  # The generator 6b left running (a replacement, after its kill there);
  # awaited, since the supervisor may be between a death and a restart.
  sup="$(sup_pid || true)"
  check "the supervisor's dashboard generator runs with the read-only kubeconfig: its sixth argument is ${HOME_DIR}/kubeconfig-dashboard, none is ${HOME_DIR}/kubeconfig, and no generator or run of the script for the served page has --kubeconfig ${HOME_DIR}/kubeconfig (awaited up to 60 s)" \
    wait_until 60 dashboard_generator_identity_ok "$sup"
}

# dashboard_endpoint_probe NS MARKS: the admin dashboard as the supervisor
# runs it (step 12 of control-plane.sh): cmd/dashboard on
# 127.0.0.1:CONTROL_PLANE_DASHBOARD_PORT, serving the page a generator loop rewrites every
# CONTROL_PLANE_DASHBOARD_INTERVAL seconds with hack/admin-dashboard.sh over all
# namespaces. NS is a namespace the plane holds Workloads in while this runs:
# the served page must show it, which is why workload_probe calls this before
# its teardown and verify does not call it on its own. MARKS is what kubeconfig
# material looks like (the caller's dash_marks).
#
# Twenty-one checks, guarded on the first (no server, one FAIL): seven on the
# loopback endpoint as it stands, seven on the public listener (on in the
# harness: CONTROL_PLANE_DASHBOARD_PUBLIC=true, CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:
# CONTROL_PLANE_DASHBOARD_PUBLIC_PORT, Host checked against RAILWAY_PUBLIC_DOMAIN,
# /healthz without auth, the page behind Basic auth for user admin, the per-run
# CONTROL_PLANE_DASHBOARD_PASSWORD never on a command line or in a component's
# environment, and the per-client lockout), then seven on the restart path. Four more read the supervisor's own log lines: the UP
# banner (with the public URL when the public listener is on), the WARNING
# after the first kill, the doubled delay after the second, and the WARNING for
# the generator (with the line that the sweep stopped leftover processes, when
# the generator was killed with a sleep it had just started; not asserted
# otherwise). The supervisor logs to its stderr and keeps no file, so they can
# be read only when `up` was started with stderr in a regular file
# (/proc/<pid>/fd/2 then opens it); otherwise the four are one SKIP line and
# what they would have shown is asserted on the processes alone. One SKIP line
# for everything when jq or timeout is not on the host (the supervisor starts
# no dashboard without them) or when verify was told CONTROL_PLANE_DASHBOARD is not
# `true`; one for the public listener alone when CONTROL_PLANE_DASHBOARD_PUBLIC,
# RAILWAY_PUBLIC_DOMAIN or CONTROL_PLANE_DASHBOARD_PASSWORD is missing.
#
# The restart path, in this order: the server is killed and must come back
# (another pid, /healthz 200), is killed again and must come back again with
# the API server still answering; the generator's exec-time environment holds
# only the names of the supervisor's allow-list; the generator is killed right
# after it started a new run or sleep (awaited up to the interval plus 15 s;
# which of the two is not asserted) and must be replaced, with nothing in its
# session at the moment the replacement is first seen (read once, not polled:
# the supervisor sweeps before it starts the next one, so what is there then
# was not swept); the new one rewrites the page; and between two runs no
# temporary file is left beside the page or in the generator's work directory.
# The last two are run only when the generator was replaced with an empty
# session (its FAIL is the cause of theirs).
#
# The harness sets CONTROL_PLANE_DASHBOARD_RESTART_DELAY=2, and the supervisor doubles
# the delay each time a process dies again within ten minutes of its start:
# 2 s and 4 s for the server in a first verify, 8 s and 16 s in a second one
# soon after. Each wait is 40 s, or the delay the supervisor logged plus 20 s
# when that is longer and the log can be read (dashboard_restart_budget);
# without the log a third verify within ten minutes outgrows the 40 s, and
# `down` and `up` reset it. The probe leaves the server and the generator
# running. Needs pgrep and pkill (procps) besides jq and GNU timeout. Runs
# inside verify (it uses `check` and `fails`).
dashboard_endpoint_probe() {
  local ns="$1" marks="$2"
  local port="${CONTROL_PLANE_DASHBOARD_PORT}" interval="${CONTROL_PLANE_DASHBOARD_INTERVAL}"
  local url="http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}"
  local page="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}/dashboard/index.html"
  local genlog="${CONTROL_PLANE_LOG_DIR}/dashboard-generator.log"
  local what="admin dashboard endpoints on 127.0.0.1:${port} and the public port: /healthz, the served page and its headers, the 421, 405 and 404 refusals, the loopback-only listener, the refused 0.0.0.0 listen address, file modes, the generator log, the public listener behind Basic auth with its Host check and lockout, the plane surviving a killed server, and the restart of the server (twice) and of the generator with its environment and leftovers"
  local sup="" suplog="" dash="" dpid="" dpid2="" gpid="" gpid2="" gwork="" genv="" budget d1 d2 port2 page_wait
  local gen_wait swept_before=0 swept_need=0 swept_what=""
  if [ "${CONTROL_PLANE_DASHBOARD:-true}" != true ]; then
    printf 'SKIP  %s (CONTROL_PLANE_DASHBOARD is not true for verify: the dashboard is turned off)\n' "$what"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'SKIP  %s (jq is not installed on this host; the supervisor starts no dashboard without it)\n' "$what"
    return 0
  fi
  if ! command -v timeout >/dev/null 2>&1; then
    printf 'SKIP  %s (timeout is not installed on this host, GNU coreutils; the supervisor starts no dashboard without it)\n' "$what"
    return 0
  fi

  check "admin dashboard server runs from \$BIN as a child of the supervisor with --listen 127.0.0.1:${port} and answers /healthz with 200 'ok' on loopback (awaited up to 90 s: a server that an interrupted verify left killed comes back after its restart delay)" \
    wait_until 90 bash -c "$(declare -f sup_pid)"'
      sup=$(sup_pid); [ -n "$sup" ] || exit 1
      p=$(pgrep -P "$sup" -f "^$1/bin/dashboard " | head -1); [ -n "$p" ] || exit 1
      tr "\0" "\n" < "/proc/$p/cmdline" | grep -A1 -x -- --listen | grep -qx "127.0.0.1:$2" || exit 1
      [ "$(curl -sS --max-time 5 -o /dev/null -w "%{http_code}" "http://127.0.0.1:$2/healthz")" = 200 ] || exit 1
      [ "$(curl -sS --max-time 5 "http://127.0.0.1:$2/healthz")" = ok ]' _ "${NATIVE_WORK}" "$port"
  if [ "${_check_ok}" != 1 ]; then
    # The other checks would all fail on the same cause. Why it is not there
    # is in the supervisor's UP banner ("dashboard: ...") and in these logs.
    printf 'no dashboard server on 127.0.0.1:%s; see the "dashboard:" line of the supervisor'"'"'s UP banner, %s/dashboard.log and %s (is %s/dashboard built? run: %s build)\n' \
      "$port" "${CONTROL_PLANE_LOG_DIR}" "$genlog" "$BIN" "$0" >&2
    return 0
  fi

  sup="$(sup_pid || true)"
  if [ -n "$sup" ] && [ -f "/proc/${sup}/fd/2" ] && [ -r "/proc/${sup}/fd/2" ]; then suplog="/proc/${sup}/fd/2"; fi
  if [ -n "$suplog" ]; then
    # The last banner line: a file appended to across boots holds older ones.
    # With the public listener on (as in the harness) it reads
    # "... (loopback; port forward) and https://<domain>/ (password) ...".
    if [ "${CONTROL_PLANE_DASHBOARD_PUBLIC:-true}" = true ]; then
      check "supervisor's UP banner reports the dashboard at http://127.0.0.1:${port} and its public URL https://${RAILWAY_PUBLIC_DOMAIN:-}/ (password) (the last 'dashboard:' banner line on its stderr)" bash -c '
        l=$(grep -aE "\[control-plane\] +dashboard: " "$1" | tail -n 1); [ -n "$l" ] || exit 1
        printf "%s\n" "$l" | grep -qE " dashboard: +http://127\.0\.0\.1:$2 \(loopback;" || exit 1
        printf "%s\n" "$l" | grep -qF "and https://$3/ (password)"' _ "$suplog" "$port" "${RAILWAY_PUBLIC_DOMAIN:-}"
    else
      check "supervisor's UP banner reports the dashboard at http://127.0.0.1:${port}, loopback only (the last 'dashboard:' banner line on its stderr)" bash -c '
        l=$(grep -aE "\[control-plane\] +dashboard: " "$1" | tail -n 1); [ -n "$l" ] || exit 1
        printf "%s\n" "$l" | grep -qE " dashboard: +http://127\.0\.0\.1:$2 \(loopback only"' _ "$suplog" "$port"
    fi
  else
    printf 'SKIP  supervisor log lines about the dashboard: the UP banner naming http://127.0.0.1:%s, the WARNING after the server is killed, the doubled restart delay after it is killed again and the WARNING after the generator is killed (the supervisor'"'"'s stderr is not a regular file verify can read; start the plane with: %s up >FILE 2>&1)\n' "$port" "$0"
  fi

  dash="$(mktemp -d "${NATIVE_WORK}/dashboard-endpoint.XXXXXX")" || dash=""
  if [ -z "$dash" ]; then
    printf 'FAIL  the dashboard endpoint could not be checked: no scratch directory could be made under %s\n' "$NATIVE_WORK"; fails=$((fails+1))
    return 0
  fi
  # A few intervals: the generator must have run since NS got its Workloads,
  # and one run reads the plane and every target namespace. 60 s at least.
  [[ "$interval" =~ ^[0-9]+$ ]] || interval=10
  page_wait=$(( interval * 6 )); [ "$page_wait" -ge 60 ] || page_wait=60
  # As in section 6 of workload_probe: data-* attributes and plain text only.
  check "GET ${url}/ returns 200 text/html with the generated page showing namespace ${ns} (data-namespace, from the generator's run over all namespaces; awaited up to ${page_wait} s) and the headers Content-Security-Policy (default-src 'none'), Cache-Control: no-store and X-Frame-Options: DENY" \
    wait_until "$page_wait" bash -c '
      code=$(curl -sS --max-time 5 -D "$3/page.headers" -o "$3/page.body" -w "%{http_code}" "$1/") || exit 1
      [ "$code" = 200 ] || exit 1
      grep -qF "data-namespace=\"$2\"" "$3/page.body" || exit 1
      h=$(tr -d "\r" < "$3/page.headers")
      printf "%s\n" "$h" | grep -qiE "^content-type: text/html" || exit 1
      printf "%s\n" "$h" | grep -qix "cache-control: no-store" || exit 1
      printf "%s\n" "$h" | grep -qix "x-frame-options: DENY" || exit 1
      printf "%s\n" "$h" | grep -qiE "^content-security-policy: .*default-src .none."' _ "$url" "$ns" "$dash"
  # Each refusal by its status, and none of them with the page for a body
  # (the page is there by now, so a handler that served it anyway would show).
  # --path-as-is keeps curl from resolving the dot segments itself.
  check "the dashboard answers a foreign Host header (example.invalid) with 421, a POST with 405, and the paths /index.html and /../etc/passwd (sent as is) with 404, none of them with page content" bash -c '
    req() {   # req WANT curl-arguments...: the status is WANT and the body carries no page marker
      local want="$1" code; shift
      code=$(curl -sS --max-time 5 -o "$tmp/refusal.body" -w "%{http_code}" "$@") || return 1
      [ "$code" = "$want" ] || { echo "got $code, want $want: $*" >&2; return 1; }
      ! grep -qE "data-(namespace|cluster|workload|pod)=" "$tmp/refusal.body"
    }
    tmp="$2"
    req 421 -H "Host: example.invalid" "$1/" || exit 1
    req 405 -X POST "$1/" || exit 1
    req 404 "$1/index.html" || exit 1
    req 404 --path-as-is "$1/../etc/passwd"' _ "$url" "$dash"
  # Every listening socket on the port, whoever holds it: exactly 127.0.0.1.
  # ss prints an all-interfaces bind as 0.0.0.0, [::] or *; netstat (what the
  # other listener checks use) is the fallback on a host without ss. Neither
  # tool, or no listener, is a FAIL.
  check "the dashboard port ${port} is bound to 127.0.0.1 and to no other address (ss -ltn, netstat -ltn without ss: no 0.0.0.0, [::] or * listener on that port)" bash -c '
    l=$({ ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null; } | awk "{print \$4}" | grep -E "[:.]$1\$")
    [ -n "$l" ] || exit 1
    ! printf "%s\n" "$l" | grep -qvxF "127.0.0.1:$1"' _ "$port"
  # The binary's own refusal, which is what keeps a wrong setting in the image
  # from publishing the page: status 2 is its "refused configuration" exit, and
  # it comes before any listen, so the port does not have to be free; a server
  # that did start would run into the 5 s timeout (status 124).
  # +2, not +1: +1 is CONTROL_PLANE_DASHBOARD_PUBLIC_PORT in the harness, where the public
  # listener holds it.
  port2=$(( port < 65534 ? port + 2 : port - 2 ))
  check "\$BIN/dashboard run by hand with --listen 0.0.0.0:${port2} refuses to start: exit status 2 and 'refusing to start' on stderr, well inside 5 s" bash -c '
    out=$(timeout 5 "$1" --listen "0.0.0.0:$2" --file "$3" 2>&1); rc=$?
    [ "$rc" -eq 2 ] && printf "%s\n" "$out" | grep -q "refusing to start"' _ "$BIN/dashboard" "$port2" "$dash/page.body"
  check "the served page file (run/dashboard/index.html under CONTROL_PLANE_HOME) has mode 600 in a directory of mode 700" bash -c \
    '[ "$(stat -c %a "$1")" = 600 ] && [ "$(stat -c %a "${1%/*}")" = 700 ]' _ "$page"
  # The generator reads Secrets that hold kubeconfigs (here the plane's own
  # admin one, through ProviderConfig local and the harness's Role
  # local-dashboard-reader of section 6) on every run, for every namespace,
  # as the read-only dashboard-reader identity.
  check "the generator log (dashboard-generator.log) holds at least one timestamped summary line of hack/admin-dashboard.sh for the served page, and neither the log nor the page as served holds kubeconfig material (client-key-data, client-certificate-data, 'BEGIN ', 'token:')" bash -c '
    grep -E "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z admin dashboard: " "$1" | grep -qF "admin dashboard: $2 (" || exit 1
    [ -s "$3" ] || exit 1
    ! grep -qE "$4" "$1" "$3"' _ "$genlog" "$page" "$dash/page.body" "$marks"

  # The public listener (CONTROL_PLANE_DASHBOARD_PUBLIC=true in the harness):
  # CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:CONTROL_PLANE_DASHBOARD_PUBLIC_PORT, the Host header checked against
  # RAILWAY_PUBLIC_DOMAIN, /healthz without auth, everything else behind Basic
  # auth for user admin. The password is the harness's per-run value; it is written to
  # a mode 600 file under $dash and never appears on a command line (curl takes
  # its credentials on stdin via -K -, and the file is the pattern file for
  # the grep that must not find it).
  local pubport="${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT:-18097}" pubbind="${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND:-127.0.0.1}"
  local pubhost="${RAILWAY_PUBLIC_DOMAIN:-}"
  local puburl="http://127.0.0.1:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT:-18097}"
  local pubpass="${page%/*}/dashboard.password" pubpwfile="${dash}/public.password" pubdash=0
  if [ "${CONTROL_PLANE_DASHBOARD_PUBLIC:-true}" = true ] && [ -n "${CONTROL_PLANE_DASHBOARD_PASSWORD:-}" ] && [ -n "${pubhost}" ]; then
    if ( umask 077; printf '%s' "${CONTROL_PLANE_DASHBOARD_PASSWORD}" > "${pubpwfile}" ); then pubdash=1; fi
  fi
  if [ "${pubdash}" = 1 ]; then
    check "the dashboard's public listener is bound on ${pubbind}:${pubport} and nowhere else on that port (ss -ltn, netstat -ltn without ss)" bash -c '
      l=$({ ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null; } | awk "{print \$4}" | grep -E "[:.]$1\$") || exit 1
      [ "$l" = "$2:$1" ]' _ "$pubport" "$pubbind"
    check "GET /healthz on the public listener with Host ${pubhost} answers 200 'ok' without a password" bash -c '
      [ "$(curl -sS --max-time 5 -H "Host: $1" -o /dev/null -w "%{http_code}" "$2/healthz")" = 200 ] || exit 1
      [ "$(curl -sS --max-time 5 -H "Host: $1" "$2/healthz")" = ok ]' _ "$pubhost" "$puburl"
    check "the dashboard's public listener refuses a foreign Host (example.invalid gets 421 on / and /healthz: the Host check comes first)" bash -c '
      [ "$(curl -sS --max-time 5 -H "Host: example.invalid" -o /dev/null -w "%{http_code}" "$1/")" = 421 ] || exit 1
      [ "$(curl -sS --max-time 5 -H "Host: example.invalid" -o /dev/null -w "%{http_code}" "$1/healthz")" = 421 ]' _ "$puburl"
    check "GET / on the public listener without credentials answers 401 with WWW-Authenticate: Basic realm=\"admin dashboard\", and a wrong password answers the same 401 with the same body" bash -c '
      d=$(mktemp -d)
      b=$(curl -sS --max-time 5 -D "$d/h1" -o "$d/b1" -w "%{http_code}" -H "Host: $1" "$2/") || exit 1
      [ "$b" = 401 ] || exit 1
      grep -qiE "^WWW-Authenticate: Basic realm=\"admin dashboard\"" "$d/h1" || exit 1
      printf "user = \"admin:not-the-password\"\n" | curl -sS --max-time 5 -K - -D "$d/h2" -o "$d/b2" -w "%{http_code}" -H "Host: $1" "$2/" > "$d/c2" || exit 1
      [ "$(cat "$d/c2")" = 401 ] || exit 1
      cmp -s "$d/b1" "$d/b2" || exit 1
      grep -qiE "^WWW-Authenticate: Basic" "$d/h2"; rc=$?
      rm -rf "$d"; exit $rc' _ "$pubhost" "$puburl"
    check "with user admin and the password the public listener serves the page: 200 text/html, namespace ${ns} in the body, the CSP and Strict-Transport-Security headers" bash -c '
      d=$(mktemp -d)
      printf "user = \"admin:%s\"\n" "$(cat "$3")" | curl -sS --max-time 5 -K - -D "$d/h" -o "$d/b" -w "%{http_code}" -H "Host: $1" "$2/" > "$d/c" || exit 1
      [ "$(cat "$d/c")" = 200 ] || exit 1
      grep -qF "data-namespace=\"$4\"" "$d/b" || exit 1
      h=$(tr -d "\r" < "$d/h")
      printf "%s\n" "$h" | grep -qiE "^content-type: text/html" || exit 1
      printf "%s\n" "$h" | grep -qiE "^content-security-policy: .*default-src .none." || exit 1
      printf "%s\n" "$h" | grep -qx "Strict-Transport-Security: max-age=31536000"; rc=$?
      rm -rf "$d"; exit $rc' _ "$pubhost" "$puburl" "$pubpwfile" "$ns"
    check "the password never reaches a command line (the server's argv carries --password-file and its path, not the value), no component's environment holds CONTROL_PLANE_DASHBOARD_PASSWORD, and ${pubpass} has mode 600" bash -c "$(declare -f sup_pid)"'
      sup=$(sup_pid); [ -n "$sup" ] || exit 1
      p=$(pgrep -P "$sup" -f "^$1/bin/dashboard " | head -1); [ -n "$p" ] || exit 1
      c=$(tr "\0" "\n" < "/proc/$p/cmdline")
      printf "%s\n" "$c" | grep -qx -- --password-file || exit 1
      printf "%s\n" "$c" | grep -qF "$2" || exit 1
      printf "%s\n" "$c" | grep -qF -f "$3" && exit 1
      [ "$(stat -c %a "$2" 2>/dev/null)" = 600 ] || exit 1
      for q in $(pgrep -f "^$1/bin/") $(pgrep -P "$sup" -f dashboard-generator); do
        [ -r "/proc/$q/environ" ] || continue
        tr "\0" "\n" < "/proc/$q/environ" | grep -q "^CONTROL_PLANE_DASHBOARD_PASSWORD=" && exit 1
      done
      exit 0' _ "${NATIVE_WORK}" "$pubpass" "$pubpwfile"
    # Last among the public checks. The client key is the last X-Forwarded-For
    # value (the one Railway's edge appends; nothing is in front of the
    # listener here, so it is the one curl sends), a made-up address that
    # differs per run, so every other check (keyed on 127.0.0.1) is unaffected
    # and a second verify soon after does not start inside a lockout (the kill
    # checks that follow restart the server, which also empties the in-memory
    # table).
    local pubxff="203.0.113.$(( RANDOM % 254 + 1 ))"
    check "ten password failures from one client (X-Forwarded-For ${pubxff}) answer 401, then that client gets 429 for a wrong password and for the right one alike, while the right password from 127.0.0.1 and /healthz still answer 200" bash -c '
      code() { curl -sS --max-time 5 -K - -o /dev/null -w "%{http_code}" -H "Host: $1" -H "X-Forwarded-For: $5" "$2/"; }
      for i in 1 2 3 4 5 6 7 8 9 10; do
        [ "$(printf "user = \"admin:wrong-%s\"\n" "$i" | code "$@")" = 401 ] || exit 1
      done
      [ "$(printf "user = \"admin:wrong-11\"\n" | code "$@")" = 429 ] || exit 1
      [ "$(curl -sS --max-time 5 -H "Host: $1" -o /dev/null -w "%{http_code}" "$2/healthz")" = 200 ] || exit 1
      [ "$(printf "user = \"admin:%s\"\n" "$(cat "$4")" | code "$@")" = 429 ] || exit 1
      [ "$(printf "user = \"admin:%s\"\n" "$(cat "$4")" | curl -sS --max-time 5 -K - -o /dev/null -w "%{http_code}" -H "Host: $1" "$2/")" = 200 ]' _ "$pubhost" "$puburl" "$dash" "$pubpwfile" "$pubxff"
  else
    printf 'SKIP  the dashboard public listener (CONTROL_PLANE_DASHBOARD_PUBLIC, RAILWAY_PUBLIC_DOMAIN and CONTROL_PLANE_DASHBOARD_PASSWORD must all be set for verify to exercise it; the harness sets them)\n'
  fi

  # From here on: the restart path. First the server's death must cost the
  # dashboard and nothing else. The pid is the supervisor's own child running
  # $BIN/dashboard, never a pattern kill. SIGKILL, so it is a death and not a
  # clean stop. The supervise loop ticks every 5 s, so 12 s later it has seen
  # the death at least once: a teardown would have taken the supervisor's pid
  # or, first of the real components (they stop in reverse start order),
  # provider-helm. "Gone" is the killed pid; with the harness's 2 s restart
  # delay its successor is usually there already.
  dpid="$(dashboard_server_pid "$sup")"
  check "killing the dashboard server (SIGKILL to the supervisor's child running \$BIN/dashboard) leaves the plane up 12 s later: the server is gone, the supervisor and provider-helm are the same processes as before and the API server answers /readyz (the restart is the next check)" bash -c "$(declare -f sup_pid)"'
    [ -n "$2" ] && [ -n "$3" ] && [ "$(sup_pid)" = "$3" ] || exit 1
    helm=$(pgrep -f "^$1/bin/provider-helm " | head -1); [ -n "$helm" ] || exit 1
    kill -KILL "$2" || exit 1
    sleep 12
    ! kill -0 "$2" 2>/dev/null || { echo "pid $2 still there" >&2; exit 1; }
    [ "$(sup_pid)" = "$3" ] || { echo "supervisor $3 gone" >&2; exit 1; }
    [ "$(pgrep -f "^$1/bin/provider-helm " | head -1)" = "$helm" ] || { echo "provider-helm $helm gone" >&2; exit 1; }
    "$4" --kubeconfig "$5" get --raw=/readyz >/dev/null' _ "${NATIVE_WORK}" "$dpid" "$sup" "$BIN/kubectl" "$KC"
  if [ -n "$suplog" ]; then
    check "supervisor logged the WARNING that dashboard (the killed pid) exited, that only the admin dashboard is affected and that the control plane keeps running (within 20 s of the kill check)" \
      wait_until 20 grep -qaE "WARNING: dashboard \(pid ${dpid:-none}\) exited with status [0-9]+ after [0-9]+s\. Only the admin dashboard is affected; the control plane keeps running" "$suplog"
  fi

  # The restart of the killed server: a new child of the supervisor, in the
  # same slot, answering on the same port.
  budget="$(dashboard_restart_budget "$suplog" dashboard "$dpid")"
  check "the supervisor restarts the killed dashboard server: another child running \$BIN/dashboard (not the killed pid) answers /healthz with 200 'ok' (awaited up to 40 s, or the restart delay the supervisor logged plus 20 s when that is longer, 300 s at most)" \
    wait_until "$budget" dashboard_server_back "$sup" "$dpid" "$port"
  [ "${_check_ok}" = 1 ] || printf 'the dashboard server did not come back within %s s; the delay is in the supervisor'"'"'s "WARNING: dashboard (pid %s) exited" line and doubles with every death within ten minutes of a start (CONTROL_PLANE_DASHBOARD_RESTART_DELAY=%s at first): %s down, then up, resets it\n' \
    "$budget" "${dpid:-?}" "${CONTROL_PLANE_DASHBOARD_RESTART_DELAY}" "$0" >&2
  # Again, at once: a death seconds after a start, which is the case the
  # back-off is for (the second delay is twice the first), and the plane must
  # not care this time either.
  dpid2="$(dashboard_server_pid "$sup")"
  [ "$dpid2" != "$dpid" ] || dpid2=""
  check "killing the restarted dashboard server a second time (SIGKILL, by pid) brings a third one back on /healthz with 200 'ok' (same wait, the delay has doubled), with the supervisor the same process and the API server answering /readyz after it" \
    dashboard_server_killed_again "$sup" "$dpid2" "$port" "$suplog" "$BIN/kubectl" "$KC"
  if [ -n "$suplog" ]; then
    d1="$(dashboard_restart_delay "$suplog" dashboard "$dpid")"
    d2="$(dashboard_restart_delay "$suplog" dashboard "$dpid2")"
    check "supervisor logged the WARNING for the second killed server with a restart delay twice the first one's (3600 s at most) and the hint that CONTROL_PLANE_DASHBOARD=false turns the dashboard off" bash -c '
      [[ "$1" =~ ^[0-9]+$ ]] && [[ "$2" =~ ^[0-9]+$ ]] || exit 1
      want=$(( $1 * 2 )); [ "$want" -le 3600 ] || want=3600
      [ "$2" -eq "$want" ] || exit 1
      grep -qaE "WARNING: dashboard \(pid $3\) exited with status [0-9]+ after [0-9]+s\. .* Restarting it in $2s; .*\(CONTROL_PLANE_DASHBOARD=false turns the dashboard off\)" "$4"' \
      _ "$d1" "$d2" "${dpid2:-none}" "$suplog"
  fi

  # The generator. Its environment first, on the process as the supervisor
  # started it: env -i with an allow-list, so nothing of the supervisor's
  # environment (which can hold the admin token and whatever the platform
  # injected) reaches the script, kubectl or jq. Names only, here and in the
  # message below: no value leaves dashboard_env_names.
  gpid="$(dashboard_generator_pid "$sup")"
  genv="$(dashboard_env_names "${gpid:-0}")"
  check "the dashboard generator (the supervisor's child, found by its arguments) was started with an environment of PATH, HOME and KUBECTL and nothing outside the allow-list (those three, XDG_RUNTIME_DIR, ADMIN_DASHBOARD_REQUEST_TIMEOUT, GOMEMLIMIT), read as names from /proc/<pid>/environ" \
    dashboard_env_ok "$genv"
  [ "${_check_ok}" = 1 ] || printf 'dashboard generator pid %s, environment variable names: %s\n' "${gpid:-not found}" "$(printf '%s' "$genv" | tr '\n' ' ')" >&2
  # SIGKILL to the generator's bash: its TERM trap does not run, so the sleep
  # or the run in flight (timeout, the script, kubectl, jq) is orphaned in the
  # generator's session, and the supervisor has to clear that before it starts
  # the next one (dashboard_sweep). The kill is timed to the start of a run or
  # of a sleep, and the session is read once, when the next generator is first
  # seen: dashboard_generator_killed says why. The sweep lines the log holds
  # already are counted first, for the log check below.
  gwork="$(dashboard_generator_workdir "${gpid:-0}")"
  gen_wait=$(( interval + 15 ))
  [ -z "$suplog" ] || swept_before="$(dashboard_sweep_lines "$suplog")"
  check "killing the dashboard generator right after it started a new run or sleep (SIGKILL to the supervisor's child, by pid; the start is awaited up to ${gen_wait} s, after that the run or sleep it has is taken, and which of the two it is is not asserted) makes the supervisor start another one (not the killed pid) and, at the moment the replacement is first seen, no process is left in the killed generator's session (the replacement is awaited up to 40 s, or the restart delay the supervisor logged plus 20 s when that is longer, 300 s at most)" \
    dashboard_generator_killed "$sup" "$gpid" "$suplog" "$interval"
  if [ "${_check_ok}" = 1 ]; then
    # Newer than a file made now, with the new generator already running: a
    # run of the killed generator cannot have written it (its session is
    # empty), so the new one did. Its first run may be over already; the next
    # starts one interval later.
    gpid2="$(dashboard_generator_pid "$sup")"
    : >"$dash/restarted"
    page_wait=$(( interval * 3 + 30 ))
    check "the restarted generator rewrites the served page: run/dashboard/index.html is newer than the restart (awaited up to ${page_wait} s) and still has mode 600" \
      wait_until "$page_wait" bash -c '[ "$1" -nt "$2" ] && [ "$(stat -c %a "$1")" = 600 ]' _ "$page" "$dash/restarted"
    # Between two runs: the loop removes them after every run, the supervisor
    # before it starts a generator again. During a run they exist, hence the
    # polling (a run takes seconds, the pause between two is the interval).
    [ -n "$gwork" ] || gwork="$(dashboard_generator_workdir "${gpid2:-0}")"
    check "after a run of the restarted generator no temporary file is left beside the page (.admin-dashboard.*) and no private directory of a run in the generator's work directory (admin-dashboard.*; awaited up to 30 s)" \
      wait_until 30 dashboard_no_leftovers "${page%/*}" "$gwork"
  elif [ -n "${_dash_gen_left}" ]; then
    printf 'the dashboard generator (pid %s, killed with a %s as its child) was replaced, but its session still held pid(s) %swhen the replacement was first seen: the supervisor did not clear it (dashboard_sweep in control-plane.sh; pkill on the host? the session is cleared with it). The checks of the rewritten page and of the leftovers were not run\n' \
      "${gpid:-not found}" "${_dash_gen_child:-?}" "${_dash_gen_left}" >&2
  elif [ -n "$gpid" ] && [ -z "${_dash_gen_child}" ]; then
    printf 'the dashboard generator (pid %s) was not killed: it is not the supervisor'"'"'s child any more, went away while its next run or sleep was awaited (%s s), or had neither a run (timeout) nor a sleep as a child after that wait; see %s. The checks of the rewritten page and of the leftovers were not run\n' \
      "$gpid" "$gen_wait" "$genlog" >&2
  else
    printf 'the dashboard generator (pid %s) was not replaced; see the supervisor'"'"'s "WARNING: dashboard-generator (pid ...) exited" line and %s. The checks of the rewritten page and of the leftovers were not run\n' \
      "${gpid:-not found}" "$genlog" >&2
  fi
  if [ -n "$suplog" ]; then
    # The sweep line is required only when the kill caught a sleep that had
    # just started: that one outlives the supervise tick for certain (it lasts
    # the interval, 10 s or more, and the tick is 5 s), so the sweep found it
    # and says so. A run under timeout can be over before the tick, and so can
    # a child that was not fresh; the line is then not asserted either way.
    swept_need=0; swept_what=""
    if [ "${_dash_gen_fresh}" = 1 ] && [ "${_dash_gen_child}" = sleep ]; then
      swept_need=1
      swept_what=" and, the generator having been killed with a sleep it had just started, a new line that the sweep stopped <n> leftover process(es)"
    fi
    check "supervisor logged the WARNING that dashboard-generator (the killed pid) exited, that only the admin dashboard is affected, the restart delay and the hint that CONTROL_PLANE_DASHBOARD=false turns the dashboard off${swept_what} (within 20 s of the kill check)" \
      wait_until 20 dashboard_generator_logged "$suplog" "${gpid:-none}" "${swept_before:-0}" "$swept_need"
    [ "${_check_ok}" = 1 ] || [ "$swept_need" != 1 ] || printf 'the generator was killed with a fresh sleep as its child, so the supervisor'"'"'s sweep had a process to stop; its log must hold a new line matching "stopped <n> leftover process" (%s such line(s) before the kill)\n' "${swept_before:-0}" >&2
  fi
  rm -rf "$dash"
}

# The one door's messages, read from the supervisor's own manifests
# (cluster/images/control-plane/manifests) rather than repeated here, so a
# reworded message cannot leave the harness checking a stale one.
# one_door_message FILE N: the Nth `message:` value of FILE, unquoted; empty
# when the file or the line is missing (never fails, so it is safe in a bare
# assignment under set -e). one_door_refused refuses an empty WANT and
# one_door_probe fails a check when any of the three is empty.
ONE_DOOR_MANIFESTS="${REPO}/cluster/images/control-plane/manifests"
one_door_message() {
  { sed -n 's/^    message: "\(.*\)"$/\1/p' "$1" 2>/dev/null | sed -n "${2}p"; } || true
}
# The door's (one-door.yaml), the guard's for Secrets and Namespaces, and the
# guard's for KubernetesClusters and Workloads (applier-guard.yaml, in order).
ONE_DOOR_MSG="$(one_door_message "${ONE_DOOR_MANIFESTS}/one-door.yaml" 1)"
ONE_DOOR_GUARD_MSG="$(one_door_message "${ONE_DOOR_MANIFESTS}/applier-guard.yaml" 1)"
ONE_DOOR_PRODUCT_MSG="$(one_door_message "${ONE_DOOR_MANIFESTS}/applier-guard.yaml" 2)"
# The publish allowlist's two (applier-publish.yaml: namespace, then
# variable). The API server returns each validation's messageExpression, which
# names the target, the namespace and the variable; the static message is
# its fallback. Both end with the same "; see the target's spec...." tail,
# which is what the checks read from the manifest (ONE_DOOR_PUBLISH_NS_TAIL,
# ONE_DOOR_PUBLISH_VAR_TAIL; one_door_publish_probe asserts that each
# messageExpression ends with it too).
ONE_DOOR_PUBLISH_NS_MSG="$(one_door_message "${ONE_DOOR_MANIFESTS}/applier-publish.yaml" 1)"
ONE_DOOR_PUBLISH_VAR_MSG="$(one_door_message "${ONE_DOOR_MANIFESTS}/applier-publish.yaml" 2)"
ONE_DOOR_PUBLISH_NS_TAIL=""; [ -z "${ONE_DOOR_PUBLISH_NS_MSG}" ] || ONE_DOOR_PUBLISH_NS_TAIL="${ONE_DOOR_PUBLISH_NS_MSG##*; }"
ONE_DOOR_PUBLISH_VAR_TAIL=""; [ -z "${ONE_DOOR_PUBLISH_VAR_MSG}" ] || ONE_DOOR_PUBLISH_VAR_TAIL="${ONE_DOOR_PUBLISH_VAR_MSG##*; }"

# one_door_refused WANT CMD...: CMD fails and its stderr holds WANT, so a
# refusal for any other reason (a dead API server, an invalid spec, RBAC) does
# not pass as the door's or the guard's. An empty WANT never passes.
one_door_refused() {
  local want="$1" err; shift
  [ -n "$want" ] || return 1
  err="$("$@" 2>&1 >/dev/null)" && return 1
  printf '%s' "$err" | grep -qF -- "$want"
}

# one_door_forbidden CMD...: CMD fails with kubectl's "(Forbidden)", the RBAC
# refusal, rather than any other error.
one_door_forbidden() { one_door_refused '(Forbidden)' "$@"; }

# one_door_manifests DIR [NS]: write the probe's two XRs into DIR, in namespace
# NS (default probe-one-door). workload-NAME.yaml is a Workload of the
# manifests preset with one ConfigMap, aimed at ProviderConfig
# probe-one-door-none, which does not exist: Crossplane composes the Objects,
# provider-kubernetes cannot connect, and nothing is applied anywhere (only
# admission is under test). cluster.yaml is the KubernetesCluster shape of
# hack/fixtures/kubernetescluster/xr.yaml; it is only ever sent with
# --dry-run=server.
one_door_manifests() {
  local n ns="${2:-probe-one-door}"
  for n in probe-one-door probe-one-door-ns; do
    printf 'apiVersion: platform.railway.crossplane.io/v1alpha1\nkind: Workload\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  clusterRef:\n    name: probe-one-door-none\n  preset: manifests\n  targetNamespace: probe-one-door-target\n  manifests:\n    items:\n    - apiVersion: v1\n      kind: ConfigMap\n      metadata:\n        name: probe-one-door-cm\n      data:\n        hello: world\n' "$n" "$ns" >"$1/workload-${n}.yaml" || return 1
  done
  printf 'apiVersion: platform.railway.crossplane.io/v1alpha1\nkind: KubernetesCluster\nmetadata:\n  name: probe-one-door\n  namespace: %s\nspec:\n  provider: digitalocean\n  region: sfo3\n  nodeSize: s-1vcpu-2gb\n  nodeCount: 1\n  connectionSecretName: probe-one-door-kubeconfig\n' "$ns" >"$1/cluster.yaml"
}

# one_door_ns_gone: namespace probe-one-door is gone within 120 s; when it is
# not (or is left Terminating by an earlier run), whatever holds it is removed
# with the internal identity (Workloads deleted, finalizers stripped by
# workload_ns_unstick). Harness only: nothing real is behind the probe's
# objects. Runs inside verify (it reads KC).
one_door_ns_gone() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") ns=probe-one-door
  "${k[@]}" get ns "$ns" >/dev/null 2>&1 || return 0
  "${k[@]}" delete ns "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  wait_until 120 bash -c '! "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1' _ "$BIN/kubectl" "$KC" "$ns" && return 0
  "${k[@]}" -n "$ns" delete workloads.platform.railway.crossplane.io --all --wait=false >/dev/null 2>&1 || true
  workload_ns_unstick "$ns"
}

# The guard on an existing object: one_door_probe creates Workload
# probe-one-door-guard in crossplane-system with the internal identity (as one
# left from before the guard, or created with the door off, would be). It aims
# at the probe's missing ProviderConfig, so nothing is applied anywhere.
# ONE_DOOR_GUARD_KINDS: what Crossplane may compose for it, selected by the
# label crossplane.io/composite=probe-one-door-guard.
ONE_DOOR_GUARD_KINDS=object.kubernetes.m.crossplane.io,release.helm.m.crossplane.io,variables.railway.m.crossplane.io,providerconfig.kubernetes.m.crossplane.io,providerconfig.helm.m.crossplane.io,secret

# one_door_guard_clear: the internal identity reads neither Workload
# probe-one-door-guard nor anything composed for it in crossplane-system. An
# API server that does not answer fails, so it cannot pass as clear.
one_door_guard_clear() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") out
  out="$("${k[@]}" -n crossplane-system get workloads.platform.railway.crossplane.io/probe-one-door-guard --ignore-not-found -o name)" || return 1
  [ -z "$out" ] || return 1
  out="$("${k[@]}" -n crossplane-system get "${ONE_DOOR_GUARD_KINDS}" -l crossplane.io/composite=probe-one-door-guard -o name)" || return 1
  [ -z "$out" ]
}

# one_door_guard_gone: Workload probe-one-door-guard and what was composed for
# it are gone from crossplane-system: deleted with the internal identity, given
# 60 s, then their finalizers stripped with it and another 60 s. Harness only:
# nothing real is behind the probe's objects. Runs inside verify (it reads KC).
one_door_guard_gone() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") c sel=crossplane.io/composite=probe-one-door-guard
  one_door_guard_clear && return 0
  "${k[@]}" -n crossplane-system delete workloads.platform.railway.crossplane.io probe-one-door-guard --ignore-not-found --wait=false >/dev/null 2>&1 || true
  "${k[@]}" -n crossplane-system delete "${ONE_DOOR_GUARD_KINDS}" -l "$sel" --wait=false >/dev/null 2>&1 || true
  wait_until 60 one_door_guard_clear && return 0
  for c in $("${k[@]}" -n crossplane-system get workloads.platform.railway.crossplane.io/probe-one-door-guard --ignore-not-found -o name 2>/dev/null) \
           $("${k[@]}" -n crossplane-system get "${ONE_DOOR_GUARD_KINDS}" -l "$sel" -o name 2>/dev/null); do
    "${k[@]}" -n crossplane-system patch "$c" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  wait_until 60 one_door_guard_clear
}

# one_door_probe: the one door (control-plane.sh step 2a, one_door_apply). The
# admission policy control-plane-one-door lets only the applier identity
# (kubeconfig-applier, Group control-plane:appliers), the internal identity
# (control-plane-internal) and kube-controller-manager change KubernetesClusters
# and Workloads; the policy control-plane-applier-guard keeps the applier's
# Secret and Namespace writes out of the plane's own and the system
# namespaces; the applier's Secrets are write-only. In a throwaway namespace
# probe-one-door, created and torn down with the internal identity:
#   a. the door's and the guard's messages were read from the manifests, both
#      policies and bindings and the applier RBAC exist, and the last
#      "one door:" line of the supervisor's UP banner says "enforced" (one SKIP
#      line when its stderr is not a file verify can read);
#   b. the exported admin (kubeconfig-external, system:masters) and, when it
#      exists, the bearer-token kubeconfig are refused a server-side dry-run
#      create of a Workload and of a KubernetesCluster with the door's message,
#      while an admin ConfigMap dry-run in the same namespace is accepted (the
#      door is narrow);
#   c. the applier creates a real Workload; the admin is refused a label patch
#      (the label is not there afterwards) and a dry-run delete of it; the
#      applier patches a label onto it; a dry-run create of a KubernetesCluster
#      as the applier is accepted; and the documented limit is pinned: the
#      admin impersonating the applier's Group passes the door;
#   d. the applier creates a Secret but cannot get it (Forbidden), is refused
#      a Secret in crossplane-system, the deletion of crossplane-system and a
#      label on namespace default by the guard's message, and a Workload or a
#      KubernetesCluster in crossplane-system by the guard's product message;
#      on a real Workload the internal identity created in crossplane-system
#      (one_door_guard_gone removes it on every path), the applier's label (a
#      real UPDATE) is refused with the product message and its delete is
#      allowed, the Workload gone within 60 s; it may read RailwayPublishTargets but not patch, create or delete them,
#      and cannot create ClusterRoles or delete ValidatingAdmissionPolicies;
#   e. the internal identity patches a label onto the Workload, the admin's
#      write of its status subresource is accepted (the door matches the main
#      resource only), the applier's delete is accepted and the Workload is
#      gone within 60 s (Crossplane removed its finalizer as the internal
#      identity), and deleting the namespace removes a second Workload the
#      applier left in it (the namespace controller, as
#      system:kube-controller-manager);
#   f. the namespace is gone.
# With the Railway proxy simulated (railway_sim, set in verify) the exported
# kubeconfigs point at a hostname that does not resolve here, so their
# requests are sent to the loopback API server instead (--server; the serving
# certificate names 127.0.0.1). The recovery switch CONTROL_PLANE_ONE_DOOR=false
# and the degraded states are one_door_states_probe's, which runs next.
# Runs inside verify (it uses `check`, `checked`, `fails`, KC and railway_sim).
one_door_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") ns=probe-one-door
  local xrk=workloads.platform.railway.crossplane.io kck=kubernetesclusters.platform.railway.crossplane.io
  local vap=validatingadmissionpolicies.admissionregistration.k8s.io vapb=validatingadmissionpolicybindings.admissionregistration.k8s.io
  local w=probe-one-door w2=probe-one-door-ns gw=probe-one-door-guard label=one-door-probe
  local srv=() kx ka kt tok="${HOME_DIR}/kubeconfig-external-token" tmp sup suplog=""
  if [ -n "${railway_sim:-}" ]; then srv=(--server "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}"); fi
  kx=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-external" ${srv[@]+"${srv[@]}"})
  ka=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"})
  kt=("$BIN/kubectl" --kubeconfig "$tok" ${srv[@]+"${srv[@]}"})

  # a. The messages the checks look for, and the objects the supervisor
  # applied, and its banner.
  checked "one door: the door's message (one-door.yaml) and the guard's two messages (applier-guard.yaml, Secrets and Namespaces, then KubernetesClusters and Workloads) are read from the manifests" bash -c '
    [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ "$2" != "$3" ]' _ "$ONE_DOOR_MSG" "$ONE_DOOR_GUARD_MSG" "$ONE_DOOR_PRODUCT_MSG" || return 0
  checked "one door: ValidatingAdmissionPolicy and ValidatingAdmissionPolicyBinding control-plane-one-door, control-plane-applier-guard and control-plane-applier-publish exist, with ClusterRole and ClusterRoleBinding control-plane-applier" bash -c '
    "$1" --kubeconfig "$2" get "$3" control-plane-one-door control-plane-applier-guard control-plane-applier-publish >/dev/null || exit 1
    "$1" --kubeconfig "$2" get "$4" control-plane-one-door control-plane-applier-guard control-plane-applier-publish >/dev/null || exit 1
    "$1" --kubeconfig "$2" get clusterrole.rbac.authorization.k8s.io/control-plane-applier clusterrolebinding.rbac.authorization.k8s.io/control-plane-applier >/dev/null' \
    _ "$BIN/kubectl" "$KC" "$vap" "$vapb" || return 0
  sup="$(sup_pid || true)"
  if [ -n "$sup" ] && [ -f "/proc/${sup}/fd/2" ] && [ -r "/proc/${sup}/fd/2" ]; then suplog="/proc/${sup}/fd/2"; fi
  if [ -n "$suplog" ]; then
    check "supervisor's UP banner reports 'one door: enforced' (the last 'one door:' banner line on its stderr) and names kubeconfig-applier" bash -c '
      l=$(grep -aE "\[control-plane\] +one door: " "$1" | tail -n 1); [ -n "$l" ] || exit 1
      printf "%s\n" "$l" | grep -qE " one door: enforced$" || exit 1
      grep -aE "\[control-plane\] +kubeconfig \(applier\): +$2 " "$1" >/dev/null' _ "$suplog" "${HOME_DIR}/kubeconfig-applier"
  else
    printf 'SKIP  supervisor UP banner line "one door: enforced" (the supervisor'"'"'s stderr is not a regular file verify can read; start the plane with: %s up >FILE 2>&1)\n' "$0"
  fi
  checked "one door: the XRDs ${xrk} and ${kck} are Established" bash -c '
    "$1" --kubeconfig "$2" wait --for=condition=Established --timeout=60s \
      "compositeresourcedefinition.apiextensions.crossplane.io/$3" "compositeresourcedefinition.apiextensions.crossplane.io/$4"' \
    _ "$BIN/kubectl" "$KC" "$xrk" "$kck" || return 0

  # Setup: a fresh namespace (a leftover from an interrupted run removed
  # first), and the probe's manifests in a scratch directory.
  one_door_ns_gone \
    || { printf 'FAIL  namespace %s, left by an earlier run, could not be removed before the one-door probe\n' "$ns"; fails=$((fails+1)); return 0; }
  tmp="$(mktemp -d)"
  checked "one door: namespace ${ns} created with the internal identity and the probe manifests written (also a copy in crossplane-system, sent only with --dry-run=server)" bash -c "$(declare -f one_door_manifests)"'
    "$1" --kubeconfig "$2" create ns "$3" >/dev/null && one_door_manifests "$4" && mkdir "$4/cs" && one_door_manifests "$4/cs" crossplane-system' _ "$BIN/kubectl" "$KC" "$ns" "$tmp" \
    || { rm -rf "$tmp"; return 0; }

  # b. The exported admin identities are refused; the door is narrow.
  check "one door: the exported admin (kubeconfig-external, system:masters) is refused a server-side dry-run create of a Workload with the door's message" \
    one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" create --dry-run=server -f "$tmp/workload-${w}.yaml"
  check "one door: the exported admin (kubeconfig-external) is refused a server-side dry-run create of a KubernetesCluster with the door's message" \
    one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" create --dry-run=server -f "$tmp/cluster.yaml"
  if [ -r "$tok" ]; then
    check "one door: the bearer-token admin (kubeconfig-external-token) is refused a server-side dry-run create of a Workload and of a KubernetesCluster with the door's message" bash -c "$(declare -f one_door_refused)"'
      w="$1" c="$2" m="$3"; shift 3
      one_door_refused "$m" "$@" create --dry-run=server -f "$w" && one_door_refused "$m" "$@" create --dry-run=server -f "$c"' \
      _ "$tmp/workload-${w}.yaml" "$tmp/cluster.yaml" "$ONE_DOOR_MSG" "${kt[@]}"
  else
    printf 'SKIP  one door: bearer-token admin refused (no %s: CONTROL_PLANE_ADMIN_TOKEN_ENABLED is not true)\n' "$tok"
  fi
  check "one door: the door is narrow: the exported admin's server-side dry-run create of a ConfigMap in ${ns} is accepted" \
    "${kx[@]}" -n "$ns" create configmap probe-one-door-cm --from-literal=a=b --dry-run=server

  # c. The applier's way in, and the admin's way out on a real object.
  check "one door: the applier (kubeconfig-applier) may create Workloads in ${ns} (kubectl auth can-i)" \
    reader_can_i yes "$BIN/kubectl" "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"} create "$xrk" -n "$ns"
  if checked "one door: the applier creates Workload ${w} in ${ns}" "${ka[@]}" create -f "$tmp/workload-${w}.yaml"; then
    check "one door: the exported admin is refused a label patch of Workload ${w} with the door's message, and the label is not on it afterwards (read with the internal identity)" bash -c "$(declare -f one_door_refused)"'
      m="$1" ns="$2" xrk="$3" w="$4" label="$5" kc="$6"; shift 6
      one_door_refused "$m" "$@" -n "$ns" patch "$xrk" "$w" --type=merge -p "{\"metadata\":{\"labels\":{\"$label\":\"admin\"}}}" || exit 1
      got=$("$1" --kubeconfig "$kc" -n "$ns" get "$xrk" "$w" -o jsonpath="{.metadata.labels.$label}") || exit 1
      [ -z "$got" ]' _ "$ONE_DOOR_MSG" "$ns" "$xrk" "$w" "$label" "$KC" "${kx[@]}"
    check "one door: the exported admin is refused a server-side dry-run delete of Workload ${w} with the door's message" \
      one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" -n "$ns" delete "$xrk" "$w" --dry-run=server
    check "one door: the applier patches label ${label}=applier onto Workload ${w}" bash -c '
      "$1" "${@:6}" -n "$2" patch "$3" "$4" --type=merge -p "{\"metadata\":{\"labels\":{\"$5\":\"applier\"}}}" >/dev/null || exit 1
      [ "$("$1" "${@:6}" -n "$2" get "$3" "$4" -o jsonpath="{.metadata.labels.$5}")" = applier ]' \
      _ "$BIN/kubectl" "$ns" "$xrk" "$w" "$label" "${ka[@]:1}"
    # e (first half). The controllers' identities are not blocked.
    check "one door: the internal identity (control-plane-internal, what Crossplane and the providers use) patches label ${label}=internal onto Workload ${w}" \
      "${k[@]}" -n "$ns" patch "$xrk" "$w" --type=merge -p "{\"metadata\":{\"labels\":{\"${label}\":\"internal\"}}}"
    check "one door: status is not behind the door: the exported admin's merge patch of Workload ${w}'s status subresource (status.targetNamespace, the value the Composition writes) is accepted" \
      "${kx[@]}" -n "$ns" patch "$xrk" "$w" --subresource=status --type=merge -p '{"status":{"targetNamespace":"probe-one-door-target"}}'
    check "one door: the applier deletes Workload ${w} and it is gone within 60 s (Crossplane removed its finalizer through the door as the internal identity)" bash -c '
      "$1" "${@:5}" -n "$2" delete "$3" "$4" --wait=false >/dev/null || exit 1
      for i in $(seq 1 60); do "$1" "${@:5}" -n "$2" get "$3" "$4" >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1' \
      _ "$BIN/kubectl" "$ns" "$xrk" "$w" "${ka[@]:1}"
  fi
  check "one door: the applier's server-side dry-run create of a KubernetesCluster in ${ns} is accepted (nothing is created)" \
    "${ka[@]}" create --dry-run=server -f "$tmp/cluster.yaml"
  # The door's documented limit: an identity allowed to impersonate (the
  # admin is system:masters) can claim the applier's Group, and the door
  # admits on the Group. The door guards against mistakes and stray writes,
  # not against an admin; this pins that behaviour so a change to it is seen.
  check "one door: DOCUMENTED LIMIT, not a defect: the exported admin impersonating the applier's Group (--as=probe --as-group=control-plane:appliers) passes the door on a server-side dry-run create of a Workload in ${ns}" \
    "${kx[@]}" --as=probe --as-group=control-plane:appliers create --dry-run=server -f "$tmp/workload-${w}.yaml"

  # d. Applier RBAC and the guard.
  check "one door: the applier creates Secret probe-one-door-secret in ${ns} without reading it (kubectl create secret)" \
    "${ka[@]}" -n "$ns" create secret generic probe-one-door-secret --from-literal=probe=write-only
  check "one door: the applier's get of Secret probe-one-door-secret in ${ns} is Forbidden (Secrets are write-only for it)" \
    one_door_forbidden "${ka[@]}" -n "$ns" get secret probe-one-door-secret
  check "one door: the applier's server-side dry-run create of a Secret in crossplane-system is refused with the guard's message" \
    one_door_refused "$ONE_DOOR_GUARD_MSG" "${ka[@]}" -n crossplane-system create secret generic probe-one-door-guard --from-literal=probe=refused --dry-run=server
  check "one door: the applier's server-side dry-run delete of namespace crossplane-system is refused with the guard's message" \
    one_door_refused "$ONE_DOOR_GUARD_MSG" "${ka[@]}" delete namespace crossplane-system --dry-run=server
  check "one door: the applier's server-side dry-run label of namespace default (a protected Namespace UPDATE) is refused with the guard's message" \
    one_door_refused "$ONE_DOOR_GUARD_MSG" "${ka[@]}" label namespace default one-door-probe=applier --dry-run=server
  check "one door: the applier's server-side dry-run create of a Workload in crossplane-system is refused with the guard's KubernetesClusters-and-Workloads message" \
    one_door_refused "$ONE_DOOR_PRODUCT_MSG" "${ka[@]}" create --dry-run=server -f "$tmp/cs/workload-${w}.yaml"
  check "one door: the applier's server-side dry-run create of a KubernetesCluster in crossplane-system is refused with the guard's KubernetesClusters-and-Workloads message" \
    one_door_refused "$ONE_DOOR_PRODUCT_MSG" "${ka[@]}" create --dry-run=server -f "$tmp/cs/cluster.yaml"
  # The guard on an object already in crossplane-system, not only on create:
  # an UPDATE is refused, a DELETE is allowed (applier-guard.yaml's header).
  if ! one_door_guard_gone; then
    printf 'FAIL  one door: Workload %s in crossplane-system, left by an earlier run, could not be removed; the existing-object guard checks are skipped\n' "$gw"
    fails=$((fails+1))
  else
    if checked "one door: the internal identity creates Workload ${gw} in crossplane-system (aimed at a ProviderConfig that does not exist, so nothing is applied anywhere)" bash -c '
        sed "s/^  name: probe-one-door\$/  name: $3/" "$4" | "$1" --kubeconfig "$2" create -f - >/dev/null' \
        _ "$BIN/kubectl" "$KC" "$gw" "$tmp/cs/workload-${w}.yaml"; then
      check "one door: the applier's label of the existing Workload ${gw} in crossplane-system (a real UPDATE) is refused with the guard's KubernetesClusters-and-Workloads message, and the label is not on it afterwards (read with the internal identity)" bash -c "$(declare -f one_door_refused)"'
        m="$1" xrk="$2" gw="$3" label="$4" kc="$5"; shift 5
        one_door_refused "$m" "$@" -n crossplane-system label "$xrk" "$gw" "$label=applier" || exit 1
        got=$("$1" --kubeconfig "$kc" -n crossplane-system get "$xrk" "$gw" -o jsonpath="{.metadata.labels.$label}") || exit 1
        [ -z "$got" ]' _ "$ONE_DOOR_PRODUCT_MSG" "$xrk" "$gw" "$label" "$KC" "${ka[@]}"
      check "one door: the applier's delete of the existing Workload ${gw} in crossplane-system is allowed (the guard does not match DELETE) and it is gone within 60 s" bash -c '
        "$1" "${@:4}" -n crossplane-system delete "$2" "$3" --wait=false >/dev/null || exit 1
        for i in $(seq 1 60); do "$1" "${@:4}" -n crossplane-system get "$2" "$3" >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1' \
        _ "$BIN/kubectl" "$xrk" "$gw" "${ka[@]:1}"
    fi
    check "one door: Workload ${gw} and anything composed for it are gone from crossplane-system (with the internal identity's fallback when stuck)" one_door_guard_gone
  fi
  check "one door: the applier may get and list RailwayPublishTargets (kubectl auth can-i) and its cluster-wide list of them succeeds" bash -c "$(declare -f reader_can_i)"'
    r=railwaypublishtargets.platform.railway.crossplane.io
    reader_can_i yes "$1" "$2" "${@:3}" get "$r" && reader_can_i yes "$1" "$2" "${@:3}" list "$r" || exit 1
    "$1" --kubeconfig "$2" "${@:3}" get "$r" >/dev/null' _ "$BIN/kubectl" "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"}
  check "one door: the applier may not patch, create or delete RailwayPublishTargets (kubectl auth can-i answers no; the allowlist is operator-owned)" bash -c "$(declare -f reader_can_i)"'
    r=railwaypublishtargets.platform.railway.crossplane.io
    for v in patch create delete; do reader_can_i no "$1" "$2" "${@:3}" "$v" "$r" || exit 1; done' _ "$BIN/kubectl" "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"}
  check "one door: the applier cannot create ClusterRoles (kubectl auth can-i answers no)" \
    reader_can_i no "$BIN/kubectl" "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"} create clusterroles.rbac.authorization.k8s.io
  check "one door: the applier cannot delete ValidatingAdmissionPolicies (kubectl auth can-i answers no)" \
    reader_can_i no "$BIN/kubectl" "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"} delete "$vap"

  # e (second half) and f. A second Workload, left for the namespace
  # controller: kube-controller-manager deletes it under its own name, which
  # the door admits. Then the namespace must go.
  if checked "one door: the applier creates Workload ${w2} in ${ns}, left for the namespace deletion" "${ka[@]}" create -f "$tmp/workload-${w2}.yaml"; then
    check "one door: deleting namespace ${ns} with the internal identity removes Workload ${w2} and the namespace within 120 s (the namespace controller deletes the Workload as system:kube-controller-manager, which the door admits)" bash -c '
      "$1" --kubeconfig "$2" delete ns "$3" --wait=false >/dev/null || exit 1
      for i in $(seq 1 120); do "$1" --kubeconfig "$2" get ns "$3" >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1' \
      _ "$BIN/kubectl" "$KC" "$ns"
  fi
  rm -rf "$tmp"
  check "one door: namespace ${ns} is gone (with the internal identity's fallback when it was stuck)" one_door_ns_gone
}

# ------------------------------------------------------------------------------
# The applier's publish allowlist (applier-publish.yaml, applied by
# one_door_apply beside the guard): one_door_publish_probe and its helpers.
# The probe's own objects, all created and deleted with the internal identity:
# namespaces probe-publish-a (the one its target allows) and probe-publish-b,
# and RailwayPublishTargets probe-publish-t1 and probe-publish-t2, whose
# serviceId and environmentId are fake but schema-valid UUIDs.
ONE_DOOR_PUBLISH_NS="probe-publish-a probe-publish-b"
ONE_DOOR_PUBLISH_TARGETS="probe-publish-t1 probe-publish-t2"
ONE_DOOR_PUBLISH_WORK=""

# one_door_publish_workload FILE NAME NS TARGET [VARIABLE]: write to FILE a
# Workload NAME in NS with spec.publish.railway.targetRef TARGET and, when
# given, variableName VARIABLE; TARGET - writes the same Workload without
# spec.publish (a plain, non-publishing one). The hermes preset with host and tlsSecretName,
# the shape of hack/fixtures/workload/workload-publish.yaml, because the XRD's
# CEL rule allows spec.publish with nothing else. Aimed at ProviderConfig
# probe-publish-none, which does not exist: one created for real composes
# Objects that provider-kubernetes cannot apply anywhere, so its Ingress never
# reports Ready and the Composition never renders a Railway Variable for it
# (the verdict stays "pending: ingress not ready" or a refusal).
one_door_publish_workload() {
  {
    printf 'apiVersion: platform.railway.crossplane.io/v1alpha1\nkind: Workload\nmetadata:\n  name: %s\n  namespace: %s\nspec:\n  clusterRef:\n    name: probe-publish-none\n  preset: hermes\n  targetNamespace: probe-publish-target\n  hermes:\n    secretRef:\n      name: probe-publish-env\n    host: %s.probe.invalid\n    tlsSecretName: probe-publish-tls\n' "$2" "$3" "$2"
    [ "$4" = - ] && return 0
    printf '  publish:\n    railway:\n      targetRef: {name: %s}\n' "$4"
    [ -z "${5:-}" ] || printf '      variableName: %s\n' "$5"
  } >"$1"
}

# one_door_publish_target NAME HEX [NAMESPACE]: apply, with the internal
# identity, RailwayPublishTarget NAME listing the variable FOO_ENDPOINT and,
# when given, the one namespace NAMESPACE (no spec.allowedNamespaces
# otherwise). Its IDs are fake UUIDs ending in HEX1 and HEX2 (HEX one hex
# digit): they name no Railway service. Case c of one_door_publish_cases adds
# a second variable to one with a merge patch rather than through here.
one_door_publish_target() {
  {
    printf 'apiVersion: platform.railway.crossplane.io/v1alpha1\nkind: RailwayPublishTarget\nmetadata:\n  name: %s\n  labels:\n    app.kubernetes.io/part-of: native-cluster-verify\nspec:\n  serviceId: 00000000-0000-4000-8000-0000000000%s1\n  environmentId: 00000000-0000-4000-8000-0000000000%s2\n  variableNames: [FOO_ENDPOINT]\n' "$1" "$2" "$2"
    [ -z "${3:-}" ] || printf '  allowedNamespaces: [%s]\n' "$3"
  } | "$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig" apply -f - >/dev/null
}

# one_door_publish_refused WANT1 WANT2 CMD...: CMD fails and its stderr holds
# both WANT1 and WANT2 (the part of the message the probe composes, and the
# tail read from the manifest). Empty WANTs never pass.
one_door_publish_refused() {
  local a="$1" b="$2" err; shift 2
  [ -n "$a" ] && [ -n "$b" ] || return 1
  err="$("$@" 2>&1 >/dev/null)" && return 1
  printf '%s' "$err" | grep -qF -- "$a" && printf '%s' "$err" | grep -qF -- "$b"
}

# one_door_publish_clear: the internal identity reads none of the probe's
# namespaces and targets. An API server that does not answer fails.
one_door_publish_clear() {
  local k=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig") out n
  # shellcheck disable=SC2086 # word lists by design
  out="$("${k[@]}" get railwaypublishtargets.platform.railway.crossplane.io ${ONE_DOOR_PUBLISH_TARGETS} --ignore-not-found -o name)" || return 1
  [ -z "$out" ] || return 1
  for n in ${ONE_DOOR_PUBLISH_NS}; do
    out="$("${k[@]}" get ns "$n" --ignore-not-found -o name)" || return 1
    [ -z "$out" ] || return 1
  done
}

# one_door_publish_cleanup: delete the probe's Workloads, targets and
# namespaces with the internal identity and wait up to 120 s for them to go;
# a namespace still there then has its finalizers stripped
# (workload_ns_unstick, another 120 s at most). Harness only: nothing real is
# behind the probe's objects. Runs inside verify (workload_ns_unstick reads
# KC).
one_door_publish_cleanup() {
  local k=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig" --request-timeout=20s) n
  one_door_publish_clear && return 0
  for n in ${ONE_DOOR_PUBLISH_NS}; do
    "${k[@]}" -n "$n" delete workloads.platform.railway.crossplane.io --all --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  # shellcheck disable=SC2086
  "${k[@]}" delete railwaypublishtargets.platform.railway.crossplane.io ${ONE_DOOR_PUBLISH_TARGETS} --ignore-not-found --wait=false >/dev/null 2>&1 || true
  for n in ${ONE_DOOR_PUBLISH_NS}; do
    "${k[@]}" delete ns "$n" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  wait_until 120 one_door_publish_clear && return 0
  for n in ${ONE_DOOR_PUBLISH_NS}; do
    if "${k[@]}" get ns "$n" >/dev/null 2>&1; then workload_ns_unstick "$n" || true; fi
  done
  wait_until 30 one_door_publish_clear
}

# one_door_publish_rescue: the EXIT trap of one_door_publish_probe, so an
# interrupted or aborted verify does not leave the probe's targets or
# namespaces behind. A leftover target narrows only the applier's writes that
# name it in spec.publish.railway.targetRef (the policy is evaluated once per
# target, and an evaluation whose target is not the one named admits); the
# probe's names are its own, so nobody else's publish is refused by one, but
# they are fake-ID targets that do not belong on a plane. Best effort,
# bounded (no waiting on the deletions) and loud.
one_door_publish_rescue() {
  local k=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig" --request-timeout=20s) n
  trap - EXIT INT TERM
  printf '\n=== one door publish probe interrupted: deleting its RailwayPublishTargets (%s) and namespaces (%s)\n' "${ONE_DOOR_PUBLISH_TARGETS}" "${ONE_DOOR_PUBLISH_NS}" >&2
  # shellcheck disable=SC2086
  "${k[@]}" delete railwaypublishtargets.platform.railway.crossplane.io ${ONE_DOOR_PUBLISH_TARGETS} --ignore-not-found --wait=false >/dev/null 2>&1 \
    || printf 'FAIL  could not delete the RailwayPublishTargets %s; delete them with the admin kubeconfig\n' "${ONE_DOOR_PUBLISH_TARGETS}" >&2
  for n in ${ONE_DOOR_PUBLISH_NS}; do
    "${k[@]}" delete ns "$n" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
  [ -z "${ONE_DOOR_PUBLISH_WORK}" ] || rm -rf "${ONE_DOOR_PUBLISH_WORK}" || true
}

# one_door_publish_probe: the applier's publish allowlist, the admission-time
# layer over the Workload Composition's RailwayPublishTarget check. Every
# publishing write is a server-side dry run, except in g, whose real Workload
# aims at a ProviderConfig that does not exist (one_door_publish_workload),
# so nothing reaches Railway. With the probe's targets only:
#   a. with no RailwayPublishTarget at all (parameterNotFoundAction Allow): a
#      plain, non-publishing Workload is admitted for the internal identity
#      and the applier (regression: Deny refused every Workload write, since
#      the API server applies it before matchConditions), and DOCUMENTED GAP,
#      the applier's dry-run create of a publishing Workload is admitted (it
#      falls to the Composition); SKIP when the plane holds other targets;
#   b. target probe-publish-t1 allows namespace probe-publish-a and the
#      variable FOO_ENDPOINT: admitted from a with FOO_ENDPOINT and for a
#      Workload foo without variableName; refused from b (namespace message),
#      with BAR_ENDPOINT, and for foo-two without variableName (derived
#      FOO_TWO_ENDPOINT) (variable message);
#   c. a name with a dash and a digit: Workload a-b1 without variableName is
#      refused while t1 does not list the derived A_B1_ENDPOINT (variable
#      message), and admitted once the internal identity added it to t1's
#      variableNames;
#   d. target probe-publish-t2 has no allowedNamespaces: refused from a and b;
#   e. DOCUMENTED GAP: a targetRef that names no target is admitted while
#      other targets exist (the Composition refuses it);
#   f. the admin is refused by the door, not by this policy, and the internal
#      identity's dry run of a disallowed publish is admitted (applier-only);
#   g. on a real Workload foo in a: its targetRef changed from t1, which
#      allows a, to t2, which does not, is refused; then, with t1 narrowed to
#      drop a: a label-only UPDATE is admitted, a variableName change is
#      refused, the removal of spec.publish is admitted, adding spec.publish
#      back (an UPDATE of a Workload that has none, the policy's
#      !has(oldObject.spec.publish) branch) is refused, and the DELETE is
#      admitted;
#   h. the policy's status.typeChecking.expressionWarnings is empty (an absent
#      field counts as empty);
#   i. the Workloads, targets and namespaces are gone.
# An EXIT trap (one_door_publish_rescue) deletes the targets and namespaces if
# verify is interrupted meanwhile. Runs inside verify (it uses `check`,
# `checked`, `fails`, KC and railway_sim).
one_door_publish_probe() {
  local k=("$BIN/kubectl" --kubeconfig "$KC") xrk=workloads.platform.railway.crossplane.io
  local tgtk=railwaypublishtargets.platform.railway.crossplane.io
  local a=probe-publish-a b=probe-publish-b t1=probe-publish-t1 t2=probe-publish-t2
  local srv=() kx ka tmp
  if [ -n "${railway_sim:-}" ]; then srv=(--server "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}"); fi
  kx=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-external" ${srv[@]+"${srv[@]}"})
  ka=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"})

  checked "one door publish: the allowlist's two messages are read from applier-publish.yaml (namespace, then variable) and each validation's messageExpression ends with the same tail ('${ONE_DOOR_PUBLISH_NS_TAIL}', '${ONE_DOOR_PUBLISH_VAR_TAIL}')" bash -c '
    [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ] || exit 1
    grep -qF "\"; $1\"" "$3" && grep -qF "\"; $2\"" "$3"' \
    _ "${ONE_DOOR_PUBLISH_NS_TAIL}" "${ONE_DOOR_PUBLISH_VAR_TAIL}" "${ONE_DOOR_MANIFESTS}/applier-publish.yaml" || return 0

  trap one_door_publish_rescue EXIT
  trap 'exit 130' INT TERM
  if ! one_door_publish_cleanup; then
    printf 'FAIL  one door publish: the probe'"'"'s targets (%s) or namespaces (%s), left by an earlier run, could not be removed; the publish probe was not run\n' "${ONE_DOOR_PUBLISH_TARGETS}" "${ONE_DOOR_PUBLISH_NS}"
    fails=$((fails+1)); trap - EXIT INT TERM; return 0
  fi
  if ! tmp="$(mktemp -d "${NATIVE_WORK}/one-door-publish.XXXXXX")"; then
    printf 'FAIL  one door publish: no scratch directory under %s\n' "${NATIVE_WORK}"; fails=$((fails+1)); trap - EXIT INT TERM; return 0
  fi
  ONE_DOOR_PUBLISH_WORK="$tmp"

  one_door_publish_cases

  check "one door publish: cleanup: Workloads, RailwayPublishTargets ${t1} and ${t2} and namespaces ${a} and ${b} are gone (deleted with the internal identity within 120 s, finalizers stripped after that if a namespace is stuck)" \
    one_door_publish_cleanup
  rm -rf "$tmp"
  if [ "${_check_ok}" = 1 ]; then
    trap - EXIT INT TERM; ONE_DOOR_PUBLISH_WORK=""
  else
    printf 'one door publish: the probe'"'"'s objects were not all removed; the EXIT trap tries once more. Leftover RailwayPublishTargets %s narrow only the applier'"'"'s writes that name them, but they are the probe'"'"'s fake-ID targets: delete them with the admin kubeconfig\n' "${ONE_DOOR_PUBLISH_TARGETS}" >&2
  fi
}

# one_door_publish_cases: the cases a to h of one_door_publish_probe, in
# order (i, the cleanup, is the probe's own); a failed setup step returns
# early and the probe cleans up either way. Uses the probe's locals (k, kx,
# ka, xrk, tgtk, a, b, t1, t2, tmp).
one_door_publish_cases() {
  local nsmsg="${ONE_DOOR_PUBLISH_NS_TAIL}" varmsg="${ONE_DOOR_PUBLISH_VAR_TAIL}" others gens

  checked "one door publish: namespaces ${a} and ${b} created with the internal identity and the probe's Workload manifests written (hermes, host and tlsSecretName, aimed at the missing ProviderConfig probe-publish-none)" bash -c "$(declare -f one_door_publish_workload)"'
    "$1" --kubeconfig "$2" create ns "$3" >/dev/null && "$1" --kubeconfig "$2" create ns "$4" >/dev/null || exit 1
    t="$5" a="$3" b="$4" t1="$6" t2="$7"
    one_door_publish_workload "$t/a-foo.yaml" foo "$a" "$t1" FOO_ENDPOINT \
      && one_door_publish_workload "$t/b-foo.yaml" foo "$b" "$t1" FOO_ENDPOINT \
      && one_door_publish_workload "$t/a-bar.yaml" foo "$a" "$t1" BAR_ENDPOINT \
      && one_door_publish_workload "$t/a-foo-two.yaml" foo-two "$a" "$t1" \
      && one_door_publish_workload "$t/a-foo-default.yaml" foo "$a" "$t1" \
      && one_door_publish_workload "$t/a-b1.yaml" a-b1 "$a" "$t1" \
      && one_door_publish_workload "$t/a-sync.yaml" foo-sync "$a" "$t1" FOO_ENDPOINT \
      && one_door_publish_workload "$t/a-t2.yaml" foo "$a" "$t2" FOO_ENDPOINT \
      && one_door_publish_workload "$t/b-t2.yaml" foo "$b" "$t2" FOO_ENDPOINT \
      && one_door_publish_workload "$t/a-gap.yaml" foo "$a" no-such-target FOO_ENDPOINT \
      && one_door_publish_workload "$t/a-plain.yaml" plain "$a" -' \
    _ "$BIN/kubectl" "$KC" "$a" "$b" "$tmp" "$t1" "$t2" || return 0

  # a. No target at all.
  if ! others="$("${k[@]}" get "$tgtk" -o name 2>/dev/null)"; then
    printf 'FAIL  one door publish: the RailwayPublishTargets could not be listed with the internal identity; the no-target case was not run\n'; fails=$((fails+1))
  elif [ -n "$others" ]; then
    printf 'SKIP  one door publish: no-target case (the plane holds RailwayPublishTargets other than the probe'"'"'s: %s; the case needs none at all)\n' "$(printf '%s' "$others" | tr '\n' ' ')"
  else
    check "one door publish: REGRESSION (parameterNotFoundAction Deny refused every Workload write): with no RailwayPublishTarget at all, the internal identity's server-side dry-run create of a plain, non-publishing Workload in ${a} is admitted (within 15 s, the policy's param informer lags deletions)" \
      wait_until 15 "${k[@]}" create --dry-run=server -f "$tmp/a-plain.yaml"
    check "one door publish: REGRESSION: with no RailwayPublishTarget at all, the applier's server-side dry-run create of the same plain Workload in ${a} is admitted" \
      "${ka[@]}" create --dry-run=server -f "$tmp/a-plain.yaml"
    check "one door publish: DOCUMENTED GAP, not a defect: with no RailwayPublishTarget at all, the applier's server-side dry-run create of a publishing Workload in ${a} is admitted by this policy (parameterNotFoundAction Allow; it falls to the Composition, which refuses it with 'refused: no RailwayPublishTarget named ${t1}')" \
      "${ka[@]}" create --dry-run=server -f "$tmp/a-foo.yaml"
    check "one door publish: with no RailwayPublishTarget at all, the internal identity's server-side dry-run create of the same publishing Workload is admitted (the policy matches the applier's Group only)" \
      "${k[@]}" create --dry-run=server -f "$tmp/a-foo.yaml"
  fi

  # b. One target, allowing namespace a and the variable FOO_ENDPOINT.
  checked "one door publish: RailwayPublishTarget ${t1} (variableNames [FOO_ENDPOINT], allowedNamespaces [${a}], fake IDs) applied with the internal identity" \
    one_door_publish_target "$t1" a "$a" || return 0
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload foo in ${a} with variableName FOO_ENDPOINT is admitted (within 15 s, the policy's param informer lags the create)" \
    wait_until 15 "${ka[@]}" create --dry-run=server -f "$tmp/a-foo.yaml"
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload foo in ${b} (not in allowedNamespaces) is refused with the namespace message ('RailwayPublishTarget ${t1} from namespace ${b}' ... '${nsmsg}')" \
    one_door_publish_refused "RailwayPublishTarget ${t1} from namespace ${b}" "$nsmsg" "${ka[@]}" create --dry-run=server -f "$tmp/b-foo.yaml"
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload foo in ${a} with variableName BAR_ENDPOINT (not in variableNames) is refused with the variable message ('variable BAR_ENDPOINT to RailwayPublishTarget ${t1}' ... '${varmsg}')" \
    one_door_publish_refused "variable BAR_ENDPOINT to RailwayPublishTarget ${t1}" "$varmsg" "${ka[@]}" create --dry-run=server -f "$tmp/a-bar.yaml"
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload foo-two in ${a} without variableName is refused with the variable message for the derived FOO_TWO_ENDPOINT (metadata.name upper-cased, dash to underscore, plus _ENDPOINT)" \
    one_door_publish_refused "variable FOO_TWO_ENDPOINT to RailwayPublishTarget ${t1}" "$varmsg" "${ka[@]}" create --dry-run=server -f "$tmp/a-foo-two.yaml"
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload foo in ${a} without variableName is admitted (derived FOO_ENDPOINT is listed)" \
    "${ka[@]}" create --dry-run=server -f "$tmp/a-foo-default.yaml"

  # c. The derived variable name for a metadata.name with a dash and a digit
  # (a-b1 gives A_B1_ENDPOINT): refused while the target does not list it,
  # admitted once it does. The internal identity adds it to t1 with a merge
  # patch, which replaces the list; FOO_ENDPOINT stays in it for the cases
  # below.
  check "one door publish: target ${t1}: the applier's server-side dry-run create of Workload a-b1 in ${a} without variableName is refused with the variable message for the derived A_B1_ENDPOINT (a name with a dash and a digit; the target lists FOO_ENDPOINT only)" \
    one_door_publish_refused "variable A_B1_ENDPOINT to RailwayPublishTarget ${t1}" "$varmsg" "${ka[@]}" create --dry-run=server -f "$tmp/a-b1.yaml"
  check "one door publish: the internal identity adds A_B1_ENDPOINT to ${t1}'s variableNames ([FOO_ENDPOINT, A_B1_ENDPOINT])" \
    "${k[@]}" patch "$tgtk" "$t1" --type=merge -p '{"spec":{"variableNames":["FOO_ENDPOINT","A_B1_ENDPOINT"]}}'
  if [ "${_check_ok}" = 1 ]; then
    check "one door publish: target ${t1} listing A_B1_ENDPOINT: the applier's server-side dry-run create of Workload a-b1 in ${a} without variableName is admitted (within 15 s, the param informer lags the patch)" \
      wait_until 15 "${ka[@]}" create --dry-run=server -f "$tmp/a-b1.yaml"
  fi

  # d. A target without allowedNamespaces allows nobody.
  checked "one door publish: RailwayPublishTarget ${t2} (variableNames [FOO_ENDPOINT], no allowedNamespaces, fake IDs) applied with the internal identity" \
    one_door_publish_target "$t2" b || return 0
  check "one door publish: target ${t2} (no allowedNamespaces): the applier's server-side dry-run create of Workload foo in ${a} naming it is refused with the namespace message (within 15 s, the param informer lags the create)" \
    wait_until 15 one_door_publish_refused "RailwayPublishTarget ${t2} from namespace ${a}" "$nsmsg" "${ka[@]}" create --dry-run=server -f "$tmp/a-t2.yaml"
  check "one door publish: target ${t2} (no allowedNamespaces): the applier's server-side dry-run create of Workload foo in ${b} naming it is refused with the namespace message" \
    one_door_publish_refused "RailwayPublishTarget ${t2} from namespace ${b}" "$nsmsg" "${ka[@]}" create --dry-run=server -f "$tmp/b-t2.yaml"

  # e. The gap applier-publish.yaml documents: each evaluation sees one
  # target, so none sees that no target has the name.
  check "one door publish: DOCUMENTED GAP, not a defect: with ${t1} and ${t2} present, the applier's server-side dry-run create of a Workload in ${a} naming targetRef no-such-target is admitted by this policy (no per-target evaluation sees that none matches; the Workload Composition, the second layer, refuses it with 'refused: no RailwayPublishTarget named no-such-target')" \
    "${ka[@]}" create --dry-run=server -f "$tmp/a-gap.yaml"

  # f. Not the admin's policy, nor the controllers'.
  check "one door publish: the exported admin's server-side dry-run create of the publishing Workload foo in ${b} is refused by the door (its message), not by this policy" \
    one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" create --dry-run=server -f "$tmp/b-foo.yaml"
  check "one door publish: the internal identity's server-side dry-run create of Workload foo in ${b}, which ${t1} does not allow, is admitted (the policy matches the applier's Group only; the Composition refuses it)" \
    "${k[@]}" create --dry-run=server -f "$tmp/b-foo.yaml"

  # g. Update semantics on a real Workload: matched only when spec.publish
  # changes (or is added to a Workload that had none), never on DELETE. A
  # failed setup step skips to h rather than returning, so the type-checking
  # case runs whatever happened here.
  one_door_publish_update_cases

  # h. The API server's own verdict on the expressions: the status controller
  # (kube-controller-manager) type-checks them against the Workload and the
  # RailwayPublishTarget schemas and records what it cannot resolve. A field
  # it never wrote reads as empty, so a plane whose controller did not
  # type-check the policy passes too; the note below says when that happened.
  check "one door publish: ValidatingAdmissionPolicy control-plane-applier-publish has no status.typeChecking.expressionWarnings (read with the internal admin identity; an absent field counts as empty)" bash -c '
    out=$("$1" --kubeconfig "$2" get validatingadmissionpolicies.admissionregistration.k8s.io control-plane-applier-publish -o jsonpath="{.status.typeChecking.expressionWarnings}") || exit 1
    [ -z "$out" ] || [ "$out" = "[]" ]' _ "$BIN/kubectl" "$KC"
  if [ "${_check_ok}" = 1 ]; then
    gens="$("${k[@]}" get validatingadmissionpolicies.admissionregistration.k8s.io control-plane-applier-publish -o jsonpath='{.metadata.generation} {.status.observedGeneration}' 2>/dev/null || true)"
    [ "${gens%% *}" = "${gens#* }" ] && [ -n "${gens% *}" ] \
      || printf 'one door publish: note: the policy'"'"'s status.observedGeneration is not its metadata.generation (read: "%s"), so the status controller has not type-checked this generation and the check above passed on a field that is absent or stale\n' "$gens" >&2
  else
    printf 'one door publish: the expression warnings the API server recorded:\n' >&2
    "${k[@]}" get validatingadmissionpolicies.admissionregistration.k8s.io control-plane-applier-publish -o jsonpath='{.status.typeChecking.expressionWarnings}' >&2 2>/dev/null || true
    printf '\n' >&2
  fi
}

# one_door_publish_update_cases: case g of one_door_publish_cases, on its own
# so that a failed setup step ends this case alone. Uses the probe's locals
# and nsmsg of one_door_publish_cases.
one_door_publish_update_cases() {
  checked "one door publish: the applier creates Workload foo in ${a} (target ${t1}, variableName FOO_ENDPOINT; aimed at the missing ProviderConfig probe-publish-none, so nothing is applied anywhere and no Railway Variable is rendered)" \
    "${ka[@]}" create -f "$tmp/a-foo.yaml" || return 0
  # Before the narrowing, while t1 still allows a: the stored Workload is
  # allowed, so only the change is what the policy refuses.
  check "one door publish: the applier's change of spec.publish.railway.targetRef of Workload foo in ${a} from ${t1}, which allows ${a}, to ${t2}, which does not, is refused with the namespace message, and the targetRef is still ${t1} afterwards (read with the internal identity)" bash -c "$(declare -f one_door_publish_refused)"'
    ns="$1" xrk="$2" kc="$3" m1="$4" m2="$5" t1="$6" t2="$7"; shift 7
    one_door_publish_refused "$m1" "$m2" "$@" -n "$ns" patch "$xrk" foo --type=merge -p "{\"spec\":{\"publish\":{\"railway\":{\"targetRef\":{\"name\":\"$t2\"}}}}}" || exit 1
    [ "$("$1" --kubeconfig "$kc" -n "$ns" get "$xrk" foo -o jsonpath="{.spec.publish.railway.targetRef.name}")" = "$t1" ]' \
    _ "$a" "$xrk" "$KC" "RailwayPublishTarget ${t2} from namespace ${a}" "$nsmsg" "$t1" "$t2" "${ka[@]}"
  checked "one door publish: the internal identity narrows ${t1} to allowedNamespaces [probe-publish-elsewhere] (drops ${a})" \
    "${k[@]}" patch "$tgtk" "$t1" --type=merge -p '{"spec":{"allowedNamespaces":["probe-publish-elsewhere"]}}' || return 0
  check "one door publish: after the narrowing, the applier's server-side dry-run create of another Workload (foo-sync) in ${a} naming ${t1} is refused with the namespace message (within 15 s, the param informer lags the patch; the update checks below wait for this)" \
    wait_until 15 one_door_publish_refused "RailwayPublishTarget ${t1} from namespace ${a}" "$nsmsg" "${ka[@]}" create --dry-run=server -f "$tmp/a-sync.yaml"
  if [ "${_check_ok}" = 1 ]; then
    check "one door publish: narrowed: the applier's label-only UPDATE of Workload foo in ${a} is admitted (spec.publish unchanged, so the policy does not match) and the label is on it" bash -c '
      "$1" "${@:5}" -n "$2" label "$3" foo one-door-publish=applier >/dev/null || exit 1
      [ "$("$1" --kubeconfig "$4" -n "$2" get "$3" foo -o jsonpath="{.metadata.labels.one-door-publish}")" = applier ]' \
      _ "$BIN/kubectl" "$a" "$xrk" "$KC" "${ka[@]:1}"
    check "one door publish: narrowed: the applier's change of spec.publish.railway.variableName of Workload foo to FOO_OTHER_ENDPOINT is refused with the namespace message, and the variableName is still FOO_ENDPOINT afterwards (read with the internal identity)" bash -c "$(declare -f one_door_publish_refused)"'
      ns="$1" xrk="$2" kc="$3" m1="$4" m2="$5"; shift 5
      one_door_publish_refused "$m1" "$m2" "$@" -n "$ns" patch "$xrk" foo --type=merge -p "{\"spec\":{\"publish\":{\"railway\":{\"variableName\":\"FOO_OTHER_ENDPOINT\"}}}}" || exit 1
      [ "$("$1" --kubeconfig "$kc" -n "$ns" get "$xrk" foo -o jsonpath="{.spec.publish.railway.variableName}")" = FOO_ENDPOINT ]' \
      _ "$a" "$xrk" "$KC" "RailwayPublishTarget ${t1} from namespace ${a}" "$nsmsg" "${ka[@]}"
    check "one door publish: nothing was published for Workload foo: no Railway Variable is composed for it in ${a} (read with the internal identity; its Ingress cannot become Ready)" bash -c '
      out=$("$1" --kubeconfig "$2" -n "$3" get variables.railway.m.crossplane.io -l crossplane.io/composite=foo -o name) || exit 1
      [ -z "$out" ]' _ "$BIN/kubectl" "$KC" "$a"
    check "one door publish: narrowed: the applier's removal of spec.publish from Workload foo (JSON patch) is admitted and spec.publish is gone (read with the internal identity)" bash -c '
      "$1" "${@:5}" -n "$2" patch "$3" foo --type=json -p "[{\"op\":\"remove\",\"path\":\"/spec/publish\"}]" >/dev/null || exit 1
      [ -z "$("$1" --kubeconfig "$4" -n "$2" get "$3" foo -o jsonpath="{.spec.publish}")" ]' \
      _ "$BIN/kubectl" "$a" "$xrk" "$KC" "${ka[@]:1}"
    # The stored Workload has no spec.publish now, so oldObject.spec.publish
    # does not exist: the publish-changed match condition must still match
    # (its !has(oldObject.spec.publish) branch) rather than fail on the
    # missing field. The check reads the Workload first, so it fails, instead
    # of passing on another branch, when the removal above did not happen.
    check "one door publish: narrowed: the applier's UPDATE that adds spec.publish (target ${t1}, variableName FOO_ENDPOINT) to Workload foo, which has none now, is refused with the namespace message (the policy's !has(oldObject.spec.publish) branch), and spec.publish is still absent afterwards (read with the internal identity)" bash -c "$(declare -f one_door_publish_refused)"'
      ns="$1" xrk="$2" kc="$3" m1="$4" m2="$5" t1="$6"; shift 6
      out=$("$1" --kubeconfig "$kc" -n "$ns" get "$xrk" foo -o jsonpath="{.spec.publish}") || exit 1
      [ -z "$out" ] || exit 1
      one_door_publish_refused "$m1" "$m2" "$@" -n "$ns" patch "$xrk" foo --type=merge -p "{\"spec\":{\"publish\":{\"railway\":{\"targetRef\":{\"name\":\"$t1\"},\"variableName\":\"FOO_ENDPOINT\"}}}}" || exit 1
      out=$("$1" --kubeconfig "$kc" -n "$ns" get "$xrk" foo -o jsonpath="{.spec.publish}") || exit 1
      [ -z "$out" ]' \
      _ "$a" "$xrk" "$KC" "RailwayPublishTarget ${t1} from namespace ${a}" "$nsmsg" "$t1" "${ka[@]}"
  else
    printf 'one door publish: the narrowed target %s did not reach the policy within 15 s, so the real UPDATE checks (label, variableName change, removal of spec.publish, adding it back) were not run\n' "$t1" >&2
  fi
  check "one door publish: the applier's delete of Workload foo in ${a} is admitted (the policy does not match DELETE) and it is gone within 60 s" bash -c '
    "$1" "${@:4}" -n "$2" delete "$3" foo --wait=false >/dev/null || exit 1
    for i in $(seq 1 60); do "$1" "${@:4}" -n "$2" get "$3" foo >/dev/null 2>&1 || exit 0; sleep 1; done; exit 1' \
    _ "$BIN/kubectl" "$a" "$xrk" "${ka[@]:1}"
}

# one_door_run LOG ONE_DOOR MANIFESTS_DIR [CROSSPLANE_NS]: run the supervisor's
# own one_door_apply against the running plane, as a boot would, without a
# restart. control-plane.sh is sourced in a subshell (sourcing only defines
# settings and functions, see its header) with the plane's settings (the port
# exports at the top of this file and export_env, which verify has in its
# environment), CONTROL_PLANE_ONE_DOOR=ONE_DOOR,
# CONTROL_PLANE_MANIFESTS_DIR=MANIFESTS_DIR and, when given,
# CONTROL_PLANE_CROSSPLANE_NAMESPACE=CROSSPLANE_NS. The subshell keeps this
# script's set -euo pipefail, the executed supervisor's own options. Prints
# ONE_DOOR_STATUS; the supervisor's log lines are appended to LOG. Fails when
# the source refuses a setting or one_door_apply fails (it never should).
one_door_run() {
  (
    export CONTROL_PLANE_HOME="${HOME_DIR}" CONTROL_PLANE_BIN_DIR="${BIN}"
    export CONTROL_PLANE_ONE_DOOR="$2" CONTROL_PLANE_MANIFESTS_DIR="$3"
    [ -z "${4:-}" ] || export CONTROL_PLANE_CROSSPLANE_NAMESPACE="$4"
    # shellcheck source=cluster/images/control-plane/control-plane.sh
    source "${REPO}/cluster/images/control-plane/control-plane.sh" 2>>"$1" || exit 1
    one_door_apply 2>>"$1" || exit 1
    printf '%s\n' "${ONE_DOOR_STATUS}"
  )
}

# one_door_restore LOG: put the one door back as the plane booted it
# (one_door_run with the door on, the plane's own manifests dir and
# namespace) and assert the normal state: the status is exactly "enforced",
# and the three policies (door, guard, publish allowlist), their bindings
# and the applier ClusterRole and ClusterRoleBinding exist. Reads no local of
# verify, so the EXIT trap of one_door_states_probe can call it.
one_door_restore() {
  local st k=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig")
  st="$(one_door_run "$1" true "${CONTROL_PLANE_MANIFESTS_DIR}")" || return 1
  [ "$st" = enforced ] || return 1
  "${k[@]}" get validatingadmissionpolicies.admissionregistration.k8s.io control-plane-one-door control-plane-applier-guard control-plane-applier-publish >/dev/null 2>&1 \
    && "${k[@]}" get validatingadmissionpolicybindings.admissionregistration.k8s.io control-plane-one-door control-plane-applier-guard control-plane-applier-publish >/dev/null 2>&1 \
    && "${k[@]}" get clusterrole.rbac.authorization.k8s.io/control-plane-applier clusterrolebinding.rbac.authorization.k8s.io/control-plane-applier >/dev/null 2>&1
}

# one_door_absent KIND/NAME...: the internal identity reads none of the
# objects. An API server that does not answer fails, so it cannot pass as
# absent.
one_door_absent() {
  local out
  out="$("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig" get "$@" --ignore-not-found -o name)" || return 1
  [ -z "$out" ]
}

# one_door_state_set LOG ONE_DOOR MANIFESTS_DIR [CROSSPLANE_NS]: one_door_run,
# its status kept in ONE_DOOR_ST for one_door_status_check (a failed run
# leaves a status that no check accepts).
ONE_DOOR_ST=""
one_door_state_set() {
  ONE_DOOR_ST="$(one_door_run "$@")" || ONE_DOOR_ST="(control-plane.sh could not be sourced or one_door_apply failed; see $1)"
}

# one_door_status_check DESC is|starts|has WANT: a check that ONE_DOOR_ST
# equals, starts with or contains WANT; on a FAIL the status it saw follows on
# stderr. Runs inside verify (it uses `check`).
one_door_status_check() {
  local desc="$1" op="$2" want="$3" ok=0
  case "$op" in
    is) [ "$ONE_DOOR_ST" = "$want" ] && ok=1 ;;
    starts) case "$ONE_DOOR_ST" in "$want"*) ok=1 ;; esac ;;
    has) case "$ONE_DOOR_ST" in *"$want"*) ok=1 ;; esac ;;
  esac
  check "$desc" test "$ok" = 1
  [ "${_check_ok}" = 1 ] || printf '      one_door_apply reported: %s\n' "$ONE_DOOR_ST" >&2
  return 0
}

# one_door_states_rescue: the EXIT trap of one_door_states_probe, armed until
# its final restore succeeded, so an interrupted or aborted probe (or one whose
# final restore failed) never leaves the plane with the door off, its
# manifests half-applied or the applier RBAC withheld. Then it cleans up as
# the normal path does: the scratch dir ONE_DOOR_STATES_WORK is removed and
# namespace probe-one-door-states deleted (bounded, best effort); the log is
# kept and its path printed. Best effort and loud.
ONE_DOOR_STATES_LOG=/dev/null
ONE_DOOR_STATES_WORK=""
one_door_states_rescue() {
  trap - EXIT INT TERM
  printf '\n=== one door states probe interrupted or its final restore failed: restoring the one door (one_door_apply with the plane'"'"'s settings)\n' >&2
  if one_door_restore "${ONE_DOOR_STATES_LOG}"; then
    printf 'one door restored: enforced, with the guard, the applier RBAC and the door present\n' >&2
  else
    printf 'FAIL  the one door could NOT be restored: the plane may run with the door off or the applier RBAC withheld. Restart it (%s down, then up) or read %s\n' "$0" "${ONE_DOOR_STATES_LOG}" >&2
  fi
  "$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig" --request-timeout=20s delete ns probe-one-door-states --ignore-not-found --wait=false >/dev/null 2>&1 || true
  [ -z "${ONE_DOOR_STATES_WORK}" ] || rm -rf "${ONE_DOOR_STATES_WORK}" || true
  printf 'one door states: the supervisor'"'"'s log lines are kept in %s\n' "${ONE_DOOR_STATES_LOG}" >&2
}

# one_door_states_probe: the supervisor's one_door_apply in its other states,
# driven by sourcing control-plane.sh against the running plane
# (one_door_run): no supervisor is restarted, so the boot-time path that
# calls it (main, the UP banner) is not what is under test here. In a
# throwaway namespace probe-one-door-states, from a baseline of "enforced":
#   a. CONTROL_PLANE_ONE_DOOR=false reports "off (CONTROL_PLANE_ONE_DOOR=false)",
#      deletes the door's policy and binding, so the exported admin's dry-run
#      Workload create is accepted, and leaves the guard and the applier RBAC;
#   b. the defaults bring back "enforced" and the admin is refused again
#      within 10 s (the API server's policy informer lags the write);
#   c. a manifests dir without one-door.yaml reports "NOT ENFORCED
#      (one-door.yaml missing";
#   d. one-door.yaml naming another Group reports "NOT ENFORCED (one-door.yaml
#      does not name";
#   e. a dir without applier-guard.yaml withholds the applier RBAC ("withheld:
#      its guard did not apply"), deletes ClusterRoleBinding
#      control-plane-applier, so the applier is Forbidden; the restore brings
#      the binding back and the applier is admitted again;
#   f. a dir without applier-publish.yaml withholds nothing (owner decision,
#      2026-12-10: the publish allowlist is applied best effort): the status
#      is exactly "enforced; the applier publish allowlist is not enforced at
#      admission (the Composition still checks, see log)", ClusterRoleBinding
#      control-plane-applier and the policy an earlier apply left stay, the
#      applier is still admitted, and the log holds the WARNING;
#   g. applier-publish.yaml naming the Group in a comment line only (its
#      expressions name another one) is refused the same way, with the same
#      status and the RBAC kept: manifest_names_group does not count comment
#      lines, and logs that the file "does not name Group";
#   h. CONTROL_PLANE_CROSSPLANE_NAMESPACE=other-ns withholds the applier RBAC
#      ("withheld: CONTROL_PLANE_CROSSPLANE_NAMESPACE is not crossplane-system")
#      and deletes the binding.
# Every degraded state is followed by a restore with the defaults that is
# asserted (status "enforced", the three policies and bindings, the applier RBAC);
# a failed restore ends the cases. The probe ends, whatever happened, with a
# final restore and the same assertion, plus the admin refused again, and an
# EXIT trap restores the door if verify is interrupted or aborted meanwhile.
# The scratch manifests dirs live under a temp dir in NATIVE_WORK, removed at
# the end; the supervisor's log lines go to a temp file there, removed when
# every check passed and kept (its path printed) otherwise.
# Runs inside verify (it uses `check`, `checked`, `fails`, KC and railway_sim).
one_door_states_probe() {
  local ns=probe-one-door-states work log before="$fails" restored=0 srv=() kx ka
  local vap=validatingadmissionpolicies.admissionregistration.k8s.io vapb=validatingadmissionpolicybindings.admissionregistration.k8s.io
  if [ -n "${railway_sim:-}" ]; then srv=(--server "https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}"); fi
  kx=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-external" ${srv[@]+"${srv[@]}"})
  ka=("$BIN/kubectl" --kubeconfig "${HOME_DIR}/kubeconfig-applier" ${srv[@]+"${srv[@]}"})
  work="$(mktemp -d "${NATIVE_WORK}/one-door-states.XXXXXX")" \
    && log="$(mktemp "${NATIVE_WORK}/one-door-states.XXXXXX.log")" \
    || { printf 'FAIL  one door states: no scratch directory or log file under %s\n' "${NATIVE_WORK}"; fails=$((fails+1)); return 0; }
  ONE_DOOR_STATES_LOG="$log" ONE_DOOR_STATES_WORK="$work"
  trap one_door_states_rescue EXIT
  trap 'exit 130' INT TERM

  one_door_states_cases

  # Whatever the cases did: the normal state, asserted. The rescue trap stays
  # armed through this restore and is cleared only once it succeeded; after a
  # failed one it stays armed, so verify's exit tries the restore once more.
  check "one door states: final restore: one_door_apply with the plane's settings reports 'enforced', and the three policies and bindings and the applier ClusterRole and ClusterRoleBinding exist" \
    one_door_restore "$log"
  if [ "${_check_ok}" != 1 ]; then
    printf 'the one door could NOT be restored after the states probe: the plane may run with the door off or the applier RBAC withheld. Restart it (%s down, then up); supervisor log lines in %s\n' "$0" "$log" >&2
  else
    trap - EXIT INT TERM; restored=1
  fi
  if [ "${_check_ok}" = 1 ] && [ -r "${work}/m/workload-probe-one-door.yaml" ]; then
    check "one door states: final: the exported admin's server-side dry-run create of a Workload in ${ns} is refused with the door's message (within 10 s)" \
      wait_until 10 one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" create --dry-run=server -f "${work}/m/workload-probe-one-door.yaml"
  fi
  "$BIN/kubectl" --kubeconfig "$KC" delete ns "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  rm -rf "$work"
  if [ "$fails" -eq "$before" ]; then rm -f "$log"; else printf 'one door states: the supervisor'"'"'s log lines are kept in %s\n' "$log" >&2; fi
  # Reset only when the trap was cleared; an armed one still needs the log.
  if [ "$restored" = 1 ]; then ONE_DOOR_STATES_LOG=/dev/null ONE_DOOR_STATES_WORK=""; fi
}

# one_door_states_cases: the cases of one_door_states_probe, in order; returns
# at the first failed setup or restore, so no case runs on a plane that was
# not put back. Uses the probe's locals (ns, work, log, kx, ka, vap, vapb).
one_door_states_cases() {
  local real="${CONTROL_PLANE_MANIFESTS_DIR}" wl="${work}/m/workload-probe-one-door.yaml"
  local crb=clusterrolebinding.rbac.authorization.k8s.io
  # What one_door_apply reports beside the door's status when the publish
  # allowlist was not applied (publish_note in control-plane.sh).
  local pubnote="the applier publish allowlist is not enforced at admission (the Composition still checks, see log)"

  checked "one door states: baseline: control-plane.sh sourced in a subshell with the plane's settings, its one_door_apply reports 'enforced', and the three policies and bindings and the applier ClusterRole and ClusterRoleBinding exist" \
    one_door_restore "$log" || return 0
  checked "one door states: namespace ${ns} created with the internal identity, the probe manifests written, and five scratch copies of the manifests dir prepared (without one-door.yaml; one-door.yaml naming another Group; without applier-guard.yaml; without applier-publish.yaml; applier-publish.yaml naming the applier's Group, quoted, in a comment line only and control-plane:altered in its expressions)" \
    bash -c "$(declare -f one_door_manifests)"'
      k="$1" kc="$2" ns="$3" w="$4" r="$5"
      "$k" --kubeconfig "$kc" delete ns "$ns" --ignore-not-found --timeout=60s >/dev/null || exit 1
      "$k" --kubeconfig "$kc" create ns "$ns" >/dev/null || exit 1
      mkdir "$w/m" && one_door_manifests "$w/m" "$ns" || exit 1
      for d in no-door bad-group no-guard no-publish publish-comment; do mkdir "$w/$d" && cp "$r"/*.yaml "$w/$d"/ || exit 1; done
      rm "$w/no-door/one-door.yaml" "$w/no-guard/applier-guard.yaml" "$w/no-publish/applier-publish.yaml" || exit 1
      sed -i "s/control-plane:appliers/control-plane:altered/g" "$w/bad-group/one-door.yaml" || exit 1
      ! grep -qF "control-plane:appliers" "$w/bad-group/one-door.yaml" || exit 1
      # publish-comment: the Group is replaced on the lines that are not YAML
      # comments only, and one comment line that quotes it as an expression
      # would is appended (the shipped header names it unquoted). Checked
      # both ways: no line outside a comment names the Group any more, and a
      # comment line still holds it in quotes.
      p="$w/publish-comment/applier-publish.yaml"
      sed -i "/^[[:space:]]*#/!s/control-plane:appliers/control-plane:altered/g" "$p" || exit 1
      printf "%s\n" "# was: expression: \"has(request.userInfo.groups) && '"'"'control-plane:appliers'"'"' in request.userInfo.groups\"" >>"$p" || exit 1
      left=$(grep -v "^[[:space:]]*#" "$p" | grep -cF "control-plane:appliers" || true)
      [ "$left" = 0 ] || exit 1
      grep -F "control-plane:altered" "$p" >/dev/null || exit 1
      grep "^[[:space:]]*#" "$p" | grep -F "'"'"'control-plane:appliers'"'"'" >/dev/null' \
      _ "$BIN/kubectl" "$KC" "$ns" "$work" "$real" || return 0

  # a. The recovery switch.
  one_door_state_set "$log" false "$real"
  one_door_status_check "one door states: CONTROL_PLANE_ONE_DOOR=false: one_door_apply reports 'off (CONTROL_PLANE_ONE_DOOR=false)'" \
    is "off (CONTROL_PLANE_ONE_DOOR=false)"
  check "one door states: CONTROL_PLANE_ONE_DOOR=false: ValidatingAdmissionPolicy and ValidatingAdmissionPolicyBinding control-plane-one-door are gone" \
    one_door_absent "${vap}/control-plane-one-door" "${vapb}/control-plane-one-door"
  check "one door states: CONTROL_PLANE_ONE_DOOR=false: the exported admin's server-side dry-run create of a Workload in ${ns} is accepted (within 10 s)" \
    wait_until 10 "${kx[@]}" create --dry-run=server -f "$wl"
  check "one door states: CONTROL_PLANE_ONE_DOOR=false: the guard and the publish allowlist (policies and bindings control-plane-applier-guard and control-plane-applier-publish) and the applier RBAC (ClusterRole and ClusterRoleBinding control-plane-applier) are still present" \
    "$BIN/kubectl" --kubeconfig "$KC" get "${vap}/control-plane-applier-guard" "${vapb}/control-plane-applier-guard" \
      "${vap}/control-plane-applier-publish" "${vapb}/control-plane-applier-publish" \
      clusterrole.rbac.authorization.k8s.io/control-plane-applier "${crb}/control-plane-applier"

  # b. Back on.
  checked "one door states: restored with the defaults after CONTROL_PLANE_ONE_DOOR=false: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0
  check "one door states: after the restore the exported admin's server-side dry-run create of a Workload in ${ns} is refused with the door's message again (within 10 s)" \
    wait_until 10 one_door_refused "$ONE_DOOR_MSG" "${kx[@]}" create --dry-run=server -f "$wl"

  # c. No door manifest.
  one_door_state_set "$log" true "${work}/no-door"
  one_door_status_check "one door states: a manifests dir without one-door.yaml: one_door_apply reports 'NOT ENFORCED (one-door.yaml missing, ...)'" \
    starts "NOT ENFORCED (one-door.yaml missing"
  checked "one door states: restored with the defaults after the missing one-door.yaml: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0

  # d. A door that would not admit the applier.
  one_door_state_set "$log" true "${work}/bad-group"
  one_door_status_check "one door states: one-door.yaml naming another Group (control-plane:altered): one_door_apply reports 'NOT ENFORCED (one-door.yaml does not name ...)'" \
    starts "NOT ENFORCED (one-door.yaml does not name"
  checked "one door states: restored with the defaults after the altered one-door.yaml: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0

  # e. No guard manifest: the applier RBAC is withheld and unbound.
  one_door_state_set "$log" true "${work}/no-guard"
  one_door_status_check "one door states: a manifests dir without applier-guard.yaml: one_door_apply reports the applier RBAC 'withheld: its guard did not apply'" \
    has "withheld: its guard did not apply"
  check "one door states: without applier-guard.yaml: ClusterRoleBinding control-plane-applier is gone" \
    one_door_absent "${crb}/control-plane-applier"
  check "one door states: without applier-guard.yaml: the applier's server-side dry-run create of a Workload in ${ns} is Forbidden by RBAC (within 10 s)" \
    wait_until 10 one_door_forbidden "${ka[@]}" create --dry-run=server -f "$wl"
  checked "one door states: restored with the defaults after the missing applier-guard.yaml: 'enforced', the three policies and bindings and the applier RBAC (ClusterRoleBinding control-plane-applier back) present" \
    one_door_restore "$log" || return 0
  check "one door states: after the restore the applier's server-side dry-run create of a Workload in ${ns} is admitted again (within 10 s)" \
    wait_until 10 "${ka[@]}" create --dry-run=server -f "$wl"

  # f. No publish allowlist manifest: applied best effort, so nothing is
  # withheld (owner decision, 2026-12-10). The door is on, the applier keeps
  # its RBAC, the policy the baseline applied is left in place, and the
  # status and the log say that the allowlist is not enforced at admission.
  # The WARNING is matched with this case's own path, the log being shared by
  # every case.
  one_door_state_set "$log" true "${work}/no-publish"
  one_door_status_check "one door states: a manifests dir without applier-publish.yaml: one_door_apply reports exactly 'enforced; ${pubnote}'" \
    is "enforced; ${pubnote}"
  check "one door states: without applier-publish.yaml: ClusterRoleBinding control-plane-applier is still present (the applier RBAC is not withheld), and so are the policy and binding control-plane-applier-publish an earlier apply left" \
    "$BIN/kubectl" --kubeconfig "$KC" get "${crb}/control-plane-applier" "${vap}/control-plane-applier-publish" "${vapb}/control-plane-applier-publish"
  check "one door states: without applier-publish.yaml: the applier's server-side dry-run create of a Workload in ${ns} is admitted (not Forbidden)" \
    "${ka[@]}" create --dry-run=server -f "$wl"
  check "one door states: without applier-publish.yaml: the supervisor logged the WARNING that the publish allowlist control-plane-applier-publish is not enforced at admission, naming the file that was not applied" \
    grep -qF "WARNING: one door: the applier's publish allowlist control-plane-applier-publish is not enforced at admission: ${work}/no-publish/applier-publish.yaml was not applied on this boot" "$log"
  checked "one door states: restored with the defaults after the missing applier-publish.yaml: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0

  # g. A publish allowlist that names the Group in a comment only: its
  # expressions would match nobody, so manifest_names_group, which skips
  # comment lines, refuses it and the outcome is that of the missing file.
  # Had it been applied, the status would be a bare "enforced".
  one_door_state_set "$log" true "${work}/publish-comment"
  one_door_status_check "one door states: applier-publish.yaml naming the applier's Group in a comment line only (control-plane:altered in its expressions): one_door_apply reports exactly 'enforced; ${pubnote}'" \
    is "enforced; ${pubnote}"
  check "one door states: applier-publish.yaml naming the Group in a comment only: ClusterRoleBinding control-plane-applier is still present (the applier RBAC is not withheld)" \
    "$BIN/kubectl" --kubeconfig "$KC" get "${crb}/control-plane-applier"
  check "one door states: applier-publish.yaml naming the Group in a comment only: the supervisor logged the WARNING that the file 'does not name Group control-plane:appliers' (comment lines do not count) and did not apply it: the stored policy does not hold control-plane:altered" bash -c '
    grep -qF "WARNING: one door: the applier publish allowlist: $1 does not name Group control-plane:appliers" "$2" || exit 1
    out=$("$3" --kubeconfig "$4" get "$5/control-plane-applier-publish" -o jsonpath="{.spec.matchConditions[*].expression}") || exit 1
    case "$out" in *control-plane:altered*) exit 1 ;; *control-plane:appliers*) exit 0 ;; esac; exit 1' \
    _ "${work}/publish-comment/applier-publish.yaml" "$log" "$BIN/kubectl" "$KC" "$vap"
  checked "one door states: restored with the defaults after the comment-only applier-publish.yaml: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0

  # h. A moved Crossplane namespace: the guard's literal would protect the
  # wrong one, so the RBAC is withheld.
  one_door_state_set "$log" true "$real" other-ns
  one_door_status_check "one door states: CONTROL_PLANE_CROSSPLANE_NAMESPACE=other-ns: one_door_apply reports the applier RBAC 'withheld: CONTROL_PLANE_CROSSPLANE_NAMESPACE is not crossplane-system'" \
    has "withheld: CONTROL_PLANE_CROSSPLANE_NAMESPACE is not crossplane-system"
  check "one door states: CONTROL_PLANE_CROSSPLANE_NAMESPACE=other-ns: ClusterRoleBinding control-plane-applier is gone" \
    one_door_absent "${crb}/control-plane-applier"
  checked "one door states: restored with the defaults after CONTROL_PLANE_CROSSPLANE_NAMESPACE=other-ns: 'enforced', the three policies and bindings and the applier RBAC present" \
    one_door_restore "$log" || return 0
}

# ---- encryption at rest ------------------------------------------------------
# Mirrors of the supervisor's settings (control-plane.sh, "Step 1b"): the name
# of the coverage it records in the ENCRYPTION_SCOPE stamp, and the exempt
# types as its coverage log line prints them. A coverage change there changes
# both here.
ENCRYPTION_SCOPE_WANT="all-v1"
ENCRYPTION_EXEMPT_WANT="events, leases.coordination.k8s.io"
# The etcd key prefixes whose values are stored as they are, as a pattern on a
# line of the scan table ("STATE KEY"): the two exempt types, and the API
# server's own bookkeeping, which has no REST API and is written by the API
# server itself (its address leases, the allocation maps).
ENCRYPTION_PLAIN_RE='^[^ ]+ /registry/(events|leases|masterleases|ranges)/'
# A harness plane holds a few hundred keys (its CRDs alone are more than a
# hundred); a scan that saw fewer than this did not see the keyspace.
ENCRYPTION_SCAN_MIN=100
# The fixed part of the WARNING the supervisor logs on a boot where a rewrite
# of the stored objects was due and CONTROL_PLANE_ENCRYPTION_REWRITE=skip held
# it back (control-plane.sh; a change of that line changes this).
ENCRYPTION_SKIP_WARNING="CONTROL_PLANE_ENCRYPTION_REWRITE=skip, so the stored objects were not rewritten"
# The scratch directory of a running encryption_probe, for its EXIT trap.
ENCRYPTION_PROBE_WORK=""
# encryption_probe_cleanup: remove the probe's scratch directory. Called at the
# probe's end and from its EXIT trap, so the directory goes on every way out
# (the normal one, an aborted or an interrupted verify). Never fails.
encryption_probe_cleanup() {
  [ -z "${ENCRYPTION_PROBE_WORK}" ] || rm -rf -- "${ENCRYPTION_PROBE_WORK}" 2>/dev/null || true
  ENCRYPTION_PROBE_WORK=""
}

# encryption_scan TABLE: read every key under /registry once and write one
# line per key to TABLE, "STATE KEY", where STATE says how the value is stored:
#   key-<16 hex>  under secretbox, with the key of that name (the fixed header
#                 k8s:enc:secretbox:v1:key-<16 hex>: and nothing after it);
#   enc-other     under another k8s:enc: header;
#   plain         with no encryption header.
# No byte of a value past that header is ever kept: the table holds key paths
# and states only.
#
# One etcdctl call for the whole keyspace: `-w fields` prints every key and
# every value as a Go-quoted string on a line of its own ("Key" : "...",
# "Value" : "..."), so a value's first bytes are read without decoding
# anything and without a process per key; cut keeps the first 1024 bytes of
# each line (a value can be megabytes, a key path is far shorter) and one awk
# reads the result. Returns 1, and the caller must then ignore TABLE, when
# etcd cannot be read or the output is not what is expected: no key at all, a
# key without a value, or a number of keys other than the "Count" etcd
# reports. An empty or unreadable scan never passes.
encryption_scan() {
  ( set -o pipefail
    ectl get /registry --prefix -w fields 2>/dev/null \
      | LC_ALL=C cut -b1-1024 \
      | LC_ALL=C awk '
          substr($0, 1, 9) == "\"Key\" : \"" {
            if (pending) bad = 1
            key = substr($0, 10); sub(/"$/, "", key); pending = 1; nk++; next
          }
          substr($0, 1, 11) == "\"Value\" : \"" {
            if (!pending) { bad = 1; next }
            v = substr($0, 12); st = "plain"
            if (substr(v, 1, 25) == "k8s:enc:secretbox:v1:key-") {
              fp = substr(v, 26, 16)
              if (length(fp) == 16 && fp ~ /^[0-9a-f]+$/ && substr(v, 42, 1) == ":") st = "key-" fp
              else st = "enc-other"
            } else if (substr(v, 1, 8) == "k8s:enc:") st = "enc-other"
            print st, key; pending = 0; nv++; next
          }
          substr($0, 1, 10) == "\"Count\" : " { count = substr($0, 11) + 0; counted = 1 }
          END { if (bad || pending || nk == 0 || nk != nv || (counted && count != nk)) exit 1 }' ) > "$1"
}
# encryption_state TABLE KEY: the STATE of KEY in the scan table, or nothing
# when the key is not in it. Never fails.
encryption_state() { awk -v k="$2" '$2 == k { print $1; exit }' "$1" 2>/dev/null || true; }

# encryption_boot_lines SUPLOG: what the supervisor's last boot in SUPLOG
# logged about encryption, one line each: the line that announces a rewrite of
# an installed state root when there is one (a key rotation, or a state root
# not yet rewritten under the coverage), the coverage line, the line of the
# completed rewrite when there was one, the WARNING of a rewrite skipped on
# request (ENCRYPTION_SKIP_WARNING) when there is one, and a bare "UP" when
# the boot reached its banner. The last boot: a file appended to across boots
# holds older ones, and every boot logs the coverage line once, so everything
# before the last one (and the announcement just before it) is dropped.
# The WARNING is taken on either side of the coverage line, the harness not
# depending on where the supervisor logs it: after a coverage line whose boot
# has not reached UP yet it belongs to that boot, anywhere else to the boot
# whose coverage line comes next. One logged after the UP banner, or by a boot
# that follows one that died between its coverage line and UP, is therefore
# not counted: the probe then skips nothing and its checks fail. Never fails.
encryption_boot_lines() {
  awk -v skipw="${ENCRYPTION_SKIP_WARNING}" '
    /rotating the encryption key \(/ || /this state root has not been rewritten under coverage / { pend = pend $0 "\n"; next }
    index($0, skipw) { if (seg != "" && !up) seg = seg $0 "\n"; else pend = pend $0 "\n"; next }
    /encryption at rest: every resource type \(/ { seg = pend $0 "\n"; pend = ""; up = 0; next }
    /encryption at rest: rewrote / { if (seg != "") seg = seg $0 "\n"; next }
    /control plane UP/ { if (seg != "" && !up) { seg = seg "UP\n"; up = 1 } }
    END { printf "%s", seg }' "$1" 2>/dev/null || true
}
# encryption_lines_have LINES TEXT: a line of LINES holds TEXT (a fixed string).
encryption_lines_have() { grep -qF -- "$2" <<<"$1"; }
# encryption_lines_rewrote LINES FP: LINES hold the line of a completed
# rewrite under key FP: at least one object and one type, 0 failures, and the
# coverage recorded.
encryption_lines_rewrote() {
  [ -n "$2" ] || return 1
  grep -qE "encryption at rest: rewrote [1-9][0-9]* object\(s\) across [1-9][0-9]* resource type\(s\) under key $2 in [0-9]+s, 0 failures; coverage ${ENCRYPTION_SCOPE_WANT} recorded" <<<"$1"
}
# encryption_lines_up LINES: the boot the lines are from reached its UP banner.
encryption_lines_up() { grep -qx UP <<<"$1"; }
# encryption_lines_skipped LINES SCOPE: the boot the lines are from skipped its
# rewrite on request and says so consistently: it logged the WARNING, the
# coverage stamp did not move (SCOPE, the content of ENCRYPTION_SCOPE or
# nothing when the file is absent, is not the coverage name) and it reached
# its UP banner.
encryption_lines_skipped() {
  encryption_lines_have "$1" "${ENCRYPTION_SKIP_WARNING}" && [ "$2" != "${ENCRYPTION_SCOPE_WANT}" ] && encryption_lines_up "$1"
}

# encryption_last_applied RESOURCE: the kubectl.kubernetes.io/last-applied-
# configuration annotation of the cluster-scoped RESOURCE (type/name), or
# nothing. It is what `kubectl apply` compares against on the supervisor's
# next boot, so it has to come through a rewrite of the stored objects as it
# was. Never fails; the caller hashes or greps it and never prints it.
encryption_last_applied() {
  "$BIN/kubectl" --kubeconfig "$KC" get "$1" \
    -o jsonpath='{.metadata.annotations.kubectl\.kubernetes\.io/last-applied-configuration}' 2>/dev/null || true
}
# encryption_last_applied_clean ANNOTATION: the annotation holds none of the
# fields only the API server sets. `kubectl apply` writes the manifest it was
# given there; an object read back from the API and written again through a
# client that maintains the annotation would put those fields in it, and the
# supervisor's next apply of that object would then fail. A shell function,
# so the annotation is on no command line.
encryption_last_applied_clean() { ! grep -qE '"(resourceVersion|uid|managedFields)":' <<<"$1"; }

# encryption_probe: every resource type is stored encrypted at rest. On the
# running plane, in this order:
#   1. the ENCRYPTION_SCOPE stamp holds the coverage name (the key stamp is
#      checked by the caller, just before);
#   2. one read of the whole etcd keyspace (encryption_scan): every key under
#      /registry carries the secretbox header with the key the ENCRYPTION
#      stamp names, all but the keys under the four prefixes of
#      ENCRYPTION_PLAIN_RE. On a failure the offending key paths are printed
#      (ten at most, and their number), never a value;
#   3. named samples out of the same read, so a regression reads clearly: a
#      ConfigMap and a Lease the probe creates (default/encryption-probe, deleted at
#      the end), a CustomResourceDefinition and one custom resource of the
#      plane's own are under the key, and the Lease is stored as it is;
#   4. a supervisor-applied object carries a last-applied-configuration
#      annotation with no server-set field in it;
#   5. when the supervisor's log can be read (`up >FILE 2>&1`), the lines of
#      its last boot: the coverage line with the stamped key, and the line of
#      the completed rewrite when that boot made one.
#
# The rewrite of an installed state root and the key rotation happen at boot,
# and verify restarts no supervisor: it attaches to the plane `up` started in
# another process, which holds the secrets. So those two are not driven from
# here; they are recognised. When the last boot in the log was one of them,
# its checks run (6 and 7 below); otherwise each prints one SKIP line that
# says how to make that boot. The procedures, with the plane stopped
# (`down`) in between:
#   upgrade:  remove ${CONTROL_PLANE_STATE_DIR}/ENCRYPTION_SCOPE (the key
#             stamp stays), `up >FILE 2>&1` with the same key, `verify`;
#   rotation: `up >FILE 2>&1` with a new key as CONTROL_PLANE_ENCRYPTION_KEY
#             and the one the state is under as
#             CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS (environment only;
#             hack/native-cluster-from-files.sh reads it from the file named
#             by CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE), `verify`. The
#             state is under the new key from then on: later boots take the
#             new key file, or rotate back the same way.
#   6. upgrade: the boot logged that the state root had not been rewritten
#      under the coverage yet, completed the rewrite with 0 failures and
#      reached its UP banner (which includes the supervisor's own `kubectl
#      apply` of its ProviderConfigs);
#   7. rotation: the boot logged the rotation from the old key to the stamped
#      one, kept the old key for reading, completed the rewrite and reached
#      UP, and the read of 2 finds no value under the old key;
#   8. after either: the annotation of 4 has the hash a verify recorded for
#      the same object under an earlier supervisor, so before that boot
#      (${HOME_DIR}/encryption-last-applied.sha256, written by every verify
#      that has no such comparison to make): the object came through the
#      rewrite with it unchanged. Run verify before the restart, or this is
#      one SKIP line.
#
# A rewrite skipped on request is recognised the same way, from the log. A
# boot with CONTROL_PLANE_ENCRYPTION_REWRITE=skip on which a rewrite was due
# (the key unchanged) rewrites nothing, moves no stamp and logs a WARNING
# (ENCRYPTION_SKIP_WARNING): the plane then runs, on purpose, without the
# coverage recorded. When the last boot's lines hold that WARNING, one check
# says so first: it passes when the WARNING is there, ENCRYPTION_SCOPE is
# absent or does not hold the coverage name, and the boot reached UP. With the
# WARNING and the stamp not at the coverage name, the checks that assert a
# recorded coverage are SKIP lines that give that reason: 1, 2, the two
# samples of 3 that read objects written before that boot (the
# CustomResourceDefinition and the custom resource), the completed rewrite of
# 5, and 6. The ConfigMap and the Lease of 3, written by this verify, are
# still checked, and so are 4 and the coverage line of 5. Nothing is skipped
# without the WARNING in the last boot's lines, nor when the log cannot be
# read, nor when the stamp holds the coverage name beside the WARNING (the
# first check then fails and every other one runs).
#
# The scratch directory (the scan table) is removed on every way out:
# encryption_probe_cleanup at the end, and an EXIT trap for a verify that is
# aborted or interrupted meanwhile, as one_door_states_probe does. The traps
# that were set when the probe started are put back when it ends.
# Runs inside verify (it uses `check`, `fails` and KC).
encryption_probe() {
  # Not the name of the caller's Secret (b3-probe): its audit check reads every
  # audit line that carries that name.
  local k=("$BIN/kubectl" --kubeconfig "$KC") probe=encryption-probe
  local stamp="${CONTROL_PLANE_STATE_DIR}/ENCRYPTION" scope_stamp="${CONTROL_PLANE_STATE_DIR}/ENCRYPTION_SCOPE"
  local record="${HOME_DIR}/encryption-last-applied.sha256"
  local fp="" work="" table="" scanned=0 scan_ok=0 total=0 covered=0 off="" off_n=0 st fn1 c
  local crd=providerconfigs.railway.crossplane.io cr="" la_res="" la="" la_now="" rec_res="" rec_hash="" rec_boot="" la_keep=0 boot=unknown
  local sup="" suplog="" lines="" rot="" rot_old="" rot_new="" rewrote_installed=0
  local scope_now="" skipped=0 prev_traps=""
  # What a SKIP line says in place of a check that asserts a recorded coverage.
  local skip_why="coverage ${ENCRYPTION_SCOPE_WANT} is not recorded because the rewrite was skipped on request: CONTROL_PLANE_ENCRYPTION_REWRITE=skip on the last boot; remove the setting and restart, the next boot runs the rewrite"

  # The supervisor's own lines, when its stderr is a file. Read first: they
  # say whether the last boot skipped its rewrite on request.
  sup="$(sup_pid || true)"
  [ -z "$sup" ] || boot="${sup}-$(awk '{ print $22 }' "/proc/${sup}/stat" 2>/dev/null || true)"
  if [ -n "$sup" ] && [ -f "/proc/${sup}/fd/2" ] && [ -r "/proc/${sup}/fd/2" ]; then suplog="/proc/${sup}/fd/2"; fi
  [ -z "$suplog" ] || lines="$(encryption_boot_lines "$suplog")"
  scope_now="$(cat "$scope_stamp" 2>/dev/null || true)"
  if [ -n "$suplog" ] && encryption_lines_have "$lines" "${ENCRYPTION_SKIP_WARNING}"; then
    check "rewrite skipped on request: the last boot logged the CONTROL_PLANE_ENCRYPTION_REWRITE=skip WARNING, moved no coverage stamp (ENCRYPTION_SCOPE is absent or does not hold ${ENCRYPTION_SCOPE_WANT}) and reached 'control plane UP'" \
      encryption_lines_skipped "$lines" "$scope_now"
    # Skipped only while the stamp agrees with the WARNING; with the coverage
    # name in the stamp every check below runs as on any other boot.
    [ "$scope_now" = "${ENCRYPTION_SCOPE_WANT}" ] || skipped=1
  fi

  if [ "$skipped" = 1 ]; then
    printf 'SKIP  encryption coverage stamped in the state root (ENCRYPTION_SCOPE holds %s): %s\n' "${ENCRYPTION_SCOPE_WANT}" "$skip_why"
  else
    check "encryption coverage stamped in the state root (ENCRYPTION_SCOPE holds ${ENCRYPTION_SCOPE_WANT})" bash -c \
      '[ "$(cat "$1")" = "$2" ]' _ "$scope_stamp" "${ENCRYPTION_SCOPE_WANT}"
  fi
  fp="$(cat "$stamp" 2>/dev/null || true)"
  [[ "$fp" =~ ^[0-9a-f]{16}$ ]] || fp=""

  # The two objects the samples need, made before the read so it holds them.
  "${k[@]}" -n default delete configmap "$probe" --ignore-not-found >/dev/null 2>&1 || true
  "${k[@]}" -n default delete lease.coordination.k8s.io "$probe" --ignore-not-found >/dev/null 2>&1 || true
  check "encryption probe objects are created (ConfigMap default/${probe} and Lease default/${probe})" bash -c '
    "$1" --kubeconfig "$2" -n default create configmap "$3" --from-literal=k=v >/dev/null || exit 1
    printf "apiVersion: coordination.k8s.io/v1\nkind: Lease\nmetadata:\n  name: %s\n  namespace: default\nspec:\n  holderIdentity: native-cluster-verify\n" "$3" \
      | "$1" --kubeconfig "$2" create -f - >/dev/null' _ "$BIN/kubectl" "$KC" "$probe"

  # Under NATIVE_WORK, not /tmp: the table holds key paths of the plane's etcd, and the work tree is the harness's private, git-ignored area.
  work="$(mktemp -d "${NATIVE_WORK}/encryption-probe.XXXXXX")" || work=""
  if [ -z "$work" ]; then
    printf 'FAIL  encryption at rest could not be checked: no scratch directory could be made under %s\n' "$NATIVE_WORK"; fails=$((fails+1))
    "${k[@]}" -n default delete configmap "$probe" --ignore-not-found >/dev/null 2>&1 || true
    "${k[@]}" -n default delete lease.coordination.k8s.io "$probe" --ignore-not-found >/dev/null 2>&1 || true
    return 0
  fi
  # Removed on every way out from here on. The traps set at this point (none,
  # where verify calls the probe today) are kept and put back at the end, so
  # another probe's trap is neither lost nor left pointing at this one.
  prev_traps="$(trap -p EXIT INT TERM)"
  ENCRYPTION_PROBE_WORK="$work"
  trap encryption_probe_cleanup EXIT
  trap 'exit 130' INT TERM
  table="$work/table"
  if encryption_scan "$table"; then scanned=1; else : > "$table"; fi
  total="$(wc -l < "$table" | tr -d ' ')"
  covered="$(grep -cvE "${ENCRYPTION_PLAIN_RE}" "$table" || true)"
  if [ -n "$fp" ]; then
    off="$(grep -vE "${ENCRYPTION_PLAIN_RE}" "$table" | grep -v "^key-${fp} " | cut -d' ' -f2- || true)"
  else
    off="$(grep -vE "${ENCRYPTION_PLAIN_RE}" "$table" | cut -d' ' -f2- || true)"
  fi
  off_n=0; [ -z "$off" ] || off_n="$(printf '%s\n' "$off" | wc -l | tr -d ' ')"
  if [ "$scanned" = 1 ] && [ -n "$fp" ] && [ "$total" -ge "${ENCRYPTION_SCAN_MIN}" ] && [ "$covered" -gt 0 ] && [ "$off_n" -eq 0 ]; then scan_ok=1; fi
  if [ "$skipped" = 1 ]; then
    printf 'SKIP  every resource type is stored encrypted (one read of the whole keyspace under /registry in etcd): %s\n' "$skip_why"
  else
    check "every resource type is stored encrypted: each key under /registry in etcd has a value that starts with k8s:enc:secretbox:v1:key-<the ENCRYPTION stamp>:, all but the keys under /registry/events/, /registry/leases/, /registry/masterleases/ and /registry/ranges/ (one read of the whole keyspace, ${ENCRYPTION_SCAN_MIN} keys at least)" \
      test "$scan_ok" = 1
  fi
  if [ "$skipped" != 1 ] && [ "${_check_ok}" != 1 ]; then
    if [ "$scanned" != 1 ]; then
      printf 'the keyspace could not be read: etcdctl get /registry --prefix -w fields failed, or its output held no key, a key without a value, or another number of keys than its Count\n' >&2
    elif [ -z "$fp" ]; then
      printf 'no 16-hex key fingerprint in %s to compare the stored values against\n' "$stamp" >&2
    elif [ "$off_n" -gt 0 ]; then
      printf '%s of %s key(s) outside the four prefixes are not stored under key-%s (%s key(s) read); key paths, ten at most:\n' "$off_n" "$covered" "$fp" "$total" >&2
      printf '%s\n' "$off" | head -n 10 >&2
    else
      printf 'the read saw %s key(s) under /registry, %s of them outside the four prefixes; a plane of this harness holds %s or more\n' "$total" "$covered" "${ENCRYPTION_SCAN_MIN}" >&2
    fi
  fi

  # The samples, out of the same read.
  st="$(encryption_state "$table" "/registry/configmaps/default/${probe}")"
  check "a ConfigMap (default/${probe}) is stored encrypted under the stamped key" test "$st" = "key-${fp:-none}"
  st="$(encryption_state "$table" "/registry/apiextensions.k8s.io/customresourcedefinitions/${crd}")"
  # The two samples that read objects written before the last boot say nothing
  # after a rewrite skipped on request: the ConfigMap above, written just now,
  # is the sample that still holds then.
  if [ "$skipped" = 1 ]; then
    printf 'SKIP  a CustomResourceDefinition (%s) is stored encrypted under the stamped key: %s\n' "$crd" "$skip_why"
  else
    check "a CustomResourceDefinition (${crd}) is stored encrypted under the stamped key" test "$st" = "key-${fp:-none}"
  fi
  # A custom resource every harness plane has: a ProviderConfig the supervisor
  # makes when it was given the provider's token, else the registration of the
  # first composition function, else one of the plane's own Compositions.
  fn1="$(functions_list)"; fn1="${fn1%% *}"
  for c in /registry/railway.crossplane.io/providerconfigs/default \
           /registry/digitalocean.crossplane.io/providerconfigs/default \
           "/registry/pkg.crossplane.io/functions/${fn1:-none}"; do
    if [ -n "$(encryption_state "$table" "$c")" ]; then cr="$c"; break; fi
  done
  [ -n "$cr" ] || cr="$(awk 'index($2, "/registry/apiextensions.crossplane.io/compositions/") == 1 { print $2; exit }' "$table" 2>/dev/null || true)"
  if [ "$skipped" = 1 ]; then
    printf 'SKIP  a custom resource is stored encrypted under the stamped key: %s\n' "$skip_why"
  elif [ -n "$cr" ]; then
    st="$(encryption_state "$table" "$cr")"
    check "a custom resource (${cr}) is stored encrypted under the stamped key" test "$st" = "key-${fp:-none}"
  else
    printf 'FAIL  a custom resource is stored encrypted under the stamped key (the read found no ProviderConfig default, no Function and no Composition to look at)\n'; fails=$((fails+1))
  fi
  st="$(encryption_state "$table" "/registry/leases/default/${probe}")"
  check "a Lease (default/${probe}) is stored as it is, with no encryption header (events and leases are exempt by design)" test "$st" = plain

  # A supervisor-applied object and its last-applied-configuration.
  for c in providerconfig.railway.crossplane.io/default providerconfig.digitalocean.crossplane.io/default \
           "function.pkg.crossplane.io/${fn1:-none}"; do
    la="$(encryption_last_applied "$c")"
    if [ -n "$la" ]; then la_res="$c"; break; fi
  done
  if [ -n "$la_res" ]; then
    la_now="$(printf '%s' "$la" | sha256sum | cut -c1-64)"
    check "a supervisor-applied object (${la_res}) carries a kubectl.kubernetes.io/last-applied-configuration annotation with no server-set field in it (resourceVersion, uid, managedFields)" \
      encryption_last_applied_clean "$la"
  else
    printf 'SKIP  a supervisor-applied object carries a last-applied-configuration annotation with no server-set field in it (neither ProviderConfig default nor a Function has the annotation on this plane: no provider token was given to up and the functions are off)\n'
  fi
  la=""

  # The supervisor's own lines (read at the top), when its stderr is a file.
  if [ -z "$suplog" ]; then
    printf 'SKIP  supervisor log lines about encryption at rest: the coverage line, the completed rewrite, and the boots that rewrite an installed state root (the coverage upgrade and the key rotation) with the last-applied-configuration comparison after them (the supervisor'"'"'s stderr is not a regular file verify can read; start the plane with: %s up >FILE 2>&1)\n' "$0"
  else
    check "supervisor's last boot logged 'encryption at rest: every resource type (all but ${ENCRYPTION_EXEMPT_WANT}), secretbox, key <the ENCRYPTION stamp>'" \
      encryption_lines_have "$lines" "encryption at rest: every resource type (all but ${ENCRYPTION_EXEMPT_WANT}), secretbox, key ${fp:-<no stamp>}"
    # After a rewrite skipped on request the boot made no upgrade, whatever it
    # announced: 6 and 8 are for a boot that rewrote.
    if [ "$skipped" != 1 ] && encryption_lines_have "$lines" "this state root has not been rewritten under coverage ${ENCRYPTION_SCOPE_WANT} yet"; then rewrote_installed=1; fi
    rot="$(sed -nE 's/.*rotating the encryption key \(([0-9a-f]{16}) -> ([0-9a-f]{16})\).*/\1 \2/p' <<<"$lines" | tail -n 1)"
    if [ -n "$rot" ]; then rot_old="${rot%% *}"; rot_new="${rot##* }"; fi
    if [ "$skipped" = 1 ]; then
      printf 'SKIP  supervisor'"'"'s last boot completed its rewrite (rewrote <n> object(s) ... 0 failures; coverage %s recorded): %s\n' "${ENCRYPTION_SCOPE_WANT}" "$skip_why"
    elif [ "$rewrote_installed" = 1 ] || [ -n "$rot" ] || encryption_lines_have "$lines" "encryption at rest: rewrote "; then
      check "supervisor's last boot completed its rewrite: it logged 'encryption at rest: rewrote <n> object(s) across <m> resource type(s) under key <the ENCRYPTION stamp> in <s>s, 0 failures; coverage ${ENCRYPTION_SCOPE_WANT} recorded'" \
        encryption_lines_rewrote "$lines" "$fp"
    else
      printf 'SKIP  the line of a completed rewrite (rewrote <n> object(s) ... 0 failures; coverage %s recorded): the last boot in the supervisor'"'"'s log made no rewrite, both stamps matching what it ran with (a boot on a new state root, a coverage upgrade or a key rotation makes one)\n' "${ENCRYPTION_SCOPE_WANT}"
    fi

    # 6. The coverage upgrade of an installed state root.
    # This block and the rotation's assert the completed rewrite again, which
    # the check just above has made already. That is plumbing, not a second
    # opinion: each is one line whose title states the whole boot, and what
    # `check` runs for it is one bash -c that sees its arguments only, not the
    # outcome of an earlier check. Left as it is; it costs one grep.
    if [ "$skipped" = 1 ]; then
      printf 'SKIP  coverage upgrade of an installed state root: %s\n' "$skip_why"
    elif [ "$rewrote_installed" = 1 ]; then
      check "coverage upgrade: the last boot logged 'this state root has not been rewritten under coverage ${ENCRYPTION_SCOPE_WANT} yet' for the stamped key, completed the rewrite with 0 failures and reached 'control plane UP' (after the supervisor's own kubectl apply of its objects)" bash -c "$(declare -f encryption_lines_have encryption_lines_rewrote encryption_lines_up); ENCRYPTION_SCOPE_WANT='${ENCRYPTION_SCOPE_WANT}'"'
        [ -n "$2" ] || exit 1
        encryption_lines_have "$1" "this state root has not been rewritten under coverage ${ENCRYPTION_SCOPE_WANT} yet; every stored object is rewritten under key $2 once the API server is up" || exit 1
        encryption_lines_rewrote "$1" "$2" && encryption_lines_up "$1"' _ "$lines" "$fp"
    else
      printf 'SKIP  coverage upgrade of an installed state root (the last boot in the supervisor'"'"'s log was not one; to make it: %s down, remove %s, up >FILE 2>&1 with the same key, verify)\n' "$0" "$scope_stamp"
    fi

    # 7. The key rotation.
    if [ -n "$rot" ]; then
      check "key rotation: the last boot logged 'rotating the encryption key (<old> -> <the ENCRYPTION stamp>)' and '(+ previous <old> for reading)', completed the rewrite under the new key with 0 failures and reached 'control plane UP'" bash -c "$(declare -f encryption_lines_have encryption_lines_rewrote encryption_lines_up); ENCRYPTION_SCOPE_WANT='${ENCRYPTION_SCOPE_WANT}'"'
        [ -n "$2" ] && [ "$4" = "$2" ] && [ "$3" != "$2" ] || exit 1
        encryption_lines_have "$1" "rotating the encryption key ($3 -> $2); every stored object is re-encrypted once the API server is up" || exit 1
        encryption_lines_have "$1" "secretbox, key $2 (+ previous $3 for reading)" || exit 1
        encryption_lines_rewrote "$1" "$2" && encryption_lines_up "$1"' _ "$lines" "$fp" "$rot_old" "$rot_new"
      check "key rotation: no value in etcd is left under the old key (the same read: none starts with k8s:enc:secretbox:v1:key-<old>:) and every covered key is under the new one" bash -c '
        [ "$2" = 1 ] && [ "$3" = 0 ] && [ -n "$4" ] && ! grep -q "^key-$4 " "$1"' _ "$table" "$scanned" "$off_n" "$rot_old"
    else
      printf 'SKIP  key rotation (the last boot in the supervisor'"'"'s log was not one; to make it: %s down, then up >FILE 2>&1 with a new key as CONTROL_PLANE_ENCRYPTION_KEY and the current one as CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS, from files through hack/native-cluster-from-files.sh and CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS_FILE, then verify; the state is under the new key from then on)\n' "$0"
    fi

    # 8. After either: the annotation came through the rewrite unchanged.
    # The record is "RESOURCE SHA256 BOOT", BOOT being the supervisor it was
    # taken under (pid and start time): only a hash taken under an earlier
    # supervisor was taken before this boot's rewrite.
    if [ "$rewrote_installed" = 1 ] || [ -n "$rot" ]; then
      if [ -f "$record" ]; then read -r rec_res rec_hash rec_boot < "$record" || true; fi
      if [ -n "$la_res" ] && [ "$rec_res" = "$la_res" ] && [ -n "$rec_hash" ] && [ -n "$rec_boot" ] && [ "$rec_boot" != "$boot" ]; then
        la_keep=1
        check "after the rewrite of the installed state root, the last-applied-configuration annotation of ${la_res} is unchanged (same sha256 as a verify recorded before that boot)" \
          test "$rec_hash" = "$la_now"
        [ "${_check_ok}" = 1 ] || printf 'the annotation of %s differs from the one recorded in %s. If the manifest the supervisor applies for it was changed on purpose between the two boots, remove that file and run verify again\n' "$la_res" "$record" >&2
      else
        printf 'SKIP  the last-applied-configuration annotation of a supervisor-applied object is unchanged after the rewrite of the installed state root (no hash of %s was recorded by a verify before that boot; run verify before the restart)\n' "${la_res:-such an object}"
      fi
    fi
  fi
  # Recorded for the comparison after a later boot. A record taken before a
  # rewriting boot is kept while that boot is the last one, so a second verify
  # compares against it again (and a failed comparison keeps its evidence).
  if [ -n "$la_res" ] && [ "$la_keep" = 0 ]; then printf '%s %s %s\n' "$la_res" "$la_now" "$boot" > "$record"; fi

  "${k[@]}" -n default delete configmap "$probe" --ignore-not-found >/dev/null 2>&1 || true
  "${k[@]}" -n default delete lease.coordination.k8s.io "$probe" --ignore-not-found >/dev/null 2>&1 || true
  # The scratch directory, then the traps as they were before the probe.
  encryption_probe_cleanup
  trap - EXIT INT TERM
  [ -z "$prev_traps" ] || eval "$prev_traps"
}

# ---- plane keys --------------------------------------------------------------
# Mirror of the supervisor's file format (control-plane.sh, "Step 0a"): the
# first line of pki.sealed. A format change there changes this.
PLANE_KEYS_SEAL_VERSION="pki-seal-v1"

# plane_keys_boot_lines SUPLOG: what the supervisor's last boot in SUPLOG
# logged about the plane's keys, one line each: every "plane keys:" line (how
# they are kept, a migration, plain copies removed, pki.sealed written again),
# the line that announces a rotation of the wrap key, the line of a newly
# generated cluster CA (a new state root), the line of a reissued exported
# admin certificate, and a bare "UP" when the boot reached its banner. These
# lines hold paths and key fingerprints, never a key. The last boot: a file
# appended to across boots holds older ones, so the first such line after an
# UP banner starts over. A boot that died before its banner therefore reads
# as one with the boot after it. Never fails.
plane_keys_boot_lines() {
  awk '
    /plane keys: / || /rotating the plane-key wrap \(/ || / generating control-plane-ca/ || / issuing client certificate admin \(/ {
      if (up) { seg = ""; up = 0 }
      seg = seg $0 "\n"; next
    }
    /control plane UP/ { if (seg != "" && !up) { seg = seg "UP\n"; up = 1 } }
    END { printf "%s", seg }' "$1" 2>/dev/null || true
}
# plane_keys_status LINES: the last line of LINES in which a boot says how it
# keeps the keys (stored unwrapped, stored wrapped, or unwrapped on request),
# or nothing. Never fails.
plane_keys_status() {
  grep -E 'plane keys: (stored (un)?wrapped on the volume|unwrapped \()' <<<"$1" | tail -n 1 || true
}
# plane_keys_status_plain STATUS: that line says the keys are plain files on
# the volume: the line of every boot without a wrap key, or the line of the
# boot that unpacked pki.sealed on request.
plane_keys_status_plain() {
  case "$1" in
    *"plane keys: stored unwrapped on the volume"*|*"plane keys: unwrapped (CONTROL_PLANE_PKI_UNWRAP=true)"*) return 0 ;;
  esac
  return 1
}
# plane_keys_status_wrapped STATUS FP: that line says the keys are stored
# wrapped under the key with fingerprint FP.
plane_keys_status_wrapped() {
  [ -n "$2" ] || return 1
  case "$1" in *"plane keys: stored wrapped on the volume (pki.sealed), key $2"*) return 0 ;; esac
  return 1
}
# plane_keys_wrapped_without STATUS FP LINES TEXT: the boot LINES are from
# says the keys are stored wrapped under the key with fingerprint FP (STATUS,
# from plane_keys_status) and no line of LINES holds TEXT (a fixed string).
# The first half keeps an absence from passing on lines that are empty or of
# another kind of boot.
plane_keys_wrapped_without() {
  plane_keys_status_wrapped "$1" "$2" && ! encryption_lines_have "$3" "$4"
}
# plane_keys_lines_then LINES A B: a line of LINES holding B comes after a
# line holding A (fixed strings).
plane_keys_lines_then() {
  awk -v a="$2" -v b="$3" 'index($0, a) { seen = 1; next } seen && index($0, b) { ok = 1 } END { exit ok ? 0 : 1 }' <<<"$1"
}
# plane_keys_boot_ok LINES FP FIRST: the boot LINES are from logged FIRST,
# then that the keys are stored wrapped under the key with fingerprint FP, and
# reached its UP banner.
plane_keys_boot_ok() {
  [ -n "$2" ] || return 1
  plane_keys_lines_then "$1" "$3" "plane keys: stored wrapped on the volume (pki.sealed), key $2" && encryption_lines_up "$1"
}
# plane_keys_rotation_ok LINES FP OLD NEW: the boot rotated the wrap from OLD
# to NEW, NEW is the recorded fingerprint FP and not OLD, and the boot then
# stored the keys under it and reached UP.
plane_keys_rotation_ok() {
  [ -n "$2" ] && [ "$4" = "$2" ] && [ "$3" != "$2" ] || return 1
  plane_keys_boot_ok "$1" "$2" "rotating the plane-key wrap ($3 -> $4); pki.sealed is written again under the new key before anything starts"
}
# plane_keys_sealed_shape FILE: FILE is a regular file of mode 600 that starts
# with the version line and a tag line of 64 lowercase hex characters. Two
# bounded reads, as in the supervisor: nothing past the tag is read.
plane_keys_sealed_shape() {
  local version="" tag=""
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  [ "$(stat -c %a "$1" 2>/dev/null)" = 600 ] || return 1
  { IFS= read -r -n 32 version && IFS= read -r -n 80 tag; } 2>/dev/null < "$1" || return 1
  [ "$version" = "${PLANE_KEYS_SEAL_VERSION}" ] && [[ "$tag" =~ ^[0-9a-f]{64}$ ]]
}
# plane_keys_sealed_opaque FILE: no line of FILE holds the marker of a PEM key
# or certificate. Only the count grep prints is read, never a byte of the
# file; a file that cannot be read gives no count and fails.
plane_keys_sealed_opaque() {
  local n
  n="$(grep -a -c -e 'PRIVATE KEY' -e 'BEGIN CERTIFICATE' "$1" 2>/dev/null || true)"
  [ "$n" = 0 ]
}
# plane_keys_volume_left DIR: the paths under DIR, one per line, that are not
# directories and are not DIR/encryption.key (the generated encryption key of
# a plane booted without CONTROL_PLANE_ENCRYPTION_KEY lives there and is not
# one of the wrapped files). Nothing when DIR is absent or holds none; a DIR
# that cannot be listed is reported as a line, so it cannot pass as empty.
# Names only. Never fails.
plane_keys_volume_left() {
  [ -d "$1" ] || return 0
  if [ ! -r "$1" ] || [ ! -x "$1" ]; then printf '%s (cannot be listed)\n' "$1"; return 0; fi
  find "$1" -mindepth 1 ! -type d ! -path "$1/encryption.key" 2>/dev/null || true
}
# plane_keys_fp KEY: the fingerprint the supervisor records for a wrap key
# (its key_fp): the first 16 hex characters of the sha256 of the key string.
# printf is a builtin and sha256sum reads a pipe: the key is an argument of
# no process.
plane_keys_fp() { printf '%s' "$1" | sha256sum | cut -c1-16; }
# plane_keys_file_hash FILE: the sha256 of FILE, or nothing when it cannot be
# read. Never fails.
plane_keys_file_hash() {
  local h
  h="$({ sha256sum < "$1"; } 2>/dev/null | cut -c1-64)" || h=""
  printf '%s' "$h"
}
# plane_keys_kubeconfig_hash FILE FIELD [decode]: the sha256 of the value of
# the first `FIELD:` line of kubeconfig FILE, as written or, with `decode`,
# base64-decoded; nothing when the file or the field is missing. The value
# goes from awk to sha256sum on a pipe: it is never held in a variable, never
# an argument and never printed, so this is safe for client-key-data. Never
# fails.
plane_keys_kubeconfig_hash() {
  local h
  if [ "${3:-}" = decode ]; then
    h="$({ awk -v f="$2:" '$1 == f { print $2; found = 1; exit } END { if (!found) exit 1 }' "$1"; } 2>/dev/null \
      | base64 -d 2>/dev/null | sha256sum | cut -c1-64)" || h=""
  else
    h="$({ awk -v f="$2:" '$1 == f { print $2; found = 1; exit } END { if (!found) exit 1 }' "$1"; } 2>/dev/null \
      | sha256sum | cut -c1-64)" || h=""
  fi
  printf '%s' "$h"
}
# plane_keys_same A B...: every argument is the same non-empty string.
plane_keys_same() {
  local a="$1" x
  [ -n "$a" ] || return 1
  for x in "$@"; do [ "$x" = "$a" ] || return 1; done
}
# plane_keys_unclassified DIR: the names under DIR, dot names included, that
# are in neither of the supervisor's two lists for the working directory of
# wrapped keys (PKI_PERSISTENT, what pki.sealed holds, and PKI_PER_BOOT, what
# every boot makes again), one per line, anything outside [A-Za-z0-9._-] shown
# as "?"; *.tmp is ignored, as the supervisor's own pki_classify_or_fail
# ignores it. The lists and the test of a name (pki_name_in) are the
# supervisor's: control-plane.sh is sourced in a subshell, as one_door_run
# does, so a name added to bootstrap_pki without a list is found here with no
# copy of the lists to keep. Nothing is written and no file is opened: names
# only. Returns 1, printing nothing, when the supervisor cannot be sourced or
# defines no lists, or DIR cannot be listed, so neither passes as "all
# classified".
plane_keys_unclassified() {
  (
    export CONTROL_PLANE_HOME="${HOME_DIR}" CONTROL_PLANE_BIN_DIR="${BIN}"
    # shellcheck source=cluster/images/control-plane/control-plane.sh
    source "${REPO}/cluster/images/control-plane/control-plane.sh" >/dev/null 2>&1 || exit 1
    [ -n "${PKI_PERSISTENT:-}" ] && [ -n "${PKI_PER_BOOT:-}" ] && declare -F pki_name_in >/dev/null || exit 1
    [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ] || exit 1
    for p in "$1"/* "$1"/.[!.]* "$1"/..?*; do
      [ -e "$p" ] || [ -L "$p" ] || continue   # a pattern that matched nothing
      n="${p##*/}"
      case "$n" in *.tmp) continue ;; esac
      pki_name_in "${PKI_PERSISTENT}" "$n" || pki_name_in "${PKI_PER_BOOT}" "$n" || printf '%s\n' "${n//[!A-Za-z0-9._-]/?}"
    done
    exit 0
  )
}

# plane_keys_probe: how the plane keeps its own keys (the CAs, the service
# account key, the serving and the exported client certificates, the bearer
# token file), and that a restart keeps them. Passive, like encryption_probe:
# verify restarts no supervisor and holds no state of its own beyond one
# record of hashes, so the kind of the last boot is read from the supervisor's
# log when `up` was started as `up >FILE 2>&1`.
#
# A plane on plain files (no pki.sealed in the state root), three lines:
#   1. the last boot logged that the keys are plain files on the volume (one
#      SKIP line when the log cannot be read);
#   2. one SKIP line that names the wrapped run;
#   3. the continuity line (below).
#
# A plane on wrapped keys (pki.sealed), in this order:
#   a. pki.sealed is a regular file of mode 600 with the version line and a
#      64-hex tag line;
#   b. it holds no PEM marker of a key or a certificate (counts only);
#   c. the PKI_KEY record is a 16-hex fingerprint and, when verify was given
#      CONTROL_PLANE_PKI_KEY, the fingerprint of that key;
#   g. with that key (and CONTROL_PLANE_PKI_KEY_PREVIOUS, when verify has one),
#      its value is on no process command line (value_on_no_command_line, the
#      check the provider tokens get); c's comparison and g are one SKIP line
#      when verify was not given the key;
#   d. nothing but an optional encryption.key is left under the volume's pki/
#      (names are printed on a FAIL, never contents);
#   e. the working directory under the run directory has mode 700 and holds
#      ca.key;
#   j. every name in it is in the supervisor's PKI_PERSISTENT (what pki.sealed
#      holds) or PKI_PER_BOOT (what every boot makes again), *.tmp ignored
#      (plane_keys_unclassified, which sources control-plane.sh for the two
#      lists): a file in neither would be gone at the next boot. The names in
#      neither are printed on a FAIL, never contents;
#   h. the CA in the exported kubeconfig is the working directory's ca.crt
#      (both hashed);
#   f. the last boot logged that the keys are stored wrapped under the
#      recorded key;
#   k. that boot did not log 'plane keys: wrapped, but the encryption key is a
#      plain file on the volume', the line of a wrapped plane booted without
#      CONTROL_PLANE_ENCRYPTION_KEY. Which of the two the plane is cannot be
#      read off the plane, so k is checked only when verify was given the
#      encryption key and its fingerprint is the ENCRYPTION stamp (the state
#      is under the key from outside, as with
#      hack/native-cluster-from-files.sh); it is one SKIP line otherwise. The
#      key is only fingerprinted, in the shell;
#   then the migration (the boot that found plain files and wrapped them) and
#   the rotation (the boot that took CONTROL_PLANE_PKI_KEY_PREVIOUS), each
#   checked when the last boot in the log was one (its own line, then the
#   stored-wrapped line with the recorded fingerprint, then the UP banner)
#   and one SKIP line with the commands otherwise. f, k and these two are one
#   SKIP line when the log cannot be read;
#   and the continuity line.
#
# Continuity, in both modes, one line: the sha256 of the CA certificate in the
# directory the plane runs on (plane_pki_dir) and of client-key-data in
# kubeconfig-external are kept in ${HOME_DIR}/plane-keys.sha256 (two hashes;
# `clean` removes it with the rest of the harness home) and compared with what
# the previous verify recorded, so a restart, a migration and a rotation are
# each shown to keep the cluster CA and the exported admin identity. It is a
# SKIP line when there is no earlier record, or when the last boot in the log
# generated a new cluster CA (a new state root); when that boot reissued the
# exported admin certificate (its policy: past half its lifetime, or a changed
# CONTROL_PLANE_CLIENT_CERT_DAYS), the CA alone is compared. A failed
# comparison keeps the old record, as its evidence.
#
# No secret is read into a variable or printed here except the wrap key and
# the encryption key verify was handed, which stay in its environment (each is
# fingerprinted in the shell, and only the fingerprint is compared): the
# checks read file modes, two header lines, counts, names, hashes and the
# supervisor's log lines.
# Runs inside verify (it uses `check` and `fails`).
plane_keys_probe() {
  local sealed="${CONTROL_PLANE_STATE_DIR}/pki.sealed" stamp_file="${CONTROL_PLANE_STATE_DIR}/PKI_KEY"
  local vol="${CONTROL_PLANE_STATE_DIR}/pki" work="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}/pki"
  local kc_ext="${HOME_DIR}/kubeconfig-external" record="${HOME_DIR}/plane-keys.sha256"
  # The wrapper that hands the secrets over from files, beside this script
  # (the same directory as $0, which is how the wrapper itself finds this
  # one), and the command line the SKIP lines print for it.
  local wrapper_script="" wrapper=""
  local sup="" suplog="" lines="" status="" stamp="" fp="" left="" left_n=0 rot="" rot_old="" rot_new=""
  local dir="" ca_now="" key_now="" rec_ca="" rec_key="" fresh=0 reissued=0 keep=0
  local unclassified="" classified=0 unclassified_n=0 enc_stamp="" enc_fp=""
  local how_log="the supervisor's stderr is not a regular file verify can read; start the plane with: $0 up >FILE 2>&1"
  # What the supervisor logs, after its stored-wrapped line, on a wrapped
  # plane whose encryption key is the generated file under the volume's pki/
  # (seal_pki_store in control-plane.sh; a change of that line changes this).
  local plain_enc_line="plane keys: wrapped, but the encryption key is a plain file on the volume"
  wrapper_script="$(dirname "$0")/native-cluster-from-files.sh"
  wrapper="${wrapper_script} KEYFILE RAILWAY_TOKENFILE DIGITALOCEAN_TOKENFILE"

  sup="$(sup_pid || true)"
  if [ -n "$sup" ] && [ -f "/proc/${sup}/fd/2" ] && [ -r "/proc/${sup}/fd/2" ]; then suplog="/proc/${sup}/fd/2"; fi
  [ -z "$suplog" ] || lines="$(plane_keys_boot_lines "$suplog")"
  status="$(plane_keys_status "$lines")"
  dir="$(plane_pki_dir)"

  if [ ! -f "$sealed" ]; then
    # Plain files under the volume's pki/, as before pki.sealed existed.
    if [ -n "$suplog" ]; then
      check "plane keys: supervisor's last boot logged that the plane's keys are plain files on the volume ('plane keys: stored unwrapped on the volume', or 'plane keys: unwrapped (CONTROL_PLANE_PKI_UNWRAP=true)' on the boot that unpacked pki.sealed)" \
        plane_keys_status_plain "$status"
    else
      printf 'SKIP  plane keys: supervisor log line saying that the plane'"'"'s keys are plain files on the volume (%s)\n' "$how_log"
    fi
    printf 'SKIP  plane keys stored wrapped: pki.sealed and its PKI_KEY record, no key file left under the volume'"'"'s pki/, the working directory and the classification of its files, the wrap key on no command line, the supervisor'"'"'s log lines, the migration and the rotation (this plane was booted without a wrap key and its state root holds no pki.sealed; to make that run: %s down, then CONTROL_PLANE_PKI_KEY_FILE=<a file holding its own openssl rand -base64 32, not the encryption key> %s up >FILE 2>&1, then the same command line with verify)\n' "$0" "$wrapper"
  else
    stamp="$(cat "$stamp_file" 2>/dev/null || true)"
    [[ "$stamp" =~ ^[0-9a-f]{16}$ ]] || stamp=""
    # The wrap key verify was handed, trimmed as the supervisor trims it and
    # exported so the command-line check below reads it by name.
    if [ -n "${CONTROL_PLANE_PKI_KEY:-}" ]; then
      CONTROL_PLANE_PKI_KEY="${CONTROL_PLANE_PKI_KEY//[[:space:]]/}"
      export CONTROL_PLANE_PKI_KEY
      fp="$(plane_keys_fp "${CONTROL_PLANE_PKI_KEY}")" || fp=""
    fi
    if [ -n "${CONTROL_PLANE_PKI_KEY_PREVIOUS:-}" ]; then
      CONTROL_PLANE_PKI_KEY_PREVIOUS="${CONTROL_PLANE_PKI_KEY_PREVIOUS//[[:space:]]/}"
      export CONTROL_PLANE_PKI_KEY_PREVIOUS
    fi

    check "plane keys: pki.sealed in the state root is a regular file of mode 600 whose first line is ${PLANE_KEYS_SEAL_VERSION} and whose second is a tag of 64 lowercase hex characters" \
      plane_keys_sealed_shape "$sealed"
    check "plane keys: pki.sealed holds neither the bytes 'PRIVATE KEY' nor 'BEGIN CERTIFICATE' (grep -a -c, the count only)" \
      plane_keys_sealed_opaque "$sealed"
    check "plane keys: the PKI_KEY record in the state root is a fingerprint of 16 hex characters" test -n "$stamp"
    if [ -n "${CONTROL_PLANE_PKI_KEY:-}" ]; then
      check "plane keys: the PKI_KEY record is the fingerprint of the CONTROL_PLANE_PKI_KEY verify was given (the first 16 hex characters of the sha256 of the key string; verify needs the same wrap key as up)" \
        plane_keys_same "$fp" "$stamp"
      check "plane keys: the CONTROL_PLANE_PKI_KEY value (and the CONTROL_PLANE_PKI_KEY_PREVIOUS value, when verify was given one) is on no process command line" bash -c "$(declare -f value_on_no_command_line)"'
        value_on_no_command_line CONTROL_PLANE_PKI_KEY || exit 1
        [ -z "${CONTROL_PLANE_PKI_KEY_PREVIOUS:-}" ] || value_on_no_command_line CONTROL_PLANE_PKI_KEY_PREVIOUS'
    else
      printf 'SKIP  plane keys: the PKI_KEY record is the fingerprint of the wrap key, and the wrap key value is on no process command line (CONTROL_PLANE_PKI_KEY unset for verify; give verify the same CONTROL_PLANE_PKI_KEY_FILE as up, through %s)\n' "$wrapper_script"
    fi
    left="$(plane_keys_volume_left "$vol")"
    left_n=0; [ -z "$left" ] || left_n="$(printf '%s\n' "$left" | wc -l | tr -d ' ')"
    check "plane keys: no file is left under the volume's pki/ other than an optional encryption.key (the keys are in pki.sealed alone)" \
      test -z "$left"
    [ "${_check_ok}" = 1 ] || printf '%s path(s) under %s besides encryption.key; names, ten at most: %s\n' \
      "$left_n" "$vol" "$(printf '%s\n' "$left" | head -n 10 | tr '\n' ' ')" >&2
    check "plane keys: the working directory of the plane's keys (pki under the run directory) has mode 700 and holds ca.key" bash -c \
      '[ -d "$1" ] && [ "$(stat -c %a "$1")" = 700 ] && [ -f "$1/ca.key" ]' _ "$work"
    # Every name there against the supervisor's own two lists. The names in
    # neither are kept for the FAIL's detail; a list that could not be read
    # is a FAIL too, with its own detail.
    classified=0; unclassified=""
    if unclassified="$(plane_keys_unclassified "$work")"; then classified=1; fi
    unclassified_n=0; [ -z "$unclassified" ] || unclassified_n="$(printf '%s\n' "$unclassified" | wc -l | tr -d ' ')"
    check "plane keys: every file of the working directory is classified (sealed or per-boot): each name in pki under the run directory is in the supervisor's PKI_PERSISTENT or PKI_PER_BOOT (the two lists read by sourcing control-plane.sh; *.tmp ignored)" \
      test "${classified}:${unclassified_n}" = 1:0
    if [ "${_check_ok}" != 1 ]; then
      if [ "$classified" != 1 ]; then
        printf 'the names under %s could not be compared with the lists: control-plane.sh could not be sourced or defines no PKI_PERSISTENT and PKI_PER_BOOT, or the directory cannot be listed\n' "$work" >&2
      else
        printf '%s name(s) under %s in neither PKI_PERSISTENT nor PKI_PER_BOOT (add each to one of the two lists in control-plane.sh); names, ten at most: %s\n' \
          "$unclassified_n" "$work" "$(printf '%s\n' "$unclassified" | head -n 10 | tr '\n' ' ')" >&2
      fi
    fi
    check "plane keys: the exported kubeconfig's CA (certificate-authority-data of kubeconfig-external) is the working directory's ca.crt (sha256 of both compared)" \
      plane_keys_same "$(plane_keys_kubeconfig_hash "$kc_ext" certificate-authority-data decode)" "$(plane_keys_file_hash "${work}/ca.crt")"

    if [ -z "$suplog" ]; then
      printf 'SKIP  plane keys: supervisor log lines: '"'"'plane keys: stored wrapped on the volume (pki.sealed), key <the PKI_KEY record>'"'"', the absence of '"'"'%s'"'"', and the boots that write pki.sealed anew (the migration of plain keys and the rotation of the wrap key) (%s)\n' "$plain_enc_line" "$how_log"
    else
      check "plane keys: supervisor's last boot logged 'plane keys: stored wrapped on the volume (pki.sealed), key <the PKI_KEY record>'" \
        plane_keys_status_wrapped "$status" "$stamp"
      # k. The line of a wrapped plane whose encryption key is a file on the
      # volume must be absent when the state is under the key verify was
      # given from outside. The key is trimmed as the supervisor trims it and
      # fingerprinted in the shell (plane_keys_fp: a builtin and a pipe); only
      # the fingerprint is compared, with the ENCRYPTION stamp. Absence is
      # asserted beside the stored-wrapped line, which the supervisor logs
      # just before, so lines that could not be read do not pass.
      enc_stamp="$(cat "${CONTROL_PLANE_STATE_DIR}/ENCRYPTION" 2>/dev/null || true)"
      [[ "$enc_stamp" =~ ^[0-9a-f]{16}$ ]] || enc_stamp=""
      enc_fp=""
      if [ -n "${CONTROL_PLANE_ENCRYPTION_KEY:-}" ]; then
        enc_fp="$(plane_keys_fp "${CONTROL_PLANE_ENCRYPTION_KEY//[[:space:]]/}")" || enc_fp=""
      fi
      if [ -n "$enc_fp" ] && [ "$enc_fp" = "$enc_stamp" ]; then
        check "plane keys: supervisor's last boot logged the stored-wrapped line and not '${plain_enc_line}' (the state is under the CONTROL_PLANE_ENCRYPTION_KEY verify was given: its fingerprint is the ENCRYPTION stamp, so the encryption key came from outside the volume)" \
          plane_keys_wrapped_without "$status" "$stamp" "$lines" "$plain_enc_line"
      else
        printf 'SKIP  plane keys: supervisor'"'"'s last boot did not log '"'"'%s'"'"' (verify cannot tell whether this plane was booted with CONTROL_PLANE_ENCRYPTION_KEY from outside: the variable is unset for verify, or its fingerprint is not the ENCRYPTION stamp; give verify the same key file as up, through %s)\n' "$plain_enc_line" "$wrapper_script"
      fi
      # The migration: a boot with the wrap key on a state root of plain files.
      if encryption_lines_have "$lines" "plane keys: wrapped the existing keys under key "; then
        check "plane keys migration: the last boot logged 'plane keys: wrapped the existing keys under key <the PKI_KEY record>; the plain copies were removed from the volume', then 'plane keys: stored wrapped on the volume (pki.sealed), key <the PKI_KEY record>', and reached 'control plane UP'" \
          plane_keys_boot_ok "$lines" "$stamp" "plane keys: wrapped the existing keys under key ${stamp:-<no record>}; the plain copies were removed from the volume"
      else
        printf 'SKIP  plane keys migration, plain files to pki.sealed (the last boot in the supervisor'"'"'s log was not one; to make it: on a plane booted without CONTROL_PLANE_PKI_KEY_FILE run verify, then %s down, then CONTROL_PLANE_PKI_KEY_FILE=<wrap key file> %s up >FILE 2>&1, then the same command line with verify)\n' "$0" "$wrapper"
      fi
      # The rotation: a boot with a new wrap key and the current one as
      # CONTROL_PLANE_PKI_KEY_PREVIOUS.
      rot="$(sed -nE 's/.*rotating the plane-key wrap \(([0-9a-f]{16}) -> ([0-9a-f]{16})\).*/\1 \2/p' <<<"$lines" | tail -n 1)"
      if [ -n "$rot" ]; then
        rot_old="${rot%% *}"; rot_new="${rot##* }"
        check "plane keys rotation: the last boot logged 'rotating the plane-key wrap (<old> -> <the PKI_KEY record>)', then 'plane keys: stored wrapped on the volume (pki.sealed), key <the PKI_KEY record>', and reached 'control plane UP'" \
          plane_keys_rotation_ok "$lines" "$stamp" "$rot_old" "$rot_new"
      else
        printf 'SKIP  plane keys rotation of the wrap key (the last boot in the supervisor'"'"'s log was not one; to make it: %s down, then CONTROL_PLANE_PKI_KEY_FILE=<new wrap key file> CONTROL_PLANE_PKI_KEY_PREVIOUS_FILE=<current wrap key file> %s up >FILE 2>&1, then CONTROL_PLANE_PKI_KEY_FILE=<new wrap key file> %s verify; pki.sealed is under the new key from then on)\n' "$0" "$wrapper" "$wrapper"
      fi
    fi
  fi

  # Continuity, in both modes: hashes only, compared with the previous verify.
  ca_now="$(plane_keys_file_hash "${dir}/ca.crt")"
  key_now="$(plane_keys_kubeconfig_hash "$kc_ext" client-key-data)"
  if [ -f "$record" ]; then read -r rec_ca rec_key < "$record" || true; fi
  if [ -n "$suplog" ]; then
    if encryption_lines_have "$lines" " generating control-plane-ca"; then fresh=1; fi
    if encryption_lines_have "$lines" " issuing client certificate admin ("; then reissued=1; fi
  fi
  if [ -z "$ca_now" ] || [ -z "$key_now" ]; then
    printf 'FAIL  plane keys: the plane'"'"'s CA and the exported admin key are the same as at the previous verify (ca.crt in %s or client-key-data in kubeconfig-external could not be read to hash)\n' "$dir"; fails=$((fails+1))
    keep=1
  elif [ "$fresh" = 1 ]; then
    printf 'SKIP  plane keys: the plane'"'"'s CA and the exported admin key are the same as at the previous verify (the last boot in the supervisor'"'"'s log generated the cluster CA: a new state root; their hashes are recorded now, for the verify after the next restart)\n'
  elif [ -z "$rec_ca" ] || [ -z "$rec_key" ]; then
    printf 'SKIP  plane keys: the plane'"'"'s CA and the exported admin key are the same as at the previous verify (no earlier verify recorded their hashes in the harness home; recorded now, for the verify after the next restart)\n'
  elif [ "$reissued" = 1 ]; then
    check "plane keys: the plane's CA is the same as at the previous verify (sha256 of ca.crt in the directory the plane runs on; the last boot reissued the exported admin certificate, as its lifetime policy asks, so the admin key is not compared)" \
      plane_keys_same "$rec_ca" "$ca_now"
    [ "${_check_ok}" = 1 ] || keep=1
  else
    check "plane keys: the plane's CA and the exported admin key are the same as at the previous verify (sha256 of ca.crt in the directory the plane runs on and of client-key-data in kubeconfig-external, against the record in the harness home)" \
      bash -c '[ -n "$1" ] && [ "$1" = "$2" ] && [ -n "$3" ] && [ "$3" = "$4" ]' _ "$rec_ca" "$ca_now" "$rec_key" "$key_now"
    [ "${_check_ok}" = 1 ] || keep=1
  fi
  if [ "$keep" = 1 ] && [ -n "$ca_now" ] && [ -n "$key_now" ]; then
    printf 'the hashes differ from the ones recorded in %s (CA %s, admin key %s). If the state root was replaced on purpose, or the exported admin certificate was reissued (past half of CONTROL_PLANE_CLIENT_CERT_DAYS, or the setting changed) on a boot whose log verify cannot read, remove that file and run verify again\n' \
      "$record" "$([ "$rec_ca" = "$ca_now" ] && printf same || printf different)" "$([ "$rec_key" = "$key_now" ] && printf same || printf different)" >&2
  fi
  if [ "$keep" = 0 ]; then printf '%s %s\n' "$ca_now" "$key_now" > "$record"; fi
}

verify() {
  export_env
  local KC="${HOME_DIR}/kubeconfig"
  # The admin dashboard generator's read-only kubeconfig (dashboard-reader,
  # Group control-plane:dashboard-readers), written by the supervisor when it
  # starts the dashboard; read by dashboard_reader_probe and section 6 of
  # workload_probe.
  local KC_READER="${HOME_DIR}/kubeconfig-dashboard"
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
  # Where the running plane's keys and certificates are (plane_pki_dir): the
  # volume's pki/, or the working copy under the run directory when the state
  # root holds them wrapped. Every check below that reads one reads it there.
  local pki; pki="$(plane_pki_dir)"
  # B1: the PKI and etcd must share the persistent state root, and the root
  # must carry the VERSION stamp that guards against image rollback. On the
  # volume the PKI is either the plain files (ca.crt among them) or the one
  # file pki.sealed, as in the supervisor's own prepare_state_dir.
  check "state root holds pki, etcd and VERSION" bash -c \
    "{ test -f '${CONTROL_PLANE_STATE_DIR}/pki/ca.crt' || test -f '${CONTROL_PLANE_STATE_DIR}/pki.sealed'; } && test -d '${CONTROL_PLANE_STATE_DIR}/etcd/member' && grep -q '^kubernetes=v' '${CONTROL_PLANE_STATE_DIR}/VERSION'"
  check "state root is private (0700)" bash -c "test \"\$(stat -c %a '${CONTROL_PLANE_STATE_DIR}')\" = 700"
  check "VERSION stamp has non-empty etcd= and kubernetes= values" bash -c \
    "grep -qE '^etcd=[0-9]' '${CONTROL_PLANE_STATE_DIR}/VERSION' && grep -qE '^kubernetes=v[0-9]' '${CONTROL_PLANE_STATE_DIR}/VERSION'"
  # The property B1 exists for: cluster identity survives down/up. The first
  # verify records it; every later verify against the same state compares.
  local ident_file="${HOME_DIR}/identity.sha256" ident_now
  ident_now="$(cat "${pki}/ca.crt" "${pki}/tokens.csv" | sha256sum | cut -c1-64)"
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
    "curl -sk https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}/api | grep -q Unauthorized"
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
  check "crossplane core /readyz" curl -fsS "http://127.0.0.1:${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT}/readyz"
  check "crossplane core /healthz" curl -fsS "http://127.0.0.1:${CONTROL_PLANE_CROSSPLANE_HEALTH_PORT}/healthz"
  # Crossplane, not a function's SDK, must be what answers on the metrics port.
  check "crossplane core owns its metrics port ${CONTROL_PLANE_CROSSPLANE_METRICS_PORT} (controller-runtime metrics served there)" bash -c \
    "curl -fsS http://127.0.0.1:${CONTROL_PLANE_CROSSPLANE_METRICS_PORT}/metrics | grep -q '^controller_runtime_'"
  check "provider metrics" curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_METRICS_PORT}/metrics"
  check "provider controllers running" bash -c \
    "curl -fsS http://127.0.0.1:${CONTROL_PLANE_PROVIDER_METRICS_PORT}/metrics | grep -q 'controller_runtime_active_workers.*project'"
  # Phase 3 item 2: the three other providers, each a process from $BIN with
  # its metrics (and, where it has one, its health probe) on loopback. The
  # metrics line names a controller of the provider's own kinds, so a wrong
  # binary on the port cannot pass.
  local pspec pname pport ppat
  for pspec in "provider-upjet-digitalocean:${CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT}:digitalocean" \
               "provider-kubernetes:${CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT}:object" \
               "provider-helm:${CONTROL_PLANE_PROVIDER_HELM_METRICS_PORT}:release"; do
    pname="${pspec%%:*}"; ppat="${pspec##*:}"; pport="${pspec#*:}"; pport="${pport%%:*}"
    check "${pname} runs from \$BIN" bash -c 'pgrep -f "^$1/bin/$2 " >/dev/null' _ "${NATIVE_WORK}" "$pname"
    check "${pname} metrics on 127.0.0.1:${pport} report its controllers running (active_workers for ${ppat})" bash -c \
      "curl -fsS http://127.0.0.1:${pport}/metrics | grep -q 'controller_runtime_active_workers.*${ppat}'"
  done
  check "provider-kubernetes /readyz on 127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}" curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT}/readyz"
  check "provider-helm /readyz on 127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT} (includes its webhook server's StartedChecker)" curl -fsS "http://127.0.0.1:${CONTROL_PLANE_PROVIDER_HELM_HEALTH_PORT}/readyz"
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
  check "provider-helm listens on loopback except its conversion webhook on port ${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT}, its only all-interfaces bind (known limit of provider-helm v1.5.0: no flag turns the webhook off; nothing routes to it)" bash -c '
    p=$(pgrep -f "^$1/bin/provider-helm " | head -1); [ -n "$p" ] || exit 1
    l=$(netstat -ltnp 2>/dev/null | awk -v pid="$p/" "\$NF ~ \"^\" pid {print \$4}"); [ -n "$l" ] || exit 1
    nl=$(printf "%s\n" "$l" | grep -vE "^(127\.0\.0\.1|::1):"); [ -n "$nl" ] || { echo "webhook port $2 not listening" >&2; exit 1; }
    ports=$(printf "%s\n" "$nl" | sed "s/.*://" | sort -u)
    [ "$ports" = "$2" ]' _ "${NATIVE_WORK}" "${CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT}"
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

  # B3: every resource type is encrypted at rest (a Secret first, then the
  # whole keyspace and the named samples of encryption_probe), Secret writes
  # are audited, and admin credentials are short.
  local probe=b3-probe
  kp() { "$BIN/kubectl" --kubeconfig "$KC" -n default "$@"; }
  kp delete secret "$probe" --ignore-not-found >/dev/null 2>&1 || true
  # Kept beside the whole-keyspace scan of encryption_probe, which covers this
  # key too: a named, readable line for the most sensitive type.
  check "secrets are encrypted at rest (secretbox) in etcd" bash -c "$(declare -f kp plane_pki_dir ectl); BIN='$BIN' KC='$KC'
    kp create secret generic '$probe' --from-literal=k=v >/dev/null 2>&1 || exit 1
    v=\$(ectl get /registry/secrets/default/$probe --print-value-only | head -c 24)
    case \"\$v\" in k8s:enc:secretbox:v1:*) exit 0;; *) echo \"stored as: \$v\" >&2; exit 1;; esac"
  # Kept as well: a cheap precondition with a line of its own. The scan covers
  # it too, since it compares every stored value against this stamp and cannot
  # pass without one.
  check "encryption key fingerprint stamped in the state root" bash -c "grep -qE '^[0-9a-f]{16}\$' '${CONTROL_PLANE_STATE_DIR}/ENCRYPTION'"
  # Every other resource type, the coverage stamp and the supervisor's own
  # lines; the Secret above is in the same read (it is deleted further down).
  encryption_probe
  # The plane's own keys, stored as plain files or wrapped (pki.sealed), and
  # their continuity across restarts; passive, like the probe above.
  plane_keys_probe
  check "audit log records the secret write at Metadata level without a body" bash -c "
    f='${CONTROL_PLANE_AUDIT_LOG_PATH}'; test -s \"\$f\" || exit 1
    l=\$(grep '\"name\":\"$probe\"' \"\$f\" | grep '\"verb\":\"create\"'); [ -n \"\$l\" ] || exit 1
    printf '%s' \"\$l\" | grep -q '\"level\":\"Metadata\"' && ! printf '%s' \"\$l\" | grep -q requestObject"
  # The exported admin cert must not outlive the policy (same predicate the supervisor uses).
  check "exported admin certificate does not outlive CONTROL_PLANE_CLIENT_CERT_DAYS (${CONTROL_PLANE_CLIENT_CERT_DAYS})" bash -c \
    "! openssl x509 -checkend $(( CONTROL_PLANE_CLIENT_CERT_DAYS * 86400 + 60 )) -noout -in '${pki}/admin.crt'"
  check "in-container identity (control-plane-internal) is separate from the exported admin cert" bash -c \
    "openssl x509 -subject -noout -in '${pki}/admin-internal.crt' | grep -q control-plane-internal && openssl x509 -subject -noout -in '${pki}/admin.crt' | grep -q control-plane-admin"
  # TLS floor: positive control first (1.2 works), then the refusal.
  check "TLS 1.2 accepted and TLS 1.1 refused by the API server" bash -c \
    "curl -sk --tlsv1.2 --tls-max 1.2 -o /dev/null https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}/ && ! curl -sk --tls-max 1.1 -o /dev/null https://127.0.0.1:${CONTROL_PLANE_APISERVER_PORT}/"
  kp delete secret "$probe" --ignore-not-found >/dev/null 2>&1 || true

  # B4: each provider token must be in no component's environment, on no
  # command line and in no log, and the Secret made from it must hold exactly
  # the JSON the provider expects (token_checks, top level). RAILWAY_TOKEN
  # first, then DIGITALOCEAN_TOKEN (Phase 3 item 2), both handled by the same
  # supervisor path, so both get the same assertions.
  local ns="${CONTROL_PLANE_CROSSPLANE_NAMESPACE:-crossplane-system}"
  token_checks RAILWAY_TOKEN railway-creds providerconfig.railway.crossplane.io railway.m.crossplane.io "$ns"
  token_checks DIGITALOCEAN_TOKEN digitalocean-creds providerconfig.digitalocean.crossplane.io digitalocean.m.crossplane.io "$ns"

  # B5: quota on etcd, snapshots on the volume, GOMEMLIMIT on every Go process.
  check "etcd runs with --quota-backend-bytes ${CONTROL_PLANE_ETCD_QUOTA_BYTES}" bash -c '
    p=$(pgrep -f "^$1/bin/etcd " | head -1); [ -n "$p" ] || exit 1
    tr "\0" "\n" < "/proc/$p/cmdline" | grep -A1 -x -- --quota-backend-bytes | grep -qx "$2"' _ "${NATIVE_WORK}" "${CONTROL_PLANE_ETCD_QUOTA_BYTES}"
  check "etcd has no alarm raised" bash -c "$(declare -f plane_pki_dir ectl); BIN='$BIN'"'
    out=$(ectl alarm list) || exit 1; [ -z "$out" ]'
  if [ -n "${CONTROL_PLANE_MEMORY_LIMIT_BYTES:-}" ]; then
    # Same table as gomemlimit_share in the supervisor (every name in
    # CONTROL_PLANE_FUNCTIONS gets 3, by membership in the list); the sum must stay under
    # the limit. Names are binaries under $BIN: `provider` is this repo's
    # provider-upjet-railway, the supervisor's component of that name.
    check "GOMEMLIMIT on every Go component is its share of CONTROL_PLANE_MEMORY_LIMIT_BYTES (sum under the limit)" bash -c '
      limit=$2; sum=0; fns=""
      for n in $3; do fns="$fns $n=3"; done
      for spec in kube-apiserver=28 etcd=12 provider=10 kube-controller-manager=7 crossplane=9 provider-upjet-digitalocean=10 provider-kubernetes=6 provider-helm=6 $fns; do
        n=${spec%=*}; pct=${spec#*=}
        p=$(pgrep -f "^$1/bin/$n " | head -1); [ -n "$p" ] || { echo "no $n" >&2; exit 1; }
        want="GOMEMLIMIT=$(( limit * pct / 100 / 1048576 ))MiB"
        tr "\0" "\n" < "/proc/$p/environ" | grep -qx "$want" || { echo "$n lacks $want" >&2; exit 1; }
        sum=$(( sum + limit * pct / 100 ))
      done
      [ "$sum" -lt "$limit" ]' _ "${NATIVE_WORK}" "${CONTROL_PLANE_MEMORY_LIMIT_BYTES}" "$(functions_list)"
  else
    printf 'SKIP  GOMEMLIMIT check (CONTROL_PLANE_MEMORY_LIMIT_BYTES empty: cgroup detection mode)\n'
  fi
  # The harness exports CP_HARNESS_OLD_NAME (an old, unread spelling). The
  # supervisor removes every CP_<NAME> from its environment before starting a
  # component, so kube-apiserver's holds none; the supervisor's own /proc
  # environ is the exec-time block and still shows it. When the log can be
  # read, the WARNING line must name it. This assumes the harness's
  # unprivileged start: a root start unsets the name before the su-exec
  # re-exec, so the surviving supervisor's environ would not hold it.
  check "a leftover old setting name (CP_HARNESS_OLD_NAME), present in the supervisor's exec-time environment, reaches no component (kube-apiserver's environment holds no CP_ name) and is named in the supervisor's WARNING (when its log can be read)" bash -c "$(declare -f sup_pid)"'
    sup=$(sup_pid); [ -n "$sup" ] || exit 1
    tr "\\0" "\\n" < "/proc/$sup/environ" | grep -qx "CP_HARNESS_OLD_NAME=unused" || exit 1
    a=$(pgrep -P "$sup" -f "^$1/bin/kube-apiserver " | head -1); [ -n "$a" ] || exit 1
    tr "\\0" "\\n" < "/proc/$a/environ" | grep -qE "^CP_[A-Z0-9_]+=" && exit 1
    if [ -r "/proc/$sup/fd/2" ] && [ -f "/proc/$sup/fd/2" ]; then
      grep -aE "WARNING: old setting names are no longer read.*CP_HARNESS_OLD_NAME" "/proc/$sup/fd/2" >/dev/null || exit 1
    fi
    exit 0' _ "${NATIVE_WORK}"
  local snapdir="${CONTROL_PLANE_STATE_DIR}/snapshots"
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
  check "snapshots are pruned to CONTROL_PLANE_ETCD_SNAPSHOT_KEEP (${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP})" bash -c '
    [ "$(ls -1 "$1"/etcd-*.db | wc -l)" -le "$2" ]' _ "${snapdir}" "${CONTROL_PLANE_ETCD_SNAPSHOT_KEEP}"

  # etcd client authentication (the B3 leftover): both loopback listeners take
  # TLS only, demand a client certificate, and trust only the etcd CA. The
  # refusals are asserted by cause (curl's TLS alert text), never by a timeout,
  # and each port gets a positive control with the supervisor's identity first.
  # The certificates are read from `pki`, set at the top of verify.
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
      "https://127.0.0.1:$2/health" | grep -q "\"health\":\"true\""' _ "$pki" "${CONTROL_PLANE_ETCD_CLIENT_PORT}"
  check "etcd client port drops a plaintext request without an HTTP reply" bash -c "$(declare -f plaintext_dropped)"'
    plaintext_dropped "http://127.0.0.1:$1/health"' _ "${CONTROL_PLANE_ETCD_CLIENT_PORT}"
  check "etcd client port refuses a TLS client without a certificate (TLS alert)" bash -c "pki='$pki'; $(declare -f tls_refused)"'
    tls_refused "https://127.0.0.1:$1/health"' _ "${CONTROL_PLANE_ETCD_CLIENT_PORT}"
  check "etcd client port refuses a certificate from the cluster CA, admin-internal (TLS alert)" bash -c "pki='$pki'; $(declare -f tls_refused)"'
    [ -r "$pki/admin-internal.key" ] && tls_refused "https://127.0.0.1:$1/health" --cert "$pki/admin-internal.crt" --key "$pki/admin-internal.key"' _ "${CONTROL_PLANE_ETCD_CLIENT_PORT}"
  check "etcd peer port serves /members to the etcd-CA identity and refuses plaintext and certificate-less clients" bash -c "pki='$pki'; $(declare -f tls_refused plaintext_dropped)"'
    curl -fsS --http1.1 --max-time 5 --cacert "$pki/etcd-ca.crt" --cert "$pki/etcd-client-supervisor.crt" --key "$pki/etcd-client-supervisor.key" \
      "https://127.0.0.1:$1/members" | grep -q control-plane || { echo "positive control failed" >&2; exit 1; }
    plaintext_dropped "http://127.0.0.1:$1/members" || { echo "plaintext not dropped" >&2; exit 1; }
    tls_refused "https://127.0.0.1:$1/members"' _ "${CONTROL_PLANE_ETCD_PEER_PORT}"
  check "etcd member record carries the https peer URL" bash -c "$(declare -f plane_pki_dir ectl); BIN='$BIN'"'
    ectl member list | grep ", control-plane, " | grep -q ", https://127.0.0.1:$1, "' _ "${CONTROL_PLANE_ETCD_PEER_PORT}"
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
      openssl x509 -noout -ext subjectAltName -in "$1/apiserver.crt" | tr "," "\n" | grep -qxF " DNS:$2" \
        && grep -qxF "    server: https://$2:$3" "$4/kubeconfig-external"' _ "$pki" "${RAILWAY_TCP_PROXY_DOMAIN}" "${RAILWAY_TCP_PROXY_PORT:-}" "${HOME_DIR}"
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
  local run_dir="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}" root_ca="${CONTROL_PLANE_RUN_DIR:-${HOME_DIR}/run}/tls/root-ca/tls.crt"
  local fn port idx=0
  [ -n "$(functions_list)" ] || printf 'SKIP  composition function checks and the functions-spike round trip (CONTROL_PLANE_FUNCTIONS set empty: functions disabled)\n'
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
    printf 'SKIP  kubernetescluster round trip (CONTROL_PLANE_FUNCTIONS set empty: the Composition pipeline needs the functions)\n'
  fi
  # Phase 3 item 3: the plane's own Workload API, proven onto the plane itself
  # through ProviderConfig local; the same pipeline shape, skipped with the
  # functions as well.
  if [ -n "$(functions_list)" ]; then
    workload_probe
  else
    printf 'SKIP  workload round trip (CONTROL_PLANE_FUNCTIONS set empty: the Composition pipeline needs the functions)\n'
  fi
  # Step 2 of the Terraform-like plane: the one door. After the Workload probe
  # (which, like every probe above, writes as the internal identity the door
  # admits), so a refusal there cannot hide a door bug. Admission only, so it
  # runs with the functions off as well. Then its other states, by sourcing
  # the supervisor (one_door_states_probe), which ends with the door restored.
  one_door_probe
  # The applier's publish allowlist (applier-publish.yaml), with its own
  # namespaces and RailwayPublishTargets, deleted at its end.
  one_door_publish_probe
  one_door_states_probe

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
  # The dashboard server runs from $BIN and is found like every component. Its
  # generator loop is not (dashboard_generator_pids says why), and after a
  # killed supervisor it would go on running the script every interval against
  # a plane that is gone; it leads its own process group (the supervisor
  # starts it with setsid), so the group is signalled and the script, kubectl
  # or sleep it is waiting on goes with it. A run of the script is not in that
  # group either: GNU timeout gives it one of its own, and the generator's
  # TERM trap passes the signal on, but a generator that was KILLed (or is,
  # below) passes nothing, so the runs are found by their arguments as well
  # (dashboard_run_pids) and signalled as a group where the pid leads one
  # (timeout) and alone where it does not (the script). Both are asked with
  # `any`, so a generator or run an older supervisor started with the internal
  # admin kubeconfig instead of kubeconfig-dashboard is stopped as well.
  #
  # Everything is found by what it runs, at the moment of asking, never by a
  # pid recorded earlier: a server or generator the supervisor restarted (a
  # new pid, after verify killed the old one) is found like the first.
  # Both passes ask again, and a last look after the KILL says what is still
  # there instead of "stopped": `clean` must not remove the state under a
  # process that is still running, and the next `up` would fail on its port.
  local pids gens runs g w i left works=""
  rm -f -- "${HARNESS_DASHBOARD_PASSWORD_FILE}"
  pids="$(pgrep -f "${NATIVE_WORK}/bin/" 2>/dev/null | tr '\n' ' ' || true)"
  gens="$(dashboard_generator_pids any | tr '\n' ' ' || true)"
  runs="$(dashboard_run_pids any | tr '\n' ' ' || true)"
  [ -n "${pids// /}${gens// /}${runs// /}" ] || { say "nothing running"; return 0; }
  say "stopping: ${pids}${gens}${runs}"
  # The generator's work directory, while its command line can still be read:
  # the supervisor removes it at a clean shutdown; one that was KILLed leaves
  # it in /dev/shm, with the kubeconfig of a target cluster in it when a run
  # was in flight. Only that shape is ever removed here (the fallback under
  # the run directory goes with `clean`).
  for g in $gens; do
    w="$(dashboard_generator_workdir "$g")"
    if [[ "$w" =~ ^/dev/shm/control-plane-dashboard\.[A-Za-z0-9]+$ ]]; then works="${works}${w} "; fi
  done
  # shellcheck disable=SC2086
  kill -TERM $pids 2>/dev/null || true
  for g in $gens $runs; do kill -TERM -- "-$g" 2>/dev/null || kill -TERM "$g" 2>/dev/null || true; done
  for i in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -f "${NATIVE_WORK}/bin/" >/dev/null 2>&1 || [ -n "$(dashboard_generator_pids any)" ] || [ -n "$(dashboard_run_pids any)" ] || break
    sleep 1
  done
  pids="$(pgrep -f "${NATIVE_WORK}/bin/" 2>/dev/null | tr '\n' ' ' || true)"
  gens="$(dashboard_generator_pids any | tr '\n' ' ' || true)"
  runs="$(dashboard_run_pids any | tr '\n' ' ' || true)"
  # shellcheck disable=SC2086
  [ -z "${pids// /}" ] || kill -KILL $pids 2>/dev/null || true
  for g in $gens $runs; do kill -KILL -- "-$g" 2>/dev/null || kill -KILL "$g" 2>/dev/null || true; done
  # A KILL is not instant either; 5 s is far more than it takes.
  for i in 1 2 3 4 5; do
    left="$(pgrep -f "${NATIVE_WORK}/bin/" 2>/dev/null | tr '\n' ' ' || true)$(dashboard_generator_pids any | tr '\n' ' ' || true)$(dashboard_run_pids any | tr '\n' ' ' || true)"
    [ -n "${left// /}" ] || break
    sleep 1
  done
  if [ -n "${left// /}" ]; then
    echo "still running after KILL: ${left}(components under ${NATIVE_WORK}/bin, dashboard generators or runs of the dashboard script of this plane). They belong to another user or cannot be signalled from here; stop them as their owner (ps -o pid,user,args -p <pid>), then run: $0 down" >&2
    return 1
  fi
  for w in $works; do rm -rf -- "$w" 2>/dev/null || true; done
  say "stopped"
}

clean() {
  down
  rm -rf "${HOME_DIR}" "${NATIVE_WORK}/state" "${NATIVE_WORK}/etcd"
  say "removed ${HOME_DIR} and ${NATIVE_WORK}/state (binaries in ${BIN} kept)"
}

case "${1:-up}" in
  build)  build ;;
  up)     harness_dashboard_password new; up ;;
  verify) harness_dashboard_password read; verify ;;
  down)   down ;;
  clean)  clean ;;
  # Through bash, so the script runs whatever its mode in the checkout.
  selftest) exec bash "${REPO}/hack/pki-seal-selftest.sh" ;;
  *) echo "usage: $0 {build|up|verify|down|clean|selftest}" >&2; exit 1 ;;
esac
