# Railway-hosted control plane

This provider is one part of a larger system. The goal is a **Crossplane control plane that runs on
Railway** and provisions Kubernetes clusters on DigitalOcean, AWS and GCP. A user applies a
cloud-agnostic `KubernetesCluster` object (a namespaced Crossplane 2.x composite resource); a Composition picks the DOKS, EKS or GKE implementation; the
new cluster's kubeconfig comes back in one Secret, written by the cloud's Crossplane provider and
named by the object's `spec.connectionSecretName` (see [Cloud and target-cluster
providers](#cloud-and-target-cluster-providers) for why it is not a Crossplane connection secret of
the composite itself). The workloads those clusters
exist for are [Hermes](https://hermes-agent.nousresearch.com) AI agent instances (one long-running
gateway process per agent, persistent volume, a model-provider key and channel tokens as Secrets,
expected to need roughly 4 GB and 2 CPUs each per the Hermes Docker guidance), reached from the user's Railway-hosted application. The
`Workload` XRD, with a `hermes` preset and the custom `helm` and `manifests` presets beside it,
composes them onto a provisioned cluster through provider-kubernetes and provider-helm (built and
proven on the harness 2026-11-29; see [The Workload API](#the-workload-api) and the
[roadmap](../roadmap.md), Phase 3). A second agent preset, `openclaw`, for an
[OpenClaw](https://github.com/openclaw/openclaw) Gateway, was merged on 2026-12-06 as `6260da7`
(PR #30) and deployed to Railway the same day (deployment `a654c8c5`); it was proven live on
DOKS on 2026-12-05 (start-up, endpoint, Control UI page; no model call).

The control plane lives in this repository, under `cluster/images/control-plane/` (Dockerfile,
Makefile, the `control-plane.sh` supervisor) with `hack/native-cluster.sh` as its Docker-less test
harness. The original plan was a separate repository, on the theory that a Railway template is
derived from a GitHub repository; since a Railway service can build from a subdirectory that split
is not needed for Phase 2 and was dropped on 2026-11-21 (see the [roadmap](../roadmap.md)). The
image is self-contained: it builds the provider from this tree, Crossplane core from its tag, and
the patched Terraform provider from `hack/upstream/`, so `package/crds/`, the patch and
`cluster/images/provider-upjet-railway/terraformrc.hcl` are inputs to the image build and should be
treated as a contract. The [Phase 1 review](../reports/phase-1-review.md) records the verification results and
the open findings.

## Design

**Nodeless Kubernetes in one Railway service.** A single unprivileged container runs, as supervised
processes:

| Process                   | Role                                                                 |
|---------------------------|----------------------------------------------------------------------|
| `etcd`                    | State, on the Railway volume under `CONTROL_PLANE_STATE_DIR` (see below)        |
| `kube-apiserver`          | The API, serving its own TLS end-to-end                              |
| `kube-controller-manager` | Only node-independent controllers (`CONTROL_PLANE_CONTROLLERS`): garbage collector, namespace, service accounts and their tokens, resource quota, TTL-after-finished and, since 2026-11-29, PVC protection, which removes the `kubernetes.io/pvc-protection` finalizer from a PVC no Pod uses, that is every PVC on a nodeless plane; without it a PVC applied onto the plane (the `hermes` preset under the harness's `local` ProviderConfig) could never be deleted and its namespace never finished terminating |
| `crossplane core`         | XRDs and Compositions, started with `--package-runtime=External`    |
| Composition functions     | `function-go-templating` and `function-auto-ready`, gRPC servers on loopback behind mTLS from Crossplane's root CA, started after `crossplane core` so that Crossplane owns metrics port 8080 (see [Composition functions](#composition-functions)) |
| `provider-upjet-railway`  | This repository's provider, the patched Terraform provider in the image's mirror underneath; its CRDs applied at boot |
| `provider-upjet-digitalocean` | `crossplane-contrib/provider-upjet-digitalocean` v1.0.2, Terraform CLI mode against `digitalocean/digitalocean` 2.79.0 in the same mirror; the DOKS `Cluster` behind the `KubernetesCluster` Composition (see [Cloud and target-cluster providers](#cloud-and-target-cluster-providers)) |
| `provider-kubernetes`     | v1.4.1, `Object`s in the clusters the plane provisions; watches off, webhook off |
| `provider-helm`           | v1.5.0, `Release`s in those clusters; its conversion webhook cannot be turned off and binds one port on all interfaces that nothing routes to (a recorded limit, same section) |

Four providers and two functions: every provider is a binary plus its CRDs applied at boot, pinned
by tag and commit, built from source in the image and by the harness.

Two more processes are an extra, not components (merged on 2026-12-07 as `99fd1a2`, PR #36, and
deployed to Railway the same day as deployment `3b54f47f`): `dashboard`, a web server for the admin
dashboard page, and `dashboard-generator`, a loop that rewrites that page. The server listens on
`127.0.0.1:8096` and, when the public listener is on, on `0.0.0.0:8097` behind HTTP Basic auth. The
exit of any supervised component tears the plane down: the supervisor stops the rest and exits, and
Railway restarts the container. These two are the one exception. They are
restartable and non-critical: when one exits, the supervisor logs a `WARNING`, starts it again in
place and keeps running (see [The admin dashboard endpoint](#the-admin-dashboard-endpoint)).

There are no kubelets and no scheduler because nothing here runs pods: providers reconcile objects
straight into cloud APIs. That is also why providers and composition functions run as processes
rather than Crossplane packages. The package manager would create Deployments that could never
schedule.

**Exposure.** Railway HTTP domains terminate TLS at the edge, so the API server sits behind a Railway
TCP proxy on 6443 with the proxy hostname in its serving certificate; the supervisor reads the
hostname and the proxy port from Railway's own variables at boot, for the certificate and for the
exported kubeconfig (see [Deploy the control plane to
Railway](../getting-started/deploy-to-railway.md)). Authentication is a static
bearer token or client certificates. Anonymous access is off. The TCP proxy carries the Kubernetes
API only. The admin dashboard has two listeners: `127.0.0.1:8096` for the SSH port forward, and,
opt-in, a public Railway domain on `CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` behind HTTP Basic auth with TLS
terminated at the edge (see [The admin dashboard endpoint](#the-admin-dashboard-endpoint)).

**Secrets.** Cloud credentials arrive as Railway environment variables and are written into
`ProviderConfig` Secrets by the boot script, which removes them from the environment before any
component starts (see Secrets, audit and credential lifetimes). Nothing is baked into the image.

**Keep the API server small.** Use family providers, never monoliths: `provider-aws-eks` plus
`provider-aws-ec2` plus `provider-aws-iam`, `provider-gcp-container` plus `provider-gcp-compute`, and
for DigitalOcean `crossplane-contrib/provider-upjet-digitalocean` (the hand-written
`provider-digitalocean` is archived; the Upjet one has no family split and brings 141 CRDs, which is
most of the 201 the plane now applies at boot). Budget 2–4 GB of RAM once AWS is in.

## What Phase 1 proved

The whole stack was run as bare processes on a box with no container runtime and passed 16 of 16
checks, including a restart on the same etcd data: TLS on the API server, anonymous rejected,
client-cert and bearer-token kubeconfigs from outside, all CRDs established, Crossplane core healthy,
21 provider controllers running, Terraform resolving the patched provider mirror.

Lessons that changed the design, in brief (the full list is in
`.claude/handoff/railway-control-plane-handoff.md`):

* kube-controller-manager is required after all; cascading deletion is its garbage collector's job.
* Crossplane's `init` races itself on a fresh API server; apply the CRDs with `kubectl` first.
* `crossplane core start` needs a client certificate directory even when no Functions run.
* Webhooks are off, which disables the Usage protection controllers. A hand-written EndpointSlice
  pointing at the container's own IP is the probable fix, untested.
* Compositions need a Function, which is a gRPC server with mTLS. Done in Phase 3: two functions run
  as supervised processes with certificates signed by Crossplane's root CA, registered by hand
  because the External runtime registers nothing (see [Composition functions](#composition-functions)).
* function-sdk-go (v0.7.1) starts a metrics server on `:8080` in every function, with no flag or
  variable to move or disable it, and ignores a failed bind; Crossplane core's metrics default to
  8080 too, and it refuses to start when the port is taken. So the functions start after
  `crossplane core start`, never before: the first Railway deploy with the opposite order
  crash-looped (see [Composition functions](#composition-functions)).
* Railway containers are dual-stack and `hostname -i` returns IPv6 first; the supervisor prefers IPv4.
* A separate front-proxy CA is required or kube-controller-manager logs errors forever.

## Phases

See the [roadmap](../roadmap.md). Phase 1 is done ([Phase 1 review](../reports/phase-1-review.md)); Phase 2's
hardening, every finding of that review, is done ([Phase 2 review](../reports/phase-2-review.md)) and the plane
has run on Railway since 2026-11-25 with the smoke test passed over the internet
([runbook](../getting-started/deploy-to-railway.md)); Phase 3 is under way: its first item,
composition functions as supervised processes, is done on the harness and on Railway (2026-11-26,
[report](../reports/2026-11-26.md): a Composition composed a `Project` on the live plane over the
internet); its second item, the DigitalOcean provider with provider-kubernetes and provider-helm as
supervised processes and the `KubernetesCluster` API, is built and proven on the harness with a fake
token (2026-11-28, [report](../reports/2026-11-28.md); see [Cloud and target-cluster
providers](#cloud-and-target-cluster-providers)) and was proven live on 2026-12-05 with a real DOKS
cluster ([report](../reports/2026-12-05.md)); its third item, the `Workload` API with the `hermes`,
`helm` and `manifests` presets, is
built and proven on the harness against the plane itself (2026-11-29, [report](../reports/2026-11-29.md);
see [The Workload API](#the-workload-api)), and its `helm` and `hermes` presets were proven live on
that cluster the same day (a fourth preset, `openclaw`, was proven live on a second DOKS cluster that
day, without a model call, and was merged on 2026-12-06 as `6260da7`, PR #30, and deployed); its
fourth item, publishing
the endpoint to Railway, is proven on the harness only; EKS and GKE follow in Phase 4.

## The state root

Everything that must survive a redeploy lives under one directory, `CONTROL_PLANE_STATE_DIR` (default
`/var/lib/control-plane/state`), which is the single volume mount: `etcd/` (the data), `pki/` (cluster
CA, service-account signing key, front-proxy CA, client certs and, when enabled, the bearer token) and
the stamps `VERSION`, `ENCRYPTION` and `ENCRYPTION_SCOPE` (the last two are described under
[Secrets, audit and credential lifetimes](#secrets-audit-and-credential-lifetimes)).
With `CONTROL_PLANE_PKI_KEY` set, the keys are not plain files under `pki/`: the state root holds
them as one encrypted file, `pki.sealed`, beside a fourth stamp, `PKI_KEY`, and the `pki/`
directory stays, empty of the plane's keys (**Wrapped plane keys** under
[Secrets, audit and credential lifetimes](#secrets-audit-and-credential-lifetimes); its status is
on the [roadmap](../roadmap.md)).
Keeping only etcd persistent, as Phase 1 did, meant every redeploy minted a new CA against old data
and invalidated every kubeconfig ever issued (finding B1 of the [Phase 1 review](../reports/phase-1-review.md)).

Ownership first: Railway mounts volumes root-owned, so the image starts as root (no `USER`), and
the supervisor's very first step takes ownership of the state root and the ephemeral directories for
`CONTROL_PLANE_RUN_UID:CONTROL_PLANE_RUN_GID` (default 65532), then re-execs itself through `su-exec` as that uid with the
same environment. A tree is chowned recursively only when some inode in it has a different owner or
group (a healthy tree costs one short `find`; `CONTROL_PLANE_FORCE_CHOWN=true` forces it), which also repairs
root-owned files left by an earlier root-run boot. Before touching anything as root the supervisor
refuses a uid or gid of 0, a non-numeric value, a path that resolves to `/` or a system directory,
and a layout where the state root is or contains `CONTROL_PLANE_HOME`; a sentinel in the environment makes a
second pass through the root phase fatal. Everything after the re-exec, etcd and the API server
included, runs unprivileged. `CONTROL_PLANE_STAY_ROOT=true` opts out, with a warning.

Guards at boot, in order: the root must not be `CONTROL_PLANE_HOME` or contain the ephemeral `log/`, `run/` or
`cache/`; it must be writable by the running uid; it is forced to mode 0700 and everything the
supervisor writes uses `umask 077`; with `CONTROL_PLANE_REQUIRE_PERSISTENT=true` (set in the image) a root on the same
filesystem as `CONTROL_PLANE_HOME`, meaning no volume is mounted, fails the boot; etcd data without the PKI that
signed it is refused rather than overwritten with a new CA (the PKI being either `pki/ca.crt` or
`pki.sealed`).

`VERSION` is a high-water mark of the etcd and Kubernetes versions that have written the state. An
image older than the mark refuses to start; `CONTROL_PLANE_ALLOW_DOWNGRADE=true` lets one boot through with a
warning and leaves the mark unchanged. Pre-release suffixes are ignored in the comparison. Crossplane
keeps no local state (everything is in etcd), so it is not stamped; adding it is open.

Kubeconfigs, the Crossplane TLS material unpacked from its Secret, logs and caches (`xpkg`, `xfn`,
Terraform plugins) are derived or re-fetched every boot and stay on the ephemeral filesystem, so a
change of external URL or SAN needs no state migration and volume snapshots stay small.

When `CONTROL_PLANE_ADMIN_TOKEN_ENABLED=true`, the admin bearer token is persisted with the PKI. Setting `CONTROL_PLANE_ADMIN_TOKEN` (at least 32 characters of
`[A-Za-z0-9._-]`) rotates it on the next boot; removing the variable keeps the stored token. The
value is never logged unless `CONTROL_PLANE_LOG_ADMIN_TOKEN=true`.

There is no migration from Phase 1 layouts: a volume at the old `/var/lib/etcd` is not adopted. No
Railway deployment existed before this change.

## Secrets, audit and credential lifetimes

**Encryption at rest.** _Whether this coverage is merged and deployed is stated once, in the entry
"Encryption at rest for every resource type" of the [roadmap](../roadmap.md). This part owns the
mechanism and its limits; the operator's steps are in the runbook, under
[Encryption at rest and key rotation](../getting-started/deploy-to-railway.md#encryption-at-rest-and-key-rotation),
and the runs with their figures are in the [2026-12-13 report](../reports/2026-12-13.md)._

The API server encrypts every resource type it stores in etcd with secretbox
(`--encryption-provider-config`): the built-in types and every custom resource, the kinds of a
provider or an XRD added later included, because the EncryptionConfiguration names the wildcard
`*.*` and keeps no list of types.

Four things are stored unencrypted:

- **Two resource types, `events` and `leases.coordination.k8s.io`**, because they are short-lived
  and rewritten constantly. They are listed before the wildcard, since kube-apiserver uses the
  first entry that names a resource.
- **Two internal bookkeeping keys of the API server**, which it writes without a REST type: its
  own address lease under `/registry/masterleases/` and the service IP allocation map under
  `/registry/ranges/`. No EncryptionConfiguration entry reaches them.

None of the four is meant to hold credentials. Events are the one of the four that carries text
derived from the objects: names and the reason text of reconcile steps, including error messages
from providers, which can quote what a provider was given. They expire after about an hour: the
supervisor does not pass `--event-ttl` to kube-apiserver, so the Kubernetes default of one hour
applies.

The key is 32 random bytes, base64, supplied as `CONTROL_PLANE_ENCRYPTION_KEY`
from the platform's secret store; the image sets `CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=true`, so a missing key
fails the boot there, while the native harness generates one under `pki/` with a warning. The key
itself never touches the volume when supplied externally: the EncryptionConfiguration is written
under `run/` each boot, and the key is removed from the supervisor's environment before any
component starts, so no child process inherits it. A key that is not exactly the base64 of 32 bytes
is refused. At boot the supervisor logs the coverage and the key's fingerprint, never the key:

```
encryption at rest: every resource type (all but events, leases.coordination.k8s.io), secretbox, key <fingerprint>
```

Two stamps in the state root say what the data in etcd is under. `state/ENCRYPTION` holds the
16-hex fingerprint of the key every object was last rewritten under, and `state/ENCRYPTION_SCOPE`
holds the name of the coverage it was last rewritten under, `all-v1` today (the name changes
whenever the coverage does). The stamps are files on the volume: they are not part of the data in
etcd, and so not part of an etcd snapshot (see **Restore** under
[Capacity](#capacity-etcd-quota-snapshots-and-memory)). When a stamp is missing, or the key stamp
names another key than the boot runs with,
the supervisor rewrites every stored object once the API server is up and before any controller
starts (`finish_encryption`): Secrets first, then every other type the API server's discovery
lists, each object read through the API and written back unchanged, so the API server stores it
again under the current key. Only then are both stamps written, and the boot logs:

```
encryption at rest: rewrote <M> object(s) across <N> resource type(s) under key <fingerprint> in <s>s, 0 failures; coverage all-v1 recorded
```

Three cases take that path:

- **A new state root.** Whatever the first boot has stored by then is rewritten.
- **A key rotation.** A boot with a key other than the stamped one is refused unless the previous
  key is passed as `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS`; with it, the previous key is kept for
  reading and every object is re-encrypted under the new one, not only Secrets.
- **A state root from before coverage was recorded.** The key is the same and nothing is asked of
  the operator: an existing deployment brings its stored objects under the coverage by itself on
  its first boot with an image that records it.

One case is refused instead: a state root whose `ENCRYPTION_SCOPE` holds a value the image does
not know fails the boot. The image cannot tell what such a state root is under, so it neither
rewrites it nor takes it as covered.

The rewrite runs inside the boot, so it adds to the time until `control plane UP`: under 20 s on a
fresh state root and about 35 to 70 s on an installed one, on the harness (the 70 s end is one run made before the fix round; the runs are in the
[2026-12-13 report](../reports/2026-12-13.md); on Railway, the upgrade of 2026-12-14 rewrote 492 objects in 18 s, see the [2026-12-14 report](../reports/2026-12-14.md)).

**The first rewrite is one-way.** Once a state root has been rewritten under this coverage, an
image from before the coverage can no longer read it: that image decrypts Secrets only, so it
fails on every other type. The `VERSION` stamp does not cover this case. The supervisor says so in
the log before the first rewrite of an installed state root (`Once it completes, an image from
before this coverage can no longer read the state root; going back needs a backup taken before
this boot`). Going back means restoring a
volume backup taken before the upgrade.

**When a rewrite fails.** The boot fails with neither stamp moved, so the next boot runs the whole
rewrite again; what the failed run already rewrote costs the next one a read and no write. Each
failure is a `WARNING` that names the resource type and the object, never its content. There are
two ways to a running plane before the cause is removed, one per case:

- **The recovery switch, for a coverage rewrite.** `CONTROL_PLANE_ENCRYPTION_REWRITE` is `auto`
  (the default) or `skip`. With `skip` and the key unchanged, the plane boots without rewriting,
  moves neither stamp and logs a `WARNING` (`encryption at rest:
  CONTROL_PLANE_ENCRYPTION_REWRITE=skip, so the stored objects were not rewritten and coverage
  all-v1 is not recorded; ...`). Objects written from then on are encrypted; earlier ones stay as
  they were. Because no stamp moved, the first boot without the setting runs the rewrite. `skip`
  is refused with a `FATAL` on a key rotation, where the key swap below is the way out, and it is
  ignored with a `WARNING` on a state root that has no key stamp yet.
- **The key swap, for a rotation.** With the two keys swapped (the old one as
  `CONTROL_PLANE_ENCRYPTION_KEY`, the new one as `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS`) the key
  stamp matches the current key again, so that boot asks for no rewrite and reads objects under
  either key. The `FATAL` line of a failed rotation names the swap. When the coverage is also
  still to record (a rotation on the same boot as the upgrade), the swapped boot would rewrite
  for the coverage, so the `FATAL` names the swap together with
  `CONTROL_PLANE_ENCRYPTION_REWRITE=skip`, which is honoured on that boot; the setting is removed
  again when the keys are swapped back. While the keys are swapped, new writes go under the old key again. For a
  rotation made because the old key may be known to someone else, that is the wrong state to stay
  in: remove the cause and complete the rotation.

**Webhooks.** The rewrite runs before Crossplane and the providers start, so at that point of the
boot nothing serves an admission or conversion webhook. With `CONTROL_PLANE_ENABLE_WEBHOOKS=true`
and a rewrite due, the supervisor logs a `WARNING` that says so: a write the API server must send
to a webhook whose backend is not running yet can be refused, which fails the rewrite. Whether
that combination has been run is in the report's not-run list.

**What a rewrite does not remove.** A rewrite stores the current version of each object again. It
does not go back over what was stored earlier:

- **Earlier revisions inside etcd**, until they are compacted. kube-apiserver compacts on its own
  default interval of five minutes, and etcd runs with `--auto-compaction-retention 1` (one hour).
  The supervisor's maintenance pass compacts only while an etcd alarm is raised.
- **Free pages of the database file**, which keep earlier bytes until etcd reuses them or the
  database is defragmented. The maintenance pass defragments only when a quarter or more of the
  file, or over 100 MiB, is free inside it, or under an alarm
  ([Capacity](#capacity-etcd-quota-snapshots-and-memory)); nothing defragments because a rewrite
  ran.
- **etcd's write-ahead log segments**, which keep earlier writes until etcd purges them. The
  supervisor passes etcd no flag for this and purges nothing itself, so etcd's defaults decide
  when a segment goes.
- **etcd snapshots under `state/snapshots`** taken before the rewrite, which hold the data as it
  was stored then, until the maintenance pass rotates them out (it keeps
  `CONTROL_PLANE_ETCD_SNAPSHOT_KEEP`, two by default).
- **Volume backups** taken before the rewrite, which hold the same, until the platform's
  retention removes them (Railway's is under
  [Capacity](#capacity-etcd-quota-snapshots-and-memory)).
- **The two bookkeeping keys** named above, which the API server writes itself.

A value that was stored before the upgrade, and whose exposure through an old backup or snapshot
would matter, should be rotated at its source after the upgrade, and the old snapshots under
`state/snapshots` and the old volume backups aged out or deleted.

A volume snapshot taken after the rewrite, read without the key, yields ciphertext for everything
but the four prefixes above, as far as the current revisions go.

**Wrapped plane keys.** _Whether this is merged and deployed is stated once, in the entry
"Encryption at rest for every resource type" of the [roadmap](../roadmap.md). This part owns the
mechanism and its limits; the operator's steps, the log lines to look for and the refusals an
operator can meet are in the runbook, under
[Wrapped plane keys](../getting-started/deploy-to-railway.md#wrapped-plane-keys), and the runs,
with the list of what was not run, are in
[Session 2 of the 2026-12-14 report](../reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys)._

The encryption key above covers what the API server stores in etcd. The plane's own keys are
files, not objects in etcd, so it does not cover them. A second key does:
`CONTROL_PLANE_PKI_KEY`, a service variable of the same form (the base64 of 32 random bytes,
`openssl rand -base64 32`). With it set, the volume holds the plane's keys as one encrypted and
authenticated file, `state/pki.sealed`, and no plain key file. Without it, and with no
`pki.sealed` on the volume, the keys are plain files under `pki/` as before. Every boot logs one
line that says which of the two it is (a `WARNING` for plain files where
`CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=true`, as in the image); the texts are in the runbook.

The two keys have two jobs and must be two values: a boot is refused when a wrap key, the current
one or `CONTROL_PLANE_PKI_KEY_PREVIOUS`, equals an encryption key, the current one or
`CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS`. A wrap key that is not exactly the base64 of 32 bytes is
refused too. Like the encryption key, the wrap key is taken out of the supervisor's environment
before any component starts, is never an argument of a process, and is logged only as its 16-hex
fingerprint. Two things go further than for the encryption key. The supervisor refuses to run
traced (`set -x`) with a wrap key set, because a trace prints every value the shell expands. And
once `pki.sealed` is written, the wrap keys are emptied from the supervisor's shell variables, so
the rest of its life does not carry them there (what its exec-time environment still holds is
under the limits below).

What is in `pki.sealed` is what must survive a restart (the supervisor's list `PKI_PERSISTENT`):

- the three CAs (cluster, front-proxy, etcd), certificate and key;
- the service-account key pair (`sa.key`, `sa.pub`);
- the API server's serving certificate, its key and its SAN record;
- the etcd server certificate and the front-proxy client certificate, with their keys;
- the two exported identities, `admin` and `applier`;
- `tokens.csv`, when the bearer token is on.

What is not in it:

- **The identities minted on every boot** (`admin-internal`, `controller-manager`,
  `dashboard-reader`, the two etcd client certificates). They are made again at each boot and
  exist only in the working directory.
- **The CA serial files.** `openssl` starts from a random serial when the file is absent, and
  leaving them out means `pki.sealed` changes only when one of the files above does.
- **`encryption.key`**, the encryption key a plane generates for itself when
  `CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=false` (the native harness, not the image). It stays a
  plain file under `pki/` on the volume in both modes, and a wrapped boot of such a plane says
  so: `plane keys: wrapped, but the encryption key is a plain file on the volume`, with the
  path.

The first two groups are the supervisor's second list, `PKI_PER_BOOT`. **Every file of the
working directory must be in one of the two lists.** Before `pki.sealed` is written the
supervisor compares each name there with both, and stops the boot on a name that is in neither:
such a file would not be in `pki.sealed` and would be gone at the next boot without a word. A
file that `bootstrap_pki` newly writes is therefore added to one of the lists in the same change.

**The file.** `pki.sealed` has the format `pki-seal-v1`: a version line, a line with a 64-hex tag,
then the ciphertext.

- **The ciphertext** is a tar of the files above, encrypted with AES-256-CTR by `openssl enc
  -pbkdf2` (10000 iterations, pinned) under a fresh random salt per write.
- **Two subkeys** are derived from the wrap key, so neither the cipher nor the tag ever sees the
  wrap key itself. Each is the hex SHA3-256 of a label line followed by the wrap key: the label
  is `pki-seal-v1 key enc` for the cipher's passphrase and `pki-seal-v1 key mac` for the tag.
- **The tag** is the hex SHA3-256 of the line `pki-seal-v1 tag`, the `mac` subkey and the
  ciphertext, in that order: encrypt-then-MAC. It is checked, on a copy of the file under the run
  directory, before anything is decrypted: a file whose tag does not match is never unpacked.
- **Why SHA3-256, and why `openssl dgst`.** `openssl enc` offers no authenticated cipher mode on
  the command line, and `openssl` takes a MAC key only as an argument, which would put a key on
  a command line. So the tag is a hash of the key followed by the data, read from a pipe. That
  construction is sound with SHA3, a sponge function, where a keyed prefix hash is not open to
  length extension; with SHA-256 it would be.
- **Unpacking is by name.** A file that verifies is unpacked into an empty mode 700 directory:
  only the names of `PKI_PERSISTENT`, each once, each a regular file. Any other entry (another
  name, a link, a directory, a name twice) stops the boot with nothing unpacked.

**Deliberately temporary.** The construction is built from what the image already has (`openssl`
and `tar`) and stays in place until a key service holds these keys (Phase 4 on the
[roadmap](../roadmap.md)). The version line `pki-seal-v1` is there so that a later image can
recognise the file and migrate from it.

**Where the working keys live.** At boot the supervisor unpacks `pki.sealed` into `run/pki`
(mode 700) on the container's ephemeral disk and points `CONTROL_PLANE_PKI_DIR` there for the
rest of the boot, so every component reads its certificates from that directory. It is removed at
shutdown and at the start of the next boot. A restart unpacks the same keys, so the CAs and the
exported identities stay the same and every issued kubeconfig stays valid. The working copy is
off the volume only because the run directory is, so the supervisor checks that before it unpacks
anything: a wrapped boot is refused when `CONTROL_PLANE_RUN_DIR` resolves to a path under the
state root, links followed, or, with `CONTROL_PLANE_REQUIRE_PERSISTENT=true` (the image), when
it is on the same filesystem as the state root.

**The stamp.** `state/PKI_KEY` holds the 16-hex fingerprint of the wrap key `pki.sealed` was last
written under. Which key a file is under is decided by the tag, not by the stamp, which words
the messages. It has one more use: it records that this state root's keys were wrapped. A boot
with a wrap key that finds the record (a fingerprint) and no `pki.sealed` is refused, unless
`CONTROL_PLANE_PKI_UNWRAP=true` asks for plain files, and whether or not plain files
are under `pki/`, so a lost `pki.sealed` is never answered with new keys or with whatever plain
files happen to be there. The stamp is written after `pki.sealed` is in place and, on the way
back, removed before it, so no interrupted boot leaves the record without the file.

**The order at boot.** Every step runs before the first component starts, so a boot that fails
here has started nothing.

1. **Unseal** (`prepare_pki_store`, before `bootstrap_pki`). With `pki.sealed` present, its tag is
   checked under `CONTROL_PLANE_PKI_KEY`, then under `CONTROL_PLANE_PKI_KEY_PREVIOUS`, and the
   file is unpacked into the working directory. With no `pki.sealed` and plain files under
   `pki/`, the files are copied to the working directory: a migration. With neither, it is a new
   plane. What this step writes on the volume is limited to four things: a stale
   `pki.sealed.tmp` is removed; plain copies that an interrupted boot left beside `pki.sealed`
   are removed (same cluster CA only); a `PKI_KEY` record without `pki.sealed` is removed on a
   boot that runs on plain files; and, on request, the unwrap (**The way back**, below).
2. **`bootstrap_pki`** runs on the working directory, unchanged: it creates what is missing and
   reissues what is outside its policy.
3. **Seal** (`seal_pki_store`). After the check of the two lists, the supervisor writes
   `pki.sealed.tmp` on the volume and syncs it.
4. **Read back.** It checks the tag of `pki.sealed.tmp`, unpacks it into a scratch directory under
   `run/` and compares the result with the working directory. Only then is the file renamed over
   `pki.sealed`. The rename is atomic: the next boot finds the old file or the new one, both
   complete.
5. **The stamp** is written.
6. **Migration only:** the plain files are removed from `pki/` on the volume.

Steps 3 and 4 run only when there is something to write: a new plane, a migration, a rotation, or
a persistent file that `bootstrap_pki` changed on this boot (a renewed certificate, a new SAN
set, a rotated bearer token), in which case the log says `plane keys: pki.sealed written again (a
certificate or the token file changed on this boot)`. On any other boot the seal step does not
write `pki.sealed` again; it writes the record only where that is missing or differs (after a
restore without it, or an interrupted way back).

A boot interrupted between the rename and the removal of the plain copies leaves `pki.sealed` and
plain files of the same CA; the next boot unpacks `pki.sealed`, removes the plain files and logs
that it did. When the two hold different cluster CAs, the boot stops instead of choosing between
them. Which of these cases were run is in the
[report](../reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys).

**Refusals.** With `pki.sealed` on the volume, no boot starts a plane without reading it: a boot
without the key, with a key the tag does not match, or with a file that is not `pki-seal-v1` or
holds an entry that does not belong, stops before anything starts and with nothing unpacked. A
tag that does not match means another key or a file changed after it was written; the two cannot
be told apart from the file. The messages and what to do about each are in the runbook's table,
[When the boot is refused](../getting-started/deploy-to-railway.md#wrapped-plane-keys).

**Rotation.** With the new key as `CONTROL_PLANE_PKI_KEY` and the old one as
`CONTROL_PLANE_PKI_KEY_PREVIOUS`, one boot unpacks `pki.sealed` with the old key and writes it
again under the new one, by the same read-back and rename; the keys inside are unchanged. The
steps are in the [runbook](../getting-started/deploy-to-railway.md#wrapped-plane-keys).

**The way back.** `CONTROL_PLANE_PKI_UNWRAP=true`, with the key still set, writes the files of
`pki.sealed` as plain files under `pki/` on the volume, reads them back, and only then removes
the stamp and `pki.sealed`, the stamp first: an interruption between the two leaves `pki.sealed`
without its record, which boots, and never a record without its file, which is refused. The steps
are in the [runbook](../getting-started/deploy-to-railway.md#wrapped-plane-keys).

**An image from before this change** does not know `pki.sealed`. On a wrapped state root it finds
etcd data without `pki/ca.crt` and refuses to boot by the state-root guard it already had; it
does not mint a new CA, and the `VERSION` stamp does not cover this case. The order to follow
before going back to such an image is at the top of the runbook's
[Wrapped plane keys](../getting-started/deploy-to-railway.md#wrapped-plane-keys).

**Removing files from `pki/` by hand.** Two procedures delete a file under `pki/` so that the
next boot reissues it: the etcd CA rotation, under **etcd client authentication** below, and the
`applier` certificate, in the runbook under
[Which kubeconfig for what](../getting-started/deploy-to-railway.md#which-kubeconfig-for-what).
With wrapped keys those files are inside `pki.sealed`, and the working directory is unpacked from
it again at every boot, so a deletion has to be made on plain files. The procedure is in the
runbook, under [Wrapped plane keys](../getting-started/deploy-to-railway.md#wrapped-plane-keys).

Limits to be plain about:

- **It protects copies of the volume, not a running container.** A backup, a snapshot or the
  volume read from outside the container does not hold the plane's keys in the clear. Inside,
  every process runs as the same uid and can read the working keys under `run/pki`, as it could
  read `pki/`. The supervisor's own exec-time environment block keeps the wrap key for the life
  of the container, the residual recorded below for the provider tokens; emptying the shell
  variables does not change that.
- **It does not protect against writes to the live volume.** Someone who can write the state
  root can replace what the next boot reads, as on a plane with plain files: remove `pki.sealed`
  together with its record, for instance, and the next boot takes the plain files it finds, or
  makes new keys on an empty state root. The record check narrows this (removing `pki.sealed`
  alone is refused); it does not close it. There is no rollback counter either: an older
  `pki.sealed` under the same key is accepted.
- **The working copy is off the volume only because the run directory is.** The supervisor
  checks the layout (above); it does not make the run directory memory-backed, so the working
  keys are plain files on the container's ephemeral disk while the plane runs.
- **The key must be random.** Generate it with `openssl rand -base64 32`. The supervisor checks
  the shape of the value (the base64 of 32 bytes), not its randomness, and the subkeys are plain
  hashes of it: a guessable value gives a guessable wrap.
- **Removing a file does not erase it.** The plain files of a migrated state root can remain in
  freed blocks of the volume, and they are in every volume backup taken before the migration,
  until that backup ages out. The same holds for an unwrap followed by a wrap. Rotating what
  those files held is a separate, deliberate step, and the cluster CA has no rotation procedure.
- **The key sits in the same Railway service as the volume.** Both keys are service variables of
  the service the volume is attached to, so anyone with access to that service, its variables or
  a shell in its container, has the key and the volume. The wrap separates the keys from the
  volume's copies, not from the platform account.
- **Losing the wrap key loses the plane's identities.** Without the key, `pki.sealed` cannot be
  read, and the CAs, the service-account key and the exported identities are gone unless a
  volume backup from before the migration, or from a time the plane ran unwrapped, still holds
  them as plain files. The objects in etcd are encrypted under the encryption key alone and stay
  readable with it, but the supervisor refuses etcd data without the cluster CA and has no
  procedure for giving existing data a new one. The operator's choices are in the runbook, under
  **If the key is lost** in
  [Wrapped plane keys](../getting-started/deploy-to-railway.md#wrapped-plane-keys).
- **`encryption.key`**, where a plane generates one, is not wrapped (above).

**Audit.** With `CONTROL_PLANE_AUDIT_ENABLED` (default on) the API server writes a JSON audit log to
`CONTROL_PLANE_AUDIT_LOG_PATH` (default `log/audit.log`, rotated at 20 MB, three backups, seven days). The
policy records every write and every human access to a Secret at `Metadata` level (who, what, when,
never the body). Reads of Secrets by the in-container identities (`control-plane-internal`,
`system:kube-controller-manager`) are excluded, since the controllers read them on every reconcile
and would drown the log; reads of other resources and the health, discovery and metrics endpoints are
not logged either. Failed authentication is never audited by the API server. The log lives on the
ephemeral filesystem and is lost on redeploy; `CONTROL_PLANE_AUDIT_LOG_PATH=-` sends it to the API server's
stdout instead for a platform log drain to keep (D6).

**Credential lifetimes.** Two kinds of client certificate exist. The exported ones are the `admin`
certificate in `kubeconfig-external` and, since the one-door change (2026-12-10), the `applier`
certificate in `kubeconfig-applier` (see [The one door](#the-one-door)): valid `CONTROL_PLANE_CLIENT_CERT_DAYS` (default 90), reissued at boot once less than
half that remains or if it outlives the policy, so a kubeconfig handed to a person expires within 90
days and a restart past the midpoint hands out a renewed one. The in-container clients (the
supervisor, Crossplane, the four providers, the controller manager, and the admin dashboard
generator) use separate `admin-internal`, `controller-manager` and `dashboard-reader` certificates
that are minted fresh on every boot with a long lifetime
(`CONTROL_PLANE_INTERNAL_CERT_DAYS`) and never leave the container, so a long-running container cannot lose its
own credentials. An hourly watchdog restarts the container if any in-container certificate or the
serving certificate has under seven days left. The serving certificate is valid
`CONTROL_PLANE_SERVING_CERT_DAYS` (default 365) and is reissued when its SAN set changes or within 30 days of
expiry. The two CAs stay long-lived. `CONTROL_PLANE_TLS_MIN_VERSION` defaults to TLS 1.2.

Two limits to be plain about. Nothing revokes a certificate: a kubeconfig issued before this change,
or one that leaks, stays valid until its own expiry against the same CA, and rotating the CA is the
only revocation; the supervisor has no procedure for rotating the cluster CA (it generates one when
its key or certificate is missing, and refuses to boot when etcd data exists without it). And
the 90-day limit protects against a leaked kubeconfig, not against a leaked `ca.key`: whoever
holds that key can mint any credential. With the keys stored as plain files, `ca.key` lives on the
volume next to the data, so whoever holds the volume, or a copy of it, holds the key. With the
keys stored wrapped (**Wrapped plane keys**, above), the volume holds `ca.key` only inside
`pki.sealed`, so a copy of the volume also needs `CONTROL_PLANE_PKI_KEY`; a process inside the
running container reads the working copy either way.

**Bearer token.** The static admin token is a cluster-admin credential with no expiry and no
revocation path, so `CONTROL_PLANE_ADMIN_TOKEN_ENABLED` is `false` in the image: no token file is passed to the
API server, no token kubeconfig is written, and a token file left by an earlier boot is removed. The
native harness keeps it on. When on, `CONTROL_PLANE_ADMIN_TOKEN` rotates it as described above.

**The provider tokens.** Two cloud tokens reach the plane, `RAILWAY_TOKEN` (a Railway workspace or
account token) and, since Phase 3 item 2, `DIGITALOCEAN_TOKEN` (a DigitalOcean personal access token
with custom scopes), and both go down one path (`take_token` and `write_token_credentials` in the
supervisor). Each is read once before any component starts, right after the
privilege drop: leading and trailing whitespace is dropped, anything else outside `[A-Za-z0-9._-]`
(interior whitespace included) is refused with a fatal error that does not echo the value, and the
variable is removed from the environment, so etcd, the API server, the controller manager,
Crossplane, the providers and the terraform processes they fork never inherit it (B4). Refusal is
fail-fast: a malformed value stops the boot, and on Railway that means a restart loop until the
variable is fixed, the same trade as `CONTROL_PLANE_ENCRYPTION_KEY`. The credentials Secret (`railway-creds`,
`digitalocean-creds`; key `credentials`, JSON `{"token":"..."}`, which both Upjet providers read) is
built from the value by a builtin `printf` piped into `kubectl create secret
--from-file=credentials=/dev/stdin` and written with server-side apply, so the token is on no
command line, in no file, and not duplicated into a last-applied-configuration annotation; the
character check is what makes the hand-built JSON safe (the supervisor does not depend on `jq`; the image carries it only for the dashboard script); the set is
deliberately wider than any one token format (see
[Authentication](../getting-started/authentication.md)). From the Secret the supervisor writes a
legacy `ProviderConfig/default` and a namespaced `ClusterProviderConfig/default` for each provider
(`railway.crossplane.io/v1beta1` and `railway.m.crossplane.io/v1beta1`;
`digitalocean.crossplane.io/v1beta1` and `digitalocean.m.crossplane.io/v1beta1`). kubectl's
diagnostics on a failed write are logged with the token and its base64 form masked. A boot without
one of the tokens warns, naming the variable, and leaves any Secret from an earlier boot in place.

Two copies of each token remain and are accepted. The root phase's short-lived helpers (`find`,
`chown`, `su-exec`) run before the drop and inherit it; they run as root, which can read anything
anyway. And bash's `unset` does not scrub a process's own exec-time environment block, so
`/proc/<supervisor pid>/environ` holds the token for the life of the container. Every process in
the container runs as the same uid and can read the cluster-admin kubeconfig, and with it the Secret,
so that copy gives a same-uid process no extra reach. The justification is the single-uid model: if
a provider ever gets its own uid, or etcd client authentication separates privileges, scrub it, which
takes a re-exec of the supervisor with the tokens handed over on a pipe. The harness pins the residual
with a positive control, so closing it without updating this page fails `verify`. The `verify`
checks for all of this run, for each token, when it is given the same `RAILWAY_TOKEN` and
`DIGITALOCEAN_TOKEN` as `up` (`hack/native-cluster-from-files.sh` hands all three secrets over from
files); the check that no component carries the variable runs regardless.

**The admin dashboard's public password.** `CONTROL_PLANE_DASHBOARD_PASSWORD`, added with the public listener
on 2026-12-07, takes the same early path in `main()` as the provider tokens: it is read into a
local, the variable is removed from the environment before any component starts, and bash's
`unset` again cannot scrub this process's own exec-time environment block, so
`/proc/<supervisor pid>/environ` keeps it for the life of the container (the same documented
residual as the two tokens). Unlike a token, it is not written into a Secret: when the public
listener is on, `start_dashboard` writes it just before the server starts to
`${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password`, mode 600, in the ephemeral run directory and never on
the volume, and passes the server `--password-file` with that path, so the value is never on a
command line and never in a log line. The server reads the first line once at startup, so a
changed variable needs a redeploy. The file is removed at shutdown, and the next boot removes any
left from a previous run before the server starts. A missing, short (under 16 bytes) or
control-character value turns off the public listener alone, with one `WARNING`; the loopback
listener keeps serving. On Railway the variable is set in the dashboard and sealed, so its value
cannot be read back from Railway's UI, API or CLI (the steps are under
[Public URL](../platform/admin-dashboard.md#turning-it-on)).

**One identity for every provider.** The four supervised providers run as the same uid and start
with the same cluster-admin kubeconfig (`admin-internal`), so each can read every Secret on the
plane and every file the others own. A compromise of any one of them, and the patched Railway
Terraform provider is the weakest link (a community binary carrying a local patch, driven by
Terraform with the token in its configuration), therefore exposes both cloud tokens, the other
providers' Terraform state and workspaces under `${CONTROL_PLANE_HOME}/tf*`, and every DOKS kubeconfig the
plane holds (see [Cloud and target-cluster providers](#cloud-and-target-cluster-providers)). The
single-uid model is what Phase 2 accepted for one provider; with four it is a recorded risk, and
narrower per-provider identities (a client certificate plus a Role per provider, or separate uids
with the uid split described under etcd client authentication below) are a follow-up, raised by the
security lens of the Phase 3 item 2 review.

**etcd client authentication.** Both of etcd's loopback listeners, client and peer, take TLS only
and demand a client certificate signed by a CA of its own, `pki/etcd-ca`, which signs nothing else:
a certificate from the cluster CA, `admin-internal` included, is refused. One server certificate
covers `localhost`, `127.0.0.1` and `::1` for both ports and follows the serving-certificate policy
(reissued within 30 days of expiry, or when its key no longer matches); the two client identities,
the API server's and the supervisor's own `etcdctl`, are minted every boot like the other
in-container identities and never leave the container. Keys and certificates are written to temp
names and moved into place, and a CA is regenerated when either of its files is missing, so a crash
mid-issue cannot wedge the next boot. Existing state migrates on the first boot: the CA and
certificates are generated, etcd restarts on the same data over TLS, and the member's recorded peer
URL is updated to `https` (the `--initial-*` flags are read only when the data directory is created).
Rotation is deliberate and simple: remove `etcd-ca.crt` and `etcd-ca.key` and reboot; every etcd
certificate is reissued and the data stays readable (with wrapped plane keys the two files are
inside `pki.sealed`, and the deletion follows the procedure under
[Wrapped plane keys](../getting-started/deploy-to-railway.md#wrapped-plane-keys) in the runbook).
Until then a leaked client certificate stays
valid, there being no revocation. What this does and does not buy, plainly: it closes the network
path, so nothing that merely reaches loopback can read, write or disrupt etcd, and it is a
prerequisite for running the provider under a uid of its own. In today's single-uid container every
process can read the client key files and `etcd-ca.key` itself, so it does not yet separate the
provider from etcd. That separation needs the uid split proper: per-component ownership of the key
files and the etcd data directory, a PKI directory the provider cannot traverse, and a reduced RBAC
identity for the provider in place of `system:masters`.

## The one door

Step 2 of the plan to make the plane act like Terraform (decided 2026-12-09, see the
[roadmap](../roadmap.md)), built on 2026-12-10. The door and the applier (PR #43) are merged as
`7c0a52a` and deployed to Railway (deployment `1a1d8df0`). The door, the applier's rights and
its guard were exercised on the live plane on 2026-12-10 (dry-run refusals and an admission,
then real writes through the applier;
[Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard));
the full set of cases is proven on the native harness. The applier's publish
allowlist policy (PR #45) is merged as `a88c2d5` and deployed to Railway (deployment `d3c005b0`,
whose banner read `one door: enforced`): applied at boot, with no refusal on the live plane, so
harness-proven only. This section is the design; the idea in brief is
[State and guardrails](../concepts/state-and-guardrails.md) under Concepts. The
operator's runbook, with the refusal message, the banner states and the recovery switch, is
[The one door](../getting-started/deploy-to-railway.md#the-one-door); the owner's page for the
applier credential, with every refusal and its fix, is [The applier](../platform/applier.md).

**What it is.** `KubernetesCluster`s and `Workload`s change only through declared state, so a
stray write with the admin kubeconfig cannot change them. A built-in ValidatingAdmissionPolicy,
`control-plane-one-door` (`cluster/images/control-plane/manifests/one-door.yaml`), with its binding
of the same name and `validationActions: [Deny]`, matches CREATE, UPDATE and DELETE of
`kubernetesclusters` and `workloads` in `platform.railway.crossplane.io`, every API version. It
admits the user `control-plane-internal`, the user `system:kube-controller-manager` and the group
`control-plane:appliers`, and refuses everyone else. It is evaluated inside kube-apiserver; no
webhook, which this plane cannot serve. `failurePolicy` is `Fail`, so a policy that cannot be
evaluated refuses the write. Status writes are not matched: a rule on `workloads` does not match
the subresource `workloads/status`, so Crossplane's status writes never meet it.

**The identities and what the door does with each.**

| Certificate | User, group | Kubeconfig | Exported | One door |
|-------------|-------------|------------|----------|----------|
| `admin` | `control-plane-admin`, `system:masters` | `kubeconfig-external` | yes | refused |
| (bearer token, off in the image) | `control-plane-admin`, `system:masters` | `kubeconfig-external-token` | yes, when `CONTROL_PLANE_ADMIN_TOKEN_ENABLED=true` | refused |
| `applier` | `control-plane-applier`, `control-plane:appliers` | `kubeconfig-applier` | yes | admitted |
| `admin-internal` | `control-plane-internal`, `system:masters` | `kubeconfig` (the supervisor, Crossplane, the providers) | no | admitted: Crossplane writes the composite's finalizers, metadata and `spec.crossplane.resourceRefs` through the main resource, so refusing it would wedge every composite |
| `controller-manager` | `system:kube-controller-manager`, `system:masters` | `${CONTROL_PLANE_RUN_DIR}/controller-manager.kubeconfig` | no | admitted: the garbage collector and the namespace controller delete composites whose owner or namespace is gone; `--use-service-account-credentials=false`, so every controller in it uses this name |
| `dashboard-reader` | `control-plane-dashboard-reader`, `control-plane:dashboard-readers` | `kubeconfig-dashboard` | no | not matched: it only reads (see [The admin dashboard endpoint](#the-admin-dashboard-endpoint)) |

**The applier.** The `applier` certificate (O `control-plane:appliers`, the supervisor's
`APPLIER_GROUP`) is not cluster-admin. Its ClusterRole `control-plane-applier`
(`cluster/images/control-plane/manifests/applier.yaml`) grants:

- every verb on `kubernetesclusters` and `workloads`;
- get, list and watch on `railwaypublishtargets`, nothing more. The allowlist is operator-owned:
  it bounds what a `Workload` may publish to Railway with the plane's own Railway token, so the
  identity that declares `Workload`s must not also widen it. Targets are changed with the admin
  kubeconfig, which the door does not refuse for that kind;
- get, list, watch, create, update, patch and delete on namespaces;
- create, update, patch and delete on Secrets, never get, list or watch, so it cannot read the
  provider tokens or any kubeconfig Secret;
- get and list on `providerconfigs` of `kubernetes.m.crossplane.io` and `helm.m.crossplane.io`,
  and get, list and watch on events.

It cannot change RBAC, the admission policies, CRDs, Compositions or the providers.

**The applier guard.** RBAC can only grant Secrets, namespaces and the product kinds
cluster-wide, so a second ValidatingAdmissionPolicy, `control-plane-applier-guard`, in its own
file (`cluster/images/control-plane/manifests/applier-guard.yaml`), narrows that for the applier
group alone. It protects the plane's own namespace and the Kubernetes system namespaces:
`crossplane-system`, `kube-system`, `kube-public`, `kube-node-lease` and `default`. For the
applier it refuses:

- CREATE, UPDATE and DELETE of a Secret in a protected namespace, and of a protected Namespace
  object itself;
- CREATE and UPDATE of a `KubernetesCluster` or a `Workload` in a protected namespace. A product
  object's Composition reads Secrets by name in the object's own namespace (a `Workload`'s
  `secretRef`, a `KubernetesCluster`'s `connectionSecretName`), so a product object belongs in a
  namespace that holds the owner's own Secrets, never in one that holds the plane's.

Each rule has its own message; the texts and their fixes are in the table
[When you are refused](../platform/applier.md#when-you-are-refused).

DELETE of a product object is not matched on purpose: a delete reads no Secret, and an object left
in a protected namespace (from before the guard, or created while the door was off) must stay
removable through `kubeconfig-applier`, the only external identity the door lets delete it. Other
identities are not matched, so Crossplane and the supervisor keep writing their own Secrets in
these namespaces. The list of namespaces is literal and names `crossplane-system`, which is why
the supervisor withholds the applier's RBAC when `CONTROL_PLANE_CROSSPLANE_NAMESPACE` is anything
else (below). `failurePolicy` is `Fail`.

**The publish allowlist policy.** Added on 2026-12-10 (PR #45, merged as `a88c2d5` and deployed
as `d3c005b0`; not exercised on the live plane), at the
owner's request that the applier be held to the `RailwayPublishTarget` lists at admission, as a
second layer over the Composition's check. A third ValidatingAdmissionPolicy, `control-plane-applier-publish`, in its own file
(`cluster/images/control-plane/manifests/applier-publish.yaml`), checks the applier's publishing
`Workload`s against the `RailwayPublishTarget` they name, at admission. Its `paramKind` is
`RailwayPublishTarget` and its binding's `paramRef.selector` is `{}`, so it is evaluated once per
target and the results are ANDed; each validation reads "this target is not the one the Workload
names, or it allows the namespace and the variable". It matches only the group
`control-plane:appliers`, only a `Workload` with `spec.publish`, and only CREATE, or UPDATE when
`spec.publish` differs from the stored object; DELETE is not in its rules. For the target named
by `spec.publish.railway.targetRef.name` it refuses, with `reason: Forbidden`:

- a namespace not in the target's `spec.allowedNamespaces`;
- a variable not in `spec.variableNames`. The variable is `spec.publish.railway.variableName`, or
  `metadata.name` upper-cased with dashes replaced by underscores plus `_ENDPOINT`, the
  Composition's derivation.

A target without either list allows nothing, as in the Composition. Each refusal names the target
and the namespace or the variable through a `messageExpression`, all of which the writer already
knows; no service or environment ID is read into it. The texts and their fixes are in the table
[When you are refused](../platform/applier.md#when-you-are-refused). The admin is not matched,
since the door already refuses it.

The policy is early feedback, not the enforcing control. It refuses the applier's write before it
is stored, and answers a server-side dry run, where the Composition would store the `Workload` and
mark it refused a reconcile later. The Workload Composition remains the enforcing layer: it covers
every writer and every later change to a target (the freeze on revoke). That is why the policy
gates nothing at boot (step 2a, below). What it does not check is listed under
[The applier is checked at admission too](../platform/publish-to-railway.md#the-applier-is-checked-at-admission-too).

`failurePolicy` is `Ignore` for this policy, changed from `Fail` at the second review of PR #45
on 2026-12-10: an advisory layer must not be able to stop `Workload` writes. With `Ignore`, an
evaluation error, or a `paramKind` the API server cannot resolve (the `RailwayPublishTarget` CRD
missing or not established), admits the write, and the Composition still decides. With `Fail`,
either case would have refused `Workload` creates and updates. So a `Workload` whose publish block
makes an expression fail is admitted by this policy and left to the Composition; the `Workload`
schema requires `spec.publish.railway` and its `targetRef`, so the API server's schema validation
refuses a `Workload` without them before either layer. The guard and the door keep
`failurePolicy: Fail` because they are enforcing controls: there, a policy that cannot be
evaluated must refuse the write. The behaviour with the CRD missing was not run on the harness;
the manifest's header states it. Should this policy ever refuse `Workload` writes unexpectedly,
the repair is in the runbook, under
[The one door](../getting-started/deploy-to-railway.md#the-one-door).

Design note, `parameterNotFoundAction: Allow`. With no target at all, the policy admits, and a
`targetRef` that names no existing target is admitted too, since no single per-target evaluation
sees that none matched; the Composition refuses both (`refused: no RailwayPublishTarget named
<ref>`). `Deny` was tried first and is not usable: the API server applies
`parameterNotFoundAction` while it configures the binding, before `matchConditions`, so with no
target it refused every CREATE and UPDATE of every `Workload`, by every identity, publishing or
not. The native harness caught this on 2026-12-10 and now pins the no-target case as a regression
check. `Deny` would not protect more either: once one real target exists, a missing name is the
unknown-name case anyway.

**Step 2a, at boot.** `one_door_apply` runs right after the API server is ready and before
kube-controller-manager (step 3), Crossplane or any provider starts, so no controller writes a
composite before the door is in place; on every boot after the first the policy is already in
etcd from the boot before. The XRDs come much later (step 11); a policy on a resource that does
not exist yet is accepted and matches nothing until it does. The order, the guard first and fail
closed, so the applier never holds its rights unguarded:

1. **The guard** (`applier-guard.yaml`), with the door on or off.
2. **The publish allowlist policy** (`applier-publish.yaml`), with the door on or off, whatever the
   guard did, best effort: it only narrows the applier, so applying it is never the less safe
   choice, and nothing waits for it. When the file is missing, does not name the group or cannot
   be applied, the log carries a `WARNING`, the banner's `one door:` line ends with a note that the
   publish allowlist is not enforced at admission, the applier keeps its RBAC, and a policy
   applied by an earlier boot is left in place. The owner decided this at the review of PR #45 on
   2026-12-10: as first built, a failure here withheld the applier's RBAC, so a layer that is
   redundant with the Composition gated every write of the applier.
3. **The applier RBAC** (`applier.yaml`), with the door on or off, but only when the guard
   applied and `CONTROL_PLANE_CROSSPLANE_NAMESPACE` is `crossplane-system`. Otherwise the RBAC is
   withheld and the ClusterRoleBinding `control-plane-applier` an earlier boot may have left is
   deleted (`one_door_unbind_applier`), so `kubeconfig-applier` has no permissions until the cause
   is fixed.
4. **The door** (`one-door.yaml`), or, with `CONTROL_PLANE_ONE_DOOR=false`, the deletion of its
   binding and then its policy. The door is applied even when the applier RBAC is missing: it then
   shuts on everyone but the in-container controllers, and the banner says the applier is broken.

Each apply is server-side with `--force-conflicts`, tried three times 5 s apart with a 30 s
request timeout (`kc_retry`), so a hand edit of any of the objects lasts until the next boot.
Before each apply the step refuses a file that is missing or does not name
`control-plane:appliers` (`manifest_names_group`), which would guard, bind or admit nobody; a
door that does not admit the applier would lock the owner out. In a policy file the check skips
whole-line YAML comments, so a header that mentions the group cannot stand in for an expression
that does not. Nothing in the step is fatal: a
failure is a `WARNING` that names the fix, and the `control plane UP` banner's `one door:` line
reports the outcome (every state is in the runbook's table).

**Settings.** `CONTROL_PLANE_ONE_DOOR` (default `true`): `false` is the recovery switch; any other
value is `FATAL` at boot. `CONTROL_PLANE_MANIFESTS_DIR` (default
`${CONTROL_PLANE_HOME}/manifests`; unset and empty both mean the default): where the supervisor
reads `applier-guard.yaml`, `applier-publish.yaml`, `applier.yaml`, `one-door.yaml` and
`dashboard-reader.yaml`. The Dockerfile copies `cluster/images/control-plane/manifests/` there;
the native harness points it at the repository directory. `CONTROL_PLANE_CROSSPLANE_NAMESPACE`
must stay `crossplane-system` for the applier to get its RBAC.

**What it is not.** A defence against the plane's own superuser: the admin kubeconfig is
`system:masters`, which RBAC does not stop, so the layers guard against mistakes and stray writes,
and the supervisor re-asserts every object on every boot. What the admin can still do (remove the
policies, `kubectl --as-group`, the recovery switch) is stated once, under
[Limits](../platform/applier.md#limits) on the applier's page.

**What the harness proves.** The door's behaviour is proven case by case on the native harness
(the live test of 2026-12-10 ran a few of the cases on Railway, see the top of this section), by
three probes in `hack/native-cluster.sh`: `one_door_probe` (the door, the guard and the applier's RBAC
as booted), `one_door_states_probe` (it sources the supervisor and drives `one_door_apply` through
its degraded states and back against the running plane, without a restart) and
`one_door_publish_probe` (the publish allowlist policy, with fake-ID targets and server-side dry
runs). The cases, the counts and what was not run are in the 2026-12-10 report:
[Session 2](../reports/2026-12-10.md#session-2-2026-12-10-the-one-door),
[Session 3](../reports/2026-12-10.md#session-3-2026-12-10-the-applier-publish-allowlist) and
[Session 4](../reports/2026-12-10.md#session-4-2026-12-10-merges-of-44-and-43-pr-45-review).

## Composition functions

Every Composition in Crossplane 2.x is a pipeline of functions, and a function is a gRPC server that
Crossplane dials over mTLS. The package manager runs functions as Deployments, which nothing here
could schedule, so they run the way the provider does: as supervised processes (Phase 3, item 1,
done 2026-11-26 on the harness and on Railway; the [2026-11-26 report](../reports/2026-11-26.md) has
both runs). Two are built into the image from their GitHub tags, `function-go-templating`
v0.13.3 and `function-auto-ready` v0.7.4, pinned by tag and by commit in the Dockerfile `ARG`s
(`FUNCTION_GO_TEMPLATING_VERSION` and `_COMMIT`, `FUNCTION_AUTO_READY_VERSION` and `_COMMIT`) and
in the Makefile, which the harness reads; the build and the harness fail when the tag no longer
resolves to the pinned commit (see [The control-plane
image](control-plane-image.md#keeping-the-dockerfile-portable)). Both modules require Go 1.26.11,
which moved the image's Go pin at the time (it is 1.27.4 since item 2; see [Cloud and
target-cluster providers](#cloud-and-target-cluster-providers)).

**Processes and ports.** `CONTROL_PLANE_FUNCTIONS` (default `function-go-templating function-auto-ready`)
names the functions, each a binary of that name under `CONTROL_PLANE_BIN_DIR`; the first listens on
`127.0.0.1:CONTROL_PLANE_FUNCTION_PORT_BASE` (default 9450; the harness uses 19450), the next on the port
after. Loopback only: the only caller is Crossplane core in the same container, and the SDK's own
metrics listener never binds (see **Order and drain** below). A name must be a
DNS label, since it becomes an object name and a certificate CN. `CONTROL_PLANE_FUNCTIONS=` (set empty)
disables functions: nothing is started or registered, the boot log says so, and labelled
registrations left by an earlier `CONTROL_PLANE_FUNCTIONS` are still pruned.

**The certificate chain.** Crossplane dials a function with the client certificate `crossplane core
init` wrote to Secret `crossplane-tls-client`, verifies the function's serving certificate against
the root CA in Secret `crossplane-root-ca` (keys `tls.crt`, `tls.key`) with ordinary hostname
verification, and the function verifies Crossplane's certificate against the same root CA. So the
supervisor unpacks the root CA to the ephemeral `run/tls/root-ca/` and, every boot, issues each
function a serving certificate signed by it: CN the function's name, SANs `localhost`, the name,
`127.0.0.1` and `::1` (the IP SAN is the one Crossplane checks), EKU `serverAuth`, valid
`CONTROL_PLANE_INTERNAL_CERT_DAYS`, written under `run/tls/functions/<name>/` beside a `ca.crt` that is the
root CA certificate. The cluster CA signs nothing here, and the harness checks that the serving
certificate verifies against the root CA and not against the cluster CA. The root CA key is
Crossplane's, borrowed only to sign, then deleted: every function certificate is signed first, then
the supervisor removes `tls.key` from `run/tls/root-ca/` (only `tls.crt` stays, for the readiness
probe and the per-function `ca.crt` copies), and only then starts the first function process; it logs `root CA key removed from ... after signing 2
function certificate(s)`; it is never written to the volume, and the harness checks that the key is
absent and the certificate present. The hourly watchdog covers the functions' certificates like the
others.

**Readiness.** A function is ready when `openssl s_client -alpn h2`, presenting Crossplane's own
client certificate, reports `Verify return code: 0 (ok)` and `ALPN protocol: h2` and no `SSL alert`.
The verify line alone is not enough: under TLS 1.3 the handshake completes before the server has
seen the client certificate, so a rejected one arrives as an alert afterwards; and the gRPC server
refuses anything but h2. On the harness both functions were ready 1 s after start. The harness
adds two negative controls, no client certificate and a certificate from the cluster CA
(`admin-internal`), each refused with a TLS alert, and on the positive control also requires the
server's HTTP/2 SETTINGS frame, which only arrives once mTLS completed.

**What the External runtime needs**, read from Crossplane 2.2.1's source
(`internal/xfn/function_runner.go`, `internal/xfn/capabilities.go`,
`internal/controller/pkg/revision/reconciler.go`,
`internal/controller/apiextensions/composite/reconciler.go`), three lessons:

* The function runner finds the process to dial by listing `FunctionRevision`s labelled
  `pkg.crossplane.io/package=<name>` with `spec.desiredState: Active` and dialling
  `status.endpoint`, with mTLS and ordinary hostname verification (hence the `127.0.0.1` IP SAN).
* The composite reconciler refuses to compose until the `CompositionRevision` reports
  `ValidPipeline=True`, which the capability checker grants only when every active
  `FunctionRevision` of the pipeline carries `status.capabilities` containing `composition`.
* Under `--package-runtime=External` nothing writes either field; only the Deployment runtime's
  hooks do, through a Service. So the supervisor writes them.

**Registration and its limits.** Once the functions are ready (step 6, after `crossplane core
start`; see **Order and drain**), the supervisor applies, with server-side apply so a reboot re-asserts the same objects, a
`Function/<name>` and a `FunctionRevision/<name>-local` (label `pkg.crossplane.io/package=<name>`,
`desiredState: Active`, `revision: 1`), then patches `status.endpoint` (`127.0.0.1:<port>`) and
`status.capabilities` (`[composition]`) through the status subresource. The `Function` CRD's CEL
rule requires `spec.package` to look like `registry/repository:tag` (a first attempt with
`local://<name>` was refused at boot), so both objects carry the placeholder
`supervised.local/control-plane/<name>:process`, as `spec.package` and as `spec.image`; nothing
resolves it. Both carry `crossplane.io/paused: "true"`, so the package manager's reconcilers only
set a `ReconcilePaused` condition and never fetch the placeholder image or recompute the status.
Both also carry the label `app.kubernetes.io/managed-by: control-plane-supervisor`, and after
registering, the supervisor deletes every labelled `Function` or `FunctionRevision` whose name is
not in `CONTROL_PLANE_FUNCTIONS` (the harness checks the label on both objects). The prune is not tidiness:
ports are positional, so a name removed from or reordered in the list would leave the previous
boot's `FunctionRevision/<old>-local` pointing at a port another function now owns, and Crossplane
would route `<old>`'s pipeline steps to the wrong process without an error. Unlabelled objects
were not written by the supervisor and are never touched; a failed list or delete fails the boot.
Two limits to be plain about. `kubectl get functions` shows them without `INSTALLED` or `HEALTHY`,
because the reconcilers that set those columns are paused. And a Composition refers to a function
by this name (`functionRef.name`), so the names in `CONTROL_PLANE_FUNCTIONS` are part of the plane's API.

**Validation at boot.** Before anything starts, `CONTROL_PLANE_FUNCTIONS` is checked and a bad list is fatal
with a message naming the fix: a name that is not a DNS label; a name listed twice (the second
registration would silently win); a name equal to one of the eight core components (`etcd`,
`kube-apiserver`, `kube-controller-manager`, `crossplane`, `provider-upjet-railway`,
`provider-upjet-digitalocean`, `provider-kubernetes`, `provider-helm`), since the name is also the
log file, the supervised-process name and the `GOMEMLIMIT` component; and a function port range
(`CONTROL_PLANE_FUNCTION_PORT_BASE` plus one port per entry) that overlaps any port the plane itself listens
on: `CONTROL_PLANE_APISERVER_PORT`, etcd's client and peer ports, `CONTROL_PLANE_KCM_PORT`, Crossplane's metrics, health
and webhook ports, the Railway provider's metrics port, and the three other providers' metrics,
health and webhook ports (8091 to 8095 and 9444 in the image). Without the last check a function
that lost the race for, say, 8080 would die before readiness and fail the boot with a less direct
message.

**Order and drain.** The boot order is etcd (1), kube-apiserver (2), the one door (2a, not a
process: an apply of admission policies and RBAC, see [The one door](#the-one-door)), kube-controller-manager (3),
CRDs (4, the four providers' directories), `crossplane core start` (5), the functions (6), the
Railway credentials and provider (7), the DigitalOcean credentials and provider (8),
provider-kubernetes (9), provider-helm (10), and then the plane's own XRDs and Compositions (11; a
failure there is a warning, not a fatal, see [Cloud and target-cluster
providers](#cloud-and-target-cluster-providers)), with the optional admin dashboard (12) after
them: the functions are step 6, after
Crossplane core (step 5), and deliberately not before it. function-sdk-go v0.7.1 (`Serve` in `sdk.go`) starts a
Prometheus metrics server on `DefaultMetricsAddress = ":8080"` in every function, on all interfaces,
with no flag or environment variable in either function's CLI to move or disable it, and it ignores
a failed bind (`_ = metricsServer.ListenAndServe() // Ignore errors`). Crossplane core's metrics
port defaults to 8080 as well, and Crossplane refuses to start when the port is taken; the first
Railway deploy with the functions started first crash-looped on exactly that, and the harness had
hidden the collision (the incident and the blind spot are in the [2026-11-26
report](../reports/2026-11-26.md)). With Crossplane first, it owns 8080, every function's metrics
bind fails silently, and the functions listen on their loopback gRPC port only; a dial Crossplane
attempts before a function is up is an ordinary reconcile error it retries. `EXPOSE 8080` in the
Dockerfile remains Crossplane's metrics. The harness keeps `CONTROL_PLANE_CROSSPLANE_METRICS_PORT` at 8080
(so 8080 must be free on the host) and checks both halves: `crossplane core owns its metrics port
8080 (controller-runtime metrics served there)` and, per function, `<fn> listens on loopback only
(its SDK metrics bind on :8080 lost to Crossplane core)`.

The alternative, moving Crossplane's metrics off 8080 so that the order no longer matters, was
considered at review and not taken: the first function to start would then win the bind and serve
its SDK metrics on all interfaces, unauthenticated, where today every function is loopback-only.
The order also fails loudly if the SDK ever changes: an SDK that made the lost bind fatal would
exit before the mTLS readiness gate, which fails the boot, so a function bump cannot pass silently.
The clean long-term fix stays a small upstream patch adding `--metrics-address` to the functions,
carried like `hack/upstream/`.

**Drain.** Shutdown is reverse start
order, so the three providers of item 2 stop first, then the functions before Crossplane, which costs
Crossplane a few failed dials while it is itself stopping. With eight core processes and two
functions the plane has ten components (`COMPONENT_COUNT` = 8 + the functions) and the worst-case
shutdown is 10 x `CONTROL_PLANE_SHUTDOWN_TIMEOUT` = 100 s; the supervisor's Railway warning says `100 is
recommended ... worst case 10 components x CONTROL_PLANE_SHUTDOWN_TIMEOUT 10 s`. The live service's
`RAILWAY_DEPLOYMENT_DRAINING_SECONDS` was set to 100 for the deploy of 2026-12-05 (it was 70 since
2026-11-26, 60 before), and that boot logged no drain warning
([runbook](../getting-started/deploy-to-railway.md)). A clean stop of
the original five core processes took 7 s and a function stops at once; the stop time of the three
new providers is not measured yet.

**Memory.** Every name in `CONTROL_PLANE_FUNCTIONS` gets a 3% `GOMEMLIMIT` share (membership in the list,
not a `function-` prefix, decides what a function is; `CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME>` overrides one
share), which brings the total to 94% with the default two on top of the eight core processes' 88%
(the shares were re-cut for item 2; the table is under [Capacity](#capacity-etcd-quota-snapshots-and-memory)); four functions reach exactly 100% and a
fifth fails the boot, since the shares would promise more than the container has. When the
container's limit is known, a function whose share comes to under 64 MiB gets a boot warning that
names `CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME>` as the knob: a function idles at about 30 MiB RSS (34 MiB each on
the harness run of 2026-11-28; the per-process numbers are in the [2026-11-26
report](../reports/2026-11-26.md) and the [2026-11-28 report](../reports/2026-11-28.md)), and a
limit below twice that leaves its GC collecting continuously. A warning, not a failure: the
function still works, only slower, and the fix is a bigger container.

**Compositions and the namespaced provider.** What a Composition composes in Crossplane 2.x is the
namespaced managed resource (`railway.m.crossplane.io`; its `Project` is served at `v1alpha1`),
whose `providerConfigRef` defaults to `kind: ClusterProviderConfig, name: default`. The supervisor
therefore writes `ClusterProviderConfig/default` (`railway.m.crossplane.io/v1beta1`) beside the
legacy `ProviderConfig/default`, from the same `railway-creds` Secret.

**Adding a function.** Build its binary into the image under `CONTROL_PLANE_BIN_DIR` (the `functions-build`
stage clones a tag, checks that it resolves to the pinned commit and runs `go build`; pin the tag
and the commit in the Dockerfile `ARG`s and the Makefile,
check that its `go.mod` does not require a newer Go than the image's pin, because
`GOTOOLCHAIN=local` refuses to download one, and check that its SDK still treats a failed metrics
bind on :8080 as a no-op, because an SDK that made it fatal would break the start order above), add
the name to `CONTROL_PLANE_FUNCTIONS`, and refer to it from
a Composition by that name. A listed name without an executable fails the boot with the two ways
out named. Keep the count low: each function is a process with a port, a certificate, a GOMEMLIMIT
share and 10 s of worst-case drain, and with the eight core processes at 88% of the memory, four
functions reach exactly 100% and a fifth fails the boot.

The harness proves the whole path through the fixture under `hack/fixtures/functions-spike/` (a
harness fixture, not a product API): the XRD `xspikes.harness.railway.crossplane.io` (kind
`XSpike`, one field, `spec.name`) and two Compositions with the same two-step pipeline (`render`
through function-go-templating, `ready` through function-auto-ready). The default,
`xspike-configmap`, is hermetic: the `CompositionRevision` reaches `ValidPipeline=True`, the XR
`spike` is rendered into a core `v1 ConfigMap` labelled `crossplane.io/composite=spike` whose
`data.name` is the XR's `spec.name`, function-auto-ready marks the XR Ready (no provider involved),
and deleting the XR removes the ConfigMap; nothing leaves the local API server. The second,
`xspike-railway-project`, renders a Railway `Project` and runs only with `VERIFY_LIVE_RAILWAY=1`,
because it creates and deletes a real Railway project; without it, that path is one SKIP line.

## Cloud and target-cluster providers

Phase 3 item 2 (built and proven on the harness 2026-11-28, the [report](../reports/2026-11-28.md)
has the runs; proven live on 2026-12-05, see **What the live run proved** below) adds three providers beside this
repository's own: `crossplane-contrib/provider-upjet-digitalocean` v1.0.2, which creates the DOKS
cluster, and `provider-kubernetes` v1.4.1 and `provider-helm` v1.5.0, which put `Object`s and
`Release`s into the clusters it creates (the `Workload` API, item 3, [below](#the-workload-api)). They are supervised processes
for the same reason the Railway provider and the functions are: a provider is distributed as an
xpkg for the package manager to run as a Deployment, and nothing here can schedule one. Each is
built from source in the image (`providers-build` stage) and by the harness (`build`), as `go
build ./cmd/provider` at the tag's root, with the binary named after the supervisor's component
(`provider-upjet-digitalocean`, `provider-kubernetes`, `provider-helm`), and its CRDs are copied
from `package/crds/` of the same tree.

**Pins.** Each provider is pinned by tag and by commit in the Dockerfile `ARG`s and the Makefile
(`PROVIDER_UPJET_DIGITALOCEAN_VERSION` and `_COMMIT`, `PROVIDER_KUBERNETES_*`, `PROVIDER_HELM_*`),
which the harness reads; the clone is `--depth 1 --branch v<tag>` and the build fails when `HEAD` is
not the pinned commit, as for the functions. The Terraform provider behind the DigitalOcean one is
pinned the same way (`TERRAFORM_PROVIDER_DIGITALOCEAN_SOURCE` `digitalocean/digitalocean`,
`_VERSION` 2.79.0, `_COMMIT`), built from its tag unpatched in a `tfprovider-digitalocean-build`
stage. provider-kubernetes declares `go 1.27.1` and provider-helm `go 1.27.2`, and
`GOTOOLCHAIN=local` refuses to download a toolchain, so the image's `GO_VERSION` moved from 1.26.11
to 1.27.4; everything else in the image compiles with it (this repository at 1.26.7, the functions at
1.26.11, provider-upjet-digitalocean at 1.24.7). Crossplane core and the Railway Terraform provider
still clone by tag alone; that gap stays open.

**One Terraform, one mirror.** provider-upjet-digitalocean is an Upjet provider in Terraform CLI
mode like this one: the same `terraform` 1.5.7 binary, the same CLI config (the mirror's `include
= ["*/*"]` covers both provider namespaces), with `terraform-provider-digitalocean` 2.79.0 placed
in the same filesystem mirror under `digitalocean/digitalocean`, so `terraform init` resolves it
offline. Each Upjet provider gets its own plugin cache and `TMPDIR` (`tf-digitalocean/`,
`cache/tf-plugins-digitalocean/` under `CONTROL_PLANE_HOME`), so their terraform processes never share a
workspace tree. The provider takes its `--terraform-version`, `--terraform-provider-source` and
`--terraform-provider-version` from the `TERRAFORM_*` variables the supervisor sets for it, its
metrics are moved from the default `:8080` (all interfaces, and Crossplane's port) to
`127.0.0.1:CONTROL_PLANE_PROVIDER_DIGITALOCEAN_METRICS_PORT` (8091; the harness uses 18091; extra flags go in
`CONTROL_PLANE_PROVIDER_DIGITALOCEAN_ARGS`), and `--certs-dir=""` keeps its webhook server from being
constructed (`start_provider_digitalocean`, step 8). The harness proves the mirror twice: `terraform
mirror holds terraform-provider-digitalocean v2.79.0 (digitalocean/digitalocean)` and `terraform
resolves the digitalocean/digitalocean mirror (offline install)`.

**CRDs at boot.** Step 4 applies `CONTROL_PLANE_CRD_DIRS`, now four colon-separated directories (image
defaults `crds/railway`, `crds/digitalocean`, `crds/kubernetes`, `crds/helm` under `CONTROL_PLANE_HOME`; each
is required, a missing one fails the boot naming the variable), with server-side apply because
several of the CRDs are too large for the last-applied-configuration annotation. On this tree the
boot applies 201 CRDs, 180 of them provider CRDs (23 Railway, 141 DigitalOcean, 9
provider-kubernetes, 7 provider-helm), and the step is why the harness boot went from about 22 s to
70 s on the first run of 2026-11-28 (59 s on the fix-round run the same day). With webhooks off
(`CONTROL_PLANE_ENABLE_WEBHOOKS=false`, the default) the `spec.conversion` stanza is removed from each CRD on
the way to `kubectl` (the files on disk are untouched; `awk` drops the lines from the two-space
`conversion:` key to the next key): provider-kubernetes ships `objects.kubernetes.crossplane.io`
with `conversion: {strategy: Webhook, webhook: {clientConfig: {service: {path: /convert}}}}`, and a
CRD applied with that stanza would route every conversion of the kind to a Service nothing backs, so
the API server would refuse the request. Stripping it leaves Kubernetes's default `None` strategy,
under which the API server serves every version of the kind from the stored object without
converting any field. For `Object` that means the older `v1alpha1` version is served unconverted
and is unsupported on this plane: use the storage version. The strip itself is not taken on trust:
after applying, the supervisor reads back from the API server the conversion strategy of every CRD
in the provider groups (`railway`, `digitalocean`, `.kubernetes` and `.helm`, each in its legacy and
its `.m.` form; Crossplane's own groups are not matched) and fails the boot, naming the CRD, if any
still reads `spec.conversion.strategy: Webhook` (`assert_no_conversion_webhooks`; the earlier
file-count log line was only a count of what went in). The boot log then says `conversion strategy
checked on 180 provider CRD(s): none routes conversions to a webhook`; with `CONTROL_PLANE_ENABLE_WEBHOOKS=true`
the files go in as shipped and nothing is asserted. The harness checks the count per group against
`package/crds/` of each pinned clone (`all <n> digitalocean.crossplane.io CRDs present
(provider-upjet-digitalocean package/crds)` and the `.m.` twin, for each of the three providers) and
the result of the strip: `objects.kubernetes.crossplane.io CRD has no webhook conversion (stanza
stripped by the supervisor; strategy None or empty)`. Crossplane's own CRDs go through `crossplane
core init` and are not touched.

**Step 11, the plane's own API.** Last of the components, once every provider is up, the supervisor applies,
with server-side apply so a reboot re-asserts the same objects, every file under
`CONTROL_PLANE_COMPOSITIONS_DIR` (default `${CONTROL_PLANE_HOME}/compositions`, filled in the image from the repository's
`cluster/compositions/`; the harness points it at the checkout; set empty, the step is skipped and
the boot log says so), then waits up to 120 s for each applied `CompositeResourceDefinition` to be
`Established`. The step was 6b, before the providers and fatal, until the Phase 3 item 2 review: a
product-API typo must not take the plane down, and nothing in the directory is needed by a provider,
so every failure in the step (a missing directory, a rejected apply, an XRD not Established in time)
is now a `WARNING` in the log that names the fix, and the `control plane UP` banner reads
`compositions: WARNING: not applied (see log)` instead of `compositions: applied`; the harness's XRD
`Established` and `ValidPipeline` checks catch a regression. The functions are registered by then,
so every pipeline step already resolves to a FunctionRevision with the composition capability.
Today the directory holds two product APIs and one plain CRD, five objects in all: two XRDs, two
Compositions and the `RailwayPublishTarget` CRD. The first is `cluster/compositions/kubernetescluster/`, whose
[`README.md`](../../cluster/compositions/kubernetescluster/README.md) is the contract (every field,
default and status): the XRD `kubernetesclusters.platform.railway.crossplane.io` (kind
`KubernetesCluster`, `apiextensions.crossplane.io/v2`, namespaced, used directly with no claim,
version `v1alpha1`, `defaultCompositionRef` `kubernetescluster-digitalocean`) and that Composition,
whose `render` step (function-go-templating) emits one
`kubernetes.digitalocean.m.crossplane.io/v1alpha1 Cluster` with `destroyAllAssociatedResources:
true` and `writeConnectionSecretToRef.name` set to the XR's `spec.connectionSecretName`, since
2026-11-29 the two per-cluster `ProviderConfig`s for the `Workload` API (next section), plus a
status document (`kubeconfigSecretName`, `providerConfig`, `clusterId`, `endpoint`, and `version`,
the observed version, empty until the cloud reports one), and whose
`ready` step is function-auto-ready. The XRD also declares printer columns for `kubectl get`; they
are listed under
[KubernetesCluster, kubectl columns](../platform/kubernetescluster.md#kubectl-columns). The namespaced group (`kubernetes.digitalocean.m.crossplane.io`)
is what a Composition composes in Crossplane 2.x, as for the Railway `Project`. The second is
`cluster/compositions/workload/`, [The Workload API](#the-workload-api). For usage rather than
design, read [KubernetesCluster](../platform/kubernetescluster.md).

**Where the kubeconfig lands.** In one Secret, written by the DigitalOcean provider: the Cluster's
`writeConnectionSecretToRef` names `spec.connectionSecretName` (default `<name>-kubeconfig`) in the
XR's namespace, and the provider writes the Cluster's connection details there (Terraform's
`kube_config` is a sensitive attribute, so Upjet keeps it out of `status.atProvider`; the key names,
in Upjet's `attribute.<path>` form, were read off the live run of 2026-12-05:
`attribute.kube_config.0.{client_certificate,client_key,cluster_ca_certificate,expires_at,host,raw_config,token}`). The Composition reports the
name in `status.kubeconfigSecretName` from the first reconcile, and that Secret is what the two
per-cluster `ProviderConfig`s the Composition writes for the `Workload` API read (next section). The
composite publishes no connection Secret of its own: a
Crossplane 2.x namespaced XR has none (in Crossplane 2.2.1
`internal/controller/apiextensions/definition/reconciler.go` wires the publisher for legacy XRDs
only), so `spec.crossplane.writeConnectionSecretToRef` is accepted on a `KubernetesCluster` but
dead. The first draft composed a second Secret, `<name>-cluster-kubeconfig` plus a copy, and the
review removed it: a composed copy emitted `data: {}` on every pass in which the details were absent
and its key names were unverified. The name is constrained at the API server: a DNS-1123 name
(lower-case alphanumerics and hyphens, `pattern` `^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`, at most 253
characters) and a CEL rule on the XRD's `spec` that refuses
`digitalocean-creds` and `railway-creds`, the provider credentials Secrets, with
`connectionSecretName must not name a provider credentials Secret`, so a `KubernetesCluster` in
`crossplane-system` cannot overwrite them with a kubeconfig. The Secret is cluster-admin on the DOKS
cluster: whoever can read Secrets in the XR's namespace holds it, so `KubernetesCluster` objects
belong in a namespace platform admins own, never `crossplane-system`.

**Credentials.** `DIGITALOCEAN_TOKEN` takes the B4 path of `RAILWAY_TOKEN` (see **The provider
tokens** above): read and removed from the environment before anything starts, character-checked
without echoing, written as the `digitalocean-creds` Secret (key `credentials`, JSON `{"token":"..."}`,
which is the provider's credentials shape) with `ProviderConfig/default`
(`digitalocean.crossplane.io/v1beta1`) and `ClusterProviderConfig/default`
(`digitalocean.m.crossplane.io/v1beta1`) pointing at it, step 8, just before the provider starts. A
boot without the token warns and the provider starts anyway; every reconcile then fails until a
ProviderConfig with valid credentials exists.

**provider-kubernetes** (step 9) runs with its metrics and health probe on loopback
(`CONTROL_PLANE_PROVIDER_KUBERNETES_METRICS_PORT` 8092, `CONTROL_PLANE_PROVIDER_KUBERNETES_HEALTH_PORT` 8093; harness 18092
and 18093), `--certs-dir=""`, which its `main.go` documents as the way to run without the conversion
webhook out of cluster, `--no-enable-watches` and `--sanitize-secrets`: since v1.4.0 the provider
keeps an informer per `Object` in the target cluster by default, which this plane does not need and
cannot afford in memory, and `--sanitize-secrets` redacts a managed Secret's `data` from the
Object's `status.atProvider.manifest`, so a copied Secret is not repeated in Object status. The
flag covers status only: an Object that copies a Secret holds the copied values in its spec, and
so in the plane's etcd, encrypted ([The Workload API](#the-workload-api)). At startup it lists
its `ProviderConfig`s to size its client cache and exits if that takes over 300 s, which is why
it starts after the CRDs are established. The supervisor gates on `/healthz`, `/readyz` and the
`object` controller's workers in the metrics.

**provider-helm** (step 10) has the same loopback metrics and health ports (8094 and 8095; harness
18094 and 18095) and two things the others do not. It has no `--certs-dir` flag: its `main.go`
registers the `Release` conversion webhook and a `webhook` readyz check unconditionally, so
controller-runtime starts the webhook server and fails without `tls.crt` and `tls.key` in
`TLS_SERVER_CERTS_DIR`. The supervisor therefore mints it a serving certificate every boot from the
cluster CA with EKU `serverAuth` only (the API server demands `clientAuth` of a client certificate, so
it authenticates nothing), under the ephemeral `run/tls/provider-helm/`, and the webhook server binds
`CONTROL_PLANE_PROVIDER_HELM_WEBHOOK_PORT` (9444 in the image, 19444 on the harness; kept off Crossplane's 9443)
on all interfaces, because the provider exposes no host option. Nothing routes to it: the conversion
stanza is stripped from the CRDs and no Service points at it. That is a recorded limit, listed as
`webhook :9444 (unused)` in the `control plane UP` banner, and the fix is an upstream `--certs-dir`
flag like the one provider-kubernetes has (added there in its #532). The harness pins it from both sides: `provider-helm
listens on loopback except its conversion webhook on port <port>, its only all-interfaces bind (known
limit of provider-helm v1.5.0: no flag turns the webhook off; nothing routes to it)`, while
`provider-upjet-digitalocean` and `provider-kubernetes` each must pass `<name> listens on loopback
only`. And it creates a literal `/tmp/content-cache` (and `/tmp/ca-bundles`) at startup, which
`TMPDIR` does not move, so the supervisor fails the boot with the fix named when `/tmp` is not
writable; `HOME` is `CONTROL_PLANE_HOME` so helm's own cache and config land under the state the plane owns. Its
`/readyz` includes the webhook server's `StartedChecker`, so passing it also proves the certificate
was accepted.

**What the harness proves** (`hack/native-cluster.sh verify`, 113 PASS, 0 FAIL, 2 SKIP on both
runs of 2026-11-28 with the fake tokens; the [2026-11-28 report](../reports/2026-11-28.md) has the
numbers): each of the three processes runs from `$BIN` with its controllers in its metrics on
loopback and, where it has one, its `/readyz`; the mirror and CRD checks above; the
`DIGITALOCEAN_TOKEN` checks, which mirror the Railway ones; the GOMEMLIMIT table below; and
`kubernetescluster_probe`, a hermetic round trip through the fixture
`hack/fixtures/kubernetescluster/` whose mechanics, fake-token expectation and finalizer cleanup are
in its [`README.md`](../../hack/fixtures/kubernetescluster/README.md). In short: the XRD
`Established`, the CompositionRevision at `ValidPipeline=True`, the XR rendered into a `Cluster`
with `writeConnectionSecretToRef` `probe-kubeconfig`, `XR probe publishes
status.kubeconfigSecretName probe-kubeconfig (set by the Composition from spec.connectionSecretName)`,
then `Cluster of XR probe reaches Synced=False with a non-empty message that is not a Terraform init
or mirror failure (the DigitalOcean API refused the fake token)`, which is the proof that the whole
chain (Composition, functions, provider, Terraform, mirror, API) ran, and teardown with no
`probe-kubeconfig` Secret left (with the fake token the provider never writes one). `Ready=True` is
never expected, and the probe is not meant for a plane that holds a real token, where it would create
a billable cluster.

**What the live run proved** (2026-12-05, the plane on Railway deployed from `main` `5d26702`; the
[2026-12-05 report](../reports/2026-12-05.md) has the times). One `KubernetesCluster` (`sfo3`,
`s-1vcpu-2gb`, one node, default version) and its composed Cluster were Ready about 7 minutes after
DigitalOcean accepted the create, the node on Kubernetes v1.37.2 (slug `1.37.2-do.0`).
`status.clusterId`, `status.endpoint`, `status.kubeconfigSecretName` and `status.providerConfig`
were set. The Secret held the seven keys named above, a kubeconfig from `raw_config` listed the
node, and `expires_at` was 7 days out. `Object`s and a `Release` went through both per-cluster
`ProviderConfig`s. Deleting the `KubernetesCluster` removed the composed Cluster, the Secret and
both ProviderConfigs within 11 s, and the cluster's API endpoint stopped answering.

**The version field, and the bug the live run found.** Rendering `forProvider.version: latest` for
good made the provider ask DigitalOcean for an upgrade to `latest` on every reconcile once the
cluster existed, and DigitalOcean refused each call. The design decision, from PR #28 (merged as
`9153a8d`): the field stays under `forProvider`, and when `spec.version` is unset
or `latest` the template renders the composed Cluster's observed `status.atProvider.version` as
soon as there is one, and `latest` only until then; any other slug is rendered as given.
`initProvider` is not used, because it was tried on the live cluster and the provider's refresh
then failed. The fix was applied to the live plane by hand and seen working on the running
cluster. It reached the Railway image with the deploy of `main` `9153a8d` on 2026-12-05
(deployment `b90be3d3`), and the Composition the plane loaded from the image was read back with
it. The contract is in
[The version field](../../cluster/compositions/kubernetescluster/README.md#the-version-field) of
the Composition README, the full account in the [2026-12-05 report](../reports/2026-12-05.md).

A create from scratch with that template was run on 2026-12-06 from deployment `21e070ea`: the
version resolved to `1.37.2-do.0`, and no upgrade loop was observed in the about 20 minutes the
cluster existed
([2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)).

Still to prove live: an explicit version slug, the
refresh of the 7-day credentials, and, from DigitalOcean's side, that a delete leaves no load
balancer or volume behind (the plane's token has no scope to list them).

## The Workload API

Phase 3 item 3 (built and proven on the harness 2026-11-29, the [report](../reports/2026-11-29.md)
has the runs; the `helm` and `hermes` presets proven live on 2026-12-05, see **What the live run
proved** at the end of this section) and item 4, publishing its endpoint to Railway (PR #26, merged
2026-12-04 as `507cf02`, harness-proven only; the [2026-12-04 report](../reports/2026-12-04.md) has
the runs). For usage rather than design, read [Workload](../platform/workload.md) and
[Publish an endpoint to Railway](../platform/publish-to-railway.md).
`Workload` is what a user applies to run something inside a cluster
the plane provisioned: the XRD `workloads.platform.railway.crossplane.io` (kind `Workload`,
`apiextensions.crossplane.io/v2`, namespaced, used directly, version `v1alpha1`) and one Composition,
`workload-presets`, under `cluster/compositions/workload/`, whose
[`README.md`](../../cluster/compositions/workload/README.md) is the contract (every field, default,
status field and what each preset renders); this section is the design only.

**How a Workload reaches its cluster.** Every composed resource carries `providerConfigRef: {kind:
ProviderConfig, name: <spec.clusterRef.name>}`, a namespaced `ProviderConfig` of
`kubernetes.m.crossplane.io` and of `helm.m.crossplane.io` in the XR's namespace, never the
`ClusterProviderConfig/default` the two CRDs default to (the plane writes none for these providers).
The `KubernetesCluster` Composition composes both, named after the cluster, with `credentials.source:
Secret` pointing at the provider-written kubeconfig Secret above at key
`attribute.kube_config.0.raw_config`, Upjet's flattening of the sensitive Terraform attribute
`kube_config[0].raw_config`; the key was confirmed on the live cluster of 2026-12-05, where both
ProviderConfigs worked. The cluster
reports the name in `status.providerConfig`, so `clusterRef.name` is the `KubernetesCluster`'s name
and a `Workload` sits in the cluster's namespace. Neither ProviderConfig kind has a `Ready` condition
and function-auto-ready v0.7.4 has no health check for them, so a composed ProviderConfig would stay
`Unspecified` and hold the `KubernetesCluster` at `Ready=False` forever; the template therefore marks
both with `gotemplating.fn.crossplane.io/ready: "True"` (a ProviderConfig is ready when it exists),
argued from the function-auto-ready v0.7.4 and Crossplane 2.2.1 sources; on 2026-12-05 the live
composite, with both ProviderConfigs composed, reached Ready.

**Four presets, one Composition.** `spec.preset` selects a branch of one inline Go template. The
XRD's CEL rules are in
[`xrd.yaml`](../../cluster/compositions/workload/xrd.yaml), which is where to count them. Of
those on `spec`, eight require exactly the block of the same name (`hermes`, `openclaw`, `helm`
or `manifests`),
`apiVersion` and `kind` on every manifest item, `allowClusterScoped` for a cluster-scoped kind,
`url` or `repository` plus `name` for a chart, and `version` on a chart; the ninth allows
`publish` only with the `hermes` preset and its `host` and `tlsSecretName`; the tenth and the
eleventh allow `openclaw.host` only with `openclaw.tlsSecretName` and only with
`openclaw.trustedProxies`. The rules of the context bundle are described with it, below. Two sit
on `spec.openclaw` and keep `host` and `trustedProxies` as they were at creation. Two of the three
at the schema root and the one on `spec.publish.railway.variableName` belong to publishing, below;
the third at the root is the context bundle's. The rules of the sign-in proxy (`spec.access`, on a
branch since 2026-12-29) are described with it, below. A new preset is a new branch and a new
schema block, and the XR needs no selector.
`manifests` renders a Namespace `Object` plus one `Object` per item with the item's
`metadata.namespace` overwritten by `targetNamespace`; `helm` a Namespace `Object` plus one
provider-helm `Release`; `hermes` the Objects for a Namespace, a Secret, a PersistentVolumeClaim, a
Deployment of `nousresearch/hermes-agent:v0.23.4` running `gateway run` with
`API_SERVER_ENABLED=true`, `API_SERVER_HOST=0.0.0.0`, `API_SERVER_PORT=8642` and
`HERMES_HOME=/opt/data`, a TCP readiness probe on 8642, requests equal to limits (2 CPU, 4Gi; the
CPU limit alone can be raised with `resources.cpuLimit`) and readiness `DeriveFromCelQuery` on
the Deployment's `Available` condition
(`object.?status.?conditions.orValue([]).exists(c, c.type == 'Available' && c.status == 'True')`), a
Service on 8642 and, when `host` is set, an Ingress, with `spec.tls` only when
`spec.hermes.tlsSecretName` is set. `status.endpoint` is `https://<host>` with a TLS Secret,
`http://<host>` with `host` alone (the earlier `https://` claim for an untls'd Ingress was wrong),
and `http://<name>.<targetNamespace>.svc:8642` without a host. The Deployment is hardened for PSA
`baseline` with `automountServiceAccountToken: false`, pod `seccompProfile: RuntimeDefault`, and
container `allowPrivilegeEscalation: false`, `capabilities` with `drop: [ALL]` and `add: [CHOWN,
SETUID, SETGID, DAC_OVERRIDE, FOWNER]`, and `seccompProfile: RuntimeDefault`. The five added
capabilities are a design decision from the live run of 2026-12-05, from PR #28 (merged as `9153a8d`
and deployed that day): the image starts as root and drops to the user `hermes`, uid 10000, so with
`drop: [ALL]` alone, as first built, the pod crash-looped, and the hardening was kept with five
capabilities added back rather than dropped. The five are the smallest set tried that worked, not a
proven minimum. `runAsNonRoot` cannot be set with this image, and `readOnlyRootFilesystem` is
untested and not set ([The hermes container's
capabilities](../../cluster/compositions/workload/README.md#the-hermes-containers-capabilities) in
the Composition README has the contract, the [2026-12-05 report](../reports/2026-12-05.md) the
account of the run). Status carries `targetNamespace`, `providerConfig`, `endpoint`
and `objects` from the first reconcile.

**How a Secret is copied, and where the copy rests.** The template writes no secret value and the `Workload` holds only a reference. The `secret`
Object is rendered without `data`; its `spec.references[]` carries a `patchesFrom` on the Secret
that `spec.hermes.secretRef` names in the XR's namespace (`fieldPath: data`,
`toFieldPath: data`). provider-kubernetes reads that
Secret on every reconcile and sets the manifest's `data` from it before it applies the Secret to
the target cluster. It writes the result into the Object itself: once reconciled, the Object on
the plane holds the copied values, base64, in its own `spec.forProvider.manifest.data` (seen on
the harness). An Object that copies a Secret is therefore handled as that Secret. This holds for
the env Secret of the `hermes` and of the `openclaw` preset, the only Secrets the Composition
copies, since the `Workload` API first shipped. The context bundle below copies none. Three
things bound who sees the copy:

- **Its status does not repeat it.** provider-kubernetes runs with `--sanitize-secrets` here,
  which redacts a managed Secret's `data` from the Object's `status.atProvider.manifest`. The
  flag covers status only, not the spec.
- **It is encrypted at rest.** The Object is stored in etcd under the encryption key, like every
  resource type ([Encryption at rest](#secrets-audit-and-credential-lifetimes)).
- **Reading it takes the right to read Objects.** That is `get` or `list` on
  `objects.kubernetes.m.crossplane.io` in the namespace. The admin kubeconfig has it; the applier
  and the dashboard's read-only identity do not ([The one door](#the-one-door)).

The source Secret carries a finalizer while the Object exists
([Tenancy and ordering](../../cluster/compositions/workload/README.md#tenancy-and-ordering) in
the Composition README has the contract).

**The hermes context bundle** (`spec.hermes.contextBundle`, optional; its status is on the
[roadmap](../roadmap.md)). With the block set, the Hermes Deployment gets one init container,
`context-bundle`, which fetches the agent's identity files over HTTPS before the agent starts. It
authenticates with the pod's own identity, so the plane holds no credential for the bundle. A
hermes `Workload` without the block renders as before. The fetch is an init container because the
files have to be on the data volume before the agent starts and the token must not reach the
agent; it runs the agent's image, so the preset has no second image pin.

The identity is a short-lived ServiceAccount token that the target cluster signs and the bundle's
server verifies with that cluster's public keys; the contract, with the server's checklist, is in
[The hermes context bundle](../../cluster/compositions/workload/README.md#the-hermes-context-bundle)
of the Composition README, the steps, the refusals at admission and the caveats under
[The context bundle](../platform/workload.md#the-context-bundle) on the Workload page. On the one
DOKS cluster checked (2026-12-17) the endpoints that publish the keys answered 403 without a
credential, so the keys are registered with the server beforehand. That cluster used the
Kubernetes default issuer, `https://kubernetes.default.svc.cluster.local`, which every cluster
that keeps the default shares, so a server tells clusters apart by the key that verified the
token.

**Why the pod's identity, and not something else** (decided by the owner on 2026-12-17, replacing
the token Secret that PR #51 had shipped on 2026-12-16 and nobody had used yet):

| Option | Why not |
|--------|---------|
| A long-lived token copied from a Secret (PR #51) | It rested in three places, the plane's Secret, the Object that copied it and the cluster's Secret, and worked for anyone who read one of them until it was replaced by hand. |
| A one-time enrolment code | Whoever uses the code first gets in, the exchange leaves a permanent secret on the agent's disk, and the server has to track which codes were used. |
| Tokens signed by the plane | One signing key whose leak exposes every agent on every cluster. |
| SPIRE or Vault | A further service to run and secure, too much at this size. |

The init container runs as root, the image's default user, with
`allowPrivilegeEscalation: false`, the `RuntimeDefault` seccomp profile and `ALL` capabilities
dropped but two, both allowed by Pod Security `baseline`. `DAC_OVERRIDE`: the data volume's top
directory is root-owned on a fresh volume and owned by `hermes` (uid 10000) after the first
boot, so root needs it to write into a used volume. `CHOWN`: it gives the files to 10000:10000,
which the image's entrypoint does not do for them. The Deployment Object gets a `dependsOn` on
the `serviceaccount` Object, which orders deletion, not creation: the ServiceAccount's Object is
removed after the Deployment. A successful fetch records the SHA-256 of the bundle URL in its marker,
never the URL itself, so a failed fetch keeps the files on the volume, and lets the agent start,
only when they came from the same URL; after a change of `url` a failed first fetch keeps
nothing and the pod waits. An HTTP 403 is the exception: it is a refusal, and the agent does not
start even on files from the same URL. The refusal is remembered for the life of the pod, in an
`emptyDir` that only the init container mounts, so a later failure of another kind in the same
pod does not start the agent either; a new pod remembers nothing, and after a refusal an outage
keeps the agent down until a fetch succeeds or the pod is replaced. What that means for a running
agent (the agent is down while the pod waits, how long a failing start takes, what reverting
`url` does) is under [The context bundle](../platform/workload.md#the-context-bundle) on the
Workload page.

The fetch rules, the timeouts and the init container's rights in full are in the same section of
the Composition README. The harness checks are under check 3, "With a context bundle", of
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md). The live check of
the identity and the change from the token Secret are in the
[2026-12-17 report](../reports/2026-12-17.md); the earlier runs of the fetch script, with the
token Secret, in the [2026-12-14](../reports/2026-12-14.md#session-4-2026-12-14-the-hermes-context-bundle)
and [2026-12-15](../reports/2026-12-15.md#session-1-2026-12-15-the-review-and-fix-round-of-pr-51)
reports.

**The sign-in proxy** (`spec.access`, optional, `hermes` only; built on a branch on 2026-12-29,
not merged, not deployed, harness-proven only; its status is on the [roadmap](../roadmap.md)).
With the block set, a browser reaches the Hermes Webapp at `https://<access.host>` after an OpenID
Connect sign-in. The design points, one clause each:

- **An off-the-shelf proxy, no code of the plane's.** oauth2-proxy v7.15.6 runs as a second
  container in the agent's pod; the block names an issuer and a client, not a product.
- **In the pod, not beside it**, so that Hermes can serve the Webapp on loopback and, for the
  Webapp, only the proxy's port is reachable. The agent's API port 8642 is reachable as before.
- **The plane stores no secret for it.** The token that Hermes accepts and the proxy's cookie
  secret are generated in the pod at every start, so a restart signs everyone out.
- **Two init containers, so that the container that runs Hermes's own command never has the
  secrets mounted.** `access-setup` writes the Webapp settings and has only the data volume,
  which the agent can write. `access-secrets` runs after it, writes the token and the cookie
  secret, and has only the two secret volumes.
- **A public client with PKCE and no client secret**, so no secret of the issuer is in the
  cluster. A confidential client is not supported yet.
- **Who is let in has to be said.** One required claim with a string value, or
  `oidc.allowAnyAccount: true`; a block with neither, or with both, is refused.
- **The proxy image is pinned to an exact tag, in the Composition.** `proxyImage` has no stored
  default, so a bump reaches every Workload that does not set the field. Running without a
  client secret is a workaround its maintainers do not support, so the sign-in probe is run
  again before the tag changes.
- **Rules at admission.** Three on `spec` (the block only with `hermes`, its `port` 9120, its
  `host` different from `hermes.host`), one on the scopes, two on `oidc` (who is let in), two on
  `session` (`refreshInterval` above zero and shorter than `maxLifetime`) and those on each
  public path (exact paths only, nothing under `/api/` or `/oauth2/`). The literal rules are in
  [`xrd.yaml`](../../cluster/compositions/workload/xrd.yaml).

It adds two composed Objects, `<name>-accessconfig` (a ConfigMap) and `<name>-accessingress` (a
second Ingress), and reports
`status.access.url` and the condition `AccessConfigured`, which say what was rendered and not
that a sign-in works. The contract is in
[Access through a sign-in proxy](../../cluster/compositions/workload/README.md#access-through-a-sign-in-proxy)
of the Composition README; the use, the limits and what is proven are under
[The sign-in proxy](../platform/workload.md#the-sign-in-proxy) on the Workload page.

**The `openclaw` preset** (decided by the user on 2026-12-05; PR #30, merged on 2026-12-06 as
`6260da7` and deployed to Railway the same day, deployment `a654c8c5`; proven live on DOKS on
2026-12-05 on the branch build (start-up, endpoint, Control UI page; no model call)).
[OpenClaw](https://github.com/openclaw/openclaw) is a self-hosted AI agent gateway. The branch
follows the Kubernetes manifests OpenClaw publishes
([docs.openclaw.ai/install/kubernetes](https://docs.openclaw.ai/install/kubernetes)) and renders
the same kinds as `hermes` plus a ConfigMap: Objects for a Namespace, a Secret copied from
`spec.openclaw.secretRef` by the same mechanism, a ConfigMap that seeds `openclaw.json`, a
PersistentVolumeClaim (default 10Gi) whose `home` directory is mounted at `/home/node/.openclaw`,
a Deployment of
`ghcr.io/openclaw/openclaw:2026.11.10-slim` with one replica, strategy `Recreate` and an init
container, a Service on 18789 and, when `host` is set, an Ingress with TLS. `status.endpoint` is
`https://<host>` with a host and `http://<name>.<targetNamespace>.svc:18789` without one. It is a
preset of its own, not a generalised `hermes`, because the two pods share little beyond their
kinds; the argument is under Decided in
[Session 4 of the 2026-12-05 report](../reports/2026-12-05.md#session-4-2026-12-05-duplicate-test-and-the-openclaw-preset).
The design points, one clause each. The design is owned by
[The openclaw preset](../../cluster/compositions/workload/README.md#the-openclaw-preset) of the
Composition README, the user guidance by the [Workload](../platform/workload.md#openclaw) page:

- **TLS is required with `host`**, by a CEL rule, so that the gateway token and the Control UI
  never travel over plain HTTP.
- **`host` is fixed at creation**, by a transition rule, because the allowed origin is seeded to
  the state volume on first boot only. The rule holds while the preset stays `openclaw`; whether
  `spec.preset` should be immutable is open ([roadmap](../roadmap.md)).
- **Trusted proxies are required with `host` and fixed at creation** (from the live run of
  2026-12-05), as a field the user fills and not a broad default; catch-all ranges are refused.
- **The state directory is a `home` child of the volume** (from the same run), because the
  Gateway refuses a group-writable volume root.
- **Both containers are hardened**: the init container gets the Gateway's restrictions, which
  goes beyond OpenClaw's manifest
  ([The openclaw container's security
  context](../../cluster/compositions/workload/README.md#the-openclaw-containers-security-context)).
- **Other deliberate differences from OpenClaw's manifest** (the `lan` bind, the credentials
  from the Workload's Secret, a newer image pin) are listed in the Composition README.

**Sizing and publishing.** The default requests are OpenClaw's own and did not fit one
`s-1vcpu-2gb` node on the live run; whether to raise the default memory request is open (see
"Sizing" on the [Workload](../platform/workload.md#openclaw) page). `spec.publish` stays
`hermes`-only: an openclaw Workload that sets it is refused at admission, and extending it is a
possible follow-up, not decided.

**Publishing the endpoint to Railway** (Phase 3 item 4; PR #26, redesigned in its fix round and
merged on 2026-12-04; harness-proven only). The optional `spec.publish.railway` writes the `hermes`
endpoint to an existing Railway service as a `Variable` of this provider, so the application reads
the URL from its own environment. This is the design in brief; the operator semantics are in the
two READMEs linked below.

- **The target object.** The Workload carries no Railway ID. `targetRef.name` names a
  `RailwayPublishTarget`, a plain cluster-scoped CRD the operator of the plane owns, in the pattern
  of `StorageClass` and `IngressClass`. It holds the service and environment IDs, the exact
  variable names that may be written there and the namespaces whose Workloads may use it. The
  template reads it through an `ExtraResources` document of function-go-templating v0.13.3, so no
  further function is supervised.
- **The checks.** The variable is written only when the target exists, lists the Workload's
  namespace and the variable name, and the composed Ingress Object is `Ready=True`. The value is
  `https://<spec.hermes.host>`, computed from the spec in the same pass and never read back from
  `status.endpoint`. Name rules on the XRD and on the target are defence in depth beside the
  allowlist.
- **Naming and one writer.** Two resources are composed, a Secret holding the URL and the
  `Variable`, both named `railway-publish-<target>-<variable>-<hash>`, the hash being the first 8
  hex characters of the sha256 of `<target>/<VARIABLE>`. Named from the target and the variable,
  not from the Workload, they admit one writer per variable inside a namespace: a second Workload
  renders the same names and stays `Synced=False`. Across namespaces only the operator's list
  prevents two writers.
- **Verdicts.** Every outcome is one line in `status.publish` and the message of a `Published`
  condition. The composite's `Ready` does not reflect a refusal, so `Published` is the condition
  to read.
- **Freeze.** A revoked grant does not delete a `Variable` that was published earlier: it is kept
  unchanged and `Published` is `False` with reason `Retained` (reason `Pending` when the pair is
  kept only because the verdict is pending). The frozen Secret is restored from
  `status.publishedValue`, the URL last published, and not from the Secret in the namespace, so a
  hand edit of that Secret does not reach Railway.
- **Deletion.** Removing `spec.publish` or deleting the Workload, which is the Workload's author's
  path and stays open after a revoke, deletes the pair; the variable is removed from the Railway
  service and the service redeploys.

The [workload README](../../cluster/compositions/workload/README.md#publishing-the-endpoint-to-railway)
has the contract and [every verdict](../../cluster/compositions/workload/README.md#verdicts); the
[target's README](../../cluster/compositions/railwaypublishtarget/README.md#what-listing-a-name-means)
says what listing a name means for the operator (takeover by upsert, a redeploy on every write,
what the allowlist does not cover); [Terraform concepts and how they map
here](terraform-concepts.md) has the reasoning, the harness spikes and the decisions.

**Guardrails.** The custom presets apply arbitrary manifests with the cluster-admin kubeconfig, so
the namespace is the Composition's (a manifest's own is overwritten), the CEL deny list refuses the
eleven built-in cluster-scoped kinds and `List` unless `allowClusterScoped` is set, and the template
calls sprig's `fail` on a `hostPath` volume, a privileged container or init container, or
`hostNetwork`, `hostPID` or `hostIPC`, which makes function-go-templating return a fatal result:
nothing is composed, nothing applied, and the XR's `Synced` condition names the item. The `fail` is
a convenience, an early and readable error for the patterns it can see; what the target cluster
enforces is Pod Security Admission. Every composed target Namespace carries
`pod-security.kubernetes.io/enforce: baseline` and `enforce-version: latest`, so the target
cluster's API server refuses privileged containers, `hostPath` volumes, host namespaces, `hostPort`
and dangerous capabilities on every Pod created in it, whoever creates the Pod (a `manifests` item,
a chart's workload, a controller), and a workload that needs more than `baseline` must bring its own
namespace. The `helm` preset is admin-equivalent on the target cluster, since a chart can create
cluster-scoped objects and privileged workloads in namespaces of its own, so `create workloads`
belongs to the cluster's operators, never to tenants; `helm.chart.version` is required by a CEL rule
so the installed chart is what was reviewed. A reduced-RBAC kubeconfig per workload is a follow-up,
not built; today every Workload runs with the cluster's admin credentials.

The namespace is also the tenancy boundary: `create workloads` in it is, in effect, read of its
Secrets and admin on every cluster whose ProviderConfigs live there, so keep one Workload per target
namespace and delete Workloads before their `KubernetesCluster` ([the workload
README](../../cluster/compositions/workload/README.md#tenancy-and-ordering)).

**What the harness proves, and the `local` trick.** Any ProviderConfig of the referenced name works,
so `hack/native-cluster.sh verify` (`workload_probe`, fixtures and mechanics in
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md)) writes a harness-only
`ProviderConfig/local` in both groups whose credentials are a Secret holding the plane's own internal
kubeconfig, handed over by file path, and applies Workloads with `clusterRef.name: local`: their
Objects land on the plane's own API server, and the whole chain (XRD, Composition, functions,
provider-kubernetes, provider-helm wiring) is proven with no cloud. `source: Secret` rather than
`InjectedIdentity` because the latter is `rest.InClusterConfig()`, in-cluster service-account
credentials a supervised process does not have. Harness only: that Secret is the plane's admin
identity. On the reboot after the review round, 2026-11-29, `verify` reported 138 PASS, 0 FAIL,
3 SKIP and the plane reached `control plane UP` 86 s after its first supervisor line. The
`manifests` preset runs end to end through provider-kubernetes onto the plane, the `hermes` preset's
six Objects are applied, the env Secret is copied by provider-kubernetes `references` (`keys match,
values never printed`), the namespace carries the PSA
`baseline` label and the Deployment runs without a ServiceAccount token, the CEL rules and the
template's `fail` refuse their cases, the `helm` Release renders with its pinned chart, and teardown
removes Objects, Releases and target namespaces; the [2026-11-29 report](../reports/2026-11-29.md)
has every check by its text. Two limits to be plain about: no Pod ever runs on the plane, so the
hermes Deployment never becomes
available, its Object stays `Ready=False` and the `probe-hermes` Workload never reaches Ready (as
expected, and asserted); and the probe proves the wiring, not Hermes itself, which was a question
for the live cluster.

The `openclaw` preset was rendered the same way on 2026-12-05: the seven objects of an openclaw
Workload with `host` and `tlsSecretName` were applied to the harness plane, and the two `host`
rules were tried by hand there and refused their cases. The same limit holds: no pod runs there,
so the render says nothing about OpenClaw itself; that was the question for the live run below.

**What the live run proved** (2026-12-05, on the DOKS cluster of the previous section; the
[2026-12-05 report](../reports/2026-12-05.md) has the times). The `helm` preset: a Workload
installing ingress-nginx 4.13.0 was Ready 42 s after it was applied, and DigitalOcean assigned the
load balancer IP about 20 s later. The `hermes` preset, with a host, a `tlsSecretName` (a
self-signed certificate), a 1Gi volume and `resources` of 250m CPU and 512Mi: the Namespace, env
Secret, PVC (Bound on `do-block-storage`), Service and Ingress were applied; after the capabilities
fix above, applied to the live plane by hand during the run, the pod ran and the Workload was Ready;
through the Ingress over HTTPS, `/health` answered 200, `/v1/models` 401 without the bearer key and
200 with it, and plain HTTP 308 to the `https` URL. The default `resources` (2 CPU, 4Gi) cannot
schedule on an `s-1vcpu-2gb` node (920m CPU and about 1.5 GB allocatable). A changed env Secret
reached the target cluster 2 to 4.5 minutes after it changed on the plane, because
provider-kubernetes polls with its watches off, and the pod did not restart by itself. Deleting a
Workload returns at once and the composed objects go in the background (about 70 to 90 s for both
Workloads, the namespaces, the PersistentVolume and the load balancer included), which is why
Workloads are deleted, and their composed objects awaited, before the `KubernetesCluster`. Hermes
logs at start that its API server is network-accessible and its terminal backend is `local`
(unsandboxed); recorded on the [Workload](../platform/workload.md) page, not acted on.

**The `openclaw` live run** (2026-12-05, on a second DOKS cluster, `claw-dev` in `sfo3`; the plane
ran deployment `b90be3d3` with the `Workload` XRD and Composition of the PR #30 branch loaded by
hand; since the merge and the deploy of 2026-12-06, deployment `a654c8c5`, the image carries
them, and no Workload has been created from it yet). A Workload
created fresh with the final template was Ready 126 s after creation with 7 objects; the init
container completed under its hardened security context, the volume was bound on
`do-block-storage`, and the pod ran as UID 1000 on a read-only root filesystem with no restart.
Through ingress-nginx over HTTPS, `/healthz` and `/readyz` answered 200, `/` served the Control UI
page, a WebSocket upgrade answered 101 (with and without a bearer header, so it says nothing
about the token) and plain HTTP 308. After the pod was deleted it was ready again in 50 s with
its workspace file present, and deleting the Workload removed its objects, namespace and volume
from the cluster (DigitalOcean's side was not read). The run produced the two design points
above and the sizing finding; the
[2026-12-05 report](../reports/2026-12-05.md#session-5-2026-12-05-openclaw-live-proof-on-doks)
has the account.

The `manifests` preset ran on DOKS once, on 2026-12-06: one Deployment of two pods of a pause
image, Ready and then deleted
([2026-12-06 report](../reports/2026-12-06.md#session-5-2026-12-06-live-check-on-digitalocean)).

Still to prove live: a real model call (the model keys were
placeholders), `readOnlyRootFilesystem` on the hermes container, for `openclaw` the gateway token
on the WebSocket protocol, the Control UI in a browser, the variant without `host` and memory
over a long run, and publishing. Publishing needs a
real Railway service and environment named on a `RailwayPublishTarget`:
no `Variable` has been written to Railway from a
`Workload` yet, and the takeover by upsert and the redeploy on every variable write have only been
read in the upstream provider's source.

## The admin dashboard endpoint

Merged on 2026-12-07 as `99fd1a2`
([PR #36](https://github.com/brezzy1337/provider-upjet-railway/pull/36)) and deployed to Railway
the same day (deployment `3b54f47f`). The operator's page, with the settings, the way to reach it, the security notes and what is proven, is
[Admin dashboard](../platform/admin-dashboard.md#from-the-control-plane-over-ssh). This section
only places it in the supervisor.

**Step 12, last and optional.** After the Compositions (step 11), `start_dashboard` starts two
processes through the same `start_bg` as every component, each with its own process group and its
log under `CONTROL_PLANE_LOG_DIR`:

| Process | Command | Listens on |
|---------|---------|------------|
| `dashboard` | `CONTROL_PLANE_DASHBOARD_BIN` (`cmd/dashboard`, Go standard library only) with `--listen 127.0.0.1:${CONTROL_PLANE_DASHBOARD_PORT}` and `--file`, plus, when `CONTROL_PLANE_DASHBOARD_PUBLIC` is `true`, `--public-listen ${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND}:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}`, `--public-host ${RAILWAY_PUBLIC_DOMAIN}` and `--password-file ${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password` | `127.0.0.1:8096` (harness 18096), loopback only, plus the opt-in `0.0.0.0:8097` (harness `127.0.0.1:18097`) behind HTTP Basic auth; neither is in the image's `EXPOSE` list |
| `dashboard-generator` | a bash loop that runs `CONTROL_PLANE_DASHBOARD_SCRIPT` (`hack/admin-dashboard.sh`, copied into the image) every `CONTROL_PLANE_DASHBOARD_INTERVAL` seconds with the read-only `kubeconfig-dashboard` (group `control-plane:dashboard-readers`, since 2026-12-09), each run bounded by `CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT` | nothing |

The page is `${CONTROL_PLANE_RUN_DIR}/dashboard/index.html` (directory 700, file 600): derived data, in the
ephemeral run directory and never on the volume. The image gains `jq`, which the script needs; the
supervisor itself still does not depend on it. GNU `timeout`, which bounds one run, comes with the
coreutils the image already had.

**It differs from a component in three ways.**

- **Nothing in the step is fatal.** A missing binary, script, `jq` or `timeout`, a port, interval,
  run timeout or restart delay that cannot be used, or a port that is also one of the plane's, is a `WARNING`, and the
  `control plane UP` banner's `dashboard:` line says `unavailable (...)`. Unlike the function port
  range, a clash costs the dashboard, not the boot. These are the loopback and generator
  settings; a public listener setting that cannot be used costs the public listener alone.
- **A death is not a teardown.** The supervise loop treats the two slots differently: where any
  other component's exit takes the container down, an exit of one of these two is a `WARNING` and
  a restart in the same slot, after `CONTROL_PLANE_DASHBOARD_RESTART_DELAY`, a delay that doubles up to
  3600 s while the process keeps dying within ten minutes of its start. `dashboard_revive` runs
  on the 5 s supervise tick. On the tick that finds the death it kills the process group and the
  session of the dead process (`dashboard_sweep`; the session with `pkill`, when present; in the
  image the count it logs comes from the session match alone, because BusyBox `pgrep` has no
  `-g`) and, for
  the generator, empties the work directory. On the first tick after the delay it clears the
  leftover temporary files and starts the process again.
- **They are not in the component count.** Both are stopped at shutdown, first, because they
  started last. They are not in the count behind the recommended drain window and not in the
  GOMEMLIMIT table. That they stop at once is by construction (a web server with nothing to
  flush, a bash loop); it was not measured.

**No credential on a command line, and an emptied environment.** The generator's arguments are
paths (the script, the read-only kubeconfig, the page, the work directory) and numbers of
seconds. It starts under `env -i` with only `PATH`, `HOME`, `KUBECTL`, `XDG_RUNTIME_DIR` and, when
they are set, `ADMIN_DASHBOARD_REQUEST_TIMEOUT` and `GOMEMLIMIT`. It reads the plane with a read-only
identity since 2026-12-09 (`control-plane:dashboard-readers`: the platform objects and
`ProviderConfig`s, and each `KubernetesCluster`'s kubeconfig Secret through a Role that cluster
composes; see [What the generator holds](../platform/admin-dashboard.md)). Its ClusterRole and
binding are applied by `dashboard_rbac_apply` from `CONTROL_PLANE_MANIFESTS_DIR/dashboard-reader.yaml`
since the one-door change (2026-12-10; before, the manifest was text inside the supervisor), and a
file that does not bind `control-plane:dashboard-readers` is refused before the apply. The
identity only reads, so [the one door](#the-one-door) does not concern it.

**A work directory the supervisor owns.** `XDG_RUNTIME_DIR` points the script's private directory
at `DASHBOARD_WORK`, which `dashboard_work_prepare` creates with mode 700:
`/dev/shm/control-plane-dashboard.XXXXXXXX` on tmpfs, or `${CONTROL_PLANE_RUN_DIR}/dashboard/work` when
`/dev/shm` is not writable, with one log line that says so. A run that is killed cannot remove
its own directory, so the loop and `dashboard_work_sweep` do it: the loop after every run, the
supervisor when the generator is found dead, before its restart, and the whole directory at
shutdown. A relative `CONTROL_PLANE_RUN_DIR` that would give a work directory the supervisor cannot clean
makes the dashboard unavailable, with a `WARNING`, not the plane.

**One run under GNU `timeout`.** The loop runs the script as `timeout -k 10` with
`CONTROL_PLANE_DASHBOARD_RUN_TIMEOUT`. `timeout` puts the run in a process group of its own, so the TERM the
supervisor sends to the generator's group at shutdown does not reach it: the loop traps TERM,
passes it on to the run in flight and exits. At shutdown the supervisor also kills what is left of
each dashboard process's group and session, so a run under `timeout` does not outlive it, and it
logs one line when such a sweep stopped leftover processes.

**The public listener, opt-in.** With `CONTROL_PLANE_DASHBOARD_PUBLIC` exactly `true` (any other value leaves
it off, said once with a `WARNING`), `start_dashboard` adds a second listener to the same server:
`--public-listen ${CONTROL_PLANE_DASHBOARD_PUBLIC_BIND}:${CONTROL_PLANE_DASHBOARD_PUBLIC_PORT}`, `--public-host
${RAILWAY_PUBLIC_DOMAIN}` and `--password-file ${CONTROL_PLANE_RUN_DIR}/dashboard/dashboard.password`.
`CONTROL_PLANE_DASHBOARD_PUBLIC_PORT` defaults to 8097 and is held to the same rules as `CONTROL_PLANE_DASHBOARD_PORT`,
plus a clash with it; `CONTROL_PLANE_DASHBOARD_PUBLIC_BIND` defaults to `0.0.0.0` and accepts only `0.0.0.0`
or `127.0.0.1` (`dashboard_public_problem` checks both). A bad public value, or a
`RAILWAY_PUBLIC_DOMAIN` that is not a valid DNS name, turns off the public listener alone, with a
`WARNING`; the loopback listener keeps serving. The server isolates the two the same way: a
refused public flag or a public port it cannot bind is logged and it serves on loopback alone;
exit status 2 is only for a refused loopback configuration or a usage error and 1 only for a
loopback listener or server failure, so the supervisor's restart backoff never takes the SSH path down for a
public-side fault. The public listener checks the `Host` against `RAILWAY_PUBLIC_DOMAIN` first
(421 otherwise, `/healthz` included), answers `/healthz` without auth, and requires HTTP Basic
auth (`admin` and the password) on every other path. Missing and wrong credentials share one 401;
ten failures from one client in ten minutes give 429 for five minutes for everything but
`/healthz`, the right password included, so a correct guess is not visible during the lockout.
The client key is the last `X-Forwarded-For` value, the one Railway's edge appends (one trusted
proxy hop assumed), or else the remote address; the throttle is best-effort, and there is no cap
on concurrent connections beyond the server's timeouts. Every public response carries HSTS. A
missing domain, or a missing, short or malformed password, turns off only the public listener,
with one `WARNING`, and the loopback listener keeps serving. The public listener was decided by
the owner on 2026-12-07 and proven live on 2026-12-09 (deployment `8347d055`: `/healthz` 200 and `/` 401 from outside, and a browser sign-in by the owner); the lockout has not been exercised on Railway; the operator page is
[Public URL](../platform/admin-dashboard.md#public-url).

**What the harness proves** is in step 9 of
[`hack/fixtures/workload/README.md`](../../hack/fixtures/workload/README.md): 21 checks plus 4
that read the supervisor's log. In the order they run: checks 1 to 7 are the loopback endpoint as
it stands; checks 8 to 14 the public listener, which the harness turns on with
`CONTROL_PLANE_DASHBOARD_PUBLIC=true`, bound on `127.0.0.1:18097` (`CONTROL_PLANE_DASHBOARD_PUBLIC_BIND`) and behind a
random 32-character password generated by each `up` (a mode 600 file under `.work/native/home`,
removed by `down`); checks 15 to 21 the kill and restart path, the first of which kills the server
and requires the supervisor, `provider-helm` and the API server to be unaffected, the other six,
added in the fix round of PR #36, with a restart delay of 2 s on the harness. The first run with
the public listener is in
[Session 3 of the 2026-12-07 report](../reports/2026-12-07.md#session-3-2026-12-07-public-url-for-the-admin-dashboard),
the run after the PR #38 fix round in the
[2026-12-08 report](../reports/2026-12-08.md#session-1-2026-12-08-review-and-fix-round-of-pr-38).
What is and is not proven is listed once, under
[What is proven for the endpoint](../platform/admin-dashboard.md#what-is-proven-for-the-endpoint).

## Capacity: etcd quota, snapshots and memory

**etcd quota.** `--quota-backend-bytes` is `CONTROL_PLANE_ETCD_QUOTA_BYTES`. The default, `auto`, is half the
filesystem under the state root, at most 2 GiB (Phase 1 shipped etcd's 8 GiB maximum, larger than a
small Railway volume; finding B5 of the [Phase 1 review](../reports/phase-1-review.md)); the other half is for
the write-ahead log, a defrag copy and the snapshots. The quota is what makes etcd refuse writes,
with a NOSPACE alarm, before the volume fills; a database that hits disk-full instead is how etcd
gets corrupted. An explicit value must lie between 100 MiB and 8 GiB and fit the filesystem, or the
boot fails; under twice the quota, or with less than the quota free, the boot warns. A Railway Hobby
volume (5 GB) gets a 2 GiB quota; a 0.5 GB volume gets 256 MiB, which is still far more than this
plane's objects need. The quota, filesystem size and free space are logged at boot.

**Maintenance.** A pass defragments the database when it is fragmented (a quarter or more of the
file, or over 100 MiB, is free inside it) and there is a copy's worth of free space, prunes the
snapshot directory to `CONTROL_PLANE_ETCD_SNAPSHOT_KEEP - 1` files, then writes `etcdctl snapshot save` to
`state/snapshots/etcd-<UTC time>.db` (file 0600, directory 0700) unless free space is under twice
the database size plus 64 MiB. It runs once after etcd answers and before the API server starts
(nothing is writing, and the snapshot is the state as the previous run left it), then every
`CONTROL_PLANE_ETCD_MAINTENANCE_INTERVAL` seconds (default 6 h, quantised to the 5 s supervise tick; 0
disables it), and whenever the supervisor receives `SIGUSR1` (at most once a minute). After boot the
pass is a background job, one at a time, so a slow or hung etcd never delays signal handling or the
component-death check; a pass still running at shutdown is stopped first. The boot pass takes no new
snapshot while one under an hour old exists, so a crash loop cannot rotate every good snapshot away.
`CONTROL_PLANE_ETCD_SNAPSHOT_KEEP=0` takes none. The pass never fails the boot or the supervisor: every error is
a logged warning and the next pass retries. In the harness the boot pass on a 91 MiB database took
under a second; nothing larger has been measured.

**The NOSPACE alarm.** When the database reaches the quota, etcd raises `NOSPACE` and refuses every
write except deletes. The API server cannot repair this on its own: its compactor first writes a
bookkeeping key, and that write is refused, so the space freed by deleting objects is never
reclaimed (observed: 500 s after deleting everything, the database had not shrunk). The supervisor
polls the alarm list every 60 s and, at most every 10 minutes, runs a recovery pass: compact to the
current revision (Kubernetes tolerates this; watchers re-list once), defragment, and disarm the
alarm once the database is under 90% of the quota. Only `NOSPACE` is ever cleared; a `CORRUPT` alarm
stays raised for a human. On a running plane that is the whole recovery: delete objects and wait
for the next poll. At boot, an etcd still alarmed after the pass stops the boot with the ways out,
because live data then fills over 90% of the quota and nothing later in the boot can proceed without
writes (booting on through the alarm was tried: `crossplane core init` fails five attempts later).
The ways out are to raise `CONTROL_PLANE_ETCD_QUOTA_BYTES` (the volume permitting) and redeploy, after which
the boot pass clears the alarm and objects can be deleted, or to restore an older snapshot. etcd's
own `--auto-compaction-retention 1` would compact within the hour; the pass does not wait for it.

**Restore.** The image ships `etcdutl`. Snapshots live on the same volume as the database, so they
are a rollback aid, not a backup: anything that takes the volume takes them, and any volume backup
or export includes them (what is ciphertext inside a snapshot, and what a snapshot from before
the current coverage holds, is under **What a rewrite does not remove** in
[Encryption at rest](#secrets-audit-and-credential-lifetimes)).
Copy them off the volume for a real backup. Since 2026-12-10 Railway's built-in volume backup
schedule is on for the volume, the owner's choice after a comparison of off-volume options (a
second volume is not possible: Railway allows one volume per service). This is owner-reported:
Railway CLI 5.75.0 has no backup command, so it was not verified from a session. Its limits, from
[Railway's documentation](https://docs.railway.com/volumes/backups) read on 2026-12-10: daily
backups are kept 6 days, weekly 27, monthly 89; a restore goes into the same project and
environment; and wiping the volume deletes all backups. So it covers corruption and a bad deploy,
not a wiped volume or a lost project or account. Still not built: a copy outside Railway, and a
backup of the plane's keys (`state/pki/`, or `state/pki.sealed` when they are wrapped) for a
restore onto a new volume
([Session 6](../reports/2026-12-10.md#session-6-2026-12-10-live-test-of-the-door-the-applier-and-the-dashboard)).

What a restore onto a new volume needs depends on how the plane's keys are stored (**Wrapped plane
keys** under [Secrets, audit and credential lifetimes](#secrets-audit-and-credential-lifetimes)):

- **Unwrapped.** The volume backup, which holds `pki/` as files, and
  `CONTROL_PLANE_ENCRYPTION_KEY`. An etcd snapshot alone is not enough: the plane's keys exist
  nowhere but on the volume.
- **Wrapped.** The volume backup, which holds `pki.sealed`, and both keys:
  `CONTROL_PLANE_ENCRYPTION_KEY` to read the objects and `CONTROL_PLANE_PKI_KEY` to unpack the
  plane's keys. Without the wrap key the boot stops at `pki.sealed`. An etcd snapshot restored
  beside a copy of `pki.sealed` needs the same two keys; the `PKI_KEY` stamp need not be copied,
  since the next wrapped boot writes it again. `pki.sealed` is one file and is ciphertext without
  the wrap key, but nothing copies it off the volume today; a restore in wrapped mode is in the
  not-run list of the
  [2026-12-14 report](../reports/2026-12-14.md#session-2-2026-12-14-wrapped-plane-keys).

To restore from a snapshot: stop the service, move `state/etcd` aside,
run, as the service user or followed by `chown -R` to `CONTROL_PLANE_RUN_UID` and `chmod 700`,

```
etcdutl snapshot restore state/snapshots/<file> --data-dir state/etcd --name control-plane \
  --initial-cluster control-plane=https://127.0.0.1:2380 --initial-advertise-peer-urls https://127.0.0.1:2380
```

and start the service. The PKI on the same volume still matches the restored data (what B1 bought;
`etcdutl` works on the file offline, so no etcd certificate is involved, and the etcd CA on the same
volume still signs the running member's certificates). A restore rewinds the
cluster: managed resources created after the snapshot vanish from the API while the Railway objects
they created still exist, and Crossplane will not adopt them, so reconcile against Railway by hand.

After restoring an etcd snapshot, and before the service starts, always remove the stamps' claim
that the data is covered. The two encryption stamps live on the volume, not in the snapshot, so
they still describe the data that was moved aside, and a restored older snapshot would otherwise
be taken as covered:

- **Always remove `state/ENCRYPTION_SCOPE`.** The next boot then rewrites every restored object
  under the current coverage, whatever the snapshot's age.
- **When the snapshot predates an encryption-key rotation**, it holds its objects under the old
  key: also pass that key as `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS` and remove
  `state/ENCRYPTION`, so the objects are read with the old key and re-encrypted under the current
  one.

This is from the supervisor's stamp logic; the restore of a snapshot from before the coverage is
in the not-run list of the [2026-12-13 report](../reports/2026-12-13.md). The restore
path is not exercised end to end yet; `etcdutl snapshot status` on every harness snapshot is.

**Memory.** Every component is a Go process, and a container at its memory limit gets an OOM kill
of whichever process the kernel picks. Each component is started with `GOMEMLIMIT` set to a share of
the container's limit: kube-apiserver 28%, etcd 12%, provider-upjet-railway 10%,
kube-controller-manager 7%, Crossplane 9%, provider-upjet-digitalocean 10%, provider-kubernetes 6%,
provider-helm 6%, that is 88 for the eight core processes, plus 3% per composition function (94 with
the default two; four functions reach exactly 100 and a fifth fails the boot), leaving the rest for
bash, the page cache and the terraform processes. The shares were re-cut on 2026-11-28 for the three
new processes (before: 35/15/15/10/10, 85 for five): the two Upjet providers fork terraform and get
10 each, provider-kubernetes and provider-helm hold client caches for the target clusters and get 6
each. For scale, the RSS of the running plane on the harness that day, idle with a fake DigitalOcean
token, in MiB: etcd 123, kube-apiserver 910, kube-controller-manager 103, crossplane 127,
provider-upjet-railway 59, provider-upjet-digitalocean 136, provider-kubernetes 62, provider-helm
73, function-go-templating 34, function-auto-ready 34.
`CONTROL_PLANE_GOMEMLIMIT_PCT_<NAME>` overrides one share, and the total must stay at or under 100. The limit comes from `CONTROL_PLANE_MEMORY_LIMIT_BYTES` or, when
that is unset, from the cgroup (`memory.max`, then the v1 file), which works where the container
sees its own cgroup (Railway exposes it, cgroup v2, seen on the first deploy); where it does not, the boot warns and sets nothing, and `CONTROL_PLANE_MEMORY_LIMIT_BYTES`
is the supported override. `CONTROL_PLANE_GOMEMLIMIT_ENABLED=false` turns it off. Three limits to be plain
about. GOMEMLIMIT is a GC hint, not a cap: a component whose live heap exceeds its share collects
harder (the runtime caps that work at half its CPU) and can still grow, so real OOM protection is the
container limit. The terraform processes the two Upjet providers fork inherit their provider's
value each, so their total is bounded only by the providers' reconcile concurrency. And etcd's database is
memory-mapped, so a database near a 2 GiB quota also means up to 2 GiB of page cache. The native
harness host has no cgroup limit and passes 4 GiB by default.
