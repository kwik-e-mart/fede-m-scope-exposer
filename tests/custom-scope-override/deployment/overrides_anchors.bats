#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../../helpers/common'
load '../../helpers/workflows'

KNOWN_BROKEN_ANCHORS=(
  "rollback setup_node_affinity after: setup_cloudwatch_logs"
  "switch_traffic setup_cloudwatch_logs after: build_datadog_environment"
)

setup() {
  setup_common
}

override_names() {
  local file
  for file in "$OVERRIDE_WORKFLOWS"/*.yaml; do
    basename "$file" .yaml
  done
}

is_known_broken() {
  local entry
  for entry in "${KNOWN_BROKEN_ANCHORS[@]}"; do
    if [[ "$entry" == "$1" ]]; then
      return 0
    fi
  done
  return 1
}

unexpected_missing_anchors() {
  local ref="$1" name="$2" anchor
  while IFS= read -r anchor; do
    if [[ -n "$anchor" ]] && ! is_known_broken "$name $anchor"; then
      echo "$ref $name $anchor"
    fi
  done < <(missing_anchors "$@")
}

step_index() {
  local wanted="$1" index=0 name
  while IFS= read -r name; do
    if [[ "$name" == "$wanted" ]]; then
      echo "$index"
      return 0
    fi
    index=$((index + 1))
  done
  echo "step $wanted not found" >&2
  return 1
}

@test "every override has a base workflow fixture for each Spin ref" {
  local ref name
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    for name in $(override_names); do
      [[ -f "$SCOPES_FIXTURES/$ref/$name.yaml" ]] || false
    done
  done
}

@test "every before/after anchor exists in the base or an earlier override step" {
  local ref name offenders=""
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    for name in $(override_names); do
      offenders+=$(unexpected_missing_anchors "$ref" "$name")$'\n'
    done
  done
  if [[ -n "${offenders//$'\n'/}" ]]; then
    printf 'anchors not found:\n%s\n' "$offenders" >&2
    return 1
  fi
}

@test "known broken anchors are still broken" {
  local ref entry name
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    for entry in "${KNOWN_BROKEN_ANCHORS[@]}"; do
      name="${entry%% *}"
      missing_anchors "$ref" "$name" | grep -qxF -- "${entry#* }" || false
    done
  done
}

@test "an invented anchor fails the check" {
  cp "$OVERRIDE_WORKFLOWS/finalize.yaml" "$TEST_TMP/finalize.yaml"
  yq -i '.steps += [{"name": "invented", "type": "script", "file": "x", "after": "apply trafic"}]' "$TEST_TMP/finalize.yaml"

  run unexpected_missing_anchors v1.16.0 finalize "$TEST_TMP/finalize.yaml"

  assert_output 'v1.16.0 finalize invented after: apply trafic'
}

@test "the anchor check replicates the engine order" {
  printf 'steps:\n  - {name: a, after: build context}\n  - {name: b, before: build context}\n  - {name: c, after: a}\n  - {name: d}\n' > "$TEST_TMP/order.yaml"

  run resolved_step_names v1.16.0 delete "$TEST_TMP/order.yaml"

  assert_output <<'EOF'
load logging
assume role
b
build context
a
c
delete ingress finalizer
route traffic
build deployment
delete deployment
d
EOF
}

@test "finalize and rollback synchronize the exposer before deleting the deployment" {
  local ref name steps sync delete
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    for name in finalize rollback; do
      steps=$(resolved_step_names "$ref" "$name")
      sync=$(step_index sync_exposer <<<"$steps")
      delete=$(step_index "delete deployment" <<<"$steps")
      (( sync < delete )) || false
    done
    for name in finalize rollback; do
      steps=$(resolved_step_names "$ref" "$name")
      (( $(step_index "apply traffic" <<<"$steps") < $(step_index sync_exposer <<<"$steps") )) || false
    done
  done
}

@test "delete synchronizes the exposer after deleting the deployment, so its path falls back to 404" {
  local ref steps
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    steps=$(resolved_step_names "$ref" delete)
    (( $(step_index sync_exposer <<<"$steps") > $(step_index "delete deployment" <<<"$steps") )) || false
    (( $(step_index verify_unreferenced_versions <<<"$steps") < $(step_index "delete deployment" <<<"$steps") )) || false
  done
}

@test "only delete marks the sync as running after the delete" {
  run yq -N '.steps[] | select(.name == "sync_exposer") | .configuration.EXPOSER_SYNC_AFTER_DELETE // "unset"' \
    "$OVERRIDE_WORKFLOWS/finalize.yaml" "$OVERRIDE_WORKFLOWS/rollback.yaml" "$OVERRIDE_WORKFLOWS/delete.yaml"
  assert_output $'unset\nunset\ntrue'
}

@test "finalize and rollback sync, verify and then delete; delete verifies, deletes and then syncs" {
  local ref
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    run resolved_step_names "$ref" finalize
    assert_output <<'EOF'
load logging
assume role
build context
build_tolerations
build_datadog_annotations
build green deployment
build_datadog_environment
setup_cloudwatch_logs
setup_node_affinity
route traffic
apply traffic
build deployment
sync_exposer
verify_unreferenced_versions
delete deployment
EOF
    run resolved_step_names "$ref" rollback
    assert_output <<'EOF'
load logging
assume role
build context
build_tolerations
build_datadog_annotations
update blue deployment
build_datadog_environment
rollback traffic
apply traffic
build deployment
sync_exposer
verify_unreferenced_versions
delete deployment
print_deployment_error_hints
setup_node_affinity
EOF
    run resolved_step_names "$ref" delete
    assert_output <<'EOF'
load logging
assume role
build context
delete ingress finalizer
route traffic
build deployment
verify_unreferenced_versions
delete deployment
sync_exposer
EOF
  done
}

@test "verify_unreferenced_versions keeps the new version in finalize and the active one in rollback and delete" {
  run yq -N '.steps[] | select(.name == "verify_unreferenced_versions") | .configuration.VERSION_TO_KEEP' "$OVERRIDE_WORKFLOWS/finalize.yaml" "$OVERRIDE_WORKFLOWS/rollback.yaml" "$OVERRIDE_WORKFLOWS/delete.yaml"
  assert_output $'new\nactive\nactive'
}

@test "switch_traffic synchronizes the exposer right after apply traffic" {
  local ref steps
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    steps=$(resolved_step_names "$ref" switch_traffic)
    (( $(step_index sync_exposer <<<"$steps") == $(step_index "apply traffic" <<<"$steps") + 1 )) || false
  done
}

@test "no workflow sets continue_on_error" {
  run grep -rn 'continue_on_error' "$OVERRIDE_WORKFLOWS" "$SCOPES_FIXTURES"
  [[ "$status" -eq 1 ]] || false
  assert_output ''
}
