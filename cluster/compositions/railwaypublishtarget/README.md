# RailwayPublishTarget: the publish allowlist

Phase 3, item 4. `RailwayPublishTarget` is the operator-owned record that says which Railway
service a `Workload` may publish its endpoint to, under which variable names, and from which
namespaces. It is a plain cluster-scoped `CustomResourceDefinition` in the group
`platform.railway.crossplane.io`, not an XRD: nothing is composed from it and no controller
reconciles it. The [`Workload` Composition](../workload/README.md#publishing-the-endpoint-to-railway)
reads it by name (`spec.publish.railway.targetRef.name`) through function-go-templating's
`ExtraResources`. The pattern is that of `StorageClass` and `IngressClass`. The supervisor applies
everything under `cluster/compositions/` at boot with server-side apply (`kubectl apply -R`, so this
README is skipped and `crd.yaml` is not); `hack/native-cluster.sh verify` applies the same
directory.

| File        | What it is                                                                                                              |
|-------------|-------------------------------------------------------------------------------------------------------------------------|
| `crd.yaml`  | CRD `railwaypublishtargets.platform.railway.crossplane.io`, kind `RailwayPublishTarget`, scope `Cluster`, version `v1alpha1`. |
| `README.md` | This file.                                                                                                              |

## API contract

`spec` (required):

| Field               | Type     | Required | Meaning                                                                                                                                                                                                                              |
|---------------------|----------|----------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `serviceId`         | string   | yes      | UUID of the Railway service that receives the variables. It must already exist in a project the plane's `RAILWAY_TOKEN` covers; the plane creates nothing.                                                                         |
| `environmentId`     | string   | yes      | UUID of the Railway environment the service runs in. Must already exist.                                                                                                                                                            |
| `variableNames`     | string[] | yes      | 1 to 16 exact variable names (a set). Each matches `^[A-Z][A-Z0-9_]*(_ENDPOINT\|_URL)$`, is at most 255 characters, and is not reserved: a CEL rule refuses names starting with `RAILWAY_` and `DATABASE_URL`, `DATABASE_PUBLIC_URL`, `DATABASE_PRIVATE_URL`, `REDIS_URL`, `REDIS_PUBLIC_URL`, `REDIS_PRIVATE_URL`, `MONGO_URL`, `MONGO_PUBLIC_URL`, `MYSQL_URL`, `MYSQL_PUBLIC_URL`, `POSTGRES_URL`. |
| `allowedNamespaces` | string[] | no       | At most 64 namespaces (a set of DNS-1123 labels) whose Workloads may use the target. Empty or absent means no namespace may use it.                                                                                                 |

`kubectl get railwaypublishtargets` prints the service ID and the environment ID. There is no
status.

```yaml
apiVersion: platform.railway.crossplane.io/v1alpha1
kind: RailwayPublishTarget
metadata:
  name: website
spec:
  serviceId: <uuid of the service>
  environmentId: <uuid of the environment>
  variableNames: [HERMES_ENDPOINT]
  allowedNamespaces: [platform]
```

## What listing a name means

- **Listing a variable name declares that the plane owns it on that service.** The Railway
  Terraform provider's variable create is an unconditional upsert, so a variable of that name that
  already exists on the service is overwritten without an error, and it is deleted when the
  publishing `Workload` or its `spec.publish` is removed. It is the equivalent of a Terraform
  `import` block. Names that are not listed cannot be written through a `Workload`.
- **Listing a name allows the service to be redeployed.** Create, update and delete of a variable
  each redeploy the target service.
- **One namespace per target is the recommended practice.** Inside one namespace the Composition
  admits one writer per variable (the composed `Variable` is named from the target and the variable
  name, `railway-publish-<target>-<variable>-<8 hex>`, the hash being of
  `<target name>/<VARIABLE_NAME>`, so a second `Workload` collides and is refused). Across
  namespaces nothing but this list prevents two Workloads from publishing the same variable and
  overwriting each other.
- **Revoking is a freeze, not a delete.** Removing a namespace or a variable name from a target, or
  deleting the target, leaves an already published variable in Railway as it is; the `Workload`
  stops updating it and reports `Published=False` with reason `Retained`. The freeze protects
  against the operator's edit, not against the Workload's author: an author whose grant was revoked
  can still remove the variable (and so redeploy the service) by removing `spec.publish`, deleting
  the Workload, or changing `targetRef` or `variableName`, because that is the author's deletion
  path.
- **Editing `serviceId` or `environmentId` is a migration, not a freeze.** On a target that still
  grants the Workload, the `Variable` follows the new IDs. The Terraform provider marks both
  attributes `RequiresReplace`, so it is expected to remove the variable from the old service and
  create it on the new one, redeploying both; read in source
  (`internal/provider/resource_variable.go`), not run.
- **Changes take effect on the Workload's next reconcile**, not instantly (about a minute on the
  harness spike of 2026-12-03).
- **RBAC on this kind is the operator's.** Whoever may create or edit a `RailwayPublishTarget`
  decides which Railway services Workload authors can write to and restart. Workload authors need no
  access to the kind: Crossplane core reads it for the Composition.

## What it does not cover

The allowlist guards the `Workload` path. Someone with RBAC to create a
`railway.m.crossplane.io` `Variable` directly is not stopped by it; nobody but the operator has
that RBAC today. The stronger guard, an allowlist on the provider's `ProviderConfig`, is deferred
(see `docs/architecture/terraform-concepts.md`, "Decisions").

## What is proven and what is not

Written on 2026-12-04. The mechanism (a template requesting a cluster-scoped object by name and
rendering only when the namespace and variable name are listed, the one-writer naming and the
freeze on revoke) was run on the native harness on 2026-12-03 and 2026-12-04 with stand-in kinds;
`docs/architecture/terraform-concepts.md` records those runs. This CRD itself, with its pattern and
CEL rule, is applied by `hack/native-cluster.sh verify`, which checks that it becomes `Established`,
that a reserved name is refused, and the publish round trip that reads it (run on 2026-12-04 with
the documented fake tokens).
