# Scope exposer

[Repository guide](../README.md) · [Runtime and registration](runtime.md)

The exposer gives one nullplatform service an ALB-backed Kubernetes Ingress and
lets linked scopes publish paths on its hostname. Its specifications live in
[`specs/`](../specs/); service inputs are `domain` and
`visibility` (`internet-facing` or `internal`). Each publish link requires `path`
and can supply `additional_paths`, an array of further non-empty strings.

## Action flow

The notification channel invokes the [entrypoint](../entrypoint/entrypoint).
Presence of `.notification.link` selects link dispatch; otherwise service dispatch
is used. `type: custom` selects the workflow named by the action slug.

| Action | Workflow and behavior |
| --- | --- |
| Service create | [`create.yaml`](../workflows/create.yaml): resolve provider/context, [take the Lease](#lease), patch service domain, render empty ingress, apply, check reconciliation, [save snapshot](#last-successfully-applied-snapshot) |
| Service read | [`read.yaml`](../workflows/read.yaml): fetch and print service ingress YAML |
| Service update | [`update.yaml`](../workflows/update.yaml): intentional no-op; does not change the hostname or visibility |
| Service delete | [`delete.yaml`](../workflows/delete.yaml): includes create, changes `apply` to `delete`, [waits until the ALB drops the domain](#artifacts-and-reconciliation), deletes the snapshot and then the Lease |
| Service restore-ingress | [`restore-ingress.yaml`](../workflows/restore-ingress.yaml): take the Lease, [restore the ingress](#restore-ingress) from the snapshot and verify it |
| Service rebuild-ingress | [`rebuild-ingress.yaml`](../workflows/rebuild-ingress.yaml): take the Lease, [rebuild the ingress](#rebuild-ingress) from the exposer's links, verify it, realign `attributes.rules`, save snapshot |
| Link create/update | [`link.yaml`](../workflows/link.yaml): take the Lease, validate paths, resolve scope backend, build ingress, [validate service references](#reference-validation), [apply and verify](#apply-and-verify), update service rule registry, save snapshot |
| Link delete | [`unlink.yaml`](../workflows/unlink.yaml): take the Lease, remove link paths and its scope action annotation, [apply and verify](#apply-and-verify) the paths left the ALB, remove registry entries, save snapshot |
| Link refresh | [`refresh.yaml`](../workflows/refresh.yaml): reuse link workflow, skipping uniqueness checks and registry updates |

Provider lookup selects the first `container-orchestration` result for the action
NRN and service dimensions. Its cluster namespace overrides the value-file default.
Visibility resolves from submitted parameters, then service attributes, then
`internet-facing`. Public/private ALB names come from provider attributes, with
fallbacks `k8s-nullplatform-internet-facing` and `k8s-nullplatform-internal`.

The cluster must have the AWS Load Balancer Controller, appropriate ingress
permissions, and a certificate covering the hostname. The templates rely on ALB
annotations, HTTPS redirection, IP targets, and an ALB group; this is not a generic
ingress-controller implementation. See the [template](../templates/empty.yaml.tpl).

## Path ownership and backends

[`build_context`](../scripts/build_context) builds the desired path
list from the primary path plus `additional_paths`. Link creation uses submitted
parameters; update merges stored link attributes with submitted values. An omitted
`additional_paths` retains the stored array, while a submitted array replaces it
(`[]` clears additional paths). Refresh uses only persisted attributes, ignoring
submitted parameters because its workflow skips uniqueness checks. When persisted
link attributes are nonempty, unlink uses them instead of submitted delete parameters.

Validation rejects duplicate strings within a link and desired paths already in
the service's `attributes.rules`, except the link's own previous paths. It checks
exact strings, not URL normalization or overlap between prefixes such as `/api`
and `/api/users`. Registry accuracy is therefore part of the ownership contract.

The [ingress builder](../scripts/build_ingress_with_rule) removes
paths no longer declared by the link and upserts desired paths with `pathType:
Prefix`. It reads the first host/path backend of the scope's main ingress: among
the ingresses labeled `scope_id`, the one named `k-8-s-<scope>-<scope_id>-internet-facing`
or `-internal`, so additional ports (`...-<scope_id>-http-9090-...`) and other labeled
ingresses are ignored. If none has that name, it uses the first one, and warns
only when the scope has more than one ingress. An ingress list that is not valid
JSON fails the step instead of publishing `response-404`.
For blue/green routing, it copies the scope action annotation under
`alb.ingress.kubernetes.io/actions.bg-deployment-<scope_id>` and points the backend
at that action. Link/unlink requires an existing service ingress, found by
`service_id` label or the expected name `k-8-s-<service-slug>-<service-id>-public`.

An empty service starts with a `response-404` action. A scope with no ingress also
gets that fallback, allowing publication before deployment; deployment hooks can
later refresh it. The link builder removes the root `/` fallback before upserting
the current link, preserving other undeployed scopes' `response-404` paths.
Unlink restores `/` with the 404 backend when it removes the last path.

Ingress changes affect only `.spec.rules[0]`. Every action that writes the
ingress holds the exposer's [Lease](#lease), so two actions never read, modify and
apply it at the same time. The registry patch
([`update_service`](../scripts/update_service)) re-reads the service
right before patching and applies only the link's paths (`sync` replaces its
previous and current paths, `remove` drops its paths), so rules changed by other
actions after this action's context was captured are kept. `rebuild` replaces all
rules with the links it listed; the Lease keeps links from changing them meanwhile.
If the read fails, the step fails without patching.
Multiple links to the same scope also share one ALB action
annotation, which unlink removes. Avoid assuming independent ownership of that
annotation per link.

Kubernetes changes happen before the service registry patch. A later failure can
leave live ingress paths and `attributes.rules` inconsistent; inspect both before
retrying. A link, refresh or unlink whose verification fails
[re-applies the last successfully applied snapshot](#apply-and-verify) and
fails; when it cannot, restore it by hand with [restore-ingress](#restore-ingress),
or rebuild the ingress and registry from the links with
[rebuild-ingress](#rebuild-ingress).

For link create/update, the mutation boundary is:

```mermaid
sequenceDiagram
    participant Agent as Exposer workflow
    participant K8s as Kubernetes API
    participant Controller as ALB controller
    participant NP as nullplatform API
    Agent->>K8s: Take the Lease exposer-<service-id> (waits while another action holds it)
    Agent->>K8s: Read scope and service ingresses
    Agent->>Agent: Build desired paths and backend
    Agent->>K8s: Read services referenced by the link's paths
    Note over Agent,K8s: A missing service or port fails here, before any change
    Agent->>K8s: Apply service ingress
    K8s-->>Controller: Ingress change available for reconciliation
    Agent->>Agent: Run reconciliation check or skip per flags
    Note over Agent,Controller: Without ALB checks a link update is not verified. Traffic is not tested
    alt Workflow continues after check
        Agent->>K8s: Save the last successfully applied snapshot
        Agent->>NP: Read service, patch the link's paths in attributes.rules
        Note over K8s,NP: If this patch fails, ingress and registry can differ
    else Check fails
        Agent->>K8s: Re-apply the last successfully applied snapshot and verify it, if the Lease has 40s left
        Note over Agent,NP: The action fails; registry patch is not reached
    end
    Agent->>K8s: Release the Lease (on exit, also on failure)
```

## Ingress reference extractor

[`scripts/ingress_service_refs`](../scripts/ingress_service_refs)
defines `ingress_service_refs [paths]`, loaded with `source`. It reads an Ingress
or a list (`kubectl get ingress -o json`) from stdin and prints one line per
referenced service: `ingress<TAB>path<TAB>service<TAB>port`.

| Backend | Output |
| --- | --- |
| `service.port.name: use-annotation` | Each `serviceName`/`servicePort` of `alb.ingress.kubernetes.io/actions.<service.name>` when `type` is `forward`, in `forwardConfig.targetGroups[]` or the older top-level `targetGroups[]`. `targetGroupARN` entries are skipped. Keys are read case-insensitively, like the controller (`Type` works). |
| `fixed-response`, `redirect` action | Nothing (for example `response-404`). |
| Direct service | The service with `port.number`, else `port.name`. |
| `spec.defaultBackend` | Same rules, with path `(default)`. |

`paths` is an optional JSON array (`'["/a","/b"]'`); only those rule paths are
read and `defaultBackend` is skipped. It returns 1 when the input or `paths` is
not valid JSON, or a referenced action annotation is missing, invalid, or of
another type; never an empty result on error. The error goes to stderr as one
line of its own, never jq's text (for example `ingress <name>: annotation <key>
does not exist`).

The scope's [reference guard](scope-overrides.md#reference-guard) uses it from
the same checkout, through `INGRESS_SERVICE_REFS_PATH`, and
[`verify_ingress_reconciliation`](#artifacts-and-reconciliation) uses it to
attribute failure events. Changing its output changes both.

## Reference validation

The `validate_references` step of `link.yaml` (inherited by refresh) runs
between `build_ingress` and `apply`. It reads the rendered `$INGRESS_FILE`,
keeps only the link's `$RULE_PATHS`, and checks with `kubectl get service` that
every referenced service exists in `K8S_NAMESPACE` and exposes the port
(`port.number`/numeric `servicePort` against `spec.ports[].port`, a name against
`spec.ports[].name`). It lists every invalid reference as `ingress path →
service:port: reason`, then fails before `apply`; nothing is applied.

- Only the link's own paths are checked: a broken reference of another link does
  not block this link or its refresh. Unlink does not validate.
- `response-404`, `fixed-response`, `redirect` and `targetGroupARN` reference no
  service. A `use-annotation` backend whose `actions.<name>` annotation is missing
  (for example `response-404` on an exposer created before
  [`empty.yaml.tpl`](../templates/empty.yaml.tpl) defined it) fails:
  the ALB controller cannot reconcile it either. Add the annotation and retry.
- A Kubernetes API error (RBAC, timeout) fails as an error, never as "does not
  exist". The agent needs `get` on services in the namespace.
- It writes no files, so `apply` still sees only the ingress.

The functions live in
[`validate_references_lib`](../scripts/validate_references_lib),
which also loads `ingress_service_refs`; the step sources it at the top:

```bash
source "$SERVICE_PATH/scripts/validate_references_lib"
```

| Function | Returns |
| --- | --- |
| `service_exists <ns> <name> [port]` | 0 exists and exposes `port`; 2 missing or without `port`; 1 API error |
| `validate_references_for_ingress <ingress-json> [paths-json]` | 0 all valid; 2 some invalid; 1 extractor or API error. Without `paths` it checks the whole ingress. Uses `K8S_NAMESPACE`; logs to stderr. |

## Lease

The `lease` step ([`scripts/lease`](../scripts/lease)) serializes
the actions of one exposer with the `coordination.k8s.io/v1` Lease
`exposer-<service-id>` in the ingress namespace. create, link, refresh, unlink,
restore-ingress, rebuild-ingress and delete take it right after `build context`,
before reading the ingress.

| Phase | Behavior |
| --- | --- |
| Take | Creates the Lease with `holderIdentity` = action ID and `leaseTransitions: 1`, or takes it with `kubectl replace` (its `resourceVersion`, `leaseTransitions` + 1) when it is free, expired or already this action's. A conflict means another action took it first: it reads it again. Exports `LEASE_TOKEN` = `leaseTransitions`. |
| Wait | While another action holds it, polls every 5 s up to `EXPOSER_LEASE_WAIT_SECONDS` (`600`, [values.yaml](../values.yaml)), then fails without changing anything. Waiters are not queued: a newer action can take it first, so the wait covers several holders. |
| Hold | `leaseDurationSeconds: 150`. Before each write it checks the Lease is still its own with enough time left: 20 s before an apply or replace, 10 s before the snapshot. Otherwise nothing is written and the step fails suggesting `restore-ingress`. Before each verification, create's included, it renews the Lease (`renewTime` now, `leaseDurationSeconds` `MAX_WAIT_SECONDS` + 30) when less than that is left, so the verification waits the full `MAX_WAIT_SECONDS` and 30 s remain for the registry update and the snapshot. A [re-apply](#apply-and-verify) renews it to 40 s if less is left. A renewal fails if another action took the Lease. A snapshot that cannot be saved after the registry update suggests `rebuild-ingress` instead. |
| Release | `trap … EXIT` sets `holderIdentity: ""` when the workflow shell exits, also on failure, if the Lease is still its own. |
| Check | `LEASE_ACTION: assert` fails unless the Lease is still its own with at least 20 s left; the `pre` of link's and unlink's `apply`. |
| Delete | Only service delete (`delete lease`, `LEASE_ACTION: delete`), after the snapshot. |

- Never delete the Lease by hand: `leaseTransitions` is the
  [snapshot](#last-successfully-applied-snapshot) token, and a new Lease
  restarts at 1, so no snapshot is saved again until the ConfigMap is also
  deleted.
- An action that dies holding the Lease blocks the next one for up to 150 s. The
  next one takes it once expired.
- Expiry compares the agent's clock with `renewTime`; NTP is enough.
- One action holds it at most about 430 s (130 s before the apply, a 150 s
  verification and a 150 s re-apply); usually under a minute. `sync_exposer`'s
  `EXPOSER_ACTION_WAIT_SECONDS` (1050 s) covers the
  wait (600 s) plus that hold.

The checks other steps run (`lease_assert_held`, `lease_budget`,
`lease_remaining`) live in [`lease_lib`](../scripts/lease_lib),
which they source at the top.

Inspect it:

```bash
kubectl get lease exposer-<service-id> -n <namespace> -o yaml
```

## Apply and verify

Link, refresh and unlink keep apply and verification as separate steps:

```yaml
- name: apply                      # scripts/apply: kubectl apply of $INGRESS_FILE
  pre:  lease_check                # scripts/lease, LEASE_ACTION: assert (20 s left)
  post: wait ingress_reconciliation  # scripts/verify_or_reapply
```

The engine has no on-failure hook and a failed post ends the workflow, so the
post, [`verify_or_reapply`](../scripts/verify_or_reapply), runs the
[reconciliation check](#artifacts-and-reconciliation) (`VERIFY_SCOPE: link`,
after [renewing the Lease](#lease) for it) in a subshell. With
`VERIFY_OR_REAPPLY_RESTORE: "false"` (create and delete, which have no snapshot to
return to) it only verifies. If it fails, it
re-applies the last successfully applied snapshot with the
[restore-ingress](#restore-ingress) functions, verifies it with `VERIFY_SCOPE: all`
(the paths the re-apply removed included, as `REMOVED_PATHS`), and fails anyway:

| Situation | Result |
| --- | --- |
| Less than 40 s left on the Lease and it cannot be renewed | Not re-applied; run `restore-ingress`. |
| No snapshot, or it references a missing service or port | Not re-applied; run `rebuild-ingress`. |
| Re-applied (`kubectl replace`) and verified | `Error: the change failed; the last successfully applied snapshot was re-applied and verified, …`; the ingress is back to its last successfully applied state. |
| Re-applied, verification failed | Run `restore-ingress`, or `rebuild-ingress` if it fails again. |

With the default 120 s check, a check that times out leaves less than 40 s, so
only failures detected early (an [attributable event](#artifacts-and-reconciliation),
an `aws` error) are re-applied. A failed `kubectl apply` ends the workflow in the
`apply` step without re-applying.

## Last successfully applied snapshot

The `last_successfully_applied` step
([`scripts/last_successfully_applied`](../scripts/last_successfully_applied))
saves the ingress as the ConfigMap
`exposer-<service-id>-last-successfully-applied` in the ingress namespace. It
runs after the verification of create, link, refresh, unlink and
rebuild-ingress, so it is only reached when the verification passed. In link,
unlink and rebuild-ingress it runs after the registry update, so a failed save
still fails the action but leaves the ingress and `attributes.rules` in sync.
create saves the first one. In refresh (`LAST_SUCCESSFULLY_APPLIED_REQUIRED: "false"`)
a failed save only warns and keeps the previous snapshot, so deployments and
rollbacks that refresh the exposer do not fail after the ingress was applied and
verified.

It saves the ingress named `k-8-s-<service-slug>-<service-id>-public` or, if that
one does not exist, the first one labeled `service_id=<service-id>`. The
verification looks up the ingress the same way.

| Key | Content |
| --- | --- |
| `data.ingress` | The ingress JSON: `apiVersion`, `kind`, name, namespace, labels, annotations (without `last-applied-configuration`) and `spec`. No `status`, `managedFields`, `resourceVersion` or `uid`. |
| `data.token` | `leaseTransitions` of the [Lease](#lease) held by the action that saved it. |
| `data.action`, `data.action_id`, `data.date` | Action slug and ID that saved it, UTC date. |

- With `ALB_RECONCILIATION_ENABLED` not `true` nothing is saved: without the ALB
  check there is no verified state. This includes service create, which then has
  no snapshot until a verified link action.
- It is written only when this action's token (`LEASE_TOKEN`) is greater than the
  saved one, so an action that finishes late never overwrites a newer snapshot; it
  logs `Kept the last successfully applied snapshot …` and passes. A snapshot
  without a token (saved before the Lease) counts as 0.
- Link, refresh and unlink (`LAST_SUCCESSFULLY_APPLIED_SCOPE: link`) verify only
  their own paths. If any other path differs from the saved snapshot (path entry,
  `pathType` included, or its action annotation), for example the `/` placeholder
  the first link removes, a sibling link of the same scope sharing its action, or
  another link's action that failed after `apply`, the step first validates the
  references of the whole ingress and checks every path in the ALB once
  (`VERIFY_SCOPE: all`). It saves only if both pass; otherwise it keeps the
  snapshot and warns. Create and rebuild-ingress verify the whole ingress and
  always save. Without a previous snapshot the ingress is saved.
- A missing snapshot is created; an older one is replaced with its
  `resourceVersion`. If another action created or changed it meanwhile
  (`AlreadyExists`/`Conflict`), the ingress and the snapshot are read again and
  the tokens compared again.
- The write needs the Lease held with at least 10 s left; otherwise nothing is
  written and the step fails suggesting `restore-ingress`. Errors reading or
  writing it fail the step.
- Service delete deletes the ConfigMap
  (`LAST_SUCCESSFULLY_APPLIED_ACTION: delete`). With ALB checks off, a `Forbidden`
  error only warns, since no snapshot is saved then. Other errors fail the
  delete after the ingress was deleted. Running the delete again finishes it:
  when the rendered ingress name is not found, `apply` deletes the ingress
  labeled `service_id=<service-id>` if there is one, and otherwise passes.

[`last_successfully_applied_lib`](../scripts/last_successfully_applied_lib)
defines the snapshot and ingress names, `last_successfully_applied_live_ingress`
(the ingress JSON, empty if none) and `last_successfully_applied_read`
(0 found, 2 missing, 1 API error); the step and restore-ingress source it.

## Restore ingress

`restore-ingress` is a custom service action (no link, no scope). It restores the
ingress to the last successfully applied snapshot without editing YAML in the
cluster, for example after a hand edit or an action that failed after `apply`.

1. Takes the [Lease](#lease), waiting for a link, refresh or rebuild in progress.
   Then reads the snapshot. If there is none, it fails and suggests `rebuild-ingress`.
2. Validates every service reference of the snapshot, all paths and
   `defaultBackend`, with [`validate_references_for_ingress`](#reference-validation).
   If any is invalid it lists them, does not touch the ingress and suggests
   `rebuild-ingress`.
3. Checks that the snapshot holds this exposer's ingress: `networking.k8s.io/v1`
   `Ingress` in the ingress namespace, named like the live ingress (found like the
   snapshot finds it) or `k-8-s-<service-slug>-<service-id>-public` if there is
   none. Otherwise it fails without changing anything and suggests
   `rebuild-ingress`, so an edited snapshot cannot replace another ingress.
4. Lists the paths that change against the live ingress: `+` restored, `-`
   removed (for example, a link created after the snapshot), `~` different
   backend or weights. Annotation changes outside path actions are not listed.
5. `kubectl replace --save-config` with the live `resourceVersion` (`create` if
   the ingress no longer exists), if the Lease has at least 20 s left. A
   concurrent change makes it fail with a conflict; run it again.
6. Verifies every path of the restored ingress in the ALB (`VERIFY_SCOPE: all`)
   and that the paths it removed left the ALB (`REMOVED_PATHS`), after renewing
   the Lease for it.

The functions live in
[`restore_ingress_lib`](../scripts/restore_ingress_lib)
(`restore_ingress_snapshot`, `restore_ingress_replace`), which also loads the
snapshot and reference libraries.

It takes the service ID and slug from `service`, and the domain from
`service.attributes.domain` (fails if missing). It does not touch
`attributes.rules`: if a removed path still has a link, refresh or delete that
link. It does not save the snapshot.

To register restore-ingress and rebuild-ingress on an existing exposer service
specification (`configure` only creates new specifications):

```bash
for slug in restore-ingress rebuild-ingress; do
  SERVICE_SPECIFICATION_ID=<id> gomplate --file "specs/service-actions/$slug.json.tpl" --out "/tmp/$slug.json"
  np service specification action specification create \
    --serviceSpecificationId <id> --body "$(cat "/tmp/$slug.json")" --format json
done
```

The entrypoint runs the workflow named after the action slug, so the workflow
files must stay `workflows/restore-ingress.yaml` and `workflows/rebuild-ingress.yaml`.

### Permissions

The agent's service account needs, in the ingress namespace:

| Resource | Verbs | Without them |
| --- | --- | --- |
| `leases` (`coordination.k8s.io`) | `get`, `create`, `update`, `delete` | Every exposer action fails at the `lease` step, before reading the ingress; delete fails at `delete lease`. |
| `configmaps` | `get`, `create`, `update`, `delete` | With ALB checks on, create, link, unlink and rebuild fail at `last_successfully_applied` (after the ingress was applied and the registry patched), refresh warns, and delete fails. With ALB checks off, delete only warns. |
| `ingresses` | `get`, `create`, `update` | Writes fail. |

Check before deploying:

```bash
for resource in leases.coordination.k8s.io configmaps; do
  for verb in get create update delete; do
    kubectl auth can-i "$verb" "$resource" -n <namespace> --as system:serviceaccount:<agent-namespace>:<agent-sa>
  done
done
```

## Rebuild ingress

`rebuild-ingress` is a custom service action that rebuilds the ingress from the
exposer's links, for example when there is no valid snapshot, the snapshot
references deleted services, or the ingress and `attributes.rules` diverge.

1. Takes the [Lease](#lease). Lists the links with `np link list --service-id` (pages of 200). Links in
   `deleting`, `deleted`, `cancelled`, `archiving` or `archived` are skipped; every other status is kept,
   and links that are not `active` (for example stuck in `updating`) are reported.
   A `failed` link keeps only its paths that `attributes.rules` (read again with
   `np service read`) registers for its scope slug, so a link that failed after
   being published keeps serving, and one that was never published (for example
   rejected for a taken path) is skipped and reported. If the rules register paths
   for its scope that no other link declares (published links, failed links of
   the same scope, or skipped links of the same scope, which explain stale
   entries), for example after a failed update that changed or dropped paths, it
   fails without changing anything: refresh or update that link first. A link page
   that cannot be read fails it too.
2. Fails without changing anything if two links declare the same path.
3. Renders [`empty.yaml.tpl`](../templates/empty.yaml.tpl) like
   create (`TEMPLATE`), with the host from `service.attributes.domain` and the
   visibility and ALB resolved as in create. Nothing is
   taken from the live ingress or the snapshot: stale paths, annotations, labels,
   extra rules or `tls` are dropped. The live ingress, found like the
   [snapshot](#last-successfully-applied-snapshot) finds it, is read only for its
   name, its `resourceVersion` and the paths to verify as removed. If its `group.name`, `load-balancer-name` or
   `scheme` differs from the resolved one (for example, the provider's balancer
   names changed), it fails without changing anything instead of moving the
   exposer to another ALB.
4. For each link, reads the scope slug (`np scope read`) and builds its backend
   like `build_rule`: the scope main ingress's backend and blue/green weights, or
   `response-404` if the scope has no ingress. It
   [validates the link's references](#reference-validation); a link with an
   invalid reference gets `response-404` instead and is reported. API errors and
   an unparseable ingress list fail the action without changing the ingress.
5. Without links it keeps the template's `/` → `response-404`.
6. `kubectl replace --save-config` with the live `resourceVersion` (`create` if
   missing), if the Lease has at least 20 s left. A concurrent change makes it
   fail with a conflict; run it again.
7. Verifies every path of the rebuilt ingress in the ALB (`VERIFY_SCOPE: all`)
   and that the stale paths it dropped left the ALB (`REMOVED_PATHS`), after
   renewing the Lease for it.
8. Only after the verification: replaces `attributes.rules` with one
   `{path, scope}` per published path, including reported links, and then saves
   the [snapshot](#last-successfully-applied-snapshot). With
   `ALB_RECONCILIATION_ENABLED` not `true` the verification is skipped, no
   snapshot is saved, and the rules are still realigned, as in link.

Register it as shown in [Restore ingress](#restore-ingress).

## Artifacts and reconciliation

Artifacts are built under
`$SERVICE_PATH/output/<service-slug>-<service-id>/<action-slug>-<action-id>/`.
[`apply`](../scripts/apply) (create and delete) processes every pending YAML below that
directory, excluding `apply/` and `delete/`, then moves files into the corresponding
action directory. `DRY_RUN=true` skips `kubectl` but still moves files and exits
nonzero; it is not a reusable, side-effect-free preview. The snapshot ConfigMap,
the Lease manifests and the restored and rebuilt ingresses are written there as
`.json`, so `apply` ignores them.

[`verify_ingress_reconciliation`](../scripts/verify_ingress_reconciliation)
runs after `apply` (create), inside [`verify_or_reapply`](#apply-and-verify) (link,
refresh, unlink) and after the restore or rebuild. Variables:

| Variable | Default | Effect |
| --- | --- | --- |
| `ALB_RECONCILIATION_ENABLED` | `false` | `true` checks the ALB rules with the AWS CLI. Otherwise link actions log that their paths are not verified and pass. |
| `IS_SERVICE_CREATION` | `.type == "create"` | With ALB checks off, waits for a `SuccessfullyReconciled` event instead of skipping. Also true on link create. |
| `VERIFY_SCOPE` | `link` | `link`: `$VERIFY_PATHS` if set, else the link's `$RULE_PATHS`; not the whole registry. `all` (create, restore-ingress, rebuild-ingress): every path of the live ingress, so create checks its `/` 404 rule and not just any rule for the host. Any other value fails. |
| `RECONCILIATION_EXPECTATION` | `present` | `absent` (unlink) waits until the paths leave the ALB. Any other value fails. |
| `REMOVED_PATHS` | `[]` | JSON array of paths the action removed from the ingress, also waited on until they leave the ALB. Output of the restore and rebuild steps (paths of the replaced ingress not in the new one); set by the re-apply too. A path whose ALB patterns a kept path still has (`/x/` and `/x`), or an entry without `path`, is left out. |
| `MAX_WAIT_SECONDS` / `CHECK_INTERVAL` | `120` / `10` | Wait budget in real time, API calls included; it falls back to counting the sleeps when `date -u +%s` fails. The Lease is renewed to cover it. |

Both modes require `AWS_REGION` or fallback `REGION`.

The ALB check derives each path's expected action from the live ingress and
matches rules by host and exact path pattern (`/x` or `/x/*`, `/*` for `/`), so
`/api-v2` never satisfies `/api`:

| Ingress backend | ALB rule must have |
| --- | --- |
| `forward` action with 2 or more target groups | The same sorted weights, weight 0 included |
| `forward` action with 1 target group, or a direct service | Exactly 1 target group |
| `fixed-response` action (`response-404`) | A fixed response with that status |

The ALB serves the matching rule with the lowest numeric priority, so a present
path is checked only on that winning rule, picked per listener and path pattern:

| Case | Behavior |
| --- | --- |
| Path patterns | The controller renders a `Prefix` path as one rule with `/x` and `/x/*` (`/*` for `/`). Each pattern needs its own winner; a pattern without one fails as `missing rule for /x/*`. |
| Winner is a `redirect` (for example ssl-redirect on port 80) | That listener is skipped for that pattern. No winner left on any listener is `missing rule`. |
| Rule with other conditions (`http-header`, `http-request-method`, `query-string`, `source-ip`) | Does not compete; listed in the `⚠`. |
| Other matching rules (for example another ingress in the ALB group) | Logged as `⚠ /x: also matched by rules 443:12, 80:7 (http-header)` (`port:priority`); they never fail the step. |
| Winner does not match | Each failing pattern lists its winner and owner from the target group tags, as `- /x, /x/*: won by 443:12 (another ingress)`. The owner is `this ingress`, `another ingress` or `ingress unknown` (tags unreadable); it only changes the message. |
| Winner matches but belongs to another ingress | Passes with `⚠ /x: won by 443:12 (another ingress) for /x, /x/*, traffic for it does not reach this ingress`. Tags are read once per check for all winners; a `describe-tags` error only logs a `⚠`. |

Unlink expects the removed paths to be absent from the ingress, and only the
exposer's own rules to be gone from the ALB. A rule is the exposer's when one of
its forward target groups has the controller tag `ingress.k8s.aws/resource` =
`<namespace>/<ingress>-<service>:<port>` for this ingress (read with
`aws elbv2 describe-tags`, 20 ARNs per call, needs
`elasticloadbalancing:DescribeTags`). Any other remaining rule logs a `⚠`
and does not fail. A `fixed-response` rule has no target group, so it counts as
the exposer's; a `redirect` rule never does.

| `describe-tags` result | Behavior |
| --- | --- |
| Denied (`AccessDenied*`, `not authorized to perform`) | Logs one `⚠ Missing elasticloadbalancing:DescribeTags permission` per run; every matching rule counts as the exposer's, so unlink waits until no rule matches the path, or times out, and winners of other ingresses are not detected. |
| Any other error | Fails unlink at once; for present paths only logs a `⚠`. |

When unlink removes the last path, `/` is checked as a present path: the winning
`/*` rule must be the 404 fixed response. Ownership does not decide that check, and a
foreign `/*` rule that wins fails the check. Removed paths (`REMOVED_PATHS`) use the same absent check. Service creation has no
paths and only checks that a rule for the domain exists. When the ingress does not
exist (service delete), it waits until no rule of this ingress (same target group tags)
has the domain in its host header; other ingresses' rules on the domain log a `⚠`.
The timeout fails the step only if a forward rule of this ingress is left; if the
rules left have no owner it can tell (fixed responses, or any rule without
`DescribeTags`), it logs them with a `⚠` and passes, since they may be another
ingress's. If the ALB itself is gone (`LoadBalancerNotFound`, the ingress was the
last of its group), it passes. With ALB checks off it passes.

With ALB checks on, a `SuccessfullyReconciled` event never ends the wait: the
controller aggregates that event, so it does not prove the current change was
applied. `aws` errors, a path missing from the ingress and a verified path the
extractor cannot read fail the step at once;
a rule that does not match yet is retried until the timeout.

While the ALB does not match, the step reads the ingress's `Failed*` and
`ConflictingIngressClass` events newer than the last `SuccessfullyReconciled`.
The ingress is shared, so a failure caused by another link must not fail this
action. With ALB checks on, an event fails the step at once only when:

| Event | Why it is attributable |
| --- | --- |
| Message names, as a whole name, a backend of a verified path: the action (`bg-deployment-<scope_id>`) or a direct service, or a service of its `forward` action ([extractor](#ingress-reference-extractor)) | It is this link's (or, with `VERIFY_SCOPE: all`, the ingress') reference. `d-1804970690-1` never matches `d-1804970690-12`, and a bare scope ID is never searched. |
| `no certificate found for host` naming the exposer domain or `<namespace>/<ingress>` | It affects the exposer host; prints the certificate diagnostic. Another exposer's host in the same ALB group is only logged. |
| `ConflictingIngressClass` | It concerns the ingress itself, not a link. |

Other failure events are logged once as context and the ALB keeps being polled
until the timeout, whose diagnostic lists the recent events. If another link's
failure persists (for example a deleted service), the controller cannot update
the ALB group, so this action still fails after `MAX_WAIT_SECONDS` instead of at
once. Failures that name no backend, such as `TooManyRules`, are not attributed
either and also end in that timeout. Unlink and service
creation verify no backend, so only the last two rows fail them at once. With ALB
checks off (service creation only), any failure event fails the step; the log
then says it waits for the reconciliation event, not the ALB.

Limitations:

- Weights are compared as a sorted list, so a swap (80/20 to 20/80) is not detected.
- Broader patterns (`/*`, `/spei*`) and wildcard hosts (`*.example.com`) that could
  shadow the exposer's rule are not detected.
- Ownership matches the tag prefix `<namespace>/<ingress>-`, so another ingress whose
  name extends the exposer's would count as the exposer.
- Paths a link update drops are not checked. Backend health and HTTP responses are
  not tested, so a passing step is not an end-to-end traffic test.
- A failed check in create, restore-ingress or rebuild-ingress can leave the ingress
  already changed, because these operations are not transactional.

## Operational caveats and diagnosis

- Service delete inherits create's domain patch, rendering, and post-hook unless
  the runner overrides them. It does not implement a dedicated teardown sequence.
- Create writes `ingress-<service-id>-public.yaml`, but declares its file output
  with an additional scope ID. `apply` scans the output directory, while other
  consumers of that declared filename may not find the artifact.
- [Example notifications](../examples/) demonstrate payload shape,
  including multi-path updates; their IDs, domains, tags, and specification slugs
  are historical examples and must be replaced for any real execution.

Step logs are in English. A failure prints one `Error:` (or `✗` in
`verify_ingress_reconciliation`) line with its cause; the lines after it, unmarked,
say what was or was not changed. Raw `kubectl`/`aws` errors are logged as they come.

For a failed action, inspect its generated manifest, platform action report,
service rule registry, and Kubernetes events. Read-only cluster checks:

```bash
kubectl get ingress -n <namespace> -l service_id=<service-id> -o yaml
kubectl describe ingress <ingress-name> -n <namespace>
kubectl get events -n <namespace> --field-selector involvedObject.name=<ingress-name>
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
```

Missing ingress: verify provider selection, namespace, and service creation.
Certificate errors: check the requested hostname against the cluster's configured
certificate coverage. Missing paths after a deployment: inspect the synchronization
action and [bundle configuration](scope-overrides.md#exposer-synchronization).
