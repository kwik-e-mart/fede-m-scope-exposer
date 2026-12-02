#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

EXPOSER=k-8-s-public-api-svc-1-public
SCOPE_MAIN=k-8-s-disputes-101-internet-facing
SCOPE_EXTRA=k-8-s-disputes-101-http-9090-internet-facing

setup() {
  setup_common
  FIXTURES="$REPO_ROOT/tests/fixtures/ingress"
  source "$REPO_ROOT/scripts/ingress_service_refs"
}

ref() {
  printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4"
}

custom_ingress() {
  local action="$1" backend="${2:-}"
  if [[ -z "$backend" ]]; then
    backend='{"service":{"name":"custom-action","port":{"name":"use-annotation"}}}'
  fi
  jq -nc --arg action "$action" --argjson backend "$backend" '{
    kind: "Ingress",
    metadata: {
      name: "custom",
      annotations: (if $action == "" then {} else {"alb.ingress.kubernetes.io/actions.custom-action": $action} end)
    },
    spec: {rules: [{http: {paths: [{path: "/x", pathType: "Prefix", backend: $backend}]}}]}
  }'
}

refs_of_custom() {
  custom_ingress "$@" > "$TEST_TMP/custom.json"
  run ingress_service_refs < "$TEST_TMP/custom.json"
}

@test "scope blue-green ingress list from scopes v1.17.0 resolves bg-deployment through its annotation" {
  run ingress_service_refs < "$FIXTURES/scope-blue-green.json"

  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$SCOPE_MAIN" / d-101-500 8080)
$(ref "$SCOPE_MAIN" / d-101-600 8080)
$(ref "$SCOPE_EXTRA" /9090 d-101-500-http-9090 9090)
$(ref "$SCOPE_EXTRA" /9090 d-101-600-http-9090 9090)
EOF
}

@test "scope initial ingress list from scopes v1.17.0 emits the direct backends with port.number" {
  run ingress_service_refs < "$FIXTURES/scope-initial.json"

  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$SCOPE_MAIN" / d-101-600 8080)
$(ref "$SCOPE_EXTRA" / d-101-600-http-9090 9090)
EOF
}

@test "exposer ingress resolves bg-deployment-<scope>, direct backends by number and name, and skips response-404" {
  run ingress_service_refs < "$FIXTURES/exposer.json"

  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$EXPOSER" /disputes d-101-500 8080)
$(ref "$EXPOSER" /disputes d-101-600 8080)
$(ref "$EXPOSER" /orders d-202-700 8080)
$(ref "$EXPOSER" /grpc d-303-800 grpc)
EOF
}

@test "paths filter keeps only the listed paths" {
  run ingress_service_refs '["/orders","/grpc"]' < "$FIXTURES/exposer.json"

  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$EXPOSER" /orders d-202-700 8080)
$(ref "$EXPOSER" /grpc d-303-800 grpc)
EOF
}

@test "paths filter with no match emits nothing" {
  run ingress_service_refs '["/missing"]' < "$FIXTURES/exposer.json"

  [[ "$status" -eq 0 ]] || false
  assert_output ''
}

@test "fixed-response and redirect actions reference no service" {
  refs_of_custom '{"type":"fixed-response","fixedResponseConfig":{"statusCode":"404"}}'
  [[ "$status" -eq 0 ]] || false
  assert_output ''

  refs_of_custom '{"type":"redirect","redirectConfig":{"protocol":"HTTPS","port":"443","statusCode":"HTTP_301"}}'
  [[ "$status" -eq 0 ]] || false
  assert_output ''
}

@test "action keys are read case-insensitively like the ALB controller" {
  refs_of_custom '{"Type":"redirect","RedirectConfig":{"Protocol":"HTTPS","Port":"443","StatusCode":"HTTP_301"}}'
  [[ "$status" -eq 0 ]] || false
  assert_output ''

  refs_of_custom '{"Type":"forward","ForwardConfig":{"TargetGroups":[{"ServiceName":"d-1-2","ServicePort":"80","Weight":100}]}}'
  [[ "$status" -eq 0 ]] || false
  assert_output "$(ref custom /x d-1-2 80)"
}

@test "targetGroupARN entries are ignored and serviceName entries are kept" {
  refs_of_custom '{"type":"forward","forwardConfig":{"targetGroups":[{"targetGroupARN":"arn:aws:elasticloadbalancing:us-east-1:1:targetgroup/x/1","weight":50},{"serviceName":"d-1-2","servicePort":"80","weight":50}]}}'

  [[ "$status" -eq 0 ]] || false
  assert_output "$(ref custom /x d-1-2 80)"
}

@test "forward to a single targetGroupARN references no service" {
  refs_of_custom '{"type":"forward","targetGroupARN":"arn:aws:elasticloadbalancing:us-east-1:1:targetgroup/x/1"}'

  [[ "$status" -eq 0 ]] || false
  assert_output ''
}

@test "old forward format with top-level targetGroups is supported" {
  refs_of_custom '{"type":"forward","targetGroups":[{"serviceName":"d-1-old","servicePort":8080,"weight":100}]}'

  [[ "$status" -eq 0 ]] || false
  assert_output "$(ref custom /x d-1-old 8080)"
}

@test "defaultBackend is emitted as (default) and skipped by a paths filter" {
  jq -c '.spec.defaultBackend = {service: {name: "d-9-1", port: {number: 80}}}' "$FIXTURES/exposer.json" > "$TEST_TMP/default.json"

  run ingress_service_refs < "$TEST_TMP/default.json"
  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$EXPOSER" "(default)" d-9-1 80)
$(ref "$EXPOSER" /disputes d-101-500 8080)
$(ref "$EXPOSER" /disputes d-101-600 8080)
$(ref "$EXPOSER" /orders d-202-700 8080)
$(ref "$EXPOSER" /grpc d-303-800 grpc)
EOF

  run ingress_service_refs '["/orders"]' < "$TEST_TMP/default.json"
  [[ "$status" -eq 0 ]] || false
  assert_output "$(ref "$EXPOSER" /orders d-202-700 8080)"
}

@test "defaultBackend with use-annotation resolves its action" {
  jq -c '.spec.defaultBackend = {service: {name: "bg-deployment-101", port: {name: "use-annotation"}}} | .spec.rules = []' "$FIXTURES/exposer.json" > "$TEST_TMP/default.json"

  run ingress_service_refs < "$TEST_TMP/default.json"

  [[ "$status" -eq 0 ]] || false
  assert_output <<EOF
$(ref "$EXPOSER" "(default)" d-101-500 8080)
$(ref "$EXPOSER" "(default)" d-101-600 8080)
EOF
}

@test "non-service backends are skipped" {
  refs_of_custom "" '{"resource":{"apiGroup":"k8s.example.com","kind":"StorageBucket","name":"static"}}'

  [[ "$status" -eq 0 ]] || false
  assert_output ''
}

@test "a referenced annotation that does not exist is an error" {
  refs_of_custom ""

  [[ "$status" -eq 1 ]] || false
  assert_output 'ingress custom: annotation alb.ingress.kubernetes.io/actions.custom-action does not exist'
}

@test "a referenced annotation that is not valid JSON is an error" {
  refs_of_custom '{"type":"forward",'

  [[ "$status" -eq 1 ]] || false
  assert_output 'ingress custom: annotation alb.ingress.kubernetes.io/actions.custom-action is not valid JSON'
}

@test "a referenced annotation with an unknown action type is an error" {
  refs_of_custom '{"type":"authenticate-oidc"}'

  [[ "$status" -eq 1 ]] || false
  assert_output 'ingress custom: annotation alb.ingress.kubernetes.io/actions.custom-action has unsupported action type authenticate-oidc'
}

@test "input that is not JSON is an error" {
  run ingress_service_refs <<<"not json"

  [[ "$status" -eq 1 ]] || false
  assert_output 'the ingress to read references from is not valid JSON'
}

@test "an invalid paths argument is an error" {
  run ingress_service_refs 'not-json' < "$FIXTURES/exposer.json"

  [[ "$status" -eq 1 ]] || false
  assert_output 'invalid paths filter not-json: expected a JSON array of paths'

  run ingress_service_refs '"/orders"' < "$FIXTURES/exposer.json"

  [[ "$status" -eq 1 ]] || false
  assert_output 'invalid paths filter "/orders": expected a JSON array of paths'
}

@test "JSON that is not an ingress is an error" {
  run ingress_service_refs <<<'{"kind":"Ingress","metadata":{"name":"x"},"spec":{"rules":"x"}}'

  [[ "$status" -eq 1 ]] || false
  assert_output 'the ingress to read references from is not an Ingress or an Ingress list'
}

@test "an empty ingress list emits nothing" {
  run ingress_service_refs <<<'{"apiVersion":"v1","kind":"List","items":[]}'

  [[ "$status" -eq 0 ]] || false
  assert_output ''
}
