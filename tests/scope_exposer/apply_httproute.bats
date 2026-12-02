#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

LINK_ROUTES_CALL='get httproute -A -l link_id=L1 -o json'

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/apply_httproute"
  export LINK_ID=L1 ROUTE_NAME=exposer-svc-1-L1 ROUTE_NAMESPACE=apps ROUTE_FILE="$TEST_TMP/route.yaml"
  mock_on kubectl 'apply -f *' --stdout 'httproute.gateway.networking.k8s.io/exposer-svc-1-L1 configured'
  mock_on kubectl 'delete httproute *'
}

link_routes_are() {
  mock_on kubectl "$LINK_ROUTES_CALL" --stdout "$(jq -nc '{items: [$ARGS.positional[] | split("/") | {metadata: {namespace: .[0], name: .[1]}}]}' --args "$@")"
}

@test "apply applies the route and keeps it" {
  export ROUTE_ACTION=apply
  link_routes_are apps/exposer-svc-1-L1

  run_step "$SCRIPT"

  assert_next
  assert_calls <<EOF
kubectl $LINK_ROUTES_CALL
kubectl apply -f $ROUTE_FILE
EOF
}

@test "apply deletes a route the link left in another namespace" {
  export ROUTE_ACTION=apply
  link_routes_are old/exposer-svc-1-L1

  run_step "$SCRIPT"

  assert_next
  assert_calls <<EOF
kubectl $LINK_ROUTES_CALL
kubectl apply -f $ROUTE_FILE
kubectl delete httproute -n old exposer-svc-1-L1 --ignore-not-found
EOF
}

@test "delete removes every route of the link" {
  export ROUTE_ACTION=delete
  link_routes_are apps/exposer-svc-1-L1

  run_step "$SCRIPT"

  assert_next
  assert_output <<EOF
Deleting HTTPRoute apps/exposer-svc-1-L1 of link L1
NEXT
EOF
  assert_calls <<EOF
kubectl $LINK_ROUTES_CALL
kubectl delete httproute -n apps exposer-svc-1-L1 --ignore-not-found
EOF
}

@test "delete without routes does nothing" {
  export ROUTE_ACTION=delete
  link_routes_are

  run_step "$SCRIPT"

  assert_next
  assert_output $'Link L1 has no HTTPRoute to delete\nNEXT'
}

@test "failing to list the link routes fails before applying" {
  export ROUTE_ACTION=apply
  mock_on kubectl "$LINK_ROUTES_CALL" --rc 1 --stderr 'Forbidden'

  run_step "$SCRIPT"

  assert_no_next
  assert_calls "kubectl $LINK_ROUTES_CALL"
}

@test "a failed apply fails without deleting anything" {
  export ROUTE_ACTION=apply
  link_routes_are old/exposer-svc-1-L1
  mock_reset kubectl 'apply -f *'
  mock_on kubectl 'apply -f *' --rc 1 --stderr 'admission webhook denied the request'

  run_step "$SCRIPT"

  assert_no_next
  assert_calls <<EOF
kubectl $LINK_ROUTES_CALL
kubectl apply -f $ROUTE_FILE
EOF
}
