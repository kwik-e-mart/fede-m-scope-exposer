#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../helpers/common'

NS=exposer-ns

setup() {
  setup_common
  SCRIPT="$REPO_ROOT/scripts/validate_references"
  LIB="$REPO_ROOT/scripts/validate_references_lib"
  FIXTURES="$REPO_ROOT/tests/fixtures/ingress"
  export K8S_NAMESPACE="$NS"
  export OUTPUT_DIR="$TEST_TMP/output"
  mkdir -p "$OUTPUT_DIR"
  export INGRESS_FILE="$OUTPUT_DIR/ingress-svc-1-101-public.yaml"
  yq -P '.' "$FIXTURES/exposer.json" > "$INGRESS_FILE"
  export RULE_PATHS='["/disputes"]'
}

service_json() {
  local name="$1"
  shift
  local ports='[]' spec
  for spec in "$@"; do
    ports=$(jq -c --arg spec "$spec" '. + [{name: ($spec | split(":")[0]), port: ($spec | split(":")[1] | tonumber), protocol: "TCP"}]' <<<"$ports")
  done
  jq -nc --arg name "$name" --argjson ports "$ports" '{apiVersion: "v1", kind: "Service", metadata: {name: $name}, spec: {ports: $ports}}'
}

service_on() {
  mock_on kubectl "get service $1 -n $NS -o json" --stdout "$(service_json "$@")"
}

service_missing() {
  mock_on kubectl "get service $1 -n $NS -o json" --rc 1 --stderr "Error from server (NotFound): services \"$1\" not found"
}

service_api_error() {
  mock_on kubectl "get service $1 -n $NS -o json" --rc 1 --stderr 'Error from server (Forbidden): services "'"$1"'" is forbidden: User "system:serviceaccount:np:agent" cannot get resource "services"'
}

run_validator() {
  run_step "$SCRIPT"
}

library() {
  source "$LIB"
}


EXPOSER=k-8-s-public-api-svc-1-public
NOT_APPLIED='Error: the link references services that do not exist or do not expose the port. The ingress was not applied; deploy the scope and refresh the link.'
NOT_VALIDATED='The ingress was not applied; retry once the cause above is fixed.'

get_service_calls() {
  local name
  for name in "$@"; do
    echo "kubectl get service $name -n $NS -o json"
  done
}

@test "blue-green link with both services alive passes" {
  service_on d-101-500 http:8080
  service_on d-101-600 http:8080

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✓ $EXPOSER /disputes → d-101-600:8080
2 service reference(s) are valid
NEXT
EOF
  assert_calls "$(get_service_calls d-101-500 d-101-600)"
}

@test "annotation serviceName that does not exist fails before apply listing path and service" {
  service_on d-101-500 http:8080
  service_missing d-101-600

  run_validator

  assert_no_next
  [[ "$status" -ne 0 ]] || false
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✗ $EXPOSER /disputes → d-101-600:8080: service does not exist in namespace $NS
1 invalid service reference(s) of 2
$NOT_APPLIED
EOF
}

@test "direct backend to a service that does not exist fails" {
  export RULE_PATHS='["/orders"]'
  service_missing d-202-700

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/orders"]
✗ $EXPOSER /orders → d-202-700:8080: service does not exist in namespace $NS
1 invalid service reference(s) of 1
$NOT_APPLIED
EOF
}

@test "service that does not expose the referenced port fails" {
  export RULE_PATHS='["/orders"]'
  service_on d-202-700 http:80

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/orders"]
✗ $EXPOSER /orders → d-202-700:8080: service does not expose port 8080
1 invalid service reference(s) of 1
$NOT_APPLIED
EOF
}

@test "port by name passes when the service has a port with that name" {
  export RULE_PATHS='["/grpc"]'
  service_on d-303-800 grpc:50051

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/grpc"]
✓ $EXPOSER /grpc → d-303-800:grpc
1 service reference(s) are valid
NEXT
EOF
}

@test "port by name fails when no service port has that name" {
  export RULE_PATHS='["/grpc"]'
  service_on d-303-800 http:50051

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/grpc"]
✗ $EXPOSER /grpc → d-303-800:grpc: service does not expose port grpc
1 invalid service reference(s) of 1
$NOT_APPLIED
EOF
}

@test "port by number matches the service port, not its name" {
  export RULE_PATHS='["/orders"]'
  service_on d-202-700 web:8080

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/orders"]
✓ $EXPOSER /orders → d-202-700:8080
1 service reference(s) are valid
NEXT
EOF
}

@test "link whose scope has no ingress (response-404) passes without querying services" {
  export RULE_PATHS='["/pending"]'

  run_validator

  assert_next
  assert_output <<'EOF'
Validating the services referenced by paths ["/pending"]
0 service reference(s) are valid
NEXT
EOF
  assert_calls ''
}

@test "response-404 without its action annotation is an error" {
  yq -i 'del(.metadata.annotations["alb.ingress.kubernetes.io/actions.response-404"])' "$INGRESS_FILE"
  export RULE_PATHS='["/pending"]'

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/pending"]
Error: could not read the service references of the ingress: ingress $EXPOSER: annotation alb.ingress.kubernetes.io/actions.response-404 does not exist
$NOT_VALIDATED
EOF
}

@test "another link with a broken reference does not block this refresh" {
  service_on d-101-500 http:8080
  service_on d-101-600 http:8080

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✓ $EXPOSER /disputes → d-101-600:8080
2 service reference(s) are valid
NEXT
EOF
  assert_calls "$(get_service_calls d-101-500 d-101-600)"
}

@test "kubectl API error fails as an error without saying the service does not exist" {
  service_on d-101-500 http:8080
  service_api_error d-101-600

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✗ $EXPOSER /disputes → d-101-600:8080: could not read service d-101-600 in namespace $NS: Error from server (Forbidden): services "d-101-600" is forbidden: User "system:serviceaccount:np:agent" cannot get resource "services"
Error: 1 of 2 service reference(s) could not be verified
$NOT_VALIDATED
EOF
}

@test "an API error together with an invalid reference counts both" {
  service_api_error d-101-500
  service_missing d-101-600

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✗ $EXPOSER /disputes → d-101-500:8080: could not read service d-101-500 in namespace $NS: Error from server (Forbidden): services "d-101-500" is forbidden: User "system:serviceaccount:np:agent" cannot get resource "services"
✗ $EXPOSER /disputes → d-101-600:8080: service does not exist in namespace $NS
Error: 1 of 2 service reference(s) could not be verified and 1 invalid
$NOT_VALIDATED
EOF
}

@test "every invalid reference is reported before failing" {
  export RULE_PATHS='["/disputes","/orders","/grpc"]'
  service_missing d-101-500
  service_on d-101-600 http:9090
  service_on d-202-700 http:8080
  service_missing d-303-800

  run_validator

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes","/orders","/grpc"]
✗ $EXPOSER /disputes → d-101-500:8080: service does not exist in namespace $NS
✗ $EXPOSER /disputes → d-101-600:8080: service does not expose port 8080
✓ $EXPOSER /orders → d-202-700:8080
✗ $EXPOSER /grpc → d-303-800:grpc: service does not exist in namespace $NS
3 invalid service reference(s) of 4
$NOT_APPLIED
EOF
}

@test "a service referenced from several paths is queried once" {
  yq -i '.spec.rules[0].http.paths += [{"path": "/disputes-v2", "pathType": "Prefix", "backend": {"service": {"name": "bg-deployment-101", "port": {"name": "use-annotation"}}}}]' "$INGRESS_FILE"
  export RULE_PATHS='["/disputes","/disputes-v2"]'
  service_on d-101-500 http:8080
  service_on d-101-600 http:8080

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes","/disputes-v2"]
✓ $EXPOSER /disputes → d-101-500:8080
✓ $EXPOSER /disputes → d-101-600:8080
✓ $EXPOSER /disputes-v2 → d-101-500:8080
✓ $EXPOSER /disputes-v2 → d-101-600:8080
4 service reference(s) are valid
NEXT
EOF
  assert_calls "$(get_service_calls d-101-500 d-101-600)"
}

@test "the validator leaves no yaml in OUTPUT_DIR besides the ingress" {
  service_on d-101-500 http:8080
  service_on d-101-600 http:8080

  run_validator

  assert_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✓ $EXPOSER /disputes → d-101-600:8080
2 service reference(s) are valid
NEXT
EOF
  assert_same 'yaml files' "$INGRESS_FILE" "$(find "$OUTPUT_DIR" -name '*.yaml')"
}

@test "a missing INGRESS_FILE fails" {
  rm "$INGRESS_FILE"

  run_validator

  assert_no_next
  assert_output "Error: rendered ingress $INGRESS_FILE does not exist"
  assert_calls ''
}

@test "service_exists returns 0 when the service exposes the port by number or name" {
  service_on d-1-1 http:8080
  library

  run service_exists "$NS" d-1-1
  [[ "$status" -eq 0 ]] || false
  assert_output ''
  run service_exists "$NS" d-1-1 8080
  [[ "$status" -eq 0 ]] || false
  assert_output ''
  run service_exists "$NS" d-1-1 http
  [[ "$status" -eq 0 ]] || false
  assert_output ''
}

@test "service_exists returns 2 when the service or the port does not exist" {
  service_missing d-1-2
  service_on d-1-1 http:8080
  library

  run service_exists "$NS" d-1-2
  [[ "$status" -eq 2 ]] || false
  assert_output "service d-1-2 does not exist in namespace $NS"
  run service_exists "$NS" d-1-1 9090
  [[ "$status" -eq 2 ]] || false
  assert_output "service d-1-1 in namespace $NS does not expose port 9090"
  run service_exists "$NS" d-1-1 grpc
  [[ "$status" -eq 2 ]] || false
  assert_output "service d-1-1 in namespace $NS does not expose port grpc"
}

@test "service_exists returns 1 on an API error or an invalid response" {
  service_api_error d-1-3
  mock_on kubectl "get service d-1-4 -n $NS -o json" --stdout "not json"
  library

  run service_exists "$NS" d-1-3
  [[ "$status" -eq 1 ]] || false
  assert_output "Error: could not read service d-1-3 in namespace $NS: Error from server (Forbidden): services \"d-1-3\" is forbidden: User \"system:serviceaccount:np:agent\" cannot get resource \"services\""
  run service_exists "$NS" d-1-4
  [[ "$status" -eq 1 ]] || false
  assert_output "Error: invalid response reading service d-1-4 in namespace $NS: not json"
  assert_calls "$(get_service_calls d-1-3 d-1-4)"
}

@test "validate_references_for_ingress without paths validates the whole ingress" {
  service_on d-101-500 http:8080
  service_on d-101-600 http:8080
  service_on d-202-700 http:8080
  service_missing d-303-800
  library

  run validate_references_for_ingress "$(<"$FIXTURES/exposer.json")"

  [[ "$status" -eq 2 ]] || false
  assert_output <<EOF
✓ $EXPOSER /disputes → d-101-500:8080
✓ $EXPOSER /disputes → d-101-600:8080
✓ $EXPOSER /orders → d-202-700:8080
✗ $EXPOSER /grpc → d-303-800:grpc: service does not exist in namespace $NS
1 invalid service reference(s) of 4
EOF
}

@test "works after a previous step enabled set -euo pipefail" {
  printf 'set -euo pipefail\n' > "$TEST_TMP/strict"
  service_on d-101-500 http:8080
  service_missing d-101-600

  run_step "$SCRIPT" "$TEST_TMP/strict"

  assert_no_next
  assert_output <<EOF
Validating the services referenced by paths ["/disputes"]
✓ $EXPOSER /disputes → d-101-500:8080
✗ $EXPOSER /disputes → d-101-600:8080: service does not exist in namespace $NS
1 invalid service reference(s) of 2
$NOT_APPLIED
EOF
}

@test "validate_references_for_ingress returns 1 when the extractor fails" {
  library

  run validate_references_for_ingress "not json"

  [[ "$status" -eq 1 ]] || false
  assert_output <<'EOF'
Error: could not read the service references of the ingress: the ingress to read references from is not valid JSON
EOF
}

@test "the library defines the functions and the extractor without running anything" {
  run bash -c "source '$LIB' && declare -F service_exists validate_references_for_ingress ingress_service_refs"

  [[ "$status" -eq 0 ]] || false
  assert_output <<'EOF'
service_exists
validate_references_for_ingress
ingress_service_refs
EOF
  assert_calls ''
}

@test "a library that cannot be loaded fails the step" {
  mkdir -p "$TEST_TMP/scripts"
  cp "$SCRIPT" "$TEST_TMP/scripts/validate_references"
  echo 'return 1' > "$TEST_TMP/scripts/validate_references_lib"

  run_step "$TEST_TMP/scripts/validate_references"

  assert_no_next
  assert_output "Error: could not load validate_references_lib from $TEST_TMP/scripts"
  assert_calls ''
}

@test "link runs validate_references between build_ingress and apply" {
  local link="$REPO_ROOT/workflows/link.yaml"

  run yq '.steps[].name' "$link"
  assert_output <<'EOF'
find k8s namespace
build context
lease
validate_unique_rule
build_rule
build_ingress
validate_references
apply
add_rule_to_service
last_successfully_applied
EOF
  run yq '.steps[] | select(.name == "validate_references") | .file' "$link"
  assert_output '$SERVICE_PATH/scripts/validate_references'
}

@test "refresh inherits validate_references from link" {
  local refresh="$REPO_ROOT/workflows/refresh.yaml"

  run yq '.include[]' "$refresh"
  assert_output '$SERVICE_PATH/workflows/link.yaml'
  run yq '.steps[].name' "$refresh"
  assert_output $'validate_unique_rule\nadd_rule_to_service\nlast_successfully_applied'
}
