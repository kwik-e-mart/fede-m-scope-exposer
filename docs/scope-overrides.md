# Scope overrides

[Repository guide](../README.md) · [Runner contract](runtime.md#execution-contract)

The root [`custom-scope-override/`](../custom-scope-override/) extends externally
supplied Kubernetes scope/deployment workflows. Select it as `OVERRIDES_PATH` and
merge its values through the platform's base workflow integration. Its files do
not constitute a standalone deployer. Anchor names such as `build context`, `iam`,
and `apply` must match the installed base workflows.

## Deployment hooks

The [workflow files](../custom-scope-override/deployment/workflows/) attach these
hooks; the base workflow determines their effective ordering:

| Lifecycle | Overrides present |
| --- | --- |
| `initial`, `blue_green` | ARM modifiers, Datadog metadata, resolve logs provider, Datadog env, CloudWatch sidecar, exposer sync |
| `finalize`, `rollback` | ARM modifiers, Datadog metadata/env, CloudWatch sidecar, exposer sync, reference guard |
| `switch_traffic` | ARM modifiers, Datadog metadata, separate green/blue env hooks, CloudWatch sidecar, exposer sync |
| `delete` | Exposer sync, reference guard |

Only `initial` and `blue_green` explicitly run `setup_logs_provider`. Other phases
must receive any required resolved context from the runner/base workflow.

### Anchors

A step with `before`/`after` is inserted next to the first top-level step with
that name, base or override step declared earlier. The engine appends a step with
an unknown anchor to the end of the workflow **without an error**, and `post`
steps such as `delete_cluster_objects` are not anchors.

| Lifecycle | `sync_exposer` anchor | Why |
| --- | --- | --- |
| `initial`, `blue_green` | `after: apply` | Publishes the new routing. |
| `switch_traffic` | `after: apply traffic` | Copies each traffic step to the exposer. |
| `finalize`, `rollback` | `before: delete deployment` | The exposer must stop pointing to a version before it is deleted; a failed sync stops the workflow with both versions alive. |
| `delete` | `after: delete deployment` | `delete deployment` also deletes the scope's ingress, so the refresh finds no backend and publishes `response-404`. Synced before, it copied the backend being deleted. Sets `EXPOSER_SYNC_AFTER_DELETE: "true"`. |
| `finalize`, `rollback`, `delete` | `verify_unreferenced_versions`: `before: delete deployment` | Runs right before the delete ([Reference guard](#reference-guard)); in finalize and rollback, after the sync. |

Known broken anchor, left as it is because fixing it changes the generated
manifests (pending decision): finalize `build_datadog_environment after: create deployment`.
That step, and `setup_cloudwatch_logs` anchored to it, run at the end.

[`overrides_anchors.bats`](../tests/custom-scope-override/deployment/overrides_anchors.bats)
resolves each override against the base workflows of the `nullplatform/scopes`
versions Spin runs (v1.16.0 in dev, v1.17.0 in prod, `GITHUB_BRANCH_NULL` of the
`null-agent` chart), vendored in [`tests/fixtures/scopes/`](../tests/fixtures/scopes/).
It fails on any other missing anchor, on a known one that gets fixed, or if the
order `sync_exposer` → `verify_unreferenced_versions` → `delete deployment` (finalize, rollback) or
`verify_unreferenced_versions` → `delete deployment` → `sync_exposer` (delete) changes. When Spin changes version, add its
fixtures and update `SPIN_SCOPES_REFS` in [`tests/helpers/workflows.bash`](../tests/helpers/workflows.bash).

## Logging and Datadog

[`setup_logs_provider`](../custom-scope-override/deployment/setup_logs_provider)
selects `cloudwatch` or `datadog` from `.scope.capabilities.logs_provider_override`.
Other values, including `default`, trigger lookup of the first logging provider
for the scope NRN/dimensions; its specification slug must contain `cloudwatch` or
`datadog`. Missing/unrecognized providers leave routing untouched.

The routing annotation prefix comes from `.logs_annotation_prefix`, then
`LOGS_ANNOTATION_PREFIX`, then script fallback `nullplatform.logs`. The bundled
values select `nullplatform.logs.spin`. The script sets `<prefix>.cloudwatch` to
`true` or `false` and also writes the default-prefix gate when different. It does
not emit a corresponding `.datadog` gate. Match the configured prefix to the
cluster logging controller; a mismatch can silently drop logs.

CloudWatch naming annotations always use `nullplatform.logs.cloudwatch.*`,
independently of the routing prefix. Their configuration is:

| Variable | Bundled value / behavior |
| --- | --- |
| `LOGS_CLOUDWATCH_LOG_GROUP_NAME` | Application slug; script fallback without bundled values includes namespace slug |
| `LOGS_CLOUDWATCH_LOG_RETENTION_DAYS` | `7` |
| `LOGS_CLOUDWATCH_LOG_STREAM_NAME_PATTERN` | Type, application, scope, deployment, instance, and container fields |
| `LOGS_CLOUDWATCH_REGION` | Deployment context region |

Values are rendered with `gomplate` against `CONTEXT`; an explicitly empty value
omits that naming annotation. Preserve `$: "$"` and doubled dollars such as
`$${type}` in [values.yaml](../custom-scope-override/values.yaml). As documented in
that file, workflow environment expansion must leave `${type}` for the log
controller to resolve.
The same escaping protects `$${aws:PrincipalAccount}` in the bundled IAM policy.

Datadog [metadata](../custom-scope-override/deployment/build_datadog_annotations)
and [environment](../custom-scope-override/deployment/build_datadog_environment)
hooks skip only when `.logs_provider_resolved` is `cloudwatch`; unresolved routing
does not suppress injection. They set environment/service/version labels, owner
and team/squad metadata, admission settings, and architecture-specific tracer
versions for JS, Java, Python, Ruby, or .NET. Unknown architectures omit only the
technology-specific library annotation. The script also carries a special log
filter for one named service; inspect it before copying these defaults elsewhere.
Owner resolves from application `owner`, then `squad_name`, then `None`; invalid
label values become `None`. `prd` maps to `prod`, and `spin-cluster-dr` maps to `dr`.
The env hook adds `DD_AGENT_HOST` and `DD_TRACE_OTEL_ENABLED` to generated workloads.

The [Fluent Bit sidecar hook](../custom-scope-override/deployment/setup_cloudwatch_logs)
is separate from routing. It runs `aws iam get-role` for `.service_account_name`
**before** checking whether sidecar injection applies. It injects only when an
`APP_NAME` parameter result exists, environment is `prd`, and cluster is
`spin-cluster-prod` or `spin-cluster-dr`. It expects `fluent-bit-config` in `default`
and adds references to `fluent-bit-config` and `fluent-bit-cluster-info` in workload
pods; ensure the referenced ConfigMaps exist in those namespaces. It adds a host
log volume, projected AWS token, and AWS env configuration. Both manifest-editing
hooks scan `deployment-*.yaml` and handle CronJobs separately; rerunning on an
already modified file can append duplicate containers or env entries.

## Scheduling

[`build_tolerations`](../custom-scope-override/deployment/build_tolerations) adds
ARM64 tolerations and a node selector to deployment, CronJob, and Job modifiers
only when `.asset.platform` is `arm_64`.

The [node affinity hook](../custom-scope-override/deployment/node-affinity/build_node_affinity.sh)
runs as `setup_node_affinity` after `setup_cloudwatch_logs` (last in rollback, where
that anchor is missing). It uses the first exact application/environment match from
[`mapping.csv`](../custom-scope-override/deployment/node-affinity/mapping.csv).
No match skips affinity changes. It edits the first required node-selector term
for `eks.amazonaws.com/nodegroup`. Its CronJob branch writes under
`.spec.jobTemplate.spec.affinity`, rather than the pod template used by the other
workload hooks; inspect generated CronJob manifests before relying on that branch.
Pinned node groups must also satisfy any ARM selector.

## Scope IAM and recovery DNS

The scope create overlay runs [IAM import](../custom-scope-override/scope/iam/import_aws_role)
before base `iam`. When `IAM.ENABLED` is enabled and a CSV match exists, it reads
the source role's inline policies, managed policy ARNs, and permissions boundary
into `IAM` for the base workflow. It does not copy the trust policy or itself
create the destination role. Import replaces the assembled `IAM.ROLE` policy and
boundary configuration rather than merging it with the bundled policies. Missing
mappings skip import; invalid role names or AWS lookup failures stop it.

The [IAM CSV](../custom-scope-override/scope/iam/iam_mappings.csv) is read by first
column application slug and the **first header's** `rol_<environment>` column.
Use role names, not ARNs. Existing rows include extra columns and a second header
with another convention; these do not change the parser's header mapping. Verify
the selected cell before using or adding a mapping. Review the bundled IAM policy
in [values.yaml](../custom-scope-override/values.yaml) rather than assuming import
always replaces it. The same values enable image-pull secret `regcred`.

Recovery hooks run only for `.scope.dimensions.site == "aws-dr"`; a missing site
defaults to `aws-main`. [Creation](../custom-scope-override/scope/disaster_recovery/generate_disaster_recovery_domain)
strips `-<RECOVERY_SCOPE_SUFFIX>` (default `recovery`) from the scope slug and looks
for the main scope among active/stopped scopes in the same application. It falls
back to an exact display-name match after removing a dash/space recovery suffix.
The main scope must exist and have a domain. The hook patches the DR scope to
serve that domain and registers a recovery domain by prefixing `recovery-` to its
first DNS label, truncating the label to 63 characters and removing trailing dashes.

[DNS management](../custom-scope-override/scope/disaster_recovery/manage_recovery_dns)
temporarily substitutes the recovery domain and delegates to external
`$SERVICE_PATH/scope/networking/dns/manage_dns`; zone discovery also uses a base
script. Missing domains skip DNS work. Delete removes recovery DNS after base DNS,
then [deletes matching domain registrations](../custom-scope-override/scope/disaster_recovery/delete_recovery_domain).
Both paths require platform authentication and `ORGANIZATION_ID`. Registration
checks an existing name, but the overall sequence is not transactional; inspect
partial domain/DNS changes after failures. Truncation can make long names collide.

## Exposer synchronization

The root [sync hook](../custom-scope-override/deployment/sync_exposer) lists every
link of the scope NRN in one call (any status, `--limit 200`; exactly 200 results
fails because the read may be truncated), keeps those whose
`specification_id` matches `LINK_SPECIFICATION_ID`, and handles each by status:

| Link status | Behavior |
|-------------|----------|
| `active` | Creates a `refresh` action and polls it every 5 s up to `EXPOSER_ACTION_WAIT_SECONDS`. |
| `pending`, `pending_create`, `creating`, `updating` | Polls the link every 5 s up to `EXPOSER_LINK_WAIT_SECONDS` until `active`, then refreshes. |
| `deleting`, `archiving` | Waits up to `EXPOSER_LINK_WAIT_SECONDS` for the link to disappear (404, `deleted` or `archived`); nothing to refresh. |
| `deleted`, `archived` | Ignored. |
| Anything else (`failed`, `cancelled`, ...) | Fails, naming the link and status. |

No matching link means the scope is not public: the hook returns and the workflow
continues. It fails (`exit 1`) on any `np` error or malformed response, a missing
`refresh` action specification, a `failed`/`cancelled`/unknown action status, or
an expired limit. A refresh rejected with 400 "Only active links..." waits for
`active` again and retries, up to three attempts. The first failing link stops the
hook; the script does not roll back the deployment, that belongs to its caller.

| Value (`values.yaml`) | Default | Notes |
|-----------------------|---------|-------|
| `EXPOSER_LINK_WAIT_SECONDS` | `360` | Per wait on a busy or deleting link. |
| `EXPOSER_ACTION_WAIT_SECONDS` | `1050` | Per refresh action; covers the exposer's [Lease](scope-exposer.md#lease) wait (600 s) plus the longest hold (about 430 s). |

Both must be whole numbers; anything else fails the hook.

### Stuck link runbook

Every sync failure prints one ❌ line, in Spanish like the rest of the hook's
output; the part in parentheses names the link, its last state and the reason
(expired limit, failed refresh, unreadable links). An `np` error response is
logged on the line before it.

```text
❌ No se pudo sincronizar el exposer (link <id> en estado <estado>; <motivo>). Las dos versiones siguen activas. Cuando el link vuelva a active, reintentá el paso o hacé rollback.
```

| Case | Parentheses / last sentence |
| --- | --- |
| Link `deleting` / `archiving` | `Cuando el link termine de borrarse` / `de archivarse, reintentá el paso o hacé rollback.` |
| Link no longer exists (404) | `link <id> ya no existe; …` and `Reintentá el paso o hacé rollback.` |
| Links could not be listed | `no se pudieron leer los links del scope` and `Reintentá el paso o hacé rollback.` |
| Any failure in `delete` | Instead of the last two sentences: `El deployment ya se borró y el exposer puede seguir apuntando a esa versión. Cuando el link esté active, ejecutá su refresh.` |

In switch traffic, finalize and rollback the sync runs before any deletion (see
[Anchors](#anchors)), so a failure leaves both versions and the exposer ingress untouched:

| Phase | Effect of a stuck link |
| --- | --- |
| `switch_traffic` | Fails; `finalize` never runs. Each traffic step (for example 20, 90, 100%) can wait up to `EXPOSER_LINK_WAIT_SECONDS` plus `EXPOSER_ACTION_WAIT_SECONDS`. |
| `finalize`, `rollback` | Fails before `delete deployment`; nothing is deleted. |
| `delete` | Fails after `delete deployment`: the deployment is gone and the exposer path may still point to it until the link is refreshed. |

1. Check the link with `np link read --id <link-id> --format json` (`.status`) and
   its actions with `np link action list --linkId <link-id> --format json`.
2. `updating` (or `pending`, `creating`) with an action in progress: wait. The
   exposer runs one action at a time, so a slow action holds the link.
3. `updating` with no action in progress (for example, the exposer agent restarted):
   check the exposer ingress, then set the link back with
   `np link patch --id <link-id> --body '{"status":"active"}'`.
4. `failed` or `cancelled`: fix the exposer first; the sync never waits on them.
5. With the link `active`, retry the failed step or roll back. A rollback runs the
   same sync, so it fails the same way while the link is stuck.

In an e2e test, switch traffic failed with the link stuck, the platform retried it
on its own, and the first retry after the link went back to `active` synchronized
and the deployment continued.

See [registration](runtime.md#registering-the-exposer).

## Reference guard

[`verify_unreferenced_versions`](../custom-scope-override/deployment/verify_unreferenced_versions)
runs right before `delete deployment` in finalize, rollback and delete. It fails
when an ingress of the namespace, other than the scope's own (`scope_id` label),
references a service that the workflow is about to delete. That covers what the
sync cannot: a sync that did not run, an exposer edited by hand, or a link in a
new state.

Versions to delete replicate the base `delete_cluster_objects`: `{CLEAN}` plus every
`deployment_id` of the scope's services (`-l scope_id`, extra port services
included) other than `KEEP`.

| Workflow | `VERSION_TO_KEEP` | CLEAN | KEEP | `REFERENCE_FIX_HINT` |
| --- | --- | --- | --- | --- |
| `finalize` | `new` | `scope.current_active_deployment` | `DEPLOYMENT_ID` | `refresh` |
| `rollback` | `active` | `DEPLOYMENT_ID` | `scope.current_active_deployment` | `refresh` |
| `delete` | `active` | `DEPLOYMENT_ID` | `scope.current_active_deployment` | `unlink` |

References come from the [shared extractor](scope-exposer.md#ingress-reference-extractor),
so blue/green `actions.*` annotations count, not only direct backends.

| Value (`values.yaml`) | Default | Notes |
| --- | --- | --- |
| `EXPOSER_REFERENCE_GUARD` | `warn` | `warn` logs each reference or verification error and lets the delete run; `enforce` fails the step. Anything else always fails. |
| `INGRESS_SERVICE_REFS_PATH` | `$OVERRIDES_PATH/../scripts/ingress_service_refs` | Extractor file. Change it where the exposer is not next to this bundle. |

Verification errors: invalid step configuration, the extractor file cannot be
loaded, `kubectl get service` or `kubectl get ingress` fails (for example,
missing RBAC to list them), or an ingress references an action annotation that
is missing, invalid or of an unknown type. The step never reads an error as "no
references":

| Mode | On a verification error |
| --- | --- |
| `enforce` | Fails before anything is deleted. |
| `warn` | Logs `⚠️ No se pudieron verificar las referencias (<reason>). Modo warn: se continúa con el borrado.` and lets the delete run, so the observation period never blocks a deployment. |

The step logs in Spanish. Each failure ends in one ❌ line (`enforce`) or ⚠️ line
(`warn`); the cause (for example kubectl's error) is logged before it without a
mark.

Rollout: keep `warn` in production for one or two weeks, review the `⚠️` lines in
finalize/rollback/delete logs for false positives, then switch to `enforce`. The
same `values.yaml` serves dev and prod, so the switch applies to both on merge.

### When the guard blocks

Each reference is one line, and the step ends with a summary (in `warn`, both
start with ⚠️ and the summary ends `Modo warn: se continúa con el borrado.`):

```text
❌ k-8-s-public-api-svc-1-public → d-101-500 (path /disputes, port 8080, versión 500): ejecutá refresh del link del exposer svc-1
❌ 1 referencia(s) a versiones que este workflow va a borrar. No se borró ninguna versión; aplicá la corrección indicada y reintentá.
```

| Referencing ingress | Workflow | Fix, then retry the workflow |
| --- | --- | --- |
| Exposer (`service_id` label) | `finalize`, `rollback` | Run the link's `refresh` (or fix the link; see the [runbook](#stuck-link-runbook)). The retry syncs again first. |
| Exposer | `delete` | Unlink the scope from the exposer: the scope is going away, so a refresh would keep the reference. In delete the guard runs before the sync, so a still-linked scope always reports its exposer; in `warn` the delete continues and the sync after it leaves the path on `response-404`. |
| Any other ingress | Any | Edit that ingress so it no longer points to the version. |

A failed step deletes nothing; versions are not retained or relabeled.
