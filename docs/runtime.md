# Runtime and registration

[Repository guide](../README.md)

## Execution contract

The base scope workflows and the `np` workflow runner are external dependencies.
This repository supplies scripts, values, and overlays; it does not contain their
installer or the runner implementation.

```mermaid
flowchart TD
    Base["External base workflow"] --> Runner["External np workflow runner"]
    Workflow["Repository workflow YAML and selected overrides"] --> Runner
    Values["Values and action context"] --> Runner
    Runner --> Steps["Shell steps with required shared state"]
    Steps --> Artifacts["Generated manifests and configuration"]
    Steps --> APIs["Feature-specific platform, cluster, or API calls"]
```

| Input | Meaning |
| --- | --- |
| `SERVICE_PATH` | Installed base service directory. For the exposer, the absolute path to the repository root; for scope overrides, the external base scope implementation |
| `OVERRIDES_PATH` | Selected override bundle root, `custom-scope-override/` |
| `CONTEXT` | JSON action/deployment context consumed and sometimes changed by scripts |
| `NP_ACTION_CONTEXT` | Full notification envelope consumed by the exposer entrypoint, which extracts `.notification` into `CONTEXT` |
| `OUTPUT_DIR` | Generated artifact directory supplied by the base workflow or built by the exposer |
| Values `configuration` | Environment-style configuration used by workflow steps, such as `IAM`, `ACTION`, or `LINK_SPECIFICATION_ID` |

Scripts use top-level `return`, update shared variables such as `CONTEXT` and
`IAM`, and sometimes export outputs explicitly. They require a runner that
preserves the necessary shell state between steps. Treat this as a compatibility
requirement: the external runner's exact sourcing, merge, and output propagation
semantics must be checked when changing its version. Running individual hook
files with `bash` is not an equivalent integration test. The exposer's
[Lease](scope-exposer.md#lease) is released by a `trap … EXIT` in that shell.

The [exposer entrypoint](../entrypoint/entrypoint) accepts
`--service-path=...` and optional `--overrides-path=...` (default:
`$SERVICE_PATH/overrides`). It wraps dispatch with
`np service-action exec --live-output --live-report --script=...`.
The service/link dispatcher then runs:

```text
np service workflow exec --workflow <action.yaml> --values <SERVICE_PATH/values.yaml> [--overrides <matching-override.yaml>]
```

An override is passed only if its matching workflow file exists. Paths and action
payloads must come from trusted platform configuration: dispatch uses `eval` to
execute a constructed command, and metric argument preparation also uses `eval`.

## Workflow files

Steps name a `command`, `script`, or nested `workflow`. Existing overlays use
`before`/`after` anchors to insert steps into external workflows; those names must
match the installed base implementation. Exposer `include` files modify inherited
steps by name, while `action: skip` removes selected work from refresh.

[`workflow.schema.json`](../workflow.schema.json) describes complete step shapes,
outputs, and configuration. It is not a validator for every checked-in file:
partial overlays omit `type`, and the exposer's no-op `update.yaml` has null
`steps`. Parse YAML locally, then validate the effective workflow with the actual
runner in the intended environment before changing execution behavior.

## Registering the exposer

[`configure`](../configure) creates the service specification (`service-exposer`),
link specification (`publish`), custom actions (`read`, `restore-ingress`,
`rebuild-ingress` and `refresh`), and an agent notification channel. To add an action to an existing
specification, see [restore-ingress](scope-exposer.md#restore-ingress). This changes nullplatform resources immediately.

Use an environment with authenticated `np`, `jq`, and `gomplate`, and choose:

| Variable | Required value |
| --- | --- |
| `NRN` | Target platform resource identifier; used for specification visibility and the notification channel |
| `ENVIRONMENT` | Environment selector for the agent that will execute notifications |
| `REPO_PATH` | Absolute path to the repository checkout on that agent |
| `NP_API_KEY` | API key embedded in the notification channel configuration |

After exporting those values, run from a checkout with the same templates:

```bash
./configure
```

The working directory matters: the script uses relative `specs/` paths. It checks
only `NRN`, `ENVIRONMENT`, and `REPO_PATH` for presence; verify `NP_API_KEY` and CLI
authentication separately. Notification execution also needs the feature-specific
dependencies described in the [exposer guide](scope-exposer.md).

Registration is a series of create operations, with no lookup/update strategy or
rollback. A failed run can leave partially registered resources; inspect them
before retrying. Rendered files are removed after successful steps, but failures
can leave files behind, including a notification configuration containing the
API key. Do not commit rendered specifications or credentials.

Record the returned IDs and set each consuming bundle's `LINK_SPECIFICATION_ID`
to the newly registered **link specification** ID in
[`custom-scope-override/values.yaml`](../custom-scope-override/values.yaml); it is
environment-specific configuration. Registration does not update that file or
install overrides into base workflows.

## Validation

Use `bash -n <script>` for shell syntax, `jq empty <file.json>` for JSON examples
and the workflow schema, and `yq eval '.' <file.yaml>` for YAML parsing. Registration
JSON templates can be rendered with placeholder environment variables and piped
to `jq empty` without running `configure`.

For documentation changes, also check relative links and `git diff --check`.
These checks need no cloud calls. Real workflow execution may patch platform
services, Kubernetes workloads, IAM-derived configuration, or DNS; example
notifications are illustrations, not isolated test fixtures.
