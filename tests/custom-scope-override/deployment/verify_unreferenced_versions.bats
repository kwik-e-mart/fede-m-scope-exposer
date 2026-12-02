#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load '../../helpers/common'

EXPOSER=exposer-svc-1-L1
SERVICES_CALL='get service -n apps -l scope_id=101 -o json'
ROUTE_CALL='get httproute -n apps -o json'

setup() {
  setup_common
  STEP="$REPO_ROOT/custom-scope-override/deployment/verify_unreferenced_versions"
  FIXTURES="$REPO_ROOT/tests/fixtures/httproute"
  export SCOPE_ID=101 K8S_NAMESPACE=apps
  export ROUTE_SERVICE_REFS_PATH="$REPO_ROOT/scripts/route_service_refs"
  export EXPOSER_REFERENCE_GUARD=enforce
  printf 'kubectl delete deployment -l deployment_id=deleted\n' > "$TEST_TMP/delete_deployment"
  NEXT_STEP="$TEST_TMP/delete_deployment"
  mock_on kubectl 'delete *'
}

workflow_is() {
  case "$1" in
    finalize) set -- new refresh 600 500 ;;
    rollback) set -- active refresh 600 500 ;;
    delete) set -- active unlink "$2" "$3" ;;
  esac
  export VERSION_TO_KEEP="$1" REFERENCE_FIX_HINT="$2" DEPLOYMENT_ID="$3"
  export CONTEXT="{\"scope\":{\"id\":101,\"current_active_deployment\":\"$4\"}}"
}

services_are() {
  mock_on kubectl "$SERVICES_CALL" --stdout "$(jq -nc '{apiVersion: "v1", kind: "List", items: [
    $ARGS.positional[] | {metadata: {name: ("d-101-" + .), labels: {scope_id: "101", deployment_id: split("-")[0]}}}
  ]}' --args "$@")"
}

routes_are() {
  mock_on kubectl "$ROUTE_CALL" --stdout "$(jq -sc '{apiVersion: "v1", kind: "List", items: [.[] | if has("items") then .items[] else . end]}' "$@")"
}

exposer_forwards_to() {
  local backends
  backends=$(jq -nc '[$ARGS.positional[] | {group: "", kind: "Service", name: ., port: 8080, weight: 50}]' --args "$@")
  jq --argjson backends "$backends" '.spec.rules[0].backendRefs = $backends' \
    "$FIXTURES/exposer.json" > "$TEST_TMP/exposer.json"
  echo "$TEST_TMP/exposer.json"
}

exposer_direct_to() {
  jq --arg service "$1" '.spec.rules[0].backendRefs = [{name: $service, port: 8080}]' \
    "$FIXTURES/exposer.json" > "$TEST_TMP/exposer.json"
  echo "$TEST_TMP/exposer.json"
}

foreign_route_to() {
  jq -n --arg service "$1" '{kind: "HTTPRoute", metadata: {name: "manual-route", namespace: "apps", labels: {team: "x"}},
    spec: {rules: [{matches: [{path: {type: "PathPrefix", value: "/manual"}}], backendRefs: [{name: $service, port: 8080}]}]}}' \
    > "$TEST_TMP/foreign.json"
  echo "$TEST_TMP/foreign.json"
}

other_namespace_route_to() {
  jq --arg service "$1" '.spec.rules[0].backendRefs = [{name: $service, namespace: "other", port: 8080}]' \
    "$FIXTURES/exposer.json" > "$TEST_TMP/exposer.json"
  echo "$TEST_TMP/exposer.json"
}

run_verify() {
  run_step "$NEXT_STEP" "$STEP"
}

FINALIZE_VERSIONS="Versiones: se limpia '500', se conserva '600' (VERSION_TO_KEEP=new)"
ROLLBACK_VERSIONS="Versiones: se limpia '600', se conserva '500' (VERSION_TO_KEEP=active)"
CLEAN='✅ Ningún HTTPRoute fuera del scope 101 referencia las versiones a borrar'
BLOCKED='❌ 1 referencia(s) a versiones que este workflow va a borrar. No se borró ninguna versión; aplicá la corrección indicada y reintentá.'
WARNED='⚠️ 1 referencia(s) a versiones que este workflow va a borrar. Modo warn: se continúa con el borrado.'
DELETE_CALL='delete deployment -l deployment_id=deleted'

reference() {
  echo "$1 $EXPOSER → d-101-$2 (path /disputes, port 8080, versión ${2%%-*}): ${3:-ejecutá refresh del link del exposer svc-1}"
}

unverified() {
  echo "❌ No se verificó que las versiones a borrar no estén referenciadas ($1). No se borró ninguna versión; corregí el problema y reintentá."
}

warned_unverified() {
  echo "⚠️ No se pudieron verificar las referencias ($1). Modo warn: se continúa con el borrado."
}

kubectl_calls() {
  printf 'kubectl %s\n' "$@"
}

@test "finalize without external references lets delete deployment run" {
  workflow_is finalize
  services_are 500 600
  routes_are "$FIXTURES/scope-blue-green.json" "$(exposer_forwards_to d-101-600)"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$CLEAN
NEXT
EOF
  assert_calls "$(kubectl_calls "$SERVICES_CALL" "$ROUTE_CALL" "$DELETE_CALL")"
}

@test "finalize with the exposer still on bg-deployment-<scope> with the old version fails" {
  workflow_is finalize
  services_are 500 600
  routes_are "$FIXTURES/scope-blue-green.json" "$FIXTURES/exposer.json"

  run_verify

  assert_no_next
  [[ "$status" -eq 1 ]] || false
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$(reference ❌ 500)
$BLOCKED
EOF
  assert_calls "$(kubectl_calls "$SERVICES_CALL" "$ROUTE_CALL")"
}

@test "exposer with a direct backend to the old version fails the same way" {
  workflow_is finalize
  services_are 500 600
  routes_are "$(exposer_direct_to d-101-500)"

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$(reference ❌ 500)
$BLOCKED
EOF
}

@test "an orphaned version from an earlier deployment that is still referenced fails" {
  workflow_is finalize
  services_are 450 500 600
  routes_are "$(exposer_forwards_to d-101-450 d-101-600)"

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-450 (versión 450)
Se va a borrar el service d-101-500 (versión 500)
$(reference ❌ 450)
$BLOCKED
EOF
}

@test "extra port services found by label are protected too" {
  workflow_is finalize
  services_are 500 500-http-9090 600 600-http-9090
  routes_are "$(exposer_forwards_to d-101-500-http-9090)"

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
Se va a borrar el service d-101-500-http-9090 (versión 500)
$(reference ❌ 500-http-9090)
$BLOCKED
EOF
}

@test "rollback with the exposer pointing to the new version fails before deleting it" {
  workflow_is rollback
  services_are 500 600
  routes_are "$(exposer_forwards_to d-101-600)"

  run_verify

  assert_no_next
  assert_output <<EOF
$ROLLBACK_VERSIONS
Se va a borrar el service d-101-600 (versión 600)
$(reference ❌ 600)
$BLOCKED
EOF
  assert_calls "$(kubectl_calls "$SERVICES_CALL" "$ROUTE_CALL")"
}

@test "KEEP is inverted between finalize and rollback" {
  local referenced workflow expected versions clean
  for referenced in 500 600; do
    for workflow in finalize rollback; do
      rm -rf "$MOCK_DIR/kubectl"
      mock_on kubectl 'delete *'
      services_are 500 600
      routes_are "$(exposer_forwards_to "d-101-$referenced")"
      workflow_is "$workflow"

      run_verify

      expected=pass
      if [[ "$workflow/$referenced" == finalize/500 || "$workflow/$referenced" == rollback/600 ]]; then
        expected=fail
      fi
      if [[ "$workflow" == finalize ]]; then
        versions="$FINALIZE_VERSIONS" clean=500
      else
        versions="$ROLLBACK_VERSIONS" clean=600
      fi
      if [[ "$expected" == fail ]]; then
        assert_no_next
        assert_output <<EOF
$versions
Se va a borrar el service d-101-$clean (versión $clean)
$(reference ❌ "$referenced")
$BLOCKED
EOF
      else
        assert_next
        assert_output <<EOF
$versions
Se va a borrar el service d-101-$clean (versión $clean)
$CLEAN
NEXT
EOF
      fi
    done
  done
}

@test "delete of the active deployment of a linked scope fails and asks for unlink" {
  workflow_is delete 600 600
  services_are 600
  routes_are "$FIXTURES/scope-blue-green.json" "$(exposer_forwards_to d-101-600)"

  run_verify

  assert_no_next
  assert_output <<EOF
Versiones: se limpia '600', se conserva '600' (VERSION_TO_KEEP=active)
Se va a borrar el service d-101-600 (versión 600)
$(reference ❌ 600 'desvinculá el scope del exposer svc-1 (unlink)')
$BLOCKED
EOF
}

@test "delete of a non active deployment checks only what the base workflow deletes" {
  workflow_is delete 700 600
  services_are 600 700
  routes_are "$(exposer_forwards_to d-101-600)"

  run_verify

  assert_next
  assert_output <<EOF
Versiones: se limpia '700', se conserva '600' (VERSION_TO_KEEP=active)
Se va a borrar el service d-101-700 (versión 700)
$CLEAN
NEXT
EOF
}

@test "a reference from a route outside the exposer asks to fix that route" {
  workflow_is finalize
  services_are 500 600
  routes_are "$(foreign_route_to d-101-500)"

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
❌ manual-route → d-101-500 (path /manual, port 8080, versión 500): corregí ese HTTPRoute para que no apunte a la versión
$BLOCKED
EOF
}

@test "the scope's own routes are not references" {
  workflow_is finalize
  services_are 500 600
  routes_are "$FIXTURES/scope-blue-green.json"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$CLEAN
NEXT
EOF
}

@test "nothing to delete skips reading routes" {
  workflow_is finalize
  services_are 600

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
No se borra ningún service del scope 101
NEXT
EOF
  assert_calls "$(kubectl_calls "$SERVICES_CALL" "$DELETE_CALL")"
}

@test "kubectl get httproute failing fails the step" {
  workflow_is finalize
  services_are 500 600
  mock_on kubectl "$ROUTE_CALL" --rc 1 --stderr 'Error from server (Forbidden): httproutes.gateway.networking.k8s.io is forbidden'

  run_verify

  assert_no_next
  [[ "$status" -eq 1 ]] || false
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
Error from server (Forbidden): httproutes.gateway.networking.k8s.io is forbidden
No se pudieron listar los HTTPRoutes de apps
$(unverified 'no se pudieron leer los HTTPRoutes del namespace')
EOF
}

@test "kubectl get service failing fails the step" {
  workflow_is finalize
  mock_on kubectl "$SERVICES_CALL" --rc 1 --stderr 'Unable to connect to the server'

  run_verify

  assert_no_next
  [[ "$status" -eq 1 ]] || false
  assert_output <<EOF
$FINALIZE_VERSIONS
Unable to connect to the server
No se pudieron listar los services del scope 101 en apps
$(unverified 'no se pudieron leer los services del scope')
EOF
}

@test "a malformed service list fails the step" {
  workflow_is finalize
  mock_on kubectl "$SERVICES_CALL" --stdout 'not json'

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Lista de services inválida para el scope 101: not json
$(unverified 'no se pudieron leer los services del scope')
EOF
}

@test "a route the extractor cannot read fails the step" {
  workflow_is finalize
  services_are 500 600
  jq '.spec.rules = "broken"' "$FIXTURES/exposer.json" > "$TEST_TMP/broken.json"
  routes_are "$TEST_TMP/broken.json"

  run_verify

  assert_no_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
the routes to read references from are not an HTTPRoute or an HTTPRoute list
$(unverified 'no se pudieron leer las referencias de los HTTPRoutes del namespace')
EOF
}

@test "warn mode logs the references and lets delete deployment run" {
  export EXPOSER_REFERENCE_GUARD=warn
  workflow_is finalize
  services_are 500 600
  routes_are "$FIXTURES/exposer.json"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$(reference ⚠️ 500)
$WARNED
NEXT
EOF
}

@test "warn is the default mode" {
  unset EXPOSER_REFERENCE_GUARD
  workflow_is finalize
  services_are 500 600
  routes_are "$FIXTURES/exposer.json"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$(reference ⚠️ 500)
$WARNED
NEXT
EOF
}

@test "warn mode continues when the services cannot be read" {
  export EXPOSER_REFERENCE_GUARD=warn
  workflow_is finalize
  mock_on kubectl "$SERVICES_CALL" --rc 1 --stderr 'Unable to connect to the server'

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Unable to connect to the server
No se pudieron listar los services del scope 101 en apps
$(warned_unverified 'no se pudieron leer los services del scope')
NEXT
EOF
}

@test "warn mode continues when the routes cannot be read" {
  export EXPOSER_REFERENCE_GUARD=warn
  workflow_is finalize
  services_are 500 600
  mock_on kubectl "$ROUTE_CALL" --rc 1 --stderr 'Forbidden'

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
Forbidden
No se pudieron listar los HTTPRoutes de apps
$(warned_unverified 'no se pudieron leer los HTTPRoutes del namespace')
NEXT
EOF
}

@test "warn mode continues when a route cannot be read" {
  export EXPOSER_REFERENCE_GUARD=warn
  workflow_is finalize
  services_are 500 600
  jq '.spec.rules = "broken"' "$FIXTURES/exposer.json" > "$TEST_TMP/broken.json"
  routes_are "$TEST_TMP/broken.json"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
the routes to read references from are not an HTTPRoute or an HTTPRoute list
$(warned_unverified 'no se pudieron leer las referencias de los HTTPRoutes del namespace')
NEXT
EOF
}

@test "warn mode continues when the config is invalid" {
  export EXPOSER_REFERENCE_GUARD=warn
  workflow_is finalize
  export VERSION_TO_KEEP=blue

  run_verify

  assert_next
  assert_output <<EOF
VERSION_TO_KEEP debe ser new o active, se recibió 'blue'
$(warned_unverified 'configuración inválida del step')
NEXT
EOF
}

@test "an invalid guard value fails the step" {
  export EXPOSER_REFERENCE_GUARD=off
  workflow_is finalize

  run_verify

  assert_no_next
  assert_output "❌ EXPOSER_REFERENCE_GUARD debe ser enforce o warn, se recibió 'off'"
  assert_calls ''
}

@test "an invalid VERSION_TO_KEEP fails the step" {
  workflow_is finalize
  export VERSION_TO_KEEP=blue

  run_verify

  assert_no_next
  assert_output <<EOF
VERSION_TO_KEEP debe ser new o active, se recibió 'blue'
$(unverified 'configuración inválida del step')
EOF
}

@test "an invalid REFERENCE_FIX_HINT fails the step" {
  workflow_is finalize
  export REFERENCE_FIX_HINT=retry

  run_verify

  assert_no_next
  assert_output <<EOF
REFERENCE_FIX_HINT debe ser refresh o unlink, se recibió 'retry'
$(unverified 'configuración inválida del step')
EOF
}

@test "an extractor that cannot be loaded fails the step" {
  export ROUTE_SERVICE_REFS_PATH="$TEST_TMP/missing/route_service_refs"
  workflow_is finalize

  run_verify

  assert_no_next
  [[ "$status" -eq 1 ]] || false
  assert_output <<EOF
No se encontró el extractor de referencias en '$TEST_TMP/missing/route_service_refs' (ROUTE_SERVICE_REFS_PATH)
$(unverified 'no se pudo cargar el extractor de referencias')
EOF
}

@test "warn mode continues when the extractor cannot be loaded" {
  export EXPOSER_REFERENCE_GUARD=warn
  export ROUTE_SERVICE_REFS_PATH="$TEST_TMP/missing/route_service_refs"
  workflow_is finalize

  run_verify

  assert_next
  assert_output <<EOF
No se encontró el extractor de referencias en '$TEST_TMP/missing/route_service_refs' (ROUTE_SERVICE_REFS_PATH)
$(warned_unverified 'no se pudo cargar el extractor de referencias')
NEXT
EOF
}

@test "values.yaml defaults to warn and points to the exposer extractor" {
  local values="$REPO_ROOT/custom-scope-override/values.yaml"

  run yq '.configuration | [.EXPOSER_REFERENCE_GUARD, .ROUTE_SERVICE_REFS_PATH] | join(" ")' "$values"
  assert_output 'warn $OVERRIDES_PATH/../scripts/route_service_refs'
  [[ -f "$REPO_ROOT/scripts/route_service_refs" ]]
}

@test "a backend in another namespace is not a reference to this scope's services" {
  workflow_is finalize
  services_are 500 600
  routes_are "$(other_namespace_route_to d-101-500)"

  run_verify

  assert_next
  assert_output <<EOF
$FINALIZE_VERSIONS
Se va a borrar el service d-101-500 (versión 500)
$CLEAN
NEXT
EOF
}
