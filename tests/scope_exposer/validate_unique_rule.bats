#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

ROUTES_CALL='get httproute -A -o json'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/validate_unique_rule"
  export LINK_ID=L1 SERVICE_DOMAIN=api.example.com
  export GATEWAY_NAME=gateway-public GATEWAY_NAMESPACE=gateways
  export RULE_PATHS='["/disputes","/claims/"]' PREVIOUS_RULE_PATHS='[]'
  export CONTEXT='{"service":{"attributes":{"rules":[{"path":"/orders","scope":"orders"}]}}}'
}

routes_are() {
  mock_on kubectl "$ROUTES_CALL" --stdout "$(jq -nc '{items: $ARGS.positional | map(fromjson)}' --args "$@")"
}

# route <name> <path> [hostnames] [gateway] [link_id] [match type]
route() {
  jq -nc --arg name "$1" --arg path "$2" --argjson hosts "${3:-[\"api.example.com\"]}" \
    --arg gateway "${4:-gateway-public}" --arg link "${5:-L9}" --arg type "${6:-PathPrefix}" '{
    metadata: {name: $name, namespace: "apps", labels: {link_id: $link}},
    spec: {
      parentRefs: [{name: $gateway, namespace: "gateways"}],
      hostnames: $hosts,
      rules: [{matches: [{path: {type: $type, value: $path}}], backendRefs: [{name: "svc", port: 80}]}]
    }
  }'
}

@test "no other route on the host and gateway passes" {
  routes_are "$(route other /disputes '["other.example.com"]')" "$(route nested /disputes/v2)"

  run_step "$SCRIPT"

  assert_next
}

@test "the same path on the same host and gateway is a collision" {
  routes_are "$(route other /disputes)"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: these paths are already routed for api.example.com on gateway gateways/gateway-public: /disputes (HTTPRoute apps/other)'
}

@test "a trailing slash does not hide a collision" {
  routes_are "$(route other /claims)"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: these paths are already routed for api.example.com on gateway gateways/gateway-public: /claims (HTTPRoute apps/other)'
}

@test "an Exact match on the same path is a collision" {
  routes_are "$(route other /disputes '["api.example.com"]' gateway-public L9 Exact)"

  run_step "$SCRIPT"

  assert_no_next
}

@test "a wildcard hostname or a route without hostnames collides" {
  routes_are "$(route wildcard /disputes '["*.example.com"]')" "$(route any-host /claims '[]')"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: these paths are already routed for api.example.com on gateway gateways/gateway-public: /claims (HTTPRoute apps/any-host), /disputes (HTTPRoute apps/wildcard)'
}

@test "a wildcard for a deeper subdomain does not collide" {
  routes_are "$(route wildcard /disputes '["*.api.example.com"]')"

  run_step "$SCRIPT"

  assert_next
}

@test "a route without matches takes / and collides only with /" {
  export RULE_PATHS='["/"]'
  routes_are "$(jq -nc '{metadata: {name: "catch-all", namespace: "apps", labels: {}}, spec: {parentRefs: [{name: "gateway-public", namespace: "gateways"}], hostnames: ["api.example.com"], rules: [{backendRefs: [{name: "x"}]}]}}')"

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: these paths are already routed for api.example.com on gateway gateways/gateway-public: / (HTTPRoute apps/catch-all)'
}

@test "another gateway does not collide" {
  routes_are "$(route private /disputes '["api.example.com"]' gateway-internal)"

  run_step "$SCRIPT"

  assert_next
}

@test "the link's own route is not a collision" {
  routes_are "$(route exposer-svc-1-L1 /disputes '["api.example.com"]' gateway-public L1)"

  run_step "$SCRIPT"

  assert_next
}

@test "a path registered by another scope fails before reading the cluster" {
  export RULE_PATHS='["/orders"]'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: these paths are already published by another scope: /orders (scope orders)'
  assert_calls ''
}

@test "a path declared twice fails" {
  export RULE_PATHS='["/disputes","/disputes"]'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: the link declares the same path more than once: /disputes'
}

@test "failing to list the routes fails" {
  mock_on kubectl "$ROUTES_CALL" --rc 1 --stderr 'Forbidden'

  run_step "$SCRIPT"

  assert_no_next
  assert_output $'Forbidden\nError: could not list the HTTPRoutes to check path collisions'
}

@test "an unreadable route list fails" {
  mock_on kubectl "$ROUTES_CALL" --stdout 'not json'

  run_step "$SCRIPT"

  assert_no_next
  assert_output 'Error: could not read the HTTPRoutes to check path collisions'
}
