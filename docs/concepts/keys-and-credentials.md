# Keys and credentials

_Last updated 2026-12-14._

One page for every key, certificate and token the control plane touches: who creates it, where
it lives, what protects it and how it is replaced. It follows a credential from Railway, through
the plane, to a DigitalOcean cluster. The mechanisms are described in full under
[Secrets, audit and credential lifetimes](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes);
this page is the map.

## Why the plane has keys of its own

The plane runs a real Kubernetes API server, and Kubernetes authenticates everything with
certificates and signed tokens. Each needs a private key that only the plane holds. On a managed
cluster the cloud provider keeps the same keys on machines the customer never sees; here the API
server runs inside one Railway container, so the supervisor (`control-plane.sh`) creates them at
first boot and keeps them on the volume, so that a restart does not invalidate every kubeconfig
and token already issued.

## Three groups

| Group | Created by | Examples |
|-------|------------|----------|
| **Supplied by the owner** | The owner, outside the plane; set as Railway service variables | The encryption key, the Railway token, the DigitalOcean token, the dashboard password |
| **Created by the plane for itself** | The supervisor at boot, with `openssl` | Three certificate authorities, the API server and etcd certificates, the client identities, the service-account signing key |
| **Created by the plane's controllers** | Crossplane and the providers, while reconciling | The function certificates, the kubeconfig of each cluster the plane creates, the Secrets copied to a cluster |

## Where each one travels

```mermaid
flowchart TB
    owner(["Owner"])

    subgraph railway["Railway"]
        vars["Service variables (sealed):<br/>CONTROL_PLANE_ENCRYPTION_KEY<br/>RAILWAY_TOKEN<br/>DIGITALOCEAN_TOKEN<br/>CONTROL_PLANE_DASHBOARD_PASSWORD"]
        subgraph container["The control-plane container"]
            sup["Supervisor<br/>(control-plane.sh)"]
            api["kube-apiserver"]
            xp["Crossplane and<br/>the four providers"]
            run["Run directory (ephemeral):<br/>encryption config, function certificates,<br/>dashboard password file"]
        end
        subgraph volume["The volume (state root)"]
            pki["pki/: three CAs, serving and<br/>client certificates, sa.key"]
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
    sup -- "kubeconfig files<br/>(admin, applier)" --> owner
```

## The life of a key

Every credential on the plane goes through the same stages. What differs is who performs each
stage and where the credential rests in between.

```mermaid
flowchart LR
    create["Created<br/>(owner, supervisor<br/>or controller)"]
    deliver["Delivered<br/>(variable, file<br/>or Secret)"]
    rest["At rest<br/>(Railway, volume,<br/>etcd or cluster)"]
    use["In use<br/>(a process holds it)"]
    renew["Renewed or rotated"]
    retire["Retired<br/>(expired, replaced,<br/>or its CA rotated)"]
    create --> deliver --> rest --> use --> renew --> rest
    use --> retire
```

## Supplied by the owner

| Credential | What it is for | How it reaches the plane | Where it rests | Rotation |
|------------|----------------|--------------------------|----------------|----------|
| `CONTROL_PLANE_ENCRYPTION_KEY` | Encrypts every object the API server stores in etcd (secretbox), except Events, Leases and two bookkeeping keys. | Railway service variable. Read once at boot, removed from the environment, written to the encryption configuration in the ephemeral run directory. | In Railway, as a sealed variable. Never on the volume in the image (`CONTROL_PLANE_REQUIRE_EXTERNAL_KEY=true`), so not in a volume backup. The owner's copy outside Railway is what makes a backup restorable. | Set the new key and pass the old one as `CONTROL_PLANE_ENCRYPTION_KEY_PREVIOUS` for one boot; every object is rewritten under the new key ([runbook](../getting-started/deploy-to-railway.md#encryption-at-rest-and-key-rotation)). |
| `RAILWAY_TOKEN` | Lets the Railway provider manage Railway resources, and publish a variable to an allowed service. | Railway service variable. Read once, checked, removed from the environment, written to Secret `railway-creds`. | In Railway (sealed) and in etcd, encrypted. | Create a new token in Railway, replace the variable, redeploy, revoke the old one. |
| `DIGITALOCEAN_TOKEN` | Lets the DigitalOcean provider create and delete DOKS clusters. | Same path; Secret `digitalocean-creds`. | In Railway (sealed) and in etcd, encrypted. | Create a new token in DigitalOcean, replace the variable, redeploy, revoke the old one. |
| `CONTROL_PLANE_DASHBOARD_PASSWORD` | HTTP Basic password of the public admin dashboard. | Railway service variable. Read once, removed from the environment, written to a mode-600 file in the run directory. | In Railway (sealed). Never on the volume, never in etcd. | Replace the variable and redeploy. |

One residual applies to all four and is recorded on the Architecture page: the supervisor's own
process keeps its start-up environment for the life of the container.

## Created by the plane for itself

All of these are made by `bootstrap_pki` in the supervisor and live under `pki/` on the volume,
in a mode-700 directory. They are files, not objects in etcd, so the encryption key does
not cover them: a copy of the volume holds them as they are, the three CA keys included. That is
why volume backups are handled as sensitive, and why keeping these keys out of backups is the
next item on the [roadmap](../roadmap.md).

| Key or certificate | What it proves | Lifetime | Replaced when |
|--------------------|----------------|----------|---------------|
| Cluster CA (`ca`) | Signs the API server's certificate and every client identity. | 10 years | Never by the supervisor; there is no rotation procedure yet. |
| Front-proxy CA and client certificate | The API server's extension layer, kept apart from the cluster CA so that it cannot mint ordinary identities. | 10 years | Not rotated. |
| etcd CA (`etcd-ca`) | Signs only etcd's server and client certificates. | 10 years | Remove its two files and reboot; every etcd certificate is reissued. |
| Service-account signing key (`sa.key`) | That a service-account token was issued by this plane. The API server and the controller manager need it to start; the plane's own components sign in with client certificates instead. | No expiry | Not rotated. |
| API server serving certificate | To a client, that the endpoint is this plane. | `CONTROL_PLANE_SERVING_CERT_DAYS` (365) | Its names change, or within 30 days of expiry. |
| etcd server certificate | To the API server, that it reached this plane's etcd (loopback only). | Same policy as the serving certificate | Within 30 days of expiry. |
| `admin` and `applier` client certificates | The two identities handed to people, inside `kubeconfig-external` and `kubeconfig-applier`. | `CONTROL_PLANE_CLIENT_CERT_DAYS` (90) | At a boot past the midpoint of their life. |
| `admin-internal`, `controller-manager`, `dashboard-reader` client certificates | The in-container identities: the supervisor, the controller manager, the dashboard generator. | `CONTROL_PLANE_INTERNAL_CERT_DAYS` | Every boot. They never leave the container. |
| etcd client certificates (API server, supervisor) | That only these two may talk to etcd. | `CONTROL_PLANE_INTERNAL_CERT_DAYS` | Every boot. |
| Static admin token (`tokens.csv`) | A bearer-token admin. Off in the image; the harness keeps it on. | No expiry | Set a new `CONTROL_PLANE_ADMIN_TOKEN`. |

Nothing revokes a certificate. A kubeconfig that leaves the owner's hands stays valid until its
own expiry, and rotating the CA that signed it is the only revocation.

## Created by the plane's controllers

| Credential | Created by | Where it rests | Notes |
|------------|------------|----------------|-------|
| Crossplane's root CA and its TLS Secrets | `crossplane core init`, at boot | etcd, encrypted | The supervisor borrows the root CA key to sign each function's serving certificate, then removes its copy. The function certificates live in the run directory and are reissued every boot. |
| A cluster's kubeconfig | DigitalOcean, when the provider creates a DOKS cluster | A Secret in etcd, encrypted | The Kubernetes and Helm providers use it to reach the cluster. It goes when the `KubernetesCluster` is deleted. |
| A workload's Secrets on the cluster | The Kubernetes provider, from a Secret the owner created on the plane | On the plane: etcd, encrypted. On the cluster: that cluster's own storage, under DigitalOcean's control. | The plane does not manage encryption inside a DOKS cluster. |
| The published endpoint | The Railway provider, when a `Workload` publishes | A variable on the target Railway service | It is the endpoint's URL, not a key; [The publish allowlist](publish-allowlist.md) decides which services may receive one. |

## What a backup holds

| Copy | Encrypted objects | The plane's own keys (`pki/`) | The encryption key |
|------|-------------------|-------------------------------|--------------------|
| A Railway volume backup | Yes | Yes, as files | No |
| An etcd snapshot under `snapshots/` | Yes | No | No |
| The owner's kubeconfig files | No | One client key each | No |

An etcd snapshot or volume backup taken before the plane was upgraded to cover every resource
type holds the data as it was stored then; see
[What a rewrite does not remove](../architecture/control-plane.md#secrets-audit-and-credential-lifetimes).

Recovery needs two things kept apart: the backup, and the encryption key. A restored volume boots
with the same key and reads everything. Without the key the objects cannot be read, so the
owner's copy of the key, kept outside Railway, is the credential that recovery depends on.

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
