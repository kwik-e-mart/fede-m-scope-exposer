# Scope exposer

[Repository guide](../README.md) · [Runtime and registration](runtime.md)

The exposer publishes paths of several Kubernetes scopes under one hostname.
Each link creates its own Gateway API `HTTPRoute` on the Istio gateway, so a broken
link never affects the others. Specifications live in [`specs/`](../specs/);
service inputs are `domain` and `visibility` (`internet-facing` or `internal`).
Each publish link requires `path` and can supply `additional_paths`.

## Action flow

The notification channel invokes the [entrypoint](../entrypoint/entrypoint).
Presence of `.notification.link` selects link dispatch; otherwise service dispatch
is used. `type: custom` selects the workflow named by the action slug.

| Action | Workflow and behavior |
| --- | --- |
| Service create | [`create.yaml`](../workflows/create.yaml): stores `domain` in the service attributes. Creates nothing in the cluster |
| Service read | [`read.yaml`](../workflows/read.yaml): prints the service's HTTPRoutes (`-l service_id`) |
| Service update | [`update.yaml`](../workflows/update.yaml): no-op; hostname and visibility do not change |
| Service delete | [`delete.yaml`](../workflows/delete.yaml): deletes HTTPRoutes left with its `service_id` (links are deleted first, so normally none) |
| Link create/update | [`link.yaml`](../workflows/link.yaml): [check collisions](#path-collisions), [build the route](#link-route), apply it, [wait for `Accepted`](#verification), register the paths in `attributes.rules` |
| Link delete | [`unlink.yaml`](../workflows/unlink.yaml): delete the link's routes, wait until they are gone, remove its paths from `attributes.rules` |
| Link refresh | [`refresh.yaml`](../workflows/refresh.yaml): link workflow without the collision check and the registry update. The [deployment sync](scope-overrides.md#exposer-synchronization) runs it on every traffic change |

```mermaid
sequenceDiagram
    participant Agent as Exposer workflow
    participant K8s as Kubernetes API
    participant Istio as Istio gateway
    participant NP as nullplatform API
    Agent->>NP: Registry check (attributes.rules)
    Agent->>K8s: List HTTPRoutes, fail on a host+path collision
    Agent->>K8s: Read the scope's main HTTPRoute (backends and weights)
    Agent->>K8s: Apply exposer-<service_id>-<link_id>
    K8s-->>Istio: Route attached to the gateway
    Agent->>K8s: Poll status until Accepted and ResolvedRefs are True
    Agent->>NP: Patch the link's paths in attributes.rules
```

## Link route

[`build_httproute`](../scripts/build_httproute) renders one route per link:

| Field | Value |
| --- | --- |
| `metadata.name` | `exposer-<service_id>-<link_id>` |
| `metadata.namespace` | The scope route's namespace, so no `ReferenceGrant` is needed |
| `metadata.labels` | `nullplatform`, `service`, `service_id`, `link_id`, `exposer_scope_id` |
| `parentRefs` | The gateway for the exposer's visibility (below) |
| `hostnames` | `[service.attributes.domain]` |
| `rules[0].matches` | One `PathPrefix` per path of the link |
| `rules[0].backendRefs` | Copied from `rules[0].backendRefs` of the scope's main HTTPRoute, with weights |

The label is `exposer_scope_id`, not `scope_id`: the Kubernetes scope selects its
own objects by `scope_id`, and the [reference guard](scope-overrides.md#reference-guard)
must see link routes as external.

The scope's main route is the one labeled `scope_id=<id>` without
`nullplatform.io/stable-service=true`, named `<slug>-<scope_id>` or
`k-8-s-<slug>-<scope_id>-<visibility>`. A single candidate is used whatever its
name; several without that name fail instead of guessing. Copying its backends
makes blue-green follow the scope: each traffic step refreshes the link and the
weights match.

A scope without a route (not deployed yet, or deleted) publishes nothing: the
link's routes are deleted, with a ⚠ line if one existed, and its paths answer 404
at the gateway. That is what the deployment `delete` needs: a route left pointing
to deleted Services would answer 503. The paths stay registered, and the first
deployment's refresh creates the route. A link or scope id missing from the
action context fails before anything is read.

Gateway, from the `container-orchestration` provider (same keys as the scope):

| Visibility | Name | Default |
| --- | --- | --- |
| `internet-facing` | `gateway.public_name` | `PUBLIC_GATEWAY_NAME` or `gateway-public` |
| `internal` | `gateway.private_name` | `PRIVATE_GATEWAY_NAME` or `gateway-internal` |
| Both (namespace) | `gateway.namespace` | `GATEWAY_NAMESPACE` or `gateways` |

The exposer uses its own visibility, not the scope's, so a private scope can be
published on the public gateway. Only `container-orchestration` is read; where the
scope's gateways come from the `scope-configurations` provider, set
`PUBLIC_GATEWAY_NAME`/`PRIVATE_GATEWAY_NAME` in [`values.yaml`](../values.yaml)
(for example `gateway-private`). A missing provider fails the action.

The client provides the gateway listener whose hostname and certificate cover
the exposer domain, and the DNS record that points that domain to the gateway.

## Path collisions

[`validate_unique_rule`](../scripts/validate_unique_rule) runs on link create and
update only (refresh skips it, so it never blocks a deployment):

1. A path declared twice by the link fails.
2. A path in `attributes.rules` owned by another scope fails.
3. A path routed by another HTTPRoute on the same gateway and host fails, naming
   that route. Hosts match without case, exactly, through a wildcard
   (`*.example.com` covers any depth) or a route without `hostnames`. A trailing
   `/` is ignored; `Exact` and `PathPrefix` both count, and a rule without
   matches counts as `/`. Nested prefixes (`/a` and `/a/b`) do not collide: the
   longest wins.
4. A foreign route bound by `sectionName` to a listener the link cannot join
   does not compete: a listener for another host, or one with
   `allowedRoutes.namespaces.from: Same` when the link's route is in another
   namespace (the `http` redirect routes of the gateways). If the Gateway cannot
   be read, every attached route counts, with a ⚠ line; if it does not exist, the
   link fails.

Gateway API does not reject duplicates: the oldest route wins and the other can
still report `Accepted=True`. That is why this check runs before applying.
A route list that cannot be read fails the link.

## Verification

[`verify_httproute`](../scripts/verify_httproute) runs after the apply, every
`HTTPROUTE_CHECK_INTERVAL` (5 s) up to `HTTPROUTE_WAIT_SECONDS` (120 s):

| Status per `parentRef` | Result |
| --- | --- |
| `Accepted=True` and `ResolvedRefs=True` | Passes once every parent reports both |
| `Accepted=False` in any status entry of the parent | Fails at once with reason and message (for example `NotAllowedByListeners`) |
| `ResolvedRefs=False` | Fails at once (for example a missing backend Service) |
| No status, or status of an older generation | Waits; fails when the wait ends |

Only conditions whose `observedGeneration` equals the route's `generation` count,
so a status left from the previous version is never read as success. On unlink
it waits until no route with the link's `link_id` exists.

A failed link leaves the route as applied and does not patch the registry. Fix
the cause and retry the action, or unlink.

## Concurrency

Each link owns one route, so actions on different links never touch the same
object and no lock is needed. Two actions on the same link (a refresh during an
update) both read the current scope route; the last apply wins. The registry
patch ([`update_service`](../scripts/update_service)) re-reads the service right
before patching and changes only the link's paths.

## Permissions

The client grants the agent, on `httproutes.gateway.networking.k8s.io`: `get`, `list`
(cluster-wide, for collisions and to find a link's routes), `create`, `update`,
`patch` and `delete`; and `get` on the exposer's Gateway. The [reference guard](scope-overrides.md#reference-guard)
also lists HTTPRoutes and Services in the scope namespace.

## Diagnosis

| Symptom | Check |
| --- | --- |
| Link fails with `Accepted=False` | Gateway listener hostname or `allowedRoutes` do not admit the domain or namespace |
| Link fails with `ResolvedRefs=False` | `kubectl get svc -n <ns>` for the backends in the route |
| Link fails with `gateway ... does not exist` | Wrong gateway name or namespace in the provider or `values.yaml`: `kubectl get gateway -A` |
| Link fails on timeout | Istio not running: `kubectl get pods -n istio-system` |
| Path answers 404 | `kubectl get httproute -A -l link_id=<link>`: no route means the scope has no HTTPRoute yet |
| Path answers another service | Another route wins the path: list routes for the host; the collision check only runs on link create/update |
