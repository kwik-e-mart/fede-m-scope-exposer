#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

SCOPE_ROUTES_CALL='get httproute -A -l scope_id=101 -o json'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/build_httproute"
  export OUTPUT_DIR="$TEST_TMP/output"
  export SERVICE_ID=svc-1 SERVICE_NAME=public-api LINK_ID=L1 SCOPE_ID=101
  export SERVICE_DOMAIN=api.example.com ROUTE_NAME=exposer-svc-1-L1
  export GATEWAY_NAME=gateway-public GATEWAY_NAMESPACE=gateways
  export RULE_PATHS='["/disputes","/claims"]'
}

scope_routes_are() {
  mock_on kubectl "$SCOPE_ROUTES_CALL" --stdout "$(jq -nc '{items: $ARGS.positional | map(fromjson)}' --args "$@")"
}

scope_route() {
  local name="$1" backends="$2" labels="${3:-}"
  [[ -n "$labels" ]] || labels='{}'
  jq -nc --arg name "$name" --argjson backends "$backends" --argjson labels "$labels" '{
    metadata: {name: $name, namespace: "apps", labels: ({scope_id: "101"} + $labels)},
    spec: {rules: [{backendRefs: $backends}]}
  }'
}

BLUE_GREEN='[{"group":"","kind":"Service","name":"d-101-500","port":8080,"weight":80},{"group":"","kind":"Service","name":"d-101-600","port":8080,"weight":20}]'

rendered() {
  jq -c "$1" "$OUTPUT_DIR/httproute-L1.json"
}

@test "the link route copies the scope's backends and weights and matches every path" {
  scope_routes_are "$(scope_route k-8-s-disputes-101-internet-facing "$BLUE_GREEN")"

  run_step "$SCRIPT"

  assert_next
  assert_same backends "$BLUE_GREEN" "$(rendered '.spec.rules[0].backendRefs')"
  assert_same matches '[{"path":{"type":"PathPrefix","value":"/disputes"}},{"path":{"type":"PathPrefix","value":"/claims"}}]' "$(rendered '.spec.rules[0].matches')"
  assert_same metadata '{"name":"exposer-svc-1-L1","namespace":"apps","labels":{"nullplatform":"true","service":"public-api","service_id":"svc-1","link_id":"L1","exposer_scope_id":"101"}}' "$(rendered '.metadata')"
  assert_same parents '[{"group":"gateway.networking.k8s.io","kind":"Gateway","name":"gateway-public","namespace":"gateways"}]' "$(rendered '.spec.parentRefs')"
  assert_same hostnames '["api.example.com"]' "$(rendered '.spec.hostnames')"
}

@test "the route action is apply in the route's namespace" {
  scope_routes_are "$(scope_route k-8-s-disputes-101-internet-facing "$BLUE_GREEN")"

  run bash -c "source '$SCRIPT' && echo \"\$ROUTE_ACTION \$ROUTE_NAMESPACE \$ROUTE_FILE\""

  assert_same last "apply apps $OUTPUT_DIR/httproute-L1.json" "${lines[${#lines[@]}-1]}"
}

@test "a scope without a route publishes nothing so its paths answer 404" {
  scope_routes_are
  mock_on kubectl 'get httproute -A -l link_id=L1 -o json' --stdout '{"items":[]}'

  run bash -c "source '$SCRIPT' && echo \"action=\$ROUTE_ACTION\""

  assert_output <<EOF
Scope 101 has no HTTPRoute yet: the link publishes no route, so its paths answer 404 until the scope is deployed
action=delete
EOF
  [[ ! -e "$OUTPUT_DIR/httproute-L1.json" ]] || false
}

@test "stable-service routes are ignored and the main route is chosen by name" {
  scope_routes_are \
    "$(scope_route disputes-stable-http-8080 '[{"name":"stable","port":8080}]' '{"nullplatform.io/stable-service":"true"}')" \
    "$(scope_route other-route '[{"name":"other","port":8080}]')" \
    "$(scope_route k-8-s-disputes-101-internet-facing "$BLUE_GREEN")"

  run_step "$SCRIPT"

  assert_next
  assert_same backends "$BLUE_GREEN" "$(rendered '.spec.rules[0].backendRefs')"
}

@test "a scope route without backends fails" {
  scope_routes_are "$(scope_route k-8-s-disputes-101-internet-facing '[]')"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: HTTPRoute apps/k-8-s-disputes-101-internet-facing of scope 101 has no backendRefs to copy'
}

@test "failing to list the scope routes fails" {
  mock_on kubectl "$SCOPE_ROUTES_CALL" --rc 1 --stderr 'Forbidden'

  run_step "$SCRIPT"

  assert_no_next
  assert_output $'Forbidden\nError: could not list the HTTPRoutes of scope 101'
}

@test "a link without paths fails before reading the cluster" {
  export RULE_PATHS='[]'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: the link does not declare any non-empty path'
  assert_calls ''
}

@test "a service without domain fails" {
  export SERVICE_DOMAIN=''

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: service svc-1 has no domain in its attributes'
}

@test "a scope that lost its route warns that the link's route is deleted" {
  scope_routes_are
  mock_on kubectl 'get httproute -A -l link_id=L1 -o json' --stdout '{"items":[{"metadata":{"namespace":"apps","name":"exposer-svc-1-L1"}}]}'

  run bash -c "source '$SCRIPT' && echo \"action=\$ROUTE_ACTION\""

  [[ "${lines[0]}" == "⚠ Scope 101 has no HTTPRoute (deleted or not deployed): deleting the link's route, its paths will answer 404" ]] || false
  [[ "${lines[${#lines[@]}-1]}" == "action=delete" ]] || false
}

@test "the s2s name <slug>-<scope_id> is the main route" {
  scope_routes_are "$(scope_route other-route '[{"name":"other","port":8080}]')" "$(scope_route echo-101 "$BLUE_GREEN")"

  run_step "$SCRIPT"

  assert_next
  assert_same backends "$BLUE_GREEN" "$(rendered '.spec.rules[0].backendRefs')"
}

@test "several routes without the scope name fail instead of guessing" {
  scope_routes_are "$(scope_route a '[{"name":"a","port":8080}]')" "$(scope_route b '[{"name":"b","port":8080}]')"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: scope 101 has 2 HTTPRoutes and none is named <scope>-101: apps/a, apps/b'
}
