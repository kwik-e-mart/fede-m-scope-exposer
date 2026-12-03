#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

SERVICE_READ='service read --id svc-1 --format json'
ENTITY_NRN='organization=1:account=2:namespace=3:application=4'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/update_service"
  export SERVICE_ID=svc-1
  export SCOPE_SLUG=runbook
  export PREVIOUS_RULE_PATHS='[]'
  export CONTEXT
  CONTEXT=$(jq -nc --arg nrn "$ENTITY_NRN:scope=101" '{
    entity_nrn: $nrn,
    service: {id: "svc-1", attributes: {domain: "api.example.com", rules: [{path: "/runbook-c1", scope: "runbook"}]}}
  }')
  mock_on np 'service patch *' --stdout '{}'
}

service_with_rules() {
  mock_on np "$SERVICE_READ" --stdout "$(jq -nc --argjson rules "$1" '{id: "svc-1", attributes: {domain: "api.example.com", rules: $rules}}')"
}

patched_body() {
  sed -n '/^np service patch /,$p' "$CALLS_FILE" | sed '1s/^np service patch --id svc-1 --body //' | jq -c .
}

expected_body() {
  jq -nc --argjson rules "$1" --arg nrn "$ENTITY_NRN" '{attributes: {domain: "api.example.com", rules: $rules}, entity_nrn: $nrn}'
}

@test "sync keeps a rule another action added after the context was captured" {
  export ACTION=sync RULE_PATHS='["/runbook-c2"]'
  service_with_rules '[{"path":"/runbook-c1","scope":"runbook"},{"path":"/other","scope":"other"}]'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(expected_body '[{"path":"/runbook-c1","scope":"runbook"},{"path":"/other","scope":"other"},{"path":"/runbook-c2","scope":"runbook"}]')" "$(patched_body)"
}

@test "sync replaces the link's previous paths on the current rules" {
  export ACTION=sync RULE_PATHS='["/runbook-c3"]' PREVIOUS_RULE_PATHS='["/runbook-c2"]'
  service_with_rules '[{"path":"/runbook-c2","scope":"runbook"},{"path":"/other","scope":"other"}]'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(expected_body '[{"path":"/other","scope":"other"},{"path":"/runbook-c3","scope":"runbook"}]')" "$(patched_body)"
}

@test "sync does not resurrect a path an unlink removed after the context was captured" {
  export ACTION=sync RULE_PATHS='["/runbook-c2"]'
  service_with_rules '[]'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(expected_body '[{"path":"/runbook-c2","scope":"runbook"}]')" "$(patched_body)"
}

@test "remove keeps a rule another action added after the context was captured" {
  export ACTION=remove RULE_PATHS='["/runbook-c1"]'
  service_with_rules '[{"path":"/runbook-c1","scope":"runbook"},{"path":"/runbook-c2","scope":"runbook"}]'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(expected_body '[{"path":"/runbook-c2","scope":"runbook"}]')" "$(patched_body)"
}

@test "remove does not resurrect a path another action removed after the context was captured" {
  export ACTION=remove RULE_PATHS='["/runbook-c2"]'
  service_with_rules '[{"path":"/runbook-c2","scope":"runbook"}]'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(expected_body '[]')" "$(patched_body)"
}

@test "a failed service read fails without patching" {
  export ACTION=sync RULE_PATHS='["/runbook-c2"]'
  mock_on np "$SERVICE_READ" --rc 1 --stderr 'Error: service read failed'

  run_step "$SCRIPT"

  assert_no_next
  assert_output <<EOF
Error: service read failed
Error: could not read service svc-1 to update its rules; the service was not patched
EOF
  assert_calls "np $SERVICE_READ"
}

@test "an invalid service read fails without patching" {
  export ACTION=remove RULE_PATHS='["/runbook-c1"]'
  mock_on np "$SERVICE_READ" --stdout 'not json'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: could not read service svc-1 to update its rules; the service was not patched'
  assert_calls "np $SERVICE_READ"
}

@test "rebuild replaces the rules on the current attributes" {
  export ACTION=rebuild REBUILT_RULES='[{"path":"/orders","scope":"orders"}]'
  mock_on np "$SERVICE_READ" --stdout '{"id": "svc-1", "attributes": {"domain": "api.example.com", "visibility": "internal", "rules": [{"path": "/stale", "scope": "old"}]}}'

  run_step "$SCRIPT"

  assert_next
  assert_same body "$(jq -nc --arg nrn "$ENTITY_NRN" '{attributes: {domain: "api.example.com", visibility: "internal", rules: [{path: "/orders", scope: "orders"}]}, entity_nrn: $nrn}')" "$(patched_body)"
}
