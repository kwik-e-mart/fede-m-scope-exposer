#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

NS=nullplatform
SCOPE=101
MAIN_BACKEND='{"name":"d-101-500","port":{"number":8080}}'
EXTRA_BACKEND='{"name":"d-101-500-http-9090","port":{"number":9090}}'
DECOY_BACKEND='{"name":"no-existe","port":{"number":80}}'

setup() {
  setup_common
  export K8S_NAMESPACE="$NS" SCOPE_ID="$SCOPE"
  STEP="$REPO_ROOT/scripts/build_rule"
}

ingress() {
  jq -nc --arg name "$1" --argjson service "$2" '{
    metadata: {name: $name, labels: {scope_id: "101"}, annotations: {}},
    spec: {rules: [{http: {paths: [{path: "/", backend: {service: $service}}]}}]}
  }'
}

scope_ingresses() {
  jq -n '{kind: "List", items: ($ARGS.positional | map(fromjson))}' --args "$@" > "$TEST_TMP/scope.json"
  mock_on kubectl "get ingress -n $NS -l scope_id=$SCOPE -o json" --stdout-file "$TEST_TMP/scope.json"
}

build_rule() {
  run bash -c "source '$STEP' && jq -c .service <<<\"\$SCOPE_RULE\""
  [[ "$status" -eq 0 ]] || false
}

@test "the main ingress wins over an additional port that sorts before it" {
  scope_ingresses "$(ingress k-8-s-disputes-101-http-9090-internet-facing "$EXTRA_BACKEND")" "$(ingress k-8-s-disputes-101-internet-facing "$MAIN_BACKEND")"

  build_rule

  assert_output <<EOF
Found ingress k-8-s-disputes-101-internet-facing for scope $SCOPE. Publishing the backend service configuration
$MAIN_BACKEND
EOF
}

@test "the main ingress wins over another ingress labeled with the scope" {
  scope_ingresses "$(ingress a-decoy "$DECOY_BACKEND")" "$(ingress k-8-s-disputes-101-internal "$MAIN_BACKEND")"

  build_rule

  assert_output <<EOF
Found ingress k-8-s-disputes-101-internal for scope $SCOPE. Publishing the backend service configuration
$MAIN_BACKEND
EOF
}

@test "a single ingress with another naming scheme is used without a warning" {
  scope_ingresses "$(ingress a-decoy "$DECOY_BACKEND")"

  build_rule

  assert_output <<EOF
Found ingress a-decoy for scope $SCOPE. Publishing the backend service configuration
$DECOY_BACKEND
EOF
}

@test "without a main ingress among several the first one is used with a warning" {
  scope_ingresses "$(ingress a-decoy "$DECOY_BACKEND")" "$(ingress b-decoy "$EXTRA_BACKEND")"

  build_rule

  assert_output <<EOF
⚠ No ingress of scope $SCOPE is named k-8-s-<scope>-$SCOPE-<visibility>; using a-decoy
Found ingress a-decoy for scope $SCOPE. Publishing the backend service configuration
$DECOY_BACKEND
EOF
}

@test "an unparseable ingress list fails instead of publishing response-404" {
  mock_on kubectl "get ingress -n $NS -l scope_id=$SCOPE -o json" --stdout 'not json'

  run bash -c "source '$STEP' && echo NEXT"

  [[ "$status" -ne 0 ]] || false
  assert_output "Error: invalid ingress list for scope $SCOPE"
}

@test "a scope without ingress publishes response-404" {
  scope_ingresses

  build_rule

  assert_output <<EOF
There is no ingress for scope $SCOPE. Publishing the rule with an empty backend
{"name":"response-404","port":{"name":"use-annotation"}}
EOF
}
