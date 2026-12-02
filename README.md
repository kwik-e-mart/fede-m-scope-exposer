# Scope exposer

Publishes the paths of several Kubernetes scopes under one domain, through a
nullplatform service (`service-exposer`) and one link (`publish`) per scope.

| Path | Content |
| --- | --- |
| `entrypoint/`, `workflows/`, `scripts/`, `specs/`, `templates/`, `values.yaml` | Exposer service and link actions |
| `custom-scope-override/` | Kubernetes scope overrides, including the exposer sync on deployments |
| `tests/` | bats suite: `tests/run` (needs `bats`, `jq`, `yq` v4) |

| Guide | Topic |
| --- | --- |
| [Scope exposer](docs/scope-exposer.md) | Actions, path ownership, verification, recovery actions, diagnosis |
| [Scope overrides](docs/scope-overrides.md) | Deployment hooks, anchors, exposer sync, reference guard |
| [Runtime and registration](docs/runtime.md) | Runner contract and `configure` |
| [Tests](tests/README.md) | How to run the suite |
