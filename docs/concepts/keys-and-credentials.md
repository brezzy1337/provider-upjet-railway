# Keys and credentials

_Last updated 2026-12-17._

One page for every key, certificate and token the control plane touches: who creates it, where
it lives, what protects it and how it is replaced. It starts with the lifecycle every credential
follows, then goes through the three places a credential lives: Railway, the plane itself, and
the cloud platform the plane provisions into. The mechanisms are described in full under
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes);
this page is the map.

## The key management lifecycle

Every credential goes through the same six stages. What differs from one to the next is who
performs each stage and where the credential rests in between.

```mermaid
flowchart LR
    create["1. Created"]
    deliver["2. Delivered"]
    rest["3. At rest"]
    use["4. In use"]
    renew["5. Renewed<br/>or rotated"]
    retire["6. Retired"]
    create --> deliver --> rest --> use --> renew --> rest
    use --> retire
```

| Stage | What happens | On Railway | On the plane | On a cloud platform |
|-------|--------------|------------|--------------|---------------------|
| **1. Created** | Someone or something generates the secret. | The owner creates the encryption key and the tokens. | The supervisor generates its certificate authorities, certificates and signing key at first boot. | The platform issues a kubeconfig when the plane creates a cluster. |
| **2. Delivered** | It travels to where it is used. | As a sealed service variable, into the container's environment. | As files the components read (under `pki/` on the volume, or in the run directory when the plane's keys are wrapped), and as Secrets through the API server. | The platform returns the cluster's credential to the provider over its API; the Kubernetes provider copies a workload's Secret to the cluster. |
| **3. At rest** | It is stored between uses. | In Railway's variable store. | Files on the volume, or one encrypted file when the plane's keys are wrapped; objects in etcd, encrypted with the encryption key. | In the cluster's own storage, under the platform's control. |
| **4. In use** | A process holds it in memory. | Read once by the supervisor, then removed from the environment. | The API server, etcd, Crossplane and the providers. | The workload's pods. |
| **5. Renewed or rotated** | It is replaced before it expires or after exposure. | The owner sets a new value and redeploys. | The exported client certificates (90 days) are reissued at a boot past their midpoint and the in-container ones at every boot; the cluster and front-proxy CAs have no rotation yet. | The owner rotates the platform token; the cluster credential carries its own expiry. |
| **6. Retired** | It stops being valid. | The old token is revoked at its source. | A certificate expires; nothing revokes one earlier. | The cluster is deleted, and its credentials with it. |

Where each credential travels, on one picture:

```mermaid
flowchart TB
    owner(["Owner"])

    subgraph railway["Railway"]
        vars["Service variables (sealed):<br/>CONTROL_PLANE_ENCRYPTION_KEY<br/>CONTROL_PLANE_PKI_KEY (optional)<br/>RAILWAY_TOKEN<br/>DIGITALOCEAN_TOKEN<br/>CONTROL_PLANE_DASHBOARD_PASSWORD"]
        subgraph container["The control-plane container"]
            sup["Supervisor<br/>(control-plane.sh)"]
            api["kube-apiserver"]
            xp["Crossplane and<br/>the four providers"]
            run["Run directory (ephemeral):<br/>encryption config, function certificates,<br/>dashboard password file"]
        end
        subgraph volume["The volume (state root)"]
            pki["pki/: three CAs, serving and<br/>client certificates, sa.key<br/>(wrapped: one file, pki.sealed)"]
            etcd[("etcd: every object,<br/>encrypted with the<br/>encryption key")]
            snaps["snapshots/: etcd snapshots"]
        end
        backups["Volume backups"]
        target["A Railway service<br/>(publish target)"]
    end

    subgraph docean["DigitalOcean"]
        doapi["DigitalOcean API"]
        doks["A DOKS cluster:<br/>workload Secrets"]
    end

    owner -- "sets" --> vars
    vars -- "environment, read once<br/>then removed" --> sup
    sup -- "creates at boot" --> pki
    sup -- "writes the key into" --> run
    run -- "encryption config" --> api
    pki -- "certificates and sa.key" --> api
    sup -- "token Secrets" --> api
    api -- "encrypts on write" --> etcd
    etcd -- "copied by maintenance" --> snaps
    volume -- "copied by Railway" --> backups
    api -- "token Secrets" --> xp
    xp -- "DigitalOcean token" --> doapi
    doapi -- "cluster kubeconfig" --> xp
    xp -- "kubeconfig Secret" --> api
    xp -- "workload Secrets,<br/>with the cluster kubeconfig" --> doks
    xp -- "endpoint URL variable,<br/>with the Railway token" --> target
    sup -. "writes kubeconfig files (admin, applier)<br/>in the container; the owner downloads them" .-> owner
```

The picture shows the plane's keys as files under `pki/`. With `CONTROL_PLANE_PKI_KEY` set, the
volume holds them as one encrypted file, `pki.sealed`, and the working copies are in the run
directory for the life of the boot ([Created by the supervisor](#the-plane-the-keys-it-creates-for-itself)).

The three sections below follow that picture from top to bottom.

## Railway: the keys the owner supplies

These are created outside the plane and reach it as Railway service variables. Sealed variables
cannot be read back from Railway's UI, API or CLI, so the owner's own copy is the only other one.

| Credential | What it is for | How it reaches the plane | Where it rests | Rotation |
|------------|----------------|--------------------------|----------------|----------|
| `CONTROL_PLANE_ENCRYPTION_KEY` | Encrypts every object the API server stores in etcd (secretbox), except Events, Leases and two bookkeeping keys. | Railway service variable. Read once at boot, removed from the environment, written to the encryption configuration in the ephemeral run directory. | In Railway, as a sealed variable. Never on the volume in the image (`CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=true`), so not in a volume backup. The owner's copy outside Railway is what makes a backup restorable. | Set the new key and pass the old one as `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS` for one boot; every object is rewritten under the new key ([runbook](../getting-started/deploy-to-railway.md#encryption-at-rest-and-key-rotation)). |
| `CONTROL_PLANE_PKI_KEY` (optional) | Wraps the plane's own keys, so that the volume holds them as one encrypted file, `pki.sealed`, and no plain key file. It must be a different value from the encryption key. | Railway service variable. Read once at boot, removed from the environment, used to unpack `pki.sealed` into the ephemeral run directory and to write it again. | In Railway, as a sealed variable. Never on the volume, so not in a volume backup; the volume holds only its fingerprint (`PKI_KEY`). The owner's copy outside Railway is what makes `pki.sealed` readable after a loss. | Set the new key and pass the old one as `CONTROL_PLANE_PKI_KEY_PREVIOUS` for one boot; `pki.sealed` is written again under the new key and the keys inside stay the same ([runbook](../getting-started/deploy-to-railway.md#wrapped-plane-keys)). |
| `RAILWAY_TOKEN` | Lets the Railway provider manage Railway resources, and publish a variable to an allowed service. | Railway service variable. Read once, checked, removed from the environment, written to Secret `railway-creds`. | In Railway (sealed) and in etcd, encrypted. | Create a new token in Railway, replace the variable, redeploy, revoke the old one. |
| `DIGITALOCEAN_TOKEN` | Lets the DigitalOcean provider create and delete DOKS clusters. | Same path; Secret `digitalocean-creds`. | In Railway (sealed) and in etcd, encrypted. | Created with a 30-day expiry, so it is rotated at least that often: create a new token in DigitalOcean, replace the variable, redeploy, revoke the old one. |
| `CONTROL_PLANE_DASHBOARD_PASSWORD` | HTTP Basic password of the public admin dashboard. | Railway service variable. Read once, removed from the environment, written, only when the public listener is on, to a mode-600 file in the run directory. | In Railway (sealed). Never on the volume, never in etcd. | Replace the variable and redeploy. |

Two notes:

- The supervisor's own process keeps its start-up environment for the life of the container. The
  Architecture page records this for the two tokens and the dashboard password; the same follows
  for the encryption key and the wrap key.
- Railway also holds the **volume backups**. What a backup contains is under
  [What a backup holds](#what-a-backup-holds).

## The plane: the keys it creates for itself

**Why the plane has keys of its own.** The plane runs a real Kubernetes API server, and
Kubernetes authenticates everything with certificates and signed tokens. Each needs a private key
that only the plane holds. On a managed cluster the cloud provider keeps the same keys on
machines the customer never sees; here the API server runs inside one Railway container, so the
supervisor (`control-plane.sh`) creates them at first boot and keeps them on the volume, so that
a restart does not invalidate every kubeconfig already issued.

**Created by the supervisor.** All of these are made by `bootstrap_pki`. They are files, not
objects in etcd, so the encryption key does not cover them. How they rest on the volume depends
on one setting:

- **Unwrapped** (`CONTROL_PLANE_PKI_KEY` unset): files under `pki/` on the volume, in a mode-700
  directory. A copy of the volume holds them as they are, the three CA keys included, which is
  why volume backups are handled as sensitive.
- **Wrapped** (`CONTROL_PLANE_PKI_KEY` set): one encrypted and authenticated file on the volume,
  `pki.sealed`. The working keys are unpacked into the ephemeral run directory at each boot, so
  a copy of the volume holds no working key. The identities minted at every boot are not in the
  file; they exist only in the run directory.

The wrap is about copies of the volume. It does not separate the keys from the Railway service,
which holds the wrap key beside the volume, or from a process inside the container. The
mechanism, the list of what the file holds and the limits are under **Wrapped plane keys** in
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes);
whether it is merged and deployed is on the [roadmap](../roadmap.md).

| Key or certificate | What it proves | Lifetime | Replaced when |
|--------------------|----------------|----------|---------------|
| Cluster CA (`ca`) | Signs the API server's certificate and every client identity. | 10 years | Never by the supervisor; there is no rotation procedure yet. |
| Front-proxy CA and client certificate | The API server's extension layer, kept apart from the cluster CA so that it cannot mint ordinary identities. | 10 years | Not rotated. |
| etcd CA (`etcd-ca`) | Signs only etcd's server and client certificates. | 10 years | Remove its two files and reboot; every etcd certificate is reissued. With wrapped keys the files are inside `pki.sealed`, and the deletion follows the [runbook's procedure](../getting-started/deploy-to-railway.md#wrapped-plane-keys). |
| Service-account signing key (`sa.key`) | That a service-account token was issued by this plane. The API server and the controller manager are started with it to sign such tokens; nothing on the plane consumes one today, since the plane's own components sign in with client certificates. | No expiry | Not rotated. |
| API server serving certificate | To a client, that the endpoint is this plane. | `CONTROL_PLANE_SERVING_CERT_DAYS` (365) | Its names change, it is within 30 days of expiry, or its key no longer matches. |
| etcd server certificate | To the API server, that it reached this plane's etcd (loopback only). | Same policy as the serving certificate | Within 30 days of expiry, when its key no longer matches, or when the etcd CA changes. |
| `admin` and `applier` client certificates | The two identities handed to people, inside `kubeconfig-external` and `kubeconfig-applier`. | `CONTROL_PLANE_CLIENT_CERT_DAYS` (90) | At a boot past the midpoint of their life. |
| `admin-internal`, `controller-manager`, `dashboard-reader` client certificates | The in-container identities: `admin-internal` for the supervisor, Crossplane and the four providers (cluster-admin); `controller-manager`; `dashboard-reader`, read-only, for the dashboard generator. | `CONTROL_PLANE_INTERNAL_CERT_DAYS` (3650) | Every boot. They never leave the container. |
| etcd client certificates (API server, supervisor) | That only these two may talk to etcd. | `CONTROL_PLANE_INTERNAL_CERT_DAYS` (3650) | Every boot. |
| Static admin token (`tokens.csv`) | A bearer-token admin. Off in the image; the harness keeps it on. | No expiry | Set a new `CONTROL_PLANE_ADMIN_TOKEN`. |

Nothing revokes a certificate. A kubeconfig that leaves the owner's hands stays valid until its
own expiry, and rotating the CA that signed it is the only revocation.
An hourly watchdog restarts the container when an in-container certificate or the serving
certificate has under seven days left, so a long-running container reissues them.

**Created by Crossplane.** `crossplane core init` creates a root CA and its TLS Secrets at boot;
they rest in etcd, encrypted. The supervisor borrows the root CA key to sign each composition
function's serving certificate, then removes its copy. The function certificates live in the
ephemeral run directory and are reissued every boot. The lifetime of
Crossplane's own root CA and client certificate is Crossplane's, not set by the supervisor.

## Cloud platforms: the keys of what the plane provisions

A cloud platform enters the lifecycle twice: the owner's token for its API (delivered through
Railway, above), and the credentials the platform hands back for what the plane created there.

### DigitalOcean

| Credential | Created by | Where it rests | Notes |
|------------|------------|----------------|-------|
| `DIGITALOCEAN_TOKEN` | The owner, in DigitalOcean, with custom scopes ([Authentication](../getting-started/authentication.md)) | Railway variable; Secret `digitalocean-creds` in etcd, encrypted | Used by the DigitalOcean provider for every API call. |
| A cluster's kubeconfig | DigitalOcean, when the provider creates a DOKS cluster | A Secret in etcd, encrypted | The Kubernetes and Helm providers use it to reach the cluster. It carries its own expiry (`expires_at`, seven days out on the cluster of 2026-12-05); how it is renewed is not recorded in this repository yet. It goes when the `KubernetesCluster` is deleted. |
| A workload's Secrets on the cluster | The Kubernetes provider, from a Secret the owner created on the plane | On the plane: the owner's Secret and the copy inside the Kubernetes provider's `Object`, both in etcd, encrypted. On the cluster: that cluster's own storage, under DigitalOcean's control. | The plane does not manage encryption inside a DOKS cluster. Replaced by changing the owner's Secret on the plane. How the copy is made and who can read the `Object` is under [How a Secret is copied, and where the copy rests](../architecture/control-plane.md#the-workload-api) in The Workload API. |
| A `hermes` pod's identity token, only with [`contextBundle`](../platform/workload.md#the-context-bundle) | The target cluster, which signs it with its own service-account key (not the plane's `sa.key`) when the pod's kubelet asks for it | Only in the pod, in a volume that the init container alone mounts. Never on the plane and in no Secret. | Lives 10 minutes and is replaced by the kubelet. It proves to the bundle's server which `Workload` is asking, and is meant for that server only. Nobody rotates it by hand. Access is revoked at the server, by removing the subject's authorisation or the cluster's keys; a token already issued expires within 10 minutes. |
| A cluster's public signing keys, registered with a bundle's server | The cluster has them; the owner prints them with `hack/cluster-identity-keys.sh` and registers them | At the bundle's server, outside the plane | Not a secret: they can check a token, not make one. Registering them grants trust, though: the server then accepts tokens signed by that cluster, so register only keys read from the cluster itself. Register them again when the cluster is recreated or its signing key changes. |

### Railway as a target

The plane also acts on Railway itself, with `RAILWAY_TOKEN`: the Railway provider manages Railway
resources, and a publishing `Workload` writes one variable to an allowed service. That variable
is the endpoint's URL, not a key; [The publish allowlist](publish-allowlist.md) decides which
services may receive one.

### Other platforms

AWS (EKS) and Google Cloud (GKE) are planned for Phase 4 and nothing of them is built. A platform
added later fills in the same three rows: the owner's API credential and how it is delivered, the
cluster credential the platform returns and where it rests, and what is copied to the cluster.
Where a platform offers short-lived or workload-identity credentials instead of a long-lived
token, that is the form to prefer, and this section is where the choice gets recorded.

## What a backup holds

| Copy | Encrypted objects | The plane's own keys, unwrapped | The plane's own keys, wrapped | The encryption key and the wrap key |
|------|-------------------|---------------------------------|-------------------------------|-------------------------------------|
| A Railway volume backup | Yes (all but Events, Leases and two bookkeeping keys) | Yes, as files under `pki/` | Only as `pki.sealed`: no working key | No |
| An etcd snapshot under `snapshots/` | Yes (same) | No | No | No |
| The owner's kubeconfig files | No | One client key each | One client key each | No |

A volume backup taken before the keys were wrapped, or while the plane was unwrapped again, holds
them as files until it ages out or is deleted.

An etcd snapshot or volume backup taken before the plane was upgraded to cover every resource
type holds the data as it was stored then; see
[What a rewrite does not remove](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes).

Recovery needs the backup and the keys, kept apart: the encryption key, and the wrap key as well
when the plane's keys are wrapped. The owner's copies of those keys, kept outside Railway, are
the credentials that recovery depends on. What a restore needs in each mode, and the steps, are
under **Restore** in
[Capacity](../architecture/control-plane.md#capacity-etcd-quota-snapshots-and-memory).

## Upstream references

- Kubernetes: [PKI certificates and requirements](https://kubernetes.io/docs/setup/best-practices/certificates/),
  the list of certificates an API server needs and what each is for.
- Kubernetes: [Encrypting confidential data at rest](https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/),
  the `EncryptionConfiguration`, the providers and key rotation.
- Kubernetes: [Authenticating](https://kubernetes.io/docs/reference/access-authn-authz/authentication/),
  client certificates, static tokens and service-account tokens.
- Kubernetes: [Service accounts](https://kubernetes.io/docs/concepts/security/service-accounts/)
  and [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/).
- Kubernetes: [Configure the aggregation layer](https://kubernetes.io/docs/tasks/extend-kubernetes/configure-aggregation-layer/),
  why the front-proxy CA is separate.
- etcd: [Transport security model](https://etcd.io/docs/v3.5/op-guide/security/).
- Railway: [Variables](https://docs.railway.com/guides/variables), sealed variables included,
  and [Backups](https://docs.railway.com/reference/backups).
- DigitalOcean: [Create a personal access token](https://docs.digitalocean.com/reference/api/create-personal-access-token/).
