#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../../helpers/common'
load '../../helpers/workflows'

SPEC=spec-exposer
NRN='organization=1:account=2:namespace=3:application=4:scope=5'
SAFE_TAIL='Las dos versiones siguen activas. Cuando el link vuelva a active, reintentá el paso o hacé rollback.'

setup() {
  setup_common
  STEP="$REPO_ROOT/custom-scope-override/deployment/sync_exposer"
  export CONTEXT="{\"scope\":{\"nrn\":\"$NRN\"}}"
  export LINK_SPECIFICATION_ID="$SPEC"
  export EXPOSER_LINK_WAIT_SECONDS=20
  unset EXPOSER_ACTION_WAIT_SECONDS
  mock_on np 'link specification action specification list*' \
    --stdout '{"results":[{"id":"spec-refresh","slug":"refresh"}]}'
  mock_on kubectl 'delete *'
}

link_is() {
  mock_on np 'link list*' --stdout "{\"results\":[{\"id\":\"L1\",\"status\":\"$1\",\"specification_id\":\"$SPEC\"}]}"
  mock_on np 'link read --id L1 *' --stdout "{\"id\":\"L1\",\"status\":\"$1\"}"
}

refresh_ends() {
  mock_on np 'link action create --linkId L1 *' --stdout '{"id":"action-L1","status":"pending"}'
  mock_on np 'link action read --linkId L1 --id action-L1*' --stdout "{\"id\":\"action-L1\",\"status\":\"$1\"}"
}

stub_step() {
  local file="$TEST_TMP/steps/${1// /_}"
  mkdir -p "$TEST_TMP/steps"
  if [[ "$1" == "delete deployment" ]]; then
    printf 'kubectl delete deployment -l deployment_id=green\n' > "$file"
  else
    printf 'echo "step %s"\n' "$1" > "$file"
  fi
  echo "$file"
}

run_resolved_workflow() {
  local ref="$1" name="$2" step files=()
  while IFS= read -r step; do
    if [[ "$step" == sync_exposer ]]; then
      files+=("$STEP")
    else
      files+=("$(stub_step "$step")")
    fi
  done < <(resolved_step_names "$ref" "$name")
  run_step "${files[${#files[@]}-1]}" "${files[@]:0:${#files[@]}-1}"
}

HEADER="LINK SPECIFICATION ID: $SPEC, SCOPE_NRN: $NRN"
PUBLIC='El scope es público, sincronizando el ingress público'
LIST_CALL="np link list --nrn $NRN --limit 200 --format json"

rollback_steps_before_sync() {
  cat <<'EOF'
step load logging
step assume role
step build context
step build_tolerations
step build_datadog_annotations
step update blue deployment
step build_datadog_environment
step setup_cloudwatch_logs
step rollback traffic
step apply traffic
step build deployment
EOF
}

stuck_output() {
  cat <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado updating
Link L1 en estado updating a los 0s
Link L1 en estado updating a los 5s
Link L1 en estado updating a los 10s
Link L1 en estado updating a los 15s
Link L1 en estado updating a los 20s
❌ No se pudo sincronizar el exposer (link L1 en estado updating; tope de 20s (EXPOSER_LINK_WAIT_SECONDS) vencido). $SAFE_TAIL
EOF
}

stuck_calls() {
  cat <<EOF
$LIST_CALL
np link read --id L1 --format json
$(for i in 1 2 3 4; do echo 'sleep 5'; echo 'np link read --id L1 --format json'; done)
EOF
}

@test "stuck link in switch traffic fails and the next step never deletes" {
  link_is updating
  printf 'kubectl delete deployment -l deployment_id=blue\n' > "$TEST_TMP/next"

  run_step "$TEST_TMP/next" "$STEP"

  assert_no_next
  assert_output "$(stuck_output)"
  assert_calls "$(stuck_calls)"
}

@test "rollback with a stuck link fails before delete deployment" {
  local ref
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    : > "$CALLS_FILE"
    link_is updating

    run_resolved_workflow "$ref" rollback

    assert_no_next
    assert_output <<EOF
$(rollback_steps_before_sync)
$(stuck_output)
EOF
    assert_calls "$(stuck_calls)"
  done
}

@test "retried rollback with an active link synchronizes and then deletes" {
  local ref
  for ref in "${SPIN_SCOPES_REFS[@]}"; do
    : > "$CALLS_FILE"
    link_is active
    refresh_ends success

    run_resolved_workflow "$ref" rollback

    assert_next
    assert_output <<EOF
$(rollback_steps_before_sync)
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado success a los 0s
✅ Ingress público sincronizado para el link L1
step verify_unreferenced_versions
step print_deployment_error_hints
NEXT
EOF
    assert_calls <<EOF
$LIST_CALL
np link specification action specification list --linkSpecificationId $SPEC --format json
np link action create --linkId L1 --body {"name": "refresh", "parameters": {}, "specification_id": "spec-refresh"} --format json
np link action read --linkId L1 --id action-L1 --format json
kubectl delete deployment -l deployment_id=green
EOF
  done
}

@test "expired wait names the link, its state and the limit" {
  link_is updating

  run_step "$STEP"

  assert_no_next
  assert_output "$(stuck_output)"
}

@test "invalid link state uses the safe failure message" {
  link_is failed

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado failed
❌ No se pudo sincronizar el exposer (link L1 en estado failed). $SAFE_TAIL
EOF
}

@test "failed refresh uses the safe failure message" {
  link_is active
  refresh_ends failed

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
$PUBLIC
Link L1 del exposer en estado active
Refresh action-L1 creado para el link L1
Refresh action-L1 del link L1 en estado failed a los 0s
❌ No se pudo sincronizar el exposer (link L1 en estado active; refresh action-L1 failed). $SAFE_TAIL
EOF
}

@test "link list error uses the safe failure message" {
  mock_on np 'link list*' --rc 1 --stdout '{"error": "request failed with status 500: boom"}'

  run_step "$STEP"

  assert_no_next
  assert_output <<EOF
$HEADER
No se pudieron listar los links de $NRN: {"error": "request failed with status 500: boom"}
❌ No se pudo sincronizar el exposer (no se pudieron leer los links del scope). Las dos versiones siguen activas. Reintentá el paso o hacé rollback.
EOF
}

@test "no failure message promises an automatic rollback" {
  run grep -n 'rollbacked' "$STEP"
  [[ "$status" -eq 1 ]] || false
  assert_output ''
}
