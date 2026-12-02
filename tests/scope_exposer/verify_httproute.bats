#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

ROUTE_CALL='get httproute -n apps exposer-svc-1-L1 -o json'
LINK_ROUTES_CALL='get httproute -A -l link_id=L1 -o json'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/verify_httproute"
  export LINK_ID=L1 ROUTE_NAME=exposer-svc-1-L1 ROUTE_NAMESPACE=apps ROUTE_ACTION=apply
  export HTTPROUTE_WAIT_SECONDS=10 HTTPROUTE_CHECK_INTERVAL=5
}

# route_status <generation> <conditions JSON, one per parent> ...
route_status() {
  local generation="$1"
  shift
  jq -nc --argjson generation "$generation" '{
    metadata: {name: "exposer-svc-1-L1", namespace: "apps", generation: 2},
    spec: {parentRefs: [{name: "gateway-public", namespace: "gateways"}]},
    status: {parents: [$ARGS.positional[] | fromjson | {parentRef: {name: "gateway-public", namespace: "gateways"}, conditions: map(. + {observedGeneration: $generation})}]}
  }' --args "$@"
}

ACCEPTED='{"type":"Accepted","status":"True","reason":"Accepted","message":"Route was valid"}'
RESOLVED='{"type":"ResolvedRefs","status":"True","reason":"ResolvedRefs","message":"All references resolved"}'
NOT_RESOLVED='{"type":"ResolvedRefs","status":"False","reason":"BackendNotFound","message":"service d-101-600 not found"}'
WAIT_LINE='Waiting up to 10s for HTTPRoute apps/exposer-svc-1-L1 to be Accepted'

@test "Accepted and ResolvedRefs of the current generation pass" {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 2 "[$ACCEPTED,$RESOLVED]")"

  run_step "$SCRIPT"

  assert_next
  assert_output <<EOF
$WAIT_LINE
✅ HTTPRoute apps/exposer-svc-1-L1 Accepted with resolved backends
NEXT
EOF
}

@test "a status of an older generation is not trusted" {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 1 "[$ACCEPTED,$RESOLVED]")"
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 2 "[$ACCEPTED,$RESOLVED]")"

  run_step "$SCRIPT"

  assert_next
  assert_output <<EOF
$WAIT_LINE
Waiting for gateways/gateway-public (Accepted=Unknown, ResolvedRefs=Unknown) (0s/10s)
✅ HTTPRoute apps/exposer-svc-1-L1 Accepted with resolved backends
NEXT
EOF
}

@test "Accepted=False fails at once with the reason" {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 2 '[{"type":"Accepted","status":"False","reason":"NotAllowedByListeners","message":"hostname does not match"}]')"

  run_step "$SCRIPT"

  assert_no_next
  assert_output <<EOF
$WAIT_LINE
❌ HTTPRoute apps/exposer-svc-1-L1 rejected by gateway gateways/gateway-public (Accepted=False, NotAllowedByListeners: hostname does not match)
EOF
}

@test "ResolvedRefs=False fails even when Accepted" {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 2 "[$ACCEPTED,$NOT_RESOLVED]")"

  run_step "$SCRIPT"

  assert_no_next
  assert_output <<EOF
$WAIT_LINE
❌ HTTPRoute apps/exposer-svc-1-L1 has unresolved backends on gateway gateways/gateway-public (ResolvedRefs=False, BackendNotFound: service d-101-600 not found)
EOF
}

@test "no status within the wait fails" {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(route_status 2)"

  run_step "$SCRIPT"

  assert_no_next
  assert_output <<EOF
$WAIT_LINE
Waiting for gateways/gateway-public (Accepted=Unknown, ResolvedRefs=Unknown) (0s/10s)
Waiting for gateways/gateway-public (Accepted=Unknown, ResolvedRefs=Unknown) (5s/10s)
Waiting for gateways/gateway-public (Accepted=Unknown, ResolvedRefs=Unknown) (10s/10s)
❌ HTTPRoute apps/exposer-svc-1-L1 was not Accepted within 10s
EOF
}

@test "a route that cannot be read is retried until the wait ends" {
  mock_on kubectl "$ROUTE_CALL" --rc 1 --stderr 'Error from server (NotFound)'

  run_step "$SCRIPT"

  assert_no_next
  [[ "${lines[${#lines[@]}-1]}" == '❌ HTTPRoute apps/exposer-svc-1-L1 was not Accepted within 10s' ]] || false
}

@test "every parent must be Accepted" {
  local route
  route=$(route_status 2 "[$ACCEPTED,$RESOLVED]" | jq -c '.spec.parentRefs += [{name: "gateway-extra", namespace: "gateways"}]')
  mock_on kubectl "$ROUTE_CALL" --stdout "$route"

  run_step "$SCRIPT"

  assert_no_next
  [[ "${lines[1]}" == 'Waiting for gateways/gateway-extra (Accepted=Unknown, ResolvedRefs=Unknown) (0s/10s)' ]] || false
}

@test "delete waits until the link has no route" {
  export ROUTE_ACTION=delete
  mock_on kubectl "$LINK_ROUTES_CALL" --stdout '{"items":[{"metadata":{"namespace":"apps","name":"exposer-svc-1-L1"}}]}'
  mock_on kubectl "$LINK_ROUTES_CALL" --stdout '{"items":[]}'

  run_step "$SCRIPT"

  assert_next
  assert_output <<EOF
Waiting for apps/exposer-svc-1-L1 to be deleted (0s/10s)
✅ Link L1 has no HTTPRoute left
NEXT
EOF
}

@test "delete fails if the route is still there when the wait ends" {
  export ROUTE_ACTION=delete
  mock_on kubectl "$LINK_ROUTES_CALL" --stdout '{"items":[{"metadata":{"namespace":"apps","name":"exposer-svc-1-L1"}}]}'

  run_step "$SCRIPT"

  assert_no_next
  [[ "${lines[${#lines[@]}-1]}" == '❌ The HTTPRoutes of link L1 were not deleted within 10s' ]] || false
}

@test "a False entry is not hidden by a True one for the same gateway" {
  local route
  route=$(route_status 2 "[$ACCEPTED,$RESOLVED]" | jq -c --argjson rejected '{"type":"Accepted","status":"False","reason":"NotAllowedByListeners","message":"no listener","observedGeneration":2}' \
    '.status.parents += [{parentRef: {name: "gateway-public", namespace: "gateways", sectionName: "http"}, conditions: [$rejected]}]')
  mock_on kubectl "$ROUTE_CALL" --stdout "$route"

  run_step "$SCRIPT"

  assert_no_next
}
